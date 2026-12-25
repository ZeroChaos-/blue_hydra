require "spec_helper"
require "support/vhci"

# A radio that something else switched off, on a real kernel. Unblocking
# rfkill does not power a controller on again, so each needs a Set Powered.
describe "Mgmt recovery of a radio that is off", :vhci do
  before do
    @pid, @index = Vhci.spawn_controller
    @mgmt = BlueHydra::Mgmt.new(@index, wait_for_controller: true)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
  end

  after do
    @mgmt&.close
    Vhci.kill_controller(@pid) if @pid
  end

  def powered?
    _supported, current = @mgmt.read_settings
    current & BlueHydra::Mgmt::SETTING_POWERED != 0
  end

  def rfkill(action)
    id = Dir.glob("/sys/class/bluetooth/hci#{@index}/rfkill*").first[/\d+\z/]
    expect(system("rfkill", action, id)).to eq(true)
  end

  it "powers on a radio another program powered off" do
    other = BlueHydra::Mgmt.new(@index)
    expect(other.set_powered(false)).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
    expect(powered?).to eq(false)
    expect(BlueHydra::Command).not_to receive(:execute3)

    expect(BlueHydra::Mgmt.discovery_on?(@mgmt.start_discovery)).to eq(true)
    expect(powered?).to eq(true)
  ensure
    other&.close
  end

  it "unblocks and powers on a soft-blocked radio" do
    rfkill("block")
    expect(powered?).to eq(false)

    expect(BlueHydra::Mgmt.discovery_on?(@mgmt.start_discovery)).to eq(true)
    expect(powered?).to eq(true)
  end
end
