require 'spec_helper'
require 'stringio'

# The frame has to fit the terminal: a row wider than it wraps, and one long
# value pads every row to its width.
describe "BlueHydra::CliUserInterface#render_cui in a narrow terminal" do
  let(:runner) { BlueHydra::Runner.new }
  let(:keys)   { [:_seen, :vers, :address, :rssi, :name, :manuf, :type, :range] }
  let(:now)    { Time.now.to_i }

  around do |example|
    level = BlueHydra.config["log_level"]
    example.run
  ensure
    BlueHydra.config["log_level"] = level
  end

  before do
    %i[result_queue info_scan_queue l2ping_queue].each { |queue| runner.send("#{queue}=", Queue.new) }
    runner.scanner_status   = {}
    runner.query_history    = {}
    runner.processing_speed = 0
    runner.stunned          = false
    runner.cui_status       = (1..60).to_h { |n| [n.to_s, row(n)] }
  end

  def row(number, **values)
    { created: now - 60, last_seen: now - number, vers: "LE5.0", address: format("02:00:00:00:00:%02X", number),
      rssi: "-70", name: "device #{number}", manuf: "Some Air-Conditioning Equipment Co., Ltd." }.merge(values)
  end

  def render(height, width, keys = self.keys, sort: :_seen)
    errors = []
    allow(BlueHydra.logger).to receive(:error) { |message| errors << message }
    stdout, $stdout = $stdout, StringIO.new
    BlueHydra::CliUserInterface.new(runner).render_cui(height, width, sort, "ascending", keys, :disabled)
    frame = $stdout.string
    expect(errors).to eq([])
    frame
  ensure
    $stdout = stdout
  end

  def plain(frame)
    frame.gsub(/\e\[[0-9;?]*[A-Za-z]/, "").split("\n")
  end

  def table(frame)
    plain(frame).drop_while { |line| !line.include?("| ADDRESS") }
  end

  # Lines on screen, the one the cursor ends on included.
  def screen_lines(frame, width)
    frame.count("\n") + plain(frame).sum { |line| [(line.length - 1) / width, 0].max } + 1
  end

  it "keeps every row on one line when a device, on screen or not, has a long type" do
    runner.cui_status["60"] = row(60, type: "Video Display and Loudspeaker", range: "6.31m")
    lines = table(render(40, 110))
    expect(lines.map(&:length).max).to be <= 110
    expect(lines.first).to include("| NAME", "| MANUF", "| TYPE", "| RANGE")
    expect(lines[1]).to include("02:00:00:00:00:01", "Some Air-Conditioning")
  end

  it "narrows nothing when the table fits" do
    expect(table(render(40, 200))[1]).to include("Some Air-Conditioning Equipment Co., Ltd.")
  end

  # The three sets of columns the c key steps through.
  let(:column_sets) do
    [keys, keys + [:le_proximity_uuid, :le_major_num, :le_minor_num], keys + [:company, :le_company_data]]
  end

  let(:wide_row) do
    row(3, uuid: "0a1b2c3d", name: "n" * 60, type: "Video Display and Loudspeaker", range: "6.31m",
           le_proximity_uuid: "00000000-0000-0000-0000-000000000000", le_major_num: "65535", le_minor_num: "65535",
           company: "Some Company With A Long Name (65535)", le_company_data: "ab" * 40)
  end

  it "Property 1: whatever the terminal's width, the columns shown and the sort, each row takes one line and " \
     "the frame fits, debug lines included" do
    BlueHydra.config["log_level"] = "debug"
    runner.cui_status["3"] = wide_row
    column_sets.each do |set|
      (40..400).step(7).each do |width|
        [:_seen, set.last].each do |sort|
          frame = render(50, width, [:uuid] + set, sort: sort)
          input = "width #{width}, sort #{sort}, columns #{set.inspect}"
          expect(table(frame).size).to be > 1, input
          expect(table(frame).map(&:length).max).to be <= width, input
          expect(screen_lines(frame, width)).to be <= 50, input
        end
      end
    end
  end

  it "still shows the whole proximity UUID, major and minor at 130 columns" do
    runner.cui_status["3"] = wide_row
    lines = table(render(40, 130, column_sets[1]))
    expect(lines.first).to end_with("| MAJOR | MINOR")
    expect(lines[3]).to end_with("| 00000000-0000-0000-0000-000000000000 | 65535 | 65535")
  end

  it "shows control characters in a device name as dots" do
    runner.cui_status = { "1" => row(1, name: "a\nb\e[2Jc") }
    frame = render(40, 200)
    expect(table(frame).size).to eq(2)
    expect(table(frame)[1]).to include("a.b.[2Jc")
  end

  it "breaks the status lines itself, so that each takes one row" do
    BlueHydra.config["log_level"] = "debug"
    lines = plain(render(40, 60))
    expect(lines.map(&:length).max).to be <= 60
    tracker = BlueHydra::CliUserInterfaceTracker
    expect(lines.join).to include("handle-mapped: #{tracker.handle_mapped_count}",
                                  "handle-unmapped: #{tracker.handle_unmapped_count}",
                                  "name-unknown: #{BlueHydra::UuidNames.name_unknown_count}")
  end
end
