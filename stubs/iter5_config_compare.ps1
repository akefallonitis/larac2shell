$ErrorActionPreference = "Continue"
Write-Output "=== MACHINE CONFIG COMPARISON ==="
Write-Output "Host: $env:COMPUTERNAME | Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Output "User: $(whoami) | PID: $PID"

# 1. Defender Protection Config
Write-Output "`n[DEFENDER_CONFIG]"
try {
    $prefs = Get-MpPreference -ErrorAction Stop
    Write-Output "  DisableRealtimeMonitoring: $($prefs.DisableRealtimeMonitoring)"
    Write-Output "  DisableBehaviorMonitoring: $($prefs.DisableBehaviorMonitoring)"
    Write-Output "  DisableIOAVProtection: $($prefs.DisableIOAVProtection)"
    Write-Output "  DisableScriptScanning: $($prefs.DisableScriptScanning)"
    Write-Output "  DisableBlockAtFirstSeen: $($prefs.DisableBlockAtFirstSeen)"
    Write-Output "  MAPSReporting: $($prefs.MAPSReporting)"
    Write-Output "  SubmitSamplesConsent: $($prefs.SubmitSamplesConsent)"
    Write-Output "  CloudBlockLevel: $($prefs.CloudBlockLevel)"
    Write-Output "  CloudExtendedTimeout: $($prefs.CloudExtendedTimeout)"
    Write-Output "  EnableControlledFolderAccess: $($prefs.EnableControlledFolderAccess)"
    Write-Output "  EnableNetworkProtection: $($prefs.EnableNetworkProtection)"
    Write-Output "  PUAProtection: $($prefs.PUAProtection)"
    Write-Output "  SignatureScheduleDay: $($prefs.SignatureScheduleDay)"
    Write-Output "  ExclusionPath: $($prefs.ExclusionPath -join '|')"
    Write-Output "  ExclusionProcess: $($prefs.ExclusionProcess -join '|')"
    Write-Output "  ExclusionExtension: $($prefs.ExclusionExtension -join '|')"
    Write-Output "  AttackSurfaceReductionRules_Ids: $($prefs.AttackSurfaceReductionRules_Ids -join '|')"
    Write-Output "  AttackSurfaceReductionRules_Actions: $($prefs.AttackSurfaceReductionRules_Actions -join '|')"
} catch { Write-Output "  ERROR: $_" }

# 2. Defender Status
Write-Output "`n[DEFENDER_STATUS]"
try {
    $status = Get-MpComputerStatus -ErrorAction Stop
    Write-Output "  AMRunning: $($status.AMRunning)"
    Write-Output "  AntispywareEnabled: $($status.AntispywareEnabled)"
    Write-Output "  AntivirusEnabled: $($status.AntivirusEnabled)"
    Write-Output "  BehaviorMonitorEnabled: $($status.BehaviorMonitorEnabled)"
    Write-Output "  IoavProtectionEnabled: $($status.IoavProtectionEnabled)"
    Write-Output "  NISEnabled: $($status.NISEnabled)"
    Write-Output "  OnAccessProtectionEnabled: $($status.OnAccessProtectionEnabled)"
    Write-Output "  RealTimeProtectionEnabled: $($status.RealTimeProtectionEnabled)"
    Write-Output "  TamperProtectionSource: $($status.TamperProtectionSource)"
    Write-Output "  IsTamperProtected: $($status.IsTamperProtected)"
    Write-Output "  AMEngineVersion: $($status.AMEngineVersion)"
    Write-Output "  AMProductVersion: $($status.AMProductVersion)"
    Write-Output "  AntispywareSignatureVersion: $($status.AntispywareSignatureVersion)"
    Write-Output "  AntivirusSignatureVersion: $($status.AntivirusSignatureVersion)"
    Write-Output "  NISEngineVersion: $($status.NISEngineVersion)"
    Write-Output "  NISSignatureVersion: $($status.NISSignatureVersion)"
    Write-Output "  FullScanAge: $($status.FullScanAge)"
    Write-Output "  QuickScanAge: $($status.QuickScanAge)"
    Write-Output "  DeviceControlPoliciesLastUpdated: $($status.DeviceControlPoliciesLastUpdated)"
} catch { Write-Output "  ERROR: $_" }

# 3. PPL + Privilege Context
Write-Output "`n[EXECUTION_CONTEXT]"
$pplCode = @"
using System;
using System.Runtime.InteropServices;
public class PPLCmp {
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, ref int val, int len, ref int retlen);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    public static string CheckPPL(int pid) {
        IntPtr h = (pid == 0) ? GetCurrentProcess() : OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return "HANDLE_FAIL";
        int ppl = 0, retlen = 0;
        int status = NtQueryInformationProcess(h, 61, ref ppl, 4, ref retlen);
        if (pid != 0) CloseHandle(h);
        byte raw = (byte)(ppl & 0xFF);
        return "NTSTATUS=0x" + status.ToString("X8") + " Raw=0x" + raw.ToString("X2");
    }
    public static string TestLSASS(int pid) {
        string r = "";
        uint[] flags = { 0x1000, 0x0400, 0x0010, 0x0020, 0x001FFFFF };
        string[] names = { "QUERY_LIMITED", "QUERY_INFO", "VM_READ", "VM_WRITE", "ALL_ACCESS" };
        for (int i = 0; i < flags.Length; i++) {
            IntPtr h = OpenProcess(flags[i], false, pid);
            int err = Marshal.GetLastWin32Error();
            r += names[i] + "=" + (h != IntPtr.Zero ? "OK" : "FAIL(" + err + ")") + " ";
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return r;
    }
}
"@
try {
    Add-Type -TypeDefinition $pplCode -Language CSharp
    Write-Output "  Self_PPL: $([PPLCmp]::CheckPPL(0))"
    $lsass = Get-Process lsass -ErrorAction Stop
    Write-Output "  LSASS_PPL(PID=$($lsass.Id)): $([PPLCmp]::CheckPPL($lsass.Id))"
    Write-Output "  LSASS_ACCESS: $([PPLCmp]::TestLSASS($lsass.Id))"
    $senseir = Get-Process SenseIR -ErrorAction SilentlyContinue
    if ($senseir) { Write-Output "  SenseIR_PPL(PID=$($senseir.Id)): $([PPLCmp]::CheckPPL($senseir.Id))" }
} catch { Write-Output "  PPL_ERROR: $_" }

# 4. Process Tree
Write-Output "`n[PROCESS_TREE]"
try {
    $myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
    Write-Output "  Self: PID=$PID $($myProc.Name)"
    $ppid = $myProc.ParentProcessId
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid"
    Write-Output "  Parent: PID=$ppid $($parent.Name) CMD=$($parent.CommandLine)"
    $gppid = $parent.ParentProcessId
    $gparent = Get-CimInstance Win32_Process -Filter "ProcessId=$gppid"
    Write-Output "  Grandparent: PID=$gppid $($gparent.Name)"
    $ggppid = $gparent.ParentProcessId
    $ggparent = Get-CimInstance Win32_Process -Filter "ProcessId=$ggppid" -ErrorAction SilentlyContinue
    if ($ggparent) { Write-Output "  GreatGP: PID=$ggppid $($ggparent.Name)" }
} catch { Write-Output "  ERROR: $_" }

# 5. Privilege dump
Write-Output "`n[PRIVILEGES]"
try {
    $privs = whoami /priv /fo csv | ConvertFrom-Csv
    $critical = @("SeDebugPrivilege", "SeTcbPrivilege", "SeAssignPrimaryTokenPrivilege",
                  "SeBackupPrivilege", "SeRestorePrivilege", "SeTakeOwnershipPrivilege",
                  "SeImpersonatePrivilege", "SeLoadDriverPrivilege", "SeSecurityPrivilege",
                  "SeSystemEnvironmentPrivilege")
    foreach ($c in $critical) {
        $match = $privs | Where-Object { $_.'Privilege Name' -eq $c }
        if ($match) { Write-Output "  $c = $($match.State)" }
        else { Write-Output "  $c = NOT_PRESENT" }
    }
    Write-Output "  TotalPrivileges: $($privs.Count)"
} catch { Write-Output "  ERROR: $_" }

# 6. ASR Rules detail
Write-Output "`n[ASR_RULES]"
try {
    $prefs = Get-MpPreference -ErrorAction Stop
    $asrIds = $prefs.AttackSurfaceReductionRules_Ids
    $asrActions = $prefs.AttackSurfaceReductionRules_Actions
    $asrNames = @{
        "56a863a9-875e-4185-98a7-b882c64b5ce5" = "Block abuse of exploited vulnerable signed drivers"
        "7674ba52-37eb-4a4f-a9a1-f0f9a1619a2c" = "Block Adobe Reader from creating child processes"
        "d4f940ab-401b-4efc-aadc-ad5f3c50688a" = "Block all Office applications from creating child processes"
        "9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2" = "Block credential stealing from Windows LSASS"
        "be9ba2d9-53ea-4cdc-84e5-9b1eeee46550" = "Block executable content from email and webmail"
        "01443614-cd74-433a-b99e-2ecdc07bfc25" = "Block executable files unless they meet criteria"
        "5beb7efe-fd9a-4556-801d-275e5ffc04cc" = "Block execution of potentially obfuscated scripts"
        "d3e037e1-3eb8-44c8-a917-57927947596d" = "Block JavaScript or VBScript from launching downloaded content"
        "3b576869-a4ec-4529-8536-b80a7769e899" = "Block Office from creating executable content"
        "75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84" = "Block Office from injecting code into other processes"
        "26190899-1602-49e8-8b27-eb1d0a1ce869" = "Block Office communication app from creating child processes"
        "e6db77e5-3df2-4cf1-b95a-636979351e5b" = "Block persistence through WMI event subscription"
        "d1e49aac-8f56-4280-b9ba-993a6d77406c" = "Block process creations originating from PSExec and WMI commands"
        "b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4" = "Block untrusted and unsigned processes from USB"
        "92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b" = "Block Win32 API calls from Office macros"
        "c1db55ab-c21a-4637-bb3f-a12568109d35" = "Use advanced protection against ransomware"
    }
    if ($asrIds) {
        for ($i = 0; $i -lt $asrIds.Count; $i++) {
            $id = $asrIds[$i]
            $action = if ($i -lt $asrActions.Count) { $asrActions[$i] } else { "?" }
            $actionName = switch ($action) { 0 { "Disabled" } 1 { "Block" } 2 { "Audit" } 6 { "Warn" } default { "Unknown($action)" } }
            $name = if ($asrNames.ContainsKey($id)) { $asrNames[$id] } else { $id }
            Write-Output "  [$actionName] $name"
        }
    } else {
        Write-Output "  NO ASR RULES CONFIGURED"
    }
} catch { Write-Output "  ERROR: $_" }

# 7. Windows version + build
Write-Output "`n[OS_INFO]"
Write-Output "  OSVersion: $([System.Environment]::OSVersion.VersionString)"
$build = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction SilentlyContinue)
Write-Output "  DisplayVersion: $($build.DisplayVersion)"
Write-Output "  CurrentBuild: $($build.CurrentBuild).$($build.UBR)"
Write-Output "  EditionID: $($build.EditionID)"
Write-Output "  ProductName: $($build.ProductName)"

# 8. MDE/ATP Config from registry
Write-Output "`n[MDE_REGISTRY]"
$paths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Windows Defender Exploit Guard\ASR"
)
foreach ($p in $paths) {
    if (Test-Path $p) {
        Write-Output "  [$p]"
        Get-ItemProperty $p -ErrorAction SilentlyContinue | ForEach-Object {
            $_.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" } | ForEach-Object {
                $val = "$($_.Value)"
                if ($val.Length -gt 80) { $val = $val.Substring(0,80) + "..." }
                Write-Output "    $($_.Name) = $val"
            }
        }
    }
}

# 9. SenseIR version + modules
Write-Output "`n[SENSEIR_INFO]"
try {
    $sir = Get-Process SenseIR -ErrorAction Stop
    Write-Output "  PID: $($sir.Id) | Path: $($sir.Path)"
    $fv = (Get-Item $sir.Path -ErrorAction SilentlyContinue).VersionInfo
    Write-Output "  FileVersion: $($fv.FileVersion)"
    Write-Output "  ProductVersion: $($fv.ProductVersion)"
    Write-Output "  OriginalFilename: $($fv.OriginalFilename)"
} catch { Write-Output "  NOT_FOUND: $_" }

# 10. MsSense version
Write-Output "`n[MSSENSE_INFO]"
try {
    $ms = Get-Process MsSense -ErrorAction Stop
    Write-Output "  PID: $($ms.Id) | Path: $($ms.Path)"
    $fv = (Get-Item $ms.Path -ErrorAction SilentlyContinue).VersionInfo
    Write-Output "  FileVersion: $($fv.FileVersion)"
    Write-Output "  ProductVersion: $($fv.ProductVersion)"
} catch { Write-Output "  NOT_FOUND: $_" }

# 11. Defender platform version
Write-Output "`n[DEFENDER_PLATFORM]"
try {
    $defPath = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe"
    if (Test-Path $defPath) {
        $fv = (Get-Item $defPath).VersionInfo
        Write-Output "  MpCmdRun: $($fv.FileVersion)"
    }
    $defPlatform = "$env:ProgramData\Microsoft\Windows Defender\Platform"
    if (Test-Path $defPlatform) {
        $latest = Get-ChildItem $defPlatform -Directory | Sort-Object Name -Descending | Select-Object -First 1
        Write-Output "  Platform: $($latest.Name)"
    }
} catch { Write-Output "  ERROR: $_" }

# 12. Language mode check (matches BH command line)
Write-Output "`n[LANGUAGE_MODE]"
Write-Output "  LanguageMode: $($ExecutionContext.SessionState.LanguageMode)"

# 13. Recent Defender threats (last 24h context)
Write-Output "`n[RECENT_THREATS]"
try {
    $threats = Get-MpThreatDetection -ErrorAction Stop | Select-Object -First 10
    foreach ($t in $threats) {
        Write-Output "  ThreatID=$($t.ThreatID) Initial=$($t.InitialDetectionTime) Action=$($t.ThreatStatusID) Process=$($t.ProcessName)"
    }
} catch { Write-Output "  ERROR: $_" }

Write-Output "`n=== CONFIG_COMPARE_DONE ==="
