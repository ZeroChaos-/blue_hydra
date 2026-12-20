# TODO item 26: do LeConnect and the GATT bearer still connect when the
# adapter's identity address is a static random one? Run through
# tools/hw-docker (README, "Hardware tests"); usage there.
#
# 1. Probe: one LE connect each unbound, bound to the public address (what
#    LeConnect does) and bound to the debugfs identity, to an address nobody
#    has; prints whether hci_get_route routed it.
# 2. blue_hydra with gatt_scan for SECONDS near a phone with privacy on.
# 3. Power off, set a static address and debugfs force_static_address, power
#    on, and repeat 1 and 2.
# 4. Always (Ctrl-C included): power off, clear both, power back on, probe.
require_relative "lib"

out = ARGV.fetch(0)
seconds = Integer(ARGV.fetch(1, "150"))
PROBE_TARGET = "C0:DE:00:00:00:01".freeze

Hw.setup(out)

def identity_text
  id = Hw.identity
  id[:type].zero? ? "public" : "static random"
rescue StandardError => e
  "unreadable (#{e.message})"
end

def probe(label)
  pub = Hw.public_address
  id = Hw.identity
  Hw.log("#{label}: identity #{identity_text}, settings: #{Hw.settings.join(' ')}")
  Hw.log("#{label}: probe unbound:              #{Hw.connect_probe(PROBE_TARGET)}")
  Hw.log("#{label}: probe bound to public:      " \
         "#{Hw.connect_probe(PROBE_TARGET, bind: [pub, Hw::BDADDR_LE_PUBLIC])}")
  type = id[:type].zero? ? Hw::BDADDR_LE_PUBLIC : Hw::BDADDR_LE_RANDOM
  Hw.log("#{label}: probe bound to identity:    #{Hw.connect_probe(PROBE_TARGET, bind: [id[:address], type])}")
end

def run_blue_hydra(label, seconds)
  Hw.follow_adapter
  run = Hw::BlueHydraRun.new(label, { "gatt_scan" => true }).start
  sleep [seconds - run.elapsed, 0].max
  run.stop
  rows = run.devices
  le = rows.select { |r| r["le_address_type"] }
  walked = rows.count { |r| r.any? { |k, v| k.start_with?("gatt_") && !["", "[]"].include?(v.to_s) } }
  creates = run.btmon_text.lines.count { |l| l.match?(/< HCI Command: LE (Extended )?Create Connection \(/) }
  Hw.log("#{label}: exit #{run.status&.exitstatus.inspect}, devices: #{rows.size} (LE #{le.size}, " \
         "random #{le.count { |r| r['le_address_type'] == 'Random' }}), with GATT data: #{walked}")
  Hw.log("#{label}: #{run.counter_line('Direct LE')}")
  Hw.log("#{label}: #{run.counter_line('Auto-connect')}")
  Hw.log("#{label}: #{run.counter_line('GATT')}")
  Hw.log("#{label}: LE create-connection commands in btmon: #{creates}, " \
         "EHOSTUNREACH in log: #{run.log_count(/EHOSTUNREACH|No route to host/)}")
  run.cleanup
  Hw.follow_adapter
end

# A dual-mode controller comes up with LE disabled; bluetoothd, stopped for
# these tests, is what normally enables it. Set LE works while powered.
def power(on)
  Hw.btmgmt("power", on ? "on" : "off")
  Hw.follow_adapter
  Hw.btmgmt("le", "on") if on
  Hw.wait_until(15) { Hw.settings.include?("powered") == on } or Hw.log("power #{on ? 'on' : 'off'} did not take")
end

abort "no #{Hw.hci} (BH_HW_HCI)" unless Hw.adapter_address
was_powered = Hw.settings.include?("powered")
static_set = false
begin
  power(true)
  probe("public")
  Hw.log("PHONE: screen on from now")
  run_blue_hydra("public", seconds)

  power(false)
  static = format("%02X:%02X:%02X:%02X:%02X:%02X", 0xC0 | rand(0x40), *Array.new(5) { rand(256) })
  static_set = true
  Hw.log("static: #{Hw.btmgmt('static-addr', static).lines.last.to_s.strip}")
  File.write(Hw.debugfs("force_static_address"), "Y")
  power(true)
  probe("static")
  run_blue_hydra("static", seconds)
  Hw.log("PHONE: screen may turn off")
rescue Interrupt
  Hw.log("interrupted")
ensure
  if static_set
    power(false)
    File.write(Hw.debugfs("force_static_address"), "N")
    Hw.btmgmt("static-addr", "00:00:00:00:00:00")
    power(true)
    probe("restored")
  end
  power(was_powered)
  Hw.finish
end
