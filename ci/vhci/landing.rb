# An aircraft lands: 180 item finders and iBeacons and 180 pairs of headphones
# are on, then 180 phones and 180 laptops come on within a few seconds. Runs bin/blue_hydra in
# the middle of it and compares what it stored with what was on the air.
# With --walk the scanner passes the devices instead: each is in range for that
# many seconds, at a random time. With --complete the landing ends once every
# device was found, and read as far as it can be, or after --landed seconds.
# See ci/vhci/crowd.rb for the devices and the radio.
#
# Runs in the VM (ci/vhci/run-vm.sh), as root, with nothing else using btvirt:
#   ruby ci/vhci/landing.rb [--phones N] [--beacons N] [--laptops N] [--headphones N]
#                           [--le-headphones N] [--leave PERCENT] [--walk S] [--cruise S] [--landed S] [--seed N]
#                           [--complete] [--daemon] [--record] [--log-level LEVEL] [--profile DIRS] [--tree DIR]
#                           [--busy N] [--airtime S]
# --busy runs N programs that never sleep beside it, and --airtime shortens the
# advertisements, so that a larger crowd gets through instead of colliding.
# Results go to $BLUE_HYDRA_VHCI_OUT, or a temporary directory.
require "etc"
require "fileutils"
require "io/console"
require "json"
require "optparse"
require "pty"
require "sqlite3"
require "tmpdir"
require "yaml"
require_relative "crowd"
require_relative "peers"
load File.expand_path("../../tools/discovery-windows", __dir__) unless defined?(DiscoveryWindows)

class Landing
  ROOT    = File.expand_path("../..", __dir__)
  ADDRESS = "00:AA:01:0F:00:01"
  SPREAD  = 4 # seconds in which the passengers' devices come on
  BOOT    = 8 # seconds blue_hydra gets before the measured cruise

  DEFAULTS = { phones: 180, beacons: 180, laptops: 180, headphones: 144, le_headphones: 36, leave: 0, walk: 0, complete: false, cruise: 15, landed: 60, seed: 1, daemon: false, record: false,
               tree: ROOT, log_level: "info", profile: nil, busy: 0, airtime: Crowd::Radio::AIRTIME }.freeze

  attr_reader :result

  def initialize(out: nil, **options)
    @options = DEFAULTS.merge(options)
    @out     = out || Dir.mktmpdir("landing-")
    @bluez   = ENV.fetch("BLUEZ", "/opt/bluez")
  end

  def run
    crowd = Crowd.landing(**@options.slice(:seed, :phones, :beacons, :laptops, :headphones, :le_headphones))
    with_proxies do |proxies|
      proxy = proxies.first
      proxies.each { |p| p.add(crowd[:cruise], within: 2) } unless @options[:walk].positive?
      with_blue_hydra(proxy.index, proxies[1]&.index) do |pid|
        sleep BOOT
        started = cpu_ticks
        busy    = Array.new(@options[:busy]) { spawn(RbConfig.ruby, "--disable-gems", "-e", "loop {}") }
        @cruise_at = Time.now.to_f
        sleep @options[:cruise]
        @landed_at = Time.now.to_f
        Process.kill("USR2", pid) if @options[:profile]
        if @options[:walk].positive?
          proxies.each { |p| p.add(crowd.values.flatten, within: @options[:landed], stay: @options[:walk]) }
        else
          proxies.each { |p| p.add(crowd[:landed], within: SPREAD) }
        end
        if @options[:complete]
          wait_until_complete(crowd.values.flatten)
        else
          sleep @options[:landed] / 2.0
          leaving(crowd.values.flatten).tap { |gone| proxies.each { |p| p.leave(gone) } }
          sleep @options[:landed] / 2.0
        end
        @stopped_at = Time.now.to_f
        *times, stolen = ticks = cpu_ticks.zip(started).map { |now, before| now - before }
        @vm = { busy: 100 * (times.sum - times[3] - times[4]) / ticks.sum, steal: (100.0 * stolen / ticks.sum).round(1) }
      ensure
        busy&.each { |program| Process.kill("KILL", program) && Process.wait(program) }
      end
      @result = measure(crowd.values.flatten, proxies.last)
    end
    File.write(File.join(@out, "landing.json"), JSON.pretty_generate(@result))
    @result
  end

  # Of the whole VM: user nice system idle iowait irq softirq steal
  def cpu_ticks
    File.foreach("/proc/stat").first.split[1, 8].map(&:to_i)
  end

  # Milliseconds from btmon's timestamp on a message to our reading it.
  def lag
    counts = Hash.new(0)
    Dir["#{@probe}.lag.*[0-9]"].each { |file| JSON.parse(File.read(file)).each { |ms, n| counts[ms.to_f] += n } }
    return if counts.empty?
    { median: 0.5, p95: 0.95, max: 1.0 }.transform_values do |share|
      seen = 0
      counts.sort.find { |_, n| (seen += n) >= share * counts.values.sum }.first
    end
  end

  # --leave PERCENT of the devices, the same ones for the same seed.
  def leaving(devices)
    devices.sample((devices.size * @options[:leave] / 100.0).round, random: Random.new(@options[:seed]))
  end

  # The addresses each milestone can be reached for: a version by those that
  # accept connections, a GATT walk by the LE ones among them.
  def goals(devices)
    { found: devices, version: devices.select { |d| d.connectable || !d.interval }, walk: devices.select(&:connectable) }
      .transform_values { |group| group.map(&:address) }
  end

  # { found: { address => seconds after the landing }, ... }
  def milestones(devices)
    path    = "#{@probe}.milestones"
    reached = File.exist?(path) ? File.readlines(path).filter_map { |line| JSON.parse(line) rescue nil } : []
    reached = reached.group_by(&:first).transform_values { |all| all.to_h { |_, address, at| [address, [at - @landed_at, 0].max.round(1)] } }
    goals(devices).to_h { |name, addresses| [name, reached.fetch(name.to_s, {}).slice(*addresses)] }
  end

  def wait_until_complete(devices)
    wanted = goals(devices).transform_values(&:size)
    until Time.now.to_f - @landed_at >= @options[:landed]
      return if milestones(devices).transform_values(&:size) == wanted
      sleep 1
    end
  end

  # Seconds until each share of the devices got there, nil if it never did.
  def completion(devices)
    reached = milestones(devices)
    goals(devices).to_h do |name, addresses|
      times = reached[name].values.sort
      [name, { of: addresses.size, reached: times.size, times: times, missing: (addresses - reached[name].keys),
               shares: [50, 90, 95, 99, 100].to_h { |share| [share, times[(addresses.size * share / 100.0).ceil - 1]] } }]
    end
  end

  def log_errors
    path = File.join(@out, "blue_hydra.log")
    return [] unless File.exist?(path)
    File.foreach(path).grep(/^[EF], /).map { |line| line.scrub[/ -- : (.*)/, 1].to_s[0, 160] }.uniq
  end

  def report
    r = @result
    lines = ["Landing: #{r[:devices]} devices, #{r[:heard]} heard, #{r[:stored]} of those stored, exit #{r[:exit]}"]
    %i[cruise landed].each do |phase|
      p = r[phase]
      lines << format("  %-7s scanning %.0f%%, %.0f reports/s (peak %d), parsed %.0f chunks/s, blue_hydra CPU %.0f%% of a core (peak %.0f%%), its main process %.0f%%",
                      phase, p[:scanning], p[:reports], p[:peak_reports], p[:chunks], p[:cpu], p[:peak_cpu], p[:main_cpu])
      lines << "          threads: " + p[:threads].map { |name, share| format("%s %.1f%%", name, share) }.join(", ")
      lines << "          discovery thread: " + p[:phases].map { |name, share| "#{name} #{share}%" }.join(", ")
      lines << "          deepest queues: " + p[:queues].map { |name, depth| "#{name} #{depth}" }.join(", ")
    end
    lines << "  logged #{r[:errors].size} different errors, first: #{r[:errors].first}" unless r[:errors].empty?
    lines << format("  results shed: %d, memory %d MB", r[:shed], r[:memory_mb])
    lines << "  VM: #{r[:cores]} CPUs, #{r[:vm][:busy]}% busy, #{r[:vm][:steal]}% taken by the host; emulator at most #{r[:lateness]} ms late"
    lines << "  milliseconds from btmon to blue_hydra: " + r[:lag].map { |name, ms| "#{name} #{ms}" }.join(", ") if r[:lag]
    lines << "  messages dropped: " + r[:dropped].map { |name, n| "#{name} #{n || 'unknown'}" }.join(", ") if r[:dropped]
    { delay: "first heard", found: "coming on" }.each do |key, from|
      lines << "  seconds from #{from} to stored: " + r[key].map { |name, s| "#{name} #{s}" }.join(", ")
    end
    lines << "  connectable devices with a version read: #{r[:versions]} of #{r[:connectable]}, with a GATT walk: #{r[:walked]}"
    lines << "  versions read: " + r[:kinds].map { |kind, k| "#{kind} #{k[:versions]} of #{k[:connectable]}" }.join(", ")
    lines << "  LE connects: #{r[:connects]} started, #{r[:links]} came up; inquiries: #{r[:inquiries]}, #{r[:inquiries_finished]} finished"
    lines << "  discoverable classic: #{r[:classic_stored]} of #{r[:classic]} stored, info read from #{r[:classic_info]} with #{r[:pages]} pages"
    lines << "  given up: " + r[:given_up].map { |request, n| "#{request} #{n}" }.join(", ") if r[:given_up]
    lines << "  tries after a device left: #{r[:late_tries]} for #{r[:left]} devices, #{r[:late_pages]} of them pages" if r[:left].positive?
    r[:completion].each do |name, c|
      lines << "  #{name}: #{c[:reached]} of #{c[:of]}, " + c[:shares].map { |share, s| "#{share}% #{s ? "after #{s.round} s" : 'not reached'}" }.join(", ")
    end
    lines << "  requests: " + r[:requests].map { |request, n| "#{request} " + n.map { |k, v| "#{k} #{v}" }.join(" ") }.join(", ") if r[:requests]
    lines << "  discovery off: longest #{r[:gaps][:longest]} s, typical #{r[:gaps][:median]} s, #{r[:gaps][:count]} times" if r[:gaps]
    lines << "  " + r[:counters].map { |name, n| "#{name} #{n}" }.join(", ") if r[:counters]
    lines.join("\n")
  end

  private

  def with_proxies
    count = @options[:two] ? 2 : 1
    btmgmt = File.join(@bluez, "tools/btmgmt")
    before = VhciPeers.emulated(btmgmt).map { |c| c[:index] }
    btvirt = spawn(File.join(@bluez, "emulator/btvirt"), "-l#{count}", out: File::NULL, err: File::NULL, pgroup: true)
    backends = []
    50.times do
      break if (backends = VhciPeers.emulated(btmgmt).map { |c| c[:index] } - before).size >= count
      sleep 0.2
    end
    raise "btvirt brought up no controller" if backends.size < count
    proxies = backends.first(count).each_with_index.map do |backend, n|
      Crowd::CrowdProxy.new(backend, hears: n == count - 1, address: n.zero? ? ADDRESS : ADDRESS.sub(/..\z/, "7F"),
                            seed: @options[:seed] + 1000 * n, airtime: @options[:airtime]).start
    end
    yield proxies
  ensure
    proxies&.each(&:stop)
    if btvirt
      Process.kill("TERM", -btvirt)
      Process.wait(btvirt)
    end
  end

  def with_blue_hydra(index, listener = nil)
    @dir = Dir.mktmpdir("landing-run-")
    %w[bin lib].each { |d| FileUtils.cp_r(File.join(@options[:tree], d), @dir) }
    File.write(File.join(@dir, "blue_hydra.yml"),
               { "bt_device" => "hci#{listener || index}", "log_level" => @options[:log_level], "btmon_rawlog" => @options[:record],
                 "info_scan_rate" => @options[:info_scan_rate], "bt_connect_device" => (listener && "hci#{index}") }.compact.to_yaml)
    @probe = File.join(@out, "probe.jsonl")
    File.write(@probe, "")
    env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => File.join(ROOT, "Gemfile"), "LANDING_PROBE" => @probe,
            "LANDING_STACKPROF" => @options[:profile], "LANDING_PROFILE" => File.join(@out, "landing.stackprof") }
    command = ["bundle", "exec", "ruby", "-r", File.join(__dir__, "landing_probe.rb"), "bin/blue_hydra"]
    command << "--daemonize" if @options[:daemon]
    # The CUI needs a controlling terminal, which PTY.spawn makes of the new one.
    output, input, pid = PTY.spawn(env, *command, chdir: @dir)
    output.winsize = [60, 200]
    drain = spawn("cat", in: output, out: File.join(@out, "cui.raw"), err: File::NULL)
    sleep 3
    input.write("\n")
    yield pid
    @exit = stop(pid)
  ensure
    Process.kill("TERM", drain) if drain
    Process.wait(drain) if drain
    [output, input].each { |io| io&.close }
    if @dir
      %w[blue_hydra.log blue_hydra.db].each { |f| FileUtils.cp(File.join(@dir, f), @out) if File.exist?(File.join(@dir, f)) }
      Dir[File.join(@dir, "btmon_raw_*.log.gz")].each { |f| FileUtils.cp(f, File.join(@out, "landing_btmon.log.gz")) }
    end
  end

  def stop(pid)
    Process.kill("INT", pid)
    120.times do
      _, status = Process.wait2(pid, Process::WNOHANG)
      return status.exitstatus || "signal #{status.termsig}" if status
      sleep 0.5
    end
    Process.kill("KILL", pid)
    Process.wait(pid)
    "killed, still running 60 s after SIGINT"
  rescue Errno::ESRCH, Errno::ECHILD
    "gone before it was stopped"
  end

  def measure(devices, proxy)
    reports = proxy.reports
    samples = File.readlines(@probe).filter_map { |line| JSON.parse(line, symbolize_names: true) rescue nil }
    rows    = read_devices
    by_address  = rows.to_h { |row| [row["address"], row] }
    heard       = devices.select(&:first_heard)
    stored      = heard.select { |device| by_address.key?(device.address) }
    connectable = heard.select(&:connectable)
    created     = ->(device) { Time.new("#{by_address[device.address]['created_at']}Z").to_f }
    delays      = stored.map { |device| created.(device) - device.first_heard }
    found       = stored.map { |device| created.(device) - device.on_at }
    classic     = devices.filter_map { |device| device.classic && device.classic[:address] }
    spread      = lambda do |times|
      { median: 0.5, p95: 0.95, max: 1.0 }.transform_values { |share| times.sort[((times.size - 1) * share).round]&.round(2) }
    end
    { options: @options, exit: @exit, cores: Etc.nprocessors, vm: @vm, lateness: (1000 * proxy.lateness).round, lag: lag, devices: devices.size, heard: heard.size, stored: stored.size, rows: rows.size,
      cruise: phase(samples, reports, @cruise_at, @landed_at), landed: phase(samples, reports, @landed_at, @stopped_at),
      errors: log_errors, completion: completion(devices),
      shed: samples.map { |s| s[:shed] }.max.to_i, memory_mb: samples.map { |s| s[:memory_kb] }.max.to_i / 1024,
      dropped: samples.last&.fetch(:dropped, nil), delay: spread.(delays), found: spread.(found), counters: samples.last&.fetch(:counters), inquiries: proxy.inquiries,
      inquiries_finished: proxy.inquiries_finished, given_up: samples.last&.dig(:given_up)&.transform_values(&:size),
      given_up_addresses: samples.last&.fetch(:given_up, nil), requests: samples.last&.fetch(:requests, nil), gaps: gaps,
      kinds: kinds(devices, by_address), left: devices.count(&:left_at), late_tries: devices.sum(&:late_tries),
      late_pages: devices.sum(&:late_pages),
      connectable: connectable.size, versions: connectable.count { |d| by_address.dig(d.address, "lmp_version") },
      walked: connectable.count { |d| by_address.dig(d.address, "gatt_device_name") },
      connects: devices.sum(&:connects), links: devices.sum(&:links),
      classic: classic.size, classic_stored: classic.count { |address| by_address.key?(address) },
      classic_info: classic.count { |address| by_address.dig(address, "lmp_version") }, pages: devices.sum(&:pages),
      missed: (heard - stored).map(&:to_h) }
  end

  # Per kind: how many, how many blue_hydra stored, and what it read from those
  # it could connect to.
  def kinds(devices, by_address)
    devices.group_by(&:kind).transform_values do |group|
      able = group.select { |device| device.connectable || !device.interval }
      { devices: group.size, stored: group.count { |d| by_address.key?(d.address) }, connectable: able.size,
        versions: able.count { |d| by_address.dig(d.address, "lmp_version") },
        walked: able.count { |d| by_address.dig(d.address, "gatt_device_name") } }
    end
  end

  # How long the kernel had discovery off, from a recorded capture.
  def gaps
    capture = File.join(@out, "landing_btmon.log.gz")
    return unless @options[:record] && File.exist?(capture)
    windows = DiscoveryWindows.new(capture).windows.sort
    { longest: windows.last.to_f.round(2), median: windows[windows.size / 2].to_f.round(2), count: windows.size }
  end

  def phase(samples, reports, from, to)
    inside = samples.select { |s| s[:at].between?(from, to) }
    return { phases: {}, scanning: 0, reports: 0, peak_reports: 0, chunks: 0, cpu: 0, peak_cpu: 0, main_cpu: 0, threads: {}, queues: {} } if inside.size < 2
    first, last = inside.first, inside.last
    span    = last[:at] - first[:at]
    scanned = [first, last].map { |s| s[:scanned] }
    seconds = (from.ceil...to.floor).map { |second| reports.fetch(second, 0) }
    threads = last[:threads].to_h { |name, cpu| [name, (100 * (cpu - first[:threads].fetch(name, 0)) / span).round(1)] }
    phases = inside.map { |s| s[:phase] }.tally.sort_by { |_, n| -n }.to_h { |name, n| [name, 100 * n / inside.size] }
    { phases: phases, scanning: scanned.all? ? 100 * (scanned[1] - scanned[0]) / span : 0,
      reports: seconds.sum / seconds.size.to_f, peak_reports: seconds.max,
      chunks: (last[:chunks] - first[:chunks]) / span, cpu: 100 * (last[:cpu] - first[:cpu]) / span,
      main_cpu: 100 * (last[:main_cpu] - first[:main_cpu]) / span,
      peak_cpu: inside.each_cons(4).map { |s| 100 * (s.last[:cpu] - s.first[:cpu]) / (s.last[:at] - s.first[:at]) }.max.to_f,
      threads: threads.reject { |_, share| share.zero? }.sort_by { |_, share| -share }.to_h,
      queues: first[:queues].keys.to_h { |q| [q, inside.map { |s| s[:queues][q] }.max] } }
  end

  def read_devices
    db = SQLite3::Database.new(File.join(@dir, "blue_hydra.db"), readonly: true, results_as_hash: true)
    db.execute("SELECT * FROM blue_hydra_devices")
  ensure
    db&.close
  end
end

if $PROGRAM_NAME == __FILE__
  options = {}
  OptionParser.new do |opts|
    %i[phones beacons laptops headphones le_headphones leave walk cruise landed seed busy].each do |name|
      opts.on("--#{name.to_s.tr('_', '-')} N", Integer) { |n| options[name] = n }
    end
    opts.on("--airtime S", Float) { |seconds| options[:airtime] = seconds }
    opts.on("--info-scan-rate S", Integer, "seconds until a device is read again") { |n| options[:info_scan_rate] = n }
    opts.on("--two", "a second adapter, which listens while the first connects") { options[:two] = true }
    opts.on("--complete", "end once every device was found and read") { options[:complete] = true }
    opts.on("--daemon", "run blue_hydra without its CUI") { options[:daemon] = true }
    opts.on("--record", "keep btmon's output as landing_btmon.log.gz") { options[:record] = true }
    opts.on("--profile DIRS", "load path of stackprof, joined with :") { |dirs| options[:profile] = dirs }
    opts.on("--log-level LEVEL") { |level| options[:log_level] = level }
    opts.on("--tree DIR", "run the blue_hydra in DIR") { |dir| options[:tree] = File.expand_path(dir) }
  end.parse!
  landing = Landing.new(out: ENV["BLUE_HYDRA_VHCI_OUT"], **options)
  landing.run
  puts landing.report
  exit(landing.result[:exit] == 0 ? 0 : 1)
end
