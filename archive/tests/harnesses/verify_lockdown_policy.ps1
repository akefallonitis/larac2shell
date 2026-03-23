# ====================================================================
#     TEST: What happens when __PSLockdownPolicy IS set?
#     Sets CLM env var, spawns child PS, tests Add-Type, cleans up
# ====================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$MachineId = "e0d53a7597eb5d4ef6193a76076064e3c45c409e"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  LOCKDOWN POLICY TEST: CLM enforcement via __PSLockdownPolicy" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# Auth
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "Token OK" -ForegroundColor Green
$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# Check machine + cancel active sessions
Write-Host "`n[MACHINE] Checking blackhat..." -ForegroundColor Yellow
try {
    $machine = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId" -Headers $authH -Method GET
    Write-Host "  $($machine.computerDnsName) - $($machine.healthStatus) - $($machine.osPlatform)" -ForegroundColor Green
} catch {
    Write-Host "  Machine check failed: $_" -ForegroundColor Red
}

# Cancel any active sessions
Write-Host "[CLEANUP] Checking for active sessions..." -ForegroundColor Yellow
try {
    $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$MachineId' and status eq 'Pending' and type eq 'LiveResponse'" -Headers $authH -Method GET
    foreach ($a in $actions.value) {
        Write-Host "  Cancelling $($a.id)..." -ForegroundColor Gray
        $cancelBody = @{ Comment = "cleanup" } | ConvertTo-Json
        Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Headers $jsonH -Method POST -Body $cancelBody -ErrorAction SilentlyContinue | Out-Null
    }
} catch {}
Start-Sleep -Seconds 5

# Upload helper
function Upload-Script {
    param([string]$Token, [string]$Content, [string]$FileName)
    $tempFile = [System.IO.Path]::GetTempFileName()
    Set-Content -Path $tempFile -Value $Content -Encoding UTF8
    $uploaded = $false
    try {
        $boundary = [System.Guid]::NewGuid().ToString()
        $LF = "`r`n"
        $fileBytes = [System.IO.File]::ReadAllBytes($tempFile)
        $fileEnc = [System.Text.Encoding]::GetEncoding('ISO-8859-1').GetString($fileBytes)
        $bodyLines = @("--$boundary",'Content-Disposition: form-data; name="HasParameters"',"",'false',"--$boundary",'Content-Disposition: form-data; name="OverrideIfExists"',"",'true',"--$boundary","Content-Disposition: form-data; name=`"file`"; filename=`"$FileName`"","Content-Type: application/octet-stream","",$fileEnc,"--$boundary--")
        $body = $bodyLines -join $LF
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Method Post -Headers @{ Authorization = "Bearer $Token" } -ContentType "multipart/form-data; boundary=$boundary" -Body $body -UseBasicParsing -ErrorAction Stop
        if ($resp.Content -match '"sha256"') { $uploaded = $true }
    } catch {}
    if (-not $uploaded) {
        $curlArgs = @('-sS','-w',"`n%{http_code}",'-X','POST','-H',"Authorization: Bearer $Token",'-F','HasParameters=false','-F','OverrideIfExists=true','-F',"file=@$tempFile;filename=$FileName",'https://api.securitycenter.microsoft.com/api/libraryfiles')
        $curlOut = & curl.exe @curlArgs 2>&1
        if (($curlOut -join "`n") -match '"sha256"') { $uploaded = $true }
    }
    Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
    return $uploaded
}

function Run-Script {
    param([string]$Token, [string]$MId, [string]$FileName, [hashtable]$Headers)
    $cmdObj = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = $FileName }) }); Comment = "lockdown test" }
    $body = $cmdObj | ConvertTo-Json -Depth 5
    $actionId = $null
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MId/runliveresponse" -Headers $Headers -Method POST -Body $body
        $actionId = $resp.id
        Write-Host "  Action: $actionId" -ForegroundColor Gray
    } catch {
        Write-Host "  Exec failed: $_" -ForegroundColor Red
        if ($_.Exception.Response) {
            try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); Write-Host "  Body: $($sr.ReadToEnd())" -ForegroundColor Red } catch {}
        }
        return $null
    }
    # Wait
    for ($i = 1; $i -le 40; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers @{ "Authorization" = "Bearer $Token" } -Method GET
            if ($status.status -eq "Succeeded") { Write-Host "  Succeeded" -ForegroundColor Green; break }
            elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") { Write-Host "  $($status.status)" -ForegroundColor Red; return $null }
        } catch {}
        $elapsed = $i * 3
        if (($i % 8) -eq 0) { Write-Host "  Waiting... ${elapsed}s" -ForegroundColor Gray }
    }
    # Get result
    try {
        $dlUrl = "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)"
        $dlResp = Invoke-RestMethod -Uri $dlUrl -Headers @{ "Authorization" = "Bearer $Token" } -Method GET
        if ($dlResp.value) {
            $content = Invoke-WebRequest -Uri $dlResp.value -UseBasicParsing
            $text = [System.Text.Encoding]::UTF8.GetString($content.Content)
            try { $json = $text | ConvertFrom-Json; return $json.script_output } catch { return $text }
        }
    } catch {}
    return "NO_RESULT"
}

# ====================================================================
# THE TEST SCRIPT - runs on target, tests 5 scenarios in one execution
# ====================================================================
$testScript = @'
$ErrorActionPreference = 'Continue'
Write-Output "============================================================"
Write-Output "  __PSLockdownPolicy COMPREHENSIVE TEST"
Write-Output "============================================================"
Write-Output "Host: $env:COMPUTERNAME"
Write-Output "Time: $(Get-Date)"
Write-Output "User: $(whoami)"
Write-Output "PID: $PID"
Write-Output ""

# ── PHASE 1: Current state (should be FullLanguage, no lockdown) ──
Write-Output "=== PHASE 1: CURRENT STATE (before any changes) ==="
Write-Output "  LanguageMode: $($ExecutionContext.SessionState.LanguageMode)"
$lp = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy')
if ($lp) { Write-Output "  __PSLockdownPolicy (process): $lp" } else { Write-Output "  __PSLockdownPolicy (process): NOT_SET" }
$lpMachine = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy', 'Machine')
if ($lpMachine) { Write-Output "  __PSLockdownPolicy (machine): $lpMachine" } else { Write-Output "  __PSLockdownPolicy (machine): NOT_SET" }
Write-Output ""

# Quick Add-Type test in current context
Write-Output "  [Add-Type in current context]"
try {
    Add-Type -TypeDefinition "using System; public class Phase1Test { public static string Go() { return `"OK`"; } }" -Language CSharp
    Write-Output "  Result: $([Phase1Test]::Go())"
    Write-Output "  Phase1_AddType: SUCCESS"
} catch {
    Write-Output "  Error: $_"
    Write-Output "  Phase1_AddType: FAILED"
}
Write-Output ""

# ── PHASE 2: Set __PSLockdownPolicy=4 in PROCESS env only ──
Write-Output "=== PHASE 2: SET __PSLockdownPolicy=4 (process env only) ==="
[Environment]::SetEnvironmentVariable('__PSLockdownPolicy', '4', 'Process')
Write-Output "  Set in process env"
Write-Output "  __PSLockdownPolicy: $([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "  LanguageMode (current session): $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "  NOTE: Language mode doesnt change mid-session, only on PS startup"
Write-Output ""

# ── PHASE 3: Set as MACHINE env var, spawn child PowerShell ──
Write-Output "=== PHASE 3: SET __PSLockdownPolicy=4 (MACHINE level) + child PS ==="
[Environment]::SetEnvironmentVariable('__PSLockdownPolicy', '4', 'Machine')
Write-Output "  Set as Machine-level env var"
Write-Output ""

# Spawn child PowerShell that inherits the env var
Write-Output "  [Child PowerShell WITH __PSLockdownPolicy=4]"
$childScript = @"
`$out = @()
`$out += "    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)"
`$lp = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy')
`$out += "    __PSLockdownPolicy: `$lp"
try {
    Add-Type -TypeDefinition "using System; public class ChildTest { public static string Go() { return ```"OK```"; } }" -Language CSharp
    `$out += "    Child_AddType: SUCCESS"
} catch {
    `$out += "    Child_AddType_Error: `$_"
    `$out += "    Child_AddType: FAILED"
}
try {
    Add-Type -TypeDefinition "using System; using System.Runtime.InteropServices; public class ChildNative { [DllImport(```"kernel32.dll```")] public static extern uint GetCurrentProcessId(); }" -Language CSharp
    `$pid2 = [ChildNative]::GetCurrentProcessId()
    `$out += "    Child_PInvoke: SUCCESS (PID: `$pid2)"
} catch {
    `$out += "    Child_PInvoke: FAILED"
}
`$out -join "`n"
"@
$childResult = powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command $childScript 2>&1
Write-Output ($childResult | Out-String)

# ── PHASE 4: Env sanitize (remove __PSLockdownPolicy) + spawn child ──
Write-Output "=== PHASE 4: SANITIZE ENV + child PS (the bypass test) ==="
Write-Output "  Machine env still has __PSLockdownPolicy=4"
Write-Output "  But child will REMOVE it from its own process env before checking"
Write-Output ""

$childScript2 = @"
# Remove __PSLockdownPolicy from process env (the sanitization bypass)
Remove-Item env:\__PSLockdownPolicy -Force -ErrorAction SilentlyContinue
`$out = @()
`$out += "    After env removal:"
`$out += "    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)"
`$lp = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy')
if (`$lp) { `$out += "    __PSLockdownPolicy: `$lp" } else { `$out += "    __PSLockdownPolicy: REMOVED" }
`$out += "    NOTE: Language mode was set at PS startup, removing env var mid-session doesnt change it"
try {
    Add-Type -TypeDefinition "using System; public class SanitizeTest { public static string Go() { return ```"OK```"; } }" -Language CSharp
    `$out += "    Sanitize_AddType: SUCCESS"
} catch {
    `$out += "    Sanitize_AddType_Error: `$_"
    `$out += "    Sanitize_AddType: FAILED"
}
`$out -join "`n"
"@
$childResult2 = powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command $childScript2 2>&1
Write-Output ($childResult2 | Out-String)

# ── PHASE 5: Transcript wrap inside CLM child ──
Write-Output "=== PHASE 5: TRANSCRIPT inside CLM child (does transcript bypass CLM?) ==="
$childScript3 = @"
`$out = @()
`$out += "    Before transcript:"
`$out += "    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)"
`$tPath = "`$env:TEMP\clm_transcript_test.txt"
Start-Transcript -Path `$tPath -Force 2>&1 | Out-Null
`$out += "    After Start-Transcript:"
`$out += "    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)"
try {
    Add-Type -TypeDefinition "using System; public class TranscriptCLMTest { public static string Go() { return ```"OK```"; } }" -Language CSharp
    `$out += "    TranscriptCLM_AddType: SUCCESS"
} catch {
    `$out += "    TranscriptCLM_AddType_Error: `$_"
    `$out += "    TranscriptCLM_AddType: FAILED"
}
Stop-Transcript 2>&1 | Out-Null
Remove-Item `$tPath -Force -ErrorAction SilentlyContinue
`$out -join "`n"
"@
$childResult3 = powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command $childScript3 2>&1
Write-Output ($childResult3 | Out-String)

# ── CLEANUP: Remove __PSLockdownPolicy from Machine env ──
Write-Output "=== CLEANUP ==="
[Environment]::SetEnvironmentVariable('__PSLockdownPolicy', $null, 'Machine')
[Environment]::SetEnvironmentVariable('__PSLockdownPolicy', $null, 'Process')
$verify = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy', 'Machine')
if ($verify) { Write-Output "  WARNING: cleanup failed, still set: $verify" } else { Write-Output "  Machine env var removed" }
Write-Output ""

# ── PHASE 6: Spawn clean child AFTER cleanup (should be back to FullLanguage) ──
Write-Output "=== PHASE 6: CLEAN CHILD (after removing lockdown) ==="
$childScript4 = @"
`$out = @()
`$out += "    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)"
`$lp = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy')
if (`$lp) { `$out += "    __PSLockdownPolicy: `$lp" } else { `$out += "    __PSLockdownPolicy: NOT_SET" }
try {
    Add-Type -TypeDefinition "using System; public class CleanTest { public static string Go() { return ```"OK```"; } }" -Language CSharp
    `$out += "    Clean_AddType: SUCCESS"
} catch {
    `$out += "    Clean_AddType: FAILED"
}
`$out -join "`n"
"@
$childResult4 = powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command $childScript4 2>&1
Write-Output ($childResult4 | Out-String)

Write-Output "============================================================"
Write-Output "  INTERPRETATION:"
Write-Output "  Phase 1: Baseline (FullLanguage, no lockdown)"
Write-Output "  Phase 3: If child = ConstrainedLanguage -> CLM enforced by env var"
Write-Output "  Phase 4: If sanitize still ConstrainedLanguage -> mid-session removal doesnt help"
Write-Output "  Phase 5: If transcript changes LanguageMode -> TRANSCRIPT IS the bypass!"
Write-Output "  Phase 6: Clean state restored"
Write-Output "============================================================"
'@

# Upload and run
$scriptFile = "verify_lockdown_test.ps1"
Write-Host "`n[UPLOAD] Uploading lockdown test..." -ForegroundColor Yellow
$uploaded = Upload-Script -Token $token -Content $testScript -FileName $scriptFile
if ($uploaded) { Write-Host "  Uploaded" -ForegroundColor Green }
else { Write-Host "  FAILED" -ForegroundColor Red; exit 1 }

Write-Host "`n[EXECUTE] Running on blackhat..." -ForegroundColor Yellow
$output = Run-Script -Token $token -MId $MachineId -FileName $scriptFile -Headers $jsonH

Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  FULL OUTPUT" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
Write-Host $output -ForegroundColor White

# Cleanup library
try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$scriptFile" -Headers $authH -Method DELETE -ErrorAction SilentlyContinue | Out-Null } catch {}

# Parse key results
Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  KEY FINDINGS" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

$phases = @(
    @{ Label = "Phase 1 (baseline)";    Pattern = "Phase1_AddType:\s+(\S+)" },
    @{ Label = "Phase 3 (CLM child)";   Pattern = "Child_AddType:\s+(\S+)" },
    @{ Label = "Phase 4 (sanitized)";   Pattern = "Sanitize_AddType:\s+(\S+)" },
    @{ Label = "Phase 5 (transcript)";  Pattern = "TranscriptCLM_AddType:\s+(\S+)" },
    @{ Label = "Phase 6 (clean)";       Pattern = "Clean_AddType:\s+(\S+)" }
)

foreach ($p in $phases) {
    $result = "?"
    if ($output -match $p.Pattern) { $result = $Matches[1] }
    $color = if ($result -eq "SUCCESS") { "Green" } elseif ($result -eq "FAILED") { "Red" } else { "Yellow" }
    Write-Host "  $($p.Label): $result" -ForegroundColor $color
}
Write-Host "================================================================" -ForegroundColor Cyan
