require 'spec_helper'

describe BlueHydra::DeviceCache do
  let(:recent)  { described_class.new }
  let(:address) { "02:00:00:0C:00:01" }

  before do
    BlueHydra::Device.dataset.delete
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
  end

  after { BlueHydra::Device.dataset.delete }

  def seen(address, extra = {})
    { address: [address], last_seen: [1_700_000_000], le_mode: [true] }.merge(extra)
  end

  def write(result, cache = recent)
    BlueHydra::Device.update_or_create_from_result(result, cache)
  end

  def stored(address)
    BlueHydra::Device.where(address: address).all
  end

  # SELECTs that look a device up by its address, or those +pattern+ matches
  def lookups(pattern = /SELECT .*`address` = /)
    queries = []
    logger = Object.new
    logger.define_singleton_method(:info) { |sql| queries << sql if sql =~ pattern }
    %i[debug warn error].each { |level| logger.define_singleton_method(level) { |_| nil } }
    BlueHydra::DB.loggers << logger
    yield
    queries.size
  ensure
    BlueHydra::DB.loggers.delete(logger)
  end

  it "saves reading a device that was written before" do
    write(seen(address))
    expect(lookups { write(seen(address, name: ["one"])) }).to eq(0)
    expect(lookups { write(seen(address, name: ["two"]), nil) }).to eq(1)
    expect(stored(address).map(&:name)).to eq(["two"])
  end

  it "ships only what changed since the last write of a kept record" do
    write(seen(address, name: ["one"], le_flags: ["LE General Discoverable Mode"]))
    record = write(seen(address, name: ["two"]))
    expect(record.filthy_attributes).to eq([:name])
  end

  it "follows a device to a new address and does not answer to the old one" do
    beacon = { le_proximity_uuid: ["b1e4d7a0-5c3f-4e21-9a6b-0aa010000001"], le_major_num: [1], le_minor_num: [2] }
    moved  = "02:00:00:0D:00:02"
    write(seen(address, beacon))
    write(seen(moved, beacon))
    expect(BlueHydra::Device.select_map(:address)).to eq([moved])
    write(seen(address, beacon))
    expect(BlueHydra::Device.select_map(:address)).to eq([address])
  end

  it "does not keep the values a GATT Walk replaced in the table" do
    write(seen(address))
    walk = { gatt_walk: true, address: address, outcome: :complete, ended_at: 1_700_000_100, service_uuids: [],
             characteristics: [], identity: { device_name: "walked" } }
    write(walk)
    expect(write(seen(address)).gatt_device_name).to eq("walked")
  end

  it "forgets a record that could not be changed or saved" do
    write(seen(address, name: ["one"]))
    expect { write(seen(address, name: ["half"], le_service_uuids: 5)) }.to raise_error(TypeError)
    expect(recent.size).to eq(0)
    expect(write(seen(address)).name).to eq("one")
  end

  it "drops the record used longest ago when full" do
    small = described_class.new(2)
    a, b, c = (1..3).map { |n| "02:00:00:%02X:00:01" % n }
    [a, b, a, c].each { |addr| write(seen(addr), small) }
    expect(small.take(b)).to be_nil
    expect([a, c].map { |addr| small.take(addr).address }).to eq([a, c])
  end

  it "stores a new device without looking for it" do
    write(seen(address)) # reads the addresses in the table
    reads = lookups(/SELECT/) { write(seen("02:00:00:0C:00:02")) }
    expect(reads).to eq(0)
    expect(stored("02:00:00:0C:00:02").size).to eq(1)
  end

  it "does not have the row of a new device returned or read" do
    write(seen(address))
    expect(lookups(/RETURNING|SELECT/) { write(seen("02:00:00:0C:00:02")) }).to eq(0)
  end

  # Property: the record kept of a new device has the values its row has, with
  # the same classes.
  it "keeps a new device as reading it back would" do
    shape = ->(values) { values.sort.map { |column, value| [column, value, value.class] } }
    text  = ["one", "nul\0cut", "\0", "it's", "caf\u00e9", ""]
    property_of {
      extra = {}
      %i[name firmware company le_tx_power gatt_device_name].each { |column| extra[column] = [choose(*text)] if boolean }
      extra[:classic_mode]     = [boolean] if boolean
      extra[:le_mode]          = [boolean] if boolean
      extra[:le_connectable]   = [boolean] if boolean
      extra[:le_major_num]     = [range(0, 65_535)] if boolean
      extra[:le_address_type]  = [choose("Public", "Random")] if boolean
      extra[:le_flags]         = [choose("LE General Discoverable Mode", "BR/EDR Not Supported")] if boolean
      extra[:le_service_uuids] = [choose("Battery Service (0x180f)", "Unknown (0xfd6f)")] if boolean
      extra[:le_rssi]          = [{ t: 1_700_000_000, rssi: "-#{range(30, 99)} dBm" }] if boolean
      { address: ["02:00:00:0C:%02X:%02X" % [range(0, 255), range(0, 255)]], last_seen: [1_700_000_000] }.merge(extra)
    }.check(200) do |result|
      BlueHydra::Device.dataset.delete
      kept = write(result, described_class.new)
      expect(shape.(kept.values)).to eq(shape.(BlueHydra::Device.first(id: kept.id).values)), result.inspect
      expect(kept.new? || kept.modified?).to be(false), result.inspect
    end
  end

  it "ships the defaults of a new device, and not again with its next change" do
    record = write(seen(address).except(:le_mode))
    expect(record.filthy_attributes).to include(:le_mode, :classic_mode)
    expect(write(seen(address, name: ["two"]).except(:le_mode)).filthy_attributes).to eq([:name])
  end

  it "finds a device stored before it was made, by address and by UAP/LAP" do
    kept = BlueHydra::Device.new(address: address, name: "kept", status: "online").tap(&:save)
    expect(write(seen(address)).id).to eq(kept.id)
    other = described_class.new
    expect(write(seen("02:FF:00:0C:00:01"), other).id).to eq(kept.id)
  end

  it "finds a device whose save raised after its row was written" do
    write(seen("02:00:00:0C:00:09"))
    allow_any_instance_of(BlueHydra::Device).to receive(:after_save).and_raise("sync failed")
    expect { write(seen(address)) }.to raise_error("sync failed")
    allow_any_instance_of(BlueHydra::Device).to receive(:after_save).and_call_original
    write(seen(address))
    expect(stored(address).size).to eq(1)
  end

  it "stores a device again that a sweep deleted" do
    write(seen(address))
    BlueHydra::Device.dataset.delete
    recent.clear
    write(seen(address))
    expect(stored(address).size).to eq(1)
  end

  it "reads the addresses again only after many were added" do
    small = described_class.new(described_class::MAX, 2)
    read  = lambda do |n|
      small.clear
      lookups(/SELECT `address` FROM/) { write(seen("02:00:00:0E:00:%02X" % n), small) }
    end
    expect((1..5).map(&read)).to eq([1, 0, 0, 1, 0])
  end

  # Property: any sequence of results stores the same rows with the cache as
  # without it.
  it "stores what a read of every record would" do
    addresses = ["02:00:00:0C:00:01", "02:01:00:0C:00:01", "02:00:00:0C:00:02"]
    beacon    = { le_proximity_uuid: ["b1e4d7a0-5c3f-4e21-9a6b-0aa010000001"], le_major_num: [1], le_minor_num: [2] }
    rows      = lambda do |results, cache|
      BlueHydra::Device.dataset.delete
      results.each { |result| write(result, cache) }
      BlueHydra::DB[BlueHydra::Database::DEVICES].order(:id).map { |row| row.except(:id, :uuid, :created_at, :updated_at) }
    end
    property_of {
      Array.new(range(2, 12)) do
        extra = {}
        extra[:name]             = [choose("one", "two", "nul\0cut")] if boolean
        extra[:le_address_type]  = [choose("Public", "Random")] if boolean
        extra[:le_flags]         = [choose("LE General Discoverable Mode", "BR/EDR Not Supported")] if boolean
        extra[:le_rssi]          = [{ t: 1_700_000_000, rssi: "-#{range(30, 99)} dBm" }] if boolean
        extra[:classic_mode]     = [true] if boolean
        extra.merge!(beacon) if boolean
        { address: [choose(*addresses)], last_seen: [1_700_000_000 + range(0, 500)], le_mode: [true] }.merge(extra)
      end
    }.check(100) do |results|
      expect(rows.(results, described_class.new)).to eq(rows.(results, nil)), results.inspect
    end
  end

  it "warns of a duplicate UAP/LAP when a device gets its address, not on each later write" do
    ["02:01:00:0C:00:01", "02:02:00:0C:00:01"].each { |twin| BlueHydra::Device.new(address: twin, status: "online").save }
    3.times { write(seen(address)) }
    expect(BlueHydra.logger).to have_received(:warn).with("Duplicate UAP/LAP detected: 00:0C:00:01.").once
  end
end
