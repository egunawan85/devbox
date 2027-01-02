#!/usr/bin/env bash
# Regression suite for `devbox gh-token` (deploy/lib/ghtoken.sh): the two programs the
# box is given, which pick a GitHub token by the owner of the repository at hand.
#
# They are taken out of the script the box would be sent and run here against a stand-in
# for the real gh. Names and tokens are invented. Nothing reaches GitHub.
#
# Run: tests/ghtoken.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/ghtoken-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

box=$(SCRIPT_DIR="$ROOT/deploy" bash -c 'set -euo pipefail; . "$SCRIPT_DIR/lib/ghtoken.sh"; ghtoken_box_script'); rc=$?
check "the root part is built, and is valid bash" '[ $rc -eq 0 ] && printf "%s\n" "$box" | bash -n'
printf '%s\n' "$box" | sed -n "/<<.GHWRAP.\$/,/^GHWRAP\$/p" | sed '1d;$d' > "$SCRATCH/gh.in"
printf '%s\n' "$box" | sed -n "/<<.GITCRED.\$/,/^GITCRED\$/p" | sed '1d;$d' > "$SCRATCH/cred"
check "the root part does not end on a file that was already in place (which would read as a failure)" '[ "$(printf "%s\n" "$box" | grep -v "^$" | tail -1)" = true ] && ! printf "%s\n" "$box" | grep -q "^put .* && echo"'
check "both programs are in it, and are valid bash" '[ -s "$SCRATCH/gh.in" ] && [ -s "$SCRATCH/cred" ] && bash -n "$SCRATCH/gh.in" && bash -n "$SCRATCH/cred"'

# A stand-in for the real gh: says which token it was handed, and its words.
printf '#!/bin/bash\necho "TOKEN=${GH_TOKEN:-none} ARGS=$*"\n' > "$SCRATCH/realgh"; chmod +x "$SCRATCH/realgh"
sed "s|^real=.*|real=$SCRATCH/realgh|" "$SCRATCH/gh.in" > "$SCRATCH/gh"
H="$SCRATCH/home"; T="$H/.config/devbox/gh-tokens"; mkdir -p "$T"
echo github_pat_EXAMPLEORG > "$T/example-org"; echo github_pat_OTHERORG > "$T/other-org"; echo example-org > "$T/.default"
mkdir -p "$SCRATCH/none" "$SCRATCH/repo-other" "$SCRATCH/repo-ssh" "$SCRATCH/repo-stranger"
git -C "$SCRATCH/none" init -q   # a checkout of its own, with no origin (this scratch folder sits inside one that has)
git -C "$SCRATCH/repo-other" init -q; git -C "$SCRATCH/repo-other" remote add origin https://github.com/other-org/example.git
git -C "$SCRATCH/repo-ssh" init -q; git -C "$SCRATCH/repo-ssh" remote add origin git@github.com:other-org/example.git
git -C "$SCRATCH/repo-stranger" init -q; git -C "$SCRATCH/repo-stranger" remote add origin https://github.com/stranger/example.git
gh() { ( cd "$1" && shift && env -u GH_TOKEN -u GITHUB_TOKEN -u GH_REPO -u GH_ENTERPRISE_TOKEN HOME="$H" GIT_CONFIG_GLOBAL=/dev/null bash "$SCRATCH/gh" "$@" 2>&1 ); }

echo "gh: the token of the repository's owner"
out=$(gh "$SCRATCH/repo-other" pr list)
check "in a checkout: the owner of its origin" '[ "$out" = "TOKEN=github_pat_OTHERORG ARGS=pr list" ]' "$out"
out=$(gh "$SCRATCH/repo-ssh" pr list)
check "an origin written the ssh way is read the same" '[ "$out" = "TOKEN=github_pat_OTHERORG ARGS=pr list" ]' "$out"
out=$(gh "$SCRATCH/repo-other" pr list -R example-org/example)
check "a repository named with -R wins over the checkout" '[ "$out" = "TOKEN=github_pat_EXAMPLEORG ARGS=pr list -R example-org/example" ]' "$out"
for w in "--repo example-org/example" "--repo=example-org/example" "-Rexample-org/example" "-R github.com/example-org/example" "-R https://github.com/example-org/example"; do
  out=$(gh "$SCRATCH/repo-other" pr list $w)
  check "named as: $w" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG ARGS="*) true ;; *) false ;; esac' "$out"
done
out=$(gh "$SCRATCH/repo-other" pr view https://github.com/example-org/example/pull/7)
check "a pull request named by its address" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/none" repo clone other-org/example)
check "gh repo clone owner/name" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/none" api user)
check "no repository in sight: the owner named as the default" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/none" pr create --title "a/b c" --body "see x/y")
check "a slash in a title or a body names no repository" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/repo-stranger" pr list)
check "an owner with no token: none is handed over (gh's own sign-in is what is left)" '[ "$out" = "TOKEN=none ARGS=pr list" ]' "$out"
out=$(cd "$SCRATCH/repo-other" && env -u GITHUB_TOKEN -u GH_REPO HOME="$H" GH_TOKEN=github_pat_GIVEN bash "$SCRATCH/gh" pr list)
check "a token already in the environment is left alone" '[ "$out" = "TOKEN=github_pat_GIVEN ARGS=pr list" ]' "$out"
out=$(cd "$SCRATCH/repo-other" && env -u GH_TOKEN -u GITHUB_TOKEN HOME="$H" GH_REPO=example-org/example bash "$SCRATCH/gh" pr list)
check "GH_REPO names the repository" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
# Files that are there to be read, were a name that is not an owner's taken for one.
for f in a.b .default -x a_b; do echo "secret-$f" > "$T/$f"; done; echo example-org > "$T/.default"
for w in "a.b/c" ".default/c" "a_b/c" "../gh-tokens/c"; do
  out=$(gh "$SCRATCH/none" pr list "--repo=$w")
  check "an owner that is not a name reads no file: $w" 'case "$out" in "TOKEN=none "*) true ;; *) false ;; esac' "$out"
done
out=$(gh "$SCRATCH/none" pr list --repo=-x/c)
check "nor does one that begins with a dash" 'case "$out" in "TOKEN=none "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/none" pr list -R Example-Org/example)
check "an owner's name in capitals is the same owner" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/repo-other" pr create --title t --body "see https://github.com/example-org/example/issues/5")
check "an address in a body names no repository: the checkout's owner" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/repo-other" pr create --body https://github.com/example-org/example/issues/5 --title t)
check "nor as a flag's whole value" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/repo-other" repo sync -b example-org/x)
check "a branch with a slash is not a repository" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
out=$(gh "$SCRATCH/repo-other" pr list -- -R example-org/example)
check "what follows -- is not looked at" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
for w in "repos/example-org/example/pulls" "/repos/Example-Org/example/actions/runs" "orgs/example-org/repos"; do
  out=$(gh "$SCRATCH/repo-other" api "$w")
  check "gh api: the owner in the path ($w)" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
done
out=$(gh "$SCRATCH/repo-other" api -X GET repos/example-org/example)
check "gh api with a flag before the path: the checkout's owner, as for a path that names none" 'case "$out" in "TOKEN=github_pat_OTHERORG "*|"TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
for w in "auth status" "auth login" "auth logout" "auth token"; do
  out=$(gh "$SCRATCH/repo-other" $w)
  check "gh $w is about gh's own sign-in: no token is set for it" '[ "$out" = "TOKEN=none ARGS=$w" ]' "$out"
done
mkdir -p "$SCRATCH/repo-fork"; git -C "$SCRATCH/repo-fork" init -q
git -C "$SCRATCH/repo-fork" remote add origin https://github.com/other-org/example.git
git -C "$SCRATCH/repo-fork" remote add upstream https://github.com/example-org/example.git
git -C "$SCRATCH/repo-fork" config remote.upstream.gh-resolved base
out=$(gh "$SCRATCH/repo-fork" pr list)
check "the remote gh was told to go by, where the checkout has one" 'case "$out" in "TOKEN=github_pat_EXAMPLEORG "*) true ;; *) false ;; esac' "$out"
mkdir -p "$SCRATCH/repo-odd"; git -C "$SCRATCH/repo-odd" init -q; git -C "$SCRATCH/repo-odd" remote add origin https://someone@GitHub.com/Other-Org/example.git
out=$(gh "$SCRATCH/repo-odd" pr list)
check "an origin with a user name and capitals in it" 'case "$out" in "TOKEN=github_pat_OTHERORG "*) true ;; *) false ;; esac' "$out"
mkdir -p "$SCRATCH/repo-away"; git -C "$SCRATCH/repo-away" init -q; git -C "$SCRATCH/repo-away" remote add origin https://example.invalid/example-org/example.git
out=$(gh "$SCRATCH/repo-away" pr list)
check "a checkout of another host is handed no token, the default included" 'case "$out" in "TOKEN=none "*) true ;; *) false ;; esac' "$out"
out=$(env -u GH_TOKEN -u GITHUB_TOKEN -u GH_REPO HOME="$SCRATCH/nohome" bash "$SCRATCH/gh" pr list)
check "a user with no tokens at all: gh as it was" '[ "$out" = "TOKEN=none ARGS=pr list" ]' "$out"
out=$(gh "$SCRATCH/repo-other" pr create --title "one two" --body "")
check "the words reach gh as they were given, empty ones too" '[ "$out" = "TOKEN=github_pat_OTHERORG ARGS=pr create --title one two --body " ]' "$out"

echo "git: the helper"
cred() { printf "$1" | HOME="$H" bash "$SCRATCH/cred" "${2:-get}" 2>&1; }
out=$(cred 'protocol=https\nhost=github.com\npath=other-org/example.git\n')
check "the token of the path's owner" '[ "$out" = "username=x-access-token
password=github_pat_OTHERORG" ]' "$out"
out=$(cred 'protocol=https\nhost=github.com\npath=stranger/example.git\n')
check "an owner with no token: nothing, and git asks the next helper" '[ -z "$out" ]' "$out"
out=$(cred 'protocol=https\nhost=example.invalid\npath=other-org/example.git\n')
check "another host is told nothing" '[ -z "$out" ]' "$out"
out=$(cred 'protocol=http\nhost=github.com\npath=other-org/example.git\n')
check "nor is github.com over plain http" '[ -z "$out" ]' "$out"
out=$(cred 'protocol=https\nhost=github.com\n')
check "no path (git not set to hand it over): nothing" '[ -z "$out" ]' "$out"
for w in a.b/x .default/x a_b/x -x/y; do
  out=$(cred "protocol=https\nhost=github.com\npath=$w\n")
  check "a path whose owner is not a name reads no file: $w" '[ -z "$out" ]' "$out"
done
out=$(cred 'protocol=https\nhost=GitHub.com\npath=Other-Org/example.git\n')
check "capitals in the host and the owner are the same host and owner" 'case "$out" in *"password=github_pat_OTHERORG") true ;; *) false ;; esac' "$out"
out=$(cred 'protocol=https\nhost=github.com\npath=other-org/example.git\n' store)
check "asked to store or erase, it does nothing" '[ -z "$out" ] && [ "$(cat "$T/other-org")" = github_pat_OTHERORG ]' "$out"

echo "the operator's side"
lib() { SCRIPT_DIR="$ROOT/deploy" bash -c 'set -euo pipefail; die() { echo "error: $*" >&2; exit 1; }; . "$SCRIPT_DIR/lib/ghtoken.sh"; "$@"' _ "$@" 2>&1; }
for w in "" "-x" "a/b" "a.b" "a b" "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; do
  lib ghtoken_owner_ok "$w" >/dev/null; rc=$?
  check "not an owner's name: '$w'" '[ $rc -ne 0 ]'
done
lib ghtoken_owner_ok example-org >/dev/null; rc=$?
check "an owner's name" '[ $rc -eq 0 ]'
check "kept in small letters" '[ "$(lib ghtoken_lower Example-Org)" = example-org ]'
out=$(lib ghtoken_set example-org < /dev/null); rc=$?
check "set away from a terminal sends nothing" '[ $rc -ne 0 ] && case "$out" in *"at a terminal"*) true ;; *) false ;; esac' "$rc $out"
check "a token is never put on a command line: it is piped to the box" 'grep -q "printf .%s.n. \"\$tok\" | ssh_box" "$ROOT/deploy/lib/ghtoken.sh" && ! grep -Eq "ssh_box[^|]*\\\$tok" "$ROOT/deploy/lib/ghtoken.sh"'

printf '\nghtoken: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
