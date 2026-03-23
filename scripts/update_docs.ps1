#Requires -Version 5.1
<#
.SYNOPSIS
    Auto-update documentation with evidence from latest test results.
.DESCRIPTION
    Parses latest JSON from tests/results/ and updates evidence markers
    in docs/DIRECT_EXEC_REPORT.md, docs/BOUNTY_REPORT.md, and docs/SUMMARY_MATRIX.md.
    Evidence markers: <!-- EVIDENCE_START FXX --> ... <!-- EVIDENCE_END FXX -->
.NOTES
    Authorized security research - Alex Kefallonitis, MSRC disclosure.
#>
param(
    [string]$ResultsDir = "$PSScriptRoot\..\tests\results",
    [string]$DocsDir    = "$PSScriptRoot\..\docs",
    [string]$SpecificFile = ''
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
Write-Host "DOCS UPDATE from: $(Split-Path $latestFile -Leaf)"
Write-Host "============================================================"

$data = Get-Content $latestFile -Raw | ConvertFrom-Json

# Finding → test ID mapping
$findingMap = @{
    'F45' = @('4.01_semi_whoami','4.02_semi_multi','4.03_semi_filewrite','4.05_semi_iex','4.06_semi_variable','4.07_pipe_inject','4.08_zero_upload_recon','1.01_whoami')
    'F46' = @('9.06a_autoload_plant','9.06b_autoload_trigger')
    'F47' = @('9.01_dc_sig_bypass')
    'F48' = @('9.04a_cim_plant','9.04b_cim_trigger')
    'F49' = @('9.05a_types_plant','9.05b_types_trigger')
    'F50' = @('5.05_clm_flag_unimplemented','5.06_sig_flag_unimplemented')
    'F51' = @('2.12_path_traversal','2.13_null_byte')
    'F52' = @('3.01_semicolon','3.02_pipe','3.03_subexpr','3.04_variable','3.05_backtick','3.06_parens','3.07_braces','3.08_dquote','3.09_squote','3.11_ampersand')
    'F53' = @('5.03_execpol_bypass','6.01_wrapper_template')
    'F54' = @('5.07_extension_bypass','13.06_ext_py','13.07_ext_txt')
    'F55' = @('5.02_amsi_not_loaded','6.02_amsi_import_absent')
    'F56' = @('5.01_langmode_full','6.01_wrapper_template')
    'F57' = @('9.02_dc_integrity_absent')
    'F58' = @('9.03_modpath_writable')
    'F59' = @('6.10_dll_hijack_candidates')
    'F60' = @('10.03_transcript_forgery','10.02_transcript_leak')
    'F61' = @('14.01_wrapper_extract')
    'F62' = @('14.02_dll_plant')
    'F63' = @('14.03_wdac_bypass')
    'F64' = @('14.04_etw_status')
    'F65' = @('14.05_hash_calc')
    'F66' = @('14.06_ifeo')
    'F67' = @('14.07_getfile_traversal')
    'F68' = @('14.08_comment_inject')
}

# Build evidence per finding
$evidence = @{}
foreach ($finding in $findingMap.Keys) {
    $testIds = $findingMap[$finding]
    $evidenceLines = @()
    foreach ($tid in $testIds) {
        $val = $data.PSObject.Properties[$tid]
        if ($val) {
            $status = $val.Value.Status
            $output = if ($val.Value.Output) { $val.Value.Output } else { 'no output' }
            # Truncate long outputs
            if ($output.Length -gt 200) { $output = $output.Substring(0,200) + '...' }
            $evidenceLines += "- **${tid}**: ${status} - ${output}"
        }
    }
    $passCount = ($testIds | Where-Object { $data.PSObject.Properties[$_] -and $data.PSObject.Properties[$_].Value.Status -match '^PASS' }).Count
    $evidence[$finding] = @{
        Lines = $evidenceLines
        PassCount = $passCount
        TotalCount = $testIds.Count
        Summary = "$passCount/$($testIds.Count) tests PASS"
    }
}

# Update each doc file
$docFiles = @(
    (Join-Path $DocsDir 'DIRECT_EXEC_REPORT.md'),
    (Join-Path $DocsDir 'BOUNTY_REPORT.md'),
    (Join-Path $DocsDir 'SUMMARY_MATRIX.md')
)

$updatedCount = 0
foreach ($docFile in $docFiles) {
    if (-not (Test-Path $docFile)) { Write-Host "[SKIP] $docFile not found"; continue }
    $content = Get-Content $docFile -Raw
    $modified = $false

    foreach ($finding in $evidence.Keys) {
        $startMarker = "<!-- EVIDENCE_START $finding -->"
        $endMarker = "<!-- EVIDENCE_END $finding -->"

        if ($content -match [regex]::Escape($startMarker)) {
            $replacement = "$startMarker`n`n**Evidence** ($(Split-Path $latestFile -Leaf), $($evidence[$finding].Summary)):`n$($evidence[$finding].Lines -join "`n")`n`n$endMarker"
            $pattern = [regex]::Escape($startMarker) + '[\s\S]*?' + [regex]::Escape($endMarker)
            $content = [regex]::Replace($content, $pattern, $replacement)
            $modified = $true
            Write-Host "  [UPDATED] $finding in $(Split-Path $docFile -Leaf)"
        }
    }

    if ($modified) {
        [IO.File]::WriteAllText($docFile, $content)
        $updatedCount++
        Write-Host ('SAVED: ' + (Split-Path $docFile -Leaf))
    } else {
        Write-Host ('NO_MARKERS: ' + (Split-Path $docFile -Leaf) + ' - add EVIDENCE_START/END markers to enable auto-update')
    }
}

# Summary report
Write-Host ''
Write-Host 'EVIDENCE SUMMARY'
Write-Host '-----------------'
foreach ($f in ($evidence.Keys | Sort-Object)) {
    $e = $evidence[$f]
    $icon = if ($e.PassCount -gt 0) { 'OK' } else { '--' }
    Write-Host "  $f [$icon] $($e.Summary)"
}

Write-Host ''
Write-Host "Updated $updatedCount doc files. Run after each test to keep docs current."
Write-Host '============================================================'
