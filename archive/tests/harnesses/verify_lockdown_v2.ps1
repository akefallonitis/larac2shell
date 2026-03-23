# ====================================================================
#     TEST: __PSLockdownPolicy CLM enforcement + bypass (v2)
# ====================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$MachineId = "e0d53a7597eb5d4ef6193a76076064e3c45c409e"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Write-Host "`n=== LOCKDOWN POLICY CLM TEST v2 ===" -ForegroundColor Cyan

$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = 'grant_type=client_credentials' + '&client_id=' + $AppId + '&client_secret=' + $escapedSecret + '&resource=https://api.securitycenter.microsoft.com'
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
Write-Host "Token OK" -ForegroundColor Green
$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }

# Cancel active sessions
try {
    $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$MachineId' and status eq 'Pending' and type eq 'LiveResponse'" -Headers $authH -Method GET
    foreach ($a in $actions.value) { $cb=@{Comment="cleanup"}|ConvertTo-Json; Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($a.id)/cancel" -Headers $jsonH -Method POST -Body $cb -ErrorAction SilentlyContinue | Out-Null; Write-Host "Cancelled $($a.id)" -ForegroundColor Gray }
} catch {}
Start-Sleep -Seconds 5

function Upload-Script { param([string]$T,[string]$C,[string]$F)
    $tf=[IO.Path]::GetTempFileName();Set-Content -Path $tf -Value $C -Encoding UTF8;$ok=$false
    try{$b=[Guid]::NewGuid().ToString();$L="`r`n";$fb=[IO.File]::ReadAllBytes($tf);$fe=[Text.Encoding]::GetEncoding('ISO-8859-1').GetString($fb);$bl=@("--$b",'Content-Disposition: form-data; name="HasParameters"',"",'false',"--$b",'Content-Disposition: form-data; name="OverrideIfExists"',"",'true',"--$b","Content-Disposition: form-data; name=`"file`"; filename=`"$F`"","Content-Type: application/octet-stream","",$fe,"--$b--");$r=Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Method Post -Headers @{Authorization="Bearer $T"} -ContentType "multipart/form-data; boundary=$b" -Body ($bl -join $L) -UseBasicParsing -ErrorAction Stop;if($r.Content -match '"sha256"'){$ok=$true}}catch{}
    if(-not $ok){$ca=@('-sS','-w',"`n%{http_code}",'-X','POST','-H',"Authorization: Bearer $T",'-F','HasParameters=false','-F','OverrideIfExists=true','-F',"file=@$tf;filename=$F",'https://api.securitycenter.microsoft.com/api/libraryfiles');$co=& curl.exe @ca 2>&1;if(($co -join "`n") -match '"sha256"'){$ok=$true}}
    Remove-Item $tf -Force -ErrorAction SilentlyContinue;return $ok
}

function Run-Get { param([string]$T,[string]$M,[string]$F,[hashtable]$H)
    $body=(@{Commands=@(@{type="RunScript";params=@(@{key="ScriptName";value=$F})});Comment="clm"}|ConvertTo-Json -Depth 5)
    try{$r=Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$M/runliveresponse" -Headers $H -Method POST -Body $body;$aid=$r.id;Write-Host "  Action: $aid" -ForegroundColor Gray}catch{Write-Host "  EXEC FAILED: $_" -ForegroundColor Red;try{$sr=New-Object IO.StreamReader($_.Exception.Response.GetResponseStream());Write-Host "  $($sr.ReadToEnd())" -ForegroundColor Red}catch{};return $null}
    for($i=1;$i-le40;$i++){Start-Sleep -Seconds 3;try{$s=Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$aid" -Headers @{"Authorization"="Bearer $T"} -Method GET;if($s.status -eq "Succeeded"){Write-Host "  OK" -ForegroundColor Green;break};if($s.status -eq "Failed" -or $s.status -eq "Cancelled"){Write-Host "  $($s.status)" -ForegroundColor Red;return $null}}catch{};if(($i%8)-eq 0){$el=$i*3;Write-Host "  ${el}s..." -ForegroundColor Gray}}
    try{$dl=Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$aid/GetLiveResponseResultDownloadLink(index=0)" -Headers @{"Authorization"="Bearer $T"} -Method GET;if($dl.value){$c=Invoke-WebRequest -Uri $dl.value -UseBasicParsing;$t=[Text.Encoding]::UTF8.GetString($c.Content);try{$j=$t|ConvertFrom-Json;return $j.script_output}catch{return $t}}}catch{};return "NO_RESULT"
}

# Build test script using string concatenation (no nested here-strings)
$lines = @()
$lines += '$ErrorActionPreference = "Continue"'
$lines += '$tempDir = $env:TEMP'
$lines += ''
$lines += 'Write-Output "============================================================"'
$lines += 'Write-Output "  __PSLockdownPolicy COMPREHENSIVE TEST v2"'
$lines += 'Write-Output "============================================================"'
$lines += 'Write-Output "Host: $env:COMPUTERNAME"'
$lines += 'Write-Output "User: $(whoami)"'
$lines += 'Write-Output "PID: $PID"'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 1: Baseline ==='
$lines += 'Write-Output "=== PHASE 1: BASELINE ==="'
$lines += 'Write-Output "  LanguageMode: $($ExecutionContext.SessionState.LanguageMode)"'
$lines += '$lp1 = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy", "Machine")'
$lines += 'if ($lp1) { Write-Output "  __PSLockdownPolicy (machine): $lp1" } else { Write-Output "  __PSLockdownPolicy (machine): NOT_SET" }'
$lines += 'try {'
$lines += '    Add-Type -TypeDefinition "using System; public class P1 { public static string Go() { return `"OK`"; } }" -Language CSharp'
$lines += '    Write-Output "  Phase1_AddType: SUCCESS"'
$lines += '} catch { Write-Output "  Phase1_AddType: FAILED ($_)" }'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 2: Set __PSLockdownPolicy=4 ==='
$lines += 'Write-Output "=== PHASE 2: SETTING __PSLockdownPolicy=4 (Machine level) ==="'
$lines += '[Environment]::SetEnvironmentVariable("__PSLockdownPolicy", "4", "Machine")'
$lines += 'Write-Output "  Set __PSLockdownPolicy=4 at Machine level"'
$lines += 'Write-Output "  Current session LanguageMode: $($ExecutionContext.SessionState.LanguageMode) (unchanged)"'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 3: Child PS inheriting lockdown ==='
$lines += 'Write-Output "=== PHASE 3: CHILD PS WITH __PSLockdownPolicy=4 ==="'
$lines += '$child3 = @('
$lines += '  "Write-Output `"    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "`$lp = [Environment]::GetEnvironmentVariable(''__PSLockdownPolicy'')",'
$lines += '  "Write-Output `"    __PSLockdownPolicy: `$lp`"",'
$lines += '  "try {",'
$lines += '  "    Add-Type -TypeDefinition ''using System; public class C3 { public static string Go() { return `"OK`"; } }'' -Language CSharp",'
$lines += '  "    Write-Output `"    Child_AddType: SUCCESS`"",'
$lines += '  "} catch {",'
$lines += '  "    Write-Output `"    Child_AddType_Error: `$_`"",'
$lines += '  "    Write-Output `"    Child_AddType: FAILED`"",'
$lines += '  "}",'
$lines += '  "try {",'
$lines += '  "    Add-Type -TypeDefinition ''using System; using System.Runtime.InteropServices; public class CN3 { [DllImport(`"kernel32.dll`")] public static extern uint GetCurrentProcessId(); }'' -Language CSharp",'
$lines += '  "    Write-Output `"    Child_PInvoke: SUCCESS (PID: `$([CN3]::GetCurrentProcessId()))`"",'
$lines += '  "} catch {",'
$lines += '  "    Write-Output `"    Child_PInvoke: FAILED`"",'
$lines += '  "}"'
$lines += ')'
$lines += '$f3 = Join-Path $tempDir "clm_test3.ps1"'
$lines += '$child3 -join "`n" | Set-Content -Path $f3 -Encoding UTF8'
$lines += '$r3 = & powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File $f3 2>&1'
$lines += 'foreach ($l in $r3) { Write-Output $l }'
$lines += 'Remove-Item $f3 -Force -ErrorAction SilentlyContinue'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 4: Child with env sanitization ==='
$lines += 'Write-Output "=== PHASE 4: CHILD WITH ENV SANITIZATION ==="'
$lines += '$child4 = @('
$lines += '  "Write-Output `"    BEFORE: LanguageMode=`$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "Remove-Item env:\__PSLockdownPolicy -Force -ErrorAction SilentlyContinue",'
$lines += '  "Write-Output `"    AFTER remove env: LanguageMode=`$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "try {",'
$lines += '  "    Add-Type -TypeDefinition ''using System; public class C4 { public static string Go() { return `"OK`"; } }'' -Language CSharp",'
$lines += '  "    Write-Output `"    Sanitize_AddType: SUCCESS`"",'
$lines += '  "} catch {",'
$lines += '  "    Write-Output `"    Sanitize_AddType_Error: `$_`"",'
$lines += '  "    Write-Output `"    Sanitize_AddType: FAILED`"",'
$lines += '  "}"'
$lines += ')'
$lines += '$f4 = Join-Path $tempDir "clm_test4.ps1"'
$lines += '$child4 -join "`n" | Set-Content -Path $f4 -Encoding UTF8'
$lines += '$r4 = & powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File $f4 2>&1'
$lines += 'foreach ($l in $r4) { Write-Output $l }'
$lines += 'Remove-Item $f4 -Force -ErrorAction SilentlyContinue'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 5: Child with Transcript in CLM ==='
$lines += 'Write-Output "=== PHASE 5: CHILD WITH TRANSCRIPT (CLM active) ==="'
$lines += '$child5 = @('
$lines += '  "Write-Output `"    BEFORE transcript: LanguageMode=`$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "`$tp = Join-Path `$env:TEMP ''clm_transcript.txt''",'
$lines += '  "Start-Transcript -Path `$tp -Force 2>&1 | Out-Null",'
$lines += '  "Write-Output `"    AFTER Start-Transcript: LanguageMode=`$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "try {",'
$lines += '  "    Add-Type -TypeDefinition ''using System; public class C5 { public static string Go() { return `"OK`"; } }'' -Language CSharp",'
$lines += '  "    Write-Output `"    Transcript_AddType: SUCCESS`"",'
$lines += '  "} catch {",'
$lines += '  "    Write-Output `"    Transcript_AddType_Error: `$_`"",'
$lines += '  "    Write-Output `"    Transcript_AddType: FAILED`"",'
$lines += '  "}",'
$lines += '  "Stop-Transcript 2>&1 | Out-Null",'
$lines += '  "Remove-Item `$tp -Force -ErrorAction SilentlyContinue"'
$lines += ')'
$lines += '$f5 = Join-Path $tempDir "clm_test5.ps1"'
$lines += '$child5 -join "`n" | Set-Content -Path $f5 -Encoding UTF8'
$lines += '$r5 = & powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File $f5 2>&1'
$lines += 'foreach ($l in $r5) { Write-Output $l }'
$lines += 'Remove-Item $f5 -Force -ErrorAction SilentlyContinue'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === CLEANUP ==='
$lines += 'Write-Output "=== CLEANUP ==="'
$lines += '[Environment]::SetEnvironmentVariable("__PSLockdownPolicy", $null, "Machine")'
$lines += '[Environment]::SetEnvironmentVariable("__PSLockdownPolicy", $null, "Process")'
$lines += '$check = [Environment]::GetEnvironmentVariable("__PSLockdownPolicy", "Machine")'
$lines += 'if ($check) { Write-Output "  WARNING: still set: $check" } else { Write-Output "  __PSLockdownPolicy removed" }'
$lines += 'Write-Output ""'
$lines += ''
$lines += '# === PHASE 6: Clean child after removal ==='
$lines += 'Write-Output "=== PHASE 6: CLEAN CHILD (lockdown removed) ==="'
$lines += 'Remove-Item env:\__PSLockdownPolicy -Force -ErrorAction SilentlyContinue'
$lines += '$child6 = @('
$lines += '  "Write-Output `"    LanguageMode: `$(`$ExecutionContext.SessionState.LanguageMode)`"",'
$lines += '  "`$lp = [Environment]::GetEnvironmentVariable(''__PSLockdownPolicy'')",'
$lines += '  "if (`$lp) { Write-Output `"    __PSLockdownPolicy: `$lp`" } else { Write-Output `"    __PSLockdownPolicy: NOT_SET`" }",'
$lines += '  "try {",'
$lines += '  "    Add-Type -TypeDefinition ''using System; public class C6 { public static string Go() { return `"OK`"; } }'' -Language CSharp",'
$lines += '  "    Write-Output `"    Clean_AddType: SUCCESS`"",'
$lines += '  "} catch {",'
$lines += '  "    Write-Output `"    Clean_AddType: FAILED`"",'
$lines += '  "}"'
$lines += ')'
$lines += '$f6 = Join-Path $tempDir "clm_test6.ps1"'
$lines += '$child6 -join "`n" | Set-Content -Path $f6 -Encoding UTF8'
$lines += '$r6 = & powershell.exe -ExecutionPolicy Bypass -NoProfile -NonInteractive -File $f6 2>&1'
$lines += 'foreach ($l in $r6) { Write-Output $l }'
$lines += 'Remove-Item $f6 -Force -ErrorAction SilentlyContinue'
$lines += 'Write-Output ""'
$lines += 'Write-Output "=== COMPLETE ==="'

$testScript = $lines -join "`r`n"

# Upload and run
$scriptFile = "verify_lockdown_v2.ps1"
Write-Host "`n[UPLOAD]" -ForegroundColor Yellow
$uploaded = Upload-Script -T $token -C $testScript -F $scriptFile
if ($uploaded) { Write-Host "  OK" -ForegroundColor Green } else { Write-Host "  FAIL" -ForegroundColor Red; exit 1 }

Write-Host "[EXECUTE on blackhat]" -ForegroundColor Yellow
$output = Run-Get -T $token -M $MachineId -F $scriptFile -H $jsonH

Write-Host "`n================================================================" -ForegroundColor Green
Write-Host "  FULL OUTPUT" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
Write-Host $output -ForegroundColor White

try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/$scriptFile" -Headers $authH -Method DELETE -ErrorAction SilentlyContinue | Out-Null } catch {}

Write-Host "`n================================================================" -ForegroundColor Cyan
Write-Host "  KEY FINDINGS" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan
$phases = @(
    @{L="Phase 1 (baseline)";P="Phase1_AddType:\s+(\S+)"},
    @{L="Phase 3 (CLM child)";P="Child_AddType:\s+(\S+)"},
    @{L="Phase 4 (env sanitize)";P="Sanitize_AddType:\s+(\S+)"},
    @{L="Phase 5 (transcript)";P="Transcript_AddType:\s+(\S+)"},
    @{L="Phase 6 (clean)";P="Clean_AddType:\s+(\S+)"}
)
foreach ($p in $phases) {
    $r="?";if($output -match $p.P){$r=$Matches[1]}
    $c=if($r -eq "SUCCESS"){"Green"}elseif($r -eq "FAILED"){"Red"}else{"Yellow"}
    Write-Host "  $($p.L): $r" -ForegroundColor $c
}
Write-Host "================================================================" -ForegroundColor Cyan
