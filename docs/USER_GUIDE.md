# LaraC2 Shell -- User Guide

Step-by-step guide to configuring, connecting, and operating the MDE Live Response
Interactive Shell.

---

## Quick Start

### Prerequisites

- **PowerShell Core 7.0+** -- install from [PowerShell releases](https://github.com/PowerShell/PowerShell/releases)
- The shell itself runs on Windows, Linux, and macOS
- **Official mode**: An Azure app registration with `Machine.LiveResponse` and `Library.Manage` API permissions (with admin consent)
- **Internal mode**: An MDE portal account with Live Response access

### Fastest Path (Official Mode with Config File)

```powershell
# 1. Copy the example config
cp shell/config/shell-config.example.json shell/config/shell-config.json

# 2. Edit with your tenantId, clientId, clientSecret

# 3. Launch
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config shell/config/shell-config.json
```

### Fastest Path (Internal Mode)

```powershell
# Credentials + TOTP (non-interactive MFA)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal
# Follow the prompts for username, password, and TOTP secret
```

### Non-Interactive (Single Command)

```powershell
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config config.json -Machine blackhat -Command 'whoami'
```

The shell authenticates, selects the machine, runs the command, prints output, and exits.
The exit code matches the remote command's exit code.

---

## Configuration

The config file is JSON format. Copy `shell/config/shell-config.example.json` to get started.

### Config File Structure

```json
{
  "mode": "official",

  "official": {
    "tenantId":     "YOUR-TENANT-ID",
    "clientId":     "YOUR-CLIENT-ID",
    "clientSecret": "YOUR-CLIENT-SECRET",
    "useDeviceCode": false
  },

  "internal": {
    "username":    "",
    "totpSecret":  "",
    "estsCookie":  "",
    "passkeyPath": "",
    "tenantId":    ""
  },

  "defaults": {
    "pollIntervalOfficial": 2,
    "pollIntervalInternal": 1,
    "commandTimeoutSeconds": 300,
    "defaultMachine": ""
  }
}
```

### Official API Mode

Required fields under `official`:

| Field | Required | Description |
|-------|----------|-------------|
| `tenantId` | Yes | Azure AD tenant GUID |
| `clientId` | Yes | App registration client ID |
| `clientSecret` | For client credentials | App registration client secret |
| `useDeviceCode` | No | Set `true` to use device code flow (no secret needed) |

**App registration permissions** (Application type, with admin consent):
- `Machine.Read.All` -- list enrolled machines
- `Machine.LiveResponse` -- execute Live Response commands
- `Library.Manage` -- manage library files

### Internal API Mode

Internal mode is always interactive -- credentials are prompted, never stored in the config.
The config `internal` section is optional and only used for convenience fields:

| Field | Description |
|-------|-------------|
| `username` | Pre-fill the username prompt |
| `totpSecret` | Base32 TOTP secret for automatic MFA |
| `estsCookie` | ESTSAUTHPERSISTENT cookie from browser |
| `passkeyPath` | Path to software passkey JSON file |
| `tenantId` | Tenant GUID (auto-resolved from username if omitted) |

### Defaults

| Field | Default | Description |
|-------|---------|-------------|
| `pollIntervalOfficial` | 2 | Seconds between status polls (official mode) |
| `pollIntervalInternal` | 1 | Seconds between status polls (internal mode) |
| `commandTimeoutSeconds` | 300 | Default command timeout in seconds |
| `defaultMachine` | (empty) | Auto-select this machine on startup (name substring or ID prefix) |

### Config Loading Priority

- CLI parameter `-Mode` overrides config `mode`
- CLI parameter `-Machine` overrides config `defaults.defaultMachine`
- Environment variable `LARAC2_CONFIG` can point to the config file for test scripts

---

## Connecting

### Mode Selection

When launching without the `-Mode` parameter:

```
  Select API mode:
    1  Internal  - security.microsoft.com portal (TOTP/passkey/ESTS cookie)
    2  Official  - api.securitycenter.microsoft.com (app registration/device code)

  Mode (1/2 or 'internal'/'official'):
```

Enter `1`/`internal` or `2`/`official`. You can also switch modes at any time with
the `mode` command.

### Authentication

#### Official Mode

**With config file** (`-Config`): Authenticates automatically using the configured
client credentials or device code flow.

**Without config file**: Interactive prompts:

```
  Official API authentication:
    1  Device code         (browser login, recommended for interactive use)
    2  Client credentials  (app registration with client secret)

  Auth method (1/2):
  Tenant ID:
  Client ID:
```

**Device code flow** opens a browser URL for you to authenticate. Token expires in ~1 hour
and cannot auto-refresh -- you will need to re-authenticate.

**Client credentials** use a client secret and auto-refresh silently before expiry.

#### Internal Mode

**With `-PasskeyPath`**: Authenticates directly via software passkey.

**Without CLI params**: Interactive auth picker:

```
  Internal API authentication (no browser required):
    1  Credentials + MFA   (username + password, TOTP/push/SMS)
    2  Software passkey    (FIDO2/WebAuthn JSON key file)
    3  ESTS cookie         (from browser DevTools, expires ~1hr)
    4  Temporary Access Pass  (one-time admin-issued code)

  Auth method (1/2/3/4):
```

**Method 1 -- Credentials + MFA**: Enter username (UPN) and optionally a Base32 TOTP secret.
With TOTP secret, MFA is fully automatic. Without it, the shell supports push notifications
(approve in Authenticator) or SMS codes. This method supports **silent re-authentication**
when the session expires.

**Method 2 -- Software passkey**: Provide the path to a FIDO2/WebAuthn JSON key file.
Supports silent re-authentication.

**Method 3 -- ESTS cookie**: Paste the `ESTSAUTHPERSISTENT` cookie value from browser
DevTools (Application > Cookies > login.microsoftonline.com). Expires in ~1 hour.
Cannot auto-refresh.

**Method 4 -- Temporary Access Pass**: Enter your UPN and the one-time TAP code issued by
an admin. Useful for break-glass access or onboarding. Cannot auto-refresh.

#### Auth Refresh Behavior

| Auth Method | Auto-Refresh | Session Lifetime |
|-------------|-------------|------------------|
| Client credentials (official) | Yes, silent | Indefinite |
| Device code (official) | No | ~1 hour |
| Credentials + TOTP (internal) | Yes, silent | Indefinite |
| Software passkey (internal) | Yes, silent | Indefinite |
| ESTS cookie (internal) | No | ~1 hour |
| Temporary Access Pass (internal) | No | ~1 hour |
| Direct sccauth (internal) | No | ~1 hour |

### Post-Authentication Init

After authentication, the shell automatically:

1. **Checks LR configuration** (internal mode): Warns if unsigned script execution is
   disabled in the tenant.
2. **Uploads executor stubs**: Checks if `executor_b64.ps1` and `executor_b64.sh` exist
   in the MDE Library. Uploads them from the local `stubs/` directory if missing. These
   are required for arbitrary command execution.

### Machine Selection

After authentication, the shell displays a numbered machine list:

```
  #   Machine Name             OS              Status      Last Seen
  --  -----------------------  --------------  ----------  --------------------
   1  blackhat                 Windows         Active      2026-03-30 14:22
   2  webserver-01             Linux           Active      2026-03-30 14:20
   3  file-server              Windows         Inactive    2026-03-29 08:00

  Select machine (number or name):
```

Select by:
- **Number**: Enter the row number (e.g., `1`)
- **Name substring**: Enter part of the name (e.g., `black`)
- **ID prefix**: Enter the start of the machine GUID

The shell connects to the selected machine and creates an LR session (internal mode)
or prepares for stateless execution (official mode).

---

## Running Commands

### Native LR Commands (No Wrapper)

The 25 native commands are sent directly to the API using their proper command definitions.
Only `getfile`, `putfile`, and `run` have dedicated API types in official mode; other
native commands still use the B64 executor in official mode.

```
[API blackhat]> processes
[API blackhat]> connections
[API blackhat]> dir C:\Windows\Temp
[API blackhat]> registry HKLM\Software\Microsoft
[API blackhat]> getfile C:\Windows\System32\drivers\etc\hosts
```

### Arbitrary Commands (B64 Wrapper -- Automatic)

Everything that is not a shell command or native LR command is automatically Base64-encoded
and executed via the executor stub. You type commands naturally:

```
[API blackhat]> whoami
[API blackhat]> ipconfig /all
[API blackhat]> Get-Process | Sort-Object CPU -Descending | Select-Object -First 10
[API blackhat]> cat /etc/passwd
```

The shell detects the target OS and selects the right executor and encoding:
- **Windows**: UTF-16-LE Base64 via `executor_b64.ps1` (PowerShell)
- **Linux/macOS**: UTF-8 Base64 via `executor_b64.sh` (bash)

### Library Scripts (Upload + Run)

For large or complex scripts:

```
[API blackhat]> library upload ./my_investigation.ps1
[Library] Uploaded: my_investigation.ps1

[API blackhat]> run my_investigation.ps1 -Param1 value1
```

### Multiple Commands (Batching -- Official Mode)

In official mode, multiple commands in a single `Invoke-LRCommandOfficial` call are
batched (up to 5 per API call). In the interactive shell, commands are sent one at a time.
Batching is used internally by stress tests and non-interactive scripts.

Note: If a command in a batch fails, all subsequent commands in that batch are skipped
by the API.

### Multi-Machine Execution

The `multi` command runs a single command across multiple machines at once:

```
[API blackhat]> multi whoami
[Multi] Running 'whoami' on 4 machine(s)...

MachineName      Status    TimeMs Output
-----------      ------    ------ ------
blackhat         Succeeded   4200 nt authority\system
webserver-01     Succeeded   3800 root
file-server      Succeeded   5100 nt authority\system
ws2              Succeeded   4600 nt authority\system
```

Filter by name pattern or limit the number of targets:

```
[API blackhat]> multi -filter ws* hostname
[Multi] Running 'hostname' on 2 machine(s)...

[API blackhat]> multi -top 3 id
[Multi] Running 'id' on 3 machine(s)...
```

For scripting, pipe machines directly to `Invoke-LRCommandMultiMachine`:

```powershell
Get-MDEMachines | Where-Object healthStatus -eq 'Active' |
    Select-Object -First 5 |
    Invoke-LRCommandMultiMachine -Command 'whoami'
```

---

## Library Management

The MDE Library stores scripts that can be executed on target machines via the `run` command.

### List Library Files

```
[API blackhat]> library
  File Name                     SHA256 (short)  Params  Description
  ----------------------------  --------------  ------  --------------------------
  executor_b64.ps1              339535CCDBF0    Yes     LaraC2 Shell: Windows PS B64 executor
  executor_b64.sh               A1B2C3D4E5F6    Yes     LaraC2 Shell: Linux/macOS bash B64 executor
```

### Upload a File

```
[API blackhat]> library upload ./scripts/collect_data.ps1
[Library] Uploaded: collect_data.ps1
```

Files over 20MB will produce a warning (documented API limit). The Defender portal
supports files up to 250MB.

### Delete a File

```
[API blackhat]> library delete old_script.ps1
[Library] Deleted: old_script.ps1
```

### Download a File (Internal Mode Only)

```
[INT blackhat]> library download executor_b64.ps1
```

In official mode, the API does not support direct file content download. Switch to
internal mode or re-download from your local copy.

### Force Refresh

The library list is cached for 5 minutes. Force a refresh with:

```
[API blackhat]> library refresh
```

---

## Action Management

Actions represent command executions in the MDE API.

### List Active Actions

```
[API blackhat]> actions
  ID (short)  Type             Status       Created              Comment
  ----------  ---------------  -----------  -------------------  -----------------
  a1b2c3d4    LiveResponse     InProgress   2026-03-30 14:30     LaraC2 Shell
```

### List All Actions

```
[API blackhat]> actions all
```

Shows all recent actions regardless of status (Succeeded, Failed, Cancelled, etc.).

### Cancel an Action

```
[API blackhat]> actions cancel a1b2c3d4
[Actions] Cancelled: a1b2c3d4...
```

Partial GUID matching is supported -- the shell finds the first action whose ID starts
with your input.

---

## Session Management

### Internal Mode Sessions

Internal mode maintains a persistent LR session per machine:

- **Session creation**: Automatic on first command after `connect`
- **30-minute inactivity timeout**: If idle too long, the session expires. The shell
  detects this and auto-reconnects on the next command.
- **Session disconnect**: Automatic when switching machines or running `disconnect`
- **Auth expiry**: If the portal session (sccauth) expires, the shell attempts silent
  re-authentication (credential+TOTP or passkey). Otherwise, it prompts you.

### Official Mode

Official mode is stateless -- each command is an independent API call. There is no
persistent session to manage. The `ActiveRequestAlreadyExists` error (only one action
per machine at a time) is handled by the rate limiter, which cancels conflicting actions
and retries.

### Checking Status

```
[API blackhat]> status
  ──────────────────────────────────────────────────────────────────────
  Mode        : official
  Auth Method : OAuth2 Client Credentials / Device Code
  Auth Status : Connected (token valid)
  Details     : Token expires in 45m
  Machine     : blackhat
  Machine ID  : abc123def456...
  OS          : Windows
  ──────────────────────────────────────────────────────────────────────
```

Internal mode also shows session ID, session age, and current working directory.

### Switching Machines

```
[API blackhat]> connect webserver-01
[Session] Disconnecting from previous machine...
[Machines] Selected: webserver-01 (Active - Linux)
```

Or use the picker:

```
[API blackhat]> machines
```

### Switching Modes

```
[API blackhat]> mode internal
  Mode switched to: internal
  Re-authenticating...
```

This disconnects the current session, switches the API mode, and prompts for
authentication in the new mode.

---

## Tips and Tricks

### Prompt Format

The prompt shows the current mode and machine:

```
[API blackhat]>          # Official mode
[INT blackhat C:\]>      # Internal mode (with working directory)
[(no machine)]>          # No machine selected
```

### Tab Completion

Press `Tab` to autocomplete commands, subcommands, and machine names. If multiple
matches exist, they are displayed for you to refine.

### Aliases

Use short aliases for common commands: `ls` for `dir`, `ps` for `processes`,
`download` for `getfile`, `netstat` for `connections`.

### Large Commands

If a command is too large for the Args field (~30KB limit), upload it as a library
script instead:

```
library upload ./large_script.ps1
run large_script.ps1
```

### Cross-OS Targeting

The shell auto-detects the target OS from the machine object and selects the appropriate
executor and encoding. You do not need to change anything when switching between Windows
and Linux/macOS targets.

### PSReadLine History

The shell disables PSReadLine history saving (`HistorySaveStyle = SaveNothing`) to prevent
commands from being written to the history file on disk. This is a security measure.

### Config-Free Usage

You can run the shell without any config file -- all values can be entered interactively:

```powershell
pwsh -File shell/Invoke-MDEShell.ps1
```

The shell will prompt for mode selection, authentication method, and all required values.

### Rate Limiting

Rate limiting is fully transparent. The shell tracks API calls and handles 429 responses
automatically. You do not need to manually space out commands. Limits:
- 10 Live Response commands per minute
- 100 library uploads per minute
- 1500 library calls per hour

### Token and Session Lifetimes

| Token/Session | Lifetime | Auto-Refresh |
|---------------|----------|-------------|
| sccauth (internal) | ~1 hour | Yes (credential+TOTP/passkey) |
| XSRF-TOKEN (internal) | 4 minutes | Yes (automatic) |
| Bearer token (official) | ~1 hour | Yes (client credentials only) |
| LR session (internal) | 30-min inactivity | Yes (auto-reconnect) |
| Machine list cache | 5 minutes | `machines refresh` to force |
| Library list cache | 5 minutes | `library refresh` to force |
| LR config cache | 30 minutes | `config` with Force to refresh |

### CLI Parameters

| Parameter | Description |
|-----------|-------------|
| `-Mode official\|internal` | Set API mode (skips interactive selection) |
| `-Config <path>` | Path to JSON config file |
| `-Machine <name\|id>` | Pre-select a machine (skips picker) |
| `-Command <cmd>` | Run a single command non-interactively and exit |
| `-PasskeyPath <path>` | Path to software passkey JSON file (internal mode) |

### Non-Interactive Scripting

Combine `-Machine` and `-Command` for scripted use:

```powershell
# Run a command and capture output
$output = pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config config.json `
    -Machine blackhat -Command 'Get-Process explorer'

# Check exit code
echo $LASTEXITCODE
```

The exit code matches the remote command's exit code (0 = success).
