# Loaded into bin/blue_hydra (-r) by ci/vhci/landing.rb. Writes a JSON line to
# $LANDING_PROBE twice a second: queue depths, CPU seconds of each thread, and
# results shed because the pipeline was stunned. CPU and memory include the
# processes blue_hydra forks, btmon aside. SIGUSR2 starts stackprof, when
# $LANDING_STACKPROF names its load path, until the process ends.
require "json"
require "etc"

module LandingProbe
  PERIOD  = 0.5
  THREADS = %i[btmon_thread chunker_thread parser_thread result_thread database_thread discovery_thread cui_thread].freeze
  QUEUES  = %i[raw_queue chunk_queue result_queue info_scan_queue le_info_scan_queue].freeze
  COUNTERS = %i[auto_connect_added auto_connect_connected auto_connect_failed auto_connect_timeout le_direct_connected
                le_direct_failed le_direct_abandoned le_direct_error le_direct_conn_limit le_direct_dropped
                le_direct_passed_over].freeze
  PHASES  = %w[scan_phase connect_phase le_direct_connect_phase run_classic_info_scan hci_reset
               resume_discovery_if_over_budget].freeze
  TICKS   = Etc.sysconf(Etc::SC_CLK_TCK).to_f

  # The parser thread asks once per result it would otherwise queue.
  module CountShed
    attr_reader :shed

    def stunned
      super.tap { |stunned| @shed = @shed.to_i + 1 if stunned && Thread.current.equal?(parser_thread) }
    end
  end

  # What was stored about each address for the first time, and when.
  module Milestones
    @seen = {}
    @lock = Mutex.new

    def self.reach(what, address)
      @lock.synchronize do
        next if @seen[[what, address]]
        @seen[[what, address]] = true
        File.write("#{ENV['LANDING_PROBE']}.milestones", JSON.generate([what, address, Time.now.to_f]) + "\n", mode: "a")
      end
    end

    module Stored
      def update_or_create_from_result(result, *)
        super.tap do
          address = Array(result[:address]).first
          LandingProbe::Milestones.reach("found", address)
          LandingProbe::Milestones.reach("version", address) if result[:lmp_version]
        end
      end
    end

    module Walked
      private

      def log_walk_end(walk, outcome, report)
        LandingProbe::Milestones.reach("walk", walk.address) if self.class::FINISHED_OUTCOMES.include?(outcome)
        super
      end
    end
  end

  # Milliseconds from btmon's timestamp on a message until its first line was
  # read => how many, written to $LANDING_PROBE.lag.PID once a second.
  module Lag
    STAMP = /(\d\d):(\d\d):(\d\d\.\d+)\s*\z/

    def each_line(*)
      counts = Hash.new(0)
      saved  = LandingProbe.monotonic
      super do |line|
        if line && !line.start_with?(" ", "\t") && (stamp = STAMP.match(line.b))
          now = Time.now
          ms  = 1000 * (now.hour * 3600 + now.min * 60 + now.sec + now.subsec.to_f -
                        stamp[1].to_i * 3600 - stamp[2].to_i * 60 - stamp[3].to_f)
          counts[ms.round(ms < 10 ? 1 : 0)] += 1
          if LandingProbe.monotonic - saved > 1
            path = "#{ENV['LANDING_PROBE']}.lag.#{Process.pid}"
            File.write("#{path}~", JSON.generate(counts))
            File.rename("#{path}~", path) # a stop may cut the write off
            saved = LandingProbe.monotonic
          end
        end
        yield line
      end
    end
  end

  # Before blue_hydra starts, so that the processes it forks have them too.
  PATCHES = { "BlueHydra::BtmonHandler" => ->(name) { name.prepend(Lag) },
              "BlueHydra::Runner"       => ->(name) { name.prepend(CountShed) },
              "BlueHydra::Device"       => ->(name) { name.singleton_class.prepend(Milestones::Stored) },
              "BlueHydra::GattScanner"  => ->(name) { name.prepend(Milestones::Walked) } }.freeze

  module_function

  def patch
    left = PATCHES.dup
    TracePoint.new(:end) do |point|
      left.delete(point.self.name)&.call(point.self)
      point.disable if left.empty?
    end.enable
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # [CPU seconds, KB of memory] of the processes forked from this one that still
  # run. Shared memory is divided among those that share it.
  def forked
    Dir.glob("/proc/[0-9]*/stat").filter_map do |path|
      fields = File.read(path).rpartition(") ").last.split
      next unless fields[1].to_i == Process.pid && File.readlink("#{File.dirname(path)}/exe") == File.readlink("/proc/self/exe")
      [(fields[11].to_i + fields[12].to_i) / TICKS, memory(File.dirname(path))]
    rescue SystemCallError
      next
    end.transpose.map(&:sum).then { |cpu, kb| [cpu || 0.0, kb || 0] }
  end

  def memory(dir)
    File.read("#{dir}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i
  end

  def cpu(tid)
    fields = File.read("/proc/self/task/#{tid}/stat").rpartition(") ").last.split
    (fields[11].to_i + fields[12].to_i) / TICKS
  rescue SystemCallError
    nil
  end

  # Seconds discovery has been on so far, or nil before Mgmt exists.
  def scanned(mgmt)
    return unless mgmt
    on, off = %i[@scan_on_time @scan_off_time].map { |name| mgmt.instance_variable_get(name) }
    percentage = mgmt.scanning_percentage / 100
    since = Time.now - mgmt.instance_variable_get(:@discovering_since)
    percentage * (on + off + since)
  end

  # What the discovery thread is doing, innermost phase first.
  def phase(runner)
    labels = runner.discovery_thread&.backtrace_locations.to_a.map(&:base_label)
    labels.find { |label| PHASES.include?(label) } || "other"
  end

  def counters
    COUNTERS.select { |name| BlueHydra::CliUserInterfaceTracker.respond_to?("#{name}_count") }
            .to_h { |name| [name, BlueHydra::CliUserInterfaceTracker.public_send("#{name}_count")] }
  end

  # Messages the kernel dropped for want of room in each socket's queue.
  def dropped
    return unless defined?(BlueHydra::SocketQueue)
    %i[btmon mgmt hci btmon_connector].to_h { |name| [name, BlueHydra::SocketQueue.drops(name)] }
  end

  # Addresses no longer tried after failing too often, per request type where
  # the tree keeps them apart.
  def given_up
    tracker = BlueHydra::ConnectTracker
    return tracker.given_up if tracker.respond_to?(:given_up)
    devices = tracker.instance_variable_get(:@devices).dup
    { version: devices.select { |_, entry| entry[:strikes] >= tracker::STRIKE_LIMIT }.keys }
  end

  # Results the database process was given and has not stored count as queued.
  def depth(runner, queue)
    return runner.results_waiting if queue == :result_queue && runner.result_queue && runner.respond_to?(:results_waiting)
    runner.public_send(queue)&.length.to_i
  end

  def sample(runner, known)
    known[Process.pid] ||= "main"
    THREADS.each do |name|
      tid = runner.respond_to?(name) && runner.public_send(name)&.native_thread_id
      known[tid] = name.to_s.delete_suffix("_thread") if tid
    end
    threads = Dir.children("/proc/self/task").each_with_object(Hash.new(0.0)) do |tid, sums|
      sums[known.fetch(tid.to_i, "other")] += cpu(tid) || 0
    end
    times = Process.times
    main  = times.utime + times.stime
    forked_cpu, forked_kb = forked
    { at: Time.now.to_f, queues: QUEUES.to_h { |q| [q, depth(runner, q)] }, threads: threads,
      cpu: main + forked_cpu, main_cpu: main, chunks: runner.chunks_parsed, shed: runner.shed.to_i,
      dropped: dropped, phase: phase(runner), scanned: scanned(runner.respond_to?(:listening_mgmt) ? runner.listening_mgmt : runner.mgmt), counters: counters, given_up: given_up,
      requests: (BlueHydra::ConnectTracker.counters if BlueHydra::ConnectTracker.respond_to?(:counters)), le_direct_pending: runner.le_direct_pending&.size.to_i, gc: GC.stat(:time) / 1000.0,
      memory_kb: memory("/proc/self") + forked_kb }
  end

  def start(path)
    Thread.new do
      runner = nil
      sleep PERIOD until defined?(BlueHydra::Runner) && defined?(BlueHydra::SocketQueue) && defined?(BlueHydra::ConnectTracker)
      sleep PERIOD until (runner = ObjectSpace.each_object(BlueHydra::Runner).first)
      known = {}
      File.open(path, "a") do |out|
        loop do
          out.puts(JSON.generate(sample(runner, known)))
          out.flush
          sleep PERIOD
        end
      end
    end
    profile if ENV["LANDING_STACKPROF"]
  end

  def profile
    $LOAD_PATH.unshift(*ENV["LANDING_STACKPROF"].split(":"))
    require "stackprof"
    trap("USR2") { StackProf.start(mode: :cpu, interval: 1000, out: ENV.fetch("LANDING_PROFILE")) }
    at_exit do
      StackProf.stop
      StackProf.results
    end
  end
end

if ENV["LANDING_PROBE"]
  LandingProbe.patch
  LandingProbe.start(ENV["LANDING_PROBE"])
end
