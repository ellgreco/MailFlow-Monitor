#Requires -Version 7.2
# Cache freshness, configuration changes and failed DNS workers must not alter mail status.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/StatusPublication.ps1')
. (Join-Path $PSScriptRoot '../lib/DnsScheduling.ps1')
. (Join-Path $PSScriptRoot '../lib/ParallelWorkers.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mailflow-dns-schedule-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
$testId = [guid]::NewGuid().ToString('D')
$DnsSettings = @{ Enabled=$true; Domains=@('example.com','example.org'); IntervalMinutes=15; TimeoutSeconds=5; MaxConcurrency=4; MaxRunSeconds=120 }
$DashboardSettings = @{ IntervalMinutes=10 }
$now = [datetimeoffset]'2026-12-04T19:00:00Z'
function New-FixtureSnapshot {
    $domains = @(foreach ($name in $DnsSettings.Domains) {
        $items = @{}
        foreach ($kind in @('MX','SPF','DMARC')) { $items[$kind]=@{Status='Passed';Code='Fixture';Detail='Fixture';DurationSeconds=0.1;CheckedUtc=$now.ToString('o')} }
        @{Domain=$name;Status='Operational';CheckedUtc=$now.ToString('o');Checks=$items;Records=@()}
    })
    return @{Enabled=$true;Status='Operational';CheckedUtc=$now.AddSeconds(-1).ToString('o');FinishedUtc=$now.ToString('o');Domains=$domains}
}
function Write-Log($Message,$Level) {}
function Get-Elapsed($Watch) { 0.1 }
try {
    $snapshot = New-FixtureSnapshot
    Set-DnsSnapshotExpiry $snapshot $DnsSettings $DashboardSettings
    if ([datetimeoffset]$snapshot.ExpiresUtc -ne [datetimeoffset]'2026-12-05T06:02:30Z') { throw 'DNS freshness must respect the overnight monitoring pause.' }
    $dstSnapshot=New-FixtureSnapshot
    $dstSnapshot.FinishedUtc='2026-03-28T19:00:00Z'
    Set-DnsSnapshotExpiry $dstSnapshot $DnsSettings $DashboardSettings
    if ([datetimeoffset]$dstSnapshot.ExpiresUtc -ne [datetimeoffset]'2026-03-29T05:02:30Z') { throw 'DNS next scheduled scan must respect the daylight-saving transition.' }
    Save-DnsCachedSnapshot $DnsSettings $temp $snapshot
    if (-not (Get-DnsCachedSnapshot $DnsSettings $temp $now.AddMinutes(14))) { throw 'Fresh DNS observations were not retained.' }
    if (Get-DnsCachedSnapshot $DnsSettings $temp $now.AddMinutes(15)) { throw 'DNS scan must be due at its minimum interval.' }
    $changed = $DnsSettings.Clone(); $changed.Domains=@('example.net')
    if (Get-DnsCachedSnapshot $changed $temp $now) { throw 'Changed domains reused old DNS observations.' }
    $changed = $DnsSettings.Clone(); $changed.TimeoutSeconds=6
    if (Get-DnsCachedSnapshot $changed $temp $now) { throw 'Changed DNS settings reused an old observation.' }
    if (Get-DnsCachedSnapshot $DnsSettings $temp $now.AddMinutes(-1)) { throw 'Future cache timestamps were accepted.' }
    $cache = Get-Content -LiteralPath (Join-Path $temp 'dns-latest.json') -Raw | ConvertFrom-Json -AsHashtable
    $cache.Snapshot.Domains[0].Checks.MX.Status='Unknown'
    Write-Atomic (Join-Path $temp 'dns-latest.json') ($cache | ConvertTo-Json -Depth 15)
    if (Get-DnsCachedSnapshot $DnsSettings $temp $now) { throw 'Incomplete DNS results must retry on the next run.' }
    [IO.File]::WriteAllText((Join-Path $temp 'dns-latest.json'),'invalid json')
    if (Get-DnsCachedSnapshot $DnsSettings $temp $now) { throw 'Broken cache must be ignored.' }
    $disabled=New-DnsUnavailableSnapshot @{Enabled=$false}
    if ($disabled.Status -ne 'Disabled' -or $disabled.Domains.Count) { throw 'Disabled DNS must not fabricate observations.' }

    $LogDirectory=$temp; $workerDir=Join-Path $temp 'worker'; $null=New-Item -ItemType Directory -Path $workerDir
    $MailboxId=[guid]::NewGuid().ToString('D'); $ClientId=[guid]::NewGuid()
    $checks=[ordered]@{}
    foreach ($name in (Get-ServiceStatusCheckNames)) { $checks[$name]=@{Status='Passed';DurationSeconds=0.2} }
    $unchanged=$checks | ConvertTo-Json -Depth 10 -Compress
    $result=@{Diagnostics=[Collections.Generic.List[object]]::new();Workers=@{};Dns=$null}
    $report=@{TestId=$testId;WorkerRole='DNS';MailboxId=$MailboxId;ClientId=$ClientId.ToString('D');WorkerComplete=$true;Checks=@{};DnsFingerprint=(Get-DnsSettingsFingerprint $DnsSettings);Dns=(New-FixtureSnapshot)}
    [IO.File]::WriteAllText((Join-Path $workerDir 'DNS.json'),($report | ConvertTo-Json -Depth 15))
    $state=@{StartedUtc=$now.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew();Process=@{ExitCode=0}}
    Merge-ServiceWorker DNS $state Completed
    if ($result.Dns.Status -ne 'Operational' -or -not $result.Dns.ExpiresUtc) { throw 'Complete DNS snapshot was not accepted.' }
    Merge-ServiceWorker DNS $state TimedOut 'DNS deadline exceeded.'
    if ($result.Dns.Status -ne 'Unknown' -or $result.Dns.Domains[0].Checks.MX.Status -ne 'Timeout') { throw 'Timed-out DNS worker retained a healthy observation.' }
    $report.DnsFingerprint='different'
    [IO.File]::WriteAllText((Join-Path $workerDir 'DNS.json'),($report | ConvertTo-Json -Depth 15))
    Merge-ServiceWorker DNS $state Completed
    if ($result.Dns.Status -ne 'Unknown') { throw 'A DNS result with different settings was accepted.' }
    $report.DnsFingerprint=Get-DnsSettingsFingerprint $DnsSettings
    $report.Dns.Domains[0].Remove('Checks')
    [IO.File]::WriteAllText((Join-Path $workerDir 'DNS.json'),($report | ConvertTo-Json -Depth 15))
    Merge-ServiceWorker DNS $state Completed
    if ($result.Dns.Status -ne 'Unknown') { throw 'A malformed DNS checkpoint was accepted.' }
    Set-UnstartedWorkerChecks DNS Failed 'Launch failed.'
    if ($result.Dns.Status -ne 'Unknown') { throw 'Failed DNS startup must remain unavailable.' }
    if (($checks | ConvertTo-Json -Depth 10 -Compress) -cne $unchanged -or (Get-OverallServiceResult $checks).Status -ne 'Operational') { throw 'DNS outcomes changed mail delivery results.' }
    Write-Host 'DNS schedule, private cache, worker deadline and mail-isolation checks passed.'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
