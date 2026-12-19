#!/bin/sh
# Run the whole spec suite, spec/vhci included, against emulated controllers.
# Runs where /dev/vhci and the Bluetooth sockets work: inside the VM
# (ci/vhci/run-vm.sh) or a host-vhci container on a runner with hci_vhci.
# BlueZ test tools come from $BLUEZ (default /opt/bluez, see
# ci/vhci/build-bluez-tools.sh). Logs, the e2e capture and the device table go
# to $BLUE_HYDRA_VHCI_OUT when it is set. Arguments, if any, go to rspec in
# place of the full ci/run-specs.sh run (e.g. spec/vhci).
set -eu
tree=$(cd "$(dirname "$0")/../.." && pwd)
export BLUEZ="${BLUEZ:-/opt/bluez}"
bluez=$BLUEZ
export PATH="$bluez/monitor:$bluez/tools:$PATH"
# test-runner starts the guest with an empty environment, not the image's
export LANG=C.UTF-8 LC_ALL=C.UTF-8
out=${BLUE_HYDRA_VHCI_OUT:-}

work=$(mktemp -d)
cp -a "$tree/." "$work/bh"
cd "$work/bh"
rm -f blue_hydra.yml blue_hydra.log blue_hydra_chunk.log

save() {
  [ -n "$out" ] || return 0
  cp "$work"/*.log "$work/peers.json" "$out/" 2>/dev/null || true
  cp "$work/bh/blue_hydra.log" "$out/specs_blue_hydra.log" 2>/dev/null || true
}
trap save EXIT

ruby ci/vhci/start.rb "$bluez" "$work/peers.json"
ruby -rjson -e 'puts "bt_device: #{JSON.parse(File.read(ARGV[0]))["scanner"]["device"]}"' \
  "$work/peers.json" > blue_hydra.yml
export BLUE_HYDRA_VHCI="$work/peers.json"
if [ $# -gt 0 ]; then
  bundle exec rspec "$@"
else
  ci/run-specs.sh
fi
