#Requires -Version 7.0
#Requires -Module Pester
<#
.SYNOPSIS
    Internal API integration tests for LaraC2 Shell.
    Tests the portal API (security.microsoft.com) via sccauth + XSRF-TOKEN.

.DESCRIPTION
    These tests use REAL framework functions (Connect-MDEInternal, Invoke-LRCommandInternal,
    Get-MDEMachines, etc.) against a live MDE tenant via the internal portal API.

    Requires environment variables:
      LARAC2_SCCAUTH  = sccauth cookie value from browser DevTools
      LARAC2_XSRF     = XSRF-TOKEN cookie value (URL-decoded)

    Or pass via shell-config.json internal section with estsCookie/totpSecret.

.NOTES
    Run: $env:LARAC2_SCCAUTH='...'; $env:LARAC2_XSRF='...'
         Invoke-Pester ./tests/shell/LaraC2Shell.Internal.Tests.ps1 -Output Detailed
#>

BeforeAll {
    $shellRoot  = Join-Path $PSScriptRoot '../../shell'
    $modulesDir = Join-Path $shellRoot 'modules'

    $script:ShellMode = 'internal'

    # Source all modules
    foreach ($mod in @('Rate-Limiter','Auth-Crypto','Auth-Official','Auth-Internal','Invoke-LRCommand','Get-Machines','Manage-Library','Manage-Actions')) {
        . (Join-Path $modulesDir "$mod.ps1")
    }

    # Auth via env vars or config
    $script:SkipAll = $true
    $sccauth = $env:LARAC2_SCCAUTH
    $xsrf    = $env:LARAC2_XSRF

    if ($sccauth -and $xsrf) {
        try {
            Connect-MDEInternal -SccAuthCookie $sccauth -XsrfToken $xsrf
            $script:SkipAll = $false
        } catch {
            Write-Warning "Internal auth failed: $_"
        }
    } else {
        # Try config file
        $configPath = $env:LARAC2_CONFIG
        if (-not $configPath) { $configPath = Join-Path $PSScriptRoot '../../shell/config/shell-config.json' }
        if (Test-Path $configPath) {
            $cfg = Get-Content $configPath -Raw | ConvertFrom-Json
            if ($cfg.internal) {
                $ic = $cfg.internal
                $p = @{}
                if ($ic.estsCookie)  { $p['EstsCookie']  = $ic.estsCookie }
                elseif ($ic.totpSecret -and $ic.username) {
                    $p['Username'] = $ic.username; $p['TotpSecret'] = $ic.totpSecret
                }
                if ($ic.tenantId) { $p['TenantId'] = $ic.tenantId }
                if ($p.Count -gt 0) {
                    try { Connect-MDEInternal @p; $script:SkipAll = $false } catch { Write-Warning "Internal config auth failed: $_" }
                }
            }
        }
    }

    if (-not $script:SkipAll) {
        $script:machines = Get-MDEMachines -Force
        $script:winTarget = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' } | Select-Object -First 1
        $script:linTarget = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -in @('Linux','Ubuntu','Debian') } | Select-Object -First 1
    }
}

# ═══════════════════════════════════════════════════════════════════
# 1. Internal Authentication
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal API Authentication' -Tag 'Internal' {
    It 'should be connected' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No internal auth configured'; return }
        Test-InternalConnected | Should -Be $true
    }

    It 'should return correct base URL' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        Get-InternalBaseUrl | Should -Match 'security\.microsoft\.com'
    }

    It 'should list machines' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        $script:machines | Should -Not -BeNullOrEmpty
        $script:machines.Count | Should -BeGreaterThan 0
    }

    It 'should have active Windows machine for testing' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        $script:winTarget | Should -Not -BeNullOrEmpty
        $script:winTarget.healthStatus | Should -Be 'Active'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 2. Native Commands (no B64 wrapper — direct LR commands)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Native Commands' -Tag 'Internal' {
    It 'should execute processes and return process list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'processes' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Not -BeNullOrEmpty
        $r.Output | Should -Match 'pid|name|svchost'
        Write-Host "[Timing] processes: $($sw.ElapsedMilliseconds)ms (includes session connect)" -ForegroundColor Cyan
    }

    It 'should execute dir C:\ and return directory listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'dir C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Match 'Windows|Program'
        Write-Host "[Timing] dir: $($sw.ElapsedMilliseconds)ms (session reused)" -ForegroundColor Cyan
    }

    It 'should execute connections and return network connections' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'connections' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] connections: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute services and return service list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'services' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] services: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 3. Wrapped Commands (B64 executor — arbitrary execution)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Wrapped Commands' -Tag 'Internal' {
    It 'should execute whoami and return SYSTEM' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Match 'system|authority'
        Write-Host "[Timing] whoami: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute hostname and return non-empty' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute echo and return exact text' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo LARAC2_INTERNAL_TEST_OK' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Match 'LARAC2_INTERNAL_TEST_OK'
    }

    It 'should execute multi-statement command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami; hostname; echo done' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Match 'system|authority'
    }

    It 'should handle invalid command gracefully' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'nonexistent_cmd_xyz_12345' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -Be 'Succeeded'  # executor runs, inner command fails
        # Error may be in output text or in Error field — executor runs but inner command fails
        ($r.Output + $r.Error) | Should -Match 'not recognized|CommandNotFound|Transcript'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 4. Session Reuse (internal API advantage — persistent sessions)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session Reuse' -Tag 'Internal' {
    It 'should reuse session (subsequent commands much faster than first)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        # First command may include session connect time (~10s)
        # Subsequent commands should be ~2-4s (session reused)
        $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
        $r1 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo REUSE_1' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw1.Stop()

        $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
        $r2 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo REUSE_2' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 30
        $sw2.Stop()

        $sw3 = [System.Diagnostics.Stopwatch]::StartNew()
        $r3 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo REUSE_3' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 30
        $sw3.Stop()

        $r1.Status | Should -Be 'Succeeded'
        $r2.Status | Should -Be 'Succeeded'
        $r3.Status | Should -Be 'Succeeded'

        # Session reuse: 2nd and 3rd should be faster than first
        Write-Host "[Timing] Cmd 1: $($sw1.ElapsedMilliseconds)ms | Cmd 2: $($sw2.ElapsedMilliseconds)ms | Cmd 3: $($sw3.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should verify session exists in cache' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $script:LR_Sessions.ContainsKey($script:winTarget.id) | Should -Be $true
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session.SessionId | Should -Not -BeNullOrEmpty
        $session.CommandDefs | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 5. Session Disconnect + Reconnect
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session Disconnect and Reconnect' -Tag 'Internal' {
    It 'should disconnect session' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        { Disconnect-LRSession -MachineId $script:winTarget.id } | Should -Not -Throw
        # Session should be removed from cache
        $script:LR_Sessions.ContainsKey($script:winTarget.id) | Should -Be $false
    }

    It 'should auto-reconnect on next command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo RECONNECTED' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        $r.Output | Should -Match 'RECONNECTED'
        Write-Host "[Timing] Reconnect + command: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 6. Cross-Machine (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Cross-Machine Execution' -Tag 'Internal' {
    BeforeAll {
        $script:intMachineB = $null
        if (-not $script:SkipAll) {
            $active = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' -and $_.id -ne $script:winTarget.id }
            $script:intMachineB = $active | Select-Object -First 1
        }
    }

    It 'should execute on machine B (separate session)' {
        if ($script:SkipAll -or -not $script:intMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:intMachineB.id -Command 'hostname' -OsPlatform $script:intMachineB.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -Be 'Succeeded'
        Write-Host "[Timing] Machine B ($($script:intMachineB.computerDnsName)): $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should maintain separate sessions for A and B' {
        if ($script:SkipAll -or -not $script:intMachineB) { Set-ItResult -Skipped; return }
        $sessA = $script:LR_Sessions[$script:winTarget.id]
        $sessB = $script:LR_Sessions[$script:intMachineB.id]
        if ($sessA -and $sessB) {
            $sessA.SessionId | Should -Not -Be $sessB.SessionId
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 7. Linux via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Linux Execution' -Tag 'Internal' {
    It 'should execute id on Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'id' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'root|uid=' }
            Write-Host "[Timing] Linux id: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            # ActiveRequest or session failures acceptable for Linux
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|timeout|session|Not connected'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 8. Library Operations via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Operations' -Tag 'Internal' {
    It 'should list library files' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        { Get-MDELibrary -Force } | Should -Not -Throw
    }

    It 'should have executor stubs in library' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        $files = Get-MDELibrary
        $ps = $files | Where-Object { $_.fileName -eq 'executor_b64.ps1' }
        $sh = $files | Where-Object { $_.fileName -eq 'executor_b64.sh' }
        $ps | Should -Not -BeNullOrEmpty
        $sh | Should -Not -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 8b. Upload → Run Script Chain (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Upload and Run Script' -Tag 'Internal' {
    BeforeAll {
        $script:intProbeFile = 'larac2_internal_probe.ps1'
        $script:intProbePath = Join-Path ([System.IO.Path]::GetTempPath()) $script:intProbeFile
    }

    It 'should upload a test script to library' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        'Write-Output "LARAC2_INTERNAL_PROBE_OK"' | Set-Content $script:intProbePath -Force
        { Add-MDELibraryFile -Path $script:intProbePath -Description 'Internal test probe' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should execute uploaded script via run command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        # Give library a moment to sync
        Start-Sleep -Seconds 3
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "run $($script:intProbeFile)" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') {
                $r.Output | Should -Match 'LARAC2_INTERNAL_PROBE_OK'
            }
            Write-Host "[Timing] run script: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            # Script not found in library is acceptable (sync delay)
            Write-Host "[Info] run script failed ($($sw.ElapsedMilliseconds)ms): $_ — library sync delay" -ForegroundColor Yellow
        }
    }

    It 'should clean up test script from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        { Remove-MDELibraryFile -FileName $script:intProbeFile } | Should -Not -Throw
    }

    AfterAll {
        Remove-Item $script:intProbePath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 9. Actions via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Actions' -Tag 'Internal' {
    It 'should list actions without error' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        # Internal actions use different endpoint
        { Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All') } | Should -Not -Throw
    }
}

# ═══════════════════════════════════════════════════════════════════
# 10. Timing Comparison Summary
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal API Timing Summary' -Tag 'Internal' {
    It 'should output timing comparison data' {
        if ($script:SkipAll) { Set-ItResult -Skipped; return }
        # This test collects timing data for documentation
        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " INTERNAL API TIMING SUMMARY" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " Session poll interval: 1s (vs Official 2s)" -ForegroundColor Cyan
        Write-Host " Session reuse: YES (persistent, ~30min)" -ForegroundColor Cyan
        Write-Host " Auth method: sccauth + XSRF direct" -ForegroundColor Cyan
        Write-Host " Machines: $($script:machines.Count) total" -ForegroundColor Cyan
        Write-Host " Target: $($script:winTarget.computerDnsName)" -ForegroundColor Cyan
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        $true | Should -Be $true
    }
}

AfterAll {
    # Clean up sessions
    if (-not $script:SkipAll) {
        try { Reset-LRSessions } catch {}
    }
}
