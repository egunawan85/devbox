#!/usr/bin/env bash
# Regression suite for deploy/shell/agent-sock.sh (one lasting path for the forwarded
# SSH agent) and deploy/shell/install-agent-sock.sh (the ~/.bashrc line), run entirely
# on this machine.
#
# A "connection" is a socket file in a scratch directory, made by a few lines of
# Python and removed to stand for the connection ending. A "window" is a bash process
# that sources the script with that socket in SSH_AUTH_SOCK, as a login would; its
# "prompt" is a call of the repair function. One case uses a real ssh-agent, started
# in the scratch directory and killed at the end. No network, no ssh, no real agent of
# the operator's is touched: the link under test lives in the scratch directory.
#
# Run: tests/agent-sock.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/deploy/shell/agent-sock.sh"
INSTALL="$ROOT/deploy/shell/install-agent-sock.sh"
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/agent-sock-tests.XXXXXX")
AGENT_PID=""
cleanup() { [ -n "$AGENT_PID" ] && kill "$AGENT_PID" 2>/dev/null; rm -rf "$SCRATCH"; }
trap cleanup EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

LINK="$SCRATCH/home/.ssh/agent.sock"
export DEVBOX_AGENT_LINK="$LINK"

# connect NAME — a new connection's socket; prints its path.
connect() {
  local dir="$SCRATCH/ssh-$1"; mkdir -p "$dir"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$dir/agent.1"
  printf '%s\n' "$dir/agent.1"
}
# disconnect SOCKET — the connection ends: sshd removes its socket.
disconnect() { rm -f "$1"; }
# window SOCKET [COMMANDS] — a shell that logs in over that connection, then runs
# COMMANDS (default: print what it now uses). An empty SOCKET is a shell with no agent.
window() {
  local sock=$1 then=${2:-'printf "%s\n" "${SSH_AUTH_SOCK:-unset}"'}
  if [ -n "$sock" ]; then
    SSH_AUTH_SOCK="$sock" bash --norc --noprofile -c ". '$SCRIPT'; $then"
  else
    env -u SSH_AUTH_SOCK bash --norc --noprofile -c ". '$SCRIPT'; $then"
  fi
}
target() { readlink "$LINK" 2>/dev/null || echo none; }
fresh() { rm -rf "$SCRATCH/home" "$SCRATCH"/ssh-*; }

echo "one connection"
fresh; A=$(connect a)
out=$(window "$A")
check "a login makes the link, pointing at its own socket" '[ "$(target)" = "$A" ]' "link -> $(target)"
check "and the shell uses the lasting path from then on" '[ "$out" = "$LINK" ]' "SSH_AUTH_SOCK=$out"
check "the lasting path leads to a live socket" '[ -S "$LINK" ]'
check "the folder made for it is the owner's alone" '[ "$(stat -c %a "$SCRATCH/home/.ssh")" = "700" ]' "$(stat -c %a "$SCRATCH/home/.ssh")"

echo "several windows"
B=$(connect b)
window "$B" >/dev/null
check "a second login leaves a live link alone" '[ "$(target)" = "$A" ]' "link -> $(target)"
disconnect "$A"
check "closing the window the link named leaves it leading nowhere" '[ ! -S "$LINK" ]'
# Window B logged in while A was live; A is gone now; B's next prompt repairs.
B2=$(connect b2); A2=$(connect a2); rm -f "$LINK"; ln -s "$A2" "$LINK"
window "$B2" "rm -f '$A2'; _devbox_agent_heal"
check "the next prompt of a window still open repairs it" '[ "$(target)" = "$B2" ] && [ -S "$LINK" ]' "link -> $(target)"
C=$(connect c)
window "$C" "_devbox_agent_heal; _devbox_agent_heal"
check "a prompt in another live window does not steal a live link" '[ "$(target)" = "$B2" ]' "link -> $(target)"

echo "everything closed, then a reconnect"
disconnect "$B2"; disconnect "$C"; disconnect "$B"
check "with every connection closed the lasting path leads nowhere" '[ ! -S "$LINK" ]'
D0=$(connect d0)
window "$D0" "rm -f '$D0'; _devbox_agent_heal"
check "a window whose own connection is gone cannot repair it" '[ ! -S "$LINK" ]'
D=$(connect d)
window "$D" >/dev/null
check "a new login repairs it" '[ "$(target)" = "$D" ] && [ -S "$LINK" ]' "link -> $(target)"
check "so a program that started long ago with the lasting path works again" 'SSH_AUTH_SOCK="$LINK" bash -c "[ -S \"\$SSH_AUTH_SOCK\" ]"'

echo "shells that have no agent of their own"
fresh
out=$(window "")
check "a shell with no agent is left with none" '[ "$out" = "unset" ]' "SSH_AUTH_SOCK=$out"
check "and makes no link and no folder" '[ ! -e "$LINK" ] && [ ! -L "$LINK" ] && [ ! -e "$SCRATCH/home" ]'
A=$(connect a); window "$A" >/dev/null
out=$(window "$LINK" '_devbox_agent_heal; printf "%s|%s\n" "$SSH_AUTH_SOCK" "${_devbox_agent_own:-none}"')
check "a shell started from one that already uses the lasting path keeps it" '[ "$out" = "$LINK|none" ]' "$out"
disconnect "$A"
window "$LINK" "_devbox_agent_heal"
check "and never points the link at itself" '[ "$(target)" = "$A" ]' "link -> $(target)"

echo "what it will not touch"
fresh; mkdir -p "$SCRATCH/home/.ssh"; echo "not ours" > "$LINK"; A=$(connect a)
window "$A" >/dev/null
check "a real file where the link would go is left as it is" '[ ! -L "$LINK" ] && [ "$(cat "$LINK")" = "not ours" ]'
fresh; A=$(connect a); mkdir -p "$SCRATCH/home/.ssh"; ln -s "$SCRATCH/nowhere" "$LINK"
window "$A" >/dev/null
check "a link that leads nowhere is replaced" '[ "$(target)" = "$A" ]' "link -> $(target)"

echo "sourced more than once, and beside other prompt commands"
fresh; A=$(connect a)
out=$(window "$A" ". '$SCRIPT'; . '$SCRIPT'; printf '%s|%s|%s\n' \"\$SSH_AUTH_SOCK\" \"\$_devbox_agent_own\" \"\$PROMPT_COMMAND\"")
check "sourcing it again keeps the shell's own socket and adds the repair once" '[ "$out" = "$LINK|$A|_devbox_agent_heal" ]' "$out"
out=$(SSH_AUTH_SOCK="$A" bash --norc --noprofile -c "PROMPT_COMMAND='history -a'; . '$SCRIPT'; printf '%s\n' \"\$PROMPT_COMMAND\"")
check "a prompt command that was there is kept, after the repair" '[ "$out" = "_devbox_agent_heal;history -a" ]' "$out"
out=$(SSH_AUTH_SOCK="$A" bash --norc --noprofile -c "PROMPT_COMMAND='history -a'; . '$SCRIPT'; eval \"\$PROMPT_COMMAND\" && echo ran")
check "and the two run together without error" '[ "$out" = "ran" ]' "$out"
out=$(SSH_AUTH_SOCK="$A" bash --norc --noprofile -c "set -u; . '$SCRIPT'; echo fine" 2>&1)
check "it sources cleanly in a shell that treats unset variables as errors" '[ "$out" = "fine" ]' "$out"

echo "a real agent"
fresh; mkdir -p "$SCRATCH/ssh-real"
if command -v ssh-agent >/dev/null 2>&1 && command -v ssh-add >/dev/null 2>&1; then
  eval "$(ssh-agent -a "$SCRATCH/ssh-real/agent.1" -s)" >/dev/null; AGENT_PID=$SSH_AGENT_PID; unset SSH_AGENT_PID
  REAL="$SCRATCH/ssh-real/agent.1"
  # ssh-add -l: 0 = keys listed, 1 = reached the agent and it holds none, 2 = no agent.
  window "$REAL" 'ssh-add -l >/dev/null 2>&1; echo $?' > "$SCRATCH/rc"
  check "ssh-add reaches a real agent through the lasting path" '[ "$(cat "$SCRATCH/rc")" = "1" ]' "ssh-add -l exit $(cat "$SCRATCH/rc")"
  kill "$AGENT_PID" 2>/dev/null; AGENT_PID=""; rm -f "$REAL"
  SSH_AUTH_SOCK="$LINK" ssh-add -l >/dev/null 2>&1; rc=$?
  check "and no longer once that agent is gone" '[ "$rc" = "2" ]' "ssh-add -l exit $rc"
  unset SSH_AUTH_SOCK
else
  ok "ssh-agent is not installed here: the real-agent case is skipped"
fi

echo "a connection that stalled without ending"
# Its socket file is still there and nobody answers behind it: a listener that accepts
# and never replies. A connection that answers is a real ssh-agent of the test's own.
if command -v ssh-agent >/dev/null 2>&1 && command -v ssh-add >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  PIDS=()
  # Both set SOCK and are called plainly, never inside $(...): the helper they start has
  # to outlive the call and be remembered in PIDS, and a $(...) would wait on it for ever.
  stalled() { # NAME -> SOCK
    local dir="$SCRATCH/ssh-$1"; mkdir -p "$dir"
    python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8)
held = []
while True:
    c, _ = s.accept(); held.append(c)      # take the caller in, and say nothing
' "$dir/agent.1" >/dev/null 2>&1 </dev/null & PIDS+=($!)
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -S "$dir/agent.1" ] && break; sleep 0.1; done
    SOCK="$dir/agent.1"
  }
  answering() { # NAME -> SOCK
    local dir="$SCRATCH/ssh-$1" out; mkdir -p "$dir"
    out=$(ssh-agent -a "$dir/agent.1" -s </dev/null 2>/dev/null); PIDS+=("$(printf '%s\n' "$out" | sed -n 's/.*SSH_AGENT_PID=\([0-9]*\).*/\1/p')")
    SOCK="$dir/agent.1"
  }
  trap 'for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; cleanup' EXIT

  fresh; stalled s1; S=$SOCK; mkdir -p "$SCRATCH/home/.ssh"; ln -s "$S" "$LINK"; answering g1; G1=$SOCK
  check "the fixture: the stalled socket's file is there" '[ -S "$LINK" ]'
  SSH_AUTH_SOCK="$S" timeout 2 ssh-add -l >/dev/null 2>&1; rc=$?
  check "and nobody answers behind it" '[ "$rc" = "124" ]' "ssh-add -l exit $rc"
  start=$(date +%s); out=$(window "$G1"); took=$(( $(date +%s) - start ))
  check "a new shell finds the link unanswered and points it at its own connection" '[ "$(target)" = "$G1" ]' "link -> $(target)"
  check "and uses the lasting path, which now answers" '[ "$out" = "$LINK" ] && { SSH_AUTH_SOCK="$LINK" timeout 2 ssh-add -l >/dev/null 2>&1; [ $? -le 1 ]; }'
  check "having waited no more than a few seconds for the answer that did not come" '[ "$took" -le 5 ]' "${took}s"

  answering g2; G2=$SOCK
  window "$G2" >/dev/null
  check "a link that answers is left alone by the next new shell" '[ "$(target)" = "$G1" ]' "link -> $(target)"

  fresh; stalled s2; S=$SOCK; mkdir -p "$SCRATCH/home/.ssh"; ln -s "$S" "$LINK"; stalled s3; S3=$SOCK
  window "$S3" >/dev/null
  check "a shell whose own connection does not answer either leaves the link as it is" '[ "$(target)" = "$S" ]' "link -> $(target)"

  fresh; stalled s4; S=$SOCK; mkdir -p "$SCRATCH/home/.ssh"; ln -s "$S" "$LINK"
  out=$(window "")
  check "a shell with no connection of its own asks nothing and changes nothing" '[ "$(target)" = "$S" ] && [ "$out" = "unset" ]' "link -> $(target), $out"

  fresh; stalled s5; S=$SOCK; mkdir -p "$SCRATCH/home/.ssh"; cp /dev/null "$SCRATCH/home/.ssh/keep"; rm -f "$LINK"; answering g3; G3=$SOCK
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$LINK"      # a real socket at the path, not a link
  window "$G3" >/dev/null
  check "something at the lasting path that is not a link is never replaced" '[ ! -L "$LINK" ] && [ -S "$LINK" ]'

  fresh; stalled s6; S=$SOCK; mkdir -p "$SCRATCH/home/.ssh"; ln -s "$S" "$LINK"; answering g4; G4=$SOCK
  start=$(date +%s)
  out=$(SSH_AUTH_SOCK="$G4" bash --norc --noprofile -c ". '$SCRIPT'; ln -sfn '$S' '$LINK'; . '$SCRIPT'; . '$SCRIPT'; readlink '$LINK'")
  took=$(( $(date +%s) - start ))
  check "the question is asked once in a shell, however often the file is sourced" '[ "$out" = "$S" ] && [ "$took" -le 5 ]' "link -> $out after ${took}s"

  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; PIDS=()
else
  ok "ssh-agent, ssh-add or timeout is not installed here: the stalled-connection cases are skipped"
fi

echo "the line in ~/.bashrc"
RC="$SCRATCH/bashrc"; export DEVBOX_BASHRC="$RC"
printf '# a shell file\nalias ll="ls -l"' > "$RC"          # no newline at the end
out=$(sh "$INSTALL")
check "the installer adds the line" 'grep -qF ". \"$SCRIPT\"" "$RC"' "$out"
check "after a line break, so the last line that was there is not run into" 'grep -qx "alias ll=\"ls -l\"" "$RC"'
before=$(cat "$RC")
out=$(sh "$INSTALL")
check "a second run changes nothing" '[ "$(cat "$RC")" = "$before" ] && [[ "$out" == *unchanged* ]]' "$out"
check "the line is there once" '[ "$(grep -cF "agent-sock.sh\" ] &&" "$RC")" = "1" ]' "$(grep -cF "agent-sock.sh" "$RC")"
rm -f "$RC"
sh "$INSTALL" >/dev/null
check "it makes the file when there is none" 'grep -qF ". \"$SCRIPT\"" "$RC"'
fresh; A=$(connect a)
out=$(SSH_AUTH_SOCK="$A" bash --noprofile --rcfile "$RC" -i -c 'printf "%s\n" "$SSH_AUTH_SOCK"' 2>/dev/null)
check "an interactive shell reading that file ends up on the lasting path" '[ "$out" = "$LINK" ]' "SSH_AUTH_SOCK=$out"

echo
echo "AGENT_SOCK_TESTS: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
