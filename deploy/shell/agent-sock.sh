# agent-sock.sh — one lasting path for the forwarded SSH agent. Sourced by ~/.bashrc
# (the line is added by `devbox configure`); defines two functions and changes one
# variable. Safe to source more than once, and in a shell with no agent at all.
#
# The problem. sshd gives every connection its own agent socket at a fresh random path
# (/tmp/ssh-XXXX/agent.NNN) and tells only that connection's shell where it is. A
# program that started under an earlier connection keeps the earlier path, and that
# socket is gone as soon as the connection ends. A long-running session then cannot
# push, although the operator has reconnected and a working socket exists.
#
# The fix. Every shell uses the same path, ~/.ssh/agent.sock, which is a link to one of
# the live sockets. Two rules keep it pointing at a live one:
#
#   at login          if the link already leads to a live socket it is left alone;
#                     if not, it is pointed at this connection's socket.
#   at every prompt   the same repair, so that closing the window the link pointed at
#                     is healed by the next prompt of any window still open.
#   as a shell starts a link whose socket file is there but where nobody answers (a
#                     connection that stalled without ending) is pointed at this
#                     shell's own socket, if that one answers.
#
# All the sockets lead to the same agent on the operator's machine, so it does not
# matter which one the link names. With every connection closed the link leads nowhere
# and nothing can use the agent: forwarding still needs the operator to be connected.
#
# What it does not do: it starts no agent, stores no key, and never points the link at
# a socket this shell did not get from its own connection.

_devbox_agent_link="${DEVBOX_AGENT_LINK:-$HOME/.ssh/agent.sock}"

# The socket this shell's own connection was given. Remembered once, and not exported:
# a program started from this shell learns only the lasting path.
if [ -z "${_devbox_agent_own:-}" ]; then
  case "${SSH_AUTH_SOCK:-}" in
    "" | "$_devbox_agent_link") _devbox_agent_own="" ;;
    *) _devbox_agent_own="$SSH_AUTH_SOCK" ;;
  esac
fi

# Point the link at this shell's own socket when the link leads nowhere and the own
# socket is live. "Live" is "the socket file is there": sshd removes it when the
# connection ends, and [ -S ] follows the link, so a link to a removed socket fails it.
# No process is started, so this costs nothing at a prompt.
_devbox_agent_heal() {
  [ -n "${_devbox_agent_own:-}" ] || return 0
  [ -S "$_devbox_agent_link" ] && return 0
  [ -S "$_devbox_agent_own" ] || return 0
  # Only ever replace a link, or fill an empty place: a real file there is not ours.
  if [ -e "$_devbox_agent_link" ] && [ ! -L "$_devbox_agent_link" ]; then return 0; fi
  ( umask 077; mkdir -p "$(dirname "$_devbox_agent_link")" ) 2>/dev/null || return 0
  ln -sfn "$_devbox_agent_own" "$_devbox_agent_link" 2>/dev/null || return 0
}

_devbox_agent_heal

# A connection can also stall without ending: the laptop sleeps, the network drops, and
# sshd has not noticed yet. Its socket file is still there, so the test above calls it
# live, but nobody answers behind it and whatever uses the link waits for ever. So once,
# as a shell starts, the link is asked a real question (ssh-add -l: "which keys do you
# hold?") with two seconds to answer. No answer, while this shell's own socket does
# answer, and the link is pointed at this shell's own. The prompt-time repair stays the
# file test: a question at every prompt would be felt, and the next new shell asks again.
#   ssh-add -l: 0 = keys listed, 1 = reached an agent that holds none; both are answers.
#   2 = no agent there, 124 = timeout's "no answer in time".
_devbox_agent_answers() {
  command -v ssh-add >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 || return 0   # cannot ask: take the file test's word
  SSH_AUTH_SOCK="$1" timeout 2 ssh-add -l >/dev/null 2>&1
  case $? in 0 | 1) return 0 ;; *) return 1 ;; esac
}
if [ -n "${_devbox_agent_own:-}" ] && [ -z "${_devbox_agent_asked:-}" ]; then
  _devbox_agent_asked=1
  if [ -L "$_devbox_agent_link" ] && [ -S "$_devbox_agent_link" ] &&
     [ "$(readlink "$_devbox_agent_link" 2>/dev/null)" != "$_devbox_agent_own" ] &&
     ! _devbox_agent_answers "$_devbox_agent_link" && _devbox_agent_answers "$_devbox_agent_own"; then
    ln -sfn "$_devbox_agent_own" "$_devbox_agent_link" 2>/dev/null || true
  fi
fi

# From here on this shell, and everything started from it, uses the lasting path.
# A shell with no forwarded agent of its own is left exactly as it was.
if [ -n "${_devbox_agent_own:-}" ]; then
  export SSH_AUTH_SOCK="$_devbox_agent_link"
fi

# Repair at every prompt (bash). Added once however often this file is sourced.
case ";${PROMPT_COMMAND:-};" in
  *";_devbox_agent_heal;"*) ;;
  *) PROMPT_COMMAND="_devbox_agent_heal${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
esac
