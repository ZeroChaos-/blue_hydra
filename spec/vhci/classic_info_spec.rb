require "spec_helper"
require "support/vhci"
require "support/vhci_proxy"

describe BlueHydra::ClassicInfo, :vhci do
  before do
    Vhci.drop_peer_links
    @mgmt = BlueHydra::Mgmt.new(Vhci.scanner_index)
    @mgmt.set_powered(true)
    @mgmt.ensure_transports_enabled
    @mgmt.configure_no_pairing
    @packets = Queue.new
    @info = BlueHydra::ClassicInfo.new(send_command: ->(*command) { @hci.send_command(*command) },
                                       local_address: Vhci.scanner_address)
    @hci = BlueHydra::HciCommand.new(Vhci.scanner_index, listener: lambda { |packet|
      @packets << packet
      @info.receive(packet)
    })
    @hci.start
    sleep 0.2
  end

  after do
    @hci.close
    @mgmt.close
  end

  let(:phone) { Vhci.peer("classic-phone")["address"] }

  def links
    IO.popen([File.join(Vhci.bluez, "tools/hcitool"), "-i", Vhci.scanner_device, "con"], &:read)
  end

  # What a successful read event says, without the connection handle. Page 0 is
  # left out: it has the bits of the features event, and only hcitool asks for it.
  def answers
    seen = Array.new(@packets.size) { @packets.pop }
    seen.filter_map do |packet|
      code = packet.getbyte(1)
      next unless packet.getbyte(3).zero?
      case code
      when 0x07 then [code, packet[4..]]
      when 0x0b, 0x0c then [code, packet[6..]]
      when 0x23 then [code, packet[6..]] unless packet.getbyte(6).zero?
      end
    end.uniq.sort
  end

  it "learns what hcitool info does, in far less time, and leaves no link" do
    %w[classic-phone dual-laptop].each do |role|
      peer = Vhci.map["peers"][role] or next
      address = peer["address"]
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(@info.read(address)).to eq(:read)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.8
      expect(Vhci.wait_until(2) { !links.include?(address) }).to be_truthy
      ours = answers
      system(File.join(Vhci.bluez, "tools/hcitool"), "-i", Vhci.scanner_device, "info", address, out: File::NULL)
      sleep 0.2
      expect(ours.map(&:first).uniq).to eq([0x07, 0x0b, 0x0c, 0x23])
      expect(ours).to eq(answers)
    end
  end

  it "cancels the page of a device that does not answer, and reads the next one" do
    stub_const("BlueHydra::ClassicInfo::CONNECT_TIMEOUT", 1)
    expect(@info.read(Vhci.absent.first)).to eq(:unreachable)
    expect(@info.read(phone)).to eq(:read)
  end

  it "does not end a link that was up before" do
    sock = Socket.new(31, Socket::SOCK_RAW, 0)
    pack = ->(address) { [31, 0, BlueHydra::Mgmt.pack_address(address), 0, 0].pack("S!S!a6S!C") }
    sock.bind(pack.call(Vhci.scanner_address))
    sock.connect(pack.call(phone))
    expect(@info.read(phone)).to eq(:read)
    sleep 0.5
    expect(links).to include(phone)
  ensure
    sock&.close
    Vhci.drop_peer_links
  end
end
