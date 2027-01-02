# lockout.sh — `devbox admin lockout`: the final step, started by the operator. Spec A13.
# Sourced by the `devbox` entrypoint after deploycmd.sh.
#
# Everything before this puts the pieces out of the login user's reach *on paper*: while
# that user has passwordless sudo or the docker group it is root and can read all of it.
# This step takes those away. It:
#
#   - removes the login user from the groups that amount to root (sudo, docker, lxd, adm,
#     disk) and removes its "sudo anything" rule. The rules for devbox-vault and
#     devbox-deploy stay;
#   - removes the linked secret files and the getter that fed them;
#   - moves the old copies of the vault (data, tokens) out of the login user's home into a
#     root-only folder — moved, not deleted;
#   - turns off SSH agent forwarding for the login user (unless told to keep it);
#   - ends the login user's running sessions, because a running process keeps the groups
#     it started with.
#
# It REFUSES to start, changing nothing, until: the admin's keys and the console recovery
# are proven (devbox admin check); the vault is locked and its helper installed; nothing
# that root runs is a file the login user can edit; the box can reach its repository
# without the operator's forwarded agent (or --keep-agent-forwarding); and the operator
# confirms two things it cannot see for itself — every project deploys through the locked
# deploy command (--deploys-confirmed), and tests run without the docker group
# (--tests-without-docker).
#
# After the change it CHECKS that the login user is really locked out. If any check
# fails it undoes everything itself. `--undo` is the way back at any later time, and
# `--check` runs the checks alone. All of it goes in as the admin user (a touch of the
# security key): never through the login user's own sudo.

lockout_enabled() { admin_enabled && vaultlock_enabled; }

# Part of `configure --admin`: root's PATH must hold nothing the login user can swap. The
# ori installer links /usr/local/bin/ori into the login user's home; the login user finds
# ori in ~/.local/bin without it, so the link goes.
lockout_hygiene_script() {
  printf "LOGIN='%s'\n" "$DEVBOX_USER"
  cat <<'EOF2'
set -eu
h=$(getent passwd "$LOGIN" | cut -d: -f6)
for d in /usr/local/bin /usr/local/sbin; do
  find "$d" -maxdepth 1 -type l -lname "$h/*" 2>/dev/null | while read -r l; do
    rm -f "$l"; echo "admin: removed $l (it pointed into $LOGIN's home; root must not run files $LOGIN can edit)"
  done
done
EOF2
}

# lockout_script apply|check|undo — the root script. Flags come in as 0/1.
lockout_script() {
  printf "MODE='%s'\nLOGIN='%s'\nADMIN='%s'\nREPO_URL='%s'\n" "$1" "$DEVBOX_USER" "$ADMIN_USER" "$REPO_URL"
  printf "DEPLOYS_OK='%s'\nDOCKER_OK='%s'\nKEEP_FWD='%s'\n" "${LOCKOUT_DEPLOYS:-0}" "${LOCKOUT_DOCKER:-0}" "${LOCKOUT_KEEP_FWD:-0}"
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "lockout: this must run as root" >&2; exit 1; }
umask 077
MARK=/etc/devbox/locked-out
HOMEDIR=$(getent passwd "$LOGIN" | cut -d: -f6)
ROOTGROUPS="sudo docker lxd adm disk"
FWDCONF=/etc/ssh/sshd_config.d/97-devbox-login-noforward.conf
# Never with this script's own input: what the login user runs could read the rest of it away.
as_login() { runuser -u "$LOGIN" -- "$@" </dev/null; }

# Files that root (or the admin) runs or obeys, which the login user could edit.
editable_by_login() {
  local d f user exe
  for d in /etc/systemd/system /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly \
           /var/spool/cron /etc/sudoers.d /etc/devbox /etc/ssh /etc/profile.d /usr/local/sbin /usr/local/bin \
           /usr/local/lib/devbox /root; do
    [ -e "$d" ] || continue
    # (The login user's own crontab is its own: cron runs it as that user, not as root.)
    find "$d" -maxdepth 2 ! -type l ! -path "/var/spool/cron/crontabs/$LOGIN" \( -user "$LOGIN" -o -perm -0002 \) 2>/dev/null
    find "$d" -maxdepth 2 -type l \( -lname "$HOMEDIR/*" -o -lname '/tmp/*' -o -lname '/dev/shm/*' \) 2>/dev/null
  done
  for f in /etc/sudoers /etc/crontab /etc/ld.so.preload /etc/environment /etc/passwd /etc/shadow /etc/group; do
    [ -e "$f" ] && as_login test -w "$f" && echo "$f"
  done
  # A system service that runs as root from a path the login user can write to.
  for f in /etc/systemd/system/*.service; do
    [ -f "$f" ] || continue
    user=$(sed -n 's/^User=//p' "$f" | tail -1)
    [ -z "$user" ] || [ "$user" = root ] || continue
    sed -n 's/^Exec[A-Za-z]*=[-@+!:]*//p' "$f" | awk '{print $1}' | while read -r exe; do
      case "$exe" in /*) ;; *) continue ;; esac
      if as_login test -w "$exe" 2>/dev/null || as_login test -w "$(dirname "$exe")" 2>/dev/null; then echo "$exe (run as root by $(basename "$f"))"; fi
    done
  done
  return 0
}

bad=0
ok()   { echo "  ok    $1"; }
no()   { echo "  FAIL  $1"; bad=$((bad+1)); }
check() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else no "$1"; fi; }

# ---- the checks that the login user is locked out ------------------------------
verify() {
  bad=0
  local g rules f
  for g in $ROOTGROUPS; do
    check "$LOGIN is not in group $g" '! id -nG "$LOGIN" | tr " " "\n" | grep -qx "$g"'
  done
  rules=$(sudo -l -U "$LOGIN" 2>/dev/null | sed -n 's/^ *(\(.*\)$/(\1/p' \
          | grep -vx '(root) NOPASSWD: /usr/local/sbin/devbox-vault' \
          | grep -vx '(root) NOPASSWD: /usr/local/sbin/devbox-deploy' \
          | grep -vx '(root) NOPASSWD: /usr/local/sbin/devbox-ops' \
          | grep -vx '(root) NOPASSWD: /usr/local/sbin/devbox-deploy, /usr/local/sbin/devbox-ops' || true)
  if [ -z "$rules" ]; then ok "$LOGIN's only sudo rules are devbox-vault and devbox-deploy (also named devbox-ops)"; else no "$LOGIN has other sudo rules: $(echo $rules)"; fi
  # devbox-ops is allowed by name: it has to be that program and no other.
  if [ -e /usr/local/sbin/devbox-ops ] || [ -L /usr/local/sbin/devbox-ops ]; then
    check "devbox-ops is devbox-deploy itself" '[ "$(readlink -f /usr/local/sbin/devbox-ops)" = /usr/local/sbin/devbox-deploy ] && [ "$(stat -c %U /usr/local/sbin/devbox-ops)" = root ]'
  fi
  check "$LOGIN cannot become root with sudo"          '! as_login sudo -n true'
  check "$LOGIN cannot use the system docker daemon"   '! command -v docker || ! as_login env -u DOCKER_HOST docker -H unix:///var/run/docker.sock ps'
  for f in /var/lib/devbox-vaultop/app-token /var/lib/devbox-bao/data /var/log/devbox-bao/audit.log \
           /etc/devbox/push/credential.json /var/lib/devbox-vault /var/backups/devbox-bao /var/backups/devbox-lockout /run/devbox-vault/allow /etc/shadow \
           /etc/devbox/deploy/cred /etc/devbox/deploy/key /run/devbox-deploy/allow /run/devbox-deploy/env /run/devbox-deploy/lock; do
    [ -e "$f" ] || continue
    check "$LOGIN cannot read $f" '! as_login test -r "$f"'
  done
  check "$LOGIN cannot reach the vault's socket"        '! as_login curl -s --max-time 3 --unix-socket /run/devbox-bao/bao.sock http://bao/v1/sys/seal-status'
  check "nothing listens on the old vault port"         '! ss -ltn | grep -q ":8200 "'
  for f in /usr/local/sbin/devbox-vault /usr/local/sbin/devbox-vault-admin \
           /usr/local/sbin/devbox-deploy /etc/devbox/deploy/list /etc/devbox/vault-rules /etc/devbox /etc/sudoers.d /etc/ssh/authorized_keys.d \
           /var/log/devbox-vault/actions.log; do
    [ -e "$f" ] || continue
    check "$LOGIN cannot change $f" '! as_login test -w "$f"'
  done
  if [ -d /var/lib/devbox-deploy/u ]; then
    check "$LOGIN can read no deploy user's files" \
      'for d in /var/lib/devbox-deploy/u/*/work /var/lib/devbox-deploy/u/*/run/*; do [ -e "$d" ] || continue; ! as_login test -r "$d" || exit 1; done'
    check "every deploy user's home is root's, and no deploy user can change the deploy command" \
      'for d in /var/lib/devbox-deploy/u/*; do [ -d "$d" ] && [ ! -L "$d" ] && [ "$(stat -c %U "$d")" = root ] && [ "$(stat -c %U "$d/run")" = root ] || exit 1; done; [ "$(stat -c %U:%a /usr/local/sbin)" = root:755 ] && [ "$(stat -c %U /etc/devbox/deploy/cred)" = root ]'
  fi
  f=$(editable_by_login | sort -u)
  if [ -z "$f" ]; then ok "nothing that root runs is a file $LOGIN can edit"; else no "root runs or obeys files $LOGIN can edit:"; printf '%s\n' "$f" | sed 's/^/          /'; fi
  check "the linked secret files are gone"              '[ ! -e /dev/shm/devbox-secrets ] && [ ! -e /etc/sudoers.d/91-devbox-secrets-get ]'
  check "no old vault copies in $LOGIN's home"          '[ ! -e "$HOMEDIR/.bao-token" ] && [ ! -e "$HOMEDIR/.config/devbox/vault.env" ] && [ ! -e "$HOMEDIR/.config/devbox/seal-token" ] && [ ! -e "$HOMEDIR/.config/devbox/openbao-data" ]'
  if [ "$KEEP_FWD" = 1 ] && [ ! -f "$FWDCONF" ]; then
    echo "  note  SSH agent forwarding is still on for $LOGIN (you chose to keep it): a session there can use the keys in your laptop's agent while you are connected"
  else
    check "SSH agent forwarding is off for $LOGIN"      'sshd -T -C "user=$LOGIN,host=localhost,addr=127.0.0.1" | grep -qx "allowagentforwarding no"'
  fi
  check "$ADMIN still has sudo"                         'sudo -l -U "$ADMIN" | grep -q "NOPASSWD: ALL"'
  check "$ADMIN's key file is in place"                 '[ -s "/etc/ssh/authorized_keys.d/$ADMIN" ]'
  check "$LOGIN can still use devbox-vault"             'as_login /usr/local/sbin/devbox-vault status'
  [ "$bad" -eq 0 ]
}

# ---- the way back ----------------------------------------------------------------
undo() {
  local B g f dest
  B=$(cat "$MARK" 2>/dev/null || true)
  case "$B" in /var/backups/devbox-lockout/*) ;; *) echo "lockout: this box is not locked out -- nothing to undo" >&2; return 1 ;; esac
  [ -d "$B" ] || { echo "lockout: the record of what was changed ($B) is missing" >&2; return 1; }
  if [ -f "$B/groups-removed" ]; then
    while read -r g; do [ -z "$g" ] || usermod -aG "$g" "$LOGIN"; done < "$B/groups-removed"
  fi
  if [ -d "$B/sudoers.d" ]; then
    for f in "$B"/sudoers.d/*; do
      [ -f "$f" ] || continue
      visudo -cf "$f" >/dev/null && install -o root -g root -m 0440 "$f" "/etc/sudoers.d/$(basename "$f")"
    done
  fi
  [ ! -f "$B/secrets.allow" ] || install -o root -g root -m 0644 "$B/secrets.allow" /etc/devbox/secrets.allow
  if [ -f "$B/moved" ]; then
    while IFS='	' read -r f dest; do
      [ -e "$B/old-vault/$f" ] && [ ! -e "$dest" ] && mv "$B/old-vault/$f" "$dest"
    done < "$B/moved"
  fi
  if [ -f "$FWDCONF" ]; then rm -f "$FWDCONF"; sshd -t && { ! systemctl is-active --quiet ssh || systemctl reload ssh; }; fi
  rm -f "$MARK"
  echo "lockout: undone -- $LOGIN has its groups, its sudo rule, the linked-file getter and the old vault copies back."
  echo "         Log in again as $LOGIN for the groups to apply. For the linked files: 'devbox configure' puts back the"
  echo "         service that makes them (a configure of the locked-out box took it away), then 'devbox vault unseal'."
}

case "$MODE" in
  check) if verify; then echo "lockout check: $LOGIN is locked out"; else echo "lockout check: $bad check(s) FAILED" >&2; exit 1; fi; exit 0 ;;
  undo)  undo; exit ;;
esac

# ---- apply: first, the reasons to refuse (nothing is changed here) -----------------
if [ -f "$MARK" ]; then
  echo "lockout: this box is already locked out -- checking it"
  if verify; then echo "lockout: $LOGIN is locked out"; exit 0; fi
  echo "lockout: $bad check(s) FAILED -- fix them, or go back with: devbox admin lockout --undo" >&2; exit 1
fi
echo "lockout: before changing anything"
refuse=0
need() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  STOP  $1"; [ -z "${3:-}" ] || echo "          $3"; refuse=$((refuse+1)); fi; }
need "started as the admin, not through $LOGIN's own sudo" '[ "${SUDO_USER:-}" != "$LOGIN" ]' "run: devbox admin lockout"
need "$ADMIN exists and has sudo"                       'sudo -l -U "$ADMIN" | grep -q "NOPASSWD: ALL"'
nkeys=0; proven=0
if [ -s "/etc/ssh/authorized_keys.d/$ADMIN" ]; then
  t=$(mktemp)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    nkeys=$((nkeys+1))
    printf '%s\n' "$line" | sed 's/^[^ ]*,[^ ]* //; s/^restrict[^ ]* //' > "$t"
    fp=$(ssh-keygen -lf "$t" 2>/dev/null | awk '{print $2}')
    tag=$(printf '%s' "$fp" | tr -c 'A-Za-z0-9' '_')
    [ -n "$fp" ] && [ -f "/etc/devbox/proofs/admin-key-$tag" ] && proven=$((proven+1))
  done < "/etc/ssh/authorized_keys.d/$ADMIN"
  rm -f "$t"
fi
need "every admin key is proven ($proven of $nkeys)"     '[ "$nkeys" -ge 1 ] && [ "$proven" = "$nkeys" ]' "run: devbox admin check"
[ "$nkeys" -ge 2 ] || echo "  note  one admin key and no backup: if it is lost, the provider's console is the only way in"
need "console recovery is proven"                       '[ -f /etc/devbox/proofs/console ]' "run: devbox admin check --console-ok"
need "the vault is locked and its helper is installed"   '[ -f /etc/devbox/vault-locked ] && [ -x /usr/local/sbin/devbox-vault ] && [ -f /etc/sudoers.d/92-devbox-vault ]' "run: devbox configure --admin, then devbox vault migrate"
need "/etc/sudoers itself does not name $LOGIN"          '! grep -Eq "^[[:space:]]*$LOGIN[[:space:]]" /etc/sudoers'
e=$(editable_by_login | sort -u)
if [ -z "$e" ]; then echo "  ok    nothing that root runs is a file $LOGIN can edit"
else echo "  STOP  root runs or obeys files $LOGIN can edit:"; printf '%s\n' "$e" | sed 's/^/          /'; refuse=$((refuse+1)); fi
# Ways back to root that were opened while the login user still had it. Not all of them can
# be seen (see the README: a box an untrusted session had root on is rebuilt, not checked).
need "no container is left on the system Docker daemon" \
     '! command -v docker >/dev/null 2>&1 || ! [ -S /var/run/docker.sock ] || [ -z "$(docker -H unix:///var/run/docker.sock ps -aq 2>/dev/null)" ]' \
     "a container started with the box's files or its Docker socket inside is root for whoever can reach it, and comes back after a restart. Remove them all as the admin: docker -H unix:///var/run/docker.sock rm -f \$(docker -H unix:///var/run/docker.sock ps -aq)"
need "no program in $LOGIN's reach runs as root or another user" \
     '[ -z "$(find "$HOMEDIR" /tmp /var/tmp /dev/shm -xdev -type f -perm /6000 ! -user "$LOGIN" 2>/dev/null | head -1)" ]' \
     "a set-user-id program left in $HOMEDIR, /tmp, /var/tmp or /dev/shm is a way back. Find them: find $HOMEDIR /tmp /var/tmp /dev/shm -xdev -type f -perm /6000 ! -user $LOGIN"
need "you confirm: every project deploys through the locked deploy command" '[ "$DEPLOYS_OK" = 1 ]' \
     "after this, $LOGIN cannot deploy with its own sudo or docker. When that is true for every project, add --deploys-confirmed"
need "you confirm: tests run without the docker group"   '[ "$DOCKER_OK" = 1 ]' \
     "after this, $LOGIN cannot reach the system docker daemon. Its own rootless daemon is the answer: set DOCKER_DEFAULT=rootless in the profile, run toolchain, run your tests. When they pass that way, add --tests-without-docker"
if [ "$KEEP_FWD" != 1 ]; then
  need "the box reaches its repository without your forwarded agent" \
       'as_login env -u SSH_AUTH_SOCK GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes" git -c protocol.ext.allow=never ls-remote "$REPO_URL" HEAD' \
       "give the box's own key ($HOMEDIR/.ssh/id_ed25519.pub) read access to the repository (a deploy key), or add --keep-agent-forwarding"
fi
[ "$refuse" -eq 0 ] || { echo "lockout: $refuse thing(s) stand in the way -- nothing was changed" >&2; exit 1; }

# ---- apply: the change, with a record of how to undo it ------------------------------
B=/var/backups/devbox-lockout/$(date -u +%Y%m%dT%H%M%SZ)
install -d -o root -g root -m 0700 /var/backups/devbox-lockout "$B" "$B/sudoers.d" "$B/old-vault"
install -d -o root -g root -m 0755 /etc/devbox
echo "$B" > "$MARK"; chmod 0644 "$MARK"
echo "lockout: changing (the record for undo is $B)"
: > "$B/groups-removed"
for g in $ROOTGROUPS; do
  if id -nG "$LOGIN" | tr ' ' '\n' | grep -qx "$g"; then gpasswd -d "$LOGIN" "$g" >/dev/null; echo "$g" >> "$B/groups-removed"; echo "  removed $LOGIN from group $g"; fi
done
for f in /etc/sudoers.d/*; do
  [ -f "$f" ] || continue
  case "$(basename "$f")" in 92-devbox-vault|95-devbox-deploy) continue ;; esac
  grep -Eq "^[[:space:]]*$LOGIN[[:space:]]" "$f" || continue
  cp -p "$f" "$B/sudoers.d/"
  t=$(mktemp); grep -Ev "^[[:space:]]*$LOGIN[[:space:]]" "$f" > "$t" || true
  if grep -Eqv '^[[:space:]]*(#|$)' "$t"; then install -o root -g root -m 0440 "$t" "$f"; else rm -f "$f"; fi
  rm -f "$t"
  echo "  removed $LOGIN's rule in $f"
done
if [ -f /etc/devbox/secrets.allow ]; then mv /etc/devbox/secrets.allow "$B/secrets.allow"; fi
rm -rf /dev/shm/devbox-secrets
echo "  removed the linked secret files and their getter"
: > "$B/moved"
for f in .bao-token .config/devbox/vault.env .config/devbox/seal-token .config/devbox/openbao-data .config/devbox/openbao.hcl .config/devbox/openbao.log; do
  if [ -e "$HOMEDIR/$f" ] || [ -L "$HOMEDIR/$f" ]; then
    n=$(printf '%s' "$f" | tr '/' '_')
    mv "$HOMEDIR/$f" "$B/old-vault/$n"
    printf '%s\t%s\n' "$n" "$HOMEDIR/$f" >> "$B/moved"
    echo "  moved $HOMEDIR/$f out of $LOGIN's reach"
  fi
done
systemctl disable --now devbox-vault.service devbox-vault-autoseal.timer >/dev/null 2>&1 || true
if [ "$KEEP_FWD" != 1 ]; then
  printf '# Managed by devbox admin lockout. Do not edit.\nMatch User %s\n    AllowAgentForwarding no\n' "$LOGIN" > "$FWDCONF"
  chmod 0644 "$FWDCONF"
  if sshd -t 2>/dev/null && sshd -T -C "user=$ADMIN,host=localhost,addr=127.0.0.1" >/dev/null 2>&1; then
    ! systemctl is-active --quiet ssh || systemctl reload ssh
    echo "  turned off SSH agent forwarding for $LOGIN"
  else
    rm -f "$FWDCONF"; echo "  sshd rejected the forwarding rule -- left as it was" >&2
  fi
fi

echo "lockout: checking that $LOGIN is locked out"
if verify; then
  # A running process keeps the groups it started with: end them all.
  loginctl terminate-user "$LOGIN" >/dev/null 2>&1 || true
  n=0
  while pkill -KILL -u "$LOGIN" >/dev/null 2>&1; do
    n=$((n + 1)); [ "$n" -lt 40 ] || break
    sleep 0.25
  done
  if pgrep -u "$LOGIN" >/dev/null 2>&1; then
    echo "lockout: $LOGIN is locked out, but some of its processes will not end, and they keep the groups they started with." >&2
    echo "         Restart the box now (as the admin: sudo reboot), then run: devbox admin lockout --check" >&2
    exit 1
  fi
  echo "lockout: done -- $LOGIN is locked out, and its running sessions were ended."
  echo "         The way back: devbox admin lockout --undo   (as the admin, or from the provider's console)"
else
  echo "lockout: $bad check(s) FAILED -- undoing everything" >&2
  undo
  exit 1
fi
EOF2
}

# devbox admin lockout [--check | --undo] [--deploys-confirmed] [--tests-without-docker] [--keep-agent-forwarding]
lockout_cmd() {
  local host=$1 mode=apply a answer=""; shift
  LOCKOUT_DEPLOYS=0; LOCKOUT_DOCKER=0; LOCKOUT_KEEP_FWD=0
  for a in "$@"; do
    case "$a" in
      --check) mode=check ;;
      --undo) mode=undo ;;
      --deploys-confirmed) LOCKOUT_DEPLOYS=1 ;;
      --tests-without-docker) LOCKOUT_DOCKER=1 ;;
      --keep-agent-forwarding) LOCKOUT_KEEP_FWD=1 ;;
      *) die "usage: $(basename "$0") admin lockout [--check | --undo] [--deploys-confirmed] [--tests-without-docker] [--keep-agent-forwarding]" ;;
    esac
  done
  # Only the admin user is needed here. Whether the vault is locked is asked of the box
  # itself (its own conditions, below), not of this machine's profile: a box set up from
  # another profile or machine must not be refused, going in or coming back.
  admin_enabled || die "lockout needs the admin user on this profile — run: $(basename "$0") setup"
  if [ "$mode" != check ]; then
    [ -t 0 ] || die "admin lockout must be run on a terminal"
    if [ "$mode" = apply ]; then
      {
        echo "This takes away '$DEVBOX_USER''s sudo and docker on '$DROPLET_NAME' ($host), removes the linked"
        echo "secret files, and ends every session '$DEVBOX_USER' has running there (AI sessions, tmux, editors)."
        echo "It refuses if its conditions are not met, and undoes itself if its own check fails."
        printf "Type the box's name (%s) to go on: " "$DROPLET_NAME"
      } >&2
    else
      printf "Give '%s' back its sudo, docker and linked secret files on '%s'? Type the box's name (%s): " "$DEVBOX_USER" "$host" "$DROPLET_NAME" >&2
    fi
    answer=$(read_typed)
    [ "$answer" = "$DROPLET_NAME" ] || die "not done"
  fi
  # As the admin and no other way, whatever the environment says: the login user's sudo is
  # what this takes away, or gives back. box_root asks for the key in plain words, and
  # again when a touch came too late, without sending the script a second time.
  lockout_script "$mode" | DEVBOX_ROOT_VIA_LOGIN= BOX_ROOT_FIRST= box_root "$host" || return 1
  # From here this machine never asks the box's login user which way root work goes, or
  # whether the vault is locked (common.sh, box_root; vaultlock.sh, vault_box_locked).
  # (box_root has noted already that the admin was reached, on an undo and a check too:
  # that is true of each, and nothing is the weaker for it. The vault is another matter.)
  if [ "$mode" != undo ]; then box_fact_set admin "$host"; box_fact_set vault-locked "$host"; fi
}
