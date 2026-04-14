param([Parameter(Position=0)][string]$EncodedCommand)
if (-not $EncodedCommand -and $args[0]) { $EncodedCommand = $args[0] }
$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($EncodedCommand))
$sb = [ScriptBlock]::Create($decoded)
& $sb
