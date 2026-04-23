#Requires -Version 7.0
<#
.SYNOPSIS
    Cryptographic and encoding helpers for internal portal authentication.
    Ported from XDRInternals (Fabian Bader & Nathan McNulty) — used for TOTP, passkey, WebAuthn.
    These are pure functions with no HTTP calls or state.
#>

Set-StrictMode -Off

#region -- TOTP (RFC 6238) --------------------------------------------------------

function _Int_ComputeTotp {
    <#
    .SYNOPSIS
        Computes a TOTP code from a base32-encoded secret.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Secret,
        [int]$Digits = 6,
        [int]$Period = 30
    )

    # Decode base32
    $base32Chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    $cleanSecret = $Secret.ToUpper().TrimEnd('=') -replace '\s', ''
    $bits = ""
    foreach ($c in $cleanSecret.ToCharArray()) {
        $idx = $base32Chars.IndexOf($c)
        if ($idx -lt 0) { throw "Invalid base32 character: $c" }
        $bits += [Convert]::ToString($idx, 2).PadLeft(5, '0')
    }
    $keyBytes = [byte[]]::new([Math]::Floor($bits.Length / 8))
    for ($i = 0; $i -lt $keyBytes.Length; $i++) {
        $keyBytes[$i] = [Convert]::ToByte($bits.Substring($i * 8, 8), 2)
    }

    # Time counter
    $epoch = [long][Math]::Floor(([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) / $Period)
    $counterBytes = [BitConverter]::GetBytes($epoch)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($counterBytes) }

    # HMAC-SHA1
    $hmac = New-Object System.Security.Cryptography.HMACSHA1(, $keyBytes)
    try {
        $hash = $hmac.ComputeHash($counterBytes)
    }
    finally {
        $hmac.Dispose()
    }

    # Dynamic truncation (RFC 4226 §5.3)
    # All four bytes MUST be masked to 0xFF and explicitly cast to [int] before
    # shifting. Without -band 0xFF on bytes [offset+1..3], PowerShell byte->int
    # promotion in the -bor chain can produce wrong codes when any of those
    # bytes has the MSB set (values 0x80-0xFF). This bug manifests intermittently
    # depending on HMAC output — Entra rejects the resulting codes as
    # OathCodeIncorrect even when the seed is correct.
    $offset = $hash[$hash.Length - 1] -band 0x0F
    $code =
        (([int]$hash[$offset    ] -band 0x7F) -shl 24) -bor `
        (([int]$hash[$offset + 1] -band 0xFF) -shl 16) -bor `
        (([int]$hash[$offset + 2] -band 0xFF) -shl  8) -bor `
         ([int]$hash[$offset + 3] -band 0xFF)

    return ($code % [Math]::Pow(10, $Digits)).ToString().PadLeft($Digits, '0')
}

#endregion

#region -- Base64URL encoding -----------------------------------------------------

function _Int_ToBase64Url {
    param([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

function _Int_FromBase64Url {
    param([string]$Base64Url)
    $base64 = $Base64Url.Replace('-', '+').Replace('_', '/')
    $padding = (4 - ($base64.Length % 4)) % 4
    $base64 += '=' * $padding
    return [Convert]::FromBase64String($base64)
}

function _Int_UuidToBase64Url {
    param([string]$Uuid)
    if ($Uuid -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        return $Uuid
    }
    $hexString = $Uuid.Replace('-', '')
    $rawBytes = [byte[]]::new($hexString.Length / 2)
    for ($i = 0; $i -lt $hexString.Length; $i += 2) {
        $rawBytes[$i / 2] = [Convert]::ToByte($hexString.Substring($i, 2), 16)
    }
    $base64 = [Convert]::ToBase64String($rawBytes)
    return $base64.Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

#endregion

#region -- ECDSA / DER conversion -------------------------------------------------

function _Int_IeeeToDer {
    <#
    .SYNOPSIS
        Converts an IEEE P1363 ECDSA signature (64 bytes for ES256) to ASN.1 DER format.
    #>
    param([byte[]]$IeeeSignature)
    if ($IeeeSignature.Length -ne 64) {
        throw "Invalid IEEE P1363 signature length: $($IeeeSignature.Length). Expected 64 bytes for ES256."
    }
    $r = $IeeeSignature[0..31]
    $s = $IeeeSignature[32..63]
    while ($r.Length -gt 1 -and $r[0] -eq 0) { $r = $r[1..($r.Length - 1)] }
    while ($s.Length -gt 1 -and $s[0] -eq 0) { $s = $s[1..($s.Length - 1)] }
    if ($r[0] -ge 0x80) { $r = @(0) + $r }
    if ($s[0] -ge 0x80) { $s = @(0) + $s }
    $der = @(0x30, ($r.Length + $s.Length + 4), 0x02, $r.Length) + $r + @(0x02, $s.Length) + $s
    return [byte[]]$der
}

function _Int_NormalizePem {
    <#
    .SYNOPSIS
        Normalizes a private key string to proper PEM format with BEGIN/END markers.
    #>
    param([string]$PrivateKey)
    if ($PrivateKey.Trim() -match "^-----BEGIN PRIVATE KEY-----") {
        return $PrivateKey
    }
    $cleanKey = $PrivateKey.Trim() -replace "`r|`n|\s", ""
    $cleanKey = $cleanKey -replace "-", "+" -replace "_", "/"
    $wrappedKey = ""
    for ($i = 0; $i -lt $cleanKey.Length; $i += 64) {
        if ($i + 64 -lt $cleanKey.Length) {
            $wrappedKey += $cleanKey.Substring($i, 64) + "`n"
        } else {
            $wrappedKey += $cleanKey.Substring($i)
        }
    }
    return "-----BEGIN PRIVATE KEY-----`n$wrappedKey`n-----END PRIVATE KEY-----"
}

#endregion

#region -- WebAuthn authenticator data --------------------------------------------

function _Int_MakeAuthData {
    <#
    .SYNOPSIS
        Constructs WebAuthn authenticator data (37 bytes: rpIdHash + flags + signCount).
    #>
    param(
        [Parameter(Mandatory)][string]$RpId,
        [int]$SignCount = 0,
        [byte]$Flags = 0x05
    )
    $rpIdBytes = [System.Text.Encoding]::UTF8.GetBytes($RpId)
    $rpIdHash = [System.Security.Cryptography.SHA256]::HashData($rpIdBytes)
    $cntBytes = [BitConverter]::GetBytes([int]$SignCount)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($cntBytes) }
    $authData = [byte[]]::new(37)
    [Array]::Copy($rpIdHash, 0, $authData, 0, 32)
    $authData[32] = $Flags
    [Array]::Copy($cntBytes, 0, $authData, 33, 4)
    return $authData
}

#endregion

#region -- Passkey signature generation -------------------------------------------

function _Int_SignPasskey {
    <#
    .SYNOPSIS
        Generates a WebAuthn assertion signature using either a local PEM key or Azure Key Vault HSM.
    .OUTPUTS
        Hashtable with Signature (byte[]) and ClientData (byte[]).
    #>
    param(
        [Parameter(Mandatory)][string]$Challenge,
        [Parameter(Mandatory)][string]$Origin,
        [Parameter(Mandatory)][byte[]]$AuthDataBytes,
        [string]$PrivateKeyPem,
        $KeyVaultInfo,
        [string]$KeyVaultToken,
        [string]$KeyVaultApiVersion = '7.4'
    )
    $clientData = [ordered]@{
        challenge   = $Challenge
        crossOrigin = $false
        origin      = $Origin
        type        = "webauthn.get"
    }
    $clientJson = $clientData | ConvertTo-Json -Compress -Depth 10
    $clientBytes = [System.Text.Encoding]::UTF8.GetBytes($clientJson)
    $clientHash = [System.Security.Cryptography.SHA256]::HashData($clientBytes)
    $dataToSign = $AuthDataBytes + $clientHash
    $dataHash = [System.Security.Cryptography.SHA256]::HashData($dataToSign)

    if ($KeyVaultInfo -and $KeyVaultToken) {
        $dataBase64Url = _Int_ToBase64Url -Bytes $dataHash
        $signUri = "https://$($KeyVaultInfo.vaultName).vault.azure.net/keys/$($KeyVaultInfo.keyName)/sign?api-version=$KeyVaultApiVersion"
        $kvHeaders = @{ "Authorization" = "Bearer $KeyVaultToken"; "Content-Type" = "application/json" }
        $body = @{ alg = "ES256"; value = $dataBase64Url } | ConvertTo-Json

        $maxRetries = 3
        $retryDelay = 1000
        $sigBytes = $null
        for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
            try {
                $result = Invoke-RestMethod -Uri $signUri -Method POST -Headers $kvHeaders -Body $body -ErrorAction Stop
                if (-not $result.value) { throw "Key Vault returned empty signature" }
                $ieeeSignature = _Int_FromBase64Url -Base64Url $result.value
                if ($ieeeSignature.Length -ne 64) {
                    Write-Warning "Unexpected IEEE signature length: $($ieeeSignature.Length) bytes (expected 64)"
                }
                $sigBytes = _Int_IeeeToDer -IeeeSignature $ieeeSignature
                break
            } catch {
                Write-Warning "Key Vault sign attempt $attempt failed: $($_.Exception.Message)"
                if ($attempt -lt $maxRetries) {
                    Start-Sleep -Milliseconds $retryDelay
                    $retryDelay *= 2
                } else {
                    throw "Key Vault signing failed after $maxRetries attempts: $($_.Exception.Message)"
                }
            }
        }
        if (-not $sigBytes) { throw "Key Vault signing failed: no signature generated" }
    } else {
        $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
        try {
            $ecdsa.ImportFromPem($PrivateKeyPem)
            $sigBytes = $ecdsa.SignHash($dataHash, [System.Security.Cryptography.DSASignatureFormat]::Rfc3279DerSequence)
        } finally {
            $ecdsa.Dispose()
        }
    }

    return @{ Signature = $sigBytes; ClientData = $clientBytes }
}

#endregion

#region -- Azure Key Vault token acquisition --------------------------------------

function _Int_GetKvToken {
    <#
    .SYNOPSIS
        Obtains an Azure Key Vault access token.
        Tries (in order): Az module, Azure CLI, IMDS managed identity.
    #>
    param(
        [string]$KeyVaultTenantId,
        [string]$KeyVaultClientId
    )

    $resource = "https://vault.azure.net"

    # 1. Try Az module (Az.Accounts)
    if (Get-Command Get-AzAccessToken -ErrorAction SilentlyContinue) {
        try {
            $azParams = @{ ResourceUrl = $resource }
            if ($KeyVaultTenantId) { $azParams.TenantId = $KeyVaultTenantId }
            $azToken = Get-AzAccessToken @azParams -ErrorAction Stop
            $tokenValue = if ($azToken.Token -is [System.Security.SecureString]) {
                [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR(
                    [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($azToken.Token)
                )
            } else {
                $azToken.Token
            }
            return $tokenValue
        } catch {
            Write-Verbose "Az module token failed: $($_.Exception.Message)"
        }
    }

    # 2. Try Azure CLI
    if (Get-Command az -ErrorAction SilentlyContinue) {
        try {
            $azCliArgs = @("account", "get-access-token", "--resource", $resource, "--output", "json")
            if ($KeyVaultTenantId) { $azCliArgs += @("--tenant", $KeyVaultTenantId) }
            $azCliOutput = & az @azCliArgs 2>&1
            if ($LASTEXITCODE -eq 0) {
                $azCliToken = ($azCliOutput | Out-String) | ConvertFrom-Json
                return $azCliToken.accessToken
            }
        } catch {
            Write-Verbose "Azure CLI token failed: $($_.Exception.Message)"
        }
    }

    # 3. Try IMDS (managed identity)
    try {
        $imdsUrl = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$([uri]::EscapeDataString($resource))"
        if ($KeyVaultClientId) {
            $imdsUrl += "&client_id=$([uri]::EscapeDataString($KeyVaultClientId))"
        }
        $imdsResponse = Invoke-RestMethod -Uri $imdsUrl -Headers @{ Metadata = "true" } -TimeoutSec 3 -ErrorAction Stop
        return $imdsResponse.access_token
    } catch {
        Write-Verbose "IMDS token failed: $($_.Exception.Message)"
    }

    throw "Could not obtain Azure Key Vault access token. Sign in via Az module, Azure CLI, or run from an Azure resource with managed identity."
}

#endregion
