# frozen_string_literal: true

module Virt
  # Everything beyond one VM's definition that decides who can take its address: the libvirt
  # networks, every VM's interfaces, who sits on each bridge, and what the host believes. The
  # input of {Health.assess}'s address checks:
  #
  #   net = virsh.host_network('vt-fedora')
  #   net.ports['virbr0']                  # => ["vnet0", "vnet1", "tap0"]
  #   net.neighbours['192.168.124.133']    # => "52:54:00:85:92:44"
  #
  # @!attribute [r] networks
  #   @return [Array<NetworkConfig>] every libvirt network, active or not
  # @!attribute [r] interfaces
  #   @return [Hash{String => Array<DomainConfig::Interface>}] every VM's, by VM name: a running
  #     VM's live ones, with their taps, a stopped VM's persistent ones
  # @!attribute [r] ports
  #   @return [Hash{String => Array<String>}] each bridge's ports, by bridge
  # @!attribute [r] neighbours
  #   @return [Hash{String => String}] the host's resolved IPv4 neighbours on those bridges:
  #     address → MAC
  # @!attribute [r] leases
  #   @return [Hash{String => String}] the VM's DHCP leases from libvirt: MAC → address
  # @!attribute [r] clean_traffic
  #   @return [Boolean] whether the host defines the `clean-traffic` nwfilter
  # @!attribute [r] bridge_helper
  #   @return [BridgeHelper, nil] `nil` when QEMU's bridge helper is not installed
  class HostNetwork < Data.define(:networks, :interfaces, :ports, :neighbours, :leases, :clean_traffic,
                                  :bridge_helper)
    # `/proc/net/arp`'s complete flag: the entry holds a MAC.
    # @return [Integer]
    ATF_COM = 0x2

    # The resolved neighbours on some devices, from `/proc/net/arp`.
    #
    # @param proc_net_arp [String] the file
    # @param devices [Array<String>] the bridges to keep
    # @return [Hash{String => String}] address → MAC
    # @raise [RuntimeError] on a row without the file's six columns
    def self.neighbours(proc_net_arp, devices)
      proc_net_arp.lines.drop(1).filter_map do |line|
        address, _type, flags, mac, _mask, device = line.split
        raise "unparseable /proc/net/arp row: #{line.inspect}" if device.nil?

        [address, mac] if devices.include?(device) && flags.to_i(16).anybits?(ATF_COM)
      end.to_h
    end

    # The IPv4 leases in a `virsh -q domifaddr --source lease` table.
    #
    # @param domifaddr [String] the table; a further address of an interface has `-` for its
    #   name and MAC (design/research.md R_virsh_domifaddr)
    # @return [Hash{String => String}] MAC → address, the first IPv4 one of each
    # @raise [RuntimeError] on a row without the table's four columns
    def self.leases(domifaddr)
      mac = nil
      domifaddr.lines.reject { _1.strip.empty? }.each_with_object({}) do |line, leases|
        _name, row_mac, protocol, address = line.split
        raise "unparseable domifaddr row: #{line.inspect}" if address.nil?

        mac = row_mac unless row_mac == '-'
        leases[mac] ||= address.split('/').first if protocol == 'ipv4'
      end
    end

    # The network an interface is on, by name or by its bridge: a `type='bridge'` interface
    # may sit straight on a libvirt network's bridge.
    # @param iface [DomainConfig::Interface]
    # @return [NetworkConfig, nil] `nil` for one on no libvirt network
    def network_of(iface)
      networks.find { _1.name == iface.network } ||
        (iface.bridge && networks.find { _1.bridge == iface.bridge })
    end
  end
end
