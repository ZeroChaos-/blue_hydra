require 'spec_helper'
require 'tmpdir'
require 'fileutils'

describe BlueHydra::ControllerKey do
  let(:root)    { Dir.mktmpdir("bh-controller-key") }
  let(:sysfs)   { File.join(root, "class") }
  let(:debugfs) { File.join(root, "debug") }
  let(:port)    { File.join(root, "devices", "usb3", "3-5", "3-5:1.0") }

  after { FileUtils.remove_entry(root) }

  def read(index = 0)
    described_class.read(index, sysfs_root: sysfs, debugfs_root: debugfs)
  end

  it "resolves the controller's device link to its bus position" do
    FileUtils.mkdir_p([port, File.join(sysfs, "hci0")])
    File.symlink(port, File.join(sysfs, "hci0", "device"))

    expect(read.path).to eq(File.realpath(port))
  end

  it "reads a static identity from debugfs" do
    FileUtils.mkdir_p(File.join(debugfs, "hci0"))
    File.write(File.join(debugfs, "hci0", "identity"), "C0:11:22:33:44:55 (type 1) 00 00:00:00:00:00:00\n")

    expect(read.identity).to eq(["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM])
  end

  it "has neither when there is no /sys entry and no debugfs, and never an all-zero identity" do
    expect(read).to eq(BlueHydra::ControllerKey::Key.new(path: nil, identity: nil))

    FileUtils.mkdir_p(File.join(debugfs, "hci0"))
    File.write(File.join(debugfs, "hci0", "identity"), "00:00:00:00:00:00 (type 0) 00 00:00:00:00:00:00\n")
    expect(read.identity).to be_nil
  end
end
