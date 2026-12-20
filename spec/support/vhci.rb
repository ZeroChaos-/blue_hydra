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
    pid = spawn(File.join(bluez, "emulator/btvirt"), "-C", "5.2", "-l1",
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

  # Disconnect every link a peer still holds to the scanner. btvirt has no
  # supervision timeout: when the scanner drops a link without an HCI
  # Disconnect (a power-off while the link is still being set up, as when a
  # SIGINT lands during hcitool info), the peer keeps its side for good, and
  # its next link from the scanner never comes up.
  def drop_peer_links
    map["peers"].each_value do |peer|
      out = IO.popen([btmgmt, "--index", peer["index"].to_s, "con"], err: [:child, :out], &:read)
      out.scan(/^(\h\h(?::\h\h){5}) type (.+)$/) do |address, type|
        next unless address.casecmp?(scanner_address) && MGMT_ADDRESS_TYPES.key?(type.strip)
        IO.popen([btmgmt, "--index", peer["index"].to_s, "disconnect", "-t",
                  MGMT_ADDRESS_TYPES[type.strip].to_s, address], err: [:child, :out], &:read)
      end
    end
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
