$ErrorActionPreference = "Continue"
Write-Output "=== INTERNAL API / SENSEIR PROBING ==="
Write-Output "Host: $env:COMPUTERNAME | User: $(whoami)"

# 1. SenseIR process
Write-Output "`n[SENSEIR]"
try {
    $sir = Get-Process SenseIR -ErrorAction Stop
    Write-Output "  PID: $($sir.Id) | Path: $($sir.Path)"
    Write-Output "  WorkingSet: $([math]::Round($sir.WorkingSet64/1MB,2))MB | Handles: $($sir.HandleCount)"
    Write-Output "  Modules: $($sir.Modules.Count)"
    $sir.Modules | Select-Object -First 8 | ForEach-Object { Write-Output "    $($_.ModuleName) v$($_.FileVersionInfo.FileVersion)" }
} catch { Write-Output "  NOT_FOUND: $_" }

# 2. MsSense
Write-Output "`n[MSSENSE]"
try {
    $ms = Get-Process MsSense -ErrorAction Stop
    Write-Output "  PID: $($ms.Id) | Path: $($ms.Path)"
    Write-Output "  WorkingSet: $([math]::Round($ms.WorkingSet64/1MB,2))MB | Handles: $($ms.HandleCount)"
} catch { Write-Output "  NOT_FOUND: $_" }

# 3. All Sense processes
Write-Output "`n[ALL_SENSE_PROCS]"
Get-WmiObject Win32_Process | Where-Object { $_.Name -match "Sense|MsSense|SenseIR|SenseCncProxy" } | ForEach-Object {
    Write-Output "  $($_.Name) PID=$($_.ProcessId) PPID=$($_.ParentProcessId)"
    Write-Output "    CMD: $($_.CommandLine)"
}

# 4. Registry -- ATP config
Write-Output "`n[REGISTRY]"
$regPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection",
    "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status",
    "HKLM:\SOFTWARE\Microsoft\SenseIR",
    "HKLM:\SOFTWARE\Microsoft\Windows Defender Advanced Threat Protection"
)
foreach ($p in $regPaths) {
    if (Test-Path $p) {
        Write-Output "  [$p]"
        Get-ItemProperty $p -ErrorAction SilentlyContinue | ForEach-Object {
            $_.PSObject.Properties | Where-Object { $_.Name -notmatch "^PS" } | ForEach-Object {
                $val = "$($_.Value)"
                if ($val.Length -gt 120) { $val = $val.Substring(0,120) + "..." }
                Write-Output "    $($_.Name) = $val"
            }
        }
    }
}

# 5. Named pipes
Write-Output "`n[NAMED_PIPES]"
try {
    $allPipes = [System.IO.Directory]::GetFiles("\\.\pipe\")
    Write-Output "  Total pipes: $($allPipes.Count)"
    $matches = $allPipes | Where-Object { $_ -imatch "sense|defender|atp|mde|wdatp|ir|live|protect|security" }
    foreach ($p in $matches) { Write-Output "  MATCH: $($p.Replace('\\.\pipe\',''))" }
} catch { Write-Output "  ERROR: $_" }

# 6. Network listeners
Write-Output "`n[NET_LISTENERS]"
try {
    $sensePids = @()
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "Sense|MsSense|SenseIR|SenseCnc" } | ForEach-Object { $sensePids += $_.Id }
    $listeners = netstat -ano 2>&1 | Select-String "LISTENING"
    foreach ($l in $listeners) {
        $parts = "$l".Trim() -split '\s+'
        $pid = 0; [int]::TryParse($parts[-1], [ref]$pid) | Out-Null
        if ($sensePids -contains $pid) { Write-Output "  $($l.Line.Trim())" }
    }
} catch { Write-Output "  ERROR: $_" }

# 7. Certificates
Write-Output "`n[CERTS]"
try {
    Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Subject -match "Defender|ATP|Sense|Microsoft|WDATP") {
            Write-Output "  Subject: $($_.Subject)"
            Write-Output "  Thumbprint: $($_.Thumbprint)"
            Write-Output "  NotAfter: $($_.NotAfter)"
            Write-Output "  HasPrivateKey: $($_.HasPrivateKey)"
            Write-Output "  ---"
        }
    }
} catch { Write-Output "  ERROR: $_" }

# 8. MDE config files
Write-Output "`n[MDE_FILES]"
$dirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection",
    "$env:ProgramFiles\Windows Defender Advanced Threat Protection",
    "$env:ProgramData\Microsoft\Windows Defender\Platform"
)
foreach ($d in $dirs) {
    if (Test-Path $d) {
        Write-Output "  [$d]"
        Get-ChildItem $d -File -ErrorAction SilentlyContinue | Select-Object -First 8 | ForEach-Object {
            Write-Output "    $($_.Name) ($($_.Length)b) $($_.LastWriteTime)"
        }
    }
}

# 9. Service info
Write-Output "`n[SERVICES]"
Get-WmiObject Win32_Service | Where-Object { $_.Name -match "Sense|WdNis|WinDefend|WDATP|SecurityHealth" } | ForEach-Object {
    Write-Output "  $($_.Name): $($_.State) | $($_.StartMode) | Path: $($_.PathName)"
}

Write-Output "=== DONE ==="
