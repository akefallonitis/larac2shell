param([Parameter(Position=0)][string]$Code)
if (-not $Code -and $args[0]) { $Code = $args[0] }
$sb = [ScriptBlock]::Create($Code)
& $sb
