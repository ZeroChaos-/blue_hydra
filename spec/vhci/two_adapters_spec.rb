require "spec_helper"
require "support/vhci"
require "support/vhci_proxy"
require "tmpdir"
require "zlib"

# bin/blue_hydra with one adapter that listens and one that connects. Both are
# proxies (VhciProxy) over spare controllers, so that they can go away.
describe "bin/blue_hydra with two adapters", :vhci do
  root = File.expand_path("../..", __dir__)

  def start_adapters(listener: {}, connector: {})
    @proxies = Vhci.proxy_backends.first(2).zip([listener, connector]).map do |backend, options|
      VhciProxy.new(backend, **options).start
    end
  end

  define_method(:start_blue_hydra) do |settings|
    @dir = Dir.mktmpdir("bh-two")
    %w[bin lib].each { |d| FileUtils.cp_r(File.join(root, d), @dir) }
    File.write(File.join(@dir, "blue_hydra.yml"),
               { "log_level" => "debug", "btmon_rawlog" => true }.merge(settings).to_yaml)
    env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => File.join(root, "Gemfile") }
    @pid = spawn(env, "bundle", "exec", "ruby", "bin/blue_hydra", "-d", chdir: @dir,
                 out: File.join(@dir, "stdout.txt"), err: [:child, :out], pgroup: true)
  end

  def settings
    { "bt_device" => "hci#{@proxies[0].index}", "bt_connect_device" => "hci#{@proxies[1].index}" }
  end

  def log
    File.read(File.join(@dir, "blue_hydra.log"))
  rescue Errno::ENOENT
    ""
  end

  def rows
    db = SQLite3::Database.new(File.join(@dir, "blue_hydra.db"), readonly: true, results_as_hash: true)
    db.execute("SELECT * FROM blue_hydra_devices")
  rescue SQLite3::Exception
    []
  ensure
    db&.close
  end

  def exit_status(timeout)
    _, @status = Vhci.wait_until(timeout) { Process.wait2(@pid, Process::WNOHANG) }
    @status&.exitstatus
  end

  def stop_blue_hydra
    Process.kill("INT", @pid)
    exit_status(40)
  end

  # What btmon showed of each adapter: the listener's capture and the connector's.
  def captures
    files = Dir[File.join(@dir, "btmon_raw_*.log.gz")].partition { |file| !File.basename(file).include?("_hci") }
    files.map { |own| own.map { |file| Zlib::GzipReader.open(file, &:read) }.join.scrub }
  end

  def tidy(name)
    unless @status
      Process.kill("KILL", @pid) rescue nil
      Process.wait(@pid) rescue nil
    end
    @proxies&.each(&:stop)
    Vhci.drop_peer_links
    Vhci.save("two_adapters_#{name}.log", path: File.join(@dir, "blue_hydra.log")) if File.exist?(File.join(@dir, "blue_hydra.log"))
    FileUtils.rm_rf(@dir)
  end

  describe "that both work" do
    before(:all) do
      start_adapters(listener: { address: "02:00:00:00:0A:01" }, connector: { address: "02:00:00:00:0A:02" })
      start_blue_hydra(settings)
      @read = Vhci.wait_until(75) do
        found = rows.to_h { |r| [r["address"], r] }
        found.dig(Vhci.peer("le-gatt")["address"], "gatt_device_name") &&
          %w[classic-phone dual].all? { |role| found.dig(Vhci.peer(role)["address"], "lmp_version") }
      end
      @exit = stop_blue_hydra
      @rows = rows
      @listened, @connected = captures
    end

    after(:all) { tidy("both") }

    it "finds and reads the peers, each once" do
      expect(@read).to be_truthy, @rows.map { |r| r.values_at("address", "name", "lmp_version") }.inspect
      names = %w[bh-vhci-gatt bh-vhci-ext bh-vhci-phone bh-vhci-dual]
      expect(@rows.map { |r| r["name"] }.compact & names).to match_array(names)
      expect(@rows.map { |r| r["address"] }.tally.values.uniq).to eq([1])
      expect(@rows.map { |r| r["address"] }).not_to include(*@proxies.map(&:address))
    end

    it "discovers only on the listener and connects only from the connector" do
      discovery = /MGMT Command: Start Discovery/
      inquiry   = /< HCI Command: Inquiry \(/
      connect   = /< HCI Command: (?:LE (?:Extended )?Create Connection|Create Connection) \(/
      expect(@listened).to match(inquiry)
      expect(@listened).not_to match(connect)
      expect(@connected).to match(connect)
      expect(@connected).not_to match(inquiry)
      expect(@connected).not_to match(discovery)
    end

    it "keeps discovery on the whole time" do
      expect(@listened.scan(/< HCI Command: Reset \(/).size).to be <= 2
      expect(log).to include("hci#{@proxies[0].index} listens, hci#{@proxies[1].index} connects")
    end

    it "hears advertisements on both, and compares two of one model" do
      expect(@connected).to match(/Advertising Report \(0x/)
      expect(log).not_to include("DIFFERENT MODELS")
    end

    it "exits cleanly" do
      expect(@exit).to eq(0)
      expect(log.lines.grep(/ERROR|FATAL/)).to eq([])
    end
  end

  describe "of which one goes away" do
    before do
      start_adapters(listener: { address: "02:00:00:00:0A:01" }, connector: { address: "02:00:00:00:0A:02" })
      start_blue_hydra(settings)
      expect(Vhci.wait_until(40) { log.include?(" listens, ") && rows.any? }).to be_truthy, log
    end

    after { tidy("away") }

    it "goes on when either comes back, under another index too" do
      @proxies.each do |proxy|
        old = proxy.index
        new = proxy.reopen
        expect(new).not_to eq(old)
        expect(Vhci.wait_until(20) { log.include?("hci#{old} came back as hci#{new}, following it") }).to be_truthy, log
      end
      sleep 5
      expect(Process.wait2(@pid, Process::WNOHANG)).to be_nil
      expect(stop_blue_hydra).to eq(0)
      expect(log.lines.grep(/FATAL/)).to eq([])
    end

    2.times do |which|
      it "stops when the #{%w[listener connector][which]} does not come back, and names it" do
        gone = @proxies[which]
        name = "hci#{gone.index}"
        gone.stop
        expect(exit_status(90)).to eq(1)
        expect(log).to match(/FATAL.*#{name} has been absent for/)
      end
    end
  end

  describe "of which one is another model" do
    before do
      start_adapters(listener: { address: "02:00:00:00:0A:01" }, connector: { address: "02:00:00:00:0A:02", le_only: true })
      start_blue_hydra(settings)
    end

    after { tidy("models") }

    it "says so and uses both" do
      expect(Vhci.wait_until(40) { log.include?(" listens, ") }).to be_truthy, log
      expect(log).to match(/ADAPTERS ARE DIFFERENT MODELS: hci\d+ and hci\d+ differ in supported features/)
      expect(stop_blue_hydra).to eq(0)
    end
  end

  describe "that have no address" do
    before do
      start_adapters(listener: { le_only: true }, connector: { le_only: true })
      start_blue_hydra(settings)
    end

    after { tidy("static") }

    it "gives each its own" do
      found = Vhci.wait_until(40) { log.include?(" listens, ") && rows.any? { |r| r["name"] == "bh-vhci-gatt" && r["lmp_version"] } }
      expect(found).to be_truthy, log
      expect(stop_blue_hydra).to eq(0)
      static = captures.map { |text| text[/LE Set Random Address.*\n\s+Address: (\h\h(?::\h\h){5})/, 1] }
      expect(log).to match(/LE connects bind to hci#{@proxies[1].index}'s static random identity/)
      expect(static.compact.uniq.size).to eq(static.compact.size)
    end
  end

  describe "of which one is not there" do
    before do
      start_adapters(listener: { address: "02:00:00:00:0A:01" }, connector: { address: "02:00:00:00:0A:02" })
      start_blue_hydra("bt_device" => "hci77", "bt_connect_device" => "hci#{@proxies[1].index}")
    end

    after { tidy("one") }

    it "uses the other for everything" do
      expect(Vhci.wait_until(40) { rows.any? { |r| r["lmp_version"] } }).to be_truthy, log
      expect(log).to include("ONLY ONE ADAPTER IN USE: hci77 was not found at start, so hci#{@proxies[1].index} listens")
      expect(stop_blue_hydra).to eq(0)
    end
  end
end
