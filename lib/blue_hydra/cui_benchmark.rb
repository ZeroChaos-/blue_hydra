require 'io/console'
require 'pty'
require 'blue_hydra/benchmark'

module BlueHydra
  # bin/blue_hydra --benchmark-cui: what the CUI's device table and its drawing
  # cost, in CPU time of the thread doing it.
  class CuiBenchmark < Benchmark
    TERMINAL  = [50, 200].freeze # rows, columns
    TIOCSCTTY = 0x540E
    CROWDS    = [100, 1_000, 5_000].freeze
    MESSAGES  = 2_000
    REDRAWS   = 10

    def run
      super
      @out.puts "Devices   one message   one redraw"
      CROWDS.each do |devices|
        cost = run_in_child { |dir| crowd(dir, devices) }
        @out.puts format("%7d   %8.0f us   %7.1f ms", devices, 1e6 * cost["message"], 1e3 * cost["redraw"])
      end
    end

    private

    def report_run(number, result)
      @out.puts format("run %d: %7.2f s   table %6.0f us per chunk   %d redraws, %.1f ms each", number, result["seconds"],
                       1e6 * result["table_seconds"] / result["chunks"], result["redraws"],
                       1e3 * result["redraw_seconds"] / result["redraws"])
      @out.flush
    end

    def report_summary(runs)
      kept = runs.sort_by { |run| run["table_seconds"] }[1..-2]
      @out.puts format("Average of %d runs, without the cheapest and the dearest table: %.0f us per chunk", kept.size,
                       1e6 * kept.sum { |run| run["table_seconds"] / run["chunks"] } / kept.size)
      @out.puts format("%d chunks, %d writes, %d devices", *runs.first.values_at("chunks", "writes", "devices"))
    end

    def load_library(dir)
      super
      BlueHydra.daemon_mode = false
      @table   = time(BlueHydra::Runner, :update_cui_status)
      @redraws = time(BlueHydra::CliUserInterface, :render_cui)
      BlueHydra::CliUserInterface.prepend(Module.new { def help_message; end })
    end

    def replay(dir)
      on_a_terminal do
        super.merge("table_seconds" => @table[:seconds], "redraws" => @redraws[:calls],
                    "redraw_seconds" => @redraws[:seconds])
      end
    end

    # The cost of a message and of a redraw with +devices+ in the table.
    def crowd(dir, devices)
      on_a_terminal do
        load_library(dir)
        runner = BlueHydra::Runner.new
        runner.cui_status = {}
        %i[result_queue info_scan_queue le_info_scan_queue l2ping_queue].each { |name| runner.public_send("#{name}=", Queue.new) }
        runner.processing_speed = 0
        (0...devices).each { |n| message(runner, n) }
        random = Random.new(1)
        before = nil
        2.times do # once to warm up
          before = @table[:seconds]
          MESSAGES.times { message(runner, random.rand(devices)) }
        end
        cui  = BlueHydra::CliUserInterface.new(runner)
        keys = %i[_seen vers address rssi name manuf type range]
        REDRAWS.times { cui.render_cui(*TERMINAL, :_seen, "ascending", keys, :disabled) }
        { "message" => (@table[:seconds] - before) / MESSAGES, "redraw" => @redraws[:seconds] / REDRAWS }
      end
    end

    def message(runner, number)
      address = format("02:00:00:%02X:%02X:%02X", number >> 16, number >> 8 & 0xff, number & 0xff)
      now     = Time.now.to_i
      attrs   = { address: [address], last_seen: [now], le_address_type: ["Public (0x00)"], name: ["Device #{number}"],
                  le_rssi: [{ t: now, rssi: "#{-40 - number % 50} dBm" }], company: ["Example (0xffff)"] }
      runner.send(:update_cui_status, [["        LE Address: #{address}"]], attrs, address)
    end

    # Adds up the calls of +method+ and the CPU time they take.
    def time(owner, method)
      totals = { calls: 0, seconds: 0.0 }
      hidden = owner.private_method_defined?(method)
      owner.prepend(Module.new do
        define_method(method) do |*args|
          started = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
          begin
            super(*args)
          ensure
            totals[:seconds] += Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID) - started
            totals[:calls]   += 1
          end
        end
        private method if hidden
      end)
      totals
    end

    # Run the block with a new terminal as the controlling one, whose output
    # another process throws away.
    def on_a_terminal
      master, terminal = PTY.open
      terminal.winsize = TERMINAL
      reader = fork do
        terminal.close
        loop { master.readpartial(65_536) }
      rescue EOFError, SystemCallError
        exit!(0)
      end
      Process.setsid
      terminal.ioctl(TIOCSCTTY, 0)
      $stdin.reopen(terminal)
      $stdout.reopen(terminal)
      yield
    ensure
      if reader
        Process.kill("KILL", reader)
        Process.wait(reader)
      end
    end
  end
end
