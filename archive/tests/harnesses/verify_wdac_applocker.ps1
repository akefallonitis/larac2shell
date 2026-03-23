# ====================================================================
#     CHECK WDAC / AppLocker / CLM ENFORCEMENT SOURCE
#     Determines WHY our machines run FullLanguage in LR
#     vs. Jay Kerai's machines which ran ConstrainedLanguage
# ====================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  WDAC / AppLocker / CLM SOURCE CHECK" -ForegroundColor Cyan
Write-Host "  Why do our machines run FullLanguage in LR?" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# Auth
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "Token OK" -ForegroundColor Green

$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# Build test script that checks WDAC, AppLocker, and CLM enforcement sources
$lines = @()
$lines += '$ErrorActionPreference = "Continue"'
$lines += 'Write-Output "=== WDAC / APPLOCKER / CLM SOURCE CHECK ==="'
$lines += 'Write-Output "Host: $env:COMPUTERNAME"'
$lines += 'Write-Output "User: $(whoami)"'
$lines += 'Write-Output "OS: $((Get-WmiObject Win32_OperatingSystem).Caption)"'
$lines += 'Write-Output "Build: $((Get-WmiObject Win32_OperatingSystem).BuildNumber)"'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 1. Current Language Mode'
$lines += 'Write-Output "[LANGUAGE MODE]"'
$lines += 'Write-Output "  Mode: $($ExecutionContext.SessionState.LanguageMode)"'
$lines += '$lp = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy")'
$lines += 'if ($lp) { Write-Output "  __PSLockdownPolicy: $lp" } else { Write-Output "  __PSLockdownPolicy: NOT_SET" }'
$lines += '$lpMachine = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy", "Machine")'
$lines += 'if ($lpMachine) { Write-Output "  __PSLockdownPolicy (Machine): $lpMachine" } else { Write-Output "  __PSLockdownPolicy (Machine): NOT_SET" }'
$lines += '$lpUser = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy", "User")'
$lines += 'if ($lpUser) { Write-Output "  __PSLockdownPolicy (User): $lpUser" } else { Write-Output "  __PSLockdownPolicy (User): NOT_SET" }'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 2. WDAC (Windows Defender Application Control) / Device Guard'
$lines += 'Write-Output "[WDAC / DEVICE GUARD]"'
$lines += 'try {'
$lines += '    $dg = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace root\Microsoft\Windows\DeviceGuard -ErrorAction Stop'
$lines += '    Write-Output "  SecurityServicesConfigured: $($dg.SecurityServicesConfigured -join '','')"'
$lines += '    Write-Output "  SecurityServicesRunning: $($dg.SecurityServicesRunning -join '','')"'
$lines += '    Write-Output "  CodeIntegrityPolicyEnforcementStatus: $($dg.CodeIntegrityPolicyEnforcementStatus)"'
$lines += '    Write-Output "  UsermodeCodeIntegrityPolicyEnforcementStatus: $($dg.UsermodeCodeIntegrityPolicyEnforcementStatus)"'
$lines += '    # 0=Off, 1=Audit, 2=Enforced'
$lines += '    $ciStatus = $dg.CodeIntegrityPolicyEnforcementStatus'
$lines += '    if ($ciStatus -eq 0) { Write-Output "  WDAC_STATUS: OFF" }'
$lines += '    elseif ($ciStatus -eq 1) { Write-Output "  WDAC_STATUS: AUDIT_MODE" }'
$lines += '    elseif ($ciStatus -eq 2) { Write-Output "  WDAC_STATUS: ENFORCED" }'
$lines += '    else { Write-Output "  WDAC_STATUS: UNKNOWN ($ciStatus)" }'
$lines += '} catch {'
$lines += '    Write-Output "  DeviceGuard WMI: NOT_AVAILABLE ($_)"'
$lines += '    Write-Output "  WDAC_STATUS: NOT_AVAILABLE"'
$lines += '}'
$lines += ''
$lines += '# Check for WDAC policy files'
$lines += 'Write-Output ""'
$lines += 'Write-Output "[WDAC POLICY FILES]"'
$lines += '$wdacPaths = @('
$lines += '    "$env:windir\System32\CodeIntegrity\SIPolicy.p7b",'
$lines += '    "$env:windir\System32\CodeIntegrity\CIPolicies\Active"'
$lines += ')'
$lines += 'foreach ($p in $wdacPaths) {'
$lines += '    if (Test-Path $p) {'
$lines += '        if ((Get-Item $p).PSIsContainer) {'
$lines += '            $files = Get-ChildItem $p -ErrorAction SilentlyContinue'
$lines += '            Write-Output "  $p : FOUND ($($files.Count) files)"'
$lines += '            foreach ($f in $files) { Write-Output "    - $($f.Name) ($($f.Length) bytes)" }'
$lines += '        } else {'
$lines += '            Write-Output "  $p : FOUND ($((Get-Item $p).Length) bytes)"'
$lines += '        }'
$lines += '    } else {'
$lines += '        Write-Output "  $p : NOT_FOUND"'
$lines += '    }'
$lines += '}'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 3. AppLocker'
$lines += 'Write-Output "[APPLOCKER]"'
$lines += 'try {'
$lines += '    $alSvc = Get-Service AppIDSvc -ErrorAction Stop'
$lines += '    Write-Output "  AppIDSvc Status: $($alSvc.Status)"'
$lines += '    Write-Output "  AppIDSvc StartType: $($alSvc.StartType)"'
$lines += '} catch {'
$lines += '    Write-Output "  AppIDSvc: NOT_FOUND"'
$lines += '}'
$lines += ''
$lines += 'try {'
$lines += '    $alPolicy = Get-AppLockerPolicy -Effective -ErrorAction Stop'
$lines += '    $rules = $alPolicy.RuleCollections'
$lines += '    $totalRules = 0'
$lines += '    foreach ($rc in $rules) { $totalRules += $rc.Count }'
$lines += '    Write-Output "  AppLocker Rules: $totalRules total"'
$lines += '    foreach ($rc in $rules) {'
$lines += '        if ($rc.Count -gt 0) {'
$lines += '            Write-Output "    $($rc.RuleCollectionType): $($rc.Count) rules"'
$lines += '        }'
$lines += '    }'
$lines += '    if ($totalRules -eq 0) {'
$lines += '        Write-Output "  APPLOCKER_STATUS: NO_RULES (effectively OFF)"'
$lines += '    } else {'
$lines += '        Write-Output "  APPLOCKER_STATUS: ACTIVE ($totalRules rules)"'
$lines += '    }'
$lines += '} catch {'
$lines += '    Write-Output "  AppLocker Policy: NOT_CONFIGURED ($_)"'
$lines += '    Write-Output "  APPLOCKER_STATUS: NOT_CONFIGURED"'
$lines += '}'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 4. Check registry for Script enforcement'
$lines += 'Write-Output "[REGISTRY - SCRIPT ENFORCEMENT]"'
$lines += 'try {'
$lines += '    $srp = Get-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2\Script" -ErrorAction Stop'
$lines += '    Write-Output "  SrpV2\Script: FOUND"'
$lines += '    Write-Output "  EnforcementMode: $($srp.EnforcementMode)"'
$lines += '} catch {'
$lines += '    Write-Output "  SrpV2\Script: NOT_CONFIGURED"'
$lines += '}'
$lines += ''
$lines += 'try {'
$lines += '    $wdacReg = Get-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceGuard" -ErrorAction Stop'
$lines += '    Write-Output "  DeviceGuard Policy:"'
$lines += '    Write-Output "    EnableVirtualizationBasedSecurity: $($wdacReg.EnableVirtualizationBasedSecurity)"'
$lines += '    Write-Output "    HypervisorEnforcedCodeIntegrity: $($wdacReg.HypervisorEnforcedCodeIntegrity)"'
$lines += '} catch {'
$lines += '    Write-Output "  DeviceGuard Policy: NOT_CONFIGURED"'
$lines += '}'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 5. Check MDE/Sense config'
$lines += 'Write-Output "[MDE / SENSE CONFIG]"'
$lines += 'try {'
$lines += '    $senseReg = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection" -ErrorAction Stop'
$lines += '    Write-Output "  ATP SenseId: $($senseReg.senseId)"'
$lines += '    Write-Output "  ATP OrgId: $($senseReg.OrgId)"'
$lines += '} catch {'
$lines += '    Write-Output "  ATP Registry: NOT_FOUND"'
$lines += '}'
$lines += ''
$lines += '# Check Sense process'
$lines += 'try {'
$lines += '    $sense = Get-Process MsSense -ErrorAction Stop'
$lines += '    Write-Output "  MsSense PID: $($sense.Id)"'
$lines += '    $senseIR = Get-Process SenseIR -ErrorAction SilentlyContinue'
$lines += '    if ($senseIR) { Write-Output "  SenseIR PID: $($senseIR.Id)" } else { Write-Output "  SenseIR: NOT_RUNNING" }'
$lines += '} catch {'
$lines += '    Write-Output "  MsSense: NOT_RUNNING"'
$lines += '}'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 6. Check if LR explicitly sets CLM'
$lines += 'Write-Output "[LR PROCESS CHAIN]"'
$lines += '$myPid = $PID'
$lines += 'Write-Output "  Current PID: $myPid"'
$lines += 'try {'
$lines += '    $proc = Get-WmiObject Win32_Process -Filter "ProcessId=$myPid"'
$lines += '    Write-Output "  Current: $($proc.Name) (PID $myPid)"'
$lines += '    $parentPid = $proc.ParentProcessId'
$lines += '    $parent = Get-WmiObject Win32_Process -Filter "ProcessId=$parentPid"'
$lines += '    Write-Output "  Parent:  $($parent.Name) (PID $parentPid)"'
$lines += '    if ($parent.CommandLine) { Write-Output "  Parent CmdLine: $($parent.CommandLine.Substring(0, [Math]::Min(500, $parent.CommandLine.Length)))" }'
$lines += '    $gpPid = $parent.ParentProcessId'
$lines += '    $gp = Get-WmiObject Win32_Process -Filter "ProcessId=$gpPid"'
$lines += '    if ($gp) {'
$lines += '        Write-Output "  GParent: $($gp.Name) (PID $gpPid)"'
$lines += '        if ($gp.CommandLine) { Write-Output "  GP CmdLine: $($gp.CommandLine.Substring(0, [Math]::Min(300, $gp.CommandLine.Length)))" }'
$lines += '    }'
$lines += '} catch {'
$lines += '    Write-Output "  Process chain error: $_"'
$lines += '}'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# 7. Check MDE version'
$lines += 'Write-Output "[MDE VERSION]"'
$lines += 'try {'
$lines += '    $sensePath = (Get-Process MsSense -ErrorAction Stop).Path'
$lines += '    $ver = (Get-Item $sensePath).VersionInfo'
$lines += '    Write-Output "  MsSense Version: $($ver.FileVersion)"'
$lines += '    Write-Output "  Product Version: $($ver.ProductVersion)"'
$lines += '} catch {'
$lines += '    Write-Output "  MsSense version: UNKNOWN"'
$lines += '}'
$lines += 'try {'
$lines += '    $senseIRPath = (Get-Process SenseIR -ErrorAction SilentlyContinue).Path'
$lines += '    if ($senseIRPath) {'
$lines += '        $ver2 = (Get-Item $senseIRPath).VersionInfo'
$lines += '        Write-Output "  SenseIR Version: $($ver2.FileVersion)"'
$lines += '    }'
$lines += '} catch {}'
$lines += ''
$lines += '# Check platform update version from registry'
$lines += 'try {'
$lines += '    $platReg = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Status" -ErrorAction Stop'
$lines += '    Write-Output "  OnboardingState: $($platReg.OnboardingState)"'
$lines += '    Write-Output "  LastConnected: $($platReg.LastConnected)"'
$lines += '} catch {}'
$lines += 'Write-Output ""'
$lines += 'Write-Output "=== DONE ==="'

$testScript = $lines -join "`r`n"

# Target machines - mix of OS versions
$targets = @(
    @{ Name = "blackhat";               OS = "Windows11";          Id = "e0d53a7597eb5d4ef6193a76076064e3c45c409e" },
    @{ Name = "ws7";                     OS = "Windows11";          Id = "085f2b7d76f09b85d7efd40d7ae9ea834c6db72d" },
    @{ Name = "dc1-ballpit.ballpit.int"; OS = "WindowsServer2022";  Id = "b8058de6ccdba92f6c2f186c8bb28ce48b19604d" },
    @{ Name = "dc01.hatchery.local";     OS = "WindowsServer2019";  Id = "cd724bdb3f547d0681e9f0d4295fd05411e5755a" }
)

# Upload test script
$scriptFile = "verify_wdac_check.ps1"
Write-Host "`n[UPLOAD] Uploading test script..." -ForegroundColor Yellow
$tempFile = [System.IO.Path]::GetTempFileName()
Set-Content -Path $tempFile -Value $testScript -Encoding UTF8

$uploaded = $false
try {
    $boundary = [System.Guid]::NewGuid().ToString()
    $LF = "`r`n"
    $fileBytes = [System.IO.File]::ReadAllBytes($tempFile)
    $fileEnc = [System.Text.Encoding]::GetEncoding('ISO-8859-1').GetString($fileBytes)
    $bodyLines = @("--$boundary",'Content-Disposition: form-data; name="HasParameters"',"",'false',"--$boundary",'Content-Disposition: form-data; name="OverrideIfExists"',"",'true',"--$boundary","Content-Disposition: form-data; name=`"file`"; filename=`"$scriptFile`"","Content-Type: application/octet-stream","",$fileEnc,"--$boundary--")
    $body = $bodyLines -join $LF
    $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Method Post -Headers $authH -ContentType "multipart/form-data; boundary=$boundary" -Body $body -UseBasicParsing -ErrorAction Stop
    if ($resp.Content -match '"sha256"') { $uploaded = $true }
} catch {
    Write-Host "  PS upload failed, trying curl..." -ForegroundColor Gray
}
if (-not $uploaded) {
    $curlArgs = @('-sS','-w',"`n%{http_code}",'-X','POST','-H',"Authorization: Bearer $token",'-F','HasParameters=false','-F','OverrideIfExists=true','-F',"file=@$tempFile;filename=$scriptFile",'https://api.securitycenter.microsoft.com/api/libraryfiles')
    $curlOut = & curl.exe @curlArgs 2>&1
    $curlStr = $curlOut -join "`n"
    if ($curlStr -match '"sha256"') { $uploaded = $true }
}
Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
if ($uploaded) { Write-Host "  Uploaded: $scriptFile" -ForegroundColor Green }
else { Write-Host "  UPLOAD FAILED!" -ForegroundColor Red; exit 1 }

# Run on each machine
$allResults = @()

foreach ($target in $targets) {
    Write-Host ""
    Write-Host "--------------------------------------------------------" -ForegroundColor Yellow
    Write-Host "  $($target.Name) ($($target.OS))" -ForegroundColor Yellow
    Write-Host "--------------------------------------------------------" -ForegroundColor Yellow

    $actionId = $null
    try {
        $cmdObj = @{
            Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = $scriptFile }) })
            Comment = "wdac check"
        }
        $execBody = $cmdObj | ConvertTo-Json -Depth 5
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$($target.Id)/runliveresponse" -Headers $jsonH -Method POST -Body $execBody
        $actionId = $resp.id
        Write-Host "  Action: $actionId" -ForegroundColor Gray
    } catch {
        $errMsg = "$_"
        if ($errMsg -match "ActiveRequestAlreadyExists") {
            Write-Host "  SKIPPED: Active session exists" -ForegroundColor Yellow
            $allResults += @{ Name = $target.Name; OS = $target.OS; Output = "SKIPPED" }
            continue
        }
        Write-Host "  FAILED: $errMsg" -ForegroundColor Red
        $allResults += @{ Name = $target.Name; OS = $target.OS; Output = "EXEC_FAILED: $errMsg" }
        continue
    }

    # Wait for result
    $succeeded = $false
    for ($i = 1; $i -le 40; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $authH -Method GET
            if ($status.status -eq "Succeeded") { $succeeded = $true; break }
            elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
                Write-Host "  Status: $($status.status)" -ForegroundColor Red
                break
            }
        } catch {}
        $elapsed = $i * 3
        if (($i % 10) -eq 0) { Write-Host "  Waiting... ${elapsed}s" -ForegroundColor Gray }
    }

    if (-not $succeeded) {
        Write-Host "  TIMEOUT or FAILED" -ForegroundColor Red
        $allResults += @{ Name = $target.Name; OS = $target.OS; Output = "TIMEOUT" }
        Start-Sleep -Seconds 5
        continue
    }

    # Get output
    $output = ""
    try {
        $dlUrl = "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=0)"
        $dlResp = Invoke-RestMethod -Uri $dlUrl -Headers $authH -Method GET
        if ($dlResp.value) {
            $content = Invoke-WebRequest -Uri $dlResp.value -UseBasicParsing
            $text = [System.Text.Encoding]::UTF8.GetString($content.Content)
            try {
                $json = $text | ConvertFrom-Json
                $output = $json.script_output
            } catch {
                $output = $text
            }
        }
    } catch {
        $output = "DOWNLOAD_FAILED: $_"
    }

    Write-Host ""
    Write-Host $output -ForegroundColor White
    $allResults += @{ Name = $target.Name; OS = $target.OS; Output = $output }

    Start-Sleep -Seconds 5
}

# Cleanup
try {
    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$scriptFile" -Headers $authH -Method DELETE -ErrorAction SilentlyContinue | Out-Null
} catch {}

# Summary
Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  ANALYSIS SUMMARY" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green

foreach ($r in $allResults) {
    Write-Host ""
    Write-Host "--- $($r.Name) ($($r.OS)) ---" -ForegroundColor Cyan

    $out = $r.Output

    # Extract key fields
    $wdacStatus = "?"
    if ($out -match "WDAC_STATUS:\s+(\S+.*)") { $wdacStatus = $Matches[1].Trim() }
    $applockerStatus = "?"
    if ($out -match "APPLOCKER_STATUS:\s+(\S+.*)") { $applockerStatus = $Matches[1].Trim() }
    $langMode = "?"
    if ($out -match "Mode:\s+(\S+)") { $langMode = $Matches[1] }
    $lockdown = "?"
    if ($out -match "__PSLockdownPolicy:\s+(\S+)") { $lockdown = $Matches[1] }
    $mdeVer = "?"
    if ($out -match "MsSense Version:\s+(.+)") { $mdeVer = $Matches[1].Trim() }

    Write-Host "  Language Mode:  $langMode"
    Write-Host "  LockdownPolicy: $lockdown"
    Write-Host "  WDAC:           $wdacStatus"
    Write-Host "  AppLocker:      $applockerStatus"
    Write-Host "  MDE Version:    $mdeVer"
}

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  CONCLUSION" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "  If WDAC=OFF and AppLocker=NOT_CONFIGURED on ALL machines:" -ForegroundColor White
Write-Host "    -> FullLanguage is expected because NO policy enforces CLM" -ForegroundColor Green
Write-Host "    -> Jay Kerai's CLM was from HIS org's WDAC/AppLocker, not LR itself" -ForegroundColor Green
Write-Host "    -> Microsoft did NOT 'silent patch' anything" -ForegroundColor Green
Write-Host ""
Write-Host "  If WDAC=ENFORCED or AppLocker=ACTIVE on any machine:" -ForegroundColor White
Write-Host "    -> That machine SHOULD show ConstrainedLanguage" -ForegroundColor Yellow
Write-Host "    -> If it shows FullLanguage anyway, THAT would be a silent change" -ForegroundColor Yellow
Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
