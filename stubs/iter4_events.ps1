$ErrorActionPreference = "Continue"
Write-Output "=== DEFENDER + EVENT LOG ANALYSIS ==="
Write-Output "Host: $env:COMPUTERNAME | Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"

# 1. Windows Defender Operational Log - recent blocks/detections
Write-Output "`n[DEFENDER_OPERATIONAL]"
try {
    $defEvents = Get-WinEvent -LogName "Microsoft-Windows-Windows Defender/Operational" -MaxEvents 30 -ErrorAction Stop
    foreach ($e in $defEvents) {
        $timeStr = $e.TimeCreated.ToString("HH:mm:ss")
        Write-Output "  [$timeStr] ID=$($e.Id) Level=$($e.LevelDisplayName) $($e.Message.Substring(0, [Math]::Min(200, $e.Message.Length)))"
    }
} catch { Write-Output "  ERROR: $_" }

# 2. Defender threat detection events (ID 1116=detection, 1117=action taken)
Write-Output "`n[DEFENDER_THREATS]"
try {
    $threats = Get-WinEvent -LogName "Microsoft-Windows-Windows Defender/Operational" -FilterXPath "*[System[(EventID=1116 or EventID=1117 or EventID=1006 or EventID=1007 or EventID=1008 or EventID=1015)]]" -MaxEvents 20 -ErrorAction Stop
    foreach ($t in $threats) {
        $timeStr = $t.TimeCreated.ToString("HH:mm:ss")
        # Extract threat name and action from message
        $msg = $t.Message
        $threatName = ""
        if ($msg -match "Name:\s*(.+?)[\r\n]") { $threatName = $Matches[1] }
        $action = ""
        if ($msg -match "Action:\s*(.+?)[\r\n]") { $action = $Matches[1] }
        Write-Output "  [$timeStr] ID=$($t.Id) Threat=$threatName Action=$action"
        Write-Output "    MSG: $($msg.Substring(0, [Math]::Min(300, $msg.Length)))"
    }
} catch { Write-Output "  ERROR: $_" }

# 3. SENSE/ATP logs
Write-Output "`n[SENSE_LOGS]"
try {
    $senseLog = Get-WinEvent -LogName "Microsoft-Windows-SENSE/Operational" -MaxEvents 20 -ErrorAction Stop
    foreach ($s in $senseLog) {
        $timeStr = $s.TimeCreated.ToString("HH:mm:ss")
        Write-Output "  [$timeStr] ID=$($s.Id) $($s.Message.Substring(0, [Math]::Min(200, $s.Message.Length)))"
    }
} catch { Write-Output "  SENSE log: $_" }

# 4. Security log - process creation (4688) last 20
Write-Output "`n[SECURITY_4688_PROCESS]"
try {
    $procEvents = Get-WinEvent -LogName "Security" -FilterXPath "*[System[EventID=4688]]" -MaxEvents 20 -ErrorAction Stop
    foreach ($p in $procEvents) {
        $timeStr = $p.TimeCreated.ToString("HH:mm:ss")
        $xml = [xml]$p.ToXml()
        $newProc = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq "NewProcessName" }).'#text'
        $parentProc = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq "ParentProcessName" }).'#text'
        $cmdLine = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq "CommandLine" }).'#text'
        $tokenElev = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq "TokenElevationType" }).'#text'
        Write-Output "  [$timeStr] $parentProc -> $newProc | Elev=$tokenElev"
        if ($cmdLine) { Write-Output "    CMD: $($cmdLine.Substring(0, [Math]::Min(200, $cmdLine.Length)))" }
    }
} catch { Write-Output "  ERROR: $_" }

# 5. PowerShell ScriptBlock logging (4104)
Write-Output "`n[PS_SCRIPTBLOCK_4104]"
try {
    $sbEvents = Get-WinEvent -LogName "Microsoft-Windows-PowerShell/Operational" -FilterXPath "*[System[EventID=4104]]" -MaxEvents 10 -ErrorAction Stop
    foreach ($sb in $sbEvents) {
        $timeStr = $sb.TimeCreated.ToString("HH:mm:ss")
        $scriptBlock = $sb.Properties[2].Value
        $scriptName = $sb.Properties[4].Value
        Write-Output "  [$timeStr] Script=$scriptName"
        if ($scriptBlock) {
            $preview = "$scriptBlock".Substring(0, [Math]::Min(150, "$scriptBlock".Length))
            Write-Output "    BLOCK: $preview..."
        }
    }
} catch { Write-Output "  ERROR: $_" }

# 6. AMSI log events
Write-Output "`n[AMSI_EVENTS]"
try {
    $amsiEvents = Get-WinEvent -ProviderName "Microsoft-Antimalware-Scan-Interface" -MaxEvents 20 -ErrorAction Stop
    foreach ($a in $amsiEvents) {
        $timeStr = $a.TimeCreated.ToString("HH:mm:ss")
        Write-Output "  [$timeStr] ID=$($a.Id) $($a.Message.Substring(0, [Math]::Min(200, $a.Message.Length)))"
    }
} catch { Write-Output "  AMSI events: $_" }

# 7. Defender exclusions (check if any exist that help us)
Write-Output "`n[DEFENDER_EXCLUSIONS]"
try {
    $prefs = Get-MpPreference -ErrorAction Stop
    Write-Output "  ExclusionPath: $($prefs.ExclusionPath -join ', ')"
    Write-Output "  ExclusionProcess: $($prefs.ExclusionProcess -join ', ')"
    Write-Output "  ExclusionExtension: $($prefs.ExclusionExtension -join ', ')"
    Write-Output "  RealTimeProtection: $($prefs.DisableRealtimeMonitoring)"
    Write-Output "  BehaviorMonitoring: $($prefs.DisableBehaviorMonitoring)"
    Write-Output "  IOAVProtection: $($prefs.DisableIOAVProtection)"
    Write-Output "  ScriptScanning: $($prefs.DisableScriptScanning)"
} catch { Write-Output "  ERROR: $_" }

# 8. Defender scan status
Write-Output "`n[DEFENDER_STATUS]"
try {
    $status = Get-MpComputerStatus -ErrorAction Stop
    Write-Output "  AMRunning: $($status.AMRunning)"
    Write-Output "  AntispywareEnabled: $($status.AntispywareEnabled)"
    Write-Output "  AntivirusEnabled: $($status.AntivirusEnabled)"
    Write-Output "  BehaviorMonitorEnabled: $($status.BehaviorMonitorEnabled)"
    Write-Output "  IoavProtectionEnabled: $($status.IoavProtectionEnabled)"
    Write-Output "  NISEnabled: $($status.NISEnabled)"
    Write-Output "  OnAccessProtectionEnabled: $($status.OnAccessProtectionEnabled)"
    Write-Output "  RealTimeProtectionEnabled: $($status.RealTimeProtectionEnabled)"
    Write-Output "  TamperProtectionSource: $($status.TamperProtectionSource)"
    Write-Output "  IsTamperProtected: $($status.IsTamperProtected)"
    Write-Output "  AMEngineVersion: $($status.AMEngineVersion)"
    Write-Output "  AMProductVersion: $($status.AMProductVersion)"
} catch { Write-Output "  ERROR: $_" }

# 9. Recent Defender detection history
Write-Output "`n[THREAT_HISTORY]"
try {
    $history = Get-MpThreatDetection -ErrorAction Stop | Select-Object -First 10
    foreach ($h in $history) {
        Write-Output "  ThreatID=$($h.ThreatID) Initial=$($h.InitialDetectionTime) Status=$($h.ThreatStatusID) Process=$($h.ProcessName)"
        Write-Output "    Resources: $($h.Resources -join '; ')"
    }
} catch { Write-Output "  ERROR: $_" }

# 10. Live Response specific - what's in our execution dirs
Write-Output "`n[LR_EXECUTION_DIRS]"
$dirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "$env:SystemRoot\Temp"
)
foreach ($d in $dirs) {
    if (Test-Path $d) {
        $files = Get-ChildItem $d -ErrorAction SilentlyContinue
        Write-Output "  [$d] Files=$($files.Count)"
        foreach ($f in $files | Sort-Object LastWriteTime -Descending | Select-Object -First 10) {
            Write-Output "    $($f.Name) ($($f.Length)b) Modified=$($f.LastWriteTime.ToString('HH:mm:ss'))"
        }
    }
}

Write-Output "`n=== EVENTS_DONE ==="
