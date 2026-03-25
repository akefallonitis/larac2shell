# Lessons Learned — MDE Live Response Security Research

## Iteration Timeline

### Iterations 1-3: Foundation
- Built canonical harness (ultimate_stress.ps1)
- Established 15 wrapper execution methods → expanded to 23 → refined to 20 in-process
- Removed indirect methods (outside SenseIR tree — out of scope)
- First F45-F60 findings confirmed

### Iteration 4: API Discovery
- $metadata endpoint discovered (120KB schema, 30 entities, 27 actions)
- RunPowerShell undocumented command type found (value=2)
- OData injection confirmed ($filter/$select/$top, 10K results)
- CRITICAL: Removed OffBoard/Isolate/Restrict tests (out of scope — legitimate admin functions)

### Iteration 5-7: Resilience + Retry
- Added retry mechanism for Cancelled/Failed actions
- Machine intermittently unresponsive → added 60s delays
- Token refresh logic improved

### Iteration 8: Validator Fixes
- Fixed truncated output matching (validators too strict for 200-char window)
- 143/165 PASS — best run at the time
- F45 appeared mitigated (all Section 4 FAIL)

### Iteration 9: Expanded Scriptless
- Added PutFile/GetFile traversal tests
- Cross-session transcript enumeration
- BOM/null byte library upload tests
- 10x RunScript batch test

### Iteration 10: RunPowerShell Breakthrough
- CRITICAL: RunPowerShell command type CONFIRMED executing code via Library vehicle
- Assembly.Load (M21) confirmed — reflective loading works
- 21/22 execution methods
- Args abuse expanded: hashtable, here-string, pipeline, try/catch, double-B64, multi-stmt ALL PASS
- 10x batch accepted
- Job Object = False (no sandbox containment)
- Defender config readable from LR

### Iteration 11: Deep RE Probes
- 7 new RE probes (6.16-6.22) all PASS
- AMSI CORRECTION: amsi.dll IS loaded by PowerShell.exe but RunPsScript.dll never calls AmsiScanBuffer — AMSI dormant
- Token: SYSTEM with Medium integrity (unexpected), all security privileges enabled
- Named pipes: 0 MDE pipes found (SenseIR uses different IPC)
- Wrapper command line: 2772 chars, -ExecutionPolicy Bypass -NoProfile -NonInteractive -Command
- SenseIR: SUSPEND/TERMINATE granted but NOT injectable (VM_WRITE denied — PPL working)
- Wrapper template: Contains dead code (AllSigned path, SHA256 verify, signing check — all present but never enforced)
- SenseIR.exe imports: WINTRUST.dll (Authenticode capability exists), no AMSI, WLDP (lockdown policy)

### Iteration 12: Confirmation + Stability
- 185 tests, all findings confirmed, zero regressions
- F45 diagnostic 4.09 consistently shows ACTION=Succeeded with semicolons
- Brace breakout (15.21b) confirmed: WRAPPER_BREAKOUT=TRUE

### Iteration 13: F45 BREAKTHROUGH
- CRITICAL: F45 ALL 3 side-effect injection markers CONFIRMED
  - File: C:\Windows\Temp\f45_proof_01.txt written with F45_INJECTED=$(whoami)
  - Registry: HKLM:\SOFTWARE\F45_REG_PROOF written
  - Environment: F45_ENV_PROOF machine-level var set
- Previous "mitigated" assessment was WRONG — our DETECTION METHOD was broken (transcript-based), not the injection
- The fix: side-effect detection (file/registry/env write + separate verify action)
- F45 upgraded back to CRITICAL 9.1

### Iteration 14: Expansion Targets Confirmed
- F77 CRITICAL: GetFile SAM hive exfiltration -- HTTP 201 on `C:\Windows\System32\config\SAM` (NTLM hash extraction via pure API abuse)
- F78 HIGH: GetFile MDE config exfiltration -- HTTP 201 on SenseCM config (potential API tokens/tenant secrets)
- F46 UPGRADED: Cross-session persistence CONFIRMED with proof
  - Test 14.20: Module planted in PSModulePath (`PLANTED=Wind`)
  - Test 14.21: Module fires in SEPARATE LR action (`CROSS_PROOF=` contains evidence)
  - Proves any future LR session on the machine is compromised
- F79 HIGH: Format.ps1xml code execution -- `FMT_PROOF=FM` marker confirms ScriptBlock in Format.ps1xml executes (new persistence vector alongside F49 Types.ps1xml)
- F80 INFO: Capabilities JSON decoded -- `CAPS_LEN=191`, confirms RunPSScriptShouldVerifySubject + CLM flags are dead code
- PutFile DC traversal BLOCKED (14.24) -- API rejects path traversal on PutFile (unlike GetFile)
- HTTP 500 on alternate PutFile path (15.29b) -- DoS finding

## Key Architectural Insights

### Why F45 Works
1. bare_vehicle.ps1 has NO param() block
2. API passes Args to DLL without sanitization (F52: 19/19 chars pass)
3. DLL concatenates Args into wrapper's -Command string via CreateProcessA
4. Semicolons create new PS statements within the -Command context
5. Injected code runs BEFORE the script's own content (or after, depending on wrapper structure)
6. Output goes to wrapper transcript (not API response) — that's why transcript-based detection failed

### Why RunPowerShell Works
1. $metadata reveals RunPowerShell as command type value=2
2. API accepts it with HTTP 201
3. It uses the same Library vehicle mechanism as RunScript
4. But it's an UNDOCUMENTED command type — not in any public API documentation
5. Enables execution via a separate code path that may have different validation

### Why All Sandbox Controls Are Dead Code
1. RunPsScript.dll contains strings for AllSigned, SHA256 verify, CLM, signing check
2. Registry contains ConstrainedLanguageMode and RunPSScriptShouldVerifySubject capabilities
3. WINTRUST.dll is imported by SenseIR.exe (Authenticode capability)
4. BUT: Wrapper hardcodes -ExecutionPolicy Bypass and FullLanguage
5. The verification functions exist in the DLL but are never called at runtime
6. Result: The security infrastructure is built but the switches are all OFF

### Detection Gap Root Cause
1. LR executions run under SenseIR.exe as parent
2. MDE treats its own child processes as "trusted" — no alerts generated
3. Advanced Hunting captures process events (~78-82%) but NO file/registry events
4. Zero alerts across 13 iterations of testing (0/65 execution tests)

## What Didn't Work (and Why)
- Transcript-based F45 detection: Output goes to wrapper transcript, not API response
- Extension bypass (.py/.txt): Was 201 in early iterations, now consistently 400 (patched?)
- ScriptName with absolute paths: Consistently 400
- UNC paths in ScriptName: 400
- EncodedCommand via Args: 400 (API level block)
- RunPowerShell with inline code (no Library script): 400
- Process injection into SenseIR: PPL prevents VM_WRITE/CREATE_THREAD despite SYSTEM token

## Attack Chain Summary

### Chain 1: Zero-Upload Code Execution (F45)
```
Attacker with LR API access -> bare_vehicle.ps1 (or any no-param script)
  -> Args: '; <arbitrary code> #'
  -> Code executes as SYSTEM
  -> Zero upload, zero Library modification needed
  -> 0% alert rate
```

### Chain 2: Sandbox Bypass Stack
```
No AMSI (F55) + FullLanguage (F56) + Bypass EP (F53) + No Signing (F47)
  -> Any code runs unrestricted
  -> WDAC bypassed (F63)
  -> No Job Object containment (F74)
  -> Can suspend SenseIR monitor (F70)
```

### Chain 3: Persistent Backdoor via Library
```
PSModulePath writable (F58) -> plant module
  -> CimCmdlets shadow (F48) OR Types.ps1xml (F49) OR Format.ps1xml (F79)
  -> Auto-fires on next LR session (F46 -- CROSS-SESSION CONFIRMED iter 14)
  -> DC scripts overwritable (F47) with zero integrity (F57)
  -> Transcript forgery covers tracks (F60)
```

### Chain 4: API Intelligence Gathering + Credential Theft
```
$metadata (120KB schema) -> enumerate all endpoints
  -> OData injection (F69) -> 10K machine actions
  -> GetFile traversal (F67) -> read any file on target
  -> GetFile SAM hive (F77) -> NTLM hash exfiltration (CRITICAL)
  -> GetFile MDE config (F78) -> API tokens / tenant secrets
  -> Comment injection (F68) -> stored XSS in portal
  -> RunPowerShell (undocumented) -> alternate execution path
```

## Next Research Directions
- ~~Cross-session persistence verification (14.20-14.21)~~ -- DONE (F46 upgraded, cross-session proof confirmed)
- ~~GetFile on SAM/DPAPI/MDE config (14.22-14.23)~~ -- DONE (F77 CRITICAL, F78 HIGH)
- ~~PutFile path traversal to DC directory (14.24)~~ -- DONE (BLOCKED by API)
- ~~Format.ps1xml code execution (14.25)~~ -- DONE (F79 confirmed)
- ~~Capabilities base64 decode (14.26)~~ -- DONE (F80 confirmed dead code)
- Cross-build validation (ws2/ws4/fs1)
- F45 on OTHER no-param Library scripts (not just bare_vehicle)
- GetFile on DPAPI master keys, SECURITY hive, certificate stores
- WDAC user-mode code integrity bypass (F63 expansion)
- ETW trace session hijacking from within LR (F64 expansion)
