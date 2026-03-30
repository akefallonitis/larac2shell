# LaraC2-InteractiveShell -- AI Assistant Context

## Authorization and Disclosure

- **Author**: Alex Kefallonitis -- https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/
- **Authorized use only** -- see DISCLAIMER.md and LICENSE.
- Security research findings (F45-F79) archived in `research/` for MSRC reference only.
- **NOT in scope**: LSASS, credentials, WMI/sched-task persistence, C2, lateral movement.

---

## Current Focus: LaraC2 Shell (Production-Ready)

Production-ready interactive and non-interactive shell for MDE Live Response.
Self-contained authentication for both internal (portal) and official (public) API modes. Internal mode auth flows are based on XDRInternals by Fabian Bader & Nathan McNulty (https://github.com/MSCloudInternals/XDRInternals).

---

## Two API Modes

### Internal Mode

- **Base URL**: `security.microsoft.com/apiproxy/mtp/liveResponseApi/`
- Persistent session per machine (30-min inactivity timeout, auto-reconnect)
- Near-realtime ~1s poll interval
- Auth: ESTS cookie, software passkey, username+password+TOTP, or Temporary Access Pass (self-contained)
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
| `shell/modules/Auth-Internal.ps1` | Self-contained ESTS/passkey/TOTP authentication |
| `shell/modules/Auth-Crypto.ps1` | Crypto helpers: TOTP, WebAuthn, passkey signing |
| `shell/modules/Rate-Limiter.ps1` | Transparent 429/backoff/ActiveRequest handling |
| `shell/modules/Invoke-LRCommand.ps1` | Command execution (both modes, B64 stubs) |
| `shell/modules/Get-Machines.ps1` | Machine list + picker |
| `shell/modules/Manage-Library.ps1` | Library list/upload/delete + auto-init stubs |
| `shell/modules/Manage-Actions.ps1` | Action list/cancel |
| `shell/config/shell-config.example.json` | Config template |
| `stubs/executor_b64.ps1` | Windows PS B64 executor (auto-uploaded on connect) |
| `stubs/executor_b64.sh` | Linux/macOS bash B64 executor (auto-uploaded on connect) |
| `scripts/analyze_results.ps1` | Post-run gap analysis + regression detection |
| `scripts/update_docs.ps1` | Auto-update docs with test evidence |
| `tests/shell/LaraC2Shell.Offline.Tests.ps1` | Pester unit tests (580+ tests, no tenant needed) |
| `tests/shell/LaraC2Shell.Online.Tests.ps1` | Pester integration tests (150+ tests, MDE tenant required) |
| `tests/shell/LaraC2Shell.Stress.Tests.ps1` | Stress/throughput tests (parametrized driver script) |
| `research/` | Archived security research (F45-F79, MSRC reference) |
| `research/harness/` | Legacy test harnesses (ultimate_stress, debug_b64) |
| `PSScriptAnalyzerSettings.psd1` | PSScriptAnalyzer linter configuration |

---

## Architecture Notes

### B64 Execution Pipeline

Arbitrary commands are encoded and executed through executor stubs:

- **Windows**: UTF-16-LE Base64 encode -> `executor_b64.ps1` -> PowerShell ScriptBlock (`Invoke-Expression`)
- **Linux/macOS**: UTF-8 Base64 encode -> `executor_b64.sh` -> bash

The shell auto-detects target OS and selects the correct executor and encoding.

### Auth Architecture

Auth-Internal.ps1 + Auth-Crypto.ps1 handle all portal authentication (ESTS cookie, credential+TOTP, FIDO2 passkey, Temporary Access Pass). Once auth tokens are obtained, the shell makes portal API calls directly.

For official mode, standard OAuth2 flows are used (client credentials or device code) and the shell calls the public MDE API directly.

### Rate Limiting

Handled transparently in `Rate-Limiter.ps1`:

- Token bucket: 10 LR commands/min, 100 library uploads/min
- HTTP 429: sleep for `Retry-After` header value (default 35s)
- `ActiveRequestAlreadyExists`: cancel conflicting action + exponential backoff + retry
- All rate limiting is invisible to the user

### Cross-Platform

PowerShell Core 7.0+ only. The shell itself runs identically on Windows, Linux, and macOS. Target machines can be any MDE-enrolled OS.

---

## Internal Auth Chain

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
- Software passkey -- Auth-Crypto.ps1 handles FIDO2/WebAuthn passkey signing
- Temporary Access Pass -- one-time admin-issued code, no MFA required
- sccauth cookie -- direct injection, bypass all Entra auth

---

## Session Lifecycle and Token Expiry

| Token/Session | Lifetime | Refresh Mechanism |
|---------------|----------|-------------------|
| sccauth (internal) | ~1 hour | Silent re-auth when TOTP/passkey stored |
| XSRF-TOKEN (internal) | 5 minutes | Auto-refresh by Auth-Internal.ps1 |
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
| `tests/shell/LaraC2Shell.Offline.Tests.ps1` | Pester unit tests (580+ tests): module loading, B64 encoding, command building, alias resolution, tokenizer, rate limiter, auth crypto, session management, config parsing, help system, tab completion, error paths |
| `tests/shell/LaraC2Shell.Online.Tests.ps1` | Pester integration tests (150+ tests): auth, machines, library, commands, actions, batching, cross-OS execution |
| `tests/shell/LaraC2Shell.Stress.Tests.ps1` | Stress/throughput driver: configurable rounds, latency stats, pass/fail rates |
| `scripts/analyze_results.ps1` | Gap analysis + regression check against prior results |
| `scripts/update_docs.ps1` | Auto-update documentation with latest test evidence |

### Running Tests

```powershell
# Offline unit tests (no tenant needed)
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed

# Online integration tests (requires config with app registration)
$env:LARAC2_CONFIG = './shell/config/shell-config.json'
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -Output Detailed

# Stress tests
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Mode official -Rounds 5
```

### CI/CD Pipeline

```
1. PSScriptAnalyzer lint (errors fail the build, warnings reported)
2. Offline tests on Ubuntu + Windows (every push/PR)
3. Online tests on Ubuntu (gated by LARAC2_ONLINE_TESTS variable + LARAC2_CONFIG secret)
   - Client credentials only (device code, ESTS, passkey require interactive auth)
   - Internal API tests excluded via -ExcludeTag Internal
```

### Test Loop (Research Iterations)
5. Expand ultimate_stress.ps1 with new tests
6. Commit -> repeat
```

---

## API Technical Constraints

- **Command types**: Only `RunScript`, `PutFile`, `GetFile` accepted (case-sensitive -- `runscript` returns 400)
- **Args limits**: 30KB reliable, 35KB timeout, 40KB+ rejected
- **Multi-command**: Up to 5 RunScript commands in one API call
- **Race window**: NOT viable -- `ActiveRequestAlreadyExists` enforces sequential execution
- **Rate limits**: 10 LR commands/min, 100 library uploads/min, 1500 library uploads/hour
- **Library upload size**: 20 MB max per file
- **Batch failure cascade**: If any command in a multi-command batch fails, remaining commands are not executed
- **Script sync delay**: Library scripts may take up to 10 minutes to propagate to endpoints after upload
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
  "defaults": {
    "pollIntervalOfficial": 2,
    "pollIntervalInternal": 1,
    "commandTimeoutSeconds": 300,
    "defaultMachine": ""
  }
}
```

Internal auth priority: estsCookie > passkeyPath > credential+TOTP > TAP.

All internal mode authentication is self-contained. No external modules are required.
