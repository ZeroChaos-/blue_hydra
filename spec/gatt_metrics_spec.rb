require 'spec_helper'

module GattMetricsHarness
  # What the scanner and the Link counters offer GattMetrics, set by hand.
  Scanner    = Struct.new(:counters, :in_flight, :oldest_walk_age, :walk_cost)
  LinkCounts = Struct.new(:auto_connect_connected_count, :le_direct_connected_count, :le_direct_conn_limit_count)

  # Every series, with its dimensions, as the alarms and dashboards name them.
  SERIES = [
    *%w[complete partial protected unchanged refreshed hash-retry busy timeout disconnected error]
      .map { |outcome| ["gatt_walks", { "outcome" => outcome }] },
    *%w[attempted skipped deferred].map { |result| ["gatt_handoffs", { "result" => result }] },
    ["le_links_up", {}], ["gatt_scan_enabled", {}], ["gatt_walks_in_flight", {}],
    ["gatt_walk_oldest_age_seconds", {}],
    ["gatt_list_bytes_synced", { "cause" => "walk" }], ["gatt_list_bytes_synced", { "cause" => "refresh" }],
    ["gatt_lists_capped", {}],
    ["gatt_walk_ms", {}], ["gatt_requests", {}], ["gatt_refresh_fallthrough", {}], ["le_direct_conn_limit", {}]
  ].freeze
end

describe BlueHydra::GattMetrics do
  let(:series)  { GattMetricsHarness::SERIES }
  let(:zero)    { BlueHydra::GattScanner::ZERO_COUNTERS }
  let(:no_cost) { { duration_ms: 0, requests: 0, refresh_fallthrough: 0 } }
  let(:scanner) { GattMetricsHarness::Scanner.new(zero.dup, 0, 0.0, no_cost) }
  let(:links)   { GattMetricsHarness::LinkCounts.new(0, 0, 0) }
  let(:metrics) { described_class.new(scanner: -> { scanner }, gatt_scan_enabled: -> { true }, links: links) }

  before do
    allow(described_class).to receive(:list_counts)
      .and_return(list_bytes_walk: 0, list_bytes_refresh: 0, lists_capped: 0)
  end

  def value(datapoints, name, dimension = {})
    dimensions = dimension.map do |dimension_name, dimension_value|
      { "name" => dimension_name, "value" => dimension_value }
    end
    found = datapoints.select { |point| point[:name] == name && point[:dimensions] == dimensions }
    raise "#{name} #{dimension} published #{found.size} times" unless found.size == 1

    found.first[:value]
  end

  it "publishes every GATT series with its dimensions on every call" do
    expect(series.size).to eq(24)
    2.times do
      datapoints = metrics.call
      published = datapoints.map do |point|
        [point[:name], point[:dimensions].to_h { |dimension| [dimension["name"], dimension["value"]] }]
      end
      expect(published).to match_array(series)
      expect(datapoints.map { |point| point[:value] }).to all(be_an(Integer))
    end
  end

  it "reports Walk outcomes and handoffs as the change since the previous call" do
    scanner.counters = zero.merge(attempted: 5, complete: 3, error: 1, skipped: 2)
    first = metrics.call
    scanner.counters = zero.merge(attempted: 9, complete: 4, error: 1, skipped: 2, deferred: 6)
    second = metrics.call

    expect(value(first, "gatt_handoffs", "result" => "attempted")).to eq(5)
    expect(value(first, "gatt_walks", "outcome" => "complete")).to eq(3)
    expect(value(first, "gatt_walks", "outcome" => "error")).to eq(1)
    expect(value(second, "gatt_handoffs", "result" => "attempted")).to eq(4)
    expect(value(second, "gatt_walks", "outcome" => "complete")).to eq(1)
    expect(value(second, "gatt_walks", "outcome" => "error")).to eq(0)
    expect(value(second, "gatt_handoffs", "result" => "skipped")).to eq(0)
    expect(value(second, "gatt_handoffs", "result" => "deferred")).to eq(6)
  end

  it "reports a counter that went down whole, as a new scanner" do
    scanner.counters = zero.merge(attempted: 7, complete: 7)
    metrics.call
    scanner.counters = zero.merge(attempted: 2, complete: 1)
    datapoints = metrics.call

    expect(value(datapoints, "gatt_handoffs", "result" => "attempted")).to eq(2)
    expect(value(datapoints, "gatt_walks", "outcome" => "complete")).to eq(1)
  end

  it "publishes zeros and gatt_scan_enabled 0 with gatt_scan off and no scanner" do
    datapoints = described_class.new(gatt_scan_enabled: -> { false }, links: links).call

    expect(datapoints.size).to eq(series.size)
    expect(datapoints.map { |point| point[:value] }).to all(eq(0))
  end

  it "publishes gatt_scan_enabled 1 and zero counts before the scanner is built" do
    built = nil
    metrics = described_class.new(scanner: -> { built }, gatt_scan_enabled: -> { true }, links: links)
    datapoints = metrics.call

    expect(value(datapoints, "gatt_scan_enabled")).to eq(1)
    expect(datapoints.reject { |point| point[:name] == "gatt_scan_enabled" }.map { |point| point[:value] })
      .to all(eq(0))

    built = scanner
    scanner.counters = zero.merge(attempted: 1)
    expect(value(metrics.call, "gatt_handoffs", "result" => "attempted")).to eq(1)
  end

  it "counts LE Links from both connect paths" do
    tracker = BlueHydra::CliUserInterfaceTracker
    metrics = described_class.new(scanner: -> { scanner })
    metrics.call
    tracker.increment_auto_connect_connected_count
    2.times { tracker.increment_le_direct_connected_count }

    expect(value(metrics.call, "le_links_up")).to eq(3)
    expect(value(metrics.call, "le_links_up")).to eq(0)
  end

  it "reports the in-flight count and the oldest Walk's age in whole seconds" do
    scanner.in_flight       = 2
    scanner.oldest_walk_age = 181.9
    datapoints = metrics.call

    expect(value(datapoints, "gatt_walks_in_flight")).to eq(2)
    expect(value(datapoints, "gatt_walk_oldest_age_seconds")).to eq(181)
  end

  # The first call is held after reading the counters while a second call
  # runs and the counters move on. Unserialised, the second would report the
  # whole change and the first, resuming with its older and now lower
  # reading, would report it again as a restarted counter.
  it "reports each change once when two threads call at the same time" do
    held    = Queue.new
    release = Queue.new
    calls   = 0
    scanner.counters = zero.merge(complete: 5)
    scanner.define_singleton_method(:oldest_walk_age) do
      if (calls += 1) == 1
        held << true
        release.pop
      end
      0.0
    end

    first = Thread.new { metrics.call }
    held.pop
    scanner.counters = zero.merge(complete: 8)
    second = Thread.new { metrics.call }
    second.join(0.3)
    release << true
    reported = [first, second].sum { |thread| value(thread.value, "gatt_walks", "outcome" => "complete") }

    expect(reported).to eq(8)
  end

  it "reports list bytes per cause and capped stores as changes" do
    allow(described_class).to receive(:list_counts).and_call_original
    metrics.call
    described_class.record_list_stored(cause: :walk, bytes: 1_200)
    described_class.record_list_stored(cause: :refresh, bytes: 300)
    described_class.record_list_stored(cause: :walk, bytes: 50)
    described_class.record_list_capped
    datapoints = metrics.call

    expect(value(datapoints, "gatt_list_bytes_synced", "cause" => "walk")).to eq(1_250)
    expect(value(datapoints, "gatt_list_bytes_synced", "cause" => "refresh")).to eq(300)
    expect(value(datapoints, "gatt_lists_capped")).to eq(1)
    expect(value(metrics.call, "gatt_list_bytes_synced", "cause" => "walk")).to eq(0)
  end

  it "reports Walk cost and controller connection-limit refusals as changes" do
    metrics = described_class.new(scanner: -> { scanner })
    scanner.walk_cost = { duration_ms: 2_500, requests: 40, refresh_fallthrough: 1 }
    first = metrics.call
    scanner.walk_cost = { duration_ms: 9_000, requests: 47, refresh_fallthrough: 1 }
    2.times { BlueHydra::CliUserInterfaceTracker.increment_le_direct_conn_limit_count }
    datapoints = metrics.call

    expect(value(datapoints, "gatt_walk_ms")).to eq(6_500)
    expect(value(datapoints, "gatt_requests")).to eq(7)
    expect(value(first, "gatt_refresh_fallthrough")).to eq(1)
    expect(value(datapoints, "gatt_refresh_fallthrough")).to eq(0)
    expect(value(datapoints, "le_direct_conn_limit")).to eq(2)
  end
end
