# LaraC2 Shell -- MDE Live Response Interactive Shell

**Cross-platform interactive shell for Microsoft Defender for Endpoint Live Response.**

| Feature | Detail |
|---------|--------|
| Platform | PowerShell Core 7.0+ (Windows, Linux, macOS) |
| API modes | Internal (portal, near-realtime) and Official (public, stateless) |
| Execution | Arbitrary commands + 25 native LR commands |
| Auth | Seven authentication methods across both modes |
| License | MIT |

LaraC2 Shell connects to MDE Live Response through two independent API paths -- the internal portal API (persistent sessions, ~1s latency) and the official public API (per-command, 2s polling). It auto-uploads executor stubs, handles rate limiting transparently, and provides a full REPL with machine management, library management, and a built-in help system.

---

## Features

- Two API modes (internal + official) with transparent authentication chaining
- Interactive and non-interactive (single command) modes
- 25 native LR commands plus arbitrary command execution via B64 executor
- Cross-OS targeting: Windows, Linux, and macOS endpoints (auto-selects executor and encoding)
- Transparent rate limiting (10 commands/min, 429 backoff, ActiveRequest cancel+retry)
- Auto-upload of executor stubs to the MDE Library on connect
- Session auto-reconnect on 30-minute inactivity (internal mode)
- Token auto-refresh on expiry (both modes)
- Machine picker with cached machine list
- Library management (list, upload, delete)
- Action management (list, cancel)
- Complete help system with per-command help (`help <command>`) and command aliases
- Tab completion for shell commands, native LR commands, subcommands, and machine names
- Auth expiry warnings for non-refreshable methods (ESTS cookie, device code, direct sccauth)
- Context-aware error messages (403/404/429 with mode-specific guidance)
- PSScriptAnalyzer linting in CI pipeline
- No secrets on CLI -- credentials are read from config file or prompted interactively

---

## Quick Start

### Prerequisites

- [PowerShell Core 7.0+](https://github.com/PowerShell/PowerShell/releases)
- An MDE app registration with `Machine.LiveResponse` and `Library.Manage` permissions -- for official mode

### Official API Mode (app registration)

```powershell
# Copy the example config and fill in tenantId, clientId, clientSecret
cp shell/config/shell-config.example.json shell/config/shell-config.json

# Interactive shell
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config shell/config/shell-config.json

# Device code flow (no client secret needed -- opens browser for login)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official
```

### Internal API Mode (portal -- near-realtime)

```powershell
# Credentials + TOTP (non-interactive MFA)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -Config shell/config/shell-config.json

# ESTS cookie (from browser DevTools)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -EstsCookie 'ESTSAUTHPERSISTENT=...'

# Software passkey
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -PasskeyPath ./keys/passkey.json
```

### Non-Interactive (Single Command)

```powershell
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config config.json -Machine blackhat -Command 'whoami'
```

---

## Configuration

Config files are **only needed for official API mode** (app registration). Internal mode authentication is always interactive -- no secrets stored on disk.

```json
{
  "mode": "official",

  "official": {
    "tenantId":     "YOUR-TENANT-ID",
    "clientId":     "YOUR-CLIENT-ID",
    "clientSecret": "YOUR-CLIENT-SECRET",
    "useDeviceCode": false
  },

  "defaults": {
    "pollIntervalOfficial": 2,
    "pollIntervalInternal": 1,
    "commandTimeoutSeconds": 300,
    "defaultMachine": ""
  }
}
```

| Section | Field | Description |
|---------|-------|-------------|
| `official` | `tenantId` | Azure AD tenant ID |
| `official` | `clientId` | App registration client ID |
| `official` | `clientSecret` | App registration client secret |
| `official` | `useDeviceCode` | `true` to use device code flow instead of client credentials |
| `defaults` | `defaultMachine` | Pre-select machine on startup (name substring or ID prefix) |
| `defaults` | `commandTimeoutSeconds` | Max wait time for command results (default 300) |
| `defaults` | `pollIntervalOfficial` | Official API poll interval in seconds (default 2) |
| `defaults` | `pollIntervalInternal` | Internal API poll interval in seconds (default 1) |

**Security**: Never commit your config file. The `clientSecret` must never appear on the command line -- it is only read from the config file. Internal mode credentials (username, password, TOTP) are always prompted interactively.

---

## Authentication Methods

| Mode | Method | How | Description |
|------|--------|-----|-------------|
| Official | Client credentials | Config file | App registration with M2M OAuth2 (auto-refreshes) |
| Official | Device code | Interactive | Browser-based login, no secret needed (~1hr, no auto-refresh) |
| Internal | Credentials + TOTP | Interactive prompt | Username + password + TOTP code (no browser, auto-refreshes) |
| Internal | Software passkey | `-PasskeyPath` param | FIDO2/WebAuthn JSON key file (auto-refreshes) |
| Internal | ESTS cookie | Interactive prompt | From browser DevTools (~1hr, no auto-refresh) |
| Internal | Temporary Access Pass | Interactive prompt | One-time admin-issued code (no auto-refresh) |
| Internal | sccauth cookie | (advanced) | Direct portal auth token (~1hr, no auto-refresh) |

Internal mode is always interactive -- credentials are prompted at runtime, never stored in config files. The full Entra auth chain (credential submission, MFA verification, cookie exchange) runs without a browser.

---

## Shell Commands

### Shell Control

| Command | Description |
|---------|-------------|
| `help [command]` | Show help (optionally for a specific command) |
| `help commands` | List all native LR commands with descriptions |
| `mode [official\|internal]` | Show or switch API mode |
| `status` | Show connection status, auth state, machine info |
| `config` | Show Live Response configuration (internal mode) |
| `disconnect` | Disconnect current LR session (internal mode) |
| `multi [options] <cmd>` | Run command on multiple machines (`-top N`, `-filter pattern`) |
| `exit` / `quit` / `q` | Exit the shell |

### Machine Management

| Command | Description |
|---------|-------------|
| `machines [refresh]` | List machines and select one (refresh = force reload) |
| `connect [name\|id]` | Connect to a machine by name substring or ID prefix |

### Native Live Response Commands (25 total)

| Command | Description |
|---------|-------------|
| `run <script> [args]` | Run a script from the MDE Library |
| `getfile <path>` | Download a file from the remote machine |
| `putfile <name>` | Upload a library file to the remote working directory |
| `processes` | List running processes |
| `connections` | List active network connections |
| `cd <path>` | Change working directory (internal mode) |
| `dir [path]` | List directory contents |
| `findfile <name>` | Search for a file by name across all drives |
| `trace` | Show diagnostic trace information |
| `analyze <path>` | Submit a file for deep analysis |
| `remediate <path>` | Quarantine/remediate a file |
| `undo <actionId>` | Undo a previous remediation action |
| `registry <key>` | Query registry keys/values (Windows only) |
| `scheduledtasks` | List scheduled tasks |
| `persistence` | Check common persistence locations |
| `drivers` | List loaded drivers (Windows only) |
| `services` | List services |
| `startupfolders` | List startup folder contents (Windows only) |
| `fileinfo <path>` | Get detailed file information |
| `prefetch` | List prefetch data (Windows only) |
| `log` | View diagnostic logs |
| `jobs` | List background jobs (internal mode) |
| `fg <jobId>` | Foreground a background job (internal mode) |
| `library` | Manage library files (list, upload, download, delete) |
| `status` | Show session status and diagnostics |

### Command Aliases

| Alias | Resolves To |
|-------|-------------|
| `ls` | `dir` |
| `ps` | `processes` |
| `download` | `getfile` |
| `process` | `processes` |
| `netstat` | `connections` |

### Arbitrary Commands

Any input that does not match a built-in command is treated as an arbitrary command and executed on the remote machine via the B64 executor stub. Examples: `whoami`, `ipconfig`, `cat /etc/hostname`.

- Windows targets: command is UTF-16-LE Base64-encoded and executed via `executor_b64.ps1` (PowerShell ScriptBlock)
- Linux/macOS targets: command is UTF-8 Base64-encoded and executed via `executor_b64.sh` (bash)

### Library Management

| Command | Description |
|---------|-------------|
| `library` | List all files in the MDE Library |
| `library refresh` | Force-refresh the library list from API |
| `library upload <path>` | Upload a local file to the library |
| `library delete <name>` | Delete a file from the library by name |
| `library download <name>` | Download a file's content from the library (Internal API only) |

### Action Management

| Command | Description |
|---------|-------------|
| `actions` | List pending/in-progress actions for current machine |
| `actions all` | List all recent actions across all machines |
| `actions cancel <id>` | Cancel an action by ID (partial match supported) |

---

## Architecture

### API Modes Compared

| | Internal API | Official API |
|---|---|---|
| Base URL | `security.microsoft.com/apiproxy/mtp/liveResponseApi/` | `api.securitycenter.microsoft.com/api/` |
| Session | Persistent (30-min keepalive, auto-reconnect) | Per-command (stateless) |
| Poll interval | ~1s (near-realtime) | 2s |
| Multi-command | Sequential within shared session | Batched (up to 5 per API call) |
| Auth | Self-contained (ESTS/passkey/TOTP -> sccauth) | OAuth2 client credentials or device code |

### Internal Mode Auth Chain

```
Connect-MDEInternal (username + password + TOTP)
  --> _Int_ConnectByCredential
      --> Entra /authorize + /SAS/BeginAuth + /SAS/EndAuth + /SAS/ProcessAuth
          --> ESTSAUTH cookie
              --> _Int_ConnectByEstsCookie
                  --> sccauth + XSRF-TOKEN
                      --> $script:Int_Session + $script:Int_Headers
```

Auth-Internal.ps1 handles XSRF token rotation (5-minute refresh) and sccauth expiry (~1 hour). When TOTP secret or passkey is stored, re-authentication is silent and automatic. Internal mode authentication flows are based on XDRInternals by Fabian Bader & Nathan McNulty (https://github.com/MSCloudInternals/XDRInternals).

### Rate Limiting (Transparent)

| Limit | Value | Handling |
|-------|-------|----------|
| LR commands per minute | 10 | Token bucket -- sleeps if window full |
| Library uploads per minute | 100 | Token bucket (both modes) |
| HTTP 429 Too Many Requests | -- | Sleep for Retry-After header (default 35s) |
| ActiveRequestAlreadyExists | -- | Cancel conflicting action + exponential backoff |
| Bearer token expiry (official) | ~1 hour | Auto-refresh before expiry |
| sccauth expiry (internal) | ~1 hour | Silent re-auth if credentials stored |
| LR session inactivity | 30 minutes | Auto-reconnect |
| XSRF rotation | 5 minutes | Transparent (Auth-Internal.ps1) |

### API Technical Constraints

| Constraint | Value |
|------------|-------|
| Valid command types | `RunScript`, `PutFile`, `GetFile` (case-sensitive) |
| Command args size | 30 KB reliable, 35 KB timeout risk, 40 KB+ rejected |
| Multi-command batch | Up to 5 `RunScript` commands per API call (official mode) |
| RunScript timeout | 10 minutes |
| GetFile / FindFile timeout | 30 minutes |
| Library file upload size | 20 MB max |
| GetFile download size | 3 GB max |
| FileInfo size limit | 30 GB |
| Concurrent sessions (tenant) | 25 max |
| Concurrent sessions (user) | 10 max |
| Session queue wait | Up to 2 hours if machine unavailable |
| Library rate limit (hourly) | 1500 uploads/hour |
| Batch failure cascade | Remaining commands skipped on first failure |
| Script sync delay | Up to 10 minutes after library upload |

### Error Handling (Transparent)

All errors below are handled automatically by `Rate-Limiter.ps1`. The user sees retry feedback but does not need to intervene.

| HTTP Code | Cause | Handling |
|-----------|-------|----------|
| 400 | Invalid request or `ActiveRequestAlreadyExists` | Cancel conflicting action + exponential backoff (max 5 retries) |
| 401 | Token expired | Auto-refresh token + retry (2s delay) |
| 403 | Insufficient permissions | Error shown to user (no retry) |
| 404 | Machine not found | Error shown to user (no retry) |
| 429 | Rate limited | Sleep for `Retry-After` header value (default 35s) + retry |
| 502/503/504 | Transient server error | Exponential backoff up to 60s (max 5 retries) |

---

## File Layout

```
shell/
  Invoke-MDEShell.ps1           Main shell entry point
  modules/
    Auth-Official.ps1           OAuth2 client credentials + device code
    Auth-Internal.ps1           Self-contained ESTS/passkey/TOTP authentication
    Auth-Crypto.ps1             Crypto helpers: TOTP, WebAuthn, passkey signing
    Rate-Limiter.ps1            429/backoff/ActiveRequest handling
    Invoke-LRCommand.ps1        Command execution (both modes, B64 stubs)
    Get-Machines.ps1            Machine list + picker
    Manage-Library.ps1          Library file management + auto-init stubs
    Manage-Actions.ps1          Action list/cancel
  config/
    shell-config.example.json   Config template (copy and fill in)

stubs/
  executor_b64.ps1              Windows PS B64 executor (auto-uploaded)
  executor_b64.sh               Linux/macOS bash B64 executor (auto-uploaded)

scripts/
  analyze_results.ps1           Post-run gap analysis + regression detection
  update_docs.ps1               Auto-update docs with test evidence

tests/
  shell/                        Pester tests (offline, online, stress)
```

---

## Testing

### Prerequisites

```powershell
# Install Pester test framework (one-time)
Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -Scope CurrentUser
```

### Offline Tests (no tenant required)

Unit tests covering module loading, B64 encoding, command building, alias resolution, tokenizer, rate limiter, auth crypto, and error paths.

```powershell
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed
```

### Online Tests (requires MDE tenant)

Integration tests covering authentication, machine listing, library operations, command execution, and action management.

```powershell
# Official API mode (client credentials)
$env:LARAC2_CONFIG = './shell/config/shell-config.json'
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -Output Detailed

# Exclude internal-only tests
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -ExcludeTag 'Internal' -Output Detailed
```

### Stress Tests (throughput and reliability)

```powershell
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Mode official -Rounds 5
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Mode internal -Rounds 3
```

### CI/CD (GitHub Actions)

The CI pipeline runs three jobs in sequence: **lint** -> **offline tests** -> **online tests**.

| Job | Trigger | Platforms | Requirements |
|-----|---------|-----------|--------------|
| PSScriptAnalyzer Lint | Every push/PR | Ubuntu | None |
| Offline Tests | Every push/PR | Ubuntu + Windows | None |
| Online Tests | Conditional | Ubuntu | `LARAC2_ONLINE_TESTS` variable + `LARAC2_CONFIG` secret |

**To enable online tests in CI:**
1. Go to repo Settings -> Variables -> Actions -> add `LARAC2_ONLINE_TESTS` = `true`
2. Go to repo Settings -> Secrets -> Actions -> add `LARAC2_CONFIG` with full JSON config (client credentials)
3. Online tests use **client credentials only** (app registration). Device code, ESTS cookie, and passkey require interactive auth and are excluded from CI via `-ExcludeTag Internal`.

---

## Troubleshooting

| Error | Cause | Resolution |
|-------|-------|------------|
| `ActiveRequestAlreadyExists` | Another Live Response command is already running on the target machine | The shell auto-cancels the conflicting action and retries with exponential backoff. No user action needed. |
| HTTP 429 (Too Many Requests) | API rate limit exceeded (10 commands/min or 100 library uploads/min) | The shell automatically waits for the `Retry-After` period (default 35s) and retries. No user action needed. |
| "script not found" on Linux/macOS | Library script has not yet synced to the endpoint after upload | Library sync can take up to 10 minutes. Wait and retry, or re-upload the script with `library upload`. |
| HTTP 400 on large command | Base64-encoded payload exceeds the ~30 KB args size limit | Reduce the command size, or write the payload to a file and execute it via `run`. |
| HTTP 401 (Unauthorized) | Bearer token or sccauth cookie has expired | The shell auto-refreshes tokens when possible (client credentials, TOTP, passkey). For non-refreshable methods (ESTS cookie, device code), re-authenticate. |
| HTTP 403 (Forbidden) | Insufficient app permissions or user role | Verify the app registration has `Machine.LiveResponse` and `Library.Manage` permissions. For internal mode, verify the user has the Security Operator role. |
| "Machine not found" (404) | Machine ID or name does not match any enrolled device | Run `machines refresh` to reload the machine list. Verify the machine is onboarded to MDE. |

---

## Requirements

| Requirement | Detail |
|-------------|--------|
| PowerShell Core | 7.0 or later (`pwsh`) |
| MDE App Registration | Required for official mode (`Machine.LiveResponse` + `Library.Manage` permissions) |
| Operating System | Windows, Linux, or macOS (shell runs on any; targets can be any MDE-enrolled OS) |

All authentication is self-contained -- no external modules are required. Internal mode authentication flows are based on [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) by Fabian Bader & Nathan McNulty.


---

## Authorization

See [LICENSE](LICENSE) for terms.

---

## References & Credits

LaraC2 Shell builds on the work of several projects and researchers:

| Resource | Author | Description |
|----------|--------|-------------|
| [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) | Fabian Bader, Nathan McNulty | Internal portal authentication flows (ESTS, passkey, TOTP, TAP) |
| [Running Arbitrary Commands](https://jon.glass/blog/Running-Arbitrary-Commands/) | Jon Glass | Live Response command execution techniques |
| [Troubleshoot Live Response](https://jeffreyappel.nl/how-to-troubleshoot-live-response-in-defender-for-endpoint/) | Jeffrey Appel | LR architecture, WpnService, session diagnostics |
| [MDE Internals 0x05](https://medium.com/falconforce/microsoft-defender-for-endpoint-internals-0x05-telemetry-for-sensitive-actions-1b90439f5c25) | Olaf Hartong (FalconForce) | MDE telemetry for sensitive actions, detection engineering |
| [DefenderHarvester](https://github.com/olafhartong/DefenderHarvester) | Olaf Hartong | MDE telemetry export concepts (tool deprecated, concepts valid) |
| [Run Live Response API](https://learn.microsoft.com/en-us/defender-endpoint/api/run-live-response) | Microsoft | Official API documentation |
| [Library Methods API](https://learn.microsoft.com/en-us/defender-endpoint/live-response-library-methods) | Microsoft | Library management API documentation |
