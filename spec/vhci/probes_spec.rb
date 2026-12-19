require "spec_helper"
require "support/vhci"

# blue_hydra's own probes and Mgmt on real sockets, from the scanner controller
# to the emulated peers. These are also the check for TODO item 24: binding the
# probes to the local adapter made both fail here.
describe "probes against emulated peers", :vhci do
  before(:all) do
    BlueHydra.logger.level = Logger::DEBUG
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    # Remove Device for BDADDR_ANY empties the scanner's auto-connect list. An
    # entry an earlier example left would have the kernel reconnecting that
    # peer, which stops discovery each time and keeps the controller busy.
    @mgmt.remove_device("00:00:00:00:00:00", BlueHydra::Mgmt::ADDR_TYPE_BREDR)
  end

  after(:all) do
    @mgmt.stop_discovery
    @mgmt.close
  end

  it "reads the scanner as the local adapter" do
    expect(BlueHydra::LOCAL_ADAPTER_ADDRESS).to eq(Vhci.scanner_address)
  end

  it "connects LeConnect to the LE peer" do
    address = Vhci.peer("le-gatt")["address"]
    outcome = BlueHydra::LeConnect.new(Vhci.scanner_index, connect_timeout: 5, link_hold: 0.5)
                                  .connect_batch({ address => BlueHydra::Mgmt::LE_PUBLIC }, Time.now + 7)
    expect(outcome[address]).to eq(:connected)
  end

  def drain_connection_events
    events = []
    events << @mgmt.connection_events.pop(true) until @mgmt.connection_events.empty?
    events
  rescue ThreadError
    events
  end

  # The peer runs no SDP server, so the PSM is refused once the page has
  # succeeded. The link has to come up on the scanner: unbound, the kernel
  # routed the page out of the newest controller, a peer's (TODO item 24).
  it "reaches the classic peer with L2Ping, from the scanner" do
    address = Vhci.peer("classic-phone")["address"]
    drain_connection_events
    expect(BlueHydra::L2Ping.new(Vhci.scanner_index, connect_timeout: 6).reach?(address)).to eq(:reachable)
    sleep 0.5
    expect(drain_connection_events).to include(type: :connected, address: address)
  end

  it "reports an absent address unreachable with L2Ping" do
    expect(BlueHydra::L2Ping.new(Vhci.scanner_index, connect_timeout: 8)
                            .reach?(Vhci.absent.first)).to eq(:unreachable)
  end

  # Without the index filter, another controller's Discovering=0 re-arms ours.
  # Our own discovery also ends by itself (the kernel's discovery timeout) and is
  # re-armed for that, so once ours is running, re-arms may not outnumber our
  # own Discovering=0 events. The peer is LE-only, so its discovery has to ask
  # for LE only (-l).
  it "ignores another controller's Discovering events" do
    seen = Hash.new { |h, k| h[k] = Hash.new(0) }
    counter = Module.new do
      define_method(:dispatch_event) do |event, params, index|
        seen[index][params.getbyte(1)] += 1 if event == BlueHydra::Mgmt::EV_DISCOVERING
        super(event, params, index)
      end
    end
    @mgmt.singleton_class.prepend(counter)
    ours = Vhci.scanner_index
    @mgmt.start_discovery
    expect(Vhci.wait_until(10) { seen[ours][1] > 0 }).to be_truthy

    own_offs_before = seen[ours][0]
    rearms_before = @mgmt.rearm_count + @mgmt.rearm_watchdog_count
    peer = Vhci.peer("le-gatt")["index"]
    find = IO.popen([Vhci.btmgmt, "--index", peer.to_s, "find", "-l"], err: [:child, :out], &:read)
    sleep 3
    rearms = @mgmt.rearm_count + @mgmt.rearm_watchdog_count - rearms_before
    own_offs = seen[ours][0] - own_offs_before
    expect(seen[peer][0]).to be > 0, "peer find: #{find}"
    expect(rearms).to be <= own_offs,
                      "Discovering by index #{seen}, re-arms #{rearms} (issued #{@mgmt.rearm_count}, " \
                      "watchdog #{@mgmt.rearm_watchdog_count})"
  end
end
