require 'thread'

module BlueHydra
  # The GATT counters as metric datapoints for the Stream Builder add-on's
  # timed flush, which calls #call on its sender thread once per flush
  # interval and once more on the shutdown flush (Runner#register_gatt_metrics).
  # The open source stub never calls it.
  #
  # Every series is in every call's datapoints, 0 included, also with
  # gatt_scan off and before the scanner is built: a series that appears
  # only when something happened cannot tell "nothing happened" from "not
  # reporting", and an alarm over several series needs all of them at each
  # timestamp.
  #
  # A count is the change since the previous call: the cumulative reading
  # minus the reading last reported. A reading below the last one is a
  # counter that started again (a new GattScanner) and is reported whole.
  # gatt_scan_enabled, gatt_walks_in_flight and gatt_walk_oldest_age_seconds
  # are gauges, the value at the call.
  #
  # It reads the scanner only through counters, in_flight, oldest_walk_age
  # and walk_cost, each a snapshot under the scanner's mutex, and touches no
  # socket, radio or database.
  class GattMetrics
    HANDOFF_RESULTS = %i[attempted skipped deferred].freeze

    # Per process and cumulative: bytes of gatt_characteristics text stored
    # by cause, and stores the caps trimmed. Written by
    # Device.apply_gatt_result, from the database process.
    LIST_COUNTS       = { list_bytes_walk: 0, list_bytes_refresh: 0, lists_capped: 0 }
    LIST_COUNTS_MUTEX = Mutex.new
    LIST_BYTES_KEYS   = { walk: :list_bytes_walk, refresh: :list_bytes_refresh }.freeze

    # +cause+ is :walk, or :refresh for the values a refreshed Walk patched in.
    def self.record_list_stored(cause:, bytes:)
      key = LIST_BYTES_KEYS.fetch(cause)
      LIST_COUNTS_MUTEX.synchronize { LIST_COUNTS[key] += bytes }
    end

    def self.record_list_capped
      LIST_COUNTS_MUTEX.synchronize { LIST_COUNTS[:lists_capped] += 1 }
    end

    def self.list_counts
      LIST_COUNTS_MUTEX.synchronize { LIST_COUNTS.dup }
    end

    # scanner            callable returning the GattScanner, nil before the
    #                    discovery thread builds it and with gatt_scan off
    # gatt_scan_enabled  callable, truthy when gatt_scan is on
    # links              the LE Link counters, CliUserInterfaceTracker
    def initialize(scanner: -> { nil }, gatt_scan_enabled: -> { BlueHydra.config["gatt_scan"] },
                   links: BlueHydra::CliUserInterfaceTracker)
      @scanner           = scanner
      @gatt_scan_enabled = gatt_scan_enabled
      @links             = links
      @last              = Hash.new(0)
      @mutex             = Mutex.new
    end

    # [{ name:, value:, dimensions: [{ "name" =>, "value" => }] }], one per
    # series. Every reading is taken before any change is worked out, and the
    # whole call holds @mutex, so a shutdown flush racing the timed one
    # reports each change once.
    def call
      @mutex.synchronize do
        scanner   = @scanner.call
        counters  = scanner ? scanner.counters : GattScanner::ZERO_COUNTERS
        in_flight = scanner ? scanner.in_flight : 0
        oldest    = scanner ? scanner.oldest_walk_age : 0
        cost      = scanner ? scanner.walk_cost : GattScanner::ZERO_WALK_COST
        links_up  = @links.auto_connect_connected_count + @links.le_direct_connected_count
        refused   = @links.le_direct_conn_limit_count
        lists     = self.class.list_counts

        walks = GattScanner::OUTCOMES.map do |outcome|
          datapoint("gatt_walks", delta(outcome, counters[outcome]), "outcome" => outcome)
        end
        handoffs = HANDOFF_RESULTS.map do |result|
          datapoint("gatt_handoffs", delta(result, counters[result]), "result" => result)
        end

        walks + handoffs +
          [
            datapoint("le_links_up", delta(:links_up, links_up)),
            datapoint("gatt_scan_enabled", @gatt_scan_enabled.call ? 1 : 0),
            datapoint("gatt_walks_in_flight", in_flight),
            datapoint("gatt_walk_oldest_age_seconds", oldest.floor),
            datapoint("gatt_list_bytes_synced", delta(:list_bytes_walk, lists[:list_bytes_walk]), "cause" => :walk),
            datapoint("gatt_list_bytes_synced", delta(:list_bytes_refresh, lists[:list_bytes_refresh]),
                      "cause" => :refresh),
            datapoint("gatt_lists_capped", delta(:lists_capped, lists[:lists_capped])),
            datapoint("gatt_walk_ms", delta(:walk_ms, cost[:duration_ms])),
            datapoint("gatt_requests", delta(:requests, cost[:requests])),
            datapoint("gatt_refresh_fallthrough", delta(:refresh_fallthrough, cost[:refresh_fallthrough])),
            datapoint("le_direct_conn_limit", delta(:conn_limit, refused))
          ]
      end
    end

    private

    def datapoint(name, value, dimension = {})
      dimensions = dimension.map do |dimension_name, dimension_value|
        { "name" => dimension_name, "value" => dimension_value.to_s }
      end
      { name: name, value: value, dimensions: dimensions }
    end

    def delta(key, reading)
      last = @last[key]
      @last[key] = reading
      reading >= last ? reading - last : reading
    end
  end
end
