require 'spec_helper'

# The Runner's side of GATT scanning: building the GattScanner, handing
# auto-connected Links to it off the Mgmt reader thread through the callback
# it installs (with the Auto_Connect_Mirror behind it), deferring controller
# resets for Walks in flight, stopping it at shutdown, counting conn_limit,
# routing Walk results on the Result_Thread and feeding Walk Device Names to
# the CUI table from the Parser_Thread. Driven without btmon or a controller,
# the way spec/ai_spec.rb drives process_connection_events and the result
# thread: Runner.new, assign the collaborators, call the method.
# The real GattScanner is used where the Reset_Deferral's timing is what is
# asserted, with a latch walker standing in for GattWalker so no socket is
# opened (Requirement 16.1); everywhere else the scanner is a double. The
# handoff examples use a real Mgmt with no socket, so the reader path runs as
# shipped from dispatch_event.
module RunnerGattHarness
  def self.mono
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # GattWalker's stand-in inside a real GattScanner. Built by the scanner on
  # the Walk thread with GattWalker.new's keywords; run blocks until the
  # example releases it with an outcome. close_bearer before the Walk has
  # ended releases it as disconnected, the way closing a real bearer wakes a
  # Walk blocked in its read with IOError, so GattScanner#shutdown ends it.
  class LatchWalker
    attr_reader :keywords

    def initialize(**keywords)
      @keywords = keywords
      @latch    = Queue.new
      @mutex    = Mutex.new
      @changed  = ConditionVariable.new
      @running  = false
      @finished = false
    end

    def address
      @keywords[:address]
    end

    def run
      @mutex.synchronize do
        @running = true
        @changed.broadcast
      end
      @latch.pop.call
    ensure
      @mutex.synchronize { @finished = true }
    end

    def close_bearer
      finished = @mutex.synchronize { @finished }
      release(:disconnected) unless finished
    end

    def release(outcome)
      @latch.push(-> { report(outcome) })
    end

    def finished?
      @mutex.synchronize { @finished }
    end

    def await_run(timeout = 2)
      deadline = RunnerGattHarness.mono + timeout
      @mutex.synchronize do
        until @running
          remaining = deadline - RunnerGattHarness.mono
          raise "the Walk thread for #{address} did not enter run within #{timeout} s" if remaining <= 0

          @changed.wait(@mutex, remaining)
        end
      end
    end

    private

    # A WalkReport for a Walk that learnt nothing, on the real monotonic clock
    # the scanner under test runs on.
    def report(outcome)
      now = RunnerGattHarness.mono
      BlueHydra::GattWalker::WalkReport.new(
        address: address, outcome: outcome, resumed: false, started_at: now, ended_at: now,
        mtu: BlueHydra::GattWalker::DEFAULT_MTU, requests_sent: 0, services: [], characteristics: [],
        identity: {}, database_hash: nil, hash_changed: false, state: nil,
        outstanding: { procedures: [], reads: [] }, handoff_lag: nil
      )
    end
  end

  # The walker_class seam: GattWalker.new's keyword interface, keeping every
  # walker built so the example can release it.
  class LatchWalkers
    def initialize
      @mutex   = Mutex.new
      @changed = ConditionVariable.new
      @built   = []
    end

    def new(**keywords)
      walker = LatchWalker.new(**keywords)
      @mutex.synchronize do
        @built << walker
        @changed.broadcast
      end
      walker
    end

    def built
      @mutex.synchronize { @built.dup }
    end

    def await_built(count, timeout: 2)
      deadline = RunnerGattHarness.mono + timeout
      @mutex.synchronize do
        while @built.size < count
          remaining = deadline - RunnerGattHarness.mono
          raise "#{@built.size} walker(s) built within #{timeout} s, wanted #{count}" if remaining <= 0

          @changed.wait(@mutex, remaining)
        end
        @built[count - 1]
      end
    end
  end

  # The Mgmt seen by hci_reset and stop: records every call with the real
  # monotonic time it was made, answers the allowed ones with STATUS_SUCCESS
  # and raises on anything else, so a Stop Discovery or any other command
  # slipped in around the reset fails the example on the spot as well as
  # showing in the call list (Requirement 3.10).
  class RecordingMgmt
    attr_reader :calls

    def initialize(*allowed)
      @allowed = allowed
      @mutex   = Mutex.new
      @calls   = []
    end

    def method_missing(name, *args)
      @mutex.synchronize { @calls << [name, *args, RunnerGattHarness.mono] }
      return BlueHydra::Mgmt::STATUS_SUCCESS if @allowed.include?(name)

      raise "mgmt.#{name}#{args.inspect} must not be issued here"
    end

    def respond_to_missing?(_name, _include_private = false)
      true
    end

    # The calls without their timestamps.
    def commands
      @mutex.synchronize { @calls.map { |call| call[0..-2] } }
    end

    def time_of(*command)
      @mutex.synchronize { @calls.find { |call| call[0..-2] == command }&.last }
    end
  end

  # What Runner#stop kills and joins. join returning reads as a thread that has
  # exited, which ends the result-queue drain at once.
  class FakeThread
    def initialize(name, order)
      @name  = name
      @order = order
    end

    def kill
      @order << [@name, :kill]
      self
    end

    def join(_timeout = nil)
      @order << [@name, :join]
      self
    end

    def status
      nil
    end

    def alive?
      false
    end
  end
end

describe "BlueHydra::Runner GATT integration" do
  let(:le_public)    { BlueHydra::Mgmt::LE_PUBLIC }
  let(:le_random)    { BlueHydra::Mgmt::LE_RANDOM }
  let(:success)      { BlueHydra::Mgmt::STATUS_SUCCESS }
  let(:tracker)      { BlueHydra::CliUserInterfaceTracker }
  let(:zero)         { BlueHydra::GattScanner::ZERO_COUNTERS }
  let(:runner)       { BlueHydra::Runner.new }
  let(:walkers)      { RunnerGattHarness::LatchWalkers.new }
  let(:walk_results) { Queue.new }

  def mono
    RunnerGattHarness.mono
  end

  before do
    @saved_config = BlueHydra.config.dup
    BlueHydra::GattTracker.reset!

    @log_mutex = Mutex.new
    @log       = {}
    %i[debug info warn error fatal].each do |level|
      allow(BlueHydra.logger).to receive(level) do |message|
        @log_mutex.synchronize { (@log[level] ||= []) << message }
      end
    end
  end

  after do
    BlueHydra.config.replace(@saved_config)
    BlueHydra::GattTracker.reset!
  end

  def logs(level)
    @log_mutex.synchronize { (@log[level] || []).dup }
  end

  def gatt_logs(level)
    logs(level).grep(/\Agatt/)
  end

  def wait_until(what, timeout: 2)
    deadline = mono + timeout
    until yield
      raise "timed out after #{timeout} s waiting for #{what}" if mono > deadline

      sleep 0.005
    end
  end

  # A real GattScanner on the real monotonic clock, walking with latch
  # walkers, pushing to its own queue (not the Runner's).
  def real_scanner(**overrides)
    BlueHydra::GattScanner.new(
      hci_index: 0, result_queue: walk_results, link_up: ->(_address) { nil },
      walk_parallel: 2, walk_timeout: 10, read_all: true, info_scan_rate: 300,
      tracker: BlueHydra::GattTracker, walker_class: walkers,
      clock: BlueHydra::GattWalker::MONOTONIC, **overrides
    )
  end

  # A handoff that starts a Walk; returns its walker once the Walk thread is
  # blocked in run.
  def start_walk(scanner, address, type = le_public)
    seen = walkers.built.size
    expect(scanner.handoff(address, type, source: :auto)).to eq(:attempted)
    walker = walkers.await_built(seen + 1)
    walker.await_run
    walker
  end

  # Cleanup: end every Walk still blocked and wait for the scanner to count it.
  def end_walks(scanner)
    walkers.built.each { |walker| walker.release(:disconnected) unless walker.finished? }
    wait_until("every Walk to finish") { scanner.in_flight.zero? }
  end

  # A Walk result as GattScanner#finish_walk pushes it, learning nothing.
  def walk_result(address, outcome)
    {
      gatt_walk: true, address: address, outcome: outcome, resumed: false, ended_at: Time.now.to_i,
      database_hash: nil, hash_changed: false, service_uuids: [], characteristics: [], identity: {},
      outstanding: { procedures: [], reads: [] }
    }
  end

  # A parser result for an LE advertisement carrying a complete name.
  def advertisement(address)
    {
      address: [address], name: ["RunnerGattDevice"], last_seen: [Time.now.to_i],
      le_mode: [true], le_address_type: ["Random"], le_connectable: [true]
    }
  end

  #############################################################################
  # The Auto_Connect_Path handoff (Requirement 2): the callback the Runner
  # installs on the Mgmt reader, the Auto_Connect_Mirror it consults, and the
  # discovery pass over connection_events that no longer hands off.
  #
  # The Mgmt is real, with no socket (it opens lazily, and nothing here issues
  # a command): dispatch_event only reads its params, so a Device Connected
  # takes the shipped reader path - record_link_state, the connection_events
  # push, then the callback - on a thread standing in for the reader. The two
  # commands the Runner's list mutators issue, Add Device and Remove Device,
  # are stubbed, there being no kernel.
  #############################################################################
  describe "the Auto_Connect_Path handoff" do
    let(:tracked_random) { "AA:BB:CC:DD:EE:A1" }
    let(:tracked_public) { "AA:BB:CC:DD:EE:A2" }
    let(:untracked)      { "AA:BB:CC:DD:EE:A3" } # an identity address this cycle never Add Device'd
    let(:direct_link)    { "7A:BB:CC:DD:EE:A3" } # a private address: a Link the Direct_Connect_Path raised
    let(:classic)        { "02:00:15:00:00:42" } # a BR/EDR Device Connected
    let(:addresses)      { [tracked_random, tracked_public, untracked, direct_link, classic] }
    let(:mgmt)           { BlueHydra::Mgmt.new(0) }
    let(:scanner)        { instance_double(BlueHydra::GattScanner) }
    # One entry per GattScanner#handoff, recording how the Runner looked from
    # the calling thread at that instant: which thread, the real monotonic
    # time, how many events connection_events held (the one being dispatched
    # is already among them) and whether the discovery pass had marked the
    # entry connected yet. Appended on the reader thread, read after it is
    # joined.
    let(:handoffs)       { [] }

    before do
      allow(mgmt).to receive(:add_device).and_return(success)
      allow(mgmt).to receive(:remove_device).and_return(success)
      allow(scanner).to receive(:handoff) do |address, address_type, source:|
        handoffs << {
          address: address, address_type: address_type, source: source,
          thread: Thread.current, at: mono, queued: mgmt.connection_events.size,
          connected: runner.auto_connect_list.dig(address, :connected)
        }
        :attempted
      end
      runner.mgmt              = mgmt
      runner.gatt_scanner      = scanner
      runner.auto_connect_list = {}
      runner.send(:install_gatt_handoff)
    end

    after do
      mgmt.close rescue nil
      addresses.each { |a| BlueHydra::ConnectTracker.forget(a) }
    end

    # The parameters of a mgmt connection-lifecycle event: mgmt_addr_info
    # (address, type), then zero bytes standing in for the rest of the body -
    # flags and eir_len for Device Connected (no EIR), reason or status for
    # Disconnected and Connect Failed. dispatch_event decodes the address and its
    # type.
    def event_params(address, address_type)
      BlueHydra::Mgmt.pack_address(address) + [address_type, 0, 0].pack("CVv")
    end

    def connection_event(address, address_type, event = BlueHydra::Mgmt::EV_DEVICE_CONNECTED)
      mgmt.send(:dispatch_event, event, event_params(address, address_type), 0)
    end

    # Run the block as the Mgmt reader thread runs dispatch_event: on a thread
    # of its own. Joined before returning, so the assertions that follow see
    # everything the dispatch did; a dispatch that raised fails the example
    # here, as it would end the real reader. Returns the thread.
    def on_reader_thread
      thread = Thread.new { yield }
      raise "the fake reader thread did not finish dispatching within 2 s" unless thread.join(2)
      thread
    end

    def handed_off
      handoffs.map { |h| h.values_at(:address, :address_type, :source) }
    end

    # A copy of the Auto_Connect_Mirror, taken the way the callback reads it.
    def mirror
      runner.instance_variable_get(:@auto_connect_mirror_mutex).synchronize do
        runner.instance_variable_get(:@auto_connect_mirror).dup
      end
    end

    it "hands off on the reader thread as the Device Connected is read, with the address type recorded at " \
       "Add Device and tagged :auto, before process_connection_events has run (2.1)" do
      runner.add_to_auto_connect(tracked_random, "Random")
      runner.add_to_auto_connect(tracked_public, "Public")
      connected_before = tracker.auto_connect_connected_count

      reader = on_reader_thread do
        connection_event(tracked_random, le_random)
        connection_event(tracked_public, le_public)
      end

      expect(handed_off).to eq([[tracked_random, le_random, :auto], [tracked_public, le_public, :auto]])
      expect(handoffs.map { |h| h[:thread] }).to all(equal(reader))
      # Each handoff saw its own event already queued and nothing drained: the
      # discovery thread has not had the pass that marks the entry connected.
      expect(handoffs.map { |h| h[:queued] }).to eq([1, 2])
      expect(handoffs.map { |h| h[:connected] }).to eq([false, false])
      expect(mgmt.connection_events.size).to eq(2)
      expect(runner.auto_connect_list.transform_values { |e| e[:connected] })
        .to eq(tracked_random => false, tracked_public => false)
      expect(tracker.auto_connect_connected_count - connected_before).to eq(0)
      expect(logs(:error)).to be_empty
    end

    it "hands off within 50 ms of the read while the discovery thread is blocked inside a mgmt Add Device " \
       "for another address (2.10)" do
      runner.add_to_auto_connect(tracked_random, "Random")

      entered = Queue.new # add_device reports it has been entered...
      latch   = Queue.new # ...and blocks here until the example releases it
      allow(mgmt).to receive(:add_device).with(tracked_public, le_public) do
        entered << true
        latch.pop
        success
      end
      discovery = Thread.new { runner.add_to_auto_connect(tracked_public, "Public") }
      begin
        entered.pop # the discovery thread is now inside add_device

        read_at = nil
        on_reader_thread do
          read_at = mono
          connection_event(tracked_random, le_random)
        end

        expect(handed_off).to eq([[tracked_random, le_random, :auto]])
        expect(handoffs.first[:at] - read_at).to be < 0.05
        # and the Add Device was still blocked when it happened: nothing the
        # reader did waited on the discovery thread or its command
        expect(discovery).to be_alive
        expect(latch).to be_empty
        expect(mirror).to eq(tracked_random => le_random)
      ensure
        latch << true
        discovery.join(2)
      end

      # released, the add completes and the mirror follows
      expect(discovery).not_to be_alive
      expect(mirror).to eq(tracked_random => le_random, tracked_public => le_public)
      expect(runner.auto_connect_list.keys).to contain_exactly(tracked_random, tracked_public)
    end

    it "makes no handoff for an address not in the mirror - untracked, a Direct_Connect_Path Link, BR/EDR - " \
       "while every event still reaches connection_events and the tracked Link read among them is handed " \
       "off (2.6, 2.7)" do
      runner.add_to_auto_connect(tracked_random, "Random")

      on_reader_thread do
        connection_event(untracked, le_public)
        connection_event(direct_link, le_random)
        connection_event(classic, BlueHydra::Mgmt::ADDR_TYPE_BREDR)
        connection_event(tracked_random, le_random)
      end

      expect(handed_off).to eq([[tracked_random, le_random, :auto]])
      expect(mgmt.connection_events.size).to eq(4)
      # the reader's own bookkeeping is untouched by the decision; a BR/EDR link
      # is not an LE Link and never enters it
      expect([untracked, direct_link, tracked_random].map { |a| mgmt.link_up?(a) }).to all(be_a(Float))
      expect(mgmt.link_up?(classic)).to be_nil
      expect(logs(:error)).to be_empty
    end

    it "makes no handoff for a Disconnected or a Connect Failed of a tracked address, and the discovery pass " \
       "that removes the entry takes the mirror entry with it" do
      runner.add_to_auto_connect(tracked_random, "Random")
      runner.add_to_auto_connect(tracked_public, "Public")

      on_reader_thread do
        connection_event(tracked_random, le_random, BlueHydra::Mgmt::EV_DEVICE_DISCONNECTED)
        connection_event(tracked_public, le_public, BlueHydra::Mgmt::EV_CONNECT_FAILED)
      end
      expect(handoffs).to be_empty
      expect(mirror).to eq(tracked_random => le_random, tracked_public => le_public)

      runner.process_connection_events

      expect(handoffs).to be_empty
      expect(runner.auto_connect_list).to be_empty
      expect(mirror).to be_empty
      expect(mgmt).to have_received(:remove_device).with(tracked_random, le_random).once
      expect(mgmt).to have_received(:remove_device).with(tracked_public, le_public).once
    end

    it "logs a scanner that raises at error level, keeps the reader dispatching and the event queued, and " \
       "the discovery pass still marks connected and counts it (2.8)" do
      runner.add_to_auto_connect(tracked_random, "Random")
      runner.add_to_auto_connect(tracked_public, "Public")
      allow(scanner).to receive(:handoff).with(tracked_random, le_random, source: :auto).and_raise(RuntimeError, "boom")
      connected_before = tracker.auto_connect_connected_count

      reader = on_reader_thread do
        connection_event(tracked_random, le_random)
        connection_event(tracked_public, le_public)
      end

      expect(reader.status).to be(false) # ended normally, not by the exception
      # the Runner's own rescue, so Mgmt's backstop line never appears
      expect(logs(:error)).to eq(["gatt: handoff for #{tracked_random} raised RuntimeError: boom"])
      expect(handed_off).to eq([[tracked_public, le_public, :auto]])
      expect(mgmt.connection_events.size).to eq(2)
      expect(mgmt.link_up?(tracked_random)).to be_a(Float)

      runner.process_connection_events

      expect(tracker.auto_connect_connected_count - connected_before).to eq(2)
      expect(runner.auto_connect_list.transform_values { |e| e[:connected] })
        .to eq(tracked_random => true, tracked_public => true)
      expect(logs(:error).size).to eq(1)
    end

    it "process_connection_events marks the entry connected, counts it, and makes " \
       "no handoff of its own: one Device Connected is one GattScanner#handoff (2.11)" do
      runner.add_to_auto_connect(tracked_random, "Random")
      connected_before = tracker.auto_connect_connected_count

      on_reader_thread { connection_event(tracked_random, le_random) }

      expect(handed_off).to eq([[tracked_random, le_random, :auto]])
      # the discovery-pass effects have not happened yet
      expect(runner.auto_connect_list[tracked_random][:connected]).to be(false)
      expect(tracker.auto_connect_connected_count - connected_before).to eq(0)

      runner.process_connection_events

      expect(scanner).to have_received(:handoff).once
      expect(runner.auto_connect_list[tracked_random][:connected]).to be(true)
      expect(tracker.auto_connect_connected_count - connected_before).to eq(1)
      expect(mgmt.connection_events).to be_empty
      # connected keeps the entry pending, as before the feature
      expect(runner.auto_connect_list.keys).to eq([tracked_random])
    end

    # Seen against emulated peers: the power cycle before a classic info scan
    # made the kernel send Connect Failed for the BR/EDR link hcitool had used
    # to a dual-mode peer, and the scan phase applied it to that peer's LE entry
    # added 3 s later: counted failed, struck and removed.
    it "applies no BR/EDR event to an LE entry with the same address" do
      runner.add_to_auto_connect(tracked_public, "Public")
      failed_before = tracker.auto_connect_failed_count

      on_reader_thread do
        connection_event(tracked_public, BlueHydra::Mgmt::ADDR_TYPE_BREDR, BlueHydra::Mgmt::EV_DEVICE_CONNECTED)
        connection_event(tracked_public, BlueHydra::Mgmt::ADDR_TYPE_BREDR, BlueHydra::Mgmt::EV_CONNECT_FAILED)
      end
      runner.process_connection_events

      expect(runner.auto_connect_list.fetch(tracked_public)[:connected]).to be(false)
      expect(tracker.auto_connect_failed_count - failed_before).to eq(0)
      expect(BlueHydra::ConnectTracker.strikes(tracked_public)).to eq(0)
      expect(mgmt).not_to have_received(:remove_device)
      expect(mgmt.connection_events).to be_empty
    end

    it "applies no event queued before the entry was added, and every event after it" do
      on_reader_thread { connection_event(tracked_public, le_public, BlueHydra::Mgmt::EV_CONNECT_FAILED) }
      runner.add_to_auto_connect(tracked_public, "Public")
      failed_before = tracker.auto_connect_failed_count

      runner.process_connection_events

      expect(runner.auto_connect_list).to have_key(tracked_public)
      expect(tracker.auto_connect_failed_count - failed_before).to eq(0)

      on_reader_thread { connection_event(tracked_public, le_public, BlueHydra::Mgmt::EV_CONNECT_FAILED) }
      runner.process_connection_events

      expect(runner.auto_connect_list).to be_empty
      expect(tracker.auto_connect_failed_count - failed_before).to eq(1)
    end

    # The reader dispatches the entry's Device Connected as soon as the kernel
    # sends it, which can be before the discovery thread wakes from Add
    # Device's reply.
    it "applies an entry's own event that the reader queued before Add Device returned" do
      allow(mgmt).to receive(:add_device) do |address, _type|
        on_reader_thread { connection_event(address, le_public) }
        success
      end

      runner.add_to_auto_connect(tracked_public, "Public")
      runner.process_connection_events

      expect(runner.auto_connect_list.fetch(tracked_public)[:connected]).to be(true)
    end

    it "process_connection_events hands off nothing even for a :connected event no reader callback preceded " \
       "(2.11)" do
      runner.add_to_auto_connect(tracked_random, "Random")
      mgmt.connection_events << { type: :connected, address: tracked_random, address_type: le_random, seq: 1 }

      runner.process_connection_events

      expect(scanner).not_to have_received(:handoff)
      expect(runner.auto_connect_list[tracked_random][:connected]).to be(true)
      expect(logs(:error)).to be_empty
    end

    it "keeps the mirror at exactly auto_connect_list's addresses and types: written on Add Device success " \
       "only, dropped by remove_from_auto_connect, emptied by clear_auto_connect (2.12)" do
      allow(mgmt).to receive(:add_device).with(untracked, le_public).and_return(BlueHydra::Mgmt::STATUS_REJECTED)

      runner.add_to_auto_connect(tracked_random, "Random")
      runner.add_to_auto_connect(tracked_public, "Public")
      runner.add_to_auto_connect(untracked, "Public") # refused by the kernel: no entry in either
      expect(runner.auto_connect_list.transform_values { |e| e[:address_type] })
        .to eq(tracked_random => le_random, tracked_public => le_public)
      expect(mirror).to eq(tracked_random => le_random, tracked_public => le_public)
      expect(logs(:error)).to eq(["mgmt add device failed for #{untracked} (status 0x0b (REJECTED))"])

      runner.remove_from_auto_connect(tracked_random)
      expect(mirror).to eq(tracked_public => le_public)
      # and the reader stops handing it off at once
      on_reader_thread do
        connection_event(tracked_random, le_random)
        connection_event(tracked_public, le_public)
      end
      expect(handed_off).to eq([[tracked_public, le_public, :auto]])

      runner.process_connection_events # marks tracked_public connected, so clear counts no timeout
      runner.clear_auto_connect
      expect(runner.auto_connect_list).to be_empty
      expect(mirror).to be_empty
      on_reader_thread { connection_event(tracked_public, le_public) }
      expect(handed_off).to eq([[tracked_public, le_public, :auto]]) # unchanged
      expect(mgmt).to have_received(:remove_device).with(tracked_random, le_random).once
      expect(mgmt).to have_received(:remove_device).with(tracked_public, le_public).once
    end

    it "with no scanner (gatt_scan false) the reader queues the event and the discovery pass counts " \
       "connected, with nothing logged (1.3)" do
      BlueHydra.config["gatt_scan"] = false
      runner.gatt_scanner = nil
      mgmt.on_device_connected = nil     # undo the outer before's install, then
      runner.send(:install_gatt_handoff) # install with no scanner: sets nothing (2.13)
      expect(mgmt.on_device_connected).to be_nil
      runner.add_to_auto_connect(tracked_random, "Random")
      connected_before = tracker.auto_connect_connected_count

      on_reader_thread { connection_event(tracked_random, le_random) }
      expect(mgmt.connection_events.size).to eq(1)

      runner.process_connection_events

      expect(handoffs).to be_empty
      expect(tracker.auto_connect_connected_count - connected_before).to eq(1)
      expect(runner.auto_connect_list[tracked_random][:connected]).to be(true)
      expect(logs(:error)).to be_empty
      expect(logs(:warn)).to be_empty
    end

    # The Walk end line's handoff_lag_ms field (Requirement 13.6), which the
    # scanner renders from the WalkReport's handoff_lag whichever thread made
    # the handoff, is asserted in spec/gatt_scanner_spec.rb ("logs one debug
    # line per Walk with the Requirement 13.6 fields"), with both a measured
    # lag and the "-" of a Walk without one. Not repeated here.
  end

  #############################################################################
  # start_discovery_thread: building the scanner (Requirements 1.2, 1.3, 1.7)
  #############################################################################
  describe "#start_discovery_thread scanner construction" do
    # A real Mgmt, never opened (the first command it is asked for raises,
    # below), so what install_gatt_handoff set on it - or did not - can be read
    # back and exercised.
    let(:mgmt) { BlueHydra::Mgmt.new(0) }
    let(:hci)  { instance_double(BlueHydra::HciCommand, start: nil, controller_restored: nil) }
    let(:le_connect) { instance_double(BlueHydra::LeConnect) }
    let(:le_connect_calls) { [] }
    let(:tracked) { "AA:BB:CC:DD:EE:02" }

    before do
      runner.result_queue   = Queue.new
      runner.cui_name_queue = Queue.new
      allow(BlueHydra::Mgmt).to receive(:new).and_return(mgmt)
      allow(BlueHydra::HciCommand).to receive(:new).and_return(hci)
      allow(BlueHydra::L2Ping).to receive(:new).and_return(instance_double(BlueHydra::L2Ping))
      allow(BlueHydra::LeConnect).to receive(:new) do |*args, **keywords|
        le_connect_calls << [args, keywords]
        le_connect
      end
      allow(BlueHydra::GattScanner).to receive(:new).and_call_original
      # End the thread right after the collaborators are built: the first mgmt
      # command raises, the thread's outer rescue logs it and sends an event.
      allow(mgmt).to receive(:ensure_transports_enabled).and_raise(RuntimeError, "harness: stop here")
      allow(mgmt).to receive(:add_device).and_return(success)
      allow(BlueHydra).to receive(:send_event)
    end

    after do
      mgmt.close rescue nil
      BlueHydra::ConnectTracker.forget(tracked)
    end

    def device_connected(address, address_type)
      BlueHydra::Mgmt.pack_address(address) + [address_type, 0, 0].pack("CVv")
    end

    def run_discovery_thread
      runner.start_discovery_thread
      expect(runner.discovery_thread.join(5)).not_to be_nil
      expect(logs(:error).first).to eq("Discovery thread harness: stop here")
      expect(BlueHydra).to have_received(:send_event)
        .with('blue_hydra', hash_including(key: 'blue_hydra_discovery_thread_error'))
    end

    it "builds a GattScanner on the controller index and the Runner's result_queue, whose link_up asks " \
       "the Runner's current mgmt, and gives it to LeConnect (1.2); in daemon mode without the file API " \
       "(spec_helper's flags, the CUI inactive) the scanner gets cui_name_queue nil (13.13)" do
      allow(mgmt).to receive(:link_up?).with("AA:BB:CC:DD:EE:01").and_return(42.5)
      expect(BlueHydra.daemon_mode).to be(true)
      expect(BlueHydra.file_api).to be(false)

      run_discovery_thread

      scanner = runner.gatt_scanner
      expect(scanner).to be_a(BlueHydra::GattScanner)
      expect(BlueHydra::GattScanner).to have_received(:new)
        .with(hci_index: runner.mgmt_index, result_queue: runner.result_queue, cui_name_queue: nil,
              link_up: kind_of(Proc), local_identity: kind_of(Proc)).once
      expect(scanner.instance_variable_get(:@hci_index)).to eq(runner.mgmt_index)
      expect(scanner.instance_variable_get(:@result_queue)).to equal(runner.result_queue)
      expect(scanner.instance_variable_get(:@cui_name_queue)).to be_nil
      expect(runner.cui_name_queue).to be_a(Queue) # the Runner's own queue exists regardless

      link_up = scanner.instance_variable_get(:@link_up)
      expect(link_up.call("AA:BB:CC:DD:EE:01")).to eq(42.5)
      expect(mgmt).to have_received(:link_up?).with("AA:BB:CC:DD:EE:01").once

      # The Auto_Connect_Path callback is installed on this mgmt (2.1, 2.13)
      # and is the Runner's: a mirrored address reaches this scanner's handoff
      # with its Add Device type. (Stubbed: the real handoff would start a Walk
      # thread against a socket.)
      callback = mgmt.on_device_connected
      expect(callback).to be_a(Proc)
      allow(scanner).to receive(:handoff).and_return(:attempted)
      runner.auto_connect_list = {}
      runner.add_to_auto_connect(tracked, "Public")
      callback.call(tracked)
      expect(scanner).to have_received(:handoff).with(tracked, le_public, source: :auto).once

      # routed through the accessor, so it follows whatever mgmt the runner holds
      replacement = instance_double(BlueHydra::Mgmt, link_up?: nil)
      runner.mgmt = replacement
      expect(link_up.call("AA:BB:CC:DD:EE:01")).to be_nil
      expect(replacement).to have_received(:link_up?).with("AA:BB:CC:DD:EE:01").once

      expect(le_connect_calls).to match([[[runner.mgmt_index],
                                          { connect_timeout: BlueHydra::Runner::L2CAP_CONNECT_TIMEOUT,
                                            version_read: kind_of(Proc),
                                            gatt_scanner: scanner, local_identity: kind_of(Proc) }]])

      # both bind to whatever identity the Runner resolved last
      runner.adapter.instance_variable_set(:@le_identity, ["C0:00:00:00:00:07", BlueHydra::Mgmt::LE_RANDOM].freeze)
      expect(scanner.instance_variable_get(:@local_identity).call).to eq(["C0:00:00:00:00:07", BlueHydra::Mgmt::LE_RANDOM])
      expect(le_connect_calls[0][1][:local_identity].call).to eq(["C0:00:00:00:00:07", BlueHydra::Mgmt::LE_RANDOM])
      expect(runner.le_connect).to be(le_connect)
      expect(scanner.counters).to eq(zero)
    end

    it "gives the scanner the Runner's cui_name_queue when not in daemon mode (the CUI active, 13.13)" do
      allow(BlueHydra).to receive(:daemon_mode).and_return(false)
      allow(BlueHydra).to receive(:file_api).and_return(false)

      run_discovery_thread

      expect(BlueHydra::GattScanner).to have_received(:new)
        .with(hash_including(cui_name_queue: runner.cui_name_queue)).once
      expect(runner.gatt_scanner.instance_variable_get(:@cui_name_queue)).to equal(runner.cui_name_queue)
    end

    it "gives the scanner the Runner's cui_name_queue in daemon mode with the file API on, the same guard " \
       "as the parser thread's update_cui_status (13.13)" do
      allow(BlueHydra).to receive(:daemon_mode).and_return(true)
      allow(BlueHydra).to receive(:file_api).and_return(true)

      run_discovery_thread

      expect(BlueHydra::GattScanner).to have_received(:new)
        .with(hash_including(cui_name_queue: runner.cui_name_queue)).once
      expect(runner.gatt_scanner.instance_variable_get(:@cui_name_queue)).to equal(runner.cui_name_queue)
    end

    it "builds no scanner with gatt_scan false: LeConnect gets nil, the CUI's GATT counters are the zero " \
       "set, no Device Connected callback is installed and a connected Link puts nothing on result_queue " \
       "(1.3, 1.7, 2.13, 13.10)" do
      BlueHydra.config["gatt_scan"] = false

      run_discovery_thread

      expect(BlueHydra::GattScanner).not_to have_received(:new)
      expect(runner.gatt_scanner).to be_nil
      expect(le_connect_calls).to match([[[runner.mgmt_index],
                                          { connect_timeout: BlueHydra::Runner::L2CAP_CONNECT_TIMEOUT,
                                            version_read: kind_of(Proc),
                                            gatt_scanner: nil, local_identity: kind_of(Proc) }]])
      expect(mgmt.on_device_connected).to be_nil

      # what CliUserInterface#render_cui reads for the GATT line
      cui_scanner  = runner.respond_to?(:gatt_scanner) && runner.gatt_scanner
      cui_counters = cui_scanner ? cui_scanner.counters : BlueHydra::GattScanner::ZERO_COUNTERS
      expect(cui_counters).to eq(zero)
      expect(cui_counters.values).to all(eq(0))

      # The Auto_Connect_Path end to end on the discovery thread's own mgmt: a
      # Device Connected for a tracked address takes the pre-feature reader
      # path (Link recorded, event queued, nothing else) and the discovery pass
      # marks it connected with nothing for the result thread.
      runner.auto_connect_list = {}
      allow(mgmt).to receive(:remove_device).and_return(BlueHydra::Mgmt::STATUS_SUCCESS)
      runner.add_to_auto_connect(tracked, "Public")
      mgmt.send(:dispatch_event, BlueHydra::Mgmt::EV_DEVICE_CONNECTED, device_connected(tracked, le_public), 0)
      expect(mgmt.link_up?(tracked)).to be_a(Float)
      expect(mgmt.connection_events.size).to eq(1)

      runner.process_connection_events

      expect(runner.auto_connect_list[tracked][:connected]).to be(true)
      expect(mgmt).to have_received(:remove_device).with(tracked, le_public).once
      expect(runner.result_queue).to be_empty
      expect(gatt_logs(:error)).to be_empty
    end

    it "builds the discovery thread's Mgmt so it waits for an absent controller to come back" do
      run_discovery_thread

      expect(BlueHydra::Mgmt).to have_received(:new)
        .with(0, socket: nil, wait_for_controller: true, address: BlueHydra::LOCAL_ADAPTER_ADDRESS, identify: kind_of(Proc))
    end

    it "gives the Mgmt the socket opened before btmon started" do
      socket = instance_double(Socket)
      allow(BlueHydra::Mgmt).to receive(:open_socket).and_return(socket)
      runner.open_mgmt_socket
      run_discovery_thread
      expect(BlueHydra::Mgmt).to have_received(:new).with(0, a_hash_including(socket: socket))
    end

    it "leaves opening the mgmt socket to the discovery thread when it fails before btmon starts" do
      allow(BlueHydra::Mgmt).to receive(:open_socket).and_raise(Errno::EPERM)
      expect { runner.open_mgmt_socket }.not_to raise_error
      run_discovery_thread
      expect(BlueHydra::Mgmt).to have_received(:new).with(0, a_hash_including(socket: nil))
    end

    # A controller with no address has no identity until a power-on sets its
    # static address, and the first cycle's hci_reset comes later.
    it "powers the controller on before resolving the LE identity at startup" do
      order = []
      allow(mgmt).to receive(:ensure_transports_enabled)
      allow(mgmt).to receive(:configure_no_pairing)
      allow(runner.adapter).to receive(:power_on) { order << :power }
      allow(runner).to receive(:refresh_le_identity) { order << :identity; raise "harness: stop here" }

      runner.start_discovery_thread
      runner.discovery_thread.join(5)

      expect(order).to eq([:power, :identity])
    end

    it "has the Mgmt follow a restored controller through follow_controller" do
      allow(runner).to receive(:follow_controller)
      run_discovery_thread

      mgmt.on_controller_restored.call(1)

      expect(runner).to have_received(:follow_controller).with(1, runner.adapter)
      expect(hci).to have_received(:controller_restored)
    end

    it "wakes the scan and connect phases for a restore and for a connection event" do
      allow(runner).to receive(:follow_controller)
      run_discovery_thread
      wake = runner.instance_variable_get(:@discovery_wake)

      expect { mgmt.on_controller_restored.call(0) }.to change(wake, :count).by(1)
      expect { mgmt.on_connection_event.call }.to change(wake, :count).by(1)
    end
  end

  #############################################################################
  # The LE identity LeConnect and the bearer bind to (TODO item 26), and
  # following a controller that came back under another index (item 20)
  #############################################################################
  describe "#refresh_le_identity" do
    let(:static) { BlueHydra::Mgmt::SETTING_STATIC_ADDRESS | BlueHydra::Mgmt::SETTING_POWERED }
    let(:mgmt) do
      instance_double(BlueHydra::Mgmt, controller_generation: 0, index: 0, controller_indexes: [0],
                                       read_settings: [0, BlueHydra::Mgmt::SETTING_POWERED],
                                       assigned_static_address: nil)
    end
    let(:no_debugfs) do
      BlueHydra::LocalIdentity::Identity.new(address: nil, type: nil, source: :unknown,
                                             detail: "/sys/kernel/debug/bluetooth/hci0/identity: No such file")
    end

    before do
      runner.mgmt = mgmt
      allow(BlueHydra).to receive(:send_event)
      allow(BlueHydra::LocalIdentity).to receive(:from_debugfs).and_return(no_debugfs)
      allow(BlueHydra::LocalIdentity).to receive(:probe).and_return(["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM])
    end

    it "binds to the public address when the static address is not the identity, and says so once" do
      2.times { runner.refresh_le_identity }

      expect(runner.le_identity).to eq([BlueHydra::LOCAL_ADAPTER_ADDRESS, BlueHydra::Mgmt::LE_PUBLIC])
      expect(BlueHydra::LocalIdentity).not_to have_received(:probe)
      expect(logs(:info).grep(/LE connects bind/)).to eq(["LE connects bind to hci0's public identity (from public)"])
    end

    # Measured on an MT7925 with force_static_address, in a container with no
    # debugfs: the probe is what finds the static identity there.
    it "probes for a static identity debugfs cannot give when the controller is the only one" do
      allow(mgmt).to receive(:read_settings).and_return([0, static])

      runner.refresh_le_identity

      expect(runner.le_identity).to eq(["C0:11:22:33:44:55", BlueHydra::Mgmt::LE_RANDOM])
      expect(logs(:info)).to include("LE connects bind to hci0's static random identity (from probe)")
    end

    it "is fatal, before anything connects, for a static identity it cannot find with other controllers present" do
      allow(mgmt).to receive(:read_settings).and_return([0, static])
      allow(mgmt).to receive(:controller_indexes).and_return([0, 1])

      expect { runner.refresh_le_identity }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }

      expect(BlueHydra::LocalIdentity).not_to have_received(:probe)
      expect(runner.le_identity).to be_nil
      expect(logs(:fatal).first).to include("hci0 uses a static random identity address")
        .and include("other controllers present (hci0 hci1)").and include("Mount debugfs")
      expect(BlueHydra).to have_received(:send_event)
        .with('blue_hydra', hash_including(key: 'blue_hydra_le_identity_error', severity: 'FATAL'))
    end

    it "binds to the static address Mgmt set on a controller with no address, with other controllers present" do
      allow(runner.adapter).to receive(:address).and_return("00:00:00:00:00:00")
      allow(mgmt).to receive(:read_settings).and_return([0, static])
      allow(mgmt).to receive(:controller_indexes).and_return([0, 1])
      allow(mgmt).to receive(:assigned_static_address).and_return("C0:FF:EE:00:00:01")

      runner.refresh_le_identity

      expect(runner.le_identity).to eq(["C0:FF:EE:00:00:01", BlueHydra::Mgmt::LE_RANDOM])
      expect(logs(:info)).to include("LE connects bind to hci0's static random identity (from assigned)")
    end

    describe "Adapter#power_on" do
      it "powers on a controller that is off" do
        allow(mgmt).to receive(:read_settings).and_return([0, 0])
        allow(mgmt).to receive(:set_powered).and_return(BlueHydra::Mgmt::STATUS_SUCCESS)

        runner.adapter.power_on

        expect(mgmt).to have_received(:set_powered).with(true)
      end

      it "leaves a powered controller alone" do
        allow(mgmt).to receive(:set_powered)

        runner.adapter.power_on

        expect(mgmt).not_to have_received(:set_powered)
      end

      it "logs a failed power-on and carries on" do
        allow(mgmt).to receive(:read_settings).and_return([0, 0])
        allow(mgmt).to receive(:set_powered).and_return(BlueHydra::Mgmt::STATUS_FAILED)

        expect { runner.adapter.power_on }.not_to raise_error
        expect(logs(:warn)).to include("mgmt: powering on hci0 failed (status 0x03 (FAILED))")
      end
    end

    it "is fatal when the only controller's probe finds nothing" do
      allow(mgmt).to receive(:read_settings).and_return([0, static])
      allow(BlueHydra::LocalIdentity).to receive(:probe).and_return(nil)

      expect { runner.refresh_le_identity }.to raise_error(SystemExit)
      expect(logs(:fatal).first).to include("the probe connect found no controller")
    end

    describe "#refresh_le_identity_if_restored" do
      it "re-resolves the identity once the controller generation moves, and only then" do
        runner.refresh_le_identity
        allow(runner).to receive(:refresh_le_identity).and_call_original

        runner.refresh_le_identity_if_restored
        expect(runner).not_to have_received(:refresh_le_identity)

        allow(mgmt).to receive(:controller_generation).and_return(1)
        2.times { runner.refresh_le_identity_if_restored }
        expect(runner).to have_received(:refresh_le_identity).once
      end

      it "runs at every scan-phase pass" do
        runner.auto_connect_list = {}
        runner.le_direct_pending = {}
        runner.info_scan_queue   = Queue.new
        allow(mgmt).to receive(:full_pass_at).and_return(Time.now)
        allow(runner).to receive(:service_le_info_scans)
        allow(runner).to receive(:process_connection_events)
        allow(runner).to receive(:fill_auto_connect)
        stub_const("BlueHydra::Runner::CONNECT_PENDING_LIMIT", 1)
        stub_const("BlueHydra::Runner::MIN_SCAN_TIME", 0)
        wake  = runner.instance_variable_get(:@discovery_wake)
        ticks = 0
        allow(runner).to receive(:refresh_le_identity_if_restored) do
          ticks += 1
          runner.auto_connect_list = { "x" => {} } if ticks == 3
          wake.ring
        end

        runner.scan_phase(60)

        expect(ticks).to eq(3)
      end
    end
  end

  describe "#follow_controller" do
    before { allow(runner).to receive(:restart_btmon_thread) }

    it "moves bt_device and btmon to the index Mgmt followed the controller to" do
      runner.follow_controller(1)

      expect(BlueHydra.config["bt_device"]).to eq("hci1")
      expect(runner).to have_received(:restart_btmon_thread).once
      expect(logs(:warn)).to include("hci0 came back as hci1, following it")
    end

    it "does nothing after a restore under the same index" do
      runner.follow_controller(0)

      expect(BlueHydra.config["bt_device"]).to eq("hci0")
      expect(runner).not_to have_received(:restart_btmon_thread)
    end
  end

  describe "#restart_btmon_thread" do
    it "restarts btmon on the current bt_device, the old thread stopped before the new btmon starts" do
      runner.command = "btmon --columns 170 -T -i hci0"
      old = Thread.new { sleep }
      runner.btmon_thread = old
      BlueHydra.config["bt_device"] = "hci1"
      started = Queue.new
      allow(BlueHydra::BtmonHandler).to receive(:new) do |command, _queue|
        started << [command, old.alive?]
        sleep
      end

      runner.restart_btmon_thread

      expect(runner.btmon_thread).not_to eq(old)
      expect(started.pop(timeout: 5)).to eq(["btmon --columns 170 -T -i hci1", false])
      expect(old.join(1)).not_to be_nil
    ensure
      runner.btmon_thread&.kill&.join(1)
    end

    # bin/blue_hydra polls btmon_thread.status once a second and exits on a
    # dead thread.
    it "never leaves btmon_thread dead while it swaps" do
      runner.command = "btmon --columns 170 -T -i hci0"
      old = Thread.new { sleep }
      runner.btmon_thread = old
      BlueHydra.config["bt_device"] = "hci1"
      allow(BlueHydra::BtmonHandler).to receive(:new) { sleep }
      seen = []
      watcher = Thread.new { 2000.times { seen << runner.btmon_thread.status; Thread.pass } }

      runner.restart_btmon_thread
      watcher.join

      expect(seen).not_to include(false, nil)
    ensure
      runner.btmon_thread&.kill&.join(1)
    end

    it "starts no btmon once the Runner is stopping" do
      runner.command = "btmon --columns 170 -T -i hci0"
      runner.instance_variable_set(:@stopping, true)
      allow(runner).to receive(:start_btmon_thread)

      runner.restart_btmon_thread

      expect(runner).not_to have_received(:start_btmon_thread)
    end

    it "leaves a file replay alone" do
      runner.command = "cat capture.log"
      allow(runner).to receive(:start_btmon_thread)

      runner.restart_btmon_thread

      expect(runner.command).to eq("cat capture.log")
      expect(runner).not_to have_received(:start_btmon_thread)
    end
  end

  #############################################################################
  # hci_reset: the Reset_Deferral (Requirements 1.9, 3.1, 3.9 to 3.12)
  #############################################################################
  describe "#hci_reset" do
    let(:mgmt)    { RunnerGattHarness::RecordingMgmt.new(:set_powered) }
    let(:scanner) { real_scanner }
    let(:address) { "AA:BB:CC:DD:EE:B1" }
    let(:power_cycle) { [[:set_powered, false], [:set_powered, true]] }

    before do
      runner.mgmt = mgmt
    end

    after { end_walks(scanner) }

    it "waits until the last Walk ends, then power-cycles with nothing else on the mgmt socket, counting " \
       "one reset-deferred and logging no still-in-flight line (3.9, 3.10, 3.13)" do
      runner.gatt_scanner = scanner
      walker      = start_walk(scanner, address)
      released_at = nil
      releaser    = Thread.new do
        sleep 0.2
        released_at = mono
        walker.release(:disconnected)
      end

      before = mono
      runner.hci_reset
      elapsed = mono - before
      releaser.join(2)

      expect(mgmt.commands).to eq(power_cycle)
      expect(mgmt.time_of(:set_powered, false)).to be > released_at
      expect(elapsed).to be_between(0.2, 2.0)
      expect(scanner.in_flight).to eq(0)
      expect(scanner.counters[:"reset-deferred"]).to eq(1)
      expect(gatt_logs(:debug).grep(/\Agatt: reset-deferred waited_ms=\d+ in_flight=0 cap_ms=10000\z/).size).to eq(1)
      expect(gatt_logs(:debug).grep(/\Agatt: reset after/)).to be_empty
    end

    it "caps the wait at Walk_Bound (gatt_walk_timeout) with a Walk still in flight, logs the count and " \
       "the wait, then power-cycles (3.11, 3.13)" do
      BlueHydra.config["gatt_walk_timeout"] = 0.25
      runner.gatt_scanner = scanner
      start_walk(scanner, address)

      before = mono
      runner.hci_reset
      elapsed = mono - before

      expect(mgmt.commands).to eq(power_cycle)
      expect(elapsed).to be_between(0.25, 2.0)
      expect(scanner.in_flight).to eq(1)
      expect(scanner.counters[:"reset-deferred"]).to eq(1)

      deferred = gatt_logs(:debug).grep(/\Agatt: reset-deferred/)
      runner_line = gatt_logs(:debug).grep(/\Agatt: reset after/)
      expect(deferred).to match([match(/\Agatt: reset-deferred waited_ms=\d+ in_flight=1 cap_ms=250\z/)])
      expect(runner_line).to match([match(/\Agatt: reset after \d+\.\d\ds wait with 1 walk\(s\) still in flight\z/)])
      waited_ms = deferred.first[/waited_ms=(\d+)/, 1].to_i
      expect(waited_ms).to be_between(250, 2000)
      expect(runner_line.first[/after (\d+\.\d\d)s/, 1].to_f).to be_within(0.05).of(waited_ms / 1000.0)
      # the scanner's line first (it is logged inside wait_for_idle), the Runner's after
      expect(gatt_logs(:debug).index(deferred.first)).to be < gatt_logs(:debug).index(runner_line.first)
    end

    it "adds no wait when no Walk is in flight: no counter moves and nothing is logged (3.12)" do
      runner.gatt_scanner = scanner

      before = mono
      runner.hci_reset
      elapsed = mono - before

      expect(mgmt.commands).to eq(power_cycle)
      expect(elapsed).to be < 0.1
      expect(scanner.counters).to eq(zero)
      expect(gatt_logs(:debug)).to be_empty
      expect(gatt_logs(:error)).to be_empty
    end

    it "adds no wait with gatt_scan false: no scanner is consulted and the sequence is the two Set " \
       "Powered commands (1.9)" do
      BlueHydra.config["gatt_scan"] = false
      runner.gatt_scanner = nil
      allow_any_instance_of(BlueHydra::GattScanner).to receive(:wait_for_idle) do
        raise "wait_for_idle must not be called with gatt_scan false"
      end
      expect(runner).not_to receive(:defer_reset_for_walks)

      before = mono
      runner.hci_reset
      elapsed = mono - before

      expect(mgmt.commands).to eq(power_cycle)
      expect(elapsed).to be < 0.1
      expect(gatt_logs(:debug)).to be_empty
      expect(gatt_logs(:error)).to be_empty
    end

    it "adds no wait with defer_for_walks: false even with a Walk in flight (the shutdown reset, 14.2)" do
      runner.gatt_scanner = scanner
      start_walk(scanner, address)

      before = mono
      runner.hci_reset(defer_for_walks: false)
      elapsed = mono - before

      expect(mgmt.commands).to eq(power_cycle)
      expect(elapsed).to be < 0.1
      expect(scanner.in_flight).to eq(1)
      expect(scanner.counters[:"reset-deferred"]).to eq(0)
      expect(gatt_logs(:debug)).to be_empty
    end
  end

  #############################################################################
  # stop: shutdown ordering (Requirements 14.2, 14.4)
  #############################################################################
  describe "#stop" do
    let(:order) { [] }
    let(:mgmt) do
      m = double("mgmt")
      allow(m).to receive(:stopping!)   { order << [:mgmt, :stopping!] }
      allow(m).to receive(:set_powered) { |flag| order << [:mgmt, :set_powered, flag]; success }
      allow(m).to receive(:close)       { order << [:mgmt, :close] }
      m
    end
    let(:hci) do
      h = double("hci")
      allow(h).to receive(:stopping!) { order << [:hci, :stopping!] }
      allow(h).to receive(:close)     { order << [:hci, :close] }
      h
    end
    let(:scanner) do
      s = double("gatt_scanner")
      allow(s).to receive(:stopping!) { order << [:scanner, :stopping!] }
      allow(s).to receive(:shutdown)  { order << [:scanner, :shutdown]; 0 }
      s
    end

    before do
      expect(BlueHydra.config["file"]).to be_falsey # the branch stop takes on a sensor
      runner.mgmt             = mgmt
      runner.hci              = hci
      runner.gatt_scanner     = scanner
      runner.result_queue     = Queue.new
      runner.btmon_thread     = RunnerGattHarness::FakeThread.new(:btmon, order)
      runner.discovery_thread = RunnerGattHarness::FakeThread.new(:discovery, order)
      runner.ubertooth_thread = RunnerGattHarness::FakeThread.new(:ubertooth, order)
      runner.chunker_thread   = RunnerGattHarness::FakeThread.new(:chunker, order)
      runner.parser_thread    = RunnerGattHarness::FakeThread.new(:parser, order)
      runner.result_thread    = RunnerGattHarness::FakeThread.new(:result, order)
      runner.raw_queue        = Queue.new
      runner.chunk_queue      = Queue.new
      runner.result_queue     = Queue.new
      allow(BlueHydra::StreamBuilder).to receive(:flush_device_sync_counts!)
    end

    it "tells the scanner to stop beside mgmt and hci, shuts it down after the discovery thread is joined " \
       "and before the shutdown reset, which does not defer, then closes and kills the rest (14.2)" do
      expect(runner).to receive(:hci_reset).with(defer_for_walks: false).and_call_original

      runner.stop

      expect(order.first(3)).to contain_exactly([:mgmt, :stopping!], [:hci, :stopping!], [:scanner, :stopping!])
      expect(order[3..]).to eq([
        [:btmon, :kill], [:btmon, :join],
        [:discovery, :kill], [:ubertooth, :kill], [:discovery, :join], [:ubertooth, :join],
        [:scanner, :shutdown],
        [:mgmt, :set_powered, false], [:mgmt, :set_powered, true],
        [:mgmt, :close], [:hci, :close],
        [:chunker, :join], [:parser, :join], [:result, :join],
        [:chunker, :kill], [:parser, :kill], [:result, :kill]
      ])
      expect(logs(:error)).to be_empty
    end

    it "logs a shutdown that raises and still performs the reset and the closes" do
      allow(scanner).to receive(:shutdown) { order << [:scanner, :shutdown]; raise "walker wedged" }

      runner.stop

      expect(logs(:error)).to eq(["gatt scanner shutdown failed: walker wedged"])
      shutdown_at = order.index([:scanner, :shutdown])
      power_off   = order.index([:mgmt, :set_powered, false])
      expect(shutdown_at).to be < power_off
      expect(order).to include([:mgmt, :set_powered, true], [:mgmt, :close], [:hci, :close], [:result, :kill])
    end

    # Seen against emulated peers: SIGINT inside a CONNECT phase left two
    # entries, the kernel reconnected one right after the shutdown power cycle
    # and kept interrupting the next process's discovery.
    it "removes the auto-connect entries a CONNECT phase left before the shutdown reset" do
      runner.auto_connect_list = {
        "AA:BB:CC:DD:EE:C1" => { address_type: le_public, connected: true },
        "AA:BB:CC:DD:EE:C2" => { address_type: le_random, connected: false }
      }
      allow(mgmt).to receive(:remove_device) { |address, type| order << [:mgmt, :remove_device, address, type]; success }

      runner.stop

      removals = order.each_index.select { |i| order[i][1] == :remove_device }
      expect(removals.map { |i| order[i] }).to eq([
        [:mgmt, :remove_device, "AA:BB:CC:DD:EE:C1", le_public],
        [:mgmt, :remove_device, "AA:BB:CC:DD:EE:C2", le_random]
      ])
      expect(removals.first).to be > order.index([:discovery, :join])
      expect(removals.last).to be < order.index([:mgmt, :set_powered, false])
      expect(runner.auto_connect_list).to be_empty
      expect(logs(:error)).to be_empty
    end

    it "leaves the auto-connect list alone while the discovery thread is still unwinding" do
      runner.auto_connect_list = { "AA:BB:CC:DD:EE:C1" => { address_type: le_public, connected: false } }
      allow(runner.discovery_thread).to receive(:alive?).and_return(true)
      expect(mgmt).not_to receive(:remove_device)

      runner.stop

      expect(order).to include([:mgmt, :set_powered, false], [:mgmt, :close])
    end

    it "is the pre-feature sequence with no scanner (gatt_scan false)" do
      runner.gatt_scanner = nil
      expect(runner).to receive(:hci_reset).with(defer_for_walks: false).and_call_original

      runner.stop

      expect(order.map(&:first)).not_to include(:scanner)
      expect(order.first(2)).to contain_exactly([:mgmt, :stopping!], [:hci, :stopping!])
      expect(order).to include([:mgmt, :set_powered, false], [:mgmt, :set_powered, true], [:mgmt, :close])
      expect(logs(:error)).to be_empty
    end
  end

  #############################################################################
  # clear_stale_auto_connect: the startup clear of the kernel list (TODO 10)
  #############################################################################
  describe "#clear_stale_auto_connect" do
    let(:mgmt) { instance_double(BlueHydra::Mgmt) }

    before { runner.mgmt = mgmt }

    it "empties the controller's auto-connect list" do
      expect(mgmt).to receive(:remove_all_devices).once.and_return(success)

      runner.clear_stale_auto_connect

      expect(logs(:info)).to include("mgmt: cleared the controller's auto-connect list")
      expect(logs(:warn) + logs(:error)).to be_empty
    end

    it "warns about a refused clear and carries on" do
      allow(mgmt).to receive(:remove_all_devices).and_return(BlueHydra::Mgmt::STATUS_REJECTED)

      expect { runner.clear_stale_auto_connect }.not_to raise_error

      expect(logs(:warn)).to eq(["mgmt: clearing the auto-connect list failed (status 0x0b (REJECTED))"])
    end

    it "logs a clear that raises and carries on" do
      allow(mgmt).to receive(:remove_all_devices).and_raise(Timeout::Error, "no reply")

      expect { runner.clear_stale_auto_connect }.not_to raise_error

      expect(logs(:error)).to eq(["mgmt: clearing the auto-connect list failed: no reply"])
    end
  end

  #############################################################################
  # register_gatt_metrics: the GATT counters in Stream Builder's timed flush
  #############################################################################
  describe "#register_gatt_metrics" do
    let(:stream_builder) { BlueHydra::StreamBuilder }

    it "registers one GATT metrics source with Stream Builder" do
      expect(stream_builder).to receive(:register_timed_metrics).with("gatt", instance_of(BlueHydra::GattMetrics)).once

      runner.register_gatt_metrics
    end

    it "reads the scanner the discovery thread builds after registration" do
      source = nil
      allow(stream_builder).to receive(:register_timed_metrics) { |_name, registered| source = registered }
      runner.register_gatt_metrics
      in_flight = -> { source.call.find { |point| point[:name] == "gatt_walks_in_flight" }[:value] }
      expect(in_flight.call).to eq(0)

      runner.gatt_scanner = real_scanner
      start_walk(runner.gatt_scanner, "AA:BB:CC:DD:EE:B1")
      expect(in_flight.call).to eq(1)
      end_walks(runner.gatt_scanner)
    end

    it "skips registration on a Stream Builder without register_timed_metrics" do
      allow(stream_builder).to receive(:respond_to?).and_call_original
      allow(stream_builder).to receive(:respond_to?).with(:register_timed_metrics).and_return(false)
      expect(stream_builder).not_to receive(:register_timed_metrics)

      expect { runner.register_gatt_metrics }.not_to raise_error
    end

    it "registers during start" do
      BlueHydra.config["file"] = "/dev/null" # replay mode: no discovery or ubertooth; restored after
      allow(BlueHydra::Device).to receive(:first).and_return(nil)
      allow(BlueHydra::Pulse).to receive(:reset)
      %i[start_result_thread start_parser_thread start_chunker_thread start_btmon_thread start_api_thread]
        .each { |starter| allow(runner).to receive(starter) }
      expect(runner).to receive(:register_gatt_metrics)

      runner.start("true")

      expect(logs(:error)).to be_empty
    end
  end

  #############################################################################
  # record_le_direct_results: conn_limit (Requirement 18.2)
  #############################################################################
  describe "#record_le_direct_results" do
    let(:limited)     { "7A:BB:CC:DD:EE:C1" }
    let(:unreachable) { "7A:BB:CC:DD:EE:C2" }
    let(:errored)     { "7A:BB:CC:DD:EE:C3" }
    let(:connected)   { "7A:BB:CC:DD:EE:C4" }

    def counters
      %i[le_direct_connected_count le_direct_failed_count le_direct_error_count
         le_direct_abandoned_count le_direct_conn_limit_count].to_h { |c| [c, tracker.public_send(c)] }
    end

    after { [limited, unreachable, errored, connected].each { |a| BlueHydra::ConnectTracker.forget(a) } }

    it "counts :conn_limit on its own counter, records no strike and logs the controller limit (18.2)" do
      expect(BlueHydra::ConnectTracker).not_to receive(:failed)
      before = counters

      runner.record_le_direct_results(limited => :conn_limit)

      expect(counters.to_h { |c, v| [c, v - before[c]] }).to eq(
        le_direct_connected_count: 0, le_direct_failed_count: 0, le_direct_error_count: 0,
        le_direct_abandoned_count: 0, le_direct_conn_limit_count: 1
      )
      expect(BlueHydra::ConnectTracker.strikes(limited)).to eq(0)
      expect(logs(:debug)).to eq(["le_connect: #{limited} -> conn_limit (controller connection limit)"])
    end

    it "strikes only the unreachable and error outcomes of a mixed batch" do
      before = counters

      runner.record_le_direct_results(
        limited => :conn_limit, unreachable => :unreachable, errored => :error, connected => :connected
      )

      expect(counters.to_h { |c, v| [c, v - before[c]] }).to eq(
        le_direct_connected_count: 1, le_direct_failed_count: 1, le_direct_error_count: 1,
        le_direct_abandoned_count: 0, le_direct_conn_limit_count: 1
      )
      expect(BlueHydra::ConnectTracker.strikes(limited)).to eq(0)
      expect(BlueHydra::ConnectTracker.strikes(connected)).to eq(0)
      expect(BlueHydra::ConnectTracker.strikes(unreachable)).to eq(1)
      expect(BlueHydra::ConnectTracker.strikes(errored)).to eq(1)
    end
  end

  #############################################################################
  # the result thread: Walk results (Requirements 11.1, 11.2)
  #############################################################################
  describe "result thread Walk result dispatch" do
    let(:walked)     { "AA:BB:CC:DD:EE:D1" }
    let(:advertised) { "AA:BB:CC:DD:EE:D2" }
    let(:applied)    { [] }
    let(:pushed)     { [] }

    before do
      runner.result_queue       = Queue.new
      runner.info_scan_queue    = Queue.new
      runner.l2ping_queue       = Queue.new
      runner.le_info_scan_queue = Queue.new
      runner.query_history      = {}
      allow(BlueHydra).to receive(:send_event)
      # push_to_queue is the last thing the advertisement branch does, so a
      # recorded call means that result has been processed to the end
      allow(runner).to receive(:push_to_queue) { |*args| pushed << args }
      allow(BlueHydra::ConnectTracker).to receive(:record_connectable).and_call_original
      allow(BlueHydra::Device).to receive(:update_or_create_from_result).and_wrap_original do |m, result, *recent|
        applied << result
        m.call(result, *recent)
      end
    end

    after do
      thread = runner.result_thread
      if thread
        thread.kill
        thread.join(2)
      end
      [walked, advertised].each { |a| BlueHydra::ConnectTracker.forget(a) }
    end

    it "passes a gatt_walk result to Device.update_or_create_from_result and skips record_connectable and " \
       "push_to_queue for it, while an advertisement still takes the old path (11.1, 11.2)" do
      runner.start_result_thread
      runner.result_queue.push(walk_result(walked, :complete))
      runner.result_queue.push(advertisement(advertised))

      wait_until("the advertisement to be processed to its end") { pushed.size == 1 }

      expect(applied.size).to eq(2)
      expect(BlueHydra::Device.where(address: advertised).count).to be >= 1
      expect(applied.first).to include(gatt_walk: true, address: walked, outcome: :complete)
      expect(applied.last[:address]).to eq([advertised])
      # no record carries the walked address: discarded at debug, nothing created (11.14)
      expect(BlueHydra::Device.where(address: walked).count).to eq(0)
      expect(gatt_logs(:debug)).to include("gatt: #{walked} has no Device record, Walk result discarded")

      expect(BlueHydra::ConnectTracker).to have_received(:record_connectable).with(advertised, true).once
      expect(BlueHydra::ConnectTracker).not_to have_received(:record_connectable).with(walked, anything)
      expect(runner).to have_received(:push_to_queue).with(:le, advertised, "Random").once
      expect(runner).not_to have_received(:push_to_queue).with(anything, walked, anything)

      expect(runner.result_thread).to be_alive
      expect(logs(:error)).to be_empty
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "logs a Walk result the Device refuses (an outcome outside its contract) at error with the " \
       "backtrace and keeps the thread processing the next result" do
      runner.start_result_thread
      runner.result_queue.push(walk_result(walked, :busy))
      runner.result_queue.push(advertisement(advertised))

      wait_until("the advertisement to be processed to its end") { pushed.size == 1 }

      expect(applied.size).to eq(2)
      errors = logs(:error)
      expect(errors.first).to match(/\Agatt: #{walked} Walk result not applied, ArgumentError: gatt: #{walked} Walk result has outcome :busy, not one of /)
      expect(errors.first).not_to start_with("Result thread")
      expect(errors.size).to be > 1 # the backtrace lines follow
      expect(errors.grep(/\AResult thread/)).to be_empty
      expect(runner.result_thread).to be_alive
      expect(BlueHydra).not_to have_received(:send_event)
      expect(runner).to have_received(:push_to_queue).with(:le, advertised, "Random").once
    end

    it "a Walk result does only the Device update: gatt_device_name is set, the Device name " \
       "column is unchanged and cui_status is not touched, the CUI active or not (12.9, 13.13)" do
      recorded = "AA:BB:CC:DD:EE:D4"
      allow(BlueHydra).to receive(:daemon_mode).and_return(false)
      allow(BlueHydra).to receive(:file_api).and_return(false)
      allow(BlueHydra::CliUserInterfaceTracker).to receive(:apply_gatt_device_name).and_call_original
      runner.cui_status = {
        "uuid-recorded" => { address: recorded, last_seen: Time.now.to_i, rssi: "-50 ", name: "shorty", name_source: :short }
      }
      before = Marshal.load(Marshal.dump(runner.cui_status))
      BlueHydra::Device.update_or_create_from_result(advertisement(recorded)) # name: RunnerGattDevice
      expect(BlueHydra::Device.where(address: recorded).count).to eq(1)

      runner.result_queue = Queue.new
      runner.ask_database(:store, walk_result(recorded, :complete).merge(identity: { device_name: "Walked Device" }))

      device = BlueHydra::Device.first(address: recorded)
      expect(device.name).to eq("RunnerGattDevice")
      expect(device.gatt_device_name).to eq("Walked Device")
      expect(runner.cui_status).to eq(before)
      expect(BlueHydra::CliUserInterfaceTracker).not_to have_received(:apply_gatt_device_name)
      expect(logs(:error)).to be_empty
    end
  end

  #############################################################################
  # The parser thread feeding the Debug_CUI NAME cell from the Cui_Name_Queue
  # (Requirements 13.13, 13.14, 12.9). The thread is the shipped
  # start_parser_thread on the Runner's own queues: the scanner's side is
  # stood in for by pushing [address, name] pairs onto cui_name_queue, and
  # chunks are pushed onto chunk_queue the way spec/ai_spec.rb does. The
  # thread blocks on chunk_queue and drains cui_name_queue only after each
  # chunk - there is no timer - so every example that wants a pair applied
  # pushes a chunk after it; the chunk is for a third address so the drain,
  # not the chunk's own row, is what the assertions see.
  # cui_status is seeded with rows the shape update_cui_status builds, keyed
  # by the tracker's uuid, so every lookup goes by :address the way the
  # tracker's own does. spec_helper runs with daemon_mode true and file_api
  # false - the guard's off position - so the group sets the CUI active and
  # the one example about the inactive CUI sets the flags back.
  #############################################################################
  describe "the parser thread feeding the Debug_CUI NAME cell" do
    let(:walked)     { "AA:BB:CC:DD:EE:D6" } # a seen address with an empty NAME cell
    let(:advertised) { "AA:BB:CC:DD:EE:D7" } # a seen address whose NAME cell holds a complete name
    let(:chunked)    { "AA:BB:CC:DD:EE:D8" } # the address of the chunk pushed through the parser thread
    let(:recorded)   { "AA:BB:CC:DD:EE:D9" } # the one address given a Device record
    let(:unseen)     { "AA:BB:CC:DD:EE:DA" }
    let(:seen_uuid)  { "uuid-seen" }
    let(:other_uuid) { "uuid-other" }
    let(:gatt_name)  { "Walked Device" }

    def seed_row(uuid, address, extra = {})
      runner.cui_status[uuid] = { address: address, last_seen: Time.now.to_i, rssi: "-50 " }.merge(extra)
    end

    def row(address)
      runner.cui_status.values.find { |r| r[:address] == address }
    end

    def snapshot
      Marshal.load(Marshal.dump(runner.cui_status))
    end

    def cui(daemon_mode:, file_api:)
      allow(BlueHydra).to receive(:daemon_mode).and_return(daemon_mode)
      allow(BlueHydra).to receive(:file_api).and_return(file_api)
    end

    # A minimal LE advertising chunk for one address, ending in the chunker's
    # timestamp line the parser pops as last_seen.
    def le_chunk(address)
      [
        "> HCI Event: LE Meta Event (0x3e) plen 1",
        "      LE Advertising Report (0x02)",
        "        Address: #{address} (OUI)",
        "last_seen: #{Time.now.to_i}"
      ]
    end

    def pop_result(timeout: 2)
      result = runner.result_queue.pop(timeout: timeout)
      raise "no parser result within #{timeout} s" if result.nil?

      result
    end

    before do
      cui(daemon_mode: false, file_api: false)
      runner.chunk_queue    = Queue.new
      runner.cui_name_queue = Queue.new
      runner.result_queue   = Queue.new
      runner.cui_status     = {}
      seed_row(seen_uuid, walked)
      # a row whose NAME cell came from an advertisement, which a GATT name
      # for the same address must leave alone
      seed_row(other_uuid, advertised, name: "Other", name_source: :complete)
      allow(BlueHydra).to receive(:send_event)
      allow(BlueHydra::CliUserInterfaceTracker).to receive(:apply_gatt_device_name).and_call_original
    end

    after do
      thread = runner.parser_thread
      if thread
        thread.kill
        thread.join(2)
      end
    end

    it "leaves a queued pair on cui_name_queue and the NAME cell empty while no chunk arrives, then applies " \
       "it as :gatt on the next chunk, whose own attributes still reach result_queue (no timer, 13.13)" do
      runner.start_parser_thread
      runner.cui_name_queue.push([walked, gatt_name])

      # Long enough that any pop timeout or poll would have fired; nothing
      # wakes the thread but a chunk.
      sleep 0.7

      expect(row(walked)[:name]).to be_nil
      expect(runner.cui_name_queue.size).to eq(1)
      expect(runner.result_queue).to be_empty
      expect(runner.parser_thread).to be_alive
      expect(BlueHydra::CliUserInterfaceTracker).not_to have_received(:apply_gatt_device_name)

      runner.chunk_queue.push([le_chunk(chunked)])

      attrs = pop_result
      wait_until("the drain after the chunk") { row(walked)[:name] }

      expect(attrs[:address]).to eq([chunked])
      expect(row(walked)).to include(name: gatt_name, name_source: :gatt)
      expect(row(advertised)).to include(name: "Other", name_source: :complete)
      expect(row(chunked)).to include(address: chunked, le: true) # the chunk's own row, as before
      expect(runner.cui_status.size).to eq(3)
      expect(runner.cui_name_queue).to be_empty
      expect(runner.parser_thread).to be_alive
      expect(BlueHydra::CliUserInterfaceTracker).to have_received(:apply_gatt_device_name)
        .with(runner.cui_status, walked, gatt_name).once
      expect(logs(:error)).to be_empty
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "applies a queued name on the first chunk when both are already queued at start, and the chunk's " \
       "own attributes still reach result_queue (13.13)" do
      # Both are on their queues before the thread starts, so its first pop
      # returns the chunk at once, and the drain that follows the chunk is
      # what applies the pair.
      runner.cui_name_queue.push([walked, gatt_name])
      runner.chunk_queue.push([le_chunk(chunked)])
      started = mono
      runner.start_parser_thread

      attrs = pop_result
      wait_until("the drain after the chunk") { row(walked)[:name] }
      applied_at = mono

      expect(applied_at - started).to be < 0.4 # a chunk already queued is parsed at once, nothing is waited on
      expect(attrs[:address]).to eq([chunked])
      expect(attrs[:le_mode]).to eq([true])
      expect(row(walked)).to include(name: gatt_name, name_source: :gatt)
      expect(row(advertised)).to include(name: "Other", name_source: :complete)
      # the chunk built its own row as before, with no name of either kind
      expect(row(chunked)).to include(address: chunked, le: true)
      expect(row(chunked)[:name]).to be_nil
      expect(runner.cui_status.size).to eq(3)
      expect(runner.cui_name_queue).to be_empty
      expect(runner.parser_thread).to be_alive
      expect(logs(:error)).to be_empty
    end

    it "creates no row for an address the table has not seen and leaves a cell holding a complete name " \
       "alone (13.13, 13.14)" do
      before = snapshot
      runner.start_parser_thread
      # FIFO: once the last pair has landed, the two before it were drained too
      runner.cui_name_queue.push([unseen, gatt_name])
      runner.cui_name_queue.push([advertised, gatt_name])
      runner.cui_name_queue.push([walked, gatt_name])
      runner.chunk_queue.push([le_chunk(chunked)]) # the drain runs after this chunk

      pop_result
      wait_until("the drain after the chunk") { row(walked)[:name] }

      expect(row(unseen)).to be_nil
      expect(row(advertised)).to include(name: "Other", name_source: :complete)
      expect(row(walked)).to include(name: gatt_name, name_source: :gatt)
      # the seeded rows plus the chunk's own; nothing for the unseen address
      expect(runner.cui_status.keys).to include(seen_uuid, other_uuid)
      expect(runner.cui_status.size).to eq(3)
      expect(row(chunked)).to include(address: chunked)
      expect(runner.cui_status[other_uuid]).to eq(before[other_uuid])
      expect(BlueHydra::CliUserInterfaceTracker).to have_received(:apply_gatt_device_name).exactly(3).times
      expect(logs(:error)).to be_empty
    end

    it "logs a pair the tracker refuses at error with its address and goes on to the next pair, the " \
       "thread alive" do
      allow(BlueHydra::CliUserInterfaceTracker).to receive(:apply_gatt_device_name)
        .with(anything, advertised, anything).and_raise(RuntimeError, "cui boom")
      runner.start_parser_thread
      runner.cui_name_queue.push([advertised, gatt_name])
      runner.cui_name_queue.push([walked, gatt_name])
      runner.chunk_queue.push([le_chunk(chunked)]) # the drain runs after this chunk

      pop_result
      wait_until("the pair after the refused one to land") { row(walked)[:name] }

      expect(row(walked)).to include(name: gatt_name, name_source: :gatt)
      expect(row(advertised)).to include(name: "Other", name_source: :complete)
      expect(logs(:error)).to eq(["gatt: #{advertised} CUI name not applied, RuntimeError: cui boom"])
      expect(logs(:error).grep(/\AParser thread/)).to be_empty
      expect(runner.parser_thread).to be_alive
      expect(BlueHydra).not_to have_received(:send_event)
    end

    it "in daemon mode without the file API discards queued pairs without touching cui_status, and " \
       "drain_cui_names with a nil queue is a no-op (the scanner holds nil then, so nothing is queued)" do
      cui(daemon_mode: true, file_api: false)
      before = snapshot
      runner.start_parser_thread
      runner.cui_name_queue.push([walked, gatt_name])
      runner.chunk_queue.push([le_chunk(chunked)])

      attrs = pop_result
      wait_until("the drain after the chunk to empty the queue") { runner.cui_name_queue.empty? }

      expect(attrs[:address]).to eq([chunked])
      expect(runner.cui_status).to eq(before) # no name applied, and no row from the chunk either
      expect(BlueHydra::CliUserInterfaceTracker).not_to have_received(:apply_gatt_device_name)
      expect(runner.parser_thread).to be_alive

      runner.parser_thread.kill
      runner.parser_thread.join(2)
      runner.cui_name_queue = nil
      expect { runner.send(:drain_cui_names) }.not_to raise_error
      expect(runner.cui_status).to eq(before)
      expect(logs(:error)).to be_empty
    end

    it "writes the Device Name to gatt_device_name on the result thread's path and to the NAME cell on " \
       "the parser thread's, never to the Device name column (12.9)" do
      seed_row("uuid-recorded", recorded, name: "shorty", name_source: :short)
      BlueHydra::Device.update_or_create_from_result(advertisement(recorded)) # name: RunnerGattDevice
      expect(BlueHydra::Device.where(address: recorded).count).to eq(1)
      before = snapshot

      # the result thread's half: the Device, and nothing in the table
      runner.ask_database(:store, walk_result(recorded, :complete).merge(identity: { device_name: gatt_name }))
      expect(runner.cui_status).to eq(before)

      # the parser thread's half: the table, and nothing in the Device. The
      # pair is applied by the drain after the next chunk; the chunk is for
      # another address so it builds its own row and writes nothing to the
      # Device (the result thread is not running here).
      runner.start_parser_thread
      runner.cui_name_queue.push([recorded, gatt_name])
      runner.chunk_queue.push([le_chunk(chunked)])
      pop_result
      wait_until("the drain after the chunk") { row(recorded)[:name] == gatt_name }

      device = BlueHydra::Device.first(address: recorded)
      expect(device.name).to eq("RunnerGattDevice")
      expect(device.gatt_device_name).to eq(gatt_name)
      expect(row(recorded)).to include(name: gatt_name, name_source: :gatt)
      expect(logs(:error)).to be_empty
    end
  end
end
