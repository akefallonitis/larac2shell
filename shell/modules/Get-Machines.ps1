#Requires -Version 7.0
<#
.SYNOPSIS
    Machine discovery and interactive selection for MDE Live Response.
#>

Set-StrictMode -Off

$script:Mach_Cache       = $null
$script:Mach_CacheExpiry = [datetime]::MinValue
$script:CurrentMachineId   = $null
$script:CurrentMachineName = $null
$script:CurrentMachineOs   = 'Windows'

function _Nv { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }  # null-coalesce helper

#region ── Public: Get-MDEMachines ───────────────────────────────────────────
function Get-MDEMachines {
    <#
    .SYNOPSIS Fetch available machines. Cached 5 minutes. #>
    param([string]$Filter, [switch]$Force)

    if (-not $Force -and $script:Mach_Cache -and (Get-Date) -lt $script:Mach_CacheExpiry) {
        return $script:Mach_Cache
    }

    $hdrs    = Get-OfficialHeaders
    $baseUrl = Get-OfficialBaseUrl
    $odata   = '$filter=isExcluded eq false&$orderby=lastSeen desc&$top=100'
    if ($Filter) { $odata = '$filter=' + $Filter + '&$orderby=lastSeen desc&$top=100' }

    try {
        $resp = Invoke-MDERequest -Uri "$baseUrl/machines?$odata" -Headers $hdrs
        $machines = $resp.value
    } catch {
        throw "Failed to fetch machines: $($_.Exception.Message)`nCheck Machine.Read permission on app registration."
    }

    $script:Mach_Cache       = $machines
    $script:Mach_CacheExpiry = (Get-Date).AddMinutes(5)
    return $machines
}
#endregion

#region ── Public: Show-MDEMachines ──────────────────────────────────────────
function Show-MDEMachines {
    param([switch]$Force)
    $machines = Get-MDEMachines -Force:$Force
    if (-not $machines -or $machines.Count -eq 0) {
        Write-Host "[Machines] No machines found." -ForegroundColor Yellow
        return $null
    }

    Write-Host ""
    Write-Host "  #   Machine Name             OS              Status      Last Seen" -ForegroundColor Cyan
    Write-Host "  -   ───────────────────────  ──────────────  ──────────  ────────────────────" -ForegroundColor DarkGray

    $i = 1
    foreach ($m in $machines) {
        $dnsName  = _Nv $m.computerDnsName $m.id
        $name     = $dnsName.PadRight(24).Substring(0,24)
        $os       = (_LR_ShortOs $m.osPlatform).PadRight(15).Substring(0,15)
        $hStatus  = _Nv $m.healthStatus '?'
        $status   = $hStatus.PadRight(11).Substring(0,11)
        $seen     = if ($m.lastSeen) { ([datetime]$m.lastSeen).ToString('yyyy-MM-dd HH:mm') } else { 'unknown' }
        $color    = if ($m.healthStatus -eq 'Active') { 'White' } else { 'DarkGray' }
        $idx      = "  $($i.ToString().PadLeft(2))  "
        Write-Host "$idx$name $os $status $seen" -ForegroundColor $color
        $i++
    }
    Write-Host ""
    return $machines
}
#endregion

#region ── Public: Select-MDEMachine ─────────────────────────────────────────
function Select-MDEMachine {
    <#
    .SYNOPSIS Interactive machine picker. #>
    param([string]$Query)

    $machines = Show-MDEMachines
    if (-not $machines) { return $false }
    if (-not $Query) { $Query = Read-Host "  Select machine (number or name)" }

    $machine = $null
    if ($Query -match '^\d+$') {
        $idx = [int]$Query - 1
        if ($idx -ge 0 -and $idx -lt $machines.Count) { $machine = $machines[$idx] }
    }
    if (-not $machine) {
        $machine = $machines | Where-Object { $_.computerDnsName -like "*$Query*" -or $_.id -like "$Query*" } | Select-Object -First 1
    }
    if (-not $machine) {
        Write-Host "[Machines] No machine matching '$Query'." -ForegroundColor Red
        return $false
    }

    $script:CurrentMachineId   = $machine.id
    $script:CurrentMachineName = _Nv $machine.computerDnsName $machine.id
    $script:CurrentMachineOs   = _Nv $machine.osPlatform 'Windows'

    $hStatus = _Nv $machine.healthStatus 'unknown'
    Write-Host "[Machines] Selected: $script:CurrentMachineName ($hStatus - $script:CurrentMachineOs)" -ForegroundColor Green
    return $true
}
#endregion

#region ── Public: Accessors ─────────────────────────────────────────────────
function Get-CurrentMachineId   { return $script:CurrentMachineId }
function Get-CurrentMachineName { return $script:CurrentMachineName }
function Get-CurrentMachineOs   { return $script:CurrentMachineOs }

function Test-MachineSelected {
    if (-not $script:CurrentMachineId) {
        Write-Host "[Error] No machine selected. Run 'machines' to pick one." -ForegroundColor Red
        return $false
    }
    return $true
}
#endregion

function _LR_ShortOs {
    param([string]$Os)
    switch -Wildcard ($Os) {
        '*Windows*' { return 'Windows' }
        '*Linux*'   { return 'Linux'   }
        '*macOS*'   { return 'macOS'   }
        '*Mac*'     { return 'macOS'   }
        default     { return _Nv $Os '?' }
    }
}

Export-ModuleMember -Function Get-MDEMachines, Show-MDEMachines, Select-MDEMachine, Get-CurrentMachineId, Get-CurrentMachineName, Get-CurrentMachineOs, Test-MachineSelected
