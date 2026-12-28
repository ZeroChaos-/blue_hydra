require 'spec_helper'
require 'blue_hydra/benchmark'
require 'open3'
require 'rbconfig'
require 'stringio'
require 'tempfile'
require 'tmpdir'

describe BlueHydra::Benchmark do
  let(:root) { File.expand_path("..", __dir__) }
  let(:out)  { StringIO.new }

  def run_result(seconds, chunks: 100, writes: 40, devices: 3, db_seconds: seconds / 2.0)
    { "seconds" => seconds, "chunks" => chunks, "writes" => writes, "devices" => devices, "db_seconds" => db_seconds }
  end

  def leftover_dirs
    Dir.glob(File.join(Dir.tmpdir, "blue_hydra-benchmark-*"))
  end

  describe ".largest_fixture" do
    it "takes the largest capture, compressed ones included, and no README or chunk log" do
      Dir.mktmpdir do |dir|
        { "small.log" => 10, "large.log.gz" => 30, "mid.stdout" => 20, "notes.README.md" => 90,
          "btmon_chunk.log" => 80 }.each { |name, size| File.write(File.join(dir, name), "x" * size) }
        expect(described_class.largest_fixture(dir)).to eq(File.join(dir, "large.log.gz"))
      end
    end

    it "says so when there is none" do
      Dir.mktmpdir do |dir|
        expect { described_class.largest_fixture(dir) }.to raise_error(described_class::Error, /no capture in/)
      end
    end
  end

  it "averages the runs left after dropping the fastest and the slowest" do
    runs = [9.0, 1.0, 4.0, 5.0, 6.0].map { |seconds| run_result(seconds) }
    expect(described_class.summarise(runs))
      .to eq(runs: 3, seconds: 5.0, db_seconds: 2.5, chunks_per_second: 20.0, writes_per_second: 16.0)
  end

  it "fails when the runs did different work" do
    benchmark = described_class.new(File.join(root, "spec/fixtures/btmon.stdout"), out: out)
    results = Array.new(4) { run_result(1.0) } << run_result(1.0, writes: 39)
    allow(benchmark).to receive(:run_in_child) { results.shift }
    expect { benchmark.run }.to raise_error(described_class::Error, /different work/)
  end

  it "reports a run that failed, and removes its directory" do
    before = leftover_dirs
    benchmark = described_class.new(File.join(root, "spec/fixtures/btmon.stdout"), out: out)
    allow(benchmark).to receive(:replay).and_raise(ArgumentError, "broken")
    expect { benchmark.run }.to raise_error(described_class::Error, "ArgumentError: broken")
    expect(leftover_dirs).to eq(before)
  end

  describe "bin/blue_hydra --benchmark" do
    def blue_hydra(*args)
      Open3.capture2e(RbConfig.ruby, File.join(root, "bin/blue_hydra"), *args)
    end

    it "times five replays and touches none of the usual files" do
      files  = %w[blue_hydra.yml blue_hydra.log blue_hydra_rssi.log blue_hydra_chunk.log blue_hydra.db]
      state  = -> { files.map { |name| File.stat(File.join(root, name)).then { |s| [s.mtime, s.size] } rescue nil } }
      before = state.call
      output, status = blue_hydra("--benchmark", File.join(root, "spec/fixtures/btmon.stdout"))

      expect(status.exitstatus).to eq(0), output
      yjit = defined?(RubyVM::YJIT) && RubyVM::YJIT.respond_to?(:enable) ? "on" : "off"
      expect(output.lines.first).to end_with("ruby #{RUBY_VERSION}, YJIT #{yjit}\n")
      expect(output.scan(/^run \d: +[\d.]+ s +[\d.]+ chunks\/s +database +[\d.]+ s, 27 writes$/).size).to eq(5), output
      expect(output).to match(/^Average of 3 runs, .*: [\d.]+ s total, [\d.]+ chunks\/s$/)
      expect(output).to include("\n40 chunks, 27 writes, 3 devices\nLoad average: ")
      expect(state.call).to eq(before)
    end

    it "with --benchmark-cui times the device table and its drawing as well" do
      output, status = blue_hydra("--benchmark-cui", File.join(root, "spec/fixtures/btmon.stdout"))

      expect(status.exitstatus).to eq(0), output
      expect(output.scan(/^run \d: +[\d.]+ s +table +\d+ us per chunk +[1-9]\d* redraws, [\d.]+ ms each$/).size).to eq(5), output
      expect(output).to match(/^Average of 3 runs, .*: \d+ us per chunk\n40 chunks, 27 writes, 3 devices$/)
      messages = output.scan(/^ +(\d+) +(\d+) us +[\d.]+ ms$/).to_h { |numbers| numbers.map(&:to_i) }
      expect(messages.keys).to eq([100, 1000, 5000])
      expect(messages[5000]).to be < 10 * [messages[100], 5].max # 50 times as many devices
    end

    it "exits 1 for a file that is missing, empty or not btmon output" do
      output, status = blue_hydra("--benchmark", "/nonexistent/capture.log")
      expect([output, status.exitstatus]).to eq(["Benchmark failed: cannot read /nonexistent/capture.log\n", 1])

      output, status = Tempfile.create("empty") { |file| blue_hydra("--benchmark", file.path) }
      expect(output).to match(/\ABenchmark failed: .* is empty\n\z/)
      expect(status.exitstatus).to eq(1)

      output, status = blue_hydra("--benchmark", File.join(root, "Gemfile"))
      expect(output).to include("Benchmark failed: blue_hydra logged an error, is this btmon output? ")
      expect(status.exitstatus).to eq(1)
    end
  end
end
