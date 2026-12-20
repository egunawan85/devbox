# lin-test — spec

> The contract: what must be true of the lin-test appliance and its runner. Source of
> truth for the feature. Durable. For *why*, see [lin-test.overview.md](./lin-test.overview.md).
> The appliance is a `devbox` deployment, so the base box contract in
> [devbox.spec.md](./devbox.spec.md) (network, access, config) still applies where this
> spec does not say otherwise; its Windows sibling is [win-test.spec.md](./win-test.spec.md).

Each requirement is observable — you can check whether a given setup satisfies it.

## R — Role & shape

- **R1** lin-test is an **Azure / Ubuntu 24.04** deployment whose sole job is running a
  project's check (build, lint, tests, Docker-backed suites) off the shared Linux devbox;
  it is **not** a development workspace.
- **R2** It is provisioned as the profile **`lin-test`** (`deploy/targets/lin-test.conf`).
  RG **`lin-test-rg`**, VM **`lin-test`**, in the same subscription and region as win-test,
  so `down` removes exactly this appliance.
- **R2a** There is **more than one appliance**: `lin-test` and `lin-test-2`, each its own
  profile, resource group and VM, alike in image, size and behavior. Every requirement
  here holds for each of them separately — its own lifecycle (§L), folders (§S) and run
  lock (§C). Which ones exist is **one setting**, the list in `lin-test.sh`
  (`LIN_TEST_APPLIANCES` overrides it); another appliance is `devbox -p <name> up` and
  its name on that list.
- **R3** SKU default **`Standard_D4as_v7`** (4 vCPU / 16 GB), OS disk **64 GB Premium
  SSD**. Four cores to match the devbox a check is tuned on; 16 GB because a check builds,
  lints and runs two test runs beside a database at once. The disk is the only thing that
  persists between runs (§S4) and is billed while the box is deallocated. Size, disk and
  region are configurable in the profile.
- **R4** The box carries the **engine**, not the project: git, rsync, a C toolchain, Node
  (the profile's `NODE_MAJOR` line) with corepack enabled, Docker Engine (with buildx, so
  BuildKit builds work) usable without sudo, the Playwright Chromium libraries with
  their AppArmor grant ([devbox.spec T6]), PowerShell 7 (`pwsh` on the PATH of an
  ssh command, the `powershell` snap as on the devbox) for checks that run `*.ps1`
  scripts and Pester tests, and the **.NET SDKs** for checks that run `dotnet test`
  (§R4b). Source arrives per run (§S).
- **R4b** The .NET SDKs are the newest patch of each feature band in the profile's
  `DOTNET_SDK_CHANNELS` (default `10.0.1xx 10.0.4xx`), all in **one install root**,
  `/usr/share/dotnet`, which `/usr/bin/dotnet` points to. So one `dotnet` sees every
  band and a project's `global.json` picks its own; a project without one gets the
  newest. They are Microsoft's builds, installed by Microsoft's `dotnet-install.sh`:
  Ubuntu builds only the 1xx band, and Microsoft's package feed has no .NET 10 for
  24.04. No Ubuntu .NET package is installed — a second root would shadow this one. A
  band moves to its newest patch when the box is set up (`up`, `toolchain`), and only
  then. The list names bands, not projects: a project that pins a new band adds it
  here.
- **R4a** The Docker images a check starts are **pulled ahead**, by `up` and
  `toolchain`: the profile's `APPLIANCE_IMAGES` (default
  `mcr.microsoft.com/mssql/server:2022-CU28-GDR1-ubuntu-22.04`, the SQL Server runegate's
  .NET tests start). An image already on the box is never pulled again, so the list
  names pinned tags, and a check names exactly the tag listed here; moving it is a
  change to both. Images are never pruned by a run.
- **R5** The box is **credential-free**. `up` gives it no clone of this repo, no Claude
  Code, no forwarded SSH agent and no vault; the profile says so with `CREDENTIAL_FREE=1`,
  and the `vault` subcommands refuse it. Nothing a run sends is secret (§S2, §X3). The one
  identity the box holds is its own managed identity, which can deallocate this VM and do
  nothing else (§L5).
- **R5a** The box **trusts the code it runs** and is shared: a run has Docker (root on the
  box) and its folders persist, so one project's run could in principle disturb another's
  folder. That is accepted because every project on it is the operator's own and the box
  holds nothing worth taking; it is the reason §R5 is absolute. A symlink in a worktree is
  synced as a link, never followed, so a link to a secret outside the worktree does not
  carry the secret.
- **R6** Access is **key-only SSH on port 2222**, the only inbound rule, authorized for the
  machine identity of the box that ran `up` (the Linux devbox — [devbox.spec A6]). There is
  no password on the VM at all, and agent forwarding is off in its sshd.

## L — Lifecycle (the box owns it)

- **L1** The box is **deallocated by default**; it runs only while a run needs it.
- **L2** The **runner only ever starts** the box (`az vm start`, idempotent). It never
  stops or deallocates it, on any path, the move to another appliance (§P4) included —
  so concurrent sessions cannot stop a box under one another.
  A runner that finds the box mid-deallocation waits for that to finish before starting it.
- **L3** A **box-side idle monitor** (a systemd timer, every 5 minutes, as root)
  deallocates the box when **no run is active AND** it has been idle longer than
  `IDLE_MINUTES` (default 10). *Active* = the run lock (§C1) is held. *Idle* is measured
  from the newer of the heartbeat (§C2) and the boot time, so a box that was just started
  has a full window before its first heartbeat. The monitor keeps the lock from its
  decision until its deallocate call and stands down if the heartbeat moved meanwhile, so
  a run arriving in that moment is not started on a box that is about to go.
- **L4** The idle monitor is also the **crash-safety net**. The lock is a kernel `flock`,
  released when its holder dies however it dies, so a killed run cannot pin the box; and a
  dead run's heartbeat goes stale. There is no path that leaves the box running
  indefinitely after activity stops.
- **L5** **Deallocate, not power off**: an OS shutdown leaves the VM allocated and billed.
  The monitor calls ARM with the VM's system-assigned managed identity (token from the
  instance metadata service; no credential on disk), which holds the single-action role
  `devbox-self-deallocator` scoped to this VM. The OS disk persists, keeping §S4's
  per-branch folders warm.
- **L6** The monitor is installed by `up` and `toolchain` for profiles that set
  `IDLE_MINUTES`, and only for them: a workspace must never turn itself off.

## S — Source sync & workspace on the box

- **S1** A worktree is synced to **`$CI_DIR/<repo>/<branch>`** (default `/srv/ci`), one
  folder per branch per repository, by **rsync over SSH**. `<repo>` is the name of the
  repository's main checkout plus a short hash of its path — the same for every linked
  worktree, different for two repositories that share a folder name. Both names are
  reduced to `[A-Za-z0-9._-]`; a branch name that had to be changed carries a short hash
  of the original, so `feat/x` and `feat-x` never share a folder. A checkout at a bare
  commit is `detached-<commit>`.
- **S1a** The sync compares **content**, not size and time, so an edit can never be
  skipped; and it is time-limited to finish before the box stops waiting for it (§C3).
- **S2** What is synced is **what git knows about** in the worktree: tracked files plus
  untracked files that are not ignored (`git ls-files --cached --others
  --exclude-standard`). Ignored files — `node_modules`, build output, `tmp/`, `.env` —
  never leave the devbox. git decides rather than rsync's own reading of `.gitignore`,
  which gets negations (`!.env.example`) wrong.
- **S3** Uncommitted working-tree edits **are** included (the point is to test in-progress
  work), so the sync is from the working tree, not a git fetch.
- **S4** The branch folder is **kept between runs**, so installs and builds are warm. The
  sync only adds and updates; a file deleted from the worktree is removed on the box by
  comparing this sync's file list with the previous one for that branch. The list is sent
  before the files, and a sync that is given up on partway is added to the branch's
  record, so files it did deliver are still reconciled by the next run. `--clean` wipes
  the folder first.
- **S5** The folder holds a **stand-in git repository**: one snapshot commit, re-made each
  run, with no history, no remote and no credentials — so a check that asks git for the
  project's files works. A check that needs real history or a remote fails there, and
  that is a finding to report, not something to work around.
- **S5a** The snapshot holds **exactly the files the run synced** (§S1's list), by name
  and with their modes — a file the real repository tracks despite an ignore rule
  included, a file on the box's disk that was not synced left out. So for a **clean
  worktree** the box's `git rev-parse 'HEAD^{tree}'` equals the worktree's, and
  `git ls-files -s` matches line for line; callers rely on that equality to confirm
  the box tested the contents a commit names. With uncommitted or untracked files the
  ids differ, as they should. It cannot hold for submodules (a folder is synced, not a
  commit pointer), Git LFS or other clean filters (not installed on the box), a
  worktree whose repository sets `core.autocrlf` or `core.fileMode=false`, or tracked
  files under `tmp/lin-test/` (never synced).
- **S6** Folders are **self-garbage-collected** each run, under the lock: drop those
  unused for more than `CI_RETAIN_DAYS` (default 14) and those of the run's own
  repository whose branch no longer exists there; evict least-recently-used first while
  free disk is under `CI_MIN_FREE_GB` (default 20). Never the folder of the run in
  progress. GC never fails a run.
- **S7** Folders are **per appliance** and never shared or copied between them. A
  branch's first run on an appliance is a cold install; §P2 is what keeps a branch on
  the appliance that already has its folder.

## C — Concurrency

- **C1** Runs are **serialized by a box-wide lock**; concurrent invocations **queue**, they
  do not fail. Rationale: a check starts its own services on fixed local ports (anvil's
  Postgres on `127.0.0.1:5435`), so two at once would collide. One process holds the lock
  from **before the sync until after the command**, so two runs on the same branch cannot
  interleave their files either.
- **C2** Each run maintains a **heartbeat** for as long as it lives — queued, waiting for
  its sync, and running — that §L3 reads. A queued run keeps the box alive.
- **C3** Lock acquisition **times out** (default 60 min) rather than hanging forever, and a
  run whose sync never arrives gives the lock back after 15 min: a stuck or vanished peer
  surfaces as an error (exit 75), never as an endless wait.
- **C4** Nothing the command leaves running can hold the lock or outlive its turn: it is
  started with the lock's descriptor closed, whatever is still running in its process
  group when it exits is stopped before the lock is given up, and if the runner itself is
  killed outright its command is stopped within seconds and its heartbeat ends.
- **C4a** **No Docker container outlives a run.** Containers are the daemon's, not the
  command's, so stopping the command does not stop them. Under the lock, the runner
  removes **every container on the box**, with its anonymous volumes, and prunes unused
  networks: just before the command starts, and again once it has ended — passed,
  failed, timed out (§X5), abandoned or stopped by a signal. A runner killed outright
  cleans nothing up; the next run's sweep before its command does. A run that is only
  queued touches nothing. Images and named volumes stay. The sweep never fails a run: a
  daemon that will not answer is logged as a warning. So a check may start fixed names
  and ports and needs no cleanup of its own to protect the next run, though it should
  still clean up after itself.
- **C5** Every appliance is **shared** by every session. Throughput comes from more
  appliances (§R2a, §P), never from parallel runs on one.

## P — Placement (which appliance a run uses)

- **P1** A run is placed **before it contacts a box**, from a record kept on the devbox —
  every run starts there — of the runs in flight on each appliance. A run's entry names
  its orchestrator process and is removed when the run leaves; an entry whose process is
  gone does not count, so a killed run frees its place by dying.
- **P2** The order: **an appliance no run is using** — the one that already has this
  branch's folder first (a box is back in about a minute; a cold install takes longer),
  then one that is already running, then the list's order. **Only when every appliance
  is in use** does a run queue, on the one with the fewest runs, the one with this
  branch's folder first. Under light load everything therefore stays on the first
  appliance and the others stay off.
- **P3** Choosing and recording happen **under one lock**, so runs started in the same
  instant see each other and land on different appliances.
- **P4** An appliance that is **not stood up** (no `runner.env`) is left out, and the run
  says so. One that **cannot be started or reached** is passed over: the run moves to
  the next choice and says so. That happens only before the run is handed to a box; a
  box lost after that is lost contact (§X7), and the run is not repeated elsewhere. With
  no appliance usable the run fails loudly.
- **P5** A queued run **stays where it queued**, even if another appliance frees up first.
- **P6** `LIN_TEST_RUNNER_ENV` names one appliance's `runner.env` and **pins** the run to
  it. `--pick-only` prints the choice a run would make and starts nothing.

## X — Execution & results

- **X1** A run executes **one command**, as shell text, in the branch folder, as the
  unprivileged login user, with stdin closed. The command is an argument (`--cmd`, or
  everything after `--`).
- **X2** With no command the **project says what its check is**: `LIN_TEST_CMD=` in its
  committed `scripts/lin-test.env`; else, for a `package.json` that pins pnpm and has a
  `check` script, `corepack pnpm install --frozen-lockfile && corepack pnpm check`.
  Otherwise the run is **refused** — it never guesses.
- **X2a** The box has **only what the command makes**. A check whose tests run only when
  something was built on the machine beforehand (a local Docker image, a downloaded
  browser) will skip those tests there — the same total, fewer executed. A project that
  wants them run names the build in its `LIN_TEST_CMD`; the skipped count in §X9 is how
  the difference shows.
- **X3** **Nothing secret goes to the appliance.** There is no credential-forwarding
  channel. If a check needs a secret to pass, that is a finding to report.
- **X4** The runner's **exit code is the command's** (0 iff it exited 0). Codes that are
  not a verdict on the code: **124** the command passed its limit and was stopped; **75**
  the run never executed (lock or sync timeout); **130** it was abandoned. A run that
  could not start (box unreachable, no config, no command) is a **loud failure**, never a
  silent pass.
- **X5** The command has a **time limit enforced on the box** (`LIN_TEST_TIMEOUT`, default
  40 min, or the repo's value in `scripts/lin-test.env`): past it, the command's whole
  process group is stopped. Enforced there so a caller that has gone away cannot leave a
  hung run holding the lock.
- **X6** Completion is signalled by an **artifact, not the SSH channel**: the box-side
  runner's final act is writing `done.json` (run id, exit code, seconds, error, summary),
  atomically and once. The run is detached on the box and outlives a dropped connection;
  the live output stream is a convenience and may drop without affecting the verdict.
- **X7** The orchestrator **never blocks indefinitely**: every poll is itself
  time-limited, a box that stops answering for two minutes on the clock — while queued or
  while running — is reported as lost contact, and past the command's limit plus a margin
  it exits 124 with diagnostics. A caller that
  leaves without a verdict tells the box to abandon the run.
- **X8** The run's **log and verdict are fetched** into the tested worktree's
  `tmp/lin-test/<run id>/` (`tmp/lin-test/latest` points at the newest) — not the caller's
  current directory. A run that claims success without its verdict fetched is reported as
  a **failure**: green needs evidence.
- **X9** The run ends with a **machine-readable line**:

  ```
  LIN-TEST-SUMMARY repo=<r> branch=<b> rc=<n> seconds=<n> counts=<kind> runs=<k> passed=<n> failed=<n> skipped=<n> box=<appliance>
  LIN-TEST-SUMMARY repo=<r> branch=<b> rc=<n> seconds=<n> counts=none box=<appliance>
  ```

  `box` is the appliance the run was on, and is the last field: everything before it
  reads as it did when there was one appliance.

  Projects' own scripts parse this line, so its fields are never renamed or dropped,
  only added before `box`. They match ` rc=0 ` with a space each side, so `rc` is never
  the last field; the line may carry a `lin-test: ` or `lin-test-run: ` prefix.

  `rc` is the verdict. The counts are read from the test runner's own summary lines in
  the log, summed over every test run in it: `counts=vitest` from vitest's
  `Tests  N passed | M failed`, `counts=dotnet` from `dotnet test`'s per-project
  `Passed!  - Failed: N, Passed: N, Skipped: N, Total: N` (or `Failed!  - …`), and
  `counts=vitest+dotnet` when the log has both. `counts=none` when the output has no
  summary the runner recognizes — never zeros that would read as "nothing failed".

## I — Invocation & wiring

- **I1** The operator/agent entry point is **`/lin-test`** on the Linux devbox, which calls
  `~/.claude/scripts/lin-test-launch.sh` (detached; logs to the worktree's `./tmp/lin-test/`,
  appends `WRAPPER_EXIT <rc>`) or `~/.claude/scripts/lin-test.sh` (foreground). The
  launcher holds no lock and refuses nothing: overlapping runs are expected; they
  spread over the appliances (§P) and queue on one only when all are busy (§C1).
- **I2** The **box-side runner is not installed on the box**: the orchestrator copies its
  own copy over at the start of every run, so the two halves cannot drift apart.
- **I3** Each appliance's identity + tunables reach the runner via
  **`~/.config/devbox/<appliance>/runner.env`**, written by `devbox -p <appliance> up`.
  If no appliance has one the runner **fails with a clear "stand up the appliance
  first"** message. The placement record (§P1) lives beside them, in
  `~/.config/devbox/lin-test-pool/`.
- **I4** The runner reaches the box by SSH **from inside its script**, with the devbox's
  machine key, never a forwarded agent. The devbox's guard against ad-hoc SSH is
  unchanged: an agent still cannot compose a connection to the box itself. The host the
  script connects to comes only from a `runner.env` under `~/.config/devbox/`, and its
  host, port and user are checked before use — the script cannot be pointed at a
  destination of the caller's choosing.
- **I5** Policy lives where it's loaded on demand: the **rule** in global CLAUDE.md (a
  full check runs on the devbox one at a time, through a lock; when the lock is taken →
  `/lin-test`), the **procedure** in the
  command + scripts + this doc, the **what-the-check-is** in each project's own repo (§X2).

## Verification

- `tests/lin-test.test.sh` exercises the box-side runner against a scratch directory (lock
  and queueing, sync hand-off and deletions, the stand-in repository, limits, abandonment,
  the verdict and its counts, the container sweep of §C4a against a stand-in `docker`
  put first on PATH for the whole suite, pruning), the idle monitor's decision in dry-run, the
  command resolution of §X2, and placement (§P) — the order of choice, and whole runs
  across two stand-in appliances: three at once, a box that will not start, a box that
  cannot be reached. No network.
- Live, on the appliance: `devbox -p lin-test up` from nothing (its verify lists each .NET
  SDK band, that a `global.json` pinning it resolves, and each pre-pulled image), `doctor`, a full
  `/lin-test` of a project's check with counts compared against the same check on the
  devbox, three runs asked for at once (two side by side on different appliances, the
  third queued), and every box found deallocated (`az vm list -d`) after being left alone.
