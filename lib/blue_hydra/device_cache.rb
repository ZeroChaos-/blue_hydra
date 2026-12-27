module BlueHydra
  # The Device records the result thread wrote last, so that a device that is
  # seen again is not read from the database again. Only right while its owner
  # is the only writer of the table.
  class DeviceCache
    MAX = 2000

    def initialize(max = MAX)
      @max     = max
      @records = {}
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

    def clear
      @records.clear
    end

    def size
      @records.size
    end
  end
end
