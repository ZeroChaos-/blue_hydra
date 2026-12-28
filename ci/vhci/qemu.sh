#!/bin/sh
# qemu for BlueZ's test-runner. test-runner boots the kernel with ACPI off, and
# a kernel without ACPI finds one CPU however many -smp gives it.
n=$#
while [ "$n" -gt 0 ]; do
  arg=$1; shift; n=$((n - 1))
  case $arg in
    *acpi=off*) arg=$(printf %s "$arg" | sed 's/acpi=off pci=noacpi noapic//') ;;
  esac
  set -- "$@" "$arg"
done
exec /usr/bin/qemu-system-x86_64 "$@"
