# lin-test — overview

> Why the appliance exists and the mental model. Durable. For the contract (what must be
> true), see [lin-test.spec.md](./lin-test.spec.md). For its Windows sibling, see
> [win-test.overview.md](./win-test.overview.md); for the box it hangs off, see
> [devbox.overview.md](./devbox.overview.md).

## Why

Several Claude sessions share one Linux **devbox** — 4 cores, 8 GB. A project's full check
is sized for that whole machine: anvil's `corepack pnpm check` builds, lints, and runs
about 1,300 tests, some against a Postgres it starts in Docker, and takes about seven
minutes with the box to itself. Two of those at once, and tests start failing on
timeouts. The failures say nothing about the code; they say the box was busy.

A bigger devbox would cost its full price around the clock to absorb a load that is there
a few minutes at a time. So the check goes somewhere else instead: a separate Linux box
that is **off unless a run is happening**, the way win-test already works for the suites
that need Windows. There are two of them, alike, so that checks from different branches
run side by side instead of waiting for each other.

## Mental model

> **devbox is a workspace I live on. lin-test is an appliance I call** — whichever of
> them is free.

```
   Linux devbox (workspace)                          Azure lin-test, lin-test-2
  ┌──────────────────────────┐                      ┌─────────────────────────────┐
  │ edit code, git worktrees │   /lin-test          │  Ubuntu 24.04               │─┐
  │ quick tests locally      │ ────────────────────►│  Node + corepack, .NET 10,  │ │
  │                          │                      │  Docker (+ SQL Server image)│ │
  │                          │  1 pick a free box   │  Playwright libraries       │ │
  │ several sessions at once │  2 wake (az start)   │  /srv/ci/<repo>/<branch>    │ │
  │                          │  3 take its run lock │   (kept warm between runs)  │ │
  │ which run is on which    │  4 rsync worktree    │  no Claude, no vault,       │ │
  │ box                      │  5 run the check     │  no secrets                 │ │
  │ log + verdict ◄──────────│  6 fetch the result  │                             │ │
  │  ./tmp/lin-test/<run>/   │                      │  one run at a time each     │ │
  └──────────────────────────┘                      └─────────────────────────────┘ │
                                                      └─────────────────────────────┘
                                                      each deallocates itself when idle
```

## How a run feels

I'm in an anvil worktree and want the full check before a PR, and the devbox is busy.
Claude runs `/lin-test`. It picks a test box nobody is using — the one that already has
this branch's folder, if that one is free — and wakes it if it was off. My worktree's
files — uncommitted edits included — sync to that branch's folder on the box, and
`corepack pnpm install --frozen-lockfile && corepack pnpm check` runs there with four
cores to itself. The output streams back; at the end there is one line with the exit
code, the test counts and which box it was, and the full log is in `./tmp/lin-test/`.
Only if every box already has someone's check on it does mine wait its turn, and it
says so. Ten idle minutes later the box turns itself off.

Measured on the appliance in November 2026, with anvil's check (about 1,290 tests):

| | |
|---|---|
| Wake from deallocated to the first SSH answer | 35 s |
| The check, branch folder warm | about 4 min 40 s |
| The check, first run of a branch (cold install, database image pull) | about 5 min 20 s |
| A second run asked for at the same moment | on the other box, side by side |
| A third at the same moment | queues on one: its own run plus the one ahead of it |
| Idle to deallocated | 10 to 15 min (ten idle minutes, checked every five) |
| `devbox -p lin-test up` from nothing | under 5 min |

## Key choices

- **Appliance, not workspace — and credential-free.** lin-test holds the *engine* (Node,
  Docker, the Playwright libraries), not my code and nothing of mine: no Claude Code, no
  vault, no forwarded agent, no clone of this repo. What reaches it is the files git
  knows about in one worktree, and one command. A check that needs a secret to pass is a
  finding about that check, not a reason to send the secret.
- **Runs queue; they do not run side by side.** A check starts its own services on fixed
  local ports — anvil's Postgres on `127.0.0.1:5435` — so two at once on one box would
  collide exactly as two devbox sessions do. One box-wide lock, held from before the sync
  until after the command, makes them take turns. This is the simplest thing that is
  correct, and it is what win-test does. The alternative — a port per run — would mean
  changing each project to suit the appliance.
- **Two boxes, shared by every session.** One was the plan until the queue hurt: with
  several branches in flight, a run waited 20 to 40 minutes for its turn. So there is a
  second, identical appliance, and a run goes to whichever nobody is using. Not a box
  per session — that would cost more disk and more cold starts — and still one run at a
  time on each. A third is one command and one name on a list.
- **A run is placed from the devbox's own notes.** Every run starts on the devbox, so it
  keeps a note of which runs are on which box, and a run chooses before it contacts
  anything: a box nobody is using, preferring the one that already has the branch's
  folder; a queue only when all are busy. Asking the boxes instead would mean waking
  one to find out it was busy.
- **The box owns its own lifecycle.** The runner only ever *starts* it. A timer on the box
  deallocates it once no run holds the lock and it has been idle ten minutes — a real
  deallocate, because a VM that is merely powered off is still billed. So parallel
  sessions can't stop the box out from under each other, and a run that dies cannot leave
  it on.
- **git decides what is synced.** The files git tracks plus the untracked ones it does not
  ignore — so `node_modules`, build output and `.env` stay home, and the box's copy of a
  branch keeps its own installs warm between runs. The box gets a stand-in git repository
  (one snapshot commit, no history, no remote) because a check may reasonably ask git
  what the project's files are.
- **The project says what its check is.** `scripts/lin-test.env` in the repo, or the
  obvious thing for a pnpm project with a `check` script. A project that says neither
  gets a refusal, not a guess.
- **No container outlives a run.** A check's database runs in Docker, and Docker's
  containers are not stopped when the check is: one killed or timed out would leave its
  databases holding memory and ports for the next run. So the runner removes every
  container on the box just before each command and again after it, whatever the
  outcome; a runner killed outright is cleaned up after by the next run. The box only
  runs checks, one at a time, so nothing on it is meant to last longer than that. The
  images stay, and the ones a check needs are pulled when the box is set up, so a run
  does not start with a download.
- **The runner travels with the run.** The box-side half is copied over each time rather
  than installed, so there is no second copy on the box to drift from the devbox's.

## .NET checks and SQL Server

runegate's tests are .NET 10 and start one SQL Server container per test project,
because SQL Server logins belong to the server and the projects cannot share one. They
have run here since December 2026; the Windows box is kept for kash-cards (.NET Framework) and
for runegate's occasional Windows canary before a production release.

The box carries one .NET install, Microsoft's, with the SDK bands projects pin (10.0.1xx
and 10.0.4xx today) side by side in `/usr/share/dotnet`; each project's `global.json`
picks its own (spec §R4b). Ubuntu's own .NET packages are not used: Ubuntu builds only
the 1xx band, which a project pinning 10.0.400 cannot use.

The box's 16 GB is the limit. Each SQL Server wants about 2 GB and must be capped
(`--memory` and `MSSQL_MEMORY_LIMIT_MB`): uncapped, each one sizes itself to most of the
machine. After the system, Docker and the build and test processes, about **four or
five** fit at once, so a check runs its projects in batches of that size rather than
all fourteen together. All at once would need 64 GB (`E8as_v7`, 8 vCPU, $0.599/hour, or
`D16as_v7`, 16 vCPU, $0.912/hour); `E4as_v7` (4 vCPU, 32 GB, $0.300/hour) would fit
about eleven. Those prices are per running hour; an idle box costs the same as now.

A check that uses both boxes at once (the .NET lane on one, the rest on the other) is
two runs: each is placed on its own, and they land on different boxes when both are
free. If another session is on one of them, the second run may queue behind the first
instead. `LIN_TEST_RUNNER_ENV` pins a run to one box; each run's log is the path its
launcher printed, since `tmp/lin-test/latest` names only the newest.

## What it costs

Prices are Azure's public pay-as-you-go rates for Linux in southeastasia, November 2026.

| | |
|---|---|
| `Standard_D4as_v7` (4 vCPU / 16 GB) while running | $0.228 / hour |
| 64 GB Premium SSD (P6), always | $10.21 / month |
| Static public IP, always | $3.65 / month |
| **Off, per month, each box** | **about $14** |
| One isolated run (the run plus its ten idle minutes) | about $0.08 |
| The same VM left on all month | about $166 |

The second box adds its $14 a month and, each time it is woken, the ten to fifteen idle
minutes before it turns itself off again — about 5 cents. The runs themselves cost what
they did: the same minutes, on two boxes instead of one.

The size was chosen for the room it had as much as its price: the `D4ads_v7` win-test
uses is the same generation at $0.286/hour, but its vCPU family's quota was nearly spent,
and its extra local disk is of no use to a box that deallocates between runs.

## Out of scope (for now)

- Parallel runs on one box (see above).
- Moving a queued run to a box that frees up first, and sharing a branch's folder
  between boxes.
- Forwarding secrets to a run. win-test has a narrow channel for that because some of its
  suites cannot run without one; nothing here needs it yet, and not having it is what
  makes "credential-free" a property of the box rather than a habit.
- Suites that need real git history or a remote: the box's copy has neither.
- Pruning Docker images. The box prunes its own branch folders and every run's
  containers, not the images a check pulls; with a few database images that is little,
  and `down` + `up` is the reset if it ever is something.
