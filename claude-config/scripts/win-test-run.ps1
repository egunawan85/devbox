<#
.SYNOPSIS
  win-test-run.ps1 — the box-side half of the win-test appliance. Runs one Windows-only
  test suite against a synced worktree, under a box-wide lock, and records a heartbeat so
  the idle-monitor knows when it's safe to deallocate.

.DESCRIPTION
  Invoked over SSH by claude-config/scripts/win-test.sh (the Linux orchestrator). It never
  starts or stops the VM — lifecycle is the idle-monitor's job (spec §L). Responsibilities:

    1. Acquire a box-wide lock. Every run uses the one (localdb)\MSSQLLocalDB instance, and a
       repo's test catalogs have fixed names, so two runs of the same repo at once (two
       branches, say) would drop and rebuild each other's databases. Concurrent invocations
       queue here rather than corrupt each other. Within one run, a repo may let its test
       projects run side by side (LANES below): that is safe only because the repo's
       projects use catalogs and server logins of their own, which the repo vouches for by
       opting in.
    2. Ensure LocalDB is up (SqlLocalDB start MSSQLLocalDB).
    3. dotnet test the suite's projects, emitting a TRX + console log into
       <RepoDir>/tmp/win-test/ (win-test.sh rsyncs that back). Each project is routed
       by its SHAPE, not its name: a classic packages.config csproj is prebuilt with
       nuget + the VS BuildTools MSBuild and tested --no-build; an SDK-style csproj
       (<Project Sdk=...>) restores and builds itself under `dotnet test`, whichever
       suite glob its filename happened to match.
    4. Stop LocalDB, release the lock, bump the heartbeat, garbage-collect stale
       per-branch dirs — then write tmp/win-test/done.json, the completion sentinel.

  LocalDB MUST be stopped on every exit path: a lingering sqlservr.exe inherits the SSH
  session's stdio handles, so the orchestrator's blocking ssh never sees EOF and hangs
  long after the suite finished. The sentinel exists for the same reason: it carries the
  real exit code, so the orchestrator can trust "finished" without trusting the SSH
  channel (spec §X6).

  Exit code mirrors `dotnet test` (0 = all passed), except that a project which executes
  zero tests fails the run — vstest exits 0 on "no tests found", which would otherwise be
  a silent pass (spec §X5). Two things are deliberately kept OUT of that verdict, because
  neither is evidence the code is broken: the Fixtures/Support helper libraries (no test
  adapter, zero tests by design — excluded from selection), and tests that shell out to
  git against their own checkout (the sync omits .git, so they cannot run here — excluded
  by --filter). Both exclusions are printed and counted in the summary line below.

  The run ends with one machine-readable line per project and one for the run:

    WIN-TEST-PROJECT name=<proj> rc=<n> passed=<n> failed=<n> skipped=<n> total=<n> stalled=<0|1>
    WIN-TEST-SUMMARY suite=<s> projects=<ok>/<total> passed=<n> failed=<n> skipped=<n> \
                     excluded=<classes|none> stalled=<projects|none> notrun=<projects|none> rc=<n>

  stalled= names projects stopped at the per-project time limit (-ProjectTimeoutSec) —
  a stall, never a verdict. notrun= names projects the repo marks as needing forwarded
  credentials (WIN_TEST_SKIP_WITHOUT_ENV_FILE) that a broad suite left out because none
  were forwarded.

  The summary is also carried in done.json, so the orchestrator can report the verdict
  without parsing the console log at all.

  LANES. A repo can let several of its test projects run at once by setting
  WIN_TEST_LANES=<n> in its scripts/win-test.env (capped at the box's processor count).
  Unset, or 1, the projects run one after another exactly as before. With n > 1:
    - the selected SDK-style projects are built once, together, through a throwaway
      solution (one `dotnet build`, so shared projects are built once and never by two
      builds at the same moment), and every project is then tested --no-build. Each test
      project's output is deleted before that build and must exist after it, so a DLL
      left by an earlier run is never what gets tested;
    - up to n projects run at a time, in the usual order, each in its own child process
      whose output goes only to its own <name>.log;
    - each project's log, its WIN-TEST-PROJECT line and the summary are printed in the
      usual order, as soon as that project and every one before it have finished, so the
      results have the same shape as a one-at-a-time run.
  PROJECT SCRIPTS. A repo can have one of its test projects run by a script of its own in
  place of `dotnet test` — to split one slow project across several test processes, say —
  by setting, in its scripts/win-test.env:
    WIN_TEST_PROJECT_SCRIPT=<project>=<repo-relative .ps1>[,<project>=<path>...]
  The project is built exactly as it would be otherwise, and the script is then run, from
  the repo root, as
    <this runner's pwsh> -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <script>
        -NoBuild -Configuration Debug -ResultsDirectory <results>\<project>.shards
        [-Filter '<the dotnet test filter a plain run would use>']
  in the project's slot: its console goes to <project>.log, and the per-project time limit
  covers it and every process it starts. The folder is emptied first. The verdict stays the
  runner's: the counts are the sum of every *.trx the script left in the folder, and the
  project passes only if the script exited 0, at least one results file is there and
  readable, the sum shows tests executed and none failed, and the script's last line
  `TOTAL <p> passed, <f> failed, <s> skipped; <ran> ran of <discovered> discovered` names
  the same passed and failed counts, no failures, and no fewer ran than discovered. It is
  still one project in the summary. A malformed entry, or a script that is not a .ps1 inside
  the repo, fails the run.
  In both modes the per-project time limit stops only that project's own processes: those
  Windows records as descended from the process the project was started in (as they stood
  when it stalled, and as they stand 30 s later), and started since the project began.
  Where only one thing runs, processes started since then whose parent is gone are its
  too (see the helpers below).

  WHICH ACCOUNT RUNS THE TESTS. The SSH session is a key-only login with no password behind
  it (the box account's password is random and discarded at create). Windows will not unlock
  a user's DPAPI key store for such a session, so any test that imports a certificate with
  its private key into the user's store fails "Access denied". So invoked over SSH, this
  script is only a RELAY: it starts itself again as SYSTEM through a one-off scheduled task
  (SYSTEM's key store is protected by the machine, not a password), streams that run's
  console back, and exits with its exit code. Everything else — lock, LocalDB, builds,
  tests, teardown, done.json — happens in the SYSTEM run. LocalDB belongs to the account
  that starts it, so starting it and testing against it must be the same account.

.PARAMETER RepoDir   The synced worktree on the box, e.g. C:\ci\my-branch.
.PARAMETER Suite     unit | integration | smoke | all | modern | projects  (default: integration).
                     'projects' runs exactly the test projects named by -ProjectNames, of either
                     shape, and nothing else.
.PARAMETER RunId     Opaque id echoed into done.json so the orchestrator can tell this
                     run's sentinel from a stale one. Optional.
.PARAMETER ProjectNames
                     Comma-separated test project names (the .csproj base name, any case), for
                     -Suite projects. A name that matches no test project fails the run. (Not
                     -Projects: PowerShell variable names ignore case, so that parameter would
                     be the same variable as the $projects list below, and assigning the list
                     to a [string] parameter flattens it into one string.)
.PARAMETER ProjectTimeoutSec
                     Per-project time limit. Past it the project's test processes are stopped,
                     the project is reported stalled (rc=124) — a stall, never a verdict — and
                     the run moves on to the next project. 0 (the default) means the repo's
                     WIN_TEST_PROJECT_TIMEOUT from scripts/win-test.env, else 600.
.PARAMETER EnvFileForwarded
                     Set by the orchestrator when --env-file forwarded credentials. Projects the
                     repo lists in WIN_TEST_SKIP_WITHOUT_ENV_FILE join the broad suites (all,
                     modern) only when it is set. The forwarded variables themselves are named
                     by WIN_TEST_FORWARDED_KEYS, which the orchestrator's bootstrap sets.
.PARAMETER CredentialPipe
                     Internal: set only by this script's own relay half when it hands a run to
                     SYSTEM (see WHICH ACCOUNT RUNS THE TESTS above). The named pipe the forwarded
                     credentials arrive on.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string] $RepoDir,
  [ValidateSet('unit','integration','smoke','all','modern','projects')] [string] $Suite = 'integration',
  [string] $RunId = '',
  [string] $ProjectNames = '',
  [int] $ProjectTimeoutSec = 0,
  [switch] $EnvFileForwarded,
  [string] $CredentialPipe = ''
)
$ErrorActionPreference = 'Stop'

# Failure until proven otherwise: exit paths that never reach the pass/fail verdict
# (lock timeout, restore/build throw) must still report non-zero in the sentinel.
$script:rc  = 1
$script:err = $null
# The machine-readable verdict line (see the summary block at the end of the run). Stays
# null on paths that never reach a verdict — a lock timeout or a build throw — so the
# orchestrator prints nothing rather than a summary of a run that did not happen.
$script:summary = $null
# The projects running in lanes, if any (see LANES above), so teardown can stop them.
$script:laneSlots = $null

# Appliance state lives outside any one branch dir so it survives GC and --clean.
$StateDir  = 'C:\ci\.win-test'
$LockFile  = Join-Path $StateDir 'run.lock'
$Heartbeat = Join-Path $StateDir 'last-activity'
$CiRoot    = Split-Path $RepoDir -Parent
New-Item -ItemType Directory -Force -Path $StateDir | Out-Null

# Results dir up front — even a run that dies waiting for the lock must be able to leave
# a done.json behind for the orchestrator.
$results = Join-Path $RepoDir 'tmp\win-test'
New-Item -ItemType Directory -Force -Path $results | Out-Null

function Touch-Heartbeat { Set-Content -Path $Heartbeat -Value (Get-Date -Format o) }

# A project's own processes, for the per-project time limit. Windows records each process's
# parent, so a project's processes are the tree below the process it was started in. A
# child counts only if it started no earlier than the parent it names (a dead parent's id
# can be reused by an unrelated process) and only if it started since the project began.
#
# The tree alone misses a process whose parent has died, since its recorded parent then
# leads nowhere: a child of a test host the first stop just killed, or an MSBuild worker
# node left by an earlier build and reused by this one. So a stall stops (a) the tree as it
# stood when the stall was declared, again later, wherever its members have since got to;
# and (b) where only one thing runs — a project on the one-at-a-time path, or the
# build-first step — any process started since that began whose parent is gone, which
# under the box lock can only be this run's. Lanes don't need (b): their children disable
# MSBuild node reuse, and (a) covers what the first stop orphans.
#
# Every stop checks the process still has the creation time it was listed with, so an id
# reused in between is left alone. sqlservr is never stopped: LocalDB serves every project
# and is stopped once, at teardown; nor is this runner. Kept as text so the watchdog
# thread jobs can define the same functions.
$TreeFunctions = @'
function Get-ProcessTable {
  @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, CreationDate, Name -ErrorAction SilentlyContinue)
}
function Select-ProcessTree($Table, [int] $RootPid, [datetime] $Since) {
  $byParent = @{}
  foreach ($p in @($Table)) {
    $k = [int]$p.ParentProcessId
    if (-not $byParent.ContainsKey($k)) { $byParent[$k] = [Collections.Generic.List[object]]::new() }
    $byParent[$k].Add($p)
  }
  $root = @($Table | Where-Object { [int]$_.ProcessId -eq $RootPid }) | Select-Object -First 1
  if (-not $root) { return @() }
  $found = [Collections.Generic.List[object]]::new()
  $queue = [Collections.Generic.Queue[object]]::new()
  $queue.Enqueue($root)
  while ($queue.Count -gt 0) {
    $parent = $queue.Dequeue()
    $kids = $byParent[[int]$parent.ProcessId]
    if (-not $kids) { continue }
    foreach ($c in $kids) {
      if ([int]$c.ProcessId -eq [int]$parent.ProcessId) { continue }
      if ($c.CreationDate -lt $parent.CreationDate) { continue }
      $found.Add($c)
      $queue.Enqueue($c)
    }
  }
  return @($found | Where-Object { $_.CreationDate -ge $Since })
}
# Started since $Since, and the parent it names is gone (or is a newer process that reused
# its id).
function Select-Orphans($Table, [datetime] $Since) {
  $byId = @{}
  foreach ($p in @($Table)) { $byId[[int]$p.ProcessId] = $p }
  return @($Table | Where-Object {
    $_.CreationDate -ge $Since -and (
      -not $byId.ContainsKey([int]$_.ParentProcessId) -or
      $byId[[int]$_.ParentProcessId].CreationDate -gt $_.CreationDate) })
}
# What leftover dotnet processes — ones whose parent is gone, however old, such as an
# MSBuild worker node an earlier build left and this project's build reused — have started
# since $Since. Their own start predates the project, so Select-Orphans skips them; what
# they run for the project (vstest, a test host) is found here.
function Select-UnderLeftovers($Table, [datetime] $Since) {
  $byId = @{}
  foreach ($p in @($Table)) { $byId[[int]$p.ProcessId] = $p }
  $found = @()
  foreach ($p in @($Table)) {
    if ([IO.Path]::GetFileNameWithoutExtension([string]$p.Name) -ne 'dotnet') { continue }
    $parentGone = -not $byId.ContainsKey([int]$p.ParentProcessId) -or
                  $byId[[int]$p.ParentProcessId].CreationDate -gt $p.CreationDate
    if ($parentGone) { $found += @(Select-ProcessTree $Table ([int]$p.ProcessId) $Since) }
  }
  return $found
}
function Stop-Listed($Procs, [string[]] $Names = @()) {
  foreach ($p in @($Procs)) {
    if (-not $p) { continue }
    $id = [int]$p.ProcessId
    if ($id -eq $PID) { continue }
    $n = [IO.Path]::GetFileNameWithoutExtension([string]$p.Name)
    if ($n -like 'sqlservr') { continue }
    if ($Names.Count -gt 0 -and -not @($Names | Where-Object { $n -like $_ })) { continue }
    $live = Get-Process -Id $id -ErrorAction SilentlyContinue
    if (-not $live) { continue }
    $started = try { $live.StartTime } catch { $null }
    if ($started -and [Math]::Abs(($started - $p.CreationDate).TotalSeconds) -gt 2) { continue }
    Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
  }
}
function Stop-ByNameSince([string[]] $Names, [datetime] $Since) {
  Get-Process -Name $Names -ErrorAction SilentlyContinue |
    Where-Object { $_.Id -ne $PID -and $(try { $_.StartTime -ge $Since } catch { $false }) } |
    Stop-Process -Force -ErrorAction SilentlyContinue
}
# The time limit for work that runs alone (see (b) above), from a thread job: the old rule,
# by name and start time, if Windows will not list processes at all.
# $ExtraNames joins the second stop on the listed path only (never the by-name fallback), and
# only for this runner's own tree (never an orphan): a project run through the repo's script
# adds 'pwsh', the script's own process, a child of this runner started since the project
# began. A pwsh that has merely lost its parent could be another run's relay.
function Stop-StalledAlone([int] $RootPid, [datetime] $Since, [int] $GraceSec, [string[]] $ExtraNames = @()) {
  $phase1 = @('testhost*', 'vstest.console')
  $phase2 = @('dotnet', 'testhost*', 'vstest.console')
  $t = Get-ProcessTable
  if ($t.Count -eq 0) {
    Stop-ByNameSince $phase1 $Since
    Start-Sleep -Seconds $GraceSec
    Stop-ByNameSince $phase2 $Since
    return
  }
  $snap = @(Select-ProcessTree $t $RootPid $Since)
  Stop-Listed (@($snap) + @(Select-Orphans $t $Since) + @(Select-UnderLeftovers $t $Since)) $phase1
  Start-Sleep -Seconds $GraceSec
  $t = Get-ProcessTable
  $tree = @(Select-ProcessTree $t $RootPid $Since) + $snap
  Stop-Listed ($tree + @(Select-Orphans $t $Since) + @(Select-UnderLeftovers $t $Since)) $phase2
  if (@($ExtraNames).Count -gt 0) { Stop-Listed $tree @($ExtraNames) }
}
'@
. ([scriptblock]::Create($TreeFunctions))
# A lane's whole project: its tree now, what its tree was when it stalled, whatever those
# recorded processes have started since (if they are still the same processes), and its
# root. All but the root go through Stop-Listed, so sqlservr is never among them; the root
# alone is stopped through the handle this runner holds (Process.Kill, not its tree form,
# which would take sqlservr too), never by id, so a reused id cannot point it elsewhere.
#
# Two passes, each from a fresh listing, so a process started while the first pass ran (a
# test host respawned as its predecessor died) is caught by the second. If Windows will not
# list processes at all, the root's whole tree goes by .NET's own tree kill instead: that
# could reach sqlservr, but a lane left running is the worse outcome.
function Stop-LaneTree($Slot) {
  $listed = $false
  foreach ($pass in 1, 2) {
    $table = Get-ProcessTable
    if ($table.Count -eq 0) { continue }
    $listed = $true
    $list   = @(Select-ProcessTree $table $Slot.Proc.Id $Slot.Started) + @($Slot.Snap)
    foreach ($e in @($Slot.Snap)) {
      $same = @($table | Where-Object { [int]$_.ProcessId -eq [int]$e.ProcessId -and $_.CreationDate -eq $e.CreationDate })
      if ($same.Count -gt 0) { $list += @(Select-ProcessTree $table ([int]$e.ProcessId) $Slot.Started) }
    }
    Stop-Listed $list
  }
  try {
    if (-not $Slot.Proc.HasExited) {
      if ($listed) { $Slot.Proc.Kill() } else { $Slot.Proc.Kill($true) }
    }
  } catch { }
}

# --- 0. the run happens as SYSTEM (see WHICH ACCOUNT RUNS THE TESTS, above) ----------
# Over SSH this script relays: it hands the run to a one-off SYSTEM scheduled task running
# this same script, streams that run's console to its own stdout (the SSH channel), and exits
# with that run's exit code. The SYSTEM run is the one that holds the lock, writes the
# heartbeat and done.json, so the orchestrator's contract (sentinel, summary, heartbeat,
# per-project limit) is unchanged. If this relay is cut off — the orchestrator kills a
# lingering ssh, or the connection drops — the SYSTEM run carries on to its done.json, as the
# old in-session run did; its task is cleared by the next relay.
if (-not [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
  if (-not $RunId) { $RunId = 'manual-' + (Get-Date -Format 'yyyyMMddHHmmss') + "-$PID" }
  $taskName = 'win-test-run-' + ($RunId -replace '[^A-Za-z0-9.-]', '-')
  # Not a *.log: the orchestrator's progress line reads the newest *.log in this dir, which
  # should stay the project being tested, not this whole-run console.
  $console  = Join-Path $results 'runner.console'
  $doneFile = Join-Path $results 'done.json'
  $relayRc  = 1
  $pipe     = $null
  $started  = $false

  # done.json from THIS run (matched by run id), or $null.
  function Read-OwnSentinel {
    if (-not (Test-Path $doneFile)) { return $null }
    try { $d = Get-Content $doneFile -Raw | ConvertFrom-Json } catch { return $null }
    if ($d.runId -eq $RunId) { return $d } else { return $null }
  }

  # Copy whatever the SYSTEM run has added to its console since the last call. The file is
  # read shared (the run is still writing it) and decoded with one stateful decoder, so a
  # UTF-8 character split across two reads still comes out whole.
  $script:consolePos = 0L
  $script:decoder    = [Text.Encoding]::UTF8.GetDecoder()
  function Send-ConsoleTail {
    if (-not (Test-Path $console)) { return }
    $fs = [IO.File]::Open($console, 'Open', 'Read', 'ReadWrite, Delete')
    try {
      if ($fs.Length -le $script:consolePos) { return }
      $null = $fs.Seek($script:consolePos, 'Begin')
      $buf = [byte[]]::new(65536)
      while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
        $chars = [char[]]::new($script:decoder.GetCharCount($buf, 0, $n))
        $c = $script:decoder.GetChars($buf, 0, $n, $chars, 0)
        [Console]::Out.Write([string]::new($chars, 0, $c))
        $script:consolePos += $n
      }
      [Console]::Out.Flush()
    } finally { $fs.Dispose() }
  }

  try {
    # Tasks a cut-off relay left behind: ones that have run and are no longer running. A
    # running one is a live run (perhaps queued on the box lock); one that has never run may
    # be a concurrent relay's, registered a moment ago and about to be started.
    Get-ScheduledTask -TaskName 'win-test-run-*' -ErrorAction SilentlyContinue |
      Where-Object { $_.State -ne 'Running' -and $_.TaskName -ne $taskName -and
                     (Get-ScheduledTaskInfo -InputObject $_).LastRunTime -gt (Get-Date).AddYears(-1) } |
      ForEach-Object { Unregister-ScheduledTask -TaskName $_.TaskName -Confirm:$false -ErrorAction SilentlyContinue }

    # --- forwarded credentials (--env-file) ---------------------------------------------
    # A scheduled task starts with SYSTEM's environment, not this session's, so the values the
    # bootstrap set here have to be handed across — and, as everywhere on this path, never
    # through argv (the task's command line is readable) or the disk. They go over a named
    # pipe that only SYSTEM may open, with a random name, created before the task starts.
    $pipeName = ''
    $payload  = $null
    if ($EnvFileForwarded) {
      $keys = @(($env:WIN_TEST_FORWARDED_KEYS -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
      if ($keys.Count -eq 0) {
        throw "win-test-run: credentials were forwarded but WIN_TEST_FORWARDED_KEYS names none; the devbox's win-test.sh predates the tests running as SYSTEM, so update it"
      }
      $lines = @("#count=$($keys.Count)")
      foreach ($k in $keys) {
        if ($k -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "win-test-run: WIN_TEST_FORWARDED_KEYS holds a name that is not a variable name" }
        $v = [Environment]::GetEnvironmentVariable($k, 'Process')
        if ($null -eq $v) { throw "win-test-run: a variable WIN_TEST_FORWARDED_KEYS names is not set in this session" }
        $lines += "$k=$v"
      }
      $payload = [Text.Encoding]::UTF8.GetBytes($lines -join "`n")
      Remove-Variable lines, v -ErrorAction SilentlyContinue

      $pipeName = 'win-test-cred-' + [guid]::NewGuid().ToString('N')
      $system   = [Security.Principal.SecurityIdentifier]::new([Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
      $acl      = [IO.Pipes.PipeSecurity]::new()
      $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new($system, [IO.Pipes.PipeAccessRights]::ReadWrite, [Security.AccessControl.AccessControlType]::Allow))
      # FirstPipeInstance: fail rather than join a pipe someone else already created under
      # this name, so the payload can only go to a pipe with this ACL.
      $opts = [IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::FirstPipeInstance
      $pipe = [IO.Pipes.NamedPipeServerStreamAcl]::Create($pipeName, [IO.Pipes.PipeDirection]::Out, 1,
                [IO.Pipes.PipeTransmissionMode]::Byte, $opts, 0, 0, $acl,
                [IO.HandleInheritability]::None, [IO.Pipes.PipeAccessRights]0)
      $connecting = $pipe.WaitForConnectionAsync()
    }

    # --- the task ------------------------------------------------------------------------
    # The task runs a small wrapper that starts this script in a child pwsh with all output
    # sent to $console, then exits with that child's exit code. -EncodedCommand, so no path
    # or argument needs quoting for the task's command line.
    function ConvertTo-PsLiteral([string] $s) { "'" + ($s -replace "'", "''") + "'" }
    $pwshExe   = (Get-Process -Id $PID).Path
    $innerArgs = @('-RepoDir', (ConvertTo-PsLiteral $RepoDir), '-Suite', (ConvertTo-PsLiteral $Suite),
                   '-RunId', (ConvertTo-PsLiteral $RunId))
    if ($ProjectNames)      { $innerArgs += @('-ProjectNames', (ConvertTo-PsLiteral $ProjectNames)) }
    if ($ProjectTimeoutSec) { $innerArgs += @('-ProjectTimeoutSec', [string]$ProjectTimeoutSec) }
    if ($EnvFileForwarded)  { $innerArgs += @('-EnvFileForwarded', '-CredentialPipe', (ConvertTo-PsLiteral $pipeName)) }
    $wrapper = ("& {0} -NoProfile -NonInteractive -ExecutionPolicy Bypass -File {1} {2} *> {3}`nexit `$LASTEXITCODE" -f `
                (ConvertTo-PsLiteral $pwshExe), (ConvertTo-PsLiteral $PSCommandPath), ($innerArgs -join ' '),
                (ConvertTo-PsLiteral $console))
    $action = New-ScheduledTaskAction -Execute $pwshExe -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' +
                [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapper)))
    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    # Priority 4: a task defaults to 7, below normal, which would slow the run and its I/O
    # against the in-session run it replaces. Three hours bounds a run whose relay is gone.
    $settings  = New-ScheduledTaskSettingsSet -Priority 4 -ExecutionTimeLimit (New-TimeSpan -Hours 3) `
                   -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
    Remove-Item $console -Force -ErrorAction SilentlyContinue
    Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
    Write-Host "win-test-run: running as SYSTEM (scheduled task $taskName) — the SSH session cannot use the user's key store"
    $t0 = Get-Date
    Start-ScheduledTask -TaskName $taskName

    # --- wait, streaming its console ------------------------------------------------------
    while ($true) {
      Send-ConsoleTail
      if ($pipe -and $connecting.IsCompleted -and $null -ne $payload) {
        if ($connecting.IsFaulted) { throw "win-test-run: the credential pipe failed before the SYSTEM run connected" }
        $pipe.Write($payload, 0, $payload.Length)
        $pipe.Flush()
        $pipe.WaitForPipeDrain()
        $pipe.Dispose(); $pipe = $null
        [Array]::Clear($payload, 0, $payload.Length); $payload = $null
      }
      # A task that has gone (another relay's clean-up, or by hand) is a task that ended.
      $task  = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
      $state = if ($task) { $task.State } else { 'Gone' }
      if (-not $task -and -not $started) { throw "win-test-run: the SYSTEM task $taskName disappeared before it started" }
      if (-not $started) {
        $started = ($state -eq 'Running') -or (Test-Path $console) -or
                   ((Get-ScheduledTaskInfo -TaskName $taskName).LastRunTime -ge $t0.AddSeconds(-2))
        if (-not $started -and ((Get-Date) - $t0).TotalSeconds -gt 120) {
          throw "win-test-run: the SYSTEM task $taskName did not start within 120 s (state: $state)"
        }
      }
      if ($started -and $state -ne 'Running') { break }
      Start-Sleep -Seconds 2
    }
    Send-ConsoleTail

    $own = Read-OwnSentinel
    if ($own) { $relayRc = [int]$own.rc }
    else {
      $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction SilentlyContinue
      $taskResult = if ($info) { '0x{0:X}' -f $info.LastTaskResult } else { 'unknown' }
      throw "the SYSTEM run ended without writing its completion sentinel (task result $taskResult)"
    }
  }
  catch {
    $msg = "win-test-run: " + ("$_" -replace '^win-test-run: ', '')
    Write-Host $msg
    # The SYSTEM run writes done.json on every path it reaches. If it never started, or ended
    # without one, leave one here, so the orchestrator reports this error rather than a bare
    # "no completion sentinel". Never while it is still running: it will write its own, and
    # this one would read as the run finishing.
    $alive = $started -and ((Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue).State -eq 'Running')
    if (-not $alive -and -not (Read-OwnSentinel)) {
      try {
        @{ runId = $RunId; rc = 1; error = $msg; summary = $null; finishedAt = (Get-Date -Format o) } |
          ConvertTo-Json -Compress | Set-Content -Path $doneFile
      } catch { Write-Host "win-test-run: couldn't write done.json ($_)" }
    }
    $relayRc = 1
  }
  finally {
    if ($pipe) { $pipe.Dispose() }
    if ($null -ne $payload) { [Array]::Clear($payload, 0, $payload.Length) }
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t -and $t.State -ne 'Running') { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }
  }
  exit $relayRc
}

# --- from here on: the SYSTEM run ----------------------------------------------------------
# SYSTEM's profile lives under System32, which Windows redirects to SysWOW64 for 32-bit
# processes — and the Build Tools MSBuild vswhere finds is 32-bit. A NuGet global packages
# folder in that profile would be two different folders depending on which tool asked. Keep
# it in the appliance's own state dir instead: one place, and it survives GC and --clean.
if (-not $env:NUGET_PACKAGES) { $env:NUGET_PACKAGES = Join-Path $StateDir 'nuget\packages' }

$lock = $null
try {
  # --- forwarded credentials, from the relay (see 0 above) --------------------------------
  # Read before anything else, so the relay is never left holding them for long, and inside
  # this try so a failure still leaves done.json. Errors name no key and no value.
  if ($CredentialPipe) {
    $client = [IO.Pipes.NamedPipeClientStream]::new('.', $CredentialPipe, [IO.Pipes.PipeDirection]::In)
    try {
      $client.Connect(60000)
      $ms = [IO.MemoryStream]::new()
      $client.CopyTo($ms)
    } finally { $client.Dispose() }
    $expected = -1; $applied = 0
    foreach ($l in [Text.Encoding]::UTF8.GetString($ms.ToArray()).Split([char]10)) {
      if ($l -match '^#count=([0-9]+)$') { $expected = [int]$Matches[1]; continue }
      $i = $l.IndexOf('=')
      if ($i -lt 1) { continue }
      $k = $l.Substring(0, $i)
      if ($k -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }
      Set-Item -Path ('Env:' + $k) -Value $l.Substring($i + 1)
      $applied++
    }
    $ms.Dispose()
    if ($expected -lt 0 -or $applied -ne $expected) {
      throw "win-test-run: credential handoff incomplete - expected $expected variable(s), applied $applied"
    }
    Remove-Variable ms, l, i, k -ErrorAction SilentlyContinue
    Write-Host "win-test-run: received $applied forwarded variable(s) from the relay"
  }

  # --- 1. box-wide lock (serialize concurrent runs) --------------------------------
  # A single-holder lock via an exclusively-created file handle; wait up to 30 min for a
  # peer run to finish. Touch-Heartbeat while waiting so the idle-monitor never deallocates
  # a box that has a run queued behind the lock. Inside the try so even a lock timeout
  # leaves a done.json for the orchestrator.
  $deadline = (Get-Date).AddMinutes(30)
  while ($true) {
    try { $lock = [System.IO.File]::Open($LockFile, 'CreateNew', 'Write', 'None'); break }
    catch [System.IO.IOException] {
      if ((Get-Date) -gt $deadline) { throw "win-test-run: timed out waiting for the box lock (another run held it >30 min)" }
      Touch-Heartbeat
      Write-Host "win-test-run: another run holds the box lock; waiting…"
      Start-Sleep -Seconds 10
    }
  }
  Touch-Heartbeat

  # --- 2. LocalDB up -------------------------------------------------------------
  Write-Host "win-test-run: ensuring MSSQLLocalDB is started…"
  & SqlLocalDB start MSSQLLocalDB | Out-Null

  # QryptoOmni.Tests.Integration (PR #214) defaults to the shared Docker SQL Server on
  # 127.0.0.1:1433 and — by design — does NOT fall back to LocalDB when that engine is
  # absent. This appliance only stands up LocalDB (above), so point QO's suite at the
  # built-in Windows-auth opt-in it ships for exactly this case. Scoped to the QO repo:
  # these QO_TEST_DB_* vars are unread by the runegate / kash-cards suites that share
  # this runner, but the guard keeps it self-documenting. To instead test the same
  # engine CI uses, stand up runegate2-db-sqlserver-1 on :1433 and unset these.
  if (Test-Path (Join-Path $RepoDir 'QryptoOmni.Tests.Integration')) {
    Write-Host "win-test-run: QryptoOmni repo — routing integration suite to LocalDB (QO_TEST_DB_INTEGRATED_SECURITY)."
    $env:QO_TEST_DB_INTEGRATED_SECURITY = '1'
    $env:QO_TEST_DB_SERVER = '(localdb)\MSSQLLocalDB'
  }

  # A synced repo may declare the env its tests need in scripts/win-test.env — simple
  # KEY=VALUE lines; blank lines and # comments ignored. Each key is set for this process
  # only when the environment doesn't already provide it, so an operator-set value always
  # wins. The runner stays agnostic to which repo it tests: it names no repos and no
  # variables, and only honors what the repo declares, versioned alongside its tests.
  $repoEnvFile = Join-Path $RepoDir 'scripts\win-test.env'
  if (Test-Path $repoEnvFile) {
    Write-Host "win-test-run: applying repo-declared test env from $repoEnvFile"
    foreach ($line in Get-Content $repoEnvFile) {
      $line = $line.Trim()
      if (-not $line -or $line.StartsWith('#')) { continue }
      $k, $v = $line -split '=', 2
      $k = $k.Trim()
      if ($null -eq $v -or -not $k) { Write-Host "win-test-run:   skipping malformed line: $line"; continue }
      if (-not (Test-Path "Env:$k")) { Set-Item -Path "Env:$k" -Value $v.Trim() }
    }
  }

  # --- 3. run the suite ----------------------------------------------------------
  # Two build systems live behind the one `dotnet test` verdict, and the project's SHAPE
  # — not its filename — decides which one a project gets:
  #
  #   classic   packages.config, .NET Framework 4.x, no Sdk attribute on <Project>. The
  #             recipe is the repos' own (runegate audit/TEST_STRATEGY.md + CLAUDE.md):
  #             nuget restore -> msbuild build (VS BuildTools, via vswhere) -> dotnet test
  #             --no-build. NOT a bare `dotnet test` (that assumes PackageReference restore
  #             and fails on packages.config). Verified/tuned on the first Slice-1 run.
  #   sdk-style <Project Sdk="...">. PackageReference, restores and builds itself under
  #             `dotnet test`, using the MSBuild bundled with the SDK that the project
  #             pins. It must NOT go through the VS BuildTools MSBuild: that copy lags the
  #             SDK (Build Tools 17.14 vs the 18.0 that SDK 10.0.400 demands), so SDK
  #             resolution fails before a single test runs.
  #
  # Routing used to follow the filename — *.Tests.<Suite>.csproj meant classic, and only
  # the 'modern' glob's *.Tests.csproj went to a self-building `dotnet test`. That broke
  # the day a repo kept the classic names but migrated the projects: qrypto-omni's
  # QryptoOmni.Tests.{Unit,Integration,...}.csproj are SDK-style net10, matched the
  # classic glob, were fed to MSBuild 17, and every one failed SDK resolution with no test
  # run. The name predicts nothing; the file's own <Project> element is the truth. Any
  # repo that migrates off .NET Framework hits the same thing, and the E2E runner builds
  # these same projects on this box — so the shape check is the durable fix, not a newer
  # Build Tools.

  # Select test projects by naming convention (*.Tests.<Suite>.csproj); 'all' runs every
  # *.Tests.*.csproj EXCEPT E2E (live staging + real secrets — the scheduled GH Action's
  # job, not this appliance's — spec §X2) and the two SUPPORT LIBRARIES the suites borrow
  # from: Fixtures (shared test data/helpers) and Support. Neither is a runnable suite —
  # they carry no test adapter, so each executes zero tests and would trip the §X5
  # zero-tests-fails-loud rule, failing an otherwise green run on a library that is doing
  # exactly what it was written to do. Excluding them here (rather than special-casing
  # their result below) keeps §X5 itself absolute: every project we DO run must execute
  # tests. Support joined this list after a green runegate classic run reported "2
  # project(s) failed" — one of them PGCrypto.Tests.Support, which has no tests by design.
  # 'modern' = the test projects that follow the <Project>.Tests.csproj convention
  # (PGCrypto.Admin.Api.Tests, PGCrypto.API.Audit.Tests, PGCrypto.Backend.Worker.Tests,
  # ...) and so match none of the *.Tests.<Suite>.csproj suite globs. The glob only
  # decides WHICH projects are in the suite; how each is built is decided per file below.
  # 'projects' reaches both shapes (Foo.Tests.csproj and Foo.Tests.Unit.csproj) and is then
  # narrowed to exactly the names asked for, below.
  $pattern = switch ($Suite) {
    'all'      { '*.Tests.*.csproj' }
    'modern'   { '*.Tests.csproj' }
    'projects' { '*.Tests*.csproj' }
    default    { "*.Tests.$Suite.csproj" }
  }
  if ($Suite -eq 'projects' -and -not $ProjectNames.Trim()) { throw "win-test-run: -Suite projects needs -ProjectNames <name>[,<name>...]" }
  if ($Suite -ne 'projects' -and $ProjectNames.Trim())      { throw "win-test-run: -ProjectNames is only valid with -Suite projects" }
  # The exclusion accepts either naming order: the classic suffix form
  # (Foo.Tests.E2E.csproj) and the SDK-style form the 'modern' glob reaches
  # (Foo.E2E.Tests.csproj). Matching only the classic order would let an E2E project
  # through on 'modern' — exactly the suite that must never run on this appliance.
  $projects = @(Get-ChildItem -Path $RepoDir -Recurse -Filter $pattern -ErrorAction SilentlyContinue |
              Where-Object { $_.FullName -notmatch '\\(bin|obj)\\' -and
                             $_.Name -notmatch '\.(Tests\.(E2E|Fixtures|Support)|(E2E|Fixtures|Support)\.Tests)\.' })
  if (-not $projects) { throw "win-test-run: no test projects matched '$pattern' under $RepoDir" }

  # --- -Suite projects: exactly the named projects -----------------------------------
  # For iterating on one area without paying for a whole suite. Names match the .csproj
  # base name, case-insensitively. One that matches nothing fails the run and lists what
  # does exist, rather than quietly running less than was asked for.
  if ($Suite -eq 'projects') {
    $byName = @{}
    foreach ($p in $projects) { $byName[[IO.Path]::GetFileNameWithoutExtension($p.Name).ToLowerInvariant()] = $p }
    $wanted  = @($ProjectNames -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $missing = @($wanted | Where-Object { -not $byName.ContainsKey($_.ToLowerInvariant()) })
    if ($missing.Count -gt 0) {
      $known = ($projects | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) } | Sort-Object) -join ', '
      throw ("win-test-run: no test project named {0}. Test projects in this repo: {1}" -f ($missing -join ', '), $known)
    }
    $projects = @($wanted | ForEach-Object { $byName[$_.ToLowerInvariant()] })
  }

  # --- projects that need forwarded credentials --------------------------------------
  # A repo can name projects that verify nothing unless --env-file forwarded credentials
  # (WIN_TEST_SKIP_WITHOUT_ENV_FILE in its scripts/win-test.env) — a smoke suite against a
  # live environment that otherwise passes in a fraction of a second having checked
  # nothing. Leave those out of the broad suites unless credentials came along, and say so
  # in the log and the summary. Asking for one by name — its own suite, or -Suite
  # projects — still runs it.
  $notRun = @()
  if (-not $EnvFileForwarded -and $Suite -in @('all', 'modern') -and $env:WIN_TEST_SKIP_WITHOUT_ENV_FILE) {
    $needsEnv = @($env:WIN_TEST_SKIP_WITHOUT_ENV_FILE -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $notRun   = @($projects | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) } |
                  Where-Object { $needsEnv -contains $_ })
    if ($notRun.Count -gt 0) {
      Write-Host ("win-test-run: not running {0} — the repo marks it as needing credentials (WIN_TEST_SKIP_WITHOUT_ENV_FILE) and none were forwarded with --env-file" -f ($notRun -join ', '))
      $projects = @($projects | Where-Object { $notRun -notcontains [IO.Path]::GetFileNameWithoutExtension($_.Name) })
    }
  }
  if (-not $projects) { throw "win-test-run: every project '$pattern' selected needs credentials, and none were forwarded with --env-file" }

  # --- projects the repo runs through a script of its own (see PROJECT SCRIPTS above) -----
  # WIN_TEST_PROJECT_SCRIPT=<project>=<repo-relative .ps1>[,<project>=<path>...]. Every entry
  # must be well formed and name a .ps1 inside the repo that exists: a setting that cannot be
  # honoured fails the run rather than quietly testing the project some other way. An entry
  # for a project this run did not select is said aloud and otherwise ignored.
  $projectScripts = @{}
  if ($env:WIN_TEST_PROJECT_SCRIPT) {
    $repoRootPs = [IO.Path]::GetFullPath($RepoDir).TrimEnd('\') + '\'
    foreach ($entry in @($env:WIN_TEST_PROJECT_SCRIPT -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
      $pn, $ps = $entry -split '=', 2
      $pn = "$pn".Trim(); $ps = "$ps".Trim()
      if (-not $pn -or -not $ps) { throw "win-test-run: WIN_TEST_PROJECT_SCRIPT entry '$entry' is not <project>=<script path>" }
      $full = [IO.Path]::GetFullPath((Join-Path $RepoDir $ps))
      if (-not $full.StartsWith($repoRootPs, [StringComparison]::OrdinalIgnoreCase)) { throw "win-test-run: WIN_TEST_PROJECT_SCRIPT script '$ps' resolves outside the repo" }
      if ([IO.Path]::GetExtension($full) -ne '.ps1') { throw "win-test-run: WIN_TEST_PROJECT_SCRIPT script '$ps' is not a .ps1" }
      if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "win-test-run: WIN_TEST_PROJECT_SCRIPT script '$ps' not found under $RepoDir" }
      $key = $pn.ToLowerInvariant()
      if ($projectScripts.ContainsKey($key)) { throw "win-test-run: WIN_TEST_PROJECT_SCRIPT names $pn more than once" }
      $projectScripts[$key] = $full
    }
    $selectedNames = @($projects | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name).ToLowerInvariant() })
    foreach ($k in $projectScripts.Keys) {
      $rel = $projectScripts[$k].Substring($repoRootPs.Length)
      if ($selectedNames -contains $k) { Write-Host "win-test-run: $k runs through the repo's script $rel (WIN_TEST_PROJECT_SCRIPT), not dotnet test" }
      else { Write-Host "win-test-run: WIN_TEST_PROJECT_SCRIPT names $k, which this run did not select; ignored" }
    }
  }
  function Get-ProjectScript([string] $Name) {
    $k = $Name.ToLowerInvariant()
    if ($projectScripts.ContainsKey($k)) { return $projectScripts[$k] } else { return $null }
  }

  # --- the per-project time limit ----------------------------------------------------
  # A test host that stops making progress — deadlocked, or crashed and left waiting — used
  # to hold the whole run until the orchestrator's suite timeout, and every project after
  # it went unrun. Each project now gets its own limit. The operator's value (passed in as
  # -ProjectTimeoutSec) wins, then the repo's scripts/win-test.env, then 600 s: several
  # times the slowest healthy project, so reaching it means stuck, not slow.
  if ($ProjectTimeoutSec -le 0) {
    $ProjectTimeoutSec = 600
    if ($env:WIN_TEST_PROJECT_TIMEOUT) {
      $parsed = 0
      if ([int]::TryParse($env:WIN_TEST_PROJECT_TIMEOUT, [ref]$parsed) -and $parsed -gt 0) { $ProjectTimeoutSec = $parsed }
      else { Write-Host "win-test-run: ignoring WIN_TEST_PROJECT_TIMEOUT='$($env:WIN_TEST_PROJECT_TIMEOUT)' (not a positive whole number of seconds)" }
    }
  }
  if (-not (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)) {
    throw "win-test-run: Start-ThreadJob is unavailable (it ships with PowerShell 7), so the per-project time limit cannot be enforced"
  }
  Write-Host "win-test-run: per-project time limit ${ProjectTimeoutSec}s"

  # --- lanes: how many projects may run at once (see LANES above) ----------------------
  # The repo's opt-in, from its scripts/win-test.env. Anything but a whole number >= 1 is
  # ignored, aloud, and the run goes one project at a time: the safe default, never a
  # reason to fail. More lanes than processors only adds contention, so it is capped there.
  $lanes = 1
  if ($env:WIN_TEST_LANES) {
    $parsedLanes = 0
    if ([int]::TryParse($env:WIN_TEST_LANES, [ref]$parsedLanes) -and $parsedLanes -ge 1) {
      $cores = [Math]::Max(1, [Environment]::ProcessorCount)
      $lanes = [Math]::Min($parsedLanes, $cores)
      if ($lanes -lt $parsedLanes) { Write-Host "win-test-run: WIN_TEST_LANES=$parsedLanes capped at $lanes, the box's processor count" }
    }
    else { Write-Host "win-test-run: ignoring WIN_TEST_LANES='$($env:WIN_TEST_LANES)' (not a whole number of 1 or more); running one project at a time" }
  }
  $lanes = [Math]::Min($lanes, @($projects).Count)
  if ($lanes -gt 1) { Write-Host "win-test-run: up to $lanes projects at a time (WIN_TEST_LANES)" }

  # Shape check. SDK-style is any of the three spellings MSBuild accepts: an Sdk attribute
  # on the root <Project>, an <Import Sdk="..."/>, or a <Sdk Name="..."/> child. A file
  # that is none of those is classic. Regex rather than [xml]: a csproj that will not
  # parse should fail in the build with MSBuild's own diagnostic, not here with ours.
  function Test-SdkStyleProject([string] $Path) {
    $text = Get-Content -Path $Path -Raw
    return ($text -match '<Project\b[^>]*\sSdk\s*=' -or
            $text -match '<Import\b[^>]*\sSdk\s*='  -or
            $text -match '<Sdk\b[^>]*\sName\s*=')
  }
  # The VS Build Tools MSBuild (Full framework) — the one packages.config / web-application
  # projects need. Used by the classic prebuild (3a) and the repo-declared prebuild (3b).
  function Get-BuildToolsMSBuild {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    $found = & $vswhere -latest -products '*' -requires Microsoft.Component.MSBuild `
                        -find 'MSBuild\**\Bin\MSBuild.exe' | Select-Object -First 1
    if (-not $found) { throw "win-test-run: MSBuild not found via vswhere" }
    return $found
  }

  $classic  = @($projects | Where-Object { -not (Test-SdkStyleProject $_.FullName) })
  $sdkStyle = @($projects | Where-Object {      Test-SdkStyleProject $_.FullName  })
  Write-Host ("win-test-run: {0} project(s) selected by '{1}': {2} classic (msbuild), {3} sdk-style (dotnet test)" -f `
              @($projects).Count, $pattern, $classic.Count, $sdkStyle.Count)
  foreach ($p in $sdkStyle) { Write-Host "win-test-run:   sdk-style: $($p.Name)" }

  # --- 3a. prebuild the CLASSIC projects' solutions ------------------------------------
  # Only when there is something classic to build, and only the solutions that actually
  # contain a selected classic project. Building a solution because it sits at the repo
  # root is what fed qrypto-omni's SDK-style solution to MSBuild 17; a solution that holds
  # none of the classic projects we are about to test has no business in this pass.
  #
  # Which solutions to consider: a dedicated *.Tests.sln (kash-cards has one) is
  # self-contained, so it wins outright. Otherwise EVERY root *.sln is a candidate, not
  # just the first: a repo can carry more than one root solution (runegate post-admin-v2
  # has both Runegate.sln and the net8 PGCrypto.Admin.Api.sln). Building only the
  # alphabetically-first one left the other solution's test DLLs unbuilt, so `dotnet test
  # --no-build` reported them as "test source file not found" — a spurious failure that
  # looked like a suite verdict. Membership is read from the .sln's own Project() lines.
  if ($classic.Count -gt 0) {
    $slns = Get-ChildItem $RepoDir -Filter *.Tests.sln -ErrorAction SilentlyContinue
    if (-not $slns) { $slns = Get-ChildItem $RepoDir -Filter *.sln -ErrorAction SilentlyContinue }
    if (-not $slns) { throw "win-test-run: classic test projects selected but no .sln found under $RepoDir" }

    function Get-SolutionProjectPaths([System.IO.FileInfo] $Sln) {
      $dir = $Sln.DirectoryName
      Get-Content -Path $Sln.FullName | ForEach-Object {
        if ($_ -match '^\s*Project\("\{[^}]+\}"\)\s*=\s*"[^"]*",\s*"([^"]+)"') {
          $rel = $Matches[1] -replace '/', '\'
          [IO.Path]::GetFullPath((Join-Path $dir $rel))
        }
      }
    }
    $classicPaths = @($classic | ForEach-Object { $_.FullName })
    $buildSlns = @()
    $covered   = @{}
    foreach ($sln in $slns) {
      $members = @(Get-SolutionProjectPaths $sln)
      $hit = @($classicPaths | Where-Object { $members -contains $_ })
      if ($hit.Count -gt 0) {
        $buildSlns += $sln
        foreach ($h in $hit) { $covered[$h] = $true }
      }
    }
    # A classic project that the membership scan places in no candidate solution: say so,
    # then fall back to building EVERY candidate (the pre-shape-routing behaviour) rather
    # than guess. Either the project really is unreferenced — in which case `dotnet test
    # --no-build` will report "test source file not found" below, as it always did — or
    # the .sln path spelling defeated the scan, in which case the full build still covers
    # it. A throw here would turn a working classic run red on a path quirk.
    $orphans = @($classicPaths | Where-Object { -not $covered.ContainsKey($_) })
    if ($orphans.Count -gt 0) {
      Write-Host ("win-test-run: WARNING classic project(s) found in none of {0}: {1} — building every candidate solution" -f `
                  (($slns | ForEach-Object { $_.Name }) -join ', '), ($orphans -join ', '))
      $buildSlns = @($slns)
    }
    Write-Host ("win-test-run: solutions to prebuild: " + (($buildSlns | ForEach-Object { $_.Name }) -join ', '))

    $msbuild = Get-BuildToolsMSBuild

    foreach ($sln in $buildSlns) {
      Write-Host "win-test-run: nuget restore $($sln.Name)"
      & nuget restore $sln.FullName -NonInteractive
      if ($LASTEXITCODE -ne 0) { throw "win-test-run: nuget restore failed for $($sln.Name) ($LASTEXITCODE)" }
      Touch-Heartbeat

      Write-Host "win-test-run: msbuild build $($sln.Name)"
      & $msbuild $sln.FullName /t:Build /p:Configuration=Debug /m /verbosity:minimal `
          *>&1 | Tee-Object -FilePath (Join-Path $results 'build.log') -Append
      if ($LASTEXITCODE -ne 0) { throw "win-test-run: msbuild build failed for $($sln.Name) ($LASTEXITCODE)" }
      Touch-Heartbeat
    }
  }
  else { Write-Host "win-test-run: no classic projects selected — skipping the nuget/msbuild pass" }

  # --- 3b. repo-declared solution prebuild (SDK-style .NET Framework tests) -------------
  # Shape routing sends an SDK-style test project to a self-building `dotnet test`. That is
  # wrong for one case: an SDK-style *.NET Framework* test project that ProjectReferences
  # classic packages.config tiers (kash-cards: net48 xunit projects over WebForms/WCF web
  # applications). Under `dotnet test`'s Core MSBuild those tiers never get their
  # packages.config restore, import the VS WebApplication targets from a path that doesn't
  # exist, and hit DotNetCompilerPlatform's CodeTaskFactory tasks, which Core MSBuild does not
  # support — so nothing builds and zero tests run. Only the repo knows its projects need this,
  # so it declares it in scripts/win-test.env:
  #   WIN_TEST_PREBUILD_SLN  solution(s), repo-relative, comma-separated: nuget restore + a
  #                          Build Tools MSBuild /restore build of each, after which EVERY
  #                          selected project runs `dotnet test --no-build`.
  #   WIN_TEST_SDK_PIN       optional .NET SDK version for a box-local global.json (written only
  #                          when the repo has none), so Build Tools MSBuild resolves an SDK it
  #                          supports — 17.14 cannot load SDK 10.0.400 (see 3 above).
  # Undeclared, nothing here runs and routing is exactly as above.
  $prebuilt = $false
  if ($env:WIN_TEST_PREBUILD_SLN) {
    if ($env:WIN_TEST_SDK_PIN) {
      if ($env:WIN_TEST_SDK_PIN -notmatch '^\d+\.\d+\.\d+$') { throw "win-test-run: WIN_TEST_SDK_PIN='$($env:WIN_TEST_SDK_PIN)' is not an SDK version (N.N.N)" }
      $globalJson = Join-Path $RepoDir 'global.json'
      if (Test-Path $globalJson) {
        Write-Host "win-test-run: repo has its own global.json — WIN_TEST_SDK_PIN ignored"
      } else {
        Set-Content -Path $globalJson -Value ('{ "sdk": { "version": "' + $env:WIN_TEST_SDK_PIN + '", "rollForward": "latestPatch" } }')
        Write-Host "win-test-run: pinned .NET SDK $($env:WIN_TEST_SDK_PIN) via box-local global.json (repo-declared)"
      }
    }
    $msbuild = Get-BuildToolsMSBuild
    $repoRoot = [IO.Path]::GetFullPath($RepoDir).TrimEnd('\') + '\'
    foreach ($s in @($env:WIN_TEST_PREBUILD_SLN -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
      $slnPath = [IO.Path]::GetFullPath((Join-Path $RepoDir $s))
      if (-not $slnPath.StartsWith($repoRoot, [StringComparison]::OrdinalIgnoreCase)) { throw "win-test-run: WIN_TEST_PREBUILD_SLN entry '$s' resolves outside the repo" }
      if (-not (Test-Path $slnPath -PathType Leaf)) { throw "win-test-run: WIN_TEST_PREBUILD_SLN entry '$s' not found under $RepoDir" }

      Write-Host "win-test-run: nuget restore $s (repo-declared prebuild)"
      & nuget restore $slnPath -NonInteractive
      if ($LASTEXITCODE -ne 0) { throw "win-test-run: nuget restore failed for $s ($LASTEXITCODE)" }
      Touch-Heartbeat

      # /restore covers the SDK-style projects' PackageReferences in the same build.
      Write-Host "win-test-run: msbuild /restore build $s (repo-declared prebuild)"
      & $msbuild $slnPath /restore /t:Build /p:Configuration=Debug /m /verbosity:minimal `
          *>&1 | Tee-Object -FilePath (Join-Path $results 'build.log') -Append
      if ($LASTEXITCODE -ne 0) { throw "win-test-run: msbuild build failed for $s ($LASTEXITCODE)" }
      Touch-Heartbeat
    }
    $prebuilt = $true
  }

  # Classic packages.config projects keep their VSTest adapter (e.g. xunit.runner.visualstudio)
  # in the repo-local packages dir, which dotnet test does not probe by default — without it
  # discovery finds ZERO tests and still exits 0. Hand vstest every restored adapter dir.
  # SDK-style projects resolve their adapter through PackageReference and get none of this.
  $adapterArgs = @()
  Get-ChildItem -Path (Join-Path $RepoDir 'packages') -Recurse -Filter '*testadapter.dll' -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty DirectoryName -Unique |
    ForEach-Object { $adapterArgs += @('--test-adapter-path', $_) }

  # --- tests that cannot run on this appliance, by construction --------------------
  # win-test.sh syncs the worktree with `rsync --exclude '.git/'` — deliberately, since
  # the history is large and no test needs it. But a repo can carry tests that shell out
  # to git against their own checkout (runegate's gitignore-anchor regression tests run
  # `git check-ignore`). On the box those do not fail because the code regressed; they
  # fail with "fatal: not a git repository" because the thing they inspect was never
  # shipped here. Counting that as a suite failure poisons an otherwise green run and
  # trains the reader to discount real red — so exclude them, LOUDLY: the filter is
  # printed below and the count rides in the machine-readable summary, so a skip is
  # always visible and never mistaken for a pass.
  #
  # This is the narrow case "the sync cannot carry what the test reads". It is NOT a
  # place to silence a test that genuinely fails on Windows — that is a real verdict and
  # must stay red. A repo extends the list from its own scripts/win-test.env
  # (WIN_TEST_EXCLUDE_CLASSES=Foo,Bar), versioned with its tests.
  $gitDependentClasses = @('Issue1943_GitignoreDataAnchorRegressionTests')
  if ($env:WIN_TEST_EXCLUDE_CLASSES) {
    $gitDependentClasses += ($env:WIN_TEST_EXCLUDE_CLASSES -split ',' |
                             ForEach-Object { $_.Trim() } | Where-Object { $_ })
  }
  $gitDependentClasses = @($gitDependentClasses | Select-Object -Unique)
  $filterArgs = @()
  $filterExpr = ''
  if ($gitDependentClasses.Count -gt 0) {
    # vstest filter grammar: FullyQualifiedName!~X&FullyQualifiedName!~Y (substring, ANDed
    # so every listed class is excluded). One --filter argument; repeating the flag would
    # keep only the last.
    $expr = ($gitDependentClasses | ForEach-Object { "FullyQualifiedName!~$_" }) -join '&'
    $filterExpr = $expr
    $filterArgs = @('--filter', $expr)
    Write-Host "win-test-run: excluding $($gitDependentClasses.Count) test class(es) by name (tests that need the .git dir the sync omits, plus any listed in WIN_TEST_EXCLUDE_CLASSES): $($gitDependentClasses -join ', ')"
  }

  # --- one project's result (both modes) ------------------------------------------------
  # Reads the project's TRX, applies the verdict rules and prints its WIN-TEST-PROJECT line.
  # $OutputText is the project's own console output from this run, read for a host crash.
  $failed = 0
  # $ScriptDir is set for a project run through the repo's script (PROJECT SCRIPTS above): its
  # results are every TRX in that folder, summed, and its own TOTAL line must agree with them.
  function Complete-Project([string] $Name, [int] $RcTest, [bool] $Stalled, [string] $OutputText, [string] $ScriptDir = '') {
    if ($Stalled) {
      $RcTest = 124
      Write-Host "win-test-run: $Name was still running at the ${ProjectTimeoutSec}s per-project limit, so its test processes were stopped. This is a stall, not a test verdict; the counts below are whatever finished first."
    }
    # A project that discovers/executes zero tests must FAIL the run (spec §X5: a run that
    # could not execute is a loud failure, never a silent pass) — vstest exits 0 for it.
    $executed = 0; $passed = 0; $failedTests = 0; $total = 0
    # @(...) around the if, not inside it: an if-expression unrolls a one-element array.
    $trxFiles = @(if ($ScriptDir) { Get-ChildItem -LiteralPath $ScriptDir -Filter '*.trx' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName } }
                  else { Join-Path $results "$Name.trx" | Where-Object { Test-Path $_ } })
    # A results file that will not parse (a test process stopped mid-write) adds nothing and
    # fails the project, rather than ending the whole run without a verdict.
    $unreadable = @()
    foreach ($trx in $trxFiles) {
      try {
        $counters     = ([xml](Get-Content -LiteralPath $trx -Raw)).TestRun.ResultSummary.Counters
        if (-not $counters) { throw 'no ResultSummary counters' }
        $executed    += [int]$counters.executed
        $passed      += [int]$counters.passed
        $failedTests += [int]$counters.failed
        $total       += [int]$counters.total
      } catch { $unreadable += (Split-Path $trx -Leaf) }
    }
    # 'total' counts what was DISCOVERED, 'executed' what actually ran, so the difference
    # is everything skipped — [Fact(Skip=...)] and anything the --filter above removed.
    $skipped = [Math]::Max(0, $total - $executed)
    # For a scripted project the exit code is the script's, and is not enough on its own: the
    # runner's own reading of the results must show a pass too, and the script's TOTAL line
    # must name the same counts, so a shard whose results file is missing cannot hide behind
    # an exit code of 0. Any of these turns the project's rc to 1 (it is not a pass).
    $scriptProblem = $null
    if ($ScriptDir -and -not $Stalled) {
      $totalLine = @(($OutputText -split "`r?`n") | Where-Object { $_ -match '^\s*TOTAL (\d+) passed, (\d+) failed, (\d+) skipped; (\d+) ran of (\d+) discovered' }) | Select-Object -Last 1
      if ($trxFiles.Count -eq 0) { $scriptProblem = "its script left no results file in $ScriptDir" }
      elseif ($unreadable.Count -gt 0) { $scriptProblem = "results file(s) that could not be read: $($unreadable -join ', ')" }
      elseif (-not $totalLine) { $scriptProblem = 'its script printed no TOTAL line' }
      else {
        $null = $totalLine -match '^\s*TOTAL (\d+) passed, (\d+) failed, (\d+) skipped; (\d+) ran of (\d+) discovered'
        $tPassed = [int]$Matches[1]; $tFailed = [int]$Matches[2]; $tRan = [int]$Matches[4]; $tDiscovered = [int]$Matches[5]
        if ($tPassed -ne $passed -or $tFailed -ne $failedTests) {
          $scriptProblem = "its TOTAL line ($tPassed passed, $tFailed failed) does not match its $($trxFiles.Count) results file(s) ($passed passed, $failedTests failed)"
        }
        elseif ($tFailed -gt 0 -or $tRan -lt $tDiscovered) { $scriptProblem = "its TOTAL line reports $tFailed failed, $tRan ran of $tDiscovered discovered" }
      }
      Write-Host ("win-test-run: $Name (script) — {0} results file(s): {1} passed, {2} failed, {3} executed of {4}" -f $trxFiles.Count, $passed, $failedTests, $executed, $total)
      if ($scriptProblem) {
        Write-Host "win-test-run: $Name — $scriptProblem. Counted as a failure."
        if ($RcTest -eq 0) { $RcTest = 1 }
      }
    }
    elseif (-not $ScriptDir -and $unreadable.Count -gt 0) {
      Write-Host "win-test-run: $Name — its results file could not be read. Counted as a failure."
      if ($RcTest -eq 0) { $RcTest = 1 }
    }
    $projOk  = $true
    if ($RcTest -ne 0) { $script:failed++; $projOk = $false }
    elseif ($executed -eq 0) { Write-Host "win-test-run: $Name executed ZERO tests — failing loud (spec X5)"; $script:failed++; $projOk = $false }
    elseif ($failedTests -gt 0) {
      # Not reachable from dotnet test (it exits non-zero on a failed test), but a script's
      # exit code is the script's word, and the results file is the runner's evidence.
      Write-Host "win-test-run: $Name exited 0 but its results show $failedTests failed test(s). Counted as a failure."
      $RcTest = 1; $script:failed++; $projOk = $false
    }
    # A test host that crashes mid-run (a background thread throwing, say) aborts the run:
    # every counter is green, only the exit code is red, and the tests the host never
    # reached are simply missing from the counts. Say so, so the reader looks at the crash
    # in the log instead of hunting a failing test, and doesn't take the pass count for the
    # whole project.
    if ($RcTest -ne 0 -and -not $Stalled -and $failedTests -eq 0 -and $passed -gt 0 -and
        ($OutputText -match 'Test host process crashed')) {
      Write-Host "win-test-run: $Name — no test failed, but its test host crashed and the run was aborted, so tests after the crash did not run (see $Name.log). Counted as a failure."
    }
    # One machine-readable line per project, so a reader never has to correlate a
    # Passed!/Failed! console line with the project that produced it.
    Write-Host ("WIN-TEST-PROJECT name={0} rc={1} passed={2} failed={3} skipped={4} total={5} stalled={6}" -f `
                $Name, $RcTest, $passed, $failedTests, $skipped, $total, [int]$Stalled)
    return [pscustomobject]@{
        Name = $Name; Ok = $projOk; Passed = $passed; Failed = $failedTests
        Skipped = $skipped; Total = $total; Stalled = $Stalled
    }
  }

  # The time-limit watchdog, for work that runs alone: a project on the one-at-a-time path,
  # or the build-first step. A thread job inside this process — not a child process, so it
  # holds none of the SSH session's handles — sleeps out the limit. If the work is still
  # running then, it records the stall and stops that work's processes (Stop-StalledAlone
  # above): test hosts first, which is what lets `dotnet test` itself return, then after a
  # grace period any dotnet process still left (a hung build or vstest).
  function Start-Watchdog([datetime] $Since, [string] $Marker, [string[]] $ExtraNames = @()) {
    # The names travel as one comma-joined string: an array in -ArgumentList is spread.
    Start-ThreadJob -ArgumentList $ProjectTimeoutSec, $Since, $Marker, $PID, $TreeFunctions, (@($ExtraNames) -join ',') -ScriptBlock {
      param($limitSec, $since, $marker, $runnerPid, $treeFunctions, $extraNamesText)
      $extraNames = @("$extraNamesText" -split ',' | Where-Object { $_ })
      . ([scriptblock]::Create($treeFunctions))
      Start-Sleep -Seconds $limitSec
      Set-Content -Path $marker -Value (Get-Date -Format o)
      Stop-StalledAlone -RootPid $runnerPid -Since $since -GraceSec 30 -ExtraNames @($extraNames)
    }
  }
  $pwshExe = (Get-Process -Id $PID).Path
  # How a project run through the repo's script is called (PROJECT SCRIPTS above): the
  # runner's own pwsh, the build the runner made, a results folder of its own, and the filter
  # the plain run would use. As arguments, never one command line, so nothing needs quoting.
  function Get-ProjectScriptArgs([string] $ScriptPath, [string] $Dir) {
    $a = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath,
           '-NoBuild', '-Configuration', 'Debug', '-ResultsDirectory', $Dir)
    if ($filterExpr) { $a += @('-Filter', $filterExpr) }
    return ,$a
  }
  # The folder starts empty, so nothing an earlier run left can be counted as this run's.
  function Reset-ScriptResults([string] $Dir) {
    Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $Dir) { throw "win-test-run: could not clear the earlier results in $Dir" }
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  }

  $projectStats = @()
  if ($lanes -le 1) {
  # --- one project at a time (the default) ----------------------------------------------
  foreach ($p in $projects) {
    $name = [IO.Path]::GetFileNameWithoutExtension($p.Name)
    # By shape (see 3 above), never by suite name. Classic projects were prebuilt by the
    # msbuild pass (--no-build keeps dotnet test off packages.config restore) and need
    # the repo-local adapter dirs. SDK-style projects restore and build themselves —
    # they are not all members of a root .sln either (PGCrypto.API.Audit.Tests is
    # deliberately sln-decoupled), so a solution build could not cover them anyway.
    $isSdk = $sdkStyle.FullName -contains $p.FullName
    $shape = if ($isSdk) { 'sdk-style' } else { 'classic' }
    $projScript = Get-ProjectScript $name
    if ($projScript) {
      # Run through the repo's script (PROJECT SCRIPTS above). It never builds, so a project
      # that would have built itself under dotnet test is built here first, inside the same
      # time limit. Its console goes to the project's log as dotnet test's would; its results
      # go to a folder of its own, which the verdict reads in full.
      Write-Host "win-test-run: $(Split-Path $projScript -Leaf) for $name ($shape)"
      $scriptDir = Join-Path $results "$name.shards"
      Reset-ScriptResults $scriptDir
      $stallMarker = Join-Path $results "$name.stalled"
      Remove-Item $stallMarker -Force -ErrorAction SilentlyContinue
      $projLog = Join-Path $results "$name.log"
      $watchdog = Start-Watchdog -Since (Get-Date) -Marker $stallMarker -ExtraNames @('pwsh')
      $projOut = $null
      $rcTest  = 0
      if ($isSdk -and -not $prebuilt) {
        & dotnet build $p.FullName --nologo *>&1 | Tee-Object -FilePath $projLog -Append | Tee-Object -Variable buildOut | Out-Null
        $rcTest = $LASTEXITCODE
        if ($rcTest -ne 0) { Write-Host "win-test-run: building $name failed (dotnet build exit $rcTest); its script was not run — see $name.log" }
      }
      if ($rcTest -eq 0 -and -not (Test-Path $stallMarker)) {
        $scriptArgs = Get-ProjectScriptArgs -ScriptPath $projScript -Dir $scriptDir
        & $pwshExe @scriptArgs *>&1 | Tee-Object -FilePath $projLog -Append | Tee-Object -Variable projOut
        $rcTest = if ($null -eq $LASTEXITCODE) { 1 } else { $LASTEXITCODE }
      }
      $stalled = Test-Path $stallMarker
      Stop-Job -Job $watchdog -ErrorAction SilentlyContinue
      Remove-Job -Job $watchdog -Force -ErrorAction SilentlyContinue
      $projectStats += Complete-Project -Name $name -RcTest $rcTest -Stalled $stalled -OutputText ($projOut | Out-String) -ScriptDir $scriptDir
      Touch-Heartbeat
      continue
    }
    Write-Host "win-test-run: dotnet test $name ($shape)"
    # Assigned in branches, not `= if (...) { $arr }`: an if-expression unrolls a one-element
    # array to a bare string, and splatting a string passes it character by character.
    if ($isSdk -and -not $prebuilt) { $buildArgs = @() } else { $buildArgs = @('--no-build', '--no-restore') }
    $projAdapter = if ($isSdk) { @() } else { $adapterArgs }
    # The results dir survives between runs (the sync excludes tmp/), so a TRX left by an
    # earlier run would be read as this one's if this project never wrote its own — which is
    # exactly what a stopped project does. Clear it first.
    $trx = Join-Path $results "$name.trx"
    Remove-Item $trx -Force -ErrorAction SilentlyContinue

    # The per-project watchdog (Start-Watchdog above). `dotnet test` is a direct child of this
    # runner and only one project runs at a time, so this project's processes are the ones
    # below the runner, or left without a parent, that started since the project began.
    $stallMarker = Join-Path $results "$name.stalled"
    Remove-Item $stallMarker -Force -ErrorAction SilentlyContinue
    $watchdog = Start-Watchdog -Since (Get-Date) -Marker $stallMarker
    $projOut = $null
    & dotnet test $p.FullName @buildArgs --nologo @projAdapter @filterArgs `
        --logger "trx;LogFileName=$name.trx" --results-directory $results `
        *>&1 | Tee-Object -FilePath (Join-Path $results "$name.log") -Append | Tee-Object -Variable projOut
    $rcTest  = $LASTEXITCODE
    $stalled = Test-Path $stallMarker
    Stop-Job -Job $watchdog -ErrorAction SilentlyContinue
    Remove-Job -Job $watchdog -Force -ErrorAction SilentlyContinue
    $projectStats += Complete-Project -Name $name -RcTest $rcTest -Stalled $stalled -OutputText ($projOut | Out-String)
    Touch-Heartbeat
  }
  }
  else {
  # --- several projects at a time (WIN_TEST_LANES, see LANES above) ----------------------
  # Build first, once. Projects that build themselves under `dotnet test` would each build
  # the shared projects they reference, and two builds writing the same obj\ and bin\ at
  # the same moment clash. So the SDK-style projects that would have built themselves go
  # into one throwaway solution and one `dotnet build`, which builds each shared project
  # once; every project is then tested --no-build. (Not the Build Tools MSBuild of 3a/3b:
  # it cannot load an SDK newer than itself.) Classic and repo-prebuilt projects are built
  # already. A failed or stalled build fails the run with no verdict: nothing was tested.
  # Two projects with one file name would share a log and a TRX while running side by side.
  $dupNames = @($projects | Group-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) } |
                Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
  if ($dupNames.Count -gt 0) {
    throw ("win-test-run: WIN_TEST_LANES needs every test project to have its own file name, and these do not: {0}" -f ($dupNames -join ', '))
  }
  $toBuild = @(if (-not $prebuilt) { $sdkStyle })
  if ($toBuild.Count -gt 0) {
    $buildDir = Join-Path $RepoDir 'tmp\win-test-build'
    $buildLog = Join-Path $results 'build.log'
    Remove-Item $buildDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
    & dotnet new sln --name win-test-lanes --output $buildDir *>&1 | Tee-Object -FilePath $buildLog -Append
    if ($LASTEXITCODE -ne 0) { throw "win-test-run: could not make the build-first solution (dotnet new sln exit $LASTEXITCODE)" }
    $lanesSln = Get-ChildItem -Path $buildDir -File |
                  Where-Object { $_.Name -in @('win-test-lanes.sln', 'win-test-lanes.slnx') } | Select-Object -First 1
    if (-not $lanesSln) { throw "win-test-run: dotnet new sln made no win-test-lanes solution in $buildDir" }
    & dotnet sln $lanesSln.FullName add --in-root @($toBuild | ForEach-Object { $_.FullName }) *>&1 |
      Tee-Object -FilePath $buildLog -Append
    if ($LASTEXITCODE -ne 0) { throw "win-test-run: could not add the projects to the build-first solution (dotnet sln add exit $LASTEXITCODE)" }
    Touch-Heartbeat

    # Proof that the tests will run what this build made. `dotnet test --no-build` evaluates
    # each project on its own, and a solution build can set properties (SolutionDir, a
    # platform) that put its output somewhere else; the sync keeps bin\ between runs, so a
    # DLL from an earlier run could sit where the test looks and be tested instead. So ask
    # each project where its output goes, as `dotnet test` will, delete it, and after the
    # build require it to exist again. (Deleting it costs only a copy from obj\.)
    # (-getProperty needs .NET SDK 8 or later. A project that names one framework in
    # <TargetFrameworks> is asked again for that framework, as `dotnet test` builds it; one
    # that names several is refused here, before any build: lanes test single-target
    # projects only, and without the setting such a project builds itself.)
    $outputs = @($toBuild | ForEach-Object -ThrottleLimit 4 -TimeoutSeconds 300 -Parallel {
      $proj = $_.FullName
      function Get-Props([string] $Project, [string[]] $Extra) {
        $o  = @(& dotnet msbuild $Project -nologo -getProperty:TargetPath -getProperty:TargetFramework -getProperty:TargetFrameworks @Extra)
        $rc = $LASTEXITCODE
        $text = (($o | ForEach-Object { "$_" }) -join "`n").Trim()
        $props = $null
        try { $props = ($text | ConvertFrom-Json -ErrorAction Stop).Properties } catch { }
        [pscustomobject]@{ Rc = $rc; Raw = $text
                           Path = $(if ($props) { [string]$props.TargetPath } else { '' })
                           # TargetFramework wins when set, as it does for the build.
                           Frameworks = $(if (-not $props -or ([string]$props.TargetFramework).Trim()) { '' } else {
                             (@(([string]$props.TargetFrameworks) -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) -join ';' }) }
      }
      $r = Get-Props $proj @()
      if ($r.Rc -eq 0 -and $r.Frameworks -and $r.Frameworks -notmatch ';') {
        $one = Get-Props $proj @("-p:TargetFramework=$($r.Frameworks)")
        $one.Frameworks = $r.Frameworks
        $r = $one
      }
      [pscustomobject]@{ Project = $_; Rc = $r.Rc; Raw = $r.Raw; Path = $r.Path; Frameworks = $r.Frameworks }
    })
    if ($outputs.Count -ne $toBuild.Count) {
      throw ("win-test-run: asking where each project builds to answered for {0} of {1} project(s) within 300 s; no project was tested" -f $outputs.Count, $toBuild.Count)
    }
    foreach ($o in $outputs) {
      if ($o.Frameworks -match ';') {
        throw ("win-test-run: {0} targets several frameworks ({1}); WIN_TEST_LANES runs single-target test projects only (without the setting the project builds itself)" -f $o.Project.Name, $o.Frameworks)
      }
      if ($o.Rc -ne 0 -or -not $o.Path -or -not [IO.Path]::IsPathRooted($o.Path)) {
        throw ("win-test-run: could not tell where {0} builds to (dotnet msbuild -getProperty exit {1}: '{2}'). WIN_TEST_LANES needs .NET SDK 8 or later for this; without the setting the project builds itself." -f $o.Project.Name, $o.Rc, $o.Raw)
      }
      Remove-Item -LiteralPath $o.Path -Force -ErrorAction SilentlyContinue
      if (Test-Path -LiteralPath $o.Path) { throw "win-test-run: could not remove the earlier build output $($o.Path)" }
    }

    Write-Host "win-test-run: dotnet build of the $($toBuild.Count) sdk-style project(s), once, before testing up to $lanes at a time"
    # The build gets the per-project limit too: today a hung build is caught by it. No MSBuild
    # node reuse: a worker left running after the build would sit outside every process
    # tree, holding handles, for the rest of the run.
    $env:MSBUILDDISABLENODEREUSE = '1'
    $buildMarker = Join-Path $results 'build.stalled'
    Remove-Item $buildMarker -Force -ErrorAction SilentlyContinue
    $watchdog = Start-Watchdog -Since (Get-Date) -Marker $buildMarker
    & dotnet build $lanesSln.FullName --nologo *>&1 | Tee-Object -FilePath $buildLog -Append
    $rcBuild      = $LASTEXITCODE
    $buildStalled = Test-Path $buildMarker
    Stop-Job -Job $watchdog -ErrorAction SilentlyContinue
    Remove-Job -Job $watchdog -Force -ErrorAction SilentlyContinue
    if ($buildStalled) { throw "win-test-run: the build-first step was still running at the ${ProjectTimeoutSec}s limit and was stopped; no project was tested" }
    if ($rcBuild -ne 0) { throw "win-test-run: the build-first step failed (dotnet build exit $rcBuild); no project was tested — see build.log" }
    foreach ($o in $outputs) {
      if (-not (Test-Path -LiteralPath $o.Path)) {
        throw "win-test-run: the build-first step succeeded but did not produce $($o.Path), where dotnet test looks for $($o.Project.Name); no project was tested"
      }
    }
    Touch-Heartbeat
  }

  # Each project runs in a child pwsh of its own, which runs `dotnet test` with the same
  # arguments the one-at-a-time path uses (plus --no-build) and appends its output to the
  # project's own log. The child's process id is the root of the project's process tree,
  # which is what the time limit stops. Its command is a small script file (arguments
  # quoted as PowerShell literals), so no command line can grow past Windows' limit; the
  # environment (repo env, forwarded credentials) is inherited, never written into it.
  $laneDir = Join-Path $RepoDir 'tmp\win-test-lanes'
  Remove-Item $laneDir -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path $laneDir | Out-Null
  function ConvertTo-PsLiteral([string] $s) { "'" + ($s -replace "'", "''") + "'" }
  function Start-LaneProject($Slot) {
    # A project run through the repo's script (PROJECT SCRIPTS above) runs that script in
    # place of dotnet test, under this same child, so the lane's tree holds all it starts.
    if ($Slot.Script) {
      Reset-ScriptResults $Slot.ScriptDir
      $exe = $pwshExe
      $testArgs = Get-ProjectScriptArgs -ScriptPath $Slot.Script -Dir $Slot.ScriptDir
    } else {
      $exe = 'dotnet'
      $testArgs = @('test', $Slot.Project.FullName, '--no-build', '--no-restore', '--nologo')
      if (-not $Slot.IsSdk) { $testArgs += $adapterArgs }
      $testArgs += $filterArgs
      $testArgs += @('--logger', "trx;LogFileName=$($Slot.Name).trx", '--results-directory', $results)
    }
    # MSBUILDDISABLENODEREUSE: an MSBuild worker left over from one project and picked up by
    # another would sit outside the second project's process tree, out of reach of its
    # time limit. Anything the child itself fails on goes into the project's log, which is
    # where a reader looks, and exits non-zero.
    $logLit = ConvertTo-PsLiteral $Slot.Log
    $cmd = @(
      '$ErrorActionPreference = ''Stop'''
      '$env:MSBUILDDISABLENODEREUSE = ''1'''
      'try {'
      ('  & ' + (ConvertTo-PsLiteral $exe) + ' ' + (($testArgs | ForEach-Object { ConvertTo-PsLiteral $_ }) -join ' ') +
       ' *>&1 | Tee-Object -FilePath ' + $logLit + ' -Append | Out-Null')
      '} catch {'
      ('  Add-Content -Path ' + $logLit + ' -Value ("win-test-run: running this project failed: " + $_)')
      '  exit 1'
      '}'
      'if ($null -eq $LASTEXITCODE) { exit 1 } else { exit $LASTEXITCODE }'
    ) -join "`n"
    $laneScript = Join-Path $laneDir "$($Slot.Name).ps1"
    Set-Content -Path $laneScript -Value $cmd -Encoding utf8
    $psi = [Diagnostics.ProcessStartInfo]::new($pwshExe)
    foreach ($a in @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $laneScript)) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute  = $false
    $psi.WorkingDirectory = (Get-Location).ProviderPath
    # Standard streams of its own, drained and discarded (its output is in its log), rather
    # than this runner's stdout. That narrows, but does not close, the §X6 exposure: like
    # any child here it still inherits whatever handles this runner marks inheritable, so a
    # leftover is still possible, which is why a stall stops the whole tree and teardown
    # stops every lane still running.
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.RedirectStandardInput  = $true
    # Where this run's output starts: the log is appended to across runs, as on the
    # one-at-a-time path, and only this run's part is printed and read for a host crash.
    $Slot.LogStart = if (Test-Path $Slot.Log) { (Get-Item $Slot.Log).Length } else { 0L }
    # Taken before the start, so every process of the project started since it.
    $Slot.Started = Get-Date
    $Slot.Proc    = [Diagnostics.Process]::Start($psi)
    $Slot.Proc.StandardInput.Close()
    $Slot.Proc.BeginOutputReadLine()
    $Slot.Proc.BeginErrorReadLine()
    Write-Host "win-test-run:   started $($Slot.Name)"
  }
  # This run's part of a log. Shared read: nothing should still be writing it, but a
  # lingering process the time limit missed must not make the read throw.
  function Read-LogSince([string] $Path, [long] $Offset) {
    if (-not (Test-Path $Path)) { return '' }
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
      if ($fs.Length -le $Offset) { return '' }
      $null = $fs.Seek($Offset, 'Begin')
      $reader = [IO.StreamReader]::new($fs, [Text.UTF8Encoding]::new($false))
      return $reader.ReadToEnd()
    } finally { $fs.Dispose() }
  }

  $script:laneSlots = @(foreach ($p in $projects) {
    $isSdk = $sdkStyle.FullName -contains $p.FullName
    $name  = [IO.Path]::GetFileNameWithoutExtension($p.Name)
    $projScript = Get-ProjectScript $name
    [pscustomobject]@{
      Name = $name; Project = $p; IsSdk = $isSdk; Shape = $(if ($isSdk) { 'sdk-style' } else { 'classic' })
      Script = $projScript; ScriptDir = $(if ($projScript) { Join-Path $results "$name.shards" } else { '' })
      Log = (Join-Path $results "$name.log"); LogStart = 0L
      Proc = $null; Started = $null; Stalled = $false; KillAt = $null; Snap = @(); Kills = 0; Done = $false; Rc = 1
    }
  })
  # Every TRX cleared up front, for the reason given on the one-at-a-time path.
  foreach ($s in $script:laneSlots) { Remove-Item (Join-Path $results "$($s.Name).trx") -Force -ErrorAction SilentlyContinue }

  $slotCount = $script:laneSlots.Count
  $next = 0; $report = 0; $lastBeat = Get-Date
  while ($report -lt $slotCount) {
    # Start projects, in the usual order, while a lane is free.
    while ($next -lt $slotCount -and
           @($script:laneSlots | Where-Object { $_.Proc -and -not $_.Done }).Count -lt $lanes) {
      Start-LaneProject $script:laneSlots[$next]
      $next++
    }
    # Collect the finished, and hold each running project to its own limit, counted from
    # when it started: test hosts first, then after 30 s everything left of its tree.
    $now = Get-Date
    foreach ($s in @($script:laneSlots | Where-Object { $_.Proc -and -not $_.Done })) {
      if ($s.Proc.HasExited) {
        # A stalled project's root can exit before the rest of its tree: one last sweep of
        # what was recorded, before the lane is closed and nothing looks at it again.
        if ($s.Stalled) { Stop-LaneTree $s }
        # ExitCode, not WaitForExit(): with the pipes redirected, the no-argument wait also
        # waits for them to close, which a process the project left behind could hold off.
        $s.Rc   = $s.Proc.ExitCode
        $s.Done = $true
        Write-Host ("win-test-run:   finished {0} (rc {1}, {2:N0}s)" -f $s.Name, $s.Rc, ($now - $s.Started).TotalSeconds)
      }
      elseif (-not $s.Stalled -and ($now - $s.Started).TotalSeconds -ge $ProjectTimeoutSec) {
        $s.Stalled = $true
        $s.KillAt  = $now.AddSeconds(30)
        Write-Host "win-test-run:   $($s.Name) reached the ${ProjectTimeoutSec}s per-project limit; stopping its test hosts"
        # The tree as it stands now is kept, so what this first stop orphans is still known
        # to be the project's when the rest is stopped.
        $table = Get-ProcessTable
        if ($table.Count -eq 0) { Write-Host "win-test-run:   (could not list processes; $($s.Name)'s whole tree will be stopped in 30 s)" }
        $s.Snap = @(Select-ProcessTree $table $s.Proc.Id $s.Started)
        Stop-Listed $s.Snap @('testhost*', 'vstest.console')
      }
      elseif ($s.Stalled -and $now -ge $s.KillAt) {
        $s.Kills++
        Stop-LaneTree $s
        $s.KillAt = $now.AddSeconds(30)
        # A process that will not stop must not hold the run forever: after three tries the
        # project is reported as what it is, stalled, and the run goes on.
        if ($s.Kills -ge 3 -and -not $s.Proc.HasExited) {
          $left = @($s.Snap | ForEach-Object { "$([IO.Path]::GetFileNameWithoutExtension([string]$_.Name)):$($_.ProcessId)" }) -join ' '
          Write-Host "win-test-run:   $($s.Name) could not be stopped (root pid $($s.Proc.Id); recorded: $left); reporting it stalled and going on"
          $s.Rc = 124; $s.Done = $true
        }
      }
    }
    # Report, in the usual order, every project whose turn has come.
    while ($report -lt $slotCount -and $script:laneSlots[$report].Done) {
      $s = $script:laneSlots[$report]
      if ($s.Script) { Write-Host "win-test-run: $(Split-Path $s.Script -Leaf) for $($s.Name) ($($s.Shape))" }
      else           { Write-Host "win-test-run: dotnet test $($s.Name) ($($s.Shape))" }
      $text = Read-LogSince -Path $s.Log -Offset $s.LogStart
      if ($text) {
        Write-Host -NoNewline $text
        if (-not $text.EndsWith("`n")) { Write-Host '' }
      }
      $projectStats += Complete-Project -Name $s.Name -RcTest $s.Rc -Stalled $s.Stalled -OutputText $text -ScriptDir $s.ScriptDir
      $report++
    }
    if (((Get-Date) - $lastBeat).TotalSeconds -ge 30) { Touch-Heartbeat; $lastBeat = Get-Date }
    if ($report -lt $slotCount) { Start-Sleep -Milliseconds 500 }
  }
  Touch-Heartbeat
  }

  # Every selected project must have a result line: a project that never ran must never be
  # left out of the count and read as a pass.
  if (@($projectStats).Count -ne @($projects).Count) {
    throw ("win-test-run: {0} project(s) were selected but {1} reported a result" -f @($projects).Count, @($projectStats).Count)
  }

  if ($failed -gt 0) { Write-Host "win-test-run: $failed project(s) failed."; $script:rc = 1 }
  else               { Write-Host "win-test-run: all suites passed.";        $script:rc = 0 }

  # --- the one line a session should read ------------------------------------------
  # Before this existed the runner printed no final verdict, so every caller scraped each
  # project's Passed!/Failed! line out of a 200k-line log and re-derived the answer — and
  # the exit code it was cross-checking against was itself wrong (see the two exclusions
  # above). One line, fixed key=value shape, also carried in done.json so the orchestrator
  # can echo it without parsing the log at all.
  $sumPassed  = ($projectStats | Measure-Object -Property Passed  -Sum).Sum
  $sumFailed  = ($projectStats | Measure-Object -Property Failed  -Sum).Sum
  $sumSkipped = ($projectStats | Measure-Object -Property Skipped -Sum).Sum
  $okCount    = @($projectStats | Where-Object { $_.Ok }).Count
  $excludedLabel = if ($gitDependentClasses.Count -gt 0) { $gitDependentClasses -join '+' } else { 'none' }
  # stalled= names the projects stopped at the per-project limit; notrun= the projects left
  # out for want of forwarded credentials. Neither is a pass, so both ride in the verdict.
  $stalledNames = @($projectStats | Where-Object { $_.Stalled } | ForEach-Object { $_.Name })
  $stalledLabel = if ($stalledNames.Count -gt 0) { $stalledNames -join '+' } else { 'none' }
  $notRunLabel  = if ($notRun.Count -gt 0) { $notRun -join '+' } else { 'none' }
  # No '"' anywhere in this string: it is embedded in done.json, which the orchestrator
  # reads with a sed capture bounded by the next quote.
  $script:summary = ("WIN-TEST-SUMMARY suite={0} projects={1}/{2} passed={3} failed={4} skipped={5} excluded={6} stalled={7} notrun={8} rc={9}" -f `
      $Suite, $okCount, $projectStats.Count,
      [int]$sumPassed, [int]$sumFailed, [int]$sumSkipped, $excludedLabel, $stalledLabel, $notRunLabel, $script:rc)
  Write-Host $script:summary
}
catch {
  # Record the failure for the sentinel, then rethrow so the console still shows it and
  # pwsh exits non-zero.
  $script:err = "$_"
  throw
}
finally {
  # --- 4. LocalDB down + release + heartbeat + GC + sentinel -----------------------
  # Stop LocalDB BEFORE releasing the lock (a queued run starts it fresh for itself;
  # stopping after release could yank it out from under that run). A lingering
  # sqlservr.exe holds the SSH session's stdio open, which is exactly the hang this
  # teardown prevents. Stop only — never delete the instance; that would discard the
  # warm TestRunegate catalog the deallocate-not-destroy lifecycle keeps (spec §L5).
  #
  # First, any project still running in a lane — the run is ending early (a throw) — is
  # stopped, its whole tree: it must not outlive the lock, or keep testing against a LocalDB
  # that is about to stop, or hold the SSH session's handles.
  if ($script:laneSlots) {
    foreach ($s in $script:laneSlots) {
      try {
        if ($s.Proc -and -not $s.Proc.HasExited) {
          Write-Host "win-test-run: stopping $($s.Name), still running as the run ends"
          Stop-LaneTree $s
        }
      } catch { Write-Host "win-test-run: couldn't stop $($s.Name) ($_)" }
    }
  }
  try {
    Write-Host "win-test-run: stopping MSSQLLocalDB…"
    & SqlLocalDB stop MSSQLLocalDB | Out-Null
  } catch { Write-Host "win-test-run: LocalDB stop skipped ($_)" }

  Touch-Heartbeat
  if ($lock) { $lock.Close(); Remove-Item $LockFile -Force -ErrorAction SilentlyContinue }

  # Self-GC: drop per-branch dirs untouched > CI_RETAIN_DAYS, and any whose branch is gone.
  # Best-effort — never let cleanup fail a test run.
  try {
    $retainDays = [int]($env:CI_RETAIN_DAYS   | ForEach-Object { $_ }); if (-not $retainDays) { $retainDays = 14 }
    $cutoff = (Get-Date).AddDays(-$retainDays)
    Get-ChildItem -Path $CiRoot -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -ne '.win-test' -and $_.LastWriteTime -lt $cutoff } |
      ForEach-Object { Write-Host "win-test-run: GC stale $($_.Name)"; Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
  } catch { Write-Host "win-test-run: GC skipped ($_)" }

  # The completion sentinel — written LAST, so its presence means every teardown step
  # above already ran. win-test.sh treats this file (matched by runId), not the SSH
  # channel, as "the run finished"; rc here is the authoritative verdict (spec §X6).
  try {
    @{ runId = $RunId; rc = $script:rc; error = $script:err; summary = $script:summary
       finishedAt = (Get-Date -Format o) } |
      ConvertTo-Json -Compress | Set-Content -Path (Join-Path $results 'done.json')
  } catch { Write-Host "win-test-run: couldn't write done.json ($_)" }
}

exit $script:rc
