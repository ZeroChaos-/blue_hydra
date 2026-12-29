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
                   stop_discovery: success, discovery_off_for: 0.0, full_pass_at: Time.now)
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

  describe "#pause_until_restored" do
    let(:generation) { [0] }

    before { allow(mgmt).to receive(:controller_generation) { generation.first } }

    it "ends when the controller is restored, and not for the other rings" do
      pause = background { runner.pause_until_restored(0) }
      3.times { wake.ring }
      expect(pause.join(0.3)).to be_nil

      generation[0] = 1
      wake.ring
      expect(pause.join(0.5)).not_to be_nil
    end

    it "does not wait for a restore that came before the pause began" do
      generation[0] = 1
      expect(background { runner.pause_until_restored(0) }.join(0.5)).not_to be_nil
    end

    it "ends after DISCOVERY_ERROR_PAUSE when nothing is restored" do
      stub_const("BlueHydra::Runner::DISCOVERY_ERROR_PAUSE", 0.3)
      started = mono
      runner.pause_until_restored(0)
      expect(mono - started).to be_between(0.3, 2)
    end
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

  describe "an Add Device the kernel holds back" do
    let(:others) { Array.new(3) { |n| "02:00:00:00:01:%02X" % n } }

    before do
      stub_const("BlueHydra::Runner::ADD_HELD", 0.2)
      others.each { |other| runner.le_pending[other] = "Public" }
    end

    it "ends the scan phase, and leaves the other devices for the next" do
      allow(mgmt).to receive(:add_device) do |added, _|
        sleep 0.3 if added == others[1]
        BlueHydra::Mgmt::STATUS_SUCCESS
      end
      started = mono
      runner.scan_phase(30)
      expect(mono - started).to be_between(0.3, 2)
      expect(runner.auto_connect_list.keys).to eq(others.first(2))
      expect(runner.le_pending.keys).to eq(others.last(1))

      stub_const("BlueHydra::Runner::CONNECT_PENDING_LIMIT", 3)
      stub_const("BlueHydra::Runner::MIN_SCAN_TIME", 0)
      runner.scan_phase(30)
      expect(runner.auto_connect_list.keys).to eq(others)
    end

    it "ends it too if the device was added as its request came in" do
      allow(mgmt).to receive(:add_device) { sleep 0.3; BlueHydra::Mgmt::STATUS_SUCCESS }
      runner.le_pending.clear
      others.each { |other| runner.le_info_scan_queue << { address: other, le_address_type: "Public", reason: :version } }
      runner.scan_phase(30)
      expect(runner.auto_connect_list.keys).to eq(others.first(1))
    end

    it "does not end it while no device is in the list to connect to" do
      allow(mgmt).to receive(:add_device) do
        sleep 0.3
        BlueHydra::Mgmt::STATUS_REJECTED
      end
      phase = background { runner.scan_phase(30) }
      within(2) { runner.le_pending.size == 2 }
      sleep 0.5
      expect(phase).to be_alive
      wake.ring
      within(2) { runner.le_pending.size <= 1 }
    end
  end

  describe "a whole discovery pass" do
    let(:pass) { [Time.now - 100] }

    before do
      allow(mgmt).to receive(:full_pass_at) { pass.first }
      runner.le_pending[address] = "Public"
    end

    it "is waited for once owed, with connects held until it ends" do
      phase = background { runner.scan_phase(30) }
      3.times { wake.ring }
      sleep 0.1
      expect(runner.auto_connect_list).to be_empty

      pass[0] = Time.now
      wake.ring
      within(0.5) { runner.auto_connect_list.key?(address) }
      expect(phase).to be_alive
    end

    it "is not waited for beyond FULL_PASS_LIMIT" do
      stub_const("BlueHydra::Runner::FULL_PASS_LIMIT", 0.3)
      background { runner.scan_phase(30) }
      within(2) { runner.auto_connect_list.key?(address) }
    end

    it "ends the direct connects after the batch under way, keeping the rest" do
      3.times { |n| runner.le_direct_pending["7A:00:00:00:00:%02X" % n] = BlueHydra::Mgmt::LE_RANDOM }
      stub_const("BlueHydra::Runner::LE_DIRECT_CONNECT_PARALLEL", 1)
      runner.le_connect = double("le_connect", connect_batch: { "7A:00:00:00:00:00" => :connected })
      runner.le_direct_connect_phase
      expect(runner.le_direct_pending.size).to eq(2)
    end

    it "ends a classic drain that has had its budget, and not one that has just begun" do
      runner.info_scan_queue << { command: :info, address: address }
      expect(runner.classic_drain_over?(Time.now)).to be(false)
      expect(runner.classic_drain_over?(Time.now - BlueHydra::Runner::DISCOVERY_OFF_BUDGET)).to be(true)
      pass[0] = Time.now
      expect(runner.classic_drain_over?(Time.now - BlueHydra::Runner::DISCOVERY_OFF_BUDGET)).to be(false)
      runner.info_scan_queue.clear
      expect(runner.classic_drain_over?(Time.now)).to be(true)
    end
  end

  it "scan_phase gives the auto-connect list every other cycle while private addresses are waiting" do
    stub_const("BlueHydra::Runner::MIN_SCAN_TIME", 0)
    BlueHydra::Runner::LE_DIRECT_CONNECT_PARALLEL.times { |n| runner.request_leinfo("7A:00:00:00:00:%02X" % n, "Random") }
    runner.le_pending[address] = "Public"
    runner.scan_phase(30)
    expect(runner.auto_connect_list).to be_empty
    runner.scan_phase(30)
    expect(runner.auto_connect_list).to have_key(address)
  end

  describe "an auto-connect entry that never connected" do
    before do
      runner.auto_connect_list = { address => { address_type: BlueHydra::Mgmt::LE_PUBLIC, connected: false } }
      @failed_before = BlueHydra::ConnectTracker.counters.dig(:version, :failed)
    end

    it "is a strike when the kernel had time to hear it" do
      runner.clear_auto_connect
      expect(BlueHydra::ConnectTracker.strikes(address)).to eq(1)
    end

    it "is a missed turn, not a failure, while other devices kept connecting" do
      events << { type: :connected, address: "02:00:00:00:00:02", address_type: BlueHydra::Mgmt::LE_PUBLIC, seq: 1 }
      runner.process_connection_events
      runner.clear_auto_connect
      expect(BlueHydra::ConnectTracker.strikes(address)).to eq(0)
      expect(BlueHydra::ConnectTracker.counters.dig(:version, :failed)).to eq(@failed_before)
    end
  end

  it "connect_phase ends on the last device's disconnect" do
    runner.auto_connect_list = { address => { address_type: BlueHydra::Mgmt::LE_PUBLIC, connected: true, event_seq: 0 } }
    phase = background { runner.connect_phase }
    connection_event(:disconnected, 1)
    expect(phase.join(0.5)).not_to be_nil
  end

  # A GATT walk that got no answer kept discovery off for 7 s.
  describe "connect_phase with a link that only a GATT walk holds" do
    let(:hci) { instance_double(BlueHydra::HciCommand) }

    before { runner.hci = hci }

    def connected(yes)
      { address_type: BlueHydra::Mgmt::LE_PUBLIC, connected: yes, event_seq: 0 }
    end

    it "ends when the version is answered" do
      answered = Queue.new
      allow(hci).to receive(:await_version) { answered.pop }
      runner.auto_connect_list = { address => connected(true) }
      phase = background { runner.connect_phase }
      expect(phase.join(0.2)).to be_nil
      answered << true
      expect(phase.join(0.5)).not_to be_nil
      expect(runner.auto_connect_list).to be_empty
    end

    it "goes on while another device is still to connect" do
      allow(hci).to receive(:await_version).and_return(true)
      runner.auto_connect_list = { address => connected(true), "02:00:00:00:00:77" => connected(false) }
      phase = background { runner.connect_phase }
      expect(phase.join(0.3)).to be_nil
    end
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

    it "stores a device's first reading although the parser has read a newer one since" do
      results = []
      runner.chunk_queue    = Queue.new
      runner.cui_name_queue = Queue.new
      runner.cui_status     = {}
      ["LE General Discoverable Mode", "BR/EDR Not Supported"].each do |flag|
        runner.chunk_queue.push([["> HCI Event: LE Meta Event (0x3e) plen 1  2015-12-10 11:31:08.667931\r\n",
                                  "      LE Advertising Report (0x02)\r\n",
                                  "        Address: #{address} (Static)\r\n",
                                  "        Flags: 0x02\r\n", "          #{flag}\r\n",
                                  "last_seen: 1449765068"]])
      end
      runner.start_parser_thread
      within(2) { runner.result_queue.size == 2 }
      results << runner.result_queue.pop until runner.result_queue.empty?
      expect(results.map { |r| r[:le_flags] }).to eq([["LE General Discoverable Mode"], ["BR/EDR Not Supported"]])
    end

    it "reports a device again when its last result was thrown away" do
      runner.chunk_queue    = Queue.new
      runner.cui_name_queue = Queue.new
      runner.cui_status     = {}
      hear = lambda do |flag|
        parsed = runner.chunks_parsed
        runner.chunk_queue.push([["> HCI Event: LE Meta Event (0x3e) plen 1  2015-12-10 11:31:08.667931\r\n",
                                  "      LE Advertising Report (0x02)\r\n",
                                  "        Address: #{address} (Static)\r\n",
                                  "        Flags: 0x02\r\n", "          #{flag}\r\n",
                                  "last_seen: 1449765068"]])
        within(2) { runner.chunks_parsed > parsed && runner.parser_thread.stop? }
        Array.new(runner.result_queue.size) { runner.result_queue.pop[:le_flags] }
      end
      first, second = ["LE General Discoverable Mode"], ["BR/EDR Not Supported"]
      runner.start_parser_thread

      runner.stunned = true
      expect(hear.(first.first)).to eq([])
      runner.stunned = false
      expect(hear.(first.first)).to eq([first])
      expect(hear.(first.first)).to eq([])

      runner.stunned = true
      expect(hear.(second.first)).to eq([])
      runner.stunned = false
      expect(hear.(second.first)).to eq([second])
      expect(hear.(second.first)).to eq([])
    end

    it "has new results thrown away only while more than RESULT_QUEUE_LIMIT wait, until none do" do
      go = Queue.new
      allow(BlueHydra::Device).to receive(:update_or_create_from_result) { go.pop; BlueHydra::Device.new(address: address) }
      allow(runner).to receive(:push_to_queue)
      stub_const("BlueHydra::Runner::PROCESSING_SPEED_WINDOW", 3600)
      stub_const("BlueHydra::Runner::RESULT_QUEUE_LIMIT", 250)
      runner.start_result_thread
      sleep 0.01 until runner.result_thread.stop?
      runner.processing_speed = 4 # a quiet spell just ended

      250.times { |n| runner.result_queue.push(result(n % 200)) }
      go << true
      within(2) { go.empty? && runner.result_queue.size == 248 }
      expect(runner.stunned).to be_falsey

      10.times { |n| runner.result_queue.push(result(n)) }
      go << true
      within(2) { runner.stunned }
      257.times { go << true }
      within(2) { go.empty? && runner.result_queue.empty? }
      expect(runner.stunned).to be(true)
      go << true
      within(2) { !runner.stunned }
    end

    it "drops the kept records after a sweep, which changes the table itself" do
      cleared = Queue.new
      allow_any_instance_of(BlueHydra::DeviceCache).to receive(:clear) { cleared << true }
      allow(BlueHydra::Device).to receive(:mark_old_devices_offline)
      stub_const("BlueHydra::Runner::DEVICE_SWEEP_INTERVAL", 0)
      runner.start_result_thread
      expect(cleared.pop(timeout: 3)).to be(true)
    end

    it "waits until the next job is due, and never less than HOT_LOOP_PAUSE" do
      now = Time.now.to_i
      runner.instance_variable_set(:@processing_timer, now)
      expect(runner.result_wait(now)).to be_between(8, 10)
      expect(runner.result_wait(now - 25)).to be_between(4, 5)
      expect(runner.result_wait(now - 100)).to eq(BlueHydra::Runner::HOT_LOOP_PAUSE)
    end

    it "queues an l2ping once for a classic device in the 7 to 15 minute window" do
      BlueHydra::Device.where(classic_mode: true).delete
      { 6 => {}, 8 => {}, 9 => { status: "offline" }, 10 => { classic_mode: false, le_mode: true }, 16 => {} }
        .each do |minutes, values|
        BlueHydra::Device.new({ address: "02:0E:00:00:00:%02X" % minutes, classic_mode: true, status: "online",
                                last_seen: Time.now.to_i - minutes * 60 }.merge(values)).save
      end
      2.times { runner.ask_database(:sweep) }
      expect(runner.l2ping_queue.size).to eq(1)
      expect(runner.l2ping_queue.pop).to eq(command: :l2ping, address: "02:0E:00:00:00:08")
    end
  end

  describe "#stop" do
    before do
      runner.btmon_thread   = Thread.new {}
      runner.raw_queue      = Queue.new
      runner.chunk_queue    = Queue.new
      runner.cui_name_queue = Queue.new
      runner.mgmt           = nil
      runner.cui_status     = {}
      allow(BlueHydra::StreamBuilder).to receive(:flush_device_sync_counts!)
      allow(BlueHydra).to receive(:no_db).and_return(false)
    end

    it "lets the result thread finish the write it is in, and every queued result" do
      written = []
      allow(BlueHydra::Device).to receive(:update_or_create_from_result) { |result| sleep 0.3; written << result[:n] }
      runner.start_result_thread
      3.times { |n| runner.result_queue.push(gatt_walk: true, n: n) }
      sleep 0.7 # the queue is empty and the last write under way

      started = mono
      runner.stop

      expect(written).to eq([0, 1, 2])
      expect(mono - started).to be < 1
    end

    it "takes what the chunker and parser still hold through to the result thread" do
      written = Queue.new
      device  = BlueHydra::Device.new(address: address, le_mode: false, classic_mode: false)
      allow(BlueHydra::Device).to receive(:update_or_create_from_result) { |result| written << result[:address]; device }
      runner.start_result_thread
      runner.start_parser_thread
      runner.start_chunker_thread
      2.times do |n|
        runner.raw_queue.push(["> HCI Event: Role Change (0x12) plen 8      2015-12-10 11:31:08.667931\r\n",
                               "        Address: 02:00:00:00:02:0#{n} (Apple)\r\n"])
      end

      runner.stop

      # a chunk is only complete when the next one starts, so the second stays
      expect(written.size).to eq(1)
      expect(written.pop).to eq(["02:00:00:00:02:00"])
    end

    it "gives up on a result thread that finishes nothing" do
      stub_const("BlueHydra::Runner::DRAIN_REPORT", 0.05)
      stub_const("BlueHydra::Runner::DRAIN_STALL", 0.2)
      runner.result_thread = Thread.new { sleep }
      started = mono
      runner.stop
      expect(mono - started).to be < 2
      expect(BlueHydra.logger).to have_received(:error).with(/Nothing taken off result_queue/)
    end

    # File mode calls stop with most of the capture still in raw_queue.
    it "does not cut short a stage that is still working its queue off" do
      stub_const("BlueHydra::Runner::DRAIN_REPORT", 0.05)
      stub_const("BlueHydra::Runner::DRAIN_STALL", 0.2)
      taken = 0
      20.times { |n| runner.chunk_queue.push(n) }
      runner.parser_thread = Thread.new do
        while runner.chunk_queue.pop
          sleep 0.04
          taken += 1
        end
      end
      runner.stop
      expect(taken).to eq(20)
      expect(BlueHydra.logger).not_to have_received(:error)
    end
  end

  describe "#watch_thread" do
    let(:ended) { Queue.new }

    before do
      allow(BlueHydra).to receive(:file_api).and_return(false)
      runner.on_thread_end = -> { ended << :ended }
    end

    it "reports a thread that ends, by itself, by an exception or killed" do
      [Thread.new {}, Thread.new { Thread.current.report_on_exception = false; raise "boom" },
       Thread.new { sleep }.tap(&:kill)].each do |thread|
        runner.parser_thread = thread
        runner.watch_thread(:parser_thread)
        expect(ended.pop(timeout: 2)).to eq(:ended)
      end
    end

    it "says nothing about a btmon thread that was replaced" do
      runner.btmon_thread = old = Thread.new { sleep }
      watcher = runner.watch_thread(:btmon_thread)
      runner.btmon_thread = background { sleep }
      old.kill
      watcher.join(2)
      expect(ended).to be_empty
    end
  end

  describe "RSSI history" do
    before do
      runner.instance_variable_set(:@rssi_data_mutex, Mutex.new)
      runner.instance_variable_set(:@rssi_data, {})
    end

    let(:now)    { Time.now.to_i }
    let(:stored) { runner.instance_variable_get(:@rssi_data) }

    it "drops expired readings and addresses as new ones are recorded" do
      runner.record_rssi("A", now - 300, -50)
      runner.record_rssi("B", now - 200, -51)
      runner.record_rssi("B", now - 10, -52)
      runner.record_rssi("C", now, -53)
      expect(stored).to eq("B" => [{ ts: now - 10, dbm: -52 }], "C" => [{ ts: now, dbm: -53 }])
    end

    it "returns only recent readings, whatever was recorded last" do
      stored["A"] = [{ ts: now - 300, dbm: -50 }]
      stored["B"] = [{ ts: now - 300, dbm: -51 }, { ts: now - 5, dbm: -52 }]
      expect(runner.recent_rssi).to eq("B" => [{ ts: now - 5, dbm: -52 }])
      expect(stored.keys).to eq(["B"])
    end
  end
end
