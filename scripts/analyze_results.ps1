#Requires -Version 5.1
<#
.SYNOPSIS
    Analyze ultimate_stress.ps1 JSON results - gap detection + regression check.
.DESCRIPTION
    Parses latest (or specified) JSON from tests/results/, reports per-section
    PASS/FAIL/SKIP counts, identifies regressions vs prior run, and outputs
    actionable expansion candidates.
.NOTES
    Authorized security research - Alex Kefallonitis, MSRC disclosure.
#>
param(
    [string]$ResultsDir = "$PSScriptRoot\..\tests\results",
    [string]$SpecificFile = '',      # Analyze a specific JSON instead of latest
    [string]$CompareWith = ''        # Compare against a specific prior JSON
)

$ErrorActionPreference = 'Continue'

# Find latest JSON
if ($SpecificFile -and (Test-Path $SpecificFile)) {
    $latestFile = $SpecificFile
} else {
    $jsons = Get-ChildItem $ResultsDir -Filter 'ultimate_stress_*.json' -EA SilentlyContinue | Sort-Object LastWriteTime -Descending
    if (-not $jsons) { Write-Error "No result JSONs found in $ResultsDir"; exit 1 }
    $latestFile = $jsons[0].FullName
}

Write-Host "============================================================"
Write-Host "RESULTS ANALYSIS: $(Split-Path $latestFile -Leaf)"
Write-Host "============================================================"
Write-Host ''

$data = Get-Content $latestFile -Raw | ConvertFrom-Json
$tests = $data.PSObject.Properties

# Per-section aggregation
$sections = [ordered]@{}
$findings = @{}

foreach ($t in $tests) {
    $id = $t.Name
    $val = $t.Value
    $sec = if ($id -match '^(\d+)\.') { $Matches[1] } else { '?' }

    if (-not $sections[$sec]) { $sections[$sec] = @{pass=0;fail=0;skip=0;timeout=0;total=0;tests=@()} }
    $sections[$sec].total++
    $sections[$sec].tests += $id

    $status = $val.Status
    if ($status -match '^PASS|ACCEPTED|ZERO_EVENTS|EXTENSION_ACCEPTED|DETECTION_GAPS|COMMENT_ACCEPTED|PASS_TRAVERSAL') { $sections[$sec].pass++ }
    elseif ($status -match '^SKIP') { $sections[$sec].skip++ }
    elseif ($status -match 'TIMEOUT') { $sections[$sec].timeout++ }
    else { $sections[$sec].fail++ }
}

# Section names
$sectionNames = @{
    '0'='Preflight/Upload'; '1'='Context Baseline'; '2'='API Fuzzing'; '3'='Args Fuzzing';
    '4'='Injection Chain'; '5'='Sandbox Bypass'; '6'='DLL RE'; '7'='AH Detection Gap';
    '8'='Cross-Machine'; '9'='Env Integrity'; '10'='Transcript'; '11'='Direct Methods';
    '12'='Indirect Methods'; '13'='Multi-Command'; '14'='Expansion F61-F68'
}

Write-Host 'PER-SECTION RESULTS'
Write-Host '-------------------'
foreach ($sec in $sections.Keys) {
    $d = $sections[$sec]
    $name = if ($sectionNames[$sec]) { $sectionNames[$sec] } else { 'Unknown' }
    $bar = ('=' * $d.pass) + ('X' * $d.fail) + ('.' * $d.skip) + ('?' * $d.timeout)
    Write-Host ("  S{0,2} {1,-22} [{2}] P={3} F={4} S={5} T={6}" -f $sec, $name, $bar, $d.pass, $d.fail, $d.skip, $d.timeout)
}

$totalPass = ($sections.Values | Measure-Object -Property pass -Sum).Sum
$totalFail = ($sections.Values | Measure-Object -Property fail -Sum).Sum
$totalSkip = ($sections.Values | Measure-Object -Property skip -Sum).Sum
$totalTests = ($sections.Values | Measure-Object -Property total -Sum).Sum
Write-Host ''
Write-Host "TOTAL: $totalTests tests | PASS=$totalPass FAIL=$totalFail SKIP=$totalSkip"
Write-Host "Success rate: $([Math]::Round($totalPass/$totalTests*100,1))%"

# FAIL analysis
Write-Host ''
Write-Host 'FAILURES (action needed)'
Write-Host '------------------------'
$failures = $tests | Where-Object { $_.Value.Status -match '^FAIL|SUBMIT_FAIL|UNEXPECTED' }
if ($failures) {
    foreach ($f in $failures) {
        $output = if ($f.Value.Output) { $f.Value.Output.Substring(0,[Math]::Min(80,$f.Value.Output.Length)) } else { 'no output' }
        Write-Host "  $($f.Name): $($f.Value.Status) | $output"
    }
} else { Write-Host '  None! All tests passed or skipped.' }

# FAIL_NO_MATCH specifically
Write-Host ''
Write-Host 'FAIL_NO_MATCH (payload adjustment candidates)'
Write-Host '----------------------------------------------'
$noMatch = $tests | Where-Object { $_.Value.Status -eq 'FAIL_NO_MATCH' }
if ($noMatch) {
    foreach ($nm in $noMatch) {
        Write-Host "  $($nm.Name): output did not match expected pattern"
    }
} else { Write-Host '  None.' }

# Regression check
if ($CompareWith -and (Test-Path $CompareWith)) {
    Write-Host ''
    Write-Host 'REGRESSION CHECK'
    Write-Host '-----------------'
    $prior = Get-Content $CompareWith -Raw | ConvertFrom-Json
    $regressions = 0
    foreach ($t in $tests) {
        $priorVal = $prior.PSObject.Properties[$t.Name]
        if ($priorVal -and $priorVal.Value.Status -match '^PASS' -and $t.Value.Status -notmatch '^PASS') {
            Write-Host "  REGRESSION: $($t.Name) was $($priorVal.Value.Status) now $($t.Value.Status)"
            $regressions++
        }
    }
    if ($regressions -eq 0) { Write-Host '  No regressions detected.' }
    else { Write-Host "  $regressions regressions found!" }
}

# Expansion candidates
Write-Host ''
Write-Host 'EXPANSION CANDIDATES'
Write-Host '--------------------'
$passedTests = $tests | Where-Object { $_.Value.Status -match '^PASS' }
foreach ($p in $passedTests) {
    $out = $p.Value.Output
    if ($out -match 'WRITABLE=TRUE|WRITE=True|CWD_WRITABLE=TRUE') {
        Write-Host "  [WRITABLE] $($p.Name) - writable path found, potential for file-based attacks"
    }
    if ($out -match 'HIJACK|SIDELOAD|DELAY_LOAD') {
        Write-Host "  [HIJACK]   $($p.Name) - DLL hijack/sideload opportunity"
    }
    if ($out -match 'NOT_FOUND.*AMSI|ABSENT.*AMSI') {
        Write-Host "  [NO_AMSI]  $($p.Name) - AMSI absent, unscanned execution"
    }
}

Write-Host ''
Write-Host '============================================================'
Write-Host 'Analysis complete. Use results to update docs and expand tests.'
Write-Host '============================================================'
