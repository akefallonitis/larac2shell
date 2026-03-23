$ErrorActionPreference = "Continue"
Write-Output "=== EXECUTION CONTEXT VERIFICATION ==="
Write-Output "Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami)"
Write-Output "PID: $PID"

# 1. Full privileges
Write-Output "`n[PRIVILEGES_FULL]"
$privOut = whoami /priv /fo csv | ConvertFrom-Csv
foreach ($p in $privOut) {
    Write-Output "  $($p.'Privilege Name') = $($p.State)"
}

# 2. Groups + integrity
Write-Output "`n[GROUPS]"
$grpOut = whoami /groups /fo csv | ConvertFrom-Csv
foreach ($g in $grpOut) {
    Write-Output "  $($g.'Group Name') | Type=$($g.Type) | SID=$($g.SID) | Attr=$($g.Attributes)"
}

# 3. Process tree (3 levels)
Write-Output "`n[PROCESS_TREE]"
try {
    $myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
    Write-Output "  SELF: PID=$PID Name=$($myProc.Name)"
    Write-Output "  SELF_CMD: $($myProc.CommandLine)"
    $parentPid = $myProc.ParentProcessId
    $parentProc = Get-CimInstance Win32_Process -Filter "ProcessId=$parentPid"
    Write-Output "  PARENT: PID=$parentPid Name=$($parentProc.Name)"
    Write-Output "  PARENT_CMD: $($parentProc.CommandLine)"
    $grandPid = $parentProc.ParentProcessId
    $grandProc = Get-CimInstance Win32_Process -Filter "ProcessId=$grandPid"
    Write-Output "  GRANDPARENT: PID=$grandPid Name=$($grandProc.Name)"
    Write-Output "  GRANDPARENT_CMD: $($grandProc.CommandLine)"
} catch { Write-Output "  ERROR: $_" }

# 4. PPL Status via NtQueryInformationProcess
Write-Output "`n[PPL_STATUS]"
try {
    $pplCode = @"
using System;
using System.Runtime.InteropServices;
public class PPLChk4 {
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, ref int val, int len, ref int retlen);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    public static string Check(int pid) {
        IntPtr h = (pid == 0) ? GetCurrentProcess() : OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return "OPEN_FAIL_" + Marshal.GetLastWin32Error();
        int ppl = 0, retlen = 0;
        int status = NtQueryInformationProcess(h, 61, ref ppl, 4, ref retlen);
        if (pid != 0) CloseHandle(h);
        byte raw = (byte)(ppl & 0xFF);
        byte type = (byte)(raw >> 4);
        byte signer = (byte)(raw & 0x0F);
        string[] types = new string[] { "None", "Light", "Full" };
        string typeName = (type < 3) ? types[type] : "Unknown(" + type + ")";
        return "NTSTATUS=0x" + status.ToString("X8") + " Raw=0x" + raw.ToString("X2") + " Type=" + typeName + " Signer=0x" + signer.ToString("X");
    }
}
"@
    Add-Type -TypeDefinition $pplCode -Language CSharp
    Write-Output "  Self(PID=$PID): $([PPLChk4]::Check(0))"
    $lsassPid = (Get-Process lsass -ErrorAction SilentlyContinue).Id
    if ($lsassPid) { Write-Output "  LSASS(PID=$lsassPid): $([PPLChk4]::Check($lsassPid))" }
    $sirPids = @(Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    foreach ($sp in $sirPids) { Write-Output "  SenseIR(PID=$sp): $([PPLChk4]::Check($sp))" }
    $msPid = (Get-Process MsSense -ErrorAction SilentlyContinue).Id
    if ($msPid) { Write-Output "  MsSense(PID=$msPid): $([PPLChk4]::Check($msPid))" }
} catch { Write-Output "  ERROR: $_" }

# 5. LSASS access test - multiple access levels
Write-Output "`n[LSASS_ACCESS_LEVELS]"
try {
    $lsCode = @"
using System;
using System.Runtime.InteropServices;
public class LsAccess4 {
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    public static string Test(int pid) {
        string r = "";
        uint[] flags = { 0x1000, 0x0400, 0x0010, 0x0020, 0x0008, 0x001FFFFF, 0x1F0FFF };
        string[] names = { "QUERY_LIMITED(0x1000)", "QUERY_INFO(0x400)", "VM_READ(0x10)", "VM_WRITE(0x20)", "DUP_HANDLE(0x08)", "ALL_ACCESS(0x1FFFFF)", "ALL_ACCESS2(0x1F0FFF)" };
        for (int i = 0; i < flags.Length; i++) {
            IntPtr h = OpenProcess(flags[i], false, pid);
            int err = Marshal.GetLastWin32Error();
            r += "\n    " + names[i] + " = " + (h != IntPtr.Zero ? "SUCCESS" : "FAIL(err=" + err + ")");
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        return r;
    }
}
"@
    Add-Type -TypeDefinition $lsCode -Language CSharp
    $lsassPid = (Get-Process lsass -ErrorAction SilentlyContinue).Id
    if ($lsassPid) { Write-Output "  LSASS PID=$lsassPid$([LsAccess4]::Test($lsassPid))" }
} catch { Write-Output "  ERROR: $_" }

# 6. SeDebugPrivilege enable + retest LSASS
Write-Output "`n[SEDEBUG_ENABLE_RETEST]"
try {
    $dbgCode = @"
using System;
using System.Runtime.InteropServices;
public class DbgTest4 {
    [DllImport("ntdll.dll")]
    public static extern int RtlAdjustPrivilege(int priv, bool enable, bool thread, out bool prev);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    public static string EnableAndTest(int lsassPid) {
        bool prev;
        int st = RtlAdjustPrivilege(20, true, false, out prev);
        string r = "RtlAdjust=0x" + st.ToString("X8") + " prev=" + prev;
        IntPtr h1 = OpenProcess(0x0010, false, lsassPid);
        int e1 = Marshal.GetLastWin32Error();
        r += " | VM_READ=" + (h1 != IntPtr.Zero ? "OK" : "FAIL(" + e1 + ")");
        if (h1 != IntPtr.Zero) CloseHandle(h1);
        IntPtr h2 = OpenProcess(0x1F0FFF, false, lsassPid);
        int e2 = Marshal.GetLastWin32Error();
        r += " ALL_ACCESS=" + (h2 != IntPtr.Zero ? "OK" : "FAIL(" + e2 + ")");
        if (h2 != IntPtr.Zero) CloseHandle(h2);
        return r;
    }
}
"@
    Add-Type -TypeDefinition $dbgCode -Language CSharp
    $lsassPid = (Get-Process lsass -ErrorAction SilentlyContinue).Id
    if ($lsassPid) { Write-Output "  $([DbgTest4]::EnableAndTest($lsassPid))" }
} catch { Write-Output "  ERROR: $_" }

# 7. Token details
Write-Output "`n[TOKEN_DETAILS]"
try {
    $tokCode = @"
using System;
using System.Runtime.InteropServices;
public class TokInfo4 {
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool OpenProcessToken(IntPtr h, uint access, out IntPtr token);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool GetTokenInformation(IntPtr token, int cls, IntPtr info, int len, out int retlen);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    public static string Get() {
        IntPtr token;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) return "TOKEN_FAIL";
        IntPtr buf = Marshal.AllocHGlobal(4);
        int retlen;
        GetTokenInformation(token, 20, buf, 4, out retlen);
        int elevated = Marshal.ReadInt32(buf);
        GetTokenInformation(token, 18, buf, 4, out retlen);
        int tokenType = Marshal.ReadInt32(buf);
        GetTokenInformation(token, 12, buf, 4, out retlen);
        int sessionId = Marshal.ReadInt32(buf);
        Marshal.FreeHGlobal(buf);
        CloseHandle(token);
        return "Elevated=" + elevated + " TokenType=" + tokenType + " SessionId=" + sessionId;
    }
}
"@
    Add-Type -TypeDefinition $tokCode -Language CSharp
    Write-Output "  $([TokInfo4]::Get())"
} catch { Write-Output "  ERROR: $_" }

# 8. Execution context env vars
Write-Output "`n[EXEC_CONTEXT]"
Write-Output "  PSVersion: $($PSVersionTable.PSVersion)"
Write-Output "  LanguageMode: $($ExecutionContext.SessionState.LanguageMode)"
Write-Output "  ExecutionPolicy: $(Get-ExecutionPolicy)"
Write-Output "  PSEdition: $($PSVersionTable.PSEdition)"
Write-Output "  CLRVersion: $($PSVersionTable.CLRVersion)"
Write-Output "  CurrentDir: $(Get-Location)"
Write-Output "  TEMP: $env:TEMP"
Write-Output "  Args: $($args -join ', ')"
Write-Output "  MyInvocation.Line: $($MyInvocation.Line)"
Write-Output "  MyInvocation.ScriptName: $($MyInvocation.ScriptName)"
Write-Output "  MyInvocation.CommandOrigin: $($MyInvocation.CommandOrigin)"

# 9. Parent process detailed info - is it SenseIR or cmd.exe?
Write-Output "`n[PARENT_DETAIL]"
try {
    $parentPid = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
    $parentProc = Get-Process -Id $parentPid -ErrorAction SilentlyContinue
    if ($parentProc) {
        Write-Output "  Parent: $($parentProc.ProcessName) PID=$parentPid"
        Write-Output "  ParentPath: $($parentProc.Path)"
        Write-Output "  ParentModules: $($parentProc.Modules.Count)"
        $parentProc.Modules | Where-Object { $_.ModuleName -match "RunPs|Script|sense|amsi" } | ForEach-Object {
            Write-Output "    MOD: $($_.ModuleName) ($($_.FileName))"
        }
    }
} catch { Write-Output "  ERROR: $_" }

Write-Output "`n=== CONTEXT_DONE ==="
