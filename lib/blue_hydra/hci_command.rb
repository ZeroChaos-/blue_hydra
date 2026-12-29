require 'socket'
require 'thread'

module BlueHydra
  # Dedicated raw-HCI client whose sole job is to systematically read the remote
  # version of LE connections.
  #
  # The kernel mgmt auto-connect path (BlueHydra::Mgmt Add Device) interrogates
  # LE *features* but never issues Read Remote Version Information for LE links -
  # only classic ACLs are auto-interrogated by the kernel. As a result LE
  # devices never get an LMP version and show "BTLE" instead of "LEx.x". mgmt
  # has no "read remote version" primitive, so we reach past it with a raw HCI
  # command socket.
  #
  # A single dedicated reader thread owns a raw HCI socket (HCI_CHANNEL_RAW) for
  # the life of the process. It watches for LE (Enhanced) Connection Complete
  # events and, the instant it sees a new connection handle, issues Read Remote
  # Version Information for that handle, unless ConnectTracker says that the
  # device's last answer is recent enough - reaching the controller inside the
  # brief window the kernel holds the link open for its own feature read. The
  # version itself is not read here: the resulting Read Remote Version Complete
  # is captured by the existing btmon -> parser pipeline (LMP version -> VERS
  # column), exactly like the classic version reads. This class only notes that
  # it arrived, for LeConnect to end its hold on the link (#await_version) and
  # for ConnectTracker, which starts the device's info_scan_rate wait with it.
  #
  # The socket is opened lazily by the reader thread and transparently reopened
  # if it is ever closed/errors, mirroring how BlueHydra::Mgmt manages its
  # control socket. Sending is fire-and-forget - we never block waiting on a
  # reply, to stay as close to real time as possible.
  class HciCommand
    # socket constants (AF_BLUETOOTH is not exposed as a Socket:: const). The raw
    # channel (0) binds to a specific controller index and, unlike the control
    # channel, both receives HCI events and lets us inject HCI commands.
    AF_BLUETOOTH    = 31
    BTPROTO_HCI     = 1
    HCI_CHANNEL_RAW = 0

    # setsockopt to install the receive filter (struct hci_filter):
    #   __u32 type_mask; __u32 event_mask[2]; __u16 opcode;
    SOL_HCI       = 0
    HCI_FILTER    = 2
    HCI_EVENT_PKT = 0x04   # packet type byte prefixed on received event packets
    HCI_COMMAND_PKT = 0x01 # packet type byte we prefix on commands we send

    # HCI event codes + LE meta subevents we care about
    EVT_DISCONNECT_COMPLETE        = 0x05
    EVT_REMOTE_VERSION_COMPLETE    = 0x0c
    EVT_LE_META                    = 0x3e
    SUB_LE_CONNECTION_COMPLETE     = 0x01
    SUB_LE_ENH_CONNECTION_COMPLETE = 0x0a
    SUB_LE_ADVERTISING_REPORT      = 0x02
    SUB_LE_EXT_ADVERTISING_REPORT  = 0x0d

    # Refuses advertising reports, which HCI_FILTER cannot tell from other LE
    # events: in a crowd they filled the queue, and connection events, one per
    # link and never repeated, were dropped with them.
    ADVERTISING_FILTER = [
      [SocketQueue::LOAD_HALF, 0, 0, 0], # packet type, event code
      [SocketQueue::JUMP_EQ,   0, 4, HCI_EVENT_PKT << 8 | EVT_LE_META],
      [SocketQueue::LOAD_BYTE, 0, 0, 3], # subevent
      [SocketQueue::JUMP_EQ,   1, 0, SUB_LE_ADVERTISING_REPORT],
      [SocketQueue::JUMP_EQ,   0, 1, SUB_LE_EXT_ADVERTISING_REPORT],
      SocketQueue::REFUSE,
      SocketQueue::ACCEPT
    ].freeze

    # Read Remote Version Information: OGF 0x01 (Link Control), OCF 0x001D.
    # Wire opcode is (OGF << 10) | OCF = 0x041D. Its one parameter is the 2-byte
    # connection handle (12 significant bits).
    OPCODE_READ_REMOTE_VERSION = 0x041D
    HANDLE_MASK                = 0x0fff

    # Statuses of a read that say the link was lost. Any other error is the
    # device's answer: it does not have what was asked for.
    LINK_LOST = [
      0x02, # Unknown Connection Identifier
      0x04, # Page Timeout
      0x08, # Connection Timeout
      0x13, 0x14, 0x15, 0x16, # ended by the remote side, or by ours
      0x22, # LMP Response Timeout
      0x3d, # MIC Failure
      0x3e  # Connection Failed to be Established
    ].freeze

    # Seconds between tries to (re)open the socket. controller_restored ends the
    # wait early; the timer is for an open that fails for any other reason. A
    # failed open is logged once per outage; see note_socket_open_failed.
    REOPEN_BACKOFF = 2.0

    # Bound (seconds) on waiting for the reader thread to end in #close.
    CLOSE_JOIN_TIMEOUT = 2

    # == Parameters
    #   hci_index :: controller index (the N in hciN), e.g. 0 for hci0, or a
    #                callable returning it, read at every (re)open so the
    #                socket follows a controller that came back under another
    #                index (Mgmt#index)
    #   listener  :: callable given every packet, on the reader thread
    #   socket    :: optional pre-opened socket, primarily for testing
    def initialize(hci_index, listener: nil, socket: nil)
      @index_source  = hci_index.respond_to?(:call) ? hci_index : -> { hci_index }
      @listener      = listener
      @sock          = socket
      @io_mutex      = Mutex.new
      @running       = false
      @reader_thread = nil
      # Shutdown intent; see #stopping!.
      @stopping      = false
      # Failed opens in the current outage, and the monotonic time of the
      # first one. The reader thread owns them.
      @open_failures      = 0
      @open_failing_since = nil
      @wake = BlueHydra::WakePipe.new
      # LE links up now, handle => [address, version read finished or not due].
      # Written by the reader thread, read by await_version callers.
      @links       = {}
      @links_mutex = Mutex.new
      @links_cv    = ConditionVariable.new
    end

    # Declare that we are shutting down: stop issuing version reads.
    #
    # Same reasoning as BlueHydra::Mgmt#stopping!. This reader thread issues a
    # Read Remote Version of its own accord on every LE Connection Complete, and
    # it stays alive until #close, which Runner#stop calls after the shutdown
    # reset. Connections can still complete in that window - the kernel
    # auto-connect list is populated right up to the power-off - so without this
    # we send a command to a controller we are powering down, and log a version
    # read for a device we will not record.
    def stopping!
      @stopping = true
    end

    # Launch the dedicated reader thread. The socket itself is opened (and
    # reopened on error) inside the reader loop, so a controller that is not yet
    # ready never blocks or crashes the caller - the loop just retries.
    def start
      @io_mutex.synchronize do
        unless @reader_thread && @reader_thread.alive?
          @running       = true
          @reader_thread = Thread.new { reader_loop }
        end
      end
    end

    # Stop the reader thread and close the socket.
    def close
      @running = false
      @wake.ring
      thread = @reader_thread
      thread.join(CLOSE_JOIN_TIMEOUT) if thread && thread != Thread.current
      @reader_thread = nil
      close_socket
    end

    # The controller is back: open the socket now rather than at the next try.
    def controller_restored
      @wake.ring
    end

    # Block until the version read on +address+'s LE link has finished or the
    # link is gone, at most +timeout+ seconds. Returns whether it finished. The
    # caller may be ahead of the reader thread, so a link not seen yet is waited
    # for. A link the controller reports under another address (a resolved
    # private one) runs into the timeout.
    def await_version(address, timeout)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      seen = false
      @links_mutex.synchronize do
        loop do
          _address, finished = @links.each_value.find { |link| link.first == address }
          return true if finished
          return false if seen && finished.nil?
          seen = !finished.nil?
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if remaining <= 0
          @links_cv.wait(@links_mutex, remaining)
        end
      end
    end

    # Issue Read Remote Version Information for a connection handle. Fire and
    # forget - the completion arrives asynchronously as an HCI event that btmon
    # captures and the parser turns into lmp_version.
    def read_remote_version(handle)
      send_command(OPCODE_READ_REMOTE_VERSION, [handle & HANDLE_MASK].pack("S<"))
    end

    def send_command(opcode, params = "")
      sock = @sock
      raise IOError, "hci raw socket not open" if sock.nil? || sock.closed?
      sock.send(self.class.encode_command(opcode, params), 0)
    rescue IOError, SystemCallError => e
      # fire-and-forget: a send failure just means we missed this one read; the
      # reader loop will reopen the socket on its own next error/select pass.
      BlueHydra.logger.warn(format("hci: failed to send command 0x%04x on %s: %s", opcode, device, e.message))
    end

    # hciN device name for this controller index.
    def device
      "hci#{index}"
    end

    def index
      @index_source.call
    end

    # Encode a raw HCI command packet: packet-type byte + opcode(__le16) +
    # parameter length(__u8) + parameters.
    def self.encode_command(opcode, params = "")
      [HCI_COMMAND_PKT, opcode, params.bytesize].pack("CS<C") + params.b
    end

    # Parse an LE connection handle out of a raw HCI event packet, or nil if the
    # packet is not a successful LE (Enhanced) Connection Complete. Layout (after
    # the leading packet-type byte): [1]=event code, [2]=param len, [3]=subevent,
    # [4]=status, [5..6]=handle (both connection-complete variants share this).
    def self.le_connection_handle(bytes)
      bytes = bytes.b
      return nil if bytes.bytesize < 7
      return nil unless bytes.getbyte(0) == HCI_EVENT_PKT
      return nil unless bytes.getbyte(1) == EVT_LE_META
      sub = bytes.getbyte(3)
      return nil unless sub == SUB_LE_CONNECTION_COMPLETE || sub == SUB_LE_ENH_CONNECTION_COMPLETE
      return nil unless bytes.getbyte(4) == 0x00 # status success
      bytes[5, 2].unpack1("S<") & HANDLE_MASK
    end

    # The peer address in the LE (Enhanced) Connection Complete that
    # le_connection_handle took a handle from: [7]=role, [8]=address type,
    # [9..14]=address. nil if the packet is too short.
    def self.le_connection_address(bytes)
      raw = bytes.b[9, 6]
      raw.bytes.reverse.map { |byte| "%02X" % byte }.join(":") if raw && raw.bytesize == 6
    end

    # [event code, handle] of a Read Remote Version Complete or a Disconnect
    # Complete, or nil: [1]=event code, [2]=param len, [3]=status, [4..5]=handle.
    def self.link_event(bytes)
      bytes = bytes.b
      return nil if bytes.bytesize < 6 || bytes.getbyte(0) != HCI_EVENT_PKT
      event = bytes.getbyte(1)
      return nil unless event == EVT_REMOTE_VERSION_COMPLETE || event == EVT_DISCONNECT_COMPLETE
      [event, bytes[4, 2].unpack1("S<") & HANDLE_MASK]
    end

    private

    # Keep @links in step with one packet and wake await_version. A version is
    # reported before that, so that it is known when the hold on the link ends.
    # Returns the handle of a new link whose version is to be read.
    def record_link(data)
      event, ended = self.class.link_event(data)
      up = self.class.le_connection_handle(data) unless event
      return unless event || up
      if event == EVT_REMOTE_VERSION_COMPLETE && !LINK_LOST.include?(data.getbyte(3))
        address, = @links_mutex.synchronize { @links[ended] }
        BlueHydra::ConnectTracker.succeeded(address, :version) if address
      end
      address = self.class.le_connection_address(data) if up
      due     = up && BlueHydra::ConnectTracker.version_due?(address)
      @links_mutex.synchronize do
        if up
          @links[up] = [address, !due]
        elsif event == EVT_DISCONNECT_COMPLETE
          @links.delete(ended)
        elsif @links[ended]
          @links[ended][1] = true
        end
        @links_cv.broadcast
      end
      up if due
    end

    # React to one received packet: if it announces a new LE connection, fire a
    # version read for its handle, unless the last one is recent enough. Never
    # raises out to the reader loop.
    def handle_packet(data)
      handle = record_link(data)
      return if @stopping
      @listener&.call(data)
      return unless handle
      BlueHydra.logger.debug("hci: LE connection handle 0x%04x up, reading remote version" % handle)
      read_remote_version(handle)
    rescue => e
      BlueHydra.logger.error("hci: failed handling LE connection event: #{e.message}")
    end

    def reader_loop
      while @running
        sock = ensure_socket_open
        unless sock
          @wake.clear if IO.select([@wake.io], nil, nil, REOPEN_BACKOFF)
          next
        end
        begin
          ready, = IO.select([sock, @wake.io])
          @wake.clear if ready.include?(@wake.io)
          next unless ready.include?(sock)
          data = sock.recv(1024)
        rescue IOError, SystemCallError => e
          next unless @running
          BlueHydra.logger.warn("hci: raw socket error on #{device} (#{e.message}), reopening")
          close_socket
          next
        end
        next if data.nil? || data.empty?
        handle_packet(data)
      end
    end

    # Open the raw socket if needed; returns the socket or nil on failure (the
    # reader loop backs off and retries). Single owner (reader thread), guarded
    # by @io_mutex against close.
    def ensure_socket_open
      @io_mutex.synchronize do
        if @sock.nil? || @sock.closed?
          begin
            @sock = open_socket
            note_socket_opened
          rescue => e
            note_socket_open_failed(e)
            @sock = nil
          end
        end
        @sock
      end
    end

    # While a controller is gone, for example re-enumerating after a reset,
    # the reader loop retries the open every REOPEN_BACKOFF, so this logs one
    # line per outage.
    def note_socket_open_failed(error)
      @open_failures += 1
      return unless @open_failures == 1
      @open_failing_since = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      BlueHydra.logger.error(
        "hci: cannot open raw socket on #{device}: #{error.message}; " \
        "retrying when it is restored and every #{REOPEN_BACKOFF}s, logged again when it opens"
      )
    end

    # Close an outage note_socket_open_failed started, with one line saying
    # how long it lasted.
    def note_socket_opened
      return if @open_failures.zero?
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      BlueHydra.logger.info(
        format("hci: raw socket on %s open again after %d failed attempts over %.1fs",
               device, @open_failures, now - @open_failing_since)
      )
      @open_failures      = 0
      @open_failing_since = nil
    end

    def close_socket
      @io_mutex.synchronize do
        if @sock && !@sock.closed?
          BlueHydra::SocketQueue.unwatch(:hci, @sock)
          @sock.close
        end
        @sock = nil
      end
      @links_mutex.synchronize do
        @links.clear
        @links_cv.broadcast
      end
    end

    def open_socket
      sock = Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_HCI)
      # Bind FIRST. The HCI_FILTER socket option is only valid once the socket is
      # bound to the RAW channel; setting it on an unbound socket returns EINVAL.
      # struct sockaddr_hci { __u16 family; __u16 dev; __u16 channel; }
      begin
        sock.bind([AF_BLUETOOTH, index, HCI_CHANNEL_RAW].pack("S!S!S!"))
      rescue => e
        sock.close rescue nil
        raise "bind(#{device}, RAW) failed: #{e.class}: #{e.message}"
      end
      # Install the receive filter (HCI event packets, every event code). Report
      # the failing syscall distinctly so a filter problem is not confused with
      # a bind problem in the logs.
      begin
        sock.setsockopt(SOL_HCI, HCI_FILTER, self.class.event_filter)
      rescue => e
        sock.close rescue nil
        raise "setsockopt(HCI_FILTER) on #{device} failed: #{e.class}: #{e.message}"
      end
      BlueHydra::SocketQueue.filter(sock, ADVERTISING_FILTER)
      BlueHydra::SocketQueue.watch(:hci, sock)
      sock
    end

    # The receive filter as a full 16-byte struct hci_filter, matching what
    # hcitool sends byte-for-byte:
    #   __u32 type_mask; __u32 event_mask[2]; __u16 opcode; (+ 2 pad bytes)
    # type_mask selects HCI event packets; both event_mask words are all-ones so
    # every event is delivered (LE Meta is event 0x3e = 62, in the second word).
    # The kernel copies sizeof(struct hci_filter) = 16 bytes, so we send exactly
    # 16 rather than the 14 bytes of packed fields.
    def self.event_filter
      [1 << HCI_EVENT_PKT, 0xffffffff, 0xffffffff, 0x0000].pack("VVVv") + "\x00\x00"
    end
  end
end
