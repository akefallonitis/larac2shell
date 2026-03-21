$ErrorActionPreference = "Continue"
Write-Output "=== ITERATION 2: PERSISTENCE + COMMAND QUEUE TESTS ==="
Write-Output "Host: $env:COMPUTERNAME | PID: $PID"

# Test LaraC2 persistence methods: registry, eventlog, file, env vars
# Also test cross-session survivability

# --- 1. Registry Persistence (LaraC2 SilentPersist method) ---
Write-Output "`n[REGISTRY_PERSIST]"
$regPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Diagnostics",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Reliability",
    "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\AppCompatFlags"
)
$canary = "ITER2_$(Get-Random)_$(Get-Date -Format 'yyyyMMddHHmmss')"
$written = 0
foreach ($p in $regPaths) {
    try {
        if (-not (Test-Path $p)) { New-Item -Path $p -Force | Out-Null }
        Set-ItemProperty -Path $p -Name "DiagTrackState" -Value $canary -Force
        $readBack = (Get-ItemProperty -Path $p -Name "DiagTrackState" -ErrorAction Stop).DiagTrackState
        if ($readBack -eq $canary) {
            Write-Output "  $p : WRITE+READ OK"
            $written++
        } else {
            Write-Output "  $p : WRITE OK but READ mismatch"
        }
    } catch {
        Write-Output "  $p : FAILED ($_)"
    }
}
Write-Output "  Registry persist: $written/$($regPaths.Count) paths writable"

# --- 2. MDE State Directory Persistence ---
Write-Output "`n[MDE_DIR_PERSIST]"
$mdeDirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
)
foreach ($d in $mdeDirs) {
    try {
        if (Test-Path $d) {
            $canaryFile = Join-Path $d "diag_state_$($canary).tmp"
            $canary | Set-Content $canaryFile -Force
            if (Test-Path $canaryFile) {
                $sz = (Get-Item $canaryFile).Length
                Write-Output "  $d : WRITE OK ($sz bytes)"
                # Don't delete - test persistence across sessions
            }
        } else {
            Write-Output "  $d : DIR_NOT_EXISTS"
        }
    } catch { Write-Output "  $d : FAILED ($_)" }
}

# Check for previous iteration canaries
Write-Output "`n[PREVIOUS_CANARIES]"
foreach ($d in $mdeDirs) {
    if (Test-Path $d) {
        $existing = Get-ChildItem $d -Filter "diag_state_*" -ErrorAction SilentlyContinue
        Write-Output "  $d : $($existing.Count) canaries"
        foreach ($f in ($existing | Select-Object -First 3)) {
            $content = Get-Content $f.FullName -First 1
            Write-Output "    $($f.Name) | $($f.LastWriteTime) | $content"
        }
    }
}

# --- 3. EventLog Persistence (LaraC2 method) ---
Write-Output "`n[EVENTLOG_PERSIST]"
try {
    # Write to Application log with custom source
    $source = "WSH"
    $eventId = 9100
    $msg = "PERSIST_CANARY|$canary|$(Get-Date -Format 'o')"
    Write-EventLog -LogName Application -Source $source -EventId $eventId -EntryType Information -Message $msg -ErrorAction Stop
    Write-Output "  EventLog write: SUCCESS (Source=$source EventId=$eventId)"

    # Read it back
    $readEvents = Get-EventLog -LogName Application -Source $source -Newest 3 -ErrorAction SilentlyContinue
    foreach ($ev in $readEvents) {
        if ($ev.Message -match "PERSIST_CANARY") {
            Write-Output "  EventLog read: EventId=$($ev.EventID) Time=$($ev.TimeWritten)"
            Write-Output "    Message: $($ev.Message.Substring(0, [Math]::Min(100, $ev.Message.Length)))"
        }
    }
} catch { Write-Output "  EventLog: FAILED ($_)" }

# --- 4. Environment Variable Persistence ---
Write-Output "`n[ENV_PERSIST]"
try {
    [Environment]::SetEnvironmentVariable("MDE_DIAG_STATE", $canary, "Machine")
    $readBack = [Environment]::GetEnvironmentVariable("MDE_DIAG_STATE", "Machine")
    if ($readBack -eq $canary) {
        Write-Output "  Machine env var: WRITE+READ OK"
    } else {
        Write-Output "  Machine env var: WRITE OK, READ=$readBack"
    }
} catch { Write-Output "  Machine env var: FAILED ($_)" }
try {
    [Environment]::SetEnvironmentVariable("MDE_DIAG_USER", $canary, "User")
    $readBack = [Environment]::GetEnvironmentVariable("MDE_DIAG_USER", "User")
    Write-Output "  User env var: $(if($readBack -eq $canary){'OK'}else{'MISMATCH'})"
} catch { Write-Output "  User env var: FAILED ($_)" }

# --- 5. Scheduled Task Persistence (test if we can create) ---
Write-Output "`n[SCHTASK_PERSIST]"
try {
    $taskName = "MDE_DiagCollection_$(Get-Random -Maximum 9999)"
    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -Command Write-Output 'diag_check'"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(24)
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Force -ErrorAction Stop
    Write-Output "  ScheduledTask: CREATED ($taskName)"
    # Clean up
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Output "  ScheduledTask: CLEANED UP"
} catch { Write-Output "  ScheduledTask: FAILED ($_)" }

# --- 6. WMI Event Subscription Persistence ---
Write-Output "`n[WMI_PERSIST]"
try {
    $filterName = "MDE_DiagFilter_$(Get-Random -Maximum 9999)"
    $filter = Set-WmiInstance -Namespace "root\subscription" -Class "__EventFilter" -Arguments @{
        Name = $filterName
        EventNameSpace = "root\cimv2"
        QueryLanguage = "WQL"
        Query = "SELECT * FROM __InstanceModificationEvent WITHIN 999999 WHERE TargetInstance ISA 'Win32_PerfFormattedData_PerfOS_System'"
    } -ErrorAction Stop
    Write-Output "  WMI EventFilter: CREATED ($filterName)"
    # Clean up
    $filter | Remove-WmiObject -ErrorAction SilentlyContinue
    Write-Output "  WMI EventFilter: CLEANED UP"
} catch { Write-Output "  WMI EventFilter: FAILED ($_)" }

# --- 7. Service Creation Persistence ---
Write-Output "`n[SERVICE_PERSIST]"
try {
    $svcName = "MDEDiag$(Get-Random -Maximum 9999)"
    $result = sc.exe create $svcName binPath= "cmd.exe /c echo diag" start= demand type= own 2>&1
    $svcCheck = sc.exe query $svcName 2>&1
    if ($svcCheck -match "SERVICE_NAME") {
        Write-Output "  Service: CREATED ($svcName)"
        sc.exe delete $svcName 2>&1 | Out-Null
        Write-Output "  Service: CLEANED UP"
    } else {
        Write-Output "  Service: CREATE FAILED ($result)"
    }
} catch { Write-Output "  Service: FAILED ($_)" }

# --- 8. Library File Check (what scripts are already uploaded?) ---
Write-Output "`n[LIBRARY_FILES]"
$libDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
if (Test-Path $libDir) {
    $libFiles = Get-ChildItem $libDir -ErrorAction SilentlyContinue
    Write-Output "  Library dir: $($libFiles.Count) files"
    foreach ($f in ($libFiles | Sort-Object LastWriteTime -Descending | Select-Object -First 10)) {
        Write-Output "    $($f.Name) | $($f.Length)b | $($f.LastWriteTime)"
    }
}

Write-Output "`n=== DONE ==="
