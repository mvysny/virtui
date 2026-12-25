# frozen_string_literal: true

module Virt
  # The VMs of several libvirt connections as one backend, answering what {Virsh} answers. Every
  # VM is known by its connection's label and its name, since two connections may each have a VM of
  # the same name:
  #
  #   fleet = Fleet.new('system' => Virsh.connect('qemu:///system'), 'session' => Virsh.connect('qemu:///session'))
  #   fleet.domain_data.keys             # => ["system / vt-ubuntu", "session / horda-gateway"]
  #   fleet.start('session / horda-gateway')
  #
  # Everything above ({Cache}, {Ballooning}, the UI) treats that id as an opaque name; only this
  # class takes it apart, and hands a connection the bare name libvirt knows. The label is there
  # even with one connection, or a VM of the same name appearing later would rename the first one
  # under an open menu. See design/decisions.md D_fleet.
  #
  # As thread-safe as the {Virsh}es in it, except {#domain_data} and the {POLLED} calls: those are
  # the timer thread's.
  class Fleet
    # libvirt refuses a `/` in a VM's name, so the first one always ends the label.
    # @return [String]
    SEPARATOR = ' / '

    # The calls about one VM, named by their first argument, which go to its connection as they
    # are: see {Virsh} for what each does.
    # @return [Array<Symbol>]
    ROUTED = %i[
      guest_swap guest_fs_usage guest_sysrq_mask guest_os ip_address forget_guest revive_guest
      set_mem_stats_period set_actual domain_config autostart? guest_storage health host_network
      protect_address enable_free_page_reporting enable_discard volume resize_volume root_grow_plan
      grow_root start shutdown reboot reset force_off sysrq_power_off sysrq_reboot open_viewer
    ].freeze

    # The {ROUTED} calls every tick makes, which go through the connection's {Lane}: a libvirt that
    # hangs must not hold up the other connections' VMs.
    # @return [Array<Symbol>]
    POLLED = %i[guest_swap guest_fs_usage guest_sysrq_mask guest_os ip_address forget_guest revive_guest].freeze

    # @param label [String] a connection's label; holds no `/`
    # @param name [String] the VM's name in libvirt
    # @return [String] the VM's id, e.g. `system / vt-ubuntu`
    def self.id(label, name) = "#{label}#{SEPARATOR}#{name}"

    # @param id [String] a VM's id; a bare name, as {VMEmulator} has, is one with no label
    # @return [Array(String, String), Array(nil, String)] the label and the name
    def self.split(id)
      label, name = id.split(SEPARATOR, 2)
      name.nil? ? [nil, id] : [label, name]
    end

    # @param backends [Hash{String => Virsh}] by label, in the order they are polled
    # @param deadline [Float] seconds one polled read may take (see {Lane})
    # @raise [ArgumentError] with none, or a label holding a `/`
    def initialize(backends, deadline = Lane::DEADLINE_SECONDS)
      raise ArgumentError, 'no connections' if backends.empty?

      bad = backends.keys.find { _1.include?('/') }
      raise ArgumentError, "a label cannot hold a '/': #{bad}" if bad

      @backends = backends
      # Hash{String => Lane}, by label.
      @lanes = backends.transform_values { Lane.new(deadline: deadline) }
      # Hash{String => true}: the labels whose last poll failed, so an outage is logged once.
      @down = {}
    end

    ROUTED.each do |call|
      define_method(call) do |id, *args, **options|
        label, name = self.class.split(id)
        backend = @backends[label] || raise("no connection for VM '#{id}'")
        answer = -> { backend.public_send(call, name, *args, **options) }
        POLLED.include?(call) ? @lanes[label].run(&answer) : answer.call
      end
    end

    # Every connection's VMs. One that fails or hangs is logged, once per outage, and its VMs are
    # left out until it answers again, so that it does not take the others down with it.
    #
    # @return [Hash{String => DomainData}] by VM id, which is also its {DomainInfo#name}
    # @raise [RuntimeError] if every connection fails: the last one's error
    def domain_data
      error = nil
      answers = @backends.filter_map do |label, backend|
        data = @lanes[label].run { backend.domain_data }
        $log.info("#{label}: libvirt answers again") if @down.delete(label)
        [label, data]
      rescue StandardError => e
        $log.error("#{label}: libvirt does not answer, so its VMs are not shown: #{e.message.strip}") unless @down[label]
        @down[label] = true
        error = e
        nil
      end
      raise error if answers.empty?

      answers.flat_map { |label, data| data.map { |name, it| labelled(label, name, it) } }.to_h
    end

    # The host's CPU topology, from the first connection that answers: they are all this host's.
    #
    # @return [CpuInfo]
    # @raise [RuntimeError] if none does: the last one's error
    def hostinfo
      error = nil
      @backends.each do |label, backend|
        return @lanes[label].run { backend.hostinfo }
      rescue StandardError => e
        # Not logged here: {#domain_data} polls the same connection next, and says so.
        error = e
      end
      raise error
    end

    # @return [Boolean] see {Virsh#virt_xml_available?}
    def virt_xml_available? = @backends.each_value.first.virt_xml_available?

    # @return [void]
    def close
      @lanes.each_value(&:close)
      @backends.each_value(&:close)
    end

    # @param label [String]
    # @param name [String]
    # @param data [DomainData]
    # @return [Array(String, DomainData)] the VM's id, and its data renamed to it
    private def labelled(label, name, data)
      id = self.class.id(label, name)
      [id, data.with(info: data.info.with(name: id))]
    end
  end
end
