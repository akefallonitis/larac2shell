#Requires -Version 7.0
#Requires -Module Pester
<#
.SYNOPSIS
    Online integration tests for the MDE Live Response Shell.
    Requires a live MDE tenant with valid credentials.

.DESCRIPTION
    These tests make real API calls to the MDE tenant. They require:
    - A valid shell-config.json (or path set via LARAC2_CONFIG env var)
    - Network access to api.securitycenter.microsoft.com
    - App registration with Machine.Read, Machine.LiveResponse, Library.Manage permissions

.NOTES
    Run with: Invoke-Pester -Path ./tests/shell/LaraC2Shell.Online.Tests.ps1 -Output Detailed -Tag 'Online'
    Skip with: Invoke-Pester -Path ./tests/shell/ -ExcludeTag 'Online'
#>

BeforeAll {
    # Resolve config path
    $script:configPath = $env:LARAC2_CONFIG
    if (-not $script:configPath) {
        $script:configPath = Join-Path $PSScriptRoot '../../shell/config/shell-config.json'
    }

    $script:SkipAll = $false
    if (-not (Test-Path $script:configPath)) {
        $script:SkipAll = $true
        return
    }

    # Source modules in dependency order
    $shellRoot   = Join-Path $PSScriptRoot '../../shell'
    $modulesDir  = Join-Path $shellRoot 'modules'

    $script:ShellMode = 'official'

    foreach ($mod in @('Rate-Limiter','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
        . (Join-Path $modulesDir "$mod.ps1")
    }

    $script:Cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
    if ($script:Cfg.mode) {
        $script:ShellMode = $script:Cfg.mode
    }
}

# ═══════════════════════════════════════════════════════════════════
# 1. Official API Authentication
# ═══════════════════════════════════════════════════════════════════
Describe 'Official API Authentication' -Tag 'Online' {
    BeforeAll {
        if ($script:SkipAll) { return }
    }

    It 'should authenticate with client credentials' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because "No config file found at $script:configPath. Set LARAC2_CONFIG env var."
            return
        }
        if (-not $script:Cfg.official -or -not $script:Cfg.official.clientSecret) {
            Set-ItResult -Skipped -Because 'Official client credentials not configured'
            return
        }

        { Connect-MDEOfficial -Config $script:configPath } | Should -Not -Throw
        Test-OfficialConnected | Should -Be $true
    }

    It 'should return valid authorization headers' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $headers = Get-OfficialHeaders
        $headers | Should -Not -BeNullOrEmpty
        $headers.Authorization | Should -Match '^Bearer .+'
    }

    It 'should return the correct base URL' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }

        Get-OfficialBaseUrl | Should -BeExactly 'https://api.securitycenter.microsoft.com/api'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 2. Machine Listing
# ═══════════════════════════════════════════════════════════════════
Describe 'Machine Listing' -Tag 'Online' {
    It 'should list machines from the tenant' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines -Force
        $machines | Should -Not -BeNullOrEmpty
        $machines.Count | Should -BeGreaterThan 0
    }

    It 'should return machines with computerDnsName' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines
        $first = $machines | Select-Object -First 1
        $first.computerDnsName | Should -Not -BeNullOrEmpty
    }

    It 'should return machines with osPlatform' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines
        $first = $machines | Select-Object -First 1
        $first.osPlatform | Should -Not -BeNullOrEmpty
    }

    It 'should cache machines on subsequent calls' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $start = Get-Date
        $machines1 = Get-MDEMachines       # cached
        $machines2 = Get-MDEMachines       # cached
        $elapsed = ((Get-Date) - $start).TotalSeconds
        $elapsed | Should -BeLessThan 3    # cache should be near-instant
        $machines1.Count | Should -Be $machines2.Count
    }
}

# ═══════════════════════════════════════════════════════════════════
# 3. Library Listing
# ═══════════════════════════════════════════════════════════════════
Describe 'Library Listing' -Tag 'Online' {
    It 'should list library files without error' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        # May be empty but should not throw
        { Get-MDELibrary -Force } | Should -Not -Throw
    }

    It 'should return library files with fileName property' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $files = Get-MDELibrary -Force
        if ($files -and $files.Count -gt 0) {
            $first = $files | Select-Object -First 1
            $first.PSObject.Properties.Name | Should -Contain 'fileName'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 4. Library Upload + Delete
# ═══════════════════════════════════════════════════════════════════
Describe 'Library Upload and Delete' -Tag 'Online' {
    BeforeAll {
        $script:testFileName = 'larac2_pester_probe.ps1'
        $script:testFilePath = Join-Path ([System.IO.Path]::GetTempPath()) $script:testFileName
    }

    It 'should upload a test script to the library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        'Write-Output "LARAC2_PESTER_TEST_OK"' | Set-Content $script:testFilePath -Force
        { Add-MDELibraryFile -Path $script:testFilePath -Description 'Pester test probe' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should find the uploaded test script in library listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        # Allow a brief delay for propagation
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:testFileName }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should delete the test script from the library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        { Remove-MDELibraryFile -FileName $script:testFileName } | Should -Not -Throw
    }

    AfterAll {
        Remove-Item $script:testFilePath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 5. Command Execution
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Execution' -Tag 'Online' {
    BeforeAll {
        $script:targetMachine = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:targetMachine = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        }
    }

    It 'should execute whoami and return output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }
        if (-not $script:targetMachine) {
            Set-ItResult -Skipped -Because 'No active machine found in tenant'
            return
        }

        $results = Invoke-LRCommandOfficial `
            -MachineId $script:targetMachine.id `
            -Command @('whoami') `
            -OsPlatform $script:targetMachine.osPlatform `
            -TimeoutSeconds 120

        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -Be 'Succeeded'
        $results[0].Output | Should -Match 'system|authority|root'
    }

    It 'should execute hostname and return non-empty output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }
        if (-not $script:targetMachine) {
            Set-ItResult -Skipped -Because 'No active machine found in tenant'
            return
        }

        $results = Invoke-LRCommandOfficial `
            -MachineId $script:targetMachine.id `
            -Command @('hostname') `
            -OsPlatform $script:targetMachine.osPlatform `
            -TimeoutSeconds 120

        $results | Should -Not -BeNullOrEmpty
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should report failure for invalid commands gracefully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }
        if (-not $script:targetMachine) {
            Set-ItResult -Skipped -Because 'No active machine found in tenant'
            return
        }

        # Intentionally bad command -- should still complete (exit code != 0)
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:targetMachine.id `
            -Command @('nonexistent_command_12345') `
            -OsPlatform $script:targetMachine.osPlatform `
            -TimeoutSeconds 120

        $results | Should -Not -BeNullOrEmpty
        # The action should succeed (executor ran), but the command inside should fail
        $results[0].Status | Should -Be 'Succeeded'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 6. Action Listing
# ═══════════════════════════════════════════════════════════════════
Describe 'Action Listing' -Tag 'Online' {
    It 'should list actions without error' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines
        $target = $machines | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No machines in tenant'
            return
        }

        { Get-MDEActions -MachineId $target.id -StatusFilter @('All') } | Should -Not -Throw
    }

    It 'should return actions with expected properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines
        $target = $machines | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No machines in tenant'
            return
        }

        $actions = Get-MDEActions -MachineId $target.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions[0]
            $first.PSObject.Properties.Name | Should -Contain 'id'
            $first.PSObject.Properties.Name | Should -Contain 'status'
            $first.PSObject.Properties.Name | Should -Contain 'type'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 7. Internal API Auth (if configured)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Mode' -Tag 'Online', 'Internal' {
    BeforeAll {
        $script:internalConfigured = $false
        if (-not $script:SkipAll -and $script:Cfg.internal) {
            if ($script:Cfg.internal.totpSecret -or $script:Cfg.internal.estsCookie -or $script:Cfg.internal.passkeyPath) {
                $script:internalConfigured = $true
            }
        }
    }

    It 'should authenticate via internal API' {
        if ($script:SkipAll -or -not $script:internalConfigured) {
            Set-ItResult -Skipped -Because 'Internal mode not configured'
            return
        }

        $ic = $script:Cfg.internal
        $connectParams = @{}

        if ($ic.estsCookie) {
            $connectParams['EstsCookie'] = $ic.estsCookie
        } elseif ($ic.passkeyPath) {
            $connectParams['PasskeyPath'] = $ic.passkeyPath
        } else {
            if ($ic.username) { $connectParams['Username'] = $ic.username }
            if ($ic.totpSecret) { $connectParams['TotpSecret'] = $ic.totpSecret }
        }
        if ($ic.tenantId) { $connectParams['TenantId'] = $ic.tenantId }

        { Connect-MDEInternal @connectParams } | Should -Not -Throw
        Test-InternalConnected | Should -Be $true
    }

    It 'should list machines via internal API' {
        if ($script:SkipAll -or -not $script:internalConfigured -or -not (Test-InternalConnected)) {
            Set-ItResult -Skipped -Because 'Internal mode not connected'
            return
        }

        $script:ShellMode = 'internal'
        $machines = Get-MDEMachines -Force
        $machines | Should -Not -BeNullOrEmpty
        $machines.Count | Should -BeGreaterThan 0
        $script:ShellMode = 'official'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 8. Stub Upload Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Stub Upload Verification' -Tag 'Online' {
    It 'should have executor stubs in library after initialization' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        # Initialize stubs (will upload if missing, no-op if present)
        { Initialize-MDELibraryStubs } | Should -Not -Throw

        $files = Get-MDELibrary -Force
        $ps = $files | Where-Object { $_.fileName -eq 'executor_b64.ps1' }
        $sh = $files | Where-Object { $_.fileName -eq 'executor_b64.sh' }
        $ps | Should -Not -BeNullOrEmpty
        $sh | Should -Not -BeNullOrEmpty
    }

    It 'should have executor_raw.ps1 in library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $files = Get-MDELibrary
        $raw = $files | Where-Object { $_.fileName -eq 'executor_raw.ps1' }
        $raw | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 9. Rate Limiter Integration
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter Integration' -Tag 'Online' {
    It 'should track LR command timestamps after execution' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        # The LR timestamps queue should have entries from prior test runs
        # (if command execution tests ran first)
        $script:LRTimestamps | Should -Not -BeNullOrEmpty -Because 'Commands were executed in earlier tests'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 10. Multi-Command Batching
# ═══════════════════════════════════════════════════════════════════
Describe 'Multi-Command Batching' -Tag 'Online' {
    It 'should execute two commands in a single batch' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine found in tenant'
            return
        }

        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @('whoami', 'hostname') `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 180

        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 2
        $results[0].Index | Should -Be 0
        $results[1].Index | Should -Be 1
    }
}
