# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::Connection do
  def warning(uri, libvirt_group: true) = described_class.new(uri: uri, libvirt_group: libvirt_group).warning

  it 'warns that a session connection hides the system-wide VMs' do
    assert_includes warning('qemu:///session'), 'not the system-wide ones'
    assert_includes warning('qemu:///session?socket=/run/x'), 'not the system-wide ones'
    assert_includes warning('qemu:///session'), 'uri_default = "qemu:///system"'
  end

  it 'advises joining the libvirt group only to a user outside it' do
    assert_includes warning('qemu:///session', libvirt_group: false), 'usermod -aG libvirt'
    refute_includes warning('qemu:///session', libvirt_group: true), 'usermod'
  end

  # Root and a polkit rule both reach the system-wide VMs without the group.
  it 'is silent on any other connection, whatever the groups' do
    assert_nil warning('qemu:///system', libvirt_group: false)
    assert_nil warning('qemu+ssh://session/system')
    assert_nil warning('test:///default')
  end

  it 'reads the URI through the runner' do
    runner = Object.new
    def runner.query(*args) = args == ['uri'] ? "qemu:///session\n" : raise(args.inspect)
    assert_equal 'qemu:///session', described_class.read(runner).uri
  end

  it "goes by the process's own groups" do
    assert described_class.libvirt_group?(Etc.getgrgid(Process.groups.first).name)
    refute described_class.libvirt_group?('no-such-group')
  end
end
