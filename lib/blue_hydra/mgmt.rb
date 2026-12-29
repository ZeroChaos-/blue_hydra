require 'socket'
require 'timeout'
require 'thread'
require 'securerandom'

module BlueHydra
  # Minimal client for the Linux Bluetooth Management (mgmt) API - the same
  # kernel interface btmgmt and bluetoothd use. It speaks the mgmt protocol
  # directly over an AF_BLUETOOTH raw socket on the control channel.
  #
  # A single dedicated reader thread owns all reads from the control socket. It
  # delivers Command Complete/Status replies back to the (serialized) command
  # caller and dispatches unsolicited kernel events. This lets us react to async
  # events immediately - in particular, when the kernel winds a discovery
  # session down (mgmt Discovering event, state off) we re-issue Start Discovery
  # so scanning stays continuous, the way bluetoothd keeps `scan on` alive.
  # Continuously reading the socket also keeps its receive buffer from filling.
  #
  # Protocol reference: Linux kernel Documentation/bluetooth-mgmt.txt.
  # Every packet (command or event) starts with a 6 byte little-endian header:
  #   opcode/event code : __le16
  #   controller index  : __le16
  #   parameter length  : __le16
  # followed by that many parameter bytes.
  class Mgmt

    # Thread-safe queue of decoded unsolicited connection events
    # ({type: :connected/:disconnected/:failed, address: "AA:.."}). The reader
    # thread pushes; the discovery thread drains it during the CONNECT phase.
    attr_reader :connection_events

    # socket constants (AF_BLUETOOTH is not always exposed as a Socket:: const)
    AF_BLUETOOTH        = 31
    BTPROTO_HCI         = 1
    HCI_DEV_NONE        = 0xffff
    HCI_CHANNEL_CONTROL = 3

    # commands we issue
    CMD_READ_INDEX_LIST      = 0x0003
    # MGMT_INDEX_NONE: the index of commands about no one controller
    INDEX_NONE = 0xFFFF

    # What a controller with no public address reports as its address.
    NO_ADDRESS = "00:00:00:00:00:00".freeze
    CMD_READ_CONTROLLER_INFO = 0x0004
    CMD_SET_POWERED          = 0x0005
    CMD_SET_BONDABLE         = 0x0009
    CMD_SET_LE               = 0x000D
    CMD_SET_BREDR            = 0x002A
    CMD_SET_STATIC_ADDRESS   = 0x002B
    CMD_SET_IO_CAPABILITY    = 0x0018
    CMD_PIN_CODE_NEG_REPLY   = 0x0017
    CMD_USER_CONFIRM_NEG_REPLY = 0x001D
    CMD_USER_PASSKEY_NEG_REPLY = 0x001F
    CMD_START_DISCOVERY      = 0x0023
    CMD_STOP_DISCOVERY       = 0x0024
    CMD_ADD_DEVICE           = 0x0033
    CMD_REMOVE_DEVICE        = 0x0034

    # IO capability that has no UI path, so pairing can never prompt.
    IO_CAP_NO_INPUT_NO_OUTPUT = 0x03

    # events we consume
    EV_CMD_COMPLETE = 0x0001
    EV_CMD_STATUS   = 0x0002
    EV_DISCOVERING  = 0x0013
    # The kernel sends this to every control socket once a controller finishes
    # setup; it is what the presence watcher waits for.
    EV_INDEX_ADDED  = 0x0004
    # The kernel sends this to every control socket when it unregisters a
    # controller that had finished setup (hci_unregister_dev ->
    # mgmt_index_removed, net/bluetooth/hci_core.c and mgmt.c), so the wait can
    # count from the moment the controller went away rather than from the next
    # command.
    EV_INDEX_REMOVED = 0x0005

    # connection lifecycle events (all carry the 6 byte LE address first). Used
    # to drive the event-driven auto-connect CONNECT phase.
    EV_DEVICE_CONNECTED    = 0x000B
    EV_DEVICE_DISCONNECTED = 0x000C
    EV_CONNECT_FAILED      = 0x000D

    # pairing-request events. We never want to bond (we only read info), so we
    # auto-reject these. Each event's params begin with the 6-byte address + a
    # 1-byte address type, which is exactly the negative-reply command payload.
    EV_PIN_CODE_REQUEST     = 0x000E
    EV_USER_CONFIRM_REQUEST = 0x000F
    EV_USER_PASSKEY_REQUEST = 0x0010

    # Refuses Device Found, which the kernel sends for every advertisement heard
    # and btmon already gives us. In a crowd it filled the queue, and a command's
    # reply dropped with it left the caller waiting out DEFAULT_TIMEOUT.
    EV_DEVICE_FOUND     = 0x0012
    DEVICE_FOUND_FILTER = [
      [SocketQueue::LOAD_HALF, 0, 0, 0], # event code, little-endian
      [SocketQueue::JUMP_EQ,   0, 1, [EV_DEVICE_FOUND].pack("v").unpack1("n")],
      SocketQueue::REFUSE,
      SocketQueue::ACCEPT
    ].freeze

    # mgmt Add/Remove Device address types (NB: these differ from the LE
    # advertising report codes - here 0x00 is BR/EDR, not LE public).
    ADDR_TYPE_BREDR = 0x00
    LE_PUBLIC       = 0x01
    LE_RANDOM       = 0x02

    # Add Device action: auto-connect (kernel background-connects when the
    # device is next seen advertising).
    ACTION_AUTO_CONNECT = 0x02

    # Start Discovery "address type" bitmask: BR/EDR (bit0) + LE Public (bit1) +
    # LE Random (bit2). 0x07 discovers classic and LE.
    #
    # The kernel names the combinations: 0x01 BR/EDR only, 0x06 LE only (public +
    # random), 0x07 interleaved. Each requested transport must be ENABLED on the
    # controller or the whole command is rejected - see ensure_transports_enabled.
    ADDR_TYPE_ALL       = 0x07
    ADDR_TYPE_BREDR_BIT = 0x01
    LE_TYPE_BITS        = 0x06

    # Controller settings bits, as returned by Read Controller Information in
    # supported_settings / current_settings. Only the ones we act on are named as
    # constants; SETTING_NAMES below carries the rest for logging.
    SETTING_POWERED = 0x00000001
    SETTING_BREDR   = 0x00000080
    SETTING_LE      = 0x00000200
    # Set when the static random address is the controller's identity
    # (get_current_settings: force_static_address, BR/EDR off, or no public
    # address, and a static address configured).
    SETTING_STATIC_ADDRESS = 0x00008000

    # Every settings bit the kernel defines (mgmt.h MGMT_SETTING_*, bits 0-25),
    # so a logged mask is decoded in full.
    #
    # Naming all of them is not thoroughness for its own sake: enabling LE on a
    # DART moved current settings from 0x00000081 to 0x004c0281, because the
    # kernel brings up the LE-dependent settings with it (CIS central/peripheral
    # and LL privacy). A partial table printed that as "POWERED BREDR LE" and
    # silently dropped three set bits, which makes the log look like it decoded
    # the mask when it did not.
    SETTING_NAMES = {
      0x00000001 => "POWERED",
      0x00000002 => "CONNECTABLE",
      0x00000004 => "FAST_CONNECTABLE",
      0x00000008 => "DISCOVERABLE",
      0x00000010 => "BONDABLE",
      0x00000020 => "LINK_SECURITY",
      0x00000040 => "SSP",
      0x00000080 => "BREDR",
      0x00000100 => "HS",
      0x00000200 => "LE",
      0x00000400 => "ADVERTISING",
      0x00000800 => "SECURE_CONN",
      0x00001000 => "DEBUG_KEYS",
      0x00002000 => "PRIVACY",
      0x00004000 => "CONFIGURATION",
      0x00008000 => "STATIC_ADDRESS",
      0x00010000 => "PHY_CONFIGURATION",
      0x00020000 => "WIDEBAND_SPEECH",
      0x00040000 => "CIS_CENTRAL",
      0x00080000 => "CIS_PERIPHERAL",
      0x00100000 => "ISO_BROADCASTER",
      0x00200000 => "ISO_SYNC_RECEIVER",
      0x00400000 => "LL_PRIVACY",
      0x00800000 => "PAST_SENDER",
      0x01000000 => "PAST_RECEIVER",
      0x02000000 => "SCI"
    }.freeze

    # a subset of mgmt status codes (see mgmt.h).
    STATUS_SUCCESS       = 0x00
    STATUS_FAILED        = 0x03
    STATUS_BUSY          = 0x0a
    STATUS_REJECTED      = 0x0b
    STATUS_NOT_POWERED   = 0x0f
    STATUS_INVALID_INDEX = 0x11
    STATUS_RFKILLED      = 0x12

    # Full mgmt status byte -> name map (mgmt.h MGMT_STATUS_*), used only to make
    # log lines self-describing. Two things worth knowing when reading these:
    #   * 0x0b REJECTED is the kernel's catch-all for "refused this request": it
    #     is what the HCI->mgmt table maps the rejected-security / pairing-not-
    #     allowed / insufficient-security family onto, AND what mgmt_errno_status
    #     maps an internal -EPERM onto. It does NOT mean our process lacks
    #     privileges (that would be 0x14 PERMISSION_DENIED).
    #   * 0x14 PERMISSION_DENIED is the actual "not allowed to do this" code.
    STATUS_NAMES = {
      0x00 => "SUCCESS",
      0x01 => "UNKNOWN_COMMAND",
      0x02 => "NOT_CONNECTED",
      0x03 => "FAILED",
      0x04 => "CONNECT_FAILED",
      0x05 => "AUTH_FAILED",
      0x06 => "NOT_PAIRED",
      0x07 => "NO_RESOURCES",
      0x08 => "TIMEOUT",
      0x09 => "ALREADY_CONNECTED",
      0x0a => "BUSY",
      0x0b => "REJECTED",
      0x0c => "NOT_SUPPORTED",
      0x0d => "INVALID_PARAMS",
      0x0e => "DISCONNECTED",
      0x0f => "NOT_POWERED",
      0x10 => "CANCELLED",
      0x11 => "INVALID_INDEX",
      0x12 => "RFKILLED",
      0x13 => "ALREADY_PAIRED",
      0x14 => "PERMISSION_DENIED"
    }.freeze

    # Render a status byte as "0x0b (REJECTED)" for logging. Unknown codes still
    # show the raw byte so nothing is lost.
    def self.status_label(status)
      format("0x%02x (%s)", status, STATUS_NAMES.fetch(status, "UNKNOWN"))
    end

    # statuses that mean the controller isn't ready to accept commands, which
    # exec_command recovers from by powering on (recover_not_ready) or, for an absent
    # controller, by waiting for the presence watcher to bring it back.
    NOT_READY_STATUSES = [
      STATUS_NOT_POWERED,
      STATUS_INVALID_INDEX,
      STATUS_RFKILLED
    ].freeze

    # Start Discovery outcomes that mean discovery is NOT stopped - i.e. the thing
    # the caller asked for is already true.
    #
    # BUSY belongs here. start_discovery_internal (net/bluetooth/mgmt.c) answers
    # BUSY in exactly three situations: discovery.state != DISCOVERY_STOPPED, a
    # periodic inquiry is running, or discovery is paused. A powered-down
    # controller answers NOT_POWERED instead, and a transport we cannot scan on
    # answers NOT_SUPPORTED. So BUSY is the kernel saying "already discovering",
    # never "refused to discover" - it is the one status that PROVES the radio is
    # doing what we wanted.
    #
    # This matters because we also re-arm discovery from the reader thread. A
    # re-arm that lands in the window between a cycle's hci_reset and that cycle's
    # own start_discovery leaves the cycle asking for something already running,
    # and treating that as failure killed an otherwise healthy process - see
    # retry_start_discovery.
    #
    # The sub-cases where discovery is momentarily not on (a Stop still in flight,
    # a suspend-time pause) need no special handling: reaching DISCOVERY_STOPPED
    # emits Discovering=0, which re-arms, and rearm_watchdog covers a lost one.
    DISCOVERY_ON_STATUSES = [
      STATUS_SUCCESS,
      STATUS_BUSY
    ].freeze

    # Does this Start Discovery status mean discovery is running? See
    # DISCOVERY_ON_STATUSES for why BUSY counts.
    def self.discovery_on?(status)
      DISCOVERY_ON_STATUSES.include?(status)
    end

    # How long to wait for a command's completion event. Raised from 5s: a busy
    # controller answers more slowly, and a 47 hour run produced four commands that
    # timed out here, one of which took down a discovery cycle for 20s.
    DEFAULT_TIMEOUT = 6

    # The same for Set Powered, which waits for whatever the kernel is doing: a
    # power off behind three LE Read Remote Used Features to a dead Link, 2 s
    # each, was answered after 8.3 s on device. Given up on, it still went
    # through, and the radio stayed off until the next cycle.
    POWER_TIMEOUT = 20

    POWER_ON  = [0x01].pack("C").freeze
    POWER_OFF = [0x00].pack("C").freeze

    # Times one power on is sent while the kernel answers SUCCESS and leaves
    # the radio off (see power_on).
    POWER_ON_ATTEMPTS = 3

    # how long to allow bin/rfkill-reset to run during recovery
    RFKILL_RESET_TIMEOUT = 45

    # How long to wait for an absent controller (mgmt INVALID_INDEX) to come
    # back. A controller reset measured on a device removed hci0 for about 19 s,
    # from the reset to firmware loaded.
    #
    # Counted from the kernel's Index Removed when it sent one. It is the whole
    # of one absence: once a wait has timed out the presence watcher hands the
    # error to on_controller_gone (Runner#bluez_not_ready_fatal, which exits),
    # and later commands fail at once.
    CONTROLLER_RETURN_TIMEOUT = 60

    # Times exec_command retries one command after the controller came back
    # and answered INVALID_INDEX again. Each return is a full wait and
    # restore, so this only bounds a controller that keeps dropping, or one
    # that answers Read Controller Information but refuses other commands.
    MAX_RETURNS_PER_COMMAND = 3

    # What bin/rfkill-reset exits with, printing nothing, when the device is not
    # in `rfkill list`.
    RFKILL_RESET_CONTROLLER_ABSENT = 187

    # Bound (seconds) on waiting for each of our threads to end in #close.
    CLOSE_JOIN_TIMEOUT = 2

    # Pause (seconds) after an error, and the shortest wait for a watchdog
    # re-arm that is due, without and with a command in flight, so that neither
    # loop can spin.
    PRESENCE_ERROR_PAUSE = 0.5
    WATCHDOG_MIN_WAIT    = 0.1
    WATCHDOG_BUSY_WAIT   = 0.5

    # Seconds one discovery takes when nothing interrupts it: 5.12 s of LE
    # scanning and then 5.12 s of inquiry (hci_start_discovery_sync,
    # DISCOV_INTERLEAVED_*), or 10.24 s on a single transport. Stopping it for an
    # LE connect any earlier cuts off the inquiry, which finds classic devices.
    FULL_PASS = 10

    # Minimum gap between reader-thread discovery re-arms, so that a discovery
    # the kernel stops at once cannot make a hot loop. A connect needs no
    # protection from a re-arm: Start Discovery waits in the kernel's cmd_sync
    # queue until the attempt has ended (hci_le_create_conn_sync waits there for
    # the connection complete event).
    REARM_MIN_INTERVAL = 0.1

    # When rearm_watchdog steps in: discovery off with nothing asked of the
    # kernel (a refused re-arm), and a Start Discovery without an outcome. The
    # longest one took on an MT7925 was 18.5 s, behind several connects.
    WATCHDOG_INTERVAL        = 2.0
    DISCOVERY_ANSWER_TIMEOUT = 30.0

    DISCOVERY_STATE_COMMANDS = [CMD_SET_POWERED, CMD_START_DISCOVERY, CMD_STOP_DISCOVERY].freeze

    # A new control socket, for +socket:+.
    def self.open_socket
      sock = Socket.new(AF_BLUETOOTH, Socket::SOCK_RAW, BTPROTO_HCI)
      # struct sockaddr_hci { __u16 family; __u16 dev; __u16 channel; }
      sock.bind([AF_BLUETOOTH, HCI_DEV_NONE, HCI_CHANNEL_CONTROL].pack("S!S!S!"))
      BlueHydra::SocketQueue.filter(sock, DEVICE_FOUND_FILTER)
      BlueHydra::SocketQueue.watch(:mgmt, sock)
      sock
    end

    # == Parameters
    #   hci_index :: controller index (the N in hciN), e.g. 0 for hci0
    #   socket    :: optional pre-opened socket, primarily for testing
    #   address   :: the controller's address, for finding it when it comes
    #                back under another index; read from the controller
    #                when not given
    #   static_address :: a static address set on the controller earlier (see
    #                assigned_static_address)
    #   identify  :: callable(index) returning a ControllerKey::Key, for
    #                telling controllers apart when the address does not
    #                (see same_controller?); read for ours at construction
    #   wait_for_controller :: track the controller's presence on a watcher
    #                thread: restore it when it comes back, and hold commands
    #                while it is absent (up to CONTROLLER_RETURN_TIMEOUT)
    #                rather than failing at once; see presence_loop. Without
    #                it an absent controller answers INVALID_INDEX at once.
    #
    # The control socket is opened lazily on first use (and transparently
    # reopened if it is ever found closed); the reader thread is started at the
    # same time. A single Mgmt instance is meant to be held open for the life of
    # the process and reused across many commands.
    def initialize(hci_index, socket: nil, wait_for_controller: false, address: nil, identify: nil,
                   static_address: nil)
      @index          = hci_index
      @address        = address
      @identify       = identify
      @own_key        = read_key(hci_index)
      @sock           = socket
      @io_mutex       = Mutex.new           # guards @sock (re)open/close
      @cmd_lock       = Mutex.new           # serializes commands (one in flight)
      @resp_mutex     = Mutex.new           # guards @pending_opcode / @response
      @resp_cv        = ConditionVariable.new
      @pending_opcode = nil
      @response       = nil
      @running        = false
      @reader_thread  = nil
      # Set by ensure_transports_enabled to the transports actually enabled on
      # this controller; nil means "not determined", which falls back to asking
      # for everything.
      @enabled_discovery_type  = nil
      @enabled_transport_names = nil
      @connection_events      = Queue.new
      # Sequence number of the last event put on connection_events; written by
      # the reader thread only. See connection_event_seq.
      @connection_event_seq   = 0
      # LE links the kernel currently reports up: uppercase MAC (as
      # parse_address renders it, the same string connection_events carries) =>
      # monotonic time the reader thread saw Device Connected. Written by the reader
      # thread and set_powered(false), read by Walk threads through link_up?,
      # so every access is under @link_mutex. Held only for the hash operation,
      # never across I/O, so the reader thread cannot block on it.
      @link_mutex             = Mutex.new
      @link_up                = {}
      # Device Connected callback, see on_device_connected=. nil until the
      # Runner installs one (it only does so with gatt_scan on), and nil leaves
      # connection-event handling exactly as it was before the GATT feature.
      @on_device_connected    = nil
      @on_connection_event    = nil
      @discovery_address_type = nil
      # Discovery is the default resting state. This flag, when set, tells the
      # reader thread NOT to re-arm discovery (a deliberate connect window);
      # start_discovery clears it, stop_discovery sets it.
      @discovery_suppressed   = false
      # A start_discovery call is under way, possibly held for an absent
      # controller; see resume_discovery_after_return.
      @discovery_starting     = false
      # Ends the reader thread's select: at #close, and after a restore, which
      # can make the watchdog due.
      @reader_wake            = BlueHydra::WakePipe.new
      # Shutdown intent, set once by #stopping! and never cleared - unlike
      # @discovery_suppressed, which start_discovery clears. The reader thread
      # outlives the decision to stop (it has to, so the shutdown reset's own
      # command replies get delivered), so without this it answers the power-off's
      # Discovering=0 by starting discovery again on a controller we are in the
      # middle of shutting down.
      @stopping               = false
      # Scanning-uptime tracking: the fraction of wall-clock time the controller
      # is actually discovering (vs stopped for a connect/info window). Driven by
      # the kernel Discovering events (ground truth), accumulated in the reader
      # thread and read by the CUI. Starts "not discovering" at process start.
      @discovering       = false
      @discovering_since = Time.now
      @full_pass_at      = Time.now
      @scan_on_time      = 0.0
      @scan_off_time     = 0.0
      # Re-arm bookkeeping (see REARM_MIN_INTERVAL). Counters are diagnostic.
      @last_rearm_at      = nil
      @rearm_count        = 0
      @rearm_skipped_count = 0
      # re-arms the watchdog had to issue because no Discovering event did it -
      # see rearm_watchdog. Climbing means re-arms are being refused or lost.
      @rearm_watchdog_count = 0
      # A re-arm restart_discovery skipped, to be sent by pay_owed_rearm. The
      # reader thread is its only reader and writer.
      @rearm_owed           = false
      @rearm_owed_count     = 0
      # When the kernel was given a Start Discovery that has had no outcome yet,
      # ours or a re-arm's, or nil. It answers only once discovery is on, and any
      # other request BUSY until then. The reader thread is its only reader and
      # writer.
      @discovery_requested_at = nil
      # what the kernel said about our fire-and-forget re-arms, which used to be
      # discarded unread - see record_unawaited_completion
      @rearm_ok_count     = 0
      @rearm_failed_count = 0
      # Only the Runner's discovery Mgmt tracks presence; the load-time
      # address read fails at once.
      @wait_for_controller = wait_for_controller
      # Everything below is under @index_mutex, and @index_cv is broadcast on
      # every change to it.
      @index_mutex         = Mutex.new
      @index_cv            = ConditionVariable.new
      # Index Added and Index Removed events for this index, and the monotonic
      # time of the first Index Removed since the last Index Added. The reader
      # thread is their only writer.
      @index_added_count   = 0
      @index_removed_count = 0
      @index_removed_at    = nil
      # Index Added for any other index: a controller that comes back under
      # another index announces itself only there.
      @other_index_added_count = 0
      # Absences a command found for itself (INVALID_INDEX, or rfkill-reset
      # exiting 187) as [controller_generation, monotonic time]: the kernel
      # sends no Index Removed for a controller that never finished setup, or
      # one removed before our socket was open. Command threads push, the
      # presence watcher pops.
      @absence_reports     = Queue.new
      # The presence watcher thread is the only writer of these four.
      # @presence is :present, :absent (waiting for the controller, or
      # restoring it) or :gone (the wait timed out; never left). Removals up to
      # @handled_removal_count have been dealt with. The generation counts
      # completed restores, so state tied to the old kernel device can be told
      # apart from the new one's.
      @presence              = :present
      @absent_since          = nil
      @index_move_count      = 0
      @handled_removal_count = 0
      @controller_generation = 0
      @controller_drop_count = 0
      @power_on_ignored_count = 0
      @presence_thread       = nil
      # Called once, on the presence watcher thread, with the
      # ControllerAbsentError of a wait that timed out; see on_controller_gone.
      @on_controller_gone    = nil
      @on_controller_restored = nil
      @static_address            = static_address
      @static_address_generation = 0 if static_address
    end

    attr_reader :rearm_count, :rearm_skipped_count, :rearm_watchdog_count, :rearm_owed_count,
                :rearm_ok_count, :rearm_failed_count

    # Absences the presence watcher has handled, and restores it has
    # completed. Each restore starts a new generation: the controller that
    # comes back is a new kernel device, and every Link and auto-connect entry
    # went with the old one.
    def controller_drop_count
      @index_mutex.synchronize { @controller_drop_count }
    end

    def controller_generation
      @index_mutex.synchronize { @controller_generation }
    end

    # The controller index this Mgmt talks to. The presence watcher moves it
    # when the controller comes back under another index (follow_moved_controller).
    def index
      @index_mutex.synchronize { @index }
    end

    def index_move_count
      @index_mutex.synchronize { @index_move_count }
    end

    # Every configured controller's index (Read Index List), or nil when the
    # read fails. Sent straight to the socket: it is about no one controller,
    # so it is never held for this one.
    def controller_indexes
      list = send_and_wait(CMD_READ_INDEX_LIST, "", index: INDEX_NONE)
      return nil unless status_of(list) == STATUS_SUCCESS && list.bytesize >= 5
      count = list[3, 2].unpack1("v")
      list.byteslice(5, count * 2).unpack("v*")
    end

    # A callable taking the ControllerAbsentError of a wait for the controller
    # that timed out. It runs once, on the presence watcher thread, before
    # waiting commands are released with the same error. The Runner installs
    # its FATAL here, which exits, so the process ends through this one path
    # wherever the discovery thread happens to be.
    attr_accessor :on_controller_gone

    # A callable taking the controller's index, run on the presence watcher
    # thread after every restore, once held commands are released. It must not
    # block or issue a mgmt command: a command held by a new absence would
    # wait for this thread, which is the one that ends absences.
    attr_accessor :on_controller_restored

    # Is the controller present, restored after any absence, and has no
    # command reported an absence the presence watcher has yet to look at?
    def controller_ready?
      @index_mutex.synchronize { ready_locked? }
    end

    # A callable taking one argument, the uppercase address string, that
    # dispatch_event invokes on every LE Device Connected event, after the Link
    # is recorded and the event is on connection_events. The Runner installs its
    # GATT handoff here so an auto-connected Link reaches the scanner straight
    # off the reader thread: the discovery thread that drains connection_events
    # can be blocked for seconds inside a synchronous mgmt command (an Add Device
    # the kernel serialised behind an in-flight LE connect was measured at 4.5 s
    # on device), which is longer than the 2 s HCI_DISCONN_TIMEOUT an unheld LE
    # Link survives.
    #
    # The callback runs ON THE READER THREAD, so it must not block and must not
    # issue a mgmt command (see reader_loop: the reader delivers command replies,
    # so waiting on one here deadlocks). The Runner's does one mutex-guarded
    # hash lookup and GattScanner#handoff, which spawns a thread; no I/O.
    # Whatever it raises is caught in dispatch_event and logged, never
    # propagated, and the event it was told about is already queued.
    #
    # Readable so the Runner specs can confirm what was installed: a Proc
    # with gatt_scan on, nil with it off (Requirement 2.13).
    attr_accessor :on_device_connected

    # A callable taking nothing, run on the reader thread after each event put
    # on connection_events, so the thread that drains the queue can wait for
    # it. Same limits as on_device_connected: no blocking, no mgmt command.
    attr_accessor :on_connection_event

    # Sequence number of the last event queued on connection_events (0 before
    # the first). Each event carries its own as :seq, so the discovery thread
    # can tell an event queued before a point it recorded from one after.
    attr_reader :connection_event_seq

    # When discovery last ran a whole pass (FULL_PASS), or when this Mgmt was
    # created. on_connection_event also reports the end of one.
    attr_reader :full_pass_at

    # Power ons answered with SUCCESS that left the radio off (see power_on).
    attr_reader :power_on_ignored_count

    # True when the controller is currently discovering, per the kernel's own
    # Discovering events rather than what we last asked for.
    def discovering?
      @discovering
    end

    # How long discovery has been continuously OFF, in seconds, or 0.0 when it is
    # on. Ground truth from the kernel's Discovering events.
    #
    # This is what the discovery-off budget should be measured against. A caller
    # timing its own phase cannot see time already spent with discovery off by an
    # earlier phase, and that undercounting is how a 6s budget produced a 35s
    # window on device.
    def discovery_off_for
      return 0.0 if @discovering
      Time.now - @discovering_since
    end

    # Percentage (0-100) of wall-clock time the controller has been discovering
    # since this Mgmt was created. Includes the in-progress interval so it stays
    # current between Discovering events.
    def scanning_percentage
      now     = Time.now
      elapsed = now - @discovering_since
      on      = @scan_on_time  + (@discovering ? elapsed : 0.0)
      off     = @scan_off_time + (@discovering ? 0.0 : elapsed)
      total   = on + off
      return 0.0 if total <= 0
      (on / total) * 100.0
    end

    # Read the controller's own Bluetooth address via mgmt Read Controller
    # Information. Returns an uppercase colon-separated MAC or nil.
    def read_address
      response = exec_command(CMD_READ_CONTROLLER_INFO)
      _command, status = self.class.command_result(response)
      return nil unless status == STATUS_SUCCESS
      @address ||= self.class.parse_address(response[3, 6])
    end

    # [supported_settings, current_settings] from Read Controller Information, or
    # nil if the command failed.
    #
    # Response layout after the 2-byte opcode and 1-byte status: bdaddr(6),
    # version(1), manufacturer(2), supported_settings(4), current_settings(4).
    def read_settings
      response = exec_command(CMD_READ_CONTROLLER_INFO)
      _command, status = self.class.command_result(response)
      return nil unless status == STATUS_SUCCESS
      return nil unless response.bytesize >= 20
      @address ||= self.class.parse_address(response[3, 6])
      [response[12, 4].unpack1("V"), response[16, 4].unpack1("V")]
    end

    # Bluetooth version, manufacturer and supported settings, which tell models
    # apart, or nil if the command failed.
    def read_model
      response = exec_command(CMD_READ_CONTROLLER_INFO)
      return nil unless status_of(response) == STATUS_SUCCESS && response.bytesize >= 20
      { version: response.getbyte(9), manufacturer: response[10, 2].unpack1("v"),
        settings: response[12, 4].unpack1("V") }
    end

    # Render a settings bitmask as "0x000000c1 (POWERED BREDR LE)".
    def self.settings_label(settings)
      names = SETTING_NAMES.select { |bit, _name| (settings & bit) != 0 }.values
      format("0x%08x (%s)", settings, names.empty? ? "none" : names.join(" "))
    end

    # Enable/disable the LE transport (mgmt Set LE). Returns the status byte.
    def set_le(enable)
      status_of(exec_command(CMD_SET_LE, [enable ? 0x01 : 0x00].pack("C")))
    end

    # Enable/disable the BR/EDR transport (mgmt Set BR/EDR). Returns the status
    # byte. NB the kernel refuses this while LE is disabled, which is why
    # ensure_transports_enabled does LE first.
    def set_bredr(enable)
      status_of(exec_command(CMD_SET_BREDR, [enable ? 0x01 : 0x00].pack("C")))
    end

    # Turn on every transport the controller supports but currently has disabled,
    # then settle on a discovery type covering only what is actually enabled.
    #
    # Why this exists: Start Discovery's type is checked against the ENABLED
    # transports, not the supported ones. Asking for interleaved (BR/EDR + LE)
    # while either is disabled fails the whole command with REJECTED - not a
    # partial success - so one disabled transport takes down all discovery. A
    # production DART showed exactly this: supported BREDR+LE, current BREDR only,
    # and every Start Discovery answered 0x0b REJECTED, which also meant no LE
    # work of any kind could run there.
    #
    # LE is enabled before BR/EDR because the kernel rejects Set BR/EDR while LE
    # is off (a dual-mode controller is not allowed to be BR/EDR-only through this
    # interface).
    #
    # The two transports do not behave the same way, which was measured on a DART
    # rather than assumed:
    #   LE    Set while powered succeeds and the flag takes immediately
    #         (0x00000081 -> 0x004c0281, the kernel bringing up the LE-dependent
    #         settings with it).
    #   BREDR Set while powered answers 0x0b REJECTED in both directions, so it
    #         needs the radio down - see enable_powered_down.
    #
    # Returns the discovery address-type mask to use, and caches it for
    # start_discovery and the reader thread's re-arm.
    def ensure_transports_enabled
      supported, current = read_settings
      if supported.nil?
        BlueHydra.logger.error("mgmt: could not read controller settings on #{device}")
        return @enabled_discovery_type = nil
      end

      BlueHydra.logger.info("mgmt: #{device} supported settings #{self.class.settings_label(supported)}")
      BlueHydra.logger.info("mgmt: #{device} current settings   #{self.class.settings_label(current)}")

      attempted = {}
      attempted[:le] = enable_transport(:le, SETTING_LE, supported, current) { |on| set_le(on) }
      # BR/EDR is the one that needs the radio down - see enable_powered_down.
      attempted[:bredr] = enable_transport(:bredr, SETTING_BREDR, supported, current,
                                          powered_down_retry: true) { |on| set_bredr(on) }

      # Re-read rather than assume: a Set that reported success can still leave the
      # flag clear, and the whole point is to ask only for what is really enabled.
      _supported, current = read_settings
      if current.nil?
        # A failed re-read is NOT the same as "nothing is enabled". Treating it as
        # zero would claim both transports are dead on a controller that is in fact
        # scanning happily: two bogus WARN events, and a CUI reading "NO TRANSPORT
        # ENABLED" while devices stream in. Stay undetermined instead - discovery
        # falls back to asking for everything, which is what we did before any of
        # this existed.
        BlueHydra.logger.error("mgmt: could not re-read controller settings on #{device}, transports undetermined")
        return @enabled_discovery_type = nil
      end
      BlueHydra.logger.info("mgmt: #{device} settings after transport setup #{self.class.settings_label(current)}")

      @enabled_transport_names = enabled_transport_names(current)
      @enabled_discovery_type  = discovery_type_for(current)
      BlueHydra.logger.info(
        "mgmt: #{device} discovery type 0x%02x (%s)" %
        [@enabled_discovery_type, @enabled_transport_names.join("+")]
      )

      # Both transports are expected to work. Report each one that ends up
      # unusable exactly once, from the re-read rather than from what a Set
      # claimed, so the warning and its event describe the real end state.
      #
      # Last, so that a notification failure cannot cost us the discovery type we
      # just worked out - the rescue below would otherwise discard it.
      report_transport(:le, SETTING_LE, supported, current, attempted[:le])
      report_transport(:bredr, SETTING_BREDR, supported, current, attempted[:bredr])

      @enabled_discovery_type
    rescue => e
      # Best effort, like configure_no_pairing: fall back to the previous
      # behaviour of asking for everything rather than refusing to scan.
      BlueHydra.logger.error("mgmt: transport setup failed on #{device}: #{e.message}")
      @enabled_discovery_type = nil
    end

    # The discovery address-type mask to use: whatever ensure_transports_enabled
    # settled on, or everything if it never ran or could not tell.
    def discovery_type
      @enabled_discovery_type || ADDR_TYPE_ALL
    end

    # The transports actually enabled, e.g. ["BREDR", "LE"], or nil when
    # ensure_transports_enabled has not determined them. An EMPTY array is
    # meaningful and distinct from nil: the controller has neither transport on,
    # so nothing can be discovered. Read by the CUI to label what it is counting.
    def enabled_transports
      @enabled_transport_names
    end

    # Enable device discovery. The reader thread keeps it alive (re-issuing Start
    # Discovery whenever the kernel reports discovery stopped) until
    # stop_discovery is called. Returns the mgmt status byte.
    # Defaults to the transports actually enabled on this controller (see
    # ensure_transports_enabled) rather than unconditionally asking for both.
    #
    # One that gets no reply in time still waits in the kernel, behind the LE
    # connects in flight (see restart_discovery), and turns discovery on after
    # them. That is BUSY, the kernel's own answer to a second request meanwhile.
    def start_discovery(address_type = nil)
      address_type ||= discovery_type
      @discovery_address_type = address_type
      @discovery_suppressed   = false
      @discovery_starting     = true
      status_of(exec_command(CMD_START_DISCOVERY, [address_type].pack("C")))
    rescue Timeout::Error => e
      BlueHydra.logger.info("#{e.message}, discovery starts once the kernel gets to it")
      STATUS_BUSY
    ensure
      @discovery_starting = false
    end

    # Disable device discovery (and stop the reader auto-restarting it). Returns
    # the mgmt status byte.
    # The type must match what discovery was STARTED with - the kernel answers
    # INVALID_PARAMS when it does not - so this defaults to the same derived type.
    def stop_discovery(address_type = nil)
      address_type ||= @discovery_address_type || discovery_type
      @discovery_suppressed = true
      status_of(exec_command(CMD_STOP_DISCOVERY, [address_type].pack("C")))
    end

    # Power the controller on/off via mgmt Set Powered. Returns status byte.
    #
    # Powering off drops every Link, and the kernel is not relied on to report a
    # Device Disconnected for each one, so the link-up set is emptied here. In
    # an ensure, after the command: a Device Connected the reader thread records
    # while the power-off is in flight is dropped too, and a refused or failed
    # power-off still clears it. A wrongly cleared entry costs one Walk a
    # `disconnected` outcome; a stale one would let a Walk connect with no Link
    # up, which asks the kernel to create one (see link_up?).
    def set_powered(powered)
      status = if powered
                 power_on { exec_command(CMD_SET_POWERED, POWER_ON) }
               else
                 status_of(exec_command(CMD_SET_POWERED, POWER_OFF))
               end
      if powered && status == STATUS_FAILED && @address == NO_ADDRESS
        status = power_on_with_static_address
      end
      status
    ensure
      @link_mutex.synchronize { @link_up.clear } unless powered
    end

    # The static random address this Mgmt set because the controller had no
    # address (see power_on_with_static_address), or nil when it set none on
    # the current kernel device: a controller that comes back is a new one,
    # and bluetoothd may have given it its own address before the restore.
    def assigned_static_address
      @index_mutex.synchronize { @static_address if @static_address_generation == @controller_generation }
    end

    # A random static address: the two most significant bits set, and the
    # other 46 bits neither all 0 nor all 1 (Core Vol 6 Part B 1.3.2.1).
    def self.random_static_address
      loop do
        bytes = SecureRandom.random_bytes(6).bytes
        bytes[0] |= 0xC0
        rest = [bytes[0] & 0x3F, *bytes[1..]]
        next if rest.all?(&:zero?) || (rest[0] == 0x3F && rest[1..].all? { |b| b == 0xFF })
        return bytes.map { |b| format("%02X", b) }.join(":")
      end
    end

    # Monotonic time (Process::CLOCK_MONOTONIC, the clock GattWalker measures
    # with) at which the reader thread saw an LE Device Connected for
    # +address+, or nil when no LE Link to it is up: never connected, LE Device
    # Disconnected or Connect Failed since, or the controller powered off
    # since. A dual-mode device's BR/EDR link does not count.
    #
    # The Gatt_Walker asks this immediately before connecting its ATT bearer,
    # because a connect with no Link up does not fail, it creates a new LE
    # connection (l2cap_chan_connect -> hci_connect_le_scan), and it reports
    # its own clock minus this time as the handoff lag.
    #
    # Accurate to one reader-thread iteration: a Link that dropped but whose
    # Device Disconnected is still unread reads as up. +address+ is matched
    # case-insensitively against the uppercase form parse_address produces.
    def link_up?(address)
      key = address.to_s.upcase
      @link_mutex.synchronize { @link_up[key] }
    end

    # Add a device to the controller's auto-connect list (mgmt Add Device).
    # Returns the mgmt status byte.
    def add_device(address, address_type, action = ACTION_AUTO_CONNECT)
      params = self.class.pack_address(address) + [address_type, action].pack("CC")
      status_of(exec_command(CMD_ADD_DEVICE, params))
    end

    # Remove a device from the auto-connect list (mgmt Remove Device). Returns
    # the mgmt status byte.
    def remove_device(address, address_type)
      params = self.class.pack_address(address) + [address_type].pack("C")
      status_of(exec_command(CMD_REMOVE_DEVICE, params))
    end

    # Remove Device for BDADDR_ANY (type BR/EDR) empties the controller's
    # auto-connect list (le_conn_params, bar disabled and explicit-connect
    # entries) and its BR/EDR accept list, whoever added them, bluetoothd's
    # entries for paired devices included (remove_device in
    # net/bluetooth/mgmt.c). Returns the mgmt status byte.
    def remove_all_devices
      remove_device("00:00:00:00:00:00", ADDR_TYPE_BREDR)
    end

    # Set whether the controller will bond (mgmt Set Bondable). Returns status.
    def set_bondable(bondable)
      status_of(exec_command(CMD_SET_BONDABLE, [bondable ? 0x01 : 0x00].pack("C")))
    end

    # Set the controller's IO capability (mgmt Set IO Capability). Returns status.
    def set_io_capability(capability = IO_CAP_NO_INPUT_NO_OUTPUT)
      status_of(exec_command(CMD_SET_IO_CAPABILITY, [capability].pack("C")))
    end

    # Configure the controller so info/reachability connects never bond or
    # prompt for a PIN/passkey: non-bondable + NoInputNoOutput IO capability.
    # These are stored controller settings that persist across power cycles, so
    # this only needs to run at startup and after the controller comes back
    # as a new kernel device. Best effort - a failure degrades pairing
    # suppression but must never block discovery. Combined with the reader
    # thread auto-rejecting pairing-request events (dispatch_event), no bond is
    # ever formed and nothing blocks on a prompt.
    def configure_no_pairing
      status = set_bondable(false)
      BlueHydra.logger.warn("mgmt: set_bondable(off) status #{self.class.status_label(status)}") unless status == STATUS_SUCCESS
      status = set_io_capability(IO_CAP_NO_INPUT_NO_OUTPUT)
      BlueHydra.logger.warn("mgmt: set_io_capability(NoInputNoOutput) status #{self.class.status_label(status)}") unless status == STATUS_SUCCESS
    rescue => e
      BlueHydra.logger.error("mgmt: configure_no_pairing failed: #{e.message}")
    end

    # Declare that we are shutting down: stop re-arming discovery.
    #
    # Called before the shutdown reset, not by #close, because the gap between the
    # two is the whole problem. #close cannot carry this - the reader thread must
    # still be alive through the shutdown reset to deliver its command replies, so
    # by the time #close runs the unwanted re-arms have already happened. Observed
    # on device: a Set Powered(off) during Runner#stop, answered 17ms later with
    # "kernel stopped discovery, restarting to keep scanning continuous", then a
    # watchdog re-arm 2s after that.
    #
    # One-way on purpose. There is no resume, and a flag that could be cleared
    # would eventually be cleared by start_discovery.
    #
    # It also ends not-ready recovery: from here on a command is neither held
    # for an absent controller nor followed by rfkill-reset (exec_untracked).
    def stopping!
      @stopping = true
    end

    # Stop the reader and presence watcher threads and close the control
    # socket.
    def close
      @running = false
      @index_mutex.synchronize { @index_cv.broadcast }
      @reader_wake.ring
      [@reader_thread, @presence_thread].each do |thread|
        thread.join(CLOSE_JOIN_TIMEOUT) if thread && thread != Thread.current
      end
      @reader_thread   = nil
      @presence_thread = nil
      @io_mutex.synchronize { close_socket }
    end

    # ------------------------------------------------------------------
    # framing helpers (pure / no I/O, so they are easy to unit test)
    # ------------------------------------------------------------------

    # Encode a mgmt packet (command or event): header + params.
    def self.encode_packet(opcode, index, params = "")
      [opcode, index, params.bytesize].pack("S<S<S<") + params.b
    end

    # Decode a mgmt packet into [opcode/event, index, params].
    def self.decode_packet(bytes)
      bytes = bytes.b
      opcode, index, len = bytes[0, 6].unpack("S<S<S<")
      [opcode, index, bytes[6, len]]
    end

    # Extract [command_opcode, status] from a Command Complete / Command Status
    # event's parameters.
    def self.command_result(params)
      params.b.unpack("S<C") # command opcode (__le16), status (__u8)
    end

    # True when +address+ is an "identity address" as the kernel defines it, and
    # therefore usable with Add Device.
    #
    # Mirrors hci_is_identity_address (include/net/bluetooth/hci_core.h):
    #
    #   if (addr_type == ADDR_LE_DEV_PUBLIC)     return true;
    #   if ((addr->b[5] & 0xc0) == 0xc0)         return true;   /* random STATIC */
    #   return false;
    #
    # add_device guards on this before touching the connection parameters ("Add
    # Device allows only identity addresses") and answers INVALID_PARAMS for
    # anything else. That rejects both resolvable private addresses (top two bits
    # 01) and non-resolvable ones (top two bits 00) - which is most privacy-
    # enabled LE hardware, so calling Add Device for them is a guaranteed-failed
    # round-trip. Those devices need a direct connect instead (BlueHydra::
    # LeConnect); the kernel's own connect path has no such restriction.
    #
    # b[5] is the most significant byte, i.e. the FIRST octet of the printed MAC.
    def self.identity_address?(address, address_type)
      return true  if address_type == LE_PUBLIC
      return false unless address_type == LE_RANDOM
      msb = address.to_s.split(":").first.to_i(16)
      (msb & 0xc0) == 0xc0
    end

    # Render a 6 byte little-endian BD_ADDR into an uppercase big-endian MAC
    # string, or nil if the bytes are the wrong size.
    def self.parse_address(bytes)
      return nil unless bytes && bytes.bytesize == 6
      bytes.b.bytes.reverse.map { |byte| format("%02X", byte) }.join(":")
    end

    # Pack a MAC string ("AA:BB:CC:DD:EE:FF") into a 6 byte little-endian
    # BD_ADDR (inverse of parse_address).
    def self.pack_address(mac)
      mac.split(":").reverse.map { |hex| hex.to_i(16) }.pack("C*")
    end

    private

    # Issue a command and return the raw Command Complete/Status parameters
    # (command opcode + status + any response data).
    #
    # On a Mgmt that tracks presence and is not stopping, the command is first
    # held while the controller is absent (await_controller), and a not-ready
    # answer is recovered from before it is sent again:
    #   INVALID_INDEX, or rfkill-reset finding no such device: reported to the
    #     presence watcher, and sent again once the controller is back and
    #     restored, up to MAX_RETURNS_PER_COMMAND times.
    #   NOT_POWERED / RFKILLED on a present controller: powered on, after an
    #     rfkill-reset if need be (recover_not_ready), then one retry.
    # Once a wait has timed out, ControllerAbsentError is raised at once and
    # nothing is sent.
    #
    # Commands the presence watcher sends itself (its probes and the restore)
    # go straight to the socket. Everything else goes to exec_untracked.
    #
    # One socket-reopen retry on I/O error, in send_and_wait.
    def exec_command(opcode, params = "")
      return send_and_wait(opcode, params) if on_presence_thread?
      return exec_untracked(opcode, params) unless @wait_for_controller && !@stopping

      returns   = 0
      recovered = false
      loop do
        generation = await_controller
        response   = send_and_wait(opcode, params)
        status     = status_of(response)
        return response unless NOT_READY_STATUSES.include?(status)

        # INVALID_INDEX means there is no usable controller at this index:
        # it was removed (a controller reset re-enumerates it) or it is still
        # in setup. rfkill cannot help either way, and blocking one that is in
        # setup makes the kernel close it when setup ends (hci_power_on_sync
        # in net/bluetooth/hci_sync.c), so it goes straight to the watcher.
        absent = status == STATUS_INVALID_INDEX
        unless absent
          raise BluezNotReadyError if recovered
          recovered = true
          outcome = recover_not_ready(opcode, status)
          raise BluezNotReadyError if outcome == :failed
          absent = outcome == :controller_absent
        end
        next unless absent

        if (returns += 1) > MAX_RETURNS_PER_COMMAND
          BlueHydra.logger.error(
            format("mgmt: %s still answers opcode 0x%04x with %s after coming back %d times",
                   device, opcode, self.class.status_label(status), MAX_RETURNS_PER_COMMAND)
          )
          raise BluezNotReadyError
        end
        report_absence(generation)
      end
    end

    # A command on a Mgmt without presence tracking (the load-time address
    # read), or sent once stopping! has been called.
    #
    # Once stopping, a not-ready status is handed back unretried, for the
    # caller to log like any other failed status. The one caller is the
    # shutdown reset, which only clears the kernel's auto-connect list: a
    # controller that is not ready has no list worth clearing, and the next
    # start runs its own reset and recovery. Running rfkill-reset here used to
    # log an error against an hci0 that was not there, just after the FATAL
    # for it.
    #
    # Without tracking, INVALID_INDEX is handed back at once: there is nothing
    # to wait with, and rfkill-reset cannot bring back a controller that is not
    # there (see exec_command). Other not-ready answers get recover_not_ready
    # and one retry; an absent controller counts as recovered there, so the retry
    # happens at once.
    def exec_untracked(opcode, params)
      response = send_and_wait(opcode, params)
      status   = status_of(response)
      return response unless NOT_READY_STATUSES.include?(status)
      return response if @stopping

      if status == STATUS_INVALID_INDEX
        BlueHydra.logger.warn("mgmt: #{device} is absent (status #{self.class.status_label(status)})")
        return response
      end

      raise BluezNotReadyError if recover_not_ready(opcode, status) == :failed

      response = send_and_wait(opcode, params)
      raise BluezNotReadyError if NOT_READY_STATUSES.include?(status_of(response))
      response
    end

    # Hold a command while the controller is absent or being restored, so
    # nothing goes to a controller that is not there and nothing reaches a
    # returned one before its restore has run. Returns the controller
    # generation the command is sent in, for report_absence. Raises
    # ControllerAbsentError once a wait has timed out.
    #
    # Taken before @cmd_lock, so a held command blocks nobody, the presence
    # watcher's restore included. A closed Mgmt holds nothing.
    def await_controller
      @index_mutex.synchronize do
        loop do
          raise ControllerAbsentError.new(monotonic_now - @absent_since) if @presence == :gone
          return @controller_generation if ready_locked? || !@running
          @index_cv.wait(@index_mutex)
        end
      end
    end

    # Tell the presence watcher that a command sent in +generation+ found the
    # controller absent.
    def report_absence(generation)
      @absence_reports << [generation, monotonic_now]
      @index_mutex.synchronize { @index_cv.broadcast }
    end

    # controller_ready?, with @index_mutex held.
    def ready_locked?
      @presence == :present &&
        @index_removed_count == @handled_removal_count &&
        @absence_reports.empty?
    end

    def on_presence_thread?
      Thread.current[:blue_hydra_mgmt_presence].equal?(self)
    end

    def start_presence_watcher
      return if @presence_thread && @presence_thread.alive?
      # A wait that timed out is the only one; see presence_loop.
      return if @index_mutex.synchronize { @presence == :gone }
      @presence_thread = Thread.new do
        Thread.current[:blue_hydra_mgmt_presence] = self
        presence_loop
      end
    end

    # The presence watcher thread: the one place a controller drop is handled.
    #
    # It waits for an absence (the reader thread's Index Removed for this
    # index, or a command's report), waits up to CONTROLLER_RETURN_TIMEOUT for
    # the controller to answer again, restores it, and releases the commands
    # await_controller is holding. That happens whether or not a command is
    # waiting: a controller that comes back on its own powers itself off 2 s
    # after setup and, on a dual-mode part, has LE disabled, and with no
    # command in flight nothing else would notice before the next cycle's
    # Start Discovery was refused.
    #
    # It cannot be the reader thread: its probes and restore are ordinary
    # commands, and the reader is what delivers their replies.
    #
    # A wait that times out goes to on_controller_gone and ends the thread,
    # leaving the state :gone. Only StandardError is rescued, so an exit from
    # that callback ends the process. A failure while absent resumes the same
    # absence rather than dropping it, since held commands are waiting on it.
    def presence_loop
      while @running
        begin
          absence = resume_absence || next_absence
          break unless absence
          break unless handle_absence(*absence)
        rescue => e
          BlueHydra.logger.error("mgmt presence watcher: #{e.class}: #{e.message}")
          sleep PRESENCE_ERROR_PAUSE
        end
      end
    end

    def resume_absence
      @index_mutex.synchronize { @presence == :absent ? [@absent_since, false] : nil }
    end

    # Block until there is an absence to handle, mark the controller absent
    # and return [when the absence began, whether the kernel announced it with
    # Index Removed]; nil once the Mgmt is closed.
    #
    # Removals are counted rather than read from @index_removed_at, so an
    # Index Removed and Index Added that both arrive before this wakes still
    # mean a new kernel device that needs restoring. A report from a command
    # sent before the last restore describes the old device, which that
    # restore already covered, so it is dropped.
    def next_absence
      @index_mutex.synchronize do
        loop do
          return nil unless @running
          reported = nil
          dropped  = false
          until @absence_reports.empty?
            generation, at = @absence_reports.pop(true)
            if generation == @controller_generation
              reported ||= at
            else
              dropped = true
            end
          end
          removed = @index_removed_count != @handled_removal_count
          if removed || reported
            @handled_removal_count  = @index_removed_count
            removed_at              = removed ? @index_removed_at : nil
            @absent_since           = [removed_at, reported].compact.min || monotonic_now
            @presence               = :absent
            @controller_drop_count += 1
            @index_cv.broadcast
            return [@absent_since, !removed_at.nil?]
          end
          @index_cv.broadcast if dropped
          @index_cv.wait(@index_mutex)
        end
      end
    end

    # Wait for the controller, restore it and release held commands. Returns
    # true when it was restored, false when the wait timed out or the Mgmt
    # was closed.
    def handle_absence(since, announced)
      return false unless wait_for_controller_return(since, announced)
      restore_controller_after_return
      index = @index_mutex.synchronize do
        @controller_generation += 1
        @presence = :present
        @index_cv.broadcast
        @index
      end
      @reader_wake.ring
      controller_restored(index)
      true
    rescue ControllerAbsentError => e
      controller_gone(e)
      false
    end

    # Block until the controller at this index answers again, or raise
    # ControllerAbsentError once CONTROLLER_RETURN_TIMEOUT has passed since
    # +started+. Returns the seconds the controller was absent, or nil when
    # the Mgmt was closed while waiting.
    #
    # A removal announced more than CONTROLLER_RETURN_TIMEOUT ago therefore
    # ends after one confirming read.
    #
    # The Index Added count is read before the confirming read, so an Index
    # Added that lands while that read is in flight still ends the next wait.
    # The read is needed because an Index Added sent before the wait began is
    # gone.
    def wait_for_controller_return(started, announced)
      entered  = monotonic_now
      deadline = started + CONTROLLER_RETURN_TIMEOUT
      if announced
        BlueHydra.logger.warn(
          format("mgmt: %s is absent (removed %.1fs ago), waiting up to %ds more for it to come back",
                 device, entered - started, [deadline - entered, 0].max.round)
        )
      else
        BlueHydra.logger.warn("mgmt: #{device} is absent, waiting up to #{CONTROLLER_RETURN_TIMEOUT}s for it to come back")
      end
      loop do
        return nil unless @running
        seen, others, removals = @index_mutex.synchronize do
          [@index_added_count, @other_index_added_count, @index_removed_count]
        end
        present = controller_present? || follow_moved_controller
        now     = monotonic_now
        if present
          absorb_removals(removals)
          waited = now - started
          BlueHydra.logger.info(format("mgmt: %s came back after %.1fs, powering it on", device, waited))
          return waited
        end
        remaining = deadline - now
        raise ControllerAbsentError.new(now - started) if remaining <= 0
        wait_for_index_added(seen, others, remaining)
      end
    end

    # Removals counted before a read that found the controller belong to the
    # absence being handled: a command's INVALID_INDEX can arrive before the
    # kernel's Index Removed (measured 0.13 s on an MT7925), and that removal
    # would otherwise start a second absence right after this restore.
    def absorb_removals(removals)
      @index_mutex.synchronize do
        @handled_removal_count = removals if removals > @handled_removal_count
      end
    end

    # Wait up to +remaining+ seconds for an Index Added, for this index past
    # +seen+ or for another past +others+, or for the Mgmt to close. Returns at
    # once if one has already arrived.
    def wait_for_index_added(seen, others, remaining)
      @index_mutex.synchronize do
        if @index_added_count == seen && @other_index_added_count == others && @running
          @index_cv.wait(@index_mutex, remaining)
        end
      end
    end

    # Our controller's path and identity, read at construction; nil without
    # an identify callable or when it fails.
    def read_key(index)
      @identify&.call(index)
    rescue => e
      BlueHydra.logger.debug("mgmt: reading hci#{index}'s path and identity failed: #{e.class}: #{e.message}")
      nil
    end

    def comparable?
      !@own_key.nil? && !(@own_key.path.nil? && @own_key.identity.nil?)
    end

    # Does the controller at +index+ have our sysfs path or our debugfs
    # identity? The address alone does not tell controllers with no public
    # address apart (all 00:00:00:00:00:00), nor clones that share one.
    def same_controller?(index)
      return false unless comparable?
      key = read_key(index)
      return false unless key
      return true if @own_key.path && key.path == @own_key.path
      !@own_key.identity.nil? && key.identity == @own_key.identity
    end

    # Find the controller under another index by its address and move this
    # Mgmt to it. The index changes when the old one is still referenced as
    # the controller re-registers: measured on an MT7925 whose firmware setup
    # timed out inside a power-on (btmtk resets the USB device from
    # hci_dev_open), and whenever it was not on the lowest free index.
    def follow_moved_controller
      return false unless @address
      matches = (controller_indexes || []).reject { |candidate| candidate == @index }.select do |candidate|
        info = send_and_wait(CMD_READ_CONTROLLER_INFO, "", index: candidate)
        status_of(info) == STATUS_SUCCESS && self.class.parse_address(info[3, 6]) == @address
      end
      pick =
        if matches.size == 1 && @address != NO_ADDRESS
          matches.first
        else
          told_apart = matches.select { |candidate| same_controller?(candidate) }
          told_apart.first if told_apart.size == 1
        end
      unless pick
        unless matches.empty?
          BlueHydra.logger.debug(
            "mgmt: #{matches.size} controllers answer with #{device}'s address and nothing tells " \
            "one of them apart as #{device}; not following"
          )
        end
        return false
      end
      old = device
      @index_mutex.synchronize do
        @index = pick
        @index_move_count += 1
      end
      BlueHydra.logger.warn("mgmt: #{old} came back as #{device}")
      true
    rescue => e
      BlueHydra.logger.debug("mgmt: looking for #{device} under another index failed: #{e.class}: #{e.message}")
      false
    end

    # Does the controller answer at this index? Sent directly rather than
    # through exec_command, which would treat INVALID_INDEX as not-ready. A
    # read that fails some other way counts as no answer; the next Index Added
    # or the deadline ends the wait. Another controller can take the index
    # while ours is away (ours then comes back under another one), so an
    # answer with a different address is not ours, and neither is one with
    # the all-zero address that its path or identity says is another.
    def controller_present?
      response = send_and_wait(CMD_READ_CONTROLLER_INFO, "")
      status = status_of(response)
      return false if status == STATUS_INVALID_INDEX
      return true unless status == STATUS_SUCCESS && @address
      answered = self.class.parse_address(response[3, 6])
      if answered == @address
        return true if @address != NO_ADDRESS || !comparable? || same_controller?(@index)
      end
      BlueHydra.logger.debug("mgmt: #{device} is now another controller")
      false
    rescue => e
      BlueHydra.logger.debug("mgmt: presence read on #{device} failed: #{e.class}: #{e.message}")
      false
    end

    # The wait timed out: hand the error to on_controller_gone, then release
    # held commands, which raise the same error.
    def controller_gone(error)
      callback = @on_controller_gone
      if callback
        callback.call(error)
      else
        BlueHydra.logger.error("mgmt: #{device} did not come back (#{error.message})")
      end
    rescue => e
      BlueHydra.logger.error("mgmt: on_controller_gone callback raised #{e.class}: #{e.message}")
    ensure
      @index_mutex.synchronize do
        @presence = :gone
        @index_cv.broadcast
      end
    end

    # hci_dev_open_sync refuses to power on a controller with neither a public
    # nor a static address (EADDRNOTAVAIL, which mgmt reports as FAILED). That
    # is every LE-only controller without a public address (Zephyr HCI
    # firmware) until something sets a static one: bluetoothd does, and a
    # controller that comes back has lost it. Set Static Address needs the
    # controller off, as a failed power-on leaves it. One address per process,
    # so the identity stays the same across restores. During a restore the
    # address belongs to the generation the restore is about to start.
    def power_on_with_static_address
      generation = @index_mutex.synchronize do
        @static_address ||= self.class.random_static_address
        @presence == :absent ? @controller_generation + 1 : @controller_generation
      end
      set = status_of(exec_command(CMD_SET_STATIC_ADDRESS, self.class.pack_address(@static_address)))
      unless set == STATUS_SUCCESS
        BlueHydra.logger.warn(
          "mgmt: #{device} has no address and setting a static one failed (status #{self.class.status_label(set)})"
        )
        return STATUS_FAILED
      end
      @index_mutex.synchronize { @static_address_generation = generation }
      BlueHydra.logger.info(
        "mgmt: #{device} has no public or static address; set static random address #{@static_address}"
      )
      power_on { exec_command(CMD_SET_POWERED, POWER_ON) }
    end

    # Yields to send Set Powered on, and returns the status of the reply.
    #
    # The kernel can answer SUCCESS and leave the radio off, which only the
    # settings in the reply show. A power off is answered, and its pending
    # command freed, before its completion runs (__mgmt_power_off); a power on
    # allocated at the same address meanwhile is taken for it by
    # mgmt_pending_valid, answered and discarded. Seen on an MT7925 in 1 of
    # 1697 power cycles. The completion that sends
    # that reply is the last user of the old command, so sending again at once
    # is safe.
    def power_on
      POWER_ON_ATTEMPTS.times do
        response = yield
        status   = status_of(response)
        settings = response.byteslice(3, 4)
        return status unless status == STATUS_SUCCESS && settings&.bytesize == 4 &&
                             (settings.unpack1("V") & SETTING_POWERED).zero?
        @power_on_ignored_count += 1
        BlueHydra.logger.warn("mgmt: #{device} answered power on with SUCCESS but is still off")
      end
      STATUS_NOT_POWERED
    end

    # Bring a controller that refused +opcode+ with +status+ back up, so that
    # the command can be sent again. Returns :recovered, :failed or
    # :controller_absent.
    #
    # Unblocking rfkill only clears the block (hci_rfkill_set_block), and
    # rfkill-reset blocks a controller that was not blocked, which powers it
    # off. The radio is on again only after a Set Powered.
    def recover_not_ready(opcode, status)
      BlueHydra.logger.warn(
        format("mgmt: %s not ready (status %s), attempting recovery", device, self.class.status_label(status))
      )
      turns_on = opcode == CMD_SET_POWERED
      unless turns_on || status == STATUS_RFKILLED
        outcome = power_on_outcome
        return outcome unless outcome == :failed
      end

      outcome = rfkill_reset_outcome
      return outcome if turns_on || outcome != :recovered
      power_on_outcome
    end

    def power_on_outcome
      status = power_on { send_and_wait(CMD_SET_POWERED, POWER_ON) }
      case status
      when STATUS_SUCCESS
        BlueHydra.logger.info("mgmt: #{device} powered back on")
        :recovered
      when STATUS_INVALID_INDEX
        :controller_absent
      else
        BlueHydra.logger.warn("mgmt: #{device} did not power back on (status #{self.class.status_label(status)})")
        :failed
      end
    end

    def controller_restored(index)
      @on_controller_restored&.call(index)
    rescue => e
      BlueHydra.logger.error("mgmt: on_controller_restored callback raised #{e.class}: #{e.message}")
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # A controller that comes back is a new kernel device. It powers itself
    # off 2 s after setup unless Set Powered arrives, a dual-mode one starts
    # with LE disabled, and every Link went with the old device, which no
    # Device Disconnected is relied on to report. Best effort like the two
    # setup calls it ends with: whatever fails is logged, and the controller
    # is released to the held commands anyway, which see their own statuses.
    def restore_controller_after_return
      @link_mutex.synchronize { @link_up.clear }
      status = set_powered(true)
      unless status == STATUS_SUCCESS
        BlueHydra.logger.error(
          "mgmt: power on of #{device} after it came back failed (status #{self.class.status_label(status)})"
        )
      end
      ensure_transports_enabled
      configure_no_pairing
      resume_discovery_after_return
    rescue => e
      BlueHydra.logger.error("mgmt: restoring #{device} after it came back failed: #{e.class}: #{e.message}")
    end

    # Discovery went with the old kernel device. Runs on the presence watcher
    # before held commands are released, so a held Stop Discovery still stops
    # it. A held Start Discovery is sent again on its own.
    def resume_discovery_after_return
      return if @stopping || @discovery_suppressed || @discovery_starting || @discovery_address_type.nil?
      status = status_of(exec_command(CMD_START_DISCOVERY, [@discovery_address_type].pack("C")))
      return if self.class.discovery_on?(status)
      BlueHydra.logger.warn(
        "mgmt: restarting discovery on #{device} after it came back failed (status #{self.class.status_label(status)})"
      )
    end

    # Ensure the socket/reader are up, send the command, and block until the
    # reader thread delivers the matching completion. On a socket error, reopen
    # once and retry; a second failure emits one event and raises.
    def send_and_wait(opcode, params, index: @index)
      attempts = 0
      begin
        ensure_running
        deliver_command(opcode, params, index)
      rescue IOError, SystemCallError => e
        attempts += 1
        if attempts > 1
          socket_error_event(e)
          raise MgmtSocketError, "mgmt control socket error on #{device}: #{e.message}"
        end
        BlueHydra.logger.warn("mgmt: control socket error on #{device} (#{e.message}), reopening")
        reopen
        retry
      end
    end

    def status_of(response)
      self.class.command_result(response)[1]
    end

    # A shutdown does not wait longer for a power command than for any other.
    def reply_timeout(opcode)
      opcode == CMD_SET_POWERED && !@stopping ? POWER_TIMEOUT : DEFAULT_TIMEOUT
    end

    # Send +opcode+ and wait (up to reply_timeout) for the reader thread to
    # hand back the matching Command Complete/Status params. Only one command is
    # in flight at a time (@cmd_lock).
    def deliver_command(opcode, params, index = @index)
      @cmd_lock.synchronize do
        @resp_mutex.synchronize do
          @pending_opcode = opcode
          @response       = nil
        end

        begin
          send_command(opcode, params, index)

          deadline = Time.now + reply_timeout(opcode)
          result   = nil
          @resp_mutex.synchronize do
            while @response.nil?
              remaining = deadline - Time.now
              raise Timeout::Error, format("mgmt: timed out awaiting reply to opcode 0x%04x", opcode) if remaining <= 0
              @resp_cv.wait(@resp_mutex, remaining)
            end
            result = @response
          end
          result
        ensure
          # never leave a stale pending command for the reader to match against
          @resp_mutex.synchronize do
            @pending_opcode = nil
            @response       = nil
          end
        end
      end
    end

    # ------------------------------------------------------------------
    # reader thread: the sole reader of the control socket
    # ------------------------------------------------------------------

    def ensure_running
      @io_mutex.synchronize do
        @sock = open_socket if @sock.nil? || @sock.closed?
        unless @reader_thread && @reader_thread.alive?
          @running       = true
          @reader_thread = Thread.new { reader_loop }
        end
        start_presence_watcher if @wait_for_controller
      end
    end

    def reader_loop
      while @running
        sock = @sock
        break unless sock
        begin
          ready, = IO.select([sock, @reader_wake.io], nil, nil, watchdog_wait)
          @reader_wake.clear if ready&.include?(@reader_wake.io)
          data = ready&.include?(sock) ? sock.recv(4096) : nil
        rescue IOError, SystemCallError
          # socket was closed/reopened under us - pick up the new one next pass
          sleep 0.1
          next
        end

        if data && !data.empty?
          begin
            handle_packet(data)
          rescue => e
            BlueHydra.logger.error("mgmt reader: #{e.message}")
          end
        end

        # Deliberately OUTSIDE the "did we get data" branch, and reached on a bare
        # select timeout too: the whole point is to act when nothing is arriving.
        begin
          pay_owed_rearm
          rearm_watchdog
        rescue => e
          BlueHydra.logger.error("mgmt reader watchdog: #{e.message}")
        end
      end
    end

    # Seconds until rearm_watchdog could have something to do, or nil while it
    # cannot. What ends a nil wait is a packet (discovery going off, or the reply
    # to a Start Discovery that ends a connect window) or @reader_wake.
    def watchdog_wait
      return nil if @discovering || @discovery_address_type.nil? || !rearm_discovery?
      due = @rearm_owed && !@pending_opcode ? REARM_MIN_INTERVAL - since_rearm : watchdog_due_in
      [due, @pending_opcode ? WATCHDOG_BUSY_WAIT : WATCHDOG_MIN_WAIT].max
    end

    def watchdog_due_in
      return DISCOVERY_ANSWER_TIMEOUT - (Time.now - @discovery_requested_at) if @discovery_requested_at
      WATCHDOG_INTERVAL - [discovery_off_for, since_rearm].min
    end

    def since_rearm
      @last_rearm_at ? Time.now - @last_rearm_at : Float::INFINITY
    end

    # Backstop for discovery that is off with no event to come.
    #
    # Re-arming is driven by the Discovering=0 event, and once discovery is off
    # no further one arrives. So a re-arm the kernel refuses is tried again after
    # WATCHDOG_INTERVAL: no event says when it would be accepted. One it has
    # taken is left alone, however long the connects ahead of it last, until
    # DISCOVERY_ANSWER_TIMEOUT.
    def rearm_watchdog
      return unless rearm_discovery?           # shutting down, or a connect window
      return if @discovering                   # already scanning
      return if @discovery_address_type.nil?   # never started, nothing to restore
      return if watchdog_due_in.positive?
      return restart_discovery if @pending_opcode # owes it, sends nothing

      @rearm_watchdog_count += 1
      BlueHydra.logger.debug(
        "mgmt: discovery off %.1fs with no stop pending, re-arming (watchdog)" % discovery_off_for
      )
      restart_discovery
    end

    # Route one packet: command replies go to a waiting caller, everything else
    # is an unsolicited kernel event.
    def handle_packet(data)
      event, index, params = self.class.decode_packet(data)
      unless event == EV_CMD_COMPLETE || event == EV_CMD_STATUS
        dispatch_event(event, params, index)
        return
      end

      cmd_opcode, status = self.class.command_result(params)
      note_discovery_answer(status) if cmd_opcode == CMD_START_DISCOVERY
      delivered = false
      @resp_mutex.synchronize do
        if @pending_opcode && cmd_opcode == @pending_opcode
          @response = params
          @resp_cv.signal
          delivered = true
        end
      end
      if delivered
        # Not after the commands that decide discovery's state themselves.
        pay_owed_rearm(answered: cmd_opcode) unless DISCOVERY_STATE_COMMANDS.include?(cmd_opcode)
        return
      end

      # Nobody was waiting for this one. Report it instead of dropping it: this
      # is the single place the kernel ever tells us whether a re-arm was
      # accepted. Logged outside the mutex - nothing that blocks belongs in there.
      record_unawaited_completion(cmd_opcode, status)
    end

    # A Success reply comes just before Discovering=1 (start_discovery_complete
    # in net/bluetooth/mgmt.c), and BUSY means another request is under way,
    # whose end Discovering reports.
    def note_discovery_answer(status)
      if self.class.discovery_on?(status) && !@discovering
        @discovery_requested_at ||= Time.now
        @rearm_owed = false
      else
        @discovery_requested_at = nil
      end
    end

    # Status of a completion no caller was waiting for.
    #
    # restart_discovery cannot wait for its own reply: the reader thread is what
    # delivers replies, so blocking here would deadlock. The consequence was that
    # a refused re-arm was invisible - the reason a lost re-arm could leave
    # discovery off for tens of seconds with nothing in the log to say why (see
    # rearm_watchdog). Every re-arm outcome is now logged with its decoded status
    # and a running tally, so "what is the re-arm actually returning" is a grep
    # rather than an inference.
    #
    # Scoped to Start Discovery because that is the only fire-and-forget command;
    # anything else arriving unawaited is a late reply to a timed-out call and is
    # still dropped silently.
    def record_unawaited_completion(cmd_opcode, status)
      return unless cmd_opcode == CMD_START_DISCOVERY

      # BUSY counts as accepted, not refused: it means discovery was already on,
      # so this re-arm was merely redundant. The refused tally exists to say "the
      # watchdog is the only thing keeping discovery alive", and filing a BUSY
      # there would raise that alarm for the one answer that rules it out.
      if self.class.discovery_on?(status)
        @rearm_ok_count += 1
      else
        @rearm_failed_count += 1
      end

      BlueHydra.logger.debug(
        "mgmt: discovery re-arm returned #{self.class.status_label(status)} " \
        "(accepted #{@rearm_ok_count}, refused #{@rearm_failed_count})"
      )
    end

    # React to unsolicited kernel events: keep discovery alive (unless
    # suppressed), forward connection lifecycle events to the discovery
    # thread via @connection_events, record Index Added and Index Removed for
    # +index+, the packet header's controller index. This
    # must never raise (it runs on the reader thread) and must not touch the
    # runner's auto-connect state.
    #
    # Events reach every control socket for every controller
    # (mgmt_send_event_skb -> hci_send_to_channel), so another controller's are
    # dropped here. Command replies go only to the issuing socket
    # (mgmt_cmd_complete), so handle_packet needs no index check for them.
    def dispatch_event(event, params, index)
      record_other_index_added if event == EV_INDEX_ADDED && index != @index
      return unless index == @index

      case event
      when EV_DISCOVERING
        _addr_type, discovering = params.b.unpack("CC")
        record_discovering_transition(discovering == 1)
        @discovery_requested_at = nil
        @rearm_owed = false if discovering == 1
        stop_late_discovery if discovering == 1 && @discovery_suppressed
        if discovering == 0 && rearm_discovery?
          BlueHydra.logger.debug("mgmt: kernel stopped discovery, restarting to keep scanning continuous")
          restart_discovery
        end
      when EV_DEVICE_CONNECTED, EV_DEVICE_DISCONNECTED, EV_CONNECT_FAILED
        address = self.class.parse_address(params.b[0, 6])
        address_type = params.getbyte(6)
        # drop undecodable events without disrupting the reader
        return unless address && address_type
        # A dual-mode device reports its BR/EDR and LE links under one address,
        # told apart only by this type byte. link_up? and the callback are about
        # the LE link a Walk rides, so a BR/EDR event touches neither: a classic
        # info scan's link coming and going said nothing about it.
        le = address_type != ADDR_TYPE_BREDR
        # Before the push, so that by the time the discovery thread drains a
        # :connected event and hands the address to a Walk, link_up? already
        # answers for it.
        record_link_state(event, address) if le
        @connection_event_seq += 1
        @connection_events << { type: connection_event_type(event), address: address,
                                address_type: address_type, seq: @connection_event_seq }
        # After the push: the callback hands the Link to the GATT scanner, and
        # the discovery thread must find the :connected event queued regardless
        # of what the callback does (or raises).
        notify_device_connected(address) if le && event == EV_DEVICE_CONNECTED
        notify_connection_event
      when EV_INDEX_ADDED
        record_index_added(index)
      when EV_INDEX_REMOVED
        record_index_removed(index)
      when EV_PIN_CODE_REQUEST
        reject_pairing(CMD_PIN_CODE_NEG_REPLY, params)
      when EV_USER_CONFIRM_REQUEST
        reject_pairing(CMD_USER_CONFIRM_NEG_REPLY, params)
      when EV_USER_PASSKEY_REQUEST
        reject_pairing(CMD_USER_PASSKEY_NEG_REPLY, params)
      end
    end

    # Auto-reject a pairing request from the reader thread. The event params
    # begin with a 6-byte address + 1-byte address type (mgmt_addr_info), which
    # is exactly the negative-reply command payload. Fire-and-forget like the
    # discovery restart (its Command Complete comes back with no pending command
    # and is dropped). Must never raise out of the reader loop.
    def reject_pairing(neg_reply_opcode, params)
      addr_info = params.b[0, 7]
      return unless addr_info && addr_info.bytesize == 7
      BlueHydra.logger.debug("mgmt: rejecting pairing for #{self.class.parse_address(addr_info[0, 6])}")
      send_command(neg_reply_opcode, addr_info)
    rescue => e
      BlueHydra.logger.error("mgmt: failed to reject pairing request: #{e.message}")
    end

    # Invoke the on_device_connected callback, if one is installed, with the
    # address a Device Connected event decoded to. Only this event: Disconnected
    # and Connect Failed never reach it. Its own rescue, separate from the
    # reader_loop's, so a raising callback is one error line and the reader goes
    # on dispatching the next event as if nothing happened.
    def notify_device_connected(address)
      callback = @on_device_connected
      return unless callback
      callback.call(address)
    rescue => e
      BlueHydra.logger.error("mgmt: on_device_connected callback for #{address} raised #{e.class}: #{e.message}")
    end

    def notify_connection_event
      @on_connection_event&.call
    rescue => e
      BlueHydra.logger.error("mgmt: on_connection_event callback raised #{e.class}: #{e.message}")
    end

    # Keep the link-up set (see link_up?) in step with one connection-lifecycle
    # event. Runs on the reader thread: the mutex guards a hash operation only.
    def record_link_state(event, address)
      if event == EV_DEVICE_CONNECTED
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @link_mutex.synchronize { @link_up[address] = now }
      else # Device Disconnected, Connect Failed
        @link_mutex.synchronize { @link_up.delete(address) }
      end
    end

    # Count an Index Added for this controller, clear the Index Removed time
    # and wake the presence watcher. Runs on the reader thread: the mutex
    # guards the stores only.
    def record_index_added(index)
      return unless index == @index
      BlueHydra.logger.debug("mgmt: #{device} index added")
      @index_mutex.synchronize do
        @index_added_count += 1
        @index_removed_at = nil
        @index_cv.broadcast
      end
    end

    def record_other_index_added
      @index_mutex.synchronize do
        @other_index_added_count += 1
        @index_cv.broadcast
      end
    end

    # Count a removal of this controller for the presence watcher, keeping the
    # time of the first since the last Index Added for its wait to count from.
    # Runs on the reader thread: the mutexes guard the stores only.
    #
    # Every Link went with the controller, and no Device Disconnected is
    # relied on to report them. Discovery went too: the kernel's close sends
    # Discovering=0 before Index Removed (hci_dev_close_sync ->
    # hci_discovery_set_state in net/bluetooth/hci_sync.c), except when the
    # close finds the device already down, so it is recorded here as well.
    # Without that the watchdog would take discovery for running and not
    # re-arm it after the restore.
    def record_index_removed(index)
      return unless index == @index
      BlueHydra.logger.debug("mgmt: #{device} index removed")
      now = monotonic_now
      @link_mutex.synchronize { @link_up.clear }
      record_discovering_transition(false) if @discovering
      @rearm_owed = false # the restore starts discovery itself
      @discovery_requested_at = nil
      @index_mutex.synchronize do
        @index_removed_count += 1
        @index_removed_at ||= now
        @index_cv.broadcast
      end
    end

    # Map a connection-lifecycle event code to its symbol.
    def connection_event_type(event)
      case event
      when EV_DEVICE_CONNECTED    then :connected
      when EV_DEVICE_DISCONNECTED then :disconnected
      when EV_CONNECT_FAILED      then :failed
      end
    end

    # Enable one transport if the controller supports it but has it switched off.
    # No-op when unsupported (nothing we can do) or already on.
    #
    # powered_down_retry: retry the Set with the radio powered down if it is
    # refused while powered. Only BR/EDR needs this; see enable_powered_down.
    #
    # Returns true if an enable was attempted. Whether it WORKED is not decided
    # here - report_transport settles that from a fresh read of the settings, so
    # nothing is reported on the strength of a Set's own status.
    def enable_transport(name, bit, supported, current, powered_down_retry: false, &setter)
      return false if (supported & bit).zero?  # unsupported, reported later
      return false if (current & bit) != 0     # already enabled

      BlueHydra.logger.info("mgmt: #{device} has #{name.to_s.upcase} supported but disabled, enabling")
      status = setter.call(true)
      if status == STATUS_SUCCESS
        BlueHydra.logger.info("mgmt: #{device} #{name.to_s.upcase} enabled")
        return true
      end

      retry_powered_down = powered_down_retry && status == STATUS_REJECTED &&
                           (current & SETTING_POWERED) != 0
      unless retry_powered_down
        BlueHydra.logger.warn(
          "mgmt: #{device} #{name.to_s.upcase} enable refused (status #{self.class.status_label(status)})"
        )
        return true
      end

      BlueHydra.logger.info(
        "mgmt: #{device} #{name.to_s.upcase} enable refused while powered (status " \
        "#{self.class.status_label(status)}), retrying with the radio down"
      )
      enable_powered_down(name, &setter)
      true
    end

    # Report a transport that is not usable. Both BR/EDR and LE are expected to
    # work, so either one missing is worth a warning and a notification (Pulse
    # and Stream Builder, each when enabled) rather than only a log line: it
    # halves what the sensor can see and is invisible in the device data itself.
    #
    # Says nothing when the transport is enabled - including the ordinary case of
    # having enabled it ourselves, which enable_transport already logged at info.
    def report_transport(name, bit, supported, current, attempted)
      return if (current & bit) != 0 # usable, nothing to report

      label = name.to_s.upcase
      if (supported & bit).zero?
        key     = 'blue_hydra_transport_unsupported'
        title   = "Blue Hydra #{label} Not Supported"
        message = "#{device} does not support #{label}, so no #{label} devices can be discovered"
      else
        key   = 'blue_hydra_transport_disabled'
        title = "Blue Hydra #{label} Disabled"
        message = if attempted
                    "#{device} has #{label} supported but disabled and it could not be enabled, " \
                    "so no #{label} devices can be discovered"
                  else
                    "#{device} has #{label} disabled and no enable was attempted, " \
                    "so no #{label} devices can be discovered"
                  end
      end

      BlueHydra.logger.warn("mgmt: #{message}")
      # The transport goes in a dimension as well as the prose. Both transports
      # report under the same event key, and the notification path keeps only the
      # key and the dimensions - so without this, a downstream consumer can tell
      # that a transport is unusable but not which one, which is the difference
      # between "no Classic devices" and "no LE devices".
      BlueHydra.send_event('blue_hydra',
        {key: key,
        title: title,
        message: message,
        severity: 'WARN',
        dimensions: [{ "name" => "transport", "value" => label }]
        })
    end

    # Enable a transport the kernel refuses to change on a live radio.
    #
    # Verified on a DART: Set BR/EDR on a powered controller answers 0x0b
    # REJECTED, both directions. The flag is only writable with the controller
    # powered down, so that is the only way to bring BR/EDR up on a unit that has
    # it capable but off. LE has no such restriction - the same DART enabled LE
    # while powered and the flag took immediately - so this is BR/EDR only rather
    # than a blanket retry.
    #
    # Power-cycling here is in keeping with the rest of the runner: hci_reset
    # already power-cycles the controller before every discovery round.
    def enable_powered_down(name)
      BlueHydra.logger.info("mgmt: #{device} retrying #{name.to_s.upcase} enable with the radio powered down")
      status = set_powered(false)
      unless status == STATUS_SUCCESS
        BlueHydra.logger.error(
          "mgmt: #{device} could not power down to enable #{name.to_s.upcase} (status #{self.class.status_label(status)})"
        )
        return
      end

      begin
        status = yield(true)
        if status == STATUS_SUCCESS
          BlueHydra.logger.info("mgmt: #{device} #{name.to_s.upcase} enabled with the radio down")
        else
          BlueHydra.logger.error(
            "mgmt: #{device} could not enable #{name.to_s.upcase} powered down either (status #{self.class.status_label(status)})"
          )
        end
      ensure
        # Always bring the radio back up, whatever the Set did. Leaving it down
        # would take the unit off the air entirely, which is far worse than the
        # missing transport we came here to fix.
        status = set_powered(true)
        unless status == STATUS_SUCCESS
          BlueHydra.logger.error(
            "mgmt: #{device} FAILED to power back up after enabling #{name.to_s.upcase} (status #{self.class.status_label(status)})"
          )
        end
      end
    end

    # Map enabled transports to a Start Discovery type. The kernel's own naming:
    # BR/EDR only is 0x01, LE only is 0x06 (public + random), and 0x07 is
    # interleaved. Asking for a transport that is not enabled is rejected outright,
    # so only enabled ones go in.
    def discovery_type_for(current)
      type = 0
      type |= ADDR_TYPE_BREDR_BIT if (current & SETTING_BREDR) != 0
      type |= LE_TYPE_BITS        if (current & SETTING_LE)    != 0

      if type.zero?
        # Nothing to scan with. Keep asking for everything so the failure is loud
        # and attributable rather than silently doing nothing.
        BlueHydra.logger.error("mgmt: #{device} has no usable transport enabled, discovery will fail")
        return ADDR_TYPE_ALL
      end
      type
    end

    def enabled_transport_names(current)
      names = []
      names << "BREDR" if (current & SETTING_BREDR) != 0
      names << "LE"    if (current & SETTING_LE)    != 0
      names
    end

    # Fold the elapsed time since the last Discovering transition into the
    # on/off accumulators, then record the new state. Called from the reader
    # thread on every Discovering event.
    def record_discovering_transition(now_on)
      now     = Time.now
      elapsed = now - @discovering_since
      if @discovering
        @scan_on_time  += elapsed
        full_pass = !now_on && elapsed >= FULL_PASS
      else
        @scan_off_time += elapsed
      end
      @discovering       = now_on
      @discovering_since = now
      return unless full_pass
      @full_pass_at = now
      notify_connection_event
    end

    # Should the reader thread put discovery back when it finds it off?
    #
    # Both re-arm paths ask this one question - the Discovering=0 event and
    # rearm_watchdog - so a new reason not to re-arm cannot be taught to one and
    # missed by the other. That is how the watchdog shipped without knowing about
    # shutdown while the event path did not know either.
    #
    # Asked BEFORE the callers log or count anything, so the debug line and the
    # watchdog tally describe re-arms that were actually attempted.
    #
    # No re-arm from the moment the controller goes until its restore has
    # run: every one sent to an absent controller is answered INVALID_INDEX
    # (about 30 a minute from the watchdog alone), and one that lands after
    # the controller is back but before LE is enabled again is answered
    # REJECTED. The restore puts discovery back (resume_discovery_after_return).
    def rearm_discovery?
      return false if @stopping               # shutting down; leave the radio alone
      return false if @discovery_suppressed   # a deliberate connect window
      return false unless controller_ready?   # absent, or not yet restored
      true
    end

    # Re-arm discovery from the reader thread. This MUST be fire-and-forget: the
    # reader thread is what delivers command replies, so it cannot block on the
    # normal command path. The resulting completion comes back to this loop with
    # no pending command registered and goes to record_unawaited_completion.
    # Skipped while a command is in flight to avoid completion ambiguity, and
    # by the rate limit; a skipped re-arm is owed, see pay_owed_rearm.
    def restart_discovery
      # Also checked here, at the single point that actually sends, so a future
      # caller that forgets the predicate above still cannot re-arm during
      # shutdown.
      return if @stopping
      pending = @pending_opcode
      if pending
        # A power-off stops discovery too, and nothing is owed for that.
        @rearm_owed = true unless DISCOVERY_STATE_COMMANDS.include?(pending)
        return
      end

      if since_rearm < REARM_MIN_INTERVAL
        @rearm_skipped_count += 1
        @rearm_owed = true
        return
      end
      send_rearm
    end

    # Send a re-arm restart_discovery skipped, now that what it was skipped for
    # is over: the command in flight (+answered+) has its reply, or
    # REARM_MIN_INTERVAL has passed. watchdog_wait wakes the reader for the
    # latter.
    def pay_owed_rearm(answered: nil)
      return unless @rearm_owed && rearm_discovery?
      # The caller clears @pending_opcode only once it wakes from the reply.
      pending = @pending_opcode
      return if (pending && pending != answered) || since_rearm < REARM_MIN_INTERVAL

      @rearm_owed_count += 1
      BlueHydra.logger.debug("mgmt: sending the discovery re-arm skipped earlier")
      send_rearm
    end

    # Discovery came on inside a connect window: a re-arm was still waiting in
    # the kernel when the window opened, and Stop Discovery is REJECTED until
    # discovery is on. Fire-and-forget, like the re-arm.
    def stop_late_discovery
      return if @stopping || DISCOVERY_STATE_COMMANDS.include?(@pending_opcode)
      BlueHydra.logger.debug("mgmt: discovery came on in a connect window, stopping it")
      send_command(CMD_STOP_DISCOVERY, [@discovery_address_type].pack("C"))
    rescue => e
      BlueHydra.logger.error("mgmt: failed to stop discovery in a connect window: #{e.message}")
    end

    def send_rearm
      @rearm_owed    = false
      @last_rearm_at = @discovery_requested_at = Time.now
      @rearm_count  += 1

      send_command(CMD_START_DISCOVERY, [@discovery_address_type || discovery_type].pack("C"))
    rescue => e
      BlueHydra.logger.error("mgmt: failed to restart discovery: #{e.message}")
    end

    def reopen
      @io_mutex.synchronize do
        close_socket
        @sock = open_socket
      end
    end

    def open_socket
      self.class.open_socket
    end

    # The caller holds @io_mutex.
    def close_socket
      return if @sock.nil? || @sock.closed?
      BlueHydra::SocketQueue.unwatch(:mgmt, @sock)
      @sock.close
    end

    def send_command(opcode, params, index = @index)
      sock = @sock
      raise IOError, "mgmt control socket not open" if sock.nil? || sock.closed?
      sock.send(self.class.encode_packet(opcode, index, params), 0)
    end

    # hciN device name for this controller index (used by rfkill).
    def device
      "hci#{@index}"
    end

    # Power-cycle the adapter (rfkill block, then unblock), or clear a soft
    # block, via bin/rfkill-reset. The script prints nothing on success, so any
    # output is treated as failure. Returns :failed, :controller_absent (the
    # device is not in `rfkill list`) or :recovered.
    #
    # A script that could not be run at all (missing, not executable, or no
    # /bin/sh) also prints nothing, so it is checked first: read as success it
    # would retry the command as though the controller had been reset. A
    # missing rfkill binary is the script's to report (exit 3 with output).
    #
    # TODO: replace bin/rfkill-reset with a Ruby implementation that writes
    # rfkill_event block/unblock records to /dev/rfkill for the device's index,
    # which would remove the dependency on /bin/sh, the rfkill binary and the
    # script being in the runtime image.
    def rfkill_reset_outcome
      command = "#{File.expand_path('../../../bin/rfkill-reset', __FILE__)} #{device}"
      result  = BlueHydra::Command.execute3(command, RFKILL_RESET_TIMEOUT)
      if BlueHydra::Command.not_run?(result)
        BlueHydra.logger.error("mgmt: rfkill recovery for #{device} could not run: #{result[:stderr]}")
        return :failed
      end
      output  = result[:stdout] # no output == success
      if output && !output.empty?
        BlueHydra.logger.error("mgmt: rfkill recovery for #{device} failed: #{output}")
        return :failed
      end
      if result[:exit_code] == RFKILL_RESET_CONTROLLER_ABSENT
        BlueHydra.logger.warn("mgmt: rfkill recovery found no #{device} in rfkill list, the controller is absent")
        return :controller_absent
      end
      BlueHydra.logger.info("mgmt: rfkill recovery for #{device} completed")
      :recovered
    end

    # Emit exactly one notification when the control socket is unrecoverable.
    def socket_error_event(error)
      BlueHydra.logger.error("mgmt: control socket unrecoverable on #{device} (#{error.message})")
      BlueHydra.send_event('blue_hydra',
        {key: 'blue_hydra_mgmt_socket_error',
        title: 'Blue Hydra mgmt Control Socket Error',
        message: "mgmt control socket error on #{device}: #{error.message}",
        severity: 'ERROR'
        })
    end
  end
end
