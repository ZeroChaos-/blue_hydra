require 'spec_helper'

# bt_device listens and bt_connect_device connects.
describe "BlueHydra::Runner with two adapters" do
  let(:success) { BlueHydra::Mgmt::STATUS_SUCCESS }
  let(:runner)  { BlueHydra::Runner.new }
  let(:ears)    { instance_double(BlueHydra::Mgmt, controller_ready?: true) }
  let(:hands)   { BlueHydra::ConnectorMgmt.new(2) }

  before do
    @config = BlueHydra.config.dup
    BlueHydra.config["bt_device"] = "hci1"
    BlueHydra.config["bt_connect_device"] = "hci2"
    stub_const("BlueHydra::CONNECTOR_ADDRESS", "02:00:00:00:00:02")
    %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(runner).to receive(:refresh_le_identity_if_restored)
    runner.listener.mgmt      = ears
    runner.mgmt               = hands
    runner.auto_connect_list  = {}
    runner.le_pending         = {}
    runner.le_direct_pending  = {}
    runner.query_history      = {}
    runner.le_info_scan_queue = Queue.new
    runner.info_scan_queue    = Queue.new
    runner.l2ping_queue       = Queue.new
  end

  after { BlueHydra.config.replace(@config) }

  def mono
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  it "connects from bt_connect_device and listens on bt_device" do
    expect(runner.two_adapters?).to eq(true)
    expect([runner.listener.name, runner.adapter.name]).to eq(%w[hci1 hci2])
    expect(runner.adapter.address).to eq("02:00:00:00:00:02")
    expect(runner.mgmt_index).to eq(2)
  end

  it "never sends a discovery command to the connector" do
    allow(hands).to receive(:send_command)
    allow(hands).to receive(:exec_command)
    expect(hands.start_discovery).to eq(success)
    expect(hands.stop_discovery).to eq(success)
    hands.send(:restart_discovery)
    hands.send(:resume_discovery_after_return)
    runner.send(:disable_scan_before_connect)
    runner.resume_discovery_after_connects
    expect(hands).not_to have_received(:send_command)
    expect(hands).not_to have_received(:exec_command)
    expect(hands.discovery_off_for).to eq(0.0)
  end

  it "waits for nothing before it connects" do
    runner.info_scan_queue.push({ command: :info, address: "02:00:00:00:00:09" })
    started = mono
    runner.scan_phase(5)
    expect(mono - started).to be < 1
  end

  it "ends the wait when a classic device is queued" do
    thread = Thread.new { runner.scan_phase(20) }
    sleep 0.01 until thread.stop?
    runner.push_to_queue(:classic, "02:00:00:00:00:09")
    expect(thread.join(2)).to eq(thread)
  ensure
    thread&.kill
    BlueHydra::ConnectTracker.forget("02:00:00:00:00:09")
  end

  it "starts nothing while the listener is gone" do
    allow(ears).to receive(:controller_ready?).and_return(false)
    allow(runner).to receive(:run_le_direct_batch)
    runner.info_scan_queue.push({ command: :info, address: "02:00:00:00:00:09" })
    runner.le_direct_pending["02:00:00:00:00:08"] = 1
    started = mono
    runner.scan_phase(1)
    expect(mono - started).to be >= 0.9
    runner.le_direct_connect_phase
    expect(runner).not_to have_received(:run_le_direct_batch)
    expect(runner.classic_drain_over?(Time.now)).to eq(true)
  end

  it "asks neither of its own adapters" do
    [runner.listener, runner.adapter].each do |adapter|
      runner.push_to_queue(:classic, adapter.address)
      runner.push_to_queue(:le, adapter.address)
    end
    expect(runner.info_scan_queue).to be_empty
    expect(runner.le_info_scan_queue).to be_empty
  end

  it "restarts only the btmon of the adapter that moved" do
    process = instance_double(BlueHydra::HelperProcess, post: nil)
    runner.instance_variable_set(:@connector_btmon_process, process)
    runner.command = "btmon -T -i hci1"
    allow(runner).to receive(:restart_btmon_thread)
    runner.follow_controller(4, runner.adapter)
    expect(process).to have_received(:post).with(:run, "btmon -T -i hci4")
    expect(runner).not_to have_received(:restart_btmon_thread)
    runner.follow_controller(5, runner.listener)
    expect(runner).to have_received(:restart_btmon_thread).once
    expect(BlueHydra.config.values_at("bt_device", "bt_connect_device")).to eq(%w[hci5 hci4])
  end

  it "names the adapter that did not come back" do
    allow(BlueHydra.logger).to receive(:fatal)
    allow(BlueHydra).to receive(:send_event)
    expect { runner.bluez_not_ready_fatal(ControllerAbsentError.new(60.0), "hci1") }.to raise_error(SystemExit)
    expect(BlueHydra).to have_received(:send_event).with('blue_hydra', hash_including(message: a_string_including("hci1")))
  end
end
