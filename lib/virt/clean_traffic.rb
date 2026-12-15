# frozen_string_literal: true

require 'rexml/document'

module Virt
  # libvirt's `clean-traffic` nwfilter, which pins an interface to the addresses its `IP`
  # parameters name: the VM can then send from no other, so it cannot take another VM's
  # address (design/research.md R_clean_traffic).
  module CleanTraffic
    # The filter's name.
    # @return [String]
    FILTER = 'clean-traffic'

    # One interface of a definition, with the filter pinning it to `ip`: what `virsh
    # update-device` takes.
    #
    #   CleanTraffic.interface_xml(inactive_xml, '52:54:00:cc:79:16', '192.168.124.32')
    #   # => "<interface type='network'>…<filterref filter='clean-traffic'>
    #   #       <parameter name='IP' value='192.168.124.32'/></filterref></interface>"
    #
    # Take it from `dumpxml --inactive`: the live one carries the target, the alias and the
    # port id, which a persistent definition must not get.
    #
    # @param domain_xml [String] the domain's definition
    # @param mac [String] the interface's MAC
    # @param ip [String] the address to pin it to
    # @return [String] the `<interface>` element; an existing `<filterref>` is replaced
    # @raise [ArgumentError] if the definition has no interface with that MAC
    def self.interface_xml(domain_xml, mac, ip)
      interface = REXML::Document.new(domain_xml).root.get_elements('devices/interface')
                                 .find { _1.elements['mac']&.attributes&.[]('address') == mac }
      raise ArgumentError, "no interface with MAC #{mac}" if interface.nil?

      interface.delete_element('filterref')
      filter = interface.add_element('filterref', 'filter' => FILTER)
      filter.add_element('parameter', 'name' => 'IP', 'value' => ip)
      interface.to_s
    end
  end
end
