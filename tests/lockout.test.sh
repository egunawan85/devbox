#!/usr/bin/env bash
# Regression suite for the final lock-out (deploy/lib/lockout.sh).
#
# Laptop side only: the root scripts are built and checked, never run. The lock-out
# itself — refusing, applying, the automatic undo, and probing as the locked-out user —
# is rehearsed on a throwaway box (see deploy/README.md).
#
# Run: tests/lockout.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/lockout-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"
mkdir -p "$H/.ssh" "$H/.config/devbox/example"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
echo "ecdsa-sha2-nistp256 AAAAfakevaultblob0001 devbox-touch-vault@secretive.example.local" > "$H/.ssh/devbox_vault_admin.pub"
echo "sk-ssh-ed25519@openssh.com AAAAfakeadminblob0001 example-admin" > "$H/.ssh/id_admin.pub"
conf() {
  cat > "$CONF" <<EOT
DROPLET_NAME=example
REGION=xx1
SIZE=s-1
IMAGE=ubuntu
TAG=example
FIREWALL_NAME=example-fw
DEVBOX_USER=example
SSH_PORT=2222
SSH_PUBKEY_FILES="$H/.ssh/id_ed25519.pub"
REPO_URL=git@example.invalid:example/example.git
REPO_BRANCH=main
REPO_DIR=/home/example/devbox
EOT
  cat >> "$CONF"
}
render() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    for l in common setup secretsdir vaultlock vaulthelper lockout; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; "$@"' _ "$@" 2>&1
}

echo "the root scripts"
conf <<EOT
ADMIN_PUBKEY_FILES="$H/.ssh/id_admin.pub"
VAULT_ADMIN_PUBKEY_FILE="$H/.ssh/devbox_vault_admin.pub"
EOT
for m in apply check undo; do
  s=$(render lockout_script "$m"); rc=$?
  check "$m: builds and is valid bash" '[ $rc -eq 0 ] && printf "%s\n" "$s" | bash -n' "$s"
done
s=$(render lockout_script apply)
check "it names the login user, the admin and the repository" 'has "$s" "LOGIN='\''example'\''" && has "$s" "ADMIN='\''ghost'\''" && has "$s" "REPO_URL='\''git@example.invalid:example/example.git'\''"'
check "no confirmation is given unless asked for" 'has "$s" "DEPLOYS_OK='\''0'\''" && has "$s" "DOCKER_OK='\''0'\''" && has "$s" "KEEP_FWD='\''0'\''"'
check "it refuses before it changes: the refusals come first" '[ "$(printf "%s\n" "$s" | grep -n "nothing was changed" | head -1 | cut -d: -f1)" -lt "$(printf "%s\n" "$s" | grep -n "gpasswd -d" | head -1 | cut -d: -f1)" ]'
check "a failed check undoes the change" 'has "$s" "check(s) FAILED -- undoing everything"'
check "the helpers'\'' own sudo rules are kept" 'has "$s" "92-devbox-vault|95-devbox-deploy) continue"'
check "the deploy command has a second name: its rule is one the lock-out expects, and it checks that name is that program" 'has "$s" "NOPASSWD: /usr/local/sbin/devbox-ops" && has "$s" "devbox-ops is devbox-deploy itself" && has "$s" "readlink -f /usr/local/sbin/devbox-ops"'
check "old vault copies are moved, not deleted" 'has "$s" "mv \"\$HOMEDIR/\$f\" \"\$B/old-vault/\$n\""'
s=$(render admin_root_body)
check "configure --admin removes links from root'\''s PATH into the login user'\''s home" 'has "$s" "it pointed into"'

echo "login-lock: only the Touch ID key logs in as the login user"
echo "sk-ecdsa-sha2-nistp256@openssh.com AAAAfaketouchblob0001 devbox-touch-login" > "$H/.ssh/devbox_touch_login.pub"
conf <<EOT
ADMIN_PUBKEY_FILES="$H/.ssh/id_admin.pub"
VAULT_ADMIN_PUBKEY_FILE="$H/.ssh/devbox_vault_admin.pub"
LOGIN_PUBKEY_FILE="$H/.ssh/devbox_touch_login.pub"
EOT
render2() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    for l in common setup secretsdir vaultlock vaulthelper lockout loginlock; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; "$@"' _ "$@" 2>&1
}
for m in lock undo; do
  s=$(render2 loginlock_script "$m"); rc=$?
  check "$m: builds and is valid bash" '[ $rc -eq 0 ] && printf "%s\n" "$s" | bash -n' "$s"
done
s=$(render2 loginlock_script lock)
check "the key file holds the Touch ID key and nothing else" 'has "$s" "sk-ecdsa-sha2-nistp256@openssh.com AAAAfaketouchblob0001 devbox-touch-login" && ! has "$s" "AAAAfakeloginblob0001"'
check "sshd is told to read only the root-owned file" 'has "$s" "AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u"'
check "the admin user'\''s settings must come out unchanged" 'has "$s" "would change \$ADMIN'\''s login settings"'
s=$(render2 loginlock_cmd 192.0.2.1 </dev/null); check "it will not run without a terminal to confirm on" 'has "$s" "must be run on a terminal"' "$s"
s=$(render2 loginlock_cmd 192.0.2.1 --bogus); check "an unknown argument is refused" 'has "$s" "usage:"' "$s"

echo "the command"
s=$(render lockout_cmd 192.0.2.1 --bogus); check "an unknown argument is refused" 'has "$s" "usage:"' "$s"
s=$(render lockout_cmd 192.0.2.1 </dev/null); check "it will not run without a terminal to confirm on" 'has "$s" "must be run on a terminal"' "$s"
s=$(render lockout_cmd 192.0.2.1 --undo </dev/null); check "nor will --undo" 'has "$s" "must be run on a terminal"' "$s"
conf <<EOT
VAULT_ADMIN_PUBKEY_FILE="$H/.ssh/devbox_vault_admin.pub"
EOT
s=$(render lockout_cmd 192.0.2.1 --check); check "a profile without an admin user is refused" 'has "$s" "needs the admin user"' "$s"
s=$(render lockout_cmd 192.0.2.1 --undo); check "so is --undo without an admin user" 'has "$s" "needs the admin user"' "$s"
conf <<EOT
ADMIN_USER=ghost
ADMIN_PUBKEY_FILES="$H/.ssh/id_ghost.pub"
EOT
s=$(render lockout_cmd 192.0.2.1 --undo </dev/null); check "--undo is not refused for a missing vault key" 'has "$s" "must be run on a terminal"' "$s"
s=$(render lockout_cmd 192.0.2.1 --check); check "nor is the lock-out: the box itself is asked whether its vault is locked" '! has "$s" "on this profile" && has "$(render lockout_script check)" "the vault is locked and its helper is installed"' "$s"

echo
echo "lockout: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
