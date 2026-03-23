# Debug: What does executor_raw.ps1 actually receive in Args?
# Test several patterns that failed in CAT-7
$body = @{
    grant_type    = "client_credentials"
    client_id     = "38c8e1eb-13be-4d80-9310-728d782c1e37"
    client_secret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
    scope         = "https://api.securitycenter.microsoft.com/.default"
}
$t = (Invoke-RestMethod -Uri "https://login.microsoftonline.com/a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9/oauth2/v2.0/token" -Method POST -Body $body).access_token
$h = @{ Authorization = "Bearer $t"; "Content-Type" = "application/json" }

$ws1 = (Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines" -Headers $h).value |
    Where-Object { $_.computerDnsName -eq "ws1.ballpit.int" -and $_.healthStatus -eq "Active" } |
    Select-Object -First 1 -ExpandProperty id

# Use a diagnostic executor that dumps EXACTLY what it receives
$diagCode = @'
param([Parameter(Position=0)][string]$Code)
if (-not $Code -and $args[0]) { $Code = $args[0] }
Write-Output "RAW_LENGTH=$($Code.Length)"
Write-Output "RAW_FIRST50=$($Code.Substring(0,[Math]::Min(50,$Code.Length)))"
Write-Output "RAW_HEX=$(($Code[0..([Math]::Min(20,$Code.Length-1))] | ForEach-Object { [int]$_ }) -join ',')"
try {
    $sb = [ScriptBlock]::Create($Code)
    $result = & $sb 2>&1
    foreach ($line in $result) { Write-Output "EXEC_OUT=$line" }
    Write-Output "EXEC_STATUS=SUCCESS"
} catch {
    Write-Output "EXEC_STATUS=FAILED"
    Write-Output "EXEC_ERROR=$_"
}
'@

# Upload diagnostic executor
$diagPath = "$env:TEMP\diag_raw.ps1"
Set-Content -Path $diagPath -Value $diagCode -Encoding UTF8
$boundary = [Guid]::NewGuid().ToString()
$fileContent = [IO.File]::ReadAllBytes($diagPath)
$bodyLines = @("--$boundary","Content-Disposition: form-data; name=`"file`"; filename=`"diag_raw.ps1`"","Content-Type: application/octet-stream","",[Text.Encoding]::UTF8.GetString($fileContent),"--$boundary","Content-Disposition: form-data; name=`"HasParameters`"","","true","--$boundary","Content-Disposition: form-data; name=`"OverrideIfExists`"","","true","--$boundary--")
$uploadBody = $bodyLines -join "`r`n"
try {
    Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers @{Authorization="Bearer $t"} -Method POST -Body $uploadBody -ContentType "multipart/form-data; boundary=$boundary" -UseBasicParsing | Out-Null
    Write-Output "[UPLOAD] diag_raw.ps1 OK"
} catch { Write-Output "[UPLOAD] FAILED: $($_.Exception.Message)" }
Start-Sleep 10

function Test-Args {
    param([string]$TestName, [string]$ArgsValue)
    Write-Output "`n=== $TestName ==="
    Write-Output "  Sending Args: $ArgsValue"
    $body2 = @{
        Commands = @(@{ type = "RunScript"; params = @(@{key="ScriptName";value="diag_raw.ps1"},@{key="Args";value=$ArgsValue}) })
        Comment = "Debug_$TestName"
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-WebRequest -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws1/runliveresponse" -Headers $h -Method POST -Body $body2 -UseBasicParsing
        $action = ($resp.Content | ConvertFrom-Json)
        $start = Get-Date
        while (((Get-Date) - $start).TotalSeconds -lt 90) {
            Start-Sleep 10
            $check = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action.id)" -Headers $h
            if ($check.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                Write-Output "  Action: $($check.status)"
                try {
                    $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$($action.id)/GetLiveResponseResultDownloadLink(index=0)" -Headers $h
                    $content = Invoke-RestMethod -Uri $dl.value
                    $out = $content.script_output
                    if ($out) {
                        foreach ($line in ($out -split "`n")) {
                            $line = $line.Trim()
                            if ($line -match '^(RAW_|EXEC_)') { Write-Output "  $line" }
                        }
                    } else { Write-Output "  OUTPUT: empty" }
                    Write-Output "  EXIT_CODE: $($content.exit_code)"
                } catch { Write-Output "  DL: $($_.Exception.Message)" }
                break
            }
        }
    } catch {
        $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        Write-Output "  API ERROR($code)"
    }
    Start-Sleep 15
}

# Test the patterns that failed
Test-Args -TestName "semicolons" -ArgsValue '$a=1; $b=2; Write-Output ($a+$b)'
Test-Args -TestName "hashtable" -ArgsValue '@{key="val"}.key'
Test-Args -TestName "special_vars" -ArgsValue 'Write-Output "PID=$PID"'
Test-Args -TestName "try_catch" -ArgsValue 'try { throw "err" } catch { Write-Output "CAUGHT:$_" }'
