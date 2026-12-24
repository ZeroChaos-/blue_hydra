require 'spec_helper'

describe "the suite's in-memory database" do
  it "is not a file" do
    expect(BlueHydra::DB.opts[:database]).to eq(":memory:")
    expect(BlueHydra::DB.fetch("PRAGMA database_list").map(:file)).to eq([""])
  end

  # A second connection to an in-memory database is a second, empty, database.
  it "is the same one for every thread, used at once or not" do
    device = BlueHydra::Device.new(address: "02:DB:00:00:00:01")
    device.save
    found = Array.new(8) do
      Thread.new { Array.new(50) { BlueHydra::Device.where(address: device.address).count } }
    end.flat_map(&:value)
    expect(found.uniq).to eq([1])
  end
end
