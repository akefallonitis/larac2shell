$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }

# Get last 5 actions
$actions = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$top=5&`$orderby=lastUpdateDateTimeUtc desc" -Headers $h).value
foreach ($a in $actions) {
    Write-Output "=== Action: $($a.id) ==="
    Write-Output "  Status: $($a.status) | Type: $($a.type)"
    Write-Output "  Machine: $($a.computerDnsName)"
    Write-Output "  Created: $($a.creationDateTimeUtc)"
    Write-Output "  Updated: $($a.lastUpdateDateTimeUtc)"
    if ($a.commands) {
        foreach ($c in $a.commands) {
            Write-Output "  Cmd: type=$($c.command.type) status=$($c.commandStatus)"
            if ($c.errors) { Write-Output "  Errors: $($c.errors | ConvertTo-Json -Compress)" }
        }
    }
    # Try download link
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/GetLiveResponseResultDownloadLink" -Headers $h
        if ($dl.value) {
            $content = Invoke-RestMethod -Uri $dl.value
            $out = $content.script_output
            if ($out -and $out.Length -gt 0) {
                $preview = $out.Substring(0, [Math]::Min(300, $out.Length))
                Write-Output "  OUTPUT: $preview"
            }
            Write-Output "  EXIT_CODE: $($content.exit_code)"
        }
    } catch {
        Write-Output "  DL_ERROR: $($_.Exception.Message)"
    }
    Write-Output ""
}

# AH: Check machine online status using correct endpoint
Write-Output "=== AH: Machine Online Status ==="
$q = @{ Query = 'DeviceInfo | where Timestamp > ago(1h) | summarize LastReport=max(Timestamp) by DeviceName, OSPlatform, MachineGroup | sort by DeviceName asc' } | ConvertTo-Json
try {
    $r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $h -Method POST -Body $q
    Write-Output "AH Results: $($r.Results.Count)"
    foreach ($row in $r.Results) {
        Write-Output "  $($row.DeviceName) | $($row.OSPlatform) | LastReport=$($row.LastReport)"
    }
} catch {
    Write-Output "  AH Error: $($_.Exception.Message)"
}
