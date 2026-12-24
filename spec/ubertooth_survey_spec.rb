require 'spec_helper'
require 'tmpdir'

describe BlueHydra::UbertoothSurvey do
  let(:survey) { described_class.new }

  def packet(lap)
    "systime=1700000000 ch= 9 LAP=#{lap} err=0 clkn=1 clk_offset=1 s=-50 n=-90 snr=40\n"
  end

  it "joins a UAP to the packet reported just before it, padding a one-digit UAP" do
    expect(survey.address(packet("9e8b33"))).to be_nil
    expect(survey.address(packet("00ab12"))).to be_nil
    expect(survey.address("UAP = 0x5 found after 6 total packets.\n")).to eq("00:00:05:00:AB:12")
    survey.address(packet("9e8b33"))
    expect(survey.address("Correct CRC! UAP = 0xc4 found after 2 total packets.\n")).to eq("00:00:C4:9E:8B:33")
  end

  it "reads the closing list of ubertooth-rx and of ubertooth-scan, which adds a name" do
    expect(survey.address("??:??:C4:9E:8B:33\n")).to eq("00:00:C4:9E:8B:33")
    expect(survey.address("??:??:C4:9E:8B:33\tsome name\n")).to eq("00:00:C4:9E:8B:33")
  end

  it "reports nothing for an address whose UAP is unknown, or a line with no address" do
    ["??:??:??:9E:8B:33\n", "Survey Results\n", "UAP = 0x5 found after 6 total packets.\n", "\n",
     "AFH map: 0x00000000000000000000\n"].each do |line|
      expect(survey.address(line)).to be_nil
    end
  end

  describe "BlueHydra::Runner#ubertooth_scan" do
    let(:runner) { BlueHydra::Runner.new }

    it "queues a device while the scan is still running, and keeps results when the tool also writes to stderr" do
      allow(BlueHydra).to receive(:info_scan).and_return(true)
      runner.result_queue    = Queue.new
      runner.info_scan_queue = Queue.new
      runner.query_history   = {}
      Dir.mktmpdir("bh-ubertooth-spec") do |dir|
        go   = File.join(dir, "go")
        tool = File.join(dir, "tool")
        File.write(tool, <<~SH)
          echo 'host tools are older than the firmware' >&2
          echo '#{packet("9e8b33").chomp}'
          echo 'UAP = 0xc4 found after 6 total packets.'
          until [ -e #{go} ]; do sleep 0.05; done
          echo 'Survey Results'
          echo '??:??:C4:9E:8B:33'
        SH
        runner.instance_variable_set(:@ubertooth_command, "sh #{tool}")
        scan = Thread.new { runner.ubertooth_scan }
        begin
          expect(runner.result_queue.pop(timeout: 10)).to include(address: ["00:00:C4:9E:8B:33"], classic_mode: [true])
          expect(runner.info_scan_queue.pop(timeout: 10)).to include(command: :info, address: "00:00:C4:9E:8B:33")
          expect(scan).to be_alive
          File.write(go, "")
          expect(scan.join(10)).not_to be_nil
        ensure
          scan.kill
          scan.join
        end
      end
      expect(runner.result_queue.pop(timeout: 0)).to include(address: ["00:00:C4:9E:8B:33"])
      expect(runner.info_scan_queue).to be_empty
    end
  end
end
