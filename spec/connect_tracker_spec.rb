require 'spec_helper'

describe BlueHydra::ConnectTracker do
  let(:now)   { [1000.0] }
  let(:rate)  { 600 }
  let(:other) { "7A:BB:CC:DD:EE:01" }

  around do |example|
    saved = BlueHydra.config["info_scan_rate"]
    BlueHydra.config["info_scan_rate"] = rate
    example.run
  ensure
    BlueHydra.config["info_scan_rate"] = saved
  end

  def fail_version(times)
    times.times do
      described_class.ask_le(mac)
      described_class.failed(mac)
      now[0] += described_class::FAILED_RETRY_INTERVAL
    end
  end

  before do
    described_class.reset!
    described_class.clock = -> { now[0] }
    BlueHydra.config["connect_to_nonconnectable"] = false
    allow(BlueHydra.logger).to receive(:debug)
  end

  after { described_class.reset! }

  let(:mac) { "7A:BB:CC:DD:EE:FF" }

  describe "connectability" do
    it "knows nothing about an address it has never seen" do
      expect(described_class.connectable(mac)).to be_nil
      expect(described_class.unconnectable?(mac)).to eq(false)
    end

    it "records a non-connectable advertisement" do
      described_class.record_connectable(mac, false)
      expect(described_class.connectable(mac)).to eq(false)
      expect(described_class.unconnectable?(mac)).to eq(true)
    end

    it "records a connectable advertisement" do
      described_class.record_connectable(mac, true)
      expect(described_class.connectable(mac)).to eq(true)
      expect(described_class.unconnectable?(mac)).to eq(false)
    end

    # A device advertising both ways is genuinely connectable; suppressing it
    # would lose real data. If it never actually connects the strike rule gets it.
    it "treats a device that advertises both ways as connectable" do
      described_class.record_connectable(mac, false)
      described_class.record_connectable(mac, true)
      expect(described_class.unconnectable?(mac)).to eq(false)

      described_class.reset!
      described_class.record_connectable(mac, true)   # other order, same answer
      described_class.record_connectable(mac, false)
      expect(described_class.unconnectable?(mac)).to eq(false)
    end

    # nil is "this advertisement had no opinion" (a scan response, a version
    # read), which must not be mistaken for "not connectable"
    it "ignores a nil observation rather than recording not-connectable" do
      described_class.record_connectable(mac, nil)
      expect(described_class.connectable(mac)).to be_nil
      expect(described_class.tracked_count).to eq(0)
    end
  end

  describe "asking an LE device" do
    it "asks for the version first, and only once while it waits" do
      expect(described_class.ask_le(mac, gatt: true)).to eq(:version)
      expect(described_class.waiting?(mac)).to be(true)
      expect(described_class.ask_le(mac, gatt: true)).to be_nil
    end

    it "starts the info_scan_rate wait with a success and with nothing else" do
      described_class.ask_le(mac)
      now[0] += 90
      described_class.succeeded(mac, :version)
      described_class.link_ended(mac)
      now[0] += rate - 1
      expect(described_class.ask_le(mac)).to be_nil
      now[0] += 1
      expect(described_class.ask_le(mac)).to eq(:version)
    end

    it "waits FAILED_RETRY_INTERVAL from the end of a failed attempt" do
      described_class.ask_le(mac)
      now[0] += 60
      expect(described_class.failed(mac)).to eq(1)
      now[0] += described_class::FAILED_RETRY_INTERVAL - 0.1
      expect(described_class.ask_le(mac)).to be_nil
      now[0] += 0.1
      expect(described_class.ask_le(mac)).to eq(:version)
    end

    it "takes a link that came up without a version for a failure" do
      described_class::STRIKE_LIMIT.times do
        expect(described_class.ask_le(mac)).to eq(:version)
        described_class.link_ended(mac)
        expect(described_class.ask_le(mac)).to be_nil
        now[0] += described_class::FAILED_RETRY_INTERVAL
      end
      expect(described_class.given_up?(mac)).to be(true)
    end

    it "waits as long after our side refused, without a strike" do
      described_class.ask_le(mac)
      described_class.refused(mac)
      expect(described_class.ask_le(mac)).to be_nil
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac)).to eq(:version)
      expect(described_class.strikes(mac)).to eq(0)
    end

    it "does not wait after a missed turn or when dropped untried" do
      described_class.ask_le(mac)
      described_class.missed_turn(mac)
      expect(described_class.ask_le(mac)).to eq(:version)
      described_class.dropped(mac)
      expect(described_class.ask_le(mac)).to eq(:version)
      expect(described_class.strikes(mac)).to eq(0)
    end

    it "gives up after STRIKE_LIMIT failures in a row, for GIVEN_UP_RETRY from each failure on" do
      fail_version(2)
      2.times do
        expect(described_class.ask_le(mac)).to eq(:version)
        described_class.failed(mac)
        expect(described_class.given_up).to eq(version: [mac], gatt: [], info: [])
        now[0] += described_class::GIVEN_UP_RETRY - 0.1
        expect(described_class.ask_le(mac)).to be_nil
        now[0] += 0.1
      end
      expect(described_class.ask_le(mac)).to eq(:version)
      described_class.succeeded(mac, :version)
      expect(described_class.strikes(mac)).to eq(0)
    end

    # When three missed turns were a strike, 103 of the 111 devices without a
    # version after 45 minutes among 720 emulated ones had been given up.
    it "never gives up on a device for missed turns, not even one in its retry" do
      30.times do
        expect(described_class.ask_le(other)).to eq(:version)
        described_class.missed_turn(other)
      end
      expect(described_class.strikes(other)).to eq(0)

      fail_version(3)
      now[0] += described_class::GIVEN_UP_RETRY
      3.times do
        expect(described_class.ask_le(mac)).to eq(:version)
        described_class.missed_turn(mac)
      end
    end

    it "counts failures in a row only" do
      fail_version(2)
      described_class.succeeded(mac, :version)
      now[0] += rate
      fail_version(2)
      expect(described_class.given_up?(mac)).to be(false)
    end

    it "gives a device that went offline a clean slate, but not another read of what it just answered" do
      fail_version(3)
      described_class.record_connectable(mac, false)
      described_class.forget(mac)
      expect(described_class.strikes(mac)).to eq(0)
      expect(described_class.connectable(mac)).to be_nil
      expect(described_class.tracked_count).to eq(0)
      expect(described_class.ask_le(mac)).to eq(:version)

      described_class.succeeded(mac, :version)
      described_class.forget(mac)
      expect(described_class.ask_le(mac)).to be_nil
    end

    it "does not ask one that only ever advertised non-connectable, unless configured to" do
      described_class.record_connectable(mac, false)
      3.times { expect(described_class.ask_le(mac)).to be_nil }
      expect(described_class.nonconnectable_skipped).to eq(1)
      BlueHydra.config["connect_to_nonconnectable"] = true
      expect(described_class.ask_le(mac)).to eq(:version)
    end
  end

  describe "asking for a GATT walk" do
    def read_version
      described_class.ask_le(mac, gatt: true)
      described_class.succeeded(mac, :version)
    end

    it "wants another connection when the walk failed although the version was read" do
      read_version
      described_class.walk_started(mac)
      described_class.link_ended(mac)
      expect(described_class.ask_le(mac, gatt: true)).to be_nil # still walking
      described_class.walk_ended(mac, :failed)
      expect(described_class.ask_le(mac, gatt: true)).to be_nil # just failed
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true)).to eq(:gatt)
    end

    it "wants none for a walk when walks are off, or once one has succeeded" do
      read_version
      described_class.link_ended(mac)
      expect(described_class.ask_le(mac)).to be_nil
      described_class.walk_ended(mac, :succeeded)
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true)).to be_nil
    end

    it "asks for both on one connection once both are due, though the walk ended later" do
      read_version
      now[0] += 4
      described_class.walk_ended(mac, :succeeded)
      described_class.link_ended(mac)
      now[0] += rate - 2
      expect(described_class.ask_le(mac, gatt: true)).to be_nil
      now[0] += 2
      expect(described_class.ask_le(mac, gatt: true)).to eq(:version)
    end

    it "stops connecting for the walk alone after three failures, but not for the version" do
      read_version
      described_class.link_ended(mac)
      described_class::STRIKE_LIMIT.times { described_class.walk_ended(mac, :failed) }
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true)).to be_nil
      expect(described_class.given_up?(mac)).to be(false)
      now[0] += rate
      expect(described_class.ask_le(mac, gatt: true)).to eq(:version)
    end

    it "owes an unreadable database hash its connection whatever the strikes" do
      read_version
      described_class.link_ended(mac)
      described_class::STRIKE_LIMIT.times { described_class.walk_ended(mac, :failed) }
      described_class.walk_ended(mac, :retry)
      expect(described_class.strikes(mac, :gatt)).to eq(described_class::STRIKE_LIMIT)
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true, hash_retry: true)).to eq(:gatt)
    end

    it "charges a connection that failed to what it was wanted for" do
      read_version
      described_class.link_ended(mac)
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true)).to eq(:gatt)
      described_class.failed(mac)
      expect([described_class.strikes(mac, :gatt), described_class.strikes(mac)]).to eq([1, 0])
    end

    it "waits a moment when the scanner had no room for the walk" do
      read_version
      described_class.link_ended(mac)
      expect(described_class.ask_le(mac, gatt: true)).to eq(:gatt)
      described_class.link_ended(mac)
      expect(described_class.ask_le(mac, gatt: true)).to be_nil
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_le(mac, gatt: true)).to eq(:gatt)
      expect(described_class.strikes(mac, :gatt)).to eq(0)
    end
  end

  describe "asking a classic device" do
    let(:same_lap) { "00:00:#{mac.split(':', 3).last}" }

    it "follows the same rules, apart from its LE side and by UAP and LAP" do
      fail_version(3)
      expect(described_class.ask_info(mac)).to eq(:info)
      expect(described_class.ask_info(same_lap)).to be_nil
      described_class.succeeded(same_lap, :info)
      expect(described_class.ask_info(mac)).to be_nil
      now[0] += rate
      expect(described_class.ask_info(mac)).to eq(:info)
    end

    it "stays waiting between a failure and a retry its caller makes itself" do
      described_class.ask_info(mac)
      expect(described_class.failed(mac, :classic, retrying: true)).to eq(1)
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_info(mac)).to be_nil
      expect(described_class.failed(mac, :classic)).to eq(2)
      now[0] += described_class::FAILED_RETRY_INTERVAL
      expect(described_class.ask_info(mac)).to eq(:info)
    end
  end

  it "takes a waiting device for gone GONE_AFTER seconds after its last sighting, offline or not" do
    expect(described_class.gone?(mac)).to be(false)
    described_class.ask_le(mac)
    now[0] += 40
    described_class.ask_le(mac)
    now[0] += described_class::GONE_AFTER - 1
    expect(described_class.gone?(mac)).to be(false)
    now[0] += 1
    expect(described_class.gone?(mac)).to be(true)
    described_class.forget(mac)
    expect(described_class.gone?(mac)).to be(true)
    expect(described_class.ask_le(mac)).to eq(:version)
    expect(described_class.gone?(mac)).to be(false)
  end

  it "drops what it kept of forgotten devices once that is as old as info_scan_rate" do
    described_class.ask_le(mac)
    described_class.succeeded(mac, :version)
    described_class.link_ended(mac)
    described_class.forget(mac)
    expect(described_class.tracked_count).to eq(1)
    now[0] += rate
    described_class.forget(other)
    expect(described_class.tracked_count).to eq(0)
  end

  it "counts what became of the requests" do
    fail_version(3)
    described_class.ask_info(mac)
    described_class.succeeded(mac, :info)
    expect(described_class.counters).to eq(
      version: { asked: 3, succeeded: 0, failed: 3, given_up: 1 },
      gatt:    { asked: 0, succeeded: 0, failed: 0, given_up: 0 },
      info:    { asked: 1, succeeded: 1, failed: 0, given_up: 0 }
    )
  end

  # Property: whatever happens to a device, one that is seen is asked for exactly
  # when it is not waiting, not within FAILED_RETRY_INTERVAL of a failure or a
  # refusal, not within info_scan_rate of a success nor within GIVEN_UP_RETRY of the third
  # failure in a row or a later one; so it is
  # never left waiting, never tried in a hot loop and never tried past the limit.
  it "keeps to its rules over any sequence of sightings and outcomes" do
    srand(1)
    steps = [[:wait, 0.5], [:wait, 3], [:wait, 6], [:wait, 700], :see, :see, :see, :failed, :refused, :missed_turn, :dropped,
             :came_up, :read, :offline]
    300.times do
      described_class.reset!
      described_class.clock = -> { now[0] }
      waiting, blocked_until, fresh_until, retry_at, strikes, trace = false, -1, -1, -1, 0, []
      60.times do
        step = steps.sample
        next if %i[failed refused missed_turn dropped came_up read].include?(step) && !waiting
        trace << step
        case step
        when Array then now[0] += step.last
        when :see
          due = !waiting && now[0] >= blocked_until && now[0] >= fresh_until && (strikes < 3 || now[0] >= retry_at)
          asked = described_class.ask_le(mac)
          expect(asked).to eq(due ? :version : nil), "wrong after #{trace.inspect}"
          waiting ||= due
          next
        when :offline
          described_class.forget(mac)
          waiting, blocked_until, strikes = false, -1, 0
          next
        when :read
          described_class.succeeded(mac, :version)
          described_class.link_ended(mac)
          fresh_until, strikes = now[0] + rate, 0
        when :came_up, :failed
          described_class.public_send(step == :failed ? :failed : :link_ended, mac)
          blocked_until, retry_at = now[0] + 5, now[0] + described_class::GIVEN_UP_RETRY
          strikes += 1
        when :refused
          described_class.refused(mac)
          blocked_until = now[0] + 5
        when :missed_turn
          described_class.missed_turn(mac)
        when :dropped then described_class.dropped(mac)
        end
        waiting = false unless step.is_a?(Array)
        expect(described_class.waiting?(mac)).to eq(waiting), "waiting after #{trace.inspect}"
      end
    end
  end

  # result thread writes connectability and forgets; discovery thread reports
  # how connects ended. Everything goes through one mutex, so hammering it must not corrupt
  # the counts or raise.
  it "survives concurrent access from several threads" do
    macs = (1..20).map { |i| format("7A:BB:CC:DD:EE:%02X", i) }
    threads = []
    threads << Thread.new { 200.times { macs.each { |m| described_class.failed(m) } } }
    threads << Thread.new { 200.times { macs.each { |m| described_class.record_connectable(m, true) } } }
    threads << Thread.new { 200.times { macs.each { |m| described_class.ask_le(m) } } }
    threads << Thread.new { 200.times { macs.each { |m| described_class.strikes(m) } } }
    expect { threads.each(&:join) }.not_to raise_error
    expect(described_class.tracked_count).to eq(20)
  end
end
