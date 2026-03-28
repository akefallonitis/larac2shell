@{
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # We use Write-Host intentionally for colored shell output
        'PSAvoidUsingWriteHost',
        # Private functions use _ prefix naming convention by design
        'PSUseApprovedVerbs',
        # ShouldProcess not needed for our internal state functions
        'PSUseShouldProcessForStateChangingFunctions',
        # ConvertTo-SecureString used for internal auth flows
        'PSAvoidUsingConvertToSecureStringWithPlainText',
        # We use positional parameters in internal helpers for brevity
        'PSAvoidUsingPositionalParameters'
    )

    Rules = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('7.0')
        }
    }
}
