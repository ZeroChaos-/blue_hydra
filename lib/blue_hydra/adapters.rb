module BlueHydra
  # Chooses the adapters at startup: bt_device listens and, when
  # bt_connect_device names another one, that one makes the connections. If
  # either cannot be used the other does both, and the settings are changed to
  # say so, in memory only.
  module Adapters
    # What the operator has to know for as long as we run, one line each.
    @notices = []

    class ConfigError < StandardError; end

    module_function

    def notices
      @notices
    end

    def notices=(notices)
      @notices = notices
    end

    def names
      BlueHydra.config.values_at("bt_device", "bt_connect_device").select { |name| name }
    end

    def two?
      names.size == 2
    end

    # The addresses of the adapters that are there, by setting. Raises
    # ConfigError for two that cannot work together: the kernel picks the
    # adapter to connect from by its address.
    def find(read: method(:read_address))
      if two? && names.map { |name| index(name) }.uniq.size == 1
        raise ConfigError, "bt_device and bt_connect_device are both #{names.first}. Name two adapters, " \
                           "or set bt_connect_device: false"
      end
      settings  = %w[bt_device bt_connect_device].first(names.size)
      addresses = settings.to_h { |setting| [setting, read.(BlueHydra.config[setting])] }
      return addresses unless two?
      missing, present = settings.partition { |setting| addresses[setting].nil? }
      case missing.size
      when 1
        name = BlueHydra.config[missing.first]
        use_only(BlueHydra.config[present.first],
                 "#{name} was not found at start, so %s listens and connects. Plug #{name} in and restart")
        { "bt_device" => addresses[present.first] }
      when 2 then addresses
      else
        if addresses.values.uniq.size == 1 && addresses.values.first != BlueHydra::Mgmt::NO_ADDRESS
          raise ConfigError, "#{names.join(' and ')} have the same address, so the kernel cannot tell them apart " \
                             "when connecting. Use another adapter, or set bt_connect_device: false"
        end
        addresses
      end
    end

    # Power on both, the listener first and the connector while that is on:
    # behind some USB hubs only the first of two gets its commands. Returns the
    # listener and the connector to use, the same one twice if only one works.
    def power_on(listener, connector, open: method(:open_mgmt))
      failed = [listener, connector].reject { |adapter| powers_on?(adapter, open) }
      if failed.empty?
        compare_models(listener, connector)
        return [listener, connector]
      end
      return [listener, connector] if failed.size == 2
      works = ([listener, connector] - failed).first
      name  = failed.first.name
      use_only(works.name,
               "#{name} does not switch on, so %s listens and connects. Plug #{name} into another USB port and " \
               "restart: some USB hubs cannot run two Bluetooth adapters")
      only = BlueHydra::Adapter.new("bt_device", address: works.address, static_address: works.static_address)
      [only, only]
    end

    def powers_on?(adapter, open)
      mgmt   = open.(adapter)
      status = mgmt.set_powered(true)
      adapter.static_address = mgmt.assigned_static_address
      adapter.model = model(mgmt, adapter.index)
      return true if status == BlueHydra::Mgmt::STATUS_SUCCESS
      BlueHydra.logger.warn("mgmt: powering on #{adapter.name} failed (status #{BlueHydra::Mgmt.status_label(status)})")
      false
    rescue BluezNotReadyError, ControllerAbsentError, StandardError => e
      BlueHydra.logger.warn("mgmt: powering on #{adapter.name} failed: #{e.message}")
      false
    ensure
      mgmt&.close
    end

    # The names two adapters of one model have in common.
    def model(mgmt, index)
      read = mgmt.read_model
      { usb: usb_id(index), **read } if read
    end

    # Vendor and product id, or nil for an adapter that is not on USB.
    def usb_id(index, sysfs_root: "/sys/class/bluetooth")
      %w[idVendor idProduct].map { |id| File.read(File.join(sysfs_root, "hci#{index}", "device", "..", id)).strip }.join(":")
    rescue SystemCallError
      nil
    end

    MODEL_FIELDS = { usb: "USB model", manufacturer: "manufacturer", version: "Bluetooth version",
                     settings: "supported features" }.freeze

    def compare_models(listener, connector)
      return unless listener.model && connector.model
      differ = MODEL_FIELDS.reject { |field, _| listener.model[field] == connector.model[field] }.values
      return if differ.empty?
      BlueHydra::SignalCompare.rough = true
      notice("ADAPTERS ARE DIFFERENT MODELS: #{listener.name} and #{connector.name} differ in #{differ.join(', ')}. " \
             "Two of the same model work best together", 'blue_hydra_adapter_models_differ',
             'Blue Hydra Adapters Are Different Models')
    end

    # +reason+ has a %s for the name of the adapter that does everything.
    def use_only(name, reason)
      BlueHydra.config["bt_device"]         = name
      BlueHydra.config["bt_connect_device"] = false
      notice("ONLY ONE ADAPTER IN USE: #{format(reason, name)}", 'blue_hydra_one_adapter',
             'Blue Hydra Is Running On One Of Two Adapters')
    end

    def notice(message, key, title)
      notices << message
      BlueHydra.logger.warn(message)
      BlueHydra.send_event('blue_hydra', { key: key, title: title, message: message, severity: 'WARN' })
    end

    def read_address(name)
      mgmt = BlueHydra::Mgmt.new(index(name))
      mgmt.read_address
    ensure
      mgmt&.close
    end

    def open_mgmt(adapter)
      BlueHydra::Mgmt.new(adapter.index, address: adapter.address)
    end

    def index(name)
      name.to_s[/\d+/].to_i
    end
  end
end
