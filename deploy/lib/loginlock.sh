# loginlock.sh — `devbox admin login-lock`: only the Touch ID key logs in as the login user.
# Sourced by the `devbox` entrypoint after lockout.sh. Spec A14.
#
# The Touch ID login key (LOGIN_PUBKEY_FILE) is added beside the keys that already worked,
# so by itself it locks nothing: an older key file on the operator machine still logs in,
# and a session on the box can add a key of its own to ~/.ssh/authorized_keys.
#
# This step moves the login user's list of accepted keys to a root-owned file holding the
# Touch ID key alone (/etc/ssh/authorized_keys.d/<user>), and tells sshd to read only
# that. After it:
#   - the older keys no longer log in as the login user;
#   - nothing running as the login user can add a key;
#   - a new operator machine's key has to be installed as the admin (run this again).
#
# It is careful in the same way as the admin user's sshd change: sshd checks the new
# config before it is used, the admin user's own settings must come out unchanged, and
# then a fresh login with the Touch ID key is made. If that login fails, the change is
# taken back at once over the connection that is still open. `--undo` takes it back
# later. The admin user (security key) and the provider's console stay as ways in.

LOGINLOCK_CONF=/etc/ssh/sshd_config.d/96-devbox-login-keys.conf

loginlock_script() { # $1 = lock | undo
  local key=""
  [ "$1" != lock ] || key=$(login_key_line "$LOGIN_PUBKEY_FILE")
  printf "MODE='%s'\nLOGIN='%s'\nADMIN='%s'\nCONF='%s'\n" "$1" "$DEVBOX_USER" "$ADMIN_USER" "$LOGINLOCK_CONF"
  printf "KEY=\$(cat <<'DEVBOX_LOGIN_KEY'\n%s\nDEVBOX_LOGIN_KEY\n)\n" "$key"
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "login-lock: this must run as root" >&2; exit 1; }
umask 022
mkdir -p /run/sshd
KEYS="/etc/ssh/authorized_keys.d/$LOGIN"
effective() { sshd -T -C "user=$1,host=localhost,addr=127.0.0.1" 2>/dev/null | sort; }
reload() { if systemctl is-active --quiet ssh; then systemctl reload ssh; fi; }
if [ "$MODE" = undo ]; then
  if [ -f "$CONF" ]; then
    rm -f "$CONF"
    sshd -t || { echo "login-lock: sshd rejects its config after the removal -- look at /etc/ssh/sshd_config.d" >&2; exit 1; }
    reload
    echo "login-lock: undone -- $LOGIN logs in again with the keys in its own ~/.ssh/authorized_keys"
  else
    echo "login-lock: not in place -- nothing to undo"
  fi
  rm -f "$KEYS"
  exit 0
fi
[ -n "$KEY" ] || { echo "login-lock: no key given" >&2; exit 1; }
want="# Managed by devbox admin login-lock. Do not edit.
Match User $LOGIN
    AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u"
install -d -o root -g root -m 0755 /etc/ssh/authorized_keys.d
t=$(mktemp); printf '%s\n' "$KEY" > "$t"; install -o root -g root -m 0644 "$t" "$KEYS"; rm -f "$t"
if [ "$(cat "$CONF" 2>/dev/null || true)" = "$want" ]; then
  echo "login-lock: already in place -- key file refreshed"
  exit 0
fi
before_admin=$(effective "$ADMIN"); before_login=$(effective "$LOGIN" | grep -v '^authorizedkeysfile ')
[ -n "$before_login" ] || { echo "login-lock: could not read sshd's current settings -- nothing changed" >&2; exit 1; }
old=$(mktemp); had=0
if [ -f "$CONF" ]; then cp -p "$CONF" "$old"; had=1; fi
undo() {
  if [ "$had" = 1 ]; then install -o root -g root -m 0644 "$old" "$CONF"; else rm -f "$CONF"; fi
  rm -f "$old"
  echo "login-lock: $1 -- sshd config put back as it was, sshd not reloaded" >&2
  exit 1
}
t=$(mktemp); printf '%s\n' "$want" > "$t"; install -o root -g root -m 0644 "$t" "$CONF"; rm -f "$t"
sshd -t 2>/dev/null || undo "sshd rejected the new config"
effective "$LOGIN" | grep -qx "authorizedkeysfile /etc/ssh/authorized_keys.d/%u" || undo "the key file rule did not take effect for $LOGIN"
[ "$(effective "$LOGIN" | grep -v '^authorizedkeysfile ')" = "$before_login" ] || undo "the new config would change other login settings of $LOGIN"
[ "$(effective "$ADMIN")" = "$before_admin" ] || undo "the new config would change $ADMIN's login settings"
rm -f "$old"
reload
echo "login-lock: sshd now reads $LOGIN's keys only from $KEYS (root-owned, 1 key)"
EOF2
}

# devbox admin login-lock [--undo]
loginlock_cmd() {
  local host=$1 mode=lock answer="" f n=0 names
  shift
  case "${1:-}" in '') ;; --undo) mode=undo ;; *) die "usage: $(basename "$0") admin login-lock [--undo]" ;; esac
  [ -t 0 ] || die "admin login-lock must be run on a terminal"
  if [ "$mode" = undo ]; then
    printf "Let '%s' log in to '%s' with the keys in its own authorized_keys file again? Type the box's name (%s): " "$DEVBOX_USER" "$host" "$DROPLET_NAME" >&2
    read -r answer || true
    [ "$answer" = "$DROPLET_NAME" ] || die "not done"
    loginlock_script undo | box_root "$host" || die "undo failed (see above)"
    return 0
  fi
  [ -n "$LOGIN_PUBKEY_FILE" ] || die "this profile has no Touch ID login key yet — run: $(basename "$0") setup"
  login_key_line "$LOGIN_PUBKEY_FILE" >/dev/null
  login_opts "$host" || die "could not log in with the Touch ID key — nothing changed"   # the connection the undo would use
  names=$(ssh_box "$host" 'awk "NF { print \"            \" \$1, \$NF }" ~/.ssh/authorized_keys 2>/dev/null' </dev/null || true)
  {
    echo "After this, ONLY the Touch ID key logs in to '$DROPLET_NAME' ($host) as '$DEVBOX_USER'."
    echo "These keys are accepted today; all but the Touch ID key stop working for '$DEVBOX_USER':"
    printf '%s\n' "$names"
    echo "Your own ssh, scp or editor connections that use an older key will stop. 'devbox ssh' keeps working."
    echo "The way back: $(basename "$0") admin login-lock --undo   (or the admin user, or the provider's console)"
    printf "Type the box's name (%s) to go on: " "$DROPLET_NAME"
  } >&2
  read -r answer || true
  [ "$answer" = "$DROPLET_NAME" ] || die "not done"
  loginlock_script lock | box_root "$host" || die "the change was not made (see above)"
  echo "        proving a fresh login with the Touch ID key — macOS will ask for your fingerprint" >&2
  login_id_opts
  if ssh -a -p "$SSH_PORT" "${LOGIN_OPTS[@]}" -o ControlPath=none -o PreferredAuthentications=publickey \
         -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$DEVBOX_USER@$host" 'exit 0' </dev/null; then
    echo "  ok    a fresh login with the Touch ID key works"
  else
    warn "a fresh login with the Touch ID key FAILED — taking the change back"
    loginlock_script undo | box_root "$host" || die "could not take it back over this connection — run: $(basename "$0") admin login-lock --undo"
    die "nothing is changed"
  fi
  for f in $SSH_PUBKEY_FILES; do
    [ "$f" != "$LOGIN_PUBKEY_FILE" ] && [ -f "${f%.pub}" ] && [ "${f%.pub}" != "$f" ] || continue
    if ssh -a -p "$SSH_PORT" -i "${f%.pub}" -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o ControlPath=none \
           -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$DEVBOX_USER@$host" 'exit 0' </dev/null >/dev/null 2>&1; then
      echo "  FAIL  ${f%.pub} still logs in as $DEVBOX_USER"; n=$((n + 1))
    else
      echo "  ok    ${f%.pub} no longer logs in as $DEVBOX_USER"
    fi
  done
  [ "$n" -eq 0 ] || die "an older key still works — see above"
  log "done — '$DEVBOX_USER' on $host accepts the Touch ID key alone"
}
