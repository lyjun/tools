# QEMU KVM host: choosing, probing, preparing

The QEMU backend runs the VM on a **remote ARX device** used as KVM host. This page covers the
host itself; the VM workflow is in [qemu.md](qemu.md), the repo's QEMU tests in
[qemu-repo-tests.md](qemu-repo-tests.md).

The host is **not fixed**: always ask the user which device to use (`ARX_QEMU_HOST`,
`ardge@<ip>`) before touching one. The lab has many ARX devices (192.168.6.100–220, step 10),
and each is someone's working machine. KVM only runs a guest of the host's own arch: ARX-100
(aarch64) hosts the dgx-spark bundle, ARX-200 (x86_64) the generic-amd64 bundle. `arx-vm` picks
the matching platform and QEMU binary from the host's `uname -m` when `ARX_QEMU_PLATFORM` is unset
([qemu.md §8.3](qemu.md#83-arch-自動選擇amd64--arm64)).

## Contents

- [0. Install the SSH key first](#0-install-the-ssh-key-first)
- [1. Probe first](#1-probe-first-read-only-before-anything-else)
- [2. Prepare](#2-prepare-only-after-the-user-agrees)
- [Known hosts](#known-hosts)
- [Label collision](#label-collision-the-host-loses-mounts)

## 0. Install the SSH key first

`arx-vm` logs in with a key only (`ssh -o BatchMode=yes`); it never offers a password to sshd.
Before anything else on a host that has no key yet, run `ssh-copy-id` with the password the
user gives: one password attempt per host (Fail2Ban, see `arx-login-one-attempt`), and every
later command uses the key, so a mistyped password can never be retried by accident.

```
SSHPASS='<password>' sshpass -e ssh-copy-id -i ~/.ssh/id_ed25519.pub \
  -o PubkeyAuthentication=no -o PreferredAuthentications=password \
  -o NumberOfPasswordPrompts=1 -o StrictHostKeyChecking=accept-new ardge@<ip>
ssh -o BatchMode=yes ardge@<ip> hostname   # confirms key login
```

The key lives in the owner's home on VAR-DATA, so it survives reboots and OS upgrades but not a
factory reset or a reflash; re-run this step then. It does not give passwordless sudo: without
the sudoers step below, `arx-vm` pipes `ARX_QEMU_SUDO_PW` to `sudo -S` once per command.

## 1. Probe first (read-only, before anything else)

Every session, before using or preparing a host, probe it and show the result to the user.
Hosts get reflashed (wiping packages, sudoers, work dirs, the SSH key) and are shared, so never
assume the state from an earlier session.

```
hostname; uname -m; . /etc/arx-release; echo "$PRETTY_NAME"; uptime
nproc; grep -m1 'model name' /proc/cpuinfo; grep -cwE 'vmx|svm' /proc/cpuinfo; free -g | sed -n 2p
ls -l /dev/kvm; lsmod | grep '^kvm'; id; sudo -n true
df -h / /var /var/lib/longhorn /tmp
for c in qemu-system-x86_64 qemu-system-aarch64 swtpm qemu-img; do command -v $c || echo "$c: none"; done
ps -eo pid,user,etime,args | grep -E '[q]emu-system|[s]wtpm'
ss -ltn | grep -E ':(2222|59502|18080|18443|5905|18999) '
curl -sk -o /dev/null -w '%{http_code}\n' --max-time 5 https://registry.ardge.me/v2/
curl -s -o /dev/null -w '%{http_code}\n' --max-time 15 https://app.cloud.dev.ardge.me/
```

Report: arch (decides which bundle it can run), KVM, load (someone using it?), free space on
`/var` and `/var/lib/longhorn` (separate partitions, or one RAID `md` device), missing tools,
running qemu/swtpm (someone else's test, or a VM with the same TPM identity), busy ports,
sudo/`kvm` state, registry and dev-cloud reachability. Preparing changes `/etc` and system
packages: ask before doing it.

## 2. Prepare (only after the user agrees)

SSH key, optionally NOPASSWD sudo (`/etc/sudoers.d/90-ardge-nopasswd`, check with
`visudo -cf`), `kvm` group, packages, work dir. Record which host was prepared in the reply.

| Arch | Packages |
|------|----------|
| aarch64 (ARX-100) | `qemu-system-arm qemu-system-data qemu-efi-aarch64 qemu-utils ipxe-qemu swtpm swtpm-tools` (as installed on .120 with `--no-install-recommends`, 25 packages on ARX 1.0.1: QEMU 8.2.2, swtpm 0.7.3, AAVMF incl. `AAVMF_CODE.no-secboot.fd`; without `qemu-system-data` QEMU exits at once) |
| x86_64 (ARX-200) | `qemu-system-x86 qemu-system-data ovmf qemu-utils swtpm swtpm-tools exfatprogs gdisk` (as installed on .220 with `--no-install-recommends`: QEMU 8.2.2, swtpm 0.7.3, OVMF `*_4M`) |

Work dir: under `/var` or `/var/lib/longhorn`, whichever has room. `/var` is shared with kubelet
and containerd; keep more than ~10% of it free or kubelet starts disk-pressure eviction.

| Item | Where | Survives reboot / OS upgrade / factory reset |
|------|-------|----------------------------------------------|
| sudoers, `kvm` group | `/etc` (ETC-DATA) | yes / yes / no |
| QEMU packages | `/usr` (OVERLAY) | **no** — `clear-overlay-init` wipes it every boot |
| Work dir | `/var/...` or `/var/lib/longhorn/...` | yes / yes / no |
| swtpm state in `/tmp/arx-qemu-enrol` | `/tmp` | **no** — restore it with `arx-vm tpm-restore --yes` |

After a reboot, reinstall the whole set the original install pulled in, dependencies included:
`/var/lib/dpkg` is on VAR-DATA and still lists every package as installed while their files are
gone, so `--reinstall` of the named packages alone leaves their dependencies (libslirp0,
libfdt1, qemu-system-data, ...) missing and QEMU dies at start (a `<defunct>` qemu, empty serial
log). Seen on .140; reinstalling the full set fixed it. Run QEMU by hand to see
the real error if it recurs. Take the list from apt's own history:

```
P=$(grep -A4 'Commandline: apt-get install.*qemu' /var/log/apt/history.log | grep '^Install:' \
  | sed 's/^Install: //; s/([^)]*)//g' | tr ',' '\n' | sed 's/:.*//; s/ //g' | sort -u)
sudo apt-get install -y -q --reinstall $P
```

Do not use `dpkg -V` to find broken packages: the image build itself strips files from most
packages, so it lists hundreds of them.

`ipxe-qemu` is only a Recommends of `qemu-system-arm`, but without it the default NIC fails with
`failed to find romfile "efi-virtio.rom"` and QEMU exits at once (the repo tests discard QEMU's
stderr, so it shows up only as an empty serial log and a marker timeout).

Ubuntu's swtpm AppArmor profile only lets swtpm write under `/tmp/**` and the libvirt dirs, so
the TPM state dir is `/tmp/arx-qemu-enrol` (elsewhere swtpm dies with `Could not open UnixIO
socket: Permission denied`).

## Known hosts

| Host | Arch | Work dir | Notes |
|------|------|----------|-------|
| `192.168.6.140` (`chrislee`, ARX-100 0.6.3) | aarch64, 20 cores, 121 GB | `/var/lib/longhorn/arx-qemu/` | dgx-spark bundle; after a reboot the packages had to be reinstalled from history |
| `192.168.6.220` (`ardge-x86-1`, ARX-200) | x86_64, EPYC 48 threads, 125 GB | `/var/lib/arx-qemu/<vm>/` | `/var` is a 1.8 TB RAID (`md127`). Used for the QEMU workflow in [qemu.md](qemu.md); ext4, no reflink. `/var/lib/arx-qemu` also holds **other people's** files (`qemu.test`, `serial/`, `tmp/`, `test-production.log`): never touch them |

The other lab devices (read-only survey; none prepared for QEMU). All are someone's
working machine: probe and ask before preparing one. The SSH key is installed on them.

| Host | Hostname | Model / OS | Notes |
|------|----------|------------|-------|
| `192.168.6.100` | `yi-test-init` | ARX-100 0.6.3 | |
| `192.168.6.110` | `ericfan-testing-110` | ARX-100 0.6.3 | |
| `192.168.6.120` | `keljamie` | ARX-100 **1.0.1** (GB10) | k3s node running a k8s-managed vLLM (about 68 GB available of 121 GB: VM ≤ 24–32G, SMP ≤ 10). Big.LITTLE: X925 cpu 5-9,15-19, A725 0-4,10-14. Work dir `/var/lib/longhorn/arx-qemu/<vm>` (2026-11-18 v1.1.0 run, `arx-v110`; rebuilt 2026-11-19 with 24G/8 vCPU, when the vLLM was gone and 103 GB was free) |
| `192.168.6.130` | `seanlin` | ARX-100 0.6.3 | |
| `192.168.6.150` | `ryderhu-150` | ARX-100 0.6.3 | |
| `192.168.6.160` | `snow-dgx` | ARX-100 **0.5.2** | older OS |
| `192.168.6.170` | `ryderhu-170` | ARX-100 0.6.3 | |
| `192.168.6.180` | `ryderhu-180` | ARX-100 0.6.3 | one earlier password login failed (cause unknown); key installed since |
| `192.168.6.190` | `fe190` | ARX-100 0.6.3 | |
| `192.168.6.200` | — | — | unreachable (SSH timed out); no key |
| `192.168.6.210` | `arx-210` | ARX-200 0.6.3 | x86_64 |

These hosts have key login but no NOPASSWD sudoers: `arx-vm` feeds `ARX_QEMU_SUDO_PW` to
`sudo -S` (first stdin line, then `sudo -n bash -s` for the script). The host's sudo checks the
password through its own core webhook, so `arx-vm` first requires `POST http://<host>/api/v1/auth/verify`
to answer 400 three times, and a rejected sudo leaves a mark that blocks any retry.

## Label collision (the host loses mounts)

The host is an ARX device whose fstab mounts by label (`LABEL=KERNEL-A|B /boot`,
`LABEL=EFI /boot/efi`, `LABEL=SYSTEM-DATA …`). An assembled ARX image attached as a loop device
carries the same labels, so udev repoints `/dev/disk/by-label/*` at the loop; when the loop is
detached systemd sees the device vanish and **unmounts the host's `/boot`, `/boot/efi` or
`/var/lib/system-data`**. Seen on .140. After every run that attaches an image
(the repo tests; `qemu-device.sh install` stages the media through a loop), check and remount:

```
for p in /boot /boot/efi /var/lib/system-data; do mountpoint -q $p || echo "$p NOT MOUNTED"; done
sudo systemctl start boot.mount boot-efi.mount 'var-lib-system\x2ddata.mount'
```

Tell the user when it happened; it is their device. Do not put anything on `/` (16 GB overlay,
cleared on boot). This is a live ARX device (k3s, Longhorn): keep the work inside `arx-qemu/`.
