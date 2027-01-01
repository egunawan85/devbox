#!/usr/bin/env bash
# Regression suite for `devbox test-login` (deploy/lib/testlogin.sh): the narrow Azure
# sign-in for the box's login user.
#
# Operator machine only: az is a stand-in that keeps two directories apart, and the box is
# a stand-in for ssh_box -- except the scripts meant for the box that need no box (the
# proof, the status), which are run here against a stand-in home and az. Nothing here
# contacts Azure or a box.
#
# Run: tests/testlogin.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/testlogin-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"; DH="$H/.config/devbox/example"
mkdir -p "$H/.ssh" "$DH"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
cat > "$CONF" <<EOT
DROPLET_NAME=example
REGION=xx1
SIZE=s-1
IMAGE=ubuntu
TAG=example
FIREWALL_NAME=example-fw
DEVBOX_USER=example
SSH_PORT=2222
SSH_PUBKEY_FILES="$H/.ssh/id_ed25519.pub"
REPO_URL=git@example.invalid:example/example.git
REPO_BRANCH=main
REPO_DIR=/home/example/devbox
EOT
# The box is a stand-in: what would be run there is written down, and answered from files.
# REAL=1 leaves the terminal check and the typed answer as they are (for the run under a terminal).
LIBS='
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"; . "$SCRIPT_DIR/lib/setup.sh"; . "$SCRIPT_DIR/lib/secretsdir.sh"
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"; . "$SCRIPT_DIR/lib/deploycmd.sh"; . "$SCRIPT_DIR/lib/testlogin.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf
    vault_host() { echo 192.0.2.7; }
    if [ "${REAL:-0}" != 1 ]; then
      testlogin_at_terminal() { [ "${AT_TERMINAL:-1}" = 1 ]; }
      read_typed() { echo "${TYPED:-yes}"; }
    fi
    sleep() { :; }
    ssh_box() {
      shift; local script=""; [ -t 0 ] || script=$(cat)      # (at a terminal nothing is sent: it is not read)
      printf "%s\n---\n%s\n===\n" "$*" "$script" >> "$BOX/calls"
      [ "$*" != "exit 0" ] || return 0
      case "$* $script" in
        *runner.env*) cat "$BOX/runners" ;;
        *"openssl req"*) cat "$BOX/cert" ;;
        *"rm -f \"\$d/proved\""*) cat "$BOX/prove"; return "$(cat "$BOX/prove.rc")" ;;
        *"test -s"*) return "$(cat "$BOX/has.rc")" ;;
        *"cat \"\$HOME/"*"/machines\""*) if [ -f "$BOX/machines" ]; then cat "$BOX/machines"; else testlogin_machines; fi ;;   # what setup last left there
        *"az account clear"*) echo "test-login: az on the box is signed out of every sign-in it kept, and in with the narrow one" ;;
        *"az account list"*) cat "$BOX/status" ;;
      esac
    }'
render() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" BOX="$SCRATCH/box" bash -c "$LIBS"'
    "$@"' _ "$@" 2>&1 </dev/null
}
mkdir -p "$SCRATCH/box"
printf -- '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n' > "$SCRATCH/box/cert"
printf '  ok    the narrow sign-in signs in from the box\n  ok    it sees lin-test\n' > "$SCRATCH/box/prove"; echo 0 > "$SCRATCH/box/prove.rc"; echo 0 > "$SCRATCH/box/has.rc"
: > "$SCRATCH/box/status"

SUBA=aaaaaaaa-1111-1111-1111-111111111111; SUBB=bbbbbbbb-2222-2222-2222-222222222222; SUBC=bbbbbbbb-3333-3333-3333-333333333333
TA=aaaaaaaa-0000-0000-0000-00000000000a; TB=bbbbbbbb-0000-0000-0000-00000000000b
APP=00000000-0000-0000-0000-0000000000bb
MF="$DH/test-machines"

echo "the list of machines"
s=$(render testlogin_machines); rc=$?
check "no file: it says what the file is, and where the lines can be had" '[ $rc -ne 0 ] && has "$s" "test-login discover" && has "$s" "<subscription id> <resource group> <machine name>"' "$s"
printf '# the test machines\n%s rg-test lin-test\n\n%s rg-test win-test   \n%s rg-test lin-test\n' "$SUBB" "$(echo "$SUBB" | tr a-f A-F)" "$SUBB" > "$MF"
s=$(render testlogin_machines); rc=$?
check "a good file: each machine once, whatever the capitals of the id" '[ $rc -eq 0 ] && [ "$s" = "$SUBB rg-test lin-test
$SUBB rg-test win-test" ]' "$s"
refuse() { printf '%s\n' "$2" > "$MF"; s=$(render testlogin_machines); rc=$?; check "$1 is refused" '[ $rc -ne 0 ] && has "$s" "line 1"' "$s"; }
refuse "a line with a word too many" "$SUBB rg-test lin-test extra"
refuse "a subscription that is not an id" "my-subscription rg-test lin-test"
refuse "a machine name with a slash" "$SUBB rg-test lin/../prod"
refuse "a resource group with a piece of shell in it" "$SUBB rg;id lin-test"
refuse "a machine name with a quote in it" "$SUBB rg-test lin'test"
printf '# nothing\n' > "$MF"; s=$(render testlogin_machines); rc=$?
check "a file that names no machine is refused" '[ $rc -ne 0 ] && has "$s" "names no machine"' "$s"

echo "what the box's runners say"
printf '%s rg-test lin-test\n? rg-test win-test\n%s rg-test $(id)\nnot a line at all; rm -rf /\n------------------------------------ rg x\n' "$SUBB" "$SUBB" > "$SCRATCH/box/runners"
s=$(render testlogin_discover)
check "a well-formed line is shown, and the operator is told it proves nothing" 'has "$s" "$SUBB rg-test lin-test" && has "$s" "NOT proof"' "$s"
check "anything else the box sent is not shown" '! has "$s" "rm -rf" && ! has "$s" "\$(id)" && ! has "$s" "? rg-test" && ! has "$s" "-------- rg x"' "$s"

echo "in Azure"
AZ="$SCRATCH/az"; mkdir -p "$AZ"
cat > "$AZ/az" <<'EOT'
#!/bin/bash
# A stand-in az: two directories (subscriptions aaaa… in one, bbbb… in the other), apps
# made in the directory az is pointed at, a custom role that is seen only from the
# subscriptions it may be given in, and a right that can be given only to an app of the
# subscription's own directory.
S=$(dirname "$0")/state; mkdir -p "$S/apps"; echo "$*" >> "$S/calls"
arg() { local want=$1; shift; while [ $# -gt 1 ]; do [ "$1" = "$want" ] && { printf '%s' "$2"; return; }; shift; done; }
tenant_of() { case "$1" in aaaa*) echo aaaaaaaa-0000-0000-0000-00000000000a ;; bbbb*) [ -f "$S/b-signed-out" ] && return 1; echo bbbbbbbb-0000-0000-0000-00000000000b ;; *) return 1 ;; esac; }
cur=$(cat "$S/current"); sub=$(arg --subscription "$@")
case "$1 $2" in
  "account show") case "$*" in *tenantId*) tenant_of "${sub:-$cur}" ;; *) echo "$cur" ;; esac ;;
  "account set") tenant_of "$sub" >/dev/null && echo "$sub" > "$S/current" ;;
  "account get-access-token") tenant_of "${sub:-$cur}" >/dev/null && echo soon ;;
  "ad signed-in-user") echo me ;;
  "ad app") case "$3" in
      list) [ ! -f "$S/app-list-fails" ] || { echo "the directory did not answer" >&2; exit 1; }
            # As az does: every app whose name BEGINS with the one asked for, unless the query asks for the whole name.
            n=$(arg --display-name "$@"); q=$(arg --query "$@")
            for f in "$S/apps/$(tenant_of "$cur").$n"*; do
              [ -f "$f" ] || continue
              case "$q" in *"displayName=='$n'"*) [ "$f" = "$S/apps/$(tenant_of "$cur").$n" ] || [ -f "$S/same-name" ] || continue ;; esac
              cat "$f"
            done ;;
      create) n=$(arg --display-name "$@"); echo "00000000-0000-0000-0000-0000000000$(tenant_of "$cur" | cut -c1-2)" > "$S/apps/$(tenant_of "$cur").$n"; cat "$S/apps/$(tenant_of "$cur").$n" ;;
      credential) c=$(cat "$S/cred-fails" 2>/dev/null || echo 0); [ "$c" -le 0 ] || { echo $((c - 1)) > "$S/cred-fails"; echo "the app is not known yet" >&2; exit 1; } ;;
    esac ;;
  "ad sp") [ "$3" = show ] && exit 1; echo "oid-$(tenant_of "$cur")" ;;
  "vm show") ids=$(arg --ids "$@"); case "$ids" in */virtualMachines/no-such) exit 3 ;; *) echo "$ids" ;; esac ;;
  "role definition") f="$S/role.json"
    case "$3" in
      list) if [ -f "$f" ] && jq -e --arg s "/subscriptions/$sub" '.[0].assignableScopes | index($s)' "$f" >/dev/null; then cat "$f"; else echo '[]'; fi ;;
      create) j=$(arg --role-definition "$@")
        printf '%s' "$j" | jq -e 'has("Name")' >/dev/null || { echo "KeyError: 'name'" >&2; exit 1; }
        printf '%s' "$j" | jq '[{roleName: .Name, name: "11111111-1111-1111-1111-111111111111", id: "/providers/Microsoft.Authorization/roleDefinitions/11111111-1111-1111-1111-111111111111", description: .Description, assignableScopes: .AssignableScopes, permissions: [{actions: .Actions, dataActions: .DataActions, notActions: .NotActions, notDataActions: .NotDataActions}]}]' > "$f" ;;
      update) j=$(arg --role-definition "$@")
        # az's update finds the role by roleName and id (it lowers each name's first letter): Name alone is an error.
        printf '%s' "$j" | jq -e 'has("RoleName") and (.Id | tostring | startswith("/providers/"))' >/dev/null || { echo "KeyError: 'roleName'" >&2; exit 1; }
        printf '%s' "$j" | jq '[{roleName: .RoleName, name: "11111111-1111-1111-1111-111111111111", id: .Id, description: .Description, assignableScopes: .AssignableScopes, permissions: [{actions: .Actions, dataActions: .DataActions, notActions: .NotActions, notDataActions: .NotDataActions}]}]' > "$f" ;;
    esac ;;
  "role assignment") case "$3" in
      create) o=$(arg --assignee-object-id "$@"); sc=$(arg --scope "$@"); s3=$(printf '%s' "$sc" | cut -d/ -f3); t=$(tenant_of "$s3")
        [ "$o" = "oid-$t" ] || { echo "principal $o is not of this directory" >&2; exit 1; }
        jq -e --arg s "/subscriptions/$s3" '.[0].assignableScopes | index($s)' "$S/role.json" >/dev/null || { echo "the role may not be given in $s3" >&2; exit 1; }
        grep -q "^$(arg --role "$@")	$sc\$" "$S/given" 2>/dev/null || printf '%s\t%s\n' "$(arg --role "$@")" "$sc" >> "$S/given" ;;
      list) [ -z "${LIST_FAILS:-}" ] || { echo "the service is not there just now" >&2; exit 1; }
        cat "$S/given" 2>/dev/null ;;
    esac ;;
esac
EOT
chmod +x "$AZ/az"
az_reset() { rm -rf "$AZ/state"; mkdir -p "$AZ/state/apps"; echo "$SUBA" > "$AZ/state/current"; }
azure() { # $1 = what is typed, $2 = the machines
  TYPED=$1 PATH="$AZ:$PATH" render testlogin_azure "$SCRATCH/box/cert" "$2"
}
M="$SUBB rg-test lin-test
$SUBB rg-test win-test"
VM=/subscriptions/$SUBB/resourceGroups/rg-test/providers/Microsoft.Compute/virtualMachines
az_reset; s=$(azure yes "$M"); rc=$?
check "the app is made in the machines' own directory, though az was on another" '[ $rc -eq 0 ] && [ -f "$AZ/state/apps/$TB.devbox-test-machines-example" ] && ! ls "$AZ/state/apps" | grep -q aaaaaaaa' "$s"
check "it is given the role on each machine and on nothing wider" '[ "$(cat "$AZ/state/given")" = "Devbox Test Machines	$VM/lin-test
Devbox Test Machines	$VM/win-test" ]' "$(cat "$AZ/state/given" 2>&1)"
check "the role is made, and allows looking and starting only" 'has "$s" "made the role" && [ "$(jq -c ".[0].permissions[0] | [(.actions | sort), .dataActions, .notActions, .notDataActions]" "$AZ/state/role.json")" = "[[\"Microsoft.Compute/virtualMachines/instanceView/read\",\"Microsoft.Compute/virtualMachines/read\",\"Microsoft.Compute/virtualMachines/start/action\"],[],[],[]]" ]' "$s $(cat "$AZ/state/role.json" 2>&1)"
check "before it asks, it says what it will do and to whom that gives it" 'has "$s" "look at a machine, start it; nothing else" && has "$s" "lin-test   (resource group rg-test" && has "$s" "Whoever runs as '"'"'example'"'"' on the box"' "$s"
check "its last line is the app and the directory" '[ "$(printf "%s\n" "$s" | tail -1)" = "$APP $TB" ]' "$(printf '%s\n' "$s" | tail -1)"
check "and az is pointed back where it was" '[ "$(cat "$AZ/state/current")" = "$SUBA" ]' "$(cat "$AZ/state/current")"
: > "$AZ/state/calls"; s=$(azure yes "$M"); rc=$?
check "a second run makes neither the app nor the role again" '[ $rc -eq 0 ] && has "$s" "exists" && ! grep -q "^ad app create" "$AZ/state/calls" && ! grep -q "^role definition create" "$AZ/state/calls" && ! grep -q "^role definition update" "$AZ/state/calls" && [ "$(grep -c . "$AZ/state/given")" = 2 ]' "$s"
az_reset; s=$(azure no "$M"); rc=$?
check "answered with anything but yes, nothing is made, and az is pointed back" '[ $rc -ne 0 ] && has "$s" "Azure is as it was" && [ -z "$(ls "$AZ/state/apps")" ] && [ ! -f "$AZ/state/given" ] && [ "$(cat "$AZ/state/current")" = "$SUBA" ]' "$s"
az_reset; s=$(AT_TERMINAL=0 azure yes "$M"); rc=$?
check "with no terminal to confirm at, nothing is made" '[ $rc -ne 0 ] && has "$s" "confirmed at a terminal" && [ -z "$(ls "$AZ/state/apps")" ]' "$s"
az_reset; s=$(azure yes "$SUBB rg-test no-such"); rc=$?
check "a machine Azure does not have is given nothing" '[ $rc -ne 0 ] && has "$s" "Azure has no machine no-such" && [ ! -f "$AZ/state/given" ]' "$s"
az_reset; : > "$AZ/state/b-signed-out"; s=$(azure yes "$M"); rc=$?
check "not signed in to the machines' subscription: it stops and says how to sign in" '[ $rc -eq 4 ] && has "$s" "az login" && [ -z "$(ls "$AZ/state/apps")" ]' "rc=$rc $s"
az_reset; s=$(azure yes "$SUBB rg-test lin-test
$SUBA rg-test other-test"); rc=$?
check "machines in two directories are refused" '[ $rc -ne 0 ] && has "$s" "more than one directory" && [ -z "$(ls "$AZ/state/apps")" ]' "$s"
az_reset; : > "$AZ/state/app-list-fails"; s=$(azure yes "$M"); rc=$?
check "when Azure cannot say whether the app exists, none is made" '[ $rc -ne 0 ] && has "$s" "could not ask Azure whether the app" && has "$s" "the directory did not answer" && ! grep -q "^ad app create" "$AZ/state/calls"' "$s"
az_reset; echo 2 > "$AZ/state/cred-fails"; s=$(azure yes "$M"); rc=$?
check "a new app that is not known yet is waited for" '[ $rc -eq 0 ] && [ "$(grep -c "^ad app credential reset" "$AZ/state/calls")" = 3 ]' "$s"
az_reset; echo 99 > "$AZ/state/cred-fails"; s=$(azure yes "$M"); rc=$?
check "and when it never is, what az said is shown, with what to do" '[ $rc -ne 0 ] && has "$s" "the app is not known yet" && has "$s" "run setup again"' "$s"
M2="$SUBB rg-test lin-test
$SUBC rg-other lin-test-2"
az_reset; s=$(azure yes "$M2"); rc=$?
check "machines in two subscriptions of one directory: one role, which may be given in both" \
  '[ $rc -eq 0 ] && [ "$(grep -c "^role definition create" "$AZ/state/calls")" = 1 ] && [ "$(jq -c ".[0].assignableScopes | sort" "$AZ/state/role.json")" = "[\"/subscriptions/$SUBB\",\"/subscriptions/$SUBC\"]" ] && [ "$(grep -c . "$AZ/state/given")" = 2 ]' "$s"
az_reset; azure yes "$M" >/dev/null; : > "$AZ/state/calls"; s=$(azure yes "$M2"); rc=$?
check "a role made for one subscription is made assignable in another, and not made twice" \
  '[ $rc -eq 0 ] && ! grep -q "^role definition create" "$AZ/state/calls" && [ "$(grep -c "^role definition update" "$AZ/state/calls")" = 1 ] && [ "$(jq -c ".[0].assignableScopes | sort" "$AZ/state/role.json")" = "[\"/subscriptions/$SUBB\",\"/subscriptions/$SUBC\"]" ] && [ "$(grep -c . "$AZ/state/given")" = 3 ]' "$s $(cat "$AZ/state/given" 2>&1)"
check "and allows after it what it allowed before: the three actions, and nothing on data" \
  '[ "$(jq -c ".[0].permissions[0] | [(.actions | sort), .dataActions, .notActions, .notDataActions]" "$AZ/state/role.json")" = "[[\"Microsoft.Compute/virtualMachines/instanceView/read\",\"Microsoft.Compute/virtualMachines/read\",\"Microsoft.Compute/virtualMachines/start/action\"],[],[],[]]" ]' "$(jq -c ".[0].permissions" "$AZ/state/role.json" 2>&1)"
az_reset; echo "00000000-0000-0000-0000-0000000000cc" > "$AZ/state/apps/$TB.devbox-test-machines-example2"; s=$(azure yes "$M"); rc=$?
check "another box's app, whose name only begins the same, is not taken for this one's" '[ $rc -eq 0 ] && grep -q "^ad app create" "$AZ/state/calls" && [ "$(printf "%s\n" "$s" | tail -1)" = "$APP $TB" ]' "$s"
az_reset; echo "$APP" > "$AZ/state/apps/$TB.devbox-test-machines-example"; echo "00000000-0000-0000-0000-0000000000dd" > "$AZ/state/apps/$TB.devbox-test-machines-exampleX"; : > "$AZ/state/same-name"; s=$(azure yes "$M"); rc=$?
check "two apps of this box's name are refused" '[ $rc -ne 0 ] && has "$s" "more than one app named" && [ ! -f "$AZ/state/given" ]' "$s"
az_reset; rm -f "$DH/test-login.app"; echo "$APP" > "$AZ/state/apps/$TB.devbox-test-machines-example"; s=$(azure no "$M"); rc=$?
check "an app of that name that this machine did not make is pointed out before anything is asked" 'has "$s" "this machine did not make that app"' "$s"
az_reset; echo '[{"roleName":"Devbox Test Machines","name":"x","id":"/providers/Microsoft.Authorization/roleDefinitions/x","assignableScopes":["/subscriptions/'"$SUBB"'"],"permissions":[{"actions":["*"],"dataActions":[],"notActions":[],"notDataActions":[]}]}]' > "$AZ/state/role.json"; s=$(azure yes "$M"); rc=$?
check "a role of that name that allows something else is not given" '[ $rc -ne 0 ] && has "$s" "is not this tool" && [ ! -f "$AZ/state/given" ]' "$s"
az_reset; azure yes "$M" >/dev/null; printf 'Contributor\t/subscriptions/%s\n' "$SUBB" >> "$AZ/state/given"
s=$(azure yes "$M"); rc=$?
t=$(LIST_FAILS=1 azure yes "$M"); trc=$?
check "when Azure cannot say what else the app has, the operator is told to look" '[ $trc -eq 0 ] && has "$t" "could not ask what else the app has"' "$t"
check "a right the file does not name is said, and left for the operator" '[ $rc -eq 0 ] && has "$s" "it also has, and the file does not say so: Contributor" && grep -q Contributor "$AZ/state/given"' "$s"

echo "the proof, as the box runs it"
# The script itself, against a stand-in home and az: the sign-in works from the 2nd try, and
# a machine is seen only by a sign-in made after its right is known (the 4th).
BH="$SCRATCH/boxhome"; BD="$BH/.config/devbox/test-login"; BAZ="$SCRATCH/boxaz"; mkdir -p "$BD" "$BAZ"
cat > "$BAZ/az" <<'EOT'
#!/bin/bash
S=$(dirname "$0"); echo "$AZURE_CONFIG_DIR|$*" >> "$S/calls"
case "$1 $2" in
  "login --service-principal") n=$(( $(cat "$S/logins" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/logins"
    [ "$n" -ge "$(cat "$S/login-from")" ] || { echo "AADSTS700016: the application was not found in the directory" >&2; exit 1; }
    echo "$n" > "$AZURE_CONFIG_DIR/made-at" ;;
  "vm get-instance-view") [ -f "$AZURE_CONFIG_DIR/made-at" ] || exit 1
    [ "$(cat "$AZURE_CONFIG_DIR/made-at")" -ge "$(cat "$S/sees-from")" ] || { echo "Subscription not found" >&2; exit 1; }
    case " $* " in *" -n $(cat "$S/hidden" 2>/dev/null) "*) exit 1 ;; esac; echo ok ;;
  "account list") cat "$S/accounts" ;;
esac
EOT
chmod +x "$BAZ/az"
prove() { rm -f "$BAZ/logins" "$BAZ/calls"; render testlogin_prove_script > "$SCRATCH/prove.sh"; s=$(HOME="$BH" D=.config/devbox/test-login TRIES="${1:-30}" P="$BAZ:$PATH" AZURE_CONFIG_DIR=/the/users/own bash -c 'sleep() { :; }; export -f sleep; bash "$0"' "$SCRATCH/prove.sh" 2>&1); rc=$?; }
printf 'app=%s\ntenant=%s\n' "$APP" "$TB" > "$BD/ids"; printf '%s\n' "$M" > "$BD/machines"; : > "$BD/login.pem"
echo 2 > "$BAZ/login-from"; echo 4 > "$BAZ/sees-from"; : > "$BAZ/hidden"; echo stale > "$BD/proved"
prove
check "it signs in anew until the machines are seen, and only then calls it proved" '[ $rc -eq 0 ] && [ "$(cat "$BAZ/logins")" = 4 ] && has "$s" "it sees lin-test" && has "$s" "it sees win-test" && [ "$(cat "$BD/proved")" = "$APP" ]' "rc=$rc $s"
check "each try is in a configuration of its own, which is removed, and never the login user's own" '! grep -q "^|" "$BAZ/calls" && ! grep -q "^/the/users/own|" "$BAZ/calls" && [ -z "$(ls -A "$BD" | grep "^\.try\.")" ]' "$(ls -A "$BD")"
echo 99 > "$BAZ/sees-from"; prove 5
check "a sign-in that never sees a machine is not proved, and the old proof is gone" '[ $rc -ne 0 ] && has "$s" "it does not see lin-test" && [ ! -e "$BD/proved" ] && [ "$(cat "$BAZ/logins")" = 5 ]' "rc=$rc $s"
echo 99 > "$BAZ/login-from"; prove 3
check "one that never signs in says what az said" '[ $rc -ne 0 ] && has "$s" "does not sign in from the box" && has "$s" "AADSTS700016" && [ ! -e "$BD/proved" ]' "$s"
echo 1 > "$BAZ/login-from"; echo 1 > "$BAZ/sees-from"; echo win-test > "$BAZ/hidden"; prove 2
check "seeing some of the machines is not proof" '[ $rc -ne 0 ] && has "$s" "it sees lin-test" && has "$s" "it does not see win-test" && [ ! -e "$BD/proved" ]' "$s"
: > "$BAZ/hidden"; echo "app=not-an-id" > "$BD/ids"; prove 2
check "a damaged record on the box is not proved" '[ $rc -ne 0 ] && has "$s" "missing or damaged" && ! [ -e "$BAZ/calls" ]' "$s"
printf 'app=%s\ntenant=%s\n' "$APP" "$TB" > "$BD/ids"

echo "the whole of it"
printf '%s\n' "$M" > "$MF"
az_reset; : > "$SCRATCH/box/calls"
s=$(PATH="$AZ:$PATH" render testlogin_setup); rc=$?
check "setup: the key is the box's, Azure is given its public half, and it is proved from the box" \
  '[ $rc -eq 0 ] && grep -q "openssl req" "$SCRATCH/box/calls" && grep -q "^ad app credential reset" "$AZ/state/calls" && has "$s" "it sees lin-test" && has "$s" "the narrow sign-in works from the box"' "$s"
check "only the public half leaves the box: what setup takes from it is the certificate alone" 'grep -q "BEGIN CERTIFICATE" "$SCRATCH/box/calls" && grep -q "keyout \"\$t/key.pem\"" "$SCRATCH/box/calls" && ! grep -q "cat.*key.pem\"\$" "$SCRATCH/box/calls"'
check "the login user's own sign-in is left as it was by setup" '! grep -q "az account clear" "$SCRATCH/box/calls" && has "$s" "still has the sign-in it had"' "$s"
check "the ids and the machines go to the box as files of data, not into the script" 'grep -q "^app=$APP\$" "$SCRATCH/box/calls" && grep -q "^$SUBB rg-test win-test\$" "$SCRATCH/box/calls" && ! render testlogin_prove_script | grep -q "$SUBB"'
echo 1 > "$SCRATCH/box/prove.rc"; printf '  FAIL  it does not see lin-test\n' > "$SCRATCH/box/prove"
s=$(PATH="$AZ:$PATH" render testlogin_setup); rc=$?
check "setup that cannot be proved from the box is a failure, and says use will refuse it" '[ $rc -ne 0 ] && has "$s" "is not proved from the box" && has "$s" "will refuse it"' "$s"
echo 0 > "$SCRATCH/box/prove.rc"; printf '  ok    it sees lin-test\n' > "$SCRATCH/box/prove"
: > "$SCRATCH/box/calls"
s=$(TYPED=no render testlogin_use); rc=$?
check "use: answered with anything but yes, the box's sign-in is left" '[ $rc -ne 0 ] && has "$s" "is as it was" && ! grep -q "az account clear" "$SCRATCH/box/calls"' "$s"
check "it says plainly that your own sign-in goes, what it cannot promise, and what else stops working on the box" 'has "$s" "your own included" && has "$s" "up, down, status, ssh," && has "$s" "revoke your sign-in sessions in Entra" && has "$s" "What it cannot do"' "$s"
s=$(AT_TERMINAL=0 render testlogin_use); rc=$?
check "use is confirmed at a terminal" '[ $rc -ne 0 ] && has "$s" "confirmed at a terminal"' "$s"
echo 1 > "$SCRATCH/box/has.rc"
s=$(render testlogin_use); rc=$?
check "use refuses a sign-in that setup has not proved" '[ $rc -ne 0 ] && has "$s" "no narrow sign-in that setup has proved"' "$s"
echo 0 > "$SCRATCH/box/has.rc"; : > "$SCRATCH/box/calls"
echo "$SUBA rg-other other-test" > "$SCRATCH/box/machines"
s=$(render testlogin_use); rc=$?
check "use refuses a list of machines that setup has not been through, and changes nothing" '[ $rc -ne 0 ] && has "$s" "has changed since setup last proved" && ! grep -q "az account clear" "$SCRATCH/box/calls"' "$s"
rm -f "$SCRATCH/box/machines"; : > "$SCRATCH/box/calls"; echo 1 > "$SCRATCH/box/prove.rc"
s=$(render testlogin_use); rc=$?
check "use: when it no longer sees every machine, nothing is signed out" '[ $rc -ne 0 ] && has "$s" "nothing was changed" && ! grep -q "az account clear" "$SCRATCH/box/calls"' "$s"
check "and it says your own sign-in is still on the box, and what puts that right" 'has "$s" "YOURS INCLUDED" && has "$s" "test-login setup, then use"' "$s"
echo 0 > "$SCRATCH/box/prove.rc"; : > "$SCRATCH/box/calls"
s=$(render testlogin_use); rc=$?
check "use: proves it sees every machine first, then signs out of the rest and in with it" \
  '[ $rc -eq 0 ] && has "$s" "signed out of every sign-in it kept" && [ "$(grep -n "get-instance-view" "$SCRATCH/box/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n "az account clear" "$SCRATCH/box/calls" | head -1 | cut -d: -f1)" ]' "$s"
check "and says what finishes it: revoking in Entra, and one test from the box" 'has "$s" "NOW, to finish it: revoke your sign-in sessions in Entra" && has "$s" "run one test on a test machine"' "$s"
# The script that makes the change, run here against the stand-in az: it claims nothing it has not seen.
usescript=$(awk '/^---$/{f=1; buf=""; next} /^===$/{ if (buf ~ /az account clear/) last=buf; f=0; next} f{buf=buf $0 "\n"} END{printf "%s", last}' "$SCRATCH/box/calls")
useonbox() { HOME="$BH" D=.config/devbox/test-login P="$BAZ:$PATH" bash -c "$usescript" 2>&1; }
cat >> "$BAZ/az" <<'EOT'
case "$1 $2" in
  "account clear") [ ! -f "$S/clear-fails" ] || exit 1 ;;
esac
case "$*" in *"length([?user.type=='user'])"*) cat "$S/people" ;; esac
EOT
echo 1 > "$BAZ/login-from"; echo 0 > "$BAZ/people"
: > "$BAZ/calls"
check "the change on the box: signed out, signed in, and no person left" 'has "$(useonbox)" "signed out of every sign-in it kept"' "$(useonbox)"
check "the narrow sign-in is signed in after the clear, in the login user's own configuration" \
  '[ "$(grep -n "^|account clear" "$BAZ/calls" | head -1 | cut -d: -f1)" -lt "$(grep -n "^|login --service-principal" "$BAZ/calls" | head -1 | cut -d: -f1)" ]' "$(cat "$BAZ/calls")"
echo 1 > "$BAZ/people"
u=$(useonbox); rc=$?
check "when az still lists a person's sign-in, it does not say it is gone" '[ $rc -ne 0 ] && has "$u" "still lists a person" && ! has "$u" "signed out of every"' "$u"
echo 0 > "$BAZ/people"; : > "$BAZ/clear-fails"
u=$(useonbox); rc=$?
check "when az cannot sign out, it says so and stops" '[ $rc -ne 0 ] && has "$u" "could not sign out" && ! has "$u" "signed out of every"' "$u"
rm -f "$BAZ/clear-fails"; mkdir -p "$BH/.other-az"; : > "$BH/.other-az/msal_token_cache.json"
check "another store of az sign-ins in that home is pointed out" 'has "$(useonbox)" "1 other store(s) of az sign-ins"' "$(useonbox)"
rm -rf "$BH/.other-az"

echo "the status"
render testlogin_status >/dev/null; awk '/az account list/{f=1} f' "$SCRATCH/box/calls" > /dev/null
statusscript=$(awk '/^---$/{f=1; buf=""; next} /^===$/{ if (buf ~ /az account list/) last=buf; f=0; next} f{buf=buf $0 "\n"} END{printf "%s", last}' "$SCRATCH/box/calls")
onbox() { HOME="$BH" D=.config/devbox/test-login P="$BAZ:$PATH" bash -c "$statusscript" 2>&1; }
echo "$APP" > "$BD/proved"; printf 'servicePrincipal\t%s\n' "$APP" > "$BAZ/accounts"
check "the box says: proved, and signed in with the narrow sign-in" '[ "$(onbox)" = "narrow proved $APP
az narrow" ]' "$(onbox)"
printf 'servicePrincipal\t%s\nuser\tsomeone@example.invalid\n' "$APP" > "$BAZ/accounts"; rm -f "$BD/proved"
check "the box says: not proved, and a person's sign-in is there, without naming the person" '[ "$(onbox)" = "narrow unproved $APP
az narrow
az person" ]' "$(onbox)"
printf 'narrow proved %s\naz person\nsomething else $(id)\naz nobody; rm -rf /\n' "$APP" > "$SCRATCH/box/status"
s=$(render testlogin_status)
check "a person's own sign-in on the box is said loudly" 'has "$s" "A PERSON'"'"'S OWN SIGN-IN IS THERE" && has "$s" "made and proved (app $APP)"' "$s"
check "nothing the box sent is shown but the words this tool knows" '! has "$s" "\$(id)" && ! has "$s" "rm -rf"' "$s"

echo "at a real terminal"
# The terminal check and the typed answer as they really are: under a terminal of its own,
# with "yes" typed at it. (The machines must not take the place of the terminal as input.)
az_reset; : > "$SCRATCH/box/calls"
cat > "$SCRATCH/real.sh" <<EOT
export HOME='$H' DEVBOX_CONF='$CONF' DEVBOX_PROFILE=example SCRIPT_DIR='$ROOT/deploy' BOX='$SCRATCH/box' REAL=1 PATH='$AZ':"\$PATH"
$LIBS
testlogin_setup
EOT
s=$(python3 - "$SCRATCH/real.sh" <<'PYT' 2>&1
import os, pty, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", sys.argv[1]])
out, typed, end = b"", False, time.time() + 60
while time.time() < end:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
    if not typed and b"Type yes:" in out:
        os.write(fd, b"yes\n"); typed = True
_, st = os.waitpid(pid, 0)
sys.stdout.write(out.decode(errors="replace"))
print("\nEXIT %d" % os.waitstatus_to_exitcode(st))
PYT
)
check "setup goes through at a real terminal, with yes typed at it" 'has "$s" "EXIT 0" && has "$s" "the narrow sign-in works from the box" && [ -f "$AZ/state/given" ]' "$s"

s=$(render cmd_test_login bogus); rc=$?
check "an unknown word is refused with the usage" '[ $rc -ne 0 ] && has "$s" "discover | setup | use | status"' "$s"
check "the scripts sent to the box are valid shell" 'awk "/^---\$/{f=1;next} /^===\$/{f=0; print \"\"; next} f" "$SCRATCH/box/calls" | grep -v "^app=\|^tenant=\|^[0-9a-f-]* rg-" | bash -n'

echo
echo "testlogin: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
