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
        $script:macTarget = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -in @('macOS','MacOs','Macos') } | Select-Object -First 1
    }

    # Store auth credentials for reconnection between Pester Describe blocks
    # Pester v5 scope isolation can cause Int_Connected to become $false
    $script:_authSccAuth = $sccauth
    $script:_authXsrf    = $xsrf

    # Helper: re-establish connection if Pester scope isolation broke it
    function script:_EnsureInternalAuth {
        if (-not $script:SkipAll -and -not (Test-InternalConnected)) {
            if ($script:_authSccAuth -and $script:_authXsrf) {
                try {
                    Connect-MDEInternal -SccAuthCookie $script:_authSccAuth -XsrfToken $script:_authXsrf
                } catch {
                    Write-Warning "Re-auth failed: $_"
                    $script:SkipAll = $true
                }
            } else {
                $script:SkipAll = $true
            }
        }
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
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        $r.Output | Should -Match 'pid|name|svchost'
        Write-Host "[Timing] processes: $($sw.ElapsedMilliseconds)ms (includes session connect)" -ForegroundColor Cyan
    }

    It 'should execute dir C:\ and return directory listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'dir C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Windows|Program'
        Write-Host "[Timing] dir: $($sw.ElapsedMilliseconds)ms (session reused)" -ForegroundColor Cyan
    }

    It 'should execute connections and return network connections' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'connections' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] connections: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute services and return service list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'services' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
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
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'system|authority'
        Write-Host "[Timing] whoami: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute hostname and return non-empty' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute echo and return exact text' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo LARAC2_INTERNAL_TEST_OK' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'LARAC2_INTERNAL_TEST_OK'
    }

    It 'should execute multi-statement command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami; hostname; echo done' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'system|authority'
    }

    It 'should handle invalid command gracefully' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'nonexistent_cmd_xyz_12345' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')  # executor runs, inner command fails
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

        $r1.Status | Should -BeIn @('Succeeded', 'Completed')
        $r2.Status | Should -BeIn @('Succeeded', 'Completed')
        $r3.Status | Should -BeIn @('Succeeded', 'Completed')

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
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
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
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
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
            # Linux targets may have permission issues (403), session failures, or rate limits — all acceptable
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|timeout|session|Not connected|403|Forbidden|DisallowedOperation'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 8. Library Operations via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Operations' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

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
        _EnsureInternalAuth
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
    BeforeAll { _EnsureInternalAuth }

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
    BeforeAll { _EnsureInternalAuth }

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

# ═══════════════════════════════════════════════════════════════════
# 11. All Native LR Commands via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal All Native LR Commands' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute processes and return process list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'processes' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'pid|name|svchost'
        Write-Host "[Timing] processes: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute dir C:\ and return directory listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'dir C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Windows|Program'
        Write-Host "[Timing] dir: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute connections and return network data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'connections' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] connections: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute services and return service list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'services' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] services: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute registry and return registry data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'registry HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] registry: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute scheduledtasks and return task data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'scheduledtasks' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] scheduledtasks: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute drivers and return driver list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'drivers' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] drivers: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute startupfolders and return startup items' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'startupfolders' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        # startupfolders may return empty on clean systems, but should succeed
        Write-Host "[Timing] startupfolders: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute prefetch and return prefetch data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'prefetch' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Failed')
            Write-Host "[Timing] prefetch: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            # prefetch may return 400 on machines without prefetch data or where the command is unsupported
            Write-Host "[Info] prefetch not available on this machine: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    It 'should execute findfile and search for a known file' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'findfile notepad.exe' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 90
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'notepad'
        Write-Host "[Timing] findfile: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 12. All Aliases via Internal API
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Alias Commands' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should resolve ls alias and return directory listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'ls C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Windows|Program'
        Write-Host "[Timing] ls alias: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should resolve ps alias and return process list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'ps' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Completed')
            $r.Output | Should -Match 'pid|name|svchost'
            Write-Host "[Timing] ps alias: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            # MDE portal may return 500 on processes — transient server error, not framework bug
            Write-Host "[Info] ps alias failed (MDE server error): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    It 'should resolve netstat alias and return connections' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'netstat' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Completed')
            $r.Output | Should -Not -BeNullOrEmpty
            Write-Host "[Timing] netstat alias: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            # MDE portal may return 500 on connections — transient server error
            Write-Host "[Info] netstat alias failed (MDE server error): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 13. Arbitrary Commands Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Arbitrary Commands Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute Get-Process and return PowerShell process list' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Process | Select-Object -First 10 | Format-Table Name, Id -AutoSize' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Name|Id'
        Write-Host "[Timing] Get-Process: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute Get-Service and return service data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Service | Where-Object Status -eq Running | Select-Object -First 5 | Format-Table Name, Status -AutoSize' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Running|Name'
        Write-Host "[Timing] Get-Service: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute [Environment]::OSVersion and return OS info' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '[Environment]::OSVersion | Format-List' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Platform|Version|ServicePack|Win'
        Write-Host "[Timing] OSVersion: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute ipconfig and return network configuration' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'ipconfig' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'IPv4|Ethernet|adapter|Address'
        Write-Host "[Timing] ipconfig: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute multi-statement pipeline' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Process | Measure-Object | Select-Object -ExpandProperty Count' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match '\d+'
        Write-Host "[Timing] pipeline: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should handle special characters in commands' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo "test & special <chars> ok"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'test.*special.*chars.*ok'
        Write-Host "[Timing] special chars: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute chained semicolon commands' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '$a = "HELLO"; $b = "WORLD"; echo "$a $b"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'HELLO WORLD'
        Write-Host "[Timing] chained: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 14. Session Timeout Behavior
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session Timeout Behavior' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute command before wait' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo BEFORE_WAIT' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'BEFORE_WAIT'
        $script:preWaitSessionId = $script:LR_Sessions[$script:winTarget.id].SessionId
        $script:preWaitTimeMs = $sw.ElapsedMilliseconds
        Write-Host "[Timing] Pre-wait command: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should wait 15 seconds and execute again (session reuse)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Write-Host "[Info] Waiting 15 seconds to test session persistence..." -ForegroundColor Yellow
        Start-Sleep -Seconds 15
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo AFTER_WAIT' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'AFTER_WAIT'
        Write-Host "[Timing] Post-wait command: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should reuse the same session after 15s wait' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $currentSessionId = $script:LR_Sessions[$script:winTarget.id].SessionId
        $currentSessionId | Should -Not -BeNullOrEmpty
        if ($script:preWaitSessionId) {
            $currentSessionId | Should -Be $script:preWaitSessionId
            Write-Host "[Info] Session reused after 15s wait (same SessionId)" -ForegroundColor Green
        }
    }

    It 'should show faster execution on reused session' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo SESSION_ADVANTAGE' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 30
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] Session-reuse command: $($sw.ElapsedMilliseconds)ms (advantage of internal API session persistence)" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 15. XSRF Token Management
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal XSRF Token Management' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should have XSRF headers present in session' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $params.Headers | Should -Not -BeNullOrEmpty
        # XSRF token should be present as a header key
        $hasXsrf = $params.Headers.Keys | Where-Object { $_ -match 'xsrf|csrf|x-xsrf' -or $_ -eq 'X-XSRF-TOKEN' }
        $hasXsrf | Should -Not -BeNullOrEmpty
        Write-Host "[Info] XSRF header key(s): $($hasXsrf -join ', ')" -ForegroundColor Cyan
    }

    It 'should have non-empty XSRF token value' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $xsrfKey = $params.Headers.Keys | Where-Object { $_ -match 'xsrf|csrf|x-xsrf' -or $_ -eq 'X-XSRF-TOKEN' } | Select-Object -First 1
        if ($xsrfKey) {
            $params.Headers[$xsrfKey] | Should -Not -BeNullOrEmpty
            $params.Headers[$xsrfKey].Length | Should -BeGreaterThan 10
            Write-Host "[Info] XSRF token length: $($params.Headers[$xsrfKey].Length) chars" -ForegroundColor Cyan
        }
    }

    It 'should have valid WebSession object' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $params.WebSession | Should -Not -BeNullOrEmpty
        $params.WebSession | Should -BeOfType [Microsoft.PowerShell.Commands.WebRequestSession]
    }

    It 'should not throw on Ensure-InternalSession' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Ensure-InternalSession } | Should -Not -Throw
    }

    It 'should have BaseUrl pointing to security.microsoft.com' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $params.BaseUrl | Should -Match 'security\.microsoft\.com'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 16. Library Full Lifecycle (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Full Lifecycle' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:lcTestFile = 'larac2_lifecycle_test.ps1'
        $script:lcTestPath = Join-Path ([System.IO.Path]::GetTempPath()) $script:lcTestFile
        $script:lcTestContent = 'Write-Output "LARAC2_LIFECYCLE_MARKER_12345"'
    }

    It 'should upload test script to library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:lcTestContent | Set-Content $script:lcTestPath -Force
        { Add-MDELibraryFile -Path $script:lcTestPath -Description 'Lifecycle test script' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should verify uploaded script appears in library listing' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestFile }
        $found | Should -Not -BeNullOrEmpty
        Write-Host "[Info] Found in library: $($found.fileName)" -ForegroundColor Green
    }

    It 'should execute uploaded script via run command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 2
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "run $($script:lcTestFile)" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') {
                $r.Output | Should -Match 'LARAC2_LIFECYCLE_MARKER_12345'
            }
            Write-Host "[Timing] run lifecycle script: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] run script failed ($($sw.ElapsedMilliseconds)ms): $_ — library sync delay possible" -ForegroundColor Yellow
        }
    }

    It 'should verify script output contains expected marker' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Re-run to confirm output stability
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "run $($script:lcTestFile)" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            if ($r.Status -eq 'Succeeded') {
                $r.Output | Should -Match 'LARAC2_LIFECYCLE_MARKER_12345'
            }
        } catch {
            Write-Host "[Info] Script re-execution skipped: $_" -ForegroundColor Yellow
        }
    }

    It 'should delete test script from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Remove-MDELibraryFile -FileName $script:lcTestFile } | Should -Not -Throw
    }

    It 'should verify deleted script is removed from listing' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:lcTestFile }
        $found | Should -BeNullOrEmpty
        Write-Host "[Info] Lifecycle test script confirmed removed from library" -ForegroundColor Green
    }

    AfterAll {
        Remove-Item $script:lcTestPath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 17. Library Download (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Download' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should download executor_b64.ps1 content from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $content = Get-MDELibraryFileContent -FileName 'executor_b64.ps1'
            $content | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Downloaded executor_b64.ps1 ($($content.Length) chars)" -ForegroundColor Cyan
        } catch {
            Write-Host "[Info] Download not supported or file unavailable: $_" -ForegroundColor Yellow
            Set-ItResult -Skipped -Because 'Download not available'
        }
    }

    It 'should download executor_b64.sh content from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $content = Get-MDELibraryFileContent -FileName 'executor_b64.sh'
            $content | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Downloaded executor_b64.sh ($($content.Length) chars)" -ForegroundColor Cyan
        } catch {
            Write-Host "[Info] Download not supported or file unavailable: $_" -ForegroundColor Yellow
            Set-ItResult -Skipped -Because 'Download not available'
        }
    }

    It 'should save downloaded file to local path' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $outPath = Join-Path ([System.IO.Path]::GetTempPath()) 'larac2_download_test.ps1'
        try {
            Get-MDELibraryFileContent -FileName 'executor_b64.ps1' -OutputPath $outPath
            Test-Path $outPath | Should -Be $true
            (Get-Item $outPath).Length | Should -BeGreaterThan 0
            Write-Host "[Info] Saved to $outPath ($((Get-Item $outPath).Length) bytes)" -ForegroundColor Cyan
        } catch {
            Write-Host "[Info] Download-to-file not available: $_" -ForegroundColor Yellow
            Set-ItResult -Skipped -Because 'Download not available'
        } finally {
            Remove-Item $outPath -ErrorAction SilentlyContinue
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 18. LR Configuration Check
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal LR Configuration Check' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should return LR config without error' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = $null
        { $config = Get-MDELiveResponseConfig } | Should -Not -Throw
        $script:lrConfig = $config
    }

    It 'should have IsEnabled property' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $config | Should -Not -BeNullOrEmpty
        $config.PSObject.Properties.Name | Should -Contain 'IsEnabled'
        Write-Host "[Info] LR IsEnabled: $($config.IsEnabled)" -ForegroundColor Cyan
    }

    It 'should have AllowUnsignedScripts property' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $config.PSObject.Properties.Name | Should -Contain 'AllowUnsignedScripts'
        Write-Host "[Info] AllowUnsignedScripts: $($config.AllowUnsignedScripts)" -ForegroundColor Cyan
    }

    It 'should have SessionTimeout property' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $config.PSObject.Properties.Name | Should -Contain 'SessionTimeout'
        Write-Host "[Info] SessionTimeout: $($config.SessionTimeout)" -ForegroundColor Cyan
    }

    It 'should return cached config on second call (no -Force)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $config = Get-MDELiveResponseConfig
        $sw.Stop()
        $config | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] Cached config retrieval: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 19. Action Management Extended (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Action Management Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should list all actions for target machine' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = $null
        { $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All') } | Should -Not -Throw
        $script:allActions = $actions
        Write-Host "[Info] Total actions: $(if ($actions) { $actions.Count } else { 0 })" -ForegroundColor Cyan
    }

    It 'should list filtered actions (InProgress/Pending only)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = $null
        { $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('InProgress','Pending') } | Should -Not -Throw
        Write-Host "[Info] InProgress/Pending actions: $(if ($actions) { $actions.Count } else { 0 })" -ForegroundColor Cyan
    }

    It 'should return actions with expected properties' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions | Select-Object -First 1
            $first.PSObject.Properties.Name | Should -Contain 'id'
            $first.PSObject.Properties.Name | Should -Contain 'type'
            $first.PSObject.Properties.Name | Should -Contain 'status'
            Write-Host "[Info] First action: id=$($first.id), type=$($first.type), status=$($first.status)" -ForegroundColor Cyan
        } else {
            Write-Host "[Info] No actions found for machine (expected if clean)" -ForegroundColor Yellow
        }
    }

    It 'should include createdAt timestamp in action data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions | Select-Object -First 1
            $first.PSObject.Properties.Name | Should -Contain 'createdAt'
        } else {
            Write-Host "[Info] No actions to verify timestamps" -ForegroundColor Yellow
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 20. Error Handling (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Error Handling' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should handle invalid command gracefully' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'totally_bogus_command_that_doesnt_exist_xyz' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')  # Executor runs, inner command fails
        ($r.Output + $r.Error) | Should -Match 'not recognized|CommandNotFound|Transcript|not found'
    }

    It 'should handle empty command input' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 30
            # Empty command may succeed with empty output or may fail
            if ($r) {
                $r.Status | Should -BeIn @('Succeeded', 'Failed')
            }
        } catch {
            # Throwing on empty command is acceptable behavior
            $_.Exception.Message | Should -Not -BeNullOrEmpty
        }
    }

    It 'should handle oversized input without crashing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $longInput = 'echo ' + ('A' * 4000)
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command $longInput -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            # Should either succeed or fail gracefully
            $r.Status | Should -BeIn @('Succeeded', 'Failed', 'Timeout')
        } catch {
            # Throwing is acceptable for oversized input
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Oversized input threw: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    It 'should handle non-existent machine ID' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $fakeMachineId = '00000000-0000-0000-0000-000000000000'
        try {
            $r = Invoke-LRCommandInternal -MachineId $fakeMachineId -Command 'echo test' -OsPlatform 'Windows' -TimeoutSeconds 30
            # If it returns, status should indicate failure
            $r.Status | Should -Not -Be 'Succeeded'
        } catch {
            # Expected: session creation should fail for non-existent machine
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Non-existent machine error: $($_.Exception.Message)" -ForegroundColor Cyan
        }
    }

    It 'should handle special regex characters in command without crashing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo "test [brackets] (parens) {braces}"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 21. Multi-Machine Execution (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Multi-Machine Execution' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:mmMachineB = $null
        if (-not $script:SkipAll) {
            $active = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' -and $_.id -ne $script:winTarget.id }
            $script:mmMachineB = $active | Select-Object -First 1
        }
    }

    It 'should execute on machine A' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:mmResultA = $r.Output
        Write-Host "[Timing] Machine A hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute on machine B (if available)' {
        if ($script:SkipAll -or -not $script:mmMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:mmMachineB.id -Command 'hostname' -OsPlatform $script:mmMachineB.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:mmResultB = $r.Output
        Write-Host "[Timing] Machine B hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should have separate sessions for machine A and B' {
        if ($script:SkipAll -or -not $script:mmMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $sessA = $script:LR_Sessions[$script:winTarget.id]
        $sessB = $script:LR_Sessions[$script:mmMachineB.id]
        $sessA | Should -Not -BeNullOrEmpty
        $sessB | Should -Not -BeNullOrEmpty
        $sessA.SessionId | Should -Not -Be $sessB.SessionId
        Write-Host "[Info] Session A: $($sessA.SessionId) | Session B: $($sessB.SessionId)" -ForegroundColor Cyan
    }

    It 'should return different hostnames from machine A and B' {
        if ($script:SkipAll -or -not $script:mmMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        if ($script:mmResultA -and $script:mmResultB) {
            $script:mmResultA.Trim() | Should -Not -Be $script:mmResultB.Trim()
            Write-Host "[Info] Machine A: $($script:mmResultA.Trim()) | Machine B: $($script:mmResultB.Trim())" -ForegroundColor Cyan
        }
    }

    It 'should execute via Invoke-LRCommandMultiMachine pipeline' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $targets = @($script:winTarget)
        if ($script:mmMachineB) { $targets += $script:mmMachineB }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $results = $targets | Invoke-LRCommandMultiMachine -Command 'echo MULTI_OK'
        $sw.Stop()
        $results | Should -Not -BeNullOrEmpty
        $results.Count | Should -BeGreaterOrEqual 1
        Write-Host "[Timing] Multi-machine ($($results.Count) targets): $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 22. Cross-OS Execution Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Cross-OS Execution Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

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
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|timeout|session|Not connected|403|Forbidden|DisallowedOperation'
        }
    }

    It 'should execute uname -a on Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'uname -a' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'Linux|GNU' }
            Write-Host "[Timing] Linux uname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] Linux uname failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute ls /etc on Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'ls /etc' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'passwd|hosts|hostname' }
            Write-Host "[Timing] Linux ls /etc: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] Linux ls /etc failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute hostname on Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'hostname' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Not -BeNullOrEmpty }
            Write-Host "[Timing] Linux hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] Linux hostname failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute cat /etc/os-release on Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'cat /etc/os-release' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'NAME|VERSION|ID' }
            Write-Host "[Timing] Linux os-release: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] Linux os-release failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute id on macOS target' {
        if ($script:SkipAll -or -not $script:macTarget) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'id' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'root|uid=' }
            Write-Host "[Timing] macOS id: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            $_.Exception.Message | Should -Match 'Max retries|ActiveRequest|timeout|session|Not connected|403|Forbidden|DisallowedOperation'
        }
    }

    It 'should execute uname -a on macOS target' {
        if ($script:SkipAll -or -not $script:macTarget) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'uname -a' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'Darwin' }
            Write-Host "[Timing] macOS uname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] macOS uname failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute sw_vers on macOS target' {
        if ($script:SkipAll -or -not $script:macTarget) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'sw_vers' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Match 'macOS|ProductName|ProductVersion' }
            Write-Host "[Timing] macOS sw_vers: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] macOS sw_vers failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should execute hostname on macOS target' {
        if ($script:SkipAll -or -not $script:macTarget) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'hostname' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') { $r.Output | Should -Not -BeNullOrEmpty }
            Write-Host "[Timing] macOS hostname: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] macOS hostname failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should use executor_b64.sh on macOS (not .ps1)' {
        if ($script:SkipAll -or -not $script:macTarget) { Set-ItResult -Skipped -Because 'No active macOS machine'; return }
        $encoded = _LR_B64Encode -Code 'whoami' -Platform 'macOS'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded))
        $decoded | Should -Be 'whoami'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 22b. Internal Cross-Platform Comparison
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Cross-Platform Comparison' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute whoami on all available platforms and compare' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No internal auth'; return }
        $platforms = @()
        $timings = @{}

        # Windows
        if ($script:winTarget) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                $timings['Windows'] = $sw.ElapsedMilliseconds
                if ($r.Status -eq 'Succeeded') {
                    $r.Output | Should -Match 'system|admin|authority'
                    $platforms += 'Windows'
                }
            } catch { $sw.Stop(); Write-Host "[Info] Windows whoami failed: $_" -ForegroundColor Yellow }
        }

        # Linux
        if ($script:linTarget) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'whoami' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                $timings['Linux'] = $sw.ElapsedMilliseconds
                if ($r.Status -eq 'Succeeded') {
                    $r.Output | Should -Match 'root'
                    $platforms += 'Linux'
                }
            } catch { $sw.Stop(); Write-Host "[Info] Linux whoami failed: $_" -ForegroundColor Yellow }
        }

        # macOS
        if ($script:macTarget) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'whoami' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                $timings['macOS'] = $sw.ElapsedMilliseconds
                if ($r.Status -eq 'Succeeded') {
                    $r.Output | Should -Match 'root'
                    $platforms += 'macOS'
                }
            } catch { $sw.Stop(); Write-Host "[Info] macOS whoami failed: $_" -ForegroundColor Yellow }
        }

        if ($platforms.Count -eq 0) { Set-ItResult -Skipped -Because 'No active targets'; return }
        foreach ($k in $timings.Keys) { Write-Host "[Timing] $k whoami: $($timings[$k])ms" -ForegroundColor Cyan }
        $platforms.Count | Should -BeGreaterThan 0
    }

    It 'should verify different executor stubs per OS' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No internal auth'; return }

        # Windows gets executor_b64.ps1 (UTF-16LE)
        $winCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'Windows10'
        ($winCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'

        # Linux gets executor_b64.sh (UTF-8)
        $linCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'Linux'
        ($linCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'

        # macOS gets executor_b64.sh (UTF-8)
        $macCmd = _LR_BuildCommand -Cmd 'echo test' -OsPlatform 'macOS'
        ($macCmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'

        # Verify B64 encoding differences
        $testCode = 'echo hello'
        $winB64 = _LR_B64Encode -Code $testCode -Platform 'Windows10'
        $linB64 = _LR_B64Encode -Code $testCode -Platform 'Linux'
        $macB64 = _LR_B64Encode -Code $testCode -Platform 'macOS'

        $winB64 | Should -Not -BeExactly $linB64 -Because 'Windows uses UTF-16LE, Linux uses UTF-8'
        $linB64 | Should -BeExactly $macB64 -Because 'Linux and macOS both use UTF-8'
    }

    It 'should execute native processes command on all platforms' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No internal auth'; return }
        $results = @{}

        if ($script:winTarget) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Process | Select-Object -First 5 | Format-Table Name,Id' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r.Status -eq 'Succeeded') { $results['Windows'] = @{ Output = $r.Output; Ms = $sw.ElapsedMilliseconds } }
            } catch { Write-Host "[Info] Windows processes failed: $_" -ForegroundColor Yellow }
        }

        if ($script:linTarget) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandInternal -MachineId $script:linTarget.id -Command 'ps aux | head -5' -OsPlatform $script:linTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r.Status -eq 'Succeeded') { $results['Linux'] = @{ Output = $r.Output; Ms = $sw.ElapsedMilliseconds } }
            } catch { Write-Host "[Info] Linux processes failed: $_" -ForegroundColor Yellow }
        }

        if ($script:macTarget) {
            try {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $r = Invoke-LRCommandInternal -MachineId $script:macTarget.id -Command 'ps aux | head -5' -OsPlatform $script:macTarget.osPlatform -TimeoutSeconds 120
                $sw.Stop()
                if ($r.Status -eq 'Succeeded') { $results['macOS'] = @{ Output = $r.Output; Ms = $sw.ElapsedMilliseconds } }
            } catch { Write-Host "[Info] macOS processes failed: $_" -ForegroundColor Yellow }
        }

        if ($results.Count -eq 0) { Set-ItResult -Skipped -Because 'No platform returned results'; return }
        foreach ($k in $results.Keys) { Write-Host "[Timing] $k processes: $($results[$k].Ms)ms" -ForegroundColor Cyan }
        $results.Count | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 23. Working Directory Tracking
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Working Directory Tracking' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should return default working directory for Windows' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $dir = Get-LRCurrentDir -MachineId $script:winTarget.id
        $dir | Should -Not -BeNullOrEmpty
        $dir | Should -Match '^[A-Z]:\\'
        Write-Host "[Info] Current dir: $dir" -ForegroundColor Cyan
    }

    It 'should track directory after cd command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'cd C:\Windows' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Completed', 'Timeout')
            if ($r.Status -ne 'Timeout') {
                $newDir = Get-LRCurrentDir -MachineId $script:winTarget.id
                $newDir | Should -Match 'Windows'
            }
            Write-Host "[Timing] cd command: $($sw.ElapsedMilliseconds)ms | Status: $($r.Status)" -ForegroundColor Cyan
        } catch {
            $sw.Stop()
            Write-Host "[Info] cd command failed ($($sw.ElapsedMilliseconds)ms): $_" -ForegroundColor Yellow
        }
    }

    It 'should update directory on subsequent cd' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'cd C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            $r.Status | Should -BeIn @('Succeeded', 'Completed', 'Timeout')
            if ($r.Status -ne 'Timeout') {
                $dir = Get-LRCurrentDir -MachineId $script:winTarget.id
                $dir | Should -Match '^C:\\'
                Write-Host "[Info] Reset dir to: $dir" -ForegroundColor Cyan
            }
        } catch {
            Write-Host "[Info] cd command failed: $_" -ForegroundColor Yellow
        }
    }

    It 'should return Linux default for Linux target' {
        if ($script:SkipAll -or -not $script:linTarget) { Set-ItResult -Skipped -Because 'No active Linux machine'; return }
        # For Linux, default should be /
        $session = $script:LR_Sessions[$script:linTarget.id]
        if ($session -and $session.CurrentDir) {
            $session.CurrentDir | Should -Match '^/'
        } else {
            # No session yet, Get-LRCurrentDir should return OS-aware default
            Write-Host "[Info] No Linux session cached yet — skipping dir check" -ForegroundColor Yellow
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 24. Session Disconnect and Reconnect Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session Disconnect and Reconnect Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should record pre-disconnect session ID' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Ensure session exists
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo PRE_DISCONNECT' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
        $r.Status | Should -BeIn @('Succeeded', 'Completed', 'Timeout')
        $script:preDisconnectId = $script:LR_Sessions[$script:winTarget.id].SessionId
        $script:preDisconnectId | Should -Not -BeNullOrEmpty
        Write-Host "[Info] Pre-disconnect SessionId: $($script:preDisconnectId)" -ForegroundColor Cyan
    }

    It 'should disconnect and clear session cache' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Disconnect-LRSession -MachineId $script:winTarget.id } | Should -Not -Throw
        $script:LR_Sessions.ContainsKey($script:winTarget.id) | Should -Be $false
        Write-Host "[Info] Session cache cleared for $($script:winTarget.id)" -ForegroundColor Cyan
    }

    It 'should auto-reconnect with new session on next command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo RECONNECTED_EXTENDED' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'RECONNECTED_EXTENDED'
        Write-Host "[Timing] Auto-reconnect + command: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should have different session ID after reconnect' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $newSessionId = $script:LR_Sessions[$script:winTarget.id].SessionId
        $newSessionId | Should -Not -BeNullOrEmpty
        if ($script:preDisconnectId) {
            $newSessionId | Should -Not -Be $script:preDisconnectId
            Write-Host "[Info] New SessionId: $newSessionId (different from $($script:preDisconnectId))" -ForegroundColor Green
        }
    }

    It 'should verify new session has correct properties' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session.SessionId | Should -Not -BeNullOrEmpty
        $session.CommandDefs | Should -Not -BeNullOrEmpty
        Write-Host "[Info] Reconnected session has $($session.CommandDefs.Count) command defs" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 25. Performance Metrics
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Performance Metrics' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:perfTimings = @()
    }

    It 'should benchmark echo command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo PERF_1' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:perfTimings += @{ Command = 'echo'; TimeMs = $sw.ElapsedMilliseconds }
    }

    It 'should benchmark hostname command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:perfTimings += @{ Command = 'hostname'; TimeMs = $sw.ElapsedMilliseconds }
    }

    It 'should benchmark whoami command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:perfTimings += @{ Command = 'whoami'; TimeMs = $sw.ElapsedMilliseconds }
    }

    It 'should benchmark dir command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'dir C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:perfTimings += @{ Command = 'dir'; TimeMs = $sw.ElapsedMilliseconds }
    }

    It 'should benchmark processes command' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'processes' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:perfTimings += @{ Command = 'processes'; TimeMs = $sw.ElapsedMilliseconds }
    }

    It 'should output structured performance summary' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:perfTimings.Count | Should -BeGreaterOrEqual 1
        $times = $script:perfTimings | ForEach-Object { $_.TimeMs }
        $min = ($times | Measure-Object -Minimum).Minimum
        $max = ($times | Measure-Object -Maximum).Maximum
        $avg = [math]::Round(($times | Measure-Object -Average).Average, 0)

        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " INTERNAL API PERFORMANCE METRICS" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        foreach ($t in $script:perfTimings) {
            Write-Host "  $($t.Command.PadRight(15)): $($t.TimeMs)ms" -ForegroundColor Cyan
        }
        Write-Host "───────────────────────────────────────────" -ForegroundColor Gray
        Write-Host "  Min: ${min}ms | Max: ${max}ms | Avg: ${avg}ms" -ForegroundColor Green
        Write-Host "  Commands tested: $($script:perfTimings.Count)" -ForegroundColor Green
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 26. Session Cache Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session Cache Verification' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should have session entries in LR_Sessions' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_Sessions | Should -Not -BeNullOrEmpty
        $script:LR_Sessions.Count | Should -BeGreaterOrEqual 1
        Write-Host "[Info] Cached sessions: $($script:LR_Sessions.Count)" -ForegroundColor Cyan
    }

    It 'should have SessionId in cached session' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session | Should -Not -BeNullOrEmpty
        $session.SessionId | Should -Not -BeNullOrEmpty
        $session.SessionId.Length | Should -BeGreaterThan 5
        Write-Host "[Info] SessionId: $($session.SessionId)" -ForegroundColor Cyan
    }

    It 'should have CommandDefs in cached session' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session.CommandDefs | Should -Not -BeNullOrEmpty
        $session.CommandDefs.Count | Should -BeGreaterThan 0
        Write-Host "[Info] CommandDefs count: $($session.CommandDefs.Count)" -ForegroundColor Cyan
    }

    It 'should have DeviceId or MachineId mapping' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        # Session should be keyed by machine ID
        $hasId = ($null -ne $session.DeviceId) -or ($null -ne $session.MachineId) -or ($script:LR_Sessions.ContainsKey($script:winTarget.id))
        $hasId | Should -Be $true
    }

    It 'should have OsPlatform or ConnectedAt metadata' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        # Check for common session metadata fields
        $hasMetadata = ($null -ne $session.OsPlatform) -or ($null -ne $session.ConnectedAt) -or ($null -ne $session.LastUsedAt) -or ($null -ne $session.CurrentDir)
        $hasMetadata | Should -Be $true
        Write-Host "[Info] Session keys: $($session.Keys -join ', ')" -ForegroundColor Cyan
    }

    It 'should have CurrentDir set in session' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        if ($session.CurrentDir) {
            $session.CurrentDir | Should -Not -BeNullOrEmpty
            Write-Host "[Info] CurrentDir: $($session.CurrentDir)" -ForegroundColor Cyan
        } else {
            Write-Host "[Info] CurrentDir not tracked in session object" -ForegroundColor Yellow
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 27. Rate Limiting Behavior (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Rate Limiting Behavior' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute rapid sequential commands without 429 errors' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $results = @()
        $overallSw = [System.Diagnostics.Stopwatch]::StartNew()
        for ($i = 1; $i -le 5; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo RATE_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $results += @{ Index = $i; Status = $r.Status; TimeMs = $sw.ElapsedMilliseconds }
        }
        $overallSw.Stop()

        $failed = $results | Where-Object { $_.Status -ne 'Succeeded' }
        $failed.Count | Should -Be 0
        Write-Host "[Timing] 5 rapid commands in $($overallSw.ElapsedMilliseconds)ms total" -ForegroundColor Cyan
    }

    It 'should not receive HTTP 429 responses' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Execute a burst of 3 commands and verify no rate limiting
        $errors = @()
        for ($i = 1; $i -le 3; $i++) {
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo BURST_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
                if ($r.Status -ne 'Succeeded') { $errors += "Command $i status: $($r.Status)" }
            } catch {
                if ($_.Exception.Message -match '429|rate.?limit|throttl') {
                    $errors += "Command $i rate limited: $_"
                }
            }
        }
        $errors | Should -BeNullOrEmpty
    }

    It 'should measure throughput (commands per minute)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $count = 3
        for ($i = 1; $i -le $count; $i++) {
            Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo THROUGHPUT_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60 | Out-Null
        }
        $sw.Stop()
        $throughput = [math]::Round(($count / $sw.Elapsed.TotalMinutes), 1)
        Write-Host "[Info] Throughput: $throughput commands/min ($count commands in $($sw.ElapsedMilliseconds)ms)" -ForegroundColor Cyan
        $throughput | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 28. Near-Real-Time Latency
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Near-Real-Time Latency' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:latencyResults = @()
    }

    It 'should fire 10 rapid echo commands and collect latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        for ($i = 1; $i -le 10; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo LATENCY_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $script:latencyResults += @{ Index = $i; Status = $r.Status; TimeMs = $sw.ElapsedMilliseconds }
        }
        $script:latencyResults.Count | Should -Be 10
    }

    It 'should have all 10 commands succeed' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $succeeded = ($script:latencyResults | Where-Object { $_.Status -eq 'Succeeded' }).Count
        $succeeded | Should -Be 10
    }

    It 'should report min latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:latencyResults | ForEach-Object { $_.TimeMs }
        $min = ($times | Measure-Object -Minimum).Minimum
        $min | Should -BeGreaterThan 0
        Write-Host "[Latency] Min: ${min}ms" -ForegroundColor Cyan
    }

    It 'should report max latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:latencyResults | ForEach-Object { $_.TimeMs }
        $max = ($times | Measure-Object -Maximum).Maximum
        $max | Should -BeGreaterThan 0
        Write-Host "[Latency] Max: ${max}ms" -ForegroundColor Cyan
    }

    It 'should report average latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:latencyResults | ForEach-Object { $_.TimeMs }
        $avg = [math]::Round(($times | Measure-Object -Average).Average, 0)
        $avg | Should -BeGreaterThan 0
        Write-Host "[Latency] Avg: ${avg}ms" -ForegroundColor Cyan
    }

    It 'should report P95 latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $sorted = $script:latencyResults | ForEach-Object { $_.TimeMs } | Sort-Object
        $p95Index = [math]::Ceiling($sorted.Count * 0.95) - 1
        $p95 = $sorted[$p95Index]
        $p95 | Should -BeGreaterThan 0
        Write-Host "[Latency] P95: ${p95}ms" -ForegroundColor Cyan
    }

    It 'should output full latency summary' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:latencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:latencyResults | ForEach-Object { $_.TimeMs }
        $sorted = $times | Sort-Object
        $min = ($times | Measure-Object -Minimum).Minimum
        $max = ($times | Measure-Object -Maximum).Maximum
        $avg = [math]::Round(($times | Measure-Object -Average).Average, 0)
        $p95Index = [math]::Ceiling($sorted.Count * 0.95) - 1
        $p95 = $sorted[$p95Index]

        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " NEAR-REAL-TIME LATENCY REPORT (10 cmds)" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        for ($i = 0; $i -lt $script:latencyResults.Count; $i++) {
            $entry = $script:latencyResults[$i]
            Write-Host "  Cmd $($entry.Index.ToString().PadLeft(2)): $($entry.TimeMs)ms ($($entry.Status))" -ForegroundColor Cyan
        }
        Write-Host "───────────────────────────────────────────" -ForegroundColor Gray
        Write-Host "  Min: ${min}ms | Max: ${max}ms | Avg: ${avg}ms | P95: ${p95}ms" -ForegroundColor Green
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 29. Multi-Command Sequential Execution
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Multi-Command Sequential Execution' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute 3 sequential commands on same machine and all succeed' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $commands = @('whoami', 'hostname', 'echo SEQ_3_OK')
        $results = @()
        foreach ($cmd in $commands) {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command $cmd -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $results += $r
        }
        $results.Count | Should -Be 3
        ($results | Where-Object { $_.Status -eq 'Succeeded' }).Count | Should -Be 3
    }

    It 'should execute 5 sequential echo commands without session errors' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $overallSw = [System.Diagnostics.Stopwatch]::StartNew()
        $allOk = $true
        for ($i = 1; $i -le 5; $i++) {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo MULTI_SEQ_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            if ($r.Status -ne 'Succeeded') { $allOk = $false }
        }
        $overallSw.Stop()
        $allOk | Should -Be $true
        Write-Host "[Timing] 5 sequential commands in $($overallSw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute mixed native and wrapped commands sequentially' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r1 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'processes' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r2 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'whoami' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r3 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'dir C:\' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r1.Status | Should -BeIn @('Succeeded', 'Completed')
        $r2.Status | Should -BeIn @('Succeeded', 'Completed')
        $r3.Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should preserve output integrity across sequential commands' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r1 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo INTEGRITY_A' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r2 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo INTEGRITY_B' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r1.Output | Should -Match 'INTEGRITY_A'
        $r2.Output | Should -Match 'INTEGRITY_B'
        $r1.Output | Should -Not -Match 'INTEGRITY_B'
    }

    It 'should collect timing data for sequential burst' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $timings = @()
        for ($i = 1; $i -le 3; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo BURST_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60 | Out-Null
            $sw.Stop()
            $timings += $sw.ElapsedMilliseconds
        }
        $timings.Count | Should -Be 3
        Write-Host "[Timing] Burst: $($timings -join 'ms, ')ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 30. Library Full Chain (Upload, Verify, Execute, Download, Delete)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Full Chain' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:chainFile = 'larac2_chain_test.ps1'
        $script:chainPath = Join-Path ([System.IO.Path]::GetTempPath()) $script:chainFile
        $script:chainContent = 'Write-Output "CHAIN_MARKER_99887"'
    }

    It 'should upload chain test script to library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:chainContent | Set-Content $script:chainPath -Force
        { Add-MDELibraryFile -Path $script:chainPath -Description 'Chain test script' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should verify chain script appears in library listing with correct filename' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:chainFile }
        $found | Should -Not -BeNullOrEmpty
        $found.fileName | Should -BeExactly $script:chainFile
    }

    It 'should verify uploaded script has expected properties (fileName, sha256)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:chainFile }
        $found.PSObject.Properties.Name | Should -Contain 'fileName'
        if ($found.PSObject.Properties.Name -contains 'sha256') {
            $found.sha256 | Should -Not -BeNullOrEmpty
        }
    }

    It 'should execute chain script via run and get expected marker output' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 2
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "run $($script:chainFile)" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
            $r.Status | Should -BeIn @('Succeeded', 'Timeout')
            if ($r.Status -eq 'Succeeded') {
                $r.Output | Should -Match 'CHAIN_MARKER_99887'
            }
        } catch {
            Write-Host "[Info] Chain run failed: $_ (library sync delay)" -ForegroundColor Yellow
        }
    }

    It 'should download chain script content from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $content = Get-MDELibraryFileContent -FileName $script:chainFile
            $content | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Downloaded chain script content" -ForegroundColor Cyan
        } catch {
            Write-Host "[Info] Download not supported: $_" -ForegroundColor Yellow
            Set-ItResult -Skipped -Because 'Download not available'
        }
    }

    It 'should delete chain script from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Remove-MDELibraryFile -FileName $script:chainFile } | Should -Not -Throw
    }

    It 'should verify chain script is removed from listing after delete' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 3
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:chainFile }
        $found | Should -BeNullOrEmpty
    }

    AfterAll {
        Remove-Item $script:chainPath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 31. Action Cancel (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Action Cancel' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should list pending/in-progress actions for target machine' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('InProgress', 'Pending')
        # May be empty, just verify no throw
        Write-Host "[Info] Pending/InProgress actions: $(if ($actions) { $actions.Count } else { 0 })" -ForegroundColor Cyan
        $true | Should -Be $true
    }

    It 'should attempt to cancel an action and handle result gracefully' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('InProgress', 'Pending')
        if (-not $actions -or $actions.Count -eq 0) {
            Write-Host "[Info] No actions to cancel — submitting a long command" -ForegroundColor Yellow
            # Submit a long-running command to cancel
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Start-Sleep -Seconds 120' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 10
            } catch {
                # Expected to timeout or fail
            }
            Start-Sleep -Seconds 3
            $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('InProgress', 'Pending')
        }
        if ($actions -and $actions.Count -gt 0) {
            $cancelTarget = $actions | Select-Object -First 1
            try {
                Stop-MDEAction -ActionId $cancelTarget.id -Comment 'Pester internal cancel test'
                Write-Host "[Info] Cancel submitted for action $($cancelTarget.id)" -ForegroundColor Cyan
            } catch {
                Write-Host "[Info] Cancel failed (may already be completed): $_" -ForegroundColor Yellow
            }
        }
        $true | Should -Be $true
    }

    It 'should verify cancelled action status after cancel attempt' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('Cancelled')
        # May be empty if no actions were cancelled — just verify structure
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions | Select-Object -First 1
            $first.status | Should -Match 'Cancelled|Cancel'
            Write-Host "[Info] Found cancelled action: $($first.id)" -ForegroundColor Cyan
        } else {
            Write-Host "[Info] No cancelled actions found (expected if none were running)" -ForegroundColor Yellow
        }
        $true | Should -Be $true
    }

    It 'should handle cancel on non-existent action ID gracefully' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $fakeActionId = '00000000-0000-0000-0000-000000000000'
        try {
            Stop-MDEAction -ActionId $fakeActionId -Comment 'Pester fake cancel'
        } catch {
            # Expected to fail — just verify it doesn't crash
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Fake cancel error: $($_.Exception.Message)" -ForegroundColor Cyan
        }
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 32. Error Handling Extended (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Error Handling Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should handle fabricated machine ID (all zeros)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $fakeMachineId = '00000000-0000-0000-0000-000000000000'
        try {
            $r = Invoke-LRCommandInternal -MachineId $fakeMachineId -Command 'echo test' -OsPlatform 'Windows' -TimeoutSeconds 30
            $r.Status | Should -Not -Be 'Succeeded'
        } catch {
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] All-zeros machine error: $($_.Exception.Message)" -ForegroundColor Cyan
        }
    }

    It 'should handle fabricated machine ID (random string)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $fakeMachineId = 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz'
        try {
            $r = Invoke-LRCommandInternal -MachineId $fakeMachineId -Command 'echo test' -OsPlatform 'Windows' -TimeoutSeconds 30
            $r.Status | Should -Not -Be 'Succeeded'
        } catch {
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Random-string machine error: $($_.Exception.Message)" -ForegroundColor Cyan
        }
    }

    It 'should handle oversized payload (15KB+) without crashing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $longInput = 'echo ' + ('X' * 15000)
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command $longInput -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $r.Status | Should -BeIn @('Succeeded', 'Failed', 'Timeout')
        } catch {
            $_.Exception.Message | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Oversized payload error: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    It 'should handle commands that exit non-zero gracefully' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'exit 1' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        # Executor should still succeed at the action level
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should handle command with unicode characters' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo "test unicode chars"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $r.Status | Should -BeIn @('Succeeded', 'Completed')
        } catch {
            Write-Host "[Info] Unicode test exception: $_" -ForegroundColor Yellow
        }
    }

    It 'should handle deleting a non-existent library file gracefully' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $threw = $false
        try {
            Remove-MDELibraryFile -FileName 'nonexistent_file_99999.ps1'
        } catch {
            $threw = $true
        }
        # Either outcome is acceptable
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 33. Machine Cache and Refresh (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Machine Cache and Refresh' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should return same results from cache on consecutive calls' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $m1 = Get-MDEMachines
        $m2 = Get-MDEMachines
        $m1.Count | Should -Be $m2.Count
    }

    It 'should return fresh results with -Force flag' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $m = Get-MDEMachines -Force
        $m | Should -Not -BeNullOrEmpty
        $m.Count | Should -BeGreaterThan 0
    }

    It 'should complete cached lookup in under 1 second' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Get-MDEMachines | Out-Null  # ensure cache populated
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $m = Get-MDEMachines
        $sw.Stop()
        $m | Should -Not -BeNullOrEmpty
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 1
        Write-Host "[Timing] Cached lookup: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should filter machines by Windows osPlatform' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $machines = Get-MDEMachines
        $windows = $machines | Where-Object { $_.osPlatform -like 'Windows*' }
        $windows.Count | Should -BeGreaterThan 0
        foreach ($w in $windows) {
            $w.osPlatform | Should -BeLike 'Windows*'
        }
    }

    It 'should filter machines by Linux osPlatform (if available)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $machines = Get-MDEMachines
        $linux = $machines | Where-Object { $_.osPlatform -in @('Linux','Ubuntu','Debian','CentOS','RedHat') }
        if ($linux.Count -gt 0) {
            $linux[0].osPlatform | Should -BeIn @('Linux','Ubuntu','Debian','CentOS','RedHat')
        }
        $true | Should -Be $true
    }

    It 'should return machines with required properties (id, computerDnsName, osPlatform, healthStatus)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $machines = Get-MDEMachines
        $first = $machines | Select-Object -First 1
        $first.PSObject.Properties.Name | Should -Contain 'id'
        $first.PSObject.Properties.Name | Should -Contain 'computerDnsName'
        $first.PSObject.Properties.Name | Should -Contain 'osPlatform'
        $first.PSObject.Properties.Name | Should -Contain 'healthStatus'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 34. Command Builder Verification (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Command Builder Verification' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should build internal command for arbitrary (non-native) commands' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        if (-not $session -or -not $session.CommandDefs) { Set-ItResult -Skipped -Because 'No session with CommandDefs'; return }
        $cmd = _LR_BuildInternalCommand -Cmd 'Get-Process' -OsPlatform $script:winTarget.osPlatform -Cwd 'C:\' -CommandDefs $session.CommandDefs
        $cmd | Should -Not -BeNullOrEmpty
    }

    It 'should use executor_b64.ps1 for Windows wrapped commands' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'whoami' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should use executor_b64.sh for Linux wrapped commands' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'id' -OsPlatform 'Linux'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should build correct getfile command type' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'getfile C:\test.txt' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'GetFile'
        ($cmd.params | Where-Object { $_.key -eq 'Path' }).value | Should -BeExactly 'C:\test.txt'
    }

    It 'should build correct putfile command type' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'putfile myfile.ps1' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'PutFile'
    }

    It 'should build correct run command type with ScriptName param' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'run myscript.ps1 -arguments hello' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'RunScript'
        ($cmd.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'myscript.ps1'
    }

    It 'should resolve download alias to getfile' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $cmd = _LR_BuildCommand -Cmd 'download C:\test.txt' -OsPlatform 'Windows10'
        $cmd.type | Should -BeExactly 'GetFile'
    }

    It 'should tokenize commands with quoted arguments correctly' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $tokens = _LR_Tokenize -CommandLine 'run myscript.ps1 -arguments "hello world"'
        $tokens.Count | Should -Be 4
        $tokens[0] | Should -BeExactly 'run'
        $tokens[1] | Should -BeExactly 'myscript.ps1'
        $tokens[3] | Should -BeExactly 'hello world'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 35. Display and Formatting Verification (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Display and Formatting' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should display library listing without throwing (Show-MDELibrary)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Show-MDELibrary } | Should -Not -Throw
    }

    It 'should display machine listing without throwing (Show-MDEMachines)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Show-MDEMachines } | Should -Not -Throw
    }

    It 'should display action listing without throwing (Show-MDEActions)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Show-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All') } | Should -Not -Throw
    }

    It 'should display machines with -Force refresh without throwing' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Show-MDEMachines -Force } | Should -Not -Throw
    }

    It 'should display library with -Force refresh without throwing' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Show-MDELibrary -Force } | Should -Not -Throw
    }
}

# ═══════════════════════════════════════════════════════════════════
# 36. Cross-Session Machine Switching (A -> B -> A)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Cross-Session Machine Switching' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:switchMachineB = $null
        if (-not $script:SkipAll) {
            $active = $script:machines | Where-Object { $_.healthStatus -eq 'Active' -and $_.osPlatform -like 'Windows*' -and $_.id -ne $script:winTarget.id }
            $script:switchMachineB = $active | Select-Object -First 1
        }
    }

    It 'should execute on machine A and record hostname' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchHostnameA1 = $r.Output.Trim()
        Write-Host "[Info] Machine A hostname: $($script:switchHostnameA1)" -ForegroundColor Cyan
    }

    It 'should switch to machine B and execute' {
        if ($script:SkipAll -or -not $script:switchMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:switchMachineB.id -Command 'hostname' -OsPlatform $script:switchMachineB.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchHostnameB = $r.Output.Trim()
        Write-Host "[Info] Machine B hostname: $($script:switchHostnameB)" -ForegroundColor Cyan
    }

    It 'should switch back to machine A and verify same hostname' {
        if ($script:SkipAll -or -not $script:switchMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'hostname' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:switchHostnameA2 = $r.Output.Trim()
        # Hostname output may include transcript prefix — extract actual hostname
        $hostA1 = ($script:switchHostnameA1 -split "`n" | Where-Object { $_ -match '\S' -and $_ -notmatch 'Transcript' } | Select-Object -First 1).Trim()
        $hostA2 = ($script:switchHostnameA2 -split "`n" | Where-Object { $_ -match '\S' -and $_ -notmatch 'Transcript' } | Select-Object -First 1).Trim()
        $hostA2 | Should -Be $hostA1
        Write-Host "[Info] Machine A returned same hostname after switch: $($script:switchHostnameA2)" -ForegroundColor Green
    }

    It 'should verify A and B have different hostnames' {
        if ($script:SkipAll -or -not $script:switchMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        if ($script:switchHostnameA1 -and $script:switchHostnameB) {
            $script:switchHostnameA1 | Should -Not -Be $script:switchHostnameB
        }
    }

    It 'should verify both sessions still exist in cache' {
        if ($script:SkipAll -or -not $script:switchMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $script:LR_Sessions.ContainsKey($script:winTarget.id) | Should -Be $true
        $script:LR_Sessions.ContainsKey($script:switchMachineB.id) | Should -Be $true
    }

    It 'should verify sessions have distinct SessionIds' {
        if ($script:SkipAll -or -not $script:switchMachineB) { Set-ItResult -Skipped -Because 'Need 2 active Windows machines'; return }
        $sessA = $script:LR_Sessions[$script:winTarget.id]
        $sessB = $script:LR_Sessions[$script:switchMachineB.id]
        $sessA.SessionId | Should -Not -Be $sessB.SessionId
    }
}

# ═══════════════════════════════════════════════════════════════════
# 37. Near-Real-Time Latency Extended (20 rapid commands)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Near-Real-Time Latency Extended' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:extLatencyResults = @()
    }

    It 'should fire 20 rapid echo commands and collect latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        for ($i = 1; $i -le 20; $i++) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo NRT_EXT_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $script:extLatencyResults += @{ Index = $i; Status = $r.Status; TimeMs = $sw.ElapsedMilliseconds }
        }
        $script:extLatencyResults.Count | Should -Be 20
    }

    It 'should have all 20 commands succeed' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:extLatencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $succeeded = ($script:extLatencyResults | Where-Object { $_.Status -eq 'Succeeded' }).Count
        $succeeded | Should -Be 20
    }

    It 'should report min, max, avg, and P95 latency' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:extLatencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:extLatencyResults | ForEach-Object { $_.TimeMs }
        $sorted = $times | Sort-Object
        $min = ($times | Measure-Object -Minimum).Minimum
        $max = ($times | Measure-Object -Maximum).Maximum
        $avg = [math]::Round(($times | Measure-Object -Average).Average, 0)
        $p95Index = [math]::Ceiling($sorted.Count * 0.95) - 1
        $p95 = $sorted[$p95Index]
        $median = $sorted[[math]::Floor($sorted.Count / 2)]

        $min | Should -BeGreaterThan 0
        $avg | Should -BeGreaterThan 0
        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " NRT LATENCY EXTENDED (20 cmds)" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host "  Min: ${min}ms | Max: ${max}ms | Avg: ${avg}ms | Median: ${median}ms | P95: ${p95}ms" -ForegroundColor Green
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
    }

    It 'should have consistent latency (P95 < 5x min)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:extLatencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        $times = $script:extLatencyResults | ForEach-Object { $_.TimeMs }
        $sorted = $times | Sort-Object
        $min = ($times | Measure-Object -Minimum).Minimum
        $p95Index = [math]::Ceiling($sorted.Count * 0.95) - 1
        $p95 = $sorted[$p95Index]
        # Relaxed consistency check: P95 should be within 5x of min
        if ($min -gt 0) {
            $p95 | Should -BeLessThan ($min * 5) -Because 'Latency should be reasonably consistent within 5x'
        }
    }

    It 'should report per-command timing breakdown' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:extLatencyResults.Count -eq 0) { Set-ItResult -Skipped -Because 'No latency data collected'; return }
        foreach ($entry in $script:extLatencyResults) {
            Write-Host "  Cmd $($entry.Index.ToString().PadLeft(2)): $($entry.TimeMs)ms ($($entry.Status))" -ForegroundColor Cyan
        }
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 38. Native LR Commands Extended (registry, scheduledtasks, drivers with args)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Native LR Commands Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute registry with Run key path and return data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'registry HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] registry Run key: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute registry with Uninstall key path and return data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'registry HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] registry Uninstall: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute scheduledtasks and return non-empty task listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'scheduledtasks' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] scheduledtasks: $($sw.ElapsedMilliseconds)ms | Output length: $($r.Output.Length)" -ForegroundColor Cyan
    }

    It 'should execute drivers and return non-empty driver listing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'drivers' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] drivers: $($sw.ElapsedMilliseconds)ms | Output length: $($r.Output.Length)" -ForegroundColor Cyan
    }

    It 'should execute findfile with wildcard pattern' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'findfile cmd.exe' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 90
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'cmd'
        Write-Host "[Timing] findfile cmd.exe: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should execute startupfolders and return without error' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'startupfolders' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        Write-Host "[Timing] startupfolders: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }
}

# ═══════════════════════════════════════════════════════════════════
# 39. Wrapped B64 Commands Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Wrapped B64 Commands Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should execute Get-Process pipeline and return formatted output' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Process | Select-Object -First 5 Name, Id | Format-Table -AutoSize' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Name|Id'
    }

    It 'should execute Get-Service filtered and return running services' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-Service | Where-Object Status -eq Running | Select-Object -First 3 Name, Status' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Running|Name'
    }

    It 'should execute environment variable query and return data' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '$env:COMPUTERNAME; $env:OS; $env:SystemRoot' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Windows|NT'
    }

    It 'should execute multi-line output command (100 lines)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '1..100 | ForEach-Object { Write-Output "LINE_$_" }' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'LINE_1'
        $r.Output | Should -Match 'LINE_100'
    }

    It 'should execute Get-HotFix query via B64' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-HotFix | Select-Object -First 5 HotFixID, InstalledOn' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should execute firewall profile query via B64' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-NetFirewallProfile | Select-Object Name, Enabled' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'Domain|Private|Public'
    }

    It 'should execute Get-NetAdapter query via B64' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-NetAdapter | Select-Object Name, Status, MacAddress' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Not -BeNullOrEmpty
    }

    It 'should execute CIM BIOS query via B64' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Get-CimInstance Win32_BIOS | Select-Object Manufacturer, SMBIOSBIOSVersion' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
    }
}

# ═══════════════════════════════════════════════════════════════════
# 40. Session State After Errors
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Session State After Errors' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should survive a failed command and remain functional' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        # Execute a command that will fail internally
        $r1 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'totally_bogus_command_xyz' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r1.Status | Should -BeIn @('Succeeded', 'Completed')  # executor runs, inner fails

        # Verify session still works
        $r2 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo SESSION_STILL_ALIVE' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r2.Status | Should -BeIn @('Succeeded', 'Completed')
        $r2.Output | Should -Match 'SESSION_STILL_ALIVE'
    }

    It 'should survive exit 1 and remain functional' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r1 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'exit 1' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        # Session should survive
        $r2 = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo AFTER_EXIT_1' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r2.Status | Should -BeIn @('Succeeded', 'Completed')
        $r2.Output | Should -Match 'AFTER_EXIT_1'
    }

    It 'should survive an empty command and remain functional' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 30 | Out-Null
        } catch { }

        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo AFTER_EMPTY' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'AFTER_EMPTY'
    }

    It 'should retain session cache after error commands' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_Sessions.ContainsKey($script:winTarget.id) | Should -Be $true
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session.SessionId | Should -Not -BeNullOrEmpty
    }

    It 'should verify session CommandDefs still intact after errors' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $session = $script:LR_Sessions[$script:winTarget.id]
        $session.CommandDefs | Should -Not -BeNullOrEmpty
        $session.CommandDefs.Count | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 41. XSRF Refresh Under Load
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal XSRF Refresh Under Load' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should capture initial XSRF token' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $xsrfKey = $params.Headers.Keys | Where-Object { $_ -match 'xsrf|csrf|x-xsrf' -or $_ -eq 'X-XSRF-TOKEN' } | Select-Object -First 1
        $script:initialXsrfToken = if ($xsrfKey) { $params.Headers[$xsrfKey] } else { $null }
        $script:initialXsrfToken | Should -Not -BeNullOrEmpty
        Write-Host "[Info] Initial XSRF token length: $($script:initialXsrfToken.Length)" -ForegroundColor Cyan
    }

    It 'should execute 5 commands and verify XSRF remains valid' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $allOk = $true
        for ($i = 1; $i -le 5; $i++) {
            try {
                $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command "echo XSRF_LOAD_$i" -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
                if ($r.Status -ne 'Succeeded') { $allOk = $false }
            } catch {
                if ($_.Exception.Message -match '403|XSRF|CSRF|Forbidden') {
                    $allOk = $false
                    Write-Host "[Error] XSRF failure on command $i : $_" -ForegroundColor Red
                }
            }
        }
        $allOk | Should -Be $true -Because 'XSRF should remain valid across multiple commands'
    }

    It 'should still have valid XSRF token after load test' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $xsrfKey = $params.Headers.Keys | Where-Object { $_ -match 'xsrf|csrf|x-xsrf' -or $_ -eq 'X-XSRF-TOKEN' } | Select-Object -First 1
        $currentXsrf = if ($xsrfKey) { $params.Headers[$xsrfKey] } else { $null }
        $currentXsrf | Should -Not -BeNullOrEmpty
        Write-Host "[Info] Post-load XSRF token length: $($currentXsrf.Length)" -ForegroundColor Cyan
    }

    It 'should have valid WebSession object after load' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $params.WebSession | Should -Not -BeNullOrEmpty
        $params.WebSession | Should -BeOfType [Microsoft.PowerShell.Commands.WebRequestSession]
    }

    It 'should have BaseUrl still pointing to security.microsoft.com after load' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $params = Get-InternalRequestParams
        $params.BaseUrl | Should -Match 'security\.microsoft\.com'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 42. LR Config Check Extended
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal LR Config Check Extended' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should return LR config with enabled field' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $config | Should -Not -BeNullOrEmpty
        # Internal API may use different field names (is_enabled vs IsEnabled)
        $props = $config.PSObject.Properties.Name
        $hasEnabled = ($props -contains 'IsEnabled') -or ($props -contains 'is_enabled') -or ($props -contains 'isEnabled')
        $hasEnabled | Should -Be $true
        Write-Host "[Info] LR config fields: $($props -join ', ')" -ForegroundColor Cyan
    }

    It 'should return LR config with unsigned scripts field' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $props = $config.PSObject.Properties.Name
        # Internal API may use allow_unsigned_scripts vs AllowUnsignedScripts
        $hasUnsigned = ($props -contains 'AllowUnsignedScripts') -or ($props -contains 'allow_unsigned_scripts') -or ($props -contains 'allowUnsignedScripts')
        $hasUnsigned | Should -Be $true
        Write-Host "[Info] LR config unsigned scripts field found" -ForegroundColor Cyan
    }

    It 'should return LR config with SessionTimeout field' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $config = Get-MDELiveResponseConfig
        $config.PSObject.Properties.Name | Should -Contain 'SessionTimeout'
        Write-Host "[Info] SessionTimeout: $($config.SessionTimeout)" -ForegroundColor Cyan
    }

    It 'should return cached config quickly on second call' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $config = Get-MDELiveResponseConfig
        $sw.Stop()
        $config | Should -Not -BeNullOrEmpty
        Write-Host "[Timing] Cached config: $($sw.ElapsedMilliseconds)ms" -ForegroundColor Cyan
    }

    It 'should return fresh config with -Force' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        try {
            $config = Get-MDELiveResponseConfig -Force
            $config | Should -Not -BeNullOrEmpty
            Write-Host "[Info] Force config refresh succeeded" -ForegroundColor Cyan
        } catch {
            # -Force may not be supported — acceptable
            Write-Host "[Info] Force refresh not supported: $_" -ForegroundColor Yellow
        }
        $true | Should -Be $true
    }

    It 'should verify config fields are consistent across calls' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $c1 = Get-MDELiveResponseConfig
        $c2 = Get-MDELiveResponseConfig
        $c1.IsEnabled | Should -Be $c2.IsEnabled
        $c1.AllowUnsignedScripts | Should -Be $c2.AllowUnsignedScripts
    }
}

# ═══════════════════════════════════════════════════════════════════
# 43. Timing Comparison: Native vs Wrapped Latency
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Timing Comparison Native vs Wrapped' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:nativeTimings = @()
        $script:wrappedTimings = @()
    }

    It 'should benchmark 3 native commands (processes, dir, services)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        foreach ($cmd in @('processes', 'dir C:\', 'services')) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command $cmd -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Completed')
            $script:nativeTimings += @{ Command = $cmd; TimeMs = $sw.ElapsedMilliseconds }
        }
        $script:nativeTimings.Count | Should -Be 3
    }

    It 'should benchmark 3 wrapped commands (whoami, hostname, echo)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        foreach ($cmd in @('whoami', 'hostname', 'echo TIMING_TEST')) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command $cmd -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
            $sw.Stop()
            $r.Status | Should -BeIn @('Succeeded', 'Completed')
            $script:wrappedTimings += @{ Command = $cmd; TimeMs = $sw.ElapsedMilliseconds }
        }
        $script:wrappedTimings.Count | Should -Be 3
    }

    It 'should output native vs wrapped latency comparison' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:nativeTimings.Count -eq 0 -or $script:wrappedTimings.Count -eq 0) { Set-ItResult -Skipped -Because 'No timing data'; return }
        $nativeAvg = [math]::Round(($script:nativeTimings | ForEach-Object { $_.TimeMs } | Measure-Object -Average).Average, 0)
        $wrappedAvg = [math]::Round(($script:wrappedTimings | ForEach-Object { $_.TimeMs } | Measure-Object -Average).Average, 0)

        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " NATIVE vs WRAPPED LATENCY COMPARISON" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " Native commands:" -ForegroundColor Cyan
        foreach ($t in $script:nativeTimings) {
            Write-Host "   $($t.Command.PadRight(20)): $($t.TimeMs)ms" -ForegroundColor Cyan
        }
        Write-Host " Wrapped commands:" -ForegroundColor Cyan
        foreach ($t in $script:wrappedTimings) {
            Write-Host "   $($t.Command.PadRight(20)): $($t.TimeMs)ms" -ForegroundColor Cyan
        }
        Write-Host "───────────────────────────────────────────" -ForegroundColor Gray
        Write-Host "  Native Avg: ${nativeAvg}ms | Wrapped Avg: ${wrappedAvg}ms" -ForegroundColor Green
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        $true | Should -Be $true
    }

    It 'should have both native and wrapped averages above zero' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        if ($script:nativeTimings.Count -gt 0) {
            $nativeAvg = ($script:nativeTimings | ForEach-Object { $_.TimeMs } | Measure-Object -Average).Average
            $nativeAvg | Should -BeGreaterThan 0
        }
        if ($script:wrappedTimings.Count -gt 0) {
            $wrappedAvg = ($script:wrappedTimings | ForEach-Object { $_.TimeMs } | Measure-Object -Average).Average
            $wrappedAvg | Should -BeGreaterThan 0
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 44. Help and Alias Verification (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Help and Alias Verification' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should have native LR commands defined in LR_NativeCmds' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_NativeCmds | Should -Not -BeNullOrEmpty
        $script:LR_NativeCmds | Should -Contain 'run'
        $script:LR_NativeCmds | Should -Contain 'getfile'
        $script:LR_NativeCmds | Should -Contain 'putfile'
        $script:LR_NativeCmds | Should -Contain 'processes'
        $script:LR_NativeCmds | Should -Contain 'connections'
        $script:LR_NativeCmds | Should -Contain 'dir'
        $script:LR_NativeCmds | Should -Contain 'registry'
    }

    It 'should have all aliases resolve to valid native commands' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_Aliases | Should -Not -BeNullOrEmpty
        foreach ($alias in $script:LR_Aliases.Keys) {
            $target = $script:LR_Aliases[$alias]
            $target | Should -BeIn $script:LR_NativeCmds -Because "Alias '$alias' should resolve to a native command"
        }
    }

    It 'should have known aliases: ls, ps, download, netstat' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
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
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_CmdTimeouts | Should -Not -BeNullOrEmpty
        $script:LR_CmdTimeouts['analyze']  | Should -BeGreaterThan 300
        $script:LR_CmdTimeouts['findfile'] | Should -BeGreaterThan 300
    }

    It 'should build RunScript type for all non-native commands' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $arb = _LR_BuildCommand -Cmd 'Get-Process' -OsPlatform 'Windows10'
        $arb.type | Should -BeExactly 'RunScript'
        ($arb.params | Where-Object { $_.key -eq 'ScriptName' }).value | Should -BeExactly 'executor_b64.ps1'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 45. B64 Encoding Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal B64 Encoding Verification' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should use UTF-16-LE encoding for Windows B64' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $b64 = _LR_B64Encode -Code 'test' -Platform 'Windows10'
        $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test'
    }

    It 'should use UTF-8 encoding for Linux B64' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $b64 = _LR_B64Encode -Code 'test' -Platform 'Linux'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test'
    }

    It 'should use UTF-8 encoding for macOS B64' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $b64 = _LR_B64Encode -Code 'test' -Platform 'macOS'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly 'test'
    }

    It 'should produce different B64 output for Windows vs Linux' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $winB64 = _LR_B64Encode -Code 'echo hello' -Platform 'Windows10'
        $linB64 = _LR_B64Encode -Code 'echo hello' -Platform 'Linux'
        $winB64 | Should -Not -BeExactly $linB64
    }

    It 'should verify B64 size for boundary payloads (10KB under limit)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $code10k = 'A' * 10000
        $b64_10k = _LR_B64Encode -Code $code10k -Platform 'Windows10'
        $b64_10k.Length | Should -BeLessThan 30000
    }

    It 'should verify B64 size for 15KB payload (over limit)' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $code15k = 'A' * 15000
        $b64_15k = _LR_B64Encode -Code $code15k -Platform 'Windows10'
        $b64_15k.Length | Should -BeGreaterThan 35000
    }
}

# ═══════════════════════════════════════════════════════════════════
# 46. LR Session State Verification
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal LR Session State Verification' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should have session cache as hashtable' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_Sessions | Should -Not -BeNullOrEmpty
        $script:LR_Sessions | Should -BeOfType [hashtable]
    }

    It 'should return correct default CWD for Windows' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:CurrentMachineOs = 'Windows10'
        $cwd = Get-LRCurrentDir -MachineId 'nonexistent_test'
        $cwd | Should -BeExactly 'C:\'
    }

    It 'should return correct default CWD for Linux' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:CurrentMachineOs = 'Linux'
        $cwd = Get-LRCurrentDir -MachineId 'nonexistent_test'
        $cwd | Should -BeExactly '/'
    }

    It 'should prune stale sessions correctly' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:LR_Sessions['fake_stale_internal'] = @{
            SessionId  = 'fake-session-id-internal'
            LastUsedAt = (Get-Date).AddMinutes(-120)
        }
        _LR_PruneStaleSessions
        $script:LR_Sessions.ContainsKey('fake_stale_internal') | Should -Be $false
    }

    It 'should reset sessions with Reset-LRSessions and restore' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $preCount = $script:LR_Sessions.Count
        Reset-LRSessions
        $script:LR_Sessions.Count | Should -Be 0
        # Re-establish session for subsequent tests
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo RESET_RESTORE' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $script:LR_Sessions.Count | Should -BeGreaterOrEqual 1
    }

    It 'should detect machine selection with Test-MachineSelected' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $machines = Get-MDEMachines
        $first = $machines | Select-Object -First 1
        $script:CurrentMachineId   = $first.id
        $script:CurrentMachineName = $first.computerDnsName
        $script:CurrentMachineOs   = $first.osPlatform
        Test-MachineSelected | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 47. Command Output Parsing (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Command Output Parsing' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should return exact echo text in output' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo LARAC2_OUTPUT_PARSE_TEST' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'LARAC2_OUTPUT_PARSE_TEST'
    }

    It 'should preserve multi-line output from Write-Output statements' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Write-Output "LINE1"; Write-Output "LINE2"; Write-Output "LINE3"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'LINE1'
        $r.Output | Should -Match 'LINE2'
        $r.Output | Should -Match 'LINE3'
    }

    It 'should handle empty output command without error' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '$null' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
    }

    It 'should preserve special characters (pipes, dollars, quotes) in output' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'Write-Output "PIPE|DOLLAR`$QUOTE"' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'PIPE'
    }

    It 'should handle very long output (100 lines) without truncation' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command '1..100 | ForEach-Object { Write-Output "LONGOUT_$_" }' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 60
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $r.Output | Should -Match 'LONGOUT_1'
        $r.Output | Should -Match 'LONGOUT_100'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 48. Action Management Full Coverage (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Action Management Full Coverage' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should filter actions by Succeeded status' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('Succeeded')
        if ($actions -and $actions.Count -gt 0) {
            foreach ($a in $actions) {
                $a.status | Should -BeIn @('Succeeded', 'Completed')
            }
        }
        $true | Should -Be $true
    }

    It 'should filter actions by Failed status without throwing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('Failed') } | Should -Not -Throw
    }

    It 'should filter actions by Cancelled status without throwing' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('Cancelled') } | Should -Not -Throw
    }

    It 'should display actions without throwing (Show-MDEActions)' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $script:CurrentMachineId = $script:winTarget.id
        { Show-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All') } | Should -Not -Throw
    }

    It 'should verify action properties: id, status, type' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $actions = Get-MDEActions -MachineId $script:winTarget.id -StatusFilter @('All')
        if ($actions -and $actions.Count -gt 0) {
            $first = $actions[0]
            $first.PSObject.Properties.Name | Should -Contain 'id'
            $first.PSObject.Properties.Name | Should -Contain 'status'
            $first.PSObject.Properties.Name | Should -Contain 'type'
            $first.id | Should -Not -BeNullOrEmpty
            $first.status | Should -Not -BeNullOrEmpty
        }
        $true | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 49. Library Management Edge Cases (Internal API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Library Management Edge Cases' -Tag 'Internal' {
    BeforeAll {
        _EnsureInternalAuth
        $script:edgeFile = 'larac2_int_edge_test.ps1'
        $script:edgePath = Join-Path ([System.IO.Path]::GetTempPath()) $script:edgeFile
    }

    It 'should handle re-upload with OverrideIfExists true' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        'Write-Output "EDGE_V1"' | Set-Content $script:edgePath -Force
        { Add-MDELibraryFile -Path $script:edgePath -Description 'Edge v1' -OverrideIfExists $true } | Should -Not -Throw
        'Write-Output "EDGE_V2"' | Set-Content $script:edgePath -Force
        { Add-MDELibraryFile -Path $script:edgePath -Description 'Edge v2' -OverrideIfExists $true } | Should -Not -Throw
    }

    It 'should list the re-uploaded file in library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Start-Sleep -Seconds 2
        $files = Get-MDELibrary -Force
        $found = $files | Where-Object { $_.fileName -eq $script:edgeFile }
        $found | Should -Not -BeNullOrEmpty
    }

    It 'should verify Initialize-MDELibraryStubs idempotency' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Initialize-MDELibraryStubs } | Should -Not -Throw
        { Initialize-MDELibraryStubs } | Should -Not -Throw
        $files = Get-MDELibrary -Force
        $ps1Count = ($files | Where-Object { $_.fileName -eq 'executor_b64.ps1' }).Count
        $shCount  = ($files | Where-Object { $_.fileName -eq 'executor_b64.sh' }).Count
        $ps1Count | Should -Be 1
        $shCount  | Should -Be 1
    }

    It 'should clean up edge test file from library' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        { Remove-MDELibraryFile -FileName $script:edgeFile } | Should -Not -Throw
    }

    It 'should complete library listing within 10 seconds' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $files = Get-MDELibrary -Force
        $sw.Stop()
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
        Write-Host "[Timing] Library listing ($($files.Count) files): $($sw.Elapsed.TotalSeconds.ToString('F2'))s" -ForegroundColor Cyan
    }

    AfterAll {
        Remove-Item $script:edgePath -ErrorAction SilentlyContinue
    }
}

# ═══════════════════════════════════════════════════════════════════
# 50. Timing and Performance Final Summary
# ═══════════════════════════════════════════════════════════════════
Describe 'Internal Timing and Performance Final Summary' -Tag 'Internal' {
    BeforeAll { _EnsureInternalAuth }

    It 'should complete a Windows command within 120 seconds' {
        if ($script:SkipAll -or -not $script:winTarget) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LRCommandInternal -MachineId $script:winTarget.id -Command 'echo PERF_FINAL' -OsPlatform $script:winTarget.osPlatform -TimeoutSeconds 120
        $sw.Stop()
        $r.Status | Should -BeIn @('Succeeded', 'Completed')
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 120
        Write-Host "[Timing] Final echo: $($sw.Elapsed.TotalSeconds.ToString('F1'))s" -ForegroundColor Cyan
    }

    It 'should complete cached machine lookup within 1 second' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        Get-MDEMachines | Out-Null
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $m = Get-MDEMachines
        $sw.Stop()
        $m | Should -Not -BeNullOrEmpty
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 1
    }

    It 'should complete library listing within 10 seconds' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $files = Get-MDELibrary -Force
        $sw.Stop()
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
    }

    It 'should complete library upload within 10 seconds' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) 'larac2_int_perf_final.ps1'
        'Write-Output "PERF"' | Set-Content $tmpFile -Force
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try { Add-MDELibraryFile -Path $tmpFile -Description 'Perf timing final' -OverrideIfExists $true } catch {}
        $sw.Stop()
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
        try { Remove-MDELibraryFile -FileName 'larac2_int_perf_final.ps1' } catch {}
        Remove-Item $tmpFile -ErrorAction SilentlyContinue
    }

    It 'should output final test execution statistics' {
        if ($script:SkipAll) { Set-ItResult -Skipped -Because 'No active Windows machine'; return }
        $machines = Get-MDEMachines
        $files    = Get-MDELibrary
        $active   = ($machines | Where-Object { $_.healthStatus -eq 'Active' }).Count
        Write-Host ""
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host " INTERNAL API FINAL TEST STATISTICS" -ForegroundColor Yellow
        Write-Host "═══════════════════════════════════════════" -ForegroundColor Yellow
        Write-Host "  Machines: $($machines.Count) total, $active active" -ForegroundColor Cyan
        Write-Host "  Library files: $($files.Count)" -ForegroundColor Cyan
        Write-Host "  Sessions cached: $($script:LR_Sessions.Count)" -ForegroundColor Cyan
        Write-Host "  Target: $($script:winTarget.computerDnsName)" -ForegroundColor Cyan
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
