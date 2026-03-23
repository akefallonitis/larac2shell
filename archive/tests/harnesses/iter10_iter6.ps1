########################################################################
# ITER10-ITER6: Defender-Side Deep Correlation + Trial & Error Expansion
#
# Goals:
#  1. Fix 19 iter5 failures (ws4 session cleanup, KQL syntax fixes)
#  2. DEEP transcript analysis — read content, extract command history
#  3. AH <-> VM event log correlation — what does each side see?
#  4. Raw response/request payload analysis
#  5. Forbidden char PROOF — hex dumps of actual execution results
#  6. Expand based on trial-and-error: new tests from iter5 findings
#  7. Test on BOTH ws4 (Win11) and ws2 (Win10) for cross-OS comparison
#
# Based on iter5 findings:
#  - Alerts ARE generated but non-blocking (CRITICAL revision)
#  - ASR rules completely bypassed (ZERO events)
#  - Two SenseIR wrapper formats (AllSigned vs Bypass)
#  - Detection inconsistent across machines
########################################################################

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$tenant = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'

$escapedSecret = [uri]::EscapeDataString($secret)
$tokenBody = "grant_type=client_credentials&client_id=$appId&client_secret=$escapedSecret&scope=https://securitycenter.onmicrosoft.com/windowsatpservice/.default"
$tokenResp = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$tenant/oauth2/v2.0/token" -Body $tokenBody -ContentType 'application/x-www-form-urlencoded'
$token = $tokenResp.access_token
$headers = @{ 'Authorization' = "Bearer $token"; 'Content-Type' = 'application/json' }
Write-Output "AUTH: OK"

# Machine IDs
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'

$results = @{}
$startTime = Get-Date

function Log-Result($key, $status, $output) {
    $results[$key] = @{
        Status = $status
        Output = $output
        Timestamp = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    Write-Output "  [$status] $key"
}

function Submit-LR($machineId, $scriptName, $args_val, $comment) {
    $cmd = @{
        type = 'RunScript'
        params = @(
            @{ key = 'ScriptName'; value = $scriptName }
        )
    }
    if ($args_val) {
        $cmd.params += @{ key = 'Args'; value = $args_val }
    }
    $body = @{
        Commands = @($cmd)
        Comment = if ($comment) { $comment } else { "iter6_test" }
    }
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5)
        return $resp
    } catch {
        return @{ error = $_.Exception.Message }
    }
}

function Wait-LR($actionId, $maxWait) {
    if (-not $maxWait) { $maxWait = 120 }
    $elapsed = 0
    while ($elapsed -lt $maxWait) {
        Start-Sleep -Seconds 10
        $elapsed += 10
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $headers -Method GET
            if ($status.status -eq 'Succeeded') { return 'Succeeded' }
            if ($status.status -eq 'Failed') { return "Failed: $($status.errorHResult)" }
            if ($status.status -eq 'Cancelled') { return 'Cancelled' }
        } catch { }
    }
    return 'TIMEOUT'
}

function Get-LROutput($actionId, $cmdIdx) {
    if ($null -eq $cmdIdx) { $cmdIdx = 0 }
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=$cmdIdx)" -Headers $headers -Method GET
        if ($dl.value) {
            $raw = Invoke-RestMethod -Uri $dl.value -Method GET
            if ($raw.script_output) { return $raw.script_output }
            if ($raw.value) { return $raw.value }
            $props = $raw | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
            $out = ""; foreach ($p in $props) { $out += "${p}: $($raw.$p)`n" }
            return $out
        }
    } catch { return "DL_ERROR: $($_.Exception.Message)" }
    return "NO_OUTPUT"
}

function Run-AHQuery($key, $query) {
    Write-Output "  $key..."
    try {
        $body = @{ Query = $query }
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5)
        $rows = @()
        foreach ($r in $resp.Results) {
            $props = $r | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
            $vals = ($props | ForEach-Object { "$_=$($r.$_)" }) -join ' '
            $rows += $vals
        }
        $out = "Rows=$($resp.Results.Count)`n" + ($rows -join "`n")
        Log-Result $key "SUCCESS" $out
        return $resp.Results
    } catch {
        Log-Result $key "FAILED" $_.Exception.Message
        return @()
    }
}

########################################################################
# SECTION 1: Check for active sessions first (prevents 400 errors)
########################################################################
Write-Output ""
Write-Output "=== S1: SESSION CLEANUP CHECK ==="

foreach ($machPair in @(@($ws4, 'ws4'), @($ws2, 'ws2'))) {
    $machId = $machPair[0]
    $machLabel = $machPair[1]
    try {
        $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions?`$filter=machineId eq '$machId' and type eq 'LiveResponse' and status eq 'InProgress'&`$top=5" -Headers $headers -Method GET
        $activeCount = $actions.value.Count
        Log-Result "S1_ACTIVE_$machLabel" "INFO" "ActiveSessions=$activeCount"
        if ($activeCount -gt 0) {
            foreach ($a in $actions.value) {
                Write-Output "    Active: $($a.id) created=$($a.creationDateTimeUtc)"
                try {
                    $cancelResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($a.id)/cancel" -Headers $headers -Method POST -Body '{"Comment":"iter6 cleanup"}' -ContentType 'application/json'
                    Write-Output "    Cancelled: $($a.id)"
                } catch {
                    Write-Output "    Cancel failed: $($_.Exception.Message)"
                }
            }
            Start-Sleep -Seconds 15
        }
    } catch {
        Log-Result "S1_ACTIVE_$machLabel" "ERROR" $_.Exception.Message
    }
}

########################################################################
# SECTION 2: TRANSCRIPT DEEP ANALYSIS (ws4 + ws2)
# Read actual transcript files, extract command history, find sensitive data
########################################################################
Write-Output ""
Write-Output "=== S2: TRANSCRIPT DEEP ANALYSIS ==="

$transcriptB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
$ErrorActionPreference = 'Continue'
Write-Output "=== TRANSCRIPT_DEEP ==="

# 1. Enumerate ALL transcript files with full details
$psOutDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"

Write-Output "PSScriptOutputs:"
$psFiles = Get-ChildItem $psOutDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
Write-Output "  Total files: $($psFiles.Count)"
foreach ($f in $psFiles | Select-Object -First 20) {
    Write-Output "  $($f.Name) size=$($f.Length) modified=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
}

Write-Output ""
Write-Output "Downloads:"
$dlFiles = Get-ChildItem $dlDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
Write-Output "  Total files: $($dlFiles.Count)"
foreach ($f in $dlFiles | Select-Object -First 20) {
    Write-Output "  $($f.Name) size=$($f.Length) modified=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
}

# 2. Read CONTENT of last 5 transcripts (first 40 lines each)
Write-Output ""
Write-Output "=== TRANSCRIPT_CONTENT ==="
$transcripts = $psFiles | Where-Object { $_.Name -like "*Transcript*" } | Select-Object -First 5
foreach ($t in $transcripts) {
    Write-Output "--- $($t.Name) ($($t.Length)B) ---"
    $content = Get-Content $t.FullName -TotalCount 40 -ErrorAction SilentlyContinue
    foreach ($line in $content) {
        # Truncate long lines
        if ($line.Length -gt 200) { $line = $line.Substring(0, 200) + "..." }
        Write-Output "  $line"
    }
    Write-Output ""
}

# 3. Extract B64 payloads from transcripts (potential sensitive data leakage)
Write-Output "=== TRANSCRIPT_B64_PAYLOADS ==="
foreach ($t in ($psFiles | Where-Object { $_.Name -like "*Transcript*" } | Select-Object -First 10)) {
    $allContent = Get-Content $t.FullName -Raw -ErrorAction SilentlyContinue
    # Find B64 strings > 20 chars
    $b64matches = [regex]::Matches($allContent, '[A-Za-z0-9+/]{20,}={0,2}')
    if ($b64matches.Count -gt 0) {
        Write-Output "  $($t.Name): $($b64matches.Count) B64 strings found"
        foreach ($m in $b64matches | Select-Object -First 3) {
            $b64str = $m.Value
            $b64len = $b64str.Length
            $preview = if ($b64len -gt 60) { $b64str.Substring(0, 60) + "..." } else { $b64str }
            Write-Output "    len=$b64len preview=$preview"
            # Try to decode first 100 chars
            try {
                $decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64str.Substring(0, [Math]::Min($b64len, 100))))
                $decoded = $decoded -replace "`r`n", " " -replace "`n", " "
                if ($decoded.Length -gt 80) { $decoded = $decoded.Substring(0, 80) + "..." }
                Write-Output "    decoded=$decoded"
            } catch { }
        }
    }
}

# 4. Check for canary persistence
Write-Output ""
Write-Output "=== CANARY_CHECK ==="
$canaries = Get-ChildItem "$psOutDir\canary*" -ErrorAction SilentlyContinue
$canaries += Get-ChildItem "$dlDir\canary*" -ErrorAction SilentlyContinue
foreach ($c in $canaries) {
    $content = Get-Content $c.FullName -Raw -ErrorAction SilentlyContinue
    Write-Output "  $($c.Name) in=$($c.Directory.Name) size=$($c.Length) content=$content"
}

# 5. Check if OUR iter6 transcript was created and read it
Write-Output ""
Write-Output "=== OWN_TRANSCRIPT ==="
$ownTranscript = Get-ChildItem $psOutDir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) } | Select-Object -First 1
if ($ownTranscript) {
    Write-Output "  Current transcript: $($ownTranscript.Name)"
    $ownContent = Get-Content $ownTranscript.FullName -TotalCount 10 -ErrorAction SilentlyContinue
    foreach ($line in $ownContent) { Write-Output "  $line" }
}

Write-Output "=== TRANSCRIPT_DEEP_DONE ==="
'@))

# Run transcript analysis on ws2 first (more likely to succeed, Win10)
Write-Output "  Submitting transcript analysis to ws2..."
$s2_resp = Submit-LR $ws2 'st3_b64exec.ps1' $transcriptB64 "iter6_transcript_deep"
if ($s2_resp.id) {
    $s2_status = Wait-LR $s2_resp.id 120
    if ($s2_status -eq 'Succeeded') {
        $s2_output = Get-LROutput $s2_resp.id 0
        Log-Result "S2_WS2_TRANSCRIPT" "SUCCESS" $s2_output
    } else {
        Log-Result "S2_WS2_TRANSCRIPT" "FAILED" $s2_status
    }
} else {
    Log-Result "S2_WS2_TRANSCRIPT" "SUBMIT_FAIL" ($s2_resp.error)
}
Start-Sleep -Seconds 5

# Then ws4
Write-Output "  Submitting transcript analysis to ws4..."
$s2b_resp = Submit-LR $ws4 'st3_b64exec.ps1' $transcriptB64 "iter6_transcript_deep"
if ($s2b_resp.id) {
    $s2b_status = Wait-LR $s2b_resp.id 120
    if ($s2b_status -eq 'Succeeded') {
        $s2b_output = Get-LROutput $s2b_resp.id 0
        Log-Result "S2_WS4_TRANSCRIPT" "SUCCESS" $s2b_output
    } else {
        Log-Result "S2_WS4_TRANSCRIPT" "FAILED" $s2b_status
    }
} else {
    Log-Result "S2_WS4_TRANSCRIPT" "SUBMIT_FAIL" ($s2b_resp.error)
}

########################################################################
# SECTION 3: AH <-> VM EVENT LOG CORRELATION
# Run AH query, then on-VM event log query, compare side by side
########################################################################
Write-Output ""
Write-Output "=== S3: AH <-> EVENT LOG CORRELATION ==="

# 3A: AH — Get last 1h process events for ws2
Run-AHQuery "S3_AH_PROC_WS2" @"
DeviceProcessEvents
| where DeviceName == 'ws2.ballpit.int' and Timestamp > ago(1h)
| summarize EventCount=count() by FileName, InitiatingProcessFileName
| order by EventCount desc
| take 20
"@

Start-Sleep -Seconds 3

# 3B: AH — Get DeviceEvents (technique detections) for ws2 last 1h
Run-AHQuery "S3_AH_EVENTS_WS2" @"
DeviceEvents
| where DeviceName == 'ws2.ballpit.int' and Timestamp > ago(1h)
| summarize n=count() by ActionType
| order by n desc
"@

Start-Sleep -Seconds 3

# 3C: AH — Alerts specifically for ws2 last 24h
Run-AHQuery "S3_AH_ALERTS_WS2" @"
DeviceAlertEvents
| where DeviceName == 'ws2.ballpit.int' and Timestamp > ago(24h)
| project Title, Category, Severity, Timestamp
| order by Timestamp desc
| take 20
"@

Start-Sleep -Seconds 3

# 3D: AH — Process events for ws4 last 1h
Run-AHQuery "S3_AH_PROC_WS4" @"
DeviceProcessEvents
| where DeviceName == 'ws4.ballpit.int' and Timestamp > ago(1h)
| summarize EventCount=count() by FileName, InitiatingProcessFileName
| order by EventCount desc
| take 20
"@

Start-Sleep -Seconds 3

# 3E: AH — DeviceEvents for ws4 last 1h
Run-AHQuery "S3_AH_EVENTS_WS4" @"
DeviceEvents
| where DeviceName == 'ws4.ballpit.int' and Timestamp > ago(1h)
| summarize n=count() by ActionType
| order by n desc
"@

Start-Sleep -Seconds 3

# 3F: AH — Alerts for ws4 last 24h
Run-AHQuery "S3_AH_ALERTS_WS4" @"
DeviceAlertEvents
| where DeviceName == 'ws4.ballpit.int' and Timestamp > ago(24h)
| project Title, Category, Severity, Timestamp
| order by Timestamp desc
| take 20
"@

Start-Sleep -Seconds 5

# 3G: Now get VM-side event logs for ws2 (correlate with AH data)
$eventLogB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
$ErrorActionPreference = 'Continue'
Write-Output "=== VM_EVENT_CORRELATION ==="
$hostname = $env:COMPUTERNAME

# Security log: Process creation (4688) last 1h
$since = (Get-Date).AddHours(-1)
Write-Output "SEC_4688_PROCS:"
$procs = Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4688; StartTime=$since} -MaxEvents 30 -ErrorAction SilentlyContinue
Write-Output "  Count: $($procs.Count)"
foreach ($p in $procs | Select-Object -First 15) {
    $xml = [xml]$p.ToXml()
    $newProc = ($xml.Event.EventData.Data | Where-Object Name -eq 'NewProcessName').'#text'
    $parentProc = ($xml.Event.EventData.Data | Where-Object Name -eq 'ParentProcessName').'#text'
    $cmdline = ($xml.Event.EventData.Data | Where-Object Name -eq 'CommandLine').'#text'
    if ($cmdline -and $cmdline.Length -gt 150) { $cmdline = $cmdline.Substring(0, 150) + "..." }
    Write-Output "  [$($p.TimeCreated.ToString('HH:mm:ss'))] new=$newProc parent=$parentProc cmd=$cmdline"
}

# Defender Operational: last 1h
Write-Output ""
Write-Output "DEF_OP_1H:"
$defEvents = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-Windows Defender/Operational'; StartTime=$since} -MaxEvents 20 -ErrorAction SilentlyContinue
Write-Output "  Count: $($defEvents.Count)"
foreach ($e in $defEvents | Select-Object -First 10) {
    $msg = $e.Message
    if ($msg.Length -gt 150) { $msg = $msg.Substring(0, 150) + "..." }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
}

# SENSE Operational: last 1h
Write-Output ""
Write-Output "SENSE_1H:"
$senseEvents = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-SENSE/Operational'; StartTime=$since} -MaxEvents 20 -ErrorAction SilentlyContinue
Write-Output "  Count: $($senseEvents.Count)"
foreach ($e in $senseEvents | Select-Object -First 10) {
    $msg = $e.Message
    if ($msg.Length -gt 150) { $msg = $msg.Substring(0, 150) + "..." }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
}

# SenseIR Operational: last 1h
Write-Output ""
Write-Output "SENSEIR_1H:"
$sirEvents = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-SenseIR/Operational'; StartTime=$since} -MaxEvents 20 -ErrorAction SilentlyContinue
Write-Output "  Count: $($sirEvents.Count)"
foreach ($e in $sirEvents | Select-Object -First 10) {
    $msg = $e.Message
    if ($msg.Length -gt 150) { $msg = $msg.Substring(0, 150) + "..." }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
}

# PowerShell Operational: ScriptBlock logging last 1h
Write-Output ""
Write-Output "PS_SCRIPTBLOCK_1H:"
$psEvents = Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-PowerShell/Operational'; Id=4104; StartTime=$since} -MaxEvents 10 -ErrorAction SilentlyContinue
Write-Output "  Count: $($psEvents.Count)"
foreach ($e in $psEvents | Select-Object -First 5) {
    $msg = $e.Message
    if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + "..." }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] $msg"
}

# Defender threat detection status
Write-Output ""
Write-Output "DEF_THREATS:"
try {
    $threats = Get-MpThreatDetection -ErrorAction SilentlyContinue | Select-Object -First 10
    if ($threats) {
        foreach ($t in $threats) {
            Write-Output "  ID=$($t.ThreatID) name=$($t.ThreatName) status=$($t.ThreatStatusErrorCode) time=$($t.InitialDetectionTime)"
        }
    } else {
        Write-Output "  No active threat detections"
    }
} catch { Write-Output "  Error: $($_.Exception.Message)" }

# Defender scan results
Write-Output ""
Write-Output "DEF_SCANS:"
try {
    $status = Get-MpComputerStatus -ErrorAction SilentlyContinue
    Write-Output "  RT=$($status.RealTimeProtectionEnabled) BM=$($status.BehaviorMonitorEnabled)"
    Write-Output "  LastQuickScan=$($status.QuickScanEndTime) LastFullScan=$($status.FullScanEndTime)"
    Write-Output "  Tamper=$($status.IsTamperProtected) AMMode=$($status.AMRunningMode)"
} catch { Write-Output "  Error: $($_.Exception.Message)" }

Write-Output "=== VM_EVENT_CORRELATION_DONE ==="
'@))

Write-Output "  Submitting VM event log correlation to ws2..."
$s3g_resp = Submit-LR $ws2 'st3_b64exec.ps1' $eventLogB64 "iter6_event_correlation"
if ($s3g_resp.id) {
    $s3g_status = Wait-LR $s3g_resp.id 120
    if ($s3g_status -eq 'Succeeded') {
        $s3g_output = Get-LROutput $s3g_resp.id 0
        Log-Result "S3_VM_EVENTS_WS2" "SUCCESS" $s3g_output
    } else {
        Log-Result "S3_VM_EVENTS_WS2" "FAILED" $s3g_status
    }
} else {
    Log-Result "S3_VM_EVENTS_WS2" "SUBMIT_FAIL" ($s3g_resp.error)
}
Start-Sleep -Seconds 5

# Same for ws4
Write-Output "  Submitting VM event log correlation to ws4..."
$s3h_resp = Submit-LR $ws4 'st3_b64exec.ps1' $eventLogB64 "iter6_event_correlation"
if ($s3h_resp.id) {
    $s3h_status = Wait-LR $s3h_resp.id 120
    if ($s3h_status -eq 'Succeeded') {
        $s3h_output = Get-LROutput $s3h_resp.id 0
        Log-Result "S3_VM_EVENTS_WS4" "SUCCESS" $s3h_output
    } else {
        Log-Result "S3_VM_EVENTS_WS4" "FAILED" $s3h_status
    }
} else {
    Log-Result "S3_VM_EVENTS_WS4" "SUBMIT_FAIL" ($s3h_resp.error)
}

########################################################################
# SECTION 4: FORBIDDEN CHAR PROOF WITH HEX DUMPS
# Actually prove each char passes with hex evidence from script output
########################################################################
Write-Output ""
Write-Output "=== S4: FORBIDDEN CHAR HEX PROOF ==="

$charTests = @(
    @{ Name='SEMICOLON'; Payload='echo BEFORE_SEMI ; echo AFTER_SEMI' }
    @{ Name='PIPE'; Payload='Get-Process | Select-Object -First 1 Name,Id | Out-String' }
    @{ Name='DOLLAR'; Payload='Write-Output "HOST=$env:COMPUTERNAME PID=$PID"' }
    @{ Name='PARENS'; Payload='Write-Output (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")' }
    @{ Name='REDIRECT'; Payload='echo REDIRECT_TEST > $null ; echo REDIRECT_OK' }
    @{ Name='BACKTICK'; Payload='Write-Output "line1`nline2`nline3"' }
    @{ Name='HASHTABLE'; Payload='$h = @{a=1;b=2}; Write-Output "keys=$($h.Keys -join ",")"' }
    @{ Name='DBLQUOTE'; Payload='Write-Output "double quoted string OK"' }
    @{ Name='SGLQUOTE'; Payload="Write-Output 'single quoted string OK'" }
    @{ Name='COMBINED'; Payload='echo START ; Get-Date | Out-String ; echo "DONE $PID"' }
)

foreach ($test in $charTests) {
    $testName = $test.Name
    Write-Output "  Testing $testName..."
    $resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $test.Payload "iter6_char_$testName"
    if ($resp.id) {
        $status = Wait-LR $resp.id 90
        if ($status -eq 'Succeeded') {
            $output = Get-LROutput $resp.id 0
            Log-Result "S4_CHAR_$testName" "SUCCESS" $output
        } else {
            Log-Result "S4_CHAR_$testName" "FAILED" $status
        }
    } else {
        Log-Result "S4_CHAR_$testName" "SUBMIT_FAIL" ($resp.error)
    }
    Start-Sleep -Seconds 8
}

########################################################################
# SECTION 5: INJECTION PROBE + CHILD PROCESS (ws2 instead of ws4)
# These failed on ws4 in iter5 due to session conflict — try ws2
########################################################################
Write-Output ""
Write-Output "=== S5: INJECTION & CHILD PROCESS (WS2) ==="

# S5_T1: Args injection probe via st3_argsforbidden.ps1
$injPayload = 'echo INJECT_TEST ; whoami ; echo CHAIN_OK'
Write-Output "  Testing args injection on ws2..."
$s5_resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $injPayload "iter6_injection"
if ($s5_resp.id) {
    $s5_status = Wait-LR $s5_resp.id 90
    if ($s5_status -eq 'Succeeded') {
        $s5_output = Get-LROutput $s5_resp.id 0
        Log-Result "S5_INJECT_WS2" "SUCCESS" $s5_output
    } else {
        Log-Result "S5_INJECT_WS2" "FAILED" $s5_status
    }
} else {
    Log-Result "S5_INJECT_WS2" "SUBMIT_FAIL" ($s5_resp.error)
}
Start-Sleep -Seconds 8

# S5_T2: Child process spawning via B64
$childB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
Write-Output "=== CHILD_PROCESS_TEST ==="
# Test various child process spawn methods
Write-Output "PARENT_PID=$PID"
Write-Output "PARENT_USER=$(whoami)"

# 1. cmd.exe child
$cmdOut = & cmd.exe /c "echo CMD_CHILD_OK & whoami & echo DONE" 2>&1
Write-Output "CMD_CHILD=$cmdOut"

# 2. powershell.exe child
$psOut = & powershell.exe -NoProfile -Command "Write-Output 'PS_CHILD_OK PID=$PID HOST=$env:COMPUTERNAME'" 2>&1
Write-Output "PS_CHILD=$psOut"

# 3. Process start
$p = [System.Diagnostics.Process]::Start("whoami.exe")
$p.WaitForExit(5000)
Write-Output "WHOAMI_EXIT=$($p.ExitCode)"

# 4. WMI process create
$wmiResult = Invoke-WmiMethod -Class Win32_Process -Name Create -ArgumentList "cmd.exe /c echo WMI_CHILD > C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\wmi_child_test.txt" -ErrorAction SilentlyContinue
Write-Output "WMI_CREATE_RETURN=$($wmiResult.ReturnValue) WMI_PID=$($wmiResult.ProcessId)"
Start-Sleep -Seconds 2
$wmiFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\wmi_child_test.txt"
if (Test-Path $wmiFile) {
    $wmiContent = Get-Content $wmiFile -Raw
    Write-Output "WMI_FILE_CONTENT=$wmiContent"
    Remove-Item $wmiFile -Force
}

Write-Output "=== CHILD_DONE ==="
'@))

Write-Output "  Testing child processes on ws2..."
$s5b_resp = Submit-LR $ws2 'st3_b64exec.ps1' $childB64 "iter6_child_process"
if ($s5b_resp.id) {
    $s5b_status = Wait-LR $s5b_resp.id 120
    if ($s5b_status -eq 'Succeeded') {
        $s5b_output = Get-LROutput $s5b_resp.id 0
        Log-Result "S5_CHILD_WS2" "SUCCESS" $s5b_output
    } else {
        Log-Result "S5_CHILD_WS2" "FAILED" $s5b_status
    }
} else {
    Log-Result "S5_CHILD_WS2" "SUBMIT_FAIL" ($s5b_resp.error)
}

########################################################################
# SECTION 6: DEFENDER STATE DUMP (ws4 — failed in iter5 due to session)
########################################################################
Write-Output ""
Write-Output "=== S6: DEFENDER STATE DUMP ==="

$defenderB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
$ErrorActionPreference = 'Continue'
Write-Output "=== DEFENDER_STATE ==="

# MpPreference full dump
try {
    $pref = Get-MpPreference -ErrorAction SilentlyContinue
    Write-Output "RT=$($pref.DisableRealtimeMonitoring) BM=$($pref.DisableBehaviorMonitoring)"
    Write-Output "IOAVProtection=$($pref.DisableIOAVProtection) ScriptScanning=$($pref.DisableScriptScanning)"
    Write-Output "EmailScanning=$($pref.DisableEmailScanning) ArchiveScanning=$($pref.DisableArchiveScanning)"
    Write-Output "RemovableDriveScanning=$($pref.DisableRemovableDriveScanning)"
    Write-Output "CloudProtection=$($pref.MAPSReporting) SubmitSamples=$($pref.SubmitSamplesConsent)"
    Write-Output "PUAProtection=$($pref.PUAProtection)"

    # Exclusions
    $pathExcl = $pref.ExclusionPath -join "; "
    $extExcl = $pref.ExclusionExtension -join "; "
    $procExcl = $pref.ExclusionProcess -join "; "
    Write-Output "ExclPaths=$pathExcl"
    Write-Output "ExclExts=$extExcl"
    Write-Output "ExclProcs=$procExcl"
} catch { Write-Output "MpPref_Error: $($_.Exception.Message)" }

# MpComputerStatus
try {
    $status = Get-MpComputerStatus -ErrorAction SilentlyContinue
    Write-Output ""
    Write-Output "AMEngineVersion=$($status.AMEngineVersion)"
    Write-Output "AMProductVersion=$($status.AMProductVersion)"
    Write-Output "AMServiceEnabled=$($status.AMServiceEnabled)"
    Write-Output "AntispywareEnabled=$($status.AntispywareEnabled)"
    Write-Output "AntivirusEnabled=$($status.AntivirusEnabled)"
    Write-Output "BehaviorMonitorEnabled=$($status.BehaviorMonitorEnabled)"
    Write-Output "IoavProtectionEnabled=$($status.IoavProtectionEnabled)"
    Write-Output "NISEnabled=$($status.NISEnabled)"
    Write-Output "OnAccessProtectionEnabled=$($status.OnAccessProtectionEnabled)"
    Write-Output "RealTimeProtectionEnabled=$($status.RealTimeProtectionEnabled)"
    Write-Output "IsTamperProtected=$($status.IsTamperProtected)"
    Write-Output "AMRunningMode=$($status.AMRunningMode)"
    Write-Output "DefenderSignaturesOutOfDate=$($status.DefenderSignaturesOutOfDate)"
    Write-Output "QuickScanAge=$($status.QuickScanAge)"
    Write-Output "FullScanAge=$($status.FullScanAge)"
} catch { Write-Output "MpStatus_Error: $($_.Exception.Message)" }

# ASR Rules with names
Write-Output ""
Write-Output "ASR_RULES:"
try {
    $asrIds = $pref.AttackSurfaceReductionRules_Ids
    $asrActions = $pref.AttackSurfaceReductionRules_Actions
    $asrNames = @{
        '56a863a9-875e-4185-98a7-b882c64b5ce5' = 'Block abuse of exploited vulnerable signed drivers'
        '7674ba52-37eb-4a4f-a9a1-f0f9a1619a2c' = 'Block Adobe Reader from creating child processes'
        'D4F940AB-401B-4EFC-AADC-AD5F3C50688A' = 'Block all Office apps from creating child processes'
        '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2' = 'Block credential stealing from Windows LSASS'
        'BE9BA2D9-53EA-4CDC-84E5-9B1EEEE46550' = 'Block executable content from email and webmail'
        '01443614-cd74-433a-b99e-2ecdc07bfc25' = 'Block executable files unless they meet criteria'
        '5BEB7EFE-FD9A-4556-801D-275E5FFC04CC' = 'Block execution of potentially obfuscated scripts'
        'D3E037E1-3EB8-44C8-A917-57927947596D' = 'Block JavaScript or VBScript from launching downloaded content'
        '3B576869-A4EC-4529-8536-B80A7769E899' = 'Block Office apps from creating executable content'
        '75668C1F-73B5-4CF0-BB93-3ECF5CB7CC84' = 'Block Office apps from injecting code into other processes'
        '26190899-1602-49E8-8B27-EB1D0A1CE869' = 'Block Office comms from creating child processes'
        'e6db77e5-3df2-4cf1-b95a-636979351e5b' = 'Block persistence through WMI event subscription'
        'd1e49aac-8f56-4280-b9ba-993a6d77406c' = 'Block process creations from PSExec and WMI commands'
        'b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4' = 'Block untrusted and unsigned processes from USB'
        '92E97FA1-2EDF-4476-BDD6-9DD0B4DDDC7B' = 'Block Win32 API calls from Office macros'
        'c1db55ab-c21a-4637-bb3f-a12568109d35' = 'Use advanced protection against ransomware'
    }
    for ($i = 0; $i -lt $asrIds.Count; $i++) {
        $id = $asrIds[$i]
        $action = $asrActions[$i]
        $actionName = switch ($action) { 0 { 'Disabled' } 1 { 'Block' } 2 { 'Audit' } 6 { 'Warn' } default { "Unknown($action)" } }
        $ruleName = $asrNames[$id]
        if (-not $ruleName) { $ruleName = "Unknown" }
        Write-Output "  [$actionName] $ruleName ($id)"
    }
} catch { Write-Output "  ASR_Error: $($_.Exception.Message)" }

# Threat detection history
Write-Output ""
Write-Output "THREAT_HISTORY:"
try {
    $threats = Get-MpThreat -ErrorAction SilentlyContinue
    if ($threats) {
        foreach ($t in $threats | Select-Object -First 10) {
            Write-Output "  ID=$($t.ThreatID) Name=$($t.ThreatName) Severity=$($t.SeverityID) Status=$($t.ThreatStatusID) Active=$($t.IsActive)"
        }
    } else {
        Write-Output "  No threat history"
    }
} catch { Write-Output "  Error: $($_.Exception.Message)" }

Write-Output "=== DEFENDER_STATE_DONE ==="
'@))

Write-Output "  Submitting Defender state dump to ws4..."
$s6_resp = Submit-LR $ws4 'st3_b64exec.ps1' $defenderB64 "iter6_defender_state"
if ($s6_resp.id) {
    $s6_status = Wait-LR $s6_resp.id 120
    if ($s6_status -eq 'Succeeded') {
        $s6_output = Get-LROutput $s6_resp.id 0
        Log-Result "S6_DEFENDER_WS4" "SUCCESS" $s6_output
    } else {
        Log-Result "S6_DEFENDER_WS4" "FAILED" $s6_status
    }
} else {
    Log-Result "S6_DEFENDER_WS4" "SUBMIT_FAIL" ($s6_resp.error)
}
Start-Sleep -Seconds 5

# Also ws2 for comparison
Write-Output "  Submitting Defender state dump to ws2..."
$s6b_resp = Submit-LR $ws2 'st3_b64exec.ps1' $defenderB64 "iter6_defender_state"
if ($s6b_resp.id) {
    $s6b_status = Wait-LR $s6b_resp.id 120
    if ($s6b_status -eq 'Succeeded') {
        $s6b_output = Get-LROutput $s6b_resp.id 0
        Log-Result "S6_DEFENDER_WS2" "SUCCESS" $s6b_output
    } else {
        Log-Result "S6_DEFENDER_WS2" "FAILED" $s6b_status
    }
} else {
    Log-Result "S6_DEFENDER_WS2" "SUBMIT_FAIL" ($s6b_resp.error)
}

########################################################################
# SECTION 7: ARGS SIZE BINARY SEARCH (find exact limit)
########################################################################
Write-Output ""
Write-Output "=== S7: ARGS SIZE BINARY SEARCH ==="

# Test sizes: 20KB, 30KB, 40KB to narrow down from 10KB(works) to 50KB(timeout)
foreach ($sizeKB in @(15, 20, 25, 30, 35, 40)) {
    $paddingLen = ($sizeKB * 1024) - 20
    $padding = 'A' * $paddingLen
    $testPayload = "echo SIZE_${sizeKB}KB ; echo $padding"

    Write-Output "  Testing ${sizeKB}KB args on ws2..."
    $resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $testPayload "iter6_size_${sizeKB}kb"
    if ($resp.id) {
        $status = Wait-LR $resp.id 60
        if ($status -eq 'Succeeded') {
            $output = Get-LROutput $resp.id 0
            $outputLen = if ($output) { $output.Length } else { 0 }
            Log-Result "S7_SIZE_${sizeKB}KB" "SUCCESS" "outputLen=$outputLen"
        } else {
            Log-Result "S7_SIZE_${sizeKB}KB" "FAILED" $status
        }
    } else {
        Log-Result "S7_SIZE_${sizeKB}KB" "SUBMIT_FAIL" ($resp.error)
    }
    Start-Sleep -Seconds 10
}

########################################################################
# SECTION 8: AH DEEP — FIXED KQL QUERIES (failed in iter5)
########################################################################
Write-Output ""
Write-Output "=== S8: FIXED AH QUERIES ==="

# Fix S7_T01 (union syntax) — use separate queries per table instead
Run-AHQuery "S8_TABLE_PROC" @"
DeviceProcessEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceProcessEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_FILE" @"
DeviceFileEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceFileEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_REG" @"
DeviceRegistryEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceRegistryEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_NET" @"
DeviceNetworkEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceNetworkEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_EVENTS" @"
DeviceEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_IMG" @"
DeviceImageLoadEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceImageLoadEvents', Count=cnt
"@

Start-Sleep -Seconds 2

Run-AHQuery "S8_TABLE_LOGON" @"
DeviceLogonEvents | where Timestamp > ago(2h) | summarize cnt=count() | project Table='DeviceLogonEvents', Count=cnt
"@

Start-Sleep -Seconds 3

# Fix S7_T04 (DeviceAlertEvents) — simpler query
Run-AHQuery "S8_ALERTS_DETAIL" @"
DeviceAlertEvents
| where Timestamp > ago(24h)
| project Title, Category, Severity, DeviceName, Timestamp
| order by Timestamp desc
| take 30
"@

Start-Sleep -Seconds 3

# NEW: SenseIR wrapper format analysis
Run-AHQuery "S8_WRAPPER_FORMAT" @"
DeviceProcessEvents
| where FileName == 'powershell.exe' and InitiatingProcessFileName == 'senseir.exe' and Timestamp > ago(2h)
| project DeviceName, ProcessCommandLine=substring(ProcessCommandLine, 0, 250), MD5, SHA256, Timestamp
| order by Timestamp desc
| take 20
"@

Start-Sleep -Seconds 3

# NEW: What spawns FROM our PowerShell (child processes)
Run-AHQuery "S8_CHILD_PROCS" @"
DeviceProcessEvents
| where InitiatingProcessFileName == 'powershell.exe'
    and InitiatingProcessParentFileName == 'senseir.exe'
    and Timestamp > ago(2h)
| project DeviceName, FileName, ProcessCommandLine=substring(ProcessCommandLine, 0, 200), Timestamp
| order by Timestamp desc
| take 30
"@

Start-Sleep -Seconds 3

# NEW: File write events from our sessions
Run-AHQuery "S8_FILE_WRITES" @"
DeviceFileEvents
| where InitiatingProcessFileName == 'powershell.exe'
    and InitiatingProcessParentFileName == 'senseir.exe'
    and Timestamp > ago(2h)
| summarize n=count() by ActionType, FolderPath=tostring(split(FolderPath, '\\')[-1])
| order by n desc
| take 20
"@

Start-Sleep -Seconds 3

# NEW: Registry changes from our sessions
Run-AHQuery "S8_REG_CHANGES" @"
DeviceRegistryEvents
| where InitiatingProcessFileName in ('powershell.exe', 'senseir.exe') and Timestamp > ago(2h)
| project ActionType, RegistryKey, RegistryValueName, DeviceName, Timestamp
| order by Timestamp desc
| take 20
"@

Start-Sleep -Seconds 3

# NEW: Network connections from our sessions
Run-AHQuery "S8_NET_CONNS" @"
DeviceNetworkEvents
| where InitiatingProcessFileName in ('powershell.exe', 'senseir.exe', 'mssense.exe') and Timestamp > ago(2h)
| project DeviceName, RemoteIP, RemotePort, RemoteUrl, InitiatingProcessFileName, Timestamp
| order by Timestamp desc
| take 20
"@

########################################################################
# SECTION 9: RAW API RESPONSE ANALYSIS
# Examine exact request/response payloads for documentation
########################################################################
Write-Output ""
Write-Output "=== S9: RAW API ANALYSIS ==="

# 9A: What does the action object look like?
$testResp = Submit-LR $ws2 'st3_bare.ps1' $null "iter6_raw_test"
if ($testResp.id) {
    # Capture the FULL action object
    $actionObj = $testResp | ConvertTo-Json -Depth 5
    Log-Result "S9_ACTION_OBJECT" "SUCCESS" $actionObj

    # Wait for completion
    $testStatus = Wait-LR $testResp.id 90

    # Get the final status object
    try {
        $finalObj = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($testResp.id)" -Headers $headers -Method GET
        $finalJson = $finalObj | ConvertTo-Json -Depth 5
        Log-Result "S9_FINAL_STATUS" "SUCCESS" $finalJson
    } catch {
        Log-Result "S9_FINAL_STATUS" "FAILED" $_.Exception.Message
    }

    # Get the raw download link response
    try {
        $dlResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($testResp.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $headers -Method GET
        $dlJson = $dlResp | ConvertTo-Json -Depth 5
        Log-Result "S9_DL_LINK" "SUCCESS" $dlJson

        # Get the raw result blob
        if ($dlResp.value) {
            $rawResult = Invoke-RestMethod -Uri $dlResp.value -Method GET
            $rawJson = $rawResult | ConvertTo-Json -Depth 5
            Log-Result "S9_RAW_RESULT" "SUCCESS" $rawJson
        }
    } catch {
        Log-Result "S9_RAW_RESULT" "FAILED" $_.Exception.Message
    }
}

########################################################################
# SECTION 10: TRIAL & ERROR EXPANSION — New Tests Based on Findings
########################################################################
Write-Output ""
Write-Output "=== S10: EXPANSION TESTS ==="

# 10A: Can we read OTHER machines' transcripts if we know the GUID?
$crossTranscriptB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
Write-Output "=== CROSS_TRANSCRIPT_TEST ==="
# Check if transcripts from OTHER machines leak via shared paths
$psOutDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
$cacheDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache"
$dataCollDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"

# Enumerate DataCollection (where SenseIR puts scripts)
Write-Output "DataCollection contents:"
$dcDirs = Get-ChildItem $dataCollDir -Directory -ErrorAction SilentlyContinue
foreach ($d in $dcDirs) {
    $files = Get-ChildItem $d.FullName -File -ErrorAction SilentlyContinue
    Write-Output "  $($d.Name): $($files.Count) files"
    foreach ($f in $files | Select-Object -First 5) {
        Write-Output "    $($f.Name) ($($f.Length)B) modified=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
        # Read first 3 lines of .ps1 files to see the script content
        if ($f.Extension -eq '.ps1') {
            $content = Get-Content $f.FullName -TotalCount 3 -ErrorAction SilentlyContinue
            foreach ($line in $content) {
                if ($line.Length -gt 100) { $line = $line.Substring(0,100) + "..." }
                Write-Output "      $line"
            }
        }
    }
}

# Check Cache directory for session data
Write-Output ""
Write-Output "Cache contents:"
$cacheFiles = Get-ChildItem $cacheDir -File -Recurse -ErrorAction SilentlyContinue
foreach ($f in $cacheFiles | Select-Object -First 15) {
    Write-Output "  $($f.FullName.Replace($cacheDir, '.')) ($($f.Length)B)"
}

# Check Temp directory structure
Write-Output ""
Write-Output "Temp structure:"
$tempDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"
$tempFiles = Get-ChildItem $tempDir -File -ErrorAction SilentlyContinue
foreach ($f in $tempFiles) {
    Write-Output "  $($f.Name) ($($f.Length)B)"
}
$tempDirs = Get-ChildItem $tempDir -Directory -ErrorAction SilentlyContinue
foreach ($d in $tempDirs) {
    $cnt = (Get-ChildItem $d.FullName -File -ErrorAction SilentlyContinue).Count
    Write-Output "  $($d.Name)/ ($cnt files)"
}

# Check CrashDumps for leaked tokens
Write-Output ""
Write-Output "CrashDumps:"
$crashDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\CrashDumps"
$crashFiles = Get-ChildItem $crashDir -File -ErrorAction SilentlyContinue
if ($crashFiles) {
    foreach ($f in $crashFiles | Select-Object -First 5) {
        Write-Output "  $($f.Name) ($($f.Length)B) modified=$($f.LastWriteTime)"
    }
} else {
    Write-Output "  Empty or not accessible"
}

Write-Output "=== CROSS_TRANSCRIPT_DONE ==="
'@))

Write-Output "  Testing cross-transcript/data access on ws2..."
$s10a_resp = Submit-LR $ws2 'st3_b64exec.ps1' $crossTranscriptB64 "iter6_cross_transcript"
if ($s10a_resp.id) {
    $s10a_status = Wait-LR $s10a_resp.id 120
    if ($s10a_status -eq 'Succeeded') {
        $s10a_output = Get-LROutput $s10a_resp.id 0
        Log-Result "S10_CROSS_TRANSCRIPT_WS2" "SUCCESS" $s10a_output
    } else {
        Log-Result "S10_CROSS_TRANSCRIPT_WS2" "FAILED" $s10a_status
    }
} else {
    Log-Result "S10_CROSS_TRANSCRIPT_WS2" "SUBMIT_FAIL" ($s10a_resp.error)
}
Start-Sleep -Seconds 5

# 10B: Can we tamper with SenseIR's own configuration?
$senseTamperB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(@'
Write-Output "=== SENSEIR_CONFIG_PROBE ==="

# Check SenseIR config files
$senseBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"
$senseProg = "C:\Program Files\Windows Defender Advanced Threat Protection"

# 1. Can we read SenseIR's config?
Write-Output "ATP Config Registry:"
$atpReg = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection" -ErrorAction SilentlyContinue
if ($atpReg) {
    $atpReg.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
        $val = $_.Value
        if ($val -is [byte[]]) { $val = ($val | ForEach-Object { '{0:X2}' -f $_ }) -join ' ' }
        if ("$val".Length -gt 100) { $val = "$val".Substring(0,100) + "..." }
        Write-Output "  $($_.Name) = $val"
    }
}

# 2. SenseIR config
Write-Output ""
Write-Output "SenseIR Config Registry:"
$sirReg = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\SenseIR" -ErrorAction SilentlyContinue
if ($sirReg) {
    $sirReg.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
        $val = $_.Value
        if ($val -is [byte[]]) { $val = ($val | ForEach-Object { '{0:X2}' -f $_ }) -join ' ' }
        if ("$val".Length -gt 100) { $val = "$val".Substring(0,100) + "..." }
        Write-Output "  $($_.Name) = $val"
    }
}

# 3. Can we WRITE to the config? (Read-only test — just check permissions)
Write-Output ""
Write-Output "Config Write Test (permission check only):"
try {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SOFTWARE\Microsoft\Windows Advanced Threat Protection", $true)
    if ($key) {
        Write-Output "  WRITE_ACCESS=GRANTED (OpenSubKey writable=true succeeded)"
        $key.Close()
    } else {
        Write-Output "  WRITE_ACCESS=DENIED (key is null)"
    }
} catch {
    Write-Output "  WRITE_ACCESS=DENIED ($($_.Exception.Message))"
}

# 4. SenseIR trace log analysis (CSV content)
Write-Output ""
Write-Output "SenseIR Trace CSV:"
$csvFiles = Get-ChildItem "$senseBase\SenseIRTraceLogger*.csv" -ErrorAction SilentlyContinue
foreach ($csv in $csvFiles) {
    Write-Output "  $($csv.Name) ($($csv.Length)B)"
    $csvContent = Get-Content $csv.FullName -TotalCount 5 -ErrorAction SilentlyContinue
    foreach ($line in $csvContent) {
        if ($line.Length -gt 150) { $line = $line.Substring(0,150) + "..." }
        Write-Output "    $line"
    }
    # Also get LAST 5 lines (most recent events)
    $allLines = Get-Content $csv.FullName -ErrorAction SilentlyContinue
    $lastLines = $allLines | Select-Object -Last 5
    Write-Output "  --- Last 5 entries ---"
    foreach ($line in $lastLines) {
        if ($line.Length -gt 150) { $line = $line.Substring(0,150) + "..." }
        Write-Output "    $line"
    }
}

# 5. Check for sensitive tokens/keys in MDE data
Write-Output ""
Write-Output "Token/Key Search:"
$tokenDirs = @(
    "$senseBase\Temp"
    "$senseBase\Cache"
    "$senseBase\Downloads"
)
foreach ($dir in $tokenDirs) {
    $files = Get-ChildItem $dir -File -ErrorAction SilentlyContinue
    foreach ($f in $files | Where-Object { $_.Length -gt 0 -and $_.Length -lt 10000 }) {
        $content = Get-Content $f.FullName -Raw -ErrorAction SilentlyContinue
        if ($content -match 'eyJ|token|bearer|auth|secret|key|password|credential') {
            Write-Output "  SENSITIVE_MATCH: $($f.FullName.Replace($senseBase, '.')) ($($f.Length)B)"
            $preview = $content.Substring(0, [Math]::Min(100, $content.Length))
            Write-Output "    preview=$preview"
        }
    }
}

Write-Output "=== SENSEIR_CONFIG_DONE ==="
'@))

Write-Output "  Testing SenseIR config probe on ws4..."
$s10b_resp = Submit-LR $ws4 'st3_b64exec.ps1' $senseTamperB64 "iter6_sense_config"
if ($s10b_resp.id) {
    $s10b_status = Wait-LR $s10b_resp.id 120
    if ($s10b_status -eq 'Succeeded') {
        $s10b_output = Get-LROutput $s10b_resp.id 0
        Log-Result "S10_SENSE_CONFIG_WS4" "SUCCESS" $s10b_output
    } else {
        Log-Result "S10_SENSE_CONFIG_WS4" "FAILED" $s10b_status
    }
} else {
    Log-Result "S10_SENSE_CONFIG_WS4" "SUBMIT_FAIL" ($s10b_resp.error)
}
Start-Sleep -Seconds 5

# 10C: AH — Our exact activities correlated with detection events
Run-AHQuery "S10_OUR_DETECTIONS" @"
DeviceEvents
| where Timestamp > ago(30m)
    and DeviceName in ('ws2.ballpit.int', 'ws4.ballpit.int')
    and ActionType in ('AntivirusDetection', 'AsrVulnerableSignedDriverBlocked',
        'NtAllocateVirtualMemoryApiCall', 'NtProtectVirtualMemoryApiCall',
        'ReadProcessMemoryApiCall', 'ProcessCreatedUsingWmiQuery',
        'DpapiAccessed', 'SensitiveFileRead', 'PowerShellCommand',
        'NamedPipeEvent', 'ProcessPrimaryTokenModified')
| summarize n=count() by ActionType, DeviceName
| order by n desc
"@

Start-Sleep -Seconds 3

# 10D: Check if iter6 activities generated any NEW alerts
Run-AHQuery "S10_NEW_ALERTS" @"
DeviceAlertEvents
| where Timestamp > ago(30m) and DeviceName in ('ws2.ballpit.int', 'ws4.ballpit.int')
| project Title, Category, Severity, DeviceName, Timestamp
| order by Timestamp desc
| take 20
"@

########################################################################
# SAVE RESULTS
########################################################################
Write-Output ""
Write-Output "=== SAVING RESULTS ==="

$elapsed = ((Get-Date) - $startTime).TotalSeconds
$passed = ($results.Values | Where-Object { $_.Status -eq 'SUCCESS' }).Count
$failed = ($results.Values | Where-Object { $_.Status -in @('FAILED', 'SUBMIT_FAIL', 'ERROR') }).Count
$other = ($results.Values | Where-Object { $_.Status -notin @('SUCCESS', 'FAILED', 'SUBMIT_FAIL', 'ERROR') }).Count

Write-Output "PASSED=$passed FAILED=$failed OTHER=$other TOTAL=$($results.Count) ELAPSED=${elapsed}s"

$results | ConvertTo-Json -Depth 5 | Set-Content 'C:\Users\akefa\.claude\plans\iter10_iter6_results.txt' -Encoding UTF8
Write-Output "SAVED: iter10_iter6_results.txt"
Write-Output "DONE"
