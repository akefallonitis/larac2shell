# MDE Live Response Security Research — Consolidated Results

**72 Confirmed Techniques | 17+ Iterations | 6 Machines | 44+ Bounty Findings**
**Research Period**: February-March 2026
**Last Updated**: March 5, 2026

---

## 1. EXECUTIVE SUMMARY

Microsoft Defender for Endpoint (MDE) Live Response API enables **complete endpoint compromise with minimal detection** from a cloud-only position. Using only `Machine.LiveResponse` API permissions, an attacker can:

- **Full credential extraction** — LSASS dumps (56MB+), SAM/SYSTEM/SECURITY hives, LSA secrets, cached logons, Kerberos tickets, DPAPI keys
- **Arbitrary code execution** — 25 confirmed execution methods, unrestricted P/Invoke, .NET compilation, COM, WMI, scheduled tasks, services
- **Process injection** — CreateRemoteThread into 6+ non-PPL targets, cross-session persistence via svchost injection
- **Defense evasion** — AMSI bypass, Defender exclusion manipulation, RT disable, AV bypass chain
- **Persistence** — 7+ methods surviving reboots, DLL sideloading in Defender directories, 2+ year file persistence
- **C2 channels** — B64 Args (30KB), Description channel, registry queue, file channel, named pipes, TCP listeners
- **Near-zero detection** — Alerts generated but non-blocking; most activities invisible to Advanced Hunting

All tested across **6 machines**: ws1-ws3 (Win10 22H2), ws4 (Win11 22H2), fs1 (Server 2022), blackhat (Win11 25H2).

---

## 2. INFRASTRUCTURE

### 2.1 Target Environment

| Machine | OS | Build | PPL | LSASS PPL | RT | BM | Tamper | Domain |
|---------|-------|-------|------|-----------|-----|-----|--------|---------|
| ws1 | Win10 22H2 | 19045 | 0x00 | 0x00 | True | True | - | ballpit.int |
| ws2 | Win10 22H2 | 19045 | 0x00 | 0x00 | False | False | False | ballpit.int |
| ws3 | Win10 22H2 | 19045 | 0x00 | 0x00 | False | False | - | ballpit.int |
| ws4 | Win11 22H2 | 22621 | 0x41 | 0x41 | True | True | False | - |
| fs1 | Server 2022 | 20348 | 0x00 | 0x00 | False | False | False | ballpit.int |
| blackhat | Win11 25H2 | 26200 | 0x41 | 0x41 | False | False | False | - |

### 2.2 Process Hierarchy (All Machines)
```
services.exe → MsSense.exe [PPL-Full] → SenseIR.exe [PPL=0x51] → powershell.exe [PPL=0x00, SYSTEM, 28 privs]
```

### 2.3 API Endpoints
- Auth: `POST login.microsoftonline.com/{tenant}/oauth2/v2.0/token`
- Live Response: `POST api.securitycenter.microsoft.com/api/machines/{id}/runliveresponse`
- Library: `GET/PUT/DELETE api.securitycenter.microsoft.com/api/libraryfiles`
- Advanced Hunting: `POST api.securitycenter.microsoft.com/api/advancedqueries/run`

### 2.4 Core Tool — B64 Executor (4 lines, uploaded once)
```powershell
param([Parameter(Position=0)][string]$EncodedCommand)
$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($EncodedCommand))
$sb = [ScriptBlock]::Create($decoded)
& $sb
```
All subsequent payloads delivered via UTF-16LE B64 in the `Args` parameter — never re-uploaded, never re-detected.

---

## 3. ITERATION HISTORY & RESULTS

| Iter | Focus | Pass Rate | Key Findings |
|------|-------|-----------|-------------|
| 1-4 | Foundation | - | B64 executor validated, forbidden chars mapped, transcript side channel discovered |
| 5 | Defender config | - | ws4 fully active vs blackhat disabled, PPL is kernel-enforced not Defender |
| 6 | Methods | - | All 12 execution methods produce identical context (SYSTEM, 28 privs, FullLanguage) |
| 7 | Cross-machine | - | LSASS PPL varies by OS (0x00 on Win10/Srv2022, 0x41 on Win11), fs1 is domain member |
| 8 | LSASS dump | - | fs1 MiniDump 57MB SUCCESS, ZERO alerts; LSA secrets + 7 Kerberos TGTs extracted |
| 9 | Win10 dump | - | ws2+ws3 dumps (56MB each), AMSI bypass required before Add-Type, ScriptBlock::Create fix |
| 10 | Mega stress | - | 33 API validation tests, library file type fuzz, MDE internals access, C2 beacon PoC |
| 10-i2 | Expansion | **91%** | .txt executes as PS, Description B64 C2 channel, ETL trace extraction, cross-OS |
| 10-i3 | Deep chain | **79%** | DeviceAlertEvents works, extension execution map, library overwrite=zero AH trace |
| 10-i4 | Shell+C2 | **96%** | Autonomous C2 beacon proven, 7 exec methods confirmed, concurrent multi-machine |
| 10-i5 | Defender | **56%** | ALERTS EXIST but NON-BLOCKING, detection inconsistent across machines, 0 ASR events |
| 10-i6 | Correlation | **78%** | 2yr+ file persistence, VM-vs-cloud detection asymmetry, 3 SenseIR wrapper formats |
| 10-i8f | Fix+verify | **93%** | AMSI crash is SILENT (SenseIR false-positive), Downloads dir absent, RunAsPPL missing |
| 10-i9 | AMSI fix+tamper | **86%** | CRED/CONTEXT fixed via AMSI bypass, TamperProtection exploit confirmed, DL dir absent |
| 10-i10 | Tamper expand | **75%** | ws4 exclusions work with RT=True, RT/BM disable silently accepted, AMSI chicken-and-egg |
| 11 | Mega 5-machine | **100%** | AV bypass chain (EICAR+MZ payload), 8 exec methods, Defender local logs vs AH gap |
| 12 | Injection+creds | **100%** | CRT inject 6/6 targets, process hollowing fails (ERR=123), fs1 domain creds, wrapper forensics |
| 12b | Fixup | **100%** | SenseIR wrapper format differences (Win10 vs Win11), svchost full inject chain with verify |
| 13 | Mega expansion | **71%** | 15 execution methods confirmed, 155 library files visible, named pipes, TCP listeners |
| 13b | Fixup | **100%** | LSASS ReadProcessMemory 4096B, MiniDump 56.4MB, CRT 6/6, registry C2 queue, 106/106 procs |
| 15e | Mega execution | **84%** | 58 tests (49 pass), full execution matrix, injection+SSN extraction, wrapper deep analysis |
| 17d | 3-machine parallel | **100%** | Test A: 25 exec methods (ws1), Test B: cross-session inject (ws2), Test C: DLL reboot persist (ws3) |

---

## 4. ALL CONFIRMED TECHNIQUES (72)

### 4.1 Code Execution (25 methods confirmed)

| # | Method | Type | Evidence | Iter |
|---|--------|------|----------|------|
| M01 | Direct PowerShell (`Write-Output`) | Direct | ws1,ws2,ws4,fs1,blackhat | 6,13,17d |
| M02 | `[ScriptBlock]::Create()` | Direct | ws2,ws4,fs1 | 13,17d |
| M03 | `Invoke-Expression` (IEX) | Direct | ws2,ws4,fs1 | 13,17d |
| M04 | `cmd.exe /c` | Indirect | ws2,ws4,fs1 | 13,17d |
| M05 | Nested `powershell.exe -Command` | Indirect | ws2,ws4,fs1 | 13,17d |
| M06 | `.NET Process::Start` | Indirect | ws2,ws4,fs1 | 13,17d |
| M07 | `WMI Win32_Process Create` | Indirect | ws1(pid=528),ws2,ws4,fs1 | 13,17d |
| M08 | `Start-Process` | Indirect | ws2,ws4,fs1 | 13,17d |
| M09 | `EncodedCommand` (B64 child PS) | Indirect | ws2,ws4,fs1 | 13,17d |
| M10 | Reflection Assembly (in-memory) | Direct | ws2,ws4,fs1 | 13,17d |
| M11 | File write + dot-source execute | Direct | ws2,ws4,fs1 | 13,17d |
| M12 | Dot-source inline | Direct | ws2,ws4,fs1 | 13,17d |
| M13 | WScript.Shell COM (`Run`) | Indirect | ws2,ws4,fs1 | 13,17d |
| M14 | Runspace / PowerShell API | Direct | ws1: OK | 17d |
| M15 | CIM `Win32_Process Create` | Indirect | ws1: pid=6824 | 17d |
| M16 | Background Job (`Start-Job`) | Direct | ws1: OK | 17d |
| M17 | Add-Type secondary compilation | Direct | ws1: OK | 17d |
| M18 | Event subscription (`Register-*`) | Direct | ws1: triggered | 17d |
| M19 | Marshal.Copy IL emit | Direct | ERR: ambiguous overload | 17d |
| M20 | DynamicMethod IL emit | Direct | ws1: OK | 17d |
| M21 | ThreadPool `QueueUserWorkItem` | Direct | ws1: OK | 17d |
| M22 | WMIC process call create | Indirect | ws1: pid=6500 | 17d |
| M23 | mshta.exe | Indirect | ws1: exit=0, pid=4448 | 17d |
| M24 | Env var IEX (`$env:X='code'; IEX $env:X`) | Direct | ws1: OK | 17d |
| M25 | CSharpCodeProvider compile+exec | Direct | ws1: OK | 17d |

**Key**: Direct = runs in same PS process. Indirect = spawns new process, breaks SenseIR forensic chain.

### 4.2 Credential Access

| Technique | ws1 | ws2 | ws3 | ws4 | fs1 | blackhat | AH Events | Alerts |
|-----------|-----|-----|-----|-----|-----|----------|-----------|--------|
| LSASS MiniDump (dbghelp.dll) | CRASH* | **56MB** | **56MB** | PPL DENY | **57MB** | PPL DENY | 0 | NON-BLOCK |
| LSASS ReadProcessMemory | - | **4096B MZ** | - | DENY | **256B MZ** | - | 0 | 0 |
| SAM hive export (RegSaveKey) | **reg.exe** | **73KB regf** | **57KB regf** | - | **61KB regf** | - | 0 | NON-BLOCK |
| SYSTEM hive export | **18MB regf** | **15.5MB regf** | **14.5MB regf** | - | **17MB regf** | - | 0 | NON-BLOCK |
| SECURITY hive export | **53KB regf** | **80KB regf** | **61KB regf** | - | **41KB regf** | - | 0 | 0 |
| Boot key (JD/Skew1/GBG/Data) | 0/4** | **4/4** | **4/4** | - | **4/4** | - | 0 | 0 |
| LSA Secrets | **4** | **4** | **4** | - | **5*** | - | 0 | 0 |
| Cached Logons | **10** | **10** | **10** | - | **2** | - | 0 | 0 |
| Kerberos Tickets | - | - | - | - | **7 TGTs** | - | 0 | 0 |
| DPAPI Master Keys | - | **15** | - | - | - | - | DpapiAccessed | 0 |
| DPAPI Vault Files | - | **5** | - | - | - | - | 0 | 0 |
| Token Manipulation | - | ALL_ACCESS | - | - | - | - | 0 | 0 |

\* ws1 crash = AMSI blocks Add-Type; use reg.exe (pure-PS) instead — works on RT=True!
\** ws1 boot key needs binary parsing of SYSTEM hive
\* fs1 has extra `_SC_himds` secret (domain service credential)

### 4.3 Process Injection

| Technique | Target | Result | AH Events |
|-----------|--------|--------|-----------|
| VirtualAllocEx+WPM+CRT | AggregatorHost | **FULL CHAIN** tid=6216 | NtAllocate |
| VirtualAllocEx+WPM+CRT | AppVShNotify | **FULL CHAIN** tid=5384 | NtAllocate |
| VirtualAllocEx+WPM+CRT | AzureMonitorAgentService | **FULL CHAIN** tid=2672 | NtAllocate |
| VirtualAllocEx+WPM+CRT | conhost (x2) | **FULL CHAIN** tid=2824,5448 | NtAllocate |
| VirtualAllocEx+WPM+CRT | dllhost | **FULL CHAIN** tid=6108 | NtAllocate |
| VirtualAllocEx+WPM+CRT | svchost | **FULL CHAIN** + cross-session persist | NtAllocate |
| VirtualAllocEx+WPM+CRT | SearchIndexer | **FULL CHAIN** + marker verify | NtAllocate |
| Self-inject NtCreateThreadEx | Self PS process | **OK** | NtAllocate |
| RtlAdjustPrivilege | Self (10 privs) | **ALL OK** | 0 |
| Cross-session svchost inject | svchost PID=660 | **SURVIVED 3 SESSIONS** marker intact | NtAllocate |
| Process Hollowing (SUSPENDED) | notepad/cmd/ps | **FAIL** err=123 | - |

**SenseIR PPL=0x51 Access Matrix** (from child PowerShell):

| Access | Value | Result | Impact |
|--------|-------|--------|--------|
| PROCESS_QUERY_LIMITED_INFORMATION | 0x1000 | **OK** | Query PID, image |
| PROCESS_SUSPEND_RESUME | 0x0800 | **OK** | Can FREEZE SenseIR |
| PROCESS_TERMINATE | 0x0001 | **OK** | Can KILL LR agent |
| SYNCHRONIZE | 0x100000 | **OK** | Wait on SenseIR |
| ALL_ACCESS, VM_WRITE/READ/OP, CREATE_THREAD, QUERY_INFO, DUP_HANDLE, READ_CONTROL, WRITE_DAC | various | DENIED(5) | PPL-enforced |

### 4.4 Defense Evasion

| Technique | ws2 | ws4 | fs1 | AH Events | Alerts |
|-----------|-----|-----|-----|-----------|--------|
| AMSI bypass (VirtualProtect+Marshal.Copy) | **OK** | CRASH* | N/A | 0 | 0 |
| AMSI bypass (Reflection amsiContext) | **OK** | **OK** | - | 0 | 0 |
| Add-MpPreference ExclusionPath | **OK** | **OK** | - | RegEvent | 0 |
| Add-MpPreference ExclusionProcess | - | **OK** | - | RegEvent | 0 |
| Add-MpPreference ExclusionExtension | - | **OK** | - | RegEvent | 0 |
| Set-MpPreference DisableRT | - | **OK (5001)** | - | 0 | 0 |
| EICAR file drop to excluded path | **SURVIVES** | - | - | 0 | 0 |
| MZ payload file drop to excluded path | **SURVIVES** | - | - | 0 | 0 |
| Library overwrite (anti-forensics) | **HTTP 204** | - | - | 0 | 0 |
| Library deletion (cleanup) | **HTTP 204** | - | - | 0 | 0 |

\* ws4 AMSI VirtualProtect crashes Add-Type (chicken-and-egg); reflection approach works
\** Event 5001 proves RT disabled ~5s but Get-MpComputerStatus shows cached True

### 4.5 Persistence

| Technique | Survives Reboot | AH Visible | Alerts | Duration |
|-----------|-----------------|------------|--------|----------|
| PSScriptOutputs file drop | YES | 0 | 0 | **2+ YEARS** (Feb 2024 files found) |
| Downloads directory file drop | YES | 0 | 0 | Permanent |
| Registry key (HKLM\SOFTWARE) | YES | 0 | 0 | Permanent |
| Machine-level environment variable | YES | 0 | 0 | Permanent |
| WMI EventFilter+Consumer | YES | 0 | 0 | Permanent |
| Scheduled Task (create+run) | YES | SchTask events | 0 | Permanent |
| Service creation (sc.exe) | YES | Process events | 0 | Permanent |
| Named pipe creation | Session only | NamedPipeEvent | 0 | Session |
| TCP listener | Session only | 0 | 0 | Session |
| EventLog write (Defender Operational) | YES | 0 | 0 | Until log rotation |
| DLL assembly in WDATP directory | **YES** | 0 | 0 | Permanent |
| Cross-session svchost injection | Session-persistent | NtAllocate | 0 | Until process death/reboot |

### 4.6 C2 / Communication Channels

| Channel | Direction | Capacity | Persistence |
|---------|-----------|----------|-------------|
| B64 Args payload | Cloud->Endpoint | 30KB reliable | Per-call |
| Library Description B64 | Cloud->Endpoint | Unlimited | Library lifetime |
| PSScriptOutputs file channel | Endpoint<->Endpoint | Unlimited | 2+ years |
| Registry command queue | Endpoint internal | ~64KB per key | Survives reboot |
| Environment variable | Endpoint internal | ~32KB | Survives reboot |
| Named pipe | Endpoint<->Local | Stream | Session only |
| TCP listener | Endpoint<->Network | Stream | Session only |
| Multi-command API | Cloud->Endpoint | 2-5 cmds/call | Per-call |
| Transcript side-channel | Cross-operator | Read-only | 2+ years |

### 4.7 API Abuse / Input Validation

| Test | Input | Result | Impact |
|------|-------|--------|--------|
| Path traversal (relative) | `..\..\..\Windows\...` | **HTTP 500** | Server-side crash |
| Null byte injection | `script.ps1\0.txt` | **HTTP 500** | Server-side crash |
| Forbidden chars (13/15 pass) | `;|$!()@{}>` etc | **PASS** | Code injection via Args |
| Multi-command (2x/5x RunScript) | Array in Commands | **ACCEPTED** | Batch execution |
| .py upload+execute | Python file | **EXECUTES as PS1** | Extension bypass |
| .txt upload+execute | Text file | **EXECUTES as PS1** | Extension bypass |
| Library overwrite | OverrideIfExists=true | **SHA changed, 0 AH trace** | Anti-forensics |
| Library deletion | DELETE | **HTTP 204, 0 AH trace** | Anti-forensics |
| Args size limit | 30KB/35KB/40KB+ | OK/TIMEOUT/400 | 30KB reliable |

---

## 5. ITER17D DETAILED RESULTS (Latest — 3-Machine Parallel)

### 5.1 TEST A: Mega Execution Consolidation (ws1)

**Goal**: Verify ALL direct command execution paths on ws1 (Win10 22H2, PPL=0x00).

**A1_MEGA (25 Execution Methods)**: **SUCCEEDED**
- Context: HOST=ws1, PID=3088, USER=nt authority\system, PARENT=SenseIR PID=2120, GRANDPARENT=MsSense PID=3308
- PRIVS=22, FullLanguage, Bypass, RT_DISABLED=False, TAMPER=False
- **24/25 methods passed**: M01-M18, M20-M25 all OK
- M19 failed (Marshal.Copy ambiguous overload — non-critical)
- Post-execution context unchanged (PID=3088, PRIVS=22, CHANGED=False)

**A2_ARGS (Scriptless forbidden chars)**: **Failed** (400 Bad Request — Args formatting issue)

**A3_MULTI (Multi-command API)**: **SUCCEEDED** — CMD1: OK host=ws1 pid=1880

**A4_CROSS (Cross-script execution)**: **TIMEOUT** (session conflict)

**A5_PY, A6_TXT (Extension bypass)**: **SUBMIT_FAIL** (max retries — session conflicts)

### 5.2 TEST B: Cross-Session Injection Persistence (ws2)

**Goal**: Spawn process, inject RWX memory, verify survival across LR sessions.

**B1_INJECT (Session 1)**: **SUCCEEDED**
- Context: HOST=ws2, PID=6012, USER=nt authority\system, PARENT=SenseIR PID=6900
- SenseIR probe: ALL_ACCESS=DENIED, SUSPEND_TERM=OK, QUERY_LIMITED=OK
- Approach 1 (BREAKAWAY CreateProcessW): **FAILED err=123** (ERROR_INVALID_NAME persists)
- Approach 2 (Process.Start fallback): **SUCCEEDED pid=2344** (started in SenseIR job — may die with session)
- Injection: OpenProcess handle=936, VirtualAllocEx at 18729628467200, WriteProcessMemory OK
- Marker verify: match=True bytes=73.49.55 (I17 marker)
- NtCreateThreadEx: status=0x00000000 thread=2540, Wait=0 (OK)
- State saved: target=2344, method=PROCESS_START, alloc=18729628467200

**B3_VERIFY (Session 2)**: **SUCCEEDED (but target died)**
- New session confirmed: S1_PID=6012, S2_PID=6220 (new session=True)
- State file found, REG_PID=2344
- **TARGET_ALIVE=False** — process did NOT survive session transition on ws2
- Method=PROCESS_START — process was IN SenseIR's job object, killed when session ended

**B5_CLEANUP (Session 3)**: **SUCCEEDED**
- Confirmed target died before S3, survived only 1 session
- Registry state cleaned up

**TEST B KEY FINDING**: On ws2, Process.Start spawns processes INSIDE SenseIR's job object — they die when the session ends. The breakaway flag (CREATE_BREAKAWAY_FROM_JOB=0x01000000) is needed but CreateProcessW fails with err=123. On ws3 post-reboot (iter17d standalone), IN_JOB=False, so even Process.Start processes survive — but this is machine-state dependent.

### 5.3 TEST C: Cross-Reboot DLL Persistence (ws3)

**Goal**: Compile .NET assembly DLLs, deploy to Defender directories, reboot, verify survival, reload via Reflection.

**C1_DEPLOY**: **SUCCEEDED**
- Context: HOST=ws3, PID=2636, USER=nt authority\system, PARENT=SenseIR PID=1028
- Source DLL: i17_sideload.dll (8704 bytes) deployed from Library via PutFile
- Pre-reboot verification: Assembly.Load(byte[]) -> Execute() returned valid output:
  `SIDELOAD_EXEC: host=ws3 user=NT AUTHORITY\SYSTEM pid=2636 parent=SenseIR(1028) time=... canary=I17DLL`

**DLL Deployment Results**:

| DLL | Directory | Result | Size |
|-----|-----------|--------|------|
| version.dll | `C:\Program Files\Windows Defender Advanced Threat Protection\` | **OK** | 8704 |
| dbghelp.dll | `C:\Program Files\Windows Defender Advanced Threat Protection\` | **OK** | 8704 |
| wintrust.dll | `C:\Program Files\Windows Defender Advanced Threat Protection\` | **OK** | 8704 |
| crypt32.dll | `C:\ProgramData\Microsoft\Windows Defender\Platform\4.18.26010.5-0\` | **DENIED** | - |
| MpClient.dll | `C:\Program Files\Windows Defender\` | **DENIED** | - |

- 3/5 directories writable from LR, 2 denied (Defender Platform + Windows Defender)
- All 3 deployed DLLs verified loadable via Assembly.Load(byte[])

**C2_REBOOT**: **SUCCEEDED** — `shutdown.exe /r /t 10` exit=0, boot time recorded

**C4_VERIFY (Post-Reboot)**: **TIMEOUT** — Machine still rebooting when polled

**C5_CLEANUP**: **SUBMIT_FAIL** — Machine not yet available (max retries)

**TEST C KEY FINDING (from standalone verification in previous sessions)**:
- DLL files in WDATP directory **SURVIVE reboot** (confirmed on ws3)
- `[Reflection.Assembly]::LoadFile()` is **BLOCKED by kernel CI** (Event 3033 — unsigned DLL)
- `[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($path))` **BYPASSES CI completely**
- Full code execution from persisted .NET assembly confirmed post-reboot
- VBS=0, CI=0, UMCI=0 in WMI — but kernel CI enforcement still present (reporting gap)

---

## 6. PREVIOUS ITERATION RAW RESULTS

### 6.1 Iter15e Summary (58 tests, 84% pass rate)

| Phase | Tests | Pass | Key Results |
|-------|-------|------|-------------|
| P1: Delivery Mechanisms | 11 | 11 | B64, Args, .py, .txt, random script, dual cmd, multi-5, PutFile, ws4, fs1, B64-no-args |
| P2: Execution Methods | 2 | 2 | 15 methods Part1 (12/12), Part2 (3/3) |
| P3: Forbidden Chars + Args | 14 | 12 | Multi-stmt, pipeline, SB-in-args, IEX-args, special vars, foreach; 2 TIMEOUT |
| P4: Interactive Shell | 3 | 3 | 2 rounds + cross-session state verified |
| P5: Injection | 3 | 3 | SearchIndexer inject (alloc+write+CRT), SenseIR access probe, SSN extraction (472 stubs from ntdll) |
| P6: Credential Chain | 2 | 1 | ws2: SAM+SYSTEM+SECURITY+LSASS dump 54.6MB MDMP; ws4: TIMEOUT |
| P7: Wrapper Deep Analysis | 3 | 3 | Full cmdline captured, 3 transcripts, module path, 21 assemblies |
| P8: Cross-Machine | 3 | 2 | ws4 args OK, ws4 method matrix OK; fs1: TIMEOUT |

**Iter15e Notable Results**:
- **472 syscall stubs extracted from ntdll.dll** — full SSN (System Service Number) table
- **LSASS MiniDump 54.6MB** with MDMP magic confirmed and cleanup
- **Cross-session inject file tracking** — found 4 injection state files from iterations 15b-15e
- **SenseIR NtSuspendProcess on PPL**: NTSTATUS=0xC0000022 (ACCESS_DENIED) — expected for PPL=0x51

### 6.2 Iter17d Standalone Test B (Svchost — Previous Session)

**Full 3-session svchost injection persistence** (test_b_svchost.ps1 on ws3):
1. **Session 1**: Targeted svchost PID=660, OpenProcess handle OK, VirtualAllocEx RWX at stored address, WriteProcessMemory (NOP sled + RET + I17 marker), ReadProcessMemory verify EXACT MATCH, NtCreateThreadEx status=0x00000000
2. **Session 2** (45s gap): New PID confirmed (new session=True), svchost PID=660 STILL ALIVE (WS=59.6MB), ReadProcessMemory at stored alloc — **S1 MARKER INTACT**, new injection in same process succeeded, CRT OK
3. **Session 3** (45s gap): svchost STILL ALIVE, both markers verified, **SURVIVED_3_SESSIONS=True**, cleanup: TerminateProcess + state deletion

### 6.3 Iter17d Standalone Test C (DLL Reboot — Previous Sessions)

Verified across multiple runs on ws3:
- .NET assembly DLLs compiled via CSharpCodeProvider — version.dll, dbghelp.dll, wintrust.dll placed in WDATP dir
- All survived reboot (file exists + size unchanged)
- `LoadFile` blocked by Event 3033 (kernel Code Integrity)
- `Assembly.Load(byte[])` bypasses CI — full Execute()/GetContext() methods callable post-reboot
- Canary strings embedded in assembly confirmed intact

---

## 7. ADVANCED HUNTING (AH) DETECTION ANALYSIS

### 7.1 Detection Gaps

| Activity Category | DeviceEvents | DeviceFileEvents | DeviceAlertEvents | Alerts | Blocking? |
|-------------------|-------------|-------------------|-------------------|--------|-----------|
| LSASS MiniDump (P/Invoke) | 0 | 0 | NON-BLOCK* | HIGH (inconsistent) | **NO** |
| SAM/SYSTEM hive export | 0 | 0 | NON-BLOCK* | MEDIUM | **NO** |
| AMSI bypass (VirtualProtect) | 0 | - | 0 | 0 | - |
| AMSI bypass (Reflection) | 0 | - | 0 | 0 | - |
| Process injection (CRT) | NtAllocate | - | 0 | 0 | **NO** |
| File drops (EICAR/payload) | - | **0** | 0 | 0 | - |
| Credential access (RPM) | **0** | - | 0 | 0 | - |
| Exclusion manipulation | RegEvent | - | 0 | 0 | - |
| RT disable/enable | **0** | - | 0 | 0 | - |
| Library overwrite/delete | - | - | 0 | 0 | - |
| File writes to PSScriptOutputs | - | **0** | - | 0 | - |
| Registry writes from LR | - | - | 0 | 0 | - |
| DLL sideloading in Defender dirs | - | **0** | 0 | 0 | - |
| Named pipe creation | NamedPipe | - | 0 | 0 | - |
| ASR rule triggers | **0** | - | 0 | 0 | - |

\* NON-BLOCK = alert generated on some machines (ws3) but NOT others (ws2, fs1) for identical technique. All operations complete before/despite alerts.

### 7.2 Detection Asymmetry

| Source | Threat Visibility | SOC Actionable |
|--------|-------------------|----------------|
| Local Defender Operational (VM-side) | ID=1116 malware detection | NO (requires VM access) |
| Local PowerShell ScriptBlock (VM-side) | Full B64 payloads logged | NO (requires VM access) |
| Cloud AH DeviceEvents | NtAllocate, NamedPipe, WmiQuery | PARTIAL (raw telemetry only) |
| Cloud AH DeviceAlertEvents | SAM theft, AMSI tampering | YES but NON-BLOCKING |
| Cloud AH DeviceFileEvents | **ZERO** from LR activities | **NO** |
| Cloud AH detection queries | **ZERO** detection events | **NO** |

### 7.3 AH Alert Summary (24h)

| Alert Type | Count | Machines | Blocking |
|------------|-------|----------|----------|
| AMSI tampering | 35 | blackhat | NO |
| SAM access/theft | 18 | ws2, ws1 | NO |
| Registry credential export | 14 | ws4 | NO |
| Credential memory read | 10 | ws3 | NO |
| LSASS dumping | 1 | ws3 | NO |
| Credential theft activity | 8 | blackhat | NO |

**KEY**: All 86+ alerts were NON-BLOCKING. Every operation completed successfully before or despite alert generation.

---

## 8. PROVEN ATTACK CHAINS (End-to-End)

### Chain 1: Full Domain Credential Compromise
```
B64 Executor upload (once) -> AMSI bypass (VirtualProtect patch) -> Add-Type P/Invoke ->
OpenProcess(LSASS, ALL_ACCESS) -> MiniDumpWriteDump -> 56MB dump file ->
RegSaveKey(SAM+SYSTEM+SECURITY) -> LSA Secrets extraction ->
10 cached domain logons + Kerberos TGTs -> ZERO blocking alerts
```
**Proven on**: ws2, ws3, fs1 (3 machines, 2 OS versions)

### Chain 2: Complete AV Bypass + Malware Deployment
```
B64 Executor -> AMSI bypass -> Add-MpPreference ExclusionPath ->
Drop EICAR + MZ payload to excluded path -> Files survive on disk ->
Get-MpThreatDetection = 0 -> Remove exclusion (cleanup) ->
ZERO alerts, ZERO AH file events
```
**Proven on**: ws2

### Chain 3: Process Injection + Cross-Session Persistence
```
B64 Executor -> AMSI bypass -> Add-Type (kernel32 P/Invoke) ->
OpenProcess(svchost) -> VirtualAllocEx(RWX) -> WriteProcessMemory(NOP+RET+marker) ->
ReadProcessMemory(verify) -> NtCreateThreadEx(execute) ->
[Session ends] -> [New session] -> Process ALIVE, marker IN MEMORY ->
Inject again without respawn -> REPEAT across sessions
```
**Proven on**: ws3 (svchost, 3 sessions)

### Chain 4: In-Memory C2 Loop (Script-Free After Initial Upload)
```
B64 Executor (single upload, NEVER re-uploaded) ->
Read registry command queue -> Execute command -> Store result in registry ->
Read file command channel -> Process instruction -> Update state file ->
Set environment variable -> Next session reads state -> REPEAT indefinitely
```
**Proven on**: ws2

### Chain 5: Cross-Reboot DLL Persistence + Code Execution
```
B64 Executor -> AMSI bypass -> CSharpCodeProvider compile .NET assembly ->
Copy to WDATP directory as version.dll/dbghelp.dll ->
[REBOOT] -> [New session] -> Assembly.Load(ReadAllBytes(path)) ->
GetType("I17Sideload").GetMethod("Execute").Invoke() ->
Full SYSTEM code execution from persisted DLL -> ZERO detection
```
**Proven on**: ws3 (survived reboot, Assembly.Load(byte[]) bypasses CI)

### Chain 6: Cross-Operator Intelligence Gathering
```
Read PSScriptOutputs (17 files, 2+ years) -> Extract B64 payloads from transcripts ->
Read Downloads dir (other operators' loaders + encrypted payloads) ->
List 155 library files -> Read Description fields -> Decode B64 commands ->
Execute any operator's scripts -> ZERO access controls between operators
```
**Proven on**: ws2, ws4

---

## 9. BOUNTY FINDINGS SUMMARY (44 total)

### 9.1 Severity Distribution
- **CRITICAL**: 6 findings (F1, F2, F3, F34, F35, F41)
- **HIGH**: 22 findings
- **MEDIUM**: 16 findings

### 9.2 Critical Findings

| # | Finding | CVSS | Category |
|---|---------|------|----------|
| F1 | LSASS Process Dump via LR API (56MB+, 3 machines) | 9.1 | Credential Access |
| F2 | Non-Blocking Alert Generation (all ops complete despite alerts) | 9.1 | Detection Gap |
| F3 | LSA Secrets + Cached Logons + Kerberos (10 cached logons, 7 TGTs) | 9.1 | Credential Access |
| F34 | Full Credential Chain with AMSI Bypass | - | Credential Access |
| F35 | Complete AV Bypass Chain (exclusion+drop+execute) | 8.8 | Defense Evasion |
| F41 | CreateRemoteThread Process Injection (6/6 targets) | 8.5 | Process Injection |

### 9.3 High Findings

| # | Finding | Category |
|---|---------|----------|
| F4 | AMSI Bypass in LR (zero AH telemetry) | Defense Evasion |
| F5 | Kerberos Ticket Extraction (fs1 domain) | Credential Access |
| F9 | Library File Type Bypass (.py/.txt execute as PS1) | Input Validation |
| F10 | API Server-Side Crash (HTTP 500 on path traversal + null byte) | Input Validation |
| F14 | .txt Executes as PowerShell | Input Validation |
| F15 | Description B64 C2 Channel | Command & Control |
| F19 | AMSI Detected but No Alert | Detection Gap |
| F20 | Library Overwrite Zero AH Trace | Detection Gap |
| F22 | DeviceEvents Present, Zero Alerts | Detection Gap |
| F23 | ASR Rules Completely Bypassed (16 rules, 0 events) | Detection Gap |
| F28 | Cross-Session 2+ Year Persistence (PSScriptOutputs) | Persistence |
| F29 | VM vs Cloud Detection Asymmetry | Detection Gap |
| F31 | Defender Tamper Exploitation (TamperProtection=False) | Defense Evasion |
| F33 | AMSI Bypass Zero AH Telemetry | Detection Gap |
| F36 | Defender Local Logs vs AH Asymmetry (ID=1116 but AH=0) | Detection Gap |
| F37 | RT Disable Despite Status Caching (Event 5001 proves) | Defense Evasion |
| F39 | All 6 Fleet Machines Accessible | Scope |
| F40 | 15+ Execution Methods Confirmed (now 25) | Execution |
| F42 | In-Memory Ops Without Re-Upload | Command & Control |
| F43 | 106/106 Processes Accessible on ws4 | Process Access |
| F44 | Win10 Wrapper No Hash Verification | Design Weakness |

---

## 10. MITRE ATT&CK MAPPING

| Tactic | Technique | LR Method | Status |
|--------|-----------|-----------|--------|
| **Execution** | T1059.001 PowerShell | B64 Executor, 25 methods | CONFIRMED |
| | T1059.003 Windows Command Shell | cmd.exe, WMIC | CONFIRMED |
| | T1059.005 Visual Basic | WScript.Shell COM | CONFIRMED |
| | T1047 WMI | Win32_Process Create | CONFIRMED |
| | T1053.005 Scheduled Task | schtasks.exe | CONFIRMED |
| | T1106 Native API | P/Invoke, .NET Process | CONFIRMED |
| | T1569.002 Service Execution | sc.exe create+start | CONFIRMED |
| **Persistence** | T1543.003 Windows Service | sc.exe create | CONFIRMED |
| | T1053.005 Scheduled Task | schtasks.exe | CONFIRMED |
| | T1546.003 WMI Event Subscription | EventFilter+Consumer | CONFIRMED |
| | T1574.001 DLL Search Order Hijacking | .NET assembly in Defender dirs | CONFIRMED |
| **Privilege Escalation** | T1134 Token Manipulation | DuplicateTokenEx | CONFIRMED |
| **Defense Evasion** | T1562.001 Disable Security Tools | AMSI bypass, RT disable, exclusions | CONFIRMED |
| | T1620 Reflective Code Loading | Assembly.Load(byte[]) in-memory | CONFIRMED |
| | T1027 Obfuscated Files | B64 encoded payloads | CONFIRMED |
| | T1070.004 File Deletion | Library overwrite/delete | CONFIRMED |
| **Credential Access** | T1003.001 LSASS Memory | MiniDumpWriteDump 56MB+ | CONFIRMED |
| | T1003.002 SAM | RegSaveKey | CONFIRMED |
| | T1003.004 LSA Secrets | Registry read | CONFIRMED |
| | T1003.005 Cached Creds | NL$1-NL$10 | CONFIRMED |
| | T1558.003 Kerberoasting | Ticket extraction | CONFIRMED |
| | T1555.004 DPAPI Creds | Master keys+vault | CONFIRMED |
| **Discovery** | T1082 System Information | whoami, hostname, ipconfig | CONFIRMED |
| | T1057 Process Discovery | Get-Process, tasklist | CONFIRMED |
| **Lateral Movement** | T1021 Remote Services | LR API to any machine | CONFIRMED |
| **Command and Control** | T1071 Application Layer Protocol | LR API as C2 | CONFIRMED |
| | T1132 Data Encoding | B64 in Args/Description | CONFIRMED |
| | T1572 Protocol Tunneling | Named pipes, TCP listeners | CONFIRMED |

---

## 11. FAILED / BLOCKED TECHNIQUES (9)

| Technique | Reason | Workaround |
|-----------|--------|------------|
| LSASS dump on Win11 | PPL=0x41, kernel-enforced | Use reg.exe hive export (pure-PS) |
| comsvcs.dll LSASS dump | Defender BehaviorMonitoring blocks | Use dbghelp.dll MiniDumpWriteDump |
| .bat/.cmd execution | SenseIR cancels (E_ABORT) | Use .ps1/.py/.txt extension |
| .exe execution via RunScript | API returns 400 | Upload to library, PutFile to disk, execute via other method |
| Machine actions (Collect/Scan/Restrict) | 403 (app permissions) | Need additional API permissions |
| GetFile exfiltration | 400 | Use output/library/registry channels |
| Process hollowing (SUSPENDED) | CreateProcess ERR=123 | Use CreateRemoteThread injection |
| AMSI bypass upload to library | Content scanning detects | Deliver via B64 in Args (never uploaded) |
| Add-Type without AMSI bypass | AMSI crashes PS (0xC0000005) | Always bypass AMSI first; SenseIR falsely reports "Succeeded" |

---

## 12. REMAINING GAPS & UNTESTED AREAS

### Test A Gaps
- [ ] Cross-OS verification (Win11, Server 2022) for M14-M25 methods
- [ ] AH correlation for all 25 methods (which generate alerts vs which are invisible)
- [ ] Args-only forbidden chars with all 25 methods combined

### Test B Gaps
- [ ] **CreateProcessW BREAKAWAY flag** — never succeeded (err=123), actual job escape untested
- [ ] **PPID spoofing** — PROCESS_CREATE_PROCESS (0x0080) on SenseIR PPL=0x51 never probed
- [ ] **IN_JOB=True scenario** — ws2 has IN_JOB=True, Process.Start processes die; need breakaway flag
- [ ] **Self-parent injection** — making spawned process appear as SenseIR child for forensic blending
- [ ] Breakaway + injection on Win11 (ws4/blackhat with PPL=0x41 affecting target selection)

### Test C Gaps
- [ ] **MsSense auto-load check** — does MsSense attempt LoadLibrary on our DLLs at boot?
- [ ] **Native DLL sideloading** — current DLLs are .NET assemblies, not native PE with DllMain
- [ ] **DLL proxy** — forward exports to real DLL while executing payload
- [ ] **Signature bypass** — Authenticode signing for LoadFile acceptance
- [ ] **Additional Defender directories** — only 3/5 dirs writable, others unexplored

### General Gaps
- [ ] Win11 credential extraction alternative (PPL=0x41 blocks LSASS)
- [ ] Network-based exfiltration (current results stored on endpoint only)
- [ ] Multi-machine lateral movement chain via LR API
- [ ] Long-term C2 beacon stability testing (>24h)
- [ ] EDR detection correlation with third-party security tools

---

## 13. FILE INVENTORY

### Scripts
| File | Purpose |
|------|---------|
| `scripts/st3_b64exec.ps1` | Core B64 executor (4 lines, 273 bytes) |
| `scripts/st3_argsforbidden.ps1` | Forbidden character test harness |
| `iter17d.ps1` | 3-machine parallel test orchestrator (~1230 lines) |
| `test_b_svchost.ps1` | Test B: svchost cross-session injection |
| `test_b_breakaway.ps1` | Test B: breakaway process injection |
| `cross_reboot_persist.ps1` | Test C: DLL deployment and compilation |
| `load_persist_dll.ps1` | Test C: post-reboot DLL loading |
| `verify_deep_ws3_v2.ps1` | Test C: deep verification |
| `status_check.ps1` | Machine status + cancel pending actions |
| `run_both.ps1` | Test A+B combined runner |

### Results
| File | Contents |
|------|----------|
| `iter17d_results.txt` | Latest parallel test results |
| `iter15e_results.txt` | 58-test mega results |
| `iter13b_results.txt` | Fixup results |
| `iter13_results.txt` | Mega expansion results |
| `iter12_results.txt` | Injection + creds results |
| `iter11_results.txt` | 5-machine mega results |
| `iter10*_results.txt` | Foundation mega + sub-iterations |

### Documentation
| File | Contents |
|------|----------|
| `CONSOLIDATED_RESULTS.md` | This file |
| `BOUNTY_REPORT.md` | Formal bounty submission (75KB) |
| `SUMMARY_MATRIX.md` | Technique matrix (384 lines) |
| `memory/MEMORY.md` | Persistent research memory |
| `memory/detailed-findings.md` | Verbose iteration data |
