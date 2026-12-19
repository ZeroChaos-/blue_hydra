require 'spec_helper'
require_relative 'support/btmon_replay_harness'
require_relative '../ci/vhci/peers'

# Replays spec/fixtures/btmon_vhci_e2e.log, cut from a spec/vhci/e2e_spec.rb run
# against the emulated peers in ci/vhci/peers.rb (BlueZ 5.88 btmon, see the
# fixture's README), through the shipped BtmonHandler, Chunker and Parser. It is
# current btmon's output for every kind of peer the vhci tier emulates,
# including a classic info scan, so format drift in a new btmon shows up here on
# every distro, with or without a controller.
describe "btmon_vhci_e2e.log replay (BtmonHandler -> Chunker -> Parser)" do
  include BtmonReplayHarness

  let(:fixture_lines) { File.readlines(File.expand_path('../fixtures/btmon_vhci_e2e.log', __FILE__)) }
  let(:tracker)       { BlueHydra::CliUserInterfaceTracker }
  let(:counters) do
    %i[truncation_detected_count multi_address_chunk_count multi_unique_address_chunk_count
       zero_address_chunk_count handle_mapped_count handle_unmapped_count]
  end

  before do
    @orig_debug  = BlueHydra.config["chunker_debug"]
    @orig_ignore = BlueHydra.config["ignore_mac"]
    BlueHydra.config["chunker_debug"] = false
    BlueHydra.config["ignore_mac"]    = []
    allow(BlueHydra).to receive(:chunk_logger).and_return(double("chunk_logger", info: nil))
    allow(BlueHydra).to receive(:send_event)
    allow(BlueHydra.logger).to receive(:warn)
  end

  after do
    BlueHydra.config["chunker_debug"] = @orig_debug
    BlueHydra.config["ignore_mac"]    = @orig_ignore
  end

  def replay
    before  = counters.to_h { |c| [c, tracker.send(c)] }
    raw     = handler_replay(fixture_lines)
    chunks  = chunk(raw.map(&:dup))
    results = parse(chunks)
    [raw, chunks, results, counters.to_h { |c| [c, tracker.send(c) - before[c]] }]
  end

  def device(results, &match)
    found = results.group_by { |r| (r[:address] || []).first }.select { |_a, rs| rs.any?(&match) }
    expect(found.size).to eq(1), "devices matching: #{found.keys}"
    rs = found.values.first
    Hash.new { |h, k| h[k] = rs.flat_map { |r| r[k] || [] }.uniq }
  end

  it "chunks one device per chunk with nothing discarded: 211 messages, 208 chunks" do
    raw, chunks, results, delta = replay

    expect(raw.size).to eq(211)
    expect(chunks.size).to eq(208)
    expect(results.map { |r| (r[:address] || []).uniq.size }).to all(eq(1))
    expect(delta.values).to all(eq(0))
  end

  it "reads the classic phone's name, version and features from the info scan" do
    phone = device(replay[2]) { |r| r[:address] == ["00:AA:01:05:00:05"] }
    expect(phone[:name]).to eq(["bh-vhci-phone"])
    expect(phone[:lmp_version]).to eq(["Bluetooth 5.2 (0x0b) - Subversion 0 (0x0000)"])
    expect(phone[:classic_minor_class]).to eq(["Smart phone"])
    expect(phone[:classic_features_bitmap]).to include(["0", "0xa7 0x08 0x08 0xc6 0xd8 0x1f 0x7b 0x83"])
    expect(phone[:classic_features].join(", ")).to include("3 slot packets")
    expect(phone[:le_mode]).to be_empty
  end

  it "reads the dual-mode peer on both transports" do
    dual = device(replay[2]) { |r| r[:address] == ["00:AA:01:06:00:06"] }
    expect(dual[:name]).to eq(["bh-vhci-dual"])
    expect(dual[:classic_mode]).to eq([true])
    expect(dual[:le_mode]).to eq([true])
    expect(dual[:classic_minor_class]).to eq(["Laptop"])
    expect(dual[:le_features].join(", ")).to include("LE 2M PHY")
  end

  it "reads the GATT peer's advertising, version and LE features" do
    gatt = device(replay[2]) { |r| r[:address] == ["00:AA:01:01:00:01"] }
    expect(gatt[:name]).to eq(["bh-vhci-gatt"])
    expect(gatt[:lmp_version]).to eq(["Bluetooth 5.2 (0x0b) - Subversion 0 (0x0000)"])
    expect(gatt[:manufacturer]).to eq(["The Linux Foundation (1521)"])
    expect(gatt[:le_features_bitmap]).to include(["0", "0x40 0x39 0x00 0xf3 0x01 0x00 0x00 0x00"])
  end

  it "reads the iBeacon, the privacy peer and the extended advertiser" do
    results = replay[2]
    beacon = device(results) { |r| r[:le_proximity_uuid] == [VhciPeers::IBEACON_UUID] }
    expect(beacon[:le_major_num]).to eq([VhciPeers::IBEACON_MAJOR])
    expect(beacon[:le_minor_num]).to eq([VhciPeers::IBEACON_MINOR])

    rpa = device(results) { |r| (r[:company] || []).any? { |c| c.include?("(#{VhciPeers::TEST_COMPANY})") } }
    expect(rpa[:le_random_address_type]).to eq(["(Resolvable)"])

    ext = device(results) { |r| r[:name] == ["bh-vhci-ext"] }
    expect(ext[:le_random_address_type]).to eq(["(Non-Resolvable)"])
  end
end
