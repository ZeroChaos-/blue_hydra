#!/bin/sh
# Boot the vhci test VM and run a guest script in it.
# Usage: ci/vhci/run-vm.sh <image> <bzImage> <bluez build dir> <tree> <guest script>
#   image:       a CI image with Ruby, the gems and qemu-system-x86_64
#   bzImage:     built by ci/vm-kernel/build.sh
#   bluez build: the source dir ci/vhci/build-bluez-tools.sh built in
#   tree:        the blue_hydra checkout to test, mounted read-only at /src
#   guest script: path inside the guest, e.g. /src/ci/vhci/smoke.sh
# BlueZ's test-runner boots the kernel with the container's root over 9p.
# Only /dev/kvm is passed in. --init keeps test-runner off PID 1 (as PID 1 it
# behaves as the guest), and the BlueZ tree sits at /opt/bluez because
# test-runner mis-parses a very short working directory.
set -eu
image=$1; kernel=$2; bluez=$3; tree=$4; script=$5
exec nice docker run --rm --init -w /opt/bluez --device /dev/kvm \
  -v "$bluez":/opt/bluez:ro -v "$kernel":/k/bzImage:ro -v "$tree":/src:ro \
  "$image" /opt/bluez/tools/test-runner -o -m -o 2048M -o -smp -o 4 \
  -q /usr/bin/qemu-system-x86_64 -k /k/bzImage -- "$script"
