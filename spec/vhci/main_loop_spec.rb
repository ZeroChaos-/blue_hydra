require "spec_helper"
require "support/vhci"
require "tmpdir"

# bin/blue_hydra's main loop: it waits on signals and on its worker threads
# ending, with no timer.
describe "bin/blue_hydra's main loop", :vhci do
  root = File.expand_path("../..", __dir__)

  before do
    @dir = Dir.mktmpdir("bh-main")
    %w[bin lib].each { |d| FileUtils.cp_r(File.join(root, d), @dir) }
    File.write(File.join(@dir, "blue_hydra.yml"),
               { "bt_device" => Vhci.scanner_device, "log_level" => "debug" }.to_yaml)
    env = { "BLUE_HYDRA" => nil, "BUNDLE_GEMFILE" => File.join(root, "Gemfile") }
    @pid = spawn(env, "bundle", "exec", "ruby", "bin/blue_hydra", "-d", chdir: @dir,
                 out: File.join(@dir, "stdout.txt"), err: [:child, :out], pgroup: true)
    expect(Vhci.wait_until(30) { log.include?("Result thread starting") && btmon }).to be_truthy
    sleep 2
  end

  after do
    unless @status
      Process.kill("KILL", @pid) rescue nil
      Process.wait(@pid) rescue nil
    end
    FileUtils.rm_rf(@dir)
  end

  def log
    File.read(File.join(@dir, "blue_hydra.log"))
  rescue Errno::ENOENT
    ""
  end

  # pid => [comm, parent pid] of every process.
  def processes
    Dir["/proc/[0-9]*/stat"].each_with_object({}) do |path, found|
      stat = File.read(path).match(/\A(\d+) \((.*)\) \S (\d+)/m)
      found[stat[1].to_i] = [stat[2], stat[3].to_i] if stat
    rescue Errno::ENOENT, Errno::ESRCH
      next
    end
  end

  # The processes this blue_hydra started, at any depth below it: pid => comm.
  def family
    all = processes
    all.each_key.with_object({}) do |pid, found|
      up = all[pid][1]
      up = all[up][1] while up != @pid && all.key?(up)
      found[pid] = all[pid][0] if up == @pid
    end
  end

  def btmon
    family.key("btmon")
  end

  def open_files(pid)
    Dir["/proc/#{pid}/fd/*"].filter_map { |fd| File.readlink(fd) rescue nil }
  end

  def exit_status(timeout)
    _, @status = Vhci.wait_until(timeout) { Process.wait2(@pid, Process::WNOHANG) }
    @status&.exitstatus
  end

  it "stops with exit status 1 when btmon dies" do
    Process.kill("KILL", btmon)
    expect(Vhci.wait_until(2) { log.include?("Thread failure: btmon_thread") }).to be_truthy
    expect(exit_status(30)).to eq(1)
    expect(log).to include("GOODBYE")
  end

  it "reopens its log on SIGHUP and goes on, then stops with 0 on SIGTERM" do
    File.rename(File.join(@dir, "blue_hydra.log"), File.join(@dir, "blue_hydra.log.1"))
    Process.kill("HUP", @pid)
    expect(Vhci.wait_until(5) { File.exist?(File.join(@dir, "blue_hydra.log")) }).to be_truthy
    expect(Process.wait2(@pid, Process::WNOHANG)).to be_nil
    Process.kill("TERM", @pid)
    expect(exit_status(30)).to eq(0)
    expect(log).to include("GOODBYE")
  end

  it "leaves the database to its own process, and nothing running after Ctrl-C reaches every process" do
    titles = family.keys.to_h { |pid| [File.read("/proc/#{pid}/cmdline").delete("\0").strip, pid] }
    expect(titles).to include("BlueHydra btmon", "BlueHydra database")
    with_database = [@pid, *family.keys].select { |pid| open_files(pid).any? { |name| name.end_with?("blue_hydra.db") } }
    expect(with_database).to eq([titles["BlueHydra database"]])

    running = family.keys
    Process.kill("INT", -@pid)
    expect(exit_status(30)).to eq(0)
    expect(log).to include("GOODBYE")
    expect(log).not_to match(/ended unexpectedly|did not exit|nobody reads/)
    expect(Vhci.wait_until(2) { (running & processes.keys).empty? }).to be(true), "still there: #{processes.slice(*running)}"
  end
end
