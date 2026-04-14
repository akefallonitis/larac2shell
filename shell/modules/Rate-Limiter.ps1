#Requires -Version 7.0
<#
.SYNOPSIS
    Transparent rate limiting, retry, and backoff for MDE API calls.
    Handles: 429, ActiveRequestAlreadyExists, 401, connection stalls.
    All callers use Invoke-MDERequest — never call Invoke-RestMethod directly (for official mode).
#>

Set-StrictMode -Off

#region --- State ---
$script:LRTimestamps    = [System.Collections.Generic.Queue[datetime]]::new()  # LR command timestamps
$script:LibTimestamps   = [System.Collections.Generic.Queue[datetime]]::new()  # Library upload timestamps (per-minute)
$script:LRWindow        = 60     # seconds
$script:LRLimit         = 10     # max LR commands per window
$script:LibWindow       = 60     # seconds (MS docs: 100/min for official API)
$script:LibLimit        = 100    # max library uploads per minute window
# Hourly library rate limit (MS docs: 1500 library calls/hour)
$script:LibHourTimestamps = [System.Collections.Generic.Queue[datetime]]::new()
$script:LibHourWindow     = 3600    # 1 hour
$script:LibHourLimit      = 1500
$script:MaxRetries      = 5
$script:MaxActiveRequestRetries = 12  # Higher limit for ActiveRequest — our own actions need time to finish (~30s each)
#endregion

#region --- Public: Invoke-MDERequest ---
function Invoke-MDERequest {
    <#
    .SYNOPSIS
        Execute an MDE API REST call with transparent rate-limit, retry, and backoff.
    .PARAMETER Uri
        Full API URI.
    .PARAMETER Method
        HTTP method (GET, POST, DELETE, etc.).
    .PARAMETER Body
        Request body (string or hashtable -- converted to JSON if hashtable).
    .PARAMETER Headers
        Auth headers hashtable.
    .PARAMETER WebSession
        WebRequestSession (for internal API calls).
    .PARAMETER ContentType
        Content-Type header. Default: application/json.
    .PARAMETER IsLRCommand
        Mark this as a Live Response command call (subject to 10/min rate limit).
    .PARAMETER IsLibraryUpload
        Mark this as a library upload call (subject to 50/hr rate limit).
    .PARAMETER OnTokenExpired
        ScriptBlock to call on 401 -- should refresh and return new headers hashtable.
    .PARAMETER Form
        Multipart form body (hashtable) -- used for library file uploads.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Method = 'GET',
        [object]$Body,
        [hashtable]$Headers,
        [System.Net.Http.HttpClient]$HttpClient,
        [Microsoft.PowerShell.Commands.WebRequestSession]$WebSession,
        [string]$ContentType = 'application/json',
        [switch]$IsLRCommand,
        [switch]$IsLibraryUpload,
        [scriptblock]$OnTokenExpired,
        [hashtable]$Form
    )

    # Rate-limit tracking (observability — actual enforcement is via 429 handler below)
    # We don't proactively block because MS can change limits dynamically.
    # The 429 handler reads the real Retry-After header and waits accordingly.
    # Timestamps are kept for stress test metrics and diagnostics.

    $attempt  = 0
    $lastErr  = $null

    # Use the higher ActiveRequest limit as the loop ceiling — individual error
    # handlers break out early at their own limits (MaxRetries for non-ActiveRequest)
    while ($attempt -lt $script:MaxActiveRequestRetries) {
        $attempt++
        try {
            $irm = @{ Uri = $Uri; Method = $Method; UseBasicParsing = $true }

            if ($WebSession) { $irm['WebSession'] = $WebSession }
            if ($Headers)    { $irm['Headers']    = $Headers }

            if ($Form) {
                # Multipart form -- build boundary manually for PS Core compatibility
                $boundary = [System.Guid]::NewGuid().ToString()
                $irm['ContentType'] = "multipart/form-data; boundary=$boundary"
                $irm['Body']        = _Build-MultipartBody -Fields $Form -Boundary $boundary
            } elseif ($Body) {
                $irm['ContentType'] = $ContentType
                $irm['Body']        = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 }
            }

            $result = Invoke-RestMethod @irm

            # Record LR/library timestamp on success
            if ($IsLRCommand)     { $script:LRTimestamps.Enqueue([datetime]::UtcNow) }
            if ($IsLibraryUpload) {
                $script:LibTimestamps.Enqueue([datetime]::UtcNow)
                $script:LibHourTimestamps.Enqueue([datetime]::UtcNow)
            }

            return $result

        } catch {
            $lastErr  = $_
            $httpCode = 0
            try { $httpCode = [int]$_.Exception.Response.StatusCode } catch {}
            $errBody  = ''

            try {
                $stream = $_.Exception.Response.GetResponseStream()
                if ($stream) {
                    $reader = [System.IO.StreamReader]::new($stream)
                    $errBody = $reader.ReadToEnd()
                }
            } catch {}

            # Also check ErrorDetails (PS 7 populates this)
            if (-not $errBody -and $null -ne $_.ErrorDetails) { $errBody = "$($_.ErrorDetails.Message)" }

            Write-Verbose "[Rate-Limiter] Attempt $attempt failed -- HTTP $httpCode -- $errBody"

            # 401 -- token expired
            if ($httpCode -eq 401) {
                if ($OnTokenExpired) {
                    Write-Verbose "[Rate-Limiter] 401 -- refreshing token..."
                    $newHeaders = & $OnTokenExpired
                    if ($newHeaders) { $Headers = $newHeaders; $irm['Headers'] = $Headers }
                    Start-Sleep -Seconds 2
                    continue
                }
                throw
            }

            # 429 -- rate limited
            if ($httpCode -eq 429 -or $errBody -match '429|TooManyRequests') {
                $retryAfter = 35
                try {
                    $ra = [int]$_.Exception.Response.Headers['Retry-After']
                    if ($ra -gt 0) { $retryAfter = $ra }
                } catch {}
                Write-Host "[RateLimit] API rate limit reached — automatically retrying in ${retryAfter}s (attempt $attempt/$script:MaxRetries)..." -ForegroundColor Yellow
                Start-Sleep -Seconds $retryAfter
                continue
            }

            # ActiveRequestAlreadyExists -- cancel external actions or wait for our own, with extended retry limit
            if ($errBody -match 'ActiveRequestAlreadyExists') {
                # ActiveRequest gets a higher retry limit — actions take 20-60s to complete
                if ($attempt -ge $script:MaxActiveRequestRetries) {
                    # Exhausted extended retries — break out to the final error
                    break
                }
                # Backoff: 10s, 15s, 15s, 15s... (capped at 15s — action polling, not exponential)
                $backoffSec = if ($attempt -le 1) { 10 } else { 15 }
                if ($Headers -and (Get-Command Get-OfficialBaseUrl -ErrorAction SilentlyContinue) -and (Test-OfficialConnected -ErrorAction SilentlyContinue)) {
                    Write-Host "[Conflict] Another command is running on this machine — checking ownership (attempt $attempt/$script:MaxActiveRequestRetries)..." -ForegroundColor Yellow
                    _Cancel-ActiveRequests -Headers $Headers -ErrBody $errBody -TargetUri $Uri
                } else {
                    Write-Host "[Conflict] Another command is running on this machine — waiting for it to finish (attempt $attempt/$script:MaxActiveRequestRetries)..." -ForegroundColor Yellow
                }
                Write-Host "[Retry] Waiting ${backoffSec}s before next attempt..." -ForegroundColor Yellow
                Start-Sleep -Seconds $backoffSec
                continue
            }

            # 503 / 502 / connection errors -- transient, backoff
            if ($httpCode -in @(502, 503, 504) -or $_.Exception.Message -match 'timeout|connection') {
                $backoff = [math]::Min([math]::Pow(2, $attempt) * 3, 60)
                Write-Host "[Network] Transient error ($httpCode) — retrying in ${backoff}s (attempt $attempt/$script:MaxRetries)..." -ForegroundColor Yellow
                Start-Sleep -Seconds $backoff
                continue
            }

            # Non-ActiveRequest errors: enforce standard MaxRetries limit
            if ($attempt -ge $script:MaxRetries -and $errBody -notmatch 'ActiveRequestAlreadyExists') {
                break
            }

            # Non-retryable — provide actionable guidance based on API response
            $apiDetail = ''
            if ($errBody -match '"message"\s*:\s*"([^"]+)"') { $apiDetail = $Matches[1] }

            $guidance = switch ($httpCode) {
                400 { "Bad request. Check command syntax and arguments." }
                401 { "Authentication expired or invalid. Type 'connect' to re-authenticate." }
                403 {
                    if ($apiDetail -match 'DisallowedOperation|automation level|Remediation Level') {
                        "Device group requires Live Response remediation level. Set it in Defender portal > Settings > Endpoints > Device groups."
                    } else {
                        "Insufficient permissions. Verify API scopes (Machine.LiveResponse, Library.Manage)."
                    }
                }
                404 { "Resource not found. Run 'machines refresh' if targeting a machine." }
                409 { "Conflict — resource already exists. Use -OverrideIfExists for library uploads." }
                413 { "Payload too large. Reduce command size or use 'library upload' + 'run <script>'." }
                default { $null }
            }
            if ($guidance) {
                $detail = if ($apiDetail) { " [$apiDetail]" } else { '' }
                throw "$($lastErr.Exception.Message) — $guidance$detail"
            }
            throw
        }
    }

    # Provide specific guidance based on what caused the retries
    $retryLimit = if ($lastErr.Exception.Message -match 'ActiveRequest') { $script:MaxActiveRequestRetries } else { $script:MaxRetries }
    $retryMsg = "Max retries ($retryLimit) exceeded."
    if ($lastErr.Exception.Message -match 'ActiveRequest|400') {
        $retryMsg += " Another action on this machine wouldn't clear. Try: 'actions' to check pending actions, then 'actions cancel <id>' to cancel manually."
    } else {
        $retryMsg += " Last error: $($lastErr.Exception.Message)"
    }
    throw $retryMsg
}
#endregion

#region --- Private: Rate limit window enforcement ---
function _Wait-RateLimit {
    param(
        [System.Collections.Generic.Queue[datetime]]$Queue,
        [int]$Limit,
        [int]$Window,
        [string]$Label
    )

    $now = [datetime]::UtcNow
    $cutoff = $now.AddSeconds(-$Window)

    # Evict expired entries
    while ($Queue.Count -gt 0 -and $Queue.Peek() -lt $cutoff) { $Queue.Dequeue() | Out-Null }

    if ($Queue.Count -ge $Limit) {
        $oldest  = $Queue.Peek()
        $waitSec = [math]::Ceiling(($oldest.AddSeconds($Window) - $now).TotalSeconds) + 1
        if ($waitSec -gt 0) {
            Write-Host "[RateLimit] Approaching limit, waiting ${waitSec}s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $waitSec
        }
        # Re-evict after sleep
        $now    = [datetime]::UtcNow
        $cutoff = $now.AddSeconds(-$Window)
        while ($Queue.Count -gt 0 -and $Queue.Peek() -lt $cutoff) { $Queue.Dequeue() | Out-Null }
    }
}
#endregion

#region --- Private: Cancel active requests ---
function _Cancel-ActiveRequests {
    param(
        [hashtable]$Headers,
        [string]$ErrBody,
        [string]$TargetUri = ''
    )

    $baseUrl = $null
    try { $baseUrl = Get-OfficialBaseUrl } catch { return }

    # Try to extract action ID from error body
    # Format: "active action id: <uuid>" or "id": "<uuid>"
    if ($ErrBody -match 'action id:\s*([0-9a-f-]{36})' -or $ErrBody -match '"id"\s*:\s*"([0-9a-f-]{36})"') {
        $actionId = $Matches[1]
        try {
            # Check if this is OUR action (comment = "LaraC2 Shell") — if so, don't cancel it, let it finish
            $actionDetail = Invoke-RestMethod -Uri "$baseUrl/machineactions/$actionId" -Headers $Headers
            if ($actionDetail.requestorComment -match 'LaraC2 Shell|LaraC2') {
                Write-Verbose "[Rate-Limiter] Conflicting action $actionId is ours — waiting for it to complete"
                return  # don't cancel our own action, just let the backoff wait
            }
            # Not ours — cancel it
            Invoke-RestMethod -Uri "$baseUrl/machineactions/$actionId/cancel" -Method POST -Headers $Headers `
                -Body '{"Comment":"cancelled by LaraC2 shell -- ActiveRequestAlreadyExists"}' `
                -ContentType 'application/json' | Out-Null
            Write-Verbose "[Rate-Limiter] Cancelled external action $actionId"
        } catch {
            Write-Verbose "[Rate-Limiter] Cancel check failed: $_"
        }
        return
    }

    # Fallback: extract machine ID from the target URI or shell state
    $machineId = $null
    if ($TargetUri -match '/machines/([0-9a-fA-F]+)/') { $machineId = $Matches[1] }
    if (-not $machineId) { try { $machineId = Get-CurrentMachineId } catch {} }
    if (-not $machineId -or -not $Headers) { return }

    try {
        $filter = "machineId eq '$machineId' and (status eq 'InProgress' or status eq 'Pending')"
        $acts   = Invoke-RestMethod -Uri "$baseUrl/machineactions?`$filter=$filter" -Headers $Headers
        foreach ($act in $acts.value) {
            try {
                Invoke-RestMethod -Uri "$baseUrl/machineactions/$($act.id)/cancel" `
                    -Method POST -Headers $Headers `
                    -Body '{"Comment":"cancelled by LaraC2 Shell -- ActiveRequestAlreadyExists"}' `
                    -ContentType 'application/json' | Out-Null
                Write-Verbose "[Rate-Limiter] Cancelled $($act.id)"
            } catch {}
        }
    } catch {
        Write-Verbose "[Rate-Limiter] Cancel fallback query failed: $_"
    }
}
#endregion

#region --- Private: Multipart form builder ---
function _Build-MultipartBody {
    param([hashtable]$Fields, [string]$Boundary)

    $sb = [System.Text.StringBuilder]::new()
    $CRLF = "`r`n"

    foreach ($key in $Fields.Keys) {
        $val = $Fields[$key]
        $null = $sb.Append("--$Boundary$CRLF")

        if ($val -is [System.IO.FileInfo] -or ($val -is [hashtable] -and $val.ContainsKey('_file'))) {
            # File field
            $fi = if ($val -is [System.IO.FileInfo]) { $val } else { [System.IO.FileInfo]$val['_file'] }
            $null = $sb.Append("Content-Disposition: form-data; name=`"$key`"; filename=`"$($fi.Name)`"$CRLF")
            $null = $sb.Append("Content-Type: application/octet-stream$CRLF$CRLF")
            $null = $sb.Append([System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($fi.FullName)))
        } else {
            $null = $sb.Append("Content-Disposition: form-data; name=`"$key`"$CRLF$CRLF")
            $null = $sb.Append("$val")
        }
        $null = $sb.Append($CRLF)
    }
    $null = $sb.Append("--$Boundary--$CRLF")
    return $sb.ToString()
}
#endregion
