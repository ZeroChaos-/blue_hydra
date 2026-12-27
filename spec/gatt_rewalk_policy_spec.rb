require 'spec_helper'
require 'blue_hydra/gatt_scanner'
require 'blue_hydra/gatt_tracker'
require 'blue_hydra/gatt_walker'
require_relative 'support/fake_att_peer'

# When a device is walked in full again. Every full Walk reads the Database
# Hash first. After a complete Walk that read one, the same address's later
# Links read the hash, at the info_scan_rate cadence, and skip discovery while
# it matches and the device stays online, re-reading the values the complete
# Walk read (spec/gatt_value_refresh_spec.rb covers those re-reads). A hash
# read that fails is retried once on an early Link, then walked in full.
# Hashes are never compared across addresses: a new private address is a
# full Walk.
#
# The scanner, tracker and walker are the real ones; each Walk runs on a
# FakeAttPeer sharing the scanner's fake clock, and its result is applied to a
# Device row on this thread, the only one using the in-memory database.
describe "GATT re-walk policy" do
  let(:rate)    { 600 }
  let(:hash_a)  { "00112233445566778899aabbccddeeff" }
  let(:hash_b)  { "ffeeddccbbaa99887766554433221100" }
  let(:clock)   { FakeClock.new }
  let(:results) { Queue.new }
  let(:codec)   { BlueHydra::AttCodec }
  let(:tracker) { BlueHydra::GattTracker }
  let(:hash_request) do
    codec::ReadByTypeRequest.new(start_handle: 0x0001, end_handle: 0xFFFF, uuid: codec.uuid16(0x2B2A))
  end

  # Scripted peers, one per Walk, taken in order by the walker factory on the
  # Walk thread.
  let(:peers) { Queue.new }
  let(:walkers) do
    queue = peers
    Object.new.tap do |factory|
      factory.define_singleton_method(:new) do |**keywords|
        peer = queue.pop(true)
        peer.install(BlueHydra::GattWalker.new(**keywords))
      end
    end
  end
  let(:scanner) do
    now = clock
    BlueHydra::GattScanner.new(hci_index: 0, result_queue: results, link_up: ->(_address) { now.now },
                               local_identity: -> { ["02:00:15:00:00:41", BlueHydra::Mgmt::LE_PUBLIC] }, walk_parallel: 1, walk_timeout: 10,
                               read_all: true, info_scan_rate: rate, tracker: tracker,
                               walker_class: walkers, clock: clock)
  end

  # Fresh synthetic addresses for every example: the in-memory database lives
  # for the whole run.
  serials = (1..).each
  define_method(:next_serial) { serials.next }

  def static_random_address
    n = next_serial
    format("C6:5A:00:7B:%02X:%02X", n / 256, n % 256)
  end

  def resolvable_private_address
    n = next_serial
    format("5A:5A:00:7C:%02X:%02X", n / 256, n % 256)
  end

  before do
    tracker.reset!
    BlueHydra::ConnectTracker.reset!
    # Device.mark_offline's forget reads the tracker's clock: the scanner's,
    # so the forget-before-store guard compares like with like.
    fake = clock
    tracker.clock = -> { fake.now }
    allow(Socket).to receive(:new).and_raise("these specs must not open a real socket")

    @log_mutex = Mutex.new
    @debug     = []
    allow(BlueHydra.logger).to receive(:debug) { |message| @log_mutex.synchronize { @debug << message } }
    %i[info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
  end

  after do
    tracker.reset!
    BlueHydra::ConnectTracker.reset!
  end

  def debug_lines
    @log_mutex.synchronize { @debug.dup }
  end

  def device_row(address)
    BlueHydra::Device.new.tap do |device|
      device.address = address
      device.status  = "online"
      device.le_mode = true
      device.save
    end
  end

  def gatt_columns(address)
    BlueHydra::Device.first(address: address).values.slice(*BlueHydra::Device::GATT_COLUMNS)
  end

  # One primary service per characteristic: Battery Level always, Device Name
  # and the Database Hash when given.
  def database_with(hash:, battery:, device_name: nil, device_name_error: nil)
    GattDatabase.build do
      if device_name
        primary(0x1800) { characteristic 0x2A00, props: [:read], value: device_name, read_error: device_name_error }
      end
      primary(0x180F) { characteristic 0x2A19, props: [:read], value: [battery] }
      primary(0x1801) { characteristic 0x2B2A, props: [:read], value: [hash].pack("H*") } if hash
    end
  end

  # A database whose every readable value is one a matching Link leaves
  # alone: RPA Only in Generic Access, and the Database Hash and Client
  # Supported Features in Generic Attribute.
  def database_with_nothing_to_reread(hash:)
    GattDatabase.build do
      primary(0x1800) { characteristic 0x2AC9, props: [:read], value: [0x00] }
      primary 0x1801 do
        characteristic 0x2B2A, props: [:read], value: [hash].pack("H*")
        characteristic 0x2B29, props: [:read], value: [0x00]
      end
    end
  end

  # A handoff of +address+ that starts a Walk on a peer serving +database+,
  # the block scripting the peer first; returns the peer once the Walk has
  # been counted.
  def walk(address, database)
    peer = FakeAttPeer.new(database, clock: clock)
    yield peer if block_given?
    peers << peer
    expect(scanner.handoff(address, BlueHydra::Mgmt::LE_RANDOM, source: :auto)).to eq(:attempted)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until scanner.in_flight.zero?
      raise "the Walk of #{address} did not end within 2 s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
    expect(peer.violations).to be_empty
    peer
  end

  # Every Walk result so far, applied as the Result_Thread applies it:
  # [[result, record], ...].
  def apply_results
    applied = []
    until results.empty?
      result = results.pop
      applied << [result, BlueHydra::Device.update_or_create_from_result(result)]
    end
    applied
  end

  def asked_only_for_the_hash?(peer)
    peer.requests.map(&:pdu) == [codec::ExchangeMtuRequest.new(mtu: 517), hash_request]
  end

  def walked_in_full?(peer)
    peer.requests.any? do |request|
      request.pdu.is_a?(codec::ReadByGroupTypeRequest) && request.pdu.uuid == codec.uuid16(0x2800)
    end
  end

  def battery_values(address)
    JSON.parse(gatt_columns(address)[:gatt_characteristics])
        .select { |entry| entry["uuid"].end_with?("(0x2a19)") }.map { |entry| entry["value"] }
  end

  describe "the tracker's plan" do
    let(:address) { static_random_address }
    let(:t0)      { 1_000.0 }

    it "reads only the hash on every Link after a complete Walk that read one, however long after" do
      tracker.record_finished(address, hash_a, t0, rate, complete: true, planned_at: t0)

      expect(tracker.plan_for(address, t0 + rate, rate)).to eq([:full, hash_a, :retry])
      expect(tracker.plan_for(address, t0 + 10 * rate, rate)).to eq([:full, hash_a, :retry])
    end

    it "walks in full after a failed hash read, and spends the early Link once it is enqueued" do
      tracker.record_finished(address, hash_a, t0, rate, complete: true, planned_at: t0)
      tracker.request_hash_retry(address, planned_at: t0)

      expect(tracker.plan_for(address, t0 + rate, rate)).to eq([:full, hash_a, :walk])
      expect(tracker.hash_retry_connect_due?(address)).to be(true)
      tracker.hash_retry_connect_issued(address)
      expect(tracker.hash_retry_connect_due?(address)).to be(false)
      expect(tracker.plan_for(address, t0 + rate, rate)).to eq([:full, hash_a, :walk])
      tracker.clear_hash_retry(address)
      expect(tracker.plan_for(address, t0 + rate, rate)).to eq([:full, hash_a, :retry])
    end

    it "forgets the complete-Walk hash and the retry when the device goes offline" do
      tracker.record_finished(address, hash_a, t0, rate, complete: true, planned_at: t0)
      tracker.request_hash_retry(address, planned_at: t0)
      tracker.forget(address, t0 + 1)

      expect(tracker.plan_for(address, t0 + rate + 1, rate)).to eq([:full])
    end

    it "walks in full once a Finished_Walk that was not complete has aged" do
      tracker.record_finished(address, hash_a, t0, rate)

      expect(tracker.plan_for(address, t0 + rate, rate)).to eq([:full])
    end

    it "walks another address in full, whatever this one recorded" do
      tracker.record_finished(address, hash_a, t0, rate)

      expect(tracker.plan_for(static_random_address, t0 + 1, rate)).to eq([:full])
    end
  end

  describe "a full Walk's opening Database Hash read" do
    let(:address) { "7A:BB:CC:DD:EE:FF" }

    def run_walk(peer, **overrides)
      peer.build_walker(address: address, **overrides).run
    end

    it "reads the hash before discovery and walks in full, logging nothing about the hash" do
      peer   = FakeAttPeer.new(database_with(hash: hash_a, battery: 0x64), clock: clock)
      report = run_walk(peer)

      expect(peer.requests[1].pdu).to eq(hash_request)
      expect(peer.requests[2].pdu)
        .to eq(codec::ReadByGroupTypeRequest.new(start_handle: 0x0001, end_handle: 0xFFFF, uuid: codec.uuid16(0x2800)))
      expect(report.outcome).to eq(:complete)
      expect(report.database_hash).to eq(hash_a)
      expect(report.hash_changed).to be(false)
      expect(debug_lines.grep(/Database Hash/)).to be_empty
    end

    it "walks a database with no hash in full after the read is answered 0x0A, logging nothing about it" do
      peer   = FakeAttPeer.new(database_with(hash: nil, battery: 0x64), clock: clock)
      report = run_walk(peer)

      expect(peer.requests[1].pdu).to eq(hash_request)
      expect(codec.decode(peer.delivered[1].raw))
        .to eq(codec::ErrorResponse.new(request_opcode: 0x08, handle: 0x0001, error_code: 0x0A))
      expect(report.outcome).to eq(:complete)
      expect(report.database_hash).to be_nil
      expect(debug_lines.grep(/unavailable/)).to be_empty
    end

    it "still reports the hash when the Link drops during discovery" do
      peer = FakeAttPeer.new(database_with(hash: hash_a, battery: 0x64), clock: clock)
      peer.drop_link_after(3) # the exchange, the hash read and the first primary page
      report = run_walk(peer)

      expect(report.outcome).to eq(:disconnected)
      expect(report.database_hash).to eq(hash_a)
      expect(report.state.database_hash).to eq(hash_a)
    end

    it "ends hash-retry after the read when a hash is expected and the read fails" do
      peer = FakeAttPeer.new(database_with(hash: hash_a, battery: 0x64), clock: clock)
      peer.answer_with_error(1, 0x0E)
      plan   = BlueHydra::GattWalker::Plan.full(expected_hash: hash_a, on_unavailable: :retry)
      report = run_walk(peer, plan: plan)

      expect(report.outcome).to eq(:"hash-retry")
      expect(report.requests_sent).to eq(2)
      expect(report.state).to be_nil
    end

    it "ends unchanged after the read when the hash matches, and says the Walk was skipped" do
      peer   = FakeAttPeer.new(database_with(hash: hash_a, battery: 0x64), clock: clock)
      plan   = BlueHydra::GattWalker::Plan.full(expected_hash: hash_a, on_unavailable: :retry)
      report = run_walk(peer, plan: plan)

      expect(report.outcome).to eq(:unchanged)
      expect(report.requests_sent).to eq(2)
      expect(debug_lines).to include("gatt: #{address} Database Hash unchanged: full Walk skipped")
    end
  end

  describe "the same address across Links" do
    let(:address) { static_random_address }

    before { device_row(address) }

    it "reads only the hash while it matches and nothing is due for a re-read, at every info_scan_rate Link, " \
       "and stores nothing" do
      database = database_with_nothing_to_reread(hash: hash_a)
      walk(address, database)
      expect(apply_results.map { |result, _record| result[:outcome] }).to eq([:complete])
      stored = gatt_columns(address)
      expect(stored[:gatt_database_hash]).to eq(hash_a)

      2.times do |link|
        clock.advance(rate + 1)
        peer = walk(address, database)

        expect(asked_only_for_the_hash?(peer)).to be(true), "Link #{link + 2} sent #{peer.requests.map(&:pdu)}"
        expect(results).to be_empty
        expect(gatt_columns(address)).to eq(stored)
        expect(scanner.counters[:unchanged]).to eq(link + 1)
      end
      expect(debug_lines.grep("gatt: #{address} Database Hash unchanged: full Walk skipped").size).to eq(2)
    end

    it "retries a failed hash read once on the next Link, then walks in full" do
      database = database_with(hash: hash_a, battery: 0x64)
      walk(address, database)
      apply_results
      stored = gatt_columns(address)

      clock.advance(rate + 1)
      failed = walk(address, database) { |peer| peer.answer_with_error(1, 0x0E) }
      expect(asked_only_for_the_hash?(failed)).to be(true)
      expect(results).to be_empty
      expect(gatt_columns(address)).to eq(stored)
      expect(scanner.counters[:"hash-retry"]).to eq(1)
      expect(tracker.hash_retry_connect_due?(address)).to be(true)

      clock.advance(16)
      retried = walk(address, database) { |peer| peer.answer_with_error(1, 0x0E) }
      expect(walked_in_full?(retried)).to be(true)
      expect(apply_results.map { |result, _record| result[:outcome] }).to eq([:complete])
      expect(tracker.hash_retry_connect_due?(address)).to be(false)
      expect(scanner.counters[:"hash-retry"]).to eq(1)
    end

    it "walks in full when the hash has changed, storing and syncing the new values" do
      walk(address, database_with(hash: hash_a, battery: 0x64))
      apply_results
      clock.advance(rate + 1)

      peer = walk(address, database_with(hash: hash_b, battery: 0x32, device_name: "Sensor B"))
      expect(walked_in_full?(peer)).to be(true)
      applied = apply_results
      expect(applied.map { |result, _record| result[:outcome] }).to eq([:complete])

      record = applied.last.last
      expect(record.gatt_database_hash).to eq(hash_b)
      expect(record.gatt_device_name).to eq("Sensor B")
      expect(battery_values(address)).to eq(["32"])
      expect(record.stream_builder_data.keys).to include(:gatt_database_hash, :gatt_characteristics, :gatt_device_name)
    end

    it "walks a new private address in full on the same database, without waiting" do
      database = database_with(hash: hash_a, battery: 0x64)
      walk(address, database)
      rotated = resolvable_private_address
      device_row(rotated)

      expect(tracker.plan_for(rotated, clock.now, rate)).to eq([:full])
      peer = walk(rotated, database)
      expect(walked_in_full?(peer)).to be(true)
      outcomes = apply_results.map { |result, _record| [result[:address], result[:outcome]] }
      expect(outcomes).to eq([[address, :complete], [rotated, :complete]])
    end

    it "walks in full a device that went offline and came back" do
      database = database_with(hash: hash_a, battery: 0x64)
      walk(address, database)
      apply_results
      BlueHydra::Device.mark_offline(BlueHydra::Device.first(address: address))
      clock.advance(rate + 1)

      expect(walked_in_full?(walk(address, database))).to be(true)
    end

    it "walks in full again after a partial Walk" do
      database = database_with(hash: hash_a, battery: 0x64, device_name: "Sensor", device_name_error: 0x0E)
      walk(address, database)
      expect(apply_results.map { |result, _record| result[:outcome] }).to eq([:partial])
      clock.advance(rate + 1)

      expect(walked_in_full?(walk(address, database))).to be(true)
    end

    it "skips a device with no hash inside info_scan_rate and walks it in full after, with no retry" do
      database = database_with(hash: nil, battery: 0x64)
      walk(address, database)
      clock.advance(rate - 1)
      expect(scanner.handoff(address, BlueHydra::Mgmt::LE_RANDOM, source: :auto)).to eq(:skipped)
      clock.advance(2)

      expect(walked_in_full?(walk(address, database))).to be(true)
      expect(scanner.counters.fetch(:"hash-retry", 0)).to eq(0)
    end
  end

  # Runner#push_to_queue, the LE info-scan cadence that produces every Link.
  describe "the early retry Link" do
    let(:runner)  { BlueHydra::Runner.new }
    let(:address) { resolvable_private_address }
    let(:retry_interval) { BlueHydra::ConnectTracker::FAILED_RETRY_INTERVAL }

    around do |example|
      saved = BlueHydra.config["info_scan_rate"]
      BlueHydra.config["info_scan_rate"] = rate
      example.run
    ensure
      BlueHydra.config["info_scan_rate"] = saved
    end

    before do
      runner.query_history      = {}
      runner.le_info_scan_queue = Queue.new
      runner.info_scan_queue    = Queue.new
    end

    # The version was read and the walk ended hash-retry, +ago+ seconds back.
    def read(ago)
      connects = BlueHydra::ConnectTracker
      at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      connects.clock = -> { at - ago }
      connects.succeeded(address, :version)
      connects.walk_ended(address, :retry)
      connects.clock = connects::MONOTONIC
    end

    before do
      allow(runner).to receive(:gatt_scanner).and_return(double("scanner"))
    end

    it "enqueues a pending hash retry after FAILED_RETRY_INTERVAL, once" do
      tracker.request_hash_retry(address)
      read(retry_interval - 1)
      runner.push_to_queue(:le, address, "Random")
      expect(runner.le_info_scan_queue).to be_empty

      read(retry_interval + 1)
      runner.push_to_queue(:le, address, "Random")
      expect(runner.le_info_scan_queue.size).to eq(1)
      expect(runner.le_info_scan_queue.pop).to include(address: address, reason: :gatt)
      expect(tracker.hash_retry_connect_due?(address)).to be(false)

      runner.push_to_queue(:le, address, "Random")
      expect(runner.le_info_scan_queue).to be_empty
    end

    it "is not spent by a classic info scan" do
      tracker.request_hash_retry(address)
      runner.push_to_queue(:classic, address)
      expect(runner.info_scan_queue.size).to eq(1)
      expect(tracker.hash_retry_connect_due?(address)).to be(true)
    end
  end
end
