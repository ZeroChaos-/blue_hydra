#!/bin/sh
# Guest-side check that a vhci image is complete: BlueZ's emulator comes up
# with two controllers, and Ruby, btmon and hcitool are present.
# Usage: ci/vhci/run-vm.sh <image> <bzImage> /app/ci/vhci/selftest.sh
# btvirt runs at -C 5.2: BlueZ 5.88's default Core 6.2 controllers never finish
# setup on Linux 7.3.
set -eu
T=/opt/bluez
PATH="$T/monitor:$T/tools:$PATH"
export PATH

"$T/emulator/btvirt" -C 5.2 -l2 >/tmp/btvirt.log 2>&1 &
i=0
until "$T/tools/btmgmt" info 2>/dev/null | grep -q 'Index list with 2 items'; do
  i=$((i + 1))
  if [ "$i" -gt 100 ]; then
    echo "FAIL: btmgmt does not list 2 controllers" >&2
    cat /tmp/btvirt.log >&2
    exit 1
  fi
  sleep 0.2
done
echo "controllers: 2"
ruby -v
btmon --version
command -v hcitool
[ -n "${BLUE_HYDRA_VHCI_OUT:-}" ] && echo "out share: $BLUE_HYDRA_VHCI_OUT"
echo "SELFTEST PASS"
