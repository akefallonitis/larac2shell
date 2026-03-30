# LaraC2 Shell Test Suite

## Test Files

| File | Type | Count | Requirements |
|------|------|-------|-------------|
| `LaraC2Shell.Offline.Tests.ps1` | Unit tests | 580+ | None (no tenant needed) |
| `LaraC2Shell.Online.Tests.ps1` | Integration | 150+ | MDE tenant + shell-config.json |
| `LaraC2Shell.Stress.Tests.ps1` | Stress/perf | Configurable | MDE tenant + active machines |

## Running Tests

### Offline (no credentials needed)
```powershell
Invoke-Pester ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed
```

### Online Official API
```powershell
$env:LARAC2_CONFIG = './shell/config/shell-config.json'
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -ExcludeTag Internal -Output Detailed
```

### Online Internal API
```powershell
# Requires sccauth + XSRF-TOKEN cookies from browser DevTools
Invoke-Pester ./tests/shell/LaraC2Shell.Online.Tests.ps1 -Tag Internal -Output Detailed
```

### Stress Tests
```powershell
pwsh -File tests/shell/LaraC2Shell.Stress.Tests.ps1 -Mode official -Rounds 3
```

## CI/CD Pipeline

1. **PSScriptAnalyzer lint** (errors fail, warnings reported)
2. **Offline tests** on Ubuntu + Windows (every push/PR)
3. **Online tests** on Ubuntu (gated by `LARAC2_ONLINE_TESTS` variable)

## Test Coverage Areas

- Module loading and function existence
- B64 encoding (UTF-16-LE Windows, UTF-8 Linux/macOS)
- Command building (native LR + B64 executor, Official + Internal)
- Tokenizer (quotes, spaces, special chars, paths)
- Rate limiter (queue management, backoff, cancel)
- Auth state (Official OAuth2, Internal ESTS/passkey/TOTP/TAP)
- Crypto (TOTP, Base64URL, ECDSA, WebAuthn)
- Session management (cache, prune, reconnect)
- Machine selection and caching
- Library management (upload, delete, download, stubs)
- Action management (list, cancel, status)
- Cross-OS execution (Windows, Linux, macOS)
- Error paths and edge cases
- Help system and tab completion
- Config parsing
