#Requires -Version 7.0
<#
.SYNOPSIS
    Live Response command execution — Official API and Internal API.

    Official API  (api.securitycenter.microsoft.com):
      - POST /machines/{id}/runliveresponse with Commands array
      - Supports multi-command batching (up to 5 per call) for chained execution
      - Polls /machineactions/{id} at 2s intervals (aggressive, near-realtime)
      - Fetches output from GetLiveResponseResultDownloadLink(index=N)
      - Arbitrary commands via executor_b64.ps1 (Windows) / executor_b64.sh (Linux/macOS)

    Internal API  (security.microsoft.com/apiproxy/mtp/liveResponseApi/):
      - Persistent session via create_session (one per machine, 30-min inactivity timeout)
      - Per-command create_command → poll commands/{id} at 1s intervals
      - Native LR commands (processes, getfile, cd, dir, run, etc.) sent directly
      - Arbitrary commands via: run executor_b64.ps1 -ScriptArgs <B64>
      - Session auto-reconnects on timeout
#>

Set-StrictMode -Off

#region ── State ─────────────────────────────────────────────────────────────
$script:LR_Sessions            = @{}    # machineId → @{ SessionId; ConnectedAt; CurrentDir }
$script:LR_LastAction          = $null
# Overridable runtime defaults (set by _Connect when config file loaded)
$script:LR_PollIntervalOfficial = 0    # 0 = use function default (2s)
$script:LR_PollIntervalInternal = 0    # 0 = use function default (1s)
$script:LR_CommandTimeout       = 0    # 0 = use function default (300s)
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
        Array of raw Command objects (type/params already built) — sent as-is.
    .PARAMETER TimeoutSeconds
        Max wait for action completion. Default 300s.
    .PARAMETER PollIntervalSeconds
        How often to poll for completion. Default 2s (aggressive).
    .PARAMETER Comment
        API comment field. Default: 'MDE Shell'.

    .OUTPUTS
        Array of result objects: @{ Index; Command; Output; ExitCode; Status; Error }
    #>
    [CmdletBinding(DefaultParameterSetName='Command')]
    param(
        [Parameter(Mandatory)][string]$MachineId,
        [Parameter(ParameterSetName='Command')][string[]]$Command,
        [Parameter(ParameterSetName='Native', Mandatory)][object[]]$NativeCommands,
        [string]$OsPlatform = 'Windows',
        [string]$ScriptName,
        [int]$TimeoutSeconds      = -1,   # -1 = use config/default
        [int]$PollIntervalSeconds = -1,   # -1 = use config/default
        [string]$Comment          = 'MDE Shell'
    )

    # Apply config-driven or hardcoded defaults when not explicitly passed
    if ($TimeoutSeconds      -le 0) { $TimeoutSeconds      = if ($script:LR_CommandTimeout       -gt 0) { $script:LR_CommandTimeout       } else { 300 } }
    if ($PollIntervalSeconds -le 0) { $PollIntervalSeconds = if ($script:LR_PollIntervalOfficial -gt 0) { $script:LR_PollIntervalOfficial } else {   2 } }

    $headers = Get-OfficialHeaders
    $baseUrl = Get-OfficialBaseUrl

    # Build commands array
    if ($PSCmdlet.ParameterSetName -eq 'Native') {
        $commands = @($NativeCommands)
    } else {
        $commands = @()
        foreach ($cmd in $Command) {
            $commands += _LR_BuildCommand -Cmd $cmd -OsPlatform $OsPlatform -ScriptName $ScriptName
        }
    }

    if ($commands.Count -eq 0) { return @() }

    # Batch: max 5 commands per API call (official API limit)
    $results = @()
    $batches  = @()
    for ($i = 0; $i -lt $commands.Count; $i += 5) {
        $end = [math]::Min($i + 4, $commands.Count - 1)
        $batches += ,@($commands[$i..$end])
    }

    $cmdIndex = 0
    foreach ($batch in $batches) {
        $body = @{ Commands = @($batch); Comment = $Comment } | ConvertTo-Json -Depth 10

        $action = Invoke-MDERequest -Uri "$baseUrl/machines/$MachineId/runliveresponse" `
            -Method POST -Body $body -Headers $headers -IsLRCommand `
            -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }

        $script:LR_LastAction = $action.id
        $actionId = $action.id

        # Poll for completion
        $status = _LR_PollAction -ActionId $actionId -Headers $headers -BaseUrl $baseUrl `
            -TimeoutSeconds $TimeoutSeconds -PollIntervalSeconds $PollIntervalSeconds

        # Fetch output for each command in batch
        for ($i = 0; $i -lt $batch.Count; $i++) {
            $out = _LR_FetchOutput -ActionId $actionId -Index $i -Headers $headers -BaseUrl $baseUrl
            $results += [PSCustomObject]@{
                Index   = $cmdIndex
                Command = if ($batch[$i].params) {
                              ($batch[$i].params | Where-Object key -eq 'Args' | Select-Object -First 1).value
                          } else { $batch[$i].type }
                Output  = $out.Output
                ExitCode = $out.ExitCode
                Status  = $status
                Error   = $out.Error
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
        Command timeout. Default 300s.
    .PARAMETER PollIntervalSeconds
        Poll interval. Default 1s (near-realtime for internal API).

    .OUTPUTS
        @{ Output; ExitCode; Status; Error; Transcript; CurrentDir }
    #>
    param(
        [Parameter(Mandatory)][string]$MachineId,
        [string]$DeviceName,
        [Parameter(Mandatory)][string]$Command,
        [string]$OsPlatform        = 'Windows',
        [int]$TimeoutSeconds       = -1,   # -1 = use config/default
        [int]$PollIntervalSeconds  = -1    # -1 = use config/default
    )

    # Apply config-driven or hardcoded defaults when not explicitly passed
    if ($TimeoutSeconds      -le 0) { $TimeoutSeconds      = if ($script:LR_CommandTimeout       -gt 0) { $script:LR_CommandTimeout       } else { 300 } }
    if ($PollIntervalSeconds -le 0) { $PollIntervalSeconds = if ($script:LR_PollIntervalInternal -gt 0) { $script:LR_PollIntervalInternal } else {   1 } }

    # Ensure LR session exists (auto-create / auto-reconnect)
    $session = _LR_EnsureInternalSession -MachineId $MachineId -DeviceName $DeviceName

    $rp      = Get-InternalRequestParams
    $baseUrl = Get-InternalBaseUrl
    $sid     = $session.SessionId
    $cwd     = $session.CurrentDir

    # Build raw command line — native LR cmds pass through, others go via B64 executor
    $rawCmd  = _LR_BuildInternalCommand -Cmd $Command -OsPlatform $OsPlatform -Cwd $cwd

    $createBody = @{
        session_id            = $sid
        command_definition_id = $rawCmd.DefinitionId
        params                = @($rawCmd.Params)
        flags                 = @($rawCmd.Flags)
        raw_command_line      = $rawCmd.RawLine
        current_directory     = $cwd
        background_mode       = $false
    } | ConvertTo-Json -Depth 10

    $createUri = "$baseUrl/create_command?session_id=$sid&useV3Api=true"
    try {
        $createResult = Invoke-RestMethod -Uri $createUri -Method POST `
            -ContentType 'application/json' -Body $createBody `
            -WebSession $rp.WebSession -Headers $rp.Headers
    } catch {
        if (_LR_IsSessionExpired $_) {
            Write-Verbose "[LR] Session expired — reconnecting..."
            $script:LR_Sessions.Remove($MachineId)
            $session = _LR_EnsureInternalSession -MachineId $MachineId -DeviceName $DeviceName
            $sid     = $session.SessionId
            $createBody = ($createBody | ConvertFrom-Json)
            $createBody.session_id = $sid
            $createBody = $createBody | ConvertTo-Json -Depth 10
            $rp = Get-InternalRequestParams
            $createResult = Invoke-RestMethod -Uri "$baseUrl/create_command?session_id=$sid&useV3Api=true" `
                -Method POST -ContentType 'application/json' -Body $createBody `
                -WebSession $rp.WebSession -Headers $rp.Headers
        } elseif (_LR_IsAuthExpired $_) {
            $reauthed = Invoke-InternalReauth
            if (-not $reauthed) { throw "Portal session expired. Re-run: connect -internal" }
            $rp = Get-InternalRequestParams
            $createResult = Invoke-RestMethod -Uri $createUri -Method POST `
                -ContentType 'application/json' -Body $createBody `
                -WebSession $rp.WebSession -Headers $rp.Headers
        } else { throw }
    }

    $cmdGuid = if ($createResult.command_id) { $createResult.command_id } else { $createResult.id }
    $pollUri = "$baseUrl/commands/${cmdGuid}?session_id=$sid&useV2Api=false&useV3Api=true"

    # Poll at $PollIntervalSeconds (default 1s — near-realtime)
    $elapsed    = 0
    $cmdResult  = $null
    $rp         = Get-InternalRequestParams   # refresh in case XSRF rotated
    while ($elapsed -lt $TimeoutSeconds) {
        Start-Sleep -Seconds $PollIntervalSeconds
        $elapsed += $PollIntervalSeconds
        try {
            $cmdResult = Invoke-RestMethod -Uri $pollUri -Method GET `
                -ContentType 'application/json' `
                -WebSession $rp.WebSession -Headers $rp.Headers
        } catch {
            if (_LR_IsAuthExpired $_) {
                Invoke-InternalReauth | Out-Null
                $rp = Get-InternalRequestParams
                continue
            }
            throw
        }
        if ($cmdResult.completed_on) { break }
    }

    if (-not $($cmdResult -and $cmdResult.completed_on)) {
        return @{ Output = ''; ExitCode = -1; Status = 'Timeout'; Error = "Command timed out after ${TimeoutSeconds}s"; Transcript = '' }
    }

    # Update current directory if cd command
    $newDir = try { $cmdResult.context.current_directory } catch { $null }
    if ($newDir) { $script:LR_Sessions[$MachineId].CurrentDir = $newDir }

    # Extract output
    $output = _LR_ExtractInternalOutput -Result $cmdResult

    return @{
        Output     = $output.Text
        ExitCode   = $output.ExitCode
        Status     = if ($cmdResult.status -eq 1) { 'Succeeded' } else { 'Failed' }
        Error      = $output.Error
        Transcript = $cmdResult.powershell_transcript
        CurrentDir = $script:LR_Sessions[$MachineId].CurrentDir
    }
}
#endregion

#region ── Public: Get-LRCurrentDir ─────────────────────────────────────────
function Get-LRCurrentDir {
    param([string]$MachineId)
    $s = $script:LR_Sessions[$MachineId]
    return if ($s -and $s.CurrentDir) { $s.CurrentDir } else { 'C:\' }
}

function Reset-LRSessions {
    $script:LR_Sessions = @{}
}
#endregion

#region ── Private: Session management (Internal API) ────────────────────────
function _LR_EnsureInternalSession {
    param([string]$MachineId, [string]$DeviceName)

    $existing = $script:LR_Sessions[$MachineId]
    if ($existing -and ((Get-Date) - $existing.ConnectedAt).TotalMinutes -lt 25) {
        return $existing   # session still fresh (< 25 min, 5 min buffer before 30-min timeout)
    }

    $displayName = if ($DeviceName) { $DeviceName } else { $MachineId }
    Write-Verbose "[LR] Creating internal session for $displayName..."
    $rp      = Get-InternalRequestParams
    $baseUrl = Get-InternalBaseUrl

    # Get machine last seen (required by create_session)
    $lastSeen = $null
    try {
        $machineInfo = Invoke-RestMethod -Uri "$(Get-OfficialBaseUrl)/machines/$MachineId" `
            -Headers (Get-OfficialHeaders) -ErrorAction Stop
        $lastSeen = $machineInfo.lastSeen
    } catch { $lastSeen = [datetime]::UtcNow.ToString('o') }

    $createBody = @{ machine_id = $MachineId; machine_last_seen = $lastSeen } | ConvertTo-Json
    $createUri  = "$baseUrl/create_session?useV3Api=true"

    $response = Invoke-RestMethod -Uri $createUri -Method POST -ContentType 'application/json' `
        -Body $createBody -WebSession $rp.WebSession -Headers $rp.Headers

    $sid = $response.session_id
    Write-Verbose "[LR] Session created: $sid — waiting for connection..."

    # Wait for auto-created 'connect' command to complete (max 180s)
    _LR_WaitForConnect -SessionId $sid -WebSession $rp.WebSession -Headers $rp.Headers -BaseUrl $baseUrl

    $entry = @{ SessionId = $sid; ConnectedAt = Get-Date; CurrentDir = 'C:\' }
    $script:LR_Sessions[$MachineId] = $entry
    Write-Verbose "[LR] Session connected: $sid"
    return $entry
}

function _LR_WaitForConnect {
    param($SessionId, $WebSession, $Headers, $BaseUrl)

    $listUri   = "$BaseUrl/commands?session_id=$SessionId&useV3Api=true"
    $autoGuid  = $null
    $connected = $false
    $elapsed   = 0

    while ($elapsed -lt 180 -and -not $connected) {
        Start-Sleep -Seconds 2; $elapsed += 2

        if (-not $autoGuid) {
            try {
                $cmds = @(Invoke-RestMethod -Uri $listUri -Method GET -ContentType 'application/json' `
                    -WebSession $WebSession -Headers $Headers)
                if ($cmds.Count -gt 0) {
                    $autoCmd  = $cmds[0]
                    $autoGuid = if ($autoCmd.command_id) { $autoCmd.command_id } else { $autoCmd.id }
                    if ($autoCmd.completed_on -or $autoCmd.status -ne 0) {
                        $connected = ($autoCmd.status -eq 1); break
                    }
                }
            } catch { continue }
        }

        if ($autoGuid) {
            try {
                $pollUri = "$BaseUrl/commands/${autoGuid}?session_id=$SessionId&useV2Api=false&useV3Api=true"
                $r = Invoke-RestMethod -Uri $pollUri -Method GET -ContentType 'application/json' `
                    -WebSession $WebSession -Headers $Headers
                if ($r.completed_on) { $connected = ($r.status -eq 1); break }
            } catch { continue }
        }
    }

    if (-not $connected) { throw "Live Response session failed to connect after 180s. Check device is online and SenseIR is running." }
}
#endregion

#region ── Private: Command builders ─────────────────────────────────────────
$script:LR_NativeCmds = @('processes','getfile','putfile','run','cd','dir','findfile',
                           'registry','analyze','drivers','services','scheduledtasks',
                           'startupfolders','network','connections','library','help',
                           'remediate','isolate','release','collect','ls','ps')

function _LR_BuildCommand {
    param([string]$Cmd, [string]$OsPlatform, [string]$ScriptName)

    $tokens  = $Cmd.Trim() -split '\s+', 2
    $verb    = $tokens[0].ToLower()
    $rest    = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }

    # Native LR commands — pass through directly
    if ($verb -in $script:LR_NativeCmds) {
        return _LR_BuildNativeCommand -Verb $verb -Rest $rest -OsPlatform $OsPlatform
    }

    # Everything else → B64 executor
    $stub = if ($ScriptName) { $ScriptName } elseif ($OsPlatform -eq 'Windows') { 'executor_b64.ps1' } else { 'executor_b64.sh' }
    $b64  = _LR_B64Encode -Code $Cmd -Platform $OsPlatform

    return @{
        type   = 'RunScript'
        params = @(
            @{ key = 'ScriptName'; value = $stub },
            @{ key = 'Args';       value = $b64  }
        )
    }
}

function _LR_BuildNativeCommand {
    param([string]$Verb, [string]$Rest, [string]$OsPlatform)

    switch ($Verb) {
        'getfile'  { return @{ type='GetFile';  params=@(@{key='Path'; value=$Rest}) } }
        'putfile'  { return @{ type='PutFile';  params=@(@{key='FileName'; value=$Rest}) } }
        'run'      {
            $parts = $Rest -split '\s+', 2
            $pms   = @(@{ key='ScriptName'; value=$parts[0] })
            if ($parts.Count -gt 1) { $pms += @{ key='Args'; value=$parts[1] } }
            return @{ type='RunScript'; params=$pms }
        }
        default    {
            return @{
                type   = 'RunScript'
                params = @(@{ key='ScriptName'; value='executor_b64.ps1' },
                           @{ key='Args'; value=(_LR_B64Encode -Code "$Verb $Rest".Trim() -Platform $OsPlatform) })
            }
        }
    }
}

function _LR_BuildInternalCommand {
    param([string]$Cmd, [string]$OsPlatform, [string]$Cwd)

    $tokens = $Cmd.Trim() -split '\s+', 2
    $verb   = $tokens[0].ToLower()
    $rest   = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }

    if ($verb -in $script:LR_NativeCmds) {
        return @{
            DefinitionId = $verb
            Params       = @()
            Flags        = @()
            RawLine      = $Cmd.Trim()
        }
    }

    # Arbitrary command → run executor_b64.ps1/sh via internal 'run' command
    $stub = if ($OsPlatform -eq 'Windows') { 'executor_b64.ps1' } else { 'executor_b64.sh' }
    $b64  = _LR_B64Encode -Code $Cmd -Platform $OsPlatform

    return @{
        DefinitionId = 'run'
        Params       = @(
            @{ param_id='path';       value=$stub },
            @{ param_id='arguments';  value=$b64  }
        )
        Flags        = @()
        RawLine      = "run $stub -ScriptArgs $b64"
    }
}

function _LR_B64Encode {
    param([string]$Code, [string]$Platform)
    if ($Platform -eq 'Windows') {
        # UTF-16-LE for PowerShell on Windows endpoints
        return [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
    } else {
        # UTF-8 for bash on Linux/macOS endpoints
        return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Code))
    }
}
#endregion

#region ── Private: Official API polling + output ────────────────────────────
function _LR_PollAction {
    param($ActionId, $Headers, $BaseUrl, $TimeoutSeconds, $PollIntervalSeconds)

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-MDERequest -Uri "$BaseUrl/machineactions/$ActionId" -Headers $Headers `
                -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { return $st.status }
        } catch {
            if ($_.Exception.Message -match '401') { Ensure-OfficialToken }
        }
        Start-Sleep -Seconds $PollIntervalSeconds
    }
    return 'Timeout'
}

function _LR_FetchOutput {
    param($ActionId, $Index, $Headers, $BaseUrl)

    try {
        $dl  = Invoke-MDERequest -Uri "$BaseUrl/machineactions/$ActionId/GetLiveResponseResultDownloadLink(index=$Index)" `
            -Headers $Headers
        $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
        if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
        if ($raw -match '^\{') {
            $p = $raw | ConvertFrom-Json
            $rawOut = if ($null -ne $p.script_output) { $p.script_output } else { '' }
            $rawErr = if ($null -ne $p.script_errors) { $p.script_errors } else { '' }
            $out = $rawOut -replace '\\n',"`n" -replace '\\u0000','' -replace '\x00',''
            $err = $rawErr -replace '\\n',"`n"
            return @{ Output=$out; ExitCode=$p.exit_code; Error=$err }
        }
        return @{ Output=$raw; ExitCode=0; Error='' }
    } catch {
        return @{ Output=''; ExitCode=-1; Error="Output fetch failed: $($_.Exception.Message)" }
    }
}
#endregion

#region ── Private: Internal API output extraction ───────────────────────────
function _LR_ExtractInternalOutput {
    param($Result)

    $text  = ''
    $err   = ($Result.errors | ForEach-Object { $_.message }) -join "`n"
    $exit  = 0

    if ($Result.outputs) {
        foreach ($item in $Result.outputs) {
            $d = $item.data
            if ($null -eq $d) { continue }
            switch ($item.data_type) {
                'table'  { $text += ($d | Format-Table -AutoSize | Out-String).Trim() + "`n" }
                'object' { $text += ($d | Format-List | Out-String).Trim() + "`n" }
                default  {
                    if ($d -is [array]) { $text += ($d -join "`n") + "`n" }
                    else { $text += "$d`n" }
                }
            }
        }
    }

    if (-not $text -and $Result.powershell_transcript) {
        # Extract output from PS transcript as fallback
        $lines = $Result.powershell_transcript -split "`n"
        $inOutput = $false
        foreach ($line in $lines) {
            if ($line -match '^\*\*\*\*\*\*') { $inOutput = $true; continue }
            if ($inOutput) { $text += "$line`n" }
        }
    }

    return @{ Text=$text.TrimEnd(); ExitCode=$exit; Error=$err }
}
#endregion

#region ── Private: Error classifiers ────────────────────────────────────────
function _LR_IsSessionExpired {
    param($Err)
    $edMsg = if ($null -ne $Err.ErrorDetails) { "$($Err.ErrorDetails.Message)" } else { '' }
    $msg = $Err.Exception.Message + $edMsg
    return ($msg -match 'session.*not.*found|SessionNotFound|session.*expired|invalid.*session')
}

function _LR_IsAuthExpired {
    param($Err)
    $code = try { [int]$Err.Exception.Response.StatusCode } catch { 0 }
    return ($code -eq 401 -or $code -eq 403)
}
#endregion

Export-ModuleMember -Function Invoke-LRCommandOfficial, Invoke-LRCommandInternal, Get-LRCurrentDir, Reset-LRSessions
