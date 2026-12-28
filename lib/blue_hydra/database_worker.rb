module BlueHydra
  # Everything done with the database while scanning, in a process of its own
  # (.run) or, in specs, on the result thread. Each request returns one answer,
  # [kind, detail], which Runner#act_on_answer takes.
  class DatabaseWorker
    # What the Runner goes by to decide whether to ask a device for more.
    StoredDevice = Data.define(:address, :le_mode, :classic_mode, :le_address_type, :company, :company_type,
                               :classic_class, :classic_major_class, :classic_features_bitmap, :connectable)
    COLUMNS = (StoredDevice.members - [:connectable]).freeze

    # Work off +parent+'s requests. Returns the totals.
    def self.run(parent)
      parent.forward(BlueHydra, :send_event)
      parent.forward(BlueHydra::ConnectTracker, :forget)
      parent.forward(BlueHydra::GattTracker, :forget)
      parent.forward(BlueHydra::GattMetrics, :record_list_stored, :record_list_capped)
      parent.forward(BlueHydra::StreamBuilder, :sync_device, :send_event)
      BlueHydra::Database.recreate(BlueHydra::DB, BlueHydra::SYNC_VERSION) if BlueHydra.no_db
      worker = new
      parent.each_request { |request| parent.post(worker.public_send(*request)) }
      BlueHydra::DB.disconnect
      worker.totals
    end

    # Results stored so far, and the seconds that took.
    attr_reader :totals

    def initialize
      @recent = BlueHydra::DeviceCache.new
      @totals = { writes: 0, seconds: 0.0 }
    end

    # Clean up what an earlier run left and sync it.
    def startup
      if BlueHydra::Device.first.nil?
        BlueHydra.logger.info("No devices found in DB, starting clean.")
      else
        # it is unknown how long ago the last run ended
        BlueHydra.logger.info("Marking older devices as 'offline'...")
        BlueHydra::Device.mark_old_devices_offline(true)

        BlueHydra.logger.info("Syncing all hosts to Pulse...") if BlueHydra.pulse
        BlueHydra::Device.sync_all_to_pulse

        BlueHydra.logger.info("Syncing all hosts to Stream Builder...") if BlueHydra.stream_builder
        BlueHydra::Device.sync_all_to_stream_builder
      end
      BlueHydra::Pulse.reset
      [:started]
    end

    # Two shapes of result: what the parser read from a chunk, and a GATT walk's
    # (GattScanner#walk_result), tagged gatt_walk, whose address is a String and
    # may have no record. The Runner has nothing to decide about the latter.
    def store(result)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      device = if result[:gatt_walk]
                 apply_gatt_walk_result(result)
               elsif result[:address]
                 record = BlueHydra::Device.update_or_create_from_result(result, @recent)
                 StoredDevice.new(**COLUMNS.to_h { |name| [name, record.public_send(name)] },
                                  connectable: result[:le_connectable].to_a.uniq)
               else
                 BlueHydra.logger.warn("Device without address #{JSON.generate(result)}")
                 nil
               end
      [:stored, device]
    ensure
      @totals[:writes]  += 1
      @totals[:seconds] += Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    # Mark devices offline that were not seen for a while. Answers with the
    # online classic devices last seen more than 7 and less than 15 minutes ago,
    # which are worth an l2ping.
    def sweep
      now   = Time.now.to_i
      quiet = BlueHydra::Device.where(classic_mode: true, status: "online")
                               .where(Sequel[:last_seen] < now - (60 * 7))
                               .where(Sequel[:last_seen] > now - (60 * 15)).select_map(:address)
      BlueHydra::Device.mark_old_devices_offline
      @recent.clear # the sweep saved and deleted records of its own
      [:swept, quiet]
    end

    def sync_since(time)
      BlueHydra::Device.sync_all_to_pulse(time)
      [:synced]
    end

    private

    # A result outside Device.apply_gatt_result's contract is a fault in the
    # walker, not in anyone's data, so one is logged and the rest go on.
    def apply_gatt_walk_result(result)
      BlueHydra::Device.update_or_create_from_result(result, @recent)
      nil
    rescue => e
      BlueHydra.logger.error("gatt: #{result[:address]} Walk result not applied, #{e.class}: #{e.message}")
      e.backtrace.each { |line| BlueHydra.logger.error(line) }
      nil
    end
  end
end
