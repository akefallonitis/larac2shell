#Requires -Version 7.0
<#
.SYNOPSIS
    Live Response command execution engine — Official API and Internal API.

    Official API  (api.securitycenter.microsoft.com):
      - POST /machines/{id}/runliveresponse with Commands array
      - Supports multi-command batching (up to 5 per call) for chained execution
      - Polls /machineactions/{id} at configurable interval (default 2s)
      - Fetches output from GetLiveResponseResultDownloadLink(index=N)
      - Arbitrary commands via executor_b64.ps1 (Windows) / executor_b64.sh (Linux/macOS)

    Internal API  (security.microsoft.com/apiproxy/mtp/liveResponseApi/):
      - Persistent session via create_session (one per machine, 30-min inactivity timeout)
      - Per-command create_command with proper param_id/value pairs from command definitions
      - Polls commands/{id} at configurable interval (default 1s)
      - Native LR commands sent with resolved params/flags from cached command definitions
      - Arbitrary commands via: run executor_b64.ps1 -arguments <B64>
      - Session auto-reconnects on timeout, auth auto-refreshes on 401

.NOTES
    This file is dot-sourced into the main shell script scope.
    All functions from other modules (Rate-Limiter, Auth-Official, Auth-Internal,
    Get-Machines, Manage-Library, Manage-Actions) are visible in scope.
#>

Set-StrictMode -Off

#region ── State ─────────────────────────────────────────────────────────────

# Session cache: machineId -> session info hashtable
$script:LR_Sessions = @{}

# Overridable runtime defaults (set by shell config loading)
$script:LR_PollIntervalOfficial = 0   # 0 = use default (2s)
$script:LR_PollIntervalInternal = 0   # 0 = use default (1s)
$script:LR_CommandTimeout       = 0   # 0 = use default (1800s ceiling — let MDE server decide actual timeout)

# Prune stale sessions (called before each command to prevent memory leaks in long-running shells)
function _LR_PruneStaleSessions {
    $cutoff = (Get-Date).AddMinutes(-60)
    $stale = @($script:LR_Sessions.Keys | Where-Object {
        $s = $script:LR_Sessions[$_]
        $s.LastUsedAt -and $s.LastUsedAt -lt $cutoff
    })
    foreach ($mid in $stale) {
        Write-Verbose "[LR] Pruning stale session for $mid (unused >60 min)"
        $script:LR_Sessions.Remove($mid)
    }
}

# Last official action ID (for cancel/retry)
$script:LR_LastAction = $null

#endregion

#region ── Helpers ──────────────────────────────────────────────────────────

function _LR_IsWindows ([string]$OsPlatform) {
    # API returns 'Windows10', 'Windows11', 'WindowsServer2022', etc.
    $OsPlatform -like 'Windows*'
}

#endregion

#region ── Native LR command definitions ─────────────────────────────────────

$script:LR_NativeCmds = @(
    'processes', 'getfile', 'putfile', 'run', 'cd', 'dir', 'findfile',
    'registry', 'analyze', 'drivers', 'services', 'scheduledtasks',
    'startupfolders', 'connections', 'library', 'log', 'persistence',
    'prefetch', 'fileinfo', 'trace', 'remediate', 'undo', 'status',
    'jobs', 'fg'
)

$script:LR_Aliases = @{
    'ls'       = 'dir'
    'ps'       = 'processes'
    'download' = 'getfile'
    'process'  = 'processes'
    'netstat'  = 'connections'
}

# Windows-only native commands (warn when sent to non-Windows targets)
$script:LR_WindowsOnlyCmds = @('registry', 'scheduledtasks', 'drivers', 'startupfolders', 'prefetch')

# Per-command timeout overrides (seconds) for internal API
$script:LR_CmdTimeouts = @{
    'analyze'  = 600    # 10 min
    'findfile' = 1800   # 30 min (MS API limit)
    'trace'    = 600    # 10 min
    'getfile'  = 1800   # 30 min (MS API limit for file download)
}

#endregion

#region ── Public: Invoke-LRCommandOfficial ──────────────────────────────────

function Invoke-LRCommandOfficial {
    <#
    .SYNOPSIS
        Execute one or more commands via the Official MDE runliveresponse API.
        Handles arbitrary PS/bash commands transparently via B64 executor stub.

    .PARAMETER MachineId
        Target machine GUID.
    .PARAMETER Command
        Single command string, or array of command strings for batch execution.
        Native LR commands (getfile, putfile, run) are sent directly.
        Everything else is B64-encoded and run via executor stub.
    .PARAMETER OsPlatform
        'Windows' (default), 'Linux', or 'macOS'. Selects the right executor stub.
    .PARAMETER ScriptName
        Override executor script name (default: executor_b64.ps1 or executor_b64.sh).
    .PARAMETER NativeCommands
        Array of raw Command objects (type/params already built) -- sent as-is.
    .PARAMETER TimeoutSeconds
        Max wait for action completion. -1 = use config/default (300s).
    .PARAMETER PollIntervalSeconds
        How often to poll for completion. -1 = use config/default (2s).
    .PARAMETER Comment
        API comment field. Default: 'LaraC2 Shell'.

    .OUTPUTS
        Array of result objects: @{ Index; Command; Output; ExitCode; Status; Error }
    #>
    [CmdletBinding(DefaultParameterSetName = 'Command')]
    param(
        [Parameter(Mandatory)]
        [string]$MachineId,

        [Parameter(ParameterSetName = 'Command')]
        [string[]]$Command,

        [Parameter(ParameterSetName = 'Native', Mandatory)]
        [object[]]$NativeCommands,

        [string]$OsPlatform        = 'Windows',
        [string]$ScriptName,
        [int]$TimeoutSeconds       = -1,
        [int]$PollIntervalSeconds  = -1,
        [string]$Comment           = 'LaraC2 Shell'
    )

    # Apply config-driven or hardcoded defaults when not explicitly passed
    if ($TimeoutSeconds -le 0) {
        $TimeoutSeconds = if ($script:LR_CommandTimeout -gt 0) { $script:LR_CommandTimeout } else { 1800 }
    }
    if ($PollIntervalSeconds -le 0) {
        $PollIntervalSeconds = if ($script:LR_PollIntervalOfficial -gt 0) { $script:LR_PollIntervalOfficial } else { 2 }
    }

    $headers = Get-OfficialHeaders
    $baseUrl = Get-OfficialBaseUrl

    # Build commands array
    if ($PSCmdlet.ParameterSetName -eq 'Native') {
        $commands = @($NativeCommands)
    }
    else {
        $commands = @()
        foreach ($cmd in $Command) {
            $commands += _LR_BuildCommand -Cmd $cmd -OsPlatform $OsPlatform -ScriptName $ScriptName
        }
    }

    if ($commands.Count -eq 0) { return @() }

    # NOTE: Official API RunScript on Linux/macOS requires .sh stubs to be uploaded
    # via Internal API (portal) or manually via the Defender portal UI.
    # Official API library upload does NOT sync .sh files to non-Windows machines.
    # Once stubs are uploaded via Internal API, Official API RunScript works fine.
    # .sh stubs MUST have Unix line endings (LF, not CRLF) or bash will fail
    # with "ambiguous redirect" / "numeric argument required" errors.

    # Batch: max 5 commands per API call (official API limit)
    $results = @()
    $batches = @()
    for ($i = 0; $i -lt $commands.Count; $i += 5) {
        $end = [math]::Min($i + 4, $commands.Count - 1)
        $batches += , @($commands[$i..$end])
    }

    $cmdIndex = 0
    foreach ($batch in $batches) {
        $body = @{ Commands = @($batch); Comment = $Comment } | ConvertTo-Json -Depth 10

        # Build a summary for user feedback
        $cmdSummary = _LR_CommandSummary -Commands $batch

        $action = Invoke-MDERequest -Uri "$baseUrl/machines/$MachineId/runliveresponse" `
            -Method POST -Body $body -Headers $headers -IsLRCommand `
            -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }

        $script:LR_LastAction = $action.id
        $actionId = $action.id

        # Poll for completion with user feedback
        $status = _LR_PollAction -ActionId $actionId -Headers $headers -BaseUrl $baseUrl `
            -TimeoutSeconds $TimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds `
            -Summary $cmdSummary

        # Clear the progress line
        Write-Host "`r$(' ' * 80)`r" -NoNewline

        # Fetch output for each command in batch.
        # MS docs: "when a live response command fails all subsequent actions won't be executed."
        # Only fetch outputs for commands that actually ran; mark the rest as Skipped.
        $batchFailed = ($status -ne 'Succeeded')

        for ($bi = 0; $bi -lt $batch.Count; $bi++) {
            # Derive a human-readable command label
            $cmdLabel = ''
            if ($batch[$bi].params) {
                $argsParam = $batch[$bi].params | Where-Object { $_.key -eq 'Args' } | Select-Object -First 1
                $nameParam = $batch[$bi].params | Where-Object { $_.key -eq 'ScriptName' } | Select-Object -First 1
                if ($argsParam) {
                    $cmdLabel = $argsParam.value
                }
                elseif ($nameParam) {
                    $cmdLabel = $nameParam.value
                }
            }
            if (-not $cmdLabel) { $cmdLabel = $batch[$bi].type }

            if ($batchFailed -and $bi -gt 0) {
                # Prior command failed -- subsequent commands were never executed by the API
                $results += [PSCustomObject]@{
                    Index     = $cmdIndex
                    Command   = $cmdLabel
                    Output    = ''
                    ExitCode  = -1
                    Status    = 'Skipped'
                    Error     = 'Prior command in batch failed — subsequent commands not executed (MS API behavior)'
                    ErrorType = 'Skipped'
                }
            }
            else {
                $out = _LR_FetchOutput -ActionId $actionId -Index $bi -Headers $headers -BaseUrl $baseUrl

                # Determine error type categorization
                $errorType = 'None'
                if ($status -eq 'Timeout') { $errorType = 'Timeout' }
                elseif ($out.Error) { $errorType = 'CommandFailed' }

                # Check for Linux/macOS "script not found in library" errors
                # Fix: upload .sh stubs via Internal API (portal), not Official API
                if ($out.Error -match "wasn't found in the library" -and -not (_LR_IsWindows $OsPlatform)) {
                    Write-Warning "Library script not found on Linux/macOS target. Upload .sh stubs via the Defender portal or Internal API — Official API uploads don't sync to non-Windows machines."
                }

                $results += [PSCustomObject]@{
                    Index     = $cmdIndex
                    Command   = $cmdLabel
                    Output    = $out.Output
                    ExitCode  = $out.ExitCode
                    Status    = $status
                    Error     = $out.Error
                    ErrorType = $errorType
                }
            }
            $cmdIndex++
        }
    }

    return $results
}

#endregion

#region ── Public: Invoke-LRCommandInternal ──────────────────────────────────

function Invoke-LRCommandInternal {
    <#
    .SYNOPSIS
        Execute a command via the Internal MDE portal API (persistent session).
        Supports native LR commands + arbitrary commands via B64 executor.

    .PARAMETER MachineId
        Target machine GUID.
    .PARAMETER DeviceName
        Human-readable name (used for session display + create_session body).
    .PARAMETER Command
        Command string to execute.
    .PARAMETER OsPlatform
        'Windows' (default), 'Linux', or 'macOS'.
    .PARAMETER TimeoutSeconds
        Command timeout. -1 = use config/default (300s).
    .PARAMETER PollIntervalSeconds
        Poll interval. -1 = use config/default (1s).

    .OUTPUTS
        @{ Output; ExitCode; Status; Error; CurrentDir }
    #>
    param(
        [Parameter(Mandatory)]
        [string]$MachineId,

        [string]$DeviceName,

        [Parameter(Mandatory)]
        [string]$Command,

        [string]$OsPlatform       = 'Windows',
        [int]$TimeoutSeconds      = -1,
        [int]$PollIntervalSeconds = -1
    )

    # Apply config-driven or hardcoded defaults when not explicitly passed
    if ($TimeoutSeconds -le 0) {
        $TimeoutSeconds = if ($script:LR_CommandTimeout -gt 0) { $script:LR_CommandTimeout } else { 1800 }
    }
    if ($PollIntervalSeconds -le 0) {
        $PollIntervalSeconds = if ($script:LR_PollIntervalInternal -gt 0) { $script:LR_PollIntervalInternal } else { 1 }
    }

    # Prune stale sessions to prevent memory leaks in long-running shells
    _LR_PruneStaleSessions

    # Ensure LR session exists (auto-create / auto-reconnect)
    $session = _LR_EnsureInternalSession -MachineId $MachineId -DeviceName $DeviceName -OsPlatform $OsPlatform

    $rp      = Get-InternalRequestParams
    $baseUrl = Get-InternalBaseUrl
    $sid     = $session.SessionId
    $cwd     = $session.CurrentDir

    # Build command body -- native LR cmds with proper params, others via B64 executor
    $parsed = _LR_BuildInternalCommand -Cmd $Command -OsPlatform $OsPlatform -Cwd $cwd `
        -CommandDefs $session.CommandDefs

    # Determine per-command timeout override
    $cmdTimeout = $TimeoutSeconds
    $resolvedVerb = $parsed.DefinitionId
    if ($script:LR_CmdTimeouts.ContainsKey($resolvedVerb)) {
        $override = $script:LR_CmdTimeouts[$resolvedVerb]
        if ($override -gt $cmdTimeout) { $cmdTimeout = $override }
    }

    $createBody = @{
        session_id            = $sid
        command_definition_id = $parsed.DefinitionId
        params                = @($parsed.Params)
        flags                 = @($parsed.Flags)
        raw_command_line      = $parsed.RawLine
        current_directory     = $cwd
        background_mode       = $false
    } | ConvertTo-Json -Depth 10

    $createUri = "$baseUrl/create_command?session_id=$sid&useV3Api=true"

    # Submit the command with session-expired and auth-expired recovery
    $createResult = $null
    try {
        $createResult = Invoke-RestMethod -Uri $createUri -Method POST `
            -ContentType 'application/json' -Body $createBody `
            -WebSession $rp.WebSession -Headers $rp.Headers
    }
    catch {
        if (_LR_IsSessionExpired $_) {
            Write-Verbose "[LR] Session expired -- reconnecting..."
            $script:LR_Sessions.Remove($MachineId)
            Write-Host "[Session] Reconnecting (idle timeout)..." -ForegroundColor Cyan
            $session = _LR_EnsureInternalSession -MachineId $MachineId -DeviceName $DeviceName -OsPlatform $OsPlatform
            $sid = $session.SessionId
            # Rebuild body with new session ID
            $bodyObj = $createBody | ConvertFrom-Json
            $bodyObj.session_id = $sid
            $createBody = $bodyObj | ConvertTo-Json -Depth 10
            $rp = Get-InternalRequestParams
            $createResult = Invoke-RestMethod -Uri "$baseUrl/create_command?session_id=$sid&useV3Api=true" `
                -Method POST -ContentType 'application/json' -Body $createBody `
                -WebSession $rp.WebSession -Headers $rp.Headers
        }
        elseif (_LR_IsAuthExpired $_) {
            $reauthed = Invoke-InternalReauth
            if (-not $reauthed) { throw "Portal session expired. Re-run: connect -internal" }
            $rp = Get-InternalRequestParams
            $createResult = Invoke-RestMethod -Uri $createUri -Method POST `
                -ContentType 'application/json' -Body $createBody `
                -WebSession $rp.WebSession -Headers $rp.Headers
        }
        else { throw }
    }

    $cmdGuid = if ($createResult.command_id) { $createResult.command_id } else { $createResult.id }
    $pollUri = "$baseUrl/commands/${cmdGuid}?session_id=$sid&useV2Api=false&useV3Api=true"

    # Build summary for user feedback
    $cmdSummary = $parsed.RawLine
    if ($cmdSummary.Length -gt 60) { $cmdSummary = $cmdSummary.Substring(0, 57) + '...' }

    # Poll at configured interval (default 1s -- near-realtime)
    $startTime = Get-Date
    $cmdResult = $null
    $rp = Get-InternalRequestParams   # refresh in case XSRF rotated

    while (((Get-Date) - $startTime).TotalSeconds -lt $cmdTimeout) {
        Start-Sleep -Seconds $PollIntervalSeconds
        $elapsed = [math]::Floor(((Get-Date) - $startTime).TotalSeconds)
        Write-Host "`r[Executing] $cmdSummary... (${elapsed}s)" -NoNewline

        try {
            $cmdResult = Invoke-RestMethod -Uri $pollUri -Method GET `
                -ContentType 'application/json' `
                -WebSession $rp.WebSession -Headers $rp.Headers
        }
        catch {
            if (_LR_IsAuthExpired $_) {
                Invoke-InternalReauth | Out-Null
                $rp = Get-InternalRequestParams
                continue
            }
            if (_LR_IsSessionExpired $_) {
                # Session died mid-poll -- cannot recover this command
                Write-Host ""
                $script:LR_Sessions.Remove($MachineId)
                return @{
                    Index      = 0
                    Output     = ''
                    ExitCode   = -1
                    Status     = 'SessionExpired'
                    Error      = 'Session expired during command execution. Next command will auto-reconnect.'
                    CurrentDir = $cwd
                }
            }
            throw
        }

        if ($cmdResult.completed_on) { break }
    }

    # Clear the progress line
    Write-Host "`r$(' ' * 80)`r" -NoNewline

    # Update LastUsedAt on successful poll
    if ($script:LR_Sessions.ContainsKey($MachineId)) {
        $script:LR_Sessions[$MachineId].LastUsedAt = Get-Date
    }

    if (-not ($cmdResult -and $cmdResult.completed_on)) {
        return @{
            Index      = 0
            Output     = ''
            ExitCode   = -1
            Status     = 'Timeout'
            Error      = "Command timed out after ${cmdTimeout}s"
            CurrentDir = $cwd
        }
    }

    # Update current directory from command context
    $newDir = $null
    try { $newDir = $cmdResult.context.current_directory } catch {}
    if ($newDir -and $script:LR_Sessions.ContainsKey($MachineId)) {
        $script:LR_Sessions[$MachineId].CurrentDir = $newDir
    }

    # Handle getfile: detect download token and download file
    $downloadOutput = $null
    $downloadToken = $null
    try { $downloadToken = $cmdResult.context.download_token } catch {}
    if ($downloadToken) {
        $downloadOutput = _LR_DownloadInternalFile -Token $downloadToken -SessionId $sid `
            -BaseUrl $baseUrl -RequestParams $rp
    }

    # Extract output from outputs[] + powershell_transcript fallback
    $output = _LR_ExtractInternalOutput -Result $cmdResult

    # Merge download output if present
    $finalOutput = $output.Text
    if ($downloadOutput) {
        $finalOutput = if ($finalOutput) { "$finalOutput`n$downloadOutput" } else { $downloadOutput }
    }

    $currentDir = $cwd
    if ($newDir) { $currentDir = $newDir }

    return @{
        Index      = 0
        Output     = $finalOutput
        ExitCode   = $output.ExitCode
        Status     = if ($cmdResult.status -eq 1) { 'Succeeded' } else { 'Failed' }
        Error      = $output.Error
        CurrentDir = $currentDir
    }
}

#endregion

#region ── Public: Disconnect-LRSession ──────────────────────────────────────

function Disconnect-LRSession {
    <#
    .SYNOPSIS
        Cleanly disconnect a Live Response session.
    .PARAMETER MachineId
        Machine to disconnect. Defaults to current machine.
    #>
    param(
        [string]$MachineId
    )

    if (-not $MachineId) { $MachineId = Get-CurrentMachineId }
    if (-not $MachineId) {
        Write-Verbose "[LR] No machine specified for disconnect."
        return
    }

    $entry = $script:LR_Sessions[$MachineId]
    if (-not $entry) {
        Write-Verbose "[LR] No cached session for $MachineId."
        return
    }

    if ($script:ShellMode -eq 'internal') {
        # Internal: POST /close_session
        $sid = $entry.SessionId
        if ($sid) {
            try {
                $rp = Get-InternalRequestParams
                $baseUrl = Get-InternalBaseUrl
                $closeUri = "$baseUrl/close_session?useV2Api=false&useV3Api=true"
                $closeBody = @{ session_id = $sid } | ConvertTo-Json
                Invoke-RestMethod -Uri $closeUri -Method POST `
                    -ContentType 'application/json' -Body $closeBody `
                    -WebSession $rp.WebSession -Headers $rp.Headers | Out-Null
                Write-Verbose "[LR] Session $sid closed."
            }
            catch {
                Write-Verbose "[LR] close_session failed (may already be expired): $($_.Exception.Message)"
            }
        }
    }
    # Official mode: no explicit session to close (stateless per-action)

    $script:LR_Sessions.Remove($MachineId)
}

#endregion

#region ── Public: Invoke-LRCommandMultiMachine (non-interactive) ──────────

function Invoke-LRCommandMultiMachine {
    <#
    .SYNOPSIS
        Execute a command on multiple machines (non-interactive, pipeline-enabled).
        Inspired by XDRInternals Connect-XdrEndpointDeviceLiveResponse -NonInteractive.

    .DESCRIPTION
        Accepts machine objects via pipeline (from Get-MDEMachines) and executes the
        same command on each. Creates separate sessions per machine (Internal API) or
        separate actions per machine (Official API). Results include MachineName for
        identification.

    .PARAMETER Machine
        Machine object(s) from Get-MDEMachines. Supports pipeline input.
    .PARAMETER Command
        Command to execute on each machine.
    .PARAMETER TimeoutSeconds
        Per-command timeout. Default: 120s.

    .EXAMPLE
        # Run whoami on all active Windows machines
        Get-MDEMachines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } |
            Select-Object -First 3 |
            Invoke-LRCommandMultiMachine -Command 'whoami'

    .EXAMPLE
        # Non-interactive: store results
        $results = Get-MDEMachines | Where-Object healthStatus -eq 'Active' |
            Invoke-LRCommandMultiMachine -Command 'hostname'
        $results | Format-Table MachineName, Status, Output

    .OUTPUTS
        Array of @{ MachineName; MachineId; OsPlatform; Status; Output; Error; TimeMs }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [object]$Machine,

        [Parameter(Mandatory)]
        [string]$Command,

        [int]$TimeoutSeconds = 120
    )

    begin {
        $allResults = @()
        $machineCount = 0
    }

    process {
        $machineName = if ($Machine.computerDnsName) { $Machine.computerDnsName } else { $Machine.id }
        $machineId   = $Machine.id
        $osPlatform  = if ($Machine.osPlatform) { $Machine.osPlatform } else { 'Windows' }

        $machineCount++
        Write-Host "[Multi] [$machineCount] Executing on $machineName ($osPlatform)..." -ForegroundColor Cyan
        $sw = [System.Diagnostics.Stopwatch]::StartNew()

        try {
            if ($script:ShellMode -eq 'internal') {
                $r = Invoke-LRCommandInternal -MachineId $machineId -Command $Command `
                    -OsPlatform $osPlatform -TimeoutSeconds $TimeoutSeconds
            } else {
                $r = Invoke-LRCommandOfficial -MachineId $machineId -Command @($Command) `
                    -OsPlatform $osPlatform -TimeoutSeconds $TimeoutSeconds
                # Official returns array; take first result
                if ($r -is [array]) { $r = $r[0] }
            }
            $sw.Stop()

            $result = [PSCustomObject]@{
                MachineName = $machineName
                MachineId   = $machineId
                OsPlatform  = $osPlatform
                Status      = $r.Status
                Output      = $r.Output
                Error       = $r.Error
                TimeMs      = $sw.ElapsedMilliseconds
            }
        } catch {
            $sw.Stop()
            $result = [PSCustomObject]@{
                MachineName = $machineName
                MachineId   = $machineId
                OsPlatform  = $osPlatform
                Status      = 'Error'
                Output      = $null
                Error       = "$_"
                TimeMs      = $sw.ElapsedMilliseconds
            }
        }

        $statusColor = if ($result.Status -eq 'Succeeded') { 'Green' } else { 'Red' }
        Write-Host "[Multi] ${machineName}: $($result.Status) ($($result.TimeMs)ms)" -ForegroundColor $statusColor
        $allResults += $result
        $result  # Output to pipeline
    }

    end {
        if ($allResults.Count -gt 1) {
            Write-Host ""
            Write-Host "[Multi] Summary: $($allResults.Count) machines, $(@($allResults | Where-Object Status -eq 'Succeeded').Count) succeeded" -ForegroundColor Cyan
        }
    }
}

#endregion

#region ── Public: Get-LRCurrentDir ─────────────────────────────────────────

function Get-LRCurrentDir {
    <#
    .SYNOPSIS
        Returns current working directory for a machine's LR session.
        Falls back to OS-aware default.
    #>
    param([string]$MachineId)

    $s = $script:LR_Sessions[$MachineId]
    if ($s -and $s.CurrentDir) { return $s.CurrentDir }

    # OS-aware default
    $os = Get-CurrentMachineOs
    if ($os -and $os -notlike 'Windows*') { return '/' }
    return 'C:\'
}

function Reset-LRSessions {
    <# .SYNOPSIS Clear all cached LR sessions. #>
    $script:LR_Sessions = @{}
}

#endregion

#region ── Private: Session management (Internal API) ────────────────────────

function _LR_EnsureInternalSession {
    <#
    .SYNOPSIS
        Ensure an internal API LR session exists for the given machine.
        Creates a new session if none cached or if the cached session is stale.
        Waits for the auto-connect command to complete before returning.
    #>
    param(
        [string]$MachineId,
        [string]$DeviceName,
        [string]$OsPlatform = 'Windows'
    )

    $existing = $script:LR_Sessions[$MachineId]
    if ($existing) {
        # Check freshness: use LastUsedAt (more accurate than ConnectedAt)
        $lastUsed = $existing.LastUsedAt
        if ($lastUsed -and ((Get-Date) - $lastUsed).TotalMinutes -lt 25) {
            return $existing   # session still fresh (< 25 min, 5 min buffer before 30-min timeout)
        }
    }

    $displayName = if ($DeviceName) { $DeviceName } else { $MachineId }
    Write-Verbose "[LR] Creating internal session for $displayName..."

    $rp      = Get-InternalRequestParams
    $baseUrl = Get-InternalBaseUrl

    # Get machine_id (40-char hex device ID for internal API)
    $deviceId = Get-CurrentDeviceId
    if (-not $deviceId) { $deviceId = $MachineId }

    # Get machine last seen from our cache (NOT from official API)
    $lastSeen = [datetime]::UtcNow.ToString('o')
    if ($script:Mach_Cache) {
        $cached = $script:Mach_Cache | Where-Object {
            $_.id -eq $MachineId -or $_._senseMachineId -eq $deviceId
        } | Select-Object -First 1
        if ($cached -and $cached.lastSeen) {
            $lastSeen = "$($cached.lastSeen)"
        }
    }

    $createBody = @{
        machine_id       = $deviceId
        machine_last_seen = $lastSeen
    } | ConvertTo-Json

    $createUri = "$baseUrl/create_session?useV3Api=true&tenantIds=undefined"

    $response = $null
    try {
        $response = Invoke-RestMethod -Uri $createUri -Method POST `
            -ContentType 'application/json' -Body $createBody `
            -WebSession $rp.WebSession -Headers $rp.Headers
    }
    catch {
        if (_LR_IsAuthExpired $_) {
            $reauthed = Invoke-InternalReauth
            if (-not $reauthed) { throw "Portal session expired. Re-run: connect -internal" }
            $rp = Get-InternalRequestParams
            $response = Invoke-RestMethod -Uri $createUri -Method POST `
                -ContentType 'application/json' -Body $createBody `
                -WebSession $rp.WebSession -Headers $rp.Headers
        }
        else { throw }
    }

    $sid = $response.session_id
    Write-Verbose "[LR] Session created: $sid -- waiting for connection..."

    # Wait for auto-created 'connect' command to complete (max 180s)
    _LR_WaitForConnect -SessionId $sid -BaseUrl $baseUrl -DisplayName $displayName

    # Fetch command definitions and cache them
    $cmdDefs = _LR_FetchCommandDefs -SessionId $sid -BaseUrl $baseUrl

    # Set OS-aware initial CWD
    $initialCwd = if (_LR_IsWindows $OsPlatform) { 'C:\' } else { '/' }

    $now = Get-Date
    $entry = @{
        SessionId   = $sid
        DeviceId    = $deviceId
        ConnectedAt = $now
        LastUsedAt  = $now
        CurrentDir  = $initialCwd
        CommandDefs = $cmdDefs
        OsPlatform  = $OsPlatform
    }
    $script:LR_Sessions[$MachineId] = $entry
    Write-Verbose "[LR] Session connected: $sid"
    return $entry
}

function _LR_WaitForConnect {
    <#
    .SYNOPSIS
        Wait for the auto-created 'connect' command to complete after session creation.
        Polls the session's command list, then polls the connect command until completed_on is set.
        Timeout: 180s.
    #>
    param(
        [string]$SessionId,
        [string]$BaseUrl,
        [string]$DisplayName
    )

    $rp = Get-InternalRequestParams
    $listUri   = "$BaseUrl/sessions/$SessionId/commands/?session_id=$SessionId&useV2Api=false&useV3Api=true"
    $autoGuid  = $null
    $connected = $false
    $startTime = Get-Date

    while (((Get-Date) - $startTime).TotalSeconds -lt 180 -and -not $connected) {
        Start-Sleep -Seconds 2
        $elapsed = [math]::Floor(((Get-Date) - $startTime).TotalSeconds)
        Write-Host "`r[Session] Connecting to $DisplayName... (${elapsed}s)" -NoNewline

        if (-not $autoGuid) {
            try {
                $cmds = @(Invoke-RestMethod -Uri $listUri -Method GET `
                    -ContentType 'application/json' `
                    -WebSession $rp.WebSession -Headers $rp.Headers)
                if ($cmds.Count -gt 0) {
                    $autoCmd  = $cmds[0]
                    $autoGuid = if ($autoCmd.command_id) { $autoCmd.command_id } else { $autoCmd.id }
                    if ($autoCmd.completed_on) {
                        $connected = ($autoCmd.status -eq 1)
                        break
                    }
                }
            }
            catch {
                if (_LR_IsAuthExpired $_) {
                    Invoke-InternalReauth | Out-Null
                    $rp = Get-InternalRequestParams
                }
                continue
            }
        }

        if ($autoGuid) {
            try {
                $pollUri = "$BaseUrl/commands/${autoGuid}?session_id=$SessionId&useV2Api=false&useV3Api=true"
                $r = Invoke-RestMethod -Uri $pollUri -Method GET `
                    -ContentType 'application/json' `
                    -WebSession $rp.WebSession -Headers $rp.Headers
                if ($r.completed_on) {
                    $connected = ($r.status -eq 1)
                    break
                }
            }
            catch {
                if (_LR_IsAuthExpired $_) {
                    Invoke-InternalReauth | Out-Null
                    $rp = Get-InternalRequestParams
                }
                continue
            }
        }
    }

    # Clear progress line
    Write-Host "`r$(' ' * 80)`r" -NoNewline

    if (-not $connected) {
        throw "Live Response session failed to connect after 180s. Check device is online and SenseIR is running."
    }
}

function _LR_FetchCommandDefs {
    <#
    .SYNOPSIS
        Fetch command definitions from the internal API for a session.
        Returns the raw definitions array for use in command building.
    #>
    param(
        [string]$SessionId,
        [string]$BaseUrl
    )

    $rp  = Get-InternalRequestParams
    $uri = "$BaseUrl/get_command_definitions?session_id=$SessionId&useV2Api=false&useV3Api=true"

    try {
        $defs = Invoke-RestMethod -Uri $uri -Method GET `
            -ContentType 'application/json' `
            -WebSession $rp.WebSession -Headers $rp.Headers
        return $defs
    }
    catch {
        Write-Verbose "[LR] Failed to fetch command definitions: $($_.Exception.Message)"
        return $null
    }
}

#endregion

#region ── Private: Command builders (Official API) ─────────────────────────

function _LR_BuildCommand {
    <#
    .SYNOPSIS
        Build an official API command object from a user command string.
        Native LR commands map to proper type/params; everything else goes through B64 executor.
    #>
    param(
        [string]$Cmd,
        [string]$OsPlatform,
        [string]$ScriptName
    )

    $tokens = $Cmd.Trim() -split '\s+', 2
    $verb   = $tokens[0].ToLower()
    $rest   = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }

    # Resolve aliases
    if ($script:LR_Aliases.ContainsKey($verb)) {
        $verb = $script:LR_Aliases[$verb]
    }

    # OS-specific validation
    if ($verb -in $script:LR_WindowsOnlyCmds -and -not (_LR_IsWindows $OsPlatform)) {
        Write-Warning "[Command] '$verb' is Windows-only but target OS is $OsPlatform. Command may fail."
    }

    # Native LR commands -- map to proper API type/params
    # But NOT if the command contains pipes, semicolons, or PowerShell operators
    # (those are pipelines that need B64 wrapping, not native LR commands)
    $hasPipeline = $Cmd -match '\||\;|>>|`\$\('
    if ($verb -in $script:LR_NativeCmds -and -not $hasPipeline) {
        return _LR_BuildNativeCommand -Verb $verb -Rest $rest -OsPlatform $OsPlatform
    }

    # Everything else -- B64 executor
    $stub = if ($ScriptName) { $ScriptName }
            elseif (_LR_IsWindows $OsPlatform) { 'executor_b64.ps1' }
            else { 'executor_b64.sh' }

    # Size estimation for user awareness (not enforcement — API decides)
    $rawBytes = if (_LR_IsWindows $OsPlatform) { [Text.Encoding]::Unicode.GetByteCount($Cmd) * 4 / 3 }
                else { [Text.Encoding]::UTF8.GetByteCount($Cmd) * 4 / 3 }
    if ($rawBytes -gt 30000) {
        Write-Warning "[Command] Large payload (~$([math]::Round($rawBytes/1024))KB after B64). If rejected, consider splitting or using 'library upload' + 'run <script>'."
    }

    $b64 = _LR_B64Encode -Code $Cmd -Platform $OsPlatform

    return @{
        type   = 'RunScript'
        params = @(
            @{ key = 'ScriptName'; value = $stub },
            @{ key = 'Args';       value = $b64  }
        )
    }
}

function _LR_BuildNativeCommand {
    <#
    .SYNOPSIS
        Build an official API command object for a native LR command.
    #>
    param(
        [string]$Verb,
        [string]$Rest,
        [string]$OsPlatform
    )

    switch ($Verb) {
        'getfile' {
            return @{
                type   = 'GetFile'
                params = @( @{ key = 'Path'; value = $Rest.Trim() } )
            }
        }
        'putfile' {
            # putfile <FileName> [destination]
            $parts = $Rest.Trim() -split '\s+', 2
            $pms = @( @{ key = 'FileName'; value = $parts[0] } )
            if ($parts.Count -gt 1) {
                $pms += @{ key = 'Path'; value = $parts[1] }
            }
            return @{ type = 'PutFile'; params = $pms }
        }
        'run' {
            # run <ScriptName> [args]
            $parts = $Rest.Trim() -split '\s+', 2
            $pms = @( @{ key = 'ScriptName'; value = $parts[0] } )
            if ($parts.Count -gt 1) {
                $pms += @{ key = 'Args'; value = $parts[1] }
            }
            return @{ type = 'RunScript'; params = $pms }
        }
        default {
            # All other native commands: wrap via B64 executor (they don't have direct API types)
            $fullCmd = "$Verb $Rest".Trim()
            $stub = if (_LR_IsWindows $OsPlatform) { 'executor_b64.ps1' } else { 'executor_b64.sh' }
            $b64 = _LR_B64Encode -Code $fullCmd -Platform $OsPlatform
            return @{
                type   = 'RunScript'
                params = @(
                    @{ key = 'ScriptName'; value = $stub },
                    @{ key = 'Args';       value = $b64  }
                )
            }
        }
    }
}

#endregion

#region ── Private: Command builders (Internal API) ─────────────────────────

function _LR_BuildInternalCommand {
    <#
    .SYNOPSIS
        Build an internal API create_command body from a user command string.
        Resolves aliases, looks up command definitions, parses params/flags.
    #>
    param(
        [string]$Cmd,
        [string]$OsPlatform,
        [string]$Cwd,
        [object]$CommandDefs
    )

    $trimmedCmd = $Cmd.Trim()
    $tokens = $trimmedCmd -split '\s+', 2
    $verb   = $tokens[0].ToLower()
    $rest   = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }

    # Resolve aliases
    if ($script:LR_Aliases.ContainsKey($verb)) {
        $verb = $script:LR_Aliases[$verb]
    }

    # OS-specific validation
    if ($verb -in $script:LR_WindowsOnlyCmds -and -not (_LR_IsWindows $OsPlatform)) {
        Write-Warning "[Command] '$verb' is Windows-only but target OS is $OsPlatform. Command may fail."
    }

    # Check if this is a native LR command
    # Skip native routing if command has pipes/semicolons (PowerShell pipeline → B64 wrap)
    $hasPipeline = $trimmedCmd -match '\||\;|>>|`\$\('
    if ($verb -in $script:LR_NativeCmds -and -not $hasPipeline) {
        # Parse using command definitions if available
        $parsed = _LR_ParseCommandArgs -RawCommand $trimmedCmd -CommandDefs $CommandDefs
        return $parsed
    }

    # Arbitrary command -- run executor_b64.ps1/sh via internal 'run' command
    $stub = if (_LR_IsWindows $OsPlatform) { 'executor_b64.ps1' } else { 'executor_b64.sh' }

    # Size estimation for user awareness (not enforcement — API decides)
    $rawBytes = if (_LR_IsWindows $OsPlatform) { [Text.Encoding]::Unicode.GetByteCount($Cmd) * 4 / 3 }
                else { [Text.Encoding]::UTF8.GetByteCount($Cmd) * 4 / 3 }
    if ($rawBytes -gt 30000) {
        Write-Warning "[Command] Large payload (~$([math]::Round($rawBytes/1024))KB after B64). If rejected, consider splitting or using 'library upload' + 'run <script>'."
    }

    $b64  = _LR_B64Encode -Code $Cmd -Platform $OsPlatform

    # Build command using actual param IDs from command definitions
    # API 'run' command expects: id=<scriptName>, parameters=<args>
    $runParamIds = @{ script = 'id'; args = 'parameters' }  # defaults
    if ($CommandDefs) {
        try {
            $defList = if ($CommandDefs -is [array]) { $CommandDefs } else { @($CommandDefs) }
            $runDef = $defList | Where-Object { $_.command_definition_id -eq 'run' -or $_.name -eq 'run' } | Select-Object -First 1
            if ($runDef -and $runDef.params) {
                $p0 = $runDef.params[0]
                $p1 = if ($runDef.params.Count -gt 1) { $runDef.params[1] } else { $null }
                if ($p0.param_id) { $runParamIds.script = $p0.param_id }
                if ($p1 -and $p1.param_id) { $runParamIds.args = $p1.param_id }
            }
        } catch {
            Write-Verbose "[LR] Failed to resolve run param IDs from CommandDefs: $_"
        }
    }

    return @{
        DefinitionId = 'run'
        Params       = @(
            @{ param_id = $runParamIds.script; value = $stub },
            @{ param_id = $runParamIds.args;   value = $b64 }
        )
        Flags        = @()
        RawLine      = "run $stub -parameters `"$b64`""
    }
}

function _LR_ParseCommandArgs {
    <#
    .SYNOPSIS
        Parse a raw command string using the cached command definitions.
        Tokenizes the input respecting quoted strings, resolves aliases,
        looks up the command definition, and classifies tokens as flags,
        named params, or positional params.
    .OUTPUTS
        @{ DefinitionId; Params=@({param_id; value}); Flags=@(string); RawLine }
    #>
    param(
        [string]$RawCommand,
        [object]$CommandDefs
    )

    # Tokenize respecting single and double quotes
    $rawTokens = _LR_Tokenize -CommandLine $RawCommand
    if ($rawTokens.Count -eq 0) {
        return @{ DefinitionId = ''; Params = @(); Flags = @(); RawLine = $RawCommand }
    }

    $verb = $rawTokens[0].ToLower()
    $argTokens = @()
    if ($rawTokens.Count -gt 1) {
        $argTokens = @($rawTokens[1..($rawTokens.Count - 1)])
    }

    # Resolve alias
    if ($script:LR_Aliases.ContainsKey($verb)) {
        $verb = $script:LR_Aliases[$verb]
    }

    # Look up command definition
    $cmdDef = $null
    if ($CommandDefs) {
        $defList = if ($CommandDefs -is [array]) { $CommandDefs } else { @($CommandDefs) }
        foreach ($d in $defList) {
            if (-not $d) { continue }
            $defName = $null
            if ($d.name) { $defName = $d.name }
            elseif ($d.command_definition_id) { $defName = $d.command_definition_id }
            if ($defName -and ($defName.ToLower() -eq $verb)) {
                $cmdDef = $d
                break
            }
        }
    }

    $params = @()
    $flags  = @()

    if ($cmdDef) {
        # Extract known flags from definition
        $knownFlags = @()
        if ($cmdDef.flags) {
            foreach ($f in $cmdDef.flags) {
                $fn = if ($f.name) { $f.name } elseif ($f.flag_id) { $f.flag_id } else { "$f" }
                $knownFlags += $fn.ToLower()
            }
        }

        # Extract known params from definition (ordered)
        $knownParams = @()
        if ($cmdDef.params) {
            foreach ($p in $cmdDef.params) {
                $pn = if ($p.param_id) { $p.param_id } elseif ($p.name) { $p.name } else { "$p" }
                $knownParams += $pn
            }
        }

        # Classify arg tokens
        $positionalIndex = 0
        $i = 0
        while ($i -lt $argTokens.Count) {
            $tok = $argTokens[$i]

            # Check if it's a flag (starts with - and matches a known flag)
            if ($tok.StartsWith('-')) {
                $flagName = $tok.TrimStart('-').ToLower()
                if ($flagName -in $knownFlags) {
                    $flags += $flagName
                    $i++
                    continue
                }

                # Check if it's a named param (starts with - and matches a known param)
                $matchedParam = $null
                foreach ($kp in $knownParams) {
                    if ($kp.ToLower() -eq $flagName) {
                        $matchedParam = $kp
                        break
                    }
                }
                if ($matchedParam -and ($i + 1) -lt $argTokens.Count) {
                    $params += @{ param_id = $matchedParam; value = $argTokens[$i + 1] }
                    $i += 2
                    continue
                }
            }

            # Positional param -- map to next unfilled param from definition
            $usedParamIds = @($params | ForEach-Object { $_.param_id })
            $nextParam = $null
            foreach ($kp in $knownParams) {
                if ($kp -notin $usedParamIds) {
                    $nextParam = $kp
                    break
                }
            }
            if ($nextParam) {
                $params += @{ param_id = $nextParam; value = $tok }
            }
            else {
                # No more defined params -- add as generic positional
                $params += @{ param_id = "arg$positionalIndex"; value = $tok }
            }
            $positionalIndex++
            $i++
        }
    }
    else {
        # No definition found -- basic heuristic parsing
        $i = 0
        $positionalIndex = 0
        while ($i -lt $argTokens.Count) {
            $tok = $argTokens[$i]
            if ($tok.StartsWith('-') -and ($i + 1) -lt $argTokens.Count -and -not $argTokens[$i + 1].StartsWith('-')) {
                $paramName = $tok.TrimStart('-')
                $params += @{ param_id = $paramName; value = $argTokens[$i + 1] }
                $i += 2
            }
            elseif ($tok.StartsWith('-')) {
                $flags += $tok.TrimStart('-')
                $i++
            }
            else {
                $params += @{ param_id = "arg$positionalIndex"; value = $tok }
                $positionalIndex++
                $i++
            }
        }
    }

    return @{
        DefinitionId = $verb
        Params       = $params
        Flags        = $flags
        RawLine      = $RawCommand.Trim()
    }
}

function _LR_Tokenize {
    <#
    .SYNOPSIS
        Tokenize a command string respecting single and double quotes.
        Returns an array of token strings with quotes stripped.
    #>
    param([string]$CommandLine)

    $tokens = @()
    $current = [System.Text.StringBuilder]::new()
    $inSingle = $false
    $inDouble = $false
    $i = 0

    while ($i -lt $CommandLine.Length) {
        $c = $CommandLine[$i]

        if ($c -eq "'" -and -not $inDouble) {
            $inSingle = -not $inSingle
            $i++
            continue
        }
        if ($c -eq '"' -and -not $inSingle) {
            $inDouble = -not $inDouble
            $i++
            continue
        }
        if ($c -eq ' ' -and -not $inSingle -and -not $inDouble) {
            if ($current.Length -gt 0) {
                $tokens += $current.ToString()
                $current = [System.Text.StringBuilder]::new()
            }
            $i++
            continue
        }
        $null = $current.Append($c)
        $i++
    }
    if ($current.Length -gt 0) {
        $tokens += $current.ToString()
    }

    return , $tokens  # comma operator forces array return (prevents single-element unwrapping)
}

#endregion

#region ── Private: B64 encoding ────────────────────────────────────────────

function _LR_B64Encode {
    <#
    .SYNOPSIS
        Platform-aware Base64 encoding.
        Windows: UTF-16-LE for PowerShell endpoints.
        Linux/macOS: UTF-8 for bash endpoints.
    #>
    param(
        [string]$Code,
        [string]$Platform
    )

    if (_LR_IsWindows $Platform) {
        return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
    }
    else {
        return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Code))
    }
}

#endregion

#region ── Private: Official API polling + output ────────────────────────────

function _LR_PollAction {
    <#
    .SYNOPSIS
        Poll the official API for action completion with user feedback.
    #>
    param(
        $ActionId,
        $Headers,
        $BaseUrl,
        $TimeoutSeconds,
        $PollIntervalSeconds,
        [string]$Summary = ''
    )

    $startTime = Get-Date
    $deadline  = $startTime.AddSeconds($TimeoutSeconds)

    while ((Get-Date) -lt $deadline) {
        $elapsed = [math]::Floor(((Get-Date) - $startTime).TotalSeconds)
        $displaySummary = if ($Summary) { $Summary } else { $ActionId }
        Write-Host "`r[Executing] $displaySummary... (${elapsed}s)" -NoNewline

        try {
            $st = Invoke-MDERequest -Uri "$BaseUrl/machineactions/$ActionId" -Headers $Headers `
                -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }

            if ($st.status -in @('Succeeded', 'Failed', 'Cancelled', 'TimeOut')) {
                return $st.status
            }
        }
        catch {
            $httpCode = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
            if ($httpCode -eq 401) { Ensure-OfficialToken }
        }

        Start-Sleep -Seconds $PollIntervalSeconds
    }

    return 'Timeout'
}

function _LR_FetchOutput {
    <#
    .SYNOPSIS
        Fetch command output from the official API via the download link.
        Parses JSON blob (script_output, script_errors, exit_code).
    #>
    param($ActionId, $Index, $Headers, $BaseUrl)

    try {
        $dl = Invoke-MDERequest `
            -Uri "$BaseUrl/machineactions/$ActionId/GetLiveResponseResultDownloadLink(index=$Index)" `
            -Headers $Headers `
            -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }

        $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
        if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }

        # Clean null bytes from the raw content
        $raw = $raw -replace '\x00', ''

        if ($raw -match '^\s*\{') {
            $p = $raw | ConvertFrom-Json

            $rawOut = if ($null -ne $p.script_output) { $p.script_output } else { '' }
            $rawErr = if ($null -ne $p.script_errors) { $p.script_errors } else { '' }
            $exitCode = if ($null -ne $p.exit_code) { $p.exit_code } else { 0 }

            # Clean escaped newlines and null bytes
            $out = $rawOut -replace '\\n', "`n" -replace '\\u0000', '' -replace '\x00', ''
            $err = $rawErr -replace '\\n', "`n" -replace '\\u0000', '' -replace '\x00', ''

            return @{ Output = $out; ExitCode = $exitCode; Error = $err }
        }

        return @{ Output = $raw; ExitCode = 0; Error = '' }
    }
    catch {
        return @{ Output = ''; ExitCode = -1; Error = "Output fetch failed: $($_.Exception.Message)" }
    }
}

function _LR_CommandSummary {
    <#
    .SYNOPSIS
        Build a short summary string from a batch of official API commands for display.
    #>
    param([object[]]$Commands)

    $parts = @()
    foreach ($cmd in $Commands) {
        $label = ''
        if ($cmd.params) {
            $nameParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' } | Select-Object -First 1
            if ($nameParam) { $label = $nameParam.value }
        }
        if (-not $label) { $label = $cmd.type }
        $parts += $label
    }

    $summary = $parts -join ', '
    if ($summary.Length -gt 60) { $summary = $summary.Substring(0, 57) + '...' }
    return $summary
}

#endregion

#region ── Private: Internal API output extraction ───────────────────────────

function _LR_ExtractInternalOutput {
    <#
    .SYNOPSIS
        Parse the internal API command result.
        Handles outputs[] array (data_type: table, object, string) and
        falls back to powershell_transcript if outputs[] is empty.
    #>
    param($Result)

    $text = ''
    $err  = ''
    $exit = 0

    # Extract errors from errors[] array
    if ($Result.errors) {
        $errParts = @()
        foreach ($e in $Result.errors) {
            $msg = if ($e.message) { $e.message } elseif ($e.error_message) { $e.error_message } else { "$e" }
            $errParts += $msg
        }
        $err = $errParts -join "`n"
        if ($err) { $exit = 1 }
    }

    # Process outputs[] array
    if ($Result.outputs) {
        foreach ($item in $Result.outputs) {
            $d = $item.data
            if ($null -eq $d) { continue }

            switch ($item.data_type) {
                'table' {
                    # Table data: format as table
                    try {
                        $text += ($d | Format-Table -AutoSize | Out-String).Trim() + "`n"
                    }
                    catch {
                        $text += ($d | Out-String).Trim() + "`n"
                    }
                }
                'object' {
                    # Object data: format as list
                    try {
                        $text += ($d | Format-List | Out-String).Trim() + "`n"
                    }
                    catch {
                        $text += ($d | Out-String).Trim() + "`n"
                    }
                }
                default {
                    # String or other: output as-is
                    if ($d -is [array]) {
                        $text += ($d -join "`n") + "`n"
                    }
                    else {
                        $text += "$d`n"
                    }
                }
            }
        }
    }

    # Fallback: extract from powershell_transcript
    if (-not $text -and $Result.powershell_transcript) {
        $lines = $Result.powershell_transcript -split "`n"
        $inOutput = $false
        foreach ($line in $lines) {
            if ($line -match '^\*{6,}') {
                $inOutput = $true
                continue
            }
            if ($inOutput) { $text += "$line`n" }
        }
    }

    return @{
        Text     = $text.TrimEnd()
        ExitCode = $exit
        Error    = $err
    }
}

function _LR_DownloadInternalFile {
    <#
    .SYNOPSIS
        Download a file via the internal API download_file endpoint.
        Used when a getfile command completes and provides a download_token.
    #>
    param(
        [string]$Token,
        [string]$SessionId,
        [string]$BaseUrl,
        $RequestParams
    )

    $downloadUri = "$BaseUrl/download_file?token=$Token&session_id=$SessionId&useV2Api=false&useV3Api=true"

    try {
        $response = Invoke-WebRequest -Uri $downloadUri -Method GET `
            -WebSession $RequestParams.WebSession -Headers $RequestParams.Headers `
            -UseBasicParsing

        # Determine filename from Content-Disposition header or fallback
        $fileName = 'downloaded_file'
        $cdHeader = $null
        try { $cdHeader = $response.Headers['Content-Disposition'] } catch {}
        if ($cdHeader) {
            $cdStr = if ($cdHeader -is [array]) { $cdHeader[0] } else { "$cdHeader" }
            if ($cdStr -match 'filename[*]?="?([^";]+)"?') {
                $fileName = $Matches[1]
            }
        }

        # Save to current directory
        $outPath = Join-Path (Get-Location).Path $fileName
        [System.IO.File]::WriteAllBytes($outPath, $response.Content)
        return "File downloaded: $outPath ($([math]::Round($response.Content.Length / 1024, 1)) KB)"
    }
    catch {
        return "File download failed: $($_.Exception.Message)"
    }
}

#endregion

#region ── Private: Error classifiers ────────────────────────────────────────

function _LR_IsSessionExpired {
    <#
    .SYNOPSIS
        Check if an error indicates an expired or invalid LR session.
    #>
    param($Err)

    $edMsg = ''
    if ($null -ne $Err.ErrorDetails) {
        $edMsg = "$($Err.ErrorDetails.Message)"
    }
    $msg = "$($Err.Exception.Message)$edMsg"
    return ($msg -match 'session.*not.*found|SessionNotFound|session.*expired|invalid.*session')
}

function _LR_IsAuthExpired {
    <#
    .SYNOPSIS
        Check if an error indicates expired auth (HTTP 401 or 403).
    #>
    param($Err)

    $code = try { [int]$Err.Exception.Response.StatusCode } catch { 0 }
    return ($code -eq 401 -or $code -eq 403)
}

#endregion

# Note: No Export-ModuleMember -- this file is dot-sourced, not imported as a module.
# All functions are visible in the calling scope.
