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

### Detection Engineering Patterns

**Process Tree Monitoring:**
- LR commands spawn as: `services.exe → MsSense.exe → SenseIR.exe → powershell.exe`
- B64 executor creates: `SenseIR.exe → powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive`
- Detect anomalous child processes under SenseIR.exe

**Advanced Hunting Queries:**
```kusto
// Live Response process executions
DeviceProcessEvents
| where InitiatingProcessParentFileName == "SenseIR.exe"
| project Timestamp, DeviceName, FileName, ProcessCommandLine, AccountName
| order by Timestamp desc

// Library script uploads
DeviceFileEvents
| where FolderPath has "Windows Defender Advanced Threat Protection"
| where FileName endswith ".ps1" or FileName endswith ".sh"
| project Timestamp, DeviceName, FileName, FolderPath, SHA256
```

**Transcript Analysis:**
- LR transcripts stored in: `C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\`
- Each command generates a transcript file with full command + output
- Monitor for transcript creation/modification events

### Telemetry Export (Modern Approach)

The legacy approach (DefenderHarvester via internal service APIs) is deprecated — Microsoft added API proxy protection that blocks direct access.

**Current recommended approach:**
- Use **XDRInternals** portal authentication to access internal telemetry endpoints
- Export via the supported **Advanced Hunting API** for DeviceProcess/File/Registry events
- Use **Machine Actions API** for LR action audit trail
- Forward to SIEM/SOAR (Sentinel, Splunk, Elastic) for correlation and alerting

### Telemetry Gaps

As documented by FalconForce: MDE doesn't provide comprehensive, readily accessible telemetry for all Live Response activities. Key gaps:
- Portal-initiated LR actions may not appear in Machine Actions API
- No single API provides complete LR session audit trail
- File events for LR downloads may be inconsistently logged
- Detection rules for LR abuse are not built-in — must be custom-built via Advanced Hunting
