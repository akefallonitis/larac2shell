# LaraC2 Shell Test Suite

## Test Results (2026-04-03)

| Suite | Tests | Pass | Rate | Duration |
|-------|-------|------|------|----------|
| Offline (Pester Mock) | 736 | 736 | **100%** | 4.5 min |
| Internal Pester (live portal) | 251 | 251 | **100%** | 28 min |
| Stress Internal (myhost Win11) | 26 | 23 | **88%** | 3 min |
| Stress Official (targethost Win10) | 26 | 25 | **96%** | 13 min |
| Stress CrossOS Internal (Win+Lin+Mac) | 36 | 36 | **100%** | 4.5 min |
| Stress CrossOS Official (Win+Lin+Mac) | 36 | 30 | **83%** | 29 min |

## Test Files

| File | Type | Count | Requirements |
|------|------|-------|-------------|
| `shell/LaraC2Shell.Offline.Tests.ps1` | Unit tests (Pester Mock) | 736 | None (no tenant needed) |
| `shell/LaraC2Shell.Online.Tests.ps1` | Integration (Official API) | Variable | MDE tenant + shell-config.json |
| `shell/LaraC2Shell.Internal.Tests.ps1` | Integration (Internal API) | 251 | MDE tenant + sccauth/XSRF cookies |
| `shell/LaraC2Shell.Stress.Tests.ps1` | Stress/perf (configurable) | Variable | MDE tenant + active machines |

## Running Tests

### Prerequisites

```powershell
Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -Scope CurrentUser
```

### Offline (no credentials needed)

736 unit tests covering module loading, B64 encoding, command building, alias resolution, tokenizer, rate limiter, auth crypto, session management, error paths, and all auth flows via Pester Mock.

```powershell
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed
```

### Online Official API

Requires a config file with the `official` section (tenantId, clientId, clientSecret).

```powershell
$env:LARAC2_CONFIG = './shell/config/shell-config.json'
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -ExcludeTag Internal -Output Detailed
```

### Online Internal API

251 integration tests covering sccauth auth, session lifecycle, all native commands, B64 execution, cross-OS targeting.

```powershell
# Option 1: env vars (recommended -- no secrets on disk)
$env:LARAC2_SCCAUTH = 'your-sccauth-cookie'
$env:LARAC2_XSRF = 'your-xsrf-token'
Invoke-Pester ./tests/shell/LaraC2Shell.Internal.Tests.ps1 -Output Detailed

# Option 2: config file with internal section (for automation)
$env:LARAC2_CONFIG = './shell/config/shell-config.json'
Invoke-Pester ./tests/shell/LaraC2Shell.Internal.Tests.ps1 -Output Detailed
```

### Stress Tests

```powershell
# Standard (3 rounds)
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode official -Rounds 3

# Full scenario suite
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode internal -Rounds 3 -Scenario full

# Cross-OS (Windows + Linux + macOS)
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode both -Scenario crossos

# Internal mode with env vars (no internal section in config needed)
$env:LARAC2_SCCAUTH = '...'; $env:LARAC2_XSRF = '...'
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Config config.json -Mode internal -Machine myhost -Rounds 3
```

## Authentication for Tests

| Test Suite | Auth Method | Config Needed? |
|---|---|---|
| Offline | None | No |
| Official | Client credentials (app registration) | Yes -- `official` section |
| Internal | sccauth + XSRF cookies | No -- use env vars |
| Stress Official | Client credentials | Yes -- `official` section |
| Stress Internal | sccauth + XSRF cookies | No -- use env vars |

The `internal` section in the config is for test automation only. The interactive shell never reads it -- all internal auth is handled via the unified menu.

## CI/CD Pipeline

1. **PSScriptAnalyzer lint** -- shell modules + test files (errors fail the build)
2. **Offline tests** on Ubuntu + Windows + macOS (every push/PR, 736 tests)
3. **Online Official tests** on Ubuntu (gated by `LARAC2_ONLINE_TESTS` variable + `LARAC2_CONFIG` secret)
4. **Internal tests** -- run locally only (sccauth cookies are short-lived)
5. **Stress tests** -- manual trigger via workflow_dispatch

### Enabling Online Tests in CI

1. Go to repo Settings > Variables > Actions > add `LARAC2_ONLINE_TESTS` = `true`
2. Go to repo Settings > Secrets > Actions > add `LARAC2_CONFIG` with full JSON config (client credentials)
3. Internal API tests require short-lived browser cookies -- run locally only

## Test Coverage Areas

- Module loading and function existence (all 8 modules)
- B64 encoding (UTF-16-LE Windows, UTF-8 Linux/macOS)
- Command building (native LR + B64 executor, Official + Internal API formats)
- Pipeline detection (pipes, semicolons, redirects, subexpressions -> B64 wrap)
- Tokenizer (quotes, spaces, special chars, paths)
- Rate limiter (queue management, backoff, ActiveRequest cancel/wait, 12-retry limit)
- Auth state (Official OAuth2, Internal ESTS/passkey/TOTP/TAP/sccauth)
- Auth lifecycle (token refresh, XSRF refresh, session reconnect, silent reauth)
- Crypto (TOTP RFC 6238, Base64URL, ECDSA/DER, WebAuthn, PEM normalization)
- Session management (cache, prune, reconnect, cross-machine, disconnect)
- Machine selection, caching, and cross-OS target discovery
- Library management (upload, delete, download, stubs, conflict override)
- Action management (list, cancel, status, partial ID match)
- Cross-OS execution (Windows, Linux, macOS -- all 3 platforms proven working)
- Error paths, edge cases, and error guidance messages
- Help system, tab completion, command aliases
- Config parsing and validation
- Multi-machine execution and pipeline support
- Long-running operations and timeout handling
- Near-real-time latency benchmarks
- Cross-OS stress (Win+Lin+Mac simultaneously)

## Key Testing Findings

1. `.sh` stubs must have Unix line endings (LF, not CRLF) or bash fails with "ambiguous redirect".
2. Official API library upload does not sync `.sh` files to Linux/macOS. Upload via Internal API or Defender portal UI first.
3. `executor_b64.sh` works on Linux and macOS once properly uploaded.
4. Commands with pipes/semicolons are B64-wrapped even if they start with a native LR verb.
5. Official API and Internal API share a per-machine action queue -- cannot run simultaneously on same machine.
6. Default timeout is 1800s (server decides, not client).
