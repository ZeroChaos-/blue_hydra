# BlueHydra

BlueHydra is a Bluetooth device discovery service built on top of the `bluez` 
library. BlueHydra makes use of ubertooth where available and attempts to track
both classic and low energy (LE) bluetooth devices over time. 

## Installation

The files in this repository can be run directly.

Ensure that the following packages are installed: 

```
bluez
ubertooth # where applicable
sqlite3
libsqlite3-dev
```

If your chosen distro is still on bluez 4 please choose a more up to date distro.  Bluez 5 was released in 2012 and is required.

BlueHydra drives discovery, resets, connections and info scans through the
kernel Bluetooth management (mgmt) API and raw HCI/L2CAP sockets directly, so
`btmon` is the only BlueZ tool it runs. The deprecated tools (`hcitool`,
`l2ping`) and the dbus `test-discovery` helper are not needed. The `bluez-test-scripts`, `python3-bluez`, and `python3-dbus` packages
that those relied on are therefore no longer required.

On Debian-based systems, these packages can be installed with the following command line:

```sudo apt-get install bluez libsqlite3-dev ubertooth```

To install the needed gems it may be helpful (but not required) to use bundler:

```
sudo apt-get install ruby-dev bundler
(from inside the blue_hydra directory)
bundle install
```

In addition to the Bluetooth packages listed above you will need to have Ruby
version 3.3 or newer installed, as well as Ruby development headers for gem compilation (on
Debian based systems, this is the `ruby-dev` package). Ruby 3.2 can run the
service itself but not the test suite. With ruby installed add the `bundler` gem and
then run `bundle install` inside the checkout directory. 

Once all dependencies are met simply run `./bin/blue_hydra` to start discovery.
If you experience gem inconsistency try running `bundle exec ./bin/blue_hydra` instead.

blue_hydra turns on YJIT, Ruby's just-in-time compiler, when Ruby was built with it, which makes it
somewhat faster (`ruby --yjit -v` tells). On Gentoo and Pentoo that takes `USE=jit` for `dev-lang/ruby`.

There are a few flags that can be passed to this script: 

* `-d` or `--daemonize`: suppress CLI output and run in background
* `-z` or `--demo`: run with CLI output but mask displayed macs for demo purposes
* `-p` or `--pulse`: attempt to send data to Pwn Pulse
* `--pulse-debug`: store what would be sent to Pulse in a file for review
* `--stream-builder`: send device data to Stream Builder and metrics to CloudWatch via Greengrass; if the optional Stream Builder support is not installed a warning is logged and the flag has no effect
* `--stream-builder-debug`: store what would be sent to Stream Builder in a file for review
* `--no-db`: keep the database in memory only, nothing is written to disk
* `--rssi-api`: open 127.0.0.1:1124 so other processes can poll for seen devices and RSSI (same as `signal_spitter: true` in the config file)
* `--no-info`: skip info scans, for fox hunting; some device details will be missing but tracking has fewer gaps
* `--mohawk-api`: write the CLI table as JSON to `/dev/shm/blue_hydra.json`
* `--benchmark [FILE]`: time 5 replays of a btmon capture and exit, see [Benchmark](#benchmark)
* `--benchmark-cui [FILE]`: the same for the CUI
* `-v` or `--version`: print the version and exit
* `-h` or `--help`: show the option summary and exit


## Recommended Hardware
BlueHydra should function with most internal bluetooth cards but we recommend 
using the Sena UD100 adapter.

Additionally you can make use of Ubertooth One hardware to detect active devices
not in discoverable mode.

Two adapters find and read devices faster than one, see [Two adapters](#two-adapters).

**Note:** using an Ubertooth One is _not_ a replacement for a conventional
bluetooth dongle. 

## Configuring Options

The config file `blue_hydra.yml` is located in the install directory, unless /etc/blue_hydra exists,
then it is in /etc/blue_hydra. (Pwnie Express sensor images used to keep it under
`/opt/pwnix/data/blue_hydra/`; the current code does not look there.) On startup blue_hydra
rewrites the file, adding any option it lacks with the default value, so new options show up in
the file after pulling new code.

The following options can be set:

* `log_level`: defaults to info level, can be set to debug for much more verbosity. If set to `false` no log or rssi log will be created.
* `bt_device`: specify device to use as main bluetooth interface, defaults to `hci0`
  At startup blue_hydra empties this adapter's kernel auto-connect list and BR/EDR accept list,
  so a crashed run cannot leave the kernel connecting its devices. On an adapter `bluetoothd`
  also uses, that drops `bluetoothd`'s entries too: paired devices will not reconnect on their own
  until `bluetoothd` re-adds them (restarting it does).
* `bt_connect_device`: a second adapter that makes the connections while `bt_device` listens, defaults to `false`.
  See [Two adapters](#two-adapters).
* `ubertooth_index`: defaults to `"0"`, the `-U` device index passed to `ubertooth-util`, `ubertooth-rx` and `ubertooth-scan`
* `info_scan_rate`: seconds until a device that was read successfully is read again, defaults to 600. It waits longer while another device in range has not been read once.  Values too small will be set to 45.  Value of 0 disables info scanning.
  The wait starts with a success, separately for the version of an LE device, its GATT data and the info scan of a classic
  device. After a failure the device is tried again when it is next seen, 5 seconds later at the earliest; a classic
  device is also retried once without being seen. After three failures in a row it is left alone for 10 minutes, or until it has been offline.
* `btmon_log`: `true|false`, if set to true will log filtered btmon output
* `btmon_rawlog`: `true|false`, if set to true will log unfiltered btmon output
* `file`: if set to a filepath that file will be read in rather than doing live device interactions
* `rssi_log`: `true|false`, if set will log serialized RSSI values
* `aggressive_rssi`: `true|false`, if set will agressively send RSSIs to Pulse
* `signal_spitter`: `true|false`, defaults to false; same effect as the `--rssi-api` flag
* `chunker_debug`: `true|false`, defaults to false; writes chunks of btmon output that carry no address or more than one address in full to `blue_hydra_chunk.log` for debugging
* `le_connect_parallel`: how many direct LE connects to private-address devices run at once, defaults to 10
* `connect_to_nonconnectable`: `true|false`, defaults to false; when true blue_hydra also attempts to connect to devices that have only ever advertised as non-connectable (such attempts cannot succeed, which is why this is off by default)
* `ui_inc_filter_mode`: `:disabled|:hilight|:exclusive`, set ui filtering to this mode by default
* `ui_inc_filter_mac`: `- FF:FF:00:00:59:25`, set inclusive filter on this mac, each goes on a newline preceded by a hyphen and space
* `ui_inc_filter_prox`: `- 669a0c20-0008-9191-e411-1b11d05d7707-9001-3364`, set inclusive filter on this proximity_uuid-major_number-minor_number, each goes on a newline preceded by a hyphen and space
* `ui_exc_filter_mac`: same syntax as ui_inc_filter_mac, but exclude instead
* `ui_exc_filter_prox`: same syntax as ui_inc_filter_prox, but exclude instead
* `ignore_mac`: same syntax as ui_inc_filter mac, but entirely ignore device, both db and ui
* `gatt_scan`: `true|false`, defaults to true; read once at startup. `false` turns GATT scanning off entirely (see below)
* `gatt_walk_timeout`: seconds allowed for one GATT walk, defaults to 10; accepted values are 1 to 60 (integer or decimal)
* `gatt_walk_parallel`: how many GATT walks run at once, defaults to 3; accepted values are integers 1 to 8
* `gatt_read_all`: `true|false`, defaults to true; `false` reads only the identity characteristics (Device Name, Appearance, Device Information strings, System ID, PnP ID, Database Hash) and skips every other value

A `gatt_*` option set to a value outside its accepted type or range falls back to its default and
blue_hydra logs one warning at startup; the sensor keeps running.

## Two adapters

With one adapter, scanning stops while blue_hydra connects to a device. With two, one listens all the
time and the other makes the connections:

```yaml
bt_device: hci1            # listens: discovery, and every signal strength shown or stored
bt_connect_device: hci2    # connects: versions, GATT, classic info scans, l2ping
```

Among 720 emulated devices that raised the scanning time from 26-42 % to 100 %, found all of them
instead of 685 to 717, and had 95 % stored after 16 to 23 s instead of 41 to 73 s.

* **Use two of the same model.** Two adapters of one model can still differ: of two UD100s, one hears
  devices 10 to 14 dB weaker. The better one should listen.
* **Keep them about 30 cm apart.** The one that connects disturbs the other. With one transmitting
  without a break, a good UD100 still heard 90 % at 30 cm, and 58 % when they almost touched.
* **Don't put both on one simple USB hub.** Behind some hubs only one Bluetooth adapter works at a time.
  It depends on the computer too: two UD100s behind the same hub failed on an AMD laptop and worked on an
  Intel one. `tools/hub-pair` checks yours.

If only one of them is there at the start, or only one switches on, it does both jobs, and a red line on
the screen says why. Restart blue_hydra to use the other. If either goes away while blue_hydra runs, no
new connection is started; if it is not back after a minute, blue_hydra stops and names it.

blue_hydra compares how loud both hear the same devices, and shows the result on the screen once it has
compared 8 devices ("Comparing adapters: 5 of 8 devices" until then; with `--no-info` there is nothing to
compare). A red block at the top of the screen, a log line and an event tell you when something is wrong:

* `ADAPTERS DO NOT MATCH`: one hears devices at least 6 dB weaker than the other. Check its antenna and its
  position, then try another adapter. It goes away when they are less than 4 dB apart.
* `IS THE BETTER ONE FOR DISCOVERY`: the weaker one is the one that listens. Swap the two settings as shown
  and restart. blue_hydra does not swap them itself.
* `ADAPTERS ARE DIFFERENT MODELS`: USB model, manufacturer, Bluetooth version or supported features differ.
  Such adapters may also measure signals differently, so the comparison is only a rough one.

blue_hydra does not start with two adapters that have the same address, since the kernel chooses the
adapter to connect from by its address.

## GATT scanning

After an LE device has been connected, whether through auto-connect or a direct connect,
blue_hydra reads its GATT database. The read is read-only and unauthenticated: no pairing,
no writes, no subscriptions.

* What is read is stored in the `gatt_*` columns of the device record: service UUIDs, the
  characteristic list, Device Name, Appearance, the Device Information strings (manufacturer
  name, model number, serial number, firmware, hardware and software revision), System ID,
  PnP ID and Database Hash.
* These columns never overwrite the advertised `name`, `appearance`, `manufacturer` or
  `firmware`; both sets are kept.
* An attribute the device keeps behind security (pairing, encryption or authorization) is
  recorded as `protected`, with no value stored.
* A device that has a Database Hash is read in full once while it stays online. After that,
  connections to the same address, at the `info_scan_rate` cadence, read the hash and, while it
  is unchanged, read again only the values read last time, such as battery level, Device Name
  and firmware revision. The Generic Access link-configuration values and the Generic Attribute
  values other than Server Supported Features are left out. A changed value updates its stored
  entry and, for an identity value, its `gatt_*` column. A changed hash, or a device that went
  offline and came back, is read in full. A
  device with no Database Hash, or whose last read was incomplete, is read again on the
  `info_scan_rate` cadence. A device that changes its address is read in full at each new address.
* In the CLI the NAME column shows the complete advertised name if one has been seen,
  otherwise the GATT Device Name, otherwise the shortened advertised name.
* `gatt_scan: false` in `blue_hydra.yml` turns GATT scanning off; `gatt_walk_timeout`,
  `gatt_walk_parallel` and `gatt_read_all` tune it (see Configuring Options).
* With `--stream-builder` and the full Stream Builder support installed, the GATT counters
  are published once a minute as metrics: Walk outcomes, handoffs, LE Links raised, Walks in
  flight and the oldest one's age, the bytes of characteristic lists stored, the time and
  requests Walks took, and connects the controller refused for lack of a free link. Every
  series is sent every minute, zeros included, also with `gatt_scan: false`. The open source
  build publishes none of them.

How the scan works internally is described in `AGENTS.md`.

## Usage

It may also be useful to check blue_hydra --help for additional command line options.  At this time it looks like this:

```
Usage: BlueHydra [options]
    -d, --daemonize                  Suppress output and run in daemon mode
    -z, --demo                       Hide mac addresses in CLI UI
    -p, --pulse                      Send results to hermes
        --pulse-debug                Store results in a file for review
        --stream-builder             Send device data to Stream Builder and metrics to CloudWatch via Greengrass
        --stream-builder-debug       Store Stream Builder results in a file for review
        --no-db                      Keep db in ram only
        --rssi-api                   Open 127.0.0.1:1124 to allow other processes to poll for seen devices and rssi
        --no-info                    For the purposes for fox hunting, don't info scan.  Some info may be missing, but there will be less gaps during tracking
        --mohawk-api                 For the purposes of making a hat to cover a mohawk, shit out the ui as json at /dev/shm/blue_hydra.json
        --benchmark [FILE]           Time 5 replays of a btmon capture (default: the largest in spec/fixtures) and quit. Needs no root or controller; other options do not apply
        --benchmark-cui [FILE]       The same with the CUI drawing to a terminal nobody sees, and its cost per message and per redraw with 100 to 5000 devices
    -v, --version                    Show version and quit
    -h, --help                       Show this message
```

## Benchmark

`./bin/blue_hydra --benchmark [FILE]` replays a btmon capture (plain, `.gz` or `.xz`) through the
whole pipeline 5 times, each on a new, empty database, and prints the average of the runs left after
dropping the fastest and the slowest: total time, chunks per second and the part spent in the
database. Without FILE it takes the largest capture in `spec/fixtures`.

* It needs no root, controller or btmon, uses the default settings rather than your
  `blue_hydra.yml`, and keeps its database and logs in a temporary directory.
* To compare two versions, use the same machine, Ruby and capture (its sha256 and whether YJIT is on
  are printed), with nothing else running, another benchmark included. The load average is printed
  with the result. Repeat the benchmark to see how much the results vary before trusting a small
  difference.
* The chunk, write and device counts should be the same on both sides. If they are not, the two
  versions did different work.

`--benchmark` runs without the CUI. `--benchmark-cui [FILE]` replays the capture with it, on a hidden
terminal of 50 rows and 200 columns, and prints the CPU time it took to keep the device table (per
chunk) and to draw it (per redraw). It then does both with 100, 1,000 and 5,000 made-up devices. The
time per message should hardly grow with their number, since every message in range costs it.

## Processes

While it scans, blue_hydra is more than one process, so that reading btmon and storing devices do not
wait for everything else on a busy site:

* `BlueHydra` controls the radio, reads what btmon said and draws the CUI. The PID file has its
  number, and it is the one to send signals to (INT or TERM to stop, HUP to open the logs again).
* `BlueHydra btmon` runs btmon, reads its output and writes the btmon logs.
* `BlueHydra connector btmon` does the same for `bt_connect_device`, if there is one. The names of its logs
  have the adapter in them.
* `BlueHydra database` is the only one that opens the database.

They end together. If one is killed, blue_hydra logs it and exits with status 1.

## Logging

All data is logged to an sqlite database (unless --no-db) is passed at the command line.  The database `blue_hydra.db` is placed in /etc/blue_hydra if that
directory exists, otherwise in the directory blue_hydra was started from. (Pwnie Express sensors used to keep it under /opt/pwnix/data; the current code does not look there.)

The log file `blue_hydra.log`, and `blue_hydra_rssi.log` and `blue_hydra_chunk.log` when enabled, go to /var/log/blue_hydra if that directory exists, otherwise to the checkout directory.

The database will automatically be cleaned of older devices to ensure performance: a device record that has not been updated for two weeks is removed.  If you want to keep information about such devices it is your responsibility to offload data using one of the available options (`--pulse`, `--pulse-debug`, `--stream-builder`, `--stream-builder-debug`) or back up the database regularly.

### The database format

Scripts that read `blue_hydra.db` directly should expect:

* Booleans (`le_mode`, `classic_mode`, `le_connectable`) are `1` and `0`.
* `created_at` and `updated_at` are UTC, as `2026-07-24 06:20:33.000000`. `last_seen` is a Unix time.
* `PRAGMA user_version` is the version of the format.

Older versions of blue_hydra wrote `t` and `f`, and local times with an offset. The first start of this
version converts such a database, once:

* The conversion works on a copy and checks every value of it before the copy replaces the original, so
  a failure or a kill leaves the original as it was. The original is kept as `blue_hydra.db.datamapper`.
  Blue Hydra never deletes it; you can.
* It needs free space of a little over twice the database's size, write access to its directory, and no
  other program with the database open. Stop any running blue_hydra first.
* If it cannot be done, blue_hydra says why and how to fix it, sends a `blue_hydra_db_convert_*` event and
  exits. It does not start with an empty database instead.
* It is one way. An older blue_hydra cannot write to a converted database; to go back to one, put the
  `.datamapper` file back.

An example for a script wrapping blue_hydra and creating a csv output after run is available here:
https://github.com/pwnieexpress/pwn_pad_sources/blob/develop/scripts/blue_hydra.sh
This script will simply take a timestamp before blue_hydra starts, and then again after it exits, then grab a few interesting values from the db and output in csv format.

## Testing on hardware

`tools/controller-drop` takes a USB Bluetooth controller off the bus and brings
it back, to check that blue_hydra waits for it and restores it. Run it as root
while blue_hydra runs with `log_level: debug`:

```
sudo tools/controller-drop hci0 rebind           # driver unbind/bind, like a controller reset
sudo tools/controller-drop -d 5 hci0 reenumerate # USB re-enumeration, like a replug
sudo tools/controller-drop -d 70 hci0 rebind     # longer than the 60 s wait: one FATAL
```

The `Controller:` line on the debug CUI shows drops and restores; they match
once the controller is back.

`tools/discovery-windows <capture>...` reads a btmon text capture (`btmon_rawlog`,
plain or `.gz`) and prints how long discovery was off and how long each power
cycle took. Run it on a capture from before and after a change to compare them.
The virtual controller tests hold a run to limits on the same figures.

`tools/power-cycle` powers a controller off and on many times and counts the
power ons the kernel answers with success while leaving the radio off, or with
`-m` checks that blue_hydra turns it on regardless. Stop blue_hydra first; every
link of the controller is dropped:

```
sudo tools/power-cycle -n 5000 0        # hci0
sudo tools/power-cycle -n 5000 -b -m 0  # likelier to hit it, through blue_hydra
```

`tools/hub-pair` tells whether two adapters behind one USB hub work at the same
time on this computer. It switches one on and then the other, in both orders,
and prints how many HCI Resets reached an adapter while the other one was on. It
records the USB traffic of these two devices only, and needs nothing of
blue_hydra, so it can be copied to another computer to compare. Stop whatever
uses the adapters first; it leaves both off.

```sh
tools/hub-pair hci1 hci2 [ROUNDS] [RECORDING]
```

`tools/hw-docker` runs the scripted hardware checks in `tools/hw/` from a
container, so nothing runs as root on the host (being in the `docker` group is
root-equivalent, but every option the container gets is in the script). It
uses the `blue-hydra-vhci-ubuntu-26.04` image from `tools/ci-docker --vhci`,
host networking and `NET_ADMIN`/`NET_RAW`, never `--privileged` or `/dev`.
Stop `bluetoothd` first, except for `run-check`: it would enable and power the
controller itself.

```
tools/hw-docker bind-check [SECONDS]          # TODO item 26: a phone with its screen on, nearby
tools/hw-docker run-check SECONDS REF...      # compare commits, e.g. run-check 120 master HEAD
tools/hw-docker presence-check [a b c m d]    # TODO item 20: drops the controller off USB
tools/hw-docker dongle-check [MODE...]        # TODO items 20, 25, 26: two LE-only dongles
tools/hw-docker classic-check ADDRESS...      # classic info scans: ours and hcitool's
tools/hw-docker two-adapters LISTENER CONNECTOR [PART...]    # does one hear as much while the other connects?
tools/hw-docker pair-check FIRST SECOND [SECONDS [ROUNDS]]   # blue_hydra with one adapter against two
tools/hw-docker pair-drop LISTENER CONNECTOR [SCENARIO...]   # one of the two is taken off USB
```

`run-check` runs each commit (`.` for the working tree) twice in turn, then the last one with the
controller dropped for 3 s halfway, and reports scanning uptime, version reads,
the counters, power failures and discovery-off time of each run.
`classic-check` reads each classic device it is given five times with
`hcitool info` and five times with blue_hydra's own code, and prints how long
each took, how it ended and whether both learned the same. The devices need not
be discoverable, but have to be on and nearby.
`bind-check` probes and runs blue_hydra (`gatt_scan` on, `SECONDS` each,
default 150) with the adapter's public identity, then with a static random one
(`btmgmt static-addr` plus debugfs `force_static_address`), then again with the
static one from a container without debugfs, and always puts the public one
back. `presence-check` drops the controller with `tools/controller-drop` during
the discovery sleep, a scan phase, an auto-connect, while a dummy vhci
controller takes its index (`m`, when `/dev/vhci` exists) and once past the
60 s wait, timed from a live btmon. The adapter is
followed by its address, since a reset can bring it back under another index;
`BH_HW_HCI` picks it when there is more than one. `dongle-check` needs two
identical LE-only controllers with no public address and one other adapter;
nRF52840 dongles running Zephyr's `hci_usb` sample are that (built from nRF
Connect SDK v3.1.1 for the makerdiary nRF52840 MDK USB Dongle with
`west build -b nrf52840_dongle zephyr/samples/bluetooth/hci_usb` and copied
to the dongle's UF2 drive; Nordic's `ble_connectivity` firmware is not HCI).
It runs blue_hydra on one dongle with the static address it sets itself,
drops it, checks the FATAL for a static address bluetoothd would have set
when debugfs is missing, moves the dongle to a new index next to its twin,
and runs on the other adapter with the dongle up, counting LE connection
attempts per controller in the capture. `dongle-check twin-moved` asks you to
move the dongle to another USB port and expects the FATAL. The dongles are
followed by USB port. Results go to
`hw-out/<test>-<time>/` (ignored by git): `summary.txt` with addresses
replaced, and the btmon captures, logs and databases, which keep them and are
never committed.

## Running the specs in containers

`tools/ci-docker [distro...]` builds and runs the CI images locally (pentoo,
ubuntu-26.04 and alpine, all three by default) under `nice`. It prints PASS or
FAIL per distro and exits non-zero if any failed, the same thing
`.github/workflows/specs.yml` runs. The repository is copied into each image, so
the checkout is untouched. Each run checks `ruby -wc` over `lib/` for warnings,
then runs the whole spec suite; none of it needs a controller (`spec/vhci`,
which does, is skipped; see below).
The Dockerfiles are in `ci/docker/`; a plain `docker build` builds the `unit`
stage.

## Running the specs against virtual controllers

The vhci tier runs the whole suite again with real Bluetooth sockets, plus the
specs in `spec/vhci/`, against controllers emulated by BlueZ's `btvirt`: one
scanner and six peers (LE with a GATT server, iBeacon, resolvable private
address, extended advertising, a classic phone and a dual-mode device, see
`ci/vhci/peers.rb`). `spec/vhci/e2e_spec.rb` runs `bin/blue_hydra` against them
for 100 s and checks what it records and its health counters; the others drive
the probes, Mgmt and the presence watcher directly.

Two spare controllers in the same `btvirt` process are left unconfigured for
`spec/support/vhci_proxy.rb`, which takes one over with an HCI user channel and
forwards it to a new controller on `/dev/vhci` that reports whatever address
it is given (all-zero by default, optionally LE only), and can drop it and
bring it back under another index while a dummy controller holds the old one.
`spec/vhci/proxy_spec.rb` uses it for a controller with no address (the static
address Mgmt sets, the LE identity bind) and for a controller that moves
(`bin/blue_hydra` following it, and two all-zero controllers that cannot be
told apart). `ci/vhci/proxy.rb` runs one by hand, inside the VM, as root:

```sh
ruby ci/vhci/proxy.rb [--address XX:XX:XX:XX:XX:XX] [--le-only] <backend index>
```

It prints the new controller's index and reads `m` (move it to another index),
`r` (drop it and bring it back), `f` (free the old index) and `q` from stdin.
The backend indexes are `proxy_backends` in the peer map `ci/vhci/start.rb`
writes.

`ci/vhci/late-cancel.sh` checks the kernel, not blue_hydra: does it end an LE
connection that comes up just as it cancels the attempt? Up to bluetooth-next of
2026-12-18 it does not, and the device stays connected until the next adapter
reset. The proxy holds each new connection back until the cancel arrives, so
every attempt is such a one. It prints `LEFT UP` for a connection the kernel
forgot, and leaves a btsnoop capture and the kernel log in the output directory:

```sh
ci/vhci/run-vm.sh -t . -o OUT <image> <bzImage> /app/ci/vhci/late-cancel.sh [ROUNDS [close|remove|timeout|in-time...]]
```

`tools/ci-docker --vhci [distro...]` does it locally in a QEMU VM with its own
kernel, so the host's adapters and `bluetoothd` are never touched; only
`/dev/kvm` is passed into the container. It builds the pinned kernel once into
`~/.cache/blue_hydra-ci/kernel-<version>-<config sum>/bzImage`, builds each
distro's `vhci` image, runs the suite in the VM and leaves the logs, the e2e
btmon capture, a btsnoop capture of every controller for the whole run and the
device table in `~/.cache/blue_hydra-ci/out/<distro>`.
Pentoo's binhost has no qemu, so its vhci image builds qemu from source (5
minutes on 24 cores, about half an hour on a CI runner, where the layer is
cached). Builds run with `--network host`, so a VPN or cellular link's
smaller MTU does not stall the downloads.

The pieces, for running them by hand:

- Kernel: `ci/vm-kernel/build-docker.sh <outdir>` builds the version in
  `ci/vm-kernel/version` (checked against `ci/vm-kernel/sha256`) and leaves
  `<outdir>/bzImage`. One kernel serves every distro.
- Images: `docker build --network host --target vhci -f ci/docker/<distro>.Dockerfile -t blue-hydra-vhci-<distro> .`
  adds qemu and BlueZ's test tools (`ci/vhci/bluez.version` and
  `ci/vhci/bluez.sha256`), built into `/opt/bluez`.
- Run: `ci/vhci/run-vm.sh [-t tree] [-o outdir] [-c cores] <image> <bzImage> <guest script> [args...]`
  runs the guest script in the VM and exits with its status. `-t` mounts a
  checkout read-only over the image's copy, for iterating without rebuilding;
  `-o` is the results directory and `-c` the number of CPUs (4). Guest arguments must not contain spaces.
  `/app/ci/vhci/run.sh` runs the whole suite, or rspec with whatever arguments
  it is given (`/app/ci/vhci/run.sh spec/vhci`); `/app/ci/vhci/selftest.sh`
  checks that an image is complete.

```sh
ci/vm-kernel/build-docker.sh out/kernel
docker build --network host --target vhci -f ci/docker/alpine.Dockerfile -t blue-hydra-vhci-alpine .
ci/vhci/run-vm.sh -t "$PWD" -o out/results blue-hydra-vhci-alpine out/kernel/bzImage /app/ci/vhci/run.sh spec/vhci
```

CI also runs `ci/vhci/run.sh` directly on GitHub's arm64 runners, whose kernel
has `hci_vhci`, in a container started with `--network host --cap-add NET_ADMIN
--cap-add SYS_PTRACE --device /dev/vhci --device /dev/rfkill`. That container sees the host's controllers; only emulated
ones (the emulator's address prefix and manufacturer) are ever configured. Do
not run it that way on a machine with a real adapter you care about.

### Landing

`ci/vhci/landing.rb` runs `bin/blue_hydra` through an aircraft landing: 180 item
finders and iBeacons are on, and 180 pairs of headphones (144 classic, 36 LE),
then 180 phones and 180 laptops come on within four seconds.
`ci/vhci/crowd.rb` answers for all 720 on one emulated
controller: advertisements with distance, fading and collisions, connects that
may fail or drop, GATT databases, inquiry and paging. It reports how much was on
the air, stored and read, how long that took, how discovery and the discovery
thread spent the time, and what blue_hydra used. `spec/vhci/landing_spec.rb` runs
it with limits as part of the vhci suite.

```sh
ci/vhci/run-vm.sh -o out/landing <vhci image> out/kernel/bzImage /app/ci/vhci/landing.sh [--seed N] [--landed SECONDS]
```

`--phones`, `--beacons`, `--laptops`, `--headphones` and `--le-headphones` set
the crowd, and `--leave PERCENT` has that share of it go out of range halfway
through. `--walk SECONDS` walks past the crowd instead: each device is in range
for that long, at a random time. `--complete` ends the landing once every
device was found, has its version read and its GATT database walked, or after
`--landed` seconds, and the report says how long each share of them took. `--record` keeps btmon's output and reports how long discovery was off,
`--two` gives blue_hydra a second adapter, which listens (`bt_connect_device`),
`--info-scan-rate 45` has devices read again within a short landing,
`--log-level debug` logs every connect, and `--tree DIR` runs another
checkout's blue_hydra. With `-t`, the checkout's own ignored `Gemfile.lock` hides
the image's: if gems are reported missing, use a copy of the tree without it.

By default the VM has CPU to spare and the crowd is about as loud as the air
allows, since more devices mostly collide. For load, `-c 12` gives the VM 12
CPUs, and:

- `--busy 12` keeps them all busy with programs that never sleep;
- `--phones 540 --beacons 540 --laptops 540 --headphones 432 --le-headphones 108
  --airtime 0.0001` has three times the devices send messages short enough to get
  through, up to 2,000 a second. No real site does that.

Read "milliseconds from btmon", "results shed" and "messages dropped" first, and
trust none of it if the host took CPU from the VM or the emulator was late.
`--profile DIRS` (stackprof's `lib` and extension directories, joined with `:`)
profiles from the landing on, into `landing.stackprof`.

## Troubleshooting

### `uses a static random identity address that blue_hydra cannot determine`

LE connects and GATT walks are bound to the adapter's LE identity address so
they always leave from `bt_device`, or `bt_connect_device` if that is set. When the identity is a static random
address (an adapter with no public address, such as many LE-only dongles, or
`force_static_address` set) blue_hydra uses the static address it set itself
when the adapter had none (it logs `set static random address`; without
bluetoothd such an adapter cannot power on otherwise), or reads it from debugfs
(`/sys/kernel/debug/bluetooth/hciN/identity`), or, when this is the only
adapter, asks the kernel through a probe connect. With neither (debugfs not
mounted or not readable, and other adapters present) it stops at startup
rather than connect from the wrong adapter: mount debugfs (in a container,
`--mount type=bind,src=/sys/kernel/debug,dst=/sys/kernel/debug`) or detach
the other adapters.

### `Parser thread "\xC3" on US-ASCII` 

If you encounter an error like `Parser Thread "\xC3" on US-ASCII` it may be due
to an encoding misconfiguration on your system. 

On Debian like systems, this can be resolved by setting locale encodings as follows:

```
sudo locale-gen en_US.UTF-8 
sudo locale-gen en en_US en_US.UTF-8
sudo dpkg-reconfigure locales
export LC_ALL="en_US.UTF-8"
```

This issue and solution brought up by [llazzaro](https://github.com/llazzaro)
[here](https://github.com/pwnieexpress/blue_hydra/issues/65).
