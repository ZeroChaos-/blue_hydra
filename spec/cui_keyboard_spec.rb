require 'spec_helper'
require 'pty'
require 'timeout'

# The CUI loop on a real terminal (a PTY): it waits for a key, a resize or the
# next redraw, and runs no external command.
describe "BlueHydra::CliUserInterface keyboard loop" do
  let(:cui)     { BlueHydra::CliUserInterface.new(double("runner")) }
  let(:renders) { Queue.new }

  before do
    @master, @tty = PTY.open
    @previous = trap("SIGWINCH", "DEFAULT")
    allow(cui).to receive(:puts)
    allow(cui).to receive(:terminal_size) { [@height || 24, 80] }
    allow(cui).to receive(:render_cui) do |height, _width, sort, order, _keys, filter|
      renders << { height: height, sort: sort, order: order, filter: filter, at: now }
      [:_seen, :vers, :address, :rssi]
    end
    expect(cui).not_to receive(:system)
  end

  after do
    @loop&.kill
    @loop&.join(2)
    trap("SIGWINCH", @previous || "DEFAULT")
    [@master, @tty].each { |io| io.close unless io.closed? }
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def start
    @loop = Thread.new { cui.cui_loop(@tty) }
    renders.pop(timeout: 2)
  end

  it "redraws at once for a key, with its effect" do
    stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 30)
    start
    pressed = now
    @master.write("r")
    render = renders.pop(timeout: 2)
    expect(render[:order]).to eq("descending")
    expect(render[:at] - pressed).to be < 0.5
  end

  it "redraws with no key after REDRAW_INTERVAL, and no more often" do
    start
    sleep 1.5
    expect(renders.size).to be_between(1, 2)
  end

  it "takes the new height on a resize and keeps the sort order" do
    stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 30)
    start
    @master.write("r")
    renders.pop(timeout: 2)
    @height = 50
    Process.kill("WINCH", Process.pid)
    expect(renders.pop(timeout: 2)).to include(height: 50, order: "descending")
  end

  it "asks the main thread to stop on q" do
    expect(Process).to receive(:kill).with("INT", Process.pid)
    start
    @master.write("q")
    renders.pop(timeout: 2)
  end

  it "turns echo off, keeps Ctrl-C and newline output, and puts the terminal back" do
    before = `stty -a < #{@tty.path}`
    start
    during = `stty -a < #{@tty.path}`
    expect(during).to match(/-echo\b/).and match(/-icanon\b/)
    expect(during).to match(/(?<!-)\bisig\b/).and match(/(?<!-)\bopost\b/)
    @loop.kill
    @loop.join(2)
    expect(`stty -a < #{@tty.path}`).to eq(before)
  end

  it "goes on redrawing, without spinning, once the keyboard is gone" do
    stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 0.3)
    reader, writer = IO.pipe
    writer.close
    @loop = Thread.new { cui.cui_loop(reader) }
    sleep 1
    expect(renders.size).to be_between(2, 6)
  end
end
