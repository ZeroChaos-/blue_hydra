require "spec_helper"
require "support/vhci"

# TODO item 10 on a real kernel: an Add Device entry survives a power cycle, so
# only the startup clear stops the kernel reconnecting a previous run's devices.
describe "Runner's startup clear of the kernel auto-connect list", :vhci do
  before(:all) do
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @peer = Vhci.peer("le-gatt")["address"]
  end

  after(:all) do
    @mgmt.remove_all_devices
    @mgmt.close
  end

  def power_cycle
    @mgmt.set_powered(false)
    sleep 1
    @mgmt.set_powered(true)
  end

  def link_back_within(seconds)
    Vhci.wait_until(seconds) do
      IO.popen([File.join(Vhci.bluez, "tools/hcitool"), "-i", Vhci.scanner_device, "con"], &:read)
        .include?(@peer)
    end
  end

  it "reconnects a leftover entry after a power cycle, and not once the Runner has cleared it" do
    expect(@mgmt.add_device(@peer, BlueHydra::Mgmt::LE_PUBLIC)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    expect(link_back_within(15)).to be_truthy

    power_cycle
    expect(link_back_within(10)).to be_truthy

    runner = BlueHydra::Runner.new
    runner.mgmt = @mgmt
    runner.clear_stale_auto_connect

    power_cycle
    expect(link_back_within(3)).to be_falsey
  end
end
