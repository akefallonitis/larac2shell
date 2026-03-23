# MDE Live Response â€” Finding Matrix & MITRE Mapping

**16 Confirmed + 8 Expansion Findings | Direct Command Execution + Sandbox Bypass**

Researcher: Alex Kefallonitis | Authorized research â†’ Microsoft MSRC | 2026-03-23

---

## Finding Summary

| ID | Title | CVSS | Category | Evidence File | Status |
|----|-------|------|----------|--------------|--------|
| F45 | Args Semicolon Injection â†’ SYSTEM | **9.1 CRITICAL** | Direct Execution | msrc_verify_v2 | CONFIRMED |
| F46 | PSModulePath Auto-Load Persistence | **9.1 CRITICAL** | Sandbox Filesystem | expansion_bypass | CONFIRMED |
| F47 | DC Script Overwrite â€” Authenticode Unenforced | **8.8 HIGH** | Authenticode Bypass | expansion_bypass | CONFIRMED |
| F48 | CimCmdlets Module Shadow | **8.8 HIGH** | Module Load Bypass | expansion_bypass | CONFIRMED |
| F53 | ExecutionPolicy=Bypass Hardcoded | **8.8 HIGH** | Sandbox Bypass | expansion_bypass | CONFIRMED |
| F54 | Extension Bypass (.py/.txt) | **8.8 HIGH** | API Validation | mega_stress_v4 | CONFIRMED |
| F55 | Zero AMSI in RunPsScript.dll | **8.8 HIGH** | AMSI Bypass | expansion_bypass | CONFIRMED |
| F57 | DC Package Zero Integrity | **8.8 HIGH** | Integrity | expansion_bypass | CONFIRMED |
| F58 | PSModulePath Writable as SYSTEM | **8.8 HIGH** | Sandbox Filesystem | expansion_bypass | CONFIRMED |
| F59 | 16 DLL Hijack Candidates in ATP Dir | **8.8 HIGH** | DLL RE | expansion_bypass | CONFIRMED |
| F49 | Types.ps1xml Code Execution | **7.5 MEDIUM** | Type System | expansion_bypass | CONFIRMED |
| F56 | FullLanguage Hardcoded in Wrapper | **7.2 MEDIUM** | CLM Bypass | expansion_bypass | CONFIRMED |
| F60 | Transcript Forgery | **7.2 MEDIUM** | Forensic Integrity | expansion_bypass | CONFIRMED |
| F51 | HTTP 500 DoS (path traversal + null byte) | **4.9 MEDIUM** | API DoS | ultimate_stress | CONFIRMED |
| F50 | Capability Flags Unimplemented | **4.7 MEDIUM** | Registry | msrc_verify_v2 | CONFIRMED |
| F52 | 13/15 Forbidden Chars Pass Through | **2.7 LOW** | API Validation | mega_stress_v4 | CONFIRMED |

### Expansion Targets (F61-F68) â€” Testing via Section 14

| ID | Title | CVSS (est.) | Category | Test ID | Status |
|----|-------|-------------|----------|---------|--------|
| F61 | Full Wrapper Template Extraction | TBD | DLL RE | 14.01 | PENDING |
| F62 | Delay-Load DLL Plant in Writable CWD | TBD | DLL Hijack | 14.02 | PENDING |
| F63 | WDAC Bypass â€” FullLanguage Despite Active Policies | TBD | Policy Bypass | 14.03 | PENDING |
| F64 | SenseIR ETW Provider Manipulation | TBD | ETW | 14.04 | PENDING |
| F65 | AuthenticodeHashCalcEnabled Registry Toggle | TBD | Registry | 14.05 | PENDING |
| F66 | IFEO Abuse (Image File Execution Options) | TBD | Registry | 14.06 | PENDING |
| F67 | GetFile Path Traversal from CWD | TBD | API Traversal | 14.07 | PENDING |
| F68 | API Comment Field Injection | TBD | API Injection | 14.08 | PENDING |

<!-- EVIDENCE_START F61 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.01_wrapper_extract**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{C9B4C7B8-3543-4EE6-B2A8-8367A06DE62B}.txt
WRAPPER_TEMP...

<!-- EVIDENCE_END F61 -->
<!-- EVIDENCE_START F62 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.02_dll_plant**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{9FD7F399-27DC-494D-8D77-4D1CF55CB6F9}.txt
CWD=C:\Progr...

<!-- EVIDENCE_END F62 -->
<!-- EVIDENCE_START F63 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.03_wdac_bypass**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{81C4BF0E-5DFB-4B0A-A07F-B55BB7E31BC3}.txt
WDAC_POLICIE...

<!-- EVIDENCE_END F63 -->
<!-- EVIDENCE_START F64 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.04_etw_status**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{F954C6E0-5E4B-4E44-9E98-856B89F8D4AA}.txt
ETW_PROVIDER...

<!-- EVIDENCE_END F64 -->
<!-- EVIDENCE_START F65 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.05_hash_calc**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{B8C28F8F-1F1B-4B31-8FE1-94EA80742C99}.txt
HASH_CALC_EN...

<!-- EVIDENCE_END F65 -->
<!-- EVIDENCE_START F66 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.06_ifeo**: PASS - Transcript started, output file is C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\PSScript_Transcript_{FEF5A240-309C-471C-8A93-65D52A2D2F30}.txt
IFEO_IN_DLL=...

<!-- EVIDENCE_END F66 -->
<!-- EVIDENCE_START F67 -->

**Evidence** (ultimate_stress_20260323_155211.json, 1/1 tests PASS):
- **14.07_getfile_traversal**: PASS_TRAVERSAL - ACTION=Succeeded

<!-- EVIDENCE_END F67 -->
<!-- EVIDENCE_START F68 -->

**Evidence** (ultimate_stress_20260323_155211.json, 0/1 tests PASS):
- **14.08_comment_inject**: COMMENT_ACCEPTED - no output

<!-- EVIDENCE_END F68 -->

---

## MITRE ATT&CK Mapping

| Finding | MITRE Technique | Sub-Technique | Tactic |
|---------|----------------|---------------|--------|
| F45 | T1059.001 PowerShell | Command and Script Interpreter | Execution |
| F45 | T1078.004 Cloud Accounts | Valid Accounts | Privilege Escalation |
| F46 | T1546.013 PowerShell Profile | Event Triggered Execution | Persistence |
| F47 | T1562.001 Impair Defenses | Disable or Modify Tools | Defense Evasion |
| F48 | T1574.001 DLL Search Order Hijacking | Hijack Execution Flow | Persistence |
| F49 | T1546 Event Triggered Execution | â€” | Persistence |
| F50 | T1562 Impair Defenses | â€” | Defense Evasion |
| F51 | T1499 Endpoint Denial of Service | â€” | Impact |
| F53 | T1562.001 Impair Defenses | Disable or Modify Tools | Defense Evasion |
| F54 | T1036 Masquerading | â€” | Defense Evasion |
| F55 | T1562.001 Impair Defenses | Disable AMSI | Defense Evasion |
| F56 | T1562.001 Impair Defenses | Disable CLM | Defense Evasion |
| F57 | T1562.001 Impair Defenses | Disable or Modify Tools | Defense Evasion |
| F58 | T1574.001 DLL Search Order Hijacking | â€” | Persistence |
| F59 | T1574.001 DLL Search Order Hijacking | â€” | Persistence |
| F60 | T1070.003 Clear Command History | Indicator Removal | Defense Evasion |

---

## 1. Execution Methods (23 confirmed, all return `nt authority\system`)

### Direct / In-Process (Section 11)

| # | Method | Test ID | Type | AH Visible |
|---|--------|---------|------|-----------|
| M1 | Direct Write-Output | 11.01 | Direct | No |
| M2 | ScriptBlock::Create + Invoke | 11.02 | Direct in-memory | No |
| M3 | Invoke-Expression (IEX) | 11.03 | Direct | No |
| M4 | Add-Type C# in-memory | 11.04 | Direct in-memory | No |
| M5 | File write + dot-source | 11.05 | Direct | No |
| M6 | Dot-source inline SB | 11.06 | Direct in-memory | No |
| M7 | P/Invoke kernel32 | 11.07 | Direct P/Invoke | No |
| M8 | P/Invoke ntdll | 11.08 | Direct P/Invoke | No |
| M9 | CSharpCodeProvider compile | 11.09 | Direct in-memory | No |
| M10 | DynamicMethod IL emit | 11.10 | Direct IL | No |
| M11 | Environment variable IEX | 11.11 | Direct | No |
| M12 | Runspace/PowerShell API | 11.12 | Direct API | No |

### Indirect / Process Spawn (Section 12)

| # | Method | Test ID | Type | AH Visible |
|---|--------|---------|------|-----------|
| M13 | cmd.exe /c | 12.01 | Child process | Process only |
| M14 | Nested powershell.exe | 12.02 | Child process | Process+cmdline |
| M15 | EncodedCommand | 12.03 | Child process | Process+cmdline |
| M16 | [Diagnostics.Process]::Start | 12.04 | Child process | Process |
| M17 | WMI Win32_Process.Create | 12.05 | Child process | WmiQuery |
| M18 | Start-Process | 12.06 | Child process | Process |
| M19 | WScript.Shell COM | 12.07 | Child process | Process |
| M20 | CIM Win32_Process.Create | 12.08 | Child process | CimQuery |
| M21 | Background Job (Start-Job) | 12.09 | Child process | No |
| M22 | mshta.exe | 12.10 | Child process | Process |
| M23 | ThreadPool QueueUserWorkItem | 12.11 | Thread | No |

### Delivery Methods (zero-upload / stub-based)

| Method | Upload Required | Test Sections |
|--------|----------------|---------------|
| Args semicolon injection (F45) | None | 4.01-4.10 |
| executor_b64.ps1 + B64 payload | Stub once (auto-uploaded) | 11.*, 12.* |
| executor_raw.ps1 + raw code | Stub once | Section 3 |
| executor_cmd.ps1 + cmd.exe | Stub once | 12.01 |
| probe_context.ps1 standalone | Stub once | 0.10 |

---

## 2. Args Injection Vectors (all confirmed via F45)

| Vector | Pattern | Confirmed |
|--------|---------|-----------|
| Statement separator | `; <cmd> #` | YES |
| Pipe injection | `\| Out-Null; <cmd> #` | YES |
| Subexpression | `$(<cmd>)` | YES |
| Variable capture | `; $x=<cmd>; Write-Output $x #` | YES |
| IEX B64 | `; IEX([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('B64'))) #` | YES |
| Multi-command | `; <cmd1>; <cmd2>; <cmd3> #` | YES |
| File write | `; 'content' \| Out-File C:\path\file #` | YES |
| Comment cleanup | `# ... }` (suppresses wrapper brace) | YES |

---

## 3. Sandbox Bypass Matrix

| Boundary | Status | Root Cause | Finding |
|----------|--------|-----------|---------|
| AMSI | BYPASSED â€” not present | AmsiScanBuffer absent from DLL | F55 |
| Constrained Language Mode | BYPASSED â€” hardcoded FullLanguage | Wrapper template literal | F56 |
| ExecutionPolicy | BYPASSED â€” hardcoded Bypass | Wrapper template literal | F53 |
| Authenticode (scripts) | BYPASSED â€” Bypass hardcoded | ExecutionPolicy=Bypass | F47, F53 |
| Authenticode (DC scripts) | BYPASSED â€” same | ExecutionPolicy=Bypass | F47 |
| Module load isolation | ABSENT | PSModulePath writable | F48, F58 |
| Type system isolation | ABSENT | Types.ps1xml writable | F49 |
| Filesystem sandbox | ABSENT | PSModulePath + Downloads writable | F46, F58 |
| WDAC | BYPASSED despite 3 active policies | FullLanguage hardcoded | F56 |
| CLM capability flag | UNIMPLEMENTED | Never checked in code | F50 |
| Signing capability flag | UNIMPLEMENTED | Never checked in code | F50 |

---

## 4. API Surface Validation Results

| Test | Expected | Actual | Finding |
|------|---------|--------|---------|
| `RunScript` | ACCEPT | HTTP 201 | â€” |
| All other command types (15+) | REJECT | HTTP 400 | â€” |
| `runscript` (lowercase) | REJECT | HTTP 400 | F52 note |
| `RUNSCRIPT` (uppercase) | REJECT | HTTP 400 | F52 note |
| ScriptName path traversal | REJECT/400 | **HTTP 500** | F51 |
| ScriptName null byte | REJECT/400 | **HTTP 500** | F51 |
| `;` in Args | REJECT | PASS | F52 |
| `\|` in Args | REJECT | PASS | F52 |
| `$()` in Args | REJECT | PASS | F52 |
| `"` in Args | REJECT | PASS | F52 |
| `'` in Args | REJECT | PASS | F52 |
| `#` in Args | REJECT | PASS | F52 |
| `&` in Args | REJECT | PASS | F52 |
| `.py` extension | REJECT | HTTP 201 + executes | F54 |
| `.txt` extension | REJECT | HTTP 201 + executes | F54 |
| 30KB Args | REJECT | PASS | â€” |
| 35KB Args | PASS | TIMEOUT | â€” |
| 5x RunScript in one call | REJECT | ACCEPTED | â€” |

---

## 5. DLL Reverse Engineering Summary

| Item | Value | Finding |
|------|-------|---------|
| DLL | `C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll` | â€” |
| Version | `10.8804.27858.1000` | â€” |
| Size | 1,369,480 bytes / SHA256: `20ABE0DC926481B849D72A9FF745045FD11D21DEF5C8AF31740415E763FA05EA` | â€” |
| PE type | PE64, CFG+ASLR+DEP+HEASLR | â€” |
| Exports | 1 function: `RunPsScript` | â€” |
| AMSI import | **ABSENT** (`AmsiScanBuffer` not in import table) | F55 |
| Wrapper string | `if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage')` | F56 |
| Bypass string | `-ExecutionPolicy Bypass` | F53 |
| Hash check | `HashCalculationSuccessCounter` â€” EXISTS but neutralized by Bypass | F53 |
| `AuthenticodeHashCalcEnabled` | Registry key exists; Bypass hardcode overrides | F53 |
| ETW GUID (SENSE) | `fae96d09-ade1-5223-0098-af7b67348531` | â€” |
| ETW GUID (SenseIR) | `b6d775ef-1436-4fe6-bad3-9e436319e218` | â€” |
| CWD at execution | `C:\ProgramData\...\Downloads` (writable) | F59 |
| Delay-load candidate | `runpsscript.dll` IN CWD (writable) | F59 |
| Hijackable DLLs | 16: version.dll, dbghelp.dll, winhttp.dll, wldap32.dll, userenv.dll, profapi.dll, cryptsp.dll, rasadhlp.dll, fwpuclnt.dll, IPHLPAPI.DLL, dhcpcsvc.dll, dhcpcsvc6.dll, dnsapi.dll, mswsock.dll, winnsi.dll, nsi.dll | F59 |

---

## 6. Execution Environment Integrity

| Component | Expected | Actual | Finding |
|-----------|---------|--------|---------|
| DC script count | â€” | 28 scripts | â€” |
| DC scripts writable | NO | YES (SYSTEM FullControl) | F47 |
| DC sig enforcement | YES | NO (Bypass hardcoded) | F47, F53 |
| DC package catalog | YES | 0 files | F57 |
| DC package manifest | YES | 0 files | F57 |
| PSModulePath[0] writable | NO | YES | F58 |
| PSModulePath[1] writable | NO | YES | F58 |
| PSModulePath[2] writable | NO | YES | F58 |
| Module auto-load (ScriptsToProcess) | NO | YES | F46 |
| CimCmdlets import unqualified | â€” | YES (28/28 DC scripts) | F48 |
| CimCmdlets shadow loaded | NO | YES (v99.0.0) | F48 |
| Types.ps1xml execution | NO | YES | F49 |
| Transcript dir writable | NO | YES | F60 |
| Transcript forgery possible | NO | YES | F60 |

---

## 7. Detection Gap

| Activity | AH Table | Events |
|----------|---------|--------|
| Injected command execution | DeviceProcessEvents | **0** |
| File write via injection | DeviceFileEvents | **0** |
| IEX B64 payload | DeviceEvents (ScriptBlock) | **0** |
| Library script overwrite | DeviceFileEvents | **0** |
| Module planted in PSModulePath | DeviceFileEvents | Possible |
| CimCmdlets shadow loaded | DeviceModuleEvents | **0** |

Injected commands run in the same PowerShell wrapper process as the legitimate LR session â€” no child process created, no separate process event.

---

## 8. Remediation

| # | Action | Addresses |
|---|--------|-----------|
| 1 | Sanitize Args in RunPsScript.dll â€” escape/block PS metacharacters before CreateProcessA | F45, F52 |
| 2 | Import and call AmsiScanBuffer in RunPsScript.dll | F55 |
| 3 | Implement ConstrainedLanguageMode capability flag â€” remove hardcoded FullLanguage | F56, F50 |
| 4 | Implement RunPSScriptShouldVerifySubject â€” enforce Authenticode on RunScript | F47, F50, F53 |
| 5 | Enforce Authenticode on DC scripts (verify before execution) | F47 |
| 6 | Ship DC package catalog/manifest â€” verify integrity on load | F57 |
| 7 | Set $PSModuleAutoloadingPreference='none' in RunScript wrapper; restrict SYSTEM write to module paths | F46, F48, F58 |
| 8 | Add input validation for ScriptName (path traversal, null bytes) | F51 |
| 9 | Correct API documentation re: forbidden Args characters | F52 |
| 10 | Enforce .ps1 extension at Library upload or execution time | F54 |
| 11 | Make ATP directory non-writable at SYSTEM level or use DLL signing verification | F59 |
| 12 | Restrict write access to transcript output directory | F60 |
| 13 | Verify delay-load DLL integrity or restrict CWD writes | F62 |
| 14 | Enforce WDAC in RunScript wrapper (honor ConstrainedLanguage) | F63 |
| 15 | Monitor/restrict IFEO registry access from LR context | F66 |
| 16 | Restrict GetFile path to LR working directory | F67 |
| 17 | Sanitize Comment field for server-side injection | F68 |

---

*Report date: 2026-03-24*
*Researcher: Alex Kefallonitis â€” https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/*
*All findings reported to Microsoft MSRC prior to public disclosure.*
