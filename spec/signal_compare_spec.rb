require 'spec_helper'
require 'rantly/rspec_extensions'

describe BlueHydra::SignalCompare do
  before do
    @config = BlueHydra.config.dup
    BlueHydra.config["bt_device"] = "hci1"
    BlueHydra.config["bt_connect_device"] = "hci2"
    @events = []
    @logged = []
    allow(BlueHydra).to receive(:send_event) { |_, event| @events << event }
    %i[info warn].each { |level| allow(BlueHydra.logger).to receive(level) { |line| @logged << line } }
    described_class.reset
    @now = 1000.0
  end

  after do
    BlueHydra.config.replace(@config)
    described_class.reset
  end

  def address(number)
    format("02:00:00:00:00:%02X", number)
  end

  # Both adapters hear devices +numbers+, the listener +difference+ dB stronger.
  def both_hear(numbers, difference, apart: 1)
    numbers.each do |number|
      described_class.connector_heard(address(number), -60 - number, @now)
      described_class.listener_heard(address(number), -60 - number + difference, @now + apart)
    end
    @now += 5
  end

  def status
    described_class.status(@now)
  end

  def keys
    @events.map { |event| event[:key] }
  end

  it "has no result until it has compared 8 devices" do
    both_hear(1..7, -20)
    expect(status.to_h).to eq(devices: 7, difference: nil, warning: nil)
    expect(@events).to eq([])
    both_hear([8], -20)
    expect(status.to_h).to eq(devices: 8, difference: -20.0, warning: :listener_weaker)
  end

  it "warns from 6 dB, once, and suggests the swap when the connector hears better" do
    both_hear(1..10, -5)
    expect(status.warning).to be_nil
    described_class.reset
    3.times { both_hear(1..10, -6) }
    expect(keys).to eq(%w[blue_hydra_adapters_mismatch blue_hydra_better_adapter])
    expect(@events.map { |event| event[:severity] }.uniq).to eq(["WARN"])
    expect(@logged.size).to eq(1)
    expect(described_class.warning_lines).to eq(
      ["ADAPTERS DO NOT MATCH: hci1 hears devices 6 dB weaker than hci2",
       "Check its antenna, its position, or the adapter itself.",
       "hci2 IS THE BETTER ONE FOR DISCOVERY. Set bt_device: hci2 and bt_connect_device: hci1, then restart."]
    )
  end

  it "does not suggest a swap when the better adapter listens already" do
    both_hear(1..10, 12)
    expect(status.warning).to eq(:connector_weaker)
    expect(keys).to eq(%w[blue_hydra_adapters_mismatch])
    expect(described_class.warning_lines.first).to eq("ADAPTERS DO NOT MATCH: hci2 hears devices 12 dB weaker than hci1")
    expect(described_class.warning_lines.join).not_to include("BETTER")
  end

  it "says so when the models differ" do
    described_class.rough = true
    both_hear(1..10, 12)
    expect(described_class.warning_lines.last).to include("different models", "rough comparison")
  end

  it "keeps the warning between 4 and 6 dB and clears it below 4, with one event" do
    both_hear(1..10, -8)
    10.times { both_hear(1..10, -5) }
    expect(status.warning).to eq(:listener_weaker)
    10.times { both_hear(1..10, -3) }
    expect(status.warning).to be_nil
    expect(described_class.warning_lines).to eq([])
    expect(keys.last).to eq("blue_hydra_adapters_match")
    expect(keys.size).to eq(3)
  end

  it "compares only what both hear within 10 s of each other, either one first" do
    both_hear(1..10, -20, apart: 11)
    expect(status.devices).to eq(0)
    described_class.listener_heard(address(1), -70, @now + 100)
    described_class.connector_heard(address(1), -60, @now + 109)
    expect(described_class.status(@now + 110).devices).to eq(1)
  end

  it "is not misled by one odd device" do
    both_hear(1..8, 0)
    both_hear([9], -45)
    expect(status.difference.abs).to be < 1
    expect(status.warning).to be_nil
  end

  it "goes by the latest 20 devices, none older than 15 minutes" do
    both_hear(1..20, -20)
    both_hear(21..40, 0)
    expect(status.to_h).to eq(devices: 20, difference: 0.0, warning: nil)
    expect(described_class.status(@now + 901).devices).to eq(0)
  end

  it "keeps a warning when there is nobody left to compare" do
    both_hear(1..10, -12)
    expect(described_class.status(@now + 901).to_h).to eq(devices: 0, difference: -12.0, warning: :listener_weaker)
  end

  # Property 1: whatever the readings, the difference is within the range of the
  # differences given, and what is remembered stays bounded.
  it "stays within the readings and bounded" do
    property_of {
      Array.new(range(1, 120)) { [range(0, 90), range(-30, 30), range(0, 12)] }
    }.check(200) do |readings|
      described_class.reset
      now = 0.0
      readings.each do |number, difference, apart|
        described_class.connector_heard(address(number), -70, now)
        described_class.listener_heard(address(number), -70 + difference, now += apart)
      end
      status = described_class.status(now)
      expect(status.devices).to be <= described_class::DEVICES, readings.inspect
      next unless status.difference
      expect(status.difference).to be_between(*readings.map { |reading| reading[1] }.minmax), readings.inspect
    end
  end
end
