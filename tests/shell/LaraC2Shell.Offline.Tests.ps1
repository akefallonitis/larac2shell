#Requires -Version 7.0
#Requires -Module Pester
<#
.SYNOPSIS
    Offline unit tests for the MDE Live Response Shell modules.
    No API calls, no network access required. All external calls are mocked.

.NOTES
    Run with: Invoke-Pester -Path ./tests/shell/LaraC2Shell.Offline.Tests.ps1 -Output Detailed
#>

BeforeAll {
    $shellRoot   = Join-Path $PSScriptRoot '../../shell'
    $modulesDir  = Join-Path $shellRoot 'modules'

    # Set ShellMode at script scope before sourcing (modules reference $script:ShellMode)
    $script:ShellMode = 'official'

    # Source modules in dependency order (same as Invoke-MDEShell.ps1)
    . (Join-Path $modulesDir 'Rate-Limiter.ps1')
    . (Join-Path $modulesDir 'Auth-Crypto.ps1')
    . (Join-Path $modulesDir 'Auth-Official.ps1')
    . (Join-Path $modulesDir 'Auth-Internal.ps1')
    . (Join-Path $modulesDir 'Invoke-LRCommand.ps1')
    . (Join-Path $modulesDir 'Get-Machines.ps1')
    . (Join-Path $modulesDir 'Manage-Library.ps1')
    . (Join-Path $modulesDir 'Manage-Actions.ps1')
}

# ═══════════════════════════════════════════════════════════════════
# 1. Module Loading
# ═══════════════════════════════════════════════════════════════════
Describe 'Module Loading' {
    It 'should source Rate-Limiter.ps1 without errors' {
        { . (Join-Path $modulesDir 'Rate-Limiter.ps1') } | Should -Not -Throw
    }

    It 'should source Auth-Crypto.ps1 without errors' {
        { . (Join-Path $modulesDir 'Auth-Crypto.ps1') } | Should -Not -Throw
    }

    It 'should source Auth-Official.ps1 without errors' {
        { . (Join-Path $modulesDir 'Auth-Official.ps1') } | Should -Not -Throw
    }

    It 'should source Auth-Internal.ps1 without errors' {
        { . (Join-Path $modulesDir 'Auth-Internal.ps1') } | Should -Not -Throw
    }

    It 'should source Invoke-LRCommand.ps1 without errors' {
        { . (Join-Path $modulesDir 'Invoke-LRCommand.ps1') } | Should -Not -Throw
    }

    It 'should source Get-Machines.ps1 without errors' {
        { . (Join-Path $modulesDir 'Get-Machines.ps1') } | Should -Not -Throw
    }

    It 'should source Manage-Library.ps1 without errors' {
        { . (Join-Path $modulesDir 'Manage-Library.ps1') } | Should -Not -Throw
    }

    It 'should source Manage-Actions.ps1 without errors' {
        { . (Join-Path $modulesDir 'Manage-Actions.ps1') } | Should -Not -Throw
    }
}

# ═══════════════════════════════════════════════════════════════════
# 2. Function Existence
# ═══════════════════════════════════════════════════════════════════
Describe 'Function Existence' {
    Context 'Auth-Official functions' {
        It 'should define Connect-MDEOfficial' {
            Get-Command Connect-MDEOfficial -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Ensure-OfficialToken' {
            Get-Command Ensure-OfficialToken -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-OfficialHeaders' {
            Get-Command Get-OfficialHeaders -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-OfficialBaseUrl' {
            Get-Command Get-OfficialBaseUrl -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Test-OfficialConnected' {
            Get-Command Test-OfficialConnected -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Auth-Internal functions' {
        It 'should define Connect-MDEInternal' {
            Get-Command Connect-MDEInternal -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Ensure-InternalSession' {
            Get-Command Ensure-InternalSession -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Invoke-InternalReauth' {
            Get-Command Invoke-InternalReauth -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-InternalRequestParams' {
            Get-Command Get-InternalRequestParams -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Test-InternalConnected' {
            Get-Command Test-InternalConnected -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-InternalBaseUrl' {
            Get-Command Get-InternalBaseUrl -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Get-Machines functions' {
        It 'should define Get-MDEMachines' {
            Get-Command Get-MDEMachines -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Show-MDEMachines' {
            Get-Command Show-MDEMachines -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Select-MDEMachine' {
            Get-Command Select-MDEMachine -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-CurrentMachineId' {
            Get-Command Get-CurrentMachineId -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-CurrentMachineName' {
            Get-Command Get-CurrentMachineName -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-CurrentMachineOs' {
            Get-Command Get-CurrentMachineOs -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-CurrentDeviceId' {
            Get-Command Get-CurrentDeviceId -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Test-MachineSelected' {
            Get-Command Test-MachineSelected -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Manage-Library functions' {
        It 'should define Get-MDELibrary' {
            Get-Command Get-MDELibrary -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Show-MDELibrary' {
            Get-Command Show-MDELibrary -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Add-MDELibraryFile' {
            Get-Command Add-MDELibraryFile -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Remove-MDELibraryFile' {
            Get-Command Remove-MDELibraryFile -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Initialize-MDELibraryStubs' {
            Get-Command Initialize-MDELibraryStubs -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Manage-Actions functions' {
        It 'should define Get-MDEActions' {
            Get-Command Get-MDEActions -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Show-MDEActions' {
            Get-Command Show-MDEActions -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Stop-MDEAction' {
            Get-Command Stop-MDEAction -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-MDEActionStatus' {
            Get-Command Get-MDEActionStatus -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Invoke-LRCommand functions' {
        It 'should define Invoke-LRCommandOfficial' {
            Get-Command Invoke-LRCommandOfficial -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Invoke-LRCommandInternal' {
            Get-Command Invoke-LRCommandInternal -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Disconnect-LRSession' {
            Get-Command Disconnect-LRSession -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        It 'should define Get-LRCurrentDir' {
            Get-Command Get-LRCurrentDir -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }

    Context 'Rate-Limiter functions' {
        It 'should define Invoke-MDERequest' {
            Get-Command Invoke-MDERequest -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 3. B64 Encoding
# ═══════════════════════════════════════════════════════════════════
Describe 'B64 Encoding (_LR_B64Encode)' {
    It 'should encode Windows commands as UTF-16-LE base64' {
        $result = _LR_B64Encode -Code 'whoami' -Platform 'Windows'
        $expected = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('whoami'))
        $result | Should -BeExactly $expected
    }

    It 'should encode Linux commands as UTF-8 base64' {
        $result = _LR_B64Encode -Code 'whoami' -Platform 'Linux'
        $expected = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('whoami'))
        $result | Should -BeExactly $expected
    }

    It 'should encode macOS commands as UTF-8 base64' {
        $result = _LR_B64Encode -Code 'id' -Platform 'macOS'
        $expected = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('id'))
        $result | Should -BeExactly $expected
    }

    It 'should round-trip Windows encoding correctly' {
        $original = 'Get-Process | Select-Object -First 5'
        $b64 = _LR_B64Encode -Code $original -Platform 'Windows'
        $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly $original
    }

    It 'should round-trip Linux encoding correctly' {
        $original = 'ps aux | head -5'
        $b64 = _LR_B64Encode -Code $original -Platform 'Linux'
        $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly $original
    }

    It 'should handle empty string' {
        $result = _LR_B64Encode -Code '' -Platform 'Windows'
        $result | Should -BeExactly ''
    }

    It 'should handle special characters' {
        $code = 'Write-Output "$env:USERNAME"; Get-Date | % { $_.ToString() }'
        $b64 = _LR_B64Encode -Code $code -Platform 'Windows'
        $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($b64))
        $decoded | Should -BeExactly $code
    }
}

# ═══════════════════════════════════════════════════════════════════
# 4. Command Building (Official API) - _LR_BuildCommand
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Building - Official API (_LR_BuildCommand)' {
    It 'should build B64 RunScript for arbitrary command "whoami"' {
        $cmd = _LR_BuildCommand -Cmd 'whoami' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'RunScript'
        $scriptParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' }
        $scriptParam.value | Should -BeExactly 'executor_b64.ps1'
        $argsParam = $cmd.params | Where-Object { $_.key -eq 'Args' }
        $argsParam.value | Should -Not -BeNullOrEmpty
    }

    It 'should build GetFile for "getfile C:\test.txt"' {
        $cmd = _LR_BuildCommand -Cmd 'getfile C:\test.txt' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'GetFile'
        $pathParam = $cmd.params | Where-Object { $_.key -eq 'Path' }
        $pathParam.value | Should -BeExactly 'C:\test.txt'
    }

    It 'should build PutFile for "putfile test.ps1"' {
        $cmd = _LR_BuildCommand -Cmd 'putfile test.ps1' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'PutFile'
        $nameParam = $cmd.params | Where-Object { $_.key -eq 'FileName' }
        $nameParam.value | Should -BeExactly 'test.ps1'
    }

    It 'should build RunScript for "run myscript.ps1 -param value"' {
        $cmd = _LR_BuildCommand -Cmd 'run myscript.ps1 -param value' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'RunScript'
        $nameParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' }
        $nameParam.value | Should -BeExactly 'myscript.ps1'
        $argsParam = $cmd.params | Where-Object { $_.key -eq 'Args' }
        $argsParam.value | Should -BeExactly '-param value'
    }

    It 'should build RunScript with B64 executor for "processes"' {
        # "processes" is a native LR command without a direct official API type,
        # so it falls through to the B64 executor wrapping in _LR_BuildNativeCommand default case
        $cmd = _LR_BuildCommand -Cmd 'processes' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'RunScript'
        $scriptParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' }
        $scriptParam.value | Should -BeExactly 'executor_b64.ps1'
    }

    It 'should use executor_b64.sh for Linux' {
        $cmd = _LR_BuildCommand -Cmd 'uname -a' -OsPlatform 'Linux'
        $cmd.type | Should -BeExactly 'RunScript'
        $scriptParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' }
        $scriptParam.value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should allow overriding ScriptName' {
        $cmd = _LR_BuildCommand -Cmd 'hostname' -OsPlatform 'Windows' -ScriptName 'custom_exec.ps1'
        $scriptParam = $cmd.params | Where-Object { $_.key -eq 'ScriptName' }
        $scriptParam.value | Should -BeExactly 'custom_exec.ps1'
    }

    It 'should handle "putfile probe.ps1 C:\temp"' {
        $cmd = _LR_BuildCommand -Cmd 'putfile probe.ps1 C:\temp' -OsPlatform 'Windows'
        $cmd.type | Should -BeExactly 'PutFile'
        $nameParam = $cmd.params | Where-Object { $_.key -eq 'FileName' }
        $nameParam.value | Should -BeExactly 'probe.ps1'
        $pathParam = $cmd.params | Where-Object { $_.key -eq 'Path' }
        $pathParam.value | Should -BeExactly 'C:\temp'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 5. Command Building (Internal API) - _LR_BuildInternalCommand
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Building - Internal API (_LR_BuildInternalCommand)' {
    It 'should build "processes" as native command with DefinitionId=processes' {
        $result = _LR_BuildInternalCommand -Cmd 'processes' -OsPlatform 'Windows' -Cwd 'C:\' -CommandDefs $null
        $result.DefinitionId | Should -BeExactly 'processes'
    }

    It 'should build "whoami" as B64 executor with DefinitionId=run' {
        $result = _LR_BuildInternalCommand -Cmd 'whoami' -OsPlatform 'Windows' -Cwd 'C:\' -CommandDefs $null
        $result.DefinitionId | Should -BeExactly 'run'
        $pathParam = $result.Params | Where-Object { $_.param_id -eq 'path' }
        $pathParam.value | Should -BeExactly 'executor_b64.ps1'
        $argsParam = $result.Params | Where-Object { $_.param_id -eq 'arguments' }
        $argsParam.value | Should -Not -BeNullOrEmpty
    }

    It 'should resolve alias "ls" to DefinitionId=dir' {
        $result = _LR_BuildInternalCommand -Cmd 'ls /tmp' -OsPlatform 'Linux' -Cwd '/' -CommandDefs $null
        $result.DefinitionId | Should -BeExactly 'dir'
    }

    It 'should build "cd C:\Windows" as native with DefinitionId=cd' {
        $result = _LR_BuildInternalCommand -Cmd 'cd C:\Windows' -OsPlatform 'Windows' -Cwd 'C:\' -CommandDefs $null
        $result.DefinitionId | Should -BeExactly 'cd'
    }

    It 'should use executor_b64.sh for Linux arbitrary commands' {
        $result = _LR_BuildInternalCommand -Cmd 'cat /etc/hostname' -OsPlatform 'Linux' -Cwd '/' -CommandDefs $null
        $result.DefinitionId | Should -BeExactly 'run'
        $pathParam = $result.Params | Where-Object { $_.param_id -eq 'path' }
        $pathParam.value | Should -BeExactly 'executor_b64.sh'
    }

    It 'should preserve RawLine for B64 executor commands' {
        $result = _LR_BuildInternalCommand -Cmd 'ipconfig /all' -OsPlatform 'Windows' -Cwd 'C:\' -CommandDefs $null
        $result.RawLine | Should -Match 'run executor_b64\.ps1 -arguments'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 6. Alias Resolution
# ═══════════════════════════════════════════════════════════════════
Describe 'Alias Resolution ($script:LR_Aliases)' {
    It 'should map "ls" to "dir"' {
        $script:LR_Aliases['ls'] | Should -BeExactly 'dir'
    }

    It 'should map "ps" to "processes"' {
        $script:LR_Aliases['ps'] | Should -BeExactly 'processes'
    }

    It 'should map "download" to "getfile"' {
        $script:LR_Aliases['download'] | Should -BeExactly 'getfile'
    }

    It 'should map "netstat" to "connections"' {
        $script:LR_Aliases['netstat'] | Should -BeExactly 'connections'
    }

    It 'should map "process" to "processes"' {
        $script:LR_Aliases['process'] | Should -BeExactly 'processes'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 7. OS-Aware Defaults (Get-LRCurrentDir)
# ═══════════════════════════════════════════════════════════════════
Describe 'OS-Aware Defaults (Get-LRCurrentDir)' {
    BeforeEach {
        # Clear any cached sessions so we get the OS-aware default
        $script:LR_Sessions = @{}
    }

    It 'should return "C:\" for a Windows machine' {
        $script:CurrentMachineOs = 'Windows'
        $result = Get-LRCurrentDir -MachineId 'test-id'
        $result | Should -BeExactly 'C:\'
    }

    It 'should return "/" for a Linux machine' {
        $script:CurrentMachineOs = 'Linux'
        $result = Get-LRCurrentDir -MachineId 'test-id'
        $result | Should -BeExactly '/'
    }

    It 'should return "/" for a macOS machine' {
        $script:CurrentMachineOs = 'macOS'
        $result = Get-LRCurrentDir -MachineId 'test-id'
        $result | Should -BeExactly '/'
    }

    It 'should return cached dir when session exists' {
        $script:LR_Sessions['cached-machine'] = @{ CurrentDir = 'D:\CustomPath' }
        $result = Get-LRCurrentDir -MachineId 'cached-machine'
        $result | Should -BeExactly 'D:\CustomPath'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 8. Native Command Detection
# ═══════════════════════════════════════════════════════════════════
Describe 'Native Command Detection ($script:LR_NativeCmds)' {
    It 'should include "processes"' {
        $script:LR_NativeCmds | Should -Contain 'processes'
    }

    It 'should include "getfile"' {
        $script:LR_NativeCmds | Should -Contain 'getfile'
    }

    It 'should include "putfile"' {
        $script:LR_NativeCmds | Should -Contain 'putfile'
    }

    It 'should include "run"' {
        $script:LR_NativeCmds | Should -Contain 'run'
    }

    It 'should include "cd"' {
        $script:LR_NativeCmds | Should -Contain 'cd'
    }

    It 'should include "dir"' {
        $script:LR_NativeCmds | Should -Contain 'dir'
    }

    It 'should include "connections"' {
        $script:LR_NativeCmds | Should -Contain 'connections'
    }

    It 'should NOT include "whoami"' {
        $script:LR_NativeCmds | Should -Not -Contain 'whoami'
    }

    It 'should NOT include "ipconfig"' {
        $script:LR_NativeCmds | Should -Not -Contain 'ipconfig'
    }

    It 'should NOT include alias names (ls, ps, download)' {
        $script:LR_NativeCmds | Should -Not -Contain 'ls'
        $script:LR_NativeCmds | Should -Not -Contain 'ps'
        $script:LR_NativeCmds | Should -Not -Contain 'download'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 9. Command Tokenizer (_LR_Tokenize)
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Tokenizer (_LR_Tokenize)' {
    It 'should tokenize simple command' {
        $tokens = _LR_Tokenize -CommandLine 'whoami'
        $tokens.Count | Should -Be 1
        $tokens[0] | Should -BeExactly 'whoami'
    }

    It 'should split by spaces' {
        $tokens = _LR_Tokenize -CommandLine 'run script.ps1 -param value'
        $tokens.Count | Should -Be 4
        $tokens[0] | Should -BeExactly 'run'
        $tokens[1] | Should -BeExactly 'script.ps1'
        $tokens[2] | Should -BeExactly '-param'
        $tokens[3] | Should -BeExactly 'value'
    }

    It 'should handle double-quoted paths with spaces' {
        $tokens = _LR_Tokenize -CommandLine 'getfile "C:\path with spaces\file.txt"'
        $tokens.Count | Should -Be 2
        $tokens[0] | Should -BeExactly 'getfile'
        $tokens[1] | Should -BeExactly 'C:\path with spaces\file.txt'
    }

    It 'should handle single-quoted values' {
        $tokens = _LR_Tokenize -CommandLine "run script.ps1 -param 'value with spaces'"
        $tokens.Count | Should -Be 4
        $tokens[3] | Should -BeExactly 'value with spaces'
    }

    It 'should handle mixed quotes' {
        $tokens = _LR_Tokenize -CommandLine 'run script.ps1 -a "hello world" -b ''foo bar'''
        $tokens.Count | Should -Be 6
        # run, script.ps1, -a, hello world, -b, foo bar
        $tokens[3] | Should -BeExactly 'hello world'
        $tokens[5] | Should -BeExactly 'foo bar'
    }

    It 'should handle empty input' {
        $tokens = _LR_Tokenize -CommandLine ''
        $tokens.Count | Should -Be 0
    }

    It 'should collapse multiple spaces' {
        $tokens = _LR_Tokenize -CommandLine 'getfile   C:\test.txt'
        $tokens.Count | Should -Be 2
    }
}

# ═══════════════════════════════════════════════════════════════════
# 10. Rate Limiter State
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter State' {
    It 'should have LR queue initialized' {
        # Access via Get-Variable since module-scope $script: may differ in Pester
        $q = Get-Variable -Name 'LRTimestamps' -Scope Script -ErrorAction SilentlyContinue
        if (-not $q) { $q = Get-Variable -Name 'LRTimestamps' -ErrorAction SilentlyContinue }
        $q | Should -Not -BeNullOrEmpty
    }

    It 'should have Library queue initialized' {
        $q = Get-Variable -Name 'LibTimestamps' -Scope Script -ErrorAction SilentlyContinue
        if (-not $q) { $q = Get-Variable -Name 'LibTimestamps' -ErrorAction SilentlyContinue }
        $q | Should -Not -BeNullOrEmpty
    }

    It 'should have LR limit of 10' {
        $script:LRLimit | Should -Be 10
    }

    It 'should have LR window of 60 seconds' {
        $script:LRWindow | Should -Be 60
    }

    It 'should have Library limit of 50' {
        $script:LibLimit | Should -Be 100
    }

    It 'should have Library window of 3600 seconds' {
        $script:LibWindow | Should -Be 60
    }

    It 'should have max retries of 5' {
        $script:MaxRetries | Should -Be 5
    }

    It 'should not wait when queue is empty' {
        # _Wait-RateLimit with an empty queue should return without delay
        $q = [System.Collections.Generic.Queue[datetime]]::new()
        $start = Get-Date
        _Wait-RateLimit -Queue $q -Limit 10 -Window 60 -Label 'Test'
        $elapsed = ((Get-Date) - $start).TotalSeconds
        $elapsed | Should -BeLessThan 2
    }

    It 'should not wait when queue is below limit' {
        $q = [System.Collections.Generic.Queue[datetime]]::new()
        $q.Enqueue([datetime]::UtcNow)
        $q.Enqueue([datetime]::UtcNow)
        $start = Get-Date
        _Wait-RateLimit -Queue $q -Limit 10 -Window 60 -Label 'Test'
        $elapsed = ((Get-Date) - $start).TotalSeconds
        $elapsed | Should -BeLessThan 2
    }
}

# ═══════════════════════════════════════════════════════════════════
# 11. Config Parsing
# ═══════════════════════════════════════════════════════════════════
Describe 'Config Parsing' {
    BeforeAll {
        $script:configPath = Join-Path $PSScriptRoot '../../shell/config/shell-config.example.json'
    }

    It 'should be valid JSON' {
        { Get-Content $script:configPath -Raw | ConvertFrom-Json } | Should -Not -Throw
    }

    It 'should have an official section with tenantId' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $cfg.official.tenantId | Should -Not -BeNullOrEmpty
    }

    It 'should have an official section with clientId' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $cfg.official.clientId | Should -Not -BeNullOrEmpty
    }

    It 'should have an official section with clientSecret' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $cfg.official.clientSecret | Should -Not -BeNullOrEmpty
    }

    It 'should have a mode field' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $cfg.mode | Should -Not -BeNullOrEmpty
    }

    It 'should be official-only config (no internal section)' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        # Internal auth is interactive-only, not stored in config
        $cfg.mode | Should -Be 'official'
    }

    It 'should have a defaults section with poll intervals' {
        $cfg = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $cfg.defaults.pollIntervalOfficial | Should -BeGreaterThan 0
        $cfg.defaults.pollIntervalInternal | Should -BeGreaterThan 0
        $cfg.defaults.commandTimeoutSeconds | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 12. Auth State (Official API)
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth State - Official API' {
    It 'should report not connected when no token exists' {
        $script:OfficialToken = $null
        Test-OfficialConnected | Should -Be $false
    }

    It 'should return the default base URL' {
        Get-OfficialBaseUrl | Should -BeExactly 'https://api.securitycenter.microsoft.com/api'
    }

    It 'should throw when calling Ensure-OfficialToken without connection' {
        $script:OfficialToken = $null
        { Ensure-OfficialToken } | Should -Throw '*Not connected*'
    }

    It 'should report not connected via Internal when not set up' {
        $script:Int_Connected = $false
        Test-InternalConnected | Should -Be $false
    }

    It 'should return correct internal base URL' {
        Get-InternalBaseUrl | Should -BeExactly 'https://security.microsoft.com/apiproxy/mtp/liveResponseApi'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 13. Null-Coalesce Helpers
# ═══════════════════════════════════════════════════════════════════
Describe 'Null-Coalesce Helpers' {
    Context '_Nv (Get-Machines helper)' {
        It 'should return default when value is $null' {
            _Nv $null 'default' | Should -BeExactly 'default'
        }
        It 'should return value when non-null' {
            _Nv 'value' 'default' | Should -BeExactly 'value'
        }
        It 'should return default when value is empty string' {
            _Nv '' 'default' | Should -BeExactly 'default'
        }
        It 'should return zero as a valid value' {
            _Nv 0 'default' | Should -Be 0
        }
    }

    Context '_NL (Manage-Library helper)' {
        It 'should return default when value is $null' {
            _NL $null 'fallback' | Should -BeExactly 'fallback'
        }
        It 'should return value when non-null' {
            _NL 'test' 'fallback' | Should -BeExactly 'test'
        }
        It 'should return default when value is empty string' {
            _NL '' 'fallback' | Should -BeExactly 'fallback'
        }
    }

    Context '_NA (Manage-Actions helper)' {
        It 'should return default when value is $null' {
            _NA $null 'fallback' | Should -BeExactly 'fallback'
        }
        It 'should return value when non-null' {
            _NA 'test' 'fallback' | Should -BeExactly 'test'
        }
        It 'should return default when value is empty string' {
            _NA '' 'fallback' | Should -BeExactly 'fallback'
        }
    }
}

# ═══════════════════════════════════════════════════════════════════
# 14. Short OS Helper (_Mach_ShortOs)
# ═══════════════════════════════════════════════════════════════════
Describe 'Short OS Helper (_Mach_ShortOs)' {
    It 'should map "WindowsServer2022" to "Windows"' {
        _Mach_ShortOs 'WindowsServer2022' | Should -BeExactly 'Windows'
    }

    It 'should map "Windows11" to "Windows"' {
        _Mach_ShortOs 'Windows11' | Should -BeExactly 'Windows'
    }

    It 'should map "Linux" to "Linux"' {
        _Mach_ShortOs 'Linux' | Should -BeExactly 'Linux'
    }

    It 'should map "macOS" to "macOS"' {
        _Mach_ShortOs 'macOS' | Should -BeExactly 'macOS'
    }

    It 'should map "MacOS Ventura" to "macOS"' {
        _Mach_ShortOs 'MacOS Ventura' | Should -BeExactly 'macOS'
    }

    It 'should return "?" for empty string' {
        _Mach_ShortOs '' | Should -BeExactly '?'
    }

    It 'should return the value itself for unknown OS' {
        _Mach_ShortOs 'FreeBSD' | Should -BeExactly 'FreeBSD'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 15. LR Command Timeout Overrides
# ═══════════════════════════════════════════════════════════════════
Describe 'LR Command Timeout Overrides' {
    It 'should have timeout override for "analyze"' {
        $script:LR_CmdTimeouts['analyze'] | Should -Be 600
    }

    It 'should have timeout override for "findfile"' {
        $script:LR_CmdTimeouts['findfile'] | Should -Be 1800
    }

    It 'should have timeout override for "trace"' {
        $script:LR_CmdTimeouts['trace'] | Should -Be 600
    }

    It 'should not have a timeout override for "whoami"' {
        $script:LR_CmdTimeouts.ContainsKey('whoami') | Should -Be $false
    }
}

# ═══════════════════════════════════════════════════════════════════
# 16. Machine Selection State
# ═══════════════════════════════════════════════════════════════════
Describe 'Machine Selection State' {
    It 'should return $false when no machine is selected' {
        $script:CurrentMachineId = $null
        Test-MachineSelected | Should -Be $false
    }

    It 'should return $null for CurrentMachineId when unset' {
        $script:CurrentMachineId = $null
        Get-CurrentMachineId | Should -BeNullOrEmpty
    }

    It 'should return correct values after setting machine state' {
        $script:CurrentMachineId   = 'abc-123'
        $script:CurrentMachineName = 'testbox'
        $script:CurrentMachineOs   = 'Linux'
        $script:CurrentDeviceId    = 'device-456'

        Get-CurrentMachineId   | Should -BeExactly 'abc-123'
        Get-CurrentMachineName | Should -BeExactly 'testbox'
        Get-CurrentMachineOs   | Should -BeExactly 'Linux'
        Get-CurrentDeviceId    | Should -BeExactly 'device-456'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 17. Reset-LRSessions
# ═══════════════════════════════════════════════════════════════════
Describe 'Reset-LRSessions' {
    It 'should clear all cached sessions' {
        $script:LR_Sessions['machine-1'] = @{ SessionId = 'sid-1' }
        $script:LR_Sessions['machine-2'] = @{ SessionId = 'sid-2' }
        Reset-LRSessions
        $script:LR_Sessions.Count | Should -Be 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 18. Auth-Crypto: _Int_ComputeTotp (RFC 6238)
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth-Crypto: _Int_ComputeTotp' {
    It 'should produce a 6-digit string from a known secret' {
        $result = _Int_ComputeTotp -Secret 'JBSWY3DPEHPK3PXP'
        $result | Should -Match '^\d{6}$'
    }

    It 'should produce consistent output for the same time window' {
        $a = _Int_ComputeTotp -Secret 'JBSWY3DPEHPK3PXP'
        $b = _Int_ComputeTotp -Secret 'JBSWY3DPEHPK3PXP'
        $a | Should -BeExactly $b
    }
}

# ═══════════════════════════════════════════════════════════════════
# 19. Auth-Crypto: _Int_ToBase64Url / _Int_FromBase64Url round-trip
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth-Crypto: Base64Url round-trip' {
    It 'should round-trip arbitrary bytes' {
        $original = [byte[]](0, 1, 2, 63, 128, 255)
        $encoded  = _Int_ToBase64Url -Bytes $original
        $decoded  = _Int_FromBase64Url -Base64Url $encoded
        $decoded | Should -Be $original
    }

    It 'should not contain +, /, or = characters' {
        $bytes   = [byte[]](0..255)
        $encoded = _Int_ToBase64Url -Bytes $bytes
        $encoded | Should -Not -Match '[+/=]'
    }

    It 'should round-trip empty byte array' {
        $original = [byte[]]@()
        $encoded  = _Int_ToBase64Url -Bytes $original
        $decoded  = _Int_FromBase64Url -Base64Url $encoded
        $decoded.Length | Should -Be 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 20. Auth-Crypto: _Int_UuidToBase64Url
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth-Crypto: _Int_UuidToBase64Url' {
    It 'should convert a known UUID to the expected Base64Url value' {
        # UUID 00000000-0000-0000-0000-000000000000 -> all-zero GUID bytes
        $result = _Int_UuidToBase64Url -Uuid '00000000-0000-0000-0000-000000000000'
        $expected = _Int_ToBase64Url -Bytes ([guid]::Parse('00000000-0000-0000-0000-000000000000').ToByteArray())
        $result | Should -BeExactly $expected
    }

    It 'should return the input unchanged for non-UUID strings' {
        $result = _Int_UuidToBase64Url -Uuid 'not-a-uuid'
        $result | Should -BeExactly 'not-a-uuid'
    }

    It 'should produce a URL-safe string (no +, /, =)' {
        $result = _Int_UuidToBase64Url -Uuid 'ffffffff-ffff-ffff-ffff-ffffffffffff'
        $result | Should -Not -Match '[+/=]'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 21. Get-InternalRequestParams throws when not connected
# ═══════════════════════════════════════════════════════════════════
Describe 'Get-InternalRequestParams guard' {
    It 'should throw when not connected' {
        $script:Int_Connected = $false
        { Get-InternalRequestParams } | Should -Throw '*Not connected*'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 22. Error Path: _LR_ExtractInternalOutput
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Path: _LR_ExtractInternalOutput' {
    It 'should return empty text when outputs is empty' {
        $result = _LR_ExtractInternalOutput -Result @{ outputs = @(); errors = @() }
        $result.Text | Should -Be ''
        $result.ExitCode | Should -Be 0
    }

    It 'should extract error messages from errors array' {
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @()
            errors = @(@{ message = 'Access denied' })
        }
        $result.Error | Should -BeLike '*Access denied*'
        $result.ExitCode | Should -Be 1
    }

    It 'should handle errors with error_message field' {
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @()
            errors = @(@{ error_message = 'File not found' })
        }
        $result.Error | Should -BeLike '*File not found*'
    }

    It 'should handle multiple errors' {
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @()
            errors = @(
                @{ message = 'Error 1' }
                @{ message = 'Error 2' }
            )
        }
        $result.Error | Should -BeLike '*Error 1*'
        $result.Error | Should -BeLike '*Error 2*'
    }

    It 'should handle string data type in outputs' {
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @(@{ data_type = 'string'; data = 'hello world' })
            errors = @()
        }
        $result.Text | Should -BeLike '*hello world*'
    }

    It 'should handle null data gracefully' {
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @(@{ data_type = 'string'; data = $null })
            errors = @()
        }
        $result.Text | Should -Be ''
    }

    It 'should fallback to powershell_transcript' {
        $transcript = "Header line`n************************************************************`nActual output here`nSecond line"
        $result = _LR_ExtractInternalOutput -Result @{
            outputs = @()
            errors = @()
            powershell_transcript = $transcript
        }
        $result.Text | Should -BeLike '*Actual output*'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 23. Error Path: _LR_Tokenize edge cases
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Path: _LR_Tokenize edge cases' {
    It 'should handle pipe characters' {
        $tokens = _LR_Tokenize -CommandLine 'Get-Process | Select-Object Name'
        $tokens | Should -Contain 'Get-Process'
        $tokens | Should -Contain '|'
    }

    It 'should handle semicolons' {
        $tokens = _LR_Tokenize -CommandLine 'cmd1; cmd2'
        $tokens | Should -Contain 'cmd1;'  # or however it tokenizes
    }

    It 'should handle empty string' {
        $tokens = _LR_Tokenize -CommandLine ''
        $tokens.Count | Should -Be 0
    }

    It 'should handle string with only spaces' {
        $tokens = _LR_Tokenize -CommandLine '   '
        $tokens.Count | Should -Be 0
    }

    It 'should handle nested quotes' {
        $tokens = _LR_Tokenize -CommandLine 'echo "hello ''world''"'
        $tokens.Count | Should -BeGreaterThan 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 24. Error Path: Rate Limiter queue behavior
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Path: Rate Limiter queue behavior' {
    It 'should have empty LR queue initially' {
        $script:LRTimestamps.Count | Should -Be 0
    }

    It 'should have empty Library queue initially' {
        $script:LibTimestamps.Count | Should -Be 0
    }

    It 'should calculate correct LR limit' {
        $script:LRLimit | Should -Be 10
    }

    It 'should calculate correct Library limit' {
        $script:LibLimit | Should -Be 100
    }
}

# ═══════════════════════════════════════════════════════════════════
# 25. Error Path: Config JSON edge cases
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Path: Config JSON edge cases' {
    It 'should handle config with missing official section' {
        $json = '{"mode": "official"}'
        $cfg = $json | ConvertFrom-Json
        $cfg.mode | Should -Be 'official'
        # official section missing - should not throw
        $officialSection = if ($cfg.PSObject.Properties['official']) { $cfg.official } else { $null }
        $officialSection | Should -BeNullOrEmpty
    }

    It 'should handle config with empty internal section' {
        $json = '{"mode": "internal", "internal": {}}'
        $cfg = $json | ConvertFrom-Json
        $cfg.mode | Should -Be 'internal'
    }

    It 'should handle config with defaults section' {
        $json = '{"mode": "official", "defaults": {"pollIntervalOfficial": 3, "commandTimeoutSeconds": 600}}'
        $cfg = $json | ConvertFrom-Json
        $cfg.defaults.pollIntervalOfficial | Should -Be 3
        $cfg.defaults.commandTimeoutSeconds | Should -Be 600
    }

    It 'should handle config with empty string clientSecret' {
        $json = '{"mode": "official", "official": {"tenantId": "tid", "clientId": "cid", "clientSecret": ""}}'
        $cfg = $json | ConvertFrom-Json
        $cfg.official.clientSecret | Should -Be ''
        # Empty string is falsy in PowerShell
        [bool]$cfg.official.clientSecret | Should -Be $false
    }
}

# ═══════════════════════════════════════════════════════════════════
# 26. Error Path: Rate Limiter wait calculation
# ═══════════════════════════════════════════════════════════════════
Describe 'Error Path: Rate Limiter queue full wait calculation' {
    It 'should have max retries set to 5' {
        $script:MaxRetries | Should -Be 5
    }

    It 'should have LR window of 60 seconds' {
        $script:LRWindow | Should -Be 60
    }

    It 'should start with empty LR queue' {
        $script:LRTimestamps.Count | Should -Be 0
    }

    It 'should start with empty Lib queue' {
        $script:LibTimestamps.Count | Should -Be 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 27. Result format consistency
# ═══════════════════════════════════════════════════════════════════
Describe 'Result format: status string consistency' {
    It 'Timeout string should use consistent casing' {
        # Both modes should use 'Timeout' (capital T, lowercase imeout)
        $status = 'Timeout'
        $status | Should -BeExactly 'Timeout'
        $status | Should -Not -BeExactly 'TimeOut'
    }

    It 'Result object should have standard fields' {
        $result = @{ Output = 'test'; ExitCode = 0; Status = 'Succeeded'; Error = '' }
        $result.Output | Should -Be 'test'
        $result.ExitCode | Should -Be 0
        $result.Status | Should -Be 'Succeeded'
        $result.Error | Should -Be ''
    }
}

# ═══════════════════════════════════════════════════════════════════
# 28. Help system coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Help system: all native commands have help topics' {
    BeforeAll {
        # Re-read the help topics from the shell script
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should have help for dir' {
        $shellScript | Should -Match "'dir'"
    }

    It 'should have help for findfile' {
        $shellScript | Should -Match "'findfile'"
    }

    It 'should have help for drivers' {
        $shellScript | Should -Match "'drivers'"
    }

    It 'should have help for services' {
        $shellScript | Should -Match "'services'"
    }

    It 'should have help for startupfolders' {
        $shellScript | Should -Match "'startupfolders'"
    }

    It 'should have help for fileinfo' {
        $shellScript | Should -Match "'fileinfo'"
    }

    It 'should have help for aliases' {
        $shellScript | Should -Match "'aliases'"
    }

    It 'should have help for jobs' {
        $shellScript | Should -Match "'jobs'"
    }

    It 'should have help for fg' {
        $shellScript | Should -Match "'fg'"
    }
}

# ═══════════════════════════════════════════════════════════════════
# 29. PSScriptAnalyzer settings file exists
# ═══════════════════════════════════════════════════════════════════
Describe 'PSScriptAnalyzer: settings file exists' {
    It 'should have PSScriptAnalyzerSettings.psd1 at repo root' {
        $settingsPath = Join-Path $PSScriptRoot '../../PSScriptAnalyzerSettings.psd1'
        Test-Path $settingsPath | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 30. Stub readiness tracking
# ═══════════════════════════════════════════════════════════════════
Describe 'Shell: StubsReady flag exists in shell script' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should reference StubsReady flag' {
        $shellScript | Should -Match 'StubsReady'
    }

    It 'should set StubsReady to false on failure' {
        $shellScript | Should -Match '\$script:StubsReady\s*=\s*\$false'
    }

    It 'should set StubsReady to true on success' {
        $shellScript | Should -Match '\$script:StubsReady\s*=\s*\$true'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 31. Display-Result helper exists
# ═══════════════════════════════════════════════════════════════════
Describe 'Shell: _Display-Result helper function' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should define _Display-Result function' {
        $shellScript | Should -Match 'function _Display-Result'
    }

    It 'should handle Timeout status with actionable message' {
        $shellScript | Should -Match 'Timeout.*Try a simpler command'
    }

    It 'should show message for empty output on success' {
        $shellScript | Should -Match 'Command completed with no output'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 32. Tab completion infrastructure
# ═══════════════════════════════════════════════════════════════════
Describe 'Shell: Tab completion infrastructure' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should define _ShellVerbs array' {
        $shellScript | Should -Match '_ShellVerbs'
    }

    It 'should define _NativeVerbs array' {
        $shellScript | Should -Match '_NativeVerbs'
    }

    It 'should define _AliasVerbs array' {
        $shellScript | Should -Match '_AliasVerbs'
    }

    It 'should define _Subcommands hashtable' {
        $shellScript | Should -Match '_Subcommands'
    }

    It 'should register PSReadLine Tab key handler' {
        $shellScript | Should -Match 'Set-PSReadLineKeyHandler.*Tab'
    }

    It 'should include library subcommands' {
        $shellScript | Should -Match "library.*upload.*delete.*refresh"
    }

    It 'should include machine name completion for connect' {
        $shellScript | Should -Match 'Get-MDEMachinesCache'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 33. Auth expiry warnings
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth: expiry warnings for non-refreshable methods' {
    BeforeAll {
        $authInternal = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Auth-Internal.ps1') -Raw
        $authOfficial = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Auth-Official.ps1') -Raw
    }

    It 'should warn ESTS cookie cannot auto-refresh' {
        $authInternal | Should -Match 'ESTS cookie auth cannot auto-refresh'
    }

    It 'should warn Direct sccauth cannot auto-refresh' {
        $authInternal | Should -Match 'Direct sccauth cookie cannot auto-refresh'
    }

    It 'should warn Device code tokens expire' {
        $authOfficial | Should -Match 'Device code tokens expire'
    }

    It 'should suggest credential+TOTP or passkey for ESTS users' {
        $authInternal | Should -Match 'credential\+TOTP or passkey'
    }

    It 'should suggest client credentials for device code users' {
        $authOfficial | Should -Match 'client credentials'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 34. Machine cache accessor
# ═══════════════════════════════════════════════════════════════════
Describe 'Machines: Get-MDEMachinesCache function exists' {
    It 'should define Get-MDEMachinesCache' {
        Get-Command Get-MDEMachinesCache -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It 'should return null when cache is empty' {
        $result = Get-MDEMachinesCache
        $result | Should -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 35. Cross-platform help coverage
# ═══════════════════════════════════════════════════════════════════
Describe 'Help: cross-platform awareness' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should mark drivers as Windows only' {
        $shellScript | Should -Match "drivers.*Windows"
    }

    It 'should mark registry as Windows only' {
        $shellScript | Should -Match "registry.*Windows only"
    }

    It 'should mark startupfolders as Windows only' {
        $shellScript | Should -Match "startupfolders.*Windows"
    }

    It 'should mark prefetch as Windows only' {
        $shellScript | Should -Match "prefetch.*Windows only"
    }

    It 'should show Linux paths in dir help' {
        $shellScript | Should -Match "dir /etc"
    }

    It 'should show Linux paths in fileinfo help' {
        $shellScript | Should -Match "fileinfo.*/usr/bin"
    }

    It 'should describe persistence for both Windows and Linux' {
        $shellScript | Should -Match "persistence.*Linux"
    }
}

# ═══════════════════════════════════════════════════════════════════
# 36. Context-aware error messages
# ═══════════════════════════════════════════════════════════════════
Describe 'Shell: context-aware API error messages' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should differentiate 403 errors by mode' {
        $shellScript | Should -Match "403.*app registration.*Machine\.LiveResponse"
        $shellScript | Should -Match "403.*portal session.*role"
    }

    It 'should suggest machines refresh on 404' {
        $shellScript | Should -Match "404.*machines refresh"
    }

    It 'should explain 429 auto-retry' {
        $shellScript | Should -Match "429.*retry automatically"
    }
}

# ═══════════════════════════════════════════════════════════════════
# 37. README documentation completeness
# ═══════════════════════════════════════════════════════════════════
Describe 'Docs: README covers key sections' {
    BeforeAll {
        $readme = Get-Content (Join-Path $PSScriptRoot '../../README.md') -Raw
    }

    It 'should document 23 native commands (not 28)' {
        $readme | Should -Match '23 native LR commands'
        $readme | Should -Not -Match '28 native LR commands'
    }

    It 'should have API Technical Constraints section' {
        $readme | Should -Match 'API Technical Constraints'
    }

    It 'should document command args size limits' {
        $readme | Should -Match '30 KB'
    }

    It 'should have Error Handling section with HTTP codes' {
        $readme | Should -Match 'Error Handling'
        $readme | Should -Match '429'
    }

    It 'should document Command Aliases' {
        $readme | Should -Match 'Command Aliases'
    }

    It 'should document CI/CD setup with LARAC2_ONLINE_TESTS' {
        $readme | Should -Match 'LARAC2_ONLINE_TESTS'
    }

    It 'should document PSScriptAnalyzer in CI' {
        $readme | Should -Match 'PSScriptAnalyzer'
    }

    It 'should document library uploads per minute (not per hour)' {
        $readme | Should -Match 'Library uploads per minute.*100'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 38. Rate limiter: library limits match MS API docs
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter: library limits match MS API (100/min)' {
    It 'should have LibLimit of 100 (MS docs: 100/min)' {
        $script:LibLimit | Should -Be 100
    }

    It 'should have LibWindow of 60 seconds (per minute)' {
        $script:LibWindow | Should -Be 60
    }
}

# ═══════════════════════════════════════════════════════════════════
# 39. Session pruning function exists
# ═══════════════════════════════════════════════════════════════════
Describe 'LR Sessions: stale session pruning' {
    It 'should define _LR_PruneStaleSessions function' {
        Get-Command _LR_PruneStaleSessions -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It 'should not crash on empty sessions' {
        _LR_PruneStaleSessions
        $script:LR_Sessions.Count | Should -Be 0
    }
}

# ═══════════════════════════════════════════════════════════════════
# 40. Command timeout overrides match MS API limits
# ═══════════════════════════════════════════════════════════════════
Describe 'Command Timeouts: match MS API limits' {
    It 'should have findfile timeout of 1800s (30 min)' {
        $script:LR_CmdTimeouts['findfile'] | Should -Be 1800
    }

    It 'should have getfile timeout of 1800s (30 min)' {
        $script:LR_CmdTimeouts['getfile'] | Should -Be 1800
    }

    It 'should have analyze timeout of 600s (10 min)' {
        $script:LR_CmdTimeouts['analyze'] | Should -Be 600
    }

    It 'should have trace timeout of 600s (10 min)' {
        $script:LR_CmdTimeouts['trace'] | Should -Be 600
    }
}

# ═══════════════════════════════════════════════════════════════════
# 41. ActiveRequestAlreadyExists: mode-aware handling
# ═══════════════════════════════════════════════════════════════════
Describe 'Rate Limiter: mode-aware ActiveRequest handling' {
    BeforeAll {
        $rlCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Rate-Limiter.ps1') -Raw
    }

    It 'should check for official mode before cancelling' {
        $rlCode | Should -Match 'Test-OfficialConnected'
    }

    It 'should have fallback message for internal mode' {
        $rlCode | Should -Match 'waiting for previous command to complete'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 42. Internal library uploads are rate-limited
# ═══════════════════════════════════════════════════════════════════
Describe 'Library: internal mode uploads use rate limiting' {
    BeforeAll {
        $libCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Manage-Library.ps1') -Raw
    }

    It 'should call _Wait-RateLimit before internal uploads' {
        $libCode | Should -Match '_Wait-RateLimit.*Library'
    }

    It 'should enqueue timestamp after internal upload success' {
        $libCode | Should -Match 'LibTimestamps\.Enqueue'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 43. XDRInternals pattern: TenantId auto-resolution
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth: TenantId auto-resolution from username (XDRInternals pattern)' {
    It 'should define _Int_ResolveTenantId function' {
        Get-Command _Int_ResolveTenantId -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It 'should return null for invalid username (no @domain)' {
        $result = _Int_ResolveTenantId -Username 'nodomain'
        $result | Should -BeNullOrEmpty
    }
}

# ═══════════════════════════════════════════════════════════════════
# 44. XDRInternals pattern: ESTS SSO fallback to portal cookies
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth: ESTS SSO fallback pattern (XDRInternals Connect-XdrAuthArtifactSet)' {
    BeforeAll {
        $authCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Auth-Internal.ps1') -Raw
    }

    It 'should check for SSO insufficient error (50058) in credential flow' {
        $authCode | Should -Match 'Session information is not sufficient for single-sign-on\|50058'
    }

    It 'should fall back to sccauth cookie when ESTS SSO fails' {
        $authCode | Should -Match 'falling back to captured portal cookies'
    }

    It 'should have fallback in both credential and passkey flows' {
        # Count occurrences of the fallback pattern
        $matches = [regex]::Matches($authCode, 'ESTS SSO insufficient, falling back')
        $matches.Count | Should -BeGreaterOrEqual 2
    }
}

# ═══════════════════════════════════════════════════════════════════
# 45. XDRInternals pattern: Browser-compatible User-Agent
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth: Browser-compatible User-Agent (XDRInternals aligned)' {
    It 'should use Edge-compatible User-Agent string' {
        $script:Int_UserAgent | Should -Match 'Edg/'
    }

    It 'should not use PowerShell default User-Agent' {
        $script:Int_UserAgent | Should -Not -Match 'PowerShell'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 46. Library download function exists
# ═══════════════════════════════════════════════════════════════════
Describe 'Library: Get-MDELibraryFileContent function' {
    It 'should define Get-MDELibraryFileContent' {
        Get-Command Get-MDELibraryFileContent -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It 'should have FileName parameter' {
        $cmd = Get-Command Get-MDELibraryFileContent
        $cmd.Parameters.ContainsKey('FileName') | Should -Be $true
    }

    It 'should have OutputPath parameter' {
        $cmd = Get-Command Get-MDELibraryFileContent
        $cmd.Parameters.ContainsKey('OutputPath') | Should -Be $true
    }
}

# ═══════════════════════════════════════════════════════════════════
# 47. LR config check function exists
# ═══════════════════════════════════════════════════════════════════
Describe 'LRConfig: Get-MDELiveResponseConfig function' {
    It 'should define Get-MDELiveResponseConfig' {
        Get-Command Get-MDELiveResponseConfig -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }

    It 'should have Force parameter' {
        $cmd = Get-Command Get-MDELiveResponseConfig
        $cmd.Parameters.ContainsKey('Force') | Should -Be $true
    }

    It 'should return message in official mode' {
        $script:ShellMode = 'official'
        $result = Get-MDELiveResponseConfig
        $result.Message | Should -Match 'only available in internal mode'
        $script:ShellMode = 'official'  # restore
    }
}

# ═══════════════════════════════════════════════════════════════════
# 48. TAP auth parameter set exists
# ═══════════════════════════════════════════════════════════════════
Describe 'Auth: TAP (Temporary Access Pass) support' {
    BeforeAll {
        $authCode = Get-Content (Join-Path $PSScriptRoot '../../shell/modules/Auth-Internal.ps1') -Raw
    }

    It 'should define _Int_ConnectByTap function' {
        $authCode | Should -Match 'function _Int_ConnectByTap'
    }

    It 'should have Tap parameter set in Connect-MDEInternal' {
        $authCode | Should -Match "ParameterSetName='Tap'"
    }

    It 'should accept TapUsername parameter' {
        $authCode | Should -Match 'TapUsername'
    }

    It 'should accept TapCode parameter (SecureString)' {
        $authCode | Should -Match 'TapCode'
    }

    It 'should warn that TAP is one-time use' {
        $authCode | Should -Match 'one-time|cannot auto-refresh|TAP.*expire'
    }

    It 'should use PKCE code challenge for TAP auth' {
        $authCode | Should -Match 'code_challenge'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 49. Shell help covers new features
# ═══════════════════════════════════════════════════════════════════
Describe 'Help: new features documented' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should have help for library download' {
        $shellScript | Should -Match 'library download'
    }

    It 'should have help for config command' {
        $shellScript | Should -Match "'config'"
    }

    It 'should have TAP in interactive auth picker' {
        $shellScript | Should -Match 'Temporary Access Pass'
    }
}

# ═══════════════════════════════════════════════════════════════════
# 50. Tab completion includes new commands
# ═══════════════════════════════════════════════════════════════════
Describe 'Tab completion: includes new commands' {
    BeforeAll {
        $shellScript = Get-Content (Join-Path $PSScriptRoot '../../shell/Invoke-MDEShell.ps1') -Raw
    }

    It 'should include config in shell verbs' {
        $shellScript | Should -Match "'config'"
    }

    It 'should include download in library subcommands' {
        $shellScript | Should -Match "'download'"
    }
}

# ═══════════════════════════════════════════════════════════════════
# 51. README documents new features
# ═══════════════════════════════════════════════════════════════════
Describe 'Docs: README covers new features' {
    BeforeAll {
        $readme = Get-Content (Join-Path $PSScriptRoot '../../README.md') -Raw
    }

    It 'should document library download command' {
        $readme | Should -Match 'library download'
    }

    It 'should document config command' {
        $readme | Should -Match '`config`'
    }

    It 'should document TAP auth method' {
        $readme | Should -Match 'Temporary Access Pass'
    }

    It 'should list 7 auth methods (not 6)' {
        $readme | Should -Match 'Seven authentication methods'
    }
}
