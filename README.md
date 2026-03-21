# LaraC2-InteractiveShell

**MDE Live Response — Direct Command Execution & Delivery Method Research**

Consolidated research, stress tests, and findings from 18+ iterations of testing direct command execution via Microsoft Defender for Endpoint (MDE) Live Response API. Focus: delivery mechanisms, execution bypasses, API input validation, and interactive shell capability — not post-exploitation.

---

## Summary

- **66 confirmed techniques** across 13+ iterations
- **15 execution methods** proven on 6 machines (Win10, Win11, Server 2022)
- **58+ delivery tests** in the final consolidated suite (iter15e: 49/58 pass, 84%)
- **44 bounty-grade findings** documented
- **3 pre-uploaded executor stubs** enable arbitrary command execution without re-uploading scripts

---

## Project Structure

```
LaraC2-InteractiveShell/
├── stubs/                      # Pre-uploaded executor stubs & payloads (27 files)
│   ├── st3_b64exec.ps1         # Universal B64 executor (5 lines, THE key enabler)
│   ├── st3_argsforbidden.ps1   # Raw code executor + forbidden char tester
│   ├── st3_cmdwrap.ps1         # cmd.exe /c wrapper (Jon Glass style)
│   ├── st3_bare.ps1            # Context probe (no args)
│   ├── st3_transcript.ps1      # Side-channel probe
│   ├── st3_internal.ps1        # SenseIR enumeration
│   ├── st3_deep.ps1            # P/Invoke capability test
│   ├── st3_chain_*.ps1         # AMSI/backup/forbidden chains
│   └── iter*_*.ps1             # Iteration-specific payloads
├── tests/
│   ├── harnesses/              # Stress test harnesses (60 files, iter1-18)
│   │   ├── stress_test_execution_methods.ps1  # Original 12-method comparison
│   │   ├── stress_test_round3.ps1             # 6-category, 25-test suite
│   │   ├── iter10_mega_stress.ps1             # 33+ API validation tests
│   │   ├── iter15e_exec_bypasses.ps1          # DEFINITIVE: 58 tests, all methods
│   │   └── ...                                # Progressive iterations
│   └── results/                # Raw output & results (30 files)
│       ├── iter15e_results.txt                # 49/58 pass final results
│       ├── iter9_ws2_output.txt               # Win10 full pipeline
│       └── ...
├── docs/                       # Summary documents
│   ├── SUMMARY_MATRIX.md       # Master: 66 techniques, MITRE mapping, 44 findings
│   ├── BOUNTY_REPORT.md        # Formatted bounty submission
│   └── CONSOLIDATED_RESULTS.md # Cross-iteration comparison
├── research/
│   └── plans/                  # Research session plans (6 files)
│       ├── cozy-launching-dragonfly.md        # Direct cmd execution, Jon Glass
│       ├── peaceful-knitting-meteor.md        # 70/70 CnC stress tests
│       ├── eventual-whistling-muffin.md       # LaraBond RE, hash bypass
│       ├── clever-humming-sphinx.md           # Bond protocol RE
│       ├── gleaming-jumping-wilkes.md         # Production readiness
│       └── magical-growing-turtle.md          # Transcript bypass (MSRC 103330)
├── TECHNIQUES.md               # Delivery methods & execution matrix
└── REFERENCES.md               # External research sources
```

---

## Core Concept: Interactive Shell via LR API

```
┌─────────────────────────────────────────────┐
│  1. ONE-TIME SETUP                          │
│     Upload st3_b64exec.ps1 to Library API   │
│     (5-line universal executor)             │
└──────────────────┬──────────────────────────┘
                   │
┌──────────────────▼──────────────────────────┐
│  2. FOR EACH COMMAND                        │
│     Base64-encode PowerShell command        │
│     POST /api/machines/{id}/runliveresponse │
│     {                                       │
│       Commands: [{                          │
│         type: "RunScript",                  │
│         params: [                           │
│           {key:"ScriptName",                │
│            value:"st3_b64exec.ps1"},        │
│           {key:"Args",                      │
│            value:"<base64-encoded-cmd>"}    │
│         ]                                   │
│       }],                                   │
│       Comment: "interactive"                │
│     }                                       │
└──────────────────┬──────────────────────────┘
                   │
┌──────────────────▼──────────────────────────┐
│  3. POLL FOR RESULT                         │
│     GET /api/machineActions/{id}            │
│     → status: Succeeded                     │
│     GET GetLiveResponseResultDownloadLink   │
│     → { script_output: "...", exit_code: 0 }│
└─────────────────────────────────────────────┘
```

**Rate limit**: 10 commands/minute = 1 interactive command every ~6 seconds.

---

## Key Findings

### Pre-Uploaded Executor Stubs (Upload Once, Execute Anything)

| Stub | Mechanism | Purpose |
|------|-----------|---------|
| `st3_b64exec.ps1` | B64→Unicode→ScriptBlock::Create | Universal executor, avoids static AMSI |
| `st3_argsforbidden.ps1` | Raw PS code→ScriptBlock::Create | Direct execution, tests char filtering |
| `st3_cmdwrap.ps1` | `cmd.exe /c $args[0]` | Native Windows commands |

### 15 Confirmed Execution Methods

| # | Method | Type | Result |
|---|--------|------|--------|
| M1 | Direct PowerShell | Direct | OK all machines |
| M2 | ScriptBlock::Create | Direct | OK |
| M3 | Invoke-Expression (IEX) | Direct | OK |
| M4 | cmd.exe /c | Indirect | OK |
| M5 | Nested powershell.exe | Indirect | OK |
| M6 | .NET Process::Start | Indirect | OK |
| M7 | WMI Win32_Process.Create | Indirect | OK |
| M8 | Start-Process | Indirect | OK |
| M9 | powershell -EncodedCommand | Indirect | OK |
| M10 | Reflection Assembly (in-memory) | Direct | OK |
| M11 | File write + dot-source | Direct | OK |
| M12 | Dot-source inline ScriptBlock | Direct | OK |
| M13 | WScript.Shell COM | Indirect | OK |
| M14 | Scheduled Task (create+run) | Indirect | OK |
| M15 | Service creation (sc.exe) | Indirect | OK |

### API Input Validation Findings

| Test | Result | Impact |
|------|--------|--------|
| `.py` upload + RunScript | **Executes as PS1** | Extension bypass |
| `.txt` upload + RunScript | **Executes as PS1** | Extension bypass |
| Path traversal in ScriptName | **HTTP 500** (server crash) | Backend error |
| Null byte in ScriptName | **HTTP 500** (server crash) | Backend error |
| 13/15 "forbidden" chars in Args | **Pass through** | API docs incorrect |
| Args size up to 30KB | **SUCCESS** | Large payload delivery |
| 5x RunScript in one API call | **ACCEPTED** | Batch execution |
| Random tenant script execution | **SUCCESS** | Library hijacking |
| Library overwrite + deletion | **0 AH trace** | Anti-forensics |

### Delivery Method Comparison

| Method | Upload Required | Args Used | Reusable | Max Payload |
|--------|----------------|-----------|----------|-------------|
| Bare script (per-command upload) | Per command | No | No | Unlimited |
| B64 executor + Args | Once | B64 encoded | Yes | ~30KB |
| Args executor + raw code | Once | Raw PS | Yes | ~30KB |
| cmd.exe wrapper + Args | Once | Command string | Yes | ~30KB |
| PutFile + RunScript chain | Per command (library) | Optional | No | Unlimited |
| Multi-command batch | Once (library) | Per-command | Yes | 5 cmds/call |

---

## Iteration History

| Iteration | Focus | Tests | Key Discovery |
|-----------|-------|-------|---------------|
| stress_test_execution_methods | 12 delivery methods compared | 12 | Baseline: all methods work |
| stress_test_round3 | Scriptless + forbidden chars + wrappers | 25 | API rejects scriptless; chars pass |
| iter10 | API input validation mega-fuzz | 33+ | HTTP 500 on path traversal/null byte |
| iter11 | 5-machine parallel execution | 20+ | Win10 PPL=0x00, Win11 PPL=0x41 |
| iter12-13 | Process injection delivery | 30+ | CRT injection via B64 executor |
| iter14 | Extended delivery chains | 20+ | Multi-command batch execution |
| iter15 | ALL methods × ALL delivery × ALL params | 58 | .py/.txt extension bypass, 15/15 methods |
| iter15e | **Definitive consolidated** | 58 | 49/58 pass (84%), random script hijack |
| iter16-18 | DLL sideloading, cross-session, reboot | 40+ | Persistence beyond LR session |

---

## Lab Environment

| Machine | OS | PPL | Used In |
|---------|----|----|---------|
| ws1 | Win10 19045 | 0x00 | iter7-9 |
| ws2 | Win10 19045 | 0x00 | iter8-18 (primary) |
| ws3 | Win10 19045 | 0x00 | iter9 |
| ws4 | Win11 22621 | 0x41 | iter1-18 |
| fs1 | Server 2022 20348 | 0x00 | iter8-18 |
| blackhat | Win11 26200 | 0x41 | iter5-7 |

---

## Execution Context (All Machines)

- **User**: NT AUTHORITY\SYSTEM
- **Parent**: SenseIR.exe → MsSense.exe → services.exe
- **Language Mode**: FullLanguage
- **Privileges**: 28+ including SeDebugPrivilege
- **Add-Type**: Works (in-memory C# compilation)
- **P/Invoke**: Works (kernel32, ntdll, etc.)

---

## Disclaimer

This research was conducted in an authorized security research lab environment for defensive security assessment and vulnerability research purposes. All findings have been documented for responsible disclosure.
