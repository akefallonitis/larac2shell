param([Parameter(Position=0)][string]$Input)
if (-not $Input -and $args[0]) { $Input = $args[0] }
$allArgs = $args -join '|'
Write-Output "DIAG_ARGS_COUNT=$($args.Count)"
Write-Output "DIAG_ARG0_LEN=$($Input.Length)"
Write-Output "DIAG_ARG0_VAL=$Input"
Write-Output "DIAG_ALL_ARGS=$allArgs"
if ($Input.Length -gt 0) {
    $hex = ($Input[0..([Math]::Min(30,$Input.Length-1))] | ForEach-Object { '{0:X2}' -f [int]$_ }) -join ' '
    Write-Output "DIAG_ARG0_HEX=$hex"
}
try { $sb = [ScriptBlock]::Create($Input); $r = & $sb 2>&1; foreach ($l in $r) { Write-Output "EXEC=$l" }; Write-Output "EXEC_OK=True" }
catch { Write-Output "EXEC_OK=False"; Write-Output "EXEC_ERR=$_" }
