# MDE Live Response Security Research — Archived

**Researcher**: Alex Kefallonitis — authorized research, isolated lab tenant.
**Disclosure target**: Microsoft Security Response Center (MSRC) — https://msrc.microsoft.com/
**Status**: Findings F45–F79 documented, MSRC submission in progress.

---

## Findings Summary

| ID | Finding | CVSS | Status |
|----|---------|------|--------|
| F45 | Args Semicolon Injection → SYSTEM (zero upload) | 9.1 CRITICAL | Evidence: msrc_verify_v2 |
| F46 | PSModulePath Auto-Load Persistence | 9.1 CRITICAL | Evidence: expansion_bypass J01 |
| F47 | DC Script Overwrite — Authenticode Unenforced | 8.8 HIGH | Evidence: expansion_bypass C02 |
| F48 | CimCmdlets Module Shadow | 8.8 HIGH | Evidence: expansion_bypass B04 |
| F49 | Types.ps1xml Code Execution | 7.5 MEDIUM | Evidence: expansion_bypass V6 |
| F50 | CLM + Signing Flags Unimplemented | 4.7 MEDIUM | Evidence: msrc_verify_v2 P2_01 |
| F51 | HTTP 500 DoS — ScriptName Traversal + Null Byte | 4.9 MEDIUM | Evidence: ultimate_stress 2.12/2.13 |
| F52 | 15/15 "Forbidden" Args Chars Pass Through | 2.7 LOW | Evidence: mega_stress_v4 |
| F53 | ExecutionPolicy=Bypass Hardcoded | 8.8 HIGH | Evidence: expansion_bypass G01/H09 |
| F54 | Extension Bypass (.py/.txt Execute as PS) | 8.8 MEDIUM | Evidence: mega_stress_v4 |
| F55 | Zero AMSI in RunPsScript.dll | 8.8 HIGH | Evidence: expansion_bypass A02 |
| F56 | FullLanguage Hardcoded in Wrapper | 7.2 MEDIUM | Evidence: expansion_bypass H09 |
| F57 | DataCollection Package Zero Integrity | 8.8 HIGH | Evidence: expansion_bypass C01 |
| F58 | All PSModulePath Dirs Writable as SYSTEM | 8.8 HIGH | Evidence: expansion_bypass B01 |
| F59 | 16 DLL Hijack Candidates in ATP Directory | 8.8 HIGH | Evidence: expansion_bypass H08 |
| F60 | Transcript Forgery — Evidence Tampering | 7.2 MEDIUM | Evidence: expansion_bypass E03 |

---

## Files

| File | Description |
|------|-------------|
| `DIRECT_EXEC_REPORT.md` | Primary MSRC submission document |
| `SUMMARY_MATRIX.md` | Finding matrix with MITRE ATT&CK mapping |
| `harness/ultimate_stress.ps1` | Test harness (archived, not for execution) |
| `results/*.json` | Raw evidence corpus — 27 test run JSONs |

---

## Key Technical Facts

- **Root cause (F45)**: `RunPsScript.dll` → `CreateProcessA` + native string concat + no PS metachar escaping
- **DLL**: v10.8821.27906.1000, SHA256=339535CC...
- **Wrapper hardcodes**: `-ExecutionPolicy Bypass`, `FullLanguage` — cannot be overridden
- **Zero AMSI**: `AmsiScanBuffer` absent from DLL import table
- **Primary vehicle**: `executor_b64.ps1` — B64 decode → ScriptBlock → invoke as SYSTEM

See `DIRECT_EXEC_REPORT.md` for full evidence with test IDs.
