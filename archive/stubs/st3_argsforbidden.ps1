param([Parameter(Position=0)][string]$TestInput)
if (-not $TestInput -and $args[0]) { $TestInput = $args[0] }
$bytes = [System.Text.Encoding]::UTF8.GetBytes($TestInput)
$hex = ($bytes | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
Write-Output "=== FORBIDDEN CHAR TEST ==="
Write-Output "RAW_LENGTH: $($TestInput.Length)"
Write-Output "RAW_HEX: $hex"
Write-Output "RAW_VALUE: >>>$TestInput<<<"
try {
    $sb = [ScriptBlock]::Create($TestInput)
    $result = & $sb 2>&1
    foreach ($line in $result) { Write-Output "EXEC_OUT: $line" }
    Write-Output "EXEC_STATUS: SUCCESS"
} catch { Write-Output "EXEC_STATUS: FAILED ($_)" }
Write-Output "=== DONE ==="
