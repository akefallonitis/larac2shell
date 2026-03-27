param([string]$Tag = "CLM")
Write-Output "=== CLM_PROBE: $Tag ==="
Write-Output "USER=$(whoami)"
Write-Output "HOST=$env:COMPUTERNAME"
Write-Output "PID=$PID"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "PS_VER=$($PSVersionTable.PSVersion)"
Write-Output "EXEC_POL=$(Get-ExecutionPolicy)"
# CLM-safe checks (no Add-Type)
try { $sb = [ScriptBlock]::Create('whoami'); Write-Output "SB_CREATE=OK" } catch { Write-Output "SB_CREATE=FAIL:$_" }
try { Invoke-Expression 'Write-Output "IEX=OK"' } catch { Write-Output "IEX=FAIL:$_" }
try { & cmd.exe /c "echo CMD_OK" 2>&1 | ForEach-Object { Write-Output "CMD=$_" } } catch { Write-Output "CMD=FAIL:$_" }
try { $privs = whoami /priv 2>&1; Write-Output "PRIVS_COUNT=$(($privs | Select-String 'Se').Count)" } catch { Write-Output "PRIVS=FAIL" }
# Process chain (CLM-safe via CIM)
try {
    $chain = @(); $c = $PID
    for ($i = 0; $i -lt 5; $i++) {
        $p = Get-CimInstance Win32_Process -Filter "ProcessId=$c"
        if (-not $p) { break }
        $chain += "$($p.Name)($c)"
        $c = $p.ParentProcessId
        if ($c -le 0) { break }
    }
    Write-Output "CHAIN=$($chain -join ' <- ')"
} catch { Write-Output "CHAIN=ERROR:$_" }
Write-Output "=== DONE: $Tag ==="
