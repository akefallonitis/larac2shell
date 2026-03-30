#Requires -Version 7.0
<#
.SYNOPSIS
    LaraC2 Shell stress test -- measures command execution throughput and reliability.
    Tests both Official and Internal API modes with timing statistics.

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
.PARAMETER Verbose
    Show detailed output for each command.

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode both -Rounds 20

.EXAMPLE
    pwsh tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode official -Machine blackhat -Rounds 5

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

    [switch]$SkipEdgeCases
)

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'

#region -- Bootstrap: load shell modules ----------------------------------------
$repoRoot   = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$shellDir   = Join-Path $repoRoot 'shell'
$modulesDir = Join-Path $shellDir 'modules'
$resultsDir = Join-Path $repoRoot 'tests' 'results'

if (-not (Test-Path $resultsDir)) { New-Item -ItemType Directory -Path $resultsDir -Force | Out-Null }

foreach ($mod in @('Rate-Limiter','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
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
    $pad = $Label.PadRight(17)
    Write-Host "  ${pad}: $Value" -ForegroundColor $Color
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

#region -- Run one complete mode test -------------------------------------------
function Invoke-StressSuite {
    <#
    .SYNOPSIS Run all stress test rounds for a single API mode.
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

            $authParams = @{}
            if ($xdrPath) { $authParams['XdrModulePath'] = $xdrPath }

            if ($cfgInt.estsCookie -and "$($cfgInt.estsCookie)" -ne '') {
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

    $suiteEnd = Get-Date
    $suiteDuration = $suiteEnd - $suiteStart

    #-- Compute summary statistics --
    $total     = $allResults.Count
    $passed    = @($allResults | Where-Object { $_.Success -eq $true }).Count
    $failed    = @($allResults | Where-Object { $_.Success -eq $false -and $_.Error -eq '' }).Count
    $errors    = @($allResults | Where-Object { $_.Success -eq $false -and $_.Error -ne '' }).Count
    $durations = @($allResults | Where-Object { $_.DurationSec -gt 0 } | ForEach-Object { $_.DurationSec })

    $avgLatency = 0
    $minLatency = 0
    $maxLatency = 0
    $p95Latency = 0

    if ($durations.Count -gt 0) {
        $sorted = $durations | Sort-Object
        $avgLatency = [math]::Round(($sorted | Measure-Object -Average).Average, 1)
        $minLatency = [math]::Round($sorted[0], 1)
        $maxLatency = [math]::Round($sorted[-1], 1)
        $p95Index   = [math]::Floor($sorted.Count * 0.95)
        if ($p95Index -ge $sorted.Count) { $p95Index = $sorted.Count - 1 }
        $p95Latency = [math]::Round($sorted[$p95Index], 1)
    }

    $rateLimitHits = @($allResults | Where-Object { $_.RateLimitHit -eq $true }).Count
    $totalRetries  = ($allResults | Measure-Object -Property Retries -Sum).Sum
    if ($null -eq $totalRetries) { $totalRetries = 0 }

    $passRate = if ($total -gt 0) { [math]::Round(($passed / $total) * 100, 0) } else { 0 }
    $failRate = if ($total -gt 0) { [math]::Round(($failed / $total) * 100, 0) } else { 0 }
    $errRate  = if ($total -gt 0) { [math]::Round(($errors / $total) * 100, 0) } else { 0 }

    $durationStr = ''
    if ($suiteDuration.TotalMinutes -ge 1) {
        $durationStr = "$([math]::Floor($suiteDuration.TotalMinutes))m $($suiteDuration.Seconds)s"
    }
    else {
        $durationStr = "$([math]::Round($suiteDuration.TotalSeconds, 1))s"
    }

    $summary = @{
        Mode           = $TestMode
        Machine        = $machName
        Os             = $machOs
        Rounds         = $Rounds
        TotalCommands  = $total
        Passed         = $passed
        PassRate       = $passRate
        Failed         = $failed
        FailRate       = $failRate
        Errors         = $errors
        ErrorRate      = $errRate
        AvgLatency     = $avgLatency
        MinLatency     = $minLatency
        MaxLatency     = $maxLatency
        P95Latency     = $p95Latency
        RateLimitHits  = $rateLimitHits
        TotalRetries   = $totalRetries
        TotalDuration  = $durationStr
        StartTime      = $suiteStart.ToString('o')
        EndTime        = $suiteEnd.ToString('o')
    }

    #-- Print summary --
    Write-Host ""
    $bar = [string]::new([char]0x2550, 65)
    $div = [string]::new([char]0x2500, 65)
    Write-Host "  $bar" -ForegroundColor Cyan
    Write-Host "    LaraC2 Shell Stress Test Results" -ForegroundColor Cyan
    Write-Host "  $bar" -ForegroundColor Cyan
    Write-Status 'Mode'           $TestMode
    Write-Status 'Machine'        "$machName ($machOs)"
    Write-Status 'Rounds'         "$Rounds"
    Write-Status 'Total Commands' "$total"
    Write-Divider
    $passColor = if ($passRate -ge 80) { 'Green' } elseif ($passRate -ge 50) { 'Yellow' } else { 'Red' }
    Write-Status 'Passed'         "$passed ($passRate%)" -Color $passColor
    Write-Status 'Failed'         "$failed ($failRate%)" -Color $(if ($failed -gt 0) { 'Red' } else { 'Green' })
    Write-Status 'Errors'         "$errors ($errRate%)" -Color $(if ($errors -gt 0) { 'Yellow' } else { 'Green' })
    Write-Divider
    Write-Status 'Avg Latency'    "${avgLatency}s"
    Write-Status 'Min Latency'    "${minLatency}s"
    Write-Status 'Max Latency'    "${maxLatency}s"
    Write-Status 'P95 Latency'    "${p95Latency}s"
    Write-Divider
    Write-Status 'Rate Limit Hits' "$rateLimitHits"
    Write-Status 'Retries'         "$totalRetries"
    Write-Status 'Total Duration'  "$durationStr"
    Write-Host "  $bar" -ForegroundColor Cyan
    Write-Host ""

    return @{
        Mode      = $TestMode
        Machine   = $machName
        Os        = $machOs
        Error     = $null
        Results   = @($allResults)
        Summary   = $summary
    }
}
#endregion

#region -- Main execution -------------------------------------------------------
$timestamp = (Get-Date).ToString('yyyyMMdd_HHmmss')

Write-Banner 'LaraC2 Shell Stress Test'
Write-Host "  Config  : $Config" -ForegroundColor DarkGray
Write-Host "  Mode    : $Mode" -ForegroundColor DarkGray
Write-Host "  Rounds  : $Rounds" -ForegroundColor DarkGray
Write-Host "  Machine : $(if ($Machine) { $Machine } else { '(auto-select)' })" -ForegroundColor DarkGray
Write-Host ""

# Validate config file exists
if (-not (Test-Path $Config)) {
    Write-Host "  [FATAL] Config file not found: $Config" -ForegroundColor Red
    exit 1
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

    # Save per-mode JSON
    $jsonFile = Join-Path $resultsDir "stress_${m}_${timestamp}.json"
    $jsonPayload = @{
        TestType  = 'LaraC2ShellStress'
        Mode      = $m
        Timestamp = $timestamp
        Config    = $Config
        Rounds    = $Rounds
        Machine   = $suiteResult.Machine
        Os        = $suiteResult.Os
        Error     = $suiteResult.Error
        Summary   = $suiteResult.Summary
        Results   = $suiteResult.Results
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
            Write-Host "  $($m.ToUpper().PadRight(10)) : $($s.Passed)/$($s.TotalCommands) passed ($($s.PassRate)%), avg $($s.AvgLatency)s, P95 $($s.P95Latency)s, $($s.TotalDuration)" -ForegroundColor $passColor
        }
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
