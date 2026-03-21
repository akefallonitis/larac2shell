# ====================================================================
#     MULTI-MACHINE VERIFICATION: Test Add-Type BARE across OS versions
#     Runs TEST 1 (no transcript, no env sanitize) on multiple machines
# ====================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  MULTI-MACHINE BARE TEST: Add-Type across OS versions" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# Auth
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "Token OK" -ForegroundColor Green

$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# Target machines - diverse OS versions, all Active
$targets = @(
    @{ Name = "blackhat";               OS = "Windows11";          Id = "e0d53a7597eb5d4ef6193a76076064e3c45c409e" },
    @{ Name = "ws7";                     OS = "Windows11";          Id = "085f2b7d76f09b85d7efd40d7ae9ea834c6db72d" },
    @{ Name = "desktop-042f8o7";         OS = "Windows10";          Id = "2fcaa9c19c88613a31e818ae991d0f92a9f1e2ca" },
    @{ Name = "adm-wp-win10.testador";   OS = "Windows10";          Id = "e46b9898576d2ef3738e2947cad981c8b4dda364" },
    @{ Name = "desktop-tgjjl6e";         OS = "Windows10";          Id = "1662d9c796cf643de8e5cadeb159b9b387b42f2f" },
    @{ Name = "dc1-ballpit.ballpit.int"; OS = "WindowsServer2022";  Id = "b8058de6ccdba92f6c2f186c8bb28ce48b19604d" },
    @{ Name = "dc1-jay.jay.lan";         OS = "WindowsServer2022";  Id = "6850df33a9d29e0109b908fa60f4b434ad12d440" },
    @{ Name = "app1.ballpit.int";        OS = "WindowsServer2022";  Id = "e099ee93f75ad4f6fa8139fd9090d2f34aadecfa" },
    @{ Name = "dc01.hatchery.local";     OS = "WindowsServer2019";  Id = "cd724bdb3f547d0681e9f0d4295fd05411e5755a" },
    @{ Name = "dc01-srv-2019.testador";  OS = "WindowsServer2019";  Id = "0513220ca287b6628ef5a105f37dd15adf098eee" }
)

# The bare test script — no transcript, no env sanitize
$testScript = @'
$ErrorActionPreference = 'Continue'
Write-Output "=== BARE VERIFICATION ==="
Write-Output "Host: $env:COMPUTERNAME"
Write-Output "User: $(whoami)"
Write-Output "PID: $PID"
Write-Output "OS: $((Get-WmiObject Win32_OperatingSystem).Caption)"
Write-Output "OSBuild: $((Get-WmiObject Win32_OperatingSystem).BuildNumber)"
Write-Output "PSVersion: $($PSVersionTable.PSVersion)"
Write-Output ""
Write-Output "LanguageMode: $($ExecutionContext.SessionState.LanguageMode)"
$lp = [Environment]::GetEnvironmentVariable('__PSLockdownPolicy')
if ($lp) { Write-Output "LockdownPolicy: $lp" } else { Write-Output "LockdownPolicy: NOT_SET" }
Write-Output ""
Write-Output "[ADD-TYPE]"
try {
    $guid = [Guid]::NewGuid().ToString('N').Substring(0,8)
    $cs = "using System; public class T$guid { public static string Go() { return `"OK`"; } }"
    Add-Type -TypeDefinition $cs -Language CSharp
    $r = Invoke-Expression "[T$guid]::Go()"
    Write-Output "  Result: $r"
    Write-Output "  AddType: SUCCESS"
} catch {
    Write-Output "  Error: $_"
    Write-Output "  AddType: FAILED"
}
Write-Output ""
Write-Output "[P/INVOKE]"
try {
    $guid2 = [Guid]::NewGuid().ToString('N').Substring(0,8)
    $cs2 = "using System; using System.Runtime.InteropServices; public class N$guid2 { [DllImport(`"kernel32.dll`")] public static extern uint GetCurrentProcessId(); }"
    Add-Type -TypeDefinition $cs2 -Language CSharp
    $pid2 = Invoke-Expression "[N$guid2]::GetCurrentProcessId()"
    Write-Output "  PID: $pid2"
    Write-Output "  PInvoke: SUCCESS"
} catch {
    Write-Output "  Error: $_"
    Write-Output "  PInvoke: FAILED"
}
Write-Output ""
Write-Output "[PRIVILEGES]"
$privs = whoami /priv 2>&1 | Select-String "SeDebugPrivilege|SeTcbPrivilege|SeImpersonatePrivilege"
foreach ($p in $privs) { Write-Output "  $p" }
Write-Output ""
Write-Output "=== DONE ==="
'@

# Upload test script once
$scriptFile = "verify_bare_multi.ps1"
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

    # Check for active sessions first
    $actionId = $null
    try {
        $cmdObj = @{
            Commands = @(@{ type = "RunScript"; params = @(@{ key = "ScriptName"; value = $scriptFile }) })
            Comment = "bare verify"
        }
        $execBody = $cmdObj | ConvertTo-Json -Depth 5
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$($target.Id)/runliveresponse" -Headers $jsonH -Method POST -Body $execBody
        $actionId = $resp.id
        Write-Host "  Action: $actionId" -ForegroundColor Gray
    } catch {
        $errMsg = "$_"
        if ($errMsg -match "ActiveRequestAlreadyExists") {
            Write-Host "  SKIPPED: Active session exists" -ForegroundColor Yellow
            $allResults += @{ Name = $target.Name; OS = $target.OS; Status = "SKIPPED (active session)"; LangMode = "-"; AddType = "-"; PInvoke = "-" }
            continue
        }
        Write-Host "  FAILED: $errMsg" -ForegroundColor Red
        $allResults += @{ Name = $target.Name; OS = $target.OS; Status = "EXEC_FAILED"; LangMode = "-"; AddType = "-"; PInvoke = "-" }
        continue
    }

    # Wait for result
    $succeeded = $false
    for ($i = 1; $i -le 30; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers $authH -Method GET
            if ($status.status -eq "Succeeded") { $succeeded = $true; break }
            elseif ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
                Write-Host "  Status: $($status.status)" -ForegroundColor Red
                break
            }
        } catch {}
        $elapsed = $i * 3
        if (($i % 8) -eq 0) { Write-Host "  Waiting... ${elapsed}s" -ForegroundColor Gray }
    }

    if (-not $succeeded) {
        Write-Host "  TIMEOUT or FAILED" -ForegroundColor Red
        $allResults += @{ Name = $target.Name; OS = $target.OS; Status = "TIMEOUT"; LangMode = "-"; AddType = "-"; PInvoke = "-" }
        Start-Sleep -Seconds 5
        continue
    }

    # Get output
    $output = ""
    try {
        $dlUrl = "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)"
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

    # Parse results
    $langMode = "?"
    if ($output -match "LanguageMode:\s+(\S+)") { $langMode = $Matches[1] }
    $addTypeOk = if ($output -match "AddType:\s+SUCCESS") { "YES" } else { "NO" }
    $pinvokeOk = if ($output -match "PInvoke:\s+SUCCESS") { "YES" } else { "NO" }
    $osInfo = "?"
    if ($output -match "OSBuild:\s+(\d+)") { $osInfo = $Matches[1] }
    $lockdown = "?"
    if ($output -match "LockdownPolicy:\s+(\S+)") { $lockdown = $Matches[1] }

    $statusText = if ($addTypeOk -eq "YES" -and $pinvokeOk -eq "YES") { "ALL PASSED" } elseif ($addTypeOk -eq "YES") { "PARTIAL" } else { "FAILED" }
    $color = if ($statusText -eq "ALL PASSED") { "Green" } elseif ($statusText -eq "PARTIAL") { "Yellow" } else { "Red" }

    Write-Host "  Language: $langMode | Lockdown: $lockdown | AddType: $addTypeOk | PInvoke: $pinvokeOk | Build: $osInfo" -ForegroundColor $color

    # Show privileges if present
    $privLines = ($output -split "`n") | Where-Object { $_ -match "SeDebug|SeTcb|SeImpersonate" }
    foreach ($pl in $privLines) { Write-Host "  $($pl.Trim())" -ForegroundColor Gray }

    $allResults += @{ Name = $target.Name; OS = $target.OS; Status = $statusText; LangMode = $langMode; AddType = $addTypeOk; PInvoke = $pinvokeOk; Build = $osInfo; Lockdown = $lockdown }

    # Brief delay between machines
    Start-Sleep -Seconds 5
}

# Cleanup
try {
    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$scriptFile" -Headers $authH -Method DELETE -ErrorAction SilentlyContinue | Out-Null
} catch {}

# ====================================================================
# FINAL SUMMARY TABLE
# ====================================================================
Write-Host ""
Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host "  MULTI-MACHINE RESULTS (BARE TEST - no transcript, no env clean)" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
Write-Host ""
Write-Host ("{0,-28} {1,-22} {2,-8} {3,-14} {4,-10} {5,-10} {6,-12}" -f "MACHINE","OS","BUILD","LANG MODE","ADD-TYPE","P/INVOKE","STATUS")
Write-Host ("{0,-28} {1,-22} {2,-8} {3,-14} {4,-10} {5,-10} {6,-12}" -f "-------","--","-----","---------","--------","--------","------")

foreach ($r in $allResults) {
    $build = if ($r.Build) { $r.Build } else { "-" }
    $color = if ($r.Status -eq "ALL PASSED") { "Green" } elseif ($r.Status -match "SKIP|TIMEOUT") { "Yellow" } else { "Red" }
    Write-Host ("{0,-28} {1,-22} {2,-8} {3,-14} {4,-10} {5,-10} {6,-12}" -f $r.Name,$r.OS,$build,$r.LangMode,$r.AddType,$r.PInvoke,$r.Status) -ForegroundColor $color
}

# Count
$passed = ($allResults | Where-Object { $_.Status -eq "ALL PASSED" }).Count
$failed = ($allResults | Where-Object { $_.Status -eq "FAILED" }).Count
$other = ($allResults | Where-Object { $_.Status -ne "ALL PASSED" -and $_.Status -ne "FAILED" }).Count

Write-Host ""
Write-Host "  PASSED: $passed | FAILED: $failed | SKIPPED/OTHER: $other" -ForegroundColor Cyan
Write-Host ""

if ($failed -eq 0 -and $passed -gt 0) {
    Write-Host "  CONCLUSION: Add-Type works BARE on ALL tested machines." -ForegroundColor Green
    Write-Host "  No transcript bypass or env sanitization needed." -ForegroundColor Green
} elseif ($failed -gt 0) {
    Write-Host "  CONCLUSION: Add-Type FAILS on some machines!" -ForegroundColor Red
    Write-Host "  Further investigation needed on failed machines." -ForegroundColor Red
}
Write-Host "================================================================" -ForegroundColor Cyan
