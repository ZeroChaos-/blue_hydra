require "spec_helper"
require "timeout"
require_relative "../ci/vhci/crowd"

# The simulated devices of ci/vhci/landing.rb, driven as the kernel would over
# a socket pair in place of /dev/vhci. No controller is needed.
describe Crowd do
  let(:proxy) { Crowd::CrowdProxy.new(0, duplicates: 2) }

  before do
    @host, vhci       = UNIXSocket.pair(:SEQPACKET)
    @controller, user = UNIXSocket.pair(:SEQPACKET)
    proxy.instance_variable_set(:@vhci, vhci)
    proxy.instance_variable_set(:@user, user)
    proxy.send(:start_forwarding)
  end

  after do
    proxy.send(:stop_forwarding)
    [@host, @controller].each(&:close)
  end

  def device(number, **options)
    Crowd::Device.new(kind: :phone, address: "40:00:00:00:00:%02X" % number, interval: 0.02, rssi: -45,
                      data: Crowd.ad(0x01, "\x06"), rng: Random.new(number), **options)
  end

  def command(opcode, params = "".b)
    @host.syswrite([0x01, opcode, params.bytesize].pack("CvC") + params)
  end

  # Packets sent to the host until the block takes one, which is returned.
  def packet(seconds = 3)
    Timeout.timeout(seconds) do
      loop do
        data = @host.sysread(4096)
        return data if yield(data)
      end
    end
  end

  def le_event(subevent)
    packet { |p| p.getbyte(0) == 0x04 && p.getbyte(1) == 0x3e && p.getbyte(3) == subevent }
  end

  def scan(filter: 0)
    command(0x2041, [0, 0, 1, 1, 0x60, 0x60].pack("CCCCvv"))
    command(0x2042, [1, filter, 0, 0].pack("CCvv"))
  end

  # Addresses reported within +seconds+.
  def reported(seconds)
    found    = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while (left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)).positive?
      next unless IO.select([@host], nil, nil, left)
      data = @host.sysread(4096)
      found << data.byteslice(8, 6).reverse.unpack("C6").map { |b| "%02X" % b }.join(":") if data.getbyte(3) == 0x0d
    end
    found
  end

  it "is the same crowd for the same seed, each device with an address of its own" do
    crowds = Array.new(2) { Crowd.landing(seed: 7).values.flatten.map { |d| [d.kind, d.address, d.data, d.rssi] } }
    expect(crowds[0]).to eq(crowds[1])
    expect(crowds[0].map(&:first).tally).to eq(beacon: 180, phone: 180, laptop: 180)
    expect(crowds[0].map { |d| d[1] }.uniq.size).to eq(540)
    expect(Crowd.landing(seed: 8)[:cruise].first.address).not_to eq(Crowd.landing(seed: 7)[:cruise].first.address)
  end

  it "loses more advertisements the more devices are on the air, weak ones first" do
    radio = Crowd::Radio.new
    share = ->(rssi) { Array.new(2000) { radio.receive(device(1, rssi: rssi), Random.new(_1)) }.compact.size / 2000.0 }
    expect(share.(-85)).to be > 0.9
    500.times { |n| radio.add(device(n % 200, interval: 0.3)) }
    expect(share.(-85)).to be < 0.5
    expect(share.(-45)).to be > share.(-85) + 0.3
  end

  it "reports advertisements only while the host scans" do
    proxy.add([device(1)])
    expect(reported(0.2)).to be_empty
    scan
    expect(reported(0.3)).to include("40:00:00:00:00:01").at_least(:twice)
  end

  it "filters duplicates as far as its filter remembers" do
    proxy.add([device(1), device(2)])
    scan(filter: 1)
    expect(reported(0.3).tally.values).to eq([1, 1])
    proxy.add([device(3), device(4)])
    expect(reported(0.5).tally.values.max).to be > 1
  end

  it "connects, answers a version read and GATT, and disconnects" do
    database = Crowd.phone_database("Phone 1", "Model 1", "Example", true)
    proxy.add([device(1, database: database)])
    allow(proxy.instance_variable_get(:@rng)).to receive(:rand).and_return(0.5)
    command(0x2043, [0, 0, 1].pack("CCC") + "\x01\x00\x00\x00\x00\x40".b + "\x01".b)
    connected = le_event(0x0a)
    expect(connected.getbyte(4)).to eq(0)
    handle = connected.byteslice(5, 2)

    command(0x041d, handle)
    version = packet { |p| p.getbyte(1) == 0x0c }
    expect(version.byteslice(3..).unpack("CvCvv")).to eq([0, handle.unpack1("v"), 0x0c, 0x004c, 1])

    read = [0x0a, 0x0003].pack("Cv")
    @host.syswrite([0x02].pack("C") + handle + [read.bytesize + 4, read.bytesize, 4].pack("vvv") + read)
    answer = packet { |p| p.getbyte(0) == 0x02 }
    expect(answer.byteslice(9..)).to eq("\x0bPhone 1".b)

    command(0x0406, handle + "\x13".b)
    expect(packet { |p| p.getbyte(1) == 0x05 }.byteslice(4, 2)).to eq(handle)
  end

  it "leaves a connect to a device that is not there pending until it is cancelled" do
    command(0x2043, [0, 0, 1].pack("CCC") + "\x09\x00\x00\x00\x00\x40".b + "\x01".b)
    expect(packet { |p| p.getbyte(1) == 0x0f }.getbyte(3)).to eq(0)
    expect(IO.select([@host], nil, nil, 0.2)).to be_nil
    command(0x200e)
    expect(le_event(0x0a).getbyte(4)).to eq(0x02)
  end

  it "answers an inquiry with the discoverable devices" do
    proxy.add([device(1), device(2, classic: { address: "02:00:5A:00:00:02", name: "Phone 2", class: 0x5a020c })])
    sleep 0.1
    command(0x0401, "\x33\x8b\x9e\x01\x00".b)
    result = packet { |p| p.getbyte(1) == 0x2f }
    expect(result.byteslice(4, 6).reverse.unpack1("H*")).to eq("02005a000002")
    expect(result).to include("Phone 2")
    expect(packet { |p| p.getbyte(1) == 0x01 }.getbyte(3)).to eq(0)
  end

  it "passes what is not about the crowd to the controller behind it" do
    command(0x1009)
    expect(@controller.sysread(4096)).to eq("\x01\x09\x10\x00".b)
  end
end
