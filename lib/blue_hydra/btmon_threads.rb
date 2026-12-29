module BlueHydra
  # The threads that turn btmon's output into chunks. Included by BtmonWorker
  # and, for specs, which run them in their own process, by Runner. The includer
  # has the accessors command, raw_queue, chunk_queue, btmon_thread,
  # chunker_thread and on_thread_end, and @btmon_mutex, which serialises changes
  # of btmon_thread.
  module BtmonThreads
    # Have on_thread_end run once the thread in accessor +name+ ends, unless
    # another has replaced it by then (replace_btmon_thread).
    def watch_thread(name)
      watched = public_send(name)
      Thread.new do
        begin
          watched.join
        rescue Exception
          nil # raised by the thread that ended, which has reported it
        end
        current = @btmon_mutex.synchronize { public_send(name) }
        on_thread_end&.call if current.equal?(watched)
      end
    end

    # Keywords for BtmonHandler.new.
    def btmon_options
      {}
    end

    # Start the thread which runs the specified command
    # replacing is a btmon thread being stopped, waited for before the new
    # btmon starts so the two never both read.
    def start_btmon_thread(replacing = nil)
      BlueHydra.logger.info("Btmon thread starting")
      self.btmon_thread = Thread.new do
        begin
          replacing&.join(5)
          # spawn the handler for btmon and pass in the shared raw queue as a
          # param so that it can feed data back into the runner threads
          BlueHydra::BtmonHandler.new(
            self.command,
            self.raw_queue,
            **btmon_options
          )
        rescue BtmonExitedError
          BlueHydra.logger.error("Btmon thread exiting...")
          BlueHydra.send_event('blue_hydra',
            {key: 'blue_hydra_btmon_exited',
          title: 'Blue Hydras Btmon Thread Exited',
          message: "Btmon Thread exited...",
          severity: 'ERROR'
          })
        rescue => e
          BlueHydra.logger.error("Btmon thread #{e.message}")
          e.backtrace.each do |x|
            BlueHydra.logger.error("#{x}")
          end
          BlueHydra.send_event('blue_hydra',
          {key: 'blue_hydra_btmon_thread_error',
          title: 'Blue Hydras BTmon Thread Encountered An Error',
          message: "Btmon thread #{e.message}",
          severity: 'ERROR'
          })
        end
      end
      watch_thread(:btmon_thread)
    end

    # The new thread is assigned before the old one is killed, so that
    # watch_thread does not take the old one's end for the end of btmon.
    def replace_btmon_thread
      old = btmon_thread
      start_btmon_thread(old)
      old&.kill
    end

    # Groups the messages into one chunk per device.
    def start_chunker_thread
      BlueHydra.logger.info("Chunker thread starting")
      self.chunker_thread = Thread.new do
        loop do
          begin
            # handler, pass in chunk queue for data to be fed back out
            chunker = BlueHydra::Chunker.new(
              self.raw_queue,
              self.chunk_queue
            )
            chunker.chunk_it_up
            break if self.raw_queue.closed? # stop has ended the pipeline
          rescue => e
            BlueHydra.logger.error("Chunker thread #{e.message}")
            e.backtrace.each do |x|
              BlueHydra.logger.error("#{x}")
            end
            BlueHydra.logger.warn("Restarting Chunker...")
            BlueHydra.send_event('blue_hydra',
            {key: 'blue_hydra_chunker_error',
            title: 'Blue Hydras Chunker Thread Encountered An Error',
            message: "Chunker thread error: #{e.message}",
            severity: 'ERROR'
            })
          end
          sleep 1
        end
      end
      watch_thread(:chunker_thread)
    end
  end
end
