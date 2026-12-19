require 'spec_helper'

describe BlueHydra::L2Ping do
  let(:probe) { BlueHydra::L2Ping.new(0, connect_timeout: 1, local_address: "00:AA:01:00:00:00") }
  let(:sock)  { instance_double("Socket") }

  before do
    # inject the fake socket and default the lifecycle methods
    allow(probe).to receive(:open_socket).and_return(sock)
    allow(sock).to receive(:closed?).and_return(false)
    allow(sock).to receive(:close)
    allow(sock).to receive(:bind)
    # guard: the probe must never send echo bytes
    allow(sock).to receive(:write)
    allow(sock).to receive(:send)
  end

  # helper: an IO::WaitWritable-flavored exception like connect_nonblock raises
  def wait_writable_error
    err = Errno::EINPROGRESS.new
    err.extend(IO::WaitWritable)
    err
  end

  it "returns :reachable when the connect completes immediately" do
    allow(sock).to receive(:connect_nonblock).and_return(0)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:reachable)
  end

  it "treats connection refused as :reachable (ACL came up, PSM refused)" do
    allow(sock).to receive(:connect_nonblock).and_raise(Errno::ECONNREFUSED)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:reachable)
  end

  it "treats host down as :unreachable" do
    allow(sock).to receive(:connect_nonblock).and_raise(Errno::EHOSTDOWN)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:unreachable)
  end

  it "treats a page timeout (ETIMEDOUT) as :unreachable" do
    allow(sock).to receive(:connect_nonblock).and_raise(Errno::ETIMEDOUT)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:unreachable)
  end

  def so_error(errno)
    allow(sock).to receive(:getsockopt).with(Socket::SOL_SOCKET, Socket::SO_ERROR)
                                       .and_return(Socket::Option.int(:INET, :SOCKET, :ERROR, errno))
  end

  it "binds to the local adapter (PSM 0) before connecting to the target's SDP PSM" do
    allow(sock).to receive(:connect_nonblock).and_return(0)
    probe.reach?("AA:BB:CC:DD:EE:FF")
    expect(sock).to have_received(:bind)
      .with([31, 0, "\x00\x00\x00\x01\xAA\x00".b, 0, 0].pack("S!S!a6S!C")).ordered
    expect(sock).to have_received(:connect_nonblock)
      .with([31, 1, "\xFF\xEE\xDD\xCC\xBB\xAA".b, 0, 0].pack("S!S!a6S!C")).ordered
  end

  it "reads a completed non-blocking connect from SO_ERROR, connecting once" do
    allow(sock).to receive(:connect_nonblock).and_raise(wait_writable_error)
    allow(probe).to receive(:wait_writable).and_return(true)
    so_error(0)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:reachable)
    expect(sock).to have_received(:connect_nonblock).once
  end

  # Against an emulated peer with no SDP server: the ACL came up, the PSM was
  # refused, and a second connect on the torn-down channel would answer EINVAL.
  it "reads a refused PSM after the page as :reachable" do
    allow(sock).to receive(:connect_nonblock).and_raise(wait_writable_error)
    allow(probe).to receive(:wait_writable).and_return(true)
    so_error(Errno::ECONNREFUSED::Errno)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:reachable)
  end

  it "reads a page timeout after the wait as :unreachable" do
    allow(sock).to receive(:connect_nonblock).and_raise(wait_writable_error)
    allow(probe).to receive(:wait_writable).and_return(true)
    so_error(Errno::EHOSTDOWN::Errno)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:unreachable)
  end

  it "reads an unexpected SO_ERROR as :error" do
    allow(sock).to receive(:connect_nonblock).and_raise(wait_writable_error)
    allow(probe).to receive(:wait_writable).and_return(true)
    so_error(Errno::EACCES::Errno)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:error)
  end

  it "returns :unreachable when the connect never becomes writable (timeout)" do
    allow(sock).to receive(:connect_nonblock).and_raise(wait_writable_error)
    allow(probe).to receive(:wait_writable).and_return(false)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:unreachable)
  end

  it "returns :error on an unexpected socket error" do
    allow(sock).to receive(:connect_nonblock).and_raise(Errno::EACCES)
    expect(probe.reach?("AA:BB:CC:DD:EE:FF")).to eq(:error)
  end

  it "always closes the socket" do
    allow(sock).to receive(:connect_nonblock).and_return(0)
    probe.reach?("AA:BB:CC:DD:EE:FF")
    expect(sock).to have_received(:close)
  end

  it "closes the socket even when the probe errors" do
    allow(sock).to receive(:connect_nonblock).and_raise(Errno::EACCES)
    probe.reach?("AA:BB:CC:DD:EE:FF")
    expect(sock).to have_received(:close)
  end

  it "never sends echo bytes (no write/send on the socket)" do
    allow(sock).to receive(:connect_nonblock).and_return(0)
    probe.reach?("AA:BB:CC:DD:EE:FF")
    expect(sock).not_to have_received(:write)
    expect(sock).not_to have_received(:send)
  end
end
