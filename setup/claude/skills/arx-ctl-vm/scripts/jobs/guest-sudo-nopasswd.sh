# OPTION (only after the user approves): NOPASSWD sudo for the VM owner, so root checks can run
# over SSH. Run as root in the guest (arx-vm guest-sudo-nopasswd --yes). Parameter: OWNER=<user>.
# Writes only /etc/sudoers.d/99-<owner>-nopasswd, validated with visudo before it is installed.
set -u
case ${OWNER:?} in *[!a-z0-9._-]*) echo "bad OWNER"; exit 2 ;; esac
id "$OWNER" >/dev/null 2>&1 || { echo "no user $OWNER"; exit 1; }
F=/etc/sudoers.d/99-$OWNER-nopasswd
printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$OWNER" > "$F.tmp"
chmod 440 "$F.tmp"
visudo -cf "$F.tmp" || { rm -f "$F.tmp"; echo "visudo rejected it; nothing installed"; exit 1; }
mv "$F.tmp" "$F"
ls -l "$F"; cat "$F"
