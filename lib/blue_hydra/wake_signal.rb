module BlueHydra
  # Wakes a thread that waits on more than one source of work. Any thread may
  # ring it; ringing never blocks on the waiter.
  #
  # The waiter reads #count before it looks for work and passes that to #wait,
  # so a ring that lands while it is working ends the next wait at once:
  #
  #   loop do
  #     seen = signal.count
  #     do_pending_work
  #     signal.wait(seen, seconds_left)
  #   end
  class WakeSignal
    def initialize
      @mutex = Mutex.new
      @rung  = ConditionVariable.new
      @count = 0
    end

    def count
      @mutex.synchronize { @count }
    end

    def ring
      @mutex.synchronize do
        @count += 1
        @rung.broadcast
      end
    end

    # Block until the signal has been rung since +seen+ was read, or +timeout+
    # seconds have passed. Returns whether it was rung.
    def wait(seen, timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      @mutex.synchronize do
        while @count == seen
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if remaining <= 0
          @rung.wait(@mutex, remaining)
        end
        true
      end
    end
  end
end
