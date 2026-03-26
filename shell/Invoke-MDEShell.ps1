#Requires -Version 7.0
<#
.SYNOPSIS
    MDE Live Response Interactive Shell
    Cross-platform (Windows / Linux / macOS via PowerShell Core)

.DESCRIPTION
    Provides a tmux-like interactive shell for Microsoft Defender for Endpoint
    Live Response, supporting two API modes:

    INTERNAL MODE  (security.microsoft.com portal API via XDRInternals)
      - Persistent session per machine (30-min inactivity, auto-reconnect)
      - Near-realtime 1s poll interval
      - Auth: username+password+TOTP, ESTS cookie, software passkey
      - Session auto re-authenticates on expiry when TOTP/passkey stored

    OFFICIAL MODE  (api.securitycenter.microsoft.com)
      - Per-command runliveresponse + aggressive 2s polling
      - Multi-command batching (up to 5 per API call)
      - Auth: client credentials (app registration), device code

    Both modes:
      - Arbitrary commands via B64 executor stub (auto-uploaded on connect)
      - Native LR commands (processes, getfile, putfile, run, cd, etc.) pass through
      - Transparent rate limiting (10 LR/min, 429 backoff, ActiveRequest cancel+retry)
      - Machine picker, library management, action management
      - Built-in help system

.PARAMETER Mode
    'official' or 'internal'. Can also be set interactively.
.PARAMETER Config
    Path to JSON config file for official API (tenantId, clientId, clientSecret).
.PARAMETER TotpSecret
    TOTP secret for internal API auto-MFA (base32 encoded).
.PARAMETER EstsCookie
    ESTS cookie for internal API auth.
.PARAMETER PasskeyPath
    Passkey JSON path for internal API auth.
.PARAMETER Machine
    Pre-select machine by name substring or ID prefix.
.PARAMETER Command
    Run a single command non-interactively and exit.
.PARAMETER XdrModulePath
    Path to XDRInternals.psm1 (auto-discovered if not specified).

.EXAMPLE
    # Interactive, internal API with TOTP
    pwsh -File Invoke-MDEShell.ps1 -Mode internal -TotpSecret 'BASE32SECRET'

.EXAMPLE
    # Interactive, official API from config file
    pwsh -File Invoke-MDEShell.ps1 -Mode official -Config ./config/shell-config.json

.EXAMPLE
    # Non-interactive single command
    pwsh -File Invoke-MDEShell.ps1 -Mode official -Config ./config/shell-config.json -Machine 'blackhat' -Command 'whoami'
#>

[CmdletBinding()]
param(
    [ValidateSet('official','internal','')]
    [string]$Mode = '',
    [string]$Config,
    [string]$TotpSecret,
    [string]$EstsCookie,
    [string]$PasskeyPath,
    [string]$Machine,
    [string]$Command,
    [string]$XdrModulePath
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'

#region ── Bootstrap: load modules ──────────────────────────────────────────
$here = $PSScriptRoot
$modulesDir = Join-Path $here 'modules'

foreach ($mod in @('Rate-Limiter','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
    $modPath = Join-Path $modulesDir "$mod.ps1"
    if (-not (Test-Path $modPath)) { throw "Module not found: $modPath" }
    . $modPath   # dot-source (shares scope for cross-module function access)
}
#endregion

#region ── Config file loading ───────────────────────────────────────────────
$script:Cfg = $null
if ($Config -and (Test-Path $Config)) {
    try {
        $script:Cfg = Get-Content $Config -Raw | ConvertFrom-Json
        Write-Verbose "[Shell] Loaded config from $Config"
    } catch {
        Write-Warning "[Shell] Could not parse config '$Config': $_"
    }
}

# Mode: CLI param > config file > (prompt at runtime)
if (-not $Mode -and $script:Cfg -and $script:Cfg.mode) {
    $Mode = $script:Cfg.mode
}

# Default machine: CLI param > config defaults
if (-not $Machine -and $script:Cfg -and $script:Cfg.defaults -and $script:Cfg.defaults.defaultMachine) {
    $Machine = $script:Cfg.defaults.defaultMachine
}
#endregion

#region ── Colours / output helpers ─────────────────────────────────────────
function _Out-Info    { param([string]$Msg) Write-Host $Msg -ForegroundColor Cyan }
function _Out-Ok      { param([string]$Msg) Write-Host $Msg -ForegroundColor Green }
function _Out-Warn    { param([string]$Msg) Write-Host $Msg -ForegroundColor Yellow }
function _Out-Error   { param([string]$Msg) Write-Host "[Error] $Msg" -ForegroundColor Red }
function _Out-Output  { param([string]$Msg) Write-Host $Msg }
function _Out-Divider { Write-Host ('─' * 70) -ForegroundColor DarkGray }

function _Banner {
    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════╗" -ForegroundColor DarkCyan
    Write-Host "  ║   MDE Live Response Shell  v1.0          ║" -ForegroundColor Cyan
    Write-Host "  ║   Type 'help' for commands               ║" -ForegroundColor DarkCyan
    Write-Host "  ╚══════════════════════════════════════════╝" -ForegroundColor DarkCyan
    Write-Host ""
}
#endregion

#region ── Mode selection ────────────────────────────────────────────────────
function _Select-Mode {
    if ($script:ShellMode) { return }
    Write-Host ""
    Write-Host "  Select API mode:" -ForegroundColor Cyan
    Write-Host "    1  Internal  — security.microsoft.com portal (TOTP/passkey/ESTS cookie)" -ForegroundColor White
    Write-Host "    2  Official  — api.securitycenter.microsoft.com (app registration/device code)" -ForegroundColor White
    Write-Host ""
    $choice = Read-Host "  Mode (1/2 or 'internal'/'official')"
    $script:ShellMode = if ($choice -match '^1|internal') { 'internal' } else { 'official' }
    Write-Host ""
}

$script:ShellMode = if ($Mode) { $Mode } else { '' }
#endregion


#region ── Authentication ────────────────────────────────────────────────────
function _Connect {
    param([switch]$Reauth)

    _Select-Mode

    # Resolve XDRInternals path: CLI param > config top-level field > auto-discover
    $xdrPath  = if ($XdrModulePath)        { $XdrModulePath }
                elseif ($script:Cfg -and $script:Cfg.xdrModulePath) { $script:Cfg.xdrModulePath }
                else   { '' }
    $xdrExtra = @{}
    if ($xdrPath) { $xdrExtra['XdrModulePath'] = $xdrPath }

    if ($script:ShellMode -eq 'internal') {
        # Config section for internal auth (values merged with CLI params; CLI takes precedence)
        $cfgInt = if ($script:Cfg -and $script:Cfg.internal) { $script:Cfg.internal } else { $null }

        # Helper: read a field from config section, return empty string if absent or empty
        function _CfgStr { param($Obj,$Field) if ($Obj -and $Obj.$Field -and "$($Obj.$Field)" -ne '') { "$($Obj.$Field)" } else { '' } }

        $cfgEstsCookie  = _CfgStr $cfgInt 'estsCookie'
        $cfgPasskeyPath = _CfgStr $cfgInt 'passkeyPath'
        $cfgUsername    = _CfgStr $cfgInt 'username'
        $cfgTotp        = _CfgStr $cfgInt 'totpSecret'
        $cfgTenantId    = _CfgStr $cfgInt 'tenantId'

        # Effective values: CLI overrides config
        $effEstsCookie  = if ($EstsCookie)  { $EstsCookie  } elseif ($cfgEstsCookie)  { $cfgEstsCookie  } else { '' }
        $effPasskeyPath = if ($PasskeyPath) { $PasskeyPath } elseif ($cfgPasskeyPath) { $cfgPasskeyPath } else { '' }
        $effTotp        = if ($TotpSecret)  { $TotpSecret  } elseif ($cfgTotp)        { $cfgTotp        } else { '' }
        $effUsername    = if ($cfgUsername) { $cfgUsername } else { '' }
        $effTenantId    = if ($cfgTenantId) { $cfgTenantId } else { '' }

        if ($effEstsCookie) {
            $p = @{ EstsCookie = $effEstsCookie }
            if ($effTenantId) { $p['TenantId'] = $effTenantId }
            Connect-MDEInternal @p @xdrExtra

        } elseif ($effPasskeyPath) {
            $p = @{ PasskeyPath = $effPasskeyPath }
            if ($effTenantId) { $p['TenantId'] = $effTenantId }
            Connect-MDEInternal @p @xdrExtra

        } else {
            # Credential + TOTP path (prompts for username/password if not supplied)
            $p = @{}
            if ($effUsername) { $p['Username']  = $effUsername }
            if ($effTotp)     { $p['TotpSecret'] = $effTotp    }
            if ($effTenantId) { $p['TenantId']  = $effTenantId }
            if ($xdrPath)     { $p['XdrModulePath'] = $xdrPath }
            Connect-MDEInternal @p
        }

    } else {
        # Official API — config file handles all fields (tenantId, clientId, clientSecret, useDeviceCode)
        if ($script:Cfg) {
            Connect-MDEOfficial -Config $Config   # Config path already resolved; function reads JSON
        } else {
            # No config: interactive prompts
            Write-Host ""
            Write-Host "  Official API authentication:" -ForegroundColor Cyan
            Write-Host "    1  Client credentials (app registration)" -ForegroundColor White
            Write-Host "    2  Device code (browser login)" -ForegroundColor White
            $authChoice = Read-Host "  Auth method (1/2)"
            $tid = Read-Host "  Tenant ID"
            $cid = Read-Host "  Client ID"
            if ($authChoice -eq '2') {
                Connect-MDEOfficial -TenantIdDC $tid -ClientIdDC $cid -UseDeviceCode
            } else {
                $secret = Read-Host "  Client Secret" -AsSecureString
                $plainSecret = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret))
                Connect-MDEOfficial -TenantId $tid -ClientId $cid -ClientSecret $plainSecret
            }
        }
    }

    # Apply runtime defaults from config (overridable per-session)
    if ($script:Cfg -and $script:Cfg.defaults) {
        $d = $script:Cfg.defaults
        if ($d.pollIntervalOfficial -gt 0) { $script:LR_PollIntervalOfficial = [int]$d.pollIntervalOfficial }
        if ($d.pollIntervalInternal -gt 0) { $script:LR_PollIntervalInternal = [int]$d.pollIntervalInternal }
        if ($d.commandTimeoutSeconds -gt 0){ $script:LR_CommandTimeout       = [int]$d.commandTimeoutSeconds }
    }

    # Auto-upload executor stubs
    _Out-Info "[Init] Checking library stubs..."
    try { Initialize-MDELibraryStubs } catch { _Out-Warn "Library stubs check skipped: $_" }
}
#endregion

#region ── Help system ───────────────────────────────────────────────────────
$script:HelpText = @{
    '' = @"
  MDE Live Response Shell — Available Commands
  ─────────────────────────────────────────────
  SHELL CONTROL
    help [command]           Show help (optionally for a specific command)
    mode [official|internal] Show or switch API mode
    status                   Show connection status and current machine
    exit / quit / q          Exit the shell

  MACHINE MANAGEMENT
    machines                 List available machines and select one
    connect [name|id]        Connect to a machine (by name substring or ID prefix)

  LIVE RESPONSE
    <any command>            Execute on remote machine (whoami, ipconfig, ps, ls, etc.)
    run <script> [args]      Run a script from the MDE Library
    getfile <path>           Download a file from the remote machine
    putfile <name>           Upload a file from library to remote machine working dir
    processes / ps           List running processes
    connections / netstat    List network connections
    cd <path>                Change working directory (internal mode only)

  LIBRARY
    library                  Show library files
    library upload <path>    Upload a local file to the MDE Library
    library delete <name>    Delete a file from the MDE Library

  ACTIONS
    actions                  List pending/in-progress actions for current machine
    actions all              List all recent actions
    actions cancel <id>      Cancel an action by ID (partial match ok)

  TIPS
    - Commands are B64-encoded and run via executor_b64.ps1 (Windows) or
      executor_b64.sh (Linux/macOS) — automatically selected by OS.
    - Internal mode: persistent session, 1s polling, near-realtime response.
    - Official mode: 2s polling, multi-command batching (up to 5 per call).
    - Rate limits handled transparently — no manual delays needed.
"@
    'mode'     = "  mode [official|internal]`n  Without args: shows current mode.`n  With arg: switches auth mode and re-connects."
    'machines' = "  machines`n  Fetches machine list and prompts you to select one.`n  Machines cached 5 min. Tip: type name substring to filter."
    'connect'  = "  connect [name|id]`n  Switch active machine. Omit arg to show picker."
    'library'  = "  library                  — list all library files`n  library upload <path>    — upload local file`n  library delete <name>    — delete from library"
    'actions'  = "  actions                  — list InProgress/Pending actions`n  actions all              — list all recent actions`n  actions cancel <id>      — cancel by ID prefix"
    'getfile'  = "  getfile <remote-path>`n  Downloads file from remote machine via Official API.`n  Example: getfile C:\Windows\system32\drivers\etc\hosts"
    'run'      = "  run <scriptname> [args]`n  Execute a script from the MDE Library directly.`n  Example: run myscript.ps1 -param value"
    'status'   = "  status`n  Shows: API mode, auth status, selected machine, session state."
}

function _Show-Help {
    param([string]$Topic = '')
    $key  = $Topic.ToLower().Trim()
    $text = if ($script:HelpText[$key]) { $script:HelpText[$key] } else { $script:HelpText[''] }
    Write-Host $text -ForegroundColor Cyan
}
#endregion

#region ── Status ────────────────────────────────────────────────────────────
function _Show-Status {
    $mode    = if ($script:ShellMode) { $script:ShellMode } else { '(not set)' }
    $machine = if (Get-CurrentMachineName) { Get-CurrentMachineName } else { '(none selected)' }
    $mid     = if (Get-CurrentMachineId)   { Get-CurrentMachineId   } else { '' }
    $os      = if (Get-CurrentMachineOs)   { Get-CurrentMachineOs   } else { '' }

    $authState = if ($script:ShellMode -eq 'official') {
        if (Test-OfficialConnected) { 'Connected (token valid)' } else { 'Not connected' }
    } elseif ($script:ShellMode -eq 'internal') {
        if (Test-InternalConnected) { 'Connected (session active)' } else { 'Not connected' }
    } else { 'Not connected' }

    Write-Host ""
    Write-Host "  Mode    : $mode" -ForegroundColor Cyan
    Write-Host "  Auth    : $authState" -ForegroundColor $(if ($authState -like 'Connected*') { 'Green' } else { 'Red' })
    Write-Host "  Machine : $machine  $mid  $os" -ForegroundColor White
    Write-Host ""
}
#endregion

#region ── Command dispatch ───────────────────────────────────────────────────
function _Dispatch {
    param([string]$Line)

    $trimmed = $Line.Trim()
    if (-not $trimmed) { return }

    $tokens = $trimmed -split '\s+', 3
    $verb   = $tokens[0].ToLower()
    $arg1   = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }
    $rest   = if ($tokens.Count -gt 2) { $tokens[2] } else { '' }

    switch ($verb) {
        # ── Shell control ───────────────────────────────────────────────────
        { $_ -in @('exit','quit','q') } {
            $script:ShellRunning = $false
            return
        }
        'help' {
            _Show-Help -Topic $arg1
            return
        }
        'status' {
            _Show-Status
            return
        }
        'mode' {
            if (-not $arg1) {
                $modeDisplay = if ($script:ShellMode) { $script:ShellMode } else { '(not set)' }
                _Out-Info "Current mode: $modeDisplay"
            } else {
                $script:ShellMode = $arg1.ToLower()
                _Out-Info "Mode switched to: $script:ShellMode"
                _Connect
            }
            return
        }

        # ── Machine management ──────────────────────────────────────────────
        'machines' {
            Select-MDEMachine -Query ''
            return
        }
        'connect' {
            if ($arg1) { Select-MDEMachine -Query $arg1 }
            else       { Select-MDEMachine -Query '' }
            return
        }

        # ── Library ─────────────────────────────────────────────────────────
        'library' {
            switch ($arg1.ToLower()) {
                'upload' {
                    if (-not $rest) { _Out-Error "Usage: library upload <local-path>"; return }
                    try { Add-MDELibraryFile -Path $rest } catch { _Out-Error $_ }
                }
                'delete' {
                    if (-not $rest) { _Out-Error "Usage: library delete <filename>"; return }
                    try { Remove-MDELibraryFile -FileName $rest } catch { _Out-Error $_ }
                }
                default  { Show-MDELibrary -Force }
            }
            return
        }

        # ── Actions ──────────────────────────────────────────────────────────
        'actions' {
            switch ($arg1.ToLower()) {
                'all'    { Show-MDEActions -StatusFilter @('All') }
                'cancel' {
                    if (-not $rest) { _Out-Error "Usage: actions cancel <id>"; return }
                    try { Stop-MDEAction -ActionId $rest } catch { _Out-Error $_ }
                }
                default  { Show-MDEActions }
            }
            return
        }

        # ── Everything else → remote execution ──────────────────────────────
        default {
            if (-not (Test-MachineSelected)) { return }

            $mid    = Get-CurrentMachineId
            $name   = Get-CurrentMachineName
            $os     = Get-CurrentMachineOs

            try {
                if ($script:ShellMode -eq 'internal') {
                    $result = Invoke-LRCommandInternal -MachineId $mid -DeviceName $name `
                        -Command $trimmed -OsPlatform $os
                    _Out-Output $result.Output
                    if ($result.Error) { _Out-Error $result.Error }
                } else {
                    $results = Invoke-LRCommandOfficial -MachineId $mid -Command @($trimmed) -OsPlatform $os
                    foreach ($r in $results) {
                        _Out-Output $r.Output
                        if ($r.Error) { _Out-Error $r.Error }
                        if ($r.Status -notin @('Succeeded','')) {
                            _Out-Warn "Status: $($r.Status)"
                        }
                    }
                }
            } catch {
                _Out-Error "$_"
            }
        }
    }
}
#endregion

#region ── Prompt builder ────────────────────────────────────────────────────
function _Get-Prompt {
    $machineName = if (Get-CurrentMachineName) { Get-CurrentMachineName } else { '(no machine)' }
    $cwd = if ($script:ShellMode -eq 'internal') {
        Get-LRCurrentDir -MachineId (Get-CurrentMachineId)
    } else { '' }
    $modeTag = if ($script:ShellMode -eq 'internal') { 'INT' } else { 'API' }
    $cwdPart = if ($cwd) { " $cwd" } else { '' }
    return "[$modeTag $machineName]$cwdPart`> "
}
#endregion

#region ── Main entry point ──────────────────────────────────────────────────
_Banner

# Auth
try { _Connect } catch { _Out-Error "Authentication failed: $_"; exit 1 }

# Machine selection
if ($Machine) {
    if (-not (Select-MDEMachine -Query $Machine)) {
        _Out-Error "Machine '$Machine' not found."; exit 1
    }
} else {
    # Prompt if not pre-selected
    _Out-Info "Select a target machine:"
    Select-MDEMachine -Query '' | Out-Null
}

# Non-interactive single command mode
if ($Command) {
    if (-not (Test-MachineSelected)) { exit 1 }
    $mid = Get-CurrentMachineId
    $os  = Get-CurrentMachineOs
    try {
        if ($script:ShellMode -eq 'internal') {
            $r = Invoke-LRCommandInternal -MachineId $mid -Command $Command -OsPlatform $os
            Write-Output $r.Output
            if ($r.Error) { Write-Error $r.Error }
            exit (if ($null -ne $r.ExitCode) { $r.ExitCode } else { 0 })
        } else {
            $results = Invoke-LRCommandOfficial -MachineId $mid -Command @($Command) -OsPlatform $os
            foreach ($r in $results) {
                Write-Output $r.Output
                if ($r.Error) { Write-Error $r.Error }
            }
            $lastExit = if ($results -and $null -ne $results[-1].ExitCode) { $results[-1].ExitCode } else { 0 }
            exit $lastExit
        }
    } catch { Write-Error "$_"; exit 1 }
}

# Interactive REPL
$script:ShellRunning = $true
_Out-Info "Type 'help' for commands. Type 'exit' to quit."
Write-Host ""

# Enable PSReadLine history if available
if (Get-Module PSReadLine -ErrorAction SilentlyContinue) {
    Set-PSReadLineOption -HistorySaveStyle SaveNothing -ErrorAction SilentlyContinue
}

while ($script:ShellRunning) {
    $prompt = _Get-Prompt
    try {
        $inputLine = Read-Host -Prompt $prompt
    } catch {
        # Ctrl+C / EOF
        break
    }
    _Dispatch -Line $inputLine
}

_Out-Info "Session ended. Goodbye."
#endregion
