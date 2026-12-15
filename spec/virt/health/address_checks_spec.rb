# frozen_string_literal: true

require_relative '../../spec_helper'

describe Virt::Health::AddressChecks do
  def config(name) = Virt::DomainConfig.from_xml(File.read("spec/virt/dumpxml_#{name}.xml"))

  # vt-fedora's interface is pinned to 192.168.124.133 on port vnet0; vt-ubuntu's has no filter,
  # on vnet8. The network reserves .133 for vt-fedora.
  let(:fedora) { config('vt-fedora-clean-traffic') }
  let(:ubuntu) { config('vt-ubuntu') }
  let(:fedora_mac) { '52:54:00:85:92:44' }
  let(:ubuntu_mac) { '52:54:00:cc:79:16' }
  let(:default) { Virt::NetworkConfig.from_xml(File.read('spec/virt/net-dumpxml_default.xml')) }

  # @return [Virt::HostNetwork] vt-fedora and vt-ubuntu running on `default`, unless told otherwise
  def network(interfaces: { 'vt-fedora' => fedora.interfaces, 'vt-ubuntu' => ubuntu.interfaces },
              ports: %w[vnet0 vnet8], neighbours: {}, leases: {}, clean_traffic: true, bridge_helper: nil,
              networks: [default])
    Virt::HostNetwork.new(networks: networks, interfaces: interfaces, ports: { 'virbr0' => ports },
                          neighbours: neighbours, leases: leases, clean_traffic: clean_traffic,
                          bridge_helper: bridge_helper)
  end

  def findings(live, network) = described_class.new(live, network).findings

  def rows(findings) = findings.map { [_1.severity, _1.subject] }

  context 'a VM with no filter' do
    let(:checked) { findings(ubuntu, network(leases: { ubuntu_mac => '192.168.124.32' })) }

    it 'warns that it can take any address, and offers to pin the one it leased' do
      interface = checked.first
      assert_equal [:warning, ubuntu_mac, :clean_traffic], [interface.severity, interface.subject, interface.remedy]
      assert_equal "no address filter: this VM can take any other VM's address on default", interface.text
      assert_equal "reserve 192.168.124.32 for it in default's DHCP, and pin it with clean-traffic", interface.fix
    end

    it 'passes the bridge when every other VM on it is pinned' do
      assert_equal [:ok, 'virbr0'], rows(checked).last
    end

    it 'pins nothing it cannot reserve' do
      taken = default.with(reservations: [Virt::NetworkConfig::Reservation.new('52:54:00:00:00:01', '192.168.124.32')])
      fix = findings(ubuntu, network(leases: { ubuntu_mac => '192.168.124.32' }, networks: [taken])).first
      assert_equal ["192.168.124.32 is reserved for 52:54:00:00:00:01 in default's DHCP; " \
                    "see #{Virt::Health::SECURITY_URL}", nil], [fix.fix, fix.remedy]

      unleased = findings(ubuntu, network).first
      assert_equal ["it has no DHCP lease: pin its address by hand; see #{Virt::Health::SECURITY_URL}", nil],
                   [unleased.fix, unleased.remedy]

      undefined = findings(ubuntu, network(leases: { ubuntu_mac => '192.168.124.32' }, clean_traffic: false)).first
      assert_includes undefined.fix, 'libvirt-daemon-config-nwfilter'
      assert_nil undefined.remedy
    end

    # A stopped VM has no lease; its reservation alone says the address.
    it 'pins a stopped VM to its reservation, or asks to start it' do
      stopped = config('vt-ubuntu-inactive')
      assert_equal 'start the VM, so that virtui learns its address', findings(stopped, network).first.fix
      reserved = default.with(reservations: [Virt::NetworkConfig::Reservation.new(ubuntu_mac, '192.168.124.32')])
      assert_equal :clean_traffic, findings(stopped, network(networks: [reserved])).first.remedy
    end
  end

  context 'a pinned VM' do
    it 'passes the interface, and names the VMs and ports that can still take its address' do
      stopped = config('vt-ubuntu-inactive').interfaces
      net = network(interfaces: { 'vt-fedora' => fedora.interfaces, 'vt-ubuntu' => ubuntu.interfaces,
                                  'vt-old' => stopped },
                    ports: %w[vnet0 vnet8 tap0])
      checked = findings(fedora, net)
      assert_equal [[:ok, fedora_mac], [:warning, 'virbr0']], rows(checked)
      assert_equal 'clean-traffic pins 192.168.124.133', checked.first.text
      assert_equal "vt-ubuntu, vt-old (stopped), port tap0 can take this VM's address", checked.last.text
      assert_equal "Health check each VM, and pin its address; a port no VM here has is another user's VM; " \
                   "see #{Virt::Health::SECURITY_URL}", checked.last.fix
    end

    # Pinned by hand, with no reservation, the address is neither VM's more than the other's.
    it 'warns when another VM is pinned to the same address' do
      twin = fedora.interfaces.map { _1.with(mac: '52:54:00:00:00:02', target: 'vnet1') }
      net = network(interfaces: { 'vt-fedora' => fedora.interfaces, 'vt-twin' => twin }, ports: %w[vnet0 vnet1],
                    networks: [default.with(reservations: [])])
      interface = findings(fedora, net).first
      assert_equal [:warning, '192.168.124.133 is pinned on vt-twin too: either VM can take it',
                    "give one of them another address; see #{Virt::Health::SECURITY_URL}", nil],
                   [interface.severity, interface.text, interface.fix, interface.remedy]
    end

    it 'offers to re-pin it once DHCP has moved it off its pinned address' do
      moved = network(leases: { fedora_mac => '192.168.124.106' }, networks: [default.with(reservations: [])])
      interface = findings(fedora, moved).first
      assert_equal [:warning, 'pinned to 192.168.124.133, not its own 192.168.124.106: it has no network',
                    "reserve 192.168.124.106 for it in default's DHCP, and pin it with clean-traffic", :clean_traffic],
                   [interface.severity, interface.text, interface.fix, interface.remedy]
    end

    it 'errs first when the host sends its traffic to another MAC' do
      checked = findings(fedora, network(neighbours: { '192.168.124.133' => '02:00:00:c0:ff:ee' }))
      error = checked.first
      assert_equal [:error, '192.168.124.133'], [error.severity, error.subject]
      assert_equal "the host sends this address's traffic to 02:00:00:c0:ff:ee, which no VM here has, " \
                   'not to this VM on default', error.text
      assert_empty(findings(fedora, network(neighbours: { '192.168.124.133' => fedora_mac })).select { _1.severity == :error })
    end
  end

  # virt-clone gives the clone a new MAC and keeps the original's pin; DHCP, reserving the
  # original's address by its MAC, leases the clone another (design/research.md R_clean_traffic).
  context 'a clone of a pinned VM' do
    let(:clone_mac) { '52:54:00:40:b2:c6' }
    let(:clone) do
      fedora.with(name: 'vt-clone', interfaces: fedora.interfaces.map { _1.with(mac: clone_mac, target: 'vnet1') })
    end

    def both(leases)
      network(interfaces: { 'vt-fedora' => fedora.interfaces, 'vt-clone' => clone.interfaces },
              ports: %w[vnet0 vnet1], leases: leases)
    end

    it 'offers to pin the clone to its own address' do
      interface = findings(clone, both(clone_mac => '192.168.124.106')).first
      assert_equal [:warning, clone_mac, :clean_traffic], [interface.severity, interface.subject, interface.remedy]
      assert_equal "pinned to vt-fedora's address 192.168.124.133, not its own 192.168.124.106: it has no network, " \
                   "and can take vt-fedora's", interface.text
      assert_equal "reserve 192.168.124.106 for it in default's DHCP, and pin it with clean-traffic", interface.fix
    end

    it 'asks to start a stopped clone, which has no address of its own yet' do
      interface = findings(clone.with(running: false), both({})).first
      assert_equal ["pinned to vt-fedora's address 192.168.124.133: it can take it",
                    'start the VM, so that virtui learns its address', nil],
                   [interface.text, interface.fix, interface.remedy]
    end

    it 'sends the original to the clone, and names the clone on its bridge' do
      checked = findings(fedora, both(fedora_mac => '192.168.124.133'))
      assert_equal [[:warning, fedora_mac], [:warning, 'virbr0']], rows(checked)
      assert_equal 'Health check vt-clone, and pin it to its own address', checked.first.fix
      assert_equal "vt-clone can take this VM's address", checked.last.text
    end
  end

  it 'warns about a filter without an IP, which learns the address' do
    learning = fedora.interfaces.map { _1.with(filter_ips: []) }
    interface = findings(fedora.with(interfaces: learning), network).first
    assert_equal :warning, interface.severity
    assert_includes interface.text, 'without an IP: it lets the VM take the first address it uses'
  end

  it 'notes a filter it does not judge' do
    other = fedora.interfaces.map { _1.with(filter: 'clean-traffic-gateway') }
    interface = findings(fedora.with(interfaces: other), network).first
    assert_equal [:note, 'filter clean-traffic-gateway: virtui judges only clean-traffic'],
                 [interface.severity, interface.text]
  end

  it 'warns when any local user can join the bridge' do
    helper = Virt::BridgeHelper.new(path: '/usr/libexec/qemu-bridge-helper', escalates: true, allowed: ['virbr0'],
                                    denied: [])
    open = findings(fedora, network(bridge_helper: helper)).last
    assert_equal [:warning, 'virbr0', 'any local user can put a port on it through qemu-bridge-helper'],
                 [open.severity, open.subject, open.text]
    closed = helper.with(allowed: [])
    refute(findings(fedora, network(bridge_helper: closed)).any? { _1.text.include?('any local user') })
  end

  it 'only notes an interface bridged to a LAN, and judges no bridge for it' do
    bridged = ubuntu.interfaces.map { _1.with(type: 'bridge', network: nil, source: 'br0', bridge: 'br0') }
    checked = findings(ubuntu.with(interfaces: bridged), network)
    assert_equal [[:note, ubuntu_mac]], rows(checked)
    assert_equal 'on br0, a LAN: any machine there can take its address', checked.first.text
  end

  it 'judges nothing on an interface with no shared link' do
    user = ubuntu.interfaces.map { _1.with(type: 'user', network: nil, bridge: nil) }
    assert_empty findings(ubuntu.with(interfaces: user), network)
  end
end
