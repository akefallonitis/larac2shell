# LaraC2 Shell Architecture

## Overview

Interactive and non-interactive shell for MDE Live Response. Self-contained authentication for both internal (portal) and official (public) API modes. Internal mode auth flows are based on XDRInternals by Fabian Bader & Nathan McNulty.

---

## Two API Modes

### Internal Mode

- **Base URL**: `security.microsoft.com/apiproxy/mtp/liveResponseApi/`
- Persistent session per machine (30-min inactivity timeout, auto-reconnect)
- Near-realtime ~1s poll interval
- Auth: credentials+TOTP, software passkey, ESTS cookie, TAP, or direct sccauth
- Session auto-reauths on sccauth expiry when TOTP/passkey is stored

### Official Mode

- **Base URL**: `api.securitycenter.microsoft.com/api/`
- Per-command stateless execution via `POST /machines/{id}/runliveresponse`
- 2s poll interval
- Multi-command batching (up to 5 RunScript per API call)
- Auth: OAuth2 client credentials (app registration) or device code flow

### Shared Action Queue

Both APIs share a per-machine action queue. You cannot run Internal and Official API commands on the same machine simultaneously -- doing so causes `ActiveRequestAlreadyExists` conflicts.

---

## File Layout

| File | Purpose |
|------|---------|
| `shell/Invoke-MDEShell.ps1` | Main REPL: banner, unified auth menu, dispatch loop, help system, tab completion, prompt |
| `shell/modules/Auth-Official.ps1` | OAuth2 client credentials + device code flow, token refresh |
| `shell/modules/Auth-Internal.ps1` | Self-contained ESTS/passkey/TOTP/TAP/sccauth authentication, XSRF refresh, silent reauth |
| `shell/modules/Auth-Crypto.ps1` | TOTP (RFC 6238), Base64URL, ECDSA/DER, WebAuthn authenticator data, passkey signing, Key Vault HSM |
| `shell/modules/Rate-Limiter.ps1` | Transparent 429/backoff/ActiveRequest handling, per-minute + per-hour queues |
| `shell/modules/Invoke-LRCommand.ps1` | Command execution for both modes, B64 encoding, native command building, session management, multi-machine |
| `shell/modules/Get-Machines.ps1` | Machine list + interactive picker, dual-mode (Official + Internal API) |
| `shell/modules/Manage-Library.ps1` | Library CRUD + auto-init executor stubs, multipart upload for Internal API |
| `shell/modules/Manage-Actions.ps1` | Action list/cancel/status for both modes |
| `shell/config/shell-config.example.json` | Config template |
| `stubs/executor_b64.ps1` | Windows PS B64 executor (6 lines, auto-uploaded on connect) |
| `stubs/executor_b64.sh` | Linux/macOS bash B64 executor (6 lines, auto-uploaded on connect) |
| `tests/shell/LaraC2Shell.Offline.Tests.ps1` | 736 Pester unit tests (no tenant needed) |
| `tests/shell/LaraC2Shell.Online.Tests.ps1` | Integration tests (Official API, MDE tenant required) |
| `tests/shell/LaraC2Shell.Internal.Tests.ps1` | 251 integration tests (Internal API, portal cookies required) |
| `tests/shell/LaraC2Shell.Stress.Tests.ps1` | Stress/throughput driver (configurable rounds, scenarios, modes) |

---

## Boot Sequence

```
1. Load 8 modules (Rate-Limiter, Auth-Official, Auth-Crypto, Auth-Internal,
   Invoke-LRCommand, Get-Machines, Manage-Library, Manage-Actions)
2. Parse config file (if -Config provided)
3. Show banner
4. _Connect:
   a. _Select-Mode (unified auth menu: 7 methods, mode derived from choice)
   b. Authenticate (Official: OAuth2 / Internal: ESTS chain)
   c. Check LR config (internal: warn if unsigned scripts disabled)
   d. Initialize-MDELibraryStubs (auto-upload executor_b64.ps1 + .sh)
5. Select machine (interactive picker or -Machine param)
6. REPL loop (or single-command mode if -Command provided)
```

---

## B64 Execution Pipeline

Arbitrary commands are encoded and executed through executor stubs:

- **Windows**: UTF-16-LE Base64 encode -> `run executor_b64.ps1 <B64>` -> PowerShell `[ScriptBlock]::Create()` + `Invoke-Expression`
- **Linux/macOS**: UTF-8 Base64 encode -> `run executor_b64.sh <B64>` -> `echo $1 | base64 -d | bash`

The shell auto-detects target OS from the machine object's `osPlatform` field and selects the correct executor and encoding.

### Pipeline Detection

Commands containing pipes (`|`), semicolons (`;`), redirects (`>>`), or subexpressions (`$(`) are always B64-wrapped, even if the first word is a native LR verb. For example, `dir C:\ | Select-Object` goes through B64, not native `dir`.

---

## Auth Architecture

### Unified Auth Menu

The shell presents a single menu with all 7 auth methods. The API mode (internal/official) is derived from the choice:

```
  1  Credentials + MFA       -> internal
  2  Software passkey         -> internal
  3  ESTS cookie              -> internal
  4  Temporary Access Pass    -> internal
  5  Direct sccauth + XSRF   -> internal
  6  Device code              -> official
  7  Client credentials       -> official
```

This replaces the older two-step "choose mode, then choose auth" flow.

### Internal Auth Chain

```
Connect-MDEInternal (username + password + TOTP)
  --> _Int_ConnectByCredential
      --> Entra /authorize + /SAS/BeginAuth + /SAS/EndAuth + /SAS/ProcessAuth
          --> ESTSAUTH cookie
              --> _Int_ConnectByEstsCookie
                  --> sccauth + XSRF-TOKEN
                      --> $script:Int_Session + $script:Int_Headers
```

Alternative entry points:
- `_Int_ConnectByEstsCookie` -- skip credential step, provide ESTS cookie directly
- `_Int_ConnectByPasskey` -- FIDO2/WebAuthn signing via local PEM key or Azure Key Vault HSM
- `_Int_ConnectByTap` -- one-time admin-issued code, no MFA required
- `_Int_SetConnectionSettings` -- direct sccauth injection, bypass all Entra auth

### Official Auth

Standard OAuth2 flows:
- **Client credentials**: `POST /oauth2/v2.0/token` with `client_credentials` grant type. Auto-refreshes silently before expiry (60s safety margin).
- **Device code**: `POST /oauth2/v2.0/devicecode` followed by token polling. Cannot auto-refresh.

### Re-authentication

The `connect` command detects expired sessions and re-launches authentication. For methods with stored credentials (TOTP secret, passkey path, client credentials), re-auth is silent. For one-time methods (ESTS cookie, device code, TAP), the user is prompted.

---

## Session Lifecycle and Token Expiry

| Token/Session | Lifetime | Refresh Mechanism |
|---------------|----------|-------------------|
| sccauth (internal) | ~1 hour | Silent re-auth when TOTP/passkey stored |
| XSRF-TOKEN (internal) | 4 minutes | Auto-refresh by Auth-Internal.ps1 |
| Bearer token (official) | ~1 hour | Auto-refresh before expiry (60s safety margin) |
| LR session (internal) | 30-min inactivity | Auto-reconnect on next command |
| Machine list cache | 5 minutes | `machines refresh` to force reload |
| Library list cache | 5 minutes | `library refresh` to force reload |

---

## Rate Limiting

Handled transparently in `Rate-Limiter.ps1`. All callers use `Invoke-MDERequest` -- never `Invoke-RestMethod` directly (for official mode).

| Limit | Value | Handling |
|-------|-------|---------|
| LR commands/min | 10 | Sliding window queue + 429 auto-retry |
| Library uploads/min | 100 | Sliding window queue |
| Library uploads/hour | 1500 | Hourly counter |
| HTTP 429 | Retry-After header (default 35s) | Sleep + retry (up to 5 retries) |
| ActiveRequestAlreadyExists | 1 per machine | Cancel external action + exponential backoff (up to 12 retries) |
| 502/503/504 | Transient | Exponential backoff up to 60s (up to 5 retries) |
| 401 | Token expired | Auto-refresh + retry (2s delay) |

---

## API Endpoints Reference

### Official API (`api.securitycenter.microsoft.com`)

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `/oauth2/token` | POST | OAuth2 token acquisition |
| `/api/machines` | GET | List enrolled machines |
| `/api/machines/{id}/runliveresponse` | POST | Execute LR command (Commands array, up to 5) |
| `/api/machineactions/{id}` | GET | Poll action status |
| `/api/machineactions/{id}/GetLiveResponseResultDownloadLink(index=N)` | GET | Download result blob |
| `/api/machineactions/{id}/cancel` | POST | Cancel an action |
| `/api/libraryfiles` | GET | List library files |
| `/api/libraryfiles` | POST | Upload library file |
| `/api/libraryfiles/{id}` | DELETE | Delete library file |

### Internal API (`security.microsoft.com/apiproxy/mtp/`)

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `liveResponseApi/create_session` | POST | Create LR session for a machine |
| `liveResponseApi/create_command` | POST | Execute command in session |
| `liveResponseApi/commands/{id}` | GET | Poll command result |
| `liveResponseApi/close_session` | POST | Disconnect session |
| `liveResponseApi/library/` | GET/POST/DELETE | Library management (multipart upload) |
| `ndr/machines` | GET | Machine list |
| `responseApiPortal/requests/latest` | GET | Action list |

---

## Cross-OS Matrix

| Target OS | Executor Stub | Encoding | Execution Method |
|-----------|--------------|----------|------------------|
| Windows | `executor_b64.ps1` | UTF-16-LE Base64 | PowerShell ScriptBlock |
| Linux | `executor_b64.sh` | UTF-8 Base64 | bash |
| macOS | `executor_b64.sh` | UTF-8 Base64 | bash |

### Cross-OS Constraints

1. `.sh` stubs **must** have Unix line endings (LF, not CRLF) or bash fails with "ambiguous redirect".
2. Official API library upload does **not** sync `.sh` files to Linux/macOS endpoints. Upload via Internal API (portal) or the Defender portal UI first.
3. `executor_b64.sh` works on Linux and macOS once properly uploaded.

---

## API Technical Constraints

| Constraint | Value |
|------------|-------|
| Valid command types | `RunScript`, `PutFile`, `GetFile` (case-sensitive) |
| Command args size | 30 KB reliable, 35 KB timeout risk, 40 KB+ rejected |
| Multi-command batch | Up to 5 `RunScript` commands per API call (official mode) |
| Default timeout | 1800s (server decides, not client) |
| RunScript timeout | 10 minutes |
| GetFile / FindFile timeout | 30 minutes |
| Library file upload size | 20 MB max |
| GetFile download size | 3 GB max |
| FileInfo size limit | 30 GB |
| Concurrent sessions (tenant) | 25 max |
| Concurrent sessions (user) | 10 max |
| Session queue wait | Up to 2 hours if machine unavailable |
| Batch failure cascade | Remaining commands skipped on first failure |
| Script sync delay | Up to 10 minutes after library upload |
| Shared action queue | Official + Internal share per-machine queue |

---

## Config File Structure

Config is **only required for Official API** (client credentials). Internal API auth is fully interactive via the unified menu.

```json
{
  "official": {
    "tenantId": "...",
    "clientId": "...",
    "clientSecret": "...",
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

### Config Loading Priority

- CLI parameter `-Mode` overrides config `mode`
- CLI parameter `-Machine` overrides config `defaults.defaultMachine`
- Environment variable `LARAC2_CONFIG` can point to the config file for test scripts

---

## Testing

### Test Results (2026-04-03)

| Suite | Tests | Pass | Rate | Duration |
|-------|-------|------|------|----------|
| Offline (Pester Mock) | 736 | 736 | **100%** | 4.5 min |
| Internal Pester (live portal) | 251 | 251 | **100%** | 28 min |
| Stress Internal (Windows 11 target) | 26 | 23 | **88%** | 3 min |
| Stress Official (Windows 10 target) | 26 | 25 | **96%** | 13 min |
| Stress CrossOS Internal (Win+Lin+Mac) | 36 | 36 | **100%** | 4.5 min |
| Stress CrossOS Official (Win+Lin+Mac) | 36 | 30 | **83%** | 29 min |

### Running Tests

```powershell
# Offline unit tests (no tenant needed)
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed

# Internal API integration tests (portal cookies)
$env:LARAC2_SCCAUTH = '...'; $env:LARAC2_XSRF = '...'
Invoke-Pester ./tests/shell/LaraC2Shell.Internal.Tests.ps1 -Output Detailed

# Stress tests
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Mode official -Rounds 5
```

### CI/CD Pipeline

```
1. PSScriptAnalyzer lint (errors fail the build)
2. Offline tests on Ubuntu + Windows + macOS (every push/PR)
3. Online Official tests on Ubuntu (gated by LARAC2_ONLINE_TESTS + LARAC2_CONFIG secret)
4. Internal tests: run locally only (sccauth cookies are short-lived)
5. Stress tests: manual trigger via workflow_dispatch
```

---

## Framework Bugs Found & Fixed

| # | Bug | Found Via | Fix |
|---|-----|-----------|-----|
| 1 | OS comparison wrong | Online test | Fixed -- correct executor selection |
| 2 | Cancel regex mismatch | Online test | Fixed -- 5-min waste per conflict eliminated |
| 3 | Cancel no machine ID | Online test | Fixed -- fallback now triggers |
| 4 | No XsrfToken param | Internal test | Fixed -- direct auth reliable |
| 5 | Hardcoded B64 param_ids | Internal test | Fixed -- dynamic from command definitions |
| 6 | Hardcoded rate limits | Audit | Fixed -- uses server Retry-After |
| 7 | No API error guidance | Audit | Fixed -- context-aware messages |
| 8 | XSRF 4-min expiry | Internal test | Fixed -- transparent refresh |
| 9 | B64 real param_ids | Internal test | Fixed -- API uses id/parameters |
| 10 | Cancel own actions | Design review | Fixed -- distinguish own vs external |
| 11 | Reauth kills session on transient 401 | Internal test | Fixed -- XSRF refresh before kill |
| 12 | ActiveRequest MaxRetries too low (5) | Online test | Fixed -- extended to 12 retries |
| 13 | Shared per-machine action queue | Stress test | Known limitation -- documented |
| 14 | Stress test auth ignoring env vars | Stress test | Fixed -- env vars checked first |
