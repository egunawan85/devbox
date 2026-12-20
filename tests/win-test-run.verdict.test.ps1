<#
  Regression suite for the verdict half of claude-config/scripts/win-test-run.ps1: how one
  project's results become its WIN-TEST-PROJECT line and its pass or fail, above all for a
  project run through the repo's own script (WIN_TEST_PROJECT_SCRIPT), where the script's
  exit code must never be enough on its own.

  The functions under test are lifted out of the runner by the PowerShell parser, so this
  tests the runner's own code, not a copy. Results files are written by hand into a scratch
  folder under ./tmp/. No box, no dotnet, no network: runs anywhere PowerShell 7 does.

  Run: pwsh -NoProfile -File tests/win-test-run.verdict.test.ps1
#>
$ErrorActionPreference = 'Stop'
$root   = Split-Path $PSScriptRoot -Parent
$runner = Join-Path $root 'claude-config/scripts/win-test-run.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($runner, [ref]$tokens, [ref]$errors)
if ($errors) { throw "the runner does not parse: $($errors[0].Message)" }
foreach ($fn in 'Complete-Project', 'Get-ProjectScriptArgs') {
  $def = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
  if (-not $def) { throw "the runner has no function $fn" }
  . ([scriptblock]::Create($def.Extent.Text))
}

New-Item -ItemType Directory -Force (Join-Path $root 'tmp') | Out-Null
$scratch = Join-Path $root ('tmp/win-test-verdict.' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $scratch | Out-Null
# What Complete-Project reads from the runner's scope.
$results = $scratch
$ProjectTimeoutSec = 600
$pwshExe = 'pwsh'

$script:pass = 0; $script:fail = 0
function Check([string] $Name, [bool] $Cond, [string] $Detail = '') {
  if ($Cond) { $script:pass++; Write-Output "  ok    $Name" }
  else { $script:fail++; Write-Output "  FAIL  $Name"; if ($Detail) { Write-Output "        $Detail" } }
}
function Write-Trx([string] $Path, [int] $Total, [int] $Executed, [int] $Passed, [int] $Failed) {
  Set-Content -LiteralPath $Path -Value (@"
<?xml version="1.0" encoding="UTF-8"?>
<TestRun xmlns="http://microsoft.com/schemas/VisualStudio/TeamTest/2010">
  <ResultSummary outcome="Completed">
    <Counters total="$Total" executed="$Executed" passed="$Passed" failed="$Failed" error="0" timeout="0" aborted="0" inconclusive="0" passedButRunAborted="0" notRunnable="0" notExecuted="$($Total - $Executed)" disconnected="0" warning="0" completed="0" inProgress="0" pending="0" />
  </ResultSummary>
</TestRun>
"@)
}
function New-ShardDir([string] $Name) { $d = Join-Path $scratch $Name; New-Item -ItemType Directory -Force $d | Out-Null; $d }
# One case: returns the project's result and its printed lines.
function Invoke-Verdict([int] $Rc, [string] $Output, [string] $Dir, [bool] $Stalled = $false, [string] $Name = 'P.Tests.Integration') {
  $script:failed = 0
  $lines = @(Complete-Project -Name $Name -RcTest $Rc -Stalled $Stalled -OutputText $Output -ScriptDir $Dir 6>&1)
  # Printed lines arrive as InformationRecords; the result is the object carrying Ok. (Not
  # -is [pscustomobject]: that matches any object PowerShell has wrapped.)
  $obj = $lines | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] } | Select-Object -Last 1
  $text = ($lines | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" }) -join "`n"
  [pscustomobject]@{ Result = $obj; Text = $text; FailedCount = $script:failed }
}
$total = 'TOTAL {0} passed, {1} failed, {2} skipped; {3} ran of {4} discovered; 170 s wall; results in x'

Write-Output 'scripted project: the verdict'

$d = New-ShardDir 'good'
Write-Trx "$d/shard-1.trx" 500 500 500 0; Write-Trx "$d/shard-2.trx" 480 478 478 0
$r = Invoke-Verdict 0 ($total -f 978, 0, 2, 980, 980) $d
Check 'two shards that passed, matching TOTAL: a pass' ($r.Result.Ok -and $r.FailedCount -eq 0) $r.Text
Check '  counts are the sum of the shards' ($r.Result.Passed -eq 978 -and $r.Result.Failed -eq 0 -and $r.Result.Total -eq 980 -and $r.Result.Skipped -eq 2) $r.Text
Check '  its project line keeps its shape' ($r.Text -match '(?m)^WIN-TEST-PROJECT name=P\.Tests\.Integration rc=0 passed=978 failed=0 skipped=2 total=980 stalled=0$') $r.Text

$r = Invoke-Verdict 1 ($total -f 978, 0, 2, 980, 980) $d
Check 'script exit 1 with clean results: a fail' (-not $r.Result.Ok -and $r.FailedCount -eq 1) $r.Text

$d = New-ShardDir 'empty'
$r = Invoke-Verdict 0 ($total -f 10, 0, 0, 10, 10) $d
Check 'exit 0 but no results file: a fail' (-not $r.Result.Ok -and $r.Text -match 'no results file') $r.Text
Check '  and its rc is not 0' ($r.Text -match 'WIN-TEST-PROJECT .* rc=1 ') $r.Text

$r = Invoke-Verdict 0 ($total -f 10, 0, 0, 10, 10) (Join-Path $scratch 'never-made')
Check 'exit 0 and the folder does not exist: a fail' (-not $r.Result.Ok) $r.Text

$d = New-ShardDir 'missing-shard'
Write-Trx "$d/shard-1.trx" 500 500 500 0
$r = Invoke-Verdict 0 ($total -f 978, 0, 2, 980, 980) $d
Check 'exit 0, TOTAL counts a shard whose file is gone: a fail' (-not $r.Result.Ok -and $r.Text -match 'does not match') $r.Text

$d = New-ShardDir 'failed-in-trx'
Write-Trx "$d/shard-1.trx" 500 500 499 1
$r = Invoke-Verdict 0 ($total -f 499, 0, 0, 500, 500) $d
Check 'exit 0, TOTAL says 0 failed, a results file says 1: a fail' (-not $r.Result.Ok -and $r.Result.Failed -eq 1) $r.Text
$r = Invoke-Verdict 0 ($total -f 499, 1, 0, 500, 500) $d
Check 'exit 0, TOTAL and results both say 1 failed: a fail' (-not $r.Result.Ok) $r.Text

$d = New-ShardDir 'no-total'
Write-Trx "$d/shard-1.trx" 500 500 500 0
$r = Invoke-Verdict 0 'shard 1: 40 classes' $d
Check 'exit 0, clean results, no TOTAL line: a fail' (-not $r.Result.Ok -and $r.Text -match 'no TOTAL line') $r.Text

$r = Invoke-Verdict 0 ($total -f 500, 0, 0, 500, 600) $d
Check 'TOTAL says fewer ran than discovered: a fail' (-not $r.Result.Ok -and $r.Text -match 'ran of 600') $r.Text

$r = Invoke-Verdict 0 ("$($total -f 1, 0, 0, 1, 1)`n$($total -f 500, 0, 0, 500, 500)") $d
Check 'the last TOTAL line is the one read' ($r.Result.Ok) $r.Text

$d = New-ShardDir 'zero'
Write-Trx "$d/shard-1.trx" 0 0 0 0
$r = Invoke-Verdict 0 ($total -f 0, 0, 0, 0, 0) $d
Check 'exit 0, everything agrees, but zero tests executed: a fail' (-not $r.Result.Ok -and $r.Text -match 'ZERO tests') $r.Text

$d = New-ShardDir 'broken'
Write-Trx "$d/shard-1.trx" 500 500 500 0
Set-Content -LiteralPath "$d/shard-2.trx" -Value '<TestRun><Result'
$r = Invoke-Verdict 0 ($total -f 500, 0, 0, 500, 500) $d
Check 'a results file that will not parse: a fail, not a throw' (-not $r.Result.Ok -and $r.Text -match 'could not be read: shard-2.trx') $r.Text

$d = New-ShardDir 'stalled'
Write-Trx "$d/shard-1.trx" 500 300 300 0
$r = Invoke-Verdict 0 '' $d -Stalled $true
Check 'a stalled script: rc 124, stalled, not a pass' (-not $r.Result.Ok -and $r.Result.Stalled -and $r.Text -match 'rc=124 .* stalled=1') $r.Text

Write-Output 'plain project: unchanged'
$name = 'Q.Tests.Unit'
Write-Trx (Join-Path $scratch "$name.trx") 20 20 20 0
$r = Invoke-Verdict 0 'Passed!' '' -Name $name
Check 'one TRX that passed, exit 0: a pass with its counts' ($r.Result.Ok -and $r.Result.Passed -eq 20 -and $r.Text -match 'rc=0 passed=20 failed=0 skipped=0 total=20 stalled=0') $r.Text
Check '  and no TOTAL line is asked for' ($r.Text -cnotmatch 'TOTAL') $r.Text
$r = Invoke-Verdict 1 'Failed!' '' -Name $name
Check 'exit 1: a fail' (-not $r.Result.Ok) $r.Text
$r = Invoke-Verdict 0 'Passed!' '' -Name 'R.Tests.Unit'
Check 'no TRX at all: zero tests, a fail' (-not $r.Result.Ok -and $r.Text -match 'ZERO tests') $r.Text

Write-Output 'how the script is called'
$filterExpr = 'FullyQualifiedName!~Issue1943_GitignoreDataAnchorRegressionTests'
$a = Get-ProjectScriptArgs -ScriptPath 'C:\ci\b\scripts\s.ps1' -Dir 'C:\ci\b\tmp\win-test\P.shards'
Check 'the arguments, with the filter' ((@($a) -join ' ') -eq "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ci\b\scripts\s.ps1 -NoBuild -Configuration Debug -ResultsDirectory C:\ci\b\tmp\win-test\P.shards -Filter $filterExpr") (@($a) -join ' ')
$filterExpr = ''
$a = Get-ProjectScriptArgs -ScriptPath 's.ps1' -Dir 'd'
Check 'no -Filter when nothing is excluded' (@($a) -notcontains '-Filter' -and @($a).Count -eq 11) (@($a) -join ' ')

Write-Output ''
Write-Output "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -eq 0) { Remove-Item -LiteralPath $scratch -Recurse -Force }
exit ([int]($script:fail -gt 0))
