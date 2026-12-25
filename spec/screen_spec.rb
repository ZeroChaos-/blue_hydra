require 'spec_helper'
require 'stringio'
require 'rantly'
require 'rantly/rspec_extensions'
require_relative '../tools/vt_screen'

describe BlueHydra::Screen do
  let(:screen) { described_class.new }

  def sent
    stdout, $stdout = $stdout, StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = stdout
  end

  def draw(lines, height = 24, width = 80)
    sent { screen.draw(lines, height, width) }
  end

  def repainted(lines, height, width)
    VtScreen.new(height, width).feed(sent { described_class.new.draw(lines, height, width) })
  end

  it "sends nothing for an unchanged frame" do
    draw(%w[one two])
    expect(draw(%w[one two])).to eq("")
  end

  it "sends only the characters that changed" do
    draw(["\e[0;32m  +9s | device\e[0m"])
    update = draw(["\e[0;32m +10s | device\e[0m"])
    expect(update).to include("\e[1;2H\e[0;32m+10\e[0m")
    expect(update).not_to include("device")
  end

  it "sends under 1 kB when only the ages of 40 rows change" do
    rows = ->(age) { (1..40).map { |n| "\e[0m#{format('%08x', n)} | +#{100 + n + age}s | #{'x' * 120}\e[0m" } }
    expect(draw(rows.(0), 50, 172).bytesize).to be > 5000
    expect(draw(rows.(1), 50, 172).bytesize).to be < 1000
  end

  it "clears only for the first frame and a new size" do
    expect(draw(["a"])).to include("\e[2J")
    200.times { |n| expect(draw(["a#{n}"])).not_to include("\e[2J") }
    expect(draw(["a"], 25)).to include("\e[2J")
  end

  it "sends every line again after REPAINT_EVERY draws" do
    draw(["one"])
    quiet = (1...described_class::REPAINT_EVERY).map { draw(["one"]) }
    expect(quiet).to all(eq(""))
    expect(draw(["one"])).to include("one")
  end

  it "never scrolls, however many lines it is given" do
    terminal = VtScreen.new(5, 20).feed(draw((1..9).map(&:to_s), 5, 20))
    expect(terminal.text).to eq("1\n2\n3\n4")
  end

  it "takes a combining accent off with the character it is replaced by" do
    terminal = VtScreen.new(24, 80).feed(draw(["cafe\u0301"])).feed(draw(["cafes"]))
    expect(terminal.text).to eq("cafes")
  end

  # Wide, combining and plain characters in every order, on a line that fits
  # and on one cut off at the edge.
  [8, 3].each do |width|
    it "updates every short line to every other of its length as a full paint would, #{width} columns wide" do
      painted = Hash.new { |all, line| all[line] = repainted([line], 3, width).cells }
      wrong = (1..3).flat_map do |length|
        lines = ["a", "b", "\u6f22", "\u0301", "\u00e9"].repeated_permutation(length).map(&:join)
        lines.product(lines).reject do |old, new|
          screen = described_class.new
          terminal = VtScreen.new(3, width)
          [old, new].each { |line| terminal.feed(sent { screen.draw([line], 3, width) }) }
          terminal.cells == painted[new]
        end
      end
      expect(wrong).to eq([])
    end
  end

  # Property 1: after any sequence of frames and sizes, the terminal shows what
  # it would had the last frame been painted on a clear screen, colours included.
  it "Property 1: a series of updates ends with the same screen as a full paint" do
    property_of {
      line = lambda do
        text = array(range(0, 24)) { freq([12, [:choose, *"ab |+0".chars]], [1, [:choose, "漢", "é", "e\u0301", "☢", "\u{1F600}", "\u0301"]]) }.join
        color = choose("", "\e[0m", "\e[0;32m", "\e[7;33m")
        choose(true, true, true, false) ? "#{color}#{text}\e[0m" : "\e[34;1mBlue\e[0m #{text}"
      end
      frame = array(range(0, 7)) { line.call }
      size = [6, 20]
      array(range(2, 12)) do
        frame = case range(0, 5)
                when 0 then frame.reverse
                when 1 then frame.drop(1)
                when 2 then frame + [line.call]
                when 3 then frame.map { |l| l.sub(/[a+]/, "0") }
                when 4 then frame.map { |l| l.sub(/[ b0|](?=[^m]*\z)/, "漢") }
                else frame.map { |l| choose(true, false) ? l : line.call }
                end
        size = [range(2, 9), range(8, 30)] if range(0, 5).zero?
        [frame, size]
      end
    }.check(400) do |frames|
      screen = described_class.new
      terminal = nil
      previous = nil
      frames.each_with_index do |(lines, size), step|
        terminal = VtScreen.new(*size) if size != previous
        previous = size
        terminal.feed(sent { screen.draw(lines, *size) })
        expect(terminal.cells).to eq(repainted(lines, *size).cells), "step #{step} of #{frames.inspect}"
      end
    end
  end
end
