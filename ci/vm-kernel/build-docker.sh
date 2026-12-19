#!/bin/sh
# Build the VM kernel in a container; the result is <output dir>/bzImage.
# Usage: ci/vm-kernel/build-docker.sh <output dir>
# Downloads linux-$(cat ci/vm-kernel/version) from cdn.kernel.org and checks it
# against ci/vm-kernel/sha256, so a version bump needs both files changed (the
# sum is in kernel.org's sha256sums.asc). The kernel does not depend on libc,
# so one bzImage serves every CI image.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
mkdir -p "$out"
# Host networking: the bridge's MTU stalls downloads over a VPN or cellular link.
exec nice docker build --network host --output "type=local,dest=$out" "$here"
