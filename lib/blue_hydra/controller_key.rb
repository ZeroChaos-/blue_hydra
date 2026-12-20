module BlueHydra
  # What tells a controller apart when its address does not: controllers with
  # no public address all report 00:00:00:00:00:00 (LE-only dongles such as
  # Zephyr HCI firmware), and some cheap clones share one public address.
  #
  # path is where the controller sits in sysfs (/sys/class/bluetooth/hciN/device,
  # resolved), which is its USB port or other bus position: it survives a USB
  # reset or re-enumeration on the same port, and two controllers cannot share
  # it. nil when it cannot be read (no /sys).
  module ControllerKey
    Key = Data.define(:path)

    def self.read(index, sysfs_root: "/sys/class/bluetooth")
      path = begin
        File.realpath(File.join(sysfs_root, "hci#{index}", "device"))
      rescue SystemCallError
        nil
      end
      Key.new(path: path)
    end
  end
end
