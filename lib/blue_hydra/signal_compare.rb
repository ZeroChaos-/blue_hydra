module BlueHydra
  # How much weaker or stronger the adapter that listens hears devices than the
  # one that connects, which hears advertisements while it waits for the devices
  # it wants. Of two adapters of one model, one was measured 10 to 14 dB
  # weaker, which nothing but such a comparison shows.
  #
  # Each device counts once, with the mean of its last differences, and the
  # median over the devices is the result: one reading varies by 10 dB, and one
  # device can be behind something for one of the adapters. In memory only.
  module SignalCompare
    # Seconds between the two readings of a device, at most.
    PAIR_WINDOW = 10
    # Readings of one device that count, and devices, the latest of each.
    SAMPLES = 8
    DEVICES = 20
    # Seconds a device counts.
    MAX_AGE = 900
    # Devices needed for a result.
    ENOUGH = 8
    # dB from which the adapters do not match, and below which they do again.
    WARN_FROM   = 6
    CLEAR_BELOW = 4
    # Readings kept that wait for the other adapter's.
    HEARD_LIMIT = 2048

    # +difference+ is how much stronger (dB) the listener hears, nil without a
    # result yet. +warning+ is nil, :listener_weaker or :connector_weaker.
    Status = Data.define(:devices, :difference, :warning)

    @mutex = Mutex.new

    class << self
      # Do the adapters differ in model, so that their scales may as well?
      attr_accessor :rough

      def reset
        @mutex.synchronize do
          @heard   = { listener: {}, connector: {} }
          @devices = {}
          @warning = nil
          @last    = nil
        end
        self.rough = false
      end

      def listener_heard(address, rssi, now = monotonic)
        heard(:listener, address, rssi, now)
      end

      def connector_heard(address, rssi, now = monotonic)
        heard(:connector, address, rssi, now)
      end

      def status(now = monotonic)
        @mutex.synchronize { status_locked(now) }
      end

      # Lines for the operator while the adapters do not match, or [].
      def warning_lines(status = self.status)
        return [] unless status.warning
        listener, connector = BlueHydra.config.values_at("bt_device", "bt_connect_device")
        weaker, stronger = status.warning == :listener_weaker ? [listener, connector] : [connector, listener]
        lines = ["ADAPTERS DO NOT MATCH: #{weaker} hears devices #{status.difference.abs.round} dB weaker than #{stronger}",
                 "Check its antenna, its position, or the adapter itself."]
        if status.warning == :listener_weaker
          lines << "#{connector} IS THE BETTER ONE FOR DISCOVERY. Set bt_device: #{connector} and " \
                   "bt_connect_device: #{listener}, then restart."
        end
        lines << "They are different models, so this is only a rough comparison." if rough
        lines
      end

      private

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def heard(adapter, address, rssi, now)
        changed = @mutex.synchronize do
          other = @heard[adapter == :listener ? :connector : :listener][address]
          remember(@heard[adapter], address, rssi, now)
          next unless other && now - other[1] <= PAIR_WINDOW
          compare(address, adapter == :listener ? rssi - other[0] : other[0] - rssi, now)
          judge(now)
        end
        report(*changed) if changed
      end

      def remember(heard, address, rssi, now)
        heard.delete_if { |_, (_, at)| now - at > PAIR_WINDOW } if heard.size >= HEARD_LIMIT
        heard[address] = [rssi, now]
      end

      def compare(address, difference, now)
        differences, = @devices.delete(address)
        @devices[address] = [[*differences, difference].last(SAMPLES), now]
        @devices.shift while @devices.size > DEVICES
      end

      def status_locked(now)
        current = @devices.values.select { |_, at| now - at <= MAX_AGE }.map { |differences, _| differences.sum.fdiv(differences.size) }
        @last = median(current) if current.size >= ENOUGH
        Status.new(devices: current.size, difference: @last, warning: @warning)
      end

      def median(values)
        sorted = values.sort
        (sorted[(sorted.size - 1) / 2] + sorted[sorted.size / 2]) / 2.0
      end

      # The new status and the warning it replaces, if that changed.
      def judge(now)
        status = status_locked(now)
        return if status.devices < ENOUGH
        weaker = status.difference.negative? ? :listener_weaker : :connector_weaker
        size   = status.difference.abs
        before = @warning
        if size >= WARN_FROM
          @warning = weaker
        elsif size < CLEAR_BELOW || weaker != @warning
          @warning = nil
        end
        [status.with(warning: @warning), before] unless @warning == before
      end

      def report(status, _before)
        if status.warning.nil?
          message = "The adapters hear devices about equally well again (#{status.difference.abs.round} dB apart)"
          BlueHydra.logger.info(message)
          send_event('blue_hydra_adapters_match', 'Blue Hydra Adapters Match Again', message)
          return
        end
        lines = warning_lines(status)
        BlueHydra.logger.warn(lines.join(' '))
        send_event('blue_hydra_adapters_mismatch', 'Blue Hydra Adapters Do Not Match', lines.join(' '))
        return unless status.warning == :listener_weaker
        send_event('blue_hydra_better_adapter', 'Blue Hydra Should Listen With The Other Adapter',
                   lines.reject { |line| line.start_with?("ADAPTERS", "Check") }.join(' '))
      end

      def send_event(key, title, message)
        BlueHydra.send_event('blue_hydra', { key: key, title: title, message: message, severity: 'WARN' })
      end
    end

    reset
  end
end
