#!/bin/sh
# Run ci/vhci/late_cancel.rb against emulated controllers, inside the VM:
#   ci/vhci/run-vm.sh -t . -o OUT <image> <bzImage> /app/ci/vhci/late-cancel.sh [ROUNDS [SCENARIO...]]
# Leaves late_cancel.snoop, every controller's HCI and mgmt traffic, and dmesg.txt in OUT.
set -eu
tree=$(cd "$(dirname "$0")/../.." && pwd)
export BLUEZ="${BLUEZ:-/opt/bluez}"
export PATH="$BLUEZ/monitor:$BLUEZ/tools:$PATH" LANG=C.UTF-8 LC_ALL=C.UTF-8
out=${BLUE_HYDRA_VHCI_OUT:-$(mktemp -d)}
work=$(mktemp -d)
cp -a "$tree/." "$work/bh"
cd "$work/bh"
btmon -w "$work/late_cancel.snoop" >/dev/null 2>&1 &
btmon=$!
ruby ci/vhci/start.rb "$BLUEZ" "$work/peers.json" >/dev/null
rc=0
bundle exec ruby ci/vhci/late_cancel.rb "$work/peers.json" "$@" > "$out/late_cancel.txt" 2>&1 || rc=$?
cat "$out/late_cancel.txt"
kill "$btmon"; wait "$btmon" || true
cp "$work/late_cancel.snoop" "$out/"
dmesg > "$out/dmesg.txt" || true
exit $rc
