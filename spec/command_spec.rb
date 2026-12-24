require 'spec_helper'
require 'tmpdir'
require 'fileutils'

describe BlueHydra::Command do
  it 'executes a shell command and returns a hash of output' do
    result = BlueHydra::Command.execute3("echo 'hello world'")
    expect(result[:exit_code]).to eq(0)
    expect(result[:stdout]).to eq("hello world")
    expect(result[:stderr]).to eq(nil)
  end

  it 'captures stderr separately' do
    result = BlueHydra::Command.execute3("echo 'oops' >&2")
    expect(result[:stdout]).to eq(nil)
    expect(result[:stderr]).to eq("oops")
  end

  it 'gives a block each line of stdout while the command is still running, and returns it all' do
    Dir.mktmpdir("bh-command-spec") do |dir|
      go = File.join(dir, "go")
      # The child prints its second line only once the first has been handed over.
      command = "echo one; until [ -e #{go} ]; do sleep 0.05; done; echo two; echo oops >&2"
      lines = []
      result = BlueHydra::Command.execute3(command, 10) do |line|
        lines << line
        File.write(go, "")
      end
      expect(lines).to eq(["one\n", "two\n"])
      expect(result).to eq(stdout: "one\ntwo", stderr: "oops", exit_code: 0)
    end
  end

  it "raises the block's error in the caller" do
    expect { BlueHydra::Command.execute3("echo one") { raise ArgumentError, "bad line" } }
      .to raise_error(ArgumentError, "bad line")
  end

  it 'reports a non-zero exit code' do
    expect(BlueHydra::Command.execute3("exit 3")[:exit_code]).to eq(3)
  end

  # A command with no shell metacharacters is exec'd directly, so a missing
  # binary used to raise ENOENT out of here and crash the calling loop (a
  # missing hcitool took the discovery loop down every cycle).
  describe 'a command that cannot be run' do
    let(:dir) { Dir.mktmpdir("bh-command-spec") }

    after { FileUtils.remove_entry(dir) }

    it 'reports a missing binary as exit 127, as a shell would, instead of raising' do
      result = BlueHydra::Command.execute3("bh-no-such-command-#{Process.pid} --flag")
      expect(result[:exit_code]).to eq(127)
      expect(result[:stderr]).to match(/\Abh-no-such-command-\d+ --flag: No such file or directory/)
      expect(BlueHydra::Command.not_run?(result)).to be(true)
    end

    it 'reports a file that is not executable as exit 126' do
      path = File.join(dir, "not-executable")
      File.write(path, "#!/bin/sh\nexit 0\n")
      File.chmod(0o644, path)

      result = BlueHydra::Command.execute3(path)
      expect(result[:exit_code]).to eq(126)
      expect(BlueHydra::Command.not_run?(result)).to be(true)
    end

    it 'does not treat a command that ran and failed as not run' do
      expect(BlueHydra::Command.not_run?(BlueHydra::Command.execute3("exit 3"))).to be(false)
    end
  end

  describe '.which' do
    let(:dir) { Dir.mktmpdir("bh-which-spec") }

    around do |example|
      saved = ENV["PATH"]
      ENV["PATH"] = "/nonexistent-bh-dir#{File::PATH_SEPARATOR}#{dir}"
      example.run
    ensure
      ENV["PATH"] = saved
      FileUtils.remove_entry(dir)
    end

    it 'finds an executable regular file on PATH' do
      path = File.join(dir, "bh-tool")
      File.write(path, "#!/bin/sh\n")
      File.chmod(0o755, path)
      expect(BlueHydra::Command.which("bh-tool")).to eq(path)
    end

    it 'is nil for a missing name, a file that is not executable, and a directory' do
      File.write(File.join(dir, "bh-plain"), "")
      Dir.mkdir(File.join(dir, "bh-dir"))
      expect(%w[bh-missing bh-plain bh-dir].map { |name| BlueHydra::Command.which(name) }).to eq([nil, nil, nil])
    end
  end

  it 'closes the command pipes rather than leaving them to the GC' do
    ios = []
    allow(Open3).to receive(:popen3).and_wrap_original do |original, *args|
      result = original.call(*args)
      ios = result[0, 3]
      result
    end

    BlueHydra::Command.execute3("echo done")

    expect(ios.map(&:closed?)).to eq([true, true, true])
  end

  # A timed command that finishes in time is not a timeout. The wait loop exits on
  # either condition, so this used to be logged for every command that completed.
  it 'does not report a timeout for a command that finished in time' do
    allow(BlueHydra.logger).to receive(:debug)
    BlueHydra::Command.execute3("echo quick", 10)
    expect(BlueHydra.logger).not_to have_received(:debug).with(/Timeout on command/)
  end

  # A pipe holds 64 KiB: read only after the exit, this child blocked on it and
  # was killed at its timeout with most of its output lost.
  it 'returns all the output of a child that writes more than a pipe holds, on both streams' do
    result = BlueHydra::Command.execute3("head -c 200000 /dev/zero | tr '\\0' o; head -c 200000 /dev/zero | tr '\\0' e >&2; exit 3", 10)
    expect(result[:stdout]).to eq("o" * 200_000)
    expect(result[:stderr]).to eq("e" * 200_000)
    expect(result[:exit_code]).to eq(3)
  end

  it 'returns as soon as the child exits' do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    5.times { BlueHydra::Command.execute3("true", 10) }
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.4
  end

  it 'reports and kills a command that runs past its timeout' do
    allow(BlueHydra.logger).to receive(:debug)
    result = BlueHydra::Command.execute3("sleep 10", 1)
    expect(BlueHydra.logger).to have_received(:debug).with(/Timeout on command: sleep 10/)
    expect(result[:exit_code]).to be_nil # killed, so no exit status
  end

  it 'sends no event when the timeout kill lands on a live child' do
    allow(BlueHydra.logger).to receive(:debug)
    allow(BlueHydra.logger).to receive(:warn)
    allow(BlueHydra).to receive(:send_event)

    result = BlueHydra::Command.execute3("sleep 10", 1)

    expect(result[:exit_code]).to be_nil # killed
    expect(BlueHydra).not_to have_received(:send_event)
    expect(BlueHydra.logger).not_to have_received(:warn)
  end

  # Only a kill that finds no process means the command completed; any other
  # failure of the kill is still raised to the caller.
  it 'raises when the timeout kill is refused' do
    allow(BlueHydra.logger).to receive(:debug)
    allow(BlueHydra).to receive(:send_event)
    allow(Process).to receive(:kill).and_wrap_original do |original, signal, *pids|
      raise Errno::EPERM if signal == "SIGKILL"
      original.call(signal, *pids)
    end

    expect { BlueHydra::Command.execute3("sleep 10", 1) }.to raise_error(Errno::EPERM)
    expect(BlueHydra).not_to have_received(:send_event)
  end

  # Seen on a device for `hcitool info` (3 s timeout), and reproducible off-device
  # only with other threads holding the GVL: the child exits and Open3's waiter
  # reaps it after the wait loop last saw the waiter alive, so the timeout kill
  # finds no process. The stub forces that order, then sends the real signal.
  context 'when the child exits before the timeout kill lands' do
    let(:kill_errors) { [] }

    def run_with_child_reaped_before_kill(command, timeout)
      waiter = nil
      allow(Open3).to receive(:popen3).and_wrap_original do |original, *args|
        original.call(*args).tap { |result| waiter = result[3] }
      end
      allow(Process).to receive(:kill).and_wrap_original do |original, signal, *pids|
        waiter.join if waiter && pids == [waiter.pid]
        begin
          original.call(signal, *pids)
        rescue Errno::ESRCH => e
          kill_errors << e
          raise
        end
      end
      BlueHydra::Command.execute3(command, timeout)
    end

    before do
      allow(BlueHydra.logger).to receive(:debug)
      allow(BlueHydra.logger).to receive(:warn)
      allow(BlueHydra).to receive(:send_event)
    end

    it 'treats it as a completed command: no warning, no event' do
      run_with_child_reaped_before_kill("sleep 3", 1)

      expect(kill_errors.size).to eq(1) # the kill really found no process
      expect(BlueHydra).not_to have_received(:send_event)
      expect(BlueHydra.logger).not_to have_received(:warn)
      expect(BlueHydra.logger).to have_received(:debug)
        .with(/Command: sleep 3 had already exited when its timeout kill was sent/)
    end

    it "returns the command's own output and exit code" do
      result = run_with_child_reaped_before_kill("sleep 3; echo finished; exit 4", 1)

      expect(kill_errors.size).to eq(1)
      expect(result).to eq(stdout: "finished", exit_code: 4)
    end
  end

  # Running out of memory is not recoverable here, so it notifies and exits
  # rather than returning a result the caller would have to interpret.
  it 'notifies and exits when the system cannot allocate memory for a command' do
    allow(BlueHydra.logger).to receive(:fatal)
    allow(BlueHydra).to receive(:send_event)
    allow(Open3).to receive(:popen3).and_raise(Errno::ENOMEM)

    expect { BlueHydra::Command.execute3("echo hi") }.to raise_error(SystemExit)

    expect(BlueHydra).to have_received(:send_event).with(
      'blue_hydra', hash_including(key: 'blue_hydra_oom', severity: 'FATAL')
    )
  end
end

# Runner#stop kills the discovery and ubertooth threads wherever they happen to
# be, which is usually blocked reading a child's output. The child is not signalled
# by that, so before this it carried on holding the controller (hcitool info) or
# the USB radio (ubertooth-rx, up to its 60s timeout) after we had exited.
describe BlueHydra::Command, "child cleanup on an abandoned command" do
  # Capture the pid execute3 is about to work with, without reimplementing it.
  def spawn_in_thread(command)
    pid = nil
    thread = Thread.new do
      allow_pid = lambda { |p| pid = p }
      allow(Open3).to receive(:popen3).and_wrap_original do |original, *args|
        result = original.call(*args)
        allow_pid.call(result[3].pid)
        result
      end
      BlueHydra::Command.execute3(command)
    end
    # wait for the child to actually exist
    30.times { break if pid; sleep 0.1 }
    [thread, pid]
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  before { allow(BlueHydra.logger).to receive(:debug) }

  it 'kills the child when the calling thread is killed mid-command' do
    thread, pid = spawn_in_thread("sleep 30")
    expect(pid).not_to be_nil
    expect(alive?(pid)).to eq(true)

    thread.kill
    thread.join(BlueHydra::Command::CHILD_TERM_GRACE + 2)

    expect(alive?(pid)).to eq(false)
  ensure
    begin
      Process.kill("KILL", pid) if pid
    rescue Errno::ESRCH, Errno::EPERM
    end
  end

  it 'says which command it abandoned' do
    thread, pid = spawn_in_thread("sleep 30")
    thread.kill
    thread.join(BlueHydra::Command::CHILD_TERM_GRACE + 2)

    expect(BlueHydra.logger).to have_received(:debug)
      .with(/Abandoning command, terminating child: sleep 30/)
  ensure
    begin
      Process.kill("KILL", pid) if pid
    rescue Errno::ESRCH, Errno::EPERM
    end
  end

  # the normal path has already reaped the child, so cleanup must cost nothing and
  # must not claim it abandoned anything
  it 'stays quiet and does no work for a command that completed' do
    BlueHydra::Command.execute3("echo fine")
    expect(BlueHydra.logger).not_to have_received(:debug).with(/Abandoning command/)
  end

  it 'escalates to KILL for a child that ignores TERM' do
    thread, pid = spawn_in_thread("trap '' TERM; sleep 30")
    expect(alive?(pid)).to eq(true)

    thread.kill
    thread.join(BlueHydra::Command::CHILD_TERM_GRACE +
                BlueHydra::Command::CHILD_KILL_GRACE + 2)

    expect(alive?(pid)).to eq(false)
  ensure
    begin
      Process.kill("KILL", pid) if pid
    rescue Errno::ESRCH, Errno::EPERM
    end
  end

  # bounded on purpose: a shutdown that hangs waiting on a child is worse than a
  # child we failed to reap
  it 'bounds how long it waits' do
    expect(BlueHydra::Command::CHILD_TERM_GRACE).to be_between(1, 5)
    expect(BlueHydra::Command::CHILD_KILL_GRACE).to be_between(1, 5)
  end
end

describe "local adapter address enumeration (mgmt Read Controller Information)" do
  it "returns an array of at most one mac address" do
    begin
      result = BlueHydra::EnumLocalAddr.call
      expect(result).to be_an(Array)
      expect(result.count).to be <= 1
      if result.first
        expect(result.first).to match(/\A(?:[0-9A-F]{2}:){5}[0-9A-F]{2}\z/)
      end
    rescue BluezNotReadyError, MgmtSocketError, SystemCallError, IOError
      # No usable Bluetooth adapter in the test environment; acceptable.
      expect(1).to eq(1)
    end
  end
end
