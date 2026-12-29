#!/bin/sh
# Run tools/power-cycle on an emulated controller of its own, inside the VM:
#   ci/vhci/run-vm.sh -c 1 -t . <image> <bzImage> /app/ci/vhci/power-cycle.sh [-n CYCLES] [-d MAX_DELAY_US] [-b] [-m]
# A false answer also needs a driver that takes a while to close: with
# hci_vhci's own close none was seen in 42,000 cycles, with usleep_range(1000,
# 1100) added to vhci_close_dev and -b about 1 in 40. The VM needs to have one
# CPU for that: with four, none was seen in 8,000 cycles.
set -eu
tree=$(cd "$(dirname "$0")/../.." && pwd)
"${BLUEZ:-/opt/bluez}/emulator/btvirt" -l1 >/dev/null 2>&1 &
btvirt=$!
trap 'kill $btvirt' EXIT
i=0
while [ ! -e /sys/class/bluetooth/hci0 ] && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
sleep 1
work=$(mktemp -d)
cp -a "$tree/." "$work"
cd "$work"
export PATH="${BLUEZ:-/opt/bluez}/monitor:$PATH"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
bundle exec ruby tools/power-cycle "$@" 0
