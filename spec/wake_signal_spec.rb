require 'spec_helper'

describe BlueHydra::WakeSignal do
  let(:signal) { described_class.new }

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  it "ends a wait when rung" do
    seen   = signal.count
    waiter = Thread.new { signal.wait(seen, 10) }
    sleep 0.01 until waiter.stop?
    signal.ring
    expect(waiter.join(2)&.value).to be(true)
  end

  it "does not lose a ring that came before the wait" do
    seen = signal.count
    signal.ring
    expect(elapsed { expect(signal.wait(seen, 10)).to be(true) }).to be < 1
  end

  it "gives up after the timeout, and at once when it is not positive" do
    expect(elapsed { expect(signal.wait(signal.count, 0.1)).to be(false) }).to be_between(0.1, 1)
    expect(signal.wait(signal.count, -1)).to be(false)
  end
end
