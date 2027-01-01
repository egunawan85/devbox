#!/usr/bin/env bash
# Regression suite for the Linux toolchain's root part and rootless Docker
# (deploy/os/linux.sh: toolchain_root_script, install_test_prereqs).
#
# Laptop side only: the root script is built and checked, never run. The install itself —
# the rootless daemon, the DOCKER_HOST rule, containers, ports, builds and the SQL Server
# image — is rehearsed on a throwaway box (see deploy/README.md).
#
# Run: tests/toolchain.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/toolchain-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"
mkdir -p "$H/.ssh" "$H/.config/devbox/example"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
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
    for l in common setup secretsdir vaultlock vaulthelper lockout loginlock; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf
    box_root() { echo "BOX_ROOT $1"; cat >/dev/null; }
    ssh_box()  { echo "SSH_BOX $*"; cat >/dev/null; }
    login_close() { echo "LOGIN_CLOSE $1"; }
    "$@"' _ "$@" 2>&1
}

echo "the vendored rootless start script"
f="$ROOT/deploy/box/dockerd-rootless.sh"
check "is Docker's own, unchanged (sha256)" '[ "$(shasum -a 256 "$f" | cut -d" " -f1)" = 8eb00d61b5e78ffc0dcd628f056389b5859cc61d6fe3ce17b4a3a4b08143c8a5 ]'
check "downloads nothing when it runs" '! grep -q -E "curl|wget" "$f"'
check "refuses to run as root" 'grep -q "must be executed as a non-privileged user" "$f"'

echo "the root part"
conf </dev/null
s=$(render toolchain_root_script); printf '%s\n' "$s" > "$SCRATCH/root.sh"
check "is valid shell" 'bash -n "$SCRATCH/root.sh"'
check "refuses to run as anyone but root" 'has "$s" "this must run as root"'
check "never calls sudo (it is root already; nothing depends on the login user sudo)" '! grep -q -E "(^|[^a-z-])sudo " "$SCRATCH/root.sh"'
check "names the login user" 'has "$s" "LOGIN='"'"'example'"'"'"'
check "carries the start script whole" 'has "$s" "exec \"\$dockerd\" \"\$@\""'
check "installs it and the unit root-owned, under /usr/local/bin and /etc/systemd/user" 'has "$s" "install -o root -g root -m 0755 \"\$t\" /usr/local/bin/dockerd-rootless.sh" && has "$s" "put /etc/systemd/user/devbox-docker.service 0644"'
check "the unit runs for the login user only" 'has "$s" "ConditionUser=\$LOGIN"'
check "a locked-out box does not get the docker group back" 'has "$s" "this box is locked out -- \$LOGIN stays out of the docker group"'
check "enables no lingering (the daemon ends with the last logout, like the linked files)" '! has "$s" "enable-linger"'
check "default: plain docker stays the system daemon" 'has "$s" "DOCKER_DEFAULT='"'"'system'"'"'"'
check "sshd checks the rule for the login user's sessions before it is used, and a rejected one is taken back" 'has "$s" "sshd rejected the rule for \$LOGIN'"'"'s sessions -- put back as it was"'
check "the login user's own tools are on its PATH in every kind of session, and on nobody else's" \
  'has "$s" "PATHSET=\"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:\$HOMEDIR/.local/bin:\$HOMEDIR/.dotnet:\$HOMEDIR/.dotnet/tools\"" && has "$s" "SetEnv \$vars"'
check "and after the system's own folders, so that nothing in that home hides a tool the box manages" \
  '! has "$s" "PATH=\$HOMEDIR"'
check "both values are on one SetEnv line, in one file (sshd obeys the first only)" \
  'has "$s" "vars=\"DOCKER_HOST=unix:///run/user/\$LUID/docker.sock\${PATHSET:+ \$PATHSET}\"" && has "$s" "if [ -f \"\$other\" ]; then rm -f \"\$other\"; changed=1; fi" && [ "$(printf "%s\n" "$s" | grep -c "^    SetEnv ")" = 1 ]'
check "pnpm is put in the login user's own folder, as that user" 'has "$s" "runuser -u \"\$LOGIN\" -- env HOME=\"\$HOMEDIR\" sh -c" && has "$s" "corepack enable --install-directory"'
conf <<EOT
DOCKER_DEFAULT=rootless
EOT
s=$(render toolchain_root_script)
check "DOCKER_DEFAULT=rootless reaches the script" 'has "$s" "DOCKER_DEFAULT='"'"'rootless'"'"'"'
check "the rule is for the login user alone" 'has "$s" "Match User \$LOGIN" && has "$s" "DOCKER_HOST=unix:///run/user/\$LUID/docker.sock"'

echo "a locked-out box: what the linked files left behind"
LH="$SCRATCH/lockedhome"; OLDL="$SCRATCH/gone/devbox-secrets"
mkdir -p "$LH/.config/systemd/user/default.target.wants" "$LH/.config/devbox" "$LH/proj/wt" "$LH/proj/node_modules"
: > "$LH/.config/devbox/session-secrets.sh"; : > "$LH/.config/systemd/user/devbox-secrets.service"
ln -s "$LH/.config/systemd/user/devbox-secrets.service" "$LH/.config/systemd/user/default.target.wants/devbox-secrets.service"
echo "kept" > "$LH/.config/devbox/secrets.map"
ln -s "$OLDL/example-web.env" "$LH/proj/.env"
ln -s "$OLDL/example-web.env" "$LH/proj/wt/a name with spaces.env"
ln -s "$OLDL/x" "$LH/proj/node_modules/inside"
ln -s "../elsewhere/.env" "$LH/proj/own-link"
echo real > "$LH/proj/real.env"
cleanup=$(render session_secrets_cleanup_script)
s=$(printf '%s\n' "$cleanup" | HOME="$LH" DEVBOX_OLD_LINKS="$OLDL" bash -s 2>&1)
check "the service that made the linked files is removed" \
  '[ ! -e "$LH/.config/systemd/user/devbox-secrets.service" ] && [ ! -L "$LH/.config/systemd/user/default.target.wants/devbox-secrets.service" ] && [ ! -e "$LH/.config/devbox/session-secrets.sh" ] && has "$s" "removed the service"' "$s"
check "links that led to the linked files are removed, in a worktree and with a space in the name" \
  '[ ! -L "$LH/proj/.env" ] && [ ! -L "$LH/proj/wt/a name with spaces.env" ] && has "$s" "removed 2 link(s)"' "$s"
check "nothing else is touched: a file, a link of the project's own, the map" \
  '[ "$(cat "$LH/proj/real.env")" = real ] && [ -L "$LH/proj/own-link" ] && [ "$(cat "$LH/.config/devbox/secrets.map")" = kept ]'
s=$(printf '%s\n' "$cleanup" | HOME="$LH" DEVBOX_OLD_LINKS="$OLDL" bash -s 2>&1)
check "a second time it has nothing to do, and says nothing" '[ -z "$s" ]' "$s"
mkdir -p "$OLDL"; ln -s "$OLDL/example-web.env" "$LH/proj/.env"
s=$(printf '%s\n' "$cleanup" | HOME="$LH" DEVBOX_OLD_LINKS="$OLDL" bash -s 2>&1)
check "while the folder of linked files is there (a box not locked out), no link is removed" '[ -L "$LH/proj/.env" ]' "$s"

echo "the command"
s=$(render install_test_prereqs 192.0.2.1)
check "root part goes through box_root, not the login user's sudo" 'has "$s" "BOX_ROOT 192.0.2.1"'
check "the shared login is closed before verifying, so the check is a new login" 'has "$s" "LOGIN_CLOSE 192.0.2.1"'
conf <<EOT
DOCKER_DEFAULT=podman
EOT
s=$(render install_test_prereqs 192.0.2.1)
check "an unknown DOCKER_DEFAULT is refused" 'has "$s" "DOCKER_DEFAULT must be"'

# Which way root work goes is decided on this machine, never by asking the box's login
# user (whose shell would give the answer).
echo "which way root work goes"
way() { # $1 = extra conf lines, then env assignments and a command, run with box_root real
  local extra=$1; shift
  printf '%s\n' "$extra" | conf
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    for l in common setup secretsdir vaultlock vaulthelper lockout loginlock; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf
    ssh_box()   { echo "LOGIN_WAY $*"; cat >/dev/null; return "${LOGIN_RC:-0}"; }
    # ADMIN_OPEN_FAILS=n: no connection is open yet, and the first n logins are not touched in time.
    admin_ssh() {
      case "${ADMIN_SSH_SHARE:-}" in *"-O check"*) [ -z "${ADMIN_CHECK_RC:-}" ] || return "$ADMIN_CHECK_RC"; [ -z "${ADMIN_OPEN_FAILS:-}" ] && return "${ADMIN_RC:-0}"; [ -f "$HOME/open" ]; return ;; esac
      if [ "${2:-}" = true ]; then
        [ -n "${ADMIN_OPEN_FAILS:-}" ] || return "${ADMIN_RC:-0}"
        echo "LOGIN_TRY" >&2; c=$(cat "$HOME/tries" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "$HOME/tries"
        [ "$c" -gt "$ADMIN_OPEN_FAILS" ] || return 255
        : > "$HOME/open"; return 0
      fi
      echo "ADMIN_WAY $*"; cat >/dev/null; return "${ADMIN_RC:-0}"; }
    twice() { echo x | box_root "$1"; rm -f "$HOME/open"; echo x | box_root "$1"; }   # the connection closes in between
    "$@"' _ "$@" 2>&1
}
echo "ssh-ed25519 AAAAfakeadminblob0001 example@key" > "$H/.ssh/id_admin.pub"
ADMINCONF="ADMIN_PUBKEY_FILES=\"$H/.ssh/id_admin.pub\""
s=$(echo x | way "" box_root 192.0.2.1)
check "a profile with no admin user goes through the login user" 'has "$s" "LOGIN_WAY" && ! has "$s" "ADMIN_WAY"'
s=$(echo x | way "$ADMINCONF" box_root 192.0.2.1)
check "a profile with one goes through the admin, and the login user is not asked" 'has "$s" "ADMIN_WAY" && ! has "$s" "LOGIN_WAY"'
check "and this machine remembers it reached the box that way" '[ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ]'
rm -rf "$H/.config/devbox-state"
s=$(echo x | ADMIN_RC=255 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "an admin login that fails is a failure, not a reason to use the login user" '[ $rc -ne 0 ] && ! has "$s" "LOGIN_WAY"'
s=$(echo x | ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1)
check "except on a first install, by the callers that make the admin user" 'has "$s" "LOGIN_WAY"'
check "where it says the key is wanted, since none of the run's connections is open" 'has "$s" "have a security key plugged in"' "$s"
rm -rf "$H/.config/devbox-state"
s=$(echo x | ADMIN_RC=1 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a failure that is not the box's answer (no connection behind it) is not taken for reaching the admin" '[ $rc -ne 0 ] && [ ! -f "$H/.config/devbox-state/example/admin.192.0.2.1" ]' "$s"
s=$(echo x | ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1)
check "so the first install still has its way through the login user afterwards" 'has "$s" "LOGIN_WAY"' "$s"
rm -rf "$H/.config/devbox-state"
s=$(echo x | ADMIN_CHECK_RC=1 ADMIN_RC=0 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a script that ran to its end counts by itself, with no connection left to ask" '[ $rc -eq 0 ] && [ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ]' "$s"
rm -rf "$H/.config/devbox-state"
s=$(echo x | ADMIN_CHECK_RC=0 ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a script that itself ends 255, with the connection open behind it, is not run again through the login user" '[ $rc -ne 0 ] && ! has "$s" "LOGIN_WAY" && [ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ]' "$s"
rm -rf "$H/.config/devbox-state" "$H/open"; : > "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=0 ADMIN_RC=1 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a script that fails with the connection open behind it does count, and the key is not asked for with one open" '[ $rc -ne 0 ] && [ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ] && ! has "$s" "security key"' "$s"
rm -f "$H/open"
mkdir -p "$H/.config/devbox-state/example"; : > "$H/.config/devbox-state/example/admin.192.0.2.1"
s=$(echo x | ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "and never once the admin has been reached before" '[ $rc -ne 0 ] && ! has "$s" "LOGIN_WAY"'
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=2 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a touch that comes too late is asked for again, and the script is sent once, after the login" '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$s" | grep -c LOGIN_TRY)" = 3 ] && [ "$(printf "%s\n" "$s" | grep -c ADMIN_WAY)" = 1 ] && has "$s" "try 3 of 3" && [ "$(printf "%s\n" "$s" | grep -n "LOGIN_TRY\|ADMIN_WAY" | tail -1 | grep -c ADMIN_WAY)" = 1 ]' "$s"
: > "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=0 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "while a connection of the run is open the key is not asked for again" '[ $rc -eq 0 ] && ! has "$s" "LOGIN_TRY" && ! has "$s" "security key"' "$s"
rm -f "$H/open" "$H/tries"
s=$(ADMIN_OPEN_FAILS=0 way "$ADMINCONF" twice 192.0.2.1); rc=$?
check "once it has closed within one command, it says plainly that the key is wanted again" '[ $rc -eq 0 ] && has "$s" "the security key again" && [ "$(printf "%s\n" "$s" | grep -c ADMIN_WAY)" = 2 ] && [ "$(printf "%s\n" "$s" | grep -c "have a security key plugged in")" = 1 ]' "$s"
rm -f "$H/open" "$H/tries"
s=$(echo x | ADMIN_OPEN_FAILS=9 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "after three tries it gives up, with nothing run on the box and the login user not used" '[ $rc -ne 0 ] && [ "$(printf "%s\n" "$s" | grep -c LOGIN_TRY)" = 3 ] && ! has "$s" "ADMIN_WAY" && ! has "$s" "LOGIN_WAY" && has "$s" "Nothing was run there"' "$s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=0 ADMIN_RC=255 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "a script that fails after a good login is a failure, and the login user is not used" '[ $rc -ne 0 ] && has "$s" "ADMIN_WAY" && ! has "$s" "LOGIN_WAY"' "$s"
check "and the good login is remembered, though the script failed" '[ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ]'
rm -f "$H/tries" "$H/open"
s=$(echo x | ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "so a first-install caller that comes later does not take a failed login for no admin yet" '[ $rc -ne 0 ] && ! has "$s" "LOGIN_WAY"' "$s"
rm -rf "$H/.config/devbox-state"
mkdir -p "$H/.config/devbox-state/example"; : > "$H/.config/devbox-state/example/admin.192.0.2.1"; rm -f "$H/tries" "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=0 ADMIN_RC=255 BOX_ROOT_FIRST=1 way "$ADMINCONF" box_root 192.0.2.1); rc=$?
check "nor for a first-install caller, once the admin has been reached before" '[ $rc -ne 0 ] && has "$s" "ADMIN_WAY" && ! has "$s" "LOGIN_WAY"' "$s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
s=$(echo x | ADMIN_OPEN_FAILS=9 way "$ADMINCONF
ADMIN_KEY_PIN=1" box_root 192.0.2.1); rc=$?
check "a key with a PIN is tried once, not three times" '[ $rc -ne 0 ] && [ "$(printf "%s\n" "$s" | grep -c LOGIN_TRY)" = 1 ]' "$s"
rm -f "$H/.ssh/id_admin"
s=$(echo x | way "$ADMINCONF" bash -c "true"); :
s=$(HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    for l in common setup secretsdir vaultlock vaulthelper lockout loginlock; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf
    echo x | box_root 192.0.2.1' 2>&1); rc=$?
check "what stops the login before it starts (no key file here) is said, not swallowed" '[ $rc -ne 0 ] && { has "$s" "no admin key files found" || has "$s" "can use a security key"; }' "$s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"; mkdir -p "$H/.config/devbox-state/example"
VCONF="$ADMINCONF
VAULT_ADMIN_PUBKEY_FILE=\"$H/.ssh/id_admin.pub\""
: > "$H/.config/devbox-state/example/vault-locked.192.0.2.1"
s=$(LOGIN_RC=1 way "$VCONF" vault_box_locked 192.0.2.1); rc=$?
check "a vault this machine has seen locked is locked, whatever the box says now" '[ $rc -eq 0 ] && ! has "$s" "LOGIN_WAY"'
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
# The lock-out takes the login user's sudo away, so it never goes through it; and it asks
# for the key as box_root does.
LOCKFN=lockout_cmd
s=$(DEVBOX_ROOT_VIA_LOGIN=1 BOX_ROOT_FIRST=1 ADMIN_OPEN_FAILS=1 way "$ADMINCONF" "$LOCKFN" 192.0.2.1 --check); rc=$?
check "the lock-out goes through the admin even when told to use the login user" '[ $rc -eq 0 ] && has "$s" "ADMIN_WAY" && ! has "$s" "LOGIN_WAY"' "$s"
check "a touch that came too late is asked for again, and its script is sent once" '[ "$(printf "%s\n" "$s" | grep -c LOGIN_TRY)" = 2 ] && [ "$(printf "%s\n" "$s" | grep -c ADMIN_WAY)" = 1 ]' "$s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
# (A first install would go through the login user when the admin cannot log in. Not this.)
s=$(DEVBOX_ROOT_VIA_LOGIN=1 BOX_ROOT_FIRST=1 ADMIN_OPEN_FAILS=9 way "$ADMINCONF" "$LOCKFN" 192.0.2.1 --check); rc=$?
check "with no touch at all it fails, and still never asks the login user" '[ $rc -ne 0 ] && ! has "$s" "LOGIN_WAY" && ! has "$s" "ADMIN_WAY"' "rc=$rc $s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"
s=$(BOX_ROOT_FIRST=1 ADMIN_OPEN_FAILS=0 ADMIN_RC=3 way "$ADMINCONF" "$LOCKFN" 192.0.2.1 --check); rc=$?
check "a lock-out script that fails on the box fails here, sent once, and not through the login user" '[ $rc -ne 0 ] && [ "$(printf "%s\n" "$s" | grep -c ADMIN_WAY)" = 1 ] && ! has "$s" "LOGIN_WAY"' "rc=$rc $s"
# Destroying a box leaves this machine's notes of it: a destroy that failed looks the same
# as one that worked, and for a box that is still there the notes are what protects it.
mkdir -p "$H/.config/devbox-state/example"; : > "$H/.config/devbox-state/example/admin.192.0.2.1"; : > "$H/.config/devbox-state/example/vault-locked.192.0.2.1"
s=$(way "$ADMINCONF" bash -c 'true'); :   # only for what it does first: it writes the profile with an admin in it
s=$(HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    for l in common setup secretsdir vaultlock vaulthelper lockout loginlock; do . "$SCRIPT_DIR/lib/$l.sh"; done
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; load_conf() { :; }
    prov_ready() { :; }; prov_ip() { echo 192.0.2.1; }; prov_destroy() { echo "DESTROYED $1"; }
    cmd_down --yes' 2>&1); rc=$?
check "destroying a box keeps what this machine noted of it, and says where that is" \
  '[ $rc -eq 0 ] && has "$s" "DESTROYED 192.0.2.1" && has "$s" "still notes" && [ -f "$H/.config/devbox-state/example/admin.192.0.2.1" ] && [ -f "$H/.config/devbox-state/example/vault-locked.192.0.2.1" ]' "$s"
rm -rf "$H/.config/devbox-state" "$H/tries" "$H/open"

echo
echo "toolchain: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
