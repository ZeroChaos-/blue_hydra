module BlueHydra
  # What tells a controller apart when its address does not: controllers with
  # no public address all report 00:00:00:00:00:00 (LE-only dongles such as
  # Zephyr HCI firmware), and some cheap clones share one public address.
  #
  # path is where the controller sits in sysfs (/sys/class/bluetooth/hciN/device,
  # resolved), which is its USB port or other bus position: it survives a USB
  # reset or re-enumeration on the same port, and two controllers cannot share
  # it. identity is [address, mgmt LE address type] from debugfs hciN/identity,
  # its static address when that is the identity. Either is nil when it cannot
  # be read (no /sys, debugfs not mounted).
  module ControllerKey
    Key = Data.define(:path, :identity)

    def self.read(index, sysfs_root: "/sys/class/bluetooth", debugfs_root: "/sys/kernel/debug/bluetooth")
      path = begin
        File.realpath(File.join(sysfs_root, "hci#{index}", "device"))
      rescue SystemCallError
        nil
      end
      found = BlueHydra::LocalIdentity.from_debugfs(File.join(debugfs_root, "hci#{index}", "identity"))
      identity = found.to_pair unless found.address.nil? || found.address == BlueHydra::LocalIdentity::NO_ADDRESS
      Key.new(path: path, identity: identity)
    end
  end
end
