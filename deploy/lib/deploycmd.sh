# deploycmd.sh — `devbox-deploy` on the box, and `devbox deploy …` on the operator machine.
# Sourced by the `devbox` entrypoint after vaulthelper.sh. Spec A17.
#
# A project's deploy needs logins that can change production (a cloud login, a repository
# token, an SSH key to a server). While those sit in the login user's home, every session
# of that user — an AI session included — holds them. `devbox-deploy`
# (deploy/box/devbox-deploy) moves them out of reach: it is root-owned, the login user may
# start it through one sudo rule, and it runs a project's own deploy command
#   - from its own copy of the project, fetched at a commit on the project's branch,
#   - as a locked user of its own for each project, env and kind of run (opd-…),
#   - with only the logins of that project, env and level.
#
# The list's master is on the operator machine — DEPLOY_LIST, by default
# ~/.config/devbox/<profile>/deploy.list — is delivered by `configure --admin`, and is
# never committed:
#
#   project example-web https://github.com/example/example-web.git        # [branch], default main
#   env     example-web dev open          # anyone the sudo rule lets in may run every action
#   env     example-web prd touch         # plan and apply need `devbox deploy allow` first
#   action  example-web status   read  deploy/status.sh {env}
#   action  example-web plan     plan  deploy/release.sh {env} {commit}
#   action  example-web deploy   apply deploy/release.sh {env} {commit} --apply
#   action  example-web rollback apply deploy/release.sh rollback {env} {release} --apply
#   vaultfile example-web prd rollback deploy/secrets/prd/.env example-web.deploy.secrets.prd
#                                         # that action is given this file from the box's vault
#
# Logins live on the operator machine under ~/.config/devbox/<profile>/deploy-cred/
# <project>/<env>/<base|change>/ and are delivered with
# `devbox deploy credential <project> <env> <level>`. A login folder may hold
#   env     NAME=value lines for the run's environment (e.g. GH_TOKEN)
#   home/   files for the run's home (e.g. home/.ssh/id_ed25519)
#   repo/   settings files placed in the project copy before the action runs (e.g.
#           repo/deploy/config/.env.provision.prd). Here a link is followed: to the
#           master file in the secrets folder, so there is one master copy, or for a
#           `settings` line with keep= to a copy of the named settings alone, made anew
#           from the master by each setup or delivery.
# On the box they are root-only and do not depend on the vault being unsealed; a run is
# handed a copy of just its own.
#
# NOT A BARRIER YET while the login user has sudo or docker, or still holds logins of its
# own that reach the same places. See vaultlock.sh.


deploy_list_file() { printf '%s' "${DEPLOY_LIST:-$DEVBOX_HOME/deploy.list}"; }
deploy_cred_root() { printf '%s' "${DEPLOY_CRED_DIR:-$DEVBOX_HOME/deploy-cred}"; }
deploycmd_enabled() { vaulthelper_enabled && [ -f "$(deploy_list_file)" ]; }

# The list, checked by the same code that reads it on the box.
# deploy_ask check-list|users|azure|extras|slips — what the list's own reader
# (box/devbox-deploy) says of the list. It is read once for a list as it stands (its path
# and its bytes), and the answer kept in this shell and the copies of it that $(...)
# makes; a list that does not pass is read, and complained of, each time it is asked.
# Never taken from the environment: both are emptied when this file is read.
DEPLOY_LIST_TAG=; DEPLOY_LIST_ALL=
deploy_ask() {
  local kind=$1 f tag
  f=$(deploy_list_file)
  tag="$f $({ cksum < "$f"; } 2>/dev/null)" || tag=
  if [ -z "$tag" ] || [ "$DEPLOY_LIST_TAG" != "$tag" ]; then
    DEPLOY_LIST_TAG=
    DEPLOY_LIST_ALL=$(python3 -I "$SCRIPT_DIR/box/devbox-deploy" all "$f") || return 1
    DEPLOY_LIST_TAG=$tag
  fi
  [ "$kind" = check-list ] || printf '%s\n' "$DEPLOY_LIST_ALL" | awk -v k="$kind" 'index($0, k "\t") == 1 { print substr($0, length(k) + 2) }'
}
# At the start of a command, in its own shell and not inside $(...): what is read here is
# there for every call after it. Silent: the call that needs the list says what is wrong.
deploy_list_prime() { deploy_ask check-list >/dev/null 2>&1 || true; }

deploy_list() {
  local f; f=$(deploy_list_file)
  command -v python3 >/dev/null 2>&1 || die "checking the deploy list needs python3 on this machine"
  deploy_ask check-list || return 1
  ! grep -qx 'DEVBOX_DEPLOY_LIST' "$f" || die "$f contains the line that ends its own copy"
  cat "$f"
}

deploycmd_box_script() {
  local list users py="$SCRIPT_DIR/box/devbox-deploy"
  deploy_list_prime
  list=$(deploy_list) || die "invalid deploy list (see above)"
  [ -f "$py" ] || die "missing $py"
  ! grep -qx 'DEVBOX_DEPLOY_PY' "$py" || die "$py contains the line that ends its own copy"
  users=$(deploy_ask users) || die "invalid deploy list (see above)"
  printf "LOGIN='%s'\nOP='%s'\nMOUNT='%s'\n" "$DEVBOX_USER" "$VAULTOP_USER" "$VAULT_MOUNT"
  printf "USERS=\$(cat <<'DEVBOX_DEPLOY_USERS'\n%s\nDEVBOX_DEPLOY_USERS\n)\n" "$users"
  printf "LIST=\$(cat <<'DEVBOX_DEPLOY_LIST'\n%s\nDEVBOX_DEPLOY_LIST\n)\n" "$list"
  printf "PY=\$(mktemp)\ncat > \"\$PY\" <<'DEVBOX_DEPLOY_PY'\n"
  cat "$py"
  printf 'DEVBOX_DEPLOY_PY\n'
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "deploy: this must run as root" >&2; exit 1; }
umask 022
trap 'rm -f "$PY"' EXIT
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
[ -f /etc/devbox/vault-helper.json ] || { echo "deploy: the vault helper comes first" >&2; exit 1; }
id "$OP" >/dev/null 2>&1 || { echo "deploy: user $OP is missing (the locked vault comes first)" >&2; exit 1; }
command -v git >/dev/null || { echo "deploy: git is not installed on this box" >&2; exit 1; }

# -- what an earlier version of this made: two users shared by every project
for u in op-deploy op-deploy-open; do
  id "$u" >/dev/null 2>&1 || continue
  systemctl stop "devbox-deploy-docker-gated.service" "devbox-deploy-docker-open.service" 2>/dev/null || true
  pkill -KILL -u "$u" 2>/dev/null || true
  userdel "$u" 2>/dev/null || true
  echo "deploy: removed the shared user $u (each project and env now has its own)"
done
rm -f /etc/systemd/system/devbox-deploy-docker-gated.service /etc/systemd/system/devbox-deploy-docker-open.service
rm -rf /var/lib/devbox-deploy/gated /var/lib/devbox-deploy/open

# -- a locked user for each project, env and kind of run. Its home is root's: root writes
#    there (ssh's settings; each run's home, under run/), and the user only in work/, where
#    root never writes. So nothing the user leaves can send a write of root's elsewhere.
install -d -o root -g root -m 0755 /var/lib/devbox-deploy
install -d -o root -g root -m 0711 /var/lib/devbox-deploy/u
DOCKER=0; [ -x /usr/local/bin/dockerd-rootless.sh ] && DOCKER=1
while read -r u p e k; do
  [ -n "$u" ] || continue
  d=/var/lib/devbox-deploy/u/$u
  if ! id "$u" >/dev/null 2>&1; then
    useradd --system --no-create-home --home-dir "$d" --shell /usr/sbin/nologin -c "devbox-deploy $p $e $k" "$u"
    echo "deploy: created user $u (runs $p $e, $k; no login)"
  fi
  passwd -l "$u" >/dev/null
  [ ! -L "$d" ] || rm -f "$d"
  install -d -o root -g root -m 0711 "$d" "$d/run"
  for sub in .ssh work; do [ ! -L "$d/$sub" ] || rm -f "$d/$sub"; done
  install -d -o root -g root -m 0755 "$d/.ssh"
  install -d -o "$u" -g "$u" -m 0700 "$d/work"
  # ssh looks for its files in the user's home as the system has it, not in $HOME. This
  # points it at the run's own home, where a run's key and known servers are put.
  put "$d/.ssh/config" 0644 <<'SSHCONF' || true
# Managed by devbox configure. Do not edit.
Host github.com
  User git
  IdentityFile ${HOME}/.ssh/id_github
  UserKnownHostsFile ${HOME}/.ssh/known_hosts
  IdentitiesOnly yes
Host * !github.com
  IdentityFile ${HOME}/.ssh/id_ed25519
  UserKnownHostsFile ${HOME}/.ssh/known_hosts
  IdentitiesOnly yes
SSHCONF
  if [ "$DOCKER" = 1 ] && { ! grep -q "^$u:" /etc/subuid || ! grep -q "^$u:" /etc/subgid; }; then
    next=$(awk -F: 'BEGIN { m = 100000 } { e = $2 + $3; if (e > m) m = e } END { print m }' /etc/subuid /etc/subgid)
    usermod --add-subuids "$next-$((next + 65535))" --add-subgids "$next-$((next + 65535))" "$u"
  fi
done <<USERS_END
$USERS
USERS_END

# -- a Docker daemon of its own for each of them, without root (builds). Present only
#    where the toolchain installed Docker's rootless start script. Started by a run that
#    needs it and stopped when that run ends. No user session behind it, so no resource
#    limits.
if [ "$DOCKER" = 1 ]; then
  if put /etc/systemd/system/devbox-deploy-docker@.service 0644 <<'UNIT'
# Managed by devbox configure. Do not edit.
[Unit]
Description=Docker for devbox-deploy runs as %i (no root)

[Service]
User=%i
Group=%i
RuntimeDirectory=devbox-deploy-docker-%i
RuntimeDirectoryMode=0700
Environment=XDG_RUNTIME_DIR=/run/devbox-deploy-docker-%i
Environment=HOME=/var/lib/devbox-deploy/u/%i/work
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/dockerd-rootless.sh --exec-opt native.cgroupdriver=cgroupfs
Delegate=yes
UNIT
  then systemctl daemon-reload; echo "deploy: installed Docker for the deploy users"; fi
else
  echo "deploy: no Docker for the deploy users (run 'devbox toolchain' first if a project builds in containers)"
fi

# -- tools the box has only as snaps, for runs: a snap's starter (snap-confine) has to gain
#    privileges and a run may not, so a run is given the program itself. PowerShell's snap
#    is unconfined ("classic"), so its program runs the same without the starter.
install -d -o root -g root -m 0755 /usr/local/lib/devbox-deploy /usr/local/lib/devbox-deploy/bin
if [ -x /snap/powershell/current/opt/powershell/pwsh ]; then
  [ "$(readlink /usr/local/lib/devbox-deploy/bin/pwsh 2>/dev/null)" = /snap/powershell/current/opt/powershell/pwsh ] || {
    ln -sfn /snap/powershell/current/opt/powershell/pwsh /usr/local/lib/devbox-deploy/bin/pwsh
    echo "deploy: runs can use PowerShell (the snap's program, without its starter)"
  }
else
  rm -f /usr/local/lib/devbox-deploy/bin/pwsh
fi

install -d -o root -g root -m 0755 /etc/devbox/deploy /var/log/devbox-deploy
install -d -o root -g root -m 0700 /etc/devbox/deploy/cred /etc/devbox/deploy/key
# Login folders that still have their earlier names (read, full) take the new ones.
for d in /etc/devbox/deploy/cred/*/* /etc/devbox/deploy/key/*/*; do
  [ -d "$d" ] && [ ! -L "$d" ] || continue
  if [ -d "$d/read" ] && [ ! -e "$d/base" ]; then mv "$d/read" "$d/base"; fi
  if [ -d "$d/full" ] && [ ! -e "$d/change" ]; then mv "$d/full" "$d/change"; fi
done
if put /etc/tmpfiles.d/devbox-deploy.conf 0644 <<TMPF
# Managed by devbox configure. Do not edit.
d /run/devbox-deploy 0755 root root -
d /run/devbox-deploy/allow 0700 $OP $OP -
d /run/devbox-deploy/env 0700 root root -
d /run/devbox-deploy/lock 0700 root root -
TMPF
then echo "deploy: installed the permission-slip folder rule"; fi
systemd-tmpfiles --create /etc/tmpfiles.d/devbox-deploy.conf

python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$PY" || { echo "deploy: the script does not parse -- nothing installed" >&2; exit 1; }
LT=$(mktemp); printf '%s\n' "$LIST" > "$LT"
python3 -I "$PY" check-list "$LT" || { rm -f "$LT"; echo "deploy: the list does not pass -- nothing installed" >&2; exit 1; }
[ "$(python3 -I "$PY" users "$LT")" = "$USERS" ] || { rm -f "$LT"; echo "deploy: the users sent do not match the list -- nothing installed" >&2; exit 1; }
rm -f "$LT"
if put /usr/local/sbin/devbox-deploy 0755 < "$PY"; then echo "deploy: installed the script"; fi
[ "$(readlink /usr/local/bin/devbox-deploy 2>/dev/null)" = /usr/local/sbin/devbox-deploy ] || {
  rm -f /usr/local/bin/devbox-deploy; ln -s /usr/local/sbin/devbox-deploy /usr/local/bin/devbox-deploy
  echo "deploy: installed the devbox-deploy command"
}
# devbox-ops: the same program under the name that says what it is for (it deploys, and
# does the rest of what an operator does to a project's servers). Links, root's, in
# folders that are root's: the one file is what runs under either name.
for l in /usr/local/sbin/devbox-ops /usr/local/bin/devbox-ops; do
  [ "$(readlink "$l" 2>/dev/null)" = /usr/local/sbin/devbox-deploy ] || {
    rm -f "$l"; ln -s /usr/local/sbin/devbox-deploy "$l"
    echo "deploy: installed the devbox-ops command ($l)"
  }
done
if printf '{"login":"%s","op":"%s","mount":"%s"}\n' "$LOGIN" "$OP" "$MOUNT" | put /etc/devbox/deploy/conf.json 0644; then
  echo "deploy: installed its settings"
fi
if printf '%s\n' "$LIST" | put /etc/devbox/deploy/list 0644; then
  echo "deploy: installed the list ($(printf '%s\n' "$LIST" | awk '$1 == "project"' | grep -c . || true) project(s))"
fi
t=$(mktemp); printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-deploy\n%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-ops\n' "$LOGIN" "$LOGIN" > "$t"
visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "deploy: sudo rule failed visudo's check" >&2; exit 1; }
if put /etc/sudoers.d/95-devbox-deploy 0440 < "$t"; then echo "deploy: installed its sudo rule"; fi
rm -f "$t"

bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
each() { local u p e k; while read -r u p e k; do [ -n "$u" ] || continue; ( eval "$1" ) || return 1; done <<< "$USERS"; }
check "each project and env has its own run user: no login, password locked" \
  'each '"'"'[ "$(passwd -S "$u" | cut -d" " -f2)" = L ] && [ "$(getent passwd "$u" | cut -d: -f7)" = /usr/sbin/nologin ]'"'"
check "their homes are root's; each writes only in its own work folder" \
  'each '"'"'d=/var/lib/devbox-deploy/u/$u; [ "$(stat -c %U:%a "$d")" = root:711 ] && [ "$(stat -c %U:%a "$d/run")" = root:711 ] && [ "$(stat -c %U:%a "$d/work")" = "$u:700" ] && [ "$(stat -c %U:%a "$d/.ssh")" = root:755 ]'"'"
check "script, list and settings root-owned, not writable by others" \
  'for f in /usr/local/sbin/devbox-deploy /etc/devbox/deploy/list /etc/devbox/deploy/conf.json /etc/devbox/deploy; do [ "$(stat -c %U:%G "$f")" = root:root ] && [ "$(( 0$(stat -c %a "$f") & 022 ))" = 0 ] || exit 1; done'
check "devbox-ops is that same script, by a link that is root's" \
  '[ "$(readlink /usr/local/sbin/devbox-ops)" = /usr/local/sbin/devbox-deploy ] && [ "$(stat -c %U:%G /usr/local/sbin/devbox-ops)" = root:root ] && [ "$(stat -c %U:%a /usr/local/sbin)" = root:755 ]'
if [ "$DOCKER" = 1 ]; then
  check "the deploy users' Docker unit is root-owned and not started at boot" \
    '[ "$(stat -c %U:%a /etc/systemd/system/devbox-deploy-docker@.service)" = root:644 ]'
  check "their container id ranges do not overlap anyone's" \
    '[ -z "$(sort -t: -k2,2n /etc/subuid | awk -F: "\$2 < e { print } { e = \$2 + \$3 }")" ]'
fi
check "ssh is pointed at each run's own home" \
  'each '"'"'[ "$(stat -c %U:%a /var/lib/devbox-deploy/u/$u/.ssh/config)" = root:644 ]'"'"
check "logins readable by root alone"       '[ "$(stat -c %U:%a /etc/devbox/deploy/cred)" = root:700 ] && [ "$(stat -c %U:%a /etc/devbox/deploy/key)" = root:700 ]'
check "sudo rule valid and root-owned"      'visudo -cf /etc/sudoers.d/95-devbox-deploy && [ "$(stat -c %U:%G:%a /etc/sudoers.d/95-devbox-deploy)" = root:root:440 ]'
check "permission slips closed to $LOGIN"   '[ "$(stat -c %U:%a /run/devbox-deploy/allow)" = "$OP:700" ]'
check "$LOGIN is in no deploy user's group" '! id -nG "$LOGIN" | tr " " "\n" | grep -q "^opd-"'
[ "$bad" -eq 0 ] || { echo "deploy: $bad check(s) FAILED" >&2; exit 1; }
EOF2
}

# ---- operator side -----------------------------------------------------------------
deploy_name_ok() { case "$1" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
# A value as the box takes one (its VALUE), so that what the box would refuse is refused
# here, before a touch: plain words, each starting with a letter or a digit, single
# spaces between them, 128 characters at most, no `..`. In the C locale: a letter is a-z.
deploy_value_ok() {
  [ "${#1}" -le 128 ] || return 1
  case "$1" in *..*) return 1 ;; esac
  printf '%s' "$1" | LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9._/@+:,_-]*( [A-Za-z0-9][A-Za-z0-9._/@+:,_-]*)*$' || return 1
  [ "$(printf '%s' "$1" | wc -l | tr -d ' ')" = 0 ]
}
deploy_key_ok() { printf '%s' "$1" | LC_ALL=C grep -Eq '^[a-z][a-z0-9_]*$' && [ "$(printf '%s' "$1" | wc -l | tr -d ' ')" = 0 ]; }

# The newest commit on a project's branch (or the full id of the one named), with its
# first line where GitHub can be asked: "<40 hex> <first line>". Asked from this machine,
# with the operator's own sign-in — never through the box, whose answer the login user
# could shape.
deploy_commit() { # url branch [commit]
  local url=$1 branch=$2 want=${3:-} repo out
  case "$url" in
    git@github.com:*|https://github.com/*|ssh://git@github.com/*)
      repo=${url#git@github.com:}; repo=${repo#https://github.com/}; repo=${repo#ssh://git@github.com/}; repo=${repo%.git}
      if command -v gh >/dev/null 2>&1; then
        # The branch by its full name, so a tag of the same name is not taken for it; the
        # first line is somebody's text: only its printable characters are shown.
        out=$(gh api "repos/$repo/commits/${want:-heads/$branch}" --jq '.sha + " " + (.commit.message | split("\n")[0])' 2>/dev/null \
              | head -1 | LC_ALL=C tr -cd '[:print:]' | cut -c1-120) || out=
        if printf '%s' "$out" | grep -Eq '^[0-9a-f]{40}( .*)?$'; then
          case "$out" in "$want"*) printf '%s\n' "$out"; return 0 ;; esac
        fi
      fi ;;
  esac
  if [ -n "$want" ]; then
    [ "${#want}" = 40 ] || return 1
    printf '%s\n' "$want"; return 0
  fi
  out=$(git ls-remote "$url" "refs/heads/$branch" 2>/dev/null | awk -v r="refs/heads/$branch" '$2 == r { print $1; exit }') || out=
  [ "${#out}" = 40 ] || return 1
  printf '%s\n' "$out"
}

# devbox deploy allow <project> <env> [commit | action] [time]
#   no commit or action: the newest commit on the project's branch, as GitHub has it now.
#   A slip for a commit covers plan and up to two applies of that commit; a slip for an
#   action (one that takes no commit, e.g. rollback) covers one run of it; a slip that
#   names a plan which takes no commit and is given no files of secrets is one to look:
#   such plans, and nothing that changes. (A plan given files is named like an action.)
#   time is 90s, 15m or 2h; default 2h, most 8h.
deploy_allow() {
  deploy_list_prime
  local project=${1:-} env=${2:-} t=2h secs n unit host until x commit= action= line url branch got tip subject id what csubject= can names hint kind looks look own=0 ask=0 cmdfile=
  local usage="usage: $(basename "$0") deploy allow <project> <env> [commit | action [name=value ...]] [time, e.g. 30m or 2h]"
  local vals= nvals=0 plain=0 k
  deploy_name_ok "$project" && deploy_name_ok "$env" || die "$usage"
  shift 2
  for x in "$@"; do
    # action=<name> and commit=<id> say which is meant, for a name that reads as the other
    case "$x" in
      action=*) [ -z "$action$commit" ] && deploy_name_ok "${x#action=}" || die "$usage"; action=${x#action=}; plain=$((plain + 1)); continue ;;
      commit=*) x=${x#commit=}; printf '%s' "$x" | grep -Eq '^[0-9a-f]{7,40}$' || die "$usage" ;;
      [a-z]*=*)
        # A value the slip is for: with these, it covers a run with exactly these values
        # and no other. What the box takes for a value, a line each (one may hold spaces).
        k=${x%%=*}
        deploy_key_ok "$k" || die "allow: '$k' is not a value's name"
        case "$k" in env|project|commit|action) die "allow: '$k' is not a value's name" ;; esac
        deploy_value_ok "${x#*=}" || die "allow: bad value '$x' (words of letters, digits and ._/@+:,_- , each starting with a letter or a digit, single spaces between them, 128 characters at most)"
        case $'\n'"$vals" in *$'\n'"$k="*) die "allow: '$k' is named twice" ;; esac
        vals="$vals$x"$'\n'; nvals=$((nvals + 1)); continue ;;
    esac
    plain=$((plain + 1))
    if printf '%s' "$x" | grep -Eq '^[0-9]+[smh]$'; then t=$x
    elif printf '%s' "$x" | grep -Eq '^[0-9a-f]{7,40}$'; then [ -z "$action$commit" ] || die "allow: name one commit or one action"; commit=$x
    elif deploy_name_ok "$x"; then [ -z "$action$commit" ] || die "allow: name one commit or one action"; action=$x
    else die "$usage"; fi
  done
  [ "$plain" -le 2 ] && [ "$nvals" -le 16 ] || die "$usage"
  [ -z "$vals" ] || [ -n "$action" ] || die "allow: values are named with an action: $(basename "$0") deploy allow $project $env <action> name=value ..."
  n=${t%[smh]}; unit=${t#"$n"}
  # Digits and nothing else, and few of them, before any arithmetic: an argument with a
  # line break in it passes the test above on one line alone.
  case "$n" in ''|*[!0-9]*|??????*) die "$usage" ;; esac
  n=$((10#$n))   # 08m is eight minutes, not a bad octal number
  case "$unit" in s) secs=$n ;; m) secs=$((n * 60)) ;; h) secs=$((n * 3600)) ;; esac
  [ "$secs" -ge 1 ] && [ "$secs" -le 28800 ] || die "allow: the time must be between 1 second and 8 hours"
  # What a run executes is the branch's own code, whichever commit it deploys: every slip
  # is for the branch as it is now, and is void once the branch moves.
  line=$(deploy_list | awk -v p="$project" '$1 == "project" && ($2 "") == (p "") && !d { print $3, ($4 == "" || $4 ~ /^#/ ? "main" : $4); d = 1 }') || die "invalid deploy list (see above)"
  [ -n "$line" ] || die "allow: '$project' is not in the deploy list"
  url=${line% *}; branch=${line##* }
  # What the box would refuse is refused here, before GitHub is asked anything and before
  # the touch, and says what to type. (By this machine's list: a box with an older one
  # may still refuse after the touch.) Names are compared whole and as they are written,
  # with no pipe: a name may hold a dot, and a reader that stops early would break one.
  can=$(deploy_ask slips | awk -v p="$project" -v e="$env" '($1 "") == (p "") && ($2 "") == (e "") { $1 = ""; $2 = ""; sub(/^  /, ""); print }') || die "invalid deploy list (see above)"
  [ -n "$can" ] || die "allow: the deploy list has no '$env' for '$project'"
  can=$'\n'"$can"$'\n'
  # (A name that reads as a commit or a time is said to be an action: action=<name>.)
  names=; looks=
  while read -r kind n _; do
    case "$kind" in action|look) ;; *) continue ;; esac
    ! printf '%s' "$n" | grep -Eq '^([0-9a-f]{7,40}|[0-9]+[smh])$' || n="action=$n"
    if [ "$kind" = action ]; then names="${names:+$names | }$n"; else looks="${looks:+$looks | }$n"; fi
  done <<CAN
$can
CAN
  hint=
  case "$can" in *$'\ncommit\n'*) hint="$(basename "$0") deploy allow $project $env   (the newest commit: it covers every action that takes one)" ;; esac
  [ -z "$names" ] || hint="${hint:+$hint
  or: }$(basename "$0") deploy allow $project $env <$names>"
  [ -z "$looks" ] || hint="${hint:+$hint
  or: }to look and change nothing, $(basename "$0") deploy allow $project $env <$looks>"
  # A project whose own commands the box runs: any other name is one of those, and is
  # asked for as that (own=<name>): a slip that covers that command and nothing else.
  # (Whether the project has it is known on the box, from the commit last deployed: a
  # name it does not have gives a slip that covers nothing.)
  case "$can" in *$'\ncommands '*) cmdfile=${can##*$'\ncommands '}; cmdfile=${cmdfile%%$'\n'*}
    hint="${hint:+$hint
  or: }for a command of the project's own (its $cmdfile), $(basename "$0") deploy allow $project $env <its name>   (action=<its name>, if it reads as a commit or a time)" ;; esac
  [ -n "$hint" ] && hint="Type: $hint" || hint="The list gives '$project' '$env' nothing a slip could be for."
  look=0
  if [ -n "$action" ]; then
    case "$can" in
      *$'\n'"action $action"$'\n'*) ;;
      *$'\n'"look $action"$'\n'*) look=1 ;;
      *$'\n'"own $action"$'\n'*) own=1 ;;
      *$'\n'"ask $action"$'\n'*) own=1; ask=1 ;;
      *$'\n'"covered $action read"$'\n'*) die "allow: '$action' only reads, and needs no slip. Nothing was asked of you. Run it: $(basename "$0") deploy $project $env $action   (with the values it takes, if any)" ;;
      *$'\n'"takes $action"$'\n'*) die "allow: '$action' takes a commit, so its slip names the commit and not the action. Nothing was asked of you. Type: $(basename "$0") deploy allow $project $env" ;;
      *) [ -n "$cmdfile" ] || die "allow: '$action' is not an action of '$project' in the deploy list. Nothing was asked of you. $hint"
         # What the box would never take for a command's name is refused here, before the touch.
         case "$can" in *$'\n'"reserved $action"$'\n'*) die "allow: '$action' is a word of the deploy command's own, and can be no command's name. Nothing was asked of you. $hint" ;; esac
         [ "${#action}" -le 64 ] || die "allow: a command's name is 64 characters at most. Nothing was asked of you."
         own=1 ;;
    esac
  else
    case "$can" in *$'\ncommit\n'*) ;; *) die "allow: no action of '$project' that needs a slip takes a commit, so a slip names the action. Nothing was asked of you. $hint" ;; esac
  fi
  # An action whose slip has to name the values it is for: refused here, before the touch,
  # when none are named. (The box refuses it too, when the run comes.)
  if [ -z "$vals" ] && [ -n "$action" ]; then
    case "$can" in *$'\n'"strict $action"$'\n'*)
      x=$action; ! printf '%s' "$x" | grep -Eq '^([0-9a-f]{7,40}|[0-9]+[smh])$' || x="action=$x"
      die "allow: a permission for '$action' has to name the values it is for: they are yours to say, not the box's. Nothing was asked of you. Type: $(basename "$0") deploy allow $project $env $x name=value ...   (a listed action's values: $(basename "$0") deploy list; a command of the project's own: its file of commands)" ;;
    esac
  fi
  [ -z "$vals" ] || [ "$look" != 1 ] || die "allow: '$action' only looks, and goes by the slip to look, which is for every such action: values are not named for it. Nothing was asked of you. Type: $(basename "$0") deploy allow $project $env $action"
  got=$(deploy_commit "$url" "$branch") \
    || die "allow: could not find the newest commit on $branch of $url from this machine (sign in with gh, or check that git can reach it)"
  tip=${got%% *}; subject=; [ "$got" = "$tip" ] || subject=${got#* }
  if [ "$look" = 1 ]; then
    what="look=$action"   # said to the box as what it is: it gives no slip to look for a name that changes things there
  elif [ "$ask" = 1 ]; then
    what="ask=$action"      # said to the box as what it is: it gives no such slip for a name its list has on no ask line
  elif [ "$own" = 1 ]; then
    what="own=$action"      # said to the box as what it is: it gives no such slip for a name its list has as an action
  elif [ -n "$action" ]; then
    what="action=$action"
  elif [ -n "$commit" ]; then
    got=$(deploy_commit "$url" "$branch" "$commit") || die "allow: could not find commit $commit of $url from this machine (sign in with gh, or name it by its full id)"
    id=${got%% *}; csubject=; [ "$got" = "$id" ] || csubject=${got#* }
    what="commit=$id"
  else
    id=$tip; what="commit=$tip"
  fi
  host=$(vaulthelper_host) || exit 1
  until=$(date -v "+${secs}S" '+%H:%M' 2>/dev/null || date -d "+${secs} seconds" '+%H:%M' 2>/dev/null || echo "?")
  local how="with the values it chooses"; [ -z "$vals" ] || how="with the values named below and no others"
  {
    echo "Request, for box '$DROPLET_NAME' ($host):"
    if [ "$look" = 1 ]; then
      echo "  let '$DEVBOX_USER' LOOK at '$project' '$env' and change nothing: the listed plan actions"
      echo "  that take no commit and are given no files of secrets, with the values it chooses,"
      echo "  any number of times until the time is up. By this machine's list those are:"
      echo "    $(printf '%s' "$looks" | sed 's/ | /, /g; s/action=//g')"
      echo "  (these log in with the project's change logins, to its servers too: that they change"
      echo "  nothing is the project's code to keep, as for any plan. '$DEVBOX_USER' reads what they print)"
      case "$can" in *$'\nownlook '*)
        echo "  (those of them that are the project's own commands run what its $cmdfile says in the"
        echo "  commit last deployed to '$env' from the box, or in $branch as it is now where the box has"
        echo "  no deploy there on record: the list's look line is what says they only look)" ;; esac
    elif [ "$ask" = 1 ]; then
      echo "  let '$DEVBOX_USER' run '$action' on '$project' '$env', $how: one run,"
      echo "  however it ends."
      echo "  '$action' is a command of the project's own that the deploy list says only looks, and"
      echo "  asks for each time: what it shows is not for every look. What it prints is shown to"
      echo "  '$DEVBOX_USER' and kept in no file on the box. What it runs is what the project's"
      echo "  $cmdfile says in the commit last deployed to '$env' from the box (where the box has"
      echo "  no deploy there on record: in $branch as it is now), with the project's change logins:"
      echo "  that it changes nothing is the project's code to keep."
      echo "  This permission covers that command and nothing else."
    elif [ "$own" = 1 ]; then
      echo "  let '$DEVBOX_USER' run '$action' on '$project' '$env', $how: one run."
      echo "  '$action' is not an action of the deploy list: it is a command of the project's own, and"
      echo "  what it runs is what the project's $cmdfile says in the commit last deployed to '$env'"
      echo "  from the box (where the box has no deploy there on record: in $branch as it is now)."
      echo "  It runs with the project's change logins, on its servers too, and may change anything"
      echo "  there. This permission covers that command and nothing else: if the project has no"
      echo "  such command, it covers nothing."
      echo "  if the deploy list gives '$action' files of secrets, that run is handed them"
    elif [ -n "$action" ]; then
      echo "  let '$DEVBOX_USER' run '$action' on '$project' '$env', $how:"
      echo "  once if it changes things; a plan (a dry run) any number of times until the time is up"
      echo "  if the deploy list gives '$action' files of secrets, each of those runs is handed them"
    elif [ "$id" = "$tip" ]; then
      echo "  let '$DEVBOX_USER' plan and deploy '$project' to '$env': the newest commit on $branch"
    else
      echo "  let '$DEVBOX_USER' plan and deploy '$project' to '$env': an earlier commit,"
      echo "    ${id:0:12}  ${csubject:-(first line not known)}"
    fi
    if [ -n "$vals" ]; then
      echo "  ONLY WITH EXACTLY THESE VALUES (a run with any other, or with one more or fewer, is refused):"
      printf '%s' "$vals" | sed 's/^/    /'
    elif [ -n "$action" ] && [ "$look" != 1 ]; then
      echo "  (name values after the action to allow a run with those values only: name=value ...)"
    fi
    echo "  with $branch as it is now:"
    echo "    ${tip:0:12}  ${subject:-(first line not known: GitHub was not asked)}"
    echo "  a new commit on $branch ends this permission"
    [ -n "$action" ] || echo "  this covers every listed action that takes a commit, for that commit; a deploy that"
    [ -n "$action" ] || echo "  fails may be tried once more, and one that succeeds ends this permission"
    [ "$look" = 1 ] || [ "$own" = 1 ] || [ -n "$vals" ] || echo "  it also covers the listed plan actions that take no commit, any number of times"
    case "$can" in *$'\nownlook '*) [ "$look" = 1 ] || [ "$own" = 1 ] || [ -n "$vals" ] || echo "  and the project's own commands that the list's look line names" ;; esac
    [ "$look" = 1 ] || [ "$own" = 1 ] || [ -n "$vals" ] || echo "  (but not an action that is given files of secrets: only a permission that names one"
    [ "$look" = 1 ] || [ "$own" = 1 ] || [ -n "$vals" ] || echo "  of those covers them, its plan too -- and such a run's code is handed those files)"
    [ -z "$vals" ] || [ "$own" = 1 ] || echo "  it covers '$action' with those values and nothing else"
    [ "$look" = 1 ] || [ "$ask" = 1 ] || echo "  a run that fails in its first minute does not count, three times at most"
    if [ "$look" = 1 ]; then echo "  an earlier permission to look at '$project' '$env' is replaced; one for a change is left as it is"
    elif [ -n "$action" ]; then echo "  an earlier permission for '$action' on '$project' '$env' is replaced"
    else echo "  an earlier permission for a commit of '$project' '$env' is replaced"; fi
    echo "  within $t (until about $until), or until the box restarts or you revoke it"
    echo "Confirm with the vault admin key (Touch ID)…"
  } >&2
  # (The values go as one word: the way to the box splits words at spaces.)
  set -- "$project" "$env" "$secs" "$what" "tip=$tip"
  [ -z "$vals" ] || set -- "$@" "values=$(printf '%s' "$vals" | base64 | tr -d '\n ')"
  VAULT_ADMIN_FRESH=1 vault_admin "$host" deploy-allow "$@" </dev/null \
    || die "allow failed (see above) — nothing was allowed. (A box whose devbox-deploy is older than this machine's refuses: devbox configure --admin)"
}

# The two sets of logins: `base`, which every run of that project and env gets, and
# `change`, which a run that plans or applies gets as well. They were once written read
# and full, and are still taken so.
deploy_login() { case "${1:-}" in base|read) echo base ;; change|full) echo change ;; *) return 1 ;; esac; }
# A login folder on this machine that still has its earlier name takes the new one.
deploy_cred_renamed() { # project env
  local d="$(deploy_cred_root)/$1/$2"
  [ ! -d "$d/read" ] || [ -e "$d/base" ] || mv "$d/read" "$d/base"
  [ ! -d "$d/full" ] || [ -e "$d/change" ] || mv "$d/full" "$d/change"
}

# devbox deploy credential <project> <env> <base|change> — deliver that login folder to the
# box, readable by root alone. It travels inside the root script; never a command line.
deploy_credential() {
  deploy_list_prime
  local project=${1:-} env=${2:-} level=${3:-} dir host blob
  deploy_name_ok "$project" && deploy_name_ok "$env" || die "usage: $(basename "$0") deploy credential <project> <env> <base|change>"
  level=$(deploy_login "$level") || die "usage: $(basename "$0") deploy credential <project> <env> <base|change>"
  deploy_cred_renamed "$project" "$env"
  dir="$(deploy_cred_root)/$project/$env/$level"
  # What the list says of this login's settings files is made anew first, so that a line
  # with keep= never sends more than it names, whichever command delivers.
  # A list that does not pass stops here: it is never taken for one with no such lines.
  SETTINGS_ARE=none
  if [ -f "$(deploy_list_file)" ]; then
    deploy_list >/dev/null || die "invalid deploy list (see above)"
    deploy_listed "$project" "$env"
    deploy_settings_check "$project" "$env"
    deploy_settings_place "$project" "$env" "$level"
  elif [ -f "$(deploy_settings_made "$project" "$env" "$level")" ]; then
    die "no deploy list at $(deploy_list_file), and this login's settings files were made from one: nothing is sent without it"
  fi
  if [ "$SETTINGS_ARE" = gone ] && ! { [ -f "$dir/env" ] || [ -d "$dir/home" ] || [ -d "$dir/repo" ]; }; then
    deploy_settings_drop "$project" "$env" "$level"
    rm -f "$(deploy_settings_made "$project" "$env" "$level")"
    return 0
  fi
  [ -d "$dir" ] || die "no login folder at $dir — put an 'env' file (NAME=value lines), a 'home/' tree and/or a 'repo/' tree there"
  [ -f "$dir/env" ] || [ -d "$dir/home" ] || [ -d "$dir/repo" ] || die "$dir holds none of: an 'env' file, a 'home' folder, a 'repo' folder"
  # Links are followed under repo/ only (to the master settings files); each must lead to a file.
  [ -z "$(find "$dir" -type l ! -path "$dir/repo/*" -print -quit)" ] || die "$dir holds a link outside repo/ — only plain files and folders are delivered"
  [ -z "$(find "$dir" -type l ! -exec test -f {} \; -print -quit)" ] || die "$dir/repo holds a link that does not lead to a file"
  blob=$(cd "$dir" && COPYFILE_DISABLE=1 tar -chf - $( [ -f env ] && echo env ) $( [ -d home ] && echo home ) $( [ -d repo ] && echo repo ) 2>/dev/null | base64 | tr -d '\n') || die "could not pack $dir"
  [ -n "$blob" ] || die "could not pack $dir"
  host=$(vaulthelper_host) || exit 1
  log "delivering the '$level' login of $project $env to $host"
  {
    printf "set -eu\numask 077\nP='%s'; E='%s'; L='%s'\n" "$project" "$env" "$level"
    printf "[ -d /etc/devbox/deploy/cred ] || { echo 'devbox-deploy is not installed on this box -- run: devbox configure --admin' >&2; exit 1; }\n"
    printf "t=\$(mktemp -d)\ntrap 'rm -rf \"\$t\"' EXIT\nbase64 -d > \"\$t/in.tar\" <<'DEVBOX_DEPLOY_CRED'\n%s\nDEVBOX_DEPLOY_CRED\n" "$blob"
    cat <<'EOF2'
# Only plain files and folders, only `env`, `home/...` and `repo/...`, nothing that climbs out.
tar -tvf "$t/in.tar" | awk '{ n = $NF } substr($1,1,1) !~ /[-d]/ || n ~ /(^|\/)\.\.(\/|$)/ || n ~ /^\// || (n != "env" && n !~ /^(home|repo)(\/|$)/) || n ~ /^repo\/\.git(\/|$)/ { bad = 1 } END { exit bad }' \
  || { echo "deploy: that login folder holds something unexpected -- nothing installed" >&2; exit 1; }
mkdir "$t/out"; tar -xf "$t/in.tar" -C "$t/out" --no-same-owner --no-same-permissions
find "$t/out" -name '._*' -delete
chown -R root:root "$t/out"; chmod -R go-rwx "$t/out"
d=/etc/devbox/deploy/cred/$P/$E/$L
install -d -o root -g root -m 0700 "/etc/devbox/deploy/cred/$P" "/etc/devbox/deploy/cred/$P/$E"
rm -rf "$d"; mv "$t/out" "$d"; chmod 0700 "$d"
echo "deploy: installed the '$L' login of $P $E ($(find "$d" -type f | wc -l | tr -d ' ') file(s), readable by root alone)"
grep -q "^env[[:space:]]\+$P[[:space:]]\+$E[[:space:]]" /etc/devbox/deploy/list 2>/dev/null || echo "deploy: note -- $P $E is not in the deploy list on this box yet"
EOF2
  } | box_root "$host" || die "could not deliver the login (see above)"
  # The box now has this login without the settings files taken away: forget them.
  if [ "$SETTINGS_ARE" = gone ]; then rm -f "$(deploy_settings_made "$project" "$env" "$level")"; fi
}

# devbox deploy azure-key <project> <env> <base|change> [renew] [prune] [days=<n>] [app=<id> tenant=<id> [subscription=<id>]]
# A certificate has to have an end date; it is ten years away unless days= says sooner.
# Where the list has `azure` lines for it and az on this machine is signed in, the app in
# Azure is made or updated to match too (asked first), and its ids recorded on the box.
# An Azure sign-in for that project, env and level, by certificate. The private key is made
# on the box, as root, and never leaves it; what is printed is the public half, which is
# what Azure is given (not a secret). `renew` makes a new key: Azure must then be given the
# new public half before the next run. The ids say which Azure app the key signs in as.
# The box's part: make the key if there is none (or renew), record the ids, print the state
# and the public half.
deploy_azure_key_box() { # project env level renew app tenant sub days
  local project=$1 env=$2 level=$3 renew=$4 app=$5 tenant=$6 sub=$7 days=$8 host
  host=$(vaulthelper_host) || exit 1
  {
    printf "set -eu
umask 077
P='%s'; E='%s'; L='%s'; RENEW='%s'; APP='%s'; TENANT='%s'; SUB='%s'; DAYS='%s'
" "$project" "$env" "$level" "$renew" "$app" "$tenant" "$sub" "$days"
    cat <<'EOF2'
[ -d /etc/devbox/deploy/cred ] || { echo 'devbox-deploy is not installed on this box -- run: devbox configure --admin' >&2; exit 1; }
command -v openssl >/dev/null || { echo "deploy: openssl is not installed on this box" >&2; exit 1; }
d=/etc/devbox/deploy/key/$P/$E/$L
install -d -o root -g root -m 0700 /etc/devbox/deploy/key "/etc/devbox/deploy/key/$P" "/etc/devbox/deploy/key/$P/$E" "$d"
if [ ! -f "$d/azure.pem" ] || [ "$RENEW" = 1 ]; then
  t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days "$DAYS" -subj "/CN=devbox-deploy-$P-$E-$L" -keyout "$t/k" -out "$t/c" 2>/dev/null     || { echo "deploy: could not make a key" >&2; exit 1; }
  cat "$t/k" "$t/c" > "$t/pem"
  install -o root -g root -m 0600 "$t/pem" "$d/azure.pem"
  install -o root -g root -m 0600 "$t/c" "$d/azure.crt"
  echo "deploy: made a new Azure sign-in key for $P $E ($L); the private half stays on this box, readable by root alone"
  [ "$RENEW" != 1 ] || echo "deploy: the old key is gone -- give Azure the new public half below before the next run"
fi
if [ -n "$APP" ]; then
  printf '{"app":"%s","tenant":"%s","subscription":"%s"}
' "$APP" "$TENANT" "$SUB" > "$d/azure.json"
  chmod 0600 "$d/azure.json"
  echo "deploy: recorded the app, tenant and subscription ids"
fi
echo "Azure sign-in key for $P $E ($L):"
echo "  runs out:  $(openssl x509 -noout -enddate -in "$d/azure.crt" | cut -d= -f2)"
if [ -f "$d/azure.json" ]; then echo "  ids:       $(tr -d '{}"' < "$d/azure.json")"; else echo "  ids:       not set yet (app=... tenant=...)"; fi
echo "  public half (give this to Azure; it is not a secret):"
cat "$d/azure.crt"
EOF2
  } | box_root "$host"
}

# Azure's part, from this machine, with the operator's own az sign-in: an app named for
# the project, env and level, whose one credential is the public half in $4, and the
# rights the list's `azure` lines give it -- each on one resource. Prints "<app> <tenant>
# <subscription>" as its last line. Nothing here is secret.
DEPLOY_PUSH_ROLE="Devbox Secrets Push"
deploy_at_terminal() { [ -t 0 ]; }   # apart, so that the tests can answer for a terminal
deploy_azure_apply() { # project env level certfile [prune]
  local project=$1 env=$2 level=$3 cert=$4 prune=${5:-0} rights sub tenant name was= app oid role scope have extra answer err n=0 want is back=
  rights=$(deploy_ask azure | awk -F'\t' -v p="$project" -v e="$env" -v l="$level" '($1 "") == (p "") && ($2 "") == (e "") && ($3 "") == (l "") { print $4 "\t" $5 }') || return 1
  [ -n "$rights" ] || { log "the deploy list has no 'azure' lines for $project $env $level — Azure is left as it is (give it the public half above yourself, then: app=… tenant=…)"; return 3; }
  command -v az >/dev/null 2>&1 || { warn "az is not installed on this machine — Azure is left as it is"; return 3; }
  sub=$(printf '%s\n' "$rights" | awk -F'\t' '{ split($2, a, "/"); print a[3] }' | sort -u)
  [ "$(printf '%s\n' "$sub" | grep -c .)" = 1 ] || die "azure-key: the 'azure' lines for $project $env $level name more than one subscription"
  tenant=$(az account show --subscription "$sub" --query tenantId -o tsv 2>/dev/null | tr -d '\r') || tenant=
  if [ -z "$tenant" ] || ! az account get-access-token --subscription "$sub" --query expiresOn -o tsv >/dev/null 2>&1 \
     || ! az ad signed-in-user show --query id -o tsv >/dev/null 2>&1; then
    {
      echo "az on this machine is not signed in to subscription $sub (or its sign-in ran out)."
      echo "Sign in, then run this same command again — the key on the box is kept:"
      echo "  az login${tenant:+ --tenant $tenant}"
    } >&2
    return 4
  fi
  # The app is made by `az ad`, which works in the directory of az's CURRENT subscription,
  # whatever --subscription says elsewhere. With that on another directory the app would be
  # made there, where this subscription cannot give it anything. So az is pointed at this
  # subscription for the length of this step, and back at the one it was on when the step
  # ends, however it ends (this function runs inside $(...), so the trap is that copy's own).
  is=$(az account show --query tenantId -o tsv 2>/dev/null | tr -d '\r') || is=
  if [ "$is" != "$tenant" ]; then
    back=$(az account show --query id -o tsv 2>/dev/null | tr -d '\r') || back=
    az account set --subscription "$sub" >/dev/null 2>&1 \
      || die "azure-key: could not point az at subscription $sub (try: az account set --subscription $sub)"
    if [ -n "$back" ]; then
      case "$back" in *[!0-9a-fA-F-]*) die "azure-key: az names its current subscription oddly" ;; esac
      # The id is written into the trap now: the local is gone by the time the trap runs.
      trap "az account set --subscription '$back' >/dev/null 2>&1 || echo 'devbox: could not point az back at subscription $back -- do it yourself: az account set --subscription $back' >&2" EXIT
      trap 'exit 130' INT TERM HUP
    fi
    log "az is pointed at subscription $sub for this step${back:+, and goes back to $back after it}"
  fi
  name="devbox-deploy-$project-$env-$level"
  app=$(az ad app list --display-name "$name" --query "[?displayName=='$name'].appId" -o tsv | tr -d '\r')   # by its whole name: az's own filter takes every name that begins with it
  [ "$(printf '%s\n' "$app" | grep -c .)" -le 1 ] || die "azure-key: the directory has more than one app named '$name': remove the ones that are not this box's, then run this again"
  if [ -z "$app" ]; then   # made when the logins were called read and full: it takes the new name
    was="devbox-deploy-$project-$env-$( [ "$level" = base ] && echo read || echo full )"
    app=$(az ad app list --display-name "$was" --query "[?displayName=='$was'].appId | [0]" -o tsv | tr -d '\r')
    [ -n "$app" ] || was=
  fi
  {
    echo "In Azure (tenant $tenant, subscription $sub), with your sign-in on this machine:"
    if [ -n "$was" ]; then echo "  app '$was' exists ($app): it is renamed '$name', and its credentials are replaced by the public half above"
    elif [ -n "$app" ]; then echo "  app '$name' exists ($app): its credentials are replaced by the public half above"
    else echo "  make app '$name', whose one credential is the public half above"; fi
    printf '%s\n' "$rights" | while IFS=$'\t' read -r role scope; do echo "  give it: $role  on  ${scope##*/providers/}"; done
    ! printf '%s\n' "$rights" | grep -q "^$DEPLOY_PUSH_ROLE	" \
      || echo "  ('$DEPLOY_PUSH_ROLE' reads a vault's secrets and sets them, a new value over an old one included; it cannot delete one. It is made in the subscription if it is not there yet)"
    printf "Go on? Type yes: "
  } >&2
  deploy_at_terminal || die "azure-key: changing Azure is confirmed at a terminal"
  answer=$(read_typed)
  [ "$answer" = yes ] || die "not done — Azure is as it was"
  if [ -z "$app" ]; then
    app=$(az ad app create --display-name "$name" --sign-in-audience AzureADMyOrg --query appId -o tsv | tr -d '\r') && [ -n "$app" ] || die "azure-key: could not make the app (above)"
    log "made app $name ($app)"
  fi
  if [ -n "$was" ]; then
    if az ad app update --id "$app" --display-name "$name" -o none; then log "app $was is now named $name"
    else warn "could not rename app $was (above) — it works as it is, under its earlier name"; fi
  fi
  az ad app credential reset --id "$app" --cert "@$cert" -o none || die "azure-key: could not give the app its certificate (above)"
  log "the app's one credential is now this key's public half"
  oid=$(az ad sp show --id "$app" --query id -o tsv 2>/dev/null | tr -d '\r') || oid=
  [ -n "$oid" ] || oid=$(az ad sp create --id "$app" --query id -o tsv | tr -d '\r')
  [ -n "$oid" ] || die "azure-key: could not make the app's service principal"
  # The one role that is not Azure's own: read and set a vault's secrets, and nothing
  # that takes one away. Made in the subscription the first time a list names it.
  if printf '%s\n' "$rights" | grep -q "^$DEPLOY_PUSH_ROLE	"; then
    want='["Microsoft.KeyVault/vaults/read"] ["Microsoft.KeyVault/vaults/secrets/getSecret/action","Microsoft.KeyVault/vaults/secrets/readMetadata/action","Microsoft.KeyVault/vaults/secrets/setSecret/action"]'
    is=$(az role definition list --custom-role-only true --name "$DEPLOY_PUSH_ROLE" --subscription "$sub" -o json 2>/dev/null \
         | jq -r 'if length == 0 then "" else .[0].permissions | [(map(.actions // []) | add | sort | tojson), (map(.dataActions // []) | add | sort | tojson), (map((.notActions // []) + (.notDataActions // [])) | add | length | tostring)] | join(" ") end' 2>/dev/null) || is=
    if [ -z "$is" ]; then
      az role definition create --subscription "$sub" -o none --role-definition "$(printf '{"Name":"%s","Description":"Read and set Key Vault secrets. No delete, no purge, no recover.","Actions":["Microsoft.KeyVault/vaults/read"],"NotActions":[],"DataActions":["Microsoft.KeyVault/vaults/secrets/getSecret/action","Microsoft.KeyVault/vaults/secrets/setSecret/action","Microsoft.KeyVault/vaults/secrets/readMetadata/action"],"NotDataActions":[],"AssignableScopes":["/subscriptions/%s"]}' "$DEPLOY_PUSH_ROLE" "$sub")" \
        || die "azure-key: could not make the role '$DEPLOY_PUSH_ROLE' in subscription $sub. Either your sign-in may not make roles there, or the directory has a role of that name for another subscription (a custom role's name is one for the whole directory): add /subscriptions/$sub to that role's assignable scopes, then run this again"
      log "made the role '$DEPLOY_PUSH_ROLE' in subscription $sub (read and set secrets; no delete)"
    elif [ "$is" != "$want 0" ]; then
      # A role of that name which someone else made, or changed: not given on its name alone.
      die "azure-key: subscription $sub has a role named '$DEPLOY_PUSH_ROLE' that is not this tool's (it allows something else than: read the vault, get, set and read the metadata of secrets). Nothing is given — look at that role in Azure first"
    fi
  fi
  while IFS=$'\t' read -r role scope; do
    # A new service principal takes a moment to be known everywhere: try a few times.
    n=0
    until err=$(az role assignment create --assignee-object-id "$oid" --assignee-principal-type ServicePrincipal --role "$role" --scope "$scope" -o none 2>&1); do
      n=$((n + 1)); [ "$n" -lt 6 ] || { printf '%s\n' "$err" >&2; die "azure-key: could not give '$role' on $scope (does your sign-in have the right to assign roles there?)"; }
      sleep 10
    done
    log "it has: $role  on  ${scope##*/providers/}"
  done <<EOF2
$rights
EOF2
  have=$(az role assignment list --assignee "$oid" --all --subscription "$sub" --query '[].[roleDefinitionName,scope,id]' -o tsv | tr -d '\r')
  log "Azure lists $(printf '%s\n' "$have" | grep -c .) right(s) for it in all"
  extra=$(printf '%s\n' "$have" | while IFS=$'\t' read -r role scope id; do
    [ -n "$role" ] || continue
    printf '%s\n' "$rights" | grep -qixF "$role"$'\t'"$scope" || printf '%s\t%s\t%s\n' "$role" "$scope" "$id"
  done)
  if [ -n "$extra" ]; then
    printf '%s\n' "$extra" | while IFS=$'\t' read -r role scope id; do
      if [ "$prune" = 1 ]; then az role assignment delete --ids "$id" -o none && log "took away (not in the list): $role  on  ${scope##*/providers/}"
      else warn "it also has, and the list does not say so: $role  on  $scope   (to take it away: add 'prune')"; fi
    done
  fi
  printf '%s %s %s\n' "$app" "$tenant" "$sub"
}

deploy_azure_key() {
  deploy_list_prime
  local project=${1:-} env=${2:-} level=${3:-} renew=0 prune=0 app= tenant= sub= days=3650 a out cert ids rc
  local use="usage: $(basename "$0") deploy azure-key <project> <env> <base|change> [renew] [prune] [days=<n>] [app=<id> tenant=<id> [subscription=<id>]]"
  deploy_name_ok "$project" && deploy_name_ok "$env" || die "$use"
  level=$(deploy_login "$level") || die "$use"
  shift 3
  for a in "$@"; do
    case "$a" in
      renew) renew=1 ;;
      prune) prune=1 ;;
      days=*) days=${a#days=}; case "$days" in ''|*[!0-9]*) die "azure-key: days= takes a number" ;; esac
              [ "$days" -ge 1 ] && [ "$days" -le 3650 ] || die "azure-key: days= is between 1 and 3650 (ten years)" ;;
      app=*|tenant=*|subscription=*)
        printf '%s' "${a#*=}" | grep -qiE '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' || die "azure-key: '${a%%=*}' must be an id like 1a2b3c4d-0000-0000-0000-1a2b3c4d5e6f"
        case "$a" in app=*) app=${a#*=} ;; tenant=*) tenant=${a#*=} ;; *) sub=${a#*=} ;; esac ;;
      *) die "$use" ;;
    esac
  done
  if [ -n "$app$tenant$sub" ]; then [ -n "$app" ] && [ -n "$tenant" ] || die "azure-key: give app= and tenant= together"; fi
  out=$(deploy_azure_key_box "$project" "$env" "$level" "$renew" "$app" "$tenant" "$sub" "$days") || die "azure-key failed (see above)"
  printf '%s\n' "$out"
  [ -z "$app" ] || return 0                       # ids given by hand: nothing to ask Azure
  cert=$(mktemp) || die "azure-key: no temporary file"
  printf '%s\n' "$out" | sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p' > "$cert"
  grep -q 'END CERTIFICATE' "$cert" || { rm -f "$cert"; die "azure-key: the box did not print the public half"; }
  rc=0; ids=$(deploy_azure_apply "$project" "$env" "$level" "$cert" "$prune") || rc=$?
  rm -f "$cert"
  # Not signed in, but this key was given to Azure before and is not new: nothing is owed.
  if [ "$rc" = 4 ] && [ "$renew" = 0 ] && printf '%s\n' "$out" | grep -q '^  ids:  *app:' && ! printf '%s\n' "$out" | grep -q 'made a new Azure sign-in key'; then
    warn "Azure was set up for this key before; it was not looked at again (sign in with az and run this again to check its rights against the list)"
    return 0
  fi
  case "$rc" in 0) ;; 3) return 0 ;; *) exit 1 ;; esac
  ids=$(printf '%s\n' "$ids" | tail -1)
  set -- $ids
  if printf '%s\n' "$out" | grep -q "app:$1,tenant:$2,subscription:$3"; then log "the box already has these ids — done"; return 0; fi
  log "recording the app on the box"
  deploy_azure_key_box "$project" "$env" "$level" 0 "$1" "$2" "$3" "$days" | sed -n '/^deploy: recorded/p;/^  ids:/p' || die "azure-key: could not record the ids (run again)"
  log "done — $project $env ($level) signs in to Azure as $1"
}

# devbox deploy github-key <project> <env> <base|change> [write] [renew]
# The project's repository, reached with a key of its own instead of a token: a GitHub
# "deploy key", which is for that one repository and nothing else. The private half is made
# on the box and stays there; this machine's gh sign-in (the operator's own) puts the
# public half on the repository, after asking. Read-only unless `write` (a deploy that
# pushes its records needs that). The project's line in the list must give the
# repository as git@github.com:<owner>/<name>.git.
deploy_github_key() {
  deploy_list_prime
  local project=${1:-} env=${2:-} level=${3:-} renew=0 write=0 a host url repo out pub title was ids id have answer
  local use="usage: $(basename "$0") deploy github-key <project> <env> <base|change> [write] [renew]"
  deploy_name_ok "$project" && deploy_name_ok "$env" || die "$use"
  level=$(deploy_login "$level") || die "$use"
  shift 3
  for a in "$@"; do case "$a" in renew) renew=1 ;; write) write=1 ;; *) die "$use" ;; esac; done
  deploy_list >/dev/null || die "invalid deploy list (see above)"
  url=$(awk -v p="$project" '$1 == "project" && ($2 "") == (p "") { print $3 }' "$(deploy_list_file)")
  case "$url" in
    git@github.com:*/*.git) repo=${url#git@github.com:}; repo=${repo%.git} ;;
    '') die "github-key: $project is not in the deploy list" ;;
    *) die "github-key: for a key, the list gives the repository as git@github.com:<owner>/<name>.git (it has: $url)" ;;
  esac
  title="devbox-deploy-$project-$env-$level"
  was="devbox-deploy-$project-$env-$( [ "$level" = base ] && echo read || echo full )"   # its name before the logins were renamed
  host=$(vaulthelper_host) || exit 1
  out=$({
    printf "set -eu\numask 077\nP='%s'; E='%s'; L='%s'; RENEW='%s'\n" "$project" "$env" "$level" "$renew"
    cat <<'EOF2'
[ -d /etc/devbox/deploy/cred ] || { echo 'devbox-deploy is not installed on this box -- run: devbox configure --admin' >&2; exit 1; }
d=/etc/devbox/deploy/key/$P/$E/$L
install -d -o root -g root -m 0700 /etc/devbox/deploy/key "/etc/devbox/deploy/key/$P" "/etc/devbox/deploy/key/$P/$E" "$d"
if [ ! -f "$d/github" ] || [ "$RENEW" = 1 ]; then
  rm -f "$d/github" "$d/github.pub"
  ssh-keygen -q -t ed25519 -N '' -C "devbox-deploy-$P-$E-$L" -f "$d/github" || { echo "deploy: could not make a key" >&2; exit 1; }
  echo "deploy: made a new repository key for $P $E ($L); the private half stays on this box, readable by root alone"
fi
chmod 0600 "$d"/github "$d"/github.pub
grep -q 'id_github' /var/lib/devbox-deploy/u/*/.ssh/config 2>/dev/null || echo "deploy: note -- this box's ssh settings for the deploy users are older than this key: run 'devbox configure --admin'"
echo "  public half (a deploy key for the repository; it is not a secret):"
cat "$d/github.pub"
EOF2
  } | box_root "$host") || die "github-key failed (see above)"
  printf '%s\n' "$out"
  pub=$(printf '%s\n' "$out" | grep '^ssh-ed25519 ' | tail -1 | awk '{ print $1 " " $2 }')
  [ -n "$pub" ] || die "github-key: the box did not print the public half"
  command -v gh >/dev/null 2>&1 || { warn "gh is not installed on this machine — add the public half above to $repo yourself (Settings, Deploy keys)"; return 0; }
  gh auth status >/dev/null 2>&1 || { echo "gh on this machine is not signed in. Sign in (gh auth login), then run this same command again — the key on the box is kept." >&2; exit 1; }
  ids=$(gh api "repos/$repo/keys" --paginate --jq '.[] | "\(.id)\t\(.read_only)\t\(.title)\t\(.key)"') || die "github-key: could not read $repo's deploy keys (does your gh sign-in administer it?)"
  have=$(printf '%s\n' "$ids" | awk -F'\t' -v k="$pub" -v ro="$( [ "$write" = 1 ] && echo false || echo true )" 'index($4, k) == 1 && $2 == ro { print $1 }' | head -1)
  if [ -n "$have" ]; then log "$repo already has this key ($( [ "$write" = 1 ] && echo "read and write" || echo "read-only" )) — done"; return 0; fi
  {
    echo "On GitHub, with your gh sign-in on this machine:"
    echo "  add deploy key '$title' to $repo: $( [ "$write" = 1 ] && echo "read and WRITE" || echo "read-only" ), for that one repository"
    printf '%s\n' "$ids" | awk -F'\t' -v t="$title" -v w="$was" '$3 == t || $3 == w { print "  and take away the key named " $3 " it has now" }'
    printf "Go on? Type yes: "
  } >&2
  [ -t 0 ] || die "github-key: changing the repository is confirmed at a terminal"
  answer=$(read_typed)
  [ "$answer" = yes ] || die "not done — the repository is as it was"
  printf '%s\n' "$ids" | awk -F'\t' -v t="$title" -v w="$was" '$3 == t || $3 == w { print $1 }' | while read -r id; do
    gh api -X DELETE "repos/$repo/keys/$id" >/dev/null && log "took away the earlier key"
  done
  gh api -X POST "repos/$repo/keys" -f title="$title" -f key="$pub" -F read_only="$( [ "$write" = 1 ] && echo false || echo true )" >/dev/null \
    || die "github-key: could not add the key (does your gh sign-in administer $repo, and does the organisation allow deploy keys?)"
  log "done — $project $env ($level) reaches $repo with its own key"
}

# devbox deploy ssh-key <project> <env> <base|change> [renew] [host=<server>[:port] ...]
# An SSH key for that project, env and level. Like azure-key: the private half is made on the
# box, as root, and stays there; what is printed is the public half, which goes into the
# server's authorized_keys. host= asks that server for its own key now and records it, so a
# run knows the server it reaches is the one seen today (compare the printed fingerprint
# with the server's, once).
deploy_ssh_key() {
  deploy_list_prime
  local project=${1:-} env=${2:-} level=${3:-} renew=0 hosts= a host
  local use="usage: $(basename "$0") deploy ssh-key <project> <env> <base|change> [renew] [host=<server>[:port] ...]"
  deploy_name_ok "$project" && deploy_name_ok "$env" || die "$use"
  level=$(deploy_login "$level") || die "$use"
  shift 3
  for a in "$@"; do
    case "$a" in
      renew) renew=1 ;;
      host=*) printf '%s' "${a#host=}" | grep -qE '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}(:[0-9]{1,5})?$' || die "ssh-key: bad server '${a#host=}' (a name or address, optionally :port)"
              hosts="$hosts ${a#host=}" ;;
      *) die "$use" ;;
    esac
  done
  host=$(vaulthelper_host) || exit 1
  {
    printf "set -eu
umask 077
P='%s'; E='%s'; L='%s'; RENEW='%s'; HOSTS='%s'
" "$project" "$env" "$level" "$renew" "${hosts# }"
    cat <<'EOF2'
[ -d /etc/devbox/deploy/cred ] || { echo 'devbox-deploy is not installed on this box -- run: devbox configure --admin' >&2; exit 1; }
d=/etc/devbox/deploy/key/$P/$E/$L
install -d -o root -g root -m 0700 /etc/devbox/deploy/key "/etc/devbox/deploy/key/$P" "/etc/devbox/deploy/key/$P/$E" "$d"
if [ ! -f "$d/ssh" ] || [ "$RENEW" = 1 ]; then
  rm -f "$d/ssh" "$d/ssh.pub"
  ssh-keygen -q -t ed25519 -N '' -C "devbox-deploy-$P-$E-$L" -f "$d/ssh" || { echo "deploy: could not make a key" >&2; exit 1; }
  echo "deploy: made a new SSH key for $P $E ($L); the private half stays on this box, readable by root alone"
  [ "$RENEW" != 1 ] || echo "deploy: the old key is gone -- put the new public half on the server before the next run"
fi
for h in $HOSTS; do
  name=${h%%:*}; port=22; case "$h" in *:*) port=${h##*:} ;; esac
  t=$(mktemp)
  ssh-keyscan -T 10 -p "$port" -t ed25519,ecdsa,rsa "$name" > "$t" 2>/dev/null || true
  [ -s "$t" ] || { rm -f "$t"; echo "deploy: $h did not answer with a key -- not recorded" >&2; exit 1; }
  touch "$d/known_hosts"
  ssh-keygen -q -R "$( [ "$port" = 22 ] && echo "$name" || echo "[$name]:$port" )" -f "$d/known_hosts" >/dev/null 2>&1 || true
  cat "$t" >> "$d/known_hosts"; rm -f "$t" "$d/known_hosts.old"
  echo "deploy: recorded the key(s) of $h"
done
chmod 0600 "$d"/*
echo "SSH key for $P $E ($L):"
if [ -s "$d/known_hosts" ]; then echo "  servers it knows (compare each fingerprint with the server's own, once):"; ssh-keygen -l -f "$d/known_hosts" | awk '{ print "    " $3 "  " $2 "  " $NF }'
else echo "  servers it knows: none yet (host=<server>)"; fi
echo "  public half (add this line to the server's authorized_keys; it is not a secret):"
cat "$d/ssh.pub"
EOF2
  } | box_root "$host" || die "ssh-key failed (see above)"
}

# devbox deploy setup <project> <env> [prune] — everything one project and env needs beyond the
# list itself, from the list's `github`, `azure` and `settings` lines: the repository key,
# the Azure sign-in of each level, and the settings files. Each part asks before it changes
# anything outside the box, and each is safe to run again. It installs the list on the box
# first when the box's is older. `prune` also takes away what the list no longer names:
# Azure rights, and, for a login the list gives no settings, every link in its repo/ and
# the settings files the box holds for it.
# Setup signs in to Azure when the list has `azure` lines to apply and az is not signed
# in, and ends that sign-in when it ends or is interrupted (a terminal that is killed
# outright can leave its folder behind in the temporary files). A sign-in that was there
# already is used and left as it was found.
_DEPLOY_AZ_HERE=0
deploy_az_begin() { # project env
  local sub
  deploy_ask azure 2>/dev/null | awk -F'\t' -v p="$1" -v e="$2" '($1 "") == (p "") && ($2 "") == (e "") { f = 1 } END { exit !f }' || return 0
  command -v az >/dev/null 2>&1 || return 0
  if az account get-access-token --query expiresOn -o tsv >/dev/null 2>&1; then
    log "az is signed in on this machine already: setup leaves it signed in"
    return 0
  fi
  [ -t 0 ] && [ -t 2 ] || return 0   # no terminal to sign in at: the Azure step says what to do
  log "— signing in to Azure for this setup (az login); it is signed out when setup ends"
  # A sign-in of setup's own, in a folder of its own: az's usual folder (a sign-in there
  # that only looked absent, say) is never touched, and removing the folder ends this one.
  _DEPLOY_AZ_DIR=$(mktemp -d) || die "setup: could not make a folder for the Azure sign-in"
  _DEPLOY_AZ_WAS=${AZURE_CONFIG_DIR-}
  export AZURE_CONFIG_DIR="$_DEPLOY_AZ_DIR"
  _DEPLOY_AZ_HERE=1   # before the sign-in: one that is stopped half-way is ended too
  trap 'deploy_az_end; exit 130' INT TERM HUP
  # No list of subscriptions to pick from: the list's own lines say which one is meant.
  # (And no focus codes from the terminal in az's prompts, after the trip to the browser.)
  [ ! -t 2 ] || printf '\033[?1004l' >&2
  AZURE_CORE_LOGIN_EXPERIENCE_V2=off az login --output none || { deploy_az_end; die "setup: the Azure sign-in did not go through"; }
  sub=$(deploy_ask azure 2>/dev/null \
        | awk -F'\t' -v p="$1" -v e="$2" '($1 "") == (p "") && ($2 "") == (e "") && !d { split($5, a, "/"); print a[3]; d = 1 }')
  [ -z "$sub" ] || az account set --subscription "$sub" >/dev/null 2>&1 \
    || warn "this sign-in does not see subscription $sub (the Azure step will say more)"
}
deploy_az_end() {
  [ "$_DEPLOY_AZ_HERE" = 1 ] || return 0
  _DEPLOY_AZ_HERE=0
  trap - INT TERM HUP
  az logout >/dev/null 2>&1 || true
  case "${_DEPLOY_AZ_DIR:-}" in ?*) rm -rf "$_DEPLOY_AZ_DIR" ;; esac
  if [ -n "${_DEPLOY_AZ_WAS:-}" ]; then export AZURE_CONFIG_DIR="$_DEPLOY_AZ_WAS"; else unset AZURE_CONFIG_DIR; fi
  log "signed out of Azure (the sign-in setup made for itself is removed)"
}

deploy_setup() {
  local rc=0
  deploy_name_ok "${1:-}" && deploy_name_ok "${2:-}" || die "usage: $(basename "$0") deploy setup <project> <env> [prune]"
  deploy_list >/dev/null || die "invalid deploy list (see above)"
  deploy_az_begin "$1" "$2"
  # Not `( ... ) || rc=$?`: inside such a list bash would stop honouring errexit.
  set +e; ( set -e; deploy_setup_run "$@" ); rc=$?; set -e
  deploy_az_end
  return "$rc"
}

# deploy_keep_lines <master> <NAME,NAME...> — one line `NAME=value` for each of those
# names, from the master's last line that sets it, and nothing else of the master: no
# comment (one after the value is dropped), no other setting, nothing more a line holds.
# A kept value is one word of plain characters: bare (no blank, quote or shell sign), or
# whole in "..." or '...'. It prints nothing and fails, saying where by line number and
# never by content, when: a name is set nowhere; a kept line holds more than its one
# value, or a character that is not plain text; any line of the master is something other
# than a blank, a comment or [export ]NAME=value; any value, kept or not, runs past its
# line (an open quote, bracket or `, or a \ at the end), since a line inside one could
# pass for a setting; or a line ends in a bare carriage return.
deploy_keep_lines() {
  [ -f "$1" ] && [ -r "$1" ] || { echo "setup: cannot read $1" >&2; return 1; }
  if ! LC_ALL=C tr -d '\000' < "$1" | cmp -s - "$1"; then
    echo "setup: $1 holds a NUL byte: keep= takes a master of plain lines alone" >&2; return 1
  fi
  LC_ALL=C awk -v keep="$2" -v file="$1" -v sq="'" '
    function scan(v,    i, c, n, st, depth, prev) {   # -> 1 when the value runs past its line
      n = length(v); st = ""; depth = 0; prev = "x"
      for (i = 1; i <= n; i++) {
        c = substr(v, i, 1)
        if (st == "") {
          if (c == "\\") { if (i == n) return 1; i++; prev = "x"; continue }
          if (c == "\"") st = "d"
          else if (c == sq) st = "s"
          else if (c == "`") st = "b"
          else if (c == "#" && (prev == " " || prev == "\t")) break
          else if (c == "(") depth++
          else if (c == ")" && depth > 0) depth--
        } else if (st == "d") {
          if (c == "\\") { if (i == n) return 1; i++ }
          else if (c == "\"") st = ""
        } else if (st == "b") { if (c == "`") st = "" }
        else if (c == sq) st = ""
        prev = c
      }
      return (st != "" || depth > 0)
    }
    function word(v,    i, c, n, q, rest) {            # -> the one value of a kept line into W, or 0
      n = length(v); q = substr(v, 1, 1); W = ""
      if (q == "\"" || q == sq) {
        for (i = 2; i <= n; i++) { c = substr(v, i, 1); if (c == q) break; if (q == "\"" && c == "\\") return 0 }
        if (i > n) return 0
      } else {
        for (i = 1; i <= n; i++) { c = substr(v, i, 1); if (index(" \t;&|<>()$`\\\"" sq, c)) break }
        i--
      }
      W = substr(v, 1, i); rest = substr(v, i + 1)
      if (W ~ /[^ -~]/) return 0
      if (rest ~ /^[ \t]*$/ || rest ~ /^[ \t]+#/) return 1
      return 0
    }
    function at(list, nr) { return list (list == "" ? "" : ", ") nr }
    BEGIN { n = split(keep, k, ","); for (i = 1; i <= n; i++) want[k[i]] = 1 }
    {
      t = $0; sub(/\r$/, "", t)
      if (index(t, "\r")) { cr = at(cr, NR); next }
      if (t ~ /^[ \t]*(#|$)/) next
      ex = (t ~ /^[ \t]*export[ \t]+/) ? "export " : ""
      sub(/^[ \t]*(export[ \t]+)?/, "", t)
      if (!match(t, /^[A-Za-z_][A-Za-z0-9_]*=/)) { odd = at(odd, NR); next }
      name = substr(t, 1, RLENGTH - 1); v = substr(t, RLENGTH + 1)
      if (index(v, "$(") || index(v, "`") || index(v, "${") || index(v, "$[") || index(v, "$" sq)) { odd = at(odd, NR); next }   # a command inside a value: not a plain line
      if (scan(v)) { long = at(long, NR); next }
      if (!(name in want)) next
      if (!word(v)) { more = at(more, NR); badname[name] = 1; delete out[name]; next }
      out[name] = ex name "=" W; delete badname[name]
    }
    END {
      for (i = 1; i <= n; i++) if (!(k[i] in out) && !(k[i] in badname)) miss = miss " " k[i]
      whole = (cr != "" || odd != "" || long != "")
      if (cr != "")   print "setup: " file ": a bare carriage return on line " cr ": keep= cannot tell the lines apart" > "/dev/stderr"
      if (odd != "")  print "setup: " file ": line " odd " is not a blank, a comment or a plain NAME=value (no command or shell expansion on it): keep= takes a master of those alone" > "/dev/stderr"
      if (long != "") print "setup: " file ": a value runs past line " long ": keep= needs every value of the master on one line" > "/dev/stderr"
      if (more != "") print "setup: " file ": line " more " holds more than one plain value: write it NAME=value, or NAME=\"a value\", in plain characters" > "/dev/stderr"
      if (miss != "" && !whole) print "setup: " file " sets none of:" miss "   (named by keep= in the deploy list)" > "/dev/stderr"
      if (whole || more != "" || miss != "") exit 1
      for (i = 1; i <= n; i++) print out[k[i]]
    }' "$1"
}

# deploy_listed <project> <env> — stops unless the list names this project and env, letter
# for letter: a slip in a name (or in its capitals, on a disk that does not tell them
# apart) must not reach another's folders here or on the box.
deploy_listed() {
  deploy_ask users | awk -v p="$1" -v e="$2" '($2 "") == (p "") && ($3 "") == (e "") { f = 1 } END { exit !f }' \
    || die "the deploy list has no env '$2' for a project '$1' (names are matched exactly). To take away what was delivered for one the list no longer has: put its env line back, run 'deploy setup $1 $2 prune', then take the line out again"
}

# deploy_settings_rows <project> <env> — the list's settings lines for it, tab-separated:
# settings, project, env, level, path, master[, names kept]. Fails when the list cannot
# be read: a list that does not pass is never taken for one with no settings lines.
deploy_settings_rows() {
  local all
  all=$(deploy_ask extras) || return 1
  deploy_ask check-list >/dev/null || return 1
  printf '%s\n' "$all" | awk -F'\t' -v p="$1" -v e="$2" '$1 == "settings" && ($2 "") == (p "") && ($3 "") == (e "")'
}
# Where setup records the links it made in a login's repo/ (one path a line): what it
# may take away again when the list gives that login no settings any more. (While the
# list does give it some, its repo/ is setup's: made anew whole, other links removed.)
deploy_settings_made() { printf '%s' "$(deploy_cred_root)/.made/$1/$2/$3"; }

# deploy_settings_check <project> <env> — every master the list names is there, every
# keep= can be met, and no repo/ that setup will make anew holds a file put there by
# hand, for both logins: asked before anything is changed, so that a wrong name leaves
# the box, GitHub and Azure as they were.
deploy_settings_check() {
  local rows l path master keep dir
  rows=$(deploy_settings_rows "$1" "$2") || die "invalid deploy list (see above)"
  [ -n "$rows" ] || return 0
  secrets_need_open
  while IFS=$'\t' read -r _ _ _ l path master keep; do
    dir="$(deploy_cred_root)/$1/$2/$l"
    [ ! -d "$dir/repo" ] || [ -z "$(find "$dir/repo" -type f -print -quit)" ] \
      || die "setup: $dir/repo holds real files, not links setup made — move them to the secrets folder and name them in 'settings' lines, or remove them. Nothing was changed"
    [ -f "$DEVBOX_HOME/$master" ] || die "setup: no such file $DEVBOX_HOME/$master (named by a settings line). Nothing was changed"
    [ -z "$keep" ] || deploy_keep_lines "$DEVBOX_HOME/$master" "$keep" >/dev/null \
      || die "nothing was changed: the login delivered before, if any, is still what the box hands a run of $1 $2"
  done <<EOF2
$rows
EOF2
}

# deploy_settings_place <project> <env> <level> — that login's repo/ brought in line with
# the list, into SETTINGS_ARE:
#   made  the list gives it settings files: repo/ is made anew, a link to the master for a
#         whole file and, for a line with keep=, a link to a copy of the named settings
#         alone. The copies are made each time and kept beside the login folders
#         (<login folders>/.kept: inside the secrets folder unless DEPLOY_CRED_DIR points
#         elsewhere), never in one.
#   gone  the list gives it none now, and setup made some before: those links and copies
#         are taken away. The record of them stays until the box has dropped them too.
#   none  the list gives it none and setup made none: nothing is touched (a repo/ made by
#         hand is its maker's).
# Every step that fails stops the command: nothing is delivered from a folder half made.
deploy_settings_place() {
  local project=$1 env=$2 level=$3 rows dir kept made l path master keep
  rows=$(deploy_settings_rows "$project" "$env") || die "invalid deploy list (see above)"
  rows=$(printf '%s\n' "$rows" | awk -F'\t' -v l="$level" '($4 "") == (l "")')
  dir="$(deploy_cred_root)/$project/$env/$level"
  kept="$(deploy_cred_root)/.kept/$project/$env/$level"
  made=$(deploy_settings_made "$project" "$env" "$level")
  SETTINGS_ARE=none
  if [ -z "$rows" ]; then
    if [ ! -f "$made" ]; then
      # Links nobody recorded: put there by hand, or by a setup older than the record. They
      # are still delivered, as they are, whole file and all: say so, since the list no
      # longer accounts for them.
      if [ -d "$dir/repo" ] && [ -n "$(find "$dir/repo" -type l -print -quit)" ]; then
        warn "$dir/repo holds links the deploy list does not name: they are still what the box is handed for that login, whole files included. If the list was meant to replace them, take them away here and on the box with: $(basename "$0") deploy setup $project $env prune"
      fi
      return 0
    fi
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      if [ -L "$dir/repo/$path" ]; then rm -f "$dir/repo/$path" || die "setup: could not remove $dir/repo/$path"; fi
    done < "$made"
    if [ -d "$dir/repo" ]; then find "$dir/repo" -depth -type d -empty -delete || die "setup: could not tidy $dir/repo"; fi
    rm -rf "$kept" || die "setup: could not remove $kept"
    SETTINGS_ARE=gone
    return 0
  fi
  secrets_need_open
  if [ -d "$dir/repo" ]; then
    [ -z "$(find "$dir/repo" -type f -print -quit)" ] \
      || die "setup: $dir/repo holds real files, not links setup made — move them to the secrets folder and name them in 'settings' lines, or remove them"
    find "$dir/repo" -type l -delete || die "setup: could not clear $dir/repo"
    find "$dir/repo" -depth -type d -empty -delete || die "setup: could not clear $dir/repo"
  fi
  rm -rf "$kept" || die "setup: could not remove $kept"
  ( umask 077; mkdir -p "$(dirname "$made")" ) || die "setup: could not make $(dirname "$made")"
  : > "$made" || die "setup: could not write $made"
  while IFS=$'\t' read -r _ _ _ l path master keep; do
    [ -f "$DEVBOX_HOME/$master" ] || die "setup: no such file $DEVBOX_HOME/$master (named by a settings line)"
    mkdir -p "$dir/repo/$(dirname "$path")" || die "setup: could not make the folder of $dir/repo/$path"
    if [ -n "$keep" ]; then
      ( umask 077; mkdir -p "$kept/$(dirname "$path")" && deploy_keep_lines "$DEVBOX_HOME/$master" "$keep" > "$kept/$path" ) \
        || { rm -rf "$kept"; find "$dir/repo" -type l -delete; die "setup: nothing delivered for $project $env ($level): what the box had before is still what it hands a run"; }
      printf '%s\n' "$path" >> "$made" || die "setup: could not write $made"
      ln -s "$kept/$path" "$dir/repo/$path" || die "setup: could not make the link $dir/repo/$path"
      log "  $path: $(printf '%s' "$keep" | tr ',' ' ' | wc -w | tr -d ' ') setting(s) of $master, and nothing else of it"
    else
      printf '%s\n' "$path" >> "$made" || die "setup: could not write $made"
      ln -s "$DEVBOX_HOME/$master" "$dir/repo/$path" || die "setup: could not make the link $dir/repo/$path"
    fi
  done <<EOF2
$rows
EOF2
  SETTINGS_ARE=made
}

# deploy_settings_drop <project> <env> <level> — take from the box the settings files
# delivered for a login the list gives none any more.
deploy_settings_drop() {
  local host
  host=$(vaulthelper_host) || exit 1
  log "— $1 $2 ($3): the list gives this login no settings files now: taking the delivered ones off $host"
  printf "set -eu\nd='/etc/devbox/deploy/cred/%s/%s/%s'\nrm -rf \"\$d/repo\"\nrmdir \"\$d\" 2>/dev/null || true\necho \"deploy: removed the settings files of the '%s' login of %s %s\"\n" "$1" "$2" "$3" "$3" "$1" "$2" \
    | box_root "$host" || die "could not remove them (see above): run this again"
}

deploy_setup_run() {
  deploy_list_prime
  local project=${1:-} env=${2:-} prune=${3:-} rows level mode did=0 l host dir made links
  deploy_name_ok "$project" && deploy_name_ok "$env" && { [ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$prune" = prune ]; }; } \
    || die "usage: $(basename "$0") deploy setup <project> <env> [prune]"
  deploy_list >/dev/null || die "invalid deploy list (see above)"
  # The list names this project and env, letter for letter: a slip in the name (or in its
  # capitals, on a disk that does not tell them apart) must not reach another's folders.
  deploy_listed "$project" "$env"
  deploy_cred_renamed "$project" "$env"
  deploy_settings_check "$project" "$env"
  if [ "$prune" = prune ]; then
    # Both logins are looked at before anything is written for either: a refusal for one
    # must not leave a record behind for the other.
    for level in base change; do
      dir="$(deploy_cred_root)/$project/$env/$level"
      for l in "$(deploy_cred_root)/$project" "$(deploy_cred_root)/$project/$env" "$dir" "$dir/repo"; do
        [ ! -L "$l" ] || die "setup: $l is itself a link: prune does not follow it. Make it a folder, or remove it. Nothing was changed"
      done
      [ ! -d "$dir/repo" ] || [ -z "$(find "$dir/repo" -name '*
*' -print -quit)" ] || die "setup: $dir/repo holds a name with a line break in it: remove it by hand. Nothing was changed"
    done
  fi
  # The box first, when what it has is not what this machine would send now (a changed list).
  host=$(vaulthelper_host) || exit 1
  if admin_stale "$host"; then
    log "— the box's root-owned part is older than this machine's (the list changed?): installing it"
    admin_configure "$host"
  fi
  deploy_cred_renamed "$project" "$env"
  rows=$(deploy_ask extras | awk -F'\t' -v p="$project" -v e="$env" '($2 "") == (p "") && ($3 "") == (e "")') || die "invalid deploy list"
  # Settings files setup delivered before, for a login the list gives none now, are still
  # to be taken off the box: that is work even when the list has no line left for it.
  # With prune, links in a login's repo/ that the list does not account for (put there by
  # hand, or by a setup older than the record) are taken for setup's to remove: recorded
  # here, so that the steps below take them away and off the box, and try again if that fails.
  if [ "$prune" = prune ]; then
    for level in base change; do
      dir="$(deploy_cred_root)/$project/$env/$level"; made=$(deploy_settings_made "$project" "$env" "$level")
      [ -z "$(printf '%s\n' "$rows" | awk -F'\t' -v l="$level" '$1 == "settings" && ($4 "") == (l "")')" ] || continue
      links=""
      if [ -d "$dir/repo" ]; then
        links=$(cd "$dir/repo" && find . -type l | sed 's#^\./##') || die "setup: could not read $dir/repo"
      fi
      [ -n "$links" ] || [ -f "$made" ] || continue
      # The record as it was, and every link there now: written whole or not at all.
      ( umask 077; mkdir -p "$(dirname "$made")" ) || die "setup: could not make $(dirname "$made")"
      { if [ -f "$made" ]; then cat "$made" || exit 1; fi; printf '%s\n' "$links"; } | { grep . || true; } | sort -u > "$made.new" \
        && mv "$made.new" "$made" || die "setup: could not write $made"
      log "— prune: $project $env ($level) is given no settings by the list: its $(grep -c . "$made" || true) link(s) go, here and on the box"
    done
  fi
  if [ -z "$rows" ] && [ "$prune" != prune ] && [ ! -f "$(deploy_settings_made "$project" "$env" base)" ] && [ ! -f "$(deploy_settings_made "$project" "$env" change)" ]; then
    # Nothing to do, but links an older setup left are still pointed out before it says so.
    deploy_settings_place "$project" "$env" base; deploy_settings_place "$project" "$env" change
    die "setup: the deploy list has no github, azure or settings lines for $project $env"
  fi
  for l in $(printf '%s\n' "$rows" | awk -F'\t' '$1 == "github" { print $4 ":" $5 }'); do
    level=${l%%:*}; mode=${l##*:}
    log "— the repository key ($level, $mode)"
    ( if [ "$mode" = write ]; then deploy_github_key "$project" "$env" "$level" write; else deploy_github_key "$project" "$env" "$level"; fi ) || die "setup stopped at the repository key"
    did=1
  done
  for level in $(printf '%s\n' "$rows" | awk -F'\t' '$1 == "azure" { print $4 }' | sort -u); do
    log "— the Azure sign-in ($level)"
    ( deploy_azure_key "$project" "$env" "$level" $prune ) || die "setup stopped at the Azure sign-in"
    did=1
  done
  for level in base change; do
    if [ -n "$(printf '%s\n' "$rows" | awk -F'\t' -v l="$level" '$1 == "settings" && ($4 "") == (l "")')" ]; then
      log "— the settings files ($level)"
      deploy_credential "$project" "$env" "$level"   # makes repo/ anew from the list first
      did=1
    elif [ -f "$(deploy_settings_made "$project" "$env" "$level")" ]; then
      # Its last settings line is gone from the list: what was delivered for it goes too.
      deploy_credential "$project" "$env" "$level"
      did=1
    elif [ "$prune" = prune ]; then
      # No settings for it in the list, and none on this machine: the box is still told, since
      # what an earlier delivery left there has no trace here. Safe to repeat.
      # (A repo/ of real files put there by hand is sent again with the rest: never dropped.)
      dir="$(deploy_cred_root)/$project/$env/$level"
      if [ -f "$dir/env" ] || [ -d "$dir/home" ] || [ -d "$dir/repo" ]; then deploy_credential "$project" "$env" "$level"
      else deploy_settings_drop "$project" "$env" "$level"; fi
      did=1
    else
      deploy_settings_place "$project" "$env" "$level"   # nothing to make: it points out links the list does not name
    fi
  done
  [ "$did" = 1 ] && log "setup of $project $env is done — try a read action: $(basename "$0") deploy $project $env <action>"
}

# devbox deploy allow | revoke | allowed | list | log | output | credential | <project> <env> <action> [name=value...]
cmd_deploy() {
  load_conf
  local sub=${1:-} host a
  case "$sub" in
    ''|-*|help) die "usage: $(basename "$0") deploy <project> <env> <action> [name=value ...] | allow <project> <env> [commit | action] [time] | revoke [project [env]] | allowed | list | log [lines] | output [run] | stop [run] | credential <project> <env> <base|change> | azure-key <project> <env> <base|change> [renew] [app=<id> tenant=<id> [subscription=<id>]] | ssh-key <project> <env> <base|change> [renew] [host=<server>[:port] ...]" ;;
    allow)      shift; secrets_need_open; deploy_allow "$@"; return ;;
    # Closing and showing slips go the way they are made, by the vault admin key: asked
    # through the login user, the answer would be whatever that user's shell chose to say.
    revoke|allowed)
      shift; for a in "$@"; do deploy_name_ok "$a" || die "usage: $(basename "$0") deploy revoke [project [env]] | allowed"; done
      [ "$sub" = revoke ] && [ $# -le 2 ] || [ $# -eq 0 ] || die "usage: $(basename "$0") deploy revoke [project [env]] | allowed"
      host=$(vaulthelper_host) || exit 1
      vault_admin_begin "$host"
      vault_admin "$host" "deploy-$sub" "$@" </dev/null || die "$sub failed (see above)"
      return ;;
    credential) shift; secrets_need_open; deploy_credential "$@"; return ;;
    azure-key)  shift; secrets_need_open; deploy_azure_key "$@"; return ;;
    ssh-key)    shift; secrets_need_open; deploy_ssh_key "$@"; return ;;
    github-key) shift; secrets_need_open; deploy_github_key "$@"; return ;;
    setup)      shift; secrets_need_open; deploy_setup "$@"; return ;;
    log)        shift; vault_log "$@"; return ;;
  esac
  # What the box takes for a value (its VALUE), and nothing a shell on the way would act
  # on. A value may hold spaces ("name=Example Company"), so each argument goes over
  # quoted as one word.
  local sent=""
  for a in "$@"; do
    case "$a" in -*|*[!A-Za-z0-9._/@+:=,_\ -]*|*"  "*|" "*|*" ") die "deploy: bad argument '$a'" ;; esac
    sent="$sent $(printf '%q' "$a")"
  done
  host=$(vaulthelper_host) || exit 1
  ssh_box "$host" "sudo -n /usr/local/sbin/devbox-deploy$sent" </dev/null
}
