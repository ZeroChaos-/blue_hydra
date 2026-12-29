# Working on blue_hydra

Guidance for coding agents. `README.md` covers installation, configuration and
usage and is not repeated here. `TODO` is the real backlog: numbered open items
with design notes, measured evidence and cross-references. Read it before
changing anything, and update the item covering an area you change.

blue_hydra reads `btmon` output, parses devices out of it, and actively connects
to them for details `btmon` alone will not reveal, including a read-only walk of
each LE device's GATT database. It talks to the kernel directly through the
Bluetooth mgmt API, raw HCI and L2CAP sockets, not through the BlueZ userspace
tools. Much of the code exists because of a specific kernel behaviour measured
on a device; the comment at each such site says which, and the sections below
list the ones that are easiest to break.

## One adapter or two

`Adapter` is one controller: its setting, address, LE identity and `Mgmt`. The
Runner has two references, `listener` (`bt_device`, discovery) and `adapter`
(`bt_connect_device`, every connection and reset). They are the same object with
one adapter, so `two_adapters?` is the only question to ask.

- `Runner#mgmt` is the connecting adapter's. Anything about discovery or scanning
  time for the operator reads `listening_mgmt`.
- `ConnectorMgmt` answers discovery commands itself, so the phases run unchanged
  on the connector. Never send it a real Start Discovery.
- `Adapters` chooses at startup, before anything is forked, and changes the
  settings in memory when only one can be used. Behind some USB hubs the second
  of two adapters never gets its first command (HCI Reset, -110), which is why
  the listener is on when the connector is powered on.
- The connector hears advertisements as well, during its background scans. They are
  dropped in its btmon process: the signal strengths on record are the listener's.
  `SignalCompare` gets one reading per device every 3 s of them, and the
  listener's from the parser thread. One mutex, in memory only.
- Its limits come from measurements: one reading varies by 10 dB, so a device
  counts with the mean of its last 8 differences, and the median of at least 8
  devices decides. The weaker of two UD100s was 7.5 to 14 dB down in each of six
  recordings of 3 minutes, with 9 to 16 devices shared.
- `auto_connect_turn?`: with two adapters the kernel's auto-connect list waits until
  no classic or private device does, 30 s at most, and is refilled while it is in
  use. In a crowd the item finders that fill it connect slowly.
- `listener_away?` keeps new connections from being started while the listener is
  gone. The connector's own absence holds its commands (`Mgmt#presence_loop`).

## Event-driven first

blue_hydra's design ideal is to react to events wherever it can:
- mgmt and HCI events;
- btmon output;
- a socket becoming readable or failing;
- a queue push, a condition-variable signal, or a callback from the thread
  that saw the change.

Timers are allowed but strongly disfavoured when they can be avoided. That
covers polling loops, fixed sleeps, periodic checks, and work deferred to the
next cycle.

- **Look for an event before adding a timer.** Search kernel source if need
  be. Most state blue_hydra cares about already has one: Index Added and Index
  Removed, Discovering, Device Connected and Disconnected, Command Complete and
  Status, socket readiness or an error.
- **Act when the event arrives,** within the ownership rules below.
  - If the thread that sees the event must not do the work, it hands the work
    on through a queue, a condition variable or a generation. The owning thread
    picks it up at its next point of action, not its next cycle.
  - Example: a once-a-cycle check left btmon on a moved controller's old index
    for 28 s on device. `Mgmt#on_controller_restored` follows the move at the
    restore instead.
- **Give a wait a deadline only when the event may never come,** such as a
  reply that never arrives or a controller that never returns. That timeout is
  a backstop, not a poll.
  - Wait so that the event ends the wait early: `ConditionVariable#wait` with a
    timeout, `IO.select` with a timeout, or `Queue#pop(timeout:)`.
  - A thread with several sources of work waits on a `WakeSignal`: read its
    count, look for work, then wait past that count, so no ring is lost. One
    that waits in `IO.select` adds a `WakePipe`, which a signal handler may
    ring too.
  - Don't use a sleep loop that checks a flag.
- **Keep the hot loop avoidance sleeps,** at 0.1 s or more. They stop a loop
  whose work ends or fails at once from spinning; they are not polls.
- **Use a timer when the kernel gives no event,** and say at the site which
  event is missing and where in the source. Existing cases:
  - `rearm_watchdog`: a refused discovery re-arm is answered, but no event says
    when another try would be accepted.
  - `LeConnect#wait_for_connect`: a suspended channel never reports
    `EPOLLOUT`, so link-up is read between select slices.
  - `BtmonHandler::QUIET` and `Chunker::QUIET`: btmon prints nothing to end a
    message, so only the next one shows that the last is complete, and with few
    devices around that took up to 4 s. A message or chunk is sent on after
    0.1 s of silence. Should more of it follow, it is sent again, whole.
- **A backstop timer never replaces the event path.** The event handles the
  normal case, and specs drive the event rather than wait for the timer.

## Threads and ownership

One direction, one thread per stage, queues between them. `Runner#start` wires
it up and the queue declarations name the direction:

```
btmon process:    btmon (PTY) -> raw_queue -> chunker -> chunk_queue -> pipe
main process:     btmon thread -> chunk_queue -> parser -> result_queue -> result thread -> pipe
database process: DB -> pipe
main process:     database thread
```

btmon and the database have processes of their own (`HelperProcess`,
`BtmonWorker`, `DatabaseWorker`), since Ruby runs one thread of a process at a
time, and reading btmon and storing took turns with everything else.
`Runner#start` forks them before there are other threads or Bluetooth sockets.

- `HelperProcess` has the rules: closing the pipe to a helper tells it to finish,
  say goodbye and exit, and the kernel does the same when the main process is
  killed. A pipe that ends without a goodbye is a crash, which ends blue_hydra
  with status 1. Helpers have handlers that do nothing for INT, TERM and HUP, so
  a signal to the whole process group leaves the order to the main process.
- A helper has a copy of everything as it was at the fork. What it changes there,
  nobody sees. Calls that act on state of the main process are named in the
  worker's `.run` (`parent.forward`) and run there, on the thread that reads that
  helper's pipe. A new one (a counter, `ConnectTracker`, an event) has to be added.
- The Stream Builder add-on's threads exist in the main process only, so
  `StreamBuilder` calls are forwarded. `Pulse.do_send` is not.
- The main process has no connection to the database after the fork. Nothing in
  it may use `Device` or `BlueHydra::DB`.
- With two adapters each has a btmon process of its own (`BtmonWorker.run(connector: true)`).
- Every result handed over gets one answer, so `Runner#results_waiting` counts
  what is in the pipe too. `RESULT_QUEUE_LIMIT` applies to that.
- The parser hands results on through `Runner#push_result`, which forgets the
  device when its result is thrown away. Left in `scan_results` it would count as
  reported, and not be sent again until it changes or a minute has passed.
- Under `BLUE_HYDRA=test` the result thread runs `DatabaseWorker` itself, on the
  suite's database, and the Runner has the btmon and chunker threads
  (`BtmonThreads`). `spec/helper_process_spec.rb` runs `bin/blue_hydra` with its
  real processes: kill, stop and signal them there.

Each piece of mutable state has exactly one writing thread. Keep it that way;
when another thread needs the data, pass it on a queue or copy it, do not reach
across.

| Thread | Owns (sole writer) | Must never |
|---|---|---|
| btmon, in the btmon process | `raw_queue`; `BtmonHandler#enqueue` drops most messages here, which is where filtering belongs | |
| btmon, in the main process | `chunk_queue`, with the chunks the process sends; calls it forwards (chunk and truncation counters) | |
| connector btmon, in the main process (with two adapters) | `chunk_queue`, together with btmon | |
| chunker, in the btmon process | its `chunk_queue`; groups messages into one chunk per device via `Chunker#starting_chunk?` | |
| parser | `result_queue`; `cui_status`, the operator's device table: rows via `update_cui_status`, GATT names via `drain_cui_names`, expired-row deletion via `prune_cui_status`, all after a chunk; `@cui_row_ids`, which finds a known device's row without reading the table | touch the DB; do work per message that grows with the number of devices |
| result | the pipe to the database process; when it stores, marks devices offline and syncs | write `cui_status`; wait for an answer |
| database | what follows from an answer: `query_history`, the l2ping and info scan queues, `ConnectTracker`'s connectability; calls the process forwards (`GattMetrics`' list counts, `forget` of devices gone offline) | wait for anything but the pipe: the database process stops when its answers are not read |
| the database process | the database, including the `gatt_*` columns; the `DeviceCache` | rely on state changed after the fork |
| discovery | `auto_connect_list`, `le_pending`, `le_direct_pending`, `@gatt_only`, `@classic_retries`, the `Auto_Connect_Mirror`; the connect phases and controller resets; `le_identity`, re-resolved after a restore, which wakes the scan phase, or at the next phase. Its phases wait on `@discovery_wake`, which other threads only ring | |
| `Mgmt` reader, one per adapter | the mgmt control socket, `connection_events`, the link-up set, the Index Added and Index Removed counts and the Index Removed time; the owed discovery re-arm and the Start Discovery without an outcome; the time its select may wait (`watchdog_wait`, no end while the watchdog has nothing to do); runs the installed Device Connected and connection event callbacks | block waiting for a reply or issue a mgmt command from the callback (it is what delivers replies: deadlock) |
| `Mgmt` presence watcher (`presence_loop`), one per adapter | the controller's presence state (`:present`, `:absent`, `:gone`), the drop count and the controller generation; the restore commands after a return; runs `on_controller_gone`, and `on_controller_restored` (`Runner#follow_controller`: `bt_device` and the btmon swap, under the Runner's btmon mutex) | read the control socket; touch other Runner state (it tells the Runner through the generation and those two callbacks only); block or issue a mgmt command from `on_controller_restored` (a command held by a new absence would wait for this thread) |
| `HciCommand` reader | raw HCI socket; Read Remote Version per LE handle; the LE links up now and whether their version was read, which `LeConnect` waits on (`await_version`); reports each version to `ConnectTracker`; gives every packet to `ClassicInfo#receive`, which notes a classic device's answers under a mutex and asks for the next features page | touch the DB; wait |
| GATT walk threads (`GattScanner`) | one `Att_Bearer` each, `GattScanner` counters and `GattTracker` records under their mutexes | write anything but `result_queue` and `cui_name_queue`; touch `raw_queue`, `chunk_queue`, `cui_status` or the DB |
| ubertooth, and `Command.execute3`'s stdout reader for it | nothing; pushes each address to `result_queue` and `info_scan_queue` as the tool prints it | touch the DB or `cui_status` |
| Stream Builder sender (add-on) | `GattMetrics`' last-reported readings | from `GattMetrics#call`: touch a Bluetooth socket, the radio or the DB, or read the scanner other than through `counters`, `in_flight`, `oldest_walk_age` and `walk_cost` |
| main (`bin/blue_hydra`) | the main loop's event queue: signals and `Runner#on_thread_end` push, it alone pops; `Runner#stop` | do the work in a trap handler |
| CUI and file-API threads | nothing | write `cui_status`; they read a whole-Hash, whole-row `dup` (`CliUserInterface#cui_status`) |

Cross-thread state that is not a queue follows the `ConnectTracker` / `GattTracker`
pattern: one mutex, address-keyed, in memory only, forgotten when the device goes
offline. Policy state is deliberately not persisted; a stale strike or flag would
silently suppress a device that has since changed, and most of these addresses
are private ones that rotate.

Anything the `Mgmt` reader issues is fire-and-forget, which is why
`restart_discovery` cannot check its own status and `record_unawaited_completion`
exists to report it instead. The GATT handoff runs on the reader thread for the
same reason it must stay cheap: an unheld auto-connected LE link lives about 2 s,
and the discovery thread can be blocked for longer than that inside a synchronous
mgmt command.

### When a device is asked

`ConnectTracker` holds the backoff for every active request (`:version`, `:gatt`,
`:info`); l2ping alone keeps a timer in `query_history`, because it looks for
devices that are no longer seen.

- Only a success starts the `info_scan_rate` wait. Never stamp a request when it
  is queued or tried.
- A failed LE device is not queued again. It is asked when it is next seen,
  `FAILED_RETRY_INTERVAL` later at the earliest, so that devices that have left,
  or that we have driven past, cost no radio time. Two explicit retries exist:
  one per classic device (`Runner#queue_classic_retries`), since a discoverable
  device may not turn up in the next inquiry, and the one early connection for an
  unreadable GATT Database Hash.
- No read is repeated while a device in range still lacks its first one
  (`ConnectTracker.first_read_wanted?`), LE or classic, since they share the
  radio. Whatever keeps a device unread without a strike must end that wait some
  other way (`FRUITLESS_LIMIT`), or it holds back every repeat.
- `ask_le` and `ask_info` mark the device as waiting. Every way off a queue has
  to report an outcome, exceptions included, or the device is not asked again
  until it goes offline.

## Drawing the CUI

- The CUI loop writes to the terminal only through `Screen`
  (`lib/blue_hydra/screen.rb`), never with `puts`: `Screen` sends what differs
  from the frame it remembers, so other output stays until the next key press or
  60th draw repaints every line.
- Each line given to `Screen#draw` takes one terminal row. `render_cui` breaks
  the status lines and clips the table.
- Colour a whole line or expect the whole line to be sent on each change.
- The output is no longer whole frames. `tools/vt_screen.rb` (`VtScreen`) turns
  it back into what the terminal shows, for specs and `tools/hw`.

## Kernel facts the code depends on

Verify against kernel source before changing any of these;
`git.kernel.org/.../plain/<path>` fetches fine. The comment at each site has the
detail.

- `Mgmt.status_label`: mgmt `0x0b` REJECTED is the kernel's catch-all refusal, not
  a permissions error (`0x14` is).
- `ensure_transports_enabled`: Start Discovery's address-type mask is validated
  against the *enabled* transports, and one disabled transport fails the whole
  request. `stop_discovery` must reuse the type discovery started with.
- `enable_powered_down`: `Set LE` works on a powered controller, `Set BR/EDR` needs
  the radio down.
- `Mgmt#dispatch_event`: mgmt events are broadcast to every control socket for
  every controller index (`mgmt_send_event_skb` -> `hci_send_to_channel`), so a
  second adapter's Discovering, Device Connected and pairing events reach us
  and `Mgmt` drops any event whose header index is not its own. Command
  Complete and Status are queued to the issuing socket only (`mgmt_cmd_status`,
  `mgmt_cmd_complete` -> `sock_queue_rcv_skb`), so replies need no index check.
- `SocketQueue`: a message that finds its socket's receive queue full (212,992
  bytes by default, about 270 messages) is dropped with no error on either side.
  The kernel queues every advertisement heard on each mgmt control socket
  (`mgmt_device_found`) and on the raw HCI socket, so among 540 emulated devices
  coming on at once it dropped command replies, which then cost
  `Mgmt::DEFAULT_TIMEOUT` ("Stop Discovery timed out"), and connection events.
  `Mgmt::DEVICE_FOUND_FILTER` and `HciCommand::ADVERTISING_FILTER` refuse those
  messages before they are queued. A new event read from either socket must get
  past them, and one the kernel sends per advertisement belongs in them.
- `BtmonHandler.monitor_filter`: the kernel tells the monitor channel about each
  LE advertisement as the controller's report and again as a mgmt Device Found
  per open mgmt control socket (`hci_send_monitor_ctrl_event`), ours and
  bluetoothd's. The report has all of it, so `#enqueue` drops an LE Device Found
  and the filter keeps it from btmon, with other messages `#enqueue` drops. That
  filter replaces btmon's own for `-i`, so it checks the index too. Before adding
  a message to it, make sure that btmon does not need it to print another one
  (`spec/vhci/btmon_filter_spec.rb`), and before using one, that it gets past.
  There is no filter with `btmon_rawlog`.
- btmon has to see the advertisements. It empties its socket only as fast as we
  read its terminal, so what waits for us waits there, and
  `BtmonHandler#adopt_sockets` gives it a longer queue. The socket is btmon's
  own: pidfd_getfd gives us a descriptor on it, which a container needs
  CAP_SYS_PTRACE for. In 20 landings with too little CPU the default queue
  dropped 1,913 messages, the longer one none.
- Device Connected, Disconnected and Connect Failed carry an address type, and
  a dual-mode device reports its BR/EDR and LE links under one address (a
  power cycle after a classic info scan sends Connect Failed for the BR/EDR
  link). `Mgmt` queues each event with its type and a sequence number and lets
  only LE events touch the link-up set and the Device Connected callback. The
  Runner applies an event to an auto-connect entry only if it is LE and was
  queued after the entry's Add Device (`Runner#applies_to_entry?`, against the
  `connection_event_seq` read before the send), so the queue is never cleared.
- `ClassicInfo`: for a classic link it makes itself, the kernel reads the
  features, their page 1 and the name, in that order (`hci_conn_complete_evt` and
  the two features events), never the version or a further page. It skips the
  name after an error, which no event tells, hence `NAME_GRACE`. hcitool sleeps
  1 s before it reads anything and does not cancel its page when killed: in two
  device captures 17 of 25 scans were killed after 4 s with the page going on.
  Closing the L2CAP socket cancels it. The socket is raw, so it also gets a copy
  of the link's signalling (`l2cap_raw_recv`): readable does not mean failed.
- A classic device that answers "not supported" has been read. Only a lost link
  or a missing answer is a failure (`HciCommand::LINK_LOST`, for LE version reads
  too), or a device that lacks something would be asked again and again.
- `L2Ping` (PSM 0, BR/EDR) and `ClassicInfo` bind to the adapter's address (`Adapter`); `LeConnect` (no
  PSM, no CID) and the GATT bearer (CID 4) bind to the controller's LE
  identity, `Runner#le_identity`. Unbound, `l2cap_chan_connect` takes
  `hci_get_route`'s pick: the first up controller whose address is not the
  target, newest first (`hci_dev_list` is head-inserted), which against
  emulated controllers was a peer's. For LE, `hci_get_route` matches the bind
  against `hci_copy_identity_address`, the static random address when it is
  the identity (current settings bit `STATIC_ADDRESS`); a bind to the public
  address then fails at once with EHOSTUNREACH, which nothing else raises and
  is counted as an error, never as an unanswered device (measured: all 16
  direct and 21 bearer connects on an MT7925 with `force_static_address`).
  `LocalIdentity.resolve` takes the public address unless that bit is set,
  then the static address `Mgmt` set itself (below), then debugfs
  `hciN/identity` (all zeros counts as none), then, only when ours is the only controller,
  the source address the kernel gives an unbound probe connect (an LE link's
  local address is the identity, `hci_conn_add`, copied into the socket by
  `l2cap_chan_connect`). Anything else is the Runner's FATAL at startup or
  after a restore: never connect unbound, which can leave from another
  adapter. Read Local OOB Extended Data also reports the identity but needs
  SSP, which LE-only static-address controllers lack.
- `Mgmt#power_on_with_static_address`: `hci_dev_open_sync` refuses to power
  on a controller with neither a public nor a static address (EADDRNOTAVAIL,
  reported by mgmt as FAILED). That is every LE-only controller without a
  public address (Zephyr HCI firmware) until bluetoothd sets a static one,
  and a controller that comes back has lost it. On that failure with a zero
  address `set_powered` sets a random static address, one per process, and
  powers on again; `Mgmt#assigned_static_address` is that address for the
  kernel device it was set on only, since bluetoothd may set its own on a
  returned device. The Runner powers on before resolving the identity at
  startup (`Adapter#power_on`), because the first cycle's
  `hci_reset` comes later.
- A bound `LeConnect` socket that connects is never writable: the PSM-0 bind
  allocates a dynamic LE PSM (`l2cap_add_psm`), which puts the channel in LE
  flow control; `l2cap_chan_connect` zeroes the PSM but not the mode, so at
  link-up `l2cap_le_start` calls `l2cap_chan_ready`, which suspends a channel
  with no credits, and `bt_sock_poll` reports no `EPOLLOUT` while suspended.
  `LeConnect#wait_for_connect` therefore reads link-up from
  `getsockopt(SOL_L2CAP, L2CAP_CONNINFO)` (ENOTCONN until connected) between
  select slices; a failure still wakes select through `EPOLLERR`. LE allows
  binding only CID 4, which would make it a fixed ATT channel and turn the GATT
  bearer's connect on the same link into EBUSY.
- `Mgmt.discovery_on?`: Start Discovery answers `0x0a` BUSY when discovery is
  already running, so BUSY is success and must be neither retried nor treated as
  failure. Doing so once killed a healthy process.
- `Mgmt#restart_discovery`: the kernel stops discovery for each LE connect, and
  a re-arm is sent at once. It cannot disturb the connect: Start Discovery waits
  in the `cmd_sync` queue until `hci_le_create_conn_sync` has its connection
  complete event or timeout. Nothing else marks that moment, since an
  auto-connect attempt that times out or is cancelled raises no mgmt event
  (`hci_connect_le_scan_cleanup`). The reply comes only when discovery is on, up
  to 18.5 s later on an MT7925 behind several connects, and any other Start
  Discovery is answered BUSY until then. `@discovery_requested_at` remembers
  that one is waiting, so none is sent twice. `start_discovery` waits 6 s for
  that reply and then answers BUSY itself: raising ended the discovery cycle.
- `Mgmt#pay_owed_rearm`: a re-arm skipped because a command was in flight goes
  out on its reply, one skipped by `REARM_MIN_INTERVAL` when that has passed. A
  restore starts discovery itself. `rearm_watchdog` is the backstop: 2 s after a
  refused re-arm, 30 s after one that got no outcome, never while
  `@discovery_suppressed`.
- `Mgmt::FULL_PASS`: an interleaved discovery is 5.12 s of LE scanning and then
  5.12 s of inquiry (`hci_start_discovery_sync`, `le_scan_disable`), and an LE
  connect stops it, so nothing finds classic devices while connects keep coming.
  Among 540 emulated devices no inquiry was ever sent. `Runner#full_pass_owed?`
  is the answer: `FULL_PASS_INTERVAL` after the last whole pass, `scan_phase`
  holds connects back until the next one ends (`Mgmt#full_pass_at`, rung through
  `on_connection_event`), and the direct phase and the classic drain stop for it.
- `Runner#only_walks_left?`: a connect phase ends once every device left is
  connected and its version answered. A GATT walk holds its link itself, also
  while discovery is on.
- `ConnectTracker.missed_turn`: the controller makes one LE connection at a
  time, and one to a device that advertises every 2 s keeps it for 2 s or more.
  A device that got no answer while others kept connecting was not asked, so it
  is `passed-over`, and never a strike: a crowd would give up most of the
  devices that advertise slowest without having failed to reach any.
- `ConnectTracker.ask_le`: an LE link gets a version read when that is due and is
  always offered to the GATT scanner, so there is one kind of LE connect, asked
  for while either is missing. `version_due?` has to use the same rule as
  `ask_le`, or a link raised for the version would not read it and be a strike.
- `Mgmt#stop_late_discovery`: Stop Discovery is REJECTED while a Start Discovery
  waits, which then turns discovery on inside the connect window (90 of 1,900
  windows in one capture). Discovering=1 during a window is answered with
  another Stop Discovery.
- `UNREACHABLE_ERRORS` includes `ENOSYS`: `bt_to_errno()` maps unknown HCI statuses
  to ENOSYS and has no entry for `0x3e` Connection Failed to be Established, the
  ordinary unanswered-connect outcome (about half of LE connections at the
  validation site). `GattWalker::Bearer` annotates it the same way.
- `finish_connect` (`LeConnect` and `L2Ping`) reads `getsockopt(SO_ERROR)` once
  and never calls `connect` twice: a torn-down channel answers EINVAL,
  indistinguishable from a bad address. A peer refusing L2Ping's SDP PSM tears
  its channel down, so reconnecting turned every refusal into `:error`.
- `LeConnect` uses `SOCK_RAW` with no PSM and no CID; a PSM socket on an LE link
  asks for BR/EDR flow control and fails on link-up.
- `Mgmt.identity_address?`: mgmt Add Device accepts identity addresses only;
  private addresses route to `LeConnect`.
- `Runner#release_auto_connect` and `Runner#clear_stale_auto_connect`: an Add
  Device entry (`hci_conn_params`) is host state and survives a power cycle;
  the kernel reconnects the device as soon as the controller is back up. A
  shutdown inside a CONNECT phase removes its own entries, and startup empties
  the whole list for whatever a crash or SIGKILL left. That startup clear is
  Remove Device for BDADDR_ANY (`Mgmt#remove_all_devices`), which also drops
  bluetoothd's entries and the BR/EDR accept list on a shared adapter.
- `Runner#add_to_auto_connect`: the kernel serialises Add Device behind an
  in-flight LE create-connection, so it can exceed the mgmt reply timeout (6 s,
  measured 4.5 s on device); that is counted as `add-err`, never fatal. Discovery
  is off meanwhile, so one that took `ADD_HELD` ends the scan phase, or each
  further device would wait like that. Remove Device is answered at once. The
  device is on the kernel's list before its reply is, so one whose reply came
  too late is removed (`Runner#remove_late_add`). Forgotten, it was connected to
  14 times in a landing, and no inquiry ever ran its whole length.
- `Runner#take_off_kernel_list`: a device leaves the kernel's list when it connects,
  not when its link ends. Until it is off the list, the kernel connects again to
  every advertisement, and a Remove Device that comes just after such a connection
  leaves a link up that nothing ends before the next reset. The entry in
  `auto_connect_list` stays until the link ends.
- `GattWalker::Bearer`: the ATT bearer is an L2CAP socket bound with CID 0x0004
  *before* `connect`, which attaches to the existing link and holds it open; an
  unbound connect would create a new connection. The bearer never sets
  `BT_SECURITY`; pairing is refused by the Runner's mgmt configuration.
- `GattWalker::UNSUPPORTED_GROUP_TYPE`: Android's GATT server answers the
  secondary-service sweep (Read By Group Type 0x2801) with `0x10`; that ends the
  sweep normally, since GATT has no secondary-service discovery procedure.
- `Runner#hci_reset`: the cycle-start controller reset is load-bearing (removing
  it regressed version reads), so it is deferred while GATT walks are in flight,
  never removed. It needs no pause around the power on: the Set Powered off reply
  is sent from `hci_dev_close_sync` after `HCI_UP` is cleared, and the power on is
  queued behind the rest of that close.
- `Mgmt#power_on`: Set Powered can answer SUCCESS and leave the radio off; only
  the settings in the reply show it, so the status alone is never trusted. The
  power off's reply frees its pending command (`__mgmt_power_off`) before its
  completion has run; a power on that is allocated at the same address meanwhile
  passes the completion's `mgmt_pending_valid`, which compares addresses only,
  and is answered and dropped. Seen on an MT7925 in 1 of 1,697 power cycles, and
  reproduced on 7.3.9 with `tools/power-cycle`. It is sent again at once.
- `Mgmt::POWER_TIMEOUT`: a power off waits for the kernel's command queue, which
  a dead LE Link held for 8.3 s on device (2 s per unanswered command). Giving
  up at the ordinary 6 s left the radio off, since the power off still went
  through afterwards with no power on to follow it.
- `Mgmt#recover_not_ready`: rfkill unblock clears the block and nothing else
  (`hci_rfkill_set_block`), and blocking powers the controller off, so
  rfkill-reset never turns a radio on by itself. A command answered NOT_POWERED
  gets a Set Powered first, and rfkill-reset plus another Set Powered only if
  that fails.
- `Mgmt#presence_loop`: a controller drop is handled on the presence watcher
  thread, from the kernel's Index Removed or from a command's INVALID_INDEX
  (the kernel sends Index Removed only for a controller that finished setup),
  whether or not a command is in flight. A mgmt command for a removed
  controller, or one still in setup, answers `0x11` INVALID_INDEX, and Index
  Added arrives once setup ends. A controller that comes back is a new kernel
  device (`hci_release_dev` frees the old one's lists, auto-connect included).
  It powers itself off 2 s after setup unless Set Powered arrives, and a
  dual-mode one starts with LE disabled, so power, transports and pairing
  settings are applied again before held commands are released and the
  generation moves. The wait counts from Index Removed when the kernel sent
  one. A wait that times out is the only one: it goes to `on_controller_gone`
  (the Runner's FATAL, which exits), and every later command raises
  `ControllerAbsentError` without being sent. No discovery re-arm is sent from
  Index Removed until the restore has run. The index can change on return
  (`ida_alloc_max` picks the lowest free id, and the old one is freed only when
  the last reference drops; an MT7925 whose firmware setup timed out inside a
  power-on reset itself from `hci_dev_open` and came back under a new one).
  While waiting, `Mgmt#follow_moved_controller` looks for the controller's
  address under the other indexes (woken by any index's Index Added) and moves
  `Mgmt#index`; the confirming read also checks the address, since another
  controller can take the old index. The address alone is not enough when it
  is all-zero (controllers with no public address, such as LE-only dongles)
  or shared (clones): the controller must then also have our sysfs device
  path or, failing that, our debugfs identity (`ControllerKey`, read for ours
  at startup), and exactly one may match; otherwise nothing is followed and
  the wait ends in the FATAL. The Runner follows at the restore
  (`Runner#follow_controller` and `Adapter#follow`, from `Mgmt#on_controller_restored`):
  `bt_device`, which `rfkill-reset` and log lines read, and btmon, restarted on the
  new `-i`; `HciCommand` reads `Mgmt#index` at each reopen. The LE identity is
  re-resolved by the discovery thread (`refresh_le_identity_if_restored`). A command's INVALID_INDEX can arrive before Index Removed
  (0.13 s on device); removals counted before the read that finds the
  controller belong to the same absence (`Mgmt#absorb_removals`).
- `Mgmt#exec_untracked`: without presence tracking (the load-time address
  read) INVALID_INDEX is handed back at once. rfkill-reset cannot bring back a
  controller that is not there, and blocking one still in setup makes the
  kernel close it when setup ends.
  Once `stopping!` has been called every not-ready status is handed back
  unretried, with no wait and no rfkill-reset; the shutdown reset logs it.

## Chunking is where most bugs have come from

`btmon`'s output format drifts between BlueZ versions and each drift silently
breaks an assumption here.

The invariant: **any event that renders a device address must be a chunk start.**
Handle-carrying events count, because btmon resolves the handle and prints the
address. An address-bearing event missing from `HCI_EVENT_START_CODES` or
`LE_META_START_SUBEVENT` is appended to whichever chunk is open and merges a
second device into it. Symptoms: the `multi-address-line` and
`multiple-unique-address` counters climb. Specs use a deliberately non-start
address-bearing event as a stand-in to exercise merging; it has been repointed
three times as each became a start code, expect to move it again.

btmon prints a bare `Handle: N` for a connection it has no record of: every
handle-carrying event in older releases (`spec/fixtures/btmon.stdout`), and in
current ones a link that was up before btmon started. The chunker keeps its own
handle -> address map, filled from Connect Complete and LE (Enhanced) Connection
Complete, refreshed from any `Handle: N (...) Address: X` line and cleared on
Disconnect Complete after that event is attributed, each only on Status
Success as btmon does. A chunk start with a bare handle and no address gets the
line rewritten to `Handle: N Address: X` before counting, so the parser sees one
format; a non-start is never rewritten, since an added address would merge it.

Current btmon (5.88) also differs from older releases in ways the handler and
parser have to accept, all in `spec/fixtures/btmon_vhci_e2e.log`: a
`Request: #N (...)` line comes before an event's `Status:`, so a status is
found by searching the event, never by position; a features page is a
`Features[page/subpage][len]:` label plus a hex dump line, which
`Parser#legacy_features` rewrites to the old one-line `Features: 0x..` form; with
a Core 6 controller, LE features come in LE Read All Remote Features Complete
(`0x2b`), whose pages after the first are three labels of 8 bytes each; and
a classic mgmt Device Found carries `BR/EDR Address:`.

`btmon` decodes connection payloads, and the decoded field names collide with
device attributes (an L2CAP Information Response has a `Features:` block). ACL,
SCO and ISO data is therefore dropped in the handler (`ACL_DATA_RE`, both the
`BR-ACL`/`LE-ACL` and `ACL Data RX`/`TX` spellings). That drop is also what keeps
GATT walk traffic, which rides the LE link as ACL data, out of the pipeline;
`spec/gatt_pipeline_replay_spec.rb` proves it against a real capture.

`Device.update_or_create_from_result` uses explicit attribute allowlists, so a new
result key is ignored unless added. That is deliberate: the parser can carry
non-device data on the result hash (how `le_connectable` reaches `ConnectTracker`).

## Counters are the debugging interface

Health counters live on `CliUserInterfaceTracker` and `GattScanner` and render on
the CUI's `log_level: debug` lines. They are built to reconcile:

- auto-connect: `added` = `connected + failed + timeout + lost` once a phase
  settles. `lost` counts entries the controller took with it when it dropped.
- controller: `drops` and `restored` (the generation) on the debug line; drops
  one ahead means the controller is absent and commands are held.
  `power-on-ignored` counts the power ons that left the radio off and were sent
  again.
- messages dropped: what the kernel dropped because a socket's receive queue was
  full, per socket. `mgmt` and `hci` should read 0; each one may have been a
  command's reply or a link coming up. `btmon` above 0 means that we fell far
  behind; `unknown`, that its socket cannot be reached.
- direct LE: `unreachable` (asked, no answer), `passed-over` (timed out while
  other links kept coming up), `error` (never got to ask),
  `abandoned` (our budget ran out) and `conn-limit` (controller out of LE slots,
  EMLINK) are kept apart on purpose. Collapsing them hid a socket bug for a whole
  device run. Give a new outcome its own bucket.
- chunker: `multi-address-line`, `multiple-unique-address`, `zero-address`,
  `truncation-detected` should all read 0. `handle-mapped` counts bare-handle
  chunk starts attributed from the handle map, `handle-unmapped` those with no
  mapping, which are then dropped as `zero-address`. Both stay near 0 on current
  btmon, which resolves handles itself; `handle-unmapped` climbs for links that
  were up before btmon started, and on a CSR adapter (UD100) by one for each LE
  link that failed at once, whose features request it still answers.
- requests: `asked` = `ok` + `failed` + missed turns, refusals and drops, per
  request type. `repeats` is how many of `ok` were not the device's first; read
  it before calling a steady `ok` progress. `failed` counts strikes, so
  `version ok` can exceed what was asked for it: every link reads a version that
  is due, whatever it was raised for. `not-due` counts the links that did not,
  since the last answer was less than `info_scan_rate` old.
  A request given up is tried again `GIVEN_UP_RETRY` after its last failure.
  `given-up` climbing while devices stay online means the limit or
  `FAILED_RETRY_INTERVAL` is too tight. `gone` devices left the queue untried.
- discovery re-arm: read `issued`, `rate-limited`, `owed-sent`, `watchdog`,
  `refused` together. `owed-sent` is the skipped re-arms sent later;
  `watchdog` stays near 0, and climbing means re-arms are refused or get no
  outcome.
- GATT: `attempted` = `in-flight` + the ten outcome counters (`complete`,
  `partial`, `protected`, `unchanged`, `refreshed`, `hash-retry`, `busy`,
  `timeout`, `disconnected`, `error`)
  in every snapshot; `skipped`, `deferred`, `resumed`, `peer-req`, `reset-deferred`
  and `name-unknown` sit outside that invariant.

With the Stream Builder add-on installed, `GattMetrics` publishes the GATT
counters, both LE Link counts and `conn-limit` at each of its timed flushes, as
the change since the previous flush.

Counters start at 0 and are never reset while the process runs. When a fix cannot
be validated without hardware, add a counter or a debug line rather than guess;
several of the above were found that way.

## Running the specs

`btmon` must resolve on `PATH` or requiring `runner.rb` exits. Put a stub on the
path and run the whole suite:

```sh
mkdir -p /tmp/fakebin && printf '#!/bin/sh\nexit 0\n' > /tmp/fakebin/btmon && chmod +x /tmp/fakebin/btmon
PATH=/tmp/fakebin:$PATH bundle exec rspec
```

- No spec outside `spec/vhci` needs a controller. `spec/runner_spec.rb` replays
  `spec/fixtures/btmon.stdout` through a real `Runner` (no discovery thread under
  `BLUE_HYDRA=test`); its LMP version and features arrive on handle-only events
  and reach the device through the chunker's handle map.
- Requiring the library has side effects: it rewrites `blue_hydra.yml` and writes
  `blue_hydra.log` and `blue_hydra_chunk.log` in the repo root. `spec_helper` sets
  `ENV["BLUE_HYDRA"] = "test"` (pins those paths, in-memory DB) and runs with
  `daemon_mode` true, so the CUI-active guard is off unless an example stubs it.
  Back the three files up and restore them around any standalone script.
- `blue_hydra_chunk.log` in the repo root must stay byte-identical across a run.
  `spec_helper` installs a `ChunkLogGuard` that fails the suite if anything writes
  it; a spec that exercises that path installs its own double.
- The library uses `Data.define` and the test group's `rantly 3.0.0` needs Ruby
  3.3 or newer, so the suite needs Ruby 3.3+ whatever `README.md` says about the
  runtime. Downstream images run `bundle install --without development` and then
  this suite at build time, so test-group gems must resolve on the deployment Ruby.
- Property tests use `rantly` with at least 100 generated cases (most run 200 or
  more) and must print the failing input. Each is named `Property N` in a comment
  that states the property in words first.
- `spec/vhci` is the tier against emulated controllers, tagged `:vhci` and
  skipped unless `BLUE_HYDRA_VHCI` names the peer map `ci/vhci/start.rb`
  writes. `ci/vhci/run.sh` starts the emulator and runs the whole suite with
  it, inside the VM (`tools/ci-docker --vhci`, README) or a host-vhci
  container; arguments narrow it to an rspec selection. The peers and what
  blue_hydra should record for each are in `ci/vhci/peers.rb` and
  `spec/vhci/e2e_spec.rb`; `spec/support/vhci.rb` has the helpers. Only
  controllers with the emulator's address prefix and manufacturer are ever
  configured. A behaviour btvirt cannot emulate is listed in TODO item 25
  rather than faked. `spec/vhci/e2e_spec.rb` also limits how long discovery may
  be off, measured by `tools/discovery-windows` from the kernel's events: total
  scanning time, the longest gap, the power cycle and watchdog re-arms each have
  a limit, since one lost fix can hide in the total. CI prints the figures in
  each run's summary. `spec/support/vhci_proxy.rb` (`VhciProxy`) covers two
  of them: a new vhci controller forwarding to a spare btvirt controller over
  an HCI user channel, reporting any address (all-zero included) and coming
  back under another index on `reopen` (`spec/vhci/proxy_spec.rb`).
- `ci/vhci/landing.rb` (README, "Landing") is where to measure scheduling and
  load: `bin/blue_hydra` among 720 devices from `ci/vhci/crowd.rb`, whose radio
  model has distance, collisions, lost connects and a connection limit.
  `spec/vhci/landing_spec.rb` holds it to limits. Compare a change over several
  `--seed`s, and with `--landed 180` for version reads: one run varies a lot.
  Read `discovery thread` first, since the radio's time is what runs out there,
  not the CPU's. `spec/crowd_spec.rb` checks the crowd without a controller.
- `spec/support/fake_att_peer.rb` is the GATT harness: a scripted ATT peer and
  `GattDatabase.generate` for property tests. Walker behaviour is specified
  against it, not against a reimplementation of the walker.
- Keep `ruby -w` clean on files you touch.

## Database

`lib/blue_hydra/database.rb` opens it, `database_converter.rb` converts one
written by DataMapper, and `Device` and `SyncVersion` are Sequel models, which
read their columns from the open database when they load.

- The version is SQLite's `user_version`. A start with the current version looks
  at no row. Version 0 with tables is a DataMapper database.
- To change the tables, raise `VERSION` and add a step to `UPGRADES`. Never edit
  `DEVICE_COLUMNS` or `create_devices` alone: they are version 1, which new and
  converted databases are made as before the steps run. A step must not leave a
  row in an old format behind its version number.
- The `CHECK` rules on booleans and dates are why the version can be trusted: an
  old blue_hydra opening the file cannot write its own format into it. Insert
  dates through Sequel, or as `YYYY-MM-DD HH:MM:SS.ffffff` in UTC.
- The converter works on a copy and renames it over the original last. Nothing
  before the rename may write to the original. Its values are verified in Ruby,
  apart from the SQL that converts them; keep the two separate.
- A database that cannot be used raises `Database::Error` with an event key and
  advice, and ends the process. Only a file SQLite calls corrupt is moved to
  `.corrupt`, never one that is locked or not accessible.
- One connection serves all threads. A second one to an in-memory database would
  be another, empty, database.
- A remote device can put a NUL in a name. SQLite ends a statement there, so
  `Database::CutAtNul` cuts every text literal at it.
- `Device#save` on an unchanged record does nothing: no hooks, no sync.
- `DatabaseWorker` keeps the records it wrote last (`DeviceCache`) and hands
  them to `Device.update_or_create_from_result` instead of having each one read
  again. That is only right while nothing else writes the table: a change made
  outside that call has to `clear` the cache, as `DatabaseWorker#sweep` does.
- `DeviceCache` also knows the UAP/LAP of every stored device, so a new one is
  stored without looking for it first. It may know too many, which costs a query,
  but never too few, which would store a device twice: only
  `update_or_create_from_result` may add devices.
- A new `Device` is not read back after the INSERT. `Device#_save_refresh` gives
  the record the values its row has, which `DeviceCache` relies on: anything else
  that changes a value on its way into the table has to be done there too.
- `result_queue` holds the parser's Hash, not a copy. The parser must not change
  one after pushing it.

## Benchmark

`bin/blue_hydra --benchmark` (`lib/blue_hydra/benchmark.rb`, README) times a
replay through the real `Runner`.

- Each run is a child forked before the library is loaded, because loading it
  opens the database. `BlueHydra.state_dir`, seeded like `@@no_db`, keeps the
  config, logs and database in the child's temporary directory. A new file the
  library writes has to honour it too.
- Writes are timed in `DatabaseWorker#store`, and the totals come back with the
  database process' goodbye.
- The time is wall clock, and the database works beside the parser, so its share
  is not part of a sum.
- Without FILE it replays the largest capture in `spec/fixtures`, local ones
  included, so adding a larger one ends the comparison with earlier results.
- `--benchmark` runs in daemon mode, so it cannot show what the CUI costs. After
  a change to the device table or its drawing run `--benchmark-cui`
  (`lib/blue_hydra/cui_benchmark.rb`): looking for a row by reading the table took
  a quarter of the CPU among 2,000 devices and nothing here showed it.

## Replaying captures

`spec/fixtures/` holds `btmon_raw_*.log` captures from device runs, some very
large, `btmon_gatt_walk.log`, a small cut with three concurrent GATT walks, and
`btmon_vhci_e2e.log`, current btmon against every emulated peer (cut with
`ci/vhci/cut-fixture.rb`). Each fixture's README records the provenance and
expected counts. Captures are the
strongest verification short of hardware.

- Replay through the shipped classes (`BtmonHandler.allocate` with an injected
  queue, the real `Chunker` and `Parser`), never a reimplementation;
  `spec/support/btmon_replay_harness.rb` does this. Validate a harness by
  checking it reproduces the counters the device reported.
- `btmon_chunk.log`-style fixtures are a different format and hang `chunker_spec`
  rather than fail; only `btmon.stdout`, `btmon_gatt_walk.log` and
  `btmon_vhci_e2e.log` are referenced by specs.
- Measure from ground truth. How long discovery was off comes from the capture's
  `MGMT Event: Discovering` transitions, not from our log lines, which fire only
  when we notice. Measure old and new captures with the same script before
  claiming an improvement, and prefer a statistic over a maximum: the longest
  discovery-off intervals on device were the kernel's own connection attempts,
  with nothing of ours in flight.
- Counting traps in this data: `grep -c` on an event name overcounts because
  btmon prints event masks that list subevent names; a `Status:` line may belong
  to an HCI or a MGMT event and the two use different code namespaces; one chatty
  address can dominate an aggregate, so check before generalising; a capture may
  end mid-message, which is a replay artifact.
- Chunk and GATT-walk frames may carry btmon's `tool[pid]: ` prefix with an empty
  tool name (`[1234]: `); `BtmonHandler::TOOL_PREFIX_RE` accepts it and a
  frame-boundary regex that requires a name misses those lines.
- New fixtures and capture excerpts quoted in specs have device names, addresses
  and OUI/vendor text rewritten consistently before commit, hex-encoded names,
  byte-reversed addresses in dumps and btmon's shifted-byte renderings included,
  with every line's byte length and dump/gutter agreement preserved so replay
  counts and padded-header alignment hold. The fixture's README records the rule
  and the invariants (line count, byte count, sha256), never the mapping.
  Captures of emulated controllers only (the vhci tier, run in the VM) are not
  rewritten: their addresses and names are the emulator's. A host-vhci run's
  capture can include the host's real devices and is never a fixture.

## Conventions

- Comments record the non-obvious why: the kernel behaviour, the measurement, the
  failure that motivated the code. Assume the reader knows Ruby. Where a number
  came from a device run, say so and give the number.
- Best-effort paths degrade rather than raise. Transport setup, pairing
  suppression, scan resumption and GATT walks all log and carry on, because
  scanning imperfectly beats not scanning. Reserve fatal for "this process cannot
  do its job at all", and say what was enabled at the time.
  `ControllerAbsentError` is not a StandardError, so those paths let it through
  by construction: an absent controller that did not come back has already
  ended the process through `Mgmt#on_controller_gone`. Do not rescue it outside
  the discovery thread's outermost block.
- `btmon` is the only BlueZ tool blue_hydra runs. `hcitool` is for specs and
  `tools/` alone. `Command.execute3` never raises for a binary that
  cannot be run: it returns exit 127 or 126 as a shell would, and
  `Command.not_run?` tells a caller so. A caller that reads "no output" as
  success must check that first (`Mgmt#rfkill_reset_outcome` does).
- Tests land with the code they cover, and a spec that pins a device-observed
  behaviour cites the observation.
- Nothing that tracks one device is committed in specs, fixtures, `TODO` or
  comments, existing code included: addresses (colon text, spaced or packed hex,
  byte-reversed, btmon's shifted New Connection Parameter form and its Store
  hint byte), names with a serial or address, serials, System IDs, per-device
  payload fields. Synthetic public addresses use a locally administered OUI,
  random ones keep the bits their tag implies; the mapping is never committed.
  btvirt's own addresses (`00:AA:01:<index>:<id>`) and the `bh-vhci-*` names
  are emulated, not devices, and are used as they are.
- GATT reads are read-only and unauthenticated by design: no pairing, no writes,
  no CCCD subscriptions. An attribute that needs security is recorded as
  `protected`, and the Identity_Set values (Device Name, Appearance, Device
  Information strings, System ID, PnP ID, Database Hash) are stored in their own
  `gatt_*` columns and never overwrite the advertised `name`, `appearance`,
  `manufacturer` or `firmware`.
