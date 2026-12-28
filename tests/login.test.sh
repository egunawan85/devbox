#!/usr/bin/env bash
# Regression suite for the Touch ID login key (LOGIN_PUBKEY_FILE; spec A10).
#
# Laptop side only: nothing here contacts a box. The "Touch ID agent" is an ordinary
# ssh-agent in a scratch folder holding an invented key. Names and keys are invented.
#
# Run: tests/login.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI="$ROOT/deploy/devbox"
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/login-tests.XXXXXX")
AGENT_PID=""
cleanup() { [ -z "$AGENT_PID" ] || kill "$AGENT_PID" 2>/dev/null; rm -rf "$SCRATCH"; }
trap cleanup EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"
mkdir -p "$H/.ssh"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
echo "ecdsa-sha2-nistp256 AAAAfaketouchblob0001 devbox-touch-login@secretive.example.local" > "$H/.ssh/devbox_login.pub"
conf() { # stdin = extra lines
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
# run CODE — bash code with the profile loaded; prints its output.
run() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" SSH_AUTH_SOCK="${ORD_SOCK-}" bash -c '
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; eval "$1"' _ "$1" 2>&1
}

echo "a profile without a login key behaves as before"
conf </dev/null
o=$(run 'login_opts 192.0.2.1; echo "n=${#LOGIN_OPTS[@]} keys=$SSH_PUBKEY_FILES"')
check "no extra ssh options, key list unchanged" '[ "$o" = "n=0 keys=$H/.ssh/id_ed25519.pub" ]' "$o"
o=$(run 'login_fwd_opts; echo "${LOGIN_OPTS[*]}"')
check "a forwarding session is plain -A" '[ "$o" = "-A" ]' "$o"

echo "a profile with a login key"
SOCK="$SCRATCH/touch.sock"
conf <<EOT
LOGIN_PUBKEY_FILE="$H/.ssh/devbox_login.pub"
TOUCHID_AGENT_SOCK="$SOCK"
EOT
o=$(run 'echo "$SSH_PUBKEY_FILES"')
check "the key joins the keys a new box accepts" 'has "$o" "$H/.ssh/id_ed25519.pub $H/.ssh/devbox_login.pub"' "$o"
o=$(run 'login_key_line "$LOGIN_PUBKEY_FILE"')
check "its authorized_keys line is the key and a fixed name" '[ "$o" = "ecdsa-sha2-nistp256 AAAAfaketouchblob0001 devbox-touch-login" ]' "$o"
o=$(run 'login_opts 192.0.2.1'); rc=$?
check "without the Touch ID agent it stops and says so" '[ $rc -ne 0 ] && has "$o" "Touch ID key agent is not running"' "$o"

eval "$(ssh-agent -a "$SOCK")" >/dev/null; AGENT_PID=$SSH_AGENT_PID; unset SSH_AUTH_SOCK SSH_AGENT_PID
ORD_SOCK="$SCRATCH/ordinary.sock"
o=$(run 'login_fwd_opts; echo "${LOGIN_OPTS[*]}"')
check "a forwarding session forwards the ordinary agent" 'has "$o" "-o ForwardAgent=$ORD_SOCK"' "$o"
check "…logs in with the Touch ID agent" 'has "$o" "-o IdentityAgent=$SOCK" && has "$o" "-o IdentitiesOnly=yes"' "$o"
check "…on a connection of its own" 'has "$o" "-o ControlPath=none"' "$o"
ORD_SOCK=""
o=$(run 'login_fwd_opts; echo "${LOGIN_OPTS[*]}"')
check "with no ordinary agent nothing is forwarded" 'has "$o" "-a " && ! has "$o" ForwardAgent' "$o"

echo "bad values are refused"
echo "ssh-dss AAAAfake x" > "$H/.ssh/bad.pub"
o=$(run 'login_key_line "$HOME/.ssh/bad.pub"'); rc=$?
check "an unknown key type" '[ $rc -ne 0 ]' "$o"
printf 'ssh-ed25519 AAAA;id x\n' > "$H/.ssh/bad.pub"
o=$(run 'login_key_line "$HOME/.ssh/bad.pub"'); rc=$?
check "a key with stray characters" '[ $rc -ne 0 ]' "$o"
conf <<EOT
LOGIN_REUSE=0
EOT
o=$(run 'true'); rc=$?
check "LOGIN_REUSE out of range" '[ $rc -ne 0 ] && has "$o" LOGIN_REUSE' "$o"

echo "setup finds the key by name"
conf <<EOT
TOUCHID_AGENT_SOCK="$SOCK"
EOT
ssh-keygen -q -t ecdsa -b 256 -N "" -C "devbox-touch-login@secretive.example.local" -f "$SCRATCH/k"
SSH_AUTH_SOCK="$SOCK" ssh-add -q "$SCRATCH/k" 2>/dev/null
o=$(HOME="$H" DEVBOX_CONF="$CONF" "$CLI" -p example setup --check 2>&1)
check "--check reports it ready and changes nothing" 'has "$o" "Touch ID key '\''devbox-touch-login'\'' is ready" && ! grep -q LOGIN_PUBKEY_FILE "$CONF"' "$o"
SSH_AUTH_SOCK="$SOCK" ssh-add -q -D 2>/dev/null
o=$(HOME="$H" DEVBOX_CONF="$CONF" "$CLI" -p example setup --check 2>&1)
check "no key of that name: a note, not a todo" 'has "$o" "has no key named '\''devbox-touch-login'\''"' "$o"

echo
echo "login: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
