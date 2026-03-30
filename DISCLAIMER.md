# Authorized Research Disclaimer

---

> **This repository documents authorized security research conducted in a controlled lab environment.**
> All findings have been responsibly disclosed to Microsoft through the Microsoft Security Response Center (MSRC)
> in accordance with Coordinated Vulnerability Disclosure (CVD) policy.

---

## Researcher

**Alex Kefallonitis** -- Purple Teaming Specialist, FalconForce
- LinkedIn: https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/
- Disclosure target: Microsoft Security Response Center -- https://msrc.microsoft.com/
- Prior MSRC case: MSRC 103330 (transcript persistence research, March 2025)

---

## What This Repository Contains

### LaraC2 Shell (Production Tool)

An interactive, cross-platform shell for Microsoft Defender for Endpoint (MDE) Live Response, supporting:

- **Two API modes**: Internal portal API (near-realtime) and Official public API (stateless batching)
- **Seven authentication methods**: Client credentials, device code, credentials+TOTP, software passkey, ESTS cookie, Temporary Access Pass, direct sccauth
- **23 native LR commands** plus arbitrary command execution via B64 executor stubs
- **Transparent rate limiting**, session management, and error handling
- Internal authentication flows based on [XDRInternals](https://github.com/MSCloudInternals/XDRInternals) by Fabian Bader & Nathan McNulty

### Archived Security Research (research/ directory)

Archived findings (F45-F79) related to MDE Live Response sandbox analysis, preserved for MSRC reference only. These include:

- Direct command execution via API parameter injection
- PowerShell sandbox bypass analysis (AMSI, CLM, Authenticode, ExecutionPolicy)
- API input validation gaps
- DLL reverse engineering internals (RunPsScript.dll, SenseIR.exe)
- Detection gap analysis (Advanced Hunting visibility)

**Out of scope**: LSASS credential access, SAM/SYSTEM/SECURITY hive extraction, Kerberos ticket abuse, WMI/scheduled-task persistence, lateral movement, and C2 infrastructure.

---

## Authorized Use Only

This tool and its associated test harnesses, executor stubs, and research scripts are intended **exclusively** for:

1. Authorized security research in isolated lab environments with dedicated tenants
2. Penetration testing engagements with **explicit written authorization**
3. Vulnerability research for responsible disclosure to affected vendors
4. Defensive security assessment of MDE Live Response capabilities

Users **must**:

- Have explicit written authorization before using any component of this repository against any system, tenant, or endpoint
- Operate only within a dedicated research tenant -- never against production infrastructure
- Comply with all applicable laws and regulations (CFAA, Computer Misuse Act, etc.)
- Follow responsible disclosure practices and report findings to the affected vendor before any public release

---

## Responsible Disclosure Status

| Finding Set | Disclosure Target | Status |
|-------------|------------------|--------|
| F45-F79: Sandbox bypass + API surface (30+ findings) | Microsoft MSRC | Submitted -- in review |
| MSRC 103330: Transcript persistence | Microsoft MSRC | Closed -- "Won't Fix" (March 2025) |

All findings in `research/` have been or are being reported to Microsoft MSRC prior to any public disclosure.

---

## Export Control

This software may be subject to export control laws. Users are responsible for ensuring compliance with all applicable requirements, including U.S. Export Administration Regulations (EAR), International Traffic in Arms Regulations (ITAR) where applicable, and EU dual-use goods regulations.

---

## No Warranty

This software is provided "as is" without warranty of any kind. The author is not responsible for any misuse, unauthorized use, or damage arising from use of this tool outside its authorized research context.

---

## Legal Notice

Unauthorized access to computer systems is illegal under the Computer Fraud and Abuse Act (18 U.S.C. 1030), the UK Computer Misuse Act 1990, and equivalent legislation worldwide. The author does not condone or encourage any illegal activity. By using this tool you confirm that you have explicit written authorization for all systems and tenants targeted, and you accept sole responsibility for your actions.

---

*Last updated: 2026-03-30*
*Researcher: Alex Kefallonitis -- https://www.linkedin.com/in/alex-kefallonitis-3a8739a7/*
