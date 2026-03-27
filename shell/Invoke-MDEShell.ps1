#Requires -Version 7.0
<#
.SYNOPSIS
    MDE Live Response Interactive Shell v2.0
    Cross-platform (Windows / Linux / macOS via PowerShell Core)

.DESCRIPTION
    Provides an interactive shell for Microsoft Defender for Endpoint
    Live Response, supporting two API modes:

    INTERNAL MODE  (security.microsoft.com portal API)
      - Persistent session per machine (30-min inactivity, auto-reconnect)
      - Near-realtime 1s poll interval
      - Auth: ESTS cookie, software passkey, or username+password+TOTP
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

    SECURITY: No secrets on CLI (visible in process list).
    Credentials are read from config file or prompted interactively.

.PARAMETER Mode
    'official' or 'internal'. Can also be set via config file or interactively.
.PARAMETER Config
    Path to JSON config file (tenantId, clientId, clientSecret, internal auth, etc.).
.PARAMETER Machine
    Pre-select machine by name substring or ID prefix.
.PARAMETER Command
    Run a single command non-interactively and exit.
.PARAMETER PasskeyPath
    Path to software passkey JSON file (not a secret, just a file path).

.EXAMPLE
    # Interactive, official API from config file
    pwsh -File Invoke-MDEShell.ps1 -Mode official -Config ./config/shell-config.json

.EXAMPLE
    # Interactive, internal API with passkey
    pwsh -File Invoke-MDEShell.ps1 -Mode internal -PasskeyPath ./passkey.json

.EXAMPLE
    # Non-interactive single command
    pwsh -File Invoke-MDEShell.ps1 -Mode official -Config ./config/shell-config.json -Machine 'blackhat' -Command 'whoami'
#>

[CmdletBinding()]
param(
    [ValidateSet('official','internal','')]
    [string]$Mode = '',
    [string]$Config,
    [string]$Machine,
    [string]$Command,
    [string]$PasskeyPath
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'

#region ── Bootstrap: load modules ──────────────────────────────────────────
$here = $PSScriptRoot
$modulesDir = Join-Path $here 'modules'

foreach ($mod in @('Rate-Limiter','Auth-Official','Auth-Crypto','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
    $modPath = Join-Path $modulesDir "$mod.ps1"
    if (-not (Test-Path $modPath)) { throw "Module not found: $modPath" }
    . $modPath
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

#region ── Output helpers ───────────────────────────────────────────────────
function _Out-Info    { param([string]$Msg) Write-Host $Msg -ForegroundColor Cyan }
function _Out-Ok      { param([string]$Msg) Write-Host $Msg -ForegroundColor Green }
function _Out-Warn    { param([string]$Msg) Write-Host $Msg -ForegroundColor Yellow }
function _Out-Error   { param([string]$Msg) Write-Host "[Error] $Msg" -ForegroundColor Red }
function _Out-Output  { param([string]$Msg) Write-Host $Msg }
function _Out-Divider { Write-Host ([string]::new([char]0x2500, 70)) -ForegroundColor DarkGray }
#endregion

#region ── Banner ───────────────────────────────────────────────────────────
function _Banner {
    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════╗" -ForegroundColor DarkCyan
    Write-Host "  ║   MDE Live Response Shell  v2.0          ║" -ForegroundColor Cyan
    Write-Host "  ║   Type 'help' for commands               ║" -ForegroundColor DarkCyan
    Write-Host "  ╚══════════════════════════════════════════╝" -ForegroundColor DarkCyan
    Write-Host ""
}
#endregion

#region ── Mode selection ──────────────────────────────────────────────────
$script:ShellMode = if ($Mode) { $Mode } else { '' }

function _Select-Mode {
    if ($script:ShellMode) { return }
    Write-Host ""
    Write-Host "  Select API mode:" -ForegroundColor Cyan
    Write-Host "    1  Internal  - security.microsoft.com portal (TOTP/passkey/ESTS cookie)" -ForegroundColor White
    Write-Host "    2  Official  - api.securitycenter.microsoft.com (app registration/device code)" -ForegroundColor White
    Write-Host ""
    $choice = Read-Host "  Mode (1/2 or 'internal'/'official')"
    if ($choice -match '^1$|^internal$') {
        $script:ShellMode = 'internal'
    } else {
        $script:ShellMode = 'official'
    }
    Write-Host ""
}
#endregion

#region ── Authentication (_Connect) ────────────────────────────────────────
function _Connect {
    param([switch]$Reauth)

    _Select-Mode

    # Helper: read a field from an object, return empty string if absent
    function _CfgStr { param($Obj,$Field) if ($Obj -and $Obj.$Field -and "$($Obj.$Field)" -ne '') { "$($Obj.$Field)" } else { '' } }

    if ($script:ShellMode -eq 'internal') {
        #── Internal mode ──────────────────────────────────────────────
        # No secrets on CLI. Read from config or prompt interactively.
        $cfgInt = if ($script:Cfg -and $script:Cfg.internal) { $script:Cfg.internal } else { $null }

        $cfgEstsCookie  = _CfgStr $cfgInt 'estsCookie'
        $cfgPasskeyPath = _CfgStr $cfgInt 'passkeyPath'
        $cfgUsername     = _CfgStr $cfgInt 'username'
        $cfgTotp         = _CfgStr $cfgInt 'totpSecret'
        $cfgTenantId     = _CfgStr $cfgInt 'tenantId'

        # Effective values: CLI overrides config (only non-secret params on CLI)
        $effEstsCookie  = if ($cfgEstsCookie)  { $cfgEstsCookie  } else { '' }
        $effPasskeyPath = if ($PasskeyPath) { $PasskeyPath } elseif ($cfgPasskeyPath) { $cfgPasskeyPath } else { '' }
        $effTotp        = if ($cfgTotp)        { $cfgTotp        } else { '' }
        $effUsername     = if ($cfgUsername)     { $cfgUsername     } else { '' }
        $effTenantId    = if ($cfgTenantId)    { $cfgTenantId    } else { '' }

        # If config provides auth creds, auto-select method (priority: estsCookie > passkey > credential+TOTP)
        # If no config, present interactive auth method picker
        $hasConfigAuth = ($effEstsCookie -or $effPasskeyPath -or $effUsername -or $effTotp)

        if ($effEstsCookie) {
            _Out-Info "[Auth] Connecting via ESTS cookie (from config)..."
            $p = @{ EstsCookie = $effEstsCookie }
            if ($effTenantId) { $p['TenantId'] = $effTenantId }
            Connect-MDEInternal @p
        } elseif ($effPasskeyPath) {
            _Out-Info "[Auth] Connecting via software passkey..."
            $p = @{ PasskeyPath = $effPasskeyPath }
            if ($effTenantId) { $p['TenantId'] = $effTenantId }
            Connect-MDEInternal @p
        } elseif ($hasConfigAuth) {
            # Credential + TOTP from config
            _Out-Info "[Auth] Connecting via credentials + TOTP..."
            $p = @{}
            if ($effUsername) { $p['Username'] = $effUsername } else { $p['Username'] = Read-Host "  Username (UPN)" }
            if ($effTotp)     { $p['TotpSecret'] = $effTotp }
            if ($effTenantId) { $p['TenantId']   = $effTenantId }
            Connect-MDEInternal @p

        } else {
            # No config — interactive auth
            # Auth chain is fully transparent: Auth-Internal handles
            # credential->MFA->ESTS->sccauth internally, user never sees it
            Write-Host ""
            Write-Host "  Internal API authentication:" -ForegroundColor Cyan
            Write-Host "    1  Credentials + MFA   (username + password, MFA handled automatically)" -ForegroundColor White
            Write-Host "    2  Software passkey    (FIDO2/WebAuthn JSON key file)" -ForegroundColor White
            Write-Host ""
            $authChoice = Read-Host "  Auth method (1/2)"

            $p = @{}
            if ($effTenantId) { $p['TenantId'] = $effTenantId }

            if ($authChoice -eq '2') {
                $keyPath = Read-Host "  Passkey JSON file path"
                $p['PasskeyPath'] = $keyPath
                Connect-MDEInternal @p            } else {
                # Credential + MFA (default)
                # Password prompted securely by Connect-MDEInternal (Read-Host -AsSecureString)
                # MFA handled transparently (auto-TOTP, push notification, SMS)
                $p['Username'] = Read-Host "  Username (UPN)"
                $totpInput = Read-Host "  TOTP secret (base32, Enter to skip for push/SMS MFA)"
                if ($totpInput) { $p['TotpSecret'] = $totpInput }
                Connect-MDEInternal @p
            }
        }

    } else {
        #── Official mode ──────────────────────────────────────────────
        if ($script:Cfg) {
            _Out-Info "[Auth] Connecting via Official API (config)..."
            Connect-MDEOfficial -Config $Config
        } else {
            # No config — interactive prompts
            Write-Host ""
            Write-Host "  Official API authentication:" -ForegroundColor Cyan
            Write-Host "    1  Device code         (browser login, recommended for interactive use)" -ForegroundColor White
            Write-Host "    2  Client credentials  (app registration with client secret)" -ForegroundColor White
            Write-Host ""
            $authChoice = Read-Host "  Auth method (1/2)"
            $tid = Read-Host "  Tenant ID"
            $cid = Read-Host "  Client ID"
            if ($authChoice -eq '2') {
                $secret = Read-Host "  Client Secret" -AsSecureString
                $plainSecret = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret))
                Connect-MDEOfficial -TenantId $tid -ClientId $cid -ClientSecret $plainSecret
            } else {
                # Device code (default) — user authenticates via browser
                Connect-MDEOfficial -TenantIdDC $tid -ClientIdDC $cid -UseDeviceCode
            }
        }
    }

    # Apply runtime defaults from config
    if ($script:Cfg -and $script:Cfg.defaults) {
        $d = $script:Cfg.defaults
        if ($d.pollIntervalOfficial -gt 0) { $script:LR_PollIntervalOfficial = [int]$d.pollIntervalOfficial }
        if ($d.pollIntervalInternal -gt 0) { $script:LR_PollIntervalInternal = [int]$d.pollIntervalInternal }
        if ($d.commandTimeoutSeconds -gt 0){ $script:LR_CommandTimeout       = [int]$d.commandTimeoutSeconds }
    }

    # Auto-upload executor stubs to MDE Library
    _Out-Info "[Init] Checking library stubs..."
    try {
        Initialize-MDELibraryStubs
        _Out-Ok "[Init] Library stubs ready."
    } catch {
        _Out-Warn "[Init] Library stubs check skipped: $_"
    }
}
#endregion

#region ── Help system ───────────────────────────────────────────────────────
$script:HelpText = @{
    '' = @"

  MDE Live Response Shell v2.0 - Command Reference
  ═════════════════════════════════════════════════

  SHELL CONTROL
    help [command]            Show help (optionally for a specific command)
    help commands             List all native LR commands with descriptions
    mode [official|internal]  Show or switch API mode
    status                    Show connection status, auth, machine info
    disconnect                Disconnect current LR session (internal mode)
    exit / quit / q           Exit the shell

  MACHINE MANAGEMENT
    machines [refresh]        List machines and select one (refresh = force reload)
    connect [name|id]         Connect to a machine (by name substring or ID prefix)

  LIVE RESPONSE - NATIVE COMMANDS
    run <script> [args]       Run a script from the MDE Library
    getfile <path>            Download a file from the remote machine
    putfile <name>            Upload a file from library to remote working dir
    processes                 List running processes
    connections               List network connections
    cd <path>                 Change working directory (internal mode)
    trace                     Show diagnostic trace
    analyze <path>            Analyze a file on the remote machine
    remediate <path>          Remediate a file on the remote machine
    undo <actionId>           Undo a previous remediation action

  ARBITRARY COMMANDS
    <any command>             Execute on remote machine (whoami, ipconfig, etc.)
                              Auto-encoded via B64 executor stub

  LIBRARY
    library                   Show library files
    library refresh           Force-refresh library file list
    library upload <path>     Upload a local file to the MDE Library
    library delete <name>     Delete a file from the MDE Library

  ACTIONS
    actions                   List pending/in-progress actions for current machine
    actions all               List all recent actions
    actions cancel <id>       Cancel an action by ID (partial match OK)

  TIPS
    - Commands are B64-encoded and run via executor_b64.ps1 (Windows) or
      executor_b64.sh (Linux/macOS) - automatically selected by OS.
    - Internal mode: persistent session, 1s polling, near-realtime response.
    - Official mode: 2s polling, multi-command batching (up to 5 per call).
    - Rate limits handled transparently - no manual delays needed.
    - Type 'help <command>' for detailed help on any command.

"@

    'commands' = @"

  Native Live Response Commands
  ─────────────────────────────
  run <script> [args]     Run a script from the MDE Library on the machine
  getfile <path>          Download a file from the remote machine
  putfile <name>          Upload a file from library to remote working directory
  processes               List running processes on the machine
  connections             List active network connections
  cd <path>               Change the working directory (internal mode only)
  trace                   Show diagnostic trace information
  analyze <path>          Submit a file for deep analysis
  remediate <path>        Quarantine/remediate a file
  undo <actionId>         Undo a previous remediation action
  registry                Query registry keys/values (internal mode)
  scheduledtasks          List scheduled tasks (internal mode)
  persistence             Check common persistence locations (internal mode)

  All other input is treated as an arbitrary command and executed
  via the B64 executor stub (whoami, ipconfig, dir, cat, etc.).

"@

    'mode' = @"

  mode [official|internal]
  ────────────────────────
  Without arguments: displays the current API mode.
  With argument: switches to the specified mode and re-authenticates.

  Examples:
    mode              Show current mode
    mode official     Switch to Official API mode
    mode internal     Switch to Internal API mode

  Invalid values show an error. Valid values: 'official', 'internal'.

"@

    'machines' = @"

  machines [refresh]
  ──────────────────
  Fetches the machine list and displays a numbered table.
  Prompts you to select a machine by number or name substring.

  Options:
    machines          Use cached list (5-min cache)
    machines refresh  Force-refresh from API

  The list shows: machine name, OS, health status, last seen time.

"@

    'connect' = @"

  connect [name|id]
  ─────────────────
  Switch the active target machine.

  If a name or ID prefix is provided, selects the first match.
  If omitted, shows the machine picker (same as 'machines').

  If switching from another machine in internal mode, the old
  session is automatically disconnected first.

  Examples:
    connect                Show machine picker
    connect blackhat       Connect to machine matching 'blackhat'
    connect abc123         Connect by ID prefix

"@

    'disconnect' = @"

  disconnect
  ──────────
  Disconnects the current Live Response session (internal mode).
  Closes the persistent portal session for the current machine.
  Clears the machine selection so you can pick a new one.

  In official mode, there is no persistent session to disconnect,
  but the machine selection is still cleared.

"@

    'library' = @"

  library [subcommand]
  ────────────────────
  Manage the MDE Live Response script library.

  Subcommands:
    library                List all files in the library
    library refresh        Force-refresh the library list from API
    library upload <path>  Upload a local file to the library
    library delete <name>  Delete a file from the library by name

  Examples:
    library                      List library contents
    library upload ./myscript.ps1   Upload a script
    library delete old_script.ps1   Remove a script

  Note: executor_b64.ps1 and executor_b64.sh are auto-uploaded on connect.

"@

    'actions' = @"

  actions [subcommand]
  ────────────────────
  View and manage Live Response actions (command executions).

  Subcommands:
    actions              List InProgress/Pending actions for current machine
    actions all          List all recent actions across all machines
    actions cancel <id>  Cancel an action by ID (partial match OK)

  Examples:
    actions                          Show active actions
    actions all                      Show all recent actions
    actions cancel abc123            Cancel action starting with abc123

"@

    'getfile' = @"

  getfile <remote-path>
  ─────────────────────
  Download a file from the remote machine.
  The file is retrieved via the Official API download link mechanism.

  Examples:
    getfile C:\Windows\System32\drivers\etc\hosts
    getfile /etc/passwd

"@

    'putfile' = @"

  putfile <library-filename>
  ──────────────────────────
  Upload a file from the MDE Library to the remote machine's
  current working directory.

  The file must already exist in the library (use 'library upload' first).

  Examples:
    putfile myscript.ps1
    putfile config.json

"@

    'run' = @"

  run <scriptname> [args]
  ───────────────────────
  Execute a script from the MDE Library directly on the remote machine.
  The script must already be uploaded to the library.

  Arguments after the script name are passed through.

  Examples:
    run myscript.ps1
    run myscript.ps1 -Param1 value1
    run executor_b64.ps1 -B64 <encoded-string>

"@

    'status' = @"

  status
  ──────
  Display current shell state including:
    - API mode (official / internal)
    - Authentication method and status
    - Token expiry (official) or sccauth status (internal)
    - Session ID and age (internal mode)
    - Selected machine name, ID, and OS
    - Current working directory (internal mode)

"@

    'analyze' = @"

  analyze <file-path>
  ────────────────────
  Submit a file on the remote machine for deep analysis by MDE.

  Example:
    analyze C:\Users\Public\suspicious.exe

"@

    'exit' = @"

  exit / quit / q
  ────────────────
  Exit the shell. In internal mode, the current LR session
  is disconnected first (POST /close_session). A goodbye
  message is displayed.

"@

    'help' = @"

  help [topic]
  ────────────
  Show help for the shell or a specific command.

  Examples:
    help              Full command reference
    help commands     List all native LR commands
    help getfile      Help for the getfile command
    help library      Help for library management

"@

    'processes' = "Usage: processes`nList running processes on the target machine.`nShows PID, name, memory, CPU for all processes.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  processes"

    'connections' = "Usage: connections`nList active network connections on the target machine.`nShows local/remote addresses, ports, protocols, and owning processes.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  connections"

    'cd' = "Usage: cd <path>`nChange the working directory on the target machine.`nInternal mode: Updates the session working directory.`nOfficial mode: Wrapped in B64 executor (Set-Location).`n`nExamples:`n  cd C:\Windows\Temp`n  cd /tmp"

    'trace' = "Usage: trace -etl`nCapture a diagnostic ETW trace on the target machine.`nCollects system diagnostic data for analysis.`n`nBoth modes: Executes as native LR command.`nNote: Can take up to 10 minutes (600s timeout).`n`nExample:`n  trace -etl"

    'remediate' = "Usage: remediate file <path>`nRemediate a detected threat file on the target machine.`nQuarantines the specified file.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  remediate file C:\malware\suspicious.exe"

    'undo' = "Usage: undo file <path>`nUndo a previous remediation action.`nRestores a previously quarantined file.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  undo file C:\restored\file.exe"

    'registry' = "Usage: registry HKLM\<path>`nQuery registry keys and values on the target machine.`nRead-only — enumerates subkeys and values.`n`nBoth modes: Executes as native LR command.`n`nExamples:`n  registry HKLM\Software\Microsoft`n  registry HKLM\System\CurrentControlSet\Services"

    'scheduledtasks' = "Usage: scheduledtasks`nList scheduled tasks on the target machine.`nShows task names, status, triggers, and actions.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  scheduledtasks"

    'persistence' = "Usage: persistence`nCheck common persistence mechanisms on the target machine.`nScans autorun entries, services, scheduled tasks, and other persistence locations.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  persistence"
}

function _Show-Help {
    param([string]$Topic = '')
    $key = $Topic.ToLower().Trim()
    # Aliases
    if ($key -eq 'quit' -or $key -eq 'q') { $key = 'exit' }

    if ($script:HelpText.ContainsKey($key)) {
        Write-Host $script:HelpText[$key] -ForegroundColor Cyan
    } else {
        _Out-Warn "  No help available for '$Topic'. Type 'help' for the full command list."
    }
}
#endregion

#region ── Status ───────────────────────────────────────────────────────────
function _Show-Status {
    $mode = if ($script:ShellMode) { $script:ShellMode } else { '(not set)' }

    # Machine info
    $machineName = Get-CurrentMachineName
    $machineId   = Get-CurrentMachineId
    $machineOs   = Get-CurrentMachineOs
    $machineDisp = if ($machineName) { $machineName } else { '(none selected)' }
    $midDisp     = if ($machineId)   { $machineId   } else { '' }
    $osDisp      = if ($machineOs)   { $machineOs   } else { '' }

    # Auth state
    $authMethod = '(unknown)'
    $authState  = 'Not connected'
    $extraInfo  = ''

    if ($script:ShellMode -eq 'official') {
        $authMethod = 'OAuth2 Client Credentials / Device Code'
        if (Test-OfficialConnected) {
            $authState = 'Connected (token valid)'
            $expiry = $script:OfficialTokenExpiry
            if ($expiry -and $expiry -ne [datetime]::MinValue) {
                $remaining = $expiry - (Get-Date)
                $mins = [math]::Max(0, [int]$remaining.TotalMinutes)
                $extraInfo = "Token expires in ${mins}m"
            }
        } else {
            $authState = 'Not connected / token expired'
        }
    } elseif ($script:ShellMode -eq 'internal') {
        $authMethod = 'Internal (ESTS/Passkey/Credential+TOTP)'
        if (Test-InternalConnected) {
            $authState = 'Connected (portal session active)'
            # Session info
            if ($machineId -and $script:LR_Sessions -and $script:LR_Sessions[$machineId]) {
                $sess = $script:LR_Sessions[$machineId]
                $sid = $sess.SessionId
                if ($sid) {
                    $age = (Get-Date) - $sess.ConnectedAt
                    $ageStr = '{0:N0}m {1:N0}s' -f $age.TotalMinutes, $age.Seconds
                    $extraInfo = "Session: $($sid.Substring(0,8))... (age: $ageStr)"
                }
            }
        } else {
            $authState = 'Not connected'
        }
    }

    # CWD (internal mode)
    $cwdDisp = ''
    if ($script:ShellMode -eq 'internal' -and $machineId) {
        $cwdDisp = Get-LRCurrentDir -MachineId $machineId
    }

    Write-Host ""
    _Out-Divider
    Write-Host "  Mode        : $mode" -ForegroundColor Cyan
    Write-Host "  Auth Method : $authMethod" -ForegroundColor White

    $authColor = if ($authState -like 'Connected*') { 'Green' } else { 'Red' }
    Write-Host "  Auth Status : $authState" -ForegroundColor $authColor

    if ($extraInfo) {
        Write-Host "  Details     : $extraInfo" -ForegroundColor DarkGray
    }

    Write-Host "  Machine     : $machineDisp" -ForegroundColor White
    if ($midDisp)  { Write-Host "  Machine ID  : $midDisp" -ForegroundColor DarkGray }
    if ($osDisp)   { Write-Host "  OS          : $osDisp" -ForegroundColor White }
    if ($cwdDisp)  { Write-Host "  Working Dir : $cwdDisp" -ForegroundColor White }
    _Out-Divider
    Write-Host ""
}
#endregion

#region ── Disconnect ───────────────────────────────────────────────────────
function _Disconnect-Current {
    $mid = Get-CurrentMachineId
    if ($mid -and $script:LR_Sessions -and $script:LR_Sessions[$mid]) {
        $sid = $script:LR_Sessions[$mid].SessionId
        if ($sid) {
            try {
                Disconnect-LRSession -MachineId $mid
            } catch {}
        }
        _Out-Ok "[Session] Disconnected."
    } else {
        if ($script:ShellMode -eq 'internal') {
            _Out-Info "[Session] No active session to disconnect."
        } else {
            _Out-Info "[Session] Official mode has no persistent session."
        }
    }
    # Clear machine selection
    $script:CurrentMachineId   = $null
    $script:CurrentMachineName = $null
    $script:CurrentMachineOs   = $null
    $script:CurrentDeviceId    = $null
}
#endregion

#region ── Command dispatch ─────────────────────────────────────────────────
function _Dispatch {
    param([string]$Line)

    $trimmed = $Line.Trim()
    if (-not $trimmed) { return }

    # Split into verb + up to 2 more tokens
    $tokens = $trimmed -split '\s+', 3
    $verb   = $tokens[0].ToLower()
    $arg1   = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }
    $rest   = if ($tokens.Count -gt 2) { $tokens[2] } else { '' }

    switch ($verb) {
        #── Shell control ─────────────────────────────────────────────
        { $_ -in @('exit','quit','q') } {
            # Disconnect internal session before exiting
            $mid = Get-CurrentMachineId
            if ($mid -and $script:ShellMode -eq 'internal' -and $script:LR_Sessions -and $script:LR_Sessions[$mid]) {
                $sid = $script:LR_Sessions[$mid].SessionId
                if ($sid) {
                    try {
                        Disconnect-LRSession -MachineId $mid
                    } catch {}
                    $script:LR_Sessions.Remove($mid)
                }
                _Out-Ok "[Session] Disconnected."
            }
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
                _Out-Info "  Current mode: $modeDisplay"
            } elseif ($arg1.ToLower() -in @('official','internal')) {
                $newMode = $arg1.ToLower()
                if ($newMode -eq $script:ShellMode) {
                    _Out-Info "  Already in $newMode mode."
                } else {
                    _Disconnect-Current
                    $script:ShellMode = $newMode
                    _Out-Info "  Mode switched to: $script:ShellMode"
                    _Out-Info "  Re-authenticating..."
                    try {
                        _Connect -Reauth
                        _Out-Ok "  Connected in $script:ShellMode mode."
                    } catch {
                        _Out-Error "Re-authentication failed: $_"
                    }
                }
            } else {
                _Out-Error "Invalid mode. Use 'official' or 'internal'."
            }
            return
        }

        'disconnect' {
            _Disconnect-Current
            return
        }

        #── Machine management ────────────────────────────────────────
        'machines' {
            $forceRefresh = ($arg1.ToLower() -eq 'refresh')
            if ($forceRefresh) {
                Show-MDEMachines -Force | Out-Null
            } else {
                Show-MDEMachines | Out-Null
            }
            # Prompt for selection after displaying
            $query = Read-Host "  Select machine (number or name, Enter to skip)"
            if ($query.Trim()) {
                Select-MDEMachine -Query $query | Out-Null
            }
            return
        }

        'connect' {
            # Auto-disconnect old session when switching machines
            $oldMid = Get-CurrentMachineId
            if ($oldMid -and $script:ShellMode -eq 'internal') {
                try { Disconnect-LRSession -MachineId $oldMid } catch {}
                _Out-Info "[Session] Previous session disconnected."
            }
            $q = if ($arg1) { "$arg1 $rest".Trim() } else { '' }
            Select-MDEMachine -Query $q | Out-Null
            return
        }

        #── Library ────────────────────────────────────────────────────
        'library' {
            switch ($arg1.ToLower()) {
                'upload' {
                    if (-not $rest) { _Out-Error "Usage: library upload <local-path>"; return }
                    try {
                        Add-MDELibraryFile -Path $rest
                        _Out-Ok "[Library] Uploaded: $rest"
                    } catch { _Out-Error "$_" }
                }
                'delete' {
                    if (-not $rest) { _Out-Error "Usage: library delete <filename>"; return }
                    try {
                        Remove-MDELibraryFile -FileName $rest
                        _Out-Ok "[Library] Deleted: $rest"
                    } catch { _Out-Error "$_" }
                }
                'refresh' {
                    Show-MDELibrary -Force
                }
                default {
                    Show-MDELibrary
                }
            }
            return
        }

        #── Actions ────────────────────────────────────────────────────
        'actions' {
            switch ($arg1.ToLower()) {
                'all' {
                    Show-MDEActions -StatusFilter @('All')
                }
                'cancel' {
                    if (-not $rest) { _Out-Error "Usage: actions cancel <id>"; return }
                    try {
                        Stop-MDEAction -ActionId $rest
                        _Out-Ok "[Actions] Cancelled: $rest"
                    } catch { _Out-Error "$_" }
                }
                'list' {
                    Show-MDEActions
                }
                default {
                    Show-MDEActions
                }
            }
            return
        }

        #── Everything else: remote execution ─────────────────────────
        default {
            if (-not (Test-MachineSelected)) {
                _Out-Error "No machine selected. Use 'machines' to pick one, or 'connect <name>' to connect directly."
                return
            }

            $mid  = Get-CurrentMachineId
            $name = Get-CurrentMachineName
            $os   = Get-CurrentMachineOs

            try {
                if ($script:ShellMode -eq 'internal') {
                    $result = Invoke-LRCommandInternal -MachineId $mid -DeviceName $name `
                        -Command $trimmed -OsPlatform $os
                    if ($result.Output) {
                        _Out-Ok $result.Output
                    }
                    if ($result.Error) {
                        _Out-Error $result.Error
                    }
                    if ($result.Status -and $result.Status -notin @('Succeeded','')) {
                        _Out-Warn "Status: $($result.Status)"
                    }
                    $ec = if ($result.ExitCode) { $result.ExitCode } else { 0 }
                    if ($ec -ne 0) { _Out-Warn "[Exit code: $ec]" }
                } else {
                    $results = Invoke-LRCommandOfficial -MachineId $mid -Command @($trimmed) -OsPlatform $os
                    foreach ($r in $results) {
                        if ($r.Output) {
                            _Out-Ok $r.Output
                        }
                        if ($r.Error) {
                            _Out-Error $r.Error
                        }
                        if ($r.Status -and $r.Status -notin @('Succeeded','')) {
                            _Out-Warn "Status: $($r.Status)"
                        }
                        $ec = if ($r.ExitCode) { $r.ExitCode } else { 0 }
                        if ($ec -ne 0) { _Out-Warn "[Exit code: $ec]" }
                    }
                }
            } catch {
                _Out-Error "$_"
            }
        }
    }
}
#endregion

#region ── Prompt builder ──────────────────────────────────────────────────
function _Get-Prompt {
    $machineName = Get-CurrentMachineName
    $machineDisp = if ($machineName) { $machineName } else { '(no machine)' }
    $modeTag     = if ($script:ShellMode -eq 'internal') { 'INT' } else { 'API' }

    if ($script:ShellMode -eq 'internal') {
        $mid = Get-CurrentMachineId
        $cwd = if ($mid) { Get-LRCurrentDir -MachineId $mid } else { '' }
        $cwdPart = if ($cwd) { " $cwd" } else { '' }
        return "[$modeTag $machineDisp]$cwdPart> "
    } else {
        return "[$modeTag $machineDisp]> "
    }
}
#endregion

#region ── Main entry point ─────────────────────────────────────────────────

# Show banner
_Banner

# Authenticate
try {
    _Connect
} catch {
    _Out-Error "Authentication failed: $_"
    exit 1
}

# Machine selection
if ($Machine) {
    if (-not (Select-MDEMachine -Query $Machine)) {
        _Out-Error "Machine '$Machine' not found."
        exit 1
    }
} else {
    _Out-Info "Select a target machine:"
    Select-MDEMachine -Query '' | Out-Null
}

# Non-interactive single command mode
if ($Command) {
    if (-not (Test-MachineSelected)) { exit 1 }
    $mid  = Get-CurrentMachineId
    $name = Get-CurrentMachineName
    $os   = Get-CurrentMachineOs
    try {
        if ($script:ShellMode -eq 'internal') {
            $r = Invoke-LRCommandInternal -MachineId $mid -DeviceName $name `
                -Command $Command -OsPlatform $os
            if ($r.Output) { Write-Output $r.Output }
            if ($r.Error)  { Write-Error $r.Error }
            $exitCode = if ($null -ne $r.ExitCode) { $r.ExitCode } else { 0 }
            exit $exitCode
        } else {
            $results = Invoke-LRCommandOfficial -MachineId $mid -Command @($Command) -OsPlatform $os
            foreach ($r in $results) {
                if ($r.Output) { Write-Output $r.Output }
                if ($r.Error)  { Write-Error $r.Error }
            }
            $lastCode = 0
            if ($results -and $results.Count -gt 0) {
                $last = $results[$results.Count - 1]
                if ($null -ne $last.ExitCode) { $lastCode = $last.ExitCode }
            }
            exit $lastCode
        }
    } catch {
        Write-Error "$_"
        exit 1
    }
}

# PSReadLine: disable history saving for security
if (Get-Module PSReadLine -ErrorAction SilentlyContinue) {
    Set-PSReadLineOption -HistorySaveStyle SaveNothing -ErrorAction SilentlyContinue
}

# Interactive REPL
$script:ShellRunning = $true
Write-Host ""

while ($script:ShellRunning) {
    $prompt = _Get-Prompt
    try {
        $inputLine = Read-Host -Prompt $prompt
    } catch {
        # Ctrl+C / EOF
        break
    }
    if (-not $inputLine -or -not $inputLine.Trim()) { continue }
    try {
        _Dispatch -Line $inputLine
    } catch {
        _Out-Error "$_"
    }
}

# Final cleanup
_Out-Info "Session ended. Goodbye."
#endregion
