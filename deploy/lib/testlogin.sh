# testlogin.sh — `devbox test-login`: a narrow Azure sign-in for the box's login user.
# Sourced by the `devbox` entrypoint after deploycmd.sh.
#
# The runners for the test machines (claude-config/scripts/lin-test.sh, win-test.sh) ask
# Azure two things: how a machine is (`az vm get-instance-view`) and to start it
# (`az vm start`). Done with the operator's own sign-in kept in the login user's home,
# every session on the box holds that sign-in, and with it whatever the operator may do
# in Azure: read a project's key vault, run a command on a production server. This gives
# the login user a sign-in of its own instead, which may look at and start the machines
# the operator names and nothing else. Then the operator's own sign-in can leave the box.
#
#   devbox test-login discover   what the box's runners say their machines are, as lines
#                                for the file below. Read them before you save them:
#                                they come from files the login user can write.
#   devbox test-login setup      make the sign-in: a key on the box (the login user's,
#                                which is the point: sessions use it), an app in Azure
#                                whose one credential is that key, and the role
#                                'Devbox Test Machines' on each machine in the file. It
#                                says what it will do and asks; then it proves, from the
#                                box, that the new sign-in sees each machine.
#   devbox test-login use        sign the login user out of Azure on the box -- every
#                                sign-in kept there, the operator's own included -- and
#                                in with the narrow one. Only one that setup has proved,
#                                and it is proved again first.
#   devbox test-login status     which Azure sign-in the login user has on the box, and
#                                whether it is the narrow one.
#
# The machines: $DEVBOX_HOME/test-machines on this machine, a line each,
#   <subscription id> <resource group> <machine name>
#
# What the narrow sign-in cannot do: stop, delete, resize or change a machine, run a
# command on one, read its network, a disk or a key vault, or see anything else in the
# subscription. (A machine turns itself off when idle: deploy/azure/idle-monitor.sh, by
# its own identity.)
#
# What stops working on the box after `use`, since it was done there with the operator's
# sign-in: every `devbox -p <a test machine's profile> …` that asks Azure -- up, down,
# status, ssh, toolchain (which is how win-test's runner is brought up to date). For one
# of those the operator signs in on the box for that moment (`az login` there), does it,
# and runs `test-login use` again. A machine that is made again (down, up) has lost the
# role with its resource group: `test-login setup` gives it back.

TESTLOGIN_ROLE="Devbox Test Machines"
TESTLOGIN_ACTIONS='["Microsoft.Compute/virtualMachines/instanceView/read","Microsoft.Compute/virtualMachines/read","Microsoft.Compute/virtualMachines/start/action"]'
TESTLOGIN_DIR='.config/devbox/test-login'     # in the login user's home on the box
TESTLOGIN_TRIES=30                            # a new app and a new right take minutes to be known: ten seconds apart
# What the scripts sent to the box find az on. Given on the command line, so that it is
# not what the login user's own startup files left. Tidiness, not proof: that user's shell
# starts first, and could stand in for anything these scripts call.
TESTLOGIN_BOX_PATH='/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin'
TESTLOGIN_BOX_CLEAN='unset AZURE_CONFIG_DIR; unset -f az 2>/dev/null || true; unalias az 2>/dev/null || true; PATH=$P; export PATH'

testlogin_file() { printf '%s/test-machines' "$DEVBOX_HOME"; }
testlogin_at_terminal() { [ -t 0 ]; }   # apart, so that the tests can answer for a terminal

# The file's lines, checked: "<sub> <rg> <vm>" each, or the reason on stderr and 1.
testlogin_machines() {
  local f sub rg vm rest n=0 out=""
  f=$(testlogin_file)
  [ -f "$f" ] || { echo "no $f — a line for each test machine: <subscription id> <resource group> <machine name>  (see: $(basename "$0") test-login discover)" >&2; return 1; }
  while read -r sub rg vm rest || [ -n "$sub" ]; do
    n=$((n + 1))
    case "$sub" in ''|\#*) continue ;; esac
    [ -z "$rest" ] || { echo "$f line $n: three words, and no more" >&2; return 1; }
    printf '%s' "$sub" | grep -Eq '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$' || { echo "$f line $n: the first word is a subscription's id" >&2; return 1; }
    printf '%s' "$rg" | grep -Eq '^[A-Za-z0-9_][A-Za-z0-9._()-]{0,88}[A-Za-z0-9_()-]$|^[A-Za-z0-9_]$' || { echo "$f line $n: the second word is a resource group's name" >&2; return 1; }
    printf '%s' "$vm" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,62}[A-Za-z0-9])?$' || { echo "$f line $n: the third word is a machine's name" >&2; return 1; }
    out="${out}$(printf '%s' "$sub" | tr 'A-F' 'a-f') $rg $vm
"
  done < "$f"
  [ -n "$out" ] || { echo "$f names no machine" >&2; return 1; }
  printf '%s' "$out" | sort -u
}

testlogin_scope() { printf '/subscriptions/%s/resourceGroups/%s/providers/Microsoft.Compute/virtualMachines/%s' "$1" "$2" "$3"; }

# What the box's runners say (their runner.env files), read there as text and never run.
testlogin_discover() {
  local host out line n=0
  host=$(vault_host); ssh_box "$host" 'exit 0'
  out=$(ssh_box "$host" 'bash -s' <<'EOF'
for f in "$HOME"/.config/devbox/*/runner.env; do
  [ -f "$f" ] || continue
  sub=$(sed -n 's/^SUBSCRIPTION_ID=//p' "$f" | head -n 1)
  rg=$(sed -n 's/^RESOURCE_GROUP=//p' "$f" | head -n 1)
  vm=$(sed -n 's/^VM_NAME=//p' "$f" | head -n 1)
  printf '%s %s %s\n' "${sub:-?}" "${rg:-?}" "${vm:-?}"
done
EOF
) || die "could not read the box's runner files"
  echo "# What the runners on $host say their machines are. These lines come from files the"
  echo "# login user can write: a line here is NOT proof that the machine is a test machine."
  echo "# Check each name against Azure (is it one of yours for tests, and nothing else?)"
  echo "# before you save them as"
  echo "#   $(testlogin_file)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # Shown only when it has the shape of a line of that file; never anything else the box sent.
    if printf '%s' "$line" | grep -Eq '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12} [A-Za-z0-9_][A-Za-z0-9._()-]{0,89} [A-Za-z0-9][A-Za-z0-9-]{0,63}$'; then echo "$line"; n=$((n + 1))
    else echo "# (a runner file there names no subscription, or holds something that is not a machine: left out)"; fi
  done <<EOF
$out
EOF
  [ "$n" -gt 0 ] || echo "# none found: write the lines yourself, <subscription id> <resource group> <machine name>"
}

# The key on the box, made there as the login user if it is not there, and its public half.
testlogin_box_key() { # host -> the certificate (PEM) on stdout
  ssh_box "$1" "D='$TESTLOGIN_DIR' bash -s" <<'EOF'
set -eu
umask 077
d="$HOME/$D"; mkdir -p "$d"; chmod 700 "$d"
if [ ! -s "$d/login.pem" ]; then
  command -v openssl >/dev/null 2>&1 || { echo "test-login: openssl is not on the box" >&2; exit 1; }
  t=$(mktemp -d "$d/.new.XXXXXX")
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=devbox-test-machines" \
    -keyout "$t/key.pem" -out "$t/cert.pem" >/dev/null 2>&1 || { rm -rf "$t"; echo "test-login: could not make the key" >&2; exit 1; }
  cat "$t/key.pem" "$t/cert.pem" > "$t/login.pem"
  mv "$t/cert.pem" "$d/cert.pem"; mv "$t/login.pem" "$d/login.pem"; rm -rf "$t"
  rm -f "$d/proved"
  echo "test-login: made a new key for the narrow sign-in (in ~/$D, the login user's own)" >&2
fi
sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p' "$d/cert.pem"
EOF
}

# In Azure, with the operator's own sign-in on this machine: the app, its one credential,
# the role, and the role on each machine. Prints "<app id> <tenant id>". Runs in $(...):
# az is pointed at the machines' subscription for its length, and back after, however
# it ends. The machines are its second argument, so that its input stays the terminal.
testlogin_azure() { # certfile machines
  local cert=$1 machines=$2 subs sub tenant t is back="" name app oid have want err n answer s rg vm scope scopes r sc def defsub asg missing merged was
  subs=$(printf '%s\n' "$machines" | awk '{ print $1 }' | sort -u)
  tenant=""
  for sub in $subs; do
    t=$(az account show --subscription "$sub" --query tenantId -o tsv 2>/dev/null | tr -d '\r') || t=
    if [ -z "$t" ] || ! az account get-access-token --subscription "$sub" --query expiresOn -o tsv >/dev/null 2>&1; then
      {
        echo "az on this machine is not signed in to subscription $sub (or its sign-in ran out)."
        echo "Sign in, then run this same command again — the key on the box is kept:"
        echo "  az login${t:+ --tenant $t}"
      } >&2
      return 4
    fi
    [ -z "$tenant" ] || [ "$tenant" = "$t" ] || die "test-login: the machines are in more than one directory ($tenant, $t): give each directory a profile of its own"
    tenant=$t
  done
  sub=$(printf '%s\n' "$subs" | head -n 1)
  is=$(az account show --query tenantId -o tsv 2>/dev/null | tr -d '\r') || is=
  if [ "$is" != "$tenant" ]; then
    back=$(az account show --query id -o tsv 2>/dev/null | tr -d '\r') || back=
    az account set --subscription "$sub" >/dev/null 2>&1 || die "test-login: could not point az at subscription $sub (try: az account set --subscription $sub)"
    if [ -n "$back" ]; then
      case "$back" in *[!0-9a-fA-F-]*) die "test-login: az names its current subscription oddly" ;; esac
      trap "az account set --subscription '$back' >/dev/null 2>&1 || echo 'devbox: could not point az back at subscription $back -- do it yourself: az account set --subscription $back' >&2" EXIT
      trap 'exit 130' INT TERM HUP
    fi
    log "az is pointed at subscription $sub for this step${back:+, and goes back to $back after it}"
  fi
  az ad signed-in-user show --query id -o tsv >/dev/null 2>&1 || { echo "az on this machine cannot ask the directory who is signed in: az login --tenant $tenant" >&2; return 4; }
  name="devbox-test-machines-$DROPLET_NAME"
  case "$name" in *[!A-Za-z0-9._-]*) die "test-login: the box's name has a character an app's name here cannot hold" ;; esac
  # By its whole name: az's own filter takes every app whose name BEGINS with it, and the
  # first of those could be another box's. (A list that fails is not "no app": a second
  # app of the same name would be made.)
  app=$(az ad app list --display-name "$name" --query "[?displayName=='$name'].appId" -o tsv) || die "test-login: could not ask Azure whether the app '$name' exists (above)"
  app=$(printf '%s' "$app" | tr -d '\r')
  [ "$(printf '%s\n' "$app" | grep -c .)" -le 1 ] || die "test-login: the directory has more than one app named '$name': remove the ones that are not this box's, then run this again"
  was=$(cat "$DEVBOX_HOME/test-login.app" 2>/dev/null | tr -d '\r\n') || was=
  {
    echo "In Azure (tenant $tenant), with your sign-in on this machine:"
    if [ -n "$app" ]; then
      echo "  app '$name' exists ($app): its credentials are replaced by the key the box holds"
      [ "$app" = "$was" ] || echo "  NOTE: this machine did not make that app${was:+ (the one it made was $was)}. Anyone in the directory may give an app this name: be sure it is yours."
    else echo "  make app '$name', whose one credential is the key the box holds"; fi
    echo "  the role '$TESTLOGIN_ROLE' (look at a machine, start it; nothing else), made if it is not there, on:"
    printf '%s\n' "$machines" | while read -r s rg vm; do echo "    $vm   (resource group $rg, subscription $s)"; done
    echo "  Whoever runs as '$DEVBOX_USER' on the box can then start these machines and see how they are."
    printf "Go on? Type yes: "
  } >&2
  testlogin_at_terminal || die "test-login: changing Azure is confirmed at a terminal"
  answer=$(read_typed)
  [ "$answer" = yes ] || die "not done — Azure is as it was"
  if [ -z "$app" ]; then
    app=$(az ad app create --display-name "$name" --sign-in-audience AzureADMyOrg --query appId -o tsv | tr -d '\r') && [ -n "$app" ] || die "test-login: could not make the app (above)"
    log "made app $name ($app)"
  fi
  printf '%s\n' "$app" > "$DEVBOX_HOME/test-login.app" 2>/dev/null || true
  # A new app takes a moment to be known to the call that gives it its credential.
  n=0
  until err=$(az ad app credential reset --id "$app" --cert "@$cert" -o none 2>&1); do
    n=$((n + 1)); [ "$n" -lt 6 ] || { printf '%s\n' "$err" >&2; die "test-login: could not give the app its certificate (above). If the app was made just now, wait a minute and run setup again"; }
    sleep 10
  done
  log "the app's one credential is now the box's key"
  oid=$(az ad sp show --id "$app" --query id -o tsv 2>/dev/null | tr -d '\r') || oid=
  [ -n "$oid" ] || oid=$(az ad sp create --id "$app" --query id -o tsv | tr -d '\r')
  [ -n "$oid" ] || die "test-login: could not make the app's service principal (above)"
  # The role: one for the directory (a custom role's name is the directory's), which may
  # be given in every subscription the file names. Found through any of them.
  want="$TESTLOGIN_ACTIONS [] 0"
  def=""; defsub=""
  for s in $subs; do
    def=$(az role definition list --custom-role-only true --name "$TESTLOGIN_ROLE" --subscription "$s" -o json 2>/dev/null) || def=""
    if [ -n "$def" ] && [ "$(printf '%s' "$def" | jq 'length' 2>/dev/null)" != 0 ]; then defsub=$s; break; fi
    def=""
  done
  asg=$(for s in $subs; do printf '/subscriptions/%s\n' "$s"; done)
  if [ -z "$def" ]; then
    az role definition create --subscription "$sub" -o none --role-definition "$(jq -n --arg n "$TESTLOGIN_ROLE" --argjson a "$TESTLOGIN_ACTIONS" --arg s "$asg" '{Name: $n, Description: "Look at a virtual machine and start it. Nothing else.", Actions: $a, NotActions: [], DataActions: [], NotDataActions: [], AssignableScopes: ($s | split("\n") | map(select(length > 0)))}')" \
      || die "test-login: could not make the role '$TESTLOGIN_ROLE' (above). Either your sign-in may not make roles in these subscriptions, or the directory has a role of that name that none of them may be given: look at it in Azure"
    log "made the role '$TESTLOGIN_ROLE'"
  else
    is=$(printf '%s' "$def" | jq -r '.[0].permissions | [(map(.actions // []) | add | sort | tojson), (map(.dataActions // []) | add | sort | tojson), (map((.notActions // []) + (.notDataActions // [])) | add | length | tostring)] | join(" ")' 2>/dev/null) || is=
    [ "$is" = "$want" ] || die "test-login: the directory has a role named '$TESTLOGIN_ROLE' that is not this tool's (it allows something else than: look at a machine, start it). Nothing is given — look at that role in Azure first"
    missing=$(printf '%s\n' "$asg" | while IFS= read -r s; do printf '%s' "$def" | jq -e --arg s "$s" '.[0].assignableScopes | map(ascii_downcase) | index($s | ascii_downcase)' >/dev/null 2>&1 || printf '%s\n' "$s"; done)
    if [ -n "$missing" ]; then
      # The role is there for other subscriptions: these are added to where it may be given.
      # (az's update wants the role by RoleName and by Id, the whole id of the definition.)
      merged=$(printf '%s' "$def" | jq -c --arg m "$missing" '.[0] | {RoleName: .roleName, Id: .id, Description: .description, Actions: (.permissions | map(.actions // []) | add), NotActions: [], DataActions: [], NotDataActions: [], AssignableScopes: (.assignableScopes + ($m | split("\n") | map(select(length > 0))))}')
      az role definition update --subscription "$defsub" -o none --role-definition "$merged" \
        || die "test-login: the role '$TESTLOGIN_ROLE' is there, and could not be made assignable in: $(echo $missing) (above)"
      log "the role '$TESTLOGIN_ROLE' may now be given in: $(echo $missing)"
    fi
  fi
  while read -r s rg vm; do
    scope=$(testlogin_scope "$s" "$rg" "$vm")
    az vm show --ids "$scope" --query id -o tsv >/dev/null 2>&1 || die "test-login: Azure has no machine $vm in resource group $rg of subscription $s — nothing is given for a name that is not there"
    n=0
    until err=$(az role assignment create --assignee-object-id "$oid" --assignee-principal-type ServicePrincipal --role "$TESTLOGIN_ROLE" --scope "$scope" -o none 2>&1); do
      n=$((n + 1)); [ "$n" -lt 12 ] || { printf '%s\n' "$err" >&2; die "test-login: could not give '$TESTLOGIN_ROLE' on $vm (above). A role or an app made just now takes a few minutes to be known: wait, then run setup again. Otherwise: may your sign-in assign roles there?"; }
      sleep 10
    done
    log "it has: $TESTLOGIN_ROLE  on  $vm"
  done <<EOF
$machines
EOF
  # What it has that the file does not name: said, never taken away here.
  scopes=$(printf '%s\n' "$machines" | while read -r s rg vm; do testlogin_scope "$s" "$rg" "$vm"; echo; done)
  for s in $subs; do
    have=$(az role assignment list --assignee "$oid" --all --subscription "$s" --query '[].[roleDefinitionName,scope]' -o tsv 2>/dev/null) \
      || { warn "could not ask what else the app has in subscription $s: look yourself (az role assignment list --all --assignee $app --subscription $s)"; continue; }
    have=$(printf '%s' "$have" | tr -d '\r')
    while IFS=$'\t' read -r r sc; do
      [ -n "$r" ] || continue
      if [ "$r" = "$TESTLOGIN_ROLE" ] && printf '%s\n' "$scopes" | grep -qixF -- "$sc"; then continue; fi
      warn "it also has, and the file does not say so: $r  on  $sc   (take it away in Azure if it should not)"
    done <<EOF
$have
EOF
  done
  printf '%s %s\n' "$app" "$tenant"
}

# The script the box runs, as the login user, to prove a narrow sign-in: in a throwaway az
# configuration it signs in and looks at each machine, again and again until both work (a
# new app and a new right take minutes to be known, and a sign-in made before the right
# was known does not see the machine: so it signs in anew each time). Exit 0 and a file
# `proved` when every machine is seen. The login user's own az sign-in is not touched.
# Reads app, tenant and the machines from the files setup wrote beside the key.
testlogin_prove_script() {
  printf '%s\n' "$TESTLOGIN_BOX_CLEAN"
  cat <<'EOF'
set -u
d="$HOME/$D"
app=$(sed -n 's/^app=//p' "$d/ids" 2>/dev/null | head -n 1); tenant=$(sed -n 's/^tenant=//p' "$d/ids" 2>/dev/null | head -n 1)
printf '%s%s' "$app" "$tenant" | grep -Eq '^[0-9a-fA-F-]{72}$' || { echo "  FAIL  the box's record of the narrow sign-in is missing or damaged (run: test-login setup)"; exit 1; }
[ -s "$d/machines" ] || { echo "  FAIL  the box has no list of the machines (run: test-login setup)"; exit 1; }
command -v az >/dev/null 2>&1 || { echo "  FAIL  az is not on the box"; exit 1; }
rm -f "$d/proved"
tries=${TRIES:-30}; n=0; signed=0; seen=""
while [ "$n" -lt "$tries" ]; do
  n=$((n + 1))
  # (Without a folder of its own az would sign in to the login user's real configuration.)
  t=$(mktemp -d "$d/.try.XXXXXX") && [ -d "$t" ] || { echo "  FAIL  could not make a folder for the try"; exit 1; }
  if err=$(AZURE_CONFIG_DIR="$t" az login --service-principal --username "$app" --tenant "$tenant" --certificate "$d/login.pem" --allow-no-subscriptions --output none 2>&1); then
    signed=1; bad=""; seen=""
    while read -r s rg vm; do
      [ -n "$s" ] || continue
      if AZURE_CONFIG_DIR="$t" az vm get-instance-view --subscription "$s" -g "$rg" -n "$vm" --query "name" -o tsv >/dev/null 2>&1; then seen="$seen $vm"; else bad="$bad $vm"; fi
    done < "$d/machines"
    rm -rf "$t"
    [ -n "$bad" ] || break
  else
    rm -rf "$t"; bad="all"
  fi
  [ "$n" -ge "$tries" ] || sleep 10
done
if [ "$signed" = 0 ]; then
  echo "  FAIL  the narrow sign-in does not sign in from the box. az said:"
  printf '%s\n' "$err" | tail -n 3 | sed 's/^/          /'
  exit 1
fi
echo "  ok    the narrow sign-in signs in from the box"
for vm in $seen; do echo "  ok    it sees $vm"; done
if [ -n "$bad" ]; then
  for vm in $bad; do echo "  FAIL  it does not see $vm"; done
  exit 1
fi
printf '%s\n' "$app" > "$d/proved"; chmod 600 "$d/proved"
EOF
}

testlogin_prove() { # host app tenant machines
  local host=$1 app=$2 tenant=$3 machines=$4
  # The ids and the machines go to the box as data, in files of their own; the script is the same each time.
  printf 'app=%s\ntenant=%s\n' "$app" "$tenant" | ssh_box "$host" "umask 077; mkdir -p \"\$HOME/$TESTLOGIN_DIR\"; cat > \"\$HOME/$TESTLOGIN_DIR/ids\"; rm -f \"\$HOME/$TESTLOGIN_DIR/proved\"" \
    || return 1
  printf '%s\n' "$machines" | ssh_box "$host" "umask 077; cat > \"\$HOME/$TESTLOGIN_DIR/machines\"" || return 1
  testlogin_prove_script | ssh_box "$host" "D='$TESTLOGIN_DIR' P='$TESTLOGIN_BOX_PATH' TRIES='$TESTLOGIN_TRIES' bash -s"
}

testlogin_setup() {
  local host machines cert ids rc app tenant
  need az; need jq
  machines=$(testlogin_machines) || die "test-login: the list of machines is not usable (above)"
  host=$(vault_host); ssh_box "$host" 'exit 0'
  cert=$(mktemp) || die "test-login: no temporary file"
  testlogin_box_key "$host" > "$cert" || { rm -f "$cert"; die "test-login: the box did not give its key's public half"; }
  grep -q 'END CERTIFICATE' "$cert" || { rm -f "$cert"; die "test-login: the box did not give its key's public half"; }
  rc=0; ids=$(testlogin_azure "$cert" "$machines") || rc=$?
  rm -f "$cert"
  [ "$rc" = 0 ] || exit "$rc"
  ids=$(printf '%s\n' "$ids" | tail -n 1)
  app=${ids%% *}; tenant=${ids##* }
  printf '%s' "$app$tenant" | grep -Eq '^[0-9a-fA-F-]{72}$' || die "test-login: Azure did not give the app's ids"
  log "proving it from the box (a new app and a new right take a few minutes to be known: up to $((TESTLOGIN_TRIES / 6)) minutes)"
  testlogin_prove "$host" "$app" "$tenant" "$machines" \
    || die "test-login: the narrow sign-in is made, and is not proved from the box (above). Nothing on the box uses it, and 'use' will refuse it. Wait a few minutes and run setup again: what is made is kept"
  log "done — the narrow sign-in works from the box. '$DEVBOX_USER' still has the sign-in it had: to change to this one, $(basename "$0") test-login use"
  log "(Azure may end an app's credential after a year: when the runners stop signing in, run setup again.)"
}

testlogin_use() {
  local host answer machines there
  host=$(vault_host); ssh_box "$host" 'exit 0'
  ssh_box "$host" "test -s \"\$HOME/$TESTLOGIN_DIR/login.pem\" && test -s \"\$HOME/$TESTLOGIN_DIR/proved\"" </dev/null \
    || die "test-login: the box has no narrow sign-in that setup has proved — run: $(basename "$0") test-login setup"
  # What is proved is what setup proved. A file changed since then (a machine added, or
  # taken out) has not been through setup: its machines are not the ones the box will try.
  machines=$(testlogin_machines) || die "test-login: the list of machines is not usable (above)"
  there=$(ssh_box "$host" "cat \"\$HOME/$TESTLOGIN_DIR/machines\"" </dev/null 2>/dev/null | sort -u) || there=
  [ "$machines" = "$there" ] || die "test-login: $(testlogin_file) has changed since setup last proved the sign-in — run: $(basename "$0") test-login setup"
  {
    echo "On '$DROPLET_NAME' ($host), for '$DEVBOX_USER':"
    echo "  sign out of Azure — every sign-in az keeps there, your own included"
    echo "  sign in with the narrow one (the test machines: look at, start)"
    echo "What this does is take your sign-in out of az's files on the box. What it cannot do:"
    echo "  - undo a copy of your sign-in that a session made before now. Only Azure ends"
    echo "    that: revoke your sign-in sessions in Entra afterwards. That step, not this"
    echo "    one, is what ends your sign-in's reach from the box for certain."
    echo "  - vouch for the box: these steps run as '$DEVBOX_USER', whose own shell starts first."
    echo "What also stops on the box, until you sign in there again for the moment it takes:"
    echo "every 'devbox -p <a test machine's profile> …' that asks Azure (up, down, status, ssh,"
    echo "toolchain). The test runs themselves go on as before."
    printf "Go on? Type yes: "
  } >&2
  testlogin_at_terminal || die "test-login: this is confirmed at a terminal"
  answer=$(read_typed)
  [ "$answer" = yes ] || die "not done — the box's Azure sign-in is as it was"
  # Proved once more, as setup proves it (it signs in and sees every machine), before
  # anything is given up for it. A right that went with a machine made again shows here.
  log "proving the narrow sign-in once more, before anything is signed out"
  testlogin_prove_script | ssh_box "$host" "D='$TESTLOGIN_DIR' P='$TESTLOGIN_BOX_PATH' TRIES=3 bash -s" \
    || die "test-login: the narrow sign-in does not see every machine now (above) — nothing was changed, so whatever sign-in the box had, YOURS INCLUDED IF YOU SIGNED IN THERE, is still there. A machine made again has lost its right, and one that is gone has to come out of $(testlogin_file): then $(basename "$0") test-login setup, then use"
  { printf '%s\n' "$TESTLOGIN_BOX_CLEAN"; cat <<'EOF'
set -eu
d="$HOME/$D"
app=$(sed -n 's/^app=//p' "$d/ids" | head -n 1); tenant=$(sed -n 's/^tenant=//p' "$d/ids" | head -n 1)
az account clear >/dev/null || { echo "test-login: az could not sign out — nothing more was done" >&2; exit 1; }
az login --service-principal --username "$app" --tenant "$tenant" --certificate "$d/login.pem" --allow-no-subscriptions --output none
# Said only when it is so: no person's sign-in is left in az's own files.
people=$(az account list --all --query "length([?user.type=='user'])" -o tsv 2>/dev/null) || people=unknown
[ "$people" = 0 ] || { echo "test-login: az still lists a person's sign-in ($people) — look at it on the box: az account list --all" >&2; exit 1; }
echo "test-login: az on the box is signed out of every sign-in it kept, and in with the narrow one"
# Other stores of az's sign-ins in this home (another configuration folder) are not az's own to clear.
n=$(find "$HOME" -maxdepth 5 -name 'msal_token_cache*' ! -path "$HOME/.azure/*" 2>/dev/null | grep -c . || true)
[ "$n" = 0 ] || echo "test-login: NOTE: $n other store(s) of az sign-ins are in this home (find ~ -name 'msal_token_cache*'): they may hold yours"
EOF
  } | ssh_box "$host" "D='$TESTLOGIN_DIR' P='$TESTLOGIN_BOX_PATH' bash -s" || die "test-login: the change did not go through (above). Look at it with: test-login status"
  testlogin_status
  log "NOW, to finish it: revoke your sign-in sessions in Entra (entra.microsoft.com, Users, you, Revoke sessions), then sign in again on your own machines"
  log "and run one test on a test machine from the box (/lin-test): that it starts a machine is the proof that matters"
}

testlogin_status() {
  local host out line
  host=$(vault_host); ssh_box "$host" 'exit 0'
  out=$({ printf '%s\n' "$TESTLOGIN_BOX_CLEAN"; cat <<'EOF'
d="$HOME/$D"
app=$(sed -n 's/^app=//p' "$d/ids" 2>/dev/null | head -n 1)
printf '%s' "$app" | grep -Eq '^[0-9a-fA-F-]{36}$' || app=""
if [ -z "$app" ]; then echo "narrow not-made"
elif [ "$(cat "$d/proved" 2>/dev/null)" = "$app" ]; then echo "narrow proved $app"
else echo "narrow unproved $app"; fi
if ! command -v az >/dev/null 2>&1; then echo "az missing"; exit 0; fi
who=$(az account list --all --query "[].[user.type, user.name]" -o tsv 2>/dev/null) || { echo "az error"; exit 0; }
[ -n "$who" ] || echo "az nobody"
printf '%s\n' "$who" | sort -u | while IFS=$'\t' read -r kind name; do
  [ -n "$kind" ] || continue
  if [ "$kind" = servicePrincipal ] && [ "$name" = "$app" ]; then echo "az narrow"
  elif [ "$kind" = servicePrincipal ]; then echo "az other-app"
  else echo "az person"; fi
done
EOF
  } | ssh_box "$host" "D='$TESTLOGIN_DIR' P='$TESTLOGIN_BOX_PATH' bash -s") || die "test-login: could not ask the box"
  # Only words this tool knows are shown: the rest is the login user's to write.
  while IFS= read -r line; do
    case "$line" in
      "narrow not-made") echo "the narrow sign-in: not made (test-login setup)" ;;
      "narrow proved "*) printf '%s' "${line#narrow proved }" | grep -Eq '^[0-9a-fA-F-]{36}$' && echo "the narrow sign-in: made and proved (app ${line#narrow proved })" ;;
      "narrow unproved "*) echo "the narrow sign-in: made, NOT proved from the box — 'use' refuses it (run: test-login setup)" ;;
      "az missing") echo "az on the box: not installed" ;;
      "az error") echo "az on the box: could not be asked who is signed in" ;;
      "az nobody") echo "az on the box: signed in as nobody" ;;
      "az narrow") echo "az on the box: signed in with the narrow sign-in" ;;
      "az other-app") echo "az on the box: also signed in as another app" ;;
      "az person") echo "az on the box: A PERSON'S OWN SIGN-IN IS THERE — whoever runs as '$DEVBOX_USER' holds it (test-login use takes it away)" ;;
    esac
  done <<EOF
$out
EOF
  echo "(What the box says of itself is its login user's to say: take it as a report, not as proof. What Azure gave the narrow sign-in is in Azure: az role assignment list --all --assignee <the app>.)"
}

cmd_test_login() {
  load_conf
  local sub=${1:-}; [ $# -eq 0 ] || shift
  [ $# -eq 0 ] || die "usage: $(basename "$0") test-login discover | setup | use | status"
  case "$sub" in
    discover) secrets_need_open; testlogin_discover ;;
    setup)    secrets_need_open; testlogin_setup ;;
    use)      testlogin_use ;;
    status)   testlogin_status ;;
    *) die "usage: $(basename "$0") test-login discover | setup | use | status" ;;
  esac
}
