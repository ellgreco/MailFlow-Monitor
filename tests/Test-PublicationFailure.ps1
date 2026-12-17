#Requires -Version 7.2
# Run the coordinator with synthetic checks and a broken HTML template.
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$temp=Join-Path ([IO.Path]::GetTempPath()) ('monitor-publication-'+[guid]::NewGuid())
$null=New-Item -ItemType Directory -Path $temp
try {
    Copy-Item (Join-Path $root 'lib') $temp -Recurse
    $lib=Join-Path $temp 'lib'
    # Replace the worker launcher entirely. No worker can contact a service.
    [IO.File]::WriteAllText((Join-Path $lib 'ParallelWorkers.ps1'),@'
function Invoke-ParallelMonitoring {
    foreach ($key in $checks.Keys) { Set-Check $key Passed 'PRIVATE_TEST_MARKER' 0.1 }
}
'@)
    $private=Join-Path $temp 'log'
    $public=Join-Path $temp 'status'
    $secret=ConvertTo-SecureString 'fixture' -AsPlainText -Force
    $options=@{
        SmtpServer='fixture.invalid'; SmtpCredential=[pscredential]::new('fixture',$secret)
        FromAddress='sender@example.invalid'; ToAddress='monitor@example.invalid'
        TenantId=[guid]::NewGuid(); ClientId=[guid]::NewGuid(); ClientSecret=$secret
        MailboxId=[guid]::NewGuid().ToString(); LogDirectory=$private; StatusDirectory=$public
    }
    $engine=Join-Path $lib 'Invoke-MailServices.ps1'
    & $engine @options *> $null
    if ($LASTEXITCODE -ne 0) { throw 'Baseline publication failed.' }
    $path=Join-Path $public 'status.json'
    $good=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $stats=[IO.File]::ReadAllText((Join-Path $public 'stats.json'))
    [IO.File]::AppendAllText((Join-Path $lib 'status-template.html'),'{{INVALID_TEST_FIELD}}')
    & $engine @options *> $null
    if ($LASTEXITCODE -ne 5) { throw 'Broken template did not cause publication failure.' }
    $raw=[IO.File]::ReadAllText($path)
    $failed=$raw | ConvertFrom-Json
    $latest=Get-Content -LiteralPath (Join-Path $private 'latest.json') -Raw | ConvertFrom-Json
    if ($good.Status -ne 'Operational' -or -not $good.LastSuccessfulUtc -or
        $latest.ExitCode -ne 5 -or $failed.Status -ne 'Failed' -or $failed.EndToEnd.Status -ne 'Unknown' -or
        [datetimeoffset]$failed.FinishedUtc -ne [datetimeoffset]$latest.FinishedUtc -or
        [datetimeoffset]$failed.LastSuccessfulUtc -ne [datetimeoffset]$good.LastSuccessfulUtc -or
        $raw.Contains('PRIVATE_TEST_MARKER') -or $raw.Contains($options.MailboxId) -or
        [IO.File]::ReadAllText((Join-Path $public 'stats.json')) -cne $stats) {
        throw 'Public failure status, privacy, history or prior success changed unexpectedly.'
    }
    Write-Host 'Failed HTML rendering reports failure and retains the previous success.'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
