#Requires -Version 7.2
<# Offline history tests: no network or credentials. #>
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'lib/StatusPublication.ps1')
$testId=[guid]::NewGuid().ToString('D')
$temp=Join-Path ([IO.Path]::GetTempPath()) ('mailflow-history-'+$testId)
$null=New-Item -ItemType Directory -Path $temp
$now=[datetimeoffset]'2026-12-04T20:43:00Z'
function New-Fixture([string]$Date,[string]$Mailbox='mailbox-fixture',[string]$State='Completed') {
    $id=[guid]::NewGuid().ToString('D')
    $start=[datetimeoffset]$Date
    $c=[ordered]@{}
    foreach($name in (Get-StatisticsCheckNames)) { $c[$name]=@{Status='Passed';DurationSeconds=0.25;Detail='PRIVATE_FIXTURE'} }
    if($State -eq 'TimedOut') { foreach($name in @($c.Keys)) { $c[$name].Status='Skipped';$c[$name].DurationSeconds=$null } }
    return [ordered]@{
        Version='3.9.4';TestId=$id;MailboxId=$Mailbox;ImapMailbox='private@example.com';Subject='PRIVATE_FIXTURE';RunState=$State
        StartedUtc=$start.ToString('o');FinishedUtc=$start.AddSeconds(15).ToString('o');Status=$(if($State -eq 'Completed'){'Operational'}else{'Failed'});Checks=$c
        DeliverySeconds=1.5;GraphVisibleSeconds=2.1;ImapVisibleSeconds=2.5
    }
}
function Save-Fixture($Report) {
    $path=Join-Path $temp ($Report.TestId+'.json')
    [IO.File]::WriteAllText($path,($Report | ConvertTo-Json -Depth 10))
    [IO.File]::SetLastWriteTimeUtc($path,$now.UtcDateTime)
}
try {
    $current=New-Fixture '2026-12-04T19:00:00Z'
    $current.Checks.IMAPMail.Status='Timeout';$current.Checks.IMAPMail.DurationSeconds=300;$current.Status='Degraded';$current.ImapVisibleSeconds=$null
    $older=New-Fixture '2026-11-05T06:00:00Z'
    $older.Version='4.2.4'
    $older.Checks.Calendar.Status='Mismatch'
    $older.Checks.Calendar.CheckedUtc='2026-11-05T07:00:01.2345678+01:00'
    $interrupted=New-Fixture '2026-12-03T08:00:00Z' 'mailbox-fixture' 'TimedOut'
    $expired=New-Fixture '2026-11-04T22:59:59Z'
    $other=New-Fixture '2026-12-03T10:00:00Z' 'another-mailbox'
    foreach($r in @($current,$older,$interrupted,$expired,$other)) { Save-Fixture $r }
    $badPath=Join-Path $temp (([guid]::NewGuid().ToString('D'))+'.json')
    [IO.File]::WriteAllText($badPath,'{invalid')
    [IO.File]::SetLastWriteTimeUtc($badPath,$now.UtcDateTime)
    $history=Get-StatisticsHistory -Directory $temp -CurrentReport $current -Settings @{RetentionDays=30} -Now $now
    if (@($history.Runs).Count -ne 3) { throw 'Unexpected retention, mailbox isolation or duplicate count.' }
    if ($history.UnreadableReports -ne 1) { throw 'Malformed report not counted.' }
    if ([datetimeoffset]$history.Runs[0].Checks.Calendar.CheckedUtc -ne [datetimeoffset]'2026-11-05T06:00:01.2345678Z') {
        throw 'A retained older report lost its failure timestamp.'
    }
    if ($history.Runs[-1].Checks.IMAPMail.Status -ne 'Timeout' -or $history.Runs[-1].Checks.MailCleanup.Status -ne 'Passed') { throw 'Check statuses changed.' }
    if ($history.Runs[1].RunState -ne 'TimedOut') { throw 'Interrupted history was not retained.' }
    if (@($history.Runs | Where-Object EndToEndStatus -in @('Operational','Degraded','Failed')).Count -ne 2) {
        throw 'End-to-end measurement count must omit the interrupted run.'
    }
    if ($history.Runs[-1].EndToEndStatus -ne 'Degraded' -or $history.Runs[-1].ServiceStatus -ne 'Degraded') {
        throw 'IMAP timeout was lost when Graph verified delivery.'
    }
    $json=$history|ConvertTo-Json -Depth 10
    foreach($private in @('PRIVATE_FIXTURE','private@example.com','mailbox-fixture',$current.TestId,'TestId','MailboxId','Detail')) { if($json.Contains($private)) { throw 'Private field escaped into statistics.' } }
    $disabled=Get-StatisticsHistory -Directory $temp -CurrentReport $current -Settings @{StatisticsEnabled=$false} -Now $now
    if ($disabled.Enabled -ne $false -or @($disabled.Runs).Count -ne 0) { throw 'Disabled statistics still contain data.' }

    $timed=New-Fixture '2026-12-04T19:00:00Z'
    $at=[datetimeoffset]'2026-12-04T19:00:05.7654321Z'
    $timed.Checks.GraphMail.Status='Failed'; $timed.Checks.GraphMail.CheckedUtc=$at
    $timed.Checks.IMAPMail.Status='Timeout'; $timed.Checks.IMAPMail.CheckedUtc=$at.UtcDateTime
    $timed.Checks.Calendar.Status='Mismatch'; $timed.Checks.Calendar.CheckedUtc='2026-12-04T20:00:05.7654321+01:00'
    $timed.Checks.MailCleanup.Status='Skipped'; $timed.Checks.MailCleanup.CheckedUtc=$at
    $timed.Checks.SMTP.CheckedUtc=$at
    $timedStats=ConvertTo-PublicStatRun $timed
    foreach ($name in @('GraphMail','IMAPMail','Calendar')) {
        if ($timedStats.Checks[$name].CheckedUtc -cne $at.ToString('o')) { throw "Failure time changed for $name." }
    }
    foreach ($name in @('MailCleanup','SMTP')) {
        if ($timedStats.Checks[$name].Contains('CheckedUtc')) { throw "Unexpected timestamp on $name." }
    }
    foreach ($invalid in @($null,'invalid','2026-12-04T19:00:05','2026-14-04T19:00:05Z','2026-12-04T19:00:16Z','2026-12-04T18:59:59Z')) {
        $timed.Checks.GraphMail.CheckedUtc=$invalid
        $projected=(ConvertTo-PublicStatRun $timed).Checks.GraphMail
        if ($projected.Status -ne 'Failed' -or $projected.Contains('CheckedUtc') -or $projected.Contains('Detail')) {
            throw 'A missing or unusable check timestamp must preserve only the public outcome and duration.'
        }
    }

    $legacy=New-Fixture '2026-12-03T07:00:00Z'
    $legacy.Version='4.2.2'
    $legacy.Checks.Remove('TenantQueueQuery')
    $legacy.TraceEnabled=$true
    $legacy.Status='Degraded'
    $legacy.ExitCode=1
    foreach ($name in @('TransportPending','TransportDelivery','TransportCoverage','TransportDetails','QuarantineDisposition')) {
        $legacy.Checks[$name].Status='Skipped'
    }
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.Status -ne 'Operational' -or $export.EndToEndStatus -ne 'Operational' -or $export.ServiceStatus -ne 'Operational' -or $export.Checks.TransportDetails.Status -ne 'Skipped' -or
        $export.Checks.QuarantineQuery.Status -ne 'Passed' -or $export.Checks.Count -ne 20) {
        throw 'Historical trace skips affected service health or disappeared from history.'
    }
    $legacy.Checks.QuarantineQuery.Status='Failed'
    $legacy.ExitCode=3
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.Status -ne 'Operational' -or $export.ServiceStatus -ne 'Operational') { throw 'Historical trace failure affected service health.' }
    $legacy.Checks.GraphMail.Status='Timeout'
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.EndToEndStatus -ne 'Degraded' -or $export.ServiceStatus -ne 'Degraded') { throw 'Graph timeout was lost when IMAP verified delivery.' }
    $legacy.Checks.GraphMail.Status='Passed'
    $legacy.Status='Failed'
    foreach ($state in @('TimedOut','Aborted')) {
        $legacy.RunState=$state
        $export=ConvertTo-PublicStatRun $legacy
        if ($export.Status -ne 'Failed' -or $null -ne $export.EndToEndStatus -or $null -ne $export.ServiceStatus) {
            throw 'Interrupted run counted as a measured failure.'
        }
    }
    $legacy.RunState='Completed'
    $legacy.ExitCode=5
    $legacy.Error='Result publication failed.'
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.Status -ne 'Failed' -or $null -ne $export.EndToEndStatus -or $null -ne $export.ServiceStatus) {
        throw 'Publication failure counted as a measured failure.'
    }
    $legacy.Error=$null
    $legacy.ExitCode=1
    $legacy.Status='Degraded'
    $legacy.Checks.Remove('GraphMail')
    $export=ConvertTo-PublicStatRun $legacy
    if ($null -ne $export.EndToEndStatus -or $null -ne $export.ServiceStatus) { throw 'Missing historical Graph outcome counted as a measurement.' }
    $legacy.Checks.IMAPMail.Status='Timeout'
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.EndToEndStatus -ne 'Degraded' -or $null -ne $export.ServiceStatus) { throw 'Recorded IMAP timeout disappeared when Graph was unrecorded.' }
    $legacy.Checks.SMTP.Status='Failed'
    $export=ConvertTo-PublicStatRun $legacy
    if ($export.Status -ne 'Failed' -or $export.EndToEndStatus -ne 'Failed') { throw 'Definitive SMTP failure was lost on an older partial report.' }
    # Only a validated, complete UTC-hour collection may publish tenant counters.
    $tenant = @{
        Scope='Tenant'; Complete=$true; WindowStartUtc='2026-12-03T05:00:00Z'; WindowEndUtc='2026-12-03T06:00:00Z'
        CollectedUtc='2026-12-03T06:35:00Z'; Total=5; Failed=0; Pending=2; Stuck=1; OldestPendingSeconds=2100
        DetailsSampled=2; LateDelivered=1; TransportSamples=2; TransportSecondsSum=617.125
        Subject='PRIVATE_SUBJECT'; RecipientAddress='PRIVATE_RECIPIENT'; MessageId='PRIVATE_MESSAGE_ID'; Details=@{Error='PRIVATE_ERROR'}
    }
    $current.TraceEnabled=$true
    $current.Transport=$tenant
    $current.Quarantine=@{Scope='Tenant'; Complete=$true; WindowStartUtc=$tenant.WindowStartUtc; WindowEndUtc=$tenant.WindowEndUtc
        CollectedUtc=$tenant.CollectedUtc; Total=0; Quarantined=0; FilteredAsSpam=0; SenderAddress='PRIVATE_SENDER'}
    $entry=ConvertTo-PublicStatRun $current
    $safe=$entry.Transport
    if ($safe.Scope -ne 'Tenant' -or $safe.Complete -ne $true -or $safe.Total -ne 5 -or $safe.Pending -ne 2 -or
        $safe.LateDelivered -ne 1 -or $safe.TransportSamples -ne 2 -or $safe.TransportSecondsSum -ne 617.125) {
        throw 'Tenant history lost a count, timestamp scope or sampled latency measurement.'
    }
    if ([datetimeoffset]$safe.WindowStartUtc -ne [datetimeoffset]$tenant.WindowStartUtc -or
        [datetimeoffset]$safe.WindowEndUtc -ne [datetimeoffset]$tenant.WindowEndUtc -or
        [datetimeoffset]$safe.CollectedUtc -ne [datetimeoffset]$tenant.CollectedUtc) { throw 'Collection time bounds changed.' }
    foreach ($key in @('Failed','Total','Quarantined','FilteredAsSpam')) {
        $row = if ($key -eq 'Failed') { $entry.Transport } else { $entry.Quarantine }
        if (-not $row.Contains($key) -or $row[$key] -ne 0) { throw "Measured zero lost for $key." }
    }
    $serialized = $entry | ConvertTo-Json -Depth 10 -Compress
    foreach ($private in @('PRIVATE_', 'Subject', 'RecipientAddress', 'SenderAddress', 'MessageId')) {
        if ($serialized.Contains($private)) { throw 'Private mail data escaped the aggregate allowlist.' }
    }
    foreach ($invalid in @(
        @{Complete=$false}, @{Complete='true'}, @{Total='0'}, @{Total=-1}, @{Total=[double]::NaN},
        @{WindowEndUtc='2026-12-03T06:01:00Z'}, @{WindowStartUtc='2026-12-03T05:15:00Z'; WindowEndUtc='2026-12-03T06:15:00Z'},
        @{WindowEndUtc='bad timestamp'}, @{CollectedUtc=$null}, @{CollectedUtc='2026-12-03T05:59:59Z'}
    )) {
        $broken=$tenant.Clone()
        foreach ($key in $invalid.Keys) { $broken[$key]=$invalid[$key] }
        $unavailable=ConvertTo-PublicTraceSummary $broken
        if ($unavailable -and ($unavailable.Complete -eq $true -or $unavailable.Contains('Total') -or $unavailable.Contains('Pending'))) {
            throw "Invalid tenant collection published usable measurements for $($invalid.Keys -join ',')."
        }
    }
    $poll=$tenant.Clone()
    $poll.WindowKind='SinceLastRun'; $poll.BaselineKind='PreviousSuccess'
    $poll.WindowStartUtc='2026-12-03T06:11:01Z'; $poll.WindowEndUtc='2026-12-03T06:21:09Z'
    $poll.PendingMessages=1; $poll.PreviousPendingAssessed=$true
    $poll.PreviouslyPendingRecipients=4; $poll.PreviouslyPendingMessages=3
    $poll.InternalPendingRows=@(@{Key='PRIVATE_FINGERPRINT'; ReceivedUtc=$poll.WindowStartUtc})
    $publicPoll=ConvertTo-PublicTraceSummary $poll
    if (-not $publicPoll.Complete -or $publicPoll.BaselineKind -ne 'PreviousSuccess' -or $publicPoll.PendingMessages -ne 1 -or
        $publicPoll.Pending -ne 2 -or $publicPoll.PreviouslyPendingMessages -ne 3 -or $publicPoll.PreviouslyPendingRecipients -ne 4 -or
        ($publicPoll | ConvertTo-Json -Depth 4) -match 'PRIVATE|InternalPending') { throw 'Incorrect public transport interval.' }
    $poll.BaselineKind='FirstRun'; $poll.PreviousPendingAssessed=$false
    $publicPoll=ConvertTo-PublicTraceSummary $poll
    if (-not $publicPoll.Complete -or $publicPoll.Contains('PreviouslyPendingMessages')) { throw 'Unassessed carryover published.' }
    $poll.BaselineKind='CoverageReset'; $poll.GapStartUtc='2026-12-02T05:00:00Z'
    $publicPoll=ConvertTo-PublicTraceSummary $poll
    if (-not $publicPoll.Complete -or -not $publicPoll.GapStartUtc) { throw 'Gap boundary missing.' }
    $poll.WindowEndUtc=$poll.WindowStartUtc
    if ((ConvertTo-PublicTraceSummary $poll).Complete) { throw 'Zero-width interval accepted.' }
    $queue=@{Complete=$true; WindowStartUtc='2026-09-05T00:00:00Z'; WindowEndUtc='2026-12-03T06:21:09Z'; CollectedUtc='2026-12-03T06:23:00Z'
        PendingMessages=8; PendingRecipients=11; TraceId='PRIVATE_TRACE_ID'; RecipientAddress='PRIVATE_RECIPIENT'}
    $queue.WindowStartUtc=([datetimeoffset]$queue.WindowEndUtc).UtcDateTime.Date.AddDays(-89).ToString('o')
    $export=ConvertTo-PublicTenantQueue $queue Passed
    if ($export.PendingMessages -ne 8 -or $export.PendingRecipients -ne 11 -or ($export | ConvertTo-Json) -match 'PRIVATE') { throw 'Invalid published queue totals.' }
    if ($null -ne (ConvertTo-PublicTenantQueue $queue Failed)) { throw 'Failed queue query published counts.' }
    $queue.WindowStartUtc='2026-12-03T06:00:00Z'
    if ($null -ne (ConvertTo-PublicTenantQueue $queue Passed)) { throw 'Partial date coverage published a tenant total.' }
    $rolling=@{
        Scope='Tenant'; Complete=$true; WindowKind='Rolling'; LookbackMinutes=15
        WindowStartUtc='2026-12-03T06:06:09Z'; WindowEndUtc='2026-12-03T06:21:09Z'; CollectedUtc='2026-12-03T06:23:00Z'
        Total=5; Pending=2; PendingMessages=1; Failed=1; Delivered=2; DetailCandidates=5; DetailsSampled=2
        Deferred=1; ConnectorErrors=0; LateDelivered=1; TransportSamples=2; TransportSecondsSum=617.125
        BaselineKind='PreviousSuccess'; PreviousPendingAssessed=$true; PreviouslyPendingMessages=8; Stuck=1; OldestPendingSeconds=500
        Cursor='PRIVATE_CURSOR'; RecipientAddress='PRIVATE_RECIPIENT'
    }
    $publicRolling=ConvertTo-PublicTraceSummary $rolling Passed
    if (-not $publicRolling.Complete -or $publicRolling.LookbackMinutes -ne 15 -or $publicRolling.PendingMessages -ne 1 -or
        $publicRolling.Delivered -ne 2 -or $publicRolling.TransportSecondsSum -ne 617.125) { throw 'Rolling transport measurements changed.' }
    if (($publicRolling | ConvertTo-Json) -match 'PRIVATE|Cursor|Baseline|Previous|Stuck|Oldest') { throw 'Rolling transport exported obsolete or private fields.' }
    if ($null -ne (ConvertTo-PublicTraceSummary $rolling Failed)) { throw 'A failed rolling transport query published counters.' }
    foreach ($invalid in @(
        @{Complete=$false}, @{Complete='true'}, @{Scope='tenant'}, @{LookbackMinutes='15'}, @{LookbackMinutes=16},
        @{WindowStartUtc='2026-12-03T06:06:08Z'}, @{WindowEndUtc='2026-12-03T06:21:10Z'},
        @{WindowStartUtc='2026-12-03T06:06:09.0000001Z'; WindowEndUtc='2026-12-03T06:21:09.0000001Z'},
        @{CollectedUtc='2026-12-03T06:21:08Z'}, @{Total=4}, @{PendingMessages=3}, @{PendingMessages=0},
        @{Pending=2.5}, @{Failed='1'}, @{Delivered=$null}, @{DetailsSampled=-1}, @{TransportSecondsSum=[double]::NaN}
    )) {
        $broken=$rolling.Clone()
        foreach ($key in $invalid.Keys) { $broken[$key]=$invalid[$key] }
        if ($null -ne (ConvertTo-PublicTraceSummary $broken Passed)) { throw "Invalid rolling transport accepted: $($invalid.Keys -join ',')." }
    }
    $emptyRolling=$rolling.Clone()
    foreach ($name in @('Total','Pending','PendingMessages','Failed','Delivered','DetailCandidates','DetailsSampled','Deferred','ConnectorErrors','LateDelivered','TransportSamples','TransportSecondsSum')) { $emptyRolling[$name]=0 }
    $emptyPublic=ConvertTo-PublicTraceSummary $emptyRolling Passed
    if (-not $emptyPublic.Complete -or $emptyPublic.Total -ne 0 -or $emptyPublic.PendingMessages -ne 0) { throw 'Measured rolling zero became unavailable.' }
    $rollingQueue=@{
        Complete=$true; WindowKind='Rolling'; LookbackMinutes=60
        WindowStartUtc='2026-12-03T05:21:09Z'; WindowEndUtc='2026-12-03T06:21:09Z'; CollectedUtc='2026-12-03T06:23:00Z'
        PendingMessages=2; PendingRecipients=3; Stuck=1; StuckAfterMinutes=30; OldestPendingSeconds=3711; AveragePendingSeconds=1700.125
        RecipientAddress='PRIVATE_RECIPIENT'; InternalPendingRows=@('PRIVATE_ROWS')
    }
    $publicQueue=ConvertTo-PublicTenantQueue $rollingQueue Passed
    if ($publicQueue.LookbackMinutes -ne 60 -or $publicQueue.PendingMessages -ne 2 -or $publicQueue.Stuck -ne 1 -or
        $publicQueue.OldestPendingSeconds -ne 3711 -or $publicQueue.AveragePendingSeconds -ne 1700.125 -or
        ($publicQueue | ConvertTo-Json) -match 'PRIVATE|InternalPending') { throw 'Rolling queue counts or ages changed.' }
    foreach ($invalid in @(
        @{Complete='true'}, @{Complete=$false}, @{WindowKind='Unknown'}, @{LookbackMinutes='60'}, @{LookbackMinutes=59},
        @{WindowStartUtc='2026-12-03T05:21:10Z'}, @{WindowEndUtc='2026-12-03T06:21:10Z'}, @{CollectedUtc='2026-12-03T06:21:08Z'},
        @{WindowStartUtc='2026-12-03T05:21:09.0000001Z'; WindowEndUtc='2026-12-03T06:21:09.0000001Z'},
        @{PendingMessages=4}, @{PendingMessages=0}, @{PendingRecipients='3'}, @{Stuck=4}, @{Stuck=0.5}, @{StuckAfterMinutes=0},
        @{OldestPendingSeconds=3711.01}, @{OldestPendingSeconds=$null}, @{OldestPendingSeconds=[double]::PositiveInfinity},
        @{AveragePendingSeconds=3712}, @{AveragePendingSeconds=-1}, @{AveragePendingSeconds='0'}, @{AveragePendingSeconds=$true}
    )) {
        $broken=$rollingQueue.Clone()
        foreach ($key in $invalid.Keys) { $broken[$key]=$invalid[$key] }
        if ($null -ne (ConvertTo-PublicTenantQueue $broken Passed)) { throw "Invalid rolling queue accepted: $($invalid.Keys -join ',')." }
    }
    foreach ($state in @('Failed','Timeout','Skipped','Pending','')) {
        if ($null -ne (ConvertTo-PublicTenantQueue $rollingQueue $state)) { throw "Queue measurements published after $state." }
    }
    $emptyQueue=$rollingQueue.Clone()
    $emptyQueue.PendingMessages=0; $emptyQueue.PendingRecipients=0; $emptyQueue.Stuck=0
    $emptyQueue.OldestPendingSeconds=$null; $emptyQueue.AveragePendingSeconds=$null
    $emptyPublic=ConvertTo-PublicTenantQueue $emptyQueue Passed
    if ($emptyPublic.PendingMessages -ne 0 -or -not $emptyPublic.Contains('AveragePendingSeconds') -or
        $null -ne $emptyPublic.AveragePendingSeconds -or $null -ne $emptyPublic.OldestPendingSeconds) { throw 'An empty queue needs a real zero count and no age measurement.' }
    $emptyQueue.AveragePendingSeconds=0
    if ($null -ne (ConvertTo-PublicTenantQueue $emptyQueue Passed)) { throw 'An empty queue cannot publish a measured zero age.' }
    $zeroAge=$rollingQueue.Clone(); $zeroAge.Stuck=0; $zeroAge.OldestPendingSeconds=0; $zeroAge.AveragePendingSeconds=0
    if ((ConvertTo-PublicTenantQueue $zeroAge Passed).AveragePendingSeconds -ne 0) { throw 'A measured zero age was lost.' }
    $current.Transport=$rolling; $current.TenantQueue=$rollingQueue
    $current.Checks.TraceQuery.Status='Failed'; $current.Checks.TenantQueueQuery.Status='Passed'
    $export=ConvertTo-PublicStatRun $current
    if ($null -ne $export.Transport -or $export.TenantQueue.PendingMessages -ne 2) { throw 'Independent query outcomes were conflated.' }
    $legacySummary=ConvertTo-PublicTraceSummary @{Known=2;Observed=0;Pending=0;RecipientAddress='PRIVATE_RECIPIENT'}
    if ($legacySummary.Contains('Scope') -or $legacySummary.Contains('Total') -or $legacySummary.Contains('RecipientAddress') -or
        $legacySummary.Known -ne 2) { throw 'Legacy probe statistics were mixed with tenant activity.' }
    Write-Host 'Offline statistics checks passed.'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
