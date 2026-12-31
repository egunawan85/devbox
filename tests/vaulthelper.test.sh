#!/usr/bin/env bash
# Regression suite for devbox-vault (deploy/box/devbox-vault) and its install script
# (deploy/lib/vaulthelper.sh).
#
# Laptop side only. The helper's pure parts (hiding values, the limits, the shapes, which
# allowance covers what) run here with invented data; the script that would be sent to a
# box is built and checked, never run. What needs a box — sudo, the vault, stopping a
# command at expiry — is rehearsed on a throwaway box (see deploy/README.md).
#
# Run: tests/vaulthelper.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI="$ROOT/deploy/devbox"
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/vaulthelper-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

echo "the helper's own logic"
out=$(SCRATCH="$SCRATCH" SRC="$ROOT/deploy/box/devbox-vault" python3 - <<'PY' 2>&1
import json, os, pwd, time
scratch = os.environ["SCRATCH"]
me = pwd.getpwuid(os.getuid()).pw_name
conf = os.path.join(scratch, "helper.json")
json.dump({"mount": "secret", "login": me, "op": me}, open(conf, "w"))
os.mkdir(os.path.join(scratch, "allow"))
src = open(os.environ["SRC"]).read()
src = src.replace('CONF = "/etc/devbox/vault-helper.json"', 'CONF = %r' % conf)
src = src.replace('ALLOW_DIR = "/run/devbox-vault/allow"', 'ALLOW_DIR = %r' % os.path.join(scratch, "allow"))
src = src.replace('RULES = "/etc/devbox/vault-rules"', 'RULES = %r' % os.path.join(scratch, "rules"))
g = {"__name__": "helper"}
exec(compile(src, "devbox-vault", "exec"), g)
g["boot_id"] = lambda: "boot-1"

def t(name, cond):
    print(("ok   " if cond else "FAIL ") + name)

# hiding values
M = g["Masker"]
m = M([b"s3cret-value", b"abc"])
t("a value is hidden", m.feed(b"x s3cret-value y\n") + m.flush() == b"x *** y\n")
m = M([b"s3cret-value"])
a = m.feed(b"x s3cr"); b = m.feed(b"et-value y"); c = m.flush()
t("a value split over two reads is hidden", a + b + c == b"x *** y" and b"s3cr" not in a)
m = M([b"s3cret-value"])
t("ordinary output is not held back", m.feed(b"hello\n") == b"hello\n")
m = M([b"abc"])
t("very short values are left alone", m.feed(b"abc") + m.flush() == b"abc")
m = M([b"s3cret-value"])
t("a false start is released", m.feed(b"s3cr") + m.feed(b"ow") + m.flush() == b"s3crow")

# limits
L = g["_limits"]; now = 1000000
five = [[now - 10 * i, "e/k"] for i in range(5)]
t("5 wrong tries close one value", L(five, ["e/k"], now) is not None)
t("...but not another value", L(five, ["e/other"], now) is None)
t("tries older than an hour do not count", L([[now - 4000, "e/k"]] * 5, ["e/k"], now) is None)
t("20 wrong tries an hour close everything", L([[now - i, "e/k%d" % i] for i in range(20)], ["x/y"], now) is not None)
t("60 wrong tries a day close everything", L([[now - 4000 - i, "e/k%d" % i] for i in range(60)], ["x/y"], now) is not None)

# shapes
open(os.path.join(scratch, "rules"), "w").write(
    "example-web URL url\nexample-* PORT int\n*.pem __file__ pem\nexample-web MODE oneof dev,prd\n"
    "example-web NAME regex [a-z]+\nexample-web SIZE len 3-5\nbogus line\n")
R = g["load_rules"]()
S = g["shape_of"]
t("rules load, bad lines dropped", len(R) == 6)
t("url ok", S(R, "example-web", "URL", b"https://example.invalid/x") == ("url", True))
t("url wrong", S(R, "example-web", "URL", b"not a url") == ("url", False))
t("pattern on the entry name", S(R, "example-api", "PORT", b"8080") == ("int", True))
t("no rule for a key", S(R, "example-web", "OTHER", b"x") == (None, None))
t("oneof", S(R, "example-web", "MODE", b"prd")[1] and not S(R, "example-web", "MODE", b"x")[1])
t("regex is a full match", S(R, "example-web", "NAME", b"abc")[1] and not S(R, "example-web", "NAME", b"abc1")[1])
t("len", S(R, "example-web", "SIZE", b"abcd")[1] and not S(R, "example-web", "SIZE", b"ab")[1])
t("pem", S(R, "x.pem", "__file__", b"-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n")[1])

# allowances
def allow(name, entry, keys, expires, boot="boot-1"):
    json.dump({"entry": entry, "keys": keys, "expires": expires, "boot": boot, "made": 0},
              open(os.path.join(scratch, "allow", name), "w"))
now = time.time()
allow("a", "example-web", ["A", "B"], now + 60)
allow("b", "example-api", None, now + 60)
allow("c", "example-old", None, now - 1)
allow("d", "example-reboot", None, now + 60, boot="boot-0")
C = g["covering"]
t("named keys inside the allowance", C("example-web", ["A"]) is not None)
t("a key outside the allowance", C("example-web", ["A", "C"]) is None)
t("no keys named: the allowance decides", C("example-web", [])["keys"] == ["A", "B"])
t("whole-entry allowance covers any key", C("example-api", ["Z"]) is not None)
t("another entry is not covered", C("example-other", []) is None)
t("an expired allowance does not count", C("example-old", []) is None)
t("an allowance from before a restart does not count", C("example-reboot", []) is None)
t("dead allowances are cleared away", sorted(os.listdir(os.path.join(scratch, "allow"))) == ["a", "b"])

# names
t("entry names cannot leave the mount", not g["NAME"].match("../sys/x") and not g["NAME"].match("a/b") and g["NAME"].match("example-web.deploy.prd"))
t("key names", g["KEY"].match("__file__") and not g["KEY"].match("-x") and not g["KEY"].match("a b"))
PY
)
while IFS= read -r line; do
  case "$line" in "ok   "*) ok "${line#ok   }" ;; "FAIL "*) bad "${line#FAIL }" ;; *) bad "unexpected output" "$line" ;; esac
done <<EOT
$out
EOT

H="$SCRATCH/home"; CONF="$SCRATCH/example.conf"
mkdir -p "$H/.ssh" "$H/.config/devbox/example"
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
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; "$@"' _ "$@" 2>&1
}

echo "the script sent to the box"
printf '# a comment\nexample-web  URL  url\nexample-*  PORT  int\n' > "$H/.config/devbox/example/vault-rules"
s=$(render vaulthelper_box_script); rc=$?
check "it builds" '[ $rc -eq 0 ]' "$s"
check "it is valid bash" 'printf "%s\n" "$s" | bash -n'
check "it carries the helper whole" 'has "$s" "def cmd_run(actor, args):" && has "$s" "if __name__ == \"__main__\":"'
check "it carries the rules, without comments" 'has "$s" "example-web  URL  url" && ! has "$s" "# a comment"'
check "the sudo rule names the helper and nothing else" 'has "$s" "ALL=(root) NOPASSWD: /usr/local/sbin/devbox-vault\\n"'
check "the helper is valid Python" 'python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$ROOT/deploy/box/devbox-vault"'
s=$(render admin_root_body)
check "it is part of configure --admin" 'has "$s" "vault helper: installed devbox-vault"'

echo "bad rules are refused"
for r in "example-web URL nosuchshape" "example-web URL" "example;id URL url" "example-web URL len"; do
  printf '%s\n' "$r" > "$H/.config/devbox/example/vault-rules"
  s=$(render vaulthelper_box_script); rc=$?
  check "refused: $r" '[ $rc -ne 0 ] && has "$s" "invalid vault rules"' "$s"
done
rm -f "$H/.config/devbox/example/vault-rules"
s=$(render vaulthelper_box_script); rc=$?
check "no rules file is fine" '[ $rc -eq 0 ]' "$s"

echo "vault allow checks its arguments before it contacts anything"
al() { render vault_allow "$@"; }
s=$(al); check "an entry is needed" 'has "$s" "usage:"' "$s"
s=$(al example-web 9h); check "more than 8 hours" 'has "$s" "between 1 second and 8 hours"' "$s"
s=$(al example-web 0m); check "no time at all" 'has "$s" "between 1 second and 8 hours"' "$s"
s=$(al 'example;id' 5m); check "a bad entry name" 'has "$s" "bad entry name"' "$s"
s=$(al example-web 'A;B' 5m); check "a bad key name" 'has "$s" "bad key name"' "$s"

echo "the earlier secrets-push program"
s=$(render admin_root_body)
check "the root part takes it away: script, link, sudo rule, folder, user" \
  'has "$s" "/usr/local/sbin/devbox-secrets-push" && has "$s" "/usr/local/bin/secrets-push" && has "$s" "/etc/sudoers.d/93-devbox-secrets-push" && has "$s" "rm -rf /etc/devbox/push" && has "$s" "for u in op-push devbox-push"'
check "and nothing installs it any more" '! has "$s" "secrets-push: installed"'
g=$(render secretspush_gone_script)
check "the removal is a script bash accepts, and says what to delete in Azure" 'printf "%s\n" "$g" | bash -n && has "$g" "devbox-secrets-push), delete that app"'

echo
echo "vaulthelper: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
