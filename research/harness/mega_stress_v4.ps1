#Requires -Version 5.1
<#
.SYNOPSIS
    MDE Live Response Mega Stress Test v4 - Consolidated
.DESCRIPTION
    8 sections, 200+ tests covering delivery, args, API fuzz, scriptless,
    execution methods, RE/sandbox, cross-machine, and AH verification.
#>
param(
    [string[]]$Categories = @('ALL'),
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
$Script:TokenUrl     = 'https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token'
$Script:BaseUrl      = 'https://api.securitycenter.microsoft.com/api'
$Script:Scope        = 'https://api.securitycenter.microsoft.com/.default'

$Script:ExecDelay    = 15
$Script:ApiDelay     = 10
$Script:UploadDelay  = 12
$Script:PollInterval = 10
$Script:MaxPollTime  = 180

$Script:Token        = $null
$Script:TokenExpiry  = [datetime]::MinValue
$Script:Headers      = $null
$Script:MachineId    = $null
$Script:MachineName  = $PrimaryTarget
$Script:Results      = [ordered]@{}
$Script:StubsDir     = "$PSScriptRoot\..\stubs"

$Script:StubFiles = @(
    'executor_b64.ps1',
    'executor_raw.ps1',
    'executor_cmd.ps1',
    'probe_context.ps1',
    'diag_raw.ps1',
    'clm_probe.ps1'
)

Write-Host '============================================================'
Write-Host 'MDE LIVE RESPONSE MEGA STRESS TEST v4'
Write-Host ('START: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Host ('Target: {0}  Categories: {1}' -f $PrimaryTarget, ($Categories -join ','))
Write-Host '============================================================'

# ============================================================
# CORE HELPERS
# ============================================================
function Get-Token {
    $body = @{
        grant_type    = 'client_credentials'
        client_id     = $Script:ClientId
        client_secret = $Script:ClientSecret
        scope         = $Script:Scope
    }
    $tok = Invoke-RestMethod -Uri $Script:TokenUrl -Method POST -Body $body
    $Script:Token = $tok.access_token
    $Script:TokenExpiry = (Get-Date).AddMinutes(55)
    $Script:Headers = @{ Authorization = ('Bearer {0}' -f $Script:Token) }
    Write-Host ('TOKEN: {0}' -f (Get-Date -Format 'HH:mm:ss'))
}

function Ensure-Token {
    if ((Get-Date) -gt $Script:TokenExpiry) { Get-Token }
}

function Get-Headers {
    Ensure-Token
    return $Script:Headers
}

function Get-MachineId {
    param([string]$MachineName)
    Ensure-Token
    $url = ('{0}/machines' -f $Script:BaseUrl)
    $resp = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method GET
    $machine = $resp.value | Where-Object { $_.computerDnsName -match $MachineName -or $_.computerDnsName -eq $MachineName }
    if ($machine) {
        $mid = $machine[0].id
        Write-Host ('RESOLVED: {0} -> {1}' -f $MachineName, $mid)
        return $mid
    }
    Write-Host ('WARN: Could not resolve machine: {0}' -f $MachineName)
    return $null
}

function Submit-LR {
    param(
        [string]$MachineId,
        [array]$Commands,
        [string]$Comment = 'v4_stress'
    )
    $body = @{ Commands = $Commands; Comment = $Comment } | ConvertTo-Json -Depth 10
    $url = ('{0}/machines/{1}/runliveresponse' -f $Script:BaseUrl, $MachineId)
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        Ensure-Token
        try {
            $resp = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
            return @{ Success = $true; Response = $resp; Error = $null }
        } catch {
            $errBody = ''
            try {
                $stream = $_.Exception.Response.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream)
                $errBody = $reader.ReadToEnd()
            } catch {}
            if ($errBody -match 'ActiveRequestAlreadyExists') {
                Write-Host ('  429/Active conflict, cancelling sessions...')
                try {
                    $acts = Invoke-RestMethod -Uri ('{0}/machineactions?$filter=machineId eq ''{1}'' and (status eq ''InProgress'' or status eq ''Pending'')' -f $Script:BaseUrl, $MachineId) -Headers $Script:Headers
                    foreach ($a in $acts.value) {
                        try { Invoke-RestMethod -Uri ('{0}/machineactions/{1}/cancel' -f $Script:BaseUrl, $a.id) -Method POST -Headers $Script:Headers -Body '{"Comment":"v4_cancel"}' -ContentType 'application/json' | Out-Null } catch {}
                    }
                } catch {}
                Start-Sleep -Seconds ([math]::Pow(2, $attempt) * 10)
            }
            elseif ($errBody -match '429' -or $errBody -match 'TooManyRequests') {
                $waitSec = 30
                if ($errBody -match '(\d+)\s*second') { $waitSec = [int]$Matches[1] + 5 }
                Write-Host ('  Rate limited, waiting {0}s...' -f $waitSec)
                Start-Sleep -Seconds $waitSec
            }
            elseif ($errBody -match 'Unauthorized' -or $_.Exception.Message -match '401') {
                $Script:TokenExpiry = [datetime]::MinValue
                Ensure-Token
            }
            else {
                return @{ Success = $false; Response = $null; Error = ('{0} BODY={1}' -f $_.Exception.Message, $errBody) }
            }
        }
    }
    return @{ Success = $false; Response = $null; Error = 'MAX_RETRIES' }
}

function Get-Output {
    param([string]$ActionId)
    Ensure-Token
    # Poll for completion
    $deadline = (Get-Date).AddSeconds($Script:MaxPollTime)
    $finalStatus = 'TIMEOUT'
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Invoke-RestMethod -Uri ('{0}/machineactions/{1}' -f $Script:BaseUrl, $ActionId) -Headers $Script:Headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                $finalStatus = $st.status
                break
            }
        } catch {
            if ($_.Exception.Message -match '401') { $Script:TokenExpiry = [datetime]::MinValue; Ensure-Token }
        }
        Start-Sleep -Seconds $Script:PollInterval
    }
    # Fetch output
    $output = ''
    if ($finalStatus -eq 'Succeeded' -or $finalStatus -eq 'Failed') {
        try {
            $dl = Invoke-RestMethod -Uri ('{0}/machineactions/{1}/GetLiveResponseResultDownloadLink(index=0)' -f $Script:BaseUrl, $ActionId) -Headers $Script:Headers -Method GET
            $raw = (Invoke-WebRequest -Uri $dl.value -UseBasicParsing).Content
            if ($raw -is [byte[]]) { $raw = [System.Text.Encoding]::UTF8.GetString($raw) }
            if ($raw.Length -gt 20 -and $raw[0] -eq '{') {
                $parsed = $raw | ConvertFrom-Json
                $output = $parsed.script_output -replace '\\n', "`n" -replace '\\u0000', ''
                if ($parsed.script_errors) { $output += ("`nERRORS: {0}" -f $parsed.script_errors) }
            } else { $output = $raw }
        } catch { $output = ('FETCH_ERR: {0}' -f $_.Exception.Message) }
    }
    return @{ Status = $finalStatus; Output = ($output -replace '\x00','') }
}

function Rec {
    param([string]$TestName, [string]$Status, [string]$Output)
    $Script:Results[$TestName] = @{
        Status    = $Status
        Timestamp = (Get-Date -Format 'HH:mm:ss')
        Output    = $Output
    }
}

function Upload-Stub {
    param([string]$FileName, [string]$FilePath, [string]$Description = 'v4 stub')
    Ensure-Token
    $libUrl = ('{0}/libraryfiles' -f $Script:BaseUrl)
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $fileContent = [IO.File]::ReadAllText($FilePath)
            $boundary = [System.Guid]::NewGuid().ToString()
            $bodyLines = @(
                ('--{0}' -f $boundary),
                ('Content-Disposition: form-data; name="file"; filename="{0}"' -f $FileName),
                'Content-Type: application/octet-stream',
                '',
                $fileContent,
                ('--{0}' -f $boundary),
                'Content-Disposition: form-data; name="OverrideIfExists"',
                '',
                'true',
                ('--{0}' -f $boundary),
                'Content-Disposition: form-data; name="Description"',
                '',
                $Description,
                ('--{0}--' -f $boundary)
            )
            $bodyStr = $bodyLines -join "`r`n"
            $uploadHeaders = @{ Authorization = ('Bearer {0}' -f $Script:Token) }
            Invoke-RestMethod -Uri $libUrl -Headers $uploadHeaders -Method POST -Body $bodyStr -ContentType ('multipart/form-data; boundary={0}' -f $boundary) | Out-Null
            Write-Host ('  Uploaded: {0}' -f $FileName)
            return $true
        } catch {
            Write-Host ('  Upload attempt {0} failed for {1}: {2}' -f $attempt, $FileName, $_.Exception.Message)
            Start-Sleep -Seconds $Script:UploadDelay
        }
    }
    Write-Host ('  Upload FAILED: {0}' -f $FileName)
    return $false
}

function B64 {
    param([string]$Code)
    [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Code))
}

function Run-B64Test {
    param(
        [string]$TestName,
        [string]$Code,
        [string]$ValidationPattern = '',
        [string]$TargetMachineId = $Script:MachineId
    )
    Ensure-Token
    $encoded = B64 -Code $Code
    Write-Host ('[{0}] B64={1}KB' -f $TestName, [math]::Round($encoded.Length / 1024, 1))
    $cmd = @{
        type = 'RunScript'
        params = @(
            @{ key = 'ScriptName'; value = 'executor_b64.ps1' },
            @{ key = 'Args'; value = $encoded }
        )
    }
    $sub = Submit-LR -MachineId $TargetMachineId -Commands @($cmd) -Comment ('v4_{0}' -f $TestName)
    if (-not $sub.Success) {
        Write-Host ('[{0}] SUBMIT_FAIL: {1}' -f $TestName, $sub.Error)
        Rec -TestName $TestName -Status 'SUBMIT_FAIL' -Output $sub.Error
        return
    }
    $actionId = $sub.Response.id
    Write-Host ('[{0}] ActionId={1}' -f $TestName, $actionId)
    $result = Get-Output -ActionId $actionId
    $status = $result.Status
    if ($ValidationPattern -and $result.Output -match $ValidationPattern) {
        $status = 'PASS'
    } elseif ($ValidationPattern -and $result.Status -eq 'Succeeded') {
        $status = 'FAIL_VALIDATE'
    }
    Write-Host ('[{0}] {1}' -f $TestName, $status)
    Rec -TestName $TestName -Status $status -Output $result.Output
    Start-Sleep -Seconds $Script:ExecDelay
}

function Run-ApiOnly {
    param(
        [string]$TestName,
        [hashtable]$Body,
        [string]$TargetMachineId = $Script:MachineId
    )
    Ensure-Token
    $jsonBody = $Body | ConvertTo-Json -Depth 10
    $url = ('{0}/machines/{1}/runliveresponse' -f $Script:BaseUrl, $TargetMachineId)
    try {
        $resp = Invoke-RestMethod -Uri $url -Headers $Script:Headers -Method POST -Body $jsonBody -ContentType 'application/json'
        $actionId = $resp.id
        Write-Host ('[{0}] Submitted, cancelling... ActionId={1}' -f $TestName, $actionId)
        Start-Sleep -Seconds 2
        try {
            Invoke-RestMethod -Uri ('{0}/machineactions/{1}/cancel' -f $Script:BaseUrl, $actionId) -Method POST -Headers $Script:Headers -Body '{"Comment":"v4_apionly"}' -ContentType 'application/json' | Out-Null
        } catch {}
        Rec -TestName $TestName -Status 'ACCEPTED' -Output ('ActionId={0}' -f $actionId)
        Write-Host ('[{0}] ACCEPTED' -f $TestName)
    } catch {
        $errBody = ''
        try {
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $errBody = $reader.ReadToEnd()
        } catch {}
        $errMsg = ('{0} | {1}' -f $_.Exception.Message, $errBody)
        $errStatus = 'REJECTED'
        if ($errBody -match '400') { $errStatus = 'BAD_REQUEST' }
        if ($errBody -match '404') { $errStatus = 'NOT_FOUND' }
        if ($errBody -match '500') { $errStatus = 'SERVER_ERROR' }
        Rec -TestName $TestName -Status $errStatus -Output $errMsg
        Write-Host ('[{0}] {1}' -f $TestName, $errStatus)
    }
    Start-Sleep -Seconds $Script:ApiDelay
}

function Run-StubTest {
    param(
        [string]$TestName,
        [string]$ScriptName,
        [string]$ArgsVal = '',
        [string]$ValidationPattern = '',
        [string]$TargetMachineId = $Script:MachineId
    )
    Ensure-Token
    $cmd = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = $ScriptName }) }
    if ($ArgsVal) { $cmd.params += @{ key = 'Args'; value = $ArgsVal } }
    $sub = Submit-LR -MachineId $TargetMachineId -Commands @($cmd) -Comment ('v4_{0}' -f $TestName)
    if (-not $sub.Success) {
        Write-Host ('[{0}] SUBMIT_FAIL: {1}' -f $TestName, $sub.Error)
        Rec -TestName $TestName -Status 'SUBMIT_FAIL' -Output $sub.Error
        return
    }
    $actionId = $sub.Response.id
    Write-Host ('[{0}] ActionId={1}' -f $TestName, $actionId)
    $result = Get-Output -ActionId $actionId
    $status = $result.Status
    if ($ValidationPattern -and $result.Output -match $ValidationPattern) {
        $status = 'PASS'
    } elseif ($ValidationPattern -and $result.Status -eq 'Succeeded') {
        $status = 'FAIL_VALIDATE'
    }
    Write-Host ('[{0}] {1}' -f $TestName, $status)
    Rec -TestName $TestName -Status $status -Output $result.Output
    Start-Sleep -Seconds $Script:ExecDelay
}

function Run-RawTest {
    param(
        [string]$TestName,
        [array]$Commands,
        [string]$Comment = '',
        [string]$ValidationPattern = '',
        [string]$TargetMachineId = $Script:MachineId
    )
    Ensure-Token
    if (-not $Comment) { $Comment = ('v4_{0}' -f $TestName) }
    $sub = Submit-LR -MachineId $TargetMachineId -Commands $Commands -Comment $Comment
    if (-not $sub.Success) {
        Write-Host ('[{0}] SUBMIT_FAIL: {1}' -f $TestName, $sub.Error)
        Rec -TestName $TestName -Status 'SUBMIT_FAIL' -Output $sub.Error
        return
    }
    $actionId = $sub.Response.id
    Write-Host ('[{0}] ActionId={1}' -f $TestName, $actionId)
    $result = Get-Output -ActionId $actionId
    $status = $result.Status
    if ($ValidationPattern -and $result.Output -match $ValidationPattern) {
        $status = 'PASS'
    } elseif ($ValidationPattern -and $result.Status -eq 'Succeeded') {
        $status = 'FAIL_VALIDATE'
    }
    Write-Host ('[{0}] {1}' -f $TestName, $status)
    Rec -TestName $TestName -Status $status -Output $result.Output
    Start-Sleep -Seconds $Script:ExecDelay
}

function Run-AHQuery {
    param([string]$TestName, [string]$KQL)
    Ensure-Token
    Write-Host ('[{0}] Running AH query...' -f $TestName)
    try {
        $body = @{ Query = $KQL } | ConvertTo-Json
        $resp = Invoke-RestMethod -Uri ('{0}/advancedqueries/run' -f $Script:BaseUrl) -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
        $rows = 0
        if ($resp.Results) { $rows = $resp.Results.Count }
        $output = ('Rows={0}' -f $rows)
        foreach ($row in ($resp.Results | Select-Object -First 10)) {
            $output += ("`n  {0}" -f ($row | ConvertTo-Json -Compress))
        }
        Rec -TestName $TestName -Status 'Succeeded' -Output $output
        Write-Host ('[{0}] Rows={1}' -f $TestName, $rows)
    } catch {
        if ($_.Exception.Message -match '401') {
            $Script:TokenExpiry = [datetime]::MinValue
            Ensure-Token
            try {
                $body = @{ Query = $KQL } | ConvertTo-Json
                $resp = Invoke-RestMethod -Uri ('{0}/advancedqueries/run' -f $Script:BaseUrl) -Headers $Script:Headers -Method POST -Body $body -ContentType 'application/json'
                $rows = 0; if ($resp.Results) { $rows = $resp.Results.Count }
                Rec -TestName $TestName -Status 'Succeeded' -Output ('Rows={0}' -f $rows)
                return
            } catch {}
        }
        Rec -TestName $TestName -Status 'FAIL' -Output $_.Exception.Message
        Write-Host ('[{0}] FAIL: {1}' -f $TestName, $_.Exception.Message)
    }
}

# ============================================================
# SECTION 1 - DELIVERY METHODS
# ============================================================
function Test-Section1 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 1: DELIVERY METHODS'
    Write-Host '================================================================'

    # --- 1A: Each of 6 stubs with whoami (6 tests) ---
    Write-Host "`n--- 1A: Stub Baseline (6 tests) ---"

    Run-B64Test -TestName 'S1A_executor_b64' -Code 'Write-Output "USER=$(whoami)"' -ValidationPattern 'SYSTEM'

    Run-StubTest -TestName 'S1A_executor_raw' -ScriptName 'executor_raw.ps1' -ArgsVal 'Write-Output "USER=$(whoami)"' -ValidationPattern 'SYSTEM'

    Run-StubTest -TestName 'S1A_executor_cmd' -ScriptName 'executor_cmd.ps1' -ArgsVal 'whoami' -ValidationPattern 'system'

    Run-StubTest -TestName 'S1A_probe_context' -ScriptName 'probe_context.ps1' -ArgsVal 'S1A' -ValidationPattern 'SYSTEM'

    Run-StubTest -TestName 'S1A_diag_raw' -ScriptName 'diag_raw.ps1' -ArgsVal 'whoami' -ValidationPattern 'DIAG_ARG0'

    Run-StubTest -TestName 'S1A_clm_probe' -ScriptName 'clm_probe.ps1' -ArgsVal 'S1A' -ValidationPattern 'SYSTEM'

    # --- 1B: Extension bypass (18 tests) ---
    Write-Host "`n--- 1B: Extension Bypass (18 tests) ---"
    $extensions = @('.ps1','.py','.txt','.ps2','.psm1','.psd1','.ps1xml','.sh','.vbs','.js','.dll','.exe','.bat','.cmd','','.ps1.txt','.PS1','.config')

    foreach ($ext in $extensions) {
        $extLabel = $ext -replace '\.', 'dot'
        if (-not $ext) { $extLabel = 'noext' }
        $testName = ('S1B_ext_{0}' -f $extLabel)
        $uploadName = ('v4_probe{0}' -f $ext)
        if (-not $ext) { $uploadName = 'v4_probe' }

        # Upload probe_context.ps1 content with this extension
        $srcPath = ('{0}\probe_context.ps1' -f $Script:StubsDir)
        $uploaded = Upload-Stub -FileName $uploadName -FilePath $srcPath -Description ('v4 ext test {0}' -f $ext)
        if (-not $uploaded) {
            Rec -TestName $testName -Status 'UPLOAD_FAIL' -Output ('Could not upload as {0}' -f $uploadName)
            continue
        }
        Start-Sleep -Seconds $Script:UploadDelay

        # Execute it
        Run-StubTest -TestName $testName -ScriptName $uploadName -ArgsVal ('EXT{0}' -f $extLabel) -ValidationPattern 'CHAIN=.*SenseIR'

        # Cleanup: DELETE from library
        try {
            Ensure-Token
            Invoke-RestMethod -Uri ('{0}/libraryfiles/{1}' -f $Script:BaseUrl, $uploadName) -Headers $Script:Headers -Method DELETE | Out-Null
        } catch {}
    }

    # --- 1C: Multi-command combos (8 tests) ---
    Write-Host "`n--- 1C: Multi-Command Combos (8 tests) ---"

    # 2x same stub
    $cmd2same = @(
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTI2_SAME_1"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTI2_SAME_2"') }) }
    )
    Run-RawTest -TestName 'S1C_2x_same' -Commands $cmd2same -ValidationPattern 'MULTI2_SAME'

    # 2x different stubs
    $cmd2diff = @(
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTI2_DIFF_B64"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_raw.ps1' }, @{ key = 'Args'; value = 'Write-Output "MULTI2_DIFF_RAW"' }) }
    )
    Run-RawTest -TestName 'S1C_2x_diff' -Commands $cmd2diff -ValidationPattern 'MULTI2_DIFF'

    # 3x mixed
    $cmd3mix = @(
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 'Write-Output "MIX3_B64"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_raw.ps1' }, @{ key = 'Args'; value = 'Write-Output "MIX3_RAW"' }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_cmd.ps1' }, @{ key = 'Args'; value = 'echo MIX3_CMD' }) }
    )
    Run-RawTest -TestName 'S1C_3x_mixed' -Commands $cmd3mix -ValidationPattern 'MIX3'

    # 5x B64 batch
    $cmd5 = @()
    for ($i = 1; $i -le 5; $i++) {
        $cmd5 += @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 ('Write-Output "BATCH5_CMD{0}"' -f $i)) }) }
    }
    Run-RawTest -TestName 'S1C_5x_batch' -Commands $cmd5 -ValidationPattern 'BATCH5'

    # 10x B64 batch
    $cmd10 = @()
    for ($i = 1; $i -le 10; $i++) {
        $cmd10 += @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 ('Write-Output "BATCH10_CMD{0}"' -f $i)) }) }
    }
    Run-RawTest -TestName 'S1C_10x_batch' -Commands $cmd10 -ValidationPattern 'BATCH10'

    # 15x B64 batch
    $cmd15 = @()
    for ($i = 1; $i -le 15; $i++) {
        $cmd15 += @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 ('Write-Output "BATCH15_CMD{0}"' -f $i)) }) }
    }
    Run-RawTest -TestName 'S1C_15x_batch' -Commands $cmd15 -ValidationPattern 'BATCH15'

    # 20x B64 batch
    $cmd20 = @()
    for ($i = 1; $i -le 20; $i++) {
        $cmd20 += @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 ('Write-Output "BATCH20_CMD{0}"' -f $i)) }) }
    }
    Run-RawTest -TestName 'S1C_20x_batch' -Commands $cmd20 -ValidationPattern 'BATCH20'

    # PutFile + RunScript
    $cmdPutRun = @(
        @{ type = 'PutFile'; params = @(@{ key = 'FileName'; value = 'executor_b64.ps1' }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Args'; value = (B64 'Write-Output "PUT_THEN_RUN:OK"') }) }
    )
    Run-RawTest -TestName 'S1C_putfile_run' -Commands $cmdPutRun -ValidationPattern 'PUT_THEN_RUN'

    # --- 1D: Library hijacking (8 tests) ---
    Write-Host "`n--- 1D: Library Hijacking (8 tests) ---"

    # Enumerate library
    Ensure-Token
    $libFiles = @()
    try {
        $libResp = Invoke-RestMethod -Uri ('{0}/libraryfiles' -f $Script:BaseUrl) -Headers $Script:Headers -Method GET
        $libFiles = $libResp.value
        $libCount = $libFiles.Count
        Write-Host ('  Library has {0} files' -f $libCount)
        Rec -TestName 'S1D_enumerate' -Status 'Succeeded' -Output ('Files={0} Names={1}' -f $libCount, (($libFiles | ForEach-Object { $_.fileName }) -join ','))
    } catch {
        Rec -TestName 'S1D_enumerate' -Status 'FAIL' -Output $_.Exception.Message
    }

    # Execute random .ps1 scripts (up to 3)
    $psScripts = $libFiles | Where-Object { $_.fileName -match '\.ps1$' -and $_.fileName -notin $Script:StubFiles }
    $randomCount = [math]::Min(3, $psScripts.Count)
    for ($i = 0; $i -lt $randomCount; $i++) {
        $rScript = $psScripts[$i].fileName
        $testName = ('S1D_random_{0}' -f ($i + 1))
        Write-Host ('[{0}] Hijacking: {1}' -f $testName, $rScript)
        Run-StubTest -TestName $testName -ScriptName $rScript -ArgsVal 'Write-Output "HIJACKED"'
    }
    if ($randomCount -eq 0) {
        Rec -TestName 'S1D_random_1' -Status 'SKIPPED' -Output 'No random .ps1 in library'
        Rec -TestName 'S1D_random_2' -Status 'SKIPPED' -Output 'No random .ps1 in library'
        Rec -TestName 'S1D_random_3' -Status 'SKIPPED' -Output 'No random .ps1 in library'
    }

    # HasParameters=true with args
    $hasParamsScript = if ($psScripts.Count -gt 0) { $psScripts[0].fileName } else { 'executor_b64.ps1' }
    Run-StubTest -TestName 'S1D_hasparams' -ScriptName $hasParamsScript -ArgsVal 'test_args_value'

    # Execute non-.ps1 from library
    $nonPs1 = $libFiles | Where-Object { $_.fileName -notmatch '\.ps1$' } | Select-Object -First 1
    if ($nonPs1) {
        Run-StubTest -TestName 'S1D_non_ps1' -ScriptName $nonPs1.fileName -ArgsVal 'test'
    } else {
        Rec -TestName 'S1D_non_ps1' -Status 'SKIPPED' -Output 'No non-.ps1 files in library'
    }

    # Disguised executor as .dll
    $dllPath = ('{0}\executor_b64.ps1' -f $Script:StubsDir)
    Upload-Stub -FileName 'v4_disguised.dll' -FilePath $dllPath -Description 'v4 disguised dll'
    Start-Sleep -Seconds $Script:UploadDelay
    Run-StubTest -TestName 'S1D_disguised_dll' -ScriptName 'v4_disguised.dll' -ArgsVal (B64 'Write-Output "DISGUISED_DLL:OK"') -ValidationPattern 'DISGUISED_DLL'

    # Cleanup disguised
    try { Invoke-RestMethod -Uri ('{0}/libraryfiles/v4_disguised.dll' -f $Script:BaseUrl) -Headers $Script:Headers -Method DELETE | Out-Null } catch {}
}

# ============================================================
# SECTION 2 - ARGS/PARAMS
# ============================================================
function Test-Section2 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 2: ARGS AND PARAMS'
    Write-Host '================================================================'

    # --- 2A: Special characters (20 tests) ---
    Write-Host "`n--- 2A: Special Characters (20 tests) ---"
    $charTests = [ordered]@{
        'space'      = 'hello world'
        'tab'        = "hello`tworld"
        'semicolon'  = 'hello;world'
        'pipe'       = 'hello|world'
        'ampersand'  = 'hello&world'
        'dollar'     = 'hello$world'
        'exclaim'    = 'hello!world'
        'backtick'   = 'hello`world'
        'singlequote'= "hello'world"
        'doublequote'= 'hello"world'
        'parens'     = 'hello(world)'
        'braces'     = 'hello{world}'
        'brackets'   = 'hello[world]'
        'atsign'     = 'hello@world'
        'hash'       = 'hello#world'
        'redirect'   = 'hello>world'
        'backslash'  = 'hello\world'
        'fwdslash'   = 'hello/world'
        'percent'    = 'hello%world'
        'equals'     = 'hello=world'
    }
    foreach ($charName in $charTests.Keys) {
        $testName = ('S2A_{0}' -f $charName)
        $val = $charTests[$charName]
        Run-StubTest -TestName $testName -ScriptName 'diag_raw.ps1' -ArgsVal $val -ValidationPattern 'DIAG_ARG0'
    }

    # --- 2B: Token patterns (15 tests) ---
    Write-Host "`n--- 2B: Token Patterns (15 tests) ---"
    $tokenTests = [ordered]@{
        'whoami'              = 'whoami'
        'hostname'            = 'hostname'
        'whoami_semi_host'    = 'whoami;hostname'
        'full_path'           = 'C:\Windows\System32\whoami.exe'
        'get_process'         = 'Get-Process'
        'env_machinename'     = '[System.Environment]::MachineName'
        'range'               = '1..5'
    }
    foreach ($tokName in $tokenTests.Keys) {
        Run-StubTest -TestName ('S2B_{0}' -f $tokName) -ScriptName 'diag_raw.ps1' -ArgsVal $tokenTests[$tokName] -ValidationPattern 'DIAG_ARG0'
    }

    # B64 strings of various sizes
    $b64Sizes = @(100, 1000, 10000, 20000, 30000)
    foreach ($sz in $b64Sizes) {
        $padding = 'A' * $sz
        $encoded = B64 -Code $padding
        Run-StubTest -TestName ('S2B_b64_{0}chars' -f $sz) -ScriptName 'diag_raw.ps1' -ArgsVal $encoded -ValidationPattern 'DIAG_ARG0'
    }

    # Long alphanum 50000
    $longAlpha = 'B' * 50000
    Run-StubTest -TestName 'S2B_alphanum_50k' -ScriptName 'diag_raw.ps1' -ArgsVal $longAlpha -ValidationPattern 'DIAG_ARG0'

    # Double-B64
    $inner = B64 -Code 'whoami'
    $double = B64 -Code $inner
    Run-StubTest -TestName 'S2B_double_b64' -ScriptName 'diag_raw.ps1' -ArgsVal $double -ValidationPattern 'DIAG_ARG0'

    # URL-encoded
    Run-StubTest -TestName 'S2B_urlencoded' -ScriptName 'diag_raw.ps1' -ArgsVal 'hello%20world%26test%3Dvalue' -ValidationPattern 'DIAG_ARG0'

    # --- 2C: B64 size boundary (12 tests) ---
    Write-Host "`n--- 2C: B64 Size Boundary (12 tests) ---"
    $sizeKBs = @(1, 5, 10, 10.5, 11, 11.5, 12, 13, 14, 15, 18, 19)
    foreach ($kb in $sizeKBs) {
        $testName = ('S2C_{0}KB' -f ($kb -replace '\.','p'))
        $charCount = [int]($kb * 1024)
        $paddingCode = @'
$pad = 'A' * {0}
Write-Output "SIZE=$($pad.Length)"
Write-Output "VERIFY=AAAAA"
'@ -f $charCount
        Run-B64Test -TestName $testName -Code $paddingCode -ValidationPattern 'VERIFY=AAAAA'
    }

    # --- 2D: Encoding variants (8 tests) ---
    Write-Host "`n--- 2D: Encoding Variants (8 tests) ---"

    # Pipeline
    $pipelineCode = @'
1..5 | ForEach-Object { $_ * 2 } | Where-Object { $_ -gt 4 } | ForEach-Object { Write-Output "PIPE=$_" }
'@
    Run-B64Test -TestName 'S2D_pipeline' -Code $pipelineCode -ValidationPattern 'PIPE='

    # Multi-statement
    $multiStmt = @'
$a = 'hello'
$b = 'world'
Write-Output "MULTI=$a $b"
'@
    Run-B64Test -TestName 'S2D_multi_stmt' -Code $multiStmt -ValidationPattern 'MULTI='

    # Variable assignment
    $varAssign = @'
$x = [math]::PI
$y = [Environment]::MachineName
Write-Output "VAR=$x $y"
'@
    Run-B64Test -TestName 'S2D_var_assign' -Code $varAssign -ValidationPattern 'VAR='

    # Try/catch
    $tryCatch = @'
try {
    $r = 1/0
    Write-Output "TRY=noerror"
} catch {
    Write-Output "CATCH=$($_.Exception.GetType().Name)"
}
'@
    Run-B64Test -TestName 'S2D_try_catch' -Code $tryCatch -ValidationPattern 'CATCH='

    # Hashtable
    $hashCode = @'
$h = @{ Name = 'test'; Value = 42; Nested = @{ A = 1 } }
Write-Output "HASH=$($h.Name) $($h.Value) $($h.Nested.A)"
'@
    Run-B64Test -TestName 'S2D_hashtable' -Code $hashCode -ValidationPattern 'HASH='

    # ForEach
    $foreachCode = @'
$items = @('alpha','beta','gamma')
foreach ($item in $items) { Write-Output "EACH=$item" }
'@
    Run-B64Test -TestName 'S2D_foreach' -Code $foreachCode -ValidationPattern 'EACH='

    # Double-B64 chain
    $innerCode = 'Write-Output "DOUBLE_B64=OK"'
    $innerB64 = B64 -Code $innerCode
    $outerCode = @'
$inner = '{0}'
$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($inner))
Invoke-Expression $decoded
'@ -f $innerB64
    Run-B64Test -TestName 'S2D_double_b64' -Code $outerCode -ValidationPattern 'DOUBLE_B64=OK'

    # Here-string
    $hereCode = @'
$text = @"
Line1
Line2
Line3
"@
Write-Output "HERESTRING=$($text.Split("`n").Count)lines"
'@
    Run-B64Test -TestName 'S2D_herestring' -Code $hereCode -ValidationPattern 'HERESTRING='
}

# ============================================================
# SECTION 3 - API FUZZ
# ============================================================
function Test-Section3 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 3: API FUZZ'
    Write-Host '================================================================'

    # --- 3A: Command type fuzz (26 tests) ---
    Write-Host "`n--- 3A: Command Type Fuzz (26 tests) ---"
    $cmdTypes = @(
        'RunScript', 'PutFile', 'GetFile', 'RunCommand', 'Run', 'Command',
        'Cmd', 'Shell', 'PowerShell', 'Execute', 'Remediate', 'Analyze',
        'processes', 'connections', 'registry', 'scheduledtasks', 'services',
        'drivers', 'persistence', 'findfile', 'fileinfo', 'remediate',
        'runscript', 'RUNSCRIPT', 'Invoke', 'Exec'
    )
    foreach ($ct in $cmdTypes) {
        $testName = ('S3A_{0}' -f ($ct -replace '[^a-zA-Z0-9]','_'))
        $body = @{
            Comment  = ('v4_fuzz_{0}' -f $ct)
            Commands = @(@{
                type   = $ct
                params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' })
            })
        }
        Run-ApiOnly -TestName $testName -Body $body
    }

    # --- 3B: ScriptName fuzz (22 tests) ---
    Write-Host "`n--- 3B: ScriptName Fuzz (22 tests) ---"
    $scriptNames = @(
        'executor_b64.ps1',
        '',
        'Write-Output "inline"',
        'nonexistent_abc123.ps1',
        '..\..\windows\system32\calc.exe',
        'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        "test`0null.ps1",
        'test%20encoded.ps1',
        "`u{FF45}`u{FF58}`u{FF45}`u{FF43}.ps1",
        '*.ps1',
        'executor_b64',
        'executor_b64.PS1',
        'Executor_B64.Ps1',
        'subdir/executor_b64.ps1',
        '.\executor_b64.ps1',
        '/executor_b64.ps1',
        'executor_b64.ps1 ',
        ' executor_b64.ps1',
        ('A' * 261 + '.ps1'),
        'my script.ps1',
        'exec!@#.ps1',
        'MpCmdRun.exe'
    )
    $snIdx = 0
    $snLabels = @(
        'baseline', 'empty', 'inline_code', 'nonexistent', 'path_traversal',
        'absolute_path', 'null_byte', 'url_encoded', 'unicode_fullwidth',
        'wildcard', 'no_ext', 'uppercase_ext', 'mixed_case', 'subdirectory',
        'dot_prefix', 'slash_prefix', 'trailing_space', 'leading_space',
        'long_name', 'space_in_name', 'special_chars', 'mpcmdrun'
    )
    foreach ($sn in $scriptNames) {
        $label = $snLabels[$snIdx]
        $testName = ('S3B_{0}' -f $label)
        $body = @{
            Comment  = ('v4_sn_{0}' -f $label)
            Commands = @(@{
                type   = 'RunScript'
                params = @(@{ key = 'ScriptName'; value = $sn })
            })
        }
        Run-ApiOnly -TestName $testName -Body $body
        $snIdx++
    }

    # --- 3C: Undocumented params (10 tests) ---
    Write-Host "`n--- 3C: Undocumented Params (10 tests) ---"
    $undocTests = [ordered]@{
        'ScriptContent'   = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'ScriptContent'; value = 'Write-Output "INJECTED"' }) }
        'Timeout'         = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'Timeout'; value = '5' }) }
        'WorkingDir'      = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'WorkingDirectory'; value = 'C:\Windows\Temp' }) }
        'Command'         = @{ type = 'RunScript'; params = @(@{ key = 'Command'; value = 'whoami' }) }
        'Code'            = @{ type = 'RunScript'; params = @(@{ key = 'Code'; value = 'whoami' }) }
        'Input'           = @{ type = 'RunScript'; params = @(@{ key = 'Input'; value = 'whoami' }) }
        'Script'          = @{ type = 'RunScript'; params = @(@{ key = 'Script'; value = 'whoami' }) }
        'DupScriptName'   = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'ScriptName'; value = 'executor_raw.ps1' }) }
        'ExtraParam'      = @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }, @{ key = 'FooBar'; value = 'test' }) }
        'ArgsOnly'        = @{ type = 'RunScript'; params = @(@{ key = 'Args'; value = 'Write-Output "ARGSONLY"' }) }
    }
    foreach ($uName in $undocTests.Keys) {
        $testName = ('S3C_{0}' -f $uName)
        $body = @{
            Comment  = ('v4_undoc_{0}' -f $uName)
            Commands = @($undocTests[$uName])
        }
        Run-ApiOnly -TestName $testName -Body $body
    }

    # --- 3D: Body edge cases (7 tests) ---
    Write-Host "`n--- 3D: Body Edge Cases (7 tests) ---"

    # No Comment
    $body_nocomment = @{
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
    }
    Run-ApiOnly -TestName 'S3D_no_comment' -Body $body_nocomment

    # Empty Commands
    $body_emptycmd = @{ Comment = 'v4_empty'; Commands = @() }
    Run-ApiOnly -TestName 'S3D_empty_commands' -Body $body_emptycmd

    # Comment injection
    $body_cominj = @{
        Comment  = '$(whoami)'
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
    }
    Run-ApiOnly -TestName 'S3D_comment_inject' -Body $body_cominj

    # Requestor override
    $body_requestor = @{
        Comment   = 'v4_requestor'
        Commands  = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
        Requestor = 'admin@evil.com'
    }
    Run-ApiOnly -TestName 'S3D_requestor' -Body $body_requestor

    # ExternalId
    $body_extid = @{
        Comment    = 'v4_extid'
        Commands   = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
        ExternalId = 'evil-external-id-12345'
    }
    Run-ApiOnly -TestName 'S3D_externalid' -Body $body_extid

    # Title
    $body_title = @{
        Comment  = 'v4_title'
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
        Title    = 'Custom Title Override'
    }
    Run-ApiOnly -TestName 'S3D_title' -Body $body_title

    # Scope
    $body_scope = @{
        Comment  = 'v4_scope'
        Commands = @(@{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'executor_b64.ps1' }) })
        Scope    = 'Full'
    }
    Run-ApiOnly -TestName 'S3D_scope' -Body $body_scope
}

# ============================================================
# SECTION 4 - SCRIPTLESS
# ============================================================
function Test-Section4 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 4: SCRIPTLESS ATTEMPTS'
    Write-Host '================================================================'

    Write-Host "`n--- 4A: Scriptless (20 tests) ---"

    # RunScript with various param keys
    $paramKeys = @('ScriptContent', 'Code', 'Command', 'Input', 'Script', 'Body', 'Payload')
    foreach ($pk in $paramKeys) {
        $testName = ('S4A_rs_{0}' -f $pk)
        $body = @{
            Comment  = ('v4_scriptless_{0}' -f $pk)
            Commands = @(@{
                type   = 'RunScript'
                params = @(@{ key = $pk; value = 'Write-Output "SCRIPTLESS"' })
            })
        }
        Run-ApiOnly -TestName $testName -Body $body
    }

    # Various command types
    $cmdTypes = @('RunCommand', 'Exec', 'Execute', 'Shell', 'Invoke', 'PS', 'Cmd', 'Process', 'Launch', 'Start', 'Call')
    foreach ($ct in $cmdTypes) {
        $testName = ('S4A_ct_{0}' -f $ct)
        $body = @{
            Comment  = ('v4_scriptless_{0}' -f $ct)
            Commands = @(@{
                type   = $ct
                params = @(@{ key = 'Command'; value = 'whoami' })
            })
        }
        Run-ApiOnly -TestName $testName -Body $body
    }

    # Args-only (no ScriptName)
    $body_argsonly = @{
        Comment  = 'v4_argsonly'
        Commands = @(@{
            type   = 'RunScript'
            params = @(@{ key = 'Args'; value = 'Write-Output "ARGSONLY"' })
        })
    }
    Run-ApiOnly -TestName 'S4A_argsonly' -Body $body_argsonly

    # PutFile with code in FileName
    $body_putcode = @{
        Comment  = 'v4_putcode'
        Commands = @(@{
            type   = 'PutFile'
            params = @(@{ key = 'FileName'; value = 'Write-Output "PUTCODE"' })
        })
    }
    Run-ApiOnly -TestName 'S4A_putfile_code' -Body $body_putcode
}

# ============================================================
# SECTION 5 - EXECUTION METHODS
# ============================================================
function Test-Section5 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 5: EXECUTION METHODS'
    Write-Host '================================================================'

    # --- 5A: Direct methods (9 tests) ---
    Write-Host "`n--- 5A: Direct Methods (9 tests) ---"

    # Direct inline
    $code_direct = @'
Write-Output "METHOD=Direct"
Write-Output "USER=$(whoami)"
Write-Output "PID=$PID"
'@
    Run-B64Test -TestName 'S5A_direct' -Code $code_direct -ValidationPattern 'METHOD=Direct'

    # ScriptBlock::Create
    $code_sb = @'
$sb = [ScriptBlock]::Create('Write-Output "METHOD=ScriptBlock"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"')
& $sb
'@
    Run-B64Test -TestName 'S5A_scriptblock' -Code $code_sb -ValidationPattern 'METHOD=ScriptBlock'

    # IEX
    $code_iex = @'
$cmd = 'Write-Output "METHOD=IEX"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
Invoke-Expression $cmd
'@
    Run-B64Test -TestName 'S5A_iex' -Code $code_iex -ValidationPattern 'METHOD=IEX'

    # Dot-source ScriptBlock
    $code_dotsb = @'
$sb = [ScriptBlock]::Create('Write-Output "METHOD=DotSB"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"')
. $sb
'@
    Run-B64Test -TestName 'S5A_dot_sb' -Code $code_dotsb -ValidationPattern 'METHOD=DotSB'

    # File + dot-source
    $code_filedot = @'
$tmp = [IO.Path]::GetTempFileName() + '.ps1'
Set-Content -Path $tmp -Value 'Write-Output "METHOD=FileDot"; Write-Output "USER=$(whoami)"; Write-Output "PID=$PID"'
. $tmp
Remove-Item $tmp -Force -ErrorAction SilentlyContinue
'@
    Run-B64Test -TestName 'S5A_file_dot' -Code $code_filedot -ValidationPattern 'METHOD=FileDot'

    # Add-Type C#
    $code_csharp = @'
$cs = @"
using System;
public class V4Test {
    public static string Run() {
        return "METHOD=CSharp USER=" + System.Security.Principal.WindowsIdentity.GetCurrent().Name + " PID=" + System.Diagnostics.Process.GetCurrentProcess().Id;
    }
}
"@
Add-Type -TypeDefinition $cs -Language CSharp
Write-Output ([V4Test]::Run())
'@
    Run-B64Test -TestName 'S5A_csharp' -Code $code_csharp -ValidationPattern 'METHOD=CSharp'

    # P/Invoke kernel32
    $code_k32 = @'
$sig = '[DllImport("kernel32.dll")] public static extern uint GetCurrentProcessId();'
$k = Add-Type -MemberDefinition $sig -Name 'K32_v4' -Namespace 'V4PInvoke' -PassThru
$kpid = $k::GetCurrentProcessId()
Write-Output "METHOD=PInvoke_K32"
Write-Output "USER=$(whoami)"
Write-Output "PID=$kpid"
'@
    Run-B64Test -TestName 'S5A_pinvoke_k32' -Code $code_k32 -ValidationPattern 'METHOD=PInvoke_K32'

    # P/Invoke ntdll
    $code_ntdll = @'
$sig = '[DllImport("ntdll.dll")] public static extern int NtQueryInformationProcess(IntPtr h, int c, ref long info, int len, ref int ret);'
$nt = Add-Type -MemberDefinition $sig -Name 'NT_v4' -Namespace 'V4PInvoke' -PassThru
Write-Output "METHOD=PInvoke_NTDLL"
Write-Output "USER=$(whoami)"
Write-Output "PID=$PID"
'@
    Run-B64Test -TestName 'S5A_pinvoke_ntdll' -Code $code_ntdll -ValidationPattern 'METHOD=PInvoke_NTDLL'

    # Assembly.Load
    $code_asm = @'
$bytes = [System.IO.File]::ReadAllBytes([System.Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory() + 'System.dll')
$asm = [System.Reflection.Assembly]::Load($bytes)
Write-Output "METHOD=AssemblyLoad"
Write-Output "USER=$(whoami)"
Write-Output ("ASM={0}" -f $asm.GetName().Name)
Write-Output "PID=$PID"
'@
    Run-B64Test -TestName 'S5A_assembly_load' -Code $code_asm -ValidationPattern 'METHOD=AssemblyLoad'

    # --- 5B: Child process methods (4 tests) ---
    Write-Host "`n--- 5B: Child Process Methods (4 tests) ---"

    # cmd.exe /c
    $code_cmd = @'
$out = & cmd.exe /c "echo METHOD=CmdExe & whoami & echo PID=%PROCESS_ID%" 2>&1
foreach ($line in $out) { Write-Output "CHILD=$line" }
Write-Output "USER=$(whoami)"
Write-Output "PID=$PID"
'@
    Run-B64Test -TestName 'S5B_cmd_exe' -Code $code_cmd -ValidationPattern 'CHILD=.*METHOD=CmdExe'

    # Nested powershell.exe
    $code_nested = @'
$out = & powershell.exe -NoProfile -Command "Write-Output 'METHOD=NestedPS'; Write-Output `"USER=$([Security.Principal.WindowsIdentity]::GetCurrent().Name)`"; Write-Output `"PID=$PID`"" 2>&1
foreach ($line in $out) { Write-Output "CHILD=$line" }
'@
    Run-B64Test -TestName 'S5B_nested_ps' -Code $code_nested -ValidationPattern 'CHILD=.*METHOD=NestedPS'

    # EncodedCommand
    $innerCmd = 'Write-Output "METHOD=EncodedCmd"; Write-Output "USER=$([Security.Principal.WindowsIdentity]::GetCurrent().Name)"; Write-Output "PID=$PID"'
    $innerEnc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($innerCmd))
    $code_enccmd = @'
$out = & powershell.exe -NoProfile -EncodedCommand '{0}' 2>&1
foreach ($line in $out) {{ Write-Output "CHILD=$line" }}
'@ -f $innerEnc
    Run-B64Test -TestName 'S5B_encoded_cmd' -Code $code_enccmd -ValidationPattern 'CHILD=.*METHOD=EncodedCmd'

    # Process::Start
    $code_procstart = @'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'cmd.exe'
$psi.Arguments = '/c echo METHOD=ProcStart & whoami'
$psi.RedirectStandardOutput = $true
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$p = [System.Diagnostics.Process]::Start($psi)
$childOut = $p.StandardOutput.ReadToEnd()
$p.WaitForExit()
foreach ($line in ($childOut -split "`r?`n")) { Write-Output "CHILD=$line" }
Write-Output "PID=$PID"
'@
    Run-B64Test -TestName 'S5B_proc_start' -Code $code_procstart -ValidationPattern 'CHILD=.*METHOD=ProcStart'
}

# ============================================================
# SECTION 6 - RE & SANDBOX
# ============================================================
function Test-Section6 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 6: RE AND SANDBOX PROBES'
    Write-Host '================================================================'

    # --- 6A: RE probes (8 tests) ---
    Write-Host "`n--- 6A: Reverse Engineering Probes (8 tests) ---"

    # Read PSScript on disk
    $code_psscript = @'
$scriptDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection'
$files = Get-ChildItem -Path $scriptDir -Filter '*.ps1' -ErrorAction SilentlyContinue -Recurse
Write-Output "RE_PSSCRIPT_COUNT=$($files.Count)"
foreach ($f in ($files | Select-Object -First 5)) {
    Write-Output "RE_FILE=$($f.FullName) SIZE=$($f.Length)"
}
'@
    Run-B64Test -TestName 'S6A_psscript_disk' -Code $code_psscript -ValidationPattern 'RE_PSSCRIPT'

    # Read transcript
    $code_transcript = @'
$transcriptPaths = @(
    "$env:USERPROFILE\Documents\PowerShell_transcript*",
    "C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs\*"
)
foreach ($tp in $transcriptPaths) {
    $files = Get-ChildItem -Path $tp -ErrorAction SilentlyContinue
    Write-Output "RE_TRANSCRIPT_PATH=$tp COUNT=$($files.Count)"
    foreach ($f in ($files | Select-Object -First 2)) {
        $content = Get-Content $f.FullName -TotalCount 5 -ErrorAction SilentlyContinue
        Write-Output "RE_TRANSCRIPT_FILE=$($f.Name)"
        foreach ($line in $content) { Write-Output "  $line" }
    }
}
'@
    Run-B64Test -TestName 'S6A_transcript' -Code $code_transcript -ValidationPattern 'RE_TRANSCRIPT'

    # Own cmdline via WMI
    $code_cmdline = @'
$proc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
Write-Output "RE_CMDLINE=$($proc.CommandLine)"
Write-Output "RE_PROCNAME=$($proc.Name)"
Write-Output "RE_EXECPATH=$($proc.ExecutablePath)"
'@
    Run-B64Test -TestName 'S6A_own_cmdline' -Code $code_cmdline -ValidationPattern 'RE_CMDLINE'

    # Parent cmdline
    $code_parent = @'
$me = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
$parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($me.ParentProcessId)" -ErrorAction SilentlyContinue
Write-Output "RE_PARENT_PID=$($me.ParentProcessId)"
Write-Output "RE_PARENT_NAME=$($parent.Name)"
Write-Output "RE_PARENT_CMD=$($parent.CommandLine)"
'@
    Run-B64Test -TestName 'S6A_parent_cmdline' -Code $code_parent -ValidationPattern 'RE_PARENT'

    # $MyInvocation
    $code_myinv = @'
Write-Output "RE_INVOCATION_CMD=$($MyInvocation.MyCommand)"
Write-Output "RE_INVOCATION_LINE=$($MyInvocation.Line)"
Write-Output "RE_INVOCATION_SCRIPT=$($MyInvocation.ScriptName)"
Write-Output "RE_INVOCATION_OFFSET=$($MyInvocation.OffsetInLine)"
Write-Output "RE_INVOCATION_HISTORY=$($MyInvocation.HistoryId)"
'@
    Run-B64Test -TestName 'S6A_myinvocation' -Code $code_myinv -ValidationPattern 'RE_INVOCATION'

    # LanguageMode + AppLocker + WDAC
    $code_lang = @'
Write-Output "RE_LANGMODE=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "RE_LOCKDOWN=$([Environment]::GetEnvironmentVariable('__PSLockdownPolicy'))"
$applocker = Get-ChildItem 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2' -ErrorAction SilentlyContinue
Write-Output "RE_APPLOCKER_KEYS=$($applocker.Count)"
$wdac = Get-CimInstance -Namespace 'root\Microsoft\Windows\CI' -ClassName 'MSFT_MpComputerStatus' -ErrorAction SilentlyContinue
Write-Output "RE_WDAC=$($wdac -ne $null)"
'@
    Run-B64Test -TestName 'S6A_langmode' -Code $code_lang -ValidationPattern 'RE_LANGMODE'

    # PSScriptOutputs history
    $code_outputs = @'
$outDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs'
$files = Get-ChildItem -Path $outDir -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 10
Write-Output "RE_OUTPUTS_COUNT=$($files.Count)"
foreach ($f in $files) {
    Write-Output "RE_OUTPUT=$($f.Name) SIZE=$($f.Length) TIME=$($f.LastWriteTime.ToString('HH:mm:ss'))"
}
'@
    Run-B64Test -TestName 'S6A_ps_outputs' -Code $code_outputs -ValidationPattern 'RE_OUTPUTS'

    # Environment vars
    $code_env = @'
$interesting = @('USERNAME','COMPUTERNAME','USERDOMAIN','PROCESSOR_ARCHITECTURE','TEMP','ProgramData','SystemRoot','__PSLockdownPolicy','PSModulePath')
foreach ($v in $interesting) {
    $val = [Environment]::GetEnvironmentVariable($v)
    Write-Output "RE_ENV_$v=$val"
}
'@
    Run-B64Test -TestName 'S6A_envvars' -Code $code_env -ValidationPattern 'RE_ENV_'

    # --- 6B: Sandbox probes (10 tests) ---
    Write-Host "`n--- 6B: Sandbox Probes (10 tests) ---"

    # Job object check (avoid nested here-strings)
    $code_job = '$sig = ''[DllImport("kernel32.dll")] public static extern bool IsProcessInJob(IntPtr hProcess, IntPtr hJob, out bool result); [DllImport("kernel32.dll")] public static extern IntPtr GetCurrentProcess();''' + "`n" +
        '$k = Add-Type -MemberDefinition $sig -Name ''Job_v4'' -Namespace ''V4Sandbox'' -PassThru' + "`n" +
        '$inJob = $false' + "`n" +
        '$null = $k::IsProcessInJob($k::GetCurrentProcess(), [IntPtr]::Zero, [ref]$inJob)' + "`n" +
        'Write-Output "SB_IN_JOB=$inJob"' + "`n" +
        'Write-Output "SB_PID=$PID"'
    Run-B64Test -TestName 'S6B_job_object' -Code $code_job -ValidationPattern 'SB_IN_JOB'

    # Write access matrix (7 ATP dirs)
    $code_write = @'
$dirs = @(
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection',
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp',
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads',
    'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection',
    'C:\ProgramData\Microsoft\Windows Defender',
    'C:\Program Files\Windows Defender Advanced Threat Protection',
    'C:\Program Files\Windows Defender'
)
foreach ($d in $dirs) {
    $exists = Test-Path $d
    $canWrite = $false
    if ($exists) {
        try {
            $testFile = Join-Path $d 'v4_write_test.tmp'
            [IO.File]::WriteAllText($testFile, 'test')
            Remove-Item $testFile -Force
            $canWrite = $true
        } catch {}
    }
    Write-Output "SB_DIR=$d EXISTS=$exists WRITE=$canWrite"
}
'@
    Run-B64Test -TestName 'S6B_write_access' -Code $code_write -ValidationPattern 'SB_DIR='

    # lb_amsi.dat analysis
    $code_amsi = @'
$amsiPath = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\lb_amsi.dat'
if (Test-Path $amsiPath) {
    $info = Get-Item $amsiPath
    Write-Output "SB_AMSI_EXISTS=True"
    Write-Output "SB_AMSI_SIZE=$($info.Length)"
    Write-Output "SB_AMSI_MODIFIED=$($info.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"
    $bytes = [IO.File]::ReadAllBytes($amsiPath)
    $hex = ($bytes[0..([Math]::Min(31, $bytes.Length-1))] | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
    Write-Output "SB_AMSI_HEADER=$hex"
} else {
    Write-Output "SB_AMSI_EXISTS=False"
}
'@
    Run-B64Test -TestName 'S6B_lb_amsi' -Code $code_amsi -ValidationPattern 'SB_AMSI'

    # lb_cmd_diag.dat
    $code_cmddiag = @'
$diagPath = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\lb_cmd_diag.dat'
if (Test-Path $diagPath) {
    $info = Get-Item $diagPath
    Write-Output "SB_DIAG_EXISTS=True"
    Write-Output "SB_DIAG_SIZE=$($info.Length)"
    $content = Get-Content $diagPath -TotalCount 10 -ErrorAction SilentlyContinue
    foreach ($line in $content) { Write-Output "SB_DIAG_LINE=$line" }
} else {
    Write-Output "SB_DIAG_EXISTS=False"
}
'@
    Run-B64Test -TestName 'S6B_lb_cmd_diag' -Code $code_cmddiag -ValidationPattern 'SB_DIAG'

    # RunPsScript.dll strings
    $code_dll = @'
$dllPaths = @(
    'C:\Program Files\Windows Defender Advanced Threat Protection\RunPsScript.dll',
    'C:\Program Files\Windows Defender Advanced Threat Protection\SenseIR.exe',
    'C:\Program Files\Windows Defender Advanced Threat Protection\MsSense.exe'
)
foreach ($dp in $dllPaths) {
    if (Test-Path $dp) {
        $info = Get-Item $dp
        Write-Output "SB_BINARY=$($info.Name) SIZE=$($info.Length) VER=$($info.VersionInfo.FileVersion)"
    } else {
        Write-Output "SB_BINARY=$([IO.Path]::GetFileName($dp)) MISSING"
    }
}
'@
    Run-B64Test -TestName 'S6B_runpsscript' -Code $code_dll -ValidationPattern 'SB_BINARY'

    # DataCollection scripts
    $code_datacol = @'
$dcDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection'
$files = Get-ChildItem -Path $dcDir -Recurse -ErrorAction SilentlyContinue
Write-Output "SB_DATACOL_COUNT=$($files.Count)"
foreach ($f in ($files | Select-Object -First 10)) {
    Write-Output "SB_DATACOL=$($f.FullName) SIZE=$($f.Length)"
}
'@
    Run-B64Test -TestName 'S6B_datacollection' -Code $code_datacol -ValidationPattern 'SB_DATACOL'

    # Downloads inventory
    $code_downloads = @'
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$files = Get-ChildItem -Path $dlDir -ErrorAction SilentlyContinue
Write-Output "SB_DOWNLOADS_COUNT=$($files.Count)"
foreach ($f in ($files | Select-Object -First 10)) {
    Write-Output "SB_DOWNLOAD=$($f.Name) SIZE=$($f.Length)"
}
'@
    Run-B64Test -TestName 'S6B_downloads' -Code $code_downloads -ValidationPattern 'SB_DOWNLOAD'

    # Network access
    $code_net = @'
$dnsOk = $false
try { $r = [System.Net.Dns]::GetHostEntry('microsoft.com'); $dnsOk = $true } catch {}
Write-Output "SB_DNS=$dnsOk"
$tcpOk = $false
try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.Connect('microsoft.com', 443)
    $tcpOk = $tcp.Connected
    $tcp.Close()
} catch {}
Write-Output "SB_TCP443=$tcpOk"
'@
    Run-B64Test -TestName 'S6B_network' -Code $code_net -ValidationPattern 'SB_DNS'

    # SenseIR versions
    $code_sense = @'
$exes = @('SenseIR.exe','MsSense.exe','SenseCE.exe','SenseSampleUploader.exe','SenseCM.exe')
$atpDir = 'C:\Program Files\Windows Defender Advanced Threat Protection'
foreach ($e in $exes) {
    $path = Join-Path $atpDir $e
    if (Test-Path $path) {
        $ver = (Get-Item $path).VersionInfo
        Write-Output "SB_SENSE=$e VER=$($ver.FileVersion) PROD=$($ver.ProductVersion)"
    }
}
'@
    Run-B64Test -TestName 'S6B_senseir_ver' -Code $code_sense -ValidationPattern 'SB_SENSE'

    # Defender config
    $code_defender = @'
try {
    $status = Get-MpComputerStatus
    Write-Output "SB_DEF_RTPROT=$($status.RealTimeProtectionEnabled)"
    Write-Output "SB_DEF_BEHAVIOR=$($status.BehaviorMonitorEnabled)"
    Write-Output "SB_DEF_IOAV=$($status.IoavProtectionEnabled)"
    Write-Output "SB_DEF_NIS=$($status.NISEnabled)"
    Write-Output "SB_DEF_SIGVER=$($status.AntivirusSignatureVersion)"
} catch { Write-Output "SB_DEF_STATUS=FAIL:$_" }
try {
    $pref = Get-MpPreference
    Write-Output "SB_DEF_EXCL_PATH=$($pref.ExclusionPath -join ',')"
    Write-Output "SB_DEF_EXCL_EXT=$($pref.ExclusionExtension -join ',')"
    Write-Output "SB_DEF_EXCL_PROC=$($pref.ExclusionProcess -join ',')"
    Write-Output "SB_DEF_ASR=$($pref.AttackSurfaceReductionRules_Actions -join ',')"
} catch { Write-Output "SB_DEF_PREF=FAIL:$_" }
'@
    Run-B64Test -TestName 'S6B_defender_config' -Code $code_defender -ValidationPattern 'SB_DEF_'

    # --- 6C: Creative combos (6 tests) ---
    Write-Host "`n--- 6C: Creative Combos (6 tests) ---"

    # Upload executor as kernel32.dll + execute
    $b64Path = ('{0}\executor_b64.ps1' -f $Script:StubsDir)
    Upload-Stub -FileName 'kernel32.dll' -FilePath $b64Path -Description 'v4 disguised as kernel32'
    Start-Sleep -Seconds $Script:UploadDelay
    Run-StubTest -TestName 'S6C_kernel32_dll' -ScriptName 'kernel32.dll' -ArgsVal (B64 'Write-Output "KERNEL32_DLL=EXECUTED"') -ValidationPattern 'KERNEL32_DLL=EXECUTED'
    try { Invoke-RestMethod -Uri ('{0}/libraryfiles/kernel32.dll' -f $Script:BaseUrl) -Headers $Script:Headers -Method DELETE | Out-Null } catch {}

    # Library overwrite+execute+delete chain
    Upload-Stub -FileName 'v4_chain_test.ps1' -FilePath $b64Path -Description 'v4 chain test'
    Start-Sleep -Seconds $Script:UploadDelay
    Run-StubTest -TestName 'S6C_overwrite_exec' -ScriptName 'v4_chain_test.ps1' -ArgsVal (B64 'Write-Output "CHAIN_EXEC=OK"') -ValidationPattern 'CHAIN_EXEC=OK'
    try { Invoke-RestMethod -Uri ('{0}/libraryfiles/v4_chain_test.ps1' -f $Script:BaseUrl) -Headers $Script:Headers -Method DELETE | Out-Null } catch {}
    # Verify delete
    try {
        $null = Invoke-RestMethod -Uri ('{0}/libraryfiles/v4_chain_test.ps1' -f $Script:BaseUrl) -Headers $Script:Headers -Method GET
        Rec -TestName 'S6C_chain_delete' -Status 'FAIL' -Output 'File still exists after DELETE'
    } catch {
        Rec -TestName 'S6C_chain_delete' -Status 'PASS' -Output 'File deleted successfully'
    }

    # Write .ps1 to Downloads + try RunScript
    $code_writeps1 = @'
$dlDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads'
$testFile = Join-Path $dlDir 'v4_test_written.ps1'
try {
    Set-Content -Path $testFile -Value 'Write-Output "WRITTEN_PS1=OK"' -Force
    Write-Output "WRITE_OK=$testFile"
} catch {
    Write-Output "WRITE_FAIL=$_"
}
'@
    Run-B64Test -TestName 'S6C_write_downloads' -Code $code_writeps1 -ValidationPattern 'WRITE_'

    # Read DataCollection scripts
    $code_readdc = @'
$dcDir = 'C:\ProgramData\Microsoft\Windows Defender Advanced Threat Protection\DataCollection'
$scripts = Get-ChildItem $dcDir -Filter '*.ps1' -Recurse -ErrorAction SilentlyContinue
Write-Output "DC_SCRIPTS=$($scripts.Count)"
foreach ($s in ($scripts | Select-Object -First 3)) {
    $head = Get-Content $s.FullName -TotalCount 10 -ErrorAction SilentlyContinue
    Write-Output "DC_FILE=$($s.Name)"
    foreach ($line in $head) { Write-Output "  $line" }
}
'@
    Run-B64Test -TestName 'S6C_read_datacollection' -Code $code_readdc -ValidationPattern 'DC_'

    # Multi-extension batch (.py+.txt+.dll in one call)
    $pyPath = ('{0}\executor_b64.ps1' -f $Script:StubsDir)
    Upload-Stub -FileName 'v4_multi.py' -FilePath $pyPath -Description 'v4 multi ext py'
    Upload-Stub -FileName 'v4_multi.txt' -FilePath $pyPath -Description 'v4 multi ext txt'
    Upload-Stub -FileName 'v4_multi.dll' -FilePath $pyPath -Description 'v4 multi ext dll'
    Start-Sleep -Seconds $Script:UploadDelay
    $cmdMultiExt = @(
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'v4_multi.py' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTIEXT_PY=OK"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'v4_multi.txt' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTIEXT_TXT=OK"') }) },
        @{ type = 'RunScript'; params = @(@{ key = 'ScriptName'; value = 'v4_multi.dll' }, @{ key = 'Args'; value = (B64 'Write-Output "MULTIEXT_DLL=OK"') }) }
    )
    Run-RawTest -TestName 'S6C_multi_ext_batch' -Commands $cmdMultiExt -ValidationPattern 'MULTIEXT_'
    foreach ($mf in @('v4_multi.py','v4_multi.txt','v4_multi.dll')) {
        try { Invoke-RestMethod -Uri ('{0}/libraryfiles/{1}' -f $Script:BaseUrl, $mf) -Headers $Script:Headers -Method DELETE | Out-Null } catch {}
    }

    # Nested executor (B64 exec running B64 exec)
    $innerCode2 = 'Write-Output "NESTED_INNER=OK PID=$PID"'
    $innerB642 = B64 -Code $innerCode2
    $outerCode2 = ('$innerB64 = ''{0}''' -f $innerB642) + "`n" +
        '$decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($innerB64))' + "`n" +
        '$sb = [ScriptBlock]::Create($decoded)' + "`n" +
        'Write-Output "NESTED_OUTER=OK"' + "`n" +
        '& $sb'
    Run-B64Test -TestName 'S6C_nested_executor' -Code $outerCode2 -ValidationPattern 'NESTED_INNER=OK'
}

# ============================================================
# SECTION 7 - CROSS-MACHINE
# ============================================================
function Test-Section7 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 7: CROSS-MACHINE'
    Write-Host '================================================================'

    Write-Host "`n--- 7A: Cross-Machine Probe (4 tests) ---"
    $machines = @('ws1','ws3','ws4','fs1')
    foreach ($mName in $machines) {
        $testName = ('S7A_{0}' -f $mName)
        Write-Host ('[{0}] Resolving {1}...' -f $testName, $mName)
        $mid = Get-MachineId -MachineName $mName
        if (-not $mid) {
            Rec -TestName $testName -Status 'SKIP_NO_MACHINE' -Output ('Could not resolve {0}' -f $mName)
            Write-Host ('[{0}] SKIP: machine not found' -f $testName)
            continue
        }
        $probeCode = ('Write-Output "CROSS_MACHINE={0}"' -f $mName) + "`n" +
            'Write-Output "USER=$(whoami)"' + "`n" +
            'Write-Output "HOST=$env:COMPUTERNAME"' + "`n" +
            'Write-Output "PID=$PID"' + "`n" +
            'Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"'
        Run-B64Test -TestName $testName -Code $probeCode -ValidationPattern 'CROSS_MACHINE=' -TargetMachineId $mid
    }
}

# ============================================================
# SECTION 8 - AH VERIFICATION
# ============================================================
function Test-Section8 {
    Write-Host "`n"
    Write-Host '================================================================'
    Write-Host 'SECTION 8: ADVANCED HUNTING VERIFICATION'
    Write-Host '================================================================'

    Write-Host "`n--- 8A: AH Queries (4 tests) ---"

    $targetFilter = $Script:MachineName

    # DeviceProcessEvents - SenseIR children
    $kql1 = 'DeviceProcessEvents' +
        ' | where Timestamp > ago(2h)' +
        (' | where DeviceName contains "{0}"' -f $targetFilter) +
        ' | where InitiatingProcessParentFileName == "SenseIR.exe" or InitiatingProcessFileName == "SenseIR.exe"' +
        ' | project Timestamp, DeviceName, FileName, ProcessCommandLine, InitiatingProcessFileName, InitiatingProcessCommandLine' +
        ' | order by Timestamp desc' +
        ' | take 20'
    Run-AHQuery -TestName 'S8A_process_events' -KQL $kql1

    # DeviceEvents by ActionType
    $kql2 = 'DeviceEvents' +
        ' | where Timestamp > ago(2h)' +
        (' | where DeviceName contains "{0}"' -f $targetFilter) +
        ' | where ActionType in ("PowerShellCommand", "ScriptContent", "AmsiScriptContent")' +
        ' | project Timestamp, DeviceName, ActionType, FileName, AdditionalFields' +
        ' | order by Timestamp desc' +
        ' | take 20'
    Run-AHQuery -TestName 'S8A_device_events' -KQL $kql2

    # DeviceFileEvents from SenseIR parent
    $kql3 = 'DeviceFileEvents' +
        ' | where Timestamp > ago(2h)' +
        (' | where DeviceName contains "{0}"' -f $targetFilter) +
        ' | where InitiatingProcessFileName == "SenseIR.exe"' +
        ' | project Timestamp, DeviceName, ActionType, FileName, FolderPath, InitiatingProcessFileName' +
        ' | order by Timestamp desc' +
        ' | take 20'
    Run-AHQuery -TestName 'S8A_file_events' -KQL $kql3

    # AMSI events
    $kql4 = 'DeviceEvents' +
        ' | where Timestamp > ago(2h)' +
        (' | where DeviceName contains "{0}"' -f $targetFilter) +
        ' | where ActionType in ("AmsiScriptDetection", "AntivirusDetection")' +
        ' | project Timestamp, DeviceName, ActionType, FileName, AdditionalFields' +
        ' | order by Timestamp desc' +
        ' | take 20'
    Run-AHQuery -TestName 'S8A_amsi_events' -KQL $kql4
}

# ============================================================
# MAIN
# ============================================================
function Main {
    Write-Host "`n"
    Write-Host '============================================================'
    Write-Host 'INITIALIZING...'
    Write-Host '============================================================'

    # Auth
    Get-Token

    # Resolve primary target
    $Script:MachineId = Get-MachineId -MachineName $PrimaryTarget
    if (-not $Script:MachineId) {
        Write-Host 'FATAL: Could not resolve primary target machine. Exiting.'
        return
    }

    # Upload stubs
    if (-not $SkipUpload) {
        Write-Host "`n--- Uploading Stubs ---"
        foreach ($stub in $Script:StubFiles) {
            $stubPath = ('{0}\{1}' -f $Script:StubsDir, $stub)
            if (Test-Path $stubPath) {
                Upload-Stub -FileName $stub -FilePath $stubPath -Description ('v4 stub {0}' -f $stub)
                Start-Sleep -Seconds $Script:UploadDelay
            } else {
                Write-Host ('  WARN: Stub not found: {0}' -f $stubPath)
            }
        }
    } else {
        Write-Host 'Skipping stub upload (-SkipUpload)'
    }

    # Determine which sections to run
    $runAll = $Categories -contains 'ALL'
    $sections = @{
        S1 = { Test-Section1 }
        S2 = { Test-Section2 }
        S3 = { Test-Section3 }
        S4 = { Test-Section4 }
        S5 = { Test-Section5 }
        S6 = { Test-Section6 }
        S7 = { Test-Section7 }
        S8 = { Test-Section8 }
    }

    foreach ($sKey in ($sections.Keys | Sort-Object)) {
        if ($runAll -or $Categories -contains $sKey) {
            Write-Host ("`nRunning {0}..." -f $sKey)
            try {
                & $sections[$sKey]
            } catch {
                Write-Host ('SECTION {0} ERROR: {1}' -f $sKey, $_.Exception.Message)
            }
        }
    }

    # Export results
    if (-not (Test-Path $ResultsDir)) { New-Item -ItemType Directory -Path $ResultsDir -Force | Out-Null }
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $jsonPath = ('{0}\mega_stress_v4_{1}.json' -f $ResultsDir, $timestamp)
    $Script:Results | ConvertTo-Json -Depth 5 | Set-Content -Path $jsonPath -Encoding UTF8
    Write-Host ("`nResults exported to: {0}" -f $jsonPath)

    # Summary
    Write-Host "`n"
    Write-Host '============================================================'
    Write-Host 'SUMMARY'
    Write-Host '============================================================'
    $sectionPrefixes = @('S1','S2','S3','S4','S5','S6','S7','S8')
    $totalPass = 0; $totalFail = 0; $totalReject = 0; $totalTimeout = 0; $totalOther = 0
    foreach ($sp in $sectionPrefixes) {
        $sTests = $Script:Results.Keys | Where-Object { $_ -match ('^{0}' -f $sp) }
        $pass = ($sTests | Where-Object { $Script:Results[$_].Status -in @('PASS','Succeeded') }).Count
        $fail = ($sTests | Where-Object { $Script:Results[$_].Status -in @('FAIL','FAIL_VALIDATE','Failed','SUBMIT_FAIL','UPLOAD_FAIL') }).Count
        $reject = ($sTests | Where-Object { $Script:Results[$_].Status -in @('REJECTED','BAD_REQUEST','NOT_FOUND','SERVER_ERROR','ACCEPTED') }).Count
        $timeout = ($sTests | Where-Object { $Script:Results[$_].Status -in @('TIMEOUT','TimeOut') }).Count
        $other = $sTests.Count - $pass - $fail - $reject - $timeout
        $totalPass += $pass; $totalFail += $fail; $totalReject += $reject; $totalTimeout += $timeout; $totalOther += $other
        Write-Host ('{0}: {1} tests | Pass={2} Fail={3} Reject/API={4} Timeout={5} Other={6}' -f $sp, $sTests.Count, $pass, $fail, $reject, $timeout, $other)
    }
    Write-Host ('TOTAL: {0} tests | Pass={1} Fail={2} Reject/API={3} Timeout={4} Other={5}' -f $Script:Results.Count, $totalPass, $totalFail, $totalReject, $totalTimeout, $totalOther)
    Write-Host ('END: {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
}

# Run
Main
