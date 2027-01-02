# os/linux.sh — Linux (Ubuntu) OS module for the devbox CLI. Implements the OS contract
# (os_*) that lib/common.sh calls; sourced after common.sh when OS=linux. Holds the
# cloud-init first-boot render, the readiness probe, the session-secrets materializer
# (tmpfs + logind), and the OpenBao vault lifecycle (systemd unit + auto-seal timer).
# Depends on helpers from common.sh (log/warn/die, ssh_box) — common is sourced first.

# The Linux first-boot template this module renders. SCRIPT_DIR is set by the entrypoint.
TEMPLATE="$SCRIPT_DIR/cloud-init.yaml"
# A credential-free box gets the slim template: no Claude Code, gh or vault, and no
# `users:` block (its provider creates the key-only login user). This module is sourced
# after the profile conf, so the flag is already set here.
[ "${CREDENTIAL_FREE:-0}" = 1 ] && TEMPLATE="$SCRIPT_DIR/cloud-init.appliance.yaml"

render_cloud_init() { # -> stdout
  local f keys=""
  for f in $SSH_PUBKEY_FILES; do
    [ -f "$f" ] || die "ssh public key not found: $f"
    keys="${keys}      - $(cat "$f")
"
  done
  # Inject the key block at the marker via awk ENVIRON (handles multi-line cleanly,
  # unlike -v; no temp file to leak — L2), then substitute the simple scalars
  # (validated in load_conf, so no sed-injection — L1).
  # NODE_MAJOR picks the NodeSource line for templates that take one (the appliance's):
  # a major version, or "lts" for whatever is newest. Interpolated into a URL, so held
  # to exactly those two shapes.
  local node_line=${NODE_MAJOR:-lts}
  case "$node_line" in lts) ;; ''|*[!0-9]*) die "NODE_MAJOR must be a major version number or 'lts', got '$node_line'" ;; esac
  local out
  out=$(KEYS_BLOCK="$keys" awk '
    $0 == "__AUTHORIZED_KEYS_BLOCK__" { printf "%s", ENVIRON["KEYS_BLOCK"]; next }
    { print }
  ' "$TEMPLATE" \
    | sed -e "s/__DEVBOX_USER__/$DEVBOX_USER/g" -e "s/__SSH_PORT__/$SSH_PORT/g" -e "s/__NODE_LINE__/$node_line/g")
  # Guard: a single non-ASCII byte (smart quote, em-dash, NBSP) makes DO's cloud-init
  # datasource reject the ENTIRE user-data as "empty cloud config" -- silently skipping
  # the users block, packages, and runcmd. Fail loudly here instead of shipping a box
  # that boots without the eddyg user or toolchain. (LC_ALL=C + POSIX classes so this
  # works on BSD grep too -- `grep -P` is GNU-only and not present on macOS.)
  local nonascii
  nonascii=$(printf '%s' "$out" | LC_ALL=C grep -n '[^[:print:][:space:]]' || true)
  if [ -n "$nonascii" ]; then
    printf '%s\n' "$nonascii" >&2
    die "rendered cloud-init contains non-ASCII byte(s) (see line(s) above) -- DO's cloud-init would silently discard the whole config. Replace them with ASCII."
  fi
  printf '%s\n' "$out"
}

# os_box_ready HOST — 0 when first-boot is complete: cloud-init done AND the devbox-ready
# marker present. Probed over SSH (non-blocking) so the provider can interleave a liveness
# probe during provisioning. This is the OS-defined readiness signal (contract).
os_box_ready() {
  ssh_box "$1" 'cloud-init status 2>/dev/null | grep -q "status: done" && test -f /var/lib/cloud/devbox-ready' 2>/dev/null
}

# ---- session secrets (login-time vault -> app .env / raw file on tmpfs) -----
# Optional feature, opt-in by the presence of a local secrets.map. On SSH login it
# materializes each mapped vault project into its dest path — KEY=value lines for an
# env project, verbatim bytes for a file-mode one (reserved __file__ key) — as a
# symlink into /dev/shm tmpfs (RAM, never disk); on the LAST logout/disconnect it
# wipes them.
# Lifecycle is a systemd *user* service: logind keeps the user manager alive while any
# session exists and stops it at the last one (incl. dropped connections), so cleanup is
# reference-counted natively. The vault must be unsealed (from the laptop) first.

# Validate + normalize the local manifest -> "<project> <abs-dest>" lines on stdout.
validate_secrets_map() {
  local f=$1 proj dest rest out=""
  while read -r proj dest rest || [ -n "$proj" ]; do   # || ... = also process a final line with no trailing newline
    case "$proj" in ''|\#*) continue ;; esac
    [ -n "$dest" ] || { echo "secrets.map: project '$proj' has no dest path" >&2; return 1; }
    case "$proj" in *[!a-zA-Z0-9._-]*) echo "secrets.map: invalid project name '$proj'" >&2; return 1 ;; esac
    case "$dest" in /*) ;; *) echo "secrets.map: dest must be an absolute path: '$dest'" >&2; return 1 ;; esac
    case "$dest" in *..*) echo "secrets.map: dest must not contain '..': '$dest'" >&2; return 1 ;; esac
    out="${out}${proj} ${dest}
"
  done < "$f"
  printf '%s' "$out"
}

# What the linked files left behind on a box that is locked out, taken away: the service
# that made them (its getter is gone, so it fails at every login and says the vault is
# sealed), and the links, which lead nowhere now. Run on the box as the login user, in its
# own home; nothing of it needs root. (OLD is where those links led; a test names another.)
session_secrets_cleanup_script() {
  cat <<'EOF'
set -u
OLD=${DEVBOX_OLD_LINKS:-/dev/shm/devbox-secrets}
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
unit="$HOME/.config/systemd/user/devbox-secrets.service"
if [ -e "$unit" ] || [ -L "$unit" ] || [ -e "$HOME/.config/devbox/session-secrets.sh" ]; then
  systemctl --user disable --now devbox-secrets.service >/dev/null 2>&1 || true
  rm -f "$unit" "$HOME/.config/systemd/user/default.target.wants/devbox-secrets.service" "$HOME/.config/devbox/session-secrets.sh"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  systemctl --user reset-failed devbox-secrets.service >/dev/null 2>&1 || true
  echo "session-secrets: removed the service that made the linked files"
fi
# Links into the old folder, wherever a checkout or a worktree of one has them. Only a
# link, only one that leads there, and only when the folder is gone.
n=0
if [ ! -e "$OLD" ]; then
  while IFS= read -r -d '' l; do
    rm -f -- "$l" && n=$((n + 1))
  done < <(find "$HOME" -xdev \( -name node_modules -o -name .git -o -name .cache \) -prune -o -type l -lname "$OLD/*" -print0 2>/dev/null)
fi
[ "$n" -eq 0 ] || echo "session-secrets: removed $n link(s) that led to the linked files of before"
EOF
}

install_session_secrets() {
  local host=$1 clean=""
  if ssh_box "$host" 'test -f /etc/devbox/locked-out' </dev/null 2>/dev/null; then
    log "this box is locked out — no linked secret files (use: devbox-vault run <entry> --file -- <command>)"
    # The map stays on the box, and is kept current when this machine has one: it says
    # where each entry's file belongs, which is where `devbox-vault run <entry> --file`
    # puts it for the length of a command. The clearing away is done with or without one.
    if [ -f "$SECRETS_MAP" ]; then
      clean=$(validate_secrets_map "$SECRETS_MAP") || die "invalid $SECRETS_MAP (see above)"
      [ -z "$clean" ] || printf '%s\n' "$clean" | ssh_box "$host" 'umask 077; mkdir -p "$HOME/.config/devbox"; cat > "$HOME/.config/devbox/secrets.map"'
    fi
    session_secrets_cleanup_script | ssh_box "$host" 'bash -s'
    return 0
  fi
  [ -f "$SECRETS_MAP" ] || { log "no secrets.map at $SECRETS_MAP — skipping session-secrets setup"; return 0; }
  clean=$(validate_secrets_map "$SECRETS_MAP") || die "invalid $SECRETS_MAP (see above)"
  [ -n "$clean" ] || { log "secrets.map has no mappings — skipping session-secrets setup"; return 0; }
  log "installing session-secrets (login-time vault -> .env/file materialization) on $host"
  # 1) static hook script + systemd user unit + enable (idempotent).
  ssh_box "$host" 'bash -s' <<'EOF'
set -eu
mkdir -p "$HOME/.config/devbox" "$HOME/.config/systemd/user/default.target.wants"
cat > "$HOME/.config/devbox/session-secrets.sh" <<'HOOK'
#!/usr/bin/env bash
# devbox session-secrets: vault -> app .env / raw file on tmpfs (RAM) while logged in;
# wiped at last logout. Driven by ~/.config/devbox/secrets.map. Managed by
# devbox-secrets.service.
set -uo pipefail
RAM=/dev/shm/devbox-secrets
MAP="$HOME/.config/devbox/secrets.map"
ENVF="$HOME/.config/devbox/vault.env"
[ -f "$MAP" ] || exit 0
case "${1:-}" in
  in)
    if [ -f /etc/devbox/vault-locked ]; then
      # Locked vault: this user holds no token. A root-owned getter (one sudo rule)
      # hands over the projects the laptop's secrets.map lists; the files are still
      # written here, with this user's own rights.
      if ! sudo -n /usr/local/sbin/devbox-secrets-get --unsealed 2>/dev/null; then
        echo "devbox-secrets: vault sealed/down — unseal from your laptop, then: systemctl --user restart devbox-secrets" >&2
        exit 0
      fi
      # One call for everything (fast); a getter that predates --all is asked per project.
      ALLF=$(mktemp "/dev/shm/devbox-secrets-all.XXXXXX"); chmod 600 "$ALLF"; trap 'rm -f "$ALLF"' EXIT
      if sudo -n /usr/local/sbin/devbox-secrets-get --all > "$ALLF" 2>/dev/null </dev/null && [ -s "$ALLF" ]; then
        get() { jq -c --arg p "$1" 'select(.project == $p) | .json' "$ALLF" 2>/dev/null </dev/null | head -n 1 | grep . ; }
      else
        get() { sudo -n /usr/local/sbin/devbox-secrets-get "$1" 2>/dev/null </dev/null; }
      fi
    else
      [ -f "$ENVF" ] || exit 0
      . "$ENVF"
      # </dev/null: don't let bao drain the MAP lines from the loop's stdin.
      get() { bao kv get -mount=secret -format=json "$1" 2>/dev/null </dev/null; }
      if ! curl -fsS --max-time 3 "$BAO_ADDR/v1/sys/seal-status" 2>/dev/null | jq -e '.sealed==false' >/dev/null 2>&1; then
        echo "devbox-secrets: vault sealed/down — unseal from your laptop, then: systemctl --user restart devbox-secrets" >&2
        exit 0
      fi
      # The token is periodic (768h): renew on every materialization so routine use keeps
      # it alive. A dead one heals on the next laptop unseal (ensure_app_token).
      bao token renew >/dev/null 2>&1 \
        || echo "devbox-secrets: token renew failed (expired?) — run 'devbox vault unseal' from the laptop to re-issue it" >&2
    fi
    mkdir -p "$RAM"; chmod 700 "$RAM"
    while read -r proj dest rest || [ -n "$proj" ]; do   # || ... = also handle a final line with no trailing newline
      case "$proj" in ''|\#*) continue ;; esac
      [ -n "${dest:-}" ] || continue
      if [ -e "$dest" ] && [ ! -L "$dest" ]; then
        echo "devbox-secrets: $dest exists and is not our symlink — skipping (move it aside to use the vault copy)" >&2
        continue
      fi
      json=$(get "$proj")
      if [ -z "$json" ]; then
        echo "devbox-secrets: could not read secret/$proj — skipping (is it loaded?)" >&2
        continue
      fi
      # File mode (reserved __file__ key, base64 raw bytes): decode verbatim; the
      # project name already carries the real extension, so no .env suffix.
      # Env mode: rebuild KEY=value lines, as always.
      if printf '%s' "$json" | jq -e '.data.data | has("__file__")' >/dev/null 2>&1; then
        out="$RAM/$proj"
        if ! ( umask 077; printf '%s' "$json" | jq -r '.data.data.__file__' | base64 -d > "$out" ) || [ ! -s "$out" ]; then
          echo "devbox-secrets: could not decode file-mode secret/$proj — skipping" >&2
          rm -f "$out"; continue
        fi
      else
        out="$RAM/$proj.env"
        if ! ( umask 077; printf '%s' "$json" | jq -r '.data.data | to_entries[] | "\(.key)=\(.value)"' > "$out" ) || [ ! -s "$out" ]; then
          echo "devbox-secrets: could not parse secret/$proj — skipping" >&2
          rm -f "$out"; continue
        fi
      fi
      mkdir -p "$(dirname "$dest")"
      ln -sfn "$out" "$dest"
    done < "$MAP"
    ;;
  out)
    while read -r proj dest rest || [ -n "$proj" ]; do
      case "$proj" in ''|\#*) continue ;; esac
      [ -n "${dest:-}" ] || continue
      [ -L "$dest" ] && rm -f "$dest"          # only remove OUR symlink, never a real file
      rm -f "$RAM/$proj.env" "$RAM/$proj"      # env-mode and file-mode names; at most one exists
    done < "$MAP"
    rmdir "$RAM" 2>/dev/null || true
    ;;
  *) echo "usage: session-secrets.sh in|out" >&2; exit 2 ;;
esac
HOOK
chmod 700 "$HOME/.config/devbox/session-secrets.sh"
cat > "$HOME/.config/systemd/user/devbox-secrets.service" <<'UNIT'
[Unit]
Description=Materialize devbox vault secrets to tmpfs while logged in

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=%h/.config/devbox/session-secrets.sh in
ExecStop=%h/.config/devbox/session-secrets.sh out

[Install]
WantedBy=default.target
UNIT
# Enable by hand (robust without an active user manager): symlink into default.target.wants.
ln -sf "$HOME/.config/systemd/user/devbox-secrets.service" \
       "$HOME/.config/systemd/user/default.target.wants/devbox-secrets.service"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
systemctl --user daemon-reload 2>/dev/null || true
systemctl --user start devbox-secrets.service 2>/dev/null || true   # materialize now for this session
loginctl disable-linger "$(id -un)" 2>/dev/null || true             # stop user mgr at last logout
EOF
  # 2) push the validated manifest (data) over stdin, owner-only. Trailing newline matters:
  # $(...) stripped it from $clean, and `while read` would skip an unterminated final line.
  printf '%s\n' "$clean" | ssh_box "$host" 'umask 077; cat > "$HOME/.config/devbox/secrets.map"'
  log "session-secrets installed — on login each mapped project materializes to its .env (tmpfs); wiped at last logout."
}

# Start the OpenBao server on the box: prod mode, `file` storage (encrypted at rest),
# listener bound to 127.0.0.1 only (SSH login is the access gate — E1). Echoes the
# seal-status JSON (or {"error":...}). Idempotent.
#
# Runs under a systemd unit (devbox-vault.service) so the vault AUTO-STARTS — sealed —
# on every boot. That's the fix for the reboot gap: previously `bao server` was nohup'd
# and died on reboot, so `vault unseal` hit a dead server; now the server is back up
# (sealed) after a reboot and `vault unseal` reopens it from your laptop key as designed.
vault_start() {
  local host=$1
  ssh_box "$host" 'true'
  ssh_box "$host" 'bash -s' <<'EOF'
set -eu
umask 077                                   # owner-only files/dirs
command -v bao >/dev/null 2>&1 || { echo '{"error":"bao not installed"}'; exit 0; }
me=$(id -un)
cfgdir="$HOME/.config/devbox"
mkdir -p "$cfgdir/openbao-data"
cfg="$cfgdir/openbao.hcl"
if [ ! -f "$cfg" ]; then
  cat > "$cfg" <<HCL
storage "file" {
  path = "$cfgdir/openbao-data"
}
listener "tcp" {
  address     = "127.0.0.1:8200"
  tls_disable = true
}
disable_mlock = true
ui            = false
HCL
fi
# Install/refresh the systemd unit (idempotent: only rewrite + reload if changed).
baobin=$(command -v bao)
unit=/etc/systemd/system/devbox-vault.service
want="[Unit]
Description=devbox OpenBao vault (prod mode, localhost-only)
After=network-online.target
Wants=network-online.target

[Service]
User=$me
ExecStart=$baobin server -config=$cfg
Restart=on-failure
RestartSec=2
StandardOutput=append:$cfgdir/openbao.log
StandardError=append:$cfgdir/openbao.log

[Install]
WantedBy=multi-user.target"
if [ "$(sudo cat "$unit" 2>/dev/null || true)" != "$want" ]; then
  printf '%s\n' "$want" | sudo tee "$unit" >/dev/null
  sudo systemctl daemon-reload
fi
sudo systemctl enable devbox-vault >/dev/null 2>&1 || true   # start sealed on every boot
export BAO_ADDR="http://127.0.0.1:8200"
# Ensure it's running under systemd. If a legacy nohup instance holds the port (older
# boxes), clear it first so systemd can bind — systemd then owns it across reboots.
if ! systemctl is-active --quiet devbox-vault; then
  pkill -f 'bao server' 2>/dev/null || true
  sleep 1
  sudo systemctl start devbox-vault || true
  for i in $(seq 1 30); do curl -fsS "$BAO_ADDR/v1/sys/seal-status" >/dev/null 2>&1 && break; sleep 0.5; done
fi
curl -fsS "$BAO_ADDR/v1/sys/seal-status" 2>/dev/null \
  || echo '{"error":"server not responding (check: journalctl -u devbox-vault, or '"$cfgdir"'/openbao.log)"}'
EOF
}

# Arm/refresh the auto-seal timer. No-op if AUTOSEAL_TTL is empty. Call after each unseal.
autoseal_arm() {
  local host=$1
  [ -n "${AUTOSEAL_TTL:-}" ] || return 0
  ensure_sealer_token "$host"
  ssh_box "$host" "AUTOSEAL_TTL='$AUTOSEAL_TTL' bash -s" <<'EOF'
set -eu
home="$HOME"; baobin="$(command -v bao)"
svc=/etc/systemd/system/devbox-vault-autoseal.service
tmr=/etc/systemd/system/devbox-vault-autoseal.timer
wantsvc="[Unit]
Description=devbox auto-seal the vault (TTL after unseal)
[Service]
Type=oneshot
User=$(id -un)
ExecStart=/bin/sh -c 'BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=\"\$(cat $home/.config/devbox/seal-token)\" exec $baobin operator seal'"
wanttmr="[Timer]
OnActiveSec=$AUTOSEAL_TTL
AccuracySec=1s"
changed=0
[ "$(sudo cat "$svc" 2>/dev/null || true)" = "$wantsvc" ] || { printf '%s\n' "$wantsvc" | sudo tee "$svc" >/dev/null; changed=1; }
[ "$(sudo cat "$tmr" 2>/dev/null || true)" = "$wanttmr" ] || { printf '%s\n' "$wanttmr" | sudo tee "$tmr" >/dev/null; changed=1; }
[ "$changed" = 0 ] || sudo systemctl daemon-reload
sudo systemctl restart devbox-vault-autoseal.timer    # (re)start the countdown from now
EOF
  log "auto-seal armed — vault re-seals ${AUTOSEAL_TTL} after unseal (timer reset now)"
}

# ---- machine identity (box-to-box SSH — spec A6) ----------------------------
# Every Linux box gets its OWN resident ed25519 keypair at ~/.ssh/id_ed25519: the box is
# the SSH *client* that drives other deployments (e.g. the win-test appliance), and an
# unattended run — a scheduled /win-test with no human logged in — has no forwarded agent
# to lean on. The key is generated ON the box (never a copy of a device key) and has NO
# passphrase (an unattended client has no keychain/human to unlock one); the compensating
# controls are scope + revocability — it grants only what explicitly authorizes its
# pubkey, and removing that pubkey from a target's authorized_keys revokes it.
# Idempotent (D3): generate only if absent; NEVER overwrite an existing key; re-derive a
# missing .pub from the private half. Lives in configure (not cloud-init) so both a
# fresh box (`up` runs configure) and an already-deployed box (its next configure/up)
# converge on it from one implementation.
ensure_machine_identity() {
  local host=$1
  log "ensuring machine SSH identity on $host (~/.ssh/id_ed25519)"
  ssh_box "$host" 'bash -s' <<'EOF'
set -eu
umask 077
mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
key="$HOME/.ssh/id_ed25519"
if [ ! -f "$key" ]; then
  ssh-keygen -q -t ed25519 -N '' -f "$key" -C "devbox-machine@$(hostname)"
  echo "machine-identity: generated $key (ed25519, no passphrase)"
elif [ ! -f "$key.pub" ]; then
  # -P '' supplies the (empty) passphrase non-interactively; a passphrase-protected
  # private key fails loudly here instead of hanging on a prompt.
  ssh-keygen -y -P '' -f "$key" > "$key.pub"
  echo "machine-identity: re-derived $key.pub from the existing private key"
else
  echo "machine-identity: $key already present -- leaving it untouched"
fi
chmod 600 "$key"; chmod 644 "$key.pub"   # assert perms even if the files pre-existed
EOF
}

# ---- admin user (hardware-key login + sudo; spec A7) --------------------------
# admin_box_script — print the script that, run as root on the box (as one piece of
# admin_root_script, below), makes the admin user
# exist exactly as configured. Idempotent: every file is rewritten only when it differs,
# and sshd is reloaded only when its config changed. It touches nothing of the login
# user's: no key, no sudo rule, no group.
#
# What it leaves on the box, all root-owned:
#   - the user, with a locked password (no password login, no `su` into it);
#   - /etc/sudoers.d/90-devbox-admin              passwordless sudo, checked by visudo first;
#   - /etc/ssh/authorized_keys.d/<admin>          its keys, where neither it nor the login
#                                                 user can add one;
#   - /etc/ssh/sshd_config.d/99-devbox-admin.conf a Match block for that user alone:
#     keys only from the file above, security-key types only, a touch on every login
#     (and the key's PIN, with ADMIN_KEY_PIN=1),
#     no forwarding of any kind.
# The sshd change is the risky part — a bad sshd config can lock everyone out — so it is
# applied in this order: write, `sshd -t`, confirm the login user's effective settings
# are byte-for-byte what they were, confirm the admin's are what was asked; any miss
# restores the previous file and fails. sshd is reloaded, never restarted, so open
# sessions stay up.
admin_box_script() {
  local keys; keys=$(admin_keys_lines) || die "admin keys invalid (see above)"
  [ -n "$keys" ] || die "no admin keys (ADMIN_PUBKEY_FILES in $CONF)"
  # Both names are validated by load_conf, and every key line by admin_key_line (each
  # starts with "restrict,"), so none can end the heredoc or break out of the quotes.
  printf "ADMIN='%s'\nLOGIN='%s'\n" "$ADMIN_USER" "$DEVBOX_USER"
  if [ "$ADMIN_KEY_PIN" = 1 ]; then echo "KEYRULE=verify-required"; else echo "KEYRULE=touch-required"; fi
  printf "KEYS=\$(cat <<'DEVBOX_ADMIN_KEYS'\n%s\nDEVBOX_ADMIN_KEYS\n)\n" "$keys"
  cat <<'EOF'
set -eu
[ "$(id -u)" = 0 ] || { echo "admin: this must run as root" >&2; exit 1; }
umask 022
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}

if ! id "$ADMIN" >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash "$ADMIN"
  echo "admin: created user $ADMIN"
fi
passwd -l "$ADMIN" >/dev/null      # no password: the security key is the only way in

t=$(mktemp); printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ADMIN" > "$t"
visudo -cf "$t" >/dev/null || { rm -f "$t"; echo "admin: sudo rule failed visudo's check" >&2; exit 1; }
if put /etc/sudoers.d/90-devbox-admin 0440 < "$t"; then echo "admin: installed the sudo rule"; fi
rm -f "$t"

install -d -o root -g root -m 0755 /etc/ssh/authorized_keys.d
if printf '%s\n' "$KEYS" | put "/etc/ssh/authorized_keys.d/$ADMIN" 0644; then
  echo "admin: installed $(printf '%s\n' "$KEYS" | grep -c .) key(s)"
fi

conf=/etc/ssh/sshd_config.d/99-devbox-admin.conf
want="# Managed by devbox configure -- the admin user's login rules. Do not edit.
Match User $ADMIN
    AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
    PubkeyAuthentication yes
    PubkeyAcceptedAlgorithms sk-ssh-ed25519@openssh.com,sk-ecdsa-sha2-nistp256@openssh.com
    PubkeyAuthOptions $KEYRULE
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AllowAgentForwarding no
    AllowTcpForwarding no
    X11Forwarding no"
if [ "$(cat "$conf" 2>/dev/null || true)" != "$want" ]; then
  mkdir -p /run/sshd                       # sshd -t/-T want it, even when no sshd is running
  effective() { sshd -T -C "user=$1,host=localhost,addr=127.0.0.1" 2>/dev/null | sort; }
  before=$(effective "$LOGIN")
  [ -n "$before" ] || { echo "admin: could not read sshd's current settings -- nothing changed" >&2; exit 1; }
  old=$(mktemp); had=0
  if [ -f "$conf" ]; then cp -p "$conf" "$old"; had=1; fi
  undo() {
    if [ "$had" = 1 ]; then install -o root -g root -m 0644 "$old" "$conf"; else rm -f "$conf"; fi
    rm -f "$old"
    echo "admin: $1 -- sshd config put back as it was, sshd not reloaded" >&2
    exit 1
  }
  printf '%s\n' "$want" | put "$conf" 0644 || true
  sshd -t 2>/dev/null || undo "sshd rejected the new config"
  [ "$(effective "$LOGIN")" = "$before" ] || undo "the new config would change $LOGIN's own login settings"
  now=$(effective "$ADMIN")
  printf '%s\n' "$now" | grep -qx "authorizedkeysfile /etc/ssh/authorized_keys.d/%u" || undo "the key file rule did not take effect for $ADMIN"
  printf '%s\n' "$now" | grep -qx "pubkeyauthoptions $KEYRULE"                       || undo "the $KEYRULE rule did not take effect for $ADMIN"
  printf '%s\n' "$now" | grep -qx "allowagentforwarding no"                          || undo "the no-forwarding rule did not take effect for $ADMIN"
  rm -f "$old"
  if systemctl is-active --quiet ssh; then systemctl reload ssh; fi   # reload: open sessions stay up
  echo "admin: sshd rules for $ADMIN installed"
fi

bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
owned_by_root() { [ "$(stat -c '%U:%G' "$1")" = root:root ]; }
check "admin user $ADMIN exists"            'id "$ADMIN"'
check "its password is locked"              '[ "$(passwd -S "$ADMIN" | cut -d" " -f2)" = L ]'
check "sudo rule valid and root-owned"      'visudo -cf /etc/sudoers.d/90-devbox-admin && owned_by_root /etc/sudoers.d/90-devbox-admin'
check "key file root-owned, not writable by others" 'owned_by_root "/etc/ssh/authorized_keys.d/$ADMIN" && [ "$(stat -c %a "/etc/ssh/authorized_keys.d/$ADMIN")" = 644 ]'
check "sshd config valid"                   'sshd -t'
check "sshd reads $ADMIN keys only from the root-owned file" 'sshd -T -C "user=$ADMIN,host=localhost,addr=127.0.0.1" | grep -qx "authorizedkeysfile /etc/ssh/authorized_keys.d/%u"'
check "sshd demands $KEYRULE for $ADMIN" 'sshd -T -C "user=$ADMIN,host=localhost,addr=127.0.0.1" | grep -qx "pubkeyauthoptions $KEYRULE"'
[ "$bad" -eq 0 ] || { echo "admin: $bad check(s) FAILED" >&2; exit 1; }
EOF
}

# ---- operator tools (the box operates OTHER deployments) ---------------------
# The Linux box is the operator for the win-test appliance: both the /win-test runner
# (`az vm start` per run) and `devbox -p win-test up` run ON the box and need the Azure
# CLI. Ensure it's installed — Microsoft's apt repo, keyring fetched over TLS (same
# pattern as the gh install in cloud-init). Lives in configure, like the machine
# identity, so one implementation converges fresh AND already-deployed boxes; fast no-op
# once az is on PATH. `az login` stays manual/interactive (spec E6 spirit) — az's token
# cache appears only after the operator logs in, and is revocable in Azure AD.
operator_tools_script() {
  cat <<'EOF'
set -eu
command -v az >/dev/null 2>&1 && { echo "operator-tools: azure-cli already installed -- nothing to do"; exit 0; }
echo "operator-tools: installing azure-cli (Microsoft apt repo)"
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor | sudo tee /etc/apt/keyrings/microsoft.gpg >/dev/null
sudo chmod go+r /etc/apt/keyrings/microsoft.gpg
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ $codename main" \
  | sudo tee /etc/apt/sources.list.d/azure-cli.list >/dev/null
sudo apt-get update -qq
sudo apt-get install -y -qq azure-cli
command -v az >/dev/null 2>&1 || { echo "operator-tools: azure-cli install FAILED (az not on PATH)" >&2; exit 1; }
echo "operator-tools: installed $(az version --output tsv --query '"azure-cli"' 2>/dev/null || echo azure-cli)"
EOF
}

# ---- the root-owned part of configure (`devbox admin configure`) -------------
# configure has two parts. The ordinary part (os_configure) runs as the login user and
# only touches that user's home: anything it installs, a session on the box could have
# changed anyway. The root part is everything that user must not be able to change —
# system packages, the admin user's keys and login rules, and (as they are added) the
# root-owned helpers and their lists. It is one script, built here and run as root over
# the SSH connection (box_root): through the login user's sudo while that still exists,
# through the admin user and a touch of its security key once it does not.
#
# The script ends by recording its own fingerprint in /etc/devbox/admin-configure.sha256
# (root-owned, world-readable). The ordinary part compares that with what it would send
# now, so it can say "the root part is out of date" without needing root or a touch.
admin_root_body() {
  echo 'set -eu'
  echo '('; operator_tools_script; echo ')'
  if admin_enabled; then echo '('; admin_box_script; echo ')'; fi
  if vaultlock_enabled; then echo '('; vaultlock_box_script; echo ')'; fi
  if vaulthelper_enabled; then echo '('; vaulthelper_box_script; echo ')'; fi
  if vaulthelper_enabled; then echo '('; secretspush_gone_script; echo ')'; fi
  if deploycmd_enabled; then echo '('; deploycmd_box_script; echo ')'; fi
  if lockout_enabled; then echo '('; lockout_hygiene_script; echo ')'; fi
  # (loaded by the devbox command; a caller that sources the libraries one by one may leave it out)
  if declare -F housekeep_box_script >/dev/null; then echo '('; housekeep_box_script; echo ')'; fi
  if declare -F ghtoken_box_script >/dev/null; then echo '('; ghtoken_box_script; echo ')'; fi
}
admin_root_script() { # -> stdout: the body, then the lines that record its fingerprint
  local body hash
  body=$(admin_root_body) || die "could not build the root part of configure (see above)"
  hash=$(printf '%s\n' "$body" | sha256_stdin)
  printf '%s\n' "$body"
  printf 'install -d -o root -g root -m 0755 /etc/devbox\n'
  printf "echo '%s' > /etc/devbox/admin-configure.sha256\n" "$hash"
  printf 'chown root:root /etc/devbox/admin-configure.sha256; chmod 0644 /etc/devbox/admin-configure.sha256\n'
  printf 'echo "admin configure: done -- recorded as %s"\n' "$(printf '%s' "$hash" | cut -c1-12)"
}
admin_configure() {
  local host=$1 script
  script=$(admin_root_script) || exit 1
  log "configuring the root-owned part on $host (system packages$(admin_enabled && printf ", admin user '%s'" "$ADMIN_USER"))"
  printf '%s\n' "$script" | BOX_ROOT_FIRST=1 box_root "$host" \
    || die "the root-owned part failed on $host (see above) — the login user's own setup is untouched"
}
# True when the box's recorded fingerprint is not what admin_configure would send now.
admin_stale() {
  local host=$1 body want have
  body=$(admin_root_body 2>/dev/null) || return 0
  want=$(printf '%s\n' "$body" | sha256_stdin)
  have=$(ssh_box "$host" 'cat /etc/devbox/admin-configure.sha256 2>/dev/null' </dev/null 2>/dev/null || true)
  [ "$want" != "$have" ]
}

# ---- agent CLIs beyond Claude Code ------------------------------------------
# OpenRouter's Ori CLI (`ori`, whose native coding agent is Ori Code; it also launches
# claude/codex/opencode through OpenRouter). A default install on every Linux box, done
# by configure like the operator tools, so fresh and already-deployed boxes converge;
# fast no-op once ori is present. Installed per-user (no sudo needed) with OpenRouter's
# official installer into ~/.local/bin, which verifies the binary against the release's
# SHA256SUMS. ORI_TELEMETRY=0 turns off the installer's own install-ping. The installer
# also adds ~/.local/bin to PATH in ~/.bashrc/~/.profile (an `# >>> ori >>>` block) and,
# with the box's passwordless sudo, symlinks /usr/local/bin/ori (the root part of
# configure removes that link again: see lockout_hygiene_script). `ori login` stays
# manual/interactive, like `az login`. Upgrades are `ori update`, not configure.
ensure_ori() {
  local host=$1
  ssh_box "$host" 'bash -s' <<'EOF'
set -eu
if command -v ori >/dev/null 2>&1 || [ -x "$HOME/.local/bin/ori" ]; then
  echo "agent-clis: ori already installed -- nothing to do"; exit 0
fi
echo "agent-clis: installing ori (OpenRouter installer)"
curl -fsSL --proto '=https' --retry 3 https://openrouter.ai/labs/ori/install.sh \
  | ORI_INSTALL_DIR="$HOME/.local/bin" ORI_TELEMETRY=0 bash
[ -x "$HOME/.local/bin/ori" ] || { echo "agent-clis: ori install FAILED (no ~/.local/bin/ori)" >&2; exit 1; }
echo "agent-clis: installed $(ORI_NO_UPDATE_CHECK=1 "$HOME/.local/bin/ori" --version 2>/dev/null || echo ori)"
EOF
}

# ensure_git_https HOST — where the login user has a GitHub sign-in of its own (gh), every
# git@github.com address is fetched and pushed over https with it. A box that is locked
# out has no forwarded agent, and its own key is a deploy key for one repository, so an
# ssh address in a checkout, a worktree or a kit's settings (kit.json) would fail there.
# The one exception is the devbox repository itself, which the box reads with that key:
# it must not depend on a sign-in that is later narrowed or removed.
# Nothing is changed on a box with no gh sign-in (an appliance): it has only the agent.
ensure_git_https() {
  local host=$1
  ssh_box "$host" 'bash -s' <<EOF
set -eu
# (A sign-in of gh's own, or a token for an owner: devbox gh-token.)
tokens=0; for f in "\$HOME/.config/devbox/gh-tokens"/*; do [ ! -f "\$f" ] || tokens=1; done
command -v gh >/dev/null 2>&1 && { [ "\$tokens" = 1 ] || gh auth status >/dev/null 2>&1; } || { echo "git-https: no gh sign-in here -- git addresses left as they are"; exit 0; }
own='$REPO_URL'
if [ "\$tokens" = 1 ] && [ -x /usr/local/bin/devbox-git-credential ]; then
  # By the repository's owner first; gh's own sign-in, while there is one, after it.
  git config --global credential.https://github.com.useHttpPath true
  git config --global --replace-all credential.https://github.com.helper ""
  git config --global --add credential.https://github.com.helper /usr/local/bin/devbox-git-credential
  git config --global --add credential.https://github.com.helper "!/usr/bin/gh auth git-credential"
else
  gh auth setup-git >/dev/null 2>&1 || true
fi
git config --global --replace-all 'url.https://github.com/.insteadOf' 'git@github.com:'
git config --global --add 'url.https://github.com/.insteadOf' 'ssh://git@github.com/'
case "\$own" in
  git@github.com:*) git config --global "url.\${own}.insteadOf" "\$own" ;;   # the longer match wins: this one stays ssh
esac
echo "git-https: git@github.com addresses go over https with gh's sign-in (the devbox repository keeps its own key)"
EOF
}

# os_configure HOST — ensure the machine identity + operator tools + agent CLIs, clone/pull the repo
# over the forwarded agent, install the config, and verify the toolchain + guard. The
# host-key pin happens in common before this call.
os_configure() {
  local host=$1
  ensure_machine_identity "$host"
  ensure_git_https "$host"
  log "ensuring agent CLIs on $host (ori)"
  ensure_ori "$host"
  login_fwd_opts
  ssh "${LOGIN_OPTS[@]}" -p "$SSH_PORT" -o StrictHostKeyChecking=yes -o ConnectTimeout=15 \
      "$DEVBOX_USER@$host" "bash -s" <<EOF
set -euo pipefail
# GitHub's host keys were pre-seeded into /etc/ssh/ssh_known_hosts by cloud-init;
# require them (no TOFU) so a MITM on first clone can't harvest the forwarded agent (M3).
export GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=yes'
if [ -d "$REPO_DIR/.git" ]; then
  git -C "$REPO_DIR" fetch origin "$REPO_BRANCH" && git -C "$REPO_DIR" checkout "$REPO_BRANCH" && git -C "$REPO_DIR" pull --ff-only
else
  git clone --branch "$REPO_BRANCH" "$REPO_URL" "$REPO_DIR"
fi
sh "$REPO_DIR/claude-config/install.sh"
# One lasting path for the forwarded agent (~/.ssh/agent.sock), so a session that
# outlives a connection can push again once the operator is back.
sh "$REPO_DIR/deploy/shell/install-agent-sock.sh"
EOF
  log "verifying toolchain + guard"
  ssh_box "$host" "bash -s" <<'EOF'
set -u
ok=0; bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
check "git"     "git --version"
check "gh"      "gh --version"
check "node"    "node --version"
check "claude"  "claude --version"
check "az"      "command -v az"
check "ori"     "command -v ori || [ -x \"\$HOME/.local/bin/ori\" ]"
check "agent-sock line in ~/.bashrc" "grep -qF 'deploy/shell/agent-sock.sh' \"\$HOME/.bashrc\""
guard=$(printf '{"tool_input":{"command":"git push"}}' | node "$HOME/.claude/hooks/git-write-guard.js")
case "$guard" in *'"permissionDecision":"ask"'*) echo "  ok    git-write-guard fires" ;; *) echo "  FAIL  git-write-guard"; bad=$((bad+1)) ;; esac
[ "$bad" -eq 0 ] && echo "verify: all checks passed" || { echo "verify: $bad check(s) failed"; exit 1; }
EOF
}

# ---- test prerequisites (Layer B — spec T6) ----------------------------------
# What any project needs to run Docker-backed integration tests and Playwright /
# headless-Chromium tests on the box WITHOUT a per-project sudo step. Three parts, each
# idempotent on its own, all converged on every `up` and by the `toolchain` subcommand:
#   1. Docker Engine — Ubuntu's docker.io plus docker-buildx (the BuildKit client any
#      `DOCKER_BUILDKIT=1 docker build` needs), both from Ubuntu's archive: the one install
#      path, no docker-ce repo, never its docker-buildx-plugin. Enabled + started, and DEVBOX_USER added to the `docker` group. docker-group
#      membership is root-equivalent, so it goes to the box's single primary user only,
#      exactly like its passwordless sudo. Takes effect at the NEXT login (a fresh SSH
#      session — an already-open shell keeps its old group set).
#   2. The shared libraries headless Chromium needs — the apt set `playwright install-deps
#      chromium` would install (PLAYWRIGHT_CHROMIUM_DEPS below), so a project's own
#      `npx playwright install chromium` then works unprivileged (Node LTS is on the box).
#      No browser build is installed here: its version is pinned by each project's
#      Playwright package, so projects download their own into ~/.cache/ms-playwright.
#   3. An AppArmor profile granting `userns` to Playwright's Chromium binaries only.
#      Ubuntu 24.04 ships kernel.apparmor_restrict_unprivileged_userns=1, under which
#      Chromium can't create the user namespace its own sandbox needs and fails to launch.
#      The profile is the targeted fix: flags=(unconfined) + userns for the binaries under
#      the user's ~/.cache/ms-playwright and nothing else. It is a capability GRANT, not a
#      confinement profile. We never flip the sysctl (that weakens the whole box) and never
#      run Chromium with --no-sandbox. Installed only while the sysctl reads 1 (with it
#      at 0 nothing blocks the sandbox and the profile has nothing to grant).
#
# PLAYWRIGHT_CHROMIUM_DEPS = the `tools` + `chromium` package lists for 'ubuntu24.04-x64'
# (arm64 spreads the same list) in Playwright's registry source,
#   packages/playwright-core/src/server/registry/nativeDeps.ts  (main, 2026-09-12).
# Pinned here rather than running `npx playwright install-deps` on each converge: that
# would fetch an unpinned npm package every run and hand it sudo, while the apt list is
# deterministic and a dpkg check makes the re-run a fast no-op (same pattern as every
# other package this repo installs). If a newer Playwright adds a library, update the list.
PLAYWRIGHT_CHROMIUM_DEPS="xvfb fonts-noto-color-emoji fonts-unifont libfontconfig1 libfreetype6
  xfonts-cyrillic xfonts-scalable fonts-liberation fonts-ipafont-gothic fonts-wqy-zenhei
  fonts-tlwg-loma-otf fonts-freefont-ttf
  libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64
  libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libx11-6
  libxcb1 libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2"

# Rootless Docker (spec A16). Docker's own start script for a daemon that runs as the login
# user, inside a user namespace — root in a container is the login user on the box, so it
# opens nothing the login user could not already open. Vendored unchanged from
# moby/moby tag docker-v29.1.3, contrib/dockerd-rootless.sh (Apache-2.0), because Ubuntu's
# docker.io package does not ship it. sha256 8eb00d61b5e7…143c8a5 (checked by the tests).
ROOTLESS_SH="$SCRIPT_DIR/box/dockerd-rootless.sh"

# The part of the toolchain that needs root, as one script on stdout. It is delivered by
# box_root: the login user's sudo while it has it, the admin user (security key) after the
# lock-out. Nothing in it runs a file the login user can edit.
#   DOCKER_DEFAULT=system    plain `docker` talks to the system daemon (needs the docker group)
#   DOCKER_DEFAULT=rootless  plain `docker` talks to the login user's own rootless daemon
# Both daemons are installed either way; the setting only says which one a session gets.
docker_default() {
  : "${DOCKER_DEFAULT:=system}"
  case "$DOCKER_DEFAULT" in system|rootless) ;; *) die "DOCKER_DEFAULT must be 'system' or 'rootless', got '$DOCKER_DEFAULT'" ;; esac
}
toolchain_root_script() {
  docker_default
  [ -f "$ROOTLESS_SH" ] || die "missing $ROOTLESS_SH"
  printf "LOGIN='%s'\nPW_DEPS='%s'\nDOCKER_DEFAULT='%s'\n" "$DEVBOX_USER" "$(echo $PLAYWRIGHT_CHROMIUM_DEPS)" "$DOCKER_DEFAULT"
  cat <<'EOF'
set -eu
[ "$(id -u)" = 0 ] || { echo "toolchain: this must run as root" >&2; exit 1; }
umask 022
id "$LOGIN" >/dev/null 2>&1 || { echo "toolchain: no user $LOGIN on this box" >&2; exit 1; }
HOMEDIR=$(getent passwd "$LOGIN" | cut -d: -f6); LUID=$(id -u "$LOGIN")
pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1" 2>/dev/null; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}

# 1+2) packages: Docker Engine (+ buildx), what a rootless daemon needs beside it, and
#      the Chromium shared libraries — only what is missing; a converged box never
#      touches apt.
DOCKER_PKGS="docker.io docker-buildx rootlesskit uidmap slirp4netns"
missing_docker=""
for p in $DOCKER_PKGS; do pkg_installed "$p" || missing_docker="$missing_docker $p"; done
missing_pw=""
for p in $PW_DEPS; do pkg_installed "$p" || missing_pw="$missing_pw $p"; done
if [ -n "$missing_docker" ] || [ -n "$missing_pw" ]; then
  apt-get update -qq
  if [ -n "$missing_docker" ]; then
    echo "test-prereqs: installing Docker:$missing_docker"
    # shellcheck disable=SC2086  # intentional word-splitting of the package list
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $missing_docker
  fi
  if [ -n "$missing_pw" ]; then
    echo "test-prereqs: installing Playwright Chromium libs:$missing_pw"
    # --no-install-recommends is what `playwright install-deps` itself passes.
    # shellcheck disable=SC2086  # intentional word-splitting of the package list
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $missing_pw
  fi
  for p in $DOCKER_PKGS $PW_DEPS; do pkg_installed "$p" || { echo "test-prereqs: package $p still missing after install" >&2; exit 1; }; done
else
  echo "test-prereqs: Docker, the rootless pieces and Playwright Chromium libs already installed -- nothing to do"
fi

# 1a) The system daemon, on now and on every boot.
systemctl enable --now docker >/dev/null 2>&1 || { echo "test-prereqs: systemctl enable --now docker failed" >&2; exit 1; }
for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info >/dev/null 2>&1 || { echo "test-prereqs: docker daemon not answering (journalctl -u docker)" >&2; exit 1; }
if [ -e /etc/devbox/locked-out ]; then
  echo "test-prereqs: this box is locked out -- $LOGIN stays out of the docker group"
elif id -nG "$LOGIN" | tr ' ' '\n' | grep -qx docker; then
  echo "test-prereqs: $LOGIN already in the docker group"
else
  usermod -aG docker "$LOGIN"
  echo "test-prereqs: added $LOGIN to the docker group (root-equivalent) -- takes effect at the next login"
fi

# 1b) The rootless daemon: the login user's own, started with its login, stopped at its
#     last logout. Root owns the start script and the unit; the daemon itself has no more
#     rights than the login user.
grep -q "^$LOGIN:" /etc/subuid 2>/dev/null && grep -q "^$LOGIN:" /etc/subgid 2>/dev/null || {
  usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$LOGIN"
  echo "test-prereqs: gave $LOGIN a range of sub-ids for containers"
}
t=$(mktemp)
cat > "$t" <<'DEVBOX_ROOTLESS_SH'
EOF
  cat "$ROOTLESS_SH"
  cat <<'EOF'
DEVBOX_ROOTLESS_SH
if cmp -s "$t" /usr/local/bin/dockerd-rootless.sh 2>/dev/null; then rm -f "$t"
else install -o root -g root -m 0755 "$t" /usr/local/bin/dockerd-rootless.sh; rm -f "$t"; echo "test-prereqs: installed dockerd-rootless.sh"; fi
install -d -o root -g root -m 0755 /etc/systemd/user /etc/systemd/user/default.target.wants
put /etc/systemd/user/devbox-docker.service 0644 <<UNIT && echo "test-prereqs: installed the rootless Docker unit" || true
[Unit]
Description=devbox: Docker for $LOGIN without root (rootless)
Documentation=https://docs.docker.com/go/rootless/
ConditionUser=$LOGIN

[Service]
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/local/bin/dockerd-rootless.sh
ExecReload=/bin/kill -s HUP \$MAINPID
TimeoutSec=0
RestartSec=2
Restart=always
StartLimitBurst=3
StartLimitInterval=60s
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
Type=notify
NotifyAccess=all
KillMode=mixed

[Install]
WantedBy=default.target
UNIT
ln -sfn /etc/systemd/user/devbox-docker.service /etc/systemd/user/default.target.wants/devbox-docker.service

# 1c) What sshd sets for the login user's sessions (every kind: a shell, one command, an
#     editor), from a root-owned file. sshd obeys the first SetEnv line it meets and no
#     other, so both values are on one line, in one file:
#       DOCKER_HOST  which daemon plain `docker` talks to (with DOCKER_DEFAULT=rootless);
#       PATH         where that user's own tools are. A tool a project installs for the
#                    user alone (the .NET SDK in ~/.dotnet, what corepack and pip put in
#                    ~/.local/bin) is otherwise found only by a shell that read the user's
#                    startup files, and not by a program that starts a command (an agent's
#                    tool, a test runner). Those folders come LAST: a tool the box itself
#                    installs is never hidden by one in that home. For that user alone:
#                    the admin's and root's PATH hold nothing of that home.
#     The file is 95-devbox-docker.conf when the daemon is the rootless one (`devbox setup`
#     looks for it by that name), and 96-devbox-path.conf otherwise; never both.
#     sshd checks the config before it is used; a rejected one is taken back.
DCONF=/etc/ssh/sshd_config.d/95-devbox-docker.conf
PCONF=/etc/ssh/sshd_config.d/96-devbox-path.conf
mkdir -p /run/sshd
reload_ssh() { if systemctl is-active --quiet ssh; then systemctl reload ssh; fi; }
case "$HOMEDIR" in
  /*[!a-zA-Z0-9/._-]*|'') PATHSET=""; echo "test-prereqs: $LOGIN's home has a name SetEnv cannot carry -- its PATH is left as it is" >&2 ;;
  /*) PATHSET="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin:$HOMEDIR/.local/bin:$HOMEDIR/.dotnet:$HOMEDIR/.dotnet/tools"
      # A .NET SDK that is the login user's own (no system one) also needs its root named,
      # for the tools it installs. Never when the box has its own dotnet: that one stands.
      if [ ! -x /usr/bin/dotnet ] && [ ! -x /usr/local/bin/dotnet ] && [ -x "$HOMEDIR/.dotnet/dotnet" ]; then PATHSET="$PATHSET DOTNET_ROOT=$HOMEDIR/.dotnet"; fi ;;
  *) PATHSET="" ;;
esac
if [ "$DOCKER_DEFAULT" = rootless ]; then want=$DCONF; other=$PCONF; vars="DOCKER_HOST=unix:///run/user/$LUID/docker.sock${PATHSET:+ $PATHSET}"
else want=$PCONF; other=$DCONF; vars=$PATHSET; fi
old=$(mktemp); had=0; if [ -f "$want" ]; then cp -p "$want" "$old"; had=1; fi
oldother=$(mktemp); hadother=0; if [ -f "$other" ]; then cp -p "$other" "$oldother"; hadother=1; fi
changed=0
if [ -n "$vars" ]; then
  if put "$want" 0644 <<CONF
# Managed by devbox toolchain. Do not edit. (One SetEnv line: sshd obeys the first only.)
Match User $LOGIN
    SetEnv $vars
CONF
  then changed=1; fi
elif [ -f "$want" ]; then rm -f "$want"; changed=1
fi
if [ -f "$other" ]; then rm -f "$other"; changed=1; fi
if [ "$changed" = 1 ]; then
  if sshd -t 2>/dev/null; then
    reload_ssh
    if [ "$DOCKER_DEFAULT" = rootless ]; then echo "test-prereqs: plain 'docker' for $LOGIN means its own rootless daemon (new logins)"
    else echo "test-prereqs: plain 'docker' for $LOGIN means the system daemon (new logins)"; fi
    [ -z "$PATHSET" ] || echo "test-prereqs: $LOGIN's own tools (~/.local/bin, ~/.dotnet) are on the PATH of every new login, after the system's"
  else
    if [ "$had" = 1 ]; then install -o root -g root -m 0644 "$old" "$want"; else rm -f "$want"; fi
    if [ "$hadother" = 1 ]; then install -o root -g root -m 0644 "$oldother" "$other"; fi
    rm -f "$old" "$oldother"; echo "test-prereqs: sshd rejected the rule for $LOGIN's sessions -- put back as it was" >&2; exit 1
  fi
fi
rm -f "$old" "$oldother"

# 1e) pnpm and yarn for the login user, by corepack (it comes with Node): the stand-ins go
#     in that user's own ~/.local/bin, which needs no root and is on its PATH (above).
if command -v corepack >/dev/null 2>&1 && [ -n "$PATHSET" ]; then
  if ! runuser -u "$LOGIN" -- env HOME="$HOMEDIR" PATH="/usr/local/bin:/usr/bin:/bin:/snap/bin:$HOMEDIR/.local/bin" sh -c 'command -v pnpm' </dev/null >/dev/null 2>&1; then
    runuser -u "$LOGIN" -- env HOME="$HOMEDIR" sh -c 'cd "$HOME" && mkdir -p "$HOME/.local/bin" && corepack enable --install-directory "$HOME/.local/bin" pnpm yarn' </dev/null >/dev/null 2>&1 \
      && echo "test-prereqs: pnpm and yarn are in $HOMEDIR/.local/bin (corepack)" \
      || echo "test-prereqs: corepack could not put pnpm in $HOMEDIR/.local/bin -- a project that needs it says so" >&2
  fi
fi

# 3) AppArmor userns grant for Playwright's Chromium. Attachment covers both browser
#    layouts Playwright has shipped: chromium-NNNN/chrome-linux/chrome (older) and
#    chromium-NNNN/chrome-linux64/chrome + chromium_headless_shell-NNNN/
#    chrome-headless-shell-linux64/chrome-headless-shell (current). The grant is scoped to
#    the login user's cache.
restrict=$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo "")
if [ "$restrict" != "1" ]; then
  echo "test-prereqs: kernel.apparmor_restrict_unprivileged_userns=${restrict:-absent} -- Chromium's sandbox needs no AppArmor grant here; profile not installed"
elif ! command -v apparmor_parser >/dev/null 2>&1; then
  echo "test-prereqs: userns is restricted but apparmor_parser is missing -- cannot install the Playwright grant" >&2; exit 1
else
  prof=/etc/apparmor.d/playwright-chromium
  want="abi <abi/4.0>,
include <tunables/global>

# devbox (deploy/os/linux.sh) -- managed file, edits are overwritten on the next converge.
# Grants unprivileged user namespaces to Playwright's Chromium builds under this user's
# ~/.cache/ms-playwright, so Chromium's own sandbox can start while
# kernel.apparmor_restrict_unprivileged_userns=1 (the Ubuntu 24.04 default).
# flags=(unconfined) + userns only: a capability grant, NOT a confinement profile.
profile playwright-chromium $HOMEDIR/.cache/ms-playwright/chromium*/chrome*/{chrome,headless_shell,chrome-headless-shell} flags=(unconfined) {
  userns,

  # Site-specific additions and overrides. See local/README for details.
  include if exists <local/playwright-chromium>
}"
  if [ "$(cat "$prof" 2>/dev/null || true)" != "$want" ]; then
    printf '%s\n' "$want" > "$prof"
    chmod 0644 "$prof"
    apparmor_parser -r "$prof"       # load now; apparmor.service reloads /etc/apparmor.d on boot
    echo "test-prereqs: installed + loaded AppArmor profile playwright-chromium ($prof)"
  elif ! grep -q '^playwright-chromium ' /sys/kernel/security/apparmor/profiles; then
    apparmor_parser -r "$prof"
    echo "test-prereqs: AppArmor profile playwright-chromium was on disk but not loaded -- loaded it"
  else
    echo "test-prereqs: AppArmor profile playwright-chromium already loaded"
  fi
fi

# What only root can see, checked here; the rest is checked as the login user afterwards.
bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
owned_by_root() { [ "$(stat -c '%U:%G' "$1")" = root:root ] && [ -z "$(find "$1" -perm /022)" ]; }
check "docker daemon enabled"                         "systemctl is-enabled --quiet docker"
check "rootless start script and unit root-owned"     "owned_by_root /usr/local/bin/dockerd-rootless.sh && owned_by_root /etc/systemd/user/devbox-docker.service"
check "$LOGIN has sub-ids for containers"             "grep -q '^$LOGIN:' /etc/subuid && grep -q '^$LOGIN:' /etc/subgid"
check "sshd config valid"                             "sshd -t"
if [ "$DOCKER_DEFAULT" = rootless ]; then
  check "sshd points $LOGIN's docker at its own daemon" "sshd -T -C user=$LOGIN,host=localhost,addr=127.0.0.1 | grep -qix 'setenv DOCKER_HOST=unix:///run/user/$LUID/docker.sock'"
fi
if [ "$restrict" = "1" ]; then
  check "apparmor playwright-chromium loaded"         "grep -q '^playwright-chromium ' /sys/kernel/security/apparmor/profiles"
  # A SECOND profile attaching to the same binaries (e.g. a per-project one a test script
  # wrote) makes the attachment ambiguous: the kernel logs "conflicting profile
  # attachments", runs Chromium plain-unconfined, and the grant is lost -- the sandbox
  # fails exactly as if no profile existed.
  others=$(find /etc/apparmor.d -maxdepth 1 -type f ! -name playwright-chromium -exec grep -l 'ms-playwright' {} + 2>/dev/null || true)
  if [ -n "$others" ]; then
    echo "  FAIL  apparmor: only one profile attaches to ms-playwright (also: $(echo $others))"
    echo "        two matching profiles = 'conflicting profile attachments' -> Chromium runs without the userns grant."
    echo "        fix (as the admin): apparmor_parser -R <file> && rm <file>   (or park it: ln -s <file> /etc/apparmor.d/disable/)"
    bad=$((bad+1))
  else
    echo "  ok    apparmor: only one profile attaches to ms-playwright"
  fi
  check "apparmor lets rootlesskit make its namespace" "grep -q '^rootlesskit ' /sys/kernel/security/apparmor/profiles"
else
  echo "  skip  apparmor grants (userns not restricted on this box)"
fi
[ "$bad" -eq 0 ] || { echo "test-prereqs: $bad root-side check(s) failed" >&2; exit 1; }
EOF
}

install_test_prereqs() {
  local host=$1
  docker_default
  log "installing test prerequisites on $host (Docker Engine + buildx, a rootless daemon for $DEVBOX_USER, Playwright Chromium libs, AppArmor userns grant)"
  toolchain_root_script | BOX_ROOT_FIRST=1 box_root "$host" || die "the root part of the toolchain failed on $host (see above)"
  # Verify in a NEW login: group membership and sshd's DOCKER_HOST are both decided at
  # login, so the shared login is closed first and this is what the next session gets.
  login_close "$host"
  log "verifying test prerequisites as $DEVBOX_USER"
  ssh_box "$host" "PW_DEPS='$(echo $PLAYWRIGHT_CHROMIUM_DEPS)' DOCKER_DEFAULT='$DOCKER_DEFAULT' bash -s" <<'EOF'
set -u
bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
pw_libs_ok() { local p; for p in $PW_DEPS; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || return 1; done; }
own="unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock"
# A login that began before the unit existed has not started it; one that begins later does.
systemctl --user daemon-reload >/dev/null 2>&1 || true
systemctl --user start devbox-docker.service >/dev/null 2>&1 || true
for _ in $(seq 1 30); do DOCKER_HOST=$own docker info >/dev/null 2>&1 && break; sleep 1; done
is_rootless() { docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; }
check "rootless docker answers (no root, no docker group)" "DOCKER_HOST=$own is_rootless"
check "a container runs on it"                             "DOCKER_HOST=$own docker run --rm --pull=missing alpine:3.20 true"
if [ "$DOCKER_DEFAULT" = rootless ]; then
  check "plain 'docker' is the rootless daemon (new login)" "is_rootless"
elif [ -e /etc/devbox/locked-out ]; then
  echo "  note  plain 'docker' is the system daemon, which $(id -un) can no longer use -- set DOCKER_DEFAULT=rootless in the profile, then run toolchain again"
else
  check "plain 'docker' is the system daemon, without sudo (new login)" "docker info && ! is_rootless"
fi
check "docker buildx (BuildKit builds)"  "docker buildx version"
# (Asked in this login, which sshd made after the rule was written: PAM sets a PATH too,
# and this is the proof that sshd's own comes after it.)
check "this user's own tools are on the PATH of a new login" '! grep -qs "PATH=" /etc/ssh/sshd_config.d/95-devbox-docker.conf /etc/ssh/sshd_config.d/96-devbox-path.conf || case ":$PATH:" in *":$HOME/.local/bin:"*) true ;; *) false ;; esac'
n=0; for p in $PW_DEPS; do n=$((n+1)); done
check "playwright chromium libs ($n pkgs)" "pw_libs_ok"
if [ "$bad" -eq 0 ]; then
  echo "verify: all checks passed"
  echo "note: a project verifies the browser itself after 'npx playwright install chromium':"
  echo "      ~/.cache/ms-playwright/chromium-*/chrome-linux*/chrome --headless --no-first-run --disable-gpu --dump-dom about:blank  # must exit 0"
else
  echo "verify: $bad check(s) failed"; exit 1
fi
EOF
}

# ---- appliance layer (profiles that set CI_DIR — lin-test spec R/L) -----------
# What a Linux test appliance needs beyond the test prerequisites: the directory synced
# worktrees land in, owned by the login user, and a check that the tools a run leans on
# are really there (Node and corepack come from first boot; rsync and git carry the
# sync), plus PowerShell 7 for projects whose check runs *.ps1 scripts and Pester tests.
# pwsh is the `powershell` snap, as on the devbox (/snap/bin/pwsh, on PATH for ssh
# commands via /etc/environment).
# Also the .NET SDKs, for projects whose check is `dotnet test`: the newest patch of each
# SDK feature band in DOTNET_SDK_CHANNELS, all in ONE install root, /usr/share/dotnet,
# with /usr/bin/dotnet pointing there, so a single dotnet sees every one and each
# project's global.json picks its own. They are Microsoft's builds, put there by
# Microsoft's dotnet-install.sh: Ubuntu builds only the 10.0.1xx band (its archive and
# ppa:dotnet/backports alike), and Microsoft's package feed carries no .NET 10 for 24.04.
# Ubuntu's own .NET packages are removed, so there is no second root to shadow this one.
# A band is installed at its newest patch when the box is set up (`up`, `toolchain`) and
# moves only then; older patches stay and the newest wins. The list names SDK bands, not
# projects: when a project pins a new band, add the band. And the Docker images a check starts, pulled ahead (APPLIANCE_IMAGES), so a run
# does not spend its first minutes downloading a database. A pulled image is never
# pulled again, so name pinned tags: a moving tag like `2022-latest` stays at whatever it
# was on the day it was first pulled. Idempotent; a converged box changes nothing.
#
# APPLIANCE_IMAGES default: SQL Server 2022, for runegate's .NET tests, which start one
# container of it per test project. Pinned to a cumulative update; move it on purpose,
# together with the tag the project's own script names.
APPLIANCE_IMAGES_DEFAULT="mcr.microsoft.com/mssql/server:2022-CU28-GDR1-ubuntu-22.04"
# DOTNET_SDK_CHANNELS default: the 10.0 feature bands projects pin today — 10.0.1xx, the
# band a plain .NET 10 install gives, and 10.0.4xx, the newest.
DOTNET_SDK_CHANNELS_DEFAULT="10.0.1xx 10.0.4xx"
install_appliance_layout() {
  local host=$1 images img channels ch
  [ -n "${CI_DIR:-}" ] || return 0
  case "$CI_DIR" in /*) ;; *) die "CI_DIR must be an absolute path on a Linux appliance, got '$CI_DIR'" ;; esac
  case "$CI_DIR" in *[!a-zA-Z0-9/._-]*|*..*) die "CI_DIR has characters outside [a-zA-Z0-9/._-]: '$CI_DIR'" ;; esac
  images=${APPLIANCE_IMAGES-$APPLIANCE_IMAGES_DEFAULT}
  for img in $images; do
    case "$img" in -*|*[!a-zA-Z0-9/._:@-]*) die "APPLIANCE_IMAGES has a name outside [a-zA-Z0-9/._:@-]: '$img'" ;; esac
  done
  channels=${DOTNET_SDK_CHANNELS-$DOTNET_SDK_CHANNELS_DEFAULT}
  for ch in $channels; do
    [[ "$ch" =~ ^[0-9]+\.[0-9]+\.[0-9]xx$ ]] || die "DOTNET_SDK_CHANNELS names an SDK feature band like 10.0.4xx, not '$ch'"
  done
  log "ensuring the appliance work area on $host ($CI_DIR), the .NET SDKs and the pre-pulled images"
  ssh_box "$host" "CI_DIR='$CI_DIR' IMAGES='$(echo $images)' CHANNELS='$(echo $channels)' bash -s" <<'EOF'
set -eu
me=$(id -un)
sudo install -d -o "$me" -g "$me" -m 0755 "$CI_DIR"
install -d -m 0755 "$CI_DIR/.lin-test" "$CI_DIR/.lin-test/runs"
if snap list powershell >/dev/null 2>&1; then
  echo "appliance: powershell snap already installed"
else
  echo "appliance: installing PowerShell 7 (snap powershell --classic)"
  sudo snap install powershell --classic
fi
DOTNET_DIR=/usr/share/dotnet
# What Microsoft's builds need from the OS on 24.04. Installed by name, so they stay when
# Ubuntu's .NET packages, which pulled some of them in, are removed below.
need=""
for pkg in ca-certificates curl libc6 libgcc-s1 libicu74 liblttng-ust1t64 libssl3t64 libstdc++6 libunwind8 zlib1g; do
  dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || need="$need $pkg"
done
if [ -z "$need" ]; then
  echo "appliance: .NET's OS libraries already installed"
else
  echo "appliance: installing .NET's OS libraries:$need"
  sudo apt-get update -qq
  # shellcheck disable=SC2086
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $need
fi
# The SDKs first, so a failed download leaves the box as it was.
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL --retry 3 https://dot.net/v1/dotnet-install.sh -o "$installer" ||
  { echo "appliance: could not download dotnet-install.sh" >&2; exit 1; }
for ch in $CHANNELS; do
  # Resolves the band's newest patch, and says so when that one is already there.
  out=$(sudo bash "$installer" --channel "$ch" --install-dir "$DOTNET_DIR" --no-path 2>&1) ||
    { printf '%s\n' "$out" >&2; echo "appliance: dotnet-install.sh failed for .NET SDK $ch" >&2; exit 1; }
  echo "appliance: .NET SDK $ch:"
  printf '%s\n' "$out" | grep -i -E 'already installed|installed version|installation finished' |
    sed 's/^dotnet-install: */appliance:   /' || true
done
# Then Ubuntu's own .NET goes: a second install root would shadow this one.
ubuntu_dotnet=$(dpkg-query -W -f='${Package} ${Status}\n' 'dotnet*' 'aspnetcore*' 'netstandard*' 2>/dev/null |
                awk '/ install ok installed$/ {print $1}' | tr '\n' ' ')
if [ -n "$ubuntu_dotnet" ]; then
  echo "appliance: removing Ubuntu's .NET packages: $ubuntu_dotnet"
  # shellcheck disable=SC2086
  sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq $ubuntu_dotnet >/dev/null
fi
sudo ln -sfn "$DOTNET_DIR/dotnet" /usr/bin/dotnet
# Where an app host looks for .NET when DOTNET_ROOT is unset.
sudo install -d -m 0755 /etc/dotnet
echo "$DOTNET_DIR" | sudo tee /etc/dotnet/install_location >/dev/null
# sudo: images are the daemon's, whoever pulls them, and a login user added to the
# docker group in this same `up` does not have the group until its next login.
for img in $IMAGES; do
  if sudo docker image inspect "$img" >/dev/null 2>&1; then
    echo "appliance: image $img already pulled"
  else
    echo "appliance: pulling $img"
    sudo timeout 1800 docker pull -q "$img" || { echo "appliance: could not pull $img" >&2; exit 1; }
  fi
done
bad=0
check() { if eval "$2" >/dev/null 2>&1; then echo "  ok    $1"; else echo "  FAIL  $1"; bad=$((bad+1)); fi; }
check "work area $CI_DIR writable"   "test -w '$CI_DIR/.lin-test/runs'"
check "node"                         "node --version"
check "corepack"                     "corepack --version"
check "git"                          "git --version"
check "rsync"                        "rsync --version"
check "jq"                           "jq --version"
check "flock"                        "command -v flock"
check "pwsh"                         "pwsh -NoProfile -Command '\$PSVersionTable.PSVersion'"
check "dotnet is $DOTNET_DIR's"       "[ \"\$(readlink -f \"\$(command -v dotnet)\")\" = '$DOTNET_DIR/dotnet' ]"
check "no Ubuntu .NET package"        "! dpkg-query -W -f='\${Status}\\n' 'dotnet*' 'aspnetcore*' 'netstandard*' 2>/dev/null | grep -q 'install ok installed'"
# Each band is there, and a global.json pinning that band's first release finds it: the
# exact question `dotnet` answers for a project before running anything.
pin_resolves() {
  local d rc; d=$(mktemp -d)
  printf '{ "sdk": { "version": "%s", "rollForward": "latestPatch" } }\n' "$1" > "$d/global.json"
  (cd "$d" && dotnet --version) >/dev/null 2>&1; rc=$?
  rm -rf "$d"; return $rc
}
for ch in $CHANNELS; do
  band=${ch%xx}
  check ".NET SDK $ch in $DOTNET_DIR"  "dotnet --list-sdks | grep -q '^${band//./\\.}[0-9][0-9] \[$DOTNET_DIR/sdk\]'"
  check "global.json pin ${band}00 resolves" "pin_resolves '${band}00'"
done
for img in $IMAGES; do
  check "image $img"                 "sudo docker image inspect '$img'"
done
[ "$bad" -eq 0 ] && echo "verify: all checks passed" || { echo "verify: $bad check(s) failed"; exit 1; }
EOF
}

# install_idle_monitor HOST — the appliance's self-deallocation watcher (lin-test spec L).
# Only for profiles that OPT IN by setting IDLE_MINUTES — a workspace box must never turn
# itself off. Layers, each re-ensured on every call:
#   1+2. the VM's managed identity and its deallocate-only role (providers/azure.sh);
#   3.   the watcher (deploy/azure/idle-monitor.sh), its settings file, and a systemd
#        timer that runs it every five minutes. Each file is rewritten only when its
#        content differs, so a script edit or an IDLE_MINUTES change re-applies on the
#        next `up`/`toolchain` and a converged box is left alone.
install_idle_monitor() {
  local host=$1 script="$SCRIPT_DIR/azure/idle-monitor.sh"
  [ -n "${IDLE_MINUTES:-}" ] || return 0
  [ "$PROVIDER" = azure ] || die "IDLE_MINUTES is set, but self-deallocation is only implemented for PROVIDER=azure (profile '$DEVBOX_PROFILE' has $PROVIDER)"
  [ -n "${CI_DIR:-}" ] || die "IDLE_MINUTES is set but CI_DIR is not — the idle monitor reads the runner's lock and heartbeat under CI_DIR"
  case "$IDLE_MINUTES" in ''|*[!0-9]*) die "IDLE_MINUTES must be a whole number of minutes, got '$IDLE_MINUTES'" ;; esac
  [ -f "$script" ] || die "missing idle-monitor script: $script"
  az_ensure_self_deallocator
  log "installing idle-monitor on $host (deallocates after $IDLE_MINUTES idle minutes; checks every 5)"
  # The watcher travels on stdin; the remote command is inline so stdin stays free for it.
  ssh_box "$host" 'sudo install -d -m 0755 /usr/local/lib/devbox /etc/devbox && t=$(mktemp) && cat > "$t" && { sudo cmp -s "$t" /usr/local/lib/devbox/idle-monitor.sh || sudo install -m 0755 "$t" /usr/local/lib/devbox/idle-monitor.sh; }; rm -f "$t"' \
    < "$script" || die "could not install the idle-monitor script on $host"
  ssh_box "$host" "IDLE_MINUTES='$IDLE_MINUTES' STATE_DIR='$CI_DIR/.lin-test' bash -s" <<'EOF' || die "could not install the idle-monitor timer on $host"
set -eu
put() { # $1 = path, stdin = wanted content; rewrite only when it differs
  local t; t=$(mktemp); cat > "$t"
  if sudo cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  sudo install -m 0644 "$t" "$1"; rm -f "$t"; return 0
}
changed=0
put /etc/devbox/idle-monitor.env <<ENV && changed=1
IDLE_MINUTES=$IDLE_MINUTES
STATE_DIR=$STATE_DIR
ENV
put /etc/systemd/system/devbox-idle-monitor.service <<'UNIT' && changed=1
[Unit]
Description=devbox appliance idle monitor (deallocates the VM when no run is active)

[Service]
Type=oneshot
ExecStart=/usr/local/lib/devbox/idle-monitor.sh
UNIT
put /etc/systemd/system/devbox-idle-monitor.timer <<'UNIT' && changed=1
[Unit]
Description=Run the devbox appliance idle monitor every 5 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
[ "$changed" = 0 ] || sudo systemctl daemon-reload
sudo systemctl enable --now devbox-idle-monitor.timer >/dev/null 2>&1 || true   # judged by is-active below
systemctl is-active --quiet devbox-idle-monitor.timer || { echo "idle-monitor: timer is not active" >&2; exit 1; }
echo "  ok    idle-monitor timer active (IDLE_MINUTES=$IDLE_MINUTES, state $STATE_DIR)"
EOF
}

# ---- OS contract (called by lib/common.sh) ---------------------------------
os_render_firstboot()        { render_cloud_init; }
os_vault_start()             { vault_start "$1"; }
os_autoseal_arm()            { autoseal_arm "$1"; }
os_install_session_secrets() { install_session_secrets "$1"; }
os_admin_configure()         { admin_configure "$1"; }
os_admin_stale()             { admin_stale "$1"; }
# Linux's project toolchain layer = the general-purpose test prerequisites (Docker +
# Playwright Chromium libs + AppArmor grant), plus the work area on an appliance. Fast
# no-op once converged, so `up` runs it every time, and `toolchain` re-runs it on its own.
os_install_toolchain()       { install_test_prereqs "$1"; install_appliance_layout "$1"; }
# The self-deallocation idle-monitor: appliance profiles only (IDLE_MINUTES set); a no-op
# for every workspace.
os_install_idle_monitor()    { install_idle_monitor "$1"; }
