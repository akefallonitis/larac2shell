@{
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # We use Write-Host intentionally for colored shell output.
        'PSAvoidUsingWriteHost',

        # Private functions use _ prefix naming convention by design.
        'PSUseApprovedVerbs',

        # ShouldProcess not needed for our internal state functions.
        'PSUseShouldProcessForStateChangingFunctions',

        # ConvertTo-SecureString used for internal auth flows where the source
        # is already in-memory plaintext from the operator's interactive prompt.
        'PSAvoidUsingConvertToSecureStringWithPlainText',

        # We use positional parameters in internal helpers for brevity.
        'PSAvoidUsingPositionalParameters',

        # _Int_ConnectByCredential intentionally accepts Username+Password for
        # Entra credential auth flow; the same entry point also triggers the
        # plain-text parameter warning for the same reason.
        'PSAvoidUsingUsernameAndPasswordParams',
        'PSAvoidUsingPlainTextForPassword',

        # Empty catch blocks are used intentionally for non-fatal cleanup and
        # best-effort state updates (rate limiter, library cleanup, auth
        # fallback). Making any of these fail loudly would break the shell
        # for transient conditions they are specifically designed to ignore.
        'PSAvoidUsingEmptyCatchBlock',

        # Functions that return collections use plural nouns (Get-MDEMachines,
        # Get-MDEActions, Show-MDEMachines, etc.). This matches the MDE API
        # surface and how PowerShell itself handles collection-returning
        # cmdlets (Get-Process, Get-Service).
        'PSUseSingularNouns'
    )

    Rules = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('7.0')
        }
    }
}
