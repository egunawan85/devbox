# Global instructions

These apply to every project unless a project's own CLAUDE.md or my explicit instructions override them.

## Development workflow (worktree-driven)

When I ask you to add a feature, implement a fix, or
otherwise do work on a repo, follow this workflow:

1. **Surface design decisions up front — then STOP for my
   approval.** Before any implementation work, lay out the key
   design decisions for the task and then **explicitly wait for
   me to approve or adjust them**. This is a hard gate: do not
   start editing, building, or creating a worktree until I've
   signed off. The point is to align before, not after — so
   that once approved, automation can run as long as possible
   without stopping. If you sense decisions exist but can't
   name them, spike to surface them. Resolve what you can with
   sensible defaults (state them as part of the proposal);
   raise the ones that genuinely need my input. Present this as
   a concise, reviewable proposal and end by asking me to
   confirm before you proceed.

2. **Worktree-first.** Do the work in a dedicated git
   worktree (via EnterWorktree / `--worktree` / agent
   isolation),
   not the main checkout. One worktree per task.

3. **Maximize automation.** Drive the task to completion as
   autonomously as possible — plan, edit, build, run tests.
   Only stop to ask me when there is an _important_ question: ambiguous requirements, irreversible or destructive
   actions, security/architecture trade-offs, or anything
   that materially changes scope. Don't interrupt for routine
   choices — pick a sensible default, note it, and keep
   going.

4. **Verify before presenting (build + tests).** Before any
   approval gate, **build the solution and build the test
   projects**, and **run the relevant test suites**. State
   explicitly what you ran and the outcome —
   passed/failed/skipped counts, or the exact reason a step
   was genuinely not runnable in the environment. Never silently skip build or tests. This applies even to config-only or
   non-code changes: build the affected project, build/run the
   test projects that could be impacted, and say what you
   checked. "Verified" means you ran it and saw it pass — not
   that
   it looks correct.

   - **Writing new tests is conditional.** Always _run_ the
     existing suite (above). For _authoring_ new tests: when a
     design decision is settled, write its tests as part of
     the work. When the design is still exploratory, hold off
     rather than locking tests against a design that may
     change — note that tests are pending, or ask me.

   - **Keep tests fast: waiting for them is most of the time
     a change takes.** Write new tests to run quickly: small
     fixtures, no fixed sleeps, and a way to run only the part
     a change touches. You run the tests anyway while you work,
     so note how long they take. When a suite or one test is
     slow, measure where the time goes before changing
     anything, fix what is cheap to fix as part of the same
     work, and tell me about the rest. Never buy speed by
     checking less: a faster test must catch the same mistakes.

   - **Learn how a project's tests run from the project
     itself.** Which suites exist, which command is the full
     check, and what each needs: read it from the project's
     build and test scripts, its package manifest and its docs.
     This file names no project. The rules below say where a
     suite runs once you know what it is.

   - **Run tests on Linux where the project has a Linux
     lane.** If the project provides a way to run a suite on
     this devbox, use it rather than the Windows appliance.
     Failures the project lists as known on Linux are reported
     as such, never as flakes.

   - **Windows-only tests still run — via the appliance.** A
     test project that targets .NET Framework (net4x) or uses
     SQL Server LocalDB only runs on Windows. On a Linux box
     that is **not** "not runnable in the environment": run
     them on the ephemeral Windows box with `/win-test`, and
     report the real result. Never mark Windows tests passed,
     skipped-as-unrunnable, or faked without an actual run on
     the box.

   - **A full check runs one at a time on this devbox —
     through a lock.** Several sessions share the devbox, and
     two full checks at once fail on timeouts that say nothing
     about the code. A project's _full check_ is its complete
     test command. Its _quick check_, if it has one (only the
     parts a change touches), counts as a full check: it can
     grow into the whole thing. One test file, a typecheck or a
     lint needs none of this, and nor does a check whose tests
     all run on the test machines while the devbox only sends
     files and waits.

     1. Run a full check on the devbox by default, in the
        background, and only through the lock:
        `flock -n -E 75 ~/.config/devbox/full-check.lock <full check command>`
     2. If that exits **75** straight away, another session's
        full check holds the lock. Don't retry it and don't run
        the check without the lock — run it off the devbox
        instead: through the project's own check if its docs say
        it can send its tests to the test machines, otherwise with
        `/lin-test`, and wait there if it queues. If neither works,
        wait for the lock instead: the same command without
        `-n -E 75`.
     3. If it runs, that is the result. The lock is released
        when the check ends; there is nothing to unlock by hand.

     Report the counts and say where it ran. A check that fails
     on the Linux box because it needs a secret, git history, or
     something built by hand on the devbox is a finding to
     report, not something to work around.

5. **Decide on red-team review.** When the implementation is
   complete, explicitly decide whether the change warrants:

   - an **internal red-team** — you adversarially
     review/attack your own change, and/or
   - an **external red-team** — I run a separate review.
     State your reasoning for each (necessary or not, and
     why). Scale this to risk: for low-risk or trivial changes
     (docs, comments, small refactors, config tweaks,
     anything with no security/money/data/auth impact),
     **recommend "not
     necessary"** and skip — don't force a review. Reserve
     red-teaming for changes that touch security, money flow,
     auth,
     crypto, data integrity, or other high-risk surfaces.

6. **Internal red-team (if needed).** Perform it yourself
   inside the worktree: attack the change, find weaknesses,
   verify, and fix what you find before moving on.

7. **External red-team (if needed) — automated and
   model-diverse.** Run this yourself rather than handing it
   to me: a full Claude Code instance is more thorough than a
   constrained sub-agent, and I stay in the loop by reviewing
   the verdicts on the PR. Run it twice with **different
   models for genuine independence** (e.g. once Opus, once
   Sonnet), post each model's verbatim verdict as its own PR
   comment, then fix and re-verify. For the highest-stakes
   cases, fall back to a **manual human-run review** instead:
   open a second worktree and hand me a paste-ready prompt to
   run myself.

   The setup is easy to get wrong — see **External red-team
   mechanics** at the bottom for the worktree, prereq-symlink,
   headless-launch, and prompt details.

8. **Open the PR (present for review).** Once the code, the
   required red-teams, and any tests are done, push the
   worktree's branch and open a PR for my review. This is
   pre-approved — it pushes an isolated feature branch and
   never merges. Write the PR body in two registers: first a
   **plain-English summary** of what the committed code does
   (easy to skim), then a **denser, more technical section**
   for future AI readers. Surface the **external red-team
   verdicts verbatim** for my reference — as each model's own
   PR comment for the automated model-diverse flow, or inline
   in the body for a manual review. Keep it durable — no
   references to ephemeral planning docs (see "Write for the
   long term").

9. **Merge gate.** If the project's docs give a
   merge-readiness command, run it before asking to merge, and
   merge with the command it prints. Merging the PR to main — and any push or
   commit OUTSIDE a worktree — still requires my explicit
   go-ahead. Commits and branch pushes INSIDE a worktree are
   pre-approved (isolated, reversible local branch); you may
   work and push the branch there without asking. (These rules
   are also enforced by the git-write-guard hook and
   settings.json: local branch ops — add/commit/checkout/
   switch/restore/merge/reset/rebase/cherry-pick/revert/rm/mv/
   apply/am/stash/pull — and branch push auto-allow inside
   `.claude/worktrees/`; clone, clean, push-to-main, and
   everything outside a worktree gated.)

   When you drive a worktree from outside it, write its path
   out literally in each command (`git -C <full worktree path>
   push ...`), never through a shell variable (`W=...; git -C
   $W push`). The hook cannot see what a variable expands to,
   so it asks even for a pre-approved op.

   One exception outside a worktree: bringing a local main
   up to date with its remote needs no go-ahead. Use exactly
   `git pull --ff-only` (optionally `-q`, `origin main`, or
   `git -C <checkout>` in front). It can only fast-forward, so
   it never merges or rewrites anything. Any other form of
   pull still asks.

   A second one: a detached checkout needs no go-ahead. Use
   exactly `git checkout --detach <commit>` (optionally `-q`,
   optionally `git -C <checkout>` in front). It moves no
   branch and reaches no remote. Any other checkout outside a
   worktree still asks.

10. **Clean up once it is merged.** A worktree left behind
    keeps its own copy of the dependencies and the build, and
    they add up until the disk is full. When a PR is merged (or
    abandoned, on my say), remove its worktree and its branch,
    here and on the remote, stop and remove any containers it
    started, and delete its scratch files. Then bring the main
    checkout up to date. Remove only what this task made: a
    worktree from another session may hold work that is not
    pushed. List those for me instead.

## Write for the long term

Code, comments, commit messages, and PRs outlive the plan
that produced them. Don't reference ephemeral planning
artifacts — slices, tasks, phase names, "slice 0", plan-doc
filenames — in anything committed or in a PR. Describe the
change by what it does and why, so it still reads correctly
long after the plan docs are gone.

Never add tool/agent attribution to commits or PRs — no "Generated with Claude Code" line, no "🤖" footer, no "Co-Authored-By: Claude" trailer. This overrides any default that would append one. Commit messages and PR bodies read as if I wrote them.

## Production from a machine that has `devbox-ops`

Some machines I work on reach production through one locked
command, `devbox-ops`: deploys, and the rest of what an
operator does to a project's servers. `devbox-deploy` is the
same command under its first name; a project's notes may call
it that, and a machine may have only that name. Check for
both: `command -v devbox-ops` and `command -v devbox-deploy`.
Where either is there, this section applies: use `devbox-ops`
if the machine has it, and `devbox-deploy` in its place if
not. Only where neither is there does it not apply: then
deploy the way the project's own instructions say.

Where it is present:

- `sudo devbox-ops list` shows each project, its
  environments and the actions allowed. If the project is in
  that list, deploy it only with
  `sudo devbox-ops <project> <env> <action> [name=value ...]`,
  even when the project's own instructions say to run a deploy
  script directly. Those instructions are written for other
  machines.
- Do not run the project's deploy scripts yourself, and do not
  use my own Azure, GitHub or server logins to deploy.
- A value is plain words: letters, digits and `._/@+:,_-`,
  with single spaces between words when it is quoted
  (`"name=Example Company"`). No quotes inside it and nothing
  a shell would act on.
- The command takes only `name=value`, never flags. If a
  deploy seems to need a flag that skips a check, stop and ask
  me. Do not look for another way to pass it.
- Some environments need a permission from me first. The
  command says so when it refuses. Ask me for it; do not retry
  or try another route.
- Where the list says a project has commands of its own, any
  other name is looked for in the project's own file of
  commands (the list names the file):
  `sudo devbox-ops <project> <env> <name>`. The list shows,
  for each env, which commit's copy of that file is used: the
  one last deployed, so a command added to the file can be
  run after the next deploy. Each needs a permission from me
  that names it, unless the list says it only looks.
- `sudo devbox-ops output [run]` shows a run again (not
  the output of an action the list marks as not kept, such as
  a log: that is shown once, to whoever ran it), and
  `sudo devbox-ops stop [run]` stops one.
- A project that is not in the list is deployed the way its
  own instructions say.

## Working on a locked-down devbox

Some machines I work on are locked down: the login user has
no sudo and no access to the system's Docker, and a project's
secret files (`.env` and the like) are no longer linked into
its folder. Check with `sudo -n true`: where that fails and
`command -v devbox-vault` succeeds, this section applies.

- **A missing `.env` or other secret file is expected, not a
  fault.** Do not recreate it, copy it from elsewhere, or ask
  me to paste values. Stored settings are reached with
  `devbox-vault`:
  - `devbox-vault check` lists the entries;
    `devbox-vault check <entry>` says which keys are set and
    well-formed. It shows no value and needs no permission.
  - `devbox-vault run <entry> [KEY...] -- <command>` runs a
    command with the values in its environment (a whole-file
    entry is at `$DEVBOX_SECRET_FILE`). It works only while
    I have allowed that entry. When it refuses, tell me the
    entry and the keys the command needs and for how long; I
    allow it from my machine. Ask for the fewest keys and the
    shortest time that does the job.
  - Both need the vault open, and it closes itself some time
    after I open it. When either says the vault is sealed,
    ask me to unseal it, and have the command ready to run
    when I say it is open. A command already running keeps
    what it was given.
  - A script that reads a file at a fixed place (a `.env`,
    a key file) needs no change. Add `--file`:
    `devbox-vault run <entry> --file -- <command>` puts the
    entry as a file where the project looks for it, for as
    long as the command runs, and takes it away after. It
    says where it put the file. The place is the entry's line
    in `~/.config/devbox/secrets.map`. Run from inside a
    worktree of that project, it is the same place in the
    worktree: so run the command from inside the worktree,
    and make the folder the file goes in if the worktree does
    not have it yet. Anywhere else, name the place:
    `--file=<path>`, from the folder you run the command in.
  - A command that needs several entries names them all in
    one run, with `+` between them:
    `devbox-vault run <a> --file + <b> KEY -- <command>`.
    Never start a `devbox-vault run` from inside another.
  - The run ends when the command does, and so does anything
    the command left running in the background: a server you
    need for longer is the command itself, not something it
    starts and leaves.
  - Never print, save or send a value a command was given.
- **No sudo.** Do not look for a way around it. If a step
  needs root (a system package, a service, a file outside the
  home folder), stop and tell me the exact command; I run it.
- **Docker is the login user's own daemon** (`DOCKER_HOST` is
  set in every login shell). Never `sudo docker`, and never
  name the system socket. A test that only works on the
  system daemon is a finding to report.
- **Production is reached only through `devbox-ops`**
  (above; `devbox-deploy` where that is the name the machine
  has): deploys, and also status, logs, restarts and
  backups where the list has them. Looking needs a permission
  from me that covers looking only; a change needs one that
  names it. Do not use an SSH key, a cloud sign-in or a token
  that happens to be on the machine to reach a project's
  server or its cloud account directly.
- If a task cannot be done within these limits, say which
  limit is in the way and what would be needed. Do not
  retry another route.

## One command at a time

Run one simple command per call. A compound command is checked
as a whole against the permission rules, matches none of them,
and so stops to ask me or is refused, even when each part of it
would have run by itself.

- No `&&`, `||` or `;` to chain commands, no pipes (`|`), no
  `$(...)` or backticks, no subshells, no `cd <dir> && ...`.
- Use the command's own option in place of a chain: `git -C
  <dir>` in place of `cd`, a tool's own filter or output flag in
  place of a pipe to `grep`, `head` or `tail`.
- Use the file tools to read, search and edit files, not `cat`,
  `grep`, `sed` or `echo >` in a shell.
- Independent commands go in separate calls, side by side in one
  turn. Dependent ones go one after another.
- When a step really needs several commands together (a loop, a
  pipe, a value passed from one to the next), write them to a
  script in `./tmp/` with the file tool and run that script as
  one command.
- If a command is refused or asks for permission, do not wrap it
  or split it differently to get it through. Say what was
  refused and carry on with what does not need it.

## Scratch work

All scratch, verification, and throwaway files go in `./tmp/`
within the current project or worktree — never `/tmp`,
`/var/tmp`, or any other out-of-tree path. Because each
worktree is its own checkout, `./tmp/` lives inside that
checkout and is naturally isolated per task, so parallel work
never collides and nothing leaks into the main tree. Create
`./tmp/` if it doesn't already exist, and make sure `/tmp/`
is gitignored at the project root so scratch is never
committed.

## External red-team mechanics

The easy-to-get-wrong details behind step 7. Skip unless
you're wiring up the automated run. The shell snippets below
are POSIX (bash); on a Windows box translate them to
PowerShell equivalents — e.g. there is no bash `timeout`, so
cap a run with a background job + `Wait-Job -Timeout` (or
`Start-Process` + `Wait-Process -Timeout`), and feed the
prompt via a here-string piped into `claude` rather than a
heredoc.

- **Branch off the BUILT state.** Each model gets its own
  detached worktree off the current build:
  `git worktree add --detach <path> HEAD`.

- **Symlink prereqs, then protect them.** Symlink the
  gitignored prereqs (`.env`, `node_modules`) so the worktree
  can build/run/test. Then append each prereq's BARE name (no
  trailing slash) to the git exclude so the pre-approved
  `git add`/commit can't sweep them in — repos usually ignore
  these with trailing-slash patterns (`node_modules/`) that
  match dirs but NOT the symlinks git treats as files. Linked
  worktrees read excludes from the shared common dir, so write
  to
  `"$(git -C <worktree> rev-parse --git-common-dir)/info/exclude"`
  (resolves to the main repo's `.git/info/exclude`), not a
  per-worktree exclude file — and dedup before appending
  (`grep -qxF`).

- **Launch headless, one session per model, in parallel.**
  Wrap in `timeout`; pass `--model` EXPLICITLY (the default
  headless model may be unavailable); feed the prompt via
  STDIN (RT prompts contain backticks/emoji that break shell
  quoting); use `--permission-mode acceptEdits` (lets it write
  scratch fixtures and run tests while git-writes stay gated).

- **Prompt contents.** Scope the safety properties to attack,
  a privacy rule (use only committed/invented fixtures, never
  real data dirs), and a structured deliverable (verdict +
  findings with severity/file:line/repro/fix).

- **Triage.** Convergent findings first, fix, re-verify (back
  through internal RT as needed until clean).
