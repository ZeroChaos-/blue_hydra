require 'spec_helper'
require 'pty'
require 'timeout'
require_relative '../tools/vt_screen'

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

  describe "with the real screen" do
    let(:frame) { ["\e[34;1mBlue Hydra\e[0m : test", "device 1"] }
    let(:shown) { +"" }

    before do
      stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 0.2)
      allow(Process).to receive(:kill).with("INT", Process.pid)
      @stdout, $stdout = $stdout, @tty.dup
      @tty.winsize = [24, 80]
      allow(cui).to receive(:render_cui) do |height, width|
        cui.instance_variable_get(:@screen).draw(frame, height, width)
        renders << true
        [:_seen]
      end
    end

    after do
      @loop&.kill
      @loop&.join(2)
      $stdout = @stdout
    end

    def terminal
      shown << @master.read_nonblock(65_536) while @master.wait_readable(0.2)
      VtScreen.new(24, 80).feed(shown.dup.force_encoding("UTF-8"))
    end

    def press(key)
      @master.write(key)
      sleep 0.3
    end

    it "shows that it is paused on the bottom row until it goes on" do
      stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 30)
      start
      press(" ")
      expect(terminal.text).to match(/\ABlue Hydra : test\ndevice 1\n+\*\*\* paused \*\*\*\z/)
      press(" ")
      expect(terminal.text).to eq("Blue Hydra : test\ndevice 1")
    end

    it "repairs the screen on a key press" do
      stub_const("BlueHydra::CliUserInterface::REDRAW_INTERVAL", 30)
      start
      @tty.write("\e[1;1Hstray output\nmore")
      expect(terminal.text).to include("stray")
      press("r")
      expect(terminal.text).to eq("Blue Hydra : test\ndevice 1")
    end

    it "hides the cursor, and on q keeps the table and shows the cursor below it" do
      start
      expect(terminal.cursor_visible).to be(false)
      press("q")
      expect(terminal.text).to end_with("Exiting.......")
      @loop.kill
      @loop.join(2)
      @tty.write("next")
      expect(terminal.text).to eq("Blue Hydra : test\ndevice 1\nnext")
      expect(terminal.cursor_visible).to be(true)
    end

    it "shows the cursor again when the loop fails" do
      allow(cui).to receive(:next_key).and_raise("broken")
      expect { cui.cui_loop(@tty) }.to raise_error("broken")
      expect(terminal.cursor_visible).to be(true)
    end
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
