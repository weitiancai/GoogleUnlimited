$ErrorActionPreference = 'Stop'
# Regression test for the upload deadline logic in WatchAndUpload.ps1.
#
# It parses the real script, pulls out the "overall deadline" branch from
# both the single-file and the batch upload paths, and runs them against a
# fake upload process. The expectations are:
#
#   * a transfer that keeps delivering confirmed bytes is never killed,
#     the deadline is pushed out instead
#   * a transfer whose byte count froze, one the engine never reported on,
#     and one that already hit the hard cap are dropped
#
# Run:  powershell -NoProfile -ExecutionPolicy Bypass -File test_upload_timeout.ps1

$projectRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$srcPath = Join-Path $projectRoot 'WatchAndUpload.ps1'
if (-not (Test-Path $srcPath)) { throw ('WatchAndUpload.ps1 not found at ' + $srcPath) }

$src = Get-Content $srcPath -Raw
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw 'parse error in WatchAndUpload.ps1' }

$blocks = @($ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.IfStatementAst] -and
    $n.Extent.Text -like '*$elapsedSec -ge $timeoutSeconds*'
}, $true))
Write-Host ('deadline blocks found: {0}' -f $blocks.Count)
if ($blocks.Count -lt 2) { throw 'expected 2 deadline blocks (single-file + batch)' }

function Get-Body($stmt) {
    $nl = [Environment]::NewLine
    $blk = $null
    if ($stmt.Clauses -and $stmt.Clauses.Count -gt 0) {
        $c = $stmt.Clauses[0]
        if ($c.PSObject.Properties.Name -contains 'Item2') { $blk = $c.Item2 } else { $blk = $c.Body }
    }
    if ($blk -is [System.Management.Automation.Language.StatementBlockAst]) {
        return (($blk.Statements | ForEach-Object { $_.Extent.Text }) -join $nl)
    }
    throw 'deadline body not found'
}

$singleBody = Get-Body $blocks[0]
$batchBody  = Get-Body $blocks[1]

$setup = @'
$elapsedSec = <<ELAPSED>>
$timeoutSeconds = <<TIMEOUT>>
$hardCapSeconds = <<HARDCAP>>
$realUploaded = <<UPLOADED>>
$realTotal = 0
$moved = <<MOVED>>
$lastProgressAt = (Get-Date).AddSeconds(-<<AGE>>)
$stallTimeoutSec = <<STALL>>
$timedOut = $false
$proc = [PSCustomObject]@{ Killed = $false }
$proc | Add-Member -MemberType ScriptMethod -Name Kill -Value { $this.Killed = $true }
$script:LogOut = @()
function Write-Log { param([string]$m, [string]$l) $script:LogOut += ($l + '|' + $m) }
'@

$result = @'
$__res = [PSCustomObject]@{
    Kind    = '<<KIND>>'
    TimedOut = [bool]$timedOut
    Killed  = [bool]$proc.Killed
    Timeout = [int]$timeoutSeconds
    Logs    = ($script:LogOut -join ' ;; ')
}
$__res
'@

$nl = [Environment]::NewLine

function Invoke-Case {
    param([string]$Body, [string]$Kind, [double]$Elapsed, [int]$Timeout, [int]$HardCap,
          [double]$Uploaded, [double]$Moved, [int]$Age, [int]$Stall)
    $code = $setup.Replace('<<ELAPSED>>', [string]$Elapsed).Replace('<<TIMEOUT>>', [string]$Timeout).
                 Replace('<<HARDCAP>>', [string]$HardCap).Replace('<<UPLOADED>>', [string]$Uploaded).
                 Replace('<<MOVED>>', [string]$Moved).Replace('<<AGE>>', [string]$Age).
                 Replace('<<STALL>>', [string]$Stall)
    # The extracted branch uses "break" to leave the upload loop, so it has to
    # run inside a loop. The trailing break leaves it when no break was hit.
    $wrapped = 'while ($true) {' + $nl + $Body + $nl + 'break' + $nl + '}'
    $code = $code + $nl + $wrapped + $nl + $result.Replace('<<KIND>>', $Kind)
    return (& ([scriptblock]::Create($code)))
}

$results = @()
$results += Invoke-Case -Body $singleBody -Kind 'single/still-moving'    -Elapsed 5000  -Timeout 1800  -HardCap 10800 -Uploaded 1073741824 -Moved 0           -Age 10  -Stall 150
$results += Invoke-Case -Body $singleBody -Kind 'single/frozen'          -Elapsed 5000  -Timeout 1800  -HardCap 10800 -Uploaded 1073741824 -Moved 0           -Age 600 -Stall 150
$results += Invoke-Case -Body $singleBody -Kind 'single/no-report'       -Elapsed 5000  -Timeout 1800  -HardCap 10800 -Uploaded -1          -Moved 0           -Age 5   -Stall 150
$results += Invoke-Case -Body $singleBody -Kind 'single/hard-cap-reached' -Elapsed 20000 -Timeout 10800 -HardCap 10800 -Uploaded 1073741824 -Moved 0           -Age 5   -Stall 150
$results += Invoke-Case -Body $batchBody  -Kind 'batch/still-moving'     -Elapsed 5000  -Timeout 1800  -HardCap 10800 -Uploaded 0          -Moved 1073741824 -Age 10  -Stall 180
$results += Invoke-Case -Body $batchBody  -Kind 'batch/frozen'           -Elapsed 5000  -Timeout 1800  -HardCap 10800 -Uploaded 0          -Moved 1073741824 -Age 600 -Stall 180

$results | Format-Table Kind, TimedOut, Killed, Timeout -AutoSize | Out-String -Width 140
Write-Host '--- log lines ---'
foreach ($r in $results) { if ($r.Logs) { Write-Host ($r.Kind + ': ' + $r.Logs) } }
Write-Host ''

$script:fail = 0
function Check($name, $cond) {
    if ($cond) { Write-Host ('PASS  ' + $name) -ForegroundColor Green }
    else { Write-Host ('FAIL  ' + $name) -ForegroundColor Red; $script:fail++ }
}
$byKind = @{}
foreach ($r in $results) { $byKind[$r.Kind] = $r }

Check 'single still-moving -> not killed, not timed out' ( (-not $byKind['single/still-moving'].Killed) -and (-not $byKind['single/still-moving'].TimedOut) )
Check 'single still-moving -> deadline extended'        ( $byKind['single/still-moving'].Timeout -gt 1800 )
Check 'single frozen -> killed'                        ( $byKind['single/frozen'].Killed -and $byKind['single/frozen'].TimedOut )
Check 'single no-report -> killed'                     ( $byKind['single/no-report'].Killed -and $byKind['single/no-report'].TimedOut )
Check 'single hard-cap -> killed'                      ( $byKind['single/hard-cap-reached'].Killed -and $byKind['single/hard-cap-reached'].TimedOut )
Check 'batch still-moving -> not killed'               ( -not $byKind['batch/still-moving'].Killed )
Check 'batch still-moving -> deadline extended'         ( $byKind['batch/still-moving'].Timeout -gt 1800 )
Check 'batch frozen -> killed'                          ( $byKind['batch/frozen'].Killed -and $byKind['batch/frozen'].TimedOut )

Write-Host ''
if ($script:fail -eq 0) { Write-Host 'ALL CASES PASS' -ForegroundColor Green }
else { Write-Host ('FAILED: {0} case(s)' -f $script:fail) -ForegroundColor Red; exit 1 }
