# LaraC2-InteractiveShell -- AI Assistant Context

## Authorization and Disclosure

- **Author**: Alex Kefallonitis -- https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/
- **Authorized use only** -- see DISCLAIMER.md and LICENSE.
- Security research findings (F45-F79) archived in `research/` for MSRC reference only.
- **NOT in scope**: LSASS, credentials, WMI/sched-task persistence, C2, lateral movement.

---

## Current Focus: LaraC2 Shell (Production-Ready)

Production-ready interactive and non-interactive shell for MDE Live Response.
Built on XDRInternals (https://github.com/MSCloudInternals/XDRInternals) for internal auth, plus the official MDE public API.

---

## Two API Modes

### Internal Mode

- **Base URL**: `security.microsoft.com/apiproxy/mtp/liveResponseApi/`
- Persistent session per machine (30-min inactivity timeout, auto-reconnect)
- Near-realtime ~1s poll interval
- Auth: ESTS cookie, software passkey, or username+password+TOTP via XDRInternals
- Session auto-reauths on sccauth expiry when TOTP/passkey is stored

### Official Mode

- **Base URL**: `api.securitycenter.microsoft.com/api/`
- Per-command stateless execution via `POST /machines/{id}/runliveresponse`
- 2s poll interval
- Multi-command batching (up to 5 RunScript per API call)
- Auth: OAuth2 client credentials (app registration) or device code flow

---

## Key Files

| File | Purpose |
|------|---------|
| `shell/Invoke-MDEShell.ps1` | Main REPL entry point |
| `shell/modules/Auth-Official.ps1` | OAuth2 client credentials + device code |
| `shell/modules/Auth-Internal.ps1` | XDRInternals ESTS/passkey/TOTP wrapper |
| `shell/modules/Rate-Limiter.ps1` | Transparent 429/backoff/ActiveRequest handling |
| `shell/modules/Invoke-LRCommand.ps1` | Command execution (both modes, B64 stubs) |
| `shell/modules/Get-Machines.ps1` | Machine list + picker |
| `shell/modules/Manage-Library.ps1` | Library list/upload/delete + auto-init stubs |
| `shell/modules/Manage-Actions.ps1` | Action list/cancel |
| `shell/config/shell-config.example.json` | Config template |
| `stubs/executor_b64.ps1` | Windows PS B64 executor (auto-uploaded on connect) |
| `stubs/executor_b64.sh` | Linux/macOS bash B64 executor (auto-uploaded on connect) |
| `stubs/executor_raw.ps1` | Raw code to ScriptBlock executor |
| `stubs/executor_cmd.ps1` | cmd.exe /c wrapper |
| `stubs/probe_context.ps1` | Standalone execution context probe |
| `stubs/clm_probe.ps1` | CLM detection probe |
| `stubs/bare_vehicle.ps1` | Bare vehicle stub |
| `stubs/diag_raw.ps1` | Diagnostic raw stub |
| `scripts/analyze_results.ps1` | Post-run gap analysis + regression detection |
| `scripts/update_docs.ps1` | Auto-update docs with test evidence |
| `tests/ultimate_stress.ps1` | Canonical test harness -- 15 sections (0-14), ~139 tests |
| `tests/debug_b64.ps1` | B64 encoding debug utility |
| `tests/results/*.json` | Test result artifacts |
| `research/` | Archived security research (F45-F79, MSRC reference) |

---

## Architecture Notes

### B64 Execution Pipeline

Arbitrary commands are encoded and executed through executor stubs:

- **Windows**: UTF-16-LE Base64 encode -> `executor_b64.ps1` -> PowerShell ScriptBlock (`Invoke-Expression`)
- **Linux/macOS**: UTF-8 Base64 encode -> `executor_b64.sh` -> bash

The shell auto-detects target OS and selects the correct executor and encoding.

### Auth Architecture

XDRInternals is used **only for authentication** in internal mode. Once auth tokens are obtained, the shell makes portal API calls directly. The shell does not use XDRInternals for any API calls.

For official mode, standard OAuth2 flows are used (client credentials or device code) and the shell calls the public MDE API directly.

### Rate Limiting

Handled transparently in `Rate-Limiter.ps1`:

- Token bucket: 10 LR commands/min, 50 library uploads/hr
- HTTP 429: sleep for `Retry-After` header value (default 35s)
- `ActiveRequestAlreadyExists`: cancel conflicting action + exponential backoff + retry
- All rate limiting is invisible to the user

### Cross-Platform

PowerShell Core 7.0+ only. The shell itself runs identically on Windows, Linux, and macOS. Target machines can be any MDE-enrolled OS.

---

## XDRInternals Auth Chain

```
Connect-XdrByCredential (username + password + TOTP)
  --> ESTSAUTH cookie
      --> Connect-XdrByEstsCookie
          --> sccauth + XSRF-TOKEN
              --> $script:session + $script:headers (XDRInternals module scope)
```

Alternative entry points:
- `Connect-XdrByEstsCookie` -- skip credential step, provide ESTS cookie directly
- Software passkey -- XDRInternals handles passkey-based auth
- sccauth cookie -- direct injection, bypass all XDRInternals auth

### XDRInternals Location

Expected at: `../xdrinternals/repo/XDRInternals/XDRInternals.psm1` (relative to repo root).
Override with `-XdrModulePath` parameter or `xdrModulePath` config field.

---

## Session Lifecycle and Token Expiry

| Token/Session | Lifetime | Refresh Mechanism |
|---------------|----------|-------------------|
| sccauth (internal) | ~1 hour | Silent re-auth when TOTP/passkey stored |
| XSRF-TOKEN (internal) | 5 minutes | Auto-refresh by XDRInternals |
| Bearer token (official) | ~1 hour | Auto-refresh before expiry via `Auth-Official.ps1` |
| LR session (internal) | 30-min inactivity | Auto-reconnect on next command |
| Machine list cache | 5 minutes | `machines refresh` to force reload |

---

## API Endpoints Reference

### Official API (`api.securitycenter.microsoft.com`)

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `/oauth2/token` | POST | OAuth2 token acquisition |
| `/api/machines` | GET | List enrolled machines |
| `/api/machines/{id}/runliveresponse` | POST | Execute LR command |
| `/api/machineactions/{id}` | GET | Poll action status |
| `/api/machineactions/{id}/GetLiveResponseResultDownloadLink(index=0)` | GET | Download result blob |
| `/api/machineactions/{id}/cancel` | POST | Cancel an action |
| `/api/libraryfiles` | GET | List library files |
| `/api/libraryfiles` | POST | Upload library file |
| `/api/libraryfiles/{id}` | DELETE | Delete library file |

### Internal API (`security.microsoft.com/apiproxy/mtp/`)

| Endpoint | Method | Purpose |
|----------|--------|---------|
| `liveResponseApi/connected_machines/{id}/sessions` | POST | Create LR session |
| `liveResponseApi/sessions/{id}/commands` | POST | Execute command in session |
| `liveResponseApi/sessions/{id}/commands/{id}` | GET | Poll command result |
| `liveResponseApi/sessions/{id}` | DELETE | Disconnect session |
| `machineActions/` | GET | List machine actions |

---

## Cross-OS Matrix

| Target OS | Executor Stub | Encoding | Execution Method |
|-----------|--------------|----------|------------------|
| Windows | `executor_b64.ps1` | UTF-16-LE Base64 | PowerShell ScriptBlock |
| Linux | `executor_b64.sh` | UTF-8 Base64 | bash |
| macOS | `executor_b64.sh` | UTF-8 Base64 | bash |

The shell detects target OS from the machine object's `osPlatform` field and selects the appropriate stub automatically.

---

## Testing

### Test Files

| File | Purpose |
|------|---------|
| `tests/ultimate_stress.ps1` | Canonical harness -- 15 sections (0-14), ~139 tests. Section 0 auto-uploads stubs. |
| `tests/debug_b64.ps1` | B64 encoding verification |
| `scripts/analyze_results.ps1` | Gap analysis + regression check against prior results |
| `scripts/update_docs.ps1` | Auto-update documentation with latest test evidence |

### Running Tests

```powershell
# Full harness (requires MDE API credentials configured in the script)
pwsh -File tests/ultimate_stress.ps1

# Post-run analysis
pwsh -File scripts/analyze_results.ps1

# Update docs with evidence
pwsh -File scripts/update_docs.ps1
```

### Autonomous Test Loop

```
1. Run tests/ultimate_stress.ps1 (Section 0 auto-uploads stubs to Library)
2. Run scripts/analyze_results.ps1 -> gap analysis + regression check
3. Run scripts/update_docs.ps1 -> auto-update evidence in docs
4. Identify FAIL/TIMEOUT patterns -> new test candidates
5. Expand ultimate_stress.ps1 with new tests
6. Commit -> repeat
```

---

## API Technical Constraints

- **Command types**: Only `RunScript`, `PutFile`, `GetFile` accepted (case-sensitive -- `runscript` returns 400)
- **Args limits**: 30KB reliable, 35KB timeout, 40KB+ rejected
- **Multi-command**: Up to 5 RunScript commands in one API call
- **Race window**: NOT viable -- `ActiveRequestAlreadyExists` enforces sequential execution
- **Rate limits**: 10 LR commands/min, 50 library uploads/hour
- **Preferred executor**: `executor_b64.ps1` -- auto-uploaded by shell on connect and by Section 0 of harness

---

## Config File Structure

```json
{
  "mode": "official | internal",
  "official": {
    "tenantId": "...",
    "clientId": "...",
    "clientSecret": "...",
    "useDeviceCode": false
  },
  "internal": {
    "username": "admin@contoso.com",
    "totpSecret": "BASE32...",
    "estsCookie": "",
    "passkeyPath": "",
    "tenantId": ""
  },
  "xdrModulePath": "",
  "defaults": {
    "pollIntervalOfficial": 2,
    "pollIntervalInternal": 1,
    "commandTimeoutSeconds": 300,
    "defaultMachine": ""
  }
}
```

Internal auth priority: estsCookie > passkeyPath > credential+TOTP.
