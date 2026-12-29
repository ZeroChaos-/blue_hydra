# Start btvirt, configure the peers in ci/vhci/peers.rb and write a JSON map of
# who is where for spec/vhci. The proxy backends (VhciPeers::PROXY_BACKENDS)
# are left as btvirt brought them up.
# Usage: ruby ci/vhci/start.rb <bluez tree> <output json>
#
# Only emulated controllers are configured (VhciPeers.emulated), so on a host
# with a real adapter (the arm64 host-vhci job) the real one is left alone.
# btvirt's controllers are Core 6.2, which need Linux 7.3.8 or later: before
# that, one that knows LE Read Connection Interval refused their reply to it and
# they never finished setup.
require "json"
require_relative "peers"

bluez, out = ARGV
abort "usage: #{$0} <bluez tree> <output json>" unless bluez && out
btmgmt = File.join(bluez, "tools/btmgmt")

before = VhciPeers.emulated(btmgmt)
abort "emulated controllers already present: #{before.inspect}" unless before.empty?

log_dir = File.dirname(out)
btvirt = spawn(File.join(bluez, "emulator/btvirt"), "-l#{VhciPeers.controllers}",
               out: File.join(log_dir, "btvirt.log"), err: [:child, :out], pgroup: true)
Process.detach(btvirt)

controllers = []
100.times do
  controllers = VhciPeers.emulated(btmgmt)
  break if controllers.size == VhciPeers.controllers
  sleep 0.2
end
abort "btvirt brought up #{controllers.size} of #{VhciPeers.controllers} controllers" \
  unless controllers.size == VhciPeers.controllers

scanner, *rest = controllers
peer_controllers = rest.first(VhciPeers::PEERS.size)
proxy_backends = rest.drop(VhciPeers::PEERS.size)
failures = []
gatt_servers = []
peers = VhciPeers::PEERS.zip(peer_controllers).to_h do |peer, ctrl|
  peer[:setup].each do |cmd|
    cmd = cmd.map { |a| a == :static_address ? VhciPeers.static_address(ctrl[:address]) : a }
    output = IO.popen([btmgmt, "--index", ctrl[:index].to_s, *cmd], err: [:child, :out], &:read)
    failures << "#{peer[:role]} (hci#{ctrl[:index]}) #{cmd.join(' ')}: #{output.strip}" \
      unless $?.success? && output !~ /failed|invalid|error/i
  end
  if peer[:gatt_server]
    fifo = File.join(log_dir, "btgatt-server-#{ctrl[:index]}.in")
    File.mkfifo(fifo) unless File.exist?(fifo)
    log = File.join(log_dir, "btgatt-server-#{ctrl[:index]}.log")
    # btgatt-server exits once a client disconnects and needs a pollable stdin;
    # the loop restarts it and the FIFO, held open by the sleep, is that stdin.
    gatt_servers << spawn("sh", "-c",
                          "sleep 100000 > #{fifo} & while :; do " \
                          "#{File.join(bluez, 'tools/btgatt-server')} -i hci#{ctrl[:index]} -t public -r " \
                          "< #{fifo} >> #{log} 2>&1; sleep 0.2; done", pgroup: true)
    Process.detach(gatt_servers.last)
  end
  [peer[:role], ctrl.merge(address_type: peer[:setup].flatten.include?("privacy") ? "rpa" : "public")]
end

map = {
  btvirt_pid: btvirt,
  helper_pids: gatt_servers,
  scanner: scanner.merge(device: "hci#{scanner[:index]}"),
  peers: peers,
  proxy_backends: proxy_backends,
  absent: VhciPeers::ABSENT,
  setup_failures: failures
}
File.write(out, JSON.pretty_generate(map))
puts JSON.pretty_generate(map)
exit(failures.empty? ? 0 : 1)
