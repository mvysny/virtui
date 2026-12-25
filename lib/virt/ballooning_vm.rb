# frozen_string_literal: true

module Virt
  # Auto-scales the memory of a single VM by polling a set of *inputs* and acting on what
  # they say. Call {#update} every ~2s.
  #
  # == The inputs
  #
  # Each input is a small object under `lib/virt/ballooning_vm/`, fed this tick's
  # {Cache::VMCache} via `observe` and asked one question, which it answers with a `String`
  # reason or `nil` for "no opinion". There are two kinds:
  #
  # - a **voter** (`vote_reason`) asks for a change — {MemLevelRaiseVoter},
  #   {SwapOutRaiseVoter} on the raise side, {MemLevelShrinkVoter} on the lower side;
  # - a **vetoer** (`veto_reason`) blocks one — {SwapOutShrinkVetoer},
  #   {BackOffShrinkVetoer}, both against lowering.
  #
  # The division of labour: **an input decides *whether* and says *why*; this class decides
  # *how much*.** So every threshold lives on the input that reads it and every rate lives
  # here, and a new consideration arrives as another class in one of the lists rather than
  # as another branch in {#update}.
  #
  # == The rules
  #
  # 1. Any raise vote wins outright — a VM that needs RAM needs it now, and nothing vetoes
  #    a raise.
  # 2. Otherwise a lower needs a voter for it *and* no vetoer against it.
  # 3. Otherwise nothing happens.
  #
  # Asymmetric on purpose, and rule 1 is where the asymmetry lives: raises are immediate and
  # unopposed, lowering is voted, vetoable and rate-limited.
  #
  # Does nothing at all if the VM lacks ballooning support, is shut off, reports stale data,
  # or the user has disabled it. Memory never drops below {#floor} nor rises above the
  # VM's configured maximum. `README.md` states the resulting behaviour for users.
  #
  # UI-thread-confined.
  class BallooningVM
    # @param virt_cache [Cache] the runtime cache to read VM data from and act through
    # @param vmid [String] the VM name
    # @param config [Config::Ballooning] the triggers and the floor
    # @param enabled [Boolean] whether it starts enabled
    def initialize(virt_cache, vmid, config: Config::Ballooning.new, enabled: true)
      @virt_cache = virt_cache
      @vmid = vmid
      @min_actual = config.min_actual_gib.GiB

      # How much to raise by, as a percentage: 30 means the actual goes to 130%. No
      # back-off gates it, so this is also a velocity — one hop per new guest sample, i.e.
      # roughly one per 5s. See design/decisions.md D_swap_raise_vote for what that costs.
      @increase_memory_by = 30

      # How much to lower by, as a percentage: 10 means the actual goes to 90%. Deliberately
      # a third of the raise, and gated by {BackOffShrinkVetoer} on top.
      @decrease_memory_by = 10

      # How long to veto lowering after we change a VM's memory, in seconds. A Linux guest
      # applies a decrease gradually, over 5..15 seconds depending on how big it is;
      # stacking another decrease on top before it settles would compound blindly. 10s is
      # enough because we only ever decrease by 10%, which lands at the fast end.
      @back_off_seconds = 10

      # Same, after a VM starts — booting takes ~15s, and the guest's memory figures mean
      # nothing until it's up.
      @boot_back_off_seconds = 20

      @back_off = BackOffShrinkVetoer.new
      @raise_voters = [MemLevelRaiseVoter.new(trigger_at: config.raise_at_percent), SwapOutRaiseVoter.new]
      @shrink_voters = [MemLevelShrinkVoter.new(trigger_at: config.shrink_at_percent)]
      # The guest's own objection first: it says more than "we just did something".
      @shrink_vetoers = [SwapOutShrinkVetoer.new, @back_off]
      @inputs = @raise_voters + @shrink_voters + @shrink_vetoers

      # We don't know what state the VM is in — it could have been started seconds ago.
      @back_off.arm @boot_back_off_seconds

      # How long {#standing} keeps a raise or a lower up, in seconds. The tick of the change
      # alone is one 2s frame, too short to see; past ~10s "fine" is the truth again. Not
      # shorter than @back_off_seconds, or the back-off every change arms would show next.
      @acted_seconds = 10

      # {Boolean} if the VM was running during the last ballooning update
      @was_running = false

      # {Integer | nil} {MemoryStat#last_updated} of the data the last decision was made
      # on; guards against acting twice on the same guest sample.
      @last_update_at = nil

      # {Boolean} the user can manually disable ballooning for a VM.
      @enabled = enabled

      # {Status} this tick's; the latest one not `:no_new_data`; the latest raise or lower,
      # `nil` before the first; and how long {#standing} keeps that one up.
      @status = Status.new(kind: :fine, text: '')
      @decided = @status
      @action = nil
      @acted = Cooldown::ELAPSED
    end

    # @return [Integer] floor for the `actual` memory of a VM configured with at least twice
    #   this, in bytes; a smaller VM floors at half its maximum instead ({#floor})
    attr_accessor :min_actual

    # The lowest `actual` this VM is ever shrunk to: {#min_actual}, or half the VM's configured
    # maximum if that is less. Not {#min_actual} alone: a VM configured with less than it would
    # never be ballooned at all. QEMU's own overhead means the guest OS sees somewhat less.
    #
    # @param max_memory [Integer] the VM's configured maximum, in bytes
    # @return [Integer] the floor, in bytes
    def floor(max_memory) = [@min_actual, max_memory / 2].min

    # The outcome of one ballooning {#update} for a VM, in three lengths:
    #
    #   status.kind    # => :raised
    #   status.brief   # => "raised to 2.6G: 65% used"
    #   status.text    # => "VM reports 1.2G (65%), raising memory by 30% to 2.6G: usage is at or over the 65% trigger"
    #
    # @!attribute [r] kind
    #   @return [Symbol] one of {KINDS}
    # @!attribute [r] text
    #   @return [String] the full decision and every reason behind it, for the log
    # @!attribute [r] brief
    #   @return [String] the VM pane header's words; `''` for a kind the pane already shows
    #     another way, or that needs no words
    # @!attribute [r] memory_delta
    #   @return [Integer] percentage change applied: `0` for no change, positive for an
    #     increase, negative for a decrease
    class Status < Data.define(:kind, :text, :brief, :memory_delta)
      # @return [Array<Symbol>] every {#kind}: `:fine` has nothing to do, `:no_new_data`
      #   already acted on this guest sample, `:holding` is a lower the guest vetoed and
      #   `:backing_off` one our own back-off did; the rest say what they are
      KINDS = %i[fine no_new_data raised lowered holding backing_off at_floor at_max
                 unsupported stale disabled stopped].freeze

      # @raise [RuntimeError] if `kind` is not one of {KINDS}
      # @param kind [Symbol] one of {KINDS}
      # @param text [String] see {#text}
      # @param brief [String] see {#brief}
      # @param memory_delta [Integer] see {#memory_delta}
      def initialize(kind:, text:, brief: '', memory_delta: 0)
        raise "unknown kind #{kind.inspect}" unless KINDS.include?(kind)

        super
      end

      # @return [String] `text; d=memory_delta`
      def to_s = "#{text}; d=#{memory_delta}"
    end

    # @return [Status] this tick's decision, as it happened
    attr_reader :status

    # The decision that stands for this VM, which is what the VM pane shows: the latest one
    # on fresh guest data, except that a raise or a lower stays up for 10s.
    #
    # A change outranks `:fine` and `:backing_off` but nothing else. The back-off is the
    # change's own aftermath: let it in and "lowered to 1.8G" gives way to "holding 9s"
    # on the very next sample. A guest veto, a cap or the VM stopping is news, and wins.
    #
    # @return [Status]
    def standing
      return @action if @acted.active? && %i[fine raised lowered backing_off].include?(@decided.kind)
      # A change whose 10s ran out before the next guest sample came in.
      return Status.new(kind: :fine, text: @decided.text) if %i[raised lowered].include?(@decided.kind)

      @decided
    end

    # @return [Boolean] true if automatic ballooning is enabled.
    def enabled? = @enabled

    # @return [Boolean] if the VM was running during the last ballooning update
    def was_running? = @was_running

    # Enables or disables automatic ballooning for this VM. Clears the back-off so the
    # user's manual change takes effect on the next {#update}.
    #
    # @param enabled [Boolean] `true` to enable, `false` to disable
    # @return [void]
    def enabled=(enabled)
      @enabled = !!enabled
      @back_off.forget # This is user manual action, user wants to see effects now.
    end

    # Runs one control step: feeds every input this tick's data, applies the rules above,
    # and records what happened in {#status} and {#standing}. Info-logs every raise and
    # lower, and every turn into `:holding`, `:at_floor` or `:at_max`, with the full
    # {Status#text}; the rest of the ticks only reach the debug log, through {Ballooning}.
    #
    # @return [void]
    # @raise [RuntimeError] if the VM is running but its {DomainInfo} can't be found
    def update
      step
      return if @status.kind == :no_new_data

      acted = %i[raised lowered].include?(@status.kind)
      if acted || (%i[holding at_floor at_max].include?(@status.kind) && @status.kind != @decided.kind)
        $log.info "#{@vmid}: #{@status.text}"
      end
      @decided = @status
      return unless acted

      @action = @status
      @acted = Cooldown.of(@acted_seconds)
    end

    # Call instead of {#update} while the VM is not listed. It may come back freshly booted, so
    # it is treated as stopped; only {#enabled?} survives.
    #
    # @return [void]
    def gone
      stopped 'vm gone, doing nothing'
      @decided = @status
    end

    private

    # {#update} short of the bookkeeping {#standing} reads.
    #
    # @return [void]
    # @raise [RuntimeError] if the VM is running but its {DomainInfo} can't be found
    def step
      unless @enabled
        @status = Status.new(kind: :disabled, text: 'ballooning disabled by user')
        reset
        return
      end

      mem_stat = @virt_cache.memstat(@vmid)
      if mem_stat.nil? || !@virt_cache.running?(@vmid)
        # VM is shut off. Don't fiddle with the memory. Back off until it boots up.
        stopped 'vm stopped, doing nothing'
        return
      end

      @was_running = true

      # If the VM has no support for ballooning, do nothing
      unless mem_stat.guest_data_available?
        @status = Status.new(kind: :unsupported, text: 'ballooning unsupported by the VM')
        return
      end

      # Don't act on stale guest data — e.g. just after the VM started, before it completes
      # its first stats collection cycle, the numbers still reflect a nearly-empty boot-time
      # guest. Resizing on those would wrongly shrink a VM that's actually busy.
      vm_cache = @virt_cache.cache(@vmid)
      if vm_cache&.stale?
        @status = Status.new(kind: :stale, text: 'guest memory data is stale, doing nothing')
        return
      end

      # Ahead of the guards below: an input's clock must advance on every sample, not only
      # on the ones whose decision reaches it.
      @inputs.each { |it| it.observe vm_cache }

      # Check whether we already did some action (mem increase/decrease) on this VM data.
      if @last_update_at == mem_stat.last_updated
        @status = Status.new(kind: :no_new_data, text: 'no new data')
        return
      end

      decide mem_stat
    end

    # Polls the inputs, applies the three rules and carries out whatever they call for.
    #
    # @param mem_stat [MemoryStat] this tick's guest memory stats
    # @return [void]
    # @raise [RuntimeError] if the VM's {DomainInfo} can't be found
    def decide(mem_stat)
      report = "VM reports #{format_byte_size(mem_stat.guest_mem.used)} (#{mem_stat.guest_mem.percent_used}%)"

      raisers = @raise_voters.select(&:vote_reason)
      # Only asked when nothing wants a raise, and the vetoers only when something wants a
      # lower: a reason nobody acts on has no business in the status line.
      lowerers = raisers.empty? ? @shrink_voters.select(&:vote_reason) : []
      vetoer = lowerers.empty? ? nil : @shrink_vetoers.find(&:veto_reason)

      if !raisers.empty?
        resize mem_stat, @increase_memory_by, report, raisers
      elsif !vetoer.nil?
        @status = Status.new(kind: vetoer.equal?(@back_off) ? :backing_off : :holding,
                             text: "#{report}, not lowering memory: #{vetoer.veto_reason}", brief: vetoer.brief)
      elsif !lowerers.empty?
        resize mem_stat, -@decrease_memory_by, report, lowerers
      else
        @status = Status.new(kind: :fine, text: "#{report}, nothing to do")
      end
    end

    # Applies one change of `memory_delta` percent, or explains why it can't be applied.
    #
    # @param mem_stat [MemoryStat] this tick's guest memory stats
    # @param memory_delta [Integer] percentage change: positive raises, negative lowers
    # @param report [String] what the guest reported, for the status line
    # @param voters [Array<#vote_reason, #brief>] the voters asking for the change
    # @return [void]
    # @raise [RuntimeError] if the VM's {DomainInfo} can't be found
    def resize(mem_stat, memory_delta, report, voters)
      because = voters.map(&:vote_reason).join(', ')
      brief = voters.map(&:brief).join(', ')
      info = @virt_cache.info(@vmid)
      raise 'unexpected: info is nil' if info.nil?

      max_memory = info.max_memory
      lowest = floor(max_memory)
      new_actual = (mem_stat.actual * (memory_delta + 100) / 100).clamp(lowest..max_memory)
      # A VM booted below its floor stays there: the floor stops a lower, never turns it into a raise.
      new_actual = mem_stat.actual if memory_delta.negative? && new_actual > mem_stat.actual
      if new_actual == mem_stat.actual
        @status = if memory_delta.positive?
                    Status.new(kind: :at_max,
                               text: "#{report}, want to raise memory (#{because}) but can't go over " \
                                     "configured max mem #{format_byte_size(new_actual)}",
                               brief: "at its #{format_byte_size(max_memory)} max: #{brief}")
                  else
                    where = "#{mem_stat.actual < lowest ? 'below' : 'at'} its #{format_byte_size(lowest)} floor"
                    Status.new(kind: :at_floor, text: "#{report}, not lowering memory: #{where}", brief: where)
                  end
        return
      end

      @back_off.arm @back_off_seconds
      raised = memory_delta.positive?
      @status = Status.new(
        kind: raised ? :raised : :lowered,
        text: "#{report}, #{raised ? 'raising' : 'lowering'} memory by #{memory_delta.abs}% to " \
              "#{format_byte_size(new_actual)}: #{because}",
        brief: "#{raised ? 'raised' : 'lowered'} to #{format_byte_size(new_actual)}: #{brief}", memory_delta:
      )
      @last_update_at = mem_stat.last_updated
      @virt_cache.set_actual(@vmid, new_actual)
    end

    # @param text [String] see {Status#text}
    # @return [void]
    def stopped(text)
      @status = Status.new(kind: :stopped, text: text)
      reset
      @back_off.arm @boot_back_off_seconds
    end

    # Forgets everything observed about a VM we are no longer steering — it is stopped, or
    # the user switched ballooning off. Its guest's counters reset with it, so nothing seen
    # before applies to the next boot.
    #
    # @return [void]
    def reset
      @inputs.each(&:forget)
      @last_update_at = nil
      @was_running = false
      @acted = Cooldown::ELAPSED
    end
  end
end
