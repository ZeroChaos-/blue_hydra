require "spec_helper"

# ClassicInfo against a scripted controller and kernel: +sent+ has the HCI
# commands, and each event goes in as HciCommand's reader thread would pass it.
describe BlueHydra::ClassicInfo do
  let(:address) { "02:00:48:00:00:01" }
  let(:sent)    { Queue.new }
  let(:info) do
    described_class.new(send_command: ->(opcode, params) { sent << [opcode, params] }, local_address: "02:00:00:00:00:01")
  end
  let(:socket_error) { [0] }
  let(:ours) { @pair[0] }
  let(:kernel) { @pair[1] }

  version  = described_class::OP_READ_VERSION
  page     = described_class::OP_READ_PAGE
  name     = described_class::OP_READ_NAME
  features = described_class::OP_READ_FEATURES
  hangup   = described_class::OP_DISCONNECT
  HANDLE   = 0x002a

  before do
    allow(BlueHydra.logger).to receive(:debug)
    @pair = UNIXSocket.pair
    errno = socket_error
    ours.define_singleton_method(:bind) { |_| 0 }
    ours.define_singleton_method(:connect_nonblock) { |_| raise IO::EINPROGRESSWaitWritable }
    ours.define_singleton_method(:getsockopt) do |level, _|
      level == Socket::SOL_SOCKET ? Socket::Option.int(:UNIX, :SOCKET, :ERROR, errno[0]) : Struct.new(:data).new([HANDLE, 0, 0, 0].pack("SC3"))
    end
    allow(info).to receive(:open_socket).and_return(ours)
    stub_const("BlueHydra::ClassicInfo::NAME_GRACE", 0.05)
  end

  after do
    @thread&.kill&.join
    @pair.each { |io| io.close unless io.closed? }
  end

  def start
    @thread = Thread.new { info.read(address) }
    sleep 0.005 until @thread.stop?
  end

  def outcome
    expect(@thread.join(1)).not_to be_nil
    @thread.value
  end

  def event(code, params)
    info.receive([0x04, code, params.bytesize].pack("C3") + params)
  end

  def wire(address) = BlueHydra::Mgmt.pack_address(address)

  def link_up(handle = HANDLE, address: self.address)
    event(0x03, [0, handle].pack("Cv") + wire(address) + "\x01\x00".b)
  end

  def features_answer(extended: false, status: 0)
    event(0x0b, [status, HANDLE].pack("Cv") + "\xff\xff\xff\xff\xff\xff\xff".b + (extended ? "\x87" : "\x07").b)
  end

  def page_answer(number, last, status: 0) = event(0x23, [status, HANDLE, number, last].pack("CvCC") + "\x00".b * 8)
  def version_answer(status: 0) = event(0x0c, [status, HANDLE, 9, 15, 1].pack("CvCvv"))
  def name_answer(status: 0)    = event(0x07, [status].pack("C") + wire(address) + "Phone".b.ljust(248, "\0"))
  def refuse(opcode)            = event(0x0f, [0x0c, 1, opcode].pack("CCv"))
  def commands                  = Array.new(sent.size) { sent.pop }

  it "asks for the version alone when the kernel reads the rest, and hangs up with the last answer" do
    start
    link_up
    features_answer(extended: true)
    version_answer
    page_answer(1, 1)
    expect(@thread.join(0.02)).to be_nil
    name_answer
    expect(outcome).to eq(:read)
    expect(commands).to eq([[version, [HANDLE].pack("v")], [hangup, [HANDLE, 0x13].pack("vC")]])
    expect(ours).to be_closed
  end

  it "asks for the features pages after the first, up to the last the device has" do
    start
    link_up
    version_answer
    features_answer(extended: true)
    page_answer(1, 3)
    name_answer
    page_answer(2, 3)
    expect(@thread.join(0.02)).to be_nil
    page_answer(3, 3)
    expect(outcome).to eq(:read)
    expect(commands.map(&:first)).to eq([version, page, page, hangup])
  end

  it "does not wait for a page 1 the kernel did not ask for before the name" do
    start
    link_up
    features_answer(extended: true)
    version_answer
    name_answer
    expect(outcome).to eq(:read)
  end

  describe "a device that lacks something" do
    it "has been read when it answers that it has no version" do
      start
      link_up
      features_answer
      version_answer(status: 0x1a)
      name_answer
      expect(outcome).to eq(:read)
    end

    it "has been read when it answers that it has no further features page" do
      start
      link_up
      version_answer
      features_answer(extended: true)
      page_answer(1, 2)
      name_answer
      page_answer(0, 0, status: 0x11)
      expect(outcome).to eq(:read)
    end

    it "is asked for its name by us when the kernel does not after an error" do
      start
      link_up
      version_answer
      features_answer(status: 0x1a)
      Timeout.timeout(1) { sleep 0.005 until sent.size == 2 }
      name_answer
      expect(outcome).to eq(:read)
      expect(commands.map(&:first)).to eq([version, name, hangup])
    end

    it "is not asked for its name twice" do
      start
      link_up
      version_answer
      features_answer
      event(0x0f, [0, 1, name].pack("CCv"))
      sleep 0.1
      name_answer
      expect(outcome).to eq(:read)
      expect(commands.map(&:first)).to eq([version, hangup])
    end
  end

  describe "a device that was not read" do
    it "is lost when the link goes first" do
      start
      link_up
      features_answer
      event(0x05, [0, HANDLE, 0x08].pack("CvC"))
      expect(outcome).to eq(:lost)
      expect(commands.map(&:first)).to eq([version])
    end

    it "is lost when an answer says that the link is gone" do
      BlueHydra::ClassicInfo::LINK_LOST.each do |status|
        request = described_class::Request.new(address)
        info.send(:answered, request, :version, status)
        expect(request.lost).to be(true)
      end
    end

    it "is lost, and hung up, when an answer never comes" do
      stub_const("BlueHydra::ClassicInfo::ANSWER_TIMEOUT", 0.2)
      start
      link_up
      features_answer
      name_answer
      expect(outcome).to eq(:lost)
      expect(commands.map(&:first)).to eq([version, hangup])
    end

    it "is unreachable when it does not answer the page, and the socket is closed, which cancels it" do
      stub_const("BlueHydra::ClassicInfo::CONNECT_TIMEOUT", 0.2)
      start
      link_up(address: "02:00:48:00:00:02")
      expect(outcome).to eq(:unreachable)
      expect(commands).to be_empty
      expect(ours).to be_closed
    end

    { Errno::EHOSTDOWN => :unreachable, Errno::ECONNREFUSED => :unreachable, Errno::ENOSYS => :unreachable,
      Errno::EBUSY => :error, Errno::EMLINK => :error }.each do |error, expected|
      it "is #{expected} when the kernel answers #{error}" do
        socket_error[0] = error::Errno
        start
        kernel.close
        expect(outcome).to eq(expected)
      end
    end

    it "is an error when there is no route to it, which is about our adapter" do
      ours.define_singleton_method(:connect_nonblock) { |_| raise Errno::EHOSTUNREACH }
      expect(info.read(address)).to eq(:error)
    end
  end

  it "asks once more for what the controller refused while it was busy" do
    start
    link_up
    refuse(version)
    features_answer
    expect(sent.size).to eq(1)
    name_answer
    Timeout.timeout(1) { sleep 0.005 until sent.size == 2 }
    version_answer
    expect(outcome).to eq(:read)
    expect(commands.map(&:first)).to eq([version, version, hangup])
  end

  it "reads everything itself over a link that was already up, and leaves that link up" do
    ours.define_singleton_method(:connect_nonblock) { |_| 0 }
    start
    Timeout.timeout(1) { sleep 0.005 until sent.size == 3 }
    features_answer(extended: true)
    name_answer
    version_answer
    expect(@thread.join(0.02)).to be_nil
    page_answer(1, 1)
    expect(outcome).to eq(:read)
    expect(commands.map(&:first)).to eq([version, features, name, page])
  end

  it "hangs up and closes its socket when its thread is killed" do
    start
    link_up
    @thread.kill
    @thread.join(1)
    expect(commands.map(&:first)).to eq([version, hangup])
    expect(ours).to be_closed
  end

  it "carries on when its socket gets a copy of the link's L2CAP signalling" do
    start
    link_up
    kernel.write("signalling")
    features_answer
    version_answer
    expect(@thread.join(0.02)).to be_nil
    name_answer
    expect(outcome).to eq(:read)
  end

  it "ignores events while it is reading nothing, and those of other links" do
    link_up
    start
    link_up
    event(0x05, [0, HANDLE + 1, 0x13].pack("CvC"))
    event(0x0c, [0, HANDLE + 1, 9, 15, 1].pack("CvCvv"))
    features_answer
    name_answer
    expect(@thread.join(0.02)).to be_nil
    version_answer
    expect(outcome).to eq(:read)
  end
end
