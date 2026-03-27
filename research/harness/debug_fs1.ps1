# Debug: Why does fs1 (Server 2022) return empty script_output?
$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }

$fs1 = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines" -Headers $h).value |
    Where-Object { $_.computerDnsName -eq "fs1.ballpit.int" -and $_.healthStatus -eq "Active" } |
    Select-Object -First 1 -ExpandProperty id
Write-Output "fs1: $fs1"

# Test 1: Direct probe_context.ps1 (no B64, no Args)
Write-Output "`n=== TEST 1: probe_context.ps1 (no Args, standalone) ==="
$body1 = @{
    Commands = @(@{ type = "RunScript"; params = @(@{key="ScriptName";value="probe_context.ps1"}) })
    Comment = "fs1_debug_1"
} | ConvertTo-Json -Depth 10
$resp1 = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$fs1/runliveresponse" -Headers $h -Method POST -Body $body1 -UseBasicParsing
$a1 = ($resp1.Content | ConvertFrom-Json)
Write-Output "Action: $($a1.id)"
$start = Get-Date
while (((Get-Date) - $start).TotalSeconds -lt 120) {
    Start-Sleep 10
    $check = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a1.id)" -Headers $h
    Write-Output "  Poll: $($check.status) ($(([int]((Get-Date)-$start).TotalSeconds))s)"
    if ($check.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
        Write-Output "  Result: $($check.status) | errorHResult: $($check.errorHResult)"
        $check.commands | ForEach-Object { Write-Output "  Cmd: $($_.commandStatus) errors=$($_.errors | ConvertTo-Json -Compress)" }
        try {
            $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a1.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
            $raw = Invoke-WebRequest -Uri $dl.value -UseBasicParsing
            Write-Output "  RAW CONTENT LENGTH: $($raw.Content.Length)"
            Write-Output "  RAW CONTENT:"
            Write-Output $raw.Content
        } catch { Write-Output "  DL: $($_.Exception.Message)" }
        break
    }
}

Start-Sleep 15

# Test 2: Simple B64 whoami
Write-Output "`n=== TEST 2: executor_b64.ps1 with simple whoami ==="
$code = 'Write-Output "FS1_TEST"; Write-Output "USER=$(whoami)"; Write-Output "HOST=$env:COMPUTERNAME"'
$b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
$body2 = @{
    Commands = @(@{ type = "RunScript"; params = @(@{key="ScriptName";value="executor_b64.ps1"},@{key="Args";value=$b64}) })
    Comment = "fs1_debug_2"
} | ConvertTo-Json -Depth 10
$resp2 = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$fs1/runliveresponse" -Headers $h -Method POST -Body $body2 -UseBasicParsing
$a2 = ($resp2.Content | ConvertFrom-Json)
Write-Output "Action: $($a2.id)"
$start = Get-Date
while (((Get-Date) - $start).TotalSeconds -lt 120) {
    Start-Sleep 10
    $check2 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a2.id)" -Headers $h
    Write-Output "  Poll: $($check2.status) ($(([int]((Get-Date)-$start).TotalSeconds))s)"
    if ($check2.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
        Write-Output "  Result: $($check2.status)"
        $check2.commands | ForEach-Object { Write-Output "  Cmd: $($_.commandStatus) errors=$($_.errors | ConvertTo-Json -Compress)" }
        try {
            $dl2 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a2.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
            $raw2 = Invoke-WebRequest -Uri $dl2.value -UseBasicParsing
            Write-Output "  RAW CONTENT LENGTH: $($raw2.Content.Length)"
            Write-Output "  RAW CONTENT:"
            Write-Output $raw2.Content
        } catch { Write-Output "  DL: $($_.Exception.Message)" }
        break
    }
}
