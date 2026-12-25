# frozen_string_literal: true

module Virt
  class Fleet
    # Runs one connection's polled reads, giving up on one that hangs:
    #
    #   lane = Lane.new
    #   lane.run { virsh.domain_data }   # the block's answer, or its exception
    #   lane.run { virsh.domain_data }   # raises after 8s if libvirt accepted and never replied…
    #   lane.run { virsh.domain_data }   # …and at once from then on, until that read has ended
    #   lane.close
    #
    # A read given up on is left running, its answer dropped: one stuck `virsh` per outage rather
    # than one per tick. See design/decisions.md D_fleet.
    #
    # == Thread-safety
    #
    # Reads never overlap, so what they touch needs no lock ({GuestSampler}). {#run} is for one
    # thread, the one that polls; {#close} may come from another.
    class Lane
      # Over the 6s a wedged guest agent can take of one swap read (three calls of
      # {GuestAgent::TIMEOUT_SECONDS}), or one sick guest would pass for a dead libvirt.
      # @return [Float]
      DEADLINE_SECONDS = 8.0

      # @param deadline [Float] seconds a read may take; lowered by the specs, which hang one
      def initialize(deadline: DEADLINE_SECONDS)
        @deadline = deadline
        # Thread, nil: the latest read's.
        @worker = nil
        @closed = false
      end

      # @yieldreturn [Object] what was read
      # @return [Object] the block's answer
      # @raise [RuntimeError] if it takes longer than the deadline, an earlier one still runs, or
      #   the lane is closed
      # @raise [StandardError] whatever the block raises
      def run
        raise 'closed' if @closed
        raise 'still no answer to an earlier read' if @worker&.alive?

        @worker = Thread.new do
          Thread.current.report_on_exception = false # {Thread#join} raises it in the caller
          yield
        end
        raise "no answer within #{@deadline}s" unless @worker.join(@deadline)

        @worker.value
      end

      # Stops a read still running, which would otherwise hold its {VirshSession}'s mutex and
      # block that one's {VirshSession#close}.
      # @return [void]
      def close
        @closed = true
        @worker&.kill&.join
      rescue StandardError => e
        # The latest read's own failure, which {#run} raised already.
        $log.debug("closing: #{e.message.strip}")
      end
    end
  end
end
