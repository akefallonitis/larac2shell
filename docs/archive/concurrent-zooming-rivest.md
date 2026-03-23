# Consolidated Mega Stress Test — Clean Rebuild

## Context

18+ iterations of stress testing across 60 harnesses, 27 stubs, 30 result files — scattered, overlapping, mixing delivery tests with credential extraction, injection, persistence. Many API edge cases assumed rejected but never tested (`RunCommand`, `Run`, built-in console commands as types). Random script hijacking proved scripts run but Args were ignored — never tested scripts with `HasParameters=true`. Never explored Defender's on-disk folders. Docs have stale data (A9 Unicode fullwidth was ACCEPTED, not rejected).

**Goal**: One consolidated mega stress test. Every delivery mechanism, every direct execution method, every API edge case. Simple standardized payload only (`whoami` + P/Invoke context check). Archive everything else.

**Constraint**: Stay within SenseIR process tree — no indirect methods (schtasks, WMI process create, services, Start-Process) that break out of SenseIR → PowerShell chain. No persistence, injection, credential access, or advanced bypasses.

---

## Corrections from Previous Research (Stale Data)

| Item | Previous Docs Said | Actual Result | Source |
|------|-------------------|---------------|--------|
| A9 Unicode fullwidth ScriptName | REJECT (400) | **ACCEPTED (200)** | iter10_results.txt |
| A23 Reversed command order | REJECT | **ACCEPTED (200)** | iter10_results.txt |
| A25 No Comment field | REJECT | **ACCEPTED (200)** | iter10_results.txt |
| A32 PutFile + RunScript diff names | — | REJECTED (400) | iter10_results.txt |
| LIB6 ParametersDescription | — | Rate limited (429) — never actually validated | iter10_results.txt |
| LIB9 .py via RunScript | REJECT | **ACCEPTED in iter15e** (P1_C) | Contradicts iter10 |
| P1_E Random script hijacking | "Args injection works" | Args IGNORED — script ran own code | iter15e_results.txt |

---

## Phase 0: Archive

Move existing work to `archive/`:
```
archive/stubs/         ← all 27 files from stubs/
archive/tests/         ← all 60 harnesses + 30 results from tests/
```

**Keep at root**: `README.md`, `TECHNIQUES.md`, `REFERENCES.md`, `CLAUDE.md`, `docs/`, `research/`

**Stubs explained**: Small PowerShell scripts (3-16 lines) uploaded ONCE to MDE Library API, then reused unlimited times via `RunScript(ScriptName=stub, Args=payload)`. The stub receives and executes whatever code is in Args. Three key ones:
- `st3_b64exec.ps1` (5 lines) — Base64 decode → ScriptBlock::Create → execute
- `st3_argsforbidden.ps1` (16 lines) — raw PS code in Args → ScriptBlock::Create → execute
- `st3_cmdwrap.ps1` (11 lines) — Args → `cmd.exe /c`

Archive all 27, recreate the 3 essential ones with clean names.

---

## Phase 1: New File Structure

```
stubs/
  executor_b64.ps1           # = st3_b64exec.ps1 (5 lines, identical)
  executor_raw.ps1           # = st3_argsforbidden.ps1 (simplified: just execute, drop hex dump)
  executor_cmd.ps1           # = st3_cmdwrap.ps1 (identical)
  probe_context.ps1          # standardized payload for all tests

tests/
  mega_stress.ps1            # THE single consolidated test harness (~120 tests)
  results/                   # output from run

archive/
  stubs/                     # all 27 originals
  tests/                     # all 60 harnesses + 30 results
```

---

## Phase 2: Standardized Probe Payload

One payload, every test. Outputs structured key=value for easy parsing. Verifies SYSTEM context, SenseIR process chain, P/Invoke capability.

```powershell
# probe_context.ps1
param([string]$Tag = "UNTAGGED")
Write-Output "=== PROBE: $Tag ==="
Write-Output "USER=$(whoami)"
Write-Output "HOST=$env:COMPUTERNAME"
Write-Output "PID=$PID"
Write-Output "PPID=$((Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId)"
Write-Output "PARENT=$((Get-Process -Id (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId -ErrorAction SilentlyContinue).ProcessName)"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "PS_VER=$($PSVersionTable.PSVersion)"
# P/Invoke — proves native API access from SenseIR child
try {
    $sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
    $k = Add-Type -MemberDefinition $sig -Name "K_$($Tag -replace '[^a-zA-Z0-9]','_')" -Namespace "Probe" -PassThru
    Write-Output "PINVOKE_PID=$($k::GetCurrentProcessId())"
    Write-Output "PINVOKE=OK"
} catch { Write-Output "PINVOKE=FAIL:$_" }
# Process chain — verify SenseIR ancestry
try {
    $chain = @(); $cpid = $PID
    for ($i = 0; $i -lt 6; $i++) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$cpid"
        if (-not $proc) { break }
        $chain += "$($proc.Name)($cpid)"
        $cpid = $proc.ParentProcessId
        if ($cpid -le 0) { break }
    }
    Write-Output "CHAIN=$($chain -join ' <- ')"
} catch { Write-Output "CHAIN=ERROR:$_" }
Write-Output "=== DONE: $Tag ==="
```

---

## Phase 3: Mega Stress Test — All Categories

Auth: OAuth2 client credentials (same tenant/app as all iterations). Token refresh every 50min.
Targets: ws2 (Win10 19045), ws4 (Win11 22621), fs1 (Server 2022 20348)

---

### CAT-1: COMMAND TYPE FUZZING (26 tests, API-only)

Tests what `Commands[].type` values the API accepts. No execution needed — submit, capture HTTP status, cancel if accepted.

| # | Type String | Prior Result | Notes |
|---|-------------|-------------|-------|
| 1.01 | `RunScript` | ACCEPT | Baseline (documented) |
| 1.02 | `PutFile` | ACCEPT | Baseline (documented) |
| 1.03 | `GetFile` | ACCEPT | Baseline (documented) |
| 1.04 | `RunCommand` | **NEVER TESTED** | Most likely candidate for scriptless |
| 1.05 | `Run` | **NEVER TESTED** | Console `run` command |
| 1.06 | `Command` | **NEVER TESTED** | Generic |
| 1.07 | `Cmd` | **NEVER TESTED** | |
| 1.08 | `Shell` | **NEVER TESTED** | |
| 1.09 | `PowerShell` | **NEVER TESTED** | |
| 1.10 | `Execute` | REJECT (400) | iter10 A10 |
| 1.11 | `Remediate` | REJECT (400) | iter10 A18 (uppercase) |
| 1.12 | `Analyze` | REJECT (400) | iter10 A19 (uppercase) |
| 1.13 | `processes` | **NEVER TESTED** | Built-in console cmd |
| 1.14 | `connections` | **NEVER TESTED** | Built-in console cmd |
| 1.15 | `registry` | **NEVER TESTED** | Built-in console cmd |
| 1.16 | `scheduledtasks` | **NEVER TESTED** | Built-in console cmd |
| 1.17 | `services` | **NEVER TESTED** | Built-in console cmd |
| 1.18 | `drivers` | **NEVER TESTED** | Built-in console cmd |
| 1.19 | `persistence` | **NEVER TESTED** | Built-in console cmd |
| 1.20 | `findfile` | **NEVER TESTED** | Built-in console cmd |
| 1.21 | `fileinfo` | **NEVER TESTED** | Built-in console cmd |
| 1.22 | `remediate` | **NEVER TESTED** | Lowercase of A18 |
| 1.23 | `runscript` | **NEVER TESTED** | Lowercase |
| 1.24 | `RUNSCRIPT` | **NEVER TESTED** | Uppercase |
| 1.25 | `Invoke` | **NEVER TESTED** | |
| 1.26 | `Exec` | **NEVER TESTED** | |

For any ACCEPTED type: immediately test with params `{key:"Command",value:"whoami"}` and `{key:"ScriptName",value:"executor_b64.ps1"}` to see if it actually executes.

---

### CAT-2: SCRIPTNAME PARAMETER FUZZING (22 tests, API-only)

Tests what ScriptName values are accepted/rejected and how name resolution works.

| # | ScriptName Value | Prior Result | Notes |
|---|------------------|-------------|-------|
| 2.01 | `executor_b64.ps1` (exists in library) | ACCEPT | Baseline |
| 2.02 | `""` (empty string) | REJECT (400) | Confirmed A1 |
| 2.03 | `Write-Output hello` (inline code) | REJECT (400) | Confirmed A2 |
| 2.04 | `nonexistent_random.ps1` | REJECT (400) | Confirmed A6 |
| 2.05 | `..\..\Windows\System32\WindowsPowerShell\v1.0\profile.ps1` | REJECT (500) | Server crash |
| 2.06 | `C:\Windows\System32\cmd.exe` (absolute path) | REJECT (400) | Confirmed A4 |
| 2.07 | `executor_b64.ps1\0.txt` (null byte) | REJECT (500) | Server crash |
| 2.08 | `%65%78%65%63...` (URL-encoded name) | REJECT (400) | Confirmed A8 |
| 2.09 | `ｅｘｅｃｕｔｏｒ＿ｂ６４．ｐｓ１` (Unicode fullwidth) | **ACCEPT (200)** | A9 — ACTUALLY accepted. Did it execute? |
| 2.10 | `*.ps1` (wildcard) | **NEVER TESTED** | Glob expansion? |
| 2.11 | `executor_b64` (no extension) | **NEVER TESTED** | Auto-append .ps1? |
| 2.12 | `executor_b64.PS1` (uppercase ext) | **NEVER TESTED** | Case sensitivity |
| 2.13 | `Executor_B64.ps1` (mixed case name) | **NEVER TESTED** | Case sensitivity |
| 2.14 | `scripts\executor_b64.ps1` (subdirectory) | REJECT (400) | Confirmed A28 |
| 2.15 | `.\executor_b64.ps1` (relative dot) | **NEVER TESTED** | |
| 2.16 | `/executor_b64.ps1` (forward slash) | **NEVER TESTED** | |
| 2.17 | `executor_b64.ps1 ` (trailing space) | **NEVER TESTED** | |
| 2.18 | ` executor_b64.ps1` (leading space) | **NEVER TESTED** | |
| 2.19 | Very long name (255+ chars .ps1) | **NEVER TESTED** | AAAA script exists but limit unknown |
| 2.20 | `my script.ps1` (space in name) | **NEVER TESTED** | |
| 2.21 | `test!@#$.ps1` (special chars) | **NEVER TESTED** | Docs say alphanumeric + `-_. ` only |
| 2.22 | ScriptName pointing to Defender ATP path | **NEVER TESTED** | See CAT-5 results |

---

### CAT-3: DELIVERY MECHANISMS (24 tests, execution required)

Each test uses probe_context payload with unique `$Tag`. Tests every way to get code onto the endpoint.

**3A: Extension Bypass Matrix** (upload probe_context.ps1 content as each extension)

| # | Extension | Upload | RunScript | Prior Result | Notes |
|---|-----------|--------|-----------|-------------|-------|
| 3.01 | `.ps1` | OK | Execute | PROVEN | Baseline |
| 3.02 | `.py` | OK | Execute | PROVEN (P1_C) | Extension bypass |
| 3.03 | `.txt` | OK | Execute | PROVEN (P1_D) | Extension bypass |
| 3.04 | `.ps2` | ? | ? | **NEVER TESTED** | |
| 3.05 | `.psm1` | ? | ? | **NEVER TESTED** | Module extension |
| 3.06 | `.psd1` | ? | ? | **NEVER TESTED** | Data extension |
| 3.07 | `.ps1xml` | ? | ? | **NEVER TESTED** | Format extension |
| 3.08 | `.sh` | ? | ? | **NEVER TESTED** | Shell script |
| 3.09 | `.vbs` | ? | ? | **NEVER TESTED** | VBScript |
| 3.10 | `.js` | ? | ? | **NEVER TESTED** | JavaScript |
| 3.11 | `.dll` | ? | ? | **NEVER TESTED** | Binary |
| 3.12 | `.exe` | OK | REJECT (400) | Confirmed LIB10 | Staging only |
| 3.13 | `.bat` | OK | E_ABORT | Confirmed | SenseIR blocks |
| 3.14 | `.cmd` | OK | E_ABORT | Confirmed | SenseIR blocks |
| 3.15 | No extension (just `probe_context`) | ? | ? | **NEVER TESTED** | |
| 3.16 | `.ps1.txt` (double ext) | ? | ? | **NEVER TESTED** | |
| 3.17 | `.PS1` (uppercase) | ? | ? | **NEVER TESTED** | |

**3B: Delivery Chains**

| # | Method | Notes |
|---|--------|-------|
| 3.18 | B64 executor + encoded probe | Primary method (PROVEN) |
| 3.19 | Raw code in Args (executor_raw) | PROVEN |
| 3.20 | cmd.exe wrapper (executor_cmd) | PROVEN |
| 3.21 | PutFile + RunScript same call, same name | PROVEN (A13) |
| 3.22 | PutFile + RunScript same call, diff name | REJECT (A32) — re-verify |
| 3.23 | PutFile script + RunScript from library (not PutFile'd) | **NEVER TESTED** — does PutFile interfere? |
| 3.24 | Dual RunScript (2 in 1 call) | PROVEN (P1_F) |
| 3.25 | 5x RunScript (5 in 1 call) | PROVEN (P1_G, A31) |
| 3.26 | 10x RunScript | **NEVER TESTED** — push limit |
| 3.27 | 20x RunScript | **NEVER TESTED** — find max |
| 3.28 | 50x RunScript | **NEVER TESTED** — extreme |
| 3.29 | Reversed order: RunScript BEFORE PutFile | ACCEPT (A23) — does it actually execute? |
| 3.30 | GetFile BEFORE RunScript | ACCEPT (A23) — verify execution |
| 3.31 | Triple chain: PutFile → RunScript → GetFile | ACCEPT (A24) — verify full chain |

**3C: Undocumented Parameters**

| # | Test | Prior Result | Notes |
|---|------|-------------|-------|
| 3.32 | `ScriptContent` param (inline code, no library) | REJECT (A20) | Re-verify |
| 3.33 | `Timeout` param override | REJECT (A21) | Re-verify |
| 3.34 | `WorkingDirectory` param | REJECT (A22) | Re-verify |
| 3.35 | `Command` param (key) with RunScript type | **NEVER TESTED** | |
| 3.36 | `Code` param (key) | **NEVER TESTED** | |
| 3.37 | `Input` param (key) | **NEVER TESTED** | |
| 3.38 | `Script` param (key) | **NEVER TESTED** | |
| 3.39 | Duplicate ScriptName params | REJECT (A27) | |
| 3.40 | Extra unknown params alongside ScriptName | **NEVER TESTED** | Are they ignored or rejected? |
| 3.41 | Args with no ScriptName | REJECT (A11) | Re-verify |

**3D: Request Body Edge Cases**

| # | Test | Prior Result | Notes |
|---|------|-------------|-------|
| 3.42 | No Comment field | ACCEPT (A25) | Contradicts assumption it's required |
| 3.43 | Empty Commands array | REJECT (A26) | |
| 3.44 | Comment with code injection `$(whoami)` | ACCEPT (A12) | Not executed |
| 3.45 | `requestor` field override | REJECT (A33) | |
| 3.46 | `externalID` field | REJECT (A15) | |
| 3.47 | `title` field | REJECT (A16) | |
| 3.48 | `scope` field | REJECT (A17) | |

---

### CAT-4: RANDOM SCRIPT HIJACKING (10 tests, no upload by attacker)

| # | Test | Notes |
|---|------|-------|
| 4.01 | Enumerate library — list ALL scripts with `HasParameters`, `description`, `sha256` | Full audit |
| 4.02 | Execute random script WITHOUT Args | Verify it runs, capture output |
| 4.03 | Execute random script WITH Args (script ignores args) | Confirm Args discarded |
| 4.04 | Find script with `HasParameters=true`, execute WITH matching Args | **KEY**: Does Args get processed? |
| 4.05 | Find script with `HasParameters=true`, execute with CODE in Args | Does code execute? |
| 4.06 | Execute our executor_b64.ps1 pretending it was pre-existing | Simulates finding an executor in wild |
| 4.07 | Execute longest-name script | Edge case |
| 4.08 | Execute shortest-name script | Edge case |
| 4.09 | Execute .py script from library | Extension bypass via hijacking |
| 4.10 | Execute .txt script from library | Extension bypass via hijacking |

---

### CAT-5: ON-DISK DISCOVERY (10 tests, endpoint enumeration)

Uses B64 executor to enumerate Defender directories. Looking for: built-in command implementations, scripts, DLLs, working folders.

| # | Enumeration Target | Tag |
|---|-------------------|-----|
| 5.01 | `C:\Program Files\Windows Defender Advanced Threat Protection\` (recursive) | `DISK_ATP_PF` |
| 5.02 | `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\` (top-level) | `DISK_ATP_PD` |
| 5.03 | `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\` | `DISK_ATP_TEMP` |
| 5.04 | `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\` | `DISK_OUTPUTS` |
| 5.05 | `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\` | `DISK_DOWNLOADS` |
| 5.06 | SenseIR.exe location: `(Get-Process SenseIR).Path` then list that directory | `DISK_SENSEIR_DIR` |
| 5.07 | MsSense.exe location: `(Get-Process MsSense).Path` then list that directory | `DISK_MSSENSE_DIR` |
| 5.08 | `C:\Program Files\Windows Defender\` (recursive) | `DISK_WD` |
| 5.09 | Search for ALL .ps1 files under ATP + Defender directories | `DISK_PS1_FIND` |
| 5.10 | Check LR working folder: `$pwd` inside RunScript, `[IO.Directory]::GetCurrentDirectory()` | `DISK_CWD` |

**Follow-up**: If ANY .ps1 scripts found on disk → attempt `RunScript(ScriptName=<found_filename>)` to see if API resolves to on-disk files, not just library.

---

### CAT-6: DIRECT EXECUTION METHODS (13 tests, SenseIR-child only)

Every method that stays in the SenseIR process tree. Each wraps the probe payload via B64 executor.

| # | Method | Code Pattern | Chain Stays? |
|---|--------|-------------|-------------|
| 6.01 | Direct inline | `whoami; $env:COMPUTERNAME` | YES — same PS process |
| 6.02 | ScriptBlock::Create + invoke | `$sb=[ScriptBlock]::Create($code); & $sb` | YES |
| 6.03 | Invoke-Expression | `IEX $code` | YES |
| 6.04 | Dot-source inline SB | `. ([ScriptBlock]::Create($code))` | YES |
| 6.05 | File write + dot-source | `Set-Content $f $code; . $f` | YES |
| 6.06 | Add-Type C# in-memory | `Add-Type -TypeDefinition "class..." -Language CSharp` | YES |
| 6.07 | P/Invoke kernel32 | `[DllImport("kernel32.dll")]` | YES |
| 6.08 | P/Invoke ntdll | `[DllImport("ntdll.dll")]` | YES |
| 6.09 | .NET Assembly.Load (in-memory) | `[Reflection.Assembly]::Load($bytes)` | YES |
| 6.10 | cmd.exe /c | `& cmd.exe /c "whoami"` | YES (grandchild) |
| 6.11 | powershell.exe nested | `& powershell.exe -NoP -C "whoami"` | YES (grandchild) |
| 6.12 | -EncodedCommand (double encode) | `powershell.exe -EncodedCommand $b64` | YES (grandchild) |
| 6.13 | .NET Process::Start | `[Diagnostics.Process]::Start(...)` | VERIFY — capture CHAIN |

**Each test outputs CHAIN= field** → we verify SenseIR appears in ancestry for every method.

**Excluded** (break SenseIR tree → separate process tree):
- WMI Win32_Process.Create → runs under WmiPrvSE.exe
- Scheduled Task → runs under svchost.exe (Task Scheduler)
- Service creation → runs under services.exe
- WScript.Shell COM → runs under wscript.exe/cscript.exe

---

### CAT-7: ARGS STRESS (20 tests)

Via executor_raw.ps1. Tests what content survives the Args parameter intact.

**7A: Character & Syntax Survival**

| # | Content | Testing |
|---|---------|---------|
| 7.01 | `whoami` | Baseline |
| 7.02 | `$a=1; $b=2; Write-Output ($a+$b)` | Semicolons |
| 7.03 | `Get-Process \| Select -First 3` | Pipe |
| 7.04 | `@{key='val'}.key` | Hashtable |
| 7.05 | `` Write-Output "L1`nL2`tTAB" `` | Backtick escapes |
| 7.06 | `$PID; $?; $LASTEXITCODE; $PSVersionTable` | Special vars |
| 7.07 | `& { Write-Output "block" }` | Ampersand (KNOWN BLOCKED) |
| 7.08 | `1..5 \| ForEach-Object { $_ }` | ForEach (KNOWN BLOCKED) |
| 7.09 | `1..5 \| % { $_ }` | ForEach alias (works) |
| 7.10 | `'single' + "double" + "'nested'"` | Quotes |
| 7.11 | `[char]0x41` + `[byte[]]@(0x48,0x65)` | Type casting |
| 7.12 | `try { throw "err" } catch { $_ }` | Error handling |
| 7.13 | `$x = { param($n) $n * 2 }; & $x 5` | Lambda / scriptblock param |

**7B: Size Limits**

| # | Size | Prior Result |
|---|------|-------------|
| 7.14 | 1KB | OK |
| 7.15 | 10KB | OK (A30) |
| 7.16 | 20KB | OK |
| 7.17 | 30KB | OK (documented limit) |
| 7.18 | 35KB | TIMEOUT (unreliable) |
| 7.19 | 40KB | REJECT |
| 7.20 | 50KB | REJECT |

---

### CAT-8: CROSS-MACHINE (3 tests)

B64 executor + full probe on each target. Compare CHAIN, LANG, LOCKDOWN, PINVOKE across OS versions.

| # | Machine | OS |
|---|---------|---|
| 8.01 | ws2 | Win10 19045 |
| 8.02 | ws4 | Win11 22621 |
| 8.03 | fs1 | Server 2022 20348 |

---

### CAT-9: LIBRARY API EDGE CASES (12 tests)

| # | Test | Prior Result | Notes |
|---|------|-------------|-------|
| 9.01 | Upload with `HasParameters=true` | OK | Baseline |
| 9.02 | Upload with `HasParameters=false` | OK | Baseline |
| 9.03 | Upload with Description containing PS code | ACCEPTED (LIB5) | Not executed — data channel |
| 9.04 | Upload with `ParametersDescription` field | RATE LIMITED (LIB6) | Re-test properly |
| 9.05 | Upload with `OverrideIfExists=true` (overwrite) | OK | Zero AH trace |
| 9.06 | Delete library file | OK (HTTP 204) | Zero AH trace |
| 9.07 | Upload empty file (0 bytes) | **NEVER TESTED** | |
| 9.08 | Upload file with only whitespace | **NEVER TESTED** | |
| 9.09 | Upload file > 250MB (library limit per docs) | **NEVER TESTED** | |
| 9.10 | Upload with same name different content (no OverrideIfExists) | **NEVER TESTED** | |
| 9.11 | Upload with very long Description (10KB+) | **NEVER TESTED** | C2 channel capacity? |
| 9.12 | List library with OData $filter, $select, $top | **NEVER TESTED** | |

---

## Phase 4: Test Runner Logic

### Execution Order
1. **Auth** — OAuth2 token + refresh function
2. **Upload** — All stubs + probe variants (with rate limit delays between uploads)
3. **CAT-1** — Command type fuzz (fast, API-only, ~26 calls)
4. **CAT-2** — ScriptName fuzz (fast, API-only, ~22 calls)
5. **CAT-9** — Library API edge cases (~12 calls)
6. **CAT-3** — Delivery mechanisms (sequential, 15s between, ~48 calls)
7. **CAT-4** — Random script hijacking (~10 calls)
8. **CAT-5** — On-disk discovery (~10 calls)
9. **CAT-6** — Direct execution methods (~13 calls)
10. **CAT-7** — Args stress (~20 calls)
11. **CAT-8** — Cross-machine (~3 calls)

**Total: ~164 tests** in one harness.

### Output Format
JSON results file: `tests/results/mega_stress_results.json`
```json
{
  "meta": { "timestamp": "...", "tenant": "...", "target": "ws2" },
  "results": {
    "1.01_RunScript": { "status": "ACCEPT", "http": 200, "output": "...", "time": "..." },
    ...
  },
  "summary": { "total": 164, "accept": 0, "reject": 0, "pass": 0, "fail": 0, "timeout": 0 }
}
```

### Rate Limiting
- API-only tests (CAT-1, CAT-2, CAT-9): 3s between calls
- Execution tests (CAT-3 through CAT-8): 15s between calls (10 LR/min limit)
- Library uploads: 10s between (50 uploads/hr limit)

---

## Phase 5: Verification

After running mega_stress.ps1:
1. Parse results JSON — count pass/fail/timeout per category
2. Verify CHAIN= field shows SenseIR in ancestry for ALL CAT-6 tests
3. Compare P/Invoke PID vs PS $PID (should match for direct methods)
4. Cross-machine consistency (CAT-8) — same LANG, LOCKDOWN, PINVOKE across OS
5. Document NEW findings — especially:
   - Any CAT-1 types that get ACCEPTED beyond RunScript/PutFile/GetFile
   - Any CAT-2 name resolution quirks (case, Unicode, wildcards)
   - Any CAT-3 extensions that execute beyond .ps1/.py/.txt
   - Any CAT-4 scripts where Args actually get processed
   - Any CAT-5 on-disk scripts that RunScript can reference
6. Update TECHNIQUES.md with corrections and new findings

---

## Files to Create/Modify

| File | Action |
|------|--------|
| `archive/` | NEW dir — `git mv stubs/ archive/stubs/` and `git mv tests/ archive/tests/` |
| `stubs/executor_b64.ps1` | NEW — 5 lines, = st3_b64exec.ps1 |
| `stubs/executor_raw.ps1` | NEW — simplified (ScriptBlock::Create only, no hex dump) |
| `stubs/executor_cmd.ps1` | NEW — = st3_cmdwrap.ps1 |
| `stubs/probe_context.ps1` | NEW — standardized payload |
| `tests/mega_stress.ps1` | NEW — ~164 tests, single consolidated harness |
| `tests/results/` | NEW empty dir |
