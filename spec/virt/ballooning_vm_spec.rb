# frozen_string_literal: true

require_relative '../spec_helper'
require 'timecop'

# Serves BallooningVM#update exactly the fields it reads for one running VM ('vm0') and
# records every set_actual call in {#set_actuals}, so a test can assert both the decision
# (status) and whether memory was actually resized. Guest data is fresh (age 0) unless an
# explicit stale `data` snapshot is passed.
class BallooningFakeCache
  # @return [Array<Integer>] the `actual` sizes passed to set_actual, in call order
  attr_reader :set_actuals

  # @param mem [Virt::MemoryStat] the VM's guest/host memory stats
  # @param info [Virt::DomainInfo] the VM's static config (drives max_memory)
  # @param data [Virt::DomainData, nil] snapshot for the staleness check; defaults to a
  #   fresh one built from `mem`
  # @param prev_mem [Virt::MemoryStat, nil] the guest sample before `mem`, so the real
  #   {Virt::Cache::VMCache} diff derives a swap-out rate from the pair; `nil` (the
  #   default) leaves the rate unknown, as on a VM's first sighting
  def initialize(mem:, info:, data: nil, prev_mem: nil)
    @mem = mem
    @info = info
    @data = data || Virt::DomainData.new(info, :running, mem.last_updated * 1000, 0, mem, [])
    @prev = prev_mem.nil? ? nil : Virt::Cache::VMCache.diff(nil, snapshot(prev_mem))
    @set_actuals = []
  end

  def memstat(_vmid) = @mem
  def running?(_vmid) = true
  def info(_vmid) = @info
  def cache(_vmid) = Virt::Cache::VMCache.diff(@prev, @data)
  def set_actual(_vmid, actual) = @set_actuals << actual

  private

  def snapshot(mem) = Virt::DomainData.new(@info, :running, mem.last_updated * 1000, 0, mem, [])

  public

  # Pushes a new guest sample, keeping the current one as the diff baseline — what
  # {Virt::Cache#update} does, so a test can walk a VM through a swap burst and out again.
  #
  # @param mem [Virt::MemoryStat] the new sample; its `last_updated` must be newer
  # @return [void]
  def next_sample(mem)
    @prev = Virt::Cache::VMCache.diff(@prev, @data)
    @mem = mem
    @data = snapshot(mem)
  end
end

describe Virt::BallooningVM do
  # Guest-report time (epoch seconds) shared by the crafted stats below.
  def now_secs = 1_762_378_459

  # A fresh, ballooning-capable MemoryStat whose guest reports exactly `percent`% used.
  # `actual` (and the VM's configured max) drive the resize math; guest `available` is
  # `actual` minus the 128 MiB the BIOS/kernel reserve.
  #
  # @param percent [Integer] guest usage to report, 1..99
  # @param actual [Integer] the VM's currently-configured memory, in bytes
  # @param swap_out [Integer] the guest's since-boot bytes-written-to-swap counter
  # @param at [Integer] guest-report time, epoch seconds
  # @return [Virt::MemoryStat]
  def mem_at(percent, actual: 2.GiB, swap_out: 0, at: now_secs)
    available = actual - 128.MiB
    used = ((available * percent) + 99) / 100 # ceil, so percent_used == percent exactly
    usable = available - used
    # The balloon reports both swap counters or neither, so swap_in tracks swap_out's presence.
    swap_in = swap_out.nil? ? nil : 0
    Virt::MemoryStat.new(actual, usable, available, usable, 0, swap_in, swap_out, actual, at)
  end

  # A BallooningVM over a fake cache holding `mem` for 'vm0'. `min_actual` defaults low so
  # the resize math isn't clamped; raise it to test clamping. Returns the cache too, so the
  # test can inspect {BallooningFakeCache#set_actuals}.
  #
  # @return [Array(BallooningFakeCache, Virt::BallooningVM)]
  def ballooner(mem, info: Virt::DomainInfo.new('vm0', 1, 16.GiB), min_actual: 128.MiB, prev_mem: nil)
    cache = BallooningFakeCache.new(mem: mem, info: info, prev_mem: prev_mem)
    b = Virt::BallooningVM.new(cache, 'vm0')
    b.min_actual = min_actual
    [cache, b]
  end

  it 'takes its triggers and floor from the config' do
    Helpers.setup_dummy_logger
    config = Config::Ballooning.new(raise_at_percent: 70, shrink_at_percent: 40, min_actual_gib: 3)
    cache = BallooningFakeCache.new(mem: mem_at(65), info: Virt::DomainInfo.new('vm0', 1, 16.GiB))
    b = Virt::BallooningVM.new(cache, 'vm0', config: config)
    assert_equal 3.GiB, b.min_actual
    b.update
    assert_equal 'VM reports 1.2G (65%), nothing to do; d=0', b.status.to_s
    cache.next_sample(mem_at(70, at: now_secs + 5))
    b.update
    assert_includes b.status.to_s, 'usage is at or over the 70% trigger'
  end

  it 'does nothing to a stopped VM' do
    virt = Virt::VMEmulator.new
    virt.add(Virt::VMEmulator::VM.simple('vm0'))
    virt_cache = Virt::Cache.new(virt, System::Emulator.new)

    b = Virt::BallooningVM.new(virt_cache, 'vm0')
    b.update
    assert_equal 'vm stopped, doing nothing; d=0', b.status.to_s
    Uptime.travel(200) { b.update }
    assert_equal 'vm stopped, doing nothing; d=0', b.status.to_s
  end

  it 'does nothing when the user has disabled ballooning' do
    cache, b = ballooner(mem_at(90)) # 90% would otherwise force an increase
    b.enabled = false
    b.update
    assert_equal 'ballooning disabled by user; d=0', b.status.to_s
    assert_equal [], cache.set_actuals
  end

  it 'does nothing when the VM lacks ballooning support' do
    mem = Virt::MemoryStat.new(2.GiB, nil, nil, nil, nil, nil, nil, 2.GiB, now_secs)
    cache, b = ballooner(mem)
    b.update
    assert_equal 'ballooning unsupported by the VM; d=0', b.status.to_s
    assert_equal [], cache.set_actuals
  end

  it 'does not act on stale guest data, even at high usage' do
    now_ms = 1_762_378_459_933
    info = Virt::DomainInfo.new('vm0', 2, 16.GiB)
    # 7G of 8G used (87%) would normally trigger an increase, but last-update is an hour old.
    mem = Virt::MemoryStat.new(8.GiB, 0, 8.GiB, 1.GiB, 0, 0, 0, 4.GiB, (now_ms / 1000) - 3600)
    data = Virt::DomainData.new(info, :running, now_ms, 0, mem, [])
    cache = BallooningFakeCache.new(mem: mem, info: info, data: data)

    b = Virt::BallooningVM.new(cache, 'vm0')
    b.update
    assert_equal 'guest memory data is stale, doing nothing; d=0', b.status.to_s
    assert_equal [], cache.set_actuals
  end

  context 'increasing memory (usage rises to the trigger)' do
    it 'increases by 30% at exactly the 65% trigger' do
      cache, b = ballooner(mem_at(65))
      b.update
      assert_equal 'VM reports 1.2G (65%), raising memory by 30% to 2.6G: usage is at or over the 65% trigger; d=30', b.status.to_s
      assert_equal :raised, b.status.kind
      assert_equal 'raised to 2.6G: 65% used', b.status.brief
      assert_equal [2_791_728_742], cache.set_actuals
    end

    it 'leaves memory alone just below the trigger (64%)' do
      cache, b = ballooner(mem_at(64))
      b.update
      assert_equal 'VM reports 1.2G (64%), nothing to do; d=0', b.status.to_s
      assert_equal [], cache.set_actuals
    end

    it 'increases immediately even while backing off' do
      virt = Virt::VMEmulator.new
      virt.allow_set_actual = false
      vm = virt.add(Virt::VMEmulator::VM.simple('vm0'))
      vm.start
      virt_cache = Virt::Cache.new(virt, System::Emulator.new)
      assert_equal 2.GiB, vm.to_mem_stat.actual

      b = Virt::BallooningVM.new(virt_cache, 'vm0')
      b.min_actual = 2.GiB
      b.update
      # should issue no update - the VM is just starting. Not the whole string: the
      # emulator's used-memory ramp is on the wall clock, so the byte figure moves.
      assert_equal 0, b.status.memory_delta
      assert_includes b.status.to_s, 'not lowering memory: backing off for 20.0s'

      virt.allow_set_actual = true
      # Timecop, not Uptime: what has to advance here is the emulator's {Interpolator}
      # start-up ramp, which is on the wall clock. The back-off stays armed throughout —
      # which is the point of the test.
      Timecop.freeze(Time.now + 10) do
        # overshoot the used memory
        vm.memory_app = 4.GiB
        virt_cache.update
        # ballooning should issue the memory_resize command immediately
        b.update

        assert_equal 'VM reports 1.9G (100%), raising memory by 30% to 2.6G: usage is at or over ' \
                     'the 65% trigger; d=30', b.status.to_s
        assert_equal 2_791_728_742, vm.to_mem_stat.actual
      end
    end

    it 'refuses to grow past the VM configured maximum' do
      cache, b = ballooner(mem_at(70, actual: 8.GiB), info: Virt::DomainInfo.new('vm0', 1, 8.GiB))
      b.update
      assert_equal 'VM reports 5.5G (70%), want to raise memory (usage is at or over the 65% trigger) ' \
                   "but can't go over configured max mem 8G; d=0", b.status.to_s
      assert_equal :at_max, b.status.kind
      assert_equal 'at its 8G max: 70% used', b.status.brief
      assert_equal [], cache.set_actuals
    end

    it 'still raises a VM configured with less than min_actual' do
      cache, b = ballooner(mem_at(70), info: Virt::DomainInfo.new('vm0', 1, 4.GiB), min_actual: 8.GiB)
      b.update
      assert_equal 'VM reports 1.3G (70%), raising memory by 30% to 2.6G: usage is at or over the 65% trigger; d=30', b.status.to_s
      assert_equal [2_791_728_742], cache.set_actuals
    end
  end

  context 'sweet spot (between the decrease and increase triggers)' do
    it 'does nothing at 60% usage' do
      cache, b = ballooner(mem_at(60))
      b.update
      assert_equal 'VM reports 1.1G (60%), nothing to do; d=0', b.status.to_s
      assert_equal [], cache.set_actuals
    end

    it 'does nothing just above the decrease trigger (56%)' do
      cache, b = ballooner(mem_at(56))
      b.update
      assert_equal 'VM reports 1.1G (56%), nothing to do; d=0', b.status.to_s
      assert_equal [], cache.set_actuals
    end
  end

  context 'decreasing memory (usage falls to the trigger)' do
    it 'decreases by 10% at exactly the 55% trigger, once past back-off' do
      cache, b = ballooner(mem_at(55))
      Uptime.travel(21) { b.update } # past the 20s boot back-off
      assert_equal 'VM reports 1.0G (55%), lowering memory by 10% to 1.8G: usage is at or under the 55% trigger; d=-10', b.status.to_s
      assert_equal 'lowered to 1.8G: 55% used', b.status.brief
      assert_equal [1_932_735_283], cache.set_actuals
    end

    it 'holds off decreasing while backing off' do
      cache, b = ballooner(mem_at(40))
      b.update # still inside the boot back-off
      assert_equal 0, b.status.memory_delta
      assert b.status.to_s.include?('backing off'), b.status.to_s
      assert_equal :backing_off, b.status.kind
      assert_equal 'holding 20s: settling', b.status.brief
      assert_equal [], cache.set_actuals
    end

    it 'backs off anew after the VM was gone: it may have been rebooted meanwhile' do
      cache, b = ballooner(mem_at(40))
      Uptime.travel(21) do # past the first boot back-off
        b.gone
        assert_equal :stopped, b.standing.kind
        b.update
        assert_equal :backing_off, b.status.kind
        assert_equal [], cache.set_actuals
      end
    end

    it 'enabled= clears back-off so a decrease acts immediately' do
      cache, b = ballooner(mem_at(40))
      b.update
      assert_equal 0, b.status.memory_delta # blocked by back-off
      b.enabled = true                      # user re-affirms; clears back-off
      b.update
      assert_equal(-10, b.status.memory_delta)
      assert_equal 1, cache.set_actuals.size
    end

    it 'floors a VM configured with less than twice min_actual at half its maximum' do
      cache, b = ballooner(mem_at(40, actual: 2200.MiB), info: Virt::DomainInfo.new('vm0', 1, 4.GiB), min_actual: 8.GiB)
      Uptime.travel(21) { b.update }
      assert_equal [2.GiB], cache.set_actuals # 10% off 2200M is 1980M, under the 2G floor
    end

    it 'does not raise a VM booted below its floor when it votes to lower' do
      cache, b = ballooner(mem_at(40, actual: 1.GiB), info: Virt::DomainInfo.new('vm0', 1, 4.GiB), min_actual: 8.GiB)
      Uptime.travel(21) { b.update }
      assert_equal 'VM reports 358M (40%), not lowering memory: below its 2G floor; d=0', b.status.to_s
      assert_equal 'below its 2G floor', b.status.brief
      assert_equal [], cache.set_actuals
    end

    it 'does nothing when the decrease would clamp back to the current size' do
      cache, b = ballooner(mem_at(40), min_actual: 2.GiB) # floor == current actual
      Uptime.travel(21) { b.update }
      assert_equal 'VM reports 768M (40%), not lowering memory: at its 2G floor; d=0', b.status.to_s
      assert_equal :at_floor, b.status.kind
      assert_equal 'at its 2G floor', b.status.brief
      assert_equal [], cache.set_actuals
    end
  end

  # The voter and the vetoer have their own specs; these cover the wiring — that each of
  # the two answers reaches the branch it belongs to, and nothing else.
  context 'the swap-out counter' do
    # A guest that wrote 100 MiB to swap over the 5s between its two samples: 20 MiB/s,
    # far above either 1 MiB/s noise floor.
    def swapping_ballooner(percent, **)
      ballooner(mem_at(percent, swap_out: 100.MiB), prev_mem: mem_at(percent, at: now_secs - 5), **)
    end

    # The sample after a burst: swap_out has stopped advancing, so the rate is 0 again.
    #
    # @param cache [BallooningFakeCache] the cache to push it onto
    # @param percent [Integer] guest usage the quiet sample reports
    # @return [void]
    def go_quiet(cache, percent)
      cache.next_sample(mem_at(percent, swap_out: 100.MiB, at: now_secs + 5))
    end

    it 'raises a guest that is swapping, whatever its usage figure says' do
      cache, b = swapping_ballooner(40) # 40% is deep in shrink territory
      b.update
      assert_equal 'VM reports 768M (40%), raising memory by 30% to 2.6G: the guest is ' \
                   'swapping out 20M/s; d=30', b.status.to_s
      assert_equal [2_791_728_742], cache.set_actuals
    end

    it 'says so when the vote and the usage trigger agree' do
      cache, b = swapping_ballooner(65)
      b.update
      assert_equal 'VM reports 1.2G (65%), raising memory by 30% to 2.6G: usage is at or over the ' \
                   '65% trigger, the guest is swapping out 20M/s; d=30', b.status.to_s
      assert_equal 'raised to 2.6G: 65% used, swapping out 20M/s', b.status.brief
      assert_equal [2_791_728_742], cache.set_actuals
    end

    it 'explains a vote it cannot act on, rather than blaming the usage figure' do
      cache, b = swapping_ballooner(40, info: Virt::DomainInfo.new('vm0', 1, 2.GiB))
      b.update
      assert_equal 'VM reports 768M (40%), want to raise memory (the guest is swapping out 20M/s) ' \
                   "but can't go over configured max mem 2G; d=0", b.status.to_s
      assert_equal 'at its 2G max: swapping out 20M/s', b.status.brief
      assert_equal [], cache.set_actuals
    end

    it 'refuses to shrink a guest that stopped swapping less than a minute ago' do
      cache, b = swapping_ballooner(40)
      b.update # raises, and arms the veto
      go_quiet(cache, 40)
      Uptime.travel(21) { b.update } # past the 20s boot back-off, inside the 60s veto
      assert_equal 'VM reports 768M (40%), not lowering memory: the guest swapped recently; ' \
                   'holding its memory for 39.0s; d=0', b.status.to_s
      assert_equal :holding, b.status.kind
      assert_equal 'holding 39s: the guest swapped', b.status.brief
      assert_equal 1, cache.set_actuals.size, 'the raise, and no shrink after it'
    end

    it 'lets the guest veto replace a raise on the pane at once' do
      cache, b = swapping_ballooner(40)
      b.update
      go_quiet(cache, 40)
      b.update # inside the 10s a change stays up, but the guest's veto is news
      assert_equal :holding, b.standing.kind
    end

    it 'shrinks once the veto lapses' do
      cache, b = swapping_ballooner(40)
      b.update
      go_quiet(cache, 40)
      Uptime.travel(61) { b.update }
      assert_equal 'VM reports 768M (40%), lowering memory by 10% to 1.8G: usage is at or under the 55% trigger; d=-10', b.status.to_s
      assert_equal [2_791_728_742, 1_932_735_283], cache.set_actuals
    end

    it 'leaves a guest whose balloon reports no swap counters at all to the usage figure' do
      cache, b = ballooner(mem_at(40, swap_out: nil), prev_mem: mem_at(40, swap_out: nil, at: now_secs - 5))
      Uptime.travel(21) { b.update }
      assert_equal(-10, b.status.memory_delta)
      assert_equal [1_932_735_283], cache.set_actuals
    end
  end

  # What the VM pane draws from: {Virt::BallooningVM#standing}, and its one exception to
  # "the latest decision".
  context 'standing' do
    it 'keeps a raise up for 10s, through the ticks with no new data' do
      _cache, b = ballooner(mem_at(65))
      b.update
      b.update
      assert_equal :no_new_data, b.status.kind
      assert_equal 'raised to 2.6G: 65% used', b.standing.brief
      Uptime.travel(11) do
        b.update
        assert_equal :fine, b.standing.kind
        assert_equal '', b.standing.brief
      end
    end

    it 'keeps a lower up over the back-off it arms' do
      cache, b = ballooner(mem_at(40))
      Uptime.travel(21) do # past the 20s boot back-off
        b.update
        cache.next_sample(mem_at(40, actual: 1_932_735_283, at: now_secs + 5))
        b.update
        assert_equal :backing_off, b.status.kind
        assert_equal 'lowered to 1.8G: 40% used', b.standing.brief
      end
    end

    it 'shows a cap at once, even right after a change' do
      cache, b = ballooner(mem_at(65, actual: 8.GiB), info: Virt::DomainInfo.new('vm0', 1, 10.GiB))
      b.update # raises 8G to the 10G max
      cache.next_sample(mem_at(70, actual: 10.GiB, at: now_secs + 5))
      b.update
      assert_equal :at_max, b.standing.kind
    end

    it 'drops the last change once the VM stops' do
      _cache, b = ballooner(mem_at(65))
      b.update
      b.enabled = false
      b.update
      assert_equal :disabled, b.standing.kind
    end
  end

  it 'info-logs each change, and each turn into a state worth knowing, once' do
    log = Helpers.setup_dummy_logger
    cache, b = ballooner(mem_at(65, actual: 8.GiB), info: Virt::DomainInfo.new('vm0', 1, 10.GiB))
    b.update # raises to the max
    cache.next_sample(mem_at(70, actual: 10.GiB, at: now_secs + 5))
    b.update
    b.update # still at max, the same sample: no second line
    lines = log.string.lines.grep(/info/)
    assert_equal 2, lines.size, log.string
    assert_includes lines[0], 'vm0: VM reports 5.1G (65%), raising memory by 30% to 10G: usage is at or over the 65% trigger'
    assert_includes lines[1], 'vm0: VM reports 6.9G (70%), want to raise memory (usage is at or over the 65% trigger) ' \
                              "but can't go over configured max mem 10G"
  end

  it 'skips a second update on the same guest data' do
    cache, b = ballooner(mem_at(65))
    b.update # acts on this snapshot
    assert_equal 30, b.status.memory_delta
    b.update # same last_updated -> nothing new to decide on
    assert_equal 'no new data; d=0', b.status.to_s
    assert_equal 1, cache.set_actuals.size
  end
end
