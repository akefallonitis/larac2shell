param([Parameter(Position=0)][string]$Command)
if (-not $Command -and $args[0]) { $Command = $args[0] }
Write-Output "=== CMD WRAPPER ==="
Write-Output "CMD_INPUT: $Command"
try {
    $result = & cmd.exe /c $Command 2>&1
    foreach ($line in $result) { Write-Output "CMD_OUT: $line" }
    Write-Output "CMD_STATUS: SUCCESS"
} catch { Write-Output "CMD_STATUS: FAILED ($_)" }
Write-Output "=== DONE ==="
