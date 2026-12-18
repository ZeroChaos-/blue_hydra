require 'spec_helper'
require_relative 'support/btmon_replay_harness'

# Replays spec/fixtures/btmon.stdout, a 2015 capture from BlueZ 5.35's btmon,
# through the shipped BtmonHandler, Chunker and Parser. That btmon prints every
# handle-carrying event as a bare "Handle: N" with no address, so this is the
# capture that exercises the chunker's handle map (TODO item 3(b)). Without the
# map its 29 handle-only chunk starts carried no address: 28 were discarded as
# zero-address and the last is the final message, which is never flushed.
describe "btmon.stdout replay (BtmonHandler -> Chunker -> Parser)" do
  include BtmonReplayHarness

  let(:fixture_lines) { File.readlines(File.expand_path('../fixtures/btmon.stdout', __FILE__)) }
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

  it "attributes every handle-only event: 41 messages, 40 single-device chunks, nothing discarded" do
    raw, chunks, results, delta = replay

    expect(raw.size).to eq(41)
    expect(chunks.size).to eq(40)
    expect(results.map { |r| (r[:address] || []).uniq.size }).to all(eq(1))

    # 601 header lines carry btmon's ".." truncation marker: the capture was
    # taken at a narrow width, which shortens names but keeps the codes
    expect(delta).to eq(
      truncation_detected_count:        601,
      multi_address_chunk_count:        0,
      multi_unique_address_chunk_count: 0,
      zero_address_chunk_count:         0,
      handle_mapped_count:              29,
      handle_unmapped_count:            0
    )
  end

  # the device spec/runner_spec.rb checks, connected twice on handle 256
  it "carries the classic device's LMP version and features from its handle-only events" do
    _raw, _chunks, results, _delta = replay
    device = results.select { |r| (r[:address] || []).include?("B3:3F:CA:F3:DE:AD") }

    expect(device.flat_map { |r| r[:lmp_version] || [] })
      .to eq(["Bluetooth 4.1 (0x07) - Subversion 16653 (0x410d)"] * 2)
    expect(device.flat_map { |r| r[:classic_features] || [] }.join(", ")).to include("3 slot packets")
  end
end
