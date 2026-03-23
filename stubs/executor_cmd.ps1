param([Parameter(Position=0)][string]$Command)
if (-not $Command -and $args[0]) { $Command = $args[0] }
& cmd.exe /c $Command 2>&1
