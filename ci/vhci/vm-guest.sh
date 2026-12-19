#!/bin/sh
# Runs inside the VM, started by ci/vhci/run-vm.sh through test-runner.
# Usage: sh /app/ci/vhci/vm-guest.sh <script> [args...]
# Mounts the writable 9p share at /out if run-vm.sh passed one, exports
# BLUE_HYDRA_VHCI_OUT=/out, runs the script and writes its exit status to
# /out/rc.
set -u
if mount -t 9p -o trans=virtio out /out 2>/dev/null; then
  BLUE_HYDRA_VHCI_OUT=/out
  export BLUE_HYDRA_VHCI_OUT
fi
"$@"
rc=$?
if [ -n "${BLUE_HYDRA_VHCI_OUT:-}" ]; then
  echo "$rc" > /out/rc
  sync
fi
exit "$rc"
