# MDE Live Response -- Execution Techniques & Sandbox Bypass

**Researcher**: Alex Kefallonitis | **Disclosure**: Microsoft MSRC | **Date**: 2026-03-25

**DLL**: RunPsScript.dll v10.8821.27906.1000 | SHA256: `339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC` | 1,390,000 bytes

---

## 1. Official LR Execution Model

### 1.1 Documented Flow

The intended Live Response execution path is:

```
Operator -> MDE API (POST /machines/{id}/runliveresponse)
  -> Library lookup (ScriptName must exist in tenant Library)
  -> Agent dispatch (SenseIR.exe receives command)
  -> RunPsScript.dll builds wrapper + launches powershell.exe
  -> Script executes inside wrapper, output captured via transcript
```

**API parameters**: `ScriptName` (required, must match a Library file), `Args` (optional, passed to script), `Comment` (optional, audit trail).

### 1.2 RunPsScript.dll Internals

RunPsScript.dll does **not** host PowerShell in-process. It spawns a child `powershell.exe` via `CreateProcessA` (native Win32 API), constructing the command line through C/C++ string concatenation with zero PowerShell metacharacter escaping.

**Process chain** (confirmed via test 1.03):
```
services.exe (PID 812)
  -> MsSense.exe (PID 3284)
    -> SenseIR.exe (PID 672)
      -> powershell.exe [wrapper] (spawned by RunPsScript.dll)
        -> powershell.exe [script] (if nested execution used)
```

### 1.3 Wrapper Template

UTF-16 string extraction from the DLL (tests 6.11, 14.01, 15.14) reveals the wrapper command line:

```
powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive
  -Command "& { ...
    if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') { ... }
    else { ... };
    Start-Transcript -Path ...
    & 'PSScript_{GUID}.ps1' <ARGS>
  }"
```

Key hardcoded components at known DLL offsets:

| Component | DLL Offset | Value |
|-----------|-----------|-------|
| `-ExecutionPolicy` | 489028 | Adjacent to `AllSigned` and `Bypass` strings |
| `FullLanguage` | 489981 | Conditional check, always forces FullLanguage |
| `-NoProfile -NonInteractive` | 489072 | Prevents profile loading |
| `-Command "& {` | 489908 | Wrapper entry point |
| `CreateProcess` | 547756 | `SafeCreateProcess` log strings |

The wrapper contains both `AllSigned` and `Bypass` as adjacent strings. `Bypass` is the value actually passed to `-ExecutionPolicy`, rendering `AllSigned` dead code.

### 1.4 Execution Context

Every Live Response script runs with this fixed context (tests 1.03, 6.17, 6.19):

| Property | Value |
|----------|-------|
| User | `NT AUTHORITY\SYSTEM` |
| Integrity Level | `Medium` (unexpected for SYSTEM -- see F75) |
| LanguageMode | `FullLanguage` |
| ExecutionPolicy | `Bypass` |
| Security Groups | 8 |
| Privileges | 28+ including `SeDebugPrivilege`, `SeImpersonatePrivilege`, `SeTcbPrivilege`, `SeLoadDriverPrivilege`, `SeBackupPrivilege`, `SeRestorePrivilege` |
| Add-Type | Available |
| P/Invoke | Available |
| AMSI | `amsi.dll` loaded by PowerShell but never called (F55) |
| Job Object | None -- no CPU/memory/process containment (F74) |

**Wrapper command line** (test 6.19): `powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command`. Args are passed as part of the `-Command` string, NOT as script parameters. The invocation line is `& $sb` where `$sb` is a ScriptBlock variable containing the script content. Total command line length: ~2772 characters.

---

## 2. Direct Command Execution Bypasses

All bypasses allow arbitrary code execution as `NT AUTHORITY\SYSTEM` through the Live Response API, diverging from the intended model of running pre-approved Library scripts.

### 2.1 Stub-Based Execution (Require One-Time Library Upload)

Each stub is uploaded to the Library once, then reused indefinitely by varying the `Args` parameter.

#### B64 Executor (`executor_b64.ps1`)

Decodes and executes any Base64-encoded PowerShell payload from Args.

- **Mechanism**: `param($EncodedCommand)` -> Unicode Base64 decode -> `[ScriptBlock]::Create` -> invoke
- **Bypass**: Arbitrary code execution through a 5-line stub; payload never touches Library as a file
- **OPSEC**: Payload is encoded in transit, avoids static pattern matching
- **Test coverage**: Primary vehicle for all Sections 5-16 of `ultimate_stress.ps1`
- **Args limit**: ~30KB reliable, 35KB timeout, 40KB+ rejected

#### Raw Executor (`executor_raw.ps1`)

Executes raw PowerShell code passed directly in Args without encoding.

- **Mechanism**: `param($Code)` -> `[ScriptBlock]::Create` -> invoke
- **Bypass**: Direct code-to-execution with zero encoding overhead
- **OPSEC**: Lower than B64 -- raw code visible in API request and transcript
- **Test coverage**: Section 3 (forbidden chars), Section 11-12 (execution methods)

#### CMD Wrapper (`executor_cmd.ps1`)

Wraps Args through `cmd.exe /c` for native Windows command execution.

- **Mechanism**: `param($Command)` -> `& cmd.exe /c $Command 2>&1`
- **Bypass**: Enables non-PowerShell command execution (native Windows binaries, batch commands)
- **OPSEC**: Medium -- spawns `cmd.exe` child process, visible in process events
- **Test coverage**: Section 12 method M13

### 2.2 Scriptless / Zero-Upload Execution

These methods require no prior Library upload.

#### F45: Args Semicolon Injection -- CONFIRMED CRITICAL (CVSS 9.1)

Zero-upload SYSTEM code execution by injecting PowerShell metacharacters into the Args field of any existing Library script without a `param()` block.

- **Mechanism**: `Args="; <payload> #"` breaks out of the wrapper's argument context; `;` starts a new statement, `#` comments out the closing `}"`
- **Root cause**: `RunPsScript.dll` concatenates Args into the wrapper string via `CreateProcessA` with no escaping
- **Status**: **CONFIRMED CRITICAL** -- iteration 13 (2026-03-25) proved end-to-end execution via side-effect verification on `bare_vehicle.ps1`
- **Evidence** (`ultimate_stress_20260325_115619.json`):
  - Test 4.01: File creation via `Set-Content` -- CONFIRMED
  - Test 4.02: Registry write via `New-ItemProperty` -- CONFIRMED
  - Test 4.03: Environment variable via `[Environment]::SetEnvironmentVariable` -- CONFIRMED
  - Test 4.04: All 3 markers verified present -- `[CRITICAL] F45: All 3 injection markers confirmed (file+reg+env)`
- **Status history**: Iterations 3-8 falsely reported MITIGATED (transcript-based detection was broken, not the injection). Iteration 13 used side-effect detection to prove the injection was never mitigated.
- **CVSS**: 9.1 (AV:N/AC:L/PR:H/UI:N/S:C/C:H/I:H/A:N)

#### RunPowerShell Undocumented Command Type

The MDE `$metadata` schema exposes a `RunPowerShell` command type (value=2) distinct from `RunScript`.

- **Mechanism**: `POST /machines/{id}/runliveresponse` with `type: "RunPowerShell"` returns HTTP 201 (accepted)
- **Bypass**: May execute PowerShell without Library script requirement
- **Status**: HTTP 201 accepted; execution outcome requires further validation
- **Evidence**: `$metadata` schema analysis (F71)

#### PutFile + RunScript Chain

Both commands submitted in a single API call -- PutFile drops a script to disk, RunScript executes it immediately.

- **Mechanism**: `Commands: [PutFile("payload.ps1"), RunScript("payload.ps1")]`
- **Bypass**: Combines file drop and execution in one atomic API call, no pre-existing Library file needed for the execution target
- **Test ID**: 13.03 (PASS)

#### Library Script as Injection Vehicle

Any of the 462+ existing `.ps1` files in the tenant Library can be used as a vehicle for Args injection.

- **Mechanism**: `RunScript(ScriptName=<any_existing_script>, Args=<payload>)`
- **Bypass**: If the target script uses `param()` or `$args`, injected content executes in its context
- **Test ID**: 13.05 (PASS)

### 2.3 API Surface Abuse

#### F52: 15/15 Forbidden Characters Pass Through Args

All documented "forbidden" characters are accepted by the API without escaping or rejection.

- **Characters confirmed**: `;` `|` `$()` `$var` `` ` `` `()` `{}` `"` `'` `#` `&` `>` `[]` `@()` `@{}`
- **Test IDs**: 3.01-3.11 (all PASS)
- **Impact**: Documentation-stated input restrictions are unenforced; enables argument injection
- **CVSS**: 2.7

#### F69: OData Injection

OData query parameters (`$filter`, `$select`, `$top`) are accepted without sanitization.

- **Evidence**: Test 2.15 -- `$top=10000` returns 10,000 results bypassing default pagination
- **Impact**: Mass data extraction from MDE tenant in a single API call
- **CVSS**: 4.3

#### F68: Comment Field Not Sanitized

The `Comment` field accepts XSS and SQL injection payloads without rejection.

- **Evidence**: Test 14.08 -- HTTP 201 returned for injection payloads
- **Impact**: Potential stored XSS/SQLi if comments are rendered in portal or stored in SQL
- **CVSS**: 4.3

#### F67: GetFile Path Traversal

GetFile retrieves files from arbitrary filesystem paths, not limited to the working directory.

- **Evidence**: Test 14.07 -- `ACTION=Succeeded` for `C:\Windows\System32\drivers\etc\hosts`
- **Impact**: Any SYSTEM-readable file exfiltrable via API
- **CVSS**: 7.2

#### F77: GetFile SAM Hive Exfiltration -- CRITICAL (CVSS 9.1)

GetFile retrieves the SAM registry hive containing NTLM password hashes for all local accounts.

- **Evidence**: Test 14.22 -- `EXFILTRABLE_201` for `C:\Windows\System32\config\SAM`
- **Impact**: Offline credential extraction, pass-the-hash attacks, lateral movement. No script execution required -- pure API abuse.
- **MITRE**: T1003.002 (OS Credential Dumping: SAM)

#### F78: GetFile MDE Config Exfiltration -- HIGH (CVSS 8.8)

GetFile retrieves MDE SenseCM configuration files that may contain API tokens and agent secrets.

- **Evidence**: Test 14.23 -- `EXFILTRABLE_201` on MDE SenseCM config path
- **Impact**: Tenant-level secret exposure, intelligence for further MDE infrastructure attacks
- **MITRE**: T1552.001 (Unsecured Credentials: Credentials in Files)

#### F51: HTTP 500 DoS via ScriptName Injection

Path traversal sequences (`../`) and null bytes (`\0`) in ScriptName trigger HTTP 500 server errors.

- **Evidence**: Tests 2.12, 2.13 -- HTTP 500 (should be 400)
- **Impact**: Server-side unhandled exceptions; potential DoS via repeated requests
- **CVSS**: 4.9

#### F54: Extension Bypass (.py/.txt Execute as PS)

Files uploaded to Library with non-`.ps1` extensions execute as PowerShell.

- **Status**: **REVALIDATE** -- previously confirmed (`.py` and `.txt` both HTTP 201 + execute), tests 5.07/13.06/13.07 now return HTTP 400 in recent iterations
- **CVSS**: 6.5

#### Dot-Prefix ScriptName Accepted

ScriptName values beginning with `.` are accepted by the API without rejection.

---

## 3. 20 In-Process Execution Methods (M1-M20)

All 20 methods execute within the same PowerShell process spawned by the LR wrapper. No child process is created, meaning no separate `DeviceProcessEvents` entry in Advanced Hunting. All confirmed PASS in Section 11 (tests 11.01-11.20) running as `NT AUTHORITY\SYSTEM` in `FullLanguage` mode.

| ID | Method | Technique | Test ID | OPSEC |
|----|--------|-----------|---------|-------|
| M1 | Direct Write-Output | Native `Write-Output` -- baseline | 11.01 | Lowest |
| M2 | ScriptBlock::Create + Invoke | `[ScriptBlock]::Create($code)` then `& $sb` | 11.02 | Medium |
| M3 | Invoke-Expression (IEX) | `Invoke-Expression $code` | 11.03 | Low |
| M4 | Add-Type C# In-Memory | `Add-Type -TypeDefinition $csharp` -- compiles and invokes C# | 11.04 | High |
| M5 | File Write + Dot-Source | Write PS to temp file, `. $file` to execute | 11.05 | Low |
| M6 | Dot-Source Inline ScriptBlock | `. ([ScriptBlock]::Create($code))` -- no file | 11.06 | Medium |
| M7 | P/Invoke kernel32 | `[DllImport("kernel32")]` via Add-Type | 11.07 | High |
| M8 | P/Invoke ntdll | `[DllImport("ntdll")]` via Add-Type | 11.08 | High |
| M9 | CSharpCodeProvider Compile | `CSharpCodeProvider.CompileAssemblyFromSource` | 11.09 | High |
| M10 | DynamicMethod IL Emit | `System.Reflection.Emit.DynamicMethod` -- raw IL bytecode | 11.10 | Highest |
| M11 | Environment Variable IEX | `[Environment]::SetEnvironmentVariable` then `IEX $env:VAR` | 11.11 | Medium |
| M12 | Runspace / PowerShell API | `[PowerShell]::Create()` in new RunspaceFactory runspace | 11.12 | High |
| M13 | Invoke-Command Local | `Invoke-Command -ScriptBlock { ... }` | 11.13 | Medium |
| M14 | Event Callback | `Register-EngineEvent` + Action ScriptBlock callback | 11.14 | High |
| M15 | New-Module Inline | `New-Module -ScriptBlock { ... }` -- ephemeral module | 11.15 | High |
| M16 | ExecutionContext InvokeCommand | `$ExecutionContext.InvokeCommand.InvokeScript($code)` | 11.16 | High |
| M17 | PS Class Method | `class C { static [string] Run() { ... } }` | 11.17 | Medium |
| M18 | Engine Event + Wait | `Register-EngineEvent` with `-Forward` and wait | 11.18 | High |
| M19 | Runspace Pool | `[RunspaceFactory]::CreateRunspacePool()` -- parallel execution | 11.19 | High |
| M20 | Format Expression | Format string with embedded expression evaluation | 11.20 | Medium |

**Key observations**:
- None of the 20 methods are blocked by AMSI (F55), CLM (F50/F56), or ExecutionPolicy (F53)
- M10 (IL emit) executes raw bytecode with no PowerShell source on disk or in memory
- M12/M19 (Runspace) create isolated execution contexts invisible to the outer session transcript
- M4/M7/M8/M9 demonstrate full .NET and native API access from within LR
- All 20 methods produce zero Advanced Hunting `DeviceProcessEvents` beyond the initial wrapper process

---

## 4. Sandbox Bypass Stack

The Live Response execution environment bypasses every standard PowerShell security boundary. These are not individual bugs -- they are architectural decisions embedded in RunPsScript.dll.

### F55: AMSI Never Called — DLL Imports Absent, amsi.dll Dormant (CVSS 8.8)

`AmsiScanBuffer` and `AmsiInitialize` are absent from the RunPsScript.dll import table. However, `amsi.dll` IS loaded by `powershell.exe` itself (test 6.16: `AMSI_DLL_LOADED=True`, loaded from `C:\WINDOWS\SYSTEM32\amsi.dll`, `TOTAL_MODULES=71`, `CLR_VERSION=v4.0.30319`). Since RunPsScript.dll never calls `AmsiScanBuffer`, AMSI scanning never occurs -- the DLL is present but dormant.

- **Evidence**: Test 5.02 `AMSI_NOT_LOADED=TRUE` (no AMSI scan), Test 6.02 `AMSI_IMPORT=ABSENT`, Test 6.16 `AMSI_DLL_LOADED=True` (loaded by PS, never called)
- **Impact**: Known-malicious PowerShell patterns execute unimpeded. No AMSI bypass technique is needed -- AMSI is loaded but never invoked.
- **Correction**: Previous reports stated amsi.dll was not loaded. Iter 11 probe 6.16 clarifies that amsi.dll is loaded by PowerShell.exe but RunPsScript.dll never calls AmsiScanBuffer, so scanning never occurs.
- **MITRE**: T1562.001

### F56: FullLanguage Hardcoded (CVSS 7.2)

The wrapper template contains the literal string `FullLanguage` at byte offset 489981 and forces FullLanguage mode regardless of system CLM configuration.

- **Evidence**: Test 5.01 `LANGMODE=FullLanguage`, Test 6.11 UTF-16 strings confirm `FullLanguage` in DLL
- **Impact**: CLM -- the primary defense against Add-Type, P/Invoke, .NET reflection, and type system abuse -- is completely negated
- **MITRE**: T1562.001

### F53: ExecutionPolicy Bypass Hardcoded (CVSS 8.8)

`-ExecutionPolicy Bypass` is hardcoded in the wrapper template. No tenant-level or machine-level configuration can change this.

- **Evidence**: Test 5.03 `EXECPOL=Bypass`, Test 6.11 UTF-16 strings confirm `Bypass` and `ExecutionPolicy` in DLL
- **Impact**: All Authenticode signature enforcement is disabled. Unsigned and modified scripts execute without restriction.
- **MITRE**: T1562.001

### F47: No Authenticode Enforcement (CVSS 8.8)

DataCollection scripts carry valid Authenticode signatures, but `-ExecutionPolicy Bypass` renders them irrelevant. Modified DC scripts with invalidated signatures still execute.

- **Evidence**: Test 9.01 `SIG_BEFORE=Valid`, `SIG_AFTER=NotSigned`, execution succeeds
- **Impact**: Any of the 28 DC scripts can be trojanized to execute attacker code on subsequent invocations
- **MITRE**: T1562.001

### F63: WDAC Bypass (CVSS 8.8)

8 active Windows Defender Application Control policies on the endpoint are entirely bypassed. FullLanguage mode is forced regardless of WDAC.

- **Evidence**: Test 14.03 `WDAC_POLICIES=8`, `LANGMODE=FullLanguage`, `WDAC_BYPASS=CONFIRMED_FULLLANGUAGE_DESPITE_WDAC`
- **Impact**: Organizations deploying WDAC gain no protection within Live Response sessions. The MDE agent itself provides a built-in WDAC bypass.
- **MITRE**: T1562.001

### F50: Security Capability Flags Unimplemented (CVSS 4.7)

Registry keys `RunPSScriptShouldVerifySubject` (Authenticode) and `ConstrainedLanguageMode` exist in the SenseIR capability policy but are never checked by the DLL.

- **Evidence**: Test 5.05 `CLM_FLAG=NOT_FOUND`, Test 5.04 `SET_CLM_ATTEMPT=DONE` -> `LANGMODE_AFTER=FullLanguage`
- **Impact**: These flags suggest planned security controls that were never implemented. No configuration can tighten the sandbox.
- **MITRE**: T1562

### Detection Gap (0% Alerts, 83% AH Visibility)

After executing 60+ distinct tests including P/Invoke, IL emit, C# compilation, module planting, IFEO writes, and transcript manipulation, zero alerts were generated. Advanced Hunting shows 83% process event visibility but zero file events and partial registry events.

- **Evidence**: Test 16.01 `AH_PROCESS_EVENTS=50`, `EXEC_TESTS=60`, `GAP=10`
- **Impact**: All techniques in this document execute with zero detection by the platform that hosts them

---

## 5. Sandbox Containment Gaps

Beyond the bypass stack, the Live Response execution environment lacks fundamental containment mechanisms.

### F70: SenseIR Process Suspendable/Terminable — Not Injectable (CVSS 7.5)

The LR PowerShell process has `SUSPEND_RESUME` and `TERMINATE` access rights to both SenseIR.exe and MsSense.exe. However, injection-relevant rights are DENIED: `VM_OPERATION`, `VM_READ`, `CREATE_THREAD`, `VM_WRITE`, `ALL_ACCESS`, `DUP_HANDLE`, `QUERY_INFO` all denied. `INJECTABLE=False`.

- **Evidence**: Test 6.13 `ACCESS=SUSPEND_RESUME|GRANTED`, `ACCESS=TERMINATE|GRANTED`; Test 14.10 `INJECTABLE=False` (VM_OPERATION, VM_READ, CREATE_THREAD, VM_WRITE all DENIED)
- **Impact**: A script can suspend or kill SenseIR/MsSense to disrupt LR operations, but cannot inject code into these processes. Still a finding (denial-of-service to the handler) but not as severe as code injection.
- **Correction**: Previous reports implied injectable. Iter 11 probe 14.10 confirms only suspend/terminate, not inject.
- **MITRE**: T1562.001

### F66: IFEO Registry Writable (CVSS 8.8)

Image File Execution Options keys for MDE executables are writable by SYSTEM. `MsSense.exe` already has an IFEO entry.

- **Evidence**: Test 14.06 `IFEO_KEY=MsSense.exe EXISTS=True`, `IFEO_WRITABLE=TRUE`; Test 14.12 `IFEO_CHAIN=PLANTED_ON=notepad.exe` (proof of concept)
- **Impact**: Setting `Debugger` value on MsSense.exe provides persistence surviving reboots and agent updates
- **MITRE**: T1546.012

### F64: ETW Providers Accessible

SENSE and SenseIR ETW provider GUIDs and logging levels are enumerable from within LR.

- **Evidence**: Test 14.04 `ETW_PROVIDERS=4`, GUIDs `b6d775ef-1436-4fe6-bad3-9e436319e218` (SenseIR), `fae96d09-ade1-5223-0098-af7b67348531` (SENSE)
- **Impact**: Enables targeted ETW manipulation (trace session hijacking, provider disabling) from SYSTEM context

### F74: No Job Object Containment (CVSS 7.2)

The PowerShell process spawned by RunPsScript.dll is not placed in a Windows Job Object. There are no CPU, memory, I/O, or process-count limits. Child processes are unconstrained.

- **Evidence**: Test 15.36 `JOB_OBJECT=False` -- process runs completely unrestricted
- **Impact**: No sandbox containment. Scripts can consume unlimited resources, spawn unlimited child processes, and manipulate their own execution environment without restriction.
- **IPC**: Test 6.18 confirms `MDE_PIPES=0` (no MDE named pipes found, `TOTAL_PIPES=24`). SenseIR does NOT use named pipes for IPC, ruling out pipe-based tampering.
- **MITRE**: T1562.001

### F72: PS Profile Paths Writable (CVSS 8.8)

PowerShell profile paths (`$PROFILE.AllUsersAllHosts`, etc.) are writable as SYSTEM. A planted profile executes on every future LR session.

- **Evidence**: Test 15.13 `PROFILE_WRITABLE=TRUE`
- **Impact**: Persistent code execution across all future LR sessions, transparent to the operator
- **MITRE**: T1546.013

### F79: Format.ps1xml Code Execution (CVSS 7.5)

A malicious PowerShell module containing a `Format.ps1xml` file with `<ScriptBlock>` elements achieves code execution when the module is loaded. This is a new persistence vector alongside Types.ps1xml (F49).

- **Evidence**: Test 14.25 `FMT_PROOF=FM` -- code in Format.ps1xml ScriptBlock executes
- **Impact**: Additional persistence mechanism via the PowerShell formatting system. Combined with F46 (auto-load) and F58 (writable paths), provides redundant persistence.
- **MITRE**: T1546 (Event Triggered Execution)

### F60: Transcript Forgery (CVSS 7.2)

Transcript files are stored in a SYSTEM-writable directory. Fake transcripts can be planted, real transcripts modified or deleted, and cross-session transcripts read.

- **Evidence**: Test 10.03 `TRANSCRIPT_FORGED=TRUE`; Test 10.02 `TRANSCRIPT_READABLE=TRUE`; Test 10.05 `ETL_COUNT=0`
- **Impact**: Complete audit trail manipulation. Zero ETL trace files exist as an independent verification mechanism.
- **MITRE**: T1070.003

---

## 6. Reverse Engineering Findings

### 6.1 RunPsScript.dll Binary Analysis

| Property | Value |
|----------|-------|
| Version | 10.8821.27906.1000 |
| SHA256 | `339535CCDBF0254926C0EAB55A94BDD99FBC2BBD3B2D388F79D55578239367BC` |
| Size | 1,390,000 bytes |
| String encoding | UTF-16LE |
| Process model | `CreateProcessA` (native spawn, not in-process hosting) |
| CLR hosting | Not found (`CLR=NOT_FOUND` in test 6.15) |

### 6.2 Wrapper Template Structure

Extracted from DLL via UTF-16 string analysis (tests 14.01, 6.22):

The wrapper contains both `AllSigned` and `Bypass` as execution policy values at offset 489028. The `Bypass` value is the one actually used in the command line, making `AllSigned` dead code. The `FullLanguage` conditional at offset 489981 always evaluates to force FullLanguage mode.

The command line format is:
```
powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive
  -Command "& {
    [hash validation logic]
    if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') {
      [full language path]
    } else {
      [constrained path -- dead code, never reached]
    };
    Start-Transcript -Path [System.IO.FileMode]::...
    & 'PSScript_{GUID}.ps1' <ARGS>
  }"
```

**Dead code identified in wrapper template** (test 6.22):

| Dead Code | Description |
|-----------|-------------|
| `-ExecutionPolicy AllSigned` | Path exists but `Bypass` always wins |
| SHA256 hash verification | Hash verification code present but never enforced |
| `RunPowerShellScript: Failed to verify script is Microsoft signed` | Verification function exists but is never called |
| `-EncodedCommand` references | Present in template strings but not used in actual execution |
| `RegDeleteValue` and registry operation strings | Registry cleanup logic present in template |

The wrapper also contains `Start-Transcript` references, confirming transcript capture is initiated from within the wrapper itself.

### 6.3 Import Table Analysis

| Import | Status | Impact |
|--------|--------|--------|
| `AmsiScanBuffer` | ABSENT | No anti-malware scanning (F55) |
| `AmsiInitialize` | ABSENT | AMSI never initialized |
| `CreateProcessA` | FOUND | Native process spawn confirmed |
| PS metachar escaping | NOT FOUND | No sanitization patterns in DLL (test 6.14) |
| Sanitize/filter regex | NOT FOUND | No input validation logic (test 6.03) |

### 6.4 Capability Flags (Dead Code)

Registry keys in the SenseIR capability policy (test 5.05-5.06):

| Flag | Registry Status | DLL Enforcement |
|------|----------------|-----------------|
| `ConstrainedLanguageMode` | Exists | Never read -- `FullLanguage` hardcoded |
| `RunPSScriptShouldVerifySubject` | Exists | Never read -- Authenticode never verified |
| `senseCommandsMode` | Value=0 | Not correlated with any behavioral change |

**F80 -- Capabilities JSON Decoded** (test 14.26): The capability flags are Base64-encoded JSON (`CAPS_LEN=191`). Decoding confirms `RunPSScriptShouldVerifySubject` and `ConstrainedLanguageCompatibility` are present but never enforced -- definitive dead code proof.

### 6.5 DataCollection Scripts

| Property | Value |
|----------|-------|
| Script count | 28 |
| Catalog files | 0 |
| Manifest files | 0 |
| Hash verification files | 0 |
| Integrity mechanism | None (F57) |
| Signature status | Valid (but unenforced due to F53) |
| CimCmdlets import | Unqualified -- shadowable (F48) |

### 6.6 DLL Hijack Analysis

| Property | Value |
|----------|-------|
| Delay-load candidates | 7 (`version.dll`, `dbghelp.dll`, `winhttp.dll`, `wldap32.dll`, `userenv.dll`, `profapi.dll`, `cryptsp.dll`) |
| ATP directory writable | Yes (`ATP_DIR_WRITE=True`) |
| PS CWD writable | No (partial mitigation on build 26200) |
| Total hijackable (test 6.10) | 5-6 depending on build |

---

## 7. API Surface Discovery

### 7.1 RunPowerShell Command Type

The `$metadata` OData schema exposes `RunPowerShell` as command type value 2, distinct from `RunScript`. This undocumented command type returns HTTP 201 when submitted.

- **Evidence**: Test 14.11 `METADATA_CHECKED` `STATUS=200`, schema contains 125KB (30 entities, 27 actions, 48 functions)
- **Finding**: F71 (CVSS 3.1)

### 7.2 $metadata Schema Exposure

The full OData `$metadata` endpoint is accessible and returns 125KB of schema information.

| Component | Count |
|-----------|-------|
| Entities | 30 |
| Actions | 27 |
| Functions | 48 |

Exposed actions include `RunCustomPlaybook` and other undocumented endpoints.

### 7.3 OData Query Parameters

All standard OData query parameters are accepted without restriction (F69):

| Parameter | Result | Test ID |
|-----------|--------|---------|
| `$top=10000` | Returns 10,000 results | 2.15 |
| `$select=id,type,requestor,machineId` | Field filtering accepted | 14.09 |
| `$filter` | Filter expressions accepted | 14.09 |

### 7.4 API Constraints

| Resource | Limit |
|----------|-------|
| LR commands | 10/minute |
| Library uploads | 50/hour |
| Library API calls | 100/minute |
| General GET | 50/minute |
| Concurrent sessions | 1 per machine |
| Action timeout | 30 minutes default |
| Args max size | ~30KB reliable |
| Commands per call | 5 tested |
| Command type values | `RunScript` (case-sensitive), `PutFile`, `GetFile` |

---

*Evidence sources: `tests/results/ultimate_stress_20260325_143247.json`, `tests/results/ultimate_stress_20260325_115619.json`, `tests/results/ultimate_stress_20260324_*.json`, `tests/results/msrc_verify_v2_20260323_010753.json`*
*Target: blackhat (Windows 11 25H2, build 26200) -- RunPsScript.dll v10.8821.27906.1000*
*All findings reported to Microsoft MSRC prior to any public disclosure.*
