module BlueHydra
  # Wakes a thread that waits in IO.select: the waiter selects on #io beside
  # its own descriptors and calls #clear once it is awake. Any thread or signal
  # handler may ring it (no mutex, which a handler could not take). For a
  # thread that waits on no descriptor there is WakeSignal.
  class WakePipe
    attr_reader :io

    def initialize
      @io, @writer = IO.pipe
    end

    # A full pipe is already readable, so that ring is not lost.
    def ring
      @writer.write_nonblock(".", exception: false)
      nil
    end

    def clear
      nil while @io.read_nonblock(64, exception: false).is_a?(String)
    end
  end
end
