#!/usr/bin/env bash
# Regression suite for the locked vault (deploy/lib/vaultlock.sh) and the protected
# secrets folder (deploy/lib/secretsdir.sh).
#
# What runs here is the laptop side: the scripts that would be sent to a box are built
# and checked, never run (the move itself is rehearsed on a throwaway box — see
# deploy/README.md). Names, keys and secrets are invented. The folder tests make a real
# encrypted disk image, in a scratch folder, and are skipped where hdiutil does not exist.
#
# Run: tests/vaultlock.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI="$ROOT/deploy/devbox"
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/vaultlock-tests.XXXXXX")
cleanup() { hdiutil detach "$SCRATCH/cfg/devbox" >/dev/null 2>&1 || true; rm -rf "$SCRATCH"; }
trap cleanup EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"
mkdir -p "$H/.ssh" "$H/.config/devbox/example"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
echo "ecdsa-sha2-nistp256 AAAAfakevaultblob0001 devbox-touch-vault@secretive.example.local" > "$H/.ssh/devbox_vault_admin.pub"
conf() { # stdin = extra lines
  cat > "$CONF" <<EOF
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
EOF
  cat >> "$CONF"
}
# render FUNCTION [ARG] — what that function prints, with the profile loaded.
render() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"; . "$SCRIPT_DIR/lib/setup.sh"
    . "$SCRIPT_DIR/lib/secretsdir.sh"; . "$SCRIPT_DIR/lib/vaultlock.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; "$@"' _ "$@" 2>&1
}

echo "the root-owned files for a locked vault"
conf <<EOF
VAULT_ADMIN_PUBKEY_FILE="$H/.ssh/devbox_vault_admin.pub"
EOF
printf 'example-web /home/example/web/.env\nexample-api.prd /home/example/api/.env\n' > "$H/.config/devbox/example/secrets.map"
s=$(render vaultlock_box_script); rc=$?
case "$s" in *"systemctl start devbox-openbao-seal.service, /usr/bin/systemctl restart devbox-openbao-seal.timer"*) ok "the vault key may seal, and nothing more, through sudo" ;; *) bad "the vault key may seal, and nothing more, through sudo" ;; esac
case "$s" in *"TTL=''"*) ok "no seal time is passed when AUTOSEAL_TTL is unset" ;; *) bad "no seal time is passed when AUTOSEAL_TTL is unset" ;; esac
case "$s" in *'if [ "$arg" = --all ]'*) ok "the getter can hand over every listed project in one call" ;; *) bad "the getter can hand over every listed project in one call" ;; esac
check "the script is built"                        '[ $rc -eq 0 ] && [ -n "$s" ]' "$s"
check "it is valid bash"                           'printf "%s\n" "$s" | bash -n'
check "the helpers inside it are valid bash"       'for m in HELPER GETTER; do printf "%s\n" "$s" | sed -n "/<<.$m. /,/^$m\$/p" | sed "1d;\$d" | bash -n || exit 1; done'
check "the key is restricted and has no pty"       'printf "%s\n" "$s" | grep -q "^restrict ecdsa-sha2-nistp256 AAAAfakevaultblob0001 devbox-vault-admin$"'
check "sshd forces the one command"                'printf "%s\n" "$s" | grep -q "ForceCommand /usr/local/sbin/devbox-vault-admin"'
check "OpenBao gets a socket and no TCP listener"  'printf "%s\n" "$s" | grep -q "listener \"unix\"" && ! printf "%s\n" "$s" | grep -q "listener \"tcp\""'
check "the audit log is declared"                  'printf "%s\n" "$s" | grep -q "file_path = \"/var/log/devbox-bao/audit.log\""'
check "the getter is limited to the projects in the map" 'printf "%s\n" "$s" | sed -n "/^ALLOW=/,/^DEVBOX_ALLOW/p" | grep -qx "example-api.prd" && printf "%s\n" "$s" | sed -n "/^ALLOW=/,/^DEVBOX_ALLOW/p" | grep -qx "example-web"'
check "the sudo rule names the getter only"        'printf "%s\n" "$s" | grep -q "ALL=(root) NOPASSWD: /usr/local/sbin/devbox-secrets-get"'
check "the same input gives the same script"       '[ "$s" = "$(render vaultlock_box_script)" ]'
body=$(render admin_root_body)
check "the root part of configure includes it"     'case "$body" in *devbox-vault-admin*) true ;; *) false ;; esac'
for ph in move verify undo; do
  check "the $ph step of the move is valid bash"   'render vault_migrate_script '"$ph"' | bash -n'
done
check "no step of the move deletes the old data"   '! render vault_migrate_script move | grep -q "rm -rf \"\$OLD\|rm -rf /home"'

echo "keys that are refused"
echo "ssh-rsa AAAAfakersablob0001 example" > "$H/.ssh/devbox_vault_admin.pub"
s=$(render vaultlock_box_script); rc=$?
check "an RSA key"                                 '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "unsupported key type"' "$s"
printf 'ssh-ed25519 AAAAone a\nssh-ed25519 AAAAtwo b\n' > "$H/.ssh/devbox_vault_admin.pub"
s=$(render vaultlock_box_script); rc=$?
check "a file with two keys"                       '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "exactly one public key"' "$s"
echo 'ssh-ed25519 AAAA$(id) x' > "$H/.ssh/devbox_vault_admin.pub"
s=$(render vaultlock_box_script); rc=$?
check "a key with shell characters in it"          '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "not a public key"' "$s"
echo "ecdsa-sha2-nistp256 AAAAfakevaultblob0001 devbox-touch-vault@secretive.example.local" > "$H/.ssh/devbox_vault_admin.pub"

echo "a profile without a vault admin key"
conf </dev/null
body=$(render admin_root_body)
check "the root part leaves the vault alone"       'case "$body" in *devbox-vault-admin*) false ;; *) [ -n "$body" ] ;; esac'
s=$(render vault_migrate); rc=$?
check "vault migrate is refused, and says why"     '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "names no vault admin key"' "$s"

echo "the protected secrets folder"
if ! command -v hdiutil >/dev/null 2>&1; then
  echo "  skip  no hdiutil on this machine"
else
  R="$SCRATCH/cfg/devbox"; IMG="$SCRATCH/cfg/devbox.sparseimage"
  mkdir -p "$R/example/secrets"; chmod 700 "$R"
  printf 'EXAMPLE_TOKEN=fake-value-0001\n' > "$R/example/secrets/example-web.env"
  printf '{"fake":true}' > "$R/example/vault-keys.json"; chmod 600 "$R/example/vault-keys.json"
  dx() { HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_SECRETS_ROOT="$R" DEVBOX_SECRETS_IMAGE="$IMG" DEVBOX_SECRETS_SIZE=20m "$CLI" -p example "$@" 2>&1; }
  s=$(dx secrets status)
  check "before: reported as not protected"        'printf "%s" "$s" | grep -q "NOT protected"' "$s"
  s=$(printf '\0' | dx secrets init); rc=$?
  check "an empty password is refused"             '[ $rc -ne 0 ] && [ ! -f "$IMG" ] && [ -f "$R/example/secrets/example-web.env" ]' "$s"
  s=$(printf 'fake-pass-0001\0' | dx secrets init); rc=$?
  check "init succeeds and leaves it open"         '[ $rc -eq 0 ] && dx secrets status | grep -q "open at"' "$s"
  check "the files are there, with their modes"    '[ "$(cat "$R/example/secrets/example-web.env")" = "EXAMPLE_TOKEN=fake-value-0001" ] && [ "$(stat -f %Lp "$R/example/vault-keys.json")" = 600 ]'
  check "the plain copy is kept, not deleted"      'ls -d "$R".plain-* >/dev/null 2>&1 && [ -f "$(ls -d "$R".plain-* | head -1)/example/secrets/example-web.env" ]'
  s=$(printf 'x\0' | dx secrets init); rc=$?
  check "a second init is refused"                 '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "already protected"' "$s"
  s=$(dx secrets close); rc=$?
  check "close succeeds"                           '[ $rc -eq 0 ] && dx secrets status | grep -q "closed"' "$s"
  check "closed: the folder is empty"              '[ -z "$(ls -A "$R")" ]'
  check "closed: no value is readable in the image" '! strings "$IMG" | grep -q "fake-value-0001"'
  s=$(DEVBOX_HOME="$R/example" dx vault unseal </dev/null); rc=$?
  check "closed: a vault command stops and says to open it" '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "secrets open"' "$s"
  s=$(DEVBOX_HOME="$R/example" dx configure </dev/null); rc=$?
  check "closed: configure stops too"              '[ $rc -ne 0 ] && printf "%s" "$s" | grep -q "secrets open"' "$s"
  s=$(printf 'wrong-pass\0' | dx secrets open); rc=$?
  check "a wrong password does not open it"        '[ $rc -ne 0 ] && [ -z "$(ls -A "$R")" ]' "$s"
  s=$(printf 'fake-pass-0001\0' | dx secrets open); rc=$?
  check "the right password opens it"              '[ $rc -eq 0 ] && [ -f "$R/example/secrets/example-web.env" ]' "$s"
  s=$(dx secrets open); rc=$?
  check "opening an open folder changes nothing"   '[ $rc -eq 0 ] && printf "%s" "$s" | grep -q "already open"' "$s"
  dx secrets close >/dev/null
  touch "$R/stray"
  s=$(printf 'fake-pass-0001\0' | dx secrets open); rc=$?
  check "a stray file in the closed folder blocks opening, and is not hidden" '[ $rc -ne 0 ] && [ -f "$R/stray" ]' "$s"
  rm -f "$R/stray"
fi

printf '\nvaultlock: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
