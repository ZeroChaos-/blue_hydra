# Helpers for the hardware tests in tools/hw/, run inside the container
# tools/hw-docker starts. Everything a test writes goes to its output
# directory (ARGV[0], /out in the container); summary.txt has the addresses
# replaced, the captures and logs do not and stay local (hw-out/ is ignored).
require "pty"
require "io/console"
require "fileutils"
require "tmpdir"
require "json"
require "yaml"
require "socket"
require "open3"
require "zlib"
require "time"

module Hw
  BLUEZ = ENV.fetch("BLUEZ", "/opt/bluez")
  SRC = ENV.fetch("BH_HW_SRC", "/src")
  ANSI_RE = /\e\[[0-9;?]*[A-Za-z]/
  ADDR_RE = /\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b/
  NO_ADDRESS = "00:00:00:00:00:00".freeze
  AF_BLUETOOTH = 31
  BTPROTO_L2CAP = 0
  BDADDR_LE_PUBLIC = 1
  BDADDR_LE_RANDOM = 2
  PATH = "#{BLUEZ}/monitor:#{BLUEZ}/tools:#{ENV.fetch('PATH')}".freeze

  class << self
    attr_reader :out

    # +tag+ names this step's whole-run capture, btmon_<tag>.snoop.gz, when a
    # test runs in more than one container.
    def setup(out, tag: "all")
      @out = out
      @snoop = File.join(out, "btmon_#{tag}.snoop")
      FileUtils.mkdir_p(out)
      %w[INT TERM].each { |sig| trap(sig) { raise Interrupt } }
      @btmon = spawn({ "PATH" => PATH }, "btmon", "-w", @snoop, out: File::NULL, err: File::NULL)
      sleep 1
    end

    def finish
      if @btmon
        Process.kill("INT", @btmon) rescue nil
        Process.wait(@btmon) rescue nil
        snoop = @snoop
        if File.exist?(snoop)
          Zlib::GzipWriter.open("#{snoop}.gz") { |gz| gz.write(File.binread(snoop)) }
          File.delete(snoop)
        end
      end
      uid = ENV["HOST_UID"]
      FileUtils.chown_R(Integer(uid), Integer(ENV.fetch("HOST_GID", uid)), out) if uid
    end

    def hci
      @hci ||= ENV.fetch("BH_HW_HCI", "hci0")
    end

    # Switch the controller under test, e.g. to run blue_hydra on another one.
    def use(name)
      @hci = name
      @adapter_address = @adapter_path = @by_path = nil
      adapter_address
      adapter_path
    end

    # The adapter is followed by its public address: a MediaTek power-on whose
    # firmware setup times out makes btmtk reset the USB device, and it comes
    # back under a new index while the old one is still referenced. An
    # all-zero or shared address names no one controller, so it is followed
    # by its USB port instead.
    def adapter_address
      @adapter_address ||= public_address
    end

    def adapter_path
      @adapter_path ||= device_path(hci)
    end

    def device_path(name)
      File.realpath(File.join("/sys/class/bluetooth", name, "device"))
    rescue SystemCallError
      nil
    end

    def usb_port(name)
      device_path(name)&.then { |p| File.basename(File.dirname(p)) }
    end

    def mgmt_info
      text, = Open3.capture2e(File.join(BLUEZ, "tools/btmgmt"), "info")
      text.split(/^(?=hci\d+:\s)/).select { |block| block.match?(/\Ahci\d+:\s+Primary controller/) }
    end

    # Indexes that have finished setup (mgmt lists no others).
    def mgmt_indexes
      mgmt_info.map { |block| block[/\Ahci(\d+):/, 1] }
    end

    def indexes_with(address)
      mgmt_info.filter_map { |block| block[/\Ahci(\d+):/, 1] if block.include?("addr #{address} ") }
    end

    def indexes_at(path)
      mgmt_indexes.select { |i| device_path("hci#{i}") == path }
    end

    def by_path?
      return @by_path unless @by_path.nil?
      @by_path = !adapter_path.nil? &&
                 (adapter_address == NO_ADDRESS || indexes_with(adapter_address).size > 1)
    end

    # After anything that can re-register the controller: wait for it under
    # its address (or port) and switch to its index if that moved.
    def follow_adapter(timeout = 30)
      by_path?
      found = wait_until(timeout, step: 0.5) do
        (by_path? ? indexes_at(adapter_path) : indexes_with(adapter_address)).first
      end
      raise "adapter #{by_path? ? usb_port(hci) || adapter_path : adapter_address} is gone" unless found
      return if "hci#{found}" == hci
      log("adapter moved from #{hci} to hci#{found}")
      @hci = "hci#{found}"
    end

    def index
      Integer(hci.delete_prefix("hci"))
    end

    def redact(text)
      text.gsub(ADDR_RE, "<addr>")
    end

    def log(msg)
      line = "#{Time.now.strftime('%H:%M:%S')} #{redact(msg.to_s)}"
      puts line
      $stdout.flush
      File.open(File.join(out, "summary.txt"), "a") { |f| f.puts(line) }
    end

    def btmgmt(*args, on: hci)
      text, = Open3.capture2e(File.join(BLUEZ, "tools/btmgmt"), "--index", on.delete_prefix("hci"), *args)
      text
    end

    def info(on: hci)
      btmgmt("info", on: on)
    end

    def settings(on: hci)
      info(on: on)[/current settings: (.*)/, 1].to_s.split
    end

    # Power a controller on or off; a dual-mode one comes up with LE disabled
    # when bluetoothd, stopped for these tests, is not there to enable it.
    def power(on_off, on: hci)
      btmgmt("power", on_off ? "on" : "off", on: on)
      btmgmt("le", "on", on: on) if on_off
      wait_until(15) { settings(on: on).include?("powered") == on_off } or
        log("#{on}: power #{on_off ? 'on' : 'off'} did not take")
    end

    def random_static_address
      format("%02X:%02X:%02X:%02X:%02X:%02X", 0xC0 | rand(0x40), *Array.new(5) { rand(256) })
    end

    # tools/controller-drop on +name+'s USB device (the container must have
    # it mounted read-write).
    def controller_drop(seconds, mode = "reenumerate", on: hci)
      log("dropping #{on} (#{mode}) for #{seconds}s")
      text, status = Open3.capture2e(File.join(SRC, "tools/controller-drop"), "-d", seconds.to_s, on, mode)
      log("controller-drop: exit #{status.exitstatus}: #{text.strip.tr("\n", ' ')}")
      status.success?
    end

    # LE Create Connection, Extended and Extended v2 commands per controller
    # index in a whole-run capture (btmon -w), from btmon's [hciN] header
    # field. Matched by opcode: with an index in the header btmon shortens
    # long command names ("LE Create Conn..").
    def creates_by_index(snoop)
      text, = Open3.capture2e({ "PATH" => PATH }, "btmon", "-r", snoop)
      text.gsub(ANSI_RE, "").lines
          .select { |l| l.match?(/^< HCI Command: .*\(0x08\|0x(?:000d|0043|0085)\)/) }
          .map { |l| l[/\[hci(\d+)\]/, 1] || "?" }.tally
    end

    def snoop
      @snoop
    end

    def public_address
      info[/addr (#{ADDR_RE})/o, 1]
    end

    def debugfs(name)
      File.join("/sys/kernel/debug/bluetooth", hci, name)
    end

    # debugfs hciN/identity: "<addr> (type <n>) <irk> <rpa>"; type 0 is
    # public, 1 random (static).
    def identity
      text = File.read(debugfs("identity"))
      { address: text[ADDR_RE], type: Integer(text[/\(type (\d+)\)/, 1]) }
    end

    # A vhci controller holds the lowest free index for as long as the file is
    # open. Nothing answers its HCI commands, so it never finishes setup and mgmt
    # answers INVALID_INDEX for it. The old index is freed only when the last
    # reference to the removed controller drops, some time after Index Removed,
    # so this retries until the dummy gets +wanted+ or +seconds+ run out.
    def occupy_index_with_vhci(wanted, seconds)
      deadline = mono + seconds
      loop do
        vhci = File.open("/dev/vhci", File::RDWR)
        vhci.syswrite([0xff, 0x00].pack("CC"))
        _pkt, _opcode, index = vhci.sysread(4).unpack("CCv")
        if index == wanted || mono > deadline
          log("dummy vhci controller registered as hci#{index}")
          return vhci
        end
        vhci.close
        sleep 0.2
      end
    end

    # Seconds between Mgmt following a moved controller and the Runner
    # following it (bt_device and btmon), from blue_hydra.log's timestamps.
    def follow_gap(lines)
      stamp = ->(line) { line && line[/\[(\d{4}-\d\d-\d\dT[\d:.]+)/, 1]&.then { |t| Time.strptime(t, "%Y-%m-%dT%H:%M:%S.%N") } }
      mgmt_moved = stamp.(lines.grep(/mgmt: hci\d+ came back as/).first)
      runner_moved = stamp.(lines.grep(/following it/).first)
      runner_moved - mgmt_moved if mgmt_moved && runner_moved
    end

    def mono
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def wait_until(timeout, step: 0.2)
      deadline = mono + timeout
      until (result = yield)
        return result if mono > deadline
        sleep step
      end
      result
    end

    def sockaddr_l2(address, type)
      packed = address.split(":").reverse.map { |b| Integer(b, 16) }.pack("C6")
      [AF_BLUETOOTH, 0, packed, 0, type].pack("S!S!a6S!C")
    end

    # One non-blocking LE connect, as LeConnect makes it, to an address
    # nobody has. EINPROGRESS means hci_get_route found a controller and the
    # kernel started a create-connection (closing the socket cancels it);
    # EHOSTUNREACH at once means no controller matched the bind.
    def connect_probe(target, bind: nil)
      sock = Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_L2CAP)
      sock.bind(sockaddr_l2(*bind)) if bind
      sock.connect_nonblock(sockaddr_l2(target, BDADDR_LE_RANDOM))
      "connected"
    rescue IO::WaitWritable
      "EINPROGRESS (routed)"
    rescue SystemCallError => e
      e.class.name.split("::").last
    ensure
      sock&.close
      sleep 0.5
    end
  end

  # blue_hydra's mgmt traffic from a live text btmon: btmon on a PTY so its
  # output is line buffered.
  class MgmtWatch
    Entry = Struct.new(:at, :kind)

    def initialize
      @entries = []
      @lock = Mutex.new
      @r, @w, @pid = PTY.spawn({ "PATH" => Hw::PATH }, "btmon")
      @r.winsize = [50, 300]
      @thread = Thread.new { read_loop }
    end

    def read_loop
      pending_discovering = false
      @r.each_line do |raw|
        line = raw.gsub(Hw::ANSI_RE, "")
        kind = if line.include?("ruby[") && line.include?("@ MGMT Command: Start Discovery") then :start
               elsif line.include?("ruby[") && line.include?("@ MGMT Command: Stop Discovery") then :stop
               elsif line.include?("ruby[") && line.include?("@ MGMT Command: Add Device") then :add
               elsif line.include?("@ MGMT Event: Index Removed") then :index_removed
               elsif line.include?("@ MGMT Event: Index Added") then :index_added
               elsif line.include?("@ MGMT Event: Discovering")
                 pending_discovering = true
                 nil
               elsif pending_discovering && line.include?("Discovery: ")
                 pending_discovering = false
                 line.include?("Enabled") ? :discovering_on : :discovering_off
               end
        @lock.synchronize { @entries << Entry.new(Hw.mono, kind) } if kind
      end
    rescue Errno::EIO, IOError
      nil
    end

    def since(time, kind = nil)
      @lock.synchronize { @entries.select { |e| e.at >= time && (kind.nil? || e.kind == kind) } }
    end

    def last(kind)
      @lock.synchronize { @entries.reverse.find { |e| e.kind == kind } }
    end

    def stop
      Process.kill("INT", @pid) rescue nil
      Process.wait(@pid) rescue nil
      @thread.join(2)
    end
  end

  # bin/blue_hydra on a PTY with log_level debug, as spec/vhci/e2e_spec.rb
  # runs it, from a copy of /src's bin and lib and the image's bundle.
  class BlueHydraRun
    attr_reader :name, :dir, :status, :counters, :frame

    def initialize(name, config = {}, args: [])
      @name = name
      @args = args
      @dir = Dir.mktmpdir("bh-#{name}")
      %w[bin lib].each { |d| FileUtils.cp_r(File.join(SRC, d), @dir) }
      File.write(File.join(@dir, "blue_hydra.yml"), {
        "bt_device" => Hw.hci, "log_level" => "debug", "btmon_rawlog" => true
      }.merge(config).to_yaml)
      @output = +""
    end

    def start
      env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => "/app/Gemfile", "PATH" => PATH }
      @r, @w, @pid = PTY.spawn(env, "bundle", "exec", "ruby", "bin/blue_hydra", *@args, chdir: @dir)
      @r.winsize = [200, 400]
      @reader = Thread.new do
        loop { @output << @r.readpartial(65_536) }
      rescue EOFError, Errno::EIO
        nil
      end
      @started = Hw.mono
      sleep 5
      @w.write("\n") rescue nil
      Hw.log("#{name}: blue_hydra started")
      self
    end

    def elapsed
      Hw.mono - @started
    end

    def log_text
      File.read(File.join(@dir, "blue_hydra.log"))
    rescue Errno::ENOENT
      ""
    end

    def log_count(regex)
      log_text.lines.count { |l| l.match?(regex) }
    end

    def exited?
      return true if @status
      _, @status = Process.wait2(@pid, Process::WNOHANG)
      !@status.nil?
    end

    def stop
      unless exited?
        Process.kill("INT", @pid) rescue nil
        Hw.wait_until(60, step: 0.5) { exited? }
        unless exited?
          Process.kill("KILL", @pid) rescue nil
          _, @status = Process.wait2(@pid)
        end
      end
      @reader.join(5)
      @w.close rescue nil
      collect
    end

    def collect
      @output = @output.dup.force_encoding(Encoding::UTF_8).scrub
      frames = @output.split("\e[H\e[2J").map { |f| f.gsub(ANSI_RE, "") }
      @frame = frames.reverse.find { |f| f.include?("Direct LE:") } || ""
      @counters = @frame.lines.each_with_object({}) do |line, acc|
        section, rest = line.split(": ", 2)
        next unless rest&.include?(": ")
        acc[section.strip] = rest.scan(/([a-z-]+): (-?[\d.]+)/).to_h { |k, v| [k, v.to_f.to_i] }
      end
      prefix = File.join(Hw.out, name)
      FileUtils.cp(File.join(@dir, "blue_hydra.log"), "#{prefix}_blue_hydra.log") rescue nil
      File.write("#{prefix}_cui_frame.txt", @frame)
      File.write("#{prefix}_pty.txt", @output)
      raw = Dir[File.join(@dir, "btmon_raw_*.log.gz")].first
      FileUtils.cp(raw, "#{prefix}_btmon_raw.log.gz") if raw
      FileUtils.cp(File.join(@dir, "blue_hydra.db"), "#{prefix}.db") rescue nil
      self
    end

    def counter_line(section)
      c = counters[section] or return "#{section}: (no line in the CUI frame)"
      "#{section}: " + c.map { |k, v| "#{k}: #{v}" }.join(", ")
    end

    def btmon_text
      raw = Dir[File.join(@dir, "btmon_raw_*.log.gz")].first
      raw ? Zlib::GzipReader.open(raw, &:read) : ""
    rescue Zlib::Error
      ""
    end

    def devices
      require "data_objects"
      require "do_sqlite3"
      conn = DataObjects::Connection.new("sqlite3:#{File.join(@dir, 'blue_hydra.db')}")
      reader = conn.create_command("SELECT * FROM blue_hydra_devices").execute_reader
      fields = reader.fields
      rows = []
      rows << fields.zip(reader.values).to_h while reader.next!
      rows
    rescue StandardError => e
      Hw.log("#{name}: could not read the database: #{e.message}")
      []
    ensure
      reader&.close
      conn&.close
    end

    def cleanup
      FileUtils.rm_rf(@dir)
    end
  end
end
