# Parallels backend

Implementation: `scripts/backends/parallels.sh` (prlctl only). Verified on `arx-dev`
(Apple M5 host, ARX-100 / dgx-spark image, Parallels 27).

## Layout

- Bundle: `~/Parallels/<vm>.pvm/`. vTPM state `NVRAM.tnvs`, EFI vars `NVRAM.dat`,
  serial capture `serial.log`, snapshots under `Snapshots/` (each with its own `.tnvs`).
- Disks: flasher = SATA (`hdd1`, `flasher.hdd`); system/target = **NVMe** (`hdd0`,
  `harddisk1.hdd`). The ARX flasher only writes the first NVMe, so the target must be NVMe.
- Boot order: `hdd1 hdd0` to boot the flasher, `hdd0 hdd1` to boot the flashed OS.

## Behaviours worth knowing

- Memory, disks, boot order and network changes need the VM **stopped**. A hung guest needs
  `stop --kill`. `prlctl stop` refuses a suspended VM; `arx-vm stop` resumes it first.
- **Plain disks and snapshots**: a fresh plain disk is one `<name>.hdd/*.hds` file of raw sectors.
  Once a snapshot includes the disk it becomes a base `.hds` plus a delta `.hds`; writing raw
  sectors into either breaks the snapshot. Such a disk also cannot be removed
  (`--device-del … --destroy-image` fails with "in use by the following snapshots"). So raw
  writes (flasher import) always go to a newly added disk; old flasher disks stay until the
  snapshots that reference them are gone.
- New disks get the next free `hddN` and SATA slot; Linux names SATA disks `sda`, `sdb`, … in
  slot order, so with several flasher disks attached the booted one is not necessarily `sda`.
- **Network**: Shared mode NATs through the host and inherits the host VPN (utun) routes;
  bridged does not. Shared VMs get `10.211.55.x`.
- **IP**: `/Library/Preferences/Parallels/parallels_dhcp_leases`, line format
  `IP="<timestamp>,<lease>,<mac>,<client-id>"`. Several leases can exist for one MAC (flasher vs
  flashed OS); `arx-vm ip` picks the newest that answers ping.
- **DMI serial** (becomes the ARX `vendor_sn`) comes from the VM config, e.g.
  `ARX-PD-WALKER-0001`.
- **Console**: `prlctl send-key-event --scancode <decimal> --event press|release`. Hex strings are
  rejected. Extended keys are `0xE0xx` as one decimal (Down 57424). Keypad codes follow NumLock and
  type digits. `prlctl capture` screenshots whatever VT is in front.
- **Boot diagnostics**: `serial.log` growing = kernel producing output. Frozen after
  `EFI stub: WARNING: Failed to measure data ...` with serial.log flat = earlycon hang
  (see `arx-flow-flash`).
- No Parallels Tools in the guest, so `prlctl exec` never works; do not install them (no kernel
  headers for the Tegra kernel, overlay rootfs, and it would make the VM unlike real hardware).
