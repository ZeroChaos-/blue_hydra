# A controller the kernel sees as new (Z, created on /dev/vhci) whose HCI
# traffic is forwarded to and from a spare btvirt controller (B) taken over
# with an HCI user channel. btvirt derives every address from the index
# (emulator/btdev.c get_bdaddr), so it cannot emulate a controller with no
# address, or one that comes back under another index with the same address;
# the proxy rewrites Read BD_ADDR to give Z whatever address it is told, and
# #reopen re-registers Z over the same B. B must sit in the same btvirt
# process as the peers, or nothing it sends reaches them.
#
# Needs CAP_NET_ADMIN (the user channel) and /dev/vhci. Requires nothing from
# blue_hydra, so ci/vhci/proxy.rb can use it on its own.
require "socket"

class VhciProxy
  AF_BLUETOOTH        = 31
  BTPROTO_HCI         = 1
  HCI_DEV_NONE        = 0xffff
  HCI_CHANNEL_USER    = 1
  HCI_CHANNEL_CONTROL = 3

  H4_COMMAND = 0x01
  H4_EVENT   = 0x04
  H4_VENDOR  = 0xff

  EV_CONN_COMPLETE    = 0x03
  EV_DISCONN_COMPLETE = 0x05
  EV_CMD_COMPLETE     = 0x0e
  EV_CMD_STATUS       = 0x0f
  EV_LE_META          = 0x3e
  LE_CONN_COMPLETE_SUBEVENTS = [0x01, 0x0a, 0x29].freeze

  OP_DISCONNECT              = 0x0406
  OP_RESET                   = 0x0c03
  OP_READ_LOCAL_FEATURES     = 0x1003
  OP_READ_LOCAL_EXT_FEATURES = 0x1004
  OP_READ_BD_ADDR            = 0x1009
  OP_LE_CREATE_CONN          = 0x200d
  OP_LE_CREATE_CONN_CANCEL   = 0x200e
  OP_LE_EXT_CREATE_CONN      = 0x2043

  LE_ENHANCED_CONN_COMPLETE = 0x0a
  UNKNOWN_CONNECTION_ID     = 0x02

  MGMT_EV_CMD_COMPLETE        = 0x0001
  MGMT_EV_CMD_STATUS          = 0x0002
  MGMT_OP_READ_CONTROLLER_INFO = 0x0004
  MGMT_OP_SET_POWERED         = 0x0005
  MGMT_STATUS_SUCCESS         = 0x00

  # LMP features byte 4: lmp_bredr_capable keys on this bit alone.
  LMP_NO_BREDR = 0x20

  NO_ADDRESS = "00:00:00:00:00:00".freeze
  READ_SIZE  = 4096

  attr_reader :backend, :address, :index, :dummy_index

  # While true an LE connect started on Z stays pending until it is cancelled,
  # as with a peer that advertises and then does not answer.
  attr_accessor :silent_peers

  # While true an LE link that has come up is reported only when the host
  # cancels the connect, whose cancel is then refused, as with a device that
  # answers at the last moment. late_links has each one's handle, when it was
  # reported and when the host disconnected it.
  attr_accessor :late_connects
  attr_reader :late_links, :le_connects

  def initialize(backend, address: NO_ADDRESS, le_only: false)
    @backend = backend
    @address = address.upcase
    @le_only = le_only
    @handles = []
    @late_links = []
    @le_connects = 0
    @index = nil
    @dummy = nil
    @dummy_index = nil
  end

  # Take B, create Z and wait until it has finished setup. Returns self.
  def start(ready_timeout: 15)
    take_backend
    create_proxy_controller
    wait_ready(ready_timeout)
    self
  end

  # Remove Z and register it again over the same B, which the new Z's init
  # resets. With occupy_old_index a dummy vhci controller takes Z's old index
  # first (it never finishes setup, so mgmt answers INVALID_INDEX there), and
  # Z comes back under another one. The dummy is kept until #release_dummy or
  # #stop. Returns Z's new index.
  def reopen(occupy_old_index: true, ready_timeout: 15, occupy_timeout: 10)
    old = @index
    stop_forwarding
    @vhci.close
    @vhci = nil
    quiesce_backend
    occupy(old, occupy_timeout) if occupy_old_index
    create_proxy_controller
    wait_ready(ready_timeout)
    @index
  end

  def release_dummy
    @dummy&.close
    @dummy = nil
    @dummy_index = nil
  end

  # Remove Z, drop B's links and give B back to mgmt (closing the user
  # channel re-adds it, powered off).
  def stop
    stop_forwarding
    @vhci&.close
    @vhci = nil
    quiesce_backend if @user
    @user&.close
    @user = nil
    release_dummy
  end

  private

  def take_backend
    mgmt_command(MGMT_OP_SET_POWERED, @backend, "\x00".b)
    deadline = monotonic + 5
    begin
      sock = Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_HCI)
      sock.bind([AF_BLUETOOTH, @backend, HCI_CHANNEL_USER].pack("S!S!S!"))
      @user = sock
    rescue Errno::EBUSY
      sock&.close
      raise if monotonic > deadline
      sleep 0.2
      retry
    rescue StandardError
      sock&.close
      raise
    end
  end

  # The reply to the create request is queued at the head of the readq
  # (__vhci_create_device), ahead of the setup's first command.
  def create_proxy_controller
    vhci = File.open("/dev/vhci", File::RDWR | File::BINARY)
    vhci.syswrite([H4_VENDOR, 0x00].pack("CC"))
    _type, _opcode, @index = vhci.sysread(4).unpack("CCv")
    @vhci = vhci
    start_forwarding
  end

  def occupy(wanted, timeout)
    release_dummy
    deadline = monotonic + timeout
    loop do
      vhci = File.open("/dev/vhci", File::RDWR | File::BINARY)
      vhci.syswrite([H4_VENDOR, 0x00].pack("CC"))
      _type, _opcode, got = vhci.sysread(4).unpack("CCv")
      if got == wanted
        @dummy = vhci
        @dummy_index = got
        return got
      end
      vhci.close
      raise "a dummy controller could not take hci#{wanted} within #{timeout}s (got hci#{got})" if monotonic > deadline
      sleep 0.2
    end
  end

  def wait_ready(timeout)
    deadline = monotonic + timeout
    until mgmt_command(MGMT_OP_READ_CONTROLLER_INFO, @index) == MGMT_STATUS_SUCCESS
      raise "hci#{@index} did not finish setup within #{timeout}s" if monotonic > deadline
      sleep 0.2
    end
  end

  def start_forwarding
    @wake_r, @wake_w = IO.pipe
    @forwarder = Thread.new { forward }
    @forwarder.report_on_exception = false
  end

  def stop_forwarding
    return unless @forwarder
    @wake_w.write("x") rescue nil
    @forwarder.join(5)
    @forwarder.kill if @forwarder.alive?
    @forwarder = nil
    [@wake_r, @wake_w].each { |io| io.close unless io.closed? }
  end

  # vhci and the user channel both carry one H4 packet per read and write,
  # type byte first.
  def forward
    loop do
      ready, = IO.select([@vhci, @user, @wake_r])
      return if ready.include?(@wake_r)
      if ready.include?(@vhci)
        packet = @vhci.sysread(READ_SIZE)
        @handles.clear if command?(packet, OP_RESET)
        watch_connects(packet)
        @user.syswrite(packet) unless @silent_peers && hold_connect(packet)
      end
      if ready.include?(@user)
        packet = @user.sysread(READ_SIZE)
        track_links(packet)
        @late_connects && le_link_up?(packet) ? @held_link = packet : to_host(rewrite(packet))
      end
    end
  rescue IOError, SystemCallError => e
    warn "#{self.class}: hci#{@index} stopped answering: #{e.class} #{e.message}"
  end

  # ENXIO is a controller the host has powered off, whose events are lost.
  def to_host(packet)
    @vhci.syswrite(packet)
  rescue Errno::ENODEV, Errno::EINVAL, Errno::ENXIO
    nil
  end

  def watch_connects(packet)
    if command?(packet, OP_LE_CREATE_CONN) || command?(packet, OP_LE_EXT_CREATE_CONN)
      @le_connects += 1
    elsif command?(packet, OP_LE_CREATE_CONN_CANCEL) && @held_link
      @late_links << { handle: handle_at(@held_link, 5), reported: monotonic }
      to_host(@held_link)
      @held_link = nil
    elsif command?(packet, OP_DISCONNECT)
      link = @late_links.reverse.find { |late| late[:handle] == handle_at(packet, 4) }
      link[:disconnected] ||= monotonic if link
    end
  end

  def le_link_up?(packet)
    packet.getbyte(0) == H4_EVENT && packet.getbyte(1) == EV_LE_META &&
      LE_CONN_COMPLETE_SUBEVENTS.include?(packet.getbyte(3)) && packet.getbyte(4) == 0
  end

  # Answer a connect command, or its cancel, in B's place.
  def hold_connect(packet)
    if (opcode = [OP_LE_CREATE_CONN, OP_LE_EXT_CREATE_CONN].find { |op| command?(packet, op) })
      event(EV_CMD_STATUS, [0, 1, opcode].pack("CCv"))
    elsif command?(packet, OP_LE_CREATE_CONN_CANCEL)
      event(EV_CMD_COMPLETE, [1, OP_LE_CREATE_CONN_CANCEL, 0].pack("CvC"))
      event(EV_LE_META, [LE_ENHANCED_CONN_COMPLETE, UNKNOWN_CONNECTION_ID].pack("CC") + "\x00".b * 29)
    end
  end

  def event(code, params)
    @vhci.syswrite([H4_EVENT, code, params.bytesize].pack("CCC") + params)
  end

  def command?(packet, opcode)
    packet.getbyte(0) == H4_COMMAND && packet.byteslice(1, 2).unpack1("v") == opcode
  end

  def rewrite(packet)
    return packet unless packet.getbyte(0) == H4_EVENT && packet.getbyte(1) == EV_CMD_COMPLETE
    opcode = packet.byteslice(4, 2).unpack1("v")
    status = packet.getbyte(6)
    return packet unless status == 0
    packet = packet.dup
    case opcode
    when OP_READ_BD_ADDR
      packet[7, 6] = [@address.delete(":")].pack("H*").reverse
    when OP_READ_LOCAL_FEATURES
      packet.setbyte(11, packet.getbyte(11) | LMP_NO_BREDR) if @le_only
    when OP_READ_LOCAL_EXT_FEATURES
      packet.setbyte(13, packet.getbyte(13) | LMP_NO_BREDR) if @le_only && packet.getbyte(7) == 0
    end
    packet
  end

  def track_links(packet)
    return unless packet.getbyte(0) == H4_EVENT
    case packet.getbyte(1)
    when EV_CONN_COMPLETE
      @handles << handle_at(packet, 4) if packet.getbyte(3) == 0
    when EV_LE_META
      @handles << handle_at(packet, 5) if le_link_up?(packet)
    when EV_DISCONN_COMPLETE
      @handles.delete(handle_at(packet, 4)) if packet.getbyte(3) == 0
    end
  end

  def handle_at(packet, offset)
    packet.byteslice(offset, 2).unpack1("v") & 0x0fff
  end

  # btdev's HCI_Reset frees both ends of every link without telling the peer
  # (btdev_reset -> conn_remove), and btvirt has no supervision timeout, so a
  # peer would keep its side for good. Disconnect them first, as a real peer's
  # supervision timeout would.
  def quiesce_backend
    unless @handles.empty?
      @handles.uniq.each { |handle| send_backend(OP_DISCONNECT, [handle, 0x13].pack("vC")) }
      read_backend(3) { |packet| track_links(packet); @handles.empty? }
      @handles.clear
    end
    send_backend(OP_RESET)
    read_backend(3) do |packet|
      packet.getbyte(1) == EV_CMD_COMPLETE && packet.byteslice(4, 2).unpack1("v") == OP_RESET
    end
  rescue IOError, SystemCallError
    nil
  end

  def send_backend(opcode, params = "".b)
    @user.syswrite([H4_COMMAND, opcode, params.bytesize].pack("CvC") + params)
  end

  def read_backend(timeout)
    deadline = monotonic + timeout
    loop do
      remaining = deadline - monotonic
      return false if remaining <= 0
      ready, = IO.select([@user], nil, nil, remaining)
      next unless ready
      packet = @user.sysread(READ_SIZE)
      return true if packet.getbyte(0) == H4_EVENT && yield(packet)
    end
  end

  def mgmt_command(opcode, index, params = "".b, timeout: 3)
    sock = Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_HCI)
    sock.bind([AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_CONTROL].pack("S!S!S!"))
    sock.syswrite([opcode, index, params.bytesize].pack("vvv") + params)
    deadline = monotonic + timeout
    loop do
      remaining = deadline - monotonic
      return nil if remaining <= 0
      ready, = IO.select([sock], nil, nil, remaining)
      next unless ready
      event, from, _len = (data = sock.sysread(READ_SIZE)).unpack("vvv")
      next unless [MGMT_EV_CMD_COMPLETE, MGMT_EV_CMD_STATUS].include?(event) && from == index
      replied_to, status = data.byteslice(6, 3).unpack("vC")
      return status if replied_to == opcode
    end
  ensure
    sock&.close
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
