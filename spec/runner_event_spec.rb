require 'spec_helper'

# The Runner's waits end on the event they wait for. Each example would take
# far longer than its bound, or lose data, if only the timer behind it worked.
describe "BlueHydra::Runner event-driven waits" do
  let(:runner)  { BlueHydra::Runner.new }
  let(:success) { BlueHydra::Mgmt::STATUS_SUCCESS }
  let(:events)  { Queue.new }
  let(:address) { "02:00:00:00:00:01" }
  let(:mgmt) do
    double("mgmt", connection_events: events, connection_event_seq: 0, controller_generation: 0,
                   add_device: success, remove_device: success, start_discovery: success,
                   stop_discovery: success, discovery_off_for: 0.0)
  end
  let(:wake) { runner.instance_variable_get(:@discovery_wake) }

  before do
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra).to receive(:send_event)
    allow(runner).to receive(:refresh_le_identity_if_restored)
    runner.mgmt               = mgmt
    runner.auto_connect_list  = {}
    runner.le_pending         = {}
    runner.le_direct_pending  = {}
    runner.query_history      = {}
    runner.le_info_scan_queue = Queue.new
    runner.info_scan_queue    = Queue.new
    runner.l2ping_queue       = Queue.new
    runner.result_queue       = Queue.new
    @threads = []
  end

  after do
    (@threads + [runner.result_thread, runner.parser_thread, runner.chunker_thread]).compact.each do |thread|
      thread.kill
      thread.join(2)
    end
    BlueHydra::ConnectTracker.forget(address)
  end

  def mono
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def background(&block)
    thread = Thread.new(&block)
    @threads << thread
    sleep 0.01 until thread.stop?
    thread
  end

  def within(seconds)
    deadline = mono + seconds
    until yield
      raise "not within #{seconds} s" if mono > deadline
      sleep 0.005
    end
  end

  def connection_event(type, seq)
    events << { type: type, address: address, address_type: BlueHydra::Mgmt::LE_PUBLIC, seq: seq }
    wake.ring
  end

  it "scan_phase adds a device as soon as its info scan is queued, and removes it on its disconnect" do
    allow(BlueHydra).to receive(:info_scan).and_return(true)
    background { runner.scan_phase(30) }

    runner.push_to_queue(:le, address, "Public")
    within(0.5) { runner.auto_connect_list.key?(address) }
    connection_event(:connected, 1)
    connection_event(:disconnected, 2)
    within(0.5) { runner.auto_connect_list.empty? }
    expect(mgmt).to have_received(:remove_device).with(address, BlueHydra::Mgmt::LE_PUBLIC)
  end

  it "scan_phase scans for MIN_SCAN_TIME even when the list is full on its first pass" do
    stub_const("BlueHydra::Runner::MIN_SCAN_TIME", 0.3)
    stub_const("BlueHydra::Runner::CONNECT_PENDING_LIMIT", 1)
    runner.auto_connect_list = { address => { connected: false } }
    started = mono
    runner.scan_phase(30)
    expect(mono - started).to be_between(0.3, 2)
  end

  it "connect_phase ends on the last device's disconnect" do
    runner.auto_connect_list = { address => { address_type: BlueHydra::Mgmt::LE_PUBLIC, connected: true, event_seq: 0 } }
    phase = background { runner.connect_phase }
    connection_event(:disconnected, 1)
    expect(phase.join(0.5)).not_to be_nil
  end

  describe "the result thread" do
    def result(n)
      { address: ["02:00:00:00:01:%02X" % n], last_seen: [Time.now.to_i] }
    end

    it "handles a result as it arrives on an idle queue" do
      handled = Queue.new
      allow(BlueHydra::Device).to receive(:update_or_create_from_result) { handled << mono; raise "stop here" }
      runner.start_result_thread
      sleep 0.01 until runner.result_thread.stop?
      pushed = mono
      runner.result_queue.push(result(1))
      expect(handled.pop(timeout: 2) - pushed).to be < 0.5
    end

    it "waits until the next job is due, and never less than HOT_LOOP_PAUSE" do
      now = Time.now.to_i
      runner.instance_variable_set(:@processing_timer, now)
      expect(runner.result_wait(now)).to be_between(8, 10)
      expect(runner.result_wait(now - 25)).to be_between(4, 5)
      expect(runner.result_wait(now - 100)).to eq(BlueHydra::Runner::HOT_LOOP_PAUSE)
    end

    it "queues an l2ping once for a classic device in the 7 to 15 minute window" do
      device = double(address: address)
      allow(BlueHydra::Device).to receive(:all).and_return([device])
      2.times { runner.queue_l2pings }
      expect(runner.l2ping_queue.size).to eq(1)
      expect(runner.l2ping_queue.pop).to eq(command: :l2ping, address: address)
    end
  end
end
