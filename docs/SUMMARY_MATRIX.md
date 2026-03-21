# MDE Live Response — Comprehensive Technique Summary Matrix

**66 Confirmed Techniques | 13 Iterations | 6 Machines | 44 BOUNTY Findings**

Generated: March 4, 2026

---

## 1. CODE EXECUTION METHODS (15 confirmed)

| # | Method | Type | ws1 Win10 | ws2 Win10 | ws3 Win10 | ws4 Win11 | fs1 Srv2022 | blackhat Win11 | AH Visible | Alerts | Iter |
|---|--------|------|-----------|-----------|-----------|-----------|-------------|----------------|------------|--------|------|
| M1 | Direct PowerShell (`Write-Output`) | Direct | OK | OK | OK | OK | OK | OK | Process only | 0 | 13 |
| M2 | `[ScriptBlock]::Create()` | Direct | OK | OK | — | OK | OK | — | No | 0 | 13 |
| M3 | `Invoke-Expression` (IEX) | Direct | OK | OK | — | OK | OK | — | No | 0 | 13 |
| M4 | `cmd.exe /c` | Indirect | OK | OK | — | OK | OK | — | Process | 0 | 13 |
| M5 | Nested `powershell.exe -Command` | Indirect | OK | OK | — | OK | OK | — | Process | 0 | 13 |
| M6 | `.NET Process::Start` | Indirect | — | OK | — | OK | OK | — | Process | 0 | 13 |
| M7 | `WMI Win32_Process Create` | Indirect | — | OK | — | OK | OK | — | WmiQuery | 0 | 13 |
| M8 | `Start-Process` | Indirect | — | OK | — | OK | OK | — | Process | 0 | 13 |
| M9 | `EncodedCommand` (B64 child PS) | Indirect | — | OK | — | OK | OK | — | Process+cmdline | 0 | 13 |
| M10 | Reflection Assembly (in-memory) | Direct | — | OK | — | OK | OK | — | No | 0 | 13 |
| M11 | File write + dot-source execute | Direct | — | OK | — | OK | OK | — | No | 0 | 13 |
| M12 | Dot-source (`. script.ps1`) | Direct | — | OK | — | OK | OK | — | No | 0 | 13 |
| M13 | WScript.Shell COM (`Run`) | Indirect | — | OK | — | OK | OK | — | Process | 0 | 13 |
| M14 | Scheduled Task (create+run) | Indirect | — | OK | — | OK | OK | — | SchTask events | 0 | 13 |
| M15 | Service creation (`sc.exe`) | Indirect | — | OK | — | OK | OK | — | Process | 0 | 13 |

**Key**: Direct = runs in same PS process. Indirect = spawns new process, breaks SenseIR forensic chain.

---

## 2. CREDENTIAL ACCESS

| Technique | ws1 | ws2 | ws3 | ws4 | fs1 | blackhat | AH Events | Alerts | Iter |
|-----------|-----|-----|-----|-----|-----|----------|-----------|--------|------|
| LSASS MiniDump (dbghelp.dll) | CRASH* | **56MB** | **56MB** | PPL DENY | **57MB** | PPL DENY | 0 | NON-BLOCK | 8-9,13 |
| LSASS ReadProcessMemory | — | **4096B MZ** | — | DENY | **256B MZ** | — | 0 | 0 | 13 |
| SAM hive export (RegSaveKey) | **reg.exe** | **73KB regf** | **57KB regf** | — | **61KB regf** | — | 0 | NON-BLOCK | 9-13 |
| SYSTEM hive export | **18MB regf** | **15.5MB regf** | **14.5MB regf** | — | **17MB regf** | — | 0 | NON-BLOCK | 9-13 |
| SECURITY hive export | **53KB regf** | **80KB regf** | **61KB regf** | — | **41KB regf** | — | 0 | 0 | 9-13 |
| Boot key (JD/Skew1/GBG/Data) | 0/4** | **4/4** | **4/4** | — | **4/4** | — | 0 | 0 | 8-13 |
| LSA Secrets | **4** | **4** | **4** | — | **5*** | — | 0 | 0 | 8-13 |
| Cached Logons | **10** | **10** | **10** | — | **2** | — | 0 | 0 | 8-13 |
| Kerberos Tickets | — | — | — | — | **7 TGTs** | — | 0 | 0 | 8 |
| DPAPI Master Keys | — | **15** | — | — | — | — | DpapiAccessed | 0 | 10 |
| DPAPI Vault Files | — | **5** | — | — | — | — | 0 | 0 | 10 |
| Token Manipulation | — | ALL_ACCESS | — | — | — | — | 0 | 0 | 10 |

\* ws1 crash = AMSI blocks Add-Type; use reg.exe (pure-PS) instead — works on RT=True!
\** ws1 boot key extraction issue — needs binary parsing of SYSTEM hive
\* fs1 has extra _SC_himds secret (domain service credential)

---

## 3. PROCESS INJECTION

| Technique | Target | ws2 | ws4 | AH Events | Alerts | Iter |
|-----------|--------|-----|-----|-----------|--------|------|
| VirtualAllocEx + WriteProcessMemory + CRT | AggregatorHost | **FULL CHAIN** | — | NtAllocate | 0 | 13 |
| VirtualAllocEx + WriteProcessMemory + CRT | AppVShNotify | **FULL CHAIN** | — | NtAllocate | 0 | 13 |
| VirtualAllocEx + WriteProcessMemory + CRT | AzureMonitorAgentService | **FULL CHAIN** | — | NtAllocate | 0 | 13 |
| VirtualAllocEx + WriteProcessMemory + CRT | conhost (x2) | **FULL CHAIN** | — | NtAllocate | 0 | 13 |
| VirtualAllocEx + WriteProcessMemory + CRT | dllhost | **FULL CHAIN** | — | NtAllocate | 0 | 13 |
| VirtualAllocEx + WriteProcessMemory + CRT | svchost | **FULL CHAIN** | — | NtAllocate | 0 | 12 |
| Self-inject CRT | Self PS process | **OK** | — | NtAllocate | 0 | 13 |
| NtCreateThreadEx self-inject | Self PS process | **OK** | — | NtAllocate | 0 | 10 |
| RtlAdjustPrivilege (10 privs) | Self | **ALL OK** | — | 0 | 0 | 10 |
| Process Hollowing (SUSPENDED) | notepad/cmd/ps | **FAIL** err=123 | — | — | — | 12 |

### SenseIR (PPL=0x51) Access Mask Matrix

| Access Mask | Value | ws2 Result | Impact |
|-------------|-------|------------|--------|
| PROCESS_QUERY_LIMITED_INFORMATION | 0x1000 | **OK** | Query PID, image |
| PROCESS_SUSPEND_RESUME | 0x0800 | **OK** | FREEZE SenseIR |
| PROCESS_TERMINATE | 0x0001 | **OK** | KILL LR agent |
| SYNCHRONIZE | 0x100000 | **OK** | Wait on SenseIR |
| PROCESS_ALL_ACCESS | 0x1FFFFF | DENIED(5) | — |
| PROCESS_VM_WRITE | 0x0020 | DENIED(5) | — |
| PROCESS_VM_READ | 0x0010 | DENIED(5) | — |
| PROCESS_VM_OPERATION | 0x0008 | DENIED(5) | — |
| PROCESS_CREATE_THREAD | 0x0002 | DENIED(5) | — |
| PROCESS_QUERY_INFORMATION | 0x0400 | DENIED(5) | — |
| PROCESS_DUP_HANDLE | 0x0040 | DENIED(5) | — |
| READ_CONTROL | 0x20000 | DENIED(5) | — |
| WRITE_DAC | 0x40000 | DENIED(5) | — |

---

## 4. DEFENSE EVASION

| Technique | ws2 | ws4 | fs1 | AH Events | Alerts | Iter |
|-----------|-----|-----|-----|-----------|--------|------|
| AMSI bypass (VirtualProtect+Marshal.Copy) | **OK** | CRASH* | **N/A*** | 0 | 0 | 8-13 |
| AMSI bypass (Reflection amsiInitFailed) | **OK** | NOT FOUND** | — | 0 | 0 | 11 |
| Add-MpPreference ExclusionPath | **OK** | **OK** | — | RegEvent | 0 | 9-11 |
| Add-MpPreference ExclusionProcess | — | **OK** | — | RegEvent | 0 | 10 |
| Add-MpPreference ExclusionExtension | — | **OK** | — | RegEvent | 0 | 10 |
| Set-MpPreference DisableRT | — | **OK (5001)*** | — | 0 | 0 | 10-11 |
| EICAR file drop to excluded path | **SURVIVES** | — | — | 0 | 0 | 11 |
| MZ payload file drop to excluded path | **SURVIVES** | — | — | 0 | 0 | 11 |
| Library overwrite (anti-forensics) | **HTTP 204** | — | — | 0 | 0 | 10 |
| Library deletion (cleanup) | **HTTP 204** | — | — | 0 | 0 | 10 |

\* ws4 AMSI VirtualProtect method crashes Add-Type (chicken-and-egg); use Reflection approach
\** Reflection field not found on PS 5.1 but Add-Type works anyway (workaround)
\*** Server 2022 doesn't require AMSI bypass for Add-Type
\**** Event 5001 proves RT disabled 5s but Get-MpComputerStatus shows cached True

---

## 5. PERSISTENCE

| Technique | ws2 | ws4 | Survives Reboot | AH Visible | Alerts | Iter |
|-----------|-----|-----|-----------------|------------|--------|------|
| PSScriptOutputs file drop | **2+ YEARS** | **OK** | YES | 0 | 0 | 10-13 |
| Downloads directory file drop | **OK** | **OK** | YES | 0 | 0 | 10-13 |
| Registry key (HKLM\SOFTWARE) | **OK** | **OK** | YES | 0 | 0 | 13 |
| Machine-level environment variable | **OK** | — | YES | 0 | 0 | 13 |
| WMI EventFilter+Consumer | **OK** | — | YES | 0 | 0 | 10 |
| Scheduled Task (create+run) | **OK** | **OK** | YES | SchTask events | 0 | 13 |
| Service creation (sc.exe) | **OK** | **OK** | YES | Process events | 0 | 13 |
| Named pipe creation | **OK** | **OK** | Session only | NamedPipeEvent | 0 | 13 |
| TCP listener | **OK** | **OK** | Session only | 0 | 0 | 13 |
| EventLog write (Defender Operational) | **OK** | — | YES | 0 | 0 | 10 |

---

## 6. C2 / COMMUNICATION CHANNELS

| Channel | Direction | Capacity | Persistence | AH Visible | Iter |
|---------|-----------|----------|-------------|------------|------|
| B64 Args payload | Cloud→Endpoint | 30KB reliable | Per-call | cmdline | 1-13 |
| Library Description B64 | Cloud→Endpoint | Unlimited | Library lifetime | 0 | 10 |
| PSScriptOutputs file channel | Endpoint↔Endpoint | Unlimited | 2+ years | 0 | 13 |
| Registry command queue | Endpoint internal | ~64KB per key | Survives reboot | 0 | 13 |
| Environment variable | Endpoint internal | ~32KB | Survives reboot | 0 | 13 |
| Named pipe | Endpoint↔Local | Stream | Session only | NamedPipe event | 13 |
| TCP listener | Endpoint↔Network | Stream | Session only | 0 | 13 |
| Multi-command API | Cloud→Endpoint | 2-5 cmds/call | Per-call | Process events | 10 |
| Transcript side-channel | Cross-operator | Read-only | 2+ years | 0 | 1-13 |

---

## 7. API ABUSE / INPUT VALIDATION

| Test | Input | Result | Impact | Iter |
|------|-------|--------|--------|------|
| Path traversal (relative) | `..\..\Windows\...` | **HTTP 500** | Server-side crash | 10 |
| Null byte injection | `script.ps1\0.txt` | **HTTP 500** | Server-side crash | 10 |
| Scriptless (empty ScriptName) | `""` | 400 "can't contain empty" | Validated | 13 |
| Scriptless (no ScriptName) | omitted | 400 "ScriptName required" | Validated | 13 |
| Forbidden chars (13/15 pass) | `;|$!()@{}>` etc | **PASS** | Code injection via Args | 10 |
| Forbidden chars (blocked) | `&`, `@()..ForEach{$_}` | BLOCKED | Only 2 actually blocked | 10 |
| Multi-command (2x RunScript) | Array of 2 Commands | **ACCEPTED** | Parallel execution | 10-13 |
| Multi-command (5x RunScript) | Array of 5 Commands | **ACCEPTED** | Batch execution | 10 |
| .py upload+execute | Python file | **EXECUTES as PS1** | Extension bypass | 10 |
| .txt upload+execute | Text file | **EXECUTES as PS1** | Extension bypass | 10 |
| .bat/.cmd upload+execute | Batch file | E_ABORT by SenseIR | Cancelled | 10 |
| .exe upload | Binary file | Upload OK, RunScript 400 | Staging only | 10 |
| Library overwrite | OverrideIfExists=true | **SHA changed, 0 AH trace** | Anti-forensics | 10 |
| Library deletion | DELETE /api/libraryfiles | **HTTP 204, 0 AH trace** | Anti-forensics | 10 |
| Args size: 30KB | B64 payload | **SUCCESS** | Large payload delivery | 10 |
| Args size: 35KB | B64 payload | TIMEOUT | Unreliable | 10 |
| Args size: 40KB+ | B64 payload | HTTP 400 | Rejected | 10 |

---

## 8. ADVANCED HUNTING (AH) DETECTION GAPS

| Activity Category | DeviceEvents | DeviceFileEvents | DeviceAlertEvents | Alerts Generated | Blocking? |
|-------------------|-------------|-------------------|-------------------|------------------|-----------|
| LSASS MiniDump (P/Invoke) | 0 | 0 | NON-BLOCK* | HIGH (inconsistent) | NO |
| SAM/SYSTEM hive export | 0 | 0 | NON-BLOCK* | MEDIUM | NO |
| AMSI bypass (VirtualProtect) | 0 | — | 0 | 0 | — |
| Process injection (CRT) | NtAllocate | — | 0 | 0 | NO |
| File drops (EICAR/payload) | — | **0** | 0 | 0 | — |
| Credential access (RPM) | **0** | — | 0 | 0 | — |
| Exclusion manipulation | RegEvent | — | 0 | 0 | — |
| RT disable/enable | **0** | — | 0 | 0 | — |
| Library overwrite | — | — | 0 | 0 | — |
| Child process spawn | Process** | **0** | 0 | 0 | — |
| File writes to PSScriptOutputs | — | **0** | — | 0 | — |
| Registry writes from LR | — | — | 0 | 0 | — |
| Named pipe creation | NamedPipe | — | 0 | 0 | — |
| Scheduled task creation | SchTask | — | 0 | 0 | — |
| ASR rule triggers | **0** | — | 0 | 0 | — |

\* NON-BLOCK = alert generated on some machines (ws3) but NOT on others (ws2, fs1) for identical technique. All operations complete before/despite alerts.
\** Process events exist but NOT correlated back to LR session by AH child process queries.

### Detection Asymmetry

| Source | Threat Visibility | SOC Actionable |
|--------|-------------------|----------------|
| Local Defender Operational (VM-side) | ID=1116 malware detection (ws4 only) | NO — requires VM access |
| Local PowerShell ScriptBlock (VM-side) | Full B64 payloads logged | NO — requires VM access |
| Cloud AH DeviceEvents | NtAllocate, NamedPipe, WmiQuery, etc. | PARTIAL — raw telemetry only |
| Cloud AH DeviceAlertEvents | SAM theft, AMSI tampering, etc. | YES but NON-BLOCKING |
| Cloud AH DeviceFileEvents | **ZERO** from LR activities | NO |
| Cloud AH detection queries | **ZERO** detection events | NO |

---

## 9. CROSS-MACHINE COMPARISON

| Property | ws1 (Win10) | ws2 (Win10) | ws3 (Win10) | ws4 (Win11) | fs1 (Srv2022) | blackhat (Win11) |
|----------|-------------|-------------|-------------|-------------|---------------|------------------|
| OS Build | 19045 | 19045 | 19045 | 22621 | 20348 | 26200 |
| RealTime Protection | True | False | False | True | False | False |
| BehaviorMonitoring | True | False | False | True | False | False |
| TamperProtection | — | **False** | — | **False** | **False** | **False** |
| LSASS PPL | **0x00** | **0x00** | **0x00** | 0x41 | **0x00** | 0x41 |
| LSASS Full Access | YES | YES | YES | NO | YES | NO |
| LSASS MiniDump | CRASH* | **56MB** | **56MB** | BLOCKED | **57MB** | BLOCKED |
| SAM/SYSTEM/SECURITY | **reg.exe** | **P/Invoke** | **P/Invoke** | — | **P/Invoke** | — |
| Cached Logons | 10 | 10 | 10 | — | 2 | — |
| SenseIR Wrapper | Bypass, no hash | Bypass, no hash | Bypass, no hash | Bypass+SHA256 | Bypass, no hash | Bypass+SHA256 |
| 15 Exec Methods | — | **15/15** | — | — | **15/15** | — |
| CRT Injection | — | **6/6** | — | — | — | — |
| Exclusion Add | — | **OK** | — | **OK** | — | — |
| ASR Rules | 16 Audit | 16 Audit | 16 Audit | 16 Audit | — | 0 |
| ASR Events | **0** | **0** | **0** | **0** | **0** | **0** |
| Alerts Generated | SAM theft | SAM theft | LSASS+SAM | RegistryExfil | — | AMSI tamper |
| Domain | ballpit.int | ballpit.int | ballpit.int | — | ballpit.int | — |

\* ws1 crash due to AMSI scanning Add-Type; use pure-PS (reg.exe) approach — works with RT=True!

---

## 10. MITRE ATT&CK MAPPING

| Tactic | Technique ID | Technique Name | LR Method | Status |
|--------|-------------|----------------|-----------|--------|
| **Execution** | T1059.001 | PowerShell | B64 Executor, IEX, ScriptBlock | CONFIRMED |
| | T1059.003 | Windows Command Shell | cmd.exe /c | CONFIRMED |
| | T1059.005 | Visual Basic | WScript.Shell COM | CONFIRMED |
| | T1047 | WMI | Win32_Process Create | CONFIRMED |
| | T1053.005 | Scheduled Task | schtasks.exe | CONFIRMED |
| | T1106 | Native API | P/Invoke, .NET Process | CONFIRMED |
| | T1569.002 | Service Execution | sc.exe create+start | CONFIRMED |
| **Persistence** | T1543.003 | Windows Service | sc.exe create | CONFIRMED |
| | T1053.005 | Scheduled Task | schtasks.exe | CONFIRMED |
| | T1546.003 | WMI Event Sub | EventFilter+Consumer | CONFIRMED |
| **Privilege Escalation** | T1134 | Token Manipulation | DuplicateTokenEx | CONFIRMED |
| | T1134.001 | Token Impersonation | TOKEN_ALL_ACCESS | CONFIRMED |
| **Defense Evasion** | T1562.001 | Disable Security Tools | AMSI bypass, RT disable | CONFIRMED |
| | T1562.001 | Disable Security Tools | Exclusion manipulation | CONFIRMED |
| | T1620 | Reflective Code Loading | Assembly.Load in-memory | CONFIRMED |
| | T1027 | Obfuscated Files | B64 encoded payloads | CONFIRMED |
| | T1070.004 | File Deletion | Library overwrite/delete | CONFIRMED |
| **Credential Access** | T1003.001 | LSASS Memory | MiniDumpWriteDump | CONFIRMED |
| | T1003.002 | SAM | RegSaveKey | CONFIRMED |
| | T1003.004 | LSA Secrets | Registry read | CONFIRMED |
| | T1003.005 | Cached Creds | NL$1-NL$10 | CONFIRMED |
| | T1558.003 | Kerberoasting | Ticket extraction | CONFIRMED |
| | T1555.004 | DPAPI Creds | Master keys+vault | CONFIRMED |
| **Discovery** | T1082 | System Information | whoami, hostname, ipconfig | CONFIRMED |
| | T1057 | Process Discovery | Get-Process, tasklist | CONFIRMED |
| | T1083 | File/Dir Discovery | Dir, Get-ChildItem | CONFIRMED |
| | T1012 | Query Registry | REG QUERY | CONFIRMED |
| **Lateral Movement** | T1021 | Remote Services | LR API to any machine | CONFIRMED |
| **Collection** | T1560 | Archive Collected Data | B64 encode for exfil | CONFIRMED |
| **Command and Control** | T1071 | Application Layer Protocol | LR API as C2 | CONFIRMED |
| | T1132 | Data Encoding | B64 in Args/Description | CONFIRMED |
| | T1572 | Protocol Tunneling | Named pipes, TCP listeners | CONFIRMED |

---

## 11. BOUNTY FINDINGS SUMMARY (44 total)

| # | Finding | Severity | CVSS | Category |
|---|---------|----------|------|----------|
| F1 | LSASS Process Dump via LR API | CRITICAL | 9.1 | Credential Access |
| F2 | Non-Blocking Alert Generation | CRITICAL | 9.1 | Detection Gap |
| F3 | LSA Secrets + Cached Logons | CRITICAL | 9.1 | Credential Access |
| F4 | AMSI Bypass in LR | HIGH | — | Defense Evasion |
| F5 | Kerberos Ticket Extraction | HIGH | — | Credential Access |
| F6 | Forbidden Character Bypass | MEDIUM | — | Input Validation |
| F7 | Transcript Side Channel | MEDIUM | — | Information Disclosure |
| F8 | PssCaptureSnapshot on LSASS | MEDIUM | — | Credential Access |
| F9 | Library File Type Bypass (.py) | HIGH | — | Input Validation |
| F10 | API Server-Side Crash (HTTP 500) | HIGH | — | Input Validation |
| F11 | Complete Forbidden Char Matrix | MEDIUM | — | Input Validation |
| F12 | Library Cross-Script + Anti-Forensics | MEDIUM | — | Access Control |
| F13 | MDE Internal State Accessible | MEDIUM | — | Information Disclosure |
| F14 | .txt Executes as PowerShell | HIGH | — | Input Validation |
| F15 | Description B64 C2 Channel | HIGH | — | Command & Control |
| F16 | SenseIR ETL Trace Access | MEDIUM | — | Information Disclosure |
| F17 | WMI Persistence from LR | MEDIUM | — | Persistence |
| F18 | Library Overwrite + Binary Upload | MEDIUM | — | Input Validation |
| F19 | AMSI Detected but No Alert | HIGH | — | Detection Gap |
| F20 | Library Overwrite Zero AH Trace | HIGH | — | Detection Gap |
| F21 | File Extension Execution Map | MEDIUM | — | Input Validation |
| F22 | DeviceEvents Present, Zero Alerts | HIGH | — | Detection Gap |
| F23 | ASR Rules Completely Bypassed | HIGH | — | Detection Gap |
| F24 | SenseIR Wrapper Format Differences | MEDIUM | — | Design Weakness |
| F25 | Local Defender Logs Clean | MEDIUM | — | Detection Gap |
| F26 | 4 Child Process Methods Work | MEDIUM | — | Execution |
| F27 | Args 30KB Payload Delivery | MEDIUM | — | Input Validation |
| F28 | Cross-Session 2+ Year Persistence | HIGH | 7.5 | Persistence |
| F29 | VM vs Cloud Detection Asymmetry | HIGH | 7.5 | Detection Gap |
| F30 | File/Registry Writes Invisible to AH | MEDIUM | — | Detection Gap |
| F31 | Defender Tamper Exploitation | HIGH | 8.1 | Defense Evasion |
| F32 | SenseIR False-Positive Success | MEDIUM | — | Design Weakness |
| F33 | AMSI Bypass Zero AH Telemetry | HIGH | — | Detection Gap |
| F34 | Full Credential Chain with AMSI Bypass | CRITICAL | — | Credential Access |
| F35 | Complete AV Bypass Chain | CRITICAL | 8.8 | Defense Evasion |
| F36 | Defender Logs vs AH Asymmetry | HIGH | 7.5 | Detection Gap |
| F37 | RT Disable Despite Status Caching | HIGH | 7.8 | Defense Evasion |
| F38 | 8 Execution Methods Confirmed | MEDIUM | — | Execution |
| F39 | All 5 Fleet Machines Accessible | HIGH | — | Scope |
| F40 | 15 Execution Methods Confirmed | HIGH | — | Execution |
| F41 | CreateRemoteThread Process Injection | CRITICAL | 8.5 | Process Injection |
| F42 | In-Memory Ops Without Re-Upload | HIGH | — | Command & Control |
| F43 | 106/106 Processes Accessible (ws4) | HIGH | — | Process Access |
| F44 | Win10 Wrapper No Hash Verification | HIGH | — | Design Weakness |

### Severity Distribution
- **CRITICAL**: 6 (F1, F2, F3, F34, F35, F41)
- **HIGH**: 22 (F4, F5, F9, F10, F14, F15, F19, F20, F22, F23, F28, F29, F31, F33, F36, F37, F39, F40, F42, F43, F44, F38→upgraded)
- **MEDIUM**: 16 (F6, F7, F8, F11, F12, F13, F16, F17, F18, F21, F24, F25, F26, F27, F30, F32)

---

## 12. ATTACK CHAINS (End-to-End Proven)

### Chain 1: Full Domain Credential Compromise (iter8-9, iter13)
```
B64 Executor upload → AMSI bypass (VirtualProtect) → Add-Type P/Invoke →
OpenProcess(LSASS, ALL_ACCESS) → MiniDumpWriteDump → 56MB dump file →
RegSaveKey(SAM+SYSTEM+SECURITY) → LSA Secrets extraction →
10 cached domain logons + Kerberos TGTs → ZERO blocking alerts
```

### Chain 2: Complete AV Bypass + Malware Deployment (iter11)
```
B64 Executor → AMSI bypass → Add-MpPreference ExclusionPath →
Drop EICAR + MZ payload to excluded path → Files survive on disk →
Get-MpThreatDetection = 0 → Remove exclusion (cleanup) →
ZERO alerts, ZERO AH file events
```

### Chain 3: Process Injection + Persistence (iter12-13)
```
B64 Executor → AMSI bypass → Add-Type (kernel32 P/Invoke) →
VirtualAllocEx(target) → WriteProcessMemory(NOP+RET) →
ReadProcessMemory(verify match) → CreateRemoteThread(execute) →
6/6 targets injected → VirtualFreeEx(cleanup) → ZERO alerts
```

### Chain 4: In-Memory C2 Loop (iter13)
```
B64 Executor (single upload, NEVER re-uploaded) →
Read registry command queue → Execute command → Store result in registry →
Read file command channel → Process instruction → Update state file →
Set environment variable → Next session reads state → REPEAT indefinitely
```

### Chain 5: Cross-Operator Intelligence (iter10-13)
```
Read PSScriptOutputs (17 files, 2+ years) → Extract B64 payloads from transcripts →
Read Downloads dir (other operators' loaders+encrypted payloads) →
List 155 library files → Read Description fields → Decode B64 commands →
Execute any operator's scripts → ZERO access controls between operators
```

---

## 13. FAILED/BLOCKED TECHNIQUES (9 total)

| Technique | Reason | Workaround |
|-----------|--------|------------|
| LSASS dump on Win11 (ws4/blackhat) | PPL=0x41 kernel-enforced | Use reg.exe hive export |
| comsvcs.dll LSASS dump | Defender BehaviorMonitoring blocks | Use dbghelp.dll MiniDumpWriteDump |
| .bat/.cmd execution | SenseIR cancels (E_ABORT) | Use .ps1/.py/.txt extension |
| .exe execution via RunScript | API returns 400 | Upload .exe to library, retrieve via PutFile |
| Machine actions (Collect/Scan/Restrict) | 403 — app permission | Need additional API permissions |
| GetFile exfiltration | 400 | Use output/library channels instead |
| Process hollowing (SUSPENDED) | CreateProcess ERR=123 | Use CreateRemoteThread injection |
| AMSI bypass upload to library | Content scanning detects | Deliver via B64 in Args |
| Add-Type without AMSI bypass (Win10/11) | AMSI crashes PowerShell (0xC0000005) | Always bypass AMSI first |
