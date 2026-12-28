module BlueHydra
  # The Device records DatabaseWorker wrote last, so that a device that is
  # seen again is not read from the database again, and the UAP/LAP of every
  # device in the table, so that a new one is not looked for there. Only right
  # while its owner is the only writer of the table.
  class DeviceCache
    MAX = 2000

    # How many UAP/LAPs may be added before they are read from the table again,
    # which takes 0.14 s with 100,000 devices.
    MAX_ADDED = 50_000

    def initialize(max = MAX, max_added = MAX_ADDED)
      @max       = max
      @max_added = max_added
      @records   = {}
      @laps      = nil
    end

    # Whether the table has no device with the last four octets of +address+,
    # and so none with +address+ either. False may be wrong, true never is.
    def new?(address)
      load_laps unless @laps
      !@laps.include?(lap(address))
    end

    # Call before a device gets +address+: a save that raises may still have
    # written the row.
    def expect(address)
      @laps&.add(lap(address))
    end

    # Remove and return the record with +address+, or nil. A caller that fails
    # halfway through changing it so leaves no half-changed record behind.
    def take(address)
      @records.delete(address&.upcase)
    end

    # Keep a saved record, in place of the one used longest ago when full.
    def keep(record)
      @records.delete(record.address.upcase)
      @records[record.address.upcase] = record
      @records.shift if @records.size > @max
    end

    # For an owner that has changed or deleted devices of its own, but added
    # none. The UAP/LAPs of deleted ones only go when all are read again.
    def clear
      @records.clear
      @laps = nil if @laps && @laps.size > @loaded + @max_added
    end

    def size
      @records.size
    end

    private

    def load_laps
      @laps   = BlueHydra::Device.select_map(:address).to_set { |stored| lap(stored) }
      @loaded = @laps.size
    end

    # An Integer, which takes a quarter of the memory of the text.
    def lap(address)
      address.to_s.split(":").last(4).join.hex
    end
  end
end
