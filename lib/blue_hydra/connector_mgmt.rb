require 'blue_hydra/mgmt'

module BlueHydra
  # The Mgmt of an adapter that only connects, while another one listens. It
  # never asks the kernel for discovery.
  class ConnectorMgmt < Mgmt
    def start_discovery(_address_type = nil)
      STATUS_SUCCESS
    end

    def stop_discovery(_address_type = nil)
      STATUS_SUCCESS
    end

    def discovery_off_for
      0.0
    end

    # No pass is ever owed.
    def full_pass_at
      Time.now
    end

    private

    def restart_discovery
      nil
    end
  end
end
