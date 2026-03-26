#Requires -Version 7.0
<#
.SYNOPSIS
    MDE Library file management — list, upload, delete, auto-init executor stubs.
#>

Set-StrictMode -Off

$script:Lib_Cache       = $null
$script:Lib_CacheExpiry = [datetime]::MinValue

function _NL { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }

#region ── Public: Get-MDELibrary ────────────────────────────────────────────
function Get-MDELibrary {
    <#
    .SYNOPSIS List all MDE Library files. Cached 5 minutes.
    .PARAMETER Force Bypass cache.
    #>
    param([switch]$Force)

    if (-not $Force -and $script:Lib_Cache -and (Get-Date) -lt $script:Lib_CacheExpiry) {
        return $script:Lib_Cache
    }

    try {
        $resp  = Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/libraryfiles" -Headers (Get-OfficialHeaders)
        $files = $resp.value
    } catch {
        throw "Failed to fetch library: $($_.Exception.Message)`nCheck Library.Manage permission."
    }

    $script:Lib_Cache       = $files
    $script:Lib_CacheExpiry = (Get-Date).AddMinutes(5)
    return $files
}
#endregion

#region ── Public: Show-MDELibrary ───────────────────────────────────────────
function Show-MDELibrary {
    param([switch]$Force)

    $files = Get-MDELibrary -Force:$Force
    if (-not $files -or $files.Count -eq 0) {
        Write-Host "[Library] Empty." -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "  File Name                     SHA256 (short)  Params  Description" -ForegroundColor Cyan
    Write-Host "  ────────────────────────────  ──────────────  ──────  ──────────────────────────" -ForegroundColor DarkGray

    foreach ($f in $files) {
        $rawName = _NL $f.fileName ''
        $name    = $rawName.PadRight(30).Substring(0,30)
        $rawSha  = _NL $f.sha256 ''
        $sha     = $rawSha.Substring(0,[math]::Min(14, $rawSha.Length)).PadRight(14)
        $params  = if ($f.hasParameters) { 'Yes   ' } else { 'No    ' }
        $rawDesc = _NL $f.description ''
        $desc    = $rawDesc.Substring(0,[math]::Min(30, $rawDesc.Length))
        Write-Host "  $name  $sha  $params  $desc"
    }
    Write-Host ""
}
#endregion

#region ── Public: Add-MDELibraryFile ────────────────────────────────────────
function Add-MDELibraryFile {
    <#
    .SYNOPSIS Upload a file to the MDE Library.
    .PARAMETER Path             Local file path.
    .PARAMETER Description      Optional description.
    .PARAMETER HasParameters    Whether script accepts parameters. Default: true.
    .PARAMETER OverrideIfExists Replace if exists. Default: false.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Description    = 'MDE Shell upload',
        [bool]$HasParameters    = $true,
        [bool]$OverrideIfExists = $false
    )

    if (-not (Test-Path $Path)) { throw "File not found: $Path" }
    $fi = Get-Item $Path

    $form = @{
        file             = $fi
        Description      = $Description
        HasParameters    = $HasParameters.ToString().ToLower()
        OverrideIfExists = $OverrideIfExists.ToString().ToLower()
    }

    try {
        Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/libraryfiles" `
            -Method POST -Form $form -Headers (Get-OfficialHeaders) -IsLibraryUpload | Out-Null
        $script:Lib_Cache = $null
        Write-Host "[Library] Uploaded: $($fi.Name)" -ForegroundColor Green
        return $true
    } catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        if ($code -eq 409) {
            Write-Host "[Library] $($fi.Name) already exists (use -OverrideIfExists to replace)." -ForegroundColor Yellow
            return $false
        }
        throw "Upload failed: $($_.Exception.Message)"
    }
}
#endregion

#region ── Public: Remove-MDELibraryFile ─────────────────────────────────────
function Remove-MDELibraryFile {
    <#
    .SYNOPSIS Delete a file from the MDE Library.
    .PARAMETER FileName Exact file name.
    #>
    param([Parameter(Mandatory)][string]$FileName)

    try {
        Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/libraryfiles/$([uri]::EscapeDataString($FileName))" `
            -Method DELETE -Headers (Get-OfficialHeaders) | Out-Null
        $script:Lib_Cache = $null
        Write-Host "[Library] Deleted: $FileName" -ForegroundColor Green
    } catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        if ($code -eq 404) { Write-Host "[Library] $FileName not found." -ForegroundColor Yellow }
        else { throw "Delete failed: $($_.Exception.Message)" }
    }
}
#endregion

#region ── Public: Initialize-MDELibraryStubs ────────────────────────────────
function Initialize-MDELibraryStubs {
    <#
    .SYNOPSIS Auto-upload executor stubs if missing from library. Called on connect.
    .PARAMETER StubsDir Directory containing executor_b64.ps1 and executor_b64.sh.
    #>
    param([string]$StubsDir)

    $dir = if ($StubsDir) { $StubsDir } else { Join-Path (Split-Path $PSScriptRoot -Parent) '../stubs' }
    $dir = [System.IO.Path]::GetFullPath($dir)

    $required = @(
        @{ Name='executor_b64.ps1'; Params=$true; Desc='MDE Shell: Windows PS B64 executor' },
        @{ Name='executor_b64.sh';  Params=$true; Desc='MDE Shell: Linux/macOS bash B64 executor' },
        @{ Name='executor_raw.ps1'; Params=$true; Desc='MDE Shell: Windows PS raw executor' }
    )

    $existing = @{}
    try { (Get-MDELibrary -Force) | ForEach-Object { $existing[$_.fileName] = $true } } catch {}

    foreach ($stub in $required) {
        if ($existing[$stub.Name]) { Write-Verbose "[Library] Stub present: $($stub.Name)"; continue }
        $localPath = Join-Path $dir $stub.Name
        if (-not (Test-Path $localPath)) { Write-Verbose "[Library] Stub not found locally: $($stub.Name)"; continue }
        try { Add-MDELibraryFile -Path $localPath -Description $stub.Desc -HasParameters $stub.Params }
        catch { Write-Warning "[Library] Could not upload $($stub.Name): $($_.Exception.Message)" }
    }
}
#endregion

Export-ModuleMember -Function Get-MDELibrary, Show-MDELibrary, Add-MDELibraryFile, Remove-MDELibraryFile, Initialize-MDELibraryStubs
