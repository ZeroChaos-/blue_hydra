#!/bin/sh
# Build the BlueZ test tools the vhci tier needs, which distros do not
# install (btvirt and test-runner are noinst; hcitool needs
# --enable-deprecated): btvirt, btmgmt, btgatt-server, test-runner, btmon,
# hcitool.
# Usage: ci/vhci/build-bluez-tools.sh <bluez release tarball> <output dir>
set -eu
tarball=$1
out=$2
mkdir -p "$out"
cd "$out"
src=$(basename "$tarball" .tar.xz)
[ -d "$src" ] || tar xf "$tarball"
cd "$src"
[ -f Makefile ] || ./configure --enable-testing --enable-tools --enable-deprecated \
  --disable-systemd --disable-cups --disable-obex --disable-manpages --disable-a2dp \
  --disable-avrcp --disable-network --disable-udev --disable-hid --disable-hog \
  --disable-mesh --disable-midi --disable-asha >configure.log 2>&1 \
  || { tail -30 configure.log; exit 1; }
make -j"$(nproc)" emulator/btvirt tools/btmgmt tools/btgatt-server tools/test-runner \
  monitor/btmon tools/hcitool >make.log 2>&1 || { tail -40 make.log; exit 1; }
