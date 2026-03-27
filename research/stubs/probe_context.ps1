param([string]$Tag = "UNTAGGED")
Write-Output "=== PROBE: $Tag ==="
Write-Output "USER=$(whoami)"
Write-Output "HOST=$env:COMPUTERNAME"
Write-Output "PID=$PID"
Write-Output "PPID=$((Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId)"
Write-Output "PARENT=$((Get-Process -Id (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId -ErrorAction SilentlyContinue).ProcessName)"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "PS_VER=$($PSVersionTable.PSVersion)"
try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
    $k = Add-Type -MemberDefinition $sig -Name "K_$($Tag -replace '[^a-zA-Z0-9]','_')" -Namespace "Probe" -PassThru
    Write-Output "PINVOKE_PID=$($k::GetCurrentProcessId())"
    Write-Output "PINVOKE=OK"
} catch { Write-Output "PINVOKE=FAIL:$_" }
try {
    $chain = @(); $cpid = $PID
    for ($i = 0; $i -lt 6; $i++) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$cpid"
        if (-not $proc) { break }
        $chain += "$($proc.Name)($cpid)"
        $cpid = $proc.ParentProcessId
        if ($cpid -le 0) { break }
    }
    Write-Output "CHAIN=$($chain -join ' <- ')"
} catch { Write-Output "CHAIN=ERROR:$_" }
Write-Output "=== DONE: $Tag ==="
