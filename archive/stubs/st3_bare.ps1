$ErrorActionPreference = "Continue"
Write-Output "=== BARE EXECUTION TEST ==="
Write-Output "Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"
Write-Output "[LANG] $($ExecutionContext.SessionState.LanguageMode)"
$lp = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy")
if ($lp) { Write-Output "[LOCKDOWN] $lp" } else { Write-Output "[LOCKDOWN] NOT_SET" }
try {
    Add-Type -TypeDefinition "public class BareR3 { public static string Go() { return System.DateTime.Now.ToString(); } }" -Language CSharp
    Write-Output "[ADDTYPE] SUCCESS: $([BareR3]::Go())"
} catch { Write-Output "[ADDTYPE] FAILED: $_" }
try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
    $k = Add-Type -MemberDefinition $sig -Name "K32R3" -Namespace "BareR3NS" -PassThru
    Write-Output "[PINVOKE] SUCCESS (PID=$($k::GetCurrentProcessId()))"
} catch { Write-Output "[PINVOKE] FAILED: $_" }
$envCount = (Get-ChildItem env:).Count
Write-Output "[ENV_VARS] Count: $envCount"
try { Stop-Transcript 2>&1 | Out-Null; Write-Output "[TRANSCRIPT] WAS_ACTIVE" } catch { Write-Output "[TRANSCRIPT] NOT_ACTIVE" }
Write-Output "=== DONE ==="
