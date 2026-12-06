<#
.SYNOPSIS
    Checks the project: syntax, static analysis, unit tests. Touches no device.

.DESCRIPTION
    Run it with Windows PowerShell 5.1, the version the scheduled tasks use:
        powershell -ExecutionPolicy Bypass -File tests\Run-Tests.ps1

    Needs Pester 5+ and (optionally) PSScriptAnalyzer:
        Install-Module Pester -Scope CurrentUser -Force -SkipPublisherCheck
        Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$script = Join-Path $root 'Recover-eGPU.ps1'
$failed = $false

Write-Host '== Syntax =='
$tokens = $null; $errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) {
    $errors | ForEach-Object { Write-Host ("  line {0}: {1}" -f $_.Extent.StartLineNumber, $_.Message) }
    $failed = $true
}
# Windows PowerShell 5.1 reads a BOM-less file as ANSI: keep the script pure ASCII.
$nonAscii = @(Select-String -Path $script -Pattern '[^\x00-\x7F]')
if ($nonAscii.Count -gt 0) {
    $nonAscii | ForEach-Object { Write-Host ("  non-ASCII character at line {0}" -f $_.LineNumber) }
    $failed = $true
}
if (-not $failed) { Write-Host '  ok' }

Write-Host '== Static analysis =='
if (Get-Module -ListAvailable PSScriptAnalyzer) {
    $excluded = @(
        'PSAvoidUsingWriteHost',                         # console tool: host output is the point
        'PSUseShouldProcessForStateChangingFunctions',   # -DryRun plays that role
        'PSUseSingularNouns',
        'PSAvoidUsingEmptyCatchBlock',                   # best-effort logging / notification
        'PSUseBOMForUnicodeEncodedFile'
    )
    $findings = @(Invoke-ScriptAnalyzer -Path $script -Severity Warning, Error -ExcludeRule $excluded)
    if ($findings.Count -gt 0) {
        $findings | ForEach-Object { Write-Host ("  line {0} [{1}] {2}" -f $_.Line, $_.RuleName, $_.Message) }
        $failed = $true
    }
    else { Write-Host '  ok' }
}
else { Write-Host '  skipped (PSScriptAnalyzer not installed)' }

Write-Host '== Unit tests =='
$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester -or $pester.Version.Major -lt 5) {
    Write-Host '  Pester 5 or later is required (see the header of this file).'
    exit 1
}
Import-Module Pester -MinimumVersion 5.0.0
$config = New-PesterConfiguration
$config.Run.Path = $PSScriptRoot
$config.Run.PassThru = $true
$config.Output.StackTraceVerbosity = 'FirstLine'
$result = Invoke-Pester -Configuration $config
if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') { $failed = $true }

if ($failed) { Write-Host 'CHECKS FAILED'; exit 1 }
Write-Host 'ALL CHECKS PASSED'
exit 0
