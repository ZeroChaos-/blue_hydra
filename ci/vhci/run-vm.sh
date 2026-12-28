#!/bin/sh
# Boot the vhci test VM and run a guest script in it.
# Usage: ci/vhci/run-vm.sh [-t tree] [-o outdir] [-c cores] <image> <bzImage> <guest script> [args...]
#   image:        a vhci image (docker build --target vhci): Ruby, the gems,
#                 qemu-system-x86_64, BlueZ's tools in /opt/bluez, the repo in /app
#   bzImage:      built by ci/vm-kernel/build-docker.sh
#   guest script: path inside the guest, e.g. /app/ci/vhci/run.sh
#   -t tree:      mount this checkout read-only at /app over the image's copy
#   -o outdir:    writable share for results, /out in the guest (a temporary
#                 directory, removed afterwards, if not given)
#   -c cores:     CPUs of the VM, 4 if not given
# Exits with the guest script's status, which ci/vhci/vm-guest.sh leaves in
# <outdir>/rc; a VM that never got that far exits 1. Guest arguments must not
# contain spaces or quotes: test-runner joins them into one kernel command line
# string.
# BlueZ's test-runner boots the kernel with the container's root over 9p.
# Only /dev/kvm is passed in. --init keeps test-runner off PID 1 (as PID 1 it
# behaves as the guest), and test-runner runs from /opt/bluez because it
# mis-parses a very short working directory.
set -eu
tree=
out=
cores=4
while getopts t:o:c: opt; do
  case $opt in
    t) tree=$OPTARG ;;
    o) out=$OPTARG ;;
    c) cores=$OPTARG ;;
    *) sed -n '2,3p' "$0" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -lt 3 ]; then
  sed -n '2,3p' "$0" >&2
  exit 2
fi
image=$1; kernel=$2; shift 2

if [ -z "$out" ]; then
  out=$(mktemp -d)
  trap 'rm -rf "$out"' EXIT
fi
mkdir -p "$out"
out=$(cd "$out" && pwd)
kernel=$(cd "$(dirname "$kernel")" && pwd)/$(basename "$kernel")
rm -f "$out/rc"

set -- -v "$out":/out "$image" /opt/bluez/tools/test-runner -o -m -o 2048M -o -smp -o "$cores" \
  -o -fsdev -o local,id=out,path=/out,security_model=none \
  -o -device -o virtio-9p-pci,fsdev=out,mount_tag=out \
  -q /app/ci/vhci/qemu.sh -k /k/bzImage -- sh /app/ci/vhci/vm-guest.sh "$cores" "$@"
if [ -n "$tree" ]; then
  tree=$(cd "$tree" && pwd)
  set -- -v "$tree":/app:ro "$@"
fi

nice docker run --rm --init -w /opt/bluez --device /dev/kvm \
  -u "$(id -u):$(id -g)" --group-add "$(stat -c %g /dev/kvm)" \
  -v "$kernel":/k/bzImage:ro "$@" || true

if [ ! -f "$out/rc" ]; then
  echo "run-vm.sh: the guest left no exit status in $out/rc" >&2
  exit 1
fi
rc=$(cat "$out/rc")
exit "$rc"
