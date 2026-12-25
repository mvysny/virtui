# frozen_string_literal: true

require_relative '../../spec_helper'

describe Virt::Fleet::Lane do
  before do
    Helpers.setup_dummy_logger
    @lane = described_class.new(deadline: 0.05)
  end
  after { @lane.close }

  it "gives the block's answer, or its exception" do
    assert_equal(42, @lane.run { 42 })
    assert_equal 'boom', assert_raises(ArgumentError) { @lane.run { raise ArgumentError, 'boom' } }.message
    assert_equal(43, @lane.run { 43 })
  end

  it 'gives up on a read that hangs, and starts no other until it has ended' do
    gate = Queue.new
    assert_includes assert_raises(RuntimeError) { @lane.run { gate.pop } }.message, 'no answer within'
    ran = false
    assert_includes assert_raises(RuntimeError) { @lane.run { ran = true } }.message, 'earlier read'
    refute ran

    gate << 'too late'
    @lane.instance_variable_get(:@worker).join
    assert_equal('fresh', @lane.run { 'fresh' })
  end

  it 'closes quietly after a read that failed' do
    log = Helpers.setup_dummy_logger
    assert_raises(RuntimeError) { @lane.run { raise 'connection refused' } }
    @lane.close
    assert_includes log.string, 'connection refused'
  end

  it 'stops a hung read when closed, releasing what it holds' do
    mutex = Mutex.new
    assert_raises(RuntimeError) { @lane.run { mutex.synchronize { sleep } } }
    assert mutex.locked?
    @lane.close
    refute mutex.locked?
    assert_equal 'closed', assert_raises(RuntimeError) { @lane.run { 1 } }.message
  end
end
