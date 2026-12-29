require 'socket'

module BlueHydra
  # Reads a classic device's name, version and features: pages it with an L2CAP
  # raw socket, asks over HCI for what the kernel does not ask itself, and
  # disconnects once every question is answered. The answers are not kept here:
  # btmon prints them, and the parser reads them from there.
  #
  # For a link it makes, the kernel reads the features, then their page 1 if both
  # sides have one, then the name (hci_conn_complete_evt, hci_remote_features_evt
  # and hci_remote_ext_features_evt in net/bluetooth/hci_event.c). It never reads
  # the version or a further page. It skips the name after an error to either
  # features read, and for a device whose link it has already reported.
  #
  # The channel is raw and has no PSM, so the link is all it takes: no SDP
  # channel, no security, no pairing.
  #
  # #receive runs on HciCommand's reader thread and records the answers; #read
  # runs on the discovery thread, which owns the sockets.
  class ClassicInfo
    # Seconds a device has to answer the page. Closing the socket of one that did
    # not makes the kernel cancel the page.
    CONNECT_TIMEOUT = 4

    # Seconds a connected device has to answer everything. Two real ones took 0.08.
    ANSWER_TIMEOUT = 2

    # Seconds to wait for the kernel's name request once nothing else is missing,
    # before sending our own. It comes right after the last features answer, and
    # no event says that the kernel will not send one.
    NAME_GRACE = 0.2

    SOL_L2CAP      = 6
    L2CAP_CONNINFO = 0x02
    ACL_LINK       = 0x01
    HANDLE_MASK    = HciCommand::HANDLE_MASK

    EVT_CONNECT_COMPLETE    = 0x03
    EVT_DISCONNECT_COMPLETE = 0x05
    EVT_NAME_COMPLETE       = 0x07
    EVT_FEATURES_COMPLETE   = 0x0b
    EVT_VERSION_COMPLETE    = 0x0c
    EVT_COMMAND_STATUS      = 0x0f
    EVT_PAGE_COMPLETE       = 0x23

    OP_DISCONNECT    = 0x0406
    OP_READ_NAME     = 0x0419
    OP_READ_FEATURES = 0x041b
    OP_READ_PAGE     = 0x041c
    OP_READ_VERSION  = HciCommand::OPCODE_READ_REMOTE_VERSION

    USER_ENDED_CONNECTION = 0x13

    # Bit 63 of the features: the device has extended features pages.
    EXTENDED_FEATURES = 0x80

    # Statuses that say the link was lost. Any other error is the device's answer:
    # it does not have what was asked for.
    LINK_LOST = [
      0x02, # Unknown Connection Identifier
      0x04, # Page Timeout
      0x08, # Connection Timeout
      0x13, 0x14, 0x15, 0x16, # ended by the remote side, or by ours
      0x22, # LMP Response Timeout
      0x3d  # MIC Failure
    ].freeze

    # What the kernel answers (bt_to_errno) when the device did not take the
    # link. Anything else means that our side could not page it.
    UNREACHABLE_ERRORS = [
      Errno::EHOSTDOWN, Errno::ETIMEDOUT, Errno::ECONNABORTED, Errno::ECONNREFUSED,
      Errno::ECONNRESET, Errno::ENOTCONN, Errno::EACCES, Errno::ENOSYS
    ].freeze

    # One device being read. +missing+ has the questions without an answer:
    # :version, :features, :name, and the number of a features page.
    class Request
      attr_reader :address, :missing, :refused
      attr_accessor :handle, :ours, :changed_at, :up_at, :name_sent, :lost, :repeated

      def initialize(address)
        @address = address
        @missing = [:features, :version, :name]
        @refused = []
        @ours    = true
      end

      def done?
        lost || (handle && missing.empty?)
      end
    end

    # == Parameters
    #   send_command  :: callable (opcode, params) that sends an HCI command
    #   local_address :: address of the adapter to page from
    def initialize(send_command:, local_address: BlueHydra::LOCAL_ADAPTER_ADDRESS)
      @send_command  = send_command
      @local_address = local_address
      @requests      = {}
      @mutex         = Mutex.new
      @wake          = BlueHydra::WakePipe.new
    end

    # Read one device. Returns
    #   :read        every question was answered, if only with "I have none"
    #   :lost        the link was lost first, or an answer never came
    #   :unreachable the device did not take the link
    #   :error       our side could not page it
    def read(address)
      request = Request.new(address)
      @mutex.synchronize { @requests[address] = request }
      sock    = open_socket
      started = now
      sock.bind(sockaddr(@local_address))
      adopt_link(request, sock) if connect(sock, address)
      outcome = wait_for_answers(request, sock, started)
      BlueHydra.logger.debug(format("classic info: %s %s in %.2fs, missing %p",
                                    address, outcome, now - started, request.missing))
      outcome
    rescue IOError, SystemCallError => e
      BlueHydra.logger.debug("classic info: #{address} failed: #{e.class}: #{e.message}")
      outcome_of(e)
    ensure
      @mutex.synchronize { @requests.delete(address) }
      hang_up(request) if request
      sock.close if sock && !sock.closed?
    end

    # One HCI event packet, from HciCommand's reader thread.
    def receive(packet)
      return if @requests.empty? || packet.bytesize < 7
      changed = @mutex.synchronize { record(packet.b) }
      @wake.ring if changed
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def wait_for_answers(request, sock, started)
      loop do
        @wake.clear
        wait = @mutex.synchronize do
          return :lost if request.lost
          return :read if request.done?
          ask_again(request)
          ask_name(request) if name_overdue?(request)
          time_left(request, started)
        end
        return request.handle ? :lost : :unreachable if wait <= 0

        ready, = IO.select([@wake.io, sock], nil, nil, wait)
        next unless ready&.include?(sock)
        errno = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
        next if errno.zero? && signalling?(sock)
        return :lost if request.handle
        return errno.zero? ? :unreachable : outcome_of(SystemCallError.new(nil, errno))
      end
    end

    # A raw socket is given a copy of each L2CAP signalling packet on its link
    # (l2cap_raw_recv), so a readable one need not have failed.
    def signalling?(sock)
      data = sock.recv_nonblock(1024, exception: false)
      data == :wait_readable || !data.to_s.empty?
    rescue SystemCallError
      false
    end

    def time_left(request, started)
      return started + CONNECT_TIMEOUT - now unless request.handle
      left = request.up_at + ANSWER_TIMEOUT - now
      left = [left, request.changed_at + NAME_GRACE - now].min.clamp(0.001, nil) if left.positive? && name_awaited?(request)
      left
    end

    def name_awaited?(request)
      request.handle && request.missing == [:name] && !request.name_sent
    end

    def name_overdue?(request)
      name_awaited?(request) && now >= request.changed_at + NAME_GRACE
    end

    def outcome_of(error)
      UNREACHABLE_ERRORS.any? { |klass| error.is_a?(klass) } ? :unreachable : :error
    end

    # Whether the link was already up, in which case connect finishes at once and
    # neither a Connect Complete nor the kernel's own reads will follow.
    def connect(sock, address)
      sock.connect_nonblock(sockaddr(address))
      true
    rescue IO::WaitWritable
      false
    end

    def adopt_link(request, sock)
      handle = sock.getsockopt(SOL_L2CAP, L2CAP_CONNINFO).data.unpack1("S") & HANDLE_MASK
      @mutex.synchronize do
        next if request.handle
        request.ours = false
        link_up(request, handle)
        send_command(OP_READ_FEATURES, [handle].pack("v"))
        ask_name(request)
      end
    end

    # A link that others were using before us stays up.
    def hang_up(request)
      return unless request.handle && request.ours && !request.lost
      send_command(OP_DISCONNECT, [request.handle, USER_ENDED_CONNECTION].pack("vC"))
    end

    def link_up(request, handle)
      request.handle = handle
      request.up_at  = request.changed_at = now
      ask_version(request)
    end

    def ask_version(request)
      send_command(OP_READ_VERSION, [request.handle].pack("v"))
    end

    def ask_page(request, page)
      send_command(OP_READ_PAGE, [request.handle, page].pack("vC"))
    end

    def ask_name(request)
      request.name_sent = true
      send_command(OP_READ_NAME, Mgmt.pack_address(request.address) + [0x02, 0, 0].pack("CCv"))
    end

    # A controller may refuse a read while another one is under way. Those are
    # sent once more when nothing else is outstanding.
    def ask_again(request)
      return if request.refused.empty? || request.repeated || !(request.missing - request.refused).empty?
      request.repeated = true
      request.refused.each { |question| question == :version ? ask_version(request) : ask_page(request, question) }
      request.refused.clear
    end

    def send_command(opcode, params)
      @send_command.call(opcode, params)
    end

    # Take note of one event. Returns whether it changed anything.
    def record(packet)
      status = packet.getbyte(3)
      case packet.getbyte(1)
      when EVT_CONNECT_COMPLETE
        return false unless status.zero? && packet.getbyte(12) == ACL_LINK
        request = @requests[address_at(packet, 6)]
        return false if request.nil? || request.handle
        link_up(request, handle_of(packet))
      when EVT_COMMAND_STATUS
        return record_command_status(status, packet[5, 2].unpack1("v"))
      when EVT_NAME_COMPLETE
        request = @requests[address_at(packet, 4)]
        return false unless request&.handle
        # The kernel asks for the name last. A page 1 it has not asked for by then
        # is one that our controller cannot read.
        request.missing.delete(1) if request.ours && status.zero?
        answered(request, :name, status)
      else
        request = @requests.each_value.find { |r| r.handle && r.handle == handle_of(packet) }
        return false unless request
        return record_answer(request, status, packet)
      end
      true
    end

    def record_answer(request, status, packet)
      case packet.getbyte(1)
      when EVT_DISCONNECT_COMPLETE
        return false unless status.zero?
        request.lost = true
      when EVT_VERSION_COMPLETE
        answered(request, :version, status)
      when EVT_FEATURES_COMPLETE
        if status.zero? && request.missing.include?(:features) && packet.getbyte(13).to_i & EXTENDED_FEATURES != 0
          request.missing << 1
          ask_page(request, 1) unless request.ours
        end
        answered(request, :features, status)
      when EVT_PAGE_COMPLETE
        page, last = packet.getbyte(6), packet.getbyte(7).to_i
        if status.zero?
          if request.missing.include?(page) && page < last
            request.missing << page + 1
            ask_page(request, page + 1)
          end
          answered(request, page, status)
        else
          # The page number of a failed read means nothing.
          request.missing.grep(Integer).each { |asked| answered(request, asked, status) }
        end
      else
        return false
      end
      true
    end

    # Command Status names neither the device nor the page.
    def record_command_status(status, opcode)
      reading = @requests.each_value.select(&:handle)
      case opcode
      when OP_READ_NAME
        reading.each { |request| request.name_sent = true } if status.zero?
      when OP_READ_VERSION, OP_READ_PAGE
        return false if status.zero?
        reading.each do |request|
          question = opcode == OP_READ_VERSION ? :version : request.missing.grep(Integer).last
          request.refused << question if request.missing.include?(question) && !request.refused.include?(question)
        end
      else
        return false
      end
      reading.any?
    end

    def answered(request, question, status)
      request.changed_at = now
      request.lost = true if LINK_LOST.include?(status)
      request.missing.delete(question)
      request.refused.delete(question)
    end

    def handle_of(packet)
      packet[4, 2].unpack1("v") & HANDLE_MASK
    end

    def address_at(packet, offset)
      packet[offset, 6].bytes.reverse.map { |byte| "%02X" % byte }.join(":")
    end

    # Extracted so unit tests can inject a fake socket.
    def open_socket
      Socket.new(Mgmt::AF_BLUETOOTH, Socket::SOCK_RAW, L2Ping::BTPROTO_L2CAP)
    end

    # struct sockaddr_l2, without a PSM or CID.
    def sockaddr(address)
      [Mgmt::AF_BLUETOOTH, 0, Mgmt.pack_address(address), 0, L2Ping::ADDR_TYPE_BREDR].pack("S!S!a6S!C")
    end
  end
end
