# frozen_string_literal: true

module Virt
  # A cache of all VM runtime info, for fast reads from the UI thread. Each VM's entry is a
  # {VMCache} carrying its {DomainData} plus derived CPU/memory figures.
  #
  # == Thread-safety
  #
  # Thread-safe: every reader may be called from any thread and returns immutable, possibly
  # slightly-stale data, which is fine for display. The lone writer, {#update}, is the
  # exception and carries its own contract.
  class Cache
    # Guest memory-stat collection period armed on each running VM, in seconds. Matches our
    # ~2s poll so ballooning always sees the freshest data libvirt has; libvirt itself
    # refreshes only every ~5s regardless (see {VMCache#stale?}).
    # @return [Integer]
    STATS_PERIOD_SECONDS = 2

    # How long a guest's filesystem usage is kept before it is asked again. A disk fills over
    # minutes, not ticks, so a read every 2s would be fifteen agent round-trips for one
    # figure; a read that failed is retried the next tick, and {GuestSampler#revive} lifts the
    # write-off a booting guest earns, so its disks appear a tick after its agent does.
    # @return [Integer]
    GUEST_FS_SECONDS = 30

    # @return [System::MemoryStat] host memory statistics, refreshed by {#update}
    attr_reader :host_mem_stat
    # @return [CpuInfo] static host CPU topology
    attr_reader :cpu_info
    # @return [Virsh] the libvirt client backing this cache
    attr_reader :virt

    # @return [Hash{String => System::DiskUsage}] maps physical disk name to its usage
    attr_reader :disks

    # @return [Set<String>] host CPU flags such as `npt`, `nx` etc. — not just virtualization-related
    attr_reader :cpu_flags

    # Builds the cache and performs an initial {#update}.
    #
    # @param virt [Virsh] libvirt client used to read VM data
    # @param sysinfo [System::Info] host-metrics reader (or {System::Emulator})
    def initialize(virt, sysinfo)
      @virt = virt
      @cpu_info = virt.hostinfo
      @cpu_flags = sysinfo.cpu_flags
      @sysinfo = sysinfo
      @cpu_count = @cpu_info.cpus
      @cache = Concurrent::Map.new
      # Hash{String => GuestOS}: what each domain's definition declares, asked once. A
      # static fact, so it never expires — edit a definition while virtui runs and it takes
      # a restart to notice. Lives here rather than on {Virsh} because {#update} owns the
      # only thread allowed to make that read.
      @guest_os = {}
      # Hash{String => Cooldown}: until when each running guest's last good
      # {VMCache#guest_fs_usage} stands; see {GUEST_FS_SECONDS}.
      @guest_fs_fresh = {}
      # So that {#update} won't be run concurrently.
      @write_lock = Thread::Mutex.new
      update
    end

    # @return [Integer] how many VMs are currently running
    def up
      @cache.values.count { |it| it.data.state == :running }
    end

    # @return [Array<String>] names of all known VMs
    def domains
      @cache.keys
    end

    # @param domain [String] domain name
    # @return [MemoryStat, nil] memory stats, or `nil` if the VM isn't running
    def memstat(domain)
      data(domain)&.mem_stat
    end

    # @param domain [String] domain name
    # @return [VMCache, nil] cached entry, or `nil` if no such VM is known
    # @raise [RuntimeError] if `domain` is not a {String}
    def cache(domain)
      raise "Domain name must be String but was #{domain}" unless domain.is_a? String

      @cache[domain]
    end

    # @param domain [String] domain name
    # @return [DomainData, nil] latest snapshot, or `nil` if no such VM is known
    def data(domain)
      cache(domain)&.data
    end

    # @param domain [String] domain name
    # @return [Symbol] one of `:running`, `:shut_off`, `:paused`, `:other`
    def state(domain)
      data(domain)&.state || :other
    end

    # @param domain [String] domain name
    # @return [Boolean] `true` if running
    def running?(domain)
      state(domain) == :running
    end

    # @param domain [String] domain name
    # @return [DomainInfo, nil] static VM config, or `nil` if no such VM is known
    def info(domain)
      cache(domain)&.info
    end

    # Validates the requested size against the VM's limits, then delegates to {Virsh#set_actual}.
    #
    # @param domain [String] domain name
    # @param new_actual [Integer] the new `actual` memory size, in bytes
    # @raise [RuntimeError] if the VM is unknown, or `new_actual` is below 128 MiB or
    #   above the VM's `max_memory`
    # @return [void]
    def set_actual(domain, new_actual)
      info = info(domain)
      raise "#{domain} not existing" if info.nil?

      # sanity check the new_active
      raise "#{new_actual} must be at least 128m" if new_actual < 128.MiB
      raise "#{new_actual} can not go over max #{info.max_memory}" if new_actual > info.max_memory

      @virt.set_actual(domain, new_actual)
    end

    # One VM's cached snapshot plus the figures derived by diffing it against the previous
    # snapshot.
    #
    # @!attribute [r] data
    #   @return [DomainData] the latest VM snapshot
    # @!attribute [r] cpu_usage
    #   @return [Float] per-core CPU usage in percent; 100% means one core fully utilized,
    #     so a busy multi-core VM may exceed 100 (see {DomainData#cpu_usage})
    # @!attribute [r] mem_data_age_seconds
    #   @return [Integer, nil] age of the guest memory data, in seconds; `nil` if balloon
    #     data is unavailable or the VM is shut down
    # @!attribute [r] swap_out_rate
    #   @return [Float, nil] how fast the guest is writing pages to swap, in bytes per
    #     second; `nil` if the guest doesn't report swap counters (see
    #     {MemoryStat#swap_data_available?}) or this is the VM's first sample
    #
    #     The one figure here that says whether a guest is *paying* for memory pressure.
    #     `MemAvailable` can't: evicting anon pages to swap raises it, so a swapping guest
    #     and an idle one report the same `guest_mem` — see `design/ideas/swap-despite-ballooning.md`.
    #     Positive means reclaim is hitting the swap device right now; `0.0` is what at-rest
    #     looks like, even for a guest with gigabytes already parked in swap.
    # @!attribute [r] guest_swap
    #   @return [ResourceUsage, nil] how full the guest's swap device is, read from the guest
    #     itself; `nil` for a VM that was not asked (its {#guest_os} does not declare Linux)
    #     or could not answer (see {GuestSampler#swap}) — which is all of them unless the
    #     backend was given a {GuestSampler}
    #
    #     The companion to {#swap_out_rate}, and the other half of the story: the rate says
    #     whether reclaim is hitting the device *now*, this says how much the guest is still
    #     carrying from earlier. Unlike everything else here it is not derived from
    #     {#data} — it arrives from a separate read of the guest's own `/proc/meminfo`.
    # @!attribute [r] guest_os
    #   @return [GuestOS] the OS family this VM's definition declares. Asked once per domain
    #     and carried on every tick after, so reading it costs nothing — and unlike
    #     {#guest_swap} it is populated for a shut-off VM too
    # @!attribute [r] ip_address
    #   @return [String, nil] the VM's address as the host knows it, re-read every tick (see
    #     {Virsh#ip_address}); `nil` for a stopped VM, or one neither the DHCP leases nor the
    #     host's neighbour table has seen
    # @!attribute [r] guest_fs_usage
    #   @return [Hash{String => ResourceUsage}, nil] how full the guest has filled each disk,
    #     keyed by host target (see {Virsh#guest_fs_usage}), at most {GUEST_FS_SECONDS} old;
    #     `nil` for a stopped VM, or one that could not answer
    # @!attribute [r] sysrq_mask
    #   @return [Integer, nil] the guest's `kernel.sysrq` (see {Virsh#guest_sysrq_mask}), read
    #     once its agent answers and kept until the VM stops — so it outlives the agent of a
    #     guest whose shutdown hangs. `nil` for a stopped or non-Linux VM, or one whose agent
    #     has not answered since it started
    class VMCache < Data.define(:data, :cpu_usage, :mem_data_age_seconds, :swap_out_rate, :guest_swap,
                                :guest_os, :ip_address, :guest_fs_usage, :sysrq_mask)
      # Builds a cache entry by diffing the previous entry against the current snapshot
      # (for CPU usage, memory-data age and swap-out rate).
      #
      # @param prev_cache [VMCache, nil] previous entry for this VM, or `nil` on first sight
      # @param next_data [DomainData] current VM snapshot
      # @param guest_swap [ResourceUsage, nil] this tick's guest-agent swap level, if any
      # @param guest_os [GuestOS] what this domain's definition declares
      # @param ip_address [String, nil] this tick's address, if any
      # @param guest_fs_usage [Hash{String => ResourceUsage}, nil] the guest's filesystem usage, if any
      # @param sysrq_mask [Integer, nil] the guest's `kernel.sysrq`, if known
      # @return [VMCache] the derived cache entry
      def self.diff(prev_cache, next_data, guest_swap = nil, guest_os = GuestOS::UNKNOWN, ip_address = nil,
                    guest_fs_usage = nil, sysrq_mask = nil)
        prev_data = prev_cache&.data
        # Age is wall-clock (sampled_at minus last_updated), never the delta between two
        # polls' last_updated — see design/decisions.md D_wall_clock_mem_age.
        last_updated = next_data.mem_stat&.last_updated
        age = last_updated && ((next_data.sampled_at / 1000) - last_updated)
        VMCache.new(next_data, next_data.cpu_usage(prev_data).clamp(0, nil), age,
                    swap_out_rate(prev_cache, next_data), guest_swap, guest_os, ip_address, guest_fs_usage,
                    sysrq_mask)
      end

      # Bytes-per-second at which the guest wrote to swap between the previous sample and
      # this one, or `nil` if it can't be computed.
      #
      # @param prev_cache [VMCache, nil] previous entry for this VM, or `nil` on first sight
      # @param next_data [DomainData] current VM snapshot
      # @return [Float, nil] swap-out rate in bytes per second
      def self.swap_out_rate(prev_cache, next_data)
        now = next_data.mem_stat
        prev = prev_cache&.data&.mem_stat
        return nil if now.nil? || prev.nil? || !now.swap_data_available? || !prev.swap_data_available?

        seconds = now.last_updated - prev.last_updated
        # The guest hasn't reported since the last poll: libvirt refreshes balloon data only
        # every ~5s while we poll every ~2s, so most polls see an unchanged sample. Carrying
        # the last rate forward keeps the figure readable; reporting 0 here would blink it
        # off on every other poll and hide exactly the activity we are watching for.
        return prev_cache.swap_out_rate if seconds <= 0

        delta = now.swap_out - prev.swap_out
        # The counter is per-boot, so it only ever falls by resetting to 0 on a guest
        # restart. That is a fresh baseline, not negative swapping.
        return 0.0 if delta.negative?

        delta.to_f / seconds
      end

      # @return [DomainInfo] the VM's static config
      def info
        data.info
      end

      # CPU usage normalized to the guest's own core count, so 100% means every guest core
      # is fully utilized (unlike the per-core {#cpu_usage}).
      #
      # @return [Float] guest CPU usage, `0..100%`; 0 for a VM whose driver reports no CPUs
      def guest_cpu_usage
        info.cpus.zero? ? 0.0 : cpu_usage / info.cpus
      end

      # Whether the guest memory data is too old to trust (≥ 12s).
      #
      # 12s clears the normal lag — libvirt refreshes balloon data only every ~5s, and we
      # poll every ~2s on top, so healthy data is routinely 5–7s old; see design/decisions.md
      # D_wall_clock_mem_age. Anything older means the guest stopped reporting.
      #
      # @return [Boolean] true if the memory data is stale
      def stale?
        !mem_data_age_seconds.nil? && mem_data_age_seconds >= 12
      end
    end

    # Refreshes every VM's data plus the host memory/CPU/disk stats, diffing against the
    # previous snapshot for derived figures. Unlike every other method here, this one must
    # run on the background timer thread, never the UI thread; `@write_lock` keeps it from
    # overlapping itself.
    #
    # @return [void]
    # @raise [RuntimeError] if the VMs cannot be listed, or reading host data fails
    def update
      @write_lock.synchronize do
        old_cache = @cache
        domain_data = @virt.domain_data
        cache = Concurrent::Map.new(options: { initial_capacity: domain_data.length })
        domain_data.each do |did, data|
          previous = old_cache[did]
          cache[did] = vm_cache(did, data, previous)
          # A VM just (re)started: arm its guest mem-stat collection, or the balloon stats
          # stay frozen (see {Virsh#set_mem_stats_period}).
          @virt.set_mem_stats_period(did, STATS_PERIOD_SECONDS) if data.running? && !previous&.data&.running?
        end
        @cache = cache

        @host_mem_stat = @sysinfo.memory_stats
        @host_cpu_usage = @sysinfo.cpu_usage(@host_cpu_usage)

        qcow2_files = domain_data.values.flat_map(&:disk_stat).filter { |it| !it.path.nil? }.map { |it| [it.path, it.allocated] }
        @disks = @sysinfo.disk_usage(qcow2_files)
      end
    end

    # How much host disk space a VM disk's image occupies, against that host disk's total.
    #
    # @param disk_stat [DiskStat] the VM disk whose image to locate
    # @return [ResourceUsage, nil] {DiskStat#allocated} out of the host disk's total, or `nil`
    #   if the image isn't found on any tracked disk
    def host_disk_usage(disk_stat)
      du = @disks.values.find { |it| it.qcow2_files.include?(disk_stat.path) }
      return nil if du.nil?

      ResourceUsage.of(du.usage.total, disk_stat.allocated)
    end

    # One VM's new entry: its snapshot plus the reads made per VM. One of those that fails, as when
    # the VM stopped since the snapshot, is logged and blanks what was not read yet; the snapshot
    # stands, and so does every other VM's tick.
    #
    # @param domain [String] VM name
    # @param data [DomainData] this tick's snapshot
    # @param previous [VMCache, nil] the last tick's entry
    # @return [VMCache]
    private def vm_cache(domain, data, previous)
      guest_swap = ip_address = guest_fs_usage = sysrq_mask = nil
      begin
        # `||=` is the whole memo: no first-sighting edge to detect, and a read that failed
        # is retried next tick rather than cached as a permanent `:unknown`. Safe only
        # because {Virsh#guest_os} answers {GuestOS::UNKNOWN} instead of `nil`.
        guest_os = (@guest_os[domain] ||= @virt.guest_os(domain))
        # Only running VMs, and one read each: a stopped VM has no agent to answer, and the
        # cost is per-VM rather than per-fleet (see {Virsh#guest_swap}).
        if data.running?
          guest_fs_usage = previous&.guest_fs_usage
          sysrq_mask = previous&.sysrq_mask
          guest_swap = @virt.guest_swap(domain) unless guest_os.no_proc_meminfo?
          ip_address = @virt.ip_address(domain)
          guest_fs_usage = guest_fs_usage(domain, guest_fs_usage)
          # Once per boot: a hung shutdown has no agent left to ask.
          sysrq_mask ||= @virt.guest_sysrq_mask(domain) if guest_os.linux?
          # After the reads, so a write-off they just made sees the agent's state at once.
          @virt.revive_guest(domain)
        else
          # Strikes burned during the shutdown must not greet the next boot.
          @guest_fs_fresh.delete(domain)
          @virt.forget_guest(domain)
        end
      rescue StandardError => e
        $log.error("#{domain}: cannot read all of its figures: #{e.message.strip}")
      end
      VMCache.diff(previous, data, guest_swap, guest_os || GuestOS::UNKNOWN, ip_address, guest_fs_usage, sysrq_mask)
    end

    # A running guest's filesystem usage: the last good read while it is fresh, else a new one.
    #
    # @param domain [String] VM name; must be running
    # @param previous [Hash{String => ResourceUsage}, nil] what the last tick carried
    # @return [Hash{String => ResourceUsage}, nil] see {VMCache#guest_fs_usage}
    private def guest_fs_usage(domain, previous)
      # A VM back from an outage of its connection is fresh with nothing to carry.
      return previous if previous && @guest_fs_fresh[domain]&.active?

      @virt.guest_fs_usage(domain).tap do |usage|
        @guest_fs_fresh[domain] = Cooldown.of(GUEST_FS_SECONDS) unless usage.nil?
      end
    end

    # @return [Integer] sum of the RSS (host memory) of all VMs, in bytes
    def total_vm_rss_usage
      @cache.values.sum { |cache| cache.data.mem_stat&.rss || 0 }
    end

    # Combined CPU usage of all VMs, normalized to the host core count so that 100% means
    # all host cores are fully utilized.
    #
    # @return [Float] total VM CPU usage, `0..100%`
    def total_vm_cpu_usage
      @cache.values.sum { |it| it.cpu_usage / @cpu_count }
    end

    # @return [Float] most recent whole-host CPU usage, `0..100%` (see {System::CpuUsage})
    def host_cpu_usage
      @host_cpu_usage.usage_percent
    end
  end
end
