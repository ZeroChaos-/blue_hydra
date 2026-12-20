require 'socket'
require 'blue_hydra/mgmt'

module BlueHydra
  # The address and LE address type the kernel routes an LE L2CAP bind by.
  #
  # hci_get_route (net/bluetooth/hci_conn.c) matches an LE bind against
  # hci_copy_identity_address, which is the static random address, not the
  # public one, when force_static_address is set, when BR/EDR is disabled and a
  # static address is configured, or when the controller has no public address.
  # A bind to the public address then matches no controller and connect fails at
  # once with EHOSTUNREACH. Measured on an MT7925 with force_static_address: 16
  # direct connects and 21 bearer connects failed that way.
  #
  # Never connecting unbound instead: hci_get_route then takes the newest up
  # controller, which on a host with more than one is not necessarily ours.
  module LocalIdentity
    NO_ADDRESS = "00:00:00:00:00:00".freeze

    # A static random address nobody has, for the probe connect.
    PROBE_TARGET = "C0:DE:00:00:00:01".freeze

    AF_BLUETOOTH  = 31
    BTPROTO_L2CAP = 0

    # source is :public (the adapter's public address), :assigned (a static
    # address Mgmt set), :debugfs (the identity the kernel reports there),
    # :probe (the source the kernel gave a probe connect) or :unknown (none of
    # those: the caller cannot bind correctly). detail says why for :unknown
    # and is nil otherwise.
    Identity = Data.define(:address, :type, :source, :detail) do
      # [address, mgmt address type], or nil when unknown; the contract of the
      # local_identity callables LeConnect and GattScanner take.
      def to_pair
        address ? [address, type] : nil
      end
    end

    IDENTITY_LINE = /\A\s*(\h\h(?::\h\h){5})\s+\(type\s+(\d+)\)/

    # No mgmt command reads back a static address for every controller (Read
    # Local OOB Extended Data needs SSP, which LE-only controllers lack), so a
    # static identity comes from debugfs hci<index>/identity when it is
    # mounted, else from +probe+, a callable returning [address, type] or nil.
    # The caller passes a probe only when it can trust it (see .probe).
    #
    # +assigned+ is the static address Mgmt set itself on a controller with no
    # public address (Mgmt#assigned_static_address); with bdaddr zero the
    # kernel's identity is always the static address, so no lookup is needed.
    def self.resolve(public_address:, current_settings:, index:, probe: nil, assigned: nil,
                     debugfs_root: "/sys/kernel/debug/bluetooth")
      static = current_settings && (current_settings & BlueHydra::Mgmt::SETTING_STATIC_ADDRESS) != 0
      has_public = public_address && public_address != NO_ADDRESS
      if !static && has_public
        return Identity.new(address: public_address, type: BlueHydra::Mgmt::LE_PUBLIC, source: :public, detail: nil)
      end
      if !has_public && assigned
        return Identity.new(address: assigned, type: BlueHydra::Mgmt::LE_RANDOM, source: :assigned, detail: nil)
      end

      identity = from_debugfs(File.join(debugfs_root, "hci#{index}", "identity"))
      return identity if identity.address
      return identity unless probe

      address, type = probe.call
      return unknown("#{identity.detail}; the probe connect found no controller") unless address
      Identity.new(address: address, type: type, source: :probe, detail: nil)
    end

    def self.from_debugfs(path)
      text  = File.read(path)
      match = IDENTITY_LINE.match(text)
      return unknown("#{path}: no address and type found") unless match

      type = address_type(match[2].to_i)
      return unknown("#{path}: unknown address type #{match[2]}") unless type
      return unknown("#{path}: no identity address (#{NO_ADDRESS})") if match[1] == NO_ADDRESS

      Identity.new(address: match[1].upcase, type: type, source: :debugfs, detail: nil)
    rescue SystemCallError, IOError => e
      unknown("#{path}: #{e.message}")
    end

    # debugfs prints 0 public, 1 random.
    def self.address_type(n)
      case n
      when 0 then BlueHydra::Mgmt::LE_PUBLIC
      when 1 then BlueHydra::Mgmt::LE_RANDOM
      end
    end

    def self.unknown(detail)
      Identity.new(address: nil, type: nil, source: :unknown, detail: detail)
    end

    # An unbound LE connect to PROBE_TARGET, closed at once. Every LE link's
    # local address is the controller's identity (hci_conn_add ->
    # hci_copy_identity_address), and l2cap_chan_connect copies it into the
    # socket's source before returning ("Update source addr of the socket"),
    # so getsockname reads it. Unbound, hci_get_route picks the newest up
    # controller, so this is only ours when ours is the only controller.
    # Closing the socket cancels the pending connect. Returns [address, mgmt
    # address type] or nil.
    def self.probe(socket_factory: -> { Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_L2CAP) })
      sock = socket_factory.call
      begin
        sock.connect_nonblock(sockaddr(PROBE_TARGET, BlueHydra::Mgmt::LE_RANDOM))
      rescue IO::WaitWritable
        nil
      end
      _family, _psm, packed, _cid, type = sock.getsockname.unpack("S!S!a6S!C")
      address = BlueHydra::Mgmt.parse_address(packed)
      return nil if address.nil? || address == NO_ADDRESS
      return nil unless [BlueHydra::Mgmt::LE_PUBLIC, BlueHydra::Mgmt::LE_RANDOM].include?(type)
      [address, type]
    rescue SystemCallError, IOError
      nil
    ensure
      sock&.close rescue nil
    end

    def self.sockaddr(address, type)
      [AF_BLUETOOTH, 0, BlueHydra::Mgmt.pack_address(address), 0, type].pack("S!S!a6S!C")
    end
  end
end
