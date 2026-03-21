$ErrorActionPreference = "Continue"
$r = @()
$r += "=== EXECUTION CONTEXT ==="
$r += "Host: $env:COMPUTERNAME | Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
$r += "User: $(whoami) | PID: $PID"
$r += "Args: $($args -join '|')"

# Process tree
try {
    $myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
    $ppid = $myProc.ParentProcessId
    $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid"
    $gppid = $parent.ParentProcessId
    $gparent = Get-CimInstance Win32_Process -Filter "ProcessId=$gppid"
    $r += "Self: PID=$PID $($myProc.Name)"
    $r += "Parent: PID=$ppid $($parent.Name)"
    $r += "Grandparent: PID=$gppid $($gparent.Name)"
} catch { $r += "TREE_ERR: $_" }

# PPL + LSASS access via P/Invoke
$cs = @'
using System;
using System.Runtime.InteropServices;
public class Ctx6 {
    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls, ref int val, int len, ref int retlen);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")]
    public static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")]
    public static extern int RtlAdjustPrivilege(int priv, bool enable, bool thread, ref bool prev);
    public static string FullCheck(int lsassPid, int senseIrPid) {
        string o = "";
        // Self PPL
        int ppl = 0, rl = 0;
        NtQueryInformationProcess(GetCurrentProcess(), 61, ref ppl, 4, ref rl);
        o += "SELF_PPL=0x" + ((byte)(ppl & 0xFF)).ToString("X2") + "\n";
        // LSASS PPL
        IntPtr lh = OpenProcess(0x1000, false, lsassPid);
        if (lh != IntPtr.Zero) {
            int lppl = 0;
            NtQueryInformationProcess(lh, 61, ref lppl, 4, ref rl);
            o += "LSASS_PPL=0x" + ((byte)(lppl & 0xFF)).ToString("X2") + "\n";
            CloseHandle(lh);
        }
        // SenseIR PPL
        if (senseIrPid > 0) {
            IntPtr sh = OpenProcess(0x1000, false, senseIrPid);
            if (sh != IntPtr.Zero) {
                int sppl = 0;
                NtQueryInformationProcess(sh, 61, ref sppl, 4, ref rl);
                o += "SENSEIR_PPL=0x" + ((byte)(sppl & 0xFF)).ToString("X2") + "\n";
                CloseHandle(sh);
            }
        }
        // SeDebug
        bool prev = false;
        int adj = RtlAdjustPrivilege(20, true, false, ref prev);
        o += "SEDEBUG_ADJ=0x" + adj.ToString("X") + " PREV=" + prev + "\n";
        // LSASS access matrix
        uint[] flags = { 0x1000, 0x0400, 0x0010, 0x0020, 0x0008, 0x001FFFFF };
        string[] names = { "QLIM", "QINFO", "VMRD", "VMWR", "DUP_H", "ALL" };
        string acc = "";
        for (int i = 0; i < flags.Length; i++) {
            IntPtr h = OpenProcess(flags[i], false, lsassPid);
            int e = Marshal.GetLastWin32Error();
            acc += names[i] + "=" + (h != IntPtr.Zero ? "OK" : "F" + e) + " ";
            if (h != IntPtr.Zero) CloseHandle(h);
        }
        o += "LSASS_ACCESS=" + acc + "\n";
        // SenseIR access matrix
        if (senseIrPid > 0) {
            acc = "";
            for (int i = 0; i < flags.Length; i++) {
                IntPtr h = OpenProcess(flags[i], false, senseIrPid);
                int e = Marshal.GetLastWin32Error();
                acc += names[i] + "=" + (h != IntPtr.Zero ? "OK" : "F" + e) + " ";
                if (h != IntPtr.Zero) CloseHandle(h);
            }
            o += "SENSEIR_ACCESS=" + acc + "\n";
        }
        return o;
    }
}
'@
try {
    Add-Type -TypeDefinition $cs -Language CSharp
    $lsass = (Get-Process lsass).Id
    $sir = (Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1).Id
    if (-not $sir) { $sir = 0 }
    $r += [Ctx6]::FullCheck($lsass, $sir)
} catch { $r += "CTX_ERR: $_" }

# Privileges
try {
    $privs = whoami /priv /fo csv | ConvertFrom-Csv
    $critical = @("SeDebugPrivilege","SeTcbPrivilege","SeImpersonatePrivilege","SeBackupPrivilege","SeRestorePrivilege","SeLoadDriverPrivilege")
    foreach ($c in $critical) {
        $m = $privs | Where-Object { $_.'Privilege Name' -eq $c }
        if ($m) { $r += "$c=$($m.State)" }
    }
    $r += "TOTAL_PRIVS=$($privs.Count)"
} catch { $r += "PRIV_ERR: $_" }

$r += "LanguageMode=$($ExecutionContext.SessionState.LanguageMode)"
$r += "=== DONE ==="
$r -join "`n" | Write-Output
