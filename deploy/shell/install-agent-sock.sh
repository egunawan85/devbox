#!/bin/sh
# install-agent-sock.sh — make interactive shells source agent-sock.sh (idempotent).
#
# Adds two lines to ~/.bashrc, a marker and the line that sources agent-sock.sh from
# this checkout, unless they are already there. Run on the box by `devbox configure`,
# next to claude-config/install.sh, and safe to run by hand.
#
# ~/.bashrc and not ~/.profile: agent-sock.sh repairs its link at every prompt, which
# only an interactive shell has, and a shell opened inside tmux or by a terminal
# multiplexer reads ~/.bashrc without being a login shell.
set -eu

SRC=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT="$SRC/agent-sock.sh"
RC="${DEVBOX_BASHRC:-$HOME/.bashrc}"
MARKER='# devbox: one lasting path for the forwarded SSH agent (deploy/shell/agent-sock.sh)'
LINE="[ -r \"$SCRIPT\" ] && . \"$SCRIPT\""

[ -r "$SCRIPT" ] || { echo "agent-sock: $SCRIPT is missing" >&2; exit 1; }

if [ -f "$RC" ] && grep -qxF "$LINE" "$RC"; then
  echo "  unchanged $RC already sources $SCRIPT"
  exit 0
fi

# A line from another checkout path (the repo was moved) is left in place: it tests for
# its file before sourcing, so it is harmless, and removing lines from a user's shell
# file is not this script's business.
{
  [ -s "$RC" ] && [ -n "$(tail -c 1 "$RC")" ] && printf '\n'
  printf '\n%s\n%s\n' "$MARKER" "$LINE"
} >> "$RC"
echo "  added     $RC now sources $SCRIPT"
