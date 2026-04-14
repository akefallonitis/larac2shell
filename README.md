# LaraC2 Shell -- MDE Live Response Interactive Shell

[![CI](https://github.com/akefallonitis/larac2shell/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/akefallonitis/larac2shell/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![PowerShell 7+](https://img.shields.io/badge/PowerShell-7%2B-blue.svg)](https://github.com/PowerShell/PowerShell)
[![Platforms](https://img.shields.io/badge/platform-Windows%20%7C%20Linux%20%7C%20macOS-lightgrey.svg)](#)

**Cross-platform interactive shell for Microsoft Defender for Endpoint Live Response.**

| Feature | Detail |
|---------|--------|
| Platform | PowerShell Core 7.0+ (Windows, Linux, macOS) |
| API modes | Internal (portal, near-realtime) and Official (public, stateless) |
| Execution | Arbitrary commands + 25 native LR commands |
| Auth | 7 authentication methods, unified menu, auto-refresh |
| License | MIT |

LaraC2 Shell connects to MDE Live Response through two independent API paths -- the internal portal API (persistent sessions, ~2-5s latency) and the official public API (per-command, ~20-60s latency). It auto-uploads executor stubs, handles rate limiting transparently, and provides a full REPL with machine management, library management, and a built-in help system.

## Documentation

| Doc | Purpose |
|-----|---------|
| [User Guide](docs/USER_GUIDE.md) | Step-by-step setup, auth, and operation |
| [Command Reference](docs/COMMAND_REFERENCE.md) | All commands, routing, batching, tab completion |
| [Error Reference](docs/ERROR_REFERENCE.md) | HTTP codes, shell errors, auth errors, fixes |
| [Performance](docs/PERFORMANCE_COMPARISON.md) | Internal vs Official latency, throughput, limits |
| [Architecture](ARCHITECTURE.md) | Internals, auth chains, endpoints, file layout |
| [Contributing](.github/CONTRIBUTING.md) | How to contribute, test, submit PRs |
| [Security Policy](SECURITY.md) | How to report a vulnerability privately |
| [References](REFERENCES.md) | Prior art, related research, credits |
| [Disclaimer](DISCLAIMER.md) | Authorization, credits |

---

## Features

- **Two API modes**: Internal (portal, ~2-5s/cmd, near-real-time) + Official (public, ~20-60s/cmd, CI/CD ready)
- **7 auth methods in a unified menu**: client creds, device code, credentials+TOTP, passkey/HSM, ESTS cookie, TAP, direct sccauth -- mode is derived from the auth choice
- **25 native LR commands** + arbitrary command execution via auto-uploaded B64 executor stubs
- **Cross-OS targeting**: Windows, Linux, macOS endpoints (auto-selects executor + encoding)
- **Transparent rate limiting**: 429 backoff, ActiveRequest smart conflict resolution (12 retries, cancel external / wait own)
- **Session lifecycle**: auto-connect, auto-reconnect on 30-min inactivity, stale session pruning, cross-machine switching
- **Auth lifecycle**: OAuth2 auto-refresh, XSRF auto-refresh (4-min TTL), silent re-auth for TOTP/passkey; `connect` command re-authenticates when session expires
- **Session reuse**: transparent auto-connect, auto-reconnect, and cross-machine switching with no user intervention
- **Multi-machine execution**: `multi` command with name pattern filtering and top-N limiting
- **Multi-command batching**: up to 5 commands per Official API call, auto-split for larger sets
- **Library management**: list, upload, delete, download, auto-upload executor stubs, 409 conflict override
- **Action management**: list, cancel (partial ID match), status detail
- **Interactive UX**: tab completion, command aliases (ls/ps/netstat), working directory tracking, help system
- **Error guidance**: context-aware messages (400->syntax, 401->reauth, 403->scopes, 429->rate limit)
- **No secrets on CLI**: credentials from config file or interactive prompt, never in command history

---

## Quick Start

### Prerequisites

- [PowerShell Core 7.0+](https://github.com/PowerShell/PowerShell/releases) (Windows, Linux, or macOS)
- Either a portal account with Live Response access (**internal mode**) or an MDE app registration with `Machine.LiveResponse` + `Library.Manage` permissions (**official mode**)

### Launch

```powershell
git clone https://github.com/akefallonitis/larac2shell.git
cd larac2shell
pwsh -File shell/Invoke-MDEShell.ps1
```

That's it. The shell presents a unified 7-method auth menu on first launch — pick one, authenticate, select a machine, and you're in a REPL. No config file, no flags, nothing to set up.

```
  Select API mode:

    Internal API  (security.microsoft.com — near real-time, ~2-5s/cmd)
    1  Credentials + MFA        username + password, TOTP/push/SMS [auto-refresh]
    2  Software passkey          FIDO2/WebAuthn JSON key file [auto-refresh]
    3  ESTS cookie               ESTSAUTHPERSISTENT from browser (~24hr)
    4  Temporary Access Pass     one-time admin-issued code
    5  Direct sccauth + XSRF     cookies from browser DevTools (~1hr)

    Official API  (api.securitycenter.microsoft.com — CI/CD ready, ~20-60s/cmd)
    6  Device code               browser login (interactive)
    7  Client credentials        app registration with client secret

  Auth method (1-7):
```

Choices 1-5 set internal mode, 6-7 set official. You can switch modes later without restarting — see **[Switching modes inline](#switching-modes-inline)** below.

### Switching modes inline

```
[INT myhost C:\]> mode
  Current mode: Internal API
  Switch with: 'mode internal' or 'mode official'.

[INT myhost C:\]> mode official
  [Mode] Switching from Internal API to official...
  (auth menu for official mode opens)
  [Mode] Now in official mode.
  Run 'machines' to list targets or 'connect <name|id>' to select one.
```

`mode <target>` disconnects any current LR session, clears the old auth state, and re-runs the auth flow for the target mode. When it returns you're authenticated in the new mode with no machine selected — run `machines` to list, or `connect <name|id>` to jump straight to a target. No restart required.

### CLI shortcuts (optional)

For scripting or when you want to skip the unified menu:

```powershell
# Pre-select the mode (narrows the auth menu to 1-5 or 6-7)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official

# Pre-select a machine (skips the picker)
pwsh -File shell/Invoke-MDEShell.ps1 -Machine myhost

# Software passkey path (internal mode)
pwsh -File shell/Invoke-MDEShell.ps1 -PasskeyPath ./keys/passkey.json

# Non-interactive single command (exits with remote command's exit code)
pwsh -File shell/Invoke-MDEShell.ps1 -Machine myhost -Command 'whoami'
```

### Config file (optional)

Only used for **one** scenario: official mode with a client secret, non-interactively. Every other auth method prompts you interactively and stores nothing on disk. If you don't need unattended client-credentials auth, you can skip this section entirely.

```powershell
Copy-Item shell/config/shell-config.example.json shell/config/shell-config.json
# Edit the file: set official.tenantId, official.clientId, official.clientSecret
pwsh -File shell/Invoke-MDEShell.ps1 -Config shell/config/shell-config.json
```

Config schema (all fields optional except `official.tenantId` + `official.clientId` when using client credentials):

| Section | Field | Description |
|---------|-------|-------------|
| `official` | `tenantId` | Azure AD tenant ID |
| `official` | `clientId` | App registration client ID |
| `official` | `clientSecret` | Client secret (omit and set `useDeviceCode: true` for device code) |
| `official` | `useDeviceCode` | `true` to use device code flow instead of client credentials |
| `defaults` | `defaultMachine` | Pre-select machine on startup (name substring or ID prefix) |
| `defaults` | `commandTimeoutSeconds` | Client-side timeout ceiling. `0` = server decides (up to 1800s). |
| `defaults` | `pollIntervalOfficial` | Official API poll interval in seconds (default 2) |
| `defaults` | `pollIntervalInternal` | Internal API poll interval in seconds (default 1) |

**Security**: Restrict filesystem permissions on any config file containing `clientSecret`. The `clientSecret` is never accepted on the command line — config file only. All internal-mode credentials (username, password, TOTP secret, cookies) are prompted interactively and never persisted to disk.

---

## Authentication Methods

The shell presents a unified 7-method auth menu on startup. Mode (internal/official) is derived from the choice.

| # | Mode | Method | How | Auto-Refresh |
|---|------|--------|-----|--------------|
| 1 | Internal | Credentials + TOTP | Interactive prompt | Yes (silent) -- only when a TOTP secret was supplied. With push/SMS MFA the session cannot auto-refresh. |
| 2 | Internal | Software passkey | `-PasskeyPath` param or prompt | Yes (silent) |
| 3 | Internal | ESTS cookie | Interactive prompt | No (~24hr) |
| 4 | Internal | Temporary Access Pass | Interactive prompt | No (one-time) |
| 5 | Internal | Direct sccauth + XSRF | Interactive prompt | No (~1hr) -- XSRF auto-refresh does not apply; the shell does not auto-refresh cookies supplied directly. |
| 6 | Official | Device code | Browser login | No (~1hr) |
| 7 | Official | Client credentials | Config file | Yes (silent) |

The `connect` command re-authenticates when the session expires, using the same method that was originally selected. Methods without auto-refresh prompt interactively again.

**In-memory credential handling**: for method 1, the supplied password and TOTP secret are retained in-memory (as plain strings, inside `$script:Int_ReauthParams`) for the lifetime of the shell process so silent re-auth can run unattended. The string objects live in the PowerShell runspace; they are not serialized to disk or passed on the command line. If that exposure is not acceptable for your threat model, use method 2 (passkey/HSM) or method 7 (client credentials) instead.

---

## Shell Commands

### Shell Control

| Command | Description |
|---------|-------------|
| `help [command]` | Show help (optionally for a specific command) |
| `help commands` | List all native LR commands with descriptions |
| `status` | Show connection status, auth state, machine info |
| `config` | Show Live Response configuration |
| `connect [name\|id]` | Re-authenticate (if expired) and select a machine |
| `disconnect` | Disconnect current LR session and clear machine |
| `multi [options] <cmd>` | Run command on multiple machines (`-top N`, `-filter pattern`) |
| `session [list]` | Show current session info or all cached sessions |
| `mode` | Show the current API mode |
| `mode internal\|official` | Switch API mode inline — disconnects the current session, tears down old auth state, and re-runs the auth menu for the target mode. Pick up with `machines` or `connect` afterwards |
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

**Pipeline detection**: Commands containing pipes (`|`), semicolons (`;`), redirects (`>>`), or subexpressions (`$(`) are always B64-wrapped, even if the first word is a native LR verb. For example, `dir C:\ | Select-Object` goes through B64, not native `dir`.

### Library Management

| Command | Description |
|---------|-------------|
| `library` | List all files in the MDE Library |
| `library refresh` | Force-refresh the library list from API |
| `library upload <path>` | Upload a local file to the library |
| `library delete <name>` | Delete a file from the library by name |
| `library download <name>` | Download a file's content from the library (Internal API: direct; Official API: via `getfile` from the endpoint's library cache once a machine is selected -- sync may take up to 10 min) |

### Action Management

| Command | Description |
|---------|-------------|
| `actions` | List pending/in-progress actions for current machine |
| `actions all` | List all recent actions across all machines |
| `actions cancel <id>` | Cancel an action by ID (partial match supported) |

---

## Architecture

### Internal vs Official API

LaraC2 Shell exposes two independent API paths to the same MDE Live Response backend. The Internal API mirrors the portal's WebSocket-like session model and delivers near-real-time responses. The Official API uses Microsoft's documented REST endpoints and is suited for automation.

| | Internal API | Official API |
|---|---|---|
| Base URL | `security.microsoft.com/apiproxy/mtp/liveResponseApi/` | `api.securitycenter.microsoft.com/api/` |
| Session | Persistent (30-min keepalive, auto-reconnect) | Per-command (stateless) |
| Poll interval | ~1s (near-realtime) | 2s |
| Multi-command | Sequential within shared session | Batched (up to 5 per API call) |
| Auth | Self-contained (ESTS/passkey/TOTP -> sccauth) | OAuth2 client credentials or device code |
| Default timeout | 1800s (server decides, not client) | 1800s (server decides, not client) |

#### What LaraC2 adds beyond the raw API

| Step | Raw Official API | LaraC2 Shell |
|------|-----------------|-------------|
| Stub upload | Manual: build multipart, POST, handle conflicts | Auto on connect, 409 override |
| B64 encode | Manual: choose UTF-16LE/UTF-8 per OS | Auto-detect OS, auto-encode |
| Build RunScript | Manual: JSON with ScriptName + Args params | Type command directly |
| Poll + fetch | Manual: loop + download link + parse JSON | Transparent: returns clean output |
| Error handling | Manual: check 400/401/403/409/429/503 | Automatic: retry, backoff, guidance |
| Multi-command | Manual: build Commands[] array | Automatic batching up to 5 |

### Key constraint

Official API and Internal API share a per-machine action queue. They cannot run simultaneously on the same machine.

### Rate Limiting (Transparent)

| Limit | Value | Handling |
|-------|-------|----------|
| LR commands per minute | 10 | 429 response with Retry-After header |
| Library uploads per minute | 100 | Sliding window queue |
| Library uploads per hour | 1500 | Hourly counter |
| HTTP 429 Too Many Requests | -- | Sleep for Retry-After header (default 35s) |
| ActiveRequestAlreadyExists | -- | Cancel conflicting action + fixed backoff (10s, then 15s up to 12 retries) |
| Bearer token expiry (official) | ~1 hour | Auto-refresh before expiry |
| sccauth expiry (internal) | ~1 hour | Silent re-auth if credentials stored |
| LR session inactivity | 30 minutes | Auto-reconnect |
| XSRF rotation | 4 minutes | Transparent refresh |

---

## Near-Real-Time Shell Feasibility

Measured latencies on a production MDE tenant, across Windows, Linux, and macOS targets:

| Operation | Internal API | Official API |
|-----------|-------------|-------------|
| `whoami` (B64) | 4-9s | 20-46s |
| `dir` (native) | 2-4s | 14-25s |
| `processes` (native) | 3-15s | 20-175s |
| `connections` (native) | 2-4s | ~15s |
| `services` (native) | 2-5s | ~15s |
| `hostname` (B64) | 4-7s | 11-16s |
| Session connect (first cmd) | 9-15s | N/A (stateless) |
| Cross-machine switch | 7-10s | 15-30s |

**Internal API: near-real-time capable.** With session reuse, native commands respond in 2-5s. This is as close to real-time as MDE allows. The bottleneck is the SenseIR agent on the target, not the framework.

**Official API: automation-grade.** Minimum ~15s per command due to stateless architecture (submit, poll, fetch). Well-suited for scripted automation and CI/CD, not interactive use.

---

## Cross-OS Support

Linux and macOS endpoints are fully supported via both API modes.

| Target OS | Internal API Avg | Official API Avg |
|-----------|-----------------|-----------------|
| Windows | ~7s | ~30s |
| Linux | ~6s | ~26-33s |
| macOS | ~6s | ~26-33s |

**What to watch for**:

1. `.sh` stubs **must** have Unix line endings (LF, not CRLF) or bash fails with "ambiguous redirect".
2. Official API library upload does **not** sync `.sh` files to Linux/macOS endpoints. Upload via Internal API (portal) or the Defender portal UI first. Once uploaded, Official API RunScript works fine.
3. `executor_b64.sh` works on Linux and macOS once properly uploaded.

---

## Testing

The test suite includes 712 offline unit tests, 301 Official-API integration tests, 251 Internal-API integration tests, plus a configurable stress-test driver.

### Prerequisites

```powershell
Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -Scope CurrentUser
```

### Offline Tests (no tenant required)

Unit tests covering module loading, B64 encoding, command building, alias resolution, tokenizer, rate limiter, auth crypto, session management, error paths, and all auth flows via Pester Mock.

```powershell
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed
```

### Internal API Tests (requires portal cookies)

Integration tests covering sccauth auth, session lifecycle, all native commands, B64 execution, cross-OS targeting.

```powershell
$env:LARAC2_SCCAUTH = 'your-sccauth-cookie'
$env:LARAC2_XSRF = 'your-xsrf-token'
Invoke-Pester ./tests/shell/LaraC2Shell.Internal.Tests.ps1 -Output Detailed
```

### Stress Tests (throughput and reliability)

```powershell
# Single-mode stress
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode official -Rounds 5

# Cross-OS stress (Windows + Linux + macOS)
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode both -Scenario crossos
```

### CI/CD (GitHub Actions)

| Job | Trigger | Platforms | Requirements |
|-----|---------|-----------|--------------|
| PSScriptAnalyzer Lint | Every push/PR | Ubuntu | None |
| Offline Tests | Every push/PR | Ubuntu + Windows + macOS | None |
| Online Tests (Official) | Conditional | Ubuntu | `LARAC2_ONLINE_TESTS` variable + `LARAC2_CONFIG` secret |
| Stress Tests | Manual dispatch | Ubuntu | `LARAC2_CONFIG` secret |

---

## Troubleshooting

| Error | Cause | Resolution |
|-------|-------|------------|
| `ActiveRequestAlreadyExists` | Another LR command is running on the target | Auto-handled (official mode): cancel conflicting action + fixed 10s/15s backoff up to 12 retries. Internal mode: wait-only. No user action needed. |
| HTTP 429 | Rate limit exceeded (10 cmds/min) | Auto-handled: sleeps for Retry-After period and retries. |
| "script not found" on Linux/macOS | .sh stub not synced to endpoint | Upload via Internal API or Defender portal UI. Official API uploads do not sync .sh files. |
| "ambiguous redirect" on Linux/macOS | .sh stub has CRLF line endings | Re-save with LF line endings and re-upload. |
| HTTP 400 on large command | B64 payload exceeds ~30 KB | Use `library upload` + `run <script>` instead. |
| HTTP 401 | Token/session expired | Shell auto-refreshes for client credentials, TOTP, and passkey. For other methods, type `connect`. |
| HTTP 403 | Insufficient permissions | Official: check `Machine.LiveResponse` + `Library.Manage` scopes. Internal: check Security Operator role. |
| HTTP 404 | Machine not found | Run `machines refresh` to reload. |

---

## Requirements

| Requirement | Detail |
|-------------|--------|
| PowerShell Core | 7.0 or later (`pwsh`) |
| MDE App Registration | Required for official mode (`Machine.LiveResponse` + `Library.Manage` permissions) |
| Operating System | Windows, Linux, or macOS (shell runs on any; targets can be any MDE-enrolled OS) |

All authentication is self-contained -- no external modules required. Internal mode auth flows are based on [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) by Fabian Bader & Nathan McNulty.

---

## File Layout

```
shell/
  Invoke-MDEShell.ps1           Main shell entry point (REPL, dispatch, help)
  modules/
    Auth-Official.ps1           OAuth2 client credentials + device code
    Auth-Internal.ps1           Self-contained ESTS/passkey/TOTP/TAP authentication
    Auth-Crypto.ps1             Crypto helpers: TOTP, WebAuthn, passkey signing, Key Vault
    Rate-Limiter.ps1            429/backoff/ActiveRequest handling
    Invoke-LRCommand.ps1        Command execution (both modes, B64 stubs, multi-machine)
    Get-Machines.ps1            Machine list + picker
    Manage-Library.ps1          Library file management + auto-init stubs
    Manage-Actions.ps1          Action list/cancel
  config/
    shell-config.example.json   Config template (copy and fill in)

stubs/
  executor_b64.ps1              Windows PS B64 executor (auto-uploaded)
  executor_b64.sh               Linux/macOS bash B64 executor (auto-uploaded)

tests/
  shell/
    LaraC2Shell.Offline.Tests.ps1    Unit tests (no tenant needed)
    LaraC2Shell.Online.Tests.ps1     Integration tests (Official API)
    LaraC2Shell.Internal.Tests.ps1   Integration tests (Internal API)
    LaraC2Shell.Stress.Tests.ps1     Stress/throughput driver (configurable scenarios)

docs/
  USER_GUIDE.md                 Step-by-step usage guide
  COMMAND_REFERENCE.md          All commands, routing, batching
  ERROR_REFERENCE.md            Error messages and fixes
  PERFORMANCE_COMPARISON.md     Stress test data and API comparison
```

---

## Authorization

See [LICENSE](LICENSE) for terms.

---

## References & Credits

| Resource | Author | Description |
|----------|--------|-------------|
| [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) | Fabian Bader, Nathan McNulty | Internal portal authentication flows (ESTS, passkey, TOTP, TAP) |
| [Running Arbitrary Commands](https://jon.glass/blog/Running-Arbitrary-Commands/) | Jon Glass | Live Response command execution techniques |
| [Troubleshoot Live Response](https://jeffreyappel.nl/how-to-troubleshoot-live-response-in-defender-for-endpoint/) | Jeffrey Appel | LR architecture, WpnService, session diagnostics |
| [MDE Internals 0x05](https://medium.com/falconforce/microsoft-defender-for-endpoint-internals-0x05-telemetry-for-sensitive-actions-1b90439f5c25) | Olaf Hartong (FalconForce) | MDE telemetry for sensitive actions, detection engineering |
| [DefenderHarvester](https://github.com/olafhartong/DefenderHarvester) | Olaf Hartong | MDE telemetry export concepts |
| [Run Live Response API](https://learn.microsoft.com/en-us/defender-endpoint/api/run-live-response) | Microsoft | Official API documentation |
| [Library Methods API](https://learn.microsoft.com/en-us/defender-endpoint/live-response-library-methods) | Microsoft | Library management API documentation |
