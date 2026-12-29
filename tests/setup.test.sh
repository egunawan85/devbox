#!/usr/bin/env bash
# Regression suite for `devbox setup` (deploy/lib/setup.sh): the one-time setup of the
# operator machine, run entirely on this machine and touching none of it.
#
# Every case runs the real CLI with HOME pointed at a scratch folder, the config path
# pointed into it (DEVBOX_CONF), and a PATH that holds stand-ins for doctl, ssh-add, jq
# and brew. The stand-ins keep their state in the scratch folder and write every call to
# a log. No network, no real agent, no real provider login, no real config or secrets.
#
# Run: tests/setup.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI="$ROOT/deploy/devbox"
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/setup-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

H="$SCRATCH/home"; FAKE="$SCRATCH/bin"; STATE="$SCRATCH/state"; CONF="$SCRATCH/conf/default.conf"
SK="$SCRATCH/sk"      # stands in for an OpenSSH that can use a security key (DEVBOX_SK_BIN)
mode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }

# A stand-in tool: logs its call, then runs the body given.
tool() { # $1 = name, stdin = body
  { printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$1" "$STATE"; cat; } > "$FAKE/$1"
  chmod +x "$FAKE/$1"
}

# fresh — an untouched machine: empty home with one keypair, the tools installed, not
# logged in to the provider, nothing in the agent, no config, no secrets folder.
fresh() {
  rm -rf "$H" "$FAKE" "$STATE" "$SK" "$SCRATCH/conf"
  mkdir -p "$H/.ssh" "$FAKE" "$STATE" "$SK" "$SCRATCH/conf"
  : > "$STATE/calls"; : > "$STATE/agent"
  echo "ssh-ed25519 AAAAfakekeyblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
  echo "not a real private key" > "$H/.ssh/id_ed25519"
  tool jq </dev/null
  tool doctl <<EOF
case "\$1 \$2" in
  "account get") [ -f "$STATE/doctl-authed" ] ;;
  "auth init")   touch "$STATE/doctl-authed" ;;
  "compute droplet") cat "$STATE/droplets" 2>/dev/null; true ;;
esac
EOF
  # A security key being enrolled: writes the key file and its public half. Each call is
  # a different device, unless $STATE/same-device exists.
  tool sk-keygen <<EOF
f=""; while [ \$# -gt 0 ]; do [ "\$1" = -f ] && f=\$2; shift; done
n=\$(cat "$STATE/sk-count" 2>/dev/null || echo 0)
[ -f "$STATE/same-device" ] || n=\$((n + 1))
echo \$n > "$STATE/sk-count"
echo "not a real key handle" > "\$f"
echo "sk-ssh-ed25519@openssh.com AAAAfakeskblob000\$n ghost-yk" > "\$f.pub"
EOF
  mv "$FAKE/sk-keygen" "$SK/ssh-keygen"
  tool ssh </dev/null; mv "$FAKE/ssh" "$SK/ssh"
  tool ssh-add <<EOF
case "\$1" in
  -L) [ -s "$STATE/agent" ] && cat "$STATE/agent" ;;
  *)  cat "\$1.pub" >> "$STATE/agent" ;;
esac
EOF
}
# setup ARGS — run the CLI as that machine, with no terminal to ask on. Output in $out.
setup() {
  out=$(HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=default DEVBOX_SK_BIN="$SK" \
        PATH="$FAKE:$H/.local/bin:/usr/bin:/bin" \
        "$CLI" setup "$@" </dev/null 2>&1); rc=$?
}
# What a run could have changed: every file, link, mode, time and byte under the scratch
# home and config folder. (The stand-ins' own state is left out: a check may call them.)
snapshot() { tar -cf - -C "$SCRATCH" home conf 2>/dev/null | cksum; }
calls() { grep -c -- "$1" "$STATE/calls" 2>/dev/null || true; }
login() { touch "$STATE/doctl-authed"; }
# render — the root script `configure` sends for the admin user, as text. Nothing is run.
render() {
  out=$(HOME="$H" DEVBOX_SK_BIN="$SK" bash -c 'set -euo pipefail; SCRIPT_DIR=$1/deploy; DEVBOX_CONF=$2
        . "$SCRIPT_DIR/lib/common.sh"; resolve_conf; load_conf; ${3:-admin_root_script}' _ "$ROOT" "$CONF" "${1:-}" 2>&1); rc=$?
}

echo "--check on an untouched machine"
fresh; before=$(snapshot)
setup --check
check "it changes nothing" '[ "$(snapshot)" = "$before" ]'
check "and says what is left to do" '[ "$rc" = 1 ] && printf "%s" "$out" | grep -q "^  todo "' "rc=$rc"
check "it reports the missing config" 'printf "%s" "$out" | grep -q "todo  no config for profile"'
check "it never starts a login" '[ "$(calls "auth init")" = 0 ]'
check "it never loads a key" '! grep -q "^ssh-add /" "$STATE/calls"'

echo "no terminal and no --yes"
fresh; before=$(snapshot)
setup
check "nothing is changed without an answer" '[ "$(snapshot)" = "$before" ] && [ "$rc" = 1 ]' "rc=$rc"

echo "--yes on an untouched machine"
fresh; login
setup --yes
check "it does everything that needs no person" '[ "$(printf "%s\n" "$out" | grep -c "^  todo ")" = 1 ]' "$out"
check "and leaves the security keys, which need one" '[ "$rc" = 1 ] && printf "%s" "$out" | grep -q "todo  admin key 1 is not made yet" && [ ! -e "$H/.ssh/id_ghost_yk1" ]' "rc=$rc"
check "the CLI is linked onto PATH" '[ "$H/.local/bin/devbox" -ef "$CLI" ]'
check "the config is created from the example" '[ -f "$CONF" ] && grep -q "^DROPLET_NAME=" "$CONF"'
check "with the machine's key, \$HOME kept symbolic" 'grep -qx "SSH_PUBKEY_FILES=\"\\\$HOME/.ssh/id_ed25519.pub\"" "$CONF"' "$(grep ^SSH_PUBKEY_FILES "$CONF")"
check "the key is loaded into the agent" 'grep -q AAAAfakekeyblob0001 "$STATE/agent"'
check "the secrets folders exist, owner-only" '[ "$(mode "$H/.config/devbox/default")" = 700 ] && [ "$(mode "$H/.config/devbox/default/secrets")" = 700 ]'
check "no box is looked for, contacted or created" '! grep -q -E "^doctl compute|^ssh " "$STATE/calls"' "$(cat "$STATE/calls")"

echo "a second run"
sleep 1; before=$(snapshot); : > "$STATE/calls"
setup --yes
check "changes nothing" '[ "$(snapshot)" = "$before" ]'
check "reports every finished step as already done" '! printf "%s" "$out" | grep -q "^  done " && [ "$(printf "%s\n" "$out" | grep -c "^  todo ")" = 1 ]' "$out"
check "does not load the key again" '! grep -q "^ssh-add /" "$STATE/calls"'
setup --check
check "and --check agrees" '[ "$rc" = 1 ] && [ "$(snapshot)" = "$before" ]' "rc=$rc"

echo "things already in place are left alone"
fresh; login
mkdir -p "$(dirname "$CONF")"
printf '# mine\nSSH_PUBKEY_FILES="$HOME/.ssh/id_ed25519.pub"\nADMIN_PUBKEY_FILES="$HOME/.ssh/id_ghost_yk1.pub $HOME/.ssh/id_ghost_yk2.pub"\n' > "$CONF"
for n in 1 2; do "$SK/ssh-keygen" -f "$H/.ssh/id_ghost_yk$n"; done
mkdir -p "$H/.config/devbox/default/secrets/example"
echo "FAKE_KEY=fake-value" > "$H/.config/devbox/default/secrets/example/app.dev.env"
echo '{"fake":"keys"}' > "$H/.config/devbox/default/vault-keys.json"; chmod 600 "$H/.config/devbox/default/vault-keys.json"
chmod 700 "$H/.config/devbox"; chmod 755 "$H/.config/devbox/default" "$H/.config/devbox/default/secrets"
cat "$H/.ssh/id_ed25519.pub" > "$STATE/agent"
mkdir -p "$H/.local/bin"; ln -s "$CLI" "$H/.local/bin/devbox"
before=$(snapshot)
setup --yes
check "an existing config, secrets and keys file are untouched" '[ "$(snapshot)" = "$before" ] && [ "$rc" = 0 ]' "rc=$rc: $out"
check "the secret files are counted, not read out" 'printf "%s" "$out" | grep -q "1 secret file(s)" && ! printf "%s" "$out" | grep -q -E "fake-value|keys\"}"'
check "folders private through their parent are accepted" '[ "$(mode "$H/.config/devbox/default")" = 755 ]'

echo "a devbox on PATH from another checkout"
fresh; login
mkdir -p "$H/.local/bin"; printf '#!/bin/sh\n' > "$H/.local/bin/devbox"; chmod +x "$H/.local/bin/devbox"
setup --yes
check "is reported and not replaced" 'printf "%s" "$out" | grep -q "warn  devbox on your PATH" && [ ! -L "$H/.local/bin/devbox" ]'

echo "a loose keys file"
fresh; login
mkdir -p "$H/.config/devbox/default"; echo '{"fake":"keys"}' > "$H/.config/devbox/default/vault-keys.json"
chmod 644 "$H/.config/devbox/default/vault-keys.json"
setup --check
check "--check flags it and leaves it" 'printf "%s" "$out" | grep -q "todo .*vault-keys.json is mode 644" && [ "$(mode "$H/.config/devbox/default/vault-keys.json")" = 644 ]'
setup --yes
check "a run tightens it to owner-only" '[ "$(mode "$H/.config/devbox/default/vault-keys.json")" = 600 ]'

echo "a missing tool"
fresh; login; rm "$FAKE/doctl"
setup --yes
check "without brew it is a todo with the package named" '[ "$rc" = 1 ] && printf "%s" "$out" | grep -q "todo  doctl is not installed"'
tool brew <<EOF
[ "\$1 \$2" = "install doctl" ] && { printf '#!/bin/sh\n[ "\$1 \$2" = "account get" ]\n' > "$FAKE/doctl"; chmod +x "$FAKE/doctl"; }
EOF
setup --check
check "--check does not install it" '[ ! -e "$FAKE/doctl" ] && [ "$(calls "brew install")" = 0 ]'
setup --yes
check "a run installs it with brew" '[ -x "$FAKE/doctl" ] && [ "$(calls "brew install doctl")" = 1 ]' "$out"

echo "provider login"
fresh
setup --yes
check "--yes does not answer a login prompt" '[ "$(calls "auth init")" = 0 ] && printf "%s" "$out" | grep -q "todo  doctl is not logged in"'

echo "on a terminal"
# asked ANSWER [SETUP ARGS] — run `setup` on a real terminal (a pty), giving ANSWER to
# every question it asks — except one containing $DECLINE, which gets "n". Output in $out.
DECLINE="no such question"
asked() {
  local answer=$1; shift
  # The scratch HOME and PATH are given to the CLI only: python itself keeps the real
  # ones, or its bytecode cache would land in the scratch home and count as a change.
  out=$(AS_HOME="$H" AS_PATH="$FAKE:$H/.local/bin:/usr/bin:/bin" DEVBOX_CONF="$CONF" \
        DEVBOX_PROFILE=default DEVBOX_SK_BIN="$SK" ANSWER="$answer" DECLINE="$DECLINE" python3 -c '
import os, pty, sys
answer = (os.environ["ANSWER"] + "\n").encode()
pid, fd = pty.fork()
if pid == 0:
    env = dict(os.environ, HOME=os.environ["AS_HOME"], PATH=os.environ["AS_PATH"])
    os.execve(sys.argv[1], [sys.argv[1], "setup"] + sys.argv[2:], env)
seen = b""
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    sys.stdout.buffer.write(data)
    seen += data
    if seen.rstrip().endswith(b"[y/N]"):
        last = seen.rstrip().splitlines()[-1]
        os.write(fd, b"n\n" if os.environ["DECLINE"].encode() in last else answer); seen = b""
sys.stdout.flush()
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
' "$CLI" "$@" 2>&1); rc=$?
}
fresh; login; before=$(snapshot)
asked n
check "it asks before each change" 'printf "%s" "$out" | grep -q "create .*default.conf from its example? \[y/N\]"' "$out"
check "answering no changes nothing" '[ "$(snapshot)" = "$before" ] && [ "$rc" = 1 ]' "rc=$rc"
asked y
check "answering yes does every step" '[ "$rc" = 0 ] && [ -f "$CONF" ] && [ "$H/.local/bin/devbox" -ef "$CLI" ] && grep -q AAAAfakekeyblob0001 "$STATE/agent"' "rc=$rc: $out"
check "the two security keys are made, touch only" '[ -f "$H/.ssh/id_ghost_yk1.pub" ] && [ -f "$H/.ssh/id_ghost_yk2.pub" ] && [ "$(grep -c "^sk-keygen -t ed25519-sk -O application=ssh:devbox-ghost" "$STATE/calls")" = 2 ] && ! grep -q "verify-required" "$STATE/calls"' "$(grep keygen "$STATE/calls")"
check "and the operator is told to back the key files up" 'printf "%s" "$out" | grep -q "back up .*id_ghost_yk1"'
check "and named in the config, \$HOME kept symbolic" 'grep -qx "ADMIN_USER=ghost" "$CONF" && grep -qx "ADMIN_PUBKEY_FILES=\"\\\$HOME/.ssh/id_ghost_yk1.pub \\\$HOME/.ssh/id_ghost_yk2.pub\"" "$CONF"' "$(grep ^ADMIN "$CONF")"
check "a profile with the admin user is set to Docker without root" 'grep -qx "DOCKER_DEFAULT=rootless" "$CONF" && [ "$(grep -c "^DOCKER_DEFAULT" "$CONF")" = 1 ]' "$(grep DOCKER "$CONF")"
check "with no box, none is created and none contacted" 'printf "%s" "$out" | grep -q "no box yet" && ! grep -q -E "^doctl compute droplet create|^ssh " "$STATE/calls"' "$(cat "$STATE/calls")"
sleep 1; before=$(snapshot)
asked y
check "a second run reports Docker without root as already chosen" 'printf "%s" "$out" | grep -q "ok    sessions on the box use Docker without root"' "$out"
check "a second run has nothing to ask" '! printf "%s" "$out" | grep -q "\[y/N\]" && [ "$(snapshot)" = "$before" ] && [ "$rc" = 0 ]' "$out"

echo "only one security key"
fresh; login
DECLINE="second security key" asked y
check "one key is enough: it is made and named in the config" '[ "$rc" = 0 ] && [ -f "$H/.ssh/id_ghost_yk1.pub" ] && [ ! -e "$H/.ssh/id_ghost_yk2" ] && grep -qx "ADMIN_PUBKEY_FILES=\"\\\$HOME/.ssh/id_ghost_yk1.pub\"" "$CONF"' "rc=$rc $(grep ^ADMIN "$CONF")"
check "with a warning that there is no backup" 'printf "%s" "$out" | grep -q "warn  one admin key and no backup"'
sleep 1; before=$(snapshot)
asked y
check "a second run asks nothing and changes nothing" '! printf "%s" "$out" | grep -q "\[y/N\]" && [ "$(snapshot)" = "$before" ] && [ "$rc" = 0 ]' "$out"
render
check "the box gets that one key" '[ "$rc" = 0 ] && [ "$(printf "%s\n" "$out" | grep -c "^restrict,pty sk-ssh-ed25519")" = 1 ]' "rc=$rc"
asked y --add-admin-key
check "--add-admin-key enrols a backup and names both" '[ "$rc" = 0 ] && [ -f "$H/.ssh/id_ghost_yk2.pub" ] && grep -qx "ADMIN_PUBKEY_FILES=\"\\\$HOME/.ssh/id_ghost_yk1.pub \\\$HOME/.ssh/id_ghost_yk2.pub\"" "$CONF" && [ "$(grep -c "^ADMIN_PUBKEY_FILES" "$CONF")" = 1 ]' "rc=$rc $(grep ^ADMIN "$CONF")"
render
check "and the box then gets both" '[ "$(printf "%s\n" "$out" | grep -c "^restrict,pty sk-ssh-ed25519")" = 2 ]'

echo "the same security key twice"
fresh; login; touch "$STATE/same-device"
asked y
check "is refused, and the config is not given the admin" '[ "$rc" = 1 ] && printf "%s" "$out" | grep -q "hold the same key" && ! grep -q "^ADMIN_PUBKEY_FILES" "$CONF"' "$out"

echo "an ssh that cannot use a security key"
fresh; login; rm "$SK/ssh-keygen"
asked y
check "without brew it is a todo, and no key is made" '[ "$rc" = 1 ] && printf "%s" "$out" | grep -q "cannot use a security key" && [ ! -e "$H/.ssh/id_ghost_yk1" ]' "$out"

echo "what configure would run on the box"
fresh; login; asked y
render
check "is a valid shell script" '[ "$rc" = 0 ] && printf "%s\n" "$out" | bash -n' "rc=$rc"
check "carries both keys, every forwarding off, touch required" '[ "$(printf "%s\n" "$out" | grep -c "^restrict,pty sk-ssh-ed25519@openssh.com AAAAfakeskblob000")" = 2 ] && printf "%s\n" "$out" | grep -qx "KEYRULE=touch-required"'
check "installs the system packages and records its own fingerprint" 'printf "%s\n" "$out" | grep -q "operator-tools: installing azure-cli" && printf "%s\n" "$out" | grep -q "> /etc/devbox/admin-configure.sha256"'
first=$out; render
check "is the same script every time, so the fingerprint is stable" '[ "$out" = "$first" ]'
render admin_root_body; body=$out
check "names the admin and the login user" 'printf "%s\n" "$out" | grep -qx "ADMIN=.ghost." && printf "%s\n" "$out" | grep -qx "LOGIN=.eddyg."'
check "never touches the login user's sudo, groups or keys" '! printf "%s\n" "$out" | grep -q -E "usermod|gpasswd|deluser|userdel|\.ssh/authorized_keys|NOPASSWD.*LOGIN"'
"$SK/ssh-keygen" -f "$H/.ssh/id_ghost_yk2"; render admin_root_body
check "a changed key changes the fingerprint" '[ "$rc" = 0 ] && [ "$out" != "$body" ]'
cp "$H/.ssh/id_ed25519.pub" "$H/.ssh/id_ghost_yk2.pub"
render
check "a key that is not a security key is refused" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "not a hardware security key"' "rc=$rc"
"$SK/ssh-keygen" -f "$H/.ssh/id_ghost_yk2"; cat "$H/.ssh/id_ghost_yk1.pub" >> "$H/.ssh/id_ghost_yk2.pub"
render
check "a key file holding two keys is refused" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "exactly one public key"' "rc=$rc"
"$SK/ssh-keygen" -f "$H/.ssh/id_ghost_yk2"; echo "ADMIN_USER=eddyg" >> "$CONF"
render
check "an admin that is the login user is refused" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "must be a user of its own"' "rc=$rc"

echo "a profile with no admin user"
fresh; login; setup --yes
render
check "still has a root part: the system packages, and no admin user" '[ "$rc" = 0 ] && printf "%s\n" "$out" | bash -n && printf "%s\n" "$out" | grep -q "operator-tools" && ! printf "%s\n" "$out" | grep -q "useradd"' "rc=$rc"

echo "ADMIN_KEY_PIN=1"
fresh; login; setup --yes; echo "ADMIN_KEY_PIN=1" >> "$CONF"
asked y
check "the keys are made PIN-required and restorable from the device" '[ "$rc" = 0 ] && [ "$(grep -c "^sk-keygen -t ed25519-sk -O resident -O verify-required -O application=ssh:devbox-ghost" "$STATE/calls")" = 2 ]' "$(grep keygen "$STATE/calls")"
render
check "and the box demands the PIN" '[ "$(printf "%s\n" "$out" | grep -c "^restrict,pty,verify-required sk-ssh-ed25519")" = 2 ] && printf "%s\n" "$out" | grep -qx "KEYRULE=verify-required"' "rc=$rc"

echo "arguments"
fresh
setup --check --yes
check "--check with --yes is refused" '[ "$rc" != 0 ] && [ ! -e "$CONF" ]'
setup --check --configure
check "--check with --configure is refused" '[ "$rc" != 0 ] && [ ! -e "$CONF" ]'
setup --bogus
check "an unknown argument is refused" '[ "$rc" != 0 ] && [ ! -e "$CONF" ]'

echo
echo "setup: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
