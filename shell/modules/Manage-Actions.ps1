#Requires -Version 7.0
<#
.SYNOPSIS
    MDE machine action management -- list pending, cancel, check status.
    Dual-mode: Official API (/api/machineactions) and Internal API (/responseApiPortal/requests/).
#>

Set-StrictMode -Off

#region -- Private helpers --------------------------------------------------------
function _NA { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }

function _GetInternalParams {
    $mod = Get-Module XDRInternals -ErrorAction SilentlyContinue
    if (-not $mod) { throw "XDRInternals not loaded. Run auth first." }
    $sess = & $mod { $script:session }
    $hdrs = & $mod { $script:headers }
    if (-not $sess) { throw "No active portal session. Reconnect with: mode internal" }
    return @{ WebSession = $sess; Headers = $hdrs }
}
#endregion

#region -- Public: Get-MDEActions -------------------------------------------------
function Get-MDEActions {
    <#
    .SYNOPSIS List Live Response actions for the current machine.
    .PARAMETER MachineId    Target machine ID. Defaults to currently selected machine.
    .PARAMETER StatusFilter Statuses to filter. Default: InProgress, Pending. Pass 'All' for all.
    #>
    param(
        [string]$MachineId,
        [string[]]$StatusFilter = @('InProgress','Pending')
    )

    if ($script:ShellMode -eq 'internal') {
        # Internal API: /responseApiPortal/requests/latest
        $deviceId = if ($MachineId) { $MachineId } else { Get-CurrentDeviceId }
        if (-not $deviceId) { throw "No machine selected. Run 'machines' first." }

        try {
            $p   = _GetInternalParams
            $url = "https://security.microsoft.com/apiproxy/mtp/responseApiPortal/requests/latest?machineId=$([uri]::EscapeDataString($deviceId))&tenantIds="
            $raw = Invoke-RestMethod -Uri $url -Method GET -WebSession $p.WebSession -Headers $p.Headers

            # Response may be array or wrapped
            $items = $null
            if ($raw -is [array]) {
                $items = $raw
            } elseif ($raw.value) {
                $items = $raw.value
            } elseif ($raw.Results) {
                $items = $raw.Results
            } else {
                $items = @($raw)
            }

            # Normalize to common structure
            $actions = @($items | ForEach-Object {
                [PSCustomObject]@{
                    id        = _NA (_NA $_.request_guid $_.requestGuid) (_NA $_.id $_.Id)
                    type      = _NA (_NA $_.command_type $_.commandType) (_NA $_.type $_.Type)
                    status    = _NA (_NA $_.status $_.Status) '?'
                    createdAt = _NA (_NA $_.creation_time $_.creationTime) (_NA $_.creationDateTimeUtc '')
                    comment   = _NA (_NA $_.comment $_.Comment) (_NA $_.requestorComment '')
                }
            })

            # Apply status filter if not 'All'
            if ($StatusFilter -notcontains 'All') {
                $actions = @($actions | Where-Object {
                    $StatusFilter -contains $_.status
                })
            }

            return $actions
        } catch {
            throw "Failed to fetch actions (internal): $($_.Exception.Message)"
        }
    } else {
        # Official API
        $mid = if ($MachineId) { $MachineId } else { Get-CurrentMachineId }
        if (-not $mid) { throw "No machine selected. Run 'machines' first." }

        $hdrs    = Get-OfficialHeaders
        $baseUrl = Get-OfficialBaseUrl

        $filter = if ($StatusFilter -contains 'All') {
            "machineId eq '$mid'"
        } else {
            $statusClauses = $StatusFilter | ForEach-Object { "status eq '$_'" }
            "machineId eq '$mid' and ($($statusClauses -join ' or '))"
        }

        try {
            $resp = Invoke-MDERequest -Uri "$baseUrl/machineactions?`$filter=$filter&`$orderby=creationDateTimeUtc desc&`$top=20" -Headers $hdrs
            # Normalize official response to common structure for consistency
            $actions = @($resp.value | ForEach-Object {
                [PSCustomObject]@{
                    id        = _NA $_.id ''
                    type      = _NA $_.type ''
                    status    = _NA $_.status ''
                    createdAt = _NA $_.creationDateTimeUtc ''
                    comment   = _NA $_.requestorComment ''
                }
            })
            return $actions
        } catch {
            throw "Failed to fetch actions (official): $($_.Exception.Message)"
        }
    }
}
#endregion

#region -- Public: Show-MDEActions ------------------------------------------------
function Show-MDEActions {
    <#
    .SYNOPSIS Display actions in a colored table.
    #>
    param([string]$MachineId, [string[]]$StatusFilter = @('InProgress','Pending'))

    try { $actions = Get-MDEActions -MachineId $MachineId -StatusFilter $StatusFilter }
    catch { Write-Host "[Actions] $_" -ForegroundColor Red; return }

    if (-not $actions -or $actions.Count -eq 0) {
        Write-Host "[Actions] No actions found." -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "  ID (short)  Type             Status       Created              Comment" -ForegroundColor Cyan
    Write-Host "  ----------  ---------------  -----------  -------------------  -----------------" -ForegroundColor DarkGray

    foreach ($a in $actions) {
        $rawId   = _NA $a.id ''
        $idLen   = [math]::Min(8, $rawId.Length)
        $id      = $rawId.Substring(0, $idLen).PadRight(10)
        $type    = (_NA $a.type '').PadRight(16).Substring(0,16)
        $rawStat = _NA $a.status ''
        $status  = $rawStat.PadRight(12).Substring(0,12)

        $created = '?'
        $rawDate = _NA $a.createdAt ''
        if ($rawDate) {
            try { $created = ([datetime]$rawDate).ToString('yyyy-MM-dd HH:mm') } catch { $created = "$rawDate" }
        }

        $rawCmt  = _NA $a.comment ''
        $cmtLen  = [math]::Min(30, $rawCmt.Length)
        $comment = $rawCmt.Substring(0, $cmtLen)

        $color = switch ($rawStat) {
            'Succeeded'  { 'Green'    }
            'Failed'     { 'Red'      }
            'InProgress' { 'Yellow'   }
            'Cancelled'  { 'DarkGray' }
            'Pending'    { 'White'    }
            default      { 'White'    }
        }
        Write-Host "  $id  $type  $status  $created  $comment" -ForegroundColor $color
    }
    Write-Host ""
}
#endregion

#region -- Public: Stop-MDEAction -------------------------------------------------
function Stop-MDEAction {
    <#
    .SYNOPSIS Cancel a pending/in-progress action.
    .PARAMETER ActionId Full or partial GUID (prefix match).
    .PARAMETER Comment  Cancellation comment.
    #>
    param(
        [Parameter(Mandatory)][string]$ActionId,
        [string]$MachineId,
        [string]$Comment = 'Cancelled via MDE Shell'
    )

    if ($script:ShellMode -eq 'internal') {
        # Internal API: POST /responseApiPortal/requests/cancelbyid
        # Resolve partial ID first
        if ($ActionId.Length -lt 36) {
            $actions = Get-MDEActions -MachineId $MachineId -StatusFilter @('InProgress','Pending')
            $match   = $actions | Where-Object { $_.id -like "$ActionId*" } | Select-Object -First 1
            if (-not $match) {
                Write-Host "[Actions] No active action matching '$ActionId'." -ForegroundColor Yellow
                return
            }
            $ActionId = $match.id
        }

        try {
            $p = _GetInternalParams
            $encodedComment = [uri]::EscapeDataString($Comment)
            $cancelUrl = "https://security.microsoft.com/apiproxy/mtp/responseApiPortal/requests/cancelbyid?requestGuid=$ActionId&comment=$encodedComment"
            Invoke-RestMethod -Uri $cancelUrl -Method POST `
                -ContentType 'application/json' `
                -WebSession $p.WebSession -Headers $p.Headers | Out-Null

            $shortId = $ActionId.Substring(0, [math]::Min(8, $ActionId.Length))
            Write-Host "[Actions] Cancelled: ${shortId}..." -ForegroundColor Green
        } catch {
            throw "Cancel failed (internal): $($_.Exception.Message)"
        }
    } else {
        # Official API
        $mid  = if ($MachineId) { $MachineId } else { Get-CurrentMachineId }
        $hdrs = Get-OfficialHeaders
        $base = Get-OfficialBaseUrl

        # Resolve partial ID
        if ($ActionId.Length -lt 36) {
            $actions = Get-MDEActions -MachineId $mid -StatusFilter @('InProgress','Pending')
            $match   = $actions | Where-Object { $_.id -like "$ActionId*" } | Select-Object -First 1
            if (-not $match) {
                Write-Host "[Actions] No active action matching '$ActionId'." -ForegroundColor Yellow
                return
            }
            $ActionId = $match.id
        }

        try {
            $cancelBody = @{ Comment = $Comment } | ConvertTo-Json -Depth 5
            Invoke-MDERequest -Uri "$base/machineactions/$ActionId/cancel" `
                -Method POST -Body $cancelBody -Headers $hdrs | Out-Null

            $shortId = $ActionId.Substring(0, [math]::Min(8, $ActionId.Length))
            Write-Host "[Actions] Cancelled: ${shortId}..." -ForegroundColor Green
        } catch {
            throw "Cancel failed (official): $($_.Exception.Message)"
        }
    }
}
#endregion

#region -- Public: Get-MDEActionStatus --------------------------------------------
function Get-MDEActionStatus {
    <#
    .SYNOPSIS Get detailed status of a specific action. Official mode only.
    .PARAMETER ActionId Full GUID of the action.
    #>
    param([Parameter(Mandatory)][string]$ActionId)

    if ($script:ShellMode -eq 'internal') {
        Write-Host "[Actions] Action status detail is only available in official mode." -ForegroundColor Yellow
        return $null
    }

    try {
        return Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machineactions/$ActionId" -Headers (Get-OfficialHeaders)
    } catch {
        throw "Status fetch failed: $($_.Exception.Message)"
    }
}
#endregion

Export-ModuleMember -Function Get-MDEActions, Show-MDEActions, Stop-MDEAction, Get-MDEActionStatus
