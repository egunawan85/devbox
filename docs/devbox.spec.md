# devbox — spec

> The contract: what must be true of a deployed devbox. Source of truth for the
> feature. Durable. For *why*, see [devbox.overview.md](./devbox.overview.md).

Each requirement is observable — you can check whether a given box satisfies it.

## P — Providers & OS matrix

- **P1** Each **workspace** OS has one provider: **Linux → DigitalOcean**, **Windows →
  Azure**. The one exception is not a workspace: the credential-free Linux test appliance
  runs on **Azure** beside its Windows sibling, so both share a subscription, a region and
  the self-deallocation mechanism ([lin-test.spec.md](./lin-test.spec.md)).
- **P2** Linux baseline: **Ubuntu LTS** (current 24.04). Windows baseline: **Windows
  Server LTS** with OpenSSH server. _Defaults; revisit per release._
- **P3** Size/region are **configurable with defaults** per provider.

## D — Deployment & lifecycle

- **D1** `up` is **one command, end to end**: it provisions a running box (if absent),
  configures it, brings the vault to ready (init/unseal — see [E]), and loads the
  operator's secrets. Idempotent (D3).
- **D2** `configure` runs **standalone against an existing box** given its host and
  OS (`--host`, `--os linux|windows`) — the config-only path.
- **D3** Both `provision` and `configure` are **idempotent / convergent**: re-running
  reconciles to spec rather than erroring or duplicating.
- **D4** `destroy` tears a provisioned box down with **one command**, leaving no
  orphaned **billable** resources (droplet, disks, firewall, IPs). _Carve-out:_
  reused DigitalOcean **SSH keys** (public, free, bounded to one per device key) are
  intentionally left registered; `destroy` also prunes the box from the operator's
  `known_hosts` so a recycled IP won't trip a host-key mismatch.
- **D5** Provider tokens/credentials are supplied via env or a git-ignored local
  file. **No secret is ever committed.**
- **D6** Re-creating a box from the repo at a given revision yields an **equivalent
  environment**.

## N — Network posture

- **N1** The box exposes **no public inbound** beyond the single administrative
  access path in §A. All other inbound is denied by the provider firewall (DO Cloud
  Firewall / Azure NSG).
- **N2** **Outbound is open** — the box can reach git remotes, package registries,
  and other deployments it's been granted.
- **N3** Administrative access is **SSH on a non-default port** (not 22), key-only.
  No IP allowlist. The single inbound firewall rule opens that one SSH port; the port
  is documented per box.
- **N4** No RDP / port 3389 on Windows — Windows is administered over SSH too.

## A — Access & SSH

- **A1** Access is **key-only**; password authentication is disabled on both OSes.
- **A2** Direct root/Administrator SSH login is disabled; access is via `eddyg`
  (sudo / admin as appropriate).
- **A3** **Up to two device public keys** (laptop + desktop) are authorized for
  `eddyg`. These are my existing keys — the same ones I use for repos. (A box may
  additionally authorize **peer boxes' machine identities** — see A6; the two-key bound
  is about *device* keys.)
- **A4** **No device private key is ever stored on the box.** The box performs outbound
  authenticated work (git, other devboxes) without a *device* key at rest. _Linux:_ via
  **SSH agent forwarding** of my device's agent. _Windows:_ the OpenSSH **server** on
  Windows does not implement agent forwarding (confirmed even on the latest OpenSSH v10),
  so the forwarded-agent mechanism is unavailable and is replaced by two paths: (a) the
  **devbox config** is **pushed from the operator's machine** over the authenticated SSH
  session during `configure` (the box never authenticates to GitHub for it); (b)
  **project repos** (the box's actual work) are reached by **interactive `gh auth login`
  + HTTPS git** in a dev session — a revocable, scoped OAuth token in `gh`'s config,
  consistent with the interactive box-auth already blessed by [E6]/[T4]. No *device* SSH
  private key is ever stored on either OS; the box's **own** machine identity (A6) is the
  deliberate exception — a key that is *born on the box*, never a copy of a device key.
- **A5** After deploy, I can reach the box from **either device with no password
  prompt**. _Linux:_ agent forwarding works (`ssh-add -l` over the connection shows my
  keys; `git ls-remote` to a private repo succeeds from the box). _Windows:_ `configure`
  delivers the config repo via push-from-laptop, and a `gh auth login` session can clone
  the project repos over HTTPS (see A4).
- **A6** **Machine identity (box-to-box SSH).** Each **Linux** box has its own resident
  **ed25519** keypair at `~/.ssh/id_ed25519` (`0600`, **no passphrase**), **generated on
  the box** by `configure` — created only if absent, an existing key is never
  overwritten — so a fresh box (first `up`) and an already-deployed box (its next
  `configure`/`up`) both converge on it (D3). It exists so the box can authenticate to
  **other devbox deployments** it's been granted (e.g. the win-test appliance)
  **unattended** — a scheduled run has no forwarded agent. *No passphrase* is required
  for that role (an unattended client has no keychain/human to unlock one); the
  compensating controls are **scope and revocability**: the key is never a copy of a
  device key, it grants access only where its pubkey is explicitly authorized, and it is
  revoked by removing that pubkey from the target's `authorized_keys` (or re-provisioning
  the target) — rotate by deleting the pair on the box, re-running `configure`, and
  re-authorizing targets. **Windows boxes have none** (they are SSH *targets*, not
  clients; the win-test appliance is credential-free by design) — extend an OS module's
  `configure` if that OS ever becomes an SSH client.

- **A7** _Optional, Linux workspace boxes._ **Admin user.** A second user (`ghost`)
  holds sudo and is reachable **only with a hardware security key** (FIDO2: a touch of
  the key on every login; with `ADMIN_KEY_PIN=1`, the key's PIN as well). Its authorized keys live in a root-owned file outside
  any home directory, only security-key types are accepted, its password is locked, and
  nothing is forwarded to it. One key is enough; a second may be enrolled as a backup. The provider's web
  console is the recovery path. No session running as `eddyg` — nor the operator's
  forwarded agent — can authenticate as it. Installing it changes nothing of `eddyg`'s.
  It is the precondition for later removing `eddyg`'s root-equivalence (sudo, docker
  group); **until that is done it is not a barrier**, because `eddyg` can still become
  root.
- **A8** _Optional, Linux workspace boxes._ **Locked vault.** `devbox vault migrate` moves
  OpenBao to a system user of its own (`op-bao`): data and audit log in root-level
  folders, a unix socket in place of the TCP port, the token outside the login user's
  home. The operator machine's vault commands log in as `op-vault` with a
  non-forwarded key (Touch ID on a Mac) and sshd forces one root-owned script. The move
  backs up first, copies the data, checks every entry and linked file by fingerprint, and
  has `--undo`. Linked files keep working through a root-owned getter limited to the
  projects in `secrets.map`. Not a barrier while the login user has sudo or docker.
- **A9** _Optional, macOS operator machines._ **Protected secrets folder.**
  `devbox secrets init|open|close|status` keeps `~/.config/devbox` in an AES-256 disk
  image opened at the same path. Commands that read it refuse to run while it is closed.
  Nothing is deleted: the plain folder is kept beside it until the operator removes it.
- **A10** _Optional, macOS operator machines._ **Touch ID login.** With
  `LOGIN_PUBKEY_FILE` set, the CLI logs in as the login user with a Secure Enclave key
  (made by macOS itself; Secretive as a fallback). One background connection carries every command and closes `LOGIN_REUSE`
  seconds (default 120) after the last one ends: one touch per burst. Sessions that
  forward the operator's agent use a connection of their own, so the forwarded agent
  never outlives its session; the Touch ID agent itself is never forwarded. `devbox
  setup` enrols the key on an existing box and proves a login with it before switching
  the profile. Earlier keys stay authorized until the operator removes them.
- **A11** _Optional, with A8._ **`devbox-vault`.** One root-owned command the login user
  reaches through one sudo rule; it reads OpenBao with a token the login user never
  holds. `check` (set / shape, by rules delivered from the operator machine), `match`
  (yes/no; candidate never on the command line; 5 wrong per value per hour, 20 per hour
  and 60 per day overall, kept across restarts), `run` (values in the command's
  environment, only under a live allowance; exact values hidden in output; the command
  and its children stopped at expiry or revoke), `status`, `revoke`. Allowances are made
  from the operator machine with the vault admin key (`devbox vault allow <entry>
  [key...] [time]`, default 15 minutes, 8 hours at most), live in `/run`, and do not
  survive a restart. Every action is one line, without values, in a root-owned
  append-only log. A command run under an allowance holds the value and can leak it;
  the helper cannot prevent that.
- **A12** _Optional, with A17._ **A project's secrets to its Key Vault, through
  `devbox-deploy`.** A project's own push command (the orca kit's) runs as listed
  actions, a plan and the push. A `vaultfile` line of the deploy list gives a named plan
  or apply action a file of secrets from the box's vault, read as root when that run
  begins and written into its copy; no other action is given it, and the copy is
  removed when the run ends. In a touch env only a slip that names such an action
  covers it. The Azure right to set secrets is a role of the tool's own (read and set,
  no delete), refused on the `base` login of a touch env. The run's output hides the
  values it was given, as a best effort. (The separate `secrets-push` program an
  earlier version installed, with its user, list and Azure login, is removed from a
  box by `configure --admin`.)
- **A14** _Optional, with A10._ **Login lock.** `devbox admin login-lock` moves the login
  user's accepted keys to a root-owned file holding the Touch ID key alone and points
  sshd at it, so older keys stop working and a session cannot add one. It proves a fresh
  login afterwards and reverts on failure; `--undo` reverts later.
- **A15** _With A8._ **Sealing a locked vault.** `devbox vault seal` restarts OpenBao (it
  comes up sealed); with `AUTOSEAL_TTL` a root-owned timer does so that long after each
  unseal. The vault admin login may do exactly those two things through sudo.
- **A16** _Linux._ **Toolchain as root's own script; Docker without root.** Everything in
  the toolchain layer that needs root (packages, the Docker service, the AppArmor grant)
  is one script delivered like the root part of `configure`: by the login user's sudo
  while it exists, by the admin user after the lock-out. Beside the system Docker daemon
  the login user gets a **rootless** daemon of its own (Docker's `dockerd-rootless.sh`,
  root-owned, a user service that lives from first login to last logout). With
  `DOCKER_DEFAULT=rootless`, sshd points the login user's sessions at it
  (`DOCKER_HOST`, from a root-owned file), so tests that start containers run without
  the docker group. `devbox setup` offers that setting, once, to a profile that has the
  admin user, and then offers to run `devbox toolchain` against the box.
- **A17** _Optional, with A11._ **`devbox-deploy <project> <env> <action>`.** One
  root-owned command the login user may start (one sudo rule) and cannot change. It runs
  only actions named in a list delivered by `configure --admin`; takes its own copy of
  the project at a commit on the project's branch; hands the run only the logins of its
  project, env and level, which are root-only on the box; and runs it as a locked user in
  a unit of its own. In a `touch` env, `plan` and `apply` actions need a live permission
  slip (`devbox deploy allow`, vault admin key): one project and env, at most 8 hours, one
  successful apply -- or, asked for by naming a plan that takes no commit and is given
  no files of secrets, a slip to look: such plans only, and no apply. Each project and env has a locked user of its own, and slip-covered runs another again; their homes are root's.
  A caller passes named values only: no flags, no environment. Every run, refusal and
  slip is a line in the action log.
- **A13** _Operator-started._ **Final lock-out.** `devbox admin lockout`, run as the
  admin user, removes the login user's root-equivalent groups and its unrestricted sudo
  rule (keeping the rules for `devbox-vault` and `devbox-deploy`), removes the linked
  secret files and their getter, moves old vault copies to a root-only folder, turns off
  agent forwarding for the login user, and ends its sessions. It refuses until the admin
  keys and console recovery are proven, the vault is locked, root runs no file the login
  user can edit, the box reaches its repository without a forwarded agent (or forwarding
  is explicitly kept), and the operator confirms that deployments and tests no longer
  need the login user's sudo or docker. It then verifies the lock-out as the login user
  and undoes itself if any check fails; `--undo` restores everything later; `--check`
  verifies alone. Until this step has run, A7–A12 are not a barrier.

## C — Claude configuration

- **C1** `CLAUDE.md`, `settings.json`, and `hooks/` are installed into `eddyg`'s
  `~/.claude/` on the box.
- **C2** Installed **by code, idempotently** (re-running converges; machine-local
  overrides like `settings.local.json` are preserved).
- **C3** **No hardcoded foreign paths.** Hook commands resolve relative to `$HOME` /
  the install location — never an absolute path from another machine.
- **C4** A **single cross-OS guard** — `git-write-guard.js`, run via `node` — gates
  git write/network ops (`push`, `commit`, `merge`, `reset`, …) to `ask` on every OS,
  including the wrapped forms (`git -C`, `-c`, env-prefixed, chained, quoted exe,
  PowerShell call operator). One implementation, one home. The writes it lets
  through everywhere are a fast-forward-only pull (`git pull --ff-only`, optionally
  `origin main`), which can only advance a branch to what its remote already has, and
  a detached checkout (`git checkout --detach <commit>`), which moves no branch.
- **C5** **The agent makes no ad-hoc SSH connection.** `Bash(ssh:*)` is **denied** in
  `settings.json`, and a second cross-OS guard — `ssh-host-guard.js`, run via `node` —
  denies the forms that prefix rule cannot see: `scp`, `sftp`, `ssh-copy-id`, `rsync` to
  a remote, an `ssh` behind `sudo`/`timeout`/`nohup`, and an `ssh` wrapped in
  `sh -c`/`eval`/`xargs`. Not a prompt: an SSH connection from a box spends either the
  operator's **forwarded agent** [A4] or the box's own passphrase-less **machine key**
  [A6], and neither is a credential the agent should spend on a destination it chose
  itself. A prompt fires identically for the routine case and the dangerous one.
  - **Reaching into a deployed VM goes through the cloud control plane instead** —
    `az vm run-command invoke` — which spends a scoped, revocable, **audit-logged** API
    token rather than an SSH key, and reaches only VMs the subscription owns. _Known
    limitation:_ that is the whole subscription, not the VMs this repo deployed.
    _Known gap:_ DigitalOcean has **no** control-plane equivalent (`doctl compute ssh`
    is ordinary SSH with the operator's key), so a DO droplet has no keyless path.
  - The guard also denies shell **writes** to the payload defining these rules
    (`settings.json`, `hooks/`); an agent that can edit its own guardrails has none.
    Reading them stays permitted.
  - **Fails safe** if the guard breaks: a hook crash is non-blocking in Claude Code, so
    the call falls through to the normal permission flow — and for a bare `ssh …` the
    `settings.json` deny still stands on its own. The two are independent.
  - **Scope.** It gates SSH the agent *composes*. SSH performed *inside* a script —
    `devbox ssh`, `/win-test`, the vault subcommands — is invisible to a hook by
    construction and unaffected; those remain the sanctioned way to reach a box, and
    resolve their host from trusted state (A6, T5). `git` over SSH is untouched: the
    executable is `git`, not `ssh`. Other egress (`curl`, `nc`, `az`, `doctl`) is out of
    scope by design.
- **C6** The rest of the permission model matches `settings.json` in this repo.

## T — Toolchain

- **T1** **Claude Code CLI** is installed and on `eddyg`'s `PATH`. _(Important
  install.)_
- **T2** **GitHub tooling** — `git` and `gh` — is installed and on `PATH`, and `gh`
  can authenticate. _(Important install.)_
- **T3** Baseline language runtime(s) for my typical work are present. _Default:
  Node.js LTS. Extend as needed._
- **T4** The Claude Code CLI can authenticate. _Mechanism open — see questions._
- **T5** **Operator tooling for peer deployments.** A Linux box carries the provider
  CLI(s) it needs to *operate other devbox deployments* it's been granted — today the
  **Azure CLI** (`az`), which the win-test runner uses per run (`az vm start`) and
  `devbox -p win-test up` uses to provision. Installed idempotently by `configure`
  (Microsoft apt repo, keyring over TLS); **`az login` stays interactive** — the box
  holds only az's own revocable token cache after the operator logs in, consistent with
  [E6]. For appliance profiles, `up` also writes the runner contract
  (`~/.config/devbox/<profile>/runner.env` — see win-test.spec I2) on the operator box.
- **T5a** **Agent CLIs beyond Claude Code (Linux).** Every Linux box carries OpenRouter's
  **Ori** CLI (`ori`, incl. Ori Code), installed idempotently by `configure` with
  OpenRouter's official per-user installer into `~/.local/bin` (SHA256-verified,
  installer telemetry off) — skipped when `ori` is already present. **`ori login` stays
  interactive**; upgrades are `ori update`, not `configure`.
- **T6** **Test prerequisites (Linux).** A Linux box can run any project's Docker-backed
  integration tests and Playwright / headless-Chromium tests **without a per-project sudo
  step**: Docker Engine (Ubuntu `docker.io`, enabled at boot) and its BuildKit client
  (Ubuntu `docker-buildx`, same archive — never docker-ce's `docker-buildx-plugin`), with
  `eddyg` in the `docker` group (root-equivalent — granted to the single primary user
  only, like its sudo; takes effect at the next login); the shared libraries `playwright
  install-deps chromium` would install, but **no browser build** (each project pins and
  downloads its own into `~/.cache/ms-playwright`); and, while `kernel.apparmor_restrict_unprivileged_userns=1`,
  an AppArmor profile (`playwright-chromium`) granting `userns` to Playwright's Chromium
  binaries under that cache — never the sysctl flipped, never `--no-sandbox`. Installed
  idempotently by the `toolchain` layer, which `up` runs (D3).

## E — Environment & secrets

App secrets are served on the box by an **OpenBao vault**, gated by the SSH login, and
loaded each session from a durable plaintext home on the operator's machine. The vault
is a **disposable, session-scoped cache** — its contents die with the box.

**OS applicability.** The *model* (E1–E6) is OS-neutral: an SSH-gated, localhost-bound
OpenBao vault, fed from the laptop, dying with the box. The *mechanics* differ by OS
because the substrate does — Linux uses systemd + tmpfs + logind; Windows has none of
these and substitutes a Windows Service, an encrypted-disk materialization, and a
session-count watchdog. Where a requirement names a Linux mechanism it states the Windows
equivalent inline. **OpenBao itself is cross-platform** (the project ships a `bao`
Windows binary), so the vault server, init/unseal, and `load` are the same on both; only
the lifecycle wrappers (E7–E9) are OS-specific.

- **E1** App secrets are served by an **OpenBao vault running on the devbox in
  production mode (`file` storage, sealed/encrypted at rest), bound to `127.0.0.1`
  only** — unreachable from the network. The **SSH login is the access gate**: only a
  session authenticated by the operator's SSH key can reach the vault. (OpenBao has no
  SSH-key auth method of its own; localhost-binding behind SSH is how the SSH key gates
  access.)
- **E2** The **durable home-of-record** for app secrets is the **operator's machine**,
  stored **plaintext** in a per-profile layout outside the repo (default
  `~/.config/devbox/<profile>/secrets/`, perms `700`/`600`). The box's vault is a
  session-scoped cache loaded from there — secrets are never born on the box, never live
  in the repo tree, and do not survive its teardown.
- **E3** Secrets reach the box via **`devbox vault load [path]`**, which pushes the
  plaintext values from the operator's store into the box's OpenBao **over the
  authenticated SSH session**. The box never pulls secrets itself and keeps no durable
  copy. Editing/organizing the store is done in the operator's editor. Two payload
  shapes ride the same pipeline: a **`*.env`** file is parsed to a key→value map, and
  **any other file** in the store (a `.pem`, `.sql`, `.xml`, … — "file mode") travels
  as its verbatim bytes (base64 under the reserved kv key `__file__`; the project name
  keeps the extension) and materializes byte-for-byte (E8).
- **E4** Secrets are **never** placed in cloud-init / user-data, shell rc files,
  committed files, or droplet metadata.
- **E5** The vault uses a **single unseal key (1-of-1)**. The **unseal key + root token
  live on the operator's machine** (`vault-keys.json`, `0600`); the unseal key is fed in
  per session and the box **never stores the unseal key**. The box holds only a
  **least-privilege token** (policy `devbox-app`, scoped to `secret/*`), not root, in
  **owner-only `0600` files** for load/reads. Neither the unseal key nor any token is
  ever passed on the command line — they travel via stdin/env, so a process listing
  (`ps` / `/proc/<pid>/cmdline` on Linux, the equivalent process inspection on Windows)
  can't leak them.
- **E6** The box's *own* auth (Claude, GitHub) follows the same spirit — interactive
  login + forwarded SSH agent, nothing at rest (see [A], [T]).
- **E7** **Production mode, sealed-on-disk, re-init per box.** OpenBao stores its data
  encrypted on the box's disk; it boots **sealed** and is unsealed per session from the
  operator's key. It runs as a **boot service that auto-starts (sealed) on every boot**
  — _Linux:_ a systemd unit; _Windows:_ a Windows Service (auto-start) — so after a
  reboot the server is up and `vault unseal` reopens it (no re-init). Because the box is
  disposable (no persistent volume), each fresh box is **re-initialized** — it gets a new
  unseal key + root token, saved to the laptop for that box's life. (Chosen over
  dev/in-memory mode for a real unlock gate.)
- **E8** _Optional._ **On-login materialization for file-based apps.** When the operator
  declares a manifest (vault project → dest path), the box materializes those secrets
  into the app's secret files while the operator is logged in, and **wipes them when the
  operator's _last_ session ends** — a **reference count**, not a per-logout action, so
  concurrent sessions are safe and a lingering one (e.g. a VS Code server) keeps the
  files until it too ends. Requires the vault unsealed; cleanup never touches a real file
  the operator placed, the operator's store, or the vault. The substrate differs by OS:
  - _Linux:_ secrets materialize to `.env` files (or, for file-mode projects, the
    verbatim bytes) **on tmpfs (RAM), never the box's disk**; lifecycle is
    reference-counted natively by **logind** + a systemd user service (materialize on
    first session, wipe on last).
  - _Windows:_ no tmpfs and no logind, so secrets materialize to each cloned repo's
    gitignored **`.vault`/`.env`** files — the very files the app's own loader already
    consumes — on the box's **encrypted, ephemeral disk** (owner/SYSTEM-ACL'd), and the
    reference count is **rebuilt by a SYSTEM watchdog** (60 s timer: recount the
    operator's live SSH sessions; materialize when ≥ 1 and the vault is unsealed, wipe
    when **zero**), with **logon/logoff event-log triggers (4624/4634)** layered on for
    near-instant wipe in the clean cases. Both paths run the identical "recount, wipe iff
    zero" logic, so they cannot disagree; the watchdog is authoritative and survives
    hard-kills (closed window, dropped connection) and crash/reboot leftovers (0 sessions
    at boot ⇒ stale files wiped before first login). Only files devbox wrote are ever
    wiped (tracked manifest). This **accepts encrypted-disk-at-rest on the ephemeral box**
    as the Windows substitute for Linux's RAM-only property — see the at-rest note below.
- **E9** _Optional._ **Auto-seal TTL.** The vault can be set to **re-seal a fixed time
  after each unseal** (reset on every unseal), enforced by a boot-managed timer
  (_Linux:_ systemd timer; _Windows:_ Scheduled Task) using a **seal-only** token
  (capability `sys/seal` only — it can lock the vault but **cannot read any secret**;
  root stays on the laptop). Re-locks a forgotten-unsealed vault; it does not wipe
  already-materialized session files (lock-only).

**At-rest posture (OS-dependent).** Linux keeps materialized secrets **RAM-only** (tmpfs)
— never on the box's disk. Windows cannot match that cheaply (no user-space tmpfs), so it
substitutes **session-lifecycle-bounded encrypted-disk-at-rest**: the materialized
`.vault`/`.env` exist on the box's encrypted, ephemeral disk **only while the operator has
a live session** (E8's reference count), and are gone at last logout and at teardown.
That window — "while you're logged in and working" — is exactly when the secret is already
plaintext in process memory anyway, so it does not widen the runtime exposure below. (A
RAM-disk could restore the RAM-only property later if wanted; deliberately deferred.)

**Runtime exposure (inherent, not removable).** To *use* a secret, its plaintext must
sit in process memory, where co-resident code on the box (e.g. a malicious dependency)
can read it and exfiltrate via open outbound. No storage choice fixes this. Mitigate
by: least-privilege scoping, short-lived/rotating credentials, separating **dev**
secrets (things run on the box) from **prod** secrets, and — best — letting the
deployment **target** pull its own secrets so the devbox is never a conduit for
production secrets.

## V — Verification (definition of done)

- **V1** A documented post-deploy check confirms the box is live and the harness
  works: `claude --version` succeeds as `eddyg`, the OS-appropriate git-write-guard
  fires on a sample `git commit`, and `gh auth status` is healthy.
- **V2** Agent forwarding is verified from the box (private `git ls-remote` succeeds
  using a forwarded key — no key stored on the box).
- **V3** The deploy command **reports what it did** (provider, OS, host/IP, access
  mode, what was installed, how to connect) — it does not silently succeed.
- **V4** `devbox vault load` pushes a secret from the operator's store into the box's
  OpenBao; an app on the box can read it back **only from within an SSH session**
  (vault is unreachable from the network); and after teardown nothing usable remains
  (E1–E3).
- **V5** _(if E8 is enabled)_ The materialized secret files appear while the operator is
  logged in and are **gone once the operator's last session ends** — verified per OS:
  _Linux_, the `.env` is a tmpfs-backed link wiped at last logout; _Windows_, the repo's
  `.vault`/`.env` are real files on the encrypted disk that the watchdog wipes when the
  operator's SSH session count reaches zero (and a closed window / dropped connection
  wipes them too, not just a clean logout).
- **V6** _(Linux, T6)_ `toolchain` reports, from a **fresh** SSH session: `docker` enabled,
  the login user's rootless daemon answering and running a container, plain `docker`
  meaning the daemon `DOCKER_DEFAULT` names (the system one **without sudo**, or the rootless one), `docker buildx version` succeeding, every
  Chromium library installed, and the `playwright-chromium` profile loaded in the kernel
  **as the only profile attaching to those binaries** (a second one makes the attachment
  ambiguous and voids the grant). The browser launch itself
  (`chrome --headless --no-first-run --disable-gpu --dump-dom about:blank` exits 0) is
  verified by a project once it has run `npx playwright install chromium`.

## Resolved decisions (2026-06-16)

- **Auth (T4, T2):** interactive, **no secrets at rest** — git via the forwarded
  agent; `claude` and `gh auth login` interactively on first session.
- **P3 defaults:** pinned — `sgp1`, `s-2vcpu-4gb`, Ubuntu 24.04; SSH port `2222`.
- **Provisioning tool:** `doctl` + `cloud-init` + bash (not Terraform). **No state
  file** — DigitalOcean is the source of truth; so the "state location" question is
  moot.
- **Network access:** SSH on `2222`, key-only, no IP allowlist, no Tailscale.
- **Secrets model:** **OpenBao vault on the devbox, production mode** (file storage,
  sealed-on-disk), bound to localhost, gated by the SSH login (see [E]). Single unseal
  key held on the laptop; **re-init per box**. Durable home for values = plaintext
  structured store on the operator's machine; `devbox vault load` pushes them in per
  session; the vault dies with the box. (Superseded, in order: tmpfs/sparse-shadow →
  SOPS-resolve-on-laptop → OpenBao dev/in-memory → **OpenBao prod mode**.)
