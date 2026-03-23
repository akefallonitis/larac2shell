# ============================================================================
#   COMPREHENSIVE EXECUTION METHOD STRESS TEST
#   Tests ALL approaches to command execution via Official MDE API
#
#   Methods tested:
#     1. BARE      - Direct script upload+execute (no wrappers)
#     2. TRANSCRIPT - Script wrapped in Start-Transcript
#     3. ENV_SANITIZE - Script with environment sanitization
#     4. FULL      - Both transcript + env sanitization
#     5. B64_EXECUTOR - Pre-uploaded generic executor, commands via Args (Base64)
#     6. CMD_WRAPPER - Jon Glass style cmd.exe /c $args
#     7. ARGS_ESCAPE - Direct command via Args with PS escaping
#     8. KERNEL_ACCESS - Jon Glass fsutil kernel-level access test
#     9. PUTFILE_EXEC  - PutFile script to disk, RunScript by name (bypass library?)
#    10. TRANSCRIPT_READ - Read LR's native transcript files (side channel)
#    11. ARGS_FORBIDDEN - Test which "forbidden" chars actually get blocked
#    12. SCRIPTNAME_PATH - RunScript with absolute path instead of library name
# ============================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$MachineId = "0eb5275e814daed7bd60d139a48e9fed6bc61d56"  # ws4.ballpit.int
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = "Continue"

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  EXECUTION METHOD STRESS TEST" -ForegroundColor Cyan
Write-Host "  Testing 8 approaches via Official MDE API" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# ---- AUTH ----
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
Write-Host "[AUTH] Token acquired" -ForegroundColor Green

# ========================================================================
#  HELPER FUNCTIONS
# ========================================================================

function Upload-Script {
    param([string]$FileName, [string]$Content, [string]$Token)
    $tempFile = [System.IO.Path]::GetTempFileName()
    Set-Content -Path $tempFile -Value $Content -Encoding UTF8
    $authHeader = @{ "Authorization" = "Bearer $Token" }

    $uploaded = $false
    try {
        $boundary = [System.Guid]::NewGuid().ToString()
        $LF = "`r`n"
        $fileBytes = [System.IO.File]::ReadAllBytes($tempFile)
        $fileEnc = [System.Text.Encoding]::GetEncoding('ISO-8859-1').GetString($fileBytes)
        $bodyLines = @(
            "--$boundary",
            'Content-Disposition: form-data; name="HasParameters"', "", "false",
            "--$boundary",
            'Content-Disposition: form-data; name="OverrideIfExists"', "", "true",
            "--$boundary",
            "Content-Disposition: form-data; name=`"file`"; filename=`"$FileName`"",
            "Content-Type: application/octet-stream", "", $fileEnc,
            "--$boundary--"
        )
        $body = $bodyLines -join $LF
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Method Post -Headers $authHeader -ContentType "multipart/form-data; boundary=$boundary" -Body $body -UseBasicParsing -ErrorAction Stop
        if ($resp.Content -match '"sha256"') { $uploaded = $true }
    } catch {}

    if (-not $uploaded) {
        $curlArgs = @('-sS','-w',"`n%{http_code}",'-X','POST','-H',"Authorization: Bearer $Token",'-F','HasParameters=false','-F','OverrideIfExists=true','-F',"file=@$tempFile;filename=$FileName",'https://api.securitycenter.microsoft.com/api/libraryfiles')
        $curlOut = & curl.exe @curlArgs 2>&1
        $curlStr = $curlOut -join "`n"
        if ($curlStr -match '"sha256"') { $uploaded = $true }
    }
    Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
    return $uploaded
}

function Execute-AndWait {
    param([string]$MachineId, [hashtable]$CommandObj, [string]$Token, [int]$MaxWaitSec = 180)
    $authHeader = @{ "Authorization" = "Bearer $Token" }
    $jsonHeader = @{ "Authorization" = "Bearer $Token"; "Content-Type" = "application/json" }

    $execBody = $CommandObj | ConvertTo-Json -Depth 5
    $actionId = $null
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonHeader -Method POST -Body $execBody
        $actionId = $resp.id
    } catch {
        $errMsg = "$_"
        if ($errMsg -match "ActiveRequestAlreadyExists") {
            # Try to cancel existing
            if ($errMsg -match '"id":"([^"]+)"') {
                $existingId = $Matches[1]
                try {
                    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$existingId/cancel" -Headers $jsonHeader -Method POST -Body '{"Comment":"clearing for stress test"}' -ErrorAction Stop | Out-Null
                    Write-Host "    Cancelled existing action, waiting 15s..." -ForegroundColor Gray
                    Start-Sleep -Seconds 15
                    # Retry
                    $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonHeader -Method POST -Body $execBody
                    $actionId = $resp.id
                } catch {
                    return @{ Status = "BLOCKED"; Output = "ActiveRequestAlreadyExists - cancel failed: $_" }
                }
            } else {
                return @{ Status = "BLOCKED"; Output = "ActiveRequestAlreadyExists" }
            }
        } else {
            return @{ Status = "EXEC_FAILED"; Output = $errMsg }
        }
    }

    if (-not $actionId) { return @{ Status = "NO_ACTION_ID"; Output = "Failed to get action ID" } }

    # Wait for completion
    $iterations = [math]::Ceiling($MaxWaitSec / 3)
    for ($i = 1; $i -le $iterations; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $authHeader -Method GET
            if ($status.status -eq "Succeeded") {
                # Get output - try each command index
                $output = ""
                $cmdCount = $CommandObj.Commands.Count
                for ($idx = 0; $idx -lt $cmdCount; $idx++) {
                    try {
                        $dlUrl = "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=$idx)"
                        $dlResp = Invoke-RestMethod -Uri $dlUrl -Headers $authHeader -Method GET
                        if ($dlResp.value) {
                            $content = Invoke-WebRequest -Uri $dlResp.value -UseBasicParsing
                            $text = [System.Text.Encoding]::UTF8.GetString($content.Content)
                            try {
                                $json = $text | ConvertFrom-Json
                                if ($json.script_output) { $output += $json.script_output }
                                elseif ($json.script_errors) { $output += "ERRORS: $($json.script_errors)" }
                            } catch { $output += $text }
                        }
                    } catch {}
                }
                return @{ Status = "SUCCESS"; Output = $output }
            }
            elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
                $errInfo = ""
                if ($status.commands) {
                    foreach ($cmd in $status.commands) {
                        if ($cmd.errors -and $cmd.errors.Count -gt 0) {
                            $errInfo += ($cmd.errors -join "; ")
                        }
                    }
                }
                return @{ Status = $status.status; Output = "Action $($status.status): $errInfo" }
            }
        } catch {}
        $elapsed = $i * 3
        if (($i % 10) -eq 0) { Write-Host "    Waiting... ${elapsed}s" -ForegroundColor Gray }
    }
    return @{ Status = "TIMEOUT"; Output = "Timed out after ${MaxWaitSec}s" }
}

function Delete-Script {
    param([string]$FileName, [string]$Token)
    try {
        $authHeader = @{ "Authorization" = "Bearer $Token" }
        Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$FileName" -Headers $authHeader -Method DELETE -ErrorAction SilentlyContinue | Out-Null
    } catch {}
}

# ========================================================================
#  TEST PAYLOAD - same payload used by all methods to compare results
# ========================================================================

$testPayloadLines = @()
$testPayloadLines += '$ErrorActionPreference = "Continue"'
$testPayloadLines += 'Write-Output "=== EXECUTION METHOD TEST ==="'
$testPayloadLines += 'Write-Output "Time: $(Get-Date -Format ''yyyy-MM-dd HH:mm:ss'')"'
$testPayloadLines += 'Write-Output "Host: $env:COMPUTERNAME"'
$testPayloadLines += 'Write-Output "User: $(whoami)"'
$testPayloadLines += 'Write-Output "PID: $PID"'
$testPayloadLines += ''
$testPayloadLines += '# 1. Language Mode'
$testPayloadLines += 'Write-Output "[LANG] $($ExecutionContext.SessionState.LanguageMode)"'
$testPayloadLines += ''
$testPayloadLines += '# 2. __PSLockdownPolicy'
$testPayloadLines += '$lp = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy")'
$testPayloadLines += 'if ($lp) { Write-Output "[LOCKDOWN] $lp" } else { Write-Output "[LOCKDOWN] NOT_SET" }'
$testPayloadLines += ''
$testPayloadLines += '# 3. Add-Type test'
$testPayloadLines += 'try {'
$testPayloadLines += '    Add-Type -TypeDefinition "public class StressTestClass { public static string Check() { return System.DateTime.Now.ToString(); } }" -Language CSharp'
$testPayloadLines += '    $r = [StressTestClass]::Check()'
$testPayloadLines += '    Write-Output "[ADDTYPE] SUCCESS ($r)"'
$testPayloadLines += '} catch {'
$testPayloadLines += '    Write-Output "[ADDTYPE] FAILED ($_)"'
$testPayloadLines += '}'
$testPayloadLines += ''
$testPayloadLines += '# 4. P/Invoke test'
$testPayloadLines += 'try {'
$testPayloadLines += '    $pinvokeSig = @"'
$testPayloadLines += '[DllImport("kernel32.dll")]'
$testPayloadLines += 'public static extern uint GetCurrentProcessId();'
$testPayloadLines += '[DllImport("kernel32.dll")]'
$testPayloadLines += 'public static extern IntPtr GetCurrentProcess();'
$testPayloadLines += '"@'
$testPayloadLines += '    $k32 = Add-Type -MemberDefinition $pinvokeSig -Name "K32Stress" -Namespace "Test" -PassThru'
$testPayloadLines += '    $cpid = $k32::GetCurrentProcessId()'
$testPayloadLines += '    $hProc = $k32::GetCurrentProcess()'
$testPayloadLines += '    Write-Output "[PINVOKE] SUCCESS (PID=$cpid, Handle=$hProc)"'
$testPayloadLines += '} catch {'
$testPayloadLines += '    Write-Output "[PINVOKE] FAILED ($_)"'
$testPayloadLines += '}'
$testPayloadLines += ''
$testPayloadLines += '# 5. Privileges'
$testPayloadLines += 'try {'
$testPayloadLines += '    $privs = whoami /priv 2>&1 | Select-String "Se(Debug|Tcb|Impersonate)" | ForEach-Object { $_.Line.Trim() }'
$testPayloadLines += '    if ($privs) { Write-Output "[PRIVS] $($privs -join '' | '')" }'
$testPayloadLines += '    else { Write-Output "[PRIVS] NONE_FOUND" }'
$testPayloadLines += '} catch { Write-Output "[PRIVS] ERROR ($_)" }'
$testPayloadLines += ''
$testPayloadLines += '# 6. Process chain'
$testPayloadLines += 'try {'
$testPayloadLines += '    $proc = Get-WmiObject Win32_Process -Filter "ProcessId=$PID"'
$testPayloadLines += '    $parentPid = $proc.ParentProcessId'
$testPayloadLines += '    $parent = Get-WmiObject Win32_Process -Filter "ProcessId=$parentPid"'
$testPayloadLines += '    Write-Output "[CHAIN] $($proc.Name)(PID:$PID) <- $($parent.Name)(PID:$parentPid)"'
$testPayloadLines += '    $gpPid = $parent.ParentProcessId'
$testPayloadLines += '    $gp = Get-WmiObject Win32_Process -Filter "ProcessId=$gpPid"'
$testPayloadLines += '    if ($gp) { Write-Output "[CHAIN] <- $($gp.Name)(PID:$gpPid)" }'
$testPayloadLines += '} catch { Write-Output "[CHAIN] ERROR ($_)" }'
$testPayloadLines += ''
$testPayloadLines += '# 7. Kernel access test (Jon Glass technique)'
$testPayloadLines += 'try {'
$testPayloadLines += '    $fsutil = fsutil file queryextents C:\Windows\System32\config\SYSTEM 2>&1'
$testPayloadLines += '    if ($fsutil -match "VCN|Vcn|LCN|Lcn|extent") {'
$testPayloadLines += '        Write-Output "[KERNEL] fsutil SYSTEM hive: SUCCESS"'
$testPayloadLines += '    } else {'
$testPayloadLines += '        Write-Output "[KERNEL] fsutil SYSTEM hive: $($fsutil | Select-Object -First 1)"'
$testPayloadLines += '    }'
$testPayloadLines += '} catch { Write-Output "[KERNEL] ERROR ($_)" }'
$testPayloadLines += ''
$testPayloadLines += '# 8. Direct file read of locked files'
$testPayloadLines += 'try {'
$testPayloadLines += '    $sam = [System.IO.File]::ReadAllBytes("C:\Windows\System32\config\SAM") | Select-Object -First 4'
$testPayloadLines += '    Write-Output "[LOCKED_FILE] SAM read: SUCCESS (first 4 bytes: $($sam -join '',''))"'
$testPayloadLines += '} catch {'
$testPayloadLines += '    Write-Output "[LOCKED_FILE] SAM read: FAILED ($_)"'
$testPayloadLines += '}'
$testPayloadLines += ''
$testPayloadLines += '# 9. Environment variable count (shows if sanitized)'
$testPayloadLines += '$envCount = (Get-ChildItem env:).Count'
$testPayloadLines += 'Write-Output "[ENV_VARS] Count: $envCount"'
$testPayloadLines += ''
$testPayloadLines += '# 10. Transcript status'
$testPayloadLines += 'try {'
$testPayloadLines += '    $ts = (Get-Host).UI.RawUI'
$testPayloadLines += '    # Check if a transcript is already running'
$testPayloadLines += '    try { Stop-Transcript 2>&1 | Out-Null; Write-Output "[TRANSCRIPT] WAS_ACTIVE (LR native transcript)" } catch { Write-Output "[TRANSCRIPT] NOT_ACTIVE" }'
$testPayloadLines += '} catch { Write-Output "[TRANSCRIPT] CHECK_ERROR ($_)" }'
$testPayloadLines += ''
$testPayloadLines += 'Write-Output "=== DONE ==="'

$testPayload = $testPayloadLines -join "`r`n"

# ========================================================================
#  BUILD ALL SCRIPT VARIANTS
# ========================================================================

Write-Host "`n[BUILD] Creating script variants..." -ForegroundColor Yellow

$scripts = @{}

# --- METHOD 1: BARE ---
$scripts["st_bare.ps1"] = $testPayload

# --- METHOD 2: TRANSCRIPT WRAPPED ---
$transcriptLines = @()
$transcriptLines += '$tPath = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\st_transcript.txt"'
$transcriptLines += 'Start-Transcript -Path $tPath -Force | Out-Null'
$transcriptLines += $testPayload
$transcriptLines += 'Stop-Transcript | Out-Null'
$transcriptLines += 'Get-Content $tPath | Write-Output'
$transcriptLines += 'Remove-Item $tPath -Force -ErrorAction SilentlyContinue'
$scripts["st_transcript.ps1"] = $transcriptLines -join "`r`n"

# --- METHOD 3: ENV SANITIZE ---
$envLines = @()
$envLines += '# Environment Sanitization (from TranscriptEngine.ps1)'
$envLines += '$preserveVars = @("SystemRoot","SystemDrive","TEMP","TMP","ComSpec","Path","PROCESSOR_ARCHITECTURE","PSModulePath","PATHEXT")'
$envLines += 'Get-ChildItem env: | Where-Object { $preserveVars -notcontains $_.Name } | ForEach-Object {'
$envLines += '    Remove-Item "env:\$($_.Name)" -Force -ErrorAction SilentlyContinue'
$envLines += '}'
$envLines += $testPayload
$scripts["st_envsanitize.ps1"] = $envLines -join "`r`n"

# --- METHOD 4: FULL (Transcript + Env Sanitize) ---
$fullLines = @()
$fullLines += '# Environment Sanitization'
$fullLines += '$preserveVars = @("SystemRoot","SystemDrive","TEMP","TMP","ComSpec","Path","PROCESSOR_ARCHITECTURE","PSModulePath","PATHEXT")'
$fullLines += 'Get-ChildItem env: | Where-Object { $preserveVars -notcontains $_.Name } | ForEach-Object {'
$fullLines += '    Remove-Item "env:\$($_.Name)" -Force -ErrorAction SilentlyContinue'
$fullLines += '}'
$fullLines += '# Transcript wrapper'
$fullLines += '$tPath = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\st_full_transcript.txt"'
$fullLines += 'Start-Transcript -Path $tPath -Force | Out-Null'
$fullLines += $testPayload
$fullLines += 'Stop-Transcript | Out-Null'
$fullLines += 'Get-Content $tPath | Write-Output'
$fullLines += 'Remove-Item $tPath -Force -ErrorAction SilentlyContinue'
$scripts["st_full.ps1"] = $fullLines -join "`r`n"

# --- METHOD 5: B64 EXECUTOR (generic executor, commands via Args) ---
$b64ExecutorLines = @()
$b64ExecutorLines += '# Generic B64 Executor - decodes and runs Base64-encoded PowerShell from Args'
$b64ExecutorLines += 'param([Parameter(Position=0)][string]$EncodedCommand)'
$b64ExecutorLines += 'if (-not $EncodedCommand -and $args[0]) { $EncodedCommand = $args[0] }'
$b64ExecutorLines += '$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($EncodedCommand))'
$b64ExecutorLines += 'Invoke-Expression $decoded'
$scripts["st_b64exec.ps1"] = $b64ExecutorLines -join "`r`n"

# --- METHOD 6: CMD WRAPPER (Jon Glass style) ---
$cmdWrapperLines = @()
$cmdWrapperLines += '# Jon Glass cmd.exe wrapper - passes args to cmd.exe'
$cmdWrapperLines += 'param([Parameter(Position=0)][string]$Command)'
$cmdWrapperLines += 'if (-not $Command -and $args[0]) { $Command = $args[0] }'
$cmdWrapperLines += 'C:\windows\system32\cmd.exe /c $Command'
$scripts["st_cmdwrap.ps1"] = $cmdWrapperLines -join "`r`n"

# --- METHOD 7: ARGS ESCAPE - direct PS executor via Args ---
$argsExecLines = @()
$argsExecLines += '# Direct PowerShell executor - runs Args as scriptblock'
$argsExecLines += 'param([Parameter(Position=0)][string]$Code)'
$argsExecLines += 'if (-not $Code -and $args[0]) { $Code = $args[0] }'
$argsExecLines += '$sb = [ScriptBlock]::Create($Code)'
$argsExecLines += '& $sb'
$scripts["st_argsexec.ps1"] = $argsExecLines -join "`r`n"

# --- METHOD 8: KERNEL ACCESS (Jon Glass fsutil + more) ---
$kernelLines = @()
$kernelLines += '$ErrorActionPreference = "Continue"'
$kernelLines += 'Write-Output "=== KERNEL ACCESS TEST (Jon Glass) ==="'
$kernelLines += 'Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"'
$kernelLines += 'Write-Output ""'
$kernelLines += ''
$kernelLines += '# 1. fsutil queryextents on locked NTFS metadata'
$kernelLines += 'Write-Output "[TEST 1] fsutil file queryextents on NTFS metafiles"'
$kernelLines += '$targets = @('
$kernelLines += '    @{ Name = "$MFT"; Path = "C:\\\$MFT" },'
$kernelLines += '    @{ Name = "$LogFile"; Path = "C:\\\$LogFile" },'
$kernelLines += '    @{ Name = "SYSTEM hive"; Path = "C:\Windows\System32\config\SYSTEM" },'
$kernelLines += '    @{ Name = "SAM hive"; Path = "C:\Windows\System32\config\SAM" }'
$kernelLines += ')'
$kernelLines += 'foreach ($t in $targets) {'
$kernelLines += '    try {'
$kernelLines += '        $result = fsutil file queryextents $t.Path 2>&1'
$kernelLines += '        $first = ($result | Select-Object -First 1).ToString().Trim()'
$kernelLines += '        if ($result -match "VCN|Vcn") {'
$kernelLines += '            Write-Output "  $($t.Name): SUCCESS - $first"'
$kernelLines += '        } else {'
$kernelLines += '            Write-Output "  $($t.Name): $first"'
$kernelLines += '        }'
$kernelLines += '    } catch { Write-Output "  $($t.Name): ERROR - $_" }'
$kernelLines += '}'
$kernelLines += 'Write-Output ""'
$kernelLines += ''
$kernelLines += '# 2. Volume shadow copy access'
$kernelLines += 'Write-Output "[TEST 2] Volume Shadow Copies"'
$kernelLines += 'try {'
$kernelLines += '    $shadows = Get-WmiObject Win32_ShadowCopy -ErrorAction Stop'
$kernelLines += '    if ($shadows) {'
$kernelLines += '        Write-Output "  Shadows found: $($shadows.Count)"'
$kernelLines += '        $shadows | Select-Object -First 2 | ForEach-Object { Write-Output "    ID: $($_.ID) DevObj: $($_.DeviceObject)" }'
$kernelLines += '    } else { Write-Output "  No shadow copies found" }'
$kernelLines += '} catch { Write-Output "  ERROR: $_" }'
$kernelLines += 'Write-Output ""'
$kernelLines += ''
$kernelLines += '# 3. Raw disk access via CreateFile'
$kernelLines += 'Write-Output "[TEST 3] Add-Type for raw disk handle"'
$kernelLines += 'try {'
$kernelLines += '    $rawDiskType = @"'
$kernelLines += 'using System;'
$kernelLines += 'using System.Runtime.InteropServices;'
$kernelLines += 'public class RawDiskAccess {'
$kernelLines += '    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Auto)]'
$kernelLines += '    public static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);'
$kernelLines += '    [DllImport("kernel32.dll", SetLastError=true)]'
$kernelLines += '    public static extern bool CloseHandle(IntPtr hObject);'
$kernelLines += '    public static string TestDiskAccess() {'
$kernelLines += '        IntPtr h = CreateFile("\\\\\\\\.\\\\PhysicalDrive0", 0x80000000, 1|2, IntPtr.Zero, 3, 0, IntPtr.Zero);'
$kernelLines += '        if (h.ToInt64() != -1) { CloseHandle(h); return "SUCCESS - got handle to PhysicalDrive0"; }'
$kernelLines += '        else { return "FAILED - error " + Marshal.GetLastWin32Error(); }'
$kernelLines += '    }'
$kernelLines += '}'
$kernelLines += '"@'
$kernelLines += '    Add-Type -TypeDefinition $rawDiskType -Language CSharp'
$kernelLines += '    $result = [RawDiskAccess]::TestDiskAccess()'
$kernelLines += '    Write-Output "  Raw disk: $result"'
$kernelLines += '} catch { Write-Output "  Raw disk: ERROR - $_" }'
$kernelLines += 'Write-Output ""'
$kernelLines += ''
$kernelLines += '# 4. LSASS handle test'
$kernelLines += 'Write-Output "[TEST 4] LSASS handle via OpenProcess"'
$kernelLines += 'try {'
$kernelLines += '    $lsassHandleType = @"'
$kernelLines += 'using System;'
$kernelLines += 'using System.Runtime.InteropServices;'
$kernelLines += 'public class LsassTest {'
$kernelLines += '    [DllImport("kernel32.dll", SetLastError=true)]'
$kernelLines += '    public static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);'
$kernelLines += '    [DllImport("kernel32.dll", SetLastError=true)]'
$kernelLines += '    public static extern bool CloseHandle(IntPtr hObject);'
$kernelLines += '    public static string TryOpen(int pid) {'
$kernelLines += '        IntPtr h = OpenProcess(0x0400 | 0x0010, false, pid);'  # PROCESS_QUERY_INFORMATION | PROCESS_VM_READ
$kernelLines += '        if (h != IntPtr.Zero) { CloseHandle(h); return "SUCCESS (QUERY_INFO|VM_READ)"; }'
$kernelLines += '        int err = Marshal.GetLastWin32Error();'
$kernelLines += '        h = OpenProcess(0x1000, false, pid);'  # PROCESS_QUERY_LIMITED_INFORMATION
$kernelLines += '        if (h != IntPtr.Zero) { CloseHandle(h); return "PARTIAL (QUERY_LIMITED only, err=" + err + ")"; }'
$kernelLines += '        return "FAILED (err=" + err + ", limited_err=" + Marshal.GetLastWin32Error() + ")";'
$kernelLines += '    }'
$kernelLines += '}'
$kernelLines += '"@'
$kernelLines += '    Add-Type -TypeDefinition $lsassHandleType -Language CSharp'
$kernelLines += '    $lsass = Get-Process lsass -ErrorAction Stop'
$kernelLines += '    $result = [LsassTest]::TryOpen($lsass.Id)'
$kernelLines += '    Write-Output "  LSASS (PID $($lsass.Id)): $result"'
$kernelLines += '} catch { Write-Output "  LSASS: ERROR - $_" }'
$kernelLines += 'Write-Output ""'
$kernelLines += ''
$kernelLines += '# 5. SenseIR parent process access'
$kernelLines += 'Write-Output "[TEST 5] SenseIR parent access"'
$kernelLines += 'try {'
$kernelLines += '    $senseIR = Get-Process SenseIR -ErrorAction Stop'
$kernelLines += '    # Try to read SenseIR memory info'
$kernelLines += '    Write-Output "  SenseIR PID: $($senseIR.Id)"'
$kernelLines += '    Write-Output "  SenseIR Path: $($senseIR.Path)"'
$kernelLines += '    Write-Output "  SenseIR WorkingSet: $([math]::Round($senseIR.WorkingSet64/1MB, 2)) MB"'
$kernelLines += '    Write-Output "  SenseIR Handles: $($senseIR.HandleCount)"'
$kernelLines += '} catch { Write-Output "  SenseIR: $_" }'
$kernelLines += 'Write-Output ""'
$kernelLines += 'Write-Output "=== DONE ==="'

$scripts["st_kernel.ps1"] = $kernelLines -join "`r`n"

# --- METHOD 9: TRANSCRIPT READ - Read LR's native transcript files (side channel) ---
$transcriptReadLines = @()
$transcriptReadLines += '$ErrorActionPreference = "Continue"'
$transcriptReadLines += 'Write-Output "=== LR NATIVE TRANSCRIPT SIDE CHANNEL ==="'
$transcriptReadLines += ''
$transcriptReadLines += '# LR wraps scripts in Start-Transcript to PSScriptOutputs folder'
$transcriptReadLines += '# Can we read OTHER sessions transcripts? Data exfil channel?'
$transcriptReadLines += ''
$transcriptReadLines += '# 1. List transcript output directory'
$transcriptReadLines += '$outDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"'
$transcriptReadLines += 'Write-Output "[DIR] $outDir"'
$transcriptReadLines += 'if (Test-Path $outDir) {'
$transcriptReadLines += '    $files = Get-ChildItem $outDir -ErrorAction SilentlyContinue'
$transcriptReadLines += '    Write-Output "  Files: $($files.Count)"'
$transcriptReadLines += '    $files | Sort-Object LastWriteTime -Descending | Select-Object -First 5 | ForEach-Object {'
$transcriptReadLines += '        Write-Output "    $($_.Name) ($($_.Length) bytes, $($_.LastWriteTime))"'
$transcriptReadLines += '    }'
$transcriptReadLines += '} else { Write-Output "  DIR NOT FOUND" }'
$transcriptReadLines += ''
$transcriptReadLines += '# 2. List the Temp directory for other LR artifacts'
$transcriptReadLines += '$tempDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"'
$transcriptReadLines += 'Write-Output ""'
$transcriptReadLines += 'Write-Output "[TEMP DIR] $tempDir"'
$transcriptReadLines += 'if (Test-Path $tempDir) {'
$transcriptReadLines += '    Get-ChildItem $tempDir -ErrorAction SilentlyContinue | ForEach-Object {'
$transcriptReadLines += '        $type = if ($_.PSIsContainer) { "DIR " } else { "FILE" }'
$transcriptReadLines += '        Write-Output "  $type $($_.Name) ($($_.Length) bytes)"'
$transcriptReadLines += '    }'
$transcriptReadLines += '} else { Write-Output "  DIR NOT FOUND" }'
$transcriptReadLines += ''
$transcriptReadLines += '# 3. Try reading the CURRENT transcript (the one LR creates for THIS execution)'
$transcriptReadLines += 'Write-Output ""'
$transcriptReadLines += 'Write-Output "[CURRENT TRANSCRIPT]"'
$transcriptReadLines += 'try {'
$transcriptReadLines += '    # The current transcript path is in the PowerShell host'
$transcriptReadLines += '    # LR uses: Start-Transcript -Path PSScript_Transcript_{GUID}.txt'
$transcriptReadLines += '    # We can find it by looking for recently created transcript files'
$transcriptReadLines += '    $recentTranscripts = Get-ChildItem "$outDir\PSScript_Transcript_*" -ErrorAction SilentlyContinue | Sort-Object CreationTime -Descending | Select-Object -First 3'
$transcriptReadLines += '    foreach ($t in $recentTranscripts) {'
$transcriptReadLines += '        Write-Output "  File: $($t.Name)"'
$transcriptReadLines += '        Write-Output "  Created: $($t.CreationTime)"'
$transcriptReadLines += '        try {'
$transcriptReadLines += '            $content = Get-Content $t.FullName -ErrorAction Stop | Select-Object -First 10'
$transcriptReadLines += '            $content | ForEach-Object { Write-Output "    | $_" }'
$transcriptReadLines += '        } catch { Write-Output "    LOCKED/UNREADABLE: $_" }'
$transcriptReadLines += '        Write-Output ""'
$transcriptReadLines += '    }'
$transcriptReadLines += '} catch { Write-Output "  ERROR: $_" }'
$transcriptReadLines += ''
$transcriptReadLines += '# 4. Downloads folder - the LaraC2 C2 channel'
$transcriptReadLines += '$dlDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"'
$transcriptReadLines += 'Write-Output "[DOWNLOADS DIR] $dlDir"'
$transcriptReadLines += 'if (Test-Path $dlDir) {'
$transcriptReadLines += '    $dlFiles = Get-ChildItem $dlDir -ErrorAction SilentlyContinue'
$transcriptReadLines += '    Write-Output "  Files: $($dlFiles.Count)"'
$transcriptReadLines += '    $dlFiles | Select-Object -First 5 | ForEach-Object {'
$transcriptReadLines += '        Write-Output "    $($_.Name) ($($_.Length) bytes)"'
$transcriptReadLines += '    }'
$transcriptReadLines += '} else { Write-Output "  DIR NOT FOUND" }'
$transcriptReadLines += ''
$transcriptReadLines += '# 5. Can we WRITE to the transcript directory?'
$transcriptReadLines += 'Write-Output ""'
$transcriptReadLines += 'Write-Output "[WRITE TEST]"'
$transcriptReadLines += 'try {'
$transcriptReadLines += '    $testFile = "$outDir\test_write_$(Get-Random).txt"'
$transcriptReadLines += '    "test" | Set-Content $testFile -ErrorAction Stop'
$transcriptReadLines += '    Write-Output "  Write to PSScriptOutputs: SUCCESS"'
$transcriptReadLines += '    Remove-Item $testFile -Force -ErrorAction SilentlyContinue'
$transcriptReadLines += '} catch { Write-Output "  Write to PSScriptOutputs: FAILED ($_)" }'
$transcriptReadLines += 'try {'
$transcriptReadLines += '    $testFile2 = "$dlDir\test_write_$(Get-Random).txt"'
$transcriptReadLines += '    "test" | Set-Content $testFile2 -ErrorAction Stop'
$transcriptReadLines += '    Write-Output "  Write to Downloads: SUCCESS"'
$transcriptReadLines += '    Remove-Item $testFile2 -Force -ErrorAction SilentlyContinue'
$transcriptReadLines += '} catch { Write-Output "  Write to Downloads: FAILED ($_)" }'
$transcriptReadLines += ''
$transcriptReadLines += 'Write-Output "=== DONE ==="'
$scripts["st_transcriptread.ps1"] = $transcriptReadLines -join "`r`n"

# --- METHOD 10: ARGS FORBIDDEN CHARS TEST ---
$argsForbiddenLines = @()
$argsForbiddenLines += '# Tests which "forbidden" characters actually get blocked in Args'
$argsForbiddenLines += '# API docs say forbidden: ; & | ! $'
$argsForbiddenLines += '# This script receives the test string and reports what arrived'
$argsForbiddenLines += 'param([Parameter(Position=0)][string]$TestInput)'
$argsForbiddenLines += 'if (-not $TestInput -and $args[0]) { $TestInput = $args[0] }'
$argsForbiddenLines += 'Write-Output "=== ARGS FORBIDDEN CHARS TEST ==="'
$argsForbiddenLines += 'Write-Output "Received length: $($TestInput.Length)"'
$argsForbiddenLines += 'Write-Output "Received value: $TestInput"'
$argsForbiddenLines += 'Write-Output "Char dump:"'
$argsForbiddenLines += 'for ($i = 0; $i -lt [Math]::Min($TestInput.Length, 200); $i++) {'
$argsForbiddenLines += '    $c = $TestInput[$i]'
$argsForbiddenLines += '    Write-Output "  [$i] char=$c ord=$([int]$c)"'
$argsForbiddenLines += '}'
$argsForbiddenLines += '# Try executing the received content'
$argsForbiddenLines += 'Write-Output ""'
$argsForbiddenLines += 'Write-Output "Attempting execution:"'
$argsForbiddenLines += 'try {'
$argsForbiddenLines += '    $sb = [ScriptBlock]::Create($TestInput)'
$argsForbiddenLines += '    $result = & $sb'
$argsForbiddenLines += '    Write-Output "  Result: $result"'
$argsForbiddenLines += '} catch { Write-Output "  Exec error: $_" }'
$argsForbiddenLines += 'Write-Output "=== DONE ==="'
$scripts["st_argsforbidden.ps1"] = $argsForbiddenLines -join "`r`n"

# --- METHOD 11: PUTFILE + RUNSCRIPT CHAIN (single API call) ---
# PutFile drops file to working dir, RunScript can maybe run it?
$putfilePayloadLines = @()
$putfilePayloadLines += 'Write-Output "=== PUTFILE CHAIN TEST ==="'
$putfilePayloadLines += 'Write-Output "This script was deployed via PutFile then executed via RunScript"'
$putfilePayloadLines += 'Write-Output "Host: $env:COMPUTERNAME | User: $(whoami)"'
$putfilePayloadLines += 'Write-Output "[LANG] $($ExecutionContext.SessionState.LanguageMode)"'
$putfilePayloadLines += 'try {'
$putfilePayloadLines += '    Add-Type -TypeDefinition "public class PutFileTest { public static string Check() { return System.DateTime.Now.ToString(); } }" -Language CSharp'
$putfilePayloadLines += '    Write-Output "[ADDTYPE] SUCCESS"'
$putfilePayloadLines += '} catch { Write-Output "[ADDTYPE] FAILED ($_)" }'
$putfilePayloadLines += ''
$putfilePayloadLines += '# Check the LR working directory for PutFile artifacts'
$putfilePayloadLines += '$workDirs = @('
$putfilePayloadLines += '    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",'
$putfilePayloadLines += '    "$env:SystemDrive\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",'
$putfilePayloadLines += '    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"'
$putfilePayloadLines += ')'
$putfilePayloadLines += 'foreach ($d in $workDirs) {'
$putfilePayloadLines += '    if (Test-Path $d) {'
$putfilePayloadLines += '        Write-Output "[WORKDIR] $d"'
$putfilePayloadLines += '        Get-ChildItem $d | Select-Object -First 10 | ForEach-Object {'
$putfilePayloadLines += '            Write-Output "  $($_.Name) ($($_.Length)b)"'
$putfilePayloadLines += '        }'
$putfilePayloadLines += '    }'
$putfilePayloadLines += '}'
$putfilePayloadLines += 'Write-Output "=== DONE ==="'
# This is the script that gets uploaded to library - it runs AFTER putfile deploys a payload
$scripts["st_putfilerun.ps1"] = $putfilePayloadLines -join "`r`n"

# Also need a small payload file to deploy via PutFile
$putfileDeployContent = 'Write-Output "PUTFILE_DEPLOYED_PAYLOAD_EXECUTED"'
$scripts["st_putfile_payload.ps1"] = $putfileDeployContent

# --- METHOD 12: RUNSCRIPT WITH VARIOUS SCRIPTNAME VALUES ---
# Test if ScriptName accepts paths, wildcards, or other creative values
# This is tested at execution time, not via a separate script

# ========================================================================
#  UPLOAD ALL SCRIPTS
# ========================================================================

Write-Host "`n[UPLOAD] Uploading $($scripts.Count) script variants..." -ForegroundColor Yellow

$uploadedScripts = @()
foreach ($kv in $scripts.GetEnumerator()) {
    $ok = Upload-Script -FileName $kv.Key -Content $kv.Value -Token $token
    if ($ok) {
        Write-Host "  OK: $($kv.Key)" -ForegroundColor Green
        $uploadedScripts += $kv.Key
    } else {
        Write-Host "  FAIL: $($kv.Key)" -ForegroundColor Red
    }
}

Write-Host "`n  Uploaded $($uploadedScripts.Count)/$($scripts.Count) scripts" -ForegroundColor Cyan

# ========================================================================
#  EXECUTE TESTS
# ========================================================================

$results = @{}

# --- TEST 1: BARE ---
Write-Host "`n[TEST 1/12] BARE - Direct script, no wrappers" -ForegroundColor Yellow
$cmd1 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_bare.ps1" }) }); Comment = "BARE test" }
$results["01_BARE"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd1 -Token $token
Write-Host "  Status: $($results['1_BARE'].Status)" -ForegroundColor $(if ($results['1_BARE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 2: TRANSCRIPT ---
Write-Host "[TEST 2/12] TRANSCRIPT - Start-Transcript wrapper" -ForegroundColor Yellow
$cmd2 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_transcript.ps1" }) }); Comment = "TRANSCRIPT test" }
$results["02_TRANSCRIPT"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd2 -Token $token
Write-Host "  Status: $($results['2_TRANSCRIPT'].Status)" -ForegroundColor $(if ($results['2_TRANSCRIPT'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 3: ENV_SANITIZE ---
Write-Host "[TEST 3/12] ENV_SANITIZE - Environment sanitization only" -ForegroundColor Yellow
$cmd3 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_envsanitize.ps1" }) }); Comment = "ENV_SANITIZE test" }
$results["03_ENV_SANITIZE"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd3 -Token $token
Write-Host "  Status: $($results['3_ENV_SANITIZE'].Status)" -ForegroundColor $(if ($results['3_ENV_SANITIZE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 4: FULL ---
Write-Host "[TEST 4/12] FULL - Transcript + Env Sanitize" -ForegroundColor Yellow
$cmd4 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_full.ps1" }) }); Comment = "FULL test" }
$results["04_FULL"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd4 -Token $token
Write-Host "  Status: $($results['4_FULL'].Status)" -ForegroundColor $(if ($results['4_FULL'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 5: B64 EXECUTOR ---
Write-Host "[TEST 5/12] B64_EXECUTOR - Base64-encoded command via Args" -ForegroundColor Yellow
# Encode the test payload as Base64 Unicode
$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($testPayload))
$cmd5 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_b64exec.ps1" }, @{ key = "Args"; value = $b64Payload }) }); Comment = "B64_EXEC test" }
$results["05_B64_EXEC"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd5 -Token $token
Write-Host "  Status: $($results['5_B64_EXEC'].Status)" -ForegroundColor $(if ($results['5_B64_EXEC'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 6: CMD WRAPPER ---
Write-Host "[TEST 6/12] CMD_WRAPPER - Jon Glass cmd.exe /c via Args" -ForegroundColor Yellow
$cmd6 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_cmdwrap.ps1" }, @{ key = "Args"; value = "whoami /priv" }) }); Comment = "CMD_WRAP test" }
$results["06_CMD_WRAP"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd6 -Token $token
Write-Host "  Status: $($results['6_CMD_WRAP'].Status)" -ForegroundColor $(if ($results['6_CMD_WRAP'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 7: ARGS ESCAPE ---
Write-Host "[TEST 7/12] ARGS_ESCAPE - Direct PS command via Args (testing forbidden chars)" -ForegroundColor Yellow
# Note: Forbidden chars in Args: ; & | ! $
# So we test a simple command that avoids these
$argsCmd = "Get-Process -Name lsass -ErrorAction SilentlyContinue | Format-List Id,ProcessName,WorkingSet64"
# Wait - | is forbidden! Let's test what actually gets blocked
$argsCmdSafe = "Write-Output (Get-Process -Name lsass).Id"
# $ is also forbidden! Try even simpler
$argsCmdMinimal = "whoami /priv"
$cmd7 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsexec.ps1" }, @{ key = "Args"; value = $argsCmdMinimal }) }); Comment = "ARGS_ESCAPE test" }
$results["07_ARGS_ESCAPE"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd7 -Token $token
Write-Host "  Status: $($results['7_ARGS_ESCAPE'].Status)" -ForegroundColor $(if ($results['7_ARGS_ESCAPE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 8: KERNEL ACCESS ---
Write-Host "[TEST 8/12] KERNEL_ACCESS - Jon Glass kernel-level access + LSASS" -ForegroundColor Yellow
$cmd8 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_kernel.ps1" }) }); Comment = "KERNEL_ACCESS test" }
$results["08_KERNEL"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd8 -Token $token
Write-Host "  Status: $($results['08_KERNEL'].Status)" -ForegroundColor $(if ($results['08_KERNEL'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 9: TRANSCRIPT READ (side channel) ---
Write-Host "[TEST 9/12] TRANSCRIPT_READ - Read LR native transcripts" -ForegroundColor Yellow
$cmd9 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_transcriptread.ps1" }) }); Comment = "TRANSCRIPT_READ test" }
$results["09_TRANSCRIPT_READ"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd9 -Token $token
Write-Host "  Status: $($results['09_TRANSCRIPT_READ'].Status)" -ForegroundColor $(if ($results['09_TRANSCRIPT_READ'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 10: ARGS FORBIDDEN CHARS ---
Write-Host "[TEST 10/12] ARGS_FORBIDDEN - Test which chars get blocked" -ForegroundColor Yellow
# Test strings with "forbidden" chars: ; & | ! $
# Sending each one individually to see what arrives
$forbiddenTests = @(
    @{ Name = "semicolon"; Value = "echo hello ; echo world" },
    @{ Name = "ampersand"; Value = "echo hello & echo world" },
    @{ Name = "pipe"; Value = "Get-Process | Select Name" },
    @{ Name = "dollar"; Value = 'Write-Output $env:COMPUTERNAME' },
    @{ Name = "exclamation"; Value = "echo hello! world" },
    @{ Name = "backtick_dollar"; Value = 'Write-Output `$env:COMPUTERNAME' },
    @{ Name = "clean_b64"; Value = "V3JpdGUtT3V0cHV0ICdIRUxMTyBGUk9NIEJBU0U2NCc=" }
)
# Test the first one with forbidden chars to see what API does
$cmd10 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = $forbiddenTests[0].Value }) }); Comment = "FORBIDDEN test: $($forbiddenTests[0].Name)" }
$results["10_FORBIDDEN_SEMI"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd10 -Token $token
Write-Host "  Status: $($results['10_FORBIDDEN_SEMI'].Status)" -ForegroundColor $(if ($results['10_FORBIDDEN_SEMI'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# Test pipe char
$cmd10b = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = $forbiddenTests[2].Value }) }); Comment = "FORBIDDEN test: pipe" }
$results["10b_FORBIDDEN_PIPE"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd10b -Token $token
Write-Host "  Status (pipe): $($results['10b_FORBIDDEN_PIPE'].Status)" -ForegroundColor $(if ($results['10b_FORBIDDEN_PIPE'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# Test dollar sign
$cmd10c = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_argsforbidden.ps1" }, @{ key = "Args"; value = $forbiddenTests[3].Value }) }); Comment = "FORBIDDEN test: dollar" }
$results["10c_FORBIDDEN_DOLLAR"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd10c -Token $token
Write-Host "  Status (dollar): $($results['10c_FORBIDDEN_DOLLAR'].Status)" -ForegroundColor $(if ($results['10c_FORBIDDEN_DOLLAR'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 11: PUTFILE + RUNSCRIPT CHAIN ---
Write-Host "[TEST 11/12] PUTFILE_CHAIN - PutFile + RunScript in single API call" -ForegroundColor Yellow
$cmd11 = @{
    Commands = @(
        @{ type = "PutFile"; params = @(@{ key = "FileName"; value = "st_putfile_payload.ps1" }) },
        @{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = "st_putfilerun.ps1" }) }
    )
    Comment = "PUTFILE_CHAIN test"
}
$results["11_PUTFILE_CHAIN"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd11 -Token $token
Write-Host "  Status: $($results['11_PUTFILE_CHAIN'].Status)" -ForegroundColor $(if ($results['11_PUTFILE_CHAIN'].Status -eq 'SUCCESS') { 'Green' } else { 'Red' })
Start-Sleep -Seconds 8

# --- TEST 12: CREATIVE SCRIPTNAME VALUES ---
Write-Host "[TEST 12/12] SCRIPTNAME_PATH - Test if ScriptName accepts path traversal" -ForegroundColor Yellow
# Test: Can we use an absolute path as ScriptName? A relative path? A UNC path?
$creativeNames = @(
    @{ Name = "relative_path"; Value = "..\st_bare.ps1" },
    @{ Name = "absolute_path"; Value = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\st_putfile_payload.ps1" }
)
foreach ($cn in $creativeNames) {
    Write-Host "  Testing ScriptName='$($cn.Name)'..." -ForegroundColor Gray
    $cmd12 = @{ Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = $cn.Value }) }); Comment = "SCRIPTNAME test: $($cn.Name)" }
    $results["12_SCRIPTNAME_$($cn.Name)"] = Execute-AndWait -MachineId $MachineId -CommandObj $cmd12 -Token $token -MaxWaitSec 60
    $status = $results["12_SCRIPTNAME_$($cn.Name)"].Status
    Write-Host "    $($cn.Name): $status" -ForegroundColor $(if ($status -eq 'SUCCESS') { 'Green' } else { 'Yellow' })
    Start-Sleep -Seconds 8
}

# ========================================================================
#  RESULTS COMPARISON
# ========================================================================

Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  RESULTS COMPARISON" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green

foreach ($kv in ($results.GetEnumerator() | Sort-Object Name)) {
    Write-Host ""
    Write-Host "--- $($kv.Key) ---" -ForegroundColor Cyan
    Write-Host "  Status: $($kv.Value.Status)" -ForegroundColor $(if ($kv.Value.Status -eq 'SUCCESS') { 'Green' } else { 'Red' })

    if ($kv.Value.Status -eq "SUCCESS" -and $kv.Value.Output) {
        $out = $kv.Value.Output

        # Extract key metrics
        $lang = "?"; if ($out -match "\[LANG\]\s+(\S+)") { $lang = $Matches[1] }
        $lock = "?"; if ($out -match "\[LOCKDOWN\]\s+(\S+)") { $lock = $Matches[1] }
        $addtype = "?"; if ($out -match "\[ADDTYPE\]\s+(\S+)") { $addtype = $Matches[1] }
        $pinvoke = "?"; if ($out -match "\[PINVOKE\]\s+(\S+)") { $pinvoke = $Matches[1] }
        $envCount = "?"; if ($out -match "\[ENV_VARS\]\s+Count:\s+(\d+)") { $envCount = $Matches[1] }
        $transcript = "?"; if ($out -match "\[TRANSCRIPT\]\s+(.+)") { $transcript = $Matches[1].Trim() }
        $kernel = "?"; if ($out -match "\[KERNEL\]\s+(.+)") { $kernel = $Matches[1].Trim() }

        Write-Host "  Language:    $lang"
        Write-Host "  Lockdown:    $lock"
        Write-Host "  Add-Type:    $addtype"
        Write-Host "  P/Invoke:    $pinvoke"
        Write-Host "  Env Vars:    $envCount"
        Write-Host "  Transcript:  $transcript"
        if ($kernel -ne "?") { Write-Host "  Kernel:      $kernel" }
    } else {
        # Show raw output for debugging
        $rawOut = $kv.Value.Output
        if ($rawOut.Length -gt 300) { $rawOut = $rawOut.Substring(0, 300) + "..." }
        Write-Host "  Output: $rawOut" -ForegroundColor Gray
    }
}

# Detailed output dump for Methods 6-8 (which have different output format)
Write-Host ""
Write-Host "================================================================" -ForegroundColor Yellow
Write-Host "  DETAILED OUTPUT (Methods 6-8)" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Yellow

foreach ($key in @("06_CMD_WRAP", "07_ARGS_ESCAPE", "08_KERNEL", "09_TRANSCRIPT_READ", "10_FORBIDDEN_SEMI", "10b_FORBIDDEN_PIPE", "10c_FORBIDDEN_DOLLAR", "11_PUTFILE_CHAIN")) {
    if ($results.ContainsKey($key) -and $results[$key].Status -eq "SUCCESS") {
        Write-Host "`n--- $key ---" -ForegroundColor Cyan
        $outLines = $results[$key].Output -split "`n" | Select-Object -First 50
        foreach ($line in $outLines) {
            Write-Host "  $($line.TrimEnd())" -ForegroundColor White
        }
    }
}

# ========================================================================
#  COMPARISON TABLE
# ========================================================================

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  COMPARISON TABLE" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host ("{0,-18} {1,-10} {2,-10} {3,-10} {4,-10} {5,-6} {6,-12}" -f "METHOD", "STATUS", "LANG", "ADDTYPE", "PINVOKE", "ENVS", "TRANSCRIPT")
Write-Host ("{0,-18} {1,-10} {2,-10} {3,-10} {4,-10} {5,-6} {6,-12}" -f "------", "------", "----", "-------", "-------", "----", "----------")

foreach ($kv in ($results.GetEnumerator() | Sort-Object Name)) {
    $s = $kv.Value.Status
    $out = $kv.Value.Output
    $lang = "?"; if ($out -match "\[LANG\]\s+(\S+)") { $lang = $Matches[1] }
    $addtype = "?"; if ($out -match "\[ADDTYPE\]\s+(\S+)") { $addtype = $Matches[1] }
    $pinvoke = "?"; if ($out -match "\[PINVOKE\]\s+(\S+)") { $pinvoke = $Matches[1] }
    $envC = "?"; if ($out -match "\[ENV_VARS\]\s+Count:\s+(\d+)") { $envC = $Matches[1] }
    $ts = "?"; if ($out -match "\[TRANSCRIPT\]\s+(.+)") { $ts = $Matches[1].Trim() }
    # Truncate for table
    if ($ts.Length -gt 10) { $ts = $ts.Substring(0,10) + ".." }

    Write-Host ("{0,-18} {1,-10} {2,-10} {3,-10} {4,-10} {5,-6} {6,-12}" -f $kv.Key, $s, $lang, $addtype, $pinvoke, $envC, $ts)
}

# ========================================================================
#  CLEANUP
# ========================================================================

Write-Host "`n[CLEANUP] Removing uploaded scripts..." -ForegroundColor Yellow
foreach ($name in $uploadedScripts) {
    Delete-Script -FileName $name -Token $token
    Write-Host "  Deleted: $name" -ForegroundColor Gray
}

Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  STRESS TEST COMPLETE" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
