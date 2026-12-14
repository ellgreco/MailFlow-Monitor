#Requires -Version 7.2
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'lib/StatusPublication.ps1')
$checks = [ordered]@{}
foreach ($name in (Get-StatisticsCheckNames)) { $checks[$name] = @{ Status='Passed' } }
function Assert-Health([string]$Primary,[int]$Code,[int]$Stages,[string]$Mailbox,[int]$MailboxPassed) {
    $service = Get-OverallServiceResult $checks
    $exchange = Get-ExchangeServiceResult $checks
    if ($service.Status -ne $Primary -or $service.ExitCode -ne $Code -or $service.Passed -ne $Stages -or $service.Total -ne 2) {
        throw "Unexpected delivery result: $($service | ConvertTo-Json -Depth 5 -Compress)"
    }
    if ($exchange.Status -ne $Mailbox -or $exchange.Passed -ne $MailboxPassed -or $exchange.Total -ne 12) {
        throw "Unexpected mailbox service result: $($exchange | ConvertTo-Json -Compress)"
    }
}
Assert-Health Operational 0 2 Operational 12
$checks.TraceQuery.Status = 'Failed'
$checks.TransportDetails.Status = 'Timeout'
$checks.QuarantineDisposition.Status = 'Mismatch'
Assert-Health Operational 0 2 Operational 12
$groups = @(Get-ServiceGroups)
if (($groups | Where-Object Id -eq Transport).Failed -ne 2 -or ($groups | Where-Object Id -eq Quarantine).Failed -ne 1) {
    throw 'Independent transport and quarantine results were lost.'
}
# A successful tenant collection with zero deliveries is still a measured result.
$window = @{
    Scope='Tenant'; Complete=$true; Total=0
    WindowStartUtc='2026-12-06T08:00:00Z'; WindowEndUtc='2026-12-06T09:00:00Z'; CollectedUtc='2026-12-06T09:30:00Z'
}
$result = @{ Transport=$window.Clone(); Quarantine=$window.Clone() }
$checks.TraceQuery.Status = 'Passed'
$checks.QuarantineQuery.Status = 'Passed'
foreach ($name in @('TransportPending','TransportDelivery','TransportCoverage','TransportDetails','QuarantineDisposition')) {
    $checks[$name].Status = 'Skipped'
    $checks[$name].Detail = 'PRIVATE_UNSAFE_DETAIL'
}
function Assert-TraceGroup([string]$Id, [string]$Status, [int]$Passed, [int]$Skipped, [int]$Failed) {
    $group = Get-ServiceGroups | Where-Object Id -eq $Id
    if ($Id -eq 'Transport' -and $checks.TenantQueueQuery.Status -eq 'Passed') { $Passed++ }
    if ($group.Status -ne $Status -or $group.Passed -ne $Passed -or $group.Skipped -ne $Skipped -or $group.Failed -ne $Failed) {
        throw "Unexpected ${Id} group rollup: $($group | ConvertTo-Json -Compress)"
    }
}
Assert-TraceGroup Transport Operational 1 4 0
Assert-TraceGroup Quarantine Operational 1 1 0
if ((Get-PublicTraceSkipReason TransportDetails) -match 'PRIVATE' -or
    (Get-PublicTraceSkipReason TransportDetails) -notmatch 'No recipient deliveries') {
    throw 'A successful empty query must provide a safe, informative skip reason.'
}
$result.Transport.Total = 27
foreach ($name in @('TransportPending','TransportDelivery','TransportCoverage')) { $checks[$name].Status = 'Passed' }
Assert-TraceGroup Transport Operational 4 1 0
$checks.TransportPending.Status = 'Failed'
Assert-TraceGroup Transport Degraded 3 1 1
Assert-TraceGroup Quarantine Operational 1 1 0
$result.Transport.Complete = $false
Assert-TraceGroup Transport Unknown 3 1 1
$result.Transport.Complete = $true
$checks.TraceQuery.Status = 'Timeout'
Assert-TraceGroup Transport Unknown 2 1 2
$checks.QuarantineQuery.Status = 'Failed'
Assert-TraceGroup Quarantine Unknown 0 1 1
Assert-Health Operational 0 2 Operational 12

$checks.MailCleanup.Status = 'Timeout'
$checks.CalendarDelete.Status = 'Failed'
Assert-Health Operational 0 2 Degraded 10
$checks.GraphMail.Status = 'Failed'
Assert-Health Degraded 3 1 Degraded 9
if (((Get-OverallServiceResult $checks).EndToEnd.VerifiedBy -join ',') -ne 'IMAP') { throw 'IMAP-only verification missing.' }
$checks.GraphMail.Status = 'Passed'
$checks.IMAPMail.Status = 'Timeout'
Assert-Health Degraded 1 1 Degraded 9
if (((Get-OverallServiceResult $checks).EndToEnd.VerifiedBy -join ',') -ne 'Graph') { throw 'Graph-only verification missing.' }
$previous = @{
    Status='Degraded'; RunState='Completed'; ExitCode=3; TraceEnabled=$false; Checks=$checks
    StartedUtc='2026-12-06T08:15:31Z'; FinishedUtc='2026-12-06T08:15:52Z'; LastSuccessfulUtc='2026-12-05T09:00:00Z'
}
if ((Get-PreviousServiceSuccess $previous) -ne (ConvertTo-UtcTimestamp $previous.LastSuccessfulUtc)) {
    throw 'Single-protocol verification incorrectly advanced the last end-to-end success.'
}
$checks.IMAPMail.Status = 'Passed'
if ((Get-PreviousServiceSuccess $previous) -ne (ConvertTo-UtcTimestamp $previous.FinishedUtc)) {
    throw 'Last confirmed delivery was lost on upgrade.'
}
$checks.IMAPMail.Status = 'Timeout'
$checks.GraphMail.Status = 'Skipped'
Assert-Health Degraded 1 1 Degraded 8
$checks.GraphMail.Status = 'Failed'
Assert-Health Degraded 3 1 Degraded 8
$checks.IMAPMail.Status = 'Mismatch'
Assert-Health Degraded 4 1 Degraded 8
if ((Get-PreviousServiceSuccess $previous) -ne (ConvertTo-UtcTimestamp $previous.LastSuccessfulUtc)) {
    throw 'Unverified delivery incorrectly counted as successful.'
}
$checks.SMTP.Status = 'Failed'
Assert-Health Failed 2 0 Degraded 8
$previous.RunState = 'TimedOut'; $previous.ExitCode = 6
Set-ReportServiceSummaries $previous
if ($previous.EndToEnd.Status -ne 'Unknown' -or $previous.ExchangeServices.Status -ne 'Unknown' -or $previous.EndToEnd.VerifiedBy.Count) {
    throw 'Timed-out monitor inferred a delivery or mailbox result.'
}
Write-Host 'End-to-end and Exchange mailbox service status tests passed.'
