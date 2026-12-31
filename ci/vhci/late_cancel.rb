# Does the kernel end an LE link that comes up just as it cancels the connect?
# VhciProxy#late_connects makes every connect such a one. Run by
# ci/vhci/late-cancel.sh. Exits 1 if a link was left up.
#   close    an L2CAP socket is closed while it connects
#   remove   Remove Device while the kernel connects an Add Device entry
#   timeout  the kernel's own limit for such a connect, 20 s
#   in-time  as close, but the cancel comes in time and nothing may be disconnected
# Usage: ruby ci/vhci/late_cancel.rb PEERS_JSON [ROUNDS [SCENARIO...]]
require "json"
require "tmpdir"
require_relative "../../spec/support/vhci_proxy"
$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)
ENV["BLUE_HYDRA"] = "test"
module BlueHydra; end
BlueHydra.class_variable_set(:@@state_dir, Dir.mktmpdir)
require "blue_hydra"

SCENARIOS  = %w[close remove timeout in-time].freeze
PUBLIC     = BlueHydra::Mgmt::LE_PUBLIC
OWN        = "0E:B4:7C:00:00:05".freeze
AF         = 31

map     = JSON.parse(File.read(ARGV.fetch(0)))
rounds  = Integer(ARGV.fetch(1, 3))
chosen  = ARGV.size > 2 ? ARGV.drop(2) : SCENARIOS
peer    = map["peers"]["le-gatt"]["address"]
backend = map["proxy_backends"].first["index"]

def wait_until(seconds)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  sleep 0.01 until (done = yield) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  done
end

def l2cap_address(address)
  [AF, 0].pack("S<S<") + [address.delete(":")].pack("H*").reverse + [0, PUBLIC, 0].pack("S<CC")
end

def connect(peer)
  socket = Socket.new(AF, Socket::SOCK_RAW, 0)
  socket.bind(l2cap_address(OWN))
  socket.connect_nonblock(l2cap_address(peer))
rescue IO::WaitWritable
  socket
end

run = lambda do |scenario|
  proxy = VhciProxy.new(backend, address: OWN).start
  mgmt  = BlueHydra::Mgmt.new(proxy.index)
  mgmt.set_powered(true)
  mgmt.ensure_transports_enabled
  mgmt.remove_all_devices
  proxy.late_connects = scenario != "in-time"
  proxy.silent_peers  = scenario == "in-time"

  socket = connect(peer) if %w[close in-time].include?(scenario)
  mgmt.add_device(peer, PUBLIC) unless socket
  next "no connect" unless wait_until(10) { proxy.le_connects.positive? }
  sleep 1
  socket&.close
  mgmt.remove_device(peer, PUBLIC) if scenario == "remove"
  late = wait_until(scenario == "timeout" ? 25 : 3) { proxy.late_links.first }
  if scenario == "in-time"
    proxy.silent_peers = false
    next late ? "LATE" : "ok, cancelled"
  end
  next "no late link" unless late
  mgmt.remove_device(peer, PUBLIC) if scenario == "timeout"
  wait_until(5) { late[:disconnected] }
  late[:disconnected] ? "ok, ended after %.1f ms" % ((late[:disconnected] - late[:reported]) * 1000) : "LEFT UP"
ensure
  proxy.late_connects = proxy.silent_peers = false
  proxy.stop
  mgmt&.close
end

bad = 0
chosen.each do |scenario|
  rounds.times do
    result = run.call(scenario)
    bad += 1 unless result.start_with?("ok")
    puts "%-8s %s" % [scenario, result]
    $stdout.flush
  end
end
exit(bad.zero? ? 0 : 1)
