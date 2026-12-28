require 'digest'
require 'etc'
require 'fileutils'
require 'json'
require 'tmpdir'

module BlueHydra
  # bin/blue_hydra --benchmark: replays a capture through the real pipeline
  # RUNS times and reports the time taken.
  #
  # Each run is a forked child with a state directory, and so a database, of
  # its own. The rest of blue_hydra must not be loaded in the parent: loading
  # it is what opens the database.
  class Benchmark
    class Error < StandardError; end

    RUNS         = 5
    FIXTURES_DIR = File.expand_path("../../spec/fixtures", __dir__)
    CAPTURE_GLOB = "*.{log,stdout}{,.gz,.xz}"

    # The largest capture in +dir+. A chunk log is not btmon output.
    def self.largest_fixture(dir = FIXTURES_DIR)
      captures = Dir.glob(File.join(dir, CAPTURE_GLOB)).reject { |path| File.basename(path).include?("_chunk.log") }
      captures.max_by { |path| File.size(path) } ||
        raise(Error, "no capture in #{dir}; name one with --benchmark FILE")
    end

    # Averages of +runs+ without the fastest and the slowest.
    def self.summarise(runs)
      kept  = runs.sort_by { |run| run["seconds"] }[1..-2]
      mean  = ->(key) { kept.sum { |run| run[key] } / kept.size.to_f }
      total = mean.("seconds")
      db    = mean.("db_seconds")
      { runs: kept.size, seconds: total, db_seconds: db, chunks_per_second: kept.first["chunks"] / total,
        writes_per_second: db.zero? ? 0.0 : kept.first["writes"] / db }
    end

    def initialize(capture = nil, out: $stdout)
      @capture = capture ? File.expand_path(capture) : self.class.largest_fixture
      @out     = out
      raise Error, "cannot read #{@capture}" unless File.file?(@capture) && File.readable?(@capture)
      raise Error, "#{@capture} is empty" if File.zero?(@capture)
    end

    def run
      report_start
      load = load_average
      runs = (1..RUNS).map do |number|
        run_in_child.tap { |result| report_run(number, result) }
      end
      check_same_work(runs)
      report_summary(runs)
      @out.puts "Load average: #{load} before, #{load_average} after, on #{Etc.nprocessors} CPUs. " \
                "A busy machine makes the times meaningless."
    end

    private

    def report_start
      yjit = defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled? ? "on" : "off"
      @out.puts format("Benchmark: %s (%.1f MB, sha256 %s), ruby %s, YJIT %s", @capture, File.size(@capture) / 1e6,
                       Digest::SHA256.file(@capture).hexdigest[0, 12], RUBY_VERSION, yjit)
    end

    def report_run(number, result)
      @out.puts format("run %d: %7.2f s  %7.1f chunks/s   database %7.2f s, %d writes", number, result["seconds"],
                       result["chunks"] / result["seconds"], result["db_seconds"], result["writes"])
      @out.flush
    end

    def load_average
      File.read("/proc/loadavg").split.first
    rescue SystemCallError
      "unknown"
    end

    def report_summary(runs)
      sum = self.class.summarise(runs)
      @out.puts format("Average of %d runs, without the fastest and the slowest: %.2f s total, %.1f chunks/s",
                       sum[:runs], sum[:seconds], sum[:chunks_per_second])
      @out.puts format("Database: %.2f s (%.0f %%), %.1f writes/s", sum[:db_seconds],
                       100 * sum[:db_seconds] / sum[:seconds], sum[:writes_per_second])
      @out.puts format("%d chunks, %d writes, %d devices", *runs.first.values_at("chunks", "writes", "devices"))
    end

    def check_same_work(runs)
      counts = runs.map { |run| run.slice("chunks", "writes", "devices") }.uniq
      raise Error, "the runs did different work, so their times cannot be compared: #{counts.inspect}" if counts.size > 1
      raise Error, "no chunks in #{@capture}: is it btmon output?" if counts.first["chunks"].zero?
    end

    # What the block returns in a child process, given a directory of its own.
    def run_in_child(&work)
      work ||= method(:replay)
      dir = Dir.mktmpdir("blue_hydra-benchmark-")
      pid = nil
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        child(dir, writer, work)
      end
      writer.close
      output = reader.read
      Process.wait(pid)
      pid = nil
      result = output.empty? ? { "error" => "the run ended without a result (#{$?})" } : JSON.parse(output)
      raise Error, result["error"] if result["error"]
      result
    ensure
      reader&.close
      if pid
        Process.kill("KILL", pid) rescue nil
        Process.wait(pid) rescue nil
      end
      FileUtils.remove_entry(dir) if dir
    end

    # exit! keeps the at_exit handlers inherited from the parent from running.
    def child(dir, writer, work)
      result = begin
        work.call(dir)
      rescue Error => e
        { "error" => e.message }
      rescue Exception => e
        { "error" => "#{e.class}: #{e.message}" }
      end
      writer.write(JSON.generate(result))
      writer.close
    ensure
      exit!(0)
    end

    def load_library(dir)
      # Runner puts the path in a shell command unquoted.
      link = File.join(dir, "capture#{File.extname(@capture)}")
      File.symlink(@capture, link)
      File.write(File.join(dir, "blue_hydra.yml"), "file: #{link}\n")
      BlueHydra.class_variable_set(:@@state_dir, dir)
      require 'blue_hydra'
      BlueHydra.daemon_mode = true
    end

    def replay(dir)
      load_library(dir)
      database = time_database_writes
      runner   = BlueHydra::Runner.new
      started  = now
      runner.start
      runner.btmon_thread.join # the whole capture has been read
      runner.stop              # returns once the last result is written
      seconds = now - started

      check_log(BlueHydra::LOGFILE)
      { "seconds" => seconds, "chunks" => runner.chunks_parsed, "db_seconds" => database[:seconds],
        "writes" => database[:writes], "devices" => BlueHydra::Device.count }
    end

    # Only the result thread writes, so the totals need no lock.
    def time_database_writes
      totals = { seconds: 0.0, writes: 0 }
      clock  = method(:now)
      BlueHydra::Device.singleton_class.prepend(Module.new do
        define_method(:update_or_create_from_result) do |*args|
          started = clock.call
          begin
            super(*args)
          ensure
            totals[:seconds] += clock.call - started
            totals[:writes]  += 1
          end
        end
      end)
      totals
    end

    # A pipeline thread that fails logs it and ends, which would otherwise look
    # like a fast run. The btmon thread reports the end of the capture as an
    # error.
    def check_log(path)
      error = File.foreach(path).find { |line| line =~ /(ERROR|FATAL) -- : (?!Btmon thread exiting)/ }
      raise Error, "blue_hydra logged an error, is this btmon output? #{error.strip}" if error
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
