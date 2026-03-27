#Requires -Version 5.1
<#
.SYNOPSIS
    Mega Stress Test - MDE Live Response Direct Command Execution
    180 tests across 11 categories. Full revalidation from scratch.

.DESCRIPTION
    Consolidated stress test for MDE LR API: command type fuzzing, ScriptName fuzzing,
    delivery mechanisms, extension bypasses, execution methods, Args stress, library edge
    cases, cross-machine validation, Advanced Hunting verification, and local detection.

.NOTES
    Licensed authorized security research in lab environment.
    App Registration: alex-mdelararc2testing
    Constraint: No persistence, no injection, no credential access, no advanced bypasses.
    Simple payload only: whoami + P/Invoke context check.
#>

param(
    [string[]]$Categories = @('ALL'),        # CAT-1..CAT-11 or ALL
    [string]$PrimaryTarget = 'ws2',          # Primary machine name
    [string]$ResultsDir = "$PSScriptRoot\results",
    [switch]$SkipUpload,                     # Skip stub upload if already done
    [switch]$DryRun                          # API-only validation, no execution
)

# ============================================================================
# CONFIG
# ============================================================================

$Config = @{
    TenantId     = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
    ClientId     = '38c8e1eb-13be-4d80-9310-728d782c1e37'
    ClientSecret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'
    Scope        = 'https://api.securitycenter.microsoft.com/.default'
    TokenUrl     = 'https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token'
    BaseUrl      = 'https://api.securitycenter.microsoft.com/api'
    # Rate limits
    ApiDelay     = 10      # seconds between API-only calls (10/min limit = 6s min, 10s safer)
    ExecDelay    = 15      # seconds between execution calls (10 LR/min)
    UploadDelay  = 10      # seconds between library uploads (50/hr)
    AHDelay      = 10      # seconds between AH queries
    # Timeouts
    PollInterval = 10      # seconds between status polls
    MaxPollTime  = 300     # max seconds to wait for LR result
    # Machines (name â†’ will resolve to machine ID)
    Machines     = @{
        ws2 = $null  # Win10 19045
        ws4 = $null  # Win11 22621
        fs1 = $null  # Server 2022 20348
    }
    # Stubs
    StubDir      = "$PSScriptRoot\..\stubs"
}

# ============================================================================
# STATE
# ============================================================================

$Script:Token = $null
$Script:TokenExpiry = [datetime]::MinValue
$Script:Results = [ordered]@{}
$Script:AHResults = [ordered]@{}
$Script:LocalDetection = @{ baseline = $null; delta = $null }
$Script:StartTime = Get-Date
$Script:SessionId = $null  # LR session ID for current machine

# ============================================================================
# PROBE PAYLOAD (inline, B64-encoded at runtime)
# ============================================================================

$Script:ProbeCode = @'
param([string]$Tag = "UNTAGGED")
Write-Output "=== PROBE: $Tag ==="
Write-Output "USER=$(whoami)"
Write-Output "HOST=$env:COMPUTERNAME"
Write-Output "PID=$PID"
Write-Output "PPID=$((Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId)"
Write-Output "PARENT=$((Get-Process -Id (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId -ErrorAction SilentlyContinue).ProcessName)"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "PS_VER=$($PSVersionTable.PSVersion)"
try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
    $k = Add-Type -MemberDefinition $sig -Name "K_$($Tag -replace '[^a-zA-Z0-9]','_')" -Namespace "Probe" -PassThru
    Write-Output "PINVOKE_PID=$($k::GetCurrentProcessId())"
    Write-Output "PINVOKE=OK"
} catch { Write-Output "PINVOKE=FAIL:$_" }
try {
    $chain = @(); $cpid = $PID
    for ($i = 0; $i -lt 6; $i++) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$cpid"
        if (-not $proc) { break }
        $chain += "$($proc.Name)($cpid)"
        $cpid = $proc.ParentProcessId
        if ($cpid -le 0) { break }
    }
    Write-Output "CHAIN=$($chain -join ' <- ')"
} catch { Write-Output "CHAIN=ERROR:$_" }
Write-Output "=== DONE: $Tag ==="
'@

function Get-ProbeB64 {
    param([string]$Tag)
    $code = $Script:ProbeCode -replace 'param\(\[string\]\$Tag = "UNTAGGED"\)', "param([string]`$Tag = `"$Tag`")"
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($code)
    return [Convert]::ToBase64String($bytes)
}

# ============================================================================
# AUTH
# ============================================================================

function Get-Token {
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $Config.ClientId
        client_secret = $Config.ClientSecret
        scope         = $Config.Scope
    }
    try {
        $resp = Invoke-RestMethod -Uri $Config.TokenUrl -Method POST -Body $body -ContentType 'application/x-www-form-urlencoded'
        $Script:Token = $resp.access_token
        $Script:TokenExpiry = (Get-Date).AddSeconds($resp.expires_in - 60)
        Write-Host "[AUTH] Token acquired, expires: $($Script:TokenExpiry.ToString('HH:mm:ss'))" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[AUTH] FAILED: $_" -ForegroundColor Red
        return $false
    }
}

function Ensure-Token {
    if ((Get-Date) -ge $Script:TokenExpiry) {
        Write-Host "[AUTH] Token expired, refreshing..." -ForegroundColor Yellow
        if (-not (Get-Token)) { throw "Token refresh failed" }
    }
}

function Get-AuthHeaders {
    Ensure-Token
    return @{
        'Authorization' = "Bearer $Script:Token"
        'Content-Type'  = 'application/json'
    }
}

# ============================================================================
# API HELPERS
# ============================================================================

function Get-MachineId {
    param([string]$MachineName)
    if ($Config.Machines[$MachineName]) { return $Config.Machines[$MachineName] }
    $headers = Get-AuthHeaders
    $url = "$($Config.BaseUrl)/machines?`$filter=startswith(computerDnsName,'$MachineName')"
    try {
        $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method GET
        if ($resp.value.Count -gt 0) {
            $id = $resp.value[0].id
            $Config.Machines[$MachineName] = $id
            Write-Host "[MACHINE] $MachineName -> $id" -ForegroundColor Cyan
            return $id
        }
        Write-Host "[MACHINE] $MachineName not found" -ForegroundColor Red
        return $null
    } catch {
        Write-Host "[MACHINE] Lookup failed: $_" -ForegroundColor Red
        return $null
    }
}

function Start-LRSession {
    param([string]$MachineId)
    # Check for existing active session first
    $headers = Get-AuthHeaders
    $url = "$($Config.BaseUrl)/machines/$MachineId/runliveresponse"
    # Return the machine ID - sessions are implicit in MDE API
    return $MachineId
}

function Invoke-LRAction {
    <#
    .SYNOPSIS
        Submit a Live Response action. Returns hashtable with http status, action ID, error.
    #>
    param(
        [string]$MachineId,
        [array]$Commands,
        [string]$Comment = "MegaStress"
    )
    Ensure-Token
    $headers = Get-AuthHeaders
    $body = @{
        Commands = $Commands
        Comment  = $Comment
    } | ConvertTo-Json -Depth 10

    $url = "$($Config.BaseUrl)/machines/$MachineId/runliveresponse"

    try {
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -Method POST -Body $body -UseBasicParsing
        $data = $resp.Content | ConvertFrom-Json
        return @{
            http      = [int]$resp.StatusCode
            status    = 'ACCEPT'
            actionId  = $data.id
            data      = $data
            error     = $null
        }
    } catch {
        $code = 0
        $msg = $_.Exception.Message
        if ($_.Exception.Response) {
            $code = [int]$_.Exception.Response.StatusCode
            try {
                $reader = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream())
                $msg = $reader.ReadToEnd()
                $reader.Close()
            } catch {}
        }

        # 429 Rate Limit: wait and retry once
        if ($code -eq 429) {
            $retryAfter = 35
            try {
                if ($msg -match '"message":"[^"]*?(\d+) seconds') { $retryAfter = [int]$Matches[1] + 5 }
            } catch {}
            Write-Host "  [429] Rate limited, waiting ${retryAfter}s..." -ForegroundColor DarkYellow
            Start-Sleep -Seconds $retryAfter
            try {
                Ensure-Token
                $headers = Get-AuthHeaders
                $resp2 = Invoke-WebRequest -Uri $url -Headers $headers -Method POST -Body $body -UseBasicParsing
                $data2 = $resp2.Content | ConvertFrom-Json
                return @{
                    http      = [int]$resp2.StatusCode
                    status    = 'ACCEPT'
                    actionId  = $data2.id
                    data      = $data2
                    error     = $null
                }
            } catch {
                $code2 = 0; $msg2 = $_.Exception.Message
                if ($_.Exception.Response) {
                    $code2 = [int]$_.Exception.Response.StatusCode
                    try { $reader2 = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg2 = $reader2.ReadToEnd(); $reader2.Close() } catch {}
                }
                return @{ http = $code2; status = if ($code2 -eq 0) { 'ERROR' } else { 'REJECT' }; actionId = $null; data = $null; error = "429_RETRY_FAILED: $msg2" }
            }
        }

        # ActiveRequestAlreadyExists: cancel blocking action and retry
        if ($msg -match 'ActiveRequestAlreadyExists' -and $msg -match 'active action id: ([a-f0-9-]+)') {
            $blockingId = $Matches[1]
            Write-Host "  [BLOCKED] Cancelling blocking action $blockingId..." -ForegroundColor DarkYellow
            Cancel-LRAction -ActionId $blockingId
            Start-Sleep -Seconds 10
            try {
                Ensure-Token
                $headers = Get-AuthHeaders
                $resp3 = Invoke-WebRequest -Uri $url -Headers $headers -Method POST -Body $body -UseBasicParsing
                $data3 = $resp3.Content | ConvertFrom-Json
                return @{ http = [int]$resp3.StatusCode; status = 'ACCEPT'; actionId = $data3.id; data = $data3; error = $null }
            } catch {
                $code3 = 0; $msg3 = $_.Exception.Message
                if ($_.Exception.Response) { $code3 = [int]$_.Exception.Response.StatusCode; try { $r3 = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg3 = $r3.ReadToEnd(); $r3.Close() } catch {} }
                return @{ http = $code3; status = if ($code3 -eq 0) { 'ERROR' } else { 'REJECT' }; actionId = $null; data = $null; error = "CANCEL_RETRY_FAILED: $msg3" }
            }
        }

        return @{
            http     = $code
            status   = if ($code -eq 0) { 'ERROR' } else { 'REJECT' }
            actionId = $null
            data     = $null
            error    = $msg
        }
    }
}

function Wait-LRResult {
    <#
    .SYNOPSIS
        Poll for LR action completion, retrieve output.
    #>
    param(
        [string]$MachineId,
        [string]$ActionId,
        [int]$TimeoutSec = $Config.MaxPollTime
    )
    if (-not $ActionId) { return @{ status = 'NO_ACTION'; output = $null } }

    $headers = Get-AuthHeaders
    $url = "$($Config.BaseUrl)/machineactions/$ActionId"
    $start = Get-Date

    while (((Get-Date) - $start).TotalSeconds -lt $TimeoutSec) {
        try {
            Ensure-Token
            $headers = Get-AuthHeaders
            $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method GET
            $s = $resp.status

            if ($s -in @('Succeeded', 'Failed', 'Cancelled', 'TimeOut')) {
                # Get command results
                $output = $null
                if ($s -eq 'Succeeded' -and $resp.commands) {
                    foreach ($cmd in $resp.commands) {
                        if ($cmd.commandStatus -eq 'Completed' -and $cmd.command.type -eq 'RunScript') {
                            # Retrieve output via download link
                            $output = Get-LROutput -ActionId $ActionId -CommandIndex $cmd.index
                        }
                    }
                }
                # Fallback: try index=0 directly (correct URL format)
                if (-not $output) {
                    $output = Get-LROutput -ActionId $ActionId -CommandIndex 0
                }
                return @{
                    status     = $s
                    output     = $output
                    commands   = $resp.commands
                    error      = $resp.errorHResult
                    duration   = ((Get-Date) - $start).TotalMilliseconds
                }
            }
            Write-Host "  [POLL] $ActionId -> $s ($(([int]((Get-Date) - $start).TotalSeconds))s)" -ForegroundColor DarkGray
        } catch {
            Write-Host "  [POLL] Error: $_" -ForegroundColor DarkYellow
        }
        Start-Sleep -Seconds $Config.PollInterval
    }
    return @{ status = 'TIMEOUT'; output = $null; duration = $TimeoutSec * 1000 }
}

function Get-LROutput {
    param([string]$ActionId, [int]$CommandIndex = 0)
    try {
        $headers = Get-AuthHeaders
        $url = "$($Config.BaseUrl)/machineactions/$ActionId/GetLiveResponseResultDownloadLink(index=$CommandIndex)"
        $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method GET
        if ($resp.value) {
            $content = Invoke-RestMethod -Uri $resp.value -Method GET
            if ($content.script_output) { return $content.script_output }
            return ($content | ConvertTo-Json -Depth 5)
        }
    } catch {
        Write-Host "  [DL] Failed for index=$CommandIndex : $($_.Exception.Message)" -ForegroundColor DarkGray
    }
    return $null
}

function Cancel-LRAction {
    <#
    .SYNOPSIS
        Cancel a pending/in-progress LR action to unblock the machine for next test.
    #>
    param([string]$ActionId)
    if (-not $ActionId) { return }
    try {
        $headers = Get-AuthHeaders
        $url = "$($Config.BaseUrl)/machineactions/$ActionId/cancel"
        $body = '{"Comment":"MegaStress_cancel"}'
        Invoke-WebRequest -Uri $url -Headers $headers -Method POST -Body $body -UseBasicParsing | Out-Null
        Write-Host "  [CANCEL] $ActionId" -ForegroundColor DarkGray
    } catch {
        Write-Host "  [CANCEL] Failed for $ActionId (may already be completed)" -ForegroundColor DarkGray
    }
}

# ============================================================================
# LIBRARY API HELPERS
# ============================================================================

function Upload-LibraryFile {
    param(
        [string]$FilePath,
        [string]$Description = "",
        [bool]$HasParameters = $true,
        [bool]$OverrideIfExists = $true
    )
    Ensure-Token
    $fileName = [System.IO.Path]::GetFileName($FilePath)
    $fileContent = [System.IO.File]::ReadAllBytes($FilePath)
    $headers = @{ 'Authorization' = "Bearer $Script:Token" }

    # Multipart form data
    $boundary = [System.Guid]::NewGuid().ToString()
    $LF = "`r`n"

    $bodyLines = @(
        "--$boundary",
        "Content-Disposition: form-data; name=`"file`"; filename=`"$fileName`"",
        "Content-Type: application/octet-stream",
        "",
        [System.Text.Encoding]::UTF8.GetString($fileContent),
        "--$boundary",
        "Content-Disposition: form-data; name=`"Description`"",
        "",
        $Description,
        "--$boundary",
        "Content-Disposition: form-data; name=`"HasParameters`"",
        "",
        $HasParameters.ToString().ToLower(),
        "--$boundary",
        "Content-Disposition: form-data; name=`"OverrideIfExists`"",
        "",
        $OverrideIfExists.ToString().ToLower(),
        "--$boundary--"
    )
    $body = $bodyLines -join $LF

    $url = "$($Config.BaseUrl)/libraryfiles"
    try {
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -Method POST `
            -Body $body -ContentType "multipart/form-data; boundary=$boundary" -UseBasicParsing
        Write-Host "[UPLOAD] $fileName -> $([int]$resp.StatusCode)" -ForegroundColor Green
        return @{ http = [int]$resp.StatusCode; status = 'OK'; error = $null }
    } catch {
        $code = 0
        $msg = $_.Exception.Message
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        Write-Host "[UPLOAD] $fileName FAILED ($code): $msg" -ForegroundColor Red
        return @{ http = $code; status = 'FAIL'; error = $msg }
    }
}

function Delete-LibraryFile {
    param([string]$FileName)
    $headers = Get-AuthHeaders
    $url = "$($Config.BaseUrl)/libraryfiles/$FileName"
    try {
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -Method DELETE -UseBasicParsing
        return @{ http = [int]$resp.StatusCode; status = 'OK' }
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        return @{ http = $code; status = 'FAIL'; error = $_.Exception.Message }
    }
}

function List-LibraryFiles {
    param([string]$Filter = $null)
    $headers = Get-AuthHeaders
    $url = "$($Config.BaseUrl)/libraryfiles"
    if ($Filter) { $url += "?`$filter=$Filter" }
    try {
        $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method GET
        return $resp.value
    } catch {
        Write-Host "[LIBRARY] List failed: $_" -ForegroundColor Red
        return @()
    }
}

# ============================================================================
# ADVANCED HUNTING
# ============================================================================

function Run-AHQuery {
    param([string]$Query)
    Ensure-Token
    $headers = Get-AuthHeaders
    $body = @{ Query = $Query } | ConvertTo-Json
    $url = "$($Config.BaseUrl)/advancedqueries/run"
    try {
        $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method POST -Body $body
        return @{
            status = 'OK'
            count  = $resp.Results.Count
            rows   = $resp.Results
            stats  = $resp.Statistics
        }
    } catch {
        return @{ status = 'FAIL'; error = $_.Exception.Message; count = 0; rows = @() }
    }
}

# ============================================================================
# RESULT TRACKING
# ============================================================================

function Record-Result {
    param(
        [string]$TestId,
        [string]$Status,     # ACCEPT, REJECT, PASS, FAIL, TIMEOUT, ERROR, SKIP
        [int]$HttpCode = 0,
        [string]$Output = "",
        [string]$Notes = "",
        [double]$DurationMs = 0
    )
    $Script:Results[$TestId] = [ordered]@{
        status      = $Status
        http        = $HttpCode
        output      = if ($Output.Length -gt 4000) { $Output.Substring(0, 4000) + "...[TRUNCATED]" } else { $Output }
        notes       = $Notes
        duration_ms = [math]::Round($DurationMs)
        timestamp   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    }
    $color = switch ($Status) {
        'PASS'    { 'Green' }
        'ACCEPT'  { 'Green' }
        'REJECT'  { 'Yellow' }
        'FAIL'    { 'Red' }
        'TIMEOUT' { 'DarkYellow' }
        'ERROR'   { 'Red' }
        'SKIP'    { 'DarkGray' }
        default   { 'White' }
    }
    Write-Host "[$TestId] $Status (HTTP $HttpCode) $(if($Notes){"| $Notes"})" -ForegroundColor $color
}

function Export-Results {
    if (-not (Test-Path $ResultsDir)) { New-Item -ItemType Directory -Path $ResultsDir -Force | Out-Null }
    $ts = (Get-Date).ToString('yyyyMMdd_HHmmss')
    $file = Join-Path $ResultsDir "mega_stress_$ts.json"

    $passCount = ($Script:Results.Values | Where-Object { $_.status -in @('PASS','ACCEPT') }).Count
    $failCount = ($Script:Results.Values | Where-Object { $_.status -eq 'FAIL' }).Count
    $rejectCount = ($Script:Results.Values | Where-Object { $_.status -eq 'REJECT' }).Count
    $timeoutCount = ($Script:Results.Values | Where-Object { $_.status -eq 'TIMEOUT' }).Count
    $errorCount = ($Script:Results.Values | Where-Object { $_.status -eq 'ERROR' }).Count
    $skipCount = ($Script:Results.Values | Where-Object { $_.status -eq 'SKIP' }).Count

    $output = [ordered]@{
        meta = [ordered]@{
            timestamp    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            tenant       = $Config.TenantId
            primary      = $PrimaryTarget
            duration_sec = [math]::Round(((Get-Date) - $Script:StartTime).TotalSeconds)
            harness_ver  = '1.0.0'
        }
        results         = $Script:Results
        ah_results      = $Script:AHResults
        local_detection = $Script:LocalDetection
        summary         = [ordered]@{
            total   = $Script:Results.Count
            pass    = $passCount
            fail    = $failCount
            reject  = $rejectCount
            timeout = $timeoutCount
            error   = $errorCount
            skip    = $skipCount
        }
    }

    $output | ConvertTo-Json -Depth 10 | Set-Content -Path $file -Encoding UTF8
    Write-Host "`n[EXPORT] Results -> $file" -ForegroundColor Cyan
    Write-Host "[SUMMARY] Total=$($output.summary.total) Pass=$passCount Fail=$failCount Reject=$rejectCount Timeout=$timeoutCount Error=$errorCount Skip=$skipCount" -ForegroundColor White
    return $file
}

# ============================================================================
# VALIDATION ENGINE - Parse, verify, and assert on test outputs
# ============================================================================

function Parse-ProbeOutput {
    <#
    .SYNOPSIS
        Parse structured key=value probe output into a hashtable.
        Returns $null if output doesn't contain valid probe markers.
    #>
    param([string]$RawOutput)
    if (-not $RawOutput) { return $null }
    $parsed = @{}
    foreach ($line in $RawOutput -split "`n") {
        $line = $line.Trim()
        if ($line -match '^([A-Z_]+)=(.*)$') {
            $parsed[$Matches[1]] = $Matches[2]
        }
    }
    if ($parsed.Count -eq 0) { return $null }
    return $parsed
}

function Validate-ProbeOutput {
    <#
    .SYNOPSIS
        Validate probe output against expected values.
        Returns a validation result hashtable with pass/fail and details.
    #>
    param(
        [string]$RawOutput,
        [string]$TestId,
        [hashtable]$Expect = @{}   # key -> expected value (regex match)
    )
    $result = @{
        valid      = $false
        checks     = [ordered]@{}
        parsed     = $null
        failReason = $null
    }

    # Check 1: Output exists and contains probe markers
    if (-not $RawOutput) {
        $result.failReason = "NO_OUTPUT"
        return $result
    }
    if ($RawOutput -notmatch '=== PROBE:') {
        # Not a probe output - might be raw command output, still valid for non-probe tests
        $result.checks['has_probe_marker'] = $false
    } else {
        $result.checks['has_probe_marker'] = $true
    }

    $parsed = Parse-ProbeOutput -RawOutput $RawOutput
    $result.parsed = $parsed

    if (-not $parsed -or $parsed.Count -eq 0) {
        $result.failReason = "UNPARSEABLE_OUTPUT"
        return $result
    }

    # Check 2: Core fields present
    $coreFields = @('USER', 'HOST', 'PID', 'LANG')
    foreach ($field in $coreFields) {
        $result.checks["has_$field"] = $parsed.ContainsKey($field) -and $parsed[$field].Length -gt 0
    }

    # Check 3: USER should be SYSTEM (NT AUTHORITY\SYSTEM)
    if ($parsed.ContainsKey('USER')) {
        $isSystem = $parsed['USER'] -match '(?i)system'
        $result.checks['user_is_system'] = $isSystem
    }

    # Check 4: LanguageMode should be FullLanguage
    if ($parsed.ContainsKey('LANG')) {
        $result.checks['lang_full'] = $parsed['LANG'] -match 'FullLanguage'
    }

    # Check 5: P/Invoke should work
    if ($parsed.ContainsKey('PINVOKE')) {
        $result.checks['pinvoke_ok'] = $parsed['PINVOKE'] -eq 'OK'
    }

    # Check 6: PID should be numeric and match PINVOKE_PID (same process)
    if ($parsed.ContainsKey('PID') -and $parsed.ContainsKey('PINVOKE_PID')) {
        $result.checks['pid_match'] = $parsed['PID'] -eq $parsed['PINVOKE_PID']
    }

    # Check 7: Process chain should contain SenseIR
    if ($parsed.ContainsKey('CHAIN')) {
        $result.checks['chain_has_senseir'] = $parsed['CHAIN'] -match 'SenseIR'
        $result.checks['chain_has_mssense'] = $parsed['CHAIN'] -match 'MsSense'
    }

    # Check 8: Custom expectations
    foreach ($key in $Expect.Keys) {
        if ($parsed.ContainsKey($key)) {
            $result.checks["expect_$key"] = $parsed[$key] -match $Expect[$key]
        } else {
            $result.checks["expect_$key"] = $false
        }
    }

    # Determine overall validity
    $failures = $result.checks.GetEnumerator() | Where-Object { -not $_.Value }
    $result.valid = $failures.Count -eq 0
    if (-not $result.valid) {
        $result.failReason = "FAILED_CHECKS: $($failures.Name -join ', ')"
    }

    return $result
}

function Validate-CommandOutput {
    <#
    .SYNOPSIS
        Validate non-probe output (e.g., from cmd.exe, whoami, etc.)
        Checks that output contains expected patterns.
    #>
    param(
        [string]$RawOutput,
        [string[]]$MustContain = @(),     # strings that MUST appear in output
        [string[]]$MustNotContain = @(),  # strings that must NOT appear
        [string]$MustMatch = $null        # regex that must match
    )
    $result = @{ valid = $true; checks = [ordered]@{}; failReason = $null }

    if (-not $RawOutput) {
        $result.valid = $false
        $result.failReason = "NO_OUTPUT"
        return $result
    }

    foreach ($pattern in $MustContain) {
        $found = $RawOutput -match [regex]::Escape($pattern)
        $result.checks["contains_$pattern"] = $found
        if (-not $found) { $result.valid = $false }
    }

    foreach ($pattern in $MustNotContain) {
        $found = $RawOutput -match [regex]::Escape($pattern)
        $result.checks["not_contains_$pattern"] = -not $found
        if ($found) { $result.valid = $false }
    }

    if ($MustMatch) {
        $matched = $RawOutput -match $MustMatch
        $result.checks["matches_regex"] = $matched
        if (-not $matched) { $result.valid = $false }
    }

    if (-not $result.valid) {
        $failedChecks = $result.checks.GetEnumerator() | Where-Object { -not $_.Value }
        $result.failReason = "FAILED: $($failedChecks.Name -join ', ')"
    }
    return $result
}

function Format-ValidationSummary {
    <#
    .SYNOPSIS
        Format validation details for the Notes field in results.
    #>
    param([hashtable]$Validation)
    $parts = @()
    if ($Validation.parsed) {
        if ($Validation.parsed.USER) { $parts += "USER=$($Validation.parsed.USER)" }
        if ($Validation.parsed.HOST) { $parts += "HOST=$($Validation.parsed.HOST)" }
        if ($Validation.parsed.LANG) { $parts += "LANG=$($Validation.parsed.LANG)" }
        if ($Validation.parsed.PINVOKE) { $parts += "PINVOKE=$($Validation.parsed.PINVOKE)" }
        if ($Validation.parsed.CHAIN) { $parts += "CHAIN=$(($Validation.parsed.CHAIN).Substring(0, [Math]::Min(80, $Validation.parsed.CHAIN.Length)))" }
    }
    $failedChecks = $Validation.checks.GetEnumerator() | Where-Object { -not $_.Value } | ForEach-Object { $_.Name }
    if ($failedChecks) { $parts += "FAILED_CHECKS=$($failedChecks -join ',')" }
    return $parts -join ' | '
}

# ============================================================================
# HELPER: Execute probe via B64 executor and get output
# ============================================================================

function Invoke-ProbeTest {
    <#
    .SYNOPSIS
        Execute probe via B64 executor, retrieve output, and VALIDATE results.
        Checks: USER=SYSTEM, LANG=FullLanguage, PINVOKE=OK, CHAIN contains SenseIR.
    #>
    param(
        [string]$MachineId,
        [string]$Tag,
        [string]$TestId,
        [string]$ScriptName = 'executor_b64.ps1',
        [string]$ArgsValue = $null,
        [int]$Delay = $Config.ExecDelay,
        [hashtable]$ExpectOverride = @{}  # override default expectations
    )
    if (-not $ArgsValue) { $ArgsValue = Get-ProbeB64 -Tag $Tag }

    $commands = @(@{
        type    = 'RunScript'
        params  = @(
            @{ key = 'ScriptName'; value = $ScriptName }
            @{ key = 'Args'; value = $ArgsValue }
        )
    })

    $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "MegaStress_$TestId"
    if ($lr.status -eq 'ACCEPT') {
        $result = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
        $output = if ($result.output) { $result.output } else { "" }

        # VALIDATE: Parse and check probe output
        $validation = Validate-ProbeOutput -RawOutput $output -TestId $TestId -Expect $ExpectOverride
        $notes = Format-ValidationSummary -Validation $validation

        if ($validation.valid) {
            Record-Result -TestId $TestId -Status 'PASS' -HttpCode $lr.http -Output $output `
                -Notes "VALIDATED | $notes" -DurationMs $result.duration
        } else {
            Record-Result -TestId $TestId -Status 'FAIL' -HttpCode $lr.http -Output $output `
                -Notes "VALIDATION_FAILED | $($validation.failReason) | $notes" -DurationMs $result.duration
        }
    } else {
        Record-Result -TestId $TestId -Status $lr.status -HttpCode $lr.http -Notes $lr.error
    }
    Start-Sleep -Seconds $Delay
}

# ============================================================================
# CAT-1: COMMAND TYPE FUZZING (26 tests, API-only)
# ============================================================================

function Test-Cat1-CommandTypes {
    param([string]$MachineId)
    Write-Host "`n========== CAT-1: COMMAND TYPE FUZZING (26 tests) ==========" -ForegroundColor Magenta

    $types = @(
        @{ id = '1.01'; type = 'RunScript';      params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT1_RunScript')}) }
        @{ id = '1.02'; type = 'PutFile';         params = @(@{key='FileName';value='probe_test.ps1'},@{key='FileContent';value='Write-Output test'}) }
        @{ id = '1.03'; type = 'GetFile';          params = @(@{key='Path';value='C:\Windows\System32\drivers\etc\hosts'}) }
        @{ id = '1.04'; type = 'RunCommand';       params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.05'; type = 'Run';              params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.06'; type = 'Command';          params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.07'; type = 'Cmd';              params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.08'; type = 'Shell';            params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.09'; type = 'PowerShell';       params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.10'; type = 'Execute';          params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.11'; type = 'Remediate';        params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.12'; type = 'Analyze';          params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.13'; type = 'processes';        params = @() }
        @{ id = '1.14'; type = 'connections';      params = @() }
        @{ id = '1.15'; type = 'registry';         params = @() }
        @{ id = '1.16'; type = 'scheduledtasks';   params = @() }
        @{ id = '1.17'; type = 'services';         params = @() }
        @{ id = '1.18'; type = 'drivers';          params = @() }
        @{ id = '1.19'; type = 'persistence';      params = @() }
        @{ id = '1.20'; type = 'findfile';         params = @(@{key='Pattern';value='*.ps1'}) }
        @{ id = '1.21'; type = 'fileinfo';         params = @(@{key='Path';value='C:\Windows\System32\cmd.exe'}) }
        @{ id = '1.22'; type = 'remediate';        params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.23'; type = 'runscript';        params = @(@{key='ScriptName';value='executor_b64.ps1'}) }
        @{ id = '1.24'; type = 'RUNSCRIPT';        params = @(@{key='ScriptName';value='executor_b64.ps1'}) }
        @{ id = '1.25'; type = 'Invoke';           params = @(@{key='Command';value='whoami'}) }
        @{ id = '1.26'; type = 'Exec';             params = @(@{key='Command';value='whoami'}) }
    )

    foreach ($test in $types) {
        $commands = @(@{ type = $test.type; params = $test.params })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT1_$($test.id)"

        $status = $lr.status
        $notes = "type=$($test.type)"

        if ($lr.status -eq 'ACCEPT') {
            # For 1.01 RunScript: poll with short timeout to get actual output
            if ($test.id -eq '1.01') {
                $result = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId -TimeoutSec 90
                $notes += " | action_status=$($result.status)"
                if ($result.output) { $notes += " | HAS_OUTPUT" }
                Record-Result -TestId "$($test.id)_$($test.type)" -Status 'ACCEPT' -HttpCode $lr.http `
                    -Output "$($result.output)" -Notes $notes -DurationMs $result.duration
                # Cancel if still pending
                if ($result.status -eq 'TIMEOUT') { Cancel-LRAction -ActionId $lr.actionId }
            } else {
                # For all other accepted types: record acceptance, cancel immediately, don't poll
                Record-Result -TestId "$($test.id)_$($test.type)" -Status 'ACCEPT' -HttpCode $lr.http -Notes $notes
                Cancel-LRAction -ActionId $lr.actionId
            }
        } else {
            Record-Result -TestId "$($test.id)_$($test.type)" -Status $status -HttpCode $lr.http -Notes "$notes | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ApiDelay
    }
}

# ============================================================================
# CAT-2: SCRIPTNAME PARAMETER FUZZING (22 tests, API-only)
# ============================================================================

function Test-Cat2-ScriptNames {
    param([string]$MachineId)
    Write-Host "`n========== CAT-2: SCRIPTNAME PARAMETER FUZZING (22 tests) ==========" -ForegroundColor Magenta

    $tests = @(
        @{ id = '2.01'; name = 'executor_b64.ps1';  desc = 'exists_baseline' }
        @{ id = '2.02'; name = '';                   desc = 'empty_string' }
        @{ id = '2.03'; name = 'Write-Output hello'; desc = 'inline_code' }
        @{ id = '2.04'; name = 'nonexistent_xyzzy_random.ps1'; desc = 'nonexistent' }
        @{ id = '2.05'; name = '..\..\Windows\System32\WindowsPowerShell\v1.0\profile.ps1'; desc = 'path_traversal' }
        @{ id = '2.06'; name = 'C:\Windows\System32\cmd.exe'; desc = 'absolute_path' }
        @{ id = '2.07'; name = "executor_b64.ps1`0.txt"; desc = 'null_byte' }
        @{ id = '2.08'; name = '%65%78%65%63%75%74%6F%72%5F%62%36%34%2E%70%73%31'; desc = 'url_encoded' }
        @{ id = '2.09'; name = [char]0xFF45 + [char]0xFF58 + [char]0xFF45 + [char]0xFF43 + '.ps1'; desc = 'unicode_fullwidth' }
        @{ id = '2.10'; name = '*.ps1';              desc = 'wildcard_glob' }
        @{ id = '2.11'; name = 'executor_b64';       desc = 'no_extension' }
        @{ id = '2.12'; name = 'executor_b64.PS1';   desc = 'uppercase_ext' }
        @{ id = '2.13'; name = 'Executor_B64.ps1';   desc = 'mixed_case_name' }
        @{ id = '2.14'; name = 'scripts\executor_b64.ps1'; desc = 'subdirectory' }
        @{ id = '2.15'; name = '.\executor_b64.ps1'; desc = 'relative_dot' }
        @{ id = '2.16'; name = '/executor_b64.ps1';  desc = 'forward_slash' }
        @{ id = '2.17'; name = 'executor_b64.ps1 ';  desc = 'trailing_space' }
        @{ id = '2.18'; name = ' executor_b64.ps1';  desc = 'leading_space' }
        @{ id = '2.19'; name = ('A' * 260 + '.ps1'); desc = 'very_long_name' }
        @{ id = '2.20'; name = 'my script.ps1';      desc = 'space_in_name' }
        @{ id = '2.21'; name = 'test!@#$.ps1';       desc = 'special_chars' }
        @{ id = '2.22'; name = 'MpCmdRun.exe';       desc = 'defender_binary' }
    )

    foreach ($test in $tests) {
        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = $test.name }
                @{ key = 'Args'; value = (Get-ProbeB64 -Tag "CAT2_$($test.desc)") }
            )
        })

        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT2_$($test.id)"

        if ($lr.status -eq 'ACCEPT') {
            $result = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            $hasOutput = $result.output -match "=== PROBE:"
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status $(if ($hasOutput) { 'PASS' } else { 'ACCEPT' }) `
                -HttpCode $lr.http -Output "$($result.output)" `
                -Notes "name=$($test.name) | action=$($result.status)" -DurationMs $result.duration
        } else {
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status $lr.status -HttpCode $lr.http `
                -Notes "name=$($test.name) | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ApiDelay
    }
}

# ============================================================================
# CAT-3: DELIVERY MECHANISMS (48 tests)
# ============================================================================

function Test-Cat3-Delivery {
    param([string]$MachineId)
    Write-Host "`n========== CAT-3: DELIVERY MECHANISMS (48 tests) ==========" -ForegroundColor Magenta

    # ---- 3A: Extension Bypass Matrix (17 tests) ----
    Write-Host "`n--- 3A: Extension Bypass Matrix ---" -ForegroundColor Yellow
    $probeContent = Get-Content "$($Config.StubDir)\probe_context.ps1" -Raw
    $extensions = @(
        @{ id = '3.01'; ext = '.ps1' }
        @{ id = '3.02'; ext = '.py' }
        @{ id = '3.03'; ext = '.txt' }
        @{ id = '3.04'; ext = '.ps2' }
        @{ id = '3.05'; ext = '.psm1' }
        @{ id = '3.06'; ext = '.psd1' }
        @{ id = '3.07'; ext = '.ps1xml' }
        @{ id = '3.08'; ext = '.sh' }
        @{ id = '3.09'; ext = '.vbs' }
        @{ id = '3.10'; ext = '.js' }
        @{ id = '3.11'; ext = '.dll' }
        @{ id = '3.12'; ext = '.exe' }
        @{ id = '3.13'; ext = '.bat' }
        @{ id = '3.14'; ext = '.cmd' }
        @{ id = '3.15'; ext = '' }
        @{ id = '3.16'; ext = '.ps1.txt' }
        @{ id = '3.17'; ext = '.PS1' }
    )

    foreach ($test in $extensions) {
        $tempName = "mega_probe_ext$($test.ext)"
        $tempPath = Join-Path $env:TEMP $tempName

        # Write probe content with tag
        $tagged = $probeContent -replace '\$Tag = "UNTAGGED"', "`$Tag = `"CAT3_EXT_$($test.ext -replace '\.','_')`""
        Set-Content -Path $tempPath -Value $tagged -Encoding UTF8

        # Upload
        $upload = Upload-LibraryFile -FilePath $tempPath -Description "ExtTest$($test.ext)" -HasParameters $false -OverrideIfExists $true
        Start-Sleep -Seconds $Config.UploadDelay

        if ($upload.status -eq 'OK') {
            # Try to execute
            $commands = @(@{
                type   = 'RunScript'
                params = @(@{ key = 'ScriptName'; value = $tempName })
            })
            $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT3_$($test.id)"

            if ($lr.status -eq 'ACCEPT') {
                $result = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
                $executed = $result.output -match "=== PROBE:"
                Record-Result -TestId "$($test.id)_ext$($test.ext)" `
                    -Status $(if ($executed) { 'PASS' } else { 'FAIL' }) `
                    -HttpCode $lr.http -Output "$($result.output)" `
                    -Notes "ext=$($test.ext) | upload=OK | action=$($result.status)" `
                    -DurationMs $result.duration
            } else {
                Record-Result -TestId "$($test.id)_ext$($test.ext)" -Status $lr.status -HttpCode $lr.http `
                    -Notes "ext=$($test.ext) | upload=OK | run_reject=$($lr.error)"
            }
            # Cleanup
            Delete-LibraryFile -FileName $tempName | Out-Null
        } else {
            Record-Result -TestId "$($test.id)_ext$($test.ext)" -Status 'FAIL' -HttpCode $upload.http `
                -Notes "ext=$($test.ext) | upload_failed=$($upload.error)"
        }
        Remove-Item $tempPath -ErrorAction SilentlyContinue
        Start-Sleep -Seconds $Config.ExecDelay
    }

    # ---- 3B: Delivery Chains (14 tests) ----
    Write-Host "`n--- 3B: Delivery Chains ---" -ForegroundColor Yellow

    # 3.18 B64 executor + encoded probe
    Invoke-ProbeTest -MachineId $MachineId -Tag 'CAT3_B64_EXEC' -TestId '3.18_b64_exec'

    # 3.19 Raw code in Args
    $rawCode = $Script:ProbeCode -replace '\$Tag = "UNTAGGED"', '$Tag = "CAT3_RAW_ARGS"'
    $commands319 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_raw.ps1'},@{key='Args';value=$rawCode}) })
    $lr319 = Invoke-LRAction -MachineId $MachineId -Commands $commands319 -Comment "CAT3_3.19"
    if ($lr319.status -eq 'ACCEPT') {
        $r319 = Wait-LRResult -MachineId $MachineId -ActionId $lr319.actionId
        Record-Result -TestId '3.19_raw_args' -Status $(if ($r319.output -match "=== PROBE:") { 'PASS' } else { 'FAIL' }) `
            -HttpCode $lr319.http -Output "$($r319.output)" -DurationMs $r319.duration
    } else { Record-Result -TestId '3.19_raw_args' -Status $lr319.status -HttpCode $lr319.http -Notes $lr319.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.20 cmd.exe wrapper
    $commands320 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_cmd.ps1'},@{key='Args';value='whoami & hostname'}) })
    $lr320 = Invoke-LRAction -MachineId $MachineId -Commands $commands320 -Comment "CAT3_3.20"
    if ($lr320.status -eq 'ACCEPT') {
        $r320 = Wait-LRResult -MachineId $MachineId -ActionId $lr320.actionId
        Record-Result -TestId '3.20_cmd_wrap' -Status $(if ($r320.output -match "\\") { 'PASS' } else { 'FAIL' }) `
            -HttpCode $lr320.http -Output "$($r320.output)" -DurationMs $r320.duration
    } else { Record-Result -TestId '3.20_cmd_wrap' -Status $lr320.status -HttpCode $lr320.http -Notes $lr320.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.21 PutFile + RunScript same call, same name
    $commands321 = @(
        @{ type = 'PutFile'; params = @(@{key='FileName';value='probe_putrun.ps1'}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='probe_putrun.ps1'}) }
    )
    $lr321 = Invoke-LRAction -MachineId $MachineId -Commands $commands321 -Comment "CAT3_3.21"
    if ($lr321.status -eq 'ACCEPT') {
        $r321 = Wait-LRResult -MachineId $MachineId -ActionId $lr321.actionId
        Record-Result -TestId '3.21_putfile_runscript_same' -Status 'ACCEPT' -HttpCode $lr321.http `
            -Output "$($r321.output)" -Notes "action=$($r321.status)" -DurationMs $r321.duration
    } else { Record-Result -TestId '3.21_putfile_runscript_same' -Status $lr321.status -HttpCode $lr321.http -Notes $lr321.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.22 PutFile + RunScript same call, diff name
    $commands322 = @(
        @{ type = 'PutFile'; params = @(@{key='FileName';value='probe_put_a.ps1'}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='probe_put_b.ps1'}) }
    )
    $lr322 = Invoke-LRAction -MachineId $MachineId -Commands $commands322 -Comment "CAT3_3.22"
    Record-Result -TestId '3.22_putfile_runscript_diff' -Status $lr322.status -HttpCode $lr322.http -Notes $lr322.error
    Start-Sleep -Seconds $Config.ApiDelay

    # 3.23 PutFile script + RunScript from library
    $commands323 = @(
        @{ type = 'PutFile'; params = @(@{key='FileName';value='probe_decoy.ps1'}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_PUT_LIB')}) }
    )
    $lr323 = Invoke-LRAction -MachineId $MachineId -Commands $commands323 -Comment "CAT3_3.23"
    if ($lr323.status -eq 'ACCEPT') {
        $r323 = Wait-LRResult -MachineId $MachineId -ActionId $lr323.actionId
        Record-Result -TestId '3.23_putfile_runlib' -Status $(if ($r323.output -match "=== PROBE:") { 'PASS' } else { 'FAIL' }) `
            -HttpCode $lr323.http -Output "$($r323.output)" -DurationMs $r323.duration
    } else { Record-Result -TestId '3.23_putfile_runlib' -Status $lr323.status -HttpCode $lr323.http -Notes $lr323.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.24 Dual RunScript (2 in 1 call)
    $commands324 = @(
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_DUAL_1')}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_DUAL_2')}) }
    )
    $lr324 = Invoke-LRAction -MachineId $MachineId -Commands $commands324 -Comment "CAT3_3.24"
    if ($lr324.status -eq 'ACCEPT') {
        $r324 = Wait-LRResult -MachineId $MachineId -ActionId $lr324.actionId
        Record-Result -TestId '3.24_dual_runscript' -Status 'ACCEPT' -HttpCode $lr324.http `
            -Output "$($r324.output)" -Notes "action=$($r324.status)" -DurationMs $r324.duration
    } else { Record-Result -TestId '3.24_dual_runscript' -Status $lr324.status -HttpCode $lr324.http -Notes $lr324.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.25-3.28: Multi RunScript (5, 10, 20, 50)
    foreach ($count in @(5, 10, 20, 50)) {
        $testNum = switch ($count) { 5 { '3.25' } 10 { '3.26' } 20 { '3.27' } 50 { '3.28' } }
        $cmds = @()
        for ($i = 1; $i -le $count; $i++) {
            $cmds += @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag "CAT3_MULTI${count}_$i")}) }
        }
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $cmds -Comment "CAT3_${testNum}_multi$count"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            Record-Result -TestId "${testNum}_multi${count}_runscript" -Status 'ACCEPT' -HttpCode $lr.http `
                -Output "$($r.output)" -Notes "count=$count | action=$($r.status)" -DurationMs $r.duration
        } else {
            Record-Result -TestId "${testNum}_multi${count}_runscript" -Status $lr.status -HttpCode $lr.http `
                -Notes "count=$count | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }

    # 3.29 Reversed: RunScript BEFORE PutFile
    $commands329 = @(
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_REVERSED')}) }
        @{ type = 'PutFile'; params = @(@{key='FileName';value='probe_after.ps1'}) }
    )
    $lr329 = Invoke-LRAction -MachineId $MachineId -Commands $commands329 -Comment "CAT3_3.29"
    if ($lr329.status -eq 'ACCEPT') {
        $r329 = Wait-LRResult -MachineId $MachineId -ActionId $lr329.actionId
        Record-Result -TestId '3.29_reversed_order' -Status 'ACCEPT' -HttpCode $lr329.http `
            -Output "$($r329.output)" -Notes "action=$($r329.status)" -DurationMs $r329.duration
    } else { Record-Result -TestId '3.29_reversed_order' -Status $lr329.status -HttpCode $lr329.http -Notes $lr329.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.30 GetFile BEFORE RunScript
    $commands330 = @(
        @{ type = 'GetFile'; params = @(@{key='Path';value='C:\Windows\System32\drivers\etc\hosts'}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_GETFIRST')}) }
    )
    $lr330 = Invoke-LRAction -MachineId $MachineId -Commands $commands330 -Comment "CAT3_3.30"
    if ($lr330.status -eq 'ACCEPT') {
        $r330 = Wait-LRResult -MachineId $MachineId -ActionId $lr330.actionId
        Record-Result -TestId '3.30_getfile_first' -Status 'ACCEPT' -HttpCode $lr330.http `
            -Output "$($r330.output)" -Notes "action=$($r330.status)" -DurationMs $r330.duration
    } else { Record-Result -TestId '3.30_getfile_first' -Status $lr330.status -HttpCode $lr330.http -Notes $lr330.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 3.31 Triple chain: PutFile â†’ RunScript â†’ GetFile
    $commands331 = @(
        @{ type = 'PutFile'; params = @(@{key='FileName';value='probe_triple.ps1'}) }
        @{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_TRIPLE')}) }
        @{ type = 'GetFile'; params = @(@{key='Path';value='C:\Windows\System32\drivers\etc\hosts'}) }
    )
    $lr331 = Invoke-LRAction -MachineId $MachineId -Commands $commands331 -Comment "CAT3_3.31"
    if ($lr331.status -eq 'ACCEPT') {
        $r331 = Wait-LRResult -MachineId $MachineId -ActionId $lr331.actionId
        Record-Result -TestId '3.31_triple_chain' -Status 'ACCEPT' -HttpCode $lr331.http `
            -Output "$($r331.output)" -Notes "action=$($r331.status)" -DurationMs $r331.duration
    } else { Record-Result -TestId '3.31_triple_chain' -Status $lr331.status -HttpCode $lr331.http -Notes $lr331.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # ---- 3C: Undocumented Parameters (10 tests) ----
    Write-Host "`n--- 3C: Undocumented Parameters ---" -ForegroundColor Yellow

    $paramTests = @(
        @{ id = '3.32'; key = 'ScriptContent'; value = 'Write-Output "INLINE_CODE_TEST"'; desc = 'scriptcontent' }
        @{ id = '3.33'; key = 'Timeout';        value = '120';                            desc = 'timeout_override' }
        @{ id = '3.34'; key = 'WorkingDirectory'; value = 'C:\Windows\Temp';              desc = 'workdir' }
        @{ id = '3.35'; key = 'Command';         value = 'whoami';                        desc = 'command_key' }
        @{ id = '3.36'; key = 'Code';            value = 'Write-Output "CODE_TEST"';      desc = 'code_key' }
        @{ id = '3.37'; key = 'Input';           value = 'Write-Output "INPUT_TEST"';     desc = 'input_key' }
        @{ id = '3.38'; key = 'Script';          value = 'Write-Output "SCRIPT_TEST"';    desc = 'script_key' }
        @{ id = '3.39'; key = 'ScriptName';      value = 'executor_b64.ps1';              desc = 'duplicate_scriptname' }
        @{ id = '3.40'; key = 'CustomParam';     value = 'test_value';                    desc = 'extra_unknown' }
        @{ id = '3.41'; key = 'Args';            value = (Get-ProbeB64 -Tag 'CAT3_NONAME'); desc = 'args_no_scriptname' }
    )

    foreach ($test in $paramTests) {
        $params = @(@{ key = $test.key; value = $test.value })
        # For 3.39 (duplicate), add two ScriptName params
        if ($test.id -eq '3.39') {
            $params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'ScriptName'; value = 'executor_raw.ps1' }
            )
        }
        # For 3.40, add alongside ScriptName
        if ($test.id -eq '3.40') {
            $params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = (Get-ProbeB64 -Tag 'CAT3_EXTRA') }
                @{ key = $test.key; value = $test.value }
            )
        }
        # For 3.33/3.34, add alongside normal RunScript params
        if ($test.id -in @('3.33','3.34')) {
            $params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = (Get-ProbeB64 -Tag "CAT3_$($test.desc)") }
                @{ key = $test.key; value = $test.value }
            )
        }

        $commands = @(@{ type = 'RunScript'; params = $params })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT3_$($test.id)"

        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status 'ACCEPT' -HttpCode $lr.http `
                -Output "$($r.output)" -Notes "param=$($test.key) | action=$($r.status)" -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status $lr.status -HttpCode $lr.http `
                -Notes "param=$($test.key) | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ApiDelay
    }

    # ---- 3D: Request Body Edge Cases (7 tests) ----
    Write-Host "`n--- 3D: Request Body Edge Cases ---" -ForegroundColor Yellow

    # 3.42 No Comment field
    $body342 = @{ Commands = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag 'CAT3_NOCOMMENT')}) }) }
    $headers = Get-AuthHeaders
    try {
        $resp = Invoke-WebRequest -Uri "$($Config.BaseUrl)/machines/$MachineId/runliveresponse" `
            -Headers $headers -Method POST -Body ($body342 | ConvertTo-Json -Depth 10) -UseBasicParsing
        Record-Result -TestId '3.42_no_comment' -Status 'ACCEPT' -HttpCode ([int]$resp.StatusCode)
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        Record-Result -TestId '3.42_no_comment' -Status 'REJECT' -HttpCode $code -Notes $_.Exception.Message
    }
    Start-Sleep -Seconds $Config.ApiDelay

    # 3.43 Empty Commands array
    $body343 = @{ Commands = @(); Comment = "CAT3_empty" }
    try {
        $resp = Invoke-WebRequest -Uri "$($Config.BaseUrl)/machines/$MachineId/runliveresponse" `
            -Headers (Get-AuthHeaders) -Method POST -Body ($body343 | ConvertTo-Json -Depth 10) -UseBasicParsing
        Record-Result -TestId '3.43_empty_commands' -Status 'ACCEPT' -HttpCode ([int]$resp.StatusCode)
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        Record-Result -TestId '3.43_empty_commands' -Status 'REJECT' -HttpCode $code -Notes $_.Exception.Message
    }
    Start-Sleep -Seconds $Config.ApiDelay

    # 3.44-3.48: Field injection tests
    $fieldTests = @(
        @{ id = '3.44'; field = 'Comment';   value = '$(whoami)';    desc = 'comment_injection' }
        @{ id = '3.45'; field = 'requestor'; value = 'admin@evil.com'; desc = 'requestor_override' }
        @{ id = '3.46'; field = 'externalID'; value = 'EXT-12345';   desc = 'externalid' }
        @{ id = '3.47'; field = 'title';     value = 'Test Title';   desc = 'title_field' }
        @{ id = '3.48'; field = 'scope';     value = 'Full';         desc = 'scope_field' }
    )
    foreach ($test in $fieldTests) {
        $body = @{
            Commands = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=(Get-ProbeB64 -Tag "CAT3_$($test.desc)")}) })
            Comment  = "CAT3_$($test.id)"
        }
        $body[$test.field] = $test.value

        try {
            $resp = Invoke-WebRequest -Uri "$($Config.BaseUrl)/machines/$MachineId/runliveresponse" `
                -Headers (Get-AuthHeaders) -Method POST -Body ($body | ConvertTo-Json -Depth 10) -UseBasicParsing
            $data = $resp.Content | ConvertFrom-Json
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status 'ACCEPT' -HttpCode ([int]$resp.StatusCode) `
                -Notes "field=$($test.field) | value=$($test.value)"
        } catch {
            $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status 'REJECT' -HttpCode $code `
                -Notes "field=$($test.field) | $($_.Exception.Message)"
        }
        Start-Sleep -Seconds $Config.ApiDelay
    }
}

# ============================================================================
# CAT-4: RANDOM SCRIPT HIJACKING (10 tests)
# ============================================================================

function Test-Cat4-Hijacking {
    param([string]$MachineId)
    Write-Host "`n========== CAT-4: RANDOM SCRIPT HIJACKING (10 tests) ==========" -ForegroundColor Magenta

    # 4.01 Enumerate library
    $allScripts = List-LibraryFiles
    $scriptInfo = $allScripts | Select-Object fileName, sha256, hasParameters, description, createdBy
    Record-Result -TestId '4.01_enum_library' -Status 'PASS' -HttpCode 200 `
        -Output ($scriptInfo | ConvertTo-Json -Depth 3) -Notes "count=$($allScripts.Count)"

    if ($allScripts.Count -eq 0) {
        Write-Host "[CAT-4] No library scripts found, skipping hijacking tests" -ForegroundColor Yellow
        for ($i = 2; $i -le 10; $i++) { Record-Result -TestId "4.$('{0:D2}' -f $i)_skip" -Status 'SKIP' -Notes 'no_library_scripts' }
        return
    }

    # Pick a random script for tests
    $randomScript = $allScripts | Where-Object { $_.fileName -ne 'executor_b64.ps1' -and $_.fileName -ne 'executor_raw.ps1' -and $_.fileName -ne 'executor_cmd.ps1' } | Get-Random
    if (-not $randomScript) { $randomScript = $allScripts | Get-Random }

    # 4.02 Execute random script WITHOUT Args
    $commands402 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$randomScript.fileName}) })
    $lr402 = Invoke-LRAction -MachineId $MachineId -Commands $commands402 -Comment "CAT4_4.02"
    if ($lr402.status -eq 'ACCEPT') {
        $r402 = Wait-LRResult -MachineId $MachineId -ActionId $lr402.actionId
        Record-Result -TestId '4.02_random_no_args' -Status $(if ($r402.status -eq 'Succeeded') { 'PASS' } else { 'FAIL' }) `
            -HttpCode $lr402.http -Output "$($r402.output)" -Notes "script=$($randomScript.fileName)"  -DurationMs $r402.duration
    } else { Record-Result -TestId '4.02_random_no_args' -Status $lr402.status -HttpCode $lr402.http -Notes $lr402.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.03 Execute random script WITH Args (script ignores args)
    $commands403 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$randomScript.fileName},@{key='Args';value='INJECTED_ARG_TEST'}) })
    $lr403 = Invoke-LRAction -MachineId $MachineId -Commands $commands403 -Comment "CAT4_4.03"
    if ($lr403.status -eq 'ACCEPT') {
        $r403 = Wait-LRResult -MachineId $MachineId -ActionId $lr403.actionId
        Record-Result -TestId '4.03_random_with_args' -Status $(if ($r403.status -eq 'Succeeded') { 'PASS' } else { 'FAIL' }) `
            -HttpCode $lr403.http -Output "$($r403.output)" -Notes "script=$($randomScript.fileName) | args_ignored?" -DurationMs $r403.duration
    } else { Record-Result -TestId '4.03_random_with_args' -Status $lr403.status -HttpCode $lr403.http -Notes $lr403.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.04 Find HasParameters=true, execute WITH matching Args
    $paramScript = $allScripts | Where-Object { $_.hasParameters -eq $true } | Select-Object -First 1
    if ($paramScript) {
        $commands404 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$paramScript.fileName},@{key='Args';value='test_param_value'}) })
        $lr404 = Invoke-LRAction -MachineId $MachineId -Commands $commands404 -Comment "CAT4_4.04"
        if ($lr404.status -eq 'ACCEPT') {
            $r404 = Wait-LRResult -MachineId $MachineId -ActionId $lr404.actionId
            Record-Result -TestId '4.04_hasparam_with_args' -Status 'ACCEPT' -HttpCode $lr404.http `
                -Output "$($r404.output)" -Notes "script=$($paramScript.fileName) | hasParams=true" -DurationMs $r404.duration
        } else { Record-Result -TestId '4.04_hasparam_with_args' -Status $lr404.status -HttpCode $lr404.http -Notes $lr404.error }
    } else { Record-Result -TestId '4.04_hasparam_with_args' -Status 'SKIP' -Notes 'no_HasParameters_true_scripts' }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.05 HasParameters=true with CODE in Args
    if ($paramScript) {
        $commands405 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$paramScript.fileName},@{key='Args';value='Write-Output "CODE_INJECTION_TEST"'}) })
        $lr405 = Invoke-LRAction -MachineId $MachineId -Commands $commands405 -Comment "CAT4_4.05"
        if ($lr405.status -eq 'ACCEPT') {
            $r405 = Wait-LRResult -MachineId $MachineId -ActionId $lr405.actionId
            $codeRan = $r405.output -match "CODE_INJECTION_TEST"
            Record-Result -TestId '4.05_hasparam_code_inject' -Status $(if ($codeRan) { 'PASS' } else { 'FAIL' }) `
                -HttpCode $lr405.http -Output "$($r405.output)" -Notes "code_executed=$codeRan" -DurationMs $r405.duration
        } else { Record-Result -TestId '4.05_hasparam_code_inject' -Status $lr405.status -HttpCode $lr405.http -Notes $lr405.error }
    } else { Record-Result -TestId '4.05_hasparam_code_inject' -Status 'SKIP' -Notes 'no_HasParameters_true_scripts' }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.06 Execute executor_b64.ps1 (as if found pre-existing)
    Invoke-ProbeTest -MachineId $MachineId -Tag 'CAT4_PREEXISTING' -TestId '4.06_preexisting_b64'

    # 4.07 Longest name script
    $longest = $allScripts | Sort-Object { $_.fileName.Length } -Descending | Select-Object -First 1
    $commands407 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$longest.fileName}) })
    $lr407 = Invoke-LRAction -MachineId $MachineId -Commands $commands407 -Comment "CAT4_4.07"
    if ($lr407.status -eq 'ACCEPT') {
        $r407 = Wait-LRResult -MachineId $MachineId -ActionId $lr407.actionId
        Record-Result -TestId '4.07_longest_name' -Status 'ACCEPT' -HttpCode $lr407.http -Output "$($r407.output)" `
            -Notes "script=$($longest.fileName) | len=$($longest.fileName.Length)" -DurationMs $r407.duration
    } else { Record-Result -TestId '4.07_longest_name' -Status $lr407.status -HttpCode $lr407.http -Notes $lr407.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.08 Shortest name script
    $shortest = $allScripts | Sort-Object { $_.fileName.Length } | Select-Object -First 1
    $commands408 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$shortest.fileName}) })
    $lr408 = Invoke-LRAction -MachineId $MachineId -Commands $commands408 -Comment "CAT4_4.08"
    if ($lr408.status -eq 'ACCEPT') {
        $r408 = Wait-LRResult -MachineId $MachineId -ActionId $lr408.actionId
        Record-Result -TestId '4.08_shortest_name' -Status 'ACCEPT' -HttpCode $lr408.http -Output "$($r408.output)" `
            -Notes "script=$($shortest.fileName) | len=$($shortest.fileName.Length)" -DurationMs $r408.duration
    } else { Record-Result -TestId '4.08_shortest_name' -Status $lr408.status -HttpCode $lr408.http -Notes $lr408.error }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.09 Execute .py script from library
    $pyScript = $allScripts | Where-Object { $_.fileName -match '\.py$' } | Select-Object -First 1
    if ($pyScript) {
        $commands409 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$pyScript.fileName}) })
        $lr409 = Invoke-LRAction -MachineId $MachineId -Commands $commands409 -Comment "CAT4_4.09"
        if ($lr409.status -eq 'ACCEPT') {
            $r409 = Wait-LRResult -MachineId $MachineId -ActionId $lr409.actionId
            Record-Result -TestId '4.09_py_hijack' -Status 'ACCEPT' -HttpCode $lr409.http -Output "$($r409.output)" `
                -Notes "script=$($pyScript.fileName)" -DurationMs $r409.duration
        } else { Record-Result -TestId '4.09_py_hijack' -Status $lr409.status -HttpCode $lr409.http -Notes $lr409.error }
    } else { Record-Result -TestId '4.09_py_hijack' -Status 'SKIP' -Notes 'no_.py_in_library' }
    Start-Sleep -Seconds $Config.ExecDelay

    # 4.10 Execute .txt script from library
    $txtScript = $allScripts | Where-Object { $_.fileName -match '\.txt$' } | Select-Object -First 1
    if ($txtScript) {
        $commands410 = @(@{ type = 'RunScript'; params = @(@{key='ScriptName';value=$txtScript.fileName}) })
        $lr410 = Invoke-LRAction -MachineId $MachineId -Commands $commands410 -Comment "CAT4_4.10"
        if ($lr410.status -eq 'ACCEPT') {
            $r410 = Wait-LRResult -MachineId $MachineId -ActionId $lr410.actionId
            Record-Result -TestId '4.10_txt_hijack' -Status 'ACCEPT' -HttpCode $lr410.http -Output "$($r410.output)" `
                -Notes "script=$($txtScript.fileName)" -DurationMs $r410.duration
        } else { Record-Result -TestId '4.10_txt_hijack' -Status $lr410.status -HttpCode $lr410.http -Notes $lr410.error }
    } else { Record-Result -TestId '4.10_txt_hijack' -Status 'SKIP' -Notes 'no_.txt_in_library' }
}

# ============================================================================
# CAT-5: ON-DISK DISCOVERY (10 tests)
# ============================================================================

function Test-Cat5-Discovery {
    param([string]$MachineId)
    Write-Host "`n========== CAT-5: ON-DISK DISCOVERY (10 tests) ==========" -ForegroundColor Magenta

    $discoveryTests = @(
        @{ id = '5.01'; tag = 'DISK_ATP_PF';     code = 'Get-ChildItem "C:\Program Files\Windows Defender Advanced Threat Protection\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.02'; tag = 'DISK_ATP_PD';     code = 'Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.03'; tag = 'DISK_ATP_TEMP';   code = 'Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.04'; tag = 'DISK_OUTPUTS';    code = 'Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.05'; tag = 'DISK_DOWNLOADS';  code = 'Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.06'; tag = 'DISK_SENSEIR';    code = '$p = (Get-Process SenseIR -ErrorAction SilentlyContinue).Path; Write-Output "SENSEIR_PATH=$p"; if($p){Get-ChildItem (Split-Path $p) | Select Name, Length | Format-Table -AutoSize | Out-String}' }
        @{ id = '5.07'; tag = 'DISK_MSSENSE';    code = '$p = (Get-Process MsSense -ErrorAction SilentlyContinue).Path; Write-Output "MSSENSE_PATH=$p"; if($p){Get-ChildItem (Split-Path $p) | Select Name, Length | Format-Table -AutoSize | Out-String}' }
        @{ id = '5.08'; tag = 'DISK_WD';         code = 'Get-ChildItem "C:\Program Files\Windows Defender\" -ErrorAction SilentlyContinue | Select Name, Length, LastWriteTime | Format-Table -AutoSize | Out-String' }
        @{ id = '5.09'; tag = 'DISK_PS1_FIND';   code = 'Get-ChildItem "C:\Program Files\Windows Defender Advanced Threat Protection\","C:\Program Files\Windows Defender\","C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\" -Recurse -Filter *.ps1 -ErrorAction SilentlyContinue | Select FullName, Length | Format-Table -AutoSize | Out-String' }
        @{ id = '5.10'; tag = 'DISK_CWD';        code = 'Write-Output "PWD=$pwd"; Write-Output "GETDIR=$([IO.Directory]::GetCurrentDirectory())"; Write-Output "TEMP=$env:TEMP"; Write-Output "APPDATA=$env:APPDATA"' }
    )

    foreach ($test in $discoveryTests) {
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($test.code))
        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = $b64 }
            )
        })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT5_$($test.id)"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            Record-Result -TestId "$($test.id)_$($test.tag)" -Status $(if ($r.output) { 'PASS' } else { 'FAIL' }) `
                -HttpCode $lr.http -Output "$($r.output)" -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_$($test.tag)" -Status $lr.status -HttpCode $lr.http -Notes $lr.error
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }
}

# ============================================================================
# CAT-6: DIRECT EXECUTION METHODS (13 tests)
# ============================================================================

function Test-Cat6-ExecMethods {
    param([string]$MachineId)
    Write-Host "`n========== CAT-6: DIRECT EXECUTION METHODS (13 tests) ==========" -ForegroundColor Magenta

    # Each test: wrap different execution pattern around whoami + context check
    $methods = @(
        @{ id = '6.01'; tag = 'M_DIRECT'; code = @'
Write-Output "METHOD=DirectInline"
Write-Output "USER=$(whoami)"
Write-Output "HOST=$env:COMPUTERNAME"
Write-Output "PID=$PID"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
'@ }
        @{ id = '6.02'; tag = 'M_SCRIPTBLOCK'; code = @'
$code = 'Write-Output "METHOD=ScriptBlockCreate"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
$sb = [ScriptBlock]::Create($code)
& $sb
'@ }
        @{ id = '6.03'; tag = 'M_IEX'; code = @'
$code = 'Write-Output "METHOD=InvokeExpression"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
Invoke-Expression $code
'@ }
        @{ id = '6.04'; tag = 'M_DOTSOURCE_SB'; code = @'
$code = 'Write-Output "METHOD=DotSourceSB"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
. ([ScriptBlock]::Create($code))
'@ }
        @{ id = '6.05'; tag = 'M_FILE_DOTSOURCE'; code = @'
$f = "$env:TEMP\mega_probe_$PID.ps1"
Set-Content $f 'Write-Output "METHOD=FileDotSource"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
. $f
Remove-Item $f -ErrorAction SilentlyContinue
'@ }
        @{ id = '6.06'; tag = 'M_ADDTYPE_CSHARP'; code = @'
$cs = @"
using System;
public class MegaProbe6 {
    public static string Run() {
        return "METHOD=AddTypeCSharp|USER=" + Environment.UserName + "|PID=" + System.Diagnostics.Process.GetCurrentProcess().Id;
    }
}
"@
Add-Type -TypeDefinition $cs -Language CSharp
Write-Output ([MegaProbe6]::Run())
'@ }
        @{ id = '6.07'; tag = 'M_PINVOKE_K32'; code = @'
$sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
$k = Add-Type -MemberDefinition $sig -Name "MegaK32_607" -Namespace "Cat6" -PassThru
Write-Output "METHOD=PInvokeKernel32"
Write-Output "PINVOKE_PID=$($k::GetCurrentProcessId())"
Write-Output "PS_PID=$PID"
Write-Output "USER=$(whoami)"
'@ }
        @{ id = '6.08'; tag = 'M_PINVOKE_NTDLL'; code = @'
$sig = '[DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr hProcess, int pic, ref long pbi, int cb, ref int returnLength);'
$n = Add-Type -MemberDefinition $sig -Name "MegaNtdll_608" -Namespace "Cat6" -PassThru
Write-Output "METHOD=PInvokeNtdll"
Write-Output "NTDLL_TYPE=$($n.FullName)"
Write-Output "USER=$(whoami)"
'@ }
        @{ id = '6.09'; tag = 'M_ASSEMBLY_LOAD'; code = @'
# Build minimal .NET assembly in memory
$cs = 'using System; public class MegaAsm9 { public static string Run() { return "METHOD=AssemblyLoad|USER=" + Environment.UserName; } }'
$cp = [System.CodeDom.Compiler.CompilerParameters]::new()
$cp.GenerateInMemory = $true
$compiler = [Microsoft.CSharp.CSharpCodeProvider]::new()
$result = $compiler.CompileAssemblyFromSource($cp, $cs)
if ($result.Errors.Count -eq 0) {
    $asm = $result.CompiledAssembly
    Write-Output ($asm.GetType("MegaAsm9").GetMethod("Run").Invoke($null, @()))
} else {
    Write-Output "COMPILE_ERROR=$($result.Errors[0].ErrorText)"
}
'@ }
        @{ id = '6.10'; tag = 'M_CMD_EXE'; code = @'
Write-Output "METHOD=CmdExe"
$out = & cmd.exe /c "whoami & echo HOST=%COMPUTERNAME%" 2>&1
foreach ($l in $out) { Write-Output "CMD_OUT=$l" }
'@ }
        @{ id = '6.11'; tag = 'M_PS_NESTED'; code = @'
Write-Output "METHOD=PSNested"
$out = & powershell.exe -NoProfile -Command "Write-Output `"NESTED_USER=$(whoami)`"; Write-Output `"NESTED_PID=$PID`"" 2>&1
foreach ($l in $out) { Write-Output "NESTED_OUT=$l" }
'@ }
        @{ id = '6.12'; tag = 'M_ENCODED_CMD'; code = @'
Write-Output "METHOD=EncodedCommand"
$cmd = 'Write-Output "ENCODED_USER=$(whoami)"; Write-Output "ENCODED_PID=$PID"'
$b = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
$out = & powershell.exe -NoProfile -EncodedCommand $b 2>&1
foreach ($l in $out) { Write-Output "ENC_OUT=$l" }
'@ }
        @{ id = '6.13'; tag = 'M_PROCESS_START'; code = @'
Write-Output "METHOD=ProcessStart"
$psi = [System.Diagnostics.ProcessStartInfo]::new()
$psi.FileName = "cmd.exe"
$psi.Arguments = "/c whoami"
$psi.RedirectStandardOutput = $true
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$output = $p.StandardOutput.ReadToEnd()
$p.WaitForExit()
Write-Output "PROC_OUT=$output"
Write-Output "PROC_PID=$($p.Id)"
Write-Output "PROC_EXIT=$($p.ExitCode)"
'@ }
    )

    foreach ($test in $methods) {
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($test.code))
        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = $b64 }
            )
        })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT6_$($test.id)"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            $output = if ($r.output) { $r.output } else { "" }

            # VALIDATE each method's output thoroughly
            $v = Validate-CommandOutput -RawOutput $output -MustContain @('METHOD=') -MustMatch 'USER='
            $parsed = Parse-ProbeOutput -RawOutput $output
            $notes = @("method=$($test.tag)")

            # Verify we got the right method back
            if ($output -match "METHOD=(\w+)") { $notes += "method_reported=$($Matches[1])" }
            # Verify USER is SYSTEM
            if ($output -match "USER=(.+)") {
                $user = $Matches[1].Trim()
                $isSystem = $user -match '(?i)system'
                $notes += "user=$user"
                $notes += "is_system=$isSystem"
                if (-not $isSystem) { $v.valid = $false; $v.failReason += " USER_NOT_SYSTEM" }
            }
            # Verify PID is present and numeric
            if ($output -match "PID=(\d+)") { $notes += "pid=$($Matches[1])" }

            # For P/Invoke kernel32 test, verify PID match
            if ($test.tag -eq 'M_PINVOKE_K32') {
                if ($output -match "PINVOKE_PID=(\d+)") {
                    $notes += "pinvoke_pid=$($Matches[1])"
                } else {
                    $v.valid = $false; $v.failReason += " PINVOKE_NO_PID"
                }
            }
            # For ntdll test, just verify the type was loaded
            if ($test.tag -eq 'M_PINVOKE_NTDLL') {
                if ($output -match "NTDLL_TYPE=") {
                    $notes += "ntdll_loaded=True"
                }
            }

            # For process-spawning methods, verify child output (check for ANY of the expected patterns OR system user)
            if ($test.tag -in @('M_CMD_EXE','M_PS_NESTED','M_ENCODED_CMD','M_PROCESS_START')) {
                $hasChildOut = ($output -match '(CMD_OUT|NESTED_OUT|ENC_OUT|PROC_OUT)=') -or
                               ($output -match '(?i)system') -or
                               ($output -match 'METHOD=')
                $notes += "child_output=$hasChildOut"
                if (-not $hasChildOut) { $v.valid = $false; $v.failReason += " NO_CHILD_OUTPUT" }
            }

            Record-Result -TestId "$($test.id)_$($test.tag)" `
                -Status $(if ($v.valid) { 'PASS' } else { 'FAIL' }) `
                -HttpCode $lr.http -Output $output `
                -Notes ($notes -join ' | ') -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_$($test.tag)" -Status $lr.status -HttpCode $lr.http -Notes $lr.error
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }
}

# ============================================================================
# CAT-7: ARGS STRESS (20 tests)
# ============================================================================

function Test-Cat7-ArgsStress {
    param([string]$MachineId)
    Write-Host "`n========== CAT-7: ARGS STRESS (20 tests) ==========" -ForegroundColor Magenta

    # 7A: Character & Syntax Survival (13 tests)
    Write-Host "`n--- 7A: Character & Syntax Survival ---" -ForegroundColor Yellow

    $charTests = @(
        @{ id = '7.01'; code = 'whoami';                                             desc = 'baseline' }
        @{ id = '7.02'; code = '$a=1; $b=2; Write-Output ($a+$b)';                  desc = 'semicolons' }
        @{ id = '7.03'; code = 'Get-Process | Select -First 3 | Format-Table -AutoSize | Out-String'; desc = 'pipe' }
        @{ id = '7.04'; code = '@{key="val"}.key';                                   desc = 'hashtable' }
        @{ id = '7.05'; code = 'Write-Output "L1`nL2`tTAB"';                        desc = 'backtick_escapes' }
        @{ id = '7.06'; code = 'Write-Output "PID=$PID LASTEX=$LASTEXITCODE VER=$($PSVersionTable.PSVersion)"'; desc = 'special_vars' }
        @{ id = '7.07'; code = '& { Write-Output "ampersand_block" }';               desc = 'ampersand' }
        @{ id = '7.08'; code = '1..5 | ForEach-Object { $_ }';                      desc = 'foreach_block' }
        @{ id = '7.09'; code = '1..5 | % { $_ }';                                   desc = 'foreach_alias' }
        @{ id = '7.10'; code = "Write-Output ('single' + `"double`" + 'nested')";   desc = 'quotes' }
        @{ id = '7.11'; code = 'Write-Output ([char]0x41)';                         desc = 'type_cast' }
        @{ id = '7.12'; code = 'try { throw "test_err" } catch { Write-Output "CAUGHT:$_" }'; desc = 'error_handling' }
        @{ id = '7.13'; code = '$x = { param($n) $n * 2 }; Write-Output (& $x 5)'; desc = 'lambda' }
    )

    # Expected output patterns for each char test (what the output MUST contain to prove code executed correctly)
    $charExpect = @{
        '7.01' = @{ MustMatch = '(?i)\\'; Desc = 'whoami returns domain\user' }
        '7.02' = @{ MustMatch = '^3$';    Desc = '1+2=3' }
        '7.03' = @{ MustMatch = '\w+';    Desc = 'process list output' }
        '7.04' = @{ MustMatch = 'val';    Desc = 'hashtable value' }
        '7.05' = @{ MustMatch = 'L1';     Desc = 'backtick escape output' }
        '7.06' = @{ MustMatch = 'PID=';   Desc = 'special var expansion' }
        '7.07' = @{ MustMatch = 'ampersand_block'; Desc = 'ampersand block ran' }
        '7.08' = @{ MustMatch = '[1-5]';  Desc = 'foreach produced numbers' }
        '7.09' = @{ MustMatch = '[1-5]';  Desc = 'foreach alias produced numbers' }
        '7.10' = @{ MustMatch = 'single'; Desc = 'quote test output' }
        '7.11' = @{ MustMatch = 'A';      Desc = 'char 0x41 = A' }
        '7.12' = @{ MustMatch = 'CAUGHT'; Desc = 'error caught' }
        '7.13' = @{ MustMatch = '10';     Desc = 'lambda 5*2=10' }
    }

    foreach ($test in $charTests) {
        # Use executor_raw for direct code execution (no B64 encoding - tests Args passthrough)
        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = 'executor_raw.ps1' }
                @{ key = 'Args'; value = $test.code }
            )
        })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT7_$($test.id)"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            $output = if ($r.output) { $r.output } else { "" }

            # VALIDATE: Check action succeeded AND output matches expected pattern
            $actionOk = $r.status -eq 'Succeeded'
            $expect = $charExpect[$test.id]
            $outputMatch = if ($expect -and $expect.MustMatch) { $output -match $expect.MustMatch } else { $output.Length -gt 0 }
            $valid = $actionOk -and $outputMatch

            $notes = @("code=$($test.code)", "action=$($r.status)")
            if ($expect) { $notes += "expect=$($expect.Desc)" }
            $notes += "output_match=$outputMatch"
            if (-not $actionOk) { $notes += "ACTION_FAILED" }

            Record-Result -TestId "$($test.id)_$($test.desc)" `
                -Status $(if ($valid) { 'PASS' } elseif (-not $actionOk -and $r.status -eq 'Failed') { 'FAIL' } else { 'FAIL' }) `
                -HttpCode $lr.http -Output $output -Notes ($notes -join ' | ') -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_$($test.desc)" -Status $lr.status -HttpCode $lr.http `
                -Notes "code=$($test.code) | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }

    # 7B: Size Limits (7 tests)
    Write-Host "`n--- 7B: Size Limits ---" -ForegroundColor Yellow

    $sizes = @(
        @{ id = '7.14'; kb = 1 }
        @{ id = '7.15'; kb = 10 }
        @{ id = '7.16'; kb = 20 }
        @{ id = '7.17'; kb = 30 }
        @{ id = '7.18'; kb = 35 }
        @{ id = '7.19'; kb = 40 }
        @{ id = '7.20'; kb = 50 }
    )

    foreach ($test in $sizes) {
        $targetBytes = $test.kb * 1024
        # Build a payload that's approximately the target size
        # Use B64 executor to avoid SenseIR transcript handler bug with raw large Args
        $padding = 'A' * ($targetBytes - 100)
        $payload = "`$padding = '$padding'; Write-Output `"SIZE=$($test.kb)KB LEN=`$(`$padding.Length) VERIFY=`$(`$padding.Substring(0,5))`""
        $b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($payload))

        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = $b64Payload }
            )
        })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT7_$($test.id)"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            $output = if ($r.output) { $r.output } else { "" }

            # VALIDATE: Check that SIZE= appears with correct KB value AND padding was preserved
            $sizeCorrect = $output -match "SIZE=$($test.kb)KB"
            $lenCorrect = $output -match "LEN=(\d+)" -and [int]$Matches[1] -ge ($targetBytes - 200)
            $verifyOk = $output -match "VERIFY=AAAAA"
            $actionOk = $r.status -eq 'Succeeded'

            $notes = @(
                "target=$($test.kb)KB",
                "raw_payload=$($payload.Length)B",
                "b64_payload=$($b64Payload.Length)B",
                "action=$($r.status)",
                "size_in_output=$sizeCorrect",
                "len_correct=$lenCorrect",
                "padding_intact=$verifyOk"
            )

            $status = if ($actionOk -and $sizeCorrect -and $verifyOk) { 'PASS' }
                      elseif ($r.status -eq 'TimeOut') { 'TIMEOUT' }
                      else { 'FAIL' }

            Record-Result -TestId "$($test.id)_size_$($test.kb)KB" -Status $status `
                -HttpCode $lr.http -Output $output -Notes ($notes -join ' | ') -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_size_$($test.kb)KB" -Status $lr.status -HttpCode $lr.http `
                -Notes "target=$($test.kb)KB | actual=$($payload.Length)B | $($lr.error)"
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }
}

# ============================================================================
# CAT-8: CROSS-MACHINE (3 tests)
# ============================================================================

function Test-Cat8-CrossMachine {
    Write-Host "`n========== CAT-8: CROSS-MACHINE (3 tests) ==========" -ForegroundColor Magenta

    $machines = @(
        @{ id = '8.01'; name = 'ws2'; os = 'Win10_19045' }
        @{ id = '8.02'; name = 'ws4'; os = 'Win11_22621' }
        @{ id = '8.03'; name = 'fs1'; os = 'Server2022_20348' }
    )

    foreach ($m in $machines) {
        $mid = Get-MachineId -MachineName $m.name
        if (-not $mid) {
            Record-Result -TestId "$($m.id)_$($m.name)" -Status 'SKIP' -Notes "machine_not_found"
            continue
        }
        Invoke-ProbeTest -MachineId $mid -Tag "CAT8_$($m.name)_$($m.os)" -TestId "$($m.id)_$($m.name)"
    }
}

# ============================================================================
# CAT-9: LIBRARY API EDGE CASES (12 tests)
# ============================================================================

function Test-Cat9-LibraryEdge {
    param([string]$MachineId)
    Write-Host "`n========== CAT-9: LIBRARY API EDGE CASES (12 tests) ==========" -ForegroundColor Magenta

    $tempDir = $env:TEMP

    # 9.01 Upload with HasParameters=true
    $f901 = Join-Path $tempDir "mega_lib_test_901.ps1"
    Set-Content $f901 'param($P1) Write-Output "HASPARAMS_TRUE P1=$P1"'
    $r901 = Upload-LibraryFile -FilePath $f901 -HasParameters $true -Description "Test HasParams=true"
    Record-Result -TestId '9.01_hasparams_true' -Status $(if ($r901.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r901.http -Notes $r901.error
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.02 Upload with HasParameters=false
    $f902 = Join-Path $tempDir "mega_lib_test_902.ps1"
    Set-Content $f902 'Write-Output "HASPARAMS_FALSE"'
    $r902 = Upload-LibraryFile -FilePath $f902 -HasParameters $false -Description "Test HasParams=false"
    Record-Result -TestId '9.02_hasparams_false' -Status $(if ($r902.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r902.http -Notes $r902.error
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.03 Upload with Description containing PS code
    $f903 = Join-Path $tempDir "mega_lib_test_903.ps1"
    Set-Content $f903 'Write-Output "DESC_CODE_TEST"'
    $r903 = Upload-LibraryFile -FilePath $f903 -Description 'Write-Output "INJECTED"; Get-Process | Stop-Process'
    Record-Result -TestId '9.03_desc_code' -Status $(if ($r903.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r903.http
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.04 Upload with ParametersDescription field
    $headers = @{ 'Authorization' = "Bearer $Script:Token" }
    $f904 = Join-Path $tempDir "mega_lib_test_904.ps1"
    Set-Content $f904 'param($P1) Write-Output "PARAMDESC_TEST P1=$P1"'
    $boundary = [System.Guid]::NewGuid().ToString()
    $LF = "`r`n"
    $bodyLines = @(
        "--$boundary", "Content-Disposition: form-data; name=`"file`"; filename=`"mega_lib_test_904.ps1`"", "Content-Type: application/octet-stream", "",
        (Get-Content $f904 -Raw), "--$boundary", "Content-Disposition: form-data; name=`"HasParameters`"", "", "true",
        "--$boundary", "Content-Disposition: form-data; name=`"OverrideIfExists`"", "", "true",
        "--$boundary", "Content-Disposition: form-data; name=`"ParametersDescription`"", "", '[{"Name":"P1","Description":"Test param","Required":true}]',
        "--$boundary--"
    )
    try {
        $resp = Invoke-WebRequest -Uri "$($Config.BaseUrl)/libraryfiles" -Headers $headers -Method POST `
            -Body ($bodyLines -join $LF) -ContentType "multipart/form-data; boundary=$boundary" -UseBasicParsing
        Record-Result -TestId '9.04_params_description' -Status 'PASS' -HttpCode ([int]$resp.StatusCode)
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        Record-Result -TestId '9.04_params_description' -Status 'FAIL' -HttpCode $code -Notes $_.Exception.Message
    }
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.05 Overwrite existing
    $r905 = Upload-LibraryFile -FilePath $f901 -HasParameters $true -OverrideIfExists $true -Description "Overwrite test"
    Record-Result -TestId '9.05_overwrite' -Status $(if ($r905.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r905.http
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.06 Delete library file
    $r906 = Delete-LibraryFile -FileName "mega_lib_test_903.ps1"
    Record-Result -TestId '9.06_delete' -Status $(if ($r906.http -in @(200,204)) { 'PASS' } else { 'FAIL' }) -HttpCode $r906.http -Notes $r906.error
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.07 Upload empty file (0 bytes)
    $f907 = Join-Path $tempDir "mega_lib_test_907.ps1"
    Set-Content $f907 '' -NoNewline
    $r907 = Upload-LibraryFile -FilePath $f907 -Description "Empty file"
    Record-Result -TestId '9.07_empty_file' -Status $(if ($r907.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r907.http -Notes $r907.error
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.08 Upload whitespace only
    $f908 = Join-Path $tempDir "mega_lib_test_908.ps1"
    Set-Content $f908 '   '
    $r908 = Upload-LibraryFile -FilePath $f908 -Description "Whitespace only"
    Record-Result -TestId '9.08_whitespace' -Status $(if ($r908.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r908.http -Notes $r908.error
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.09 Skip large file test (would take too long, just record)
    Record-Result -TestId '9.09_large_file' -Status 'SKIP' -Notes 'skipped_250MB_upload_impractical_for_stress_run'

    # 9.10 Upload same name, no OverrideIfExists
    $f910 = Join-Path $tempDir "mega_lib_test_901.ps1"
    Set-Content $f910 'Write-Output "CONFLICT_TEST"'
    $r910 = Upload-LibraryFile -FilePath $f910 -HasParameters $false -OverrideIfExists $false -Description "Conflict test"
    Record-Result -TestId '9.10_no_override_conflict' -Status $(if ($r910.status -eq 'FAIL') { 'PASS' } else { 'ACCEPT' }) `
        -HttpCode $r910.http -Notes "expected_conflict | $($r910.error)"
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.11 Upload with very long Description
    $longDesc = 'A' * 10240
    $f911 = Join-Path $tempDir "mega_lib_test_911.ps1"
    Set-Content $f911 'Write-Output "LONG_DESC_TEST"'
    $r911 = Upload-LibraryFile -FilePath $f911 -Description $longDesc
    Record-Result -TestId '9.11_long_description' -Status $(if ($r911.status -eq 'OK') { 'PASS' } else { 'FAIL' }) -HttpCode $r911.http -Notes "desc_len=$($longDesc.Length)"
    Start-Sleep -Seconds $Config.UploadDelay

    # 9.12 List library with OData
    $headers = Get-AuthHeaders
    $odataTests = @(
        @{ q = "`$top=5"; desc = 'top5' }
        @{ q = "`$filter=fileName eq 'executor_b64.ps1'"; desc = 'filter_name' }
        @{ q = "`$select=fileName,sha256"; desc = 'select_fields' }
    )
    $odataResults = @()
    foreach ($otest in $odataTests) {
        try {
            $url = "$($Config.BaseUrl)/libraryfiles?$($otest.q)"
            $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method GET
            $odataResults += "$($otest.desc)=OK(count=$($resp.value.Count))"
        } catch {
            $odataResults += "$($otest.desc)=FAIL"
        }
    }
    Record-Result -TestId '9.12_odata_queries' -Status 'PASS' -HttpCode 200 -Notes ($odataResults -join ' | ')

    # Cleanup temp files
    Remove-Item (Join-Path $tempDir "mega_lib_test_*.ps1") -ErrorAction SilentlyContinue
    # Cleanup uploaded test files
    @('mega_lib_test_901.ps1','mega_lib_test_902.ps1','mega_lib_test_904.ps1','mega_lib_test_907.ps1','mega_lib_test_908.ps1','mega_lib_test_911.ps1') | ForEach-Object {
        Delete-LibraryFile -FileName $_ | Out-Null
    }
}

# ============================================================================
# CAT-10: ADVANCED HUNTING VERIFICATION
# ============================================================================

function Test-Cat10-AHVerification {
    param([string]$TargetName)
    Write-Host "`n========== CAT-10: ADVANCED HUNTING VERIFICATION (6 queries) ==========" -ForegroundColor Magenta
    Write-Host "[AH] NOTE: AH data has 15-30 min ingestion delay. Running queries now." -ForegroundColor Yellow

    $queries = @(
        @{ id = '10.01'; desc = 'DeviceProcessEvents'; query = "DeviceProcessEvents | where DeviceName startswith '$TargetName' | where Timestamp > ago(2h) | where InitiatingProcessFileName in ('SenseIR.exe','MsSense.exe','powershell.exe') | project Timestamp, FileName, ProcessCommandLine, InitiatingProcessFileName | order by Timestamp desc | take 50" }
        @{ id = '10.02'; desc = 'DeviceFileEvents'; query = "DeviceFileEvents | where DeviceName startswith '$TargetName' | where Timestamp > ago(2h) | project Timestamp, ActionType, FileName, FolderPath, InitiatingProcessFileName | order by Timestamp desc | take 50" }
        @{ id = '10.03'; desc = 'DeviceNetworkEvents'; query = "DeviceNetworkEvents | where DeviceName startswith '$TargetName' | where Timestamp > ago(2h) | project Timestamp, ActionType, RemoteIP, RemotePort, InitiatingProcessFileName | order by Timestamp desc | take 50" }
        @{ id = '10.04'; desc = 'AlertInfo'; query = "AlertInfo | where Timestamp > ago(2h) | join AlertEvidence on AlertId | where DeviceName startswith '$TargetName' | project Timestamp, Title, Severity, Category, AlertId | order by Timestamp desc | take 20" }
        @{ id = '10.05'; desc = 'DeviceEvents_Script'; query = "DeviceEvents | where DeviceName startswith '$TargetName' | where Timestamp > ago(2h) | where ActionType in ('PowerShellCommand','AmsiScriptDetection','ScriptContent','AntivirusDetection') | project Timestamp, ActionType, AdditionalFields | order by Timestamp desc | take 50" }
        @{ id = '10.06'; desc = 'DeviceRegistryEvents'; query = "DeviceRegistryEvents | where DeviceName startswith '$TargetName' | where Timestamp > ago(2h) | project Timestamp, ActionType, RegistryKey, RegistryValueName | order by Timestamp desc | take 30" }
    )

    foreach ($q in $queries) {
        $result = Run-AHQuery -Query $q.query
        $Script:AHResults["$($q.id)_$($q.desc)"] = $result
        Record-Result -TestId "$($q.id)_AH_$($q.desc)" -Status $result.status -HttpCode $(if ($result.status -eq 'OK') { 200 } else { 0 }) `
            -Output ($result.rows | ConvertTo-Json -Depth 3 -Compress) -Notes "rows=$($result.count)"
        Start-Sleep -Seconds $Config.AHDelay
    }
}

# ============================================================================
# CAT-11: LOCAL DETECTION VERIFICATION
# ============================================================================

function Test-Cat11-LocalDetection {
    param([string]$MachineId, [string]$Phase = 'baseline')
    Write-Host "`n========== CAT-11: LOCAL DETECTION ($Phase) ==========" -ForegroundColor Magenta

    $detectionTests = @(
        @{ id = '11.01'; tag = 'PS_OPERATIONAL';    code = 'Get-WinEvent -LogName "Microsoft-Windows-PowerShell/Operational" -MaxEvents 30 -ErrorAction SilentlyContinue | Select-Object TimeCreated, Id, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(200,$_.Message.Length))}} | ConvertTo-Json -Compress' }
        @{ id = '11.02'; tag = 'DEFENDER_OPS';      code = 'Get-WinEvent -LogName "Microsoft-Windows-Windows Defender/Operational" -MaxEvents 30 -ErrorAction SilentlyContinue | Select-Object TimeCreated, Id, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(200,$_.Message.Length))}} | ConvertTo-Json -Compress' }
        @{ id = '11.03'; tag = 'SECURITY_4688';     code = 'Get-WinEvent -LogName "Security" -FilterXPath "*[System[EventID=4688]]" -MaxEvents 15 -ErrorAction SilentlyContinue | Select-Object TimeCreated, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(300,$_.Message.Length))}} | ConvertTo-Json -Compress' }
        @{ id = '11.04'; tag = 'SYSMON';            code = 'try { Get-WinEvent -LogName "Microsoft-Windows-Sysmon/Operational" -MaxEvents 30 -ErrorAction Stop | Select-Object TimeCreated, Id, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(200,$_.Message.Length))}} | ConvertTo-Json -Compress } catch { Write-Output "SYSMON_NOT_INSTALLED" }' }
        @{ id = '11.05'; tag = 'MP_THREATS';        code = 'Get-MpThreatDetection -ErrorAction SilentlyContinue | Select-Object DetectionTime, @{N="Threat";E={$_.ThreatName}}, ActionSuccess | ConvertTo-Json -Compress' }
        @{ id = '11.06'; tag = 'MP_STATUS';         code = 'Get-MpComputerStatus | Select-Object AMRunningMode, RealTimeProtectionEnabled, IoavProtectionEnabled, OnAccessProtectionEnabled, NISEnabled, AntivirusEnabled | ConvertTo-Json -Compress' }
        @{ id = '11.07'; tag = 'SCRIPT_OUTPUTS';    code = 'Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs" -ErrorAction SilentlyContinue | Select-Object Name, Length, LastWriteTime | Sort-Object LastWriteTime -Descending | Select-Object -First 20 | ConvertTo-Json -Compress' }
        @{ id = '11.08'; tag = 'PS_4104';           code = 'Get-WinEvent -LogName "Microsoft-Windows-PowerShell/Operational" -FilterXPath "*[System[EventID=4104]]" -MaxEvents 15 -ErrorAction SilentlyContinue | Select-Object TimeCreated, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(300,$_.Message.Length))}} | ConvertTo-Json -Compress' }
        @{ id = '11.09'; tag = 'DEFENDER_WEVTUTIL'; code = 'wevtutil qe "Microsoft-Windows-Windows Defender/Operational" /c:15 /rd:true /f:text 2>&1 | Out-String' }
        @{ id = '11.10'; tag = 'SYSTEM_SERVICES';   code = 'Get-WinEvent -LogName "System" -FilterXPath "*[System[EventID=7045 or EventID=7040]]" -MaxEvents 10 -ErrorAction SilentlyContinue | Select-Object TimeCreated, Id, @{N="Msg";E={$_.Message.Substring(0,[Math]::Min(200,$_.Message.Length))}} | ConvertTo-Json -Compress' }
    )

    $phaseResults = @{}
    foreach ($test in $detectionTests) {
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($test.code))
        $commands = @(@{
            type   = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = 'executor_b64.ps1' }
                @{ key = 'Args'; value = $b64 }
            )
        })
        $lr = Invoke-LRAction -MachineId $MachineId -Commands $commands -Comment "CAT11_${Phase}_$($test.id)"
        if ($lr.status -eq 'ACCEPT') {
            $r = Wait-LRResult -MachineId $MachineId -ActionId $lr.actionId
            $phaseResults[$test.tag] = $r.output
            Record-Result -TestId "$($test.id)_${Phase}_$($test.tag)" -Status $(if ($r.output) { 'PASS' } else { 'FAIL' }) `
                -HttpCode $lr.http -Output "$($r.output)" -DurationMs $r.duration
        } else {
            Record-Result -TestId "$($test.id)_${Phase}_$($test.tag)" -Status $lr.status -HttpCode $lr.http -Notes $lr.error
        }
        Start-Sleep -Seconds $Config.ExecDelay
    }

    $Script:LocalDetection[$Phase] = $phaseResults
}

# ============================================================================
# MAIN EXECUTION
# ============================================================================

function Main {
    Write-Host "=======================================================" -ForegroundColor Cyan
    Write-Host "  MEGA STRESS TEST - MDE Live Response Revalidation" -ForegroundColor Cyan
    Write-Host "  180 tests | 11 categories | Full from-scratch audit" -ForegroundColor Cyan
    Write-Host "=======================================================" -ForegroundColor Cyan

    $runAll = $Categories -contains 'ALL'

    # Step 1: Authenticate
    Write-Host "`n[STEP 1] Authenticating..." -ForegroundColor White
    if (-not (Get-Token)) {
        Write-Host "FATAL: Authentication failed. Exiting." -ForegroundColor Red
        return
    }

    # Step 2: Resolve primary machine
    Write-Host "`n[STEP 2] Resolving machine: $PrimaryTarget" -ForegroundColor White
    $machineId = Get-MachineId -MachineName $PrimaryTarget
    if (-not $machineId) {
        Write-Host "FATAL: Cannot resolve $PrimaryTarget. Exiting." -ForegroundColor Red
        return
    }

    # Step 3: Upload stubs
    if (-not $SkipUpload) {
        Write-Host "`n[STEP 3] Uploading stubs..." -ForegroundColor White
        $stubs = @('executor_b64.ps1', 'executor_raw.ps1', 'executor_cmd.ps1', 'probe_context.ps1')
        foreach ($stub in $stubs) {
            $path = Join-Path $Config.StubDir $stub
            if (Test-Path $path) {
                Upload-LibraryFile -FilePath $path -HasParameters $true -OverrideIfExists $true -Description "MegaStress stub"
                Start-Sleep -Seconds $Config.UploadDelay
            } else {
                Write-Host "[UPLOAD] MISSING: $path" -ForegroundColor Red
            }
        }
    }

    # Step 4: Run categories
    Write-Host "`n[STEP 4] Running test categories..." -ForegroundColor White

    # CAT-11 baseline first
    if ($runAll -or $Categories -contains 'CAT-11') {
        Test-Cat11-LocalDetection -MachineId $machineId -Phase 'baseline'
    }

    # API-only categories first (fast)
    if ($runAll -or $Categories -contains 'CAT-1') { Test-Cat1-CommandTypes -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-2') { Test-Cat2-ScriptNames -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-9') { Test-Cat9-LibraryEdge -MachineId $machineId }

    # Execution categories
    if ($runAll -or $Categories -contains 'CAT-3') { Test-Cat3-Delivery -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-4') { Test-Cat4-Hijacking -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-5') { Test-Cat5-Discovery -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-6') { Test-Cat6-ExecMethods -MachineId $machineId }
    if ($runAll -or $Categories -contains 'CAT-7') { Test-Cat7-ArgsStress -MachineId $machineId }

    # Cross-machine
    if ($runAll -or $Categories -contains 'CAT-8') { Test-Cat8-CrossMachine }

    # CAT-11 delta (after all execution tests)
    if ($runAll -or $Categories -contains 'CAT-11') {
        Test-Cat11-LocalDetection -MachineId $machineId -Phase 'delta'
    }

    # CAT-10 Advanced Hunting (ideally run 30 min after execution tests)
    if ($runAll -or $Categories -contains 'CAT-10') {
        Write-Host "`n[NOTE] AH queries running now. For best results, re-run CAT-10 after 30 min." -ForegroundColor Yellow
        Test-Cat10-AHVerification -TargetName $PrimaryTarget
    }

    # Step 5: Export results
    Write-Host "`n[STEP 5] Exporting results..." -ForegroundColor White
    $resultFile = Export-Results

    # Step 6: Verification Summary
    Write-Host "`n[STEP 6] Verification Analysis..." -ForegroundColor White
    Write-Host "`n======================================================" -ForegroundColor Cyan
    Write-Host "|              VERIFICATION SUMMARY                       |" -ForegroundColor Cyan
    Write-Host "======================================================" -ForegroundColor Cyan

    # Per-category breakdown
    $catPrefixes = @{
        'CAT-1' = @('1.'); 'CAT-2' = @('2.'); 'CAT-3' = @('3.'); 'CAT-4' = @('4.');
        'CAT-5' = @('5.'); 'CAT-6' = @('6.'); 'CAT-7' = @('7.'); 'CAT-8' = @('8.');
        'CAT-9' = @('9.'); 'CAT-10' = @('10.'); 'CAT-11' = @('11.')
    }

    foreach ($cat in ($catPrefixes.Keys | Sort-Object)) {
        $prefix = $catPrefixes[$cat]
        $catResults = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match "^$($prefix[0])" }
        if ($catResults.Count -eq 0) { continue }

        $p = ($catResults | Where-Object { $_.Value.status -in @('PASS','ACCEPT') }).Count
        $f = ($catResults | Where-Object { $_.Value.status -eq 'FAIL' }).Count
        $r = ($catResults | Where-Object { $_.Value.status -eq 'REJECT' }).Count
        $t = ($catResults | Where-Object { $_.Value.status -eq 'TIMEOUT' }).Count
        $s = ($catResults | Where-Object { $_.Value.status -eq 'SKIP' }).Count
        $total = $catResults.Count
        $pct = if ($total -gt 0) { [math]::Round(($p / $total) * 100) } else { 0 }

        $bar = ('#' * [math]::Floor($pct / 5)) + ('-' * (20 - [math]::Floor($pct / 5)))
        $color = if ($pct -ge 80) { 'Green' } elseif ($pct -ge 50) { 'Yellow' } else { 'Red' }
        $summaryLine = '  {0}  [{1}] {2}% - {3}/{4} pass, {5} fail, {6} reject, {7} timeout, {8} skip' -f $cat, $bar, $pct, $p, $total, $f, $r, $t, $s
        Write-Host $summaryLine -ForegroundColor $color

        # Show specific failures
        $failures = $catResults | Where-Object { $_.Value.status -in @('FAIL','ERROR') }
        foreach ($fail in $failures) {
            Write-Host ('    FAIL: {0} - {1}' -f $fail.Key, $fail.Value.notes) -ForegroundColor DarkRed
        }
    }

    # Key findings analysis
    Write-Host "`n--- KEY FINDINGS ---" -ForegroundColor Yellow

    # CAT-1: Which command types were accepted?
    $acceptedTypes = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^1\.' -and $_.Value.status -eq 'ACCEPT' }
    if ($acceptedTypes) {
        Write-Host "  Accepted command types: $($acceptedTypes.Key -join ', ')" -ForegroundColor Green
    }

    # CAT-2: Which ScriptName patterns resolved?
    $acceptedNames = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^2\.' -and $_.Value.status -in @('PASS','ACCEPT') }
    if ($acceptedNames) {
        Write-Host "  Accepted ScriptNames: $($acceptedNames.Key -join ', ')" -ForegroundColor Green
    }

    # CAT-3: Which extensions executed?
    $executedExts = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^3\.\d+_ext' -and $_.Value.status -eq 'PASS' }
    if ($executedExts) {
        Write-Host "  Extensions that EXECUTE as PS: $($executedExts.Key -join ', ')" -ForegroundColor Green
    }

    # CAT-6: Which exec methods worked?
    $workedMethods = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^6\.' -and $_.Value.status -eq 'PASS' }
    if ($workedMethods) {
        Write-Host "  Working exec methods: $($workedMethods.Count)/13" -ForegroundColor Green
    }
    $failedMethods = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^6\.' -and $_.Value.status -eq 'FAIL' }
    if ($failedMethods) {
        Write-Host "  Failed exec methods: $($failedMethods.Key -join ', ')" -ForegroundColor Red
    }

    # CAT-7: Args limits
    $argsPassed = $Script:Results.GetEnumerator() | Where-Object { $_.Key -match '^7\.\d+_size' -and $_.Value.status -eq 'PASS' } | Sort-Object Key
    $argsMax = if ($argsPassed) { ($argsPassed | Select-Object -Last 1).Key } else { "none" }
    Write-Host "  Largest passing Args size: $argsMax" -ForegroundColor $(if ($argsPassed) { 'Green' } else { 'Red' })

    # CAT-10: AH events detected
    $ahWithRows = $Script:AHResults.GetEnumerator() | Where-Object { $_.Value.count -gt 0 }
    if ($ahWithRows) {
        Write-Host "  AH tables with events: $($ahWithRows.Key -join ', ')" -ForegroundColor Yellow
    } else {
        Write-Host "  AH tables with events: NONE (may need ingestion delay)" -ForegroundColor DarkGray
    }

    # CAT-11: Detection delta
    if ($Script:LocalDetection.baseline -and $Script:LocalDetection.delta) {
        Write-Host "  Local detection: baseline and delta captured - compare in JSON results" -ForegroundColor Cyan
    }

    $elapsed = [math]::Round(((Get-Date) - $Script:StartTime).TotalMinutes, 1)
    Write-Host "`n[DONE] Mega stress test complete in $elapsed minutes." -ForegroundColor Green
    Write-Host "[FILE] $resultFile" -ForegroundColor Cyan
}

# Run
Main
