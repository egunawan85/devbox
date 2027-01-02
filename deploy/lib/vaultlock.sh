# shellcheck shell=bash
# The locked vault (spec A8): OpenBao out of the login user's reach.
#
# Before: OpenBao runs AS the login user, listens on a localhost TCP port, and that user's
# home holds its data and a token that can read, change and delete every secret. Anything
# running as that user -- an AI session included -- has all of it.
#
# After `devbox vault migrate`:
#   - OpenBao runs as `op-bao`, a system user with no login and no sudo. Its data is in
#     /var/lib/devbox-bao (0700), its audit log in /var/log/devbox-bao (0700).
#   - It listens on a unix socket in /run/devbox-bao (0750, group op-bao). There is no
#     TCP port, so the login user cannot even ask it a question.
#   - The one token lives in /var/lib/devbox-vaultop (0700), renewed daily by a timer.
#   - The laptop's vault commands (unseal, load, refresh) no longer go through the login
#     user. They log in as `op-vault` with a key of their own -- on a Mac, a Secure
#     Enclave key that wants Touch ID -- and sshd forces that login to run one root-owned
#     script, /usr/local/sbin/devbox-vault-admin, whatever the client asks for.
#   - The login user's linked secret files keep working: its session-secrets script asks
#     a root-owned getter (through one narrow sudo rule) for the projects the laptop's
#     secrets.map lists, and writes the files itself, with its own rights, as before.
#
# NOT A BARRIER YET: while the login user has passwordless sudo or is in the docker group
# it can become root and reach all of the above. This puts the pieces in the right place;
# the final lock-out (a separate step the operator starts) is what makes them hold.
#
# Two layers, as with the admin user:
#   vaultlock_box_script   the root-owned files (users, scripts, sshd rule, units). Part of
#                          `configure --admin`; idempotent; installs but does NOT start the
#                          new service and moves no data.
#   vault_migrate          the one-time move, with a backup, a check of every entry, and
#                          `--undo`. The old data is copied, never moved, so the way back
#                          is to stop the new service and start the old one.

VAULTOP_USER=op-vault

vaultlock_enabled() { [ "$OS" = linux ] && [ "$CREDENTIAL_FREE" != 1 ] && [ -n "${VAULT_ADMIN_PUBKEY_FILE:-}" ]; }

# The vault-admin key as one authorized_keys line. `restrict` and no pty: this login runs
# the forced command and nothing else.
vaultop_key_line() {
  local f=$VAULT_ADMIN_PUBKEY_FILE n type blob
  [ -f "$f" ] || { echo "vault admin key not found: $f (VAULT_ADMIN_PUBKEY_FILE in $CONF)" >&2; return 1; }
  n=$(grep -c . "$f" || true)
  [ "$n" = 1 ] || { echo "$f must hold exactly one public key (it has $n lines)" >&2; return 1; }
  read -r type blob _ < "$f"
  case "$type" in
    ecdsa-sha2-nistp256|ssh-ed25519|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
    *) echo "$f: unsupported key type '$type'" >&2; return 1 ;;
  esac
  case "$blob" in ''|*[!A-Za-z0-9+/=]*) echo "$f: not a public key" >&2; return 1 ;; esac
  printf 'restrict %s %s devbox-vault-admin\n' "$type" "$blob"
}

# The projects the login user's linked files may ask for: the names in secrets.map.
vaultlock_allow_list() {
  [ -f "$SECRETS_MAP" ] || return 0
  validate_secrets_map "$SECRETS_MAP" | awk '{print $1}' | sort -u
}

vaultlock_box_script() {
  local key allow
  key=$(vaultop_key_line) || die "vault admin key invalid (see above)"
  allow=$(vaultlock_allow_list) || die "invalid $SECRETS_MAP (see above)"
  # Names are validated by load_conf / validate_secrets_map and the key by vaultop_key_line,
  # so none of these can end a heredoc or break out of the quotes.
  printf "LOGIN='%s'\nOP='%s'\nTTL='%s'\n" "$DEVBOX_USER" "$VAULTOP_USER" "${AUTOSEAL_TTL:-}"
  printf "OPKEY=\$(cat <<'DEVBOX_VAULTOP_KEY'\n%s\nDEVBOX_VAULTOP_KEY\n)\n" "$key"
  printf "ALLOW=\$(cat <<'DEVBOX_ALLOW'\n%s\nDEVBOX_ALLOW\n)\n" "$allow"
  cat <<'EOF'
set -eu
[ "$(id -u)" = 0 ] || { echo "vault: this must run as root" >&2; exit 1; }
umask 022
BAO=op-bao
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
baobin=$(command -v bao) || { echo "vault: bao is not installed on this box" >&2; exit 1; }

# -- boxes set up before these users were renamed: keep the ids and files, change the name
was_up=0
renamed() { # $1 = old name, $2 = new name
  id "$1" >/dev/null 2>&1 && ! id "$2" >/dev/null 2>&1 || return 0
  if systemctl is-active --quiet devbox-openbao.service; then was_up=1; systemctl stop devbox-openbao.service; fi
  pkill -u "$1" 2>/dev/null || true
  usermod -l "$2" "$1"
  ! getent group "$1" >/dev/null || groupmod -n "$2" "$1"
  rm -f "/etc/ssh/authorized_keys.d/$1"
  echo "vault: renamed user $1 to $2"
}
renamed devbox-bao "$BAO"
renamed devbox-vaultop "$OP"

# -- the two locked users ------------------------------------------------------
if ! id "$BAO" >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/devbox-bao --shell /usr/sbin/nologin "$BAO"
  echo "vault: created user $BAO (runs OpenBao; no login)"
fi
if ! id "$OP" >/dev/null 2>&1; then
  # A real shell, because sshd runs the forced command through it; no password, and the
  # only key is in a root-owned file, so the forced command is the only thing it ever runs.
  useradd --system --home-dir /var/lib/devbox-vaultop --shell /bin/sh --groups "$BAO" "$OP"
  echo "vault: created user $OP (the laptop's vault commands; one forced command)"
fi
passwd -l "$BAO" >/dev/null; passwd -l "$OP" >/dev/null
id -nG "$OP" | tr ' ' '\n' | grep -qx "$BAO" || usermod -aG "$BAO" "$OP"   # may open the socket dir
install -d -o "$BAO" -g "$BAO" -m 0700 /var/lib/devbox-bao /var/lib/devbox-bao/data /var/log/devbox-bao
install -d -o "$OP"  -g "$OP"  -m 0700 /var/lib/devbox-vaultop
install -d -o root -g root -m 0700 /var/backups/devbox-bao
install -d -o root -g root -m 0755 /etc/devbox

# -- OpenBao's config and service (installed here, started by `vault migrate`) ---
changed=0
put /etc/devbox/openbao.hcl 0644 <<'HCL' && changed=1
# Managed by devbox configure. Do not edit.
storage "file" {
  path = "/var/lib/devbox-bao/data"
}
listener "unix" {
  address = "/run/devbox-bao/bao.sock"
}
audit "file" "devbox" {
  options {
    file_path = "/var/log/devbox-bao/audit.log"
    mode      = "0600"
  }
}
disable_mlock = true
ui            = false
HCL
put /etc/systemd/system/devbox-openbao.service 0644 <<UNIT && changed=1
[Unit]
Description=devbox OpenBao (locked: own user, unix socket only)
After=network-online.target
Wants=network-online.target
Conflicts=devbox-vault.service

[Service]
User=$BAO
Group=$BAO
UMask=0007
RuntimeDirectory=devbox-bao
RuntimeDirectoryMode=0750
ExecStart=$baobin server -config=/etc/devbox/openbao.hcl
Restart=on-failure
RestartSec=2
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/devbox-bao /var/log/devbox-bao

[Install]
WantedBy=multi-user.target
UNIT
put /etc/systemd/system/devbox-vault-renew.service 0644 <<UNIT && changed=1
[Unit]
Description=devbox: keep the vault token alive
[Service]
Type=oneshot
User=$OP
ExecStart=/usr/local/sbin/devbox-vault-admin renew
UNIT
put /etc/systemd/system/devbox-vault-renew.timer 0644 <<'UNIT' && changed=1
[Unit]
Description=devbox: keep the vault token alive (daily)
[Timer]
OnCalendar=daily
Persistent=true
RandomizedDelaySec=15min
[Install]
WantedBy=timers.target
UNIT
# Sealing = restarting OpenBao: it always comes up sealed, and it takes no vault token.
# The laptop's vault key may do that (`devbox vault seal`), and with AUTOSEAL_TTL set a
# timer does it that long after each unseal.
put /etc/systemd/system/devbox-openbao-seal.service 0644 <<'UNIT' && changed=1
[Unit]
Description=devbox OpenBao: seal (restart; it comes up sealed)
[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl restart devbox-openbao.service
UNIT
if [ -n "$TTL" ]; then
  put /etc/systemd/system/devbox-openbao-seal.timer 0644 <<UNIT && changed=1
[Unit]
Description=devbox OpenBao: seal $TTL after the last unseal
[Timer]
OnActiveSec=$TTL
AccuracySec=1s
UNIT
elif [ -e /etc/systemd/system/devbox-openbao-seal.timer ]; then
  systemctl stop devbox-openbao-seal.timer 2>/dev/null || true
  rm -f /etc/systemd/system/devbox-openbao-seal.timer; changed=1
fi
[ "$changed" = 0 ] || { systemctl daemon-reload; echo "vault: installed OpenBao's config and units"; }
t=$(mktemp)
printf '%s ALL=(root) NOPASSWD: /usr/bin/systemctl start devbox-openbao-seal.service, /usr/bin/systemctl restart devbox-openbao-seal.timer\n' "$OP" > "$t"
visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "vault: the seal rule failed visudo's check" >&2; exit 1; }
if put /etc/sudoers.d/94-devbox-vault-seal 0440 < "$t"; then echo "vault: installed the seal rule"; fi
rm -f "$t"
if [ "$was_up" = 1 ]; then
  systemctl start devbox-openbao.service
  echo "vault: OpenBao was restarted for the rename and is SEALED -- run: devbox vault unseal"
fi

# -- the forced command: everything the laptop's vault key can do ----------------
put /usr/local/sbin/devbox-vault-admin 0755 <<'HELPER' && echo "vault: installed devbox-vault-admin"
#!/bin/bash
# Managed by devbox configure. Do not edit.
# The one command the laptop's vault key may run (sshd ForceCommand, as op-vault).
# Secrets arrive on stdin and are never put on a command line, in a file, or in a log.
set -euo pipefail
umask 077
SOCK=/run/devbox-bao/bao.sock
TOK=/var/lib/devbox-vaultop/app-token
export BAO_ADDR="unix://$SOCK"
api() { curl -fsS --max-time 10 --unix-socket "$SOCK" "$@"; }
ok_name() { case "$1" in ''|-*|*[!a-zA-Z0-9._-]*) return 1 ;; esac; }
state() { api http://bao/v1/sys/seal-status | jq -c '{initialized,sealed}'; }
# The names stored under a mount, one a line. A mount with nothing in it is not a failure.
names() {
  local out
  if out=$(BAO_TOKEN="$(cat "$TOK")" bao kv list -mount="$1" -format=json 2>&1); then
    printf '%s' "$out" | jq -r '.[]'
  else
    case "$out" in *"No value found"*) return 0 ;; esac
    echo "could not list what $1 holds (is the vault sealed? devbox vault unseal)" >&2; return 1
  fi
}
app_ok() { [ -s "$TOK" ] && BAO_TOKEN="$(cat "$TOK")" bao token renew >/dev/null 2>&1; }
set -f; set -- ${SSH_ORIGINAL_COMMAND:-$*}; set +f
cmd=${1:-}; [ $# -eq 0 ] || shift
case "$cmd" in
  status) state ;;
  unseal)
    key=$(cat)
    case "$key" in ''|*[!A-Za-z0-9+/=]*) echo "unseal: that is not an unseal key" >&2; exit 2 ;; esac
    printf '{"key":"%s"}' "$key" | api -X PUT -d @- http://bao/v1/sys/unseal >/dev/null
    unset key
    state
    if app_ok; then echo "app token: valid"; else echo "app token: missing or dead"; fi
    # Where the operator looks every day: said here when the box's disk is filling.
    [ ! -x /usr/local/sbin/devbox-housekeep ] || /usr/local/sbin/devbox-housekeep warn 2>/dev/null || true
    # With an auto-seal time set, (re)start its countdown from now.
    if [ -f /etc/systemd/system/devbox-openbao-seal.timer ]; then
      if sudo -n /usr/bin/systemctl restart devbox-openbao-seal.timer; then
        echo "auto-seal: in $(sed -n 's/^OnActiveSec=//p' /etc/systemd/system/devbox-openbao-seal.timer)"
      else echo "auto-seal: could not start the timer" >&2; fi
    fi
    ;;
  seal)
    sudo -n /usr/bin/systemctl start devbox-openbao-seal.service || { echo "seal: could not restart OpenBao" >&2; exit 1; }
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$SOCK" ] && api http://bao/v1/sys/seal-status >/dev/null 2>&1 && break; sleep 1; done
    state
    ;;
  mint)   # stdin: a root token, used once here and never stored
    if app_ok; then cat >/dev/null; echo "app token: valid -- renewed"; exit 0; fi
    root=$(cat)
    case "$root" in ''|*[!A-Za-z0-9._-]*) echo "mint: that is not a token" >&2; exit 2 ;; esac
    printf 'path "secret/data/*" { capabilities = ["create","read","update","delete"] }\npath "secret/metadata/*" { capabilities = ["read","list","delete"] }\n' \
      | BAO_TOKEN="$root" bao policy write devbox-app - >/dev/null
    tok=$(BAO_TOKEN="$root" bao token create -policy=devbox-app -period=768h -format=json | jq -r .auth.client_token)
    unset root
    [ -n "$tok" ] && [ "$tok" != null ] || { echo "mint: could not create the token" >&2; exit 1; }
    printf '%s' "$tok" > "$TOK"; chmod 600 "$TOK"
    echo "app token: minted"
    ;;
  renew)
    # A sealed vault renews nothing, and is sealed most of the day (it seals itself
    # minutes after it is opened): that is not a failure of this job. The token is
    # renewed, or made anew, each time the vault is unsealed.
    if state 2>/dev/null | grep -q '"sealed":true'; then echo "app token: the vault is sealed -- it is renewed at the next unseal"; exit 0; fi
    if app_ok; then echo "app token: renewed"; else echo "app token: missing or dead" >&2; exit 1; fi ;;
  load)   # load <mount> <project>; stdin: the JSON object to store
    mount=${1:-}; proj=${2:-}
    ok_name "$mount" && ok_name "$proj" || { echo "load: bad mount or project name" >&2; exit 2; }
    [ -s "$TOK" ] || { echo "load: no app token -- run: devbox vault unseal" >&2; exit 1; }
    BAO_TOKEN="$(cat "$TOK")" bao kv put -mount="$mount" "$proj" - >/dev/null
    echo "loaded $mount/$proj"
    ;;
  entries)   # entries <mount>: the names of what is stored, and nothing of what they hold
    [ $# -eq 1 ] && ok_name "$1" || { echo "entries: one mount name" >&2; exit 2; }
    [ -s "$TOK" ] || { echo "entries: no app token -- run: devbox vault unseal" >&2; exit 1; }
    names "$1"
    ;;
  forget)   # forget <mount> <entry>: the entry and every version kept of it, and with it
            # the file kept beside a .env's values (<entry>.__raw__), which holds the same
    [ $# -eq 2 ] && ok_name "$1" && ok_name "$2" || { echo "forget: a mount and one entry name" >&2; exit 2; }
    mount=$1; proj=$2
    case "$proj" in .|..|*.__raw__) echo "forget: name the entry itself" >&2; exit 2 ;; esac
    [ -s "$TOK" ] || { echo "forget: no app token -- run: devbox vault unseal" >&2; exit 1; }
    have=$(names "$mount") || exit 1
    n=0
    for e in "$proj" "$proj.__raw__"; do
      printf '%s\n' "$have" | grep -qxF -- "$e" || continue
      BAO_TOKEN="$(cat "$TOK")" bao kv metadata delete -mount="$mount" "$e" >/dev/null \
        || { echo "forget: $mount/$e was NOT removed" >&2; exit 1; }
      n=$((n + 1)); echo "forgot $mount/$e"
    done
    [ "$n" -gt 0 ] || { echo "forget: the vault has no entry $mount/$proj" >&2; exit 3; }
    ;;
  # What the login user's commands may use, and for how long (see devbox-vault).
  allow)   exec /usr/local/sbin/devbox-vault op-allow "$@" ;;
  revoke)  exec /usr/local/sbin/devbox-vault op-revoke "$@" ;;
  allowed) exec /usr/local/sbin/devbox-vault op-status ;;
  # Permission slips for deploys to a touch env (see devbox-deploy).
  deploy-allow)   exec /usr/local/sbin/devbox-deploy op-allow "$@" ;;
  deploy-revoke)  exec /usr/local/sbin/devbox-deploy op-revoke "$@" ;;
  deploy-allowed) exec /usr/local/sbin/devbox-deploy op-status ;;
  *) echo "devbox-vault-admin: status | unseal | seal | mint | renew | load <mount> <project> | entries <mount> | forget <mount> <entry> | allow <entry> <seconds> [key...] | revoke [entry] | allowed" >&2; exit 2 ;;
esac
HELPER

# -- the getter for the login user's linked files ---------------------------------
put /usr/local/sbin/devbox-secrets-get 0755 <<'GETTER' && echo "vault: installed devbox-secrets-get"
#!/bin/bash
# Managed by devbox configure. Do not edit.
# Prints one project's stored values as JSON, for the login user's session-secrets script
# (through one sudo rule). Only projects in /etc/devbox/secrets.allow -- the laptop's
# secrets.map -- are served. Removed by the final lock-out, with the linked files.
set -euo pipefail
SOCK=/run/devbox-bao/bao.sock
TOK=/var/lib/devbox-vaultop/app-token
ALLOW=/etc/devbox/secrets.allow
arg=${1:-}
if [ "$arg" = --unsealed ]; then
  curl -fsS --max-time 3 --unix-socket "$SOCK" http://bao/v1/sys/seal-status 2>/dev/null | jq -e '.sealed==false' >/dev/null
  exit
fi
if [ "$arg" = --all ]; then
  # Every listed project in one call, one line each: {"project":..., "json": <what a
  # single call prints>}. The token goes to curl on stdin, never on a command line.
  [ -s "$TOK" ] || { echo "devbox-secrets-get: no app token -- run: devbox vault unseal" >&2; exit 1; }
  tok=$(cat "$TOK")
  while IFS= read -r p; do
    case "$p" in ''|-*|*[!a-zA-Z0-9._-]*) continue ;; esac
    j=$(printf 'header = "X-Vault-Token: %s"\n' "$tok" | curl -fsS --max-time 10 --unix-socket "$SOCK" -K - "http://bao/v1/secret/data/$p" 2>/dev/null) || continue
    printf '%s' "$j" | jq -c --arg p "$p" '{project: $p, json: .}'
  done < "$ALLOW"
  exit 0
fi
case "$arg" in ''|-*|*[!a-zA-Z0-9._-]*) echo "usage: devbox-secrets-get <project> | --all | --unsealed" >&2; exit 2 ;; esac
grep -qxF -- "$arg" "$ALLOW" 2>/dev/null || { echo "devbox-secrets-get: '$arg' is not in the box's list (secrets.map) -- run: devbox configure --admin" >&2; exit 3; }
[ -s "$TOK" ] || { echo "devbox-secrets-get: no app token -- run: devbox vault unseal" >&2; exit 1; }
BAO_ADDR="unix://$SOCK" BAO_TOKEN="$(cat "$TOK")" exec bao kv get -mount=secret -format=json "$arg"
GETTER
if [ -f /etc/devbox/locked-out ]; then
  # After the final lock-out the linked files are gone for good: no list, no rule.
  rm -f /etc/devbox/secrets.allow /etc/sudoers.d/91-devbox-secrets-get
  echo "vault: this box is locked out -- the linked-file getter stays off"
else
  if printf '%s\n' "$ALLOW" | put /etc/devbox/secrets.allow 0644; then
    echo "vault: the login user's linked files may ask for $(printf '%s\n' "$ALLOW" | grep -c . || true) project(s)"
  fi
  t=$(mktemp); printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-secrets-get\n' "$LOGIN" > "$t"
  visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "vault: sudo rule failed visudo's check" >&2; exit 1; }
  if put /etc/sudoers.d/91-devbox-secrets-get 0440 < "$t"; then echo "vault: installed the getter's sudo rule"; fi
  rm -f "$t"
fi

# -- sshd: the vault key logs in as $OP and runs the forced command, nothing else --
install -d -o root -g root -m 0755 /etc/ssh/authorized_keys.d
if printf '%s\n' "$OPKEY" | put "/etc/ssh/authorized_keys.d/$OP" 0644; then echo "vault: installed the vault admin key"; fi
conf=/etc/ssh/sshd_config.d/98-devbox-vaultop.conf
want="# Managed by devbox configure -- the vault admin login. Do not edit.
Match User $OP
    AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
    ForceCommand /usr/local/sbin/devbox-vault-admin
    PubkeyAuthentication yes
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitTTY no
    AllowAgentForwarding no
    AllowTcpForwarding no
    X11Forwarding no"
if [ "$(cat "$conf" 2>/dev/null || true)" != "$want" ]; then
  mkdir -p /run/sshd
  effective() { sshd -T -C "user=$1,host=localhost,addr=127.0.0.1" 2>/dev/null | sort; }
  before=$(effective "$LOGIN")
  [ -n "$before" ] || { echo "vault: could not read sshd's current settings -- nothing changed" >&2; exit 1; }
  old=$(mktemp); had=0
  if [ -f "$conf" ]; then cp -p "$conf" "$old"; had=1; fi
  undo() {
    if [ "$had" = 1 ]; then install -o root -g root -m 0644 "$old" "$conf"; else rm -f "$conf"; fi
    rm -f "$old"
    echo "vault: $1 -- sshd config put back as it was, sshd not reloaded" >&2
    exit 1
  }
  printf '%s\n' "$want" | put "$conf" 0644 || true
  sshd -t 2>/dev/null || undo "sshd rejected the new config"
  [ "$(effective "$LOGIN")" = "$before" ] || undo "the new config would change $LOGIN's own login settings"
  now=$(effective "$OP")
  printf '%s\n' "$now" | grep -qx "forcecommand /usr/local/sbin/devbox-vault-admin"   || undo "the forced command did not take effect for $OP"
  printf '%s\n' "$now" | grep -qx "authorizedkeysfile /etc/ssh/authorized_keys.d/%u" || undo "the key file rule did not take effect for $OP"
  rm -f "$old"
  if systemctl is-active --quiet ssh; then systemctl reload ssh; fi
  echo "vault: sshd rules for $OP installed"
fi

bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
owned_by_root() { [ "$(stat -c '%U:%G' "$1")" = root:root ]; }
check "users $BAO and $OP exist, passwords locked" '[ "$(passwd -S "$BAO" | cut -d" " -f2)" = L ] && [ "$(passwd -S "$OP" | cut -d" " -f2)" = L ]'
check "OpenBao data and audit folders closed to others" '[ "$(stat -c %U:%a /var/lib/devbox-bao/data)" = "$BAO:700" ] && [ "$(stat -c %U:%a /var/log/devbox-bao)" = "$BAO:700" ]'
check "token folder closed to others"       '[ "$(stat -c %U:%a /var/lib/devbox-vaultop)" = "$OP:700" ]'
check "helper scripts root-owned"           'owned_by_root /usr/local/sbin/devbox-vault-admin && owned_by_root /usr/local/sbin/devbox-secrets-get'
check "sudo rule valid and root-owned"      '[ -f /etc/devbox/locked-out ] || { visudo -cf /etc/sudoers.d/91-devbox-secrets-get && owned_by_root /etc/sudoers.d/91-devbox-secrets-get; }'
check "seal rule valid and root-owned"      'visudo -cf /etc/sudoers.d/94-devbox-vault-seal && owned_by_root /etc/sudoers.d/94-devbox-vault-seal'
check "sshd config valid"                   'sshd -t'
check "sshd forces the one command for $OP" 'sshd -T -C "user=$OP,host=localhost,addr=127.0.0.1" | grep -qx "forcecommand /usr/local/sbin/devbox-vault-admin"'
[ "$bad" -eq 0 ] || { echo "vault: $bad check(s) FAILED" >&2; exit 1; }
EOF
}

# ---- laptop side ---------------------------------------------------------------

# Is this box's vault locked? Asked of the box (a marker `vault migrate` leaves), once per
# run. A locked box needs the vault admin key, so say how to get one if the conf has none.
vault_box_locked() {
  local host=$1
  [ "$OS" = linux ] || return 1
  # Once this machine has seen the box's vault locked it does not ask again: "not locked"
  # would be the login user's answer, and would send the unseal key and the values to it.
  if [ -z "${_VAULT_LOCKED:-}" ]; then
    if box_fact vault-locked "$host"; then _VAULT_LOCKED=1
    elif ssh_box "$host" 'test -f /etc/devbox/vault-locked' </dev/null 2>/dev/null; then _VAULT_LOCKED=1; box_fact_set vault-locked "$host"
    else _VAULT_LOCKED=0; fi
  fi
  [ "$_VAULT_LOCKED" = 1 ] || return 1
  vaultlock_enabled || die "this box's vault is locked, but $CONF names no vault admin key (VAULT_ADMIN_PUBKEY_FILE) — run: $(basename "$0") setup"
}

# Run one devbox-vault-admin command on the box with the vault admin key. Never the
# forwarded agent and never the login user. The key is used from the Touch ID agent
# (Secretive) unless its private half sits beside the public file (a plain key: tests,
# or an operator machine without a Secure Enclave). All calls in one devbox run share one
# connection, so a load of many files asks for one touch, and it is closed on exit.
vault_admin() {
  local host=$1; shift
  local pub=$VAULT_ADMIN_PUBKEY_FILE
  # VAULT_ADMIN_FRESH=1: a connection of its own, so this one call needs its own touch.
  if [ "${VAULT_ADMIN_FRESH:-0}" = 1 ]; then
    set -- -o ControlPath=none "$VAULTOP_USER@$host" "$@"
  else
    set -- -o ControlMaster=auto -o "ControlPath=$HOME/.ssh/dbx-$$-%C" -o ControlPersist=60 "$VAULTOP_USER@$host" "$@"
  fi
  set -- -a -T -p "$SSH_PORT" -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$@"
  if [ -f "${pub%.pub}" ] && [ "${pub%.pub}" != "$pub" ]; then
    set -- -i "${pub%.pub}" -o IdentityAgent=none "$@"
    # An sk- key from `devbox setup` is a handle to a Secure Enclave key (Touch ID).
    case "$(awk '{ print $1; exit }' "$pub")" in
      sk-*) [ ! -f "$TOUCHID_SK_PROVIDER" ] || set -- -o "SecurityKeyProvider=$TOUCHID_SK_PROVIDER" "$@" ;;
    esac
  else
    [ -S "$TOUCHID_AGENT_SOCK" ] || die "the Touch ID key agent is not running ($TOUCHID_AGENT_SOCK) — open Secretive, or run: $(basename "$0") setup"
    set -- -i "$pub" -o "IdentityAgent=$TOUCHID_AGENT_SOCK" "$@"
  fi
  ssh "$@"
}

# Call once, in the main shell (not in a pipeline or $(...)), before the first vault_admin
# of a run: it arranges for the shared connection to be closed when devbox exits.
vault_admin_begin() {
  [ -z "${_VAULT_ADMIN_HOST:-}" ] || return 0
  _VAULT_ADMIN_HOST=$1
  printf 'Touch ID: devbox is about to run vault commands on %s (vault admin key)\n' "$1" >&2
  # shellcheck disable=SC2064
  trap "ssh -o 'ControlPath=$HOME/.ssh/dbx-$$-%C' -p '$SSH_PORT' -O exit '$VAULTOP_USER@$1' >/dev/null 2>&1 || true" EXIT
}

# The unseal key: from the keys file while it is still on this machine, else typed or
# pasted at a prompt that does not echo. Never printed, never on a command line.
vault_unseal_key() {
  local k=""
  if [ -f "$VAULT_KEYS_FILE" ]; then
    k=$(jq -r '.unseal_keys_b64[0] // empty' "$VAULT_KEYS_FILE")
  elif [ -t 0 ]; then
    printf 'unseal key (hidden; paste it and press Enter): ' >&2
    IFS= read -rs k; printf '\n' >&2
  fi
  [ -n "$k" ] || die "no unseal key: $VAULT_KEYS_FILE is not here and there is no terminal to ask on"
  printf '%s' "$k"
}

# Through devbox-vault when it is installed (it outlives the final lock-out), else the getter.
vault_unsealed_locked() {
  ssh_box "$1" 'if [ -x /usr/local/sbin/devbox-vault ]; then sudo -n /usr/local/sbin/devbox-vault status | grep -qx "vault: open"; else sudo -n /usr/local/sbin/devbox-secrets-get --unsealed; fi' </dev/null 2>/dev/null
}

vault_status_locked() {
  local host=$1
  if vault_unsealed_locked "$host"; then echo "OpenBao: running (locked: own user, socket only); sealed=false"
  else echo "OpenBao: sealed or not running — run: $(basename "$0") vault unseal"; fi
}

vault_unseal_locked() {
  local host=$1 out
  vault_admin_begin "$host"
  out=$(vault_unseal_key | vault_admin "$host" unseal) || die "unseal failed on $host (see above)"
  printf '%s\n' "$out" | grep -q '"sealed":false' || die "unseal failed (vault still sealed) — is this the right unseal key for this box?"
  log "vault unsealed."
  case "$out" in
    *"app token: valid"*) log "app token: valid" ;;
    *)
      [ -f "$VAULT_KEYS_FILE" ] || die "the box's vault token is dead and $VAULT_KEYS_FILE is not here to mint a new one"
      jq -r '.root_token // empty' "$VAULT_KEYS_FILE" | tr -d '\n' | vault_admin "$host" mint \
        || die "could not mint the box's vault token (see above)"
      ;;
  esac
  case "$out" in
    *"auto-seal: in "*) log "auto-seal armed — the vault seals itself $(printf '%s\n' "$out" | sed -n 's/^auto-seal: in //p') from now" ;;
    *) [ -z "${AUTOSEAL_TTL:-}" ] || warn "AUTOSEAL_TTL is set but the box has no seal timer — run: $(basename "$0") configure --admin" ;;
  esac
  session_rematerialize "$host"
}

# devbox vault seal — close the vault now. It stays closed until the next unseal; linked
# files already made stay until logout, and commands already running keep their values.
vault_seal_locked() {
  local host=$1 out
  vault_admin_begin "$host"
  out=$(vault_admin "$host" seal </dev/null) || die "seal failed on $host (see above)"
  printf '%s\n' "$out" | grep -q '"sealed":true' || die "the vault did not report sealed: $out"
  log "vault sealed."
}

# Re-materialize the login user's linked files for a live session (no-op without one).
session_rematerialize() {
  ssh_box "$1" 'bash -s' <<'EOF'
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
# No user manager == no live session; secrets materialize fresh on next login.
if ! systemctl --user show-environment >/dev/null 2>&1; then
  echo "devbox-secrets: no active login session — secrets will materialize on next login"
  exit 0
fi
# A locked-out box has no such service: the linked files are gone, and there is nothing to do or say.
systemctl --user cat devbox-secrets.service >/dev/null 2>&1 || exit 0
if systemctl --user restart devbox-secrets.service 2>/dev/null; then
  echo "devbox-secrets: re-materialized for the active session"
else
  echo "devbox-secrets: service not installed or restart failed — check 'systemctl --user status devbox-secrets'" >&2
fi
EOF
}

# ---- the one-time move -----------------------------------------------------------
# Fingerprints are sha256 of each entry's stored JSON: enough to prove "same content"
# without a value ever leaving the box or reaching a log. They are kept root-only.
vault_migrate_script() { # $1 = move | verify | undo
  printf "LOGIN='%s'\nMOUNT='%s'\nPHASE='%s'\n" "$DEVBOX_USER" "$VAULT_MOUNT" "$1"
  cat <<'EOF'
set -eu
[ "$(id -u)" = 0 ] || { echo "migrate: this must run as root" >&2; exit 1; }
umask 077
OLD="/home/$LOGIN/.config/devbox"
BK=/var/backups/devbox-bao
SOCK=/run/devbox-bao/bao.sock
MARK=/etc/devbox/vault-locked
TOK=/var/lib/devbox-vaultop/app-token
fingerprints() { # uses BAO_ADDR + BAO_TOKEN from the environment -> "<name> <sha256>" lines
  local names n
  names=$(bao kv list -mount="$MOUNT" -format=json 2>/dev/null | jq -r '.[]' 2>/dev/null || true)
  for n in $names; do
    printf '%s %s\n' "$n" "$(bao kv get -mount="$MOUNT" -format=json "$n" | jq -cS '.data.data' | sha256sum | cut -d' ' -f1)"
  done | sort
}
links() { # the login user's linked files -> "<dest> <sha256 | missing>" lines
  local proj dest rest
  [ -f "$OLD/secrets.map" ] || return 0
  while read -r proj dest rest || [ -n "$proj" ]; do
    case "$proj" in ''|\#*) continue ;; esac
    if [ -f "$dest" ]; then printf '%s %s\n' "$dest" "$(sha256sum < "$dest" | cut -d' ' -f1)"
    else printf '%s missing\n' "$dest"; fi
  done < "$OLD/secrets.map" | sort
}
wait_new() { local i; for i in $(seq 1 40); do curl -fsS --max-time 2 --unix-socket "$SOCK" http://bao/v1/sys/seal-status >/dev/null 2>&1 && return 0; sleep 0.5; done; return 1; }
back_to_old() {
  systemctl disable --now devbox-openbao.service devbox-vault-renew.timer >/dev/null 2>&1 || true
  rm -f "$MARK"
  systemctl enable --now devbox-vault.service >/dev/null 2>&1 || true
}

case "$PHASE" in
move)
  [ ! -f "$MARK" ] || { echo "migrate: this box's vault is already locked -- nothing to move"; exit 0; }
  [ -x /usr/local/sbin/devbox-vault-admin ] || { echo "migrate: the root-owned files are not installed -- run: devbox configure --admin" >&2; exit 1; }
  [ -d "$OLD/openbao-data" ] || { echo "migrate: no OpenBao data at $OLD/openbao-data" >&2; exit 1; }
  [ -z "$(ls -A /var/lib/devbox-bao/data 2>/dev/null)" ] || { echo "migrate: /var/lib/devbox-bao/data is not empty -- refusing to overwrite it" >&2; exit 1; }
  curl -fsS --max-time 5 http://127.0.0.1:8200/v1/sys/seal-status 2>/dev/null | jq -e '.sealed==false' >/dev/null \
    || { echo "migrate: the vault must be unsealed first, so every entry can be fingerprinted -- run: devbox vault unseal" >&2; exit 4; }
  [ -f "$OLD/vault.env" ] || { echo "migrate: no $OLD/vault.env (the current token)" >&2; exit 1; }
  ( . "$OLD/vault.env"; export BAO_ADDR BAO_TOKEN
    bao token lookup >/dev/null 2>&1 || { echo "migrate: the current token is dead -- run: devbox vault unseal" >&2; exit 1; }
    fingerprints > "$BK/fingerprints.pre" )
  links > "$BK/links.pre"
  echo "migrate: fingerprinted $(grep -c . "$BK/fingerprints.pre" || true) entr(ies) and $(grep -c . "$BK/links.pre" || true) linked file(s)"
  systemctl stop devbox-vault-autoseal.timer >/dev/null 2>&1 || true
  systemctl disable devbox-vault-autoseal.timer >/dev/null 2>&1 || true
  systemctl stop devbox-vault.service
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  extra=""; for f in vault.env seal-token; do [ -f "$OLD/$f" ] && extra="$extra $f"; done
  # shellcheck disable=SC2086
  tar -C "$OLD" -cpf "$BK/pre-move-$ts.tar" openbao-data openbao.hcl $extra
  chmod 600 "$BK/pre-move-$ts.tar"
  echo "migrate: backup written to $BK/pre-move-$ts.tar (root-only)"
  cp -a "$OLD/openbao-data/." /var/lib/devbox-bao/data/
  chown -R op-bao:op-bao /var/lib/devbox-bao/data
  chmod -R go-rwx /var/lib/devbox-bao/data
  systemctl disable devbox-vault.service >/dev/null 2>&1 || true
  systemctl enable --now devbox-openbao.service >/dev/null 2>&1 || true
  if ! wait_new; then
    echo "migrate: the new OpenBao did not start (journalctl -u devbox-openbao) -- going back" >&2
    rm -rf /var/lib/devbox-bao/data; install -d -o op-bao -g op-bao -m 0700 /var/lib/devbox-bao/data
    back_to_old; exit 1
  fi
  date -u +%Y-%m-%dT%H:%M:%SZ > "$MARK"; chmod 644 "$MARK"
  echo "migrate: OpenBao now runs as op-bao on its socket (sealed); the old copy is untouched at $OLD/openbao-data"
  ;;
verify)
  [ -f "$MARK" ] || { echo "migrate: this box's vault is not locked" >&2; exit 1; }
  [ -s "$TOK" ] || { echo "migrate: no app token yet" >&2; exit 1; }
  BAO_ADDR="unix://$SOCK" BAO_TOKEN="$(cat "$TOK")" fingerprints > "$BK/fingerprints.post"
  n=$(grep -c . "$BK/fingerprints.pre" || true)
  if ! cmp -s "$BK/fingerprints.pre" "$BK/fingerprints.post"; then
    echo "migrate: entries DIFFER after the move (names only):" >&2
    diff "$BK/fingerprints.pre" "$BK/fingerprints.post" | awk '/^[<>]/ {print "  " $1 " " $2}' >&2 || true
    exit 1
  fi
  echo "  ok    all $n entr(ies) have the same content as before the move"
  # Linked files exist only while the login user has a session, and its service writes
  # them just after login -- so give them a moment, and check only those that were there
  # before the move.
  want=$(grep -v ' missing$' "$BK/links.pre" || true)
  skipped=$(grep -c ' missing$' "$BK/links.pre" || true)
  i=0
  while :; do
    links > "$BK/links.post"
    have=$(grep -v ' missing$' "$BK/links.post" | grep -Fxf <(printf '%s\n' "$want") || true)
    [ "$have" = "$want" ] && break
    i=$((i+1)); [ "$i" -lt 20 ] || break
    sleep 1
  done
  if [ "$have" != "$want" ]; then
    echo "migrate: linked files DIFFER after the move (paths only):" >&2
    diff <(printf '%s\n' "$want") <(grep -v ' missing$' "$BK/links.post" || true) | awk '/^[<>]/ {print "  " $1 " " $2}' >&2 || true
    exit 1
  fi
  echo "  ok    all $(printf '%s' "$want" | grep -c . || true) linked file(s) are where they were, with the same content"
  [ "$skipped" = 0 ] || echo "  note  $skipped linked file(s) did not exist before the move (no login session then) -- not compared"
  ! ss -ltn 2>/dev/null | grep -q '127.0.0.1:8200 ' && echo "  ok    nothing listens on the old port" || { echo "  FAIL  something still listens on 127.0.0.1:8200" >&2; exit 1; }
  su -s /bin/sh "$LOGIN" -c "test ! -r /var/lib/devbox-bao/data && test ! -r '$TOK' && ! curl -fsS --max-time 2 --unix-socket '$SOCK' http://bao/v1/sys/seal-status" >/dev/null 2>&1 \
    && echo "  ok    $LOGIN (without sudo) cannot read the data, the token, or reach the socket" \
    || { echo "  FAIL  $LOGIN can still reach the data, the token or the socket" >&2; exit 1; }
  [ -s /var/log/devbox-bao/audit.log ] && echo "  ok    the audit log is being written" || { echo "  FAIL  the audit log is empty" >&2; exit 1; }
  systemctl enable --now devbox-vault-renew.timer >/dev/null 2>&1 || true
  echo "migrate: verified"
  ;;
undo)
  [ -d "$OLD/openbao-data" ] || { echo "migrate: the old copy at $OLD/openbao-data is gone -- restore it from $BK first" >&2; exit 1; }
  back_to_old
  # Nothing is deleted: the moved copy is set aside (root-only), which also leaves the
  # way clear for another `vault migrate`.
  if [ -n "$(ls -A /var/lib/devbox-bao/data 2>/dev/null)" ]; then
    aside="$BK/undone-$(date -u +%Y%m%dT%H%M%SZ)"
    mv /var/lib/devbox-bao/data "$aside"; chown -R root:root "$aside"; chmod 700 "$aside"
    install -d -o op-bao -g op-bao -m 0700 /var/lib/devbox-bao/data
    rm -f /var/lib/devbox-vaultop/app-token      # it belongs to the copy just set aside
    echo "migrate: the moved copy was set aside at $aside -- anything loaded since the move is only there"
  fi
  echo "migrate: back on the old OpenBao (sealed)."
  ;;
*) echo "migrate: unknown phase" >&2; exit 2 ;;
esac
EOF
}

vault_migrate() {
  [ "$OS" = linux ] || die "vault migrate is for Linux boxes"
  vaultlock_enabled || die "$CONF names no vault admin key (VAULT_ADMIN_PUBKEY_FILE) — run: $(basename "$0") setup"
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0'
  if [ "${1:-}" = --undo ]; then
    log "putting the vault on $host back as it was"
    vault_migrate_script undo | box_root "$host" || die "undo failed (see above)"
    box_fact_unset vault-locked "$host"; _VAULT_LOCKED=0
    warn "the old vault is sealed — on this machine run: $(basename "$0") vault unseal"
    return
  fi
  [ $# -eq 0 ] || die "usage: $(basename "$0") vault migrate [--undo]"
  [ -f "$VAULT_KEYS_FILE" ] || die "no $VAULT_KEYS_FILE — the move needs the unseal key and root token once"
  log "moving the vault on $host to its own locked user (backup first; the old copy stays)"
  vault_migrate_script move | box_root "$host" || die "the move did not happen (see above) — nothing was changed that needs undoing"
  _VAULT_LOCKED=1
  vault_unseal_locked "$host"
  # The login user's session script must be the version that asks the getter.
  os_install_session_secrets "$host"
  session_rematerialize "$host"
  log "checking every entry and linked file against the fingerprints taken before the move"
  vault_migrate_script verify | box_root "$host" \
    || die "the check FAILED (see above). The old vault is untouched — go back with: $(basename "$0") vault migrate --undo"
  box_fact_set vault-locked "$host"
  log "vault moved and verified. The old tokens and the old copy are still on the box — see 'old copies' in deploy/README.md before removing any."
}
