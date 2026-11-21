# Preserving the vTPM / EK across a reflash

ARX binds the device serial (SN) to the vTPM's **EK** (Endorsement Key). The EK also
seals the device key that `arx-trustd` uses to unwrap DEKs (disk data-at-rest). So the
whole test cycle must keep **the same EK**. Lose it and the machine becomes a different
device: new SN, and encrypted `/var` (LUKS/Longhorn) is unrecoverable.

The rules below are backend-independent: keep the vTPM's persistent state and you keep the EK.
Where that state lives is backend-specific — Parallels below; QEMU keeps it in the swtpm
`--tpmstate dir` (`tpm2-00.permall`, a sops copy in arx-os-installer; see
[qemu.md](qemu.md#43-tpm-身分tpm-checktpm-restore)). Commands are shown as raw `prlctl` for
reference; flows should use `arx-vm` (`tpm-backup`, `snapshot`, `restore`; on QEMU `tpm-check`,
`tpm-restore`). The hash tripwire below applies to swtpm too: it writes its state back on every stop.

## Where the EK lives (Parallels)

- vTPM state file: `<bundle>.pvm/NVRAM.tnvs` (~16 KB). EFI vars: `NVRAM.dat`.
- Each Parallels **snapshot** carries its own `.tnvs`, so `snapshot-switch` restores the
  vTPM consistently.
- The EK is derived from the endorsement seed inside `.tnvs`. It is created once when the
  vTPM is first initialized and is **immutable** unless the TPM is explicitly cleared or
  the vTPM is recreated.

## Safe vs destructive

| Operation | EK effect |
|-----------|-----------|
| `arx-os-installer flash` (rewrites the NVMe system disk) | **preserved** — TPM is virtual HW, not on disk |
| `prlctl snapshot` / `snapshot-switch` | preserved (each snapshot has its `.tnvs`) |
| ARX Factory Reset (wipes VAR-DATA) | preserved |
| stop/start, disk device add/del, net type change | preserved (different bundle files) |
| **Delete VM & recreate** | **NEW EK** — never do this |
| **`prlctl clone`** | EK may be regenerated — never use for reset; use snapshots |
| `--device-del tpm`, delete `NVRAM.tnvs`, move `.pvm` to another Mac | EK lost |

Reset the VM only with `snapshot-switch`. Never clone or recreate.

## The hash tripwire is only valid across a pure stop

`NVRAM.tnvs` also holds volatile TPM state (PCRs, clock, NV counters) that changes on
**every boot**. So a changed file hash does NOT mean the EK changed — it only means the
VM booted since the last check. Comparing `sha256 NVRAM.tnvs` is a valid "untouched"
check **only between a stop and the next operation with no boot in between**. Do not
alarm on a hash change after a boot cycle.

## Belt-and-suspenders backup (do this before any destructive run)

Normally just `arx-vm stop && arx-vm tpm-backup <dir>`. Put `<dir>` somewhere durable, e.g.
`~/Parallels/<vm>-vtpm-backup-<YYYYMMDD>/` — a temporary directory is wiped later. Raw steps:
```
BK=~/Parallels/<vm>-vtpm-backup-<YYYYMMDD>; mkdir -p "$BK"
prlctl stop <vm>            # must be stopped to copy a consistent .tnvs
cp -p <bundle>.pvm/NVRAM.tnvs "$BK/"; cp -p <bundle>.pvm/NVRAM.dat "$BK/"
shasum -a 256 <bundle>.pvm/NVRAM.tnvs | tee "$BK/hash.txt"
```
If any step ever regenerates the vTPM, stop the VM and copy `NVRAM.tnvs` back (same VM
UUID → same wrapping key → EK restored).

## Definitive EK verification (functional, end-to-end)

The real proof the EK survived is the **enrol result**: a preserved EK makes the cloud
re-issue the **same SN** and recover the IDevID cert post-wipe. In a validated run:

- Enrol log (flasher 0.7.3) shows: `IDevID key present but factory certs
  missing, recovering cert (post-factory-reset)`, `imported device key generation
  generation=0 kid=4ac31280e8b8dfc5a0c701cc4636b42e` and `Enrolled as A26801F0100014` — same
  SN, same key, cert recovered. (Older flashers also printed `ek_pub_sha256`; arx-dev's was
  `42beef9e48e41940931f53d7ff5f67f663ae688a46ffa77a415662b49812fe9f`. 0.7.3 does not print it.)
- On the booted OS: IDevID CN = the SN, and `journalctl -u arx-trustd` shows
  `unwrapped DEK … kid=4ac31280e8b8dfc5a0c701cc4636b42e`.

If after a reflash the SN or the kid differs, the vTPM was NOT preserved — stop and restore
the backup.
