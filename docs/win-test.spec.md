# win-test — spec

> The contract: what must be true of the win-test appliance and its runner. Source of
> truth for the feature. Durable. For *why*, see [win-test.overview.md](./win-test.overview.md).
> The appliance is a `devbox` deployment, so the base box contract in
> [devbox.spec.md](./devbox.spec.md) (providers, network, access, config) still applies;
> this spec adds only what's appliance-specific.

Each requirement is observable — you can check whether a given setup satisfies it.

## R — Role & shape

- **R1** win-test is an **Azure / Windows** deployment whose sole job is running the
  Windows-only test suites; it is **not** a development workspace.
- **R2** It is provisioned as the profile **`win-test`** (`deploy/targets/win-test.conf`),
  distinct from any workspace profile. RG **`win-test-rg`**, VM **`win-test`**.
- **R3** SKU default **`Standard_D4ads_v7`** (4 vCPU / 16 GB). Burstable B-series was
  considered but is unavailable on this subscription/region *and* moot — the box is
  deallocated when idle (§L1), so idle cost is zero regardless, and runs want full
  throughput. Size/region are configurable per [devbox.spec P3].
- **R4** The box carries the **test engine** (.NET SDK + MSBuild + SQL Server LocalDB +
  SQL Server Express listening on `localhost:1433` with loopback integrated auth — the
  E2E deploy's DB target, which LocalDB's port-less user-mode instance can't serve +
  OpenSSH server + `rsync`), **not** the project source. Source arrives per run (§S).

## L — Lifecycle (the box owns it)

- **L1** The box is **deallocated by default**; it runs only while a test run needs it.
- **L2** The **Linux runner only ever starts** the box (`az vm start`, idempotent). It
  never deallocates it — so concurrent sessions cannot stop the box under one another.
- **L3** A **box-side idle-monitor** deallocates the box when **no run is active AND** it
  has been idle > `IDLE_MINUTES` (default 20). "Active/idle" is derived from the run lock
  (§C1) and the heartbeat file (§C2).
- **L4** The idle-monitor is also the **crash-safety net**: a run that dies before
  releasing still leaves a heartbeat that goes stale, so the box still deallocates. There
  is no path that leaves the box running indefinitely after activity stops.
- **L5** `deallocate` (not just OS shutdown) is used, so **compute billing stops**; the
  OS disk persists (keeping the per-branch build caches of §S warm across cycles).

## S — Source sync & workspace on the box

- **S1** A worktree is synced to **`C:\ci\<branch>`** (`CI_DIR`), one dir per branch, via
  **rsync over SSH** — incremental, so warm rebuilds transfer only changed files.
- **S2** The sync **excludes** VCS/build noise (`.git/`, `bin/`, `obj/`, `tmp/`,
  `node_modules/`); the box rebuilds outputs. `--clean` wipes the branch dir first. It
  also excludes the root's **`.claude/worktrees/`**: pointing the runner at a main
  checkout would otherwise ship every nested task worktree too (runegate's held 19,
  ~11 GB) — slow, and none of it is the code under test.
- **S3** Uncommitted working-tree edits **are** included (the point is to test in-progress
  work), so sync is from the working tree, not a git fetch.
- **S4** Per-branch dirs are **self-garbage-collected** each run: drop dirs untouched >
  `CI_RETAIN_DAYS` (default 14) and any whose remote branch is gone; hard-evict oldest
  first when free disk < `CI_MIN_FREE_GB` (default 20). GC never fails a test run.

## C — Concurrency

- **C1** Test runs are **serialized by a box-wide lock**. Rationale: the integration
  suites share a single `(localdb)\MSSQLLocalDB`, and a repo's test catalogs have fixed
  names, so two runs of the same repo at once (two branches, say) would drop and rebuild
  each other's databases. Concurrent invocations **queue** (FIFO), they do not fail.
  Within one run, a repo may opt its projects into running side by side (§X7b).
- **C2** Each run maintains a **heartbeat** (updated while holding *and* while waiting for
  the lock) that L3/L4 read. A queued run keeps the box alive.
- **C3** Lock acquisition **times out** (30 min) rather than hanging forever, surfacing a
  stuck peer as an error.

## X — Execution & results

- **X1** Suites are selected by naming convention: `*.Tests.<suite>.csproj` for
  `unit|integration|smoke`; **`all`** runs every `*.Tests.*.csproj` **except E2E**
  (§X2) **and the support libraries** — `*.Tests.Fixtures` and `*.Tests.Support` are
  the shared test-data/helper libraries the suites borrow from, not runnable suites;
  each executes zero tests and would otherwise trip §X5's fail-loud rule. `modern`
  selects the SDK-style `<Project>.Tests.csproj` projects, which match none of the
  classic globs.
- **X1a** **`full`** is an orchestrator-side suite, not a box-side one: it runs `all`
  then `modern` back-to-back on **one boot**, syncing once before and fetching once
  after, so a slice pays the cold start once rather than twice. Its exit code is the
  worst of the two. A suite **failing** does not stop the other — that verdict is still
  worth having from this boot — but a **timeout** does, since a wedged box has nothing
  further to say. Expanded in `win-test.sh` so it works against any box whose runner
  already knows `all` and `modern`, with no box-side change to keep in step.
- **X1b** The suite glob decides **which** projects run; the project's **shape** decides
  **how** each is built. A classic packages.config csproj (no `Sdk` on `<Project>`) is
  prebuilt — `nuget restore` + the VS Build Tools MSBuild — and tested `--no-build` with
  the repo-local test adapters. An SDK-style csproj (`<Project Sdk=...>`, or the
  `<Import Sdk>` / `<Sdk Name>` spellings) restores and builds itself under `dotnet test`,
  **whichever glob its filename matched**, using the MSBuild bundled with the SDK it pins.
  Only solutions that contain a selected classic project are prebuilt; a solution of
  SDK-style projects never reaches Build Tools MSBuild, whose version lags the SDK's
  (17.14 vs the 18.0 that SDK 10.0.400 requires). This is what makes filename
  conventions safe to keep across a .NET Framework → SDK migration: qrypto-omni's
  `QryptoOmni.Tests.<suite>.csproj` are net10, matched the classic glob, and under
  name-based routing every one failed SDK resolution before a test ran. The runner
  prints the classic/sdk-style split and the solutions it will prebuild.
- **X1b′** One shape routing can't infer: an **SDK-style .NET Framework** test project that
  ProjectReferences classic packages.config **web** tiers (kash-cards' net48 xunit projects
  over WebForms/WCF). A bare `dotnet test` can't build those tiers — no packages.config
  restore, a VS WebApplication targets import that doesn't exist under the SDK, and
  DotNetCompilerPlatform's `CodeTaskFactory` tasks, which Core MSBuild doesn't support — so
  zero tests run. The repo opts in via `scripts/win-test.env`: **`WIN_TEST_PREBUILD_SLN`**
  (repo-relative solution(s), comma-separated; each must exist inside the repo) is
  `nuget restore`d and built with Build Tools MSBuild `/restore`, and then **every** selected
  project runs `dotnet test --no-build`. **`WIN_TEST_SDK_PIN`** (optional, `N.N.N`) writes a
  box-local `global.json` — only when the repo has none — so Build Tools MSBuild resolves an
  SDK it supports (17.14 can't load 10.0.400). Undeclared, routing is unchanged.
- **X1c** **`--project <name>[,<name>...]`** runs exactly the named test projects (the
  `.csproj` base name, case-insensitive), of either shape, as the box-side suite
  `projects` — for iterating on one area without paying for a whole suite. It cannot be
  combined with `--suite`. A name that matches no test project fails the run and lists
  the names that exist: running less than was asked for must never read as a pass.
- **X1d** A repo can name projects that verify nothing without forwarded credentials
  (`WIN_TEST_SKIP_WITHOUT_ENV_FILE` in `scripts/win-test.env`). Those are left out of the
  broad suites (`all`, `modern`) unless `--env-file` forwarded something (§X3), and the
  summary names them in `notrun=`; asking for one by name — its own suite, or
  `--project` — still runs it. runegate's `PGCrypto.Tests.Smoke` is the case: without
  staging credentials it passes in a fraction of a second having checked nothing.
- **X2** The **staging** E2E/Playwright run stays **out of scope** here — it needs a live
  staging env and real secrets, and runs as a scheduled GitHub Action. A **local** E2E run
  is in scope via `--suite e2e`, which routes past the generic runner to the repo's own
  box-side runner (`scripts/win-test-e2e.ps1`): it deploys the IIS stack + SPA on the box
  and runs Playwright against the local origin, using the §R4 SQL Server on
  `localhost:1433`.
- **X3** Runs are **credential-free by default**: no vault materialization in the hot path
  (the hermetic suites need none — LocalDB integrated auth, in-process `TestServer`, mocked
  externals, in-test secret injection). Suites that genuinely configure themselves from the
  **process environment** opt in with **`--env-file <path>`**, which forwards that file's
  `KEY=VALUE` pairs into the suite process. `PGCrypto.Tests.Smoke` is the motivating case:
  it reads its url/key/secret via `Environment.GetEnvironmentVariable` and ships no dotenv
  loader, so with nothing forwarded its Tier 0 gate fails and nothing is actually verified —
  and its secrets cannot ride along in the worktree, since they live in gitignored symlinks
  that §S1's `rsync -az` copies as links that dangle on Windows. The channel is deliberately
  narrow: values travel **base64 over the SSH channel's stdin** into a box-side bootstrap
  that sets them as environment variables and then invokes the normal runner as a child, so
  they appear in **no argv** (the box's process list is readable), **never reach the box's
  disk** (no scp, no temp file — in memory for the run only), and are **never logged** — the
  orchestrator echoes the file path and a count, never a key and never a value, and disables
  xtrace while parsing. Key names must match `^[A-Za-z_][A-Za-z0-9_]*$` and are **rejected,
  not escaped**; values are taken verbatim after the first `=`. A missing, unreadable, or
  pair-less file is a **loud failure** (§X5) rather than a silent unconfigured run — the
  false-green this exists to prevent. So is a non-UTF-8 file: the box decodes with
  `UTF8.GetString`, which substitutes U+FFFD rather than throwing, so a credential carrying
  a stray byte would arrive silently altered and fail just as opaquely. Values interpolated
  into the box-side bootstrap are guarded too — with the flag, a branch name, `CI_DIR`, or
  runner path bearing a quote, backtick, or unintended `$` is refused, since that bootstrap
  is the process holding the credentials. Because the tests run as SYSTEM (§X10), which
  does not inherit the session's environment, the bootstrap also names the forwarded keys
  (never their values) in `WIN_TEST_FORWARDED_KEYS`, and the box-side runner hands those
  variables to the SYSTEM run over a **named pipe whose ACL admits only SYSTEM** — random
  name, created before the run starts and refusing to join an existing pipe of that name —
  so they still touch no argv and no disk. Without the flag the run is unchanged. Distinct from
  the repo-committed `<repo>/scripts/win-test.env` the box-side runner loads for
  **non-secret** config; that loader skips keys already set, so forwarded values win.
- **X4** Each project emits a **TRX + console log** under `<repo>/tmp/win-test/`, fetched
  back to the **tested worktree's** `tmp/win-test/`, not the caller's current directory.
  A run launched from one worktree for another must not land its evidence in the wrong
  checkout, where it would be read as, or overwrite, that checkout's own results.
- **X5** The runner's **exit code mirrors the suite** (0 iff every project passed). A run
  that could not execute (box unreachable, no config, no matching projects) is a **loud
  failure**, never a silent pass. A project that executes **zero tests** is such a
  failure — vstest exits 0 on "no tests found".
- **X5a** Two things are kept **out of that verdict**, because neither is evidence the
  code is broken, and counting them poisons a green run and trains the reader to
  discount real red:
  1. the §X1 support libraries, excluded from **selection** rather than special-cased
     afterwards — so §X5 itself stays absolute: every project actually run must
     execute tests;
  2. tests that shell out to **git against their own checkout**, which cannot work
     because §S excludes `.git` from the sync (they fail "fatal: not a git
     repository"). Excluded by `--filter` from the class list a repo names in its
     `scripts/win-test.env` (`WIN_TEST_EXCLUDE_CLASSES`); the runner names none of its
     own.

  Both exclusions are **loud, never silent**: the applied filter is printed and the
  class names and counts ride in the §X9 summary, so a skip can never read as a pass.
  This covers only "the sync cannot carry what the test reads" — a test that genuinely
  fails on Windows is a real verdict and stays red.
- **X9** The run ends with a **machine-readable verdict**, so a caller need not scrape
  per-project `Passed!`/`Failed!` lines out of a 200k-line log:

  ```
  WIN-TEST-PROJECT name=<proj> rc=<n> passed=<n> failed=<n> skipped=<n> total=<n> stalled=<0|1>
  WIN-TEST-SUMMARY suite=<s> projects=<ok>/<total> passed=<n> failed=<n> skipped=<n> \
                   excluded=<classes|none> stalled=<projects|none> notrun=<projects|none> rc=<n>
  ```

  `stalled=` names projects stopped at the §X7a per-project limit, and `notrun=` the
  projects §X1d left out for want of forwarded credentials; neither is a pass.

  Projects' own scripts parse the summary, so its fields are never renamed or dropped,
  only added, and `rc` stays last: they match `suite=`, `projects=`, `passed=`,
  `failed=`, `stalled=` and `notrun=` each followed by a space, after an optional
  `win-test: ` prefix.

  The summary is also carried in the §X6 sentinel, so the orchestrator echoes it
  without reading the console log at all. It stays **absent** on paths that never reach
  a verdict (lock timeout, build throw) — nothing is reported about a run that did not
  happen.
- **X6** Completion is signalled by an **artifact, not the SSH channel**: the box-side
  runner's final act — on pass, fail, or throw — is writing `tmp/win-test/done.json`
  (run id + real exit code). The orchestrator treats that sentinel as the source of truth
  for "finished"; the SSH session exiting is merely the common case. To keep that common
  case working, the runner **tears down LocalDB** (stop, never delete — §L5 keeps the
  catalog) before exiting, so no child process outlives the run holding the session's
  stdio open.
- **X7** The orchestrator **never blocks indefinitely**: while the suite runs it emits a
  periodic heartbeat (elapsed, remote log progress, TRX presence); it short-circuits as
  soon as the sentinel appears (killing a lingering SSH channel); and past
  `WIN_TEST_TIMEOUT` (default 30 min, applied **per suite** — so `full` allows it once
  for each) it aborts — capturing diagnostics (box power state, remote process list, log
  tail), fetching partial results — and exits **124** with an explicit "possible hang"
  message.
- **X7a** Behind that backstop, the box-side runner gives **each test project its own time
  limit** (`WIN_TEST_PROJECT_TIMEOUT`, default 600 s, or the repo's value in
  `scripts/win-test.env`). A project still running at the limit has **its own** test
  processes stopped — test hosts first, then after 30 s the rest — is reported
  `stalled=1` with rc 124 in its §X9 line, and the run **moves on to the next project**.
  A stall is never a verdict. The motivating case: a unit test host that crashed on a
  background thread partway through its run sat idle for 27 minutes, and every
  project queued behind it waited too. "Its own" means the processes Windows records as
  descended from the process the project was started in (each child started no earlier
  than the parent it names, so a reused process id never counts) and started since the
  project began — both the tree as it stood when the stall was declared and as it stands
  at the second stop, so a child orphaned by the first stop is still reached. Where only
  one thing runs (one-at-a-time, or the X7b build), a process started since then whose
  parent is gone also counts, and so does anything started since then under a `dotnet`
  process whose parent is gone, however old — an MSBuild node an earlier build left and
  this project reused: under the §C1 lock either can only be this run's. If Windows will not list processes, that path falls
  back to stopping by name and start time. Every stop re-checks the process's creation
  time, so an id reused in between is left alone; `sqlservr` is never stopped. Run one at a time, the project is started
  by the runner itself and the limit is enforced from a thread job inside the runner,
  which holds none of the SSH session's handles (§X6); in lanes (§X7b) the runner's own
  loop enforces it on each project's process.
- **X7b** **Lanes, by the repo's opt-in.** A repo may set `WIN_TEST_LANES=<n>` in
  `scripts/win-test.env` to run up to `n` of its test projects at once (capped at the
  box's processor count; unset, `1` or not a whole number runs them one at a time, as
  before). Only the repo can know its projects use catalogs and server logins of their
  own, so it is never set from the orchestrator. With lanes on: the SDK-style projects
  that would have built themselves are built **first, once, together** — one
  `dotnet build` of a throwaway solution listing exactly them, so shared projects are never
  built by two builds at the same moment — under the §X7a limit, and a failed or stalled
  build fails the run with no verdict. Each test project's output (its `TargetPath`, as
  the project evaluates alone, which is what `dotnet test --no-build` reads; asked with
  `-getProperty`, so .NET SDK 8 or later; a project with several target frameworks is
  refused before the build) is deleted
  before that build and must exist after it, else the run fails: the sync keeps `bin\`
  between runs, and a solution build can put output elsewhere, so without this a DLL from
  an earlier run could be what gets tested. Lanes refuse two projects with one file name
  (they would share a log and TRX). Every project is then tested `--no-build`, each in
  a child process of its own whose output goes only to its own log; projects start in the
  usual order; and each project's log, its §X9 line and the summary are printed **in the
  usual order**, as soon as that project and every one before it have finished. The
  §X6/§X9 results keep their shape. A stalled lane's root is stopped through the handle
  the runner holds, never by bare id, and alone (not .NET's tree kill, which would reach
  `sqlservr`); the rest of its tree goes by the rules above; one that still will not stop after three tries, 30 s
  apart, is reported stalled and the run goes on. A run that ends early stops every project still
  running before LocalDB is stopped, and a run in which any selected project has no
  result fails rather than summarising.
- **X7c** **A project run by the repo's own script, by the repo's opt-in.**
  `WIN_TEST_PROJECT_SCRIPT=<project>=<repo-relative .ps1>[,...]` in `scripts/win-test.env`
  runs that test project through the named script instead of `dotnet test` — for a repo
  that splits one slow project across several test processes (kash-cards' integration
  project, each process on a catalog of its own). Unset, nothing changes. A malformed
  entry, or a script that is not a `.ps1` inside the repo that exists, fails the run; an
  entry naming a project the run did not select is reported and ignored. The project is
  built as it otherwise would be (prebuilt, the §X7b build, or a `dotnet build` of it
  inside its time limit), then the script runs from the repo root under the runner's own
  PowerShell 7, as SYSTEM like every test (§X10): `-NoProfile -NonInteractive
  -ExecutionPolicy Bypass -File <script> -NoBuild -Configuration Debug -ResultsDirectory
  tmp\win-test\<project>.shards`, plus `-Filter '<the §X5a filter>'` when there is one. It
  takes the project's place in both modes: its console is the project's log, and the
  §X7a limit covers it and everything it starts (on the one-at-a-time path the second
  stop adds the script's `pwsh` to the names it stops). **The verdict stays the runner's**:
  the results folder is emptied before the script starts; the counts are the sum of every
  `*.trx` in it; and the project passes only if the script exited 0, at least one results
  file is there and every one parses, the sum shows tests executed and none failed, and
  the script's last `TOTAL <p> passed, <f> failed, <s> skipped; <ran> ran of <discovered>
  discovered` line is present, matches the summed passed and failed counts, reports no
  failures, and has `ran` at least `discovered`. Anything else is a failed project, never a
  run without a verdict. It is still one project in §X9 (`projects=`, one
  `WIN-TEST-PROJECT` line), and `excluded=` reads as before. The §C1 lock is unchanged:
  processes of one run may share LocalDB, two runs still may not.
- **X8** Result fetch is **loud**: a failed fetch is reported, and a run that claims pass
  without a TRX from this run fetched locally is reported as a **failure** (green needs
  evidence — X5).

- **X10** The suites run as **SYSTEM**, not as the SSH account. That account is a
  key-only login with no password behind it — by design: the password Azure requires at
  create is random and discarded (devbox.spec, `deploy/providers/azure.sh`) — and Windows
  does not unlock a user's **DPAPI key store** for a session with no password. Any test
  that imports a certificate with its private key into the user's store then fails
  `CryptographicException: Access denied` (runegate's co-signer mutual-TLS tests: 44 of
  them). SYSTEM's key store is protected by the machine, not a password, so it works with
  no credential stored anywhere. So, invoked over SSH, `win-test-run.ps1` is a **relay**:
  it registers a one-off scheduled task `win-test-run-<run id>` that runs the same script
  as SYSTEM (normal priority; a 3-hour execution limit bounds a run whose relay is gone),
  streams that run's console (`tmp/win-test/runner.console`) to the SSH channel, exits
  with its exit code, and deletes the task; a task left by a cut-off relay is deleted by
  the next one unless it is still running. **Everything else runs in the SYSTEM run** —
  §C1 lock, §C2 heartbeat, LocalDB, builds, tests, §X7a limit, teardown and the §X6
  sentinel — so the orchestrator-facing contract is unchanged. One account for all of it
  matters: **LocalDB belongs to the account that starts it**, so `SqlLocalDB start` and
  the tests must be the same account (SYSTEM's `MSSQLLocalDB` is its own instance, under
  its own profile). SYSTEM's NuGet global packages folder is pinned to
  `C:\ci\.win-test\nuget\packages`, because SYSTEM's profile sits under System32, which
  Windows redirects for 32-bit processes such as the Build Tools MSBuild. The local E2E
  runner (§X2) is the repo's own script and is not routed through this.

## I — Invocation & wiring

- **I1** The operator/agent entry point is **`/win-test`** on the Linux box, which calls
  `~/.claude/scripts/win-test.sh`. There is intentionally **no** `deploy/devbox test` alias.
- **I1a** For a run that outlives the caller — an agent session's foreground command is
  killed after about ten minutes, and a run takes 5–25 — the entry point is
  **`~/.claude/scripts/win-test-launch.sh`**, which takes the same arguments, detaches
  the run (`setsid` + `nohup`, stdin closed), logs to the worktree's own `./tmp/`,
  appends `WRAPPER_EXIT <rc>` when it ends, and prints the log path and PID
  immediately. It enforces §C1's single-tenant rule caller-side with an **flock** held
  by the detached run itself for exactly as long as it lives — deliberately not a scan
  of the process table, which under an agent harness matches any command whose text
  merely mentions the script, including the check itself.
- **I2** Box identity + tunables reach the runner via **`~/.config/devbox/win-test/
  runner.env`**, written by `devbox -p win-test up`. Required keys: `RESOURCE_GROUP`,
  `VM_NAME`, `SSH_HOST`, `SSH_PORT`, `SSH_USER`, `SUBSCRIPTION_ID`, `CI_DIR`,
  `CI_RETAIN_DAYS`, `CI_MIN_FREE_GB`, `IDLE_MINUTES`.
- **I3** If `runner.env` is absent, the runner **fails with a clear "stand up the
  appliance first"** message — it does not guess or half-run.
- **I4** Policy lives where it's loaded on demand: the **rule** in global CLAUDE.md
  (Windows tests → `/win-test`, never fake), the **procedure** in the command + scripts +
  this doc, the **which-suites-and-why** in each project's own CLAUDE.md.
- **I5** The box runs **its own copy** of the runner (`~/.claude/scripts/win-test-run.ps1`,
  linked into the repo copy at `REPO_DIR`). Nothing refreshes it on its own and nothing
  warns when it is out of date: after any change to the runner, bring the devbox's
  checkout up to date (`git -C ~/devbox pull --ff-only`) and run
  `devbox -p win-test configure` from the devbox, which sends that checkout's main to
  the box. Until then the box keeps running the old runner.

## Status

The repo scaffolding (profile, runner, command, docs, policy) and the §I2 `runner.env`
emission (written by `devbox -p win-test up` on the operator box) are authored; the
operator box's prerequisites (machine SSH identity, Azure CLI — devbox.spec A6/T5) are
auto-provisioned by its `configure`. The §R engine install — including `rsync`, which
lives in the toolchain layer and re-converges automatically when `toolchain.ps1` changes
(the box records the hash of the script that last completed) — and the §S rsync-over-SSH
sync are **verified end-to-end** on the provisioned appliance: a real `/win-test --suite
unit` synced the worktree to `C:\ci\<branch>`, built it, ran the unit suite green with
every test executed, and fetched the TRX back. A project whose TRX shows zero executed
tests fails the run loud (§X5) — vstest alone exits 0 on that. The §L box-side
idle-monitor is **implemented and verified live**: a SYSTEM scheduled task (every 5 min)
probes the §C1 lock for a *live holder* (an exclusive-open test, so a lock file leaked by
a hard-killed run is cleaned up instead of pinning the box — §L4) and measures idleness
from the newer of the §C2 heartbeat and the OS boot time, then deallocates via the VM's
managed identity (a custom role with only the `deallocate` action, scoped to this VM).
Verified on the appliance: held lock blocks deallocation, stale lock is removed, boot
grace holds, and an untouched box self-deallocated after a real `/win-test` run with no
manual step. Installed by `up`/`toolchain` for profiles that set `IDLE_MINUTES`
(hash-converged like the toolchain, so script or `IDLE_MINUTES` changes re-apply).
