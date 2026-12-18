# Ruby half of ci/vhci/smoke.sh; see there.
ENV["BLUE_HYDRA"] = "test"
$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
require 'blue_hydra'

le, cl, ours = ENV.fetch("LE"), ENV.fetch("CL"), ENV.fetch("OURS")
failures = 0
check = lambda do |name, ok, detail|
  puts "#{ok ? 'PASS' : 'FAIL'} #{name}: #{detail}"
  failures += 1 unless ok
end

check.call("local adapter is hci0", BlueHydra::LOCAL_ADAPTER_ADDRESS == ours,
           "#{BlueHydra::LOCAL_ADAPTER_ADDRESS} vs #{ours}")

mgmt = BlueHydra::Mgmt.new(0)
mgmt.set_powered(true)
mgmt.ensure_transports_enabled

outcome = BlueHydra::LeConnect.new(0, connect_timeout: 5, link_hold: 0.5)
                              .connect_batch({ le => BlueHydra::Mgmt::LE_PUBLIC }, Time.now + 7)[le]
check.call("LeConnect to the LE peer", outcome == :connected, outcome.inspect)

# Another controller's discovery must not move ours: without the index filter
# hci1's Discovering=0 re-arms hci0's discovery. hci0's own discovery also
# ends by itself (the kernel's discovery timeout) and is re-armed for that, so
# re-arms may not outnumber hci0's own Discovering=0 events, counted per index
# as they reach dispatch_event. hci1 is LE-only, so its discovery has to ask
# for LE only (-l) or the kernel rejects it.
offs = Hash.new(0)
counter = Module.new do
  define_method(:dispatch_event) do |event, params, index = nil|
    offs[index] += 1 if event == BlueHydra::Mgmt::EV_DISCOVERING && params.getbyte(1) == 0
    super(event, params, index)
  end
  private :dispatch_event
end
BlueHydra::Mgmt.prepend(counter)
mgmt.start_discovery
find = `/opt/bluez/tools/btmgmt --index 1 find -l 2>&1`
sleep 3
rearms = mgmt.rearm_count + mgmt.rearm_watchdog_count
check.call("hci0's Mgmt ignores hci1's Discovering events",
           offs[1].positive? && rearms <= offs[0],
           "Discovering=0 seen for hci0 #{offs[0]}, hci1 #{offs[1]}; re-arms #{rearms} " \
           "(issued #{mgmt.rearm_count}, watchdog #{mgmt.rearm_watchdog_count}); " \
           "hci1 find: #{find.lines.first.to_s.strip}")
mgmt.stop_discovery

reach = BlueHydra::L2Ping.new(0, connect_timeout: 6).reach?(cl)
check.call("L2Ping to the classic peer", reach == :reachable, reach.inspect)

absent = BlueHydra::L2Ping.new(0, connect_timeout: 8).reach?("00:AA:01:09:09:09")
check.call("L2Ping to an absent address", absent == :unreachable, absent.inspect)

mgmt.close
puts(failures.zero? ? "SMOKE PASS" : "SMOKE FAIL (#{failures})")
exit(failures.zero? ? 0 : 1)
