require "spec_helper"
require "support/vhci"

# The presence watcher against a controller that really goes away: a btvirt
# process of its own, killed and restarted. This is item 20's software check;
# a USB radio's re-enumeration still needs hardware.
describe "Mgmt presence watcher on an emulated controller", :vhci do
  after { Vhci.kill_controller(@pid) if @pid }

  it "restores a controller that comes back, under the same index" do
    @pid, index = Vhci.spawn_controller
    mgmt = BlueHydra::Mgmt.new(index, wait_for_controller: true)
    gone = []
    mgmt.on_controller_gone = ->(error) { gone << error }
    mgmt.set_powered(true)
    mgmt.ensure_transports_enabled
    generation = mgmt.controller_generation

    Vhci.kill_controller(@pid)
    expect(Vhci.wait_until(10) { mgmt.controller_drop_count == 1 }).to be_truthy
    @pid, back = Vhci.spawn_controller
    expect(back).to eq(index)
    expect(Vhci.wait_until(30) { mgmt.controller_generation == generation + 1 }).to be_truthy
    expect(mgmt.controller_ready?).to eq(true)

    supported, current = mgmt.read_settings
    expect(current & BlueHydra::Mgmt::SETTING_POWERED).not_to eq(0)
    expect(current & BlueHydra::Mgmt::SETTING_LE).not_to eq(0), format("0x%08x of 0x%08x", current, supported)
    expect(gone).to be_empty
  ensure
    mgmt&.close
  end

  it "calls on_controller_gone once for a controller that stays away" do
    stub_const("BlueHydra::Mgmt::CONTROLLER_RETURN_TIMEOUT", 3)
    @pid, index = Vhci.spawn_controller
    mgmt = BlueHydra::Mgmt.new(index, wait_for_controller: true)
    gone = []
    mgmt.on_controller_gone = ->(error) { gone << error }
    mgmt.set_powered(true)

    Vhci.kill_controller(@pid)
    @pid = nil
    expect(Vhci.wait_until(15) { gone.size == 1 }).to be_truthy
    expect { mgmt.read_settings }.to raise_error(ControllerAbsentError)
    sleep 1
    expect(gone.size).to eq(1)
  ensure
    mgmt&.close
  end
end
