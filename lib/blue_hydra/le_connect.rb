require 'socket'

module BlueHydra
  # Direct ("manual") LE connects for devices the kernel auto-connect list
  # cannot accept.
  #
  # mgmt Add Device only takes identity addresses - LE public, or LE random
  # STATIC - and answers INVALID_PARAMS for a resolvable or non-resolvable
  # private address (see BlueHydra::Mgmt.identity_address?). Most privacy-enabled
  # LE hardware therefore cannot be auto-connected at all, and never gets an LMP
  # version.
  #
  # The restriction is on that mgmt command, not on connecting. The kernel's own
  # connect path (l2cap_chan_connect -> hci_connect_le_scan ->
  # hci_explicit_conn_params_set) has no identity-address check and marks the
  # entry HCI_AUTO_CONN_EXPLICIT, so a private address is perfectly legal there.
  # Opening an L2CAP socket to the device is the supported way to reach it.
  #
  # We only need the ACL link, not an L2CAP channel: BlueHydra::HciCommand is
  # watching for LE Connection Complete on its own raw HCI socket and issues Read
  # Remote Version Information the instant a handle appears, whoever raised the
  # link.
  #
  # Hence SOCK_RAW (L2CAP_CHAN_RAW) with no PSM. A connection-oriented socket
  # cannot work here: l2cap_sock_connect only selects L2CAP_MODE_LE_FLOWCTL when
  # bdaddr_type_is_le(chan->src_type), and src_type is BDADDR_BREDR unless the
  # socket was bound LE-side first - so an unbound PSM socket attempts a
  # BR/EDR-style channel on an LE link and fails the moment the link is up. That
  # is exactly what an earlier on-device run did: the ACL came up, the version
  # read succeeded, and then our socket errored and tore the link down ~12ms
  # later, so every device was reported failed despite having answered. RAW skips
  # the PSM validity check and attempts no channel signalling at all.
  #
  # The socket is bound to the local adapter's identity (see LocalIdentity: the
  # address and LE type hci_get_route matches, no PSM, no CID) before
  # connecting. Unbound, l2cap_chan_connect takes hci_get_route's pick, the
  # newest up controller whose address is not the target: against emulated
  # controllers that was a peer's, which scanned for and connected the device
  # in our place. A CID cannot pin it instead: LE accepts only CID 4, which
  # makes the socket a fixed ATT channel, and the GATT bearer's own CID 4
  # connect on the same Link would then answer EBUSY.
  #
  # A bind that matches no controller (the public address when the identity is
  # a static random one) makes connect fail at once with EHOSTUNREACH, from
  # hci_get_route returning NULL in l2cap_chan_connect. That is the only place
  # the kernel raises it: bt_to_errno never returns it, so it cannot arrive
  # later through SO_ERROR for a connect that went unanswered. It is a local
  # error, never an unanswered device. When the identity cannot be determined
  # the socket is not bound at all, which routes on a one-adapter host.
  #
  # The bind has a cost that shapes #wait_for_connect. With no PSM, bind takes
  # l2cap_add_psm, which allocates a dynamic LE PSM, and bind and
  # l2cap_sock_connect then put an LE channel with a PSM in
  # L2CAP_MODE_LE_FLOWCTL. l2cap_chan_connect zeroes the PSM but not the mode, so
  # at link-up l2cap_le_start finds no PSM and calls l2cap_chan_ready, which
  # suspends a flow-control channel holding no credits (BT_SK_SUSPEND).
  # bt_sock_poll never reports a suspended socket writable: a bound connect that
  # succeeds never wakes select, only one that fails does (EPOLLERR). An unbound
  # socket never calls l2cap_add_psm, keeps the PSM 0 and L2CAP_MODE_BASIC and
  # is not suspended, so select wakes on its link-up; #wait_for_connect serves
  # both.
  #
  # Connects are issued concurrently (see #connect_batch), but be clear about
  # what that does and does not buy. The controller can only have ONE LE
  # connection attempt outstanding, so the kernel serialises the actual LE
  # Extended Create Connection commands regardless - on-device captures show a
  # strict create -> connected -> next create cycle. What concurrency gives us is
  # queue depth: the next attempt starts ~1ms after the previous one completes,
  # with our link hold and socket teardown happening off the radio path instead
  # of between attempts.
  #
  # What a batch COSTS in wall clock is a separate question from that
  # serialisation, and easy to get wrong. The per-device timeouts are wall-clock
  # and run concurrently, so a batch of devices that all fail to answer costs
  # about ONE timeout, not the sum of them. Serialisation only stretches a batch
  # where devices actually connect, since each link-up waits its turn on the
  # radio. A 17 hour device run recorded 1103 attempts with zero abandoned at the
  # deadline, which is the evidence that batches finish well inside the budget.
  #
  # #connect_batch still takes a deadline, as a bound on the case that motivated
  # it (a 36s discovery-off window against a 6s budget) rather than as something
  # expected to fire routinely.
  class LeConnect
    BTPROTO_L2CAP = 0
    AF_BLUETOOTH  = BlueHydra::Mgmt::AF_BLUETOOTH

    # No PSM and no CID: on a RAW channel the kernel skips is_valid_psm() and
    # never sends a connection request, so the connect completes on the ACL alone.
    NO_PSM = 0x0000
    NO_CID = 0x0000

    # getsockopt(SOL_L2CAP, L2CAP_CONNINFO) answers ENOTCONN until the channel
    # is BT_CONNECTED, which is how a suspended channel's link-up is seen.
    SOL_L2CAP      = 6
    L2CAP_CONNINFO = 0x02

    # How often #wait_for_connect looks for a link-up that select cannot show.
    POLL_SLICE = 0.05

    # Bounded per-device connect timeout (seconds). The kernel has to scan for
    # the device's advertisement before it can connect, so this needs to cover an
    # advertising interval, not just a round trip.
    DEFAULT_CONNECT_TIMEOUT = 4

    # Most a connected link is held open before closing, giving HciCommand's
    # Read Remote Version Information time to complete on it. The command is
    # issued at link-up, so this only has to cover the exchange itself, and the
    # hold ends with it (+version_read+). Closing our socket does not drop a link
    # a GATT walk is about to use: the kernel keeps one with no user for 2 s.
    DEFAULT_LINK_HOLD = 1.0

    # How long to wait for a killed straggler to actually die. Deliberately short:
    # these joins run in series with discovery off, so a generous timeout here is
    # paid once per abandoned device. A thread that ignores this is leaked to the
    # GC rather than holding the radio hostage - it only has a socket to close.
    ABANDON_JOIN_TIMEOUT = 0.1

    # A batch takes no more devices with less than this many seconds left.
    REFILL_MIN_TIME = 1

    # Connect outcomes that mean the link came up (the device is present and we
    # got what we came for). A refused PSM still means the ACL was established.
    CONNECTED_ERRORS = [Errno::ECONNREFUSED, Errno::EISCONN].freeze

    # Errors that mean the device never answered.
    #
    # ENOSYS is in here for a non-obvious reason. bt_to_errno() (net/bluetooth/
    # lib.c) translates the HCI status onto an errno and returns ENOSYS for any
    # code it has no entry for - and it has no entry for 0x3e, "Connection Failed
    # to be Established", which is THE ordinary LE outcome when we send a connect
    # and the peer never answers. So ENOSYS on a connect reads as "function not
    # implemented" while actually meaning "unreachable". A 47 hour device run
    # produced 243 of them, every one filed as a local error until this entry, and
    # 0x3e was the most common status in the matching capture at 2368 occurrences.
    #
    # Be clear that this is a BLANKET mapping, not one scoped to 0x3e, and that it
    # cannot be scoped here: bt_to_errno collapses every code it does not know
    # onto the same ENOSYS before we ever see it, so getsockopt(SO_ERROR) hands
    # back 38 with the original status already discarded.
    #
    # That makes it deliberately lossy. Most unmapped codes really are "asked, no
    # answer" (0x22 LL Response Timeout, 0x3f MAC Connection Failed), but a few
    # are not: 0x3a Controller Busy and 0x44 Operation Cancelled by Host are local
    # conditions that belong in error, and 0x2f Insufficient Security, 0x3b
    # Unacceptable Connection Parameters and 0x3d MIC Failure all mean the device
    # DID answer. Calling those unreachable is wrong in principle and accepted
    # here because every one of these outcomes is handled identically downstream -
    # no version read this time - and because 0x3e dominates by orders of
    # magnitude.
    #
    # If that ever needs to be exact, the status does survive somewhere: the mgmt
    # Connect Failed event carries it as a byte after the address, which
    # Mgmt#dispatch_event currently drops on the floor (it keeps params[0,6] and
    # nothing else). Surfacing it and matching it to the in-flight connect by
    # address would give the real code instead of this approximation.
    UNREACHABLE_ERRORS = [
      Errno::EHOSTDOWN, Errno::ETIMEDOUT,
      Errno::ECONNABORTED, Errno::ENETUNREACH, Errno::ECONNRESET,
      Errno::ENOSYS
    ].freeze

    # connect itself found no controller for the bound identity (hci_get_route
    # returned NULL); see the class comment. Never a statement about the device,
    # so it is :error, and not in UNREACHABLE_ERRORS.
    NO_ROUTE_ERRORS = [Errno::EHOSTUNREACH].freeze

    # Errors that mean the LOCAL controller refused the connect because it has no
    # connection slot left, which says nothing about the device.
    #
    # bt_to_errno() (net/bluetooth/lib.c) maps HCI 0x09 Connection Limit Exceeded
    # to EMLINK. It maps 0x0a to EMLINK as well, but that is the Synchronous
    # (SCO/eSCO) limit and cannot come back from an LE create connection, so here
    # EMLINK reads as 0x09. Nothing in net/bluetooth/hci_conn.c raises EMLINK of
    # its own; it only ever arrives through that translation.
    #
    # Its own outcome rather than :error or :unreachable, because the GATT Walks
    # hold Links open past our own hold (each Att_Bearer keeps a reference on its
    # Link), and a controller whose LE slots they have used up would otherwise
    # look like devices failing. The Runner counts it as conn-limit and records
    # no ConnectTracker strike: the refusal is ours, not the device's. Until this
    # entry both paths filed it as :error - raised, through #connect's rescue;
    # via SO_ERROR, through classify_errno's unclassified fallback.
    CONN_LIMIT_ERRORS = [Errno::EMLINK].freeze

    # The handoff source the Gatt_Scanner records for Links raised here, as
    # opposed to :auto for the kernel auto-connect list (Runner).
    GATT_HANDOFF_SOURCE = :direct

    # Injected so specs and the Runner can see what this connector was wired
    # with; nil when gatt_scan is false.
    attr_reader :gatt_scanner

    # == Parameters
    #   hci_index       :: controller index (the N in hciN)
    #   connect_timeout :: per-device bound on the connect attempt
    #   link_hold       :: most seconds to hold a live link open
    #   version_read    :: callable (address, timeout) that blocks until the
    #                      link's version read has finished, or nil to hold for
    #                      all of link_hold (HciCommand#await_version)
    #   gatt_scanner    :: a BlueHydra::GattScanner to hand each raised Link to,
    #                      or nil (gatt_scan false) for no handoff at all
    #   local_identity  :: callable returning the [address, mgmt LE address type]
    #                      to bind to before each connect, or nil to connect
    #                      unbound (BlueHydra::LocalIdentity)
    def initialize(hci_index, connect_timeout: DEFAULT_CONNECT_TIMEOUT,
                   link_hold: DEFAULT_LINK_HOLD, version_read: nil, gatt_scanner: nil,
                   local_identity: -> { [BlueHydra::LOCAL_ADAPTER_ADDRESS, BlueHydra::Mgmt::LE_PUBLIC] })
      @index           = hci_index
      @connect_timeout = connect_timeout
      @link_hold       = link_hold
      @version_read    = version_read
      @gatt_scanner    = gatt_scanner
      @local_identity  = local_identity
    end

    # Connect to every device in +entries+ (an address => mgmt address_type map),
    # one thread per device, and return {address => outcome} where outcome is
    # :connected, :unreachable, :passed_over, :conn_limit, :error or :abandoned.
    #
    # A block is asked for another [address, address_type] each time a connect
    # ends, so that the kernel always has a full choice of devices to connect to
    # and one that never answers holds up nothing but its own place. nil means
    # there are no more.
    #
    # +deadline+ is positional rather than a keyword on purpose: the first
    # parameter is a Hash, and adding any keyword to such a method silently
    # changes how Ruby binds callers that pass a bare `k => v` list - they become
    # keywords and the method gets no positional argument at all.
    #
    # +deadline+ (a Time) caps the whole batch, bounding the caller's
    # discovery-off budget however long the batch turns out to take. At the
    # deadline we stop collecting and abandon whatever is still in flight -
    # reachable devices answer in tens of milliseconds, so a spent budget almost
    # always means the remainder were not going to answer anyway. Abandoned
    # devices are reported as :abandoned rather than omitted, so the caller can
    # still account for every device it handed us. In practice this does not fire
    # (see the class comment): it is a bound, not the normal path.
    #
    # The caller sets the batch size (Runner::LE_DIRECT_CONNECT_PARALLEL, config
    # le_connect_parallel), which is the queue depth rather than a true
    # parallelism factor - see the class comment.
    #
    # A thread that somehow escapes its own rescue must not take the batch down,
    # and no thread may outlive this call: a leaked thread would hold a socket
    # open (and thus a live ACL) into the next scan window.
    def connect_batch(entries, deadline = nil)
      return {} if entries.nil? || entries.empty?

      # Keyed by address so an outcome can always be attributed, even when the
      # thread dies without returning one.
      threads  = {}
      finished = Queue.new
      start    = lambda do |address, address_type|
        thread = Thread.new do
          connect(address, address_type)
        ensure
          finished << address
        end
        # We collect every thread's outcome below and log anything unexpected, so
        # Ruby's default dump-the-backtrace-to-stderr would be duplicate noise -
        # and on a sensor stderr is not where errors are meant to go.
        thread.report_on_exception = false
        threads[address] = thread
      end

      results = {}
      begin
        entries.each { |address, address_type| start.call(address, address_type) }
        until results.size == threads.size
          # pop(timeout: nil) waits indefinitely, which is what we want with no deadline
          remaining = deadline ? deadline - Time.now : nil
          break if remaining && remaining <= 0
          address = finished.pop(timeout: remaining) or next

          begin
            results[address] = threads[address].value
          rescue => e
            BlueHydra.logger.error("le_connect: #{address} raised: #{e.message}")
            results[address] = :error
          end

          next if deadline && deadline - Time.now < REFILL_MIN_TIME
          another = yield if block_given?
          start.call(*another) if another && !threads.key?(another.first)
        end
      ensure
        # Timed because this is a prime suspect for dead time: it kills and joins
        # each straggler in turn, so a batch of ten that all need killing pays for
        # ten joins back to back, with discovery still off the whole while. An
        # on-device capture had an 18s stretch of no radio activity that the
        # counters could not account for.
        abandon_started = Time.now
        stragglers = threads.select { |_address, thread| thread.alive? }
        stragglers.each_value do |thread|
          thread.kill
          thread.join(ABANDON_JOIN_TIMEOUT)
        end
        abandon_took = Time.now - abandon_started

        if abandon_took > 1.0
          BlueHydra.logger.warn(
            "le_connect: abandoning %d connect(s) took %.2fs - that time is spent with discovery off" %
            [stragglers.size, abandon_took]
          )
        end

        # Anything with no outcome by now was still in flight at the deadline (or
        # never reached, because the deadline passed first). Reported rather than
        # omitted so the caller can account for every device it handed us.
        missing = threads.keys - results.keys
        missing.each { |address| results[address] = :abandoned }

        unless missing.empty?
          BlueHydra.logger.debug(
            "le_connect: abandoned #{missing.size} connect(s) at the discovery-off deadline"
          )
        end
      end

      results
    end

    # Connect to a single device and hold the link briefly. Returns :connected,
    # :unreachable, :conn_limit or :error. Never raises, and always closes the
    # socket - an open socket keeps the ACL up, which would compete with the next
    # scan.
    #
    # A raised Link is handed to the Gatt_Scanner before the hold starts, so its
    # Att_Bearer connect lands while our socket is still holding the Link up. The
    # handoff only does bookkeeping and spawns the Walk thread, so the hold, the
    # close and the outcome are exactly what they are with no scanner: the Walk
    # never lengthens the batch.
    def connect(address, address_type)
      sock = open_socket
      identity = @local_identity.call
      sock.bind(sockaddr(*identity)) if identity
      outcome = attempt_connect(sock, sockaddr(address, address_type))
      if outcome == :connected
        @last_link_up = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        handoff_to_gatt(address, address_type)
        hold_link(address)
      end
      outcome
    rescue IOError, SystemCallError => e
      BlueHydra.logger.debug("le_connect: #{address} failed: #{e.message}")
      :error
    ensure
      sock.close if sock && !sock.closed?
    end

    private

    # Hand a raised Link to the Gatt_Scanner, with the address type we connected
    # with. Best effort: a scanner that raises is logged and the connect carries
    # on exactly as it would with no scanner. The rescue has to be here rather
    # than left to #connect's, which would turn a scanner fault into :error and
    # skip the hold on a Link that came up fine.
    def handoff_to_gatt(address, address_type)
      scanner = gatt_scanner
      return unless scanner
      scanner.handoff(address, address_type, source: GATT_HANDOFF_SOURCE)
    rescue => e
      BlueHydra.logger.error("gatt: handoff for #{address} raised #{e.class}: #{e.message}")
    end

    # Non-blocking connect. connect_nonblock raises IO::WaitWritable while the
    # kernel is scanning for the device and establishing the link; we then wait
    # (bounded) for it to resolve.
    def attempt_connect(sock, addr)
      sock.connect_nonblock(addr)
      :connected
    rescue IO::WaitWritable
      wait_for_connect(sock)
    rescue *CONNECTED_ERRORS
      :connected
    rescue *NO_ROUTE_ERRORS => e
      BlueHydra.logger.error(
        "le_connect: no local controller matched the bind (identity address?): #{e.class}"
      )
      :error
    rescue *UNREACHABLE_ERRORS
      :unreachable
    rescue *CONN_LIMIT_ERRORS
      :conn_limit
    end

    # Read the result of a completed non-blocking connect from SO_ERROR.
    #
    # NOT by calling connect a second time. That idiom works on TCP, where a
    # completed connect answers EISCONN, but an L2CAP channel that has been torn
    # down is SOCK_ZAPPED and l2cap_sock_connect rejects it at its very first
    # check, before it looks at anything else:
    #
    #   zapped = sock_flag(sk, SOCK_ZAPPED);
    #   if (zapped) return -EINVAL;
    #
    # EINVAL there says nothing about whether the device answered, and it is
    # indistinguishable from a malformed address. On device that was 112 of 1103
    # attempts recorded as local errors with no recoverable outcome. SO_ERROR
    # reports what the attempt actually did.
    #
    # Reading SO_ERROR clears it, so it is read exactly once.
    def finish_connect(sock)
      errno = sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
      return :connected if errno.zero?
      classify_errno(errno)
    end

    # Map a raw errno onto an outcome using the same tables as the exception
    # paths, so both routes agree on what a given errno means.
    def classify_errno(errno)
      error = SystemCallError.new(nil, errno)
      return :connected   if CONNECTED_ERRORS.any?   { |klass| error.is_a?(klass) }
      return :unreachable if UNREACHABLE_ERRORS.any? { |klass| error.is_a?(klass) }
      return :conn_limit  if CONN_LIMIT_ERRORS.any?  { |klass| error.is_a?(klass) }
      BlueHydra.logger.debug(
        "le_connect: unclassified connect errno #{errno} (#{error.class}: #{error.message})"
      )
      :error
    end

    # Wait up to the connect timeout for the attempt to resolve. A failure, or
    # an unsuspended link-up, makes the socket writable and is read from
    # SO_ERROR; a suspended link-up (see the class comment) shows only through
    # L2CAP_CONNINFO, so select runs in slices with a look at it in between.
    #
    # The controller makes one LE connection at a time, so a wait during which
    # another device's link came up says nothing about this device.
    def wait_for_connect(sock)
      started  = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      deadline = started + @connect_timeout
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return (@last_link_up || 0) > started ? :passed_over : :unreachable if remaining <= 0
        return finish_connect(sock) if wait_writable(sock, [remaining, POLL_SLICE].min)
        return :connected if channel_connected?(sock)
      end
    end

    # Extracted so tests can drive the wait without real sockets.
    def wait_writable(sock, timeout)
      !IO.select(nil, [sock], nil, timeout).nil?
    end

    def channel_connected?(sock)
      sock.getsockopt(SOL_L2CAP, L2CAP_CONNINFO)
      true
    rescue SystemCallError
      false
    end

    def hold_link(address)
      return sleep(@link_hold) unless @version_read
      started  = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      finished = @version_read.call(address, @link_hold)
      BlueHydra.logger.debug(
        format("le_connect: held %s for %.2fs, version read %s", address,
               Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, finished ? "finished" : "not seen")
      )
    end

    # Extracted so unit tests can inject a fake socket. SOCK_RAW, not
    # SOCK_SEQPACKET - see the class comment for why a channel socket cannot work
    # here.
    def open_socket
      Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_L2CAP)
    end

    # struct sockaddr_l2 { family; psm; bdaddr[6]; cid; bdaddr_type }. Same
    # packing as BlueHydra::L2Ping, but with an LE address type so the kernel
    # takes the LE connect path instead of paging for a classic device, and with
    # no PSM/CID so no channel is requested. Used for the bind and the connect.
    def sockaddr(address, address_type)
      [AF_BLUETOOTH, NO_PSM, BlueHydra::Mgmt.pack_address(address), NO_CID, address_type]
        .pack("S!S!a6S!C")
    end
  end
end
