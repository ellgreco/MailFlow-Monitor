#Requires -Version 7.2
<#
.SYNOPSIS
  Run the offline regression suites in isolated PowerShell processes.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
$pwsh = (Get-Process -Id $PID).Path
$node = (Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$failures = [Collections.Generic.List[string]]::new()
$count = 0

Write-Host "PowerShell $($PSVersionTable.PSVersion); Node $(& $node --version)"
Push-Location $root
try {
    # A fresh process prevents module/class state from leaking between suites.
    foreach ($test in @(Get-ChildItem (Join-Path $root 'tests') -Filter 'Test-*.ps1' -File | Sort-Object Name)) {
        Write-Host "Running $($test.Name)"
        & $pwsh -NoLogo -NoProfile -NonInteractive -File $test.FullName
        if ($LASTEXITCODE -ne 0) { $failures.Add($test.Name) }
        $count++
    }
    foreach ($test in @(Get-ChildItem (Join-Path $root 'tests') -Filter '*.cjs' -File | Sort-Object Name)) {
        Write-Host "Running $($test.Name)"
        & $node $test.FullName
        if ($LASTEXITCODE -ne 0) { $failures.Add($test.Name) }
        $count++
    }
} finally {
    Pop-Location
}

if ($count -eq 0) { throw 'No offline regression suites were found.' }
if ($failures.Count -gt 0) { throw "Failed suites: $($failures -join ', ')" }
Write-Host "All $count offline regression suites passed."
