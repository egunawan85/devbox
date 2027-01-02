# shellcheck shell=bash
# GitHub for the box's login user, through tokens that can do little: `devbox gh-token`.
#
# A session on the box pushes branches, opens and merges pull requests, and reads test
# runs. The operator's own sign-in can do far more (delete a repository, change its
# settings, read every private repository the operator can), and a session needs none of
# it. GitHub's fine-grained tokens name the repositories and the permissions they are
# for -- and each is for ONE owner (a user or an organisation). So the box holds one
# token per owner, and two small programs pick the one for the repository at hand:
#
#   /usr/local/bin/gh                     in front of the real gh: sets GH_TOKEN from the
#                                         owner of the repository the command is about
#   /usr/local/bin/devbox-git-credential  git's credential helper, for pushes and fetches
#
# Both are root-owned (the root part of configure installs them) and run as the login
# user, reading that user's own files: ~/.config/devbox/gh-tokens/<owner>, mode 0600. A
# session can read those tokens -- that is what they are for; what they can do is the
# limit. With no token for an owner, both step aside and gh's own sign-in is what is
# used, while the box still has one. A token that has run out does not step aside: it
# is handed over and GitHub refuses it, which `gh-token status` then says.
# An owner's name is kept and looked up in small letters: GitHub takes either.
#
#   devbox gh-token set <owner>      typed or pasted at a prompt that does not echo
#   devbox gh-token status           each owner's token: whose it is, when it runs out
#   devbox gh-token remove <owner>

GHTOKEN_DIR_ON_BOX='.config/devbox/gh-tokens'

ghtoken_box_script() {
  cat <<'EOF2'
set -eu
[ "$(id -u)" = 0 ] || { echo "gh-token: this must run as root" >&2; exit 1; }
umask 022
put() { # $1 = path, $2 = mode, stdin = wanted content; true when the file was (re)written
  local t; t=$(mktemp); cat > "$t"
  if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -o root -g root -m "$2" "$t" "$1"; rm -f "$t"; return 0
}
[ -x /usr/bin/gh ] || { echo "gh-token: no gh at /usr/bin/gh on this box -- nothing installed"; exit 0; }

if put /usr/local/bin/gh 0755 <<'GHWRAP'
#!/bin/bash
# Managed by devbox configure. Do not edit.
# gh, with the token of the owner of the repository the command is about (see
# deploy/lib/ghtoken.sh). A token already in the environment is left alone, and so is
# everything under `gh auth`, which is about gh's own sign-in.
real=/usr/bin/gh
d="${HOME:-/nonexistent}/.config/devbox/gh-tokens"
owner_of() { # a repository as gh takes it (owner/name, host/owner/name, or an address) -> its owner, in small letters
  local x; x=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  x=${x#https://}; x=${x#http://}; x=${x#ssh://}
  case "$x" in *@*) x=${x#*@} ;; esac
  x=${x#www.}; x=${x#github.com/}; x=${x#github.com:}
  case "$x" in */*) printf '%s' "${x%%/*}" ;; esac
}
if [ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${GH_ENTERPRISE_TOKEN:-}" ] && [ -d "$d" ]; then
  # The command's first two plain words (pr view, repo clone, api ...), and the word
  # that follows them: only there is a repository or an address a thing the command is
  # about. Anywhere else it is some flag's value (a title, a body, a branch).
  w1= w2= w3= named= prev= n=0
  for a in "$@"; do
    [ "$a" != -- ] || break
    case "$prev" in -R|--repo) named=$a ;; esac
    case "$a" in --repo=*) named=${a#--repo=} ;; -R?*) named=${a#-R} ;; esac
    case "$a" in
      -*) [ "$n" -lt 2 ] || n=9 ;;                       # a flag after the two words: what follows is not the third
      *) case "$prev" in -R|--repo) ;; *)
           n=$((n + 1))
           case "$n" in 1) w1=$a ;; 2) w2=$a ;; 3) w3=$a ;; esac ;; esac ;;
    esac
    prev=$a
  done
  owner=
  if [ "$w1" != auth ]; then
    [ -z "$named" ] || owner=$(owner_of "$named")
    [ -n "$owner" ] || [ -z "${GH_REPO:-}" ] || owner=$(owner_of "$GH_REPO")
    if [ -z "$owner" ]; then
      case "$w1" in
        api) x=${w2#/}
             case "$x" in repos/*/*|orgs/*) x=${x#*/}; owner=$(printf '%s' "${x%%/*}" | tr 'A-Z' 'a-z') ;; esac ;;
        repo) case "$w2" in clone|view|fork|sync|set-default|edit|archive|unarchive|delete|rename|create)
                case "$w3" in */*) owner=$(owner_of "$w3") ;; esac ;; esac ;;
        *) case "$w3" in https://*|http://*) owner=$(owner_of "$w3") ;; esac ;;
      esac
    fi
    if [ -z "$owner" ]; then
      # The checkout's repository: the remote gh was told to go by, else origin.
      r=$(git config --get-regexp '^remote\..*\.gh-resolved$' 2>/dev/null | head -1 | sed 's/^remote\.\(.*\)\.gh-resolved .*/\1/')
      u=$(git remote get-url "${r:-origin}" 2>/dev/null || true)
      [ -z "$u" ] || owner=$(owner_of "$u")
      # (an address that is not github.com's names no owner here, and no token is used)
      [ -z "$u" ] || [ -n "$owner" ] || owner=-
    fi
    [ -n "$owner" ] || { [ ! -r "$d/.default" ] || IFS= read -r owner < "$d/.default" || true; }
    case "$owner" in ''|-*|*[!a-z0-9-]*) owner= ;; esac
    if [ -n "$owner" ] && [ -r "$d/$owner" ]; then
      IFS= read -r GH_TOKEN < "$d/$owner" || true
      [ -z "$GH_TOKEN" ] || export GH_TOKEN
    fi
  fi
fi
exec "$real" "$@"
GHWRAP
then echo "gh-token: installed the gh that picks a token by the repository's owner"; fi

if put /usr/local/bin/devbox-git-credential 0755 <<'GITCRED'
#!/bin/bash
# Managed by devbox configure. Do not edit.
# git's credential helper: for github.com, the token of the repository's owner (git is
# set to hand the helper the path, credential.useHttpPath). Says nothing where there is
# no token for that owner, and git asks the next helper.
[ "${1:-}" = get ] || exit 0
d="${HOME:-/nonexistent}/.config/devbox/gh-tokens"
host= path= proto=
while IFS='=' read -r k v; do
  case "$k" in host) host=$v ;; path) path=$v ;; protocol) proto=$v ;; "") break ;; esac
done
host=$(printf '%s' "$host" | tr 'A-Z' 'a-z')
[ "$proto" = https ] && [ "$host" = github.com ] || exit 0
path=${path#/}
owner=$(printf '%s' "${path%%/*}" | tr 'A-Z' 'a-z')
case "$owner" in ''|-*|*[!a-z0-9-]*) exit 0 ;; esac
[ -r "$d/$owner" ] || exit 0
IFS= read -r t < "$d/$owner" || true
[ -n "$t" ] || exit 0
printf 'username=x-access-token\npassword=%s\n' "$t"
GITCRED
then echo "gh-token: installed git's credential helper"; fi
true
EOF2
}

ghtoken_owner_ok() { case "$1" in ''|-*|*[!A-Za-z0-9-]*) return 1 ;; esac; [ "${#1}" -le 39 ]; }
ghtoken_lower() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }

# What the box says of one owner's token: whose it is and when it runs out. The token is
# read on the box and goes nowhere but to GitHub.
GHTOKEN_LOOK='
look() { # owner
  f="$HOME/'"$GHTOKEN_DIR_ON_BOX"'/$1"
  [ -r "$f" ] || { echo "$1: no token on this box"; return 1; }
  out=$(GH_TOKEN=$(cat "$f") /usr/bin/gh api -i user 2>/dev/null) || { echo "$1: GitHub does not accept this token (run out, revoked, or not yet allowed by the organisation)"; return 1; }
  who=$(GH_TOKEN=$(cat "$f") /usr/bin/gh api user --jq .login 2>/dev/null || true)
  till=$(printf "%s\n" "$out" | tr -d "\r" | sed -n "s/^[Gg]it[Hh]ub-[Aa]uthentication-[Tt]oken-[Ee]xpiration: *//p" | head -1)
  echo "$1: a token of ${who:-an account GitHub did not name}; ${till:+runs out $till}${till:-it has no end date}"
}
'

ghtoken_set() {
  local owner=${1:-} host tok=
  ghtoken_owner_ok "$owner" && [ $# -eq 1 ] || die "usage: $(basename "$0") gh-token set <owner>   (the user or organisation the token is for)"
  owner=$(ghtoken_lower "$owner")
  [ -t 0 ] || die "gh-token set: the token is typed or pasted at a terminal, and is not shown"
  printf 'The fine-grained token for %s (it is not shown): ' "$owner" >&2
  IFS= read -rs tok || tok=
  printf '\n' >&2
  case "$tok" in github_pat_*) ;; *) die "that is not a fine-grained token (they begin github_pat_). Nothing was sent." ;; esac
  case "$tok" in *[!A-Za-z0-9_]*) die "that is not a token: it holds a character a token does not have. Nothing was sent." ;; esac
  host=$(resolve_host)
  ssh_box "$host" 'exit 0'
  # The token travels on stdin: never on a command line, here or on the box.
  printf '%s\n' "$tok" | ssh_box "$host" "set -eu; umask 077; d=\"\$HOME/$GHTOKEN_DIR_ON_BOX\"; mkdir -p \"\$d\"; chmod 700 \"\$d\"; cat > \"\$d/.$owner.new\"; [ -s \"\$d/.$owner.new\" ] || { rm -f \"\$d/.$owner.new\"; echo 'nothing arrived' >&2; exit 1; }; mv \"\$d/.$owner.new\" \"\$d/$owner\"; [ -s \"\$d/.default\" ] || printf '%s\n' '$owner' > \"\$d/.default\"" \
    || die "the token was not put on the box (see above)"
  unset tok
  log "the token for $owner is on $host"
  ssh_box "$host" "$GHTOKEN_LOOK look '$owner'" </dev/null || warn "it is on the box, and GitHub does not take it yet (see above)"
  ghtoken_git "$host"
}

# git on the box: github.com's password is asked of the helper first, by repository.
ghtoken_git() {
  ssh_box "$1" 'set -eu
[ -x /usr/local/bin/devbox-git-credential ] || { echo "gh-token: the helper is not installed yet -- run: devbox configure --admin" >&2; exit 0; }
git config --global credential.https://github.com.useHttpPath true
git config --global --replace-all credential.https://github.com.helper ""
git config --global --add credential.https://github.com.helper /usr/local/bin/devbox-git-credential
git config --global --add credential.https://github.com.helper "!/usr/bin/gh auth git-credential"
echo "gh-token: git asks for a repository'"'"'s token by its owner"' </dev/null
}

ghtoken_status() {
  local host; host=$(resolve_host)
  ssh_box "$host" "$GHTOKEN_LOOK"'
d="$HOME/'"$GHTOKEN_DIR_ON_BOX"'"
n=0
for f in "$d"/*; do [ -f "$f" ] || continue; n=$((n + 1)); look "$(basename "$f")" || true; done
[ "$n" -gt 0 ] || echo "no tokens on this box (devbox gh-token set <owner>)"
[ ! -s "$d/.default" ] || echo "where a command names no repository: $(cat "$d/.default")"
[ -x /usr/local/bin/devbox-git-credential ] || echo "NOT INSTALLED: the programs that pick a token -- run: devbox configure --admin"
if /usr/bin/gh auth token >/dev/null 2>&1; then echo "gh is also signed in on this box with a sign-in of its own: it is what is used where no token above fits (to end it, on the box: /usr/bin/gh auth logout)"; fi' </dev/null
}

ghtoken_remove() {
  local owner=${1:-} host
  ghtoken_owner_ok "$owner" && [ $# -eq 1 ] || die "usage: $(basename "$0") gh-token remove <owner>"
  owner=$(ghtoken_lower "$owner")
  host=$(resolve_host)
  ssh_box "$host" "d=\"\$HOME/$GHTOKEN_DIR_ON_BOX\"; [ -f \"\$d/$owner\" ] || { echo 'no token for $owner on this box'; exit 0; }; rm -f \"\$d/$owner\"; if [ \"\$(cat \"\$d/.default\" 2>/dev/null)\" = '$owner' ]; then rm -f \"\$d/.default\"; for f in \"\$d\"/*; do [ ! -f \"\$f\" ] || { basename \"\$f\" > \"\$d/.default\"; break; }; done; fi; echo 'removed the token for $owner from this box (revoke it at GitHub too: it is still good there)'" </dev/null
}

cmd_gh_token() {
  load_conf
  [ "$OS" = linux ] || die "gh-token is for a Linux box"
  local sub=${1:-}; [ $# -eq 0 ] || shift
  case "$sub" in
    set)    ghtoken_set "$@" ;;
    status) [ $# -eq 0 ] || die "usage: $(basename "$0") gh-token status"; ghtoken_status ;;
    remove) ghtoken_remove "$@" ;;
    *) die "usage: $(basename "$0") gh-token set <owner> | status | remove <owner>" ;;
  esac
}
