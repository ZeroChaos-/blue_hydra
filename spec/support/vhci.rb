# The emulated controllers ci/vhci/start.rb brought up, read from the JSON map
# it wrote ($BLUE_HYDRA_VHCI). Specs tagged :vhci only run when that is set; see
# ci/vhci/run.sh.
require "json"
require "fileutils"
require_relative "../../ci/vhci/peers"

module Vhci
  module_function

  def map
    @map ||= JSON.parse(File.read(ENV.fetch("BLUE_HYDRA_VHCI")))
  end

  def scanner_index
    map.fetch("scanner").fetch("index")
  end

  def scanner_device
    map.fetch("scanner").fetch("device")
  end

  def scanner_address
    map.fetch("scanner").fetch("address")
  end

  def peer(role)
    map.fetch("peers").fetch(role)
  end

  def absent
    map.fetch("absent")
  end

  # Indexes of the spare controllers VhciProxy forwards to.
  def proxy_backends
    map.fetch("proxy_backends").map { |b| b.fetch("index") }
  end

  def bluez
    ENV.fetch("BLUEZ", "/opt/bluez")
  end

  def btmgmt
    File.join(bluez, "tools/btmgmt")
  end

  # Start one more btvirt controller, returning [pid, index]. It runs in its
  # own process group so it can be killed without touching the peers.
  def spawn_controller
    before = VhciPeers.emulated(btmgmt).map { |c| c[:index] }
    pid = spawn(File.join(bluez, "emulator/btvirt"), "-l1",
                out: File::NULL, err: File::NULL, pgroup: true)
    index = nil
    100.times do
      index = (VhciPeers.emulated(btmgmt).map { |c| c[:index] } - before).first
      break if index
      sleep 0.2
    end
    raise "btvirt -l1 brought up no controller" unless index
    [pid, index]
  end

  MGMT_ADDRESS_TYPES = { "BR/EDR" => 0, "LE Public" => 1, "LE Random" => 2 }.freeze

  # Disconnect every link a peer still holds, or it does not advertise. btvirt
  # has no supervision timeout: when our side drops a link without an HCI
  # Disconnect (a power-off while the link is still being set up, as when a
  # SIGINT lands during hcitool info), the peer keeps its side for good, and
  # its next link from the scanner never comes up.
  def drop_peer_links
    map["peers"].each_value do |peer|
      out = IO.popen([btmgmt, "--index", peer["index"].to_s, "con"], err: [:child, :out], &:read)
      out.scan(/^(\h\h(?::\h\h){5}) type (.+)$/) do |address, type|
        next unless MGMT_ADDRESS_TYPES.key?(type.strip)
        IO.popen([btmgmt, "--index", peer["index"].to_s, "disconnect", "-t",
                  MGMT_ADDRESS_TYPES[type.strip].to_s, address], err: [:child, :out], &:read)
      end
    end
  end

  # Whether btgatt-server waits for a client. It ends with each one, and
  # ci/vhci/start.rb starts it again 0.2 s later. A request on a link that comes
  # up before that is never answered.
  def gatt_server_listening?
    pid = Dir.glob("/proc/[0-9]*/comm").find { |comm| File.read(comm).chomp == "btgatt-server" rescue false }
    return false unless pid
    socks = BlueHydra::SocketQueue.of_process(pid[/\d+/].to_i, BlueHydra::Mgmt::AF_BLUETOOTH)
    socks.any? { |sock| !connected?(sock) && IO.select([sock], nil, nil, 0).nil? }
  rescue Errno::ESRCH
    false
  ensure
    socks&.each(&:close)
  end

  def connected?(sock)
    sock.getpeername && true
  rescue Errno::ENOTCONN
    false
  end

  def kill_controller(pid)
    Process.kill("TERM", -pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def wait_until(timeout)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until (result = yield)
      return result if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.1
    end
    result
  end

  # Where artifacts worth keeping go ($BLUE_HYDRA_VHCI_OUT), or nil.
  def save(name, path: nil, content: nil)
    dir = ENV["BLUE_HYDRA_VHCI_OUT"]
    return unless dir && Dir.exist?(dir)
    target = File.join(dir, name)
    path ? FileUtils.cp(path, target) : File.write(target, content)
    target
  end
end
