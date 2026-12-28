#!/usr/bin/env bash
# Regression suite for secrets-push (deploy/box/devbox-secrets-push) and its install
# script (deploy/lib/secretspush.sh).
#
# Laptop side only; nothing here contacts a box or Azure. The script's own logic runs with
# invented data and a stand-in for the vault. Plan / confirm against a stand-in Key Vault
# is rehearsed on a throwaway box (see deploy/README.md).
#
# Run: tests/secretspush.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/secretspush-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

echo "the script's own logic"
out=$(SCRATCH="$SCRATCH" SRC="$ROOT/deploy/box/devbox-secrets-push" python3 - <<'PY' 2>&1
import base64, os
scratch = os.environ["SCRATCH"]
lst = os.path.join(scratch, "list")
open(lst, "w").write(
    "example-web prd example-kv example-web.deploy.prd DB_PASSWORD db-password\n"
    "example-web prd example-kv example-web.cert.pem __file__ tls-cert\n"
    "example-web dev example-kv-dev example-web.deploy.dev * *\n"
    "example-api prd example-kv2 example-api.prd * *\n")
src = open(os.environ["SRC"]).read().replace('LIST = "/etc/devbox/push/list"', 'LIST = %r' % lst)
g = {"__name__": "push"}
exec(compile(src, "secrets-push", "exec"), g)
def t(name, cond): print(("ok   " if cond else "FAIL ") + name)
def dies(f):
    try: f()
    except SystemExit as e: return e.code != 0
    return False

v, rows = g["rows_for"]("example-web", "prd")
t("a listed project gets its fixed Key Vault and rows", v == "example-kv" and len(rows) == 2)
t("another env of the same project is separate", g["rows_for"]("example-web", "dev")[0] == "example-kv-dev")
t("an unlisted project gets nothing", g["rows_for"]("example-other", "prd") == (None, []))

store = {
    "example-web.deploy.prd": {"DB_PASSWORD": "fake-pw", "OTHER": "x"},
    "example-web.cert.pem": {"__file__": base64.b64encode(b"-----BEGIN FAKE-----\n").decode()},
    "example-web.deploy.dev": {"A_B": "1", "C": "2"},
    "example-api.prd": {"bad.name": "1"},
}
g["read_entry"] = lambda mount, entry: store.get(entry)
items = g["gather"]("secret", rows)
t("only the listed keys are taken", [i[0] for i in items] == ["db-password", "tls-cert"])
t("a file entry is sent as its text", items[1][2] == "-----BEGIN FAKE-----\n")
items = g["gather"]("secret", g["rows_for"]("example-web", "dev")[1])
t("* takes every key, A_B becomes A-B", [i[0] for i in items] == ["A-B", "C"])
t("a key that cannot be a secret name stops the run", dies(lambda: g["gather"]("secret", g["rows_for"]("example-api", "prd")[1])))
t("a missing entry stops the run", dies(lambda: g["gather"]("secret", [("example-none", "K", "k")])))
t("a missing key stops the run", dies(lambda: g["gather"]("secret", [("example-web.deploy.prd", "NOPE", "nope")])))
t("the same secret name twice stops the run", dies(lambda: g["gather"]("secret", [("example-web.deploy.prd", "DB_PASSWORD", "x"), ("example-web.deploy.prd", "OTHER", "x")])))
store["example-web.deploy.prd"]["DB_PASSWORD"] = ""
t("an empty value stops the run", dies(lambda: g["gather"]("secret", rows)))
t("the program has no delete request in it", '"DELETE"' not in src and "'DELETE'" not in src)
PY
)
while IFS= read -r line; do
  case "$line" in "ok   "*) ok "${line#ok   }" ;; "FAIL "*) bad "${line#FAIL }" ;; secrets-push:*) ;; *) bad "unexpected output" "$line" ;; esac
done <<EOT
$out
EOT

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"; DH="$H/.config/devbox/example"
mkdir -p "$H/.ssh" "$DH"
echo "ssh-ed25519 AAAAfakeloginblob0001 example@laptop" > "$H/.ssh/id_ed25519.pub"
echo "ecdsa-sha2-nistp256 AAAAfakevaultblob0001 devbox-touch-vault@secretive.example.local" > "$H/.ssh/devbox_vault_admin.pub"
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
VAULT_ADMIN_PUBKEY_FILE="$H/.ssh/devbox_vault_admin.pub"
EOT
render() {
  HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"; . "$SCRIPT_DIR/lib/setup.sh"; . "$SCRIPT_DIR/lib/secretsdir.sh"
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"; . "$SCRIPT_DIR/lib/secretspush.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; "$@"' _ "$@" 2>&1
}

echo "the script sent to the box"
s=$(render admin_root_body)
check "without a push list, secrets-push is not installed" '! has "$s" "secrets-push: installed"' 
printf '# comment\nexample-web prd example-kv example-web.deploy.prd DB_PASSWORD db-password   # why\nexample-web prd example-kv example-web.deploy.prd * *\n' > "$DH/push.list"
s=$(render secretspush_box_script); rc=$?
check "with one, it builds" '[ $rc -eq 0 ]' "$s"
check "it is valid bash" 'printf "%s\n" "$s" | bash -n'
check "it carries the list, comments dropped" 'has "$s" "example-web prd example-kv example-web.deploy.prd DB_PASSWORD db-password" && ! has "$s" "# why"'
check "the sudo rule names the script and nothing else" 'has "$s" "ALL=(root) NOPASSWD: /usr/local/sbin/devbox-secrets-push\\n"'
check "it refuses to leave test endpoints unnoticed" 'has "$s" "no test endpoints installed"'
s=$(render admin_root_body)
check "it is part of configure --admin" 'has "$s" "secrets-push: installed the script"'

echo "bad lists are refused"
while IFS= read -r r; do
  printf '%s\n' "$r" > "$DH/push.list"
  s=$(render secretspush_box_script); rc=$?
  check "refused: $r" '[ $rc -ne 0 ] && has "$s" "invalid push list"' "$s"
done <<'EOT'
example-web prd example-kv example-web.deploy.prd DB_PASSWORD
example-web prd example_kv example-web.deploy.prd DB_PASSWORD db-password
example-web prd example-kv example-web.deploy.prd DB_PASSWORD db_password
example-web prd example-kv example-web.deploy.prd * db-password
example-web prd example-kv ../x DB_PASSWORD db-password
example;id prd example-kv example-web.deploy.prd DB_PASSWORD db-password
EOT
printf 'example-web prd example-kv e K k\nexample-web prd example-kv2 e K2 k2\n' > "$DH/push.list"
s=$(render secretspush_box_script); rc=$?
check "refused: two Key Vaults for one project and env" '[ $rc -ne 0 ] && has "$s" "two Key Vaults"' "$s"

echo "the Azure login's expiry"
day() { date -v"$1"d +%Y-%m-%d 2>/dev/null || date -d "$1 days" +%Y-%m-%d; }
cred() { printf '{"tenant":"t","client_id":"c","client_secret":"fake","expires":"%s"}\n' "$1" > "$DH/push-credential.json"; }
cred "$(day +10)"; s=$(render push_cred_warn)
check "a warning inside 30 days" 'has "$s" "runs out in"' "$s"
cred "$(day +90)"; s=$(render push_cred_warn)
check "silence when it is far off" '[ -z "$s" ]' "$s"
cred "$(day -2)"; s=$(render push_cred_warn)
check "a warning once it has run out" 'has "$s" "has run out"' "$s"
s=$(render push_credential)
check "an expired login is not delivered" 'has "$s" "ran out"' "$s"
printf '{"tenant":"t","client_id":"c","expires":"2030-01-01"}\n' > "$DH/push-credential.json"
s=$(render push_credential)
check "an incomplete login is not delivered" 'has "$s" "needs four text fields"' "$s"
check "…and its content is not echoed" '! has "$s" "\"tenant\""' "$s"

echo
echo "secretspush: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
