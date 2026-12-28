require "spec_helper"
require "support/vhci"
require "support/vhci_proxy"

# Discovery around an LE connect that nobody answers. The kernel stops
# discovery for the attempt, holds any Start Discovery until it is over, and
# reports the end of a cancelled one with no mgmt event.
describe "discovery re-arm behind an unanswered connect", :vhci do
  address = "0E:B4:7C:00:00:02"
  connect_seconds = 6

  before do
    Vhci.drop_peer_links
    @proxy = VhciProxy.new(Vhci.proxy_backends.first, address: address).start
    @mgmt = BlueHydra::Mgmt.new(@proxy.index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @proxy.silent_peers = true
    @mgmt.start_discovery
    expect(Vhci.wait_until(5) { @mgmt.discovering? }).to be_truthy
    @connect = Thread.new do
      BlueHydra::LeConnect.new(@proxy.index, connect_timeout: connect_seconds,
                                             local_identity: -> { [address, BlueHydra::Mgmt::LE_PUBLIC] })
                          .connect_batch({ Vhci.peer("le-gatt")["address"] => BlueHydra::Mgmt::LE_PUBLIC }).values
    end
    expect(Vhci.wait_until(3) { !@mgmt.discovering? }).to be_truthy
  end

  after do
    @connect&.join
    @mgmt&.stop_discovery
    @mgmt&.close
    @proxy&.stop
  end

  it "asks once and is scanning as soon as the connect is over" do
    sleep connect_seconds - 2
    expect(@mgmt.discovering?).to eq(false)
    asked = [@mgmt.rearm_count, @mgmt.rearm_watchdog_count]
    expect(@connect.value).to eq([:unreachable])
    expect(Vhci.wait_until(1) { @mgmt.discovering? }).to be_truthy
    expect(asked).to eq([1, 0])
  end

  it "leaves discovery off when a connect window opened meanwhile" do
    expect(BlueHydra::Mgmt.discovery_on?(@mgmt.stop_discovery)).to eq(false)
    @connect.value
    sleep 1
    expect(@mgmt.discovering?).to eq(false)
  end
end
