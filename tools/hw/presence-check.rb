# TODO item 20: the controller presence watcher against a real controller
# drop. Run through tools/hw-docker (README, "Hardware tests"); usage there.
# Scenarios (arguments pick them, default all four), each a fresh blue_hydra
# with log_level debug and tools/controller-drop (BH_HW_DROP_MODE, default
# reenumerate):
#   a  --no-info, dropped for 3 s during the discovery sleep
#   b  dropped for 3 s in a scan phase (8 s after a Start Discovery)
#   c  dropped for 3 s in a connect phase (just after the Stop Discovery that
#      follows an Add Device); skipped if none comes within 5 minutes
#   m  dropped for 6 s while a dummy vhci controller (no emulator behind it)
#      takes its index, so it comes back under another one; needs /dev/vhci
#   d  dropped for 75 s, past CONTROLLER_RETURN_TIMEOUT: expect one FATAL
# Drop times come from a live btmon, so the scenario names are what the
# kernel saw, not a guess from our logs.
require "time"
require_relative "lib"

DROP_MODE = ENV.fetch("BH_HW_DROP_MODE", "reenumerate")
AFTER_RETURN = 45
CONNECT_PHASE_WAIT = 300
RETURN_TIMEOUT = 60 # BlueHydra::Mgmt::CONTROLLER_RETURN_TIMEOUT

# blue_hydra's mgmt traffic from a live text btmon: btmon on a PTY so its
# output is line buffered.
class MgmtWatch
  Entry = Struct.new(:at, :kind)

  def initialize
    @entries = []
    @lock = Mutex.new
    @r, @w, @pid = PTY.spawn({ "PATH" => Hw::PATH }, "btmon")
    @r.winsize = [50, 300]
    @thread = Thread.new { read_loop }
  end

  def read_loop
    pending_discovering = false
    @r.each_line do |raw|
      line = raw.gsub(Hw::ANSI_RE, "")
      kind = if line.include?("ruby[") && line.include?("@ MGMT Command: Start Discovery") then :start
             elsif line.include?("ruby[") && line.include?("@ MGMT Command: Stop Discovery") then :stop
             elsif line.include?("ruby[") && line.include?("@ MGMT Command: Add Device") then :add
             elsif line.include?("@ MGMT Event: Index Removed") then :index_removed
             elsif line.include?("@ MGMT Event: Index Added") then :index_added
             elsif line.include?("@ MGMT Event: Discovering")
               pending_discovering = true
               nil
             elsif pending_discovering && line.include?("Discovery: ")
               pending_discovering = false
               line.include?("Enabled") ? :discovering_on : :discovering_off
             end
      @lock.synchronize { @entries << Entry.new(Hw.mono, kind) } if kind
    end
  rescue Errno::EIO, IOError
    nil
  end

  def since(time, kind = nil)
    @lock.synchronize { @entries.select { |e| e.at >= time && (kind.nil? || e.kind == kind) } }
  end

  def last(kind)
    @lock.synchronize { @entries.reverse.find { |e| e.kind == kind } }
  end

  def stop
    Process.kill("INT", @pid) rescue nil
    Process.wait(@pid) rescue nil
    @thread.join(2)
  end
end

def drop(seconds)
  Hw.log("dropping #{Hw.hci} (#{DROP_MODE}) for #{seconds}s")
  text, status = Open3.capture2e(File.join(Hw::SRC, "tools/controller-drop"), "-d", seconds.to_s, Hw.hci, DROP_MODE)
  Hw.log("controller-drop: exit #{status.exitstatus}: #{text.strip.tr("\n", ' ')}")
end

def wait_for_scan_phase(watch, started)
  watch.since(started, :start).first || Hw.wait_until(120) { watch.since(started, :start).first }
end

# A vhci controller holds the lowest free index for as long as the file is
# open. Nothing answers its HCI commands, so it never finishes setup and mgmt
# answers INVALID_INDEX for it. The old index is freed only when the last
# reference to the removed controller drops, some time after Index Removed,
# so this retries until the dummy gets +wanted+ or +seconds+ run out.
def occupy_index_with_vhci(wanted, seconds)
  deadline = Hw.mono + seconds
  loop do
    vhci = File.open("/dev/vhci", File::RDWR)
    vhci.syswrite([0xff, 0x00].pack("CC"))
    _pkt, _opcode, index = vhci.sysread(4).unpack("CCv")
    if index == wanted || Hw.mono > deadline
      Hw.log("dummy vhci controller registered as hci#{index}")
      return vhci
    end
    vhci.close
    sleep 0.2
  end
end

def scenario(name, watch, args: [], seconds: 3, fatal: false, during_drop: nil)
  Hw.follow_adapter
  before = Hw.hci
  run = Hw::BlueHydraRun.new("scenario_#{name}", { "gatt_scan" => true }, args: args).start
  started = Hw.mono - run.elapsed
  reason = yield(run, started)
  if reason.is_a?(String)
    Hw.log("#{name}: skipped, #{reason}")
    run.stop
    run.cleanup
    return
  end

  dropped_at = Hw.mono
  Hw.log(format("%s: drop at %.0fs into the run", name, dropped_at - started))
  dropper = Thread.new { drop(seconds) }
  held = during_drop&.call(dropped_at)
  dropper.join
  returned_at = Hw.mono
  returned_wall = Time.now.to_i
  if fatal
    Hw.wait_until(RETURN_TIMEOUT + 60, step: 0.5) { run.exited? }
  else
    Hw.wait_until(90) { run.log_text.include?("came back after") }
    sleep AFTER_RETURN
  end
  run.stop
  held&.close
  report(name, run, watch, before, dropped_at, returned_at)
  seen_after = run.devices.count { |r| r["last_seen"].to_i > returned_wall + 5 }
  Hw.log("#{name}: devices seen more than 5 s after the return: #{seen_after}")
  run.cleanup
end

def report(name, run, watch, before, dropped_at, returned_at)
  log = run.log_text.lines
  pick = ->(re) { log.grep(re) }
  absent = pick.(/ is absent/)
  back = pick.(/came back after/)
  fatal = pick.(/FATAL/)
  begin
    Hw.follow_adapter(90)
  rescue RuntimeError => e
    Hw.log("#{name}: #{e.message}")
  end
  Hw.log("#{name}: exit #{run.status&.exitstatus.inspect}; index #{before} -> #{Hw.hci}")
  Hw.log("#{name}: 'is absent' x#{absent.size}, 'came back after' x#{back.size}, FATAL lines x#{fatal.size}")
  moved = pick.(/came back as|following it/)
  (absent + back + moved + fatal).first(10).each { |l| Hw.log("#{name}:   #{l.strip[0, 220]}") }
  stamp = ->(line) { line && line[/\[(\d{4}-\d\d-\d\dT[\d:.]+)/, 1]&.then { |t| Time.strptime(t, "%Y-%m-%dT%H:%M:%S.%N") } }
  mgmt_moved = stamp.(log.grep(/mgmt: hci\d+ came back as/).first)
  runner_moved = stamp.(log.grep(/following it/).first)
  if mgmt_moved && runner_moved
    Hw.log(format("%s: bt_device and btmon followed %.1fs after Mgmt did", name, runner_moved - mgmt_moved))
  end
  Hw.log("#{name}: #{run.counter_line('Controller')}")
  Hw.log("#{name}: #{run.counter_line('Discovery re-arm')}") if run.counters["Discovery re-arm"]
  Hw.log("#{name}: start-discovery failures in log: " \
         "#{pick.(/cannot discover anything|blue_hydra_start_discovery_failed/).size}, " \
         "bluez error lines: #{pick.(/bluez_error|BluezNotReady/i).size}")
  Hw.log("#{name}: mgmt after the drop: Index Removed x#{watch.since(dropped_at, :index_removed).size}, " \
         "Index Added x#{watch.since(dropped_at, :index_added).size}, " \
         "Discovering on x#{watch.since(returned_at, :discovering_on).size} after the return")
  Hw.log("#{name}: settings now: #{Hw.settings.join(' ')}")
end

Hw.setup(ARGV.fetch(0))
abort "no #{Hw.hci} (BH_HW_HCI)" unless Hw.adapter_address
picked = ARGV.drop(1)
picked = (File.exist?("/dev/vhci") ? %w[a b c m d] : %w[a b c d]) if picked.empty?
watch = MgmtWatch.new
begin
  picked.each do |name|
    case name
    when "a"
      scenario("a", watch, args: ["--no-info"]) do |_run, started|
        wait_for_scan_phase(watch, started) or next "no Start Discovery within 120 s"
        sleep 15
      end
    when "b"
      scenario("b", watch) do |_run, started|
        start = wait_for_scan_phase(watch, started) or next "no Start Discovery within 120 s"
        sleep [start.at + 8 - Hw.mono, 0].max
      end
    when "c"
      scenario("c", watch) do |_run, started|
        hit = Hw.wait_until(CONNECT_PHASE_WAIT, step: 0.05) do
          stop = watch.last(:stop)
          next unless stop && stop.at >= started
          start = watch.since(started, :start).reverse.find { |e| e.at <= stop.at }
          start && watch.since(start.at, :add).any? { |e| e.at <= stop.at }
        end
        next "no connect phase within #{CONNECT_PHASE_WAIT} s" unless hit
        sleep 0.3
      end
    when "m"
      occupy = lambda do |dropped_at|
        wanted = Hw.index
        Hw.wait_until(10) { watch.since(dropped_at, :index_removed).any? } or Hw.log("m: no Index Removed seen")
        occupy_index_with_vhci(wanted, 4)
      end
      scenario("m", watch, seconds: 6, during_drop: occupy) do |_run, started|
        start = wait_for_scan_phase(watch, started) or next "no Start Discovery within 120 s"
        sleep [start.at + 8 - Hw.mono, 0].max
      end
    when "d"
      scenario("d", watch, seconds: 75, fatal: true) do |_run, started|
        wait_for_scan_phase(watch, started) or next "no Start Discovery within 120 s"
        sleep 10
      end
    else
      Hw.log("unknown scenario #{name}")
    end
  end
rescue Interrupt
  Hw.log("interrupted")
ensure
  watch.stop
  begin
    Hw.follow_adapter(90)
    Hw.btmgmt("power", "on")
    Hw.btmgmt("le", "on")
    Hw.log("final: #{Hw.hci}, settings: #{Hw.settings.join(' ')}")
  rescue RuntimeError => e
    Hw.log("final: #{e.message}")
  end
  Hw.finish
end
