require "spec_helper"
require "support/vhci"
require "support/vhci_proxy"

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

# The kernel makes one LE connection at a time and answers an Add Device only
# after that. A peer that advertises and then does not answer keeps it busy.
describe "Runner's scan phase behind an unanswered auto-connect", :vhci do
  before do
    Vhci.drop_peer_links
    @proxy = VhciProxy.new(Vhci.proxy_backends.first, address: "0E:B4:7C:00:00:03").start
    @mgmt = BlueHydra::Mgmt.new(@proxy.index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @proxy.silent_peers = true
    @mgmt.start_discovery
    expect(Vhci.wait_until(5) { @mgmt.discovering? }).to be_truthy
    @runner = BlueHydra::Runner.new
    @runner.mgmt = @mgmt
    @runner.auto_connect_list  = {}
    @runner.le_pending         = {}
    @runner.le_direct_pending  = {}
    @runner.query_history      = {}
    @runner.le_info_scan_queue = Queue.new
    @runner.info_scan_queue    = Queue.new
    allow(@runner).to receive(:refresh_le_identity_if_restored)
  end

  after do
    @phase&.kill&.join
    BlueHydra::ConnectTracker.forget(Vhci.peer("le-gatt")["address"])
    3.times { |n| BlueHydra::ConnectTracker.forget("02:00:00:00:02:%02X" % n) }
    @mgmt&.remove_all_devices
    @mgmt&.stop_discovery
    @mgmt&.close
    @proxy&.stop
  end

  it "goes on to the connect phase once an Add Device was held back" do
    silent = Vhci.peer("le-gatt")["address"]
    others = Array.new(3) { |n| "02:00:00:00:02:%02X" % n }
    @runner.le_pending[silent] = "Public"
    @phase = Thread.new { @runner.scan_phase(60) }
    expect(Vhci.wait_until(5) { !@mgmt.discovering? }).to be_truthy

    others.each { |address| @runner.push_to_queue(:le, address, "Public") }
    expect(@phase.join(12)).to be_truthy, "still in the scan phase with #{@runner.auto_connect_list.keys}"
    expect(@runner.auto_connect_list).to have_key(silent)
    expect(@runner.le_pending.keys).to eq(others.drop(1))
  end

  it "leaves nothing on the kernel's list when an Add Device is answered too late" do
    late = "02:00:00:00:02:00"
    @runner.add_to_auto_connect(Vhci.peer("le-gatt")["address"], "Public")
    expect(Vhci.wait_until(5) { !@mgmt.discovering? }).to be_truthy

    stub_const("BlueHydra::Mgmt::DEFAULT_TIMEOUT", 1)
    @runner.add_to_auto_connect(late, "Public")
    expect(@runner.auto_connect_list).not_to have_key(late)
    expect(@mgmt.remove_device(late, BlueHydra::Mgmt::LE_PUBLIC)).to eq(0x0d) # INVALID_PARAMS: not on the list
  end
end

# An unheld link lasts 2 s, and the device advertises again right after.
describe "Runner's auto-connect entry of a device whose link has ended", :vhci do
  before do
    Vhci.drop_peer_links
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @mgmt.remove_all_devices
    @runner = BlueHydra::Runner.new
    @runner.mgmt = @mgmt
    @runner.auto_connect_list = {}
    @peer = Vhci.peer("le-gatt")["address"]
  end

  after do
    BlueHydra::ConnectTracker.forget(@peer)
    @mgmt&.remove_all_devices
    @mgmt&.close
  end

  it "is not connected to again before the discovery thread sees the disconnect" do
    @runner.add_to_auto_connect(@peer, "Public")
    connected = Vhci.wait_until(15) do
      @runner.process_connection_events
      @runner.auto_connect_list.dig(@peer, :connected)
    end
    expect(connected).to be_truthy

    events = []
    collect = lambda do
      events << @mgmt.connection_events.pop until @mgmt.connection_events.empty?
      events.map { |event| event[:type] if event[:address] == @peer }.compact
    end
    expect(Vhci.wait_until(10) { collect.call.include?(:disconnected) }).to be_truthy
    Vhci.wait_until(5) { collect.call.include?(:connected) }
    expect(collect.call).to eq([:disconnected])
  end
end
