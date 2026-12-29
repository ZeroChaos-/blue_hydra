require "spec_helper"
require "support/vhci"
require "pty"
require "io/console"
require "tmpdir"
load File.expand_path("../../tools/discovery-windows", __dir__)
require_relative "../../tools/vt_screen"

# bin/blue_hydra end to end against the emulated peers in ci/vhci/peers.rb:
# real btmon, real sockets, a file database, the CUI on a PTY with
# log_level debug so the health counters render. What each peer should look
# like comes from what btvirt emulates (BlueZ 5.88, Core 6.2): every controller
# reports LMP 6.0, subversion 0, manufacturer 1521.
module VhciE2E
  RUN_SECONDS = Integer(ENV.fetch("BLUE_HYDRA_VHCI_E2E_SECONDS", "100"))
  ROOT = File.expand_path("../..", __dir__)
  EMULATED_VERSION = "Bluetooth 6.0 (0x0e) - Subversion 0 (0x0000)"
  EMULATED_MANUFACTURER = "The Linux Foundation (1521)"
  # Limits on the time discovery is off, against the same peers every run. Six
  # runs in the VM: scanning 89.3 to 91.8 %, longest gap 4.4 to 5.5 s, power cycle
  # 0.03 s, no watchdog re-arm. CI's arm64 runners scan about 4 points less.
  # The longest gap is a connect window that waits for a peer that does not
  # advertise. DISCOVERY_OFF_BUDGET, 7 s, ends such a window. btvirt's peer stops
  # advertising when the kernel cancels a connect that has just come up.
  # Raise MIN_SCANNING when scanning improves; do not lower it for a change that
  # costs scanning time without saying so.
  MIN_SCANNING = 85
  MAX_OFF_WINDOW = 7.5
  MAX_POWER_CYCLE = 0.5
  MAX_WATCHDOG_REARMS = 1
  GATT_SERVER_NAME = "Very Long Test Device Name For Testing ATT Protocol Operations On GATT Server"
end

describe "bin/blue_hydra against emulated controllers", :vhci do
  before(:all) do
    @dir = Dir.mktmpdir("bh-e2e")
    %w[bin lib].each { |d| FileUtils.cp_r(File.join(VhciE2E::ROOT, d), @dir) }
    File.write(File.join(@dir, "blue_hydra.yml"), {
      "bt_device" => Vhci.scanner_device, "log_level" => "debug",
      "info_scan_rate" => 45, "btmon_rawlog" => true
    }.to_yaml)

    env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => File.join(VhciE2E::ROOT, "Gemfile") }
    output = +""
    PTY.spawn(env, "bundle", "exec", "ruby", "bin/blue_hydra", chdir: @dir) do |r, w, pid|
      r.winsize = [200, 400]
      sleep 5
      w.write("\n")
      reader = Thread.new do
        loop { output << r.readpartial(65_536) }
      rescue EOFError, Errno::EIO
        nil
      end
      sleep VhciE2E::RUN_SECONDS
      Process.kill("INT", pid)
      @status = nil
      60.times do
        _, @status = Process.wait2(pid, Process::WNOHANG)
        break if @status
        sleep 0.5
      end
      unless @status
        Process.kill("KILL", pid)
        _, @status = Process.wait2(pid)
      end
      reader.join(5)
      w.close
    end
    sleep 3
    @links_after = IO.popen([File.join(Vhci.bluez, "tools/hcitool"), "-i", Vhci.scanner_device, "con"],
                            err: [:child, :out], &:read)

    @frame = VtScreen.new(200, 400).feed(output.dup.force_encoding(Encoding::UTF_8).scrub).text
    @counters = @frame.lines.each_with_object({}) do |line, acc|
      section, rest = line.split(": ", 2)
      next unless rest && rest.include?(": ")
      acc[section.strip] = rest.scan(/([a-z-]+): (-?[\d.]+)/).to_h { |k, v| [k, v.to_f] }
    end
    @scanning = @frame[/Scanning uptime: (\d+)%/, 1].to_i

    @rows = read_devices(File.join(@dir, "blue_hydra.db"))
    capture = Dir[File.join(@dir, "btmon_raw_*.log.gz")].first
    if capture
      Vhci.save("btmon_vhci_e2e.log.gz", path: capture)
      @undecoded = Zlib::GzipReader.wrap(File.open(capture)) { |gz| gz.each_line.count { |line| line.include?("Control Event: 0xffff") } }
      @discovery = DiscoveryWindows.new(capture)
      Vhci.save("discovery.txt", content: "#{@discovery}\n  re-arms      #{@counters['Discovery re-arm']}\n")
    end
    Vhci.save("e2e_blue_hydra.log", path: File.join(@dir, "blue_hydra.log"))
    Vhci.save("e2e_cui_frame.txt", content: @frame)
    Vhci.save("e2e_pty.txt", content: output)
    Vhci.save("e2e_devices.json", content: JSON.pretty_generate(@rows))
  end

  after(:all) { FileUtils.rm_rf(@dir) if @dir }

  def read_devices(path)
    db = SQLite3::Database.new(path, readonly: true, results_as_hash: true)
    db.execute("SELECT * FROM blue_hydra_devices")
  ensure
    db&.close
  end

  def row(address)
    found = @rows.select { |r| r["address"] == address }
    expect(found.size).to eq(1), "rows for #{address}: #{found.size}"
    found.first
  end

  def row_where(&block)
    found = @rows.select(&block)
    expect(found.size).to eq(1), "#{found.size} matching rows among #{@rows.map { |r| r['address'] }}"
    found.first
  end

  def counter(section, name)
    @counters.fetch(section) { raise "no #{section} line in the CUI frame:\n#{@frame}" }.fetch(name)
  end

  it "exits cleanly on SIGINT" do
    expect(@status.exitstatus).to eq(0)
  end

  # An Add Device entry outlives the shutdown power cycle, and the kernel
  # reconnects that peer at once: a SIGINT inside a CONNECT phase used to leave
  # them behind.
  it "leaves no link on the scanner after it exits" do
    expect(@links_after.lines.drop(1).join.strip).to eq(""), @links_after
  end

  it "records the LE GATT peer from its advertising, version read and GATT walk" do
    r = row(Vhci.peer("le-gatt")["address"])
    expect(r).to include("name" => "bh-vhci-gatt", "le_mode" => 1, "le_address_type" => "Public",
                         "le_connectable" => 1, "lmp_version" => VhciE2E::EMULATED_VERSION,
                         "manufacturer" => VhciE2E::EMULATED_MANUFACTURER, "gatt_device_name" => VhciE2E::GATT_SERVER_NAME)
    expect(r["appearance"]).to include("Heart Rate Belt")
    expect(JSON.parse(r["gatt_service_uuids"])).to include("Heart Rate (0x180d)")
    expect(JSON.parse(r["le_features"])).to include("LE 2M PHY")
  end

  it "records the iBeacon from its manufacturer data without connecting" do
    r = row_where { |d| d["le_proximity_uuid"] == VhciPeers::IBEACON_UUID }
    expect(r).to include("le_major_num" => VhciPeers::IBEACON_MAJOR.to_s,
                         "le_minor_num" => VhciPeers::IBEACON_MINOR.to_s,
                         "le_address_type" => "Random", "le_connectable" => 0,
                         "company" => "Apple, Inc. (76)")
    expect(r["lmp_version"]).to be_nil
  end

  it "records the privacy peer as a resolvable private address" do
    r = row_where { |d| d["company"].to_s.include?("(#{VhciPeers::TEST_COMPANY})") }
    expect(r).to include("le_address_type" => "Random", "le_random_address_type" => "(Resolvable)",
                         "le_connectable" => 1)
  end

  it "takes the name of the extended advertiser from its scan response" do
    r = row_where { |d| d["name"] == "bh-vhci-ext" }
    expect(r).to include("le_mode" => 1, "le_connectable" => 0)
  end

  it "records the classic phone from inquiry and the info scan" do
    r = row(Vhci.peer("classic-phone")["address"])
    expect(r).to include("name" => "bh-vhci-phone", "classic_mode" => 1,
                         "classic_minor_class" => "Smart phone", "lmp_version" => VhciE2E::EMULATED_VERSION,
                         "manufacturer" => VhciE2E::EMULATED_MANUFACTURER)
    expect(r["classic_major_class"]).to start_with("Phone")
    expect(JSON.parse(r["classic_features"])).to include("3 slot packets")
    expect(r["le_mode"]).not_to eq(1)
  end

  it "records the dual-mode peer once, on both transports" do
    r = row(Vhci.peer("dual")["address"])
    expect(r).to include("name" => "bh-vhci-dual", "classic_mode" => 1, "le_mode" => 1,
                         "classic_minor_class" => "Laptop", "lmp_version" => VhciE2E::EMULATED_VERSION)
  end

  it "never records the scanner itself or an absent address" do
    addresses = @rows.map { |r| r["address"] }
    expect(addresses).not_to include(Vhci.scanner_address, *Vhci.absent)
  end

  it "chunks every device apart" do
    %w[multi-address-line multiple-unique-address zero-address truncation-detected].each do |name|
      expect(counter("Chunker", name)).to eq(0), "#{name}\n#{@frame}"
    end
  end

  it "reconciles the GATT counters and completes the walk" do
    outcomes = %w[complete partial protected unchanged refreshed hash-retry busy timeout disconnected error]
    expect(counter("GATT", "attempted"))
      .to eq(counter("GATT", "in-flight") + outcomes.sum { |o| counter("GATT", o) }), @frame
    expect(counter("GATT", "complete")).to be >= 1
    expect(counter("GATT", "error")).to eq(0)
  end

  # failed was 1 in every run while a BR/EDR Connect Failed from the power
  # cycle after an info scan could strike the dual-mode peer's LE entry.
  it "auto-connects the public LE peers" do
    expect(counter("Auto-connect", "added")).to be >= 1
    expect(counter("Auto-connect", "connected")).to be >= 1
    expect(counter("Auto-connect", "failed")).to eq(0)
    expect(counter("Auto-connect", "add-err")).to eq(0)
  end

  # The privacy peer can only be reached by a direct connect, which is bound
  # to the scanner (probes_spec checks where the link comes up).
  it "connects the privacy peer directly" do
    expect(counter("Direct LE", "connected")).to be >= 1
    expect(counter("Direct LE", "error")).to eq(0)
  end

  it "keeps the controller and discovery healthy" do
    expect(counter("Controller", "drops")).to eq(0)
    expect(counter("Discovery re-arm", "refused")).to eq(0)
  end

  it "opens the mgmt socket where btmon learns of it" do
    expect(@undecoded).to eq(0)
  end

  # From the kernel's Discovering events in the capture; the CUI's own figure
  # has to agree with them.
  it "keeps discovery on for most of the run" do
    expect(@discovery.scanning_percentage).to be >= VhciE2E::MIN_SCANNING, @discovery.to_s
    expect(@scanning).to be_within(8).of(@discovery.scanning_percentage), @discovery.to_s
  end

  it "leaves no long gap in discovery" do
    expect(@discovery.windows.max).to be <= VhciE2E::MAX_OFF_WINDOW, @discovery.to_s
  end

  it "powers the controller back on without a pause" do
    expect(@discovery.power).not_to be_empty
    expect(@discovery.power.sort[@discovery.power.size / 2]).to be <= VhciE2E::MAX_POWER_CYCLE, @discovery.to_s
  end

  it "re-arms discovery on events, not by the watchdog" do
    expect(counter("Discovery re-arm", "watchdog")).to be <= VhciE2E::MAX_WATCHDOG_REARMS, @frame
  end
end
