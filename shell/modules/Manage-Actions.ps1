#Requires -Version 7.0
<#
.SYNOPSIS
    MDE machine action management — list pending, cancel, check status.
#>

Set-StrictMode -Off

function _NA { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }

#region ── Public: Get-MDEActions ────────────────────────────────────────────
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
        return $resp.value
    } catch {
        throw "Failed to fetch actions: $($_.Exception.Message)"
    }
}
#endregion

#region ── Public: Show-MDEActions ───────────────────────────────────────────
function Show-MDEActions {
    param([string]$MachineId, [string[]]$StatusFilter = @('InProgress','Pending'))

    try { $actions = Get-MDEActions -MachineId $MachineId -StatusFilter $StatusFilter }
    catch { Write-Host "[Actions] $_" -ForegroundColor Red; return }

    if (-not $actions -or $actions.Count -eq 0) {
        Write-Host "[Actions] No actions found." -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "  ID (short)  Type             Status       Created              Comment" -ForegroundColor Cyan
    Write-Host "  ──────────  ───────────────  ───────────  ───────────────────  ─────────────────" -ForegroundColor DarkGray

    foreach ($a in $actions) {
        $rawId   = _NA $a.id ''
        $id      = $rawId.Substring(0,[math]::Min(8, $rawId.Length)).PadRight(10)
        $type    = (_NA $a.type '').PadRight(16).Substring(0,16)
        $status  = (_NA $a.status '').PadRight(12).Substring(0,12)
        $created = if ($a.creationDateTimeUtc) { ([datetime]$a.creationDateTimeUtc).ToString('yyyy-MM-dd HH:mm') } else { '?' }
        $rawCmt  = _NA $a.requestorComment ''
        $comment = $rawCmt.Substring(0,[math]::Min(30, $rawCmt.Length))
        $color   = switch ($a.status) {
            'Succeeded' { 'Green'  }   'Failed'    { 'Red'     }
            'Cancelled' { 'DarkGray' } 'InProgress'{ 'Yellow'  }
            default     { 'White'  }
        }
        Write-Host "  $id  $type  $status  $created  $comment" -ForegroundColor $color
    }
    Write-Host ""
}
#endregion

#region ── Public: Stop-MDEAction ────────────────────────────────────────────
function Stop-MDEAction {
    <#
    .SYNOPSIS Cancel a pending/in-progress action.
    .PARAMETER ActionId Full or partial GUID (prefix match).
    #>
    param([Parameter(Mandatory)][string]$ActionId, [string]$MachineId)

    $mid  = if ($MachineId) { $MachineId } else { Get-CurrentMachineId }
    $hdrs = Get-OfficialHeaders
    $base = Get-OfficialBaseUrl

    if ($ActionId.Length -lt 36) {
        $actions = Get-MDEActions -MachineId $mid -StatusFilter @('InProgress','Pending')
        $match   = $actions | Where-Object { $_.id -like "$ActionId*" } | Select-Object -First 1
        if (-not $match) { Write-Host "[Actions] No active action matching '$ActionId'." -ForegroundColor Yellow; return }
        $ActionId = $match.id
    }

    try {
        Invoke-MDERequest -Uri "$base/machineactions/$ActionId/cancel" `
            -Method POST -Body '{"Comment":"Cancelled via MDE Shell"}' -Headers $hdrs | Out-Null
        Write-Host "[Actions] Cancelled: $($ActionId.Substring(0,8))..." -ForegroundColor Green
    } catch {
        throw "Cancel failed: $($_.Exception.Message)"
    }
}
#endregion

#region ── Public: Get-MDEActionStatus ───────────────────────────────────────
function Get-MDEActionStatus {
    param([Parameter(Mandatory)][string]$ActionId)
    try {
        return Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machineactions/$ActionId" -Headers (Get-OfficialHeaders)
    } catch { throw "Status fetch failed: $($_.Exception.Message)" }
}
#endregion

Export-ModuleMember -Function Get-MDEActions, Show-MDEActions, Stop-MDEAction, Get-MDEActionStatus
