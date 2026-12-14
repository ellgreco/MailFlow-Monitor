#Requires -Version 7.2
# Parse the distributed scripts without executing administrative or network commands.
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1') {
    $tokens=$null;$errors=$null
    $null=[System.Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw "PowerShell parse error in $($file.Name): $($errors[0].Message)" }
}
Write-Host 'All distributed PowerShell files parsed successfully.'
