require 'spec_helper'

describe BlueHydra::WakePipe do
  let(:pipe) { described_class.new }

  def readable?
    !IO.select([pipe.io], nil, nil, 0).nil?
  end

  it "is readable from a ring until it is cleared" do
    expect(readable?).to be(false)
    3.times { pipe.ring }
    expect(readable?).to be(true)
    pipe.clear
    expect(readable?).to be(false)
    pipe.clear
  end

  it "never blocks the ringer, however often it rings" do
    100_000.times { pipe.ring }
    pipe.clear
    expect(readable?).to be(false)
  end

  it "can be rung from a signal handler" do
    rung = pipe
    previous = trap("USR2") { rung.ring }
    Process.kill("USR2", Process.pid)
    expect(IO.select([rung.io], nil, nil, 2)).not_to be_nil
  ensure
    trap("USR2", previous || "DEFAULT")
  end
end
