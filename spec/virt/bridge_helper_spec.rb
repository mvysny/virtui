# frozen_string_literal: true

require_relative '../spec_helper'

describe Virt::BridgeHelper do
  # @param files [Hash{String => String}] path → contents; a path missing here cannot be read
  # @return [Array(Array<String>, Array<String>)]
  def rules(files, top = '/etc/qemu/bridge.conf')
    described_class.rules(top, ->(path) { files.fetch(path) { raise Errno::ENOENT, path } })
  end

  def helper(allowed, denied = [], escalates: true)
    described_class.new(path: '/usr/libexec/qemu-bridge-helper', escalates: escalates, allowed: allowed, denied: denied)
  end

  it "reads Fedora's stock file, and its line commented out" do
    assert_equal [['virbr0'], []], rules('/etc/qemu/bridge.conf' => "allow virbr0\n")
    assert_equal [[], []], rules('/etc/qemu/bridge.conf' => "#allow virbr0\n")
  end

  it 'follows include, and skips one it cannot read' do
    files = { '/etc/qemu/bridge.conf' => "include /etc/qemu/alice.conf\ninclude /etc/qemu/root-only.conf\n" \
                                         "deny br0\n",
              '/etc/qemu/alice.conf' => "  allow\tvirbr1 \n" }
    assert_equal [['virbr1'], ['br0']], rules(files)
  end

  # The helper refuses every bridge when its top file is missing or has a line it rejects.
  it 'allows nothing when the top file is missing or malformed' do
    assert_equal [[], []], rules({})
    assert_equal [[], []], rules('/etc/qemu/bridge.conf' => "allow virbr0\npermit br0\n")
  end

  it 'lets deny win, and all stand for every bridge' do
    assert helper(['all']).allows?('br7')
    refute helper(['all'], ['virbr0']).allows?('virbr0')
    refute helper(['virbr0'], ['all']).allows?('virbr0')
    refute helper([]).allows?('virbr0')
  end

  it 'is open to all only when it escalates' do
    assert helper(['virbr0']).open_to_all?('virbr0')
    refute helper(['virbr0'], escalates: false).open_to_all?('virbr0')
  end

  it 'reads nothing when no helper is installed' do
    assert_nil described_class.read(paths: ['/nonexistent/qemu-bridge-helper'])
  end
end
