# LaraC2 v10 — PRODUCTION OST FRAMEWORK: COMPLETE REBUILD FROM SCRATCH
# Mar 1 2026 | CLEAN SLATE — consolidate, archive, rebuild, stress test everything
#
# ============================================================================
# CONTEXT: WHY THIS PLAN EXISTS
# ============================================================================
#
# LaraC2 is an MDE-native C2/C3/Stage-1 framework where Microsoft Defender IS
# the C2 server and Microsoft IS the teamserver. No external infrastructure.
# LR transcript = agent. Library API = C2 channel. Onboarding = initial access.
# Offboarding = EDR killer. SenseIR process = beacon host.
#
# Previous sessions (S69-S74, v6-v9) produced 828 result files, 302 test cases
# across 14 modules, 86,000+ lines of framework code. But results are fragmented,
# some tests only ASSESS (don't execute), coverage has gaps, and modules need
# consolidation into a production-ready stress test suite.
#
# This plan: START OVER. Archive old tests. Rebuild 12 modules from scratch.
# Every test EXECUTES something real. No cached results trusted.
# Chain everything E2E for production C2/C3/Stage-1 verification.
#
# ============================================================================
# FULL AUDIT SUMMARY (what we have, what works, what's missing)
# ============================================================================
#
# === V8 BH FINAL SCORES (Mar 1 2026) ===
# v8_baseline:       19/1/0  (B15 LSASS PPL=0x41 denied)
# v8_injection:      26/0/0  PERFECT
# v8_exploitation:   24/0/0  PERFECT
# v8_senseir:        20/0/0  PERFECT
# v8_c3_channels:    24/1/0  (C2 Library mailbox timing)
# v8_research:       20/0/0  PERFECT
# v8_ppl_byovd:      18/2/2  (P6 driver probe, P13 NtSysDbgCtl)
# v8_persistence:    26/4/0  (R1,R10,R13,R16 MDE auto-remediation)
# v8_combos:         27/3/0  (E4,E13,E26)
# v9_initial_access: 19/1/0  (IA7 MOTW)
# v9_multihoming:    15 tests BUILT, NEVER EXECUTED
# BH TOTAL: 223/12/2 = 93.3% (239 tests)
#
# === CROSS-BUILD (v8 partial) ===
# WS1:  130/5/3  (94.9%) — 6 modules
# WS3:  89/1/0   (98.9%) — 4 modules
# FS1:  59/5/0   (92.2%) — 3 modules
# LNX1: 31/0/2   (93.9%) — 2 bash modules
# macOS: ZERO (offline since Oct 2025)
#
# === FRAMEWORK SIZE (86,000+ lines) ===
# lib/:           22,902L  23 files (PayloadBuilder 5227L, DefenderC3 3384L, etc.)
# modules/evasion/: ~13,000L 14 files (AdvancedInjection 2880L, PplBypass 4073L)
# modules/creds/:  ~18,700L 18 files (LsassRead 1991L, KerberosOps 3624L)
# modules/lateral/: ~8,500L 11 files (Socks5Proxy 1764L, NtlmRelay 993L)
# implant/:       10,556L  7 files (Persistence 8007L, ImplantBeacon 858L)
#
# === GAPS (what's NOT tested) ===
# - v9_multihoming: BUILT but NEVER EXECUTED (15 tests, 0 results)
# - Real MH blob swap: NEVER done (blobs available in repo)
# - AzureAttacks, CloudCreds, ChromeDump, TpmBitlocker: NOT in stress tests
# - NtlmCapture, NtlmRelay, Socks5Proxy full operational: NOT tested
# - UacBypass (8 methods): NOT tested
# - CertAbuse ADCS ESC1-ESC8: NOT tested
# - ShadowCreds, ADConnect: NOT tested
# - 20+ Deploy-* functions in Persistence.ps1: NOT individually tested
# - macOS: ZERO execution we have previous baselines build eitherway
# - BYOVD: Scans only, never loaded/exploited a real driver
# - Domain tests: Run in WORKGROUP context, no real domain exploitation
# - Cross-reboot: Never actually rebooted to verify persistence survives
#
# === BUGS FIXED (carry forward — all resolved) ===
# 1. CFG 0xC0000409: NtCreateThreadEx instead of CreateThread
# 2. WinHTTP 0xC0000005: API calls BEFORE WinHTTP probing
# 3. Bond byte[]: List[byte] for PS5
# 4. PEB walk: self-fallback when SenseIR PPL
# 5. NtCreateSection: AllocHGlobal for PLARGE_INTEGER
# 6. EventLog C6: pipe delimiter, Properties[0].Value
# 7. LSASS: descending OpenProcess + PPL probe class 61
# 8. TokenSteal: non-PPL processes first
# 9. LOLBins → NtProcFind/NtIdentity/.NET
# 10. AH: securitycenter scope (not security.microsoft.com)
# 11. OAuth v2.0, Library multipart, 500ms delays, GCHandle pin
#
# ============================================================================
# ARCHITECTURE (OPERATOR PERSPECTIVE — WHAT WE'RE BUILDING)
# ============================================================================
#
# Operator VM (LaraC2.ps1)
#   → MDE API (OAuth2 auth, Library = C2 server, Microsoft = teamserver)
#     → PayloadBuilder generates OS-specific implant (Win/Linux/macOS)
#       → InitialAccess wraps in dropper (PS1/BAT/HTA/LNK/ISO/etc.)
#         → embeds: MH checks, EDR coexist, blob swap, state save/restore
#           → LOCAL: payload drops blob + restarts Sense (we have admin via lr admin)
#           → REMOTE: LR session → PutFile blob → RunScript onboard
#     → LR Transcript Session (SYSTEM, 35/35 privs, AMSI bypass, native API)
#       → SELF-PARENT INJECT into SenseIR (#1 architectural question)
#         → Beacon in memory (beaconId, sleep, jitter, channels, state)
#           → C2 = LOCAL FILE I/O (Downloads folder, NOT API tokens)
#             → Sleep/Wake (SleepMask XOR, NtDelayExecution)
#               → State persistence (Library cloud, zero local artifacts)
#
# Beacon reads: Downloads\mde_diag_mbox_cmd_* (local file I/O)
# Beacon writes: Downloads\mde_diag_mbox_resp_* (local file I/O)
# Operator uploads: via MDE Library API (external)
# ZERO network calls from beacon. Transparent to operator.
# If beacon dies: new LR → reinject → resume from Library state
#
# MULTIHOMING MODES:
# 1. OFFBOARD+SWAP: Save victim blob → offboard blob → Sense stops →
#    attacker onboard blob → Start-Service → verify → operate → restore
# 2. DUAL-SPLIT: Both tenant configs simultaneously
# 3. EDR-KILL: Offboard permanently (EDR killer equivalent), restore later
# 4. SINGLE-HOME: Standard operation on attacker tenant (already onboarded)
#
# MH STATE TO SAVE/RESTORE:
# - Registry: Policy\OnboardingInfo, Status\OrgId, Status\OnboardingState
# - SCM: Sense service config + recovery options
# - Intune/MDM enrollment status
# - GPO: ForceDefenderPassiveMode, DisableRealtimeMonitoring
# - Defender config: passive mode, RTP, ASR rules
#
# ============================================================================
# LAB ENVIRONMENT
# ============================================================================
#
# Attacker tenant: a92a42cd (ballpit) | AppId: 38c8e1eb
# Secret: wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD
# Victim tenant: testscripts (offboard/onboard scripts in repo blobs/)
# AES: vHjb1XXweNDtnreBaEucfuFIkYiJAuTvpIG7Fx5nJ0M=
# Domain: ballpit.int\elk-adm / Pass123!
#
# BH:   e0d53a75 (Win11 26200) — PRIMARY, local admin, disposable
# FS1:  9f0a2563 (WS2022 20348) | WS1: ac8ab94c (Win10 19045)
# WS3:  fb01df39 (Win10 19045)
# LNX1: 0cc2583d (Ubuntu 24) | LNX2: 8e759f8c (Ubuntu 24)
# MAC:  f773c9e7 (OFFLINE)
#
# Machine health: DeviceInfo AH query (NOT /api/machines lastSeen)
# Blobs: blobs/extracted_blobs.json (ballpit_onboard 7292ch, ballpit_offboard)
#
# ============================================================================
# v10 MODULE ARCHITECTURE — 12 CATEGORIES, ~300 TESTS
# ============================================================================
#
# PHASE A modules (BH stress test — via LR transcript):
#   1. v10_baseline      — 25 tests: 5-phase workflow + beacon + cross-session
#   2. v10_exploitation   — 30 tests: creds + USE + lateral + collection
#   3. v10_senseir       — 22 tests: EDR control + cert + Bond + Olaf + CnC
#   4. v10_injection     — 30 tests: ALL techniques + UDRL + sleep obfuscation
#   5. v10_c3_channels   — 28 tests: ALL comms + tunneling + proxy operational
#   6. v10_ppl_byovd     — 25 tests: generic PPL framework + BYOVD + driver-free
#   7. v10_persistence   — 35 tests: ALL methods + lifecycle + cross-reboot
#   8. v10_combos        — 35 tests: E2E chains + ALL engagement scenarios
#
# PHASE A modules (BH LOCAL execution — NOT via LR):
#   9. v10_multihoming   — 20 tests: REAL blob swap + SH + EDR + dual-split
#  10. v10_initial_access — 22 tests: payload gen + dropper formats + callbacks
#
# PHASE A modules (BH via LR — beacon-specific):
#  11. v10_beacon        — 20 tests: autonomous beacon + heartbeat + failover
#  12. v10_opsec         — 18 tests: alert matrix + cleanup + artifact audit
#
# PHASE B modules (cross-OS):
#  13. v10_linux.sh      — 25 tests: bash baseline + C3 + inject + persist
#  14. v10_macos.sh      — 20 tests: bash baseline + C3 + persist (when online)
#
# TOTAL: ~375 tests across 14 modules
#
# ============================================================================
# MODULE 1: v10_baseline (25 tests) — CORE WORKFLOW GATE
# ============================================================================
# Every other module depends on this. Must pass B5 self-parent inject.
# Tests from scratch — don't trust v8 results.
#
# B1:  OAuth2 auth + fleet discovery (DeviceInfo AH, NOT /api/machines)
# B2:  LR context: SYSTEM identity + 35 privileges via RtlAdjustPrivilege
# B3:  AMSI patch (AmsiScanBuffer mov eax,1;ret) + ETW patch
# B4:  Parent chain: find SenseIR PID via NtQuerySystemInformation class 5
# B5:  SELF-PARENT INJECT into SenseIR (NtCreateThreadEx, survive LR close)
# B6:  MsSense PPL probe (OpenProcess descending + class 61 query)
# B7:  Self-inject fallback (when SenseIR PPL blocks cross-proc)
# B8:  WMI process spawn as fallback (breakaway process)
# B9:  Library C2 multipart upload + GET content + 3-cycle roundtrip
# B10: SleepMask XOR + NtProtect RW→NoAccess→RX cycle (5 steps)
# B11: Cross-session 4-channel (Library+Registry+File+EnvVar)
# B12: State save to Library cloud + restore from Library
# B13: Cross-reboot readiness (Sense auto-start + Library state check)
# B14: LSASS direct access (OpenProcess ALL_ACCESS from LR breakaway)
# B15: DNS resolution (6 gateways) + TCP port probe
# B16: Heartbeat RTT cycle (Library upload → read → measure latency)
# B17: Multi-command queue (3 cmds queued, executed in order)
# B18: Beacon lifecycle: SleepMask → Fiber → Timer → ThreadDescription
# B19: Transcript engine integration (WMI+pipe+transcript chain)
# B20: NtProcFind validation (PID@80, ImageName@56, GCHandle pin)
# B21: BeaconGate SSN extraction + EDR hook scan (494 SSNs expected)
# B22: WDigest credential enable (g_fParameter_UseLogonCredential patch)
# B23: KnownDlls unhook (ntdll .text compare, 65536B scan)
# B24: Full cleanup (zero artifacts, all handles closed)
# B25: OPSEC score (AH alert query + categorize)
#
# GATE: B5 must PASS before any other module runs.
# Target: 25/0/0
#
# ============================================================================
# MODULE 2: v10_exploitation (30 tests) — CREDS → USE → LATERAL → COLLECT
# ============================================================================
# Not just "can we resolve the API" — actually EXECUTE each operation.
# Extract real creds, USE them for lateral, COLLECT artifacts.
#
# G1: CREDENTIAL EXTRACTION (X1-X6)
# X1:  LSASS direct memory read (MZ header + sekurlsa credential scan)
# X2:  SAM hive dump via SeBackup privilege (NtCreateFile + NtReadFile)
# X3:  LSA secrets from registry (SECURITY hive, decrypt with boot key)
# X4:  Token enumeration (all processes, list privileges + integrity)
# X5:  Token steal + duplicate (spoolsv/svchost → impersonate)
# X6:  MakeToken (CreateProcessWithLogon with extracted creds)
#
# G2: CREDENTIAL USE (X7-X10)
# X7:  Chrome/Edge credential extraction (SQLite + DPAPI decrypt)
# X8:  CredentialVault + Windows Credential Manager dump
# X9:  DPAPI masterkey extraction + blob decryption
# X10: Bearer token USE (extracted JWT → API call with stolen identity)
#
# G3: KERBEROS + AD (X11-X14)
# X11: Kerberoast (SPN scan → TGS request → hash extraction)
# X12: AS-REP roasting (no pre-auth accounts)
# X13: Ticket list + export (kirbi format)
# X14: LDAP enum (users/groups/GPOs/trusts/ACLs via ADSI)
#
# G4: ADVANCED CREDS (X15-X18)
# X15: ADCS cert abuse (ESC1 template request if available)
# X16: LAPS password read (ms-LAPS-Password via LDAP)
# X17: Azure token extraction (az CLI, managed identity, PRT)
# X18: DCSync assess (DRS GetNCChanges via native LDAP)
#
# G5: LATERAL MOVEMENT (X19-X24)
# X19: WMI remote exec (Win32_Process Create via DCOM)
# X20: WinRM via native WinHTTP (not Test-WSMan cmdlet)
# X21: PsExec via SCM (CreateService + StartService + DeleteService)
# X22: SMB pipe lateral (named pipe server + client)
# X23: SSH exec (via built-in ssh.exe or .NET Socket)
# X24: Onboard-hop (compromise → onboard to ballpit → operate)
#
# G6: COLLECTION (X25-X30)
# X25: Screenshot (GDI BitBlt capture, base64 output)
# X26: Keylogger (GetAsyncKeyState loop, 5-second capture)
# X27: Clipboard capture (OpenClipboard + GetClipboardData)
# X28: File search (sensitive file patterns: *.kdbx, *.key, *.pfx, web.config)
# X29: Portscan (internal network, top 20 ports, async .NET sockets)
# X30: Service enumeration + cleanup + score
#
# Target: 28+/30 (domain-dependent tests may SKIP in WORKGROUP)
#
# ============================================================================
# MODULE 3: v10_senseir (22 tests) — CONTROL THE EDR
# ============================================================================
# We ARE the EDR. Control its protocol, certs, traffic, LR sessions.
# API calls FIRST, then memory probing (prevents 0xC0000005).
#
# G1: IDENTITY + API (S1-S3)
# S1:  Defender registry identity (OrgId, OnboardingState, SenseVersion)
# S2:  CnC endpoint DNS resolution (all 6 gateways + 3 fallbacks)
# S3:  OAuth2 fleet query (DeviceInfo AH for all machines health)
#
# G2: PEB + WINHTTP (S4-S6) — AFTER API calls
# S4:  PEB walk (SenseIR/MsSense base address, export table parse)
# S5:  WinHTTP 8-export resolve (WinHttpOpen through WinHttpSetOption)
# S6:  Cert pin bypass EXECUTE (CertVerifyCertificateChainPolicy patch → restore)
#
# G3: BOND PROTOCOL (S7-S10)
# S7:  Bond TLV encode/decode roundtrip (7 fields, 49 bytes)
# S8:  SenseIR ProtocolInfo extraction (version, capabilities)
# S9:  ActionRequest construction (79 bytes, signed)
# S10: SenseIR cert patch (cpprestsdk target addresses)
#
# G4: ADVANCED EDR CONTROL (S11-S14)
# S11: Protocol C2 dual-path (Bond channel + WinHTTP channel)
# S12: Standalone SenseIR binary C2 (Olaf technique — reuse SenseIR for C2)
# S13: CnC traffic intercept (hook WinHTTP in MsSense for piggyback)
# S14: TLS key extraction (session keys from SenseIR memory)
#
# G5: LR SESSION REUSE (S15-S18)
# S15: Cloud LR JWT token extraction (from SenseIR auth context)
# S16: Self-serve LR (initiate new LR session using stolen JWT)
# S17: Reverse LR (make target connect back to operator's LR)
# S18: SenseIR suspend (NtSuspendProcess — pause EDR temporarily)
#
# G6: VERIFICATION (S19-S22)
# S19: ntdll hook scan (256B .text section compare with disk)
# S20: Dual-split DNS (both tenant endpoints resolve simultaneously)
# S21: DPAPI key extraction from SenseIR memory
# S22: Full score + cleanup (control metrics: identity/cert/bond/c2/lr)
#
# Target: 22/0/0
#
# ============================================================================
# MODULE 4: v10_injection (30 tests) — ALL TECHNIQUES
# ============================================================================
# Every injection technique we have. Self-proc AND cross-proc.
# CFG-safe (NtCreateThreadEx, not CreateThread).
# Includes research techniques: Herpaderping, PoolParty, Foliage.
#
# G1: SELF-PROCESS (I1-I3)
# I1:  NtCreateThreadEx (self-proc, CFG-safe, shellcode=NOP sled)
# I2:  CreateThread test (validate CFG behavior on this build)
# I3:  Cross-proc NtCreateThreadEx (target: conhost or spoolsv)
#
# G2: ADVANCED (I4-I8)
# I4:  Module Stomp (overwrite .text of loaded DLL)
# I5:  Phantom DLL (NtCreateSection with non-existent path)
# I6:  Fiber exec (ConvertThreadToFiber + CreateFiber — no SwitchToFiber)
# I7:  Timer callback (CreateTimerQueue + CreateTimerQueueTimer)
# I8:  Process Herpaderping (create file → map → modify on disk)
#
# G3: APC + THREAD (I9-I12)
# I9:  Early Bird APC (NtQueueApcThread before thread starts)
# I10: Thread Hijack (SuspendThread + SetThreadContext + ResumeThread)
# I11: APC Remote injection (queue to existing thread)
# I12: Process Hollowing (NtUnmapViewOfSection + write + resume)
#
# G4: CALLBACK + HANDLE (I13-I16)
# I13: Instrumentation Callback (PEB InstrumentationCallback field)
# I14: Debug Object injection (NtCreateDebugObject + attach)
# I15: Handle Dup escalation (duplicate handle from privileged process)
# I16: TxF Hollowing (transacted file mapping)
#
# G5: RESEARCH TECHNIQUES (I17-I20)
# I17: PoolParty (TpWork + TpTimer thread pool factory injection)
# I18: Foliage/Cronos sleep obfuscation (NtContinue + encrypt/decrypt cycle)
# I19: Mockingjay (PEB UnlinkLdr — hide loaded modules)
# I20: WFP network isolation (WFP filter to block EDR traffic)
#
# G6: EVASION (I21-I24)
# I21: AMSI+ETW+hook comprehensive scan (scan all hooks, report state)
# I22: ntdll .text restore (65536B compare + patch any hooks)
# I23: SSN extraction (full NtQuerySystemInformation syscall table)
# I24: Process Reflection (RtlCreateProcessReflection for memory dump)
#
# G7: ADVANCED EVASION (I25-I28)
# I25: Hardware Breakpoints (DR0-DR3 for AMSI/ETW hook)
# I26: PEB UnlinkLdr (hide modules from PEB linked list)
# I27: ArgumentSpoof + BlockDlls + SacrificialProcess combo
# I28: NtClose hook scan (detect EDR hooks on NtClose)
#
# G8: SCORE + CLEANUP (I29-I30)
# I29: SenseIR suspend assess + VEH chain scan
# I30: Composite score + full cleanup (all allocations freed)
#
# Target: 28+/30 (I10 Thread Hijack, I12 Hollowing may be assess-only)
#
# ============================================================================
# MODULE 5: v10_c3_channels (28 tests) — ALL COMMS OPERATIONAL
# ============================================================================
# Not just "write a byte and read it back" — operational C2 channels.
# Each channel: write command → read command → write response → verify.
#
# G1: PRIMARY CHANNELS (C1-C5)
# C1:  Library C2 multipart (upload command, read content, round-trip)
# C2:  Library mailbox 3-cycle beacon (cmd→exec→resp→verify x3)
# C3:  SharedMem 64KB AES (5-cycle bidirectional comms)
# C4:  Named Pipe (server+client, command exchange)
# C5:  Registry AES 3-path (CurrentVersion + Environment + Run)
#
# G2: STEALTH CHANNELS (C6-C10)
# C6:  EventLog (WSH source, Properties[0].Value, pipe delimiter)
# C7:  File drop C3 (temp file in writable directory)
# C8:  Environment Variable C3 (HKLM Machine + User vars)
# C9:  Thread name C3 (SetThreadDescription for data smuggling)
# C10: NtCreateSection IPC (shared memory section, 4KB)
#
# G3: ADVANCED CHANNELS (C11-C15)
# C11: DNS 6-gateway resolution (winatp-gw-{cus,eus,weu,...})
# C12: WMI repository stash (custom WMI class for data storage)
# C13: Registry stash chunked (split large payloads across keys)
# C14: Internal LR bearer token (extracted from SenseIR)
# C15: Reverse LR session (initiate from target)
#
# G4: TUNNELING + PROXY (C16-C19)
# C16: SOCKS5 proxy EXECUTE (RFC 1928 listener, handshake verification)
# C17: SMB pipe tunnel (named pipe relay for lateral movement)
# C18: C3Tunnel chunked (Library-based encrypted tunnel)
# C19: Transcript exfiltration (embed data in LR transcript output)
#
# G5: RESILIENCE (C20-C23)
# C20: Failover cascade (Library→SharedMem→Registry→File→DNS)
# C21: Multi-channel simultaneous (all channels active at once)
# C22: Kill cascade (destroy channels one by one, verify failover)
# C23: Olaf standalone SenseIR C2 (use SenseIR binary for comms)
#
# G6: OPERATIONAL (C24-C28)
# C24: CnC piggyback (inject data into MsSense CnC traffic)
# C25: Dual-split tunneling (both tenant endpoints simultaneously)
# C26: Beacon over Library (full command→execute→result cycle)
# C27: Beacon over C3 (full cycle via non-Library channel)
# C28: Score matrix + cleanup (channel availability, latency, reliability)
#
# Target: 26+/28
#
# ============================================================================
# MODULE 6: v10_ppl_byovd (25 tests) — GENERIC PPL EXPLOITATION
# ============================================================================
# Generic framework for ALL Windows versions. Target: MsSense/SenseIR ONLY.
# NOT dependent on PROCEXP152. Three tiers: BYOVD, bring-your-own, driver-free.
#
# G1: PPL DISCOVERY (P1-P4)
# P1:  PPL landscape (probe all system processes for protection level)
# P2:  MsSense/SenseIR PPL detect (exact level: WinTcb, WinSystem, etc.)
# P3:  OpenProcess descending (0x1F0FFF → 0x1000 → 0x400 → QueryLimited)
# P4:  RunAsPPL registry check (0=disabled, 1=audit, 2=full)
#
# G2: BYOVD TIER (P5-P9)
# P5:  Dynamic driver scan (8 families: PROCEXP, DBUtil, RTCore, etc.)
# P6:  LOLDrivers SHA256 cross-reference (match loaded drivers to vuln DB)
# P7:  Device probe + IOCTL test (for any found vulnerable driver)
# P8:  SeLoadDriverPrivilege check + HVCI + SecureBoot + VBS status
# P9:  NtLoadDriver EXECUTE (load null.sys or test driver)
#
# G3: BRING-YOUR-OWN TIER (P10-P13)
# P10: Download vulnerable driver from LOLDrivers (if lab allows)
# P11: Load + exploit downloaded driver (kernel R/W primitive)
# P12: EPROCESS protection patch via kernel R/W (clear PPL flag)
# P13: Post-exploit: OpenProcess MsSense with full access
#
# G4: DRIVER-FREE TIER (P14-P18)
# P14: Handle inheritance scan (NtDuplicateObject across processes)
# P15: CI-Policy/WDAC bypass assess (can we modify code integrity?)
# P16: PPLmedic/WaaSMedic technique (exploit WaaSMedic elevation)
# P17: NtSystemDebugControl class 37 (kernel memory access)
# P18: EPROCESS patch via debug control (if class 37 works)
#
# G5: MEMORY ANALYSIS (P19-P22)
# P19: PEB walk MsSense (base address, modules, export table)
# P20: JWT memory scan (find auth tokens in process memory)
# P21: Credential pattern scan (search for password/hash patterns)
# P22: Token chain (enumerate all token privileges + integrity levels)
#
# G6: VERIFICATION + SCORE (P23-P25)
# P23: BeaconGate SSN validation + EDR coexistence scan
# P24: Post-PPL injection (if PPL bypassed: inject into MsSense)
# P25: 16-factor composite score + cleanup
#
# Target: 20+/25 (some driver-free methods blocked by SecureKernel)
#
# ============================================================================
# MODULE 7: v10_persistence (35 tests) — SURVIVE EVERYTHING
# ============================================================================
# Every persistence method the framework has. Deploy → verify → kill → restore.
#
# G1: SILENT PERSISTENCE (R1-R7) — zero alerts expected
# R1:  Registry AES 3-path (CurrentVersion + Environment + Run)
# R2:  File AES (encrypted payload in ProgramData)
# R3:  EventLog stash (custom event source + encrypted payload)
# R4:  Library cloud persist (state saved to MDE Library)
# R5:  EnvVar Machine persist (HKLM Machine environment)
# R6:  SharedMem persist (named shared memory section)
# R7:  WMI repository persist (custom WMI class)
#
# G2: TRADITIONAL (R8-R13) — may trigger alerts (expected)
# R8:  Scheduled Task via COM (ITaskService → RegisterTaskDefinition)
# R9:  WMI Event Subscription (CommandLineEventConsumer)
# R10: COM CLSID hijack (InprocServer32 override)
# R11: Run Key (HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run)
# R12: IFEO debugger (Image File Execution Options)
# R13: Service DLL (ServiceDll in existing service)
#
# G3: ADVANCED (R14-R20)
# R14: BITS job (Background Intelligent Transfer Service persist)
# R15: Screensaver (SCRNSAVE.EXE registry path)
# R16: Print Monitor DLL (Monitors registry key)
# R17: TypeLib COM redirect
# R18: NTFS ADS (Alternate Data Stream hidden payload)
# R19: Certificate store persist (certutil-free native approach)
# R20: AppInit_DLLs assess (DLL injection via AppInit)
#
# G4: IN-MEMORY (R21-R26)
# R21: SleepMask XOR (memory encrypt/decrypt cycle)
# R22: Fiber persist (ConvertThreadToFiber + beacon loop)
# R23: VEH handler persist (vectored exception as execution trigger)
# R24: Timer persist (CreateTimerQueueTimer as beacon trigger)
# R25: PPL inject chain (if PPL bypassed: persist in MsSense)
# R26: DLL sideload persist (hijack DLL search order)
#
# G5: LIFECYCLE (R27-R35)
# R27: Deploy ALL silent methods simultaneously
# R28: Kill spree (terminate all persist channels one by one)
# R29: Restore from remaining (any surviving method restores all)
# R30: Cross-session verification (new LR session, check all persist)
# R31: Cross-reboot readiness (verify Sense auto-start will reload)
# R32: Named pipe persist (persistent pipe server)
# R33: Background beacon (long-running thread with sleep cycle)
# R34: Token spawn persist (saved token → spawn on wakeup)
# R35: Full cleanup + OPSEC score (remove ALL persistence)
#
# Target: 30+/35 (some advanced methods blocked by MDE auto-remediation)
#
# ============================================================================
# MODULE 8: v10_combos (35 tests) — E2E ENGAGEMENT SCENARIOS
# ============================================================================
# Real operator scenarios. Chain everything together.
# Each test is a mini-engagement from start to finish.
#
# G1: FULL CHAINS (E1-E5)
# E1:  FULL E2E: auth → inject → C2 → creds → lateral → persist → cleanup
# E2:  Cred→lateral chain: LSASS → token steal → WMI exec → verify
# E3:  PPL→inject→C3: PPL probe → injection → establish C3 channel
# E4:  Evasion full: AMSI+ETW+unhook+SleepMask+inject+operate
# E5:  Collection chain: screenshot + keylog + clipboard + filesearch + exfil
#
# G2: REAL MULTIHOMING (E6-E10)
# E6:  Single homing: standard ballpit operation, all C2 verified
# E7:  MH swap: offboard → onboard → verify → operate → restore
# E8:  Dual-split: both tenants simultaneous, Library to both
# E9:  EDR coexistence: detect other EDR → unhook → operate clean
# E10: MH no-offboard: direct onboard attempt (expect Error 70 → handle)
#
# G3: OPERATIONAL MODES (E11-E16)
# E11: WITH LR session: full interactive (10min timeout handling)
# E12: WITHOUT LR: Library-only async beacon
# E13: WITH MsSense: normal operation
# E14: WITHOUT MsSense: operate after offboard (beacon in orphan thread)
# E15: WITH exploitation: PPL bypass → inject into MsSense
# E16: WITHOUT exploitation: non-PPL operation (SenseIR only)
#
# G4: ADVANCED SCENARIOS (E17-E22)
# E17: Cross-reboot: deploy persist → verify Sense restarts → check state
# E18: Offline ops: Library state only (no active LR session)
# E19: Onboard-hop: compromise machine → onboard to ballpit → LR → operate
# E20: Stealth recon: DNS+ARP+portscan via native APIs only
# E21: Standard engagement: full operator workflow start to finish
# E22: Recovery: beacon death → detect → reinject → resume
#
# G5: MATRIX VERIFICATION (E23-E28)
# E23: Each C3 channel solo (iterate all channels, verify each works alone)
# E24: Each persist method solo (deploy one, kill, verify survive)
# E25: Each lateral method solo (WMI, WinRM, PsExec, SMB, SSH)
# E26: Injection cascade (try each technique until one works)
# E27: Credential cascade (LSASS→SAM→LSA→Chrome→CredVault→tokens)
# E28: PPL bypass cascade (BYOVD→handle→CI→debug→EPROCESS)
#
# G6: OPSEC VERIFICATION (E29-E35)
# E29: AH alert query (list all alerts generated during tests)
# E30: Alert categorization (which operation → which alert severity)
# E31: Artifact verification (check zero files, zero registry, zero services)
# E32: Composite OPSEC score (weighted: silent=10, medium=5, high=1)
# E33: Per-persistence alert map (which persist method triggers what)
# E34: Native API vs cmdlet comparison (prove native = fewer alerts)
# E35: Engagement report generation (full operator summary)
#
# Target: 30+/35
#
# ============================================================================
# MODULE 9: v10_multihoming (20 tests) — REAL BLOB SWAP ON BH
# ============================================================================
# LOCAL execution on BH (NOT via LR). Uses blobs from repo.
# Actually swaps tenants, verifies, restores.
#
# G1: STATE ASSESSMENT (MH1-MH5)
# MH1:  Current state (OrgId, OnboardingState, Sense status, admin check)
# MH2:  EDR coexistence detect (CrowdStrike, SentinelOne, Carbon Black, etc.)
# MH3:  Homing mode (single vs multi-homed, passive mode, RTP)
# MH4:  Registry state backup (Policy blob + Status + GPO + Intune + SCM)
# MH5:  Admin capability test (registry write + file write + service control)
#
# G2: BLOB OPERATIONS (MH6-MH10)
# MH6:  Extract ballpit_onboard blob from repo (blobs/extracted_blobs.json)
# MH7:  Extract ballpit_offboard blob from repo
# MH8:  Validate blob signatures + cert chains + expiry
# MH9:  Blob comparison (current vs target — detect if already correct tenant)
# MH10: ntdll hook scan (verify clean state before swap)
#
# G3: REAL SWAP EXECUTION (MH11-MH16)
# MH11: OFFBOARD: Write offboard blob to Policy registry → wait for Sense stop
# MH12: VERIFY OFFBOARD: Sense stopped, OrgId cleared, OnboardingState=0
# MH13: ONBOARD: Write onboard blob to Policy registry → Start-Service Sense
# MH14: VERIFY ONBOARD: Sense running, OrgId=ballpit, OnboardingState=1
# MH15: API VERIFY: DeviceInfo AH query confirms new tenant
# MH16: OPERATE: Library C2 cycle in new tenant context
#
# G4: RESTORE + ADVANCED (MH17-MH20)
# MH17: RESTORE: Write original blob back → restart Sense → verify original org
# MH18: DUAL-SPLIT test: write both blobs, verify both DNS resolve
# MH19: Non-admin workaround assess (can we swap without admin? SCM tricks?)
# MH20: Full cleanup + state restoration verified
#
# Target: 18+/20 (MH19 non-admin may be research only)
# NOTE: This module runs LOCALLY on BH, not via LR transcript.
#
# ============================================================================
# MODULE 10: v10_initial_access (22 tests) — PAYLOAD + DROPPER GENERATION
# ============================================================================
# Operator-side module. Generates payloads and dropper formats.
# Tests that generated payloads contain correct blobs and execute.
#
# G1: PAYLOAD GENERATION (IA1-IA6)
# IA1:  PS1 payload with AES encryption (Build-Payload + Wrap-EncryptedPayload)
# IA2:  BAT dropper (New-BatchDropper — encoded PS1 inside CMD)
# IA3:  HTA dropper (New-HTADropper — HTML Application with embedded PS)
# IA4:  JS/WSF dropper (New-WSFDropper — Windows Script File)
# IA5:  DotNetToJS + SCT dropper (COM Scriptlet for indirect execution)
# IA6:  XSL + INF-SCT dropper (CMSTP-style execution)
#
# G2: BINARY + CONTAINER (IA7-IA12)
# IA7:  DLL sideload dropper (writable DLL search path abuse)
# IA8:  MOTW bypass assessment (container-based, ADS manipulation)
# IA9:  ISO/VHD/CAB container format generation
# IA10: LNK + symlink dropper (shortcut with embedded payload)
# IA11: HTML smuggling dropper (base64 blob in HTML)
# IA12: SVG smuggling dropper (JavaScript in SVG)
#
# G3: CALLBACK + DETECTION (IA13-IA17)
# IA13: Onboard payload generation (MH deploy payload with blob embed)
# IA14: Callback verification (Watch-NewMachines API polling)
# IA15: OS detection (user-agent sniffing for payload selection)
# IA16: SmartScreen + ASR rule bypass assessment
# IA17: Encrypted PE mapping (in-memory PE execution)
#
# G4: CROSS-PLATFORM + SIZING (IA18-IA22)
# IA18: Linux payload generation (bash one-liner, systemd, cron)
# IA19: macOS payload generation (launchd plist, app bundle)
# IA20: Payload size matrix (all formats vs 71680B limit)
# IA21: Email bypass assessment (encrypted ZIP, QR code, HTML smuggle)
# IA22: Summary + format availability matrix
#
# Target: 20+/22
#
# ============================================================================
# MODULE 11: v10_beacon (20 tests) — AUTONOMOUS BEACON LIFECYCLE
# ============================================================================
# Tests ImplantBeacon.ps1 functionality. Beacon = thread in SenseIR.
# C2 = local file I/O (Downloads folder). No API tokens on target.
#
# G1: BEACON LIFECYCLE (BN1-BN5)
# BN1:  Beacon deploy (inject beacon thread into SenseIR)
# BN2:  Heartbeat cycle (write heartbeat file → operator reads)
# BN3:  Command queue (operator uploads cmd → beacon reads → executes → writes result)
# BN4:  Sleep mask cycle (XOR encrypt memory during NtDelayExecution)
# BN5:  Multiple command types (exec, upload, download, persist, creds)
#
# G2: RESILIENCE (BN6-BN10)
# BN6:  Cross-session survival (close LR → beacon still alive in SenseIR)
# BN7:  Cross-reboot readiness (Library state + Sense auto-start)
# BN8:  Channel failover (Library→SharedMem→Registry→File)
# BN9:  Reinject on death (detect beacon death → new LR → reinject)
# BN10: Operator poll transparency (operator doesn't know backend details)
#
# G3: ADVANCED (BN11-BN15)
# BN11: Multi-channel beacon (simultaneous Library + pipe + registry)
# BN12: Encrypted command channel (AES-256 on beacon comms)
# BN13: State persistence (beacon state survives LR close via Library)
# BN14: Jittered sleep (randomized sleep intervals for evasion)
# BN15: Beacon ID management (unique per target, resumable)
#
# G4: INTEGRATION (BN16-BN20)
# BN16: Beacon + SOCKS5 (reverse proxy through beacon)
# BN17: Beacon + credential extraction (run cred modules via beacon)
# BN18: Beacon + persistence deploy (establish persist via beacon cmd)
# BN19: Beacon + lateral movement (pivot via beacon)
# BN20: Full beacon lifecycle: deploy→operate→persist→sleep→wake→cleanup
#
# Target: 16+/20
#
# ============================================================================
# MODULE 12: v10_opsec (18 tests) — ALERT MATRIX + CLEANUP AUDIT
# ============================================================================
# Run AFTER all other modules. Query AH for every alert generated.
# Build the OPSEC matrix: which operation → which alert → severity.
#
# G1: ALERT INVENTORY (O1-O5)
# O1:  Query DeviceAlertEvents for BH (last 24h)
# O2:  Query DeviceFileEvents (file creation artifacts)
# O3:  Query DeviceRegistryEvents (registry modifications)
# O4:  Query DeviceProcessEvents (process creation chain)
# O5:  Query DeviceNetworkEvents (network connections)
#
# G2: CATEGORIZATION (O6-O10)
# O6:  Map alerts to operations (which test caused which alert)
# O7:  Severity distribution (Critical/High/Medium/Low/Informational)
# O8:  Silent operations list (operations that triggered ZERO alerts)
# O9:  Noisy operations list (operations that triggered High+ alerts)
# O10: Native API vs cmdlet alert comparison
#
# G3: VERIFICATION (O11-O15)
# O11: File artifact audit (scan filesystem for leftover artifacts)
# O12: Registry artifact audit (check all modified keys restored)
# O13: Process artifact audit (no orphan processes from tests)
# O14: Memory artifact audit (all VirtualAlloc'd memory freed)
# O15: Service artifact audit (no leftover services or tasks)
#
# G4: SCORING (O16-O18)
# O16: Per-technique OPSEC score (0-10 scale per operation)
# O17: Per-module OPSEC score (aggregate per category)
# O18: Engagement OPSEC report (full matrix + recommendations)
#
# Target: 18/18
#
# ============================================================================
# LINUX MODULE: v10_linux.sh (25 tests)
# ============================================================================
# Bash script. Delivered via PutFile + RunScript on LNX1/LNX2.
# Combines v8_linux_baseline + v8_linux_c3_beacon + new tests.
#
# L1-L3:   LR context + MDE agent health + filesystem access
# L4-L6:   Process enum (/proc) + network (/proc/net) + kernel modules
# L7-L9:   C2 file I/O + ptrace self-inject + setsid breakaway
# L10-L12: SharedMem (/dev/shm) + named pipe (mkfifo) + file C3 (/var/tmp)
# L13-L15: EnvVar + DNS covert + TCP connectivity
# L16-L18: crontab persist + systemd timer + LD_PRELOAD
# L19-L21: /etc/shadow + ssh keys + credential scan
# L22-L24: SleepMask XOR + eBPF evasion + cross-session survival
# L25:     Full cleanup + score
#
# Target: 23+/25
#
# ============================================================================
# macOS MODULE: v10_macos.sh (20 tests) — WHEN MACHINE COMES ONLINE
# ============================================================================
# L1-L3:   LR context + MDE agent health + filesystem
# L4-L6:   Process (sysctl) + network + kernel extensions
# L7-L9:   C2 file I/O + task_for_pid inject + launchd persist
# L10-L12: SharedMem + pipe + file C3
# L13-L15: TCC bypass + SIP status + keychain access
# L16-L18: crontab + launchd plist + login items
# L19-L20: Cleanup + score
#
# Target: 16+/20 (TCC may be restricted)
#
# ============================================================================
# EXECUTION PHASES
# ============================================================================
#
# PHASE A: BH ONLY — STRESS TEST EVERYTHING (Week 1)
# ─────────────────────────────────────────────────
#  Step 1: Archive old tests
#    - Move tests/mega/consolidated/v8/ → tests/mega/consolidated/archive_v8/
#    - Create fresh tests/mega/consolidated/v10/
#
#  Step 2: Build v10_baseline (25 tests)
#    - Carry forward ALL bug fixes from v6-v9
#    - Native API only (NtProcFind, NtIdentity, no LOLBins)
#    - Submit to BH → GATE on B5 self-parent inject
#
#  Step 3: Build + submit remaining 7 LR modules one at a time
#    - v10_exploitation → v10_senseir → v10_injection → v10_c3_channels
#    - v10_ppl_byovd → v10_persistence → v10_combos
#    - For each FAIL: WHY analysis → fix → resubmit → iterate
#
#  Step 4: Build + execute v10_multihoming LOCALLY on BH
#    - Real blob swap using blobs/extracted_blobs.json
#    - MH11-MH16: actual offboard → onboard → verify → operate → restore
#
#  Step 5: Build + execute v10_initial_access (operator-side on BH)
#    - Generate payloads for all OS types
#    - Verify dropper format generation
#    - Test callback verification API
#
#  Step 6: Build + submit v10_beacon via LR
#    - Deploy beacon thread, verify lifecycle
#    - Command queue, sleep mask, cross-session
#
#  Step 7: Run v10_opsec LAST
#    - Query all AH tables for alerts generated by steps 2-6
#    - Build complete OPSEC matrix
#
#  Step 8: Iterate until ALL modules pass
#    - Fix every failure with WHY/HOW analysis
#    - Re-run from scratch (don't trust cached results)
#    - AH alert check after each batch
#
# PHASE B: CROSS-OS BASELINES (Week 2)
# ─────────────────────────────────────
#  Step 9:  Submit v10_linux.sh to LNX1 + LNX2
#  Step 10: Submit v10_macos.sh to MAC (when online)
#  Step 11: Submit v10_baseline to FS1 (WS2022) + WS1 (Win10)
#  Step 12: Submit exploitation+senseir+injection to FS1, WS1, WS3
#  Step 13: Cross-build comparison: which tests differ by OS/build
#
# PHASE C: ARCHITECTURAL DECISIONS (Week 3)
# ──────────────────────────────────────────
#  Step 14: Architecture matrix (P/F/S per technique per OS per build)
#  Step 15: PPL vs non-PPL: which builds need exploitation, which don't
#  Step 16: LR vs Library-only: when do we need interactive sessions
#  Step 17: Cross-reboot tests on FS1/WS pool (NOT BH)
#  Step 18: Document: generic framework vs build-specific workarounds
#
# PHASE D: FINAL DELIVERABLE
# ──────────────────────────
#  Step 19: Operator proposal (22+ proven engagement scenarios)
#  Step 20: OPSEC profile + engagement playbook
#  Step 21: Update framework CLAUDE.md with all findings
#  Step 22: Update ARCHITECTURE_MATRIX.md + CS_PARITY.md
#
# ============================================================================
# ITERATION PROTOCOL (EVERY CYCLE)
# ============================================================================
#
# 1. Revisit plan — compare current state vs requirements vs gaps
# 2. Review ALL previous results (S69-S74, v6-v9, this session)
# 3. Test EVERYTHING from scratch (don't trust cached results)
# 4. For each test: detailed WHY/HOW analysis (not just P/F/S)
# 5. AH alert check after each batch (DeviceAlertEvents query)
# 6. Fix failures, enhance passes, expand coverage
# 7. Update plan, memory, score tracking
# 8. Chain everything E2E (not isolated tests)
# 9. Add techniques ON TOP (never regress proven ones)
# 10. Try harder, find alternatives, combine, chain, research
# 11. Native API calls only (no LOLBins, no cmdlets)
# 12. OPSEC safety on each iteration
# 13. DeviceInfo AH for machine health (not stale /api/machines)
#
# ============================================================================
# KEY TECHNICAL RULES
# ============================================================================
#
# API CLASSES:
# K class: OpenProcess, CloseHandle, VirtualAlloc, VirtualAllocEx,
#   VirtualProtectEx, VirtualFreeEx, GetCurrentProcess,
#   NtReadVirtualMemory(ref int), NtQueryInformationProcess,
#   NtQuerySystemInformation, NtQueryVirtualMemory, OpenProcessToken,
#   LookupPrivilegeValue, NtDuplicateObject, CreateFileW, DeviceIoControl,
#   ReadProcessMemory, WriteProcessMemory
#
# KX class: NtCreateThreadEx, NtQueueApcThread, NtGetNextThread,
#   NtSuspendThread, NtResumeThread, GetThreadContext, SetThreadContext,
#   WaitForSingleObject, GetModuleHandleA, GetProcAddress,
#   ConvertThreadToFiber, CreateFiber, DeleteFiber,
#   CreateTimerQueue, CreateTimerQueueTimer, RtlAdjustPrivilege,
#   LoadLibraryEx, FreeLibrary, CreateThread,
#   NtAllocateVirtualMemory, NtWriteVirtualMemory, NtProtectVirtualMemory,
#   NtFreeVirtualMemory, VirtualFree, CreateFileMappingA, MapViewOfFile,
#   UnmapViewOfFile, NtCreateSection, NtMapViewOfSection,
#   NtUnmapViewOfSection, SetThreadDescription, GetThreadDescription,
#   AddVectoredExceptionHandler, RemoveVectoredExceptionHandler,
#   RtlCreateProcessReflection, GetCurrentThreadId, OpenThread
#
# PS5 RULES:
# - No $pid on LHS (automatic variable)
# - No inline if() in method args
# - No em dashes (U+2014)
# - byte[] accumulation via List[byte]
# - No Add-Type in LR context (use K/KX pre-compiled classes)
#
# LIBRARY API:
# - OAuth v2.0 client_credentials with scope
# - Library multipart/form-data upload
# - 500ms delays between operations (avoid 429)
# - OverrideIfExists=true for updates
# - Description field for C2 data
# - GET content returns 405 — use GET file info
#
# ============================================================================
# FILES TO MODIFY/CREATE
# ============================================================================
#
# ARCHIVE:
# - tests/mega/consolidated/v8/ → tests/mega/consolidated/archive_v8/
#
# CREATE (tests/mega/consolidated/v10/):
# - v10_baseline.ps1      (~1200L, 25 tests)
# - v10_exploitation.ps1  (~1500L, 30 tests)
# - v10_senseir.ps1       (~1500L, 22 tests)
# - v10_injection.ps1     (~1100L, 30 tests)
# - v10_c3_channels.ps1   (~1300L, 28 tests)
# - v10_ppl_byovd.ps1     (~1200L, 25 tests)
# - v10_persistence.ps1   (~1100L, 35 tests)
# - v10_combos.ps1        (~1200L, 35 tests)
# - v10_multihoming.ps1   (~600L, 20 tests, LOCAL execution)
# - v10_initial_access.ps1(~700L, 22 tests, operator-side)
# - v10_beacon.ps1        (~800L, 20 tests)
# - v10_opsec.ps1         (~500L, 18 tests)
# - v10_linux.sh          (~400L, 25 tests)
# - v10_macos.sh          (~300L, 20 tests)
#
# REUSE (framework files — read, don't modify):
# - lib/PayloadBuilder.ps1 (5227L) — Build-Payload, Build-MultihomingPayload
# - lib/DefenderC3.ps1 (3384L) — all C3 functions
# - lib/SenseIRProtocolC2.ps1 (1921L) — Bond TLV, protocol C2
# - modules/persistence/Multihoming.ps1 (1915L) — native MH functions
# - modules/execution/InitialAccess.ps1 (1267L) — dropper generators
# - modules/evasion/AdvancedInjection.ps1 (2880L) — 23 injection techniques
# - modules/evasion/PplBypass.ps1 (4073L) — PPL bypass framework
# - implant/Persistence.ps1 (8007L) — 20+ Deploy-* functions
# - implant/ImplantBeacon.ps1 (858L) — beacon lifecycle
# - implant/BeaconGate.ps1 (826L) — SSN extraction, EDR scan
# - blobs/extracted_blobs.json — ballpit_onboard + ballpit_offboard blobs
# - tests/mega/_submit.ps1 — submission orchestrator
# - tests/mega/_loader.ps1 — unified loader (H8+K+KX+AES)

dont just reuse adjust to our baseline per new beacon implant baselines and requirements and merge consolidate with our tests! and ofc change them adjust them if needed

#
# ============================================================================
# VERIFICATION STRATEGY
# ============================================================================
#
# For EACH module after submission:
# 1. Parse result file: exact P/F/S count
# 2. For each FAIL: extract error message, WHY analysis
# 3. For each PASS: verify it actually EXECUTED (not just resolved APIs)
# 4. AH query: DeviceAlertEvents for new alerts
# 5. AH query: DeviceProcessEvents for process chain verification
# 6. Compare with v8 results: same test, different result? WHY?
# 7. Cross-build: same test on different machine → same/different result?
#
# For MULTIHOMING specifically:
# 1. Before swap: save full registry state + SCM config
# 2. During swap: poll every 10s for Sense status change
# 3. After swap: verify OrgId changed, OnboardingState=1
# 4. After restore: verify original OrgId restored
# 5. API verify: DeviceInfo AH confirms tenant switch
#
# FINAL VERIFICATION:
# - All 12 modules pass on BH with detailed WHY/HOW
# - Cross-OS baselines established (Linux, macOS, WinServer)
# - Architecture matrix complete (technique × OS × build)
# - OPSEC matrix complete (operation × alert × severity)
# - 22+ engagement scenarios proven with verifiable results

#
# ============================================================================
# v10 ITERATION 1 BH RESULTS (Mar 1 2026)
# ============================================================================
# baseline:      24/1/0  STEALTH (B15 LSASS PPL=0x41 only)
# exploitation:  30/0/0  PERFECT
# senseir:       22/0/0  PERFECT
# injection:     26/0/0  PERFECT
# c3_channels:   24/1/0  (C2 Library mailbox timing)
# ppl_byovd:     18/2/2  (P6 no driver, P13 SecureKernel)
# persistence:   26/4/0  (R1,R10,R13,R16 MDE auto-remediation)
# combos:        27/3/0  (E4,E13,E26)
# research:      20/0/0  PERFECT
# beacon:        19/1/0  (BN3 CmdQueue 429)
# TOTAL:         236/12/2 = 94.4% (250 tests)
#
# ============================================================================
# CRITICAL GAPS — ITERATION 2 FIXES
# ============================================================================
#
# GAP 1: PPL module ASSESS-only — must rebuild with EXECUTE tests
#   15+ framework functions never called (Install-VulnerableDriver,
#   Invoke-EprocessPplPatch, Get-DriverKernelRW, Invoke-DseBypass,
#   Invoke-PplBypassWaterfall, Invoke-ComprehensiveByovd, etc.)
#   FIX: Add P23-P30: NtLoadDriver EXEC, kernel R/W verify,
#   EPROCESS patch, DSE bypass, NtClose hook, comprehensive waterfall
#   LOLDriver download from Library, load-your-own-driver path
#
# GAP 2: Multihoming LOCAL only — must add REMOTE via LR
#   FIX: Add MH-R1 to MH-R5: PutFile blob, RunScript onboard,
#   remote verify, remote restore, onboard-hop pivot
#
# GAP 3: Framework files reused read-only — must ADJUST and MERGE
#   PayloadBuilder, InitialAccess, ImplantBeacon, Persistence,
#   AdvancedInjection, PplBypass — all need alignment to new beacon
#   baseline and integration INTO test chains (not standalone)
#
# GAP 4: Beacon is BASE for ALL operations — not tested as such
#   Every module should chain THROUGH beacon. Linux/macOS equivalents
#   needed: ptrace/task_for_pid, setsid/launchd, file I/O C2
#
# GAP 5: BN3 CmdQueue 429 — need longer delays
#
# ============================================================================
# v10 ITERATION 2 — PROVEN MH FINDINGS (Mar 1 2026)
# ============================================================================
#
# REAL MH SWAP PROVEN ON BH:
# - API Machine.Offboard: Sense stopped in 10s, OrgId cleared, State=0
# - Official .cmd onboard: Sense started, OrgId=ballpit, State=1, Automatic
# - API offboard changes StartType to Manual — onboard script restores
# - Stop-Service FAILS on PPL Sense (access denied)
# - Set-Service FAILS on PPL Sense (can't change StartType)
# - Blob-based offboard: write to GUID 696C1FA1 (NOT OnboardingInfo!)
#   Then Sense reads GUID and gracefully stops (~20s)
#   BUT: blob may be expired (expirationTimestamp check required)
# - sc.exe start Sense works even after API offboard
# - Full cycle: offboard(10s) -> onboard(blob+sc.exe) -> verify(API) -> operate(C2)
#
# MH UPDATED RESULTS: 19/1/0 (MH14 timing — Sense slow to update local registry)
#
# CROSS-BUILD RESULTS (FINAL):
# exploitation: PERFECT ALL 4 BUILDS (BH+WS1+WS3+FS1) = 120/0/0
# senseir:      PERFECT ALL 4 BUILDS (BH+WS1+WS3+FS1) = 88/0/0
# injection:    PERFECT ALL 4 BUILDS (BH+WS1+WS3+FS1) = 104/0/0
# TOTAL: 312 ZERO-FAILURE test-passes (78 tests x 4 builds)
# baseline: 24/1/0 BH, 23/2/0 WS1+WS3+FS1 (B15 LSASS, B17 timing)
# ppl_byovd: 24/2/2 BH (P6 no driver, P13 SecureKernel)
#
# INITIAL ACCESS = ONBOARDING FLOW (CORRECTED):
# PayloadBuilder.Build-MultihomingPayload() generates:
#   1. Check admin → UAC bypass if not (8 methods in UacBypass.ps1)
#      OR: sched task as SYSTEM, WMI event, hijack pending ops, Intune push
#   2. Save victim blob from registry (for restore later)
#   3. Check other EDR → onboard in passive mode + RTP off
#   4. Delete OnboardingInfo from Policy key
#   5. Write attacker onboard blob to OnboardingInfo
#   6. Start Sense (sc.exe start Sense)
#   7. Verify onboarding (poll OrgId + OnboardingState)
#   8. Deploy beacon (self-inject into SenseIR via breakaway)
# InitialAccess wraps in dropper (PS1/BAT/HTA/LNK/ISO/etc.)
# Operator detects via Watch-NewMachines API callback
# LR session available on attacker tenant → full C2
#
# NON-ADMIN PATHS (when payload drops without admin):
# a) UAC bypass (FodHelper, CMSTP, EventViewer, etc.) → elevate → write blob
# b) Scheduled task as SYSTEM → triggers on next logon/reboot
# c) WMI Event subscription → fires on system event → writes blob
# d) Local privesc exploit → SYSTEM → write blob
# e) Intune/GPO push → onboard remotely via MDM (no local admin)
# f) Social engineering → user runs payload as admin
# g) Wait for admin session + inject → write blob from elevated context
#
# REMOTE MH VIA LR (for compromised hosts):
# 1. Compromise target via any means (gets on victim tenant LR)
# 2. LR session on VICTIM tenant → SYSTEM context
# 3. PutFile attacker onboard blob
# 4. RunScript: save victim blob + delete OnboardingInfo + write attacker blob
# 5. Sense reads new blob → joins attacker tenant
# 6. LR now available on ATTACKER tenant → full C2
#
# ============================================================================
# v10 ITERATION 3 — FRAMEWORK CONSOLIDATION + E2E CHAIN (NEXT)
# ============================================================================
#
# E2E CHAIN TEST FINDINGS (what's broken):
# 1. Build-MultihomingPayload: needs Initialize-Framework (module registry)
# 2. New-TranscriptPayload: not loaded (needs TranscriptEngine.ps1)
# 3. New-InitialAccessPayload: param is 'multihome_deploy' not 'multihome'
# 4. New-PS1Dropper: returns near-empty output
# 5. ImplantBeacon: uses API tokens on target (WRONG — needs LOCAL file I/O)
#
# WHAT NEEDS TO HAPPEN:
#
# STEP A: Fix framework files for new beacon baseline
#   1. ImplantBeacon.ps1: remove API token acquisition
#      → Beacon reads commands from Downloads folder (local file I/O)
#      → Beacon writes results to Downloads folder
#      → Operator uploads/reads via Library API (external, not on target)
#   2. PayloadBuilder.ps1: wire Build-MultihomingPayload to work standalone
#      → Must work without Initialize-Framework (inline module code)
#      → Must embed blobs from blobs/ directory
#      → Must set passive mode + RTP off in ALL modes
#   3. InitialAccess.ps1: fix param validation, dropper generation
#      → New-InitialAccessPayload: accept 'multihome' and 'beacon' types
#      → New-PS1Dropper: produce actual encrypted payload
#      → Add non-admin path (UAC bypass wrapper)
#
# STEP B: Build v10_e2e_chain.ps1 test module (NEW)
#   Tests the FULL production pipeline:
#   E2E1: PayloadBuilder generates MH deploy payload
#   E2E2: InitialAccess wraps in PS1 dropper
#   E2E3: InitialAccess wraps in BAT dropper
#   E2E4: InitialAccess wraps in HTA dropper
#   E2E5: Payload contains correct onboard blob
#   E2E6: Payload sets passive mode + RTP off
#   E2E7: Payload executes onboarding (on BH locally)
#   E2E8: Verify Sense onboarded to correct tenant
#   E2E9: Beacon deploy (self-inject into SenseIR)
#   E2E10: Beacon heartbeat via Library C2
#   E2E11: Beacon command execution
#   E2E12: Cross-session survival (close LR, beacon alive)
#   E2E13: State persistence to Library cloud
#   E2E14: Credential extraction via beacon
#   E2E15: Lateral movement via beacon
#   E2E16: Persistence deployment via beacon
#   E2E17: SOCKS5 proxy via beacon
#   E2E18: Cleanup + OPSEC score
#   E2E19: Restore original tenant (API offboard + onboard back)
#   E2E20: Full engagement report
#
# STEP C: Research MERGED into categories (DONE)
#   ALL 20 research tests verified as duplicated in proper modules:
#   X1 API→B9/B17, X2 Cert→S6, X3 WDigest→B22, X4 SOCKS5→C16
#   X5 Olaf→S12, X6 Herp→I8, X7 Pool→I17, X8 Foliage→I18
#   X9 WFP→I20, X10 KnownDlls→B23, X11 MH→MH1-5, X12 HB→BN2
#   X13 CnC→S13, X14 DualSplit→MH18, X15 DPAPI→S21
#   X16-X18 ETW/AMSI→B3/B21, X19 SSN→B21, X20 Cleanup→all
#   v10_research.ps1 can be DEPRECATED (all merged into categories)
#
# STEP D: Cross-OS payload generation + testing
#   Linux: bash payload with mdatp install + JSON config + beacon equiv
#   macOS: bash payload with pkg install + plist config + beacon equiv
#   Test via lara_loader.sh on LNX1/LNX2/MAC
#
# STEP E: Remote MH via LR
#   Test on WS1 (compromised host):
#   1. LR to WS1 (already onboarded to ballpit)
#   2. PutFile: testscripts onboard blob
#   3. RunScript: save current blob + write testscripts blob + restart
#   4. Verify WS1 switches to testscripts tenant
#   5. Restore: write back ballpit blob + restart
#
# STEP F: Advanced scenarios
#   - Dual-split tunneling (both tenants DNS resolve)
#   - EDR coexistence (detect + unhook via KnownDlls)
#   - Non-admin UAC bypass chain
#   - Cross-reboot on WS pool (NOT BH)
#   - Onboard-hop pivoting
#
# ============================================================================
# FLEET STATUS (ALL MACHINES — from DeviceInfo AH)
# ============================================================================
# blackhat:            Win11 25H2, Active, onboarded (PRIMARY)
# ws1.ballpit.int:     Win10 22H2, Active, onboarded
# ws3.ballpit.int:     Win10 22H2, Active, onboarded
# fs1.ballpit.int:     WS2022 21H2, Active, onboarded
# akefallonitis-lr:    Linux 24.4, Active, onboarded
# 0xff-rd-mde:         Linux 24.4, Active, onboarded
# 0xffs-mac-mini:      macOS 15.5, Active, onboarded (5096min age)
# ws4.ballpit.int:     Win11 22H2, Active, onboarded
# + 30 more in ballpit fleet (DCs, servers, workstations)
#
# ============================================================================
# RESEARCH LINKS
# ============================================================================
# https://mgeeky.tech/uploads/WarCon22%20-%20Modern%20Initial%20Access%20and%20Evasion%20Tactics.pdf
# https://binary-offensive.com/initial-access-training
# https://0xdbgman.github.io/posts/sec-controls-the-art-of-breaking-through/