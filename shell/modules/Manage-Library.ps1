#Requires -Version 7.0
<#
.SYNOPSIS
    MDE Library file management -- list, upload, delete, auto-init executor stubs.
    Dual-mode: Official API (/api/libraryfiles) and Internal API (/liveResponseApi/library/).
#>

Set-StrictMode -Off

#region -- State ------------------------------------------------------------------
$script:Lib_Cache       = $null
$script:Lib_CacheExpiry = [datetime]::MinValue
#endregion

#region -- Private helpers --------------------------------------------------------
function _NL { param($V,$D) if ($null -ne $V -and "$V" -ne '') { $V } else { $D } }

function _GetInternalParams {
    $mod = Get-Module XDRInternals -ErrorAction SilentlyContinue
    if (-not $mod) { throw "XDRInternals not loaded. Run auth first." }
    $sess = & $mod { $script:session }
    $hdrs = & $mod { $script:headers }
    if (-not $sess) { throw "No active portal session. Reconnect with: mode internal" }
    return @{ WebSession = $sess; Headers = $hdrs }
}

function _Build-InternalMultipartBody {
    <#
    .SYNOPSIS Build a byte-array multipart body for internal API library upload.
    .DESCRIPTION
        The internal portal API expects multipart/form-data with two parts:
          - file[] : the binary file content (application/octet-stream)
          - file_fields : JSON metadata string
        Returns @{ Body = [byte[]]; ContentType = 'multipart/form-data; boundary=...' }
    #>
    param(
        [string]$FilePath,
        [string]$FileName,
        [string]$Description,
        [bool]$HasParameters,
        [string]$ParametersDescription,
        [bool]$OverrideIfExists
    )

    $boundary = [System.Guid]::NewGuid().ToString()
    $CRLF = "`r`n"
    $enc = [System.Text.Encoding]::UTF8

    # Read file bytes
    $fileBytes = [System.IO.File]::ReadAllBytes($FilePath)

    # Build file_fields JSON
    $fieldsObj = @{
        description           = $Description
        has_parameters        = $HasParameters
        parameters_description = $ParametersDescription
        override_if_exists    = $OverrideIfExists
    }
    $fieldsJson = $fieldsObj | ConvertTo-Json -Depth 5 -Compress

    # Assemble multipart body as byte array
    $parts = [System.Collections.Generic.List[byte[]]]::new()

    # Part 1: file[]
    $fileHeader = "--$boundary${CRLF}Content-Disposition: form-data; name=`"file[]`"; filename=`"$FileName`"${CRLF}Content-Type: application/octet-stream${CRLF}${CRLF}"
    $parts.Add($enc.GetBytes($fileHeader))
    $parts.Add($fileBytes)
    $parts.Add($enc.GetBytes($CRLF))

    # Part 2: file_fields
    $fieldsHeader = "--$boundary${CRLF}Content-Disposition: form-data; name=`"file_fields`"${CRLF}Content-Type: application/json${CRLF}${CRLF}"
    $parts.Add($enc.GetBytes($fieldsHeader))
    $parts.Add($enc.GetBytes($fieldsJson))
    $parts.Add($enc.GetBytes($CRLF))

    # Closing boundary
    $parts.Add($enc.GetBytes("--$boundary--${CRLF}"))

    # Concatenate all byte arrays
    $totalLen = 0
    foreach ($p in $parts) { $totalLen += $p.Length }
    $body = [byte[]]::new($totalLen)
    $offset = 0
    foreach ($p in $parts) {
        [System.Array]::Copy($p, 0, $body, $offset, $p.Length)
        $offset += $p.Length
    }

    return @{
        Body        = $body
        ContentType = "multipart/form-data; boundary=$boundary"
    }
}
#endregion

#region -- Public: Get-MDELibrary -------------------------------------------------
function Get-MDELibrary {
    <#
    .SYNOPSIS List all MDE Library files. Cached 5 minutes.
    .PARAMETER Force Bypass cache.
    #>
    param([switch]$Force)

    if (-not $Force -and $script:Lib_Cache -and (Get-Date) -lt $script:Lib_CacheExpiry) {
        return $script:Lib_Cache
    }

    $files = $null

    if ($script:ShellMode -eq 'internal') {
        # Internal API
        try {
            $p   = _GetInternalParams
            $url = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi/library/get_files?useV3Api=true'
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

            # Normalize field names to match official API format
            $files = @($items | ForEach-Object {
                [PSCustomObject]@{
                    fileName       = _NL (_NL $_.file_name $_.fileName) ''
                    sha256         = _NL (_NL $_.sha256 $_.SHA256) ''
                    hasParameters  = if ($null -ne $_.has_parameters) { $_.has_parameters } elseif ($null -ne $_.hasParameters) { $_.hasParameters } else { $false }
                    description    = _NL (_NL $_.description $_.Description) ''
                    createdBy      = _NL $_.created_by ''
                    lastUpdatedTime = _NL (_NL $_.last_updated_time $_.lastUpdatedTime) ''
                    _raw           = $_   # keep raw for delete operations
                }
            })
        } catch {
            throw "Failed to fetch library (internal): $($_.Exception.Message)"
        }
    } else {
        # Official API
        try {
            $resp  = Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/libraryfiles" -Headers (Get-OfficialHeaders)
            $files = @($resp.value)
        } catch {
            throw "Failed to fetch library (official): $($_.Exception.Message)`nCheck Library.Manage permission."
        }
    }

    $script:Lib_Cache       = $files
    $script:Lib_CacheExpiry = (Get-Date).AddMinutes(5)
    return $files
}
#endregion

#region -- Public: Show-MDELibrary ------------------------------------------------
function Show-MDELibrary {
    <#
    .SYNOPSIS Display library files in a formatted table.
    #>
    param([switch]$Force)

    $files = Get-MDELibrary -Force:$Force
    if (-not $files -or $files.Count -eq 0) {
        Write-Host "[Library] Empty." -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "  File Name                     SHA256 (short)  Params  Description" -ForegroundColor Cyan
    Write-Host "  ----------------------------  --------------  ------  --------------------------" -ForegroundColor DarkGray

    foreach ($f in $files) {
        $rawName = _NL $f.fileName ''
        $name    = $rawName.PadRight(30).Substring(0,30)
        $rawSha  = _NL $f.sha256 ''
        $shaLen  = [math]::Min(14, $rawSha.Length)
        $sha     = $rawSha.Substring(0, $shaLen).PadRight(14)
        $params  = if ($f.hasParameters) { 'Yes   ' } else { 'No    ' }
        $rawDesc = _NL $f.description ''
        $descLen = [math]::Min(30, $rawDesc.Length)
        $desc    = $rawDesc.Substring(0, $descLen)
        Write-Host "  $name  $sha  $params  $desc"
    }
    Write-Host ""
}
#endregion

#region -- Public: Add-MDELibraryFile ---------------------------------------------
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
        [string]$Description         = 'MDE Shell upload',
        [bool]$HasParameters         = $true,
        [bool]$OverrideIfExists      = $false,
        [string]$ParametersDescription = ''
    )

    if (-not (Test-Path $Path)) { throw "File not found: $Path" }
    $fi = Get-Item $Path

    if ($script:ShellMode -eq 'internal') {
        # Internal API: multipart byte-array upload
        try {
            $p = _GetInternalParams
            $mp = _Build-InternalMultipartBody `
                -FilePath $fi.FullName `
                -FileName $fi.Name `
                -Description $Description `
                -HasParameters $HasParameters `
                -ParametersDescription $ParametersDescription `
                -OverrideIfExists $OverrideIfExists

            $uploadUrl = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi/library/upload_file?useV3Api=true'
            Invoke-RestMethod -Uri $uploadUrl -Method POST `
                -Body $mp.Body -ContentType $mp.ContentType `
                -WebSession $p.WebSession -Headers $p.Headers | Out-Null

            $script:Lib_Cache = $null
            Write-Host "[Library] Uploaded: $($fi.Name)" -ForegroundColor Green
            return $true
        } catch {
            $httpCode = 0
            try { $httpCode = [int]$_.Exception.Response.StatusCode } catch {}
            if ($httpCode -eq 409) {
                Write-Host "[Library] $($fi.Name) already exists (use -OverrideIfExists to replace)." -ForegroundColor Yellow
                return $false
            }
            throw "Upload failed (internal): $($_.Exception.Message)"
        }
    } else {
        # Official API: multipart via Invoke-MDERequest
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
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($code -eq 409) {
                Write-Host "[Library] $($fi.Name) already exists (use -OverrideIfExists to replace)." -ForegroundColor Yellow
                return $false
            }
            throw "Upload failed (official): $($_.Exception.Message)"
        }
    }
}
#endregion

#region -- Public: Remove-MDELibraryFile ------------------------------------------
function Remove-MDELibraryFile {
    <#
    .SYNOPSIS Delete a file from the MDE Library.
    .PARAMETER FileName Exact file name.
    #>
    param([Parameter(Mandatory)][string]$FileName)

    if ($script:ShellMode -eq 'internal') {
        # Internal API: need last_updated_time from listing, then DELETE with JSON body
        try {
            $files = Get-MDELibrary -Force
            $target = $files | Where-Object { $_.fileName -eq $FileName } | Select-Object -First 1

            if (-not $target) {
                Write-Host "[Library] $FileName not found." -ForegroundColor Yellow
                return
            }

            $lastUpdated = _NL $target.lastUpdatedTime ''
            # If we kept the raw object, try to get last_updated_time from it
            if (-not $lastUpdated -and $target._raw) {
                $lastUpdated = _NL $target._raw.last_updated_time ''
            }

            $p = _GetInternalParams
            $deleteUrl = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi/library/delete_file?useV3Api=true'
            $deleteBody = @{
                file_id           = $null
                last_updated_time = $lastUpdated
                file_name         = $FileName
            } | ConvertTo-Json -Depth 5

            Invoke-RestMethod -Uri $deleteUrl -Method DELETE -Body $deleteBody `
                -ContentType 'application/json' -WebSession $p.WebSession -Headers $p.Headers | Out-Null

            $script:Lib_Cache = $null
            Write-Host "[Library] Deleted: $FileName" -ForegroundColor Green
        } catch {
            $httpCode = 0
            try { $httpCode = [int]$_.Exception.Response.StatusCode } catch {}
            if ($httpCode -eq 404) {
                Write-Host "[Library] $FileName not found." -ForegroundColor Yellow
            } else {
                throw "Delete failed (internal): $($_.Exception.Message)"
            }
        }
    } else {
        # Official API
        try {
            Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/libraryfiles/$([uri]::EscapeDataString($FileName))" `
                -Method DELETE -Headers (Get-OfficialHeaders) | Out-Null
            $script:Lib_Cache = $null
            Write-Host "[Library] Deleted: $FileName" -ForegroundColor Green
        } catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($code -eq 404) { Write-Host "[Library] $FileName not found." -ForegroundColor Yellow }
            else { throw "Delete failed (official): $($_.Exception.Message)" }
        }
    }
}
#endregion

#region -- Public: Initialize-MDELibraryStubs -------------------------------------
function Initialize-MDELibraryStubs {
    <#
    .SYNOPSIS Auto-upload executor stubs if missing from library. Called on connect.
    .PARAMETER StubsDir Directory containing executor_b64.ps1 and executor_b64.sh.
    #>
    param([string]$StubsDir)

    # $PSScriptRoot = shell/modules/ → parent = shell/ → parent = repo root → stubs/
    $dir = if ($StubsDir) { $StubsDir } else { Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'stubs' }
    $dir = [System.IO.Path]::GetFullPath($dir)

    $required = @(
        @{ Name='executor_b64.ps1'; Params=$true;  Desc='MDE Shell: Windows PS B64 executor' },
        @{ Name='executor_b64.sh';  Params=$true;  Desc='MDE Shell: Linux/macOS bash B64 executor' },
        @{ Name='executor_raw.ps1'; Params=$true;  Desc='MDE Shell: Windows PS raw executor' }
    )

    Write-Host "[Library] Checking stubs..." -ForegroundColor DarkGray

    $existing = @{}
    try {
        $libFiles = Get-MDELibrary -Force
        if ($libFiles) {
            foreach ($f in $libFiles) { $existing[$f.fileName] = $true }
        }
    } catch {
        Write-Warning "[Library] Could not list library files: $($_.Exception.Message)"
        return
    }

    foreach ($stub in $required) {
        if ($existing[$stub.Name]) {
            Write-Host "[Library] $($stub.Name) already present." -ForegroundColor DarkGray
            continue
        }
        $localPath = Join-Path $dir $stub.Name
        if (-not (Test-Path $localPath)) {
            Write-Verbose "[Library] Stub not found locally: $localPath"
            continue
        }
        Write-Host "[Library] Uploading $($stub.Name)..." -ForegroundColor Cyan
        try {
            Add-MDELibraryFile -Path $localPath -Description $stub.Desc -HasParameters $stub.Params
        } catch {
            Write-Warning "[Library] Could not upload $($stub.Name): $($_.Exception.Message)"
        }
    }
}
#endregion

Export-ModuleMember -Function Get-MDELibrary, Show-MDELibrary, Add-MDELibraryFile, Remove-MDELibraryFile, Initialize-MDELibraryStubs
