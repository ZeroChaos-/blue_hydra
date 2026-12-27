#!/bin/sh
# Run ci/vhci/landing.rb with BlueZ's tools on PATH. For the VM:
#   ci/vhci/run-vm.sh -t "$PWD" -o out/landing <vhci image> <bzImage> /app/ci/vhci/landing.sh [options]
set -eu
export BLUEZ="${BLUEZ:-/opt/bluez}"
export PATH="$BLUEZ/monitor:$BLUEZ/tools:$PATH"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
cd "$(dirname "$0")/../.."
exec bundle exec ruby ci/vhci/landing.rb "$@"
