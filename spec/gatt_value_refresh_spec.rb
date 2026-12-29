require 'spec_helper'
require 'stringio'
require 'blue_hydra/gatt_scanner'
require 'blue_hydra/gatt_tracker'
require 'blue_hydra/gatt_walker'
require_relative 'support/fake_att_peer'

# What a Link to a device whose Database Hash still matches reads, and what
# the Device then stores. The hash covers the GATT layout, not the values, so
# such a Link re-reads at their stored handles the values the last complete
# Walk read, except the Generic Access link-configuration values and the
# Generic Attribute ones other than Server Supported Features, and the Device
# patches them into its stored entries.
#
# The scanner, tracker and walker are the real ones; each Walk runs on a
# FakeAttPeer sharing the scanner's fake clock, and its result is applied to a
# Device row on this thread, the only one using the in-memory database.
describe "GATT value re-reads while the Database Hash matches" do
  let(:rate)     { 600 }
  let(:hash_a)   { "00112233445566778899aabbccddeeff" }
  let(:read_all) { true }
  let(:clock)    { FakeClock.new }
  let(:results)  { Queue.new }
  let(:cui_name_queue) { Queue.new }
  let(:codec)    { BlueHydra::AttCodec }
  let(:tracker)  { BlueHydra::GattTracker }
  let(:hash_request) do
    codec::ReadByTypeRequest.new(start_handle: 0x0001, end_handle: 0xFFFF, uuid: codec.uuid16(0x2B2A))
  end
  let(:primary_request) do
    codec::ReadByGroupTypeRequest.new(start_handle: 0x0001, end_handle: 0xFFFF, uuid: codec.uuid16(0x2800))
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
    BlueHydra::GattScanner.new(hci_index: 0, result_queue: results, cui_name_queue: cui_name_queue,
                               link_up: ->(_address) { now.now }, local_identity: -> { ["02:00:15:00:00:41", BlueHydra::Mgmt::LE_PUBLIC] },
                               walk_parallel: 1, walk_timeout: 10, read_all: read_all, info_scan_rate: rate,
                               tracker: tracker, walker_class: walkers, clock: clock)
  end

  # Fresh synthetic static random addresses for every example: the in-memory
  # database lives for the whole run.
  serials = (1..).each
  define_method(:next_serial) { serials.next }

  def static_random_address
    n = next_serial
    format("C6:5A:00:7D:%02X:%02X", n / 256, n % 256)
  end

  let(:address) { static_random_address }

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
    device_row(address)
  end

  after do
    tracker.reset!
    BlueHydra::ConnectTracker.reset!
  end

  def debug_lines
    @log_mutex.synchronize { @debug.dup }
  end

  def device_row(row_address)
    BlueHydra::Device.new.tap do |device|
      device.address = row_address
      device.status  = "online"
      device.le_mode = true
      device.save
    end
  end

  def gatt_columns(row_address = address)
    BlueHydra::Device.first(address: row_address).values.slice(*BlueHydra::Device::GATT_COLUMNS)
  end

  def stored_entries(row_address = address)
    BlueHydra::GattCharacteristics.parse(gatt_columns(row_address)[:gatt_characteristics])
  end

  def stored_entry(uuid16, row_address = address)
    stored_entries(row_address).find { |entry| entry[:uuid].end_with?(format("(0x%04x)", uuid16)) }
  end

  # Generic Access with Device Name, Appearance and RPA Only; Generic
  # Attribute with the Database Hash (when given), Client Supported Features
  # and Server Supported Features; Device Information with Firmware Revision;
  # Battery with a Battery Level in percent, through its Presentation Format.
  # The layout is the same whatever the values, so the handles are too.
  def sensor_database(hash:, battery:, device_name: "Sensor A", firmware: "1.0", battery_read_error: nil)
    GattDatabase.build do
      primary 0x1800 do
        characteristic 0x2A00, value: device_name
        characteristic 0x2A01, value: [0xC1, 0x03]
        characteristic 0x2AC9, value: [0x00]
      end
      primary 0x1801 do
        characteristic 0x2B2A, value: [hash].pack("H*") if hash
        characteristic 0x2B29, value: [0x00]
        characteristic 0x2B3A, value: [0x01]
      end
      primary 0x180A do
        characteristic 0x2A26, value: firmware
      end
      primary 0x180F do
        characteristic 0x2A19, props: [:read, :notify], value: [battery], read_error: battery_read_error do
          descriptor 0x2904, value: [0x04, 0x00, 0xAD, 0x27, 0x01, 0x00, 0x00]
        end
      end
    end
  end

  # A database whose every readable value is one a matching Link leaves
  # alone: RPA Only in Generic Access, and the Database Hash and Client
  # Supported Features in Generic Attribute.
  def database_with_nothing_to_reread(hash:)
    GattDatabase.build do
      primary(0x1800) { characteristic 0x2AC9, value: [0x00] }
      primary 0x1801 do
        characteristic 0x2B2A, value: [hash].pack("H*")
        characteristic 0x2B29, value: [0x00]
      end
    end
  end

  def handle_in(database, uuid16)
    database.characteristics.find { |char| char.uuid == codec.uuid16(uuid16) }.value_handle
  end

  # The value handles of +uuids+ in +database+, ascending.
  def handles_in(database, *uuids)
    uuids.map { |uuid16| handle_in(database, uuid16) }.sort
  end

  # A handoff of +row_address+ that starts a Walk on a peer serving
  # +database+, the block scripting the peer first; returns the peer once the
  # Walk has been counted.
  def walk(database, row_address = address)
    peer = FakeAttPeer.new(database, clock: clock)
    yield peer if block_given?
    peers << peer
    expect(scanner.handoff(row_address, BlueHydra::Mgmt::LE_RANDOM, source: :auto)).to eq(:attempted)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    until scanner.in_flight.zero?
      raise "the Walk of #{row_address} did not end within 2 s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
    expect(peer.violations).to be_empty
    peer
  end

  # The next Link to the address, once the last finish record has aged.
  def next_link(database, row_address = address, &script)
    clock.advance(rate + 1)
    walk(database, row_address, &script)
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

  def outcomes_applied
    apply_results.map { |result, _record| result[:outcome] }
  end

  def read_handles(peer)
    peer.requests.map(&:pdu).grep(codec::ReadRequest).map(&:handle)
  end

  def walked_in_full?(peer)
    peer.requests.map(&:pdu).include?(primary_request)
  end

  def drain(queue)
    items = []
    items << queue.pop until queue.empty?
    items
  end

  it "re-reads every value the complete Walk read at its stored handle while the hash matches, and ends refreshed" do
    database = sensor_database(hash: hash_a, battery: 0x64)
    walk(database)
    expect(outcomes_applied).to eq([:complete])

    peer = next_link(database)
    reread = handles_in(database, 0x2A00, 0x2A01, 0x2B3A, 0x2A26, 0x2A19)
    expect(peer.requests.map(&:pdu))
      .to eq([codec::ExchangeMtuRequest.new(mtu: 517), hash_request, *reread.map { |h| codec::ReadRequest.new(handle: h) }])
    expect(walked_in_full?(peer)).to be(false)
    expect(scanner.counters[:refreshed]).to eq(1)
    expect(debug_lines)
      .to include("gatt: #{address} Database Hash unchanged: full Walk skipped, re-reading 5 value(s)")
  end

  it "leaves out the Generic Access link-configuration values and every Generic Attribute value but " \
     "Server Supported Features" do
    database = sensor_database(hash: hash_a, battery: 0x64)
    walk(database)
    apply_results

    read = read_handles(next_link(database))
    expect(read).not_to include(*handles_in(database, 0x2AC9, 0x2B29, 0x2B2A))
    expect(read.count(handle_in(database, 0x2B3A))).to eq(1)
  end

  context "with gatt_read_all false" do
    let(:read_all) { false }

    it "re-reads only the Identity_Set values, the only values the complete Walk read" do
      database = sensor_database(hash: hash_a, battery: 0x64)
      walk(database)
      apply_results

      expect(read_handles(next_link(database))).to eq(handles_in(database, 0x2A00, 0x2A01, 0x2A26))
    end
  end

  it "updates the identity columns and the CUI NAME cell from the re-read identity values" do
    walk(sensor_database(hash: hash_a, battery: 0x64))
    apply_results
    name_entry = stored_entry(0x2A00)
    expect(name_entry).to include(value: "Sensor A", value_encoding: "identity")

    next_link(sensor_database(hash: hash_a, battery: 0x64, device_name: "Sensor B", firmware: "1.1"))
    expect(outcomes_applied).to eq([:refreshed])

    columns = gatt_columns
    expect(columns[:gatt_device_name]).to eq("Sensor B")
    expect(columns[:gatt_firmware_revision]).to eq("1.1")
    expect(stored_entry(0x2A00)).to eq(name_entry.merge(value: "Sensor B"))
    expect(drain(cui_name_queue)).to eq([[address, "Sensor A"], [address, "Sensor B"]])
  end

  it "patches the re-read values into the stored entries, decoded with the kept Presentation Format" do
    walk(sensor_database(hash: hash_a, battery: 0x64))
    apply_results
    first_entries = stored_entries
    battery_at = first_entries.index { |entry| entry[:uuid].end_with?("(0x2a19)") }
    expect(first_entries[battery_at])
      .to include(value: "100", value_encoding: "format:uint8;unit:0x27ad", raw_hex: "64")

    next_link(sensor_database(hash: hash_a, battery: 0x32))
    expect(outcomes_applied).to eq([:refreshed])

    expected = first_entries.dup
    expected[battery_at] = first_entries[battery_at].merge(value: "50", raw_hex: "32")
    expect(stored_entries).to eq(expected)
    expect(stored_entry(0x2A19)).to include(value: "50", value_encoding: "format:uint8;unit:0x27ad", raw_hex: "32")
  end

  it "syncs gatt_characteristics, the whole list, only when a re-read value changed" do
    database = sensor_database(hash: hash_a, battery: 0x64)
    walk(database)
    apply_results
    text = gatt_columns[:gatt_characteristics]

    next_link(database)
    expect(scanner.counters[:refreshed]).to eq(1)
    applied = apply_results
    expect(applied.map { |result, _record| result[:outcome] }).to eq([:refreshed])
    unchanged = applied.last.last
    # last_seen moves only when the wall clock has, so it may or may not be dirty
    expect(Array(unchanged.filthy_attributes) - [:last_seen]).to eq([])
    expect(unchanged.stream_builder_data.keys & BlueHydra::Device::GATT_COLUMNS).to eq([])
    expect(gatt_columns[:gatt_characteristics]).to eq(text)

    next_link(sensor_database(hash: hash_a, battery: 0x32))
    changed = apply_results.last.last
    expect(changed.filthy_attributes).to include(:gatt_characteristics)
    shipped = changed.stream_builder_data[:gatt_characteristics]
    expect(shipped.size).to eq(database.characteristics.size)
    expect(shipped).to eq(JSON.parse(gatt_columns[:gatt_characteristics]))
  end

  it "walks in full on the same bearer when a re-read gets no value, then re-reads the rest on the next Link" do
    walk(sensor_database(hash: hash_a, battery: 0x64))
    apply_results

    refused = sensor_database(hash: hash_a, battery: 0x64, battery_read_error: 0x05)
    peer = next_link(refused)
    pdus = peer.requests.map(&:pdu)
    battery_read = pdus.index(codec::ReadRequest.new(handle: handle_in(refused, 0x2A19)))
    expect(battery_read).to eq(6)
    expect(pdus[battery_read + 1]).to eq(primary_request)
    expect(pdus.grep(codec::ExchangeMtuRequest).size).to eq(1)
    expect(peer.open_count).to eq(1)
    expect(outcomes_applied).to eq([:complete])
    expect(stored_entry(0x2A19)).to include(read_status: "protected", error_code: 5)
    expect(scanner.counters).to include(complete: 2, refreshed: 0, "hash-retry": 0)
    expect(tracker.hash_retry_connect_due?(address)).to be(false)

    again = next_link(refused)
    expect(read_handles(again)).to eq(handles_in(refused, 0x2A00, 0x2A01, 0x2B3A, 0x2A26))
    expect(walked_in_full?(again)).to be(false)
    expect(scanner.counters[:refreshed]).to eq(1)
  end

  it "discards what was re-read when the Link drops mid-refresh, and reads it again on the next Link" do
    walk(sensor_database(hash: hash_a, battery: 0x64))
    apply_results
    stored = gatt_columns
    renamed = sensor_database(hash: hash_a, battery: 0x64, device_name: "Sensor B")

    # the exchange, the hash and Device Name are answered; Appearance is lost
    dropped = next_link(renamed) { |peer| peer.drop_link_after(3) }
    expect(read_handles(dropped)).to eq(handles_in(renamed, 0x2A00, 0x2A01))
    expect(scanner.counters[:disconnected]).to eq(1)
    apply_results
    expect(gatt_columns).to eq(stored)
    expect(tracker.resume_state(address)).to be_nil

    next_link(renamed)
    expect(outcomes_applied).to eq([:refreshed])
    expect(gatt_columns[:gatt_device_name]).to eq("Sensor B")
    expect(stored_entry(0x2A00)).to include(value: "Sensor B")
  end

  # The fake runner carries everything render_cui reads.
  let(:cui_runner_class) do
    Class.new do
      attr_accessor :cui_status, :scanner_status, :result_queue, :info_scan_queue, :l2ping_queue,
                    :query_history, :processing_speed, :stunned, :mgmt, :le_direct_pending, :gatt_scanner
      alias_method :listening_mgmt, :mgmt

      def initialize
        @cui_status       = {}
        @scanner_status   = {}
        @result_queue     = Queue.new
        @info_scan_queue  = Queue.new
        @l2ping_queue     = Queue.new
        @query_history    = {}
        @processing_speed = 1.0
        @stunned          = false
      end

      def results_waiting
        result_queue.length
      end
    end
  end

  # The debug CUI's GATT line for +gatt_scanner+, as name => count. Fails if
  # render_cui rescued anything, which would otherwise read as a missing line.
  def rendered_gatt_counts(gatt_scanner)
    runner = cui_runner_class.new.tap { |r| r.gatt_scanner = gatt_scanner }
    rescued = []
    allow(BlueHydra.logger).to receive(:error) { |message| rescued << message }
    saved_level = BlueHydra.config["log_level"]
    saved_stdout = $stdout
    BlueHydra.config["log_level"] = "debug"
    $stdout = StringIO.new
    begin
      BlueHydra::CliUserInterface.new(runner)
                                 .render_cui(40, 0, :_seen, "ascending",
                                             %i[_seen vers address rssi name manuf type range], :disabled)
      screen = $stdout.string
    ensure
      $stdout = saved_stdout
      BlueHydra.config["log_level"] = saved_level
    end
    expect(rescued).to eq([])
    lines = screen.gsub(/\e\[[0-9;?]*[A-Za-z]/, "").split("\n").grep(/\AGATT: /)
    expect(lines.size).to eq(1)
    lines.first.delete_prefix("GATT: ").split(", ").to_h do |pair|
      name, count = pair.split(": ")
      [name, Integer(count)]
    end
  end

  it "counts refreshed in its own counter, balanced with attempted on the debug GATT line" do
    sensor   = sensor_database(hash: hash_a, battery: 0x64)
    plain    = database_with_nothing_to_reread(hash: hash_a)
    no_reads = static_random_address
    device_row(no_reads)
    walk(sensor)
    walk(plain, no_reads)
    next_link(sensor)
    walk(plain, no_reads)
    apply_results

    counts = rendered_gatt_counts(scanner)
    expect(counts).to include("refreshed" => 1, "unchanged" => 1, "complete" => 2, "attempted" => 4)
    outcome_sum = BlueHydra::GattScanner::OUTCOMES.sum { |outcome| counts.fetch(outcome.to_s) }
    expect(counts["attempted"]).to eq(counts["in-flight"] + outcome_sum)
  end

  it "walks in full a device back from offline, then re-reads again" do
    database = sensor_database(hash: hash_a, battery: 0x64)
    walk(database)
    apply_results
    BlueHydra::Device.mark_offline(BlueHydra::Device.first(address: address))

    expect(walked_in_full?(next_link(database))).to be(true)
    expect(outcomes_applied).to eq([:complete])
    again = next_link(database)
    expect(walked_in_full?(again)).to be(false)
    expect(read_handles(again)).to eq(handles_in(database, 0x2A00, 0x2A01, 0x2B3A, 0x2A26, 0x2A19))
    expect(scanner.counters[:refreshed]).to eq(1)
  end

  it "reads only the hash, and ends unchanged, when the complete Walk read nothing due for a re-read" do
    database = database_with_nothing_to_reread(hash: hash_a)
    walk(database)
    apply_results
    stored = gatt_columns

    peer = next_link(database)
    expect(peer.requests.map(&:pdu)).to eq([codec::ExchangeMtuRequest.new(mtu: 517), hash_request])
    expect(results).to be_empty
    expect(gatt_columns).to eq(stored)
    expect(scanner.counters[:unchanged]).to eq(1)
    expect(debug_lines).to include("gatt: #{address} Database Hash unchanged: full Walk skipped")
  end

  it "walks a device with no hash in full on every info_scan_rate Link" do
    walk(sensor_database(hash: nil, battery: 0x64))
    apply_results
    expect(stored_entry(0x2A19)).to include(value: "100")

    peer = next_link(sensor_database(hash: nil, battery: 0x32))
    expect(walked_in_full?(peer)).to be(true)
    expect(outcomes_applied).to eq([:complete])
    expect(stored_entry(0x2A19)).to include(value: "50", raw_hex: "32")
  end
end
