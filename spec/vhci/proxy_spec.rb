require "spec_helper"
require "support/vhci"
require "support/vhci_proxy"
require "tmpdir"
require "zlib"

# Controllers btvirt cannot emulate, through VhciProxy over a spare btvirt
# controller: one with no address (an LE-only dongle without a public
# address, TODO item 26) and one that comes back under another index (item
# 20). Matching a returning controller by its USB path still needs hardware:
# vhci controllers have no parent device.
module VhciProxySpec
  ROOT = File.expand_path("../..", __dir__)
  # Unique, so Mgmt follows it by address alone; locally administered.
  ADDRESS = "0E:B4:7C:00:00:01".freeze
  # A Link from a direct connect is handed to the GATT scanner only once it
  # is up, so a walk from that source shows the connect succeeded.
  DIRECT_WALK = /gatt: walk \S+ outcome=\S+ .*source=direct/

  # bin/blue_hydra -d with log_level debug in a copy of the tree.
  class BlueHydraRun
    attr_reader :dir, :status

    def initialize(device)
      @dir = Dir.mktmpdir("bh-proxy")
      %w[bin lib].each { |d| FileUtils.cp_r(File.join(ROOT, d), @dir) }
      File.write(File.join(@dir, "blue_hydra.yml"),
                 { "bt_device" => device, "log_level" => "debug", "btmon_rawlog" => true }.to_yaml)
      env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile") }
      @pid = spawn(env, "bundle", "exec", "ruby", "bin/blue_hydra", "-d", chdir: @dir,
                   out: File.join(@dir, "stdout.txt"), err: [:child, :out])
    end

    def log
      path = File.join(@dir, "blue_hydra.log")
      File.exist?(path) ? File.read(path) : ""
    end

    def stop
      Process.kill("INT", @pid)
      _, @status = Vhci.wait_until(60) { Process.wait2(@pid, Process::WNOHANG) }
      unless @status
        Process.kill("KILL", @pid)
        _, @status = Process.wait2(@pid)
      end
      @status
    end

    def remove
      FileUtils.rm_rf(@dir)
    end
  end
end

describe "controllers emulated through VhciProxy", :vhci do
  # An answer can be due after the host has powered the controller off.
  it "goes on answering after an event the host was no longer up for" do
    proxy = VhciProxy.new(Vhci.proxy_backends.first, address: VhciProxySpec::ADDRESS).start
    power = ->(on) { proxy.send(:mgmt_command, VhciProxy::MGMT_OP_SET_POWERED, proxy.index, [on].pack("C")) }
    expect(power.call(1)).to eq(VhciProxy::MGMT_STATUS_SUCCESS)
    expect(power.call(0)).to eq(VhciProxy::MGMT_STATUS_SUCCESS)
    disconnect_complete = [0x04, 0x05, 4, 0, 0x0801, 0x16].pack("CCCCvC")
    expect { proxy.send(:to_host, disconnect_complete) }.not_to raise_error
    expect(power.call(1)).to eq(VhciProxy::MGMT_STATUS_SUCCESS)
  ensure
    proxy&.stop
  end

  # Mounted in the VM (BlueZ's test-runner), not in a host-vhci container.
  def debugfs?
    Dir.exist?("/sys/kernel/debug/bluetooth")
  end

  def debugfs_identity(index)
    File.read("/sys/kernel/debug/bluetooth/hci#{index}/identity")
  end

  def drain(queue)
    events = []
    events << queue.pop(true) until queue.empty?
    events
  rescue ThreadError
    events
  end

  describe "an LE-only controller with no address" do
    before(:all) do
      BlueHydra.logger.level = Logger::DEBUG
      @proxy = VhciProxy.new(Vhci.proxy_backends.first, le_only: true).start
      @mgmt = BlueHydra::Mgmt.new(@proxy.index)
      @address = @mgmt.read_address
      @powered = @mgmt.set_powered(true)
      @assigned = @mgmt.assigned_static_address
    end

    after(:all) do
      @mgmt&.close
      @proxy&.stop
    end

    # hci_dev_open_sync refuses EADDRNOTAVAIL with neither a public nor a
    # static address; set_powered sets a static one and powers on again.
    it "powers on through the static address Mgmt sets" do
      expect(@address).to eq(BlueHydra::Mgmt::NO_ADDRESS)
      expect(@powered).to eq(BlueHydra::Mgmt::STATUS_SUCCESS)
      expect(@assigned).to match(/\A[C-F]\h(:\h\h){5}\z/)
      supported, current = @mgmt.read_settings
      expect(current & BlueHydra::Mgmt::SETTING_POWERED).not_to eq(0)
      expect(supported & BlueHydra::Mgmt::SETTING_BREDR).to eq(0), BlueHydra::Mgmt.settings_label(supported)
    end

    it "has the assigned address as its identity in debugfs" do
      skip "debugfs is not mounted" unless debugfs?
      expect(debugfs_identity(@proxy.index).upcase).to start_with("#{@assigned} (TYPE 1)")
    end

    it "resolves the LE identity to the assigned address" do
      _supported, current = @mgmt.read_settings
      identity = BlueHydra::LocalIdentity.resolve(public_address: @address, current_settings: current,
                                                  index: @proxy.index, assigned: @assigned)
      expect(identity.to_h).to include(address: @assigned, type: BlueHydra::Mgmt::LE_RANDOM, source: :assigned)
    end

    # hci_get_route matches the bind against hci_copy_identity_address, the
    # static address here; anything else fails at once with EHOSTUNREACH.
    it "connects LeConnect bound to that identity to the LE peer" do
      address = Vhci.peer("le-gatt")["address"]
      drain(@mgmt.connection_events)
      outcome = BlueHydra::LeConnect.new(@proxy.index, connect_timeout: 5, link_hold: 0.5,
                                         local_identity: -> { [@assigned, BlueHydra::Mgmt::LE_RANDOM] })
                                    .connect_batch({ address => BlueHydra::Mgmt::LE_PUBLIC }, Time.now + 7)
      expect(outcome[address]).to eq(:connected)
      expect(drain(@mgmt.connection_events)).to include(a_hash_including(type: :connected, address: address))
    end
  end

  # TODO item 26's dongle run, emulated: the Runner powers the controller on
  # before resolving its identity, Mgmt sets the static address, and direct
  # LE connects (the privacy peer) bind to it.
  describe "bin/blue_hydra on an LE-only controller with no address" do
    before(:all) do
      @proxy = VhciProxy.new(Vhci.proxy_backends.first, le_only: true).start
      @run = VhciProxySpec::BlueHydraRun.new("hci#{@proxy.index}")
      Vhci.wait_until(120) { @run.log.match?(VhciProxySpec::DIRECT_WALK) }
      @status = @run.stop
      @log_text = @run.log
      Vhci.save("proxy_no_address_blue_hydra.log", content: @log_text)
    end

    after(:all) do
      @proxy&.stop
      @run&.remove
    end

    it "sets a static address and binds LE connects to it" do
      expect(@log_text).to match(/mgmt: hci#{@proxy.index} has no public or static address; set static random address/)
      expect(@log_text).to include("LE connects bind to hci#{@proxy.index}'s static random identity (from assigned)")
    end

    it "connects the privacy peer directly" do
      expect(@log_text).to match(VhciProxySpec::DIRECT_WALK)
      expect(@log_text).not_to match(/le_connect: \S+ (-> error|failed)/)
    end

    it "exits cleanly, with no FATAL" do
      expect(@status.exitstatus).to eq(0)
      expect(@log_text).not_to include("FATAL")
    end
  end

  describe "bin/blue_hydra on a controller that comes back under another index" do
    def btmon_on?(index)
      Dir["/proc/[0-9]*/cmdline"].any? do |path|
        File.read(path).tr("\0", " ").match?(/btmon .*-i hci#{index}\b/)
      rescue SystemCallError
        false
      end
    end

    def gunzip(path)
      text = +""
      Zlib::GzipReader.open(path) { |gz| gz.each_line { |line| text << line } }
      text
    rescue Zlib::Error, EOFError
      text
    end

    before(:all) do
      @proxy = VhciProxy.new(Vhci.proxy_backends.first, address: VhciProxySpec::ADDRESS).start
      @old = @proxy.index
      @run = VhciProxySpec::BlueHydraRun.new("hci#{@old}")
      Vhci.wait_until(60) { @run.log.include?("LE connects bind to hci#{@old}") }
      sleep 10

      @moved_at = Time.now
      @new = @proxy.reopen(occupy_old_index: true)
      mgmt_line = /mgmt: hci#{@old} came back as hci#{@new}$/
      Vhci.wait_until(40) do
        text = @run.log
        @mgmt_followed ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) if text.match?(mgmt_line)
        @btmon_moved ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) if btmon_on?(@new)
        @mgmt_followed && @btmon_moved
      end
      sleep 20

      @status = @run.stop
      @log_text = @run.log
      @after_move = Dir[File.join(@run.dir, "btmon_raw_*.log.gz")]
                    .select { |f| f[/btmon_raw_(\d+)/, 1].to_i >= @moved_at.to_i }
                    .map { |f| gunzip(f) }.join
      Vhci.save("proxy_follow_blue_hydra.log", content: @log_text)
    end

    after(:all) do
      @proxy&.stop
      @run&.remove
    end

    it "moves the proxy to a new index with the same address" do
      expect(@new).not_to eq(@old)
      expect(@proxy.dummy_index).to eq(@old)
    end

    it "follows the controller in Mgmt and in the Runner" do
      expect(@log_text).to match(/mgmt: hci#{@old} came back as hci#{@new}$/)
      expect(@log_text).to match(/(?<!mgmt: )hci#{@old} came back as hci#{@new}, following it/)
    end

    it "restarts btmon on the new index within 3 s of Mgmt following" do
      expect(@mgmt_followed).to be_truthy, "no Mgmt follow in the log"
      expect(@btmon_moved).to be_truthy, "no btmon -i hci#{@new}"
      expect(@btmon_moved - @mgmt_followed).to be < 3
    end

    it "sees the peers through the new btmon" do
      peers = %w[le-gatt le-ext classic-phone dual].map { |role| Vhci.peer(role)["address"] }
      expect(peers.select { |address| @after_move.include?(address) }).not_to be_empty,
                                                                          "#{@after_move.bytesize} bytes after the move"
    end

    it "exits cleanly, with no FATAL" do
      expect(@status.exitstatus).to eq(0)
      expect(@log_text).not_to include("FATAL")
    end
  end

  # Neither controller has an address, and the moved one lost its static
  # address (host state) with the old kernel device, so nothing tells the two
  # apart: Mgmt must not follow either, and the wait ends in
  # on_controller_gone.
  describe "two controllers with no address, one moved" do
    before(:all) do
      @proxies = Vhci.proxy_backends.first(2).map { |b| VhciProxy.new(b, le_only: true).start }
      @proxies.each do |proxy|
        mgmt = BlueHydra::Mgmt.new(proxy.index)
        mgmt.read_address
        mgmt.set_powered(true)
        mgmt.close
      end
    end

    after(:all) { @proxies&.each(&:stop) }

    it "does not follow it and gives up" do
      stub_const("BlueHydra::Mgmt::CONTROLLER_RETURN_TIMEOUT", 8)
      allow(BlueHydra.logger).to receive(:debug).and_call_original
      allow(BlueHydra.logger).to receive(:warn).and_call_original
      moved = @proxies.first
      old = moved.index
      mgmt = BlueHydra::Mgmt.new(old, wait_for_controller: true, address: BlueHydra::Mgmt::NO_ADDRESS,
                                      identify: ->(index) { BlueHydra::ControllerKey.read(index) })
      gone = []
      mgmt.on_controller_gone = ->(error) { gone << error }
      expect(mgmt.read_settings).not_to be_nil
      expect(BlueHydra::ControllerKey.read(old).identity).not_to be_nil if debugfs?

      moved.reopen(occupy_old_index: true)
      expect(moved.index).not_to eq(old)
      expect(Vhci.wait_until(30) { gone.size == 1 }).to be_truthy
      expect(mgmt.index).to eq(old)
      expect(mgmt.index_move_count).to eq(0)
      expect(BlueHydra.logger).to have_received(:debug)
        .with(/2 controllers answer with hci#{old}'s address and nothing tells one of them apart/).at_least(:once)
      expect(BlueHydra.logger).not_to have_received(:warn).with(/came back as/)
    ensure
      mgmt&.close
    end
  end
end
