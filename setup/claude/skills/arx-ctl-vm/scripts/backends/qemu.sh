# QEMU/KVM backend for arx-vm (sourced, not executed).
#
# The VM runs on a REMOTE ARX device used as KVM host (ARX_QEMU_HOST, never defaulted), driven
# by the repo's arx-os-installer/hack/qemu-device.sh. Everything on the host runs as root through
# one SSH session (key login) and one sudo per arx-vm command; see ../../references/qemu.md.
#
# Console = the guest's serial port (ttyS0 on amd64 q35, ttyAMA0 on arm64 virt). qemu-device.sh muxes serial + QEMU monitor on its
# stdin/stdout; stdin is a FIFO kept open by a holder process, stdout is tee'd by QEMU into
# <work>/serial-{install,boot}.log, which QEMU truncates whenever a stage starts.
#
# Secrets come only from the environment at run time and are never printed:
#   ARX_QEMU_SUDO_PW  host sudo password (unset = host has NOPASSWD sudo)
#   ARX_VM_OWNER_PW   guest owner (ardge) password, for `init deploy` and serial logins
#   the TPM state is decrypted from sops (ARX_QEMU_TPM_SOPS) and streamed over stdin.
# Portable to bash 3.2 locally; the remote side is the host's bash.

QM_DIR="${ARX_QEMU_DIR:-/var/lib/arx-qemu/$VM}"
QM_WORK="$QM_DIR/work"
QM_REPO="${ARX_QEMU_REPO:-$QM_DIR-repo}"
# Empty: picked from the host's arch by qm_arch (generic-amd64 on x86_64, dgx-spark on aarch64).
QM_PLATFORM="${ARX_QEMU_PLATFORM:-}"
# The swtpm AppArmor profile on Ubuntu only lets swtpm write under /tmp and the libvirt dirs.
QM_TPM_DIR="${ARX_QEMU_TPM_DIR:-/tmp/arx-qemu-enrol}"
QM_TPM_SOPS="${ARX_QEMU_TPM_SOPS:-$HOME/ardge/arx-os-installer/secrets/qemu-enroll-tpm.permall}"
QM_SN="${ARX_QEMU_VENDOR_SN:-ARX-QEMU-WALKER-0001}"
QM_CHANNEL="${ARX_QEMU_CHANNEL:-unstable}"
QM_MEM="${ARX_QEMU_MEM:-32G}"
QM_SMP="${ARX_QEMU_SMP:-16}"
# 1T: from 1.1.0 the manager's VM preflight requires the largest disk to be >= 1 TB (decimal, 1e12)
# with no override; a smaller target makes `init deploy` fail with 412 VM_RESOURCE_INSUFFICIENT.
# An existing work/target.img is reused as is: delete it to change the size.
QM_TARGET_SIZE="${ARX_QEMU_TARGET_SIZE:-1T}"
# From 1.1.0 the API refuses cookie-authenticated writes (POST/PUT/PATCH/DELETE) without a
# same-origin Origin or Sec-Fetch-Site header: 403 "cross-origin request refused"
# (arx-platform-api internal/middleware/cross_origin.go). Every cookie write sends this header.
QM_SAME_ORIGIN='Sec-Fetch-Site: same-origin'
# Host ports. 49502 is the host's own manager, so the guest's manager is forwarded elsewhere.
QM_P_SSH="${ARX_QEMU_PORT_SSH:-2222}"
QM_P_MGR="${ARX_QEMU_PORT_MANAGER:-59502}"
QM_P_HTTP="${ARX_QEMU_PORT_HTTP:-18080}"
QM_P_HTTPS="${ARX_QEMU_PORT_HTTPS:-18443}"
QM_VNC="${ARX_QEMU_VNC-5}"            # VNC display number (5905); empty disables VNC
QM_P_JOB="${ARX_QEMU_PORT_JOB:-18999}" # host loopback port serving run-job scripts
QM_HOTPLUG="${ARX_QEMU_HOTPLUG-1}"     # 1: boot with an empty PCIe root port for add-nvme; empty disables
QM_STATE="${ARX_QEMU_STATE:-$HOME/.cache/arx-vm-qemu}"

qm_die() { echo "arx-vm(qemu): $*" >&2; exit 1; }
qm_na()  { echo "arx-vm(qemu): '$1' does not apply to the qemu backend: $2" >&2; exit 3; }

# ssh target: ARX_QEMU_HOST is "ip" or "user@ip"; the user defaults to ardge.
qm_target() {
  [ -n "${ARX_QEMU_HOST:-}" ] || qm_die "set ARX_QEMU_HOST to the KVM host (ask the user which device; there is no default)"
  case "$ARX_QEMU_HOST" in *@*) echo "$ARX_QEMU_HOST" ;; *) echo "ardge@$ARX_QEMU_HOST" ;; esac
}
qm_addr() { local t; t=$(qm_target) || exit 1; echo "${t#*@}"; }
# Local per-host/per-VM dir for one-attempt marks.
qm_state() { local d; d="$QM_STATE/$(qm_addr)/$VM"; mkdir -p "$d" && chmod 700 "$QM_STATE" && echo "$d"; }

# Key login only (BatchMode): a password is never offered to sshd by this script.
qm_ssh() {
  local t; t=$(qm_target) || exit 1
  ssh -o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=20 "$t" "$@"
}

# qm_arch sets what follows from the VM's arch: QM_PLATFORM (when not given), QM_MEDIA, the QEMU
# binary QM_QBIN (every pgrep/pkill pattern on the host matches it) and QM_VM_DEVICES (the extra
# devices of the boot stage). The arch comes from ARX_QEMU_ARCH, else the platform name, else the
# host's `uname -m`. Machine, CPU, TPM device and UEFI firmware are not chosen here: qemu-device.sh
# derives them from the platform's arch (amd64: q35, OVMF, tpm-tis; arm64: virt,gic-version=max,
# AAVMF no-secboot first, tpm-tis-device; -cpu host under KVM), so arx-vm never names a firmware.
qm_arch() {
  [ -z "${QM_QBIN:-}" ] || return 0
  local arch="${ARX_QEMU_ARCH:-}" hm
  if [ -z "$arch" ]; then
    case "$QM_PLATFORM" in
      *amd64*) arch=amd64 ;;
      dgx-*|*arm64*) arch=arm64 ;;
      *) hm=$(qm_ssh uname -m) || qm_die "cannot read the host's arch; set ARX_QEMU_PLATFORM"
         case "$hm" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) arch=$hm ;; esac ;;
    esac
  fi
  case "$arch" in
    amd64|x86_64)
      QM_QBIN=qemu-system-x86_64; QM_PLATFORM="${QM_PLATFORM:-generic-amd64}"
      # q35: an empty PCIe root port (hp1) for add-nvme.
      QM_VM_DEVICES='  [ -n "$HOTPLUG" ] && [ "$qbin" = qemu-system-x86_64 ] && extra=" -device pcie-root-port,id=hp1,chassis=1,slot=1,bus=pcie.0,addr=0x10"' ;;
    arm64|aarch64)
      QM_QBIN=qemu-system-aarch64; QM_PLATFORM="${QM_PLATFORM:-dgx-spark}"
      # virt has no default display and no PS/2 keyboard: bochs-display (the dgx-spark OS ships
      # bochs.ko, not virtio_gpu.ko) and a USB keyboard give tty1 a screen and sendkey a target.
      # romfile= drops the x86 VGA BIOS ROM (vgabios-bochs-display.bin, from seabios, not installed
      # on the host; measured: QEMU refuses to start without it). No hot-plug root port: add-nvme
      # refuses without hp1.
      QM_VM_DEVICES='  extra=" -device bochs-display,romfile= -device qemu-xhci,id=kbd -device usb-kbd,bus=kbd.0"' ;;
    *) qm_die "no QEMU machine for arch '$arch' (platform '${QM_PLATFORM:-unset}'); set ARX_QEMU_ARCH=amd64|arm64" ;;
  esac
  QM_MEDIA="${ARX_QEMU_MEDIA:-$QM_REPO/dist/usb-flash-$QM_PLATFORM.img}"
}

# qm_render fills the arch placeholders of a remote script: @QBIN@ anywhere, and a line that is
# exactly @VM_DEVICES@. The remote scripts thus name one binary and stay plain text.
qm_render() {
  local l
  while IFS= read -r l || [ -n "$l" ]; do
    if [ "$l" = @VM_DEVICES@ ]; then printf '%s\n' "$QM_VM_DEVICES"
    else printf '%s\n' "${l//@QBIN@/$QM_QBIN}"; fi
  done
}

# The host's sudo goes through its own core auth webhook; right after a host reboot or a core
# restart it fails and the failure counts. Refuse unless verify answers 400 three times.
qm_verify_ready() {
  local url="$1" i c
  for i in 1 2 3; do
    c=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST "$url/api/v1/auth/verify" || true)
    [ "$c" = 400 ] || { echo "arx-vm(qemu): $url auth/verify answers '$c', not 400; not sending a password" >&2; return 1; }
    [ "$i" = 3 ] || sleep 3
  done
}

# Variables the remote scripts use, quoted for the remote bash.
qm_vars() {
  printf 'QB=%q W=%q REPO=%q MEDIA=%q FIFO=%q\n' "$QM_DIR" "$QM_WORK" "$QM_REPO" "$QM_MEDIA" "$QM_DIR/console.in"
  printf 'TPMD=%q PERM=%q PLATFORM=%q SN=%q CHANNEL=%q\n' "$QM_TPM_DIR" "$QM_TPM_DIR/tpm2-00.permall" \
    "$QM_PLATFORM" "$QM_SN" "$QM_CHANNEL"
  printf 'MEM=%q SMP=%q TSIZE=%q P_SSH=%q P_MGR=%q P_HTTP=%q P_HTTPS=%q VNC=%q P_JOB=%q HOTPLUG=%q\n' \
    "$QM_MEM" "$QM_SMP" "$QM_TARGET_SIZE" "$QM_P_SSH" "$QM_P_MGR" "$QM_P_HTTP" "$QM_P_HTTPS" "$QM_VNC" "$QM_P_JOB" "$QM_HOTPLUG"
}

# Helpers shared by every remote script.
qm_remote_lib() {
  cat <<'EOF'
set -u
clean() { sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' | tr -d '\r'; }
say() { echo "[$(date +%T)] $*"; }
die() { say "ABORT: $*"; exit 1; }
tpmsha() { sha256sum "$PERM" 2>/dev/null | cut -c1-16; }
send() { printf '%s\n' "$1" > "$FIFO"; }
size() { stat -c %s "$1" 2>/dev/null || echo 0; }
since() { tail -c +"$2" "$1" 2>/dev/null | clean; }         # since <log> <byte offset>
our_qemu() { pgrep -f "@QBIN@.*$W/" >/dev/null; }
tpm_qemu() { pgrep -f "qemu-system.*$TPMD/swtpm-sock" >/dev/null; }
cur_log() { if pgrep -af "@QBIN@.*$W/" | grep -q "$W/media.img"; then echo "$W/serial-install.log"; else echo "$W/serial-boot.log"; fi; }
# waitfor <log> <pattern> <offset> <timeout s>: 0 seen, 1 timeout, 2 our QEMU is gone.
waitfor() {
  local i
  for ((i = 0; i < $4; i += 3)); do
    since "$1" "$3" | grep -qaE "$2" && return 0
    our_qemu || return 2
    sleep 3
  done
  return 1
}
# wait_gone <pgrep pattern> <timeout s>
wait_gone() { local i; for ((i = 0; i < $2; i += 3)); do pgrep -f "$1" >/dev/null || return 0; sleep 3; done; return 1; }
# Stop a swtpm on our state dir that no QEMU uses (it writes its state back when stopped).
stop_idle_swtpm() {
  pgrep -f "tpmstate dir=$TPMD" >/dev/null || return 0
  tpm_qemu && die "a QEMU is attached to the TPM state in $TPMD (same identity in use)"
  say "stopping our idle swtpm"; pkill -f "tpmstate dir=$TPMD"
  wait_gone "tpmstate dir=$TPMD" 15 || die "swtpm on $TPMD still running"
}
check_ports() { local p; for p in "$@"; do ss -ltn "sport = :$p" | grep -q LISTEN && die "host port $p is busy"; done; return 0; }
# The holder keeps the FIFO open, so QEMU never sees EOF and writers never block.
fifo_holder() {
  install -d -m 700 "$QB" "$W"
  [ -p "$FIFO" ] || mkfifo -m 600 "$FIFO" || die "cannot create $FIFO"
  pgrep -f "3<>$FIFO" >/dev/null && return 0
  setsid nohup bash -c "exec 3<>$FIFO || exit 1; while :; do sleep 3600; done" >/dev/null 2>&1 &
  sleep 1; pgrep -f "3<>$FIFO" >/dev/null || die "FIFO holder did not start"
  say "started FIFO holder"
}
need_running() { our_qemu || die "VM $W is not running (input would wait in the FIFO and reach the next boot)"; }
sha16() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
gib() { echo "$(( $1 / 1024 / 1024 / 1024 ))G"; }
# The boot stage with our forwards; start, snapshot and restore all boot with exactly these.
BOOT_ARGS=(boot --yes --platform "$PLATFORM" --vendor-sn "$SN" --mem "$MEM" --smp "$SMP"
  --hostfwd "tcp::$P_SSH-:22" --hostfwd "tcp::$P_MGR-:49502" --hostfwd "tcp::$P_HTTP-:80" --hostfwd "tcp::$P_HTTPS-:443"
  ${VNC:+--vnc 0.0.0.0:$VNC})
launch_boot() {
  # Without a state file swtpm silently creates a NEW EK (a different device). /tmp is wiped
  # when the host reboots.
  [ -s "$PERM" ] || die "no TPM state at $PERM (host rebooted?); run tpm-restore --yes first"
  stop_idle_swtpm
  # The previous QEMU's VNC and forwarded ports can linger for seconds after it exits; -vnc then
  # fails with "Address already in use" (measured), so wait for them before checking.
  local i
  for i in $(seq 1 30); do
    ( check_ports "$P_SSH" "$P_MGR" "$P_HTTP" "$P_HTTPS" ${VNC:+$((5900 + VNC))} ) >/dev/null && break
    sleep 2
  done
  check_ports "$P_SSH" "$P_MGR" "$P_HTTP" "$P_HTTPS" ${VNC:+$((5900 + VNC))}
  fifo_holder
  say "tpm state sha at boot: $(tpmsha)"
  # A second HMP monitor on a unix socket (besides the one muxed with the serial console) lets
  # vt/screen/tty-* drive the VGA console (tty1..tty6) without ever toggling the serial mux.
  # qemu-device.sh runs $ARX_DEVICE_QEMU once with all its arguments; the wrapper only appends.
  # HOTPLUG adds an empty PCIe root port (id hp1) at a fixed free slot: q35's pcie.0 takes no
  # hot-plugged device, so add-nvme plugs into hp1. Measured: enp0s3 and nvme0n1 keep their names.
  local qbin=@QBIN@ extra=""
  case "$PLATFORM" in *arm64*|*aarch64*) qbin=qemu-system-aarch64 ;; esac
@VM_DEVICES@
  printf '#!/bin/sh\nexec %s "$@" -monitor unix:%s,server=on,wait=off%s\n' "$qbin" "$QB/monitor.sock" "$extra" > "$QB/qemu-with-monitor.sh"
  chmod 755 "$QB/qemu-with-monitor.sh"; rm -f "$QB/monitor.sock"
  setsid nohup env ARX_DEVICE_WORKDIR="$W" ARX_DEVICE_TPM_DIR="$TPMD" ARX_DEVICE_QEMU="$QB/qemu-with-monitor.sh" \
    bash "$REPO/hack/qemu-device.sh" "${BOOT_ARGS[@]}" < "$FIFO" > "$QB/boot.out" 2>&1 &
  say "boot stage launched"
  sleep 30
  tail -12 "$QB/boot.out" | clean | cut -c1-220
  our_qemu || die "QEMU did not start (see $QB/boot.out)"
  say "running; serial log $W/serial-boot.log"
}
# Read only: is the last line on the serial console a root prompt? Nothing is sent.
at_root_prompt() { tail -c 2000 "$W/serial-boot.log" 2>/dev/null | clean | grep -av '^[[:space:]]*$' | tail -1 | grep -qE '# *$'; }
# Power the guest off with the ACPI power button through the QEMU monitor on the serial mux (Ctrl-A c
# toggles serial <-> monitor). Nothing is typed into the guest console, so it works at a login prompt
# too; measured: a clean guest shutdown in about a minute. 0 when our QEMU exited within $1 s.
poweroff_guest() {
  printf '\001c' > "$FIFO"; sleep 1; printf 'system_powerdown\n' > "$FIFO"; sleep 1; printf '\001c' > "$FIFO"
  say "system_powerdown sent through the QEMU monitor"; wait_gone "@QBIN@.*$W/" "$1"
}
# After QEMU is gone: swtpm exits on its own (writing its state back); stop it if it lingers.
after_stop() {
  wait_gone "tpmstate dir=$TPMD" 60 || stop_idle_swtpm
  our_qemu && die "QEMU on $W still running"
  pgrep -f "tpmstate dir=$TPMD" >/dev/null && die "swtpm on $TPMD still running"
  pkill -f "http.server $P_JOB" 2>/dev/null
  say "VM stopped; tpm state sha $(tpmsha)"
}
EOF
}

# qm_root <body function> [NAME=value ...]: run lib + body as root on the host, NAME=value
# lines first. Exit 97 = sudo password rejected (marked; no retry until the mark is removed).
qm_root() {
  local body="$1" st fail kv rc=0; shift
  st=$(qm_state) || exit 1; fail="$st/sudo-failed"
  [ ! -e "$fail" ] || qm_die "an earlier sudo on $(qm_addr) failed ($(cat "$fail")); not retrying. Check by hand, then rm $fail"
  qm_arch
  if [ -n "${ARX_QEMU_SUDO_PW:-}" ]; then qm_verify_ready "http://$(qm_addr)" || exit 1; fi
  {
    printf '%s\n' "${ARX_QEMU_SUDO_PW:-}"
    qm_vars
    for kv in "$@"; do printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"; done
    { qm_remote_lib; "$body"; } | qm_render
  } | qm_ssh 'IFS= read -r PW
if [ -n "$PW" ]; then printf "%s\n" "$PW" | sudo -S -p "" -v 2>/dev/null || { echo "arx-vm(qemu): host sudo rejected the password" >&2; exit 97; }
else sudo -n true 2>/dev/null || { echo "arx-vm(qemu): host sudo needs a password (set ARX_QEMU_SUDO_PW)" >&2; exit 96; }; fi
unset PW; sudo -n bash -s; exit $?' || rc=$?  # never exec (bash execs a last command itself): ARX hosts key the sudo timestamp to the parent pid
  [ "$rc" != 97 ] || echo "$(date '+%F %T') sudo rejected" > "$fail"
  return "$rc"
}

# sha256 prefix (16 hex) of the version-controlled TPM state; ARX_QEMU_TPM_SHA overrides.
qm_want_sha() {
  local s
  if [ -n "${ARX_QEMU_TPM_SHA:-}" ]; then echo "$ARX_QEMU_TPM_SHA"; return 0; fi
  command -v sops >/dev/null || qm_die "sops not found (needed to read $QM_TPM_SOPS)"
  s=$(sops -d "$QM_TPM_SOPS" | shasum -a 256 | cut -c1-16) || qm_die "could not decrypt $QM_TPM_SOPS"
  echo "$s"
}
# Sets QM_TPM_B64 (the sops copy, base64) and QM_TPM_WANT (its sha prefix); never prints them.
qm_tpm_inputs() {
  command -v sops >/dev/null || qm_die "sops not found (needed to read $QM_TPM_SOPS)"
  QM_TPM_B64=$(sops -d "$QM_TPM_SOPS" | base64 | tr -d '\n') && [ -n "$QM_TPM_B64" ] \
    || qm_die "could not decrypt $QM_TPM_SOPS"
  QM_TPM_WANT=$(printf '%s' "$QM_TPM_B64" | base64 -d | shasum -a 256 | cut -c1-16)
}

# ---- power ----

qm_body_start() {
  cat <<'EOF'
[ -f "$W/target.img" ] && [ -f "$W/UEFI_VARS.fd" ] || die "no installed target in $W; run install first"
our_qemu && die "VM already running"
launch_boot
EOF
}
vm_start() { qm_root qm_body_start; }

qm_body_stop() {
  cat <<'EOF'
our_qemu || { say "not running"; exit 0; }
LOG=$(cur_log)
if [ "$KILL" = 1 ]; then
  say "killing QEMU on $W"; pkill -f "@QBIN@.*$W/"; t=60
else
  # ACPI power button through the monitor on the serial mux: Ctrl-A c toggles serial <-> monitor.
  o=$(( $(size "$LOG") + 1 )); printf '\001c' > "$FIFO"; sleep 2
  if since "$LOG" "$o" | grep -qa '(qemu)'; then
    printf 'system_powerdown\n' > "$FIFO"; sleep 1; printf '\001c' > "$FIFO"; say "system_powerdown sent"
  else
    printf '\001c' > "$FIFO"; die "no QEMU monitor prompt on the serial mux; use stop --kill"
  fi
  t=300
fi
# The next check must not race a QEMU that is still exiting.
wait_gone "@QBIN@.*$W/" "$t" || die "QEMU still running after ${t}s"
wait_gone "tpmstate dir=$TPMD" 30 || say "WARN: swtpm on $TPMD still running"
pkill -f "http.server $P_JOB" 2>/dev/null
say "stopped; tpm state sha $(tpmsha)"
EOF
}
vm_stop() { qm_root qm_body_stop "KILL=$([ "${1:-}" = --kill ] && echo 1 || echo 0)"; }

# running | stopped, read without sudo (script over stdin so pgrep cannot match its own shell).
vm_status() {
  qm_arch
  { printf 'W=%q\n' "$QM_WORK"; echo 'pgrep -f "@QBIN@.*$W/" >/dev/null && echo running || echo stopped'; } \
    | qm_render | qm_ssh 'bash -s'
}

qm_body_info() {
  cat <<'EOF'
echo "--- processes"; ps -eo pid,etime,args | grep -E '[q]emu-system|[s]wtpm|[q]emu-device\.sh|[3]<>|[h]ttp\.server' | cut -c1-240
echo "--- ports"; ss -ltn | grep -E ":($P_SSH|$P_MGR|$P_HTTP|$P_HTTPS|${VNC:+$((5900 + VNC))|}$P_JOB)\b" || echo "(none of ours listening)"
echo "--- stage: $(our_qemu && { cur_log | grep -q install && echo install || echo boot; } || echo stopped)"
echo "--- tpm state $PERM: sha=$(tpmsha) $(stat -c '%y' "$PERM" 2>/dev/null)"
ls -l "$TPMD" 2>/dev/null | grep -v '^total'
echo "--- $W"; ls -ls "$W" 2>/dev/null | grep -v '^total'
echo "--- media"; ls -l "$MEDIA" 2>/dev/null || echo "(no media at $MEDIA)"
EOF
}
vm_info() { qm_root qm_body_info; }

# Host address, then the forwarded ports (the guest has no address of its own on the LAN).
vm_ip() {
  local a; a=$(qm_addr) || exit 1
  echo "$a"
  printf 'http %s\nhttps %s\nmanager %s\nssh %s\n' "$QM_P_HTTP" "$QM_P_HTTPS" "$QM_P_MGR" "$QM_P_SSH"
  [ -z "$QM_VNC" ] || echo "vnc $((5900 + QM_VNC))"
}

# Wait until the guest serves again: core's auth/verify answers 400 three times in a row, then the
# manager reports the cluster Ready with the web entry ready. HelmRelease/Kustomization readiness
# is checked in the guest by `checkpoint`.
qm_wait_ready() {
  local a h m c n=0 st="" t="${ARX_QEMU_READY_TIMEOUT:-1800}" t0
  a=$(qm_addr) || exit 1; h="http://$a:$QM_P_HTTP"; m="http://$a:$QM_P_MGR/api/v1"; t0=$(date +%s)
  echo "waiting for core: POST $h/api/v1/auth/verify must answer 400 three times in a row (timeout ${t}s)"
  while :; do
    c=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST "$h/api/v1/auth/verify" || true)
    if [ "$c" = 400 ]; then n=$((n + 1)); [ "$n" -lt 3 ] || break; else n=0; fi
    [ $(( $(date +%s) - t0 )) -lt "$t" ] || qm_die "core not ready after ${t}s (auth/verify answers '$c')"
    sleep 10
  done
  echo "core ready after $(( $(date +%s) - t0 ))s; waiting for $m/cluster/status state=Ready, webEntry.ready=true"
  while :; do
    st=$(curl -s -m 15 "$m/cluster/status" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)["data"]
except Exception:
    print("unreachable"); sys.exit(0)
print(d.get("state", "?"), "web=" + ("ready" if (d.get("webEntry") or {}).get("ready") else "not-ready"))' || true)
    [ "$st" != "Ready web=ready" ] || break
    [ $(( $(date +%s) - t0 )) -lt "$t" ] || qm_die "cluster not ready after ${t}s ($st)"
    sleep 15
  done
  echo "cluster Ready after $(( $(date +%s) - t0 ))s. Next: arx-vm checkpoint (HR/KS, registries, test user, CNPG)"
}
vm_wait_ready() { qm_wait_ready; }

# ---- snapshots: offline file copies under <vm dir>/snapshots/<name>-<YYYYmmdd-HHMM>/ ----
# A snapshot holds target.img (reflink or sparse copy), UEFI_VARS.fd (the boot entries), platform,
# tpm2-00.permall, meta.txt, qemu-img-info.txt and the serial log of the run before it.
# qemu-device.sh has no live snapshot, so the VM is powered off for the copy.

qm_snap_fn() {
  cat <<'EOF'
SNAPS=$QB/snapshots
# copy_img <src> <dst>: reflink when the filesystem can (instant, shared extents), else a sparse
# copy. Sets COPY_METHOD.
copy_img() {
  if cp --reflink=always "$1" "$2" 2>/dev/null; then COPY_METHOD=reflink; return 0; fi
  rm -f "$2"; cp --sparse=always "$1" "$2" || { rm -f "$2"; return 1; }
  COPY_METHOD=sparse
}
# resolve_snap <dir name | name>: sets D. A name must match exactly one snapshot.
resolve_snap() {
  local hits
  case $1 in ''|.*|*/*) die "bad snapshot id '$1'" ;; esac
  if [ -f "$SNAPS/$1/meta.txt" ]; then D=$SNAPS/$1; return 0; fi
  hits=$(grep -lx "name=$1" "$SNAPS"/*/meta.txt 2>/dev/null || true)
  [ "$(printf '%s\n' "$hits" | grep -c .)" = 1 ] || die "need exactly one snapshot named '$1' (see: arx-vm snapshots)"
  D=$(dirname "$hits")
}
meta() { sed -n "s/^$1=//p" "$D/meta.txt" | head -1; }
EOF
}

qm_body_snapshot() {
  qm_snap_fn
  cat <<'EOF'
[ -f "$W/target.img" ] && [ -f "$W/UEFI_VARS.fd" ] || die "no installed target in $W"
[ -s "$PERM" ] || die "no TPM state at $PERM"
our_qemu && grep -q install <<<"$(cur_log)" && die "the flasher is running, not the installed OS"
D=$SNAPS/$NAME-$(date +%Y%m%d-%H%M)
[ -e "$D" ] && die "$D already exists"
alloc=$(du -B1 "$W/target.img" | cut -f1); need=$(( alloc + 10 * 1024 * 1024 * 1024 ))
avail=$(df -B1 --output=avail "$QB" | tail -1)
say "target.img allocated $(gib "$alloc"); need $(gib "$need"); free $(gib "$avail") (want 2x need)"
[ "$avail" -ge $(( need * 2 )) ] || die "not enough free space on $(df --output=target "$QB" | tail -1)"
T0=$(date +%s); WAS=stopped; CMDLINE=""; GV=unknown; GREG=unknown; OFF_S=0
if our_qemu; then
  WAS=running
  # Snapshot never kills the VM: it powers off from the root shell or does nothing.
  at_root_prompt || die "the serial console is not at a root shell; run 'arx-vm run-job' first (opens one)"
  CMDLINE=$(pgrep -af "@QBIN@.*$W/" | head -1 | cut -d' ' -f2-)
  # Guest facts for the post-restore checkpoint (one short line; a garbled answer is just unknown).
  o=$(( $(size "$W/serial-boot.log") + 1 ))
  send 'echo "__SF__ $(grep -m1 ^VERSION= /etc/arx-release | tr -d \") reg=$(sha256sum < /etc/rancher/k3s/registries.yaml | cut -c1-16)"'
  if waitfor "$W/serial-boot.log" '^__SF__ ' "$o" 20; then
    l=$(since "$W/serial-boot.log" "$o" | grep -a '^__SF__ ' | tail -1)
    GV=$(sed -n 's/.*VERSION=\([^ ]*\).*/\1/p' <<<"$l"); GV=${GV:-unknown}
    GREG=$(sed -n 's/.* reg=\([0-9a-f]\{16\}\).*/\1/p' <<<"$l"); GREG=${GREG:-missing}
  else say "WARN: no guest facts on the console; recorded as unknown"; fi
  say "guest version $GV, registries.yaml sha16 $GREG"
  t=$(date +%s)
  poweroff_guest 300 || die "VM still running 300s after poweroff; not killing it (nothing copied)"
  after_stop
  OFF_S=$(( $(date +%s) - t ))
fi
# On a failed copy: drop the partial snapshot and bring the VM back as it was.
fail() {
  say "ABORT: $*"
  case $D in "$SNAPS"/?*) rm -rf "$D" ;; esac
  [ "$WAS" = running ] && launch_boot
  exit 1
}
install -d -m 700 "$SNAPS"; mkdir -m 700 "$D"
t=$(date +%s)
copy_img "$W/target.img" "$D/target.img" || fail "copy of target.img failed"
cp -p "$W/UEFI_VARS.fd" "$PERM" "$D/" || fail "copy of UEFI vars / TPM state failed"
if [ -f "$W/platform" ]; then cp -p "$W/platform" "$D/" || fail "copy of platform failed"; fi
# The boot stage truncates the serial log when it starts; keep the copy from before.
cp -p "$W/serial-boot.log" "$D/serial-boot.before-snapshot.log" 2>/dev/null
COPY_S=$(( $(date +%s) - t ))
[ "$(sha16 "$D/tpm2-00.permall")" = "$(tpmsha)" ] || fail "TPM state copy differs"
cmp -s "$D/UEFI_VARS.fd" "$W/UEFI_VARS.fd" || fail "UEFI vars copy differs"
[ ! -f "$W/platform" ] || cmp -s "$D/platform" "$W/platform" || fail "platform copy differs"
[ "$(stat -c %s "$D/target.img")" = "$(stat -c %s "$W/target.img")" ] || fail "target.img size differs"
{
  echo "name=$NAME"; echo "desc=$(printf '%s' "$DESC" | tr '\n' ' ')"; echo "state=$(printf '%s' "$STATE" | tr '\n' ' ')"
  echo "created=$(date '+%F %T %z')"
  echo "vm_was=$WAS"; echo "poweroff_seconds=$OFF_S"; echo "copy_seconds=$COPY_S"; echo "copy_method=$COPY_METHOD"
  echo "tpm_sha=$(sha16 "$D/tpm2-00.permall")"; echo "uefi_sha=$(sha16 "$D/UEFI_VARS.fd")"
  echo "target_bytes=$(stat -c %s "$D/target.img")"
  echo "target_alloc=$(du -h "$D/target.img" | cut -f1)"; echo "src_alloc=$(du -h "$W/target.img" | cut -f1)"
  echo "guest_version=$GV"; echo "guest_registries_sha=$GREG"
  echo "qemu_cmdline=${CMDLINE:-not running}"; echo "boot=qemu-device.sh $(printf '%q ' "${BOOT_ARGS[@]}")"
} > "$D/meta.txt"
command -v qemu-img >/dev/null && qemu-img info "$D/target.img" > "$D/qemu-img-info.txt" 2>&1
basename "$D" > "$SNAPS/CURRENT"
say "snapshot $D: copy ${COPY_S}s ($COPY_METHOD)"
cut -c1-300 "$D/meta.txt"
[ "$WAS" = running ] && launch_boot
say "total $(( $(date +%s) - T0 ))s"
exit 0
EOF
}
# snapshot <name> [desc] [--state "<ssh=on fail2ban=off registry-proxy=on ...>"]: <name> is
# <version>-<state> (e.g. <ver>-initialized); the id gets -<YYYYmmdd-HHMM> appended. --state is
# recorded as state= in meta.txt. A running VM needs the serial root shell (run-job) for the power-off.
vm_snapshot() {
  local name="" desc="" state=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --state) state="${2:-}"; shift 2 ;;
      *) if [ -z "$name" ]; then name="$1"; else desc="$1"; fi; shift ;;
    esac
  done
  [ -n "$name" ] || qm_die "snapshot <version>-<state> [desc] [--state \"ssh=on fail2ban=off registry-proxy=on\"]"
  case "$name" in .*|*[!A-Za-z0-9._-]*) qm_die "snapshot name may only use A-Z a-z 0-9 . _ - (<ver>-<state>, e.g. <ver>-initialized)" ;; esac
  qm_root qm_body_snapshot "NAME=$name" "DESC=$desc" "STATE=$state"
}

qm_body_snapshots() {
  qm_snap_fn
  cat <<'EOF'
cur=$(cat "$SNAPS/CURRENT" 2>/dev/null || true); n=0
for d in "$SNAPS"/*/; do
  D=${d%/}; [ -f "$D/meta.txt" ] || continue; n=$((n + 1)); id=$(basename "$D")
  printf '%s%s\t%s\t%s\t%s\t%s\t%s\n' "$([ "$id" = "$cur" ] && echo '*')" "$id" "$(meta name)" "$(meta created)" \
    "$(du -sh "$D" | cut -f1)" "$(meta state)" "$(meta desc)"
done
[ "$n" -gt 0 ] || echo "(no snapshots)"
exit 0
EOF
}
# One line per snapshot: "[*]<id>\tname\tcreated\tsize on disk\tstate\tdesc" (* = last taken/restored).
vm_snapshots() { qm_root qm_body_snapshots; }

qm_body_restore() {
  qm_snap_fn
  cat <<'EOF'
resolve_snap "$SNAP"
want_tpm=$(meta tpm_sha); want_uefi=$(meta uefi_sha)
[ -f "$D/target.img" ] || die "$D has no target.img"
[ "$(sha16 "$D/tpm2-00.permall")" = "$want_tpm" ] || die "snapshot TPM state sha differs from meta ($want_tpm)"
[ "$(sha16 "$D/UEFI_VARS.fd")" = "$want_uefi" ] || die "snapshot UEFI vars sha differs from meta ($want_uefi)"
tb=$(meta target_bytes)
[ -z "$tb" ] || [ "$(stat -c %s "$D/target.img")" = "$tb" ] || die "snapshot target.img size differs from meta"
need=$(( $(du -B1 "$D/target.img" | cut -f1) + 10 * 1024 * 1024 * 1024 ))
avail=$(df -B1 --output=avail "$QB" | tail -1)
[ "$avail" -ge "$need" ] || die "not enough free space: need $(gib "$need"), free $(gib "$avail")"
say "restoring $D (tpm $want_tpm, uefi $want_uefi)"
if our_qemu; then
  # The current state is discarded anyway: ACPI power-off first, kill only if it does not stop in time.
  if poweroff_guest 120; then :; else
    say "killing QEMU on $W"; pkill -f "@QBIN@.*$W/"
    wait_gone "@QBIN@.*$W/" 60 || die "QEMU on $W still running"
  fi
  after_stop
fi
stop_idle_swtpm
tpm_qemu && die "a QEMU is attached to $TPMD"
t=$(date +%s)
copy_img "$D/target.img" "$W/target.img.restore" || die "copy of target.img failed (current target untouched)"
mv "$W/target.img.restore" "$W/target.img"
cp -p "$D/UEFI_VARS.fd" "$W/UEFI_VARS.fd" || die "copy of UEFI vars failed"
if [ -f "$D/platform" ]; then cp -p "$D/platform" "$W/platform" || die "copy of platform failed"; fi
if [ -f "$PERM" ]; then bk="$PERM.bak-$(date +%Y%m%d-%H%M%S)"; cp -p "$PERM" "$bk"; say "backed up current TPM state $(tpmsha) to $bk"; fi
( umask 077; cp "$D/tpm2-00.permall" "$PERM.tmp" ) && mv "$PERM.tmp" "$PERM" || die "copy of TPM state failed"
say "copied in $(( $(date +%s) - t ))s ($COPY_METHOD)"
[ "$(tpmsha)" = "$want_tpm" ] || die "restored TPM state sha $(tpmsha) != $want_tpm"
[ "$(sha16 "$W/UEFI_VARS.fd")" = "$want_uefi" ] || die "restored UEFI vars sha differs from $want_uefi"
basename "$D" > "$SNAPS/CURRENT"
now="qemu-device.sh $(printf '%q ' "${BOOT_ARGS[@]}")"
[ "$(meta boot)" = "$now" ] || say "WARN: boot args differ from the snapshot's; booting with the current ones: $now"
launch_boot
EOF
}
# restore <id|name> [--no-wait]: discards the current disk/UEFI/TPM state (the caller confirms
# first), then waits until core and the cluster are Ready.
vm_restore() {
  local snap="${1:?restore <snapshot id|name> [--no-wait]}"
  qm_root qm_body_restore "SNAP=$snap" || exit 1
  [ "${2:-}" = --no-wait ] || qm_wait_ready
}

qm_body_snapshot_delete() {
  qm_snap_fn
  cat <<'EOF'
resolve_snap "$SNAP"
case $D in "$SNAPS"/?*) ;; *) die "refusing to delete $D" ;; esac
rm -rf "$D"; say "deleted $D"
[ "$(cat "$SNAPS/CURRENT" 2>/dev/null)" != "$(basename "$D")" ] || rm -f "$SNAPS/CURRENT"
df -h --output=avail,target "$QB" | tail -1
EOF
}
# snapshot-delete <id|name>: irreversible; the caller confirms first.
vm_snapshot_delete() { qm_root qm_body_snapshot_delete "SNAP=${1:?snapshot-delete <snapshot id|name>}"; }

qm_body_snapmeta() {
  qm_snap_fn
  cat <<'EOF'
if [ -z "$SNAP" ]; then SNAP=$(cat "$SNAPS/CURRENT" 2>/dev/null) || die "no current snapshot; name one"; fi
resolve_snap "$SNAP"
echo "id=$(basename "$D")"; cat "$D/meta.txt"
EOF
}

# ---- not applicable ----
vm_bootorder()      { qm_na bootorder "the stage decides: install boots the media, start boots the target"; }

# ---- second disk: hot-plug an NVMe into the empty root port hp1 ----
# The disk is a sparse raw file in the VM directory; nothing touches the host's own disks.
# One extra disk at a time (one root port). It is gone after the next stop/start or restore.
qm_body_nvme() {
  cat <<'EOF'
need_running
SOCK=$QB/monitor.sock; IMG=$QB/disk2.img
[ -S "$SOCK" ] || die "no HMP socket $SOCK: stop and start the VM once"
pgrep -af "@QBIN@.*$W/" | grep -q 'pcie-root-port,id=hp1' \
  || die "the VM has no hot-plug root port (started with ARX_QEMU_HOTPLUG empty, or before this feature); stop and start it once"
# hmp <command>...: run HMP commands and print each reply (the line-editor echo is dropped).
hmp() {
  python3 -I - "$SOCK" "$@" <<'PY'
import re, socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(15)
def prompt():
    buf = b""
    while not buf.rstrip().endswith(b"(qemu)"):
        chunk = s.recv(65536)
        if not chunk: break
        buf += chunk
    return re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", buf.decode(errors="replace")).replace("\r", "")
prompt()
for c in sys.argv[2:]:
    s.sendall(c.encode() + b"\n")
    lines = [l for l in prompt().split("\n") if l.strip() and "(qemu)" not in l and c not in l]
    print("> " + c + "".join("\n  " + l for l in lines))
    time.sleep(0.3)
PY
}
case $OP in
add)
  [ -e "$IMG" ] && die "$IMG exists (a second disk is plugged or was left behind); del-nvme first"
  say "free in $QB: $(df -h --output=avail "$QB" | tail -1)"
  qemu-img create -f raw "$IMG" "${SIZE_MB}M" >/dev/null || die "qemu-img create failed"
  hmp "drive_add 0 if=none,id=disk2,format=raw,file=$IMG" \
      "device_add nvme,id=nvme2,drive=disk2,serial=arx-qemu-disk2,bus=hp1" "info block disk2"
  say "plugged $IMG (${SIZE_MB}M) as nvme2 at $(date +%T)" ;;
del)
  # device_del asks the guest to release the slot (pciehp); the drive goes with the device.
  hmp "device_del nvme2"
  for i in $(seq 1 15); do hmp "info pci" | grep -q '"nvme2"' || break; sleep 2; done
  hmp "info pci" | grep -q '"nvme2"' && die "nvme2 still present after 30s (guest did not release it)"
  rm -f "$IMG"; say "unplugged nvme2 at $(date +%T), removed $IMG" ;;
esac
EOF
}
# add-nvme [sizeMB]: hot-plug a sparse NVMe disk (default 20480 MB); the guest sees nvme1n1.
vm_add_nvme() { qm_root qm_body_nvme OP=add "SIZE_MB=${1:-20480}"; }
# del-nvme: hot-unplug it and delete its file.
vm_del_nvme() { qm_root qm_body_nvme OP=del; }
vm_net_shared()      { qm_na net-shared "always user-mode networking (NAT through the host)"; }
vm_memsize()         { qm_na memsize "set ARX_QEMU_MEM before start/install"; }

# ---- vTPM ----

qm_body_tpm_cat() {
  cat <<'EOF'
our_qemu && die "stop the VM first"
pgrep -f "tpmstate dir=$TPMD" >/dev/null && die "swtpm on $TPMD is running"
[ -f "$PERM" ] || die "no TPM state at $PERM"
echo "__SHA=$(tpmsha)__"; echo "__B64_BEGIN__"; base64 -w0 "$PERM"; echo; echo "__B64_END__"
EOF
}
# tpm-backup <local dir>: copy the host's current state (VM stopped) to a local 600 file.
vm_tpm_backup() {
  local dir="${1:?tpm-backup <dir>}" out sha f
  out=$(qm_root qm_body_tpm_cat) || { echo "$out" | grep -v '^[A-Za-z0-9+/=]\{60,\}$' >&2; return 1; }
  sha=$(echo "$out" | sed -n 's/^__SHA=\(.*\)__$/\1/p')
  mkdir -p "$dir"; chmod 700 "$dir"; f="$dir/tpm2-00.permall"
  ( umask 077; echo "$out" | sed -n '/^__B64_BEGIN__$/,/^__B64_END__$/p' | sed '1d;$d' | base64 -d > "$f" ) || return 1
  [ "$(shasum -a 256 "$f" | cut -c1-16)" = "$sha" ] || qm_die "copy of $f does not match the host sha $sha"
  echo "$(date '+%F %T') $(qm_addr):$QM_TPM_DIR sha16=$sha" | tee "$dir/hashes.txt"
}

qm_body_tpm_check() { echo 'echo "host=$(tpmsha) swtpm=$(pgrep -f "tpmstate dir=$TPMD" >/dev/null && echo running || echo stopped)"'; }
# tpm-check: host state sha vs the sops copy. A difference after any run is normal (swtpm writes
# volatile state back on stop); install restores the sops copy before flashing.
vm_tpm_check() {
  local want got; want=$(qm_want_sha) || exit 1
  got=$(qm_root qm_body_tpm_check) || exit 1
  echo "$got sops=$want"
  case "$got" in "host=$want "*) echo "same as version control" ;; *) echo "differs from version control" ;; esac
}

qm_body_tpm_restore() {
  cat <<'EOF'
our_qemu && die "stop the VM first"
tpm_qemu && die "a QEMU is attached to $TPMD"
stop_idle_swtpm
restore_tpm
EOF
}
# Shared by tpm-restore and install: back up the current state, then write the sops copy.
qm_restore_fn() {
  cat <<'EOF'
restore_tpm() {
  [ -n "$WANT_SHA" ] && [ -n "$TPMB64" ] || die "no version-controlled TPM state given"
  if [ "$(tpmsha)" = "$WANT_SHA" ]; then say "tpm state already matches version control ($WANT_SHA)"; unset TPMB64; return 0; fi
  install -d -m 700 "$TPMD"
  ( umask 077; printf '%s' "$TPMB64" | base64 -d > "$PERM.tmp" ); unset TPMB64
  [ "$(sha256sum < "$PERM.tmp" | cut -c1-16)" = "$WANT_SHA" ] || { rm -f "$PERM.tmp"; die "decoded state does not match $WANT_SHA"; }
  if [ -f "$PERM" ]; then bk="$PERM.bak-$(date +%Y%m%d-%H%M%S)"; cp -p "$PERM" "$bk"; say "backed up $(tpmsha) to $bk"; fi
  mv "$PERM.tmp" "$PERM"
  say "restored tpm state from version control: $(tpmsha)"
}
EOF
}
qm_body_tpm_restore_all() { qm_restore_fn; qm_body_tpm_restore; }
vm_tpm_restore() {
  [ "${1:-}" = --yes ] || qm_die "tpm-restore overwrites the host's TPM state (after a backup); pass --yes"
  qm_tpm_inputs
  qm_root qm_body_tpm_restore_all "WANT_SHA=$QM_TPM_WANT" "TPMB64=$QM_TPM_B64"
}

# ---- install: flasher stage + flash + poweroff (the boot stage is `start`) ----

qm_body_install() {
  qm_restore_fn
  cat <<'EOF'
[ -f "$REPO/hack/qemu-device.sh" ] || die "no $REPO/hack/qemu-device.sh"
[ -f "$MEDIA" ] || die "no flasher media at $MEDIA"
our_qemu && die "VM running; stop it first"
tpm_qemu && die "a QEMU is attached to $TPMD"
stop_idle_swtpm
restore_tpm
check_ports "$P_SSH" "$P_MGR"
fifo_holder
LOG=$W/serial-install.log
# Stop the flasher on any failure after it started: poweroff from its shell once the prompt was
# seen, kill otherwise (typing at GRUB would edit the menu).
PROMPT=0
bail() {
  say "ABORT: $*"
  if [ "$PROMPT" = 1 ]; then send 'poweroff -f'; wait_gone "@QBIN@.*$W/" 90; fi
  pkill -f "@QBIN@.*$W/"; wait_gone "@QBIN@.*$W/" 30
  wait_gone "tpmstate dir=$TPMD" 15; exit 1
}
# Explicit --hostfwd: the default set includes 49502, which the host's own manager holds.
setsid nohup env ARX_DEVICE_WORKDIR="$W" ARX_DEVICE_TPM_DIR="$TPMD" \
  bash "$REPO/hack/qemu-device.sh" install --yes --media "$MEDIA" --platform "$PLATFORM" \
  --channel "$CHANNEL" --vendor-sn "$SN" --mem "$MEM" --smp "$SMP" --target-size "$TSIZE" \
  --hostfwd "tcp::$P_SSH-:22" --hostfwd "tcp::$P_MGR-:49502" \
  < "$FIFO" > "$QB/install.out" 2>&1 &
say "install stage launched"
# qemu-device.sh copies the medium (about 16 GB) before it starts QEMU; wait for that.
for _ in $(seq 120); do our_qemu && break; pgrep -f "qemu-device.sh install" >/dev/null || break; sleep 5; done
tail -15 "$QB/install.out" | clean | cut -c1-220
our_qemu || die "QEMU did not start (see $QB/install.out)"
# The serial log was truncated when QEMU opened it, so the new stage starts at byte 1.
# Never type before the root prompt: keys at GRUB stop or edit the menu.
waitfor "$LOG" 'root@[^ ]*[:#]|^root@|# *$' 1 600 || bail "no root prompt on the flasher"
PROMPT=1; sleep 5
o=$(( $(size "$LOG") + 1 )); send 'echo __READY_$((40+2))__'
waitfor "$LOG" '__READY_42__' "$o" 120 || bail "flasher shell did not answer"
o=$(( $(size "$LOG") + 1 )); send 'arx-os-installer --version; lsblk -dpno NAME,SIZE,TYPE; echo __RC_PRE=$?__'
waitfor "$LOG" '__RC_PRE=[0-9]+__' "$o" 120
since "$LOG" "$o" | tail -8
if [ -n "$INSTALLER_VERSION" ] && ! since "$LOG" "$o" | grep -v 'arx-os-installer --version' | grep -qF "$INSTALLER_VERSION"; then
  bail "installer on the media is not $INSTALLER_VERSION"
fi
o=$(( $(size "$LOG") + 1 ))
send "arx-os-installer flash --target /dev/nvme0n1 --skip-slot-check --channel $CHANNEL --manifest $MANIFEST --yes ${FORCE:+--force}; echo __RC_FLASH=\$?__"
say "flash sent (manifest $MANIFEST${FORCE:+, --force})"
waitfor "$LOG" '__RC_FLASH=[0-9]+__' "$o" 3600; rc=$?
since "$LOG" "$o" | grep -aE 'manifest|Platform|OS |Enrol|Seed|rror|__RC_FLASH' | cut -c1-240 | tail -30
[ $rc = 0 ] || bail "flash did not finish (rc=$rc)"
since "$LOG" "$o" | grep -aq 'already contains data' && bail "the target already has an install; rerun with --force"
since "$LOG" "$o" | grep -aq '__RC_FLASH=0__' || bail "flash failed"
since "$LOG" "$o" | grep -aqF "Opening manifest arx_$MANIFEST.bin" || bail "manifest did not resolve to $MANIFEST"
say "flash ok"
send 'sync; poweroff -f'
wait_gone "@QBIN@.*$W/" 90 || { say "killing flasher QEMU"; pkill -f "@QBIN@.*$W/"; }
wait_gone "@QBIN@.*$W/" 30 || die "flasher QEMU still running"
wait_gone "tpmstate dir=$TPMD" 15 || { say "swtpm left after install, stopping"; pkill -f "tpmstate dir=$TPMD"; }
say "installed; tpm state sha now $(tpmsha) (written back by swtpm; same EK). Next: arx-vm start"
EOF
}
# install --manifest <version> [--force] [--installer-version <v>]
vm_install() {
  local manifest="" force="" iv=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --manifest) manifest="${2:-}"; shift 2 ;;
      --force) force=1; shift ;;
      --installer-version) iv="${2:-}"; shift 2 ;;
      *) qm_die "install: unknown argument $1" ;;
    esac
  done
  [ -n "$manifest" ] || qm_die "install needs --manifest <platform version> (never let the channel pick)"
  case "$manifest$iv" in *[!0-9A-Za-z.+-]*) qm_die "install: version contains unexpected characters" ;; esac
  qm_tpm_inputs
  qm_root qm_body_install "MANIFEST=$manifest" "FORCE=$force" "INSTALLER_VERSION=$iv" \
    "WANT_SHA=$QM_TPM_WANT" "TPMB64=$QM_TPM_B64"
}

# ---- console (serial FIFO) ----
# Each call is one SSH + one sudo on the host: fine for a few keys, use run-job for real work.

qm_body_send() {
  cat <<'EOF'
need_running
printf "$FMT" "$TEXT" > "$FIFO"
EOF
}
con_type() { qm_root qm_body_send "FMT=%s" "TEXT=$1"; }
con_line() { qm_root qm_body_send 'FMT=%s\n' "TEXT=$1"; }
# Named key -> printf format of the bytes a serial terminal sends.
# The result is a printf FORMAT (backslash escapes kept literal here, expanded on the host).
qm_keyseq() {
  local s=""
  case "$1" in
    enter) s='\n' ;; tab) s='\t' ;; esc) s='\033' ;; space) s=' ' ;; backspace) s='\177' ;;
    up) s='\033[A' ;; down) s='\033[B' ;; right) s='\033[C' ;; left) s='\033[D' ;;
    home) s='\033[H' ;; end) s='\033[F' ;; insert) s='\033[2~' ;; delete|del) s='\033[3~' ;;
    pageup|pgup) s='\033[5~' ;; pagedown|pgdn) s='\033[6~' ;;
    f1) s='\033OP' ;; f2) s='\033OQ' ;; f3) s='\033OR' ;; f4) s='\033OS' ;;
    f5) s='\033[15~' ;; f6) s='\033[17~' ;; f7) s='\033[18~' ;; f8) s='\033[19~' ;;
    f9) s='\033[20~' ;; f10) s='\033[21~' ;; f11) s='\033[23~' ;; f12) s='\033[24~' ;;
    ctrl-c) s='\003' ;; ctrl-d) s='\004' ;; ctrl-l) s='\014' ;; ctrl-u) s='\025' ;; ctrl-z) s='\032' ;;
    ctrl-a) s='\001a' ;;   # Ctrl-A is the QEMU mux escape; Ctrl-A a sends one to the guest
  esac
  printf '%s' "$s"
}
con_key() {
  local s; s=$(qm_keyseq "$1")
  if [ -n "$s" ]; then qm_root qm_body_send "FMT=$s" "TEXT="
  elif [ ${#1} -eq 1 ]; then qm_root qm_body_send "FMT=%s" "TEXT=$1"
  else qm_die "unknown key $1"; fi
}

qm_body_cap() { echo 'LOG=$(cur_log); [ -f "$LOG" ] || LOG=$W/serial-boot.log; echo "## $LOG $(size "$LOG") bytes"; tail -c "$BYTES" "$LOG" | clean | grep -av "^\s*$"'; }
# cap <file.txt|-|file.png>: the serial console as text; a .png path captures the VGA console instead.
con_cap() {
  case "$1" in *.png) vm_screen "$1"; return ;; *.jpg) qm_die "screenshots are PNG only" ;; esac
  if [ "$1" = - ]; then qm_root qm_body_cap "BYTES=${ARX_QEMU_CAP_BYTES:-6000}"
  else qm_root qm_body_cap "BYTES=${ARX_QEMU_CAP_BYTES:-6000}" > "$1" && echo "$1"; fi
}

# ---- VGA console (tty1..tty6) through the dedicated HMP socket ----
# Measured: QEMU's sendkey reaches the guest's PS/2 keyboard (i8042 IRQ 1 counts 4 per arrow key,
# the arx-console cursor moves, ctrl-alt-f6 shows the tty6 getty); screendump gives the active VT.
# The distro QEMU rejects "screendump -f png", so the PPM is converted with the Python stdlib.
qm_body_vga() {
  cat <<'EOF'
need_running
SOCK=$QB/monitor.sock
[ -S "$SOCK" ] || die "no HMP socket $SOCK: the VM was started before this feature; stop and start it once"
# hmp <command>...: run HMP commands; prints nothing (callers print what they need).
hmp() {
  python3 -I - "$SOCK" "$@" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(15)
def prompt():
    buf = b""
    while not buf.rstrip().endswith(b"(qemu)"):
        chunk = s.recv(65536)
        if not chunk: break
        buf += chunk
prompt()
for c in sys.argv[2:]:
    s.sendall(c.encode() + b"\n"); prompt(); time.sleep(0.3)
PY
}
# type_text <text>: one sendkey per character (US layout) plus Enter; never echoes the text.
type_text() {
  TXT="$1" python3 -I - "$SOCK" <<'PY'
import os, socket, sys, time
plain = {'-':'minus','=':'equal','[':'bracket_left',']':'bracket_right',';':'semicolon',"'":'apostrophe',
         '`':'grave_accent','\\':'backslash',',':'comma','.':'dot','/':'slash',' ':'spc'}
shifted = {'!':'1','@':'2','#':'3','$':'4','%':'5','^':'6','&':'7','*':'8','(':'9',')':'0','_':'minus','+':'equal',
           '{':'bracket_left','}':'bracket_right',':':'semicolon','"':'apostrophe','~':'grave_accent','|':'backslash',
           '<':'comma','>':'dot','?':'slash'}
def key(c):
    if c.islower() or c.isdigit(): return c
    if c.isupper(): return 'shift-' + c.lower()
    if c in plain: return plain[c]
    if c in shifted: return 'shift-' + shifted[c]
    raise SystemExit("unsupported character (not printed)")
keys = [key(c) for c in os.environ["TXT"]] + ['ret']
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.settimeout(15)
def prompt():
    buf = b""
    while not buf.rstrip().endswith(b"(qemu)"):
        chunk = s.recv(65536)
        if not chunk: break
        buf += chunk
prompt()
for k in keys:
    s.sendall(("sendkey " + k + "\n").encode()); prompt(); time.sleep(0.15)
print(f"typed {len(keys) - 1} characters + Enter")
PY
}
shot() {
  local p="$QB/screen.ppm" f="$QB/screen.png"; rm -f "$p" "$f"
  sleep "${SHOT_DELAY:-1}"; hmp "screendump $p"
  local i; for i in $(seq 1 20); do [ -s "$p" ] && break; sleep 0.5; done
  [ -s "$p" ] || die "screendump wrote nothing"
  python3 -I - "$p" "$f" <<'PY'
import struct, sys, zlib
data = open(sys.argv[1], 'rb').read(); fields, pos = [], 0
while len(fields) < 4:
    while data[pos:pos+1].isspace(): pos += 1
    end = pos
    while not data[end:end+1].isspace(): end += 1
    fields.append(data[pos:end]); pos = end
pos += 1; w, h = int(fields[1]), int(fields[2]); px = data[pos:pos + w * h * 3]
raw = b''.join(b'\x00' + px[y*w*3:(y+1)*w*3] for y in range(h))
def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[2], 'wb').write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
                              + chunk(b'IDAT', zlib.compress(raw, 9)) + chunk(b'IEND', b''))
PY
  rm -f "$p"; echo "__PNG_BEGIN__"; base64 -w0 "$f"; echo; echo "__PNG_END__"; rm -f "$f"
}
case $OP in
keys) read -r -a K <<< "$KEYS"; for k in "${K[@]}"; do hmp "sendkey $k"; done; say "sent ${#K[@]} key(s)" ;;
type) type_text "$TXT" ;;
shot) shot ;;
login)
  # One getty login on tty$VT: the same strict guard as the serial login, then user and password.
  [ -n "$OWNER_PW" ] || die "login needed but ARX_VM_OWNER_PW is not set"
  for i in $(seq 1 13); do
    oc=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://127.0.0.1:$P_HTTP/oauth2/login")
    [ "$oc" = 200 ] || die "guest /oauth2/login answers $oc, not 200 for 2 minutes (oauth2 not settled); not sending a password"
    [ "$i" = 13 ] || sleep 10
  done
  for i in 1 2 3; do
    vc=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST "http://127.0.0.1:$P_HTTP/api/v1/auth/verify")
    [ "$vc" = 400 ] || die "guest auth/verify answers $vc, not 400; not sending a password"
    sleep 3
  done
  hmp "sendkey ctrl-alt-f$VT"; sleep 2
  type_text "$LOGIN_USER"; sleep 2
  type_text "$OWNER_PW"; unset OWNER_PW
  say "credentials typed on tty$VT at $(date -u +%FT%TZ)"; sleep 6 ;;
*) die "unknown OP $OP" ;;
esac
EOF
}
# Keys use QEMU names (sendkey); a few arx-vm names are mapped: enter, space, escape.
qm_qkey() { case "$1" in enter) echo ret ;; space) echo spc ;; escape) echo esc ;; *) echo "$1" ;; esac; }
# vt <N>: switch the VGA console to ttyN (ctrl-alt-fN).
con_vt() { qm_root qm_body_vga OP=keys "KEYS=ctrl-alt-f${1:?vt <N>}"; }
# screen <file.png>: capture the active VT (tty1 arx-console, tty6 getty, ...).
vm_screen() {
  local out="${1:?screen <file.png>}" tmp
  tmp=$(qm_root qm_body_vga OP=shot) || { echo "$tmp" >&2; exit 1; }
  sed -n '/^__PNG_BEGIN__$/,/^__PNG_END__$/p' <<<"$tmp" | sed '1d;$d' | base64 -d > "$out" || qm_die "no screenshot"
  echo "$out"
}
# tty-key <key>...: QEMU key names (down, up, ret, esc, tab, spc, f1, ctrl-c, shift-a, ...).
vm_tty_key() {
  [ $# -gt 0 ] || qm_die "tty-key <key>..."
  local k ks=""; for k in "$@"; do ks="$ks $(qm_qkey "$k")"; done
  qm_root qm_body_vga OP=keys "KEYS=${ks# }"
}
# tty-type <text>: types text plus Enter on the active VT (not for secrets: use tty-login).
vm_tty_type() { qm_root qm_body_vga OP=type "TXT=${1:?tty-type <text>}"; }
# tty-login [N]: one owner login on the ttyN getty (default 6). Counts as a console login: one
# attempt, the strict guard first, and a failure marks console-login-failed (shared with run-job).
# The result is read from the guest journal over key SSH when available, else from a screenshot.
vm_tty_login() {
  local vt="${1:-6}" st fail since res rc=0
  st=$(qm_state) || exit 1; fail="$st/console-login-failed"
  [ ! -e "$fail" ] || qm_die "an earlier console login/sudo failed ($(cat "$fail")); not retrying. Check by hand, then rm $fail"
  since=$(date -u '+%F %T')
  qm_root qm_body_vga OP=login "VT=$vt" "LOGIN_USER=${ARX_VM_OWNER:-ardge}" "OWNER_PW=${ARX_VM_OWNER_PW:-}" || return $?
  res=$(vm_guest_ssh "journalctl --since '$since UTC' --no-pager -o cat | grep -oE 'terminal=/dev/tty$vt res=(success|failed)' | tail -1" 2>/dev/null) || true
  case "$res" in
    *res=success) echo "tty$vt login: success" ;;
    *res=failed)  echo "$(date '+%F %T') tty$vt login rejected" > "$fail"; echo "tty$vt LOGIN FAILED (one attempt; stop)"; rc=98 ;;
    *) vm_screen "$st/tty$vt-login.png" >/dev/null
       echo "tty$vt login: result unknown (no guest key SSH); look at $st/tty$vt-login.png and, if it failed, record it: echo failed > $fail" ;;
  esac
  return "$rc"
}

# ---- run-job: one serial login (if needed) + sudo -i, then a script fetched over HTTP ----

qm_body_job() {
  cat <<'EOF'
LOG=$W/serial-boot.log
need_running
grep -q install <<<"$(cur_log)" && die "the flasher is running, not the installed OS"
o=$(( $(size "$LOG") + 1 )); send ''
sleep 3; state=$(since "$LOG" "$o" | grep -aE 'login:|Password:|\$ *$|# *$' | tail -1)
say "console state: ${state:-unknown}"
case $state in
*'#'*) say "root shell already open" ;;
*'$'*) ;;
*Password:*) die "console waits for a password; not sending one blind" ;;
*login:*)
  [ -n "$OWNER_PW" ] || die "login needed but ARX_VM_OWNER_PW is not set"
  # PAM checks the password through core's auth/verify; while core is down every login fails.
  # verify alone is not enough: it answers 400 before the oauth2 server is up, and arx-pam-oauth
  # only succeeds once it is. GET /oauth2/login answers 502 while oauth2 is down, 200 once it is up,
  # and the PAM webhook path can still fail for a while after the first 200: require 200 for 2 minutes.
  for i in $(seq 1 13); do
    oc=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://127.0.0.1:$P_HTTP/oauth2/login")
    [ "$oc" = 200 ] || die "guest /oauth2/login answers $oc, not 200 for 2 minutes (oauth2 not settled); not sending a password"
    [ "$i" = 13 ] || sleep 10
  done
  for i in 1 2 3; do
    vc=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST "http://127.0.0.1:$P_HTTP/api/v1/auth/verify")
    [ "$vc" = 400 ] || die "guest auth/verify answers $vc, not 400; not sending a password"
    sleep 3
  done
  o=$(( $(size "$LOG") + 1 )); send 'ardge'
  waitfor "$LOG" 'Password:' "$o" 30 || die "no password prompt"
  o=$(( $(size "$LOG") + 1 )); printf '%s\n' "$OWNER_PW" > "$FIFO"
  waitfor "$LOG" '\$ *$|Login incorrect|login:' "$o" 60
  since "$LOG" "$o" | grep -aqE 'Login incorrect' && { say "LOGIN FAILED (one attempt; stop)"; exit 98; }
  since "$LOG" "$o" | grep -aqE '\$ *$' || die "no shell prompt after login"
  say "logged in as ardge" ;;
*) die "unknown console state" ;;
esac
if ! since "$LOG" "$o" | tail -1 | grep -qE '# *$'; then
  o=$(( $(size "$LOG") + 1 )); send 'sudo -i'
  waitfor "$LOG" 'password for|# *$' "$o" 30
  if since "$LOG" "$o" | grep -aqE 'password for'; then
    [ -n "$OWNER_PW" ] || { printf '\003' > "$FIFO"; die "sudo wants a password but ARX_VM_OWNER_PW is not set"; }
    o2=$(( $(size "$LOG") + 1 )); printf '%s\n' "$OWNER_PW" > "$FIFO"
    waitfor "$LOG" '# *$|Sorry, try again' "$o2" 60
    since "$LOG" "$o2" | grep -aqE 'Sorry' && { printf '\003' > "$FIFO"; say "SUDO FAILED (stop)"; exit 98; }
  fi
  since "$LOG" "$o" | grep -aqE '# *$' || die "no root prompt"
  say "root shell"
fi
unset OWNER_PW
send 'dmesg -n 1; stty -echo; export PS1="# "'
sleep 2
[ -n "$JOB_B64" ] || { say "root shell ready, no job"; exit 0; }
# Long serial input drops characters, so the job travels over HTTP: a short-lived server on the
# host loopback, which the guest reaches as 10.0.2.2 through QEMU user networking.
SRV=$QB/serve; mkdir -p -m 700 "$SRV"
printf '%s' "$JOB_B64" | base64 -d > "$SRV/job.sh"
sum=$(sha256sum < "$SRV/job.sh" | cut -c1-16)
timeout $((JOB_WAIT + 120)) python3 -m http.server "$P_JOB" --bind 127.0.0.1 --directory "$SRV" >/dev/null 2>&1 &
sleep 2
tag=J$(date +%H%M%S)
o=$(( $(size "$LOG") + 1 ))
send "curl -s -o /root/job.sh http://10.0.2.2:$P_JOB/job.sh; if [ \"\$(sha256sum < /root/job.sh | cut -c1-16)\" = $sum ]; then bash /root/job.sh > /root/job.out 2>&1; echo __${tag}_RC=\$?__; else echo BADSUM > /root/job.out; echo __${tag}_RC=BADSUM__; fi; echo __${tag}_BEGIN__; cat /root/job.out; echo __${tag}_END__"
waitfor "$LOG" "^__${tag}_END__" "$o" "$JOB_WAIT" || say "job did not finish within ${JOB_WAIT}s (it keeps running in the guest; read /root/job.out later)"
since "$LOG" "$o" | grep -a "^__${tag}_RC"
since "$LOG" "$o" | sed -n "/^__${tag}_BEGIN__/,/^__${tag}_END__/p"
send 'stty echo'
pkill -f "http.server $P_JOB" 2>/dev/null; rm -f "$SRV/job.sh"
EOF
}
# run-job [<script> [wait s]]: without a script it only opens the root shell.
vm_run_job() {
  local script="${1:-}" wait="${2:-600}" st fail b64="" rc=0
  st=$(qm_state) || exit 1; fail="$st/console-login-failed"
  [ ! -e "$fail" ] || qm_die "an earlier console login/sudo failed ($(cat "$fail")); not retrying. Check by hand, then rm $fail"
  if [ -n "$script" ]; then
    [ -f "$script" ] || qm_die "no script $script"
    b64=$(base64 < "$script" | tr -d '\n')
  fi
  qm_root qm_body_job "OWNER_PW=${ARX_VM_OWNER_PW:-}" "JOB_B64=$b64" "JOB_WAIT=$wait" || rc=$?
  [ "$rc" != 98 ] || echo "$(date '+%F %T') console login/sudo rejected" > "$fail"
  return "$rc"
}

# ---- init through the guest manager API (from here, straight to host:manager port) ----

# init status | progress | deploy --yes
vm_init() {
  local m st body mark
  m="http://$(qm_addr):$QM_P_MGR/api/v1" || exit 1
  case "${1:-}" in
    status)   curl -s -m 20 -w '\nHTTP %{http_code}\n' "$m/cluster/status" ;;
    progress) curl -s -m 20 -w '\nHTTP %{http_code}\n' "$m/cluster/deploy/progress" ;;
    deploy)
      [ "${2:-}" = --yes ] || qm_die "init deploy initializes the device; pass --yes"
      [ -n "${ARX_VM_OWNER_PW:-}" ] || qm_die "set ARX_VM_OWNER_PW (owner ardge's password)"
      mark="$(qm_state)/init-deployed"
      [ ! -e "$mark" ] || qm_die "deploy already sent ($(cat "$mark")); after a reinstall remove $mark"
      st=$(curl -s -m 20 "$m/cluster/status") || qm_die "cluster/status unreachable"
      # Registry proxy as on real devices: every system-default registry through proxy.ardge.me.
      body=$(ST="$st" python3 -c '
import json, os, sys
d = json.loads(os.environ["ST"])["data"]; n = d.get("node", d)
host = n["hostname"]
ifs = [i for i in (n.get("network") or {}).get("interfaces", []) if i.get("name") != "lo"]
up = [i for i in ifs if i.get("gateway") and i.get("ipv4")] or ifs
iface = up[0]["name"]
print("hostname=%s iface=%s" % (host, iface), file=sys.stderr)
mirrors = [{"registry": r, "mirrorUrl": "https://proxy.ardge.me"}
           for r in ("docker.io", "gcr.io", "ghcr.io", "nvcr.io", "quay.io", "registry.k8s.io")]
print(json.dumps({"commonConfig": {"timezone": "Asia/Taipei", "ntpServer": "time.cloudflare.com",
  "user": {"username": "ardge", "password": os.environ["ARX_VM_OWNER_PW"]}, "registryMirrors": mirrors},
  "nodesConfig": [{"target": host, "hostname": host,
    "networkSetting": [{"name": iface, "auto": True, "isDefaultRoute": True}]}]}))') \
        || qm_die "could not build the deploy body from cluster/status"
      echo "sent $(date '+%F %T')" > "$mark"
      printf '%s' "$body" | curl -s -m 60 -H 'Content-Type: application/json' --data-binary @- \
        -w '\nHTTP %{http_code}\n' "$m/cluster/deploy" ;;
    *) qm_die "init status | progress | deploy --yes" ;;
  esac
}

# ---- cleanup ----

qm_body_purge_media() {
  cat <<'EOF'
pgrep -af "@QBIN@.*$W/" | grep -q "$W/media.img" && die "the flasher is running"
for f in "$MEDIA" "$W/media.img"; do [ -e "$f" ] && { rm -f "$f"; say "removed $f"; }; done
ls "$REPO"/dist/*.img 2>/dev/null && say "other images still in $REPO/dist (not removed)"
exit 0
EOF
}
# purge-media --yes: delete the flasher media (it carries the line credentials) on the host.
vm_purge_media() {
  [ "${1:-}" = --yes ] || qm_die "purge-media deletes the flasher media on the host; pass --yes"
  qm_root qm_body_purge_media
}

# ---- verification jobs: scripts/jobs/<name>.sh run as root in the guest through run-job ----
# Parameters are prepended to a temporary copy as NAME=value lines. All jobs are read-only except
# upgrade-watch, which writes its recorder and log under /var/tmp.

QM_JOBS="$HERE/jobs"
# qm_job <job> <wait s> [NAME=value ...]
qm_job() {
  local job="$1" wait="$2" kv rc=0; shift 2
  [ -f "$QM_JOBS/$job.sh" ] || qm_die "no job $QM_JOBS/$job.sh"
  QM_JOB_TMP=$(mktemp "${TMPDIR:-/tmp}/arx-vm-job.XXXXXX") || exit 1
  trap 'rm -f "$QM_JOB_TMP"' EXIT
  {
    echo '#!/bin/bash'
    for kv in "$@"; do printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"; done
    cat "$QM_JOBS/$job.sh"
  } > "$QM_JOB_TMP"
  vm_run_job "$QM_JOB_TMP" "$wait" || rc=$?
  return "$rc"
}

# upgrade-watch start [--tag <t>] [--minutes <n>] [--interval <s>] | stop [--tag <t>] | summary [--tag <t>]
vm_upgrade_watch() {
  local action="${1:-}" tag=upgrade minutes=90 interval=5
  case "$action" in start|stop|summary) shift ;; *) qm_die "upgrade-watch start|stop|summary [--tag <t>] [--minutes <n>] [--interval <s>]" ;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --tag) tag="${2:-}"; shift 2 ;;
      --minutes) minutes="${2:-}"; shift 2 ;;
      --interval) interval="${2:-}"; shift 2 ;;
      *) qm_die "upgrade-watch: unknown argument $1" ;;
    esac
  done
  case "$tag" in ''|*[!A-Za-z0-9._-]*) qm_die "--tag may only use A-Z a-z 0-9 . _ -" ;; esac
  case "$minutes$interval" in *[!0-9]*) qm_die "--minutes/--interval must be numbers" ;; esac
  qm_job upgrade-watch 300 "ACTION=$action" "TAG=$tag" "MINUTES=$minutes" "INTERVAL=$interval"
}

# check flux|pulls|db|otel|baseline|checkpoint [--since <RFC3339>] [--user <name>]
#       [--want-migrations "<v1 v2 ...>"] [--loki <regex>] [--wait <s>]
vm_check() {
  local what="${1:-}" since="" user="" want="" loki="" wait=600
  case "$what" in flux|pulls|db|otel|baseline|checkpoint) shift ;;
    *) qm_die "check flux|pulls|db|otel|baseline|checkpoint [--since <RFC3339>] [--user <name>] [--want-migrations \"<list>\"] [--loki <regex>] [--wait <s>]" ;;
  esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --since) since="${2:-}"; shift 2 ;;
      --user) user="${2:-}"; shift 2 ;;
      --want-migrations) want="${2:-}"; shift 2 ;;
      --loki) loki="${2:-}"; shift 2 ;;
      --wait) wait="${2:-}"; shift 2 ;;
      *) qm_die "check: unknown argument $1" ;;
    esac
  done
  qm_job "check-$what" "$wait" "SINCE=$since" "TEST_USER=$user" "WANT_MIGRATIONS=$want" "LOKI_REGEX=$loki" \
    "EXPECT_VERSION=${QM_EXPECT_VERSION:-}" "EXPECT_REG_SHA=${QM_EXPECT_REG_SHA:-}"
}

# ---- web API as the owner (cookie jar per host/VM, 600) ----

qm_web() { echo "http://$(qm_addr):$QM_P_HTTP"; }
# GET /oauth2/login must answer 200 before any password is sent: while oauth2 is down it answers
# 502, auth/verify already answers 400 and a cookie-less API call already answers 401.
# The PAM/login path can still fail for a while after the first 200, so it must stay 200 for 2 minutes.
qm_oauth2_up() {
  local c i
  for i in $(seq 1 13); do
    c=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$1/oauth2/login" || true)
    [ "$c" = 200 ] || { echo "arx-vm(qemu): $1/oauth2/login answers '$c', not 200 for 2 minutes (oauth2 not settled); not sending a password" >&2; return 1; }
    [ "$i" = 13 ] || sleep 10
  done
}
qm_jar() { echo "$(qm_state)/web.jar"; }
# web-login: OAuth login once as ardge. A failed attempt leaves a mark that blocks retries.
vm_web_login() {
  local st jar log base rt page csrf loc cb
  [ -n "${ARX_VM_OWNER_PW:-}" ] || qm_die "set ARX_VM_OWNER_PW (owner ardge's password)"
  st=$(qm_state) || exit 1; jar="$st/web.jar"; log="$st/web-login.log"; base=$(qm_web)
  ! grep -q FAILED "$log" 2>/dev/null || qm_die "an earlier web login failed ($(grep FAILED "$log" | tail -1)); not retrying. Check by hand, then rm $log"
  qm_oauth2_up "$base" || exit 1
  qm_verify_ready "$base" || exit 1
  echo "$(date '+%F %T') attempt" >> "$log"
  rm -f "$jar"; ( umask 077; : > "$jar" )
  rt='/oauth2/authorize?response_type=code&client_id=arx-api-client&redirect_uri=oauth2:///api/v1/auth/callback&scope=profile+offline_access&state=arxvm'"$(date +%s)"
  page=$(curl -s -m 20 -c "$jar" -b "$jar" -G "$base/oauth2/login" --data-urlencode "return_to=$rt" || true)
  csrf=$(printf '%s' "$page" | grep -oE "injectionCSRFToken *= *['\"][^'\"]+" | sed -E "s/.*['\"]//" || true)
  [ -n "$csrf" ] || { echo "$(date '+%F %T') no csrf token (web not ready?)" >> "$log"; qm_die "no csrf token on $base/oauth2/login (web not ready?); password not sent"; }
  # The password goes through stdin, never argv.
  loc=$(printf '%s' "$ARX_VM_OWNER_PW" | curl -s -m 20 -o /dev/null -w '%{http_code} %{redirect_url}' -c "$jar" -b "$jar" \
    "$base/oauth2/login" --data-urlencode username=ardge --data-urlencode "password@-" \
    --data-urlencode "csrf_token=$csrf" --data-urlencode "return_to=$rt" || true)
  case "$loc" in
    303*authorize*) echo "$(date '+%F %T') login ok" >> "$log" ;;
    *) echo "$(date '+%F %T') LOGIN FAILED ${loc%% *}" >> "$log"; qm_die "web login failed (HTTP ${loc%% *}); marked in $log, no retry" ;;
  esac
  cb=$(curl -s -m 20 -o /dev/null -w '%{redirect_url}' -c "$jar" -b "$jar" "${loc#* }" || true)
  curl -s -m 20 -o /dev/null -c "$jar" -b "$jar" "${cb/oauth2:\/\//$base}" || true
  curl -s -m 20 -b "$jar" -w '\nHTTP %{http_code}\n' "$base/api/v1/system/info"
}
# qm_api <path>: GET with the owner's cookie jar.
qm_api() {
  local jar; jar=$(qm_jar) || exit 1
  [ -s "$jar" ] || qm_die "not logged in to the web API; run: arx-vm web-login"
  curl -s -m 30 -b "$jar" -w '\nHTTP %{http_code}\n' "$(qm_web)/api/v1/$1"
}

# test-user create <name> --yes | get <name>
# create: role "member" (looked up by name), random password (letter+number+symbol, base64 as the
# API expects), never printed or stored. One create per name (mark).
vm_test_user() {
  local act="${1:-}" name="${2:-}" mark roles rid body
  case "$name" in ''|*[!a-z0-9._-]*) qm_die "test-user create <name> --yes | get <name>   (name: a-z 0-9 . _ -)" ;; esac
  [ -s "$(qm_jar)" ] || qm_die "not logged in to the web API; run: arx-vm web-login"
  case "$act" in
    get)
      qm_api "account/users?pageSize=1000" | NAME="$name" python3 -c '
import json, os, sys
raw = sys.stdin.read(); body, code = raw.rsplit("HTTP", 1)
print("HTTP" + code.strip())
d = json.loads(body).get("data") or {}
items = d.get("items", []) if isinstance(d, dict) else d
hit = [u for u in items if u.get("username") == os.environ["NAME"]]
print("users:", len(items), "match:", len(hit))
for u in hit: print(json.dumps(u, ensure_ascii=False, sort_keys=True))
sys.exit(0 if hit else 1)' ;;
    create)
      [ "${3:-}" = --yes ] || qm_die "test-user create adds a user on the device; pass --yes"
      mark="$(qm_state)/test-user-$name"
      [ ! -e "$mark" ] || qm_die "create of $name already sent ($(cat "$mark")); remove $mark to send again"
      roles=$(qm_api "account/roles?pageSize=1000") || exit 1
      rid=$(printf '%s' "$roles" | python3 -c '
import json, sys
raw = sys.stdin.read(); body = raw.rsplit("HTTP", 1)[0]
items = (json.loads(body).get("data") or {}).get("items", [])
ids = [r["id"] for r in items if r.get("name", "").lower() == "member"]
print(ids[0] if len(ids) == 1 else "")') || true
      [ -n "$rid" ] || qm_die "no unique role named member in GET /account/roles: $(printf '%s' "$roles" | tail -1)"
      body=$(NAME="$name" RID="$rid" python3 -c '
import base64, json, os, secrets, time
n = os.environ["NAME"]; ts = time.strftime("%Y-%m-%d %H:%M:%S %z")
# The API wants at least one letter, one number and one symbol, base64-encoded.
pw = base64.b64encode((secrets.token_urlsafe(24) + "Aa1!").encode()).decode()
print(json.dumps({"username": n, "email": n + "@example.com", "password": pw, "roleID": os.environ["RID"],
  "displayName": n + " " + ts, "description": "arx-vm test user (data-retention probe) created " + ts}))')
      echo "sent $(date '+%F %T %z') role=$rid" > "$mark"
      printf '%s' "$body" | curl -s -m 30 -b "$(qm_jar)" -H 'Content-Type: application/json' -H "$QM_SAME_ORIGIN" --data-binary @- \
        -w '\nHTTP %{http_code}\n' "$(qm_web)/api/v1/account/users" ;;
    *) qm_die "test-user create <name> --yes | get <name>" ;;
  esac
}

# fail2ban get | fail2ban off --yes: the device's login protection through the web API
# (/api/v1/security/protection, owner cookie). off sends {"enabled":false} and reads it back.
# Measured default: enabled=true maxAttempts=10 windowSeconds=300 banSeconds=86400.
vm_fail2ban() {
  local jar out; jar=$(qm_jar) || exit 1
  [ -s "$jar" ] || qm_die "not logged in to the web API; run: arx-vm web-login"
  case "${1:-}" in
    get) qm_api security/protection ;;
    off)
      [ "${2:-}" = --yes ] || qm_die "fail2ban off disables the device's login protection; pass --yes"
      printf '%s' '{"enabled":false}' | curl -s -m 30 -b "$jar" -X PUT -H 'Content-Type: application/json' \
        -H "$QM_SAME_ORIGIN" --data-binary @- -w '\nHTTP %{http_code}\n' "$(qm_web)/api/v1/security/protection"
      echo "--- read back"
      out=$(qm_api security/protection); echo "$out"
      printf '%s' "$out" | grep -qE '"enabled": *false' || qm_die "read-back does not show enabled=false"
      echo "fail2ban off (confirmed by read-back)" ;;
    *) qm_die "fail2ban get | fail2ban off --yes" ;;
  esac
}

# guest-ssh-key [<pub key file>]: as root over serial, put the controller's public key into the VM
# owner's ~/.ssh/authorized_keys (/home/<owner>/.ssh, 700/600, owned by the owner) and enable
# ssh.service (off by default after init). The VM only, never the KVM host. Key logins bypass
# arx-pam-oauth, so Fail2Ban does not count them.
vm_guest_ssh_key() {
  local pub="${1:-$HOME/.ssh/id_ed25519.pub}" key
  [ -f "$pub" ] || qm_die "no public key $pub"
  key=$(head -1 "$pub")
  case "$key" in ssh-*|ecdsa-*|sk-*) ;; *) qm_die "$pub does not look like an OpenSSH public key" ;; esac
  qm_job guest-ssh-key 120 "OWNER=${ARX_VM_OWNER:-ardge}" "PUBKEY=$key"
}

# guest-sudo-nopasswd --yes: OPTION, pending the user's decision (not part of the default flow).
# Writes /etc/sudoers.d/99-<owner>-nopasswd in the VM only, so SSH can run root checks.
vm_guest_sudo_nopasswd() {
  [ "${1:-}" = --yes ] || qm_die "guest-sudo-nopasswd is an option the user must approve first; pass --yes"
  qm_job guest-sudo-nopasswd 120 "OWNER=${ARX_VM_OWNER:-ardge}"
}

# guest-ssh <command...>: key-only SSH into the VM owner account through the host's forwarded
# port (BatchMode: never offers a password). Non-root unless guest-sudo-nopasswd was approved.
vm_guest_ssh() {
  [ $# -gt 0 ] || qm_die "guest-ssh <command...>"
  ssh -o BatchMode=yes -o PreferredAuthentications=publickey -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$(qm_state)/known_hosts" -p "$QM_P_SSH" "${ARX_VM_OWNER:-ardge}@$(qm_addr)" "$@"
}

# checkpoint [<snapshot id|name>] [--user <name>]: after a restore, compare the guest with what
# the snapshot recorded (default: the last taken/restored snapshot).
vm_checkpoint() {
  local snap="" user="" meta rc=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --user) user="${2:-}"; shift 2 ;;
      -*) qm_die "checkpoint: unknown argument $1" ;;
      *) snap="$1"; shift ;;
    esac
  done
  meta=$(qm_root qm_body_snapmeta "SNAP=$snap") || { echo "$meta" >&2; exit 1; }
  echo "$meta" | grep -E '^(id|name|created|guest_version|guest_registries_sha)='
  QM_EXPECT_VERSION=$(echo "$meta" | sed -n 's/^guest_version=//p')
  QM_EXPECT_REG_SHA=$(echo "$meta" | sed -n 's/^guest_registries_sha=//p')
  echo "=== in-guest checks"
  if [ -n "$user" ]; then vm_check checkpoint --user "$user" || rc=$?; else vm_check checkpoint || rc=$?; fi
  echo "=== API (owner session)"
  if [ -s "$(qm_jar)" ]; then
    qm_api system/info | cut -c1-600
    [ -z "$user" ] || vm_test_user get "$user" || rc=1
  else
    echo "SKIP: no web session (arx-vm web-login) for system/info${user:+ and test-user get $user}"
  fi
  return "$rc"
}

# QEMU-only commands, reached through arx-vm's fallback.
vm_ext() {
  local cmd="$1"; shift
  case "$cmd" in
    install)       vm_install "$@" ;;
    init)          vm_init "$@" ;;
    run-job)       vm_run_job "$@" ;;
    tpm-check)     vm_tpm_check ;;
    tpm-restore)   vm_tpm_restore "$@" ;;
    purge-media)   vm_purge_media "$@" ;;
    wait-ready)    vm_wait_ready ;;
    checkpoint)    vm_checkpoint "$@" ;;
    upgrade-watch) vm_upgrade_watch "$@" ;;
    check)         vm_check "$@" ;;
    web-login)     vm_web_login ;;
    test-user)     vm_test_user "$@" ;;
    fail2ban)      vm_fail2ban "$@" ;;
    guest-ssh-key) vm_guest_ssh_key "$@" ;;
    guest-ssh)     vm_guest_ssh "$@" ;;
    guest-sudo-nopasswd) vm_guest_sudo_nopasswd "$@" ;;
    screen)        vm_screen "$@" ;;
    tty-key)       vm_tty_key "$@" ;;
    tty-type)      vm_tty_type "$@" ;;
    tty-login)     vm_tty_login "$@" ;;
    del-nvme)      vm_del_nvme ;;
    *) return 2 ;;
  esac
}
