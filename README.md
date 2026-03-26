# MDE Live Response Shell

Interactive and non-interactive shell for Microsoft Defender for Endpoint Live Response.
Cross-platform via **PowerShell Core** (`pwsh`) — runs on Windows, Linux, and macOS.

---

## Features

| | Internal API | Official API |
|---|---|---|
| Auth | TOTP + credentials, ESTS cookie, software passkey | App registration, device code |
| Session | Persistent (30-min keepalive, auto-reconnect) | Per-command |
| Poll interval | ~1s (near-realtime) | 2s |
| Multi-command | Sequential, shared session | Batched (up to 5 per call) |
| Rate limiting | Transparent (portal enforced) | Transparent (10/min, 50 lib/hr) |
| Windows targets | ✓ | ✓ |
| Linux targets | ✓ | ✓ |
| macOS targets | ✓ | ✓ |

**Arbitrary command execution** via B64 executor stubs (auto-uploaded on connect):
- Windows → `executor_b64.ps1` (UTF-16-LE B64 → PowerShell ScriptBlock)
- Linux/macOS → `executor_b64.sh` (UTF-8 B64 → bash)

---

## Quick Start

### Prerequisites
- [PowerShell Core 7.2+](https://github.com/PowerShell/PowerShell/releases)
- [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) — for internal API mode
- MDE app registration with `Machine.LiveResponse` + `Library.Manage` permissions — for official mode

### Internal API (recommended — near-realtime)

```powershell
# Clone XDRInternals adjacent to this repo
git clone https://github.com/MSCloudInternals/XDRInternals ../xdrinternals

# Connect with credentials + TOTP (non-interactive MFA)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -TotpSecret 'YOUR_BASE32_SECRET'

# Or with ESTS cookie (from browser DevTools → Application → Cookies → ESTSAUTHPERSISTENT)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -EstsCookie 'ESTSAUTHPERSISTENT=...'

# Or with software passkey
pwsh -File shell/Invoke-MDEShell.ps1 -Mode internal -PasskeyPath './keys/passkey.json'
```

### Official API (app registration)

```powershell
# Copy and fill in config
cp shell/config/shell-config.example.json shell/config/shell-config.json
# Edit: tenantId, clientId, clientSecret

pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config shell/config/shell-config.json

# Or device code (no secret needed)
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official
# → prompts for tenant/client ID, opens browser for login
```

### Non-interactive (scripting)

```powershell
pwsh -File shell/Invoke-MDEShell.ps1 -Mode official -Config ./config.json -Machine 'blackhat' -Command 'whoami'
```

---

## Shell Commands

```
help [command]           Show help
status                   Auth mode, machine, session state
mode [official|internal] Show or switch API mode

machines                 List machines and pick one
connect [name|id]        Switch to a machine

whoami / ipconfig / ps / ls / ...   Run any command on remote
run <script> [args]      Run library script directly
getfile <path>           Download file from remote
putfile <name>           Upload library file to remote working dir
processes                List remote processes
connections              List network connections

library                  List library files
library upload <path>    Upload local file to library
library delete <name>    Delete library file

actions                  List pending/in-progress actions
actions all              List all recent actions
actions cancel <id>      Cancel an action

exit / quit / q          Exit
```

---

## File Layout

```
shell/
├── Invoke-MDEShell.ps1       Main shell (run this)
├── modules/
│   ├── Auth-Official.ps1     OAuth2 client creds + device code
│   ├── Auth-Internal.ps1     XDRInternals ESTS/passkey/TOTP wrapper
│   ├── Rate-Limiter.ps1      429/backoff/ActiveRequest handling
│   ├── Invoke-LRCommand.ps1  Command execution (official + internal)
│   ├── Get-Machines.ps1      Machine list + picker
│   ├── Manage-Library.ps1    Library file management
│   └── Manage-Actions.ps1    Action list/cancel
└── config/
    └── shell-config.example.json

stubs/
├── executor_b64.ps1    Windows PS executor (auto-uploaded)
├── executor_b64.sh     Linux/macOS bash executor (auto-uploaded)
├── executor_raw.ps1    Raw PS executor
└── executor_cmd.ps1    cmd.exe wrapper

research/               Archived security research (F45–F79, MSRC reference)
├── README.md
├── DIRECT_EXEC_REPORT.md
├── SUMMARY_MATRIX.md
├── harness/ultimate_stress.ps1
└── results/*.json
```

---

## API Limits (handled transparently)

| Limit | Value | How handled |
|---|---|---|
| LR commands/min | 10 | Token bucket — sleeps if window full |
| Library uploads/hr | 50 | Token bucket |
| 429 Too Many Requests | — | Sleep Retry-After (default 35s) |
| ActiveRequestAlreadyExists | — | Cancel + exponential backoff |
| Token expiry (official) | ~1hr | Auto-refresh |
| Session expiry (internal) | ~1hr sccauth | Silent re-auth if creds/passkey stored |
| LR session inactivity | 30 min | Auto-reconnect |
| XSRF rotation | 5 min | Transparent (XDRInternals) |

---

## Authorization

Authorized use only. See [DISCLAIMER.md](DISCLAIMER.md) and [LICENSE](LICENSE).
Security research findings archived in [research/](research/) for MSRC reference.
