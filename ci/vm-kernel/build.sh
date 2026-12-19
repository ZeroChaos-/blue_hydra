#!/bin/sh
# Build the VM kernel the vhci tier boots: x86_64_defconfig plus the BlueZ
# test-runner fragment in ci/vm-kernel/config (Bluetooth, hci_vhci, virtio,
# 9p, all built in, so test-runner boots it with no modules or initramfs).
# Usage: ci/vm-kernel/build.sh <linux tarball> <output dir>
# The output dir receives bzImage. Run inside an image with a kernel
# toolchain (gcc, make, flex, bison, bc, libelf, libssl).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$2
mkdir -p "$out/src"
out=$(cd "$out" && pwd)
tarball=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
version=$(cat "$here/version")
cd "$out/src"
[ -d "linux-$version" ] || tar xf "$tarball"
cd "linux-$version"
make -s x86_64_defconfig
scripts/kconfig/merge_config.sh -m .config "$here/config" >/dev/null
make -s olddefconfig
for o in BT BT_HCIVHCI 9P_FS NET_9P_VIRTIO VIRTIO_CONSOLE DEVTMPFS DEBUG_FS; do
  grep -q "^CONFIG_$o=y" .config || { echo "missing CONFIG_$o" >&2; exit 1; }
done
make -s -j"$(nproc)" bzImage
cp arch/x86/boot/bzImage "$out/bzImage"
