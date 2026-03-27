param(
    [string]$TargetDevice = "ws1",
    [int]$LookbackHours = 2
)
$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }
$baseUrl = "https://api.securitycenter.microsoft.com/api/advancedqueries/run"

function Run-AH {
    param([string]$Name, [string]$Query)
    Write-Output "`n========== $Name =========="
    $q = @{ Query = $Query } | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-RestMethod -Uri $baseUrl -Headers $h -Method POST -Body $q
        Write-Output "Rows: $($r.Results.Count)"
        foreach ($row in $r.Results) {
            $row | ConvertTo-Json -Compress -Depth 3
        }
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        try { $reader = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg = $reader.ReadToEnd(); $reader.Close() } catch { $msg = $_.Exception.Message }
        Write-Output "ERROR($code): $msg"
    }
    Start-Sleep 3
}

# 1. DeviceProcessEvents — SenseIR child processes (our LR executions)
Run-AH -Name "1. PROCESS EVENTS (SenseIR children)" -Query @"
DeviceProcessEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where InitiatingProcessParentFileName =~ "SenseIR.exe" or InitiatingProcessFileName =~ "SenseIR.exe"
| project Timestamp, DeviceName, FileName, ProcessCommandLine, InitiatingProcessFileName, InitiatingProcessParentFileName, AccountName, ProcessId, InitiatingProcessId
| sort by Timestamp desc
| take 30
"@

# 2. DeviceEvents — NtAllocate, NtProtect, AMSI, Named Pipes etc
Run-AH -Name "2. DEVICE EVENTS (security telemetry)" -Query @"
DeviceEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where ActionType in ("NtAllocateVirtualMemoryApiCall","NtProtectVirtualMemoryApiCall","AntivirusDetection","AmsiScriptDetection","ReadProcessMemoryApiCall","CreateRemoteThreadApiCall","NamedPipeEvent","ProcessCreatedUsingWmiQuery","ScheduledTaskCreated","ServiceInstalled")
| summarize Count=count() by ActionType
| sort by Count desc
"@

# 3. DeviceAlertEvents — actual alerts generated
Run-AH -Name "3. ALERT EVENTS (alerts from our tests)" -Query @"
AlertEvidence
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| project Timestamp, Title, AlertId, DeviceName, EntityType, EvidenceRole
| sort by Timestamp desc
| take 20
"@

# 4. DeviceEvents — all action types in last 2h for our target
Run-AH -Name "4. ALL ACTION TYPES (what MDE sees)" -Query @"
DeviceEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| summarize Count=count() by ActionType
| sort by Count desc
"@

# 5. DeviceFileEvents — any file writes from our tests
Run-AH -Name "5. FILE EVENTS (file writes from LR)" -Query @"
DeviceFileEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where InitiatingProcessFileName in~ ("powershell.exe","cmd.exe") or InitiatingProcessParentFileName =~ "SenseIR.exe"
| project Timestamp, ActionType, FileName, FolderPath, InitiatingProcessFileName, InitiatingProcessParentFileName
| sort by Timestamp desc
| take 20
"@

# 6. DeviceRegistryEvents — any registry activity
Run-AH -Name "6. REGISTRY EVENTS (registry from LR)" -Query @"
DeviceRegistryEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where InitiatingProcessFileName in~ ("powershell.exe","cmd.exe")
| summarize Count=count() by ActionType, RegistryKey
| sort by Count desc
| take 20
"@

# 7. AlertInfo — actual alert titles
Run-AH -Name "7. ALERT INFO (alert details)" -Query @"
AlertInfo
| where Timestamp > ago(${LookbackHours}h)
| join kind=inner (AlertEvidence | where DeviceName has "$TargetDevice") on AlertId
| project Timestamp, Title, Severity, Category, AlertId
| sort by Timestamp desc
| take 20
"@

# 8. DeviceLogonEvents — session establishment
Run-AH -Name "8. LOGON EVENTS (LR session)" -Query @"
DeviceLogonEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where LogonType in ("Service","Interactive","RemoteInteractive","Network")
| where InitiatingProcessFileName in~ ("SenseIR.exe","MsSense.exe","services.exe","powershell.exe")
| project Timestamp, ActionType, AccountName, LogonType, InitiatingProcessFileName
| sort by Timestamp desc
| take 10
"@

# 9. AMSI detections specifically
Run-AH -Name "9. AMSI DETECTIONS" -Query @"
DeviceEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where ActionType == "AmsiScriptDetection" or ActionType == "AntivirusDetection"
| project Timestamp, ActionType, FileName, AdditionalFields
| sort by Timestamp desc
| take 10
"@

# 10. PowerShell ScriptBlock logging via DeviceEvents
Run-AH -Name "10. POWERSHELL SCRIPTBLOCK EVENTS" -Query @"
DeviceEvents
| where Timestamp > ago(${LookbackHours}h)
| where DeviceName has "$TargetDevice"
| where ActionType == "PowerShellCommand"
| project Timestamp, AdditionalFields
| sort by Timestamp desc
| take 10
"@

Write-Output "`n========== DONE =========="
