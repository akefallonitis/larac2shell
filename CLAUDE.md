# LaraC2-InteractiveShell — Project Instructions

## Authorization & Disclosure
- **Author**: Alex Kefallonitis — https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/
- **Authorized use only** — see DISCLAIMER.md and LICENSE.
- Security research findings (F45–F79) archived in `research/` for MSRC reference only.

---

## Current Focus: MDE Live Response Interactive Shell

Production-ready interactive/non-interactive shell for MDE Live Response.
Built on XDRInternals (https://github.com/MSCloudInternals/XDRInternals) + official API.

### Two API Modes
- **Internal** (`security.microsoft.com/apiproxy/mtp/liveResponseApi/`): persistent session, 1s polling, TOTP/passkey/ESTS auth via XDRInternals
- **Official** (`api.securitycenter.microsoft.com/api/`): client creds / device code, 2s polling, multi-command batching

### Key Files
| File | Purpose |
|------|---------|
| `shell/Invoke-MDEShell.ps1` | Main REPL (entry point) |
| `shell/modules/Auth-Official.ps1` | OAuth2 client creds + device code |
| `shell/modules/Auth-Internal.ps1` | XDRInternals ESTS/passkey/TOTP wrapper |
| `shell/modules/Rate-Limiter.ps1` | Transparent 429/backoff/ActiveRequest handling |
| `shell/modules/Invoke-LRCommand.ps1` | Command execution (both modes, B64 stubs) |
| `shell/modules/Get-Machines.ps1` | Machine list + picker |
| `shell/modules/Manage-Library.ps1` | Library list/upload/delete + auto-init stubs |
| `shell/modules/Manage-Actions.ps1` | Action list/cancel |
| `stubs/executor_b64.ps1` | Windows PS B64 executor (auto-uploaded) |
| `stubs/executor_b64.sh` | Linux/macOS bash B64 executor (auto-uploaded) |
| `shell/config/shell-config.example.json` | Config template |
| `research/` | Archived security research (F45–F79, MSRC reference) |

### Architecture Notes
- **B64 execution**: arbitrary commands encoded UTF-16-LE (Windows) or UTF-8 (Linux/macOS) → executor stub → ScriptBlock/bash
- **Internal session**: auto-reconnects on 30-min inactivity; auto-reauths on sccauth expiry if TOTP/passkey stored
- **XSRF**: handled transparently by XDRInternals (5-min cache, auto-refresh)
- **Rate limits**: token bucket (10 LR/min, 50 lib/hr), 429 backoff, ActiveRequest cancel+retry — all invisible to user
- **Cross-platform**: PowerShell Core 7.2+ only — identical on Windows/Linux/macOS

### XDRInternals Auth Chain
```
Connect-XdrByCredential (username + password + TOTP)
  └─→ ESTSAUTH cookie
      └─→ Connect-XdrByEstsCookie
          └─→ sccauth + XSRF-TOKEN
              └─→ $script:session + $script:headers (XDRInternals module scope)
```
XSRF auto-refreshes every 5 min. sccauth lasts ~1hr — re-auth is silent when creds/passkey stored.

### XDRInternals Location
Expected at: `../xdrinternals/repo/XDRInternals/XDRInternals.psm1` (relative to repo root)
Or pass `-XdrModulePath` to `shell/Invoke-MDEShell.ps1`.

**NOT in scope**: LSASS, credentials, WMI/sched-task persistence, C2, lateral movement

---

## Canonical File Set

| File | Purpose |
|------|---------|
| `README.md` | Project overview + 16-finding summary |
| `TECHNIQUES.md` | All 15 wrapper methods + API bypass matrix |
| `DISCLAIMER.md` | Authorized research + disclosure status |
| `LICENSE` | MIT + authorized-use restriction |
| `docs/DIRECT_EXEC_REPORT.md` | **MSRC PRIMARY** — F45–F60, full evidence |
| `docs/BOUNTY_REPORT.md` | Comprehensive — all findings F1–F60 |
| `docs/SUMMARY_MATRIX.md` | Finding matrix + MITRE mapping |
| `stubs/executor_b64.ps1` | **PRIMARY VEHICLE** — B64→ScriptBlock (must be in MDE Library) |
| `stubs/executor_raw.ps1` | Raw code→ScriptBlock |
| `stubs/executor_cmd.ps1` | cmd.exe /c wrapper |
| `stubs/probe_context.ps1` | Standalone context probe (must be in MDE Library) |
| `stubs/clm_probe.ps1` | CLM detection probe |
| `scripts/analyze_results.ps1` | Post-run gap analysis + regression detection |
| `scripts/update_docs.ps1` | Auto-update docs with test evidence |
| `tests/ultimate_stress.ps1` | **CANONICAL HARNESS** — 15 sections (0–14), ~139 tests |
| `tests/results/msrc_verify_v2_20260323_010753.json` | F45–F50 injection evidence |
| `tests/results/expansion_bypass_20260322_144936.json` | RE/DLL/sandbox evidence |
| `tests/results/mega_stress_v4_20260322_010311.json` | API surface evidence |

---

## Proven State — F45–F60 (MSRC submission ready)

| ID | Finding | CVSS | Evidence |
|----|---------|------|---------|
| F45 | Args Semicolon Injection → SYSTEM (zero upload) | **9.1 CRITICAL** | msrc_verify_v2 P1_01–P1_07: `nt authority\system`, `IEX_ZERO_UPLOAD=TRUE` |
| F46 | PSModulePath Auto-Load Persistence | **9.1 CRITICAL** | expansion_bypass J01: `AUTOLOAD_EXECUTED=TRUE`; PIDs 684→6952→6884 cross-session |
| F47 | DC Script Overwrite — Authenticode Unenforced | **8.8 HIGH** | expansion_bypass C02: `SIG_ENFORCED=NO`, `DC_OVERWRITE=SUCCESS` |
| F48 | CimCmdlets Module Shadow | **8.8 HIGH** | expansion_bypass B04: `CIM_SHADOW_EXECUTED=TRUE`, v99.0.0 loaded |
| F49 | Types.ps1xml Code Execution | **7.5 MEDIUM** | expansion_bypass V6: `TYPES_EXEC=TRUE`, `USER=nt authority\system` |
| F50 | CLM + Signing Capability Flags Unimplemented | **4.7 MEDIUM** | msrc_verify_v2 P2_01: `RunPSScriptShouldVerifySubject` + `ConstrainedLanguageMode` in registry, never enforced |
| F51 | HTTP 500 DoS — ScriptName Path Traversal + Null Byte | **4.9 MEDIUM** | ultimate_stress 2.12/2.13: `HTTP=500` both cases |
| F52 | 13/15 "Forbidden" Args Chars Pass Through | **2.7 LOW** | mega_stress_v4: `;`, `|`, `$()`, `` ` ``, `()`, `{}`, `"`, `'`, `#`, `&`, `$var`, `>`, `[]` all accepted |
| F53 | ExecutionPolicy=Bypass Hardcoded | **8.8 HIGH** | expansion_bypass G01: `PS_EXEC_POLICY=Bypass`; H09: `WRAPPER_BYPASS=FOUND` |
| F54 | Extension Bypass (.py/.txt Execute as PS) | **8.8 MEDIUM** | mega_stress_v4: `.py` + `.txt` → HTTP 201 → executes |
| F55 | Zero AMSI in RunPsScript.dll | **8.8 HIGH** | expansion_bypass A02: `AmsiScanBuffer: NOT FOUND` in DLL imports |
| F56 | FullLanguage Hardcoded in Wrapper | **7.2 MEDIUM** | expansion_bypass H09: `WRAPPER_STR=...FullLanguage...` literal in DLL |
| F57 | DataCollection Package Zero Integrity | **8.8 HIGH** | expansion_bypass C01: `DC_TOTAL=28`, `CATALOG=0`, `MANIFEST=0` |
| F58 | All PSModulePath Dirs Writable as SYSTEM | **8.8 HIGH** | expansion_bypass B01: all 3 paths `WRITE=True` |
| F59 | 16 DLL Hijack Candidates in ATP Directory | **8.8 HIGH** | expansion_bypass H08: `HIJACKABLE=version.dll`, `dbghelp.dll`, `winhttp.dll` + 13 more |
| F60 | Transcript Forgery — Evidence Tampering | **7.2 MEDIUM** | expansion_bypass E03: `FAKE_TRANSCRIPT=CREATED`, `TOTAL_AFTER_PLANT=2` |

### Expansion Targets — F61–F68 (Pending)

| ID | Finding | Status | Section |
|----|---------|--------|---------|
| F61 | Full wrapper template extraction | Pending | 14.01 |
| F62 | Delay-load DLL plant | Pending | 14.02 |
| F63 | WDAC bypass confirmation | Pending | 14.03 |
| F64 | SenseIR ETW manipulation | Pending | 14.04 |
| F65 | AuthenticodeHashCalcEnabled toggle | Pending | 14.05 |
| F66 | IFEO abuse | Pending | 14.06 |
| F67 | GetFile path traversal | Pending | 14.07 |
| F68 | API Comment injection | Pending | 14.08 |

---

## Key Technical Facts

- **Root cause (F45)**: `RunPsScript.dll` -> `CreateProcessA` + native string concat + no PS metachar escaping
- **DLL version**: 10.8821.27906.1000, SHA256=339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC, Size=1,390,000
- **Wrapper hardcodes**: `-ExecutionPolicy Bypass`, `FullLanguage` -- cannot be overridden externally
- **Zero AMSI**: `AmsiScanBuffer` absent from DLL import table, `AMSI_IMPORT=ABSENT`
- **WDAC bypass**: 8 WDAC policies active, FullLanguage still forced (F63 confirmed)
- **ETW GUIDs**: SENSE=`fae96d09-ade1-5223-0098-af7b67348531`, SenseIR=`b6d775ef-1436-4fe6-bad3-9e436319e218`
- **F52 upgrade**: ALL 15/15 forbidden chars pass through (including `&` -- was previously blocked)
- **Race window**: NOT viable — `ActiveRequestAlreadyExists` enforces sequential execution
- **Args limits**: 30KB reliable, 35KB timeout, 40KB+ rejected
- **Multi-command**: Up to 5 RunScript in one API call accepted
- **Command types**: Only `RunScript`, `PutFile`, `GetFile` accepted (case-sensitive — `runscript` → 400)
- **Preferred vehicle**: `executor_b64.ps1` — auto-uploaded by Section 0 of harness
- **Rate limit**: 10 LR commands/min, 50 library uploads/hour

---

## Lab Environment

| Machine | OS | Build | PPL | Role |
|---------|----|----|------|------|
| blackhat | Win11 25H2 | 26200 | 0x41 | Primary — all findings confirmed |
| ws2 | Win10 | 19045 | 0x00 | Cross-validation (P5 timeout — pending) |
| ws4 | Win11 | 22621 | 0x41 | Cross-validation target |
| fs1 | Server 2022 | 20348 | 0x00 | Server validation target |

---

## Autonomous Loop

```
1. Run tests/ultimate_stress.ps1 (Section 0 auto-uploads stubs to Library)
2. Run scripts/analyze_results.ps1 → gap analysis + regression check
3. Run scripts/update_docs.ps1 → auto-update evidence in docs
4. Identify FAIL/TIMEOUT patterns → new test candidates
5. Expand ultimate_stress.ps1 with new tests
6. Commit → repeat
```

**Pre-run requirement**: Section 0 handles Library upload automatically. No manual portal step needed.

---

## API Convention

- Auth: OAuth2 client credentials → MDE API (`https://api.securitycenter.microsoft.com/api`)
- Execution: `POST /machines/{id}/runliveresponse` → poll `GET /machineactions/{id}` → `GetLiveResponseResultDownloadLink(index=0)`
- Results: JSON with `script_output` + `exit_code` fields
- Credentials: See `tests/ultimate_stress.ps1` config section (TenantId/ClientId/ClientSecret)
