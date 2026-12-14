#Requires -Version 7.2
# Offline dependency/ownership verification and checkpoint merge test.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../lib/ParallelWorkers.ps1')
$roles=@('SMTP','GraphMail','IMAP','Calendar','Contacts','Transport','TenantQueue','Quarantine','Cleanup')
$owned=@($roles | ForEach-Object { Get-WorkerChecks $_ })
if ($owned.Count -ne 21 -or @($owned | Sort-Object -Unique).Count -ne 21) { throw 'Checks must have exactly one owner.' }
foreach ($role in @('SMTP','Calendar','Contacts','Transport','TenantQueue','Quarantine')) { if (@(Get-WorkerDependencies $role).Count) { throw "Independent worker has a dependency: $role" } }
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
    $report.Checks=@{TenantQueueQuery=@{Status='Passed'}}
    $report.TenantQueue=@{PendingMessages=3}
    [IO.File]::WriteAllText((Join-Path $workerDir 'TenantQueue.json'),($report|ConvertTo-Json -Depth 10))
    $limitReason='TenantQueue reached the worker limit (120 s) after 120.2 s of worker runtime.'
    Merge-ServiceWorker TenantQueue @{StartedUtc=[datetimeoffset]::UtcNow.ToString('o');Clock=[Diagnostics.Stopwatch]::StartNew()} TimedOut $limitReason
    if ($result.TenantQueue -or $checks.TenantQueueQuery.Status -ne 'Timeout' -or $checks.TenantQueueQuery.Detail -ne $limitReason) { throw 'A timed-out scan must retain its reason and publish no count.' }
} finally { Remove-Item -LiteralPath $workerDir -Recurse -Force }
Write-Host 'Offline worker plan and checkpoint fixtures passed.'
