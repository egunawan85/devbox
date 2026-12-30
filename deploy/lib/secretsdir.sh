# shellcheck shell=bash
# The protected secrets folder (spec A9) — macOS operator machines.
#
# ~/.config/devbox holds the master copies: every profile's secret files, secrets.map and
# vault-keys.json (the unseal key and root token), plus a local git history of them. As
# plain files, any program running as the operator can read them and a lost laptop
# exposes them.
#
# `devbox secrets init` moves all of it into one AES-256 encrypted disk image
# (~/.config/devbox.sparseimage) that is opened AT ~/.config/devbox. Open, it is the same
# folder with the same files, edited the same way. Closed, the folder is empty and the
# image is one scrambled file, safe to copy anywhere as a backup.
#
#   devbox secrets init     create the image, copy the folder in, check the copy, switch
#   devbox secrets open     ask for the password and open it
#   devbox secrets close    eject it
#   devbox secrets status   open / closed / not protected
#
# Nothing is deleted: init keeps the plain folder beside it as ~/.config/devbox.plain-<date>
# until the operator removes it. Commands that read the folder (vault …, configure, up)
# stop with "run: devbox secrets open" while it is closed, instead of seeing an empty one.
#
# It closes itself: DEVBOX_SECRETS_AUTOCLOSE minutes (default 30; 0 = never) after it was
# opened or last used by a devbox command that reads it. A small background watcher does
# this; it never forces: while a program still has a file in it open, it waits and
# tries again, so an unsaved edit is not lost.
#
# What it does not do: while the folder is open, programs running as the operator can
# read it. It protects the closed state — theft, backups, and malware that is not there at
# the right moment.

: "${DEVBOX_SECRETS_ROOT:=$HOME/.config/devbox}"
: "${DEVBOX_SECRETS_IMAGE:=$HOME/.config/devbox.sparseimage}"

: "${DEVBOX_SECRETS_AUTOCLOSE:=30}"
secrets_deadline_file() { printf '%s.autoclose' "$DEVBOX_SECRETS_IMAGE"; }
# (Re)start the countdown, and make sure one watcher is running. The watcher compares the
# clock with the deadline every 20 seconds, so a laptop that slept still closes on time.
secrets_autoclose_arm() {
  local dl pidf pid
  dl=$(secrets_deadline_file); pidf="$dl.pid"
  case "$DEVBOX_SECRETS_AUTOCLOSE" in ''|*[!0-9]*) die "DEVBOX_SECRETS_AUTOCLOSE must be a number of minutes, got '$DEVBOX_SECRETS_AUTOCLOSE'" ;; esac
  if [ "$DEVBOX_SECRETS_AUTOCLOSE" = 0 ]; then rm -f "$dl"; return 0; fi
  secrets_protected && secrets_open || return 0
  ( umask 077; echo $(( $(date +%s) + DEVBOX_SECRETS_AUTOCLOSE * 60 )) > "$dl" )
  pid=$(cat "$pidf" 2>/dev/null || true)
  case "$pid" in ''|*[!0-9]*) ;; *) if kill -0 "$pid" 2>/dev/null; then return 0; fi ;; esac
  DL="$dl" ROOT="$DEVBOX_SECRETS_ROOT" TICK="${DEVBOX_SECRETS_TICK:-20}" nohup bash -c '
    cd /
    while sleep "$TICK"; do
      [ -f "$DL" ] || break
      [ "$(stat -f %d "$ROOT" 2>/dev/null)" != "$(stat -f %d "$(dirname "$ROOT")" 2>/dev/null)" ] || break
      [ "$(date +%s)" -ge "$(cat "$DL" 2>/dev/null || echo 0)" ] || continue
      if hdiutil detach "$ROOT" >/dev/null 2>&1; then break; fi
    done
    rm -f "$DL" "$DL.pid"' >/dev/null 2>&1 </dev/null &
  echo $! > "$pidf"
  disown 2>/dev/null || true
}
secrets_autoclose_note() {
  local dl t; dl=$(secrets_deadline_file)
  [ -f "$dl" ] || return 0
  t=$(date -r "$(cat "$dl")" +%H:%M 2>/dev/null) || return 0
  printf 'it closes itself at %s (or when its files are no longer in use after that)' "$t"
}

secrets_protected() { [ -f "$DEVBOX_SECRETS_IMAGE" ]; }
# Open == a filesystem of its own is mounted at the folder.
secrets_open() {
  [ -d "$DEVBOX_SECRETS_ROOT" ] || return 1
  [ "$(stat -f %d "$DEVBOX_SECRETS_ROOT" 2>/dev/null)" != "$(stat -f %d "$(dirname "$DEVBOX_SECRETS_ROOT")" 2>/dev/null)" ]
}
# For commands that read the folder: open it first (at a terminal), or refuse. A profile whose home is
# elsewhere (DEVBOX_HOME set in its conf) is not in the image, so it is left alone.
secrets_need_open() {
  secrets_protected || return 0
  case "${DEVBOX_HOME:-$DEVBOX_SECRETS_ROOT}/" in "$DEVBOX_SECRETS_ROOT"/*) ;; *) return 0 ;; esac
  if ! secrets_open; then
    # At a terminal, ask for its password here; anything else is told how to open it.
    [ -t 0 ] && [ -t 2 ] || die "the secrets folder is closed — open it first: $(basename "$0") secrets open"
    log "the secrets folder is closed and this command reads it: opening it (its password)"
    secrets_cmd_open
  fi
  secrets_autoclose_arm   # in use: the countdown starts again
}

# hdiutil reads the password from the terminal; with no terminal (tests) it is read from
# stdin, NUL-terminated as hdiutil wants it. It is never an argument or a file.
secrets_hdiutil() {
  if [ -t 0 ]; then hdiutil "$@"; else hdiutil "$@" -stdinpass; fi
}

secrets_cmd_open() {
  secrets_protected || die "no protected folder yet — create it with: $(basename "$0") secrets init"
  if secrets_open; then log "secrets folder: already open ($DEVBOX_SECRETS_ROOT)"; return 0; fi
  mkdir -p "$DEVBOX_SECRETS_ROOT"; chmod 700 "$DEVBOX_SECRETS_ROOT"
  [ -z "$(ls -A "$DEVBOX_SECRETS_ROOT" 2>/dev/null)" ] \
    || die "$DEVBOX_SECRETS_ROOT is not empty while closed — move those files aside first (opening would hide them)"
  secrets_hdiutil attach "$DEVBOX_SECRETS_IMAGE" -mountpoint "$DEVBOX_SECRETS_ROOT" -nobrowse -owners on >/dev/null \
    || die "could not open the secrets folder (wrong password?)"
  secrets_autoclose_arm
  log "secrets folder: open at $DEVBOX_SECRETS_ROOT — close it when done: $(basename "$0") secrets close"
  [ -z "$(secrets_autoclose_note)" ] || log "$(secrets_autoclose_note)"
}

secrets_cmd_close() {
  secrets_open || { log "secrets folder: already closed"; return 0; }
  secrets_protected || die "$DEVBOX_SECRETS_ROOT is a mounted volume, but not one devbox made — leaving it alone"
  hdiutil detach "$DEVBOX_SECRETS_ROOT" >/dev/null \
    || die "could not close the secrets folder — a program still has a file in it open (an editor? a terminal sitting in that folder?)"
  rm -f "$(secrets_deadline_file)"
  log "secrets folder: closed"
}

secrets_cmd_status() {
  if ! secrets_protected; then echo "secrets folder: NOT protected — plain files at $DEVBOX_SECRETS_ROOT (protect it with: $(basename "$0") secrets init)"
  elif secrets_open; then
    # One write, so a reader that stops at the first line (grep -q) does not break the pipe.
    local n; n=$(secrets_autoclose_note)
    printf 'secrets folder: open at %s (image: %s)%s\n' "$DEVBOX_SECRETS_ROOT" "$DEVBOX_SECRETS_IMAGE" "${n:+$(printf '\n  %s' "$n")}"
  else echo "secrets folder: closed (image: $DEVBOX_SECRETS_IMAGE)"; fi
}

secrets_cmd_init() {
  [ "$(uname -s)" = Darwin ] || die "the protected folder uses macOS disk images — not available on this machine"
  secrets_protected && die "already protected: $DEVBOX_SECRETS_IMAGE exists"
  secrets_open && die "$DEVBOX_SECRETS_ROOT is already a mounted volume"
  [ -d "$DEVBOX_SECRETS_ROOT" ] || { mkdir -p "$DEVBOX_SECRETS_ROOT"; chmod 700 "$DEVBOX_SECRETS_ROOT"; }
  local size="${DEVBOX_SECRETS_SIZE:-500m}" tmp aside pass=""
  tmp=$(mktemp -d "$(dirname "$DEVBOX_SECRETS_ROOT")/.devbox-init.XXXXXX"); chmod 700 "$tmp"
  aside="$DEVBOX_SECRETS_ROOT.plain-$(date +%Y%m%d-%H%M%S)"
  log "creating the encrypted image $DEVBOX_SECRETS_IMAGE (AES-256)"
  if [ -t 0 ]; then
    local again=""
    echo "Choose a password. It is the only way in: keep it in your password manager and on paper." >&2
    printf 'password (hidden): ' >&2; IFS= read -rs pass; printf '\n' >&2
    printf 'once more: ' >&2;         IFS= read -rs again; printf '\n' >&2
    [ "$pass" = "$again" ] || { rmdir "$tmp"; die "the two passwords differ — nothing was created"; }
    again=""
  else
    IFS= read -r -d '' pass || true      # no terminal (tests): the password on stdin
  fi
  [ -n "$pass" ] || { rmdir "$tmp"; die "an empty password is not allowed — nothing was created"; }
  printf '%s\0' "$pass" | hdiutil create -type SPARSE -size "$size" -fs APFS -encryption AES-256 -volname devbox-secrets -stdinpass "$DEVBOX_SECRETS_IMAGE" >/dev/null \
    || { rmdir "$tmp"; die "could not create the image"; }
  printf '%s\0' "$pass" | hdiutil attach "$DEVBOX_SECRETS_IMAGE" -mountpoint "$tmp" -nobrowse -owners on -stdinpass >/dev/null \
    || { rmdir "$tmp"; die "could not open the new image — it is left at $DEVBOX_SECRETS_IMAGE; remove it and start again"; }
  log "copying $DEVBOX_SECRETS_ROOT into it"
  # macOS may put its own housekeeping folders on a new volume at any moment; they are
  # not part of the copy, so the comparison leaves them out.
  if ! cp -Rp "$DEVBOX_SECRETS_ROOT/." "$tmp/" \
     || ! diff -r -x .fseventsd -x .Spotlight-V100 -x .Trashes -x .TemporaryItems "$DEVBOX_SECRETS_ROOT" "$tmp" >/dev/null 2>&1; then
    hdiutil detach "$tmp" >/dev/null 2>&1 || true; rmdir "$tmp" 2>/dev/null || true
    rm -f "$DEVBOX_SECRETS_IMAGE"
    die "the copy does not match the original — nothing was switched, and the new image was removed"
  fi
  local n; n=$(find "$DEVBOX_SECRETS_ROOT" -type f | wc -l | tr -d ' ')
  hdiutil detach "$tmp" >/dev/null || die "could not eject the new image from $tmp — nothing was switched"
  rmdir "$tmp"
  mv "$DEVBOX_SECRETS_ROOT" "$aside"
  mkdir -p "$DEVBOX_SECRETS_ROOT"; chmod 700 "$DEVBOX_SECRETS_ROOT"
  printf '%s\0' "$pass" | hdiutil attach "$DEVBOX_SECRETS_IMAGE" -mountpoint "$DEVBOX_SECRETS_ROOT" -nobrowse -owners on -stdinpass >/dev/null \
    || warn "the image is ready but could not be opened just now — open it with: $(basename "$0") secrets open"
  pass=""
  log "copied and checked $n file(s); the protected folder is open at $DEVBOX_SECRETS_ROOT"
  warn "the plain copy is kept at $aside and still holds everything — once you are happy with the protected folder, remove that copy yourself"
  secrets_autoclose_arm
  log "close it when done: $(basename "$0") secrets close"
  [ -z "$(secrets_autoclose_note)" ] || log "$(secrets_autoclose_note)"
}

cmd_secrets() {
  case "${1:-}" in
    init)   secrets_cmd_init ;;
    open)   secrets_cmd_open ;;
    close)  secrets_cmd_close ;;
    status) secrets_cmd_status ;;
    *) die "usage: $(basename "$0") secrets init | open | close | status" ;;
  esac
}
