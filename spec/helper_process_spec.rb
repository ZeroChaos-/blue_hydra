require 'spec_helper'
require 'fileutils'
require 'json'
require 'rbconfig'
require 'sqlite3'
require 'tmpdir'
require 'yaml'

# blue_hydra's own processes, for real: bin/blue_hydra run from a copy, reading
# btmon output from a pipe the example writes to.
describe "blue_hydra's processes" do
  root = File.expand_path("..", __dir__)

  around do |example|
    Dir.mktmpdir("bh-processes") do |dir|
      @dir = dir
      %w[bin lib].each { |name| FileUtils.cp_r(File.join(root, name), dir) }
      File.mkfifo(File.join(dir, "capture"))
      begin
        example.run
      ensure
        @feed&.close
        (family.keys + [@pid]).compact.each { |pid| Process.kill("KILL", pid) rescue nil }
        Process.wait(@pid) rescue nil
      end
    end
  end

  # Processes started from the copy, whoever their parent is by now: pid => title.
  def family
    Dir.glob("/proc/[0-9]*").each_with_object({}) do |path, found|
      next unless File.readlink("#{path}/cwd") == @dir && File.read("#{path}/stat")[/.*\) (\S)/, 1] != "Z"
      found[File.basename(path).to_i] = File.read("#{path}/cmdline").delete("\0").strip
    rescue SystemCallError
      next
    end
  end

  def pid_of(title)
    family.key(title)
  end

  def within(seconds, what)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until (result = yield)
      raise "not within #{seconds} s: #{what}\n#{log}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
    result
  end

  def start(*flags, config: {}, env: {}, **options)
    File.write(File.join(@dir, "blue_hydra.yml"), { "file" => File.join(@dir, "capture"), "log_level" => "debug" }.merge(config).to_yaml)
    env = { "BLUE_HYDRA" => nil, "BH_HARNESS_REPORT" => File.join(@dir, "report"), "BH_HARNESS_RUN" => "1" }.merge(env)
    @pid = spawn(env, RbConfig.ruby, "-r", File.expand_path("support/bin_blue_hydra_harness.rb", __dir__),
                 File.join(@dir, "bin/blue_hydra"), "--daemonize", *flags,
                 chdir: @dir, in: File::NULL, %i[out err] => File.join(@dir, "output"), **options)
    @feed = File.open(File.join(@dir, "capture"), "r+") # does not wait for a reader
    @feed.sync = true
  end

  # Advertisements of +numbers+' devices, and one more message, which completes the last.
  def feed(numbers)
    numbers.each do |n|
      @feed.write("> HCI Event: LE Meta Event (0x3e) plen 12          #{Time.now.strftime('%F %T.%6N')}\n" \
                  "      LE Advertising Report (0x02)\n        Num reports: 1\n" \
                  "        Event type: Connectable undirected - ADV_IND (0x00)\n        Address type: Public (0x00)\n" \
                  "        Address: 02:00:00:00:%02X:%02X (OUI 02-00-00)\n        RSSI: -60 dBm (0xc4)\n" % [n >> 8, n & 255])
    end
  end

  def ended(seconds = 20)
    status = within(seconds, "blue_hydra to end") { Process.wait2(@pid, Process::WNOHANG)&.last }
    @pid = nil
    status
  end

  def log
    File.exist?(File.join(@dir, "blue_hydra.log")) ? File.read(File.join(@dir, "blue_hydra.log")).scrub : ""
  end

  def stored
    db = SQLite3::Database.new(File.join(@dir, "blue_hydra.db"), readonly: true)
    db.busy_timeout = 2000
    db.get_first_value("SELECT count(*) FROM blue_hydra_devices")
  rescue SQLite3::CantOpenException, SQLite3::SQLException
    0 # not there yet
  ensure
    db&.close
  end

  def open_files(pid)
    Dir.glob("/proc/#{pid}/fd/*").filter_map { |fd| File.readlink(fd) rescue nil }
  end

  it "keep the database out of the main process, store everything and are gone after a stop" do
    start
    feed(0..20)
    database = within(60, "the database process") { pid_of("BlueHydra database") }
    within(60, "devices to be stored") { stored >= 20 }
    expect(open_files(database).grep(/blue_hydra\.db/)).not_to be_empty
    expect(open_files(@pid).grep(/blue_hydra\.db/)).to be_empty
    expect(open_files(pid_of("BlueHydra btmon")).grep(/blue_hydra\.db/)).to be_empty

    Process.kill("INT", @pid)
    expect(ended.exitstatus).to eq(0)
    expect(family).to be_empty
    expect(log).not_to match(/ERROR|FATAL/)
  end

  it "ignore a signal sent to all of them at once, and store what was still waiting" do
    %w[INT TERM].each do |signal|
      start(env: { "BH_HARNESS_SLOW_STORE" => "0.01" }, pgroup: true)
      feed(0..150)
      within(60, "the first to be stored") { stored > 5 }
      expect(stored).to be < 100
      Process.kill(signal, -@pid)
      expect(ended.exitstatus).to eq(0)
      expect(stored).to be >= 149 # btmon and the chunker may each hold a message that has no end yet
      expect(family).to be_empty
      @feed.close
      FileUtils.rm(File.join(@dir, "blue_hydra.db"))
    end
  end

  it "end with an error when the database process is killed" do
    start
    feed(0..5)
    within(60, "devices to be stored") { stored >= 5 }
    Process.kill("KILL", pid_of("BlueHydra database"))
    expect(ended.exitstatus).to eq(1)
    expect(log).to match(/ERROR -- : BlueHydra database ended unexpectedly \(.*SIGKILL/)
    expect(log).to include("Thread failure: database_thread")
    expect(family).to be_empty
  end

  it "end with an error when the btmon process is killed, after storing what it had sent" do
    start(env: { "BH_HARNESS_SLOW_STORE" => "0.01" })
    feed(0..100)
    within(60, "the first to be stored") { stored > 5 }
    btmon = pid_of("BlueHydra btmon")
    within(5, "all to be sent") { File.read("/proc/#{btmon}/stat")[/.*\) (\S)/, 1] == "S" }
    Process.kill("KILL", btmon)
    expect(ended.exitstatus).to eq(1)
    expect(log).to match(/ERROR -- : BlueHydra btmon ended unexpectedly \(.*SIGKILL/)
    expect(log).to include("Thread failure: btmon_thread")
    expect(stored).to be >= 99
    expect(family).to be_empty
  end

  it "end with an error at the end of a capture, once all of it is stored" do
    start
    feed(0..400)
    @feed.close
    expect(ended.exitstatus).to eq(1)
    expect(log).to include("Thread failure: btmon_thread")
    expect(log).not_to include("unexpectedly")
    expect(stored).to be >= 400 # the chunker may hold the last, which has no end
    expect(family).to be_empty
  end

  it "end with an error when the database cannot be cleaned up at the start" do
    start
    feed(0..5)
    within(60, "devices to be stored") { stored >= 5 }
    Process.kill("INT", @pid)
    ended
    File.write(File.join(@dir, "lib/blue_hydra/database_worker.rb"), "BlueHydra::DatabaseWorker.prepend(Module.new { def startup; raise 'no'; end })", mode: "a")
    start
    expect(ended.exitstatus).to eq(1)
    expect(log).to include("BlueHydra database: RuntimeError: no", "Thread failure: database_thread")
    expect(family).to be_empty
  end

  it "end with an error when the database process cannot do its work" do
    start(env: { "BH_HARNESS_SLOW_STORE" => "-1" })
    feed(0..5)
    expect(ended.exitstatus).to eq(1)
    expect(log).to include("BlueHydra database: ArgumentError: time interval must not be negative")
    expect(family).to be_empty
  end

  it "finish and leave when the main one is killed" do
    start(env: { "BH_HARNESS_SLOW_STORE" => "0.01" })
    feed(0..150)
    within(60, "the first to be stored") { stored > 5 }
    Process.kill("KILL", @pid)
    expect(ended.termsig).to eq(9)
    handed_over = stored
    within(60, "the others to end") { family.empty? }
    expect(stored).to be >= handed_over
    integrity = SQLite3::Database.new(File.join(@dir, "blue_hydra.db"), readonly: true) { |db| break db.execute("PRAGMA integrity_check") }
    expect(integrity).to eq([["ok"]])
  end

  it "do not wait for a database that hangs for longer than the limit" do
    FileUtils.cp(File.join(@dir, "lib/blue_hydra/runner.rb"), File.join(@dir, "runner.rb"))
    source = File.read(File.join(@dir, "runner.rb"))
    source = source.sub(/DRAIN_REPORT = \d+/, "DRAIN_REPORT = 0.1").sub(/DRAIN_STALL  = \d+/, "DRAIN_STALL  = 1")
    File.write(File.join(@dir, "lib/blue_hydra/runner.rb"), source)
    start
    feed(0..5)
    within(60, "devices to be stored") { stored >= 5 }
    Process.kill("STOP", pid_of("BlueHydra database"))
    feed(100..400) # more than its pipe holds
    sleep 0.5
    Process.kill("INT", @pid)
    expect(ended.exitstatus).to eq(0)
    expect(log).to match(/Nothing taken off result_queue for .*, exiting with \d{2,} entries left/)
    expect(log).to include("BlueHydra database did not exit, killing it")
    expect(family).to be_empty
  end

  it "open their logs again on SIGHUP" do
    start
    feed(0..5)
    within(60, "devices to be stored") { stored >= 5 }
    FileUtils.mv(File.join(@dir, "blue_hydra.log"), File.join(@dir, "old.log"))
    Process.kill("HUP", @pid)
    pids = family.select { |_, title| title.start_with?("BlueHydra") }.keys
    within(5, "the logs to be opened again") do
      pids.all? { |pid| open_files(pid).any? { |name| name.end_with?("/blue_hydra.log") } }
    end
    Process.kill("INT", @pid)
    expect(ended.exitstatus).to eq(0)
  end

  it "keep a database in memory to themselves, with the same sync version" do
    start("--no-db", "--pulse-debug")
    feed(0..20)
    sent = -> { File.readlines(File.join(@dir, "pulse_debug.log")).map { |line| JSON.parse(line) } rescue [] }
    within(60, "devices to be sent") { sent.call.count { |message| message["type"] == "bluetooth" } >= 20 }
    Process.kill("INT", @pid)
    expect(ended.exitstatus).to eq(0)
    expect(sent.call.first["type"]).to eq("reset")
    expect(sent.call.last["type"]).to eq("reset")
    versions = sent.call.map { |message| message["sync_version"] || message.dig("data", "sync_version") }.uniq
    expect(versions.size).to eq(1)
    expect(versions.first).not_to be_nil
    expect(Dir.children(@dir).grep(/\.db/)).to be_empty
  end

  describe BlueHydra::HelperProcess do
    it "runs in the parent what the database process does to things only the parent has" do
      address = "02:00:00:00:00:77"
      allow(BlueHydra).to receive(:no_db).and_return(true)
      allow(BlueHydra).to receive(:stream_builder_debug).and_return(true)
      synced = Queue.new
      allow(BlueHydra::StreamBuilder).to receive(:sync_device) { |data| synced << data }
      helper  = described_class.start("BlueHydra database") do |parent|
        BlueHydra::DB.disconnect # the suite's, which Runner#start_database does before
        BlueHydra::DatabaseWorker.run(parent)
      end
      answers = Queue.new
      reader  = Thread.new { helper.each_message { |answer| answers << answer } }
      seen    = Time.now.to_i - 3600
      BlueHydra::ConnectTracker.record_connectable(address, true)

      helper.post(:store, { address: [address], le_mode: [true], last_seen: [seen], le_connectable: [true, true] })
      kind, device = answers.pop(timeout: 10)
      expect([kind, device.address, device.le_mode, device.connectable]).to eq([:stored, address, true, [true]])
      expect(synced.pop(timeout: 5)).to include(address: address, sync_version: BlueHydra::SYNC_VERSION, status: "online")

      helper.post(:sweep)
      expect(answers.pop(timeout: 10)).to eq([:swept, []])
      expect(synced.pop(timeout: 5)).to include(address: address, status: "offline")
      expect(BlueHydra::ConnectTracker.instance_variable_get(:@devices)).not_to have_key(address)

      helper.finish
      expect(reader.value).to include(writes: 1)
      helper.reap
      expect { Process.kill(0, helper.pid) }.to raise_error(Errno::ESRCH)
    end

    it "takes messages of any size, in both directions at once" do
      helper = described_class.start("BlueHydra echo") { |parent| parent.each_request { |request| parent.post(request) }; :done }
      sizes  = [0, 1, 65_535, 65_536, 3_000_000] * 5
      got    = []
      reader = Thread.new { helper.each_message { |message| got << message.last.bytesize } }
      sizes.each { |size| helper.post(:echo, "x" * size) }
      helper.finish
      expect(reader.value).to eq(:done)
      expect(got).to eq(sizes)
      helper.reap
    end

    it "does not take the half of a message left by a crash for one" do
      helper = described_class.start("BlueHydra crash") do |parent|
        parent.instance_variable_get(:@writer).write([100].pack("L"), "half")
        exit!(3)
      end
      expect { helper.each_message { raise "no" } }.to raise_error(described_class::Crashed, /ended unexpectedly \(.*exit 3\)/)
      helper.reap
    end
  end
end
