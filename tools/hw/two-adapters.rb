# Can one adapter listen while the one beside it connects?
#
#   two-adapters.rb OUT LISTENER CONNECTOR [PART...]    (default: compare le inquiry page)
#
# compare   both scan passively at once: do they hear the same devices?
# le        advertisements the listener hears while the connector is idle, waits
#           for an LE device, or pages a classic one that nobody has, which keeps
#           it transmitting
# inquiry   answers to the listener's inquiries, connector idle or paging
# page      time the connector takes to reach the classic devices found, with
#           the listener idle, scanning or inquiring
#
# Everything goes through raw HCI sockets. The states alternate in random order,
# since what is on the air changes by the minute.
require_relative "lib"
require "set"

out, listener, connector, *parts = ARGV
abort "two-adapters: name two adapters" unless connector
parts = %w[compare le inquiry page] if parts.empty?
NOBODY = "02:00:5E:00:00:77"

Hw.setup(out, tag: "two")

# One adapter on a raw HCI socket. Its thread keeps every event.
class Adapter
  attr_reader :name

  def initialize(name)
    @name = name
    # A power on can be answered and ignored (Mgmt#power_on).
    3.times { Hw.power(true, on: name) unless Hw.settings(on: name).include?("powered") }
    @sock = Socket.new(Hw::AF_BLUETOOTH, Socket::SOCK_RAW, 1)
    @sock.bind([Hw::AF_BLUETOOTH, Integer(name.delete_prefix("hci")), 0].pack("S!S!S!"))
    @sock.setsockopt(0, 2, [1 << 4, 0xffffffff, 0xffffffff, 0].pack("VVVv") + "\0\0")
    @sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUFFORCE, 4 << 20)
    @lock, @more, @events = Mutex.new, ConditionVariable.new, []
    @thread = Thread.new do
      loop do
        data = @sock.recv(1024).b
        @lock.synchronize { @events << [Hw.mono, data]; @more.broadcast }
      end
    rescue IOError
      nil
    end
    # The kernel scans with the extended commands where there are any, and a
    # controller refuses the others after that.
    @extended = Hw.info(on: name)[/version (\d+)/, 1].to_i >= 9
  end

  def close
    @thread.kill
    @sock.close
    Hw.power(false, on: @name)
  end

  def send(ogf, ocf, params = "".b)
    @sock.send([1, (ogf << 10) | ocf, params.bytesize].pack("CvC") + params, 0)
  end

  def command(ogf, ocf, params = "".b)
    from = Hw.mono
    send(ogf, ocf, params)
    wait(from, 3) { |e| [0x0e, 0x0f].include?(e.getbyte(1)) && e[e.getbyte(1) == 0x0e ? 4 : 5, 2].unpack1("v") == (ogf << 10) | ocf }
  end

  def since(from)
    @lock.synchronize { @events.select { |at, _| at >= from } }
  end

  def wait(from, seconds)
    deadline = Hw.mono + seconds
    @lock.synchronize do
      loop do
        found = @events.reverse_each.take_while { |at, _| at >= from }.reverse.find { |_, e| yield e }
        return found if found
        left = deadline - Hw.mono
        return if left <= 0
        @more.wait(@lock, left)
      end
    end
  end

  def scan(on, active: true)
    type = active ? 1 : 0
    if @extended
      command(8, 0x41, [0, 0, 1, type, 0x24, 0x24].pack("CCCCvv")) if on
      command(8, 0x42, [on ? 1 : 0, 0, 0, 0].pack("CCvv"))
    else
      command(8, 0x0b, [type, 0x24, 0x24, 0, 0].pack("CvvCC")) if on
      command(8, 0x0c, [on ? 1 : 0, 0].pack("CC"))
    end
  end

  # [address, RSSI] of each report since +from+
  def heard(from)
    since(from).filter_map do |_, e|
      next unless e.getbyte(1) == 0x3e
      case e.getbyte(3)
      when 0x02 then [Adapter.address(e[7, 6]), e[-1].unpack1("c")]
      when 0x0d then [Adapter.address(e[8, 6]), e[18].unpack1("c")]
      end
    end
  end

  def initiate(on)
    return command(8, 0x0e) unless on
    peer = Adapter.packed("C2:00:5E:00:00:77")
    if @extended
      command(8, 0x43, [0, 0, 1].pack("CCC") + peer + [1, 0x60, 0x60, 0x18, 0x28, 0, 0x2a, 0, 0].pack("Cv8"))
    else
      command(8, 0x0d, [0x60, 0x60, 0, 1].pack("vvCC") + peer + [0, 0x18, 0x28, 0, 0x2a, 0, 0].pack("Cv6"))
    end
  end

  def page(address)
    send(1, 0x05, Adapter.packed(address) + [0xcc18, 2, 0, 0, 1].pack("vCCvC"))
  end

  def stop_page(address)
    from = Hw.mono
    send(1, 0x08, Adapter.packed(address))
    wait(from, 2) { |e| e.getbyte(1) == 0x03 }
  end

  # Seconds until the device took the link, or nil.
  def reach(address)
    from = Hw.mono
    page(address)
    at, event = wait(from, 7) { |e| e.getbyte(1) == 0x03 && Adapter.address(e[6, 6]) == address }
    return if event.nil? || event.getbyte(3) != 0
    mark = Hw.mono
    send(1, 0x06, event[4, 2] + "\x13".b)
    wait(mark, 3) { |e| e.getbyte(1) == 0x05 }
    at - from
  end

  def inquire(on, units = 4)
    on ? command(1, 0x01, [0x33, 0x8b, 0x9e, units, 0].pack("C5")) : command(1, 0x02)
  end

  # {address => [RSSI]} of the inquiry answers since +from+
  def answers(from)
    since(from).each_with_object(Hash.new { |h, k| h[k] = [] }) do |(_, e), all|
      case e.getbyte(1)
      when 0x2f, 0x22
        e.getbyte(3).times { |n| all[Adapter.address(e[4 + n * 14, 6])] << e[17 + n * 14].unpack1("c") if e.bytesize > 17 + n * 14 }
      when 0x02
        all[Adapter.address(e[4, 6])] << 0
      end
    end
  end

  def self.packed(address) = address.split(":").reverse.map { |b| b.hex }.pack("C6")
  def self.address(bytes) = bytes.bytes.reverse.map { |b| "%02X" % b }.join(":")
end

def median(list) = list.empty? ? nil : list.sort[list.size / 2]
def mean(list) = list.empty? ? 0 : list.sum.to_f / list.size

# Keep +adapter+ paging an address that nobody has while the block runs.
def paging(adapter)
  busy = true
  pager = Thread.new do
    while busy
      from = Hw.mono
      adapter.page(NOBODY)
      adapter.wait(from, 7) { |e| e.getbyte(1) == 0x03 } while busy && Hw.mono - from < 5
    end
  end
  sleep 0.3
  yield
ensure
  busy = false
  adapter.stop_page(NOBODY)
  pager.kill.join
  sleep 0.2
end

def during(adapter, state)
  case state
  when :idle   then yield
  when :paging then paging(adapter) { yield }
  when :waiting
    adapter.initiate(true)
    sleep 0.3
    yield.tap { adapter.initiate(false); sleep 0.2 }
  end
end

def states(rounds, list)
  rounds.times { |n| list.shuffle.each { |state| yield state, n } }
end

ears = hands = nil
begin
  ears, hands = Adapter.new(listener), Adapter.new(connector)

  if parts.include?("compare")
    [ears, hands].each { |a| a.scan(true, active: false) }
    from = Hw.mono
    sleep 20
    both = [ears, hands].map { |a| a.heard(from).group_by(&:first).transform_values { |r| r.map(&:last) } }
    [ears, hands].each { |a| a.scan(false) }
    shared = both[0].keys & both[1].keys
    gaps = shared.select { |a| both.all? { |b| b[a].size >= 5 } }.map { |a| mean(both[1][a]) - mean(both[0][a]) }
    Hw.log(format("compare: %s heard %d devices in %d reports, %s %d in %d, both %d; %s hears the shared ones %+.1f dB (median of %d)",
                  listener, both[0].size, both[0].values.sum(&:size), connector, both[1].size, both[1].values.sum(&:size),
                  shared.size, connector, median(gaps) || 0, gaps.size))
  end

  if parts.include?("le")
    counts = Hash.new { |h, k| h[k] = [] }
    states(8, %i[idle waiting paging]) do |state|
      during(hands, state) do
        ears.scan(true)
        from = Hw.mono
        sleep 2.5
        got = ears.heard(from)
        counts[state] << [got.size, got.map(&:first).uniq.size]
        ears.scan(false)
      end
    end
    base = mean(counts[:idle].map(&:first))
    counts.sort.each do |state, list|
      Hw.log(format("le: connector %-7s %5.0f reports in 2.5 s (%3.0f%% of idle), %4.1f devices, each %s", state,
                    mean(list.map(&:first)), 100 * mean(list.map(&:first)) / base, mean(list.map(&:last)), list.map(&:first)))
    end
  end

  if parts.include?("inquiry")
    counts = Hash.new { |h, k| h[k] = [] }
    states(5, %i[idle paging]) do |state|
      during(hands, state) do
        from = Hw.mono
        ears.inquire(true)
        ears.wait(from, 8) { |e| e.getbyte(1) == 0x01 }
        counts[state] << ears.answers(from)
      end
    end
    counts.sort.each do |state, list|
      Hw.log(format("inquiry: connector %-6s %.1f devices, %.1f answers each time, %d devices in all", state,
                    mean(list.map(&:size)), mean(list.map { |a| a.values.sum(&:size) }), list.flat_map(&:keys).uniq.size))
    end
  end

  if parts.include?("page")
    known = ENV["BH_HW_TARGETS"].to_s.upcase.scan(Hw::ADDR_RE)
    from = Hw.mono
    hands.inquire(true, 6)
    hands.wait(from, 10) { |e| e.getbyte(1) == 0x01 }
    targets = hands.answers(from).sort_by { |_, r| -r.max }.map(&:first).union(known).first(4)
    times = Hash.new { |h, k| h[k] = [] }
    states(6, %i[idle scanning inquiring]) do |state|
      ears.scan(true) if state == :scanning
      ears.inquire(true, 48) if state == :inquiring
      targets.each { |t| times[state] << hands.reach(t); sleep rand(0.05..0.3) }
      ears.scan(false) if state == :scanning
      ears.inquire(false) if state == :inquiring
    end
    times.sort.each do |state, list|
      ok = list.compact
      Hw.log(format("page: listener %-9s reached %d of %d, median %.2f s, mean %.2f s", state, ok.size, list.size, median(ok) || 0, mean(ok)))
    end
  end
ensure
  [ears, hands].compact.each(&:close)
  Hw.finish
end
