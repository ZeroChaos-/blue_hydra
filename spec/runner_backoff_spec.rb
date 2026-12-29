require "spec_helper"

# What the Runner does with the answers of BlueHydra::ConnectTracker: a device
# is queued when it is seen and something is due, and every way off a queue is
# reported, so that no device is left waiting.
describe "BlueHydra::Runner backoff" do
  let(:runner)  { BlueHydra::Runner.new }
  let(:tracker) { BlueHydra::ConnectTracker }
  let(:now)     { [1000.0] }
  let(:static)  { "C0:00:00:00:00:01" } # goes to the kernel's auto-connect list
  let(:private_address) { "40:00:00:00:00:01" }
  let(:classic) { "02:00:48:00:00:01" }
  let(:success) { BlueHydra::Mgmt::STATUS_SUCCESS }
  let(:mgmt) do
    double("mgmt", connection_events: Queue.new, connection_event_seq: 0, controller_generation: 0,
                   add_device: success, remove_device: success)
  end
  let(:scans) { [] }

  before do
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    tracker.reset!
    tracker.clock = -> { now[0] }
    runner.mgmt               = mgmt
    runner.auto_connect_list  = {}
    runner.le_pending         = {}
    runner.le_direct_pending  = {}
    runner.le_info_scan_queue = Queue.new
    runner.info_scan_queue    = Queue.new
    runner.l2ping_queue       = Queue.new
    allow(runner).to receive(:disable_scan_before_connect)
    runner.classic_info = instance_double(BlueHydra::ClassicInfo)
    allow(runner.classic_info).to receive(:read) { scans.shift }
  end

  after { tracker.reset! }

  def private_number(number)
    "40:00:00:00:00:%02X" % number
  end

  def see_le(address)
    runner.push_to_queue(:le, address, "Random")
    runner.service_le_info_scans
  end

  def run_batch(outcomes = {}, &block)
    connector = double("le_connect")
    allow(runner).to receive(:le_connect).and_return(connector)
    allow(connector).to receive(:connect_batch, &block || ->(batch, _deadline) { batch.to_h { |a, _| [a, outcomes.fetch(a)] } })
    runner.run_le_direct_batch(Time.now + 5)
  end

  it "queues a private address again only when it is seen again after the cooldown" do
    see_le(private_address)
    run_batch(private_address => :unreachable)
    expect(runner.le_direct_pending).to be_empty

    now[0] += tracker::FAILED_RETRY_INTERVAL
    runner.service_le_info_scans
    expect(runner.le_direct_pending).to be_empty

    see_le(private_address)
    expect(runner.le_direct_pending).to have_key(private_address)
  end

  { connected: 5, unreachable: 5, error: 5, conn_limit: 5, abandoned: 0, passed_over: 0 }.each do |outcome, cooldown|
    it "waits #{cooldown} s after #{outcome} without a version, and leaves nobody waiting" do
      see_le(private_address)
      run_batch(private_address => outcome)
      expect(tracker.waiting?(private_address)).to be(false)
      see_le(private_address)
      expect(runner.le_direct_pending.size).to eq(cooldown.zero? ? 1 : 0)
      now[0] += cooldown
      see_le(private_address)
      expect(runner.le_direct_pending.size).to eq(1)
    end
  end

  it "leaves nobody waiting when a batch ends in an exception, refilled devices included" do
    devices = Array.new(BlueHydra::Runner::LE_DIRECT_CONNECT_PARALLEL + 3) { |n| private_number(n) }
    devices.each { |address| see_le(address) }
    expect {
      run_batch do |_batch, _deadline, &refill|
        refill.call
        raise "boom"
      end
    }.to raise_error("boom")
    expect(devices.select { |address| tracker.waiting?(address) }).to eq(runner.le_direct_pending.keys)
    expect(runner.le_direct_pending.size).to eq(2)
  end

  it "drops the device not seen for the longest time from a full backlog, free to be asked again" do
    stub_const("BlueHydra::Runner::LE_DIRECT_PENDING_LIMIT", 2)
    [0, 1, 0, 2].each do |n|
      now[0] += 1
      see_le(private_number(n))
    end
    expect(runner.le_direct_pending.keys).to eq([private_number(0), private_number(2)])
    expect(tracker.waiting?(private_number(1))).to be(false)

    now[0] += 1
    see_le(private_number(1))
    expect(runner.le_direct_pending.keys).to eq([private_number(2), private_number(1)])
  end

  it "drops a device that was not seen for a minute untried, from either queue" do
    gone = BlueHydra::CliUserInterfaceTracker.le_gone_count
    runner.instance_variable_set(:@hold_connects, true)
    [private_address, private_number(2), static].each { |address| see_le(address) }
    now[0] += tracker::GONE_AFTER
    see_le(private_number(2))
    runner.instance_variable_set(:@hold_connects, false)
    runner.fill_auto_connect

    expect(runner.next_le_direct_batch.keys).to eq([private_number(2)])
    expect(runner.auto_connect_list).to be_empty
    expect(BlueHydra::CliUserInterfaceTracker.le_gone_count - gone).to eq(2)
    see_le(private_address)
    expect(runner.le_direct_pending).to have_key(private_address)
  end

  it "lets devices without a version go before one that only lacks its walk" do
    allow(runner).to receive(:gatt_scanner).and_return(double("scanner"))
    tracker.succeeded(private_address, :version)
    [private_address, private_number(2), private_number(3)].each { |address| see_le(address) }
    expect(runner.next_le_direct_batch.keys).to eq([private_number(2), private_number(3), private_address])
  end

  describe "with devices that were read before" do
    let(:rate) { BlueHydra.config["info_scan_rate"] }

    def read_before(*addresses)
      addresses.each { |address| tracker.succeeded(address, :version) }
      now[0] += rate
    end

    it "connects to them last, and drops those still waiting once a first read is wanted" do
      read_before(private_address, private_number(2))
      see_le(private_address)
      see_le(private_number(3))
      see_le(private_number(2))
      expect(runner.le_direct_pending.keys).to eq([private_address, private_number(3)])
      expect(runner.next_le_direct_batch.keys).to eq([private_number(3)])
      expect(tracker.waiting?(private_address)).to be(false)

      tracker.succeeded(private_number(3), :version)
      tracker.link_ended(private_number(3))
      see_le(private_address)
      expect(runner.next_le_direct_batch.keys).to eq([private_address])
    end

    it "counts only devices without a version as the backlog that takes the auto-connect list's turns" do
      devices = Array.new(BlueHydra::Runner::LE_DIRECT_CONNECT_PARALLEL) { |n| private_number(n) }
      read_before(*devices)
      devices.each { |address| see_le(address) }
      expect(runner.le_direct_pending.size).to eq(devices.size)
      expect(runner.direct_backlog?).to be(false)
      Array.new(devices.size) { |n| private_number(n + 100) }.each { |address| see_le(address) }
      expect(runner.direct_backlog?).to be(true)
    end

    it "leaves a waiting classic repeat for later when a first read is wanted" do
      tracker.succeeded(classic, :info)
      now[0] += rate
      runner.push_to_queue(:classic, classic)
      see_le(private_address)
      expect(runner.classic_info).not_to receive(:read)
      runner.run_classic_info_scan(runner.info_scan_queue.pop(true))
      expect(tracker.waiting?(classic, :classic)).to be(false)
    end
  end

  it "waits after an Add Device the kernel refused or did not answer" do
    [-> { BlueHydra::Mgmt::STATUS_SUCCESS + 3 }, -> { raise Timeout::Error }].each do |answer|
      allow(mgmt).to receive(:add_device) { answer.call }
      see_le(static)
      expect(tracker.waiting?(static)).to be(false)
      expect(tracker.ask_le(static)).to be_nil
      now[0] += tracker::FAILED_RETRY_INTERVAL
      expect(tracker.strikes(static)).to eq(0)
    end
  end

  it "reports every auto-connect entry at the end of the phase" do
    lost, quiet, up = static, "C0:00:00:00:00:02", "C0:00:00:00:00:03"
    [lost, quiet, up].each { |address| see_le(address) }
    runner.auto_connect_list[lost][:generation] = -1
    runner.auto_connect_list[up][:connected]    = true
    tracker.succeeded(up, :version)
    runner.clear_auto_connect

    expect([lost, quiet, up].map { |address| tracker.waiting?(address) }).to eq([false] * 3)
    expect([lost, quiet, up].map { |address| tracker.strikes(address) }).to eq([0, 1, 0])
  end

  describe "a classic info scan" do
    def scan_next
      runner.run_classic_info_scan(runner.info_scan_queue.pop(true))
    end

    it "is retried once by itself, then when seen, and given up after three" do
      scans.replace(%i[unreachable lost unreachable])
      runner.push_to_queue(:classic, classic)
      scan_next
      runner.push_to_queue(:classic, classic)
      runner.queue_classic_retries
      expect(runner.info_scan_queue).to be_empty

      allow(Time).to receive(:now).and_return(Time.now + tracker::FAILED_RETRY_INTERVAL)
      runner.queue_classic_retries
      expect(runner.info_scan_queue.size).to eq(1)
      scan_next
      now[0] += tracker::FAILED_RETRY_INTERVAL
      runner.queue_classic_retries
      expect(runner.info_scan_queue).to be_empty

      runner.push_to_queue(:classic, classic)
      scan_next
      now[0] += tracker::GIVEN_UP_RETRY - 1
      runner.push_to_queue(:classic, classic)
      expect(runner.info_scan_queue).to be_empty
      expect(tracker.given_up[:info].size).to eq(1)
      now[0] += 1
      runner.push_to_queue(:classic, classic)
      expect(runner.info_scan_queue.size).to eq(1)
    end

    it "waits info_scan_rate from its success" do
      scans.replace([:read])
      runner.push_to_queue(:classic, classic)
      now[0] += 300
      scan_next
      now[0] += BlueHydra.config["info_scan_rate"] - 1
      runner.push_to_queue(:classic, classic)
      expect(runner.info_scan_queue).to be_empty
      now[0] += 1
      runner.push_to_queue(:classic, classic)
      expect(runner.info_scan_queue.size).to eq(1)
    end

    it "is no strike when our own side failed, and waits for the device to be seen again" do
      allow(runner).to receive(:hci_reset)
      scans.replace(%i[error error])
      runner.push_to_queue(:classic, classic)
      scan_next
      expect(runner).to have_received(:hci_reset).once
      expect(tracker.strikes(classic, :info)).to eq(0)
      now[0] += tracker::FAILED_RETRY_INTERVAL
      runner.queue_classic_retries
      expect(runner.info_scan_queue).to be_empty
      runner.push_to_queue(:classic, classic)
      expect(runner.info_scan_queue.size).to eq(1)
    end

    it "leaves the device free to be asked again when it never ran" do
      allow(runner).to receive(:disable_scan_before_connect).and_raise(MgmtSocketError)
      runner.push_to_queue(:classic, classic)
      expect { scan_next }.to raise_error(MgmtSocketError)
      expect(tracker.waiting?(classic, :classic)).to be(false)
      expect(tracker.strikes(classic, :info)).to eq(0)
    end
  end
end
