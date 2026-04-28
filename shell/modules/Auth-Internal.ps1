#Requires -Version 7.0
<#
.SYNOPSIS
    Internal MDE portal API authentication (security.microsoft.com/apiproxy/mtp/).
    Fully self-contained â€” no XDRInternals dependency.
    Auth flows ported from XDRInternals (Fabian Bader & Nathan McNulty).

    Session lifecycle (transparent to user):
      - XSRF token  : auto-refreshed every 4 min via _Int_RefreshXsrf
      - sccauth     : portal session ~1hr â€” shell detects expiry and re-authenticates silently
                      if credentials+TOTP were stored; otherwise prompts user
      - LR session  : 30-min inactivity timeout â€” auto-reconnected silently

    Auth chain options (all end in the same portal session):
      Credentials+TOTP  -> _Int_ConnectByCredential -> ESTSAUTH -> _Int_ConnectByEstsCookie -> session
      ESTS cookie       -> _Int_ConnectByEstsCookie -> session
      Software passkey  -> _Int_ConnectByPasskey -> ESTSAUTH -> _Int_ConnectByEstsCookie -> session
      Temporary Access Pass -> _Int_ConnectByTap -> ESTSAUTH -> _Int_ConnectByEstsCookie -> session
      sccauth direct    -> _Int_SetConnectionSettings -> session

    Crypto helpers required from Auth-Crypto.ps1 (loaded before this file):
      _Int_ComputeTotp, _Int_ToBase64Url, _Int_FromBase64Url, _Int_UuidToBase64Url,
      _Int_IeeeToDer, _Int_NormalizePem, _Int_MakeAuthData, _Int_SignPasskey, _Int_GetKvToken
#>

Set-StrictMode -Off

#region -- State ------------------------------------------------------------------
$script:Int_Session      = $null   # [WebRequestSession] with cookies
$script:Int_Headers      = @{}     # X-XSRF-TOKEN, x-tid, tenant-id
$script:Int_TenantId     = $null
$script:Int_XsrfExpiry   = [datetime]::MinValue  # 4-min TTL
$script:Int_Connected    = $false
$script:Int_AuthMethod   = $null   # 'Credential'|'Ests'|'Passkey'|'Direct'|'Tap'
$script:Int_ReauthParams = $null   # stored for silent re-auth on sccauth expiry
$script:Int_BaseUrl      = 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi'
# Browser-compatible UA to avoid Conditional Access blocks (aligned with XDRInternals Get-XdrDefaultUserAgent)
$script:Int_UserAgent    = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36 Edg/142.0.0.0'
#endregion

#region -- Private: Resolve TenantId from username (OpenID discovery) ----------------
function _Int_ResolveTenantId {
    <#
    .SYNOPSIS
        Auto-resolve Entra tenant ID from a username via OpenID discovery.
        Pattern from XDRInternals Resolve-XdrTenantIdFromUsername.
        Falls back gracefully — returns $null if resolution fails.
    #>
    param([Parameter(Mandatory)][string]$Username)

    $parts = $Username -split '@', 2
    if ($parts.Count -lt 2 -or -not $parts[1]) { return $null }
    $domain = $parts[1]

    # Try user realm discovery to get the authoritative domain
    $discoveryDomain = $domain
    try {
        $realmUri = "https://login.microsoftonline.com/common/userrealm/?user=$([uri]::EscapeDataString($Username))&api-version=2.1"
        $realm = Invoke-RestMethod -Uri $realmUri -Method Get -Headers @{ 'User-Agent' = $script:Int_UserAgent } -ErrorAction Stop -Verbose:$false
        if ($realm -and $realm.DomainName) { $discoveryDomain = "$($realm.DomainName)" }
    } catch {
        Write-Verbose "[Auth] User realm discovery failed for $Username, using domain from UPN."
    }

    # Query OpenID configuration for tenant GUID
    try {
        $oidcUri = "https://login.microsoftonline.com/$([uri]::EscapeDataString($discoveryDomain))/v2.0/.well-known/openid-configuration"
        $oidc = Invoke-RestMethod -Uri $oidcUri -Method Get -Headers @{ 'User-Agent' = $script:Int_UserAgent } -ErrorAction Stop -Verbose:$false
        foreach ($val in @($oidc.issuer, $oidc.authorization_endpoint, $oidc.token_endpoint)) {
            if ($val -match 'https://login\.microsoftonline\.com/([0-9a-fA-F-]{36})') {
                Write-Verbose "[Auth] Resolved tenant ID $($Matches[1]) from username $Username"
                return $Matches[1]
            }
        }
    } catch {
        Write-Verbose "[Auth] OpenID discovery failed for $discoveryDomain."
    }

    return $null
}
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
        When provided MFA is handled silently â€” no prompts.
    .PARAMETER MfaMethod
        Preferred MFA method: PhoneAppOTP, PhoneAppNotification, OneWaySMS.
        If not specified, auto-selects: PhoneAppOTP when TotpSecret is provided.
    .PARAMETER EstsCookie
        ESTSAUTHPERSISTENT cookie from browser DevTools (alternative to credentials).
    .PARAMETER PasskeyPath
        Path to software passkey JSON file (FIDO2/WebAuthn EC key).
    .PARAMETER KeyVaultTenantId
        Azure AD tenant for Key Vault token (passkey mode only).
    .PARAMETER KeyVaultClientId
        User-assigned managed identity client ID for Key Vault (passkey mode only).
    .PARAMETER SccAuthCookie
        Direct sccauth cookie value (fastest path if already obtained).
    .PARAMETER TapUsername
        UPN for Temporary Access Pass authentication (break-glass / onboarding).
    .PARAMETER TapCode
        SecureString containing the TAP code issued by an admin.
    .PARAMETER TenantId
        Optional. Auto-fetched from portal if not provided.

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

    .EXAMPLE
        # Temporary Access Pass (break-glass / onboarding)
        $tap = Read-Host 'TAP Code' -AsSecureString
        Connect-MDEInternal -TapUsername admin@contoso.com -TapCode $tap
    #>
    [CmdletBinding(DefaultParameterSetName='Credential')]
    param(
        [Parameter(ParameterSetName='Credential')][string]$Username,
        [Parameter(ParameterSetName='Credential')][SecureString]$Password,
        [Parameter(ParameterSetName='Credential')][string]$TotpSecret,
        [Parameter(ParameterSetName='Credential')]
        [ValidateSet('PhoneAppOTP', 'PhoneAppNotification', 'OneWaySMS')]
        [string]$MfaMethod,

        [Parameter(ParameterSetName='Ests',    Mandatory)][string]$EstsCookie,

        [Parameter(ParameterSetName='Passkey', Mandatory)][string]$PasskeyPath,
        [Parameter(ParameterSetName='Passkey')][string]$KeyVaultTenantId,
        [Parameter(ParameterSetName='Passkey')][string]$KeyVaultClientId,

        [Parameter(ParameterSetName='Direct',  Mandatory)][string]$SccAuthCookie,
        [Parameter(ParameterSetName='Direct')][string]$XsrfToken,

        [Parameter(ParameterSetName='Tap', Mandatory)][string]$TapUsername,
        [Parameter(ParameterSetName='Tap', Mandatory)][SecureString]$TapCode,

        [string]$TenantId
    )

    # Auto-resolve TenantId from username if not provided (OpenID discovery, XDRInternals pattern)
    if (-not $TenantId -and $Username) {
        $resolved = _Int_ResolveTenantId -Username $Username
        if ($resolved) {
            $TenantId = $resolved
            Write-Host "[Auth] Auto-resolved tenant: $TenantId" -ForegroundColor DarkGray
        }
    }

    switch ($PSCmdlet.ParameterSetName) {
        'Credential' {
            # Prompt for missing credentials interactively
            if (-not $Username) { $Username = Read-Host 'Username (UPN)' }
            if (-not $Password) { $Password = Read-Host 'Password' -AsSecureString }

            # Auto-resolve TenantId if we just got the username from prompt
            if (-not $TenantId -and $Username) {
                $resolved = _Int_ResolveTenantId -Username $Username
                if ($resolved) {
                    $TenantId = $resolved
                    Write-Host "[Auth] Auto-resolved tenant: $TenantId" -ForegroundColor DarkGray
                }
            }

            # Convert SecureString to plain text
            $plainPassword = [System.Net.NetworkCredential]::new('', $Password).Password

            $credParams = @{
                Username  = $Username
                Password  = $plainPassword
                UserAgent = $script:Int_UserAgent
            }
            if ($TotpSecret) { $credParams['TotpSecret'] = $TotpSecret }
            if ($MfaMethod)  { $credParams['MfaMethod']  = $MfaMethod }

            $mfaLabel = if ($TotpSecret) { ' + TOTP' } else { '' }
            Write-Host "[Auth] Authenticating with credentials${mfaLabel}..." -ForegroundColor Cyan

            try {
                _Int_ConnectByCredential @credParams -TenantId $TenantId
            } finally {
                $plainPassword = $null
            }

            $script:Int_AuthMethod   = 'Credential'
            # Store for silent re-auth on session expiry
            $script:Int_ReauthParams = @{
                Username  = $Username
                Password  = $Password
                UserAgent = $script:Int_UserAgent
            }
            if ($TotpSecret) { $script:Int_ReauthParams['TotpSecret'] = $TotpSecret }
            if ($MfaMethod)  { $script:Int_ReauthParams['MfaMethod']  = $MfaMethod }
            if ($TenantId)   { $script:Int_ReauthParams['TenantId']   = $TenantId }
        }

        'Ests' {
            Write-Host "[Auth] Connecting via ESTS cookie..." -ForegroundColor Cyan
            _Int_ConnectByEstsCookie -EstsCookieValue $EstsCookie -TenantId $TenantId
            $script:Int_AuthMethod   = 'Ests'
            $script:Int_ReauthParams = $null   # cannot re-auth from cookie alone
            Write-Host "[Auth] Note: ESTS cookie auth cannot auto-refresh. Session will expire in ~1 hour." -ForegroundColor Yellow
            Write-Host "[Auth] To enable auto-refresh, use credential+TOTP or passkey auth instead." -ForegroundColor Yellow
        }

        'Passkey' {
            Write-Host "[Auth] Connecting via Software Passkey: $PasskeyPath" -ForegroundColor Cyan

            $pkParams = @{
                KeyFilePath = $PasskeyPath
                UserAgent   = $script:Int_UserAgent
            }
            if ($KeyVaultTenantId) { $pkParams['KeyVaultTenantId'] = $KeyVaultTenantId }
            if ($KeyVaultClientId) { $pkParams['KeyVaultClientId'] = $KeyVaultClientId }

            _Int_ConnectByPasskey @pkParams -TenantId $TenantId

            $script:Int_AuthMethod   = 'Passkey'
            $script:Int_ReauthParams = @{
                KeyFilePath = $PasskeyPath
                UserAgent   = $script:Int_UserAgent
            }
            if ($KeyVaultTenantId) { $script:Int_ReauthParams['KeyVaultTenantId'] = $KeyVaultTenantId }
            if ($KeyVaultClientId) { $script:Int_ReauthParams['KeyVaultClientId'] = $KeyVaultClientId }
            if ($TenantId)         { $script:Int_ReauthParams['TenantId']         = $TenantId }
        }

        'Direct' {
            Write-Host "[Auth] Connecting via sccauth cookie..." -ForegroundColor Cyan
            $directParams = @{ SccAuth = $SccAuthCookie; TenantId = $TenantId }
            if ($XsrfToken) { $directParams['Xsrf'] = $XsrfToken }
            _Int_SetConnectionSettings @directParams
            $script:Int_AuthMethod   = 'Direct'
            $script:Int_ReauthParams = $null
            Write-Host "[Auth] Note: Direct sccauth cookie cannot auto-refresh. Session will expire in ~1 hour." -ForegroundColor Yellow
        }

        'Tap' {
            # Auto-resolve TenantId from TAP username if not provided
            if (-not $TenantId) {
                $resolved = _Int_ResolveTenantId -Username $TapUsername
                if ($resolved) {
                    $TenantId = $resolved
                    Write-Host "[Auth] Auto-resolved tenant: $TenantId" -ForegroundColor DarkGray
                }
            }
            if (-not $TenantId) {
                throw "TenantId is required for TAP authentication. Provide -TenantId or use a UPN with a resolvable domain."
            }

            Write-Host "[Auth] Authenticating with Temporary Access Pass..." -ForegroundColor Cyan
            _Int_ConnectByTap -Username $TapUsername -TemporaryAccessPass $TapCode -TenantId $TenantId

            $script:Int_AuthMethod   = 'Tap'
            $script:Int_ReauthParams = $null   # TAP is one-time use, cannot re-auth
            Write-Host "[Auth] Note: TAP is a one-time credential. Session cannot auto-refresh on expiry." -ForegroundColor Yellow
            Write-Host "[Auth] To continue after session expires, use a different auth method." -ForegroundColor Yellow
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
        throw "Not connected to Internal API.`nType 'connect' to authenticate interactively."
    }
    _Int_RefreshXsrf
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
                'Credential' {
                    $rp = $script:Int_ReauthParams.Clone()
                    # Convert SecureString password to plain text for the internal function
                    if ($rp['Password'] -is [SecureString]) {
                        $rp['Password'] = [System.Net.NetworkCredential]::new('', $rp['Password']).Password
                    }
                    $tid = $null
                    if ($rp.ContainsKey('TenantId')) { $tid = $rp['TenantId']; $rp.Remove('TenantId') }
                    _Int_ConnectByCredential @rp -TenantId $tid
                }
                'Passkey' {
                    $rp = $script:Int_ReauthParams.Clone()
                    $tid = $null
                    if ($rp.ContainsKey('TenantId')) { $tid = $rp['TenantId']; $rp.Remove('TenantId') }
                    _Int_ConnectByPasskey @rp -TenantId $tid
                }
            }
            Write-Host "[Auth] Re-authenticated successfully." -ForegroundColor Green
            return $true
        } catch {
            Write-Host "[Auth] Silent re-auth failed: $($_.Exception.Message)" -ForegroundColor Red
            $script:Int_Connected = $false
            return $false
        }
    } else {
        # For Direct/Ests/Tap: attempt XSRF refresh before giving up
        # The sccauth cookie might still be valid — only a true 401 on the portal means it expired
        if ($script:Int_Session) {
            try {
                $script:Int_XsrfExpiry = [datetime]::MinValue  # force refresh
                _Int_RefreshXsrf
                if ($script:Int_Headers["X-XSRF-TOKEN"]) {
                    Write-Host "[Auth] XSRF refreshed — session may still be valid." -ForegroundColor Yellow
                    return $true  # don't kill the connection, let the caller retry
                }
            } catch {}
        }

        Write-Host ""
        Write-Host "[Auth] Portal session expired (sccauth)." -ForegroundColor Red
        Write-Host "       Type 'connect' to re-authenticate interactively." -ForegroundColor Yellow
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
        Refreshes XSRF token if needed before returning.
    #>
    Ensure-InternalSession

    if (-not $script:Int_Session) {
        throw "Internal session object is missing. Re-run Connect-MDEInternal."
    }

    return @{
        WebSession = $script:Int_Session
        Headers    = $script:Int_Headers
        BaseUrl    = $script:Int_BaseUrl
    }
}

function Test-InternalConnected { return $script:Int_Connected }
function Get-InternalBaseUrl    { return $script:Int_BaseUrl }
#endregion

#region -- Private: _Int_ConnectByEstsCookie --------------------------------------
function _Int_ConnectByEstsCookie {
    <#
    .SYNOPSIS
        Establishes an authenticated session to security.microsoft.com using an ESTSAUTHPERSISTENT cookie.
        Ported from XDRInternals Connect-XdrByEstsCookie.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$EstsCookieValue,
        [string]$TenantId,
        [string]$UserAgent
    )

    if (-not $UserAgent) { $UserAgent = $script:Int_UserAgent }

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $session.UserAgent = $UserAgent

    # Bootstrap the session by making an initial request to login.microsoftonline.com
    $null = Invoke-WebRequest -UseBasicParsing -MaximumRedirection 99 -ErrorAction SilentlyContinue `
        -WebSession $session -Method Get -Uri "https://login.microsoftonline.com/error" -Verbose:$false

    $cookie = [System.Net.Cookie]::new("ESTSAUTHPERSISTENT", $EstsCookieValue)
    $session.Cookies.Add('https://login.microsoftonline.com/', $cookie)

    $sessionCookies = $session.Cookies.GetCookies('https://login.microsoftonline.com') | Select-Object -ExpandProperty Name
    Write-Verbose "Session cookies: $($sessionCookies -join ', ')"

    # Invoke a GET request to security.microsoft.com to initiate the authentication flow
    if ($TenantId) {
        $securityPortalUri = "https://security.microsoft.com/?tid=$TenantId"
    } else {
        $securityPortalUri = "https://security.microsoft.com/"
    }

    Write-Verbose "Initiating authentication flow to $securityPortalUri"
    $securityPortal = Invoke-WebRequest -UseBasicParsing -ErrorAction SilentlyContinue `
        -WebSession $session -Method Get -Uri $securityPortalUri -Verbose:$false

    # Error handling for edge cases
    if ($securityPortal.InputFields.name -notcontains "code") {
        try {
            $securityPortal.Content -match '{(.*)}' | Out-Null
            $sessionInformation = $Matches[0] | ConvertFrom-Json
        } catch {
            throw "Failed to complete authentication flow. Please verify the ESTSAUTHPERSISTENT cookie value."
        }
        if ($sessionInformation.sErrorCode -eq "50058") {
            throw "Session information is not sufficient for single-sign-on. Please use an incognito/private browsing session to obtain a new ESTSAUTHPERSISTENT cookie value."
        } elseif ($sessionInformation.sErrorCode) {
            throw "Authentication flow failed with error code: $($sessionInformation.sErrorCode). Please verify the ESTSAUTHPERSISTENT cookie value."
        } else {
            throw "Authentication flow failed. Please verify the ESTSAUTHPERSISTENT cookie value."
        }
    }

    $requiredFields = @("code", "id_token", "state", "session_state", "correlation_id")
    Write-Verbose "Input fields received: $($securityPortal.InputFields.name -join ', ')"

    # Check if all required fields are present in returned input fields
    foreach ($field in $requiredFields) {
        if (-not ($securityPortal.InputFields.name -contains $field)) {
            $securityPortal.Content -match '{(.*)}' | Out-Null
            $sessionInformation = $Matches[0] | ConvertFrom-Json
            Write-Verbose "Session information received: $($sessionInformation | ConvertTo-Json -Depth 5)"
            throw "Required field '$field' is missing from the response."
        }
    }

    $sessionCookies = $session.Cookies.GetCookies('https://security.microsoft.com') | Select-Object -ExpandProperty Name
    Write-Verbose "Session cookies: $($sessionCookies -join ', ')"
    Write-Host "[Auth] Successfully signed into MDE portal using ESTSAUTHPERSISTENT cookie."
    Write-Host "[Auth] Exchanging authorization code for session cookies."

    # Invoke a POST request to get the session cookies for security.microsoft.com
    $body = @{
        code           = $securityPortal.InputFields | Where-Object { $_.name -eq "code" } | Select-Object -ExpandProperty value
        id_token       = $securityPortal.InputFields | Where-Object { $_.name -eq "id_token" } | Select-Object -ExpandProperty value
        state          = $securityPortal.InputFields | Where-Object { $_.name -eq "state" } | Select-Object -ExpandProperty value
        session_state  = $securityPortal.InputFields | Where-Object { $_.name -eq "session_state" } | Select-Object -ExpandProperty value
        correlation_id = $securityPortal.InputFields | Where-Object { $_.name -eq "correlation_id" } | Select-Object -ExpandProperty value
    }

    $null = Invoke-WebRequest -UseBasicParsing -ErrorAction SilentlyContinue `
        -WebSession $session -Method Post -Uri $securityPortalUri -Body $body -Verbose:$false

    $sessionCookies = $session.Cookies.GetCookies('https://security.microsoft.com') | Select-Object -ExpandProperty Name
    Write-Verbose "Session cookies: $($sessionCookies -join ', ')"
    Write-Host "[Auth] Successfully obtained MDE session cookies."

    # Save session via _Int_SetConnectionSettings
    _Int_SetConnectionSettings -WebSession $session -TenantId $TenantId
}
#endregion

#region -- Private: _Int_ConnectByCredential --------------------------------------
function _Int_ConnectByCredential {
    <#
    .SYNOPSIS
        Performs username/password + optional TOTP authentication against Entra ID,
        then calls _Int_ConnectByEstsCookie with the resulting ESTS cookie.
        Ported from XDRInternals Connect-XdrByCredential + Invoke-XdrCredentialAuthentication.
    #>
    param(
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password,
        [string]$TotpSecret,
        [ValidateSet('PhoneAppOTP', 'PhoneAppNotification', 'OneWaySMS')]
        [string]$MfaMethod,
        [string]$TenantId,
        [string]$UserAgent
    )

    if (-not $UserAgent) { $UserAgent = $script:Int_UserAgent }

    #region Establish session and initiate authentication flow
    $authUrl = "https://login.microsoftonline.com/organizations/oauth2/v2.0/authorize" +
               "?response_type=code" +
               "&redirect_uri=msauth.com.msauth.unsignedapp://auth" +
               "&scope=https://graph.microsoft.com/.default" +
               "&client_id=04b07795-8ddb-461a-bbee-02f9e1bf7b46" +
               "&sso_reload=true" +
               "&login_hint=$([uri]::EscapeDataString($Username))"

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $session.UserAgent = $UserAgent

    Write-Verbose "Initiating authentication flow for $Username..."
    $initialResponse = Invoke-WebRequest -UseBasicParsing -Uri $authUrl -Method Get `
        -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

    if (-not ($initialResponse.Content -match '{(.*)}')) {
        throw "Unexpected response from Entra ID authentication endpoint."
    }
    $sessionInfo = $Matches[0] | ConvertFrom-Json

    if (-not $sessionInfo.urlPost) {
        if ($sessionInfo.sErrorCode) {
            # Cross-applied from xdrlograider iter-13.9 (C3): include UPN context
            # so operators can triage from MDE_Heartbeat_CL.Notes / App Insights
            # without correlating which sign-in attempt failed.
            throw "Authentication failed for UPN='$Username' with error AADSTS$($sessionInfo.sErrorCode): $($sessionInfo.sErrTxt)"
        }
        throw "Unexpected response for UPN='$Username': no urlPost in login page configuration."
    }
    Write-Verbose "Login page loaded (pgid: $($sessionInfo.pgid))"
    #endregion

    #region Submit credentials (type=11 = password)
    Write-Host "[Auth] Submitting credentials for $Username..."
    $credBody = @{
        login         = $Username
        passwd        = $Password
        type          = 11
        ps            = 2
        flowToken     = $sessionInfo.sFT
        ctx           = $sessionInfo.sCtx
        canary        = $sessionInfo.canary
        hpgrequestid  = $sessionInfo.correlationId
    }

    $credResponse = Invoke-WebRequest -UseBasicParsing -Method Post `
        -Uri $sessionInfo.urlPost `
        -Body $credBody `
        -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

    if (-not ($credResponse.Content -match '{(.*)}')) {
        throw "Unexpected response after credential submission."
    }
    $authState = $Matches[0] | ConvertFrom-Json

    # Check for credential errors
    if ($authState.sErrorCode) {
        $errorMessages = @{
            '50126' = "Invalid username or password."
            '50053' = "Account is locked. Too many failed sign-in attempts."
            '50057' = "Account is disabled."
            '50055' = "Password has expired."
            '50056' = "Invalid or null password."
            '53003' = "Blocked by Conditional Access policy."
            '50034' = "User account not found."
        }
        $msg = $errorMessages[$authState.sErrorCode]
        if (-not $msg) { $msg = $authState.sErrTxt }
        # Cross-applied from xdrlograider iter-13.9 (C3): include UPN context.
        throw "Authentication failed for UPN='$Username' (AADSTS$($authState.sErrorCode)): $msg"
    }

    Write-Verbose "Credential submission succeeded (pgid: $($authState.pgid))"
    #endregion

    #region Handle MFA challenge (ConvergedTFA)
    if ($authState.pgid -eq 'ConvergedTFA') {
        Write-Host "[Auth] MFA required."

        # Determine MFA method
        $selectedMethod = $MfaMethod
        if (-not $selectedMethod) {
            if ($TotpSecret) {
                $selectedMethod = 'PhoneAppOTP'
            } elseif ($authState.arrUserProofs) {
                # Use the default method from available proofs
                $defaultProof = $authState.arrUserProofs | Where-Object { $_.isDefault -eq $true } | Select-Object -First 1
                if ($defaultProof) {
                    $selectedMethod = $defaultProof.authMethodId
                } else {
                    $selectedMethod = $authState.arrUserProofs[0].authMethodId
                }
            } else {
                $selectedMethod = 'PhoneAppOTP'
            }
        }

        Write-Host "[Auth] Using MFA method: $selectedMethod"
        Write-Verbose "Available methods: $(($authState.arrUserProofs | ForEach-Object { $_.authMethodId }) -join ', ')"

        # BeginAuth
        $beginBody = @{
            AuthMethodId = $selectedMethod
            Method       = "BeginAuth"
            ctx          = $authState.sCtx
            flowToken    = $authState.sFT
        } | ConvertTo-Json

        Write-Verbose "Calling SAS/BeginAuth..."
        $beginAuth = Invoke-RestMethod -Method Post `
            -Uri "https://login.microsoftonline.com/common/SAS/BeginAuth" `
            -Body $beginBody -ContentType "application/json" `
            -WebSession $session -Verbose:$false

        if (-not $beginAuth.Success -and $beginAuth.ErrCode -ne 0) {
            throw "MFA BeginAuth failed (ErrCode: $($beginAuth.ErrCode)): $($beginAuth.Message)"
        }

        Write-Verbose "BeginAuth response: Success=$($beginAuth.Success), ResultValue=$($beginAuth.ResultValue)"

        # Get the verification code based on method
        $verificationCode = $null

        switch ($selectedMethod) {
            'PhoneAppOTP' {
                if ($TotpSecret) {
                    $verificationCode = _Int_ComputeTotp -Secret $TotpSecret
                    Write-Verbose "Computed TOTP code: $verificationCode"
                } else {
                    Write-Host "Enter the code from your authenticator app:"
                    $verificationCode = Read-Host "Code"
                }
            }
            'OneWaySMS' {
                Write-Host "An SMS has been sent to your phone."
                Write-Host "Enter the verification code:"
                $verificationCode = Read-Host "Code"
            }
            'PhoneAppNotification' {
                # Push notification â€” poll for approval
                $entropy = $beginAuth.Entropy
                if ($entropy -and $entropy -gt 0) {
                    Write-Host "[Auth] Approve the sign-in request in your Authenticator app."
                    Write-Host "[Auth] Number to match: $entropy" -ForegroundColor Yellow
                } else {
                    Write-Host "[Auth] Approve the sign-in request in your Authenticator app."
                }

                # Poll EndAuth until approved or denied
                $pollCount = 0
                $maxPolls = 60  # 60 * 3s = 180 seconds max
                $pushApproved = $false

                while ($pollCount -lt $maxPolls) {
                    $pollCount++
                    Start-Sleep -Seconds 3

                    $pollBody = @{
                        AuthMethodId = $selectedMethod
                        Method       = "EndAuth"
                        SessionId    = $beginAuth.SessionId
                        FlowToken    = $beginAuth.FlowToken
                        Ctx          = $beginAuth.Ctx
                        PollCount    = $pollCount
                    } | ConvertTo-Json

                    $pollResult = Invoke-RestMethod -Method Post `
                        -Uri "https://login.microsoftonline.com/common/SAS/EndAuth" `
                        -Body $pollBody -ContentType "application/json" `
                        -WebSession $session -Verbose:$false

                    Write-Verbose "Poll $pollCount : ResultValue=$($pollResult.ResultValue)"

                    if ($pollResult.ResultValue -eq 'AuthenticationSucceeded') {
                        $pushApproved = $true
                        $beginAuth = $pollResult  # Carry forward for ProcessAuth
                        break
                    } elseif ($pollResult.ResultValue -ne 'AuthenticationPending') {
                        throw "Push notification denied or failed: $($pollResult.ResultValue) - $($pollResult.Message)"
                    }

                    if (-not $pollResult.Retry) {
                        throw "Push notification timed out. Retry is false."
                    }
                }

                if (-not $pushApproved) {
                    throw "Push notification timed out after $($pollCount * 3) seconds."
                }

                Write-Host "[Auth] Push notification approved."
            }
        }

        # EndAuth â€” submit verification code (for OTP and SMS methods)
        # For PhoneAppOTP with a stored TotpSecret, we retry once on
        # PhoneAppOtpAuthFailedDuplicateCodeEntered by waiting for the next 30s
        # TOTP window and computing a fresh code. This handles two common cases:
        # (1) caller invokes auth twice in rapid succession (tests, scripts);
        # (2) the same code was submitted by a parallel tool run.
        if ($selectedMethod -ne 'PhoneAppNotification') {
            if (-not $verificationCode) {
                throw "No verification code provided for MFA method $selectedMethod."
            }

            $endAuth = $null
            $attempt = 0
            $maxAttempts = if ($selectedMethod -eq 'PhoneAppOTP' -and $TotpSecret) { 2 } else { 1 }

            while ($attempt -lt $maxAttempts) {
                $attempt++

                $endBody = @{
                    AuthMethodId       = $selectedMethod
                    Method             = "EndAuth"
                    SessionId          = $beginAuth.SessionId
                    FlowToken          = $beginAuth.FlowToken
                    Ctx                = $beginAuth.Ctx
                    AdditionalAuthData = $verificationCode
                    PollCount          = $attempt
                } | ConvertTo-Json

                Write-Verbose "Calling SAS/EndAuth (attempt $attempt) with verification code..."
                $endAuth = Invoke-RestMethod -Method Post `
                    -Uri "https://login.microsoftonline.com/common/SAS/EndAuth" `
                    -Body $endBody -ContentType "application/json" `
                    -WebSession $session -Verbose:$false

                # Accept both legacy AuthenticationSucceeded and newer 'Success' values.
                if ($endAuth.ResultValue -in @('AuthenticationSucceeded', 'Success') -or $endAuth.Success -eq $true) {
                    break
                }

                $errDetail = if ($endAuth.Message) { $endAuth.Message } else { $endAuth.ResultValue }

                # Retry once on DuplicateCodeEntered with a fresh TOTP window.
                if ($selectedMethod -eq 'PhoneAppOTP' -and $TotpSecret -and $errDetail -match 'DuplicateCodeEntered' -and $attempt -lt $maxAttempts) {
                    $now    = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                    $waitTo = [math]::Floor($now / 30) * 30 + 31
                    $wait   = [math]::Max(1, $waitTo - $now)
                    Write-Verbose "MFA duplicate-code rejected, waiting ${wait}s for next TOTP window"
                    Start-Sleep -Seconds $wait
                    $verificationCode = _Int_ComputeTotp -Secret $TotpSecret
                    Write-Verbose "Fresh TOTP code: $verificationCode"
                    continue
                }

                throw "MFA verification failed: $errDetail"
            }

            Write-Host "[Auth] MFA verification succeeded."
            $beginAuth = $endAuth  # Carry forward FlowToken for ProcessAuth
        }

        # ProcessAuth â€” finalize MFA and continue the login flow
        # ContentType MUST be explicit: without it, PS 7.4+ serialises hashtable
        # bodies as JSON which this endpoint rejects with AADSTS9000410 "Malformed JSON".
        $processBody = @{
            type      = 22
            FlowToken = $beginAuth.FlowToken
            request   = $beginAuth.Ctx
            ctx       = $beginAuth.Ctx
        }

        Write-Verbose "Calling SAS/ProcessAuth..."
        $processResponse = Invoke-WebRequest -UseBasicParsing -Method Post `
            -Uri "https://login.microsoftonline.com/common/SAS/ProcessAuth" `
            -Body $processBody `
            -ContentType 'application/x-www-form-urlencoded' `
            -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

        if ($processResponse.Content -match '{(.*)}') {
            try { $authState = $Matches[0] | ConvertFrom-Json } catch { $authState = $null }
        } else {
            $authState = $null
        }

        Write-Verbose "ProcessAuth completed (pgid: $(if ($authState) { $authState.pgid } else { 'null' }))"
    }

    # Handle ConvergedProofUpRedirect (MFA registration prompt â€” skip it)
    if ($authState -and $authState.pgid -eq 'ConvergedProofUpRedirect') {
        Write-Verbose "MFA registration prompt detected, attempting to skip..."
        if ($authState.iRemainingDaysToSkipMfaRegistration -and $authState.iRemainingDaysToSkipMfaRegistration -gt 0) {
            $skipBody = @{
                type      = 22
                FlowToken = $authState.sFT
                request   = $authState.sProofUpAuthState
                ctx       = $authState.sProofUpAuthState
            }
            $skipResponse = Invoke-WebRequest -UseBasicParsing -Method Post `
                -Uri "https://login.microsoftonline.com/common/SAS/ProcessAuth" `
                -Body $skipBody `
                -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

            if ($skipResponse.Content -match '{(.*)}') {
                try { $authState = $Matches[0] | ConvertFrom-Json } catch { $authState = $null }
            }
        } else {
            throw "MFA registration is required for this account and cannot be skipped."
        }
    }
    #endregion

    #region Handle interrupt pages
    $authState = _Int_HandleInterrupts -Session $session -AuthState $authState
    #endregion

    #region Extract and use ESTS cookie
    $estsCookie = _Int_ExtractEstsCookie -Session $session
    if (-not $estsCookie) {
        throw "Credential authentication failed - no ESTS cookie was returned."
    }

    # Connect via ESTS cookie with portal fallback (XDRInternals Connect-XdrAuthArtifactSet pattern)
    try {
        _Int_ConnectByEstsCookie -EstsCookieValue $estsCookie -TenantId $TenantId -UserAgent $UserAgent
    } catch {
        if ($_.Exception.Message -match 'Session information is not sufficient for single-sign-on|50058') {
            # ESTS SSO insufficient — check if we have portal cookies from the auth flow
            $sccauth = $null
            foreach ($c in $session.Cookies.GetCookies('https://security.microsoft.com')) {
                if ($c.Name -eq 'sccauth') { $sccauth = $c.Value; break }
            }
            if ($sccauth) {
                Write-Verbose "[Auth] ESTS SSO insufficient, falling back to captured portal cookies."
                _Int_SetConnectionSettings -SccAuth $sccauth -TenantId $TenantId
            } else {
                throw
            }
        } else {
            throw
        }
    }
    #endregion
}
#endregion

#region -- Private: _Int_ConnectByPasskey -----------------------------------------
function _Int_ConnectByPasskey {
    <#
    .SYNOPSIS
        Performs FIDO2 passkey authentication against Entra ID,
        then calls _Int_ConnectByEstsCookie with the resulting ESTS cookie.
        Ported from XDRInternals Connect-XdrBySoftwarePasskey + Invoke-XdrPasskeyAuthentication.
    #>
    param(
        [Parameter(Mandatory)][string]$KeyFilePath,
        [string]$TenantId,
        [string]$KeyVaultTenantId,
        [string]$KeyVaultClientId,
        [string]$KeyVaultApiVersion = '7.4',
        [string]$UserAgent
    )

    if (-not $UserAgent) { $UserAgent = $script:Int_UserAgent }

    #region Validate PowerShell version
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        throw "Passkey authentication requires PowerShell 7 or later (for ECDsa PEM support). Current version: $($PSVersionTable.PSVersion)"
    }
    #endregion

    #region Load credential file
    if (-not (Test-Path $KeyFilePath)) {
        throw "Credential file not found: $KeyFilePath"
    }
    Write-Verbose "Loading credential file: $KeyFilePath"
    try {
        $keyData = Get-Content $KeyFilePath -Raw | ConvertFrom-Json
    } catch {
        throw "Invalid JSON in credential file '$KeyFilePath': $($_.Exception.Message)"
    }

    # Resolve fields with legacy alias support
    $targetUser = if ($null -ne $keyData.username) { $keyData.username } else { $keyData.userName }
    if (-not $targetUser) { throw "Credential file is missing 'username' or 'userName' field" }

    $rpId = $keyData.relyingParty
    if ($null -eq $rpId) { $rpId = $keyData.rpId }
    if ($null -eq $rpId) { $rpId = "login.microsoft.com" }

    $rawUrl = if ($null -ne $keyData.url) { $keyData.url } else { "https://$rpId" }
    $origin = "https://$([uri]$rawUrl | Select-Object -ExpandProperty Host)"

    $userHandle = $keyData.userHandle
    if (-not $userHandle) { throw "Credential file is missing 'userHandle' field" }
    $userHandle = $userHandle.TrimEnd('=') -replace '\+', '-' -replace '/', '_'

    $credentialId = if ($null -ne $keyData.credentialId) { $keyData.credentialId } else { $keyData.methodId }
    if (-not $credentialId) { throw "Credential file is missing 'credentialId' field" }
    $credentialId = ($credentialId.TrimEnd('=') -replace '\+', '-' -replace '/', '_') | ForEach-Object { _Int_UuidToBase64Url $_ }

    Write-Verbose "User: $targetUser | RP ID: $rpId | Origin: $origin"
    Write-Verbose "Credential ID: $($credentialId.Substring(0, [Math]::Min(20, $credentialId.Length)))..."
    #endregion

    #region Determine signing mode and prepare credentials
    $useKeyVault = $null -ne $keyData.keyVault
    $kvInfo = $null
    $kvToken = $null
    $privateKeyPem = $null

    $signCount = $keyData.signCount
    if ($null -eq $signCount) { $signCount = $keyData.counter }
    if ($null -eq $signCount) { $signCount = 0 }
    $signCount = [int]$signCount

    if ($useKeyVault) {
        Write-Verbose "Key Vault passkey detected (vault: $($keyData.keyVault.vaultName), key: $($keyData.keyVault.keyName))"
        $kvInfo = @{
            vaultName = $keyData.keyVault.vaultName
            keyName   = $keyData.keyVault.keyName
            keyId     = $keyData.keyVault.keyId
        }
        Write-Verbose "Obtaining Key Vault access token..."
        $kvToken = _Int_GetKvToken -KeyVaultTenantId $KeyVaultTenantId -KeyVaultClientId $KeyVaultClientId
        Write-Verbose "Key Vault access token obtained"
    } else {
        Write-Verbose "Local passkey detected"
        $privateKeySource = if ($null -ne $keyData.privateKey) { $keyData.privateKey } else { $keyData.keyValue }
        if (-not $privateKeySource) { throw "Credential file is missing 'privateKey' field (required for local passkeys)" }
        try {
            $privateKeyPem = _Int_NormalizePem -PrivateKey $privateKeySource
        } catch {
            throw "Failed to parse private key from credential file: $($_.Exception.Message)"
        }
    }
    #endregion

    #region Establish session and initiate FIDO2 authentication flow
    $authUrl = "https://login.microsoftonline.com/organizations/oauth2/v2.0/authorize" +
               "?response_type=code" +
               "&redirect_uri=msauth.com.msauth.unsignedapp://auth" +
               "&scope=https://graph.microsoft.com/.default" +
               "&client_id=04b07795-8ddb-461a-bbee-02f9e1bf7b46" +
               "&sso_reload=true" +
               "&login_hint=$([uri]::EscapeDataString($targetUser))"

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $session.UserAgent = $UserAgent

    Write-Verbose "Initiating authentication flow for $targetUser..."
    $initialResponse = Invoke-WebRequest -UseBasicParsing -Uri $authUrl -Method Get `
        -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

    if (-not ($initialResponse.Content -match '{(.*)}')) {
        throw "Unexpected response from Entra ID authentication endpoint. The auth URL may have changed or the account is not configured for FIDO2."
    }
    $sessionInfo = $Matches[0] | ConvertFrom-Json

    if (-not $sessionInfo.oGetCredTypeResult.Credentials.HasFido -or -not $sessionInfo.sFidoChallenge) {
        $hasFido = $sessionInfo.oGetCredTypeResult.Credentials.HasFido
        $hasChallenge = [bool]$sessionInfo.sFidoChallenge
        throw "Passkey authentication not available for '$targetUser'. HasFido: $hasFido, Challenge present: $hasChallenge. Verify the account has a passkey registered."
    }

    $serverChallenge = [System.Text.Encoding]::ASCII.GetBytes($sessionInfo.sFidoChallenge)
    Write-Verbose "Passkey challenge received"
    #endregion

    #region Generate passkey assertion
    Write-Verbose "Generating passkey authenticator data and signature..."
    $authData = _Int_MakeAuthData -RpId $rpId -SignCount $signCount

    $cryptoParams = @{
        Challenge          = (_Int_ToBase64Url -Bytes $serverChallenge)
        Origin             = $origin
        AuthDataBytes      = $authData
        KeyVaultApiVersion = $KeyVaultApiVersion
    }
    if ($useKeyVault) {
        $cryptoParams.KeyVaultInfo  = $kvInfo
        $cryptoParams.KeyVaultToken = $kvToken
    } else {
        $cryptoParams.PrivateKeyPem = $privateKeyPem
    }

    try {
        $crypto = _Int_SignPasskey @cryptoParams
    } catch {
        throw "Passkey assertion generation failed: $($_.Exception.Message)"
    }

    $fidoPayload = [ordered]@{
        id                = $credentialId
        clientDataJSON    = (_Int_ToBase64Url -Bytes $crypto.ClientData)
        authenticatorData = (_Int_ToBase64Url -Bytes $authData)
        signature         = (_Int_ToBase64Url -Bytes $crypto.Signature)
        userHandle        = $userHandle
    }
    $credentialsJson = $sessionInfo.oGetCredTypeResult.Credentials.FidoParams.AllowList -join ','
    Write-Verbose "Passkey assertion generated successfully"
    #endregion

    #region Submit pre-verification request
    Write-Verbose "Submitting pre-verification request..."
    $verifyUrl = "https://login.microsoft.com/common/fido/get?uiflavor=Web"
    $bodyVerify = @{
        allowedIdentities = 2
        canary            = $sessionInfo.sFT
        ServerChallenge   = $sessionInfo.sFT
        postBackUrl       = $sessionInfo.urlPost
        postBackUrlAad    = $sessionInfo.urlPostAad
        postBackUrlMsa    = $sessionInfo.urlPostMsa
        cancelUrl         = $sessionInfo.urlRefresh
        resumeUrl         = $sessionInfo.urlResume
        correlationId     = $sessionInfo.correlationId
        credentialsJson   = $credentialsJson
        ctx               = $sessionInfo.sCtx
        username          = $targetUser
        loginCanary       = $sessionInfo.canary
    }
    try {
        $respVerify = Invoke-WebRequest -UseBasicParsing -Uri $verifyUrl -Method Post -Body $bodyVerify `
            -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false
        if ($respVerify.StatusCode -ge 400) {
            throw "Pre-verification failed with HTTP $($respVerify.StatusCode)"
        }
        if (-not ($respVerify.Content -match '{(.*)}')) {
            throw "Unexpected response format from pre-verification endpoint"
        }
        $responseInfo = $Matches[0] | ConvertFrom-Json
        Write-Verbose "Pre-verification completed"
    } catch {
        throw "Pre-verification request failed: $($_.Exception.Message)"
    }
    #endregion

    #region Submit passkey assertion
    $loginUri = "https://login.microsoftonline.com/common/login"
    $payload = @{
        type         = 23
        ps           = 23
        assertion    = ($fidoPayload | ConvertTo-Json -Compress -Depth 10)
        lmcCanary    = $responseInfo.sCrossDomainCanary
        hpgrequestid = $responseInfo.sessionId
        ctx          = $responseInfo.sCtx
        canary       = $responseInfo.canary
        flowToken    = $responseInfo.sFT
    }

    Write-Verbose "Submitting passkey assertion..."
    $null = Invoke-WebRequest -UseBasicParsing -Uri $loginUri -Method Post -Body $payload `
        -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

    if ($useKeyVault) { Start-Sleep -Milliseconds 500 }

    # SSO reload
    $loginUri = "https://login.microsoftonline.com/common/login?sso_reload=true"
    $payload.flowToken = $sessionInfo.oGetCredTypeResult.FlowToken

    Write-Verbose "Submitting SSO reload..."
    $respFinalize = Invoke-WebRequest -UseBasicParsing -Uri $loginUri -Method Post -Body $payload `
        -WebSession $session -MaximumRedirection 0 -SkipHttpErrorCheck -Verbose:$false

    if ($useKeyVault) { Start-Sleep -Milliseconds 500 }
    #endregion

    #region Handle interrupt pages
    $authState = $null
    if ($respFinalize.Content -match '{(.*)}') {
        try { $authState = $Matches[0] | ConvertFrom-Json } catch { $authState = $null }
    }

    $authState = _Int_HandleInterrupts -Session $session -AuthState $authState -IsPasskey -UseKeyVault:$useKeyVault
    #endregion

    if ($useKeyVault) { Start-Sleep -Milliseconds 500 }

    #region Extract and use ESTS cookie
    $estsCookie = _Int_ExtractEstsCookie -Session $session
    if (-not $estsCookie) {
        if ($useKeyVault) {
            throw "Authentication flow completed but no ESTS cookie was obtained. Key Vault signature validation failed. Verify Key Vault permissions (Crypto User / Sign), key name, and vault name."
        } else {
            throw "Authentication flow completed but no ESTS cookie was obtained. The passkey credentials may be invalid or expired."
        }
    }

    # Connect via ESTS cookie with portal fallback (XDRInternals Connect-XdrAuthArtifactSet pattern)
    try {
        _Int_ConnectByEstsCookie -EstsCookieValue $estsCookie -TenantId $TenantId -UserAgent $UserAgent
    } catch {
        if ($_.Exception.Message -match 'Session information is not sufficient for single-sign-on|50058') {
            $sccauth = $null
            foreach ($c in $session.Cookies.GetCookies('https://security.microsoft.com')) {
                if ($c.Name -eq 'sccauth') { $sccauth = $c.Value; break }
            }
            if ($sccauth) {
                Write-Verbose "[Auth] ESTS SSO insufficient, falling back to captured portal cookies."
                _Int_SetConnectionSettings -SccAuth $sccauth -TenantId $TenantId
            } else {
                throw
            }
        } else {
            throw
        }
    }
    #endregion
}
#endregion

#region -- Private: _Int_ConnectByTap ---------------------------------------------
function _Int_ConnectByTap {
    <#
    .SYNOPSIS
        Performs Temporary Access Pass authentication against Entra ID.
        TAP is a time-limited, one-use passcode issued by admins for break-glass or onboarding.
        Ported from XDRInternals Invoke-XdrTemporaryAccessPassAuthentication.
    #>
    param(
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][SecureString]$TemporaryAccessPass,
        [Parameter(Mandatory)][string]$TenantId,
        [string]$UserAgent
    )

    if (-not $UserAgent) { $UserAgent = $script:Int_UserAgent }

    # TAP uses mysignins client ID
    $clientId = '19db86c3-b2b9-44cc-b339-36da233a3be2'
    $redirectUri = 'https://mysignins.microsoft.com'

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $session.UserAgent = $UserAgent

    # PKCE code verifier/challenge
    $verifierBytes = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($verifierBytes)
    $codeVerifier = _Int_ToBase64Url -Bytes $verifierBytes
    $challengeBytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::ASCII.GetBytes($codeVerifier))
    $codeChallenge = _Int_ToBase64Url -Bytes $challengeBytes

    $scope = "$clientId/.default openid profile offline_access"
    $authUrl = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/authorize?" +
        "client_id=$([uri]::EscapeDataString($clientId))" +
        "&redirect_uri=$([uri]::EscapeDataString($redirectUri))" +
        "&scope=$([uri]::EscapeDataString($scope))" +
        "&response_type=code&response_mode=fragment&prompt=login" +
        "&login_hint=$([uri]::EscapeDataString($Username))" +
        "&code_challenge=$([uri]::EscapeDataString($codeChallenge))&code_challenge_method=S256&state=test"

    Write-Verbose "[Auth] Initiating TAP authentication for $Username in tenant $TenantId"
    $loginPage = Invoke-WebRequest -Uri $authUrl -Method Get -UseBasicParsing -MaximumRedirection 10 -WebSession $session -Verbose:$false

    # Extract login page config
    $config = $null
    if ($loginPage.Content -match '\{(.*)\}') {
        try { $config = $Matches[0] | ConvertFrom-Json } catch {}
    }
    if (-not $config) {
        throw 'Unexpected response from Entra TAP authentication endpoint.'
    }

    # Submit TAP credential
    $plainTap = [System.Net.NetworkCredential]::new('', $TemporaryAccessPass).Password
    try {
        $loginBody = @{
            login         = $Username
            loginfmt      = $Username
            accesspass    = $plainTap
            ps            = '56'
            canary        = "$($config.canary)"
            ctx           = "$($config.sCtx)"
            flowToken     = "$($config.sFT)"
            hpgrequestid = if ($config.sessionId) { "$($config.sessionId)" } else { "$($config.correlationId)" }
        }
    } finally {
        $plainTap = $null
    }

    $postUrl = if ($config.urlPost) { $config.urlPost } else { "https://login.microsoftonline.com/common/login" }

    # Follow redirects until we get an ESTS cookie (max 15 hops)
    $currentUrl = $postUrl
    $currentBody = ($loginBody.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join '&'
    $currentMethod = 'POST'

    for ($step = 0; $step -lt 15; $step++) {
        try {
            $reqParams = @{
                Uri = $currentUrl; Method = $currentMethod; WebSession = $session
                UseBasicParsing = $true; MaximumRedirection = 0; Verbose = $false
            }
            if ($currentMethod -eq 'POST' -and $currentBody) {
                $reqParams['Body'] = $currentBody
                $reqParams['ContentType'] = 'application/x-www-form-urlencoded'
            }
            $response = Invoke-WebRequest @reqParams -SkipHttpErrorCheck

            # Check for HTML form auto-submit (redirect via form POST)
            if ($response.StatusCode -eq 200 -and $response.Content -match '<form[^>]+action="([^"]+)"') {
                $formAction = $Matches[1]
                # Extract hidden input fields
                $formFields = @{}
                $inputMatches = [regex]::Matches($response.Content, '<input[^>]+name="([^"]+)"[^>]+value="([^"]*)"')
                foreach ($m in $inputMatches) { $formFields[$m.Groups[1].Value] = $m.Groups[2].Value }
                $currentUrl = if ($formAction -match '^https?://') { $formAction } else {
                    $baseUri = [uri]$currentUrl
                    "$($baseUri.Scheme)://$($baseUri.Host)$formAction"
                }
                $currentBody = ($formFields.GetEnumerator() | ForEach-Object { "$($_.Key)=$([uri]::EscapeDataString($_.Value))" }) -join '&'
                $currentMethod = 'POST'
                continue
            }

            # Check for JSON error
            if ($response.Content -match '\{(.*)\}') {
                try {
                    $state = $Matches[0] | ConvertFrom-Json
                    if ($state.sErrorCode) {
                        throw "TAP authentication failed ($($state.sErrorCode)): $($state.sErrTxt)"
                    }
                } catch {
                    if ($_.Exception.Message -match 'TAP authentication failed') { throw }
                }
            }
            break

        } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
            $statusCode = [int]$_.Exception.Response.StatusCode
            if ($statusCode -lt 300 -or $statusCode -ge 400) { throw }

            $location = $null
            try { $location = "$($_.Exception.Response.Headers.Location)" } catch {}
            if (-not $location) { throw 'TAP authentication redirected without Location header.' }

            # Resolve relative URLs
            if ($location -notmatch '^https?://') {
                $baseUri = [uri]$currentUrl
                $location = "$($baseUri.Scheme)://$($baseUri.Host)$location"
            }

            # Check if redirect contains auth code (final step)
            if ($location -match '[#?&]code=') { break }
            if ($location -match 'error=') { throw "TAP authentication failed: $location" }

            $currentUrl = $location
            $currentMethod = 'GET'
            $currentBody = $null
        }
    }

    # Extract ESTS cookie
    $estsCookie = _Int_ExtractEstsCookie -Session $session
    if (-not $estsCookie) {
        throw 'TAP authentication completed but no ESTS cookie was captured.'
    }

    Write-Verbose "[Auth] TAP authentication successful, obtained ESTS cookie"

    # Connect via ESTS cookie with portal fallback
    try {
        _Int_ConnectByEstsCookie -EstsCookieValue $estsCookie -TenantId $TenantId -UserAgent $UserAgent
    } catch {
        if ($_.Exception.Message -match 'Session information is not sufficient for single-sign-on|50058') {
            $sccauth = $null
            foreach ($c in $session.Cookies.GetCookies('https://security.microsoft.com')) {
                if ($c.Name -eq 'sccauth') { $sccauth = $c.Value; break }
            }
            if ($sccauth) {
                Write-Verbose "[Auth] ESTS SSO insufficient, falling back to captured portal cookies."
                _Int_SetConnectionSettings -SccAuth $sccauth -TenantId $TenantId
            } else { throw }
        } else { throw }
    }
}
#endregion

#region -- Private: _Int_SetConnectionSettings ------------------------------------
function _Int_SetConnectionSettings {
    <#
    .SYNOPSIS
        Sets up session state from either a raw sccauth cookie or a completed WebSession.
        Ported from XDRInternals Set-XdrConnectionSettings.
    #>
    param(
        [Parameter(ParameterSetName='Manual', Mandatory)]
        [string]$SccAuth,

        [Parameter(ParameterSetName='Manual')]
        [string]$Xsrf,

        [Parameter(ParameterSetName='WebSession', Mandatory)]
        [Microsoft.PowerShell.Commands.WebRequestSession]$WebSession,

        [string]$TenantId
    )

    if ($PSCmdlet.ParameterSetName -eq 'Manual') {
        # Create session and cookies
        $script:Int_Session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
        $script:Int_Session.UserAgent = $script:Int_UserAgent
        $script:Int_Session.Cookies.Add((New-Object System.Net.Cookie("sccauth", $SccAuth, "/", "security.microsoft.com")))

        if ($Xsrf) {
            $script:Int_Session.Cookies.Add((New-Object System.Net.Cookie("XSRF-TOKEN", $Xsrf, "/", "security.microsoft.com")))
        } else {
            # Fetch XSRF token via GET
            if ($TenantId) {
                $securityPortalUri = "https://security.microsoft.com/?tid=$TenantId"
            } else {
                $securityPortalUri = "https://security.microsoft.com/"
            }
            Write-Verbose "Obtaining XSRF token from $securityPortalUri"
            $null = Invoke-WebRequest -UseBasicParsing -ErrorAction SilentlyContinue `
                -WebSession $script:Int_Session -Method Get -Uri $securityPortalUri -Verbose:$false
            $xsrfCookie = $script:Int_Session.Cookies.GetCookies("https://security.microsoft.com")['xsrf-token']
            if (-not $xsrfCookie -or [string]::IsNullOrWhiteSpace($xsrfCookie.Value)) {
                throw "Failed to obtain XSRF-TOKEN cookie from security.microsoft.com. Verify the provided sccauth value."
            }
        }
    }

    if ($PSCmdlet.ParameterSetName -eq 'WebSession') {
        $script:Int_Session = $WebSession
    }

    # Extract XSRF-TOKEN from cookies and URL-decode it
    $xsrfCookie = $script:Int_Session.Cookies.GetCookies("https://security.microsoft.com")['xsrf-token']
    $xsrfValue = $null
    if ($xsrfCookie) {
        $xsrfValue = [System.Net.WebUtility]::UrlDecode($xsrfCookie.Value)
    }

    # Set headers
    [Hashtable]$script:Int_Headers = @{}
    if ($xsrfValue) {
        $script:Int_Headers["X-XSRF-TOKEN"] = $xsrfValue
    }

    # Set TenantId
    if (-not $TenantId) {
        # Retrieve TenantId from portal
        Write-Verbose "Retrieving TenantId from MDE portal"
        try {
            $tenantContext = Invoke-RestMethod `
                -Uri "https://security.microsoft.com/apiproxy/mtp/sccManagement/mgmt/TenantContext?realTime=true" `
                -ContentType "application/json" `
                -WebSession $script:Int_Session `
                -Headers $script:Int_Headers `
                -Verbose:$false
            $TenantId = $tenantContext.AuthInfo.TenantId
        } catch {
            Write-Warning "Could not auto-fetch TenantId: $($_.Exception.Message)"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TenantId)) {
        $script:Int_Headers["x-tid"] = $TenantId
        $script:Int_Headers["tenant-id"] = $TenantId
        $script:Int_TenantId = $TenantId
    }

    # Set XSRF expiry — if XSRF was provided directly (no portal refresh capability),
    # use session lifetime (~1 hour). Otherwise use 4-min TTL for portal-fetched tokens.
    if ($PSCmdlet.ParameterSetName -eq 'Manual' -and $Xsrf) {
        # Direct XSRF: valid for session lifetime, skip portal refresh
        $script:Int_XsrfExpiry = (Get-Date).AddHours(1)
    } else {
        $script:Int_XsrfExpiry = (Get-Date).AddMinutes(4)
    }

    Write-Host "[Auth] LaraC2 Shell connection settings created."
}
#endregion

#region -- Private: _Int_RefreshXsrf ----------------------------------------------
function _Int_RefreshXsrf {
    <#
    .SYNOPSIS
        Refreshes the XSRF token if it has expired (4-min TTL).
    #>
    if ((Get-Date) -le $script:Int_XsrfExpiry) { return }

    Write-Verbose "XSRF token expired, refreshing..."

    if (-not $script:Int_Session) {
        Write-Warning "No session available for XSRF refresh"
        return
    }

    $securityPortalUri = "https://security.microsoft.com/"
    if ($script:Int_TenantId) {
        $securityPortalUri = "https://security.microsoft.com/?tid=$($script:Int_TenantId)"
    }

    $null = Invoke-WebRequest -UseBasicParsing -ErrorAction SilentlyContinue `
        -WebSession $script:Int_Session -Method Get -Uri $securityPortalUri -Verbose:$false

    $xsrfCookie = $script:Int_Session.Cookies.GetCookies("https://security.microsoft.com")['xsrf-token']
    if ($xsrfCookie -and $xsrfCookie.Value) {
        $script:Int_Headers["X-XSRF-TOKEN"] = [System.Net.WebUtility]::UrlDecode($xsrfCookie.Value)
        Write-Verbose "XSRF token refreshed"
    } else {
        Write-Warning "Failed to refresh XSRF token"
    }

    $script:Int_XsrfExpiry = (Get-Date).AddMinutes(4)
}
#endregion

#region -- Private: _Int_HandleInterrupts -----------------------------------------
function _Int_HandleInterrupts {
    <#
    .SYNOPSIS
        Shared interrupt page handler for CmsiInterrupt, KmsiInterrupt, ConvergedSignIn.
        Used by both credential and passkey auth flows.
    #>
    param(
        [Parameter(Mandatory)]
        [Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        $AuthState,
        [switch]$IsPasskey,
        [switch]$UseKeyVault
    )

    if (-not $AuthState) { return $AuthState }

    $debug = $AuthState

    $interruptHandlers = @{
        "CmsiInterrupt" = @{
            Uri    = "https://login.microsoftonline.com/appverify"
            Method = "Post"
            Body   = { @{
                ContinueAuth    = "true"
                i19             = Get-Random -Minimum 1000 -Maximum 9999
                canary          = $debug.canary
                iscsrfspeedbump = "false"
                flowToken       = $debug.sFT
                hpgrequestid    = $debug.correlationId
                ctx             = $debug.sCtx
            } }
        }
        "KmsiInterrupt" = @{
            Uri    = "https://login.microsoftonline.com/kmsi"
            Method = "Post"
            Body   = { @{
                LoginOptions = 1
                type         = 28
                ctx          = $debug.sCtx
                hpgrequestid = $debug.correlationId
                flowToken    = $debug.sFT
                canary       = $debug.canary
                i19          = 4130
            } }
        }
        "ConvergedSignIn" = @{
            Uri    = {
                $sessionId = $null
                if ($null -ne $debug.arrSessions -and $null -ne $debug.arrSessions[0].id) {
                    $sessionId = $debug.arrSessions[0].id
                } else {
                    $sessionId = $debug.sessionId
                }
                "$($debug.urlLogin)&sessionid=$sessionId"
            }
            Method = "Get"
        }
    }

    $loopCount = 0
    $lastPageId = $null
    $authFailed = $false

    # Cross-applied from xdrlograider iter-13.9 (O1): when we exit the while
    # loop because the pgid is NOT in our $interruptHandlers map, capture the
    # pgid + sErrorCode + content snippet to a Write-Warning for diagnostics.
    # Live evidence (xdrlograider 2026-04-27): Entra introduces new interrupt
    # types over time (e.g. AADSTS399218 user-confirmation surface) that our
    # handler map doesn't yet cover. Without this warning, the auth chain
    # silently fails downstream with no actionable trail in App Insights.
    if ($debug -and $debug.pgid -and ($debug.pgid -notin $interruptHandlers.Keys)) {
        $sErrorCode = if ($debug.PSObject.Properties['sErrorCode']) { $debug.sErrorCode } else { '' }
        $sErrTxt    = if ($debug.PSObject.Properties['sErrTxt'])    { $debug.sErrTxt }    else { '' }
        $contentLen = if ($respFinalize -and $respFinalize.Content) { $respFinalize.Content.Length } else { 0 }
        Write-Warning ("Auth-Internal: UNKNOWN pgid '$($debug.pgid)' for UPN='$Username' (sErrorCode='$sErrorCode' sErrTxt='$sErrTxt' contentLen=$contentLen). " +
                       "Auth chain cannot proceed past this interrupt page. If this recurs, capture the HTML response and add a handler in `$interruptHandlers map.")
    }

    while ($debug -and $debug.pgid -in $interruptHandlers.Keys) {
        $currentPageId = $debug.pgid
        if ($currentPageId -eq $lastPageId -or ++$loopCount -gt 10) {
            $authFailed = $true
            Write-Verbose "Stuck in interrupt loop (lastPageId: $lastPageId, currentPageId: $currentPageId, loopCount: $loopCount)"
            break
        }
        $lastPageId = $currentPageId
        $handler = $interruptHandlers[$currentPageId]
        Write-Verbose "Handling interrupt: $currentPageId"

        $reqParams = @{
            Uri                = if ($handler.Uri -is [scriptblock]) { & $handler.Uri } else { $handler.Uri }
            Method             = $handler.Method
            WebSession         = $Session
            UseBasicParsing    = $true
            SkipHttpErrorCheck = $true
            MaximumRedirection = 10
            Verbose            = $false
        }
        if ($handler.Body) { $reqParams.Body = & $handler.Body }

        $respFinalize = Invoke-WebRequest @reqParams
        Start-Sleep -Milliseconds 300

        $debug = $null
        if ($respFinalize.Content -match '{(.*)}') {
            try {
                $debug = $Matches[0] | ConvertFrom-Json
                if (-not $debug.pgid) { break }
            } catch {
                break
            }
        } else {
            break
        }
    }

    if ($authFailed) {
        if ($IsPasskey) {
            $hint = if ($UseKeyVault) {
                "Key Vault signature validation failed. Verify Key Vault permissions (Crypto User / Sign), key name, and vault name."
            } else {
                "Passkey signature validation failed. Verify the credential ID and private key in the credential file."
            }
            throw "Authentication failed during passkey validation. $hint"
        } else {
            throw "Authentication failed: stuck in interrupt page loop. Verify credentials and MFA configuration."
        }
    }

    return $debug
}
#endregion

#region -- Private: _Int_ExtractEstsCookie ----------------------------------------
function _Int_ExtractEstsCookie {
    <#
    .SYNOPSIS
        Extracts the best ESTS cookie from the session's login.microsoftonline.com cookies.
        Prefers ESTSAUTHPERSISTENT, then ESTSAUTH, then ESTSAUTHLIGHT.
        Returns the longest cookie value, or $null if none found.
    #>
    param(
        [Parameter(Mandatory)]
        [Microsoft.PowerShell.Commands.WebRequestSession]$Session
    )

    $allCookies = $Session.Cookies.GetCookies("https://login.microsoftonline.com")
    Write-Verbose "Cookies present: $($allCookies.Name -join ', ')"

    $estsCookies = $allCookies | Where-Object Name -Like "ESTS*"
    if (-not $estsCookies) {
        return $null
    }

    # Pick the longest cookie (ESTSAUTHPERSISTENT is preferred when available)
    $bestCookie = @(
        $allCookies | Where-Object Name -EQ "ESTSAUTHPERSISTENT"
        $allCookies | Where-Object Name -EQ "ESTSAUTH"
        $allCookies | Where-Object Name -EQ "ESTSAUTHLIGHT"
    ) | Where-Object { $_ } | Sort-Object { $_.Value.Length } -Descending | Select-Object -First 1

    if ($bestCookie) {
        Write-Verbose "Obtained $($bestCookie.Name) cookie (length: $($bestCookie.Value.Length))"
        return $bestCookie.Value
    }

    return $null
}
#endregion
