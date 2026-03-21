# ============================================================================
#  STRESS TEST RE-RUN - Fix upload issues + run remaining tests
# ============================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$MachineId = "0eb5275e814daed7bd60d139a48e9fed6bc61d56"  # ws4
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = "Continue"

Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  STRESS TEST RE-RUN (fixed uploads)" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# Auth
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "[AUTH] OK" -ForegroundColor Green

function Upload-ScriptCurl {
    param([string]$FileName, [string]$FilePath, [string]$Token)
    $curlArgs = @(
        '-sS', '-w', '%{http_code}',
        '-X', 'POST',
        '-H', "Authorization: Bearer $Token",
        '-F', 'HasParameters=false',
        '-F', 'OverrideIfExists=true',
        '-F', "file=@$FilePath;filename=$FileName",
        'https://api.securitycenter.microsoft.com/api/libraryfiles'
    )
    $curlOut = & curl.exe @curlArgs 2>&1
    $curlStr = $curlOut -join "`n"
    $httpCode = ""
    if ($curlStr -match '(\d{3})$') { $httpCode = $Matches[1] }
    if ($curlStr -match '"sha256"') { return @{ OK = $true; Code = $httpCode } }
    return @{ OK = $false; Code = $httpCode; Error = $curlStr }
}

function Execute-AndWait {
    param([string]$MachineId, [hashtable]$CommandObj, [string]$Token, [int]$MaxWaitSec = 180)
    $authH = @{ "Authorization" = "Bearer $Token" }
    $jsonH = @{ "Authorization" = "Bearer $Token"; "Content-Type" = "application/json" }
    $execBody = $CommandObj | ConvertTo-Json -Depth 5

    $actionId = $null
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonH -Method POST -Body $execBody
        $actionId = $resp.id
    } catch {
        $errMsg = "$_"
        if ($errMsg -match "ActiveRequestAlreadyExists" -and $errMsg -match '"id":"([^"]+)"') {
            try {
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($Matches[1])/cancel" -Headers $jsonH -Method POST -Body '{"Comment":"clear"}' | Out-Null
                Start-Sleep -Seconds 15
                $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonH -Method POST -Body $execBody
                $actionId = $resp.id
            } catch { return @{ Status = "BLOCKED"; Output = "$_" } }
        } else { return @{ Status = "EXEC_FAILED"; Output = $errMsg } }
    }
    if (-not $actionId) { return @{ Status = "NO_ID"; Output = "?" } }

    $iterations = [math]::Ceiling($MaxWaitSec / 3)
    for ($i = 1; $i -le $iterations; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $authH
            if ($status.status -eq "Succeeded") {
                $output = ""
                for ($idx = 0; $idx -lt $CommandObj.Commands.Count; $idx++) {
                    try {
                        $dlResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=$idx)" -Headers $authH
                        if ($dlResp.value) {
                            $content = Invoke-WebRequest -Uri $dlResp.value -UseBasicParsing
                            $text = [System.Text.Encoding]::UTF8.GetString($content.Content)
                            try { $json = $text | ConvertFrom-Json; if ($json.script_output) { $output += $json.script_output } elseif ($json.script_errors) { $output += "ERRORS: $($json.script_errors)" } } catch { $output += $text }
                        }
                    } catch {}
                }
                return @{ Status = "SUCCESS"; Output = $output }
            }
            elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
                return @{ Status = $status.status; Output = "Failed" }
            }
        } catch {}
        if (($i % 10) -eq 0) { $e = $i*3; Write-Host "    Waiting... ${e}s" -ForegroundColor Gray }
    }
    return @{ Status = "TIMEOUT"; Output = "" }
}

# ========================================================================
#  BUILD AND UPLOAD SCRIPTS (using temp files + curl)
# ========================================================================

$scripts = @{}
$scriptFiles = @{}

# --- BARE test payload ---
$bareContent = @'
$ErrorActionPreference = "Continue"
Write-Output "=== BARE EXECUTION TEST ==="
Write-Output "Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"

Write-Output "[LANG] $($ExecutionContext.SessionState.LanguageMode)"
$lp = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy")
if ($lp) { Write-Output "[LOCKDOWN] $lp" } else { Write-Output "[LOCKDOWN] NOT_SET" }

try {
    Add-Type -TypeDefinition "public class BareTest { public static string Go() { return System.DateTime.Now.ToString(); } }" -Language CSharp
    Write-Output "[ADDTYPE] SUCCESS"
} catch { Write-Output "[ADDTYPE] FAILED ($_)" }

try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
    $k = Add-Type -MemberDefinition $sig -Name "K32B" -Namespace "BareNS" -PassThru
    Write-Output "[PINVOKE] SUCCESS (PID=$($k::GetCurrentProcessId()))"
} catch { Write-Output "[PINVOKE] FAILED ($_)" }

$envCount = (Get-ChildItem env:).Count
Write-Output "[ENV_VARS] Count: $envCount"

try { Stop-Transcript 2>&1 | Out-Null; Write-Output "[TRANSCRIPT] WAS_ACTIVE" } catch { Write-Output "[TRANSCRIPT] NOT_ACTIVE" }

# Kernel test
try {
    $r = fsutil file queryextents C:\Windows\System32\config\SYSTEM 2>&1
    if ("$r" -match "VCN|Vcn") { Write-Output "[KERNEL] SUCCESS" } else { Write-Output "[KERNEL] $($r | Select-Object -First 1)" }
} catch { Write-Output "[KERNEL] ERROR ($_)" }

Write-Output "=== DONE ==="
'@

# --- B64 Executor ---
$b64ExecContent = @'
param([Parameter(Position=0)][string]$EncodedCommand)
if (-not $EncodedCommand -and $args[0]) { $EncodedCommand = $args[0] }
$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($EncodedCommand))
Invoke-Expression $decoded
'@

# --- Args executor ---
$argsExecContent = @'
param([Parameter(Position=0)][string]$Code)
if (-not $Code -and $args[0]) { $Code = $args[0] }
$sb = [ScriptBlock]::Create($Code)
& $sb
'@

# --- Args forbidden test ---
$argsForbiddenContent = @'
param([Parameter(Position=0)][string]$TestInput)
if (-not $TestInput -and $args[0]) { $TestInput = $args[0] }
Write-Output "=== ARGS TEST ==="
Write-Output "Received length: $($TestInput.Length)"
Write-Output "Received value: >>>$TestInput<<<"
try {
    $sb = [ScriptBlock]::Create($TestInput)
    $result = & $sb
    Write-Output "Exec result: $result"
} catch { Write-Output "Exec error: $_" }
Write-Output "=== DONE ==="
'@

# --- Env sanitize + bare ---
$envSanitizeContent = @'
$preserveVars = @('SystemRoot','SystemDrive','TEMP','TMP','ComSpec','Path','PROCESSOR_ARCHITECTURE','PSModulePath','PATHEXT')
Get-ChildItem env: | Where-Object { $preserveVars -notcontains $_.Name } | ForEach-Object {
    Remove-Item "env:\$($_.Name)" -Force -ErrorAction SilentlyContinue
}
'@ + "`r`n" + $bareContent

# --- Transcript read ---
$transcriptReadContent = @'
$ErrorActionPreference = "Continue"
Write-Output "=== LR TRANSCRIPT SIDE CHANNEL ==="

$outDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
Write-Output "[TRANSCRIPT_DIR] $outDir"
if (Test-Path $outDir) {
    $files = Get-ChildItem $outDir -ErrorAction SilentlyContinue
    Write-Output "  Files: $($files.Count)"
    $files | Sort-Object LastWriteTime -Descending | Select-Object -First 5 | ForEach-Object {
        Write-Output "  $($_.Name) | $($_.Length)b | $($_.LastWriteTime)"
    }
    # Try reading the MOST RECENT transcript (from a previous LR session)
    $prev = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($prev) {
        Write-Output ""
        Write-Output "[PREV_TRANSCRIPT] $($prev.Name)"
        try {
            $lines = Get-Content $prev.FullName -ErrorAction Stop | Select-Object -First 15
            foreach ($l in $lines) { Write-Output "  | $l" }
        } catch { Write-Output "  LOCKED: $_" }
    }
}

$tempDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"
Write-Output ""
Write-Output "[TEMP_DIR] $tempDir"
Get-ChildItem $tempDir -ErrorAction SilentlyContinue | ForEach-Object {
    $t = if ($_.PSIsContainer) { "DIR " } else { "FILE" }
    Write-Output "  $t $($_.Name) ($($_.Length)b)"
}

$dlDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
Write-Output ""
Write-Output "[DOWNLOADS] $dlDir"
Get-ChildItem $dlDir -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output "  $($_.Name) ($($_.Length)b)"
}

# Can we write?
try {
    $tf = "$outDir\sidetest_$(Get-Random).txt"
    "sidetest" | Set-Content $tf
    Write-Output ""
    Write-Output "[WRITE_TRANSCRIPT_DIR] SUCCESS"
    Remove-Item $tf -Force
} catch { Write-Output "[WRITE_TRANSCRIPT_DIR] FAILED ($_)" }

try {
    $tf2 = "$dlDir\sidetest_$(Get-Random).txt"
    "sidetest" | Set-Content $tf2
    Write-Output "[WRITE_DOWNLOADS] SUCCESS"
    Remove-Item $tf2 -Force
} catch { Write-Output "[WRITE_DOWNLOADS] FAILED ($_)" }

Write-Output "=== DONE ==="
'@

# --- Kernel + LSASS test ---
$kernelContent = @'
$ErrorActionPreference = "Continue"
Write-Output "=== KERNEL + LSASS ACCESS ==="
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"
Write-Output "[LANG] $($ExecutionContext.SessionState.LanguageMode)"

# 1. fsutil kernel access
Write-Output ""
Write-Output "[FSUTIL TESTS]"
$paths = @("C:\Windows\System32\config\SYSTEM", "C:\Windows\System32\config\SAM")
foreach ($p in $paths) {
    try {
        $r = fsutil file queryextents $p 2>&1
        $first = "$($r | Select-Object -First 1)".Trim()
        if ($first -match "VCN|Vcn") { Write-Output "  $p : SUCCESS - $first" }
        else { Write-Output "  $p : $first" }
    } catch { Write-Output "  $p : ERROR $_" }
}

# 2. SAM direct read
Write-Output ""
Write-Output "[LOCKED FILE READ]"
try {
    $bytes = [System.IO.File]::ReadAllBytes("C:\Windows\System32\config\SAM") | Select-Object -First 4
    Write-Output "  SAM: SUCCESS (bytes: $($bytes -join ','))"
} catch { Write-Output "  SAM: FAILED ($_)" }

# 3. Add-Type for native API
Write-Output ""
Write-Output "[NATIVE API - OpenProcess LSASS]"
try {
    $nativeCode = @"
using System;
using System.Runtime.InteropServices;
public class KernelTest {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr h);
    public static string TryLsass(int pid) {
        IntPtr h = OpenProcess(0x0410, false, pid);
        if (h != IntPtr.Zero) { CloseHandle(h); return "FULL_READ (0x0410)"; }
        int e1 = Marshal.GetLastWin32Error();
        h = OpenProcess(0x1000, false, pid);
        if (h != IntPtr.Zero) { CloseHandle(h); return "LIMITED (0x1000), full_err=" + e1; }
        return "DENIED (full_err=" + e1 + ", limited_err=" + Marshal.GetLastWin32Error() + ")";
    }
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Auto)]
    public static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
    public static string TryDisk() {
        IntPtr h = CreateFile("\\\\.\\PhysicalDrive0", 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.ToInt64() != -1) { CloseHandle(h); return "SUCCESS"; }
        return "DENIED (err=" + Marshal.GetLastWin32Error() + ")";
    }
}
"@
    Add-Type -TypeDefinition $nativeCode -Language CSharp
    $lsass = Get-Process lsass
    $r = [KernelTest]::TryLsass($lsass.Id)
    Write-Output "  LSASS (PID $($lsass.Id)): $r"
    $dr = [KernelTest]::TryDisk()
    Write-Output "  PhysicalDrive0: $dr"
} catch { Write-Output "  NATIVE API: ERROR - $_" }

# 4. SenseIR access
Write-Output ""
Write-Output "[SENSEIR]"
try {
    $sir = Get-Process SenseIR -ErrorAction Stop
    Write-Output "  PID: $($sir.Id) | Path: $($sir.Path)"
    Write-Output "  WorkingSet: $([math]::Round($sir.WorkingSet64/1MB,2))MB | Handles: $($sir.HandleCount)"
} catch { Write-Output "  $_ " }

# 5. Volume shadows
Write-Output ""
Write-Output "[VSS]"
try {
    $vss = Get-WmiObject Win32_ShadowCopy
    if ($vss) { Write-Output "  Shadows: $($vss.Count)"; $vss | Select-Object -First 2 | ForEach-Object { Write-Output "    $($_.DeviceObject)" } }
    else { Write-Output "  No shadows" }
} catch { Write-Output "  ERROR: $_" }

# 6. Privileges
Write-Output ""
Write-Output "[PRIVS]"
whoami /priv 2>&1 | Select-String "Se(Debug|Tcb|Impersonate|Assignprimary|Backup)" | ForEach-Object { Write-Output "  $($_.Line.Trim())" }

Write-Output "=== DONE ==="
'@

# Write all to temp files and upload
$allScripts = @{
    "st_bare.ps1" = $bareContent
    "st_b64exec.ps1" = $b64ExecContent
    "st_argsexec.ps1" = $argsExecContent
    "st_argsforbidden.ps1" = $argsForbiddenContent
    "st_envsanitize.ps1" = $envSanitizeContent
    "st_transcriptread.ps1" = $transcriptReadContent
    "st_kernel.ps1" = $kernelContent
}

Write-Host "`n[UPLOAD] Uploading via curl..." -ForegroundColor Yellow
$uploaded = @()
foreach ($kv in $allScripts.GetEnumerator()) {
    $tmpFile = Join-Path $env:TEMP $kv.Key
    [System.IO.File]::WriteAllText($tmpFile, $kv.Value, [System.Text.Encoding]::UTF8)
    $result = Upload-ScriptCurl -FileName $kv.Key -FilePath $tmpFile -Token $token
    if ($result.OK) {
        Write-Host "  OK: $($kv.Key) (HTTP $($result.Code))" -ForegroundColor Green
        $uploaded += $kv.Key
    } else {
        Write-Host "  FAIL: $($kv.Key) (HTTP $($result.Code))" -ForegroundColor Red
        Write-Host "    $($result.Error | Select-Object -Last 2)" -ForegroundColor Gray
    }
    Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
}

Write-Host "  Uploaded: $($uploaded.Count)/$($allScripts.Count)" -ForegroundColor Cyan

# ========================================================================
#  EXECUTE TESTS
# ========================================================================

$results = @{}

# TEST 1: BARE
Write-Host "`n[TEST 1] BARE execution" -ForegroundColor Yellow
$results["01_BARE"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_bare.ps1" }) }); Comment = "BARE" } -Token $token
Write-Host "  $($results['01_BARE'].Status)" -ForegroundColor $(if ($results['01_BARE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 2: ENV SANITIZE
Write-Host "[TEST 2] ENV_SANITIZE" -ForegroundColor Yellow
$results["02_ENV_SANITIZE"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_envsanitize.ps1" }) }); Comment = "ENV_SANITIZE" } -Token $token
Write-Host "  $($results['02_ENV_SANITIZE'].Status)" -ForegroundColor $(if ($results['02_ENV_SANITIZE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 3: B64 EXECUTOR
Write-Host "[TEST 3] B64 Executor - full payload via Args" -ForegroundColor Yellow
$b64Cmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bareContent))
$results["03_B64_EXEC"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_b64exec.ps1" }, @{ key = "Args"; value = $b64Cmd }) }); Comment = "B64_EXEC" } -Token $token
Write-Host "  $($results['03_B64_EXEC'].Status)" -ForegroundColor $(if ($results['03_B64_EXEC'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 4: ARGS EXECUTOR - simple command
Write-Host "[TEST 4] Args Executor - whoami via Args" -ForegroundColor Yellow
$results["04_ARGS_EXEC"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsexec.ps1" }, @{ key = "Args"; value = "whoami /priv" }) }); Comment = "ARGS_EXEC" } -Token $token
Write-Host "  $($results['04_ARGS_EXEC'].Status)" -ForegroundColor $(if ($results['04_ARGS_EXEC'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 5: FORBIDDEN CHAR - semicolon
Write-Host "[TEST 5] Forbidden char test - semicolon" -ForegroundColor Yellow
$results["05_FORBIDDEN_SEMI"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = "echo hello ; echo world" }) }); Comment = "FORBIDDEN_SEMI" } -Token $token
Write-Host "  $($results['05_FORBIDDEN_SEMI'].Status)" -ForegroundColor $(if ($results['05_FORBIDDEN_SEMI'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 6: FORBIDDEN CHAR - pipe
Write-Host "[TEST 6] Forbidden char test - pipe" -ForegroundColor Yellow
$results["06_FORBIDDEN_PIPE"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = "Get-Process pipe Select Name" }) }); Comment = "FORBIDDEN_PIPE" } -Token $token
Write-Host "  $($results['06_FORBIDDEN_PIPE'].Status)" -ForegroundColor $(if ($results['06_FORBIDDEN_PIPE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 7: FORBIDDEN CHAR - dollar
Write-Host "[TEST 7] Forbidden char test - dollar" -ForegroundColor Yellow
$results["07_FORBIDDEN_DOLLAR"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = 'Write-Output env:COMPUTERNAME' }) }); Comment = "FORBIDDEN_DOLLAR" } -Token $token
Write-Host "  $($results['07_FORBIDDEN_DOLLAR'].Status)" -ForegroundColor $(if ($results['07_FORBIDDEN_DOLLAR'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 8: TRANSCRIPT READ (side channel)
Write-Host "[TEST 8] Transcript side channel" -ForegroundColor Yellow
$results["08_TRANSCRIPT_READ"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_transcriptread.ps1" }) }); Comment = "TRANSCRIPT_READ" } -Token $token
Write-Host "  $($results['08_TRANSCRIPT_READ'].Status)" -ForegroundColor $(if ($results['08_TRANSCRIPT_READ'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# TEST 9: KERNEL + LSASS
Write-Host "[TEST 9] Kernel + LSASS access" -ForegroundColor Yellow
$results["09_KERNEL_LSASS"] = Execute-AndWait -MachineId $MachineId -CommandObj @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_kernel.ps1" }) }); Comment = "KERNEL_LSASS" } -Token $token
Write-Host "  $($results['09_KERNEL_LSASS'].Status)" -ForegroundColor $(if ($results['09_KERNEL_LSASS'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })

# ========================================================================
#  RESULTS
# ========================================================================

Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  RESULTS" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green

foreach ($kv in ($results.GetEnumerator() | Sort-Object Name)) {
    Write-Host ""
    Write-Host "--- $($kv.Key) ---" -ForegroundColor Cyan
    Write-Host "  Status: $($kv.Value.Status)" -ForegroundColor $(if ($kv.Value.Status -eq 'SUCCESS') { 'Green' } else { 'Red' })

    if ($kv.Value.Status -eq "SUCCESS" -and $kv.Value.Output) {
        $out = $kv.Value.Output
        # Show first 80 lines
        $lines = $out -split "`n" | Select-Object -First 80
        foreach ($line in $lines) {
            $lt = $line.TrimEnd()
            if ($lt) { Write-Host "  $lt" -ForegroundColor White }
        }
    } else {
        $raw = $kv.Value.Output
        if ($raw -and $raw.Length -gt 400) { $raw = $raw.Substring(0,400) + "..." }
        if ($raw) { Write-Host "  $raw" -ForegroundColor Gray }
    }
}

# Summary table
Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  SUMMARY TABLE" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host ("{0,-22} {1,-10} {2,-14} {3,-10} {4,-10} {5,-6}" -f "METHOD", "STATUS", "LANG", "ADDTYPE", "PINVOKE", "ENVS")
Write-Host ("{0,-22} {1,-10} {2,-14} {3,-10} {4,-10} {5,-6}" -f "------", "------", "----", "-------", "-------", "----")

foreach ($kv in ($results.GetEnumerator() | Sort-Object Name)) {
    $s = $kv.Value.Status
    $o = if ($kv.Value.Output) { $kv.Value.Output } else { "" }
    $lang = "?"; if ($o -match "\[LANG\]\s+(\S+)") { $lang = $Matches[1] }
    $at = "?"; if ($o -match "\[ADDTYPE\]\s+(\S+)") { $at = $Matches[1] }
    $pi = "?"; if ($o -match "\[PINVOKE\]\s+(\S+)") { $pi = $Matches[1] }
    $ev = "?"; if ($o -match "\[ENV_VARS\]\s+Count:\s+(\d+)") { $ev = $Matches[1] }
    Write-Host ("{0,-22} {1,-10} {2,-14} {3,-10} {4,-10} {5,-6}" -f $kv.Key, $s, $lang, $at, $pi, $ev)
}

# Cleanup
Write-Host "`n[CLEANUP]" -ForegroundColor Yellow
foreach ($name in $uploaded) {
    try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$name" -Headers @{ "Authorization" = "Bearer $token" } -Method DELETE | Out-Null } catch {}
    Write-Host "  Deleted: $name" -ForegroundColor Gray
}

Write-Host "`n================================================================" -ForegroundColor Green
Write-Host "  COMPLETE" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
