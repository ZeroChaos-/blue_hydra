require 'spec_helper'
require 'tmpdir'
require 'fileutils'

describe BlueHydra::ControllerKey do
  let(:root)    { Dir.mktmpdir("bh-controller-key") }
  let(:sysfs)   { File.join(root, "class") }
  let(:port)    { File.join(root, "devices", "usb3", "3-5", "3-5:1.0") }

  after { FileUtils.remove_entry(root) }

  def read(index = 0)
    described_class.read(index, sysfs_root: sysfs)
  end

  it "resolves the controller's device link to its bus position" do
    FileUtils.mkdir_p([port, File.join(sysfs, "hci0")])
    File.symlink(port, File.join(sysfs, "hci0", "device"))

    expect(read.path).to eq(File.realpath(port))
  end

  it "has no path when there is no /sys entry" do
    expect(read).to eq(BlueHydra::ControllerKey::Key.new(path: nil))
  end
end
