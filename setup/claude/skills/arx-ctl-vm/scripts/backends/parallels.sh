# Parallels Desktop backend for arx-vm (sourced, not executed). Uses prlctl only.
# Console = keyboard injection (prlctl send-key-event, Set-1 scancodes in DECIMAL, extended keys
# as 0xE0xx folded into one number) + screenshots (prlctl capture). No Parallels Tools needed.

pl_bundle() { prlctl list -i "$VM" 2>/dev/null | awk -F': ' '/^Home:/{print $2}' | sed 's:/*$::'; }
pl_mac()    { prlctl list -i "$VM" 2>/dev/null | grep -o 'mac=[0-9A-Fa-f]*' | head -1 | cut -d= -f2; }

vm_start()  { prlctl start "$VM"; }
vm_stop()   {
  # prlctl stop refuses a suspended VM ("not started"); resume it first.
  if [ "$(vm_status)" = "suspended" ]; then prlctl start "$VM" || return 1; fi
  if [ "${1:-}" = "--kill" ]; then prlctl stop "$VM" --kill; else prlctl stop "$VM"; fi
  local i; for i in $(seq 1 30); do [ "$(vm_status)" = "stopped" ] && return 0; sleep 3; done
  echo "arx-vm: $VM did not stop" >&2; return 1
}
vm_status() { prlctl list -a -o status,name | awk -v n="$VM" '$2==n{print $1}'; }
vm_info()   { prlctl list -i "$VM" | grep -iE '^State|Home:|memory size|cpus=|Boot order|TPM|hdd[0-9]|net0'; }

vm_snapshot()        { prlctl snapshot "$VM" -n "${1:?snapshot <name> [desc]}" ${2:+-d "$2"}; }
# One line per snapshot: "[*]{id}<TAB>name<TAB>date<TAB>state" (* = current).
pl_snaplist() {
  prlctl snapshot-list "$VM" -j | awk -F'"' '
    /^[ \t]*"\{/     { id=$2; cur="" }
    /"name":/        { name=$4 }
    /"date":/        { date=$4 }
    /"state":/       { st=$4 }
    /"current": true/{ cur="*" }
    /^[ \t]*}/ && id { print cur id "\t" name "\t" date "\t" st; id="" }'
}
# Accept a snapshot id ({...}) or a unique name.
pl_snapid() {
  local ids
  case "$1" in \{*) echo "$1"; return 0;; esac
  ids=$(pl_snaplist | awk -F'\t' -v n="$1" '$2==n{sub(/^\*/,"",$1); print $1}')
  [ "$(echo "$ids" | grep -c .)" = 1 ] || { echo "arx-vm: need exactly one snapshot named '$1'" >&2; return 1; }
  echo "$ids"
}
vm_snapshots()       { local o; o=$(pl_snaplist); [ -n "$o" ] && echo "$o" || echo "(no snapshots)"; }
vm_restore()         { local id; id=$(pl_snapid "${1:?restore <snapshot-id|name>}") && prlctl snapshot-switch "$VM" -i "$id"; }
vm_snapshot_delete() { local id; id=$(pl_snapid "${1:?snapshot-delete <snapshot-id|name>}") && prlctl snapshot-delete "$VM" -i "$id"; }

vm_bootorder() { prlctl set "$VM" --device-bootorder "${1:?bootorder \"hdd0 hdd1\"}"; }
vm_add_nvme()  { prlctl set "$VM" --device-add hdd --size "${1:-614400}" --iface nvme; }
vm_net_shared(){ prlctl set "$VM" --device-set net0 --type shared; }
vm_memsize()   { prlctl set "$VM" --memsize "${1:?memsize <MB>}"; }

# Current IP in Shared mode: newest DHCP lease for the VM's MAC that answers ping.
vm_ip() {
  local mac leases ip
  mac=$(pl_mac | tr 'A-F' 'a-f'); leases=/Library/Preferences/Parallels/parallels_dhcp_leases
  for ip in $(grep -i "$mac" "$leases" 2>/dev/null \
              | sed -n 's/^\([0-9.]*\)="\([0-9]*\),.*/\2 \1/p' | sort -rn | awk '{print $2}'); do
    ping -c1 -t2 "$ip" >/dev/null 2>&1 && { echo "$ip"; return 0; }
  done
  echo "arx-vm: no reachable lease for $mac" >&2; return 1
}

vm_tpm_backup() {
  local dir="${1:?tpm-backup <dir>}" b; b=$(pl_bundle)
  [ "$(vm_status)" = "stopped" ] || { echo "arx-vm: stop the VM before tpm-backup" >&2; return 1; }
  [ -f "$b/NVRAM.tnvs" ] || { echo "arx-vm: no vTPM state at $b/NVRAM.tnvs (TPM off, or VM never booted)" >&2; return 1; }
  mkdir -p "$dir"; cp -p "$b/NVRAM.tnvs" "$b/NVRAM.dat" "$dir/" || return 1
  shasum -a 256 "$dir/NVRAM.tnvs" "$dir/NVRAM.dat" | tee "$dir/hashes.txt"
}

# ---- console ----
# `send-key-event -j` reads a JSON array of events from STDIN (not argv) and replays it in order:
#   [{"scancode":42,"event":"press","delay":20},{"scancode":30,"delay":20},...]
# An entry without "event" is press+release. "delay" (integer ms) paces each entry; without it
# the whole array is fired at once and the guest drops most keys, including modifier releases
# (seen: Ctrl stuck down). ARX_VM_KEY_MS tunes it.
# A lead scancode 0 (no-op) absorbs the first-key drop seen at the start of a batch (e.g. "c"
# in "charmode" going missing); real keys follow.
pl_json() { printf '[{"scancode":0,"delay":%s},%s]' "${ARX_VM_KEY_MS:-20}" "$1" | prlctl send-key-event "$VM" -j >/dev/null; }
pl_ev()   { echo "{\"scancode\":$1${2:+,\"event\":\"$2\"},\"delay\":${ARX_VM_KEY_MS:-20}}"; }
pl_combo() {                             # pl_combo <key> <mod>...  (one atomic call)
  local key="$1" m ev="" rel=""; shift
  for m in "$@"; do ev="$ev$(pl_ev "$m" press),"; rel=",$(pl_ev "$m" release)$rel"; done
  pl_json "$ev$(pl_ev "$key")$rel"
}
# Events for one character: plain key, or key wrapped in Shift press/release.
pl_charev() {
  case "$1" in
    *:1) echo "$(pl_ev 42 press),$(pl_ev "${1%%:*}"),$(pl_ev 42 release)" ;;
    *)   pl_ev "$1" ;;
  esac
}
pl_charcode() {
  case "$1" in
    a) echo 30;; b) echo 48;; c) echo 46;; d) echo 32;; e) echo 18;; f) echo 33;; g) echo 34;;
    h) echo 35;; i) echo 23;; j) echo 36;; k) echo 37;; l) echo 38;; m) echo 50;; n) echo 49;;
    o) echo 24;; p) echo 25;; q) echo 16;; r) echo 19;; s) echo 31;; t) echo 20;; u) echo 22;;
    v) echo 47;; w) echo 17;; x) echo 45;; y) echo 21;; z) echo 44;;
    A) echo 30:1;; B) echo 48:1;; C) echo 46:1;; D) echo 32:1;; E) echo 18:1;; F) echo 33:1;;
    G) echo 34:1;; H) echo 35:1;; I) echo 23:1;; J) echo 36:1;; K) echo 37:1;; L) echo 38:1;;
    M) echo 50:1;; N) echo 49:1;; O) echo 24:1;; P) echo 25:1;; Q) echo 16:1;; R) echo 19:1;;
    S) echo 31:1;; T) echo 20:1;; U) echo 22:1;; V) echo 47:1;; W) echo 17:1;; X) echo 45:1;;
    Y) echo 21:1;; Z) echo 44:1;;
    1) echo 2;; 2) echo 3;; 3) echo 4;; 4) echo 5;; 5) echo 6;;
    6) echo 7;; 7) echo 8;; 8) echo 9;; 9) echo 10;; 0) echo 11;;
    '!') echo 2:1;; '@') echo 3:1;; '#') echo 4:1;; '$') echo 5:1;; '%') echo 6:1;;
    '^') echo 7:1;; '&') echo 8:1;; '*') echo 9:1;; '(') echo 10:1;; ')') echo 11:1;;
    ' ') echo 57;; '-') echo 12;; '_') echo 12:1;; '=') echo 13;; '+') echo 13:1;;
    '[') echo 26;; '{') echo 26:1;; ']') echo 27;; '}') echo 27:1;;
    ';') echo 39;; ':') echo 39:1;; "'") echo 40;; '"') echo 40:1;;
    '`') echo 41;; '~') echo 41:1;; '\') echo 43;; '|') echo 43:1;;
    ',') echo 51;; '<') echo 51:1;; '.') echo 52;; '>') echo 52:1;; '/') echo 53;; '?') echo 53:1;;
    *) echo "";;
  esac
}
pl_keycode() {
  case "$1" in
    enter) echo 28;; backspace) echo 14;; tab) echo 15;; esc) echo 1;; space) echo 57;;
    up) echo 57416;; down) echo 57424;; left) echo 57419;; right) echo 57421;;
    pageup|pgup) echo 57417;; pagedown|pgdn) echo 57425;;
    home) echo 57415;; end) echo 57423;; insert) echo 57426;; delete|del) echo 57427;;
    f1) echo 59;; f2) echo 60;; f3) echo 61;; f4) echo 62;; f5) echo 63;; f6) echo 64;;
    f7) echo 65;; f8) echo 66;; f9) echo 67;; f10) echo 68;; f11) echo 87;; f12) echo 88;;
    *) echo "";;
  esac
}
# Batch (default): the whole string in one prlctl call. ARX_VM_TYPE_MODE=char: one call per key.
con_type() {
  local s="$1" i ch code ev=""
  for ((i=0; i<${#s}; i++)); do
    ch="${s:$i:1}"; code="$(pl_charcode "$ch")"
    [ -n "$code" ] || { echo "arx-vm: no scancode for '$ch'" >&2; return 1; }
    if [ "${ARX_VM_TYPE_MODE:-batch}" = char ]; then
      pl_json "$(pl_charev "$code")"
    else
      ev="$ev${ev:+,}$(pl_charev "$code")"
    fi
  done
  [ -z "$ev" ] || pl_json "$ev"
}
# Named key (enter, f2, ...) or a single literal character (key q).
con_key() {
  local c; c="$(pl_keycode "$1")"
  [ -n "$c" ] || [ ${#1} -ne 1 ] || c="$(pl_charcode "$1")"
  [ -n "$c" ] || { echo "arx-vm: unknown key $1" >&2; return 1; }
  pl_json "$(pl_charev "$c")"
}
con_vt()  { pl_combo "$(pl_keycode "f$1")" 29 56; }        # Ctrl+Alt+F<N>
con_cap() { prlctl capture "$VM" --file "$1" >/dev/null && echo "$1"; }
