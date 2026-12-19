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
