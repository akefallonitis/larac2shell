$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }

# Submit a simple test to ws1 and properly retrieve output
$machineId = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines" -Headers $h).value | Where-Object { $_.computerDnsName -eq "ws1.ballpit.int" -and $_.healthStatus -eq "Active" } | Select-Object -First 1 -ExpandProperty id
Write-Output "ws1 machineId: $machineId"

# Simple probe - just whoami
$probeCode = 'Write-Output "HELLO_FROM_MEGA_STRESS"; Write-Output "USER=$(whoami)"; Write-Output "HOST=$env:COMPUTERNAME"; Write-Output "PID=$PID"'
$b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probeCode))
$body2 = @{
    Commands = @(@{
        type = "RunScript"
        params = @(
            @{ key = "ScriptName"; value = "executor_b64.ps1" }
            @{ key = "Args"; value = $b64 }
        )
    })
    Comment = "DL_Test"
} | ConvertTo-Json -Depth 10

$resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $h -Method POST -Body $body2 -UseBasicParsing
$action = ($resp.Content | ConvertFrom-Json)
Write-Output "Action ID: $($action.id)"
Write-Output "Status: $($action.status)"

# Poll
$start = Get-Date
while (((Get-Date) - $start).TotalSeconds -lt 120) {
    Start-Sleep 10
    $check = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action.id)" -Headers $h
    Write-Output "Poll: $($check.status) ($(([int]((Get-Date)-$start).TotalSeconds))s)"
    if ($check.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
        Write-Output "Final status: $($check.status)"
        Write-Output "Commands: $($check.commands | ConvertTo-Json -Compress -Depth 5)"

        # Try multiple download link formats
        foreach ($idx in @(0, 1, $null)) {
            $urlSuffix = if ($null -ne $idx) { "GetLiveResponseResultDownloadLink(index=$idx)" } else { "GetLiveResponseResultDownloadLink" }
            $dlUrl = "https://api.securitycenter.microsoft.com/api/machineactions/$($action.id)/$urlSuffix"
            try {
                $dl = Invoke-RestMethod -Uri $dlUrl -Headers $h
                Write-Output "DL(index=$idx): $($dl.value.Substring(0, [Math]::Min(80, $dl.value.Length)))..."
                $content = Invoke-RestMethod -Uri $dl.value
                Write-Output "OUTPUT: $($content | ConvertTo-Json -Compress -Depth 3)"
            } catch {
                Write-Output "DL(index=$idx) FAILED: $($_.Exception.Message)"
            }
        }
        break
    }
}
