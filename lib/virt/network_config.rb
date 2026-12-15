# frozen_string_literal: true

require 'rexml/document'

module Virt
  # What a libvirt network is defined as, from `virsh net-dumpxml`:
  #
  #   net = NetworkConfig.from_xml(File.read('spec/virt/net-dumpxml_default.xml'))
  #   net.bridge                   # => "virbr0"
  #   net.own_bridge?              # => true: a NAT network, not a LAN's bridge
  #   net.reservations.first.ip    # => "192.168.124.133"
  #
  # @!attribute [r] name
  #   @return [String]
  # @!attribute [r] forward
  #   @return [String, nil] `<forward mode=>`: `nat`, `route`, `open`, `bridge`, …; `nil` for an
  #     isolated network
  # @!attribute [r] bridge
  #   @return [String, nil] the host bridge; `nil` for a mode with none, such as `hostdev`
  # @!attribute [r] dhcp
  #   @return [Boolean] whether libvirt's dnsmasq hands out IPv4 addresses on it
  # @!attribute [r] reservations
  #   @return [Array<Reservation>] the fixed addresses its DHCP hands out, by MAC
  class NetworkConfig < Data.define(:name, :forward, :bridge, :dhcp, :reservations)
    # One `<dhcp><host mac= ip=>`.
    # @!attribute [r] mac
    #   @return [String]
    # @!attribute [r] ip
    #   @return [String]
    Reservation = Data.define(:mac, :ip)

    # Parses a network definition.
    #
    # @param xml [String] what `virsh net-dumpxml` printed
    # @return [NetworkConfig]
    # @raise [ArgumentError] if `xml` is not a well-formed `<network>`
    def self.from_xml(xml)
      network = begin
        REXML::Document.new(xml).root
      rescue REXML::ParseException => e
        raise ArgumentError, "unparseable network XML: #{e.message.lines.first&.strip}"
      end
      raise ArgumentError, "not a network definition: #{xml[0, 100].inspect}" unless network&.name == 'network'

      forward = network.elements['forward']
      # IPv6 has its own <ip family='ipv6'><dhcp>, with hosts keyed by id rather than MAC.
      ipv4 = network.get_elements('ip').reject { _1.attributes['family'] == 'ipv6' }
      new(name: network.elements['name'].text,
          # A bare <forward/> is NAT, libvirt's default mode.
          forward: forward && (forward.attributes['mode'] || 'nat'),
          bridge: network.elements['bridge']&.attributes&.[]('name'),
          dhcp: ipv4.any? { _1.elements['dhcp'] },
          reservations: ipv4.flat_map { _1.get_elements('dhcp/host') }
                            .select { _1.attributes['mac'] && _1.attributes['ip'] }
                            .map { Reservation.new(_1.attributes['mac'], _1.attributes['ip']) })
    end

    # Whether libvirt owns this network's bridge, rather than joining a LAN: only then is who
    # sits on it the host's to decide.
    # @return [Boolean]
    def own_bridge? = [nil, 'nat', 'route', 'open'].include?(forward) && !bridge.nil?
  end
end
