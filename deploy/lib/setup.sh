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
#   devbox setup --add-admin-key  enrol a second security key as the admin's backup
#   devbox setup --configure  when the laptop is ready and the box exists, also run
#                           `devbox configure --admin` against it without asking
#                           (and `devbox toolchain`, when the profile asks for Docker
#                           without root and the box does not have it yet)
#
# The box is the one thing setup reaches beyond this machine, and only at the very end:
# when this run changed something the box has to learn (the admin user's keys), it asks
# whether to apply it now. --yes does not answer that question; --configure does.
#
# Exit status: 0 when nothing is left to do, 1 when a "todo" remains.

SETUP_CHECK=0; SETUP_YES=0; SETUP_CONFIGURE=0; SETUP_ADD_KEY=0
SETUP_BOX_DONE=0      # set when this run configured the box
SETUP_BOX_STALE=0     # set when this run changed something `configure` must carry to the box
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
  # The password-protected folder (lib/secretsdir.sh). Closed, the folder is empty by
  # design: say so and create nothing in it (a stray file there would block opening it).
  case "$home/" in
    "$DEVBOX_SECRETS_ROOT"/*)
      if secrets_protected && ! secrets_open; then
        setup_ok "secrets folder is password-protected and closed — open it to load or edit secrets: devbox secrets open"
        return 0
      elif secrets_protected; then
        setup_ok "secrets folder is password-protected (open now — close it when done: devbox secrets close)"
      elif [ "$(uname -s)" = Darwin ]; then
        setup_note "the secrets folder is plain files — protect it with a password: devbox secrets init"
      fi ;;
  esac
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

# ---- 7. the admin user's security keys ---------------------------------------------
# A Linux workspace box gets a second user that holds sudo and is reached only with a
# FIDO2 security key (spec A7). The keys are made here, one per device: one is enough,
# a second is the backup (asked for at the time, or added later with --add-admin-key).
# Each login then needs a touch of the device — so
# enrolling needs a terminal and a person, and is never done under --check.
#
# By default the touch is all a login asks (ADMIN_KEY_PIN=0): the key file made here plus
# the device are the credential, so the key files are worth a backup — without them a
# device cannot log in, and a lost laptop means enrolling again through the console.
# With ADMIN_KEY_PIN=1 the device's PIN is asked as well, and the keys are made
# "resident": the device keeps what is needed to recreate its key file (`ssh-keygen -K`).
setup_admin_enroll() { # $1 = key file (private half), $2 = admin name, $3 = which (1|2), $4 = PIN (0|1)
  local key=$1 admin=$2 n=$3 pin=$4 keygen type opts="" what="touch it when it blinks"
  if [ -f "$key" ] && [ -f "$key.pub" ]; then
    setup_ok "admin key $n already made ($key.pub)"
    return 0
  fi
  if [ -e "$key" ] || [ -e "$key.pub" ]; then
    setup_todo "admin key $n is half there ($key / $key.pub) — move the leftover aside, or restore both from your backup"
    return 1
  fi
  keygen=$(sk_tool ssh-keygen)
  if [ -z "$keygen" ]; then
    if ! command -v brew >/dev/null 2>&1; then
      setup_todo "this machine's ssh cannot use a security key — install an OpenSSH built with FIDO support, then re-run"
      return 1
    elif setup_may "install an ssh that can use a security key (brew install openssh; the system ssh is left in place)"; then
      brew install openssh >&2 || true
      keygen=$(sk_tool ssh-keygen)
    fi
    [ -n "$keygen" ] || { setup_todo "this machine's ssh cannot use a security key — run: brew install openssh"; return 1; }
  fi
  if [ "$SETUP_CHECK" = 1 ] || [ ! -t 0 ]; then
    setup_todo "admin key $n is not made yet — run '$(basename "$0") setup' on a terminal with the security key at hand"
    return 1
  fi
  if [ "$pin" = 1 ]; then opts="-O resident -O verify-required"; what="type its PIN and touch it"; fi
  setup_may "make admin key $n now — plug in security key $n ONLY (unplug the other); you will $what" \
    || { setup_todo "admin key $n is not made yet"; return 1; }
  type=${DEVBOX_SK_TYPE:-ed25519-sk}
  # No passphrase on the key file: it is useless without the device and a touch.
  # shellcheck disable=SC2086
  if "$keygen" -t "$type" $opts -O "application=ssh:devbox-$admin" \
       -C "$admin-yk$n" -N '' -f "$key" >&2 && [ -f "$key.pub" ]; then
    setup_done "made admin key $n ($key.pub)"
  else
    if [ "$pin" = 1 ]; then
      setup_todo "admin key $n was not made — ADMIN_KEY_PIN=1 needs a FIDO2 PIN set on the device first; an older device may need: DEVBOX_SK_TYPE=ecdsa-sk $(basename "$0") setup"
    else
      setup_todo "admin key $n was not made — was the device plugged in and touched? an older device may need: DEVBOX_SK_TYPE=ecdsa-sk $(basename "$0") setup"
    fi
    return 1
  fi
}

setup_step_admin() {
  local os admin files f n=0 k1 k2 rel1 rel2 ready=1 pin
  os=$(setup_conf_val "$SETUP_CONF" OS); : "${os:=linux}"
  [ "$os" = linux ] || return 0
  [ "$(setup_conf_val "$SETUP_CONF" CREDENTIAL_FREE)" = 1 ] && return 0
  admin=$(setup_conf_val "$SETUP_CONF" ADMIN_USER); : "${admin:=ghost}"
  files=$(setup_conf_val "$SETUP_CONF" ADMIN_PUBKEY_FILES)
  if [ -n "$files" ]; then
    for f in $files; do
      n=$((n + 1))
      if [ -f "$f" ] && [ -f "${f%.pub}" ]; then
        setup_ok "admin key $f"
      else
        setup_todo "admin key $f (or its private half) is missing — restore both files from your backup (with ADMIN_KEY_PIN=1: plug in the key, then cd ~/.ssh && ssh-keygen -K)"
      fi
    done
    if [ "$n" -lt 2 ]; then
      if [ "$SETUP_ADD_KEY" = 1 ]; then
        setup_admin_add_backup "$admin" "$files"
      else
        setup_warn "one admin key and no backup: if that security key is lost or breaks, the provider's console is the only way in — add a second any time with: $(basename "$0") setup --add-admin-key"
      fi
    fi
    if [ -n "$(sk_tool ssh)" ]; then
      setup_ok "an ssh that can use a security key is installed"
    else
      setup_todo "this machine's ssh cannot use a security key — run: brew install openssh"
    fi
    return 0
  fi
  if [ "$SETUP_CONF" != "$CONF" ]; then
    setup_todo "the admin user's security keys are not set up — create the config first"
    return 0
  fi
  case "$admin" in ''|*[!a-z0-9_-]*) setup_todo "ADMIN_USER in $CONF is not a valid user name"; return 0 ;; esac
  k1="$HOME/.ssh/id_${admin}_yk1"; k2="$HOME/.ssh/id_${admin}_yk2"
  pin=$(setup_conf_val "$SETUP_CONF" ADMIN_KEY_PIN); [ "$pin" = 1 ] || pin=0
  setup_admin_enroll "$k1" "$admin" 1 "$pin" || return 0
  # A second key is a backup, and optional: one device at a time, and only when the
  # operator says they have one (a key file already made counts as a yes). --yes does
  # not answer for a device that may not exist.
  local have2=0 list
  if [ -f "$k2" ] && [ -f "$k2.pub" ]; then
    have2=1
  elif [ "$SETUP_ADD_KEY" = 1 ] || { [ "$SETUP_YES" = 0 ] && [ -t 0 ] && setup_may "do you have a second security key to enrol as a backup now"; }; then
    have2=1
  fi
  if [ "$have2" = 1 ]; then
    setup_admin_enroll "$k2" "$admin" 2 "$pin" || return 0
    if [ "$(cut -d' ' -f2 "$k1.pub")" = "$(cut -d' ' -f2 "$k2.pub")" ]; then
      setup_todo "both admin key files hold the same key — remove $k2 and $k2.pub, then enrol the second device"
      return 0
    fi
  fi
  rel1="\$HOME/${k1#"$HOME"/}.pub"; rel2="\$HOME/${k2#"$HOME"/}.pub"
  list=$rel1; [ "$have2" = 0 ] || list="$rel1 $rel2"
  if setup_may "add the admin user '$admin' and its key(s) to $CONF"; then
    {
      printf '\n# --- Admin user (hardware security key login + sudo; added by devbox setup) ---\n'
      grep -q '^ADMIN_USER=' "$CONF" || printf 'ADMIN_USER=%s\n' "$admin"
      printf 'ADMIN_PUBKEY_FILES="%s"\n' "$list"
    } >> "$CONF"
    setup_done "added the admin user '$admin' to $CONF"
    [ "$pin" = 1 ] || setup_note "back up the key file(s) $k1$([ "$have2" = 0 ] || printf ', %s' "$k2") and their .pub — each is useless without its device, and a device is useless without its file"
    [ "$have2" = 1 ] || setup_warn "one admin key and no backup: if that security key is lost or breaks, the provider's console is the only way in — add a second any time with: $(basename "$0") setup --add-admin-key"
    SETUP_BOX_STALE=1
  else
    setup_todo "the admin key is made but not in the config — setup would add ADMIN_USER and ADMIN_PUBKEY_FILES to $CONF"
  fi
}

# setup_admin_add_backup ADMIN "<configured key files>" — `setup --add-admin-key`: enrol a
# second security key next to the one already configured, and name it in the config.
# ---- the Touch ID key for the vault commands (spec A8) -----------------------------
# Once a box's vault is locked (`devbox vault migrate`), unseal/load/refresh log in with a
# key of their own. On a Mac that is a Secure Enclave key held by Secretive, which asks
# for Touch ID on each use and cannot be copied or forwarded. Secretive is a GUI app and
# making a key needs a finger, so setup cannot do that part: it says what to do, then
# picks the key up by its name on the next run and records it in the conf.
# ---- Touch ID keys, made by macOS itself -------------------------------------------
# macOS can make a key inside the Secure Enclave that needs Touch ID for every use and
# cannot be copied off the machine (`sc_auth create-ctk-identity`), and its ssh can use
# such a key through /usr/lib/ssh-keychain.dylib. So setup makes the two keys itself —
# the vault admin key and the login key — with no extra app and nothing to click beyond
# the fingerprint prompt macOS shows.
#
# What lands in ~/.ssh is a "handle" file and its .pub. The handle is not the key: it
# only names the key inside the Secure Enclave, and is useless on another machine.
SETUP_TOUCH_PROVIDER=/usr/lib/ssh-keychain.dylib
setup_touch_native() {   # true when this Mac can make and use such keys
  local help
  [ "$(uname -s)" = Darwin ] && [ -f "$SETUP_TOUCH_PROVIDER" ] && [ -x /usr/bin/ssh-keygen ] \
    && command -v sc_auth >/dev/null 2>&1 || return 1
  # sc_auth with no arguments prints its usage and exits non-zero: read the text, not the status.
  help=$(sc_auth 2>&1 || true)
  case "$help" in *create-ctk-identity*) return 0 ;; *) return 1 ;; esac
}
setup_touch_fp() {       # $1 = label -> the key's SHA256 fingerprint, or nothing
  sc_auth list-ctk-identities -t ssh 2>/dev/null | awk -v l="$1" 'NR > 1 && $4 == l && !seen { print $2; seen = 1 }'
}
# setup_touch_key LABEL HANDLE — make the key if there is none of that name, and write
# its handle to HANDLE and HANDLE.pub. ssh-keygen can only export all such keys at once,
# under one file name, so export repeatedly, keeping a different one each time, until the
# fingerprint is the one wanted.
setup_touch_key() {
  local label=$1 handle=$2 fp n k d i got
  fp=$(setup_touch_fp "$label")
  if [ -z "$fp" ]; then
    echo "        making the Touch ID key '$label' — macOS will ask for your fingerprint or password" >&2
    sc_auth create-ctk-identity -l "$label" -k p-256-ne -t bio >&2 || return 1
    fp=$(setup_touch_fp "$label")
    [ -n "$fp" ] || return 1
  fi
  n=$(sc_auth list-ctk-identities 2>/dev/null | awk 'NR > 1' | grep -c . || true)
  k=0
  while [ "$k" -le "$n" ]; do
    d=$(mktemp -d)
    # ssh-keygen asks a "PIN for authenticator" question, as it would of a USB security
    # key. These keys have no PIN, so a helper answers with an empty line; without it the
    # question lands on the terminal. Its "overwrite?" question is read from stdin:
    # k times "yes", then "no".
    printf '#!/bin/sh\necho\n' > "$d/nopin"; chmod 0700 "$d/nopin"
    ( cd "$d" && { i=0; while [ "$i" -lt "$k" ]; do echo y; i=$((i + 1)); done
                   i=0; while [ "$i" -lt 40 ]; do echo n; i=$((i + 1)); done; } \
        | SSH_ASKPASS="$d/nopin" SSH_ASKPASS_REQUIRE=force DISPLAY="${DISPLAY:-none}" \
          /usr/bin/ssh-keygen -w "$SETUP_TOUCH_PROVIDER" -K -N "" >/dev/null 2>&1 ) || true
    got=""
    [ -f "$d/id_ecdsa_sk_rk.pub" ] && got=$(ssh-keygen -lf "$d/id_ecdsa_sk_rk.pub" 2>/dev/null | awk '{ print $2 }')
    if [ "$got" = "$fp" ]; then
      ( umask 077; mkdir -p "$(dirname "$handle")" )
      install -m 0600 "$d/id_ecdsa_sk_rk" "$handle"
      awk -v c="$label" '{ print $1, $2, c }' "$d/id_ecdsa_sk_rk.pub" > "$handle.pub"
      rm -rf "$d"
      return 0
    fi
    rm -rf "$d"
    k=$((k + 1))
  done
  return 1
}

SETUP_VAULT_KEY_NAME=devbox-touch-vault
setup_step_vaultkey() {
  [ "$(setup_conf_val "$SETUP_CONF" OS)" = windows ] && return 0
  [ "$(setup_conf_val "$SETUP_CONF" CREDENTIAL_FREE)" = 1 ] && return 0
  local have sock pub line rel
  have=$(setup_conf_val "$SETUP_CONF" VAULT_ADMIN_PUBKEY_FILE)
  sock=$(setup_conf_val "$SETUP_CONF" TOUCHID_AGENT_SOCK)
  : "${sock:=$HOME/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh}"
  if [ -n "$have" ]; then
    if [ ! -f "$have" ]; then
      setup_todo "vault admin key $have is missing (VAULT_ADMIN_PUBKEY_FILE in $SETUP_CONF)"
    elif [ -f "${have%.pub}" ] && [ "${have%.pub}" != "$have" ]; then
      case "$(awk '{ print $1; exit }' "$have")" in
        sk-*) setup_ok "vault admin key $have (Touch ID, built into macOS)" ;;
        *)    setup_ok "vault admin key $have (a plain key file — no Touch ID)" ;;
      esac
    elif [ -S "$sock" ]; then
      setup_ok "vault admin key $have (Touch ID, held by Secretive)"
    else
      setup_todo "vault admin key is set, but Secretive is not running — open the Secretive app"
    fi
    return 0
  fi
  [ "$(uname -s)" = Darwin ] || return 0
  if [ -z "$(setup_conf_val "$SETUP_CONF" TOUCHID_AGENT_SOCK)" ] && setup_touch_native; then
    # The usual way: a key made by macOS itself. It takes a person (the fingerprint).
    pub="$HOME/.ssh/devbox_touch_vault.pub"; rel="\$HOME/.ssh/devbox_touch_vault.pub"
    if [ ! -t 0 ] || ! setup_may "make a Touch ID key for this profile's vault commands (unseal, load, allow)"; then
      setup_note "optional, for a locked vault: no Touch ID key for the vault commands yet — run setup on a terminal and it makes one"
      return 0
    fi
    if setup_touch_key "$SETUP_VAULT_KEY_NAME" "${pub%.pub}"; then
      {
        printf '\n# --- Vault admin key (Touch ID; used once the vault is locked; added by devbox setup) ---\n'
        printf 'VAULT_ADMIN_PUBKEY_FILE="%s"\n' "$rel"
      } >> "$CONF"
      setup_done "made the Touch ID key '$SETUP_VAULT_KEY_NAME' and recorded it as this profile's vault admin key"
      SETUP_BOX_STALE=1
    else
      setup_todo "could not make the Touch ID key '$SETUP_VAULT_KEY_NAME' (see above) — run setup again"
    fi
    return 0
  fi
  if [ ! -S "$sock" ]; then
    setup_note "optional, for a locked vault: this machine cannot make Touch ID keys by itself — use Secretive, with a key named '$SETUP_VAULT_KEY_NAME'"
    return 0
  fi
  line=$(SSH_AUTH_SOCK="$sock" ssh-add -L 2>/dev/null | awk -v n="$SETUP_VAULT_KEY_NAME" '$3 == n || index($3, n "@") == 1 { print; exit }') || true
  if [ -z "$line" ]; then
    setup_note "Secretive is running but has no key named '$SETUP_VAULT_KEY_NAME' — create one with 'Require Authentication', then run setup again"
    return 0
  fi
  pub="$HOME/.ssh/devbox_vault_admin.pub"; rel="\$HOME/.ssh/devbox_vault_admin.pub"
  if setup_may "use the Touch ID key '$SETUP_VAULT_KEY_NAME' for this profile's vault commands"; then
    ( umask 077; mkdir -p "$HOME/.ssh" )
    [ -f "$pub" ] || printf '%s\n' "$line" > "$pub"
    {
      printf '\n# --- Vault admin key (Touch ID; used once the vault is locked; added by devbox setup) ---\n'
      printf 'VAULT_ADMIN_PUBKEY_FILE="%s"\n' "$rel"
    } >> "$CONF"
    setup_done "recorded the Touch ID key '$SETUP_VAULT_KEY_NAME' as this profile's vault admin key ($pub)"
    SETUP_BOX_STALE=1
  else
    setup_todo "Touch ID key '$SETUP_VAULT_KEY_NAME' is ready but not recorded for this profile — setup would add it to $SETUP_CONF"
  fi
}

# ---- the Touch ID login key ---------------------------------------------------------
# Optional (spec A10): log in to the box as the login user with a Touch ID key, one touch
# per burst of commands. Setup looks for a Secretive key named SETUP_LOGIN_KEY_NAME. When
# the box already exists it adds the key there over today's login and proves a login with
# it BEFORE the profile is switched over; the keys that worked before keep working.
SETUP_LOGIN_KEY_NAME=devbox-touch-login
setup_step_loginkey() {
  local have sock pub line rel res
  have=$(setup_conf_val "$SETUP_CONF" LOGIN_PUBKEY_FILE)
  sock=$(setup_conf_val "$SETUP_CONF" TOUCHID_AGENT_SOCK)
  : "${sock:=$HOME/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh}"
  if [ -n "$have" ]; then
    if [ ! -f "$have" ]; then
      setup_todo "login key $have is missing (LOGIN_PUBKEY_FILE in $SETUP_CONF)"
    elif [ -f "${have%.pub}" ] && [ "${have%.pub}" != "$have" ]; then
      case "$(awk '{ print $1; exit }' "$have")" in
        sk-*) setup_ok "login key $have (Touch ID, built into macOS)" ;;
        *)    setup_ok "login key $have (a plain key file — no Touch ID)" ;;
      esac
    elif [ -S "$sock" ]; then
      setup_ok "login key $have (Touch ID, held by Secretive)"
    else
      setup_todo "the login key is set, but Secretive is not running — open the Secretive app"
    fi
    return 0
  fi
  [ "$(uname -s)" = Darwin ] || [ -n "$(setup_conf_val "$SETUP_CONF" TOUCHID_AGENT_SOCK)" ] || return 0
  local native=0
  if [ -z "$(setup_conf_val "$SETUP_CONF" TOUCHID_AGENT_SOCK)" ] && setup_touch_native; then native=1; fi
  if [ "$native" = 1 ]; then
    pub="$HOME/.ssh/devbox_touch_login.pub"; rel="\$HOME/.ssh/devbox_touch_login.pub"
    if [ ! -t 0 ] || ! setup_may "log in to this profile's box with a Touch ID key (one touch per burst of commands)"; then
      setup_note "optional, Touch ID to log in to the box: no key yet — run setup on a terminal and it makes one"
      return 0
    fi
    setup_touch_key "$SETUP_LOGIN_KEY_NAME" "${pub%.pub}" \
      || { setup_todo "could not make the Touch ID key '$SETUP_LOGIN_KEY_NAME' (see above) — run setup again"; return 0; }
    echo "        proving a login with the new key — macOS will ask for your fingerprint" >&2
  else
    if [ ! -S "$sock" ]; then
      setup_note "optional, Touch ID to log in to the box: this machine cannot make Touch ID keys by itself — use Secretive, with a key named '$SETUP_LOGIN_KEY_NAME'"
      return 0
    fi
    line=$(SSH_AUTH_SOCK="$sock" ssh-add -L 2>/dev/null | awk -v n="$SETUP_LOGIN_KEY_NAME" '$3 == n || index($3, n "@") == 1 { print; exit }') || true
    if [ -z "$line" ]; then
      setup_note "optional, Touch ID to log in to the box: Secretive has no key named '$SETUP_LOGIN_KEY_NAME' — create one with 'Require Authentication', then run setup again"
      return 0
    fi
    pub="$HOME/.ssh/devbox_login.pub"; rel="\$HOME/.ssh/devbox_login.pub"
    if ! setup_may "log in to this profile's box with the Touch ID key '$SETUP_LOGIN_KEY_NAME'"; then
      setup_todo "Touch ID key '$SETUP_LOGIN_KEY_NAME' is ready but not used by this profile — setup would add it to the box and to $SETUP_CONF"
      return 0
    fi
    ( umask 077; mkdir -p "$HOME/.ssh" )
    [ -f "$pub" ] || printf '%s\n' "$line" > "$pub"
  fi
  res=$( ( load_conf; LOGIN_PUBKEY_FILE=""; login_enroll "$pub" ) ) || res=fail
  case "$res" in
    ok)    setup_note "added the key to the box and logged in with it" ;;
    nobox) setup_note "no box yet — it will accept this key from its first boot" ;;
    *)     setup_todo "could not add the Touch ID login key to the box, or log in with it (see above) — nothing was switched; run setup again"
           return 0 ;;
  esac
  {
    printf '\n# --- Login key (Touch ID; one touch per burst of commands; added by devbox setup) ---\n'
    printf 'LOGIN_PUBKEY_FILE="%s"\n' "$rel"
  } >> "$CONF"
  setup_done "this profile now logs in with the Touch ID key '$SETUP_LOGIN_KEY_NAME' ($pub) — the keys that worked before still work"
}

# ---- Docker without root -------------------------------------------------------------
# A box with the admin user is one that will be locked out (spec A16): its login user then
# loses the docker group, so its sessions should already be using their own rootless
# daemon. Setup records that choice in the profile once; the box learns it in the last
# step (`devbox toolchain`). A profile that already says which daemon it wants is left alone.
SETUP_DOCKER_STALE=0
setup_step_docker() {
  local os have
  os=$(setup_conf_val "$SETUP_CONF" OS); : "${os:=linux}"
  [ "$os" = linux ] || return 0
  [ "$(setup_conf_val "$SETUP_CONF" CREDENTIAL_FREE)" = 1 ] && return 0
  [ -n "$(setup_conf_val "$SETUP_CONF" ADMIN_PUBKEY_FILES)" ] || return 0
  have=$(setup_conf_val "$SETUP_CONF" DOCKER_DEFAULT)
  case "$have" in
    rootless) setup_ok "sessions on the box use Docker without root (DOCKER_DEFAULT=rootless)"; return 0 ;;
    system)   setup_note "sessions on the box use the system Docker (DOCKER_DEFAULT=system in $SETUP_CONF) — the final lock-out needs 'rootless'"; return 0 ;;
    '') ;;
    *)        setup_todo "DOCKER_DEFAULT in $SETUP_CONF must be 'system' or 'rootless'"; return 0 ;;
  esac
  [ "$SETUP_CONF" = "$CONF" ] || return 0
  # A choice about an existing profile, so it takes a person at a terminal (as the Touch ID
  # keys do): an unattended run leaves the config as it is.
  if [ -t 0 ] && setup_may "use Docker without root for this profile's sessions (the system Docker stays installed)"; then
    {
      printf '\n# --- Docker without root for the login user (added by devbox setup; "system" switches back) ---\n'
      printf 'DOCKER_DEFAULT=rootless\n'
    } >> "$CONF"
    setup_done "this profile's sessions will use Docker without root (DOCKER_DEFAULT=rootless in $CONF)"
    SETUP_DOCKER_STALE=1
  else
    setup_note "optional, needed before the final lock-out: Docker without root — setup would add DOCKER_DEFAULT=rootless to $SETUP_CONF"
  fi
}

# The box's side of that choice. Runs only when nothing is left to do here and a box
# exists; like the step above it, --yes does not answer for the box, --configure does.
SETUP_DOCKER_RULE=/etc/ssh/sshd_config.d/95-devbox-docker.conf
setup_step_toolchain() {
  [ "$SETUP_CHECK" = 0 ] && [ "$SETUP_N_TODO" -eq 0 ] || return 0
  [ "$(setup_conf_val "$SETUP_CONF" DOCKER_DEFAULT)" = rootless ] || return 0
  [ "$SETUP_CONF" = "$CONF" ] || return 0
  local exists state
  exists=$( ( load_conf; prov_exists ) 2>/dev/null || true )
  [ -n "$exists" ] || return 0
  if [ "$SETUP_DOCKER_STALE" != 1 ] && [ "$SETUP_CONFIGURE" != 1 ]; then
    # An earlier run may have recorded the choice without applying it: ask the box.
    state=$( ( load_conf; ip=$(prov_ip 2>/dev/null) && [ -n "$ip" ] \
               && ssh_box "$ip" "test -e $SETUP_DOCKER_RULE && echo there || echo absent" </dev/null ) 2>/dev/null || true )
    case "$state" in
      there)  setup_ok "the box's sessions use Docker without root"; return 0 ;;
      absent) setup_note "the box does not use Docker without root yet" ;;
      *)      setup_note "could not ask the box whether it uses Docker without root — check with: $(basename "$0") toolchain"; return 0 ;;
    esac
  fi
  SETUP_BOX_EXISTS=1
  if [ "$SETUP_CONFIGURE" = 1 ] || { [ "$SETUP_YES" = 0 ] && setup_may "install it on the box now ($(basename "$0") toolchain)"; }; then
    if ( cmd_toolchain ); then
      setup_done "the box's sessions now use Docker without root — run your projects' tests to see they still pass"
      SETUP_DOCKER_STALE=0
    else
      setup_todo "installing Docker without root on the box failed (see above) — fix it, then run: $(basename "$0") toolchain"
    fi
  else
    SETUP_DOCKER_STALE=1
    setup_note "the box does not use it yet — apply it with: $(basename "$0") toolchain"
  fi
}

setup_admin_add_backup() {
  local admin=$1 first=$2 k2 pin rel2
  k2="$HOME/.ssh/id_${admin}_yk2"
  pin=$(setup_conf_val "$SETUP_CONF" ADMIN_KEY_PIN); [ "$pin" = 1 ] || pin=0
  setup_admin_enroll "$k2" "$admin" 2 "$pin" || return 0
  if [ "$(cut -d' ' -f2 "$first" 2>/dev/null)" = "$(cut -d' ' -f2 "$k2.pub")" ]; then
    setup_todo "the new key file holds the same key as the first — remove $k2 and $k2.pub, then enrol the other device"
    return 0
  fi
  if setup_may "add the backup key to ADMIN_PUBKEY_FILES in $CONF"; then
    rel2="\$HOME/${k2#"$HOME"/}.pub"
    # The line is rewritten in a copy that then replaces the config in one step.
    ADD="$rel2" awk '/^ADMIN_PUBKEY_FILES=/ { sub(/"[[:space:]]*$/, " " ENVIRON["ADD"] "\""); } { print }' "$CONF" > "$CONF.setup.$$" \
      && grep -q "id_${admin}_yk2.pub" "$CONF.setup.$$" && mv "$CONF.setup.$$" "$CONF" \
      || { rm -f "$CONF.setup.$$"; setup_todo "could not add the key to $CONF — append its path to ADMIN_PUBKEY_FILES by hand: $rel2"; return 0; }
    setup_done "added the backup admin key to $CONF"
    SETUP_BOX_STALE=1
  else
    setup_todo "the backup key is made but not in the config — setup would add it to ADMIN_PUBKEY_FILES in $CONF"
  fi
}

# ---- 8. the box (only when asked) ---------------------------------------------------
# Everything above is this machine. This is the hand-over to `devbox configure`, which
# is what changes a box. It runs only when nothing is left to do here, a box exists, and
# either --configure was given or this run changed something the box must learn and the
# operator says yes on a terminal. It never creates a box.
setup_step_box() {
  [ "$SETUP_CHECK" = 0 ] && [ "$SETUP_N_TODO" -eq 0 ] || return 0
  local exists
  exists=$( ( load_conf; prov_exists ) 2>/dev/null || true )
  if [ -z "$exists" ]; then
    [ "$SETUP_CONFIGURE" = 1 ] || [ "$SETUP_BOX_STALE" = 1 ] || return 0
    setup_note "no box yet — '$(basename "$0") up' creates one, already set up this way"
    return 0
  fi
  # Nothing changed in this run? An earlier run may still have left the box behind (one
  # that stopped at a 'todo', say): ask the box, which needs no root.
  if [ "$SETUP_CONFIGURE" != 1 ] && [ "$SETUP_BOX_STALE" != 1 ]; then
    ( load_conf; declare -F os_admin_stale >/dev/null || exit 1
      ip=$(prov_ip 2>/dev/null) && [ -n "$ip" ] && os_admin_stale "$ip" ) >/dev/null 2>&1 || return 0
    setup_note "the box's root-owned part is behind this machine's setup"
  fi
  SETUP_BOX_EXISTS=1
  if [ "$SETUP_CONFIGURE" = 1 ] || { [ "$SETUP_YES" = 0 ] && setup_may "apply this to the box now ($(basename "$0") configure --admin)"; }; then
    if ( cmd_configure --admin ); then
      setup_done "configured the box"
      SETUP_BOX_DONE=1
    else
      setup_todo "configuring the box failed (see above) — fix it, then run: $(basename "$0") configure --admin"
    fi
  else
    setup_note "the box does not know about this yet — apply it with: $(basename "$0") admin configure"
  fi
}

cmd_setup() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) SETUP_CHECK=1 ;;
      --yes|-y) SETUP_YES=1 ;;
      --configure) SETUP_CONFIGURE=1 ;;
      --add-admin-key) SETUP_ADD_KEY=1 ;;
      *) die "setup: unknown arg $1 (usage: $(basename "$0") [-p PROFILE] setup [--check | --yes] [--configure] [--add-admin-key])" ;;
    esac
    shift
  done
  [ "$SETUP_CHECK" = 1 ] && [ "$SETUP_YES" = 1 ] && die "setup: --check and --yes do not go together"
  [ "$SETUP_CHECK" = 1 ] && [ "$SETUP_CONFIGURE" = 1 ] && die "setup: --check and --configure do not go together"
  [ "$SETUP_CHECK" = 1 ] && [ "$SETUP_ADD_KEY" = 1 ] && die "setup: --check and --add-admin-key do not go together"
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
    setup_step_admin
    setup_step_vaultkey
    setup_step_loginkey
    setup_step_docker
    setup_step_box
    setup_step_toolchain
  fi
  if [ "$SETUP_N_TODO" -gt 0 ]; then
    echo "setup: $SETUP_N_TODO thing(s) left to do (the 'todo' lines above) — then run '$(basename "$0") setup' again"
    exit 1
  fi
  local changed="nothing changed"; [ "$SETUP_N_DONE" -eq 0 ] || changed="$SETUP_N_DONE change(s) made"
  [ "$SETUP_N_WARN" -eq 0 ] || changed="$changed, $SETUP_N_WARN warning(s)"
  # Name the profile in the next command when it is not the default one.
  local cli; cli=$(basename "$0"); [ "$DEVBOX_PROFILE" = default ] || cli="$cli -p $DEVBOX_PROFILE"
  if [ "$SETUP_DOCKER_STALE" = 1 ]; then
    echo "setup: this machine is ready ($changed) — the box does not use Docker without root yet; apply it with: $cli toolchain"
  elif [ "$SETUP_BOX_DONE" = 1 ]; then
    echo "setup: this machine and the box are ready ($changed) — next, prove the admin key: $cli admin check"
  else
    if [ "${SETUP_BOX_EXISTS:-0}" = 1 ]; then echo "setup: this machine is ready ($changed) — the box does not know yet; apply it with: $cli configure --admin"
    else echo "setup: this machine is ready ($changed)"; fi
  fi
}
