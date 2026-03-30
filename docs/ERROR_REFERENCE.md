# LaraC2 Shell -- Error Reference

Comprehensive reference for all error messages, HTTP status codes, and failure modes
encountered in the MDE Live Response Interactive Shell.

---

## HTTP Error Codes

These errors originate from the MDE API (official or internal) and are handled by
the rate limiter (`Rate-Limiter.ps1`) or surfaced by individual modules.

| Code | Error | Cause | Fix |
|------|-------|-------|-----|
| 400 | Bad Request | Invalid command syntax, wrong argument types, case-sensitive command names (e.g., `runscript` instead of `RunScript`), or payload exceeding API limits. | Check command syntax and arguments. Ensure command types are properly cased. |
| 401 | Unauthorized | Bearer token expired (official) or sccauth cookie expired (internal). | Shell auto-refreshes tokens for client credentials and credential+TOTP/passkey. For device code or ESTS cookie auth, run `connect` to re-authenticate. |
| 403 | Forbidden | Insufficient API permissions or portal role. | **Official mode**: Verify app registration has `Machine.LiveResponse` and `Library.Manage` scopes. **Internal mode**: Verify your portal account has the required MDE role. Try re-authenticating. |
| 404 | Not Found | Machine ID no longer valid, library file missing, or action ID not found. | Run `machines refresh` to reload the machine list. For library files, run `library refresh`. |
| 409 | Conflict | Library file already exists with the same name. | Use the `-OverrideIfExists` flag when uploading, or delete the existing file first with `library delete <name>`. |
| 413 | Payload Too Large | Command payload exceeds API size limit (~30KB reliable, 40KB+ rejected). | Reduce command size, split into smaller commands, or upload a script with `library upload` and run it with `run <script>`. |
| 429 | Too Many Requests | API rate limit exceeded (10 LR commands/min or 100 library uploads/min). | Shell handles this automatically: sleeps for the `Retry-After` header value (default 35s) and retries. No user action needed. |
| 502 | Bad Gateway | Transient server error at the API gateway. | Shell retries automatically with exponential backoff. If persistent, wait a few minutes and retry. |
| 503 | Service Unavailable | MDE API temporarily unavailable. | Shell retries automatically with exponential backoff (up to 60s). |
| 504 | Gateway Timeout | Upstream timeout at the API gateway. | Shell retries automatically. If persistent, check MDE service health. |

---

## Shell Errors

Errors displayed in the interactive REPL via `[Error]` prefix (red text).

| Error Message | When | Fix |
|---------------|------|-----|
| `[Error] No machine selected. Use 'machines' to pick one, or 'connect <name>' to connect directly.` | Any command requiring a target machine when none is selected. | Run `machines` to list and select a machine, or `connect <name>` to connect directly. |
| `[Error] Executor stubs not uploaded. Arbitrary commands require B64 stubs.` | Running a non-native command (e.g., `whoami`, `ipconfig`) when executor stubs failed to upload on connect. | Run `connect` to retry auto-upload, or manually upload stubs with `library upload stubs/executor_b64.ps1` and `library upload stubs/executor_b64.sh`. |
| `[Error] Invalid mode. Use 'official' or 'internal'.` | Providing an invalid value to the `mode` command. | Use `mode official` or `mode internal`. |
| `[Error] Usage: library upload <local-path>` | Running `library upload` without specifying a file path. | Provide the path: `library upload ./myscript.ps1`. |
| `[Error] Usage: library delete <filename>` | Running `library delete` without specifying a filename. | Provide the name: `library delete old_script.ps1`. |
| `[Error] Usage: library download <filename>` | Running `library download` without specifying a filename. | Provide the name: `library download myscript.ps1`. |
| `[Error] Usage: actions cancel <id>` | Running `actions cancel` without specifying an action ID. | Provide a full or partial action GUID: `actions cancel abc123`. |
| `[Error] Permission denied (403). Check your app registration has Machine.LiveResponse permission.` | Command execution fails with 403 in official mode. | Add `Machine.LiveResponse` permission to your app registration in Azure portal. |
| `[Error] Permission denied (403). Your portal session may lack the required role. Try re-authenticating.` | Command execution fails with 403 in internal mode. | Your account needs the MDE Live Response role. Re-authenticate with `connect`. |
| `[Error] Machine not found (404). Run 'machines refresh' to update the list.` | Command targets a machine ID the API cannot find. | Run `machines refresh` to get the latest machine list. |
| `[Error] Rate limited (429). The shell will retry automatically on the next command.` | API rate limit hit during command execution. | Wait and re-run the command; the rate limiter handles backoff. |
| `[Error] Authentication failed: <details>` | Initial authentication fails at startup. | Check credentials, config file path, and network connectivity. See Auth Errors below. |
| `[Error] Re-authentication failed: <details>` | Mode switch re-authentication fails. | Verify credentials for the target mode are correct. |
| `[Error] Machine '<name>' not found.` | CLI `-Machine` parameter does not match any machine. | Check the machine name/ID. Run interactively to see the machine list. |
| `[Timeout] Command timed out. Try a simpler command or check machine connectivity.` | Command execution exceeded the timeout (default 300s). | Simplify the command, check machine is online, or increase `commandTimeoutSeconds` in config. |
| `[Error] No machine selected. Run 'machines' first.` | `Get-MDEActions` called without a machine selection. | Select a machine with `machines` or `connect`. |

---

## Auth Errors

### Official Mode (`Auth-Official.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `Config file not found: <path>` | `-Config` parameter points to a nonexistent file. | Verify the config file path. Copy `shell-config.example.json` and fill in your values. |
| `Config missing required fields: official.tenantId, official.clientId` | Config JSON is missing the tenant or client ID. | Add `tenantId` and `clientId` under the `official` key in your config file. |
| `Config missing official.clientSecret (or set official.useDeviceCode=true)` | Config has no client secret and device code is not enabled. | Either add `clientSecret` or set `"useDeviceCode": true` in the config. |
| `Client credentials auth failed: <details>` | OAuth2 client_credentials token request fails. | Verify tenantId, clientId, and clientSecret. Check the app registration exists and has admin consent. |
| `Device code request failed: <details>` | Device code flow initialization fails. | Check tenantId and clientId. Ensure the app registration allows public client flows. |
| `Device code poll failed: <error> -- <description>` | Token polling during device code flow receives an unexpected error. | Follow the error description. Common: `expired_token` (took too long to authenticate). |
| `Device code flow timed out -- user did not authenticate in time.` | User did not complete browser authentication within the allowed time (~15 min). | Re-run and complete browser authentication promptly. |
| `Not connected to Official API. Run Connect-MDEOfficial first.` | API call attempted before authentication. | Run `connect` or ensure auth succeeds at startup. |
| `Token expired and no refresh params stored. Re-run Connect-MDEOfficial.` | Token expired and silent refresh is not possible (device code flow). | Re-authenticate. For unattended operation, use client credentials instead of device code. |

### Internal Mode (`Auth-Internal.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `Not connected to Internal API. Run: Connect-MDEInternal -TotpSecret <secret>` | API call attempted before internal authentication. | Run `connect` with one of the supported auth methods. |
| `Internal session object is missing. Re-run Connect-MDEInternal.` | Session state corrupted or cleared unexpectedly. | Run `connect` to re-establish the session. |
| `Authentication failed (<code>): Invalid username or password.` | Entra ID error 50126 -- wrong credentials. | Verify username (UPN) and password. |
| `Authentication failed (50053): Account is locked. Too many failed sign-in attempts.` | Account lockout due to repeated failures. | Wait for lockout period to expire, or contact your admin. |
| `Authentication failed (50057): Account is disabled.` | The account is disabled in Entra ID. | Contact your admin to re-enable the account. |
| `Authentication failed (50055): Password has expired.` | Password needs to be changed. | Update your password before connecting. |
| `Authentication failed (50056): Invalid or null password.` | Empty or null password submitted. | Provide a valid password. |
| `Authentication failed (53003): Blocked by Conditional Access policy.` | Conditional Access blocks the login attempt. | Check CA policies. The shell uses a browser-compatible user agent, but some policies may still block. |
| `Authentication failed (50034): User account not found.` | The UPN does not exist in the tenant. | Verify the username is correct. |
| `Authentication failed with error <code>: <details>` | Generic Entra ID error with code and description. | Follow the error description. |
| `MFA BeginAuth failed (ErrCode: <code>): <message>` | MFA challenge initiation fails. | Check the MFA method is registered for your account. |
| `Push notification denied or failed: <result> - <message>` | Authenticator push was denied or timed out. | Approve the push notification. Ensure the correct account is selected in the authenticator app. |
| `Push notification timed out after <N> seconds.` | No response to push notification within 180 seconds. | Re-run and approve the notification promptly. |
| `Push notification timed out. Retry is false.` | Server stopped accepting poll attempts. | Re-authenticate from scratch. |
| `No verification code provided for MFA method <method>.` | OTP/SMS method selected but no code was entered. | Provide the TOTP secret via config or enter the code at the prompt. |
| `Failed to complete authentication flow. Please verify the ESTSAUTHPERSISTENT cookie value.` | ESTS cookie is invalid or expired. | Get a fresh cookie from browser DevTools (Application > Cookies > login.microsoftonline.com). |
| `Session information is not sufficient for single-sign-on...` | ESTS cookie error code 50058 -- cookie cannot SSO. | Use an incognito/private browsing session to obtain a new cookie. |
| `Authentication flow failed with error code: <code>...` | Generic ESTS flow failure with error code. | Verify the ESTS cookie is fresh and from the correct browser session. |
| `Required field '<field>' is missing from the response.` | Unexpected response during ESTS cookie exchange. | The cookie may be stale. Get a fresh one. |
| `TenantId is required for TAP authentication...` | TAP auth called without a resolvable tenant ID. | Provide `-TenantId` explicitly, or use a UPN with a resolvable domain. |
| `[Auth] Portal session expired (sccauth).` | Portal session (~1hr) expired and cannot auto-refresh. | Re-connect using credential+TOTP, passkey, or a fresh ESTS cookie. |
| `[Auth] Silent re-auth failed: <details>` | Automatic re-authentication failed (credential or passkey error). | Check that stored TOTP secret is still valid. Re-authenticate manually. |
| `Unexpected response from Entra ID authentication endpoint.` | Login page returned unexpected content. | Network issue or Entra ID service disruption. Retry. |
| `Unexpected response after credential submission.` | Post-credential response was not parseable. | Verify credentials. May indicate a service change. |

---

## Rate Limiting

The rate limiter (`Rate-Limiter.ps1`) handles throttling transparently. These messages
appear as yellow warnings during execution.

| Message | Trigger | Behavior |
|---------|---------|----------|
| `[RateLimit] Server throttled (429), retrying in <N>s...` | HTTP 429 response from API. | Sleeps for the `Retry-After` header value (default 35s), then retries. Up to 5 retries. |
| `[Rate-Limiter] ActiveRequestAlreadyExists -- cancelling conflicting action...` | Another Live Response action is already running on the same machine (official mode). | Cancels the conflicting action, backs off exponentially, then retries. |
| `[Rate-Limiter] ActiveRequestAlreadyExists -- waiting for previous command to complete...` | Another Live Response action is in progress (internal mode). | Waits with exponential backoff, then retries. |
| `[RateLimit] Backing off <N>s before retry...` | After ActiveRequestAlreadyExists is detected. | Exponential backoff: 10s, 20s, 40s, 80s, 160s across retries. |
| `[RateLimit] Approaching limit, waiting <N>s...` | Proactive rate limit window check (internal tracking). | Waits for the rate window to clear before sending the next request. |
| `Max retries (5) exceeded. Last error: <message>` | All 5 retry attempts failed. | The underlying issue persists. Check machine connectivity, API status, and auth state. |

### Rate Limit Guidance (Non-Retryable Errors)

When the rate limiter encounters a non-retryable error, it appends actionable guidance:

| Code | Guidance |
|------|----------|
| 400 | "Bad request. Check command syntax and arguments." |
| 401 | "Authentication expired or invalid. Run 'connect' to re-authenticate." |
| 403 | "Insufficient permissions. Verify API scopes (Machine.LiveResponse, Library.Manage)." |
| 404 | "Resource not found. Run 'machines refresh' if targeting a machine." |
| 409 | "Conflict -- resource already exists. Use -OverrideIfExists for library uploads." |
| 413 | "Payload too large. Reduce command size or use 'library upload' + 'run <script>'." |

---

## Machine Errors (`Get-Machines.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `Failed to fetch machines (internal): <details>. Ensure internal auth is connected.` | Internal API machine list request fails. | Run `connect` to re-authenticate. |
| `Failed to fetch machines (official): <details>. Check Machine.Read permission.` | Official API machine list request fails. | Verify the app registration has `Machine.Read` or `Machine.Read.All` permission. |
| `[Machines] No machines found.` | API returns an empty machine list. | Check that machines are enrolled in MDE and visible to your account/app. |
| `[Machines] No machine matching '<query>'.` | Name or ID substring does not match any machine. | Check spelling. Run `machines` to see the full list. |

---

## Library Errors (`Manage-Library.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `Failed to fetch library (internal): <details>` | Internal API library listing fails. | Re-authenticate with `connect`. |
| `Failed to fetch library (official): <details>. Check Library.Manage permission.` | Official API library listing fails. | Verify `Library.Manage` API permission. |
| `[Library] Empty.` | Library has no files. | Upload files with `library upload <path>`. |
| `File not found: <path>` | Local file path for upload does not exist. | Check the file path. Use absolute or correct relative path. |
| `[Library] File '<name>' is <size> MB -- exceeds documented 20MB API limit. Upload may fail.` | File exceeds 20MB. | Use the Defender portal for files up to 250MB. |
| `[Library] <name> already exists (use -OverrideIfExists to replace).` | Upload conflicts with existing file (HTTP 409). | Delete the old file first or use override. |
| `Upload failed (internal): <details>` | Internal API upload HTTP error. | Check auth state and file size. |
| `Upload failed (official): <details>` | Official API upload HTTP error. | Check auth state, permissions, and file size. |
| `[Library] <name> not found.` | Delete or download targets a nonexistent file. | Run `library refresh` to check current files. |
| `Delete failed (internal): <details>` | Internal API delete HTTP error. | Re-authenticate. |
| `Delete failed (official): <details>` | Official API delete HTTP error. | Check permissions. |
| `File not found in library: <name>` | Library download targets a nonexistent file. | Run `library` to list available files. |
| `Authentication error downloading '<name>'. Try reconnecting: <details>` | 401/403 on library download. | Run `connect` to re-authenticate. |
| `Failed to download '<name>' (internal): <details>` | Generic internal download failure. | Re-authenticate and retry. |
| `[Library] File content download not available via official API.` | Attempting `library download` in official mode. | Switch to internal mode, or re-download from your local copy. |
| `Failed to check LR configuration: <details>` | LR config check API call fails. | Re-authenticate. Only available in internal mode. |
| `Authentication error checking LR config. Try reconnecting: <details>` | 401/403 on LR config check. | Run `connect` to re-authenticate. |
| `[LRConfig] LR configuration check is only available in internal mode.` | Running `config` in official mode. | Switch to internal mode with `mode internal`. |

---

## Action Errors (`Manage-Actions.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `No machine selected. Run 'machines' first.` | Actions requested without a machine selected. | Run `machines` to select a machine. |
| `Failed to fetch actions (internal): <details>` | Internal API action listing fails. | Re-authenticate. |
| `Failed to fetch actions (official): <details>` | Official API action listing fails. | Check permissions and auth state. |
| `[Actions] No active action matching '<id>'.` | Cancel targets an ID that does not match any active action. | Run `actions` to see current actions with their IDs. |
| `Cancel failed (internal): <details>` | Internal API cancel request fails. | The action may have already completed. |
| `Cancel failed (official): <details>` | Official API cancel request fails. | The action may have already completed or been cancelled. |
| `Status fetch failed: <details>` | Action status detail request fails (official mode only). | Verify the action ID. |
| `[Actions] Action status detail is only available in official mode.` | Running status detail in internal mode. | Switch to official mode for detailed action status. |

---

## Command Execution Errors (`Invoke-LRCommand.ps1`)

| Error Message | When | Fix |
|---------------|------|-----|
| `Session expired during command execution. Next command will auto-reconnect.` | Internal LR session dies mid-command (30-min inactivity). | Re-run the command; the shell auto-reconnects. |
| `Command timed out after <N>s` | Command did not complete within the timeout period. | Simplify the command, increase timeout, or check machine responsiveness. |
| `Portal session expired. Re-run: connect -internal` | Auth expired and automatic re-auth failed. | Re-authenticate manually. |
| `Prior command in batch failed -- subsequent commands not executed (MS API behavior)` | In a multi-command batch, a prior command failed so the API skipped the rest. | Fix the failing command and re-run the batch. |
| `Library script not found on Linux target. Scripts may take up to 10 minutes to sync.` | Executor stub or library script not yet synced to a Linux/macOS target. | Wait up to 10 minutes and retry, or use `library upload` followed by `run <script>`. |
| `[Command] '<verb>' is Windows-only but target OS is <OS>. Command may fail.` | Running a Windows-specific command (registry, drivers, etc.) against a non-Windows target. | Use a command supported by the target OS. |
| `[Command] Large payload (~<N>KB after B64). If rejected, consider splitting or using 'library upload' + 'run <script>'.` | Command payload exceeds ~30KB after Base64 encoding. | Split into smaller commands or use a library script. |

---

## Init Warnings

These appear during shell startup and may indicate issues with the environment.

| Message | When | Fix |
|---------|------|-----|
| `[Init] Unsigned script execution is DISABLED in this tenant.` | LR configuration check shows `AllowUnsignedScripts = false`. | Ask your MDE admin to enable: Settings > Endpoints > Advanced Features > Live Response unsigned script execution. |
| `[Init] Library stubs check failed: <details>` | Auto-upload of executor stubs failed during connect. | Retry with `connect`, or upload stubs manually with `library upload`. |
| `[Init] Arbitrary commands (whoami, dir, etc.) will not work until executor stubs are uploaded.` | Stubs are not in the library. | Upload `stubs/executor_b64.ps1` and `stubs/executor_b64.sh` via `library upload`. |
| `[Shell] Could not parse config '<path>': <details>` | Config file exists but is not valid JSON. | Fix the JSON syntax in your config file. |
