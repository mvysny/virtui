# frozen_string_literal: true

require_relative '../spec_helper'

VIRSH_NODEINFO = <<~EOF
  CPU model:           x86_64
  CPU(s):              16
  CPU frequency:       1397 MHz
  CPU socket(s):       1
  Core(s) per socket:  8
  Thread(s) per core:  2
  NUMA cell(s):        1
  Memory size:         29987652 KiB
EOF

# One running VM's domstats, trimmed to the balloon fields. The swap counters are the pair
# measured in design/ideas/swap-despite-ballooning.md, where they were cross-checked against the
# guest's own /proc/vmstat: swap_out 3_205_344 KiB == pswpout 801_336 pages x 4096.
VIRSH_DOMSTATS_SWAPPING = <<~EOF
  Domain: 'swapper'
    state.state=1
    vcpu.maximum=8
    cpu.time=1000000000
    balloon.current=23068672
    balloon.maximum=25165824
    balloon.swap_in=2195252
    balloon.swap_out=3205344
    balloon.unused=4194304
    balloon.available=22118400
    balloon.usable=8388608
    balloon.last-update=1762371689
    balloon.disk_caches=4508876
    balloon.rss=23068672
EOF

# What `virsh metadata --uri http://libosinfo.org/xmlns/libvirt/domain/1.0 <dom>` prints for
# a domain virt-manager created. Content is as measured on the author's host (2026-08-23);
# note the missing `libosinfo:` prefix, which virsh strips even though the stored definition
# carries it.
VIRSH_METADATA_WIN = <<~EOF
  <libosinfo>
    <os id="http://microsoft.com/win/11"/>
  </libosinfo>
EOF

# Records what the runner was asked to do, so the assertions below read as argv lists.
class RecordingRunner
  attr_reader :calls

  def initialize = @calls = []
  def query(*args) = record(:query, args)
  def sync(*args) = record(:sync, args)
  def async(*args) = record(:async, args)

  private def record(kind, args)
    @calls << [kind, *args]
    ''
  end
end

describe Virt::Virsh do
  context 'guest_swap' do
    before { Helpers.setup_dummy_logger }

    it 'is nil without a guest sampler, and never touches the transport' do
      runner = RecordingRunner.new
      assert_nil Virt::Virsh.new(runner: runner).guest_swap('ubuntu')
      assert_empty runner.calls
    end

    it 'delegates to the guest sampler it was given' do
      # The sampler's own failure path (no agent in the guest) is what a RecordingRunner's
      # empty reply produces, so this asserts the wiring, not the parse.
      runner = RecordingRunner.new
      sampler = Virt::GuestSampler.new(agent: Virt::GuestAgent.new(runner: runner))
      assert_nil Virt::Virsh.new(runner: runner, guest_sampler: sampler).guest_swap('ubuntu')
      assert_equal 'qemu-agent-command', runner.calls.first[1]
    end
  end

  context 'guest_os' do
    before { Helpers.setup_dummy_logger }

    it 'reads the declared family out of a virsh metadata reply' do
      os = Virt::Virsh.new.guest_os('win11', VIRSH_METADATA_WIN)
      assert_equal :windows, os.family
      assert_equal 'http://microsoft.com/win/11', os.osinfo_id
    end

    it 'asks virsh for the libosinfo namespace' do
      runner = RecordingRunner.new
      Virt::Virsh.new(runner: runner).guest_os('win11')
      assert_equal [:query, 'metadata', 'win11', '--uri', Virt::Virsh::LIBOSINFO_URI], runner.calls.first
    end

    it 'is UNKNOWN when the domain declares nothing' do
      # A RecordingRunner replies with '', which is also what a domain with no metadata
      # element looks like once virsh has had its say.
      assert_equal Virt::GuestOS::UNKNOWN, Virt::Virsh.new(runner: RecordingRunner.new).guest_os('BASE')
    end

    it 'is UNKNOWN rather than an exception when virsh fails' do
      runner = Class.new { def query(*_args) = raise('error: failed to get domain') }.new
      assert_equal Virt::GuestOS::UNKNOWN, Virt::Virsh.new(runner: runner).guest_os('vanished')
    end
  end

  # The fixtures are `virsh -q domifaddr` of guest `Flow` on the NAT `default` network, as
  # measured on the author's host (2026-09-21).
  context 'ip_address' do
    let(:lease) { File.read('spec/virt/domifaddr_lease.txt') }
    let(:arp) { File.read('spec/virt/domifaddr_arp.txt') }
    # Assumed, not yet recorded: what `-q` prints for a guest with no lease.
    let(:none) { '' }

    it 'takes the lease, without its prefix' do
      assert_equal '192.168.122.137', Virt::Virsh.new.ip_address('Flow', lease, '')
    end

    it 'falls back to arp, whose /0 prefix is dropped too' do
      assert_equal '192.168.122.137', Virt::Virsh.new.ip_address('Flow', none, arp)
    end

    it 'is nil when neither table has a row' do
      assert_nil Virt::Virsh.new.ip_address('Flow', none, none)
    end

    it 'asks lease first and arp only when lease has no row' do
      runner = RecordingRunner.new
      Virt::Virsh.new(runner: runner).ip_address("it's")
      assert_equal [[:query, 'domifaddr', "it's", '--source', 'lease'],
                    [:query, 'domifaddr', "it's", '--source', 'arp']], runner.calls
    end

    it 'raises on a row it does not recognise' do
      assert_raises(RuntimeError) { Virt::Virsh.new.ip_address('Flow', " vnet0 52:54:00:ae:9d:2f ipv4\n", none) }
    end

    # What a transport without `-q` would hand over: raising is what keeps it from reading as
    # "no address".
    it 'raises on a table header' do
      header = " Name       MAC address          Protocol     Address\n#{'-' * 79}\n"
      assert_raises(RuntimeError) { Virt::Virsh.new.ip_address('Flow', header + lease, none) }
    end
  end

  context 'domain_config' do
    it 'parses the dumpxml it is handed' do
      xml = File.read('spec/virt/dumpxml_vt-bios.xml')
      assert_equal :bios, Virt::Virsh.new(runner: RecordingRunner.new).domain_config('vt-bios', xml).firmware
    end

    # sync, not query: a process of its own, never queued behind the session.
    it 'spawns a plain dumpxml, never with --security-info' do
      runner = RecordingRunner.new
      runner.define_singleton_method(:sync) { |*args| record(:sync, args) && File.read('spec/virt/dumpxml_vt-bios.xml') }
      Virt::Virsh.new(runner: runner).domain_config('vt-bios')
      assert_equal [[:sync, 'dumpxml', 'vt-bios']], runner.calls
    end
  end

  context 'autostart?' do
    let(:dominfo) { File.read('spec/virt/dominfo_vt-ubuntu.txt') }

    it 'reads Autostart, not Autostart Once' do
      virsh = Virt::Virsh.new(runner: RecordingRunner.new)
      refute virsh.autostart?('vt-ubuntu', dominfo)
      assert virsh.autostart?('vt-ubuntu', dominfo.sub(/^Autostart: +disable/, 'Autostart:      enable'))
      refute virsh.autostart?('vt-ubuntu', dominfo.sub(/^Autostart Once: +disable/, 'Autostart Once: enable'))
    end

    it 'raises when dominfo has no Autostart' do
      assert_raises(RuntimeError) { Virt::Virsh.new.autostart?('vt-ubuntu', dominfo.sub(/^Autostart:.*\n/, '')) }
    end

    it 'spawns dominfo' do
      runner = RecordingRunner.new
      dominfo = self.dominfo
      runner.define_singleton_method(:sync) { |*args| record(:sync, args) && dominfo }
      Virt::Virsh.new(runner: runner).autostart?('vt-ubuntu')
      assert_equal [[:sync, 'dominfo', 'vt-ubuntu']], runner.calls
    end
  end

  # @param answers [Hash{String => String}] what each `virsh` subcommand prints, by subcommand;
  #   `dumpxml` answers with the `--inactive` one when it is given
  # @return [RecordingRunner] one that answers {RecordingRunner#sync} from `answers`
  def scripted(answers)
    runner = RecordingRunner.new
    runner.define_singleton_method(:sync) do |*args|
      record(:sync, args)
      key = args.first == 'dumpxml' && args.include?('--inactive') ? 'dumpxml --inactive' : args.first
      answers.fetch(key) { answers.fetch(args.first) }
    end
    runner
  end

  # The host around vt-ubuntu: one network reserving vt-fedora's address, one VM.
  def host_answers(dumpxml)
    { 'dumpxml' => dumpxml, 'list' => "vt-ubuntu\n", 'net-list' => "default\n",
      'net-dumpxml' => File.read('spec/virt/net-dumpxml_default.xml'),
      'nwfilter-list' => File.read('spec/virt/nwfilter-list.txt'),
      'domifaddr' => " vnet8   52:54:00:cc:79:16   ipv4   192.168.124.32/24\n" }
  end

  context 'health' do
    # vt-bios has no agent channel, so its guest is never asked.
    it 'reads both definitions, the network around them, and nothing from a guest without an agent' do
      runner = scripted(host_answers(File.read('spec/virt/dumpxml_vt-bios.xml')).merge('list' => "vt-bios\n"))
      health = Virt::Virsh.new(runner: runner).health('vt-bios')
      assert_equal [[:sync, 'dumpxml', 'vt-bios'], [:sync, 'dumpxml', 'vt-bios', '--inactive'],
                    [:sync, 'net-list', '--all', '--name'], [:sync, 'net-dumpxml', 'default'],
                    [:sync, 'list', '--all', '--name'], [:sync, 'dumpxml', 'vt-bios'],
                    [:sync, 'domifaddr', 'vt-bios', '--source', 'lease'], [:sync, 'nwfilter-list']], runner.calls
      assert_equal([:skipped, 'guest'], health.findings.last.then { [_1.severity, _1.subject] })
    end

    # A user's own libvirt has no networks, and refuses nwfilter-list with "connection not open".
    it 'asks a session for no filters, and names the connection in its fixes' do
      answers = host_answers(File.read('spec/virt/dumpxml_vt-bios.xml')).merge('net-list' => '').except('nwfilter-list')
      health = Virt::Virsh.new(runner: scripted(answers), uri: 'qemu:///session').health('vt-bios')
      assert_includes health.findings.filter_map(&:fix).join("\n"),
                      'virt-xml --connect qemu:///session vt-bios --edit target=sda --disk discard=unmap'
    end
  end

  context 'protect_address' do
    # @return [Array(RecordingRunner, Array<String>)] the runner, and each interface update-device got
    def protecting(answers)
      runner = scripted(answers.merge('dumpxml --inactive' => File.read('spec/virt/dumpxml_vt-ubuntu-inactive.xml'),
                                      'net-update' => '', 'update-device' => ''))
      updates = []
      sync = runner.method(:sync)
      runner.define_singleton_method(:sync) do |*args|
        updates << File.read(args[2]) if args.first == 'update-device'
        sync.call(*args)
      end
      [runner, updates]
    end

    it 'reserves the leased address, then pins the interface to it, live and from every start' do
      runner, updates = protecting(host_answers(File.read('spec/virt/dumpxml_vt-ubuntu.xml')))
      Virt::Virsh.new(runner: runner).protect_address('vt-ubuntu', '52:54:00:cc:79:16')
      changes = runner.calls.select { %w[net-update update-device].include?(_1[1]) }
      assert_equal [:sync, 'net-update', 'default', 'add', 'ip-dhcp-host',
                    "<host mac='52:54:00:cc:79:16' ip='192.168.124.32'/>", '--live', '--config'], changes.first
      assert_equal %w[update-device vt-ubuntu --config --live], changes.last.values_at(1, 2, 4, 5)
      assert_includes updates.first, "<filterref filter='clean-traffic'><parameter name='IP' value='192.168.124.32'/>"
    end

    it 'skips a reservation already there' do
      net = File.read('spec/virt/net-dumpxml_default.xml')
                .sub('</dhcp>', "  <host mac='52:54:00:cc:79:16' ip='192.168.124.32'/>\n    </dhcp>")
      runner, = protecting(host_answers(File.read('spec/virt/dumpxml_vt-ubuntu.xml')).merge('net-dumpxml' => net))
      Virt::Virsh.new(runner: runner).protect_address('vt-ubuntu', '52:54:00:cc:79:16')
      assert_equal(['update-device'], runner.calls.map { _1[1] }.select { %w[net-update update-device].include?(_1) })
    end

    it 'changes nothing when the address is not known' do
      runner, = protecting(host_answers(File.read('spec/virt/dumpxml_vt-ubuntu.xml')).merge('domifaddr' => ''))
      err = assert_raises(RuntimeError) { Virt::Virsh.new(runner: runner).protect_address('vt-ubuntu', '52:54:00:cc:79:16') }
      assert_includes err.message, 'no address known'
      refute(runner.calls.any? { %w[net-update update-device].include?(_1[1]) })
    end
  end

  context 'enable_free_page_reporting' do
    # A real virt-xml against libvirt's in-process test driver, whose `test` domain has a
    # virtio balloon; each connection starts from the stock domain, so nothing persists.
    it 'runs virt-xml, which defines the edit' do
      virsh = Virt::Virsh.new
      skip 'virt-xml not installed' unless virsh.virt_xml_available?

      uri = ENV.fetch('LIBVIRT_DEFAULT_URI', nil)
      ENV['LIBVIRT_DEFAULT_URI'] = 'test:///default'
      virsh.enable_free_page_reporting('test')
      assert_raises(RuntimeError) { virsh.enable_free_page_reporting('no-such-vm') }
    ensure
      ENV['LIBVIRT_DEFAULT_URI'] = uri
    end

    it 'sets discard=unmap on one disk through virt-xml' do
      virsh = Virt::Virsh.new
      skip 'virt-xml not installed' unless virsh.virt_xml_available?

      uri = ENV.fetch('LIBVIRT_DEFAULT_URI', nil)
      ENV['LIBVIRT_DEFAULT_URI'] = 'test:///default'
      virsh.enable_discard('test', 'vda')
      assert_raises(RuntimeError) { virsh.enable_discard('test', 'vdz') }
    ensure
      ENV['LIBVIRT_DEFAULT_URI'] = uri
    end

    it "edits the VM of the client's own connection" do
      virsh = Virt::Virsh.new(uri: 'test:///default')
      skip 'virt-xml not installed' unless virsh.virt_xml_available?

      virsh.enable_free_page_reporting('test')
      assert_raises(RuntimeError) { virsh.enable_free_page_reporting('no-such-vm') }
    end

    it 'finds virt-xml on the PATH only' do
      Dir.mktmpdir do |dir|
        path = ENV.fetch('PATH')
        ENV['PATH'] = dir
        refute Virt::Virsh.new.virt_xml_available?
        File.write("#{dir}/virt-xml", '')
        refute Virt::Virsh.new.virt_xml_available?, 'not executable'
        File.chmod(0o755, "#{dir}/virt-xml")
        assert Virt::Virsh.new.virt_xml_available?
      ensure
        ENV['PATH'] = path
      end
    end
  end

  context 'volume' do
    it 'parses the vol-pool, vol-info and pool-info it is handed' do
      vol = Virt::Virsh.new.volume('it', '/var/lib/libvirt/images/vt-ubuntu.qcow2', "default\n",
                                   File.read('spec/virt/vol_info_vt-ubuntu.txt'),
                                   File.read('spec/virt/pool_info_default.txt'))
      assert_equal Virt::Volume.new(path: '/var/lib/libvirt/images/vt-ubuntu.qcow2', pool: 'default',
                                    capacity: 15_032_385_536, allocation: 607_207_424,
                                    pool_available: 95_989_456_896), vol
    end

    it 'spawns each read, by path, in --bytes' do
      runner = RecordingRunner.new
      replies = { 'vol-pool' => "default\n", 'vol-info' => File.read('spec/virt/vol_info_vt-ubuntu.txt'),
                  'pool-info' => File.read('spec/virt/pool_info_default.txt') }
      runner.define_singleton_method(:sync) { |*args| record(:sync, args) && replies.fetch(args.first) }
      Virt::Virsh.new(runner: runner).volume('it', '/img/it.qcow2')
      assert_equal [[:sync, 'vol-pool', '/img/it.qcow2'], [:sync, 'vol-info', '--bytes', '/img/it.qcow2'],
                    [:sync, 'pool-info', '--bytes', 'default']], runner.calls
    end

    it 'answers nil for an image in no pool, and raises on any other failure' do
      runner = RecordingRunner.new
      runner.define_singleton_method(:sync) do |*|
        raise "Command 'virsh -q vol-pool /home/it.qcow2' failed with 1: error: failed to get vol '/home/it.qcow2'\n" \
              "error: Storage volume not found: no storage vol with matching path '/home/it.qcow2'"
      end
      assert_nil Virt::Virsh.new(runner: runner).volume('it', '/home/it.qcow2')
      runner.define_singleton_method(:sync) { |*| raise 'error: failed to connect to the hypervisor' }
      assert_raises(RuntimeError) { Virt::Virsh.new(runner: runner).volume('it', '/home/it.qcow2') }
    end

    it 'raises on a vol-info without the byte count' do
      assert_raises(RuntimeError) do
        Virt::Virsh.new.volume('it', '/img/it.qcow2', 'default', "Capacity:       14,00 GiB\n", "Available: 1\n")
      end
    end

    it 'resize_volume spawns vol-resize with the bytes, never --shrink' do
      Helpers.setup_dummy_logger
      runner = RecordingRunner.new
      Virt::Virsh.new(runner: runner).resize_volume('it', '/img/it.qcow2', 24.GiB)
      assert_equal [[:sync, 'vol-resize', '/img/it.qcow2', 24.GiB.to_s]], runner.calls
    end
  end

  context 'guest_storage' do
    it 'parses the guestinfo and guest files it is handed' do
      storage = Virt::Virsh.new.guest_storage('vt-ubuntu', File.read('spec/virt/guestinfo_vt-ubuntu.txt'),
                                              Helpers.vt_ubuntu_guest_files)
      assert_equal 'vda1', storage.disk('vda').partitions.last.name
    end

    it 'spawns guestinfo, and calls a guest that cannot answer Unavailable' do
      runner = RecordingRunner.new
      runner.define_singleton_method(:sync) do |*args|
        record(:sync, args)
        raise "Command 'virsh -q guestinfo' failed with 1: error: Guest agent is not responding: " \
              'QEMU guest agent is not connected'
      end
      assert_raises(Virt::GuestAgent::Unavailable) { Virt::Virsh.new(runner: runner).guest_storage('vt-ubuntu') }
      assert_equal [[:sync, 'guestinfo', 'vt-ubuntu', '--filesystem', '--disk']], runner.calls
    end

    it 'lets any other guestinfo failure through' do
      runner = RecordingRunner.new
      runner.define_singleton_method(:sync) { |*| raise 'error: boom' }
      error = assert_raises(RuntimeError) { Virt::Virsh.new(runner: runner).guest_storage('vt-ubuntu') }
      refute_kind_of Virt::GuestAgent::Unavailable, error
    end
  end

  it 'hostinfo' do
    info = Virt::Virsh.new.hostinfo(VIRSH_NODEINFO)
    assert_equal 'x86_64: 1/8/2', info.to_s
  end

  # Recorded from a VM with `<memballoon model='none'/>` (design/research.md R_virsh_domstats_balloon).
  it 'keeps what the host knows of the memory of a VM with no balloon device' do
    vm = Virt::Virsh.new.domain_data(File.read('spec/virt/domstats_vt-noballoon.txt'), 0)['vt-noballoon']
    assert vm.running?
    refute vm.balloon?
    assert_equal([128.MiB, 42_468.KiB, nil, nil], vm.mem_stat.then { [_1.actual, _1.rss, _1.guest_mem, _1.last_updated] })
  end

  it 'domain_data' do
    result = Virt::Virsh.new.domain_data(File.read('spec/virt/domstats0.txt'), 0)
    assert_equal 2, result.size
    assert_equal 'ubuntu: CPUs: 8, RAM: 12G; running; actual 12G(rss=3.4G); guest: 241M/11G (2%) (unused=11G, disk_caches=37M)',
                 result['ubuntu'].to_s
    assert_equal 'win11: CPUs: 4, RAM: 8G; shut_off', result['win11'].to_s
    # Shut off, the image's du is `allocation`; running, it is `physical` (R_virsh_domstats_block).
    assert_equal 'sda: 18G on host, of 128G', result['win11'].disk_stat.join(',')
    assert_equal 'vda: 25G on host, of 64G', result['ubuntu'].disk_stat.join(',')
  end

  it 'parses the guest swap counters, converting KiB to bytes' do
    mem = Virt::Virsh.new.domain_data(VIRSH_DOMSTATS_SWAPPING, 0)['swapper'].mem_stat
    assert mem.swap_data_available?
    assert_equal 801_336 * 4096, mem.swap_out # the guest's pswpout, in bytes
    assert_equal 548_813 * 4096, mem.swap_in
  end

  it 'reports swap as unavailable when the guest omits the counters' do
    # a guest kernel without CONFIG_VM_EVENT_COUNTERS: everything else is still parsed
    stats = VIRSH_DOMSTATS_SWAPPING.lines.grep_v(/balloon\.swap_/).join
    mem = Virt::Virsh.new.domain_data(stats, 0)['swapper'].mem_stat
    refute mem.swap_data_available?
    assert mem.guest_data_available?
  end

  it 'cpu usage' do
    millis_since_epoch = 1_762_378_459_933
    result0 = Virt::Virsh.new.domain_data(File.read('spec/virt/domstats0.txt'), millis_since_epoch)['ubuntu']
    result1 = Virt::Virsh.new.domain_data(File.read('spec/virt/domstats1.txt'), millis_since_epoch + (10 * 1000))['ubuntu']
    assert_equal 22.51, result1.cpu_usage(result0).round(2)
    result2 = Virt::Virsh.new.domain_data(File.read('spec/virt/domstats2.txt'), millis_since_epoch + (20 * 1000))['ubuntu']
    assert_equal 181.43, result2.cpu_usage(result1).round(2)
  end

  # A VM whose name contains an apostrophe used to build `virsh setmem 'it's' …`, which
  # /bin/sh rejected with an unterminated-quote error. Every command that names a VM must
  # hand the name over as one argument, with no quoting of its own.
  context 'passes VM names as arguments, never as shell text' do
    let(:runner) { RecordingRunner.new }
    let(:hostile) { "it's a \"VM\"" }

    it 'set_actual' do
      Helpers.setup_dummy_logger
      Virt::Virsh.new(runner: runner).set_actual(hostile, 1.GiB)
      assert_equal [[:sync, 'setmem', hostile, '1048576']], runner.calls
    end

    it 'the power commands' do
      virsh = Virt::Virsh.new(runner: runner)
      virsh.start(hostile)
      virsh.shutdown(hostile)
      virsh.reboot(hostile)
      virsh.reset(hostile)
      virsh.force_off(hostile)
      assert_equal [[:async, 'start', hostile], [:async, 'shutdown', hostile],
                    [:sync, 'reboot', hostile], [:sync, 'reset', hostile],
                    [:sync, 'destroy', hostile]], runner.calls
    end

    it 'set_mem_stats_period' do
      Virt::Virsh.new(runner: runner).set_mem_stats_period(hostile, 2)
      assert_equal [[:async, 'dommemstat', hostile, '--period', '2', '--live']], runner.calls
    end
  end
end
