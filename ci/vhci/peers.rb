# The emulated controllers the vhci tier runs against: one scanner (blue_hydra's
# bt_device) and the peers below, all from one btvirt process. ci/vhci/start.rb
# configures them; spec/vhci reads the same table for what each should look like
# to blue_hydra.
#
# Every address and name here is an emulator's, not a real device's.
module VhciPeers
  EMULATOR_PREFIX       = "00:AA:01"
  EMULATOR_MANUFACTURER = 1521

  # Nothing answers at these: btdev addresses are 00:AA:01:<index>:<id>.
  ABSENT = ["00:AA:01:09:09:09", "00:AA:01:09:09:0A"].freeze

  IBEACON_UUID  = "b1e4d7a0-5c3f-4e21-9a6b-0aa010000001"
  IBEACON_MAJOR = 258
  IBEACON_MINOR = 772
  TEST_COMPANY  = 0xffff
  RPA_SERVICE   = "b1e4d7a0-5c3f-4e21-9a6b-0aa010000002"

  def self.ad(type, bytes)
    [bytes.bytesize + 1, type].pack("CC").unpack1("H*") + bytes.unpack1("H*")
  end

  def self.uuid128_le(uuid)
    [uuid.delete("-")].pack("H*").reverse
  end

  def self.ibeacon_ad
    data = [0x004c].pack("v") + "\x02\x15".b + [IBEACON_UUID.delete("-")].pack("H*") +
           [IBEACON_MAJOR, IBEACON_MINOR, -59].pack("nnc")
    ad(0xff, data)
  end

  # Set BR/EDR is refused while LE is disabled, so LE goes on first and a
  # classic-only peer keeps the BR/EDR it starts with.
  LE_ONLY      = [%w[power off], %w[le on], %w[bredr off]].freeze
  CLASSIC_ONLY = [%w[power off], %w[le off]].freeze

  # btmgmt commands run against the peer's index, in order. :gatt_server starts
  # btgatt-server on it.
  PEERS = [
    { role: "le-gatt",
      setup: LE_ONLY + [%w[connectable on], %w[power on],
                        ["add-adv", "-c", "-g", "-u", "180d",
                         "-d", ad(0x09, "bh-vhci-gatt") + ad(0x19, [0x0341].pack("v")), "1"]],
      gatt_server: true,
      expect: { name: "bh-vhci-gatt", le_address_type: "Public", le_service_uuids: ["Heart Rate"],
                appearance: "Heart Rate Sensor: Heart Rate Belt", gatt: true } },

    { role: "le-ibeacon",
      setup: LE_ONLY + [["static-addr", :static_address], %w[connectable off], %w[power on],
                        ["add-adv", "-d", ibeacon_ad, "1"]],
      expect: { le_address_type: "Random", ibeacon_range: true } },

    { role: "le-rpa",
      setup: LE_ONLY + [%w[privacy on], %w[connectable on], %w[power on],
                        ["add-adv", "-c", "-g",
                         "-d", ad(0x07, uuid128_le(RPA_SERVICE)) +
                               ad(0xff, [TEST_COMPANY].pack("v") + "bh"), "1"]],
      expect: { le_address_type: "Random", company: TEST_COMPANY } },

    { role: "le-ext",
      setup: LE_ONLY + [%w[power on],
                        %w[add-ext-adv-params -s -P 2M 1],
                        ["add-ext-adv-data", "-d", ad(0x16, [0x181a].pack("v") + "\x2a\x01".b),
                         "-s", ad(0x09, "bh-vhci-ext"), "1"]],
      expect: { name: "bh-vhci-ext", le_address_type: "Public" } },

    { role: "classic-phone",
      setup: CLASSIC_ONLY + [["name", "bh-vhci-phone"], %w[class 2 12], %w[connectable on],
                             %w[power on], %w[discov yes]],
      expect: { name: "bh-vhci-phone", classic_major_class: "Phone", classic: true } },

    { role: "dual",
      setup: [%w[power off], %w[le on], %w[bredr on], ["name", "bh-vhci-dual"], %w[class 1 12],
              %w[connectable on], %w[power on], %w[discov yes],
              ["add-adv", "-c", "-g", "-d", ad(0x09, "bh-vhci-dual"), "1"]],
      expect: { name: "bh-vhci-dual", classic_major_class: "Computer", classic: true } }
  ].freeze

  # Spare controllers left unconfigured for spec/support/vhci_proxy.rb, which
  # takes one over with an HCI user channel. They have to be in the peers'
  # btvirt process: controllers in separate ones cannot reach each other.
  PROXY_BACKENDS = 2

  def self.controllers
    PEERS.size + 1 + PROXY_BACKENDS
  end

  # Controllers with the emulator's address prefix and manufacturer, by index,
  # from `btmgmt info`. Nothing else is ever configured or driven, so a real
  # adapter on the same host is left alone.
  def self.emulated(btmgmt)
    info = IO.popen([btmgmt, "info"], err: File::NULL, &:read)
    info.split(/^(?=hci\d+:)/).filter_map do |block|
      index = block[/\Ahci(\d+):/, 1] or next
      address = block[/addr ([0-9A-F:]{17})/, 1]
      manufacturer = block[/manufacturer (\d+)/, 1].to_i
      next unless address&.start_with?(EMULATOR_PREFIX) && manufacturer == EMULATOR_MANUFACTURER
      { index: index.to_i, address: address }
    end.sort_by { |c| c[:index] }
  end

  # A static random address has its top two bits set.
  def self.static_address(peer_address)
    "C" + peer_address[1..]
  end
end
