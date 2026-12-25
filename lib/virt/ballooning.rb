# frozen_string_literal: true

module Virt
  # Auto-scales the memory of every VM via libvirt ballooning, delegating per-VM decisions
  # to one {BallooningVM} each. Each VM must have ballooning support installed and enabled
  # (see README).
  #
  # Reads from {Cache} and issues memory changes through it. UI-thread-confined.
  class Ballooning
    # @param virt_cache [Cache] the runtime cache to read VM data from and act through
    # @param config [Config::Ballooning] handed to every {BallooningVM}
    # @param connections [Config::Connections] whether a VM starts enabled, by its connection
    def initialize(virt_cache, config: Config::Ballooning.new, connections: Config::Connections.new)
      @virt_cache = virt_cache
      @config = config
      @connections = connections
      # Hash{String => BallooningVM}, keyed by VM name
      @ballooning = {}
    end

    # Runs one control step for every VM in {Cache}, giving a new one its ballooner, then
    # debug-logs the outcome. Call every ~2 seconds.
    #
    # A VM that is gone keeps its ballooner: its connection may only be down ({Fleet#domain_data}),
    # and coming back must not turn on again the ballooning a user turned off. It may equally have
    # been rebooted meanwhile, so nothing else is kept ({BallooningVM#gone}).
    #
    # @return [void]
    def update
      domains = @virt_cache.domains
      @ballooning.except(*domains).each_value(&:gone)
      domains.each do |vm|
        @ballooning[vm] ||= BallooningVM.new(@virt_cache, vm, config: @config,
                                                              enabled: @connections.of(Fleet.split(vm).first).ballooning)
        @ballooning[vm].update
      end
      log_statuses
    end

    # Debug-logs the status of every running VM's ballooner.
    # @return [void]
    def log_statuses
      $log.debug do
        statuses = @ballooning.slice(*@virt_cache.domains).filter do |_vmid, ballooning|
          ballooning.was_running?
        end
        statuses = statuses.map { |vmid, ballooning| "#{vmid}: #{ballooning.status.text}" }.join "\n"
        "Ballooning: #{statuses}"
      end
    end

    # @param vm_name [String] VM name
    # @return [BallooningVM::Status, nil] the VM's {BallooningVM#standing} decision, or `nil`
    #   if the VM is unknown
    def standing(vm_name)
      @ballooning[vm_name]&.standing
    end

    # @param vm_name [String] VM name
    # @return [Boolean] whether automatic ballooning is currently enabled for the VM
    #   (`false` if the VM is unknown)
    def enabled?(vm_name)
      @ballooning[vm_name]&.enabled? || false
    end

    # Manually enables or disables automatic ballooning for one VM.
    #
    # @param vm_name [String] VM name
    # @param enabled [Boolean] `true` to enable, `false` to disable
    # @return [void]
    def enabled(vm_name, enabled)
      @ballooning[vm_name].enabled = !!enabled
    end

    # Flips the enabled state of one VM's ballooning.
    # @param vm_name [String] VM name
    # @return [void]
    def toggle_enable(vm_name)
      enabled(vm_name, !enabled?(vm_name))
    end
  end
end
