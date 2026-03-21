# External Research References

Sources that informed this research, organized by topic.

---

## Live Response Architecture & Internals

### Jeffrey Appel — How to Troubleshoot Live Response in Defender for Endpoint
- **URL**: https://jeffreyappel.nl/how-to-troubleshoot-live-response-in-defender-for-endpoint/
- **Key Findings Used**:
  - Script storage path: `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\PSScript_{GUID}.ps1`
  - Transcript output: `PSScript_Transcript_{GUID}.txt` in `Temp\PSScriptOutputs\`
  - SHA256 hash validation before execution (exit code 323 on mismatch)
  - Process chain: MsSense.exe → SenseIR.exe → powershell.exe
  - Rate limits: 10 calls/min, 30-min inactivity timeout
- **Applied in**: `st3_transcript.ps1` (side-channel probe), `st3_bare.ps1` (process chain verification), all transcript read tests

### Jon Glass — Live Response Kernel Access
- **URL**: https://jon.glass/blog/Live-Response-Kernel-Access/
- **Key Findings Used**:
  - `fsutil file queryextents` provides kernel-level file metadata from LR context
  - Access to NTFS metafiles ($MFT, $LogFile) from RunScript
  - Raw disk handle via `CreateFile("\\.\PhysicalDrive0")` — SYSTEM context grants access
- **Applied in**: `stress_test_execution_methods.ps1` METHOD 8 (Kernel Access), `st3_deep.ps1`

### Jon Glass — Running Arbitrary Commands
- **URL**: https://jon.glass/blog/Running-Arbitrary-Commands/
- **Key Findings Used**:
  - cmd.exe wrapper pattern: upload a stub that passes Args to `cmd.exe /c`
  - Breaks out of LR's "script-only" execution model
  - Enables non-PowerShell command execution from RunScript
- **Applied in**: `st3_cmdwrap.ps1` (cmd.exe wrapper stub), METHOD 6 in all test suites

---

## C2 via Live Response

### Jay Kerai — Obtaining C2 via Defender for Endpoint Live Response
- **URL**: https://www.linkedin.com/pulse/obtaining-c2-defender-endpoint-live-response-jay-kerai/
- **Key Findings Used**:
  - LR as a viable C2 channel — foundational concept for LaraC2
  - Defender exclusions are enumerable from the LR execution context
  - Library API can be used as a data channel (not just script storage)
- **Applied in**: Overall architecture design, `iter2_multiqueue.ps1` (exclusion enumeration), Library Description field as C2 metadata channel

---

## MDE Internals & Protocol Research

### InfoGuard — Attacking EDR Part 5: Vulnerabilities in MDE Communication (Oct 2025)
- **URL**: https://labs.infoguard.ch/posts/attacking_edr_part5_vulnerabilities_in_defender_for_endpoint_communication/
- **Key Findings Used**:
  - CnC endpoint (`/commands/cnc`) ignores Authorization + Msadeviceticket headers
  - 60:1 race advantage for command injection
  - Configuration dumps via CnC channel
  - **Status as of Mar 2026: UNPATCHED**
- **Applied in**: `clever-humming-sphinx.md` (Bond protocol RE, 70/70 CnC tests), `peaceful-knitting-meteor.md` (replicated + extended)

### FalconForce / Olaf Hartong — MDE Internals
- **URL**: FalconForce blog series, DefenderHarvester (GitHub, killed by Microsoft)
- **Key Findings Used**:
  - SenseIR protocol analysis
  - Bond Compact Binary serialization format (CB1/CB2)
  - Certificate pinning bypass techniques
  - DPAPI key dump triggers
  - CVE-2022-23278 (PROCEXP152-based PPL elevation)
- **Applied in**: `eventual-whistling-muffin.md` (Bond protocol analysis), `clever-humming-sphinx.md` (Bond codec implementation)

### 0xdbgman — Security Controls: The Art of Breaking Through
- **URL**: https://0xdbgman.github.io/posts/sec-controls-the-art-of-breaking-through/
- **Key Findings Used**:
  - 10-phase security control bypass methodology
  - PPL (Protected Process Light) architecture and limitations
  - EDR bypass taxonomy
- **Applied in**: Overall methodology for structuring the 18-iteration test campaign

---

## MSRC Submissions

### MSRC Case 103330 — LR Transcript Bypass
- **Finding**: LR transcript files persist across sessions and are readable by subsequent operators
- **Response**: "Won't fix, intended behavior"
- **Impact**: Cross-session data leakage, transcript files persist 2+ years
- **Documented in**: `magical-growing-turtle.md`, `st3_transcript.ps1`

---

## API Documentation (Official)

### Microsoft MDE API — Run Live Response
- **Endpoint**: `POST /api/machines/{id}/runliveresponse`
- **Docs**: https://learn.microsoft.com/en-us/microsoft-365/security/defender-endpoint/run-live-response
- **Key Parameters**:
  - `Commands[].type`: `RunScript`, `PutFile`, `GetFile`
  - `Commands[].params[].key`: `ScriptName`, `Args`
  - `Comment`: Required per docs (actually optional per our testing)
- **Discrepancies Found**:
  - Docs list `;|&!$` as forbidden in Args — only `&` is actually blocked (13/15 pass)
  - Docs don't mention `.py`/`.txt` execution as PowerShell
  - Docs don't mention multi-command batching (5x RunScript in one call)
  - Docs don't mention Args size limit (~30KB practical max)

### Microsoft MDE API — Library Files
- **Endpoint**: `POST /api/libraryfiles` (upload), `DELETE /api/libraryfiles/{name}` (delete)
- **Key Parameters**:
  - `HasParameters`: true/false (controls Args availability)
  - `OverrideIfExists`: true/false (enables silent overwrite)
- **Discrepancies Found**:
  - No file extension validation (`.py`, `.txt`, `.exe` all upload)
  - Overwrite leaves zero AH trace
  - Deletion leaves zero AH trace

---

## Research Plans (Internal)

| Plan | Topic | Key Delivery Research |
|------|-------|----------------------|
| `cozy-launching-dragonfly.md` | FalconForce POC presentation | Direct command execution without re-uploading, transcript wrapper, Jon Glass techniques |
| `peaceful-knitting-meteor.md` | v10 Production OST Framework | 70/70 MsSense CnC stress tests, Bond TLV protocol, "We ARE SenseIR" execution proofs |
| `eventual-whistling-muffin.md` | LaraBond RE Framework | Hash bypass via lara_loader.sh, PutFile+RunScript delivery comparison, Bond protocol |
| `clever-humming-sphinx.md` | MsSense CnC RE | Bond CB1/CB2 codec, CnC interception, auth bypass, 70/70 confirmed tests |
| `magical-growing-turtle.md` | LR Transcript Bypass | MSRC 103330, NtClose hook timing, code execution in SenseIR context, 3 E2E scenarios |
| `gleaming-jumping-wilkes.md` | Production Readiness | HTTP 400 machine busy blocker, payload builder patterns, cross-OS (Linux lara_loader.sh) |
| `wise-swinging-mccarthy.md` | Extended research | Additional delivery chain testing |
