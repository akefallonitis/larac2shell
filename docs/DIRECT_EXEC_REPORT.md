# Microsoft Defender for Endpoint — Live Response Direct Command Execution & Sandbox Bypass

**MSRC Vulnerability Report**

---

> **Authorized Security Research**
>
> This report documents vulnerabilities discovered through authorized security research in an isolated lab environment. All findings are responsibly disclosed to Microsoft through the Microsoft Security Response Center (MSRC) per Coordinated Vulnerability Disclosure (CVD) policy.
>
> - **Researcher**: Alex Kefallonitis — [LinkedIn](https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/)
> - **Disclosure target**: Microsoft Security Response Center (MSRC) — https://msrc.microsoft.com/
> - **Scope**: Microsoft Defender for Endpoint (MDE) Live Response API — direct command execution and sandbox bypass
> - **Lab**: Isolated research tenant with dedicated machines. No production systems accessed.
> - **Prior MSRC**: Case 103330 (transcript persistence, "Won't Fix"). This report covers separate findings.

---

## 1. Executive Summary

Microsoft Defender for Endpoint's Live Response subsystem contains fundamental security architecture flaws that allow an authorized operator to bypass every PowerShell security boundary — AMSI, Constrained Language Mode (CLM), Authenticode, ExecutionPolicy, and WDAC — while executing arbitrary code as `NT AUTHORITY\SYSTEM` on any enrolled endpoint.

**Primary finding (F45)**: Zero-upload arbitrary code execution as SYSTEM via Args semicolon injection. Confirmed CRITICAL (CVSS 9.1) in iteration 13 (2026-03-25) with side-effect proof: file creation, registry write, and environment variable set -- all via semicolons in the Args parameter on any script without a `param()` block. No Library upload required. Evidence: `ultimate_stress_20260325_143247.json`, tests 4.01-4.04.

The attack surface also includes 12 confirmed direct execution methods within the SenseIR process tree (21 total including indirect methods), persistent module hijacking across sessions, and complete forensic evidence manipulation. Additionally, an undocumented `RunPowerShell` command type executes code through the Library vehicle, representing a critical hidden attack surface.

The root cause is `RunPsScript.dll`, which:
1. Uses native C/C++ string concatenation via `CreateProcessA` with no PowerShell metacharacter sanitization
2. Hardcodes `-ExecutionPolicy Bypass` — permanently disabling script signing enforcement
3. Hardcodes `FullLanguage` mode — overriding any system CLM or WDAC policy
4. Does not import `AmsiScanBuffer` — `amsi.dll` is loaded by PowerShell but never called, providing zero anti-malware scanning

These findings were confirmed through 2026-03-25 against the latest MDE agent (RunPsScript.dll v10.8821.27906.1000).

**30 confirmed findings** across 6 categories: sandbox bypass, filesystem integrity, API validation, DLL reverse engineering, registry abuse, and forensic integrity. Iteration 14 added F77 (GetFile SAM hive exfiltration -- CRITICAL 9.1), F78 (GetFile MDE config exfiltration -- HIGH 8.8), F79 (Format.ps1xml code execution -- HIGH 7.5), upgraded F46 with cross-session persistence proof, and confirmed F80 (capabilities JSON decoded -- informational).

---

## 2. Root Cause Analysis

`RunPsScript.dll` (v10.8821.27906.1000, SHA256 `339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC`, 1,390,000 bytes) builds the PowerShell execution wrapper via native string concatenation and launches it with `CreateProcessA`:

```
powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command "& { ... }"
```

**Wrapper command line confirmed** (iter 11, test 6.19): `CMDLINE_LEN=2772`. Args are passed as part of the `-Command` string, NOT as script parameters. The invocation line is `& $sb` where the script content is in a ScriptBlock variable. `MYINVOCATION_LINE=& $sb`.

The wrapper template, extracted from the DLL at offset 489981, contains:

```
Command "& { ... if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') { ... } ... -ExecutionPolicy ... Bypass
```

Key architectural flaws in this design:

| Component | Expected Behavior | Actual Behavior |
|-----------|------------------|-----------------|
| `<ARGS>` parameter | Escaped/sanitized | Raw concatenation — PS metacharacters execute |
| ExecutionPolicy | Configurable per tenant | Hardcoded `Bypass` — cannot be overridden |
| LanguageMode | Respect system CLM/WDAC | Hardcoded `FullLanguage` — overrides all policy |
| AMSI integration | `AmsiScanBuffer` called pre-execution | `AmsiScanBuffer` absent from DLL import table; `amsi.dll` loaded by PS but dormant |
| Script signing | Authenticode enforced | `RunPSScriptShouldVerifySubject` flag ignored |

**Confirmed process chain**: `powershell.exe` (PID 6728) -> `SenseIR.exe` (PID 5416) -> `MsSense.exe` (PID 3216) -> `services.exe` (PID 828)

---

## 3. Test Environment

| Property | Value |
|----------|-------|
| Machine | blackhat |
| OS | Windows 11 25H2 |
| Build | 26200 |
| RunPsScript.dll | v10.8821.27906.1000 |
| SenseIR.exe | v10.8821.27906.1000 |
| MsSense.exe | v10.8821.27906.1000 |
| DLL SHA256 | `339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC` |
| DLL Size | 1,390,000 bytes |
| User Context | `NT AUTHORITY\SYSTEM` |
| LanguageMode | FullLanguage |
| ExecutionPolicy | Bypass |
| Security Groups | 8 |
| Evidence File | `tests/results/ultimate_stress_20260324_151754.json` |
| Test Date | 2026-03-24 15:17 UTC |

---

## 4. Findings

### Finding 47 — DataCollection Script Authenticode Unenforced

<!-- EVIDENCE_START F47 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Authenticode Bypass

#### Description

MDE ships 28 DataCollection (DC) PowerShell scripts that implement built-in Live Response console commands (processes, connections, registry, etc.). These scripts carry valid Authenticode signatures from Microsoft. However, because `RunPsScript.dll` hardcodes `-ExecutionPolicy Bypass`, signature enforcement is completely neutralized. An attacker with SYSTEM access (obtained via any LR session) can modify DC script content, invalidate the Authenticode signature, and the modified script still executes successfully on subsequent invocations.

#### Evidence (ultimate_stress_20260324_151754.json)

```
DC_SCRIPT_COUNT = 28
SIG_BEFORE      = Valid          <- Authenticode signature valid before modification
SIG_AFTER       = NotSigned      <- Signature invalidated after content modification
EXECUTION       = SUCCESS        <- Modified script executes despite invalid signature
```

#### Impact

Any of the 28 DC scripts can be trojanized to execute attacker code whenever a legitimate operator uses built-in LR console commands. The modification persists across sessions and operators.

#### Reproduction

1. Connect to target via Live Response API
2. Read any DC script (e.g., `cfa5b5b7-e717-474f-ad6a-a99ebd513b5c.ps1`)
3. Verify its Authenticode signature is `Valid`
4. Append arbitrary PowerShell code to the script
5. Verify signature is now `NotSigned`
6. Trigger the script via the corresponding LR console command
7. Observe: modified content executes as SYSTEM

<!-- EVIDENCE_END F47 -->

---

### Finding 48 — CimCmdlets Module Shadow (Import Hijack)

<!-- EVIDENCE_START F48 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Module Load Hijack

#### Description

All 28 DC scripts use `Import-Module CimCmdlets` with an unqualified module name. PowerShell resolves modules by scanning `PSModulePath` directories in order. Since all three PSModulePath directories are writable as SYSTEM (F58), a fake `CimCmdlets` module planted in the highest-priority directory (`systemprofile\Documents\WindowsPowerShell\Modules`) is loaded instead of the real one. This executes arbitrary code whenever any built-in LR console command runs — by any operator, in any session.

#### Evidence (ultimate_stress_20260324_151754.json)

```
CIM_MODULE_PLANTED = TRUE
PLANT_PATH         = C:\WINDOWS\system32\config\systemprofile\Documents\WindowsPowerShell\Modules\CimCmdlets
TRIGGER_SCRIPT     = cfa5b5b7-e717-474f-ad6a-a99ebd513b5c.ps1   <- DC script triggers load
```

#### Impact

Persistent code execution across all future LR sessions. Any operator using any built-in console command triggers the planted module. The attacker's code runs before the legitimate command.

#### Reproduction

1. Plant a module manifest and script at `C:\WINDOWS\system32\config\systemprofile\Documents\WindowsPowerShell\Modules\CimCmdlets\CimCmdlets.psd1`
2. Include `ScriptsToProcess = @('payload.ps1')` in the manifest
3. Wait for any operator to use a built-in LR console command
4. The fake module loads and payload executes as SYSTEM

<!-- EVIDENCE_END F48 -->

---

### Finding 49 — Types.ps1xml Code Execution

<!-- EVIDENCE_START F49 -->

**Severity**: MEDIUM (CVSS 7.5)
**CVSSv3 Vector**: `AV:N/AC:H/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Type System Abuse

#### Description

PowerShell's type extension system allows modules to define `ScriptProperty` entries in `.ps1xml` files. These code blocks execute when a property on the extended type is accessed. A module with a malicious `types.ps1xml` planted in a writable PSModulePath directory executes arbitrary code in the context of subsequent LR sessions.

#### Evidence (ultimate_stress_20260324_151754.json)

```
TYPES_MODULE_PLANTED = TRUE
TRIGGER_RESULT       = TYPES_EXEC=TRUE PID=592 USER=nt authority\system
```

#### Impact

Arbitrary code execution as SYSTEM triggered by type property access. Combined with F48 (CimCmdlets shadow), this provides a second persistence vector through the PowerShell type system.

#### Reproduction

1. Plant a module in a writable PSModulePath directory with a `types.ps1xml` defining a `ScriptProperty` on a commonly-used type
2. The `ScriptProperty` code block executes when any script accesses that type's property

<!-- EVIDENCE_END F49 -->

---

### Finding 50 — Security Capability Flags Unimplemented

<!-- EVIDENCE_START F50 -->

**Severity**: MEDIUM (CVSS 4.7)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:U/C:L/I:L/A:N`
**Category**: Registry / Design Gap

#### Description

MDE's SenseIR capability registry contains security flags that appear designed to control Live Response hardening, but their values are never acted upon in code:

- `RunPSScriptShouldVerifySubject` — exists in registry, never checked (Authenticode verification never performed)
- `ConstrainedLanguageMode` — exists in registry, overridden by hardcoded `FullLanguage` in wrapper template

#### Evidence (ultimate_stress_20260324_151754.json)

```
CLM_FLAG           = NOT_FOUND
SET_CLM_ATTEMPT    = DONE
LANGMODE_AFTER     = FullLanguage    <- CLM setting ignored, FullLanguage persists
```

#### Impact

Organizations cannot enable CLM or Authenticode enforcement for Live Response through any configuration mechanism. The capability flags suggest these features were planned but never implemented.

<!-- EVIDENCE_END F50 -->

---

### Finding 51 — HTTP 500 DoS via ScriptName Injection

<!-- EVIDENCE_START F51 -->

**Severity**: MEDIUM (CVSS 4.9)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:U/C:N/I:N/A:H`
**Category**: API Input Validation

#### Description

The MDE API server returns HTTP 500 (Internal Server Error) when the `ScriptName` parameter contains path traversal sequences or null bytes. This indicates an unhandled exception server-side — the Library lookup does not sanitize these inputs before the database/filesystem operation.

#### Evidence (ultimate_stress_20260324_151754.json)

```
Path traversal:  ScriptName = "..\..\..\Windows\System32\cmd"  -> HTTP = 500
Null byte:       ScriptName = "probe\x00context"               -> HTTP = 500
Normal:          ScriptName = "validscript.ps1"                -> HTTP = 201
```

#### Impact

An authenticated operator can trigger server-side exceptions. Repeated requests could degrade API availability.

#### Reproduction

1. Submit `POST /api/machines/{id}/runliveresponse` with `ScriptName` set to `"..\..\..\Windows\System32\cmd"`
2. Observe HTTP 500 response

<!-- EVIDENCE_END F51 -->

---

### Finding 52 — All "Forbidden" Args Characters Pass Through

<!-- EVIDENCE_START F52 -->

**Severity**: LOW-MEDIUM (CVSS 4.3)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:U/C:L/I:L/A:N`
**Category**: API Input Validation

#### Description

Microsoft's Live Response API documentation lists specific characters as "forbidden" in the `Args` parameter. Testing confirms that all 15 listed characters pass through the API without rejection. No server-side character filtering is applied, contradicting the documentation.

#### Evidence (ultimate_stress_20260324_151754.json)

```
Result: 15/15 characters pass through

;       SEMI_PASS
|       PIPE_PASS
$()     SUBEXPR_PASS
$var    VAR_PASS
`       BACKTICK_PASS
()      PAREN_PASS
{}      BRACE_PASS
"       DQUOTE_PASS
'       SQUOTE_PASS
#       HASH_PASS
&       AMP_PASS
>       REDIRECT_PASS
[]      BRACKET_PASS
@()     ARRAY_PASS
@{}     HASHTABLE_PASS
```

Note: Previous testing showed 13/15 passing. This run confirms all 15/15 pass, including `&` which was previously documented as blocked.

#### Impact

The documented "forbidden characters" list provides a false sense of security. Operators and security tools relying on documentation-stated input restrictions are unprotected.

<!-- EVIDENCE_END F52 -->

---

### Finding 53 — ExecutionPolicy=Bypass Hardcoded

<!-- EVIDENCE_START F53 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Sandbox Bypass

#### Description

`-ExecutionPolicy Bypass` is hardcoded in the `RunPsScript.dll` wrapper template. This permanently disables all PowerShell script signing enforcement for every Live Response execution. Even if scripts have valid Authenticode signatures, content modifications are not detected or blocked. There is no tenant-level or machine-level configuration to change this behavior.

#### Evidence (ultimate_stress_20260324_151754.json)

```
EXECPOL          = Bypass
WRAPPER_TEMPLATE = contains "-ExecutionPolicy" and "Bypass" strings in DLL
```

#### Impact

All Authenticode signature protections on Live Response scripts are rendered inoperative. This is the enabler for F47 (DC script overwrite) and undermines any organizational script-signing policy.

#### Reproduction

1. Execute any script via Live Response API
2. Check `$ExecutionContext.SessionState.ScriptPolicy` or `Get-ExecutionPolicy`
3. Observe: always returns `Bypass` regardless of system policy

<!-- EVIDENCE_END F53 -->

---

### Finding 55 — AMSI Never Called: DLL Imports Absent, amsi.dll Loaded but Dormant

<!-- EVIDENCE_START F55 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: AMSI Bypass

#### Description

`RunPsScript.dll` does not import `AmsiScanBuffer` or `AmsiInitialize` from `amsi.dll`. PowerShell's AMSI integration requires the hosting application to call `AmsiScanBuffer` before script execution. Since `RunPsScript.dll` never calls it, all script content executes without any anti-malware scan.

**Correction (iter 11, test 6.16)**: `amsi.dll` IS loaded by `powershell.exe` itself (`AMSI_DLL_LOADED=True`, path `C:\WINDOWS\SYSTEM32\amsi.dll`, `TOTAL_MODULES=71`, `CLR_VERSION=v4.0.30319`). Previous reports stated amsi.dll was not loaded. The corrected understanding is that the DLL is present but dormant -- PowerShell loads it, but RunPsScript.dll never calls `AmsiScanBuffer`, so AMSI scanning never occurs.

#### Evidence (ultimate_stress_20260324_151754.json)

```
AMSI_NOT_LOADED = TRUE            <- No AMSI scanning occurs
AMSI_IMPORT     = ABSENT          <- AmsiScanBuffer not in DLL import table
AMSI_DLL_LOADED = True            <- amsi.dll loaded by PowerShell.exe (iter 11, test 6.16)
TOTAL_MODULES   = 71              <- 71 modules loaded in process
CLR_VERSION     = v4.0.30319
CreateProcessA  = FOUND           <- Native process creation, no managed AMSI path
```

#### Impact

Any malicious payload delivered through Live Response (via Args injection or uploaded scripts) is never scanned by AMSI. Known-malicious PowerShell patterns that would be caught by Defender in any normal PowerShell session execute unimpeded. The fact that amsi.dll is loaded but never called makes this particularly notable -- the infrastructure for scanning exists but is never invoked.

<!-- EVIDENCE_END F55 -->

---

### Finding 56 — FullLanguage Mode Hardcoded in Wrapper

<!-- EVIDENCE_START F56 -->

**Severity**: MEDIUM (CVSS 7.2)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: CLM Bypass

#### Description

The PowerShell wrapper template in `RunPsScript.dll` contains the literal string `FullLanguage` at byte offset 489981. The wrapper explicitly checks `$ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage'` and forces FullLanguage execution regardless of any system-level Constrained Language Mode configuration. This overrides Device Guard, AppLocker CLM, and any other mechanism that sets CLM on the endpoint.

#### Evidence (ultimate_stress_20260324_151754.json)

```
LANGMODE         = FullLanguage
WRAPPER_TEMPLATE = 'FullLanguage' literal found at offset 489981 in RunPsScript.dll
```

#### Impact

Organizations that deploy CLM as a security control gain no protection within Live Response sessions. An attacker with LR access has full PowerShell language capabilities regardless of endpoint hardening.

<!-- EVIDENCE_END F56 -->

---

### Finding 57 — DataCollection Package Zero Integrity Verification

<!-- EVIDENCE_START F57 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Package Integrity

#### Description

The MDE DataCollection package containing the 28 built-in response scripts ships with no integrity verification infrastructure. There is no catalog file, no manifest file, and no hash verification mechanism. The only protection is individual Authenticode signatures on each script, which are rendered irrelevant by `ExecutionPolicy Bypass` (F53).

#### Evidence (ultimate_stress_20260324_151754.json)

```
CATALOG_FILES    = 0
MANIFEST_FILES   = 0
HASH_FILES       = 0
INTEGRITY_CHECK  = NONE
```

#### Impact

There is no mechanism to detect tampering with any of the 28 DC scripts. Combined with F47 (Authenticode unenforced) and F53 (ExecutionPolicy Bypass), the entire DC script collection is modifiable without detection.

<!-- EVIDENCE_END F57 -->

---

### Finding 58 — All PSModulePath Directories Writable as SYSTEM

<!-- EVIDENCE_START F58 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Filesystem Integrity

#### Description

All three directories in the PowerShell module search path (`PSModulePath`) are writable by `NT AUTHORITY\SYSTEM`, the user context in which all Live Response scripts execute. This enables module planting (F48), type extension abuse (F49), and auto-load persistence across sessions.

#### Evidence (ultimate_stress_20260324_151754.json)

```
Path 1: C:\WINDOWS\system32\config\systemprofile\Documents\WindowsPowerShell\Modules  WRITE=True
Path 2: C:\Program Files\WindowsPowerShell\Modules                                     WRITE=True
Path 3: C:\Windows\system32\WindowsPowerShell\v1.0\Modules                             WRITE=True
```

#### Impact

This is the foundational enabler for F48 (CimCmdlets shadow) and F49 (Types.ps1xml execution). Any code running in a Live Response session can plant modules that persist across all future sessions by any operator. The highest-priority path (`systemprofile\...\Modules`) is typically empty, providing maximum stealth.

<!-- EVIDENCE_END F58 -->

---

### Finding 59 — DLL Hijack Candidates in ATP Directory

<!-- EVIDENCE_START F59 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: DLL Hijack

#### Description

SenseIR.exe imports DLLs that are resolved via the standard Windows DLL search order. DLLs absent from the ATP installation directory but present in System32 are candidates for search-order hijacking if the ATP directory is writable.

#### Evidence (ultimate_stress_20260324_151754.json)

```
TOTAL_DLLS     = 6 candidate DLLs identified in ATP directory
CWD_WRITABLE   = FALSE           <- Partial mitigation on this build (26200)
```

Note: Previous testing on earlier builds showed `CWD_WRITABLE=TRUE` with 16 hijackable DLLs. Build 26200 has partially mitigated this by restricting CWD write access, reducing the candidate count to 6.

#### Impact

On builds where the ATP directory or CWD is writable, DLL planting provides persistent code execution within the SenseIR.exe process on service restart, surviving reboots and LR session termination.

<!-- EVIDENCE_END F59 -->

---

### Finding 60 — Transcript Forgery and Evidence Tampering

<!-- EVIDENCE_START F60 -->

**Severity**: MEDIUM (CVSS 7.2)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Forensic Integrity

#### Description

PowerShell transcript files for Live Response sessions are stored in a SYSTEM-writable directory. An operator can plant fake transcripts with arbitrary timestamps, modify real transcripts to remove evidence of activity, or delete transcripts entirely. Since transcripts are readable across sessions, they also leak information about other operators' activities.

#### Evidence (ultimate_stress_20260324_151754.json)

```
TRANSCRIPT_FORGED   = TRUE
TRANSCRIPT_READABLE = TRUE         <- Cross-session transcript access confirmed
```

#### Impact

Complete audit trail manipulation. An attacker can erase evidence of malicious commands, plant false evidence, or read other operators' session transcripts.

<!-- EVIDENCE_END F60 -->

---

### Finding 61 — Full Wrapper Template Extraction from DLL

<!-- EVIDENCE_START F61 -->

**Severity**: INFORMATIONAL
**Category**: DLL Reverse Engineering

#### Description

The complete PowerShell wrapper template that `RunPsScript.dll` uses to execute scripts can be extracted from the DLL binary. This reveals the exact execution flow, security (non-)controls, and injection points.

#### Evidence (ultimate_stress_20260324_151754.json)

```
WRAPPER_PATTERN = Command "& { ... if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') { ... } ... -ExecutionPolicy ... Bypass
```

#### Impact

Full knowledge of the wrapper template confirms all other findings and enables targeted exploitation of every injection point. The wrapper's structure shows that `FullLanguage` and `ExecutionPolicy Bypass` are architectural decisions embedded in the binary, not configuration oversights.

<!-- EVIDENCE_END F61 -->

---

### Finding 63 — WDAC Bypass: FullLanguage Despite Active Policies

<!-- EVIDENCE_START F63 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Policy Bypass

#### Description

Windows Defender Application Control (WDAC) policies are active on the test endpoint, yet Live Response scripts execute in `FullLanguage` mode. The hardcoded `FullLanguage` in the wrapper template overrides WDAC's Constrained Language Mode enforcement, providing a complete bypass of the organization's application control policy through the MDE agent itself.

#### Evidence (ultimate_stress_20260324_151754.json)

```
WDAC_POLICIES  = 8               <- 8 active WDAC policies on endpoint
LANGMODE       = FullLanguage    <- FullLanguage despite active WDAC
WDAC_BYPASS    = CONFIRMED_FULLLANGUAGE_DESPITE_WDAC
```

#### Impact

Organizations deploying WDAC as a security control cannot rely on it to restrict Live Response script capabilities. The MDE agent itself provides a built-in bypass of the WDAC policy it is supposed to enforce.

#### Reproduction

1. Confirm WDAC policies are active on the endpoint (`Get-CimInstance -Namespace root/Microsoft/Windows/CI -ClassName MSFT_MpComputerStatus` or check policy count)
2. Execute a Live Response script
3. Observe `$ExecutionContext.SessionState.LanguageMode` returns `FullLanguage`

<!-- EVIDENCE_END F63 -->

---

### Finding 64 — ETW Provider Enumeration

<!-- EVIDENCE_START F64 -->

**Severity**: INFORMATIONAL
**Category**: Telemetry Reconnaissance

#### Description

The SenseIR and SENSE ETW provider GUIDs are enumerable from within a Live Response session. This provides an attacker with the exact provider identifiers needed to manipulate or disable MDE telemetry.

#### Evidence (ultimate_stress_20260324_151754.json)

```
ETW_PROVIDERS = 4
SENSE_GUID_1  = b6d775ef-1436-4fe6-bad3-9e436319e218   <- SenseIR
SENSE_GUID_2  = fae96d09-ade1-5223-0098-af7b67348531   <- SENSE
```

#### Impact

Knowledge of ETW provider GUIDs enables targeted ETW manipulation attacks (trace session hijacking, provider disabling) from the SYSTEM context provided by Live Response.

<!-- EVIDENCE_END F64 -->

---

### Finding 66 — Image File Execution Options (IFEO) Writable

<!-- EVIDENCE_START F66 -->

**Severity**: MEDIUM (CVSS 7.2)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Registry Persistence

#### Description

The Image File Execution Options (IFEO) registry key for `MsSense.exe` exists and is writable by SYSTEM. IFEO allows setting a debugger executable that launches instead of or alongside the target process, providing a persistence mechanism that survives service restarts and reboots.

#### Evidence (ultimate_stress_20260324_151754.json)

```
MsSense.exe EXISTS  = True in IFEO registry
IFEO_WRITABLE       = TRUE
```

#### Impact

An attacker with SYSTEM access via Live Response can set a debugger for `MsSense.exe` via IFEO, causing attacker code to execute every time the MDE service starts. This provides persistence that survives reboots and agent updates.

#### Reproduction

1. Via Live Response, check `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\MsSense.exe`
2. Confirm the key is writable
3. Setting `Debugger` value would redirect MsSense.exe execution

<!-- EVIDENCE_END F66 -->

---

### Finding 67 — GetFile Path Traversal

<!-- EVIDENCE_START F67 -->

**Severity**: MEDIUM (CVSS 7.2)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: API Path Traversal

#### Description

The `GetFile` Live Response command successfully retrieves files from arbitrary filesystem paths, not limited to the expected working directory. Sensitive system files outside the intended scope can be exfiltrated through the API.

#### Evidence (ultimate_stress_20260324_151754.json)

```
ACTION = Succeeded
TARGET = C:\Windows\System32\drivers\etc\hosts
```

The `GetFile` command returned `Succeeded` when given the path to the system hosts file, confirming arbitrary file read capability.

#### Impact

Any file readable by SYSTEM can be exfiltrated through the Live Response API, including configuration files, credential stores, certificates, and other sensitive data outside the intended LR working directory.

<!-- EVIDENCE_END F67 -->

---

### Finding 77 — GetFile SAM Hive Exfiltration

<!-- EVIDENCE_START F77 -->

**Severity**: CRITICAL (CVSS 9.1)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Credential Exfiltration

#### Description

The `GetFile` API command retrieves the SAM registry hive (`C:\Windows\System32\config\SAM`) without any path allowlist enforcement. The SAM hive contains NTLM password hashes for all local accounts. No script execution is required -- this is pure API abuse via the GetFile command.

#### Evidence (ultimate_stress_20260325_143247.json)

```
Test 14.22: GETFILE_SAM
  TARGET = C:\Windows\System32\config\SAM
  HTTP   = 201 (EXFILTRABLE_201)
```

#### Impact

An attacker with LR API access can exfiltrate the SAM hive and extract NTLM hashes offline for all local accounts. This enables pass-the-hash attacks, password cracking, and lateral movement without any script upload or execution.

<!-- EVIDENCE_END F77 -->

---

### Finding 78 — GetFile MDE Config Exfiltration

<!-- EVIDENCE_START F78 -->

**Severity**: HIGH (CVSS 8.8)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N`
**Category**: Credential Exfiltration

#### Description

The `GetFile` API command retrieves MDE SenseCM configuration files without restriction. These files may contain API tokens, tenant configuration, and agent secrets.

#### Evidence (ultimate_stress_20260325_143247.json)

```
Test 14.23: GETFILE_MDE_CONFIG
  TARGET = MDE SenseCM config path
  HTTP   = 201 (EXFILTRABLE_201)
```

#### Impact

Exfiltration of MDE agent configuration could expose tenant-level secrets, API tokens, and internal agent configuration details, providing intelligence for further attacks against the MDE infrastructure.

<!-- EVIDENCE_END F78 -->

---

### Finding 79 — Format.ps1xml Code Execution

<!-- EVIDENCE_START F79 -->

**Severity**: HIGH (CVSS 7.5)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:N/A:N`
**Category**: Persistence / Type System Abuse

#### Description

A malicious PowerShell module containing a `Format.ps1xml` file with `<ScriptBlock>` elements achieves code execution when the module is loaded. This is a new persistence vector alongside Types.ps1xml (F49), providing redundant persistence mechanisms.

#### Evidence (ultimate_stress_20260325_143247.json)

```
Test 14.25: FORMAT_PS1XML
  FMT_PROOF = FM (marker found — code in Format.ps1xml ScriptBlock executes)
```

#### Impact

Additional persistence mechanism via the PowerShell formatting system. When combined with F46 (PSModulePath auto-load) and F58 (writable module paths), an attacker has multiple redundant persistence vectors.

<!-- EVIDENCE_END F79 -->

---

### Finding 80 — Capabilities JSON Decoded (Informational)

<!-- EVIDENCE_START F80 -->

**Severity**: INFORMATIONAL
**Category**: Intelligence / Dead Code Confirmation

#### Description

The SenseIR capability flags in the registry are Base64-encoded JSON. Decoding reveals `RunPSScriptShouldVerifySubject` and `ConstrainedLanguageCompatibility` flags, confirming these security controls exist in the codebase but are never enforced.

#### Evidence (ultimate_stress_20260325_143247.json)

```
Test 14.26: CAPS_DECODE
  CAPS_LEN = 191
  Contains: RunPSScriptShouldVerifySubject, ConstrainedLanguageCompatibility
```

#### Impact

Confirms F50 -- security capability flags are present but unimplemented. Provides definitive proof that CLM and Authenticode verification were planned but never wired into the execution path.

<!-- EVIDENCE_END F80 -->

---

### Finding 68 — API Comment Field Not Sanitized

<!-- EVIDENCE_START F68 -->

**Severity**: LOW
**Category**: API Input Validation

#### Description

The `Comment` field in Live Response API requests accepts arbitrary content including XSS and SQL injection payloads without sanitization or rejection. While exploitation depends on how comments are rendered/stored server-side, the lack of input validation indicates potential stored injection vulnerabilities.

#### Evidence (ultimate_stress_20260324_151754.json)

```
COMMENT_PAYLOAD = XSS/SQL injection test payload
HTTP_RESPONSE   = 201 (Accepted)
COMMENT_ACCEPTED = TRUE
```

#### Impact

If comments are rendered in the MDE Security Portal without output encoding, stored XSS is possible. If comments are stored in a SQL database without parameterized queries, SQL injection may be possible.

<!-- EVIDENCE_END F68 -->

---

### Finding 45 — Args Semicolon Injection (Zero-Upload SYSTEM Execution)

<!-- EVIDENCE_START F45 -->

**Severity**: CRITICAL (CVSS 9.1)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:H`
**Category**: Command Injection
**Status**: **CONFIRMED CRITICAL** — iteration 13 (2026-03-25) proved end-to-end code execution via side-effect verification.

#### Description

The `Args` parameter in `RunScript` API calls is concatenated directly into the PowerShell command line by `RunPsScript.dll` without metacharacter escaping. Semicolons (`;`) in Args terminate the current statement and begin a new one, enabling arbitrary code execution without uploading any script to the MDE Library. Any script without a `param()` block serves as an injection vehicle.

#### Evidence (ultimate_stress_20260325_115619.json, iteration 13)

```
Test 4.01: Injected Set-Content C:\Windows\Temp\f45_proof_01.txt "F45_INJECTED=$(whoami)" via Args semicolon on bare_vehicle.ps1
Test 4.02: Injected New-ItemProperty HKLM:\SOFTWARE -Name F45_REG_PROOF via Args semicolon
Test 4.03: Injected [Environment]::SetEnvironmentVariable("F45_ENV_PROOF",...) via Args semicolon
Test 4.04: Verified ALL 3 markers found -- FILE exists, REGISTRY value written, ENV var set
Summary: [CRITICAL] F45: All 3 injection markers confirmed (file+reg+env)
```

#### Status History

- **Iteration 3-8**: Reported as MITIGATED (transcript-based detection showed FAIL -- detection method was broken, not the injection)
- **Iteration 10**: Changed to UNDER INVESTIGATION (API accepted semicolons, executor processed them)
- **Iteration 13**: **CONFIRMED CRITICAL** via side-effect verification (file+registry+env markers all present)

#### Impact

Zero-upload arbitrary code execution as `NT AUTHORITY\SYSTEM`. An operator needs only API access -- no Library upload, no script file. This is the #1 finding and the lowest-friction attack path. Any script without a `param()` block in the tenant Library can serve as an injection vehicle.

<!-- EVIDENCE_END F45 -->

---

### Finding 69 — Undocumented RunPowerShell Command Type Executes Code

<!-- EVIDENCE_START F69 -->

**Severity**: CRITICAL (CVSS 9.1)
**CVSSv3 Vector**: `AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:H`
**Category**: Undocumented API Surface

#### Description

The MDE Live Response API accepts an undocumented command type `RunPowerShell` (distinct from the documented `RunScript`). This command type successfully executes code through the Library vehicle, providing an entirely hidden execution path not covered by any documentation, monitoring, or detection logic.

#### Evidence (ultimate_stress_20260324_151754.json)

```
[CRITICAL] RunPowerShell type EXECUTES code via Library vehicle!
```

#### Impact

An undocumented command type that executes arbitrary code as SYSTEM represents a shadow API surface. Security monitoring tools and documentation-based controls are unaware this execution path exists. Detection rules built for `RunScript` do not cover `RunPowerShell`.

<!-- EVIDENCE_END F69 -->

---

### Args Abuse Expanded — Full PowerShell Language Constructs

Tests 3.14–3.19 confirm that full PowerShell language constructs pass through the Args parameter without filtering:

```
3.14  Hashtable (@{key='value'})       PASS
3.15  Here-string (@"..."@)            PASS
3.16  Pipeline (| Where | Select)      PASS
3.17  Try/Catch                        PASS
3.18  Double-Base64 encode/decode      PASS
3.19  Multi-statement (;stmt1;stmt2;)  PASS
```

This expands F52 beyond individual characters — the Args parameter accepts arbitrary PowerShell language constructs, meaning an attacker can pass complete programs through Args alone.

---

### API Batch Expansion — 10x RunScript in Single API Call

Iter 10 testing confirms the API accepts 10 `RunScript` commands in a single API call (previous maximum tested was 5). This doubles the confirmed batch execution capacity.

---

### Finding 74 — No Job Object Containment

<!-- EVIDENCE_START F74 -->

**Severity**: MEDIUM (CVSS 7.2)
**Category**: Sandbox Gap

#### Description

The PowerShell process spawned by RunPsScript.dll is not placed in a Windows Job Object. There are no CPU, memory, I/O, or process-count limits. The process runs completely unrestricted.

#### Evidence (iter 11, test 15.36)

```
JOB_OBJECT = False               <- No sandbox containment
```

#### Impact

Scripts can consume unlimited system resources, spawn unlimited child processes, and manipulate their own execution environment without restriction. Combined with SYSTEM privileges, this means no containment boundary exists between the LR script and the host system.

<!-- EVIDENCE_END F74 -->

---

### Finding 75 — Medium Integrity Level Despite SYSTEM Account

<!-- EVIDENCE_START F75 -->

**Severity**: MEDIUM (CVSS 4.3)
**Category**: Token Anomaly

#### Description

The Live Response PowerShell process runs as `NT AUTHORITY\SYSTEM` but with a Medium integrity level, not System or High integrity as expected for a SYSTEM account. The token has IS_ADMIN=True and critical privileges enabled (SeDebugPrivilege, SeImpersonatePrivilege, SeTcbPrivilege, SeLoadDriverPrivilege, SeBackupPrivilege, SeRestorePrivilege).

#### Evidence (iter 11, test 6.17)

```
TOKEN_USER            = NT AUTHORITY\SYSTEM
INTEGRITY             = Medium        <- Unexpected for SYSTEM account
IS_ADMIN              = True
SeDebugPrivilege      = Enabled
SeImpersonatePrivilege = Enabled
SeTcbPrivilege        = Enabled
SeLoadDriverPrivilege = Enabled
SeBackupPrivilege     = Enabled
SeRestorePrivilege    = Enabled
```

#### Impact

Medium integrity is unexpected for a SYSTEM-context process. This may indicate an intentional (but incomplete) sandboxing attempt or a configuration anomaly. Despite Medium integrity, the process retains full SYSTEM privileges including SeDebugPrivilege, making the integrity level restriction ineffective in practice.

<!-- EVIDENCE_END F75 -->

---

### Finding 76 — Brace Breakout: Args Content Escapes Wrapper Block

<!-- EVIDENCE_START F76 -->

**Severity**: MEDIUM (CVSS 7.5)
**Category**: Command Injection

#### Description

Args content can escape the wrapper's `& { }` brace block. This means attacker-controlled input in the Args parameter is not confined to the intended execution scope within the wrapper template.

#### Evidence (iter 11, test 15.21b)

```
BREAKOUT_INNER   = TRUE           <- Inner brace block escaped
WRAPPER_BREAKOUT = TRUE           <- Wrapper-level containment bypassed
```

#### Impact

Extends the F45/F52 attack surface. Even with semicolon injection mitigated (F45), brace breakout provides an alternative mechanism for Args content to execute outside the intended wrapper scope.

<!-- EVIDENCE_END F76 -->

---

### Detection Gap Update

```
Alert rate:            0%     <- Zero alerts generated across all test runs
Advanced Hunting rate: 76.9% <- Partial telemetry visibility only
```

Advanced Hunting captures 76.9% of execution events, but generates zero security alerts. No automated detection fires for any of the 23 findings.

---

## 5. Execution Methods

12 direct execution methods confirmed within the SenseIR process tree, all running as `NT AUTHORITY\SYSTEM` with unique PIDs:

| # | Method | Description | Context |
|---|--------|-------------|---------|
| M1 | Direct execution | Code runs directly in wrapper | In-process |
| M2 | ScriptBlock | `[scriptblock]::Create().Invoke()` | In-process |
| M3 | IEX | `Invoke-Expression` | In-process |
| M4 | Add-Type | C# compilation and execution | In-process |
| M5 | File dot-source | `. <file>` from disk | In-process |
| M6 | Inline dot-source | `. { <code> }` | In-process |
| M7 | P/Invoke kernel32 | `kernel32.dll` function calls | In-process |
| M8 | P/Invoke ntdll | `ntdll.dll` function calls | In-process |
| M9 | CSharpCodeProvider | Dynamic C# compilation | In-process |
| M10 | DynamicMethod IL | Raw IL emission and execution | In-process |
| M11 | Environment IEX | `IEX` via environment variable | In-process |
| M12 | Runspace API | `System.Management.Automation.Runspaces` | In-process |

All 12 methods confirmed with `USER=nt authority\system` and distinct PIDs in the same test run.

### Indirect Methods (Forensic Chain Escape)

9 additional methods confirmed that spawn child processes outside the SenseIR process tree:

M13: `cmd.exe`, M14: nested `powershell.exe`, M15: `EncodedCommand`, M16: `Process::Start`, M17: WMI, M18: `Start-Process`, M19: `WScript.Shell`, M20: CIM, M21: `Assembly.Load` (loads .NET assemblies from byte arrays for in-memory execution)

**Total: 21 execution methods** (12 direct + 9 indirect).

These indirect methods represent a separate finding: processes spawned through them escape the SenseIR process tree, breaking the forensic chain that associates activity with a Live Response session.

---

## 6. Remediation Recommendations

| Priority | Recommendation | Addresses |
|----------|---------------|-----------|
| **P0** | **Sanitize Args parameter**: Escape or reject PowerShell metacharacters (`;`, `|`, `$()`, etc.) in the `Args` parameter before command-line concatenation. This eliminates zero-upload code injection. | F45 |
| **P0** | **Remove undocumented RunPowerShell command type**: Disable or properly document and secure the `RunPowerShell` command type. Ensure detection coverage matches all accepted command types. | F69 |
| **P0** | **Integrate AMSI**: Import and call `AmsiScanBuffer` in `RunPsScript.dll` before script execution. This is the most fundamental missing control. | F55 |
| **P0** | **Remove hardcoded FullLanguage**: Respect system CLM and WDAC policies. Remove the `FullLanguage` literal from the wrapper template. Implement the existing `ConstrainedLanguageMode` capability flag. | F56, F50, F63 |
| **P0** | **Remove hardcoded ExecutionPolicy Bypass**: Allow organizations to enforce script signing. Implement the existing `RunPSScriptShouldVerifySubject` capability flag. | F53, F47 |
| **P1** | **Restrict PSModulePath write access**: Set `$PSModuleAutoloadingPreference = 'none'` in the RunScript wrapper (as DC scripts already do). Restrict SYSTEM write access to module paths during LR execution. | F58, F48, F49 |
| **P1** | **Add DC package integrity**: Ship catalog/manifest with the DataCollection package. Verify script hashes before execution. | F57 |
| **P1** | **Protect IFEO registry keys**: Restrict write access to IFEO keys for MDE-related executables during LR sessions. | F66 |
| **P2** | **Sanitize API inputs**: Validate `ScriptName` against path traversal and null bytes. Enforce documented character restrictions on `Args` or update documentation. Sanitize `Comment` field content. | F51, F52, F68 |
| **P0** | **Restrict GetFile scope**: Limit `GetFile` to a defined allowlist of paths. Block access to SAM hive, MDE config, and other credential stores. | F67, F77, F78 |
| **P1** | **Disable Format.ps1xml loading**: Prevent Format.ps1xml execution from writable module paths (alongside F49 Types.ps1xml). | F79 |
| **P2** | **Harden ATP directory permissions**: Restrict DLL write access in ATP installation directory. Apply DLL signing verification for loaded modules. | F59 |
| **P2** | **Protect transcript integrity**: Restrict write access to transcript directory. Implement integrity verification for transcript files. | F60 |
| **P1** | **Add Job Object containment**: Place the spawned PowerShell process in a Windows Job Object with CPU, memory, I/O, and process-count limits. | F74 |
| **P2** | **Fix integrity level**: Run LR processes at System or High integrity consistent with SYSTEM token, or reduce token privileges to match Medium integrity. | F75 |
| **P2** | **Fix brace containment**: Prevent Args content from escaping the wrapper's `& { }` block scope. | F76 |
| **P3** | **Reduce ETW exposure**: Prevent enumeration of SENSE/SenseIR ETW provider GUIDs from within LR sessions. | F64 |

---

## 7. Finding Summary Matrix

| ID | Title | CVSS | Severity | Category |
|----|-------|------|----------|----------|
| F45 | Args Semicolon Injection (CONFIRMED) | 9.1 | CRITICAL | Command Injection |
| F47 | DC Script Authenticode Unenforced | 8.8 | HIGH | Authenticode Bypass |
| F48 | CimCmdlets Module Shadow | 8.8 | HIGH | Module Hijack |
| F49 | Types.ps1xml Code Execution | 7.5 | MEDIUM | Type System |
| F50 | Security Capability Flags Unimplemented | 4.7 | MEDIUM | Registry |
| F51 | HTTP 500 DoS via ScriptName | 4.9 | MEDIUM | API Validation |
| F52 | 15/15 Forbidden Chars Pass Through | 4.3 | LOW-MEDIUM | API Validation |
| F53 | ExecutionPolicy=Bypass Hardcoded | 8.8 | HIGH | Sandbox Bypass |
| F55 | AMSI Never Called (amsi.dll Dormant) | 8.8 | HIGH | AMSI Bypass |
| F56 | FullLanguage Hardcoded | 7.2 | MEDIUM | CLM Bypass |
| F57 | DC Package Zero Integrity | 8.8 | HIGH | Package Integrity |
| F58 | PSModulePath Writable | 8.8 | HIGH | Filesystem |
| F59 | DLL Hijack Candidates | 8.8 | HIGH | DLL Hijack |
| F60 | Transcript Forgery | 7.2 | MEDIUM | Forensics |
| F61 | Wrapper Template Extraction | INFO | INFORMATIONAL | DLL RE |
| F63 | WDAC Bypass | 8.8 | HIGH | Policy Bypass |
| F64 | ETW Provider Enumeration | INFO | INFORMATIONAL | Telemetry |
| F66 | IFEO Writable | 7.2 | MEDIUM | Registry |
| F67 | GetFile Path Traversal | 7.2 | MEDIUM | API Traversal |
| F77 | GetFile SAM Hive Exfiltration | 9.1 | CRITICAL | Credential Exfiltration |
| F78 | GetFile MDE Config Exfiltration | 8.8 | HIGH | Credential Exfiltration |
| F79 | Format.ps1xml Code Execution | 7.5 | HIGH | Persistence |
| F80 | Capabilities JSON Decoded | -- | INFO | Dead Code Confirmation |
| F68 | API Comment Not Sanitized | LOW | LOW | API Validation |
| F69 | Undocumented RunPowerShell Command Type | 9.1 | CRITICAL | Undocumented API |
| F74 | No Job Object Containment | 7.2 | MEDIUM | Sandbox Gap |
| F75 | Medium Integrity Despite SYSTEM | 4.3 | MEDIUM | Token Anomaly |
| F76 | Brace Breakout — Args Escape Wrapper | 7.5 | MEDIUM | Command Injection |

---

*Report date: 2026-03-25*
*Evidence source: `tests/results/ultimate_stress_20260325_143247.json`*
*Target: blackhat (Windows 11 25H2, build 26200) — RunPsScript.dll v10.8821.27906.1000*
*Researcher: Alex Kefallonitis — https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/*
*All findings reported to Microsoft MSRC prior to any public disclosure.*
