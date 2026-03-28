#Requires -Version 7.0
<#
.SYNOPSIS
    Official MDE API authentication — OAuth2 client credentials, device code, delegated.
    Endpoint: api.securitycenter.microsoft.com / api.security.microsoft.com
#>

Set-StrictMode -Off

#region --- State ---
$script:OfficialToken        = $null
$script:OfficialTokenExpiry  = [datetime]::MinValue
$script:OfficialHeaders     = $null
$script:OfficialTenantId    = $null
$script:OfficialBaseUrl     = 'https://api.securitycenter.microsoft.com/api'
$script:OfficialScope       = 'https://api.securitycenter.microsoft.com/.default'
$script:OfficialTokenUrl    = $null   # set on connect
$script:OfficialRefreshParams = $null  # stored for silent token refresh
#endregion

#region --- Public: Connect-MDEOfficial ---
function Connect-MDEOfficial {
    <#
    .SYNOPSIS
        Authenticate to the official MDE API.
    .PARAMETER TenantId
        Azure AD tenant ID.
    .PARAMETER ClientId
        App registration client ID.
    .PARAMETER ClientSecret
        App registration client secret (client_credentials flow).
    .PARAMETER UseDeviceCode
        Use device code flow instead — no secret needed, user authenticates via browser.
    .PARAMETER Config
        Path to JSON config file (keys: tenantId, clientId, clientSecret).
    .EXAMPLE
        Connect-MDEOfficial -TenantId 'xxx' -ClientId 'yyy' -ClientSecret 'zzz'
        Connect-MDEOfficial -TenantId 'xxx' -ClientId 'yyy' -UseDeviceCode
        Connect-MDEOfficial -Config './config/shell-config.json'
    #>
    [CmdletBinding(DefaultParameterSetName='Secret')]
    param(
        [Parameter(ParameterSetName='Secret', Mandatory)][string]$TenantId,
        [Parameter(ParameterSetName='Secret', Mandatory)][string]$ClientId,
        [Parameter(ParameterSetName='Secret', Mandatory)][string]$ClientSecret,

        [Parameter(ParameterSetName='DeviceCode', Mandatory)][string]$TenantIdDC,
        [Parameter(ParameterSetName='DeviceCode', Mandatory)][string]$ClientIdDC,
        [Parameter(ParameterSetName='DeviceCode', Mandatory)][switch]$UseDeviceCode,

        [Parameter(ParameterSetName='Config',   Mandatory)][string]$Config
    )

    switch ($PSCmdlet.ParameterSetName) {
        'Config' {
            if (-not (Test-Path $Config)) { throw "Config file not found: $Config" }
            $cfg = Get-Content $Config -Raw | ConvertFrom-Json
            # Config nests official creds under the 'official' key
            $oc = if ($cfg.official) { $cfg.official } else { $cfg }
            if (-not $oc.tenantId -or -not $oc.clientId) {
                throw "Config missing required fields: official.tenantId, official.clientId"
            }
            if ($oc.useDeviceCode) {
                return Connect-MDEOfficial -TenantIdDC $oc.tenantId -ClientIdDC $oc.clientId -UseDeviceCode
            }
            if (-not $oc.clientSecret) {
                throw "Config missing official.clientSecret (or set official.useDeviceCode=true)"
            }
            return Connect-MDEOfficial -TenantId $oc.tenantId -ClientId $oc.clientId -ClientSecret $oc.clientSecret
        }
        'DeviceCode' {
            $script:OfficialTenantId = $TenantIdDC
            $script:OfficialTokenUrl = "https://login.microsoftonline.com/$TenantIdDC/oauth2/v2.0"
            _MDE_DeviceCodeFlow -ClientId $ClientIdDC
            # Device code uses delegated permissions — cannot silently refresh without user interaction
            Write-Host "[Auth] Note: Device code tokens expire in ~1 hour. You will need to re-authenticate." -ForegroundColor Yellow
            Write-Host "[Auth] For unattended operation, use client credentials (app registration with client secret)." -ForegroundColor Yellow
        }
        default {
            $script:OfficialTenantId = $TenantId
            $script:OfficialTokenUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0"
            $script:OfficialRefreshParams = @{ ClientId = $ClientId; ClientSecret = $ClientSecret }
            _MDE_ClientCredentialsFlow -ClientId $ClientId -ClientSecret $ClientSecret
        }
    }

    Write-Host "[Auth] Connected via Official API (tenant: $script:OfficialTenantId)" -ForegroundColor Green
}
#endregion

#region --- Internal: Client Credentials ---
function _MDE_ClientCredentialsFlow {
    param([string]$ClientId, [string]$ClientSecret)

    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $ClientId
        client_secret = $ClientSecret
        scope         = $script:OfficialScope
    }
    try {
        $tok = Invoke-RestMethod -Uri "$script:OfficialTokenUrl/token" -Method POST -Body $body -ContentType 'application/x-www-form-urlencoded'
        $expiresIn = if ($null -ne $tok.expires_in) { $tok.expires_in } else { 3600 }
        _MDE_SetToken -Token $tok.access_token -ExpiresIn $expiresIn
    } catch {
        throw "Client credentials auth failed: $($_.Exception.Message)"
    }
}
#endregion

#region --- Internal: Device Code Flow ---
function _MDE_DeviceCodeFlow {
    param([string]$ClientId)

    $dcBody = @{
        client_id = $ClientId
        scope     = $script:OfficialScope
    }
    try {
        $dc = Invoke-RestMethod -Uri "$script:OfficialTokenUrl/devicecode" -Method POST -Body $dcBody -ContentType 'application/x-www-form-urlencoded'
    } catch {
        throw "Device code request failed: $($_.Exception.Message)"
    }

    Write-Host ""
    Write-Host "[Auth] Device Code Flow" -ForegroundColor Cyan
    Write-Host "  Go to: $($dc.verification_uri)" -ForegroundColor Yellow
    Write-Host "  Enter: $($dc.user_code)" -ForegroundColor Yellow
    Write-Host "  Waiting for authentication..." -ForegroundColor Gray

    $pollInterval = if ($null -ne $dc.interval)    { [int]$dc.interval    } else { 5   }
    $dcExpiry     = if ($null -ne $dc.expires_in)  { [int]$dc.expires_in  } else { 900 }
    $expiry       = (Get-Date).AddSeconds($dcExpiry)

    $tokenBody = @{
        grant_type  = 'urn:ietf:params:oauth2:grant-type:device_code'
        client_id   = $ClientId
        device_code = $dc.device_code
    }

    while ((Get-Date) -lt $expiry) {
        Start-Sleep -Seconds $pollInterval
        try {
            $tok       = Invoke-RestMethod -Uri "$script:OfficialTokenUrl/token" -Method POST -Body $tokenBody -ContentType 'application/x-www-form-urlencoded'
            $expiresIn = if ($null -ne $tok.expires_in) { $tok.expires_in } else { 3600 }
            _MDE_SetToken -Token $tok.access_token -ExpiresIn $expiresIn
            return
        } catch {
            $errBody = $_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction SilentlyContinue
            $errCode = $errBody.error
            if ($errCode -eq 'authorization_pending') { continue }
            if ($errCode -eq 'slow_down') { $pollInterval += 5; continue }
            throw "Device code poll failed: $errCode — $($errBody.error_description)"
        }
    }
    throw "Device code flow timed out — user did not authenticate in time."
}
#endregion

#region --- Token Management ---
function _MDE_SetToken {
    param([string]$Token, [int]$ExpiresIn)
    $script:OfficialToken       = $Token
    $script:OfficialTokenExpiry = (Get-Date).AddSeconds($ExpiresIn - 60)   # 60s safety margin
    $script:OfficialHeaders     = @{ Authorization = "Bearer $Token"; 'Content-Type' = 'application/json' }
}

function Ensure-OfficialToken {
    <#
    .SYNOPSIS
        Ensure the official API token is valid; refresh silently if expired.
        Called automatically before every API request.
    #>
    if ($null -eq $script:OfficialToken) {
        throw "Not connected to Official API. Run Connect-MDEOfficial first."
    }
    if ((Get-Date) -gt $script:OfficialTokenExpiry) {
        Write-Verbose "[Auth] Official token expired — refreshing..."
        # Re-run the last flow: store params at connect time
        if ($null -ne $script:OfficialRefreshParams) {
            _MDE_ClientCredentialsFlow @script:OfficialRefreshParams
        } else {
            throw "Token expired and no refresh params stored. Re-run Connect-MDEOfficial."
        }
    }
}

function Get-OfficialHeaders {
    Ensure-OfficialToken
    return $script:OfficialHeaders
}

function Get-OfficialBaseUrl { return $script:OfficialBaseUrl }

function Test-OfficialConnected {
    return ($null -ne $script:OfficialToken -and (Get-Date) -lt $script:OfficialTokenExpiry)
}
#endregion
