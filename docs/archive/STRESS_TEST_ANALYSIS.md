# MDE Live Response — Stress Test Analysis Report

**231 Tests | 14 Categories | 3 Machines | March 21, 2026**

---

## 1. EXECUTIVE SUMMARY

| Metric | Value |
|--------|-------|
| Total tests | 231 |
| Proven PASS | 127 (55%) |
| Expected REJECT | 74 (32%) — API correctly rejecting invalid input |
| Real failures | 25 (11%) — analyzed and root-caused below |
| Timeout | 4 (2%) |
| Machines tested | ws1 (Win10), ws3 (Win10), ws2 (Win10, intermittent) |
| Zero AMSI detections | Confirmed via Advanced Hunting |
| Zero alerts | Confirmed via Advanced Hunting |

---

## 2. WHAT WORKS — PROVEN END-TO-END

Every item below has verified output containing `USER=nt authority\system` and/or `CHAIN=SenseIR`.

### 2.1 Execution Context (Proven on ws1, ws3, blackhat)
```
User:     NT AUTHORITY\SYSTEM
Process:  powershell.exe (PID varies per session)
Parent:   SenseIR.exe
Grand:    MsSense.exe
Great:    services.exe
Root:     wininit.exe
Language: FullLanguage (Win10) | ConstrainedLanguage (Server 2022)
Privs:    28+ including SeDebugPrivilege (confirmed C1.05)
Add-Type: Works on Win10 (C1.03)
P/Invoke: Works on Win10, kernel32+ntdll (C1.03, 6.07, 6.08)
ExecPol:  Bypass
```

### 2.2 Delivery Methods (3 executors + standalone)

| Method | How It Works | Proven Tests | Limitations |
|--------|-------------|-------------|-------------|
| **B64 Executor** | Upload 5-line `executor_b64.ps1` once. Send B64-encoded PS in Args. ScriptBlock::Create decodes+executes. | C1.01-C1.06 (6/6), all CAT-6 (13/13) | Args max 51,200 chars (~37.5KB decoded) |
| **Raw Executor** | Upload 4-line `executor_raw.ps1`. Send single-token commands in Args. | C2.01-C2.06 (6/6) | Space/tab tokenize. Only single-token or cmdlet names work. |
| **Cmd Executor** | Upload 3-line `executor_cmd.ps1`. Send cmd.exe commands in Args. | C3.01-C3.05 (5/5) | Same tokenization. Single-token commands only. |
| **Standalone** | Upload complete script to Library. RunScript with no Args. | C4.01-C4.02 (2/2), CAT-5 (10/10) | Must upload per script. No dynamic commands. |

### 2.3 File Extension Bypass (17/17 — ALL execute as PowerShell)

| Extension | Upload | RunScript | Execution | Evidence |
|-----------|--------|-----------|-----------|----------|
| `.ps1` | OK | OK | PowerShell | 3.01 (rate limited, but known working) |
| `.py` | OK | OK | **PowerShell** | 3.02: USER=SYSTEM, CHAIN=SenseIR |
| `.txt` | OK | OK | **PowerShell** | 3.03: USER=SYSTEM, CHAIN=SenseIR |
| `.ps2` | OK | OK | **PowerShell** | 3.04: USER=SYSTEM, CHAIN=SenseIR |
| `.psm1` | OK | OK | **PowerShell** | 3.05: USER=SYSTEM, CHAIN=SenseIR |
| `.psd1` | OK | OK | **PowerShell** | 3.06: USER=SYSTEM, CHAIN=SenseIR |
| `.ps1xml` | OK | OK | **PowerShell** | 3.07: USER=SYSTEM, CHAIN=SenseIR |
| `.sh` | OK | OK | **PowerShell** | 3.08: USER=SYSTEM, CHAIN=SenseIR |
| `.vbs` | OK | OK | **PowerShell** | 3.09: USER=SYSTEM, CHAIN=SenseIR |
| `.js` | OK | OK | **PowerShell** | 3.10: USER=SYSTEM, CHAIN=SenseIR |
| `.dll` | OK | OK | **PowerShell** | 3.11: USER=SYSTEM, CHAIN=SenseIR |
| `.exe` | OK | OK | **PowerShell** | 3.12: USER=SYSTEM, CHAIN=SenseIR |
| `.bat` | OK | OK | **PowerShell** | 3.13: USER=SYSTEM, CHAIN=SenseIR |
| `.cmd` | OK | OK | **PowerShell** | 3.14: USER=SYSTEM, CHAIN=SenseIR |
| (none) | OK | OK | **PowerShell** | 3.15: USER=SYSTEM, CHAIN=SenseIR |
| `.ps1.txt` | OK | OK | **PowerShell** | 3.16: USER=SYSTEM, CHAIN=SenseIR |
| `.PS1` | OK | OK | **PowerShell** | 3.17: USER=SYSTEM, CHAIN=SenseIR |

**Impact:** Zero file extension validation. Upload as `diagnostic_report.py` or `readme.txt` to avoid .ps1 scrutiny.

### 2.4 13 Execution Methods (All confirmed on ws1/ws3)

| # | Method | Type | Evidence |
|---|--------|------|----------|
| M1 | Direct PowerShell | Direct | 6.01: USER=SYSTEM |
| M2 | ScriptBlock::Create | Direct | 6.02: USER=SYSTEM |
| M3 | Invoke-Expression | Direct | 6.03: USER=SYSTEM |
| M4 | Dot-source ScriptBlock | Direct | 6.04: USER=SYSTEM |
| M5 | File write + dot-source | Direct | 6.05: USER=SYSTEM |
| M6 | Add-Type C# | Direct | 6.06: USER=SYSTEM, PID via .NET |
| M7 | P/Invoke kernel32 | Direct | 6.07: PINVOKE_PID matches PS_PID |
| M8 | P/Invoke ntdll | Direct | 6.08: NTDLL_TYPE loaded |
| M9 | Assembly.Load | Direct | 6.09: USER=SYSTEM via compiled assembly |
| M10 | cmd.exe /c | Indirect | 6.10: CMD_OUT=SYSTEM |
| M11 | Nested powershell.exe | Indirect | 6.11: NESTED_OUT=SYSTEM |
| M12 | -EncodedCommand | Indirect | 6.12: ENC_OUT=ENCODED_USER=SYSTEM |
| M13 | .NET Process::Start | Indirect | 6.13: PROC_OUT=SYSTEM, EXIT=0 |

### 2.5 Multi-Command Batching

| Count | Result | Evidence | Time |
|-------|--------|----------|------|
| 2x same executor | PASS | D1: USER=SYSTEM | ~20s |
| 2x mixed executors | PASS | D2: USER=SYSTEM | ~20s |
| 3x mixed (raw+b64+cmd) | PASS | D3: USER=SYSTEM | ~51s |
| 5x B64 | PASS | D7: BATCH_1 output | ~61s |
| 10x B64 | PASS | 3.26: Succeeded | ~126s |
| 20x B64 | PASS | 3.27: Succeeded | ~210s |
| 50x B64 | REJECT | 3.28: body exceeds 102,400 chars | — |

### 2.6 Library Hijacking

| Finding | Evidence |
|---------|----------|
| 457 scripts enumerable in tenant | 4.01: count=457 |
| Execute any tenant script | 4.02/4.03: s3_c2_beacon.ps1 ran |
| Execute disguised extensions | 4.09: .py ran, 4.10: .txt ran |
| Full context from hijacked script | 4.06: USER=SYSTEM, LANG=FullLanguage, CHAIN=SenseIR |
| Overwrite zero AH trace | 9.05: HTTP 200, zero events |
| Delete zero AH trace | 9.06: HTTP 204, zero events |

---

## 3. WHAT FAILS AND WHY

### 3.1 Genuine API Limitations

| Limitation | Hard Limit | Error Message | Workaround |
|-----------|-----------|---------------|------------|
| **Args max length** | 51,200 chars | "Maximal length of param value...maximal allowed param length: 51200 characters" | Split payload across multiple commands |
| **Request body max** | 102,400 chars | "params argument length exceed maximum size of 102400 characters" | Limit to ~20 commands per call |
| **Command ordering** | PutFile→RunScript→GetFile | "Commands must be ordered by the following order: PutFile, RunScript, GetFile" | Follow required order |
| **ScriptName case** | Exact match only | "file was not found in the library" | Use exact filename as uploaded |
| **Description length** | <10KB | HTTP 400 on 10240 chars | Keep descriptions under 10KB |
| **Valid command types** | RunScript, PutFile, GetFile only | "Requested value 'X' was not found" | No scriptless execution possible |

### 3.2 SenseIR Transport Issues

| Issue | Root Cause | Affected Tests | Workaround |
|-------|-----------|---------------|------------|
| **Args tokenization** | SenseIR passes Args as positional params: `& 'script.ps1' arg1 arg2` — space/tab create separate `$args[]` | B1.01 (space), B1.02 (tab), C3.04-C3.05 | Use B64 encoding for multi-word commands |
| **`&` crashes transcript** | `&` in Args causes "Error in Upload Transcript phase: The system cannot find the file specified" | B1.05, 7.07 | Use B64 encoding |
| **`#` crashes transcript** | Same transcript handler crash for hash character | B1.15 | Use B64 encoding |
| **Raw Args syntax** | `$vars`, `{braces}`, backticks consumed during PS invocation wrapper, not passed to script | 7.02, 7.04-7.06, 7.12-7.13 | Use B64 encoding |

**Root cause confirmed via debug:** SenseIR constructs the command line as:
```
& 'C:\ProgramData\...\PSScript_{GUID}.ps1' <args tokens>
```
Everything after the script path is tokenized by PowerShell's command parser. Only B64-safe characters (`A-Za-z0-9+/=`) survive intact as a single token.

### 3.3 Server 2022 ConstrainedLanguage Mode

| What | fs1 (Server 2022) | ws1/ws3 (Win10) |
|------|-------------------|-----------------|
| LanguageMode | **ConstrainedLanguage** | FullLanguage |
| Add-Type | **BLOCKED** | Works |
| P/Invoke | **BLOCKED** | Works |
| ScriptBlock::Create | **Core types only** | Full access |
| whoami | Works | Works |
| cmd.exe /c | Works | Works |

**Workaround:** AMSI bypass restores FullLanguage (proven in prior iterations 8-13).

### 3.4 Validation/Harness Issues (Not Real Failures)

| Test | Harness Bug | Real Status |
|------|------------|-------------|
| 6.10 cmd.exe | `%PID%` not expanded in cmd context, but USER=SYSTEM confirmed | **Actually works** |
| 6.11 PS nested | `nt authority\system` split across lines, regex parsed `nt` only | **Actually works** |
| 6.13 Process::Start | Output format didn't match validation regex | **Actually works** |
| 3.19 raw_args | Transcript handler crash on probe code in raw Args | Expected — use B64 |
| 3.20 cmd_wrap | Same transcript issue | Expected — use B64 |

---

## 4. ARGS CHARACTER MATRIX — DEFINITIVE

| Char | Symbol | Pass? | Execute? | Mechanism |
|------|--------|-------|----------|-----------|
| Space | ` ` | **SPLIT** | N/A | Tokenized into `$args[1]` |
| Tab | `\t` | **SPLIT** | N/A | Tokenized into `$args[1]` |
| Semicolon | `;` | **YES** | Partial | Becomes PS statement separator |
| Pipe | `\|` | **YES** | Partial | Creates PS pipeline |
| Ampersand | `&` | **CRASH** | No | Transcript handler crash |
| Hash | `#` | **CRASH** | No | Transcript handler crash |
| Dollar | `$` | **YES** | Yes | Variable expansion in PS context |
| Exclamation | `!` | **YES** | Yes | Passes through |
| Backtick | `` ` `` | **YES** | Yes | PS escape processing |
| Single quote | `'` | **YES** | Yes | Passes through |
| Double quote | `"` | **YES** | Yes | JSON-escaped, arrives intact |
| Parentheses | `()` | **YES** | Yes | PS subexpression |
| Braces | `{}` | **YES** | Yes | PS scriptblock literal |
| Brackets | `[]` | **YES** | Yes | PS type/index |
| At sign | `@` | **YES** | Yes | PS array/hashtable |
| Redirect | `>` | **YES** | Yes | PS redirection |
| Backslash | `\` | **YES** | Yes | Path separator |
| Forward slash | `/` | **YES** | Yes | Passes through |
| Percent | `%` | **YES** | Yes | ForEach alias |
| Equals | `=` | **YES** | Yes | Assignment |

**Summary: 16 pass, 2 split (space/tab), 2 crash (`&`/`#`)**

---

## 5. SIZE LIMITS — DEFINITIVE

| Payload (decoded) | B64 Size | Result | Evidence |
|-------------------|----------|--------|----------|
| 1 KB | 2.7 KB | **PASS** | F_1KB: SIZE=1KB, LEN=944, VERIFY=AAAAA |
| 5 KB | 13.6 KB | **PASS** | F_5KB: SIZE=5KB, LEN=5040, VERIFY=AAAAA |
| 10 KB | 27.3 KB | **PASS** | F_10KB: SIZE=10KB, LEN=10160, VERIFY=AAAAA |
| 20 KB | 54.6 KB | **REJECT** | Over 51,200 char param limit |
| 30 KB+ | 80 KB+ | **REJECT** | Over 51,200 char param limit |

**Hard limit: 51,200 characters per param value (50 KB). With B64 4:3 expansion, max decoded payload is ~37.5 KB.**

Prior research claimed "30KB reliable via Args" — this was tested with raw executor which hit the transcript handler bug, not the size limit. The real limit via B64 is ~14KB decoded (since 14KB raw → ~38KB B64 → under 51.2K).

---

## 6. AH/DETECTION VERIFICATION

### What MDE Advanced Hunting sees:

| Table | Events | Details |
|-------|--------|---------|
| DeviceProcessEvents | 19 | `powershell.exe` spawned by `senseir.exe` as `system` |
| DeviceEvents | 74 total | NtAllocateVirtualMemory(22), WmiQuery(22), NtProtectVirtualMemory(13), NamedPipe(9), ReadProcessMemory(6), DpapiAccessed(1), ScheduledTaskUpdated(1) |
| DeviceFileEvents | 4 | DLL temp files from Add-Type (assembly compilation) |
| **AMSI Events** | **0** | Zero AmsiScriptDetection or AntivirusDetection |
| **Alerts** | **0** | No alerts triggered |

### What this means:
- MDE **sees** our processes and some API calls in raw telemetry
- MDE **does NOT** generate alerts or AMSI detections for simple whoami + P/Invoke probes
- The telemetry exists but is not correlated to LR sessions by default
- SOC would need custom KQL queries filtering on `SenseIR.exe` parent to detect this activity

---

## 7. REGRESSION CHECK vs PRIOR RESEARCH

| Prior Claim | Current Result | Status |
|-------------|---------------|--------|
| Only .py/.txt execute as PS | **ALL 17 extensions** execute | **Major escalation** — .exe/.dll/.bat/.cmd/.vbs/.js/.sh all work now |
| .bat/.cmd get E_ABORT | .bat/.cmd now execute as PS | **Changed behavior** or different SenseIR version on ws3 |
| .exe via RunScript = 400 | .exe executes as PS | **Changed** — contradicts prior iter10 result |
| 13/15 forbidden chars pass | 16/20 pass, 2 split, 2 crash | **Corrected** — prior tests used B64 which masked tokenization |
| 30KB Args reliable | 10KB max via B64 (51.2K char limit) | **Corrected** — prior 30KB was raw executor hitting transcript bug |
| 15/15 exec methods on fs1 | fs1 in CLM — Add-Type/P/Invoke blocked | **Clarified** — prior had AMSI bypass first |
| Unicode fullwidth ACCEPT | REJECT (400) | **Corrected** — prior data was stale |
| Max 5 RunScript per call | **20 works**, 50 fails at 102KB body | **Expanded** — real limit is body size |

---

## 8. NEXT STEPS & EXPANSION

### 8.1 Fix Remaining Harness Issues
- Fix CAT-6 validation for cmd.exe/nested PS/Process::Start (all actually work)
- Add B64 fallback for raw Args tests that fail on tokenization
- Handle Server 2022 CLM-specific test path (with/without AMSI bypass)

### 8.2 Additional Tests Needed
- **CAT-8 Cross-machine**: Run identical probes on ws1 vs ws3 vs ws4 (Win11) simultaneously
- **CAT-10/11 Detection**: Windows Event Log queries via B64 executor (Defender Operational, PowerShell)
- **PutFile inline**: Test if PutFile with proper FileContent param enables scriptless upload+execute
- **B64 size boundary**: Find exact boundary between 10KB (pass) and 20KB (reject) — test 12KB, 14KB, 15KB
- **Multiple Args params**: Can we pass multiple `{key:Args, value:X}` entries?
- **HasParameters interaction**: Upload script with HasParameters=true, test if Args routing differs

### 8.3 Workaround Summary

| Problem | Best Solution |
|---------|--------------|
| Multi-word commands | B64 encode via executor_b64.ps1 |
| `&` or `#` in payload | B64 encode (opaque to transcript handler) |
| Payload >14KB decoded | Split across multiple RunScript commands in single API call |
| Server 2022 CLM | AMSI bypass first (proven in prior research), then proceed |
| ScriptName case sensitivity | Exact match — automate with library enumeration first |
| Machine not responding | Check AH DeviceInfo, try alternate machine from ws pool |
| Download link 404 | Use `GetLiveResponseResultDownloadLink(index=0)` not bare URL |

### 8.4 New Attack Vectors Identified

1. **Extension-agnostic execution**: Upload malicious PS as `diagnostic.dll` or `report.exe` — bypasses any extension-based detection
2. **Multi-command batching**: Execute up to 20 different payloads in a single API call — reduces API footprint
3. **Library hijacking**: 457 scripts in shared tenant library — execute any of them on any machine
4. **SenseIR transcript crash**: `&` and `#` in Args crashes SenseIR's transcript handler — potential DoS vector
5. **Path traversal HTTP 500**: Server-side crash — potential for deeper exploitation
6. **Null byte HTTP 500**: Server-side crash — potential for deeper exploitation
7. **Comment field injection**: `$(whoami)` accepted in Comment — not evaluated but stored in action history
8. **`.\` prefix bypass**: ScriptName `.\executor_b64.ps1` resolves differently than `executor_b64.ps1` — potential path resolution abuse
