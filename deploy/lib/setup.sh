# setup.sh — `devbox setup`: the one-time setup of the OPERATOR machine, as one command.
# Sourced by the `devbox` entrypoint after common.sh.
#
# It walks the steps of deploy/README.md "One-time setup" in order. Every step first
# looks at what is already there:
#   - already right        -> "ok", and nothing is touched;
#   - missing              -> it asks, then does that one thing ("done");
#   - cannot be done here  -> "todo", with the command to run by hand.
# So a second run reports "ok" throughout and changes nothing. It never creates, changes
# or contacts a box (`devbox up` does that), never replaces a file that exists, and never
# reads the contents of a secret or key file — only whether it is there, and its mode.
#
#   devbox setup            ask before each change (needs a terminal to ask on)
#   devbox setup --yes      make every change without asking
#   devbox setup --check    change nothing, ask nothing: report what a run would do
#
# Exit status: 0 when nothing is left to do, 1 when a "todo" remains.

SETUP_CHECK=0; SETUP_YES=0
SETUP_N_OK=0; SETUP_N_DONE=0; SETUP_N_TODO=0; SETUP_N_WARN=0

setup_line() { printf '  %-5s %s\n' "$1" "$2"; }
setup_ok()   { SETUP_N_OK=$((SETUP_N_OK + 1));     setup_line ok   "$1"; }
setup_done() { SETUP_N_DONE=$((SETUP_N_DONE + 1)); setup_line done "$1"; }
setup_todo() { SETUP_N_TODO=$((SETUP_N_TODO + 1)); setup_line todo "$1"; }
setup_warn() { SETUP_N_WARN=$((SETUP_N_WARN + 1)); setup_line warn "$1"; }
setup_note() { setup_line "" "$1"; }

# setup_may "<what would be done>" — true when the change may be made now. --check
# never; --yes always; otherwise only on a terminal, after an explicit "y".
setup_may() {
  [ "$SETUP_CHECK" = 0 ] || return 1
  [ "$SETUP_YES" = 0 ] || return 0
  [ -t 0 ] || return 1
  local a=""
  printf '        %s? [y/N] ' "$1" >&2
  read -r a || true
  case "$a" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# setup_conf_val FILE VAR — VAR's value after sourcing FILE in a subshell (a conf is a
# shell fragment that may use $HOME). Empty when unset. Never dies.
setup_conf_val() {
  ( set +eu; . "$1" >/dev/null 2>&1; eval "printf '%s' \"\${$2:-}\"" ) 2>/dev/null || true
}

# setup_mode PATH — octal permission bits, on macOS (BSD stat) and Linux (GNU stat).
setup_mode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1" 2>/dev/null || echo "?"; }

# ---- 1. the CLI on PATH ----------------------------------------------------
setup_step_path() {
  local cur; cur=$(command -v devbox 2>/dev/null || true)
  # -ef compares the files themselves, so a link, or a path that differs only in case
  # on a case-insensitive disk, still counts as this checkout.
  if [ -n "$cur" ] && [ "$cur" -ef "$SCRIPT_DIR/devbox" ]; then
    setup_ok "devbox is on your PATH ($cur)"
  elif [ -n "$cur" ]; then
    setup_warn "devbox on your PATH is $cur, which is not this checkout ($SCRIPT_DIR/devbox) — left alone"
  elif setup_may "link devbox onto your PATH (deploy/install.sh)"; then
    "$SCRIPT_DIR/install.sh" >&2 || true
    hash -r 2>/dev/null || true
    if cur=$(command -v devbox 2>/dev/null) && [ "$cur" -ef "$SCRIPT_DIR/devbox" ]; then
      setup_done "linked devbox onto your PATH ($cur)"
    else
      setup_todo "devbox is linked, but its folder is not on your PATH yet — add it as shown above, then re-run"
    fi
  else
    setup_todo "devbox is not on your PATH — run: $SCRIPT_DIR/install.sh"
  fi
}

# ---- 2. the profile's conf file ---------------------------------------------
# Sets SETUP_CONF to the file later steps read settings from: the conf, or — when the
# conf does not exist and was not created — its example, so they can still report.
setup_pick_pubkey() { # -> stdout: the chosen public key path, or nothing
  local keys n=0 f pick=""
  keys=$(ls "$HOME"/.ssh/*.pub 2>/dev/null || true)
  [ -n "$keys" ] || return 0
  n=$(printf '%s\n' "$keys" | wc -l | tr -d ' ')
  if [ "$n" = 1 ]; then printf '%s' "$keys"; return 0; fi
  if [ "$SETUP_YES" = 1 ] || [ ! -t 0 ]; then
    # No one to ask: take the conventional key if it is there, else leave it to the operator.
    [ -f "$HOME/.ssh/id_ed25519.pub" ] && printf '%s' "$HOME/.ssh/id_ed25519.pub"
    return 0
  fi
  echo "        public keys in ~/.ssh:" >&2
  printf '%s\n' "$keys" | awk '{ printf "          %d) %s\n", NR, $0 }' >&2
  printf '        which one logs in to the box? [1-%s] ' "$n" >&2
  read -r pick || true
  case "$pick" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s\n' "$keys" | sed -n "${pick}p"
}

setup_step_conf() {
  local example="$SCRIPT_DIR/targets/$DEVBOX_PROFILE.conf.example" key rel tmp
  SETUP_CONF=""
  if [ -f "$CONF" ]; then
    setup_ok "config for profile '$DEVBOX_PROFILE' exists ($CONF)"
    SETUP_CONF=$CONF
  elif [ ! -f "$example" ]; then
    setup_todo "no config at $CONF and no example for profile '$DEVBOX_PROFILE' — copy another profile's deploy/targets/*.conf.example to it and edit"
    return 0
  elif setup_may "create $CONF from its example"; then
    key=$(setup_pick_pubkey)
    tmp="$CONF.setup.$$"
    if [ -n "$key" ]; then
      # Keep $HOME symbolic, as the example does, so the conf reads the same on any machine.
      case "$key" in "$HOME"/*) rel="\$HOME/${key#"$HOME"/}" ;; *) rel=$key ;; esac
      KEYLINE="SSH_PUBKEY_FILES=\"$rel\"" awk '
        /^SSH_PUBKEY_FILES=/ { print ENVIRON["KEYLINE"]; next } { print }' "$example" > "$tmp"
    else
      cp "$example" "$tmp"
    fi
    # ln fails if the conf appeared meanwhile: an existing conf is never replaced.
    if ln "$tmp" "$CONF" 2>/dev/null; then
      rm -f "$tmp"
      setup_done "created $CONF from its example — review it before 'devbox up'"
      SETUP_CONF=$CONF
    else
      rm -f "$tmp"
      setup_todo "could not create $CONF — copy $example to it by hand"
      SETUP_CONF=$example
    fi
  else
    setup_todo "no config for profile '$DEVBOX_PROFILE' — setup would create $CONF from its example"
    SETUP_CONF=$example
  fi

  local f missing=0
  for f in $(setup_conf_val "$SETUP_CONF" SSH_PUBKEY_FILES); do
    if [ -f "$f" ]; then
      setup_ok "public key $f"
    else
      missing=1
      setup_todo "public key $f is missing — create one (ssh-keygen -t ed25519 -f ${f%.pub}) or point SSH_PUBKEY_FILES in the config at yours"
    fi
  done
  return 0
}

# ---- 3. tools ----------------------------------------------------------------
setup_brew_name() { case "$1" in az) echo azure-cli ;; *) echo "$1" ;; esac; }

setup_step_tools() {
  local provider tools t pkg
  provider=$(setup_conf_val "$SETUP_CONF" PROVIDER); : "${provider:=digitalocean}"
  case "$provider" in
    azure) tools="ssh ssh-keygen jq az" ;;
    *)     tools="ssh ssh-keygen jq doctl" ;;
  esac
  for t in $tools; do
    if command -v "$t" >/dev/null 2>&1; then
      setup_ok "$t is installed"
      continue
    fi
    pkg=$(setup_brew_name "$t")
    if ! command -v brew >/dev/null 2>&1; then
      setup_todo "$t is not installed — install it (package: $pkg), then re-run"
    elif setup_may "install $t (brew install $pkg)"; then
      if brew install "$pkg" >&2 && { hash -r 2>/dev/null || true; command -v "$t" >/dev/null 2>&1; }; then
        setup_done "installed $t"
      else
        setup_todo "$t did not install — run: brew install $pkg"
      fi
    else
      setup_todo "$t is not installed — run: brew install $pkg"
    fi
  done
}

# ---- 4. provider login --------------------------------------------------------
# The checks are read-only calls ("who am I"). Logging in is interactive, so it is only
# started on a terminal; --yes does not answer a login prompt.
setup_step_login() {
  local provider cli check login
  provider=$(setup_conf_val "$SETUP_CONF" PROVIDER); : "${provider:=digitalocean}"
  case "$provider" in
    azure) cli=az;    check="az account show";   login="az login" ;;
    *)     cli=doctl; check="doctl account get"; login="doctl auth init" ;;
  esac
  if ! command -v "$cli" >/dev/null 2>&1; then
    setup_todo "$provider login not checked — $cli is not installed yet"
  elif $check >/dev/null 2>&1; then
    setup_ok "$cli is logged in to $provider"
  elif [ -t 0 ] && setup_may "log in now ($login)"; then
    if $login >&2 && $check >/dev/null 2>&1; then
      setup_done "logged $cli in to $provider"
    else
      setup_todo "$cli is still not logged in — run: $login"
    fi
  else
    setup_todo "$cli is not logged in to $provider — run: $login"
  fi
}

# ---- 5. a login key in the SSH agent -------------------------------------------
# A workspace box borrows the operator's key for git through the forwarded agent, so one
# of the configured keys must be loaded. A credential-free box is never handed the agent.
setup_agent_has() { # $1 = public key file; true when the agent holds that key
  local blob; blob=$(awk '{ print $2; exit }' "$1" 2>/dev/null || true)
  [ -n "$blob" ] && ssh-add -L 2>/dev/null | grep -qF -- "$blob"
}

setup_step_agent() {
  [ "$(setup_conf_val "$SETUP_CONF" CREDENTIAL_FREE)" = 1 ] && return 0
  command -v ssh-add >/dev/null 2>&1 || { setup_todo "SSH agent not checked — ssh-add is not installed"; return 0; }
  local f priv="" files
  files=$(setup_conf_val "$SETUP_CONF" SSH_PUBKEY_FILES)
  for f in $files; do
    [ -f "$f" ] || continue
    if setup_agent_has "$f"; then
      setup_ok "the SSH agent holds $f"
      return 0
    fi
    [ -z "$priv" ] && [ -f "${f%.pub}" ] && [ "${f%.pub}" != "$f" ] && priv=${f%.pub}
  done
  if [ -z "$priv" ]; then
    setup_todo "the SSH agent holds none of the configured keys — load yours (ssh-add <private key>)"
  elif setup_may "load $priv into the SSH agent (ssh-add)"; then
    if ssh-add "$priv" >&2 && setup_agent_has "$priv.pub"; then
      setup_done "loaded $priv into the SSH agent"
    else
      setup_todo "could not load $priv into the SSH agent — run: ssh-add $priv"
    fi
  else
    setup_todo "the SSH agent does not hold your key — run: ssh-add $priv"
  fi
}

# ---- 6. the secrets home ---------------------------------------------------------
# ~/.config/devbox/<profile>/ holds this box's secret files and vault keys, outside the
# repo. Setup creates the folders when missing; what goes in them is the operator's to
# restore. Existing folders and files are only looked at (presence and mode).
setup_private_dir() { # $1 = dir; true when it, or the devbox config root above it, is 0700
  [ "$(setup_mode "$1")" = 700 ] && return 0
  local root="$HOME/.config/devbox"
  case "$1" in "$root"/*) [ "$(setup_mode "$root")" = 700 ] ;; *) return 1 ;; esac
}

setup_step_secrets() {
  [ "$(setup_conf_val "$SETUP_CONF" CREDENTIAL_FREE)" = 1 ] && return 0
  local home secrets keys map d n
  home="${DEVBOX_HOME:-$HOME/.config/devbox/$DEVBOX_PROFILE}"
  secrets=$(setup_conf_val "$SETUP_CONF" SECRETS_DIR);   : "${secrets:=$home/secrets}"
  keys=$(setup_conf_val "$SETUP_CONF" VAULT_KEYS_FILE);  : "${keys:=$home/vault-keys.json}"
  map=$(setup_conf_val "$SETUP_CONF" SECRETS_MAP);       : "${map:=$home/secrets.map}"
  for d in "$home" "$secrets"; do
    if [ -d "$d" ]; then
      if setup_private_dir "$d"; then
        setup_ok "secrets folder $d (private)"
      elif setup_may "make $d private (chmod 700)"; then
        chmod 700 "$d" && setup_done "made $d private (700)"
      else
        setup_todo "$d is readable by other users (mode $(setup_mode "$d")) — run: chmod 700 $d"
      fi
    elif setup_may "create $d (mode 700)"; then
      ( umask 077; mkdir -p "$d" ) && setup_done "created $d (700)"
    else
      setup_todo "secrets folder $d is missing — setup would create it (mode 700)"
    fi
  done
  if [ -d "$secrets" ]; then
    n=$(find "$secrets" \( -name '.*' -not -path "$secrets" \) -prune -o -type f -print 2>/dev/null | wc -l | tr -d ' ')
    if [ "$n" -gt 0 ]; then
      setup_note "$n secret file(s) to load — 'devbox up' pushes them into the box's vault"
    else
      setup_note "no secret files yet — put <project>.env files under $secrets (restore them from your backup on a new machine)"
    fi
  fi
  if [ -f "$keys" ]; then
    if [ "$(setup_mode "$keys")" = 600 ]; then
      setup_ok "vault keys file is present and private ($keys)"
    elif setup_may "make $keys private (chmod 600)"; then
      chmod 600 "$keys" && setup_done "made $keys private (600)"
    else
      setup_todo "$keys is mode $(setup_mode "$keys") — run: chmod 600 $keys"
    fi
  else
    setup_note "no vault keys file yet — a new box writes it on its first 'devbox up'; for a box that already exists, restore it to $keys"
  fi
  if [ -f "$map" ]; then
    setup_note "secrets.map present (optional: files made on the box at login)"
  else
    setup_note "no secrets.map (optional — see deploy/secrets.map.example)"
  fi
}

cmd_setup() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) SETUP_CHECK=1 ;;
      --yes|-y) SETUP_YES=1 ;;
      *) die "setup: unknown arg $1 (usage: $(basename "$0") [-p PROFILE] setup [--check | --yes])" ;;
    esac
    shift
  done
  [ "$SETUP_CHECK" = 1 ] && [ "$SETUP_YES" = 1 ] && die "setup: --check and --yes do not go together"
  if [ "$SETUP_CHECK" = 1 ]; then
    echo "setup: profile '$DEVBOX_PROFILE' — checking only, nothing will be changed"
  else
    echo "setup: profile '$DEVBOX_PROFILE'"
  fi
  setup_step_path
  setup_step_conf
  if [ -n "$SETUP_CONF" ]; then
    setup_step_tools
    setup_step_login
    setup_step_agent
    setup_step_secrets
  fi
  if [ "$SETUP_N_TODO" -gt 0 ]; then
    echo "setup: $SETUP_N_TODO thing(s) left to do (the 'todo' lines above) — then run '$(basename "$0") setup' again"
    exit 1
  fi
  local changed="nothing changed"; [ "$SETUP_N_DONE" -eq 0 ] || changed="$SETUP_N_DONE change(s) made"
  [ "$SETUP_N_WARN" -eq 0 ] || changed="$changed, $SETUP_N_WARN warning(s)"
  echo "setup: this machine is ready ($changed) — next: $(basename "$0") up"
}
