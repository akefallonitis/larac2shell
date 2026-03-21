# LaraC2-InteractiveShell — Project Instructions

## Project Focus
MDE Live Response direct command execution, delivery methods, API bypasses, and interactive shell research. **NOT** post-exploitation, persistence, or OST tooling.

## What This Repo Contains
- **130 files** consolidated from LaraC2-Beta `.claude/plans/`, `.claude/plans/scripts/`, and research sessions
- **18+ iterations** of stress testing (iter1-18) covering direct command execution via LR API
- **3 pre-uploaded executor stubs** enabling interactive shell without re-uploading scripts
- **66 confirmed techniques**, **15 execution methods**, **44 bounty findings**

## Key Files
| File | Purpose |
|------|---------|
| `README.md` | Full project overview + interactive shell architecture |
| `TECHNIQUES.md` | 12 delivery methods, 15 exec methods, API bypass matrix |
| `REFERENCES.md` | External research sources (jeffreyappel, jon.glass, jay kerai) |
| `docs/SUMMARY_MATRIX.md` | Master results: 66 techniques, MITRE mapping, 44 findings |
| `docs/BOUNTY_REPORT.md` | Formatted bounty submission |
| `stubs/st3_b64exec.ps1` | THE key executor (5 lines, upload once, execute anything) |
| `stubs/st3_argsforbidden.ps1` | Raw code executor + forbidden char tester |
| `stubs/st3_cmdwrap.ps1` | cmd.exe /c wrapper (Jon Glass style) |
| `tests/harnesses/iter15e_exec_bypasses.ps1` | Definitive test: 58 tests, all methods |
| `tests/results/iter15e_results.txt` | Final results: 49/58 pass (84%) |

## Proven State
- **15/15 execution methods** confirmed on ws2 (Win10) and fs1 (Server 2022)
- **13/15 forbidden characters** pass through Args (API docs incorrect)
- **.py and .txt** extensions execute as PowerShell (extension bypass)
- **Path traversal and null byte** cause HTTP 500 (server crash)
- **Library overwrite/delete** leaves zero Advanced Hunting trace
- **Random tenant script hijacking** works (execute any library .ps1)
- **Args size**: 30KB reliable, 35KB timeout, 40KB+ rejected
- **Multi-command**: Up to 5 RunScript in single API call

## Source Repos
- **LaraC2-Beta**: `C:\Users\akefa\Repos\LaraC2-Beta` (production C2 framework)
- **LaraC2Framework**: `C:\Users\akefa\Repos\LaraC2Framework` (original framework)
- **Original files**: `.claude/plans/` and `.claude/plans/scripts/`

## External Research References
- https://jeffreyappel.nl/how-to-troubleshoot-live-response-in-defender-for-endpoint/
- https://www.linkedin.com/pulse/obtaining-c2-defender-endpoint-live-response-jay-kerai/
- https://jon.glass/blog/Live-Response-Kernel-Access/
- https://jon.glass/blog/Running-Arbitrary-Commands/
- https://labs.infoguard.ch/posts/attacking_edr_part5_vulnerabilities_in_defender_for_endpoint_communication/

## Convention
- All test harnesses authenticate via OAuth2 client credentials to MDE API
- Executor stubs uploaded to Library API, reused via RunScript + Args
- Results captured via `GetLiveResponseResultDownloadLink` → JSON (`script_output`, `exit_code`)
- Rate limit: 10 LR commands/min, 50 library uploads/hour
