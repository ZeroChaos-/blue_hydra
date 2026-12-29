require "spec_helper"
require "support/vhci"
require_relative "../../ci/vhci/landing"

# bin/blue_hydra among 720 devices, 360 of which come on within four seconds
# (ci/vhci/crowd.rb). The limits leave room for a slow runner; README has the
# figures of a fast one. A result that is out of them is easiest to look into
# with ci/vhci/landing.rb, which prints this report.
describe "an aircraft landing", :vhci do
  before(:all) do
    results  = ENV["BLUE_HYDRA_VHCI_OUT"]
    @landing = Landing.new(out: results && Dir.mktmpdir("landing-", results), cruise: 5)
    @result  = @landing.run
    puts @landing.report
  end

  let(:result) { @result }

  it "ends cleanly, with no error logged" do
    expect(result).to include(exit: 0, errors: [])
  end

  it "stores nearly every device, each soon after it is first heard" do
    expect(result[:heard]).to be >= 0.85 * result[:devices]
    expect(result[:stored]).to be >= result[:heard] - 5
    expect(result[:shed]).to eq(0)
    expect(result[:delay][:median]).to be < 1
  end

  it "loses no command reply or connection event to the crowd's advertisements" do
    expect(result[:dropped]).to include(mgmt: 0, hci: 0)
  end

  it "loses nothing of what btmon has to tell either" do
    expect(result[:dropped]).to include(btmon: 0)
  end

  it "keeps discovery on for a good part of the time however many devices there are to connect to" do
    expect(result[:landed][:scanning]).to be >= 25
  end

  it "still finds classic devices, which takes an uninterrupted discovery" do
    expect(result[:inquiries]).to be >= 1
    expect(result[:classic_stored]).to be >= 20
    expect(result[:classic_info]).to be >= 1
  end

  it "reads versions through both ways of connecting" do
    expect(result[:versions]).to be >= 5
    expect(result[:counters][:auto_connect_connected]).to be >= 1
    expect(result[:counters][:le_direct_connected]).to be >= 1
  end
end
