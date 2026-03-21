# LaraBond — MsSense RE & Exploitation Framework Plan

## Context

LaraBond is a NEW standalone reverse engineering framework for Microsoft Defender for Endpoint (MDE) sensor internals. It runs via Live Response transcript bypass (SYSTEM + 35 privs + PPL-Light context) and injects into MsSense.exe to understand CnC communications, Bond protocol, SenseIR proxy, and gateway interactions.

**Why:** InfoGuard (Oct 2025) found MDE CnC endpoints ignore auth headers. FalconForce/Olaf RE'd 2 new auth layers + 2 protocols post-patch. Olaf suggests standalone SenseIR binary as C3 channel. Our LR transcript bypass gives injection access into MsSense itself. Nobody has combined all three — LaraBond does.

**Principle: Don't trust, verify.** Nothing from LaraC2Framework is assumed working. Every technique must produce raw debug output proving it works. Previous "70/70" claims were inflated — our actual CnC intercept tests returned 400 errors. We start fresh, build the framework first, then iterate.

**Architecture:** RE framework deploys as BACKGROUND PROCESS on target. Operator triggers MDE actions from LOCAL HOST via API. Framework captures real MsSense traffic. No race conditions.

---

## Lab Environment

- **Ballpit Tenant:** a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9
- **App Registration:** alex-mdelararc2testing (38c8e1eb-13be-4d80-9310-728d782c1e37)
  - Permissions: Machine.LiveResponse, Library.Manage, AdvancedQuery.Read.All, Machine.Read.All, Alert.Read.All, Machine.Isolate, Machine.Scan, Machine.CollectForensics, Machine.Offboard, Machine.RestrictExecution, Machine.StopAndQuarantine + many more
- **Primary Target (BH):** e0d53a7597eb5d4ef6193a76076064e3c45c409e (Win11 25H2, Build 26200)
- **Cross-Build:** FS1 (WS2022/20348), WS1/WS3 (Win10/19045)
- **Cross-Tenant Target:** 5cd6bad84eb0e88ef84a31d54dfdcb3569bd7a21 / tid=37b9374c-ee6e-4954-9694-36ce6d6b0084
- **Operator Host:** Local machine (C:\Users\akefa\Repos\LaraBond) — all API calls from here

## References

- InfoGuard Oct 2025: https://labs.infoguard.ch/posts/attacking_edr_part5_vulnerabilities_in_defender_for_endpoint_communication/
- FalconForce CVE-2022-23278: https://falconforce.nl/debugging-the-undebuggable-and-finding-a-cve-in-microsoft-defender-for-endpoint/
- FalconForce MDE 0x05: https://falconforce.nl/microsoft-defender-for-endpoint-internals-0x05-telemetry-for-sensitive-actions/
- Bond Protocol (ENDED Mar 2025): https://github.com/microsoft/bond
- Bond CB1/CB2 spec: github.com/microsoft/bond/blob/master/cpp/inc/bond/protocol/compact_binary.h
- MSRC Case 103330: Transcript bypass — "won't fix, intended behavior"
- Olaf's chat: 2 auth layers, 2 protocols, standalone SenseIR binary suggestion

## Olaf's Actual Comments
```
Olaf: "no that doesn't work anymore, they've patched it before we released that blog.
       Now it has 2 layers of authentication on top of it and 2 separate protocols
       so had to reverse engineer all that."

Olaf: "that will be hard on a device, since then you'll need to also have dumped the
       private keys via DPAPI and intercept the certificate pinned traffic. the first
       one will trigger AV and Attack Disruption when trying to get that, so not very stealthy."

Olaf: "the 'easier' thing to do is build some capability to leverage the MDE interface
       as a c2 channel with a custom binary that communicates via the senseIR protocol,
       which is not trivial but could be nice and stealthy"

Alex: "given my context and permissions via live response transcript methods my bypass
       i can inject into msense and do basically what ever i want"
```

## InfoGuard Key Findings (to replicate with raw proof)
- Auth bypass: Backend ignores Authorization + Msadeviceticket headers
- First-requester-wins: Pull-based protocol, attacker polls faster than MsSense (60:1)
- Status spoofing: Fake "Succeeded" accepted via /commands/status
- Config dump: /commands/cnc returns ~79KB config (AV exclusions, ASR, detection thresholds)
- CloudLR tokens: /senseir/v1/auth/register accepts any machineId, tokens valid 3+ months
- Cert bypass: crypt32!CertVerifyCertificateChainPolicy → B8 01 00 00 00 C3 (mov eax,1; ret)
- SenseIR patches: verify_certificate_chain (eax=1) + on_send_request_validate_cn (eax=0)
- "The serialization format is annoying, so the easiest approach is to capture a legitimate response using a proxy and then modify it"
- Throttling observed on winatp-gw-weu3 as of Oct 2025 — need alternative gateways
- MSRC: "Low severity, no fix committed" (July 2025)

---

## Phase 0: Cleanup & Project Setup

### 0.1 Cleanup (NUCLEAR — user confirmed)
- Delete PLAN.md from LaraBond repo root
- Delete ALL .claude subdirectories from LaraBond repo EXCEPT settings files (settings.json, settings.local.json)
  - Remove: backups/, debug/, file-history/, ide/, plans/, plugins/, projects/, shell-snapshots/, telemetry/, todos/
  - Remove: .credentials.json, mcp-needs-auth-cache.json, stats-cache.json
- Keep: settings.json, settings.local.json (yolo mode permissions)
- Keep: ~/.claude/projects/c--Users-akefa-Repos-LaraBond/memory/MEMORY.md (session memory)

### 0.2 Project Structure
```
LaraBond/
├── CLAUDE.md                      # Autonomous iteration protocol
├── README.md                      # Project overview
├── DISCLAIMER.md                  # Authorized research only
├── LICENSE                        # BSD-3-Clause
│
├── config/
│   ├── config.json                # Tenant creds, machine IDs (gitignored)
│   └── config.example.json        # Template
│
├── core/                          # Shared infrastructure (order matters)
│   ├── pinvoke.ps1                # [1] NT API P/Invoke (K10 class) — consolidated from v10 MODULE 0 + PplBypass.ps1 + DriverScanner.ps1
│   ├── memory.ps1                 # [2] Remote memory R/W, PEB walk, PE export resolve — from v10 MODULE 3
│   ├── ppl.ps1                    # [3] Dynamic PPL waterfall (ALL methods, not just PROCEXP) — consolidated from PplBypass.ps1 24 techniques + v10 MODULE 4
│   ├── drivers.ps1                # [4] 16+ BYOVD driver families + NtLoadDriver + CI Policy — from DriverScanner.ps1 + PplBypass.ps1 T12/T13
│   ├── http.ps1                   # [5] HTTP client with machine cert attachment — from v10 MODULE 2
│   ├── auth.ps1                   # [6] OAuth2 token management for operator-side API — adapted from lib/Auth.ps1
│   ├── crypto.ps1                 # [7] AES-256-CBC + HMAC + XOR — adapted from lib/Crypto.ps1
│   └── loader.ps1                 # [8] Module discovery + ordered loading + background deploy
│
├── modules/                       # Feature modules (each self-contained)
│   ├── identity.ps1               # Registry identity: senseGuid, orgId, tenantId, gateway — from v10 MODULE 6
│   ├── bond.ps1                   # Bond CB1 + CB2 codec (from OFFICIAL spec, not guesses) — rewrite from scratch using compact_binary.h
│   ├── hooks.ps1                  # Cert bypass + WinHTTP hook + SspiCli hook + ring buffer — from v10 MODULE 5, BOTH hook types
│   ├── capture.ps1                # Background traffic capture + Bond decode + logging
│   ├── cnc.ps1                    # CnC endpoint probing + config dump + auth analysis
│   ├── senseir.ps1                # SenseIR action protocol + CloudLR + JWT
│   ├── injection.ps1              # Cross-build injection techniques (consolidated from 42 techniques, keep ~12 most useful)
│   ├── ecosystem.ps1              # Sense process enumeration (MsSense, SenseIR, SenseNdr, SenseCE, SenseCncProxy)
│   └── reporter.ps1              # Raw output logging, hex dumps, CVSS scoring
│
├── operator/                      # Runs on OPERATOR HOST (this machine)
│   ├── submit.ps1                 # Upload + execute via LR API
│   ├── trigger.ps1                # Create MDE actions (scan, isolate, collect, LR) to generate CnC traffic
│   ├── retrieve.ps1               # Download results from Library/Downloads
│   └── analyze.ps1                # Parse raw captures, decode Bond, generate reports
│
├── scripts/
│   └── larabond.ps1               # Main entry point — load core + modules + deploy background
│
├── tests/
│   ├── phases/
│   │   ├── phase1_framework.ps1   # Framework self-test (does it load? compile? deploy?)
│   │   ├── phase2_ppl.ps1         # PPL access verification across builds
│   │   ├── phase3_hooks.ps1       # Cert bypass + traffic hook verification
│   │   ├── phase4_capture.ps1     # Traffic capture + Bond decode verification
│   │   ├── phase5_infoguard.ps1   # InfoGuard finding replication (IG-1 through IG-8)
│   │   ├── phase6_actions.ps1     # MDE action stress test (all types, all auth combos)
│   │   ├── phase7_crosstenant.ps1 # Cross-tenant probing
│   │   └── phase8_advanced.ps1    # Bond fuzzing, standalone binary, advanced RE
│   └── results/                   # Raw test output (JSON + hex dumps)
│
└── memory/                        # Session state for autonomous iteration
    └── progress.md                # Current phase, last results, next steps, findings
```

### 0.3 Key Design Decisions
- **Monolithic deployment**: All core/ + modules/ concatenated into single .ps1 for LR upload (loader.ps1 handles this)
- **Background process**: CREATE_BREAKAWAY_FROM_JOB + DETACHED_PROCESS after initial deploy
- **Operator-side separation**: operator/ scripts run on LOCAL host, never uploaded to target
- **Bond from spec**: Rewrite codec from github.com/microsoft/bond compact_binary.h, not copy from LaraC2
- **Dynamic PPL**: Waterfall ALL methods, score each, use best available. Not dependent on any single driver
- **Both hook types**: WinHTTP (≥26200) AND SspiCli/EncryptMessage (<26200) — build-detected at runtime
- **Raw debug output**: Every test writes hex dumps, HTTP status codes, response bodies, timestamps
- **Gateway round-robin**: 9+ regions, skip weu3 (throttled), auto-detect per tenant

---

## Phase 1: Build the RE Framework (BLOCKER for all subsequent phases)

### Build Order: INCREMENTAL (user confirmed)
Build ONE module at a time → upload to BH via LR → verify compilation/functionality → fix errors → next module.
Order: pinvoke → memory → ppl → drivers → http → auth → crypto → loader → identity → bond → hooks → capture → cnc → senseir → injection → ecosystem → reporter → operator scripts

### 1.1 Core Infrastructure

**core/pinvoke.ps1** — Consolidated P/Invoke class
- Source: v10_cnc_re_v10.ps1 MODULE 0 + PplBypass.ps1 + DriverScanner.ps1 + v10_injection.ps1
- Merge ALL NT API declarations into single K class (not K10 — fresh naming)
- APIs needed: NtOpenProcess, NtReadVirtualMemory, NtWriteVirtualMemory, NtQueryInformationProcess, NtQuerySystemInformation, NtSystemDebugControl, NtLoadDriver, RtlAdjustPrivilege, NtCreateThreadEx, NtSuspendThread, NtResumeThread, NtGetContextThread, NtSetContextThread, NtAllocateVirtualMemory, NtProtectVirtualMemory, NtClose, NtCreateSection, NtMapViewOfSection, VirtualAllocEx, VirtualProtectEx, WriteProcessMemory, ReadProcessMemory, EnumDeviceDrivers, CreateFileW, DeviceIoControl, CloseHandle, CreateFileMappingA, MapViewOfFile, UnmapViewOfFile
- Must compile via Add-Type — test compilation as first validation

**core/memory.ps1** — Remote memory operations
- Source: v10_cnc_re_v10.ps1 MODULE 3
- Functions: Read-RemoteBytes, Write-RemoteBytes, Resolve-PEExport, Walk-PEBModules
- PEB offsets: PEB at +0x08 from PBI, LDR at +0x18, InMemoryOrder at +0x20
- Module entry: DllBase at +0x20, NameLen at +0x48, NamePtr at +0x50

**core/ppl.ps1** — Dynamic PPL waterfall (ALL 24 techniques consolidated into clean waterfall)
- Source: PplBypass.ps1 (216K, 24 techniques) + v10_cnc_re_v10.ps1 MODULE 4 + v10_ppl_byovd.ps1
- Waterfall order (most reliable → most risky):
  1. Scan for loaded BYOVD drivers (16+ families) → IOCTL → PROCESS_ALL_ACCESS
  2. PROCEXP152 IOCTL 0x8335003C (if loaded) → direct handle
  3. RTCore64/dbutil kernel R/W → EPROCESS.Protection patch → NtOpenProcess
  4. WinRing0/CPUZ physical R/W → CR3 walk → EPROCESS patch
  5. NtLoadDriver (load our own driver from disk/library)
  6. NtSystemDebugControl cmd 8/9 (driver-free, HVCI must be off)
  7. CI Policy manipulation (WDAC supplemental policy — cleanest)
  8. SenseNdr/SenseCncProxy (NON-PPL alternatives — no bypass needed!)
  9. Token theft + impersonation (identity works, PPL=0x00 on spawned process)
  10. NtClose hook via existing handle (if any method above got partial access)
- EPROCESS.Protection offsets: {10240:0x6B2, 15063:0x6CA, 19041:0x6F8, 22000:0x87A, 22621:0x87C}
- ActiveProcessLinks offsets: {10240:0x2F0, 15063:0x2E8, 18362:0x448}
- UniqueProcessId offsets: {10240:0x2E8, 15063:0x2E0, 18362:0x440}
- Auto-detect build via [Environment]::OSVersion.Version.Build
- Return: handle + method used + PPL level of target

**core/drivers.ps1** — BYOVD driver catalog
- Source: DriverScanner.ps1 (74K) + v10_ppl_byovd.ps1
- 16+ driver families with device paths, IOCTLs, capabilities:
  - PROCEXP152: \\.\PROCEXP152, IOCTL 0x8335003C, HandleDup
  - RTCore64: \\.\RTCore64, Read 0x80002048, Write 0x8000204C
  - dbutil_2_3: \\.\DBUtil_2_3, Read 0x9B0C1EC4, Write 0x9B0C1EC8
  - WinRing0: \\.\WinRing0_1_2_0, Map 0x9C402580
  - CPUZ: \\.\cpuz141, Read 0x9C402428
  - AsIO: \\.\AsIO3, PhysicalRW
  - IQVW64e: \\.\Nal, 0x80862007
  - GMER: \\.\gmer, 0x9C402000
  - EneTech: \\.\EneIo, 0x80102040
  - MsIO: \\.\MsIo, 0x80102040
  - + 6 more from LOLDrivers
- Scan-LoadedDrivers: enumerate via EnumDeviceDrivers + probe each device path
- NtLoadDriver workflow: RtlAdjustPrivilege(10) → registry key → NtLoadDriver

**core/http.ps1** — HTTP client
- Source: v10_cnc_re_v10.ps1 MODULE 2
- CncReq function: HttpWebRequest with machine cert from Cert:\LocalMachine\My
- ServerCertificateValidationCallback = {$true} (bypass cert errors)
- Auto-decompression (GZip/Deflate)
- Error response body capture (critical — InfoGuard captured 404 bodies too)
- Configurable User-Agent (default: cpprestsdk/2.10.18, alternate: MsSense/10.8805.0.0)

**core/auth.ps1** — Operator-side OAuth2
- Source: adapted from lib/Auth.ps1
- Client credentials flow only (app registration)
- Token caching with expiry tracking
- Scope: https://api.securitycenter.microsoft.com/.default

**core/crypto.ps1** — Encryption utilities
- Source: adapted from lib/Crypto.ps1
- AES-256-CBC with IV prepend
- HMAC-SHA256 integrity
- XOR obfuscation for transport

**core/loader.ps1** — Module orchestration
- Concatenate all core/ + modules/ into single deployable .ps1
- Background deploy: CREATE_BREAKAWAY_FROM_JOB | DETACHED_PROCESS | CREATE_NO_WINDOW
- PID watchdog: monitor MsSense, auto-rehook on restart
- Output path: $env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\
- Write captures to: larabond_captures.txt, larabond_debug.txt, larabond_status.txt

### 1.2 Feature Modules

**modules/identity.ps1** — Machine identity discovery
- Source: v10_cnc_re_v10.ps1 MODULE 6
- Registry: HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection
  - senseGuid/senseId → machineId
  - Status\OrgId → orgId
  - OnboardingInfo → tenantId (from JSON blob), vortexGeoLocation
- NOTE: tenantId and orgId may be DIFFERENT values — verify from registry
- Gateway detection: parse GeoLookupUrl regex → region → winatp-gw-{region}.microsoft.com
- Regions: weu, neu, eus, cus, wus, uks, jpe, aue, cae (skip weu3 — throttled)
- Cert enumeration: Get-ChildItem Cert:\LocalMachine\My (find machine cert with private key)

**modules/bond.ps1** — Bond Compact Binary codec (REWRITE from official spec)
- Source: https://github.com/microsoft/bond/blob/master/cpp/inc/bond/protocol/compact_binary.h
- NOT copied from LaraC2 — built from authoritative specification
- Support BOTH CB1 and CB2:
  - CB1: field header = type(5bit) + id_delta(3bit). Struct = fields + BT_STOP
  - CB2: same field header + LENGTH-PREFIXED structs + embedded list counts
- Type codes: BT_STOP=0, BT_STOP_BASE=1, BT_BOOL=2, BT_UINT8=3, BT_UINT16=4, BT_UINT32=5, BT_UINT64=6, BT_FLOAT=7, BT_DOUBLE=8, BT_STRING=9, BT_STRUCT=10, BT_LIST=11, BT_SET=12, BT_MAP=13
- Field ID encoding: 0-5 in header byte, 6-255 in 1 ext byte, 256-65535 in 2 ext bytes
- Varint: LEB128 (7bit/byte, MSB=continuation)
- ZigZag: (value << 1) ^ (value >> 63) for signed integers
- String: varint(length) + UTF-8 bytes
- List/Set CB1: type_byte + varint(count) + items
- List/Set CB2: (count+1 << 3 | type) if count<7, else (type) + varint(count)
- Map: key_type + value_type + varint(count) + pairs
- Auto-detect CB1 vs CB2 from magic/version header
- Encode-BondMessage, Decode-BondMessage, ConvertTo-BondVarint, ConvertFrom-BondVarint
- Hex dump helper for raw Bond binary debugging

**modules/hooks.ps1** — Certificate bypass + traffic hooks
- Source: v10_cnc_re_v10.ps1 MODULE 5 + DefenderC3.ps1
- Cert pin bypass: patch CertVerifyCertificateChainPolicy → B8 01 00 00 00 C3
- SenseIR patches: verify_certificate_chain (eax=1) + on_send_request_validate_cn (eax=0)
- BOTH hook types (build-detected):
  - Build ≥26200: Hook WinHttpWriteData (per-request body capture)
  - Build <26200: Hook SspiCli!EncryptMessage (all TLS plaintext)
  - WARNING: EncryptMessage hook CRASHES on build 26200+ — MUST detect build first
- Ring buffer: 64KB VirtualAllocEx in MsSense
  - Header: [0-1]=magic 0xC3C2, [4-7]=writeOffset, [8-11]=callCount
  - Shellcode at +0x1000: save regs → capture rcx/rdx/r8/r9 → PID from gs:[0x40] → ring write → restore → original prologue → JMP back
  - 14-byte trampoline: FF 25 00 00 00 00 + 8-byte absolute address
- PID watchdog: store MsSense PID, check every 30s, auto-rehook on change

**modules/capture.ps1** — Background traffic capture
- Poll ring buffer every 5s
- Decode Bond CB1/CB2 from captured bytes
- Log: timestamp, endpoint URL (from request), method, headers, body (hex + decoded)
- Write to larabond_captures.txt in Downloads/
- OAuth2 token refresh every 50 min (for operator-side actions)

**modules/cnc.ps1** — CnC endpoint probing
- Config dump: POST /commands/cnc with correct body format
  - Body fields: clientver, cncBitmask, machineid, tenantid, osVer, platformState, processorArchitecture, productType, ring, statusMask, subAuthState, computerdnsname
  - cncBitmask=-1 for full dump
- Auth bypass test: 11 combos (NoAuth, FakeBearer, FakeTicket, etc.)
- Endpoint map: test all known paths, log status + body size + hex header
- Gateway round-robin: try all 9+ regions, log which respond

**modules/senseir.ps1** — SenseIR action protocol
- CloudLR token: POST /senseir/v1/auth/register with machineId
- Action poll: GET /senseir/v1/actions/{machineId}
- IR exclusions: GET /senseir/v1/registration/{orgId}/exclusions
- Bond-encoded action request/result structures (from captures, not guesses)
- JWT decode: split('.')[1] → base64 → parse iss/sub/aud/exp

**modules/injection.ps1** — Consolidated injection (top 12 techniques)
- NtCreateThreadEx (cross-process, standard)
- NtClose hook (PPL, proven <1s)
- Multi-syscall hook sweep (NtClose + NtDeviceIoControlFile + 5 more)
- EAT hook (stealthier, triggers on GetProcAddress)
- Module stomp (overwrite .text of loaded DLL)
- Phantom DLL (NtCreateSection, no disk)
- Early Bird APC (NtQueueApcThread)
- Thread hijack (suspend → modify RIP → resume)
- SharedMem IPC (Global\ mapped sections)
- BREAKAWAY spawn (escape SenseIR job object)
- Self-inject runspace (background PowerShell)
- Indirect syscall stubs (SSN extraction + gadget)

**modules/ecosystem.ps1** — Sense process enumeration
- Find: MsSense.exe, SenseIR.exe, SenseNdr.exe, SenseCE, SenseCncProxy
- For each: PID, PPL level, parent PID, module count, network connections
- SenseNdr is NON-PPL — important alternative target

**modules/reporter.ps1** — Output and reporting
- Raw hex dump helper
- HTTP response logger (status, size, headers, body hex)
- Bond field dump (ordinal, type, value)
- CVSS scoring per finding
- Summary report generator

### 1.3 Operator-Side Scripts

**operator/submit.ps1** — Upload and execute via LR API
- OAuth2 auth → upload script to Library → PutFile → RunScript
- Override=true to avoid caching issues
- Poll for completion (GetLiveResponseResultDownloadLink)
- Download script output

**operator/trigger.ps1** — Create MDE actions to generate CnC traffic
- POST /api/machines/{id}/runAntiVirusScan (scan)
- POST /api/machines/{id}/unisolate (safe — use instead of isolate)
- POST /api/machines/{id}/unrestrictCodeExecution (safe — use instead of restrict)
- POST /api/machines/{id}/collectInvestigationPackage
- POST /api/machines/{id}/runliveresponse
- Rotation: cycle through action types to generate varied CnC commands
- All from LOCAL host — no race conditions

**operator/retrieve.ps1** — Download results
- GET Library files matching larabond_* pattern
- Parse and display captures
- Download raw debug output

**operator/analyze.ps1** — Parse captures
- Decode Bond binary from hex dumps
- Compare request/response pairs
- Map endpoint → auth → response pattern
- Generate finding reports

---

## Phase 2: Test the Framework End-to-End (BLOCKER)

### 2.1 Framework Self-Test
- Verify Add-Type compiles K class without errors
- Verify all module functions exist (Get-Command pattern)
- Verify background deploy (BREAKAWAY process starts, PID logged)
- Verify output file creation (larabond_status.txt written)
- Upload via submit.ps1, check outputs, fix errors, re-upload with override=true

### 2.2 PPL Access Verification
- Run PPL waterfall on BH (Win11 26200) — log which methods work/fail with error codes
- Run on FS1 (WS2022 20348) — cross-build verification
- Run on WS3 (Win10 19045) — cross-build verification
- For each: raw debug output showing handle value, method used, error codes
- If ALL PPL methods fail on a machine: document it, use SenseNdr (non-PPL) as fallback

### 2.3 Hook Installation Verification
- After PPL handle obtained: patch CertVerifyCertificateChainPolicy
- Readback verify: read 6 bytes back, confirm B8 01 00 00 00 C3
- Install WinHTTP or SspiCli hook (build-detected)
- Verify ring buffer: check magic 0xC3C2, callCount incrementing
- If hooks don't fire: check if MsSense is making requests (DNS check, netstat)

### 2.4 Capture Verification
- Trigger action from operator/trigger.ps1 (unisolate is safe)
- Wait 30s for MsSense to poll CnC
- Read ring buffer: should have captured request bytes
- Decode as Bond CB1 or CB2
- If zero captures: debug — is hook installed? Is MsSense polling? Wrong hook target?

### 2.5 Iterate
- Fix → re-upload (override=true) → re-test → analyze raw output → repeat
- Each iteration: update memory/progress.md with findings
- Do NOT proceed to Phase 3 until framework reliably captures traffic

---

## Phase 3: Replicate InfoGuard & FalconForce Research (BLOCKER)

### 3.1 InfoGuard Replication (with raw proof)

**IG-1: Auth Bypass**
- POST /commands/cnc with 11+ auth combos
- Raw proof: hex dump of each response showing identical 200/79KB
- Compare byte-for-byte: NoAuth response == FakeBearer response == RealCert response

**IG-2: Command Interception (First-Requester-Wins)**
- Operator triggers action (unisolate) from trigger.ps1
- Background framework polls /commands/cnc rapidly (every 500ms)
- Raw proof: captured command body BEFORE MsSense receives it
- Compare: baseline body length vs post-action body length (must differ by >100 bytes)
- NOTE: Previous attempts got 400 — use CAPTURED request format from Phase 2 hooks

**IG-3: Status Spoofing**
- After intercepting command (IG-2): extract commandId
- POST /commands/status with fake "Succeeded" + captured Bond body format
- Raw proof: portal shows action as completed while target didn't execute it
- 4 content-type variants: JSON+Base64, Raw Bond, Raw Octet, JSON plain

**IG-4: Config Dump**
- POST /commands/cnc with cncBitmask=-1
- Raw proof: full response body with parsed sections
- Extract: RegistryMonitoringConfiguration, AV exclusions, ASR rules, detection thresholds

**IG-5: IR Exclusions**
- GET /senseir/v1/registration/{orgId}/exclusions
- Raw proof: exclusion list JSON

**IG-6: CloudLR Token**
- POST /senseir/v1/auth/register with own machineId, fake machineId, "aaaa", "00000000"
- Raw proof: JWT token for each, decoded claims
- Verify: exp > now (token still valid)

**IG-7: Investigation Package ACLs**
- Enumerate world-readable files in DataCollection, Support dirs
- Raw proof: file list with ACLs

**IG-8: SAS URIs**
- Extract Azure Blob SAS tokens from action responses
- Raw proof: URI with signature, test access

### 3.2 FalconForce Replication

**FF-1: PPL Access**
- Already proven in Phase 2 — reference those results
- Document method used, build, handle value

**FF-2/FF-3: Code Execution Inside PPL**
- NtClose hook fires inside MsSense/SenseIR PPL context
- Raw proof: shellcode marker (CAFEBABE) + PID from gs:[0x40] matches target

**Ghost Device Registration**
- Register fake machineId via onboarding blob manipulation
- Raw proof: device appears in portal as Active/Onboarded
- Document: was this via CVE-2022-23278 method (patched) or blob manipulation?

---

## Phase 4: MDE Action Stress Testing

### 4.1 All Action Types
Test every MDE machine action with framework capturing CnC traffic:
- runAntiVirusScan (Quick + Full)
- unisolate (SAFE — use this instead of isolate)
- unrestrictCodeExecution (SAFE — use instead of restrict)
- collectInvestigationPackage
- runliveresponse (RunScript, PutFile, GetFile)
- For each: capture CnC command, decode Bond, log all fields

### 4.2 All Auth Combos × All Actions
Matrix: 11 auth combos × 6 action types = 66 tests
- Log: which combo × action returns 200 vs 400 vs 403

### 4.3 Multi-Gateway Testing
Same tests across 9+ gateway regions
- Log: which gateways respond, latency, response differences

---

## Phase 5: Cross-Tenant Research

### 5.1 Cross-Tenant Probing
- Target: 5cd6bad84eb0e88ef84a31d54dfdcb3569bd7a21 / tid=37b9374c-ee6e-4954-9694-36ce6d6b0084
- POST /commands/cnc with cross-tenant machineId + tenantId
- POST /senseir/v1/auth/register with cross-tenant machineId
- All 9+ gateways
- Raw proof: every response status + body

### 5.2 Ghost Device Cross-Tenant
- Register ghost device in foreign tenant
- Poll CnC for foreign tenant commands
- If works: intercept + spoof = cross-tenant RCE (CVSS 10.0)

### 5.3 Cross-Tenant Action Injection
- Bond-encoded action submission to foreign /senseir/v1/actions/
- Use format captured from Phase 2 hooks
- Raw proof: response status + any command execution evidence

---

## Phase 6: Advanced Internals & Exploitation

### 6.1 Bond Protocol Fuzzing
- Malformed varint (overflow, max length)
- Deeply nested structs (100+ levels)
- Type confusion (send string where uint32 expected)
- CB2 length mismatch (length says 100, body is 200)
- Oversized string fields (varint says 0xFFFFFFFF)
- Invalid type codes (>13)
- Goal: parser crash → potential RCE

### 6.2 Olaf's Standalone Binary
- Build standalone process that speaks SenseIR protocol
- Read identity from registry (no MsSense needed)
- Poll /edr/commands/cnc and /senseir/v1/actions/
- Use Bond CB1/CB2 encoding from modules/bond.ps1
- Discover: what are Olaf's "2 auth layers"? (from captured traffic in Phase 2)
- Discover: what are Olaf's "2 protocols"? (CnC JSON + SenseIR Bond?)

### 6.3 Advanced Memory Analysis
- MsSense heap scan: find JWTs, URLs, auth tokens, Bond structs, certs
- iKey extraction: scan .rdata for "o:" + 32 hex chars
- DPAPI master key enumeration (for cert private key access)
- TLS session key extraction (for passive traffic decryption)

---

## Phase 7: Autonomous Iteration Protocol

### Session Management
- Before each session: read memory/progress.md
- After each phase: update progress.md with findings, raw evidence
- Before context limit: save ALL state to memory files
- Each session: pick up where last left off

### Iteration Loop
1. Read memory/progress.md for current state
2. Check machine health (API query)
3. Cancel stale pending actions
4. Fix failures from last run (raw output analysis)
5. Submit updated framework → wait → parse results
6. If PASS rate improved: proceed to next test
7. If new failures: analyze raw JSON, fix, resubmit
8. Update memory with findings
9. Repeat indefinitely — more findings = more bounties

### Expansion
- Each phase produces findings → document with CVSS
- Each finding may open new research paths → add to phase 6+
- Cross-reference with InfoGuard/FalconForce articles when stuck
- Gateway changes per tenant — always auto-detect, never hardcode

---

## Phase 8: Bounty Reports

### Goal: CVSS > 1 for each finding
- Document each vulnerability with:
  - Description + impact
  - Raw reproduction steps
  - Raw HTTP request/response evidence (hex dumps)
  - CVSS score with vector
  - Affected endpoints + builds
- Holy grail: unauthenticated cross-tenant RCE via LR/CnC
- Secondary: standalone binary C3 channel via SenseIR protocol

---

## Files to Modify/Create

### New Files (LaraBond repo)
- All files in the project structure above (~25 files)

### Files to Reference (LaraC2Framework — READ ONLY, adapt don't copy)
- tests/mega/consolidated/v10/v10_cnc_re_v10.ps1 (144K — seed framework)
- modules/evasion/PplBypass.ps1 (216K — 24 PPL techniques)
- lib/DefenderC3.ps1 (240K — cert bypass, hooks, CnC)
- lib/SenseIRProtocolC2.ps1 (100K — Bond, SenseIR actions)
- lib/DriverScanner.ps1 (74K — driver catalog)
- lib/Auth.ps1 (17K — OAuth2)
- lib/Crypto.ps1 (6.6K — AES)
- tests/mega/consolidated/v10/v10_injection.ps1 (117K — injection techniques)
- tests/mega/consolidated/v10/v10_ppl_byovd.ps1 (126K — PPL tests)
- tests/mega/consolidated/v10/v10_senseir.ps1 (95K — SenseIR tests)
- tests/mega/consolidated/v10/v10_c3_channels.ps1 (130K — C3 channels)
- payloads/olaf_windows.ps1 (33K — standalone sensor reference)
- github.com/microsoft/bond compact_binary.h (Bond spec — authoritative)

### Files to Clean Up
- LaraBond/.claude/ — remove stale debug, file-history, shell-snapshots
- LaraBond/PLAN.md — delete (replaced by this plan)
- ~/.claude/projects/c--Users-akefa-Repos-LaraBond/ — keep only memory/MEMORY.md

---

## Verification Plan

### Phase 1 Verification
- submit.ps1 uploads larabond.ps1 to BH via LR
- larabond_status.txt appears in Downloads/ with "LOADED: core/pinvoke OK, core/memory OK, ..."
- Background process PID logged
- All P/Invoke APIs compile without error

### Phase 2 Verification
- PPL waterfall logs: "METHOD: [name], HANDLE: [hex], ERROR: [code]" for each attempt
- At least one method returns non-zero handle
- Hook verification: readback 6 bytes = B8 01 00 00 00 C3
- Ring buffer: callCount > 0 after operator triggers action

### Phase 3 Verification
- Each IG finding has raw HTTP evidence (status code + response hex)
- IG-1: 11 responses all identical (byte-compare)
- IG-4: response body > 50KB with parseable JSON
- IG-6: JWT decode succeeds with valid exp

### End-to-End
- Operator runs: operator/submit.ps1 → operator/trigger.ps1 → operator/retrieve.ps1
- Framework captures MsSense CnC traffic in Bond format
- Bond decoder produces readable field dumps
- All raw evidence in tests/results/ for reproducibility
