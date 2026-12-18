#!/bin/sh
# Guest side of the probe and multi-controller smoke check, run by ci/vhci/run-vm.sh inside
# the test-runner VM. Three btvirt controllers: hci0 is ours, hci1 an LE peer,
# hci2 a classic peer. Drives blue_hydra's own LeConnect and L2Ping from the
# tree mounted at /src, bound to hci0, and prints PASS/FAIL per check.
#
# btvirt runs at -C 5.2: BlueZ 5.88's default Core 6.2 controllers never
# finish setup on Linux 7.3, which rejects their LE Read Connection Interval
# reply length.
set -u
T=/opt/bluez
export PATH="$T/monitor:$T/tools:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
B=$T/tools/btmgmt
q() { "$B" --index "$@" >/dev/null 2>&1; }

"$T/emulator/btvirt" -C 5.2 -l3 >/tmp/btvirt.log 2>&1 &
i=0
while ! "$B" info 2>/dev/null | grep -q 'Index list with 3 items' && [ $i -lt 100 ]; do
  sleep 0.2; i=$((i + 1))
done
addr() { "$B" --index "$1" info 2>/dev/null | sed -n 's/.*addr \([0-9A-F:]*\).*/\1/p' | head -n 1; }

q 1 power off; q 1 le on; q 1 bredr off; q 1 connectable on; q 1 power on
"$B" --index 1 add-adv -c -g 1 >/dev/null 2>&1
q 2 power off; q 2 le off; q 2 connectable on; q 2 power on; q 2 discov yes

mkdir -p /tmp/bh && cp -a /src/. /tmp/bh/ && cd /tmp/bh || exit 1
printf 'bt_device: hci0\nlog_level: debug\n' > blue_hydra.yml
LE=$(addr 1) CL=$(addr 2) OURS=$(addr 0) ruby /tmp/bh/ci/vhci/smoke.rb; rc=$?
grep -iE "le_connect|l2ping" blue_hydra.log | tail -8
exit $rc
