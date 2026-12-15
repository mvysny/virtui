# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::NetworkConfig do
  # Recorded after `net-update default add ip-dhcp-host` reserved vt-fedora's address.
  it "reads libvirt's default network" do
    net = described_class.from_xml(File.read('spec/virt/net-dumpxml_default.xml'))
    assert_equal ['default', 'nat', 'virbr0', true], [net.name, net.forward, net.bridge, net.dhcp]
    assert_equal [Virt::NetworkConfig::Reservation.new('52:54:00:85:92:44', '192.168.124.133')], net.reservations
    assert net.own_bridge?
  end

  it 'reads an isolated network as one libvirt owns, and a bridged one as a LAN' do
    isolated = described_class.from_xml("<network><name>iso</name><bridge name='virbr1'/></network>")
    assert_nil isolated.forward
    assert isolated.own_bridge?
    refute isolated.dhcp
    lan = described_class.from_xml("<network><name>lan</name><forward mode='bridge'/><bridge name='br0'/></network>")
    refute lan.own_bridge?
  end

  # libvirt's default mode, when <forward> names none.
  it 'reads a bare forward as NAT' do
    assert_equal 'nat', described_class.from_xml("<network><name>n</name><forward/><bridge name='virbr2'/></network>").forward
  end

  it "skips IPv6's DHCP, whose hosts have no MAC" do
    xml = "<network><name>n</name><bridge name='virbr3'/><ip family='ipv6' address='fd00::1' prefix='64'>" \
          "<dhcp><host id='0:3:0:1:0:16:3e:11:22:33' ip='fd00::5'/></dhcp></ip></network>"
    net = described_class.from_xml(xml)
    refute net.dhcp
    assert_empty net.reservations
  end

  it 'raises on what is not a network' do
    assert_raises(ArgumentError) { described_class.from_xml('<domain><name>x</name></domain>') }
    assert_raises(ArgumentError) { described_class.from_xml('<network><name>x</') }
  end
end
