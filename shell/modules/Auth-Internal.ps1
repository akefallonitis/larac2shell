#Requires -Version 7.0
<#
.SYNOPSIS
    Internal MDE portal API authentication (security.microsoft.com/apiproxy/mtp/).
    Wraps XDRInternals auth chain — all MFA/TOTP/passkey complexity hidden from caller.

    Session lifecycle (transparent to user):
      - XSRF token  : auto-refreshed by XDRInternals every 5 min (no user action needed)
      - sccauth     : portal session ~1hr — shell detects expiry and re-authenticates silently
                      if credentials+TOTP were stored; otherwise prompts user
      - LR session  : 30-min inactivity timeout — auto-reconnected silently

    Auth chain options (all end in the same portal session):
      Credentials+TOTP  -> Connect-XdrByCredential -> ESTSAUTH -> Connect-XdrByEstsCookie -> session
      ESTS cookie       -> Connect-XdrByEstsCookie -> session
      Software passkey  -> Connect-XdrBySoftwarePasskey -> session
      sccauth direct    -> Set-XdrConnectionSettings -> session
#>

Set-StrictMode -Off

#region -- State ------------------------------------------------------------------
$script:Int_Connected    = $false
$script:Int_AuthMethod   = $null     # 'Credential'|'Ests'|'Passkey'|'Direct'
$script:Int_ReauthParams = $null     # stored for silent re-auth
$script:Int_BaseUrl      = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi'
#endregion

#region -- Public: Connect-MDEInternal --------------------------------------------
function Connect-MDEInternal {
    <#
    .SYNOPSIS
        Connect to the MDE internal portal API.

    .PARAMETER Username
        UPN (user@contoso.com). Prompts if omitted.
    .PARAMETER Password
        SecureString password. Prompts if omitted.
    .PARAMETER TotpSecret
        Base32 TOTP secret for automatic MFA (from authenticator app QR code).
        When provided MFA is handled silently — no prompts.
    .PARAMETER EstsCookie
        ESTSAUTHPERSISTENT cookie from browser DevTools (alternative to credentials).
    .PARAMETER PasskeyPath
        Path to software passkey JSON file (FIDO2/WebAuthn EC key).
    .PARAMETER SccAuthCookie
        Direct sccauth cookie value (fastest path if already obtained).
    .PARAMETER TenantId
        Optional. Auto-fetched from portal if not provided.
    .PARAMETER XdrModulePath
        Path to XDRInternals.psm1. Auto-discovered if not specified.

    .EXAMPLE
        # Username+password with auto-TOTP (fully non-interactive)
        Connect-MDEInternal -Username admin@contoso.com -Password $pw -TotpSecret 'BASE32SECRET'

    .EXAMPLE
        # Prompt for credentials (TOTP handled automatically)
        Connect-MDEInternal -TotpSecret 'BASE32SECRET'

    .EXAMPLE
        # ESTS cookie from browser
        Connect-MDEInternal -EstsCookie 'ESTSAUTHPERSISTENT=...'

    .EXAMPLE
        # Software passkey
        Connect-MDEInternal -PasskeyPath './keys/passkey.json'
    #>
    [CmdletBinding(DefaultParameterSetName='Credential')]
    param(
        [Parameter(ParameterSetName='Credential')][string]$Username,
        [Parameter(ParameterSetName='Credential')][SecureString]$Password,
        [Parameter(ParameterSetName='Credential')][string]$TotpSecret,

        [Parameter(ParameterSetName='Ests',    Mandatory)][string]$EstsCookie,
        [Parameter(ParameterSetName='Passkey', Mandatory)][string]$PasskeyPath,
        [Parameter(ParameterSetName='Direct',  Mandatory)][string]$SccAuthCookie,

        [string]$TenantId,
        [string]$XdrModulePath
    )

    # Load XDRInternals module
    _Int_LoadXdr -Hint $XdrModulePath

    $extraParams = @{}
    if ($TenantId) { $extraParams['TenantId'] = $TenantId }

    switch ($PSCmdlet.ParameterSetName) {
        'Credential' {
            # Prompt for missing credentials interactively
            if (-not $Username) { $Username = Read-Host 'Username (UPN)' }
            if (-not $Password) { $Password = Read-Host 'Password' -AsSecureString }

            $credParams = @{ Username = $Username; Password = $Password }
            if ($TotpSecret) { $credParams['TotpSecret'] = $TotpSecret }
            if ($TenantId)   { $credParams['TenantId']   = $TenantId }

            $mfaLabel = if ($TotpSecret) { ' + TOTP' } else { '' }
            Write-Host "[Auth] Authenticating with credentials${mfaLabel}..." -ForegroundColor Cyan
            Connect-XdrByCredential @credParams

            $script:Int_AuthMethod   = 'Credential'
            # Store for silent re-auth on session expiry
            $script:Int_ReauthParams = $credParams
        }

        'Ests' {
            Write-Host "[Auth] Connecting via ESTS cookie..." -ForegroundColor Cyan
            Connect-XdrByEstsCookie -EstsAuthCookieValue $EstsCookie @extraParams
            $script:Int_AuthMethod   = 'Ests'
            $script:Int_ReauthParams = $null   # cannot re-auth from cookie alone
        }

        'Passkey' {
            Write-Host "[Auth] Connecting via Software Passkey: $PasskeyPath" -ForegroundColor Cyan
            Connect-XdrBySoftwarePasskey -KeyFilePath $PasskeyPath @extraParams
            $script:Int_AuthMethod   = 'Passkey'
            $script:Int_ReauthParams = @{ KeyFilePath = $PasskeyPath }
            foreach ($k in $extraParams.Keys) { $script:Int_ReauthParams[$k] = $extraParams[$k] }
        }

        'Direct' {
            Write-Host "[Auth] Connecting via sccauth cookie..." -ForegroundColor Cyan
            Set-XdrConnectionSettings -sccauth $SccAuthCookie @extraParams
            $script:Int_AuthMethod   = 'Direct'
            $script:Int_ReauthParams = $null
        }
    }

    $script:Int_Connected = $true
    Write-Host "[Auth] Connected via Internal API ($($script:Int_AuthMethod))" -ForegroundColor Green
}
#endregion

#region -- Public: Ensure-InternalSession -----------------------------------------
function Ensure-InternalSession {
    <#
    .SYNOPSIS
        Verify the portal session is live. Called automatically before every internal API call.
        On 401/expiry: callers catch the error and invoke Invoke-InternalReauth.
    #>
    if (-not $script:Int_Connected) {
        throw "Not connected to Internal API.`nRun: Connect-MDEInternal -TotpSecret <secret>  (or -EstsCookie / -PasskeyPath)"
    }
    # XSRF is auto-refreshed by XDRInternals — nothing to do here
    # sccauth expiry is detected by callers catching 401 and calling Invoke-InternalReauth
}

function Invoke-InternalReauth {
    <#
    .SYNOPSIS
        Called when a portal API call returns 401 (sccauth expired).
        Silently re-authenticates if params are stored, otherwise prompts user.
    .OUTPUTS
        [bool] $true if re-auth succeeded, $false if user must manually reconnect.
    #>
    if ($script:Int_ReauthParams -and ($script:Int_AuthMethod -eq 'Credential' -or $script:Int_AuthMethod -eq 'Passkey')) {
        Write-Host "[Auth] Session expired -- re-authenticating silently..." -ForegroundColor Yellow
        try {
            switch ($script:Int_AuthMethod) {
                'Credential' { Connect-XdrByCredential @script:Int_ReauthParams }
                'Passkey'    { Connect-XdrBySoftwarePasskey @script:Int_ReauthParams }
            }
            Write-Host "[Auth] Re-authenticated successfully." -ForegroundColor Green
            return $true
        } catch {
            Write-Host "[Auth] Silent re-auth failed: $($_.Exception.Message)" -ForegroundColor Red
            $script:Int_Connected = $false
            return $false
        }
    } else {
        Write-Host ""
        Write-Host "[Auth] Portal session expired (sccauth)." -ForegroundColor Red
        Write-Host "       Re-connect with one of:" -ForegroundColor Yellow
        Write-Host "         connect -internal -TotpSecret <secret>" -ForegroundColor Cyan
        Write-Host "         connect -internal -EstsCookie <cookie>" -ForegroundColor Cyan
        Write-Host "         connect -internal -PasskeyPath <path>" -ForegroundColor Cyan
        $script:Int_Connected = $false
        return $false
    }
}
#endregion

#region -- Public: Accessors ------------------------------------------------------
function Get-InternalRequestParams {
    <#
    .SYNOPSIS
        Returns @{ WebSession; Headers; BaseUrl } for Invoke-RestMethod calls.
        Always pulls live values from XDRInternals module scope (handles XSRF refresh).
    #>
    Ensure-InternalSession

    $mod = Get-Module XDRInternals -ErrorAction SilentlyContinue
    if (-not $mod) { throw "XDRInternals module is not loaded. Re-run Connect-MDEInternal." }

    $sess = & $mod { $script:session }
    $hdrs = & $mod { $script:headers }

    if (-not $sess) { throw "XDRInternals session object is missing. Re-run Connect-MDEInternal." }

    return @{
        WebSession = $sess
        Headers    = $hdrs
        BaseUrl    = $script:Int_BaseUrl
    }
}

function Test-InternalConnected { return $script:Int_Connected }
function Get-InternalBaseUrl    { return $script:Int_BaseUrl }
#endregion

#region -- Private: XDRInternals module loader ------------------------------------
function _Int_LoadXdr {
    param([string]$Hint)

    if (Get-Module XDRInternals -ErrorAction SilentlyContinue) { return }   # already loaded

    $modPath = $null

    # 1. Explicit hint path
    if ($Hint -and (Test-Path $Hint)) { $modPath = $Hint }

    # 2. Well-known relative paths from this module directory
    if (-not $modPath) {
        $here = $PSScriptRoot
        $candidates = @(
            (Join-Path $here '../../../xdrinternals/repo/XDRInternals/XDRInternals.psm1'),
            (Join-Path $here '../../xdrinternals/XDRInternals.psm1'),
            (Join-Path $here '../xdrinternals/XDRInternals.psm1')
        )
        foreach ($c in $candidates) {
            $r = [System.IO.Path]::GetFullPath($c)
            if (Test-Path $r) { $modPath = $r; break }
        }
    }

    # 3. PSModulePath fallback
    if (-not $modPath) {
        $found = Get-Module -ListAvailable XDRInternals -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $modPath = $found.Path }
    }

    if (-not $modPath) {
        throw @"
XDRInternals module not found.
Options:
  1. Pass -XdrModulePath 'C:\path\to\XDRInternals.psm1'
  2. Clone https://github.com/MSCloudInternals/XDRInternals next to this repo
  3. Install-Module XDRInternals (if published to PSGallery)
"@
    }

    Import-Module $modPath -Force -ErrorAction Stop
    Write-Verbose "[Auth] Loaded XDRInternals from $modPath"
}
#endregion

Export-ModuleMember -Function Connect-MDEInternal, Ensure-InternalSession, Invoke-InternalReauth, Get-InternalRequestParams, Test-InternalConnected, Get-InternalBaseUrl
