# secretspush.sh — `secrets-push` on the box, and `devbox push …` on the operator machine.
# Sourced by the `devbox` entrypoint after vaulthelper.sh. Spec A12.
#
# `secrets-push <project> <env> [--confirm]` (deploy/box/devbox-secrets-push) copies stored
# values from the box's vault to that project's Azure Key Vault. It is root-owned; the
# login user may start it through one sudo rule but cannot change it, its list or its
# Azure login. It shows a plan first and applies only with --confirm; it never deletes.
#
# It does NOT need an allowance (`devbox vault allow`): an allowance would also let the
# login user `run` commands with those values, which exposes more than the push does.
# The limits are the list (which projects, which fixed Key Vault, which names), the plan,
# and the log.
#
# The list's master is on the operator machine — PUSH_LIST, by default
# ~/.config/devbox/<profile>/push.list — is delivered by `configure --admin`, and is never
# committed. One secret per line:
#
#   <project> <env> <key vault name> <vault entry> <key> <secret name>
#   example-web prd example-kv example-web.deploy.prd DB_PASSWORD db-password
#   example-web prd example-kv example-web.cert.pem   __file__    tls-cert
#   example-web prd example-kv example-web.deploy.prd *           *    # every key; A_B becomes A-B
#
# The Azure login is a service principal with a custom role that can get, list and set
# secrets and nothing else (see deploy/README.md). Its secret is kept on the box readable
# only by the locked user op-push, carries an expiry date, and both sides warn before
# it runs out. `devbox push credential` delivers it.
#
# NOT A BARRIER YET while the login user has sudo or docker. See vaultlock.sh.

PUSH_USER=op-push

push_list_file() { printf '%s' "${PUSH_LIST:-$DEVBOX_HOME/push.list}"; }
push_cred_file() { printf '%s' "${PUSH_CREDENTIAL:-$DEVBOX_HOME/push-credential.json}"; }
secretspush_enabled() { vaulthelper_enabled && [ -f "$(push_list_file)" ]; }

# The list, validated, comments dropped.
push_list() {
  local f; f=$(push_list_file)
  awk -v f="$f" '
    function err(m) { printf "%s:%d: %s\n", f, NR, m > "/dev/stderr"; bad = 1 }
    { sub(/[ \t]+#.*$/, "") }
    /^[ \t]*(#|$)/ { next }
    {
      if (NF != 6) { err("needs: <project> <env> <key vault> <entry> <key> <secret name>"); next }
      if ($1 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ || $2 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) { err("bad project or env name"); next }
      if ($3 !~ /^[A-Za-z][A-Za-z0-9-]+[A-Za-z0-9]$/ || length($3) < 3 || length($3) > 24) { err("bad Key Vault name"); next }
      if ($4 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) { err("bad entry name"); next }
      if ($5 != "*" && $5 !~ /^[A-Za-z_][A-Za-z0-9_.:-]*$/) { err("bad key name"); next }
      if ($5 == "*" && $6 != "*") { err("with key * the secret name must be * too"); next }
      if ($5 != "*" && $6 !~ /^[A-Za-z0-9-]+$/) { err("bad secret name (letters, digits and - only)"); next }
      pe = $1 " " $2
      if (pe in kv && kv[pe] != $3) { err("two Key Vaults for " pe); next }
      kv[pe] = $3
      print $1, $2, $3, $4, $5, $6
    }
    END { exit bad }' "$f"
}

secretspush_box_script() {
  local list py="$SCRIPT_DIR/box/devbox-secrets-push"
  list=$(push_list) || die "invalid push list (see above)"
  [ -f "$py" ] || die "missing $py"
  ! grep -qx 'DEVBOX_PUSH_PY' "$py" || die "$py contains the line that ends its own copy"
  printf "LOGIN='%s'\nPUSH='%s'\n" "$DEVBOX_USER" "$PUSH_USER"
  printf "LIST=\$(cat <<'DEVBOX_PUSH_LIST'\n%s\nDEVBOX_PUSH_LIST\n)\n" "$list"
  printf "PY=\$(mktemp)\ncat > \"\$PY\" <<'DEVBOX_PUSH_PY'\n"
  cat "$py"
  printf 'DEVBOX_PUSH_PY\n'
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "secrets-push: this must run as root" >&2; exit 1; }
umask 022
trap 'rm -f "$PY"' EXIT
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
[ -f /etc/devbox/vault-helper.json ] || { echo "secrets-push: the vault helper comes first" >&2; exit 1; }
if id devbox-push >/dev/null 2>&1 && ! id "$PUSH" >/dev/null 2>&1; then   # the user's earlier name
  usermod -l "$PUSH" devbox-push; ! getent group devbox-push >/dev/null || groupmod -n "$PUSH" devbox-push
  echo "secrets-push: renamed user devbox-push to $PUSH"
fi
if ! id "$PUSH" >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$PUSH"
  echo "secrets-push: created user $PUSH (talks to Azure; no login)"
fi
passwd -l "$PUSH" >/dev/null
install -d -o root -g root -m 0755 /etc/devbox/push
python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$PY" || { echo "secrets-push: the script does not parse -- nothing installed" >&2; exit 1; }
if put /usr/local/sbin/devbox-secrets-push 0755 < "$PY"; then echo "secrets-push: installed the script"; fi
[ "$(readlink /usr/local/bin/secrets-push 2>/dev/null)" = /usr/local/sbin/devbox-secrets-push ] || {
  rm -f /usr/local/bin/secrets-push; ln -s /usr/local/sbin/devbox-secrets-push /usr/local/bin/secrets-push
  echo "secrets-push: installed the secrets-push command"
}
if printf '%s\n' "$LIST" | put /etc/devbox/push/list 0644; then
  echo "secrets-push: installed the list ($(printf '%s\n' "$LIST" | awk 'NF {print $1, $2}' | sort -u | grep -c . || true) project/env pair(s))"
fi
t=$(mktemp); printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-secrets-push\n' "$LOGIN" > "$t"
visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "secrets-push: sudo rule failed visudo's check" >&2; exit 1; }
if put /etc/sudoers.d/93-devbox-secrets-push 0440 < "$t"; then echo "secrets-push: installed its sudo rule"; fi
rm -f "$t"

bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
check "user $PUSH exists, no login, password locked" '[ "$(passwd -S "$PUSH" | cut -d" " -f2)" = L ] && [ "$(getent passwd "$PUSH" | cut -d: -f7)" = /usr/sbin/nologin ]'
check "script and list root-owned, not writable by others" \
  'for f in /usr/local/sbin/devbox-secrets-push /etc/devbox/push/list /etc/devbox/push; do [ "$(stat -c %U:%G "$f")" = root:root ] && [ "$(( 0$(stat -c %a "$f") & 022 ))" = 0 ] || exit 1; done'
check "sudo rule valid and root-owned" 'visudo -cf /etc/sudoers.d/93-devbox-secrets-push && [ "$(stat -c %U:%G:%a /etc/sudoers.d/93-devbox-secrets-push)" = root:root:440 ]'
check "no test endpoints installed"    '[ ! -e /etc/devbox/push/endpoints.json ]'
if [ -f /etc/devbox/push/credential.json ]; then
  check "Azure login readable only by $PUSH" '[ "$(stat -c %U:%a /etc/devbox/push/credential.json)" = "$PUSH:400" ]'
else
  echo "        no Azure login on the box yet -- deliver it with: devbox push credential"
fi
[ "$bad" -eq 0 ] || { echo "secrets-push: $bad check(s) FAILED" >&2; exit 1; }
EOF2
}

# ---- operator side -----------------------------------------------------------------
# Days until the Azure login's expiry date, from the operator's copy. Empty when unknown.
push_cred_days() {
  local f d now then; f=$(push_cred_file)
  [ -f "$f" ] || return 0
  d=$(jq -r '.expires // empty' "$f" 2>/dev/null) || return 0
  case "$d" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) return 0 ;; esac
  now=$(date +%s)
  then=$(date -j -f '%Y-%m-%d %H:%M:%S' "$d 00:00:00" +%s 2>/dev/null || date -d "$d" +%s 2>/dev/null) || return 0
  echo $(( (then - now) / 86400 ))
}
# Say so when the Azure login is about to run out (30 days) or has.
push_cred_warn() {
  local n; n=$(push_cred_days)
  [ -n "$n" ] || return 0
  if [ "$n" -lt 0 ]; then warn "the Azure login for secrets-push has run out — make a new one, then: $(basename "$0") push credential"
  elif [ "$n" -le 30 ]; then warn "the Azure login for secrets-push runs out in $n day(s) — make a new one, then: $(basename "$0") push credential"
  fi
}

# devbox push credential — deliver the Azure login to the box, readable only by op-push.
# It travels over the SSH connection inside the root script; never a command line.
push_credential() {
  local f host cred n; f=$(push_cred_file)
  [ -f "$f" ] || die "no Azure login at $f — see 'secrets-push' in deploy/README.md for its four fields"
  cred=$(jq -c 'select((.tenant|type)=="string" and (.client_id|type)=="string" and (.client_secret|type)=="string" and (.expires|type)=="string")
                | {tenant, client_id, client_secret, expires}' "$f" 2>/dev/null) || cred=""
  [ -n "$cred" ] || die "$f needs four text fields: tenant, client_id, client_secret, expires (YYYY-MM-DD)"
  n=$(push_cred_days); [ -n "$n" ] || die "$f: expires must be a date, YYYY-MM-DD"
  [ "$n" -ge 0 ] || die "$f: that login ran out $(( -n )) day(s) ago"
  case "$cred" in *DEVBOX_PUSH_CRED*) die "$f: unexpected content" ;; esac
  host=$(vaulthelper_host) || exit 1
  log "delivering the Azure login for secrets-push to $host (runs out in $n days)"
  {
    printf "set -eu\numask 077\nid %s >/dev/null 2>&1 || { echo 'secrets-push is not installed on this box -- run: devbox configure --admin' >&2; exit 1; }\n" "$PUSH_USER"
    printf "t=\$(mktemp)\ncat > \"\$t\" <<'DEVBOX_PUSH_CRED'\n%s\nDEVBOX_PUSH_CRED\n" "$cred"
    printf 'install -o %s -g %s -m 0400 "$t" /etc/devbox/push/credential.json; rm -f "$t"\n' "$PUSH_USER" "$PUSH_USER"
    printf 'echo "secrets-push: Azure login installed (readable only by %s)"\n' "$PUSH_USER"
  } | box_root "$host" || die "could not deliver the Azure login (see above)"
  push_cred_warn
}

# devbox push <project> <env> [--confirm] | credential
cmd_push() {
  load_conf
  local a host
  case "${1:-}" in
    credential) secrets_need_open; push_credential; return ;;
    ''|-*) die "usage: $(basename "$0") push <project> <env> [--confirm] | push credential" ;;
  esac
  for a in "$@"; do case "$a" in --confirm) ;; -*|*[!A-Za-z0-9._-]*) die "push: bad argument '$a'" ;; esac; done
  host=$(vaulthelper_host) || exit 1
  push_cred_warn
  ssh_box "$host" "sudo -n /usr/local/sbin/devbox-secrets-push $*" </dev/null
}
