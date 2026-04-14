#Requires -Version 7.0
# Cleanup: cancel all active LR actions on all machines
$shellRoot = Join-Path $PSScriptRoot '../shell'
$modulesDir = Join-Path $shellRoot 'modules'
foreach ($mod in @('Rate-Limiter','Auth-Crypto','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
    . (Join-Path $modulesDir "$mod.ps1")
}
$script:ShellMode = 'official'
Connect-MDEOfficial -Config ./shell/config/shell-config.json
$machines = Get-MDEMachines
$headers = Get-OfficialHeaders
$baseUrl = Get-OfficialBaseUrl

foreach ($target in ($machines | Where-Object { $_.healthStatus -eq 'Active' })) {
    $filter = [uri]::EscapeDataString("machineId eq '$($target.id)' and (status eq 'InProgress' or status eq 'Pending')")
    try {
        $acts = Invoke-RestMethod -Uri "$baseUrl/machineactions?`$filter=$filter" -Headers $headers
        if ($acts.value.Count -gt 0) {
            Write-Host "$($target.computerDnsName): $($acts.value.Count) active actions"
            foreach ($act in $acts.value) {
                try {
                    $body = '{"Comment":"cleanup before stress test"}'
                    Invoke-RestMethod -Uri "$baseUrl/machineactions/$($act.id)/cancel" -Method POST -Headers $headers -Body $body -ContentType 'application/json' | Out-Null
                    Write-Host "  Cancelled $($act.id)"
                } catch { Write-Host "  Skip $($act.id): $($_.Exception.Message)" }
            }
        }
    } catch {}
}
Write-Host "Cleanup done."
