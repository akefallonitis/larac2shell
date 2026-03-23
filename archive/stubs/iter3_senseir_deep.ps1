$ErrorActionPreference = "Continue"
Write-Output "=== SENSEIR / MSSENSE DEEP INTERNALS ==="
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"

# 1. Our own process details
Write-Output "`n[SELF_PROCESS]"
$myPid = $PID
$myProc = Get-Process -Id $myPid
Write-Output "  PID: $myPid"
Write-Output "  Path: $($myProc.Path)"
Write-Output "  Parent: $((Get-CimInstance Win32_Process -Filter "ProcessId=$myPid").ParentProcessId)"
Write-Output "  SessionId: $($myProc.SessionId)"
Write-Output "  Modules: $($myProc.Modules.Count)"

# 2. SenseIR deep info
Write-Output "`n[SENSEIR_DEEP]"
try {
    $sir = Get-Process SenseIR -ErrorAction Stop
    Write-Output "  PID: $($sir.Id)"
    Write-Output "  Path: $($sir.Path)"
    Write-Output "  StartTime: $($sir.StartTime)"
    Write-Output "  WorkingSet: $([math]::Round($sir.WorkingSet64/1MB,2))MB"
    Write-Output "  Threads: $($sir.Threads.Count)"
    $sirWmi = Get-CimInstance Win32_Process -Filter "ProcessId=$($sir.Id)"
    Write-Output "  CommandLine: $($sirWmi.CommandLine)"
    Write-Output "  ParentPID: $($sirWmi.ParentProcessId)"
    # SenseIR child processes (us and others)
    $children = Get-CimInstance Win32_Process | Where-Object { $_.ParentProcessId -eq $sir.Id }
    Write-Output "  Children: $($children.Count)"
    foreach ($c in $children) {
        Write-Output "    CHILD: PID=$($c.ProcessId) Name=$($c.Name) CMD=$($c.CommandLine)"
    }
} catch { Write-Output "  NOT_FOUND: $_" }

# 3. MsSense deep info
Write-Output "`n[MSSENSE_DEEP]"
try {
    $ms = Get-Process MsSense -ErrorAction Stop
    Write-Output "  PID: $($ms.Id)"
    Write-Output "  Path: $($ms.Path)"
    Write-Output "  StartTime: $($ms.StartTime)"
    Write-Output "  WorkingSet: $([math]::Round($ms.WorkingSet64/1MB,2))MB"
    Write-Output "  Threads: $($ms.Threads.Count)"
    $msWmi = Get-CimInstance Win32_Process -Filter "ProcessId=$($ms.Id)"
    Write-Output "  CommandLine: $($msWmi.CommandLine)"
    # MsSense children
    $msChildren = Get-CimInstance Win32_Process | Where-Object { $_.ParentProcessId -eq $ms.Id }
    Write-Output "  Children: $($msChildren.Count)"
    foreach ($c in $msChildren) {
        Write-Output "    CHILD: PID=$($c.ProcessId) Name=$($c.Name)"
    }
} catch { Write-Output "  NOT_FOUND: $_" }

# 4. Named pipes related to MDE
Write-Output "`n[NAMED_PIPES]"
try {
    $allPipes = [System.IO.Directory]::GetFiles("\\.\pipe\")
    Write-Output "  Total pipes: $($allPipes.Count)"
    $mdePatterns = @("sense","defender","atp","mde","wdatp","live","ir","mssa","msmp","wdcp","wd","mpeng")
    foreach ($pat in $mdePatterns) {
        $matches = $allPipes | Where-Object { $_ -imatch $pat }
        if ($matches) {
            foreach ($m in $matches) {
                Write-Output "  PIPE[$pat]: $m"
            }
        }
    }
} catch { Write-Output "  ERROR: $_" }

# 5. MDE registry configuration - DEEP read
Write-Output "`n[MDE_REGISTRY_DEEP]"
$regPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\LiveResponse",
    "HKLM:\SOFTWARE\Microsoft\SenseIR",
    "HKLM:\SOFTWARE\Microsoft\Windows Defender Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Defender",
    "HKLM:\SOFTWARE\Microsoft\Windows Defender\Features",
    "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender"
)
foreach ($rp in $regPaths) {
    if (Test-Path $rp) {
        Write-Output "  [$rp]"
        try {
            Get-ItemProperty $rp -ErrorAction Stop | ForEach-Object {
                $_.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" } | ForEach-Object {
                    $val = "$($_.Value)"
                    if ($val.Length -gt 120) { $val = $val.Substring(0,120) + "..." }
                    Write-Output "    $($_.Name) = $val"
                }
            }
        } catch { Write-Output "    ERROR: $_" }
    }
}

# 6. MDE certificates
Write-Output "`n[MDE_CERTS]"
try {
    $stores = @("LocalMachine\My", "LocalMachine\Root", "LocalMachine\CA")
    foreach ($store in $stores) {
        $certs = Get-ChildItem "Cert:\$store" -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -match "Defender|ATP|Sense|Microsoft|WDATP" -or $_.Issuer -match "Defender|ATP|Sense|WDATP" }
        foreach ($c in $certs) {
            Write-Output "  [$store] Sub=$($c.Subject) Thumb=$($c.Thumbprint) Exp=$($c.NotAfter)"
        }
    }
} catch { Write-Output "  ERROR: $_" }

# 7. SenseIR working directory and config files
Write-Output "`n[SENSEIR_FILES]"
$sirPaths = @(
    "$env:ProgramFiles\Windows Defender Advanced Threat Protection",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Platform",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cyber",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\SenseIR"
)
foreach ($sp in $sirPaths) {
    if (Test-Path $sp) {
        Write-Output "  [$sp]"
        Get-ChildItem $sp -ErrorAction SilentlyContinue | Select-Object -First 15 | ForEach-Object {
            $t = if ($_.PSIsContainer) { "DIR " } else { "FILE" }
            Write-Output "    $t $($_.Name) ($($_.Length)b) $($_.LastWriteTime)"
        }
    }
}

# 8. SenseIR network connections
Write-Output "`n[SENSEIR_NETWORK]"
try {
    $sensePids = @()
    $sensePids += (Get-Process SenseIR -ErrorAction SilentlyContinue).Id
    $sensePids += (Get-Process MsSense -ErrorAction SilentlyContinue).Id
    $conns = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object { $sensePids -contains $_.OwningProcess }
    foreach ($c in $conns) {
        Write-Output "  PID=$($c.OwningProcess) $($c.LocalAddress):$($c.LocalPort) -> $($c.RemoteAddress):$($c.RemotePort) $($c.State)"
    }
    $udp = Get-NetUDPEndpoint -ErrorAction SilentlyContinue | Where-Object { $sensePids -contains $_.OwningProcess }
    foreach ($u in $udp) {
        Write-Output "  PID=$($u.OwningProcess) UDP $($u.LocalAddress):$($u.LocalPort)"
    }
} catch { Write-Output "  ERROR: $_" }

# 9. Handle duplication attempt - can we get handles FROM SenseIR?
Write-Output "`n[HANDLE_DUP_TEST]"
try {
    $code = @"
using System;
using System.Runtime.InteropServices;
public class HandleDup {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")]
    public static extern int NtQueryInformationProcess(IntPtr h, int cls, byte[] info, int len, out int retLen);

    public static string TestAccess(int pid, string name) {
        uint[] levels = { 0x001FFFFF, 0x0040, 0x0400, 0x1000 };
        string[] names = { "ALL_ACCESS", "DUP_HANDLE", "QUERY_INFO", "QUERY_LIMITED" };
        string result = name + "(PID=" + pid + "): ";
        for (int i = 0; i < levels.Length; i++) {
            IntPtr h = OpenProcess(levels[i], false, pid);
            if (h != IntPtr.Zero) {
                result += names[i] + "=OK ";
                CloseHandle(h);
            } else {
                result += names[i] + "=FAIL_" + Marshal.GetLastWin32Error() + " ";
            }
        }
        return result;
    }
}
"@
    Add-Type -TypeDefinition $code -Language CSharp

    # Test access to SenseIR
    $sirPid = (Get-Process SenseIR -ErrorAction Stop).Id
    Write-Output "  $([HandleDup]::TestAccess($sirPid, 'SenseIR'))"

    # Test access to MsSense
    $msPid = (Get-Process MsSense -ErrorAction Stop).Id
    Write-Output "  $([HandleDup]::TestAccess($msPid, 'MsSense'))"

    # Test access to our own children (if any)
    $myChildren = Get-CimInstance Win32_Process | Where-Object { $_.ParentProcessId -eq $PID }
    foreach ($c in $myChildren) {
        Write-Output "  $([HandleDup]::TestAccess($c.ProcessId, $c.Name))"
    }

    # Test access to csrss, winlogon, services
    foreach ($pName in @("csrss","winlogon","services","lsass","smss")) {
        $p = Get-Process $pName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($p) { Write-Output "  $([HandleDup]::TestAccess($p.Id, $pName))" }
    }
} catch { Write-Output "  ERROR: $_" }

# 10. LR session tracking - what files are in our working dirs?
Write-Output "`n[LR_SESSION_STATE]"
$dirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp"
)
foreach ($d in $dirs) {
    if (Test-Path $d) {
        $files = Get-ChildItem $d -ErrorAction SilentlyContinue
        Write-Output "  [$d] $($files.Count) files"
        foreach ($f in ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 10)) {
            Write-Output "    $($f.Name) ($($f.Length)b) $($f.LastWriteTime)"
        }
    }
}

Write-Output "`n=== DONE ==="
