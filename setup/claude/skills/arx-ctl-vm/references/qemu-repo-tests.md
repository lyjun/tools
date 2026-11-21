# Running the repo's QEMU tests on a KVM host

`arx-os-installer/test/qemu/` boots and flashes ARX images under QEMU. This is separate from the
`arx-vm` QEMU backend ([qemu.md](qemu.md)); host preparation is in [qemu-host.md](qemu-host.md).

## Contents

- [Build and run](#build-and-run)
- [Debugging a failing or flaky test](#debugging-a-failing-or-flaky-test)
- [Running on more lab hosts (then restoring them)](#running-on-more-lab-hosts-then-restoring-them)

## Build and run

Build on the Mac devcontainer, run on the host (every host tool the tests need is already on
ARX OS):

1. Bundle: `make rootfs-arx-os ARCH=arm64 && make bundle-dgx-spark` (inject
   `ARDGE_GITHUB_PAT` via `--remote-env`). `make bundle-dgx-spark` alone reuses the cached
   rootfs under `/var/tmp/arx-os-installer`, so rootfs changes need `rootfs-arx-os` first.
2. Test binary: `go test -c -tags=qemu -o dist/qemu.test ./test/qemu` (linux/arm64); no
   repo-relative paths at runtime.
3. `scp` both to `/var/lib/longhorn/arx-qemu/`, then as root:
   `TMPDIR=.../tmp BUNDLE=.../bundle-dgx-spark.tar.zst ./qemu.test -test.v -test.run '<regex>'`.
   The tests auto-pick `accel=kvm cpu=host`; firmware is `/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd`.
   On x86_64 the default `/usr/share/OVMF/OVMF_CODE.fd` does not exist on Ubuntu 24.04 (only the
   4M builds): pass `ARX_QEMU_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
   ARX_QEMU_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd`, or every test SKIPs (and the run still says PASS).
   Add `ARX_QEMU_SERIAL_DIR=<dir>` to keep the guest serial logs for debugging.
4. Read a file out of an image partition with `debugfs -R "dump /<path> out" <part>.img`, not a
   loop mount: a loop device carrying ARX labels triggers the label collision
   ([qemu-host.md](qemu-host.md#label-collision-the-host-loses-mounts)).
5. Before trusting a run, check the bundle carries the code under test: compare `sha256sum` of
   the changed files in the repo with `debugfs -R "cat <path>" partitions/rootfs.img | sha256sum`
   (extract `partitions/rootfs.img` from the bundle with `tar -I zstd`). A build started before
   the last edit ships the old file. Rebuild everything only when rootfs files changed; a
   test-only change needs just a new test binary.
6. Run root commands this way: wait until `POST http://<ip>/api/v1/auth/verify`
   answers 4xx quickly, then `printf '%s\n' "$PW" | ssh … "sudo -S -p '' bash /tmp/script.sh"`
   with the script copied first. The webhook is down right after a boot (and, seen on .130,
   when core restarts); a password piped then is spent on a failed attempt.

The Tegra `earlycon=uart,mmio32,0x16A00000` hang also hits QEMU `virt`; the repo tests rewrite it
to `earlycon=pl011,0x09000000` in KERNEL-A's grub.cfg (`adaptEarlyconForQEMU`).

## Debugging a failing or flaky test

A test boots several times; serial logs and the guest journal are what is left of a boot.

- `ARX_QEMU_SERIAL_DIR=<dir>`: every boot's log is kept as `<test>.boot<N>.serial.log`, N the
  next free number, so `-test.count` runs and reruns into the same directory never overwrite
  the boot that failed.
- `ARX_QEMU_DEBUG=1`: adds `systemd.journald.forward_to_console=1` to both slots' kernel lines,
  so unit output (not only `Starting`/`Finished`) reaches the serial log; a failing
  `TestQEMU_AptChangesRestored` also logs the guest journal from VAR-DATA (`journalctl -D`).
- A boot that ends without `reboot: Power down` in its serial log was killed after the 2 min
  power-off timeout: `grep -L "reboot: Power down" <dir>/*.serial.log` lists them.
- For an intermittent failure, loop one test with a serial dir per run and delete the logs of the
  runs that pass (`until [ "$(date +%H%M)" -ge <end> ]`).
- Test output piped through `grep` to a file only shows up when the run ends; for progress, list
  the serial directory or `pgrep -af qemu-system` on the host instead.
- A unit the test plants that runs at boot must order itself after
  `arx-mark-boot-success.service`: a power-off before it leaves `boot_attempts` counting up, and
  after three such boots GRUB marks slot A bad and fails over to slot B.

## Running on more lab hosts (then restoring them)

Candidates: arm64 on .100 .120 .130 .140 .150 .170 .180, x86 on .210 .220 (.160 runs the older
OS 0.5.2; leave it out unless the user says otherwise). Ask the user which hosts; check
cross-session peers (`ListAgents`) for someone else's tests on a host.

1. Probe read-only: `uname -m`, ARX version, load, free memory, `/dev/kvm`, `who`, free space on
   `/var/lib/longhorn`.
2. Record the package list, install, record what apt added:
   `dpkg-query -W -f='${Package}\n' | sort > pkgs.before`; `apt-get update`; install
   `qemu-system-arm qemu-efi-aarch64 qemu-utils ipxe-qemu` (arm64) or
   `qemu-system-x86 ovmf qemu-utils ipxe-qemu` (x86) with `--no-install-recommends`;
   `comm -13 pkgs.before pkgs.after > installed.list` (22 packages on 0.6.3 arm64).
3. Work dir `/var/lib/longhorn/arx-qemu-<task>/`; copy bundle and test binary; run.
4. Restore: copy the serial logs out first if they matter, then `apt-get purge $(cat
   installed.list)`, check `comm -3 pkgs.before <now>` is empty, `rm -rf` the work dir, remount
   `/boot` `/boot/efi` `/var/lib/system-data` if a loop attach unmounted them.

Do not interrupt `apt-get install` once started (killing the ssh does not stop it, and a kill
mid-unpack leaves dpkg half-configured): let it finish, then purge. On a device without the
apt restore change in the test harness, a purge is the only way back: the packages' dpkg state and `/etc` changes
outlive the reboot that wipes their files.
