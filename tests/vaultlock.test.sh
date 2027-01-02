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

echo "an entry taken out of the vault"
# The forced command itself, with a stand-in for bao that says what it was asked.
printf '%s\n' "$s" | sed -n "/<<.HELPER. /,/^HELPER\$/p" | sed '1d;$d' > "$SCRATCH/admin"
mkdir -p "$SCRATCH/bin"; echo faketoken > "$SCRATCH/tok"
cat > "$SCRATCH/bin/bao" <<'EOF'
#!/bin/bash
echo "bao $*" >> "$BAOLOG"
case "$*" in
  "kv list -mount=empty "*) echo "No value found at empty/metadata" >&2; exit 2 ;;
  "kv list -mount=broken "*) echo "connection refused" >&2; exit 2 ;;
  "kv list "*) echo '["example-api.prd","example-api.prd.__raw__","example-gone","example-half.__raw__"]' ;;
  "kv metadata delete -mount=secret example-api.prd.__raw__") exit 1 ;;
esac
EOF
chmod +x "$SCRATCH/bin/bao"
admin() { : > "$SCRATCH/baolog"; sed "s|^TOK=.*|TOK=$SCRATCH/tok|" "$SCRATCH/admin" > "$SCRATCH/admin.run"; SSH_ORIGINAL_COMMAND="$1" BAOLOG="$SCRATCH/baolog" PATH="$SCRATCH/bin:$PATH" bash "$SCRATCH/admin.run" 2>&1; }
out=$(admin "forget secret example-gone"); rc=$?
check "forget removes the entry and every version of it" '[ $rc -eq 0 ] && [ "$out" = "forgot secret/example-gone" ] && grep -qx "bao kv metadata delete -mount=secret example-gone" "$SCRATCH/baolog" && [ "$(grep -c " delete " "$SCRATCH/baolog")" = 1 ]' "$rc $out"
out=$(admin "forget secret example-api.prd"); rc=$?
check "the file kept beside the values goes too, and its staying is a failure that is said" '[ $rc -eq 1 ] && grep -qx "bao kv metadata delete -mount=secret example-api.prd" "$SCRATCH/baolog" && case "$out" in *"example-api.prd.__raw__ was NOT removed"*) true ;; *) false ;; esac' "$rc $out"
out=$(admin "forget secret example-half"); rc=$?
check "what a removal that stopped half-way left is removed by asking again" '[ $rc -eq 0 ] && grep -qx "bao kv metadata delete -mount=secret example-half.__raw__" "$SCRATCH/baolog"' "$rc $out"
out=$(admin "forget broken example-gone"); rc=$?
check "a vault that cannot be listed is not said to lack the entry" '[ $rc -eq 1 ] && ! grep -q " delete " "$SCRATCH/baolog" && case "$out" in *"no entry"*) false ;; *) true ;; esac' "$rc $out"
out=$(admin "entries empty"); rc=$?
check "a mount with nothing in it lists as nothing, without failing" '[ $rc -eq 0 ] && [ -z "$out" ]' "$rc $out"
out=$(admin "entries broken"); rc=$?
check "a vault that cannot be listed fails" '[ $rc -eq 1 ]' "$rc $out"
out=$(admin "forget secret example-never"); rc=$?
check "an entry the vault does not have is said so, and nothing is removed" '[ $rc -eq 3 ] && ! grep -q " delete " "$SCRATCH/baolog"' "$rc $out"
for w in "forget secret" "forget secret -x" "forget secret a/b" "forget secret ../x" "forget -m example-gone" "forget secret .." "forget secret example-gone.__raw__" "forget secret example-gone example-api.prd" "entries" "entries secret more"; do
  out=$(admin "$w"); rc=$?
  check "refused, and bao is not asked: $w" '[ $rc -eq 2 ] && [ ! -s "$SCRATCH/baolog" ]' "$rc $out"
done
out=$(admin "forget secret *"); rc=$?
check "a star is a name like no other, not every entry" '[ $rc -eq 2 ] && [ ! -s "$SCRATCH/baolog" ]' "$rc $out"
out=$(admin "entries secret"); rc=$?
check "entries prints names" '[ $rc -eq 0 ] && [ "$(printf "%s" "$out" | head -1)" = "example-api.prd" ]' "$rc $out"
: > "$SCRATCH/tok"; out=$(admin "forget secret example-gone"); rc=$?
check "with no app token, nothing is tried" '[ $rc -eq 1 ] && [ ! -s "$SCRATCH/baolog" ]' "$rc $out"
# The laptop's side: an entry that still has its file here is left alone.
mkdir -p "$H/.config/devbox/example/secrets"; echo "EXAMPLE_KEY=fake-value" > "$H/.config/devbox/example/secrets/example-api.prd.env"
out=$(render vault_forget example-api.prd); rc=$?
check "forget refuses an entry whose file is still kept here" '[ $rc -ne 0 ] && case "$out" in *"still has its file here"*) true ;; *) false ;; esac' "$rc $out"
out=$(render vault_forget example-api.prd.__raw__); rc=$?
check "the file kept beside an entry is not named on its own" '[ $rc -ne 0 ] && case "$out" in *"name the entry itself"*) true ;; *) false ;; esac' "$rc $out"
out=$(render vault_forget "a b"); rc=$?
check "a name that is not a name is refused" '[ $rc -ne 0 ] && case "$out" in *"invalid entry name"*) true ;; *) false ;; esac' "$rc $out"
out=$(render vault_forget); rc=$?
mkdir -p "$H/.config/devbox/example/secrets/example-api"; echo "EXAMPLE_KEY=fake-value" > "$H/.config/devbox/example/secrets/example-api/prd.env"
out=$(render vault_forget example-api.prd); rc=$?
check "two files for the one entry: still refused" '[ $rc -ne 0 ] && case "$out" in *"still has its file here"*) true ;; *) false ;; esac' "$rc $out"
rm -rf "$H/.config/devbox/example/secrets"
out=$(render vault_forget example-api.prd); rc=$?
check "with no secrets folder to look in, nothing is removed" '[ $rc -ne 0 ] && case "$out" in *"secrets folder is not there"*) true ;; *) false ;; esac' "$rc $out"
mkdir -p "$H/.config/devbox/example/secrets"
# The way through, with the box stood in for.
thru() { render eval 'vault_locked_host() { printf box; }; vault_admin_begin() { :; }; vault_admin() { shift; echo "ADMIN $*" >&2; '"$1"'; }; '"$2"; }
out=$(thru 'echo "forgot secret/example-gone"' 'vault_forget example-gone'); rc=$?
check "an entry with no file here is removed, in one asking of the box" '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$out" | grep -c "^ADMIN forget secret example-gone$")" = 1 ]' "$rc $out"
out=$(thru 'return 1' 'vault_forget example-gone'); rc=$?
check "a removal the box did not finish is a failure here" '[ $rc -ne 0 ] && case "$out" in *"was not removed"*) true ;; *) false ;; esac' "$rc $out"
out=$(thru 'printf "example-api.prd\nexample-api.prd.__raw__\nexample-gone\n"' 'vault_entries' 2>&1); rc=$?
check "entries: the names, without the files kept beside them" '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$out" | grep -v "^ADMIN" | tr "\n" " ")" = "example-api.prd example-gone " ]' "$rc $out"
out=$(thru 'return 2' 'vault_entries'); rc=$?
check "entries that could not be had are a failure, not an empty vault" '[ $rc -ne 0 ] && case "$out" in *"could not list"*) true ;; *) false ;; esac' "$rc $out"
# Every entry with no file here, in one go.
echo "EXAMPLE_KEY=fake-value" > "$H/.config/devbox/example/secrets/example-api.prd.env"
BOX='case "$1" in entries) printf "example-api.prd\nexample-api.prd.__raw__\nexample-gone\nexample-half.__raw__\n" ;; forget) echo "forgot $3" ;; esac'
out=$(thru "$BOX" 'vault_at_terminal() { true; }; vault_forget --no-file <<< yes'); rc=$?
check "forget --no-file removes what has no file here, and only that" '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$out" | grep -o "ADMIN forget secret [^ ]*" | tr "\n" " ")" = "ADMIN forget secret example-gone ADMIN forget secret example-half " ]' "$rc $out"
out=$(thru "$BOX" 'vault_at_terminal() { true; }; vault_forget --no-file <<< no'); rc=$?
check "anything but yes removes nothing" '[ $rc -ne 0 ] && ! printf "%s\n" "$out" | grep -q "ADMIN forget" && case "$out" in *"example-gone"*"nothing was removed"*) true ;; *) false ;; esac' "$rc $out"
out=$(thru "$BOX" 'vault_forget --no-file < /dev/null'); rc=$?
check "away from a terminal nothing is removed" '[ $rc -ne 0 ] && ! printf "%s\n" "$out" | grep -q "ADMIN forget" && case "$out" in *"2 of the 3 entries"*"answered at a terminal"*) true ;; *) false ;; esac' "$rc $out"
out=$(thru 'case "$1" in entries) printf "example-api.prd\nexample-bad\nexample-gone\n" ;; forget) [ "$3" != example-bad ] ;; esac' 'vault_at_terminal() { true; }; vault_forget --no-file <<< yes'); rc=$?
check "one that would not go does not keep the rest, and is named" '[ $rc -ne 0 ] && printf "%s\n" "$out" | grep -q "ADMIN forget secret example-gone" && case "$out" in *"removed from the vault on box: 1 entries"*"NOT removed"*"example-bad"*) true ;; *) false ;; esac' "$rc $out"
out=$(thru 'case "$1" in entries) return 1 ;; esac' 'vault_at_terminal() { true; }; vault_forget --no-file <<< yes'); rc=$?
check "a vault that could not be listed: nothing is removed" '[ $rc -ne 0 ] && ! printf "%s\n" "$out" | grep -q "ADMIN forget" && case "$out" in *"could not list"*) true ;; *) false ;; esac' "$rc $out"
rm -f "$H/.config/devbox/example/secrets/example-api.prd.env"
out=$(thru "$BOX" 'vault_at_terminal() { true; }; vault_forget --no-file <<< yes'); rc=$?
check "an empty secrets folder does not make every entry a leftover" '[ $rc -ne 0 ] && ! printf "%s\n" "$out" | grep -q "^ADMIN" && case "$out" in *"holds no files"*) true ;; *) false ;; esac' "$rc $out"
out=$(render vault_forget); rc=$?
check "no name: the usage" '[ $rc -ne 0 ] && case "$out" in *"vault forget <entry>"*) true ;; *) false ;; esac' "$rc $out"
rm -rf "$H/.config/devbox/example/secrets"

echo "the disk kept from filling"
hk=$(HOME="$H" SCRIPT_DIR="$ROOT/deploy" bash -c 'set -euo pipefail; . "$SCRIPT_DIR/lib/housekeep.sh"; DEVBOX_USER=example; housekeep_box_script'); rc=$?
check "the root part is built, and is valid bash" '[ $rc -eq 0 ] && printf "%s\n" "$hk" | bash -n' "$rc"
printf '%s\n' "$hk" | sed -n "/<<.HOUSEKEEP. /,/^HOUSEKEEP\$/p" | sed '1d;$d' > "$SCRATCH/housekeep"
check "the program it installs is valid bash" '[ -s "$SCRATCH/housekeep" ] && bash -n "$SCRATCH/housekeep"'
mkdir -p "$SCRATCH/hkbin"
printf '#!/bin/bash\necho "docker $*" >> "$HKLOG"\n' > "$SCRATCH/hkbin/docker"
printf '#!/bin/bash\nprintf "Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/x 100 %%s 1 %%s%%%% /\\n" "$HKFULL" "$HKFULL"\n' > "$SCRATCH/hkbin/df"
chmod +x "$SCRATCH/hkbin/docker" "$SCRATCH/hkbin/df"
sed "s|^PATH=.*|PATH=$SCRATCH/hkbin:/usr/bin:/bin|" "$SCRATCH/housekeep" > "$SCRATCH/housekeep.run"
hkrun() { : > "$SCRATCH/hklog"; HKLOG="$SCRATCH/hklog" HKFULL="$1" bash "$SCRATCH/housekeep.run" "${@:2}" 2>&1; }
out=$(hkrun 79 warn); rc=$?
check "under 80% full nothing is said" '[ $rc -eq 0 ] && [ -z "$out" ]' "$rc $out"
out=$(hkrun 80 warn); rc=$?
check "at 80% full it is said" '[ $rc -eq 0 ] && case "$out" in "DISK: the box"*"disk is 80% full"*) true ;; *) false ;; esac' "$rc $out"
out=$(hkrun 50 warn 40); rc=$?
check "the mark can be set" 'case "$out" in DISK:*) true ;; *) false ;; esac' "$rc $out"
out=$(hkrun 50 warn x); rc=$?
check "a mark that is not a number is refused" '[ $rc -eq 2 ]' "$rc $out"
out=$(hkrun 50 user); rc=$?
check "a user whose Docker is not running: nothing is asked of Docker" '[ $rc -eq 0 ] && [ ! -s "$SCRATCH/hklog" ]' "$rc $out"
mkdir -p "$SCRATCH/run"; sed "s|sock=/run/user/.*|sock=$SCRATCH/run/docker.sock|; s|\[ -S \"\$sock\" \]|[ -e \"\$sock\" ]|" "$SCRATCH/housekeep.run" > "$SCRATCH/housekeep.user"; : > "$SCRATCH/run/docker.sock"
hkuser() { : > "$SCRATCH/hklog"; HKLOG="$SCRATCH/hklog" HKFULL="$1" bash "$SCRATCH/housekeep.user" user 2>&1; }
out=$(hkuser 50); rc=$?
check "with room on the disk: old build cache and nameless images, and no image that only lacks a container" '[ $rc -eq 0 ] && [ "$(tr "\n" ";" < "$SCRATCH/hklog")" = "docker builder prune -af --filter until=168h;docker image prune -f;" ]' "$rc $out $(cat "$SCRATCH/hklog")"
out=$(hkuser 70); rc=$?
check "at 70% full: every image no container uses as well" '[ $rc -eq 0 ] && [ "$(tail -1 "$SCRATCH/hklog")" = "docker image prune -af" ]' "$rc $out $(cat "$SCRATCH/hklog")"
check "a Docker that hangs is given up on" '[ "$(printf "%s\n" "$hk" | grep -c "^TimeoutStartSec=")" = 2 ]'
check "never a volume, a container or everything at once" '! grep -Eq "volume (prune|rm)|container prune|system prune|--volumes" "$SCRATCH/housekeep"'
check "the login user's Docker is pruned as that user, in its own unit" 'printf "%s\n" "$hk" | grep -qx "LOGIN=.example." && printf "%s\n" "$hk" | grep -qxF "User=\$LOGIN" && printf "%s\n" "$hk" | grep -qx "NoNewPrivileges=yes"'
check "the system log is capped" 'printf "%s\n" "$hk" | grep -qx "SystemMaxUse=500M"'
check "the vault's unseal says when the disk is filling" 'grep -q "devbox-housekeep warn" "$SCRATCH/admin"'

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
