# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::Health do
  def config(name) = Virt::DomainConfig.from_xml(File.read("spec/virt/dumpxml_#{name}.xml"))

  # No libvirt network: the address checks have nothing to judge.
  def no_network
    Virt::HostNetwork.new(networks: [], interfaces: {}, ports: {}, neighbours: {}, leases: {}, clean_traffic: true,
                          bridge_helper: nil)
  end

  # @param files [Hash{String => String}] the guest's files; a path missing here does not exist
  # @param denied [Array<String>] paths the guest refuses its agent, failing as Fedora's do
  # @param network [Virt::HostNetwork]
  # @return [Virt::Health]
  def assess(live, inactive, guest, files = {}, denied: [], network: no_network)
    missing = ->(path) { raise Virt::GuestAgent::Unavailable, "#{path}: No such file or directory" }
    file_exist = lambda do |path|
      raise Virt::GuestAgent::Unavailable, denial(path) if denied.include?(path)

      files.key?(path)
    end
    described_class.assess(live, inactive, guest, network: network,
                                                  read_file: ->(path) { files.fetch(path, &missing) },
                                                  file_exist: file_exist)
  end

  # @param path [String]
  # @return [String] a refused `guest-file-open` as {Run} reports it, recorded from vt-fedora
  def denial(path)
    "Command 'virsh -q qemu-agent-command vt-fedora {\"execute\":\"guest-file-open\",\"arguments\":" \
      "{\"path\":\"#{path}\",\"mode\":\"r\"}} --timeout 2' failed with 1: error: guest agent command failed: " \
      "unable to execute QEMU agent command 'guest-file-open': failed to open file '#{path}' (mode: 'r'): " \
      "Permission denied\n"
  end

  def rows(health) = health.findings.map { [_1.severity, _1.subject] }

  def finding(health, subject) = health.findings.find { _1.subject == subject }

  # The recorded live definition predates `discard=unmap` on vda, the inactive one has it;
  # the guest has ext4 on LVM on LUKS without allow-discards at /mnt/hc.
  context 'vt-ubuntu with discard pending on vda, and a LUKS disk' do
    let(:health) do
      assess(config('vt-ubuntu'), config('vt-ubuntu-inactive'), Helpers.vt_ubuntu_luks_storage,
             Helpers.vt_ubuntu_luks_guest_files)
    end

    it 'checks the writable disks, not the CD-ROM' do
      assert_equal [[:ok, 'balloon'], [:ok, 'agent'], [:note, 'vda'], [:note, 'vdb'], [:warning, '/mnt/hc']], rows(health)
    end

    it 'says a discard set for the next power-on is waiting for it' do
      assert_includes finding(health, 'vda').text, 'takes effect once the VM is powered off and on'
      assert_nil finding(health, 'vda').fix
    end

    it 'notes a shared disk without discard, with the command that sets it' do
      vdb = finding(health, 'vdb')
      assert_includes vdb.text, 'shared'
      assert_equal 'virt-xml vt-ubuntu --edit target=vdb --disk discard=unmap, then power it off and on', vdb.fix
      assert_equal :discard, vdb.remedy
    end

    # Both layers read 0, but the LV only inherits it from the LUKS mapping beneath.
    it 'blames the lowest device-mapper layer that blocks discard' do
      assert_equal 'hccrypt (dm-0) blocks discard', finding(health, '/mnt/hc').text
    end

    # No disk passes discards in the live definition yet, so whether the guest trims is moot.
    it 'does not judge periodic trim while no disk passes discards' do
      assert_nil finding(health, 'trim')
    end
  end

  context 'vt-ubuntu once discard=unmap is applied' do
    let(:live) { config('vt-ubuntu-inactive') }

    it 'passes vda, and passes trim on the fstrim.timer symlink' do
      health = assess(live, live, Helpers.vt_ubuntu_storage, Helpers.vt_ubuntu_guest_files.merge(
                                                               Virt::Health::TRIM_TIMER => "[Unit]\n"
                                                             ))
      assert_equal [[:ok, 'balloon'], [:ok, 'agent'], [:ok, 'vda'], [:note, 'vdb'], [:ok, 'trim']], rows(health)
      assert_equal 'discards reach the image', finding(health, 'vda').text
    end

    it 'names the filesystems no trim reaches without the timer' do
      files = Helpers.vt_ubuntu_guest_files.merge('/proc/self/mounts' => File.read('spec/virt/guest_mounts.txt'))
      trim = finding(assess(live, live, Helpers.vt_ubuntu_storage, files), 'trim')
      assert_equal :note, trim.severity
      assert_includes trim.text, '/boot, /boot/efi not mounted with discard'
      assert_equal 'systemctl enable --now fstrim.timer, in the guest', trim.fix
    end

    it 'points unused space after the root partition at Grow root filesystem' do
      files = Helpers.vt_ubuntu_guest_files
      grown = files.merge('/proc/partitions' => files['/proc/partitions'].sub('14680064 vda', '16777216 vda'))
      storage = Virt::GuestStorage.parse(File.read('spec/virt/guestinfo_vt-ubuntu.txt')) { grown.fetch(_1) }
      vda = assess(live, live, storage, grown.merge(Virt::Health::TRIM_TIMER => '')).findings.last
      assert_equal [:note, 'vda', '2.0G unused after vda1', 'M → Grow root filesystem', :grow_root],
                   [vda.severity, vda.subject, vda.text, vda.fix, vda.remedy]
    end
  end

  context 'vt-fedora, whose agent may not open the fstrim.timer link' do
    let(:live) { config('vt-fedora') }

    def assess_fedora(files = Helpers.vt_fedora_guest_files)
      assess(live, live, Helpers.vt_fedora_storage, files, denied: [Virt::Health::TRIM_TIMER])
    end

    # The btrfs subvolumes' discard=async counts: only the ESP is named.
    it 'skips only the trim, naming the filesystem no discard reaches' do
      health = assess_fedora
      assert_equal [[:ok, 'balloon'], [:ok, 'agent'], [:ok, 'vda'], [:skipped, 'trim']], rows(health)
      trim = finding(health, 'trim')
      assert_equal 'cannot tell whether fstrim.timer is on (Permission denied), and /boot/efi not mounted with discard',
                   trim.text
      assert_equal 'systemctl is-enabled fstrim.timer, in the guest', trim.fix
    end

    it 'passes the trim without the timer once every filesystem discards' do
      files = Helpers.vt_fedora_guest_files
      mounts = files['/proc/self/mounts'].sub('/boot/efi vfat rw,', '/boot/efi vfat rw,discard,')
      trim = finding(assess_fedora(files.merge('/proc/self/mounts' => mounts)), 'trim')
      assert_equal [:ok, 'every filesystem is mounted with discard'], [trim.severity, trim.text]
    end
  end

  context 'the definition alone' do
    it 'judges a stopped VM, and skips the guest until it runs' do
      stopped = config('vt-ubuntu-inactive')
      health = assess(stopped, stopped, nil)
      assert_equal [[:ok, 'balloon'], [:ok, 'agent'], [:ok, 'vda'], [:note, 'vdb'], [:skipped, 'guest']], rows(health)
      assert_equal 'not running: start the VM for the guest checks', finding(health, 'guest').text
    end

    # The vt-bios fixture is a running VM, with no OS and no agent channel.
    it 'judges a VM without an agent, and says why the guest goes unchecked' do
      bios = config('vt-bios')
      health = assess(bios, bios, nil)
      assert_equal 'cannot answer: no guest agent channel', finding(health, 'guest').text
      assert_equal [[:note, 'balloon'], [:warning, 'agent'], [:warning, 'sda'], [:skipped, 'guest']], rows(health)
      assert_includes finding(health, 'agent').fix, '--add-device --channel unix,target.type=virtio'
      assert_includes finding(health, 'balloon').fix, 'freePageReporting=on'
      assert_equal :free_page_reporting, finding(health, 'balloon').remedy
      assert_equal :discard, finding(health, 'sda').remedy
      assert_nil finding(health, 'agent').remedy
    end

    it 'says free page reporting set for the next power-on is waiting for it' do
      bios = config('vt-bios')
      inactive = Virt::DomainConfig.from_xml(File.read('spec/virt/dumpxml_vt-bios.xml')
                                                 .sub("<memballoon model='virtio'>",
                                                      "<memballoon model='virtio' freePageReporting='on'>"))
      balloon = finding(assess(bios, inactive, nil), 'balloon')
      assert_includes balloon.text, 'free page reporting is set, and takes effect once the VM is powered off and on'
      assert_nil balloon.fix
      assert_nil balloon.remedy
    end

    it 'warns about a VM with no balloon' do
      fixture = config('vt-fixture')
      balloon = finding(assess(fixture, fixture, nil), 'balloon')
      assert_equal :warning, balloon.severity
      assert_includes balloon.text, 'cannot resize'
    end
  end

  it 'skips the guest checks with the reason the guest gave' do
    live = config('vt-ubuntu')
    assert_equal 'cannot answer: QEMU guest agent is not connected',
                 finding(assess(live, live, 'QEMU guest agent is not connected'), 'guest').text
  end

  it 'skips the guest checks when the guest stops answering midway' do
    live = config('vt-ubuntu')
    files = Helpers.vt_ubuntu_luks_guest_files.except('/sys/class/block/dm-1/queue/discard_max_bytes')
    health = assess(live, live, Helpers.vt_ubuntu_luks_storage, files)
    assert_equal [:skipped, 'guest'], rows(health).last
    assert_nil finding(health, '/mnt/hc')
  end
end
