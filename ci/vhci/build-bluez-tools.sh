#!/bin/sh
# Build the BlueZ test tools the vhci tier needs, which distros do not
# install (btvirt and test-runner are noinst; hcitool needs
# --enable-deprecated): btvirt, btmgmt, btgatt-server, test-runner, btmon,
# hcitool.
# Usage: ci/vhci/build-bluez-tools.sh <bluez release tarball> <output dir>
# The tarball is unpacked into <output dir> itself and built in place, so the
# tools end up at <output dir>/tools/test-runner, <output dir>/emulator/btvirt
# and so on.
set -eu
tarball=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
mkdir -p "$2"
cd "$2"
[ -f configure ] || tar -xf "$tarball" --strip-components=1
[ -f Makefile ] || ./configure --enable-testing --enable-tools --enable-deprecated \
  --disable-systemd --disable-cups --disable-obex --disable-manpages --disable-a2dp \
  --disable-avrcp --disable-network --disable-udev --disable-hid --disable-hog \
  --disable-mesh --disable-midi --disable-asha >configure.log 2>&1 \
  || { tail -30 configure.log; exit 1; }
make -j"$(nproc)" emulator/btvirt tools/btmgmt tools/btgatt-server tools/test-runner \
  monitor/btmon tools/hcitool >make.log 2>&1 || { tail -40 make.log; exit 1; }
