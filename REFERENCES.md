# LaraC2 Shell — References & Detection Opportunities

## Credits & Inspiration

| Project | Authors | What We Use |
|---------|---------|-------------|
| [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) | Fabian Bader, Nathan McNulty | Internal portal auth chain (ESTS cookie exchange, credential+TOTP, passkey FIDO2/WebAuthn signing, TAP, session management, XSRF rotation). Our Auth-Internal.ps1 and Auth-Crypto.ps1 are ported from XDRInternals patterns. |
| [Jon Glass Blog](https://jon.glass/blog/Running-Arbitrary-Commands/) | Jon Glass | Foundational research on executing arbitrary commands via MDE Live Response, B64 encoding approach for command delivery. |
| [Jeffrey Appel Blog](https://jeffreyappel.nl/how-to-troubleshoot-live-response-in-defender-for-endpoint/) | Jeffrey Appel | Live Response architecture details, WpnService connectivity requirements, session troubleshooting, event log diagnostics (SenseIR Operational log). |
| [FalconForce MDE Internals](https://medium.com/falconforce/microsoft-defender-for-endpoint-internals-0x05-telemetry-for-sensitive-actions-1b90439f5c25) | Olaf Hartong (FalconForce) | MDE telemetry internals for sensitive actions, detection engineering methodology, gap analysis approach. |
| [DefenderHarvester](https://github.com/olafhartong/DefenderHarvester) | Olaf Hartong | Concepts for harvesting MDE telemetry via internal APIs. Tool itself is deprecated (Microsoft added API proxy protection), but the detection engineering concepts and telemetry mapping remain valuable. |

## Microsoft Official Documentation

- [Run Live Response API](https://learn.microsoft.com/en-us/defender-endpoint/api/run-live-response) — POST /machines/{id}/runliveresponse, batch commands, polling, output download
- [Library Methods API](https://learn.microsoft.com/en-us/defender-endpoint/live-response-library-methods) — Upload, list, delete library files
- [Live Response Overview](https://learn.microsoft.com/en-us/defender-endpoint/live-response) — Supported commands, permissions, prerequisites
- [Advanced Hunting Schema](https://learn.microsoft.com/en-us/defender-endpoint/advanced-hunting-schema-reference) — DeviceProcessEvents, DeviceFileEvents, DeviceRegistryEvents

## Live Response Technical Internals

Key technical details from the referenced research:

**Execution Pipeline** (Jon Glass, Jeffrey Appel):
- LR does NOT execute commands directly — it spawns `powershell.exe` via `SenseIR.exe`
- Process chain: `services.exe → MsSense.exe → SenseIR.exe → powershell.exe`
- PowerShell invoked with: `-ExecutionPolicy Bypass -NoProfile -NonInteractive`
- Scripts staged to: `C:\ProgramData\Microsoft\...\Downloads\PSScript_{GUID}.ps1`
- Transcripts written to: `C:\ProgramData\Microsoft\...\Temp\PSScriptOutputs\PSScript_Transcript_{GUID}.txt`
- Each script receives SHA256 hash validation before execution
- Jon Glass's original approach: `cmd.exe /c $args` to bypass LR command restrictions
- LaraC2 approach: B64-encoded PowerShell/bash via executor stub (more flexible, cross-platform)

**Session Architecture** (Jeffrey Appel):
- WpnService (Windows Push Notifications) required for cloud connectivity
- Required URLs: `*.wns.windows.com`, `login.microsoftonline.com`, `login.live.com`
- SenseIR Operational event log: `Application and Services Logs → SenseIR → Operational`
- API download links expire within 30 minutes
- Offline machines queue requests up to 3 days
- Library script sync: up to 10 minutes for propagation to endpoints

**Telemetry Gap** (Olaf Hartong / FalconForce):
- LR session telemetry is NOT available via public APIs or standard Advanced Hunting
- DefenderHarvester extracted this via internal service APIs (now blocked by MS API proxy)
- XDRInternals provides the portal auth chain to access the same internal endpoints
- `Get-XdrEndpointConfigurationAuthenticatedTelemetry` — authenticated telemetry configuration access
- The portal sees everything — the public API sees almost nothing about LR sessions

---

## Detection Opportunities

Live Response sessions generate telemetry that can be used for detection engineering and audit purposes.

### What MDE Records

| Telemetry Source | What's Logged | Queryable Via |
|-----------------|---------------|---------------|
| **DeviceProcessEvents** | PowerShell/bash process creation by SenseIR.exe | Advanced Hunting |
| **DeviceFileEvents** | Script downloads to library cache, transcript files | Advanced Hunting |
| **DeviceRegistryEvents** | Registry reads during LR commands | Advanced Hunting |
| **Machine Actions API** | Action type, status, requestor, timestamps | Official API |
| **Action Center** | Portal-visible history of all LR sessions | Portal UI |
| **Unified Audit Log** | M365D audit events (limited availability) | Compliance Center |

### Generic Detection Patterns (Observable End Results)

While LR sessions themselves are NOT logged in AH, the **commands executed by LR** DO leave traces in standard telemetry tables. These are generic detections based on observable artifacts:

**Process Tree (DeviceProcessEvents):**
```kusto
// Any process spawned by SenseIR.exe = Live Response command execution
DeviceProcessEvents
| where InitiatingProcessParentFileName == "SenseIR.exe"
| project Timestamp, DeviceName, FileName, ProcessCommandLine, AccountName
| order by Timestamp desc
```

**B64 Executor Pattern (DeviceProcessEvents):**
```kusto
// B64 executor: powershell.exe spawned by SenseIR with Bypass + NoProfile
DeviceProcessEvents
| where InitiatingProcessFileName == "SenseIR.exe"
| where FileName == "powershell.exe"
| where ProcessCommandLine has_all ("-ExecutionPolicy", "Bypass", "-NoProfile", "-NonInteractive")
| project Timestamp, DeviceName, ProcessCommandLine
```

**Library Script Drops (DeviceFileEvents):**
```kusto
// Scripts downloaded to LR library cache
DeviceFileEvents
| where FolderPath has "Windows Defender Advanced Threat Protection"
| where FileName endswith ".ps1" or FileName endswith ".sh"
| project Timestamp, DeviceName, FileName, FolderPath, SHA256, ActionType
```

**Transcript Files (DeviceFileEvents):**
```kusto
// LR transcript creation — every command generates one
DeviceFileEvents
| where FolderPath has "PSScriptOutputs"
| where FileName startswith "PSScript_Transcript_"
| project Timestamp, DeviceName, FileName, FolderPath
```

**Important caveat:** These detections show the **results** of LR commands (process creation, file writes, transcript creation). They do NOT show the LR session itself, who initiated it, or the original command sent via the API. For that, you need internal telemetry export (see below).

### Telemetry Export (Modern Approach)

The legacy approach (DefenderHarvester via internal service APIs) is deprecated — Microsoft added API proxy protection that blocks direct access.

**The core problem:** Live Response internal commands and session telemetry are **NOT accessible via normal Advanced Hunting queries** (DeviceProcessEvents, etc.). Only the end results (if any) of LR commands appear in standard AH tables — the LR session activity itself is opaque.

**Legacy approach (DefenderHarvester):** Used internal service APIs behind the portal to export LR telemetry directly. This is now **broken** — Microsoft added API proxy protection that blocks direct internal API access.

**Current approach (XDRInternals):** Use the portal authentication chain (ESTS → sccauth → internal API) to access internal telemetry endpoints that are not exposed via the public API. XDRInternals provides the authentication layer; the telemetry export uses the same internal APIs the portal uses.

**What you can export via XDRInternals internal APIs:**
- LR session creation/destruction events
- Command execution history per session
- Library file upload/modification events
- Machine action audit trail (more complete than public API)
- Sensitive action telemetry not available in AH

**Forward to SIEM/SOAR** (Sentinel, Splunk, Elastic) for correlation and alerting.

### Telemetry Gaps

As documented by FalconForce: MDE does NOT provide comprehensive, readily accessible telemetry for Live Response activities:
- **LR sessions are not logged** in standard Advanced Hunting tables
- Portal-initiated LR actions may not appear in Machine Actions API
- No single public API provides complete LR session audit trail
- Only end results (process creation, file writes) appear in DeviceProcessEvents/DeviceFileEvents — the LR orchestration is invisible
- Detection rules for LR abuse are not built-in — require internal API telemetry export + custom detection engineering
