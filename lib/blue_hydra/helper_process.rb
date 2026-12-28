module BlueHydra
  # A process forked to do part of the work, so that it need not take turns with
  # the threads of this one for Ruby's lock. Messages go over a pipe each way.
  #
  # Closing the pipe to it tells it to finish what it was given, say goodbye and
  # exit. The kernel closes that pipe when we are killed, so a helper never
  # outlives us. A pipe from it that ends without a goodbye is a crash.
  class HelperProcess
    class Crashed < StandardError; end

    # Both ways: any thread may post, one thread receives.
    class Connection
      def initialize(reader, writer)
        @reader = reader.binmode
        @writer = writer.binmode
        @mutex  = Mutex.new
      end

      # A thread killed in the middle of a message would leave the other side
      # reading the next one as the rest of it.
      def post(message)
        data = Marshal.dump(message)
        Thread.handle_interrupt(Object => :never) do
          @mutex.synchronize { @writer.write([data.bytesize].pack("L"), data) }
        end
      end

      # The next message, or nil when the other side has closed its end.
      def receive
        size = @reader.read(4)
        return unless size&.bytesize == 4
        size = size.unpack1("L")
        data = @reader.read(size)
        Marshal.load(data) if data&.bytesize == size
      end

      def close_writer
        @writer.close
      end

      def close
        [@reader, @writer].each(&:close)
      end
    end

    # What a helper has of its parent.
    class Parent < Connection
      # Have +methods+ of +owner+, which change what only the parent has, run there.
      def forward(owner, *methods)
        parent = self
        owner.singleton_class.prepend(Module.new do
          methods.each do |name|
            define_method(name) do |*args, **options|
              parent.post([:call, owner, name, args, options])
              nil
            end
          end
        end)
      end

      # Yields each request until there are no more.
      def each_request
        while (request = receive)
          if request == [:reopen_logs]
            BlueHydra.initialize_logger
            BlueHydra.update_logger
          else
            yield request
          end
        end
      end
    end

    @running = []

    class << self
      # Fork a process that calls the block with its Parent. What the block
      # returns goes with the goodbye. To be called before other threads or
      # sockets exist, since the child gets a copy of neither or both.
      def start(title, &work)
        from_parent, to_child  = IO.pipe
        from_child, to_parent = IO.pipe
        pid = fork do
          # A signal to every process of ours is for the parent to act on. These
          # are handlers and not "IGNORE", which programs we start would inherit.
          %w[INT TERM HUP].each { |signal| trap(signal) { nil } }
          Process.setproctitle(title)
          [to_child, from_child].each(&:close)
          @running.each(&:close)
          run(title, Parent.new(from_parent, to_parent), work)
        end
        [from_parent, to_parent].each(&:close)
        new(title, pid, Connection.new(from_child, to_child)).tap { |helper| @running << helper }
      end

      def ended(helper)
        @running.delete(helper)
      end

      private

      # exit! keeps the at_exit handlers the parent has from running.
      def run(title, parent, work)
        status = 1
        parent.post([:goodbye, work.call(parent)])
        status = 0
      rescue Errno::EPIPE
        BlueHydra.logger.error("#{title}: nobody reads its messages any more")
      rescue Exception => e
        BlueHydra.logger.error("#{title}: #{e.class}: #{e.message}")
        e.backtrace.each { |line| BlueHydra.logger.error(line) }
      ensure
        exit!(status)
      end
    end

    attr_reader :pid, :title

    def initialize(title, pid, connection)
      @title      = title
      @pid        = pid
      @connection = connection
      @waiter     = Process.detach(pid)
    end

    def post(*request)
      @connection.post(request)
    end

    # Yields each message until the goodbye, and returns what came with that.
    # Runs what the helper forwards here on the calling thread.
    def each_message
      while (message = @connection.receive)
        kind, *detail = message
        case kind
        when :goodbye then return detail.first
        when :call
          owner, name, args, options = detail
          owner.public_send(name, *args, **options)
        else yield message
        end
      end
      raise Crashed, "#{title} ended unexpectedly (#{@waiter.join(1)&.value || 'still running'})"
    end

    def reopen_logs
      post(:reopen_logs)
    rescue IOError, Errno::EPIPE
      nil # on its way out
    end

    # Tell it that there is nothing more to do.
    def finish
      @connection.close_writer
    end

    # Wait for it to exit, and kill it if it does not.
    def reap(timeout = 5)
      close
      return if @waiter.join(timeout)
      BlueHydra.logger.error("#{title} did not exit, killing it")
      Process.kill("KILL", pid)
      @waiter.join
    ensure
      self.class.ended(self)
    end

    def close
      @connection.close
    end
  end
end
