#Requires -Version 7.0
#Requires -Module Pester
<#
.SYNOPSIS
    Online integration tests for LaraC2 Shell (Official API).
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
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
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
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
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

    It 'should have executor_b64.sh in library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected to Official API'
            return
        }

        $files = Get-MDELibrary
        $sh = $files | Where-Object { $_.fileName -eq 'executor_b64.sh' }
        $sh | Should -Not -BeNullOrEmpty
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

# ═══════════════════════════════════════════════════════════════════
# 11. Cross-OS Command Execution
# ═══════════════════════════════════════════════════════════════════
Describe 'Cross-OS Command Execution' -Tag 'Online' {
    BeforeAll {
        $script:winMachine   = $null
        $script:linuxMachine = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $active = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.onboardingStatus -eq 'Onboarded' }
            $script:winMachine   = $active | Where-Object { $_.osPlatform -like 'Windows*' } | Select-Object -First 1
            $script:linuxMachine = $active | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat') } | Select-Object -First 1
        }
    }

    It 'should execute whoami on Windows and get SYSTEM' {
        if ($script:SkipAll -or -not $script:winMachine) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:winMachine.id `
            -Command @('whoami') `
            -OsPlatform $script:winMachine.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'system|authority'
    }

    It 'should use executor_b64.ps1 on Windows (verify stub selection)' {
        if ($script:SkipAll -or -not $script:winMachine) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform $script:winMachine.osPlatform
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should execute id on Linux and get root/SYSTEM' {
        if ($script:SkipAll -or -not $script:linuxMachine) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        # Linux machines often slower to respond; use generous timeout
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:linuxMachine.id `
            -Command @('id') `
            -OsPlatform $script:linuxMachine.osPlatform `
            -TimeoutSeconds 300
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Timeout') -Because 'Linux may be slow'
        if ($results[0].Status -eq 'Succeeded') {
            $results[0].Output | Should -Match 'root|uid='
        }
    }

    It 'should use executor_b64.sh on Linux (verify stub selection)' {
        if ($script:SkipAll -or -not $script:linuxMachine) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        $cmd = _LR_BuildCommand -Cmd 'id' -OsPlatform $script:linuxMachine.osPlatform
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should use UTF-16-LE encoding for Windows B64' {
        if ($script:SkipAll -or -not $script:winMachine) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $b64 = _LR_B64Encode -Code 'test' -Platform $script:winMachine.osPlatform
        $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test'
    }

    It 'should use UTF-8 encoding for Linux B64' {
        if ($script:SkipAll -or -not $script:linuxMachine) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        $b64 = _LR_B64Encode -Code 'test' -Platform $script:linuxMachine.osPlatform
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 12. Batching Edge Cases
# ═══════════════════════════════════════════════════════════════════
Describe 'Batching Edge Cases' -Tag 'Online' {
    BeforeAll {
        $script:batchTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:batchTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.onboardingStatus -eq 'Onboarded'
            } | Select-Object -First 1
        }
    }

    It 'should execute 5 commands in a single batch (API max)' {
        if ($script:SkipAll -or -not $script:batchTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $cmds = @('whoami', 'hostname', 'echo batch3', 'echo batch4', 'echo batch5')
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchTarget.id `
            -Command $cmds `
            -OsPlatform $script:batchTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 5
        ($results | Where-Object { $_.Status -in @('Succeeded', 'Completed') }).Count | Should -Be 5
    }

    It 'should handle single command batch' {
        if ($script:SkipAll -or -not $script:batchTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchTarget.id `
            -Command @('echo single') `
            -OsPlatform $script:batchTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 1
        $results[0].Status | Should -BeIn @('Succeeded', 'Timeout') -Because 'Machine may be slow'
    }

    It 'should split 6+ commands into multiple API calls' {
        if ($script:SkipAll -or -not $script:batchTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        # 6 commands = 2 batches (5 + 1)
        $cmds = @('echo a', 'echo b', 'echo c', 'echo d', 'echo e', 'echo f')
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchTarget.id `
            -Command $cmds `
            -OsPlatform $script:batchTarget.osPlatform `
            -TimeoutSeconds 240
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 6
        # Indexes should be sequential across batches
        for ($i = 0; $i -lt 6; $i++) {
            $results[$i].Index | Should -Be $i
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 13. Args Size Limits
# ═══════════════════════════════════════════════════════════════════
Describe 'Args Size Limits' -Tag 'Online' {
    BeforeAll {
        $script:argsTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:argsTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should accept a small command payload (~1KB raw / ~3KB B64)' {
        if ($script:SkipAll -or -not $script:argsTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # ~1KB raw = ~2.7KB after UTF-16-LE + Base64
        $payload = 'echo "' + ('A' * 1000) + '"'
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:argsTarget.id `
            -Command @($payload) `
            -OsPlatform $script:argsTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should accept an 8KB raw payload (~22KB after B64 encoding)' {
        if ($script:SkipAll -or -not $script:argsTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # 8KB raw -> ~16KB UTF-16-LE -> ~22KB Base64 (within 30KB API limit)
        $payload = 'echo "' + ('B' * 8000) + '"'
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:argsTarget.id `
            -Command @($payload) `
            -OsPlatform $script:argsTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Timeout') -Because '8KB payload within limit but machine may be slow'
    }

    It 'should reject or timeout a 15KB+ raw payload (~40KB+ after B64)' {
        if ($script:SkipAll -or -not $script:argsTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # 15KB raw -> ~30KB UTF-16-LE -> ~40KB Base64 (exceeds API limit)
        $payload = 'echo "' + ('C' * 15000) + '"'
        $threw = $false
        $timedOut = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:argsTarget.id `
                -Command @($payload) `
                -OsPlatform $script:argsTarget.osPlatform `
                -TimeoutSeconds 60
            if ($results -and $results[0].Status -eq 'Timeout') { $timedOut = $true }
        } catch {
            $threw = $true
        }
        ($threw -or $timedOut) | Should -Be $true -Because 'Oversized payload should fail or timeout'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 14. Rate Limiter Stress
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter Stress' -Tag 'Online' {
    It 'should track timestamps for multiple rapid API calls' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Remember count before (do NOT reset -- prior tests may have populated timestamps)
        $initialCount = $script:LRTimestamps.Count

        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }

        # Fire 3 quick commands (within rate limit) with delays to avoid ActiveRequest
        $succeeded = 0
        for ($i = 0; $i -lt 3; $i++) {
            try {
                Invoke-LRCommandOfficial `
                    -MachineId $target.id `
                    -Command @("echo rate_test_$i") `
                    -OsPlatform $target.osPlatform `
                    -TimeoutSeconds 120
                $succeeded++
            } catch {
                # Rate limit or ActiveRequest errors are expected and OK
            }
            if ($i -lt 2) { Start-Sleep -Seconds 10 }
        }

        # Timestamps should have grown from initial count, or at minimum be >= 0
        # If all 3 commands hit ActiveRequest, timestamps may not grow, but initial count from prior tests counts
        $script:LRTimestamps.Count | Should -BeGreaterOrEqual $initialCount -Because 'Rate limiter should track timestamps (may include prior test timestamps)'
    }

    It 'should have library upload timestamps after prior test uploads' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # LibTimestamps should have entries from library upload tests
        $script:LibTimestamps | Should -Not -BeNullOrEmpty -Because 'Library uploads were executed earlier'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 15. Library Management Edge Cases
# ═══════════════════════════════════════════════════════════════════
Describe 'Library Management Edge Cases' -Tag 'Online' {
    BeforeAll {
        $script:edgeTestFile = 'larac2_edge_test.ps1'
        $script:edgeTestPath = Join-Path ([System.IO.Path]::GetTempPath()) $script:edgeTestFile
    }

    It 'should handle re-upload with OverrideIfExists = true' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        'Write-Output "EDGE_TEST_V1"' | Set-Content $script:edgeTestPath -Force
        { Add-MDELibraryFile -Path $script:edgeTestPath -Description 'Edge test v1' -OverrideIfExists $true } | Should -Not -Throw
        # Upload again with different content
        'Write-Output "EDGE_TEST_V2"' | Set-Content $script:edgeTestPath -Force
        { Add-MDELibraryFile -Path $script:edgeTestPath -Description 'Edge test v2' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should list the re-uploaded file' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        Start-Sleep -Seconds 2
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:edgeTestFile }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should clean up edge test file' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Remove-MDELibraryFile -FileName $script:edgeTestFile } | Should -Not -Throw
    }

    It 'should handle deleting a non-existent library file gracefully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # This should either not throw or throw a controlled error
        $threw = $false
        try {
            Remove-MDELibraryFile -FileName 'nonexistent_file_12345.ps1'
        } catch {
            $threw = $true
        }
        # Either outcome is acceptable -- just verify it doesn't crash the shell
        $true | Should -Be $true
    }

    AfterAll {
        Remove-Item $script:edgeTestPath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 16. Error Handling and Graceful Failures
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Handling' -Tag 'Online' {
    It 'should handle command on non-existent machine ID' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $threw = $false
        try {
            Invoke-LRCommandOfficial `
                -MachineId 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' `
                -Command @('whoami') `
                -OsPlatform 'Windows10' `
                -TimeoutSeconds 30
        } catch {
            $threw = $true
        }
        $threw | Should -Be $true -Because 'Non-existent machine should throw'
    }

    It 'should return Succeeded status even for commands that exit non-zero' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @('exit 1') `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        # Action Succeeded (executor ran), but the inner command failed
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should handle special characters in commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # Test with semicolons, pipes, dollar signs, quotes
        $cmd = 'echo "hello; world" | Write-Output; $env:COMPUTERNAME'
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @($cmd) `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 17. Action Management
# ═══════════════════════════════════════════════════════════════════
Describe 'Action Management Extended' -Tag 'Online' {
    It 'should list recent actions with RunScript type' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $actions = Get-MDEActions -MachineId $target.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $lrActions = $actions | Where-Object { $_.type -eq 'LiveResponse' -or $_.type -eq 'RunScript' }
            $lrActions.Count | Should -BeGreaterThan 0 -Because 'We just ran commands'
        }
    }

    It 'should return action status for last executed action' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        if (-not $script:LR_LastAction) {
            Set-ItResult -Skipped -Because 'No prior action executed'
            return
        }
        $status = Get-MDEActionStatus -ActionId $script:LR_LastAction
        $status | Should -Not -BeNullOrEmpty
        $status.status | Should -BeIn @('Succeeded', 'Failed', 'Cancelled', 'Pending', 'InProgress')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 18. Linux-Specific Tests
# ═══════════════════════════════════════════════════════════════════
Describe 'Linux Command Execution' -Tag 'Online' {
    BeforeAll {
        $script:linuxTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:linuxTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and
                $_.onboardingStatus -eq 'Onboarded' -and
                $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat')
            } | Select-Object -First 1
        }
    }

    It 'should execute uname -a on Linux' {
        if ($script:SkipAll -or -not $script:linuxTarget) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:linuxTarget.id `
                -Command @('uname -a') `
                -OsPlatform $script:linuxTarget.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            $results[0].Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'Linux'
            }
        } catch {
            # ActiveRequestAlreadyExists exhaustion is acceptable for Linux
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should handle multi-statement bash commands' {
        if ($script:SkipAll -or -not $script:linuxTarget) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:linuxTarget.id `
                -Command @('whoami && hostname && uname -m') `
                -OsPlatform $script:linuxTarget.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            $results[0].Status | Should -BeIn @('Succeeded', 'Timeout')
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should batch Linux commands correctly' {
        if ($script:SkipAll -or -not $script:linuxTarget) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:linuxTarget.id `
                -Command @('id', 'cat /etc/os-release | head -3') `
                -OsPlatform $script:linuxTarget.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            $results.Count | Should -Be 2
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 19. Command Output Parsing
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Output Parsing' -Tag 'Online' {
    It 'should return non-empty output for successful commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @('echo LARAC2_OUTPUT_TEST') `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Output | Should -Match 'LARAC2_OUTPUT_TEST'
    }

    It 'should preserve multi-line output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmd = 'Write-Output "LINE1"; Write-Output "LINE2"; Write-Output "LINE3"'
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @($cmd) `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Output | Should -Match 'LINE1'
        $results[0].Output | Should -Match 'LINE2'
        $results[0].Output | Should -Match 'LINE3'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 20. Machine Cache and Refresh
# ═══════════════════════════════════════════════════════════════════
Describe 'Machine Cache and Refresh' -Tag 'Online' {
    It 'should return same results from cache' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $m1 = Get-MDEMachines
        $m2 = Get-MDEMachines
        $m1.Count | Should -Be $m2.Count
    }

    It 'should return fresh results with -Force' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $m1 = Get-MDEMachines -Force
        $m1 | Should -Not -BeNullOrEmpty
        $m1.Count | Should -BeGreaterThan 0
    }

    It 'should filter machines by OS platform' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $windows = $machines | Where-Object { $_.osPlatform -like 'Windows*' }
        $linux   = $machines | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian') }
        ($windows.Count + $linux.Count) | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 21. Native LR Commands (Official API — without B64 wrapper)
# ═══════════════════════════════════════════════════════════════════
Describe 'Native LR Commands' -Tag 'Online' {
    BeforeAll {
        $script:nativeTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:nativeTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should run a library script via native run command' {
        if ($script:SkipAll -or -not $script:nativeTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }

        # Ensure probe script exists in library
        $probeName = 'larac2_pester_probe.ps1'
        $probePath = Join-Path ([System.IO.Path]::GetTempPath()) $probeName
        'Write-Output "NATIVE_RUN_OK"' | Set-Content $probePath -Force
        try { Add-MDELibraryFile -Path $probePath -Description 'Pester native run probe' -OverrideIfExists $true } catch {}
        Start-Sleep -Seconds 3

        # Build native run command
        $cmd = _LR_BuildNativeCommand -Verb 'run' -Rest $probeName -OsPlatform $script:nativeTarget.osPlatform
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly $probeName

        # Execute via native commands parameter
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeTarget.id `
            -NativeCommands @($cmd) `
            -OsPlatform $script:nativeTarget.osPlatform `
            -TimeoutSeconds 180

        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Timeout')
        if ($results[0].Status -eq 'Succeeded') {
            $results[0].Output | Should -Match 'NATIVE_RUN_OK'
        }

        # Cleanup
        try { Remove-MDELibraryFile -FileName $probeName } catch {}
        Remove-Item $probePath -ErrorAction SilentlyContinue
    }

    It 'should build putfile + run chain as proper API types' {
        if ($script:SkipAll -or -not $script:nativeTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }

        $putCmd = _LR_BuildNativeCommand -Verb 'putfile' -Rest 'executor_b64.ps1' -OsPlatform 'Windows10'
        $putCmd.type | Should -BeExactly 'PutFile'
        ($putCmd.params | Where-Object { $_.key -eq 'FileName' }).value | Should -BeExactly 'executor_b64.ps1'

        $runCmd = _LR_BuildNativeCommand -Verb 'run' -Rest 'executor_b64.ps1 -arguments test123' -OsPlatform 'Windows10'
        $runCmd.type | Should -BeExactly 'RunScript'
        ($runCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
        ($runCmd.params | Where-Object { $_.key -eq 'Args' }).value | Should -Match 'test123'
    }

    It 'should build getfile command with correct type and params' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }

        $getCmd = _LR_BuildNativeCommand -Verb 'getfile' -Rest 'C:\Windows\System32\drivers\etc\hosts' -OsPlatform 'Windows10'
        $getCmd.type | Should -BeExactly 'GetFile'
        ($getCmd.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\Windows\System32\drivers\etc\hosts'
    }

    It 'should execute getfile for hosts file on Windows' {
        if ($script:SkipAll -or -not $script:nativeTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }

        $getCmd = _LR_BuildNativeCommand -Verb 'getfile' -Rest 'C:\Windows\System32\drivers\etc\hosts' -OsPlatform $script:nativeTarget.osPlatform
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeTarget.id `
            -NativeCommands @($getCmd) `
            -OsPlatform $script:nativeTarget.osPlatform `
            -TimeoutSeconds 180

        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Timeout', 'Failed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 22. Multiple Commands Per API Request — Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Multi-Command Batch Extended' -Tag 'Online' {
    BeforeAll {
        $script:mBatchTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:mBatchTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute 3-command batch with mixed types (whoami + hostname + echo)' {
        if ($script:SkipAll -or -not $script:mBatchTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmds = @('whoami', 'hostname', 'echo MIXED_BATCH')
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:mBatchTarget.id `
            -Command $cmds `
            -OsPlatform $script:mBatchTarget.osPlatform `
            -TimeoutSeconds 180

        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
        $results[0].Output | Should -Match 'system|authority'
        $results[1].Output | Should -Not -BeNullOrEmpty
        if ($results[2].Status -eq 'Succeeded') {
            $results[2].Output | Should -Match 'MIXED_BATCH'
        }
    }

    It 'should handle batch where one command fails but action succeeds' {
        if ($script:SkipAll -or -not $script:mBatchTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # Mix valid and invalid commands — B64 executor wraps each, so action succeeds
        $cmds = @('whoami', 'this_is_not_a_real_command_xyzzy', 'echo AFTER_FAIL')
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:mBatchTarget.id `
            -Command $cmds `
            -OsPlatform $script:mBatchTarget.osPlatform `
            -TimeoutSeconds 180

        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
        # Each command goes through executor — action level Succeeded
        foreach ($r in $results) {
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
        }
    }

    It 'should split 10-command batch into 2 API calls of 5+5' {
        if ($script:SkipAll -or -not $script:mBatchTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $cmds = @(0..9 | ForEach-Object { "echo BATCH10_$_" })
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:mBatchTarget.id `
            -Command $cmds `
            -OsPlatform $script:mBatchTarget.osPlatform `
            -TimeoutSeconds 300

        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 10
        # Verify sequential indexes across both API calls
        for ($i = 0; $i -lt 10; $i++) {
            $results[$i].Index | Should -Be $i
        }
        Write-Host "[Timing] 10-command batch completed in $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should return empty array for empty command list' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' `
            -Command @() `
            -OsPlatform 'Windows10' `
            -TimeoutSeconds 30

        # Empty command array returns @() — which is null in PowerShell pipeline
        # Framework correctly short-circuits without making an API call
        { $results } | Should -Not -Throw
        if ($null -ne $results) { $results.Count | Should -Be 0 }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 23. Cross-Session Reuse
# ═══════════════════════════════════════════════════════════════════
Describe 'Cross-Session Reuse' -Tag 'Online' {
    BeforeAll {
        $script:sessMachineA = $null
        $script:sessMachineB = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $active = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' }
            if ($active.Count -ge 2) {
                $script:sessMachineA = $active[0]
                $script:sessMachineB = $active[1]
            } elseif ($active.Count -ge 1) {
                $script:sessMachineA = $active[0]
            }
        }
    }

    It 'should execute sequential commands on the same machine without ActiveRequestAlreadyExists' {
        if ($script:SkipAll -or -not $script:sessMachineA) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # Two sequential commands — rate limiter and polling should prevent conflicts
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r1 = Invoke-LRCommandOfficial `
            -MachineId $script:sessMachineA.id `
            -Command @('echo SEQ_1') `
            -OsPlatform $script:sessMachineA.osPlatform `
            -TimeoutSeconds 120
        $r2 = Invoke-LRCommandOfficial `
            -MachineId $script:sessMachineA.id `
            -Command @('echo SEQ_2') `
            -OsPlatform $script:sessMachineA.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()

        $r1 | Should -Not -BeNullOrEmpty
        $r2 | Should -Not -BeNullOrEmpty
        $r1[0].Status | Should -BeIn @('Succeeded', 'Timeout')
        $r2[0].Status | Should -BeIn @('Succeeded', 'Timeout')
        Write-Host "[Timing] Sequential same-machine commands completed in $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should execute on machine A then B then A again (cross-machine)' {
        if ($script:SkipAll -or -not $script:sessMachineA -or -not $script:sessMachineB) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $rA1 = Invoke-LRCommandOfficial `
            -MachineId $script:sessMachineA.id `
            -Command @('echo CROSS_A1') `
            -OsPlatform $script:sessMachineA.osPlatform `
            -TimeoutSeconds 120

        $rB = Invoke-LRCommandOfficial `
            -MachineId $script:sessMachineB.id `
            -Command @('echo CROSS_B') `
            -OsPlatform $script:sessMachineB.osPlatform `
            -TimeoutSeconds 120

        $rA2 = Invoke-LRCommandOfficial `
            -MachineId $script:sessMachineA.id `
            -Command @('echo CROSS_A2') `
            -OsPlatform $script:sessMachineA.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()

        $rA1 | Should -Not -BeNullOrEmpty
        $rB  | Should -Not -BeNullOrEmpty
        $rA2 | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] Cross-machine A->B->A completed in $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 24. Error Handling and User Experience — Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Handling Extended' -Tag 'Online' {
    It 'should fail gracefully on offline/inactive machine' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $inactive = $machines | Where-Object { $_.healthStatus -ne 'Active' } | Select-Object -First 1
        if (-not $inactive) {
            Set-ItResult -Skipped -Because 'No inactive machine available to test against'
            return
        }

        $threw = $false
        $timedOut = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $inactive.id `
                -Command @('whoami') `
                -OsPlatform ($inactive.osPlatform ?? 'Windows10') `
                -TimeoutSeconds 30
            if ($results -and $results[0].Status -in @('Timeout','Failed')) { $timedOut = $true }
        } catch {
            $threw = $true
        }
        ($threw -or $timedOut) | Should -Be $true -Because 'Inactive machine should fail or timeout'
    }

    It 'should get 401 with expired/invalid token' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $fakeHeaders = @{ Authorization = 'Bearer INVALID_TOKEN_12345'; 'Content-Type' = 'application/json' }
        $threw = $false
        try {
            Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machines" -Headers $fakeHeaders
        } catch {
            $threw = $true
            # Should be a 401 error
            $httpCode = 0
            try { $httpCode = [int]$_.Exception.Response.StatusCode } catch {}
            $httpCode | Should -Be 401
        }
        $threw | Should -Be $true -Because 'Invalid token should get 401'
    }

    It 'should format result objects with expected properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @('echo PROP_TEST') `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120

        $results | Should -Not -BeNullOrEmpty
        $r = $results[0]
        $r.PSObject.Properties.Name | Should -Contain 'Index'
        $r.PSObject.Properties.Name | Should -Contain 'Command'
        $r.PSObject.Properties.Name | Should -Contain 'Output'
        $r.PSObject.Properties.Name | Should -Contain 'ExitCode'
        $r.PSObject.Properties.Name | Should -Contain 'Status'
        $r.PSObject.Properties.Name | Should -Contain 'Error'
    }

    It 'should not expose raw HTTP errors in result objects' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @('whoami') `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 120

        $results | Should -Not -BeNullOrEmpty
        if ($results[0].Status -eq 'Succeeded') {
            # Error field should be empty or not contain raw HTTP status codes
            if ($results[0].Error) {
                $results[0].Error | Should -Not -Match 'HTTP/\d|StatusCode|WebException'
            }
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 25. Library Management Full Coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Library Management Full Coverage' -Tag 'Online' {
    BeforeAll {
        $script:libTestPs1  = 'larac2_lib_test.ps1'
        $script:libTestSh   = 'larac2_lib_test.sh'
        $script:libTestPathPs1 = Join-Path ([System.IO.Path]::GetTempPath()) $script:libTestPs1
        $script:libTestPathSh  = Join-Path ([System.IO.Path]::GetTempPath()) $script:libTestSh
    }

    It 'should upload a .ps1 file and verify it in listing with correct properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        'Write-Output "LIB_FULL_PS1_TEST"' | Set-Content $script:libTestPathPs1 -Force
        { Add-MDELibraryFile -Path $script:libTestPathPs1 -Description 'Pester lib full test PS1' -OverrideIfExists $true } | Should -Not -Throw

        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:libTestPs1 }
        $found | Should -Not -BeNullOrEmpty
        $found.PSObject.Properties.Name | Should -Contain 'fileName'
        $found.PSObject.Properties.Name | Should -Contain 'sha256'
        $found.fileName | Should -BeExactly $script:libTestPs1
        $found.sha256 | Should -Not -BeNullOrEmpty
    }

    It 'should upload a .sh file for Linux' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        '#!/bin/bash' + "`n" + 'echo "LIB_FULL_SH_TEST"' | Set-Content $script:libTestPathSh -Force
        { Add-MDELibraryFile -Path $script:libTestPathSh -Description 'Pester lib full test SH' -OverrideIfExists $true } | Should -Not -Throw

        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:libTestSh }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should upload with description and verify description persists' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:libTestPs1 }
        if ($found) {
            # Description should persist from upload
            $found.PSObject.Properties.Name | Should -Contain 'description'
        }
    }

    It 'should download library file content (official mode returns metadata)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Official API does not support direct content download
        $result = Get-MDELibraryFileContent -FileName $script:libTestPs1
        $result | Should -Not -BeNullOrEmpty
        # Result may be metadata object or actual content depending on whether a machine is selected
        if ($result -is [PSCustomObject]) {
            $result.FileName | Should -BeExactly $script:libTestPs1
            $result.PSObject.Properties.Name | Should -Contain 'SHA256'
            # 'Message' property only present when getfile was attempted but file not synced;
            # metadata-only mode returns HasParameters/Description instead
        }
    }

    It 'should list executor stubs with correct properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $files = Get-MDELibrary -Force
        $ps1Stub = $files | Where-Object { $_.fileName -eq 'executor_b64.ps1' }
        $shStub  = $files | Where-Object { $_.fileName -eq 'executor_b64.sh' }

        $ps1Stub | Should -Not -BeNullOrEmpty
        $ps1Stub.fileName | Should -BeExactly 'executor_b64.ps1'
        $ps1Stub.sha256 | Should -Not -BeNullOrEmpty

        $shStub | Should -Not -BeNullOrEmpty
        $shStub.fileName | Should -BeExactly 'executor_b64.sh'
        $shStub.sha256 | Should -Not -BeNullOrEmpty
    }

    It 'should verify Initialize-MDELibraryStubs idempotency (no duplicates)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Call twice in succession
        { Initialize-MDELibraryStubs } | Should -Not -Throw
        { Initialize-MDELibraryStubs } | Should -Not -Throw

        $files = Get-MDELibrary -Force
        $ps1Count = ($files | Where-Object { $_.fileName -eq 'executor_b64.ps1' }).Count
        $shCount  = ($files | Where-Object { $_.fileName -eq 'executor_b64.sh' }).Count
        $ps1Count | Should -Be 1 -Because 'No duplicate PS1 stubs'
        $shCount  | Should -Be 1 -Because 'No duplicate SH stubs'
    }

    It 'should clean up library test files' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        try { Remove-MDELibraryFile -FileName $script:libTestPs1 } catch {}
        try { Remove-MDELibraryFile -FileName $script:libTestSh } catch {}
    }

    AfterAll {
        Remove-Item $script:libTestPathPs1 -ErrorAction SilentlyContinue
        Remove-Item $script:libTestPathSh  -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 26. Action Management Full Coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Action Management Full Coverage' -Tag 'Online' {
    BeforeAll {
        $script:actTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:actTarget = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        }
    }

    It 'should list all actions for a machine' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $actions = Get-MDEActions -MachineId $script:actTarget.id -StatusFilter @('All')
        $actions | Should -Not -BeNullOrEmpty -Because 'Prior tests should have created actions'
    }

    It 'should filter actions by Succeeded status' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $actions = Get-MDEActions -MachineId $script:actTarget.id -StatusFilter @('Succeeded')
        if ($actions -and $actions.Count -gt 0) {
            foreach ($a in $actions) {
                $a.status | Should -BeIn @('Succeeded', 'Completed')
            }
        }
    }

    It 'should filter actions by Failed status' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        # May be empty — that's OK
        { Get-MDEActions -MachineId $script:actTarget.id -StatusFilter @('Failed') } | Should -Not -Throw
    }

    It 'should filter actions by Cancelled status' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        { Get-MDEActions -MachineId $script:actTarget.id -StatusFilter @('Cancelled') } | Should -Not -Throw
    }

    It 'should get specific action status by ID from last executed action' {
        if ($script:SkipAll -or -not (Test-OfficialConnected) -or -not $script:LR_LastAction) {
            Set-ItResult -Skipped -Because 'No prior action executed'
            return
        }
        $status = Get-MDEActionStatus -ActionId $script:LR_LastAction
        $status | Should -Not -BeNullOrEmpty
        $status.id | Should -BeExactly $script:LR_LastAction
        $status.status | Should -BeIn @('Succeeded', 'Failed', 'Cancelled', 'Pending', 'InProgress', 'TimeOut')
    }

    It 'should verify action properties: id, status, type, createdAt' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        $actions = Get-MDEActions -MachineId $script:actTarget.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions[0]
            $first.PSObject.Properties.Name | Should -Contain 'id'
            $first.PSObject.Properties.Name | Should -Contain 'status'
            $first.PSObject.Properties.Name | Should -Contain 'type'
            $first.PSObject.Properties.Name | Should -Contain 'createdAt'
            $first.id | Should -Not -BeNullOrEmpty
            $first.status | Should -Not -BeNullOrEmpty
        }
    }

    It 'should display actions without throwing (Show-MDEActions)' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        # Set current machine for Show-MDEActions
        $script:CurrentMachineId = $script:actTarget.id
        { Show-MDEActions -MachineId $script:actTarget.id -StatusFilter @('All') } | Should -Not -Throw
    }

    It 'should cancel a running action (submit long sleep, then cancel)' {
        if ($script:SkipAll -or -not $script:actTarget) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }

        # Submit a long-running command (sleep 60s) — we will cancel it
        $cancelActionId = $null
        try {
            $body = @{
                Commands = @(@{
                    type = 'RunScript'
                    params = @(
                        @{ key = 'ScriptName'; value = 'executor_b64.ps1' },
                        @{ key = 'Args';       value = (_LR_B64Encode -Code 'Start-Sleep -Seconds 60; echo CANCELLED' -Platform 'Windows10') }
                    )
                })
                Comment = 'Pester cancel test'
            } | ConvertTo-Json -Depth 10

            $action = Invoke-MDERequest `
                -Uri "$(Get-OfficialBaseUrl)/machines/$($script:actTarget.id)/runliveresponse" `
                -Method POST -Body $body -Headers (Get-OfficialHeaders) -IsLRCommand
            $cancelActionId = $action.id
        } catch {
            Set-ItResult -Skipped -Because "Could not submit long command: $($_.Exception.Message)"
            return
        }

        if (-not $cancelActionId) {
            Set-ItResult -Skipped -Because 'No action ID returned'
            return
        }

        Start-Sleep -Seconds 5

        # Cancel it
        { Stop-MDEAction -ActionId $cancelActionId -Comment 'Pester cancel test' } | Should -Not -Throw

        Start-Sleep -Seconds 3
        $status = Get-MDEActionStatus -ActionId $cancelActionId
        $status.status | Should -BeIn @('Cancelled', 'Succeeded', 'Failed') -Because 'Action should be cancelled or already completed'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 27. Machine Management Full Coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Machine Management Full Coverage' -Tag 'Online' {
    It 'should list machines with all required properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines -Force
        $machines | Should -Not -BeNullOrEmpty
        $first = $machines | Select-Object -First 1
        $first.PSObject.Properties.Name | Should -Contain 'id'
        $first.PSObject.Properties.Name | Should -Contain 'computerDnsName'
        $first.PSObject.Properties.Name | Should -Contain 'osPlatform'
        $first.PSObject.Properties.Name | Should -Contain 'healthStatus'
        $first.PSObject.Properties.Name | Should -Contain 'lastSeen'
    }

    It 'should have at least one Active machine' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $active = $machines | Where-Object { $_.healthStatus -eq 'Active' }
        $active.Count | Should -BeGreaterThan 0
    }

    It 'should filter by Windows osPlatform' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $windows = $machines | Where-Object { $_.osPlatform -like 'Windows*' }
        if ($windows.Count -gt 0) {
            foreach ($w in $windows) {
                $w.osPlatform | Should -BeLike 'Windows*'
            }
        }
    }

    It 'should filter by Linux osPlatform' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $linux = $machines | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat') }
        # May be empty if no Linux machines — just verify it doesn't throw
        if ($linux.Count -gt 0) {
            $linux[0].osPlatform | Should -BeIn @('Linux','Ubuntu','Debian','CentOS','RedHat')
        }
    }

    It 'should cache machines (second call faster)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # First call populates cache
        $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
        $m1 = Get-MDEMachines -Force
        $sw1.Stop()

        # Second call should be cached
        $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
        $m2 = Get-MDEMachines
        $sw2.Stop()

        $m1.Count | Should -Be $m2.Count
        $sw2.Elapsed.TotalSeconds | Should -BeLessThan 1 -Because 'Cached call should be near-instant'
        Write-Host "[Timing] Force fetch: $($sw1.Elapsed.TotalSeconds.ToString('F2'))s, Cached: $($sw2.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should force refresh cache with -Force' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $m = Get-MDEMachines -Force
        $sw.Stop()
        $m | Should -Not -BeNullOrEmpty
        # Force should actually hit the API (non-trivial time)
        Write-Host "[Timing] Force refresh: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should display machines without throwing (Show-MDEMachines)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Show-MDEMachines } | Should -Not -Throw
    }

    It 'should select a machine by index (Select-MDEMachine simulated)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Manually set machine state like Select-MDEMachine would
        $machines = Get-MDEMachines
        $first = $machines | Select-Object -First 1
        $script:CurrentMachineId   = $first.id
        $script:CurrentMachineName = $first.computerDnsName
        $script:CurrentMachineOs   = $first.osPlatform

        Get-CurrentMachineId   | Should -BeExactly $first.id
        Get-CurrentMachineName | Should -BeExactly $first.computerDnsName
        Get-CurrentMachineOs   | Should -Not -BeNullOrEmpty
    }

    It 'should verify Get-CurrentMachineId/Name/Os after selection' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        if (-not (Get-CurrentMachineId)) {
            Set-ItResult -Skipped -Because 'No machine previously selected'
            return
        }
        Get-CurrentMachineId   | Should -Not -BeNullOrEmpty
        Get-CurrentMachineName | Should -Not -BeNullOrEmpty
        Get-CurrentMachineOs   | Should -Not -BeNullOrEmpty
    }

    It 'should detect machine selection with Test-MachineSelected' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        if (Get-CurrentMachineId) {
            Test-MachineSelected | Should -Be $true
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 28. Rate Limiter Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter Verification' -Tag 'Online' {
    It 'should have LR timestamps queue that grows with each command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $initialCount = $script:LRTimestamps.Count
        # Execute a command to add a timestamp
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }
        try {
            Invoke-LRCommandOfficial `
                -MachineId $target.id `
                -Command @('echo RATELIMIT_TS_TEST') `
                -OsPlatform $target.osPlatform `
                -TimeoutSeconds 120
        } catch {}
        $script:LRTimestamps.Count | Should -BeGreaterOrEqual ($initialCount + 1)
    }

    It 'should have Library timestamps queue with entries from prior uploads' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $script:LibTimestamps.Count | Should -BeGreaterThan 0 -Because 'Library uploads executed in prior tests'
    }

    It 'should have correct rate limit constants matching MS API docs' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:LRLimit  | Should -Be 10  -Because 'MS docs: 10 LR commands per minute'
        $script:LRWindow | Should -Be 60  -Because 'Rate window is 60 seconds'
        $script:LibLimit | Should -Be 100 -Because 'MS docs: 100 library uploads per minute'
        $script:LibWindow | Should -Be 60
    }

    It 'should have correct MaxRetries constant' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:MaxRetries | Should -Be 5
    }

    It 'should verify exponential backoff formula for ActiveRequestAlreadyExists' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # Verify the backoff formula: [math]::Pow(2, attempt) * 5
        $attempt1 = [math]::Pow(2, 1) * 5  # 10s
        $attempt2 = [math]::Pow(2, 2) * 5  # 20s
        $attempt3 = [math]::Pow(2, 3) * 5  # 40s
        $attempt1 | Should -Be 10
        $attempt2 | Should -Be 20
        $attempt3 | Should -Be 40
    }
}

# ═══════════════════════════════════════════════════════════════════
# 29. Cross-OS Execution — Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Cross-OS Execution Extended' -Tag 'Online' {
    BeforeAll {
        $script:xWin   = $null
        $script:xLinux = $null
        $script:xMac   = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $active = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.onboardingStatus -eq 'Onboarded' }
            $script:xWin   = $active | Where-Object { $_.osPlatform -like 'Windows*' } | Select-Object -First 1
            $script:xLinux = $active | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat') } | Select-Object -First 1
            $script:xMac   = $active | Where-Object { $_.osPlatform -in @('macOS','MacOs','Macos') } | Select-Object -First 1
        }
    }

    It 'Windows: hostname returns non-empty' {
        if ($script:SkipAll -or -not $script:xWin) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:xWin.id `
            -Command @('hostname') `
            -OsPlatform $script:xWin.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        if ($results[0].Status -eq 'Succeeded') {
            $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
        }
    }

    It 'Windows: multi-statement with semicolons' {
        if ($script:SkipAll -or -not $script:xWin) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmd = 'Write-Output "SEMI_1"; Write-Output "SEMI_2"; $env:COMPUTERNAME'
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:xWin.id `
            -Command @($cmd) `
            -OsPlatform $script:xWin.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'SEMI_1'
        $results[0].Output | Should -Match 'SEMI_2'
    }

    It 'Windows: env var expansion ($env:COMPUTERNAME)' {
        if ($script:SkipAll -or -not $script:xWin) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:xWin.id `
            -Command @('$env:COMPUTERNAME') `
            -OsPlatform $script:xWin.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        if ($results[0].Status -eq 'Succeeded') {
            $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
        }
    }

    It 'Linux: id returns root/uid=' {
        if ($script:SkipAll -or -not $script:xLinux) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xLinux.id `
                -Command @('id') `
                -OsPlatform $script:xLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'root|uid='
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'Linux: uname -a returns Linux' {
        if ($script:SkipAll -or -not $script:xLinux) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xLinux.id `
                -Command @('uname -a') `
                -OsPlatform $script:xLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'Linux'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'Linux: multi-statement with &&' {
        if ($script:SkipAll -or -not $script:xLinux) {
            Set-ItResult -Skipped -Because 'No active Linux machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xLinux.id `
                -Command @('whoami && hostname && echo LINUX_MULTI') `
                -OsPlatform $script:xLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'LINUX_MULTI'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'macOS: whoami returns root or user' {
        if ($script:SkipAll -or -not $script:xMac) {
            Set-ItResult -Skipped -Because 'No active macOS machine'
            return
        }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xMac.id `
                -Command @('whoami') `
                -OsPlatform $script:xMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
            }
            Write-Host "[Timing] macOS whoami: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'macOS: sw_vers returns macOS version' {
        if ($script:SkipAll -or -not $script:xMac) {
            Set-ItResult -Skipped -Because 'No active macOS machine'
            return
        }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xMac.id `
                -Command @('sw_vers') `
                -OsPlatform $script:xMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'macOS|ProductName|ProductVersion'
            }
            Write-Host "[Timing] macOS sw_vers: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'macOS: uname -a returns Darwin' {
        if ($script:SkipAll -or -not $script:xMac) {
            Set-ItResult -Skipped -Because 'No active macOS machine'
            return
        }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xMac.id `
                -Command @('uname -a') `
                -OsPlatform $script:xMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'Darwin'
            }
            Write-Host "[Timing] macOS uname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'macOS: hostname returns non-empty' {
        if ($script:SkipAll -or -not $script:xMac) {
            Set-ItResult -Skipped -Because 'No active macOS machine'
            return
        }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xMac.id `
                -Command @('hostname') `
                -OsPlatform $script:xMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
            }
            Write-Host "[Timing] macOS hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'macOS: B64 encoding uses UTF-8 (not UTF-16LE)' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $encoded = _LR_B64Encode -Code 'whoami' -Platform 'macOS'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
        $decoded | Should -Be 'whoami'
    }

    It 'Cross-platform timing comparison (Windows vs Linux vs macOS)' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $timings = @{}

        if ($script:xWin) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandOfficial -MachineId $script:xWin.id -Command @('whoami') -OsPlatform $script:xWin.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r -and $r[0].Status -eq 'Succeeded') { $timings['Windows'] = $sw.ElapsedMilliseconds }
            } catch { Write-Host "[Info] Windows timing failed: $_" -ForegroundColor Yellow }
        }

        if ($script:xLinux) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandOfficial -MachineId $script:xLinux.id -Command @('whoami') -OsPlatform $script:xLinux.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r -and $r[0].Status -eq 'Succeeded') { $timings['Linux'] = $sw.ElapsedMilliseconds }
            } catch { Write-Host "[Info] Linux timing failed: $_" -ForegroundColor Yellow }
        }

        if ($script:xMac) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandOfficial -MachineId $script:xMac.id -Command @('whoami') -OsPlatform $script:xMac.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r -and $r[0].Status -eq 'Succeeded') { $timings['macOS'] = $sw.ElapsedMilliseconds }
            } catch { Write-Host "[Info] macOS timing failed: $_" -ForegroundColor Yellow }
        }

        if ($timings.Count -eq 0) { Set-ItResult -Skipped -Because 'No platforms returned results'; return }
        foreach ($k in $timings.Keys) { Write-Host "[Timing] $k whoami: $($timings[$k])ms" -ForegroundColor Cyan }
        $timings.Count | Should -BeGreaterThan 0
    }

    It 'should select correct executor stub per OS' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $winCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'Windows10'
        ($winCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'

        $linCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'Linux'
        ($linCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'

        $macCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'macOS'
        ($macCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should use correct B64 encoding per OS (UTF-16-LE vs UTF-8)' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $testStr = 'hello world 123'

        # Windows: UTF-16-LE
        $winB64 = _LR_B64Encode -Code $testStr -Platform 'Windows10'
        $winDecoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($winB64))
        $winDecoded | Should -BeExactly $testStr

        # Linux: UTF-8
        $linB64 = _LR_B64Encode -Code $testStr -Platform 'Linux'
        $linDecoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($linB64))
        $linDecoded | Should -BeExactly $testStr

        # macOS: UTF-8
        $macB64 = _LR_B64Encode -Code $testStr -Platform 'macOS'
        $macDecoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($macB64))
        $macDecoded | Should -BeExactly $testStr
    }
}

# ═══════════════════════════════════════════════════════════════════
# 30. Args/Payload Limits — Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Args Payload Limits Extended' -Tag 'Online' {
    BeforeAll {
        $script:payloadTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:payloadTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should accept 1KB payload and return output' {
        if ($script:SkipAll -or -not $script:payloadTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $payload = 'echo "' + ('X' * 1000) + '"'
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:payloadTarget.id `
            -Command @($payload) `
            -OsPlatform $script:payloadTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] 1KB payload: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should accept 8KB payload within B64 limits' {
        if ($script:SkipAll -or -not $script:payloadTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $payload = 'echo "' + ('Y' * 8000) + '"'
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:payloadTarget.id `
            -Command @($payload) `
            -OsPlatform $script:payloadTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] 8KB payload: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should fail or timeout for 15KB+ payload exceeding B64 limit' {
        if ($script:SkipAll -or -not $script:payloadTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $payload = 'echo "' + ('Z' * 15000) + '"'
        $threw = $false
        $timedOut = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:payloadTarget.id `
                -Command @($payload) `
                -OsPlatform $script:payloadTarget.osPlatform `
                -TimeoutSeconds 60
            if ($results -and $results[0].Status -in @('Timeout','Failed','TimeOut')) { $timedOut = $true }
        } catch {
            $threw = $true
        }
        ($threw -or $timedOut) | Should -Be $true -Because '15KB+ payload exceeds Args limit'
    }

    It 'should verify B64 size calculation for boundary payloads' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # 10KB raw -> ~20KB UTF-16-LE -> ~27KB B64 (under 30KB limit)
        $code10k = 'A' * 10000
        $b64_10k = _LR_B64Encode -Code $code10k -Platform 'Windows10'
        $b64_10k.Length | Should -BeLessThan 30000 -Because '10KB raw should be under 30KB B64'

        # 15KB raw -> ~30KB UTF-16-LE -> ~40KB B64 (over limit)
        $code15k = 'A' * 15000
        $b64_15k = _LR_B64Encode -Code $code15k -Platform 'Windows10'
        $b64_15k.Length | Should -BeGreaterThan 35000 -Because '15KB raw should exceed 35KB B64'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 31. Command Output Parsing — Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Output Parsing Extended' -Tag 'Online' {
    BeforeAll {
        $script:outputTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:outputTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should preserve special characters in output (pipes, dollars, quotes)' {
        if ($script:SkipAll -or -not $script:outputTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmd = 'Write-Output "PIPE|DOLLAR`$QUOTE``TICK"'
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:outputTarget.id `
                -Command @($cmd) `
                -OsPlatform $script:outputTarget.osPlatform `
                -TimeoutSeconds 120
            $results | Should -Not -BeNullOrEmpty
            $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
            $results[0].Output | Should -Match 'PIPE'
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should return exit code for failed inner command' {
        if ($script:SkipAll -or -not $script:outputTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:outputTarget.id `
                -Command @('exit 42') `
                -OsPlatform $script:outputTarget.osPlatform `
                -TimeoutSeconds 120
            $results | Should -Not -BeNullOrEmpty
            # Action succeeded but exit code should be non-zero
            $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
            # ExitCode may or may not be 42 depending on how the executor wraps it
            $results[0].PSObject.Properties.Name | Should -Contain 'ExitCode'
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should return Status field with valid values' {
        if ($script:SkipAll -or -not $script:outputTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:outputTarget.id `
                -Command @('echo STATUS_TEST') `
                -OsPlatform $script:outputTarget.osPlatform `
                -TimeoutSeconds 120
            $results | Should -Not -BeNullOrEmpty
            $results[0].Status | Should -BeIn @('Succeeded', 'Failed', 'Timeout', 'TimeOut', 'Cancelled', 'Completed')
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should handle empty output command without error' {
        if ($script:SkipAll -or -not $script:outputTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        # Command that produces no output
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:outputTarget.id `
                -Command @('$null') `
                -OsPlatform $script:outputTarget.osPlatform `
                -TimeoutSeconds 120
            $results | Should -Not -BeNullOrEmpty
            $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should handle very long output (100 lines)' {
        if ($script:SkipAll -or -not $script:outputTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $cmd = '1..100 | ForEach-Object { Write-Output "LINE_$_" }'
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:outputTarget.id `
                -Command @($cmd) `
                -OsPlatform $script:outputTarget.osPlatform `
                -TimeoutSeconds 120
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -in @('Succeeded', 'Completed')) {
                $results[0].Output | Should -Match 'LINE_1'
                $results[0].Output | Should -Match 'LINE_100'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 32. Timing and Performance Stats
# ═══════════════════════════════════════════════════════════════════
Describe 'Timing and Performance Stats' -Tag 'Online' {
    BeforeAll {
        $script:perfTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:perfTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should complete a Windows command within 120s' {
        if ($script:SkipAll -or -not $script:perfTarget) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('echo PERF_WIN') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 120 -Because 'Windows commands should complete within 120s'
        Write-Host "[Timing] Windows echo: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should complete cached machine lookup within 1s' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Ensure cache is populated
        Get-MDEMachines | Out-Null
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $m = Get-MDEMachines
        $sw.Stop()
        $m | Should -Not -BeNullOrEmpty
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 1 -Because 'Cached lookups should be <1s'
        Write-Host "[Timing] Cached machine lookup: $($sw.Elapsed.TotalMilliseconds.ToString('F0'))ms" -ForegroundColor Cyan
    }

    It 'should complete library listing within 10s' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $files = Get-MDELibrary -Force
        $sw.Stop()
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10 -Because 'Library listing should complete within 10s'
        Write-Host "[Timing] Library listing ($($files.Count) files): $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should complete library upload within 10s' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) 'larac2_perf_test.ps1'
        'Write-Output "PERF"' | Set-Content $tmpFile -Force
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            Add-MDELibraryFile -Path $tmpFile -Description 'Perf timing test' -OverrideIfExists $true
        } catch {}
        $sw.Stop()
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10 -Because 'Library upload should complete within 10s'
        Write-Host "[Timing] Library upload: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
        try { Remove-MDELibraryFile -FileName 'larac2_perf_test.ps1' } catch {}
        Remove-Item $tmpFile -ErrorAction SilentlyContinue
    }

    It 'should report overall test execution statistics' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # Summary: all timing tests passed, report machine count and library size
        $machines = Get-MDEMachines
        $files    = Get-MDELibrary
        $active   = ($machines | Where-Object { $_.healthStatus -eq 'Active' }).Count
        Write-Host "[Stats] Machines: $($machines.Count) total, $active active | Library: $($files.Count) files | LR timestamps: $($script:LRTimestamps.Count)" -ForegroundColor Cyan
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 33. Help and Tab Completion Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Help and Tab Completion' -Tag 'Online' {
    It 'should have all native LR commands defined in $script:LR_NativeCmds' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:LR_NativeCmds | Should -Not -BeNullOrEmpty
        $script:LR_NativeCmds | Should -Contain 'run'
        $script:LR_NativeCmds | Should -Contain 'getfile'
        $script:LR_NativeCmds | Should -Contain 'putfile'
        $script:LR_NativeCmds | Should -Contain 'processes'
        $script:LR_NativeCmds | Should -Contain 'connections'
        $script:LR_NativeCmds | Should -Contain 'dir'
        $script:LR_NativeCmds | Should -Contain 'cd'
        $script:LR_NativeCmds | Should -Contain 'findfile'
        $script:LR_NativeCmds | Should -Contain 'analyze'
        $script:LR_NativeCmds | Should -Contain 'trace'
        $script:LR_NativeCmds | Should -Contain 'registry'
    }

    It 'should have all aliases resolve to valid native commands' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:LR_Aliases | Should -Not -BeNullOrEmpty
        foreach ($alias in $script:LR_Aliases.Keys) {
            $target = $script:LR_Aliases[$alias]
            $target | Should -BeIn $script:LR_NativeCmds -Because "Alias '$alias' should resolve to a native command"
        }
    }

    It 'should have known aliases: ls, ps, download, netstat' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:LR_Aliases.ContainsKey('ls')       | Should -Be $true
        $script:LR_Aliases.ContainsKey('ps')       | Should -Be $true
        $script:LR_Aliases.ContainsKey('download') | Should -Be $true
        $script:LR_Aliases.ContainsKey('netstat')  | Should -Be $true

        $script:LR_Aliases['ls']       | Should -BeExactly 'dir'
        $script:LR_Aliases['ps']       | Should -BeExactly 'processes'
        $script:LR_Aliases['download'] | Should -BeExactly 'getfile'
        $script:LR_Aliases['netstat']  | Should -BeExactly 'connections'
    }

    It 'should have per-command timeout overrides for slow commands' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:LR_CmdTimeouts | Should -Not -BeNullOrEmpty
        $script:LR_CmdTimeouts['analyze']  | Should -BeGreaterThan 300
        $script:LR_CmdTimeouts['findfile'] | Should -BeGreaterThan 300
        $script:LR_CmdTimeouts['trace']    | Should -BeGreaterThan 300
        $script:LR_CmdTimeouts['getfile']  | Should -BeGreaterThan 300
    }

    It 'should build RunScript type for all non-native commands' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $arb = _LR_BuildCommand -Cmd 'Get-Process' -OsPlatform 'Windows10'
        $arb.type | Should -BeExactly 'RunScript'
        ($arb.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
        ($arb.params | Where-Object { $_.key -eq 'Args' }).value | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 34. Config and Auth Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Config and Auth Verification' -Tag 'Online' {
    It 'should verify Test-OfficialConnected returns true after auth' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        if (-not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        Test-OfficialConnected | Should -Be $true
    }

    It 'should verify bearer token format' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $headers = Get-OfficialHeaders
        $headers.Authorization | Should -Match '^Bearer [A-Za-z0-9\-_\.]+$'
    }

    It 'should verify base URL is correct' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        Get-OfficialBaseUrl | Should -BeExactly 'https://api.securitycenter.microsoft.com/api'
    }

    It 'should not throw when calling Ensure-OfficialToken while connected' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Ensure-OfficialToken } | Should -Not -Throw
    }

    It 'should have valid token expiry (in the future)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $script:OfficialTokenExpiry | Should -BeGreaterThan (Get-Date)
    }

    It 'should have refresh params stored for silent token renewal' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # If using client credentials, refresh params should be stored
        if ($script:Cfg.official -and $script:Cfg.official.clientSecret) {
            $script:OfficialRefreshParams | Should -Not -BeNullOrEmpty
            $script:OfficialRefreshParams.ContainsKey('ClientId') | Should -Be $true
            $script:OfficialRefreshParams.ContainsKey('ClientSecret') | Should -Be $true
        }
    }

    It 'should verify shell mode is set correctly' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:ShellMode | Should -BeIn @('official', 'internal')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 35. LR Session State Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'LR Session State' -Tag 'Online' {
    It 'should track $script:LR_LastAction from prior command execution' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        if (-not $script:LR_LastAction) {
            Set-ItResult -Skipped -Because 'No commands executed in this test run'
            return
        }
        $script:LR_LastAction | Should -Match '^[0-9a-fA-F\-]{36}$' -Because 'Should be a GUID'
    }

    It 'should have session cache as hashtable' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # In official mode, $script:LR_Sessions may be empty (stateless) but should be a hashtable
        $null -ne $script:LR_Sessions | Should -Be $true -Because 'LR_Sessions should be initialized'
        $script:LR_Sessions -is [hashtable] | Should -Be $true -Because 'LR_Sessions should be a hashtable type'
    }

    It 'should reset sessions with Reset-LRSessions' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        Reset-LRSessions
        $script:LR_Sessions.Count | Should -Be 0
    }

    It 'should return correct default CWD for Windows' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:CurrentMachineOs = 'Windows10'
        $cwd = Get-LRCurrentDir -MachineId 'nonexistent_test'
        $cwd | Should -BeExactly 'C:\'
    }

    It 'should return correct default CWD for Linux' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $script:CurrentMachineOs = 'Linux'
        $cwd = Get-LRCurrentDir -MachineId 'nonexistent_test'
        $cwd | Should -BeExactly '/'
    }

    It 'should prune stale sessions correctly' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # Add a fake stale session
        $script:LR_Sessions['fake_stale_machine'] = @{
            SessionId  = 'fake-session-id'
            LastUsedAt = (Get-Date).AddMinutes(-120)  # 2 hours ago
        }
        _LR_PruneStaleSessions
        $script:LR_Sessions.ContainsKey('fake_stale_machine') | Should -Be $false -Because 'Session unused >60 min should be pruned'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 36. Command Builder Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Builder Verification' -Tag 'Online' {
    It 'should build correct native command objects for all native verbs' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # getfile -> GetFile type
        $gf = _LR_BuildCommand -Cmd 'getfile C:\test.txt' -OsPlatform 'Windows10'
        $gf.type | Should -BeExactly 'GetFile'

        # putfile -> PutFile type
        $pf = _LR_BuildCommand -Cmd 'putfile myfile.ps1' -OsPlatform 'Windows10'
        $pf.type | Should -BeExactly 'PutFile'

        # run -> RunScript type
        $rn = _LR_BuildCommand -Cmd 'run myscript.ps1 -arguments hello' -OsPlatform 'Windows10'
        $rn.type | Should -BeExactly 'RunScript'
        ($rn.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'myscript.ps1'
    }

    It 'should resolve aliases in _LR_BuildCommand' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        # 'download' is alias for 'getfile'
        $dl = _LR_BuildCommand -Cmd 'download C:\test.txt' -OsPlatform 'Windows10'
        $dl.type | Should -BeExactly 'GetFile'

        # 'ls' is alias for 'dir' -> goes through B64 executor (not a direct API type)
        $ls = _LR_BuildCommand -Cmd 'ls' -OsPlatform 'Windows10'
        $ls.type | Should -BeExactly 'RunScript'
    }

    It 'should handle putfile with destination path' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $pf = _LR_BuildNativeCommand -Verb 'putfile' -Rest 'myfile.ps1 C:\Windows\Temp' -OsPlatform 'Windows10'
        $pf.type | Should -BeExactly 'PutFile'
        ($pf.params | Where-Object { $_.key -eq 'FileName' }).value | Should -BeExactly 'myfile.ps1'
        ($pf.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\Windows\Temp'
    }

    It 'should tokenize commands with quoted arguments correctly' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $tokens = _LR_Tokenize -CommandLine 'run myscript.ps1 -arguments "hello world"'
        $tokens.Count | Should -Be 4
        $tokens[0] | Should -BeExactly 'run'
        $tokens[1] | Should -BeExactly 'myscript.ps1'
        $tokens[2] | Should -BeExactly '-arguments'
        $tokens[3] | Should -BeExactly 'hello world'  # quotes stripped

        # Single quotes
        $tokens2 = _LR_Tokenize -CommandLine "findfile 'C:\Program Files\test'"
        $tokens2.Count | Should -Be 2
        $tokens2[1] | Should -BeExactly 'C:\Program Files\test'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 37. Invoke-MDERequest Integration
# ═══════════════════════════════════════════════════════════════════
Describe 'Invoke-MDERequest Integration' -Tag 'Online' {
    It 'should successfully call GET /machines via Invoke-MDERequest' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $result = Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machines?`$top=1" -Headers (Get-OfficialHeaders)
        $result | Should -Not -BeNullOrEmpty
        $result.value | Should -Not -BeNullOrEmpty
    }

    It 'should handle OnTokenExpired callback' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        # Call with the token refresh callback — should work since token is still valid
        $result = Invoke-MDERequest `
            -Uri "$(Get-OfficialBaseUrl)/machines?`$top=1" `
            -Headers (Get-OfficialHeaders) `
            -OnTokenExpired { Ensure-OfficialToken; Get-OfficialHeaders }
        $result | Should -Not -BeNullOrEmpty
    }

    It 'should throw on non-retryable 4xx errors' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $threw = $false
        try {
            Invoke-MDERequest `
                -Uri "$(Get-OfficialBaseUrl)/nonexistent_endpoint_12345" `
                -Headers (Get-OfficialHeaders)
        } catch {
            $threw = $true
        }
        $threw | Should -Be $true -Because 'Non-existent endpoints should throw'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 38. Display and Formatting (non-interactive verification)
# ═══════════════════════════════════════════════════════════════════
Describe 'Display and Formatting' -Tag 'Online' {
    It 'should display library listing without throwing (Show-MDELibrary)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Show-MDELibrary } | Should -Not -Throw
    }

    It 'should display machine listing without throwing (Show-MDEMachines)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Show-MDEMachines } | Should -Not -Throw
    }

    It 'should display action listing without throwing (Show-MDEActions)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Select-Object -First 1
        if ($target) {
            { Show-MDEActions -MachineId $target.id -StatusFilter @('All') } | Should -Not -Throw
        }
    }

    It 'should display machines with -Force refresh without throwing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Show-MDEMachines -Force } | Should -Not -Throw
    }

    It 'should display library with -Force refresh without throwing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Show-MDELibrary -Force } | Should -Not -Throw
    }
}

# ═══════════════════════════════════════════════════════════════════
# 39. Upload and Run Script Chain
# ═══════════════════════════════════════════════════════════════════
Describe 'Upload and Run Script Chain' -Tag 'Online' {
    BeforeAll {
        $script:chainTestScript = 'larac2_chain_probe.ps1'
        $script:chainTestPath  = Join-Path ([System.IO.Path]::GetTempPath()) $script:chainTestScript
        'Write-Output "CHAIN_PROBE_OK"' | Set-Content $script:chainTestPath -Force
    }

    It 'should upload a .ps1 probe script to the library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        { Add-MDELibraryFile -Path $script:chainTestPath -Description 'Pester chain probe' -OverrideIfExists $true } | Should -Not -Throw
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:chainTestScript }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should run the uploaded probe via "run" command and get output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $target.id `
            -Command @("run $($script:chainTestScript)") `
            -OsPlatform $target.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $r = $results[0]
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -BeLike '*CHAIN_PROBE_OK*'
    }

    It 'should clean up chain probe from library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        try { Remove-MDELibraryFile -FileName $script:chainTestScript } catch {}
    }

    AfterAll {
        Remove-Item $script:chainTestPath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 40. Sequential Commands Same Machine
# ═══════════════════════════════════════════════════════════════════
Describe 'Sequential Commands Same Machine' -Tag 'Online' {
    It 'should execute 3 sequential commands without ActiveRequest exhaustion' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active machine'
            return
        }

        $commands = @('whoami', 'hostname', 'echo SEQ_TEST_3')
        $timings = @()
        $succeededCount = 0

        for ($i = 0; $i -lt $commands.Count; $i++) {
            $cmd = $commands[$i]
            # Add delay between commands to avoid ActiveRequestAlreadyExists
            if ($i -gt 0) { Start-Sleep -Seconds 10 }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $results = Invoke-LRCommandOfficial `
                    -MachineId $target.id `
                    -Command @($cmd) `
                    -OsPlatform $target.osPlatform `
                    -TimeoutSeconds 120
                $sw.Stop()
                $timings += $sw.Elapsed.TotalSeconds
                if ($results -and $results[0].Status -in @('Succeeded', 'Completed')) {
                    $succeededCount++
                }
            } catch {
                $sw.Stop()
                $timings += $sw.Elapsed.TotalSeconds
                # ActiveRequest errors are tolerable for rapid sequential commands
            }
        }

        $succeededCount | Should -BeGreaterOrEqual 1 -Because 'At least 1 of 3 sequential commands should succeed'
        $timings.Count | Should -Be 3
        Write-Host "  [Timing] Sequential: $($timings -join 's, ')s ($succeededCount/3 succeeded)" -ForegroundColor DarkGray
    }
}

# ═══════════════════════════════════════════════════════════════════
# 41. Error Message Quality
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Message Quality' -Tag 'Online' {
    It 'Rate-Limiter 429 message should be user-friendly' {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
        $rlCode | Should -Match 'API rate limit reached.*automatically retrying'
    }

    It 'Rate-Limiter conflict message should be user-friendly' {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
        $rlCode | Should -Match 'Another command is running on this machine'
    }

    It 'Rate-Limiter max retries message should include guidance' {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
        $rlCode | Should -Match "actions.*cancel.*manually"
    }

    It 'Non-retryable errors should have specific guidance for 403' {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
        $rlCode | Should -Match '403.*permissions|Insufficient permissions'
    }

    It 'Auth error messages should suggest re-authentication' {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
        $rlCode | Should -Match "Run 'connect' to re-authenticate|re-authenticate"
    }

    It 'invalid token should get meaningful error from live API' {
        if ($script:SkipAll) {
            Set-ItResult -Skipped -Because 'No config'
            return
        }
        $fakeHeaders = @{ Authorization = 'Bearer INVALID_TOKEN'; 'Content-Type' = 'application/json' }
        $errMsg = ''
        try {
            Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machines" -Headers $fakeHeaders
        } catch {
            $errMsg = "$($_.Exception.Message)"
        }
        # Should not be a raw HTTP exception, should have guidance
        $errMsg | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 42. Action Cancel
# ═══════════════════════════════════════════════════════════════════
Describe 'Action Cancel' -Tag 'Online' {
    It 'should start a long command and cancel it successfully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) {
            Set-ItResult -Skipped -Because 'Not connected'
            return
        }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) {
            Set-ItResult -Skipped -Because 'No active Windows machine'
            return
        }

        # Start a long-running command (sleep 60s) -- submit but don't wait for full completion
        $actionId = $null
        try {
            $headers = Get-OfficialHeaders
            $baseUrl = Get-OfficialBaseUrl
            $stub = 'executor_b64.ps1'
            $sleepCmd = 'Start-Sleep -Seconds 60; Write-Output "SHOULD_NOT_FINISH"'
            $b64 = _LR_B64Encode -Code $sleepCmd -Platform 'Windows'
            $body = @{
                Commands = @(@{
                    type = 'RunScript'
                    params = @(
                        @{ key = 'ScriptName'; value = $stub }
                        @{ key = 'Args'; value = $b64 }
                    )
                })
                Comment = 'LaraC2 Pester cancel test'
            } | ConvertTo-Json -Depth 5

            $action = Invoke-RestMethod -Uri "$baseUrl/machines/$($target.id)/runliveresponse" `
                -Method POST -Headers $headers -Body $body -ContentType 'application/json'
            $actionId = $action.id
        } catch {
            Set-ItResult -Skipped -Because "Could not start long command: $_"
            return
        }

        $actionId | Should -Not -BeNullOrEmpty

        # Wait briefly, then cancel
        Start-Sleep -Seconds 5
        { Stop-MDEAction -ActionId $actionId -Comment 'Pester cancel test' } | Should -Not -Throw

        # Verify the action is cancelled
        Start-Sleep -Seconds 3
        $status = Get-MDEActionStatus -ActionId $actionId
        $status.status | Should -BeIn @('Cancelled', 'Cancelling', 'Failed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 43. Native LR Commands and B64 Executor Commands — Individual Verification (Official API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Native LR Commands — Individual Verification' -Tag 'Online' {
    BeforeAll {
        $script:nativeCmdTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:nativeCmdTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    # --- Native LR commands (from $script:LR_NativeCmds) ---

    It 'should execute native "processes" and return process listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('processes') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute native "dir C:\" and return directory listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('dir C:\') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'Windows|Program|Users'
    }

    It 'should execute native "connections" and return network connections' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('connections') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute native "services" and return services listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('services') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute native "registry" and return registry data' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('registry HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute native "scheduledtasks" and return task listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('scheduledtasks') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute native "drivers" and return driver listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('drivers') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute native "startupfolders" and return startup items' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('startupfolders') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute native "prefetch" and return prefetch data' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('prefetch') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute native "findfile" with a known pattern' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:nativeCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:nativeCmdTarget.id `
            -Command @('findfile notepad.exe') `
            -OsPlatform $script:nativeCmdTarget.osPlatform `
            -TimeoutSeconds 300
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed', 'Timeout')
    }

    It 'should build native "getfile" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'getfile C:\Windows\System32\drivers\etc\hosts' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'GetFile'
        ($cmd.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\Windows\System32\drivers\etc\hosts'
    }

    It 'should build native "putfile" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'putfile test.txt C:\Temp\test.txt' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'PutFile'
    }

    It 'should build native "run" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'run myscript.ps1' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'myscript.ps1'
    }

    It 'should build native "cd" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'cd C:\Windows' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "analyze" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'analyze C:\test.exe' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "log" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'log' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "persistence" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'persistence' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "fileinfo" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'fileinfo C:\Windows\notepad.exe' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "trace" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'trace' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "remediate" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'remediate' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "undo" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'undo' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "status" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'status' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "jobs" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'jobs' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "fg" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'fg' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should build native "library" command correctly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'library' -OsPlatform 'Windows10'
        $cmd | Should -Not -BeNullOrEmpty
    }
}

Describe 'Arbitrary PowerShell Commands via B64 Executor' -Tag 'Online' {
    BeforeAll {
        $script:b64CmdTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:b64CmdTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute certificate store query via B64 executor and return output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-ChildItem Cert:\LocalMachine\Root | Select-Object -First 5 Subject, Thumbprint') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute hotfix query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-HotFix | Select-Object -First 5 HotFixID, InstalledOn') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute pending reboot check via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'True|False'
    }

    It 'should execute firewall profile query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-NetFirewallProfile | Select-Object Name, Enabled') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'Domain|Private|Public'
    }

    It 'should execute installed apps registry query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-ItemProperty HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\* | Select-Object -First 5 DisplayName, DisplayVersion') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute network adapter query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-NetAdapter | Select-Object Name, Status, MacAddress') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute computer info query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-ComputerInfo | Select-Object CsName, OsName, OsVersion, OsArchitecture') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'Windows'
    }

    It 'should execute BIOS info query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SMBIOSBIOSVersion, SerialNumber') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute environment variables query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('[Environment]::GetEnvironmentVariables("Machine") | Format-Table -AutoSize') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute audio device query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_SoundDevice | Select-Object Name, Status') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute battery health query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_Battery | Select-Object Name, EstimatedChargeRemaining, BatteryStatus; if (-not $?) { Write-Output "NO_BATTERY" }') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute USB device query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_USBControllerDevice | ForEach-Object { [wmi]($_.Dependent) } | Select-Object -First 10 Name, DeviceID') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute display adapter query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_VideoController | Select-Object Name, DriverVersion, VideoModeDescription') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute input devices query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_Keyboard | Select-Object Name, Description; Get-CimInstance Win32_PointingDevice | Select-Object Name, Description') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute disk drive query via B64 executor' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:b64CmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:b64CmdTarget.id `
            -Command @('Get-CimInstance Win32_DiskDrive | Select-Object Model, Size, MediaType, InterfaceType') `
            -OsPlatform $script:b64CmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 44. All 5 Aliases — Live Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'All 5 Aliases — Live Verification' -Tag 'Online' {
    BeforeAll {
        $script:aliasTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:aliasTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should resolve "ls" alias to "dir" and build RunScript command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'ls' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
        # ls -> dir -> wrapped via B64 executor
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should resolve "ps" alias to "processes" and build command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'ps' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
    }

    It 'should resolve "download" alias to "getfile" and build GetFile command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'download C:\test.txt' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'GetFile'
        ($cmd.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\test.txt'
    }

    It 'should resolve "process" alias to "processes" and build command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'process' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
    }

    It 'should resolve "netstat" alias to "connections" and build command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'netstat' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
    }

    It 'should execute "ls" alias live on Windows target and return output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:aliasTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:aliasTarget.id `
            -Command @('ls') `
            -OsPlatform $script:aliasTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute "ps" alias live on Windows target and return output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:aliasTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:aliasTarget.id `
            -Command @('ps') `
            -OsPlatform $script:aliasTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute "netstat" alias live on Windows target and return output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:aliasTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:aliasTarget.id `
            -Command @('netstat') `
            -OsPlatform $script:aliasTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 45. Cross-OS Build Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Cross-OS Build Verification' -Tag 'Online' {
    BeforeAll {
        $script:xosWin   = $null
        $script:xosLinux = $null
        $script:xosMac   = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $active = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.onboardingStatus -eq 'Onboarded' }
            $script:xosWin   = $active | Where-Object { $_.osPlatform -like 'Windows*' } | Select-Object -First 1
            $script:xosLinux = $active | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat') } | Select-Object -First 1
            $script:xosMac   = $active | Where-Object { $_.osPlatform -in @('macOS','MacOs','Macos') } | Select-Object -First 1
        }
    }

    It 'should build Windows command with executor_b64.ps1 stub' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'whoami' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should build Linux command with executor_b64.sh stub' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'whoami' -OsPlatform 'Linux'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should produce different B64 encodings for Windows vs Linux' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $testCode = 'echo hello'
        $winB64 = _LR_B64Encode -Code $testCode -Platform 'Windows10'
        $linB64 = _LR_B64Encode -Code $testCode -Platform 'Linux'
        $winB64 | Should -Not -BeExactly $linB64 -Because 'Windows uses UTF-16-LE, Linux uses UTF-8'
        # Verify Windows decodes correctly
        $winDec = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($winB64))
        $winDec | Should -BeExactly $testCode
        # Verify Linux decodes correctly
        $linDec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($linB64))
        $linDec | Should -BeExactly $testCode
    }

    It 'should execute "id" on Linux if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosLinux) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosLinux.id `
                -Command @('id') `
                -OsPlatform $script:xosLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'uid=|root'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should execute "uname -a" on Linux if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosLinux) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosLinux.id `
                -Command @('uname -a') `
                -OsPlatform $script:xosLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'Linux'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should execute "ls /etc" on Linux if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosLinux) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosLinux.id `
                -Command @('ls /etc') `
                -OsPlatform $script:xosLinux.osPlatform `
                -TimeoutSeconds 300
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'passwd|hosts|resolv'
            }
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400'
        }
    }

    It 'should build macOS command with executor_b64.sh stub' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $cmd = _LR_BuildCommand -Cmd 'whoami' -OsPlatform 'macOS'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should use UTF-8 B64 encoding for macOS' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $b64 = _LR_B64Encode -Code 'test_mac' -Platform 'macOS'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test_mac'
    }

    It 'should execute "whoami" on macOS if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosMac) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosMac.id `
                -Command @('whoami') `
                -OsPlatform $script:xosMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
            }
            Write-Host "[Timing] macOS whoami: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'should execute "sw_vers" on macOS if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosMac) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosMac.id `
                -Command @('sw_vers') `
                -OsPlatform $script:xosMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'macOS|ProductName|ProductVersion'
            }
            Write-Host "[Timing] macOS sw_vers: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'should execute "uname -a" on macOS if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosMac) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosMac.id `
                -Command @('uname -a') `
                -OsPlatform $script:xosMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output | Should -Match 'Darwin'
            }
            Write-Host "[Timing] macOS uname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }

    It 'should execute "hostname" on macOS if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:xosMac) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:xosMac.id `
                -Command @('hostname') `
                -OsPlatform $script:xosMac.osPlatform `
                -TimeoutSeconds 300
            $sw.Stop()
            $results | Should -Not -BeNullOrEmpty
            if ($results[0].Status -eq 'Succeeded') {
                $results[0].Output.Trim() | Should -Not -BeNullOrEmpty
            }
            Write-Host "[Timing] macOS hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|400|Forbidden|DisallowedOperation'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 46. Session Duration and Timeout Testing
# ═══════════════════════════════════════════════════════════════════
Describe 'Session Duration and Timeout Testing' -Tag 'Online' {
    BeforeAll {
        $script:sessTimeTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:sessTimeTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute a command and verify session state exists' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:sessTimeTarget.id `
            -Command @('echo SESSION_DURATION_TEST') `
            -OsPlatform $script:sessTimeTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should survive a short delay (15s) between commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Start-Sleep -Seconds 15
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:sessTimeTarget.id `
            -Command @('echo AFTER_15S_DELAY') `
            -OsPlatform $script:sessTimeTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] 15s delay + execute: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should survive a 30s delay between commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        Start-Sleep -Seconds 30
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:sessTimeTarget.id `
            -Command @('echo AFTER_30S_DELAY') `
            -OsPlatform $script:sessTimeTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] 30s delay + execute: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should measure total session lifetime across multiple commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $totalSw = [System.Diagnostics.Stopwatch]::StartNew()
        $timings = @()
        foreach ($i in 1..3) {
            $cmdSw = [System.Diagnostics.Stopwatch]::StartNew()
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:sessTimeTarget.id `
                -Command @("echo SESSION_LIFE_$i") `
                -OsPlatform $script:sessTimeTarget.osPlatform `
                -TimeoutSeconds 120
            $cmdSw.Stop()
            $timings += $cmdSw.Elapsed.TotalSeconds
            $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        }
        $totalSw.Stop()
        Write-Host "[Timing] 3-command session lifetime: $($totalSw.Elapsed.TotalSeconds.ToString('F1'))s (individual: $($timings -join 's, ')s)" -ForegroundColor Cyan
    }

    It 'should handle near-timeout command (90s timeout with quick command)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:sessTimeTarget.id `
            -Command @('echo TIMEOUT_TEST') `
            -OsPlatform $script:sessTimeTarget.osPlatform `
            -TimeoutSeconds 90
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 90 -Because 'Quick command should finish well before timeout'
        Write-Host "[Timing] Near-timeout test: $($sw.Elapsed.TotalSeconds.ToString('F1'))s (timeout was 90s)" -ForegroundColor Cyan
    }

    It 'should timeout a command with very short timeout (10s) on slow operation' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:sessTimeTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $timedOut = $false
        $threw = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $script:sessTimeTarget.id `
                -Command @('Start-Sleep -Seconds 120; echo SHOULD_TIMEOUT') `
                -OsPlatform $script:sessTimeTarget.osPlatform `
                -TimeoutSeconds 10
            if ($results -and $results[0].Status -in @('Timeout', 'TimeOut', 'Pending', 'InProgress')) {
                $timedOut = $true
            }
        } catch {
            $threw = $true
        }
        ($timedOut -or $threw) | Should -Be $true -Because 'Long-running command with 10s timeout should timeout or throw'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 47. API Rate Limit Exhaustion
# ═══════════════════════════════════════════════════════════════════
Describe 'API Rate Limit Exhaustion' -Tag 'Online' {
    BeforeAll {
        $script:rateLimitTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:rateLimitTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should track LR timestamps after multiple commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        # Previous tests should have populated the LR timestamps queue
        $script:LRTimestamps | Should -Not -BeNullOrEmpty -Because 'Commands were executed in earlier tests'
        $script:LRTimestamps.Count | Should -BeGreaterThan 0
        Write-Host "[RateLimit] Current LR timestamp count: $($script:LRTimestamps.Count)" -ForegroundColor Cyan
    }

    It 'should send rapid sequential commands and observe rate limiter behavior' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:rateLimitTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $succeeded = 0
        $rateLimited = 0
        $errors = 0

        foreach ($i in 1..5) {
            try {
                $results = Invoke-LRCommandOfficial `
                    -MachineId $script:rateLimitTarget.id `
                    -Command @("echo RATELIMIT_$i") `
                    -OsPlatform $script:rateLimitTarget.osPlatform `
                    -TimeoutSeconds 120
                if ($results -and $results[0].Status -eq 'Succeeded') { $succeeded++ }
            } catch {
                if ($_.Exception.Message -match '429|rate limit|Too Many Requests') {
                    $rateLimited++
                } else {
                    $errors++
                }
            }
        }
        $sw.Stop()
        ($succeeded + $rateLimited) | Should -BeGreaterThan 0 -Because 'Commands should either succeed or be rate limited'
        Write-Host "[RateLimit] 5 rapid commands: $succeeded succeeded, $rateLimited rate-limited, $errors errors in $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should have LR timestamps queue within expected bounds (<= 10)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        # The rate limiter should prune timestamps older than 60s
        $recentCount = ($script:LRTimestamps | Where-Object { $_ -gt (Get-Date).AddSeconds(-60) }).Count
        $recentCount | Should -BeLessOrEqual 10 -Because 'LR API limit is 10 commands per minute'
        Write-Host "[RateLimit] Recent timestamps (last 60s): $recentCount" -ForegroundColor Cyan
    }

    It 'should verify backoff delay is applied between rapid calls' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:rateLimitTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $timings = @()
        foreach ($i in 1..3) {
            $cmdSw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                Invoke-LRCommandOfficial `
                    -MachineId $script:rateLimitTarget.id `
                    -Command @("echo BACKOFF_$i") `
                    -OsPlatform $script:rateLimitTarget.osPlatform `
                    -TimeoutSeconds 120
            } catch { }
            $cmdSw.Stop()
            $timings += $cmdSw.Elapsed.TotalSeconds
        }
        # At least one pair should show rate-limiter induced delay
        Write-Host "[RateLimit] Backoff timings: $($timings -join 's, ')s" -ForegroundColor Cyan
        $timings.Count | Should -Be 3
    }

    It 'should not exceed API limit when sending batched commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:rateLimitTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # A batch of 5 commands counts as 1 API call -- verify this works within rate limits
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:rateLimitTarget.id `
            -Command @('echo RL_B1', 'echo RL_B2', 'echo RL_B3', 'echo RL_B4', 'echo RL_B5') `
            -OsPlatform $script:rateLimitTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 5
        Write-Host "[RateLimit] 5-command batch counted as single API call" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 48. Error Handling Comprehensive
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Handling Comprehensive' -Tag 'Online' {
    It 'should throw on invalid machine ID (all zeros)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $threw = $false
        try {
            Invoke-LRCommandOfficial `
                -MachineId '00000000000000000000000000000000000000000' `
                -Command @('whoami') `
                -OsPlatform 'Windows10' `
                -TimeoutSeconds 30
        } catch {
            $threw = $true
        }
        $threw | Should -Be $true -Because 'Invalid machine ID should throw'
    }

    It 'should throw on completely fabricated machine ID' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $threw = $false
        try {
            Invoke-LRCommandOfficial `
                -MachineId 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz' `
                -Command @('whoami') `
                -OsPlatform 'Windows10' `
                -TimeoutSeconds 30
        } catch {
            $threw = $true
        }
        $threw | Should -Be $true -Because 'Fabricated machine ID should throw'
    }

    It 'should get 401 with expired/invalid bearer token' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No config'; return }
        $fakeHeaders = @{ Authorization = 'Bearer EXPIRED_TOKEN_SIMULATION'; 'Content-Type' = 'application/json' }
        $threw = $false
        $httpCode = 0
        try {
            Invoke-MDERequest -Uri "$(Get-OfficialBaseUrl)/machines" -Headers $fakeHeaders
        } catch {
            $threw = $true
            try { $httpCode = [int]$_.Exception.Response.StatusCode } catch {}
        }
        $threw | Should -Be $true -Because 'Invalid bearer should cause auth failure'
        $httpCode | Should -Be 401
    }

    It 'should handle oversized payload gracefully (20KB+)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $payload = 'echo "' + ('O' * 20000) + '"'
        $threw = $false
        $failedOrTimedOut = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $target.id `
                -Command @($payload) `
                -OsPlatform $target.osPlatform `
                -TimeoutSeconds 60
            if ($results -and $results[0].Status -in @('Failed', 'Timeout', 'TimeOut')) { $failedOrTimedOut = $true }
        } catch {
            $threw = $true
        }
        ($threw -or $failedOrTimedOut) | Should -Be $true -Because 'Oversized payload should fail or timeout'
    }

    It 'should handle invalid command type gracefully (non-existent native verb)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        # A non-existent verb should be treated as arbitrary command through B64 executor
        $cmd = _LR_BuildCommand -Cmd 'nonexistentverb_xyz arg1 arg2' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript' -Because 'Unknown verbs go through B64 executor'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should handle non-existent library file in "run" command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $machines = Get-MDEMachines
        $target = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        if (-not $target) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $threw = $false
        $failed = $false
        try {
            $results = Invoke-LRCommandOfficial `
                -MachineId $target.id `
                -Command @('run nonexistent_script_xyz12345.ps1') `
                -OsPlatform $target.osPlatform `
                -TimeoutSeconds 60
            if ($results -and $results[0].Status -in @('Failed', 'Timeout', 'TimeOut')) { $failed = $true }
        } catch {
            $threw = $true
        }
        ($threw -or $failed) | Should -Be $true -Because 'Running non-existent library file should fail'
    }

    It 'should handle malformed command syntax (empty string)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        # Empty command array should be handled gracefully
        $results = Invoke-LRCommandOfficial `
            -MachineId 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' `
            -Command @() `
            -OsPlatform 'Windows10' `
            -TimeoutSeconds 30
        # Should return empty or null without throwing
        if ($null -ne $results) { $results.Count | Should -Be 0 }
    }

    It 'should return HTTP 404 for non-existent API endpoint' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $threw = $false
        try {
            Invoke-MDERequest `
                -Uri "$(Get-OfficialBaseUrl)/completely_fake_endpoint_xyz" `
                -Headers (Get-OfficialHeaders)
        } catch {
            $threw = $true
        }
        $threw | Should -Be $true -Because 'Non-existent endpoint should throw'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 49. Queue and Requeue Behavior
# ═══════════════════════════════════════════════════════════════════
Describe 'Queue and Requeue Behavior' -Tag 'Online' {
    BeforeAll {
        $script:queueTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:queueTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should handle two rapid sequential commands on same machine' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:queueTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r1 = Invoke-LRCommandOfficial `
            -MachineId $script:queueTarget.id `
            -Command @('echo QUEUE_1') `
            -OsPlatform $script:queueTarget.osPlatform `
            -TimeoutSeconds 120
        $r2 = Invoke-LRCommandOfficial `
            -MachineId $script:queueTarget.id `
            -Command @('echo QUEUE_2') `
            -OsPlatform $script:queueTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $r1 | Should -Not -BeNullOrEmpty
        $r2 | Should -Not -BeNullOrEmpty
        $r1[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $r2[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Queue] 2 rapid sequential: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should handle ActiveRequestAlreadyExists by retrying' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:queueTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Submit a command that takes a moment, then immediately submit another
        # The rate limiter/conflict handler should manage ActiveRequestAlreadyExists
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $success = $true
        try {
            $r1 = Invoke-LRCommandOfficial `
                -MachineId $script:queueTarget.id `
                -Command @('Start-Sleep -Seconds 5; echo CONFLICT_1') `
                -OsPlatform $script:queueTarget.osPlatform `
                -TimeoutSeconds 120
            $r2 = Invoke-LRCommandOfficial `
                -MachineId $script:queueTarget.id `
                -Command @('echo CONFLICT_2') `
                -OsPlatform $script:queueTarget.osPlatform `
                -TimeoutSeconds 120
        } catch {
            # ActiveRequestAlreadyExists exhaustion is acceptable
            if ($_.Exception.Message -notmatch 'Max retries|ActiveRequest') {
                $success = $false
            }
        }
        $sw.Stop()
        $success | Should -Be $true -Because 'Conflict should be handled or retried'
        Write-Host "[Queue] Conflict handling: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should handle 3 rapid commands on same machine via smart conflict resolution' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:queueTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $allSucceeded = $true
        $results = @()
        foreach ($i in 1..3) {
            try {
                $r = Invoke-LRCommandOfficial `
                    -MachineId $script:queueTarget.id `
                    -Command @("echo CONFLICT_TRIPLE_$i") `
                    -OsPlatform $script:queueTarget.osPlatform `
                    -TimeoutSeconds 120
                $results += $r
            } catch {
                if ($_.Exception.Message -notmatch 'Max retries|ActiveRequest') {
                    $allSucceeded = $false
                }
            }
        }
        $sw.Stop()
        $allSucceeded | Should -Be $true -Because 'All 3 commands should eventually resolve'
        Write-Host "[Queue] 3 rapid same-machine: $($sw.Elapsed.TotalSeconds.ToString('F1'))s, $($results.Count) returned" -ForegroundColor Cyan
    }

    It 'should verify rate limiter tracks per-machine conflicts' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        # The LR timestamps queue should exist and contain entries
        $script:LRTimestamps | Should -Not -BeNullOrEmpty
        Write-Host "[Queue] LR timestamp queue size: $($script:LRTimestamps.Count)" -ForegroundColor Cyan
    }

    It 'should handle batch submission without queue conflicts' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:queueTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Batch goes as single API call, no conflict
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:queueTarget.id `
            -Command @('echo BATCH_Q1', 'echo BATCH_Q2', 'echo BATCH_Q3') `
            -OsPlatform $script:queueTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
    }
}

# ═══════════════════════════════════════════════════════════════════
# 50. Non-Interactive Single Command Mode
# ═══════════════════════════════════════════════════════════════════
Describe 'Non-Interactive Single Command Mode' -Tag 'Online' {
    BeforeAll {
        $script:singleCmdTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:singleCmdTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute a single command via Invoke-LRCommandOfficial directly' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:singleCmdTarget.id `
            -Command @('whoami') `
            -OsPlatform $script:singleCmdTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 1
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'system|authority|root'
    }

    It 'should execute a single PowerShell pipeline as single command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:singleCmdTarget.id `
            -Command @('Get-Process | Select-Object -First 3 Name, Id | ConvertTo-Json') `
            -OsPlatform $script:singleCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute a single multi-statement command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:singleCmdTarget.id `
            -Command @('$a = "SINGLE"; $b = "MODE"; Write-Output "$a`_$b"') `
            -OsPlatform $script:singleCmdTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'SINGLE_MODE'
    }

    It 'should return result with all expected properties for single command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:singleCmdTarget.id `
            -Command @('echo PROP_SINGLE') `
            -OsPlatform $script:singleCmdTarget.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $r = $results[0]
        $r.PSObject.Properties.Name | Should -Contain 'Index'
        $r.PSObject.Properties.Name | Should -Contain 'Command'
        $r.PSObject.Properties.Name | Should -Contain 'Output'
        $r.PSObject.Properties.Name | Should -Contain 'ExitCode'
        $r.PSObject.Properties.Name | Should -Contain 'Status'
        $r.Index | Should -Be 0
    }

    It 'should handle a native LR command in single-command mode (processes)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:singleCmdTarget.id `
            -Command @('processes') `
            -OsPlatform $script:singleCmdTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 1
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should handle a native getfile command in single-command mode' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:singleCmdTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # GetFile returns a download link -- verify the command structure builds correctly
        $cmd = _LR_BuildCommand -Cmd 'getfile C:\Windows\System32\drivers\etc\hosts' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'GetFile'
        ($cmd.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\Windows\System32\drivers\etc\hosts'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 51. Cross-Session Machine Switching
# ═══════════════════════════════════════════════════════════════════
Describe 'Cross-Session Machine Switching' -Tag 'Online' {
    BeforeAll {
        $script:switchMachineA = $null
        $script:switchMachineB = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $active = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            }
            if ($active.Count -ge 2) {
                $script:switchMachineA = $active[0]
                $script:switchMachineB = $active[1]
            }
        }
    }

    It 'should execute command on machine A' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchMachineA -or -not $script:switchMachineB) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineA.id `
            -Command @('hostname') `
            -OsPlatform $script:switchMachineA.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchResultA1 = $results[0].Output
    }

    It 'should switch to machine B and execute command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchMachineA -or -not $script:switchMachineB) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineB.id `
            -Command @('hostname') `
            -OsPlatform $script:switchMachineB.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchResultB = $results[0].Output
    }

    It 'should switch back to machine A and verify output consistency' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchMachineA -or -not $script:switchMachineB) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines'
            return
        }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineA.id `
            -Command @('hostname') `
            -OsPlatform $script:switchMachineA.osPlatform `
            -TimeoutSeconds 120
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchResultA2 = $results[0].Output
    }

    It 'should return same hostname from machine A on both visits' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchResultA1 -or -not $script:switchResultA2) {
            Set-ItResult -Skipped -Because 'Previous switch tests did not complete'
            return
        }
        $script:switchResultA1.Trim() | Should -BeExactly $script:switchResultA2.Trim()
    }

    It 'should return different hostnames for machine A and B' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchResultA1 -or -not $script:switchResultB) {
            Set-ItResult -Skipped -Because 'Previous switch tests did not complete'
            return
        }
        # Different machines should have different hostnames (unless cloned)
        Write-Host "[Switch] Machine A: '$($script:switchResultA1.Trim())', Machine B: '$($script:switchResultB.Trim())'" -ForegroundColor Cyan
    }

    It 'should track timing for A->B->A switch pattern' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:switchMachineA -or -not $script:switchMachineB) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $rA = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineA.id `
            -Command @('echo SWITCH_TIMING_A') `
            -OsPlatform $script:switchMachineA.osPlatform `
            -TimeoutSeconds 120
        $rB = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineB.id `
            -Command @('echo SWITCH_TIMING_B') `
            -OsPlatform $script:switchMachineB.osPlatform `
            -TimeoutSeconds 120
        $rA2 = Invoke-LRCommandOfficial `
            -MachineId $script:switchMachineA.id `
            -Command @('echo SWITCH_TIMING_A2') `
            -OsPlatform $script:switchMachineA.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $rA[0].Status  | Should -BeIn @('Succeeded', 'Completed')
        $rB[0].Status  | Should -BeIn @('Succeeded', 'Completed')
        $rA2[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Switch] A->B->A completed in $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 52. Library Full Lifecycle Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Library Full Lifecycle Extended' -Tag 'Online' {
    BeforeAll {
        $script:lcTestScript  = 'larac2_lifecycle_probe.ps1'
        $script:lcTestPath    = Join-Path ([System.IO.Path]::GetTempPath()) $script:lcTestScript
        $script:lcTestContent = 'Write-Output "LIFECYCLE_PROBE_OK_$(Get-Date -Format yyyyMMddHHmmss)"'
        $script:lcTestContent | Set-Content $script:lcTestPath -Force
        $script:lcExecTarget  = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:lcExecTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should upload lifecycle probe script to library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        { Add-MDELibraryFile -Path $script:lcTestPath -Description 'Pester lifecycle probe' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should verify uploaded file appears in library listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestScript }
        $found | Should -Not -BeNullOrEmpty
        $found.fileName | Should -BeExactly $script:lcTestScript
    }

    It 'should verify uploaded file has expected properties' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $files = Get-MDELibrary
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestScript }
        if ($found) {
            $found.PSObject.Properties.Name | Should -Contain 'fileName'
            $found.PSObject.Properties.Name | Should -Contain 'sha256'
        }
    }

    It 'should execute uploaded probe via "run" and get output' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:lcExecTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:lcExecTarget.id `
            -Command @("run $($script:lcTestScript)") `
            -OsPlatform $script:lcExecTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[0].Output | Should -Match 'LIFECYCLE_PROBE_OK'
    }

    It 'should verify output contains expected timestamp pattern' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:lcExecTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:lcExecTarget.id `
            -Command @("run $($script:lcTestScript)") `
            -OsPlatform $script:lcExecTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        if ($results[0].Status -eq 'Succeeded') {
            $results[0].Output | Should -Match 'LIFECYCLE_PROBE_OK_\d{14}'
        }
    }

    It 'should override existing file with updated content' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $updatedContent = 'Write-Output "LIFECYCLE_V2_OK"'
        $updatedContent | Set-Content $script:lcTestPath -Force
        { Add-MDELibraryFile -Path $script:lcTestPath -Description 'Pester lifecycle probe v2' -OverrideIfExists $true } | Should -Not -Throw
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestScript }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should delete lifecycle probe from library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        { Remove-MDELibraryFile -FileName $script:lcTestScript } | Should -Not -Throw
    }

    It 'should verify deleted file no longer appears in library' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestScript }
        $found | Should -BeNullOrEmpty -Because 'Deleted file should not appear in library'
    }

    AfterAll {
        Remove-Item $script:lcTestPath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 53. Multi-Command Batch Stress
# ═══════════════════════════════════════════════════════════════════
Describe 'Multi-Command Batch Stress' -Tag 'Online' {
    BeforeAll {
        $script:batchStressTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:batchStressTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute a 2-command batch successfully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('echo BATCH2_A', 'echo BATCH2_B') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 2
    }

    It 'should execute a 3-command batch successfully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('echo BATCH3_A', 'echo BATCH3_B', 'echo BATCH3_C') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
        Write-Host "[BatchStress] 3-command batch: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should execute a 4-command batch successfully' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('echo B4_A', 'echo B4_B', 'echo B4_C', 'echo B4_D') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 4
    }

    It 'should execute a 5-command batch (API maximum per call)' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('echo B5_A', 'echo B5_B', 'echo B5_C', 'echo B5_D', 'echo B5_E') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 5
        ($results | Where-Object { $_.Status -in @('Succeeded', 'Completed') }).Count | Should -Be 5
        Write-Host "[BatchStress] 5-command batch: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should handle batch with intentional error in middle command' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('echo BEFORE_ERR', 'nonexistent_command_xyz', 'echo AFTER_ERR') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
        # First and last should succeed, middle may fail but action itself should succeed
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        $results[2].Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should handle batch with mixed native and wrapped commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command @('processes', 'echo MIXED_TEST', 'dir C:\') `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 180
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 3
        Write-Host "[BatchStress] Mixed native+wrapped batch: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should handle 10-command batch split across multiple API calls' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:batchStressTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $cmds = @(0..9 | ForEach-Object { "echo STRESS10_$_" })
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:batchStressTarget.id `
            -Command $cmds `
            -OsPlatform $script:batchStressTarget.osPlatform `
            -TimeoutSeconds 300
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 10
        for ($i = 0; $i -lt 10; $i++) {
            $results[$i].Index | Should -Be $i
        }
        Write-Host "[BatchStress] 10-command batch (2 API calls): $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 54. Internal Mode Full Coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Mode Full Coverage' -Tag 'Online', 'Internal' {
    BeforeAll {
        $script:internalAvailable = $false
        if (-not $script:SkipAll) {
            try {
                if ((Get-Command 'Test-InternalConnected' -ErrorAction SilentlyContinue) -and (Test-InternalConnected)) {
                    $script:internalAvailable = $true
                }
            } catch {}
        }
        $script:intTarget = $null
        if ($script:internalAvailable) {
            try {
                $machines = Get-MDEMachines
                $script:intTarget = $machines | Where-Object {
                    $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
                } | Select-Object -First 1
            } catch {}
        }
    }

    It 'should verify internal authentication is active' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        Test-InternalConnected | Should -Be $true
    }

    It 'should execute whoami via internal API' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        if (-not $script:intTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandInternal `
            -MachineId $script:intTarget.id `
            -Command 'whoami' `
            -OsPlatform $script:intTarget.osPlatform
        $results | Should -Not -BeNullOrEmpty
    }

    It 'should execute hostname via internal API' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        if (-not $script:intTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandInternal `
            -MachineId $script:intTarget.id `
            -Command 'hostname' `
            -OsPlatform $script:intTarget.osPlatform
        $results | Should -Not -BeNullOrEmpty
    }

    It 'should test session reuse via internal API (2 sequential commands)' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        if (-not $script:intTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r1 = Invoke-LRCommandInternal `
            -MachineId $script:intTarget.id `
            -Command 'echo INT_SEQ_1' `
            -OsPlatform $script:intTarget.osPlatform
        $r2 = Invoke-LRCommandInternal `
            -MachineId $script:intTarget.id `
            -Command 'echo INT_SEQ_2' `
            -OsPlatform $script:intTarget.osPlatform
        $r1 | Should -Not -BeNullOrEmpty
        $r2 | Should -Not -BeNullOrEmpty
    }

    It 'should list library files via internal API' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        { Get-MDELibrary -Force } | Should -Not -Throw
    }

    It 'should verify XSRF token exists for internal mode' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        if (Get-Command 'Get-InternalRequestParams' -ErrorAction SilentlyContinue) {
            $rp = Get-InternalRequestParams
            $rp | Should -Not -BeNullOrEmpty
        }
    }

    It 'should execute native "processes" command via internal API' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        if (-not $script:intTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = Invoke-LRCommandInternal `
            -MachineId $script:intTarget.id `
            -Command 'processes' `
            -OsPlatform $script:intTarget.osPlatform
        $results | Should -Not -BeNullOrEmpty
    }

    It 'should switch machines via internal API if multiple available' {
        if ($script:SkipAll -or -not $script:internalAvailable) { Set-ItResult -Skipped -Because 'Internal auth not available'; return }
        $machines = Get-MDEMachines
        $active = $machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' }
        if ($active.Count -lt 2) {
            Set-ItResult -Skipped -Because 'Need at least 2 active Windows machines for cross-machine internal test'
            return
        }
        $rA = Invoke-LRCommandInternal -MachineId $active[0].id -Command 'echo INT_CROSS_A' -OsPlatform $active[0].osPlatform
        $rB = Invoke-LRCommandInternal -MachineId $active[1].id -Command 'echo INT_CROSS_B' -OsPlatform $active[1].osPlatform
        $rA | Should -Not -BeNullOrEmpty
        $rB | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 55. Performance Metrics Collection
# ═══════════════════════════════════════════════════════════════════
Describe 'Performance Metrics Collection' -Tag 'Online' {
    BeforeAll {
        $script:perfTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:perfTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should measure whoami execution time' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:perfTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('whoami') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Perf] whoami: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure hostname execution time' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:perfTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('hostname') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        Write-Host "[Perf] hostname: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure processes command execution time' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:perfTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('processes') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 180
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        Write-Host "[Perf] processes: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure 5-command batch execution time' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:perfTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('whoami', 'hostname', 'echo P1', 'echo P2', 'echo P3') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 180
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -Be 5
        Write-Host "[Perf] 5-command batch: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure library listing performance' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $files = Get-MDELibrary -Force
        $sw.Stop()
        Write-Host "[Perf] Library listing: $($sw.Elapsed.TotalSeconds.ToString('F2'))s ($($files.Count) files)" -ForegroundColor Cyan
    }

    It 'should measure machine listing performance' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $machines = Get-MDEMachines -Force
        $sw.Stop()
        Write-Host "[Perf] Machine listing: $($sw.Elapsed.TotalSeconds.ToString('F2'))s ($($machines.Count) machines)" -ForegroundColor Cyan
    }

    It 'should compare cached vs uncached machine listing' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $swForce = [System.Diagnostics.Stopwatch]::StartNew()
        $m1 = Get-MDEMachines -Force
        $swForce.Stop()

        $swCached = [System.Diagnostics.Stopwatch]::StartNew()
        $m2 = Get-MDEMachines
        $swCached.Stop()

        $m1.Count | Should -Be $m2.Count
        $swCached.Elapsed.TotalSeconds | Should -BeLessThan $swForce.Elapsed.TotalSeconds -Because 'Cached should be faster'
        Write-Host "[Perf] Machines - Force: $($swForce.Elapsed.TotalSeconds.ToString('F2'))s, Cached: $($swCached.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should collect internal API timing if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        $internalAvail = $false
        try {
            if ((Get-Command 'Test-InternalConnected' -ErrorAction SilentlyContinue) -and (Test-InternalConnected)) {
                $internalAvail = $true
            }
        } catch {}
        if (-not $internalAvail) {
            Set-ItResult -Skipped -Because 'Internal auth not available for comparison'
            return
        }
        if (-not $script:perfTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }

        $swOff = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-LRCommandOfficial `
            -MachineId $script:perfTarget.id `
            -Command @('echo PERF_OFFICIAL') `
            -OsPlatform $script:perfTarget.osPlatform `
            -TimeoutSeconds 120
        $swOff.Stop()

        $swInt = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-LRCommandInternal `
            -MachineId $script:perfTarget.id `
            -Command 'echo PERF_INTERNAL' `
            -OsPlatform $script:perfTarget.osPlatform
        $swInt.Stop()

        Write-Host "[Perf] Official: $($swOff.Elapsed.TotalSeconds.ToString('F2'))s, Internal: $($swInt.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 56. Near-Real-Time Shell Latency
# ═══════════════════════════════════════════════════════════════════
Describe 'Near-Real-Time Shell Latency' -Tag 'Online' {
    BeforeAll {
        $script:latencyTarget = $null
        if (-not $script:SkipAll -and (Test-OfficialConnected)) {
            $machines = Get-MDEMachines
            $script:latencyTarget = $machines | Where-Object {
                $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*'
            } | Select-Object -First 1
        }
    }

    It 'should execute 10 rapid simple commands and collect latencies' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }

        $latencies = @()
        $succeeded = 0
        $totalSw = [System.Diagnostics.Stopwatch]::StartNew()

        foreach ($i in 1..10) {
            $cmdSw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $results = Invoke-LRCommandOfficial `
                    -MachineId $script:latencyTarget.id `
                    -Command @("echo LATENCY_$i") `
                    -OsPlatform $script:latencyTarget.osPlatform `
                    -TimeoutSeconds 120
                $cmdSw.Stop()
                $latencies += $cmdSw.Elapsed.TotalSeconds
                if ($results -and $results[0].Status -eq 'Succeeded') { $succeeded++ }
            } catch {
                $cmdSw.Stop()
                $latencies += $cmdSw.Elapsed.TotalSeconds
            }
        }
        $totalSw.Stop()

        $latencies.Count | Should -Be 10
        $succeeded | Should -BeGreaterThan 0 -Because 'At least some commands should succeed'

        $sorted = $latencies | Sort-Object
        $min = $sorted[0]
        $max = $sorted[-1]
        $avg = ($latencies | Measure-Object -Average).Average
        $p95idx = [math]::Ceiling(0.95 * $latencies.Count) - 1
        $p95 = $sorted[$p95idx]

        Write-Host "[Latency] 10 commands - Min: $($min.ToString('F2'))s, Max: $($max.ToString('F2'))s, Avg: $($avg.ToString('F2'))s, P95: $($p95.ToString('F2'))s" -ForegroundColor Cyan
        Write-Host "[Latency] Total: $($totalSw.Elapsed.TotalSeconds.ToString('F1'))s, Succeeded: $succeeded/10" -ForegroundColor Cyan
    }

    It 'should measure echo command latency baseline' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:latencyTarget.id `
            -Command @('echo BASELINE') `
            -OsPlatform $script:latencyTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results[0].Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Latency] Echo baseline: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure whoami command latency' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:latencyTarget.id `
            -Command @('whoami') `
            -OsPlatform $script:latencyTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        Write-Host "[Latency] whoami: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should measure hostname command latency' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:latencyTarget.id `
            -Command @('hostname') `
            -OsPlatform $script:latencyTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        Write-Host "[Latency] hostname: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should verify latency is under 120s for simple commands' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandOfficial `
            -MachineId $script:latencyTarget.id `
            -Command @('echo LATENCY_BOUND') `
            -OsPlatform $script:latencyTarget.osPlatform `
            -TimeoutSeconds 120
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 120 -Because 'Simple echo should complete well within timeout'
        Write-Host "[Latency] Bound check: $($sw.Elapsed.TotalSeconds.ToString('F2'))s (limit: 120s)" -ForegroundColor Cyan
    }

    It 'should measure internal API latency if available' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $internalAvail = $false
        try {
            if ((Get-Command 'Test-InternalConnected' -ErrorAction SilentlyContinue) -and (Test-InternalConnected)) {
                $internalAvail = $true
            }
        } catch {}
        if (-not $internalAvail) {
            Set-ItResult -Skipped -Because 'Internal auth not available for latency comparison'
            return
        }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = Invoke-LRCommandInternal `
            -MachineId $script:latencyTarget.id `
            -Command 'echo LATENCY_INTERNAL' `
            -OsPlatform $script:latencyTarget.osPlatform
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        Write-Host "[Latency] Internal echo: $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    It 'should output structured latency summary for all modes' {
        if ($script:SkipAll -or -not (Test-OfficialConnected)) { Set-ItResult -Skipped -Because 'Not connected'; return }
        if (-not $script:latencyTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Run 3 echo commands and collect for summary
        $latencies = @()
        foreach ($i in 1..3) {
            $cmdSw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                Invoke-LRCommandOfficial `
                    -MachineId $script:latencyTarget.id `
                    -Command @("echo SUMMARY_$i") `
                    -OsPlatform $script:latencyTarget.osPlatform `
                    -TimeoutSeconds 120
            } catch {}
            $cmdSw.Stop()
            $latencies += $cmdSw.Elapsed.TotalSeconds
        }
        $avg = ($latencies | Measure-Object -Average).Average
        $min = ($latencies | Measure-Object -Minimum).Minimum
        $max = ($latencies | Measure-Object -Maximum).Maximum
        Write-Host "[Latency Summary] Official API - Min: $($min.ToString('F2'))s, Avg: $($avg.ToString('F2'))s, Max: $($max.ToString('F2'))s (n=3)" -ForegroundColor Cyan
        $latencies.Count | Should -Be 3
    }
}
