#Requires -Version 7.2
# Offline rolling-window, aggregation, pagination, deadline and privacy regressions.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../lib/MessageTrace.ps1')
. (Join-Path $PSScriptRoot '../lib/StatusPublication.ps1')

function Assert($Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action,[string]$Message,[string]$ExpectedError) {
    $emitted=[Collections.Generic.List[object]]::new()
    try { & $Action | ForEach-Object { $emitted.Add($_) } } catch {
        if ($ExpectedError -and $_.Exception.Message -cne $ExpectedError) { throw }
        Assert ($emitted.Count -eq 0) "Partial results escaped before failure. $Message"
        return
    }
    throw $Message
}
function New-FixtureRow($Id,$Recipient,$Status,$Time) {
    @{id=$Id;recipientAddress=$Recipient;status=$Status;receivedDateTime=$Time;subject='synthetic tenant message'}
}
function Assert-TraceFilter($Uri,[datetimeoffset]$Start,[datetimeoffset]$End,[bool]$Pending) {
    $filter='receivedDateTime ge '+$Start.ToString('yyyy-MM-ddTHH:mm:ssZ')+' and receivedDateTime le '+$End.ToString('yyyy-MM-ddTHH:mm:ssZ')
    if ($Pending) { $filter+=" and status eq 'pending'" }
    $expected='https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$top=5000&$filter='+$filter
    Assert ([uri]::UnescapeDataString($Uri) -ceq $expected) 'Receipt filter, page size or tenant-wide scope changed.'
}
function Assert-PrivateAggregate($Aggregate) {
    Assert (($Aggregate|ConvertTo-Json -Depth 8 -Compress) -notmatch 'example\.org|synthetic tenant|TraceId|recipientAddress') 'Private trace rows escaped the aggregate.'
}

$TraceSettings=@{ClientId=[guid]::NewGuid();MaxPages=2;MaxDetails=2;StuckAfterMinutes=30;LateAfterMinutes=5;VisibilityGraceMinutes=30;FailureWarningMinCount=5;FailureRateWarningPercent=5}
$DashboardSettings=@{IntervalMinutes=10}
$TenantId=[guid]::NewGuid()
$RequestTimeoutSeconds=20
$WorkerLimits=@{TenantQueue=120}
$script:requests=[Collections.Generic.List[string]]::new()
$script:queueEvents=[Collections.Generic.List[object]]::new()
$script:actualChecks=@{}
$script:tokenTimeout=$false
function Write-Diagnostic($Service,$Stage,$Code,$Data,$Level) {
    if ($Service -eq 'TenantQueue') { $script:queueEvents.Add(@{Code=$Code;Details=$Data;Utc=[datetimeoffset]::UtcNow}) }
}
function Set-Check($Name,$State,$Detail,$Seconds) { $script:actualChecks[$Name]=$State }
function Write-FailureDiagnostic($Kind,$Stage,$Record) {}
function Get-AppToken {
    $script:tokenCalls++
    if ($script:tokenTimeout) { throw [TimeoutException]::new('Fixture token deadline.') }
    return 'offline-token'
}
function Get-Elapsed { return 0.1 }
function Invoke-TraceGet($Uri,$Token,$Service) {
    $script:requests.Add($Uri)
    switch ($script:responseMode) {
        'Empty' { return @{value=@()} }
        'Pages' {
            $index=$script:requests.Count-1
            if ($index -ge $script:pages.Count) { throw 'Unexpected fixture page.' }
            return $script:pages[$index]
        }
        'Invalid' { return @{value=@{status='pending'}} }
        'Detail' { return @{value=@(@{event='Defer';description='TLS negotiation failed'})} }
        'DetailError' {
            if ($script:requests.Count -gt 1) { throw 'Fixture detail request failed.' }
            return @{value=@(@{event='Defer';description='TLS negotiation failed'})}
        }
        'WorkerDetailError' {
            if ($Uri -match 'getDetailsByRecipient') { throw 'Fixture detail request failed.' }
            if ($Service -eq 'Quarantine') { return @{value=$script:quarantineRows} }
            return @{value=$script:transportRows}
        }
        'MalformedDetail' {
            if ($Uri -match 'getDetailsByRecipient') { return @{value=@(@{description='Missing event type'})} }
            return @{value=$script:transportRows}
        }
        'LaterPageError' {
            if ($script:requests.Count -gt 1) { throw 'Fixture later page failed.' }
            return $script:pages[0]
        }
        'Error' { throw 'Fixture list request failed.' }
    }
    throw 'Unexpected fixture mode.'
}

# Quarantine keeps its independent mature UTC hour.
$now=[datetimeoffset]'2026-12-06T10:36:30Z'
$quarantineWindow=Get-TenantTraceWindow $now 30
Assert ($quarantineWindow.Start -eq [datetimeoffset]'2026-12-06T09:00:00Z' -and $quarantineWindow.End -eq [datetimeoffset]'2026-12-06T10:00:00Z') 'Wrong mature quarantine hour.'
$offsetWindow=Get-TenantTraceWindow ([datetimeoffset]'2026-12-06T04:36:30-06:00') 30
Assert ($offsetWindow.Start.Offset -eq [timespan]::Zero -and $offsetWindow.Start -eq $quarantineWindow.Start) 'Quarantine offset normalization failed.'
$script:quarantineRows=@(
    (New-FixtureRow 'quarantine-1' 'one@example.org' pending '2026-12-06T09:02:30Z')
    (New-FixtureRow 'quarantine-2' 'two@example.org' failed '2026-12-06T09:03:30Z')
    (New-FixtureRow 'quarantine-3' 'three@example.org' quarantined '2026-12-06T09:04:30Z')
    (New-FixtureRow 'quarantine-4' 'four@example.org' filteredAsSpam '2026-12-06T09:00:00Z')
)
$qRows=@{}
Add-TracePageRows $qRows $quarantineWindow @{value=$script:quarantineRows} $false
$quarantine=Get-TenantTraceSummary Quarantine $quarantineWindow $qRows $now
Assert ($quarantine.Total -eq 4 -and $quarantine.Quarantined -eq 1 -and $quarantine.FilteredAsSpam -eq 1 -and -not $quarantine.WindowKind) 'Quarantine dispositions or scope changed.'
Assert-PrivateAggregate $quarantine

# Explicit offsets cover both sides of daylight-saving changes and UTC midnight.
$boundaryCases=@(
    @{Run='2026-12-06T10:20:00.9871234Z';End='2026-12-06T10:20:00Z'}
    @{Run='2026-12-06T04:20:00.9871234-06:00';End='2026-12-06T10:20:00Z'}
    @{Run='2027-01-01T00:05:00.9999999Z';End='2027-01-01T00:05:00Z'}
    @{Run='2026-03-29T03:05:00.1234567+02:00';End='2026-03-29T01:05:00Z'}
    @{Run='2026-10-25T02:05:00.1234567+02:00';End='2026-10-25T00:05:00Z'}
    @{Run='2026-10-25T02:05:00.1234567+01:00';End='2026-10-25T01:05:00Z'}
)
foreach ($case in $boundaryCases) {
    $expectedEnd=[datetimeoffset]$case.End
    $window=Get-TransportTraceWindow ([datetimeoffset]$case.Run)
    Assert ($window.End -eq $expectedEnd -and $window.Start -eq $expectedEnd.AddMinutes(-15) -and
        $window.End.Offset -eq [timespan]::Zero -and $window.Start.Offset -eq [timespan]::Zero -and
        $window.WindowKind -eq 'Rolling' -and $window.LookbackMinutes -eq 15) 'Transport is not a fixed fifteen-minute UTC window.'
}

$pollStart=[datetimeoffset]'2026-12-06T10:20:00.9871234Z'
$window=Get-TransportTraceWindow $pollStart
$originalCulture=[cultureinfo]::CurrentCulture
try {
    [cultureinfo]::CurrentCulture=[cultureinfo]'th-TH'
    $filterText=[uri]::UnescapeDataString((Get-TraceWindowUri $window $false))
    Assert ($filterText.Contains('receivedDateTime ge 2026-12-06T10:05:00Z and receivedDateTime le 2026-12-06T10:20:00Z')) 'Trace filter used the local calendar.'
} finally { [cultureinfo]::CurrentCulture=$originalCulture }
$multi='fanout-message'
$pending=New-FixtureRow $multi 'one+box@example.org' pending '2026-12-06T10:12:00Z'
$atStart=New-FixtureRow $multi 'second@example.org' pending '2026-12-06T10:05:00Z'
$failed=New-FixtureRow 'failed-message' "o'brien@example.org" failed '2026-12-06T10:13:00Z'
$delivered=New-FixtureRow 'delivered-message' 'third@example.org' delivered '2026-12-06T10:19:59.999Z'
$atEnd=New-FixtureRow 'next-message' 'next@example.org' pending '2026-12-06T10:20:00Z'
$script:transportRows=@($pending,$atStart,$pending,$failed,$delivered,$atEnd)
$next='https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$skipToken=fixture-2'
$third='https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$skipToken=fixture-3'
$first=@{value=@($pending,$atStart);'@odata.nextLink'=$next}
$second=@{value=@($pending,$failed,$delivered,$atEnd)}
$script:responseMode='Pages';$script:pages=@($first,$second);$script:requests.Clear()
$rows=Get-TenantTraceRows $window token Transport
Assert ($rows.Count -eq 4 -and $script:requests.Count -eq 2) 'Start inclusion, end exclusion, recipient fan-out or deduplication failed.'
Assert-TraceFilter $script:requests[0] ([datetimeoffset]'2026-12-06T10:05:00Z') ([datetimeoffset]'2026-12-06T10:20:00Z') $false
$summary=Get-TenantTraceSummary Transport $window $rows $now
Assert ($summary.Scope -eq 'Tenant' -and $summary.Complete -and $summary.Total -eq 4 -and $summary.Pending -eq 2 -and
    $summary.PendingMessages -eq 1 -and $summary.Failed -eq 1 -and $summary.Delivered -eq 1 -and
    $summary.WindowKind -eq 'Rolling' -and $summary.LookbackMinutes -eq 15 -and $summary.DetailCandidates -eq 4 -and
    $null -eq $summary.ConnectorErrors) 'Wrong transport aggregate.'
Assert (@($summary.Keys | Where-Object { $_ -match 'Previous|Baseline|Cursor|ObservedPending|InternalPending|Gap|Stuck|PendingSeconds' }).Count -eq 0) 'Transport retained checkpoint or queue-age fields.'
Assert-PrivateAggregate $summary

$TraceSettings.MaxPages=1;$script:requests.Clear()
Assert-Throws {Get-TenantTraceRows $window token Transport} 'A page cap returned partial transport counts.'
Assert ($script:requests.Count -eq 1) 'Transport exceeded its page budget.'
$TraceSettings.MaxPages=3;$second['@odata.nextLink']=$next;$script:requests.Clear()
Assert-Throws {Get-TenantTraceRows $window token Transport} 'Repeated continuation was accepted.' 'Repeated trace pagination URL.'
Assert ($script:requests.Count -eq 2) 'Repeated URL was requested again.'
$TraceSettings.MaxPages=2
$second.Remove('@odata.nextLink')
$script:responseMode='Invalid';$script:requests.Clear()
Assert-Throws {Get-TenantTraceRows $window token Transport} 'A non-array response was accepted.'
foreach ($badRow in @(
    (New-FixtureRow 'too-old' 'old@example.org' pending '2026-12-06T10:04:59.9999999Z')
    (New-FixtureRow 'too-new' 'new@example.org' pending '2026-12-06T10:20:00.0000001Z')
    (New-FixtureRow $multi 'one+box@example.org' delivered '2026-12-06T10:12:00Z')
    (New-FixtureRow $multi 'one+box@example.org' pending '2026-12-06T10:12:01Z')
)) {
    $script:responseMode='Pages';$script:pages=@(@{value=@($pending,$badRow)});$script:requests.Clear()
    Assert-Throws {Get-TenantTraceRows $window token Transport} 'An out-of-window or conflicting row was counted.'
}
$script:responseMode='Detail';$script:requests.Clear()
$sample=Get-TenantDetailSample $rows token
Assert ($sample.DetailsSampled -eq 2 -and $sample.ConnectorErrors -eq 2 -and $sample.Deferred -eq 2 -and $script:requests.Count -eq 2 -and
    ($script:requests -match "o(%27|'){2}brien%40example.org") -and ($script:requests -match 'one%2Bbox%40example.org')) 'Detail sampling or recipient escaping failed.'
$script:responseMode='DetailError';$script:requests.Clear()
Assert-Throws {Get-TenantDetailSample $rows token} 'A partial detail sample was accepted.' 'Fixture detail request failed.'
Assert ($script:requests.Count -eq 2) 'Expected a failure after one successful detail request.'

# Deterministic ages include the threshold, fractional seconds and an empty queue.
$collected=[datetimeoffset]'2026-12-06T10:20:30.250Z'
$ticks=@($collected.AddSeconds(-3600.125).UtcTicks,$collected.AddSeconds(-1800).UtcTicks,$collected.AddSeconds(-1799.875).UtcTicks,$collected.AddSeconds(-60).UtcTicks)
$ages=Get-PendingAgeSummary $ticks $collected
Assert ($ages.Stuck -eq 2 -and $ages.StuckAfterMinutes -eq 30 -and $ages.OldestPendingSeconds -eq 3600.125 -and $ages.AveragePendingSeconds -eq 1815) 'Pending age threshold, oldest age or mean is wrong.'
$offsetAges=Get-PendingAgeSummary $ticks ([datetimeoffset]'2026-12-06T04:20:30.250-06:00')
Assert ($offsetAges.OldestPendingSeconds -eq $ages.OldestPendingSeconds -and $offsetAges.AveragePendingSeconds -eq $ages.AveragePendingSeconds) 'Pending ages depend on display offset.'
$ages=Get-PendingAgeSummary @() $collected
Assert ($ages.Stuck -eq 0 -and $null -eq $ages.OldestPendingSeconds -and $null -eq $ages.AveragePendingSeconds) 'Empty queue ages must be unavailable, not zero.'
Assert-Throws {Get-PendingAgeSummary @($collected.AddTicks(1).UtcTicks) $collected} 'A future receipt produced a negative age.'
Assert-Throws {Get-PendingAgeSummary $ticks $collected ([datetimeoffset]::UtcNow.AddSeconds(-1))} 'Age aggregation ignored its deadline.'

# The real HttpClient buffers fixture response bodies and enforces cancellation.
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;
public sealed class MonitorQueueFixtureHandler : HttpMessageHandler {
    public readonly Queue<HttpResponseMessage> Replies = new Queue<HttpResponseMessage>();
    public readonly List<string> Paths = new List<string>();
    public CancellationToken LastToken;
    public bool Hang;
    public bool CancelRequest;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage message, CancellationToken token) {
        Paths.Add(message.RequestUri.AbsoluteUri);
        LastToken=token;
        if (Hang) return new TaskCompletionSource<HttpResponseMessage>().Task.WaitAsync(token);
        if (CancelRequest) return Task.FromCanceled<HttpResponseMessage>(new CancellationToken(true));
        if (Replies.Count==0) throw new InvalidOperationException("Unexpected fixture request.");
        return Task.FromResult(Replies.Dequeue());
    }
}
public sealed class MonitorQueueSlowBody : HttpContent {
    private readonly TaskCompletionSource<bool> blocked = new TaskCompletionSource<bool>();
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext context) { return blocked.Task; }
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext context, CancellationToken token) { return blocked.Task.WaitAsync(token); }
    protected override bool TryComputeLength(out long length) { length=0; return false; }
}
'@
function New-TenantQueueClient {
    $client=[Net.Http.HttpClient]::new($script:queueHandler)
    $client.Timeout=[timespan]::FromSeconds($RequestTimeoutSeconds)
    return $client
}
function Reset-QueueRun {
    $script:queueHandler=[MonitorQueueFixtureHandler]::new()
    $script:queueEvents.Clear()
    $script:actualChecks=@{TransportPending='Passed'}
    $script:result=@{TenantQueue=@{Complete=$true;PendingMessages=999;PendingRecipients=999}}
    $script:WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(90)
    $script:RequestTimeoutSeconds=20
    $script:tokenTimeout=$false;$script:tokenCalls=0
    $TraceSettings.MaxPages=2
}
function Add-QueueReply($Page,[int]$Status=200) {
    $reply=[Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$Status)
    $reply.Content=[Net.Http.StringContent]::new(($Page|ConvertTo-Json -Depth 8 -Compress))
    $script:queueHandler.Replies.Enqueue($reply)
    return $reply
}
function Assert-QueueFailure([string]$State='Failed') {
    Assert ($null -eq $result.TenantQueue -and $script:actualChecks.TenantQueueQuery -eq $State -and
        $script:actualChecks.TransportPending -eq 'Skipped') 'An incomplete queue published counts, an age result or the wrong failure state.'
}

$LogDirectory=Join-Path ([IO.Path]::GetTempPath()) ('tenant-trace-'+[guid]::NewGuid().ToString('n'))
$null=New-Item -ItemType Directory -Path $LogDirectory
$cursorPath=Join-Path $LogDirectory '.transport-cursor.json'
try {
    $script:result=@{Transport=$null;Quarantine=$null}
    $script:actualChecks=@{TransportPending='Skipped'}
    $script:responseMode='Empty';$script:requests.Clear()
    Invoke-TraceWorker Transport $pollStart
    Invoke-TraceWorker Quarantine $now
    Assert ($result.Transport.Total -eq 0 -and $result.Transport.PendingMessages -eq 0 -and $result.Quarantine.Quarantined -eq 0 -and
        $actualChecks.TraceQuery -eq 'Passed' -and $actualChecks.TransportDelivery -eq 'Passed' -and $actualChecks.TransportPending -eq 'Skipped' -and
        $actualChecks.TransportDetails -eq 'Skipped' -and $actualChecks.QuarantineDisposition -eq 'Passed') 'Complete empty collections or check ownership are wrong.'
    Assert (-not (Test-Path -LiteralPath $cursorPath)) 'A rolling query created a cursor.'
    $script:responseMode='WorkerDetailError';$script:requests.Clear()
    Invoke-TraceWorker Transport $pollStart
    Invoke-TraceWorker Quarantine $now
    Assert ($result.Transport.Complete -and $result.Transport.Total -eq 4 -and $result.Transport.Pending -eq 2 -and $result.Transport.PendingMessages -eq 1 -and
        $actualChecks.TransportDetails -eq 'Failed' -and $null -eq $result.Transport.DetailsSampled -and
        $actualChecks.TransportDelivery -eq 'Passed' -and $actualChecks.QuarantineDisposition -eq 'Passed') 'Detail failure corrupted a complete aggregate or another worker.'
    Assert-TraceFilter $script:requests[0] $window.Start $window.End $false
    $script:responseMode='MalformedDetail';$script:requests.Clear()
    $actualChecks.TransportDetails='Pending'
    Invoke-TraceWorker Transport $pollStart
    Assert ($actualChecks.TransportDetails -eq 'Failed' -and $null -eq $result.Transport.DetailsSampled -and
        $actualChecks.TraceQuery -eq 'Passed' -and $result.Transport.Total -eq 4) 'Malformed events passed detail sampling or erased valid totals.'
    $TraceSettings.MaxDetails=0
    $script:responseMode='Pages';$script:requests.Clear()
    $script:pages=@(@{value=@(1..10|ForEach-Object {New-FixtureRow ('failed-'+$_) 'tenant@example.org' failed '2026-12-06T10:13:00Z'})})
    Invoke-TraceWorker Transport $pollStart
    Assert ($actualChecks.TransportDelivery -eq 'Failed') 'Elevated transport failure rate was missed.'
    $script:responseMode='Invalid'
    Invoke-TraceWorker Quarantine $now
    Assert ($null -eq $result.Quarantine -and $actualChecks.QuarantineQuery -eq 'Failed') 'Invalid quarantine response published counts.'
    $script:pages=@($first);$script:responseMode='LaterPageError';$script:requests.Clear()
    Invoke-TraceWorker Transport $pollStart
    Assert ($null -eq $result.Transport -and $actualChecks.TraceQuery -eq 'Failed' -and $actualChecks.TransportPending -eq 'Skipped') 'A failed later transport page published a partial result or changed queue ownership.'

    # Existing state is inert: malformed, stale and future cursors cannot block or widen a snapshot.
    $cursor=@{SchemaVersion=1;TenantId=$TenantId.ToString('D');ClientId=$TraceSettings.ClientId.ToString('D');WindowEndUtc='2020-01-01T00:00:00Z';PendingRows=@()}
    $cursorContents=@('{',($cursor|ConvertTo-Json -Compress))
    $cursor.WindowEndUtc='2030-01-01T00:00:00Z';$cursorContents+=($cursor|ConvertTo-Json -Compress)
    foreach ($contents in $cursorContents) {
        [IO.File]::WriteAllText($cursorPath,$contents)
        $script:responseMode='Empty';$script:requests.Clear()
        Invoke-TraceWorker Transport $pollStart
        Assert ($result.Transport.Complete -and $actualChecks.TraceQuery -eq 'Passed' -and $script:requests.Count -eq 1 -and
            $result.Transport.WindowKind -eq 'Rolling' -and $result.Transport.LookbackMinutes -eq 15 -and
            [IO.File]::ReadAllText($cursorPath) -ceq $contents) 'A legacy cursor affected a rolling transport snapshot.'
        Assert-TraceFilter $script:requests[0] $window.Start $window.End $false
    }

    foreach ($case in $boundaryCases) {
        Reset-QueueRun
        $null=Add-QueueReply @{value=@()}
        Invoke-TenantQueueWorker ([datetimeoffset]$case.Run)
        $queue=$result.TenantQueue;$expectedEnd=[datetimeoffset]$case.End
        Assert ($queue.Complete -and $queue.WindowKind -eq 'Rolling' -and $queue.LookbackMinutes -eq 60 -and
            [datetimeoffset]$queue.WindowStartUtc -eq $expectedEnd.AddHours(-1) -and [datetimeoffset]$queue.WindowEndUtc -eq $expectedEnd -and
            ([datetimeoffset]$queue.WindowStartUtc).Offset -eq [timespan]::Zero -and ([datetimeoffset]$queue.WindowEndUtc).Offset -eq [timespan]::Zero -and
            $queue.PendingMessages -eq 0 -and $queue.PendingRecipients -eq 0 -and $queue.Stuck -eq 0 -and
            $null -eq $queue.OldestPendingSeconds -and $null -eq $queue.AveragePendingSeconds -and $script:queueHandler.Paths.Count -eq 1 -and
            $actualChecks.TenantQueueQuery -eq 'Passed' -and $actualChecks.TransportPending -eq 'Passed') 'An empty queue lost its fixed UTC hour, zero counts or null ages.'
        Assert-TraceFilter $script:queueHandler.Paths[0] $expectedEnd.AddHours(-1) $expectedEnd $true
    }

    # Nonempty receipts are relative to the test clock; collection age is independent of the run cutoff.
    $queueEnd=[datetimeoffset]::FromUnixTimeSeconds([datetimeoffset]::UtcNow.ToUnixTimeSeconds()).AddMinutes(-1)
    $queueStart=$queueEnd.AddHours(-1);$queueRun=$queueEnd.AddTicks(9876543)
    $queueOld=New-FixtureRow $multi 'old@example.org' pending $queueStart.ToString('o')
    $queueOther=New-FixtureRow $multi 'other@example.org' pending $queueEnd.AddMinutes(-31).ToString('o')
    $queueNew=New-FixtureRow 'new-message' 'new@example.org' pending $queueEnd.AddSeconds(-10).ToString('o')
    $queueEndRow=New-FixtureRow 'end-message' 'end@example.org' pending $queueEnd.ToString('o')
    Reset-QueueRun
    $null=Add-QueueReply @{value=@($queueOld,$queueOther);'@odata.nextLink'=$next}
    $null=Add-QueueReply @{value=@($queueOld,$queueNew,$queueEndRow)}
    Invoke-TenantQueueWorker $queueRun
    $queue=$result.TenantQueue
    $collected=[datetimeoffset]$queue.CollectedUtc
    $expectedOldest=[math]::Round(($collected-$queueStart).TotalSeconds,3)
    $expectedAverage=[math]::Round((($collected-$queueStart).TotalSeconds+($collected-$queueEnd.AddMinutes(-31)).TotalSeconds+($collected-$queueEnd.AddSeconds(-10)).TotalSeconds)/3,3)
    Assert ($queue.Complete -and $queue.PendingMessages -eq 2 -and $queue.PendingRecipients -eq 3 -and $queue.Stuck -eq 2 -and
        $queue.StuckAfterMinutes -eq 30 -and $queue.OldestPendingSeconds -eq $expectedOldest -and $queue.AveragePendingSeconds -eq $expectedAverage -and
        $script:queueHandler.Paths.Count -eq 2 -and $actualChecks.TenantQueueQuery -eq 'Passed' -and $actualChecks.TransportPending -eq 'Failed') 'Queue fan-out, deduplication, boundary handling or collected-time ages are wrong.'
    Assert-TraceFilter $script:queueHandler.Paths[0] $queueStart $queueEnd $true
    $completedPages=@($script:queueEvents|Where-Object Code -eq 'PageCompleted')
    Assert ($completedPages.Count -eq 2 -and $collected -ge $completedPages[-1].Utc) 'Queue ages were collected before the final page completed.'
    Assert-PrivateAggregate $queue

    # A recipient leaving the receipt window disappears without any delivery claim or carryover query.
    Reset-QueueRun
    $null=Add-QueueReply @{value=@($queueNew)}
    Invoke-TenantQueueWorker $queueRun.AddMinutes(1)
    Assert ($result.TenantQueue.PendingMessages -eq 1 -and $result.TenantQueue.PendingRecipients -eq 1 -and
        $result.TenantQueue.Stuck -eq 0 -and $actualChecks.TransportPending -eq 'Passed' -and $script:queueHandler.Paths.Count -eq 1 -and
        -not $result.TenantQueue.Contains('Delivered') -and -not $result.TenantQueue.Contains('PreviouslyPendingMessages')) 'A new rolling queue retained aged-out recipients or asserted their delivery.'
    Assert-TraceFilter $script:queueHandler.Paths[0] $queueStart.AddMinutes(1) $queueEnd.AddMinutes(1) $true

    foreach ($count in @(4999,5000,5001)) {
        Reset-QueueRun
        $bulk=@(for ($i=0;$i -lt $count;$i++) {New-FixtureRow ('bulk-'+$i) 'bulk@example.org' pending $queueEnd.AddMinutes(-10).ToString('o')})
        $page=@{value=@($bulk|Select-Object -First 5000)}
        if ($count -gt 5000) { $page['@odata.nextLink']=$next }
        $null=Add-QueueReply $page
        if ($count -gt 5000) { $null=Add-QueueReply @{value=@($bulk[5000])} }
        Invoke-TenantQueueWorker $queueRun
        Assert ($result.TenantQueue.Complete -and $result.TenantQueue.PendingMessages -eq $count -and $result.TenantQueue.PendingRecipients -eq $count -and
            $script:queueHandler.Paths.Count -eq [math]::Ceiling($count/5000.0)) "Pagination failed for $count rows."
    }

    # Ten full pages model receipt volume, including 1,000 repeated rows and two recipients per message.
    Reset-QueueRun;$TraceSettings.MaxPages=10;$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(180)
    $oldTime=$queueEnd.AddMinutes(-40).ToString('o');$recentTime=$queueEnd.AddMinutes(-5).ToString('o')
    for ($pageIndex=0;$pageIndex -lt 10;$pageIndex++) {
        $pageRows=[object[]]::new(5000)
        for ($i=0;$i -lt 4900;$i++) {
            $recipient=if ($i%2 -eq 0) {'one@example.org'} else {'two@example.org'}
            $receipt=if ($i%2 -eq 0) {$oldTime} else {$recentTime}
            $pageRows[$i]=New-FixtureRow ('load-'+$pageIndex+'-'+[int][math]::Floor($i/2)) $recipient pending $receipt
        }
        for ($i=0;$i -lt 100;$i++) { $pageRows[4900+$i]=if ($pageIndex) {$previousRows[$i]} else {$pageRows[$i]} }
        $previousRows=$pageRows
        $page=@{value=$pageRows}
        if ($pageIndex -lt 9) { $page['@odata.nextLink']='https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$skipToken=load-'+($pageIndex+1) }
        $null=Add-QueueReply $page
    }
    Invoke-TenantQueueWorker $queueRun
    $queue=$result.TenantQueue;$collected=[datetimeoffset]$queue.CollectedUtc
    $oldAge=($collected-[datetimeoffset]$oldTime).TotalSeconds;$recentAge=($collected-[datetimeoffset]$recentTime).TotalSeconds
    Assert ($queue.Complete -and $queue.PendingMessages -eq 24500 -and $queue.PendingRecipients -eq 49000 -and $queue.Stuck -eq 24500 -and
        $queue.OldestPendingSeconds -eq [math]::Round($oldAge,3) -and [math]::Abs($queue.AveragePendingSeconds-($oldAge+$recentAge)/2) -le 0.001 -and
        $script:queueHandler.Paths.Count -eq 10 -and $actualChecks.TransportPending -eq 'Failed') 'High-volume pagination lost recipient identity, deduplication or ages.'
    Assert-PrivateAggregate $queue

    # Any later-page failure invalidates the entire reading, including a previous successful reading.
    Reset-QueueRun;$TraceSettings.MaxPages=1
    $null=Add-QueueReply @{value=@($bulk|Select-Object -First 5000);'@odata.nextLink'=$next}
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    Assert ($script:queueHandler.Paths.Count -eq 1) 'Queue exceeded a one-page cap.'
    Reset-QueueRun
    $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$next}
    $null=Add-QueueReply @{value=@();'@odata.nextLink'=$third}
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    Assert ($script:queueHandler.Paths.Count -eq 2 -and @($script:queueEvents|Where-Object Code -eq 'PageLimit').Count -eq 1) 'MaxPages was not a total request cap.'
    Reset-QueueRun
    $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$next}
    $null=Add-QueueReply @{error=@{code='ServiceUnavailable'}} 503
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    Assert ($script:queueHandler.Paths.Count -eq 2) 'Later-page HTTP failure was not exercised.'
    foreach ($badRow in @(
        (New-FixtureRow 'older' 'old@example.org' pending $queueStart.AddTicks(-1).ToString('o'))
        (New-FixtureRow 'future' 'future@example.org' pending $queueEnd.AddTicks(1).ToString('o'))
        (New-FixtureRow 'wrong-status' 'other@example.org' delivered $queueEnd.AddMinutes(-1).ToString('o'))
        (New-FixtureRow $multi 'old@example.org' pending $queueStart.AddSeconds(1).ToString('o'))
    )) {
        Reset-QueueRun
        $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$next}
        $null=Add-QueueReply @{value=@($badRow)}
        Invoke-TenantQueueWorker $queueRun
        Assert-QueueFailure
    }

    foreach ($badLink in @(
        'https://other.example.org/v1.0/admin/exchange/tracing/messageTraces'
        'http://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces'
        'https://graph.microsoft.com:8443/v1.0/admin/exchange/tracing/messageTraces'
        'https://fixture@graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces'
        'https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces#fragment'
        'https://graph.microsoft.com/beta/admin/exchange/tracing/messageTraces'
        "https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces/fixture/getDetailsByRecipient(recipientAddress='one%40example.org')"
    )) {
        Reset-QueueRun
        $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$badLink}
        Invoke-TenantQueueWorker $queueRun
        Assert-QueueFailure
        Assert ($script:queueHandler.Paths.Count -eq 1) 'An untrusted or non-list continuation was requested.'
    }
    Reset-QueueRun;$TraceSettings.MaxPages=3
    $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$next}
    $null=Add-QueueReply @{value=@($queueOld);'@odata.nextLink'=$next}
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    Assert ($script:queueHandler.Paths.Count -eq 2 -and @($script:queueEvents|Where-Object Code -eq 'PageLimit').Count -eq 0) 'Repeated queue continuation was only stopped by the page cap.'

    Reset-QueueRun;$script:queueHandler.Hang=$true;$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(7)
    $clock=[Diagnostics.Stopwatch]::StartNew()
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure Timeout
    $expiry=@($script:queueEvents|Where-Object Code -eq 'ScanDeadline')
    Assert ($script:queueHandler.Paths.Count -eq 1 -and $script:queueHandler.LastToken.IsCancellationRequested -and $clock.Elapsed.TotalSeconds -lt 10 -and
        $expiry.Count -eq 1 -and $expiry[0].Details.OutstandingPages.Count -eq 1 -and $expiry[0].Details.OutstandingPages[0].Page -eq 1) 'Worker deadline did not cancel its page or preserve timeout diagnostics.'
    Reset-QueueRun;$script:queueHandler.CancelRequest=$true
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure Timeout
    $expired=@($script:queueEvents|Where-Object Code -eq 'RequestTimeout')
    Assert ($expired.Count -eq 1 -and $expired[0].Details.Window -eq 1 -and $expired[0].Details.Page -eq 1 -and
        $expired[0].Details.RequestLimitSeconds -eq 20) 'Request timeout lost the affected page or limit.'
    Reset-QueueRun;$RequestTimeoutSeconds=1
    $reply=Add-QueueReply @{value=@()};$reply.Content=[MonitorQueueSlowBody]::new()
    $clock=[Diagnostics.Stopwatch]::StartNew()
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure Timeout
    $expired=@($script:queueEvents|Where-Object Code -eq 'RequestTimeout')
    Assert ($clock.Elapsed.TotalSeconds -lt 5 -and $script:queueHandler.LastToken.IsCancellationRequested -and $expired.Count -eq 1 -and
        $expired[0].Details.RequestLimitSeconds -eq 1) 'A non-completing response body escaped the HTTP deadline.'
    Reset-QueueRun;$script:tokenTimeout=$true
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure Timeout
    Assert ($script:queueHandler.Paths.Count -eq 0 -and @($script:queueEvents|Where-Object Code -eq 'TokenTimeout').Count -eq 1) 'Token timeout was misclassified or started a trace request.'
    Reset-QueueRun;$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(4)
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure Timeout
    Assert ($script:tokenCalls -eq 0 -and $script:queueHandler.Paths.Count -eq 0 -and
        @($script:queueEvents|Where-Object Code -eq 'WorkerBudgetExpired').Count -eq 1) 'An expired worker started new work.'

    Reset-QueueRun
    $reply=Add-QueueReply @{error=@{code='TooManyRequests'}} 429
    $reply.Headers.Add('Retry-After','480')
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    $backoff=Get-Content -Raw -LiteralPath (Join-Path $LogDirectory '.trace-backoff-TenantQueue.json')|ConvertFrom-Json
    Assert ([datetimeoffset]$backoff.UntilUtc -ge [datetimeoffset]::UtcNow.AddSeconds(470)) 'Graph Retry-After was lost.'
    Reset-QueueRun
    Invoke-TenantQueueWorker $queueRun
    Assert-QueueFailure
    Assert ($script:queueHandler.Paths.Count -eq 0 -and $script:tokenCalls -eq 0) 'Queue ignored its persisted retry deadline.'
} finally {
    if ([IO.Directory]::Exists($LogDirectory)) { [IO.Directory]::Delete($LogDirectory,$true) }
}
Write-Host 'Rolling 15/60-minute windows, 50,000-row pagination, recipient ages, deadlines, throttling and privacy passed.'
