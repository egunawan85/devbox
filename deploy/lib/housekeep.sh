# shellcheck shell=bash
# Keeping the box's disk from filling (part of the root-owned side of configure).
#
# A full disk stops everything at once: sessions, builds, the vault. What fills it is
# what nobody looks at: images and build cache that Docker keeps for good, and the
# system's log. Three things are set up, all root-owned:
#
#   - the system log is kept under 500M;
#   - once a day, the system's Docker (where there is one) and the login user's own
#     drop the build cache not used for a week and the images left without a name by a
#     rebuild. Images that merely have no container just now are kept, since pulling
#     them again costs more than their room: they go only once the disk is 70% full.
#     Never a volume, never a container: those hold work. Daily, because the login
#     user's Docker runs only while a session is open, and a day it is not running is a
#     day skipped;
#   - `devbox-housekeep warn` says so when the disk is 80% full or more. The vault's
#     admin command prints it at each unseal, which is where the operator looks daily.
#
# The login user's Docker is pruned as that user, in a unit of its own: root runs
# nothing of that user's, and a Docker of that user's that hangs is given up on.
#
# Not covered: the Docker of each deploy user (devbox-deploy-docker@), which runs only
# for the length of a run and keeps what it built between runs.

housekeep_box_script() {
  printf "LOGIN='%s'\n" "$DEVBOX_USER"
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "housekeeping: this must run as root" >&2; exit 1; }
umask 022
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
id "$LOGIN" >/dev/null 2>&1 || { echo "housekeeping: user $LOGIN is missing" >&2; exit 1; }

install -d -o root -g root -m 0755 /etc/systemd/journald.conf.d
if put /etc/systemd/journald.conf.d/devbox.conf 0644 <<'CONF'
# Managed by devbox configure. Do not edit.
[Journal]
SystemMaxUse=500M
CONF
then systemctl restart systemd-journald; echo "housekeeping: the system log is kept under 500M"; fi

put /usr/local/sbin/devbox-housekeep 0755 <<'HOUSEKEEP' && echo "housekeeping: installed devbox-housekeep"
#!/bin/bash
# Managed by devbox configure. Do not edit.
# devbox-housekeep system | user | warn [percent]
set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
full() { df -P / | awk 'NR==2 { sub("%", "", $5); print $5 }'; }
# Build cache not used for a week, and images a rebuild left without a name. Every image
# no container uses goes only when the disk is filling: until then it is cheaper kept
# than pulled again. Never a volume and never a container: those hold work, and are the
# operator's to look at. (What Docker says of a failure is left to reach the log.)
prune() {
  docker builder prune -af --filter until=168h >/dev/null || echo "housekeep: $1: the build cache was not pruned"
  docker image prune -f >/dev/null || echo "housekeep: $1: the images without a name were not pruned"
  u=$(full)
  case "$u" in ''|*[!0-9]*) return 0 ;; esac
  [ "$u" -lt 70 ] || docker image prune -af >/dev/null || echo "housekeep: $1: the images no container uses were not pruned"
}
case "${1:-}" in
  system)
    was=$(full)
    if command -v docker >/dev/null 2>&1 && [ -S /var/run/docker.sock ] && docker info >/dev/null 2>&1; then prune "the system's Docker"
    else echo "housekeep: no Docker of the system's is running"; fi
    # The login user's own Docker, as that user.
    systemctl start devbox-housekeep-user.service || echo "housekeep: the login user's Docker was not pruned"
    echo "housekeep: the disk was ${was}% full and is $(full)% full"
    "$0" warn || true
    ;;
  user)
    sock=/run/user/$(id -u)/docker.sock
    [ -S "$sock" ] || { echo "housekeep: this user's Docker is not running"; exit 0; }
    export DOCKER_HOST="unix://$sock"
    prune "this user's Docker"
    ;;
  warn)
    at=${2:-80}
    case "$at" in ''|*[!0-9]*) echo "devbox-housekeep: warn takes a whole number" >&2; exit 2 ;; esac
    u=$(full)
    case "$u" in ''|*[!0-9]*) echo "housekeep: could not read how full the disk is" >&2; exit 1 ;; esac
    [ "$u" -lt "$at" ] || echo "DISK: the box's disk is ${u}% full. It stops everything when it fills: see what takes the room (as the box's admin: sudo du -xh --max-depth=2 / | sort -h | tail -25; docker system df)."
    ;;
  *) echo "devbox-housekeep: system | user | warn [percent]" >&2; exit 2 ;;
esac
HOUSEKEEP

changed=0
put /etc/systemd/system/devbox-housekeep.service 0644 <<'UNIT' && changed=1
# Managed by devbox configure. Do not edit.
[Unit]
Description=devbox: drop what Docker no longer uses (daily)
[Service]
Type=oneshot
TimeoutStartSec=3600
ExecStart=/usr/local/sbin/devbox-housekeep system
UNIT
put /etc/systemd/system/devbox-housekeep-user.service 0644 <<UNIT && changed=1
# Managed by devbox configure. Do not edit.
[Unit]
Description=devbox: drop what the login user's Docker no longer uses
[Service]
Type=oneshot
User=$LOGIN
NoNewPrivileges=yes
TimeoutStartSec=1200
ExecStart=/usr/local/sbin/devbox-housekeep user
UNIT
put /etc/systemd/system/devbox-housekeep.timer 0644 <<'UNIT' && changed=1
# Managed by devbox configure. Do not edit.
[Unit]
Description=devbox: daily housekeeping of the disk
[Timer]
OnCalendar=*-*-* 19:00:00 UTC
Persistent=true
RandomizedDelaySec=600
[Install]
WantedBy=timers.target
UNIT
[ "$changed" = 0 ] || { systemctl daemon-reload; echo "housekeeping: installed the daily timer"; }
systemctl enable --now devbox-housekeep.timer >/dev/null 2>&1 || { echo "housekeeping: could not start the daily timer" >&2; exit 1; }
/usr/local/sbin/devbox-housekeep warn || true
EOF2
}
