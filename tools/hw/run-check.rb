# Compare commits on a real controller: one blue_hydra run of a given tree
# (BH_HW_SRC). Run through tools/hw-docker (README, "Testing on hardware"),
# which alternates the commits, each run in its own container:
#
#   run-check.rb OUT LABEL SECONDS        a plain run
#   run-check.rb OUT LABEL SECONDS drop   the controller is dropped for 3 s
#                                         halfway through
#
# bluetoothd may be running, as it is for most users; it has to be the same
# for every run being compared.
require_relative "lib"

out, label, seconds, drop = ARGV
seconds = Integer(seconds)
Hw.setup(out, tag: label)
abort "no #{Hw.hci} (BH_HW_HCI)" unless Hw.adapter_address

begin
  run = Hw::BlueHydraRun.new(label, { "gatt_scan" => true }).start
  if drop
    sleep [seconds / 2.0 - run.elapsed, 0].max
    Hw.controller_drop(3)
    dropped = Time.now.to_i
  end
  Hw.wait_until([seconds - run.elapsed, 0].max, step: 1) { run.exited? }
  stopping = Hw.mono
  run.stop
  Hw.log(format("%s: exit %p, shutdown took %.1fs", label, run.status&.exitstatus, Hw.mono - stopping))
  rows = run.devices
  Hw.log("#{label}: devices: #{rows.size}, with a version: #{rows.count { |r| r['lmp_version'].to_s != '' }}")
  Hw.log("#{label}: devices seen more than 5 s after the return: " \
         "#{rows.count { |r| r['last_seen'].to_i > dropped + 5 }}") if drop
  Hw.log("#{label}: #{run.frame[/Scanning uptime: \d+%/]}")
  ["Auto-connect", "Discovery re-arm", "Controller", "Direct LE", "GATT"].each do |section|
    Hw.log("#{label}: #{run.counter_line(section)}")
  end
  Hw.log("#{label}: power off/on failures in log: #{run.log_count(/power (off|on) .*failed/)}, " \
         "FATAL: #{run.log_count(/FATAL/)}, ERROR: #{run.log_count(/ERROR/)}")
  run.log_text.lines.grep(/ERROR|FATAL|came back/).first(6).each { |l| Hw.log("#{label}:   #{l.strip[0, 220]}") }
  raw = File.join(Hw.out, "#{label}_btmon_raw.log.gz")
  text, = Open3.capture2e(File.join(__dir__, "../discovery-windows"), raw)
  text.lines.drop(1).each { |l| Hw.log("#{label}: #{l.strip}") }
  Hw.log("#{label}: #{text.lines.first.to_s.strip.delete_prefix("#{raw}: ")}")
  run.cleanup
  Hw.follow_adapter(90)
rescue Interrupt
  run&.stop
  Hw.log("interrupted")
ensure
  Hw.finish
end
