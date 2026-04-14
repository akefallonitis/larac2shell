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
    pwsh -File Invoke-MDEShell.ps1 -Mode official -Config ./config/shell-config.json -Machine 'myhost' -Command 'whoami'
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
    Write-Host "  ║   LaraC2 Shell  v2.0                     ║" -ForegroundColor Cyan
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
    Write-Host ""
    Write-Host "    Internal API  (security.microsoft.com — near real-time, ~2-5s/cmd)" -ForegroundColor Yellow
    Write-Host "    1  Credentials + MFA        username + password, TOTP/push/SMS [auto-refresh]" -ForegroundColor White
    Write-Host "    2  Software passkey          FIDO2/WebAuthn JSON key file [auto-refresh]" -ForegroundColor White
    Write-Host "    3  ESTS cookie               ESTSAUTHPERSISTENT from browser (~24hr)" -ForegroundColor White
    Write-Host "    4  Temporary Access Pass     one-time admin-issued code" -ForegroundColor White
    Write-Host "    5  Direct sccauth + XSRF     cookies from browser DevTools (~1hr)" -ForegroundColor White
    Write-Host ""
    Write-Host "    Official API  (api.securitycenter.microsoft.com — CI/CD ready, ~20-60s/cmd)" -ForegroundColor Yellow
    Write-Host "    6  Device code               browser login (interactive)" -ForegroundColor White
    Write-Host "    7  Client credentials        app registration with client secret" -ForegroundColor White
    Write-Host ""
    $choice = Read-Host "  Auth method (1-7)"
    switch ($choice) {
        { $_ -in @('1','2','3','4','5') -or $_ -eq 'internal' } { $script:ShellMode = 'internal' }
        { $_ -in @('6','7') -or $_ -eq 'official' }             { $script:ShellMode = 'official' }
        default                                                   { $script:ShellMode = 'internal' }
    }
    # Store auth choice so _Connect can skip its own menu
    $script:_authChoice = $choice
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
        # CLI params override interactive menu
        $effPasskeyPath = if ($PasskeyPath) { $PasskeyPath } else { '' }

        if ($effPasskeyPath) {
            _Out-Info "[Auth] Connecting via software passkey..."
            Connect-MDEInternal -PasskeyPath $effPasskeyPath
        } else {
            # Use pre-selected auth choice from _Select-Mode, or prompt if reauth
            $authChoice = $script:_authChoice
            if (-not $authChoice -or $Reauth) {
                Write-Host ""
                Write-Host "  Internal API authentication (no browser required):" -ForegroundColor Cyan
                Write-Host "    1  Credentials + MFA        (username + password, TOTP/push/SMS) [auto-refresh]" -ForegroundColor White
                Write-Host "    2  Software passkey          (FIDO2/WebAuthn JSON key file) [auto-refresh]" -ForegroundColor White
                Write-Host "    3  ESTS cookie               (ESTSAUTHPERSISTENT from browser, ~24hr)" -ForegroundColor White
                Write-Host "    4  Temporary Access Pass     (one-time admin-issued code)" -ForegroundColor White
                Write-Host "    5  Direct sccauth + XSRF     (cookies from browser DevTools, ~1hr)" -ForegroundColor White
                Write-Host ""
                $authChoice = Read-Host "  Auth method (1-5)"
            }
            $script:_authChoice = $null  # consume the pre-selection

            $p = @{}

            switch ($authChoice) {
                '2' {
                    $keyPath = Read-Host "  Passkey JSON file path"
                    $p['PasskeyPath'] = $keyPath
                    Connect-MDEInternal @p
                }
                '3' {
                    $cookie = Read-Host "  ESTSAUTHPERSISTENT cookie value"
                    $p['EstsCookie'] = $cookie
                    Connect-MDEInternal @p
                }
                '4' {
                    $tapUser = Read-Host "  Username (UPN)"
                    if (-not $TenantId) {
                        $resolved = _Int_ResolveTenantId -Username $tapUser
                        if ($resolved) { $p['TenantId'] = $resolved }
                    }
                    $tapCode = Read-Host "  Temporary Access Pass" -AsSecureString
                    $p['TapUsername'] = $tapUser
                    $p['TapCode'] = $tapCode
                    Connect-MDEInternal @p
                }
                '5' {
                    $scc = Read-Host "  sccauth cookie value"
                    $xsrf = Read-Host "  XSRF-TOKEN value (URL-decoded)"
                    $p['SccAuthCookie'] = $scc
                    if ($xsrf) { $p['XsrfToken'] = $xsrf }
                    Connect-MDEInternal @p
                }
                default {
                    # Credential + MFA (option 1 / default)
                    $p['Username'] = Read-Host "  Username (UPN)"
                    $totpInput = Read-Host "  TOTP secret (base32, Enter to skip for push/SMS)"
                    if ($totpInput) { $p['TotpSecret'] = $totpInput }
                    Connect-MDEInternal @p
                }
            }
        }

    } else {
        #── Official mode ──────────────────────────────────────────────
        if ($script:Cfg) {
            _Out-Info "[Auth] Connecting via Official API (config)..."
            Connect-MDEOfficial -Config $Config
        } else {
            # Use pre-selected auth choice from _Select-Mode, or prompt if reauth
            $authChoice = $script:_authChoice
            if (-not $authChoice -or $Reauth) {
                Write-Host ""
                Write-Host "  Official API authentication:" -ForegroundColor Cyan
                Write-Host "    6  Device code         (browser login, interactive)" -ForegroundColor White
                Write-Host "    7  Client credentials  (app registration with client secret)" -ForegroundColor White
                Write-Host ""
                $authChoice = Read-Host "  Auth method (6/7)"
            }
            $script:_authChoice = $null

            $tid = Read-Host "  Tenant ID"
            $cid = Read-Host "  Client ID"
            if ($authChoice -eq '7') {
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

    # Pre-flight: check LR configuration (internal mode only)
    if ($script:ShellMode -eq 'internal') {
        try {
            $lrConfig = Get-MDELiveResponseConfig
            if ($lrConfig -and $lrConfig.AllowUnsignedScripts -eq $false) {
                _Out-Warn "[Init] Unsigned script execution is DISABLED in this tenant."
                _Out-Warn "[Init] Custom scripts (including executor stubs) may be blocked."
                _Out-Warn "[Init] Ask your MDE admin to enable: Settings > Endpoints > Advanced Features > Live Response unsigned script execution"
            }
        } catch {
            Write-Verbose "[Init] LR config check failed: $_"
        }
    }

    # Auto-upload executor stubs to MDE Library
    _Out-Info "[Init] Checking library stubs..."
    $script:StubsReady = $false
    try {
        Initialize-MDELibraryStubs
        _Out-Ok "[Init] Library stubs ready."
        $script:StubsReady = $true
    } catch {
        _Out-Warn "[Init] Library stubs check failed: $_"
        _Out-Warn "[Init] Arbitrary commands (whoami, dir, etc.) will not work until executor stubs are uploaded."
        _Out-Warn "[Init] Run 'disconnect' then 'connect' to retry, or upload stubs/executor_b64.ps1 and stubs/executor_b64.sh manually via 'library upload'."
    }
}
#endregion

#region ── Help system ───────────────────────────────────────────────────────
$script:HelpText = @{
    '' = @"

  LaraC2 Shell v2.0 - Command Reference
  ═════════════════════════════════════════════════

  SHELL
    help [command]            Show help (optionally for a specific command)
    status                    Show connection status, auth, machine info
    mode                      Show current API mode
    mode internal|official    Switch mode (disconnects session + re-auths)
    config                    Show Live Response configuration
    connect [name|id]         Re-authenticate / select a machine
    disconnect                Disconnect current LR session (internal mode)
    exit / quit / q           Exit the shell

  MACHINES
    machines [refresh]        List machines and select one (refresh = force reload)

  SESSIONS
    session                   Show current session info
    session list              Show all cached sessions

  LIBRARY
    library                   Show library files
    library refresh           Force-refresh library file list
    library upload <path>     Upload a local file to the MDE Library
    library delete <name>     Delete a file from the MDE Library
    library download <name>   Download a file's content from the library

  ACTIONS
    actions                   List pending/in-progress actions for current machine
    actions all               List all recent actions
    actions cancel <id>       Cancel an action by ID (partial match OK)

  MULTI-MACHINE
    multi [-filter <pat>] [-top N] <command>
                              Execute a command on multiple machines

  LIVE RESPONSE - NATIVE COMMANDS (25 total)
    run, getfile, putfile, processes, connections, cd, dir, findfile,
    trace, analyze, remediate, undo, registry, scheduledtasks,
    persistence, drivers, services, startupfolders, fileinfo, prefetch,
    log, jobs, fg, status, library
    Type 'help commands' for descriptions.

  ALIASES
    ls -> dir, ps -> processes, download -> getfile,
    netstat -> connections, process -> processes

  ARBITRARY COMMANDS
    <any command>             Execute on remote machine (whoami, ipconfig, etc.)
                              Auto-encoded via B64 executor stub

  TIPS
    - Commands are B64-encoded and run via executor_b64.ps1 (Windows) or
      executor_b64.sh (Linux/macOS) - automatically selected by OS.
    - Internal mode: persistent session, 1s polling, near-realtime response.
    - Official mode: 2s polling, multi-command batching (up to 5 per call).
    - Rate limits handled transparently - no manual delays needed.
    - Type 'help <command>' for detailed help on any command.

"@

    'commands' = @"

  Native Live Response Commands (25 total)
  ────────────────────────────────────────
  run <script> [args]     Run a script from the MDE Library on the machine
  getfile <path>          Download a file from the remote machine
  putfile <name>          Upload a file from library to remote working directory
  processes               List running processes on the machine
  connections             List active network connections
  cd <path>               Change the working directory (internal mode only)
  dir [path]              List directory contents
  findfile <name>         Search for a file by name across all drives
  trace                   Show diagnostic trace information
  analyze <path>          Submit a file for deep analysis
  remediate <path>        Quarantine/remediate a file
  undo <actionId>         Undo a previous remediation action
  registry <key>          Query registry keys/values
  scheduledtasks          List scheduled tasks
  persistence             Check common persistence locations
  drivers                 List loaded drivers
  services                List Windows services
  startupfolders          List startup folder contents
  fileinfo <path>         Get detailed file information
  prefetch                List prefetch data (Windows)
  log                     View diagnostic logs
  jobs                    List background jobs (internal mode)
  fg <jobId>              Foreground a background job (internal mode)
  status                  Show command status
  library                 Show library files (see also: library upload/delete/download)

  Aliases: ls->dir, ps->processes, download->getfile,
           netstat->connections, process->processes

  All other input is treated as an arbitrary command and executed
  via the B64 executor stub (whoami, ipconfig, cat, etc.).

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
  Re-authenticate (if session expired) and select a target machine.

  If your session has expired, 'connect' automatically re-launches the
  authentication menu (Credentials+MFA, Passkey, ESTS cookie, or TAP).

  If a name or ID prefix is provided, selects the first match.
  If omitted, shows the machine picker (same as 'machines').

  If switching from another machine in internal mode, the old
  session is automatically disconnected first.

  Examples:
    connect                Show machine picker
    connect myhost       Connect to machine matching 'myhost'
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
    library                  List all files in the library
    library refresh          Force-refresh the library list from API
    library upload <path>    Upload a local file to the library
    library delete <name>    Delete a file from the library by name
    library download <name>  Download a file's content from the library

  Examples:
    library                         List library contents
    library upload ./myscript.ps1   Upload a script
    library delete old_script.ps1   Remove a script
    library download myscript.ps1   Download a script's content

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

    'remediate' = "Usage: remediate file <path>`nRemediate a detected threat file on the target machine.`nQuarantines the specified file.`n`nBoth modes: Executes as native LR command.`n`nExamples:`n  remediate file C:\malware\suspicious.exe`n  remediate file /tmp/malicious.sh"

    'undo' = "Usage: undo file <path>`nUndo a previous remediation action.`nRestores a previously quarantined file.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  undo file C:\restored\file.exe"

    'registry' = "Usage: registry HKLM\<path>`nQuery registry keys and values on the target machine (Windows only).`nRead-only -- enumerates subkeys and values.`n`nBoth modes: Executes as native LR command.`nNote: Windows targets only.`n`nExamples:`n  registry HKLM\Software\Microsoft`n  registry HKLM\System\CurrentControlSet\Services"

    'scheduledtasks' = "Usage: scheduledtasks`nList scheduled tasks on the target machine.`nWindows: Shows task names, status, triggers, and actions.`nLinux: Lists cron jobs and systemd timers.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  scheduledtasks"

    'persistence' = "Usage: persistence`nCheck common persistence mechanisms on the target machine.`nWindows: Scans autorun entries, services, scheduled tasks, startup folders.`nLinux/macOS: Checks cron, systemd, init scripts, and profile files.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  persistence"

    'dir' = "Usage: dir [path]`nList directory contents on the target machine.`nShows files and subdirectories in the specified or current directory.`n`nBoth modes: Executes as native LR command.`n`nExamples:`n  dir`n  dir C:\Windows\Temp`n  dir /etc"

    'findfile' = "Usage: findfile <filename>`nSearch for a file by name on the target machine.`nSearches across all drives/volumes. Can take several minutes.`nTimeout: 300s (5 minutes).`n`nBoth modes: Executes as native LR command.`n`nExample:`n  findfile suspicious.exe"

    'drivers' = "Usage: drivers`nList loaded drivers on the target machine (Windows).`nShows driver name, path, and status.`n`nBoth modes: Executes as native LR command.`nNote: Windows targets only.`n`nExample:`n  drivers"

    'services' = "Usage: services`nList services on the target machine.`nWindows: Shows service name, display name, status, and start type.`nLinux/macOS: Lists running daemons and services.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  services"

    'startupfolders' = "Usage: startupfolders`nList startup folder contents on the target machine (Windows).`nShows files in common startup locations for all users.`n`nBoth modes: Executes as native LR command.`nNote: Windows targets only.`n`nExample:`n  startupfolders"

    'log' = "Usage: log`nView diagnostic logs on the target machine.`n`nBoth modes: Executes as native LR command.`n`nExample:`n  log"

    'prefetch' = "Usage: prefetch`nList prefetch data on the target machine.`nShows recently executed programs (Windows only).`n`nBoth modes: Executes as native LR command.`n`nExample:`n  prefetch"

    'fileinfo' = "Usage: fileinfo <path>`nGet detailed file information on the target machine.`nShows size, timestamps, attributes, hash, and digital signature.`nFile size limit: 30 GB.`n`nBoth modes: Executes as native LR command.`n`nExamples:`n  fileinfo C:\Windows\System32\cmd.exe`n  fileinfo /usr/bin/bash"

    'jobs' = "Usage: jobs`nList background jobs in the current LR session.`n`nInternal mode only.`n`nExample:`n  jobs"

    'fg' = "Usage: fg <jobId>`nBring a background job to the foreground.`n`nInternal mode only.`n`nExample:`n  fg 1"

    'aliases' = @"

  Command Aliases
  ───────────────
  The following aliases are supported:

    ls        -> dir           List directory contents
    ps        -> processes     List running processes
    download  -> getfile       Download a file from remote machine
    process   -> processes     List running processes
    netstat   -> connections   List network connections

  Aliases are resolved before command execution. Both the alias
  and the full command name work identically.

"@

    'multi' = "Usage: multi [options] <command>`nExecute a command on multiple machines simultaneously.`n`nOptions:`n  -top N        Run on first N active machines`n  -filter <pat> Run on machines matching name pattern`n  (no option)   Run on ALL active machines`n`nExamples:`n  multi whoami`n  multi -top 3 hostname`n  multi -filter ws* processes`n  multi -filter *linux* id`n`nResults show MachineName, Status, Time, and Output preview.`nInternal API: Uses persistent sessions (2-5s per machine).`nOfficial API: Creates separate actions (15-30s per machine).`nLimit: 10 concurrent sessions per user (Internal API)."

    'config' = @"

  config
  ──────
  Show the Live Response configuration for the current tenant.
  Displays whether unsigned script execution is allowed and
  whether Live Response is enabled.

  This command queries the MDE API for the current LR settings.
  Useful for verifying that custom scripts (including executor
  stubs) will be accepted before running commands.

  Both modes: Works in internal and official API modes.

  Example:
    config

"@

    'session' = @"

  session [list]
  ──────────────
  Inspect Live Response sessions.

  Subcommands:
    session              Show current session info (machine, age, CWD)
    session list         Show all cached sessions with age and idle time

  Examples:
    session              Current session details
    session list         All active sessions

"@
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

#region ── Result display helper ────────────────────────────────────────────
function _Display-Result {
    param($Result)

    # Display output
    if ($Result.Output) {
        _Out-Ok $Result.Output
    }

    # Display errors from the command itself
    if ($Result.Error) {
        _Out-Error $Result.Error
    }

    # Handle server-reported status with user-friendly messages
    $status = if ($Result.Status) { $Result.Status } else { '' }
    switch -Regex ($status) {
        'Succeeded|Completed' {
            if (-not $Result.Output -and -not $Result.Error) {
                _Out-Info "[Command completed with no output]"
            }
        }
        'TimeOut|Timeout' {
            _Out-Warn "[Timeout] The MDE server timed out this command."
            _Out-Info "  The command ran too long on the target machine."
            _Out-Info "  For long operations: findfile, analyze, trace may take 10-30 minutes."
            _Out-Info "  Check 'actions list' to see if it's still processing."
        }
        'Failed' {
            _Out-Error "[Failed] Command failed on the target machine."
            if ($Result.Error -match 'not recognized|CommandNotFound') {
                _Out-Info "  The command was not found. Use native LR commands or PowerShell/bash syntax."
            } elseif ($Result.Error -match 'Access.*denied|permission') {
                _Out-Info "  Access denied on the target. Live Response runs as SYSTEM but some operations are restricted."
            }
        }
        'Cancelled' {
            _Out-Warn "[Cancelled] Command was cancelled."
            _Out-Info "  Check 'actions list' to see who cancelled it."
        }
        'Pending|InProgress' {
            _Out-Info "[In Progress] Command is still running on the target machine."
            _Out-Info "  Check 'actions list' to monitor progress."
        }
        default {
            if ($status -and $status -notin @('','Succeeded','Completed')) {
                _Out-Warn "[Status: $status]"
            }
            if (-not $Result.Output -and -not $Result.Error -and -not $status) {
                _Out-Info "[Command completed with no output]"
            }
        }
    }

    # Show non-zero exit codes
    $ec = if ($null -ne $Result.ExitCode) { $Result.ExitCode } else { 0 }
    if ($ec -ne 0) { _Out-Warn "[Exit code: $ec] — the inner command returned an error" }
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
            # If not authenticated, re-authenticate first
            $needsAuth = $false
            if ($script:ShellMode -eq 'internal' -and -not (Test-InternalConnected)) { $needsAuth = $true }
            if ($script:ShellMode -eq 'official' -and -not (Test-OfficialConnected)) { $needsAuth = $true }

            if ($needsAuth) {
                _Out-Info "Session expired — re-authenticating..."
                try {
                    _Connect -Reauth
                    _Out-Ok "Re-authenticated successfully."
                } catch {
                    _Out-Error "Re-authentication failed: $_"
                    return
                }
            }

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
                'download' {
                    if (-not $rest) { _Out-Error "Usage: library download <filename>"; return }
                    try {
                        $content = Get-MDELibraryFileContent -FileName $rest
                        if ($content) { _Out-Ok $content } else { _Out-Info "[Library] No content returned." }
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

        #── Multi-machine execution ───────────────────────────────────
        'multi' {
            if (-not (Test-OfficialConnected) -and -not (Test-InternalConnected)) {
                _Out-Error "Not connected. Run 'connect' first."
                return
            }
            if (-not $rest) {
                _Out-Error "Usage: multi <command>  or  multi -filter <pattern> <command>"
                _Out-Info "  multi whoami              Run on all active machines"
                _Out-Info "  multi -top 3 whoami       Run on first 3 active"
                _Out-Info "  multi -filter ws* whoami  Run on machines matching pattern"
                return
            }
            # Parse options
            $multiArgs = $rest
            $topN = 0
            $filterPattern = ''
            if ($multiArgs -match '^-top\s+(\d+)\s+(.+)$') {
                $topN = [int]$Matches[1]
                $multiArgs = $Matches[2]
            }
            elseif ($multiArgs -match '^-filter\s+(\S+)\s+(.+)$') {
                $filterPattern = $Matches[1]
                $multiArgs = $Matches[2]
            }
            $targets = Get-MDEMachines | Where-Object { $_.healthStatus -eq 'Active' }
            if ($filterPattern) { $targets = $targets | Where-Object { $_.computerDnsName -like $filterPattern } }
            if ($topN -gt 0) { $targets = $targets | Select-Object -First $topN }
            if (-not $targets -or $targets.Count -eq 0) {
                _Out-Error "No active machines found matching criteria."
                return
            }
            _Out-Info "[Multi] Running '$multiArgs' on $($targets.Count) machine(s)..."
            $targets | Invoke-LRCommandMultiMachine -Command $multiArgs | Format-Table MachineName, Status, TimeMs, @{L='Output';E={if($_.Output){$_.Output.Trim().Substring(0,[Math]::Min(60,$_.Output.Trim().Length))}}} -AutoSize
            return
        }

        #── Config check ──────────────────────────────────────────────
        'config' {
            try {
                $cfg = Get-MDELiveResponseConfig -Force
                if ($cfg) {
                    Write-Host ""
                    _Out-Divider
                    Write-Host "  Live Response Configuration" -ForegroundColor Cyan
                    _Out-Divider
                    Write-Host "  Unsigned scripts : $(if ($cfg.AllowUnsignedScripts) { 'Allowed' } else { 'BLOCKED' })" -ForegroundColor $(if ($cfg.AllowUnsignedScripts) { 'Green' } else { 'Red' })
                    Write-Host "  LR enabled       : $($cfg.IsEnabled)" -ForegroundColor White
                    _Out-Divider
                    Write-Host ""
                }
            } catch { _Out-Error "$_" }
            return
        }

        #── Session management ────────────────────────────────────────
        'session' {
            switch ($arg1.ToLower()) {
                'list' {
                    # Show all cached sessions
                    if (-not $script:LR_Sessions -or $script:LR_Sessions.Count -eq 0) { _Out-Info "No active sessions."; return }
                    foreach ($key in $script:LR_Sessions.Keys) {
                        $s = $script:LR_Sessions[$key]
                        $age = [math]::Floor(((Get-Date) - $s.ConnectedAt).TotalMinutes)
                        $idle = [math]::Floor(((Get-Date) - $s.LastUsedAt).TotalMinutes)
                        Write-Host "  $($s.SessionId.Substring(0,8))...  $($s.OsPlatform.PadRight(12))  age=${age}m  idle=${idle}m  cwd=$($s.CurrentDir)" -ForegroundColor DarkGray
                    }
                }
                default {
                    # Show current session info
                    $mid = Get-CurrentMachineId
                    if (-not $mid) { _Out-Warn "No machine selected."; return }
                    if ($script:LR_Sessions -and $script:LR_Sessions[$mid]) {
                        $s = $script:LR_Sessions[$mid]
                        $age = [math]::Floor(((Get-Date) - $s.ConnectedAt).TotalMinutes)
                        $idle = [math]::Floor(((Get-Date) - $s.LastUsedAt).TotalMinutes)
                        _Out-Info "  Session ID : $($s.SessionId)"
                        _Out-Info "  Machine    : $(Get-CurrentMachineName) ($(Get-CurrentMachineOs))"
                        _Out-Info "  Connected  : ${age}m ago"
                        _Out-Info "  Last used  : ${idle}m ago"
                        _Out-Info "  CWD        : $($s.CurrentDir)"
                        _Out-Info "  Commands   : $($s.CommandDefs.Count) available"
                    } else {
                        _Out-Info "  No active session for $(Get-CurrentMachineName). Next command will auto-connect."
                    }
                }
            }
            return
        }

        #── Mode (show / switch inline) ───────────────────────────────
        'mode' {
            $currentLabel = if ($script:ShellMode -eq 'internal') { 'Internal API' }
                            elseif ($script:ShellMode -eq 'official') { 'Official API' }
                            else { '(not set)' }

            if (-not $arg1) {
                _Out-Info "Current mode: $currentLabel"
                _Out-Info "Switch with: 'mode internal' or 'mode official'."
                return
            }

            $target = $arg1.ToLower()
            if ($target -notin @('internal','official')) {
                _Out-Error "Usage: mode [internal|official]. Current mode: $currentLabel."
                return
            }

            if ($script:ShellMode -eq $target) {
                _Out-Info "Already in $currentLabel."
                return
            }

            _Out-Info "[Mode] Switching from $currentLabel to $target..."

            # Tear down current auth/session state before switching
            $oldMid = Get-CurrentMachineId
            if ($oldMid -and $script:ShellMode -eq 'internal' -and $script:LR_Sessions -and $script:LR_Sessions[$oldMid]) {
                try { Disconnect-LRSession -MachineId $oldMid } catch {}
                $script:LR_Sessions.Remove($oldMid)
            }
            $script:CurrentMachineId   = $null
            $script:CurrentMachineName = $null

            # Reset auth state for the OLD mode so the shell can't accidentally use it
            if ($script:ShellMode -eq 'internal') {
                $script:Int_Session      = $null
                $script:Int_Headers      = @{}
                $script:Int_Connected    = $false
                $script:Int_ReauthParams = $null
                $script:Int_AuthMethod   = $null
            } else {
                $script:OfficialToken         = $null
                $script:OfficialTokenExpiry   = [datetime]::MinValue
                $script:OfficialHeaders       = $null
                $script:OfficialRefreshParams = $null
            }

            # Set target mode and re-run auth (Reauth forces the per-mode auth prompt)
            $script:ShellMode   = $target
            $script:_authChoice = $null
            try {
                _Connect -Reauth
                _Out-Ok "[Mode] Now in $($target) mode."
            } catch {
                _Out-Error "[Mode] Authentication failed: $_"
                return
            }

            _Out-Info "Run 'machines' to list targets or 'connect <name|id>' to select one."
            return
        }

        #── Everything else: remote execution ─────────────────────────
        default {
            if (-not (Test-MachineSelected)) {
                _Out-Error "No machine selected. Use 'machines' to pick one, or 'connect <name>' to connect directly."
                return
            }

            # Check if stubs are ready for non-native commands
            $isNative = $verb -in $script:LR_NativeCmds -or ($script:LR_Aliases.ContainsKey($verb))

            # Fuzzy match: warn if verb looks like a typo of a shell command
            if (-not $isNative) {
                $shellCmds = @('help','status','connect','disconnect','machines','library','actions','multi','session','mode','exit','quit')
                $closeMatch = $shellCmds | Where-Object {
                    # Simple edit distance: same first 2 chars and similar length
                    $_.Length -gt 2 -and $verb.Length -gt 2 -and
                    $_.Substring(0,2) -eq $verb.Substring(0,[math]::Min(2,$verb.Length)) -and
                    [math]::Abs($_.Length - $verb.Length) -le 2 -and
                    $_ -ne $verb
                } | Select-Object -First 1

                if ($closeMatch) {
                    _Out-Warn "'$verb' is not a shell command. Did you mean '$closeMatch'?"
                    _Out-Info  "  Sending to target machine as remote command. Type 'help' for shell commands."
                }
            }

            if (-not $isNative -and -not $script:StubsReady) {
                _Out-Error "Executor stubs not uploaded. Arbitrary commands require B64 stubs."
                _Out-Info  "Fix: run 'connect' to retry auto-upload, or 'library upload <stub-path>' manually."
                return
            }

            $mid  = Get-CurrentMachineId
            $name = Get-CurrentMachineName
            $os   = Get-CurrentMachineOs

            try {
                if ($script:ShellMode -eq 'internal') {
                    $result = Invoke-LRCommandInternal -MachineId $mid -DeviceName $name `
                        -Command $trimmed -OsPlatform $os
                    _Display-Result $result
                } else {
                    $results = Invoke-LRCommandOfficial -MachineId $mid -Command @($trimmed) -OsPlatform $os
                    foreach ($r in $results) {
                        _Display-Result $r
                    }
                }
            } catch {
                $errMsg = "$_"
                # Extract API error detail if available
                $apiDetail = ''
                if ($errMsg -match '"message"\s*:\s*"([^"]+)"') { $apiDetail = $Matches[1] }

                # Dynamic error handling based on server response
                if ($errMsg -match 'Max retries.*exceeded') {
                    _Out-Error "Command could not complete — another action is blocking this machine."
                    _Out-Info  "  Check 'actions list' for pending actions, or 'actions cancel <id>' to clear."
                } elseif ($errMsg -match '401|Unauthorized|expired|Not connected') {
                    _Out-Error "Authentication expired."
                    _Out-Info  "  Type 'connect' to re-authenticate."
                } elseif ($errMsg -match '403|Forbidden') {
                    if ($apiDetail -match 'DisallowedOperation|automation level|Remediation') {
                        _Out-Error "Device group not configured for Live Response."
                        _Out-Info  "  Set remediation level in: Defender portal > Settings > Endpoints > Device groups."
                    } elseif ($script:ShellMode -eq 'official') {
                        _Out-Error "Permission denied. Check app registration has Machine.LiveResponse + Library.Manage scopes."
                    } else {
                        _Out-Error "Permission denied. Type 'connect' to re-authenticate with appropriate role."
                    }
                    if ($apiDetail) { _Out-Info "  Server: $apiDetail" }
                } elseif ($errMsg -match '404|Not Found') {
                    _Out-Error "Machine not found. Run 'machines refresh' to update the list."
                } elseif ($errMsg -match '429|TooMany|rate.?limit') {
                    _Out-Error "Rate limited by MDE. The framework retried automatically but the limit persists."
                    _Out-Info  "  Wait 60 seconds then try again. MDE allows 10 LR commands/minute."
                } elseif ($errMsg -match '400|Bad Request') {
                    _Out-Error "Bad request — the MDE server rejected this command."
                    if ($apiDetail) { _Out-Info "  Server: $apiDetail" }
                    _Out-Info  "  Check command syntax. Native LR commands: type 'help commands'."
                } elseif ($errMsg -match '500|Internal Server Error') {
                    _Out-Error "MDE server error (500). This is a server-side issue, not a shell problem."
                    _Out-Info  "  Retry the command. If persistent, check MDE service health."
                } elseif ($errMsg -match '502|503|504|Bad Gateway|Service Unavailable') {
                    _Out-Error "MDE service temporarily unavailable. Retry in a few seconds."
                } elseif ($errMsg -match 'session.*failed.*connect|SenseIR') {
                    _Out-Error "Could not connect to the target machine."
                    _Out-Info  "  Check the machine is online, MDE agent is running, and SenseIR service is active."
                    _Out-Info  "  Try 'machines refresh' to check health status."
                } elseif ($errMsg -match 'ActiveRequest') {
                    _Out-Error "Another Live Response action is running on this machine."
                    _Out-Info  "  The framework retried but the action didn't clear."
                    _Out-Info  "  Check 'actions list' and 'actions cancel <id>' to clear."
                } else {
                    _Out-Error $errMsg
                }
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

# PSReadLine: disable history saving for security + add tab completion
if (Get-Module PSReadLine -ErrorAction SilentlyContinue) {
    Set-PSReadLineOption -HistorySaveStyle SaveNothing -ErrorAction SilentlyContinue

    # Tab completion for shell commands, native LR commands, and aliases
    $script:_ShellVerbs = @(
        'help','status','config','disconnect','exit','quit','q',
        'machines','connect','library','actions','multi','session','mode'
    )
    $script:_NativeVerbs = @(
        'run','getfile','putfile','processes','connections','cd','dir','findfile',
        'trace','analyze','remediate','undo','registry','scheduledtasks','persistence',
        'drivers','services','startupfolders','fileinfo','prefetch','log','jobs','fg'
    )
    $script:_AliasVerbs = @('ls','ps','download','process','netstat')
    $script:_AllVerbs = ($script:_ShellVerbs + $script:_NativeVerbs + $script:_AliasVerbs) | Sort-Object -Unique

    # Subcommands for multi-word commands
    $script:_Subcommands = @{
        'library' = @('upload','delete','download','refresh')
        'actions' = @('all','cancel','list')
        'machines' = @('refresh')
        'mode'    = @('internal','official')
        'multi'   = @('-top','-filter')
        'session' = @('list')
        'help'    = @('commands','aliases','config') + $script:_AllVerbs
    }

    Set-PSReadLineKeyHandler -Key Tab -ScriptBlock {
        param($key, $arg)
        $line = $null; $cursor = $null
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)

        # Extract the text before cursor (after the prompt)
        $textBeforeCursor = $line.Substring(0, $cursor).TrimStart()
        $tokens = $textBeforeCursor -split '\s+'

        $completions = @()

        if ($tokens.Count -le 1) {
            # First word: complete verbs
            $partial = if ($tokens.Count -eq 1) { $tokens[0] } else { '' }
            $completions = $script:_AllVerbs | Where-Object { $_ -like "$partial*" }
        } elseif ($tokens.Count -eq 2) {
            # Second word: check for subcommands
            $verb = $tokens[0].ToLower()
            $partial = $tokens[1]
            if ($script:_Subcommands.ContainsKey($verb)) {
                $completions = $script:_Subcommands[$verb] | Where-Object { $_ -like "$partial*" }
            }
            # For 'connect' — complete with machine names from cache
            if ($verb -eq 'connect' -and (Get-Command Get-MDEMachinesCache -ErrorAction SilentlyContinue)) {
                try {
                    $cached = Get-MDEMachinesCache
                    if ($cached) {
                        $machineNames = $cached | ForEach-Object {
                            $n = if ($_.computerDnsName) { $_.computerDnsName } elseif ($_.ComputerDnsName) { $_.ComputerDnsName } else { '' }
                            if ($n) { $n }
                        }
                        $completions += $machineNames | Where-Object { $_ -like "$partial*" }
                    }
                } catch {}
            }
        }

        if ($completions.Count -eq 1) {
            # Single match: complete it
            $replacement = $completions[0]
            $partialLen = if ($tokens.Count -le 1) { $textBeforeCursor.Length } else { $tokens[-1].Length }
            [Microsoft.PowerShell.PSConsoleReadLine]::Replace($cursor - $partialLen, $partialLen, $replacement)
        } elseif ($completions.Count -gt 1) {
            # Multiple matches: show them
            Write-Host ""
            Write-Host ($completions -join '  ') -ForegroundColor DarkCyan
            [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt()
        }
    }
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
