require 'spec_helper'
require_relative '../ci/vhci/peers'

describe BlueHydra::Runner do
  it "takes a command" do
    filepath = File.expand_path('../fixtures/btmon.stdout', __FILE__)
    command = "cat #{filepath} && sleep 1"
    runner = BlueHydra::Runner.new
    runner.start(command)
    sleep 5

    created_device = BlueHydra::Device.first(address: 'B3:3F:CA:F3:DE:AD')

    expect(created_device.lmp_version).to eq("Bluetooth 4.1 (0x07) - Subversion 16653 (0x410d)")
    expect(JSON.parse(created_device.classic_features).first).to eq("3 slot packets")
    expect(created_device.last_seen.class).to eq(Integer)
  end

  it "stores every kind of peer from current btmon output" do
    filepath = File.expand_path('../fixtures/btmon_vhci_e2e.log', __FILE__)
    runner = BlueHydra::Runner.new
    runner.start("cat #{filepath} && sleep 1")

    phone  = "00:AA:01:05:00:05"
    dual   = "00:AA:01:06:00:06"
    gatt   = "00:AA:01:01:00:01"
    beacon = -> { BlueHydra::Device.first(le_proximity_uuid: VhciPeers::IBEACON_UUID) }
    ready  = lambda do
      ph = BlueHydra::Device.first(address: phone)
      ga = BlueHydra::Device.first(address: gatt)
      du = BlueHydra::Device.first(address: dual)
      # The capture has several feature pages per device: wait for page 0 and
      # its decoded list, which the expectations below read.
      ph&.lmp_version && ph.classic_features.to_s.include?("3 slot packets") &&
        ph.classic_features_bitmap.to_s.include?('"0"') && ga&.lmp_version && ga.le_features &&
        du&.classic_mode && du.le_mode && beacon.call
    end

    deadline = Time.now + 15
    sleep 0.2 until ready.call || Time.now > deadline

    phone_row = BlueHydra::Device.first(address: phone)
    expect(phone_row.name).to eq("bh-vhci-phone")
    expect(phone_row.lmp_version).to eq("Bluetooth 5.2 (0x0b) - Subversion 0 (0x0000)")
    expect(JSON.parse(phone_row.classic_features)).to include("3 slot packets")
    expect(JSON.parse(phone_row.classic_features_bitmap)).to include("0" => "0xa7 0x08 0x08 0xc6 0xd8 0x1f 0x7b 0x83")
    expect(phone_row.le_mode).to be(false)

    gatt_row = BlueHydra::Device.first(address: gatt)
    expect(gatt_row.name).to eq("bh-vhci-gatt")
    expect(gatt_row.lmp_version).to eq("Bluetooth 5.2 (0x0b) - Subversion 0 (0x0000)")
    expect(gatt_row.le_mode).to be(true)
    expect(JSON.parse(gatt_row.le_features_bitmap)).to include("0" => "0x40 0x39 0x00 0xf3 0x01 0x00 0x00 0x00")

    expect(BlueHydra::Device.where(address: dual).count).to eq(1)
    dual_row = BlueHydra::Device.first(address: dual)
    expect(dual_row.name).to eq("bh-vhci-dual")
    expect(dual_row.classic_mode).to be(true)
    expect(dual_row.le_mode).to be(true)
    expect(JSON.parse(dual_row.le_features).join(", ")).to include("LE 2M PHY")

    beacon_row = beacon.call
    expect(beacon_row.le_major_num.to_i).to eq(VhciPeers::IBEACON_MAJOR)
    expect(beacon_row.le_minor_num.to_i).to eq(VhciPeers::IBEACON_MINOR)

    expect(BlueHydra::Device.where(address: "00:AA:01:00:00:00").all).to be_empty
  ensure
    runner.stop if runner
  end
end
