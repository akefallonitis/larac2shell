# LaraC2 Beta — Production Readiness Plan v3

## Context

**Where we are**: LaraC2-Beta has 14 lib + 19 modules + 5 UI = complete structure. 280/280 unit tests pass OFFLINE (mocked). E2E verified API connectivity + payload builds but NEVER executed real commands on target (HTTP 400 "machine busy" on LR). All testing was offline mocked — no real engagement cycle verified.

**What's missing**: Real execution. Every function exists in code but none have been validated with actual LR sessions, real credential dumps, real lateral movement, real persistence survival, real async mailbox polling, or real multihoming swaps.

**Goal**: Make it actually work end-to-end. Unified test framework (offline + online + stress). Fix/enhance everything discovered during real testing. Clean consolidated production beta.

**Active repo**: `C:\Users\akefa\Repos\LaraC2-Beta` (all work happens here)
**Reference** (read-only, consolidate patterns NOT files):
- `C:\Users\akefa\Repos\LaraC2Framework-main` — implant/, proven-methods/, Test-BallPitMultihoming.ps1
- `C:\Users\akefa\Repos\LaraC2` — reference/docs/, original tests

**Environment**: BH (BlackHat VM, PS5, local admin), ballpit.int C2 tenant, akefallonitis-linux-lr (Linux target)

---

## Gap Analysis

### CONFIRMED WORKING (offline verified)
- Auth: 4 OAuth2 flows (real token against ballpit.int)
- API: machine enumeration (83 machines), library list, alert query
- PayloadBuilder: 19 modules x all actions = 49+ payload builds
- Console: 50+ commands route correctly
- Crypto: AES-256-CBC, XOR, SHA256 roundtrips
- OutputEngine: envelope wrap/extract with markers
- All PS5 compatibility rules enforced

### NEVER TESTED LIVE
| Gap | Impact | Phase |
|-----|--------|-------|
| Sync LR execution (RunScript -> poll -> result) | BLOCKING - core value | 2 |
| Real module output parsing from LR | BLOCKING - nothing displays | 2 |
| Async beacon (breakaway -> mailbox -> execute) | HIGH - persistence | 4 |
| Initial access payload with scenario detection | HIGH - onboarding | 3 |
| Real credential extraction (SAM/LSASS) | HIGH - cred access | 5 |
| Real lateral movement (WMI with elk-adm) | HIGH - pivoting | 5 |
| Real multihoming (blob swap testscripts/ballpit) | HIGH - multi-tenant | 5 |
| AMSI/ETW bypass on live system | MEDIUM - evasion | 5 |
| Cross-OS execution (Linux lara_loader.sh) | MEDIUM - parity | 5 |
| Persistence survival across LR session close | MEDIUM - async | 4 |
| Library caching on Linux/macOS | MEDIUM - cross-OS | 5 |
| Queue/requeue/cancel/list operations | LOW - UX | 4 |

### PATTERNS TO CONSOLIDATE (from reference repos, rewrite for LaraC2)
| Pattern | Source | Target | Notes |
|---------|--------|--------|-------|
| Scenario detection (tenant/EDR/AV check) | Test-BallPitMultihoming.ps1 | lib/InitialAccess.ps1 | Rewrite with LaraC2 NativeApi pattern |
| Advanced Hunting queries | LaraC2Framework-main/lib/AlertsApi.ps1 | lib/Hunting.ps1 | KQL for DeviceEvents, ProcessEvents |
| Target-side beacon loop | implant/Persistence.ps1 waterfall | persistence.ps1 module | Align with BeaconEngine mailbox format |
| Registry state save/restore | Test-BallPitMultihoming.ps1 | multihoming.ps1 | AES-encrypted blob backup |

---

## Architecture (Final)

```
LaraC2-Beta/
├── LaraC2.ps1                     # Entry point (interactive + headless + script)
├── config/
│   ├── config.example.json        # Template (nothing hardcoded)
│   └── config.json                # Active (gitignored, has real secrets)
│
├── lib/                           # 16 core engine files (14 existing + 2 new)
│   ├── Config.ps1                 # JSON config load/validate
│   ├── Logger.ps1                 # Structured logging + Get-SafeSubstring
│   ├── Crypto.ps1                 # AES-256-CBC, XOR, SHA256, CSRNG
│   ├── Auth.ps1                   # OAuth2: app_reg, device_code, ropc, user_interactive
│   ├── Api.ps1                    # MDE API: rate-limit, retry, machine availability
│   ├── Session.ps1                # LR session lifecycle + real execution pipeline
│   ├── TargetManager.ps1          # Multi-target: aliases, groups, API import
│   ├── TaskQueue.ps1              # Async task queue: timeout, cancel, wait-all
│   ├── OutputEngine.ps1           # Envelope wrap/extract, cross-OS parse
│   ├── PayloadBuilder.ps1         # Module registry, build, compound, struct dedup
│   ├── BeaconEngine.ps1           # Async mailbox: queue/poll/result + heartbeat
│   ├── HistoryEngine.ps1          # Operation log, MITRE tagging
│   ├── AlertsApi.ps1              # OPSEC: alert monitor, resolve, baseline/delta
│   ├── Cleanup.ps1                # Artifact tracking, library/disk/process cleanup
│   ├── InitialAccess.ps1          # NEW: payload builder + scenario detection
│   └── Hunting.ps1                # NEW: Advanced Hunting KQL queries + correlation
│
├── modules/                       # 19 payload modules (unchanged structure)
│   ├── recon/ (4)                 # host-enum, net-enum, domain-ops, file-ops
│   ├── credential/ (3)            # cred-harvest, ticketops, token-priv
│   ├── evasion/ (5)               # defense-patch, edr-control, injection, procreplace, timestomp
│   ├── execution/ (3)             # code-exec, spawn, persistence
│   ├── lateral/ (1)               # remote-exec
│   ├── collection/ (1)            # live-capture
│   └── access/ (2)                # multihoming, access-control
│
├── ui/                            # 5 UI files (enhanced)
│   ├── Console.ps1                # REPL + routing + access/hunt commands
│   ├── TabComplete.ps1            # CS parity completions
│   ├── Banner.ps1, Theme.ps1, Report.ps1
│
├── tests/                         # Unified test framework
│   ├── Run-Tests.ps1              # -Suite unit|online|stress|e2e|all
│   ├── config/
│   │   ├── test.config.example.json  # Template for test creds
│   │   └── test.config.json       # Real creds (gitignored)
│   ├── unit/ (16 files)           # Offline mocked (existing, 280 tests)
│   ├── online/                    # NEW: Real API tests
│   │   ├── TestHelpers.ps1        # Shared: init context, assert API, check alerts
│   │   ├── Auth.Online.Tests.ps1
│   │   ├── Api.Online.Tests.ps1
│   │   ├── Session.Online.Tests.ps1
│   │   ├── Library.Online.Tests.ps1
│   │   ├── SyncCycle.Online.Tests.ps1
│   │   ├── AsyncCycle.Online.Tests.ps1
│   │   └── ModuleExecution.Online.Tests.ps1
│   ├── stress/                    # NEW: Rate limit + concurrency
│   │   └── RateLimit.Stress.Tests.ps1
│   ├── e2e/                       # Enhanced E2E
│   │   ├── E2E-FullCycle.ps1      # Existing (update for real execution)
│   │   ├── E2E-Engagement.ps1     # NEW: Full engagement chain
│   │   ├── E2E-Multihoming.ps1    # NEW: Tenant swap round-trip
│   │   └── E2E-CrossOS.ps1        # NEW: Linux/macOS validation
│   └── integration/               # Existing Framework.Tests.ps1
│
├── blobs/                         # Onboarding/offboarding blobs (existing)
├── docs/                          # Architecture, Security Matrix, API Limits, Operator Guide
├── output/, loot/, data/history/  # Runtime dirs
```

---

## Two Architectures

### Sync: Live Response Direct
```
Operator → Console → PayloadBuilder → OutputEngine → Session
  → Api: check machine available, open/reuse LR session
  → Api: Add-LibraryFile (upload script)
  → Api: Invoke-LiveResponse (RunScript)
  → Api: Wait-MachineAction (poll ~10min max, 3s intervals)
  → Api: Get-LiveResponseResult (download blob)
  → OutputEngine: Extract-OutputFromResult (parse markers)
  → Console: display, HistoryEngine: log, Cleanup: track
```

### Async: Library Mailbox Beacon
```
Deploy: Operator → persistence breakaway → creates process with:
  - CREATE_BREAKAWAY_FROM_JOB (escape LR job object)
  - PPID spoof to SenseIR (blend in process tree)
  - Beacon loop: poll \atp\downloads for cmd JSON, execute, write result JSON
  - Sleep + jitter between polls, XOR encrypted payloads

Operate: Operator → beacon queue <cmd>
  → BeaconEngine: Queue-MailboxCommand → Api: Add-LibraryFile (cmd JSON)
  → Target beacon picks up, executes, writes resp JSON
  → Operator: beacon results → BeaconEngine: Get-MailboxResults

Monitor: heartbeat PING/PONG, reinjection if dead, transparent to operator
```

---

## Phased Execution Plan

### PHASE 0: Repository Setup (30 min)
**Move .claude project context to LaraC2-Beta**

- [ ] Create `.claude/projects/c--Users-akefa-Repos-LaraC2-Beta/memory/`
- [ ] Copy+update MEMORY.md (paths, status, "active repo" = LaraC2-Beta)
- [ ] Verify: open LaraC2-Beta in VSCode, Claude loads memory
- [ ] Git init + first commit on LaraC2-Beta if not done
- [ ] Add to .gitignore: `config/config.json`, `tests/config/test.config.json`, `*.log`, `output/`, `loot/`

### PHASE 1: Unified Test Framework (4-6 hrs)
**Enable real API testing alongside existing offline tests**

- [ ] Create `tests/config/test.config.example.json` — template with placeholders
- [ ] Create `tests/config/test.config.json` — real ballpit.int creds (gitignored)
- [ ] Create `tests/online/TestHelpers.ps1`:
  - `Initialize-OnlineTestContext` — load test config, authenticate, return token+machineId
  - `Get-TestMachineId` — resolve BH from API
  - `Assert-ApiReachable` — quick connectivity check
  - `Invoke-HuntingQuery` — run KQL, return results (for API-side verification)
- [ ] Modify `tests/Run-Tests.ps1` — add `-Suite unit|online|stress|e2e|all` parameter
- [ ] Create `tests/online/Auth.Online.Tests.ps1` — real token acquisition, JWT parsing, expiry check
- [ ] Create `tests/online/Api.Online.Tests.ps1` — GET /api/machines, library list, alert query
- [ ] Create `tests/online/Library.Online.Tests.ps1` — upload, list, download, delete cycle
- [ ] **Verify**: `Run-Tests.ps1 -Suite unit` = 280/280, `Run-Tests.ps1 -Suite online` = all green

### PHASE 2: Sync Pipeline — Make It Actually Work (8-12 hrs)
**The #1 blocker: real LR command execution**

- [ ] Debug HTTP 400 "machine busy":
  - Add `Get-MachineLRStatus` to Api.ps1 — check for existing active sessions
  - Add `Wait-MachineAvailable` — poll until machine not busy
  - Add retry logic for 400 with machine-busy detection
- [ ] Fix `Invoke-SessionCommand` in Session.ps1 for real execution:
  - Verify LR API payload format (Commands array structure)
  - Fix result retrieval (GetLiveResponseResultDownloadLink blob handling)
  - Fix `Parse-LiveResponseOutput` for real LR output (script_name, exit_code, script_output)
  - Add session timeout detection + auto-refresh
- [ ] Fix `Extract-OutputFromResult` in OutputEngine.ps1 — handle real LR transcript output
- [ ] Create `tests/online/SyncCycle.Online.Tests.ps1`:
  - Auth → get BH → open LR → `whoami` → verify "nt authority\system"
  - `hostname` → verify BH name
  - host-enum module → verify structured output with markers
  - Encrypted output → verify decrypt works
  - After each: `Invoke-HuntingQuery` DeviceProcessEvents for verification
- [ ] Create `tests/online/ModuleExecution.Online.Tests.ps1`:
  - Safe modules: host-enum, net-enum, domain-ops, file-ops, defense-patch check, code-exec whoami
  - Build + execute + extract + verify per module
  - Destructive modules: payload build only (defer execution to Phase 5)
- [ ] **Verify**: Execute `whoami` on BH via full sync, get "nt authority\system". Execute host-enum, get structured sysinfo.

### PHASE 3: Initial Access Payload Builder (6-8 hrs)
**Streamlined onboarding with environment detection**

- [ ] Create `lib/InitialAccess.ps1`:
  - `New-InitialAccessPayload -OS windows|linux|macos -Mode analyze|full`:
    - **3 scenario checks** (rewrite from Test-BallPitMultihoming.ps1 patterns):
      1. Defender tenant check: read OnboardingInfo registry, compare OrgId to C2 tenant
      2. EDR coexistence: query SecurityCenter2\AntivirusProduct, check for CrowdStrike/SentinelOne/etc
      3. AV status: RTP, AMSI, Tamper Protection state
    - **Per-scenario response**:
      - Same tenant → skip onboard, use library mailbox directly
      - Different tenant, no TP → normal offboard+onboard
      - Different tenant, TP on → force switch (NtSuspendProcess PPL)
      - No Defender → install passive + onboard
      - Third-party EDR → set passive mode, coexist
    - Returns callback info: OS, hostname, domain, IP, Defender version, RTP, AMSI, TP, user context, privileges
  - `New-MultihomingPayload` — analyze → backup blob → offboard/force → onboard → verify → callback
  - Cross-OS: Windows .cmd, Linux .py (blobs/), macOS .sh (blobs/)
  - Dynamic blob extraction from files in `blobs/` directory
- [ ] Add to LaraC2.ps1 load order (after PayloadBuilder.ps1)
- [ ] Add console commands: `access generate`, `access onboard`, `access status`
- [ ] Test with/without admin, with/without TP — identify what needs bypass/escalation
- [ ] **Verify**: Generate Windows payload, execute on BH, get environment callback. Test registry read/write for onboarding with TP on/off.

### PHASE 4: Async Operations Full Cycle (8-12 hrs)
**Beacon persistence across LR sessions**

- [ ] Enhance `BeaconEngine.ps1`:
  - Fix target-side beacon loop format to match operator-side polling
  - Add heartbeat: `Test-BeaconAlive` (PING/PONG via mailbox)
  - Add `Watch-Beacons` — background polling, flag DEAD if N missed heartbeats
  - Add auto-reinjection option: if DEAD + machine reachable → redeploy via LR
- [ ] Fix `persistence.ps1` module:
  - Align breakaway beacon code with BeaconEngine mailbox JSON format
  - Breakaway: CREATE_BREAKAWAY_FROM_JOB + PPID spoof
  - Beacon loop inside breakaway: poll `\atp\downloads\mde_diag_mbox_cmd_*.json`, execute, write resp
  - Sleep + jitter, XOR encrypted, self-cleanup
- [ ] Add transparent async routing in Console.ps1:
  - If target has `HasImplant = $true`, auto-route through BeaconEngine
  - Show async results when they arrive (polling)
- [ ] Queue operations: queue, list, cancel, requeue
- [ ] Create `tests/online/AsyncCycle.Online.Tests.ps1`:
  - Deploy breakaway on BH via sync LR
  - Queue `whoami` via library mailbox
  - Poll for result, verify output
  - PING/PONG heartbeat test
  - Close LR session → verify beacon still alive
  - Send EXIT → verify beacon stops
  - Cleanup breakaway process
- [ ] **Verify**: Deploy beacon, queue command, get result back. Beacon survives LR close.

### PHASE 5: Full Engagement E2E + Security Matrix (12-16 hrs)
**Everything works together in real scenarios**

- [ ] **Security matrix on BH** (change settings, test each combo):
  | Config | AMSI | RTP | TP | Admin | Test |
  |--------|------|-----|-----|-------|------|
  | Default LR | ON | ON | ON | SYSTEM | defense-patch → host-enum → cred-harvest |
  | Post-patch | OFF | ON | ON | SYSTEM | Full recon + cred without AMSI blocks |
  | Relaxed | OFF | OFF | OFF | SYSTEM | All modules unrestricted |
  | Limited | ON | ON | ON | NO | What works without admin? |

- [ ] **Full engagement chain** (`tests/e2e/E2E-Engagement.ps1`):
  1. Initial access (or direct interact BH)
  2. Recon: host-enum, net-enum, domain-ops
  3. Evasion: defense-patch both (AMSI+ETW)
  4. Cred access: cred-harvest sam, cred-harvest lsass
  5. Persistence: persistence breakaway
  6. Lateral: remote-exec wmi (elk-adm/Pass123! to another machine)
  7. Pivot: multihoming on lateral target
  8. Cleanup: full cleanup
  9. OPSEC: query alerts, Advanced Hunting, calculate score

- [ ] **Multihoming round-trip** (`tests/e2e/E2E-Multihoming.ps1`):
  1. Analyze current state on BH
  2. Save blob backup to operator-side `blobs/`
  3. Force switch to ballpit C2 tenant
  4. Verify machine appears in C2 portal
  5. Execute commands on new tenant
  6. Restore original tenant
  7. Verify machine returns
  - Test with TP on → need NtSuspendProcess? Need reboot? Wait for SenseIR restart?

- [ ] **Cross-OS** (`tests/e2e/E2E-CrossOS.ps1`):
  - akefallonitis-linux-lr: lara_loader.sh execution, host-enum Linux, library path verification
  - Test library caching issue workaround

- [ ] **Credential chain**: dump SAM → spawn make_token → remote-exec wmi → recon on next hop

- [ ] **OPSEC at every step**: Set-OpsecBaseline → operation → Get-OpsecDelta → log

- [ ] **Verify**: Full engagement chain completes. Multihoming round-trips. Cross-OS works. All findings documented.

### PHASE 6: Advanced Hunting & API Intelligence (4-6 hrs)
**See both sides: operator actions + MDE detection**

- [ ] Create `lib/Hunting.ps1`:
  - `Get-ProcessEvents -MachineId $id -MinutesBack 30` — DeviceProcessEvents KQL
  - `Get-FileEvents`, `Get-NetworkEvents`, `Get-RegistryEvents` — same pattern
  - `Get-AlertsForMachine` — AlertInfo + AlertEvidence joined KQL
  - `Get-LaraC2Footprint` — KQL for our specific artifacts (SenseIR children, library files)
  - `Get-OperationTimeline` — correlate HistoryEngine log with MDE events (our timestamp vs their timestamp)
- [ ] Add console commands: `hunt processes|files|alerts|timeline|footprint [machine] [minutes]`
- [ ] Document API limitations (from real testing experience):
  - Actual rate limits observed vs documented
  - Session timeout behavior
  - Machine busy patterns and recovery
  - Library caching delays per OS
  - Concurrent session real limits
- [ ] Create `docs/API_LIMITATIONS.md`, `docs/SECURITY_MATRIX.md`
- [ ] **Verify**: `hunt timeline bh` shows correlated view of our operations + MDE events

### PHASE 7: Polish, Docs, Production Baseline (4-6 hrs)
**Clean up everything discovered during real testing**

- [ ] Fix all bugs found in Phases 2-6
- [ ] Enhance error handling based on real failure modes
- [ ] Update all unit tests for any function signature changes
- [ ] Headless mode: `-Script` parameter (read commands from file), `-OutputFormat json`
- [ ] State persistence: save/restore beacon state across framework restarts
- [ ] Final test run: `Run-Tests.ps1 -Suite all` — every suite green
- [ ] Create `docs/OPERATOR_GUIDE.md` — setup → first session → full engagement
- [ ] Create `docs/ARCHITECTURE.md` — technical reference
- [ ] Update MEMORY.md with final status
- [ ] **Verify**: Fresh clone → config → full engagement works

---

## CS Command Parity (Permanent, Hardcoded)

| CS Name | LaraC2 Module | Action | Alias |
|---------|--------------|--------|-------|
| hashdump | cred-harvest | sam | samextract |
| logonpasswords | cred-harvest | lsass-direct | credextract |
| spawn | spawn | sacrificial | sacrifice |
| clipboard | live-capture | clipboard | clipmon |
| inline-execute | code-exec | bof | bof |
| dllinject | injection | refldll | refldll |
| remote-exec | remote-exec | wmi/smb | lateral |

---

## What's IN Beta vs Deferred

| IN Beta | Deferred (v2+) |
|---------|----------------|
| Sync LR execution | SleepMask / BeaconGate |
| Async library mailbox | UDRL Loader |
| 4 auth methods | Staged/Stageless (onboard IS the implant) |
| 19 modules, CS parity | Direct/indirect syscalls (PPL-Light = clean ntdll) |
| Cross-OS (Win/Lin/Mac) | SOCKS proxy (multihoming IS pivoting) |
| MDE-native persistence | EDR unhooking (only for OTHER EDRs) |
| Multihoming + blob swap | Advanced persistence waterfall (7-method) |
| Initial access + scenarios | RegistryStash / WmiStash (library = native exfil) |
| OPSEC monitoring + hunting | |
| Security matrix tested | |
| Unified test framework | |

---

## API Constraints (Known)

| Constraint | Documented | Handling |
|------------|-----------|----------|
| Commands/min | 10 | Rate limiter in Api.ps1 |
| Library ops/hour | 100 | Separate rate counter |
| Sessions/machine | 1 | Session reuse + Wait-MachineAvailable |
| Session timeout | 30 min | Auto-refresh |
| Script timeout | ~10 min | TaskQueue timeout tracking |
| Max file size | 20 MB | Chunked upload |
| Concurrent sessions | 25 | Session pool management |

---

## Execution Rules

- **Each phase**: code → test → fix → iterate → verify → next
- **Autonomous**: iterate until working before moving on
- **Think like operator**: what needs to work to verify the rest?
- **Real testing**: use BH machine, real creds, real API calls
- **Both sides**: after each operation, check via API what MDE saw
- **No copy-paste**: consolidate patterns from reference repos, rewrite for LaraC2
- **Config-driven**: secrets in config.json/test.config.json, never hardcoded in framework
- **PS5 only**: no `??`, no `?.`, no ternary, no `$PSStyle`, no `Clean {}`
