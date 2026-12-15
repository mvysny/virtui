# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::CleanTraffic do
  let(:inactive) { File.read('spec/virt/dumpxml_vt-ubuntu-inactive.xml') }

  # update-device matches the interface by MAC; the filter is the only change.
  it 'adds the filter to the interface with that MAC' do
    xml = described_class.interface_xml(inactive, '52:54:00:cc:79:16', '192.168.124.32')
    interface = Virt::DomainConfig.from_xml('<domain><name>x</name><os><type>hvm</type></os><vcpu>1</vcpu>' \
                                            "<memory>1</memory><devices>#{xml}</devices></domain>").interfaces.first
    assert_equal ['52:54:00:cc:79:16', 'default', 'clean-traffic', ['192.168.124.32']],
                 [interface.mac, interface.network, interface.filter, interface.filter_ips]
  end

  it 'replaces a filter already there' do
    learning = inactive.sub("<model type='virtio'/>", "<model type='virtio'/><filterref filter='no-ip-spoofing'/>")
    xml = described_class.interface_xml(learning, '52:54:00:cc:79:16', '192.168.124.32')
    assert_equal 1, xml.scan('<filterref').size
    refute_includes xml, 'no-ip-spoofing'
  end

  it 'raises for a MAC the definition does not have' do
    assert_raises(ArgumentError) { described_class.interface_xml(inactive, '52:54:00:00:00:00', '192.168.124.32') }
  end
end
