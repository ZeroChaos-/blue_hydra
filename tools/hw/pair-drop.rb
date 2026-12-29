# blue_hydra with two real adapters, one of which is taken off USB as if it
# were unplugged. Run through tools/hw-docker with bluetoothd stopped:
#
#   pair-drop.rb OUT LISTENER CONNECTOR [SCENARIO...]    (default: all)
#
# missing-connector   not there at the start: the listener does both jobs
# missing-listener    the other way round
# short-connector     away for 5 s while running: blue_hydra carries on
# short-listener
# gone-connector      away for 75 s: blue_hydra stops and names it
# gone-listener
#
# An adapter comes back under any free index, so each is found by its USB port.
require_relative "lib"

out, listener, connector, *names = ARGV
abort "pair-drop: name two adapters" unless connector
names = %w[missing-connector missing-listener short-connector short-listener gone-connector gone-listener] if names.empty?
Hw.setup(out, tag: "drop")

PATHS = { "listener" => Hw.device_path(listener), "connector" => Hw.device_path(connector) }.freeze
SECONDS = { "missing" => 45, "short" => 5, "gone" => 75 }.freeze

def adapters
  PATHS.transform_values do |path|
    found = Hw.wait_until(30, step: 0.5) { Hw.indexes_at(path).first } or raise "no adapter at #{File.dirname(path)}"
    "hci#{found}"
  end
end

def finish_run(run, name, seconds)
  Hw.wait_until(seconds, step: 0.5) { run.exited? }
  early = run.exited?
  run.stop
  Hw.log("#{name}: #{early ? 'stopped by itself' : 'ran until told to stop'}, exit #{run.status&.exitstatus.inspect}, " \
         "#{run.devices.size} devices, #{run.frame[/Scanning uptime: \d+%/]}")
  Hw.log("#{name}: #{run.counter_line('Controller')}")
  run.log_text.lines.grep(/ONLY ONE|absent|came back|FATAL|ERROR/).uniq { |l| l.sub(/\A\S+ \S+/, "") }.first(8)
     .each { |line| Hw.log("#{name}:   #{line.strip[0, 300]}") }
  run.cleanup
end

begin
  names.each do |name|
    kind, role = name.split("-")
    seconds = SECONDS.fetch(kind) { abort "pair-drop: unknown scenario #{name}" }
    now = adapters
    now.each_value { |hci| Hw.power(false, on: hci) }
    Hw.use(now["listener"])
    run = Hw::BlueHydraRun.new(name, { "gatt_scan" => true, "btmon_rawlog" => false,
                                       "bt_device" => now["listener"], "bt_connect_device" => now["connector"] })
    if kind == "missing"
      dropper = Thread.new { Hw.controller_drop(seconds, on: now[role]) }
      sleep 3
      run.start
      dropper.join
      finish_run(run, name, 5)
    else
      run.start
      sleep 40
      started = Hw.mono
      Hw.controller_drop(seconds, on: now[role])
      Hw.log(format("%s: exited %s", name, run.exited? ? "while it was away" : "not yet after #{(Hw.mono - started).round} s"))
      finish_run(run, name, 40)
    end
  end
rescue Interrupt
  run&.stop
  Hw.log("interrupted")
ensure
  adapters.each_value { |hci| Hw.power(false, on: hci) }
  Hw.finish
end
