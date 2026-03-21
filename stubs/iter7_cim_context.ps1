$ErrorActionPreference = "Continue"
Write-Output "=== CIM/WMI CONTEXT VERIFICATION ==="
Write-Output "Host: $env:COMPUTERNAME | Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | User: $(whoami)"
Write-Output "PID: $PID"

# 1. CIM Process Tree - walk up from self
Write-Output "`n[CIM_PROCESS_TREE]"
try {
    $myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
    Write-Output "  SELF: PID=$($myProc.ProcessId) Name=$($myProc.Name) CMD=$($myProc.CommandLine.Substring(0,[Math]::Min(120,$myProc.CommandLine.Length)))..."
    $parentPid = $myProc.ParentProcessId
    $depth = 0
    while ($parentPid -and $parentPid -ne 0 -and $depth -lt 6) {
        $depth++
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$parentPid" -ErrorAction SilentlyContinue
        if (-not $parent) { Write-Output "  $('  '*$depth)PARENT_${depth}= PID=$parentPid (NOT FOUND)"; break }
        $cmdSnip = if ($parent.CommandLine) { $parent.CommandLine.Substring(0,[Math]::Min(120,$parent.CommandLine.Length)) } else { "N/A" }
        Write-Output "  $('  '*$depth)PARENT_${depth}= PID=$($parent.ProcessId) Name=$($parent.Name) CMD=$cmdSnip..."
        $parentPid = $parent.ParentProcessId
    }
} catch { Write-Output "  ERROR: $_" }

# 2. CIM Owner of our process
Write-Output "`n[CIM_PROCESS_OWNER]"
try {
    $owner = Invoke-CimMethod -InputObject $myProc -MethodName GetOwner
    Write-Output "  Domain=$($owner.Domain) User=$($owner.User) RetVal=$($owner.ReturnValue)"
} catch { Write-Output "  ERROR: $_" }

# 3. CIM Session/Logon info
Write-Output "`n[CIM_LOGON]"
try {
    $sessions = Get-CimInstance Win32_LogonSession | Where-Object { $_.LogonType -eq 0 -or $_.LogonType -eq 3 -or $_.LogonType -eq 5 -or $_.LogonType -eq 10 } | Select-Object -First 5
    foreach ($s in $sessions) {
        $users = Get-CimAssociatedInstance -InputObject $s -ResultClassName Win32_UserAccount -ErrorAction SilentlyContinue
        $uname = if ($users) { $users.Name } else { "SYSTEM" }
        Write-Output "  Type=$($s.LogonType) ID=$($s.LogonId) User=$uname Start=$($s.StartTime)"
    }
} catch { Write-Output "  ERROR: $_" }

# 4. All Sense* processes via CIM with full details
Write-Output "`n[CIM_SENSE_PROCESSES]"
try {
    $senseProcs = Get-CimInstance Win32_Process | Where-Object { $_.Name -match "Sense|MsSense|SenseIR" }
    foreach ($sp in $senseProcs) {
        $spOwner = Invoke-CimMethod -InputObject $sp -MethodName GetOwner -ErrorAction SilentlyContinue
        Write-Output "  $($sp.Name) PID=$($sp.ProcessId) PPID=$($sp.ParentProcessId) Owner=$($spOwner.Domain)\$($spOwner.User) Handles=$($sp.HandleCount) Threads=$($sp.ThreadCount) WS=$([math]::Round($sp.WorkingSetSize/1MB,1))MB"
    }
} catch { Write-Output "  ERROR: $_" }

# 5. CIM Services - MDE related
Write-Output "`n[CIM_SERVICES]"
try {
    $svcs = Get-CimInstance Win32_Service | Where-Object { $_.Name -match "Sense|WinDefend|WdNisSvc|mpssvc" }
    foreach ($svc in $svcs) {
        Write-Output "  $($svc.Name): State=$($svc.State) Start=$($svc.StartMode) PID=$($svc.ProcessId) Path=$($svc.PathName)"
    }
} catch { Write-Output "  ERROR: $_" }

# 6. OS Info via CIM
Write-Output "`n[CIM_OS]"
try {
    $os = Get-CimInstance Win32_OperatingSystem
    Write-Output "  Caption=$($os.Caption) Build=$($os.BuildNumber) Version=$($os.Version)"
    Write-Output "  Arch=$($os.OSArchitecture) InstallDate=$($os.InstallDate) LastBoot=$($os.LastBootUpTime)"
    Write-Output "  FreePhysMem=$([math]::Round($os.FreePhysicalMemory/1MB,1))GB TotalPhysMem=$([math]::Round($os.TotalVisibleMemorySize/1MB,1))GB"
} catch { Write-Output "  ERROR: $_" }

# 7. Integrity Level via token
Write-Output "`n[INTEGRITY_LEVEL]"
try {
    $wi = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    Write-Output "  Name=$($wi.Name) AuthType=$($wi.AuthenticationType)"
    Write-Output "  IsSystem=$($wi.IsSystem) IsAuthenticated=$($wi.IsAuthenticated)"
    Write-Output "  ImpersonationLevel=$($wi.ImpersonationLevel)"
    $groups = $wi.Groups | ForEach-Object {
        try { $_.Translate([System.Security.Principal.NTAccount]).Value } catch { $_.Value }
    }
    $integrityGroup = $groups | Where-Object { $_ -match "Mandatory Label" }
    Write-Output "  IntegrityLabel=$integrityGroup"
    $isAdmin = $groups | Where-Object { $_ -eq "BUILTIN\Administrators" }
    Write-Output "  IsAdmin=$([bool]$isAdmin)"
    Write-Output "  GroupCount=$($groups.Count)"
    # Show first 10 groups
    $groups | Select-Object -First 10 | ForEach-Object { Write-Output "    GRP: $_" }
} catch { Write-Output "  ERROR: $_" }

# 8. Privilege enumeration via whoami
Write-Output "`n[PRIVILEGES]"
try {
    $privs = whoami /priv 2>&1
    $enabled = ($privs | Select-String "Enabled" | Measure-Object).Count
    $disabled = ($privs | Select-String "Disabled" | Measure-Object).Count
    Write-Output "  Enabled=$enabled Disabled=$disabled Total=$($enabled+$disabled)"
    $privs | Select-String "Enabled" | ForEach-Object { Write-Output "  $_" }
} catch { Write-Output "  ERROR: $_" }

# 9. Defender Status via CIM
Write-Output "`n[DEFENDER_STATUS]"
try {
    $mpStatus = Get-CimInstance -Namespace root/Microsoft/Windows/Defender -ClassName MSFT_MpComputerStatus -ErrorAction Stop
    Write-Output "  AMRunning=$($mpStatus.AMServiceEnabled) RTProtection=$($mpStatus.RealTimeProtectionEnabled)"
    Write-Output "  BehaviorMon=$($mpStatus.BehaviorMonitorEnabled) IoavProtection=$($mpStatus.IoavProtectionEnabled)"
    Write-Output "  AntispywareEnabled=$($mpStatus.AntispywareEnabled) AntivirusEnabled=$($mpStatus.AntivirusEnabled)"
    Write-Output "  AMProductVersion=$($mpStatus.AMProductVersion) EngineVersion=$($mpStatus.AMEngineVersion)"
} catch { Write-Output "  DEFENDER_CIM_ERROR: $_" }

# 10. P/Invoke PPL check (proven method from iter6)
Write-Output "`n[PPL_CHECK]"
$cs = @'
using System;
using System.Runtime.InteropServices;
public class CimCtx {
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, ref int val, int len, ref int retlen);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr h);
    public static string CheckPPL(int pid) {
        IntPtr h = (pid == 0) ? GetCurrentProcess() : OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return "OPEN_FAIL_" + Marshal.GetLastWin32Error();
        int val = 0, retlen = 0;
        int st = NtQueryInformationProcess(h, 61, ref val, 4, ref retlen);
        if (pid != 0) CloseHandle(h);
        return st == 0 ? "0x" + val.ToString("X2") : "NTQIP_FAIL_0x" + st.ToString("X8");
    }
    public static string LsassAccess(int pid) {
        string r = "";
        uint[] flags = {0x1000, 0x0400, 0x0010, 0x0020, 0x0040, 0x001FFFFF};
        string[] names = {"QLIM","QINFO","VMRD","VMWR","DUP_H","ALL"};
        for (int i = 0; i < flags.Length; i++) {
            IntPtr h = OpenProcess(flags[i], false, pid);
            r += names[i] + "=" + (h != IntPtr.Zero ? "OK" : "F" + Marshal.GetLastWin32Error()) + " ";
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return r;
    }
}
'@
try {
    Add-Type -TypeDefinition $cs -Language CSharp
    $lsassPid = (Get-Process lsass -ErrorAction Stop | Select-Object -First 1).Id
    $senseIrPid = (Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1).Id
    Write-Output "  SELF_PPL=$([CimCtx]::CheckPPL(0))"
    Write-Output "  LSASS_PPL=$([CimCtx]::CheckPPL($lsassPid)) (PID=$lsassPid)"
    if ($senseIrPid) { Write-Output "  SENSEIR_PPL=$([CimCtx]::CheckPPL($senseIrPid)) (PID=$senseIrPid)" }
    Write-Output "  LSASS_ACCESS=$([CimCtx]::LsassAccess($lsassPid))"
    if ($senseIrPid) { Write-Output "  SENSEIR_ACCESS=$([CimCtx]::LsassAccess($senseIrPid))" }
} catch { Write-Output "  ERROR: $_" }

# 11. ASR Rules check
Write-Output "`n[ASR_RULES]"
try {
    $pref = Get-MpPreference -ErrorAction Stop
    if ($pref.AttackSurfaceReductionRules_Ids) {
        Write-Output "  Count=$($pref.AttackSurfaceReductionRules_Ids.Count)"
        for ($i = 0; $i -lt $pref.AttackSurfaceReductionRules_Ids.Count; $i++) {
            $action = $pref.AttackSurfaceReductionRules_Actions[$i]
            $aname = switch($action) { 0 {"Disabled"} 1 {"Block"} 2 {"Audit"} 6 {"Warn"} default {"Unknown($action)"} }
            Write-Output "  $($pref.AttackSurfaceReductionRules_Ids[$i])=$aname"
        }
    } else { Write-Output "  NO ASR RULES" }
} catch { Write-Output "  ERROR: $_" }

# 12. Network config (brief)
Write-Output "`n[NETWORK]"
try {
    $adapters = Get-CimInstance Win32_NetworkAdapterConfiguration | Where-Object { $_.IPAddress }
    foreach ($a in $adapters) {
        Write-Output "  $($a.Description): IP=$($a.IPAddress -join ',') DNS=$($a.DNSServerSearchOrder -join ',') Domain=$($a.DNSDomain)"
    }
} catch { Write-Output "  ERROR: $_" }

Write-Output "`n=== CIM CONTEXT DONE ==="
