# frozen_string_literal: true

require 'socket'
require 'timecop'
require_relative '../spec_helper'

describe Virt::Fleet do
  before { @log = Helpers.setup_dummy_logger }

  # An emulated libvirt whose connection can be cut, with {#cut=}.
  let(:cuttable_emulator) do
    Class.new(Virt::VMEmulator) do
      attr_accessor :cut, :hang, :unreadable

      def ip_address(name)
        sleep if hang
        unreadable ? raise('domain is not running') : ('192.0.2.1' if vm(name).running?)
      end

      def close; end

      def domain_data = cut ? raise('connection refused') : super
      def hostinfo = cut ? raise('connection refused') : super
    end
  end

  # @param names [Array<String>] its VMs, all stopped
  # @return [Virt::VMEmulator] a {#cuttable_emulator}
  def emulator(*names)
    cuttable_emulator.new.tap do |e|
      names.each { e.add(Virt::VMEmulator::VM.simple(_1, actual: 2.GiB, max_actual: 4.GiB)) }
    end
  end

  # Both connections have a VM named `web`.
  before do
    @system = emulator('web', 'db')
    @session = emulator('web')
    @fleet = described_class.new('system' => @system, 'session' => @session)
  end

  it 'splits an id at the first separator, and a bare name has no label' do
    assert_equal 'system / web', described_class.id('system', 'web')
    assert_equal %w[system web], described_class.split('system / web')
    assert_equal [nil, 'web'], described_class.split('web')
  end

  it 'refuses a label it could not tell from the name, and an empty fleet' do
    assert_raises(ArgumentError) { described_class.new('a / b' => @system) }
    assert_raises(ArgumentError) { described_class.new({}) }
  end

  it 'lists the VMs of every connection under their label' do
    data = @fleet.domain_data
    assert_equal ['system / web', 'system / db', 'session / web'], data.keys
    data.each { |id, it| assert_equal id, it.info.name }
  end

  it 'acts on the VM of the connection named, not on its namesake' do
    @fleet.start('session / web')
    assert @session.vm('web').running?
    refute @system.vm('web').running?
  end

  it 'passes arguments, options and the answer through' do
    @fleet.start('session / web')
    @fleet.set_actual('session / web', 3.GiB)
    assert_equal 3.GiB, @session.domain_data['web'].mem_stat.actual
    backend = Object.new
    def backend.domain_config(name, inactive: false) = [name, inactive]
    assert_equal ['web', true], described_class.new('it' => backend).domain_config('it / web', inactive: true)
  end

  it 'refuses a VM of no connection' do
    e = assert_raises(RuntimeError) { @fleet.start('nas / web') }
    assert_includes e.message, "'nas / web'"
    assert_raises(RuntimeError) { @fleet.start('web') }
  end

  describe 'a connection that does not answer' do
    it 'loses its VMs only, and is logged once until it is back' do
      @session.cut = true
      3.times { assert_equal ['system / web', 'system / db'], @fleet.domain_data.keys }
      assert_equal 1, @log.string.scan('session: libvirt does not answer').size

      @session.cut = false
      assert_includes @fleet.domain_data.keys, 'session / web'
      assert_includes @log.string, 'session: libvirt answers again'
    end

    it 'raises when it is the last one' do
      @system.cut = @session.cut = true
      assert_equal 'connection refused', assert_raises(RuntimeError) { @fleet.domain_data }.message
      assert_raises(RuntimeError) { @fleet.hostinfo }
    end

    it 'leaves the host CPU to the next connection' do
      @system.cut = true
      assert_equal @session.hostinfo, @fleet.hostinfo
    end

    it 'loses its VMs only when it hangs, holding the tick up once' do
      @session.start('web')
      @system.start('web')
      fleet = described_class.new({ 'system' => @system, 'session' => @session }, 0.1)
      cache = Virt::Cache.new(fleet, System::Emulator.new)
      @session.hang = true
      Timecop.travel(2) { cache.update }
      assert_equal 3, cache.domains.size
      refute_nil cache.cache('system / web').ip_address
      assert_nil cache.cache('session / web').ip_address

      Timecop.travel(4) { cache.update }
      assert_equal ['system / db', 'system / web'], cache.domains.sort
      assert_includes @log.string, 'session: libvirt does not answer'
    ensure
      fleet&.close
    end

    it 'blanks the figures of a VM that stopped since the listing, and no other' do
      @session.start('web')
      @system.start('web')
      cache = Virt::Cache.new(@fleet, System::Emulator.new)
      @session.unreadable = true
      Timecop.travel(2) { cache.update }
      assert_equal 3, cache.domains.size
      assert cache.running?('session / web')
      assert_nil cache.cache('session / web').ip_address
      refute_nil cache.cache('system / web').ip_address
      assert_includes @log.string, 'session / web: cannot read all of its figures: domain is not running'
    end

    it 'keeps ballooning off for a VM the user turned it off for' do
      cache = Virt::Cache.new(@fleet, System::Emulator.new)
      ballooning = Virt::Ballooning.new(cache)
      ballooning.update
      ballooning.toggle_enable('session / web')
      [true, false].each_with_index do |cut, i|
        @session.cut = cut
        Timecop.travel(2 * (i + 1)) { cache.update }
        ballooning.update
        assert_equal :stopped, ballooning.standing('session / web').kind if cut
      end
      assert_includes cache.domains, 'session / web'
      refute ballooning.enabled?('session / web')
    end
  end

  # A call missing here would reach a user as a NoMethodError from a menu.
  it 'routes every call about one VM that Virsh and the emulator have' do
    by_name = Virt::Virsh.public_instance_methods(false).select do |m|
      Virt::Virsh.instance_method(m).parameters.first&.last.to_s.end_with?('domain_name')
    end
    assert_equal by_name.sort, described_class::ROUTED.sort
    assert_empty(described_class::ROUTED.reject { Virt::VMEmulator.method_defined?(_1) })
    assert_empty described_class::POLLED - described_class::ROUTED
  end

  # A libvirtd that accepts and never replies. Closing must not wait for it: that is quitting virtui.
  it 'lists the others and closes at once when a real virsh hangs' do
    skip 'virsh not installed' unless Virt::Virsh.available?

    Dir.mktmpdir('virtui-hung') do |dir|
      UNIXServer.open("#{dir}/sock") do
        fleet = described_class.new({ 'up' => Virt::Virsh.connect('test:///default'),
                                      'hung' => Virt::Virsh.connect("qemu+unix:///system?socket=#{dir}/sock") }, 1.0)
        assert_equal ['up / test'], fleet.domain_data.keys
        assert_includes @log.string, 'hung: libvirt does not answer, so its VMs are not shown: no answer within'
        started = Cooldown.now
        assert_equal ['up / test'], fleet.domain_data.keys
        fleet.close
        assert_operator Cooldown.now - started, :<, 1.0
      end
    end
  end

  # Two real connections, in-process: libvirt's test driver needs no daemon.
  it 'runs over real virsh connections, one of them unreachable' do
    skip 'virsh not installed' unless Virt::Virsh.available?

    fleet = described_class.new('up' => Virt::Virsh.connect('test:///default'),
                                'down' => Virt::Virsh.connect('qemu+unix:///system?socket=/nonexistent'))
    assert_equal ['up / test'], fleet.domain_data.keys
    assert_includes @log.string, 'down: libvirt does not answer'
    assert_equal 'test', fleet.domain_config('up / test').name
  ensure
    fleet&.close
  end
end
