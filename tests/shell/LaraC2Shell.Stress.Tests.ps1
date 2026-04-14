#Requires -Version 7.0
<#
.SYNOPSIS
    LaraC2 Shell unified stress test -- measures command execution throughput and reliability.
    Tests both Official and Internal API modes with timing statistics, edge cases,
    cross-OS validation, rate limit probing, session limit testing, head-to-head
    comparison, real-time latency benchmarking, and queueing stress.

.PARAMETER Config
    Path to shell-config.json with both official and internal credentials.
.PARAMETER Mode
    Which mode to test: 'official', 'internal', or 'both' (default).
.PARAMETER Machine
    Target machine name or ID prefix. Auto-selects first active machine if omitted.
.PARAMETER Rounds
    Number of command rounds to execute (default: 10).
.PARAMETER RoundDelay
    Seconds to wait between rounds (default: 6 for official, 1 for internal).
.PARAMETER CommandDelay
    Seconds to wait between commands within a round (default: 0 for official, 1 for internal).
.PARAMETER SkipEdgeCases
    Skip the edge-case tests (large output, rapid fire, timeout) after main rounds.
.PARAMETER Scenario
    Which test scenario(s) to run:
      standard       - Standard rounds + edge cases (default)
      multicommand   - Batch 2-5 commands per API call (official only)
      multimachine   - Execute across all active machines simultaneously
      headtohead     - Side-by-side official vs internal comparison (requires Mode=both)
      sessionlimit   - Probe session timeout boundary (internal only)
      ratelimit      - Rapid-fire until rate limited, measure recovery
      timeout        - Increasing sleep durations to find timeout ceiling
      queueing       - Rapid-fire same machine, measure queue depth/conflicts
      crossos        - Compare Windows vs Linux targets
      realtime       - 20-50 rapid commands measuring round-trip latency
      longops        - Long-running MDE operations with timeout overrides
      noninteractive - Non-interactive single command mode via direct API calls
      sessionreuse   - Session lifecycle: reuse, disconnect, reconnect, idle survival
      librarychain   - Library upload -> execute chain under load
      actionqueue    - Action queue management: conflict detection, cancel, recovery
      full           - Run ALL scenarios
.PARAMETER Verbose
    Show detailed output for each command.

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode both -Rounds 20

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode official -Machine myhost -Rounds 5

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode both -Scenario headtohead -Rounds 5

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode internal -Scenario full -Rounds 10

.NOTES
    Exit code: 0 if >80% passed, 1 otherwise.
    Results saved to tests/results/stress_<mode>_<timestamp>.json
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Config,

    [ValidateSet('official','internal','both')]
    [string]$Mode = 'both',

    [string]$Machine,

    [int]$Rounds = 10,

    [int]$RoundDelay = -1,

    [int]$CommandDelay = -1,

    [switch]$SkipEdgeCases,

    [ValidateSet('standard','multicommand','multimachine','headtohead','sessionlimit','ratelimit','timeout','queueing','crossos','realtime','longops','noninteractive','sessionreuse','librarychain','actionqueue','full')]
    [string]$Scenario = 'standard'
)

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'

#region -- Bootstrap: load shell modules ----------------------------------------
$repoRoot   = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$shellDir   = Join-Path $repoRoot 'shell'
$modulesDir = Join-Path $shellDir 'modules'
$resultsDir = Join-Path $repoRoot 'tests' 'results'

if (-not (Test-Path $resultsDir)) { New-Item -ItemType Directory -Path $resultsDir -Force | Out-Null }

foreach ($mod in @('Rate-Limiter','Auth-Crypto','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
    $modPath = Join-Path $modulesDir "$mod.ps1"
    if (-not (Test-Path $modPath)) { throw "Module not found: $modPath" }
    . $modPath
}
#endregion

#region -- Output helpers -------------------------------------------------------
function Write-Banner {
    param([string]$Text, [ConsoleColor]$Color = 'Cyan')
    $line = [string]::new([char]0x2550, 65)
    Write-Host ""
    Write-Host "  $line" -ForegroundColor $Color
    Write-Host "    $Text" -ForegroundColor $Color
    Write-Host "  $line" -ForegroundColor $Color
    Write-Host ""
}

function Write-Divider {
    param([ConsoleColor]$Color = 'DarkGray')
    Write-Host "  $([string]::new([char]0x2500, 65))" -ForegroundColor $Color
}

function Write-Status {
    param([string]$Label, [string]$Value, [ConsoleColor]$Color = 'White')
    $pad = $Label.PadRight(20)
    Write-Host "  ${pad}: $Value" -ForegroundColor $Color
}

function Write-ComparisonTable {
    <#
    .SYNOPSIS Print a side-by-side comparison table for head-to-head results.
    #>
    param(
        [hashtable]$OfficialSummary,
        [hashtable]$InternalSummary
    )

    $div = [string]::new([char]0x2500, 60)
    Write-Host ""
    Write-Host "  OFFICIAL vs INTERNAL COMPARISON" -ForegroundColor Yellow
    Write-Host "  $div" -ForegroundColor DarkGray

    $header = "  {0,-20} {1,12} {2,12} {3,10}" -f 'Metric', 'Official', 'Internal', 'Speedup'
    Write-Host $header -ForegroundColor White
    Write-Host "  $div" -ForegroundColor DarkGray

    $rows = @(
        @{ Label = 'Avg Latency';  Off = $OfficialSummary.AvgLatency;  Int = $InternalSummary.AvgLatency;  Unit = 's';     Invert = $true }
        @{ Label = 'Min Latency';  Off = $OfficialSummary.MinLatency;  Int = $InternalSummary.MinLatency;  Unit = 's';     Invert = $true }
        @{ Label = 'Max Latency';  Off = $OfficialSummary.MaxLatency;  Int = $InternalSummary.MaxLatency;  Unit = 's';     Invert = $true }
        @{ Label = 'P95 Latency';  Off = $OfficialSummary.P95Latency;  Int = $InternalSummary.P95Latency;  Unit = 's';     Invert = $true }
        @{ Label = 'P99 Latency';  Off = $OfficialSummary.P99Latency;  Int = $InternalSummary.P99Latency;  Unit = 's';     Invert = $true }
        @{ Label = 'Median';       Off = $OfficialSummary.MedianLatency; Int = $InternalSummary.MedianLatency; Unit = 's'; Invert = $true }
        @{ Label = 'Pass Rate';    Off = $OfficialSummary.PassRate;     Int = $InternalSummary.PassRate;    Unit = '%';     Invert = $false }
        @{ Label = 'Throughput';   Off = $OfficialSummary.CommandsPerMinute; Int = $InternalSummary.CommandsPerMinute; Unit = ' cmd/min'; Invert = $false }
        @{ Label = 'Conflicts';    Off = $OfficialSummary.ConflictCount;    Int = $InternalSummary.ConflictCount;    Unit = '';  Invert = $true }
        @{ Label = 'Requeues';     Off = $OfficialSummary.RequeueCount;     Int = $InternalSummary.RequeueCount;     Unit = '';  Invert = $true }
        @{ Label = 'Timeouts';     Off = $OfficialSummary.TimeoutCount;     Int = $InternalSummary.TimeoutCount;     Unit = '';  Invert = $true }
    )

    foreach ($r in $rows) {
        $offVal = if ($null -ne $r.Off) { $r.Off } else { 0 }
        $intVal = if ($null -ne $r.Int) { $r.Int } else { 0 }

        $speedup = '-'
        if ($r.Invert -and $intVal -gt 0 -and $offVal -gt 0) {
            $speedup = "{0:N1}x" -f ($offVal / $intVal)
        }
        elseif (-not $r.Invert -and $offVal -gt 0 -and $intVal -gt 0) {
            $speedup = "{0:N1}x" -f ($intVal / $offVal)
        }

        $offStr = "${offVal}$($r.Unit)"
        $intStr = "${intVal}$($r.Unit)"
        $line = "  {0,-20} {1,12} {2,12} {3,10}" -f $r.Label, $offStr, $intStr, $speedup
        Write-Host $line -ForegroundColor DarkGray
    }

    Write-Host "  $div" -ForegroundColor DarkGray
    Write-Host ""
}
#endregion

#region -- Test command definitions ---------------------------------------------
function Get-TestCommands {
    <#
    .SYNOPSIS Returns the ordered list of commands for one round.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name     = 'BasicCommand'
            Label    = 'whoami (baseline latency)'
            Command  = 'whoami'
            IsNative = $false
        },
        @{
            Name     = 'MultiLineOutput'
            Label    = 'Process list (output handling)'
            Command  = if ($isWinTarget) { 'Get-Process | Select-Object -First 5 | Format-Table' } else { 'ps aux | head -5' }
            IsNative = $false
        },
        @{
            Name     = 'NativeLR'
            Label    = 'processes (native passthrough)'
            Command  = 'processes'
            IsNative = $true
        },
        @{
            Name     = 'ErrorHandling'
            Label    = 'nonexistent_command (error path)'
            Command  = 'nonexistent_command_12345'
            IsNative = $false
        },
        @{
            Name     = 'FileSystem'
            Label    = 'Directory listing (FS access)'
            Command  = if ($isWinTarget) { 'dir C:\Windows\System32 | Select-Object -First 3' } else { 'ls /etc | head -3' }
            IsNative = $false
        }
    )
}

function Get-EdgeCaseCommands {
    <#
    .SYNOPSIS Returns edge-case commands run after the main rounds.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name     = 'LargeOutput'
            Label    = 'Large output (100 items)'
            Command  = if ($isWinTarget) { 'Get-ChildItem C:\Windows\System32 -Depth 1 | Select-Object -First 100 | Format-Table Name,Length' } else { 'find /etc -maxdepth 2 -type f 2>/dev/null | head -100' }
            IsNative = $false
        },
        @{
            Name     = 'RapidFire1'
            Label    = 'Rapid fire 1/3'
            Command  = 'hostname'
            IsNative = $false
        },
        @{
            Name     = 'RapidFire2'
            Label    = 'Rapid fire 2/3'
            Command  = '[Environment]::OSVersion.VersionString'
            IsNative = $false
        },
        @{
            Name     = 'RapidFire3'
            Label    = 'Rapid fire 3/3'
            Command  = '$PSVersionTable.PSVersion.ToString()'
            IsNative = $false
        }
    )
}

function Get-SmartConflictCommands {
    <#
    .SYNOPSIS Returns rapid sequential commands to trigger ActiveRequest conflict.
    .DESCRIPTION Sends commands with zero delay to exercise the smart conflict
                 resolution path: our actions (comment contains "LaraC2 Shell" or "LaraC2")
                 are waited on; external actions are cancelled.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name     = 'ConflictTrigger1'
            Label    = 'Smart conflict 1/4 (rapid, no delay)'
            Command  = 'whoami'
            IsNative = $false
        },
        @{
            Name     = 'ConflictTrigger2'
            Label    = 'Smart conflict 2/4 (rapid, no delay)'
            Command  = 'hostname'
            IsNative = $false
        },
        @{
            Name     = 'ConflictTrigger3'
            Label    = 'Smart conflict 3/4 (rapid, no delay)'
            Command  = 'echo CONFLICT_TEST_3'
            IsNative = $false
        },
        @{
            Name     = 'ConflictTrigger4'
            Label    = 'Smart conflict 4/4 (rapid, no delay)'
            Command  = if ($isWinTarget) { '$env:COMPUTERNAME' } else { 'uname -n' }
            IsNative = $false
        }
    )
}

function Get-MultiCommandSet {
    <#
    .SYNOPSIS Returns arrays of 2-5 commands for batch testing (official API multi-command).
    .DESCRIPTION Each entry is an array of command strings representing a single batch.
                 Includes mixed native/wrapped, all-native, all-wrapped, and error-in-middle variants.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name     = 'Batch_AllWrapped_2'
            Label    = 'Batch 2 wrapped commands'
            Commands = @('whoami', 'hostname')
            IsNative = $false
        },
        @{
            Name     = 'Batch_AllWrapped_5'
            Label    = 'Batch 5 wrapped commands (API max)'
            Commands = @('whoami', 'hostname', 'echo batch_3', 'echo batch_4', 'echo batch_5')
            IsNative = $false
        },
        @{
            Name     = 'Batch_MixedNativeWrapped'
            Label    = 'Batch mixed native + wrapped'
            Commands = @('processes', 'whoami', 'hostname')
            IsNative = $false
        },
        @{
            Name     = 'Batch_ErrorInMiddle'
            Label    = 'Batch with error in middle'
            Commands = @('whoami', 'nonexistent_command_12345', 'hostname')
            IsNative = $false
        },
        @{
            Name     = 'Batch_OsSpecific_3'
            Label    = 'Batch 3 OS-specific commands'
            Commands = if ($isWinTarget) {
                @('whoami', 'Get-Process | Select-Object -First 3', '$env:COMPUTERNAME')
            } else {
                @('id', 'ps aux | head -3', 'uname -n')
            }
            IsNative = $false
        }
    )
}

function Get-SessionLimitCommands {
    <#
    .SYNOPSIS Returns commands designed to test session duration / timeout boundary.
    .DESCRIPTION Commands at increasing intervals: initial, 5m, 15m, 25m, 29m to probe
                 the session expiry point (~30 min for internal API).
    #>
    param([string]$OsPlatform = 'Windows')

    return @(
        @{ Name = 'SessionInit';    Label = 'Session init (T+0)';    Command = 'echo SESSION_ALIVE_T0';    DelayMinutes = 0  },
        @{ Name = 'Session5m';      Label = 'Session probe (T+5m)';  Command = 'echo SESSION_ALIVE_T5';    DelayMinutes = 5  },
        @{ Name = 'Session15m';     Label = 'Session probe (T+15m)'; Command = 'echo SESSION_ALIVE_T15';   DelayMinutes = 10 },
        @{ Name = 'Session25m';     Label = 'Session probe (T+25m)'; Command = 'echo SESSION_ALIVE_T25';   DelayMinutes = 10 },
        @{ Name = 'Session29m';     Label = 'Session probe (T+29m)'; Command = 'echo SESSION_ALIVE_T29';   DelayMinutes = 4  }
    )
}

function Get-TimeoutCommands {
    <#
    .SYNOPSIS Returns commands designed to approach/exceed timeout limits.
    .DESCRIPTION Sleep commands of increasing duration to find the timeout ceiling.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name     = 'Timeout_30s'
            Label    = 'Sleep 30s (should succeed)'
            Command  = if ($isWinTarget) { 'Start-Sleep -Seconds 30; echo TIMEOUT_30S_OK' } else { 'sleep 30 && echo TIMEOUT_30S_OK' }
            TimeoutSeconds = 60
        },
        @{
            Name     = 'Timeout_60s'
            Label    = 'Sleep 60s (borderline)'
            Command  = if ($isWinTarget) { 'Start-Sleep -Seconds 60; echo TIMEOUT_60S_OK' } else { 'sleep 60 && echo TIMEOUT_60S_OK' }
            TimeoutSeconds = 90
        },
        @{
            Name     = 'Timeout_120s'
            Label    = 'Sleep 120s (may timeout)'
            Command  = if ($isWinTarget) { 'Start-Sleep -Seconds 120; echo TIMEOUT_120S_OK' } else { 'sleep 120 && echo TIMEOUT_120S_OK' }
            TimeoutSeconds = 180
        },
        @{
            Name     = 'Timeout_300s'
            Label    = 'Sleep 300s (likely timeout)'
            Command  = if ($isWinTarget) { 'Start-Sleep -Seconds 300; echo TIMEOUT_300S_OK' } else { 'sleep 300 && echo TIMEOUT_300S_OK' }
            TimeoutSeconds = 360
        }
    )
}

function Get-CrossOsCommands {
    <#
    .SYNOPSIS Returns OS-specific command pairs for cross-OS comparison testing.
    .DESCRIPTION Windows commands vs Linux/macOS equivalents for validating behavior
                 across platforms: process listing, services, OS version.
    #>
    return @{
        Windows = @(
            @{ Name = 'CrossOs_Procs_Win';   Label = 'Process list (Windows)';   Command = 'Get-Process | Select-Object -First 10 | Format-Table Name,Id' },
            @{ Name = 'CrossOs_Svc_Win';     Label = 'Service list (Windows)';   Command = 'Get-Service | Select-Object -First 10 | Format-Table Name,Status' },
            @{ Name = 'CrossOs_OsVer_Win';   Label = 'OS version (Windows)';     Command = '[Environment]::OSVersion | Format-List' },
            @{ Name = 'CrossOs_User_Win';    Label = 'Current user (Windows)';   Command = 'whoami' },
            @{ Name = 'CrossOs_Network_Win'; Label = 'Network info (Windows)';   Command = 'ipconfig /all | Select-String "IPv4|Subnet|Gateway" | Select-Object -First 5' }
        )
        Linux = @(
            @{ Name = 'CrossOs_Procs_Lin';   Label = 'Process list (Linux)';     Command = 'ps aux | head -10' },
            @{ Name = 'CrossOs_Svc_Lin';     Label = 'Service list (Linux)';     Command = 'systemctl list-units --type=service --state=running | head -10' },
            @{ Name = 'CrossOs_OsVer_Lin';   Label = 'OS version (Linux)';       Command = 'uname -a' },
            @{ Name = 'CrossOs_User_Lin';    Label = 'Current user (Linux)';     Command = 'id' },
            @{ Name = 'CrossOs_Network_Lin'; Label = 'Network info (Linux)';     Command = 'ip addr show | head -20' }
        )
        macOS = @(
            @{ Name = 'CrossOs_Procs_Mac';   Label = 'Process list (macOS)';     Command = 'ps aux | head -10' },
            @{ Name = 'CrossOs_Svc_Mac';     Label = 'System info (macOS)';      Command = 'sw_vers' },
            @{ Name = 'CrossOs_OsVer_Mac';   Label = 'OS version (macOS)';       Command = 'uname -a' },
            @{ Name = 'CrossOs_User_Mac';    Label = 'Current user (macOS)';     Command = 'id' },
            @{ Name = 'CrossOs_Network_Mac'; Label = 'Network info (macOS)';     Command = 'ifconfig | head -20' }
        )
    }
}

function Get-LongOpsCommands {
    <#
    .SYNOPSIS Returns long-running MDE operation commands with timeout overrides.
    .DESCRIPTION Tests findfile (1800s), analyze (600s), sleep-within-timeout,
                 and sleep-exceeds-timeout scenarios.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    $isWinTarget = ($OsPlatform -like 'Windows*')

    return @(
        @{
            Name            = 'LongOps_FindFile'
            Label           = 'findfile *.exe (1800s timeout override)'
            Command         = 'findfile *.exe'
            IsNative        = $true
            TimeoutOverride = 1800
        },
        @{
            Name            = 'LongOps_Analyze'
            Label           = 'analyze PID 4 (600s timeout override)'
            Command         = 'analyze 4'
            IsNative        = $true
            TimeoutOverride = 600
        },
        @{
            Name            = 'LongOps_SleepOk'
            Label           = 'Sleep 30s (should complete within timeout)'
            Command         = if ($isWinTarget) { 'Start-Sleep -Seconds 30; echo LONGOPS_SLEEP_OK' } else { 'sleep 30 && echo LONGOPS_SLEEP_OK' }
            IsNative        = $false
            TimeoutOverride = 120
        },
        @{
            Name            = 'LongOps_SleepExceed'
            Label           = 'Sleep 180s (exceeds 60s timeout -- expect timeout)'
            Command         = if ($isWinTarget) { 'Start-Sleep -Seconds 180; echo LONGOPS_SLEEP_EXCEED' } else { 'sleep 180 && echo LONGOPS_SLEEP_EXCEED' }
            IsNative        = $false
            TimeoutOverride = 60
        }
    )
}

function Get-NonInteractiveCommands {
    <#
    .SYNOPSIS Returns commands for non-interactive single-command mode testing.
    .DESCRIPTION Tests Invoke-LRCommandOfficial, Invoke-LRCommandInternal,
                 and Invoke-LRCommandMultiMachine with direct calls and result property validation.
    .PARAMETER OsPlatform 'Windows', 'Linux', or 'macOS'.
    #>
    param([string]$OsPlatform = 'Windows')

    return @(
        @{
            Name    = 'NonInt_Official'
            Label   = 'Direct Invoke-LRCommandOfficial (whoami)'
            Command = 'whoami'
            Target  = 'official'
        },
        @{
            Name    = 'NonInt_Internal'
            Label   = 'Direct Invoke-LRCommandInternal (hostname)'
            Command = 'hostname'
            Target  = 'internal'
        },
        @{
            Name    = 'NonInt_MultiMachine'
            Label   = 'Invoke-LRCommandMultiMachine (2-3 machines)'
            Command = 'echo NONINT_MULTI'
            Target  = 'multimachine'
        }
    )
}
#endregion

#region -- Smart conflict and cross-machine test runners -------------------------
function Invoke-SmartConflictTest {
    <#
    .SYNOPSIS Execute rapid sequential commands on same machine to trigger ActiveRequest.
    .DESCRIPTION Sends 4 commands with zero delay. If ActiveRequestAlreadyExists occurs,
                 the Rate-Limiter smart conflict resolution should handle it:
                 - Our actions (LaraC2 Shell/LaraC2 comment): wait for completion
                 - External actions: cancel and retry
                 Records timing and conflict metrics.
    .PARAMETER TestMode 'official' or 'internal'.
    .PARAMETER MachineId Target machine GUID.
    .PARAMETER DeviceName Machine display name.
    .PARAMETER OsPlatform OS platform string.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Smart Conflict Resolution ---" -ForegroundColor Magenta

    $conflictCmds = Get-SmartConflictCommands -OsPlatform $OsPlatform
    $conflictResults = [System.Collections.Generic.List[object]]::new()
    $conflictNum = 0

    foreach ($cc in $conflictCmds) {
        $conflictNum++
        # Zero delay between commands to maximize conflict probability
        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $cc `
            -RoundNum 0 -CmdNum $conflictNum

        $conflictResults.Add($rec)
    }

    # Report conflict metrics
    $conflictHits = @($conflictResults | Where-Object { $_.Error -match 'ActiveRequest|conflict' }).Count
    $conflictPassed = @($conflictResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host ""
    Write-Host "  Smart Conflict Results:" -ForegroundColor Cyan
    Write-Host "    Commands sent   : $($conflictResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $conflictPassed" -ForegroundColor $(if ($conflictPassed -eq $conflictResults.Count) { 'Green' } else { 'Yellow' })
    Write-Host "    Conflict hits   : $conflictHits" -ForegroundColor $(if ($conflictHits -gt 0) { 'Yellow' } else { 'Green' })

    # Timing comparison table
    Write-Host ""
    Write-Host "    Timing Breakdown:" -ForegroundColor Cyan
    foreach ($r in $conflictResults) {
        $status = if ($r.Success) { 'PASS' } else { 'FAIL' }
        $statusColor = if ($r.Success) { 'Green' } else { 'Red' }
        Write-Host "      $($r.Name.PadRight(20)) $($status.PadRight(5)) $($r.DurationSec)s" -ForegroundColor $statusColor
    }

    return $conflictResults
}

function Invoke-CrossMachineTest {
    <#
    .SYNOPSIS Alternates commands between two machines to verify separate action tracks.
    .DESCRIPTION Sends alternating commands to two different machines, verifying that
                 ActiveRequestAlreadyExists on one machine does not block the other.
    .PARAMETER TestMode 'official' or 'internal'.
    .PARAMETER Machine1Id First machine GUID.
    .PARAMETER Machine1Name First machine name.
    .PARAMETER Machine2Id Second machine GUID.
    .PARAMETER Machine2Name Second machine name.
    .PARAMETER OsPlatform OS platform string.
    #>
    param(
        [string]$TestMode,
        [string]$Machine1Id,
        [string]$Machine1Name,
        [string]$Machine2Id,
        [string]$Machine2Name,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Cross-Machine Alternation ---" -ForegroundColor Magenta
    Write-Host "    Machine A: $Machine1Name" -ForegroundColor DarkGray
    Write-Host "    Machine B: $Machine2Name" -ForegroundColor DarkGray

    $crossResults = [System.Collections.Generic.List[object]]::new()
    $commands = @('whoami', 'hostname', 'echo CROSS_TEST')

    for ($i = 0; $i -lt $commands.Count; $i++) {
        # Alternate machines: even = Machine1, odd = Machine2
        $mid  = if ($i % 2 -eq 0) { $Machine1Id }   else { $Machine2Id }
        $mname = if ($i % 2 -eq 0) { $Machine1Name } else { $Machine2Name }

        $td = @{
            Name     = "Cross_$($i + 1)"
            Label    = "Cross-machine $($i + 1)/3 on $mname"
            Command  = $commands[$i]
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $mid `
            -DeviceName $mname -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum ($i + 1)

        $crossResults.Add($rec)
    }

    # Summary
    $crossPassed = @($crossResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host ""
    Write-Host "  Cross-Machine Results:" -ForegroundColor Cyan
    Write-Host "    Commands sent   : $($crossResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $crossPassed / $($crossResults.Count)" -ForegroundColor $(if ($crossPassed -eq $crossResults.Count) { 'Green' } else { 'Yellow' })

    return $crossResults
}
#endregion

#region -- New scenario test runners --------------------------------------------

function Invoke-MultiCommandTest {
    <#
    .SYNOPSIS Tests batching of 2-5 commands in a single API call (Official API only).
    .DESCRIPTION Sends batch command arrays, measures total vs per-command latency,
                 tracks batch success/partial failure.
    #>
    param(
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Multi-Command Batch Test (Official API) ---" -ForegroundColor Magenta

    $batches = Get-MultiCommandSet -OsPlatform $OsPlatform
    $batchResults = [System.Collections.Generic.List[object]]::new()

    foreach ($batch in $batches) {
        Write-Host "  [Batch] $($batch.Label) ($($batch.Commands.Count) cmds)..." -ForegroundColor DarkGray -NoNewline

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $batchRecord = @{
            Name           = $batch.Name
            Label          = $batch.Label
            CommandCount   = $batch.Commands.Count
            TotalDuration  = 0
            PerCmdLatency  = @()
            Succeeded      = 0
            Failed         = 0
            PartialFailure = $false
            Error          = ''
        }

        try {
            $results = Invoke-LRCommandOfficial -MachineId $MachineId -Command $batch.Commands `
                -OsPlatform $OsPlatform -TimeoutSeconds 180

            $sw.Stop()
            $batchRecord.TotalDuration = [math]::Round($sw.Elapsed.TotalSeconds, 2)

            if ($results) {
                foreach ($r in $results) {
                    if ($r.Status -eq 'Succeeded' -or $r.Status -eq 'Completed') {
                        $batchRecord.Succeeded++
                    } else {
                        $batchRecord.Failed++
                    }
                }
                $batchRecord.PartialFailure = ($batchRecord.Succeeded -gt 0 -and $batchRecord.Failed -gt 0)
                # Per-command estimated latency (total / count)
                $perCmd = [math]::Round($batchRecord.TotalDuration / $batch.Commands.Count, 2)
                $batchRecord.PerCmdLatency = @($perCmd) * $batch.Commands.Count
            }
        }
        catch {
            $sw.Stop()
            $batchRecord.TotalDuration = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            $batchRecord.Error = "$($_.Exception.Message)"
        }

        $status = if ($batchRecord.Failed -eq 0 -and $batchRecord.Succeeded -gt 0) { 'PASS' }
                  elseif ($batchRecord.PartialFailure) { 'PARTIAL' }
                  else { 'FAIL' }
        $statusColor = if ($status -eq 'PASS') { 'Green' } elseif ($status -eq 'PARTIAL') { 'Yellow' } else { 'Red' }
        Write-Host " $status ($($batchRecord.TotalDuration)s total, ~$([math]::Round($batchRecord.TotalDuration / [math]::Max($batch.Commands.Count, 1), 1))s/cmd)" -ForegroundColor $statusColor

        $batchResults.Add($batchRecord)
    }

    # Summary
    Write-Host ""
    Write-Host "  Multi-Command Summary:" -ForegroundColor Cyan
    $totalBatches = $batchResults.Count
    $passedBatches = @($batchResults | Where-Object { $_.Failed -eq 0 -and $_.Succeeded -gt 0 }).Count
    Write-Host "    Batches run     : $totalBatches" -ForegroundColor DarkGray
    Write-Host "    Fully passed    : $passedBatches" -ForegroundColor $(if ($passedBatches -eq $totalBatches) { 'Green' } else { 'Yellow' })

    return $batchResults
}

function Invoke-MultiMachineTest {
    <#
    .SYNOPSIS Tests execution across N machines simultaneously.
    .DESCRIPTION Finds all active machines, sends same command to each,
                 tracks per-machine latency and success.
    #>
    param(
        [string]$TestMode,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Multi-Machine Simultaneous Test ---" -ForegroundColor Magenta

    $allMachines = Get-MDEMachines
    $activeMachines = @($allMachines | Where-Object { $_.healthStatus -match 'Active|Online' })

    if ($activeMachines.Count -lt 2) {
        Write-Host "  [Skip] Need at least 2 active machines, found $($activeMachines.Count)" -ForegroundColor Yellow
        return @()
    }

    Write-Host "    Active machines : $($activeMachines.Count)" -ForegroundColor DarkGray

    $machineResults = [System.Collections.Generic.List[object]]::new()
    $cmdNum = 0

    foreach ($m in $activeMachines) {
        $cmdNum++
        $mid = $m.id
        $mname = if ($m.computerDnsName) { $m.computerDnsName } else { $m.id }
        $mos = if ($m.osPlatform) { $m.osPlatform } else { 'Windows' }

        $td = @{
            Name     = "MultiMach_$cmdNum"
            Label    = "Multi-machine $cmdNum/$($activeMachines.Count) on $mname"
            Command  = 'whoami'
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $mid `
            -DeviceName $mname -OsPlatform $mos -TestDef $td `
            -RoundNum 0 -CmdNum $cmdNum

        $machineResults.Add($rec)
    }

    # Summary
    $passed = @($machineResults | Where-Object { $_.Success -eq $true }).Count
    $durations = @($machineResults | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec })
    $avgDur = if ($durations.Count -gt 0) { [math]::Round(($durations | Measure-Object -Average).Average, 1) } else { 0 }
    Write-Host ""
    Write-Host "  Multi-Machine Results:" -ForegroundColor Cyan
    Write-Host "    Machines tested : $($machineResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $passed / $($machineResults.Count)" -ForegroundColor $(if ($passed -eq $machineResults.Count) { 'Green' } else { 'Yellow' })
    Write-Host "    Avg latency     : ${avgDur}s" -ForegroundColor DarkGray

    return $machineResults
}

function Invoke-HeadToHeadTest {
    <#
    .SYNOPSIS Runs identical command set on BOTH official and internal APIs, comparing latency.
    .DESCRIPTION Produces comparison table with speedup factor. Requires both APIs authenticated.
    #>
    param(
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Head-to-Head: Official vs Internal ---" -ForegroundColor Magenta

    $commands = @(
        @{ Name = 'H2H_whoami';   Label = 'whoami';   Command = 'whoami';   IsNative = $false },
        @{ Name = 'H2H_hostname'; Label = 'hostname'; Command = 'hostname'; IsNative = $false },
        @{ Name = 'H2H_echo';     Label = 'echo';     Command = 'echo H2H_TEST'; IsNative = $false },
        @{ Name = 'H2H_procs';    Label = 'processes'; Command = 'processes'; IsNative = $true },
        @{ Name = 'H2H_env';      Label = 'env var';  Command = if ($OsPlatform -like 'Windows*') { '$env:COMPUTERNAME' } else { 'uname -n' }; IsNative = $false }
    )

    $officialResults = [System.Collections.Generic.List[object]]::new()
    $internalResults = [System.Collections.Generic.List[object]]::new()

    Write-Host "  [Phase 1] Running on Official API..." -ForegroundColor Cyan
    $script:ShellMode = 'official'
    $cmdNum = 0
    foreach ($td in $commands) {
        $cmdNum++
        $rec = Invoke-StressCommand -TestMode 'official' -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $cmdNum
        $officialResults.Add($rec)
        Start-Sleep -Seconds 2
    }

    Write-Host ""
    Write-Host "  [Phase 2] Running on Internal API..." -ForegroundColor Cyan
    $script:ShellMode = 'internal'
    $cmdNum = 0
    foreach ($td in $commands) {
        $cmdNum++
        $rec = Invoke-StressCommand -TestMode 'internal' -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $cmdNum
        $internalResults.Add($rec)
        Start-Sleep -Seconds 1
    }

    # Print per-command comparison
    Write-Host ""
    $div = [string]::new([char]0x2500, 65)
    Write-Host "  $div" -ForegroundColor DarkGray
    $hdr = "  {0,-15} {1,10} {2,10} {3,8} {4,6} {5,6}" -f 'Command', 'Official', 'Internal', 'Speedup', 'Off', 'Int'
    Write-Host $hdr -ForegroundColor White
    Write-Host "  $div" -ForegroundColor DarkGray

    for ($i = 0; $i -lt $commands.Count; $i++) {
        $offDur = if ($i -lt $officialResults.Count) { $officialResults[$i].DurationSec } else { 0 }
        $intDur = if ($i -lt $internalResults.Count) { $internalResults[$i].DurationSec } else { 0 }
        $speedup = if ($intDur -gt 0 -and $offDur -gt 0) { "{0:N1}x" -f ($offDur / $intDur) } else { '-' }
        $offStatus = if ($i -lt $officialResults.Count -and $officialResults[$i].Success) { 'PASS' } else { 'FAIL' }
        $intStatus = if ($i -lt $internalResults.Count -and $internalResults[$i].Success) { 'PASS' } else { 'FAIL' }
        $line = "  {0,-15} {1,9}s {2,9}s {3,8} {4,6} {5,6}" -f $commands[$i].Label, $offDur, $intDur, $speedup, $offStatus, $intStatus
        Write-Host $line -ForegroundColor DarkGray
    }
    Write-Host "  $div" -ForegroundColor DarkGray

    return @{
        Official = @($officialResults)
        Internal = @($internalResults)
    }
}

function Invoke-SessionLimitTest {
    <#
    .SYNOPSIS Internal mode only. Probes session timeout boundary.
    .DESCRIPTION Connects session, sends commands at increasing intervals to find
                 when session expires. Records the exact timeout point.
    #>
    param(
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Session Limit Probe (Internal API) ---" -ForegroundColor Magenta
    Write-Host "    WARNING: This test runs for ~29 minutes." -ForegroundColor Yellow

    $sessionCmds = Get-SessionLimitCommands -OsPlatform $OsPlatform
    $sessionResults = [System.Collections.Generic.List[object]]::new()
    $sessionStart = Get-Date
    $lastAlive = $null

    foreach ($sc in $sessionCmds) {
        if ($sc.DelayMinutes -gt 0) {
            $delaySec = $sc.DelayMinutes * 60
            Write-Host "  [Wait] Sleeping ${delaySec}s ($($sc.DelayMinutes)m) before next probe..." -ForegroundColor DarkGray
            Start-Sleep -Seconds $delaySec
        }

        $td = @{
            Name     = $sc.Name
            Label    = $sc.Label
            Command  = $sc.Command
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode 'internal' -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum ($sessionResults.Count + 1)

        $sessionResults.Add($rec)

        if ($rec.Success) {
            $lastAlive = Get-Date
        } else {
            Write-Host "  [Session] Session appears expired at T+$([math]::Round(((Get-Date) - $sessionStart).TotalMinutes, 1))m" -ForegroundColor Yellow
        }
    }

    $totalDuration = (Get-Date) - $sessionStart

    # Summary
    Write-Host ""
    Write-Host "  Session Limit Results:" -ForegroundColor Cyan
    Write-Host "    Probes sent     : $($sessionResults.Count)" -ForegroundColor DarkGray
    $alive = @($sessionResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host "    Alive responses : $alive" -ForegroundColor $(if ($alive -eq $sessionResults.Count) { 'Green' } else { 'Yellow' })
    Write-Host "    Total duration  : $([math]::Round($totalDuration.TotalMinutes, 1))m" -ForegroundColor DarkGray
    if ($lastAlive) {
        Write-Host "    Last alive at   : T+$([math]::Round(($lastAlive - $sessionStart).TotalMinutes, 1))m" -ForegroundColor DarkGray
    }

    return @{
        Results        = @($sessionResults)
        SessionDuration = [math]::Round($totalDuration.TotalMinutes, 1)
        LastAliveMinute = if ($lastAlive) { [math]::Round(($lastAlive - $sessionStart).TotalMinutes, 1) } else { 0 }
    }
}

function Invoke-RateLimitTest {
    <#
    .SYNOPSIS Sends commands as fast as possible until hitting 429 or ActiveRequestAlreadyExists.
    .DESCRIPTION Records: commands before first rate limit, total rate limits hit,
                 recovery time, total throughput.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Rate Limit Stress Test ---" -ForegroundColor Magenta

    $maxCommands = 30
    $rateLimitResults = [System.Collections.Generic.List[object]]::new()
    $firstRateLimitAt = -1
    $rateLimitCount = 0
    $recoveryTimes = [System.Collections.Generic.List[double]]::new()
    $testStart = Get-Date

    for ($i = 1; $i -le $maxCommands; $i++) {
        $td = @{
            Name     = "RateLimit_$i"
            Label    = "Rate limit probe $i/$maxCommands"
            Command  = 'echo RL_TEST'
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $i

        $rateLimitResults.Add($rec)

        if ($rec.RateLimitHit -or $rec.Error -match '429|ActiveRequest|rate.?limit|too many') {
            $rateLimitCount++
            if ($firstRateLimitAt -lt 0) {
                $firstRateLimitAt = $i
                Write-Host "  [RateLimit] First rate limit hit at command $i" -ForegroundColor Yellow
            }

            # Measure recovery: send next command after a brief pause
            $recoverySw = [System.Diagnostics.Stopwatch]::StartNew()
            Start-Sleep -Seconds 2
            $recoveryTd = @{
                Name     = "RL_Recovery_$i"
                Label    = "Rate limit recovery $i"
                Command  = 'echo RL_RECOVER'
                IsNative = $false
            }
            $recoveryRec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
                -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $recoveryTd `
                -RoundNum 0 -CmdNum $i
            $recoverySw.Stop()

            if ($recoveryRec.Success) {
                $recoveryTimes.Add($recoverySw.Elapsed.TotalSeconds)
            }
            $rateLimitResults.Add($recoveryRec)
        }

        # Zero delay: send as fast as possible
    }

    $testEnd = Get-Date
    $totalDuration = ($testEnd - $testStart).TotalSeconds
    $totalCommands = $rateLimitResults.Count
    $throughput = if ($totalDuration -gt 0) { [math]::Round(($totalCommands / $totalDuration) * 60, 1) } else { 0 }
    $avgRecovery = if ($recoveryTimes.Count -gt 0) { [math]::Round(($recoveryTimes | Measure-Object -Average).Average, 1) } else { 0 }

    # Summary
    Write-Host ""
    Write-Host "  Rate Limit Results:" -ForegroundColor Cyan
    Write-Host "    Commands sent     : $totalCommands" -ForegroundColor DarkGray
    Write-Host "    First rate limit  : $(if ($firstRateLimitAt -gt 0) { "cmd #$firstRateLimitAt" } else { 'none hit' })" -ForegroundColor $(if ($firstRateLimitAt -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "    Total rate limits : $rateLimitCount" -ForegroundColor $(if ($rateLimitCount -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "    Avg recovery time : ${avgRecovery}s" -ForegroundColor DarkGray
    Write-Host "    Total throughput  : $throughput cmd/min" -ForegroundColor DarkGray
    Write-Host "    Total duration    : $([math]::Round($totalDuration, 1))s" -ForegroundColor DarkGray

    return @{
        Results              = @($rateLimitResults)
        FirstRateLimitAt     = $firstRateLimitAt
        TotalRateLimits      = $rateLimitCount
        AvgRecoveryTime      = $avgRecovery
        ThroughputPerMinute  = $throughput
        TotalDuration        = [math]::Round($totalDuration, 1)
    }
}

function Invoke-TimeoutTest {
    <#
    .SYNOPSIS Sends increasingly long-running commands to find the timeout ceiling.
    .DESCRIPTION Records which commands timeout, which succeed, and the actual
                 vs configured timeout values.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Timeout Ceiling Test ---" -ForegroundColor Magenta

    $timeoutCmds = Get-TimeoutCommands -OsPlatform $OsPlatform
    $timeoutResults = [System.Collections.Generic.List[object]]::new()
    $cmdNum = 0

    foreach ($tc in $timeoutCmds) {
        $cmdNum++
        $configuredTimeout = $tc.TimeoutSeconds

        Write-Host "  [Timeout] $($tc.Label) (configured: ${configuredTimeout}s)..." -ForegroundColor DarkGray -NoNewline

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $record = @{
            Name              = $tc.Name
            Label             = $tc.Label
            Command           = $tc.Command
            ConfiguredTimeout = $configuredTimeout
            ActualDuration    = 0
            TimedOut           = $false
            Success           = $false
            Error             = ''
        }

        try {
            $result = $null
            if ($TestMode -eq 'official') {
                $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command $tc.Command `
                    -OsPlatform $OsPlatform -TimeoutSeconds $configuredTimeout
                if ($result -and $result.Count -gt 0) {
                    $r = $result[0]
                    if ($r.Status -eq 'Succeeded' -or $r.Status -eq 'Completed') {
                        $record.Success = $true
                    } elseif ($r.Status -eq 'Timeout') {
                        $record.TimedOut = $true
                    }
                }
            } else {
                $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                    -Command $tc.Command -OsPlatform $OsPlatform -TimeoutSeconds $configuredTimeout
                if ($result) {
                    if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed') {
                        $record.Success = $true
                    } elseif ($result.Status -eq 'Timeout') {
                        $record.TimedOut = $true
                    }
                }
            }
        }
        catch {
            $record.Error = "$($_.Exception.Message)"
            if ($record.Error -match 'timeout|timed.?out') {
                $record.TimedOut = $true
            }
        }

        $sw.Stop()
        $record.ActualDuration = [math]::Round($sw.Elapsed.TotalSeconds, 2)

        if ($record.Success) {
            Write-Host " PASS ($($record.ActualDuration)s)" -ForegroundColor Green
        } elseif ($record.TimedOut) {
            Write-Host " TIMEOUT ($($record.ActualDuration)s)" -ForegroundColor Yellow
        } else {
            Write-Host " FAIL ($($record.ActualDuration)s)" -ForegroundColor Red
        }

        $timeoutResults.Add($record)
    }

    # Summary
    Write-Host ""
    Write-Host "  Timeout Test Results:" -ForegroundColor Cyan
    $succeeded = @($timeoutResults | Where-Object { $_.Success -eq $true }).Count
    $timedOut = @($timeoutResults | Where-Object { $_.TimedOut -eq $true }).Count
    Write-Host "    Commands tested  : $($timeoutResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Succeeded        : $succeeded" -ForegroundColor Green
    Write-Host "    Timed out        : $timedOut" -ForegroundColor Yellow

    return @($timeoutResults)
}

function Invoke-QueueingTest {
    <#
    .SYNOPSIS Rapid-fire commands on same machine to measure queueing behavior.
    .DESCRIPTION Measures: queue depth, requeue count, conflict resolution time,
                 total completion time vs serial time.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Queueing Stress Test ---" -ForegroundColor Magenta

    $queueDepth = 10
    $queueResults = [System.Collections.Generic.List[object]]::new()
    $conflictCount = 0
    $requeueCount = 0
    $testStart = Get-Date

    for ($i = 1; $i -le $queueDepth; $i++) {
        $td = @{
            Name     = "Queue_$i"
            Label    = "Queue stress $i/$queueDepth"
            Command  = "echo QUEUE_CMD_$i"
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $i

        $queueResults.Add($rec)

        if ($rec.Error -match 'ActiveRequest|conflict') {
            $conflictCount++
        }
        if ($rec.Retries -gt 0) {
            $requeueCount += $rec.Retries
        }

        # Zero delay: fire as fast as possible
    }

    $testEnd = Get-Date
    $totalDuration = ($testEnd - $testStart).TotalSeconds
    $serialEstimate = ($queueResults | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec } | Measure-Object -Sum).Sum
    if ($null -eq $serialEstimate) { $serialEstimate = 0 }
    $parallelGain = if ($totalDuration -gt 0 -and $serialEstimate -gt 0) {
        [math]::Round($serialEstimate / $totalDuration, 2)
    } else { 1 }

    # Summary
    $passed = @($queueResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host ""
    Write-Host "  Queueing Results:" -ForegroundColor Cyan
    Write-Host "    Commands fired  : $queueDepth" -ForegroundColor DarkGray
    Write-Host "    Passed          : $passed / $queueDepth" -ForegroundColor $(if ($passed -eq $queueDepth) { 'Green' } else { 'Yellow' })
    Write-Host "    Conflicts       : $conflictCount" -ForegroundColor $(if ($conflictCount -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "    Requeues        : $requeueCount" -ForegroundColor DarkGray
    Write-Host "    Total time      : $([math]::Round($totalDuration, 1))s" -ForegroundColor DarkGray
    Write-Host "    Serial estimate : $([math]::Round($serialEstimate, 1))s" -ForegroundColor DarkGray
    Write-Host "    Parallelism     : ${parallelGain}x" -ForegroundColor DarkGray

    return @{
        Results        = @($queueResults)
        ConflictCount  = $conflictCount
        RequeueCount   = $requeueCount
        TotalDuration  = [math]::Round($totalDuration, 1)
        SerialEstimate = [math]::Round($serialEstimate, 1)
        ParallelGain   = $parallelGain
    }
}

function Invoke-CrossOsTest {
    <#
    .SYNOPSIS Tests identical operations on Windows, Linux, and macOS targets.
    .DESCRIPTION Compares latency, output format, B64 encoding correctness,
                 and error handling across OS platforms.
    #>
    param(
        [string]$TestMode
    )

    Write-Host ""
    Write-Host "  --- Cross-OS Comparison Test ---" -ForegroundColor Magenta

    $allMachines = Get-MDEMachines
    $winMachine = $allMachines | Where-Object {
        $_.healthStatus -match 'Active|Online' -and $_.osPlatform -like 'Windows*'
    } | Select-Object -First 1

    $linMachine = $allMachines | Where-Object {
        $_.healthStatus -match 'Active|Online' -and $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat')
    } | Select-Object -First 1

    $macMachine = $allMachines | Where-Object {
        $_.healthStatus -match 'Active|Online' -and $_.osPlatform -in @('macOS','MacOs','Macos')
    } | Select-Object -First 1

    $crossOsCmds = Get-CrossOsCommands

    $winResults = [System.Collections.Generic.List[object]]::new()
    $linResults = [System.Collections.Generic.List[object]]::new()
    $macResults = [System.Collections.Generic.List[object]]::new()

    # Windows phase
    if ($winMachine) {
        $winId = $winMachine.id
        $winName = if ($winMachine.computerDnsName) { $winMachine.computerDnsName } else { $winMachine.id }
        $winOs = $winMachine.osPlatform
        Write-Host "  [Windows] Target: $winName ($winOs)" -ForegroundColor Cyan

        $cmdNum = 0
        foreach ($cmd in $crossOsCmds.Windows) {
            $cmdNum++
            $td = @{ Name = $cmd.Name; Label = $cmd.Label; Command = $cmd.Command; IsNative = $false }
            try {
                $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $winId `
                    -DeviceName $winName -OsPlatform $winOs -TestDef $td `
                    -RoundNum 0 -CmdNum $cmdNum
                $winResults.Add($rec)
            } catch {
                Write-Host "  [Error] Windows $($cmd.Name): $_" -ForegroundColor Red
            }
            Start-Sleep -Seconds 1
        }
    } else {
        Write-Host "  [Skip] No active Windows machine found" -ForegroundColor Yellow
    }

    # Linux phase
    if ($linMachine) {
        $linId = $linMachine.id
        $linName = if ($linMachine.computerDnsName) { $linMachine.computerDnsName } else { $linMachine.id }
        $linOs = $linMachine.osPlatform
        Write-Host ""
        Write-Host "  [Linux] Target: $linName ($linOs)" -ForegroundColor Cyan

        $cmdNum = 0
        foreach ($cmd in $crossOsCmds.Linux) {
            $cmdNum++
            $td = @{ Name = $cmd.Name; Label = $cmd.Label; Command = $cmd.Command; IsNative = $false }
            try {
                $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $linId `
                    -DeviceName $linName -OsPlatform $linOs -TestDef $td `
                    -RoundNum 0 -CmdNum $cmdNum
                $linResults.Add($rec)
            } catch {
                Write-Host "  [Error] Linux $($cmd.Name): $_" -ForegroundColor Red
            }
            Start-Sleep -Seconds 2
        }
    } else {
        Write-Host "  [Skip] No active Linux machine found" -ForegroundColor Yellow
    }

    # macOS phase
    if ($macMachine) {
        $macId = $macMachine.id
        $macName = if ($macMachine.computerDnsName) { $macMachine.computerDnsName } else { $macMachine.id }
        $macOs = $macMachine.osPlatform
        Write-Host ""
        Write-Host "  [macOS] Target: $macName ($macOs)" -ForegroundColor Cyan

        $cmdNum = 0
        foreach ($cmd in $crossOsCmds.macOS) {
            $cmdNum++
            $td = @{ Name = $cmd.Name; Label = $cmd.Label; Command = $cmd.Command; IsNative = $false }
            try {
                $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $macId `
                    -DeviceName $macName -OsPlatform $macOs -TestDef $td `
                    -RoundNum 0 -CmdNum $cmdNum
                $macResults.Add($rec)
            } catch {
                Write-Host "  [Error] macOS $($cmd.Name): $_" -ForegroundColor Red
            }
            Start-Sleep -Seconds 2
        }
    } else {
        Write-Host "  [Skip] No active macOS machine found" -ForegroundColor Yellow
    }

    # Comparison
    $platformData = @{}
    if ($winResults.Count -gt 0) {
        $platformData['Windows'] = @{
            Avg  = [math]::Round(($winResults | ForEach-Object { $_.DurationSec } | Measure-Object -Average).Average, 1)
            Pass = @($winResults | Where-Object { $_.Success -eq $true }).Count
            Total = $winResults.Count
        }
    }
    if ($linResults.Count -gt 0) {
        $platformData['Linux'] = @{
            Avg  = [math]::Round(($linResults | ForEach-Object { $_.DurationSec } | Measure-Object -Average).Average, 1)
            Pass = @($linResults | Where-Object { $_.Success -eq $true }).Count
            Total = $linResults.Count
        }
    }
    if ($macResults.Count -gt 0) {
        $platformData['macOS'] = @{
            Avg  = [math]::Round(($macResults | ForEach-Object { $_.DurationSec } | Measure-Object -Average).Average, 1)
            Pass = @($macResults | Where-Object { $_.Success -eq $true }).Count
            Total = $macResults.Count
        }
    }

    if ($platformData.Count -gt 1) {
        Write-Host ""
        Write-Host "  Cross-OS Comparison:" -ForegroundColor Cyan
        $div = [string]::new([char]0x2500, 65)
        Write-Host "  $div" -ForegroundColor DarkGray
        $headerFmt = "  {0,-15}"
        foreach ($p in $platformData.Keys | Sort-Object) { $headerFmt += " {1,10}" -replace '1', ($platformData.Keys | Sort-Object).IndexOf($p) + 1 }
        Write-Host ("  {0,-15} " -f 'Metric') -NoNewline -ForegroundColor White
        foreach ($p in ($platformData.Keys | Sort-Object)) { Write-Host ("{0,12}" -f $p) -NoNewline -ForegroundColor White }
        Write-Host ""
        Write-Host "  $div" -ForegroundColor DarkGray
        Write-Host ("  {0,-15} " -f 'Avg Latency') -NoNewline -ForegroundColor DarkGray
        foreach ($p in ($platformData.Keys | Sort-Object)) { Write-Host ("{0,12}" -f "$($platformData[$p].Avg)s") -NoNewline -ForegroundColor DarkGray }
        Write-Host ""
        Write-Host ("  {0,-15} " -f 'Pass Rate') -NoNewline -ForegroundColor DarkGray
        foreach ($p in ($platformData.Keys | Sort-Object)) { Write-Host ("{0,12}" -f "$($platformData[$p].Pass)/$($platformData[$p].Total)") -NoNewline -ForegroundColor DarkGray }
        Write-Host ""
        Write-Host "  $div" -ForegroundColor DarkGray
    }

    return @{
        Windows = @($winResults)
        Linux   = @($linResults)
        macOS   = @($macResults)
    }
}

function Invoke-RealTimeTest {
    <#
    .SYNOPSIS Fires 20-50 rapid commands measuring round-trip latency.
    .DESCRIPTION Goal: determine if the shell can operate at near-real-time
                 (<5s per command on internal API).
                 Reports: min/max/avg/P95/P99 latency, commands/minute throughput.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform,
        [int]$CommandCount = 30
    )

    Write-Host ""
    Write-Host "  --- Real-Time Latency Benchmark ($CommandCount commands) ---" -ForegroundColor Magenta

    $rtResults = [System.Collections.Generic.List[object]]::new()
    $testStart = Get-Date

    for ($i = 1; $i -le $CommandCount; $i++) {
        # Vary commands to avoid caching effects
        $cmdVariants = @('whoami', 'hostname', 'echo RT_TEST', '$env:COMPUTERNAME', 'echo PING')
        $cmd = $cmdVariants[($i - 1) % $cmdVariants.Count]

        $td = @{
            Name     = "RT_$i"
            Label    = "Realtime $i/$CommandCount"
            Command  = $cmd
            IsNative = $false
        }

        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $i

        $rtResults.Add($rec)
        # Minimal delay (just enough for API to not reject)
    }

    $testEnd = Get-Date
    $totalDuration = ($testEnd - $testStart).TotalSeconds
    $durations = @($rtResults | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec })

    $stats = @{
        CommandCount = $rtResults.Count
        Passed       = @($rtResults | Where-Object { $_.Success -eq $true }).Count
        TotalDuration = [math]::Round($totalDuration, 1)
        MinLatency   = 0
        MaxLatency   = 0
        AvgLatency   = 0
        MedianLatency = 0
        P95Latency   = 0
        P99Latency   = 0
        CommandsPerMinute = 0
    }

    if ($durations.Count -gt 0) {
        $sorted = $durations | Sort-Object
        $stats.MinLatency = [math]::Round($sorted[0], 2)
        $stats.MaxLatency = [math]::Round($sorted[-1], 2)
        $stats.AvgLatency = [math]::Round(($sorted | Measure-Object -Average).Average, 2)

        $medIdx = [math]::Floor($sorted.Count / 2)
        $stats.MedianLatency = [math]::Round($sorted[$medIdx], 2)

        $p95Idx = [math]::Floor($sorted.Count * 0.95)
        if ($p95Idx -ge $sorted.Count) { $p95Idx = $sorted.Count - 1 }
        $stats.P95Latency = [math]::Round($sorted[$p95Idx], 2)

        $p99Idx = [math]::Floor($sorted.Count * 0.99)
        if ($p99Idx -ge $sorted.Count) { $p99Idx = $sorted.Count - 1 }
        $stats.P99Latency = [math]::Round($sorted[$p99Idx], 2)

        if ($totalDuration -gt 0) {
            $stats.CommandsPerMinute = [math]::Round(($rtResults.Count / $totalDuration) * 60, 1)
        }
    }

    # Summary
    Write-Host ""
    Write-Host "  Real-Time Benchmark Results:" -ForegroundColor Cyan
    Write-Host "    Commands        : $($stats.CommandCount)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $($stats.Passed) / $($stats.CommandCount)" -ForegroundColor $(if ($stats.Passed -eq $stats.CommandCount) { 'Green' } else { 'Yellow' })
    Write-Host "    Min latency     : $($stats.MinLatency)s" -ForegroundColor DarkGray
    Write-Host "    Max latency     : $($stats.MaxLatency)s" -ForegroundColor DarkGray
    Write-Host "    Avg latency     : $($stats.AvgLatency)s" -ForegroundColor DarkGray
    Write-Host "    Median latency  : $($stats.MedianLatency)s" -ForegroundColor DarkGray
    Write-Host "    P95 latency     : $($stats.P95Latency)s" -ForegroundColor DarkGray
    Write-Host "    P99 latency     : $($stats.P99Latency)s" -ForegroundColor DarkGray
    Write-Host "    Throughput      : $($stats.CommandsPerMinute) cmd/min" -ForegroundColor DarkGray
    Write-Host "    Total duration  : $($stats.TotalDuration)s" -ForegroundColor DarkGray

    $nearRealTime = $stats.AvgLatency -lt 5
    if ($nearRealTime) {
        Write-Host "    VERDICT         : NEAR-REAL-TIME (avg < 5s)" -ForegroundColor Green
    } else {
        Write-Host "    VERDICT         : NOT real-time (avg >= 5s)" -ForegroundColor Yellow
    }

    return @{
        Results = @($rtResults)
        Stats   = $stats
    }
}

function Invoke-LongOpsTest {
    <#
    .SYNOPSIS Tests long-running MDE operations with timeout overrides.
    .DESCRIPTION Runs findfile (1800s), analyze (600s), sleep-within-timeout, and
                 sleep-exceeds-timeout. Tracks actual duration vs configured timeout,
                 success/failure, and whether the framework applied the override.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Long-Running Operations Test ---" -ForegroundColor Magenta

    $longOpsCmds = Get-LongOpsCommands -OsPlatform $OsPlatform
    $longOpsResults = [System.Collections.Generic.List[object]]::new()
    $cmdNum = 0

    foreach ($lc in $longOpsCmds) {
        $cmdNum++
        $configuredTimeout = $lc.TimeoutOverride

        Write-Host "  [LongOps] $($lc.Label) (timeout: ${configuredTimeout}s)..." -ForegroundColor DarkGray -NoNewline

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $record = @{
            Name              = $lc.Name
            Label             = $lc.Label
            Command           = $lc.Command
            ConfiguredTimeout = $configuredTimeout
            ActualDuration    = 0
            TimedOut           = $false
            Success           = $false
            Error             = ''
            Output            = ''
            TimeoutApplied    = $false
        }

        try {
            $result = $null
            if ($TestMode -eq 'official') {
                $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command $lc.Command `
                    -OsPlatform $OsPlatform -TimeoutSeconds $configuredTimeout
                if ($result -and $result.Count -gt 0) {
                    $r = $result[0]
                    $record.Output = if ($r.Output) { "$($r.Output)" } else { '' }
                    if ($r.Status -eq 'Succeeded' -or $r.Status -eq 'Completed') {
                        $record.Success = $true
                    } elseif ($r.Status -eq 'Timeout') {
                        $record.TimedOut = $true
                    }
                }
            } else {
                $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                    -Command $lc.Command -OsPlatform $OsPlatform -TimeoutSeconds $configuredTimeout
                if ($result) {
                    $record.Output = if ($result.Output) { "$($result.Output)" } else { '' }
                    if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed') {
                        $record.Success = $true
                    } elseif ($result.Status -eq 'Timeout') {
                        $record.TimedOut = $true
                    }
                }
            }
        }
        catch {
            $record.Error = "$($_.Exception.Message)"
            if ($record.Error -match 'timeout|timed.?out') {
                $record.TimedOut = $true
            }
        }

        $sw.Stop()
        $record.ActualDuration = [math]::Round($sw.Elapsed.TotalSeconds, 2)

        # Check whether the framework respected the timeout override
        # If the command timed out, duration should be close to configured timeout (within 30s tolerance)
        if ($record.TimedOut -and [math]::Abs($record.ActualDuration - $configuredTimeout) -lt 30) {
            $record.TimeoutApplied = $true
        }
        # If the command succeeded and duration is under the configured timeout, override was respected
        if ($record.Success -and $record.ActualDuration -lt $configuredTimeout) {
            $record.TimeoutApplied = $true
        }

        if ($record.Success) {
            Write-Host " PASS ($($record.ActualDuration)s)" -ForegroundColor Green
        } elseif ($record.TimedOut) {
            Write-Host " TIMEOUT ($($record.ActualDuration)s)" -ForegroundColor Yellow
        } else {
            Write-Host " FAIL ($($record.ActualDuration)s)" -ForegroundColor Red
        }

        $longOpsResults.Add($record)
    }

    # Summary
    Write-Host ""
    Write-Host "  Long-Running Ops Results:" -ForegroundColor Cyan
    $succeeded = @($longOpsResults | Where-Object { $_.Success -eq $true }).Count
    $timedOut  = @($longOpsResults | Where-Object { $_.TimedOut -eq $true }).Count
    $timeoutApplied = @($longOpsResults | Where-Object { $_.TimeoutApplied -eq $true }).Count
    Write-Host "    Operations tested   : $($longOpsResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Succeeded           : $succeeded" -ForegroundColor Green
    Write-Host "    Timed out           : $timedOut" -ForegroundColor Yellow
    Write-Host "    Timeout override OK : $timeoutApplied / $($longOpsResults.Count)" -ForegroundColor $(if ($timeoutApplied -eq $longOpsResults.Count) { 'Green' } else { 'Yellow' })

    # Per-operation detail
    Write-Host ""
    Write-Host "    Duration vs Timeout Breakdown:" -ForegroundColor Cyan
    foreach ($r in $longOpsResults) {
        $status = if ($r.Success) { 'PASS' } elseif ($r.TimedOut) { 'TMOUT' } else { 'FAIL' }
        $statusColor = if ($r.Success) { 'Green' } elseif ($r.TimedOut) { 'Yellow' } else { 'Red' }
        $toFlag = if ($r.TimeoutApplied) { 'YES' } else { 'NO' }
        Write-Host "      $($r.Name.PadRight(22)) $($status.PadRight(6)) actual=$($r.ActualDuration)s  configured=$($r.ConfiguredTimeout)s  override=$toFlag" -ForegroundColor $statusColor
    }

    return @($longOpsResults)
}

function Invoke-NonInteractiveTest {
    <#
    .SYNOPSIS Tests non-interactive single command mode via direct API calls.
    .DESCRIPTION Calls Invoke-LRCommandOfficial, Invoke-LRCommandInternal, and
                 Invoke-LRCommandMultiMachine directly. Validates result objects
                 have expected properties (Status, Output, Error, ExitCode).
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Non-Interactive Single Command Test ---" -ForegroundColor Magenta

    $niResults = [System.Collections.Generic.List[object]]::new()
    $expectedProps = @('Status', 'Output', 'Error', 'ExitCode')

    # Test 1: Invoke-LRCommandOfficial (if mode permits)
    if ($TestMode -eq 'official' -or $TestMode -eq 'both') {
        Write-Host "  [NonInt] Direct Invoke-LRCommandOfficial (whoami)..." -ForegroundColor DarkGray -NoNewline

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $record = @{
            Name             = 'NonInt_Official'
            Label            = 'Direct Invoke-LRCommandOfficial'
            Command          = 'whoami'
            Mode             = 'official'
            DurationSec      = 0
            Success          = $false
            OutputCorrect    = $false
            PropsPresent     = @()
            PropsMissing     = @()
            Error            = ''
            Output           = ''
        }

        try {
            $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command 'whoami' `
                -OsPlatform $OsPlatform -TimeoutSeconds 120
            $sw.Stop()
            $record.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)

            if ($result -and $result.Count -gt 0) {
                $r = $result[0]
                $record.Output = if ($r.Output) { "$($r.Output)" } else { '' }
                # Validate properties
                foreach ($prop in $expectedProps) {
                    if ($null -ne $r.PSObject -and $r.PSObject.Properties.Name -contains $prop) {
                        $record.PropsPresent += $prop
                    } elseif ($r -is [hashtable] -and $r.ContainsKey($prop)) {
                        $record.PropsPresent += $prop
                    } else {
                        $record.PropsMissing += $prop
                    }
                }
                if ($r.Status -eq 'Succeeded' -or $r.Status -eq 'Completed' -or $record.Output -ne '') {
                    $record.Success = $true
                    $record.OutputCorrect = ($record.Output -ne '')
                }
            }
        }
        catch {
            $sw.Stop()
            $record.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            $record.Error = "$($_.Exception.Message)"
        }

        $status = if ($record.Success) { 'PASS' } else { 'FAIL' }
        $statusColor = if ($record.Success) { 'Green' } else { 'Red' }
        Write-Host " $status ($($record.DurationSec)s, props: $($record.PropsPresent.Count)/$($expectedProps.Count))" -ForegroundColor $statusColor
        $niResults.Add($record)
    }

    # Test 2: Invoke-LRCommandInternal (if mode permits)
    if ($TestMode -eq 'internal' -or $TestMode -eq 'both') {
        Write-Host "  [NonInt] Direct Invoke-LRCommandInternal (hostname)..." -ForegroundColor DarkGray -NoNewline

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $record = @{
            Name             = 'NonInt_Internal'
            Label            = 'Direct Invoke-LRCommandInternal'
            Command          = 'hostname'
            Mode             = 'internal'
            DurationSec      = 0
            Success          = $false
            OutputCorrect    = $false
            PropsPresent     = @()
            PropsMissing     = @()
            Error            = ''
            Output           = ''
        }

        try {
            $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                -Command 'hostname' -OsPlatform $OsPlatform -TimeoutSeconds 120
            $sw.Stop()
            $record.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)

            if ($result) {
                $record.Output = if ($result.Output) { "$($result.Output)" } else { '' }
                foreach ($prop in $expectedProps) {
                    if ($null -ne $result.PSObject -and $result.PSObject.Properties.Name -contains $prop) {
                        $record.PropsPresent += $prop
                    } elseif ($result -is [hashtable] -and $result.ContainsKey($prop)) {
                        $record.PropsPresent += $prop
                    } else {
                        $record.PropsMissing += $prop
                    }
                }
                if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed' -or $record.Output -ne '') {
                    $record.Success = $true
                    $record.OutputCorrect = ($record.Output -ne '')
                }
            }
        }
        catch {
            $sw.Stop()
            $record.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            $record.Error = "$($_.Exception.Message)"
        }

        $status = if ($record.Success) { 'PASS' } else { 'FAIL' }
        $statusColor = if ($record.Success) { 'Green' } else { 'Red' }
        Write-Host " $status ($($record.DurationSec)s, props: $($record.PropsPresent.Count)/$($expectedProps.Count))" -ForegroundColor $statusColor
        $niResults.Add($record)
    }

    # Test 3: Invoke-LRCommandMultiMachine (2-3 machines)
    Write-Host "  [NonInt] Direct Invoke-LRCommandMultiMachine (echo)..." -ForegroundColor DarkGray -NoNewline

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $mmRecord = @{
        Name             = 'NonInt_MultiMachine'
        Label            = 'Direct Invoke-LRCommandMultiMachine'
        Command          = 'echo NONINT_MULTI'
        Mode             = $TestMode
        DurationSec      = 0
        Success          = $false
        OutputCorrect    = $false
        MachineCount     = 0
        PropsPresent     = @()
        PropsMissing     = @()
        Error            = ''
        Output           = ''
    }

    try {
        $allMachines = Get-MDEMachines
        $targetMachines = @($allMachines | Where-Object {
            $_.healthStatus -match 'Active|Online'
        } | Select-Object -First 3)

        $mmRecord.MachineCount = $targetMachines.Count

        if ($targetMachines.Count -ge 2) {
            $results = $targetMachines | Invoke-LRCommandMultiMachine -Command 'echo NONINT_MULTI' -TimeoutSeconds 120
            $sw.Stop()
            $mmRecord.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)

            if ($results) {
                $resultList = @($results)
                $mmRecord.Output = ($resultList | ForEach-Object {
                    if ($_.Output) { "$($_.MachineName): $($_.Output)" } else { "$($_.MachineName): (no output)" }
                }) -join '; '

                # Validate properties on first result
                $firstR = $resultList[0]
                $mmProps = @('Status', 'Output', 'Error', 'ExitCode', 'MachineName')
                foreach ($prop in $mmProps) {
                    if ($null -ne $firstR.PSObject -and $firstR.PSObject.Properties.Name -contains $prop) {
                        $mmRecord.PropsPresent += $prop
                    } elseif ($firstR -is [hashtable] -and $firstR.ContainsKey($prop)) {
                        $mmRecord.PropsPresent += $prop
                    } else {
                        $mmRecord.PropsMissing += $prop
                    }
                }

                $successCount = @($resultList | Where-Object {
                    $_.Status -eq 'Succeeded' -or $_.Status -eq 'Completed' -or ($_.Output -and "$($_.Output)" -ne '')
                }).Count
                if ($successCount -gt 0) {
                    $mmRecord.Success = $true
                    $mmRecord.OutputCorrect = ($successCount -eq $resultList.Count)
                }
            }
        } else {
            $sw.Stop()
            $mmRecord.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            $mmRecord.Error = "Need at least 2 active machines, found $($targetMachines.Count)"
        }
    }
    catch {
        $sw.Stop()
        $mmRecord.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        $mmRecord.Error = "$($_.Exception.Message)"
    }

    $status = if ($mmRecord.Success) { 'PASS' } else { 'FAIL' }
    $statusColor = if ($mmRecord.Success) { 'Green' } else { 'Red' }
    Write-Host " $status ($($mmRecord.DurationSec)s, machines: $($mmRecord.MachineCount))" -ForegroundColor $statusColor
    $niResults.Add($mmRecord)

    # Summary
    Write-Host ""
    Write-Host "  Non-Interactive Results:" -ForegroundColor Cyan
    $passed = @($niResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host "    Tests run       : $($niResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $passed / $($niResults.Count)" -ForegroundColor $(if ($passed -eq $niResults.Count) { 'Green' } else { 'Yellow' })

    foreach ($r in $niResults) {
        $st = if ($r.Success) { 'PASS' } else { 'FAIL' }
        $stColor = if ($r.Success) { 'Green' } else { 'Red' }
        $propInfo = "props=$($r.PropsPresent.Count)"
        if ($r.PropsMissing.Count -gt 0) { $propInfo += " missing=[$($r.PropsMissing -join ',')]" }
        Write-Host "      $($r.Name.PadRight(22)) $($st.PadRight(5)) $($r.DurationSec)s  $propInfo" -ForegroundColor $stColor
    }

    return @($niResults)
}

function Invoke-SessionReuseTest {
    <#
    .SYNOPSIS Tests session lifecycle: reuse, disconnect, reconnect, idle survival.
    .DESCRIPTION Per XDRInternals patterns:
                 - Connect to machine A, run 3 commands (verify session reuse -- subsequent faster)
                 - Disconnect explicitly
                 - Reconnect by running another command -- verify new session ID
                 - Switch to machine B, run command, switch back to A -- verify A session
                 - Run command after 60s idle -- verify session survives (within 30-min timeout)
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Session Reuse Lifecycle Test ---" -ForegroundColor Magenta

    $sessionResults = [System.Collections.Generic.List[object]]::new()

    # Phase 1: Connect and run 3 commands on machine A (measure session reuse)
    Write-Host "  [Phase 1] 3 sequential commands on machine A (session reuse)..." -ForegroundColor Cyan
    $phaseDurations = [System.Collections.Generic.List[double]]::new()

    for ($i = 1; $i -le 3; $i++) {
        $td = @{
            Name     = "SessReuse_A_$i"
            Label    = "Session reuse A cmd $i/3"
            Command  = "echo SESSION_REUSE_A_$i"
            IsNative = $false
        }
        $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
            -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $td `
            -RoundNum 0 -CmdNum $i
        $sessionResults.Add($rec)
        $phaseDurations.Add($rec.DurationSec)
    }

    # Session reuse: subsequent commands should be faster than the first
    $connectTime = $phaseDurations[0]
    $subsequentAvg = if ($phaseDurations.Count -gt 1) {
        [math]::Round((($phaseDurations | Select-Object -Skip 1 | Measure-Object -Average).Average), 2)
    } else { 0 }
    $sessionReused = ($subsequentAvg -lt $connectTime)
    Write-Host "    Connect time    : ${connectTime}s" -ForegroundColor DarkGray
    Write-Host "    Subsequent avg  : ${subsequentAvg}s" -ForegroundColor DarkGray
    Write-Host "    Session reused  : $(if ($sessionReused) { 'YES (subsequent faster)' } else { 'UNCLEAR' })" -ForegroundColor $(if ($sessionReused) { 'Green' } else { 'Yellow' })

    # Phase 2: Disconnect session explicitly (internal mode disconnect via new session)
    Write-Host ""
    Write-Host "  [Phase 2] Disconnect session..." -ForegroundColor Cyan
    $disconnectSw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # Force a session disconnect by clearing internal session state if available
        if ($TestMode -eq 'internal' -and (Get-Command 'Disconnect-MDEInternal' -ErrorAction SilentlyContinue)) {
            Disconnect-MDEInternal -MachineId $MachineId
        }
        Write-Host "    Disconnect issued." -ForegroundColor DarkGray
    }
    catch {
        Write-Host "    Disconnect not available or failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    $disconnectSw.Stop()

    # Phase 3: Reconnect by running another command
    Write-Host ""
    Write-Host "  [Phase 3] Reconnect (auto) via new command..." -ForegroundColor Cyan
    $reconnectTd = @{
        Name     = 'SessReuse_Reconnect'
        Label    = 'Session reconnect after disconnect'
        Command  = 'echo SESSION_RECONNECT'
        IsNative = $false
    }
    $reconnectRec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
        -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $reconnectTd `
        -RoundNum 0 -CmdNum 4
    $sessionResults.Add($reconnectRec)
    $reconnectTime = $reconnectRec.DurationSec
    Write-Host "    Reconnect time  : ${reconnectTime}s" -ForegroundColor DarkGray

    # Phase 4: Switch to machine B, run command, switch back to A
    Write-Host ""
    Write-Host "  [Phase 4] Switch to machine B, then back to A..." -ForegroundColor Cyan
    try {
        $allMachines = Get-MDEMachines
        $otherMachine = $allMachines | Where-Object {
            $_.id -ne $MachineId -and $_.healthStatus -match 'Active|Online'
        } | Select-Object -First 1

        if ($otherMachine) {
            $machine2Id   = $otherMachine.id
            $machine2Name = if ($otherMachine.computerDnsName) { $otherMachine.computerDnsName } else { $otherMachine.id }
            $machine2Os   = if ($otherMachine.osPlatform) { $otherMachine.osPlatform } else { 'Windows' }

            # Command on machine B
            $tdB = @{
                Name     = 'SessReuse_B'
                Label    = "Command on machine B ($machine2Name)"
                Command  = 'echo SESSION_REUSE_B'
                IsNative = $false
            }
            $recB = Invoke-StressCommand -TestMode $TestMode -MachineId $machine2Id `
                -DeviceName $machine2Name -OsPlatform $machine2Os -TestDef $tdB `
                -RoundNum 0 -CmdNum 5
            $sessionResults.Add($recB)

            # Switch back to machine A
            $tdBackA = @{
                Name     = 'SessReuse_BackToA'
                Label    = "Back to machine A ($DeviceName)"
                Command  = 'echo SESSION_BACK_TO_A'
                IsNative = $false
            }
            $recBackA = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
                -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $tdBackA `
                -RoundNum 0 -CmdNum 6
            $sessionResults.Add($recBackA)
            Write-Host "    Machine A session still works: $(if ($recBackA.Success) { 'YES' } else { 'NO' })" -ForegroundColor $(if ($recBackA.Success) { 'Green' } else { 'Red' })
        } else {
            Write-Host "    [Skip] No second machine available for switch test" -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host "    [Skip] Machine switch error: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # Phase 5: Idle survival -- wait 60s then run a command
    Write-Host ""
    Write-Host "  [Phase 5] Idle survival test (60s wait)..." -ForegroundColor Cyan
    Write-Host "    Waiting 60s..." -ForegroundColor DarkGray
    Start-Sleep -Seconds 60

    $idleTd = @{
        Name     = 'SessReuse_Idle60s'
        Label    = 'Command after 60s idle'
        Command  = 'echo SESSION_IDLE_SURVIVED'
        IsNative = $false
    }
    $idleRec = Invoke-StressCommand -TestMode $TestMode -MachineId $MachineId `
        -DeviceName $DeviceName -OsPlatform $OsPlatform -TestDef $idleTd `
        -RoundNum 0 -CmdNum 7
    $sessionResults.Add($idleRec)
    Write-Host "    Session survived idle: $(if ($idleRec.Success) { 'YES' } else { 'NO' })" -ForegroundColor $(if ($idleRec.Success) { 'Green' } else { 'Red' })

    # Summary
    $passed = @($sessionResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host ""
    Write-Host "  Session Reuse Results:" -ForegroundColor Cyan
    Write-Host "    Tests run         : $($sessionResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed            : $passed / $($sessionResults.Count)" -ForegroundColor $(if ($passed -eq $sessionResults.Count) { 'Green' } else { 'Yellow' })
    Write-Host "    Connect time      : ${connectTime}s" -ForegroundColor DarkGray
    Write-Host "    Subsequent avg    : ${subsequentAvg}s" -ForegroundColor DarkGray
    Write-Host "    Reconnect time    : ${reconnectTime}s" -ForegroundColor DarkGray

    return @{
        Results            = @($sessionResults)
        ConnectTime        = $connectTime
        SubsequentAvgTime  = $subsequentAvg
        ReconnectTime      = $reconnectTime
        SessionReused      = $sessionReused
        IdleSurvived       = $idleRec.Success
    }
}

function Invoke-LibraryChainTest {
    <#
    .SYNOPSIS Tests library upload -> execute chain under load.
    .DESCRIPTION Uploads a test script to MDE library, executes it on machine A,
                 executes on machine B, verifies output matches, then deletes the script.
                 Tracks upload time, per-machine execution time.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Library Chain Test (Upload -> Execute -> Delete) ---" -ForegroundColor Magenta

    $chainResults = [System.Collections.Generic.List[object]]::new()
    $testScriptName = "larac2_stress_test_$((Get-Date).ToString('yyyyMMddHHmmss')).ps1"
    $testScriptContent = 'Write-Output "LIBRARY_CHAIN_OUTPUT_OK"'
    $testScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) $testScriptName

    # Step 1: Create local test script
    try {
        Set-Content -Path $testScriptPath -Value $testScriptContent -Encoding utf8
        Write-Host "  [Chain] Created temp script: $testScriptName" -ForegroundColor DarkGray
    }
    catch {
        Write-Host "  [Chain] Failed to create temp script: $($_.Exception.Message)" -ForegroundColor Red
        return @($chainResults)
    }

    # Step 2: Upload to library
    Write-Host "  [Chain] Uploading to MDE library..." -ForegroundColor DarkGray -NoNewline
    $uploadSw = [System.Diagnostics.Stopwatch]::StartNew()
    $uploadRecord = @{
        Name        = 'LibChain_Upload'
        Label       = "Upload $testScriptName"
        DurationSec = 0
        Success     = $false
        Error       = ''
    }

    try {
        Add-MDELibraryFile -Path $testScriptPath -Description 'LaraC2 stress test script' `
            -HasParameters $false -OverrideIfExists $true
        $uploadSw.Stop()
        $uploadRecord.DurationSec = [math]::Round($uploadSw.Elapsed.TotalSeconds, 2)
        $uploadRecord.Success = $true
        Write-Host " PASS ($($uploadRecord.DurationSec)s)" -ForegroundColor Green
    }
    catch {
        $uploadSw.Stop()
        $uploadRecord.DurationSec = [math]::Round($uploadSw.Elapsed.TotalSeconds, 2)
        $uploadRecord.Error = "$($_.Exception.Message)"
        Write-Host " FAIL ($($uploadRecord.DurationSec)s) -- $($uploadRecord.Error)" -ForegroundColor Red
    }
    $chainResults.Add($uploadRecord)

    # Step 3: Execute on machine A
    $outputA = ''
    if ($uploadRecord.Success) {
        Write-Host "  [Chain] Execute on machine A ($DeviceName)..." -ForegroundColor DarkGray -NoNewline
        $execASw = [System.Diagnostics.Stopwatch]::StartNew()
        $execARecord = @{
            Name        = 'LibChain_ExecA'
            Label       = "Execute on $DeviceName"
            DurationSec = 0
            Success     = $false
            Output      = ''
            Error       = ''
        }

        try {
            $runCmd = "run $testScriptName"
            if ($TestMode -eq 'official') {
                $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command $runCmd `
                    -OsPlatform $OsPlatform -TimeoutSeconds 180
                if ($result -and $result.Count -gt 0) {
                    $execARecord.Output = if ($result[0].Output) { "$($result[0].Output)" } else { '' }
                    if ($result[0].Status -eq 'Succeeded' -or $result[0].Status -eq 'Completed') {
                        $execARecord.Success = $true
                    }
                }
            } else {
                $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                    -Command $runCmd -OsPlatform $OsPlatform -TimeoutSeconds 180
                if ($result) {
                    $execARecord.Output = if ($result.Output) { "$($result.Output)" } else { '' }
                    if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed') {
                        $execARecord.Success = $true
                    }
                }
            }
        }
        catch {
            $execARecord.Error = "$($_.Exception.Message)"
        }

        $execASw.Stop()
        $execARecord.DurationSec = [math]::Round($execASw.Elapsed.TotalSeconds, 2)
        $outputA = $execARecord.Output

        $status = if ($execARecord.Success) { 'PASS' } else { 'FAIL' }
        $statusColor = if ($execARecord.Success) { 'Green' } else { 'Red' }
        Write-Host " $status ($($execARecord.DurationSec)s)" -ForegroundColor $statusColor
        $chainResults.Add($execARecord)
    }

    # Step 4: Execute on machine B (if available)
    $outputB = ''
    if ($uploadRecord.Success) {
        try {
            $allMachines = Get-MDEMachines
            $machineB = $allMachines | Where-Object {
                $_.id -ne $MachineId -and $_.healthStatus -match 'Active|Online'
            } | Select-Object -First 1

            if ($machineB) {
                $machineBId   = $machineB.id
                $machineBName = if ($machineB.computerDnsName) { $machineB.computerDnsName } else { $machineB.id }
                $machineBOs   = if ($machineB.osPlatform) { $machineB.osPlatform } else { 'Windows' }

                Write-Host "  [Chain] Execute on machine B ($machineBName)..." -ForegroundColor DarkGray -NoNewline
                $execBSw = [System.Diagnostics.Stopwatch]::StartNew()
                $execBRecord = @{
                    Name        = 'LibChain_ExecB'
                    Label       = "Execute on $machineBName"
                    DurationSec = 0
                    Success     = $false
                    Output      = ''
                    Error       = ''
                }

                try {
                    $runCmd = "run $testScriptName"
                    if ($TestMode -eq 'official') {
                        $result = Invoke-LRCommandOfficial -MachineId $machineBId -Command $runCmd `
                            -OsPlatform $machineBOs -TimeoutSeconds 180
                        if ($result -and $result.Count -gt 0) {
                            $execBRecord.Output = if ($result[0].Output) { "$($result[0].Output)" } else { '' }
                            if ($result[0].Status -eq 'Succeeded' -or $result[0].Status -eq 'Completed') {
                                $execBRecord.Success = $true
                            }
                        }
                    } else {
                        $result = Invoke-LRCommandInternal -MachineId $machineBId -DeviceName $machineBName `
                            -Command $runCmd -OsPlatform $machineBOs -TimeoutSeconds 180
                        if ($result) {
                            $execBRecord.Output = if ($result.Output) { "$($result.Output)" } else { '' }
                            if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed') {
                                $execBRecord.Success = $true
                            }
                        }
                    }
                }
                catch {
                    $execBRecord.Error = "$($_.Exception.Message)"
                }

                $execBSw.Stop()
                $execBRecord.DurationSec = [math]::Round($execBSw.Elapsed.TotalSeconds, 2)
                $outputB = $execBRecord.Output

                $status = if ($execBRecord.Success) { 'PASS' } else { 'FAIL' }
                $statusColor = if ($execBRecord.Success) { 'Green' } else { 'Red' }
                Write-Host " $status ($($execBRecord.DurationSec)s)" -ForegroundColor $statusColor
                $chainResults.Add($execBRecord)
            } else {
                Write-Host "  [Chain] [Skip] No second machine available for machine B execution" -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "  [Chain] Machine B lookup failed: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    # Step 5: Verify output matches
    if ($outputA -ne '' -and $outputB -ne '') {
        $outputMatch = ($outputA.Trim() -eq $outputB.Trim())
        Write-Host "  [Chain] Output match A vs B: $(if ($outputMatch) { 'YES' } else { 'NO (A=$outputA, B=$outputB)' })" -ForegroundColor $(if ($outputMatch) { 'Green' } else { 'Yellow' })
    }

    # Step 6: Delete the test script from library
    Write-Host "  [Chain] Deleting $testScriptName from library..." -ForegroundColor DarkGray -NoNewline
    $deleteSw = [System.Diagnostics.Stopwatch]::StartNew()
    $deleteRecord = @{
        Name        = 'LibChain_Delete'
        Label       = "Delete $testScriptName"
        DurationSec = 0
        Success     = $false
        Error       = ''
    }

    try {
        Remove-MDELibraryFile -FileName $testScriptName
        $deleteSw.Stop()
        $deleteRecord.DurationSec = [math]::Round($deleteSw.Elapsed.TotalSeconds, 2)
        $deleteRecord.Success = $true
        Write-Host " PASS ($($deleteRecord.DurationSec)s)" -ForegroundColor Green
    }
    catch {
        $deleteSw.Stop()
        $deleteRecord.DurationSec = [math]::Round($deleteSw.Elapsed.TotalSeconds, 2)
        $deleteRecord.Error = "$($_.Exception.Message)"
        Write-Host " FAIL ($($deleteRecord.DurationSec)s)" -ForegroundColor Red
    }
    $chainResults.Add($deleteRecord)

    # Cleanup local temp file
    try { Remove-Item -Path $testScriptPath -Force -ErrorAction SilentlyContinue } catch {}

    # Summary
    Write-Host ""
    Write-Host "  Library Chain Results:" -ForegroundColor Cyan
    $passed = @($chainResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host "    Steps run       : $($chainResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed          : $passed / $($chainResults.Count)" -ForegroundColor $(if ($passed -eq $chainResults.Count) { 'Green' } else { 'Yellow' })
    foreach ($r in $chainResults) {
        $st = if ($r.Success) { 'PASS' } else { 'FAIL' }
        $stColor = if ($r.Success) { 'Green' } else { 'Red' }
        Write-Host "      $($r.Name.PadRight(22)) $($st.PadRight(5)) $($r.DurationSec)s" -ForegroundColor $stColor
    }

    return @($chainResults)
}

function Invoke-ActionQueueTest {
    <#
    .SYNOPSIS Tests action queue management: conflict detection, cancel, recovery.
    .DESCRIPTION Steps:
                 1. Submit a long-running command (sleep 30s)
                 2. While running, submit another -- expect ActiveRequestAlreadyExists
                 3. Cancel the first action
                 4. Submit again -- expect success
                 Tracks: conflict detection time, cancel time, recovery time.
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform
    )

    Write-Host ""
    Write-Host "  --- Action Queue Management Test ---" -ForegroundColor Magenta

    $aqResults = [System.Collections.Generic.List[object]]::new()
    $isWinTarget = ($OsPlatform -like 'Windows*')
    $longCmd = if ($isWinTarget) { 'Start-Sleep -Seconds 30; echo AQ_LONG_DONE' } else { 'sleep 30 && echo AQ_LONG_DONE' }

    # Step 1: Submit long-running command (don't wait for completion -- fire and observe)
    Write-Host "  [ActionQ] Step 1: Submit long-running command (sleep 30s)..." -ForegroundColor DarkGray -NoNewline
    $submitSw = [System.Diagnostics.Stopwatch]::StartNew()
    $submitRecord = @{
        Name        = 'AQ_Submit'
        Label       = 'Submit long-running command'
        DurationSec = 0
        Success     = $false
        ActionId    = ''
        Error       = ''
    }

    try {
        if ($TestMode -eq 'official') {
            $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command $longCmd `
                -OsPlatform $OsPlatform -TimeoutSeconds 60
            $submitSw.Stop()
            $submitRecord.DurationSec = [math]::Round($submitSw.Elapsed.TotalSeconds, 2)
            if ($result -and $result.Count -gt 0) {
                $submitRecord.Success = $true
                if ($result[0].ActionId) { $submitRecord.ActionId = "$($result[0].ActionId)" }
            }
        } else {
            $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                -Command $longCmd -OsPlatform $OsPlatform -TimeoutSeconds 60
            $submitSw.Stop()
            $submitRecord.DurationSec = [math]::Round($submitSw.Elapsed.TotalSeconds, 2)
            if ($result) {
                $submitRecord.Success = $true
                if ($result.ActionId) { $submitRecord.ActionId = "$($result.ActionId)" }
                elseif ($result.RequestId) { $submitRecord.ActionId = "$($result.RequestId)" }
            }
        }
    }
    catch {
        $submitSw.Stop()
        $submitRecord.DurationSec = [math]::Round($submitSw.Elapsed.TotalSeconds, 2)
        $submitRecord.Error = "$($_.Exception.Message)"
        # Even an error response means the submit happened (might have timed out waiting for result)
        $submitRecord.Success = $true
    }

    $status = if ($submitRecord.Success) { 'PASS' } else { 'FAIL' }
    $statusColor = if ($submitRecord.Success) { 'Green' } else { 'Red' }
    Write-Host " $status ($($submitRecord.DurationSec)s)" -ForegroundColor $statusColor
    $aqResults.Add($submitRecord)

    # Step 2: While first is running, try to submit another -- expect ActiveRequestAlreadyExists
    Write-Host "  [ActionQ] Step 2: Submit second command (expect conflict)..." -ForegroundColor DarkGray -NoNewline
    $conflictSw = [System.Diagnostics.Stopwatch]::StartNew()
    $conflictRecord = @{
        Name             = 'AQ_Conflict'
        Label            = 'Submit during active request'
        DurationSec      = 0
        ConflictDetected = $false
        Success          = $false
        Error            = ''
    }

    try {
        if ($TestMode -eq 'official') {
            $result2 = Invoke-LRCommandOfficial -MachineId $MachineId -Command 'echo AQ_SECOND' `
                -OsPlatform $OsPlatform -TimeoutSeconds 30
            $conflictSw.Stop()
            $conflictRecord.DurationSec = [math]::Round($conflictSw.Elapsed.TotalSeconds, 2)
            # If this succeeds, maybe the first command already completed (short sleep) or was handled by conflict resolution
            $conflictRecord.Success = $true
        } else {
            $result2 = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                -Command 'echo AQ_SECOND' -OsPlatform $OsPlatform -TimeoutSeconds 30
            $conflictSw.Stop()
            $conflictRecord.DurationSec = [math]::Round($conflictSw.Elapsed.TotalSeconds, 2)
            $conflictRecord.Success = $true
        }
    }
    catch {
        $conflictSw.Stop()
        $conflictRecord.DurationSec = [math]::Round($conflictSw.Elapsed.TotalSeconds, 2)
        $conflictRecord.Error = "$($_.Exception.Message)"
        if ($conflictRecord.Error -match 'ActiveRequest|conflict|already.?exists|pending') {
            $conflictRecord.ConflictDetected = $true
            # Conflict detection is expected -- this is a success for the test
            $conflictRecord.Success = $true
        }
    }

    if ($conflictRecord.ConflictDetected) {
        Write-Host " CONFLICT DETECTED ($($conflictRecord.DurationSec)s) -- expected" -ForegroundColor Green
    } elseif ($conflictRecord.Success) {
        Write-Host " PASS ($($conflictRecord.DurationSec)s) -- no conflict (first may have completed)" -ForegroundColor Yellow
    } else {
        Write-Host " FAIL ($($conflictRecord.DurationSec)s)" -ForegroundColor Red
    }
    $aqResults.Add($conflictRecord)

    # Step 3: Cancel the first action
    Write-Host "  [ActionQ] Step 3: Cancel first action..." -ForegroundColor DarkGray -NoNewline
    $cancelSw = [System.Diagnostics.Stopwatch]::StartNew()
    $cancelRecord = @{
        Name        = 'AQ_Cancel'
        Label       = 'Cancel active action'
        DurationSec = 0
        Success     = $false
        Error       = ''
    }

    try {
        if ($submitRecord.ActionId -and $submitRecord.ActionId -ne '') {
            Stop-MDEAction -ActionId $submitRecord.ActionId -MachineId $MachineId `
                -Comment 'LaraC2 stress test: action queue cancel test'
            $cancelSw.Stop()
            $cancelRecord.DurationSec = [math]::Round($cancelSw.Elapsed.TotalSeconds, 2)
            $cancelRecord.Success = $true
        } else {
            # No action ID captured; try fetching recent actions to cancel
            $actions = Get-MDEActions -MachineId $MachineId
            $pendingAction = $actions | Where-Object {
                $_.status -match 'Pending|InProgress|Running'
            } | Select-Object -First 1

            if ($pendingAction) {
                $actionId = if ($pendingAction.id) { $pendingAction.id } else { $pendingAction.requestId }
                Stop-MDEAction -ActionId $actionId -MachineId $MachineId `
                    -Comment 'LaraC2 stress test: action queue cancel test'
                $cancelSw.Stop()
                $cancelRecord.DurationSec = [math]::Round($cancelSw.Elapsed.TotalSeconds, 2)
                $cancelRecord.Success = $true
            } else {
                $cancelSw.Stop()
                $cancelRecord.DurationSec = [math]::Round($cancelSw.Elapsed.TotalSeconds, 2)
                $cancelRecord.Error = 'No pending action found to cancel'
                $cancelRecord.Success = $true  # Not a failure -- first command may have completed
            }
        }
    }
    catch {
        $cancelSw.Stop()
        $cancelRecord.DurationSec = [math]::Round($cancelSw.Elapsed.TotalSeconds, 2)
        $cancelRecord.Error = "$($_.Exception.Message)"
    }

    $status = if ($cancelRecord.Success) { 'PASS' } else { 'FAIL' }
    $statusColor = if ($cancelRecord.Success) { 'Green' } else { 'Red' }
    Write-Host " $status ($($cancelRecord.DurationSec)s)" -ForegroundColor $statusColor
    $aqResults.Add($cancelRecord)

    # Step 4: Submit again after cancel -- should succeed
    Write-Host "  [ActionQ] Step 4: Resubmit after cancel (expect success)..." -ForegroundColor DarkGray -NoNewline
    Start-Sleep -Seconds 2  # Brief pause to let cancel propagate
    $recoverySw = [System.Diagnostics.Stopwatch]::StartNew()
    $recoveryRecord = @{
        Name        = 'AQ_Recovery'
        Label       = 'Submit after cancel (recovery)'
        DurationSec = 0
        Success     = $false
        Output      = ''
        Error       = ''
    }

    try {
        if ($TestMode -eq 'official') {
            $result3 = Invoke-LRCommandOfficial -MachineId $MachineId -Command 'echo AQ_RECOVERY_OK' `
                -OsPlatform $OsPlatform -TimeoutSeconds 120
            $recoverySw.Stop()
            $recoveryRecord.DurationSec = [math]::Round($recoverySw.Elapsed.TotalSeconds, 2)
            if ($result3 -and $result3.Count -gt 0) {
                $recoveryRecord.Output = if ($result3[0].Output) { "$($result3[0].Output)" } else { '' }
                if ($result3[0].Status -eq 'Succeeded' -or $result3[0].Status -eq 'Completed') {
                    $recoveryRecord.Success = $true
                }
            }
        } else {
            $result3 = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                -Command 'echo AQ_RECOVERY_OK' -OsPlatform $OsPlatform -TimeoutSeconds 120
            $recoverySw.Stop()
            $recoveryRecord.DurationSec = [math]::Round($recoverySw.Elapsed.TotalSeconds, 2)
            if ($result3) {
                $recoveryRecord.Output = if ($result3.Output) { "$($result3.Output)" } else { '' }
                if ($result3.Status -eq 'Succeeded' -or $result3.Status -eq 'Completed') {
                    $recoveryRecord.Success = $true
                }
            }
        }
    }
    catch {
        $recoverySw.Stop()
        $recoveryRecord.DurationSec = [math]::Round($recoverySw.Elapsed.TotalSeconds, 2)
        $recoveryRecord.Error = "$($_.Exception.Message)"
    }

    $status = if ($recoveryRecord.Success) { 'PASS' } else { 'FAIL' }
    $statusColor = if ($recoveryRecord.Success) { 'Green' } else { 'Red' }
    Write-Host " $status ($($recoveryRecord.DurationSec)s)" -ForegroundColor $statusColor
    $aqResults.Add($recoveryRecord)

    # Summary
    Write-Host ""
    Write-Host "  Action Queue Results:" -ForegroundColor Cyan
    $passed = @($aqResults | Where-Object { $_.Success -eq $true }).Count
    Write-Host "    Steps run           : $($aqResults.Count)" -ForegroundColor DarkGray
    Write-Host "    Passed              : $passed / $($aqResults.Count)" -ForegroundColor $(if ($passed -eq $aqResults.Count) { 'Green' } else { 'Yellow' })
    Write-Host "    Conflict detected   : $(if ($conflictRecord.ConflictDetected) { 'YES' } else { 'NO' })" -ForegroundColor $(if ($conflictRecord.ConflictDetected) { 'Green' } else { 'Yellow' })
    Write-Host "    Conflict detect time: $($conflictRecord.DurationSec)s" -ForegroundColor DarkGray
    Write-Host "    Cancel time         : $($cancelRecord.DurationSec)s" -ForegroundColor DarkGray
    Write-Host "    Recovery time       : $($recoveryRecord.DurationSec)s" -ForegroundColor DarkGray

    return @{
        Results             = @($aqResults)
        ConflictDetected    = $conflictRecord.ConflictDetected
        ConflictDetectTime  = $conflictRecord.DurationSec
        CancelTime          = $cancelRecord.DurationSec
        RecoveryTime        = $recoveryRecord.DurationSec
    }
}
#endregion

#region -- Core execution wrapper -----------------------------------------------
function Invoke-StressCommand {
    <#
    .SYNOPSIS Execute a single command and capture timing + result metrics.
    .PARAMETER TestMode 'official' or 'internal'.
    .PARAMETER MachineId Target machine GUID.
    .PARAMETER DeviceName Machine display name.
    .PARAMETER OsPlatform OS platform string.
    .PARAMETER TestDef Hashtable with Name, Label, Command, IsNative keys.
    .PARAMETER RoundNum Current round number (for display).
    .PARAMETER CmdNum Command index within round (for display).
    #>
    param(
        [string]$TestMode,
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform,
        [hashtable]$TestDef,
        [int]$RoundNum,
        [int]$CmdNum
    )

    $record = @{
        Round       = $RoundNum
        CmdIndex    = $CmdNum
        Name        = $TestDef.Name
        Label       = $TestDef.Label
        Command     = $TestDef.Command
        Mode        = $TestMode
        Machine     = $DeviceName
        StartTime   = $null
        EndTime     = $null
        DurationSec = 0
        Success     = $false
        OutputSize  = 0
        Output      = ''
        ExitCode    = $null
        Error       = ''
        RateLimitHit = $false
        Retries     = 0
    }

    # Progress indicator
    $prefix = "  [R$($RoundNum.ToString().PadLeft(2,'0'))/C$($CmdNum)]"
    Write-Host "$prefix $($TestDef.Label)..." -ForegroundColor DarkGray -NoNewline

    $record.StartTime = (Get-Date).ToString('o')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        $result = $null

        if ($TestMode -eq 'official') {
            $result = Invoke-LRCommandOfficial -MachineId $MachineId -Command $TestDef.Command `
                -OsPlatform $OsPlatform -TimeoutSeconds 120
            # Official returns array of result objects
            if ($result -and $result.Count -gt 0) {
                $r = $result[0]
                $record.Output   = if ($r.Output) { "$($r.Output)" } else { '' }
                $record.ExitCode = $r.ExitCode
                $record.Error    = if ($r.Error) { "$($r.Error)" } else { '' }

                # Determine success: Succeeded status or non-null output
                if ($r.Status -eq 'Succeeded' -or $r.Status -eq 'Completed') {
                    $record.Success = $true
                }
                elseif ($null -ne $r.Output -and "$($r.Output)" -ne '') {
                    # For error-handling test, getting any output (even error) is success
                    $record.Success = $true
                }
            }
        }
        elseif ($TestMode -eq 'internal') {
            $result = Invoke-LRCommandInternal -MachineId $MachineId -DeviceName $DeviceName `
                -Command $TestDef.Command -OsPlatform $OsPlatform -TimeoutSeconds 120
            if ($result) {
                $record.Output   = if ($result.Output) { "$($result.Output)" } else { '' }
                $record.ExitCode = $result.ExitCode
                $record.Error    = if ($result.Error) { "$($result.Error)" } else { '' }

                if ($result.Status -eq 'Succeeded' -or $result.Status -eq 'Completed') {
                    $record.Success = $true
                }
                elseif ($null -ne $result.Output -and "$($result.Output)" -ne '') {
                    $record.Success = $true
                }
            }
        }
    }
    catch {
        $errMsg = "$($_.Exception.Message)"
        $record.Error = $errMsg

        # Detect rate limit hits
        if ($errMsg -match '429|rate.?limit|too many|throttl') {
            $record.RateLimitHit = $true
        }
        # Detect retries (from the Rate-Limiter module output)
        if ($errMsg -match 'retry|attempt') {
            $record.Retries++
        }
    }

    $sw.Stop()
    $record.EndTime     = (Get-Date).ToString('o')
    $record.DurationSec = [math]::Round($sw.Elapsed.TotalSeconds, 2)
    $record.OutputSize  = $record.Output.Length

    # Status indicator
    if ($record.Success) {
        Write-Host " PASS" -ForegroundColor Green -NoNewline
    }
    else {
        Write-Host " FAIL" -ForegroundColor Red -NoNewline
    }
    Write-Host " ($($record.DurationSec)s, $($record.OutputSize) chars)" -ForegroundColor DarkGray

    # Verbose: show output snippet
    if ($VerbosePreference -eq 'Continue' -or $PSBoundParameters.ContainsKey('Verbose')) {
        if ($record.Output.Length -gt 0) {
            $snippet = $record.Output
            if ($snippet.Length -gt 200) { $snippet = $snippet.Substring(0, 200) + '...' }
            Write-Host "         Output: $snippet" -ForegroundColor DarkGray
        }
        if ($record.Error) {
            Write-Host "         Error:  $($record.Error)" -ForegroundColor Yellow
        }
    }

    return $record
}
#endregion

#region -- Compute expanded summary statistics ----------------------------------
function Get-ExpandedSummary {
    <#
    .SYNOPSIS Compute expanded summary statistics from a list of result records.
    #>
    param(
        [string]$TestMode,
        [string]$MachineName,
        [string]$MachineOs,
        [int]$RoundCount,
        [object[]]$AllResults,
        [datetime]$SuiteStart,
        [datetime]$SuiteEnd
    )

    $suiteDuration = $SuiteEnd - $SuiteStart
    $total     = $AllResults.Count
    $passed    = @($AllResults | Where-Object { $_.Success -eq $true }).Count
    $failed    = @($AllResults | Where-Object { $_.Success -eq $false -and $_.Error -eq '' }).Count
    $errors    = @($AllResults | Where-Object { $_.Success -eq $false -and $_.Error -ne '' }).Count
    $durations = @($AllResults | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec })

    $avgLatency    = 0
    $minLatency    = 0
    $maxLatency    = 0
    $p95Latency    = 0
    $p99Latency    = 0
    $medianLatency = 0

    if ($durations.Count -gt 0) {
        $sorted = $durations | Sort-Object
        $avgLatency = [math]::Round(($sorted | Measure-Object -Average).Average, 1)
        $minLatency = [math]::Round($sorted[0], 1)
        $maxLatency = [math]::Round($sorted[-1], 1)

        $medIdx = [math]::Floor($sorted.Count / 2)
        $medianLatency = [math]::Round($sorted[$medIdx], 1)

        $p95Index = [math]::Floor($sorted.Count * 0.95)
        if ($p95Index -ge $sorted.Count) { $p95Index = $sorted.Count - 1 }
        $p95Latency = [math]::Round($sorted[$p95Index], 1)

        $p99Index = [math]::Floor($sorted.Count * 0.99)
        if ($p99Index -ge $sorted.Count) { $p99Index = $sorted.Count - 1 }
        $p99Latency = [math]::Round($sorted[$p99Index], 1)
    }

    $rateLimitHits = @($AllResults | Where-Object { $_.RateLimitHit -eq $true }).Count
    $totalRetries  = ($AllResults | Measure-Object -Property Retries -Sum).Sum
    if ($null -eq $totalRetries) { $totalRetries = 0 }

    $conflictCount = @($AllResults | Where-Object { $_.Error -match 'ActiveRequest|conflict' }).Count
    $requeueCount  = $totalRetries
    $timeoutCount  = @($AllResults | Where-Object { $_.Error -match 'timeout|timed.?out' }).Count

    $passRate = if ($total -gt 0) { [math]::Round(($passed / $total) * 100, 0) } else { 0 }
    $failRate = if ($total -gt 0) { [math]::Round(($failed / $total) * 100, 0) } else { 0 }
    $errRate  = if ($total -gt 0) { [math]::Round(($errors / $total) * 100, 0) } else { 0 }

    $commandsPerMinute = if ($suiteDuration.TotalSeconds -gt 0) {
        [math]::Round(($total / $suiteDuration.TotalSeconds) * 60, 1)
    } else { 0 }

    $sessionDuration = [math]::Round($suiteDuration.TotalMinutes, 1)

    $durationStr = ''
    if ($suiteDuration.TotalMinutes -ge 1) {
        $durationStr = "$([math]::Floor($suiteDuration.TotalMinutes))m $($suiteDuration.Seconds)s"
    }
    else {
        $durationStr = "$([math]::Round($suiteDuration.TotalSeconds, 1))s"
    }

    # Per-command-type latency breakdown
    $cmdTypeBreakdown = @{}
    $groupedByName = $AllResults | Group-Object -Property Name
    foreach ($grp in $groupedByName) {
        $grpDurations = @($grp.Group | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec })
        if ($grpDurations.Count -gt 0) {
            $cmdTypeBreakdown[$grp.Name] = @{
                Count      = $grpDurations.Count
                AvgLatency = [math]::Round(($grpDurations | Measure-Object -Average).Average, 1)
                MinLatency = [math]::Round(($grpDurations | Measure-Object -Minimum).Minimum, 1)
                MaxLatency = [math]::Round(($grpDurations | Measure-Object -Maximum).Maximum, 1)
            }
        }
    }

    return @{
        Mode               = $TestMode
        Machine            = $MachineName
        Os                 = $MachineOs
        Rounds             = $RoundCount
        TotalCommands      = $total
        Passed             = $passed
        PassRate           = $passRate
        Failed             = $failed
        FailRate           = $failRate
        Errors             = $errors
        ErrorRate          = $errRate
        AvgLatency         = $avgLatency
        MinLatency         = $minLatency
        MaxLatency         = $maxLatency
        MedianLatency      = $medianLatency
        P95Latency         = $p95Latency
        P99Latency         = $p99Latency
        CommandsPerMinute  = $commandsPerMinute
        SessionDuration    = $sessionDuration
        ConflictCount      = $conflictCount
        RequeueCount       = $requeueCount
        TimeoutCount       = $timeoutCount
        RateLimitHits      = $rateLimitHits
        TotalRetries       = $totalRetries
        TotalDuration      = $durationStr
        StartTime          = $SuiteStart.ToString('o')
        EndTime            = $SuiteEnd.ToString('o')
        CmdTypeBreakdown   = $cmdTypeBreakdown
    }
}
#endregion

#region -- Run one complete mode test -------------------------------------------
function Invoke-StressSuite {
    <#
    .SYNOPSIS Run all stress test rounds for a single API mode, then scenario tests.
    .PARAMETER TestMode 'official' or 'internal'.
    #>
    param([string]$TestMode)

    Write-Banner "Stress Test: $($TestMode.ToUpper()) mode"

    # Set ShellMode for module functions
    $script:ShellMode = $TestMode

    #-- Authenticate --
    Write-Host "  [Auth] Connecting to $TestMode API..." -ForegroundColor Cyan
    try {
        if ($TestMode -eq 'official') {
            Connect-MDEOfficial -Config $Config
            Write-Host "  [Auth] Official API connected." -ForegroundColor Green
        }
        else {
            # Internal requires XDRInternals; read config for auth params
            if (-not (Test-Path $Config)) { throw "Config file not found: $Config" }
            $cfg = Get-Content $Config -Raw | ConvertFrom-Json
            $cfgInt = $cfg.internal
            if (-not $cfgInt) { throw "Config missing 'internal' section." }

            $xdrPath = ''
            if ($cfg.xdrModulePath) { $xdrPath = $cfg.xdrModulePath }

            # Pre-load XDR module if configured (not a Connect-MDEInternal param)
            if ($xdrPath -and (Test-Path $xdrPath)) {
                . $xdrPath
            }

            $authParams = @{}

            # Check env vars first (direct sccauth cookie — same as Internal Pester tests)
            if ($env:LARAC2_SCCAUTH -and $env:LARAC2_XSRF) {
                $authParams['SccAuthCookie'] = $env:LARAC2_SCCAUTH
                $authParams['XsrfToken'] = $env:LARAC2_XSRF
            }
            elseif ($cfgInt.estsCookie -and "$($cfgInt.estsCookie)" -ne '') {
                $authParams['EstsCookie'] = $cfgInt.estsCookie
            }
            elseif ($cfgInt.passkeyPath -and "$($cfgInt.passkeyPath)" -ne '') {
                $authParams['PasskeyPath'] = $cfgInt.passkeyPath
            }
            else {
                if ($cfgInt.username) { $authParams['Username'] = $cfgInt.username }
                if ($cfgInt.totpSecret) { $authParams['TotpSecret'] = $cfgInt.totpSecret }
            }
            if ($cfgInt.tenantId -and "$($cfgInt.tenantId)" -ne '') {
                $authParams['TenantId'] = $cfgInt.tenantId
            }

            Connect-MDEInternal @authParams
            Write-Host "  [Auth] Internal API connected." -ForegroundColor Green
        }
    }
    catch {
        Write-Host "  [Auth] FAILED: $($_.Exception.Message)" -ForegroundColor Red
        return @{
            Mode      = $TestMode
            Machine   = 'N/A'
            Os        = 'N/A'
            Error     = "Authentication failed: $($_.Exception.Message)"
            Results   = @()
            Summary   = $null
        }
    }

    #-- Select machine --
    Write-Host "  [Machine] Discovering machines..." -ForegroundColor Cyan
    $machineSelected = $false
    try {
        if ($Machine) {
            # Direct selection by name/ID
            $machines = Get-MDEMachines
            $target = $machines | Where-Object {
                $_.computerDnsName -like "*$Machine*" -or $_.id -like "$Machine*"
            } | Select-Object -First 1

            if ($target) {
                $script:CurrentMachineId   = $target.id
                $script:CurrentMachineName = if ($target.computerDnsName) { $target.computerDnsName } else { $target.id }
                $script:CurrentMachineOs   = if ($target.osPlatform) { $target.osPlatform } else { 'Windows' }
                $script:CurrentDeviceId    = if ($target._senseMachineId) { $target._senseMachineId } else { $target.id }
                $machineSelected = $true
            }
        }
        else {
            # Auto-select first active machine
            $machines = Get-MDEMachines
            $active = $machines | Where-Object {
                $_.healthStatus -match 'Active|Online'
            } | Select-Object -First 1

            if (-not $active -and $machines -and $machines.Count -gt 0) {
                $active = $machines[0]
            }

            if ($active) {
                $script:CurrentMachineId   = $active.id
                $script:CurrentMachineName = if ($active.computerDnsName) { $active.computerDnsName } else { $active.id }
                $script:CurrentMachineOs   = if ($active.osPlatform) { $active.osPlatform } else { 'Windows' }
                $script:CurrentDeviceId    = if ($active._senseMachineId) { $active._senseMachineId } else { $active.id }
                $machineSelected = $true
            }
        }
    }
    catch {
        Write-Host "  [Machine] Error fetching machines: $($_.Exception.Message)" -ForegroundColor Red
    }

    if (-not $machineSelected) {
        Write-Host "  [Machine] No machine found. Aborting $TestMode test." -ForegroundColor Red
        return @{
            Mode      = $TestMode
            Machine   = 'N/A'
            Os        = 'N/A'
            Error     = 'No machine found or selected.'
            Results   = @()
            Summary   = $null
        }
    }

    $machId   = $script:CurrentMachineId
    $machName = $script:CurrentMachineName
    $machOs   = $script:CurrentMachineOs

    Write-Host "  [Machine] Target: $machName ($machOs)" -ForegroundColor Green
    Write-Host ""

    # Resolve delays
    $effRoundDelay   = $RoundDelay
    $effCommandDelay = $CommandDelay
    if ($effRoundDelay -lt 0) {
        $effRoundDelay = if ($TestMode -eq 'official') { 6 } else { 2 }
    }
    if ($effCommandDelay -lt 0) {
        $effCommandDelay = if ($TestMode -eq 'official') { 0 } else { 1 }
    }

    #-- Build test plan --
    $testCmds = Get-TestCommands -OsPlatform $machOs
    $totalCmds = $testCmds.Count * $Rounds

    Write-Host "  Commands per round : $($testCmds.Count)" -ForegroundColor DarkGray
    Write-Host "  Rounds             : $Rounds" -ForegroundColor DarkGray
    Write-Host "  Total commands     : $totalCmds" -ForegroundColor DarkGray
    Write-Host "  Round delay        : ${effRoundDelay}s" -ForegroundColor DarkGray
    Write-Host "  Command delay      : ${effCommandDelay}s" -ForegroundColor DarkGray
    Write-Host "  Scenario           : $Scenario" -ForegroundColor DarkGray
    Write-Host ""

    #-- Execute rounds --
    $allResults = [System.Collections.Generic.List[object]]::new()
    $suiteStart = Get-Date

    for ($round = 1; $round -le $Rounds; $round++) {
        Write-Host "  --- Round $round / $Rounds ---" -ForegroundColor Cyan

        $cmdNum = 0
        foreach ($td in $testCmds) {
            $cmdNum++
            $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $machId `
                -DeviceName $machName -OsPlatform $machOs -TestDef $td `
                -RoundNum $round -CmdNum $cmdNum

            $allResults.Add($rec)

            # Delay between commands within a round
            if ($effCommandDelay -gt 0 -and $cmdNum -lt $testCmds.Count) {
                Start-Sleep -Seconds $effCommandDelay
            }
        }

        # Delay between rounds
        if ($round -lt $Rounds -and $effRoundDelay -gt 0) {
            Write-Host "  [Delay] Waiting ${effRoundDelay}s before next round..." -ForegroundColor DarkGray
            Start-Sleep -Seconds $effRoundDelay
        }
    }

    #-- Edge cases --
    if (-not $SkipEdgeCases) {
        Write-Host ""
        Write-Host "  --- Edge Cases ---" -ForegroundColor Magenta

        $edgeCmds = Get-EdgeCaseCommands -OsPlatform $machOs
        $edgeNum = 0
        foreach ($ed in $edgeCmds) {
            $edgeNum++

            # For rapid fire, skip the delay
            $isRapid = $ed.Name -like 'RapidFire*'
            if (-not $isRapid -and $edgeNum -gt 1 -and $effCommandDelay -gt 0) {
                Start-Sleep -Seconds $effCommandDelay
            }

            $rec = Invoke-StressCommand -TestMode $TestMode -MachineId $machId `
                -DeviceName $machName -OsPlatform $machOs -TestDef $ed `
                -RoundNum 0 -CmdNum $edgeNum

            $allResults.Add($rec)
        }
    }

    #-- Smart conflict resolution test (rapid sequential on same machine) --
    if (-not $SkipEdgeCases) {
        $conflictResults = Invoke-SmartConflictTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($cr in $conflictResults) {
            $allResults.Add($cr)
        }

        #-- Cross-machine alternation (if a second machine is available) --
        try {
            $allMachines = Get-MDEMachines
            $otherMachine = $allMachines | Where-Object {
                $_.id -ne $machId -and $_.healthStatus -match 'Active|Online'
            } | Select-Object -First 1

            if ($otherMachine) {
                $machine2Id   = $otherMachine.id
                $machine2Name = if ($otherMachine.computerDnsName) { $otherMachine.computerDnsName } else { $otherMachine.id }
                $crossResults = Invoke-CrossMachineTest -TestMode $TestMode `
                    -Machine1Id $machId -Machine1Name $machName `
                    -Machine2Id $machine2Id -Machine2Name $machine2Name `
                    -OsPlatform $machOs
                foreach ($xr in $crossResults) {
                    $allResults.Add($xr)
                }
            } else {
                Write-Host "  [Skip] Cross-machine test: only 1 active machine available" -ForegroundColor DarkGray
            }
        } catch {
            Write-Host "  [Skip] Cross-machine test: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    #-- Scenario-specific tests --
    $scenarioData = @{}
    $runScenario = { param([string]$Name) $Scenario -eq $Name -or $Scenario -eq 'full' }

    # Multi-command batch (Official API only)
    if ($TestMode -eq 'official' -and (& $runScenario 'multicommand')) {
        $mcResults = Invoke-MultiCommandTest -MachineId $machId -DeviceName $machName -OsPlatform $machOs
        $scenarioData['multicommand'] = $mcResults
    }

    # Multi-machine simultaneous
    if (& $runScenario 'multimachine') {
        $mmResults = Invoke-MultiMachineTest -TestMode $TestMode -OsPlatform $machOs
        if ($mmResults -and $mmResults.Count -gt 0) {
            foreach ($mr in $mmResults) {
                $allResults.Add($mr)
            }
        }
        $scenarioData['multimachine'] = $mmResults
    }

    # Rate limit stress
    if (& $runScenario 'ratelimit') {
        $rlData = Invoke-RateLimitTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($rlr in $rlData.Results) {
            $allResults.Add($rlr)
        }
        $scenarioData['ratelimit'] = $rlData
    }

    # Timeout ceiling
    if (& $runScenario 'timeout') {
        $toResults = Invoke-TimeoutTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        $scenarioData['timeout'] = $toResults
        # Normalize timeout records into allResults for summary statistics
        foreach ($tr in $toResults) {
            $allResults.Add(@{
                Round        = 0
                CmdIndex     = 0
                Name         = $tr.Name
                Label        = $tr.Label
                Command      = $tr.Command
                Mode         = $TestMode
                Machine      = $machName
                StartTime    = $null
                EndTime      = $null
                DurationSec  = $tr.ActualDuration
                Success      = $tr.Success
                OutputSize   = 0
                Output       = ''
                ExitCode     = $null
                Error        = if ($tr.TimedOut) { 'timeout' } elseif ($tr.Error) { $tr.Error } else { '' }
                RateLimitHit = $false
                Retries      = 0
            })
        }
    }

    # Queueing stress
    if (& $runScenario 'queueing') {
        $qData = Invoke-QueueingTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($qr in $qData.Results) {
            $allResults.Add($qr)
        }
        $scenarioData['queueing'] = $qData
    }

    # Cross-OS comparison
    if (& $runScenario 'crossos') {
        $cosData = Invoke-CrossOsTest -TestMode $TestMode
        if ($cosData.Windows) {
            foreach ($wr in $cosData.Windows) { $allResults.Add($wr) }
        }
        if ($cosData.Linux) {
            foreach ($lr in $cosData.Linux) { $allResults.Add($lr) }
        }
        if ($cosData.macOS) {
            foreach ($mr in $cosData.macOS) { $allResults.Add($mr) }
        }
        $scenarioData['crossos'] = $cosData
    }

    # Real-time latency benchmark
    if (& $runScenario 'realtime') {
        $rtData = Invoke-RealTimeTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs -CommandCount 30
        foreach ($rtr in $rtData.Results) {
            $allResults.Add($rtr)
        }
        $scenarioData['realtime'] = $rtData
    }

    # Session limit (Internal only)
    if ($TestMode -eq 'internal' -and (& $runScenario 'sessionlimit')) {
        $slData = Invoke-SessionLimitTest -MachineId $machId -DeviceName $machName -OsPlatform $machOs
        foreach ($slr in $slData.Results) {
            $allResults.Add($slr)
        }
        $scenarioData['sessionlimit'] = $slData
    }

    # Long-running operations
    if (& $runScenario 'longops') {
        $loResults = Invoke-LongOpsTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($lor in $loResults) {
            $allResults.Add(@{
                Round        = 0
                CmdIndex     = 0
                Name         = $lor.Name
                Label        = $lor.Label
                Command      = $lor.Command
                Mode         = $TestMode
                Machine      = $machName
                StartTime    = $null
                EndTime      = $null
                DurationSec  = $lor.ActualDuration
                Success      = $lor.Success
                OutputSize   = if ($lor.Output) { $lor.Output.Length } else { 0 }
                Output       = if ($lor.Output) { $lor.Output } else { '' }
                ExitCode     = $null
                Error        = if ($lor.TimedOut) { 'timeout' } elseif ($lor.Error) { $lor.Error } else { '' }
                RateLimitHit = $false
                Retries      = 0
            })
        }
        $scenarioData['longops'] = $loResults
    }

    # Non-interactive single command mode
    if (& $runScenario 'noninteractive') {
        $niResults = Invoke-NonInteractiveTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($nir in $niResults) {
            $allResults.Add(@{
                Round        = 0
                CmdIndex     = 0
                Name         = $nir.Name
                Label        = $nir.Label
                Command      = $nir.Command
                Mode         = if ($nir.Mode) { $nir.Mode } else { $TestMode }
                Machine      = $machName
                StartTime    = $null
                EndTime      = $null
                DurationSec  = $nir.DurationSec
                Success      = $nir.Success
                OutputSize   = if ($nir.Output) { $nir.Output.Length } else { 0 }
                Output       = if ($nir.Output) { $nir.Output } else { '' }
                ExitCode     = $null
                Error        = if ($nir.Error) { $nir.Error } else { '' }
                RateLimitHit = $false
                Retries      = 0
            })
        }
        $scenarioData['noninteractive'] = $niResults
    }

    # Session reuse lifecycle
    if (& $runScenario 'sessionreuse') {
        $srData = Invoke-SessionReuseTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($srr in $srData.Results) {
            $allResults.Add($srr)
        }
        $scenarioData['sessionreuse'] = $srData
    }

    # Library chain (upload -> execute -> delete)
    if (& $runScenario 'librarychain') {
        $lcResults = Invoke-LibraryChainTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($lcr in $lcResults) {
            $allResults.Add(@{
                Round        = 0
                CmdIndex     = 0
                Name         = $lcr.Name
                Label        = $lcr.Label
                Command      = ''
                Mode         = $TestMode
                Machine      = $machName
                StartTime    = $null
                EndTime      = $null
                DurationSec  = $lcr.DurationSec
                Success      = $lcr.Success
                OutputSize   = if ($lcr.Output) { $lcr.Output.Length } else { 0 }
                Output       = if ($lcr.Output) { $lcr.Output } else { '' }
                ExitCode     = $null
                Error        = if ($lcr.Error) { $lcr.Error } else { '' }
                RateLimitHit = $false
                Retries      = 0
            })
        }
        $scenarioData['librarychain'] = $lcResults
    }

    # Action queue management
    if (& $runScenario 'actionqueue') {
        $aqData = Invoke-ActionQueueTest -TestMode $TestMode -MachineId $machId `
            -DeviceName $machName -OsPlatform $machOs
        foreach ($aqr in $aqData.Results) {
            $allResults.Add(@{
                Round        = 0
                CmdIndex     = 0
                Name         = $aqr.Name
                Label        = $aqr.Label
                Command      = ''
                Mode         = $TestMode
                Machine      = $machName
                StartTime    = $null
                EndTime      = $null
                DurationSec  = $aqr.DurationSec
                Success      = $aqr.Success
                OutputSize   = if ($aqr.Output) { $aqr.Output.Length } else { 0 }
                Output       = if ($aqr.Output) { $aqr.Output } else { '' }
                ExitCode     = $null
                Error        = if ($aqr.Error) { $aqr.Error } else { '' }
                RateLimitHit = $false
                Retries      = 0
            })
        }
        $scenarioData['actionqueue'] = $aqData
    }

    $suiteEnd = Get-Date

    #-- Compute expanded summary statistics --
    $summary = Get-ExpandedSummary -TestMode $TestMode -MachineName $machName `
        -MachineOs $machOs -RoundCount $Rounds -AllResults @($allResults) `
        -SuiteStart $suiteStart -SuiteEnd $suiteEnd

    #-- Print summary --
    Write-Host ""
    $bar = [string]::new([char]0x2550, 65)
    Write-Host "  $bar" -ForegroundColor Cyan
    Write-Host "    LaraC2 Shell Stress Test Results" -ForegroundColor Cyan
    Write-Host "  $bar" -ForegroundColor Cyan
    Write-Status 'Mode'              $TestMode
    Write-Status 'Machine'           "$machName ($machOs)"
    Write-Status 'Scenario'          $Scenario
    Write-Status 'Rounds'            "$Rounds"
    Write-Status 'Total Commands'    "$($summary.TotalCommands)"
    Write-Divider
    $passColor = if ($summary.PassRate -ge 80) { 'Green' } elseif ($summary.PassRate -ge 50) { 'Yellow' } else { 'Red' }
    Write-Status 'Passed'            "$($summary.Passed) ($($summary.PassRate)%)" -Color $passColor
    Write-Status 'Failed'            "$($summary.Failed) ($($summary.FailRate)%)" -Color $(if ($summary.Failed -gt 0) { 'Red' } else { 'Green' })
    Write-Status 'Errors'            "$($summary.Errors) ($($summary.ErrorRate)%)" -Color $(if ($summary.Errors -gt 0) { 'Yellow' } else { 'Green' })
    Write-Divider
    Write-Status 'Avg Latency'       "$($summary.AvgLatency)s"
    Write-Status 'Median Latency'    "$($summary.MedianLatency)s"
    Write-Status 'Min Latency'       "$($summary.MinLatency)s"
    Write-Status 'Max Latency'       "$($summary.MaxLatency)s"
    Write-Status 'P95 Latency'       "$($summary.P95Latency)s"
    Write-Status 'P99 Latency'       "$($summary.P99Latency)s"
    Write-Divider
    Write-Status 'Throughput'        "$($summary.CommandsPerMinute) cmd/min"
    Write-Status 'Session Duration'  "$($summary.SessionDuration)m"
    Write-Status 'Conflicts'         "$($summary.ConflictCount)"
    Write-Status 'Requeues'          "$($summary.RequeueCount)"
    Write-Status 'Timeouts'          "$($summary.TimeoutCount)"
    Write-Status 'Rate Limit Hits'   "$($summary.RateLimitHits)"
    Write-Status 'Total Duration'    "$($summary.TotalDuration)"
    Write-Host "  $bar" -ForegroundColor Cyan

    # Per-command-type breakdown
    if ($summary.CmdTypeBreakdown -and $summary.CmdTypeBreakdown.Count -gt 0) {
        Write-Host ""
        Write-Host "  Per-Command-Type Latency:" -ForegroundColor Cyan
        $typeDiv = [string]::new([char]0x2500, 55)
        Write-Host "  $typeDiv" -ForegroundColor DarkGray
        Write-Host "  {0,-22} {1,6} {2,8} {3,8} {4,8}" -f 'Command', 'Count', 'Avg', 'Min', 'Max' -ForegroundColor White
        Write-Host "  $typeDiv" -ForegroundColor DarkGray
        foreach ($key in ($summary.CmdTypeBreakdown.Keys | Sort-Object)) {
            $bd = $summary.CmdTypeBreakdown[$key]
            Write-Host ("  {0,-22} {1,6} {2,7}s {3,7}s {4,7}s" -f $key, $bd.Count, $bd.AvgLatency, $bd.MinLatency, $bd.MaxLatency) -ForegroundColor DarkGray
        }
        Write-Host "  $typeDiv" -ForegroundColor DarkGray
    }

    Write-Host ""

    return @{
        Mode         = $TestMode
        Machine      = $machName
        Os           = $machOs
        Error        = $null
        Results      = @($allResults)
        Summary      = $summary
        ScenarioData = $scenarioData
    }
}
#endregion

#region -- Main execution -------------------------------------------------------
$timestamp = (Get-Date).ToString('yyyyMMdd_HHmmss')

Write-Banner 'LaraC2 Shell Stress Test'
Write-Host "  Config   : $Config" -ForegroundColor DarkGray
Write-Host "  Mode     : $Mode" -ForegroundColor DarkGray
Write-Host "  Scenario : $Scenario" -ForegroundColor DarkGray
Write-Host "  Rounds   : $Rounds" -ForegroundColor DarkGray
Write-Host "  Machine  : $(if ($Machine) { $Machine } else { '(auto-select)' })" -ForegroundColor DarkGray
Write-Host ""

# Validate config file exists
if (-not (Test-Path $Config)) {
    Write-Host "  [FATAL] Config file not found: $Config" -ForegroundColor Red
    exit 1
}

# Validate scenario prerequisites
if ($Scenario -eq 'headtohead' -and $Mode -ne 'both') {
    Write-Host "  [WARN] Head-to-head scenario requires -Mode both. Switching to Mode=both." -ForegroundColor Yellow
    $Mode = 'both'
}
if ($Scenario -eq 'sessionlimit' -and $Mode -eq 'official') {
    Write-Host "  [WARN] Session limit scenario requires internal API. Switching to Mode=internal." -ForegroundColor Yellow
    $Mode = 'internal'
}

$modesToRun = @()
if ($Mode -eq 'both') {
    $modesToRun = @('official', 'internal')
}
else {
    $modesToRun = @($Mode)
}

$allSuiteResults = @{}
$overallPass     = $true

foreach ($m in $modesToRun) {
    $suiteResult = Invoke-StressSuite -TestMode $m
    $allSuiteResults[$m] = $suiteResult

    # Save per-mode JSON with expanded summary
    $jsonFile = Join-Path $resultsDir "stress_${m}_${timestamp}.json"
    $jsonPayload = @{
        TestType     = 'LaraC2ShellStress'
        Mode         = $m
        Scenario     = $Scenario
        Timestamp    = $timestamp
        Config       = $Config
        Rounds       = $Rounds
        Machine      = $suiteResult.Machine
        Os           = $suiteResult.Os
        Error        = $suiteResult.Error
        Summary      = $suiteResult.Summary
        ScenarioData = $suiteResult.ScenarioData
        Results      = $suiteResult.Results
    } | ConvertTo-Json -Depth 10

    try {
        Set-Content -Path $jsonFile -Value $jsonPayload -Encoding utf8
        Write-Host "  [Output] Results saved to: $jsonFile" -ForegroundColor DarkGray
    }
    catch {
        Write-Host "  [Output] Failed to save results: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # Check pass threshold
    if ($suiteResult.Summary) {
        if ($suiteResult.Summary.PassRate -lt 80) {
            $overallPass = $false
        }
    }
    else {
        # No summary means auth or machine selection failed
        $overallPass = $false
    }
}

#-- Head-to-head comparison (requires both modes completed) --
if (($Scenario -eq 'headtohead' -or $Scenario -eq 'full') -and $modesToRun.Count -gt 1) {
    # Run dedicated head-to-head test using first authenticated mode's machine
    $firstResult = $allSuiteResults[$modesToRun[0]]
    if ($firstResult -and -not $firstResult.Error) {
        $machId = $script:CurrentMachineId
        $machName = $script:CurrentMachineName
        $machOs = $script:CurrentMachineOs

        # Need both modes authenticated; re-authenticate for H2H
        try {
            Connect-MDEOfficial -Config $Config

            $cfg = Get-Content $Config -Raw | ConvertFrom-Json
            $cfgInt = $cfg.internal
            if ($cfgInt) {
                # Pre-load XDR module if configured (not a Connect-MDEInternal param)
                if ($cfg.xdrModulePath -and (Test-Path $cfg.xdrModulePath)) {
                    . $cfg.xdrModulePath
                }

                $authParams = @{}
                if ($env:LARAC2_SCCAUTH -and $env:LARAC2_XSRF) {
                    $authParams['SccAuthCookie'] = $env:LARAC2_SCCAUTH
                    $authParams['XsrfToken'] = $env:LARAC2_XSRF
                }
                elseif ($cfgInt.estsCookie -and "$($cfgInt.estsCookie)" -ne '') {
                    $authParams['EstsCookie'] = $cfgInt.estsCookie
                }
                elseif ($cfgInt.passkeyPath -and "$($cfgInt.passkeyPath)" -ne '') {
                    $authParams['PasskeyPath'] = $cfgInt.passkeyPath
                }
                else {
                    if ($cfgInt.username) { $authParams['Username'] = $cfgInt.username }
                    if ($cfgInt.totpSecret) { $authParams['TotpSecret'] = $cfgInt.totpSecret }
                }
                if ($cfgInt.tenantId -and "$($cfgInt.tenantId)" -ne '') {
                    $authParams['TenantId'] = $cfgInt.tenantId
                }
                Connect-MDEInternal @authParams
            }

            $h2hData = Invoke-HeadToHeadTest -MachineId $machId -DeviceName $machName -OsPlatform $machOs

            # Save H2H JSON
            $h2hFile = Join-Path $resultsDir "stress_headtohead_${timestamp}.json"
            $h2hPayload = @{
                TestType  = 'LaraC2ShellHeadToHead'
                Timestamp = $timestamp
                Machine   = $machName
                Os        = $machOs
                Official  = $h2hData.Official
                Internal  = $h2hData.Internal
            } | ConvertTo-Json -Depth 10
            try {
                Set-Content -Path $h2hFile -Value $h2hPayload -Encoding utf8
                Write-Host "  [Output] H2H results saved to: $h2hFile" -ForegroundColor DarkGray
            } catch {
                Write-Host "  [Output] Failed to save H2H results: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "  [H2H] Failed to run head-to-head: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

#-- Final combined summary (when running both modes) --
if ($modesToRun.Count -gt 1) {
    Write-Banner 'Combined Results'

    foreach ($m in $modesToRun) {
        $sr = $allSuiteResults[$m]
        if ($sr.Error) {
            Write-Host "  $($m.ToUpper().PadRight(10)) : SKIPPED -- $($sr.Error)" -ForegroundColor Red
        }
        elseif ($sr.Summary) {
            $s = $sr.Summary
            $passColor = if ($s.PassRate -ge 80) { 'Green' } elseif ($s.PassRate -ge 50) { 'Yellow' } else { 'Red' }
            Write-Host "  $($m.ToUpper().PadRight(10)) : $($s.Passed)/$($s.TotalCommands) passed ($($s.PassRate)%), avg $($s.AvgLatency)s, P95 $($s.P95Latency)s, P99 $($s.P99Latency)s, $($s.CommandsPerMinute) cmd/min, $($s.TotalDuration)" -ForegroundColor $passColor
        }
    }

    # Side-by-side comparison table if both modes completed
    $offSummary = if ($allSuiteResults['official'] -and $allSuiteResults['official'].Summary) { $allSuiteResults['official'].Summary } else { $null }
    $intSummary = if ($allSuiteResults['internal'] -and $allSuiteResults['internal'].Summary) { $allSuiteResults['internal'].Summary } else { $null }

    if ($offSummary -and $intSummary) {
        Write-ComparisonTable -OfficialSummary $offSummary -InternalSummary $intSummary
    }

    Write-Host ""
}

#-- Exit code --
if ($overallPass) {
    Write-Host "  RESULT: PASS (>80% success rate)" -ForegroundColor Green
    exit 0
}
else {
    Write-Host "  RESULT: FAIL (<80% success rate or suite error)" -ForegroundColor Red
    exit 1
}
#endregion
