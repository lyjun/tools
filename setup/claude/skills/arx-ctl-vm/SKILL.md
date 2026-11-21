---
name: arx-ctl-vm
description: >
  Hypervisor-agnostic control of the ARX OS test VM through one command, `arx-vm`, with pluggable
  backends: Parallels (local arx-dev) and QEMU/KVM on a remote ARX device (`<host>`, from the
  lab host list). Power, snapshots with checkpoint naming (Parallels native; QEMU offline file
  copies with restore and a post-restore checkpoint), vTPM/EK preservation, backup and swtpm
  restore, NVMe/boot order/network/memory, finding the VM address, the console primitives
  (type/line/key/vt/cap; serial FIFO on QEMU), and on QEMU install+flash, manager-API init with
  the registry proxy, in-guest jobs over the serial console, upgrade-verification jobs (watcher,
  flux/pulls/db/baseline checks), test users, Fail2Ban off and guest SSH keys. Use when the user
  wants to "打 snapshot", "拍快照", "回到初始化完的狀態", "還原 VM", "restore VM", "刪 snapshot",
  "備份 vTPM", "調 VM 記憶體", "改開機順序", "VM IP 是多少", "切 Shared 網路", "在遠端主機開 QEMU VM",
  "重刷 VM", "初始化 VM", "用 serial 進 VM 跑指令", "試升驗證", "關 Fail2Ban", or when an arx-flow-* /
  arx-ctl-* skill needs the VM (on either backend).
---

# ARX test VM control (`arx-vm`)

The single entry point for everything done to the VM from the host. Flow skills call only
`arx-vm`, never `prlctl` / `virsh` directly, so they work on any backend.

```
arx-vm = ~/.claude/skills/arx-ctl-vm/scripts/arx-vm
ARX_VM_BACKEND=parallels|qemu   (default parallels)
ARX_VM=<vm name>                (default arx-dev)
```

| Group | Commands |
|-------|----------|
| Power | `start` · `stop [--kill]` (resumes a suspended VM first) · `status` · `info` |
| Snapshots | `snapshot <name> [desc]` · `snapshots` · `restore <id>` · `snapshot-delete <id>` (both backends; QEMU adds `snapshot … --state "<…>"`, `restore … [--no-wait]`) |
| Hardware (VM stopped) | `bootorder "<dev> <dev>"` · `add-nvme [sizeMB]` · `net-shared` · `memsize <MB>` (QEMU: only `add-nvme`, and with the VM **running** — it hot-plugs a sparse NVMe into an empty root port; `del-nvme` unplugs it; see references/qemu.md §8.2) |
| Network | `ip` (current reachable address; QEMU: host on line 1, then forwarded ports) |
| vTPM | `tpm-backup <dir>` (VM stopped) · QEMU: `tpm-check` · `tpm-restore --yes` |
| Console | `type [--char] "<text>"` · `line [--char] "<cmd>"` · `key <name\|char>...` · `vt <N>` · `cap <file.png>` (QEMU: `key`/`type`/`line` go to the serial console and `cap <file.txt\|->` reads it; `vt <N>`, `cap <file.png>`/`screen <file.png>`, `tty-key`, `tty-type`, `tty-login [N]` drive the VGA console tty1..tty6 through a dedicated HMP socket — see references/qemu.md §8.1) |
| QEMU only | `install --manifest <ver> [--force]` · `init status\|progress\|deploy --yes` · `run-job [<script> [wait]]` · `wait-ready` · `checkpoint [<snapshot>] [--user <n>]` · `purge-media --yes` |
| QEMU verification | `upgrade-watch start\|stop\|summary [--tag <t>]` · `check baseline\|flux\|pulls\|db\|otel\|checkpoint [--since <t>] [--user <n>]` |
| QEMU web / access | `web-login` · `test-user create <n> --yes` · `test-user get <n>` · `fail2ban get\|off --yes` · `guest-ssh-key [<pub>]` · `guest-ssh <cmd>` · `guest-sudo-nopasswd --yes` (option, only if the user approves) |

Named keys: enter backspace tab esc space up down left right pageup pagedown home end insert
delete f1..f12. `key` also takes a single literal character (`key q`). Uppercase and shell
symbols (`$ ! @ …`) are typed with Shift automatically. Always `cap` and read the image before
and after sending keys; never act blind.

**Typing modes.** `type`/`line` send the whole string in **one** `prlctl send-key-event -j`
call (batch, the default) — verified char-for-char and ~6× faster. `--char` (or
`ARX_VM_TYPE_MODE=char`) sends one key per call; slower and slightly more drop-prone, kept for
special cases. `ARX_VM_KEY_MS` (default 20) tunes the per-key delay — raise it for a slow
foreground (a login getty, GRUB editline) if keys drop. Verify important input by typing into a
visible field, `cap`, then backspace; or write to a file and compare `md5` on screen vs the host.

## Backends

| Backend | Status | Details |
|---------|--------|---------|
| `parallels` | verified on arx-dev | [references/parallels.md](references/parallels.md) |
| `qemu` | implemented for a remote KVM host of either arch: the arch (QEMU binary, platform, boot-stage devices) is picked automatically from `ARX_QEMU_PLATFORM` or the host's `uname -m` ([qemu.md §8.3](references/qemu.md#83-arch-自動選擇amd64--arm64)); the workflow it encodes (install, init, run-job, snapshot, verification jobs) was run by hand on a lab x86 host, the `arx-vm` code itself only dry-run tested so far; restore and the post-restore checkpoint are 未實測 | [references/qemu.md](references/qemu.md) (workflow, commands), [qemu-host.md](references/qemu-host.md) (host probe/prep), [qemu-repo-tests.md](references/qemu-repo-tests.md) |

A backend is `scripts/backends/<name>.sh` defining `vm_*` and `con_*` functions. To add one,
implement every function the dispatcher calls; keep bash 3.2 compatible. Optional: `con_line`
(send a line in one call) and `vm_ext <cmd> [args]` (backend-only commands; return 2 for an
unknown one). A command that does not apply exits 3 with an explanation.

## QEMU backend (remote KVM)

```
ARX_VM_BACKEND=qemu ARX_QEMU_HOST=<ip> ARX_VM=<name>   # dirs: /var/lib/arx-qemu/<name>{,-repo}
ARX_QEMU_PLATFORM=generic-amd64|dgx-spark               # optional; default from the host's uname -m
ARX_QEMU_SUDO_PW / ARX_VM_OWNER_PW                     # from the user or sops at run time; never print
```

- **Ask the user which host** (`ARX_QEMU_HOST` has no default) and probe it read-only first
  ([qemu-host.md](references/qemu-host.md)). The host is someone's device: no reboot, no touching
  other files in `/var/lib/arx-qemu`, host k3s or PVCs.
- 新 VM 的初始化流程（未實測，下一輪新 VM 採用；細節與待驗證項目見
  [qemu.md §4.6](references/qemu.md#46-新-vm-的初始化流程未實測下一輪新-vm-開始採用)）：
  `install --manifest <ver>` (add `--force` when the disk already has an install) → `start` →
  **snapshot 1** `<ver>-flashed`（未初始化）→ 開 pre-init SSH（arx-ctl-console「Recipe: enable
  pre-init SSH」，QEMU 上用 `screen`／`tty-key` 經 HMP socket 操作 tty1）→ `init deploy --yes`（registry mirrors 全部指向
  proxy.ardge.me），確認 `registries.yaml` → `guest-ssh-key`（公鑰只放 VM owner，不放 KVM 主機）→
  `web-login` → `fail2ban off --yes` 並讀回確認 → **snapshot 2** `<ver>-initialized`
  （`--state "init=yes ssh=on fail2ban=off registry-proxy=on"`）。初始化進度優先經 SSH 看，serial 是備援。
  NOPASSWD sudoers（`guest-sudo-nopasswd --yes`）是**選項、待使用者決定**；沒有它時 SSH 只跑非
  root 檢查，root 檢查走 serial。
- Every root command is one key-based SSH + one sudo; sudo is attempted only after the host's
  `auth/verify` answers 400 three times, and a rejected sudo or serial login leaves a mark in
  `~/.cache/arx-vm-qemu/` that blocks retries until a human removes it.
- Without guest SSH, in-guest work goes through `run-job` (serial login once, script fetched over
  HTTP from the host loopback, sha-checked). Before sending a password it requires
  `GET /oauth2/login` to answer 200 **continuously for 2 minutes** (the PAM path can still fail
  for a while right after the first 200) **and** `POST /api/v1/auth/verify` to answer 400 three times:
  while oauth2 is down verify already answers 400 (and a cookie-less API call 401), `/oauth2/login`
  answers 502, and a login fails.
  Prefer one `run-job` over many `line`/`key` calls (each is a sudo on the host).
- Snapshots are offline copies under `/var/lib/arx-qemu/<vm>/snapshots/<ver>-<state>-<YYYYmmdd-HHMM>/`
  (target.img sparse/reflink, UEFI vars, platform, TPM state, meta.txt). `snapshot` powers the VM
  off with ACPI `system_powerdown` through the QEMU monitor and **never kills it**; `restore` may force the
  stop, then waits for core and cluster Ready; follow with `checkpoint`. See [qemu.md §5](references/qemu.md#5-snapshot-與-restore).
- `install` restores the sops TPM state first (swtpm rewrites it on every stop, so a changed sha
  is normal); `start` refuses without a state file, since swtpm would mint a new EK.
- Before any upgrade (VM or physical device): confirm guest SSH is on, Fail2Ban is off
  (`fail2ban get`; `guest-ssh <cmd>` answers), and the registry proxy is right: docker.io, gcr.io,
  ghcr.io, nvcr.io, quay.io and registry.k8s.io point to the proxy, and the channel registry
  (`registry.ardge.me`) has no mirror (the proxy does not serve it; a mirror there fails the download step). A snapshot whose `--state` says SSH off or
  Fail2Ban on predates this flow: restore it, fix both, take a new snapshot, then upgrade from that one.
- Upgrade verification: `snapshot` → `check baseline` → `upgrade-watch start` → upload →
  `upgrade-watch summary` → `check baseline|flux|pulls|db|otel`
  ([qemu.md §6](references/qemu.md#6-試升驗證-job)).

## Non-negotiable: the vTPM / EK

ARX binds the device serial and the sealed device key to the vTPM's **EK**. Read
[references/vtpm-ek.md](references/vtpm-ek.md) before snapshots, disk or TPM changes. In short: never recreate or clone
the VM, never remove the TPM or its state, reset only via `restore`, and run `tpm-backup` before
any destructive change.

## Snapshots as test checkpoints

- **`restore` discards the current state; `snapshot-delete` is irreversible.** Confirm both with
  the user and name the snapshot. The script does not prompt. (Both backends.)
- QEMU: the name is `<version>-<state>` and the script appends `-<YYYYmmdd-HHMM>`
  (`<ver>-flashed-<YYYYmmdd-HHMM>`, `<ver>-initialized-<YYYYmmdd-HHMM>`); record SSH / Fail2Ban / registry proxy with
  `--state`. A name given to `restore`/`snapshot-delete` must match exactly one snapshot; the
  full id always works. The table below is the Parallels naming.
- Take one at every verified checkpoint; put ARX version, channel, SN and the verification result
  in the description.
- A suspended VM can be snapshotted as is (state is recorded as `suspend`).
- Names must be unique: `restore`/`snapshot-delete` by name refuse a duplicate. If a checkpoint
  name is already taken, ask before deleting the old one or add a suffix.

| Name | State |
|------|-------|
| `flashed-preinit` | flashed, earlycon patched, SSH enabled, uninitialized |
| `initialized-<hostname>` | init done, owner login verified |
| `<purpose>-<date>` | anything else, e.g. before a risky test |

## Network requirement

The ardge registry/cloud is reachable only through the **host's VPN**. The VM must use a mode
that routes through the host stack (`net-shared` on Parallels; user-mode networking on QEMU).
Bridged networking bypasses the VPN and breaks flash enrolment.
