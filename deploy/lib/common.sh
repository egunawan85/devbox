# common.sh — the generic (provider- and OS-agnostic) layer of the devbox CLI.
# Sourced by the `devbox` entrypoint. Holds helpers, profile/conf resolution, the
# orchestration subcommands, and the vault HTTP-API flow. Provider-specific code
# (DigitalOcean/Azure) lives under providers/, OS-specific code (Linux/Windows) under
# os/ — both are sourced by load_conf once the profile's PROVIDER/OS are known.
#
# Relies on SCRIPT_DIR being set by the entrypoint before this file is sourced.

# ---- profile + conf resolution ------------------------------------------
# A profile names a target (a DEPLOYMENT: its config + provider + OS). It's a deployment name,
# NOT an OS name -- the OS is a field inside the conf (OS=linux|windows). Profile <p> reads
# deploy/targets/<p>.conf; the default profile is 'default' (bare `devbox` == `-p default`).
# DEVBOX_CONF overrides the path outright. A legacy deploy/devbox.conf is still honored.
DEVBOX_PROFILE="${DEVBOX_PROFILE:-default}"

resolve_conf() {
  case "$DEVBOX_PROFILE" in
    ''|*[!a-zA-Z0-9._-]*) die "invalid profile name: '$DEVBOX_PROFILE' (use letters/digits/._-)" ;;
  esac
  if [ -n "${DEVBOX_CONF:-}" ]; then
    CONF=$DEVBOX_CONF
  else
    CONF=$SCRIPT_DIR/targets/$DEVBOX_PROFILE.conf
    # Back-compat: the original single-box layout kept the default conf at deploy/devbox.conf.
    # Trailing `|| true`: when NEITHER conf exists this && chain returns 1, and under set -e
    # that killed the whole CLI here — before load_conf could print its actionable "no config
    # at ..." message (and even `devbox help` died silently on a fresh clone).
    [ -f "$CONF" ] || { [ "$DEVBOX_PROFILE" = default ] && [ -f "$SCRIPT_DIR/devbox.conf" ] && CONF=$SCRIPT_DIR/devbox.conf; } || true
  fi
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"; }
sha256_stdin() { # hex digest of stdin, on Linux (sha256sum) and macOS (shasum)
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

load_conf() {
  [ -f "$CONF" ] || die "no config at $CONF for profile '$DEVBOX_PROFILE' (copy deploy/targets/default.conf.example to deploy/targets/$DEVBOX_PROFILE.conf and edit)"
  # shellcheck disable=SC1090
  . "$CONF"
  # Provider/OS for this profile. Defaults keep the original linux profile working with a
  # devbox.conf that predates these keys (DigitalOcean + Linux). New profiles set them.
  : "${PROVIDER:=digitalocean}" "${OS:=linux}"
  case "$PROVIDER" in ''|*[!a-z]*) die "PROVIDER must be lowercase letters, got '$PROVIDER'";; esac
  case "$OS"       in ''|*[!a-z]*) die "OS must be lowercase letters, got '$OS'";; esac
  : "${DROPLET_NAME:?}" "${REGION:?}" "${SIZE:?}" "${IMAGE:?}" "${TAG:?}"
  : "${FIREWALL_NAME:?}" "${DEVBOX_USER:?}" "${SSH_PORT:?}" "${SSH_PUBKEY_FILES:?}"
  # CREDENTIAL_FREE=1 marks a box that must hold nothing of the operator's: `up` gives it
  # no clone of this repo, no Claude config, no forwarded agent and no vault — only the
  # first boot, the toolchain layer and (for an appliance) its idle monitor. Opt-in per
  # profile; every other profile is a workspace and behaves as it always has.
  : "${CREDENTIAL_FREE:=0}"
  case "$CREDENTIAL_FREE" in 0|1) ;; *) die "CREDENTIAL_FREE must be 0 or 1, got '$CREDENTIAL_FREE'";; esac
  if [ "$CREDENTIAL_FREE" = 1 ]; then
    # The Windows paths deliver their runner by pushing this repo to the box, so a
    # credential-free Windows box has no way to receive one yet.
    [ "$OS" = linux ] || die "CREDENTIAL_FREE=1 is only supported with OS=linux (profile '$DEVBOX_PROFILE' has OS=$OS)"
  else
    : "${REPO_URL:?}" "${REPO_BRANCH:?}" "${REPO_DIR:?}"
  fi
  # Validate the values that get interpolated into sed/ssh/cloud-init (guards L1).
  case "$SSH_PORT" in ''|*[!0-9]*) die "SSH_PORT must be numeric, got '$SSH_PORT'";; esac
  [ "$SSH_PORT" -ge 1 ] && [ "$SSH_PORT" -le 65535 ] || die "SSH_PORT out of range"
  case "$DEVBOX_USER" in ''|*[!a-zA-Z0-9_-]*) die "DEVBOX_USER has invalid chars: '$DEVBOX_USER'";; esac
  # Admin user (spec A7): a second login that holds sudo and is reached only with a
  # hardware security key. Opt-in per profile: on when ADMIN_PUBKEY_FILES names its keys
  # (`devbox setup` enrols them and writes both lines).
  : "${ADMIN_USER:=ghost}" "${ADMIN_PUBKEY_FILES:=}"
  # ADMIN_KEY_PIN=1 also demands the security key's own PIN on every login (so a found or
  # borrowed key is not enough); 0, the default, asks for the touch alone. Keys are made
  # for one or the other, so changing it means enrolling them again.
  : "${ADMIN_KEY_PIN:=0}"
  case "$ADMIN_KEY_PIN" in 0|1) ;; *) die "ADMIN_KEY_PIN must be 0 or 1, got '$ADMIN_KEY_PIN'";; esac
  case "$ADMIN_USER" in ''|*[!a-z0-9_-]*|[!a-z_]*) die "ADMIN_USER has invalid chars: '$ADMIN_USER' (lowercase letters/digits/_-, starting with a letter)";; esac
  [ "$ADMIN_USER" != "$DEVBOX_USER" ] && [ "$ADMIN_USER" != root ] \
    || die "ADMIN_USER must be a user of its own — not '$DEVBOX_USER' (the login user) and not root"
  # Vault defaults (used by `up` and `vault …`).
  : "${VAULT_MOUNT:=secret}"
  # The locked vault (spec A8, lib/vaultlock.sh). VAULT_ADMIN_PUBKEY_FILE is the public
  # half of the key the laptop's vault commands use once `vault migrate` has moved OpenBao
  # out of the login user's reach; on a Mac it is a Secure Enclave key served by the
  # Touch ID agent at TOUCHID_AGENT_SOCK (Secretive). Empty = this profile does not use it.
  : "${VAULT_ADMIN_PUBKEY_FILE:=}"
  : "${TOUCHID_AGENT_SOCK:=$HOME/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh}"
  # macOS's own provider for Touch ID keys made with `sc_auth` (what `devbox setup` makes).
  : "${TOUCHID_SK_PROVIDER:=/usr/lib/ssh-keychain.dylib}"
  # Touch ID login (spec A10). LOGIN_PUBKEY_FILE is the public half of the key this CLI
  # logs in to the box with as DEVBOX_USER — on a Mac a Secure Enclave key served by the
  # same Touch ID agent. One login is then shared by every command for LOGIN_REUSE seconds
  # after the last one ends, so a burst of commands asks for one touch. The key is also
  # added to SSH_PUBKEY_FILES, so a box created later accepts it from its first boot.
  # Empty = log in with whatever key ssh picks, as before.
  : "${LOGIN_PUBKEY_FILE:=}" "${LOGIN_REUSE:=120}"
  case "$LOGIN_REUSE" in ''|*[!0-9]*) die "LOGIN_REUSE must be a number of seconds, got '$LOGIN_REUSE'";; esac
  [ "$LOGIN_REUSE" -ge 10 ] && [ "$LOGIN_REUSE" -le 3600 ] || die "LOGIN_REUSE must be between 10 and 3600 seconds, got '$LOGIN_REUSE'"
  if [ -n "$LOGIN_PUBKEY_FILE" ]; then
    case " $SSH_PUBKEY_FILES " in *" $LOGIN_PUBKEY_FILE "*) ;; *) SSH_PUBKEY_FILES="$SSH_PUBKEY_FILES $LOGIN_PUBKEY_FILE" ;; esac
  fi
  # All sensitive per-deployment state lives OUTSIDE the repo, in a per-PROFILE home under
  # ~/.config/devbox/<profile>/. Rationale: (1) plaintext secrets + unseal keys are never in the
  # repo tree, so no gitignore gap can leak them; (2) each box gets its own files, so two boxes
  # never clobber each other's keys or validate each other's (OS-specific) manifest; (3) it's
  # independent of which checkout you run from. Override any of these in the conf if needed.
  DEVBOX_HOME="${DEVBOX_HOME:-$HOME/.config/devbox/$DEVBOX_PROFILE}"
  : "${SECRETS_DIR:=$DEVBOX_HOME/secrets}"          # one <project>.env per project
  : "${SECRETS_MAP:=$DEVBOX_HOME/secrets.map}"      # session-secrets manifest (OS-specific dests)
  VAULT_KEYS_FILE="${VAULT_KEYS_FILE:-$DEVBOX_HOME/vault-keys.json}"  # this box's unseal key + root token
  # Optional: auto-seal TTL. If set (systemd duration, e.g. 5min), the vault re-seals that
  # long after each unseal — a hard timer, reset on every unseal. Empty = off (stay unsealed).
  : "${AUTOSEAL_TTL:=}"
  # Alphanumeric only (e.g. 300, 5min, 1h) — it's interpolated into a systemd unit, so no
  # spaces/specials. Empty = off. systemd validates the actual duration when it loads.
  case "$AUTOSEAL_TTL" in
    *[!0-9a-zA-Z]*) die "AUTOSEAL_TTL invalid: '$AUTOSEAL_TTL' (single token like 300, 5min, 1h)" ;;
  esac
  # Provisioning resilience (bad-VM detector). DigitalOcean occasionally hands you a
  # droplet that boots "active" but is wedged at the hypervisor (no ping, no SSH, console
  # won't attach) — not a config problem. These knobs let `up` detect that fast (via a
  # scoped ICMP liveness probe) and recreate on a fresh host instead of a long timeout.
  : "${LIVENESS_PROBE:=on}"        # on|off — temporarily allow ICMP from your IP to probe liveness
  : "${LIVENESS_TIMEOUT:=240}"     # secs: no ping AND no SSH within this => declare bad VM
  : "${READINESS_TIMEOUT:=1200}"   # secs: overall budget for cloud-init to finish the install
  : "${PROVISION_ATTEMPTS:=2}"     # total create attempts (>1 => auto-recreate on a bad VM)
  : "${PROBE_INTERVAL:=10}"        # secs between probes
  : "${DEATH_STREAK:=6}"           # consecutive missed pings (after being alive) => died mid-install
  # Source this profile's provider + OS modules (names validated above, lowercase only).
  # Done here so every subcommand has the prov_*/os_* contract available after load_conf.
  if [ -z "${_MODULES_LOADED:-}" ]; then
    local provmod="$SCRIPT_DIR/providers/$PROVIDER.sh" osmod="$SCRIPT_DIR/os/$OS.sh"
    [ -f "$provmod" ] || die "no provider module for PROVIDER='$PROVIDER' ($provmod)"
    [ -f "$osmod" ]   || die "no OS module for OS='$OS' ($osmod)"
    # shellcheck disable=SC1090
    . "$provmod"; . "$osmod"; _MODULES_LOADED=1
  fi
}

# ---- Touch ID login (spec A10) ------------------------------------------------
# login_key_line FILE — the one public key in FILE as an authorized_keys line, checked.
login_key_line() {
  local f=$1 line
  [ -f "$f" ] || die "login key $f is missing (LOGIN_PUBKEY_FILE in $CONF) — run '$(basename "$0") setup'"
  [ "$(grep -c . "$f")" = 1 ] || die "login key $f must hold exactly one public key"
  line=$(awk 'NF { print $1, $2; exit }' "$f")
  case "$line" in
    "ecdsa-sha2-nistp256 "*|"ssh-ed25519 "*|"ssh-rsa "*|"sk-ssh-ed25519@openssh.com "*|"sk-ecdsa-sha2-nistp256@openssh.com "*) ;;
    *) die "login key $f is not a public key of a type this accepts" ;;
  esac
  case "${line#* }" in ''|*[!A-Za-z0-9+/=]*) die "login key $f does not look like a public key" ;; esac
  printf '%s devbox-touch-login\n' "$line"
}

# login_opts HOST — fill LOGIN_OPTS with the ssh options for a login as DEVBOX_USER, and
# make sure the shared login is up. With no LOGIN_PUBKEY_FILE it is empty and nothing
# happens. Otherwise: one background ssh connection, authenticated with the Touch ID key
# (one touch), carries every later command; it closes LOGIN_REUSE seconds after the last
# of them ends. It never forwards an agent (see login_fwd_opts).
# Expand as ${LOGIN_OPTS[@]+"${LOGIN_OPTS[@]}"} (bash 3.2 with `set -u`).
LOGIN_OPTS=()
login_id_opts() {   # the identity half: which key, and from where
  local pub=$LOGIN_PUBKEY_FILE
  [ -f "$pub" ] || die "login key $pub is missing (LOGIN_PUBKEY_FILE in $CONF) — run '$(basename "$0") setup'"
  if [ -f "${pub%.pub}" ] && [ "${pub%.pub}" != "$pub" ]; then
    # A key file beside the public half. (Not IdentityAgent=none: ssh then drops forwarding
    # too.) An sk- key made by `devbox setup` is a handle to a Secure Enclave key: macOS's
    # own provider signs with it, after a touch. Anything else is a plain key, no Touch ID.
    LOGIN_OPTS=(-i "${pub%.pub}" -o IdentitiesOnly=yes)
    case "$(awk '{ print $1; exit }' "$pub")" in
      sk-*) [ ! -f "$TOUCHID_SK_PROVIDER" ] || LOGIN_OPTS=("${LOGIN_OPTS[@]}" -o "SecurityKeyProvider=$TOUCHID_SK_PROVIDER") ;;
    esac
  else
    [ -S "$TOUCHID_AGENT_SOCK" ] || die "the Touch ID key agent is not running ($TOUCHID_AGENT_SOCK) — open Secretive, or run: $(basename "$0") setup"
    LOGIN_OPTS=(-i "$pub" -o "IdentityAgent=$TOUCHID_AGENT_SOCK" -o IdentitiesOnly=yes)
  fi
}
login_opts() {
  LOGIN_OPTS=()
  [ -n "$LOGIN_PUBKEY_FILE" ] || return 0
  local host=$1 cp="$HOME/.ssh/dbx-l-%C"
  login_id_opts
  # ssh keeps the first value it is given for an option, so the line that starts the
  # shared login names ControlMaster before these do.
  LOGIN_OPTS=("${LOGIN_OPTS[@]}" -o "ControlPath=$cp" -o ControlMaster=no)
  ssh "${LOGIN_OPTS[@]}" -p "$SSH_PORT" -O check "$DEVBOX_USER@$host" >/dev/null 2>&1 && return 0
  ( umask 077; mkdir -p "$HOME/.ssh" )
  # macOS's own prompt names only its helper ("ctkcard"), so say here what is asking.
  [ -f "${LOGIN_PUBKEY_FILE%.pub}" ] && case "$(awk '{ print $1; exit }' "$LOGIN_PUBKEY_FILE")" in sk-*) ;; *) false ;; esac \
    && printf 'Touch ID: devbox is logging in to %s as %s\n' "$host" "$DEVBOX_USER" >&2
  ssh -f -N -a -p "$SSH_PORT" \
      -o ControlMaster=yes -o "ControlPersist=$LOGIN_REUSE" \
      "${LOGIN_OPTS[@]}" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
      "$DEVBOX_USER@$host" </dev/null >/dev/null
}

# login_fwd_opts — fill LOGIN_OPTS for a session that forwards the operator's agent to the
# box (`devbox ssh`, and the repo pull in configure). With no LOGIN_PUBKEY_FILE that is
# plain -A. With one, the session gets a connection of its own (one more touch) rather
# than the shared login: sshd keeps a forwarded agent open for as long as the connection
# lives, so forwarding over the shared one would leave the agent reachable on the box
# after the session ended. What is forwarded is the operator's ordinary agent — never
# the Touch ID agent.
login_fwd_opts() {
  LOGIN_OPTS=(-A)
  [ -n "$LOGIN_PUBKEY_FILE" ] || return 0
  login_id_opts
  if [ -n "${SSH_AUTH_SOCK:-}" ]; then
    LOGIN_OPTS=(-o "ForwardAgent=$SSH_AUTH_SOCK" "${LOGIN_OPTS[@]}" -o ControlPath=none)
  else
    LOGIN_OPTS=(-a "${LOGIN_OPTS[@]}" -o ControlPath=none)
  fi
}

# login_enroll PUBFILE — on a box that exists: add the key to the login user's
# authorized_keys over today's login, then prove a login with it and nothing else.
# Prints "nobox" when there is no box yet, "ok" when proven; fails otherwise.
# Call in a subshell, after load_conf, with LOGIN_PUBKEY_FILE still empty.
login_enroll() {
  local pub=$1 ip line
  line=$(login_key_line "$pub")
  ip=$(prov_ip 2>/dev/null || true)
  [ -n "$ip" ] || { echo nobox; return 0; }
  printf '%s\n' "$line" | ssh_box "$ip" '
    set -e; umask 077; mkdir -p "$HOME/.ssh"; f="$HOME/.ssh/authorized_keys"; touch "$f"
    IFS= read -r line; blob=${line#* }; blob=${blob%% *}
    grep -qF -- "$blob" "$f" || printf "%s\n" "$line" >> "$f"' >&2 || return 1
  LOGIN_PUBKEY_FILE=$pub
  login_id_opts
  ssh -a -p "$SSH_PORT" "${LOGIN_OPTS[@]}" -o ControlPath=none -o PreferredAuthentications=publickey \
      -o StrictHostKeyChecking=yes -o ConnectTimeout=10 "$DEVBOX_USER@$ip" 'exit 0' </dev/null >&2 || return 1
  echo ok
}

# login_close HOST — end the shared login now instead of waiting out LOGIN_REUSE.
login_close() {
  [ -n "$LOGIN_PUBKEY_FILE" ] || return 0
  ssh -o "ControlPath=$HOME/.ssh/dbx-l-%C" -p "$SSH_PORT" -O exit "$DEVBOX_USER@$1" >/dev/null 2>&1 || true
}

# NON-forwarded ssh (no -A). Used to wait/verify/pin the host key, so the agent is
# never exposed to an unverified host on first contact (M2). accept-new pins the key
# on first use, then refuses a changed key thereafter.
ssh_box() {
  local ip=$1; shift
  login_opts "$ip" || return 255
  # -a: "non-forwarded" must not depend on the operator's own ssh config (a ForwardAgent
  # yes under Host * would otherwise hand the agent to every box this reaches, a
  # credential-free appliance included).
  ssh -a -p "$SSH_PORT" ${LOGIN_OPTS[@]+"${LOGIN_OPTS[@]}"} \
      -o StrictHostKeyChecking=accept-new \
      -o ConnectTimeout=10 \
      "$DEVBOX_USER@$ip" "$@"
}


# ---- subcommands -----------------------------------------------------------

cmd_render() { load_conf; os_render_firstboot; }

# Wait until the box reports ready (OS-defined readiness), up to READINESS_TIMEOUT. No
# provider liveness probe here — that runs only during provisioning (prov_provision).
wait_box_ready() {
  local ip=$1 t0=$SECONDS
  log "waiting for $ip:$SSH_PORT to finish first-boot setup"
  while :; do
    os_box_ready "$ip" && { log "box is ready"; return 0; }
    [ $((SECONDS - t0)) -ge "$READINESS_TIMEOUT" ] && return 1
    sleep "$PROBE_INTERVAL"
  done
}

cmd_status() { load_conf; prov_ready; prov_status; }

cmd_down() {
  load_conf; prov_ready
  local yes=0; [ "${1:-}" = "--yes" ] && yes=1
  local ip; ip=$(prov_ip)
  [ -n "$ip" ] || log "no box named '$DROPLET_NAME' to destroy"
  if [ "$yes" -ne 1 ]; then
    printf 'Destroy box "%s" (%s) and firewall "%s"? [y/N] ' \
      "$DROPLET_NAME" "${ip:-none}" "$FIREWALL_NAME" >&2
    ans=$(read_typed); case "$ans" in y|Y|yes) ;; *) die "aborted" ;; esac
  fi
  prov_destroy "$ip"
  # What this machine noted of that box (its admin was reached, its vault is locked) is
  # kept: a destroy that failed is not told apart from one that went through, and for a
  # box that is still there those notes are what keeps root work and the vault's key from
  # the login user. They are in the way only when a new box takes the same address.
  if [ -n "$ip" ] && { box_fact admin "$ip" || box_fact vault-locked "$ip"; }; then
    log "this machine still notes what it knew of $ip (its admin was reached, or its vault locked). If a new box ever takes that address, remove: $(dirname "$(box_fact_file admin "$ip")")/*.$ip"
  fi
}

# ---- preflight (operator-side prerequisites) --------------------------------
# Loud, actionable check of the operator's SSH key material BEFORE any provider call.
# The files in SSH_PUBKEY_FILES authorize login on the box; on a devbox operator (e.g.
# the Linux box standing up win-test) the default ~/.ssh/id_ed25519.pub is the box's
# machine identity, auto-provisioned by `configure` (os/linux.sh, spec A6). Without this
# check a missing key fails late inside the first-boot render — or not at all when the
# box already exists, leaving an appliance no unattended run can log in to.
# The provider-CLI leg (az/doctl on PATH + logged in) is NOT here: prov_ready already
# does it, and every mutating subcommand runs prov_ready.
preflight_identity() {
  local f
  for f in $SSH_PUBKEY_FILES; do
    [ -f "$f" ] || die "no SSH public key at $f (SSH_PUBKEY_FILES in $CONF).
       On a devbox this is auto-provisioned by 'devbox configure' run against it; create it by hand with:
         ssh-keygen -t ed25519 -N '' -f ${f%.pub}
       Then re-run. ('$(basename "$0") -p $DEVBOX_PROFILE doctor' checks all operator prereqs.)"
  done
}

# `devbox doctor` — check the operator-side prerequisites and report ok/FAIL lines (same
# style as the configure verify). Covers: the machine identity / pubkeys (unattended runs
# need a RESIDENT private key — an agent only helps interactive use), and the provider
# CLI + auth (via prov_ready, the existing dependency check). Touches no box and creates
# nothing; prov_ready itself may pin the subscription / persist its auth workaround, both
# idempotent (same as `status`). Exits non-zero if anything FAILs.
cmd_doctor() {
  load_conf
  local bad=0 f priv resident=0
  echo "doctor: profile '$DEVBOX_PROFILE' ($PROVIDER/$OS) — conf $CONF"
  for f in $SSH_PUBKEY_FILES; do
    if [ -f "$f" ]; then
      echo "  ok    pubkey $f"
    else
      echo "  FAIL  pubkey $f missing — auto-provisioned on a devbox by 'devbox configure'; by hand: ssh-keygen -t ed25519 -N '' -f ${f%.pub}"
      bad=$((bad+1))
    fi
    priv=${f%.pub}
    [ "$priv" != "$f" ] && [ -f "$priv" ] && resident=1
  done
  if [ "$resident" = 1 ]; then
    echo "  ok    resident private key (unattended SSH to other deployments will work)"
  elif ssh-add -l >/dev/null 2>&1; then
    echo "  warn  no resident private key; the ssh-agent has identities, so interactive use works — UNATTENDED runs will fail"
  else
    echo "  FAIL  no resident private key and no agent identities — this machine can't SSH anywhere; create one: ssh-keygen -t ed25519 -N '' -f \$HOME/.ssh/id_ed25519"
    bad=$((bad+1))
  fi
  # secrets.map (when present): every mapped project must resolve to exactly one local
  # secret file under SECRETS_DIR — catches a rename/reorg that leaves the box mapping
  # a project nothing loads anymore. (An ambiguous name die()s inside the subshell; its
  # message lands on stderr above the FAIL line.)
  if [ -f "$SECRETS_MAP" ]; then
    local proj dest rest sf
    while read -r proj dest rest || [ -n "$proj" ]; do
      case "$proj" in ''|\#*) continue ;; esac
      [ -n "${dest:-}" ] || continue
      if sf=$(secrets_file_for "$proj"); then
        echo "  ok    secrets.map '$proj' -> secrets/${sf#"$SECRETS_DIR/"}"
      else
        echo "  FAIL  secrets.map '$proj' has no file under $SECRETS_DIR (env mode: '$proj.env'; file mode: '$proj' itself — flat or foldered; folders join with dots)"
        bad=$((bad+1))
      fi
    done < "$SECRETS_MAP"
  fi
  # Subshell: prov_ready die()s on failure (its message lands on stderr above our verdict).
  if (prov_ready); then
    echo "  ok    provider CLI + auth ($PROVIDER)"
  else
    echo "  FAIL  provider CLI/auth ($PROVIDER) — see the error above"
    bad=$((bad+1))
  fi
  [ "$bad" -eq 0 ] && echo "doctor: all checks passed" || { echo "doctor: $bad check(s) failed"; exit 1; }
}

# For APPLIANCE profiles (CI_DIR set — e.g. win-test), write the runner contract: box
# identity + tunables the on-box runner (claude-config/scripts/win-test.sh) reads from
# ~/.config/devbox/<profile>/runner.env. Written on the machine that ran `up` — the
# appliance's operator (for win-test, the Linux devbox), which is exactly where the
# runner executes. Overwritten every `up` so a re-created appliance's fresh IP lands
# here. No-op for non-appliance profiles. Not a secret file, but DEVBOX_HOME is 0700
# state — keep the file 0600 like its siblings.
emit_runner_env() {
  local ip=$1
  [ -n "${CI_DIR:-}" ] || return 0
  # Appliance profiles are Azure (spec P1: Windows -> Azure): the runner starts the VM
  # via `az vm start -g RESOURCE_GROUP -n VM_NAME`, so both must be present.
  [ -n "${RESOURCE_GROUP:-}" ] || die "CI_DIR is set but RESOURCE_GROUP is empty — appliance profiles need the Azure resource group"
  umask 077; mkdir -p "$DEVBOX_HOME"
  cat > "$DEVBOX_HOME/runner.env" <<EOF
# Written by 'devbox -p $DEVBOX_PROFILE up' — box identity + tunables for the $DEVBOX_PROFILE
# runner (~/.claude/scripts/$DEVBOX_PROFILE.sh). Regenerated on every 'up'; edit the profile
# conf, not this file.
RESOURCE_GROUP=$RESOURCE_GROUP
VM_NAME=$DROPLET_NAME
SSH_HOST=$ip
SSH_PORT=$SSH_PORT
SSH_USER=$DEVBOX_USER
SUBSCRIPTION_ID=${SUBSCRIPTION_ID:-}
CI_DIR=$CI_DIR
CI_RETAIN_DAYS=${CI_RETAIN_DAYS:-14}
CI_MIN_FREE_GB=${CI_MIN_FREE_GB:-20}
IDLE_MINUTES=${IDLE_MINUTES:-20}
EOF
  chmod 600 "$DEVBOX_HOME/runner.env"
  log "wrote appliance runner config -> $DEVBOX_HOME/runner.env (read by /$DEVBOX_PROFILE)"
}

# One command, end to end: provision (if absent) -> configure -> vault ready -> load
# every .env under $SECRETS_DIR. Idempotent: re-running an existing box re-converges.
cmd_up() {
  load_conf
  secrets_need_open
  preflight_identity   # fail loud + early on missing key material, before any provider call
  prov_ready
  local ip
  if [ -n "$(prov_exists)" ]; then
    ip=$(prov_wait_ip) || die "box '$DROPLET_NAME' exists but has no public IP yet — wait a moment and re-run (NOT creating a duplicate)"
    log "box '$DROPLET_NAME' already exists at $ip"
    wait_box_ready "$ip" || die "existing box '$DROPLET_NAME' ($ip) is not becoming ready — it may be wedged; '$(basename "$0") down' then '$(basename "$0") up' to recreate"
  else
    prov_provision              # sets PROVISIONED_IP; auto-recreates on a bad VM; dies on failure
    ip="$PROVISIONED_IP"
  fi
  cmd_configure --host "$ip" --admin   # both parts: the login user's, then the root-owned one
  emit_runner_env "$ip"       # appliance profiles: write runner.env for the runner (no-op otherwise)
  if [ "$CREDENTIAL_FREE" = 1 ]; then
    log "profile '$DEVBOX_PROFILE' is credential-free — no vault, no secrets loaded"
  else
    VAULT_HOST="$ip"            # reuse this IP for the vault steps (no extra lookups)
    vault_bringup              # start OpenBao + init/unseal as needed
    vault_load_all             # push every $SECRETS_DIR .env
  fi
  os_install_toolchain "$ip" # Layer B: linux: test prerequisites (Docker + Playwright Chromium
                             # libs + AppArmor userns grant; fast no-op once converged);
                             # windows: project build stack (~20-30 min on a fresh box, skipped
                             # while the box's recorded toolchain.ps1 hash matches, re-applied
                             # automatically when the script changes)
  os_install_idle_monitor "$ip" # appliance profiles (IDLE_MINUTES set): identity + deallocate-only
                                # role + the box's self-deallocation watcher (win-test spec L)
  log "devbox ready — connect: $(basename "$0") ssh"
}

cmd_configure() {
  load_conf
  secrets_need_open   # configure reads secrets.map; a closed folder would look like "no map"
  local host="" with_admin=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) host=$2; shift 2 ;;
      --admin) with_admin=1; shift ;;
      --os)   [ "$2" = "$OS" ] || die "configure --os '$2' conflicts with profile '$DEVBOX_PROFILE' (OS=$OS) — use -p PROFILE to pick the target"; shift 2 ;;
      *) die "configure: unknown arg $1" ;;
    esac
  done
  if [ -z "$host" ]; then prov_ready; host=$(prov_ip); fi
  [ -n "$host" ] || die "no host — pass --host or provision first"
  # Pin the box host key WITHOUT forwarding the agent first, so the agent is never
  # exposed to an unverified host (M2). After this, -A uses strict verification.
  ssh_box "$host" 'exit 0'   # pin host key; 'exit 0' is a no-op in both bash and PowerShell
  if [ "$CREDENTIAL_FREE" = 1 ]; then
    # Nothing of the operator's goes on this box: no repo clone (which would forward the
    # agent to it), no Claude config, no session secrets. Its first boot and the toolchain
    # layer are the whole of its configuration.
    log "profile '$DEVBOX_PROFILE' is credential-free — host key pinned; no repo, config or secrets installed"
    return 0
  fi
  log "configuring $DEVBOX_USER@$host (clone/pull repo + install config)"
  os_configure "$host"                # OS-specific: clone/pull + install + verify
  os_install_session_secrets "$host"  # opt-in: only if a local secrets.map exists
  # The root-owned part (system packages, the admin user, root-owned helpers) is a
  # separate step — `configure --admin`, or `admin configure` on its own — because once
  # the login user has no sudo it needs a touch of the admin's security key. Without it,
  # say so when the box is behind, and only then.
  if declare -F os_admin_configure >/dev/null; then
    if [ "$with_admin" = 1 ]; then
      os_admin_configure "$host"
    elif os_admin_stale "$host"; then
      warn "the root-owned part of this box is out of date — apply it with: $(basename "$0") admin configure"
    fi
  fi
  log "done — connect with: $(basename "$0") ssh"
}

cmd_ssh() {
  load_conf
  local ip; ip=$(prov_ip 2>/dev/null || true)
  [ -n "$ip" ] || { prov_ready; ip=$(prov_ip); }
  [ -n "$ip" ] || die "no box named '$DROPLET_NAME'"
  # Pin the host key (no agent) before forwarding (M2); 'exit 0' is a cross-shell no-op.
  # With a Touch ID login key each connection is a touch, so skip it once the key is pinned.
  if [ -z "$LOGIN_PUBKEY_FILE" ] || ! ssh-keygen -F "[$ip]:$SSH_PORT" >/dev/null 2>&1; then
    ssh_box "$ip" 'exit 0'
  fi
  # A credential-free box never sees the operator's agent, interactive sessions included.
  if [ "$CREDENTIAL_FREE" = 1 ]; then
    login_opts "$ip"
    exec ssh -a -p "$SSH_PORT" ${LOGIN_OPTS[@]+"${LOGIN_OPTS[@]}"} -o StrictHostKeyChecking=yes "$DEVBOX_USER@$ip"
  fi
  login_fwd_opts
  exec ssh "${LOGIN_OPTS[@]}" -p "$SSH_PORT" -o StrictHostKeyChecking=yes "$DEVBOX_USER@$ip"
}

# ---- admin user (hardware-key login + sudo; spec A7) -------------------------
# The login user's sessions (AI sessions included) must not be able to become the admin.
# So the admin's keys are FIDO2 security keys: the private half never leaves the device,
# and every login needs a touch of the device (and its PIN, with ADMIN_KEY_PIN=1). Nothing a session on the box can
# reach — the forwarded agent included — can answer that.

admin_enabled() { [ "$OS" = linux ] && [ "$CREDENTIAL_FREE" != 1 ] && [ -n "$ADMIN_PUBKEY_FILES" ]; }

# sk_tool ssh|ssh-keygen — path of an OpenSSH client program that can talk to a FIDO2
# security key, or nothing. macOS's own build knows the key types but ships without the
# code that reaches the device; Homebrew's openssh has it. Elsewhere the system build is
# taken to be complete. DEVBOX_SK_BIN names a directory to use instead.
sk_tool() {
  local d
  if [ -n "${DEVBOX_SK_BIN:-}" ]; then
    [ -x "$DEVBOX_SK_BIN/$1" ] && printf '%s' "$DEVBOX_SK_BIN/$1"
    return 0
  fi
  for d in /opt/homebrew/opt/openssh/bin /usr/local/opt/openssh/bin; do
    [ -x "$d/$1" ] && { printf '%s' "$d/$1"; return 0; }
  done
  [ "$(uname -s)" = Darwin ] || command -v "$1" 2>/dev/null || true
}

# admin_key_line FILE — the one public key in FILE, checked: a security-key type, and
# nothing in it but what a public key line holds. Dies otherwise.
admin_key_line() {
  local f=$1 line
  [ -f "$f" ] || die "admin key $f is missing (ADMIN_PUBKEY_FILES in $CONF) — run '$(basename "$0") setup'"
  [ "$(grep -c . "$f")" = 1 ] || die "admin key $f must hold exactly one public key"
  line=$(grep . "$f")
  case "${line%% *}" in
    sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
    *) die "admin key $f is not a hardware security key (type '${line%% *}') — the admin user accepts only sk-ssh-ed25519 / sk-ecdsa keys" ;;
  esac
  case "$line" in *[!A-Za-z0-9+/=@:._\ -]*) die "admin key $f has unexpected characters" ;; esac
  printf '%s' "$line"
}

# The admin's authorized_keys content, one line per key. `restrict,pty` turns off every
# forwarding and leaves a terminal; with ADMIN_KEY_PIN=1, `verify-required` demands the
# key's PIN as well as the touch.
admin_keys_lines() {
  local f line
  for f in $ADMIN_PUBKEY_FILES; do
    line=$(admin_key_line "$f") || exit 1
    if [ "$ADMIN_KEY_PIN" = 1 ]; then
      printf 'restrict,pty,verify-required %s\n' "$line"
    else
      printf 'restrict,pty %s\n' "$line"
    fi
  done
}

# admin_ssh_with "<key files>" HOST [CMD...] — ssh to the box as the admin, offering only
# those keys: no agent (-a, IdentityAgent=none), so neither is the operator's agent
# handed to the box nor can an agent key stand in for the security key.
admin_ssh_with() {
  local pubs=$1 host=$2 bin f ids=""; shift 2
  bin=$(sk_tool ssh)
  [ -n "$bin" ] || die "no ssh on this machine can use a security key — run '$(basename "$0") setup' (on macOS: brew install openssh)"
  for f in $pubs; do [ -f "${f%.pub}" ] && ids="$ids -i ${f%.pub}"; done
  [ -n "$ids" ] || die "no admin key files found ($pubs) — run '$(basename "$0") setup'"
  # shellcheck disable=SC2086
  "$bin" -a -p "$SSH_PORT" -o IdentitiesOnly=yes -o IdentityAgent=none \
      -o StrictHostKeyChecking=yes -o ConnectTimeout=15 ${ADMIN_SSH_SHARE:-} $ids "$ADMIN_USER@$host" "$@"
}
admin_ssh() { admin_ssh_with "$ADMIN_PUBKEY_FILES" "$@"; }

# read_typed — the line the operator typed, without what the terminal itself put into it.
# A terminal that reports focus sends ESC [ I and ESC [ O when its window is come back to
# or left (after a sign-in in the browser, say); those land in front of the answer.
read_typed() {
  local l=""
  [ ! -t 2 ] || printf '\033[?1004l' >&2
  IFS= read -r l || true
  printf '%s' "$l" | LC_ALL=C sed $'s/\033\\[[0-9;?]*[A-Za-z~]//g' | LC_ALL=C tr -d '\000-\037\177'
}

# What this machine has learnt about a box and does not ask it again: a file per fact,
# outside the protected folder so that it is there whether or not that is open. Which way
# root work goes, and whether the vault is locked, are answered from here: asked of the
# box, the answer would come from the login user's own shell, which is the user these
# locks are against.
box_fact_file() { printf '%s/%s/%s.%s' "${DEVBOX_STATE:-$HOME/.config/devbox-state}" "$DEVBOX_PROFILE" "$1" "$2"; }
box_fact() { [ -f "$(box_fact_file "$1" "$2")" ]; }
box_fact_set() { local f; f=$(box_fact_file "$1" "$2"); mkdir -p "$(dirname "$f")" && : > "$f"; }
box_fact_unset() { rm -f "$(box_fact_file "$1" "$2")"; }

# box_root HOST — run the script on stdin as root on the box. The script travels over the
# SSH connection and is never a file on the box.
#   - A profile with no admin user: through the login user's sudo (there is no other way).
#   - A profile with one: as the admin, with the security key, always. Never through the
#     login user because the box says its sudo still works: that answer is the login
#     user's to give, and the script may carry logins. All the calls of one devbox run
#     share a connection, so a run asks for one touch.
#   - The one exception is the first install (BOX_ROOT_FIRST=1, set by the two callers
#     that make the admin user and carry no secrets): while this machine has never
#     reached the box as the admin, and the admin's login is refused, it goes through the
#     login user.
#   - DEVBOX_ROOT_VIA_LOGIN=1 forces the login user's way, for a box whose login user
#     still has sudo. Never set it for a box that has been locked out.
box_root() {
  local host=$1 script rc said share n tries
  if ! admin_enabled || [ "${DEVBOX_ROOT_VIA_LOGIN:-}" = 1 ]; then
    ssh_box "$host" 'sudo bash -s'
    return
  fi
  script=$(cat)
  share="-o ControlMaster=auto -o ControlPath=$HOME/.ssh/dbr-$$-%C -o ControlPersist=30"
  # Said in full once per devbox command. A file, not a variable: callers run in
  # subshells, and $$ is the same in all of them. An old file (a reused process number)
  # does not count.
  said="${DEVBOX_STATE:-$HOME/.config/devbox-state}/.root-said.$$.$host"
  ( umask 077; mkdir -p "$(dirname "$said")" ) 2>/dev/null || true
  if [ "${BOX_ROOT_FIRST:-}" = 1 ] && ! box_fact admin "$host"; then
    # A first install: the admin may not exist yet, and a refusal sends this through the
    # login user below. One try, as it ever was.
    # It says so whenever no connection of the run is open, since the key then blinks.
    if ! ( ADMIN_SSH_SHARE="$share -O check" admin_ssh "$host" </dev/null >/dev/null 2>&1 ); then
      log "root on $host goes through '$ADMIN_USER' — have a security key plugged in, and touch it when it blinks"
      [ ! -t 2 ] || printf '\a' >&2
    fi
    : >"$said" 2>/dev/null || true
  elif ! ( ADMIN_SSH_SHARE="$share -O check" admin_ssh "$host" </dev/null >/dev/null 2>&1 ); then
    # (The question is asked in a subshell: what admin_ssh itself refuses, a missing key
    # file or ssh, is then said aloud by the login below, not lost with this one's words.)
    # No connection of this run is open (the first call, or the last one closed while
    # something else took its time): the key is asked for now. The login is made apart
    # from the script, so that a touch that came too late is asked for again without the
    # script being sent twice. It says so each time, since the key blinks without a word.
    # With a PIN on the key there is one try: three wrong ones in a row block the key.
    n=1; tries=3; [ "${ADMIN_KEY_PIN:-0}" != 1 ] || tries=1
    while :; do
      if [ "$n" = 1 ] && [ -z "$(find "$said" -mmin -10 2>/dev/null)" ]; then
        log "root on $host goes through '$ADMIN_USER' — have a security key plugged in, and touch it when it blinks"
      elif [ "$n" = 1 ]; then
        log ">>> the security key again, for root on $host: touch it now, it is blinking"
      fi
      : >"$said" 2>/dev/null || true
      [ ! -t 2 ] || printf '\a' >&2
      # A login that goes through is this machine's proof that the admin works on that
      # box: recorded at once, so that no later first-install call can take a missed touch
      # for "no admin yet" and go through the login user.
      if ADMIN_SSH_SHARE="$share" admin_ssh "$host" true </dev/null >/dev/null; then box_fact_set admin "$host"; break; fi
      if [ "$n" -ge "$tries" ]; then
        warn "'$ADMIN_USER' could not log in to $host (ssh's own reason is above; a touch that came too late reads 'invalid format'). Nothing was run there"
        return 255
      fi
      n=$((n + 1))
      log ">>> that login did not go through (ssh's reason is above). If the key was blinking and not touched in time, touch it now — try $n of $tries"
    done
  fi
  rc=0
  printf '%s\n' "$script" | ADMIN_SSH_SHARE="$share" \
    admin_ssh "$host" 'sudo bash -s' || rc=$?
  # (Not when this run's connection to the box is open behind that 255: then the admin was
  # reached and it is the script that stopped, which is no reason to run it again.)
  if [ "$rc" = 255 ] && [ "${BOX_ROOT_FIRST:-}" = 1 ] && ! box_fact admin "$host" \
     && ! ( ADMIN_SSH_SHARE="$share -O check" admin_ssh "$host" </dev/null >/dev/null 2>&1 ); then
    log "'$ADMIN_USER' cannot log in to $host yet (a first install): going through '$DEVBOX_USER' this once"
    printf '%s\n' "$script" | ssh_box "$host" 'sudo bash -s'
    return
  fi
  # Reached as the admin: the script ran to its end, or it failed with this run's
  # connection to the box open behind it (sudo refused, the script itself stopped). A
  # failure on this machine (no key file, no ssh that can use the key) proves nothing,
  # and must not cost a first install its way through the login user.
  if [ "$rc" = 0 ] || ( ADMIN_SSH_SHARE="$share -O check" admin_ssh "$host" </dev/null >/dev/null 2>&1 ); then
    box_fact_set admin "$host"
  fi
  return "$rc"
}

# `devbox admin configure` — the root-owned part of configure, on its own (see
#   os/linux.sh, admin_root_script). Needs no admin user to exist: it is how one is made.
# `devbox admin ssh`   — a shell on the box as the admin (touch the security key).
# `devbox admin check` — prove each enrolled key logs in and reaches root, one key at a
#   time, and record each proof on the box (root-owned, /etc/devbox/proofs/). The final
#   lock-out of the login user reads those records. `--console-ok` records that you have
#   opened the provider's web console and reached a root shell there — the way back in if
#   every key is lost; only you can know that, so it asks you to say so.
cmd_admin() {
  load_conf
  local sub=${1:-}; shift || true
  [ "$sub" != configure ] || secrets_need_open   # the root part includes the names in secrets.map
  case "$sub" in
    configure)
      [ "$CREDENTIAL_FREE" != 1 ] && declare -F os_admin_configure >/dev/null \
        || die "profile '$DEVBOX_PROFILE' ($OS$([ "$CREDENTIAL_FREE" = 1 ] && echo ", credential-free")) has no root-owned part to configure" ;;
    ssh|check|lockout|login-lock)
      admin_enabled || die "profile '$DEVBOX_PROFILE' has no admin user — run '$(basename "$0") setup' (it needs OS=linux, not credential-free, and ADMIN_PUBKEY_FILES)" ;;
    *) die "usage: $(basename "$0") admin configure | ssh | check [--console-ok] | login-lock [--undo] | lockout [--check | --undo]" ;;
  esac
  local ip; ip=$(prov_ip 2>/dev/null || true)
  [ -n "$ip" ] || { prov_ready; ip=$(prov_ip); }
  [ -n "$ip" ] || die "no box named '$DROPLET_NAME'"
  ssh_box "$ip" 'exit 0' </dev/null   # pin the host key first, as every other path does
  case "$sub" in
    configure) os_admin_configure "$ip"; log "done — prove the admin's keys with: $(basename "$0") admin check" ;;
    ssh) admin_ssh "$ip" "$@" ;;
    lockout) lockout_cmd "$ip" "$@" ;;
    login-lock) loginlock_cmd "$ip" "$@" ;;
    check)
      local f fp tag bad=0 n=0 answer=""
      if [ "${1:-}" = --console-ok ]; then
        [ -t 0 ] || die "admin check --console-ok must be run on a terminal"
        printf 'Have you opened the provider web console for %s and reached a root shell there, today? Type yes: ' "$DROPLET_NAME" >&2
        answer=$(read_typed)
        [ "$answer" = yes ] || die "not recorded"
        admin_ssh "$ip" 'sudo sh -c "install -d -m 0755 /etc/devbox /etc/devbox/proofs && date -u +%Y-%m-%dT%H:%M:%SZ > /etc/devbox/proofs/console"' </dev/null \
          || die "could not record it — is a security key plugged in?"
        echo "  ok    console recovery recorded on the box"
        return 0
      fi
      echo "admin check: '$ADMIN_USER' on $ip — one key at a time"
      for f in $ADMIN_PUBKEY_FILES; do
        n=$((n + 1))
        admin_key_line "$f" >/dev/null
        fp=$(ssh-keygen -lf "$f" | awk '{ print $2 }')
        tag=$(printf '%s' "$fp" | tr -c 'A-Za-z0-9' '_')
        if [ -t 0 ]; then
          printf '        plug in the security key for %s (and only that one), then press Enter ' "$f" >&2
          answer=$(read_typed)
        fi
        # Only this key is offered, so the login proves this key and no other.
        if admin_ssh_with "$f" "$ip" "sudo -n true && sudo sh -c 'install -d -m 0755 /etc/devbox /etc/devbox/proofs && date -u +%Y-%m-%dT%H:%M:%SZ > /etc/devbox/proofs/admin-key-$tag'" </dev/null; then
          echo "  ok    $f logs in as $ADMIN_USER and reaches root ($fp) — recorded"
        else
          echo "  FAIL  $f did not log in as $ADMIN_USER (is that key plugged in, and did you touch it? has 'configure' installed it?)"
          bad=$((bad + 1))
        fi
      done
      [ "$n" -ge 2 ] || echo "  warn  one admin key and no backup — if it is lost, the provider's console is the only way in (add one: $(basename "$0") setup --add-admin-key)"
      [ "$bad" -eq 0 ] && echo "admin check: every key works" || { echo "admin check: $bad key(s) failed"; exit 1; }
      ;;
  esac
}

# ---- vault (prod-mode OpenBao on the box, gated by SSH) --------------------

resolve_host() {
  local h; h=$(prov_ip 2>/dev/null || true)
  [ -n "$h" ] || { prov_ready; h=$(prov_ip); }
  [ -n "$h" ] || die "no box named '$DROPLET_NAME'"
  printf '%s' "$h"
}

# Use the IP `up` already resolved (VAULT_HOST) if set, else look it up.
vault_host() { if [ -n "${VAULT_HOST:-}" ]; then printf '%s' "$VAULT_HOST"; else resolve_host; fi; }

# Convert a KEY=value .env file -> a flat JSON object (handles spaces/`=` in values).
# Runs on the laptop; jq does the escaping. Robust: lines that aren't a valid
# `NAME=value` (comments, blanks, junk) are skipped, not errored (capture(...)? ).
#
# Pre-pass (awk): collapse a multi-line bash array block
#     KEY=(
#       "a"   # inline comments ok
#       "b"
#     )
# into a single physical `KEY=( "a" "b" )` line so the line-based jq capture below
# stores it as ONE value. The value stays a valid bash-array literal, so it round-trips:
# the box materializes `KEY=( "a" "b" )` and the app's `source` rebuilds the array.
# Scalars, comments and blanks pass through untouched. Caveats: an inline `#` is stripped
# at the first whitespace-preceded `#`, and the first `)` ends the block — so don't put
# ` #` or a literal `)` inside a quoted array element.
env_to_json() {
  command -v jq  >/dev/null 2>&1 || die "jq not found on this machine"
  command -v awk >/dev/null 2>&1 || die "awk not found on this machine"
  awk '
    function trim(s)          { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
    function strip_comment(s) { sub(/[[:space:]]+#.*$/, "", s); return s }
    BEGIN { inarr = 0; buf = "" }
    {
      line = $0
      if (inarr) {                                   # accumulating an open KEY=( ... ) block
        line = strip_comment(line)
        if (index(line, ")") > 0) {                  # closing line: keep content before the )
          sub(/\).*$/, "", line); line = trim(line)
          if (line != "") buf = buf " " line
          print buf " )"; inarr = 0; buf = ""
        } else {
          line = trim(line)
          if (line != "") buf = buf " " line
        }
        next
      }
      if (line ~ /^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*\(/) {
        s = strip_comment(line)
        if (index(s, ")") > 0) { print trim(s); next }   # already closed on one line
        buf = trim(s); inarr = 1; next                   # e.g. "KEY=("  (or with leading elems)
      }
      print $0                                       # scalar / comment / blank — verbatim
    }
    END { if (inarr) print buf " )" }                # unterminated block: best-effort close
  ' "$1" | jq -Rn '
    [ inputs
      | capture("^\\s*(?:export\\s+)?(?<k>[A-Za-z_][A-Za-z0-9_]*)\\s*=\\s*(?<v>.*?)\\r?$")?
    ] | map({(.k): .v}) | add // {}
  '
}

# ---- auto-seal TTL (optional) -----------------------------------------------
# OpenBao has no native unseal TTL, so a systemd timer on the box re-seals it N after each
# unseal. Sealing needs sudo-on-sys/seal, which the scoped devbox-app token lacks — so we
# mint a SEAL-ONLY token (policy: sys/seal only; cannot read any secret) for the timer to
# use. Root stays on the laptop; the box gains only the ability to LOCK, never to read.

# Mint the seal-only token on the box (idempotent — only if absent), using the laptop's
# root token over stdin (never on argv, never stored on the box).
ensure_sealer_token() {
  local host=$1
  [ -f "$VAULT_KEYS_FILE" ] || die "no $VAULT_KEYS_FILE — can't mint the seal-only token (init first)"
  local root; root=$(jq -r '.root_token' "$VAULT_KEYS_FILE")
  [ -n "$root" ] && [ "$root" != null ] || die "could not read root token from $VAULT_KEYS_FILE"
  # Inline command (NOT a heredoc) so the root token piped on stdin reaches `$(cat)`; the
  # policy goes via a temp file (not secret) so it doesn't compete for stdin. Token stays
  # off argv. Idempotent: an existing VALID seal-token is renewed (768h period reset) and
  # kept; a dead one (expired unrenewed — the timer would fail-open, vault left unsealed)
  # is re-minted.
  printf '%s' "$root" | ssh_box "$host" '
    set -eu; umask 077
    export BAO_ADDR=http://127.0.0.1:8200
    tf="$HOME/.config/devbox/seal-token"
    if [ -s "$tf" ] && BAO_TOKEN="$(cat "$tf")" bao token renew >/dev/null 2>&1; then
      cat >/dev/null   # drain the unused root token from stdin
      exit 0
    fi
    export BAO_TOKEN="$(cat)"
    mkdir -p "$HOME/.config/devbox"
    pol=$(mktemp)
    printf "%s" "path \"sys/seal\" { capabilities = [\"update\",\"sudo\"] }" > "$pol"
    bao policy write devbox-sealer "$pol" >/dev/null
    rm -f "$pol"
    tok=$(bao token create -policy=devbox-sealer -period=768h -format=json | jq -r .auth.client_token)
    [ -n "$tok" ] && [ "$tok" != null ] || { echo SEALER_TOKEN_FAILED >&2; exit 1; }
    printf "%s" "$tok" > "$tf"; chmod 600 "$tf"
  '
}

# Validate the box's scoped app token (vault.env), resetting its 768h period; if it's
# dead (periodic tokens expire when nothing renews them within the period — an idle box
# loses ALL secret reads after 32 days), re-mint it from the laptop's root token. Called
# on every unseal, so a lapsed token heals itself the next time you open the vault
# instead of requiring manual surgery. Root travels on stdin (never argv), same as
# ensure_sealer_token.
ensure_app_token() {
  local host=$1
  [ "$OS" = windows ] && return 0   # win-test vault lifecycle is PowerShell-native (os/windows.sh)
  [ -f "$VAULT_KEYS_FILE" ] || die "no $VAULT_KEYS_FILE — can't verify/re-mint the app token (init first)"
  local root; root=$(jq -r '.root_token' "$VAULT_KEYS_FILE")
  [ -n "$root" ] && [ "$root" != null ] || die "could not read root token from $VAULT_KEYS_FILE"
  printf '%s' "$root" | ssh_box "$host" '
    set -eu; umask 077
    export BAO_ADDR=http://127.0.0.1:8200
    envf="$HOME/.config/devbox/vault.env"
    cur=""
    [ -f "$envf" ] && cur=$( . "$envf" 2>/dev/null; printf "%s" "${BAO_TOKEN:-}" )
    if [ -n "$cur" ] && BAO_TOKEN="$cur" bao token renew >/dev/null 2>&1; then
      cat >/dev/null   # drain the unused root token from stdin
      echo "app token: valid — 768h period renewed"
      exit 0
    fi
    export BAO_TOKEN="$(cat)"
    apptok=$(bao token create -policy=devbox-app -period=768h -format=json | jq -r .auth.client_token)
    [ -n "$apptok" ] && [ "$apptok" != null ] || { echo APP_TOKEN_CREATE_FAILED >&2; exit 1; }
    mkdir -p "$HOME/.config/devbox"
    printf "export BAO_ADDR=%s\nexport BAO_TOKEN=%s\n" "$BAO_ADDR" "$apptok" > "$envf"
    printf "%s" "$apptok" > "$HOME/.bao-token"
    chmod 600 "$envf" "$HOME/.bao-token"
    echo "app token: was dead — re-minted (768h period)"
  '
}

# Bring the vault to READY: start the server, then init (fresh box) or unseal (sealed)
# as needed. Idempotent. Used by both `up` and `vault up`.
vault_bringup() {
  local host; host=$(vault_host)
  log "bringing up the vault on $host"
  if vault_box_locked "$host"; then
    if vault_unsealed_locked "$host"; then log "vault already unsealed (locked vault)."; else vault_unseal_locked "$host"; fi
    return
  fi
  local status err inited sealed
  status=$(os_vault_start "$host")
  err=$(printf '%s' "$status" | jq -r '.error // empty' 2>/dev/null || true)
  [ -z "$err" ] || die "vault: $err (see ~/.config/devbox/openbao.log on the box)"
  # NB: jq '//' treats boolean false as empty, so read raw and compare explicitly:
  # initialized only if exactly "true"; sealed unless exactly "false".
  inited=$(printf '%s' "$status" | jq -r '.initialized' 2>/dev/null || echo false)
  sealed=$(printf '%s' "$status" | jq -r '.sealed'      2>/dev/null || echo true)
  if   [ "$inited" != "true"  ]; then
    vault_init
    # A new box goes straight to the locked layout: the vault was created a moment ago
    # and is still empty, so the move has nothing to lose. (An existing unlocked vault is
    # moved only when asked: `vault migrate`.)
    if vaultlock_enabled && ssh_box "$host" 'test -x /usr/local/sbin/devbox-vault-admin' </dev/null 2>/dev/null; then
      log "new vault: moving it to its own locked user now, before anything is loaded"
      vault_migrate
      return
    fi
  elif [ "$sealed" != "false" ]; then vault_unseal
  else
    log "vault already initialized + unsealed."
    ensure_app_token "$host"   # heal/renew the box token even when no unseal was needed
  fi
  os_autoseal_arm "$host"   # (re)arm the auto-seal timer if AUTOSEAL_TTL is set
}

# `devbox vault up` — same readiness as part of `devbox up`.
vault_up() { vault_bringup; }

# Map a local secret file under $SECRETS_DIR to its vault project name: the relative
# path, '.env' stripped (other extensions KEPT — see file mode below), path separators
# joined with dots. Folders are LAPTOP-SIDE organization only —
# secrets/kash-cards/deploy.prd.env and the flat secrets/kash-cards.deploy.prd.env are
# the same project (kash-cards.deploy.prd) — so a reorg never touches the vault path,
# secrets.map, or the on-box materializers.
#
# Two modes, decided by extension:
#   *.env           — parsed KEY=value (env_to_json) and stored as a kv map, as always.
#   everything else — "file mode": the raw bytes travel base64-encoded under the
#                     reserved kv key __file__, and the box materializes them verbatim.
#                     The project name keeps the extension (ramp-enablement.sql,
#                     runegate.server.pem), which is what distinguishes it from an env
#                     project of the same stem.
proj_for_file() {
  local rel=${1#"$SECRETS_DIR/"}
  printf '%s' "${rel%.env}" | tr / .
}

# All candidate secret files under $SECRETS_DIR: every regular file except hidden
# ones and anything inside a hidden dir (keeps .DS_Store and editor droppings out
# of the vault). The prune matches dot-entries BELOW the root only — SECRETS_DIR
# itself lives under ~/.config, so a naive `-path '*/.*'` would exclude everything
# (and the root itself may legitimately be a dot-dir). Shared by secrets_file_for /
# vault_load_all so the two can never disagree on what exists.
secrets_files() {
  find "$SECRETS_DIR" \( -name '.*' -not -path "$SECRETS_DIR" \) -prune -o -type f -print 2>/dev/null
}

# Resolve a project name back to its local secret file: the tree entry whose
# dot-joined relative path matches (the flat <proj>.env — or the file-mode <proj>
# itself — is such an entry). Two matches — flat vs foldered, or two folderings —
# would silently shadow each other in the vault, so that dies instead. Prints the
# path; returns non-zero (printing nothing) when no file matches.
secrets_file_for() {
  local proj=$1 f found=""
  while IFS= read -r f; do
    [ "$(proj_for_file "$f")" = "$proj" ] || continue
    [ -z "$found" ] || die "project '$proj' is ambiguous: $found and $f both resolve to it — rename or move one"
    found=$f
  done < <(secrets_files)
  [ -n "$found" ] && printf '%s' "$found"
}

# Expand a group prefix to the projects under it: every secret file whose project
# name starts with '<prefix>.' (dot boundary — 'runegate' never matches
# 'runegate-infra'). One name per line, sorted; empty when nothing matches.
projects_under() {
  local prefix=$1 f p
  while IFS= read -r f; do
    p=$(proj_for_file "$f")
    case "$p" in "$prefix".*) printf '%s\n' "$p" ;; esac
  done < <(secrets_files | sort)
}

# Push every secret file under $SECRETS_DIR (flat or foldered, .env or file mode —
# see proj_for_file) into the vault (used by `up`).
vault_load_all() {
  [ -d "$SECRETS_DIR" ] || { log "no secrets dir ($SECRETS_DIR) — skipping secret load"; return 0; }
  vault_seal_gate
  local any=0 f
  while IFS= read -r f; do
    any=1
    # </dev/null: vault_load runs ssh, which would otherwise drain the file list
    # from the loop's stdin and end the loop after one project.
    vault_load "$(proj_for_file "$f")" </dev/null
  done < <(secrets_files | sort)
  [ "$any" = 1 ] || log "no secret files under $SECRETS_DIR — skipping secret load"
}

# First time on a box: initialize (single unseal key), unseal, enable the kv mount,
# install the root token on the box, and save the unseal key + root token to the
# LAPTOP keys file. Re-init per box: a fresh box gets fresh keys.
vault_init() {
  [ "$OS" = windows ] && { win_vault_init; return; }   # PowerShell-native path (os/windows.sh)
  command -v jq >/dev/null 2>&1 || die "jq not found on this machine"
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0'   # pin host key; 'exit 0' is a no-op in both bash and PowerShell
  if vault_box_locked "$host"; then die "this box's vault is locked and already initialized — use: $(basename "$0") vault unseal"; fi
  log "initializing + unsealing vault on $host (1 key share, single unseal key)"
  local out
  out=$(ssh_box "$host" 'bash -s' <<'EOF'
set -eu
umask 077
export BAO_ADDR="http://127.0.0.1:8200"
st=$(curl -fsS "$BAO_ADDR/v1/sys/seal-status" 2>/dev/null) || { echo "SERVER_NOT_UP" >&2; exit 4; }
[ "$(printf '%s' "$st" | jq -r '.initialized')" = "false" ] || { echo "ALREADY_INITIALIZED" >&2; exit 3; }
# Init output (unseal key + root token) stays in box memory; never on argv.
out=$(bao operator init -key-shares=1 -key-threshold=1 -format=json)
unseal=$(printf '%s' "$out" | jq -r '.unseal_keys_b64[0]')
roottok=$(printf '%s' "$out" | jq -r '.root_token')
# OpenBao's `operator unseal -` treats '-' as a LITERAL key (no stdin support), and the
# no-arg form demands a TTY — so unseal via the HTTP API with the key in the JSON body
# fed on stdin (-d @-). The key stays off argv (E5); it never appears in ps/cmdline.
printf '{"key":"%s"}' "$unseal" | curl -fsS -X PUT -d @- "$BAO_ADDR/v1/sys/unseal" >/dev/null
[ "$(curl -fsS "$BAO_ADDR/v1/sys/seal-status" | jq -r '.sealed')" = "false" ] || { echo "UNSEAL_FAILED" >&2; exit 6; }
export BAO_TOKEN="$roottok"                                      # root used only for setup, here
bao secrets enable -path=secret kv-v2 >/dev/null                 # fail loud (L3): no '|| true'
# Least-privilege (M2): a policy scoped to the kv mount + a token bound to it. The BOX
# gets this scoped token (not root); root stays only in the laptop keys file.
printf 'path "secret/data/*" { capabilities = ["create","read","update","delete"] }\npath "secret/metadata/*" { capabilities = ["read","list","delete"] }\n' \
  | bao policy write devbox-app - >/dev/null
apptok=$(bao token create -policy=devbox-app -period=768h -format=json | jq -r '.auth.client_token')
[ -n "$apptok" ] && [ "$apptok" != "null" ] || { echo "TOKEN_CREATE_FAILED" >&2; exit 5; }
mkdir -p "$HOME/.config/devbox"
printf 'export BAO_ADDR=%s\nexport BAO_TOKEN=%s\n' "$BAO_ADDR" "$apptok" > "$HOME/.config/devbox/vault.env"
printf '%s' "$apptok" > "$HOME/.bao-token"
printf '%s' "$out"                                                # emit init JSON (root+unseal) for the laptop
EOF
) || die "vault init failed — is the server up ('$(basename "$0") vault up') and not already initialized ('$(basename "$0") vault unseal')?"
  [ -n "$out" ] || die "vault init produced no keys"
  umask 077; mkdir -p "$(dirname "$VAULT_KEYS_FILE")"
  printf '%s' "$out" > "$VAULT_KEYS_FILE"
  chmod 600 "$VAULT_KEYS_FILE"   # assert 0600 even if the file pre-existed (L4)
  log "vault initialized + unsealed. Keys saved to $VAULT_KEYS_FILE"
  warn "KEEP $VAULT_KEYS_FILE SAFE — it holds this box's unseal key + root token (the box itself only has a scoped token)."
}

# Re-unseal an already-initialized box (e.g. after a reboot) using the saved key.
vault_unseal() {
  [ "$OS" = windows ] && { win_vault_unseal; return; }   # PowerShell-native path (os/windows.sh)
  command -v jq >/dev/null 2>&1 || die "jq not found on this machine"
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0'   # pin host key; 'exit 0' is a no-op in both bash and PowerShell
  if vault_box_locked "$host"; then vault_unseal_locked "$host"; return; fi
  # The server must be up to accept an unseal. With the systemd unit it auto-starts
  # (sealed) on boot; if it's somehow down, point at `vault up` instead of a raw curl error.
  ssh_box "$host" 'curl -fsS --max-time 5 http://127.0.0.1:8200/v1/sys/seal-status >/dev/null 2>&1' \
    || die "the vault server isn't responding on $host — run '$(basename "$0") vault up' (it starts the server, then unseals)"
  if [ ! -f "$VAULT_KEYS_FILE" ]; then
    # No saved key. If the box's vault is nonetheless initialized, the unseal key was
    # lost (e.g. init's SSH stream dropped before save) → it's unrecoverable (M1).
    local inited
    inited=$(ssh_box "$host" 'curl -fsS http://127.0.0.1:8200/v1/sys/seal-status 2>/dev/null' 2>/dev/null \
      | jq -r '.initialized' 2>/dev/null || echo unknown)
    [ "$inited" != "true" ] || die "this box's vault is initialized but no unseal key is saved at $VAULT_KEYS_FILE — it is UNRECOVERABLE. Tear down and re-provision: $(basename "$0") down, then up, then vault init"
    die "no saved keys at $VAULT_KEYS_FILE — init this box first: $(basename "$0") vault init"
  fi
  local unseal; unseal=$(jq -r '.unseal_keys_b64[0]' "$VAULT_KEYS_FILE")
  [ -n "$unseal" ] && [ "$unseal" != "null" ] || die "could not read unseal key from $VAULT_KEYS_FILE"
  # Unseal via the HTTP API (key in the JSON body on stdin) — OpenBao's CLI `unseal -`
  # treats '-' as a literal key and the no-arg form needs a TTY. Key stays off argv (E5).
  local resp
  resp=$(printf '{"key":"%s"}' "$unseal" | ssh_box "$host" \
    'curl -fsS -X PUT -d @- http://127.0.0.1:8200/v1/sys/unseal')
  [ "$(printf '%s' "$resp" | jq -r '.sealed' 2>/dev/null)" = "false" ] \
    || die "unseal failed (vault still sealed) — verify the key in $VAULT_KEYS_FILE matches this box"
  log "vault unsealed."
  ensure_app_token "$host"  # renew (or re-mint) the box's 768h app token while root is in hand
  os_autoseal_arm "$host"   # (re)arm the auto-seal timer if AUTOSEAL_TTL is set
}

# Push a project's local secret file into the box's vault at <mount>/<project>.
# *.env is parsed to a kv map; any other file travels verbatim as base64 under the
# reserved __file__ key (file mode) — the materializers branch on that key.
# A sealed locked vault is unsealed first, for someone at a terminal: it is not opened on
# a script's say-so. Asked once in a command, before any loop gives its loads no input.
vault_seal_gate() {
  [ -z "${_VAULT_GATE_DONE:-}" ] || return 0
  _VAULT_GATE_DONE=1
  [ "$OS" != windows ] || return 0
  local host; host=$(vault_host) || return 0
  vault_box_locked "$host" || return 0
  ! vault_unsealed_locked "$host" || return 0
  [ -t 0 ] && [ -t 2 ] || die "vault is sealed — run: $(basename "$0") vault unseal"
  log "the vault is sealed: unsealing it first (the touch that follows opens it)"
  vault_unseal_locked "$host"
}

vault_load() {
  local proj=${1:-}; [ -n "$proj" ] || die "usage: $(basename "$0") vault load <project>"
  # <entry>.__raw__ is where a .env is kept as the file itself, beside its values.
  case "$proj" in *.__raw__|*.__raw__.*) die "a project's name cannot end in .__raw__ (that name is the tool's own)";; esac
  vault_seal_gate
  case "$proj"        in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid project name: '$proj'";; esac
  case "$VAULT_MOUNT" in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid VAULT_MOUNT: '$VAULT_MOUNT'";; esac
  local f
  if ! f=$(secrets_file_for "$proj"); then
    # Not an exact project — try the name as a group prefix: 'qrypto-omni' loads
    # every qrypto-omni.* project, so one family refreshes without pushing the
    # whole tree.
    local group; group=$(projects_under "$proj")
    [ -n "$group" ] || die "no secrets file for '$proj' under $SECRETS_DIR — expected $proj.env (env mode), $proj itself (file mode), or projects under '$proj.' (group prefix); flat or in folders (folders join with dots: kash-cards/deploy.prd.env == kash-cards.deploy.prd)"
    local p
    while IFS= read -r p; do
      # </dev/null: the per-project load runs ssh, which would otherwise drain
      # the group list from the loop's stdin (same trap as vault_load_all).
      vault_load "$p" </dev/null
    done <<<"$group"
    return
  fi
  local host json; host=$(vault_host)
  case "$f" in
    *.env)
      json=$(env_to_json "$f") || die "failed to parse $f"
      # __file__ is the file-mode marker the materializers key off — an env that
      # defines it would masquerade as a file on the box. (if-form: under set -e a
      # bare `jq && die` would abort the script whenever the key is absent.)
      if printf '%s' "$json" | jq -e 'has("__file__")' >/dev/null; then
        die "$f defines the reserved key __file__ — rename that variable"
      fi
      ;;
    *)
      [ -s "$f" ] || die "refusing to load empty file $f"
      # base64: value must be a JSON string, and .pem/.p12/etc. may be binary.
      # tr -d '\n' — GNU base64 wraps at 76 cols, BSD doesn't; normalize.
      # (Through a pipe, not an argument: other programs can read a command line.)
      json=$(base64 < "$f" | tr -d '\n' | jq -Rs '{__file__: .}') \
        || die "failed to encode $f"
      ;;
  esac
  [ "$OS" = windows ] && { printf '%s' "$json" | win_vault_load "$proj" "$VAULT_MOUNT" "$host"; return; }   # PowerShell-native (os/windows.sh)
  ssh_box "$host" 'exit 0'   # pin host key; 'exit 0' is a no-op in both bash and PowerShell
  if vault_box_locked "$host"; then
    # Locked vault: the values go in through the vault admin key, not the login user.
    vault_unsealed_locked "$host" || die "vault is sealed — run: $(basename "$0") vault unseal"
    log "loading $f -> vault $VAULT_MOUNT/$proj on $host (locked vault)"
    vault_admin_begin "$host"
    printf '%s' "$json" | vault_admin "$host" load "$VAULT_MOUNT" "$proj" >/dev/null || die "load of $proj failed (see above)"
    # A .env is stored as its values, which is what a session's linked file is made
    # from. The file itself goes in beside it, to the byte, for what has to hand the
    # file on as the operator wrote it (a `vaultfile` line of the deploy list).
    case "$f" in *.env)
      base64 < "$f" | tr -d '\n' | jq -Rs '{__file__: .}' \
        | vault_admin "$host" load "$VAULT_MOUNT" "$proj.__raw__" >/dev/null || die "load of $proj (the file itself) failed (see above)" ;;
    esac
    return
  fi
  # Friendly pre-check: a sealed vault would otherwise give a raw 503 (L1).
  local sealed
  sealed=$(ssh_box "$host" 'curl -fsS http://127.0.0.1:8200/v1/sys/seal-status 2>/dev/null' 2>/dev/null \
    | jq -r '.sealed' 2>/dev/null || echo unknown)
  [ "$sealed" != "true" ] || die "vault is sealed — run: $(basename "$0") vault unseal"
  log "loading $f -> vault $VAULT_MOUNT/$proj on $host"
  # The JSON travels on STDIN (in memory — never written to the box's disk). The remote
  # command is inline (NOT a heredoc), so stdin stays free to carry the data into
  # `bao kv put -`. proj/mount are validated above, so inlining them is safe.
  printf '%s' "$json" | ssh_box "$host" \
    "set -eu; . \"\$HOME/.config/devbox/vault.env\" 2>/dev/null || { echo 'vault not up; run: devbox vault up' >&2; exit 1; }; exec bao kv put -mount='$VAULT_MOUNT' '$proj' -" \
    >/dev/null
  log "loaded. On the box: bao kv get -mount=$VAULT_MOUNT $proj"
}

# Push local .env(s) into the vault, then re-materialize them on the box for any
# active login session by restarting the session-secrets user service. With no
# project, refreshes every .env under $SECRETS_DIR. The on-box restart is best
# effort: with no active session there is nothing to re-materialize — secrets
# land on the next login anyway. This saves a logout/login round-trip when you've
# edited a .env and want a live session to see the new values.
vault_refresh() {
  local proj=${1:-}
  if [ -n "$proj" ]; then
    vault_load "$proj"
  else
    vault_load_all
  fi
  local host; host=$(vault_host)
  log "re-materializing secrets for any active session on $host"
  [ "$OS" = windows ] && { win_session_refresh "$host"; return; }   # PowerShell path (os/windows.sh)
  ssh_box "$host" 'bash -s' <<'EOF'
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
# No user manager == no live session; secrets materialize fresh on next login.
if ! systemctl --user show-environment >/dev/null 2>&1; then
  echo "devbox-secrets: no active login session — secrets will materialize on next login"
  exit 0
fi
# A locked-out box has no such service: the linked files are gone, and there is nothing to do or say.
systemctl --user cat devbox-secrets.service >/dev/null 2>&1 || exit 0
if systemctl --user restart devbox-secrets.service 2>/dev/null; then
  echo "devbox-secrets: re-materialized for the active session"
else
  echo "devbox-secrets: service not installed or restart failed — check 'systemctl --user status devbox-secrets'" >&2
fi
EOF
}

# The box's locked vault, reached as its admin, unsealed: or the reason it cannot be.
vault_locked_host() {
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0' >&2
  vault_box_locked "$host" || die "vault $1 is for a box whose vault is locked (devbox vault migrate)"
  vault_unsealed_locked "$host" || die "vault is sealed — run: $(basename "$0") vault unseal"
  printf '%s' "$host"
}

# The names of what the box's vault holds. Names only.
vault_entries() {
  case "$VAULT_MOUNT" in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid VAULT_MOUNT: '$VAULT_MOUNT'";; esac
  [ $# -eq 0 ] || die "usage: $(basename "$0") vault entries"
  local host out; host=$(vault_locked_host entries) || exit 1
  vault_admin_begin "$host"
  out=$(vault_admin "$host" entries "$VAULT_MOUNT" </dev/null) || die "could not list the vault's entries (see above)"
  # (the file kept beside a .env's values is part of its entry, not one of its own)
  printf '%s\n' "$out" | grep -v -e '\.__raw__$' -e '^$' || true
}

# Every entry that has no file here, in one go: shown first, and removed only on a
# typed yes. (One touch, when the answer comes within the minute the connection is kept.)
vault_forget_nofile() {
  case "$VAULT_MOUNT" in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid VAULT_MOUNT: '$VAULT_MOUNT'";; esac
  [ -d "$SECRETS_DIR" ] || die "the secrets folder is not there ($SECRETS_DIR): cannot tell which entries still have a file"
  local have all stale f e answer n=0 host left= total
  have=$(secrets_files | while IFS= read -r f; do proj_for_file "$f"; echo; done)
  # A folder with nothing in it would make every entry look left over.
  [ -n "$have" ] || die "the secrets folder holds no files ($SECRETS_DIR): nothing is removed on that"
  host=$(vault_locked_host forget) || exit 1
  vault_admin_begin "$host"
  all=$(vault_admin "$host" entries "$VAULT_MOUNT" </dev/null) || die "could not list the vault's entries (see above)"
  stale=$(printf '%s\n' "$all" | sed 's/\.__raw__$//' | grep -v '^$' | sort -u | grep -vxF -f <(printf '%s\n' "$have") || true)
  [ -n "$stale" ] || { log "every entry of the vault has its file here: nothing to remove"; return 0; }
  printf '%s\n' "$stale" | sed 's/^/  /' >&2
  total=$(printf '%s\n' "$all" | sed 's/\.__raw__$//' | grep -v '^$' | sort -u | wc -l | tr -d ' ')
  printf 'These %s of the %s entries of the vault on %s have no file under %s (a file reached through a link does not count as one).\n' "$(printf '%s\n' "$stale" | wc -l | tr -d ' ')" "$total" "$host" "$SECRETS_DIR" >&2
  vault_at_terminal || die "nothing was removed: removing them is answered at a terminal"
  printf 'Remove them all from the vault, every version? Type yes: ' >&2
  IFS= read -r answer || answer=
  [ "$answer" = yes ] || die "nothing was removed"
  while IFS= read -r e; do
    if vault_admin "$host" forget "$VAULT_MOUNT" "$e" </dev/null >/dev/null; then n=$((n + 1)); else left="$left $e"; fi
  done <<<"$stale"
  log "removed from the vault on $host: $n entries"
  [ -z "$left" ] || die "NOT removed, or not all of it (see above):$left"
}
vault_at_terminal() { [ -t 0 ]; }   # apart, so that the tests can answer for a terminal

# Take an entry out of the box's vault, every version of it: one whose file is no
# longer kept here (renamed, mis-named, or no longer needed). An entry that still has
# its file is left alone, since the next refresh would only load it again.
vault_forget() {
  local proj=${1:-} f
  if [ "$proj" = --no-file ]; then [ $# -eq 1 ] || die "usage: $(basename "$0") vault forget --no-file"; vault_forget_nofile; return; fi
  [ -n "$proj" ] && [ $# -eq 1 ] || die "usage: $(basename "$0") vault forget <entry>   (what the vault holds: $(basename "$0") vault entries)"
  case "$proj"        in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid entry name: '$proj'";; esac
  case "$proj"        in *.__raw__|*.__raw__.*) die "name the entry itself: the file kept beside it goes with it";; esac
  case "$VAULT_MOUNT" in ''|-*|*[!a-zA-Z0-9._-]*) die "invalid VAULT_MOUNT: '$VAULT_MOUNT'";; esac
  # Without the folder to look in, every entry would seem to have no file.
  [ -d "$SECRETS_DIR" ] || die "the secrets folder is not there ($SECRETS_DIR): cannot tell whether '$proj' still has its file"
  while IFS= read -r f; do
    [ "$(proj_for_file "$f")" != "$proj" ] \
      || die "'$proj' still has its file here ($f): the next refresh would load it again. Remove or rename the file first, then forget the entry."
  done < <(secrets_files)
  local host; host=$(vault_locked_host forget) || exit 1
  vault_admin_begin "$host"
  # The box removes the entry and, where there is one, the file kept beside its values.
  vault_admin "$host" forget "$VAULT_MOUNT" "$proj" </dev/null || die "'$proj' was not removed, or not all of it (see above)"
  log "removed from the vault on $host: $proj. A line of the deploy list that hands it to a command (vaultfile) is yours to take out."
}

vault_status() {
  [ "$OS" = windows ] && { win_vault_status; return; }   # PowerShell-native path (os/windows.sh)
  local host; host=$(vault_host)
  ssh_box "$host" 'exit 0'   # pin host key; 'exit 0' is a no-op in both bash and PowerShell
  if vault_box_locked "$host"; then vault_status_locked "$host"; return; fi
  ssh_box "$host" 'export BAO_ADDR="http://127.0.0.1:8200"
    s=$(curl -fsS "$BAO_ADDR/v1/sys/seal-status" 2>/dev/null) || { echo "OpenBao: not running — run: devbox vault up"; exit 0; }
    echo "OpenBao: running (localhost-only); initialized=$(printf "%s" "$s" | jq -r .initialized) sealed=$(printf "%s" "$s" | jq -r .sealed)"'
}

cmd_vault() {
  load_conf   # sets VAULT_MOUNT / SECRETS_DIR / VAULT_KEYS_FILE defaults
  [ "$CREDENTIAL_FREE" = 1 ] && die "profile '$DEVBOX_PROFILE' is credential-free — it has no vault, by design"
  local action=${1:-}; shift || true
  case "$action" in
    status|allow|revoke|allowed|log|seal|entries) ;;
    *) secrets_need_open ;;   # everything else reads the keys file or the secret files
  esac
  case "$action" in
    up)      vault_up ;;
    init)    vault_init ;;
    unseal)  vault_unseal ;;
    load)    vault_load "$@" ;;
    refresh) vault_refresh "$@" ;;
    entries) vault_entries ;;
    forget)  vault_forget "$@" ;;
    status)  vault_status ;;
    migrate) vault_migrate "$@" ;;
    seal)    local sh; sh=$(vaulthelper_host) || exit 1; vault_seal_locked "$sh" ;;
    allow)   vault_allow "$@" ;;
    revoke)  vault_revoke "$@" ;;
    allowed) vault_allowed ;;
    log)     vault_log "$@" ;;
    *) die "usage: $(basename "$0") vault up | init | unseal | load <project> | refresh [project] | entries | forget <entry> | forget --no-file | status | seal | migrate [--undo] | allow <entry> [key...] [time] | revoke [entry] | allowed | log [lines]" ;;
  esac
}

# Install the project build toolchain on the box (Layer B). Separate from `up` because it's
# long (~20-30 min) and project-specific; run it once after the box is configured.
cmd_toolchain() {
  load_conf
  local host=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --host) host=$2; shift 2 ;;
      *) die "toolchain: unknown arg $1" ;;
    esac
  done
  if [ -z "$host" ]; then prov_ready; host=$(prov_ip); fi
  [ -n "$host" ] || die "no host — pass --host or provision first"
  ssh_box "$host" 'exit 0'   # pin host key before the install
  os_install_toolchain "$host"
  os_install_idle_monitor "$host"  # appliance profiles (IDLE_MINUTES set) also converge the watcher
  log "toolchain install complete"
}

usage() { sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

main() {
  # Global flags before the subcommand: -p/--profile selects the target (default 'linux').
  while [ $# -gt 0 ]; do
    case "${1:-}" in
      -p|--profile) [ $# -ge 2 ] || die "-p/--profile needs a value"; DEVBOX_PROFILE=$2; shift 2 ;;
      --profile=*)  DEVBOX_PROFILE=${1#*=}; shift ;;
      -p?*)         DEVBOX_PROFILE=${1#-p}; shift ;;
      *) break ;;
    esac
  done
  resolve_conf
  local sub=${1:-help}; shift || true
  case "$sub" in
    setup)     cmd_setup "$@" ;;
    secrets)   cmd_secrets "$@" ;;
    admin)     cmd_admin "$@" ;;
    up)        cmd_up "$@" ;;
    configure) cmd_configure "$@" ;;
    ssh)       cmd_ssh "$@" ;;
    status)    cmd_status "$@" ;;
    render)    cmd_render "$@" ;;
    doctor)    cmd_doctor "$@" ;;
    toolchain) cmd_toolchain "$@" ;;
    vault)     cmd_vault "$@" ;;
    deploy|ops) cmd_deploy "$@" ;;   # `ops`: the same, under the name the box's command has now (devbox-ops)
    test-login) cmd_test_login "$@" ;;
    gh-token)   cmd_gh_token "$@" ;;
    down)      cmd_down "$@" ;;
    help|-h|--help) usage ;;
    *) usage; die "unknown command: $sub" ;;
  esac
}
