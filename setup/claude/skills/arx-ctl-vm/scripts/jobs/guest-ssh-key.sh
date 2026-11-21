# Enable key-based SSH to the VM owner after initialization. Run as root in the guest
# (arx-vm guest-ssh-key). Parameters: OWNER=<user> PUBKEY=<one OpenSSH public key line>.
# Adds the key to the owner's ~/.ssh/authorized_keys (700/600, owned by the owner; idempotent),
# then `systemctl enable --now ssh.service` (disabled by default after init). The VM only.
set -u
case ${OWNER:?} in *[!a-z0-9._-]*) echo "bad OWNER"; exit 2 ;; esac
case ${PUBKEY:?} in ssh-*|ecdsa-*|sk-*) ;; *) echo "PUBKEY is not an OpenSSH public key"; exit 2 ;; esac
id "$OWNER" >/dev/null 2>&1 || { echo "no user $OWNER (initialize first)"; exit 1; }
# The owner's home is /home/<owner> (on /var); take it from passwd.
H=$(getent passwd "$OWNER" | cut -d: -f6)
[ -n "$H" ] && [ -d "$H" ] || { echo "no home for $OWNER"; exit 1; }
G=$(id -gn "$OWNER")
install -d -m 700 -o "$OWNER" -g "$G" "$H/.ssh"
A=$H/.ssh/authorized_keys
touch "$A"
if grep -qxF "$PUBKEY" "$A"; then echo "key already present"; else printf '%s\n' "$PUBKEY" >> "$A"; echo "key added"; fi
chown "$OWNER:$G" "$A"; chmod 600 "$A"
ls -ld "$H/.ssh"; ls -l "$A"; echo "keys: $(grep -c . "$A")"
command -v restorecon >/dev/null && restorecon -R "$H/.ssh" 2>/dev/null
systemctl enable --now ssh.service 2>&1 | tail -3
echo "ssh.service: $(systemctl is-enabled ssh.service 2>&1) $(systemctl is-active ssh.service 2>&1)"
sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|pubkeyauthentication|usepam|permitrootlogin) '
nft list ruleset 2>/dev/null | grep -nE 'dport (22|\{[^}]*22)' | head -5 || true
