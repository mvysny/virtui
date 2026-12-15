# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::HostNetwork do
  # Recorded on a dev box that is itself a VM: its own uplink, enp1s0, is in the table too.
  it "reads the host's neighbours on the bridges asked for" do
    arp = File.read('spec/virt/proc_net_arp.txt')
    assert_equal({ '192.168.124.133' => '52:54:00:85:92:44', '192.168.124.32' => '52:54:00:10:0c:e1' },
                 described_class.neighbours(arp, ['virbr0']))
  end

  it 'skips a neighbour not yet resolved' do
    arp = "IP address       HW type     Flags       HW address            Mask     Device\n" \
          "192.168.124.9    0x1         0x0         00:00:00:00:00:00     *        virbr0\n"
    assert_empty described_class.neighbours(arp, ['virbr0'])
  end

  it 'reads the leases by MAC' do
    assert_equal({ '52:54:00:85:92:44' => '192.168.124.133' },
                 described_class.leases(File.read('spec/virt/domifaddr_lease_vt-fedora.txt')))
    assert_empty described_class.leases('')
  end

  # A further address of the same interface has `-` for its name and MAC.
  it 'keeps the first IPv4 lease of an interface with several' do
    table = " vnet0   52:54:00:85:92:44   ipv6   fd00::5/64\n -       -                   ipv4   192.168.124.133/24\n"
    assert_equal({ '52:54:00:85:92:44' => '192.168.124.133' }, described_class.leases(table))
  end

  it 'finds the network of an interface by name, or by the bridge it sits on' do
    default = Virt::NetworkConfig.from_xml(File.read('spec/virt/net-dumpxml_default.xml'))
    net = described_class.new(networks: [default], interfaces: {}, ports: {}, neighbours: {}, leases: {},
                              clean_traffic: true, bridge_helper: nil)
    interface = Virt::DomainConfig.from_xml(File.read('spec/virt/dumpxml_vt-ubuntu-inactive.xml')).interfaces.first
    assert_same default, net.network_of(interface)
    assert_same default, net.network_of(interface.with(type: 'bridge', network: nil, bridge: 'virbr0'))
    assert_nil net.network_of(interface.with(type: 'bridge', network: nil, bridge: 'br0'))
  end
end
