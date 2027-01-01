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
os.mkdir(os.path.join(scratch, "shm"))
src = src.replace('SHM = "/dev/shm"', 'SHM = %r' % os.path.join(scratch, "shm"))
# No cgroups here: only root may make one, and these checks are not root. (On a Linux
# machine the real place is there, and a run that cannot make its cgroup runs nothing.)
assert 'CGROOT = "/sys/fs/cgroup"' in src
src = src.replace('CGROOT = "/sys/fs/cgroup"', 'CGROOT = %r' % os.path.join(scratch, "no-cgroups"))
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

# an entry as a file where the project looks for it (run --file)
import base64, io, subprocess, sys, types
home = os.path.join(scratch, "home"); proj = os.path.join(scratch, "proj"); other = os.path.join(scratch, "other")
os.makedirs(os.path.join(home, ".config/devbox")); os.makedirs(proj + "/cfg"); os.makedirs(other)
open(os.path.join(home, ".config/devbox/secrets.map"), "w").write(
    "# a comment\nexample-web %s/.env\nexample-cert.pem %s/cert.pem\nexample-two %s/cfg/two.env\nexample-two %s/two.env\n" % (proj, proj, proj, other))
shm = g["SHM"]
MP, UF, AL = g["mapped_paths"], g["unplace_file"], g["as_login"]
def PF(entry, src, at, cwd):
    return json.loads(g["place_files"](home, entry, src, at, cwd, shm))
def refused(fn, *a):
    try:
        fn(*a)
    except RuntimeError as e:
        return str(e) or "refused"
    return ""
t("the path comes from the map", MP(home, "example-web") == [proj + "/.env"])
t("an entry with two lines in the map has two paths", MP(home, "example-two") == [proj + "/cfg/two.env", other + "/two.env"])
t("an entry the map does not have has no path", "--file=<path>" in refused(MP, home, "example-none"))
run_dir = os.path.join(shm, "devbox-vault-run.999999.0123456789abcdef"); os.mkdir(run_dir)
priv = os.path.join(run_dir, "example-web"); open(priv, "w").write("X=1\n")
d = PF("example-web", priv, None, proj)[0]
t("the link is made at the mapped path", d == proj + "/.env" and os.readlink(d) == priv and open(d).read() == "X=1\n")
why = refused(PF, "example-web", priv, None, proj)
t("a link another run has there is not written over, and is called that", "another run has its file" in why and os.readlink(d) == priv)
UF(d, "/elsewhere")
t("a link that is not this run's is left", os.path.islink(d))
UF(d, priv)
t("this run's link is taken away", not os.path.lexists(d))
os.symlink(os.path.join(shm, "devbox-vault-run.1.00000000000000aa", "gone"), d)
t("a link an earlier run left, which leads nowhere, is replaced", os.readlink(PF("example-web", priv, None, proj)[0]) == priv)
os.unlink(d); os.symlink("/dev/shm/devbox-secrets/example-web.env", d)
t("and so is one of the linked files of before", os.readlink(PF("example-web", priv, None, proj)[0]) == priv)
os.unlink(d); os.symlink("../somewhere/else.env", d)
t("a link of somebody's own is never replaced, though it leads nowhere", "not a link this made" in refused(PF, "example-web", priv, None, proj) and os.readlink(d) == "../somewhere/else.env")
os.unlink(d)
open(d, "w").write("mine\n")
t("a real file is never written over", refused(PF, "example-web", priv, None, proj) and open(d).read() == "mine\n")
os.unlink(d)
d3 = PF("example-web", priv, "sub/../other.env", proj)[0]
t("a path given by hand is taken from where the command was run", d3 == proj + "/other.env")
os.unlink(d3)
t("a folder that is not there is not made", refused(PF, "example-web", priv, "nofolder/x.env", proj) and not os.path.exists(proj + "/nofolder"))
two = PF("example-two", priv, None, proj)
t("an entry with two paths is placed at both", two == [proj + "/cfg/two.env", other + "/two.env"] and all(os.readlink(x) == priv for x in two))
for x in two:
    os.unlink(x)
open(other + "/two.env", "w").write("taken\n")
t("or at neither, when one of them is taken", refused(PF, "example-two", priv, None, proj) and not os.path.lexists(proj + "/cfg/two.env"))
os.unlink(other + "/two.env")
# a worktree of the project: the file belongs at the same place in it
os.mkdir(proj + "/.git"); os.makedirs(proj + "/.git/worktrees/wt")
wt = os.path.join(scratch, "wt"); os.makedirs(wt + "/cfg")
open(wt + "/.git", "w").write("gitdir: %s/.git/worktrees/wt\n" % proj)
dw = PF("example-web", priv, None, wt + "/cfg")
t("run from a worktree of the project, the file goes to the same place in the worktree", dw == [wt + "/.env"] and not os.path.lexists(proj + "/.env"))
os.unlink(dw[0])
os.mkdir(other + "/.git")
t("run from another project, it goes where the map says", PF("example-web", priv, None, other) == [proj + "/.env"])
os.unlink(proj + "/.env")
shutil_rm = __import__("shutil").rmtree; shutil_rm(run_dir)

me_pw = pwd.getpwuid(os.getuid())
t("what is done as the login user gives its answer back", AL(me_pw, lambda a: a + "!", "x") == "x!")
def boom():
    raise RuntimeError("no good")
t("...and what went wrong", refused(AL, me_pw, boom) == "no good")
g["AS_LOGIN_WAIT"] = 1
began = time.time()
t("a step that never answers is ended, and is a refusal", refused(AL, me_pw, lambda: time.sleep(30) or "late") and time.time() - began < 10)
g["AS_LOGIN_WAIT"] = 20
# The drop to the login user, in its order, before the step is run; and in a process of its own.
calls = []
real = {n: getattr(os, n) for n in ("geteuid", "setgroups", "setgid", "setuid")}
os.geteuid = lambda: 0
os.setgroups = lambda x: calls.append("groups")
os.setgid = lambda x: calls.append("gid")
os.setuid = lambda x: calls.append("uid")
g["os"].getgrouplist = lambda n, gid: []
got = AL(me_pw, lambda: ",".join(calls) + " in %d" % os.getpid())
for n, f in real.items():
    setattr(os, n, f)
t("as root it gives up its groups, its group and its user, in that order, before the step", got.startswith("groups,gid,uid in "))
t("and the step runs in a process of its own", got != "groups,gid,uid in %d" % os.getpid() and not calls)

VF = g["value_forms"]
t("a value is hidden with and without its quotes", set(VF(b'"quoted-secret-value"')) >= {b'"quoted-secret-value"', b"quoted-secret-value"})
t("and without the comment after it", b"plain-secret-value" in VF(b"plain-secret-value # a note"))
t("a quoted value with a comment after it is hidden without either", b"quoted-secret-value" in VF(b'"quoted-secret-value" # a note') and b'"quoted-secret-value"' in VF(b'"quoted-secret-value" # a note'))
t("a comment set off by a tab is a comment too", b"plain-secret-value" in VF(b"plain-secret-value\t# a note"))
t("a # inside a value is part of it", VF(b"secret#with-a-hash") == [b"secret#with-a-hash"])
t("and line by line, when it has several", b"second-line-of-the-secret-000" in VF(b"first-line-of-the-secret-000\nsecond-line-of-the-secret-000"))

# the run itself, with what only root may do set aside, and the login user's home the
# stand-in one (where its copy of the map is)
fake_pw = types.SimpleNamespace(pw_name=me_pw.pw_name, pw_uid=me_pw.pw_uid, pw_gid=me_pw.pw_gid, pw_dir=home, pw_shell=me_pw.pw_shell)
g["pwd"] = types.SimpleNamespace(getpwnam=lambda n: fake_pw, getpwuid=lambda u: fake_pw)
os.setgroups = lambda *a: None
g["log"] = lambda *a, **k: None
store = {"example-web": {"A": "one-value-here", "B": "two-secret-value", "Q": '"quoted-secret-value"'},
         "example-cert.pem": {"__file__": base64.b64encode(b"PEM-DATA-THAT-IS-LONG-ENOUGH-1234\n").decode()}}
g["read_entry"] = lambda e: store.get(e)
g["caller_env"] = lambda uid: {"HOME": home, "PATH": "/usr/local/bin:/usr/bin:/bin"}
def allow_now(name, entry, keys, secs=60):
    allow(name, entry, keys, time.time() + secs)
allow_now("w", "example-web", None)
allow_now("p", "example-cert.pem", None)
allow_now("n", "example-narrow", ["A"])
store["example-narrow"] = dict(store["example-web"])
os.chdir(other)
def run(*args):
    raw = io.BytesIO()
    err, sys.stderr = sys.stderr, io.TextIOWrapper(raw, write_through=True)   # the run writes to its .buffer too
    out_raw = io.BytesIO()
    out, sys.stdout = sys.stdout, io.TextIOWrapper(out_raw, write_through=True)
    try:
        rc = g["cmd_run"]("me", list(args))
    except SystemExit as e:
        rc = e.code
    except BaseException as e:     # never lost with the stand-in stderr: said, as a failure
        rc = "raised %r" % (e,)
    sys.stderr.flush(); sys.stdout.flush()
    said, sys.stderr = raw.getvalue().decode(errors="replace"), err
    shown, sys.stdout = out_raw.getvalue().decode(errors="replace"), out
    if isinstance(rc, str):
        print("FAIL the run %s: %s" % (" ".join(args[:2]), rc))
    return rc, said, shown
def left():
    return [n for n in os.listdir(shm) if n.startswith("devbox-vault-run.")]
seen = os.path.join(scratch, "seen")
rc, said, shown = run("example-web", "--file", "--", "sh", "-c", 'cat "$1/.env" > "$0"; printenv A >> "$0"; stat -f %Lp "$DEVBOX_X" 2>/dev/null; true', seen, proj)
t("a settings entry is the file the project reads, and is not in the environment", rc == 0 and open(seen).read() == 'A=one-value-here\nB=two-secret-value\nQ="quoted-secret-value"\n')
t("it says where it put the file", "example-web is at %s/.env while this runs" % proj in said)
t("the file and its link are gone when the command ends", not os.path.lexists(proj + "/.env") and not left())
rc, said, shown = run("example-web", "--file", "--", "sh", "-c", '. "$0/.env"; echo "got $Q and $A"; ls -ld "$(dirname "$(readlink "$0/.env")")" "$(readlink "$0/.env")"', proj)
t("a value read out of the file is hidden, with its quotes or without", rc == 0 and "got *** and ***" in shown and "quoted-secret-value" not in shown)
t("the private file is the login user's alone, in a folder that is", "drwx------" in shown and "-rw-------" in shown)
rc, said, shown = run("example-cert.pem", "--file=certs.pem", "--", "sh", "-c", 'cat certs.pem > "$0"', seen)
t("a whole-file entry is placed where it is asked for", rc == 0 and open(seen).read() == "PEM-DATA-THAT-IS-LONG-ENOUGH-1234\n" and not os.path.lexists(other + "/certs.pem"))
rc, said, shown = run("example-narrow", "--file=narrow.env", "--", "sh", "-c", 'cat narrow.env > "$0"', seen)
t("only the allowed keys are in the file, and it says which", rc == 0 and open(seen).read() == "A=one-value-here\n" and "holds 1 of the entry's 3 settings (A)" in said)
rc, said, shown = run("example-web", "A", "--file", "+", "example-cert.pem", "--file=c.pem", "--", "sh", "-c", 'cat "$1/.env" c.pem > "$0"', seen, proj)
t("several entries are given to one command", rc == 0 and open(seen).read() == "A=one-value-here\nPEM-DATA-THAT-IS-LONG-ENOUGH-1234\n" and not left()
  and not os.path.lexists(proj + "/.env") and not os.path.lexists(other + "/c.pem"))
rc, said, shown = run("example-web", "--file", "+", "example-none", "--", "sh", "-c", 'echo ran > "$0"', seen + "x")
t("all of them are allowed, or nothing is run", rc == 3 and not os.path.exists(seen + "x") and not left() and not os.path.lexists(proj + "/.env"))
allow_now("g", "example-gone", None)
rc, said, shown = run("example-web", "--file", "+", "example-gone", "--", "sh", "-c", 'echo ran > "$0"', seen + "x")
t("an entry the vault does not have stops the run, with nothing of the first left behind", rc == 1 and not os.path.exists(seen + "x") and not left() and not os.path.lexists(proj + "/.env"))
allow_now("wide", "example-both", None, 5); allow_now("narrowlong", "example-both", ["A"], 60)
t("with no keys named, an allowance for the whole entry comes before a longer one for some keys", C("example-both", [])["keys"] is None and C("example-both", ["A"])["keys"] == ["A"])
rc, said, shown = run("example-web", "+", "example-web", "A", "--", "true")
t("an entry is named once", rc == 2)
open(proj + "/.env", "w").write("keep\n")
seen2 = os.path.join(scratch, "seen2")
rc, said, shown = run("example-web", "--file", "--", "sh", "-c", 'echo ran > "$0"', seen2)
t("a file that is there stops the run before it starts", rc == 1 and "nothing was run" in said and not os.path.exists(seen2)
  and open(proj + "/.env").read() == "keep\n" and not left())
os.unlink(proj + "/.env")
rc, said, shown = run("example-web", "--", "sh", "-c", 'printenv A > "$0"; printenv DEVBOX_VAULT_RUN >> "$0"; test ! -e "$1/.env"', seen, proj)
t("without --file the values are in the environment and no file is placed", rc == 0 and open(seen).read() == "one-value-here\n1\n")
rc, said, shown = run("example-web", "--file", "--file=x", "--", "true")
t("--file is given once for an entry", rc == 2 and "usage" in said)
rc, said, shown = run("example-web", "--other", "--", "true")
t("an option it does not know is refused", rc == 2 and "usage" in said)
rc, said, shown = run("example-none", "--file", "--", "true")
t("an entry that is not allowed is not placed", rc == 3 and not left())
g["caller_env"] = lambda uid: {"HOME": home, "PATH": "/usr/bin:/bin", "DEVBOX_VAULT_RUN": "1"}
rc, said, shown = run("example-web", "--", "true")
t("a run inside a run is refused, and told to name both entries in one", rc == 2 and "+ between them" in said)
g["caller_env"] = lambda uid: {"HOME": home, "PATH": "/usr/local/bin:/usr/bin:/bin"}
# the allowed time, whatever becomes of the command's output
store["example-short"] = dict(store["example-web"])
allow_now("s", "example-short", None, 2)
began = time.time()
rc, said, shown = run("example-short", "--file=short.env", "--", "sh", "-c", 'exec >/dev/null 2>&1; sleep 20; echo late > "$0"', seen2)
took = time.time() - began
t("a command that sends its output elsewhere is still stopped when the time is over",
  rc == 124 and took < 12 and not os.path.exists(seen2) and not left() and not os.path.lexists(other + "/short.env") and "allowed time is over" in said)
allow_now("s", "example-short", None, 60)
began = time.time()
rc, said, shown = run("example-short", "--", "sh", "-c", '(sleep 2; rm -f "$0") & sleep 20; echo late > "$1"', os.path.join(scratch, "allow", "s"), seen2)
t("and when its allowance is revoked", rc == 124 and time.time() - began < 12 and not os.path.exists(seen2) and "revoked" in said)
# what a helper that was killed left behind
stale = os.path.join(shm, "devbox-vault-run.999999.00000000000000bb"); os.mkdir(stale); open(stale + "/example-web", "w").write("old\n")
os.symlink(stale + "/example-web", proj + "/.env")
rc, said, shown = run("example-web", "--file", "--", "sh", "-c", 'cat "$1/.env" > "$0"', seen, proj)
t("what a run whose helper is gone left is cleared away, and the next run goes through", rc == 0 and not os.path.exists(stale) and open(seen).read().startswith("A=one-value-here"))

# names
t("entry names cannot leave the mount", not g["NAME"].match("../sys/x") and not g["NAME"].match("a/b") and g["NAME"].match("example-web.deploy.prd"))
t("key names", g["KEY"].match("__file__") and not g["KEY"].match("-x") and not g["KEY"].match("a b"))
t("the helper's checks ran to their end", True)
PY
)
# (A block that stops half way says nothing more: that it reached its last line is a check of its own.)
check "none of the helper's checks was cut short" 'has "$out" "ran to their end"' "$(printf '%s\n' "$out" | tail -3)"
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

echo "a run and whoever reads its output"
# The run itself again, this time writing to real pipes: what a reader that is slow, or
# that stops reading, does to it. A small driver stands in for what only root may do.
DRV="$SCRATCH/drv"; mkdir -p "$DRV/allow" "$DRV/shm" "$DRV/home/.config/devbox" "$DRV/work"
cat > "$DRV/drv.py" <<'PY'
import json, os, pwd, sys, time, types
d = os.environ["DRV"]; me = pwd.getpwuid(os.getuid())
json.dump({"mount": "secret", "login": me.pw_name, "op": me.pw_name}, open(d + "/helper.json", "w"))
src = open(os.environ["SRC"]).read()
src = src.replace('CONF = "/etc/devbox/vault-helper.json"', 'CONF = %r' % (d + "/helper.json"))
src = src.replace('ALLOW_DIR = "/run/devbox-vault/allow"', 'ALLOW_DIR = %r' % (d + "/allow"))
src = src.replace('SHM = "/dev/shm"', 'SHM = %r' % (d + "/shm"))
assert 'CGROOT = "/sys/fs/cgroup"' in src
src = src.replace('CGROOT = "/sys/fs/cgroup"', 'CGROOT = %r' % (d + "/no-cgroups"))      # as above: these checks are not root
g = {"__name__": "helper"}
exec(compile(src, "devbox-vault", "exec"), g)
g["boot_id"] = lambda: "boot-1"
fake = types.SimpleNamespace(pw_name=me.pw_name, pw_uid=me.pw_uid, pw_gid=me.pw_gid, pw_dir=d + "/home", pw_shell=me.pw_shell)
g["pwd"] = types.SimpleNamespace(getpwnam=lambda n: fake, getpwuid=lambda u: fake)
os.setgroups = lambda *a: None
noted = open(d + "/log", "a")
g["log"] = lambda *a, **k: (noted.write(" ".join(str(x) for x in a) + "\n"), noted.flush())
g["read_entry"] = lambda e: {"A": "one-value-here"}
g["caller_env"] = lambda uid: {"HOME": d + "/home", "PATH": "/usr/local/bin:/usr/bin:/bin"}
if os.environ.get("NO_WATCHER"):
    real_fork, n = os.fork, [0]
    def fork():
        n[0] += 1
        if n[0] == int(os.environ["NO_WATCHER"]):
            raise OSError(35, "no more processes")
        return real_fork()
    os.fork = fork
json.dump({"entry": "e", "keys": None, "expires": time.time() + float(os.environ.get("SECS", "60")), "boot": "boot-1", "made": 0}, open(d + "/allow/e", "w"))
os.chdir(d + "/work")
open(d + "/pid", "w").write(str(os.getpid()))
sys.exit(g["cmd_run"]("me", sys.argv[1:]))
PY
drv() { DRV="$DRV" SRC="$ROOT/deploy/box/devbox-vault" python3 "$DRV/drv.py" "$@"; }
# 3 MB through a reader that takes its time: every byte arrives, and the run says it ended well.
n=$(drv e -- sh -c 'head -c 3000000 /dev/zero' 2>/dev/null | { sleep 2; wc -c; } | tr -d ' ')
check "a reader that is slow gets every byte of the output" '[ "$n" = 3000000 ]' "$n bytes"
n=$(drv e -- sh -c 'head -c 3000000 /dev/zero; exit 7' 2>/dev/null | { sleep 1; cat | wc -c; exit 0; } | tr -d ' '); : > "$DRV/log"
n=$(drv e -- sh -c 'head -c 400000 /dev/zero; printf one-val' 2>/dev/null | { sleep 2; cat; } | tail -c 7)
check "the last bytes, held back in case they begin a value, reach a slow reader too" '[ "$n" = one-val ]' "$n"
n=$(drv e -- sh -c 'head -c 400000 /dev/zero; printf one-value-here' 2>/dev/null | { sleep 1; cat; } | tail -c 14)
check "and a value at the very end is still hidden from it" '[ "$n" != one-value-here ]' "$n"
drv e -- sh -c 'head -c 400000 /dev/zero; exit 7' > "$DRV/out" 2>/dev/null; rc=$?
check "and the command's own exit code comes through" '[ $rc -eq 7 ] && [ "$(wc -c < "$DRV/out" | tr -d " ")" = 400000 ]' "rc=$rc"
# A reader that stops reading and does not go away, with two seconds allowed: the command
# is stopped on time and what it was given is cleared away, though the reader never reads.
rm -f "$DRV/late"; : > "$DRV/log"
( SECS=2 drv e --file=held.env -- sh -c 'head -c 2000000 /dev/zero; sleep 30.417; echo late > "$0"' "$DRV/late" 2>/dev/null | sleep 9 ) &
stalled=$!
sleep 6
check "a reader that stops reading cannot keep the command going past its time" '! pgrep -f "^(sh -c head|head -c 2000000|sleep 30.417)" >/dev/null && [ ! -e "$DRV/late" ] && grep -q "stopped: the allowed time is over" "$DRV/log"' "$(cat "$DRV/log"; pgrep -fl "^(sh -c head|head -c 2000000|sleep 30.417)")"
check "nor keep what the command was given in place" '[ ! -L "$DRV/work/held.env" ] && [ -z "$(ls "$DRV/shm")" ]' "$(ls -la "$DRV/work" "$DRV/shm" 2>&1)"
wait "$stalled" 2>/dev/null
t0=$(date +%s)
drv e --file=gone.env -- sh -c 'while :; do echo line || exit 3; done' 2>/dev/null | head -1 >/dev/null
check "when the reader goes away the command is told, and ends long before its time" '[ $(( $(date +%s) - t0 )) -lt 20 ] && [ ! -L "$DRV/work/gone.env" ] && [ -z "$(ls "$DRV/shm")" ]' "$(( $(date +%s) - t0 ))s"
# The expiry is said to a reader that is behind, after the output it had not taken yet.
n=$(SECS=2 drv e -- sh -c 'head -c 300000 /dev/zero; sleep 30.417' 2>&1 | { sleep 4; cat; } | tail -c 60)
check "a slow reader is still told that the run was stopped" 'has "$n" "stopped -- the allowed time is over"' "$n"
# The watch on the time cannot be set up (its process cannot be made): the command is never let go.
rm -f "$DRV/ran"; : > "$DRV/log"
# (Its process is the third this run makes: placing the file, the command, the watch.)
NO_WATCHER=3 drv e --file=w.env -- sh -c 'echo ran > "$0"' "$DRV/ran" > "$DRV/out" 2>&1; rc=$?
check "when the watch on the time cannot be set up, nothing is run and nothing is left" '[ $rc -ne 0 ] && [ ! -e "$DRV/ran" ] && [ ! -L "$DRV/work/w.env" ] && [ -z "$(ls "$DRV/shm")" ] && grep -q "nothing was run: the watch on the allowed time could not be set up" "$DRV/out"' "rc=$rc $(cat "$DRV/out")"
rm -f "$DRV/ran"
NO_WATCHER=2 drv e --file=w.env -- sh -c 'echo ran > "$0"' "$DRV/ran" > "$DRV/out" 2>&1; rc=$?
check "nor when the command itself cannot be started" '[ $rc -ne 0 ] && [ ! -e "$DRV/ran" ] && [ ! -L "$DRV/work/w.env" ] && [ -z "$(ls "$DRV/shm")" ] && grep -q "the command could not be started" "$DRV/out"' "rc=$rc $(cat "$DRV/out")"
# The helper itself is killed outright: the watch goes on without it, and stops the command on time.
rm -f "$DRV/late"
rm -f "$DRV/pid"
SECS=3 drv e --file=k.env -- sh -c 'sleep 30.417; echo late > "$0"' "$DRV/late" >/dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$DRV/pid" ] && break; sleep 0.2; done
sleep 1; kill -KILL "$(cat "$DRV/pid")" 2>/dev/null       # the helper alone: not its watch, not its command
check "(the command is still there just after its helper was killed)" 'pgrep -f "^sleep 30.417" >/dev/null'
sleep 6
check "a helper that is killed outright leaves the watch behind, which still stops the command on time" '! pgrep -f "^(sh -c sleep 30.417|sleep 30.417)" >/dev/null && [ ! -e "$DRV/late" ]' "$(pgrep -fl "^(sh -c sleep 30.417|sleep 30.417)")"
check "and puts away the file the command was given" '[ ! -L "$DRV/work/k.env" ] && [ -z "$(ls "$DRV/shm")" ]' "$(ls -la "$DRV/work" "$DRV/shm" 2>&1)"
pkill -f "^sleep 30.417" 2>/dev/null
wait 2>/dev/null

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
