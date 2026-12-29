# Classic info scans of real devices, by hcitool and by ClassicInfo: how long
# each takes, how it ends, and whether both learn the same. Run through
# tools/hw-docker (README, "Hardware tests"):
#
#   classic-check.rb OUT ADDRESS...
#
# The devices have to be on and nearby. Devices are "device 1" and so on in the
# summary; the capture keeps their addresses.
require_relative "lib"

ROUNDS  = Integer(ENV.fetch("BH_HW_ROUNDS", "5"))
out     = ARGV.fetch(0)
DEVICES = ARGV.drop(1).map(&:upcase)
abort "classic-check: name at least one classic device" if DEVICES.empty? || !DEVICES.all?(Hw::ADDR_RE)

Hw.setup(out, tag: "classic")

# Loading the library writes its configuration and logs beside it.
tree = Dir.mktmpdir("classic-check-")
FileUtils.cp_r(%w[lib bin Gemfile].map { |name| File.join(Hw::SRC, name) }, tree)
File.write(File.join(tree, "blue_hydra.yml"), "bt_device: #{Hw.hci}\n")
ENV["BLUE_HYDRA"] = "test"
ENV["PATH"] = Hw::PATH
$LOAD_PATH.unshift(File.join(tree, "lib"))
require "blue_hydra"
BlueHydra.daemon_mode = true

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

# What the answers said, without the handle. Features page 0 repeats the
# features event, and only hcitool asks for it.
def learned(packets)
  Array.new(packets.size) { packets.pop }.filter_map do |packet|
    code = packet.getbyte(1)
    next unless packet.getbyte(3).zero?
    case code
    when 0x07 then ["name", packet[4..]]
    when 0x0b then ["features", packet[6..]]
    when 0x0c then ["version", packet[6..]]
    when 0x23 then ["page #{packet.getbyte(6)}", packet[6..]] unless packet.getbyte(6).zero?
    end
  end.uniq.sort
end

def report(label, runs)
  runs.group_by { |run| run[:device] }.sort.each do |device, of|
    done = of.select { |run| run[:ok] }.map { |run| run[:took] }.sort
    Hw.log(format("%s, device %d: read %d of %d%s, ends: %s, learned: %s", label, device + 1, done.size, of.size,
                  done.empty? ? "" : format(", median %.2f s (%.2f to %.2f)", done[done.size / 2], done.first, done.last),
                  of.map { |run| run[:end] }.tally.map { |ending, n| "#{ending} #{n}" }.join(", "),
                  of.flat_map { |run| run[:learned].map(&:first) }.uniq.join(", ")))
  end
end

begin
  packets = Queue.new
  mgmt    = BlueHydra::Mgmt.new(Hw.index)
  mgmt.set_powered(true)
  mgmt.ensure_transports_enabled
  mgmt.configure_no_pairing
  hci  = nil
  info = BlueHydra::ClassicInfo.new(send_command: ->(*command) { hci.send_command(*command) })
  hci  = BlueHydra::HciCommand.new(Hw.index, listener: lambda { |packet|
    packets << packet
    info.receive(packet)
  })
  hci.start
  sleep 0.5

  tool, own = [], []
  ROUNDS.times do
    DEVICES.each_with_index do |address, device|
      started = now
      result  = BlueHydra::Command.execute3("hcitool -i #{Hw.hci} info #{address}", 10)
      took    = now - started
      sleep 0.5
      tool << { device: device, took: took, ok: result[:exit_code] == 0, end: "exit #{result[:exit_code].inspect}", learned: learned(packets) }

      started = now
      ending  = info.read(address)
      took    = now - started
      sleep 0.5
      own << { device: device, took: took, ok: ending == :read, end: ending, learned: learned(packets) }
    end
  end
  report("hcitool", tool)
  report("blue_hydra", own)
  DEVICES.each_index do |device|
    theirs, ours = [tool, own].map { |runs| runs.select { |run| run[:device] == device && run[:ok] }.flat_map { |run| run[:learned] }.uniq.sort }
    missing = (theirs - ours).map(&:first).uniq
    Hw.log("device #{device + 1}: #{if theirs.empty? || ours.empty? then 'not compared, one of them never read it'
                                    elsif missing.empty? then 'blue_hydra learned all that hcitool did'
                                    else "blue_hydra did not learn the same #{missing.join(', ')}" end}")
  end
ensure
  hci&.close
  mgmt&.close
  Hw.finish
  FileUtils.remove_entry(tree)
end
