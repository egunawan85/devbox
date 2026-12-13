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
