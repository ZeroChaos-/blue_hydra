module BlueHydra
  # A Bluetooth adapter blue_hydra works with, and the LE identity connects from
  # it bind to.
  class Adapter
    attr_reader :address

    # The address and type LeConnect and the GATT bearer bind to; see
    # LocalIdentity. Read by walk threads, so it is replaced whole.
    attr_reader :le_identity

    attr_accessor :mgmt

    # The static address it was given before its Mgmt was made, or nil.
    attr_accessor :static_address

    # What tells its model apart (Adapters.model), or nil.
    attr_accessor :model

    # +setting+ is the option that names the adapter. follow writes it too, for
    # everything else that reads it.
    def initialize(setting, address:, static_address: nil)
      @setting = setting
      @address = address
      @static_address = static_address
    end

    def name
      BlueHydra.config[@setting]
    end

    # Controller index (the N in hciN).
    def index
      name[/\d+/].to_i
    end

    # Take the index a controller came back under. False if it is the old one.
    def follow(index)
      return false if index == self.index
      old = name
      BlueHydra.config[@setting] = "hci#{index}"
      BlueHydra.logger.warn("#{old} came back as #{name}, following it")
      true
    end

    # Has the controller been restored since resolve_le_identity?
    def identity_stale?
      mgmt.controller_generation != @identity_generation
    end

    # Resolve the LE identity at startup and after every restore (a controller
    # that comes back is a new kernel device, and a static address or
    # force_static_address set on the old one may be gone). Returns nil, or why
    # it cannot be determined.
    def resolve_le_identity
      @identity_generation = mgmt.controller_generation
      _supported, current = mgmt.read_settings
      indexes = mgmt.controller_indexes
      alone = indexes == [mgmt.index]
      identity = BlueHydra::LocalIdentity.resolve(
        public_address: address, current_settings: current, index: mgmt.index,
        probe: alone ? -> { BlueHydra::LocalIdentity.probe } : nil, assigned: mgmt.assigned_static_address
      )
      unless identity.address
        others = alone ? "" : "; other controllers present (#{(indexes || []).map { |i| "hci#{i}" }.join(' ')})"
        return "#{identity.detail}#{others}"
      end
      @le_identity = identity.to_pair.freeze
      summary = [identity.source, identity.type]
      return if summary == @identity_summary
      @identity_summary = summary
      kind = identity.type == BlueHydra::Mgmt::LE_RANDOM ? "static random" : "public"
      BlueHydra.logger.info("LE connects bind to #{name}'s #{kind} identity (from #{identity.source})")
      nil
    end

    # The identity is resolved before the first cycle's hci_reset powers the
    # controller, but a controller with no address has none until Mgmt's
    # power-on sets a static one, and the probe needs it up. Best effort: a
    # failure is logged and the identity check reports what it then finds.
    def power_on
      _supported, current = mgmt.read_settings
      return if current && (current & BlueHydra::Mgmt::SETTING_POWERED) != 0
      status = mgmt.set_powered(true)
      return if status == BlueHydra::Mgmt::STATUS_SUCCESS
      BlueHydra.logger.warn("mgmt: powering on #{name} failed (status #{BlueHydra::Mgmt.status_label(status)})")
    rescue => e
      BlueHydra.logger.warn("mgmt: powering on #{name} failed: #{e.message}")
    end
  end
end
