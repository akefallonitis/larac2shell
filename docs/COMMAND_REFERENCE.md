# LaraC2 Shell -- Command Reference

Complete reference for all commands, native LR operations, aliases, and command routing logic.

---

## Shell Commands

These commands are handled by the REPL dispatcher and do not execute on the remote machine.

| Command | Description | Example |
|---------|-------------|---------|
| `help [topic]` | Show help. Without arguments: full command reference. With a topic: per-command help. | `help`, `help getfile`, `help commands`, `help aliases` |
| `help commands` | List all 25 native LR commands with descriptions. | `help commands` |
| `help aliases` | Show all command aliases. | `help aliases` |
| `mode` | Show the current API mode (official or internal). | `mode` |
| `mode internal\|official` | Switch API mode inline. Disconnects the current LR session, clears the old mode's auth state, and re-runs the auth menu for the target mode. Leaves you authenticated with no machine selected — run `machines` or `connect <name\|id>` afterwards. No restart required. | `mode official`, `mode internal` |
| `status` | Show connection status: API mode, auth method/state, token expiry, session info, selected machine, OS, working directory. | `status` |
| `config` | Show Live Response configuration (unsigned scripts allowed, LR enabled). | `config` |
| `disconnect` | Disconnect the current LR session and clear machine selection. | `disconnect` |
| `machines` | List enrolled machines (cached 5 min) and prompt for selection. | `machines` |
| `machines refresh` | Force-reload the machine list from the API, then prompt for selection. | `machines refresh` |
| `connect [name\|id]` | Re-authenticate if expired, then select a machine. By name substring, ID prefix, or interactive picker if omitted. Auto-disconnects old session in internal mode. | `connect`, `connect myhost`, `connect abc123` |
| `library` | List all files in the MDE Library. | `library` |
| `library refresh` | Force-refresh the library file list from API. | `library refresh` |
| `library upload <path>` | Upload a local file to the MDE Library. | `library upload ./myscript.ps1` |
| `library delete <name>` | Delete a file from the MDE Library by exact name. | `library delete old_script.ps1` |
| `library download <name>` | Download a file's content. Internal mode: direct. Official mode: issues `getfile` against the endpoint's library cache; requires a machine selected; endpoint sync may take up to 10 minutes. | `library download myscript.ps1` |
| `actions` | List InProgress/Pending actions for the current machine. | `actions` |
| `actions all` | List all recent actions across all statuses. | `actions all` |
| `actions cancel <id>` | Cancel an action by full or partial GUID (prefix match). | `actions cancel abc123` |
| `multi <command>` | Run a command on multiple machines. Supports `-top N` and `-filter <pattern>`. | `multi whoami`, `multi -top 3 hostname` |
| `session` | Show current session info (machine, age, CWD). | `session` |
| `session list` | Show all cached sessions with age and idle time. | `session list` |
| `exit` / `quit` / `q` | Exit the shell. Disconnects the internal session first. | `exit` |

---

## Native LR Commands (25)

These commands are recognized as native Live Response operations. In internal mode, all native commands are sent using the session's cached command definitions with proper `param_id`/`value` pairs. In official mode, `getfile`, `putfile`, and `run` use their native API types (`GetFile`, `PutFile`, `RunScript`); all other native commands go through the B64 executor.

| Command | Description | OS | Mode | Example |
|---------|-------------|-----|------|---------|
| `processes` | List running processes (PID, name, memory, CPU). | All | Both | `processes` |
| `connections` | List active network connections. | All | Both | `connections` |
| `getfile <path>` | Download a file from the remote machine. | All | Both | `getfile C:\Windows\System32\drivers\etc\hosts` |
| `putfile <name>` | Upload a file from the library to the remote working directory. | All | Both | `putfile myscript.ps1` |
| `run <script> [args]` | Run a script from the MDE Library on the machine. | All | Both | `run myscript.ps1 -Param1 value1` |
| `cd <path>` | Change the working directory on the target. Internal mode updates the session directory. | All | Both | `cd C:\Windows\Temp` |
| `dir [path]` | List directory contents. | All | Both | `dir`, `dir C:\Windows\Temp` |
| `findfile <name>` | Search for a file by name across all drives/volumes. Timeout: 1800s. | All | Both | `findfile suspicious.exe` |
| `trace` | Capture a diagnostic ETW trace. Timeout: 600s. | All | Both | `trace -etl` |
| `analyze <path>` | Submit a file for deep analysis by MDE. Timeout: 600s. | All | Both | `analyze C:\Users\Public\suspicious.exe` |
| `remediate file <path>` | Quarantine/remediate a file on the remote machine. The literal `file` token is required. | All | Both | `remediate file C:\malware\suspicious.exe` |
| `undo file <path>` | Undo a previous remediation. The literal `file` token is required. | All | Both | `undo file C:\restored\file.exe` |
| `registry <key>` | Query registry keys and values (read-only). | Windows | Both | `registry HKLM\Software\Microsoft` |
| `scheduledtasks` | List scheduled tasks. | Windows | Both | `scheduledtasks` |
| `persistence` | Check common persistence mechanisms. | All | Both | `persistence` |
| `drivers` | List loaded drivers. | Windows | Both | `drivers` |
| `services` | List services. | All | Both | `services` |
| `startupfolders` | List startup folder contents. | Windows | Both | `startupfolders` |
| `fileinfo <path>` | Get detailed file information (size, timestamps, hash, signature). 30 GB limit. | All | Both | `fileinfo C:\Windows\System32\cmd.exe` |
| `prefetch` | List prefetch data (recently executed programs). | Windows | Both | `prefetch` |
| `log` | View diagnostic logs. | All | Both | `log` |
| `jobs` | List background jobs in the current LR session. | All | Internal | `jobs` |
| `fg <jobId>` | Bring a background job to the foreground. | All | Internal | `fg 1` |
| `library` | Manage library files (list, upload, download, delete). See Shell Commands for subcommands. | All | Both | `library`, `library upload ./script.ps1` |
| `status` | Show session status and diagnostics. | All | Both | `status` |

### Windows-Only Commands

The following commands produce a warning if sent to a Linux or macOS target:

- `registry`
- `scheduledtasks`
- `drivers`
- `startupfolders`
- `prefetch`

### Per-Command Timeouts

| Command | Timeout | Reason |
|---------|---------|--------|
| `analyze` | 600s (10 min) | Deep analysis can be slow |
| `findfile` | 1800s (30 min) | Full-disk search (MS API limit) |
| `trace` | 600s (10 min) | ETW trace collection |
| `getfile` | 1800s (30 min) | Large file downloads (MS API limit) |

All other commands use the default timeout: 1800s (server decides). The client-side `commandTimeoutSeconds` config value provides an additional ceiling.

---

## Aliases

| Alias | Resolves To | Description |
|-------|-------------|-------------|
| `ls` | `dir` | List directory contents |
| `ps` | `processes` | List running processes |
| `download` | `getfile` | Download a file from remote machine |
| `process` | `processes` | List running processes |
| `netstat` | `connections` | List network connections |

Aliases are resolved before command execution. Both the alias and the full command name work identically.

---

## Arbitrary Commands

Any input that is not a shell command, native LR command, or alias is treated as an arbitrary command and executed on the remote machine via the B64 executor stub.

**How it works:**

1. The command string is Base64-encoded:
   - **Windows targets**: UTF-16-LE encoding, then Base64
   - **Linux/macOS targets**: UTF-8 encoding, then Base64
2. The encoded payload is sent as the argument to the executor stub
3. The executor decodes and executes the command:
   - **Windows**: `executor_b64.ps1` decodes and runs via PowerShell `[ScriptBlock]::Create()`
   - **Linux/macOS**: `executor_b64.sh` decodes and pipes through `bash`

**Pipeline detection**: Commands containing pipes (`|`), semicolons (`;`), redirects (`>>`), or subexpressions (`$(`) are always B64-wrapped, even if the first word is a native LR verb. For example, `dir C:\ | Select-Object` goes through B64, not native `dir`.

**Examples:**

```
whoami
ipconfig /all
Get-Process | Sort-Object CPU -Descending | Select-Object -First 10
cat /etc/passwd
uname -a
```

**Size limits:** Commands are reliable up to ~30KB after encoding. Payloads over 35KB may timeout, and 40KB+ are typically rejected. For large scripts, use `library upload` + `run <script>` instead.

---

## Command Routing

How the shell decides what to do with your input:

```
User Input
    |
    v
1. Shell command? (help, machines, library, actions, multi, mode, status, config,
   connect, disconnect, session, exit/quit/q)
   --> YES: Handled by the REPL dispatcher. No remote execution.
   --> NO: Continue...
    |
    v
2. Machine selected?
   --> NO: Error "[Error] No machine selected..."
   --> YES: Continue...
    |
    v
3. Native LR command or alias?
   --> YES (alias): Resolve alias to canonical name, then...
   --> Has pipes/semicolons/redirects/subexpressions?
       --> YES: Skip native routing, go to step 5 (B64 wrap)
       --> NO: Route as native command:
           - Official: getfile/putfile/run use native API types.
             All others go through B64 executor.
           - Internal: All native commands sent using session command
             definitions with proper param_id/value pairs.
   --> NO: Continue...
    |
    v
4. Executor stubs ready?
   --> NO: Error "[Error] Executor stubs not uploaded..."
   --> YES: Continue...
    |
    v
5. Arbitrary command:
   - Detect target OS from machine object
   - Select executor: executor_b64.ps1 (Windows) or executor_b64.sh (Linux/macOS)
   - Encode: UTF-16-LE B64 (Windows) or UTF-8 B64 (Linux/macOS)
   - Send as RunScript with the encoded payload as Args
```

---

## Multi-Command Batching (Official Mode)

Official mode supports sending up to 5 `RunScript` commands in a single API call. This is handled internally by `Invoke-LRCommandOfficial`:

- Commands are batched in groups of 5
- Each batch is sent as one `POST /machines/{id}/runliveresponse` with a `Commands` array
- The API executes commands sequentially within the batch
- If any command fails, all subsequent commands in the batch are **skipped** (MS API behavior)
- Output is fetched individually for each command via `GetLiveResponseResultDownloadLink(index=N)`

---

## Multi-Machine Execution

Run a single command across multiple machines simultaneously.

| Command | Description | Example |
|---------|-------------|---------|
| `multi <command>` | Run on all active machines | `multi whoami` |
| `multi -top N <command>` | Run on first N active | `multi -top 3 hostname` |
| `multi -filter <pattern> <command>` | Run on matching machines | `multi -filter ws* processes` |

The `multi` command filters enrolled machines by `healthStatus -eq 'Active'`, then runs the command on each. Results are displayed as a table with MachineName, Status, TimeMs, and a truncated Output preview.

**Internal API**: Uses persistent sessions per machine (2-5s per machine).
**Official API**: Creates separate runliveresponse actions (15-30s per machine).

**Limit**: Internal API allows up to 10 concurrent sessions per user.

### Programmatic (non-interactive)

```powershell
Get-MDEMachines | Where-Object healthStatus -eq 'Active' |
    Select-Object -First 5 |
    Invoke-LRCommandMultiMachine -Command 'whoami'
```

---

## Tab Completion

The shell registers PSReadLine tab completion for:

- **First word**: All shell commands, native LR commands, and aliases
- **Second word (subcommands)**:
  - `library`: `upload`, `delete`, `download`, `refresh`
  - `actions`: `all`, `cancel`, `list`
  - `machines`: `refresh`
  - `multi`: `-top`, `-filter`
  - `help`: All commands plus `commands` and `aliases`
- **`connect` subcommand**: Machine names from the cached machine list

Press `Tab` to autocomplete or show matching options.
