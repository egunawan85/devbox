#!/usr/bin/env bash
# Regression suite for devbox-deploy (deploy/box/devbox-deploy) and its install script
# (deploy/lib/deploycmd.sh).
#
# Laptop side only; nothing here contacts a box. The list reader runs on invented lists;
# the run itself (locked users, clean copy, permission slip) is rehearsed on a throwaway
# box (see deploy/README.md).
#
# Run: tests/deploycmd.test.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/tmp"
SCRATCH=$(mktemp -d "$ROOT/tmp/deploycmd-tests.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
PY="$ROOT/deploy/box/devbox-deploy"
L="$SCRATCH/list"
chk() { out=$(python3 -I "$PY" check-list "$L" 2>&1); rc=$?; }
good() { cat > "$L" <<'EOT'
# an invented project
project example-web https://github.com/example/example-web.git
env     example-web dev open
env     example-web prd touch      # production
action  example-web status   read  deploy/status.sh {env}
action  example-web plan     plan  deploy/release.sh {env} {commit}
action  example-web deploy   apply make -C infra release ENV={env} COMMIT={commit} APPLY=1
action  example-web rollback apply deploy/release.sh rollback {env} {release} --apply
EOT
}

echo "the deploy list"
good; chk
check "a full list passes" '[ $rc -eq 0 ]' "$out"
refuse() { # $1 = what, $2 = a line to add, $3 = words expected in the complaint
  good; printf '%s\n' "$2" >> "$L"; chk; want=$3
  check "$1 is refused" '[ $rc -ne 0 ] && has "$out" "$want"' "rc=$rc $out"
}
refuse "an action for an unknown project" 'action other deploy apply x.sh' "no 'project' line"
refuse "a project listed twice" 'project example-web https://github.com/example/b.git' "listed twice"
refuse "a repository url with odd characters" 'project p2 https://github.com/a/b.git;rm' "bad repository url"
refuse "an unknown gate" 'env example-web stg sometimes' "open|touch"
refuse "an unknown level" 'action example-web go maybe x.sh' "read|plan|apply"
refuse "a command with shell characters" 'action example-web go apply sh -c "id;id"' "plain words"
refuse "a command starting outside the project" 'action example-web go apply /bin/sh x' "path inside the project"
refuse "a command climbing out of the project" 'action example-web go apply ../x.sh' "path inside the project"
refuse "an action named like a built-in" 'action example-web revoke apply x.sh' "is taken"
refuse "an unknown kind of line" 'file example-web prd full a/b example-web.x' "unknown line"
printf 'project lonely https://github.com/example/lonely.git\n' > "$L"; chk
check "a project with no env or action is refused" '[ $rc -ne 0 ] && has "$out" "has no env"' "$out"

echo "a kit's own actions"
kitlist() { printf 'project example-kit https://github.com/example/example-kit.git\nenv     example-kit prd touch\n%s\n' "$1" > "$L"; chk; }
kitlist 'kit example-kit linux deploy/kit'
check "a project that names its kit needs no action lines" '[ $rc -eq 0 ]' "$out"
out=$(SRC="$PY" LISTF="$L" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
spec = importlib.util.spec_from_loader("dd", ld); dd = importlib.util.module_from_spec(spec); ld.exec_module(dd)
kit, e1 = dd.parse_list(open(os.environ["LISTF"]).read())
# The same project with every command written out: the kit line is a shorter way to say exactly this.
by_hand = """project example-kit https://github.com/example/example-kit.git
env     example-kit prd touch
action  example-kit releases         read  deploy/kit/release/release.sh list {env}
action  example-kit verify           read  deploy/kit/release/release.sh verify {env}
action  example-kit plan             plan  deploy/kit/release/release.sh deploy {env}
action  example-kit deploy           apply deploy/kit/release/release.sh deploy {env} --confirm
action  example-kit rollback-plan    plan  deploy/kit/release/release.sh rollback {env} {release}
action  example-kit rollback         apply deploy/kit/release/release.sh rollback {env} {release} --confirm
action  example-kit rollback-db-plan plan  deploy/kit/release/release.sh rollback {env} {release} --database-changed
action  example-kit rollback-db      apply deploy/kit/release/release.sh rollback {env} {release} --confirm --database-changed
action  example-kit secrets-plan     plan  deploy/kit/provision.sh {env} kv-push
action  example-kit secrets-push     apply deploy/kit/provision.sh {env} kv-push --confirm
action  example-kit status           plan  deploy/kit/ops.sh status {env}
action  example-kit logs             plan  deploy/kit/ops.sh logs {env} {service}
action  example-kit restart-plan     plan  deploy/kit/ops.sh restart {env} {service}
action  example-kit restart          apply deploy/kit/ops.sh restart {env} {service} --confirm
action  example-kit backup           apply deploy/kit/ops.sh backup {env}
action  example-kit backups          plan  deploy/kit/ops.sh restore {env}
action  example-kit restore-plan      plan  deploy/kit/ops.sh restore {env} {backup}
action  example-kit restore           apply deploy/kit/ops.sh restore {env} {backup} --confirm
action  example-kit restore-undo-plan plan  deploy/kit/ops.sh restore {env} --undo
action  example-kit restore-undo      apply deploy/kit/ops.sh restore {env} --undo --confirm
action  example-kit restore-forget-plan plan  deploy/kit/ops.sh restore {env} --forget
action  example-kit restore-forget      apply deploy/kit/ops.sh restore {env} --forget --confirm
action  example-kit restore-drill     apply deploy/kit/backups/restore-drill.sh vault:{env} {image} release/restore-check.sql
action  example-kit harden-plan       plan  deploy/kit/provision.sh {env} harden
action  example-kit harden            apply deploy/kit/provision.sh {env} harden --confirm
unkept  example-kit logs
deploys example-kit deploy
strict  example-kit restore,restore-drill
"""
hand, e2 = dd.parse_list(by_hand)
assert not e1 and not e2, (e1, e2)
a, b = kit["example-kit"], hand["example-kit"]
same = a["actions"] == b["actions"] and all(sorted(a[k]) == sorted(b[k]) for k in ("unkept", "deploys", "strict"))
print("SAME" if same else "DIFFERENT %r" % (sorted(set(a["actions"]) ^ set(b["actions"])) or [k for k in a["actions"] if a["actions"][k] != b["actions"].get(k)] or [(k, sorted(a[k]), sorted(b[k])) for k in ("unkept", "deploys", "strict")],))
# Nothing of a kit sets a server up from nothing, changes what stands in front of it, or
# restores without a last backup: those are not offered. Of provision.sh, two steps only.
words = " ".join(" ".join(w) for fam in dd.KITS.values() for _, _, w in [(n, l, x.split()) for n, l, x in fam])
steps = sorted(set(w.split()[2] for fam in dd.KITS.values() for _, _, w in fam if w.split()[0].endswith("/provision.sh")))
print("NARROW" if steps == ["harden", "kv-push"] and not any(x in words for x in ("tunnel", "provision-and-bootstrap", "uptime", "gate", "zone-settings", "backup-store", "files-store", "{step}", "--without-backup", "--take-over")) else "WIDE %r" % steps)
# A restore is offered with its way back, and never what takes the way back away.
lin = dict((n, (l, w.split())) for n, l, w in dd.KITS["linux"])
print("RESTORE ok" if lin["restore"] == ("apply", ["{kit}/ops.sh", "restore", "{env}", "{backup}", "--confirm"])
      and lin["restore-plan"] == ("plan", ["{kit}/ops.sh", "restore", "{env}", "{backup}"])
      and lin["restore-undo"] == ("apply", ["{kit}/ops.sh", "restore", "{env}", "--undo", "--confirm"])
      and lin["restore-undo-plan"] == ("plan", ["{kit}/ops.sh", "restore", "{env}", "--undo"])
      and lin["restore-forget"] == ("apply", ["{kit}/ops.sh", "restore", "{env}", "--forget", "--confirm"])
      and lin["restore-drill"][0] == "apply" and "restore-drill" in kit["example-kit"]["strict"] and dd.KIT_NEEDS_LIST["linux"] == ("restore-drill",)
      and "restore" in kit["example-kit"]["strict"] and "restore-undo" not in kit["example-kit"]["strict"] else "RESTORE wrong")
# Every command of a kit that changes something says so to its script, and is an apply here.
bad = [n for fam in dd.KITS.values() for n, lvl, w in fam if (("--confirm" in w or "--apply" in w or "--clear-lock" in w) != (lvl == "apply")) and n not in ("backup", "restore-drill")]
print("LEVELS ok" if not bad else "LEVELS wrong: %s" % bad)
win, e3 = dd.parse_list("project w https://github.com/example/w.git\nenv w prd touch\nkit w windows deploy/kit\n")
K = "deploy/kit/release/deploy.sh"
want = {
    "releases":      ("read",  [K, "list", "{env}"]),
    "verify":        ("plan",  [K, "verify", "{env}"]),
    "plan":          ("plan",  [K, "deploy", "{env}", "{commit}"]),
    "deploy":        ("apply", [K, "deploy", "{env}", "{commit}", "--apply"]),
    "rollback-plan": ("plan",  [K, "rollback", "{env}", "{release}"]),
    "rollback":      ("apply", [K, "rollback", "{env}", "{release}", "--apply"]),
    "clear-lock":    ("apply", [K, "database-record", "{env}", "--clear-lock"]),
}
got = dict((k, (v[0], list(v[1]))) for k, v in win["w"]["actions"].items()) if not e3 else {}
print("WINDOWS ok" if got == want and not win["w"]["unkept"] else "WINDOWS wrong %r %r" % (e3, sorted(set(got) ^ set(want)) or [k for k in want if got.get(k) != want[k]]))
# clear-lock is the one command of the kit that takes the lock over and changes nothing
# else: it names no commit (a deploy without --apply ends before the lock is taken).
print("CLEARLOCK ok" if "{commit}" not in want["clear-lock"][1] and "--apply" not in got.get("clear-lock", (0, ["--apply"]))[1] else "CLEARLOCK wrong")
PYT
)
check "a kit line stands for exactly the lines it replaces, with the log's output not kept" 'has "$out" "SAME"' "$out"
check "a kit offers nothing that sets a server up from nothing or changes what stands in front of it; of its set-up script, hardening and the secrets only" 'has "$out" "NARROW"' "$out"
check "the linux kit puts a backup in place of the database by name, with its plan and its way back; the slip for it names the backup" 'has "$out" "RESTORE ok"' "$out"
check "a kit's command that changes something is an apply here" 'has "$out" "LEVELS ok"' "$out"
check "the windows kit brings exactly its release commands, each as the kit's own script takes it" 'has "$out" "WINDOWS ok"' "$out"
check "its clear-lock takes the lock over by the one command that changes nothing else" 'has "$out" "CLEARLOCK ok"' "$out"
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "what a slip can name follows from the kit" 'has "$s" "example-kit prd look status;" && has "$s" "example-kit prd action restart;" && has "$s" "example-kit prd covered releases read;" && has "$s" "example-kit prd action rollback-db;"' "$s"
kitlist 'kit example-kit linux deploy/kit without=backup,restart,restart-plan'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "without= leaves some of the kit's actions out" '[ $rc -eq 0 ] && ! has "$s" " backup;" && ! has "$s" " restart;" && has "$s" "look status;"' "$out $s"
kitrefuse() { kitlist "$2"; want=$3; check "$1 is refused" '[ $rc -ne 0 ] && has "$out" "$want"' "rc=$rc $out"; }
kitrefuse "a kit of a family it does not know" 'kit example-kit solaris deploy/kit' "needs: kit <project> linux|windows"
kitrefuse "a kit folder that climbs out of the project" 'kit example-kit linux ../kit' "needs: kit"
kitrefuse "a kit folder with a word after it that is not without=" 'kit example-kit linux deploy/kit everything' "needs: kit"
kitrefuse "a kit named twice" 'kit example-kit linux deploy/kit
kit example-kit linux infra/kit' "names a kit twice"
kitrefuse "without= naming something the kit does not bring" 'kit example-kit linux deploy/kit without=tunnel' "without= names actions of the linux kit"
kitrefuse "an action of the project's under a name the kit brings" 'kit example-kit linux deploy/kit
action example-kit deploy apply own/deploy.sh {env}' "the project's kit brings one of that name"
kitrefuse "a kit that brings a name the project listed first" 'action example-kit status read own/status.sh {env}
kit example-kit linux deploy/kit' "the kit brings an action the project lists already: status"
kitlist 'kit example-kit linux deploy/kit without=status
action example-kit status read own/status.sh {env}
action example-kit live plan own/live.sh {env} {what}'
check "a project adds its own beside the kit's, and takes one of the kit's place by leaving it out" '[ $rc -eq 0 ]' "$out"
good

echo "what a caller may pass"
out=$(SRC="$PY" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os, re
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("dd", ld)); ld.exec_module(m)
def t(name, cond): print(("ok   " if cond else "FAIL ") + name)
P, errs = m.parse_list("project p https://github.com/e/p.git release\nenv p prd touch\naction p deploy apply make release ENV={env} COMMIT={commit} APPLY=1\n")
t("the branch can be named", not errs and P["p"]["branch"] == "release")
t("places for values are found in order", m.places(P["p"]["actions"]["deploy"][1]) == ["env", "commit"])
t("a commit id is an acceptable value", bool(m.VALUE.match("1a2b3c4d5e6f")))
t("a name with an underscore, or an address, is", bool(m.VALUE.match("RM_Bahari")) and bool(m.VALUE.match("first_last+tag@example.com")))
t("a name of several words is one value", bool(m.VALUE.match("Example Capital")) and bool(m.VALUE.match("Example, Inc.")) and bool(m.VALUE.match("a b c")))
t("but no word of it can be taken for an option, and it has no double or outer space", not any(m.VALUE.match(x) for x in ("Example --force", "a -b", "a  b", " a", "a ", "a\tb", "a\nb", "a ;b", "a b" * 50)))
t("a flag is not", not m.VALUE.match("--skip-backup") and not m.VALUE.match("_x") and not m.VALUE.match("a#1") and not m.VALUE.match("a$(id)"))
t("a value with a quote or a piece of shell is not", not any(m.VALUE.match("a" + chr(c) + "b") for c in (39, 34, 59, 124, 38, 36, 96, 62, 60, 40, 41, 42, 92, 35, 123, 125, 63, 33, 126)))
t("a read run gets only the base login", [os.path.basename(d) for d in ["base"]] == ["base"] and m.cred_dirs("no-such", "prd", "read") == [])
us = {m.run_user(*x) for x in (("p", "prd", "gated"), ("p", "prd", "open"), ("p", "dev", "open"), ("q", "prd", "gated"))}
t("each project, env and kind of run has its own user", len(us) == 4 and all(re.match(r"opd-[0-9a-f]{12}$", u) for u in us))
t("a touch env with plan or apply actions gets a user for slip-covered runs", [r[1:] for r in m.list_users(P)] == [("p", "prd", "gated")])
t("the token is given to the repository's own host alone", 'credential "https://github.com"' in m.gitconfig_for("https://github.com/e/p.git") and m.gitconfig_for("git@github.com:e/p.git") is None)
R = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm"
base = "project p https://github.com/e/p.git\nenv p dev open\naction p s read x\n"
P2, e2 = m.parse_list(base + "azure p dev read Virtual_Machine_Contributor " + R + "\n")
t("an azure line gives a role on one resource", not e2 and P2["p"]["azure"] == [("dev", "base", "Virtual Machine Contributor", R)])
t("a right on a whole subscription or resource group is refused", all(m.parse_list(base + "azure p dev read Owner " + x + "\n")[1] for x in (R.split("/resourceGroups")[0], R.split("/providers")[0])))
t("so is one for an env that is not listed", bool(m.parse_list(base + "azure p prd read Reader " + R + "\n")[1]))
gb = "project p git@github.com:e/p.git\nenv p dev open\naction p s read x\n"
P3, e3 = m.parse_list(gb + "github p dev read write\nsettings p dev read deploy/config/.env.x secrets/p/x.env\n")
t("github and settings lines are read", not e3 and P3["p"]["github"] == [("dev", "base", "write")] and P3["p"]["settings"] == [("dev", "base", "deploy/config/.env.x", "secrets/p/x.env")])
P4, e4 = m.parse_list(gb + "github p dev base write\nsettings p dev change a/b secrets/p/y\nazure p dev full Reader " + R + "\n")
t("the logins are named base and change, and their earlier names still read", not e4 and P4["p"]["github"] == [("dev", "base", "write")] and P4["p"]["settings"] == [("dev", "change", "a/b", "secrets/p/y")] and P4["p"]["azure"] == [("dev", "change", "Reader", R)])
t("any other name for a login is refused", bool(m.parse_list(gb + "github p dev all write\n")[1]))
t("a github key needs the repository written for ssh", bool(m.parse_list(base + "github p dev read write\n")[1]))
t("a settings path may not climb out", bool(m.parse_list(gb + "settings p dev read ../x secrets/x\n")[1]) and bool(m.parse_list(gb + "settings p dev read .git/config secrets/x\n")[1]))
t("a settings line may keep named settings alone", m.parse_list(gb + "settings p dev base a/b secrets/p/y keep=ENV,VAULT_1\n")[0]["p"]["settings"] == [("dev", "base", "a/b", "secrets/p/y", "ENV,VAULT_1")])
t("keep= needs names, each once, and nothing else is taken for it", all(bool(m.parse_list(gb + "settings p dev base a/b secrets/p/y " + w + "\n")[1]) for w in ("keep=", "keep=A,A", "keep=1X", "keep=A,", "keep=A-B", "only=A", "keep=A extra", "keep=../x")))
import tempfile
d = tempfile.mkdtemp(); f = os.path.join(d, "e")
m.write_envfile(f, {"A": 'x"y\\z', "GH": "$TOKEN"})
s = open(f).read()
t("the environment file is private and quoted", oct(os.stat(f).st_mode & 0o777) == "0o600" and 'A="x\\"y\\\\z"' in s and 'GH="$TOKEN"' in s)
# the run's home is handed over deepest first, the home itself last
h = os.path.join(d, "home"); os.makedirs(os.path.join(h, ".ssh")); open(os.path.join(h, ".ssh", "k"), "w").close()
order = []
real = os.lchown; os.lchown = lambda n, u, g: order.append(n)
class PW: pw_uid = 1; pw_gid = 1
m.give_tree(h, PW); os.lchown = real
t("the run's home is handed over last, after everything in it", order[-1] == h and order.index(os.path.join(h, ".ssh", "k")) < order.index(os.path.join(h, ".ssh")) < order.index(h))
# files of secrets from the vault: for named plan and apply actions only
vb = base + "action p plan plan x\naction p push apply x --confirm\n"
P3, e3 = m.parse_list(vb + "vaultfile p dev plan,push deploy/secrets/dev/.env p.deploy.secrets.dev\n")
t("a vaultfile line gives a vault entry to the actions it names", not e3 and [r[:4] for r in P3["p"]["vaultfiles"]] == [("dev", "plan", "deploy/secrets/dev/.env", "p.deploy.secrets.dev"), ("dev", "push", "deploy/secrets/dev/.env", "p.deploy.secrets.dev")])
t("never to a read action, nor to one that is not listed", all(m.parse_list(vb + "vaultfile p dev %s a/b p.x\n" % x)[1] for x in ("s", "nosuch")))
t("its path stays inside the copy", all(m.parse_list(vb + "vaultfile p dev plan %s p.x\n" % x)[1] for x in ("../x", "/etc/x", ".git/config")))
T1, T2 = "2026-12-30T10:00:00.5Z", "2026-12-30T10:00:01.123456789Z"
store = {"p.a": ({"__file__": "aGVsbG8K"}, T1), "p.b": ({"K": "v-secret-1"}, T1), "p.b.__raw__": ({"__file__": "Sz12ICMgYQo="}, T2),
         "p.c": ({"K": "v"}, T1), "p.d": ({"__file__": "@@"}, T1), "p.e": ({"K": "new"}, T2), "p.e.__raw__": ({"__file__": "Sz12ICMgYQo="}, T1),
         "p.f": ({"__file__": "bmV3Cg=="}, T2), "p.f.__raw__": ({"__file__": "b2xkCg=="}, T1)}
m.vault_entry = lambda mount, entry: store.get(entry, (None, None))
def raises(entry):
    try: m.vault_file("secret", entry)
    except RuntimeError as e: return str(e)
t("a stored file comes back to the byte", m.vault_file("secret", "p.a")[0] == b"hello\n")
fb = m.vault_file("secret", "p.b")
t("a .env comes back as the file the operator wrote, not as its values", fb[0] == b"K=v # a\n" and "v-secret-1" in fb[1])
t("one stored only as values is refused, with what to do", "devbox vault refresh" in raises("p.c") and "separate values" in raises("p.c"))
t("so is one the vault does not have, and a damaged one", "has no entry" in raises("p.zz") and "damaged" in raises("p.d"))
t("a file kept beside values that are newer than it is refused", "older than its values" in raises("p.e"))
t("an entry that is a file itself is not passed over for an old one beside it", m.vault_file("secret", "p.f")[0] == b"new\n")
store["p.g"] = ({"B": "two words", "A": "1", "N": 5}, T1)
fg = m.vault_file("secret", "p.g", True)
t("asked for as values, a .env is its names and values and nothing else", fg[0] == b"B=two words\nA=1\nN=5\n" and fg[1] == ["two words"])
store["p.h"] = ({"K": '"-----BEGIN KEY-----'}, T1); store["p.i"] = ({}, T1)
def vraises(entry):
    try: m.vault_file("secret", entry, True)
    except RuntimeError as e: return str(e)
t("a value cut at its first line, and an empty entry, are refused", "opens a quote" in vraises("p.h") and "is empty" in vraises("p.i"))
h = m.hidden_of(['"hunter2-secret" # prod', 'API_TOKEN=tok-12345678', '  "client_secret": "s3cr3t-value-9",', "short"])
t("what is hidden is a value as a command would hold it: no quotes, no comment after it, no name before it", all(x in h for x in ("hunter2-secret", "tok-12345678", "s3cr3t-value-9")) and "short" not in h)
try:
    m.vault_file("secret", "p.a", True); wf = ""
except RuntimeError as e:
    wf = str(e)
t("a whole file has no values to give", "whole file" in wf)
P4, e4 = m.parse_list(vb + "vaultfile p dev plan a/.env p.x values\n")
t("a vaultfile line may end in values, and in nothing else", not e4 and P4["p"]["vaultfiles"][0][5] is True and m.parse_list(vb + "vaultfile p dev plan a/.env p.x raw\n")[1])
t("times are compared as times, not as text", m._when("2026-12-30T10:00:00.5Z") > m._when("2026-12-30T10:00:00.123456789Z"))
tb = "project p git@github.com:e/p.git\nenv p prd touch\naction p s read x\n"
RK = "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv"
t("the role that sets secrets does not go on base in a touch env", m.parse_list(tb + "azure p prd base Devbox_Secrets_Push " + RK + "\n")[1] and not m.parse_list(tb + "azure p prd change Devbox_Secrets_Push " + RK + "\n")[1])
t("a path has no empty or dot parts", all(m.parse_list(vb + "vaultfile p dev plan %s p.x\n" % x)[1] for x in ("./a", "a//b", "a/./b")))
mk = m.Masker([b"hunter2-secret"]); got = mk.feed(b"x hunter2-") + mk.feed(b"secret y") + mk.flush()
t("a value split over two reads of the output is still hidden", got == b"x *** y")
mk = m.Masker([b"abcdefgh", b"abcdefghSECRETSUFFIX"]); got = mk.feed(b"1 abcdefghSECR") + mk.feed(b"ETSUFFIX 2") + mk.flush()
t("a value that begins a longer one does not give the longer one's end away", got == b"1 *** 2")
mk = m.Masker([b"abcdefgh", b"abcdefghSECRETSUFFIX"]); got = mk.feed(b"1 abcdefgh") + mk.feed(b" 2") + mk.flush()
t("and is still hidden when the longer one does not come", got == b"1 *** 2")
mk = m.Masker([b"12345678XY", b"XYabcdefgh"]); got = mk.feed(b"<12345678XYabcdefgh>") + mk.flush()
t("two values that overlap are hidden as one", got == b"<***>")
mk = m.Masker([b"hunter2-secret"]); got = b"".join(mk.feed(bytes([c])) for c in b"a hunter2-secret b hunter2-secre c") + mk.flush()
t("a byte at a time", got == b"a *** b hunter2-secre c")
# a slip is taken for an apply, and put back only when that is safe
import json, time
m.RUN = os.path.join(d, "run"); m.ALLOW_DIR = os.path.join(d, "allow"); os.makedirs(os.path.join(m.RUN, "lock")); os.makedirs(m.ALLOW_DIR)
m.boot_id = lambda: "b"
C1, C2 = "a" * 40, "b" * 40
def slip(expires=None, starts=1, uses=0, name="s1", **what):
    path = os.path.join(m.ALLOW_DIR, name)
    a = {"project": "p", "env": "prd", "expires": expires or time.time() + 600, "boot": "b", "made": 0, "starts": starts, "uses": uses, "tip": C1}
    a.update(what or {"commit": C1})
    json.dump(a, open(path, "w")); a["path"] = path
    return a
a = slip(); st = m.slip_take(a)
t("a slip taken for an apply is out of the folder", not os.path.exists(a["path"]))
t("it is put back after a quick failure, with the start counted", m.slip_back(a, st, time.time()) and json.load(open(a["path"]))["starts"] == 1)
a = slip(); st = m.slip_take(a); open(m.revoke_mark("p", "prd"), "w").close()
t("not if it was revoked meanwhile", not m.slip_back(a, st, time.time() - 5) and not os.path.exists(a["path"]))
os.unlink(m.revoke_mark("p", "prd"))
a = slip(starts=m.MAX_STARTS); st = m.slip_take(a)
t("nor when its starts are used", not m.slip_back(a, st, time.time()))
a = slip(expires=time.time() + 600); st = m.slip_take(a); a["expires"] = time.time() - 1
t("nor when it has run out", not m.slip_back(a, st, time.time()))
a = slip(); st = m.slip_take(a); os.symlink(os.path.join(d, "elsewhere"), os.path.join(m.ALLOW_DIR, ".s1"))
t("a link left where it is written is not followed", m.slip_back(a, st, time.time()) and not os.path.exists(os.path.join(d, "elsewhere")))
a = slip(uses=1); st = m.slip_take(a)
t("a slip for a commit goes back after one apply", m.slip_back(a, st, time.time()))
a = slip(uses=m.MAX_USES); st = m.slip_take(a)
t("and not after its last", not m.slip_back(a, st, time.time()))
a = slip(uses=1, action="rollback"); st = m.slip_take(a)
t("a slip for an action covers one apply", not m.slip_back(a, st, time.time()))
# which slip covers which run
m.boot_id = lambda: "b"
for n in os.listdir(m.ALLOW_DIR): os.unlink(os.path.join(m.ALLOW_DIR, n))
slip(starts=0, name="c"); slip(starts=0, name="r", action="rollback")
f = lambda *a: [x.get("commit") or x.get("action") for x in m.slips_for("p", "prd", *a)]
t("an action that takes a commit goes by a slip for a commit", f("deploy", "apply", True) == [C1])
t("for that commit and no other", f("deploy", "apply", True, C1) == [C1] and f("deploy", "apply", True, C2) == [] and f("plan", "plan", True, C2) == [])
t("an apply that takes no commit needs a slip that names it", f("rollback", "apply", False) == ["rollback"] and f("clear-lock", "apply", False) == [])
t("a plan that takes no commit goes by either", sorted(f("verify", "plan", False)) == sorted([C1, "rollback"]))
t("another env's slip covers nothing", m.slips_for("p", "dev", "deploy", "apply", True) == [])
VF = {"secrets-plan": {("a", "e", False)}, "secrets-push": {("a", "e", False), ("b", "f", False)}, "other-push": {("z", "y", False)}, "big-plan": {("a", "e", False), ("q", "r", False)}}
slip(starts=0, name="sp", action="secrets-push")
g = lambda *a: [x.get("commit") or x.get("action") for x in m.slips_for("p", "prd", *a, vf=VF)]
t("an action given files of secrets goes only by a slip that names one of them", g("secrets-push", "apply", False) == ["secrets-push"] and g("secrets-plan", "plan", False) == ["secrets-push"])
t("not another apply that is given files, nor a plan given a file the named apply is not", g("other-push", "apply", False) == [] and g("big-plan", "plan", False) == [])
os.unlink(os.path.join(m.ALLOW_DIR, "sp"))
t("never by a slip for a commit or for another action", g("secrets-plan", "plan", False) == [] and g("secrets-push", "apply", False) == [])
P5, e5 = m.parse_list(vb + "vaultfile p dev plan,push a/.env p.x\n")
t("the refusal names the action that was asked for", m.slip_hint(P5["p"], "dev", "push", "apply", False) == " push" and m.slip_hint(P5["p"], "dev", "plan", "plan", False) == " plan")
t("an action that takes a commit is given no files of secrets", m.parse_list(vb + "action p dep apply x {commit}\nvaultfile p dev dep a/.env p.x\n")[1])
t("the role that sets secrets is known whatever its capitals", m.parse_list(tb + "azure p prd base devbox_secrets_PUSH " + RK + "\n")[1] and m.parse_list(tb + "azure p prd change devbox_secrets_push " + RK + "\n")[0]["p"]["azure"][0][2] == "Devbox Secrets Push")
for n in os.listdir(m.ALLOW_DIR): os.unlink(os.path.join(m.ALLOW_DIR, n))
a = slip(uses=1, name="held"); st = m.slip_take(a); a["made"] = 5; nb = slip(starts=0, name="newer"); 
json.dump(dict({k: v for k, v in nb.items() if k != "path"}, made=9), open(nb["path"], "w"))
t("a slip is not put back when a newer one of its kind was made meanwhile", not m.slip_back(a, st, time.time()))
json.dump({"project": "p", "env": "prd", "expires": time.time() + 600, "boot": "b", "made": 0, "starts": 0, "uses": 0, "tip": C1}, open(os.path.join(m.ALLOW_DIR, "old"), "w"))
json.dump({"project": "p", "env": "prd", "expires": time.time() + 600, "boot": "b", "made": 0, "starts": 0, "uses": 0, "commit": C1}, open(os.path.join(m.ALLOW_DIR, "old2"), "w"))
m.slips()
t("a slip that names neither a commit nor an action is thrown away", not os.path.exists(os.path.join(m.ALLOW_DIR, "old")))
t("and one that does not say where the branch was", not os.path.exists(os.path.join(m.ALLOW_DIR, "old2")))
src = open(os.environ["SRC"]).read()
t("every run takes a new copy of the project", 'rm -rf "$D"\ngit clone' in src)
t("signals a terminal can send do not end the command half way", all(x in src for x in ("SIGHUP", "SIGQUIT", "SIGTSTP", "RLIMIT_FSIZE")))
PYT
)
while IFS= read -r line; do
  case "$line" in "ok   "*) ok "${line#ok   }" ;; "FAIL "*) bad "${line#FAIL }" ;; *) bad "unexpected output" "$line" ;; esac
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
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"; . "$SCRIPT_DIR/lib/deploycmd.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; . "$SCRIPT_DIR/os/linux.sh"; "$@"' _ "$@" 2>&1
}

echo "the script sent to the box"
s=$(render admin_root_body)
check "without a deploy list, devbox-deploy is not installed" '! has "$s" "deploy: installed the script"' "$(printf '%s' "$s" | tail -3)"
good; cp "$L" "$DH/deploy.list"
s=$(render deploycmd_box_script); rc=$?
check "with one, it builds" '[ $rc -eq 0 ]' "$s"
check "it is valid bash" 'printf "%s\n" "$s" | bash -n'
check "it carries the list" 'has "$s" "action  example-web deploy   apply make -C infra release"'
rule=$(printf '%s\n' "$s" | grep -F 'NOPASSWD' | grep -F 'printf')
check "the sudo rule names the script, under its two names, and nothing else" '[ "$rule" = "t=\$(mktemp); printf '"'"'%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-deploy\\n%s ALL=(root) NOPASSWD: /usr/local/sbin/devbox-ops\\n'"'"' \"\$LOGIN\" \"\$LOGIN\" > \"\$t\"" ]' "$rule"
check "and no other line of the script writes a sudo rule for the login user" '[ "$(printf "%s\n" "$s" | grep -c "NOPASSWD")" = 1 ]' "$(printf '%s\n' "$s" | grep "NOPASSWD")"
check "devbox-ops is installed as a link to the one script, in both folders" 'has "$s" "for l in /usr/local/sbin/devbox-ops /usr/local/bin/devbox-ops; do" && has "$s" "ln -s /usr/local/sbin/devbox-deploy \"\$l\"" && has "$s" "devbox-ops is that same script"'
check "it makes a locked user for each project and env, whose home is root's" 'has "$s" "opd-" && has "$s" "passwd -l" && has "$s" "install -d -o root -g root -m 0711 \"\$d\" \"\$d/run\""'
check "logins are kept for root alone" 'has "$s" "install -d -o root -g root -m 0700 /etc/devbox/deploy/cred"'
s=$(render admin_root_body)
check "the root part of configure now includes it" 'has "$s" "deploy: installed the script" && has "$s" "deploy-allow)"'
printf 'action nope deploy apply x.sh\n' >> "$DH/deploy.list"
s=$(render deploycmd_box_script); rc=$?
check "a bad list stops the build" '[ $rc -ne 0 ] && has "$s" "invalid deploy list"' "rc=$rc"

echo "the operator's commands"
good; cp "$L" "$DH/deploy.list"
s=$(render cmd_deploy); rc=$?
check "no arguments prints the usage" '[ $rc -ne 0 ] && has "$s" "allow <project> <env> [commit | action] [time]"' "$s"
s=$(render deploy_allow example-web prd 9h); rc=$?
check "a slip longer than 8 hours is refused" '[ $rc -ne 0 ] && has "$s" "between 1 second and 8 hours"' "$s"
s=$(render deploy_allow 'example;web' prd); rc=$?
check "an odd project name is refused" '[ $rc -ne 0 ]' "$s"
s=$(render deploy_allow example-web prd abcdef1 rollback); rc=$?
check "a commit and an action together are refused" '[ $rc -ne 0 ] && has "$s" "one commit or one action"' "$s"
FB=$(mktemp -d); printf '#!/bin/sh\nexit 1\n' > "$FB/gh"; cp "$FB/gh" "$FB/git"; chmod +x "$FB/gh" "$FB/git"
s=$(PATH="$FB:$PATH" render deploy_allow example-web prd); rc=$?
check "no slip is asked for when the newest commit cannot be found" '[ $rc -ne 0 ] && has "$s" "could not find the newest commit" && ! has "$s" "Request, for box"' "$s"
printf '#!/bin/sh\necho "1111111111222222222233333333334444444444 Fix the example"\n' > "$FB/gh"
s=$(PATH="$FB:$PATH" render deploy_commit https://github.com/example/example-web.git main)
check "the newest commit comes from GitHub, with its first line" '[ "$s" = "1111111111222222222233333333334444444444 Fix the example" ]' "$s"
printf '#!/bin/sh\nprintf "1111111111222222222233333333334444444444 Fix\\033[1A\\rthe example\\n"\n' > "$FB/gh"
s=$(PATH="$FB:$PATH" render deploy_commit https://github.com/example/example-web.git main)
check "control characters in a first line are not shown" '[ "$s" = "1111111111222222222233333333334444444444 Fix[1Athe example" ]' "$s"
s=$(PATH="$FB:$PATH" render deploy_commit https://github.com/example/example-web.git main abcdef1); rc=$?
check "an answer that is not the commit asked for is refused" '[ $rc -ne 0 ] && [ -z "$s" ]' "$s"
s=$(PATH="$FB:$PATH" render deploy_commit https://github.com/example/example-web.git main 1111111)
check "a short id is answered with the full one" 'has "$s" "1111111111222222222233333333334444444444"' "$s"
printf '#!/bin/sh\necho "<html>not an id</html>"\n' > "$FB/gh"
s=$(PATH="$FB:$PATH" render deploy_commit https://github.com/example/example-web.git main abcdef1); rc=$?
check "a short id that cannot be looked up is refused" '[ $rc -ne 0 ] && [ -z "$s" ]' "$s"
# What a slip can name is said before GitHub is asked and before the touch, with the line
# to type. The stand-in gh notes every call, so "GitHub was not asked" is a fact here.
printf '#!/bin/sh\necho called >> "%s/ghcalls"\necho "1111111111222222222233333333334444444444 Fix the example"\n' "$FB" > "$FB/gh"
# (What is let through goes on to look for the box: ssh and doctl are stand-ins that fail, so
# nothing here leaves this machine whatever the shell that runs the suite has set.)
printf '#!/bin/sh\nexit 1\n' > "$FB/ssh"; cp "$FB/ssh" "$FB/doctl"; chmod +x "$FB/ssh" "$FB/doctl"
refused() { rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow "$@"); rc=$?; }
early='[ $rc -ne 0 ] && [ ! -e "$FB/ghcalls" ] && has "$s" "Nothing was asked of you"'
refused example-web prd status
check "a slip for an action that only reads is refused early: it needs none" "$early"' && has "$s" "needs no slip" && has "$s" "deploy example-web prd status"' "$s"
refused example-web prd deploy
check "a slip naming an action that takes a commit: the slip names the commit" "$early"' && has "$s" "takes a commit" && has "$s" " deploy allow example-web prd" && ! has "$s" "<rollback>"' "$s"
refused example-web prd nosuch
check "an action the list does not have: both ways to ask are given" "$early"' && has "$s" "is not an action" && has "$s" "deploy allow example-web prd   (the newest commit" && has "$s" "deploy allow example-web prd <rollback>"' "$s"
rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow example-web prd rollback); rc=$?
check "an action a slip can name is let through to GitHub" '[ -e "$FB/ghcalls" ] && ! has "$s" "Nothing was asked of you"' "$s"
rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow example-web prd); rc=$?
check "and so is a slip for the newest commit" '[ -e "$FB/ghcalls" ] && ! has "$s" "Nothing was asked of you"' "$s"
cat > "$DH/deploy.list" <<'EOT'
project example-kit https://github.com/example/example-kit.git
env     example-kit prd touch
action  example-kit status        read  kit/release.sh list {env}
action  example-kit plan          plan  kit/release.sh deploy {env}
action  example-kit deploy        apply kit/release.sh deploy {env} --confirm
action  example-kit rollback      apply kit/release.sh rollback {env} {release} --confirm
action  example-kit secrets-plan  plan  kit/push.sh {env}
action  example-kit db.push       apply kit/db.sh {env} --confirm
action  example-kit db-push       plan  kit/db.sh {env}
vaultfile example-kit prd secrets-plan kit/secrets/.env.prd example-kit.secrets.prd
EOT
refused example-kit prd
check "a slip with no action, where none takes a commit, names the actions" "$early"' && has "$s" "a slip names the action" && has "$s" "deploy allow example-kit prd <db.push | deploy | rollback | secrets-plan>" && has "$s" "to look and change nothing, _ deploy allow example-kit prd <db-push | plan>" && ! has "$s" "newest commit"' "$s"
# What is asked of the box, and what the operator is told before the touch. The host and
# the touch are stand-ins here: the second prints what would be sent.
asks() { rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render eval 'vaulthelper_host() { echo 192.0.2.9; }; vault_admin() { shift; echo "SENT $*"; }; deploy_allow '"$*"); rc=$?; }
asks example-kit prd plan
check "a slip that names a plan is asked for as one to look" '[ $rc -eq 0 ] && has "$s" "SENT deploy-allow example-kit prd 7200 look=plan tip=1111111111222222222233333333334444444444"' "$s"
check "the operator is told it is to look, and which plans that opens" 'has "$s" "LOOK at" && has "$s" "db-push, plan" && ! has "$s" "once if it changes things" && ! has "$s" "does not count" && ! has "$s" "it also covers" && has "$s" "permission to look" && has "$s" "change logins" && has "$s" "reads what they print"' "$s"
asks example-kit prd deploy
check "a slip that names an apply is asked for as that action, and not called a look" '[ $rc -eq 0 ] && has "$s" "SENT deploy-allow example-kit prd 7200 action=deploy tip=" && ! has "$s" "LOOK at" && has "$s" "once if it changes things" && has "$s" "for '"'"'deploy'"'"' on"' "$s"
asks example-kit prd secrets-plan 30m
check "a plan that is given files of secrets is asked for by name, with its time, and not called a look" '[ $rc -eq 0 ] && has "$s" "SENT deploy-allow example-kit prd 1800 action=secrets-plan tip=" && ! has "$s" "LOOK at" && has "$s" "handed them"' "$s"
refused example-kit stg deploy
check "a slip for an env the list does not have" '[ $rc -ne 0 ] && [ ! -e "$FB/ghcalls" ] && has "$s" "has no '"'"'stg'"'"'"' "$s"
refused example-kit prd dbxpush
check "a name is compared as it is written: a dot is a dot" "$early"' && has "$s" "is not an action"' "$s"
rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow example-kit prd db.push); rc=$?
check "and a name with a dot that a slip can name is let through, whatever is named like it" '[ -e "$FB/ghcalls" ] && ! has "$s" "Nothing was asked of you"' "$s"
refused example-kit prd roll
check "a name that only begins another's is not that action" "$early"' && has "$s" "is not an action"' "$s"
cat >> "$DH/deploy.list" <<'EOT'
action  example-kit show          read  kit/show.sh {env} {commit}
action  example-kit deadbeef      apply kit/beef.sh {env} --confirm
EOT
refused example-kit prd show
check "an action that only reads needs no slip, though it takes a commit" "$early"' && has "$s" "needs no slip"' "$s"
refused example-kit prd
check "and it does not make a slip for a commit possible" "$early"' && has "$s" "a slip names the action" && ! has "$s" "newest commit"' "$s"
check "an action named like a commit is offered as action=<name>" 'has "$s" "action=deadbeef"' "$s"
rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow example-kit prd action=deadbeef); rc=$?
check "and asked for that way it is let through" '[ -e "$FB/ghcalls" ] && ! has "$s" "Nothing was asked of you"' "$s"
rm -f "$FB/ghcalls"; s=$(PATH="$FB:$PATH" render deploy_allow example-kit prd deploy 08m); rc=$?
s=$(PATH="$FB:$PATH" render deploy_allow example-kit prd deploy "$(printf '1+1\n5m')"); rc=$?
check "a time is digits and a unit, on one line" '[ $rc -ne 0 ] && has "$s" "usage:"' "$s"
check "a time written 08m is eight minutes" '[ -e "$FB/ghcalls" ] && ! has "$s" "too great" && ! has "$s" "between 1 second"' "$s"
sed -i.bak -e '/show  *read/d' -e '/deadbeef/d' "$DH/deploy.list"; rm -f "$DH/deploy.list.bak"
printf 'env example-kit 10 touch\n' >> "$DH/deploy.list"
refused example-kit 1e1 deploy
check "an env is the one named, letter for letter: 1e1 is not 10" '[ $rc -ne 0 ] && [ ! -e "$FB/ghcalls" ] && has "$s" "has no '"'"'1e1'"'"'"' "$s"
sed -i.bak -e '/example-kit 10 touch/d' "$DH/deploy.list"; rm -f "$DH/deploy.list.bak"
s=$(python3 -I "$PY" slips "$DH/deploy.list" | tr '\n' ';')
check "the list reader says what a slip can name" '[ "$s" = "example-kit prd action db.push;example-kit prd action deploy;example-kit prd action rollback;example-kit prd action secrets-plan;example-kit prd look db-push;example-kit prd look plan;example-kit prd covered status read;" ]' "$s"
good; cp "$L" "$DH/deploy.list"
asks example-web prd
check "a slip for the newest commit is asked for as that commit" '[ $rc -eq 0 ] && has "$s" "SENT deploy-allow example-web prd 7200 commit=1111111111222222222233333333334444444444 tip=1111111111222222222233333333334444444444" && ! has "$s" "LOOK at" && has "$s" "for a commit of"' "$s"
s=$(python3 -I "$PY" slips "$DH/deploy.list" | tr '\n' ';')
check "and which actions the commit's slip covers" 'has "$s" "example-web prd commit;" && has "$s" "example-web prd takes deploy;" && has "$s" "example-web prd action rollback;" && has "$s" "example-web prd covered status read;"' "$s"
# The box's own rule, which is the one that decides: the same answers, from its own function.
out=$(SRC="$PY" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
spec = importlib.util.spec_from_loader("dd", ld); dd = importlib.util.module_from_spec(spec); ld.exec_module(dd)
P, errs = dd.parse_list("""
project web https://github.com/example/web.git
env     web prd touch
action  web status   read  s.sh {env}
action  web plan     plan  r.sh {env} {commit}
action  web deploy   apply r.sh {env} {commit} --apply
action  web rollback apply r.sh rollback {env} {release} --apply
action  web verify   plan  v.sh {env}
project kit https://github.com/example/kit.git
env     kit prd touch
env     kit dev open
action  kit status       read  k.sh list {env}
action  kit show         read  k.sh show {env} {commit}
action  kit plan         plan  k.sh deploy {env}
action  kit deploy       apply k.sh deploy {env} --confirm
action  kit secrets-plan plan  k.sh push {env}
action  kit deadbeef     apply k.sh beef {env}
action  kit check        plan  k.sh check {env}
vaultfile kit prd secrets-plan k/.env.prd kit.secrets.prd
project idle https://github.com/example/idle.git
env     idle prd touch
action  idle status read i.sh {env}
action  idle plan   plan i.sh {env}
""")
assert not errs, errs
want = [  # project, env, kind, value, words its refusal holds (None: a slip is made)
    ("web", "prd", "commit", "", None),
    ("web", "prd", "action", "rollback", None),
    ("web", "prd", "action", "deploy", "takes a commit"),
    ("web", "prd", "action", "plan", "takes a commit"),
    ("web", "prd", "action", "status", "needs no slip"),
    ("web", "prd", "action", "nosuch", "not in the deploy list"),
    ("kit", "prd", "commit", "", "name the action instead. Type: devbox deploy allow kit prd <action=deadbeef | deploy | secrets-plan>"),
    ("kit", "prd", "action", "deploy", None),
    ("kit", "prd", "action", "deadbeef", None),
    ("kit", "prd", "action", "secrets-plan", None),
    ("kit", "dev", "look", "secrets-plan", None),     # no files of secrets in dev: a plan like any other
    ("kit", "dev", "action", "secrets-plan", "the slip for it is one to look"),
    ("kit", "prd", "look", "plan", None),
    ("kit", "prd", "action", "plan", "the slip for it is one to look"),
    ("kit", "prd", "look", "deploy", "not a plan to look with"),         # an apply, whatever the asker's list says
    ("kit", "prd", "look", "secrets-plan", "not a plan to look with"),   # given files of secrets
    ("kit", "prd", "look", "show", "needs no slip"),
    ("kit", "prd", "look", "nosuch", "not in the deploy list"),
    ("web", "prd", "look", "plan", "takes a commit"),
    ("web", "prd", "look", "verify", None),
    ("web", "prd", "look", "rollback", "not a plan to look with"),
    ("kit", "prd", "action", "show", "needs no slip"),
    ("kit", "prd", "action", "status", "needs no slip"),
    ("idle", "prd", "commit", "", "to look and change nothing, devbox deploy allow idle prd <plan>"),
    ("idle", "prd", "look", "plan", None),
    ("idle", "prd", "action", "status", "needs no slip"),
]
bad = 0
for project, env, kind, val, words in want:
    got = dd.slip_refusal(project, env, P[project], kind, val)
    if (got is None) != (words is None) or (words and words not in got):
        bad += 1; print("WRONG %s %s %s %s -> %r" % (project, env, kind, val, got))
for got, exp in ((dd.slip_hint(P["kit"], "prd", "plan", "plan", False), " plan"),
                 (dd.slip_hint(P["web"], "prd", "plan", "plan", True), ""),
                 (dd.slip_hint(P["kit"], "prd", "secrets-plan", "plan", False), " secrets-plan"),
                 (dd.slip_hint(P["kit"], "prd", "deploy", "apply", False), " deploy"),
                 (dd.slip_hint(P["kit"], "prd", "deadbeef", "apply", False), " action=deadbeef"),
                 (dd.slip_hint(P["idle"], "prd", "plan", "plan", False), " plan")):
    if got != exp:
        bad += 1; print("WRONG hint %r, not %r" % (got, exp))
# And op_allow itself obeys that rule: a slip is written exactly when it says so.
import tempfile, io, contextlib
dd.ALLOW_DIR = tempfile.mkdtemp(); dd.load_list = lambda: P; dd.log = lambda *a, **k: None; dd.boot_id = lambda: "boot"
def asked(project, env, what):
    before = set(os.listdir(dd.ALLOW_DIR))
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        try:
            rc = dd.op_allow("op", [project, env, "60", what, "tip=" + "1" * 40])
        except SystemExit as e:
            rc = e.code
    return rc == 0, len(set(os.listdir(dd.ALLOW_DIR)) - before)
for project, env, kind, val, words in want:
    done, made = asked(project, env, "%s=%s" % (kind, "2" * 40 if kind == "commit" else val))
    if done != (words is None) or made != (1 if words is None else 0):
        bad += 1; print("WRONG op_allow %s %s %s %s -> granted %s, %d slip(s)" % (project, env, kind, val, done, made))
for what in ("commit=abc", "commit=" + "g" * 40, "other=x"):
    done, made = asked("web", "prd", what)
    if done or made:
        bad += 1; print("WRONG op_allow took %s" % what)
# What a slip covers when a run asks (slips_for). One to look covers the plans that take
# no commit and are given no files, and nothing else -- and that by its own kind: it
# still covers no apply when a later list makes an apply of the name it was asked by.
import json
def clear():
    for f in os.listdir(dd.ALLOW_DIR):
        os.unlink(os.path.join(dd.ALLOW_DIR, f))
def covers(Pn, project, env, action):
    level, words = Pn[project]["actions"][action]
    return bool(dd.slips_for(project, env, action, level, "commit" in dd.places(words), vf=dd.vault_actions(Pn[project], env)))
clear(); asked("kit", "prd", "look=plan")
for action, exp in (("plan", True), ("deploy", False), ("deadbeef", False), ("secrets-plan", False)):
    if covers(P, "kit", "prd", action) != exp:
        bad += 1; print("WRONG a slip to look %s %s" % ("does not cover" if exp else "covers", action))
if covers(P, "web", "prd", "rollback") or covers(P, "web", "prd", "verify") or covers(P, "kit", "dev", "plan"):
    bad += 1; print("WRONG a slip to look reaches another project or env")
# In its own project: the plain plan, and not the plan that takes a commit, whichever commit is asked.
clear(); asked("web", "prd", "look=verify")
plan_level, plan_words = P["web"]["actions"]["plan"]
if not covers(P, "web", "prd", "verify") or covers(P, "web", "prd", "plan") or covers(P, "web", "prd", "rollback") \
        or dd.slips_for("web", "prd", "plan", "plan", True, commit="2" * 40) or dd.slips_for("web", "prd", "plan", "plan", True):
    bad += 1; print("WRONG a slip to look covers a plan that takes a commit, or not the plain one")
clear(); asked("kit", "prd", "look=plan")
P2, e2 = dd.parse_list("""
project kit https://github.com/example/kit.git
env     kit prd touch
action  kit status read  k.sh list {env}
action  kit plan   apply k.sh deploy {env} --confirm
action  kit other  plan  k.sh other {env}
action  kit secret plan  k.sh push {env}
vaultfile kit prd secret k/.env.prd kit.secrets.prd
""")
assert not e2, e2
if covers(P2, "kit", "prd", "plan") or covers(P2, "kit", "prd", "secret") or not covers(P2, "kit", "prd", "other"):
    bad += 1; print("WRONG a slip to look follows what a later list says of its name")
shown = io.StringIO()
with contextlib.redirect_stdout(shown):
    dd.show_slips()
if "to look (asked for as 'plan')" not in shown.getvalue() or "no apply" not in shown.getvalue() or "apply left" in shown.getvalue():
    bad += 1; print("WRONG a slip to look is shown as %r" % shown.getvalue())
# What the box answers when it makes one, and what it writes in its log.
clear(); noted = []; said = io.StringIO()
dd.log = lambda *a, **k: noted.append(a)
with contextlib.redirect_stdout(said):
    dd.op_allow("op", ["kit", "prd", "60", "look=plan", "tip=" + "1" * 40])
dd.log = lambda *a, **k: None
if "to look" not in said.getvalue() or "(check, plan)" not in said.getvalue() or "one apply" in said.getvalue():
    bad += 1; print("WRONG the box says of a new slip to look: %r" % said.getvalue())
if not any("look plan" in a for a in noted):
    bad += 1; print("WRONG the log does not say a slip to look was made: %r" % (noted,))
# A newer slip takes the place of an older one of its kind, and of no other kind.
clear()
for what in ("look=plan", "action=deploy", "action=deadbeef", "look=plan"):
    asked("kit", "prd", what)
kinds = lambda: sorted("%s %s %s:%s" % (a["project"], a["env"], dd.slip_kind(a), a.get("action") or a.get("look") or "commit") for a in dd.slips())
if kinds() != ["kit prd action:deadbeef", "kit prd action:deploy", "kit prd look:plan"]:
    bad += 1; print("WRONG after four slips there are %r" % kinds())
# There is one slip to look for a project and env, whichever plan it was asked by; another
# env's, and another project's, are left alone, and so are the slips for a change.
for project, env, what in (("kit", "dev", "look=plan"), ("idle", "prd", "look=plan"), ("web", "prd", "commit=" + "2" * 40), ("kit", "prd", "look=check")):
    asked(project, env, what)
if kinds() != ["idle prd look:plan", "kit dev look:plan", "kit prd action:deadbeef", "kit prd action:deploy", "kit prd look:check", "web prd commit:commit"]:
    bad += 1; print("WRONG one to look for each project and env: %r" % kinds())
# A slip an apply is holding goes back though a slip to look was made meanwhile; not when
# a newer slip of its own kind was.
import time
def held_goes_back(held, newer):
    clear(); asked("kit", "prd", held)
    a = dd.slips()[0]; a["made"] -= 5; st = dd.slip_take(a); since = time.time()
    asked("kit", "prd", newer)
    return dd.slip_back(a, st, since)
dd.revoked_since = lambda *a: False
if not held_goes_back("action=deploy", "look=plan") or not held_goes_back("action=deploy", "action=deadbeef") or held_goes_back("action=deploy", "action=deploy"):
    bad += 1; print("WRONG a held slip and a newer one: the wrong one stands")
# A slip file that claims two kinds at once is thrown away, not read as either.
clear(); asked("kit", "prd", "look=plan")
f = os.path.join(dd.ALLOW_DIR, os.listdir(dd.ALLOW_DIR)[0])
a = json.load(open(f)); a["action"] = "deploy"; json.dump(a, open(f, "w"))
if dd.slips() or covers(P, "kit", "prd", "deploy"):
    bad += 1; print("WRONG a slip of two kinds is honoured")
print("BOX_RULE %d wrong" % bad)
PYT
)
check "the box refuses and grants the same slips, and a run that lacks one is told a command that works" 'has "$out" "BOX_RULE 0 wrong"' "$out"
# An action whose output is shown and not kept (a log may say something of a customer).
out=$(SRC="$PY" TMPD="$SCRATCH" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
spec = importlib.util.spec_from_loader("dd", ld); dd = importlib.util.module_from_spec(spec); ld.exec_module(dd)
base = """
project kit https://github.com/example/kit.git
env     kit prd touch
action  kit status read  k.sh list {env}
action  kit logs   plan  k.sh logs {env} {service}
action  kit deploy apply k.sh deploy {env} --confirm
"""
bad = 0
def errs(more):
    return dd.parse_list(base + more)[1]
P, e = dd.parse_list(base + "unkept kit logs,status\n")
if e or sorted(P["kit"]["unkept"]) != ["logs", "status"]:
    bad += 1; print("WRONG a good unkept line: %r %r" % (e, P.get("kit", {}).get("unkept")))
if dd.parse_list(base)[0]["kit"]["unkept"]:
    bad += 1; print("WRONG a list without the line keeps nothing back")
for more, why in (("unkept kit deploy\n", "an apply"), ("unkept kit nosuch\n", "an action the list does not have"),
                  ("unkept kit\n", "no action"), ("unkept kit logs extra\n", "a word too many"),
                  ("unkept kit logs,logs\n", "a name twice"), ("unkept other logs\n", "another project"), ("unkept kit lo;gs\n", "an odd name"),
                  ("vaultfile kit prd logs k/.env.prd kit.secrets.prd\nunkept kit logs\n", "an action given files of secrets")):
    if not errs(more):
        bad += 1; print("WRONG an unkept line with %s passes" % why)
# The run's file: what is written while keep is off reaches the caller and not the file.
r, w = os.pipe(); saved = os.dup(1); os.dup2(w, 1)
path = os.path.join(os.environ["TMPD"], "unkept.log")
o = dd.Out(path)
o.say("before"); o.keep = False; o.write(b"A CUSTOMER'S LINE\n"); o.flush(); o.keep = True; o.say("after"); o.close()
os.dup2(saved, 1); os.close(w)
shown = os.read(r, 65536).decode(); kept = open(path).read()
if "A CUSTOMER" in kept or "before" not in kept or "after" not in kept:
    bad += 1; print("WRONG the file holds %r" % kept)
if "A CUSTOMER'S LINE" not in shown or "before" not in shown or "after" not in shown:
    bad += 1; print("WRONG the caller saw %r" % shown)
if oct(os.stat(path).st_mode & 0o777) != "0o600":
    bad += 1; print("WRONG the run's file is open to others")
print("UNKEPT %d wrong" % bad)
PYT
)
check "an unkept action's output is shown and not written; the line names read and plan actions only" 'has "$out" "UNKEPT 0 wrong"' "$out"
# The run itself, with what only root can do replaced by stand-ins: the real cmd_run,
# run_unit and Out. The action's command prints a line and fails; what the run's file
# holds afterwards is the point.
wire() { # $1 = the list's last line (unkept, or nothing)
  SRC="$PY" TMPD="$SCRATCH" LAST="$1" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os, sys, subprocess, types, pwd, tempfile
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
spec = importlib.util.spec_from_loader("dd", ld); dd = importlib.util.module_from_spec(spec); ld.exec_module(dd)
T = tempfile.mkdtemp(dir=os.environ["TMPD"])
dd.USERS_DIR = T + "/u"; dd.RUN = T + "/r"; dd.OUT_DIR = T + "/o"; os.makedirs(T + "/o")
P, e = dd.parse_list("project kit https://github.com/example/kit.git\nenv kit dev open\naction kit logs plan sh x.sh\naction kit deploy apply sh y.sh\n" + os.environ["LAST"] + "\n")
assert not e, e
dd.load_list = lambda: P
me = pwd.getpwuid(os.getuid()); dd.pwd = types.SimpleNamespace(getpwnam=lambda n: me)
u = dd.run_user("kit", "dev", "open"); b = dd.USERS_DIR + "/" + u
os.makedirs(b + "/run"); os.makedirs(b + "/work/src")
open(b + "/work/src/x.sh", "w").write("echo A-CUSTOMER-LINE; echo A-CUSTOMER-ERROR >&2; exit 3\n")
dd.os = types.SimpleNamespace(**{k: getattr(os, k) for k in dir(os)})
dd.os.lstat = lambda p: types.SimpleNamespace(st_uid=me.pw_uid if p.endswith("/work") else 0)
real = subprocess.Popen
dd.subprocess = types.SimpleNamespace(call=lambda *a, **k: 1, Popen=lambda cmd, **k: real(cmd[cmd.index("--") + 1:], cwd=b + "/work/src", **k),
                                      PIPE=subprocess.PIPE, STDOUT=subprocess.STDOUT, DEVNULL=subprocess.DEVNULL)
logs = []; dd.log = lambda *a: logs.append(a)
dd.docker_down = lambda u: None; dd.docker_up = lambda u: None; dd.cred_dirs = lambda *a: []; dd.copy_home = lambda *a: None
dd.ssh_into_home = lambda *a: {}; dd.azure_for = lambda *a: None; dd.give_tree = lambda *a: None; dd.cred_env = lambda d: {}
ru = dd.run_unit
def run_unit(unit, user, cwd, ef, argv, out, stdin=None, may_stop=True):
    if out is None:
        return (0, (("a" * 40 + "\n") * 2).encode()) if unit.endswith("-src") else (0, b"")
    return ru(unit, user, cwd, ef, argv, out, stdin, may_stop)
dd.run_unit = run_unit
r, w = os.pipe(); saved = os.dup(1); os.dup2(w, 1)
rc = dd.cmd_run("me", ["kit", "dev", "logs"])
sys.stdout.flush(); os.dup2(saved, 1); os.close(w)
shown = b""
while True:
    d = os.read(r, 65536)
    if not d:
        break
    shown += d
shown = shown.decode(); kept = "".join(open(T + "/o/" + f).read() for f in os.listdir(T + "/o"))
print("rc=%d" % rc)
print("FILE " + ("has the customer's line" if "A-CUSTOMER" in kept else "is without the customer's line"))
print("FILE " + ("ends" if "ended: FAILED" in kept else "has no end") + ", " + ("says not kept" if "output is not kept" in kept else "does not say not kept"))
print("CALLER " + ("saw both lines" if "A-CUSTOMER-LINE" in shown and "A-CUSTOMER-ERROR" in shown else "missed a line") + (", and the end" if "ended: FAILED" in shown else ""))
print("LOG " + ("says not kept" if any("output not kept" in x for a in logs for x in a if isinstance(x, str)) else "is plain"))
with open(os.devnull, "w") as null:
    pass
import io, contextlib
said = io.StringIO()
with contextlib.redirect_stdout(said):
    dd.cmd_list("me", [])
print("LIST " + ("marks it" if "logs" in said.getvalue() and "its output is not kept" in said.getvalue() else "is plain"))
PYT
}
out=$(wire "unkept kit logs")
check "an unkept action's run: its lines reach the caller and not the run's file, which says so and how it ended" \
  'has "$out" "rc=3" && has "$out" "FILE is without the customer" && has "$out" "FILE ends, says not kept" && has "$out" "CALLER saw both lines, and the end" && has "$out" "LOG says not kept" && has "$out" "LIST marks it"' "$out"
out=$(wire "")
check "and the same run of an action the list does not name is kept whole" \
  'has "$out" "rc=3" && has "$out" "FILE has the customer" && has "$out" "FILE ends, does not say not kept" && has "$out" "LOG is plain" && has "$out" "LIST is plain"' "$out"
# A project's own commands: names the list does not have, looked for in the project's
# file of commands as the commit last deployed has it. The real cmd_run again, with what
# only root can do replaced by stand-ins.
echo "a project's own commands"
own() { # $1 = what to run (words), $2 = one more argument that may hold spaces; then: CMDS= the project's file, WAS= the commit on record, SLIP= kind=name, SLIPVALS= a=b;c=d, LIST= lines to add
  SRC="$PY" TMPD="$SCRATCH" ARGS="$1" MORE="${2:-}" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, json, os, sys, subprocess, types, pwd, tempfile, time, re
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
spec = importlib.util.spec_from_loader("dd", ld); dd = importlib.util.module_from_spec(spec); ld.exec_module(dd)
T = tempfile.mkdtemp(dir=os.environ["TMPD"])
dd.USERS_DIR = T + "/u"; dd.RUN = T + "/r"; dd.OUT_DIR = T + "/o"; dd.STATE = T + "/state"; dd.ALLOW_DIR = T + "/allow"
os.makedirs(T + "/o"); os.makedirs(T + "/allow"); dd.boot_id = lambda: "b"
TIP, WAS = "a" * 40, os.environ.get("WAS", "")
base = "project p https://github.com/example/p.git\nenv p prd touch\nenv p dev open\naction p deploy apply sh dep.sh {commit}\naction p ship apply sh dep.sh tip\naction p tidy apply sh dep.sh tidy\naction p status plan sh st.sh\naction p roll apply sh dep.sh {backup}\ndeploys p deploy,ship\nstrict p roll\n"
P, e = dd.parse_list(base + os.environ.get("LIST", "commands p\nlook p depth\n"))
assert not e, e
dd.load_list = lambda: P
me = pwd.getpwuid(os.getuid()); dd.pwd = types.SimpleNamespace(getpwnam=lambda n: me)
for env in ("prd", "dev"):
    for kind in ("open", "gated"):
        b = dd.USERS_DIR + "/" + dd.run_user("p", env, kind)
        os.makedirs(b + "/run"); os.makedirs(b + "/work")
if WAS:
    dd.deployed_note("p", "prd", P["p"], WAS, "r0")
if os.environ.get("SLIP"):
    k, v = os.environ["SLIP"].split("=")
    a = {"project": "p", "env": "prd", "expires": time.time() + 600, "boot": "b", "made": 1, "starts": 0, "uses": 0, "tip": os.environ.get("SLIPTIP", TIP), k: (v if len(v) == 40 else TIP) if k == "commit" else v}
    if k in ("own", "ask"):
        del a[k]; a.update(action=v, own=True)
        if k == "ask":
            a["ask"] = True
    if "SLIPVALS" in os.environ:
        a["values"] = dict(x.split("=", 1) for x in os.environ["SLIPVALS"].split(";") if x)
    json.dump(a, open(T + "/allow/s", "w"))
dd.os = types.SimpleNamespace(**{k: getattr(os, k) for k in dir(os)})
dd.os.lstat = lambda p: types.SimpleNamespace(st_uid=me.pw_uid if p.endswith("/work") else 0) if p.startswith(dd.USERS_DIR) else os.lstat(p)
dd.os.lchown = lambda *a: None
real = subprocess.Popen
where = {}
dd.subprocess = types.SimpleNamespace(call=lambda *a, **k: 1, Popen=lambda cmd, **k: real(cmd[cmd.index("--") + 1:], cwd=[x[17:] for x in cmd if x.startswith("WorkingDirectory=")][0], **k),
                                      PIPE=subprocess.PIPE, STDOUT=subprocess.STDOUT, DEVNULL=subprocess.DEVNULL)
logs = []; dd.log = lambda *a: logs.append(a)
dd.docker_down = lambda u: None; dd.docker_up = lambda u: None; dd.cred_dirs = lambda *a: []; dd.copy_home = lambda *a: None
dd.ssh_into_home = lambda *a: {}; dd.azure_for = lambda *a: None; dd.give_tree = lambda *a: None; dd.cred_env = lambda d: {}
dd.vault_file = lambda mount, entry, values=False: (b"X=fake\n", [])
ru = dd.run_unit
asked = {}
def run_unit(unit, user, cwd, ef, argv, out, stdin=None, may_stop=True):
    if out is not None:
        return ru(unit, user, cwd, ef, argv, out, stdin, may_stop)
    if unit.endswith("-src"):
        sc = stdin.decode()
        asked["commit"] = re.search(r"^COMMIT='(.*)'$", sc, re.M).group(1); asked["at"] = "AT='1'" in sc
        src = re.search(r"^D='(.*)'$", sc, re.M).group(1); where["src"] = src
        os.makedirs(src + "/ops", exist_ok=True)
        open(src + "/ops/run.sh", "w").write('echo "RAN $*"\nexit ${RC:-0}\n')
        open(src + "/dep.sh", "w").write('echo "DEPLOYED $1"\nexit ${DEPRC:-0}\n')
        for d in ("/deploy/kit", "/kit"):
            os.makedirs(src + d, exist_ok=True)
            for f in ("ops.sh", "new.sh"):
                open(src + d + "/" + f, "w").write('#!/bin/sh\necho "KIT %s in $(basename "$PWD"): $*"\n' % f)
                os.chmod(src + d + "/" + f, 0o755)
        return 0, ("%s\n%s\n" % (os.environ.get("BRANCHTIP", TIP), asked["commit"] or os.environ.get("BRANCHTIP", TIP))).encode()
    if unit.endswith("-kit"):
        if "KITST" in os.environ:
            return int(os.environ["KITST"]), b""
        # the kit's list is asked for by its path in the project, and only there is it
        return (0, os.environ["KITCMDS"].encode()) if "KITCMDS" in os.environ and argv[-1] == os.environ.get("KITPATH", "deploy/kit/commands.list") else (4, b"")
    if unit.endswith("-cmds"):
        asked["file"] = argv[-1]
        if "CMDS" not in os.environ:
            return 4, b""
        return 0, os.environ["CMDS"].encode()
    return 0, b""
dd.run_unit = run_unit
r, w = os.pipe(); saved = os.dup(1); os.dup2(w, 1); saved2 = os.dup(2); os.dup2(w, 2)
try:
    rc = dd.cmd_run("me", os.environ["ARGS"].split() + ([os.environ["MORE"]] if os.environ.get("MORE") else []))
except SystemExit as e:
    rc = "die %s" % e.code
except Exception:
    import traceback
    rc = "crash " + traceback.format_exc()
sys.stdout.flush(); sys.stderr.flush(); os.dup2(saved, 1); os.dup2(saved2, 2); os.close(w)
shown = b""
while True:
    d = os.read(r, 65536)
    if not d:
        break
    shown += d
print("rc=%s" % rc)
print("asked: commit=%s at=%s file=%s" % (asked.get("commit", "-") [:4] or "tip", asked.get("at"), asked.get("file")))
print("record=%s" % (dd.deployed_commit("p", "prd", P["p"]) or "none")[:4])
print("slip=%s" % ("left" if os.path.exists(T + "/allow/s") else "gone"))
left = [json.load(open(os.path.join(T, "allow", n))) for n in os.listdir(T + "/allow") if not n.startswith(".")]
print("slipvalues=%s" % ";".join("%s=%s" % kv for a in left for kv in sorted((a.get("values") or {}).items())))
print("slipleft=%d" % len(left))
kept = "".join(open(T + "/o/" + f).read() for f in os.listdir(T + "/o"))
print("file=%s" % ("has what it printed" if "RAN " in kept else "is without what it printed"))
print(shown.decode())
PYT
}
F='# what an operator can ask of p
depth    sh ops/run.sh depth {env}
reindex  sh ops/run.sh reindex {env} {index}   # one index
bad      sh ops/run.sh $(id)
twice    sh ops/run.sh 1
twice    sh ops/run.sh 2
pinned   sh ops/run.sh {commit}'
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
out=$(CMDS="$F" WAS=$B own "p prd reindex index=users")
check "with no slip, a command of the project's own is refused, and told what to type" 'has "$out" "rc=die 1" && has "$out" "devbox deploy allow p prd reindex" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "with a slip that names it, it runs what the project's file says, with the values given" 'has "$out" "rc=0" && has "$out" "RAN reindex prd users"' "$out"
check "from the copy as the commit last deployed has it, not as the branch has it now" 'has "$out" "asked: commit=bbbb at=True file=ops/commands.list" && has "$out" "the commit last deployed here (bbbbbbbbbbbb)"' "$out"
check "and its slip is used up by that one run" 'has "$out" "slip=gone"' "$out"
out=$(CMDS="$F" SLIP=own=reindex own "p prd reindex index=users")
check "where this box has deployed nothing yet, it is the branch as the slip saw it, and says so" 'has "$out" "rc=0" && has "$out" "asked: commit=tip at=False" && has "$out" "no deploy of p prd on record"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=look=depth own "p prd depth")
check "a command a look line names goes by a slip to look, which is not used up" 'has "$out" "rc=0" && has "$out" "RAN depth prd" && has "$out" "slip=left"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=look=depth own "p prd reindex index=users")
check "a slip to look covers no command the look line does not name" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=commit=x own "p prd reindex index=users")
check "nor does a slip for a commit" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=action=reindex own "p prd reindex index=users")
check "nor one made for a listed action of that name (the two lists disagreed)" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex own "p prd depth")
check "a slip for one command of the project's own covers no other, not even one that only looks" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=status own "p prd status")
check "nor a listed action, whatever its name" 'has "$out" "rc=die 1"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=commit=x own "p prd depth")
check "a slip for a commit covers a command that only looks, as it covers a listed plan" 'has "$out" "rc=0" && has "$out" "RAN depth prd"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPTIP=cccccccccccccccccccccccccccccccccccccccc own "p prd reindex index=users")
check "a slip made when the branch was elsewhere covers nothing" 'has "$out" "rc=1" && has "$out" "not for this" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST='commands p
look p depth
vaultfile p prd depth a/.env p.x' SLIP=own=depth VAULT=1 own "p prd depth")
check "a slip for a command that is given files of secrets is used up by its one run, look line or not" 'has "$out" "rc=0" && has "$out" "RAN depth prd" && has "$out" "slip=gone"' "$out"
# A slip that names values: for a run with exactly those, and no other.
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=users" own "p prd reindex index=users")
check "a slip that names values covers a run with exactly those" 'has "$out" "rc=0" && has "$out" "RAN reindex prd users" && has "$out" "slip=gone"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=users" own "p prd reindex index=orders")
check "a run with another value is refused, told which values the slip is for, and the slip is left" 'has "$out" "rc=die 1" && has "$out" "is for exactly these values: index=users" && has "$out" "slipleft=1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=users" own "p prd reindex index=Users")
check "values are compared letter for letter: Users is not users" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(RC=1 CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=users" own "p prd reindex index=users")
check "a slip put back after a run that failed at once still names its values" 'has "$out" "rc=1" && has "$out" "slip=left" && has "$out" "slipvalues=index=users"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=users;extra=1" own "p prd reindex index=users")
check "so is a run with one value fewer than the slip names" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="" own "p prd reindex index=users")
check "and a slip that names no values at all covers only a run given none" 'has "$out" "rc=die 1" && has "$out" "(none)" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex SLIPVALS="index=Example Co" own "p prd reindex" "index=Example Co")
check "a value of several words is compared whole" 'has "$out" "rc=0" && has "$out" "RAN reindex prd Example Co"' "$out"
out=$(WAS=$B SLIP=action=ship SLIPVALS="" own "p prd status")
check "a slip that names values covers its own action alone: not a listed plan, which a slip without them would" 'has "$out" "rc=die 1"' "$out"
out=$(WAS=$B SLIP=action=ship own "p prd status")
check "(a slip for that action without values does cover the plan, as before)" 'has "$out" "running: sh st.sh"' "$out"
# A strict action: its slip has to name the values. One that names the action alone does not cover it.
S='commands p
strict p reindex'
out=$(CMDS="$F" WAS=$B LIST="$S" SLIP=own=reindex own "p prd reindex index=users")
check "a strict action is not covered by a slip that names no values, and says what to type" 'has "$out" "rc=die 1" && has "$out" "has to name the values" && has "$out" "devbox deploy allow p prd reindex index=users" && has "$out" "slipleft=1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$S" SLIP=own=reindex SLIPVALS="index=users" own "p prd reindex index=users")
check "it is covered by one that names exactly them" 'has "$out" "rc=0" && has "$out" "RAN reindex prd users"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$S" SLIP=own=reindex SLIPVALS="index=orders" own "p prd reindex index=users")
check "and not by one that names others" 'has "$out" "rc=die 1" && has "$out" "is for exactly these values: index=orders" && ! has "$out" "RAN"' "$out"
# The same for an action of the list, as a kit's restore is: the backup is the operator's to name.
out=$(WAS=$B SLIP=action=roll own "p prd roll backup=db-20270101-000000Z.dump.enc")
check "a listed strict action is not covered by a slip that names no values" 'has "$out" "rc=die 1" && has "$out" "has to name the values" && has "$out" "devbox deploy allow p prd roll backup=db-20270101-000000Z.dump.enc" && ! has "$out" "DEPLOYED"' "$out"
out=$(WAS=$B SLIP=action=roll SLIPVALS="backup=db-20270101-000000Z.dump.enc" own "p prd roll backup=db-20270101-000000Z.dump.enc")
check "it runs under one that names exactly that backup" 'has "$out" "rc=0" && has "$out" "DEPLOYED db-20270101-000000Z.dump.enc" && has "$out" "slip=gone"' "$out"
out=$(WAS=$B SLIP=action=roll SLIPVALS="backup=db-20270101-000000Z.dump.enc" own "p prd roll backup=db-20261231-000000Z.dump.enc")
check "and not under one that names another backup" 'has "$out" "rc=die 1" && has "$out" "is for exactly these values" && ! has "$out" "DEPLOYED"' "$out"
out=$(WAS=$B own "p prd roll backup=db-20270101-000000Z.dump.enc")
check "with no slip at all, what it is told to type names the values too" 'has "$out" "rc=die 1" && has "$out" "devbox deploy allow p prd roll backup=db-20270101-000000Z.dump.enc"' "$out"
# A kit's command: how it is called is read from the kit's own list, as the copy has it;
# what it may be, and the values it takes, stay the box's.
echo "a kit's own list of commands"
KL='kit p linux deploy/kit without=deploy,status
'
KF='# the kit
status kit/ops.sh status {env}
backup kit/new.sh backup {env} --now
backups kit/ops.sh restore {env}
restore-plan kit/new.sh restore {env} {backup}
restore kit/new.sh restore {env} {backup} --confirm
restart kit/ops.sh restart {env} {service} {extra}
logs ../ops.sh logs {env} {service}
restore-undo sh kit/ops.sh restore {env} --undo --confirm
extra-thing kit/new.sh anything {env}
'
out=$(LIST="$KL" SLIP=action=backup KITCMDS="$KF" own "p prd backup")
check "a kit action runs the words the kit lists for it, from the folder that holds the kit" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: backup prd --now" && has "$out" "as the kit" && has "$out" "deploy/kit/commands.list"' "$out"
out=$(LIST="$KL" SLIP=action=backup own "p prd backup")
check "a kit with no list of its own: the box runs the words it has, from the top of the project" 'has "$out" "rc=0" && has "$out" "KIT ops.sh in src: backup prd" && has "$out" "an older kit"' "$out"
out=$(LIST="$KL" SLIP=action=rollback KITCMDS="$KF" own "p prd rollback release=r1")
check "a name the kit lists nothing for: the words the box has" 'has "$out" "does not have" && has "$out" "running: " && has "$out" "deploy/kit/release/release.sh rollback prd r1 --confirm"' "$out"
out=$(LIST="$KL" SLIP=action=restart KITCMDS="$KF" own "p prd restart service=web")
check "a kit line that takes other values than the box knows for the name is not run" 'has "$out" "rc=1" && has "$out" "takes other values" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=look=1 KITCMDS="$KF" own "p prd logs service=web")
check "a kit line that runs what is not in the kit is not run" 'has "$out" "rc=1" && ! has "$out" "KIT " && ! has "$out" "running:"' "$out"
out=$(LIST="$KL" SLIP=action=restore-undo KITCMDS="$KF" own "p prd restore-undo")
check "nor one that starts with another program" 'has "$out" "rc=1" && has "$out" "does not run a program of the kit" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=restore SLIPVALS="backup=db-1" KITCMDS="$KF" own "p prd restore backup=db-1")
check "a strict kit action: the kit says the words, the slip still names the backup" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: restore prd db-1 --confirm"' "$out"
out=$(LIST="$KL" SLIP=action=restore KITCMDS="$KF" own "p prd restore backup=db-1")
check "and a slip that names none is still refused" 'has "$out" "rc=die 1" && has "$out" "has to name the values" && ! has "$out" "KIT "' "$out"
KD="$KF"'restore-drill kit/new.sh drill vault:{env} {image} release/restore-check.sql
harden-plan kit/new.sh {env} harden
harden kit/new.sh {env} harden --confirm
restore-forget kit/new.sh restore {env} --forget --confirm
'
out=$(LIST="$KL" SLIP=action=restore-drill SLIPVALS="image=postgres:16" KITCMDS="$KD" own "p prd restore-drill image=postgres:16")
check "the restore drill runs as the kit lists it, from beside the kit, under a slip that names the image" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: drill vault:prd postgres:16 release/restore-check.sql"' "$out"
out=$(LIST="$KL" SLIP=action=restore-drill KITCMDS="$KD" own "p prd restore-drill image=postgres:16")
check "a slip for the drill that names no image is refused" 'has "$out" "rc=die 1" && has "$out" "has to name the values" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=restore-drill SLIPVALS="image=postgres:16" own "p prd restore-drill image=postgres:16")
check "the drill is not run from the words the box has: a kit with no list of its own does not get it" 'has "$out" "rc=1" && has "$out" "an older kit" && ! has "$out" "KIT " && ! has "$out" "running:"' "$out"
out=$(LIST="$KL" SLIP=action=restore-drill SLIPVALS="image=postgres:16" KITCMDS="$KF" own "p prd restore-drill image=postgres:16")
check "nor from a list that does not have it" 'has "$out" "rc=1" && has "$out" "does not have it" && ! has "$out" "KIT "' "$out"
out=$(LIST='kit p linux deploy/orca without=deploy,status
' SLIP=action=restore-drill SLIPVALS="image=postgres:16" KITCMDS="$KD" KITPATH=deploy/orca/commands.list own "p prd restore-drill image=postgres:16")
check "nor in a kit whose folder has another name" 'has "$out" "rc=1" && has "$out" "folder named kit" && ! has "$out" "running:"' "$out"
out=$(LIST="$KL" SLIP=look=1 KITCMDS="$KD" own "p prd harden-plan")
check "what hardening would change is a look" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: prd harden"' "$out"
out=$(LIST="$KL" SLIP=look=1 KITCMDS="$KD" own "p prd harden")
check "hardening itself is not covered by a slip to look" 'has "$out" "rc=die 1" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=harden KITCMDS="$KD" own "p prd harden")
check "and runs under a slip that names it" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: prd harden --confirm"' "$out"
out=$(LIST="$KL" SLIP=action=restore-undo KITCMDS="$KD" own "p prd restore-forget")
check "forgetting the database a restore set aside needs a slip of its own" 'has "$out" "rc=die 1" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=extra-thing KITCMDS="$KF" own "p prd extra-thing")
check "a name the kit lists and the box does not offer is not an action" 'has "$out" "rc=die 1" && has "$out" "not in the deploy list" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=look=1 KITCMDS="$KF" own "p prd status")
check "an action the project lists itself, with the kit's left out, is not looked for in the kit's list" 'has "$out" "running: sh st.sh" && ! has "$out" "KIT " && ! has "$out" "as the kit"' "$out"
out=$(LIST='kit p linux deploy/kit without=deploy,status,backup
action p backup apply deploy/kit/ops.sh backup {env}
' SLIP=action=backup KITCMDS="$KF" own "p prd backup")
check "nor is one the project lists with the very words the kit has" 'has "$out" "rc=0" && has "$out" "KIT ops.sh in src: backup prd" && ! has "$out" "as the kit"' "$out"
out=$(LIST="$KL" SLIP=action=backup KITCMDS="$KF" KITST=5 own "p prd backup")
check "a list that could not be read stops the run: the box's words are for a kit without one" 'has "$out" "rc=1" && has "$out" "could not be read" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=backup KITCMDS="$KF" KITST=6 own "p prd backup")
check "a list that is too long stops the run" 'has "$out" "rc=1" && has "$out" "too long" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=backup KITCMDS="" own "p prd backup")
check "an empty list has no name: the box's words" 'has "$out" "rc=0" && has "$out" "KIT ops.sh in src: backup prd" && has "$out" "does not have"' "$out"
for w in 'kit/' 'kit/.' 'kit/{env}' 'kit//new.sh' 'kit'; do
  out=$(LIST="$KL" SLIP=action=backup KITCMDS="backup $w backup {env}
" own "p prd backup")
  check "a first word that is not a program of the kit: $w" 'has "$out" "rc=1" && ! has "$out" "KIT " && ! has "$out" "running:"' "$out"
done
out=$(LIST='kit p linux kit without=deploy,status
' SLIP=action=backup KITCMDS="$KF" KITPATH=kit/commands.list own "p prd backup")
check "a kit at the top of the project: its list is read there, and the run is from the top" 'has "$out" "rc=0" && has "$out" "KIT new.sh in src: backup prd --now"' "$out"
out=$(LIST='kit p linux deploy/orca without=deploy,status
' SLIP=action=backup KITCMDS="$KF" KITPATH=deploy/orca/commands.list own "p prd backup")
check "a kit in a folder of another name: the box's words, and the run says why" 'has "$out" "is not named kit" && has "$out" "deploy/orca/ops.sh backup prd" && ! has "$out" "KIT new.sh"' "$out"
B40=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
out=$(LIST='kit p windows deploy/kit without=deploy
' KITCMDS='plan kit/new.sh deploy {env} {commit}
' own "p dev plan commit=$B40")
check "a kit line that takes a commit is given the one asked for" 'has "$out" "rc=0" && has "$out" "KIT new.sh in deploy: deploy dev $B40"' "$out"
out=$(LIST='kit p windows deploy/kit without=deploy
' KITCMDS='plan kit/new.sh deploy {env}
' own "p dev plan commit=$B40")
check "and one that leaves the commit out, where the box knows the name to take one, is not run" 'has "$out" "rc=1" && has "$out" "takes other values" && ! has "$out" "KIT "' "$out"
out=$(LIST="$KL" SLIP=action=backup KITCMDS="backup kit/new.sh one {env}
backup kit/new.sh two {env}
" own "p prd backup")
check "a name the kit lists twice is not run" 'has "$out" "rc=1" && has "$out" "twice" && ! has "$out" "KIT "' "$out"
# A command on an ask line: it only looks, and is asked for by name each time; what it prints is kept nowhere.
A='commands p
look p depth
ask p reindex'
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=look=depth own "p prd reindex index=users")
check "a command on an ask line is not covered by a slip to look" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=commit=x own "p prd reindex index=users")
check "nor by a slip for a commit" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=own=depth own "p prd reindex index=users")
check "nor by a slip for another command" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=action=ship own "p prd reindex index=users")
check "nor by a slip for a listed action" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=action=reindex own "p prd reindex index=users")
check "nor by one for a listed action of its own name" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=own=reindex own "p prd reindex index=users")
check "nor by one made for it when the list did not have it on an ask line" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=ask=reindex own "p prd reindex index=users")
check "a slip that names it covers one run, whose output is shown and kept in no file" 'has "$out" "rc=0" && has "$out" "RAN reindex prd users" && has "$out" "slip=gone" && has "$out" "file=is without what it printed" && has "$out" "output is not kept"' "$out"
out=$(RC=1 CMDS="$F" WAS=$B LIST="$A" SLIP=ask=reindex own "p prd reindex index=users")
check "and is used up by a run that fails at once too: what it printed was shown" 'has "$out" "rc=1" && has "$out" "RAN reindex prd users" && has "$out" "slip=gone"' "$out"
out=$(RC=1 CMDS="$F" WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "(a command that changes things keeps its slip after a failure at once, as an apply does)" 'has "$out" "rc=1" && has "$out" "slip=left"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=ask=reindex own "p prd nope")
check "a name the project does not have spends no such slip" 'has "$out" "rc=die 1" || { has "$out" "rc=1" && has "$out" "slip=left"; }' "$out"
out=$(CMDS="$F" WAS=$B LIST="$A" SLIP=look=depth own "p prd depth")
check "a command on the look line beside it still goes by the slip to look, and is kept" 'has "$out" "rc=0" && has "$out" "file=has what it printed"' "$out"
V='commands p
look p depth
vaultfile p prd depth a/.env p.x'
out=$(CMDS="$F" WAS=$B LIST="$V" SLIP=look=status own "p prd depth")
check "a command that is given files of secrets is not covered by a slip to look, look line or not" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B LIST="$V" SLIP=commit=x own "p prd depth")
check "nor by a slip for a commit" 'has "$out" "rc=die 1" && ! has "$out" "RAN"' "$out"
printf '# tidy note\xe2\x80\xa8reindex sh ops/run.sh hidden\n' > "$SCRATCH/sneak.list"
out=$(CMDS="$(cat "$SCRATCH/sneak.list")" WAS=$B SLIP=own=reindex own "p prd reindex")
check "a command hidden in a comment by a line break only some readers see is refused" 'has "$out" "rc=1" && has "$out" "not plain text" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$(printf 'depth sh ops/run.sh depth {env}\r\nother sh ops/run.sh x\r\n')" WAS=$B SLIP=look=depth own "p prd depth")
check "a file with the line endings of Windows is read" 'has "$out" "rc=0" && has "$out" "RAN depth prd"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=list own "p prd list")
check "a word of the deploy command's own is no command's name" 'has "$out" "rc=die 1" && has "$out" "not in the deploy list"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=nope own "p prd nope")
check "a name the project's file does not have is refused, and the slip is not spent on it" 'has "$out" "rc=1" && has "$out" "have no '"'"'nope'"'"'" && has "$out" "slip=left" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=bad own "p prd bad")
check "a line with a piece of shell in it is refused by its number, and nothing of it is shown or run" 'has "$out" "rc=1" && has "$out" "line 4 of the project" && ! has "$out" "id)" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=twice own "p prd twice")
check "a name the file has twice is refused" 'has "$out" "rc=1" && has "$out" "twice (lines 5 and 6)" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=pinned own "p prd pinned")
check "a command of the project's own takes no {commit}" 'has "$out" "rc=1" && has "$out" "takes no {commit}" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex own "p prd reindex index=users commit=$B")
check "and the caller names none for it" 'has "$out" "rc=die" && has "$out" "takes no commit" && ! has "$out" "RAN"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex own "p prd reindex")
check "the values it takes are asked for as for a listed action, and the slip is left" 'has "$out" "rc=1" && has "$out" "p reindex takes: index=..." && has "$out" "slip=left"' "$out"
out=$(WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "a project with no file of commands in that commit: refused, plainly" 'has "$out" "rc=1" && has "$out" "no usable file of commands at ops/commands.list" && has "$out" "slip=left"' "$out"
out=$(CMDS="$(head -c 70000 /dev/zero | tr '\0' 'x')" WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "a file too long to be a list of commands is refused" 'has "$out" "rc=1" && has "$out" "it is too long"' "$(printf '%s' "$out" | head -c 600)"
out=$(CMDS="$F" LIST="" own "p prd reindex index=users")
check "a project the list gives no commands line runs nothing of its own" 'has "$out" "rc=die 1" && has "$out" "not in the deploy list" && has "$out" "asked: commit=- "' "$out"
out=$(CMDS="$F" LIST="commands p deploy/ops.list" WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "the list may say where the project keeps the file" 'has "$out" "rc=0" && has "$out" "file=deploy/ops.list"' "$out"
out=$(CMDS="$F" own "p dev depth")
check "in an open env it needs no slip" 'has "$out" "rc=0" && has "$out" "RAN depth dev"' "$out"
out=$(SLIP=commit=x own "p prd deploy")
check "a deploy that ends well is put on record as what is deployed there" 'has "$out" "rc=0" && has "$out" "DEPLOYED aaaa" && has "$out" "record=aaaa"' "$out"
out=$(WAS=$B SLIP=action=ship own "p prd ship")
check "so is one that takes no commit (it deploys the branch as it is): a deploys line says which actions are deploys" 'has "$out" "rc=0" && has "$out" "record=aaaa"' "$out"
E=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
out=$(WAS=$B SLIP=action=ship own "p prd ship commit=$E")
check "a commit named for a deploy that takes none is refused: it would be noted, and never deployed" 'has "$out" "rc=die" && has "$out" "p ship takes: no values" && has "$out" "record=bbbb" && ! has "$out" "DEPLOYED"' "$out"
out=$(WAS=$B SLIP=commit=$E own "p prd deploy commit=$E")
check "a deploy of an earlier commit notes that commit, not where the branch is" 'has "$out" "rc=0" && has "$out" "DEPLOYED eeee" && has "$out" "record=eeee"' "$out"
out=$(WAS=$B SLIP=action=tidy own "p prd tidy")
check "an apply that is no deploy leaves the record as it was" 'has "$out" "rc=0" && has "$out" "DEPLOYED tidy" && has "$out" "record=bbbb"' "$out"
out=$(CMDS="$F" WAS=$B SLIP=own=reindex own "p prd reindex index=users")
check "and so does a command of the project's own" 'has "$out" "rc=0" && has "$out" "record=bbbb"' "$out"
out=$(DEPRC=3 WAS=$B SLIP=commit=x own "p prd deploy")
check "one that fails leaves the record as it was" 'has "$out" "rc=3" && has "$out" "record=bbbb"' "$out"
out=$(WAS=$B SLIP=look=status own "p prd status")
check "a listed action still runs from the branch as it is, whatever is on record" 'has "$out" "asked: commit=tip at=False"' "$out"
# The copy itself, against a real repository: at the commit asked for, and the branch's
# newest commit still reported as where the branch is.
G="$SCRATCH/ownrepo"; mkdir -p "$G"
git -C "$G" init -q -b main; git -C "$G" config user.email t@example.invalid; git -C "$G" config user.name t
mkdir "$G/ops"; echo "depth sh ops/one.sh" > "$G/ops/commands.list"; git -C "$G" add -A; git -C "$G" commit -q -m one; C_ONE=$(git -C "$G" rev-parse HEAD)
echo "depth sh ops/two.sh" > "$G/ops/commands.list"; git -C "$G" add -A; git -C "$G" commit -q -m two; C_TWO=$(git -C "$G" rev-parse HEAD)
SRC="$PY" python3 -I -c 'import importlib.machinery, importlib.util, os
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"]); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("dd", ld)); ld.exec_module(m)
print(m.CHECKOUT); print("#####"); print(m.READ_COMMANDS)' > "$SCRATCH/co.txt"
sed '/^#####$/,$d' "$SCRATCH/co.txt" > "$SCRATCH/co.sh"; sed '1,/^#####$/d' "$SCRATCH/co.txt" > "$SCRATCH/rc.sh"
got=$(D="$SCRATCH/owncopy" URL="file://$G" BR=main COMMIT=$C_ONE AT=1 bash "$SCRATCH/co.sh" 2>&1 | tr '\n' ' ')
check "the copy is the commit asked for, and the branch is still said to be where it is" '[ "$got" = "$C_TWO $C_ONE " ] && grep -q one.sh "$SCRATCH/owncopy/ops/commands.list"' "$got"
got=$(D="$SCRATCH/owncopy" URL="file://$G" BR=main COMMIT= bash "$SCRATCH/co.sh" 2>&1 | tr '\n' ' ')
check "without that, the copy is the branch as it is now, as for every listed action" '[ "$got" = "$C_TWO $C_TWO " ] && grep -q two.sh "$SCRATCH/owncopy/ops/commands.list"' "$got"
got=$(cd "$SCRATCH/owncopy" && bash -c "$(cat "$SCRATCH/rc.sh")" read ops/commands.list 2>&1)
check "the file of commands is read out of the copy" '[ "$got" = "depth sh ops/two.sh" ]' "$got"
echo "depth sh ops/changed-on-disk.sh" > "$SCRATCH/owncopy/ops/commands.list"
got=$(cd "$SCRATCH/owncopy" && bash -c "$(cat "$SCRATCH/rc.sh")" read ops/commands.list 2>&1)
check "as the commit has it, whatever the copy on disk shows" '[ "$got" = "depth sh ops/two.sh" ]' "$got"
mkdir "$SCRATCH/elsewhere"; echo "secret sh x" > "$SCRATCH/elsewhere/c.list"
ln -s "$SCRATCH/elsewhere/c.list" "$G/ops/linked.list"; git -C "$G" add -A; git -C "$G" commit -q -m link
D="$SCRATCH/owncopy" URL="file://$G" BR=main COMMIT= bash "$SCRATCH/co.sh" >/dev/null 2>&1
got=$(cd "$SCRATCH/owncopy" && bash -c "$(cat "$SCRATCH/rc.sh")" read ops/linked.list 2>&1; echo "rc=$?")
check "never through a link in its place" 'has "$got" "rc=4" && ! has "$got" "secret"' "$got"
got=$(cd "$SCRATCH/owncopy" && bash -c "$(cat "$SCRATCH/rc.sh")" read ops/nothing.list 2>&1; echo "rc=$?")
check "a file the commit does not have is said to be missing" 'has "$got" "rc=4" && has "$got" "no such file"' "$got"
# The record is of one project and env, and of the repository, branch and kind of env it was made for.
out=$(SRC="$PY" TMPD="$SCRATCH" python3 -I - <<'PYT' 2>&1
import importlib.machinery, importlib.util, os, tempfile
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("dd", ld)); ld.exec_module(m)
m.STATE = tempfile.mkdtemp(dir=os.environ["TMPD"])
def t(name, cond): print(("ok   " if cond else "FAIL ") + name)
L = "project a.b https://github.com/example/x.git\nenv a.b c touch\naction a.b deploy apply sh d.sh\ncommands a.b\nproject a https://github.com/example/x.git\nenv a b.c open\naction a deploy apply sh d.sh\ncommands a\n"
P, e = m.parse_list(L); assert not e, e
C1, C2 = "1" * 40, "2" * 40
m.deployed_note("a", "b.c", P["a"], C1, "r1")
t("two projects and envs whose names run together with a dot do not share a record", m.deployed_commit("a.b", "c", P["a.b"]) is None and m.deployed_commit("a", "b.c", P["a"]) == C1)
m.deployed_note("a.b", "c", P["a.b"], C2, "r2")
Q, e = m.parse_list(L.replace("env a.b c touch", "env a.b c open")); assert not e, e
t("a record made for an env of another kind does not count", m.deployed_commit("a.b", "c", Q["a.b"]) is None and m.deployed_commit("a.b", "c", P["a.b"]) == C2)
Q, e = m.parse_list(L.replace("example/x.git\nenv a.b", "example/y.git\nenv a.b")); assert not e, e
t("nor one made for another repository", m.deployed_commit("a.b", "c", Q["a.b"]) is None)
open(m.deployed_path("a.b", "c"), "w").write('{"commit": "zz", "url": "https://github.com/example/x.git", "branch": "main", "gate": "touch"}')
t("a record that names no commit is none", m.deployed_commit("a.b", "c", P["a.b"]) is None)
m.deployed_note("a.b", "c", P["a.b"], C2, "r3")
Q, e = m.parse_list(L.replace("https://github.com/example/x.git\nenv a.b", "https://github.com/example/x.git release\nenv a.b")); assert not e, e
t("nor one made for another branch", m.deployed_commit("a.b", "c", Q["a.b"]) is None and m.deployed_commit("a.b", "c", P["a.b"]) == C2)
import json, time
m.ALLOW_DIR = tempfile.mkdtemp(dir=os.environ["TMPD"]); m.boot_id = lambda: "b"; m.log = lambda *a: None
O, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p status plan sh st.sh\ncommands p\n"); assert not e, e
m.load_list = lambda: O
import io, contextlib
with contextlib.redirect_stdout(io.StringIO()):
    m.op_allow("op", ["p", "prd", "600", "own=reindex", "tip=" + C1])
got = m.slips()
t("the box makes a slip for a command of the project's own as one: for that command, and marked", len(got) == 1 and got[0].get("action") == "reindex" and got[0].get("own") is True)
f = lambda act, lvl, own: bool(m.slips_for("p", "prd", act, lvl, False, own=own))
t("which covers that command, and neither a listed plan nor another command", f("reindex", "apply", True) and not f("status", "plan", False) and not f("other", "apply", True))
st = m.slip_take(got[0]); got[0]["starts"] += 1
t("taken for a run and put back, it is still that", m.slip_back(got[0], st, time.time() + 5) and m.slips()[0].get("own") is True and not f("status", "plan", False))
for n in os.listdir(m.ALLOW_DIR): os.unlink(os.path.join(m.ALLOW_DIR, n))
RA, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p status plan sh st.sh\ncommands p\nlook p depth\nask p full\n"); assert not e, e
m.load_list = lambda: RA
with contextlib.redirect_stdout(io.StringIO()):
    m.op_allow("op", ["p", "prd", "600", "ask=full", "tip=" + C1])
got = m.slips()
import base64
b64 = lambda text: "values=" + base64.b64encode(text.encode()).decode()
def allow(*a):
    for n in os.listdir(m.ALLOW_DIR): os.unlink(os.path.join(m.ALLOW_DIR, n))
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as e:
            m.op_allow("op", list(a))
    except SystemExit:
        return None
    return m.slips()
RV, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p deploy apply sh d.sh {commit}\naction p restart apply sh r.sh {service}\naction p status plan sh st.sh\ncommands p\nlook p depth\nask p full\n"); assert not e, e
m.load_list = lambda: RV
v = allow("p", "prd", "600", "own=reindex", "tip=" + C1, b64("index=users\nname=Example Co\n"))
t("the box keeps the values an operator named in the slip", v and v[0].get("values") == {"index": "users", "name": "Example Co"} and 'with exactly index=users name="Example Co"' in m.slip_what(v[0]))
t("a listed action's slip may name its values, and none it has no place for", allow("p", "prd", "600", "action=restart", "tip=" + C1, b64("service=web\n")) and allow("p", "prd", "600", "action=restart", "tip=" + C1, b64("service=web\nforce=1\n")) is None)
t("nor may it leave out one the action takes: that slip could never be used", allow("p", "prd", "600", "action=restart", "tip=" + C1, b64("")) is None)
seen = []; keep_log = m.log; m.log = lambda *a: seen.append(a)
allow("p", "prd", "600", "action=restart", "tip=" + C1, b64("service=web\n"))
m.log = keep_log
t("the log says which values a slip was made for", any("with exactly: service=web" in str(x) for a in seen for x in a))
t("more than 16 values, or a value with .. in it, is refused", allow("p", "prd", "600", "own=reindex", "tip=" + C1, b64("".join("k%d=v\n" % i for i in range(17)))) is None and allow("p", "prd", "600", "own=reindex", "tip=" + C1, b64("a=x..y\n")) is None)
t("values are not named for a slip to look or for a commit", allow("p", "prd", "600", "look=depth", "tip=" + C1, b64("a=b\n")) is None and allow("p", "prd", "600", "commit=" + C1, "tip=" + C1, b64("a=b\n")) is None)
t("a value that is not one is refused: an option, a piece of shell, a name of this command's own, a value twice",
  all(allow("p", "prd", "600", "own=reindex", "tip=" + C1, b64(x)) is None for x in ("a=--force\n", "a=b;id\n", "env=dev\n", "commit=" + C1 + "\n", "a=1\na=2\n", "A=b\n", "nothing\n")) and allow("p", "prd", "600", "own=reindex", "tip=" + C1, "values=not base64!") is None)
RS, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p roll apply sh r.sh {backup}\naction p st plan sh s.sh\ncommands p\nstrict p roll,reindex\n"); assert not e, e
m.load_list = lambda: RS
t("the box makes no slip without values for a strict action, listed or the project's own", allow("p", "prd", "600", "action=roll", "tip=" + C1) is None and allow("p", "prd", "600", "own=reindex", "tip=" + C1) is None)
t("and makes one that names them", bool(allow("p", "prd", "600", "action=roll", "tip=" + C1, b64("backup=db-1\n"))) and bool(allow("p", "prd", "600", "own=reindex", "tip=" + C1, b64("index=users\n"))))
m.load_list = lambda: RV
t("a command on an ask line may be allowed with its values too", (allow("p", "prd", "600", "ask=full", "tip=" + C1, b64("call=latest\n")) or [{}])[0].get("values") == {"call": "latest"})
m.load_list = lambda: RA
for n in os.listdir(m.ALLOW_DIR): os.unlink(os.path.join(m.ALLOW_DIR, n))
with contextlib.redirect_stdout(io.StringIO()):
    m.op_allow("op", ["p", "prd", "600", "ask=full", "tip=" + C1])
got = m.slips()
t("the box makes a slip for a command on an ask line as one, marked so", len(got) == 1 and got[0].get("action") == "full" and got[0].get("own") is True and got[0].get("ask") is True)
g2 = lambda act, lvl, own, ask: bool(m.slips_for("p", "prd", act, lvl, False, own=own, ask=ask))
t("which covers that command while the list has it on an ask line, and nothing else", g2("full", "plan", True, True) and not g2("full", "apply", True, False) and not g2("depth", "plan", True, False) and not g2("status", "plan", False, False))
# what the box grants, by the word it is asked with
R, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p deploy apply sh dep.sh {commit}\naction p status plan sh st.sh\naction p restart apply sh r.sh\ncommands p\nlook p depth,files\nvaultfile p prd files a/.env p.x\n"); assert not e, e
r = lambda kind, val: m.slip_refusal("p", "prd", R["p"], kind, val)
t("own= is granted for a command of the project's own that changes things, or is given files", r("own", "reindex") is None and r("own", "files") is None)
t("and not for one that only looks, a listed action, or a word of the command's own", all(r("own", x) for x in ("depth", "status", "restart", "list")))
t("look= is granted for a command a look line names, and no other of the project's own", r("look", "depth") is None and r("look", "reindex") and r("look", "files"))
t("action= is not granted for a name this box's list does not have", r("action", "reindex") and r("action", "depth") and r("action", "restart") is None)
R2, e = m.parse_list("project p https://github.com/example/p.git\nenv p prd touch\naction p status plan sh st.sh\ncommands p\nlook p depth\nask p full\n"); assert not e, e
r2 = lambda kind, val: m.slip_refusal("p", "prd", R2["p"], kind, val)
t("ask= is granted for a command on an ask line, and for nothing else", r2("ask", "full") is None and all(r2("ask", x) for x in ("depth", "reindex", "status", "list")))
t("and such a command is asked for no other way", all(r2(k, "full") for k in ("own", "look", "action")) and "full" not in m.slip_looks(R2["p"], "prd"))

U, e = m.parse_list("project only https://github.com/example/o.git\nenv only prd touch\ncommands only\n")
t("a project may have commands of its own and no listed action", not e)
t("and its runs under a slip have their user", [x[3] for x in m.list_users(U)] == ["gated"])
K, e = m.parse_list("project k https://github.com/example/k.git\nenv k prd touch\nkit k linux deploy/kit\n")
t("a kit's deploy is a deploy", not e and "deploy" in K["k"]["deploys"] and "rollback" not in K["k"]["deploys"])
t("deploys names apply actions of the list", m.parse_list("project k https://github.com/example/k.git\nenv k prd touch\naction k st plan sh s.sh\ndeploys k st\n")[1] and m.parse_list("project k https://github.com/example/k.git\nenv k prd touch\naction k st plan sh s.sh\ndeploys k nope\n")[1])
import io, contextlib
said = io.StringIO()
with contextlib.redirect_stdout(said):
    m.load_list = lambda: R; m.cmd_list("me", [])
g = said.getvalue()
t("list says where the project's own commands are, and which the list knows", "ops/commands.list" in g and "no deploy there on record" in g and "needs a permission slip that names it" in g
  and any("depth" in l and "only looks" in l for l in g.splitlines()) and any("files" in l and "only a slip that names it" in l and "only looks" not in l for l in g.splitlines()))
PYT
)
while IFS= read -r line; do
  case "$line" in "ok   "*) ok "${line#ok   }" ;; "FAIL "*) bad "${line#FAIL }" ;; *) bad "unexpected output" "$line" ;; esac
done <<EOT
$out
EOT
# A run's copy is removed whole when it ends: whatever the project's tooling kept in it
# (a backup it had opened, say, which a run that is killed never gets to remove itself).
mkdir -p "$SCRATCH/owncopy/.git/some-scratch-abc123"; echo plain > "$SCRATCH/owncopy/.git/some-scratch-abc123/dump"; chmod -R a-w "$SCRATCH/owncopy/.git/some-scratch-abc123"
SRC="$PY" python3 -I -c 'import importlib.machinery, importlib.util, os
ld = importlib.machinery.SourceFileLoader("dd", os.environ["SRC"]); m = importlib.util.module_from_spec(importlib.util.spec_from_loader("dd", ld)); ld.exec_module(m)
print(m.CLEAN)' > "$SCRATCH/clean.sh"
bash -c "$(cat "$SCRATCH/clean.sh")" clean "$SCRATCH/owncopy"
check "the clean-up after a run removes its whole copy, read-only leftovers in .git included" '[ ! -e "$SCRATCH/owncopy" ]' "$(ls -la "$SCRATCH/owncopy" 2>&1)"
check "and knows no folder of any kit by name" '! grep -q "orca-" "$SCRATCH/clean.sh"' "$(cat "$SCRATCH/clean.sh")"
# The list's side of it.
cl() { printf 'project p https://github.com/example/p.git\nenv p prd touch\naction p deploy apply sh dep.sh {commit}\naction p status plan sh st.sh\n%s\n' "$1" > "$L"; chk; }
cl 'commands p
look p depth,queue'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "what a slip can name: the commands a look line names, and a row that says the project has its own" '[ $rc -eq 0 ] && has "$s" "p prd look depth;" && has "$s" "p prd look queue;" && has "$s" "p prd commands ops/commands.list;"' "$rc $out $s"
cl 'commands p
look p depth
vaultfile p prd depth,reindex a/.env p.x'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "a command that is given files of secrets is asked for by name, look line or not" '[ $rc -eq 0 ] && has "$s" "p prd own depth;" && ! has "$s" "look depth"' "$rc $out $s"
clrefuse() { cl "$2"; want=$3; check "$1 is refused" '[ $rc -ne 0 ] && has "$out" "$want"' "rc=$rc $out"; }
clrefuse "a look line for a project with no commands line" 'look p depth' "has none"
clrefuse "a look line that names a listed action" 'commands p
look p status' "is an action of this list"
clrefuse "two commands lines" 'commands p
commands p ops/other.list' "two commands lines"
clrefuse "a file of commands that climbs out of the project" 'commands p ../ops.list' "needs: commands"
clrefuse "a file of commands inside .git" 'commands p .git/cmds' "needs: commands"
clrefuse "a look line that names a command twice" 'commands p
look p depth,depth' "needs: look"
clrefuse "strict for an action that only plans" 'strict p status' "strict names an apply action"
clrefuse "strict for a plan that takes a value" 'action p peek plan sh p.sh {what}
strict p peek' "strict names an apply action"
clrefuse "strict for an apply that takes no value" 'action p flush apply sh f.sh
strict p flush' "strict names an apply action"
clrefuse "strict for an action that takes a commit" 'strict p deploy' "strict names an apply action"
clrefuse "strict for a command a look line names" 'commands p
look p depth
strict p depth' "strict names an apply action"
clrefuse "strict for a name of nothing, where the project has no commands line" 'strict p reindex' "strict names an apply action"
cl 'action p restart apply sh r.sh {service}
strict p restart'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "what a slip can name: a strict action is said to be one" '[ $rc -eq 0 ] && has "$s" "p prd strict restart;" && has "$s" "p prd action restart;"' "$rc $out $s"
kitlist 'kit example-kit linux deploy/kit'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "a kit restore is strict, and its undo, which takes no value, is not" 'has "$s" "example-kit prd strict restore;" && ! has "$s" "strict restore-undo"' "$rc $out $s"
clrefuse "a command on both a look line and an ask line" 'commands p
look p depth
ask p depth' "and not both"
clrefuse "and the other way round" 'commands p
ask p depth
look p depth' "and not both"
clrefuse "an ask line for a project with no commands line" 'ask p depth' "has none"
clrefuse "an ask line that names a listed action" 'commands p
ask p status' "is an action of this list"
clrefuse "a command on an ask line that is given files of secrets" 'commands p
ask p depth
vaultfile p prd depth a/.env p.x' "is given no files of secrets"
cl 'commands p
look p depth
ask p full,calls'
s=$(python3 -I "$PY" slips "$L" | tr '\n' ';')
check "what a slip can name: a command on an ask line is asked for as one" '[ $rc -eq 0 ] && has "$s" "p prd ask full;" && has "$s" "p prd ask calls;" && ! has "$s" "own full" && ! has "$s" "look full" && has "$s" "p prd look depth;"' "$rc $out $s"
clrefuse "unkept for a command no look line names" 'commands p
unkept p reindex' "unkept names"
clrefuse "a vaultfile for a name of nothing, where the project has no commands line" 'vaultfile p prd reindex a/.env p.x' "a vaultfile names"
cl 'commands p
look p depth
unkept p depth'
check "a command that only looks may have its output not kept" '[ $rc -eq 0 ]' "$out"
# The operator's machine: a name the list does not have is asked for as that command, once.
good; cp "$L" "$DH/deploy.list"; printf 'commands example-web\nlook example-web depth\n' >> "$DH/deploy.list"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd reindex 10m')
check "allow: a name the list does not have, in a project with its own commands, is asked for as that command" 'has "$s" "SENT" && has "$s" "own=reindex" && has "$s" "one run" && has "$s" "that command and nothing else" && has "$s" "ops/commands.list" && ! has "$s" "it also covers"' "$s"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd list')
check "allow: a word of the deploy command's own is refused before the touch" '! has "$s" "SENT" && has "$s" "can be no command"' "$s"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd')
check "allow: a slip for a commit says it covers the commands a look line names too" 'has "$s" "SENT" && has "$s" "the project'"'"'s own commands that the list'"'"'s look line names"' "$s"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd depth')
check "allow: a command a look line names is asked for as one to look" 'has "$s" "look=depth" && has "$s" "LOOK"' "$s"
good; cp "$L" "$DH/deploy.list"; printf 'commands example-web\nask example-web call-log\nlook example-web depth\n' >> "$DH/deploy.list"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd call-log 10m')
check "allow: a command on an ask line is asked for as one, and the operator is told it only looks, is one run and is kept nowhere" 'has "$s" "SENT" && has "$s" "ask=call-log" && has "$s" "says only looks" && has "$s" "kept in no file" && has "$s" "however it ends" && has "$s" "that command and nothing else" && ! has "$s" "may change anything" && ! has "$s" "first minute"' "$s"
s=$(render eval 'deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd call 10m')
check "allow: a name that only begins like one on an ask line is not taken for it" 'has "$s" "own=call " && has "$s" "may change anything" && ! has "$s" "says only looks"' "$s"
# The operator names the values: they are shown before the touch, and go to the box as one word.
export ACROSS="$SCRATCH/across.args"
sent() { printf '%s\n' "$1" | sed -n 's/.*values=\([A-Za-z0-9+/=]*\).*/\1/p' | base64 -d 2>/dev/null || printf '%s\n' "$1" | sed -n 's/.*values=\([A-Za-z0-9+/=]*\).*/\1/p' | base64 -D; }
allowv='deploy_commit() { echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa first line"; }; vaulthelper_host() { echo 192.0.2.7; }; vault_admin() { echo "SENT $*"; }; a=(); while IFS= read -r l; do a+=("$l"); done < "$ACROSS"; deploy_allow "${a[@]}"'
printf '%s\n' example-web prd reindex index=users "name=Example Co" 10m > "$ACROSS"
s=$(render eval "$allowv")
check "allow: values named after the action are shown before the touch, as the only ones the run may have" 'has "$s" "ONLY WITH EXACTLY THESE VALUES" && has "$s" "    index=users" && has "$s" "    name=Example Co" && has "$s" "own=reindex" && ! has "$s" "name values after the action"' "$s"
check "and go to the box whole, a line each" '[ "$(sent "$s")" = "index=users
name=Example Co" ]' "$(sent "$s")"
printf '%s\n' example-web prd reindex > "$ACROSS"
s=$(render eval "$allowv")
check "allow: with no values named, none are sent, and the operator is told they can be" 'has "$s" "SENT" && ! has "$s" "values=" && has "$s" "name values after the action"' "$s"
while IFS= read -r bad; do
  printf '%s\n' example-web prd reindex "$bad" > "$ACROSS"
  s=$(render eval "$allowv")
  check "allow: refused before the touch: $bad" '! has "$s" "SENT"' "$s"
done <<'EOT'
index=--force
index=a;id
index=a  b
env=dev
Index=users
index=../x
index=_x
index=.x
index=/srv/x
index=x -y
index=x --force
index=x .y
action2=ok=no;
EOT
printf '%s\n' example-web prd reindex "index=$(printf 'a%.0s' $(seq 1 129))" > "$ACROSS"
s=$(render eval "$allowv")
check "allow: a value over 128 characters is refused before the touch" '! has "$s" "SENT"' "$s"
printf '%s\n' example-web prd reindex index=users > "$ACROSS"
s=$(LC_ALL=en_US.UTF-8 render eval "$allowv")
check "allow: what is shown does not say the login user chooses the values, when they are named" 'has "$s" "with the values named below and no others" && ! has "$s" "with the values it chooses"' "$s"
printf '%s\n' example-web prd reindex index=a index=b > "$ACROSS"
s=$(render eval "$allowv")
check "allow: a value named twice is refused before the touch" '! has "$s" "SENT" && has "$s" "named twice"' "$s"
printf '%s\n' example-web prd depth when=now > "$ACROSS"
s=$(render eval "$allowv")
check "allow: values are not named for a command that goes by the slip to look" '! has "$s" "SENT" && has "$s" "values are not named for it"' "$s"
printf '%s\n' example-web prd when=now > "$ACROSS"
s=$(render eval "$allowv")
check "allow: nor without an action" '! has "$s" "SENT" && has "$s" "values are named with an action"' "$s"
good; cp "$L" "$DH/deploy.list"; printf 'commands example-web\nstrict example-web reindex\n' >> "$DH/deploy.list"
printf '%s\n' example-web prd reindex > "$ACROSS"
s=$(render eval "$allowv")
check "allow: a strict action with no values named is refused before the touch, and told to name them" '! has "$s" "SENT" && has "$s" "has to name the values"' "$s"
printf '%s\n' example-web prd reindex index=users > "$ACROSS"
s=$(render eval "$allowv")
check "allow: with its values named it goes through" 'has "$s" "SENT" && has "$s" "own=reindex" && has "$s" "ONLY WITH EXACTLY THESE VALUES"' "$s"
good; cp "$L" "$DH/deploy.list"
s=$(render eval 'deploy_commit() { echo x; }; vault_admin() { echo "SENT $*"; }; deploy_allow example-web prd reindex')
check "allow: with no commands line, such a name is still refused before the touch" '! has "$s" "SENT" && has "$s" "is not an action of"' "$s"
# A value of several words crosses to the box as one word, and nothing a shell would act on crosses at all.
# (The words to pass are a line each in a file: what is tried here must not be read by this shell.)
across() { render eval 'vaulthelper_host() { echo 192.0.2.7; }; ssh_box() { shift; eval "set -- ${1#sudo -n /usr/local/sbin/devbox-deploy}"; printf "[%s]" "$@"; }; a=(); while IFS= read -r l; do a+=("$l"); done < "$ACROSS"; cmd_deploy "${a[@]}"'; }
export ACROSS="$SCRATCH/across.args"
printf '%s\n' example-web prd rename "name=Example Capital" org=first_last > "$ACROSS"
s=$(across)
check "a value of several words reaches the box as one argument" '[ "$s" = "[example-web][prd][rename][name=Example Capital][org=first_last]" ]' "$s"
while IFS= read -r bad; do
  printf '%s\n' example-web prd rename "$bad" > "$ACROSS"
  s=$(across)
  check "refused before anything is sent: $bad" 'has "$s" "bad argument" && ! has "$s" "[example-web]"' "$s"
done <<'EOT'
name=a;id
name=$(id)
name=a  b
--force
name=a`id`
name=a'b
name=a"b
EOT
# The list is read once for a command, and again when it has changed.
s=$(render eval 'deploy_list_prime; deploy_ask users | wc -l; printf "project example-two https://github.com/example/two.git\nenv example-two dev open\naction example-two status read x.sh\n" >> "$DEVBOX_HOME/deploy.list"; deploy_ask users | wc -l; echo "action nope x apply y.sh" >> "$DEVBOX_HOME/deploy.list"; deploy_ask users || echo REFUSED')
check "a list changed in the middle of a command is read again, and a bad one refused" '[ "$(printf "%s\n" "$s" | sed -n 1p | tr -d " ")" != "$(printf "%s\n" "$s" | sed -n 2p | tr -d " ")" ] && has "$s" "REFUSED"' "$s"
good; cp "$L" "$DH/deploy.list"
s=$(DEPLOY_LIST_TAG="$DH/deploy.list $(cksum < "$DH/deploy.list")" DEPLOY_LIST_ALL="users	forged row" render deploy_ask users)
check "an answer is never taken from the environment, though it names the list as it stands" '! has "$s" "forged" && has "$s" "example-web"' "$s"
PYC=$(mktemp -d); printf '#!/bin/sh\necho x >> "%s/n"\nexec "%s" "$@"\n' "$PYC" "$(command -v python3)" > "$PYC/python3"; chmod +x "$PYC/python3"
s=$(PATH="$PYC:$PATH" render eval 'deploy_list_prime; deploy_ask users >/dev/null; deploy_ask azure >/dev/null; deploy_ask extras >/dev/null; x=$(deploy_list); deploy_ask slips >/dev/null')
check "a command reads the list once, however often it asks" '[ "$(grep -c x "$PYC/n")" = 1 ]' "$(grep -c x "$PYC/n" 2>&1) $s"
rm -rf "$PYC"
good; cp "$L" "$DH/deploy.list"
rm -rf "$FB"
FB=$(mktemp -d); printf '#!/bin/sh\necho "$*" >> "%s/calls"\nexit 0\n' "$FB" > "$FB/az"; chmod +x "$FB/az"
printf 'azure example-web prd base Reader /subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/v\n' >> "$DH/deploy.list"
s=$(PATH="$FB:$PATH" render deploy_az_begin example-web prd)
check "setup leaves an Azure sign-in that was there already" 'has "$s" "leaves it signed in" && ! grep -q "^login" "$FB/calls"' "$s"
printf '#!/bin/sh\necho "$*" >> "%s/calls"\nexit 1\n' "$FB" > "$FB/az"; : > "$FB/calls"
s=$(PATH="$FB:$PATH" render deploy_az_begin example-web prd </dev/null)
check "with no terminal it does not try to sign in" '! grep -q "^login" "$FB/calls" && ! has "$s" "signing in"' "$s"
s=$(PATH="$FB:$PATH" render deploy_az_end)
check "and signs out of nothing it did not sign in to" '! grep -q "^logout" "$FB/calls"' "$s"
good; cp "$L" "$DH/deploy.list"
s=$(PATH="$FB:$PATH" render deploy_az_begin example-web prd); : > "$FB/calls" 2>/dev/null || true
check "a list with no azure lines asks nothing of az" '[ -z "$s" ]' "$s"

# The Azure step itself, against a stand-in az that keeps two directories apart: an app is
# made in the directory az is pointed at, and a right can be given only to an app of the
# directory its subscription is in.
echo "the Azure step of setup"
AZ=$(mktemp -d); SUBA=aaaaaaaa-1111-1111-1111-111111111111; SUBB=bbbbbbbb-2222-2222-2222-222222222222
cat > "$AZ/az" <<'EOT'
#!/bin/bash
S=$(dirname "$0")/state; mkdir -p "$S/apps" "$S/roles"; echo "$*" >> "$S/calls"
arg() { local want=$1; shift; while [ $# -gt 1 ]; do [ "$1" = "$want" ] && { printf '%s' "$2"; return; }; shift; done; }
tenant_of() { case "$1" in aaaa*) echo tenant-a ;; bbbb*) [ -f "$S/b-signed-out" ] && return 1; echo tenant-b ;; *) return 1 ;; esac; }
cur=$(cat "$S/current"); sub=$(arg --subscription "$@")
case "$1 $2" in
  "account show") case "$*" in *tenantId*) tenant_of "${sub:-$cur}" ;; *) echo "$cur" ;; esac ;;
  "account set") tenant_of "$sub" >/dev/null && echo "$sub" > "$S/current" ;;
  "account get-access-token") tenant_of "${sub:-$cur}" >/dev/null && echo soon ;;
  "ad signed-in-user") echo me ;;
  "ad app") case "$3" in
      list) n=$(arg --display-name "$@"); q=$(arg --query "$@")
            for f in "$S/apps/$(tenant_of "$cur").$n"*; do       # as az does: every name that begins with it
              [ -f "$f" ] || continue
              case "$q" in *"displayName=='$n'"*) [ "$f" = "$S/apps/$(tenant_of "$cur").$n" ] || [ -f "$S/same-name" ] || continue ;; esac
              cat "$f"
            done ;;
      create) n=$(arg --display-name "$@"); echo "app-of-$(tenant_of "$cur")" > "$S/apps/$(tenant_of "$cur").$n"; echo "app-of-$(tenant_of "$cur")" ;;
      credential) : ;;
    esac ;;
  "ad sp") [ "$3" = show ] && exit 1; id=$(arg --id "$@"); echo "oid-${id#app-of-}" ;;
  "role definition") f="$S/roles/$(tenant_of "$sub")"
    if [ "$3" = list ]; then if [ -f "$f" ]; then cat "$f"; else echo '[]'; fi
    else echo '[{"permissions":[{"actions":["Microsoft.KeyVault/vaults/read"],"dataActions":["Microsoft.KeyVault/vaults/secrets/getSecret/action","Microsoft.KeyVault/vaults/secrets/setSecret/action","Microsoft.KeyVault/vaults/secrets/readMetadata/action"],"notActions":[],"notDataActions":[]}]}]' > "$f"; fi ;;
  "role assignment") case "$3" in
      create) o=$(arg --assignee-object-id "$@"); sc=$(arg --scope "$@"); t=$(tenant_of "$(printf '%s' "$sc" | cut -d/ -f3)")
        [ "$o" = "oid-$t" ] || { echo "principal $o is not of this directory" >&2; exit 1; }
        grep -q "^$(arg --role "$@")	$sc	" "$S/given" 2>/dev/null || printf '%s\t%s\tid-%s\n' "$(arg --role "$@")" "$sc" "$RANDOM" >> "$S/given" ;;
      list) cat "$S/given" 2>/dev/null ;;
      delete) id=$(arg --ids "$@"); grep -v "	$id\$" "$S/given" > "$S/given.new"; mv "$S/given.new" "$S/given" ;;
    esac ;;
esac
EOT
chmod +x "$AZ/az"
VB=/subscriptions/$SUBB/resourceGroups/rg-example/providers/Microsoft.KeyVault/vaults/kv-example
good; cp "$L" "$DH/deploy.list"
printf 'azure example-web prd change Devbox_Secrets_Push %s\nazure example-web prd change Key_Vault_Reader %s/keys/example-key\n' "$VB" "$VB" >> "$DH/deploy.list"
azure() { # $1 = what is typed at the question, then prune or nothing
  printf '%s\n' "$1" | PATH="$AZ:$PATH" render eval "deploy_at_terminal() { :; }; sleep() { :; }; deploy_azure_apply example-web prd change /dev/null ${2:-0}"
}
az_reset() { rm -rf "$AZ/state"; mkdir -p "$AZ/state/apps"; echo "$SUBA" > "$AZ/state/current"; }
az_reset; s=$(azure yes); rc=$?
check "with az on another directory, the app is made in the subscription's own" '[ $rc -eq 0 ] && [ -f "$AZ/state/apps/tenant-b.devbox-deploy-example-web-prd-change" ] && [ -z "$(ls "$AZ/state/apps" | grep tenant-a)" ]' "$s"
check "it is given the list's rights, and the role is made there" '[ "$(grep -c . "$AZ/state/given")" = 2 ] && [ -f "$AZ/state/roles/tenant-b" ] && has "$s" "made the role"' "$s"
check "its last line is the app, the directory and the subscription" '[ "$(printf "%s\n" "$s" | tail -1)" = "app-of-tenant-b tenant-b $SUBB" ]' "$(printf '%s\n' "$s" | tail -1)"
check "and az is pointed back where it was" '[ "$(cat "$AZ/state/current")" = "$SUBA" ] && has "$s" "goes back to $SUBA"' "$(cat "$AZ/state/current")"
: > "$AZ/state/calls"; s=$(azure yes); rc=$?
check "a second run makes neither the app nor the role again" '[ $rc -eq 0 ] && has "$s" "exists" && ! grep -q "^ad app create" "$AZ/state/calls" && ! grep -q "^role definition create" "$AZ/state/calls"' "$s"
az_reset; echo app-of-another > "$AZ/state/apps/tenant-b.devbox-deploy-example-web-prd-change2"; s=$(azure yes); rc=$?
check "an app whose name only begins the same is not taken for this login's: its own is made" '[ $rc -eq 0 ] && grep -q "^ad app create" "$AZ/state/calls" && [ "$(printf "%s\n" "$s" | tail -1)" = "app-of-tenant-b tenant-b $SUBB" ] && ! grep -q "credential reset --id app-of-another" "$AZ/state/calls"' "$s"
az_reset; echo app-of-tenant-b > "$AZ/state/apps/tenant-b.devbox-deploy-example-web-prd-change"; echo app-of-another > "$AZ/state/apps/tenant-b.devbox-deploy-example-web-prd-changeX"; : > "$AZ/state/same-name"; s=$(azure yes); rc=$?
check "two apps of this login's name are refused, and nothing is given" '[ $rc -ne 0 ] && has "$s" "more than one app named" && [ ! -f "$AZ/state/given" ]' "$s"
check "and az is pointed back after that refusal too" '[ "$(cat "$AZ/state/current")" = "$SUBA" ]' "$(cat "$AZ/state/current")"
az_reset; : > "$AZ/state/calls"; s=$(azure no); rc=$?
check "answered with anything but yes, nothing is made" '[ $rc -ne 0 ] && has "$s" "Azure is as it was" && [ -z "$(ls "$AZ/state/apps")" ] && [ ! -f "$AZ/state/given" ]' "$s"
check "and az is pointed back all the same" '[ "$(cat "$AZ/state/current")" = "$SUBA" ]' "$(cat "$AZ/state/current")"
az_reset; echo "$SUBB" > "$AZ/state/current"; : > "$AZ/state/calls"; s=$(azure yes); rc=$?
check "with az on the right directory already, it is not moved" '[ $rc -eq 0 ] && ! grep -q "^account set" "$AZ/state/calls" && [ "$(cat "$AZ/state/current")" = "$SUBB" ]' "$s"
az_reset; s=$(printf 'yes\n' | PATH="$AZ:$PATH" render deploy_azure_apply example-web prd change /dev/null 0); rc=$?
check "with no terminal to confirm at, nothing is made" '[ $rc -ne 0 ] && has "$s" "confirmed at a terminal" && [ -z "$(ls "$AZ/state/apps")" ] && [ "$(cat "$AZ/state/current")" = "$SUBA" ]' "$s"
az_reset; : > "$AZ/state/b-signed-out"; s=$(azure yes); rc=$?
check "not signed in to the subscription: it stops, says how to sign in, and makes nothing" '[ $rc -eq 4 ] && has "$s" "az login" && [ -z "$(ls "$AZ/state/apps")" ] && [ "$(cat "$AZ/state/current")" = "$SUBA" ]' "rc=$rc $s"
az_reset; mkdir -p "$AZ/state/roles"; echo '[{"permissions":[{"actions":["*"],"dataActions":[],"notActions":[],"notDataActions":[]}]}]' > "$AZ/state/roles/tenant-b"; s=$(azure yes); rc=$?
check "a role of that name that allows something else is not given" '[ $rc -ne 0 ] && has "$s" "is not this tool" && [ ! -f "$AZ/state/given" ]' "$s"
az_reset; azure yes >/dev/null; printf 'Owner\t/subscriptions/%s\tid-extra\n' "$SUBB" >> "$AZ/state/given"
s=$(azure yes); rc=$?
check "a right the list does not name is said, and left" '[ $rc -eq 0 ] && has "$s" "it also has" && grep -q "id-extra" "$AZ/state/given"' "$s"
s=$(azure yes 1); rc=$?
check "and with prune it is taken away, the list's own kept" '[ $rc -eq 0 ] && ! grep -q "id-extra" "$AZ/state/given" && [ "$(grep -c . "$AZ/state/given")" = 2 ]' "$s $(cat "$AZ/state/given")"
rm -rf "$AZ"; good; cp "$L" "$DH/deploy.list"
rm -rf "$FB"
s=$(render deploy_credential example-web prd admin); rc=$?
check "an unknown login level is refused" '[ $rc -ne 0 ] && has "$s" "base|change"' "$s"
s=$(render deploy_credential example-web prd full); rc=$?
check "a missing login folder is reported" '[ $rc -ne 0 ] && has "$s" "no login folder"' "$s"
mkdir -p "$DH/deploy-cred/example-web/prd/full/home"; ln -s /etc/passwd "$DH/deploy-cred/example-web/prd/full/home/x"
s=$(render deploy_credential example-web prd full); rc=$?
check "a login folder holding a link outside repo/ is refused" '[ $rc -ne 0 ] && has "$s" "holds a link outside repo/"' "$s"
check "a login folder under its earlier name takes the new one" '[ -d "$DH/deploy-cred/example-web/prd/change/home" ] && [ ! -e "$DH/deploy-cred/example-web/prd/full" ]'
rm "$DH/deploy-cred/example-web/prd/change/home/x"; mkdir -p "$DH/deploy-cred/example-web/prd/change/repo"; ln -s /no/such/file "$DH/deploy-cred/example-web/prd/change/repo/x"
s=$(render deploy_credential example-web prd change); rc=$?
check "a settings link that leads nowhere is refused" '[ $rc -ne 0 ] && has "$s" "does not lead to a file"' "$s"

echo "settings kept by name"
M="$DH/secrets/example-web"; mkdir -p "$M"
printf '# facts\nENV=prd\nexport VAULT="kv-example"\n  SITE_HOST=example.test # note\nPLATFORM_TOKEN=fake-token-000000\nNOTE="first\nsecond"\nENVX=no\n' > "$M/provision.prd"
keepl() { render deploy_keep_lines "$M/provision.prd" "$1"; }
s=$(keepl ENV,VAULT,SITE_HOST); rc=$?
check "a master holding a value over several lines is refused whole, kept or not, by line number" '[ $rc -ne 0 ] && has "$s" "a value runs past line 6" && ! has "$s" "ENV=prd" && ! has "$s" "NOTE"' "$s"
printf '# facts\nENV=old\nexport VAULT="kv-example" # the vault\n  SITE_HOST=example.test # note\nPLATFORM_TOKEN=fake-token-000000\nENV=prd\nENVX=no\n' > "$M/provision.prd"
s=$(keepl ENV,VAULT,SITE_HOST); rc=$?
check "each named setting is one line NAME=value, from its last line, with no comment" '[ $rc -eq 0 ] && [ "$s" = "$(printf "ENV=prd\nexport VAULT=\"kv-example\"\nSITE_HOST=example.test")" ]' "$s"
check "a setting whose name only begins the same is not taken" '! has "$s" "ENVX"'
s=$(keepl ENV,NOPE); rc=$?
check "a name the master does not set is refused, by name, and nothing is printed" '[ $rc -ne 0 ] && has "$s" "sets none of: NOPE" && ! has "$s" "ENV=prd"' "$s"
keepf() { printf "$1" > "$SCRATCH/km"; render deploy_keep_lines "$SCRATCH/km" "$2"; }
for c in 'export ENV=prd PLATFORM_TOKEN=fake\n' 'ENV=prd; PLATFORM_TOKEN=fake\n' 'ENV=prd|x\n' 'ENV="a" "b"\n' 'ENV=$(x)\n'; do
  s=$(keepf "$c" ENV); rc=$?
  check "more than one value on a kept line is refused: $(printf '%s' "$c" | cut -c1-24)" '[ $rc -ne 0 ] && { has "$s" "holds more than one" || has "$s" "no command or shell expansion"; } && ! has "$s" "fake" && ! has "$s" "ENV="' "$s"
done
s=$(keepf 'ENV=prd # was PLATFORM_TOKEN=fake\n' ENV); rc=$?
check "what follows the value as a comment is dropped" '[ $rc -eq 0 ] && [ "$s" = "ENV=prd" ]' "$s"
s=$(keepf 'ENV=prd\rPLATFORM_TOKEN=fake\rX=1\n' ENV); rc=$?
check "a file whose lines end in a bare carriage return is refused" '[ $rc -ne 0 ] && has "$s" "carriage return" && ! has "$s" "fake"' "$s"
for c in 'PLATFORM_TOKEN="fake\nENV=inside"\nENV=real\n' 'ENV=a\\\nPLATFORM_TOKEN=fake\n' 'T=$(cat\nENV=x)\nENV=real\n' 'T=a"b\nENV=x"\nENV=real\n'; do
  s=$(keepf "$c" ENV); rc=$?
  check "a line inside another value cannot pass for a setting: $(printf '%s' "$c" | cut -c1-20)" '[ $rc -ne 0 ] && { has "$s" "runs past line" || has "$s" "no command or shell expansion"; } && ! has "$s" "ENV="' "$s"
done
for c in 'T+="a\nENV=x"\nB=1\n' 'readonly T="a\nENV=x"\n' 'my.key="a\nENV=x"\n' '\357\273\277T="a\nENV=x"\n' 'T=`a\nENV=x`\n' 'T=(\nENV=x\n)\n' 'T=#"a\nENV=x"\n' 'declare -x T=1\nENV=x\n'; do
  s=$(keepf "$c" ENV); rc=$?
  check "a master with a line of another shape is refused whole: $(printf '%s' "$c" | tr -d '\357\273\277' | cut -c1-14)" '[ $rc -ne 0 ] && ! has "$s" "ENV="' "$s"
done
for c in 'ENV=prd\013PLATFORM_TOKEN=fake\n' 'ENV=prd\014PLATFORM_TOKEN=fake\n' 'ENV=prd\302\240#PLATFORM_TOKEN=fake\n' 'ENV="a\tb"\n'; do
  s=$(keepf "$c" ENV); rc=$?
  check "a kept value holding a character that is not plain text is refused" '[ $rc -ne 0 ] && has "$s" "line 1 holds more than one plain value" && ! has "$s" "fake"' "$s"
done
s=$(keepf 'K="MIIfake\nLASTFAKEBASE64=="\nENV=x\n' ENV); rc=$?
check "what it says of a refused master is line numbers, never a piece of a value" '[ $rc -ne 0 ] && ! has "$s" "LASTFAKE" && ! has "$s" "MIIfake"' "$s"
s=$(keepf 'ENV=it#s\r\nA=\047q q\047\r\nB=\n' ENV,A,B); rc=$?
check "plain, quoted and empty values pass, and a line ending of Windows is not kept" '[ $rc -eq 0 ] && [ "$s" = "$(printf "ENV=it#s\nA=\047q q\047\nB=")" ]' "$s"
good; printf 'settings example-web prd base deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV,VAULT\nsettings example-web prd base deploy/config/whole secrets/example-web/plain.prd\n' >> "$L"; cp "$L" "$DH/deploy.list"; printf 'REGION=example\n' > "$M/plain.prd"
setup_stub() { HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"; . "$SCRIPT_DIR/lib/setup.sh"; . "$SCRIPT_DIR/lib/secretsdir.sh"
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"; . "$SCRIPT_DIR/lib/deploycmd.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; . "$SCRIPT_DIR/os/linux.sh"
    vaulthelper_host() { echo box.example; }; admin_stale() { return 0; }; admin_configure() { echo "configured"; }; secrets_need_open() { :; }
    box_root() { echo "sent to $1:"; cat; }
    "$@"' _ "$@" 2>&1; }
packed() { printf '%s\n' "$1" | awk '/^DEVBOX_DEPLOY_CRED$/ { exit } f { print } /DEVBOX_DEPLOY_CRED.$/ { f = 1 }' | base64 -d 2>/dev/null | tar -xOf - "$2" 2>/dev/null; }
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
K="$DH/deploy-cred/.kept/example-web/prd/base/deploy/config/.env.provision.prd"; R="$DH/deploy-cred/example-web/prd/base/repo/deploy/config"
check "setup delivers a login whose kept file holds those settings alone" '[ $rc -eq 0 ] && has "$s" "delivering the '"'"'base'"'"' login" && [ "$(packed "$s" repo/deploy/config/.env.provision.prd)" = "$(printf "ENV=prd\nexport VAULT=\"kv-example\"")" ]' "$s"
check "nothing else of that master is anywhere in what is sent" 'has "$s" "sent to" && ! printf "%s\n" "$s" | awk "/^DEVBOX_DEPLOY_CRED\$/ { exit } f { print } /DEVBOX_DEPLOY_CRED.\$/ { f = 1 }" | base64 -d 2>/dev/null | LC_ALL=C grep -aq "PLATFORM_TOKEN\|SITE_HOST\|fake-token"'
check "the copy is kept beside the login folders, for the owner alone, and the master is as it was" '[ -L "$R/.env.provision.prd" ] && [ "$(readlink "$R/.env.provision.prd")" = "$K" ] && [ "$(stat -c %a "$K" 2>/dev/null || stat -f %Lp "$K")" = 600 ] && grep -q PLATFORM_TOKEN "$M/provision.prd"'
check "a line without keep= still leads to its whole master" '[ "$(readlink "$R/whole")" = "$DH/secrets/example-web/plain.prd" ]'
check "setup says how many settings went, never a value" 'has "$s" "2 setting(s) of secrets/example-web/provision.prd" && ! has "$(printf "%s" "$s" | grep -v "^[A-Za-z0-9+/=]*$")" "kv-example"' "$s"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "it is made anew each time, with no complaint about its own copy" '[ $rc -eq 0 ] && [ -f "$K" ]' "$s"
# the older command, with a link left from before keep= was written
rm -f "$R/.env.provision.prd"; ln -s "$M/provision.prd" "$R/.env.provision.prd"
s=$(setup_stub deploy_credential example-web prd base); rc=$?
check "the delivery command follows the list too: a link to the whole master is not sent as it is" '[ $rc -eq 0 ] && [ "$(packed "$s" repo/deploy/config/.env.provision.prd)" = "$(printf "ENV=prd\nexport VAULT=\"kv-example\"")" ]' "$s"
good; printf 'settings example-web prd base deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV\nsettings example-web prd change deploy/config/more secrets/example-web/provision.prd keep=ENV,GONE\n' >> "$L"; cp "$L" "$DH/deploy.list"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "a missing name, in either login, stops setup before anything is changed or sent" '[ $rc -ne 0 ] && has "$s" "sets none of: GONE" && has "$s" "nothing was changed" && ! has "$s" "sent to" && ! has "$s" "configured"' "$s"
check "and the copy made before is left as it was" '[ "$(cat "$K")" = "$(printf "ENV=prd\nexport VAULT=\"kv-example\"")" ]'
# a list that does not pass, with a link to the whole master left from before
good; printf 'settings example-web prd base deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV, VAULT\n' >> "$L"; cp "$L" "$DH/deploy.list"
rm -f "$R/.env.provision.prd"; ln -s "$M/provision.prd" "$R/.env.provision.prd"
s=$(setup_stub deploy_credential example-web prd base); rc=$?
check "with a list that does not pass, the delivery command sends nothing" '[ $rc -ne 0 ] && ! has "$s" "sent to" && has "$s" "invalid deploy list"' "$s"
# a folder made by hand, for a login the list gives no settings
HM="$DH/deploy-cred/example-web/prd/change/repo"; rm -rf "$HM"; mkdir -p "$HM"; printf 'A=1\n' > "$SCRATCH/hand"; ln -s "$SCRATCH/hand" "$HM/byhand"
good; printf 'settings example-web prd base deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV\n' >> "$L"; cp "$L" "$DH/deploy.list"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "setup goes through, the box first" '[ $rc -eq 0 ] && has "$s" "configured"' "$s"
check "a link put by hand in a login the list gives no settings is left alone, and nothing is taken off the box for it" '[ -L "$HM/byhand" ] && ! has "$s" "\$d/repo"' "$s"
s=$(setup_stub deploy_credential example-web prd change); rc=$?
check "and the delivery command still sends it" '[ $rc -eq 0 ] && [ "$(packed "$s" repo/byhand)" = "A=1" ]' "$s"
rm -rf "$DH/deploy-cred/example-web/prd/change"
# the line moves to the other login
good; printf 'settings example-web prd change deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV\n' >> "$L"; cp "$L" "$DH/deploy.list"
s=$(HOME="$H" DEVBOX_CONF="$CONF" DEVBOX_PROFILE=example SCRIPT_DIR="$ROOT/deploy" bash -c '
    set -euo pipefail
    . "$SCRIPT_DIR/lib/common.sh"; . "$SCRIPT_DIR/lib/setup.sh"; . "$SCRIPT_DIR/lib/secretsdir.sh"
    . "$SCRIPT_DIR/lib/vaultlock.sh"; . "$SCRIPT_DIR/lib/vaulthelper.sh"; . "$SCRIPT_DIR/lib/deploycmd.sh"
    DEVBOX_PROFILE=example; CONF=$DEVBOX_CONF; load_conf; . "$SCRIPT_DIR/os/linux.sh"
    vaulthelper_host() { echo box.example; }; admin_stale() { return 1; }; secrets_need_open() { :; }
    box_root() { cat >/dev/null; echo "the box could not be reached"; return 1; }
    deploy_setup_run example-web prd' 2>&1); rc=$?
check "when taking the old files off the box fails, setup fails" '[ $rc -ne 0 ] && has "$s" "run this again"' "$s"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "and the next setup tries again: a login the list gives no settings any more has its delivered ones taken off the box" '[ $rc -eq 0 ] && has "$s" "rm -rf \"\$d/repo\"" && has "$s" "cred/example-web/prd/base" && [ ! -e "$K" ] && [ ! -e "$R/.env.provision.prd" ]' "$s"
check "and the other login gets its own" 'has "$s" "delivering the '"'"'change'"'"' login"' "$s"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "once the box has dropped them, it is not asked again" '[ $rc -eq 0 ] && ! has "$s" "\$d/repo"' "$s"
# the project's only line goes
good; cp "$L" "$DH/deploy.list"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "taking the last line of all away still takes the delivered file off the box" '[ $rc -eq 0 ] && has "$s" "cred/example-web/prd/change" && has "$s" "\$d/repo"' "$s"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "after which there is nothing for setup to do" '[ $rc -ne 0 ] && has "$s" "no github, azure or settings lines"' "$s"
# links from a setup older than the record, for a login the list now gives nothing
good; printf 'settings example-web prd change deploy/config/x secrets/example-web/provision.prd keep=ENV\n' >> "$L"; cp "$L" "$DH/deploy.list"
rm -rf "$DH/deploy-cred/.made" "$DH/deploy-cred/example-web"; mkdir -p "$R"; ln -s "$M/provision.prd" "$R/.env.provision.prd"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "links the list does not name, in a login it gives nothing, are pointed out, with the command that takes them away" '[ $rc -eq 0 ] && has "$s" "holds links the deploy list does not name" && has "$s" "deploy setup example-web prd prune" && [ -L "$R/.env.provision.prd" ] && ! has "$s" "/etc/devbox/deploy/cred/example-web/prd/base"' "$s"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "with prune they go, and the box drops what it had for that login" '[ $rc -eq 0 ] && [ ! -e "$R/.env.provision.prd" ] && has "$s" "/etc/devbox/deploy/cred/example-web/prd/base" && has "$s" "\$d/repo" && [ ! -e "$DH/deploy-cred/.made/example-web/prd/base" ]' "$s"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "a later prune, with no trace left here, still tells the box to drop that login's settings" '[ $rc -eq 0 ] && has "$s" "/etc/devbox/deploy/cred/example-web/prd/base" && has "$s" "\$d/repo" && ! has "$s" "cred/example-web/prd/change'"'"'"' "$s"
# a record, and a link beside it that nobody recorded
mkdir -p "$R" "$DH/deploy-cred/.made/example-web/prd"; ln -s "$M/provision.prd" "$R/a"; ln -s "$M/provision.prd" "$R/b"; printf 'deploy/config/a\n' > "$DH/deploy-cred/.made/example-web/prd/base"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "prune takes the links nobody recorded along with the recorded ones" '[ $rc -eq 0 ] && [ ! -e "$R/a" ] && [ ! -e "$R/b" ] && [ ! -e "$DH/deploy-cred/.made/example-web/prd/base" ]' "$s"
mkdir -p "$R"; ln -s "$M/provision.prd" "$R/a"; printf 'GH=1\n' > "$DH/deploy-cred/example-web/prd/base/env"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "a login that also has an env file is sent again without them" '[ $rc -eq 0 ] && [ ! -e "$R/a" ] && has "$s" "delivering the '"'"'base'"'"' login" && [ -z "$(packed "$s" repo/deploy/config/a)" ] && [ "$(packed "$s" env)" = "GH=1" ]' "$s"
rm -f "$DH/deploy-cred/example-web/prd/base/env"
rm -rf "$DH/deploy-cred/example-web/prd/base" "$DH/deploy-cred/.made"; mkdir -p "$R"; printf 'A=1\n' > "$R/byhand"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "prune does not drop a repo/ of real files put there by hand: it is sent again" '[ $rc -eq 0 ] && [ -f "$R/byhand" ] && [ "$(packed "$s" repo/deploy/config/byhand)" = "A=1" ] && ! has "$s" "cred/example-web/prd/base'"'"'"' "$s"
rm -rf "$DH/deploy-cred/example-web/prd/base" "$DH/deploy-cred/.made"; mkdir -p "$R"; ln -s "$M/provision.prd" "$R/a"
mkdir -p "$SCRATCH/elsewhere"; rm -rf "$DH/deploy-cred/example-web/prd/change"; mkdir -p "$DH/deploy-cred/example-web/prd/change"; ln -s "$SCRATCH/elsewhere" "$DH/deploy-cred/example-web/prd/change/repo"
s=$(setup_stub deploy_setup_run example-web prd prune); rc=$?
check "a refusal for one login leaves no record behind for the other" '[ $rc -ne 0 ] && has "$s" "is itself a link" && [ ! -e "$DH/deploy-cred/.made/example-web/prd/base" ] && [ -L "$R/a" ] && ! has "$s" "sent to"' "$s"
rm -rf "$DH/deploy-cred/example-web/prd/change" "$DH/deploy-cred/example-web/prd/base"
setup_stub deploy_setup_run example-web prd >/dev/null   # the change login as the list has it, again
s=$(setup_stub deploy_setup_run Example-Web prd prune); rc=$?
check "a project named with other capitals, or not in the list, is refused before anything is touched" '[ $rc -ne 0 ] && has "$s" "names are matched exactly" && ! has "$s" "sent to" && ! has "$s" "configured"' "$s"
s=$(setup_stub deploy_credential Example-Web prd change); rc=$?
check "the delivery command refuses such a name too, with this project's record untouched" '[ $rc -ne 0 ] && has "$s" "names are matched exactly" && ! has "$s" "sent to" && [ -f "$DH/deploy-cred/.made/example-web/prd/change" ]' "$s"
s=$(setup_stub deploy_setup_run no-such prd prune); rc=$?
check "prune for a project the list does not have changes nothing" '[ $rc -ne 0 ] && ! has "$s" "sent to"' "$s"
mv "$DH/deploy.list" "$DH/deploy.list.away"
s=$(setup_stub deploy_credential example-web prd change); rc=$?
check "with no list where one made this login's settings, the delivery command sends nothing" '[ $rc -ne 0 ] && has "$s" "nothing is sent without it" && ! has "$s" "sent to"' "$s"
mv "$DH/deploy.list.away" "$DH/deploy.list"
rm -rf "$DH/deploy-cred/example-web/prd/base"
rm -rf "$DH/deploy-cred/example-web/prd/change" "$DH/deploy-cred/.made" "$DH/deploy-cred/.kept"; mkdir -p "$DH/deploy-cred/example-web/prd/full/repo/deploy"; printf 'A=1\n' > "$DH/deploy-cred/example-web/prd/full/repo/deploy/real"
s=$(setup_stub deploy_setup_run example-web prd); rc=$?
check "a real file in a repo/ that setup would make anew, under the login's earlier name too, stops it before anything is changed" '[ $rc -ne 0 ] && has "$s" "holds real files" && ! has "$s" "configured" && ! has "$s" "sent to"' "$s"
rm -rf "$DH/deploy-cred/example-web"
s=$(keepf 'T="$(echo "\nENV=x\nB=")"\n' ENV); rc=$?
check "a command inside a value is not a plain line" '[ $rc -ne 0 ] && ! has "$s" "ENV="' "$s"
printf 'T=a\000"\nENV=x\nB=\000"\n' > "$SCRATCH/km"; s=$(render deploy_keep_lines "$SCRATCH/km" ENV); rc=$?
check "nor is a master with a NUL byte" '[ $rc -ne 0 ] && has "$s" "NUL" && ! has "$s" "ENV="' "$s"
good; printf 'settings example-web prd base a/b secrets/example-web/provision.prd keep=ENV\nsettings example-web prd change c/d secrets/example-web/provision.prd\n' >> "$L"; chk
check "one master is not named trimmed on one line and whole on another" '[ $rc -ne 0 ] && has "$out" "whole on another"' "$out"
good; printf 'settings example-web prd base a/b secrets/example-web/provision.prd keep=ENV\nsettings example-web prd change c/d secrets/example-web/Provision.prd\n' >> "$L"; chk
check "nor under another spelling in capitals" '[ $rc -ne 0 ] && has "$out" "whole on another"' "$out"
good; printf 'settings example-web prd base a/b secrets/example-web/provision.prd keep=ENV\nsettings example-web prd change c/d secrets/example-web/provision.prd keep=ENV,VAULT\n' >> "$L"; chk
check "one master may be trimmed two ways for two logins" '[ $rc -eq 0 ]' "$out"
for c in 'T=${X:-\nENV=x\nB=}\n' "T=\$'x\\\\'\nENV=x\nB=' '\n"; do
  s=$(keepf "$c" ENV); rc=$?
  check "a value with a shell expansion in it is not a plain line" '[ $rc -ne 0 ] && ! has "$s" "ENV="' "$s"
done
good; printf 'settings example-web prd base a/b secrets/example-web/provision.prd keep=ENV\nsettings example-web prd change a/b secrets/example-web/provision.prd\n' >> "$L"; chk
check "one place in the copy is not given twice, by either login" '[ $rc -ne 0 ] && has "$out" "twice"' "$out"
good; printf 'settings example-web prd base a/b secrets/example-web/provision.prd\nsettings example-web prd base a/B/c secrets/example-web/provision.prd\n' >> "$L"; chk
check "nor a path inside another, capitals aside" '[ $rc -ne 0 ] && has "$out" "inside another"' "$out"

echo
echo "deploycmd: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
