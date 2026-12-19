# btmon_vhci_e2e.log

Replay fixture for `spec/vhci_capture_replay_spec.rb`: btmon output from
`bin/blue_hydra` running against the emulated controllers of the vhci tier,
replayed through the shipped `BtmonHandler`, `Chunker` and `Parser` on every
distro. It is current btmon's rendering of every kind of peer the tier
emulates: LE public with a GATT server, iBeacon, resolvable private address,
extended advertising with the name in the scan response, a classic phone and a
dual-mode device, with the info scan of both classic peers.

Every address and name in it belongs to an emulated controller
(`00:AA:01:<index>:<id>`, the random addresses those controllers generated, and
the `bh-vhci-*` names from `ci/vhci/peers.rb`), so unlike the device captures
nothing was rewritten. Do not reformat it.

## Source

- `spec/vhci/e2e_spec.rb` in the VM (`ci/vhci/run-vm.sh`, ubuntu 26.04 image),
  2026-12-19: Linux 7.3.9, BlueZ 5.88 (btvirt `-C 5.2`, btmon, hcitool),
  scanner hci0 with the six peers of `ci/vhci/peers.rb` on hci1 to hci6.
  Config: `log_level: debug`, `info_scan_rate: 45`, `btmon_rawlog: true`;
  btmon run by blue_hydra as `btmon --columns 170 -T -i hci0`.
- Cut with `ruby ci/vhci/cut-fixture.rb btmon_vhci_e2e.log.gz 02:38:27.000000
  spec/fixtures/btmon_vhci_e2e.log`: from the start of the capture to the end of
  the second classic info scan (02:37:47.9 to 02:38:27.0), on frame boundaries.
- 6,981 lines, 369,641 bytes, LF line endings,
  sha256 `1d9e90e338ff078f43d8d41f3c3ad83766e7118f670eb7492cd9ad9c79a172a1`.

## Expected replay

211 messages survive the handler and make 208 chunks, one device each, with
every chunker counter at 0 (no handle-only events: current btmon resolves the
handles itself).
