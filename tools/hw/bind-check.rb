# TODO item 26: do LeConnect and the GATT bearer connect when the adapter's
# identity address is a static random one? Run through tools/hw-docker
# (README, "Hardware tests"), which runs these steps in separate containers:
#
#   bind-check.rb OUT all SECONDS     (debugfs) probes and a blue_hydra run with
#                                     the public identity, then with a static
#                                     one; always puts the public one back
#   bind-check.rb OUT static-on       (debugfs) set a static identity and leave it
#   bind-check.rb OUT run LABEL SECONDS  (no debugfs) a blue_hydra run, which has
#                                     to find the identity without debugfs
#   bind-check.rb OUT static-off      (debugfs) put the public identity back
#
# The probes are one LE connect each unbound, bound to the public address and
# bound to the debugfs identity, to an address nobody has: whether
# hci_get_route routed them. blue_hydra runs with gatt_scan near a phone with
# privacy on.
require_relative "lib"

out = ARGV.fetch(0)
mode = ARGV.fetch(1, "all")
PROBE_TARGET = "C0:DE:00:00:00:01".freeze

Hw.setup(out, tag: [mode, ARGV[2]].compact.join("-").tr("^A-Za-z0-9-", ""))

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
  run.log_text.lines.grep(/LE connects bind|FATAL/).first(3).each { |l| Hw.log("#{label}:   #{l.strip[0, 240]}") }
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

def static_on
  power(false)
  static = format("%02X:%02X:%02X:%02X:%02X:%02X", 0xC0 | rand(0x40), *Array.new(5) { rand(256) })
  Hw.log("static: #{Hw.btmgmt('static-addr', static).lines.last.to_s.strip}")
  File.write(Hw.debugfs("force_static_address"), "Y")
  power(true)
end

# EALREADY: the flag is already off, as on a controller that re-registered
# since (debugfs flags belong to the kernel device).
def static_off
  power(false)
  begin
    File.write(Hw.debugfs("force_static_address"), "N")
  rescue Errno::EALREADY
    nil
  end
  Hw.btmgmt("static-addr", "00:00:00:00:00:00")
  power(true)
  probe("restored")
end

abort "no #{Hw.hci} (BH_HW_HCI)" unless Hw.adapter_address
begin
  case mode
  when "all"
    seconds = Integer(ARGV.fetch(2, "150"))
    was_powered = Hw.settings.include?("powered")
    static_set = false
    begin
      power(true)
      probe("public")
      Hw.log("PHONE: screen on from now")
      run_blue_hydra("public", seconds)
      static_set = true
      static_on
      probe("static")
      run_blue_hydra("static", seconds)
    ensure
      static_off if static_set
      power(was_powered)
    end
  when "static-on"
    static_on
    Hw.log("static-on: identity #{identity_text}")
  when "run"
    label = ARGV.fetch(2)
    run_blue_hydra(label, Integer(ARGV.fetch(3, "150")))
  when "static-off"
    static_off
  else
    abort "unknown mode #{mode}"
  end
rescue Interrupt
  Hw.log("interrupted")
ensure
  Hw.finish
end
