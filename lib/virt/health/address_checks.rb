# frozen_string_literal: true

module Virt
  class Health
    # The checks of who can take the VM's addresses, for one {Health.assess}:
    #
    #   ✗ 192.168.124.133    the host sends this address's traffic to 02:00:00:c0:ff:ee, which no VM here has
    #   ! 52:54:00:85:92:44  no address filter: this VM can take any other VM's address on default
    #   ! virbr0             vt-ubuntu, vt-bios (stopped), port tap0 can take this VM's address
    #   ! virbr0             any local user can put a port on it through qemu-bridge-helper
    #
    # One finding per iface, saying whether `clean-traffic` pins it to its own address; one or
    # two per bridge, saying who else could take that address. A filter restrains only the VM it
    # is on, so this VM's address is safe only when every other port of its bridge is pinned to
    # an address of its own (design/decisions.md D_clean_traffic).
    class AddressChecks
      # @param live [DomainConfig]
      # @param network [HostNetwork]
      def initialize(live, network)
        @live = live
        @network = network
      end

      # @return [Array<Finding>] traffic going elsewhere first, then the interfaces, then the
      #   bridges; none for an interface with no shared link, such as `user` or `direct`, or on
      #   a network libvirt no longer has
      def findings
        judged = []
        lan = []
        @live.interfaces.each do |iface|
          net = @network.network_of(iface)
          if net&.own_bridge? then judged << [iface, net]
          elsif net || iface.type == 'bridge' then lan << iface
          end
        end
        judged.filter_map { misdirected(*_1) } + judged.map { judge(*_1) } + lan.map { bridged(_1) } +
          judged.map(&:last).uniq.flat_map { bridge(_1) }
      end

      private

      # @param iface [DomainConfig::Interface]
      # @return [Boolean] whether its filter keeps it to an address of its own
      def pinned?(iface) = iface.filter == CleanTraffic::FILTER && !iface.filter_ips.empty?

      # @param net [NetworkConfig]
      # @return [Hash{String => Array<DomainConfig::Interface>}] the other VMs' interfaces on it
      def others(net)
        @network.interfaces.except(@live.name)
                .transform_values { |list| list.select { @network.network_of(_1) == net } }
                .reject { |_vm, list| list.empty? }
      end

      # @param mac [String]
      # @return [String, nil] the VM with an interface of that MAC
      def vm_with(mac) = @network.interfaces.find { |_vm, list| list.any? { _1.mac == mac } }&.first

      # @param iface [DomainConfig::Interface]
      # @param net [NetworkConfig]
      # @return [Array<String>] the addresses DHCP gives it: its lease, then its reservation;
      #   empty for a stopped VM with no reservation, or a guest that sets its own
      def own_addresses(iface, net)
        [@network.leases[iface.mac], net.reservations.find { _1.mac == iface.mac }&.ip].compact.uniq
      end

      # @param iface [DomainConfig::Interface]
      # @param net [NetworkConfig]
      # @return [Finding, nil] an `:error` when the host's neighbour entry for the running VM's
      #   address holds another MAC: what the address checks exist to prevent, happening now
      def misdirected(iface, net)
        address = @network.leases[iface.mac] || iface.filter_ips.first
        mac = @live.running && address && @network.neighbours[address]
        return nil if !mac || mac == iface.mac

        owner = vm_with(mac)
        Finding.new(:error, address,
                    "the host sends this address's traffic to #{mac}#{owner ? " (#{owner})" : ', which no VM here has'}, " \
                    "not to this VM on #{net.name}", "see #{SECURITY_URL}")
      end

      # @param iface [DomainConfig::Interface]
      # @param net [NetworkConfig]
      # @return [Finding]
      def judge(iface, net)
        mac = iface.mac
        if iface.filter.nil?
          pin_warning(iface, net, "no address filter: this VM can take any other VM's address on #{net.name}")
        elsif iface.filter != CleanTraffic::FILTER
          Finding.new(:note, mac, "filter #{iface.filter}: virtui judges only #{CleanTraffic::FILTER}", "see #{SECURITY_URL}")
        elsif iface.filter_ips.empty?
          pin_warning(iface, net, "#{CleanTraffic::FILTER} without an IP: it lets the VM take the first address it " \
                                  "uses, another VM's included")
        elsif (stray = stray_pin(iface, net))
          pin_warning(iface, net, stray)
        elsif (shared = shared_address(iface, net))
          address, vm = shared
          fix = if own_addresses(iface, net).include?(address) then "Health check #{vm}, and pin it to its own address"
                else "give one of them another address; see #{SECURITY_URL}"
                end
          Finding.new(:warning, mac, "#{address} is pinned on #{vm} too: either VM can take it", fix)
        else
          Finding.new(:ok, mac, "#{CleanTraffic::FILTER} pins #{iface.filter_ips.join(', ')}", nil)
        end
      end

      # @param iface [DomainConfig::Interface]
      # @param net [NetworkConfig]
      # @return [Array(String, String), nil] an address it pins that another VM on `net` pins
      #   too, and that VM; libvirt accepts the same `IP` on two interfaces
      def shared_address(iface, net)
        others(net).each do |vm, list|
          shared = iface.filter_ips & list.flat_map(&:filter_ips)
          return [shared.first, vm] unless shared.empty?
        end
        nil
      end

      # What is wrong with a pin to an address that is not the VM's own: one DHCP reserves for
      # another MAC, as a clone keeps its original's (design/research.md R_clean_traffic), or
      # not the one DHCP gives it.
      #
      #   pinned to vt-fedora's address 192.168.124.133, not its own 192.168.124.106: it has no
      #   network, and can take vt-fedora's
      #
      # @param iface [DomainConfig::Interface] one {CleanTraffic::FILTER} pins to some address
      # @param net [NetworkConfig]
      # @return [String, nil] `nil` when it is pinned to its own address, or virtui cannot tell
      def stray_pin(iface, net)
        own = own_addresses(iface, net)
        off = !own.empty? && !own.intersect?(iface.filter_ips)
        reserved = net.reservations.find { _1.mac != iface.mac && iface.filter_ips.include?(_1.ip) }
        return nil unless off || reserved

        owner = reserved && (vm_with(reserved.mac) || reserved.mac)
        harm = if off && owner then "it has no network, and can take #{owner}'s"
               elsif off then 'it has no network'
               else 'it can take it'
               end
        "pinned to #{owner ? "#{owner}'s address #{reserved.ip}" : iface.filter_ips.join(', ')}" \
          "#{", not its own #{own.first}" if off}: #{harm}"
      end

      # A warning whose fix pins the interface to its own address, in place of any pin it has;
      # virtui runs that fix only where it can know the address and reserve it
      # (design/decisions.md D_clean_traffic).
      # @param iface [DomainConfig::Interface]
      # @param net [NetworkConfig]
      # @param text [String]
      # @return [Finding]
      def pin_warning(iface, net, text)
        mac = iface.mac
        address = own_addresses(iface, net).first
        taken = address && net.reservations.find { _1.ip == address && _1.mac != mac }
        fix, remedy =
          if !@network.clean_traffic then ["install libvirt's nwfilter definitions (libvirt-daemon-config-nwfilter)", nil]
          elsif !net.dhcp then ["pin its address with #{CleanTraffic::FILTER} and an IP parameter; see #{SECURITY_URL}", nil]
          elsif address.nil? && !@live.running then ['start the VM, so that virtui learns its address', nil]
          elsif address.nil? then ["it has no DHCP lease: pin its address by hand; see #{SECURITY_URL}", nil]
          elsif taken then ["#{address} is reserved for #{taken.mac} in #{net.name}'s DHCP; see #{SECURITY_URL}", nil]
          else ["reserve #{address} for it in #{net.name}'s DHCP, and pin it with #{CleanTraffic::FILTER}", :clean_traffic]
          end
        Finding.new(:warning, mac, text, fix, remedy)
      end

      # @param iface [DomainConfig::Interface] on a bridge or network libvirt does not own
      # @return [Finding]
      def bridged(iface)
        Finding.new(:note, iface.mac,
                    "on #{iface.bridge || iface.source}, a LAN: any machine there can take its address",
                    "see #{SECURITY_URL}")
      end

      # @param net [NetworkConfig] one with {NetworkConfig#own_bridge?}
      # @return [Array<Finding>] who else on its bridge could take this VM's address — a VM
      #   unpinned or pinned to that address, a port no VM has — and whether any local user
      #   could join them
      def bridge(net)
        bridge = net.bridge
        mine = @live.interfaces.select { @network.network_of(_1) == net }.flat_map { own_addresses(_1, net) }
        exposed = others(net).filter_map do |vm, list|
          next if list.all? { pinned?(_1) && !_1.filter_ips.intersect?(mine) }

          list.any?(&:target) ? vm : "#{vm} (stopped)"
        end
        # libvirt before 6.x kept the bridge's MAC with a dummy port of this name.
        known = @network.interfaces.values.flatten.map(&:target) + ["#{bridge}-nic"]
        foreign = @network.ports.fetch(bridge, []) - known
        findings = [if exposed.empty? && foreign.empty?
                      Finding.new(:ok, bridge, "no other VM or port on it can take this VM's address", nil)
                    else
                      Finding.new(:warning, bridge,
                                  "#{(exposed + foreign.map { "port #{_1}" }).join(', ')} can take this VM's address",
                                  bridge_fix(exposed, foreign))
                    end]
        helper = @network.bridge_helper
        if helper&.open_to_all?(bridge)
          findings << Finding.new(:warning, bridge,
                                  "any local user can put a port on it through #{File.basename(helper.path)}",
                                  "remove its allow line from #{BridgeHelper::CONFIG}; see #{SECURITY_URL}")
        end
        findings
      end

      # @param exposed [Array<String>] the VMs that can take the address
      # @param foreign [Array<String>] the ports no VM here has
      # @return [String]
      def bridge_fix(exposed, foreign)
        [('Health check each VM, and pin its address' unless exposed.empty?),
         ("a port no VM here has is another user's VM; see #{SECURITY_URL}" unless foreign.empty?)].compact.join('; ')
      end
    end
  end
end
