require "spec_helper"
require "support/vhci"

# The version of a device that reconnects, on real links: read once, then not
# before info_scan_rate has passed, while the GATT walk still has its link.
describe "LE version reads of a device that reconnects", :vhci do
  let(:address) { Vhci.peer("le-gatt")["address"] }
  let(:tracker) { BlueHydra::ConnectTracker }

  before do
    Vhci.drop_peer_links
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @mgmt.remove_all_devices
    tracker.reset!
    @later   = 0
    tracker.clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) + @later }
    @answers = Queue.new
    @hci = BlueHydra::HciCommand.new(Vhci.scanner_index, listener: lambda { |packet|
      @answers << packet if packet.getbyte(1) == BlueHydra::HciCommand::EVT_REMOTE_VERSION_COMPLETE
    })
    @hci.start
    expect(Vhci.wait_until(5) { @hci.instance_variable_get(:@sock) }).to be_truthy
    @results = Queue.new
    @scanner = BlueHydra::GattScanner.new(hci_index: Vhci.scanner_index, result_queue: @results,
                                          link_up: ->(peer) { @mgmt.link_up?(peer) })
  end

  after do
    @scanner&.wait_for_idle(5)
    @hci&.close
    BlueHydra::GattTracker.reset!
    tracker.reset!
    @mgmt&.close
  end

  def connect(gatt_scanner: nil)
    expect(Vhci.wait_until(5) { Vhci.gatt_server_listening? }).to be_truthy
    outcome = BlueHydra::LeConnect.new(Vhci.scanner_index, connect_timeout: 5, gatt_scanner: gatt_scanner,
                                       version_read: ->(peer, timeout) { @hci.await_version(peer, timeout) })
                                  .connect_batch({ address => BlueHydra::Mgmt::LE_PUBLIC }, Time.now + 7)
    expect(outcome[address]).to eq(:connected)
    @scanner.wait_for_idle(10)
    expect(Vhci.wait_until(8) { !@mgmt.link_up?(address) }).to be_truthy
  end

  it "reads it once, walks without it, and reads it again after info_scan_rate" do
    connect
    expect(@answers.size).to eq(1)

    connect(gatt_scanner: @scanner)
    expect(@answers.size).to eq(1)
    expect(tracker.counters[:version]).to include(succeeded: 1, not_due: 1)
    expect(tracker.counters[:gatt]).to include(succeeded: 1, failed: 0)
    expect(@results.size).to be > 0

    @later = BlueHydra.config["info_scan_rate"].to_i
    connect
    expect(@answers.size).to eq(2)
  end
end
