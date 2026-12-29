module BlueHydra
  # Runs btmon and sends its output in chunks, in a process of its own (.run), so
  # that btmon, which waits until its terminal is read, waits for nothing else of
  # ours. The only request is :run with the command, which replaces a btmon that
  # is running.
  class BtmonWorker
    include BtmonThreads

    # Chunks sent in one message at most.
    BATCH = 100

    # Seconds between looks at what btmon's socket dropped.
    DROPS_INTERVAL = 1

    COUNTERS = %i[multi_address_chunk zero_address_chunk multi_unique_address_chunk truncation_detected
                  handle_mapped handle_unmapped].map { |name| :"increment_#{name}_count" }.freeze

    attr_accessor :command, :raw_queue, :chunk_queue, :btmon_thread, :chunker_thread, :on_thread_end

    # +connector+: btmon listens to an adapter that only connects (BtmonHandler).
    def self.run(parent, connector: false)
      parent.forward(BlueHydra, :send_event)
      parent.forward(BlueHydra::CliUserInterfaceTracker, *COUNTERS)
      parent.forward(BlueHydra::SignalCompare, :connector_heard)
      new(parent, connector: connector).run
    end

    def initialize(parent, connector: false)
      @parent      = parent
      @connector   = connector
      @btmon_mutex = Mutex.new
      @raw_queue   = Queue.new
      @chunk_queue = Queue.new
    end

    # Until the parent is done with us, or btmon, or the end of a capture, is.
    def run
      ending = Queue.new
      self.on_thread_end = -> { ending << true }
      start_chunker_thread
      sender = Thread.new { send_chunks }
      sender.report_on_exception = false
      Thread.new do
        @parent.each_request { |_, command| run_command(command) }
      ensure
        ending << true
      end
      ending.pop
      finish(sender)
    end

    def btmon_options
      { connector: @connector }
    end

    private

    def run_command(command)
      @btmon_mutex.synchronize do
        self.command = command
        replace_btmon_thread
      end
    end

    # In the order of the pipeline, so that nothing is added behind a stage that
    # has ended. The btmon thread closes its logs as it ends.
    def finish(sender)
      @btmon_mutex.synchronize do
        btmon_thread&.kill
        btmon_thread&.join(5)
      end
      raw_queue.close
      chunker_thread.kill unless sender.alive? # the parent is gone
      chunker_thread.join
      chunk_queue.close
      sender.join
      @parent.post([:chunks, [], 0, BlueHydra::SocketQueue.drops(:btmon)])
    end

    def send_chunks
      looked = 0
      while (chunk = chunk_queue.pop)
        batch = [chunk]
        batch << chunk_queue.pop until batch.size == BATCH || chunk_queue.empty?
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if now - looked >= DROPS_INTERVAL
          drops  = BlueHydra::SocketQueue.drops(:btmon)
          looked = now
        end
        @parent.post([:chunks, batch, raw_queue.length + chunk_queue.length, drops])
        drops = nil
      end
    end
  end
end
