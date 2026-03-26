#Requires -Version 7.0
<#
.SYNOPSIS
    Machine discovery and interactive selection for MDE Live Response.
    Dual-mode: Official API (GET /api/machines) or Internal API (GET /ndr/machines).
#>

Set-StrictMode -Off

#region -- State ------------------------------------------------------------------
$script:Mach_Cache         = $null
$script:Mach_CacheExpiry   = [datetime]::MinValue
$script:CurrentMachineId   = $null
$script:CurrentMachineName = $null
$script:CurrentMachineOs   = 'Windows'
$script:CurrentDeviceId    = $null   # 40-char hex SenseMachineId (for internal API)
#endregion

#region -- Private helpers --------------------------------------------------------
function _Nv { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }

function _GetInternalParams {
    $mod = Get-Module XDRInternals -ErrorAction SilentlyContinue
    if (-not $mod) { throw "XDRInternals not loaded. Run auth first." }
    $sess = & $mod { $script:session }
    $hdrs = & $mod { $script:headers }
    if (-not $sess) { throw "No active portal session. Reconnect with: mode internal" }
    return @{ WebSession = $sess; Headers = $hdrs }
}

function _Mach_ShortOs {
    param([string]$Os)
    switch -Wildcard ($Os) {
        '*Windows*' { return 'Windows' }
        '*Linux*'   { return 'Linux'   }
        '*macOS*'   { return 'macOS'   }
        '*Mac*'     { return 'macOS'   }
        default     { return (_Nv $Os '?') }
    }
}

function _Mach_DisconnectOldSession {
    <#
    .SYNOPSIS Disconnect internal LR session when switching machines.
    #>
    if ($script:ShellMode -ne 'internal') { return }
    $oldDeviceId = $script:CurrentDeviceId
    if (-not $oldDeviceId) { return }

    # Check if there is an active LR session to close
    $sessionId = $null
    if ($script:LR_SessionId) { $sessionId = $script:LR_SessionId }

    if ($sessionId) {
        try {
            Write-Host "[Session] Disconnecting from previous machine..." -ForegroundColor DarkGray
            $p = _GetInternalParams
            $closeUrl = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi/close_session?useV2Api=false&useV3Api=true'
            $closeBody = @{ session_id = $sessionId } | ConvertTo-Json -Depth 5
            Invoke-RestMethod -Uri $closeUrl -Method POST -Body $closeBody `
                -ContentType 'application/json' -WebSession $p.WebSession -Headers $p.Headers | Out-Null
            Write-Verbose "[Session] Closed LR session $sessionId"
        } catch {
            Write-Verbose "[Session] Close session failed (may already be expired): $($_.Exception.Message)"
        }
        $script:LR_SessionId = $null
    }
}
#endregion

#region -- Public: Get-MDEMachines ------------------------------------------------
function Get-MDEMachines {
    <#
    .SYNOPSIS Fetch machines via Official API or Internal API. Cached 5 min.
    .PARAMETER Filter Search filter string.
    .PARAMETER Force Bypass cache.
    #>
    param([string]$Filter, [switch]$Force)

    if (-not $Force -and $script:Mach_Cache -and (Get-Date) -lt $script:Mach_CacheExpiry) {
        return $script:Mach_Cache
    }

    $machines = $null

    if ($script:ShellMode -eq 'internal') {
        # Internal: direct REST call to portal NDR endpoint
        try {
            $p = _GetInternalParams
            $url = 'https://security.microsoft.com/apiproxy/mtp/ndr/machines?hideLowFidelityDevices=true&lookingBackIndays=30&pageIndex=1&pageSize=50&sortByField=lastseen&sortOrder=Descending'
            if ($Filter) {
                $url += '&machineSearchPrefix=' + [uri]::EscapeDataString($Filter)
            }
            $raw = Invoke-RestMethod -Uri $url -Method GET -WebSession $p.WebSession -Headers $p.Headers

            # Response is an array (or has .Results/.value property)
            $items = $null
            if ($raw -is [array]) {
                $items = $raw
            } elseif ($raw.Results) {
                $items = $raw.Results
            } elseif ($raw.value) {
                $items = $raw.value
            } else {
                $items = @($raw)
            }

            # Normalize to common structure
            $machines = @($items | ForEach-Object {
                $senseMachineId = _Nv $_.SenseMachineId $_.senseMachineId
                $machineId      = _Nv $_.MachineId $_.machineId
                [PSCustomObject]@{
                    id               = _Nv $machineId $senseMachineId
                    computerDnsName  = _Nv (_Nv $_.ComputerDnsName $_.computerDnsName) (_Nv $_.DeviceName $_.deviceName)
                    osPlatform       = _Nv (_Nv $_.OsPlatform $_.osPlatform) ''
                    healthStatus     = _Nv (_Nv $_.HealthStatus $_.healthStatus) (_Nv $_.OnboardingStatus $_.onboardingStatus)
                    lastSeen         = _Nv $_.LastSeen $_.lastSeen
                    _senseMachineId  = $senseMachineId
                    _machineId       = $machineId
                }
            })
        } catch {
            throw "Failed to fetch machines (internal): $($_.Exception.Message)`nEnsure XDRInternals is connected."
        }
    } else {
        # Official API
        try {
            $hdrs    = Get-OfficialHeaders
            $baseUrl = Get-OfficialBaseUrl
            $odata   = '$filter=isExcluded eq false&$orderby=lastSeen desc&$top=100'
            if ($Filter) { $odata = '$filter=' + $Filter + '&$orderby=lastSeen desc&$top=100' }
            $resp = Invoke-MDERequest -Uri "$baseUrl/machines?$odata" -Headers $hdrs
            $machines = @($resp.value)
        } catch {
            throw "Failed to fetch machines (official): $($_.Exception.Message)`nCheck Machine.Read permission."
        }
    }

    $script:Mach_Cache       = $machines
    $script:Mach_CacheExpiry = (Get-Date).AddMinutes(5)
    return $machines
}
#endregion

#region -- Public: Show-MDEMachines -----------------------------------------------
function Show-MDEMachines {
    <#
    .SYNOPSIS Display numbered table of machines.
    #>
    param([switch]$Force)

    $machines = Get-MDEMachines -Force:$Force
    if (-not $machines -or $machines.Count -eq 0) {
        Write-Host "[Machines] No machines found." -ForegroundColor Yellow
        return $null
    }

    Write-Host ""
    Write-Host "  #   Machine Name             OS              Status      Last Seen" -ForegroundColor Cyan
    Write-Host "  --  -----------------------  --------------  ----------  --------------------" -ForegroundColor DarkGray

    $i = 1
    foreach ($m in $machines) {
        $dnsName  = _Nv $m.computerDnsName $m.id
        $name     = $dnsName.PadRight(24).Substring(0,24)
        $os       = (_Mach_ShortOs $m.osPlatform).PadRight(15).Substring(0,15)
        $hStatus  = _Nv $m.healthStatus '?'
        $status   = $hStatus.PadRight(11).Substring(0,11)
        $seen     = 'unknown'
        if ($m.lastSeen) {
            try { $seen = ([datetime]$m.lastSeen).ToString('yyyy-MM-dd HH:mm') } catch { $seen = "$($m.lastSeen)" }
        }
        $color = if ($hStatus -match 'Active|Online') { 'White' } else { 'DarkGray' }
        $idx   = "  $($i.ToString().PadLeft(2))  "
        Write-Host "$idx$name $os $status $seen" -ForegroundColor $color
        $i++
    }
    Write-Host ""
    return $machines
}
#endregion

#region -- Public: Select-MDEMachine ----------------------------------------------
function Select-MDEMachine {
    <#
    .SYNOPSIS Interactive machine picker. Handles both Official and Internal APIs.
    .PARAMETER Query Number, name substring, or ID prefix. Prompts if omitted.
    #>
    param([string]$Query)

    $machines = Show-MDEMachines
    if (-not $machines) { return $false }
    if (-not $Query) { $Query = Read-Host "  Select machine (number or name)" }

    $machine = $null

    # Try numeric selection
    if ($Query -match '^\d+$') {
        $idx = [int]$Query - 1
        if ($idx -ge 0 -and $idx -lt $machines.Count) { $machine = $machines[$idx] }
    }

    # Try name/ID substring match
    if (-not $machine) {
        $machine = $machines | Where-Object {
            $_.computerDnsName -like "*$Query*" -or $_.id -like "$Query*"
        } | Select-Object -First 1
    }

    if (-not $machine) {
        Write-Host "[Machines] No machine matching '$Query'." -ForegroundColor Red
        return $false
    }

    # Disconnect old session if switching machines (internal mode)
    if ($script:CurrentMachineId -and $script:CurrentMachineId -ne $machine.id) {
        _Mach_DisconnectOldSession
    }

    $script:CurrentMachineId   = $machine.id
    $script:CurrentMachineName = _Nv $machine.computerDnsName $machine.id
    $script:CurrentMachineOs   = _Nv $machine.osPlatform 'Windows'
    # Store SenseMachineId for internal API session creation (40-char hex)
    $script:CurrentDeviceId    = if ($machine._senseMachineId) { $machine._senseMachineId } else { $machine.id }

    $hStatus = _Nv $machine.healthStatus 'unknown'
    Write-Host "[Machines] Selected: $script:CurrentMachineName ($hStatus - $(_Mach_ShortOs $script:CurrentMachineOs))" -ForegroundColor Green
    return $true
}
#endregion

#region -- Public: Accessors ------------------------------------------------------
function Get-CurrentMachineId   { return $script:CurrentMachineId }
function Get-CurrentMachineName { return $script:CurrentMachineName }
function Get-CurrentMachineOs   { return $script:CurrentMachineOs }
function Get-CurrentDeviceId    { return $script:CurrentDeviceId }

function Test-MachineSelected {
    if (-not $script:CurrentMachineId) {
        Write-Host "[Error] No machine selected. Run 'machines' to pick one." -ForegroundColor Red
        return $false
    }
    return $true
}
#endregion

Export-ModuleMember -Function Get-MDEMachines, Show-MDEMachines, Select-MDEMachine, Get-CurrentMachineId, Get-CurrentMachineName, Get-CurrentMachineOs, Get-CurrentDeviceId, Test-MachineSelected
