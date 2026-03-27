[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$tok = (Invoke-RestMethod -Uri 'https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token' -Method POST -Body @{grant_type='client_credentials';client_id='38c8e1eb-13be-4d80-9310-728d782c1e37';client_secret='wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD';scope='https://api.securitycenter.microsoft.com/.default'}).access_token
$h = @{Authorization="Bearer $tok";'Content-Type'='application/json'}
$mid = '4064f6e110f6d6bda17dc5a1a89d8b1181895295'

# Cancel leftovers
$acts = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$mid' and (status eq 'InProgress' or status eq 'Pending')" -Headers $h).value
foreach ($a in $acts) { try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Method POST -Headers $h -Body '{"Comment":"cleanup"}' -ContentType 'application/json' | Out-Null } catch {} }
Write-Host "Cleared $($acts.Count) active. Waiting 15s..."
Start-Sleep 15

function B64 { param([string]$Code); [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code)) }
$b64 = B64 'Write-Output "PREFLIGHT_OK=TRUE"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
Write-Host "B64: $b64"

$params = @(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=$b64})
$cmd = @{type='RunScript';params=$params}
$body = @{Commands=@($cmd);Comment='harness_debug'} | ConvertTo-Json -Depth 10
$r = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$mid/runliveresponse" -Headers $h -Method POST -Body $body -ContentType 'application/json'
Write-Host "ActionId: $($r.id)"

$deadline = (Get-Date).AddSeconds(240)
$finalStatus = 'TIMEOUT'
while ((Get-Date) -lt $deadline) {
    $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($r.id)" -Headers $h
    if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { $finalStatus = $st.status; break }
    Start-Sleep 10
}
Write-Host "Final: $finalStatus"

if ($finalStatus -in @('Succeeded','Failed')) {
    $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($r.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
    $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
    Write-Host "Raw type: $($raw.GetType().Name)"
    Write-Host "Raw length: $($raw.Length)"
    if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw); Write-Host 'Converted from bytes' }
    Write-Host "After length: $($raw.Length)"
    if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
        $p = $raw | ConvertFrom-Json
        Write-Host "script_output length: $($p.script_output.Length)"
        Write-Host "exit_code: $($p.exit_code)"
        Write-Host "=== RAW script_output ==="
        Write-Host $p.script_output
        Write-Host "=== PROCESSED ==="
        $output = $p.script_output -replace '\\n', "`n" -replace '\\u0000', ''
        Write-Host $output
    }
}
