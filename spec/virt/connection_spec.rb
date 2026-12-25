# frozen_string_literal: true

require 'socket'
require_relative '../spec_helper'

describe Virt::Connection do
  around do |example|
    Dir.mktmpdir('virtui-home') do |dir|
      @home = dir
      example.run
    end
  end

  before { @log = Helpers.setup_dummy_logger }

  # @return [Hash{String => String}] an environment whose home and runtime dir are empty
  def env = { 'HOME' => @home, 'XDG_RUNTIME_DIR' => "#{@home}/run" }

  # @return [Array<String>] the labels opened
  def labels(env, **) = described_class.all(env, **).map(&:label)

  # Defines a VM in the user's own libvirt.
  def define_session_vm(config = '.config')
    FileUtils.mkdir_p("#{@home}/#{config}/libvirt/qemu")
    File.write("#{@home}/#{config}/libvirt/qemu/it.xml", '')
  end

  describe '.all' do
    it 'opens both for a member of the libvirt group' do
      define_session_vm
      assert_equal [described_class.new(label: 'system', uri: 'qemu:///system'),
                    described_class.new(label: 'session', uri: 'qemu:///session')],
                   described_class.all(env, uid: 1000, member: true)
      assert_empty @log.string
    end

    it 'leaves out a session with no VM and nothing running, which connecting would start' do
      assert_equal %w[system], labels(env, uid: 1000, member: true)
    end

    it 'opens a session that runs, whatever it has defined' do
      FileUtils.mkdir_p("#{@home}/run/libvirt")
      UNIXServer.open("#{@home}/run/libvirt/virtqemud-sock") do
        assert_equal %w[system session], labels(env, uid: 1000, member: true)
      end
    end

    it 'looks for session VMs under XDG_CONFIG_HOME' do
      define_session_vm('cfg')
      assert_equal %w[system session], labels(env.merge('XDG_CONFIG_HOME' => "#{@home}/cfg"), uid: 1000, member: true)
    end

    # Trying would make virsh ask for a password on top of the screen.
    it 'never opens the system one for an outsider, and says why' do
      assert_equal %w[session], labels(env, uid: 1000, member: false)
      assert_includes @log.string, "not in the 'libvirt' group"
      assert_includes @log.string, 'usermod -aG libvirt'
    end

    it 'opens only the system one for root, who needs no group' do
      define_session_vm
      assert_equal %w[system], labels(env, uid: 0, member: false)
      assert_empty @log.string
    end

    it 'opens only LIBVIRT_DEFAULT_URI when it is set, and says so' do
      only = described_class.all(env.merge('LIBVIRT_DEFAULT_URI' => 'test:///default'), uid: 1000, member: false)
      assert_equal [described_class.new(label: 'default', uri: 'test:///default')], only
      assert_includes @log.string, 'showing only the VMs of test:///default'
    end
  end

  it 'labels a URI by its host, the last part of its path, or its scheme' do
    assert_equal 'system', described_class.label_of('qemu:///system')
    assert_equal 'session', described_class.label_of('qemu:///session?socket=/run/x')
    assert_equal 'nas', described_class.label_of('qemu+ssh://root@nas/system')
    assert_equal 'my-alias', described_class.label_of('my-alias')
    assert_equal 'lxc', described_class.label_of('lxc:///')
    assert_equal 'xen', described_class.label_of('xen:')
  end

  it "goes by the process's own groups" do
    assert described_class.group?(Etc.getgrgid(Process.groups.first).name)
    refute described_class.group?('no-such-group')
  end
end
