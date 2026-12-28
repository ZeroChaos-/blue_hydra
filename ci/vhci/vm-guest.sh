#!/bin/sh
# Runs inside the VM, started by ci/vhci/run-vm.sh through test-runner.
# Usage: sh /app/ci/vhci/vm-guest.sh <cores> <script> [args...]
# Mounts the writable 9p share at /out if run-vm.sh passed one, exports
# BLUE_HYDRA_VHCI_OUT=/out, runs the script and writes its exit status to
# /out/rc. Fails without running it if the VM has not got <cores> CPUs.
set -u
cores=$1; shift
if mount -t 9p -o trans=virtio out /out; then
  BLUE_HYDRA_VHCI_OUT=/out
  export BLUE_HYDRA_VHCI_OUT
fi
if [ "$(nproc)" -eq "$cores" ]; then
  "$@"
  rc=$?
else
  echo "vm-guest.sh: the VM has $(nproc) CPUs instead of $cores, see ci/vhci/qemu.sh" >&2
  rc=1
fi
if [ -n "${BLUE_HYDRA_VHCI_OUT:-}" ]; then
  echo "$rc" > /out/rc
  sync
fi
exit "$rc"
