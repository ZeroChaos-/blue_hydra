require "spec_helper"

# Unix and UDP sockets run the same kernel code for filters (sk_filter) and
# full queues (sk_drops) as Bluetooth ones, and need no controller.
describe BlueHydra::SocketQueue do
  let(:queue) { described_class }

  # What a socket with +program+ attached receives of +packets+.
  def received(program, packets)
    from, to = UNIXSocket.pair(:DGRAM)
    queue.filter(to, program)
    packets.select do |packet|
      from.send(packet, 0)
      got = to.recv_nonblock(1024, exception: false)
      expect(got).to eq(packet).or eq(:wait_readable)
      got == packet
    end
  ensure
    [from, to].compact.each(&:close)
  end

  def event(code, params = "\x01\x02\x03\x04\x05\x06\x07")
    BlueHydra::Mgmt.encode_packet(code, 0, params)
  end

  def hci_event(code, *params)
    [0x04, code, params.size, *params].pack("C*")
  end

  it "keeps Device Found, and nothing else, off the mgmt socket" do
    others = ((0x0001..0x0031).to_a - [0x0012] + [0x1200, 0x0112]).map { |code| event(code) }
    expect(received(BlueHydra::Mgmt::DEVICE_FOUND_FILTER, [event(0x0012), *others])).to eq(others)
  end

  it "keeps advertising reports, and nothing else, off the raw HCI socket" do
    adverts = [0x02, 0x0d].map { |subevent| hci_event(0x3e, subevent, 1, 0, 0) }
    others  = ((0..0xff).to_a - [0x02, 0x0d]).map { |subevent| hci_event(0x3e, subevent, 0, 1, 0) } +
              ((0..0xff).to_a - [0x3e]).map { |code| hci_event(code, 0x02, 0, 1, 0) }
    expect(received(BlueHydra::HciCommand::ADVERTISING_FILTER, adverts + others)).to eq(others)
  end

  # u16 type, u16 index, u16 length and the payload, as the kernel gives btmon
  def monitor(type, payload, index: 1)
    [type, index, payload.bytesize].pack("v3") + payload
  end

  def mgmt_event(code, params)
    [7, code].pack("Vv") + params
  end

  def device_found(address_type)
    mgmt_event(0x0012, [*1..6, address_type, 0xc4, 0, 0, 0, 0, 0, 0].pack("C*"))
  end

  it "keeps from btmon what is about other controllers or frequent and not used" do
    unused = [4, 5, 6, 7, 16, 18, 19].map { |type| monitor(type, "\x01\x20\x02\x00ab") } +
             [monitor(3, "\x13\x05\x01\x01\x00\x01\x00")] +
             [1, 2].map { |type| monitor(17, device_found(type)) } +
             ((0x0001..0x0031).to_a - [0x0012] + [0x1200]).map { |code| monitor(17, mgmt_event(code, "\x00" * 14)) }
    used   = ((0..0xff).to_a - [0x13]).map { |code| monitor(3, [code, 2, 0x13, 0x13].pack("C*")) } +
             [0, 1, 2, 8, 9, 10, 11, 12, 13, 14, 15, 20, 21].map { |type| monitor(type, "") } +
             [monitor(17, device_found(0))]
    other  = [0, 2, 256, 257, 0xffff].map { |index| monitor(3, "\x3e\x02\x02\x00", index: index) }
    expect(received(BlueHydra::BtmonHandler.monitor_filter(1), unused + used + other)).to eq(used)
    expect(received(BlueHydra::BtmonHandler.monitor_filter(256), unused + used + other)).to eq([other[2]])
  end

  it "reaches the sockets of one family in a child process, and gives them a longer queue" do
    ours, theirs = UNIXSocket.pair(:DGRAM)
    ready, go = IO.pipe
    # not a fork, which would have every UNIX socket this process has
    pid = spawn(RbConfig.ruby, "-rsocket", "-e", "udp = UDPSocket.new; $stdout.syswrite('x'); sleep",
                theirs => theirs, in: File::NULL, out: go, err: File::NULL)
    ready.read(1)
    theirs.close
    begin
      socks = queue.of_process(pid, Socket::AF_UNIX)
    rescue Errno::EPERM, Errno::ENOSYS => e
      skip "not allowed here: #{e.message}"
    end
    size = -> { socks[0].getsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF).int }
    expect(socks.size).to eq(1)
    expect { queue.enlarge(socks[0], 100_000) }.to change(&size).to(200_000)
    ours.send("for the child", 0)
    expect(socks[0].recv(100)).to eq("for the child")
  ensure
    if pid
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    [ours, theirs, ready, go, *socks].compact.reject(&:closed?).each(&:close)
  end

  it "finds the sockets of a child process that keeps opening and closing other files" do
    ours, theirs = UNIXSocket.pair(:DGRAM)
    ready, go = IO.pipe
    pid = spawn(RbConfig.ruby, "-rsocket", "-e",
                "$stdout.syswrite('x'); loop { File.open('/dev/null') { }; UDPSocket.new.close }",
                theirs => theirs, in: File::NULL, out: go, err: File::NULL)
    ready.read(1)
    theirs.close
    begin
      found = Array.new(2000) do
        socks = queue.of_process(pid, Socket::AF_UNIX)
        socks.each(&:close)
        socks.size
      end
    rescue Errno::EPERM, Errno::ENOSYS => e
      skip "not allowed here: #{e.message}"
    end
    expect(found.uniq).to eq([1])
  ensure
    if pid
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    [ours, theirs, ready, go].compact.reject(&:closed?).each(&:close)
  end

  it "counts what a watched socket drops when its queue is full, also after it is closed" do
    name = :spec
    expect(queue.drops(name)).to be_nil
    sent = 0
    totals = Array.new(2) do
      to = UDPSocket.new
      to.bind("127.0.0.1", 0)
      to.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
      queue.watch(name, to)
      from = UDPSocket.new
      begin
        from.connect("127.0.0.1", to.addr[1])
      rescue Errno::ENETUNREACH
        skip "the loopback interface is down, as in the test VM"
      end
      200.times { from.send("x" * 500, 0) }
      queued = 0
      queued += 1 while to.recv_nonblock(1024, exception: false) != :wait_readable
      sent += 200 - queued
      expect(queue.drops(name)).to eq(sent)
      queue.unwatch(name, to)
      queue.unwatch(name, to)
      [from, to].each(&:close)
      queue.drops(name)
    end
    expect(totals).to eq([totals[0], sent])
    expect(totals[0]).to be > 100
  ensure
    queue.instance_variable_get(:@watched).delete(name)
    queue.instance_variable_get(:@closed).delete(name)
  end
end
