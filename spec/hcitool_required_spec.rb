require 'spec_helper'

# Classic info scans run hcitool, which BlueZ ships only among its deprecated
# tools. On a host without it, execute3 raised ENOENT out of every classic
# info scan and the discovery loop crashed and slept 20 s, cycle after cycle
# (seen in the virtual-controller spike, TODO items 22 and 23). Until item 4
# replaces hcitool, a missing one is fatal whenever info scans are on.
describe "BlueHydra::Runner without hcitool" do
  let(:runner)  { BlueHydra::Runner.new }
  let(:address) { "02:00:00:00:00:0B" }

  before do
    @exits = []
    # exit would end the spec process; record it and unwind to the example.
    allow(runner).to receive(:exit) do |status|
      @exits << status
      throw :exited
    end
    %i[fatal error info debug].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(BlueHydra).to receive(:send_event)
  end

  after { runner.discovery_thread&.join(5) }

  def expect_one_hcitool_fatal(detail)
    expect(@exits).to eq([1])
    expect(BlueHydra.logger).to have_received(:fatal).once
    expect(BlueHydra.logger).to have_received(:fatal)
      .with(a_string_including("hcitool could not be found or run (#{detail})")
              .and(a_string_including("--no-info"))
              .and(a_string_including("bluez-deprecated")))
    expect(BlueHydra).to have_received(:send_event)
      .with('blue_hydra', hash_including(key: 'blue_hydra_hcitool_missing', severity: 'FATAL')).once
  end

  describe "at start" do
    # The thread, when one starts, ends at once: its first collaborator raises
    # and the thread's outer rescue logs it.
    before { allow(BlueHydra::Mgmt).to receive(:new).and_raise(RuntimeError, "harness: stop here") }

    it "exits before any discovery thread exists when info scans are on" do
      allow(BlueHydra::Command).to receive(:which).with("hcitool").and_return(nil)

      catch(:exited) { runner.start_discovery_thread }

      expect_one_hcitool_fatal("not on PATH")
      expect(runner.discovery_thread).to be_nil
      expect(BlueHydra::Mgmt).not_to have_received(:new)
    end

    it "starts the discovery thread without hcitool when info scans are off (--no-info)" do
      allow(BlueHydra).to receive(:info_scan).and_return(false)
      allow(BlueHydra::Command).to receive(:which).with("hcitool").and_return(nil)

      catch(:exited) { runner.start_discovery_thread }

      expect(@exits).to eq([])
      expect(runner.discovery_thread.join(5)).not_to be_nil
      expect(BlueHydra.logger).not_to have_received(:fatal)
    end

    it "starts the discovery thread when hcitool is on PATH" do
      allow(BlueHydra::Command).to receive(:which).with("hcitool").and_return("/usr/bin/hcitool")

      catch(:exited) { runner.start_discovery_thread }

      expect(@exits).to eq([])
      expect(runner.discovery_thread.join(5)).not_to be_nil
      expect(BlueHydra.logger).not_to have_received(:fatal)
    end
  end

  describe "during a classic info scan" do
    before { allow(runner).to receive(:disable_scan_before_connect) }

    it "exits when hcitool can no longer be run, instead of crashing the discovery loop" do
      detail = "hcitool -i hci0 info #{address}: No such file or directory - hcitool"
      allow(BlueHydra::Command).to receive(:execute3).and_return({ stderr: detail, exit_code: 127 })

      catch(:exited) { runner.run_classic_info_scan({ command: :info, address: address }) }

      expect_one_hcitool_fatal(detail)
    end

    it "still logs any other hcitool error and carries on" do
      allow(BlueHydra::Command).to receive(:execute3).and_return({ stderr: "Device is not available.", exit_code: 1 })

      catch(:exited) { runner.run_classic_info_scan({ command: :info, address: address }) }

      expect(@exits).to eq([])
      expect(BlueHydra.logger).to have_received(:error).with(/Error with info command/)
      expect(BlueHydra.logger).to have_received(:error).with("Device is not available.")
    end
  end
end
