require 'spec_helper'

describe BlueHydra::Adapter do
  before do
    @config = BlueHydra.config.dup
    BlueHydra.config["bt_device"] = "hci1"
    BlueHydra.config["bt_connect_device"] = "hci2"
    allow(BlueHydra.logger).to receive(:warn)
  end

  after { BlueHydra.config.replace(@config) }

  it "follows a changed index in its own setting only" do
    adapter = described_class.new("bt_connect_device", address: "02:00:00:00:00:02")
    expect(adapter.follow(2)).to eq(false)
    expect(adapter.follow(4)).to eq(true)
    expect([adapter.name, adapter.index]).to eq(["hci4", 4])
    expect(BlueHydra.config["bt_device"]).to eq("hci1")
    expect(BlueHydra.logger).to have_received(:warn).with("hci2 came back as hci4, following it").once
  end
end
