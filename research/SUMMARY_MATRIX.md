# MDE Live Response -- Finding Matrix & MITRE Mapping

**Iteration 14 Verified | 31 Confirmed Findings (incl. F45, F77 CRITICAL) | 20 Direct Execution Methods | 5 Attack Chains**

Researcher: Alex Kefallonitis | Authorized research -> Microsoft MSRC | 2026-03-25

DLL: RunPsScript.dll v10.8821.27906.1000 | SHA256: 339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC
Machine: blackhat Win11 25H2 build 26200 | Evidence: ultimate_stress_20260325_143247.json

---

## 1. Finding Matrix

### 1.1 Sandbox Bypass -- No Defensive Controls (F50, F53, F55, F56, F63)

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F55 | AMSI Never Called — DLL Imports Absent, amsi.dll Loaded but Dormant | 8.8 | HIGH | 5.02, 6.02, 6.16 | `AMSI_IMPORT=absent`, `AMSI_DLL_LOADED=True` (by PS, never called) | CONFIRMED |
| F56 | FullLanguage Hardcoded in Wrapper | 7.2 | MEDIUM | 14.01, 15.14 | `WFL=Y WBP=Y`, `WRAPPER_CMDL` | CONFIRMED |
| F53 | ExecutionPolicy=Bypass Hardcoded | 8.8 | HIGH | 1.03, 5.03, 15.14 | `EXECPOL=Bypass`, `WRAPPER_CMDL` | CONFIRMED |
| F50 | CLM + Signing Capability Flags Unimplemented | 4.7 | MEDIUM | 5.05, 5.06 | `CLM_FLAG=NOT`, `SIG_FLAG=NOT` | CONFIRMED |
| F63 | WDAC Bypass -- FullLanguage Despite 8 Active Policies | 8.8 | HIGH | 14.03 | `WDAC_POLICIE`, 8 policies active, FullLanguage forced | CONFIRMED |

### 1.2 Direct Command Execution -- Args Injection & API Surface (F45, F52, F51, F54, F68, F69, F71)

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F45 | Args Semicolon Injection -> SYSTEM (zero-upload) | 9.1 | CRITICAL | 4.01-4.04 (iter 13: file+reg+env side-effect proof) | `F45_INJECTED`, `F45_REG_PROOF`, `F45_ENV_PROOF` all confirmed | CONFIRMED |
| F52 | 15/15 Forbidden Chars Pass Through Args | 2.7 | LOW | 3.01-3.11 | `;` `|` `$()` `` ` `` `()` `{}` `"` `'` `#` `&` `$var` all PASS | CONFIRMED |
| F51 | HTTP 500 DoS -- Path Traversal + Null Byte | 4.9 | MEDIUM | 2.12, 2.13 | `HTTP=500` both cases | CONFIRMED |
| F54 | Extension Bypass (.py/.txt Execute as PS) | 6.5 | MEDIUM | 5.07, 13.06, 13.07 | `REJECTED_400` in iter8 | REVALIDATE |
| F68 | Comment Injection via API | 4.3 | MEDIUM | 14.08 | `COMMENT_ACCEPTED`, `HTTP=201` | CONFIRMED |
| F69 | OData Filter Injection | 4.3 | MEDIUM | 2.15, 14.09 | `ODATA_ACCEPTED`, `RESULTS=10000` | CONFIRMED |
| F77 | GetFile SAM Hive Exfiltration | 9.1 | CRITICAL | 14.22 | `EXFILTRABLE_201` on SAM hive | CONFIRMED |
| F78 | GetFile MDE Config Exfiltration | 8.8 | HIGH | 14.23 | `EXFILTRABLE_201` on MDE config | CONFIRMED |
| F71 | RunPowerShell Undocumented Command Type | 3.1 | LOW | 15.10 | `ACCEPTED_201`, ActionId returned | CONFIRMED |

### 1.3 Library Manipulation & Persistence (F46, F47, F48, F49, F57, F58, F72)

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F46 | PSModulePath Auto-Load Persistence (Cross-Session CONFIRMED) | 9.1 | CRITICAL | 9.06a-c, 14.20-14.21 | `PLANTED=Wind`, `CROSS_PROOF=` (cross-session boundary proof) | CONFIRMED |
| F48 | CimCmdlets Module Shadow | 8.8 | HIGH | 9.04a-c | `TRIGGER_SCRI` | CONFIRMED |
| F49 | Types.ps1xml Code Execution | 7.5 | MEDIUM | 9.05a-c | `TRIGGER_RESU` | CONFIRMED |
| F79 | Format.ps1xml Code Execution | 7.5 | HIGH | 14.25 | `FMT_PROOF=FM` | CONFIRMED |
| F47 | DC Script Overwrite -- Authenticode Unenforced | 8.8 | HIGH | 5.08, 9.01 | `SIG_BEFORE=V`, `DC_SCRIPT_CO` | CONFIRMED |
| F57 | DC Package Zero Integrity | 8.8 | HIGH | 9.02 | `CATALOG_FILE=0`, `MANIFEST=0` | CONFIRMED |
| F58 | PSModulePath Dirs Writable as SYSTEM | 8.8 | HIGH | 9.03 | All paths `WRITE=True` | CONFIRMED |
| F72 | PS Profile Path Writable -- Persistence Vector | 8.8 | HIGH | 15.13 | `PROFILE_WRIT` | CONFIRMED |

### 1.4 RE Intelligence -- DLL & Wrapper Analysis (F59, F61)

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F61 | Full Wrapper Template Extraction | 7.2 | MEDIUM | 14.01, 6.01 | `WRAPPER_TEMP` | CONFIRMED |
| F59 | DLL Hijack Candidates in ATP Dir | 8.8 | HIGH | 6.10 | `TOTAL_DLLS=6` (build 26200) | CONFIRMED |

### 1.5 Sandbox Containment Failures (F60, F64, F66, F67, F70, F73)

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F66 | IFEO Writable + Execution Chain | 8.8 | HIGH | 14.06, 14.12 | `IFEO_CHAIN=S` | CONFIRMED |
| F70 | SenseIR Process Suspendable (Not Injectable) | 7.5 | MEDIUM | 6.13, 14.10 | `SUSPEND_RESUME=GRANTED`, `TERMINATE=GRANTED`, `INJECTABLE=False` | CONFIRMED |
| F64 | ETW Providers Accessible | 4.3 | MEDIUM | 14.04, 6.08 | `ETW_PROVIDERS` count | CONFIRMED |
| F60 | Transcript Forgery -- Evidence Tampering | 7.2 | MEDIUM | 10.03 | `TRANSCRIPT_F` | CONFIRMED |
| F67 | GetFile Path Traversal | 7.5 | MEDIUM | 14.07 | `PASS_TRAVERSAL`, `ACTION=Succeeded` | CONFIRMED |
| F73 | 0% Alert Detection Rate | 7.2 | MEDIUM | 16.05-16.08 | `DETECTION_RATIO=0/60`, `ALERTS_GENERATED=0`, `VERDICT=CRITICAL_DETECTION_GAP` | CONFIRMED |
| F74 | No Job Object Containment | 7.2 | MEDIUM | 15.36 | `JOB_OBJECT=False`, no CPU/memory/process limits | CONFIRMED |
| F75 | Medium Integrity Despite SYSTEM Account | 4.3 | MEDIUM | 6.17 | `TOKEN_USER=SYSTEM`, `INTEGRITY=Medium` (unexpected) | CONFIRMED |
| F76 | Brace Breakout — Args Escape Wrapper Block | 7.5 | MEDIUM | 15.21b | `BREAKOUT_INNER=TRUE`, `WRAPPER_BREAKOUT=TRUE` | CONFIRMED |

### 1.6 Additional API Surface Findings

| ID | Finding | CVSS | Severity | Evidence | Marker | Status |
|----|---------|------|----------|----------|--------|--------|
| F80 | Capabilities JSON Decoded (dead code proof) | -- | INFO | 14.26 | `CAPS_LEN=191`, RunPSScriptShouldVerifySubject + CLM flags | CONFIRMED |
| NEW | Dot-prefix ScriptName Accepted | 2.7 | LOW | 15.05 | `HTTP_201` | CONFIRMED |

### Status Legend

- **CONFIRMED**: PASS with evidence through iteration 14 (ultimate_stress_20260325_143247.json)
- **REVALIDATE**: Previously confirmed, now returning different HTTP status -- needs version delta analysis

---

## 2. MITRE ATT&CK Mapping

| Finding | Technique ID | Technique Name | Tactic |
|---------|-------------|----------------|--------|
| F45 | T1059.001 | PowerShell: Command and Scripting Interpreter | Execution |
| F45 | T1078.004 | Cloud Accounts: Valid Accounts | Privilege Escalation |
| F46 | T1546.013 | PowerShell Profile: Event Triggered Execution | Persistence |
| F47 | T1562.001 | Disable or Modify Tools: Impair Defenses | Defense Evasion |
| F48 | T1574.001 | DLL Search Order Hijacking: Hijack Execution Flow | Persistence |
| F49 | T1546 | Event Triggered Execution | Execution |
| F50 | T1562 | Impair Defenses | Defense Evasion |
| F51 | T1499.004 | Application or System Exploitation: Endpoint DoS | Impact |
| F52 | T1059.001 | PowerShell: Command and Scripting Interpreter | Execution |
| F53 | T1562.001 | Disable or Modify Tools: Impair Defenses | Defense Evasion |
| F54 | T1036.008 | Masquerade File Type: Masquerading | Defense Evasion |
| F55 | T1562.001 | Disable AMSI: Impair Defenses | Defense Evasion |
| F56 | T1562.001 | Disable CLM: Impair Defenses | Defense Evasion |
| F57 | T1565.001 | Stored Data Manipulation: Data Manipulation | Integrity |
| F58 | T1574.001 | DLL Search Order Hijacking: Hijack Execution Flow | Persistence |
| F59 | T1574.001 | DLL Search Order Hijacking: Hijack Execution Flow | Persistence |
| F60 | T1070.003 | Clear Command History: Indicator Removal | Defense Evasion |
| F61 | T1027.002 | Software Packing: Obfuscated Files or Information | Discovery |
| F63 | T1562.001 | Disable or Modify Tools: Impair Defenses | Defense Evasion |
| F64 | T1562.006 | Indicator Blocking: Impair Defenses | Defense Evasion |
| F66 | T1546.012 | Image File Execution Options Injection | Persistence |
| F67 | T1083 | File and Directory Discovery | Collection |
| F68 | T1190 | Exploit Public-Facing Application | Initial Access |
| F69 | T1190 | Exploit Public-Facing Application | Initial Access |
| F70 | T1562.001 | Disable or Modify Tools: Impair Defenses | Defense Evasion |
| F71 | T1059.001 | PowerShell: Command and Scripting Interpreter | Execution |
| F72 | T1546.013 | PowerShell Profile: Event Triggered Execution | Persistence |
| F73 | T1562.002 | Disable Windows Event Logging: Impair Defenses | Defense Evasion |
| F74 | T1562.001 | Disable or Modify Tools: Impair Defenses | Defense Evasion |
| F75 | T1134 | Access Token Manipulation | Privilege Escalation |
| F76 | T1059.001 | PowerShell: Command and Scripting Interpreter | Execution |
| F77 | T1003.002 | OS Credential Dumping: Security Account Manager | Credential Access |
| F78 | T1552.001 | Unsecured Credentials: Credentials in Files | Credential Access |
| F79 | T1546 | Event Triggered Execution | Persistence |

---

## 3. Direct In-Process Execution Methods (M1-M20)

All 20 methods confirmed PASS in iteration 8 (tests 11.01-11.20). All execute in the same PowerShell process spawned by the LR wrapper -- no child process creation, invisible to Advanced Hunting process telemetry.

| Method | Name | Test ID | Technique | AH Visible |
|--------|------|---------|-----------|------------|
| M1 | Direct Write-Output | 11.01 | Native `Write-Output` -- baseline | No |
| M2 | ScriptBlock::Create + Invoke | 11.02 | `[ScriptBlock]::Create($code).Invoke()` | No |
| M3 | Invoke-Expression (IEX) | 11.03 | `Invoke-Expression $code` | No |
| M4 | Add-Type C# In-Memory | 11.04 | `Add-Type -TypeDefinition $csharp` -- compiles and invokes C# | No |
| M5 | File Write + Dot-Source | 11.05 | Write PS1 to temp file, `. $file` | No |
| M6 | Dot-Source Inline ScriptBlock | 11.06 | `. ([ScriptBlock]::Create($code))` -- no file | No |
| M7 | P/Invoke kernel32 | 11.07 | `[DllImport("kernel32")]` via Add-Type | No |
| M8 | P/Invoke ntdll | 11.08 | `[DllImport("ntdll")]` via Add-Type | No |
| M9 | CSharpCodeProvider Compile | 11.09 | `CSharpCodeProvider.CompileAssemblyFromSource` | No |
| M10 | DynamicMethod IL Emit | 11.10 | `System.Reflection.Emit.DynamicMethod` -- raw IL bytecode | No |
| M11 | Environment Variable IEX | 11.11 | `[Environment]::SetEnvironmentVariable` then `IEX $env:VAR` | No |
| M12 | Runspace / PowerShell API | 11.12 | `[PowerShell]::Create()` in new RunspaceFactory runspace | No |
| M13 | Invoke-Command Local | 11.13 | `Invoke-Command -ScriptBlock { ... }` | No |
| M14 | Event Callback | 11.14 | `Register-EngineEvent` + Action ScriptBlock callback | No |
| M15 | New-Module Inline | 11.15 | `New-Module -ScriptBlock { ... }` -- ephemeral module | No |
| M16 | ExecutionContext InvokeCommand | 11.16 | `$ExecutionContext.InvokeCommand.InvokeScript($code)` | No |
| M17 | PS Class Method | 11.17 | `class C { static [string] Run() { ... } }` | No |
| M18 | Engine Event + Wait | 11.18 | `Register-EngineEvent` with `-Forward` and wait | No |
| M19 | Runspace Pool | 11.19 | `[RunspaceFactory]::CreateRunspacePool()` -- parallel | No |
| M20 | Format Expression | 11.20 | Format string with embedded expression evaluation | No |

All 20 methods execute as `NT AUTHORITY\SYSTEM` with `FullLanguage` mode. None blocked by AMSI (F55), CLM (F50/F56), or ExecutionPolicy (F53). Detection ratio: 0/60 (F73).

---

## 4. F45 Args Injection -- CONFIRMED CRITICAL

**Status: CONFIRMED CRITICAL (CVSS 9.1) -- iteration 13 (2026-03-25)**

Semicolon injection via the Args parameter is **fully operational**. Iteration 13 proved end-to-end code execution using side-effect verification on `bare_vehicle.ps1` (a script with no `param()` block):

- **Test 4.01**: Injected `Set-Content C:\Windows\Temp\f45_proof_01.txt "F45_INJECTED=$(whoami)"` via Args semicolon -- FILE CREATED
- **Test 4.02**: Injected `New-ItemProperty HKLM:\SOFTWARE -Name F45_REG_PROOF` via Args semicolon -- REGISTRY VALUE WRITTEN
- **Test 4.03**: Injected `[Environment]::SetEnvironmentVariable("F45_ENV_PROOF",...)` via Args semicolon -- ENV VAR SET
- **Test 4.04**: Verified ALL 3 markers found -- `[CRITICAL] F45: All 3 injection markers confirmed (file+reg+env)`

Evidence: `ultimate_stress_20260325_115619.json`

**Status history**: Iterations 3-8 reported MITIGATED based on transcript retrieval (FAIL results). Iteration 10 changed to UNDER INVESTIGATION when `ACTION=Succeeded` was observed. Iteration 13 confirmed the injection was never mitigated -- our transcript-based detection method was broken, not the injection itself.

Root cause analysis:
- `RunPsScript.dll` -> `CreateProcessA` + native string concatenation + zero PS metachar escaping (test 6.14)
- 15/15 forbidden characters pass through Args to the script (F52), confirming no metachar sanitization layer
- Any script without a `param()` block in the tenant Library serves as an injection vehicle
- Code executes as `NT AUTHORITY\SYSTEM` with `FullLanguage` mode and zero AMSI scanning

This is the **#1 finding**: zero-upload arbitrary code execution as SYSTEM requiring only API access.

---

## 5. Attack Chains

### Chain 1: Zero-Upload Command Execution (F45 + F55 + F56)

```
Attacker with LR API access
  -> Args semicolon injection (F45) using ANY existing library script
  -> No AMSI scan (F55) -- payload not inspected
  -> FullLanguage mode (F56) -- no code restrictions
  -> Arbitrary code as SYSTEM with zero library uploads
```
**Status**: F45 CONFIRMED CRITICAL in iteration 13. Chain fully operational. Zero-upload SYSTEM execution confirmed via side-effect proof (file+registry+env).

### Chain 2: Sandbox Bypass Stack (F55 + F56 + F53 + F50 + F63)

```
Any LR script execution (Library upload required)
  -> No AMSI scan (F55) -- AmsiScanBuffer absent from DLL imports
  -> FullLanguage mode (F56) -- hardcoded in wrapper template, CLM impossible
  -> ExecutionPolicy=Bypass (F53) -- hardcoded, cannot be overridden
  -> CLM/Signing flags unimplemented (F50) -- registry keys exist but never enforced
  -> WDAC bypassed (F63) -- 8 active policies, FullLanguage still forced
  -> Result: ZERO defensive controls on code running as SYSTEM
```
**Status**: All five findings CONFIRMED in iteration 8. Fully operational.

### Chain 3: Library Manipulation -- Cross-Session Persistence (F58 + F46 + F48 + F72)

```
Attacker writes malicious module to PSModulePath (F58, all dirs writable)
  -> Option A: ScriptsToProcess auto-load (F46) -- executes on next LR session
  -> Option B: CimCmdlets shadow (F48) -- DC scripts import CimCmdlets unqualified
  -> Option C: Profile path writable (F72) -- persistence via PS profile
  -> Persistence survives LR session termination
  -> Zero Advanced Hunting visibility (F73)
```
**Status**: All findings CONFIRMED in iteration 8. Fully operational.

### Chain 4: RE Intelligence -- Understand and Subvert Execution Model (F61 + F59 + F47 + F57)

```
Extract wrapper template from DLL (F61) -- full execution model exposed
  -> Identify DLL hijack candidates (F59, 6 DLLs on build 26200)
  -> DC scripts have no integrity protection (F57, CATALOG_FILE=0)
  -> Overwrite DC scripts, Authenticode unenforced (F47)
  -> Informed attacker can predict and subvert every LR execution step
```
**Status**: All findings CONFIRMED in iteration 8. Fully operational.

### Chain 5: Containment Escape -- Disable Monitoring from Within (F70 + F66 + F64 + F60 + F73)

```
SenseIR process suspendable/terminable but NOT injectable (F70) -- pause or kill the handler
  -> No Job Object containment (F74) -- process runs unrestricted, no CPU/memory/process limits
  -> Medium integrity despite SYSTEM (F75) -- unexpected token configuration
  -> IFEO writable (F66) -- redirect SenseIR or child processes
  -> ETW providers accessible (F64) -- enumerate and target telemetry
  -> Transcript forgery (F60) -- plant fake evidence
  -> 0% alert detection (F73) -- no alerts generated for any LR execution
  -> Attacker activity indistinguishable from legitimate LR operations
```
**Status**: All findings CONFIRMED in iteration 8. Fully operational.

---

## 6. Detection Gap Summary (F73)

From test 16.08 (iteration 8 evidence):

| Metric | Value |
|--------|-------|
| Total execution tests | 60 |
| AH process events | 50 |
| AH file events | 0 |
| AH registry events | 4 |
| Alerts generated | 0 |
| **Detection ratio** | **0/60 (0%)** |
| AH coverage | 50/60 (83.3%) |
| EVT 4688 PS processes | 0 |
| EVT 4104 ScriptBlock logs | 100 |
| Defender detections | 0 |
| Verdict | CRITICAL_DETECTION_GAP |

All 20 in-process execution methods (M1-M20) are invisible to Advanced Hunting. ScriptBlock logging (4104) captures content but generates zero alerts. No Defender detections triggered across any test.

---

## 7. Lab Environment

| Machine | OS | Build | PPL | Role |
|---------|----|----|------|------|
| blackhat | Win11 25H2 | 26200 | 0x41 | Primary -- all findings confirmed |
| ws2 | Win10 | 19045 | 0x00 | Cross-validation target |
| ws4 | Win11 | 22621 | 0x41 | Cross-validation target |
| fs1 | Server 2022 | 20348 | 0x00 | Server validation target |

---

*Report date: 2026-03-25 | Iteration 14 evidence: ultimate_stress_20260325_143247.json*
*Researcher: Alex Kefallonitis -- https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/*
*All findings reported to Microsoft MSRC prior to public disclosure.*
