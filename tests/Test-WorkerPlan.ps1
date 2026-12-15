#Requires -Version 7.2
# Offline dependency/ownership verification and checkpoint merge test.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../lib/ParallelWorkers.ps1')
$roles=@('SMTP','GraphMail','IMAP','Calendar','Contacts','Transport','TenantQueue','Quarantine','Cleanup')
$owned=@($roles | ForEach-Object { Get-WorkerChecks $_ })
if ($owned.Count -ne 21 -or @($owned | Sort-Object -Unique).Count -ne 21) { throw 'Checks must have exactly one owner.' }
$queueChecks=@(Get-WorkerChecks TenantQueue)
if ('TransportPending' -in @(Get-WorkerChecks Transport) -or $queueChecks.Count -ne 2 -or
    'TransportPending' -notin $queueChecks -or 'TenantQueueQuery' -notin $queueChecks) { throw 'Pending age must belong only to the queue worker.' }
foreach ($role in @('SMTP','Calendar','Contacts','Transport','TenantQueue','Quarantine')) { if (@(Get-WorkerDependencies $role).Count) { throw "Independent worker has a dependency: $role" } }
if (@(Get-WorkerChecks DNS).Count -or @(Get-WorkerDependencies DNS).Count) { throw 'DNS must have no delivery check ownership or mailbox dependencies.' }
foreach ($role in @('GraphMail','IMAP')) { if ((@(Get-WorkerDependencies $role) -join ',') -ne 'SMTP') { throw "Unexpected dependency for $role" } }
if ((@(Get-WorkerDependencies Cleanup) -join ',') -ne 'SMTP,GraphMail,IMAP') { throw 'Cleanup must await both mail protocol workers.' }
# Partial checkpoint from a killed Calendar worker must not corrupt other checks.
$testId=[guid]::NewGuid().ToString('D');$MailboxId=[guid]::NewGuid().ToString('D');$ClientId=[guid]::NewGuid();$workerDir=Join-Path ([IO.Path]::GetTempPath()) ('mailflow-fixture-'+$testId)
$null=New-Item -ItemType Directory -Path $workerDir
try {
    $checks=[ordered]@{};foreach ($k in $owned) { $checks[$k]=@{Status='Pending'} };$checks.IMAPMail.Status='Passed'
    $result=@{Diagnostics=[Collections.Generic.List[object]]::new();Lifecycle=@{};Workers=@{}}
    $report=@{TestId=$testId;WorkerRole='Calendar';MailboxId=$MailboxId;ClientId=$ClientId.ToString('D');Checks=@{CalendarCreate=@{Status='Passed'};Calendar=@{Status='Passed'}};Lifecycle=@{Calendar=@{Created=$true;Verified=$true;Deleted=$false}};WorkerComplete=$false}
    [IO.File]::WriteAllText((Join-Path $workerDir 'Calendar.json'),($report|ConvertTo-Json -Depth 10))
    function Set-Check($Name,$State,$Detail,$Seconds) { $checks[$Name].Status=$State; $checks[$Name].Detail=$Detail }
    function Write-Log($Message,$Level) {}
    function Get-Elapsed($Watch) { 1.0 }
    Merge-ServiceWorker Calendar @{StartedUtc=[datetimeoffset]::UtcNow.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew()} TimedOut
    if ($checks.CalendarCreate.Status -ne 'Passed' -or $checks.Calendar.Status -ne 'Passed' -or $checks.CalendarDelete.Status -ne 'Timeout' -or $checks.IMAPMail.Status -ne 'Passed' -or $result.Workers.Calendar.State -ne 'TimedOut') { throw 'Incorrect isolated worker checkpoint recovery.' }
    $report.WorkerRole='TenantQueue'
    $report.Checks=@{TenantQueueQuery=@{Status='Passed'};TransportPending=@{Status='Passed'}}
    $report.TenantQueue=@{PendingMessages=3}
    [IO.File]::WriteAllText((Join-Path $workerDir 'TenantQueue.json'),($report|ConvertTo-Json -Depth 10))
    $limitReason='TenantQueue reached the worker limit (120 s) after 120.2 s of worker runtime.'
    Merge-ServiceWorker TenantQueue @{StartedUtc=[datetimeoffset]::UtcNow.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew()} TimedOut $limitReason
    if ($result.TenantQueue -or $checks.TenantQueueQuery.Status -ne 'Timeout' -or $checks.TenantQueueQuery.Detail -ne $limitReason -or
        $checks.TransportPending.Status -ne 'Skipped') { throw 'A timed-out scan must retain its reason, publish no count and leave pending age unavailable.' }
    # A completed failed query cannot retain a stale count or a stale age pass.
    $report.WorkerComplete=$true
    $report.Checks=@{TenantQueueQuery=@{Status='Failed'};TransportPending=@{Status='Passed'}}
    [IO.File]::WriteAllText((Join-Path $workerDir 'TenantQueue.json'),($report|ConvertTo-Json -Depth 10))
    $result.TenantQueue=@{PendingMessages=99}
    Merge-ServiceWorker TenantQueue @{StartedUtc=[datetimeoffset]::UtcNow.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew();Process=@{ExitCode=0}} Completed
    if ($result.TenantQueue -or $checks.TenantQueueQuery.Status -ne 'Failed' -or $checks.TransportPending.Status -ne 'Skipped') { throw 'Failed queue query retained counts or a pending-age pass.' }
    $report.Checks=@{TenantQueueQuery=@{Status='Passed'};TransportPending=@{Status='Failed'}}
    $report.TenantQueue=@{Complete=$true;WindowKind='Rolling';LookbackMinutes=60;PendingMessages=3;PendingRecipients=4;Stuck=2}
    [IO.File]::WriteAllText((Join-Path $workerDir 'TenantQueue.json'),($report|ConvertTo-Json -Depth 10))
    Merge-ServiceWorker TenantQueue @{StartedUtc=[datetimeoffset]::UtcNow.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew();Process=@{ExitCode=0}} Completed
    if ($result.TenantQueue.PendingMessages -ne 3 -or $result.TenantQueue.Stuck -ne 2 -or $checks.TenantQueueQuery.Status -ne 'Passed' -or
        $checks.TransportPending.Status -ne 'Failed') { throw 'A complete queue lost its independent query and pending-age outcomes.' }

    # These coordinator paths never reach checkpoint merging.
    $LogDirectory=$workerDir
    $TraceSettings=@{Enabled=$true}
    function Set-UnixOutputMode($Path,$Mode) {}
    function Write-FailureDiagnostic($Service,$Stage,$Record) {}
    function Confirm-ImapCorrelation {}
    function Start-ServiceWorker($Role,$DeadlineUtc) {
        $script:startedRoles.Add($Role)
        if ($script:fixtureMode -eq 'ExpiredBeforeQueue' -and $Role -eq 'SMTP') { Start-Sleep -Milliseconds 1100 }
        throw 'Fixture worker launch failed.'
    }
    foreach ($mode in @('StartFailure','ExpiredBeforeQueue')) {
        $script:fixtureMode=$mode
        $script:startedRoles=[Collections.Generic.List[string]]::new()
        foreach ($key in $owned) { $checks[$key]=@{Status='Pending'} }
        $result.TenantQueue=$null
        $DashboardSettings=@{MaxRunSeconds=$(if ($mode -eq 'ExpiredBeforeQueue') {31} else {90})}
        Invoke-ParallelMonitoring
        $expected=if ($mode -eq 'ExpiredBeforeQueue') {'Timeout'} else {'Failed'}
        if ($checks.TenantQueueQuery.Status -ne $expected -or $checks.TransportPending.Status -ne 'Skipped' -or $result.TenantQueue) {
            throw "An unstarted queue exposed an age result: $mode."
        }
        if (($mode -eq 'StartFailure') -ne $script:startedRoles.Contains('TenantQueue')) { throw 'Coordinator fixture missed its intended launch path.' }
    }
} finally { Remove-Item -LiteralPath $workerDir -Recurse -Force }
Write-Host 'Offline worker plan and checkpoint fixtures passed.'
