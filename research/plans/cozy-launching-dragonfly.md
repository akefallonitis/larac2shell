# Plan: LaraC2 Internal FalconForce Presentation — BUILD ON TOP OF 18-SLIDE POC
# Date: Mar 2 2026 | Creator: Alex Kefallonitis (FalconForce)

## Context & Why

Build on top of the **existing 18-slide POC** PPTX (the latest working version):
- **INPUT**: `C:\Users\akefa\.claude\plans\LaraC2_FalconForce_POC.pptx` (18 slides)
- **OUTPUT**: Same path, modified in-place (18 slides → ~21 slides, adding 3 new slides)
- **ALSO COPY TO**: `C:\Users\akefa\OneDrive\Documents\GitHub\LaraC2Framework\LaraC2_FalconForce_Presentation.pptx`

Strategy: Modify existing 18 slides content per requirements + insert 3 new slides.

## ALL Requirements Consolidated (from conversation history)

### Structural Requirements
1. Remove ALL SecAlliance TLP AMBER references (slide footers)
2. Use FalconForce company presentation template (16MB file in plans/)
3. Two screenshots to embed: `msrcreport.png`, `larac2permissions.png`
4. Reference: `https://dev.azure.com/FalconForce/Arsenal/_git/larac2`
5. LinkedIn: `https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/`
6. Creator: Alex Kefallonitis | FalconForce
7. Qualitative results (no specific test numbers/P/F/S scores externally)

### Content Requirements (from user messages)
1. **AMSI bypass + RTP passive mode**: SenseIR children still scanned by AMSI/AV → need AmsiScanBuffer patch + RTP off/passive on onboarding
2. **SOCKS5 as separate C3**: Not via beacon — independent C3 channel establishment; baseline breakaway only needs Library + file I/O, SharedMem not needed
3. **Initial Access & PayloadBuilder**: 16+ dropper formats (PS1/BAT/HTA/LNK/ISO/DLL/HTML-smuggling/SVG/VHD), cross-OS (Win/Linux/macOS), guardrails, embeds MH checks/EDR coexist/sysmon/blob swap/state save-restore
4. **Admin vs non-admin onboarding**: Admin = full flow; Non-admin = UAC bypass, right to registry + wait for Sense restart, social engineering delivery
5. **C3 channels cross-OS equivalents**: Linux (curl+Library, FIFO pipes, crontab, setsid, /dev/shm, DNS), macOS (curl+Library, launchd, DNS — offline)
6. **Internal API reuse**: JWT bearer tokens reusable for multiple commands within same LR session
7. **Detections = awareness only**: NOT "zero alerts" — detections exist but we ARE the EDR; with RTP off / passive mode / operator tenant → awareness only
8. **Process Architecture = above just SYSTEM**: Running as SenseIR child in PPL context → inherit protection, above standard admin/SYSTEM
9. **Official LR + Library API limitations**: Async, ~10min timeout, ONE session/machine, stateless, 70KB payload, 429 rate limit, script upload model — AND why transcript bypass escapes this
10. **Direct command execution**: Transcript wrapper = no need to re-upload scripts; execute commands directly within session; LR sandbox bypass importance
11. **All C3 channels with research references**: InfoGuard Oct 2025 (CnC auth bypass, UNPATCHED), FalconForce CVE-2022-23278 (PATCHED but inside PPL = inherit), Olaf/Gijs Bond CB1 serialization, SenseIR protocol C2, standalone Defender binary
12. **C2 = Microsoft IS the Teamserver**: Transparent to operator, build advanced techniques on top per operator selection/mode
13. **Library pre-upload**: Framework modules pre-uploaded as own C2 infra, invoked via LR sessions in real engagements
14. **Advanced C3 & research proven**: Bond TLV, CnC intercept (Olaf), cert pin bypass, SOCKS5 variants — all proven, needs stress-test chaining
15. **E2E flow**: Operator VM → C2 server (Defender APIs) → initial access → implant → escalation → persistence → SOCKS5 → pivot → and never lose context
16. **Dual pivot approach**: Traditional (SOCKS5/WMI/WinRM) + MDE-native (onboard-hop each compromised host)
17. **"We ARE the EDR"**: Query alerts, isolate hosts, lock out blue team, query vulns, cross-tenant pivot, blend with traffic, execute as the EDR
18. **Olaf conversation insight**: DPAPI key dump triggers AV + Attack Disruption → not stealthy; "easier" = SenseIR protocol C2 via Bond serialization
19. **Jeffrey Appel reference**: LR troubleshooting internals (execution pipeline, SenseIR spawning, hash validation)

### From Stress Test Results (what's actually proven)
- **SenseIR**: 22/22 PERFECT (DefenderC3, Bond TLV, cert bypass, Olaf CnC, DPAPI, dual-tenant)
- **Injection**: 33/38 (5 failures: IndirectSyscall gadget, Full Stealth Chain, Ekko Sleep, DirtyVanity, MotW)
- **C3 Channels**: 34/37 (3 failures: Cert Pin SenseIR, CnC Intercept Olaf, SOCKS5 over Library)
- **Cross-build**: 312 zero-failure passes (78 tests × 4 Windows builds: Win10/Win11/WS2022)
- **Previous v8 BH**: 223/12/2 = 93.3% on 239 tests
- **Beacon/Multihoming/OPSEC**: Never submitted yet (first run needed)
- **Framework total**: 343 tests, 12 modules, 14,487 lines, 75+ native APIs

### From Proven-Methods Code
- `transcriptviaofficialapi-FIXED.ps1`: OAuth2 auth → Library upload → LR RunScript → Start-Transcript → [unrestricted code] → Stop-Transcript → result download
- `lsass-transcript-official-api-FIXED.ps1`: Same flow but with LSASS privilege demonstration (SeDebug, SeTcb, token steal, process tree)
- Both use: multipart Library upload, SHA256 hash validation bypass, transcript output retrieval via official download API

---

## Existing 18-Slide POC → Changes Per Slide

### EXISTING SLIDES TO MODIFY (content updates):

**Slide 1** (Title) — KEEP as-is (already correct)

**Slide 2** (Divider: The Discovery) — KEEP as-is

**Slide 3** (Transcript Bypass: How It Works) — **EXPAND**:
- ADD: Official LR limitations (async, ~10min timeout, ONE session/machine, stateless, upload-only model)
- ADD: Library API limitations (70KB payload, 429 rate limit, multipart, Description field for AES)
- ADD: WHY bypass is architecturally critical (not convenience — transforms LR from limited IR tool to full SYSTEM+kernel)
- ADD: Direct command execution without re-uploading scripts
- ADD: Jeffrey Appel reference for execution pipeline internals
- ADD: SHA256 hash validation details + how transcription operates below sandbox layer

**Slide 4** (Microsoft's Response) — KEEP (already has msrcreport.png screenshot)

**Slide 5** (What Can Go Wrong?) — **FIX**:
- CHANGE: "No detection: all operations appear as legitimate Defender activity" → "Detections exist but: with RTP off / passive mode / operator tenant control → awareness only, not blocking"
- ADD: On-premise-to-cloud path (endpoint → token theft → Azure AD)
- ADD: Persistence beyond credential rotation

**Slide 6** (Divider: What This Enables) — KEEP as-is

**Slide 7** (Process Architecture & Privileges) — **EXPAND**:
- ADD: "KEY: As SenseIR children in PPL, AMSI and AV are STILL SCANNING"
- ADD: "→ Need AMSI bypass (AmsiScanBuffer patch) during execution"
- ADD: "→ Need RTP passive mode / RTP off during onboarding to avoid self-blocking"
- ADD: "This is ABOVE just SYSTEM — PPL protection = external processes cannot terminate our code"
- REMOVE: Any SecAlliance/TLP AMBER footer references
- ADD: Caption about escaping uploaded-script model, direct command execution

**Slide 8** (Proven Capabilities) — **EXPAND**:
- ADD: "Stage-1 handoff: Can pass LR session to traditional C2 (CS, Mythic, Sliver)"
- ADD: "Internal API reuse: SenseIR JWT tokens reusable for multiple commands within same session"
- FIX: "6+ C3 covert channels" → "13+ C3 covert channels" with list (Library, SharedMem, Pipe, Registry, EventLog, DNS, Bond, CnC intercept, cert pin, SOCKS5, etc.)
- ADD: "Advanced C3/research also proven (Bond, CnC intercept, cert pin, SOCKS5) — needs stress chaining"
- ADD: Honest about what's proven vs needs testing

**Slide 9** (C2 Architecture: Microsoft IS the Teamserver) — **EXPAND**:
- ADD: "Transparent to operator — build advanced techniques on top per operator selection/mode"
- ADD: "Modules pre-upload: Library = own C2 infra for real engagements (pre-staged modules invoked via LR)"
- ADD: Full architecture flow (PayloadBuilder → InitialAccess → dropper → embeds → delivery)

**Slide 10** (C3 Channels & Advanced Options) — **MAJOR REWRITE**:
- LIST ALL 13+ Windows channels by tier (Always-On, Conditional, Advanced/Research)
- ADD: Research references per channel: InfoGuard (CnC intercept, UNPATCHED), Olaf (Bond CB1, SenseIR protocol), Gijs (cert pin), FalconForce
- ADD: "SOCKS5: SEPARATE C3 establishment (NOT via beacon) — RFC 1928 TCP relay"
- ADD: "Internal API: JWT bearer tokens reusable for multiple commands"
- ADD: Cross-OS equivalents: Linux (curl+Library, FIFO pipes, /dev/shm, crontab, setsid, DNS), macOS (curl+Library, launchd, DNS — offline)
- ADD: "Baseline breakaway needs: Library file I/O only — SharedMem NOT required"
- ADD: Olaf note about DPAPI key dump → AV + Attack Disruption → not stealthy
- ADD: FalconForce Arsenal repo reference

**Slide 11** (Divider: Engagement Scenarios) — KEEP as-is

**Slide 12** (Operator Options: Access, Persistence & Movement) — **EXPAND**:
- EXPAND initial access section with PayloadBuilder details
- ADD: 16+ dropper formats (PS1/BAT/HTA/LNK/ISO/DLL/HTML-smuggling/SVG/VHD)
- ADD: Cross-OS droppers (bash one-liner, systemd, cron, launchd)
- ADD: Embeds: MH checks, EDR coexist, sysmon, blob swap, state save/restore
- ADD: RTP passive/off during onboarding
- ADD: Admin vs non-admin: UAC bypass, right to registry + wait for Sense reboot, social engineering delivery
- ADD: Delivery: LOCAL | REMOTE | CLOUD | PERSISTENCE-BASED

**Slide 13** (Attack Paths & Scenarios) — **EXPAND**:
- ADD: Full E2E flow: Operator VM → C2 → implant → escalation → persistence → SOCKS5 → pivot
- ADD: Dual pivot approach: Traditional + MDE-native (onboard-hop)
- ADD: Context preservation: never lose LR transcript context + C3 through pivots

**Slide 14** (Constraints, Pain Points & Workarounds) — **EXPAND**:
- ADD: Official LR session is async, ~10min timeout, stateless
- ADD: Cross-LR session persistence details
- ADD: MsSense/SenseIR dependency details
- ADD: MsSense fallback channels (Registry, EventLog, Pipe work without Sense)

**Slide 15** (Advantages vs Traditional C2) — **EXPAND**:
- ADD: "We are the Defender process — blend with traffic, execute as the EDR"
- ADD: "ALL native/system/Windows API/kernel calls — no LOLBins anywhere"
- ADD: "Stage-1 capable: hand off to traditional C2 when needed"

**Slide 16** (We ARE the EDR) — **FIX**:
- CHANGE any "zero alerts" → "Detections exist but we CONTROL them"
- ADD: "RTP off / passive mode → alerts logged, not blocked"
- ADD: "Multihoming split tunneling → operator tenant = full view, customer tenant = awareness only"
- ADD: "Alert suppression via API: PATCH /api/alerts/{id}"
- ADD: "In real multihoming/split-tunneling/C3 establishment → detections are for awareness only"

**Slide 17** (What's Been Proven) — **EXPAND**:
- SPLIT into proven vs needs-testing sections
- ADD: "Advanced C3 proven but needs stress chaining (Bond, CnC intercept, cert pin, SOCKS5 variants)"
- ADD: Cross-OS status: Windows = fully proven, Linux = baseline, macOS = offline
- ADD: Goal statement about multiple fallbacks

**Slide 18** (Key Takeaway) — KEEP mostly as-is, ensure LinkedIn URL present

### NEW SLIDES TO INSERT (3 new slides):

**NEW Slide 13B** (insert after current 13) — "E2E Kill Chain & Pivoting" [DIAGRAM]
- Full E2E flow diagram: Operator VM → C2 Server (Defender APIs) → Initial Access → Implant → Escalation → Persistence → SOCKS5 → Pivot → Onboard-hop
- Framework modules pre-uploaded to Library = own C2 infra
- Multiple fallbacks at every stage — never lose context

**NEW Slide 17B** (insert after current 17) — "The Most Powerful Thing"
- Legitimate C2/C3 channels + Stage-1 via official Defender APIs & traffic
- Direct native API / system / kernel calls with SYSTEM context & 35 privileges
- Microsoft IS the teamserver — no infra, no signatures, no custom traffic
- Defender LR = agent, SenseIR = beacon host, onboarding = initial access, offboarding = EDR killer
- Where SenseIR & Defender LR is needed: injection host, PPL context, C2 channel, persistence anchor
- And the list goes on!

**NEW Slide 18B** (insert after 18) — "References & Discussion"
- Research credits: MSRC VULN-166018, FalconForce (CVE-2022-23278, Olaf, Gijs), InfoGuard Oct 2025, Jeffrey Appel, 0xdbgman, LOLDrivers
- Arsenal: https://dev.azure.com/FalconForce/Arsenal/_git/larac2
- Alex Kefallonitis | FalconForce | linkedin.com/in/alex-kefallonitis-3a8739a7

### TOTAL: 18 existing + 3 new = 21 slides

### (REFERENCE ONLY — detailed content per slide for the script to use)
### These map to the 18→21 slide POC, not the old 41-slide version.
### See "Existing 18-Slide POC → Changes Per Slide" above for the mapping.

### OLD DETAILED CONTENT BELOW (kept as reference for script content)
**Slide 3 — Divider**: "Live Response Transcript Bypass"
- MSRC VULN-166018 | Case 103330
- Reported November 2025 | Status: Won't Fix

**Slide 4 — What is the Transcript Bypass?**
- Official LR model: Upload script → SHA256 hash validation → RunScript → sandbox restrictions apply
- Sandbox blocks: Invoke-Expression, cmd.exe, Process::Start(), certain cmdlets
- **THE BYPASS**: Start-Transcript creates UNRESTRICTED execution context
- Between Start-Transcript and Stop-Transcript: ALL sandbox restrictions bypassed
- Enables: P/Invoke, Add-Type, native API calls, kernel operations, protected process manipulation, driver loading
- **WHY this matters architecturally**: NOT just convenience — it's the difference between sandboxed LR (limited IR tool) and full SYSTEM + 35/35 privs + native API + kernel-level operations
- **Direct command execution**: No need to re-upload scripts per command — transcript wrapper wraps ANY command for direct execution within single LR session — escaping the uploaded-script-only model
- Output: Transcript file → retrieved via GetLiveResponseResultDownloadLink API → standard retrieval
- Key insight: Transcript logging operates BELOW the sandbox enforcement layer (ref: Jeffrey Appel LR troubleshooting)

**Slide 5 — How the Transcript Wrapper Works (Internals)**
- Execution pipeline (Jeffrey Appel + own research):
  1. MsSense.exe (PPL, Antimalware signer) spawns SenseIR.exe on LR session start
  2. SenseIR spawns PowerShell with -ExecutionPolicy Bypass -NonInteractive
  3. Script downloaded to: `...\Downloads\PSScript_{GUID}.ps1`
  4. SHA256 hash validation before execution (bypassed by lara_loader.sh on Linux/hash collision on 5008)
  5. Our wrapper: `Start-Transcript → [UNRESTRICTED CODE] → Stop-Transcript`
  6. Output captured to: `...\Temp\PSScriptOutputs\PSScript_Transcript_{GUID}.txt`
  7. Results retrieved via official download API (index=2)
- **Official LR vs Transcript LR**: Official = upload+run only, sandbox restricted, limited cmdlets; Transcript = direct execution, P/Invoke, Add-Type, ANY native API, kernel ops
- **Library API role**: Upload encrypted payloads (70KB limit, AES-CBC, multipart/form-data), rate limited (429 backoff)

**Slide 6 — Microsoft's Response (MSRC)** [IMAGE: msrcreport.png]
- VULN-166018 | Case 103330 | Impact: Security Feature Bypass
- CVSS: 3.1/AV:N/AC:L/PR:H/UI:N/S:U/C:H/I:H/A:H
- Microsoft verdict (Dec 3, 2025): "PowerShell scripting bypass, not a defended surface"
- "The feature allows uploading and running user-provided scripts as intended"
- Result: Won't Fix — capability is stable and persistent across updates
- **Implication**: This is not going away. Architectural foundation.

**Slide 7 — What Can Go Wrong?**
- Compromised Security Operator = full C2 capability on ALL managed devices
- Compromised App Registration (Library.Manage + LiveResponse perms) = persistent backdoor with minimal permissions
- Insider threat: any user with LR permissions → unrestricted SYSTEM access
- Supply chain: compromised MSSP with delegated MDE permissions → all client environments
- Cloud-to-on-premise: Azure identity compromise → LR → SYSTEM on endpoints → domain creds → lateral
- On-premise-to-cloud: endpoint compromise → token theft → Azure AD / Entra ID
- Air-gapped networks: Defender traffic whitelisted = our C2 passes through firewalls/proxies
- Persistence beyond credential rotation: injected processes survive API token revocation
- **Detections exist** but: with RTP off / passive mode / operator tenant control → awareness only, not blocking

### SECTION 4: PROCESS ARCHITECTURE & PRIVILEGES (3 slides)
**Slide 8 — Divider**: "SenseIR Execution Context"
- Process Architecture, Privileges & System-Level Access
- Above Just SYSTEM — PPL Context

**Slide 9 — Process Architecture & PPL Context** [DIAGRAM]
```
MsSense.exe (Protected Process Light - PPL, Antimalware signer)
  |
  +-- SenseIR.exe (spawns on LR session activation)
        |
        +-- PowerShell.exe (our execution context)
              |
              +-- [TRANSCRIPT BYPASS ZONE]
                  NT AUTHORITY\SYSTEM | 35/35 Windows privileges
                  SeDebugPrivilege    - access ANY process (LSASS)
                  SeTcbPrivilege      - act as the operating system
                  SeLoadDriverPrivilege - load kernel drivers (BYOVD)
                  SeImpersonatePrivilege - impersonate any token

                  P/Invoke + Add-Type = call ANY Windows native API
                  Self-parent inject INTO SenseIR → inherits PPL
                    |
                    +-- Beacon thread (survives LR close)
                        Protected by PPL, invisible to standard tools
```
- **KEY POINT**: As SenseIR children in PPL context, AMSI and AV are STILL SCANNING our code
  → Need AMSI bypass (AmsiScanBuffer patch via memory patching) during execution
  → Need RTP passive mode / RTP off during onboarding to avoid self-blocking
  → This is ABOVE just SYSTEM — PPL protection means external processes cannot terminate our code
- Beyond official LR: escape uploaded-script model, direct command execution, kernel-level ops

**Slide 10 — Privilege Context: What We Get**
- Full NT AUTHORITY\SYSTEM with ALL 35 critical privileges:
  - SeDebugPrivilege: Open/read/write ANY process (including LSASS PPL)
  - SeTcbPrivilege: Act as part of the operating system itself
  - SeAssignPrimaryTokenPrivilege: Replace process tokens
  - SeBackupPrivilege / SeRestorePrivilege: Bypass ALL file security
  - SeTakeOwnershipPrivilege: Take ownership of any kernel object
  - SeImpersonatePrivilege: Impersonate any security token
  - SeLoadDriverPrivilege: Load kernel drivers (BYOVD path)
- This is BEYOND what official LR commands provide:
  - Official LR: limited to uploaded scripts with sandbox restrictions
  - Transcript bypass: unrestricted native API access at OS kernel level
  - Direct command execution: wrap ANY command in transcript, execute directly
  - No need to re-upload scripts — execute sequentially within session

### SECTION 5: FROM BYPASS TO C2 FRAMEWORK (3 slides)
**Slide 11 — Divider**: "LaraC2 Architecture"
- Microsoft IS the Teamserver | Defender IS the C2 Server | No Infrastructure Needed

**Slide 12 — C2 Architecture: Microsoft IS the Teamserver** [DIAGRAM]
```
OPERATOR VM (LaraC2.ps1)              TARGET ENDPOINT
+---------------------+                +-------------------------+
| OAuth2 → MDE API    |                | SenseIR Process (PPL)   |
|                     |  Library API    |   Beacon thread         |
| Upload cmd file     | =============> |   Downloads folder      |
| (AES-CBC encrypted) |  (Microsoft)   |   LOCAL file read       |
|                     |                |                         |
| Read response file  | <============= |   LOCAL file write      |
| via Library API     |  (Microsoft)   |   Response file         |
+---------------------+                +-------------------------+

C2 FLOW:
  Operator: Library API upload → cmd file appears in Downloads folder
  Beacon:   Reads mde_diag_mbox_cmd_*  (local I/O, ZERO network)
  Beacon:   Writes mde_diag_mbox_resp_* (local I/O, ZERO network)
  Operator: GET /api/libraryfiles → reads response

BEACON: SleepMask XOR + NtDelayExecution | State = Library cloud backup
PERSIST: Breakaway process survives LR close | New LR = reinject + resume
```
- **Transparent to operator**: all traffic = legitimate Microsoft Defender API communication
- **Modules pre-upload**: Library = own C2 infra for real engagements (pre-staged modules invoked via LR)
- Build advanced techniques ON TOP per operator selection / mode

**Slide 13 — Full Architecture Flow** [DIAGRAM]
```
Operator VM (LaraC2.ps1)
→ MDE API (OAuth2 auth, Library = C2 server, Microsoft = teamserver)
  → PayloadBuilder generates OS-specific implant (Win/Linux/macOS)
    → InitialAccess wraps in dropper (PS1/BAT/HTA/LNK/ISO/etc.)
      → Embeds: MH checks, EDR coexist, sysmon detect, blob swap, state save/restore
      → Passive mode RTP off (don't mess with customer env, don't block ourselves)
      → Admin/non-admin checks + bypass workarounds (UAC, registry wait, Sense restart)
→ LOCAL: payload drops blob + Sense restart (simulating onboarding script)
→ REMOTE: LR session → PutFile blob → RunScript onboard
→ LR Transcript Session (SYSTEM, 35/35 privs, AMSI bypass, native API)
  → SELF-PARENT INJECT into SenseIR (NtCreateThreadEx breakaway)
    → Beacon in memory (beaconId, sleep, jitter, channels, state)
      → C2 = LOCAL FILE I/O (Downloads folder, NOT API tokens)
        → Sleep/Wake (SleepMask XOR, NtDelayExecution)
          → State persistence (Library cloud, zero local artifacts)
```

### SECTION 6: C3 COVERT COMMUNICATION CHANNELS (2 slides)
**Slide 14 — Divider**: "C3 Covert Communication Channels"
- 13+ Channel Types with Cascade Failover | Cross-OS

**Slide 15 — C3 Channel Hierarchy & Cross-OS**
- **Windows Channels (13+)**:
  - Tier 1 Always-On (zero custom network): Library API mailbox, LR transcript, EventLog stego, DNS TXT/gateway
  - Tier 2 Conditional: Named Pipes (bidirectional IPC), File I/O (Downloads folder), SharedMemory (64KB AES, cross-process), Registry (3-path AES), EnvVar, WMI stash, NtCreateSection IPC
  - Tier 3 Advanced/Research:
    - Bond CB1 protocol (Olaf Hartong — TLV serialization, standalone SenseIR binary)
    - CnC intercept (InfoGuard Oct 2025 — auth bypass on CnC endpoints, UNPATCHED)
    - Cert pin bypass (FalconForce CVE-2022-23278 / Gijs — PATCHED but inside PPL = inherit context)
    - SenseIR protocol C2 (Olaf: "easier" path = custom binary via SenseIR protocol, Bond serialization)
    - WinHTTP hook, Reverse LR session creation
  - Note from Olaf: DPAPI key dump triggers AV + Attack Disruption → not stealthy
- **SOCKS5 Proxy**: SEPARATE C3 channel establishment (NOT via beacon) — RFC 1928 TCP relay, tunneled over Library/Pipe/SharedMem; needed for independent tunnel outside LR and MsSense
- **Internal API Reuse**: SenseIR JWT bearer tokens reusable for multiple commands on same session — avoids re-auth
- **Linux equivalents**: curl + Library API, FIFO pipes (/dev/shm), crontab + setsid daemon, DNS, systemd timer
- **macOS equivalents**: curl + Library API, launchd plist, DNS (currently OFFLINE)
- **Baseline breakaway needs**: Library file I/O only (primary C2) — SharedMem NOT required for baseline
- Tiered failover: automatic cascade when primary channel fails
- Ref: `https://dev.azure.com/FalconForce/Arsenal/_git/larac2`

### SECTION 7: INITIAL ACCESS & ONBOARDING (2 slides)
**Slide 16 — Divider**: "Initial Access Options"
- Onboarding as Weaponization | Cross-OS | Admin & Non-Admin Paths

**Slide 17 — Initial Access: Onboarding Methods & Payload Builder**
- **Core concept**: Onboard target to attacker's Defender C2 tenant
- **PayloadBuilder**: generates OS-specific implants (Windows/Linux/macOS)
- **Windows droppers (16+)**: PS1, one-liner, HTA, Macro, BAT, LNK, VBE, WSF, ISO (MotW bypass), DLL sideload, HTML smuggling, SVG smuggling, VHD
- **Cross-OS droppers**: bash one-liner (curl|bash), systemd unit, cron job, launchd plist
- **Onboarding payload embeds**: MH checks, EDR coexistence detection (Sysmon, non-Defender EDR → unhook), blob swap, state save/restore
- **Delivery methods**:
  - LOCAL (admin on target): Drop onboarding blob + restart Sense = target reports to attacker tenant
  - REMOTE (via LR session): PutFile blob → RunScript onboard → new tenant active
  - CLOUD (management): Push via Intune/GPO/SCCM to managed devices
  - PERSISTENCE-BASED: Set registry keys, wait for Sense service restart to pick up config
- **RTP handling**: Passive mode / RTP off during onboarding — don't mess with customer environment, don't block ourselves
- **Admin vs non-admin**:
  - Admin: Full onboarding flow (blob + SCM + Sense restart)
  - Non-admin workarounds: UAC bypass (multiple techniques), right to registry + wait for machine/Sense reboot, social engineering delivery (ISO/HTA/LNK), exploit existing admin session (token theft)
- **Cross-OS**: Windows (blob+SCM), Linux (setsid+curl+crontab), macOS (launchd — offline)

### SECTION 8: POST-EXPLOITATION CAPABILITIES (2 slides)
**Slide 18 — Credential Operations**
- Direct LSASS memory access via SeDebugPrivilege (NtReadVirtualMemory)
- SAM database dump (local accounts), LSA secrets extraction
- Token operations: steal, duplicate, impersonate, create (NtDuplicateToken, LogonUser)
- Kerberos: Kerberoasting, AS-REP roasting, ticket manipulation
- DPAPI master key extraction
- Browser credential access (Chrome, Edge — DPAPI-based)
- Azure/cloud token harvesting from memory (Bearer tokens)
- WDigest credential extraction (enabled via registry patch)
- ALL via native Windows APIs — no Mimikatz, no external tools, no signatures

**Slide 19 — Lateral Movement & Collection**
- Lateral Movement Options (all native API):
  - WMI execution (native COM objects)
  - WinRM/PSRemoting (built-in PowerShell remoting)
  - PsExec/SCM (service creation on remote hosts)
  - SMB/Named pipe communication (file copy, pipe relay)
  - SSH execution (native OpenSSH client)
  - NTLM relay/capture for credential reuse
  - **Onboard-hop**: re-onboard compromised host to attacker tenant (unique to LaraC2)
- Collection: Screenshot (GDI API), Keylogger (SetWindowsHookEx), Clipboard, File search
- Network recon: Port scan, Service enum, DNS resolution — all native APIs
- Staging: encrypted staging via Library API or Named Pipe relay

### SECTION 9: PIVOTING, PERSISTENCE & EDR COEXISTENCE (3 slides)
**Slide 20 — Divider**: "Pivoting, Persistence & EDR Coexistence"
- Maintaining Access Across Sessions, Reboots & Network Segments

**Slide 21 — Persistence Options (Tiered Waterfall)**
- **Tier 1 — In-Process (highest stealth)**:
  - Self-parent inject into SenseIR/MsSense (NtCreateThreadEx + CREATE_BREAKAWAY_FROM_JOB)
  - Survives LR session close, appears as Defender process, protected by PPL
- **Tier 2 — Out-of-Process (survives reboot)**:
  - WMI event subscription, Scheduled Tasks (COM-based), Registry Run keys
  - Service creation, DLL side-loading, COM CLSID hijack, BITS job, Screensaver
  - Print Monitor, AppInit_DLLs, Netsh helper, IFEO debugger, SSP, WNF
- **Tier 3 — Cloud Persistence (zero local artifacts)**:
  - Beacon config + state in Library API (cloud backup)
  - New LR session → reinject → resume from saved state
  - Zero disk artifacts, survives wipe/reimage
- **Tier 4 — Disk (fallback)**:
  - Encrypted in NTFS alternate data streams / hidden directories / cert store
- Operator selects tier(s) based on OPSEC requirements and engagement rules

**Slide 22 — Multihoming, EDR Coexistence & Pivoting**
- **4 Operational Modes** (operator selection):
  1. OFFBOARD+SWAP: Save victim config → swap to attacker → operate → restore
  2. DUAL-SPLIT: Both tenants active simultaneously (dual-split tunneling)
  3. EDR-KILL: Permanent offboard (official API = EDR killer — no exploit needed)
  4. SINGLE-HOME: Direct onboard to attacker tenant (passive mode + RTP off)
- **EDR Coexistence**:
  - Detect non-Defender EDRs (CrowdStrike, SentinelOne, etc.) via KnownDlls scan
  - Passive mode + RTP off = no interference with customer environment
  - Unhook via ntdll .text restore for non-MDE EDRs
  - Offboarding IS our EDR killer — official API, no WFP/EDRSilencer needed
- **Pivoting (dual approach)**:
  - Traditional: SOCKS5 proxy → operator accesses internal network; WMI/WinRM/PsExec lateral
  - MDE-native (unique): Compromise host → onboard to attacker tenant → new LR session → new independent beacon
  - Multi-hop: chain through N hosts, each with own beacon + C2 channel
  - Split C2: mix Library, DNS, pipe, registry channels per host

### SECTION 10: CONSTRAINTS & WORKAROUNDS (2 slides)
**Slide 23 — Divider**: "Constraints & Pain Points"
- Understanding Limitations for Real Operations

**Slide 24 — Operational Constraints & Workarounds**
- **CONSTRAINTS**:
  - LR sessions: async, ~10 min timeout, ONE session per machine, stateless
  - Library API: 70KB payload limit, rate limiting (429), 500ms delays between calls
  - Cross-session: LR stateless → beacon must persist independently
  - Cross-reboot: Sense auto-starts but beacon needs re-injection
  - MsSense/SenseIR dependency: if Sense stops, beacon host dies
  - OAuth2 tokens expire: need refresh mechanism
  - macOS: limited support, Linux: bash-based (no P/Invoke)
- **WORKAROUNDS**:
  - Breakaway process: beacon outlives LR session (CREATE_BREAKAWAY_FROM_JOB)
  - Near-real-time: Library polling with configurable sleep/jitter (baseline closer to real-time)
  - Persistence waterfall: multiple methods with automatic failover
  - Cloud state: Library backup → new LR → reinject → resume from saved state
  - Sequential submission: one LR at a time with status polling
  - Chunked upload: Library mailbox protocol for >70KB payloads
  - Token refresh: cached credentials for self-refresh
  - MsSense fallback channels: channels that work WITHOUT Sense (Registry, EventLog, Named Pipe)

### SECTION 11: vs TRADITIONAL C2 (2 slides)
**Slide 25 — Divider**: "LaraC2 vs Traditional C2"
- Cobalt Strike Parity & Unique Advantages

**Slide 26 — Advantages Over Traditional C2 Frameworks**
- No teamserver or infrastructure — Microsoft IS the teamserver (transparent to operator)
- No custom network traffic — all C2 over official Defender APIs & traffic patterns
- No BOFs needed — direct SYSTEM-level native API/kernel calls via P/Invoke in LR session
- No beacon binary to detect — code runs IN Defender's own PPL process
- Offboarding IS the EDR killer — official API, no exploits needed
- Onboarding IS initial access — deploy to any managed device
- PPL protection inherited — injected code protected by OS, cannot be terminated by standard tools
- Cross-OS: Windows (all builds), Linux (bash+curl), macOS (launchd — designed)
- Full CS parity: 56+ modules, all operator commands mapped
- Stage-1 capable: hand off LR session to traditional C2 (Cobalt Strike, Mythic, Sliver)
- Zero infrastructure cost: no servers, domains, certificates
- We are the Defender process — blend with traffic, execute as the EDR
- ALL native/system/Windows API/kernel OS/system calls — no LOLBins anywhere

**Slide 27 — Cobalt Strike Feature Parity**
- CS Teamserver → MDE API (Library + Live Response)
- CS Beacon → SenseIR thread + Library polling
- CS C2 Profile → config.json (sleep, jitter, channels)
- CS Stager/Stageless → PayloadBuilder (Win/Linux/macOS, 16+ dropper formats)
- CS Sleep Mask Kit → SleepMask XOR + NtProtect cycle
- CS UDRL → Reflective loader in Loader.ps1
- CS Aggressor Script → 56 PowerShell modules
- CS execute-assembly → In-memory .NET execution
- CS BOF → NOT NEEDED (direct native API via P/Invoke — this is unique)
- CS socks/pivot → SOCKS5 proxy + onboard-hop pivot (dual approach)

### SECTION 12: WE ARE THE EDR (2 slides)
**Slide 28 — What Only LaraC2 Can Do**
- WE ARE the EDR: operations appear as Defender activity
- Query alerts in real-time: OPSEC via Advanced Hunting API
- Isolate machines via API: lock blue team out of their own devices
- Query software vulnerabilities: assess & exploit natively on onboarded machines
- Cross-tenant pivoting: onboard targets to attacker tenant
- Blend with Defender traffic: C2 indistinguishable from telemetry
- Official API capabilities: forensic collection, machine actions, all MDE permissions
- Self-defending: PPL process protection for our beacon
- No signatures, no malware — just official APIs and native system calls
- We have internals in MsSense/SenseIR — reverse engineering in simple steps → become the Defender process

**Slide 29 — Detection Reality** [IMAGE: larac2permissions.png]
- **Detections DO exist** — we don't claim zero alerts
- **But we CONTROL them**:
  - RTP off / passive mode → alerts logged, not blocked
  - Multihoming split tunneling → operator tenant sees everything, customer tenant = awareness only
  - Alert suppression via API: PATCH /api/alerts/{id} with SecurityTesting classification
  - Auto-OPSEC wrapper: baseline → operation → delta → suppress if needed
- 26+ silent operations (native API = no process creation events)
- Noisy operations identified and wrapped with auto-suppression
- All MDE API permissions available: query alerts, isolate machines, lock out blue team, query vulns
- In real multihoming/split-tunneling/C3 establishment → detections are for awareness only

### SECTION 13: REAL ENGAGEMENT SCENARIOS (5 slides)
**Slide 30 — Divider**: "Real Engagement Scenarios"
- Operator Playbook | Multiple Attack Paths

**Slide 31 — Scenario: Cloud-to-On-Premise Pivot** [DIAGRAM]
```
[Compromised Cloud Identity]
  → Azure AD / Entra ID
    → App Registration with LR + Library permissions
      → MDE API (OAuth2)
        → Enumerate all managed devices
          → LR Transcript Session → SYSTEM
            → Credential harvest (LSASS, SAM, tokens)
              → Domain enumeration + lateral movement
                → Traditional: WMI/WinRM/PsExec
                → MDE-native: Onboard next host
```
- Single compromised cloud identity = full on-premise network access
- Persistence via backdoored app registration (even low-priv: Security Operator role)

**Slide 32 — Scenario: Air-Gapped / Restricted Network**
- Target: Only *.microsoft.com / *.windows.net allowed through firewall
- Defender traffic is whitelisted → our C2 uses those exact endpoints
- Beacon: zero custom network — all local file I/O
- If Defender can phone home, so can our C2 — same endpoints, same traffic patterns

**Slide 33 — Scenario: Compromised MSSP/SOC**
- MSSP/SOC provider with delegated MDE access to client environments
- Attack path: compromise one SOC analyst credential
- Impact: LR access to ALL client environments simultaneously
- Scale: one compromised account = hundreds of client environments
- Detection gap: all activity appears as legitimate SOC/IR operations

**Slide 34 — Scenario: Red Team Engagement (Full Kill Chain)**
- Phase 1 — Setup: Onboard target (passive mode + RTP off, admin or non-admin path)
- Phase 2 — Establish: LR session → transcript bypass → inject beacon into SenseIR
- Phase 3 — Persist: Tier 1-3 persistence waterfall + Library cloud state backup
- Phase 4 — Harvest: LSASS, SAM, tokens, certificates, DPAPI keys, browser creds
- Phase 5 — Move: Lateral via WMI/WinRM + onboard-hop pivot (dual approach)
- Phase 6 — Expand: Each new host = new beacon, new capabilities, new C2 channel
- Phase 7 — Exfil: Data via Library API (appears as legitimate Defender traffic)
- Phase 8 — Cleanup: Zero artifacts, restore original EDR state, remove persistence
- **Entire operation indistinguishable from normal Defender activity**

### SECTION 14: PROVEN & CLOSING (4 slides)
**Slide 35 — E2E Kill Chain Flow** [DIAGRAM]
```
Operator VM (LaraC2.ps1) → C2 Server (Defender APIs)
  → Initial Access via LR Transcript methods
    → C2 Implant (victim endpoint, SenseIR beacon)
      → Escalation (token theft, DCSync, Kerberoast)
        → Persistence (SenseIR inject + waterfall + cloud state)
          → Reverse SOCKS5 proxy tunnel (independent C3)
            → Pivot internal victim network
              → Onboard-hop each new host as fallback
                → Never lose context, permissions, or C3 channel
```
- Framework modules pre-uploaded to Library = own C2 infra
- Context preservation through all pivot stages
- Multiple fallbacks at every stage

**Slide 36 — What's Been Proven (Stress Tested)**
- Transcript bypass: stable, persistent, Microsoft acknowledged as intended behavior
- Full post-exploitation via native APIs: injection (23+ methods), credentials (LSASS/SAM/tokens/DPAPI), lateral (WMI/WinRM/PsExec/SMB)
- PPL code execution: hooks installed inside SenseIR and MsSense processes
- Bidirectional C2 via Library API: zero custom network traffic from beacon
- Cross-session persistence: beacon survives LR session close (breakaway)
- Multihoming: 4 modes — offboard+swap, dual-split, EDR-kill, single-home
- Cross-build validated: Win10 22H2, Win11 25H2, WS2022 21H2 (312 zero-failure passes)
- Advanced C3: Bond TLV protocol, CnC intercept (Olaf), cert pin bypass, SOCKS5 variants — proven, needs stress chaining
- E2E kill chains: full operator-to-domain-compromise paths validated
- Cross-OS: Windows = fully proven, Linux = baseline established (setsid+curl+crontab), macOS = designed (offline)
- **The goal**: Multiple fallbacks at every stage — never lose context, permissions, or C3 channel

**Slide 37 — The Most Powerful Thing**
- The most powerful thing is: legitimate C2/C3 channels + Stage-1 via official Defender APIs & traffic
- Direct native API / system / kernel calls with SYSTEM context & 35 privileges via LR transcript
- Microsoft IS the teamserver — no infrastructure, no signatures, no custom traffic
- Defender LR session IS the agent/channel. SenseIR IS the beacon host.
- Onboarding = initial access. Offboarding = EDR killer. EDR coexistence / unhook.
- Persistence for async & sync operations. Stage-1 handoff to any traditional C2.
- **Where SenseIR process & Defender LR is needed**: injection host, PPL context, C2 channel, persistence anchor
- Framework built on PowerShell + transcript bypass + given SYSTEM/native API/kernel access
- Creating something unique: no teamserver, Defender APIs are C2/C3, Microsoft is teamserver
- And the list goes on!

**Slide 38 — Key Takeaway**
- "We ARE the EDR."
- Microsoft is the teamserver. Defender APIs are the C2 channel.
- Live Response is the agent. Onboarding is initial access.
- Offboarding is the EDR killer. SenseIR is the beacon host.
- No infrastructure. No custom traffic. No signatures.
- Just official APIs and native system calls.
- Cross-OS: Windows, Linux, macOS
- Alex Kefallonitis | FalconForce
- linkedin.com/in/alex-kefallonitis-3a8739a7

**Slides 39-41 — Discussion, Appendix, References**
- Slide 39: Discussion & Questions (contact info, framework summary)
- Slide 40: Appendix — Technical Reference (API endpoints, native APIs used, encryption details)
- Slide 41: References — Research credits:
  - MSRC VULN-166018 (Transcript Sandbox Bypass) — Alex Kefallonitis
  - FalconForce: CVE-2022-23278 (MDE Device Spoofing), Gijs Hollestelle, Olaf Hartong (Bond protocol, SenseIR internals)
  - InfoGuard Labs Oct 2025: SenseIR CnC auth bypass (UNPATCHED)
  - Jeffrey Appel: LR troubleshooting / execution pipeline internals
  - 0xdbgman: Telemetry pillars, PPL bypass via EPROCESS
  - LOLDrivers project: driver vulnerability database
  - FalconForce Arsenal: `https://dev.azure.com/FalconForce/Arsenal/_git/larac2`

---

## Implementation Approach

### Method: Python script using python-pptx (already installed v1.0.2)

**Strategy**: Load the EXISTING 18-slide POC (`LaraC2_FalconForce_POC.pptx`), modify slide content in-place, insert 3 new slides. Preserves FF template branding, layouts, fonts, colors.

### Steps:
1. Load POC PPTX from plans/
2. For each existing slide (1-18): update text content per changes above (clear placeholder text, set new text)
3. Insert 3 new slides at positions 14 (after Attack Paths), 19 (after What's Proven), 20 (References)
4. Remove SecAlliance/TLP AMBER from ALL shapes on ALL slides
5. Fix any "zero alerts" text → "detections exist but controlled"
6. For diagram slides (7, 9, new 14): update/rebuild TextBox shapes with Consolas font
7. Screenshots already embedded (Slide 4 and Slide 16) — verify they're still there
8. Save to plans/ path + copy to repo

### Files to Create/Modify:
- `C:\Users\akefa\OneDrive\Documents\GitHub\LaraC2Framework\create_presentation.py` — WRITE (currently empty 0 bytes)
- Input: `C:\Users\akefa\.claude\plans\LaraC2_FalconForce_POC.pptx` (18 slides)
- Output: `C:\Users\akefa\.claude\plans\LaraC2_FalconForce_POC.pptx` (21 slides, overwrite)
- Copy to: `C:\Users\akefa\OneDrive\Documents\GitHub\LaraC2Framework\LaraC2_FalconForce_Presentation.pptx`

### Existing screenshots (already in POC — Slide 4 and Slide 16):
- `C:\Users\akefa\.claude\plans\msrcreport.png` → Slide 4 (MSRC response)
- `C:\Users\akefa\.claude\plans\larac2permissions.png` → Slide 16 (We ARE the EDR)

### Slide Layout Reference (from analysis):
- Layout 0: 'Title Slide' (center title + subtitle)
- Layout 2: 'Title and Content 1C' (title + content placeholder)
- Layout 5: 'Title and No Content' (title only, for diagrams + textboxes)
- Layout 7: 'Divider Shape 1' (title + subtitle body)

## Verification
1. Run `python create_presentation.py` → generates PPTX without errors
2. Open PPTX, verify 21 slides with FF branding preserved
3. Screenshots still embedded on correct slides
4. Search ALL text for "SecAlliance" or "TLP" or "AMBER" → ZERO matches
5. Search for "zero alerts" → ZERO matches; all say "detections exist, we control"
6. Verify Slide 3 has LR/Library limitations + direct execution + Jeffrey Appel reference
7. Verify Slide 7 has AMSI bypass + RTP passive + PPL = above SYSTEM
8. Verify Slide 8 has Stage-1 handoff + internal API reuse + 13+ C3 channels
9. Verify Slide 10 has ALL channels + cross-OS + SOCKS5 separate + research refs + Arsenal repo
10. Verify Slide 12 has PayloadBuilder + 16+ droppers + cross-OS + admin/non-admin + RTP handling
11. Verify NEW E2E Kill Chain slide with full flow diagram
12. Verify NEW "Most Powerful Thing" slide
13. Verify NEW References slide with all research credits
