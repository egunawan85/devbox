# deploy/ — DigitalOcean devbox provisioning

Stands up a Linux **devbox** on DigitalOcean and installs the `claude-config/`
payload onto it. Tooling: `doctl` + `cloud-init` + a bash CLI — **no Terraform, no
state file** (DigitalOcean itself is the source of truth). Contract:
[../docs/devbox.spec.md](../docs/devbox.spec.md).

## Files

| File | What |
|---|---|
| `devbox` | Operator CLI: `setup` / `up` / `configure` / `ssh` / `status` / `render` / `down`. |
| `install.sh` | Symlinks `devbox` onto your `PATH` (one-time, so you can run bare `devbox`). `devbox setup` runs it. |
| `cloud-init.yaml` | First-boot template: creates the user, hardens SSH, installs the toolchain. |
| `cloud-init.appliance.yaml` | First-boot template for a credential-free Linux appliance (`CREDENTIAL_FREE=1`): SSH hardening, git, rsync, Node + corepack — no Claude Code, gh or vault. |
| `shell/agent-sock.sh` | Sourced by the box's `~/.bashrc`: one lasting path for the forwarded SSH agent (see "The forwarded agent, across reconnects"). |
| `shell/install-agent-sock.sh` | Adds that line to `~/.bashrc`, once. Run on the box by `configure`. |
| `azure/idle-monitor.sh` | The Linux appliance's self-deallocation watcher (the Windows one is `azure/idle-monitor.ps1`). |
| `targets/*.conf.example` | Per-profile config templates — copy to `targets/<profile>.conf` (gitignored) and edit. |

## Profiles

| Profile | Provider / OS | Role | Driven by |
|---|---|---|---|
| `default` | DigitalOcean / Ubuntu | Workspace: the Linux devbox. | `devbox ssh` |
| `rg` | Azure / Windows Server | Workspace: a Windows devbox with the .NET build stack. | `devbox -p rg ssh` |
| `win-test` | Azure / Windows Server | Test appliance for Windows-only suites; off unless a run is happening. | `/win-test` |
| `lin-test`, `lin-test-2` | Azure / Ubuntu | Credential-free test appliances for a project's full check, alike; each off unless a run is on it. | `/lin-test` |

## One-time setup

One command, from a fresh clone:

```sh
git clone git@github.com:egunawan85/devbox.git && devbox/deploy/devbox setup
```

`devbox setup` walks the steps below in order. For each it first looks at what is
already there: a step that is done is reported `ok` and left alone, a missing one is
done after you answer `y` (`done`), and one it cannot do for you is a `todo` with the
command to run. Run it again as often as you like — a second run reports `ok`
throughout and changes nothing. It never creates or contacts a box (that is `devbox up`),
never replaces a file that exists, and never reads a secret or key file: only whether
it is there, and its mode.

```sh
devbox setup            # ask before each change
devbox setup --yes      # make every change without asking
devbox setup --check    # change nothing, ask nothing: report what a run would do
```

What it covers (`-p <profile>` sets up another profile's config the same way):

1. **The CLI on your `PATH`** — `deploy/install.sh` symlinks `deploy/devbox` into a
   writable PATH dir (prefers `~/.local/bin`; `deploy/install.sh --uninstall` removes
   it). The CLI resolves the symlink, so it still reads `deploy/targets/` from the repo.
   A `devbox` on PATH from another checkout is reported and left alone.
2. **The config** — `deploy/targets/default.conf`, copied from its example when missing,
   with `SSH_PUBKEY_FILES` set to your public key (it asks which, when `~/.ssh` has
   several). Review it before `devbox up`; add your desktop's key there too.
3. **Tools** — `ssh`, `ssh-keygen`, `jq`, and the provider CLI (`doctl`, or `az` for an
   Azure profile). A missing one is installed with `brew` after you agree.
4. **Provider login** — `doctl auth init` (or `az login`), started only on a terminal.
5. **Your key in the SSH agent** — the box reuses it via agent forwarding for git;
   nothing is stored on the box.
6. **The secrets home** — `~/.config/devbox/<profile>/` and its `secrets/` folder,
   created owner-only when missing. What goes in them is yours to restore on a new
   machine: the `<project>.env` files, `secrets.map`, and — for a box that already
   exists — its `vault-keys.json`.

7. **The admin user's security keys** (Linux workspace profiles) — makes one key file
   per security key and adds `ADMIN_USER` / `ADMIN_PUBKEY_FILES` to the config. Needs a
   terminal and you: see [Admin user](#admin-user-ghost).
8. **The box, only when asked** — when this run changed something the box has to learn
   and a box exists, setup asks whether to run `devbox configure` now. `--yes` does not
   answer that; `devbox setup --configure` does. It never creates a box.

Regression suite: `tests/setup.test.sh` (a scratch home and stand-in tools; touches
nothing of yours).

## Usage

**One command does everything:**

```sh
devbox up         # provision + configure + vault (init/unseal) + load all secrets
```

`up` is idempotent — run it again any time to re-converge (re-configure, re-unseal a
rebooted vault, re-load secrets). The rest are for granular control / day-to-day:

```sh
devbox ssh        # connect (agent-forwarded)
devbox status     # show the droplet
devbox configure  # re-install config only (existing box): the login user's part — repo, Claude config, shell setup
devbox configure --admin  # ...and the root-owned part too
devbox admin configure    # the root-owned part alone (system packages, the admin user)
devbox render     # print the rendered cloud-init — no API calls (safe to inspect)
devbox doctor     # check operator prereqs (machine identity, provider CLI/auth) — read-only
devbox toolchain  # re-converge the test prerequisites (Docker + Playwright libs + AppArmor grant); `up` runs it too
devbox vault up        # bring the vault to ready (start + init/unseal as needed)
devbox vault load myapp # (re)push one project's ~/.config/devbox/<profile>/secrets/myapp.env
devbox vault refresh myapp # load + re-materialize into a live session (no re-login)
devbox vault entries       # the names of what the box's vault holds (names only)
devbox vault forget myapp  # take an entry out of the box's vault, once its file is gone from here
devbox vault forget --no-file  # the same for every entry with no file here: shown first, removed on a typed yes
devbox vault status    # initialized / sealed?
devbox down       # destroy droplet + firewall
```

## Windows / Azure (the `windows` profile)

The same CLI provisions a **Windows Server 2022 build box on Azure** for the classic
.NET-Framework repos (MSBuild + SQL Server Express + the OpenBao vault). Select it with
`-p rg` (or `DEVBOX_PROFILE=rg`); it reads `targets/rg.conf` instead of
`targets/default.conf`. The default profile is unchanged — the two coexist on one laptop.

One-time setup:

1. `az login` once on the **operator** machine (browser, or `az login --use-device-code`). The
   subscription is pinned per-profile in `targets/rg.conf` (`SUBSCRIPTION_ID`), so it never
   depends on the globally-active subscription.

   **`[WinError 5]` DPAPI token-cache failure** (the CLI can't encrypt its MSAL token cache and
   `az login` dies with "Encryption failed: [WinError 5] ... Consider disable encryption") shows
   up in two places, each handled automatically:
   - **On the devbox itself** (you `az login` over SSH on the Windows box): `configure`/`up`
     sets `AZURE_CORE_ENCRYPT_TOKEN_CACHE=false` (User scope) on the box every run, so a fresh
     SSH session's `az login` just works. Nothing to do — re-run `devbox -p rg up`.
   - **On a Windows operator machine**: the provider sets the same env var in-process and
     persists `core.encrypt_token_cache=false` to the operator's `~/.azure/config` before the
     login check. A macOS/Linux operator is left untouched (it encrypts fine).

   To do it by hand: `az config set core.encrypt_token_cache=false` (or
   `$env:AZURE_CORE_ENCRYPT_TOKEN_CACHE="false"` for one shell), then log in again. The CLI then
   stores tokens unencrypted under `~/.azure`.
2. `cp deploy/targets/rg.conf.example deploy/targets/rg.conf` and edit — set
   `SUBSCRIPTION_ID` and `SSH_PUBKEY_FILES`.
3. Windows OpenSSH **can't forward your agent**, so project-repo git uses **`gh` over HTTPS**:
   after the box is up, `devbox -p rg ssh` in and run `gh auth login` once. Git is
   pre-wired to use `gh` as its HTTPS credential helper at provision time, so `git clone
   https://github.com/…` works right after — no `gh auth setup-git`, and no Git Credential
   Manager / `wincredman` (which can't persist over a headless SSH session). (The
   `claude-config` payload is delivered push-from-laptop during `configure` — no key needed.)

```sh
devbox -p rg up         # create VM + provision + configure + vault + load + toolchain (first up: +~20-30 min for the build stack)
devbox -p rg toolchain  # (re)install the build toolchain on its own — `up` already runs it once (idempotent via a marker)
devbox -p rg ssh        # connect (key-only, port 2222; no RDP)
devbox -p rg vault ...  # same vault subcommands as Linux
devbox -p rg down       # destroy the VM + NSG + disk
```

**Secrets on Windows differ from Linux at rest.** Linux materializes app `.env`s to
tmpfs (RAM); Windows has no tmpfs, so a **SYSTEM Scheduled Task** (60s poll + boot +
logon/logoff events) materializes them to the **encrypted OS disk** while you have ≥1 SSH
session and the vault is unsealed, and **wipes them at the last logout** (tracked manifest;
a pre-existing real file is never touched). There is a ≤60s window after the last logout
before the wipe fires. See `docs/devbox.spec.md` §E8.

## The forwarded agent, across reconnects

`devbox ssh` forwards your SSH agent, and git on the box pushes through it. sshd gives each
connection its own agent socket at a fresh random path (`/tmp/ssh-XXXX/agent.NNN`) and
tells only that connection's shell. A program that started under an earlier connection —
a Claude session left running overnight — keeps the earlier path, which is gone once that
connection ends. It then fails to push with `Permission denied (publickey)`, although you
have reconnected and a working socket exists.

So every shell on the box uses one path that does not change, `~/.ssh/agent.sock`, a link
to one of the live sockets. `deploy/shell/agent-sock.sh`, sourced by `~/.bashrc`, keeps it
pointing at a live one with two rules:

- **At login:** a link that already leads to a live socket is left alone; one that leads
  nowhere is pointed at the new connection's socket.
- **At every prompt:** the same repair. Close the window the link pointed at, and the next
  prompt of any window still open heals it.

Every socket leads to the same agent on your machine, so which one the link names does not
matter, and several terminal windows work together.

- **Still only while you are connected.** With every connection closed the link leads
  nowhere and nothing on the box can use your agent. Nothing is stored on the box.
- **What changes:** a session that was already running regains the agent when you
  reconnect. Before, only programs started after the reconnect had it.
- **A session started before this was installed** still holds its old random path. Restart
  it once (`claude --continue`), from a shell opened after `configure`.
- **A shell never points the link at a socket it did not get from its own connection**, and
  never replaces a real file at that path.
- **A connection that stalls without ending** (the laptop sleeps, the network drops, and
  sshd has not noticed yet) leaves its socket file in place with nobody behind it, and
  whatever uses the link then waits for ever. At a prompt "live" only means "the socket
  file is there", so that is not seen there. It is seen when a shell starts: the link is
  asked a real question (`ssh-add -l`) with two seconds to answer, and one that does not
  answer is pointed at the new shell's own connection, if that one answers. So: **when
  pushes hang, open a new terminal.** Closing the stalled window works too.

`devbox configure` adds the line to `~/.bashrc`. To do it by hand on the box:
`sh ~/devbox/deploy/shell/install-agent-sock.sh`, then open a new shell. Tests:
`tests/agent-sock.test.sh`.

## Admin user (`ghost`)

A second user on a Linux workspace box. It holds sudo and can be reached **only with a
hardware security key**: every login needs a touch of the key, so nothing running
on the box as `eddyg` — an AI session, or anything using your forwarded agent — can log
in as it. It is where root-owned things will be installed from once `eddyg` no longer
has sudo.

**Until `eddyg`'s passwordless sudo and docker group are removed, this is not yet a
barrier:** `eddyg` is still root-equivalent and could change any of the files below.
The admin user is the first piece; the lock-out is a later, separate step.

One key is enough; a second is a backup you can enrol at the same time or later
(`devbox setup --add-admin-key`). With one key and no backup, a lost or broken key
leaves the provider's web console as the only way in — so test that console (step 4).

One-time, with your YubiKey at hand (a YubiKey 5 with firmware 5.2.3 or later; older
ones need `DEVBOX_SK_TYPE=ecdsa-sk`):

1. `devbox setup` — on macOS it first offers `brew install openssh`: Apple's own ssh
   knows the key types but cannot talk to the device (the system ssh is left in place and
   is still what everything else uses). Then it makes `~/.ssh/id_ghost_yk1` — touch the key when it blinks — asks whether
   you have a second key to enrol now (`id_ghost_yk2`; plug in **only** the key being
   enrolled), and writes the config lines.
2. Say yes when it offers to apply this to the box (or run `devbox admin configure`).
3. `devbox admin check` — logs in with each key in turn, confirms it reaches root, and
   records that on the box.
4. Open the DigitalOcean web console for the droplet, confirm you reach a root shell,
   then `devbox admin check --console-ok`. That console is the way back in if both keys
   are lost.

```sh
devbox admin ssh      # a shell as ghost (touch the key)
devbox admin check    # prove each key; record it on the box
```

**Back up the key files** (`~/.ssh/id_ghost_yk1` and its `.pub`; `id_ghost_yk2` too if
you enrolled a second). A key file is useless without its device, and a device is useless
without its file: lose the laptop without a backup and the YubiKey cannot log in — the console is then the way
back, to enrol again.

**Touch only, by default.** Whoever holds your YubiKey *and* its key file can
log in as `ghost`. To also demand the key's own PIN, set a FIDO2 PIN on each key
(Yubico Authenticator → Passkeys → Set PIN) and put `ADMIN_KEY_PIN=1` in the config
**before** `devbox setup` makes the keys. The keys are then made "resident", so
`cd ~/.ssh && ssh-keygen -K` with the device plugged in recreates a lost key file.
Switching later means removing the key files and the `ADMIN_PUBKEY_FILES` line, then
running `devbox setup` and `devbox configure` again.

### Two parts of configure

| You are changing | Command | You need |
|---|---|---|
| Repo, Claude config, shell setup — things in `eddyg`'s home | `devbox configure` | nothing |
| System packages (Azure CLI), `ghost`'s keys and login rules, root-owned files | `devbox admin configure` | a touch of the YubiKey (nothing on the very first install, before `ghost` exists) |
| Both | `devbox configure --admin` (what `devbox up` and `devbox setup --configure` run) | as above |

The root-owned part is one script, sent over the SSH connection and run as root — never
a file on the box. On a profile that names an admin key it goes in as `ghost`, with a
touch of the key, always: your machine never asks the box whether `eddyg`'s sudo still
works, because the answer would come from `eddyg`'s own shell, and the script may carry
logins. (All the root steps of one `devbox` command share a connection, so a command asks
for one touch.) The one time it goes through `eddyg` is the first install, which is how
`ghost` is created: only while your machine has never reached the box as `ghost`, and
only for the two scripts that carry no secrets. What your machine has learnt about a box
(that it reached it as the admin, that its vault is locked) is kept in
`~/.config/devbox-state/<profile>/`. `devbox down` leaves those notes (it says so): a
destroy that failed looks the same as one that worked, and the notes protect a box that is
still there. Remove them by hand only when a new box takes the same address.
`DEVBOX_ROOT_VIA_LOGIN=1` forces `eddyg`'s way, for
a box whose login user still has sudo; never set it for a box that has been locked out.
(`devbox admin lockout` ignores it: the lock-out and its undo go through `ghost` alone.)
It ends by recording its own fingerprint in `/etc/devbox/admin-configure.sha256`. Plain
`devbox configure` compares that with what it would send now and tells you to run
`devbox admin configure` only when the box is behind — so you are not asked for the key
for nothing. (`devbox toolchain` — Docker and the test libraries — still uses `eddyg`'s
sudo; it moves into the root-owned part before the lock-out.)

What `admin configure` puts on the box for `ghost`, all root-owned, and nothing of
`eddyg`'s is touched:

| Path | What |
|---|---|
| user `ghost` | Locked password: no password login, no `su` into it. |
| `/etc/sudoers.d/90-devbox-admin` | Passwordless sudo, checked by `visudo` before it is installed. |
| `/etc/ssh/authorized_keys.d/ghost` | Its keys, where neither `ghost` nor `eddyg` can add one. |
| `/etc/ssh/sshd_config.d/99-devbox-admin.conf` | For `ghost` alone: keys only from that file, security-key types only, a touch (and the PIN, if `ADMIN_KEY_PIN=1`), no forwarding. |
| `/etc/devbox/proofs/` | What `admin check` records. |

A bad sshd config can lock everyone out, so the sshd file is applied carefully: written,
checked with `sshd -t`, then `eddyg`'s effective settings are compared with what they
were and `ghost`'s with what was asked. Any miss puts the previous file back and fails
without reloading. sshd is reloaded, not restarted, so open sessions stay up. Keep your
current `eddyg` session open while you run it the first time.

To undo: `sudo rm /etc/ssh/sshd_config.d/99-devbox-admin.conf /etc/sudoers.d/90-devbox-admin
/etc/ssh/authorized_keys.d/ghost && sudo systemctl reload ssh && sudo userdel -r ghost`,
and remove the two `ADMIN_` lines from the config.

## The locked vault — OpenBao out of the login user's reach

By default OpenBao runs as the login user, with its data and a read/write token in that
user's home. Anything running as that user, an AI session included, has every secret.
`devbox vault migrate` moves it out of reach.

> **Not a barrier yet.** While the login user has passwordless sudo or is in the docker
> group, it can become root and reach everything below. This step puts the pieces where
> they belong; the final lock-out, which the operator starts, is what makes them hold.

What changes on the box:

| | Before | After |
|---|---|---|
| OpenBao runs as | the login user | `op-bao` (no login, no sudo) |
| Data | `~/.config/devbox/openbao-data` | `/var/lib/devbox-bao/data` (0700) |
| How it is reached | TCP port 8200 on localhost | a unix socket in `/run/devbox-bao`, closed to the login user |
| Token | in the login user's home | `/var/lib/devbox-vaultop/app-token` (0600), renewed daily by a timer |
| Audit log | none | `/var/log/devbox-bao/audit.log` (0600, hashed values) |
| Laptop commands go through | the login user | `op-vault`, a login that sshd forces to run one root-owned script |

What stays the same: the linked files from `secrets.map` are in the same places with the
same content. The login user's session script asks a root-owned getter
(`/usr/local/sbin/devbox-secrets-get`, one sudo rule) for the projects the map lists and
writes the files itself. The final lock-out removes the getter with the linked files.

### The vault admin key

`unseal`, `load` and `refresh` use a key of their own, never the forwarded agent. On a Mac
it is a key made inside the Secure Enclave by macOS itself: it asks for Touch ID on each
use and cannot be copied off the machine.

1. `devbox setup`, on a terminal. It makes the key (`sc_auth create-ctk-identity`; macOS
   asks for your fingerprint once) and writes a handle to it at
   `~/.ssh/devbox_touch_vault`. The handle is not the key and is useless elsewhere.
2. Setup records it in the conf (`VAULT_ADMIN_PUBKEY_FILE`).
3. `devbox configure --admin` installs the root-owned files on the box. This is safe to run
   at any time: it starts nothing and moves nothing.

All vault calls in one `devbox` run share one connection, so loading many files asks for
one touch.

### The move

```
devbox vault unseal          # the old vault must be open, so every entry can be fingerprinted
devbox vault migrate
```

In order: fingerprint every entry and linked file (sha256, kept root-only; no value leaves
the box), stop the old OpenBao, write a backup to `/var/backups/devbox-bao`, **copy** the
data, start the new OpenBao, unseal it, mint a new token, then compare every entry and
linked file with the fingerprints and confirm the login user cannot reach the data, the
token or the socket.

The old data is copied, never moved, so the way back is one command:

```
devbox vault migrate --undo     # stop the new OpenBao, start the old one; the moved copy is set aside
```

A new box needs no separate step: `devbox up` (or `vault up`) creates the vault the old
way and, while it is still empty, moves it to the locked layout at once (rehearsed on a
throwaway box). `AUTOSEAL_TTL` works on a locked vault too (see sealing, below).

### Sealing

A locked vault is sealed by restarting OpenBao, which always comes up sealed.

```sh
devbox vault seal      # close it now (the vault admin key: a touch)
devbox vault unseal    # open it again
```

With `AUTOSEAL_TTL` set in the conf (for example `5min` or `8h`), a root-owned timer
seals it that long after each unseal. While sealed, `devbox-vault` and a `devbox-deploy`
action that is given files of secrets answer "the vault is sealed"; linked files already made stay until logout, and a command
already running under `devbox-vault run` keeps the values it was given. Pick a time that
covers a working session: an allowance cannot outlive the seal.

### Old copies — what is left behind, and when it can go

Nothing is deleted by the move. Remove these yourself, once you are satisfied:

| Copy | Where | Safe to remove when |
|---|---|---|
| Old OpenBao data | `~/.config/devbox/openbao-data` on the box | you no longer want `--undo` |
| Old tokens | `~/.config/devbox/vault.env`, `~/.bao-token`, `seal-token` on the box | after revoking them; they still work against the moved data |
| Pre-move backup and fingerprints | `/var/backups/devbox-bao` on the box | after a week of normal use |
| Unseal key and root token | `vault-keys.json` on the laptop | after it is in your password manager |
| Provider snapshots | the provider's account | after a rekey; they hold the vault data and tokens |

The final lock-out moves the first two rows into a root-only folder on the box
(`/var/backups/devbox-lockout/<time>/old-vault`). They are still not deleted; that stays
your call.

## The final lock-out — started by you

Everything above puts the pieces out of the login user's reach on paper. While that user
has passwordless sudo or the docker group, it is root and can read all of it. This step
takes those away.

```sh
devbox admin lockout --check     # run the checks only; changes nothing
devbox admin lockout --deploys-confirmed --tests-without-docker    # do it
devbox admin lockout --undo      # the way back
```

All three go in as the admin user (a touch of the security key), never through the
login user's own sudo.

**What it changes**

- removes the login user from `sudo`, `docker`, `lxd`, `adm` and `disk`, and removes its
  "sudo anything" rule. The rules for `devbox-vault` and `devbox-deploy` stay;
- removes the linked secret files and the getter that fed them. From here on a value
  reaches a command only through `devbox-vault run`;
- moves the old vault copies (data, tokens) out of the login user's home into a root-only
  folder;
- turns off SSH agent forwarding for the login user, unless `--keep-agent-forwarding`;
- ends every session the login user has running, because a running process keeps the
  groups it started with. AI sessions, tmux and editors on the box are closed.

**It refuses, changing nothing, until all of these hold**

| Condition | How it is met |
|---|---|
| Every admin key is proven | `devbox admin check` |
| Console recovery is proven | `devbox admin check --console-ok` |
| The vault is locked and `devbox-vault` installed | `devbox configure --admin`, `devbox vault migrate` |
| Root runs no file the login user can edit | it scans root's PATH, system units, cron and sudo rules, and lists what it finds |
| Every project deploys through the locked deploy command | each one proven through `devbox deploy` (a read action, a deploy, and its secrets if it has any); then you say so: `--deploys-confirmed` |
| Tests run without the docker group | `devbox setup` offers it (it sets `DOCKER_DEFAULT=rootless` in the profile and runs `devbox toolchain`); run each project's tests; then you say so: `--tests-without-docker` |
| The box reaches its repository without your forwarded agent | give the box's own key read access to the repository (a deploy key), or `--keep-agent-forwarding` |

**Afterwards it checks that the login user is really locked out** — as that user: no
sudo beyond the two helpers, no docker, no reading of the token, the data, the audit
log, the Azure login or the backups, no way to the vault's socket, no writing to any
helper, rule, list or log — and that the admin still has sudo and `devbox-vault` still
works. If any check fails it undoes everything itself.

**The way back.** `devbox admin lockout --undo` restores the groups, the sudo rule, the
getter and the old vault copies from the record it kept. With the security key lost, do
the same from the provider's console as root: `usermod -aG sudo,docker <user>` and copy
the files back from `/var/backups/devbox-lockout/<time>/sudoers.d/` to `/etc/sudoers.d/`.

**What still needs the login user's sudo or docker today** — and so stops working after
the lock-out until it is moved (the row in bold near the end is the opposite: what the
lock-out does **not** stop):

| Command | Uses | After the lock-out |
|---|---|---|
| `devbox configure` (ordinary part) | nothing root | works |
| `devbox configure --admin`, `admin configure` | root | goes in as the admin (a touch) |
| `devbox vault unseal / load / refresh / status / allow` | the vault admin key | works |
| `devbox-vault`, `devbox-deploy` | their own sudo rules | work |
| `devbox toolchain` (Docker, Playwright libraries, AppArmor profile) | root | goes in as the admin (a touch) |
| Appliance layout and idle monitor (`lin-test` profiles) | the login user's sudo | not affected: those boxes are not locked out |
| Tests that start containers | the docker group | work on the login user's own rootless daemon (`DOCKER_DEFAULT=rootless`); a test that needs a privileged port or the host's own network does not |
| Deployments run from the box | the login user's sudo, docker, linked secret files | go through `devbox-deploy`, with that project's own logins. What a deploy took from a linked secret file is no longer there for a run by hand (a development command that reads such a file gets it for its length with `devbox-vault run <entry> --file`, under an allowance) |
| Anything else a session did with a linked secret file, sudo or the system's Docker (a project's own admin commands, setting a server up) | those | **stops**: each becomes an action in the deploy list, or a job you run from your machine |
| What the login user can still reach with sign-ins and keys of its own: a cloud sign-in kept in its home (`~/.azure` — see `devbox test-login`, below, for that one; a `gh` or `doctl` login, a registry or cluster login), a key in `~/.ssh` that a server accepts, a token in a real file in a checkout (a `.env` that is not a link) | those sign-ins and keys | **still works: the lock-out does not take these away.** Sign each one out on the box, and take the box's key off each server (not its read access to its own repository, which the lock-out needs), or a session can still deploy, restart or read with them. A copy a session made earlier of a secret file is the same: the lock-out removes the linked files, not copies, so change any value that may have been copied |
| `devbox ssh`, the repo pull in configure | agent forwarding | work without forwarding once the box has its own read access to the repository |

**Not covered, and worth knowing**

- The check is a list of known doors, not a proof that there are no others. It looks for
  containers left on the system Docker daemon and for set-user-id programs in the login
  user's reach, and ends the login user's processes. It cannot find everything a session
  that once had root could have left behind (a changed system file, a key added for
  root, a service of its own). If an untrusted session had root on the box before the
  lock-out, the sure answer is a new box, not a check.
- A command run under an allowance can still leak the value it was given.
- The box's old vault tokens are moved away, not revoked, and the vault has not been
  rekeyed. A provider snapshot taken before a rekey still holds usable data.
- The root token used to mint the box's token still lives in `vault-keys.json` on the
  laptop.

### After it: the Azure sign-in the login user keeps (`devbox test-login`)

The lock-out takes the login user's sudo and docker. It does not take a sign-in kept in
that user's home, and the one that matters most is Azure: `az login` as yourself, on the
box, is your own reach in Azure (a project's key vault, a command on a production
server) in the hands of whatever runs as that user. The runners for the test machines
are why it was there: they ask Azure how a machine is and start it.

`devbox test-login` replaces it with a sign-in that can do those two things, on the
machines you name, and nothing else:

```sh
devbox test-login discover   # what the box's runners say their machines are (check them: the login user can write those files)
$EDITOR ~/.config/devbox/<profile>/test-machines   # a line each: <subscription id> <resource group> <machine name>
devbox test-login setup      # a key on the box, an app in Azure, the role on each machine; proved from the box
devbox test-login use        # sign the login user out of Azure on the box -- yours included -- and in with the narrow one
devbox test-login status     # which Azure sign-in the login user has there
```

- The key is made on the box, as the login user, and stays in that user's home: sessions
  use it, which is the point. Azure is given its public half. Whoever runs as that user
  can start those machines and see how they are: the admin user's name and public keys,
  tags, and what a machine's extensions print. Keep secrets out of those on a test
  machine.
- The role is `Devbox Test Machines`: read a machine, read its state, start it. Not stop,
  delete, resize, run a command on it, read its network, a disk or a vault. It is given
  on each machine by name, never on a resource group or a subscription. (A machine turns
  itself off when idle, by its own identity.) One role for the directory, assignable in
  each subscription the file names.
- `discover` shows what the box's runners say; that is the login user's to write, so it
  proves nothing. The file is yours: a name in it is a machine you have checked.
- `setup` says what it will do and asks; it refuses a machine Azure does not have, a role
  of that name that allows anything else, and two apps of the box's name; it points out
  an app of that name this machine did not make. It leaves the login user's sign-in as
  it was and proves the new one from the box, in a configuration of its own, signing in
  anew until every machine is seen (a new app and a new right take a few minutes).
  Only a sign-in proved that way is one `use` will take.
- `use` is the change, and is yours to start. It proves the narrow sign-in once more (it
  must see every machine), then signs `az` on the box out of everything and in with it,
  and says so only when `az` lists no person's sign-in any more.
- **What `use` cannot do, and what finishes it.** It removes your sign-in from `az`'s
  files on the box. A copy a session made earlier still works until Azure ends it:
  **revoke your sign-in sessions in Entra** afterwards. That is the step that ends your
  sign-in's reach from the box for certain. And what the box reports about itself
  (`status`) is its login user's to say: what the narrow sign-in may do is in Azure
  (`az role assignment list --all --assignee <the app>`).
- **What stops working on the box after `use`**: every `devbox -p <a test machine's
  profile> …` that asks Azure: `up`, `down`, `status`, `ssh`, `toolchain` (which is also
  how win-test's runner is brought up to date). Those were done there with your sign-in.
  For one of them, sign in on the box for the moment it takes (`az login` there), do it,
  and then take your sign-in off again: `devbox test-login use`. After a machine was made
  again (`down`, `up`) that is `setup` first and then `use`, since the role went with its
  resource group; after one was taken down for good, take its line out of the file, then
  `setup`, then `use`. Until `use` has gone through, your sign-in is still on the box:
  it says so when it refuses. The test runs
  themselves (`/lin-test`, `/win-test`) go on as before: run one after `use`, since a
  machine being started is the proof that matters (setup proves looking, not starting).
- Azure may end an app's credential after a year. When the runners stop signing in, run
  `setup` again: it gives the app the box's key anew.
- Other sign-ins in that home (`gh`, a registry, a cloud key in a file) are not touched
  by this.

## `devbox-vault` — working with secrets without reading them

Comes with the locked vault (`configure --admin` installs it). On the box, the login
user — AI sessions included — has one command for stored settings. It is root-owned,
reached through one sudo rule, and never hands out a vault token.

```sh
devbox-vault check                         # the entry names
devbox-vault check example-web             # each key: set / empty, and whether its shape is right
devbox-vault check example-web DB_URL      # one key
devbox-vault match example-web API_KEY     # "is this the stored value?" — asks for it hidden, or reads stdin
devbox-vault match example-web API_KEY --same-as example-api API_KEY   # are two stored values equal?
devbox-vault run example-web -- npm start  # run a command with the values in its environment
devbox-vault run example-web DB_URL -- ./migrate.sh    # ...or with only the keys named
devbox-vault run example-web --file -- make smoke      # ...or as the file the project reads, where it looks for it
devbox-vault status                        # what is allowed now, and for how long
devbox-vault revoke [entry]                # close what is allowed (anyone may close)
```

**`check`** uses shape rules that come from your laptop; a caller cannot supply a
pattern. Put them in `~/.config/devbox/<profile>/vault-rules`, one per line, and run
`devbox configure --admin`:

```
# <entry pattern>   <key pattern>   <shape> [argument]      (first match wins; * and ? allowed)
example-web         DB_URL          url
example-*           PORT            int
example-web         MODE            oneof dev,prd
*.cert.pem          __file__        pem
```

Shapes: `nonempty int bool url https-url host email uuid hex base64 json pem`,
`len MIN-MAX`, `oneof a,b,c`, `regex PATTERN` (a full match).

**`match`** answers yes or no and nothing else. The candidate is never taken from the
command line. Wrong answers are limited: 5 per stored value per hour, 20 per hour and 60
per day over everything. The count is kept in a root-only file, so a restart does not
reset it.

**`run`** works only while you have allowed it, from the laptop:

```sh
devbox vault allow example-web             # every key of the entry, for 15 minutes
devbox vault allow example-web DB_URL 2h   # one key, for 2 hours (90s, 15m, 2h; 8h at most)
devbox vault allowed                       # what is open now
devbox vault revoke [entry]                # close it early
devbox vault log [lines]                   # the action log
```

`allow` prints the exact request, then asks for the vault admin key — a touch every
time. Inside `run`:

- each key becomes an environment variable of the command; a whole-file entry becomes a
  private in-memory file whose path is in `DEVBOX_SECRET_FILE`, removed when the command
  ends;
- with `--file`, the entry is a file where the project looks for it, and nothing of it
  goes into the environment. A project's scripts open a fixed path (`deploy/config/.env.dev`)
  and are not changed for this: for as long as the command runs there is a link at that
  path to the private in-memory file, and it is taken away when the command ends. The
  run says where it put it.
  - The path is the entry's line in the login user's copy of your `secrets.map`
    (`~/.config/devbox/secrets.map`, kept current by `devbox configure`); an entry with
    several lines is placed at each. Run from a worktree of the project the map names,
    the file goes to the same place in the worktree, since that is where the command
    will look. `--file=<path>` names any other place, from the folder the command is run
    in.
  - An entry of settings becomes `NAME=value` lines, the allowed keys and no others (it
    says so when that is not the whole entry); a whole-file entry is the file as you
    keep it.
  - It is never put over a file that is there, nor over a link of somebody's own: only
    over a link of its own kind that leads nowhere (an earlier run's, or one of the
    linked files of before). The link is made as the login user, never as root.
  - While it runs, whatever runs as the login user can read the file: that is how it was
    all day with the linked files, and is now for one command under one allowance;
- several entries for one command are named in one run, with `+` between them
  (`devbox-vault run example-web --file + example-api API_KEY -- make smoke`): each needs
  its own allowance, and the run ends when the first of them does. A run started from
  inside another is refused;
- a run is watched to its end whatever becomes of its output (sent to a file, or to a
  reader that went away), and a helper that was killed outright leaves a private folder
  the next run clears away;
- the command runs as the login user, in the folder and with the environment it was
  called from;
- exact values (6 characters or longer) are replaced by `***` in what it prints, and so
  is a value without its quotes or the comment after it, and each long line of a value
  of several lines;
- when the time is up or you revoke, the command and everything it started are stopped;
  whatever it left running in the background is stopped when it ends;
- a restart of the box closes everything that was allowed.

**What it cannot prevent.** A command run under an allowance has the value. It can
print it in another form (reversed, encoded), save it to a file, or send it somewhere.
Allow only the keys a command needs, for as long as it needs them, and read what you are
about to let run.

**The log.** `/var/log/devbox-vault/actions.log` gets one line for every check, match,
run, allow and revoke: when, who, which entry and key, and the result. Never a value or
a candidate. It is root-owned and append-only (`chattr +a`): the login user can read it
but not change it, and the helpers themselves can only add lines.

**Everyday development without linked `.env` files.** Until the final lock-out the
linked files are there. After it they are gone (and the next `devbox configure` takes
away the service that made them and the links they left), and the pattern becomes: ask
for an allowance, then `devbox-vault run <entry> -- <your command>`, or with `--file`
for a script that reads the file. Checking that a setting is present and well-formed
needs no allowance, but it does need the vault open: it seals itself `AUTOSEAL_TTL`
after each unseal, so a session asks you to unseal when it wants to check.

As with the rest: **not a barrier while the login user has sudo or docker.**

## `devbox-deploy` — deploying with logins the login user cannot read

The command is also installed as **`devbox-ops`**, which is what it calls itself when it
says what to type, and what the shared instructions call it: it began as a deploy command
and is by now how every operator's action on a project's servers is run. Both names are
the one root-owned file (`devbox-ops` is a link to it, in a folder that is root's), the
sudo rule allows both, and `devbox ops ...` on the operator's machine is `devbox deploy
...`. The folders, log files and unit names on the box keep `devbox-deploy` in their
names, and so does `DEVBOX_DEPLOY=1`, which a run's environment carries. This section
uses the first name throughout.

A project's deploy needs logins that can change production: a cloud login, a repository
token, an SSH key to a server. While those sit in the login user's home, every session of
that user holds them, an AI session included, and can use them without going near a deploy
script. Removing sudo and docker from the login user does not change that.

`devbox-deploy` moves those logins out of reach. It is root-owned; the login user may
start it through one sudo rule (`95-devbox-deploy`) and cannot change it, its list or its
logins.

```
devbox-deploy list                                   what can run
devbox-deploy example-web dev deploy commit=1a2b3c4  run a listed action
devbox-deploy example-web prd status
devbox-deploy allowed                                live permission slips
devbox-deploy output [run]                           recent runs, or one run's output
devbox-deploy stop [run]                             runs going on, or stop one
```

What a run does:

1. Looks the project, env and action up in the list. A caller supplies only the named
   values the action's command has a place for (`commit=…`, `release=…`). No flags, no
   environment variables: a caller cannot pass `--skip-backup` or `DEPLOY_PREFLIGHT=…`.
2. Takes its **own copy** of the project from the project's repository, new every run: the
   project's branch as the repository has it now. It never runs a file from the login user's
   checkout. A `commit=` must be on that branch; it is handed to the command, and the
   copy stays at the branch's newest commit (a deploy script that checks its checkout
   against the branch, as the orca kit's does, expects that).
3. Places the run's logins: environment values, files for the run's home (an SSH key),
   settings files in the copy. Only those of this project, env and level.
4. Runs the action as a locked user, in a unit of its own, so everything it started is
   gone when it ends. The run goes on if the caller's connection drops or its terminal
   closes; its output is kept (`devbox-deploy output`; not that of an action the list
   names `unkept`), and `devbox-deploy stop <run>` or
   Ctrl-C ends it. A stopped run is never a success, and a stopped apply counts as
   one use of its permission slip (it may have changed things already). A stop asks the command itself first
   and gives it five minutes (a deploy script may hold a lock on a server that it has to
   give back); what is left when it ends is killed.
5. Removes the run's home, its environment file and the settings files. Writes the start
   and the end to the action log (`devbox deploy log`).

### Open and touch envs, and the permission slip

Each env is `open` or `touch`, and each action has a level:

| Level | Meant for | Logins it gets | In a touch env |
|---|---|---|---|
| `read` | status, logs | `base` | runs without asking |
| `plan` | a plan that already needs real logins | `base` + `change` | needs a live slip; does not use it |
| `apply` | deploy, rollback | `base` + `change` | needs a live slip that covers it; each run uses it once |

A slip is made on your machine, with the vault admin key (a touch):

```
devbox deploy allow example-web prd            the newest commit on the branch, within 2 hours
devbox deploy allow example-web prd 1a2b3c4    that commit
devbox deploy allow example-web prd rollback   one run of an action that takes no commit
devbox deploy allow example-web prd verify     to look: plan actions only, nothing that changes
devbox deploy allow example-web prd 30m
devbox deploy allowed | revoke [project [env]]
```

A slip is for one project and env, a limited time (at most 8 hours), and **the branch as
it is at the touch**. Your machine asks GitHub (with your own sign-in, never through the
box) for the newest commit on the project's branch and shows its id and first line. What
a run executes is the branch's own code, whichever commit it deploys, so a new commit on
the branch ends the slip: no code pushed to the branch after the touch runs under it.
(What the branch's code reads when it runs is not held still: other branches, tags, and
the notes the orca kit keeps in the repository. See "To look at again" below.)

It is also of one of three kinds:

- **A commit**, the newest unless you name an earlier one. The slip covers the actions
  that take a commit (plan, deploy), for that commit only, with any other values. An
  apply whose command ended well uses the slip up, whatever was asked of the run after; one that failed part-way can be tried once more
  without a second touch.
- **An action** that takes no commit and changes things (a rollback, clearing a lock):
  one run of it, with any values. (A plan that is given files of secrets is named this
  way too, and the slip covers its runs: below.)
- **To look**, asked for by naming a plan action that takes no commit and is given no
  files of secrets (a verify, a rollback plan; a status or a log, where the list gives
  those the level `plan` so that they need your touch). It covers every such plan of that
  env, any number of times until it runs out, and nothing that changes things: not an
  apply, not a plan that takes a commit, not an action given files of secrets. It is
  written on the box as a slip to look, so it stays one whatever a later list says of
  the name you asked by. (Such a run still signs in with the `change` logins, to a
  project's servers too: that it changes nothing is the project's code to keep.)

Each of the three covers a plan action that takes no commit (a verify, a rollback plan),
any number of times: a plan is meant to change nothing, which is the project's to keep.
The exception is an action that is given files of secrets (below): only a slip that
names one of those covers it.

A new slip takes the place of an older one of its kind for that project and env (a
commit's; the same action's; one to look). `revoke`
and `allowed` go the way `allow` does, by the vault admin key (a touch), not through the
login user. A run that is going on when you revoke may already be past its last look at
the slip: `devbox deploy stop` ends it. (`stop` is asked through the login user; on a box
you no longer trust to answer, go in as the admin: `devbox admin ssh`, then
`sudo devbox-deploy stop` to see the run's name and `sudo devbox-deploy stop <run>` to
end it.)

The slip is taken out when an apply begins and put back when it ends, counted. An apply
whose command itself fails within its first minute is a failed start (three at most) and
not a use; one that failed later, was stopped or was killed is a use. A slip is not put back when its
uses are spent, when it ran out or was revoked while the apply was going on, or when the
command was killed. A reboot removes every slip.
Because the slip is made ahead of time, you can give the go-ahead and walk away.

Each project and env has a locked user of its own (`opd-…`; `devbox configure --admin`
names them), and a touch env has two: one for runs under a slip, one for the rest. None
can read another's files or processes. So one project's code cannot reach another
project's logins, dev code cannot reach prd's, and a run that needed no slip (a prd status)
cannot reach what a slip-covered run was given. A run under a slip starts from nothing:
its user's whole `work/` folder (the copy of the project, Docker images and containers,
settings) is removed first, so what ran under one slip leaves nothing to run under the
next. A run that needs no slip keeps only its Docker images (a build is slow without
them); its copy of the project is new, and containers, volumes and build leftovers of
earlier runs are removed. Before any run, whatever its users still have running or lying
about from a run that was killed is ended and removed. Each run has a temporary folder of
its own (`TMPDIR`, in its home), not the `/tmp` everyone shares. Each user's home belongs
to root; the user writes only in `work/` there.

### The list

Master on your machine: `~/.config/devbox/<profile>/deploy.list` (`DEPLOY_LIST`),
delivered by `devbox configure --admin`, never committed.

```
project example-web https://github.com/example/example-web.git        # [branch], default main
env     example-web dev open
env     example-web prd touch
action  example-web status   read  deploy/status.sh {env}
action  example-web verify   plan  deploy/verify.sh {env}
action  example-web plan     plan  deploy/release.sh {env} {commit}
action  example-web deploy   apply deploy/release.sh {env} {commit} --apply
action  example-web rollback apply deploy/release.sh rollback {env} {release} --apply
```

A command is plain words, starts with a program name or a path inside the project, and is
run without a shell. `{env}`, `{project}`, `{commit}` and any other `{name}` are filled in;
`commit` defaults to the head of the branch and also selects the copy.

A project that uses one of orca's kits names the kit instead of listing its commands:

```
project example-web git@github.com:example/example-web.git
env     example-web prd touch
kit     example-web linux deploy/kit        # the family, and the kit's folder in the project
action  example-web live plan scripts/live.sh {env} {what}     # what is the project's own, under its own name
```

The `kit` line stands for the actions that family brings, each at the level this box
gives it, as if they were listed (`devbox-deploy list` shows them all):

| Family | Actions | |
|---|---|---|
| `linux` | `releases`, `verify` | read: no slip |
| | `plan`, `rollback-plan`, `rollback-db-plan`, `secrets-plan`, `status`, `logs`, `restart-plan`, `backups`, `restore-plan`, `restore-undo-plan`, `restore-forget-plan`, `harden-plan` | plan: a slip, and one to look covers them (but `secrets-plan` where it is given files) |
| | `deploy`, `rollback`, `rollback-db`, `secrets-push`, `restart`, `backup`, `restore-undo`, `restore-forget`, `harden` | apply: a slip that names it |
| | `restore` | apply, and strict: a slip that names it AND the backup (`backup=<name>`) |
| | `restore-drill` | apply, and strict: a slip that names it AND the database image (`image=<name>`). Run only as the kit's own list of commands has it |
| `windows` | `releases` | read |
| | `verify`, `plan`, `rollback-plan` | plan (`plan` takes a commit: the commit's slip. It is not a look: it builds the commit and puts the build in the store) |
| | `deploy`, `rollback`, `clear-lock` | apply (`clear-lock` takes over a release lock a session that died left behind; its slip names it) |

- What a command is belongs to the kit; which of them this box offers, and at which
  level, is said once here (`KITS` in `deploy/box/devbox-deploy`), for every project of
  that family. A kit gains a command: it is added there, and every such project has it
  after the next `devbox configure --admin`.
- `logs` shows its output and keeps none (as an `unkept` line would say).
- `restore` puts a named backup in place of the database in use. The kit loads it beside
  the one in use, takes a last backup of that one, lets the two change places and keeps
  the old one on the server, set aside: `restore-undo` goes back to it. Which backup is
  the operator's to say, so `restore` is strict (below). `restore-forget` removes the
  database that was set aside, for good: the kit refuses the next restore until that one
  is gone back to or forgotten, and it needs a slip of its own each time. Restoring
  without a last backup is not offered. Opening a backup takes the role
  Key Vault Crypto User on the backups' key: an `azure` line for the change login.
  Every run under a slip gets the change login, a plan under a slip to look too: with
  that line, the project's code as main has it can open a backup whenever a slip of any
  kind is live. That is the trust the deploy logins already put in main.
  A restore that is killed leaves no opened backup behind: every run's copy of the
  project is removed whole when the run ends, whatever was kept in it.
- `restore-drill` opens the newest backup and loads it into a database of the run's own,
  on this box, and checks it: nothing on the server is touched, and it is the proof that
  a backup can be opened at all. The whole of the data is on the box while it runs, in
  the image the slip names: give it the image the project's own database runs.
- `harden` sets the server's own settings: who may sign in to it, from where, and when it
  updates itself. The kit reads the keys from the project's file of them
  (`config/authorized_keys` beside the kit), which the list hands over with a `vaultfile`
  or `settings` line. Read `harden-plan` before it: a key the file leaves out is a key
  that no longer opens the server, the operator's own included.
- Not offered by any kit line yet: what sets a server up from nothing or changes what
  stands in front of it (the server, its stores, the sign-in in front of the site, the
  tunnel, the zone, uptime, and all of it in one go).
- A **`strict`** line names actions whose slip has to name the values it is for:
  `strict example-web restart` makes `devbox deploy allow example-web prd restart` refuse
  until it is written `... restart service=web`, and a run with any other value is
  refused. For what must not be left to the caller: which backup, which merchant. It
  names an apply action that takes values and no commit, or a command of the project's
  own that changes things. A kit's `restore` is strict without a line; a `restore` a
  project lists itself, with the kit's left out (`without=restore`), needs its own. A
  command of the project's own that takes no values cannot be strict: there would be
  nothing to name, and no slip for it could be made.
- How a kit's command is called is the kit's to say. A kit that has its own list of
  commands (`<kit>/commands.list`: a name and its words, run from the folder that holds
  the kit) is read for the words, as the copy a run takes has them; the run says so.
  That is for a kit in a folder named `kit`, and for the names the `kit` line brought:
  an action the project lists itself is run as the list here has it.
  What stays here is what the box decides: which names are offered, at which level, and
  which values each takes. A line of the kit's that takes other values than the box
  knows for that name, or that starts anything but a program of the kit's own, is not
  run. A kit with no such list (an older one), and a name its list does not have, run
  the words this box has; a list that is there and could not be read stops the run. A name the kit lists and the box does not offer is not an
  action: it is offered once the box says at which level.
- `without=a,b` leaves some of the kit's actions out. A project's own action may not take
  a kit action's name: leave the kit's out first, or use another name.
- The lines that are a project's own facts stay: its envs, its `azure` and `github`
  lines, its `settings` and `vaultfile` lines (which files `secrets-plan` and
  `secrets-push` are given).

An `unkept` line names read or plan actions whose own output is shown to whoever runs
them and of which this command keeps no copy: `unkept example-web logs`. Every other
run's output is kept in a root-owned file (`devbox deploy output <run>` reads it back),
which is wrong for a command that prints what a service logged: that may say something
of a customer.

- What `devbox-deploy` itself says of such a run (who, which commit, the command and
  the values it was given, how it ended) is kept as for any run, and the action log says
  the output was not kept. So a value typed after the action's name is kept: do not put
  a customer's name there.
- There is no reading such output back. If the caller goes away, or reads too slowly to
  keep up, the rest is shown to nobody; the run's file then says so.
- It is this command's copy that is not made. Whoever ran the action has what they were
  shown (an AI session's own record of the conversation, a file they sent it to), and
  the action's own code can write where it likes in its work folder.
- Never an apply: what a change printed is the record of it. Nor an action that is given
  files of secrets: what it printed is how a value that slipped past the masking is found.

### A project's own commands

A project has things an operator does to it that no kit knows: looking at a queue,
rebuilding an index, publishing a result. Writing each into this list would mean a
change here for every new one. A `commands` line lets the project keep them itself:

```
commands example-web                 # its own commands: ops/commands.list in its repository
look     example-web queue-depth,cache-stats   # the ones that only look
ask      example-web call-log                  # only looks too, but asked for each time, and kept nowhere
```

The project's file is a line for each command, a name and what to run, and nothing else:

```
# what an operator can ask of example-web
queue-depth   scripts/ops/queue-depth.sh {env}
reindex       scripts/ops/reindex.sh {env} {index}
```

A value the caller gives (`index=users`, `"name=Example Company"`) is plain words: letters,
digits and `._/@+:,_-`, with single spaces between words, 128 characters at most. It
reaches the command as one word and is read by no shell on the way. Each of its words
starts with a letter or a digit, so a script that passes it on unquoted still cannot be
handed an option by it; a script that passes it on should quote it all the same.

It says nothing of permissions and nothing of this box: it is a list of commands, as a
Makefile is a list of targets. The words follow the rules of an `action` line (plain
words, a program or a path inside the project first, `{name}` for a value), and a
command takes no `{commit}`. `commands example-web deploy/ops.list` names another place.

- **Any name this list does not have is looked for there**:
  `devbox-deploy example-web prd reindex index=users`.
- **What it may do is this list's to say, never the project's.** A command is taken to
  change things, and in a touch env needs a slip that names it
  (`devbox deploy allow example-web prd reindex`). That slip covers that command and
  nothing else, for one run (one that fails in its first minute does not count, three
  times at most); no slip for a commit or for a listed action covers it. A command a
  `look` line names goes with the listed plans: by the slip to look, and by any other
  slip of that env, as a plan does. Moving a command to a `look` line is the
  operator's act: an edit here and `devbox configure --admin`.
- **A slip may name the values too.** A slip that names an action (a listed one, or a
  command of the project's own) lets the login user choose the values it is run with.
  Where that is too loose (which merchant is let in, which service is restarted), name
  them: `devbox deploy allow example-web prd reindex index=users`. They are shown before
  the touch, and the slip then covers a run with exactly those values, no more and no
  fewer, and nothing else: not another plan either. A run with other values is refused
  and told which the slip is for. Values are not named for a slip to look or for a commit.
- **An `ask` line is for a command that only looks, and shows what is not for every
  look**: what people said, who a customer's staff are. In a touch env each run is
  asked for by name (`devbox deploy allow example-web prd call-log`), by a slip that
  covers that one run and nothing else; no slip to look, for a commit or for another
  command covers it. The run uses the slip up however it ends, a quick failure too:
  what it printed was shown. What it prints is shown to whoever ran it and kept in no
  file of this command's, as for an `unkept` action; the values typed after its name
  are kept with the rest of what this command says of a run, so a person's name does
  not belong there. It is given no files of secrets. (In an open env it needs no slip,
  like everything else there; its output is still not kept.)
- **It runs as the commit last deployed has it.** This command notes the commit of each
  deploy that ends well, and a project's own command runs from a copy at that commit:
  its file of commands and its scripts both. A command added to the repository is there
  to run after the next deploy, which a slip let through. Which actions are deploys is
  this list's to say: a kit's `deploy` is one, and a `deploys example-web <action>[,...]`
  line names a project's own (an apply; where it takes no commit, what is noted is the
  branch as that run had it). `devbox-deploy list` shows the commit on record.
  - Where this box has no deploy to that env on record, it is the branch as it is now,
    and the slip is for the branch as the operator saw it, as for any action. That is
    so for every project until its next deploy through this box.
  - A rollback does not move the note: the commands stay those of the last deploy.
  - The note counts for the repository, the branch and the kind of env (open or touch)
    it was made for. Change one of them in this list and there is none.
  - If the commit on record is no longer on the branch (its history was rewritten), a
    command of the project's own is refused and says so; the next deploy notes a new one.
- **Files of secrets are this list's to give**: a `vaultfile` line may name a command
  of the project's own, which then goes only by a slip that names it. `unkept` may name
  one that a `look` line names. (In a project with a `commands` line, a `vaultfile`
  line's action name is no longer checked against the list: a misspelt one is taken
  for a command of the project's own. `devbox-deploy list` shows each as the list has it.)
- **It runs with the env's change logins**, on the project's servers too. That a command
  on a `look` line changes nothing is the project's code to keep, as for any plan; what
  stands behind it is that the commit was reviewed and a deploy of it was let through.
- A name the project's file does not have, or a line this box will not run, is refused
  by line number once the run has its copy, and a slip is not spent on it. The file is
  plain text: a character that is not (a line break only some editors show) refuses it.
  The operator's machine cannot know what the file holds, so `allow` for a misspelt
  name goes through; the slip it makes covers nothing.
- The operator's machine asks the box for such a slip as what it is (`own=<name>`): a
  box whose list has that name as an action refuses, and so does the other way round,
  so that what was shown before the touch is what can run.

### The logins

Master on your machine, in the protected folder:
`~/.config/devbox/<profile>/deploy-cred/<project>/<env>/<base|change>/`, holding any of

| | |
|---|---|
| `env` | `NAME=value` lines for the run's environment. `GH_TOKEN` also becomes git's password for https remotes (through the run's own `~/.gitconfig`). |
| `home/` | files for the run's home, e.g. `home/.ssh/id_ed25519`, `home/.ssh/known_hosts` |
| `repo/` | settings files placed in the project copy, e.g. `repo/deploy/config/.env.provision.prd`. A link is followed: to the master file in the secrets folder, so there is one master copy, or, for a `settings` line with `keep=`, to a copy of the named settings alone (under `deploy-cred/.kept/`, made anew at each delivery). |

Deliver a folder with `devbox deploy credential <project> <env> <base|change>`. On the box
it is readable by root alone (`/etc/devbox/deploy/cred`) and does not depend on the vault
being unsealed.

**Keys made on the box.** A sign-in that works by a key pair needs no master copy
anywhere: the private half is made on the box, as root, stays in `/etc/devbox/deploy/key/`
and is never printed; the command prints the public half, which is what the other side is
given and is not a secret. `renew` makes a new pair.

- `devbox deploy azure-key <project> <env> <base|change> [app=<id> tenant=<id> [subscription=<id>]]`
  — a certificate for an Azure app (service principal). A certificate has to have an end
  date: ten years away, or sooner with `days=<n>` when the key is made. A run warns in the
  last 30 days. A run signs in with it into its own home
  (`az login --service-principal … --certificate`).
  Where the list says what the sign-in may do and `az` on your machine is signed in, the
  same command sets Azure up as well: it shows what it will do and asks, then makes (or
  updates) an app named `devbox-deploy-<project>-<env>-<level>` whose one credential is the
  public half, gives it the listed rights, and records its ids on the box. In the list:

  ```
  azure example-web dev base Virtual_Machine_Contributor /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Compute/virtualMachines/<vm>
  azure example-web dev base Key_Vault_Secrets_User      /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<vault>
  ```

  A role's name is written with `_` for its spaces; the resource is written whole, and a
  whole subscription or resource group is refused. A right the app has that the list does
  not name is reported, and taken away with `prune` (which, given to `setup`, also clears
  settings links the list does not name: see below). Not signed in: the command says how,
  and is run again. Without `azure` lines it only prints the public half, to hand to Azure
  yourself (then `app=<id> tenant=<id>`). Sign out again when done (`az logout`): that
  sign-in is your own, and can do far more than the app. Rehearsed against a stand-in
  `az` only.
- `devbox deploy ssh-key <project> <env> <base|change> [host=<server>[:port] …]` — an SSH key
  for a server's `authorized_keys`. `host=` records that server's own key as it answers
  now; compare the printed fingerprint with the server's once. A run gets the key as
  `~/.ssh/id_ed25519` and the recorded servers as its `known_hosts`, so it reaches no
  server that was not recorded.

- `devbox deploy github-key <project> <env> <base|change> [write]` — a key for the project's
  repository alone (a GitHub deploy key), in place of a token: nothing to paste and no end
  date. With `gh` signed in on your machine the same command puts the public half on the
  repository, after asking; read-only unless `write` (a deploy that pushes its records
  needs it). The project's line in the list gives the repository as
  `git@github.com:<owner>/<name>.git`. A run trusts GitHub's published host key and no
  other. Like a token, a key with `write` can push to any branch the repository does not
  protect. Rehearsed against a stand-in `gh`; the run's side against GitHub itself.

A run can read its key while it runs. Rehearsed against a server (SSH) and a stand-in
`az`; not yet against a real Azure app.

### Pushing a project's secrets to its Key Vault

A project that has a command of its own for this (the orca kit's `kv-push.sh`, with the
project's list of which file becomes which secret) runs it here as two actions, a plan
and the push. The files of secrets that command reads are not in git, so the list says
where the pipe gets them: from the box's vault, for those actions alone.

```
action    example-web secrets-plan plan  env ENV={env} deploy/scripts/secrets/kv-push.sh
action    example-web secrets-push apply env ENV={env} deploy/scripts/secrets/kv-push.sh --confirm
vaultfile example-web prd secrets-plan,secrets-push deploy/secrets/prd/.env example-web.deploy.secrets.prd
azure     example-web prd change Devbox_Secrets_Push /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<vault>
```

- A `vaultfile` line names a plan or apply action (never a read one), a path in the
  project, and an entry of the box's vault. When a run of that action begins, the pipe
  reads the entry as root and the run's user writes the file into its copy (not
  through a link the project holds). No other action's run is given it. When the run
  ends its whole copy is removed (the run says so if any of it could not be). Each
  entry given is a line in the action log. A
  sealed vault stops the run with what to do.
- The file is the one you keep, to the byte. `devbox vault refresh` (on a locked vault)
  stores a `.env` as its values, for a session's linked file, and beside them the file
  itself; entries loaded before this need one more `refresh`. A file that is older than
  the values it stands beside is refused, so an old one is never pushed in silence.
- A last word `values` on the line asks for a `.env` as its values: one `NAME=value` a
  line, without the comment and blank lines, the same file a session's link shows. (What
  stands after a value on its own line stays, as it does there. A value over several
  lines cannot be kept this way and stops the run: it belongs in a file of its own.) For a file
  that is pushed whole as one Key Vault secret and is too large with its comments (a
  secret holds 25,600 characters at most).
- `Devbox_Secrets_Push` is a role of this tool's own: read a vault's details, read its
  secrets and set them (a new value over an old one included), and nothing that deletes
  one. `deploy setup` makes it in the subscription the first time a list names it, and
  will not use a role of that name that allows anything else. **In a touch env it goes
  on the `change` login**: `base` is given to every run, the ones that need no slip
  included, and the list is refused if it says otherwise. (That `change` login then
  needs every other right its plan and apply runs use, as it does anyway.)
- After you change a secret: `devbox vault refresh <project>`, then the plan, then the
  push. In a touch env each needs a slip that names it; a slip for the push covers a
  plan that is given no file the push is not (`devbox deploy allow <project> <env>
  secrets-push`, then the plan, then the push). A slip for a deploy covers neither. An
  action that is given files of secrets takes no `{commit}`.
- The project's command may end with a status of its own for "something would change"
  (the kit's is 2); the pipe reports any status but 0 as FAILED, with the number.

An earlier version had a program of its own for this, `secrets-push`. `configure --admin`
removes it from a box (the script, its user, its list and its Azure login's password).
If you made that Azure login, delete it in Azure too: the app `devbox-secrets-push` and
its role assignments (not the role `Devbox Secrets Push`, which is used above), and
remove `push-credential.json` and `push.list` from the profile's folder on your machine.

What it does not close:

- **The branch's code is handed the secrets.** In an open env that is whoever can put
  code on the branch, with no touch; in a touch env, the code of the branch you saw.
  The run's output hides what it was given, as a best effort: each value and line of
  the files, with and without its quotes, the comment after it and the name before it,
  if it is 8 characters or longer. A shorter one, or one a command prints changed
  (encoded, split, part of it), would show. The output is kept in
  root's files and read with `devbox-deploy output`.
- The login that runs these actions can set secrets in its vault whenever it runs, a
  deploy included.
- A run that is killed outright leaves its files in its own user's folder (closed to
  everyone else) until that project and env's next run.

### Adding a project

1. **List it** in `~/.config/devbox/<profile>/deploy.list`:

   ```
   project  example-web git@github.com:example/example-web.git
   env      example-web dev open
   action   example-web status read  deploy/status.sh {env}
   action   example-web deploy apply deploy/release.sh {env} {commit} --apply
   github   example-web dev base write
   azure    example-web dev base Key_Vault_Secrets_User /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.KeyVault/vaults/<vault>
   settings example-web dev base deploy/config/.env.provision.dev secrets/example-web/provision.dev.env
   ```

   An `env` is `open`, or `touch` for one that needs your go-ahead. An action's level is
   `read` for a read-only command, `plan` for a plan that may write, `apply` for a change;
   leave out every flag that weakens a check. `github` gives that env and level a key of
   its own for the repository, read-only or `write`. `azure` gives its Azure sign-in one
   right on one resource. `settings` names a file the deploy reads that is not in git:
   where it goes in the project, and its master under the profile's folder. A last word
   `keep=NAME,NAME` hands over those settings of the master and nothing else of it, so a
   master that also holds a platform token (one a setup job needs and a deploy does not)
   stays one file:

   ```
   settings example-web prd base deploy/config/.env.provision.prd secrets/example-web/provision.prd keep=ENV,VAULT,SITE_HOST
   ```

   Your machine makes the copy, one line `NAME=value` for each name, each time a login is
   delivered (`setup`, or `credential`); the master is not changed. Such a master is
   blanks, comments and `NAME=value` lines, each value on its own line in plain
   characters. It refuses, before it changes anything and by line number alone, when a
   named setting is not in the master, when a kept line holds more than its one value,
   when a line is of another shape or has a command or shell expansion anywhere on it
   (`$(`, a backtick, `${`, `$[`, `$'`), or when a value runs past its line. Change the
   master or the names, and run setup again: the box has what was delivered last. Taking
   a login's last `settings` line away removes, at the next setup, what setup delivered
   for it. A login the list gives settings has its `repo/` made anew at each delivery, so
   a link you put there by hand goes; one the list gives none keeps a `repo/` you filled
   by hand, and setup says so when it finds links there that the list does not name (as
   after moving a line that an older setup delivered). `devbox deploy setup <project>
   <env> prune` takes those away too, on your machine and on the box. One master is
   named one way: with `keep=` on every line that names it, or on none. One place in the
   project is named by one `settings` line of an env. `keep=` does not take back a token that a whole file already carried to
   the box: runs since then were handed it, so change that token. And a master under
   `secrets/` is also loaded into the box's vault with the rest of that folder: the
   session sees it only if `secrets.map` names it. `vaultfile` gives one action a file
   of secrets from the box's vault
   (above).
2. **Set it up**: `devbox deploy setup <project> <env>`, with `gh` and `az` signed in on
   your machine. It installs the list on the box if the box's is older, makes the keys on
   the box, shows what it will change on GitHub and in
   Azure and asks, and delivers the settings files. Safe to run again. If `az` is not
   signed in it asks you to sign in, in a folder of its own, and ends that sign-in when it
   is done. After a later change to the list, the same command again brings the box, GitHub
   and Azure in line with it; add `prune` to take away Azure rights the list no longer
   names, and with them, for a login the list gives no settings, every link in its `repo/`
   (yours by hand included) and the settings files the box holds for it, whether or not
   a trace of them is left on your machine; what else such a login holds here (an `env`
   file, a `home`, real files in `repo/`) is sent again as it is on your machine. Each
   login without settings is a step as root on the box, so prune asks for the security
   key even when there turns out to be nothing to take.
3. **Try a read action**, then a plan, then a deploy of the lowest env.
4. **Remove the login user's own way in** to the same places — its cloud sign-in, token,
   SSH key. Until then this is a convenience, not a barrier.

What has no key pair (a token, a password) still goes in a login folder's `env` file and
is delivered with `devbox deploy credential`; a server reached over SSH gets its key
with `devbox deploy ssh-key`.

A deploy tool the project needs must be installed for every user of the box: the deploy
users have no use of the login user's home.

### What it does not prevent

- **The command comes from the project's branch.** Whoever can put code on that branch
  decides what runs with these logins: at once in an open env; in a touch env, once you have
  made a slip for the branch with that code on it. Keep an env `touch` when that matters, and give its `base` login only what
  reading needs.
- **It is no barrier while the login user still holds logins of its own** that reach the
  same places (a cloud sign-in, a repository token, an SSH key), or has sudo or docker.
  Moving a project here is finished when those are gone.
- A slip names the commit you were shown, by its first line: it says nothing about what
  that commit holds. Whoever can put code on the branch decides what a deploy runs.

**To look at again.** Known and left as they are for now:

- A login with write access to the repository cannot change a protected branch, but it
  can write the notes the orca kit keeps there (which build belongs to a commit, which
  release an env runs, which commits passed the full check). A run in an open env, or
  anyone else who can push to the repository, could change what a later run in a touch
  env trusts, after the touch as well. A rule on the repository for who may
  write those notes would close it; that is the project's or the kit's to add.
- A private key made here is good for as long as its certificate (ten years by default)
  and works from anywhere once copied. Only root on the box reads it; whoever controls
  the box's cloud account can take a copy of its disk. `azure-key ... renew` replaces one.
- Settings files that hold names and no secrets could live in the project's repository;
  the `settings` lines and their delivery would then not be needed.
- `values` on a `vaultfile` line is a bridge: it drops a .env's comments here because the
  orca kit's push uploads such a file whole, and Key Vault refuses one over 25,600
  characters. When the kit drops them itself (or says the file is too large), the word
  comes off the lists, and the option can go.
- `devbox deploy stop`, `output` and `list` are asked through the login user, whose shell
  could answer for them. A stop by the vault admin key would need a narrow way for that
  user to stop a run's units.
- Keys that a project's own server setup put on its repository (one for each server)
  may be left over from an earlier way of deploying. They are the project's to remove.

### Builds

Where the toolchain installed Docker's rootless start script, each deploy user can have a
Docker daemon of its own, without root (`devbox-deploy-docker@<user>.service`). A run
starts its user's daemon, gets `DOCKER_HOST` set to it, and stops it when the run ends. Inside its containers "root" is the
deploy user, so a build must not ask for another user id (`--user 1000:1000` cannot write
to a mounted folder). There is no user session behind these daemons, so container
resource limits (`--memory`) are not applied.

Rehearsed on a throwaway box with a made-up project and fake logins: open and
slip-covered runs, refusals, a build in a container, and a run that finished after its
caller's connection was cut. Also: a production run with an SSH key, an
Azure key and a slip together, and stopping a run.

## The protected secrets folder (macOS)

`~/.config/devbox` holds the master copies: every profile's secret files, `secrets.map`
and `vault-keys.json`. As plain files any program running as you can read them, and a
lost laptop exposes them.

```
devbox secrets init      # choose a password; copies the folder into an encrypted image and checks the copy
devbox secrets open      # ask for the password and open it
devbox secrets close     # eject it
devbox secrets status
```

**It closes itself.** Thirty minutes after it was opened, or last used by a devbox command
that reads it, a small background watcher closes the folder. It never forces: while a
program still has a file in it open (an editor, a terminal sitting in the folder) it
waits and tries again, so an unsaved edit is not lost. `devbox secrets status` shows the
time. `DEVBOX_SECRETS_AUTOCLOSE=<minutes>` in your shell profile changes it; `0` turns it
off.

The image is `~/.config/devbox.sparseimage` (AES-256) and it opens **at**
`~/.config/devbox`, so open it is the same folder: edit, add, delete and search as before.
Closed, the folder is empty and the image is one scrambled file that is safe to copy
anywhere as a backup. Commands that read the folder (`vault …`, `configure`, `up`, `deploy allow`
and `setup`) ask for its password and open it when it is closed; with no terminal they
stop with "open it first: devbox secrets open".

- `init` keeps the plain folder as `~/.config/devbox.plain-<date>`. It still holds
  everything; remove it yourself once you are happy with the protected one.
- The password is the only way in. Keep it in your password manager and on paper. When
  macOS offers to remember it in the keychain, say no.
- While the folder is open, programs running as you can read it. It protects the closed
  state: theft, backups, and malware that is not there at the right moment.
- Opening with Touch ID is not available yet: the tool it needs does not install on
  macOS 14.

## Touch ID to log in to the box (macOS)

(A Mac that cannot make such keys by itself can use the Secretive app instead: create
keys named `devbox-touch-vault` and `devbox-touch-login` there and set
`TOUCHID_AGENT_SOCK` in the conf.)

Optional. The CLI logs in as the login user with a key held by the Mac's Secure Enclave,
so each login needs your finger and the key cannot be copied off the laptop.

1. `devbox setup`, on a terminal. It makes the key inside the Secure Enclave (macOS asks
   for your fingerprint once); no extra app is needed.
2. Setup then adds the key to the box over today's login, logs in once with the
   new key alone to prove it, and only then writes `LOGIN_PUBKEY_FILE` to the profile.

**One touch covers a burst of commands.** The first command opens one login and the
commands after it share that login; it closes `LOGIN_REUSE` seconds (default 120) after
the last of them ends. So `devbox vault status` four times in a row is one touch.

**A session that forwards your agent takes one more touch.** `devbox ssh`, and the repo
pull inside `devbox configure`, get a connection of their own. sshd keeps a forwarded
agent open for as long as its connection lives, so sharing the login would leave your
agent reachable on the box for two minutes after the session ended. What is forwarded is
your ordinary agent, never the Touch ID agent.

What this does and does not do:

- While a shared login is open, any program running as you on the laptop can use it
  without a touch. That is the price of one touch per burst; lower `LOGIN_REUSE` to
  shorten it.
- **The keys that worked before still work.** Until the old key is taken out of the
  box's `~/.ssh/authorized_keys`, Touch ID is a convenience, not a lock. Remove the old
  key only after the new one has worked for a while, and keep the admin user as the way
  back in.
- Your own `ssh`, `scp` or editor connections do not go through this; only the `devbox`
  CLI does.

### Making it a lock: `devbox admin login-lock`

```sh
devbox admin login-lock          # only the Touch ID key logs in as the login user
devbox admin login-lock --undo   # back to the login user's own authorized_keys file
```

It moves the login user's list of accepted keys to a root-owned file that holds the
Touch ID key alone, and tells sshd to read only that. The older keys stop logging in as
the login user, and nothing running as that user can add a key. It shows which keys are
accepted today and asks you to type the box's name first.

After the change it makes a fresh login with the Touch ID key. If that fails, it takes
the change back at once over the connection that is still open. The admin user and the
provider's console stay as ways in.

Your own `ssh`, `scp` or editor connections that use an older key stop working; use
`devbox ssh`. A new laptop's key has to be installed as the admin: run the command again
from the new laptop.

## Machine identity — box-to-box SSH (unattended runs)

A deployed devbox is sometimes the **operator** for *another* deployment: the Linux
devbox stands up and drives the `win-test` Windows appliance (`devbox -p win-test up`,
then `/win-test` per run). For a scheduled/unattended run there is **no forwarded Mac
agent** on the box, so the box needs its **own resident SSH key** — and copying your
personal key onto a cloud box is exactly what the spec forbids.

So `configure` (and therefore every `up`) **auto-provisions a machine identity on each
Linux box**: an ed25519 keypair at `~/.ssh/id_ed25519` (`0600`), **generated on the box**,
created only if absent — an existing key is never overwritten (a missing `.pub` is
re-derived from the private half). Spec: `docs/devbox.spec.md` A6.

- **Why no passphrase:** the key exists *for* unattended use — there is no human or
  keychain in a scheduled run to unlock it. The compensating controls are scope and
  revocability, not a passphrase.
- **Scope:** the key grants access **only where its pubkey is explicitly authorized**
  (e.g. baked into the win-test appliance's `authorized_keys` at provision time). It is
  never a copy of a device key, so your personal key's blast radius is untouched.
  Linux boxes only — Windows boxes are SSH *targets*, not clients, and get none.
- **How it wires up win-test:** `targets/win-test.conf` keeps the default
  `SSH_PUBKEY_FILES="$HOME/.ssh/id_ed25519.pub"`, which is evaluated **on the machine
  running `devbox -p win-test up`** — the Linux devbox. Because the machine identity is
  auto-provisioned there, that default now works out of the box: the appliance
  authorizes the Linux box's machine key, and unattended `/win-test` runs log in with it.
- **Operator tools come with it:** `configure` also installs the **Azure CLI** on each
  Linux box (Microsoft apt repo, idempotent) — the box needs `az` both to stand up the
  appliance and per run (`az vm start`). And for appliance profiles (those with `CI_DIR`
  set), `up` writes **`~/.config/devbox/<profile>/runner.env`** — the box identity +
  tunables the `/win-test` runner reads; it's regenerated on every `up`, so a re-created
  appliance's fresh IP lands there automatically.
- **Ori comes too:** `configure` installs OpenRouter's **Ori** CLI (`ori` / Ori Code) into
  `~/.local/bin` on each Linux box if it isn't already there. Run `ori login` once on the
  box yourself; upgrade with `ori update`.
- **Revoke:** remove the pubkey from the target box's `authorized_keys` (or re-provision
  the target after dropping it from `SSH_PUBKEY_FILES`). **Rotate:** delete
  `~/.ssh/id_ed25519{,.pub}` on the box, re-run `devbox configure` (generates a fresh
  pair), and re-authorize targets.
- **Check before you rely on it:** `devbox -p <profile> doctor` verifies the operator
  prereqs with actionable failures — the pubkeys in `SSH_PUBKEY_FILES` exist, a
  **resident** private key is present (an ssh-agent alone only covers interactive use),
  and the profile's provider CLI is installed + logged in (`az` for Azure profiles,
  `doctl` for DigitalOcean). `up` runs the key checks itself before touching the
  provider, so a missing identity fails loudly up front instead of deep in a render.

**Still manual, by design** (interactive/one-time operator steps — `doctor` verifies
them, nothing automates them): `az login` (or `doctl auth init`; the `az` *binary* is
auto-installed on Linux boxes, the *login* is yours), setting `SUBSCRIPTION_ID`, and
editing `targets/<profile>.conf`.

## Linux test appliances (the `lin-test` profiles)

A Linux box that exists to run a project's full check off the shared devbox, and is
deallocated unless a run is happening. There are two, `lin-test` and `lin-test-2`, so
checks run side by side; what follows is the first, and the second is made from it. Why: [../docs/lin-test.overview.md](../docs/lin-test.overview.md);
contract: [../docs/lin-test.spec.md](../docs/lin-test.spec.md).

```sh
cp deploy/targets/lin-test.conf.example deploy/targets/lin-test.conf   # set SUBSCRIPTION_ID
devbox -p lin-test doctor     # machine key + az login
devbox -p lin-test up         # RG + NSG + VM, first boot, test prerequisites, idle monitor
devbox -p lin-test down       # deletes the resource group; nothing billable is left
```

Run these **on the Linux devbox**: the appliance authorizes the key of the machine that
ran `up`, and `up` writes `~/.config/devbox/lin-test/runner.env` there for `/lin-test`.

`/lin-test` spreads runs over every appliance on its list (`lin-test lin-test-2`; one
line in `claude-config/scripts/lin-test.sh`). Each further one is the same profile under
another name — copy the conf, change the four names in it as the example says, and `up`:

```sh
cp deploy/targets/lin-test.conf deploy/targets/lin-test-2.conf   # RESOURCE_GROUP, DROPLET_NAME, FIREWALL_NAME, TAG
devbox -p lin-test-2 up
```

An appliance on the list that has not been stood up is simply left out.

What `up` does differently for this profile, because it sets `CREDENTIAL_FREE=1`:

- **First boot is `cloud-init.appliance.yaml`**, handed to `az vm create` as custom data.
  The login user is created key-only by Azure from `SSH_PUBKEY_FILES` — there is no
  password on the VM — and cloud-init moves sshd to `SSH_PORT`, the only port the NSG
  admits. `NODE_MAJOR` picks the Node line; keep it on the devbox's.
- **No `configure` payload**: no clone of this repo, no Claude config, no forwarded agent
  (`devbox -p lin-test ssh` does not forward one either), no session secrets.
- **No vault**: `up` skips it and `devbox -p lin-test vault …` refuses.
- **Toolchain** = the test prerequisites below, plus the work area `CI_DIR` (default
  `/srv/ci`), PowerShell 7 (the `powershell` snap), and a check that node, corepack,
  git, rsync, jq, flock and pwsh are present.
- **Idle monitor** (because `IDLE_MINUTES` is set): the VM gets a system-assigned
  identity holding one action — deallocate — on itself, and a systemd timer that uses it
  when no run holds the lock and the box has been idle that long. `systemctl list-timers
  devbox-idle-monitor.timer` and `/var/log/devbox-idle-monitor.log` on the box show it
  working.

`OS_DISK_GB` / `OS_DISK_SKU` size the OS disk, which is the only thing that persists
between runs and is billed while the box is off.

## Test prerequisites — Docker + Playwright (Linux)

Every Linux box gets the general-purpose prerequisites for running a project's
**Docker-backed integration tests** and **Playwright / headless-Chromium tests**, so no
project needs its own sudo step first. It is the Linux side of the `toolchain` layer:
`up` converges it after the vault + secrets steps, and `devbox toolchain` re-runs it on
its own. Implementation: `install_test_prereqs` in `deploy/os/linux.sh`.

| Part | What | Idempotency |
|---|---|---|
| Docker Engine | Ubuntu's `docker.io` (one install path — no docker-ce repo), `systemctl enable --now docker`. | `dpkg` check skips apt; `enable --now` is a no-op when already on. |
| BuildKit (buildx) | Ubuntu's `docker-buildx`, from the same archive as `docker.io` so the two match (never Docker's `docker-buildx-plugin`, which goes with docker-ce). Needed by any `DOCKER_BUILDKIT=1 docker build`, e.g. a build using cache mounts. | Same `dpkg` check and apt transaction as `docker.io`. |
| Docker without sudo | `eddyg` is added to the `docker` group. | Checked with `id -nG` first; `usermod -aG` only when absent. |
| Chromium libs | The apt set `playwright install-deps chromium` installs on Ubuntu 24.04 (list pinned in `linux.sh` from Playwright's `nativeDeps.ts`, `--no-install-recommends`). **No browser build** — each project pins its own via its Playwright package. | `dpkg` check; a converged box never touches apt. |
| AppArmor grant | `/etc/apparmor.d/playwright-chromium`: `flags=(unconfined)` + `userns` for `~eddyg/.cache/ms-playwright/chromium*/chrome*/{chrome,headless_shell,chrome-headless-shell}`. Loaded with `apparmor_parser -r`; `apparmor.service` reloads it on boot. | Rewritten + reloaded only when the content differs; re-loaded if on disk but not in the kernel. |

- **docker-group membership is root-equivalent** (the socket lets you mount `/` into a
  container as root). It goes to the box's single primary user only — the same stance as
  that user's passwordless sudo — and **takes effect at the next login**: a shell that was
  open during `up` keeps its old group set, so open a fresh `devbox ssh` before `docker ps`.
  The DO cloud firewall (inbound tcp/2222 only) sits outside the box, so a container's
  published port is never reachable from the internet even though Docker rewrites the
  box's own iptables.
- **Why an AppArmor profile.** Ubuntu 24.04 sets
  `kernel.apparmor_restrict_unprivileged_userns=1`, under which Chromium cannot create
  the user namespace its own sandbox needs and fails to launch. The profile grants that one
  capability to Playwright's Chromium binaries only. Deliberately **not** done: setting the
  sysctl to 0 (weakens the whole box) or running Chromium with `--no-sandbox`. The profile
  is installed only while the sysctl reads 1; with it at 0 there is nothing to grant. Site
  overrides go in `/etc/apparmor.d/local/playwright-chromium` (the managed file is
  overwritten on every converge).
- **Exactly one profile may attach to those binaries.** If a project's own test script
  drops a second profile on `~/.cache/ms-playwright/chromium*/...` (a per-project
  `<proj>-test-chromium`), both match with the same literal prefix, the kernel reports
  *conflicting profile attachments*, runs Chromium plain-unconfined, and the sandbox fails
  as if no grant existed. `toolchain` fails its verify on that and names the file; remove
  it (`sudo apparmor_parser -R <file> && sudo rm <file>`) or park it under
  `/etc/apparmor.d/disable/`. Project scripts should skip their own profile when
  `playwright-chromium` is loaded.
- **In a project** (no sudo): `npx playwright install chromium` downloads the pinned
  browser into `~/.cache/ms-playwright`, where the grant applies. Then
  `~/.cache/ms-playwright/chromium-*/chrome-linux*/chrome --headless --no-first-run
  --disable-gpu --dump-dom about:blank` must exit 0.
- **What `toolchain` verifies** (in a fresh SSH session, so the docker group is real):
  `docker` enabled, `docker info` **without sudo**, `docker buildx version`, every
  Chromium lib installed, and the profile present in
  `/sys/kernel/security/apparmor/profiles` (`sudo aa-status | grep playwright` by hand).
  The browser launch itself is only checkable once a project has installed a browser —
  provisioning stops at "profile loaded".

### Who installs it, and Docker without root

Everything above that needs root is one script (`toolchain_root_script`), delivered like
the root part of `configure`: with the login user's sudo while it has it, as the admin
user (a touch of the security key) once it does not. `devbox toolchain` therefore keeps
working after the final lock-out.

The box runs **two Docker daemons**:

| | The system daemon | The rootless daemon |
|---|---|---|
| Runs as | root | the login user, inside a user namespace |
| Who may use it | members of the `docker` group, which is root in all but name | the login user alone |
| Root in a container is | root on the box | the login user on the box |
| Lives | always | from the login user's first login to its last logout (a user service, no lingering), about two seconds to start |
| Images and volumes | `/var/lib/docker` | `~/.local/share/docker`: a separate set, pulled again |

`DOCKER_DEFAULT` in the profile says which one a session's plain `docker` means:

`devbox setup` makes this choice for a profile that has the admin user: it asks once, adds
`DOCKER_DEFAULT=rootless` to the profile, and (when the box exists and you say yes) runs
`devbox toolchain` to apply it. A profile that already names a daemon is left as it is; to
go back, change the line to `system` and run `devbox toolchain`.

- `system` (the default): as before.
- `rootless`: sshd sets `DOCKER_HOST=unix:///run/user/<uid>/docker.sock` for every ssh
  session of the login user, from a root-owned file
  (`/etc/ssh/sshd_config.d/95-devbox-docker.conf`). It applies to logins made after the
  change; a tmux server started before it keeps the old meaning until it is restarted.
  A program that is not started from an ssh session (a user timer) must set the variable
  itself.

The same root-owned file also sets the login user's `PATH`, so that tools a project
installs for that user alone are found by every program and not only by a shell that read
the user's startup files: `~/.local/bin` (where `devbox toolchain` has corepack put
`pnpm` and `yarn`), `~/.dotnet` and `~/.dotnet/tools`. They come after the system's own
folders, so nothing in that home hides a tool the box manages; and it is for the login
user alone, so the admin's and root's `PATH` hold nothing of that home. With
`DOCKER_DEFAULT=system` the file is `96-devbox-path.conf` and holds the `PATH` only
(sshd obeys one `SetEnv` line for a user, so the two values share a line and a file).
Like the Docker setting it applies to logins made after the change: a tmux server, or an
editor's remote server, started before it keeps its old `PATH` until it is restarted.

The rootless start script is Docker's own (`contrib/dockerd-rootless.sh`, tag
`docker-v29.1.3`, Apache-2.0), kept unchanged in `deploy/box/` because Ubuntu's package
leaves it out; root installs it to `/usr/local/bin`, and the unit to `/etc/systemd/user`.

What differs on the rootless daemon: a container cannot bind a port below 1024, cannot
reach the box's own `127.0.0.1`, and `--privileged` or a mount of `/` gives it only what
the login user can already read. Rehearsed on a throwaway box: containers, a published
port, a BuildKit build, a bind mount (files come out owned by the login user), and the
SQL Server image the .NET tests start.

## Secrets — the on-box vault

App secrets are served by an **OpenBao vault running on the devbox in production mode**,
bound to `127.0.0.1`. It's reachable **only from inside an SSH session**, so your SSH
login is the access gate. Storage is a `file` backend — the vault's data is **encrypted
at rest on disk** ("sealed") and unusable until you unseal it with your key.

The durable home for the *values* is your **laptop**: keep one plaintext file per
project under `~/.config/devbox/<profile>/secrets/` (the `SECRETS_DIR` in your config):

```
~/.config/devbox/<profile>/secrets/myapp.env     # KEY=value lines, edited in your editor
```

**File mode.** Not every secret is an env: deployment config that can't live in the
repo (a `.sql` enablement script, a `.pem` key, an `.xml` config) goes in the same
tree and rides the same pipeline. Anything that **doesn't** end in `.env` is stored
verbatim (base64 in the vault, under the reserved kv key `__file__`) and materialized
byte-for-byte on the box. The project name **keeps the extension** — that's what
distinguishes it from an env project of the same stem:

```
~/.config/devbox/<profile>/secrets/ramp-enablement.sql       # project ramp-enablement.sql
~/.config/devbox/<profile>/secrets/runegate/server.pem       # project runegate.server.pem
```

Hidden files (and anything under a hidden folder) are ignored, so `.DS_Store` never
lands in the vault. Everything else in `secrets/` is treated as a secret and pushed —
don't keep notes or READMEs in there. An `.env` may not define a variable named
`__file__` (it's the file-mode marker; `vault load` rejects it).

With many projects the flat pool gets cluttered — you can organize `secrets/` into
folders. Path separators join with dots to form the project name, so these are the
**same project** (`kash-cards.deploy.prd`, the name used with `vault load`, in
`secrets.map`, and as the vault path):

```
~/.config/devbox/<profile>/secrets/kash-cards.deploy.prd.env    # flat
~/.config/devbox/<profile>/secrets/kash-cards/deploy.prd.env    # foldered
```

Folders are laptop-side organization only — nothing on any box changes when you
reorganize. Two files that resolve to the same project name are an error (`vault load`
dies rather than letting one shadow the other), and `devbox doctor` verifies every
`secrets.map` project still resolves to exactly one local file.

Values are taken **literally** — `KEY=value` stores `value`; `KEY="value"` stores the
quotes too. `export KEY=value` is fine; comments/blanks/junk are ignored; CRLF is
tolerated.

**`devbox up` already does all of the vault setup** — it brings OpenBao up, runs
`init` on a fresh box (saving the unseal key + root token to
`~/.config/devbox/vault-keys.json` on your laptop), unseals, and loads every
secret file under `~/.config/devbox/<profile>/secrets/` (`.env` and file mode alike).
The individual commands below are only for granular control:

```sh
devbox vault up          # start + init/unseal (same readiness as `up`)
devbox vault unseal      # re-unseal after a reboot, from your saved key
devbox vault load myapp  # (re)push just one project to secret/myapp
devbox vault refresh myapp  # load myapp (or all, if omitted) + restart the
                            # session-secrets service so a live SSH session picks
                            # up the new values without a logout/login
```

After editing a `~/.config/devbox/<profile>/secrets/<proj>.env`, `devbox vault refresh <proj>` pushes
it to the vault and re-materializes the on-tmpfs `.env` in any active login session
(it restarts `devbox-secrets.service`). With no active session it just loads the
vault — the secret materializes on the next login. Omit the project name to refresh
every project, or pass a group prefix to refresh one family: `devbox vault refresh
qrypto-omni` loads every `qrypto-omni.*` project (dot boundary — `runegate` never
matches `runegate-infra`).

If the box reboots, OpenBao **auto-starts (sealed)** via its systemd unit
(`devbox-vault.service`), so the server is back up and `devbox vault unseal`
reopens it from your saved key (no re-init). If for some reason the server isn't running,
`devbox vault up` starts it and unseals in one step. (Server logs:
`~/.config/devbox/openbao.log` or `journalctl -u devbox-vault`.)

**Auto-seal TTL (optional).** Set `AUTOSEAL_TTL` (e.g. `5min`) in your profile's conf and the
vault re-seals that long after each unseal — a hard timer, reset on every `vault unseal`.
A systemd timer on the box (`devbox-vault-autoseal.timer`) does it, using a **seal-only**
token (policy `devbox-sealer`, capability `sys/seal` only — it can lock the vault but
**cannot read any secret**; root stays on your laptop). This re-locks a forgotten-unsealed
vault even after you disconnect. It does **not** wipe `.env` files already materialized to
tmpfs (those still die at logout) — it just blocks new reads/loads until you re-unseal.

Then, on the box, an app reads them:

```sh
source ~/.config/devbox/vault.env          # sets BAO_ADDR + BAO_TOKEN for this box
bao kv get -mount=secret myapp             # view
# inject into the environment (jq's @sh shell-quotes values, so spaces/specials are safe):
set -a; eval "$(bao kv get -mount=secret -format=json myapp \
  | jq -r '.data.data | to_entries[] | "\(.key)=\(.value|@sh)"')"; set +a
```

> Note: `@sh` makes *values* injection-safe, but the **key** becomes an env var name —
> so don't name a secret after a shell-sensitive variable (`PATH`, `LD_PRELOAD`,
> `BASH_ENV`, …). `vault load` only accepts `NAME=value` keys, which keeps this safe.

Tear the box down → its vault storage and keys are gone → on the next box, `vault up` +
`vault init` + `vault load` again (**re-init per box**: each box gets fresh keys).

### On-login materialization into app `.env` / config files (optional)

If your app reads a `.env` *file* (rather than env vars) — or a file-mode secret like a
`.pem`/`.sql`/`.xml` — devbox can materialize the vault secrets into those files **on SSH
login** and wipe them **when your last session ends** — keeping plaintext only in RAM
(tmpfs), never on the box's disk.

Opt in by creating a manifest at `~/.config/devbox/<profile>/secrets.map` (copy the format from
`deploy/secrets.map.example`) that maps each vault project to its destination path on the box.
It lives in that profile's external home (alongside its `secrets/` and `vault-keys.json`), so
each deployment has its own — and the dest paths are OS-specific (Linux `/home/...` vs Windows
`C:\...`). Example (`~/.config/devbox/default/secrets.map`):

```
frontend             /home/eddyg/apps/frontend/.env
backend              /home/eddyg/apps/backend/.env
ramp-enablement.sql  /home/eddyg/apps/backend/deploy/ramp-enablement.sql
```

`configure`/`up` then installs a hook + a systemd **user** service on the box. On login it
symlinks each project's secrets into its dest — KEY=value lines for an env project, the
original bytes for a file-mode one (a link into `/dev/shm` tmpfs); on the **last** logout
or dropped connection it wipes them (logind reference-counts your sessions, so a second
open session is never disturbed). The project name and the dest filename are independent,
so many apps can each use a plain `.env` (the directory disambiguates).

Caveats: the vault must be **unsealed first** (`vault unseal` from your laptop) — if it's
sealed at login the hook skips with a notice (`systemctl --user restart devbox-secrets`
after unsealing). Cleanup only removes the symlink + the RAM copy — never a real file you
placed there, nor your local `./secrets` or the vault. Plaintext still lives in RAM while
in use (inherent — see runtime exposure in the spec); this only removes the at-rest-on-disk
exposure of Case-2 file materialization.

> **"Logout" means your *last* session ends — including ones you forgot about.** Cleanup
> fires when logind stops your user manager, i.e. when **no** `eddyg` session remains. A
> **VS Code Remote-SSH** window leaves a `vscode-server` running on the box (a live
> session) even after you close the editor, so the wipe won't fire until that ends too —
> via VS Code's "Kill VS Code Server on Host" / "Close Remote Connection", its idle
> auto-shutdown, or a reboot. Same goes for a lingering `tmux`/`mosh`/backgrounded process.
> To confirm a wipe, check from *outside* a session (a root watcher) — logging in to look
> re-materializes it. (tmpfs is gone on reboot regardless.)

**Honest notes:**
- **Production mode**, single unseal key (1-of-1). The vault starts **sealed**
  (encrypted on disk); your **unseal key + root token live on your laptop**
  (`vault-keys.json`, `0600`) and the unseal key is fed in per session — the box never
  stores the unseal key.
- The box holds only a **scoped token** (policy `devbox-app`, limited to `secret/*`),
  not root — written to owner-only `0600` files (`vault.env`, `~/.bao-token`) for
  `load`/reads. Neither the unseal key nor any token is passed on the command line —
  they travel via stdin/env, so `ps` / `/proc/<pid>/cmdline` can't leak them.
- On a DigitalOcean droplet there's no swap, so `disable_mlock=true` doesn't risk
  paging secret memory to disk.
- **If `vault init` is interrupted** (SSH drops) after it initializes but before the
  keys reach your laptop, that box's vault is unrecoverable — `vault unseal` will tell
  you to tear down and re-provision. (No data lost; the durable copy is on your laptop.)
- Net: the vault is network-isolated (localhost-only) and sealed at rest — your SSH
  login is the gate. The residual is the inherent runtime exposure: any code running as
  `eddyg` while the vault is *unsealed* can read the scoped token, and a secret in use
  is plaintext in that process's memory.

## What you get (per the spec)

- Droplet `devbox` (Ubuntu 24.04, `sgp1`, `s-2vcpu-4gb`), user `eddyg` (passwordless sudo).
- SSH on **port 2222**, key-only, no root login, agent forwarding allowed.
- Firewall: **inbound tcp/2222 only**, outbound open.
- Toolchain: `git`, `gh`, Node LTS, Claude Code CLI, Azure CLI (installed by `configure` —
  the box operates Azure-hosted peer deployments like win-test; the sign-in is yours to
  give. On a box that is locked out, give it the narrow one, `devbox test-login`, and
  not your own: whatever runs as the login user holds whichever is there).
- Test prerequisites (installed by `toolchain`, which `up` runs): Docker Engine and its
  buildx (BuildKit) component, with `eddyg` in the `docker` group, the shared libraries
  for Playwright's Chromium, and the `playwright-chromium` AppArmor userns grant — see
  [Test prerequisites](#test-prerequisites--docker--playwright-linux).
- `claude-config/` installed into `~/.claude` via `install.sh`.

## First-session auth (interactive, no secrets at rest)

- **git** works immediately via your forwarded key.
- **Claude**: run `claude` and log in.
- **GitHub API**: `gh auth login` (git itself already works via SSH).

## Security notes & gotchas

- **Agent forwarding only after the host key is pinned.** The CLI's first contact to a
  box is **without** `-A`; it pins the host key (`accept-new`), and only then does
  `configure`/`ssh` forward your agent with strict key checking. This stops a MITM on
  first connect from harvesting your forwarded agent. Residual: the host key itself is
  trusted on first use (TOFU) — for maximum assurance, read the box's host-key
  fingerprint from the DigitalOcean console and pre-seed `known_hosts`.
- **GitHub host keys are pinned on the box.** `cloud-init` fetches GitHub's host keys
  over TLS into `/etc/ssh/ssh_known_hosts`, so the box's clone uses strict checking (no
  TOFU on GitHub). If that fetch fails at boot, the first clone fails loudly rather than
  trusting an unknown key.
- **Recovery if a box gets stuck mid-boot.** SSH is reachable only on 2222 *after*
  cloud-init applies the port change; the firewall blocks 22 the whole time. If
  cloud-init fails before that (or sshd can't bind 2222 — in which case `devbox-ready`
  is deliberately not written and `up` reports a timeout), use the **DigitalOcean web
  console** to get in.
- **Bad-VM detector (auto-recreate).** DigitalOcean occasionally hands you a droplet that
  boots "active" but is wedged at the hypervisor — no SSH, no ping, the web console won't
  even attach. That's infrastructure, not your config. `up` detects this fast: during
  provisioning it temporarily allows **ICMP from your public IP only** (auto-removed when
  done) and pings for liveness. No response within `LIVENESS_TIMEOUT` (default 240s) ⇒
  bad VM ⇒ it destroys the droplet and recreates on a fresh host (up to
  `PROVISION_ATTEMPTS`, default 2). It also catches a box that dies *mid-install*
  (`DEATH_STREAK` consecutive missed pings after being alive). Tune via your profile's conf;
  set `LIVENESS_PROBE=off` to disable (falls back to the SSH-only `READINESS_TIMEOUT`
  wait). A single dropped ping never triggers a false verdict — liveness needs only one
  success, and "died" needs a sustained streak.
- **Ubuntu 24.04 SSH socket.** 24.04 socket-activates SSH, so the listening port is
  set by `ssh.socket`, not just `sshd_config`. `cloud-init.yaml` overrides both, then
  verifies sshd is actually listening on the port before signaling ready.
- **Two operator machines.** Register both public keys in `SSH_PUBKEY_FILES` so you
  can reach the box from either. No state to sync between them.
- **`SSH_PUBKEY_FILES` paths can't contain spaces** (space/newline-separated list).
- **`down`** deletes the droplet + firewall and prunes the box from your `known_hosts`,
  but **leaves your DigitalOcean SSH keys registered** (public, free, reused — see spec
  D4 carve-out).
- **Supply chain.** `cloud-init` installs Node via the NodeSource script and `gh` /
  Claude Code from upstream over TLS — inherent to from-scratch provisioning on an
  outbound-open box. Pin versions/checksums if you want to harden this.
- **git-write-guard coverage.** The guard gates direct git writes and common wrapped
  forms, plus a conservative fallback for `sh -c`/`bash -c`/`eval`/`xargs git`. Known
  *not* covered: a git write hidden behind a shell keyword (`...; then git push`) or
  fed to `xargs` via stdin (`echo push | xargs git`). It's a safety prompt, not a
  sandbox — never the sole control.
