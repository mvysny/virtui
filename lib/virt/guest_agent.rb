# frozen_string_literal: true

module Virt
  # Reads what only a guest itself knows — its swap *level* and how full its disks are — by
  # calling the QEMU guest agent (`qemu-guest-agent`) inside the VM via `virsh`:
  #
  #   agent = GuestAgent.new(runner: VirshSession.new)
  #   agent.swap('Ubuntu')       # => #<ResourceUsage total=4GiB available=2.8GiB>
  #   agent.fs_usage('Ubuntu')   # => {"vda" => #<ResourceUsage 3.4G/15G (23%)>}
  #   agent.read_file('Ubuntu', '/proc/pressure/memory')   # the raw channel
  #
  # `domstats` cannot answer this. Its `pswpin`/`pswpout` are counters that only ever climb,
  # so they give a rate and never a level (see {MemoryStat#swap_out}); the level lives in the
  # guest's own `/proc/meminfo`, and the agent is the only channel to it needing nothing
  # installed in the guest that `virt-manager` doesn't already put there.
  #
  # Pair it with a {VirshSession}. One sample is three agent calls (open/read/close), each
  # ~13 ms of libvirtd+QMP+virtio-serial round-trip *plus* ~18 ms of process spawn on
  # {VirshSpawn} — that spawn, three times per VM per tick, is what makes the swap level a
  # session-only feature. See design/decisions.md D_guest_swap_level.
  #
  # Stateless, and loud: every failure raises, sorted into {Unavailable} (a guest that was
  # never going to answer — the normal state of a host with agent-less guests) and everything
  # else (an agent that replied with something it does not document). Polling a fleet through
  # this wants {GuestSampler}, which turns the first kind into a blank gauge and stops
  # asking a guest that keeps failing.
  #
  # Never on the UI thread: three RPCs against a sick guest is exactly the stall that must
  # never reach it. The tick polls through the session; a one-off read behind a progress
  # dialog goes through a {VirshSpawn} of its own ({Virsh#guest_storage}).
  class GuestAgent
    # The guest file the swap level is read from.
    # @return [String]
    MEMINFO_PATH = '/proc/meminfo'

    # The guest file holding which magic SysRq functions its keyboard may trigger.
    # @return [String]
    SYSRQ_PATH = '/proc/sys/kernel/sysrq'

    # How much of a guest file to ask for in one `guest-file-read`. Comfortably over the
    # ~2 KB `/proc/meminfo` runs to, so one read gets the whole file and there is no loop: a
    # short read fails {System::MemoryStat.parse}'s key check instead of quietly reporting
    # half a file.
    # @return [Integer]
    READ_BYTES = 16_384

    # Seconds `virsh` waits for one agent call — ~150x the ~13 ms a healthy call takes. The
    # ceiling that matters is {VirshSession::READ_TIMEOUT_SECONDS}: staying well under it
    # means a wedged `qemu-ga` surfaces as a `virsh` error, which leaves the session alive,
    # rather than as a read timeout, which kills and respawns the child.
    # @return [Integer]
    TIMEOUT_SECONDS = 2

    # The live XML's agent-channel state, as `virsh dumpxml --xpath` prints it: ` state="connected"`.
    # A node set, not `string(…)`, which `virsh` refuses as an incorrect xpath.
    # @return [String]
    CHANNEL_STATE_XPATH = "//devices/channel/target[@name=\"#{DomainConfig::AGENT_CHANNEL}\"]/@state".freeze

    # How the agent says a guest file is missing; {#exist?} answers `false` to it.
    # @return [String]
    MISSING_FILE = 'no such file or directory'

    # The failures a healthy host produces on its own, matched against the error message to
    # raise {Unavailable} rather than a bare error. In order: the agent is not up (a guest
    # mid-boot or mid-shutdown, or one that never had `qemu-guest-agent`), the domain has no
    # agent channel at all, it went away
    # mid-command, the RPC is blocked or absent (`guest-file-*` is in `BLOCK_RPCS` as
    # RHEL ships the agent), the VM stopped between the `domstats` snapshot and this
    # read, the guest simply has no `/proc/meminfo` — a non-Linux guest whose definition
    # never declared an OS, so {GuestOS} could not spare it this read (see {Cache#update}) —
    # and the guest refusing its agent the file, as Fedora's SELinux does `/etc/systemd`
    # (design/research.md R_qemu_ga_selinux).
    #
    # Matching libvirt's error text is fragile on purpose-limited grounds: it picks the
    # error *class* only, never the write-off, so a miss costs one `warn` line from whoever
    # is polling and a new libvirt phrasing cannot change what virtui does. See design/decisions.md
    # D_guest_agent_backoff.
    # @return [Array<String>]
    EXPECTED_FAILURES = ['guest agent is not responding', 'guest agent is not configured', 'guest agent disappeared',
                         'has not been found', 'domain is not running',
                         MISSING_FILE, 'permission denied'].freeze

    # Raised when this guest was never going to answer: no agent connected, the RPC blocked,
    # the domain gone, the file absent or refused ({EXPECTED_FAILURES}). A normal state of a healthy
    # host, so a caller may treat it as "no data" — unlike every other error out of this
    # class, each of which means the agent replied with something it does not document.
    class Unavailable < StandardError; end

    # @param runner [VirshSession, VirshSpawn] transport for the `qemu-agent-command` calls
    # @param timeout_seconds [Integer] per-call agent timeout (see {TIMEOUT_SECONDS})
    def initialize(runner:, timeout_seconds: TIMEOUT_SECONDS)
      @runner = runner
      @timeout_seconds = timeout_seconds
    end

    # The guest's swap occupancy, from its own `/proc/meminfo`.
    #
    # A level, unlike {MemoryStat#swap_out}: it falls when the guest faults pages back in or
    # frees the slots, which is what makes it the figure saying what a ballooned guest is
    # paying *now*.
    #
    # A guest with no swap device reports a `total` of 0 rather than nothing, since that is
    # what its `/proc/meminfo` says; only a failure to *read* is absent data, and that
    # raises.
    #
    # @param domain [String] VM name; must be running, or the agent call fails
    # @return [ResourceUsage] `SwapTotal` with `SwapFree` available
    # @raise [Unavailable] if the guest was never going to answer
    # @raise [RuntimeError] if the agent, or the file it returned, is not what it documents
    def swap(domain) = System::MemoryStat.parse(read_file(domain, MEMINFO_PATH)).swap

    # The guest's `kernel.sysrq`: which magic SysRq functions a key press may trigger.
    #
    #   agent.sysrq_mask('vt-ubuntu')   # => 176, Ubuntu's sync + remount + power-off
    #
    # @param domain [String] VM name; must be running, or the agent call fails
    # @return [Integer] `0` none, `1` all, otherwise a bitmask (see {MagicSysRq.refusal})
    # @raise [Unavailable] if the guest was never going to answer
    # @raise [RuntimeError] if the agent, or the file it returned, is not what it documents
    def sysrq_mask(domain)
      text = read_file(domain, SYSRQ_PATH)
      raise "#{domain}: #{SYSRQ_PATH} is not a number: #{text.inspect}" unless text.match?(/\A\d+\n?\z/)

      text.to_i
    end

    # How full the guest has filled each of its disks, from its mounted filesystems.
    #
    #   agent.fs_usage('vt-ubuntu')   # => {"vda" => #<ResourceUsage 3.4G/15G (23%)>}
    #
    # `virsh guestinfo --filesystem`, libvirt's wrapper over `guest-get-fsinfo`, rather than
    # the raw agent command: only libvirt can say which host target (`vda`) a guest disk is.
    # It takes no `--timeout` and waits on a hung agent for as long as it hangs, so a
    # `guest-ping` that does goes first (design/research.md R_guestinfo).
    #
    # @param domain [String] VM name; must be running, or the call fails
    # @return [Hash{String => ResourceUsage}] see {GuestStorage.fs_usage}
    # @raise [Unavailable] if the guest was never going to answer
    # @raise [RuntimeError] if `virsh` fails otherwise, or prints what it does not document
    def fs_usage(domain)
      agent_command(domain, 'guest-ping')
      guestinfo = begin
        @runner.query('guestinfo', domain, '--filesystem')
      rescue StandardError => e
        raise Unavailable, e.message if self.class.expected_failure?(e)

        raise
      end
      GuestStorage.fs_usage(guestinfo)
    end

    # Whether `qemu-ga` has the guest's end of the agent channel open, as libvirtd last saw it.
    #
    #   agent.connected?('vt-ubuntu')   # => false while booting, true from the second qemu-ga is up
    #
    # Answered by libvirtd from the live XML, never by the guest, so unlike every other read
    # here a wedged agent cannot stall it. See design/research.md R_domain_xml.
    #
    # @param domain [String] VM name
    # @return [Boolean] `false` also for a domain that is not running or has no agent channel
    # @raise [RuntimeError] if `virsh` fails, or prints a state it does not document
    def connected?(domain)
      state = @runner.query('dumpxml', domain, '--xpath', CHANNEL_STATE_XPATH).strip
      case state
      when 'state="connected"' then true
      when '', 'state="disconnected"' then false
      else raise "#{domain}: unexpected agent channel #{state.inspect}"
      end
    end

    # Reads one file from inside the guest, in three agent calls: open, read, close.
    #
    # Deliberately not `guest-exec`: reading a world-readable file needs neither remote root
    # exec nor a process spawned in the guest, and `guest-exec` is asynchronous — its reply
    # carries only a PID, so the output takes a second `guest-exec-status` round-trip that
    # cannot be issued until the guest process has exited. See design/decisions.md
    # D_guest_swap_level.
    #
    # @param domain [String] VM name
    # @param path [String] absolute path of the file, as the *guest* sees it
    # @param max_bytes [Integer] how much to read in the single `guest-file-read`
    # @return [String] the file's contents
    # @raise [Unavailable] if the guest was never going to answer this
    # @raise [RuntimeError] if the agent replies with something other than what it documents
    def read_file(domain, path, max_bytes: READ_BYTES)
      handle = agent_command(domain, 'guest-file-open', { path: path, mode: 'r' })
      raise "#{domain}: guest-file-open returned no handle: #{handle.inspect}" unless handle.is_a?(Integer)

      begin
        reply = agent_command(domain, 'guest-file-read', { handle: handle, count: max_bytes })
        b64 = reply.is_a?(Hash) ? reply['buf-b64'] : nil
        raise "#{domain}: guest-file-read gave no buf-b64: #{reply.inspect}" if b64.nil?

        # unpack1 over the base64 gem: core, and it tolerates the line breaks some agent
        # versions wrap a long payload in.
        b64.unpack1('m').force_encoding(Encoding::UTF_8)
      ensure
        close_quietly(domain, handle)
      end
    end

    # Whether a file exists in the guest; a symlink counts when its target does.
    #
    #   agent.exist?('vt-ubuntu', '/etc/systemd/system/timers.target.wants/fstrim.timer')   # => true
    #
    # Where {#read_file} folds a missing file into {Unavailable}, this tells it apart from a
    # guest that cannot answer, which still raises.
    #
    # @param domain [String] VM name
    # @param path [String] absolute path, as the *guest* sees it
    # @return [Boolean] `false` only when the guest says the file is not there
    # @raise [Unavailable] if the guest was never going to answer, or may not open the path:
    #   a `Permission denied` says nothing about whether it is there
    # @raise [RuntimeError] if the agent replies with something other than what it documents
    def exist?(domain, path)
      close_quietly(domain, agent_command(domain, 'guest-file-open', { path: path, mode: 'r' }))
      true
    rescue Unavailable => e
      raise unless e.message.downcase.include?(MISSING_FILE)

      false
    end

    # Closes a guest file handle, logging rather than raising if that fails.
    #
    # `qemu-ga` holds an open handle until the guest reboots and caps how many it hands out,
    # so leaking one per poll eventually stops the reads altogether — hence the `ensure`.
    # Never raises: a failed close must not mask the read error already on its way out.
    #
    # @param domain [String] VM name
    # @param handle [Integer] the handle from `guest-file-open`
    # @return [void]
    private def close_quietly(domain, handle)
      agent_command(domain, 'guest-file-close', { handle: handle })
    rescue StandardError => e
      # A guest shutting down between the open and the close leaks a handle it is about to
      # destroy anyway, and that is the common way to get here.
      reason = e.message.lines.first&.strip
      $log.public_send(e.is_a?(Unavailable) ? :debug : :warn,
                       "#{domain}: leaked guest file handle #{handle}: #{reason}")
    end

    # Runs one guest-agent command and returns its `return` member.
    #
    # @param domain [String] VM name
    # @param execute [String] the agent command, e.g. `guest-file-open`
    # @param arguments [Hash, nil] its arguments, or `nil` for a command taking none
    # @return [Object] the reply's `return` member — an Integer handle, or a Hash
    # @raise [Unavailable] if the failure is one a healthy host produces on its own
    # @raise [RuntimeError] if `virsh` failed, the reply is not JSON, or the agent answered
    #   with an `error` member
    private def agent_command(domain, execute, arguments = nil)
      command = { execute: execute }
      command[:arguments] = arguments unless arguments.nil?
      # JSON.generate, never interpolation: the payload is nothing but nested quotes, and
      # hand-escaping it is what breaks first. Both transports carry it as-is —
      # {VirshSession.quote}'s single quotes are what keep virsh's tokenizer off the
      # backslashes.
      raw = @runner.query('qemu-agent-command', domain, JSON.generate(command),
                          '--timeout', @timeout_seconds.to_s)
      reply = parse_reply(domain, execute, raw)
      # Delivery is not the guest's success: a blocked RPC or a missing file comes back as a
      # well-formed reply carrying `error`, and reading that as data is how a refusal turns
      # into a wrong number.
      raise "#{domain}: #{execute} failed: #{reply['error']}" if reply.key?('error')
      raise "#{domain}: #{execute} returned no 'return': #{raw[0, 200].inspect}" unless reply.key?('return')

      reply['return']
    rescue StandardError => e
      # Classified here, at the one place that talks to libvirt: the error text is this
      # class's business, and every caller above wants the answer as a type.
      raise Unavailable, e.message if self.class.expected_failure?(e)

      raise
    end

    # @param domain [String] VM name, for the error message
    # @param execute [String] the agent command, for the error message
    # @param raw [String] the reply as `virsh` printed it
    # @return [Hash{String => Object}] the parsed reply
    # @raise [RuntimeError] if it is not a JSON object
    private def parse_reply(domain, execute, raw)
      reply = JSON.parse(raw)
      raise "#{domain}: #{execute} replied with #{reply.class}: #{raw[0, 200].inspect}" unless reply.is_a?(Hash)

      reply
    rescue JSON::ParserError => e
      raise "#{domain}: #{execute} gave an unparseable reply (#{e.message}): #{raw[0, 200].inspect}"
    end

    # Also classifies `virsh guestinfo`, which fails through the same agent ({Virsh#guest_storage}).
    # @param error [StandardError] the failure to classify
    # @return [Boolean] whether this is a failure a healthy host produces on its own (see
    #   {EXPECTED_FAILURES}), and so belongs in an {Unavailable}
    def self.expected_failure?(error)
      message = error.message.downcase
      EXPECTED_FAILURES.any? { |it| message.include?(it) }
    end
  end
end
