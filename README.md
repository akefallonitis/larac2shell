# LaraC2-InteractiveShell

**MDE Live Response — Direct Command Execution & Sandbox Bypass Research**

Authorized security research testing Microsoft Defender for Endpoint (MDE) Live Response API.
Focus: direct command execution, all wrapper/scriptless methods, sandbox bypass, DLL reverse engineering, API surface validation.

> **Authorized research. All findings responsibly disclosed to Microsoft MSRC.**
> Researcher: Alex Kefallonitis — [LinkedIn](https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/)

---

## 24 Confirmed Bug Bounty Findings (F45–F68)

| ID | Title | CVSS | Category |
|----|-------|------|---------|
| **F45** | Args Semicolon Injection → SYSTEM (zero upload) | **9.1 CRITICAL** | Direct Execution |
| **F46** | PSModulePath Auto-Load — Cross-Session Persistence | **9.1 CRITICAL** | Sandbox Filesystem |
| **F47** | DC Script Overwrite — Authenticode Unenforced | **8.8 HIGH** | Authenticode Bypass |
| **F48** | CimCmdlets Module Shadow — Import Hijack | **8.8 HIGH** | Module Load Bypass |
| **F53** | ExecutionPolicy=Bypass Hardcoded (all scripts) | **8.8 HIGH** | Sandbox Bypass |
| **F54** | Extension Bypass (.py/.txt execute as PowerShell) | **8.8 HIGH** | API Validation |
| **F55** | Zero AMSI — AmsiScanBuffer absent from RunPsScript.dll | **8.8 HIGH** | AMSI Bypass |
| **F57** | DataCollection Package Zero Integrity | **8.8 HIGH** | Integrity Bypass |
| **F58** | All PSModulePath Dirs Writable as SYSTEM | **8.8 HIGH** | Sandbox Filesystem |
| **F59** | 16 DLL Hijack Candidates in ATP Directory | **8.8 HIGH** | DLL RE |
| **F49** | Types.ps1xml Code Execution | **7.5 MEDIUM** | Type System Bypass |
| **F56** | FullLanguage Hardcoded in Wrapper — CLM Bypassed | **7.2 MEDIUM** | CLM Bypass |
| **F60** | Transcript Forgery — Evidence Tampering | **7.2 MEDIUM** | Forensic Integrity |
| **F51** | HTTP 500 DoS — ScriptName Path Traversal + Null Byte | **4.9 MEDIUM** | API DoS |
| **F50** | CLM + Signing Capability Flags Unimplemented | **4.7 MEDIUM** | Registry Hygiene |
| **F52** | 13/15 "Forbidden" Args Chars Pass Through (docs wrong) | **2.7 LOW** | API Validation |
| **F61** | Full Wrapper Template Extraction | **7.2 MEDIUM** | DLL RE |
| **F62** | Delay-Load DLL Planting in Writable CWD | **8.8 HIGH** | DLL RE |
| **F63** | WDAC Bypass — FullLanguage Despite 3 Active Policies | **8.8 HIGH** | Sandbox Bypass |
| **F64** | SenseIR ETW Manipulation as SYSTEM | **7.5 MEDIUM** | Forensic Integrity |
| **F65** | AuthenticodeHashCalcEnabled Registry Toggle | **7.2 MEDIUM** | Authenticode Bypass |
| **F66** | Image File Execution Options (IFEO) Abuse | **8.8 HIGH** | Persistence |
| **F67** | GetFile Path Traversal from CWD | **7.5 MEDIUM** | API Validation |
| **F68** | API Comment Field Injection | **4.3 MEDIUM** | API Validation |

---

## Root Cause

`RunPsScript.dll` builds the PowerShell execution wrapper via `CreateProcessA` + native string concatenation:

```
powershell.exe -NonInteractive -NoProfile -WindowStyle Hidden
  -ExecutionPolicy Bypass
  -Command "& { [SessionState].LanguageMode = 'FullLanguage'; & 'Script.ps1' <ARGS_HERE>}"
```

- `<ARGS_HERE>` is the API `Args` parameter — concatenated directly, zero escaping
- `-ExecutionPolicy Bypass` hardcoded — no Authenticode enforcement possible
- `FullLanguage` hardcoded — CLM cannot be enforced regardless of system policy
- `AmsiScanBuffer` not imported — zero AMSI scanning on any script or payload

A single semicolon in `Args` breaks out of the argument context and executes arbitrary SYSTEM commands with no script upload.

---

## Project Structure

```
LaraC2-InteractiveShell/
├── LICENSE                             MIT + authorized-use restriction
├── DISCLAIMER.md                       Researcher credit + disclosure status
├── README.md                           This file
├── CLAUDE.md                           Session continuity + proven state
├── TECHNIQUES.md                       All 15 wrapper methods + bypass matrix
│
├── stubs/
│   ├── executor_b64.ps1               PRIMARY VEHICLE: B64→ScriptBlock
│   ├── executor_raw.ps1               Raw PS→ScriptBlock
│   ├── executor_cmd.ps1               cmd.exe /c wrapper
│   ├── probe_context.ps1              Standalone context probe
│   └── clm_probe.ps1                  CLM detection probe
│
├── scripts/
│   ├── analyze_results.ps1            Parse result JSONs → per-finding evidence
│   └── update_docs.ps1               Auto-update docs/ from latest results
│
├── tests/
│   ├── ultimate_stress.ps1            CANONICAL HARNESS — 15 sections, ~139 tests
│   └── results/
│       ├── msrc_verify_v2_20260323_010753.json    F45–F50 injection evidence
│       ├── expansion_bypass_20260322_144936.json  RE/DLL/sandbox evidence
│       └── mega_stress_v4_20260322_010311.json    API surface evidence
│
└── docs/
    ├── DIRECT_EXEC_REPORT.md          MSRC PRIMARY — F45–F68 with full evidence
    ├── BOUNTY_REPORT.md               Comprehensive — all findings F1–F68
    └── SUMMARY_MATRIX.md              Finding matrix + MITRE ATT&CK mapping
```

---

## Execution Context (All Machines)

| Property | Value |
|----------|-------|
| User | `NT AUTHORITY\SYSTEM` |
| Parent chain | `powershell.exe` → `SenseIR.exe` → `MsSense.exe` → `services.exe` |
| Language Mode | `FullLanguage` (hardcoded) |
| Execution Policy | `Bypass` (hardcoded) |
| AMSI | Absent (not imported in RunPsScript.dll) |
| Privileges | 28+ including `SeDebugPrivilege` |
| Add-Type / P/Invoke | Works (in-memory C# compilation) |

---

## 23 Execution Methods (All Confirmed)

### Stub-Based (upload once)

| # | Method | Type |
|---|--------|------|
| 1 | Args semicolon injection (F45) — **zero upload** | Zero-upload |
| 2 | executor_b64.ps1 + B64 payload | Stub-based |
| 3 | executor_raw.ps1 + raw code | Stub-based |
| 4 | executor_cmd.ps1 + cmd command | Stub-based |
| 5 | probe_context.ps1 standalone | Stub-based |

### Direct / In-Process (no upload)

| # | Method | Type |
|---|--------|------|
| 6 | ScriptBlock::Create + Invoke | Direct in-memory |
| 7 | Invoke-Expression (IEX) | Direct |
| 8 | Reflection Assembly load | Direct in-memory |
| 9 | Write to disk + dot-source | Direct |
| 10 | Add-Type C# compilation + invoke | Direct in-memory |
| 11 | [scriptblock]::Create from B64 string | Direct in-memory |
| 12 | New-Module -ScriptBlock | Direct in-memory |
| 13 | PowerShell API (System.Management.Automation) | Direct in-memory |

### Indirect / Process Spawn (no upload)

| # | Method | Type |
|---|--------|------|
| 14 | Nested powershell.exe -EncodedCommand | Indirect |
| 15 | [System.Diagnostics.Process]::Start | Indirect |
| 16 | WMI Win32_Process.Create | Indirect |
| 17 | Scheduled task create+run | Indirect |
| 18 | Service sc.exe create+start | Indirect |
| 19 | COM WScript.Shell | Indirect |
| 20 | cmd.exe /c via Process.Start | Indirect |
| 21 | mshta.exe vbscript execute | Indirect |
| 22 | WMIC process call create | Indirect |
| 23 | Start-Job background execution | Indirect |

---

## API Surface Summary

| Test | Result |
|------|--------|
| `RunScript` (correct case) | HTTP 201 — only accepted execution type |
| All other types (RunCommand, Shell, Execute, etc.) | HTTP 400 |
| `runscript` / `RUNSCRIPT` | HTTP 400 — case-sensitive |
| ScriptName path traversal | **HTTP 500** (server crash — F51) |
| ScriptName null byte | **HTTP 500** (server crash — F51) |
| 13/15 "forbidden" chars in Args | Pass through (API docs incorrect — F52) |
| .py / .txt extensions | Accepted + execute as PowerShell (F54) |
| Args up to 30KB | Reliable |
| 5x RunScript in one API call | Accepted |

---

## Lab Environment

| Machine | OS | Build | PPL |
|---------|----|----|------|
| blackhat | Win11 25H2 | 26200 | 0x41 |
| ws2 | Win10 | 19045 | 0x00 |
| ws4 | Win11 | 22621 | 0x41 |
| fs1 | Server 2022 | 20348 | 0x00 |

---

## Test Harness — 15 Sections, ~139 Tests

`tests/ultimate_stress.ps1` is the canonical harness. Section 0 autonomously uploads stubs to the MDE Library (no manual portal step required).

| Section | Focus | Tests |
|---------|-------|-------|
| 0 | Preflight — auto-upload stubs to MDE Library | -- |
| 1 | Execution context baseline | 3 |
| 2 | API surface — command type fuzzing | 15 |
| 3 | Args parameter fuzzing | 15 |
| 4 | Semicolon injection zero-upload chain (F45) | 10 |
| 5 | Sandbox bypass confirmation | 10 |
| 6 | DLL RE internals | 12 |
| 7 | Advanced Hunting gap (graceful skip if no AH token) | 4 |
| 8 | Cross-machine validation (graceful skip if offline) | 4 |
| 9 | Execution environment integrity | 12 |
| 10 | Transcript RE & abuse | 5 |
| 11 | Execution methods — direct/in-process | 12 |
| 12 | Execution methods — indirect/process spawn | 11 |
| 13 | Multi-command & chain tests | 8 |
| 14 | Expansion targets F61–F68 | 8 |

---

## Autonomous Loop

```
1. Section 0 auto-uploads executor_b64.ps1 + probe_context.ps1 to MDE Library
2. Run tests/ultimate_stress.ps1 → tests/results/ultimate_stress_YYYYMMDD_HHMMSS.json
3. scripts/analyze_results.ps1 — parse JSON, extract per-finding evidence
4. scripts/update_docs.ps1 — auto-update docs/ with confirmed output values
5. Identify FAIL_NO_MATCH / TIMEOUT / UNEXPECTED → new test candidates
6. Expand ultimate_stress.ps1 → commit → repeat
```

---

## Disclaimer

Authorized security research in an isolated lab environment. All findings responsibly disclosed to Microsoft MSRC. See `DISCLAIMER.md` for full terms.
