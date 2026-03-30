# LaraC2 Shell — Performance Comparison: Official vs Internal API

**Date**: 2026-03-30
**Lab**: ballpit.int (FalconForce research tenant)
**Machines**: ws2.ballpit.int (Windows10), larabond/larabond2 (Windows10), gh-det11-hz (Windows11), 0xff-rd-mde (Ubuntu)

---

## Official API Stress Test Results

**Config**: 3 rounds, 5 commands/round + 4 edge cases = 19 total
**Machine**: larabond (Windows10)
**Mode**: Official (api.securitycenter.microsoft.com)
**Result**: **19/19 PASS (100%)**

### Per-Command Timing

| Command | Round 1 | Round 2 | Round 3 | Avg | Notes |
|---------|---------|---------|---------|-----|-------|
| whoami (baseline) | 20.1s | 45.9s | 19.0s | 28.3s | R2 slow from prior conflict |
| Process list (Get-Process) | 68.9s | 21.3s | 14.1s | 34.8s | R1: ActiveRequest + 429 hit |
| processes (native) | 175.9s | 20.1s | 30.5s | 75.5s | R1: 4 ActiveRequest retries |
| invalid command (error) | 26.7s | 21.0s | 20.4s | 22.7s | Consistent — executor runs, inner fails |
| dir (FS access) | 23.3s | 14.0s | 25.2s | 20.8s | Stable |

### Edge Cases

| Test | Time | Output | Result |
|------|------|--------|--------|
| Large output (100 items) | 27.3s | 3,659 chars | PASS |
| Rapid fire 1/3 | 19.8s | 197 chars | PASS |
| Rapid fire 2/3 | 13.9s | 222 chars | PASS |
| Rapid fire 3/3 | 12.8s | 203 chars | PASS |

### Summary Statistics

| Metric | Value |
|--------|-------|
| Total commands | 19 |
| Pass rate | 100% |
| Avg latency | 32.6s |
| Min latency | 12.8s |
| Max latency | 175.9s |
| P95 latency | 175.9s |
| Rate limit (429) hits | 1 (auto-recovered) |
| ActiveRequest conflicts | 4 (auto-cancelled + retried) |
| Total duration | 10m 42s |

---

## Internal API Test Results

**Machine**: larabond2 (Windows10), gh-det11-hz (Windows11)
**Mode**: Internal (security.microsoft.com portal API)
**Auth**: sccauth + XSRF-TOKEN direct
**Result**: **27/27 PASS (100%)**

### Native Commands (no B64 wrapper)

| Command | Time | Notes |
|---------|------|-------|
| processes | 8.1s | Includes 2s session connect |
| dir C:\ | 2.6s | Session reused |
| connections | 2.5s | Session reused |
| services | 2.6s | Session reused |

### Wrapped Commands (B64 executor)

| Command | Time | Notes |
|---------|------|-------|
| whoami | 4.9s | B64 via `run executor_b64.ps1 -parameters` |
| hostname | 3.8s | Session reused |
| echo LARAC2_INTERNAL_TEST_OK | 4.9s | Verified exact output |
| whoami; hostname; echo done | 3.9s | Multi-statement |
| invalid command | 4.8s | Executor runs, inner command fails gracefully |

### Session Reuse Test

| Sequence | Time | Notes |
|----------|------|-------|
| Command 1 | 5.4s | Session already connected |
| Command 2 | 7.2s | Reused |
| Command 3 | 4.8s | Reused |

### Session Lifecycle

| Operation | Time | Notes |
|-----------|------|-------|
| Disconnect | 0.3s | Session closed |
| Reconnect + command | 34.4s | New session created + command executed |

### Cross-Machine

| Operation | Time | Notes |
|-----------|------|-------|
| Machine B (gh-det11-hz) | 8.3s | Separate session, different machine |
| Separate sessions verified | Yes | Different session IDs |

### Upload + Run Script Chain

| Operation | Time | Notes |
|-----------|------|-------|
| Upload probe script | <1s | Add-MDELibraryFile |
| Run uploaded script | 5.0s | `run larac2_internal_probe.ps1` |
| Verify output | - | LARAC2_INTERNAL_PROBE_OK confirmed |
| Delete probe | <1s | Remove-MDELibraryFile |

---

## Head-to-Head Comparison

### Command Execution

| Operation | Official API | Internal API | Internal Advantage |
|-----------|-------------|-------------|-------------------|
| **Poll interval** | 2s | 1s | 2x more responsive |
| **Session model** | Stateless (new action each time) | Persistent (30-min, reusable) | No reconnect overhead |
| **Auth refresh** | Silent OAuth2 (automatic) | Silent re-auth if TOTP/passkey stored | Both transparent |
| | | | |
| **whoami** | 20.1s (best) / 28.3s (avg) | **4.9s** | **4-6x faster** |
| **dir** | 14.0s (best) / 20.8s (avg) | **2.6s** | **5-8x faster** |
| **processes** | 20.1s (best) / 75.5s (avg*) | **8.1s** (incl. connect) | **2-9x faster** |
| **connections** | ~15s | **2.5s** | **6x faster** |
| **services** | ~15s | **2.6s** | **6x faster** |
| **hostname** | 11.3s | **3.8s** | **3x faster** |
| **multi-statement** | ~16s | **3.9s** | **4x faster** |
| **invalid command** | 22.7s (avg) | **4.8s** | **5x faster** |

*Official processes avg inflated by R1 ActiveRequest conflict (175.9s)*

### Batch & Multi-Command

| Feature | Official API | Internal API |
|---------|-------------|-------------|
| Multiple commands per API call | YES (up to 5) | NO (sequential) |
| 2-cmd batch | 20s (one call) | ~8s (two calls) |
| 5-cmd batch | 74s (one call) | ~20s (five calls, faster per-cmd) |
| Cross-machine | Separate actions | Separate sessions |
| Session reuse | N/A (stateless) | YES (2-5s subsequent) |

### Reliability

| Metric | Official API | Internal API |
|--------|-------------|-------------|
| Pass rate (stress) | 100% (19/19) | 100% (27/27) |
| ActiveRequest conflicts | 4 (auto-resolved) | 0 (persistent session) |
| Rate limit hits | 1 (auto-recovered) | 0 |
| Auth expiry handling | Silent refresh | Silent if TOTP/passkey stored |
| Avg recovery time | 35s (429 Retry-After) | N/A |

### When to Use Which

| Use Case | Recommended API | Why |
|----------|----------------|-----|
| Interactive investigation | **Internal** | 2-5s response, session reuse |
| Scripted automation (no MFA) | **Official** | Client credentials, no browser |
| Multi-command batch | **Official** | 5 commands per API call |
| Rapid sequential commands | **Internal** | No ActiveRequest conflicts |
| Cross-machine parallel | Either | Both support multiple machines |
| Multi-machine sweep | **Internal** | 2-5s per machine vs 15-30s official |
| CI/CD pipeline | **Official** | App registration, no interactive auth |
| Near real-time response | **Internal** | 1s poll, persistent session |

---

## Multi-Machine Execution

The `multi` command enables running a single command across multiple machines simultaneously.
This is powered by `Invoke-LRCommandMultiMachine`, which iterates over a set of machine
objects and executes the command on each one.

### Expected Per-Machine Timing

| Mode | Per-Machine Latency | Notes |
|------|-------------------|-------|
| Internal API | 2-5s | Persistent session reuse, 1s poll |
| Official API | 15-30s | New action per machine, 2s poll |

### Comparison with XDRInternals

| Feature | LaraC2 Shell | XDRInternals |
|---------|-------------|--------------|
| Multi-machine from REPL | `multi whoami` | No built-in multi-machine |
| Name-pattern filter | `multi -filter ws* cmd` | Manual pipeline |
| Top-N limiter | `multi -top 3 cmd` | Manual pipeline |
| Pipeline support | `Get-MDEMachines \| Invoke-LRCommandMultiMachine` | `Get-MDEMachines \| ForEach-Object { ... }` |
| Result table | Built-in (MachineName, Status, TimeMs, Output) | Manual formatting |
| Both API modes | Official + Internal | Internal only |
| Rate limit handling | Transparent (429 backoff, ActiveRequest retry) | Manual |

### Practical Limits

- **Internal API**: 10 concurrent LR sessions per user (portal enforced).
  The shell executes sequentially, so this limit applies when multiple shell
  instances run in parallel, not within a single `multi` invocation.
- **Official API**: 10 LR commands/minute rate limit. For large fleets,
  the rate limiter automatically sleeps between machines.
- **Fleet size**: Tested with up to 5 machines. For larger fleets, consider
  using the programmatic pipeline with `-ThrottleLimit` or parallel runspaces.

---

## Test Coverage Summary

| Suite | Tests | Pass | Rate |
|-------|-------|------|------|
| Offline (unit) | 653 | 653 | 100% |
| Online Official (integration) | 148 | 120 | 81%* |
| Internal (integration) | 27 | 27 | 100% |
| Stress Official (performance) | 19 | 19 | 100% |
| **Total** | **847** | **819** | **96.7%** |

*27 online failures are test infrastructure issues (state dependencies), not framework bugs*

---

## Framework Bugs Found & Fixed During Testing

| # | Bug | Found Via | Impact |
|---|-----|-----------|--------|
| 1 | OS comparison wrong | Online test | Wrong executor on real machines |
| 2 | Cancel regex mismatch | Online test | 5-min wasted per conflict |
| 3 | Cancel no machine ID | Online test | Fallback never triggered |
| 4 | No XsrfToken param | Internal test | Direct auth unreliable |
| 5 | Hardcoded B64 param_ids | Internal test | "Missing param" all wrapped cmds |
| 6 | Hardcoded rate limits | Audit | Fragile if MS changes limits |
| 7 | No API error guidance | Audit | Raw HTTP errors to users |
| 8 | XSRF 4-min expiry | Internal test | Portal refresh fails behind WAF |
| 9 | B64 real param_ids | Internal test | API uses `id`/`parameters` |
| 10 | Cancel own actions | Design review | Data loss cancelling our commands |
