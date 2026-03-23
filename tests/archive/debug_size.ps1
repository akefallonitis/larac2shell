# Debug: Why do CAT-7 size tests (7.14-7.17) fail via executor_raw.ps1?
# Test both raw and B64 executor with same payload to compare.
$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }

# Resolve ws2
$machines = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines" -Headers $h).value
$ws2 = $machines | Where-Object { $_.computerDnsName -eq "ws2.ballpit.int" -and $_.healthStatus -eq "Active" } | Select-Object -First 1
Write-Output "Target: $($ws2.computerDnsName) | ID: $($ws2.id)"

# Small test code (same as CAT-7 uses for size tests)
$smallCode = 'Write-Output "SIZE_TEST"; Write-Output "LEN=$($args[0].Length)"; Write-Output "PADDING_CHECK=$($args[0].Substring(0,20))"'
$padding1k = 'A' * (1024 - $smallCode.Length - 50)
$sizePayload = "$smallCode`n# PADDING: $padding1k"
Write-Output "Payload length: $($sizePayload.Length)"

# Test 1: Via executor_raw.ps1 (what CAT-7 uses)
Write-Output "`n=== TEST 1: executor_raw.ps1 (raw Args) ==="
$body1 = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "executor_raw.ps1" }
            @{ key = "Args"; value = $sizePayload }
        )
    })
    Comment = "Debug_Raw_1KB"
} | ConvertTo-Json -Depth 10
try {
    $resp1 = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$($ws2.id)/runliveresponse" -Headers $h -Method POST -Body $body1 -UseBasicParsing
    $action1 = ($resp1.Content | ConvertFrom-Json)
    Write-Output "Submitted: $($action1.id) | HTTP $([int]$resp1.StatusCode)"
    # Poll
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt 120) {
        Start-Sleep 10
        $check = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action1.id)" -Headers $h
        Write-Output "  Poll: $($check.status)"
        if ($check.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
            Write-Output "  Final: $($check.status) | errorHResult: $($check.errorHResult)"
            if ($check.commands) { $check.commands | ForEach-Object { Write-Output "  Cmd: status=$($_.commandStatus) errors=$($_.errors | ConvertTo-Json -Compress)" } }
            # Get output
            try {
                $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action1.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
                $content = Invoke-RestMethod -Uri $dl.value
                Write-Output "  script_output: $($content.script_output)"
                Write-Output "  exit_code: $($content.exit_code)"
            } catch { Write-Output "  DL Error: $($_.Exception.Message)" }
            break
        }
    }
} catch {
    $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; $reader = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg = $reader.ReadToEnd(); $reader.Close() }
    Write-Output "Submit Error($code): $msg"
}

Start-Sleep 15

# Test 2: Same payload via executor_b64.ps1 (B64 encoded)
Write-Output "`n=== TEST 2: executor_b64.ps1 (B64 Args) ==="
$b64Payload = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($sizePayload))
Write-Output "B64 payload length: $($b64Payload.Length)"
$body2 = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "executor_b64.ps1" }
            @{ key = "Args"; value = $b64Payload }
        )
    })
    Comment = "Debug_B64_1KB"
} | ConvertTo-Json -Depth 10
try {
    $resp2 = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$($ws2.id)/runliveresponse" -Headers $h -Method POST -Body $body2 -UseBasicParsing
    $action2 = ($resp2.Content | ConvertFrom-Json)
    Write-Output "Submitted: $($action2.id) | HTTP $([int]$resp2.StatusCode)"
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt 120) {
        Start-Sleep 10
        $check2 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action2.id)" -Headers $h
        Write-Output "  Poll: $($check2.status)"
        if ($check2.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
            Write-Output "  Final: $($check2.status) | errorHResult: $($check2.errorHResult)"
            if ($check2.commands) { $check2.commands | ForEach-Object { Write-Output "  Cmd: status=$($_.commandStatus) errors=$($_.errors | ConvertTo-Json -Compress)" } }
            try {
                $dl2 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action2.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
                $content2 = Invoke-RestMethod -Uri $dl2.value
                Write-Output "  script_output: $($content2.script_output)"
                Write-Output "  exit_code: $($content2.exit_code)"
            } catch { Write-Output "  DL Error: $($_.Exception.Message)" }
            break
        }
    }
} catch {
    $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; $reader = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg = $reader.ReadToEnd(); $reader.Close() }
    Write-Output "Submit Error($code): $msg"
}

# Test 3: Also check what executor_raw.ps1 does with a SIMPLE command (no size padding)
Start-Sleep 15
Write-Output "`n=== TEST 3: executor_raw.ps1 with simple 'whoami' ==="
$body3 = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "executor_raw.ps1" }
            @{ key = "Args"; value = "whoami" }
        )
    })
    Comment = "Debug_Raw_Simple"
} | ConvertTo-Json -Depth 10
try {
    $resp3 = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$($ws2.id)/runliveresponse" -Headers $h -Method POST -Body $body3 -UseBasicParsing
    $action3 = ($resp3.Content | ConvertFrom-Json)
    Write-Output "Submitted: $($action3.id)"
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt 120) {
        Start-Sleep 10
        $check3 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action3.id)" -Headers $h
        Write-Output "  Poll: $($check3.status)"
        if ($check3.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
            Write-Output "  Final: $($check3.status) | errorHResult: $($check3.errorHResult)"
            if ($check3.commands) { $check3.commands | ForEach-Object { Write-Output "  Cmd: status=$($_.commandStatus) errors=$($_.errors | ConvertTo-Json -Compress)" } }
            try {
                $dl3 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action3.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
                $content3 = Invoke-RestMethod -Uri $dl3.value
                Write-Output "  script_output: $($content3.script_output)"
                Write-Output "  exit_code: $($content3.exit_code)"
            } catch { Write-Output "  DL Error: $($_.Exception.Message)" }
            break
        }
    }
} catch {
    $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; $reader = [System.IO.StreamReader]::new($_.Exception.Response.GetResponseStream()); $msg = $reader.ReadToEnd(); $reader.Close() }
    Write-Output "Submit Error($code): $msg"
}
