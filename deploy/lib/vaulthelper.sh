# vaulthelper.sh — `devbox-vault` on the box, and `devbox vault allow | revoke | allowed | log`.
# Sourced by the `devbox` entrypoint after vaultlock.sh. Spec A11.
#
# The login user (AI sessions included) must be able to work with stored settings —
# see that one is set, test a guess, run a command that needs a value — without being
# able to read them. So it gets one root-owned command, `devbox-vault` (deploy/box/
# devbox-vault), through one sudo rule:
#
#   check   set or not, and whether the shape is right — by rules that come from the
#           operator's machine (VAULT_RULES), never from the caller;
#   match   yes or no to "is this the stored value", with limits on wrong tries;
#   run     a command with the values in its environment, only while the operator has
#           allowed that entry (or those keys) — `devbox vault allow`, with the vault
#           admin key, so a touch every time. A reboot closes everything allowed;
#   status  what is allowed now.
#
# Every action is one line in /var/log/devbox-vault/actions.log: root-owned, append-only,
# no values.
#
# WHAT IT CANNOT PREVENT: a command run under an allowance has the value. It can print
# it in another form, save it or send it. Allow only what a command needs, for as long
# as it needs it.
#
# NOT A BARRIER YET: while the login user has passwordless sudo or is in the docker group
# it can become root and read everything. See vaultlock.sh.

vaulthelper_enabled() { vaultlock_enabled; }

VAULT_SHAPES="nonempty int bool url https-url host email uuid hex base64 json pem len oneof regex"

# The check rules, validated: lines of "<entry pattern> <key pattern> <shape> [argument]".
vaulthelper_rules() {
  local f=${VAULT_RULES:-$DEVBOX_HOME/vault-rules}
  [ -f "$f" ] || return 0
  awk -v shapes="$VAULT_SHAPES" -v f="$f" '
    BEGIN { n = split(shapes, s, " "); for (i = 1; i <= n; i++) ok[s[i]] = 1 }
    /^[ \t]*(#|$)/ { next }
    {
      if (NF < 3)                         { printf "%s:%d: needs <entry> <key> <shape>\n", f, NR > "/dev/stderr"; bad = 1; next }
      if ($1 !~ /^[A-Za-z0-9._*?-]+$/)    { printf "%s:%d: bad entry pattern\n", f, NR > "/dev/stderr"; bad = 1; next }
      if ($2 !~ /^[A-Za-z0-9._:*?-]+$/)   { printf "%s:%d: bad key pattern\n", f, NR > "/dev/stderr"; bad = 1; next }
      if (!($3 in ok))                    { printf "%s:%d: unknown shape %s (one of: %s)\n", f, NR, $3, shapes > "/dev/stderr"; bad = 1; next }
      if (($3 == "len" || $3 == "oneof" || $3 == "regex") && NF < 4) { printf "%s:%d: %s needs an argument\n", f, NR, $3 > "/dev/stderr"; bad = 1; next }
      print
    }
    END { exit bad }' "$f"
}

vaulthelper_box_script() {
  local rules py="$SCRIPT_DIR/box/devbox-vault"
  rules=$(vaulthelper_rules) || die "invalid vault rules (see above)"
  [ -f "$py" ] || die "missing $py"
  ! grep -qx 'DEVBOX_VAULT_PY' "$py" || die "$py contains the line that ends its own copy"
  printf "LOGIN='%s'\nOP='%s'\nMOUNT='%s'\n" "$DEVBOX_USER" "$VAULTOP_USER" "$VAULT_MOUNT"
  printf "RULES=\$(cat <<'DEVBOX_VAULT_RULES'\n%s\nDEVBOX_VAULT_RULES\n)\n" "$rules"
  printf "PY=\$(mktemp)\ncat > \"\$PY\" <<'DEVBOX_VAULT_PY'\n"
  cat "$py"
  printf 'DEVBOX_VAULT_PY\n'
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "vault helper: this must run as root" >&2; exit 1; }
umask 022
trap 'rm -f "$PY"' EXIT
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
command -v python3 >/dev/null || { echo "vault helper: python3 is not installed on this box" >&2; exit 1; }
id "$OP" >/dev/null 2>&1 || { echo "vault helper: user $OP is missing (the locked vault comes first)" >&2; exit 1; }

# -- the log: root-owned, append-only; the helpers' users may add lines, nobody may edit --
LOGG=devbox-vlog
getent group "$LOGG" >/dev/null || { groupadd --system "$LOGG"; echo "vault helper: created group $LOGG (may add lines to the log)"; }
id -nG "$OP" | tr ' ' '\n' | grep -qx "$LOGG" || usermod -aG "$LOGG" "$OP"
install -d -o root -g root -m 0755 /var/log/devbox-vault
install -d -o root -g root -m 0700 /var/lib/devbox-vault
L=/var/log/devbox-vault/actions.log
if [ ! -f "$L" ]; then install -o root -g "$LOGG" -m 0664 /dev/null "$L"; echo "vault helper: created the log $L"; fi
chattr +a "$L" 2>/dev/null || echo "vault helper: could not make the log append-only (chattr +a) on this filesystem" >&2

# -- allowances live in /run: a reboot closes everything --------------------------
if put /etc/tmpfiles.d/devbox-vault.conf 0644 <<TMPF
# Managed by devbox configure. Do not edit.
d /run/devbox-vault 0755 root root -
d /run/devbox-vault/allow 0700 $OP $OP -
TMPF
then echo "vault helper: installed the allowance folder rule"; fi
systemd-tmpfiles --create /etc/tmpfiles.d/devbox-vault.conf

# -- the helper, its wrapper, its settings and its rules ----------------------------
python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$PY" || { echo "vault helper: the helper does not parse -- nothing installed" >&2; exit 1; }
if put /usr/local/sbin/devbox-vault 0755 < "$PY"; then echo "vault helper: installed devbox-vault"; fi
# On the login user's PATH under its plain name (called without sudo, it calls itself
# through its sudo rule).
[ "$(readlink /usr/local/bin/devbox-vault 2>/dev/null)" = /usr/local/sbin/devbox-vault ] || {
  rm -f /usr/local/bin/devbox-vault; ln -s /usr/local/sbin/devbox-vault /usr/local/bin/devbox-vault
  echo "vault helper: installed the devbox-vault command"
}
if printf '{"mount":"%s","login":"%s","op":"%s"}\n' "$MOUNT" "$LOGIN" "$OP" | put /etc/devbox/vault-helper.json 0644; then
  echo "vault helper: installed its settings"
fi
if printf '%s\n' "$RULES" | put /etc/devbox/vault-rules 0644; then
  echo "vault helper: installed $(printf '%s\n' "$RULES" | grep -c . || true) check rule(s)"
fi
t=$(mktemp); printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-vault\n' "$LOGIN" > "$t"
visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "vault helper: sudo rule failed visudo's check" >&2; exit 1; }
if put /etc/sudoers.d/92-devbox-vault 0440 < "$t"; then echo "vault helper: installed its sudo rule"; fi
rm -f "$t"

bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
check "helper, settings and rules root-owned, not writable by others" \
  'for f in /usr/local/sbin/devbox-vault /etc/devbox/vault-helper.json /etc/devbox/vault-rules; do [ "$(stat -c %U:%G "$f")" = root:root ] && [ "$(( 0$(stat -c %a "$f") & 022 ))" = 0 ] || exit 1; done'
check "sudo rule valid and root-owned"   'visudo -cf /etc/sudoers.d/92-devbox-vault && [ "$(stat -c %U:%G:%a /etc/sudoers.d/92-devbox-vault)" = root:root:440 ]'
check "log root-owned and append-only"   '[ "$(stat -c %U /var/log/devbox-vault/actions.log)" = root ] && lsattr /var/log/devbox-vault/actions.log | cut -d" " -f1 | grep -q a'
check "$LOGIN is not in the log group"   '! id -nG "$LOGIN" | tr " " "\n" | grep -qx "$LOGG"'
check "allowance folder closed to $LOGIN" '[ "$(stat -c %U:%a /run/devbox-vault/allow)" = "$OP:700" ]'
check "limits folder root-only"          '[ "$(stat -c %U:%a /var/lib/devbox-vault)" = root:700 ]'
[ "$bad" -eq 0 ] || { echo "vault helper: $bad check(s) FAILED" >&2; exit 1; }
EOF2
}

# ---- laptop side -----------------------------------------------------------------
vaulthelper_host() {
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0'
  vault_box_locked "$host" || die "this needs the locked vault — run: $(basename "$0") vault migrate"
  printf '%s' "$host"
}

# devbox vault allow <entry> [key...] [time] — time is 90s, 15m or 2h; default 15m, most 8h.
vault_allow() {
  local entry=${1:-} t=15m secs n unit host k words until
  [ -n "$entry" ] || die "usage: $(basename "$0") vault allow <entry> [key...] [time, e.g. 15m or 2h]"
  shift
  if [ $# -gt 0 ]; then
    eval "k=\${$#}"
    case "$k" in *[!0-9smh]*|'') ;; [0-9]*[smh]) t=$k; set -- "${@:1:$(($# - 1))}" ;; esac
  fi
  n=${t%[smh]}; unit=${t#"$n"}
  case "$n" in ''|*[!0-9]*) die "allow: bad time '$t' (use 90s, 15m or 2h)" ;; esac
  case "$unit" in s) secs=$n ;; m) secs=$((n * 60)) ;; h) secs=$((n * 3600)) ;; esac
  [ "$secs" -ge 1 ] && [ "$secs" -le 28800 ] || die "allow: the time must be between 1 second and 8 hours"
  case "$entry" in -*|*[!A-Za-z0-9._-]*) die "allow: bad entry name '$entry'" ;; esac
  for k in "$@"; do case "$k" in ''|[!A-Za-z_]*|*[!A-Za-z0-9_.:-]*) die "allow: bad key name '$k'" ;; esac; done
  host=$(vaulthelper_host) || exit 1
  if [ $# -gt 0 ]; then words="these keys of entry '$entry': $*"; else words="EVERY key of entry '$entry'"; fi
  until=$(date -v "+${secs}S" '+%H:%M' 2>/dev/null || date -d "+${secs} seconds" '+%H:%M' 2>/dev/null || echo "?")
  {
    echo "Request, for box '$DROPLET_NAME' ($host):"
    echo "  let commands run by '$DEVBOX_USER' use $words"
    echo "  for $t (until about $until), or until the box restarts or you revoke it"
    echo "Confirm with the vault admin key (Touch ID)…"
  } >&2
  VAULT_ADMIN_FRESH=1 vault_admin "$host" allow "$entry" "$secs" "$@" </dev/null || die "allow failed (see above) — nothing was allowed"
}

vault_revoke() {
  local entry=${1:-} host
  case "$entry" in -*|*[!A-Za-z0-9._-]*) die "revoke: bad entry name '$entry'" ;; esac
  host=$(vaulthelper_host) || exit 1
  ssh_box "$host" "sudo -n /usr/local/sbin/devbox-vault revoke $entry" </dev/null
}

vault_allowed() {
  local host; host=$(vaulthelper_host) || exit 1
  ssh_box "$host" 'sudo -n /usr/local/sbin/devbox-vault status' </dev/null
}

vault_log() {
  local n=${1:-40} host
  case "$n" in ''|*[!0-9]*) die "usage: $(basename "$0") vault log [lines]" ;; esac
  host=$(vaulthelper_host) || exit 1
  ssh_box "$host" "tail -n $n /var/log/devbox-vault/actions.log | jq -r '[.t, .who, .act, .entry, .key, .result] | @tsv'" </dev/null
}

# What an earlier version installed for a push to Key Vault of its own (a script, a
# user, a list, an Azure login with a password): taken away wherever it is found. A
# project's own push runs through devbox-deploy now, with the files the list gives it.
secretspush_gone_script() {
  cat <<'EOF2'
set -eu
gone=0
for f in /usr/local/bin/secrets-push /usr/local/sbin/devbox-secrets-push /etc/sudoers.d/93-devbox-secrets-push; do
  if [ -e "$f" ] || [ -L "$f" ]; then rm -f "$f"; gone=1; fi
done
if [ -d /etc/devbox/push ]; then rm -rf /etc/devbox/push; gone=1; fi
for u in op-push devbox-push; do   # its user, under the name it has now and its first one
  id "$u" >/dev/null 2>&1 || continue
  pkill -KILL -U "$u" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -U "$u" >/dev/null 2>&1 || break; sleep 0.3; done
  if userdel "$u" 2>/dev/null; then gone=1; echo "secrets-push: removed the user $u"
  else echo "secrets-push: could not remove the user $u (it owns no files and cannot log in; the next configure --admin tries again)" >&2; fi
done
if [ "$gone" = 1 ]; then
  echo "secrets-push: the earlier push program and what it kept here are removed (a project's own push runs through devbox-deploy)"
  echo "secrets-push: if you made an Azure login for it (an app named devbox-secrets-push), delete that app and its role assignments in Azure -- not the role 'Devbox Secrets Push', which devbox-deploy uses -- and remove push-credential.json and push.list from this profile's folder on your machine"
fi
EOF2
}
