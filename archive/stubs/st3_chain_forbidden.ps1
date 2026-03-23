$ErrorActionPreference = "Continue"
Write-Output "=== CHAIN TEST: FORBIDDEN CHAR CODE EXECUTION PROOF ==="
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami) | PID: $PID"

# This script receives forbidden chars via Args and proves execution
# Round 3 confirmed: ; | $ () @{} > all pass through
# This test chains them for actual code execution

param([Parameter(Position=0)][string]$TestInput)
if (-not $TestInput -and $args[0]) { $TestInput = $args[0] }

Write-Output "[INPUT]"
$bytes = [System.Text.Encoding]::UTF8.GetBytes($TestInput)
$hex = ($bytes | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
Write-Output "  Length: $($TestInput.Length)"
Write-Output "  Hex: $hex"
Write-Output "  Raw: $TestInput"

Write-Output "`n[EXECUTION]"
try {
    $sb = [ScriptBlock]::Create($TestInput)
    $result = & $sb 2>&1
    foreach ($line in $result) { Write-Output "  OUT: $line" }
    Write-Output "  STATUS: SUCCESS"
} catch { Write-Output "  STATUS: FAILED ($_)" }

Write-Output "`n=== DONE ==="
