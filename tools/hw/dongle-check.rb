# TODO items 20, 25 and 26 on an LE-only controller with no public address
# (an nRF52840 dongle running Zephyr's hci_usb; README, "Hardware tests"),
# its identical twin and another adapter. Run through tools/hw-docker, which
# runs each mode in its own container:
#
#   dongle-check.rb OUT setup             list the controllers; clear any static
#                                         address the dongles have
#   dongle-check.rb OUT assigned          (no debugfs) blue_hydra sets a static
#                                         address itself and binds to it; a drop
#                                         at 60 s must get the same one back
#   dongle-check.rb OUT static-nodebugfs  (no debugfs) a static address set as
#                                         bluetoothd would, another adapter up:
#                                         the identity FATAL
#   dongle-check.rb OUT static-debugfs    (debugfs) the same, found in debugfs
#   dongle-check.rb OUT twin-follow       (no debugfs) the dongle comes back
#                                         under a new index with its zero-address
#                                         twin present: followed by USB port
#   dongle-check.rb OUT routing           blue_hydra on the other adapter with
#                                         the dongle up and first in
#                                         hci_get_route's list
#   dongle-check.rb OUT twin-moved        (manual) the dongle moved to another
#                                         port: not followed, the FATAL
#   dongle-check.rb OUT cleanup           drop the static addresses, put the
#                                         other adapter's power back
#
# BH_HW_HCI is the dongle, BH_HW_TWIN its twin (may be empty), BH_HW_OTHER
# the other adapter. A step that cannot run says so; it never passes.
require_relative "lib"

out = ARGV.fetch(0)
MODE = ARGV.fetch(1)
RUN_SECONDS = Integer(ENV.fetch("BH_HW_SECONDS", "150"))
RETURN_TIMEOUT = 60 # BlueHydra::Mgmt::CONTROLLER_RETURN_TIMEOUT
STATE = File.join(out, "state.json")

Hw.setup(out, tag: MODE)
TWIN = ENV["BH_HW_TWIN"].to_s.then { |t| t.empty? ? nil : t }
OTHER = ENV.fetch("BH_HW_OTHER")

def state
  File.exist?(STATE) ? JSON.parse(File.read(STATE)) : {}
end

def save_state(**values)
  File.write(STATE, JSON.generate(state.merge(values.transform_keys(&:to_s))))
end

def debugfs?
  File.directory?("/sys/kernel/debug/bluetooth")
end

# The dongle's indexes this step: a create on an index it has since left
# was still the dongle's.
DONGLE_INDEXES = []

def note_dongle_index
  DONGLE_INDEXES << Hw.index.to_s unless DONGLE_INDEXES.include?(Hw.index.to_s)
end

def role(index)
  name = "hci#{index}"
  return "dongle" if DONGLE_INDEXES.include?(index.to_s) || Hw.device_path(name) == DONGLE_PATH
  return "twin" if TWIN && Hw.device_path(name) == Hw.device_path(TWIN)
  return "other" if name == OTHER
  "hci#{index}"
end

def inventory(label)
  Dir["/sys/class/bluetooth/hci*"].sort_by { |p| p[/\d+\z/].to_i }.each do |path|
    name = File.basename(path)
    usb = File.dirname(Hw.device_path(name).to_s)
    ids = %w[idVendor idProduct].map { |f| File.read(File.join(usb, f)).strip rescue "?" }.join(":")
    block = Hw.mgmt_info.find { |b| b.start_with?("#{name}:") }
    address = block&.[](/addr (#{Hw::ADDR_RE})/o, 1)
    kind = if block.nil? then "not set up"
           elsif address == Hw::NO_ADDRESS then "zero address"
           elsif Hw.indexes_with(address).size > 1 then "shared address"
           else "own address"
           end
    current = block&.[](/current settings: (.*)/, 1).to_s.strip
    Hw.log("#{label}: #{name} usb #{ids} port #{Hw.usb_port(name)} #{kind}; #{role(name[/\d+/])}; settings: #{current}")
  end
end

def static_set?(on)
  Hw.settings(on: on).include?("static-addr")
end

# A controller that re-registers is a new kernel device with no static
# address: the state at boot without bluetoothd.
def clear_static(on)
  return on unless static_set?(on) || Hw.settings(on: on).include?("powered")
  if on == Hw.hci
    Hw.controller_drop(3)
    Hw.follow_adapter(60)
    Hw.hci
  else
    path = Hw.device_path(on)
    Hw.controller_drop(3, on: on)
    found = Hw.wait_until(60, step: 0.5) { Hw.indexes_at(path).first }
    found ? "hci#{found}" : on
  end
end

def set_static(on)
  Hw.power(false, on: on)
  Hw.btmgmt("static-addr", Hw.random_static_address, on: on)
  Hw.power(true, on: on)
  Hw.log("#{on}: static address set, settings: #{Hw.settings(on: on).join(' ')}")
end

def with_other_up
  was = Hw.settings(on: OTHER).include?("powered")
  Hw.power(true, on: OTHER) unless was
  yield
ensure
  Hw.power(false, on: OTHER) unless was
end

def report_run(label, run)
  log = run.log_text.lines
  Hw.log("#{label}: exit #{run.status&.exitstatus.inspect}")
  statics = log.grep(/set static random address/).map { |l| l[/address (#{Hw::ADDR_RE})/o, 1] }
  Hw.log("#{label}: static address set x#{statics.size}, distinct: #{statics.uniq.size}")
  log.grep(/LE connects bind|came back|following it|did not come back|FATAL/).first(12)
     .each { |l| Hw.log("#{label}:   #{l.strip[0, 240]}") }
  %w[Controller Direct\ LE Auto-connect GATT].each { |s| Hw.log("#{label}: #{run.counter_line(s)}") }
  rows = run.devices
  Hw.log("#{label}: devices: #{rows.size}, EHOSTUNREACH in log: #{run.log_count(/EHOSTUNREACH|No route to host/)}")
  creates = Hw.creates_by_index(Hw.snoop)
  Hw.log("#{label}: LE create-connection commands by controller: " +
         (creates.empty? ? "none" : creates.map { |i, n| "#{i == '?' ? '?' : role(i)} #{n}" }.join(", ")))
  [log, statics, creates]
end

def wait_for_scan_phase(watch, started)
  Hw.wait_until(120) { watch.since(started, :start).first }
end

abort "no #{Hw.hci} (BH_HW_HCI)" unless Hw.adapter_address
DONGLE_PATH = Hw.adapter_path or abort "#{Hw.hci} has no USB device"
note_dongle_index
begin
  case MODE
  when "setup"
    inventory("before")
    save_state(other_powered: Hw.settings(on: OTHER).include?("powered"))
    clear_static(Hw.hci)
    clear_static(TWIN) if TWIN
    inventory("ready")
  when "assigned"
    abort "debugfs is mounted; this step must run without it" if debugfs?
    with_other_up do
      Hw.log("PHONE: keep its screen on until this says it may turn off")
      run = Hw::BlueHydraRun.new("assigned", { "gatt_scan" => true }).start
      sleep [60 - run.elapsed, 0].max
      Hw.controller_drop(3)
      Hw.wait_until(90) { run.log_text.include?("came back after") } or Hw.log("assigned: no 'came back after'")
      Hw.follow_adapter(60)
      note_dongle_index
      sleep [RUN_SECONDS - run.elapsed, 45].max
      run.stop
      _log, statics, creates = report_run("assigned", run)
      ok = statics.size >= 2 && statics.uniq.size == 1 &&
           run.log_count(/identity \(from assigned\)/) >= 1 && creates.keys.all? { |i| role(i) == "dongle" }
      Hw.log("assigned: #{ok ? 'PASS' : 'FAIL'} (set at start and after the drop, one address, " \
             "bound from assigned, creates on the dongle only)")
      run.cleanup
    end
  when "static-nodebugfs", "static-debugfs"
    want_debugfs = MODE == "static-debugfs"
    abort "debugfs: expected #{want_debugfs ? 'mounted' : 'absent'}" unless debugfs? == want_debugfs
    with_other_up do
      set_static(Hw.hci) unless static_set?(Hw.hci) && Hw.settings.include?("powered")
      run = Hw::BlueHydraRun.new(MODE, { "gatt_scan" => true }).start
      if want_debugfs
        sleep [60 - run.elapsed, 0].max
      else
        Hw.wait_until(30, step: 0.5) { run.exited? }
      end
      run.stop
      log, = report_run(MODE, run)
      ok = if want_debugfs
             log.grep(/FATAL/).empty? && log.grep(/identity \(from debugfs\)/).any?
           else
             run.status&.exitstatus == 1 && log.grep(/static random identity address that blue_hydra cannot determine/).any?
           end
      Hw.log("#{MODE}: #{ok ? 'PASS' : 'FAIL'} (#{want_debugfs ? 'bound from debugfs, no FATAL' : 'the identity FATAL at startup'})")
      run.cleanup
      clear_static(Hw.hci) if want_debugfs
    end
  when "twin-follow", "twin-moved"
    abort "debugfs is mounted; this step must run without it" if debugfs?
    if TWIN.nil? || !Hw.mgmt_indexes.include?(TWIN.delete_prefix("hci"))
      Hw.log("#{MODE}: NOT RUN, no twin dongle")
      exit 0
    end
    twin_path = Hw.device_path(TWIN)
    twin_before = Hw.settings(on: TWIN)
    watch = Hw::MgmtWatch.new
    begin
      run = Hw::BlueHydraRun.new(MODE, { "gatt_scan" => true }).start
      started = Hw.mono - run.elapsed
      start = wait_for_scan_phase(watch, started)
      unless start
        Hw.log("#{MODE}: NOT RUN, no Start Discovery within 120 s")
        run.stop
        exit 0
      end
      sleep [start.at + 8 - Hw.mono, 0].max
      before = Hw.hci
      dropped_at = Hw.mono
      held = nil
      if MODE == "twin-follow"
        dropper = Thread.new { Hw.controller_drop(6) }
        Hw.wait_until(10) { watch.since(dropped_at, :index_removed).any? } or Hw.log("twin-follow: no Index Removed seen")
        held = Hw.occupy_index_with_vhci(Hw.index, 4)
        dropper.join
        Hw.wait_until(90) { run.log_text.include?("came back after") } or Hw.log("twin-follow: no 'came back after'")
        Hw.follow_adapter(60)
        note_dongle_index
        returned_wall = Time.now.to_i
        sleep 45
      else
        Hw.log("MOVE: unplug the dongle from USB port #{Hw.usb_port(Hw.hci)} now and plug it into another port")
        $stdout.puts("\a")
        unless Hw.wait_until(120, step: 0.2) { watch.since(dropped_at, :index_removed).any? }
          Hw.log("twin-moved: NOT RUN, the dongle was not unplugged within 120 s")
          run.stop
          exit 0
        end
        Hw.wait_until(RETURN_TIMEOUT + 60, step: 0.5) { run.exited? }
      end
      run.stop
      held&.close
      log, statics, = report_run(MODE, run)
      followed = log.grep(/came back as hci(\d+), following it/).map { |l| l[/as hci(\d+),/, 1] }
      twin_index = Hw.indexes_at(twin_path).first
      twin_after = twin_index ? Hw.settings(on: "hci#{twin_index}") : []
      Hw.log("#{MODE}: twin settings before: #{twin_before.join(' ')}; after: #{twin_after.join(' ')}")
      if MODE == "twin-follow"
        gap = Hw.follow_gap(log)
        Hw.log(format("twin-follow: %s -> %s; followed %s; btmon followed %s after Mgmt", before, Hw.hci,
                      followed.map { |i| "hci#{i} (#{role(i)})" }.join(", "), gap ? format("%.1fs", gap) : "never"))
        seen_after = run.devices.count { |r| r["last_seen"].to_i > returned_wall + 5 }
        Hw.log("twin-follow: devices seen more than 5 s after the return: #{seen_after}")
        ok = followed == [Hw.index.to_s] && Hw.hci != before && gap && gap < 2 && seen_after.positive? &&
             statics.uniq.size == 1 && !twin_after.include?("powered")
        Hw.log("twin-follow: #{ok ? 'PASS' : 'FAIL'} (followed the dongle's port to its new index, " \
               "btmon within 2 s, devices after, same static address, twin untouched)")
      else
        ok = followed.empty? && run.status&.exitstatus.to_i != 0 && log.grep(/did not come back/).any? &&
             !twin_after.include?("powered")
        Hw.log("twin-moved: #{ok ? 'PASS' : 'FAIL'} (nothing followed, the FATAL, twin untouched)")
      end
      run.cleanup
    ensure
      watch.stop
    end
  when "routing"
    with_other_up do
      dongle = Hw.hci
      set_static(dongle)
      Hw.log("routing: powered controllers, highest index first: " +
             Hw.mgmt_indexes.map(&:to_i).sort.reverse.select { |i| Hw.settings(on: "hci#{i}").include?("powered") }
               .map { |i| role(i) }.join(", "))
      Hw.use(OTHER)
      run = Hw::BlueHydraRun.new("routing", { "gatt_scan" => true }).start
      sleep [RUN_SECONDS - run.elapsed, 0].max
      run.stop
      _log, _statics, creates = report_run("routing", run)
      ok = creates.any? && creates.keys.all? { |i| "hci#{i}" == OTHER } && run.log_count(/FATAL/).zero?
      Hw.log("routing: #{ok ? 'PASS' : 'FAIL'} (every LE create on the other adapter, none on the dongle)")
      Hw.log("PHONE: its screen may turn off")
      run.cleanup
      Hw.use(dongle)
      Hw.power(false, on: dongle)
      clear_static(dongle)
    end
  when "cleanup"
    clear_static(Hw.hci)
    clear_static(TWIN) if TWIN && Hw.mgmt_indexes.include?(TWIN.delete_prefix("hci"))
    Hw.power(false, on: OTHER) if state["other_powered"] == false
    inventory("after")
  else
    abort "unknown mode #{MODE}"
  end
rescue Interrupt
  Hw.log("interrupted")
ensure
  Hw.finish
end
