require 'spec_helper'
require 'tempfile'
load File.expand_path("../tools/discovery-windows", __dir__)

describe DiscoveryWindows do
  def capture(*events)
    file = Tempfile.new("btmon")
    events.each do |at, header, body|
      minutes, seconds = at.divmod(60)
      file.puts format("%-60s 2016-01-01 %02d:%02d:%09.6f", header, minutes / 60 % 24, minutes % 60, seconds)
      file.puts "        #{body}" if body
    end
    file.close
    described_class.new(file.path)
  end

  def discovering(at, on)
    [at, "@ MGMT Event: Discovering (0x0013) plen 2", "Discovery: #{on ? 'Enabled (0x01)' : 'Disabled (0x00)'}"]
  end

  def command(at, name)
    [at, "ruby[1]: @ MGMT Command: #{name} plen 1"]
  end

  it "measures from the first time discovery is on, a gap still open at the end included" do
    result = capture([0, "> HCI Event: Unknown"], discovering(1, false), discovering(10, true),
                     discovering(12, false), discovering(14, true), discovering(28, false),
                     [30, "> HCI Event: Unknown"])
    expect(result.windows.map { |w| w.round(3) }).to eq([2.0, 2.0])
    expect(result.span).to be_within(0.001).of(20)
    expect(result.scanning_percentage).to be_within(0.01).of(80)
  end

  it "times each Set Powered to the next power or discovery command" do
    result = capture(command(1, "Set Powered"), command(2, "Set Powered"), command(2.5, "Start Discovery"),
                     command(9, "Stop Discovery"))
    expect(result.power.map { |p| p.round(3) }).to eq([1.0, 0.5])
  end

  it "measures across midnight, more than once, with lines slightly out of order" do
    midnight = 86_400
    result = capture(discovering(midnight - 10, true), discovering(midnight - 1, false), [midnight + 1, "> HCI Event: Unknown"],
                     [midnight - 0.5, "> HCI Event: Unknown"], discovering(midnight + 2, true),
                     *(1..4).map { |i| [midnight + i * midnight / 4, "> HCI Event: Unknown"] },
                     [2 * midnight + 90, "> HCI Event: Unknown"])
    expect(result.windows.map { |w| w.round(3) }).to eq([3.0])
    expect(result.span).to be_within(0.001).of(midnight + 100)
  end

  it "counts no scanning in a capture where discovery never came on" do
    expect(capture(discovering(1, false), [5, "> HCI Event: Unknown"]).scanning_percentage).to eq(0)
  end

  it "reads the end-to-end fixture" do
    result = described_class.new(File.expand_path("fixtures/btmon_vhci_e2e.log", __dir__))
    expect(result.windows.count { |w| w > 1.5 }).to eq(4)
    expect(result.to_s).to include("scanning", "off windows", "power cycle")
  end
end
