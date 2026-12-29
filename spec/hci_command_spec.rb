require 'spec_helper'
require 'timeout'

describe BlueHydra::HciCommand do
  describe "command framing (pure helpers)" do
    it "encodes Read Remote Version as pkt-type + le16 opcode + plen + params" do
      packet = BlueHydra::HciCommand.encode_command(
        BlueHydra::HciCommand::OPCODE_READ_REMOTE_VERSION, [0x0040].pack("S<")
      )
      # 0x01 command pkt, opcode 0x041D (1d 04), plen 0x02, handle 0x0040 (40 00)
      expect(packet.bytes).to eq([0x01, 0x1d, 0x04, 0x02, 0x40, 0x00])
    end

    it "encodes an empty-parameter command with plen 0" do
      packet = BlueHydra::HciCommand.encode_command(0x0c03)
      expect(packet.bytes).to eq([0x01, 0x03, 0x0c, 0x00])
    end

    it "builds a full 16-byte hci_filter selecting event packets and all events" do
      f = BlueHydra::HciCommand.event_filter
      # sizeof(struct hci_filter) == 16; the kernel copies exactly this many
      expect(f.bytesize).to eq(16)
      type_mask, ev0, ev1 = f.unpack("VVV")
      expect(type_mask).to eq(1 << BlueHydra::HciCommand::HCI_EVENT_PKT)
      expect(ev0).to eq(0xffffffff)
      expect(ev1).to eq(0xffffffff) # LE Meta (0x3e) lives in this second word
    end
  end

  describe ".le_connection_handle" do
    # LE event packet layout: [pkt, evt, plen, subevent, status, handle_lo, handle_hi, ...]
    def le_event(subevent, status, handle, evt: 0x3e)
      [0x04, evt, 0x13, subevent, status, handle].pack("CCCCCS<") + ("\x00" * 6)
    end

    it "returns the handle for a successful LE Connection Complete (0x01)" do
      pkt = le_event(BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE, 0x00, 0x0040)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to eq(0x0040)
    end

    it "returns the handle for a successful LE Enhanced Connection Complete (0x0a)" do
      pkt = le_event(BlueHydra::HciCommand::SUB_LE_ENH_CONNECTION_COMPLETE, 0x00, 0x0801)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to eq(0x0801)
    end

    it "masks the handle to its 12 significant bits" do
      pkt = le_event(BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE, 0x00, 0xF040)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to eq(0x0040)
    end

    it "returns nil for a non-success status" do
      pkt = le_event(BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE, 0x3e, 0x0040)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to be_nil
    end

    it "returns nil for a non LE-connection subevent (e.g. advertising report)" do
      pkt = le_event(0x02, 0x00, 0x0040)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to be_nil
    end

    it "returns nil for a non LE-meta event" do
      pkt = le_event(BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE, 0x00, 0x0040, evt: 0x0e)
      expect(BlueHydra::HciCommand.le_connection_handle(pkt)).to be_nil
    end

    it "returns nil for a truncated packet" do
      expect(BlueHydra::HciCommand.le_connection_handle("\x04\x3e\x01")).to be_nil
    end
  end

  describe "reader thread over an injected socket" do
    let(:pair)   { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
    let(:ours)   { pair[0] }
    let(:kernel) { pair[1] }
    let(:hci)    { BlueHydra::HciCommand.new(0, socket: ours) }

    after do
      hci.close rescue nil
    end

    it "issues Read Remote Version when a new LE connection is reported" do
      hci.start

      handle = 0x0040
      event  = [0x04, 0x3e, 0x13, BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE,
                0x00, handle].pack("CCCCCS<") + ("\x00" * 6)
      kernel.send(event, 0)

      cmd = nil
      Timeout.timeout(3) { cmd = kernel.recv(64) }
      expect(cmd.bytes).to eq([0x01, 0x1d, 0x04, 0x02, 0x40, 0x00])
    end

    it "does not issue a command for a failed connection" do
      hci.start

      event = [0x04, 0x3e, 0x13, BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE,
               0x3e, 0x0040].pack("CCCCCS<") + ("\x00" * 6)
      kernel.send(event, 0)

      expect { Timeout.timeout(1) { kernel.recv(64) } }.to raise_error(Timeout::Error)
    end
  end
end

# This reader thread issues a Read Remote Version of its own accord on every LE
# Connection Complete, and it stays alive until #close, which Runner#stop calls
# AFTER the shutdown reset. Connections can still complete in that window - the
# kernel auto-connect list is populated right up to the power-off - so it has to
# be told we are stopping, for the same reason BlueHydra::Mgmt does.
describe "BlueHydra::HciCommand shutdown" do
  let(:hci) { BlueHydra::HciCommand.new(0) }

  def le_connection_complete(handle = 0x0040)
    [0x04, 0x3e, 0x13, BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE,
     0x00, handle].pack("CCCCCS<") + ("\x00" * 6)
  end

  before { allow(BlueHydra.logger).to receive(:debug) }

  it "reads the remote version for a new connection while running" do
    expect(hci).to receive(:read_remote_version).with(0x0040)
    hci.send(:handle_packet, le_connection_complete)
  end

  it "issues nothing once we are shutting down" do
    hci.stopping!
    expect(hci).not_to receive(:read_remote_version)
    hci.send(:handle_packet, le_connection_complete)
  end

  # no log either: a line claiming a version read we did not attempt is worse
  # than silence
  it "does not log a version read it is not doing" do
    hci.stopping!
    allow(hci).to receive(:read_remote_version)
    hci.send(:handle_packet, le_connection_complete)
    expect(BlueHydra.logger).not_to have_received(:debug).with(/reading remote version/)
  end
end

# While the controller is gone (a reset re-enumerating it, say) the reader
# loop retries the open every REOPEN_BACKOFF. ensure_socket_open is driven
# directly here, with no reader thread and no sleep.
describe "BlueHydra::HciCommand reopening its raw socket" do
  let(:hci)  { BlueHydra::HciCommand.new(0) }
  let(:pair) { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }

  before do
    allow(BlueHydra.logger).to receive(:error)
    allow(BlueHydra.logger).to receive(:info)
  end

  after do
    pair.each { |sock| sock.close unless sock.closed? }
  end

  # The next +times+ opens fail the way bind does for a missing controller,
  # then the open succeeds.
  def open_fails(times)
    attempts = 0
    allow(hci).to receive(:open_socket) do
      attempts += 1
      raise RuntimeError, "bind(hci0, RAW) failed: Errno::ENODEV: No such device" if attempts <= times
      pair[0]
    end
  end

  def try_open
    hci.send(:ensure_socket_open)
  end

  it "logs a failed open once per outage and says when the socket opens again" do
    open_fails(3)
    3.times { expect(try_open).to be_nil }
    expect(try_open).to be(pair[0])

    expect(BlueHydra.logger).to have_received(:error)
      .with(/cannot open raw socket on hci0: bind\(hci0, RAW\) failed/).once
    expect(BlueHydra.logger).to have_received(:info)
      .with(/raw socket on hci0 open again after 3 failed attempts over \d+\.\ds/).once
  end

  it "logs again for a new outage after the socket has opened" do
    open_fails(3)
    4.times { try_open }
    hci.send(:close_socket)
    open_fails(1)
    expect(try_open).to be_nil

    expect(BlueHydra.logger).to have_received(:error).with(/cannot open raw socket on hci0/).twice
  end

  it "binds each new socket to the index its source gives at that open" do
    current = 1
    moving = BlueHydra::HciCommand.new(-> { current })
    binds = []
    sock = instance_double(Socket, setsockopt: nil)
    allow(sock).to receive(:bind) { |addr| binds << addr.unpack("S!S!S!")[1] }
    allow(Socket).to receive(:new).and_return(sock)
    allow(BlueHydra::SocketQueue).to receive(:watch)

    moving.send(:open_socket)
    current = 0
    moving.send(:open_socket)

    expect(binds).to eq([1, 0])
    expect(moving.device).to eq("hci0")
  end

  it "logs nothing when the socket opens at the first attempt" do
    open_fails(0)
    expect(try_open).to be(pair[0])

    expect(BlueHydra.logger).not_to have_received(:error)
    expect(BlueHydra.logger).not_to have_received(:info)
  end
end

# LeConnect holds a link until its version read has finished. In
# spec/fixtures/btmon_gatt_walk.log that took 0.09 to 0.86 s.
describe "BlueHydra::HciCommand#await_version" do
  let(:hci)     { BlueHydra::HciCommand.new(0) }
  let(:address) { "02:00:00:00:00:01" }

  before do
    %i[debug warn].each { |level| allow(BlueHydra.logger).to receive(level) }
    allow(hci).to receive(:read_remote_version)
    BlueHydra::ConnectTracker.reset!
  end

  after { BlueHydra::ConnectTracker.reset! }

  def packet_in(packet)
    hci.send(:handle_packet, packet)
  end

  def link_up(handle: 0x40, to: address, subevent: BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE)
    packet_in([0x04, 0x3e, 0x13, subevent, 0x00, handle, 0x00, 0x00].pack("CCCCCS<CC") +
            BlueHydra::Mgmt.pack_address(to) + ("\x00" * 7).b)
  end

  def version_read(handle: 0x40, status: 0x00)
    packet_in([0x04, 0x0c, 0x08, status, handle, 0x0b, 0x05f1, 0].pack("CCCCS<CS<S<"))
  end

  def link_down(handle: 0x40)
    packet_in([0x04, 0x05, 0x04, 0x00, handle, 0x13].pack("CCCCS<C"))
  end

  def waiting(timeout = 5)
    waiter = Thread.new { hci.await_version(address, timeout) }
    sleep 0.005 until waiter.stop?
    waiter
  end

  [BlueHydra::HciCommand::SUB_LE_CONNECTION_COMPLETE,
   BlueHydra::HciCommand::SUB_LE_ENH_CONNECTION_COMPLETE].each do |subevent|
    it "ends when the read completes, subevent 0x%02x" % subevent do
      link_up(subevent: subevent)
      waiter = waiting
      version_read
      expect(waiter.join(1)&.value).to be(true)
    end
  end

  it "ends on a read the device refused" do
    link_up
    waiter = waiting
    version_read(status: 0x1a)
    expect(waiter.join(1)&.value).to be(true)
  end

  describe "with ConnectTracker" do
    let(:tracker) { BlueHydra::ConnectTracker }
    let(:now)     { [1000.0] }

    before { tracker.clock = -> { now[0] } }

    def version_counts
      tracker.counters[:version].slice(:succeeded, :failed, :not_due)
    end

    it "tells it of a version before anyone waiting for it" do
      link_up
      seen = nil
      allow(tracker).to receive(:succeeded).with(address, :version).and_wrap_original do |original, *args|
        seen = hci.await_version(address, 0)
        original.call(*args)
      end
      version_read
      expect(seen).to be(false)
      expect(version_counts).to include(succeeded: 1)
    end

    it "takes a device that has no version for read" do
      tracker.ask_le(address)
      link_up
      version_read(status: 0x1a)
      tracker.link_ended(address)
      expect(version_counts).to eq(succeeded: 1, failed: 0, not_due: 0)
    end

    BlueHydra::HciCommand::LINK_LOST.each do |status|
      it "takes a read that lost its link for failed, status 0x%02x" % status do
        tracker.ask_le(address)
        link_up
        version_read(status: status)
        tracker.link_ended(address)
        expect(version_counts).to eq(succeeded: 0, failed: 1, not_due: 0)
      end
    end

    it "reads on every link until one succeeds, then not before info_scan_rate has passed" do
      expect(hci).to receive(:read_remote_version).exactly(3).times
      link_up
      version_read(status: 0x08)
      link_down
      link_up
      version_read
      link_down
      now[0] += BlueHydra.config["info_scan_rate"].to_i - 1
      link_up
      expect(hci.await_version(address, 0)).to be(true)
      expect(version_counts).to eq(succeeded: 1, failed: 0, not_due: 1)
      link_down
      now[0] += 1
      link_up
      expect(hci.await_version(address, 0)).to be(false)
    end

    it "reads another device's version all the same" do
      link_up
      version_read
      expect(hci).to receive(:read_remote_version).with(0x41)
      link_up(handle: 0x41, to: "02:00:00:00:00:02")
    end
  end

  it "waits for a link the reader has not seen yet" do
    waiter = waiting
    link_up
    version_read
    expect(waiter.join(1)&.value).to be(true)
  end

  it "ends when the link drops first, or the socket does" do
    link_up
    waiter = waiting
    link_down
    expect(waiter.join(1)&.value).to be(false)
    link_up
    waiter = waiting
    hci.send(:close_socket)
    expect(waiter.join(1)&.value).to be(false)
  end

  it "does not take another link's read, or an earlier one's, for this one" do
    link_up
    version_read(status: 0x08)
    link_down
    link_up
    link_up(handle: 0x41, to: "02:00:00:00:00:02")
    version_read(handle: 0x41)
    expect(hci.await_version(address, 0.05)).to be(false)
  end
end

describe "BlueHydra::HciCommand reader thread waits" do
  let(:pair) { Socket.pair(:UNIX, :SOCK_DGRAM, 0) }
  let(:hci)  { BlueHydra::HciCommand.new(0) }

  before { %i[debug info warn error].each { |level| allow(BlueHydra.logger).to receive(level) } }
  after  { hci.close }

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  it "opens the socket as soon as the controller is restored, not at the next try" do
    stub_const("BlueHydra::HciCommand::REOPEN_BACKOFF", 30)
    opens = Queue.new
    present = false
    allow(hci).to receive(:open_socket) do
      opens << present
      present ? pair[0] : raise("bind failed")
    end
    hci.start
    expect(opens.pop(timeout: 2)).to be(false)
    present = true
    hci.controller_restored
    expect(opens.pop(timeout: 1)).to be(true)
  end

  it "ends at once on close while nothing arrives" do
    allow(hci).to receive(:open_socket).and_return(pair[0])
    hci.start
    sleep 0.1
    expect(elapsed { hci.close }).to be < 0.3
  end
end
