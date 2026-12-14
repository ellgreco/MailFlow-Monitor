#Requires -Version 7.2
# Tenant list, deduplication, hour boundaries, pagination, and sample integrity.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../lib/MessageTrace.ps1')
. (Join-Path $PSScriptRoot '../lib/StatusPublication.ps1')
$now=[datetimeoffset]'2026-12-06T10:36:30Z'
$window=Get-TenantTraceWindow $now 30
if ($window.Start -ne [datetimeoffset]'2026-12-06T09:00:00Z' -or $window.End -ne [datetimeoffset]'2026-12-06T10:00:00Z') { throw 'Wrong mature UTC observation hour.' }
$offsetWindow=Get-TenantTraceWindow ([datetimeoffset]'2026-12-06T04:36:30-06:00') 30
if ($offsetWindow.Start.Offset -ne [timespan]::Zero -or $offsetWindow.Start -ne $window.Start) { throw 'Wrong offset normalization.' }
$TraceSettings=@{ClientId=[guid]::NewGuid(); MaxPages=2; MaxDetails=2; StuckAfterMinutes=30; LateAfterMinutes=5; VisibilityGraceMinutes=30; FailureWarningMinCount=5; FailureRateWarningPercent=5}
$DashboardSettings=@{IntervalMinutes=10}
$TenantId=[guid]::NewGuid()
$script:queueEvents=[Collections.Generic.List[object]]::new()
function Write-Diagnostic($Service,$Stage,$Code,$Data,$Level) {
    if ($Service -eq 'TenantQueue') { $script:queueEvents.Add(@{Code=$Code; Details=$Data}) }
}
function New-FixtureRow($Id,$Recipient,$Status,$Time) {
    @{id=$Id;recipientAddress=$Recipient;status=$Status;receivedDateTime=$Time;subject='non-monitor email'}
}
$multi=[guid]::NewGuid().ToString('D')
$r1=New-FixtureRow $multi "one+box@example.org" 'pending' '2026-12-06T09:02:30Z'
$r2=New-FixtureRow $multi "o'brien@example.org" 'failed' '2026-12-06T09:03:30Z'
$r3=New-FixtureRow ([guid]::NewGuid().ToString()) 'three@example.org' 'quarantined' '2026-12-06T09:04:30Z'
$r4=New-FixtureRow ([guid]::NewGuid().ToString()) 'four@example.org' 'filteredAsSpam' '2026-12-06T09:00:00Z'
$r5=New-FixtureRow ([guid]::NewGuid().ToString()) 'five@example.org' 'pending' '2026-12-06T10:00:00Z'
$next='https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$skipToken=fixture'
$first=@{value=@($r1,$r2);'@odata.nextLink'=$next}
$second=@{value=@($r1,$r3,$r4,$r5)}
$script:responseMode='List'
$script:requests=[Collections.Generic.List[string]]::new()
function Invoke-TraceGet($Uri,$Token,$Service) {
    $script:requests.Add($Uri)
    switch ($script:responseMode) {
        'List' { if ($Uri -eq $next) { return $second }; return $first }
        'Empty' { return @{value=@()} }
        'Invalid' {return @{value=@{status='pending'}}}
        'DetailError' { if ($script:requests.Count -gt 1) { throw 'fixture' };return @{value=@(@{event='Defer';description='TLS negotiation failed'})} }
        'Detail' {return @{value=@(@{event='Defer';description='TLS negotiation failed'})}}
        'WorkerDetailError' {
            if ($Uri -match 'getDetailsByRecipient') {throw 'fixture'}
            if ($Service -eq 'Quarantine') {return @{value=@($r1,$r2,$r3,$r4)}}
            return @{value=@($script:pollRows)}
        }
        'WorkerThreshold' { return @{value=$script:manyRows} }
        'Recovery' {
            $filter = [uri]::UnescapeDataString($Uri)
            if ($filter -match "status eq 'pending'") { return @{value=@($script:oldResetRow)} }
            if ($filter -match 'ge 2026-12-06T10:00:00Z') { return @{value=@(); '@odata.nextLink'=$next} }
            return @{value=@($script:pollRows)}
        }
        'AlwaysMore' { return @{value=@(); '@odata.nextLink'=$next} }
        {$_ -in 'Carry','CarryError','CarryCap','Expiry'} {
            if ([uri]::UnescapeDataString($Uri) -match "status eq 'pending'") {
                if ($script:responseMode -eq 'CarryError') { throw 'fixture previous list failed' }
                if ($script:responseMode -eq 'CarryCap') { return @{value=@(); '@odata.nextLink'=$next} }
                if ($script:responseMode -eq 'Expiry') { return @{value=@($script:pollRows[1])} }
                return @{value=@($script:pollRows[0],$script:untrackedOld)}
            }
            return @{value=@($script:newPending)}
        }
        {$_ -in 'QueuePages','QueueSliceFailure','QueueOverBudget'} {
            if ($Service -ne 'TenantQueue') { throw 'Unexpected queue worker identity.' }
            if ($Uri -eq $next) {
                if ($script:responseMode -eq 'QueueOverBudget') { return @{value=@()} }
                return @{value=@($queueOld)}
            }
            $filter=[uri]::UnescapeDataString($Uri)
            if ($filter -notmatch "status eq 'pending'") { throw 'Tenant queue read an unfiltered receipt range.' }
            if ($script:responseMode -eq 'QueueOverBudget') { return @{value=@(); '@odata.nextLink'=$next} }
            if ($filter -match 'ge 2026-09-08T00:00:00Z') { return @{value=@($queueOld,$queueBoundary); '@odata.nextLink'=$next} }
            if ($filter -match 'ge 2026-09-18T00:00:00Z') { return @{value=@($queueBoundary)} }
            if ($filter -match 'le 2026-12-06T10:20:00Z') {
                if ($script:responseMode -eq 'QueueSliceFailure') { throw 'fixture last queue range failed' }
                return @{value=@($queueNew,$queueAtEnd)}
            }
            return @{value=@()}
        }
        'Error' { throw 'fixture HTTP error' }
    }
    throw 'Unexpected fixture mode.'
}
$rows=Get-TenantTraceRows $window token Transport
if ($rows.Count -ne 4 -or $script:requests.Count -ne 2) {throw 'Missing or double-counted recipient deliveries.'}
$filter=[uri]::UnescapeDataString($script:requests[0])
if ($filter -match 'subject|senderAddress|recipientAddress|mailflow' -or $filter -notmatch 'receivedDateTime ge 2026-12-06T09:00:00Z and receivedDateTime le 2026-12-06T10:00:00Z') {throw 'Incorrect tenant-wide query.'}
$summary=Get-TenantTraceSummary Transport $window $rows $now
if ($summary.Scope -ne 'Tenant' -or -not $summary.Complete -or $summary.Pending -ne 1 -or $summary.Stuck -ne 1 -or $summary.OldestPendingSeconds -ne 5640 -or $summary.Failed -ne 1 -or $null -ne $summary.ConnectorErrors) {throw 'Wrong transport aggregation.'}
$q=Get-TenantTraceSummary Quarantine $window $rows $now
if ($q.Total -ne 4 -or $q.Quarantined -ne 1 -or $q.FilteredAsSpam -ne 1) {throw 'Wrong quarantine dispositions.'}
if (($summary|ConvertTo-Json -Compress) -match 'example.org|non-monitor|one\+box' -or ($q|ConvertTo-Json -Compress) -match 'example.org|non-monitor') {throw 'Tenant data leaked from aggregate.'}
function Assert-ListFailure {
    $failed=$false
    try {$null=Get-TenantTraceRows $window token Transport} catch {$failed=$true}
    if (-not $failed) {throw 'Incomplete result should never publish a zero or partial aggregate.'}
}
$TraceSettings.MaxPages=1; Assert-ListFailure; $TraceSettings.MaxPages=2
$second['@odata.nextLink']=$next; Assert-ListFailure; $second.Remove('@odata.nextLink')
$script:responseMode='Invalid'; Assert-ListFailure
$script:responseMode='Detail';$script:requests.Clear()
$sample=Get-TenantDetailSample $rows token
if ($sample.DetailsSampled -ne 2 -or $sample.ConnectorErrors -ne 2 -or $sample.Deferred -ne 2 -or $script:requests.Count -ne 2 -or
    -not ($script:requests -match "o(%27|'){2}brien%40example.org") -or -not ($script:requests -match 'one%2Bbox%40example.org')) {throw 'Incorrect detail sampling or recipient escaping.'}
$script:responseMode='DetailError'; $script:requests.Clear()
$partial=$null;$failed=$false
try { $partial=Get-TenantDetailSample $rows token }catch{ $failed=$true }
if (-not $failed -or $null -ne $partial) { throw 'Exported partial detail sample.' }

$script:actualChecks=@{}
function Set-Check($Name,$State,$Detail,$Seconds) { $script:actualChecks[$Name]=$State }
function Write-FailureDiagnostic($Kind,$Stage,$Record) {}
function Get-AppToken {
    if ($script:responseMode -eq 'QueueTokenTimeout') {
        throw [TimeoutException]::new('fixture token deadline')
    }
    return 'fixture'
}
function Get-Elapsed { return 0.1 }
$LogDirectory=Join-Path ([IO.Path]::GetTempPath()) ('tenant-trace-'+[guid]::NewGuid().ToString('n'))
$null=New-Item -ItemType Directory -Path $LogDirectory
$cursorPath=Join-Path $LogDirectory '.transport-cursor.json'
try {
$result=@{Transport=$null;Quarantine=$null}
$pollStart=[datetimeoffset]'2026-12-06T10:20:00.9871234Z'
$script:pollRows=@(
    (New-FixtureRow $multi 'first@example.org' 'pending' '2026-12-06T10:10:00Z')
    (New-FixtureRow $multi 'second@example.org' 'pending' '2026-12-06T10:11:01Z')
    (New-FixtureRow $multi 'first@example.org' 'pending' '2026-12-06T10:10:00Z')
    (New-FixtureRow ([guid]::NewGuid().ToString()) 'third@example.org' 'delivered' '2026-12-06T10:19:59.999Z')
    (New-FixtureRow ([guid]::NewGuid().ToString()) 'next@example.org' 'pending' '2026-12-06T10:20:00Z')
)
$script:responseMode='Empty'
Invoke-TraceWorker Transport $now; Invoke-TraceWorker Quarantine $now
if ($result.Transport.Total -ne 0 -or $null -ne $result.Transport.OldestPendingSeconds -or $result.Quarantine.Quarantined -ne 0 -or
    $actualChecks.TraceQuery -ne 'Passed' -or $actualChecks.TransportDelivery -ne 'Passed' -or $actualChecks.TransportPending -ne 'Passed' -or $actualChecks.TransportDetails -ne 'Skipped' -or
    $actualChecks.QuarantineDisposition -ne 'Passed') {throw 'Complete empty collections should publish explicit zero activity.'}
if ($result.Transport.BaselineKind -ne 'FirstRun' -or $result.Transport.PendingMessages -ne 0 -or
    $result.Transport.WindowKind -ne 'SinceLastRun' -or $result.Quarantine.WindowKind) {throw 'Wrong trace scope on first run.'}
$script:requests.Clear()
$script:responseMode='WorkerDetailError'
Invoke-TraceWorker Transport $pollStart; Invoke-TraceWorker Quarantine $now
if (-not $result.Transport.Complete -or $result.Transport.Total -ne 3 -or $result.Transport.Pending -ne 2 -or
    $result.Transport.PendingMessages -ne 1 -or $actualChecks.TransportDetails -ne 'Failed' -or
    $null -ne $result.Transport.DetailsSampled -or $actualChecks.TransportDelivery -ne 'Passed' -or $actualChecks.QuarantineDisposition -ne 'Passed') {throw 'Detail failure corrupted aggregates, or informational activity raised a failure.'}
if ([uri]::UnescapeDataString($script:requests[0]) -notmatch 'receivedDateTime ge 2026-12-06T10:10:00Z and receivedDateTime le 2026-12-06T10:20:00Z') {throw 'First interval does not run to current cutoff.'}
$pendingSnapshot=$result.Transport
if ($pendingSnapshot.PreviousPendingAssessed -or $null -ne $pendingSnapshot.PreviouslyPendingMessages -or $null -ne $pendingSnapshot.ObservedPendingMessages) {throw 'First run asserted an older pending count.'}
$script:manyRows=1..10|ForEach-Object {New-FixtureRow ([guid]::NewGuid().ToString()) 'tenant@example.org' 'failed' '2026-12-06T10:13:00Z'}
$script:responseMode='WorkerThreshold'; $TraceSettings.MaxDetails=0
Invoke-TraceWorker Transport $pollStart
if ($actualChecks.TransportDelivery -ne 'Failed') {throw 'Elevated failure rate missed.'}
$result.Quarantine=$null;$script:responseMode='Invalid'
Invoke-TraceWorker Quarantine $now
if ($null -ne $result.Quarantine -or $actualChecks.QuarantineQuery -ne 'Failed') {throw 'Failed query published tenant counts.'}

# The collector never commits a cursor. Only a recorded successful list can advance it.
if (Test-Path -LiteralPath $cursorPath) { throw 'Worker wrote cursor before coordinator commit.' }
Save-TransportCursor $pendingSnapshot $pendingSnapshot.InternalPendingRows
$received = Read-TransportCursor
if ($received -ne [datetimeoffset]'2026-12-06T10:20:00Z') {throw 'Wrong transport cursor.'}
$before = Get-Content -Raw -LiteralPath $cursorPath
if ($before -match 'example.org|TraceId|subject' -or $before.Contains($multi) -or (ConvertFrom-Json $before).ClientId -ne $TraceSettings.ClientId -or
    (ConvertFrom-Json $before).PendingRows.Count -ne 2) {throw 'Incorrect recovery index or private identifiers stored.'}
$script:responseMode='Error'; $result.Transport=$null
Invoke-TraceWorker Transport ([datetimeoffset]'2026-12-06T10:30:00Z')
if ($result.Transport -or $actualChecks.TraceQuery -ne 'Failed' -or (Get-Content -Raw -LiteralPath $cursorPath) -ne $before) {throw 'Failed poll advanced transport cursor or published partial data.'}
$script:newPending=New-FixtureRow $multi 'new@example.org' pending '2026-12-06T10:20:00Z'
$script:untrackedOld=New-FixtureRow ([guid]::NewGuid().ToString()) 'different@example.org' pending '2026-12-06T10:10:30Z'
$script:requests.Clear(); $script:responseMode='Carry'; $TraceSettings.MaxPages=1
Invoke-TraceWorker Transport ([datetimeoffset]'2026-12-06T10:30:00Z')
if ($script:requests.Count -ne 2 -or -not $result.Transport.PreviousPendingAssessed -or $result.Transport.PendingMessages -ne 1 -or
    $result.Transport.ObservedPendingMessages -ne 1 -or $result.Transport.ObservedPendingRecipients -ne 2 -or
    $result.Transport.PreviouslyPendingMessages -ne 1 -or $result.Transport.PreviouslyPendingRecipients -ne 1 -or
    $result.Transport.InternalPendingRows.Count -ne 2 -or $result.Transport.Total -ne 1) {throw 'Carryover lost, double-counted, or unrelated pending counted.'}
if ([uri]::UnescapeDataString($script:requests[1]) -notmatch "receivedDateTime ge 2026-12-06T10:10:00Z and receivedDateTime le 2026-12-06T10:11:02Z and status eq 'pending'") {throw 'Older recipients not checked in the expected pending-only receipt range.'}
foreach ($mode in @('CarryCap','CarryError')) {
    $script:responseMode=$mode
    Invoke-TraceWorker Transport ([datetimeoffset]'2026-12-06T10:30:00Z')
    if ($result.Transport -or $actualChecks.TraceQuery -ne 'Failed' -or (Get-Content -Raw -LiteralPath $cursorPath) -ne $before) {throw 'Incomplete carryover scan counted or reset pending data.'}
}
$script:responseMode='Empty'
Invoke-TraceWorker Transport ([datetimeoffset]'2026-12-06T10:40:00Z')
if ($result.Transport.BaselineKind -ne 'PreviousSuccess' -or -not $result.Transport.PreviousPendingAssessed -or $result.Transport.PreviouslyPendingMessages -ne 0 -or
    $result.Transport.InternalPendingRows.Count -ne 0 -or [datetimeoffset]$result.Transport.WindowStartUtc -ne $received -or
    [datetimeoffset]$result.Transport.WindowEndUtc -ne [datetimeoffset]'2026-12-06T10:40:00Z') {throw 'Missed interval following failure.'}
$oldSnapshot = [ordered]@{}; foreach ($key in $result.Transport.Keys) { $oldSnapshot[$key] = $result.Transport[$key] }
Save-TransportCursor $result.Transport $result.Transport.InternalPendingRows
$oldSnapshot.WindowStartUtc='2026-12-06T09:50:00Z'; $oldSnapshot.WindowEndUtc='2026-12-06T10:00:00Z'
Save-TransportCursor $oldSnapshot $oldSnapshot.InternalPendingRows
if ((Read-TransportCursor) -ne [datetimeoffset]'2026-12-06T10:40:00Z') {throw 'Old snapshot rewound a newer cursor.'}

# A complete fallback identifies the uncovered period; any failure preserves the cursor.
[IO.File]::Delete($cursorPath)
$script:oldResetRow=New-FixtureRow $multi 'reset-older@example.org' pending '2026-12-06T09:51:00Z'
$oldKey=Get-TransportPendingKey @{TraceId=$multi; Recipient=$script:oldResetRow.recipientAddress}
$oldSnapshot.Pending=1
$oldSnapshot.InternalPendingRows=@(@{Key=$oldKey; ReceivedUtc=$script:oldResetRow.receivedDateTime})
Save-TransportCursor $oldSnapshot $oldSnapshot.InternalPendingRows
$TraceSettings.MaxPages=1; $script:responseMode='Recovery'
Invoke-TraceWorker Transport $pollStart
if ($result.Transport.BaselineKind -ne 'CoverageReset' -or -not $result.Transport.PreviousPendingAssessed -or $result.Transport.PreviouslyPendingMessages -ne 1 -or
    $result.Transport.InternalPendingRows.Count -ne 3 -or [datetimeoffset]$result.Transport.GapStartUtc -ne [datetimeoffset]'2026-12-06T10:00:00Z' -or
    [datetimeoffset]$result.Transport.WindowStartUtc -ne [datetimeoffset]'2026-12-06T10:10:00Z' -or $result.Transport.PendingMessages -ne 1) {throw 'Missing explicit catch-up coverage gap.'}
$result.Transport=$null; $script:responseMode='AlwaysMore'
Invoke-TraceWorker Transport $pollStart
if ($result.Transport -or $actualChecks.TraceQuery -ne 'Failed' -or (Read-TransportCursor) -ne [datetimeoffset]'2026-12-06T10:00:00Z') {throw 'Partial fallback was accepted.'}
$window=Get-TransportTraceWindow ([datetimeoffset]'2026-12-18T10:00:00Z') 10
if ($window.BaselineKind -ne 'CoverageReset' -or $window.GapStart -ne [datetimeoffset]'2026-12-06T10:00:00Z') {throw 'Oversize interval lost coverage gap.'}
$originalApp=$TraceSettings.ClientId; $TraceSettings.ClientId=[guid]::NewGuid()
if ((Get-TransportTraceWindow $pollStart 10).BaselineKind -ne 'FirstRun') {throw 'Used a cursor from another trace identity.'}
$TraceSettings.ClientId=$originalApp
$script:requests.Clear()
foreach ($bad in @('{', '{"SchemaVersion":2}', '{"SchemaVersion":1,"TenantId":"invalid","ClientId":"invalid"}')) {
    [IO.File]::WriteAllText($cursorPath,$bad)
    $result.Transport=$null
    Invoke-TraceWorker Transport $pollStart
    if ($result.Transport -or $actualChecks.TraceQuery -ne 'Failed' -or $script:requests.Count) {throw 'Queried Graph using a corrupt checkpoint.'}
}
$cursor=($before|ConvertFrom-Json -AsHashtable)
$expiredKey=Get-TransportPendingKey @{TraceId=$multi; Recipient=$script:pollRows[0].recipientAddress}
($cursor.PendingRows | Where-Object Key -eq $expiredKey).ReceivedUtc='2026-09-01T09:00:00Z'
[IO.File]::WriteAllText($cursorPath,($cursor|ConvertTo-Json -Depth 4))
$window=Get-TransportTraceWindow ([datetimeoffset]'2026-12-06T10:30:00Z') 10
if ($window.BaselineKind -ne 'CoverageReset' -or $window.GapStart -ne [datetimeoffset]'2026-09-01T09:00:00Z' -or $window.Start -ne [datetimeoffset]'2026-12-06T10:20:00Z') {throw 'Expired pending state reset silently or lost the current interval.'}
$script:responseMode='Expiry'
Invoke-TraceWorker Transport ([datetimeoffset]'2026-12-06T10:30:00Z')
if ($result.Transport.PreviousPendingAssessed -or $null -ne $result.Transport.PreviouslyPendingMessages -or $null -ne $result.Transport.ObservedPendingMessages -or
    $result.Transport.InternalPendingRows.Count -ne 2) {throw 'Aged-out coverage overclaimed previous totals or dropped eligible tracking.'}
Save-TransportCursor $result.Transport $result.Transport.InternalPendingRows
$script:requests.Clear()
$cursor.WindowEndUtc='2026-12-06T10:30:00Z'
[IO.File]::WriteAllText($cursorPath,($cursor|ConvertTo-Json -Depth 4))
Invoke-TraceWorker Transport $pollStart
if ($result.Transport -or $script:requests.Count) {throw 'Queried Graph with a future cursor.'}

# The full scan uses Graph alone. It succeeds even though the interval worker
# above cannot use its cursor, and includes recipients the monitor never saw.
$queueOld=New-FixtureRow $multi 'never-observed@example.org' pending '2026-09-08T00:00:00Z'
$queueBoundary=New-FixtureRow $multi 'boundary@example.org' pending '2026-09-18T00:00:00Z'
$queueNew=New-FixtureRow ([guid]::NewGuid().ToString()) 'newer@example.org' pending '2026-12-06T10:19:59Z'
$queueAtEnd=New-FixtureRow ([guid]::NewGuid().ToString()) 'after@example.org' pending '2026-12-06T10:20:00Z'
$RequestTimeoutSeconds=20
$WorkerLimits=@{TenantQueue=120}
# Stub the HTTP sender only. The collector still verifies links, waits on real
# .NET tasks, reads real HTTP responses, validates rows and handles deadlines.
function New-TenantQueueClient {
    $client=[pscustomobject]@{}
    $client | Add-Member ScriptMethod GetAsync {
        param([uri]$Uri,[Threading.CancellationToken]$Cancellation)
        $script:lastQueueCancellation=$Cancellation
        $response=[Net.Http.HttpResponseMessage]::new()
        switch ($script:responseMode) {
            'QueueHang' {
                $script:requests.Add($Uri.AbsoluteUri)
                return [Threading.Tasks.TaskCompletionSource[Net.Http.HttpResponseMessage]]::new().Task
            }
            'QueueRequestTimeout' {
                $script:requests.Add($Uri.AbsoluteUri)
                return [Threading.Tasks.Task]::FromCanceled[Net.Http.HttpResponseMessage]([Threading.CancellationToken]::new($true))
            }
            'QueueOverlap' {
                $script:requests.Add($Uri.AbsoluteUri)
                $response.Content=[Net.Http.StringContent]::new('{"value":[]}')
                if ($script:requests.Count -le 2) {
                    $source=[Threading.Tasks.TaskCompletionSource[Net.Http.HttpResponseMessage]]::new()
                    $script:heldPages.Add(@{Source=$source; Response=$response})
                    return $source.Task
                }
                if ($script:requests.Count -eq 9) {
                    foreach ($held in $script:heldPages) { $held.Source.SetResult($held.Response) }
                }
            }
            'QueueBadLink' {
                $script:requests.Add($Uri.AbsoluteUri)
                $response.Content=[Net.Http.StringContent]::new('{"value":[],"@odata.nextLink":"https://other.example.org/v1.0/admin/exchange/tracing/messageTraces"}')
            }
            'QueueThrottle' {
                $script:requests.Add($Uri.AbsoluteUri)
                $response.StatusCode=[Net.HttpStatusCode]::TooManyRequests
                $response.Headers.Add('Retry-After','480')
                $response.Content=[Net.Http.StringContent]::new('{"error":{"code":"TooManyRequests"}}')
            }
            default {
                $fixture = Invoke-TraceGet $Uri.AbsoluteUri fixture TenantQueue
                $response.Content = [Net.Http.StringContent]::new(($fixture | ConvertTo-Json -Depth 6 -Compress))
            }
        }
        return [Threading.Tasks.Task]::FromResult($response)
    }
    $client | Add-Member ScriptMethod Dispose {}
    return $client
}
$TraceSettings.MaxPages=2; $script:responseMode='QueuePages'; $script:requests.Clear()
Invoke-TenantQueueWorker $pollStart
$queue=$result.TenantQueue
if ($actualChecks.TenantQueueQuery -ne 'Passed' -or -not $queue.Complete -or $queue.PendingMessages -ne 2 -or $queue.PendingRecipients -ne 3 -or
    $script:requests.Count -ne 10 -or [datetimeoffset]$queue.WindowStartUtc -ne [datetimeoffset]'2026-09-08T00:00:00Z' -or
    [datetimeoffset]$queue.WindowEndUtc -ne [datetimeoffset]'2026-12-06T10:20:00Z' -or ($queue|ConvertTo-Json) -match 'example.org|TraceId|Subject') {throw 'Tenant-wide pending counts, retention coverage, or privacy failed.'}
foreach ($mode in @('QueueSliceFailure','QueueOverBudget')) {
    $script:responseMode=$mode; $script:requests.Clear()
    Invoke-TenantQueueWorker $pollStart
    if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Failed' -or $script:requests.Count -gt 10) {throw 'Queue partial scan returned counts or exceeded its request budget.'}
}
$script:responseMode='Empty'; $script:requests.Clear()
Invoke-TenantQueueWorker $pollStart
if (-not $result.TenantQueue.Complete -or $actualChecks.TenantQueueQuery -ne 'Passed' -or $result.TenantQueue.PendingMessages -ne 0 -or
    $result.TenantQueue.PendingRecipients -ne 0 -or $script:requests.Count -ne 9) {throw 'Empty full queue scan was not represented as a measured zero.'}
# Two slow windows must leave the third slot available to finish all other
# windows. The first pair settles only after the ninth request is in flight.
$script:heldPages=[Collections.Generic.List[object]]::new()
$script:responseMode='QueueOverlap'; $script:requests.Clear(); $script:queueEvents.Clear()
$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(10)
Invoke-TenantQueueWorker $pollStart
if (-not $result.TenantQueue.Complete -or $actualChecks.TenantQueueQuery -ne 'Passed' -or $script:requests.Count -ne 9) {
    throw 'Slow windows blocked independent queue requests.'
}
$inFlight=0; $peak=0
foreach ($event in $script:queueEvents) {
    if ($event.Code -eq 'PageStarted') { $inFlight++; $peak=[math]::Max($peak,$inFlight) }
    if ($event.Code -eq 'PageCompleted') { $inFlight-- }
}
if ($peak -ne 3 -or $inFlight -ne 0) { throw 'Incorrect queue concurrency or missing progress events.' }

$script:responseMode='QueueBadLink'; $script:requests.Clear()
Invoke-TenantQueueWorker $pollStart
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Failed' -or ($script:requests -match 'other.example')) {
    throw 'Untrusted queue continuation URL accepted.'
}
$script:responseMode='QueueHang'; $script:requests.Clear(); $script:queueEvents.Clear()
$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(7)
Invoke-TenantQueueWorker $pollStart
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Timeout' -or $script:requests.Count -ne 3 -or -not $script:lastQueueCancellation.IsCancellationRequested) {
    throw 'Deadline did not cancel pending pages and publish a timeout checkpoint.'
}
$expiry=@($script:queueEvents | Where-Object Code -eq 'ScanDeadline')
if ($expiry.Count -ne 1 -or $expiry[0].Details.OutstandingPages.Count -ne 3) { throw 'Queue deadline diagnostics lost the outstanding windows.' }
$WorkerDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(60)
$script:responseMode='QueueRequestTimeout'; $script:requests.Clear(); $script:queueEvents.Clear()
Invoke-TenantQueueWorker $pollStart
$expiredRequest=@($script:queueEvents | Where-Object Code -eq 'RequestTimeout')
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Timeout' -or $expiredRequest.Count -ne 1 -or
    $expiredRequest[0].Details.Window -lt 1 -or $expiredRequest[0].Details.Page -ne 1 -or $expiredRequest[0].Details.RequestLimitSeconds -ne 20) {
    throw 'HTTP timeout published as a queue reading or missing page diagnostics.'
}
$script:responseMode='QueueTokenTimeout'; $script:requests.Clear(); $script:queueEvents.Clear()
Invoke-TenantQueueWorker $pollStart
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Timeout' -or $script:requests.Count -or
    @($script:queueEvents | Where-Object Code -eq 'TokenTimeout').Count -ne 1) { throw 'Token timeout was misclassified.' }

$script:responseMode='QueueThrottle'; $script:requests.Clear()
Invoke-TenantQueueWorker $pollStart
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Failed') { throw 'Throttled scan produced a count.' }
$backoff=(Get-Content -Raw -LiteralPath (Join-Path $LogDirectory '.trace-backoff-TenantQueue.json') | ConvertFrom-Json)
if ([datetimeoffset]$backoff.UntilUtc -lt [datetimeoffset]::UtcNow.AddSeconds(470)) { throw 'Lost Graph Retry-After.' }
$script:requests.Clear()
Invoke-TenantQueueWorker $pollStart
if ($result.TenantQueue -or $actualChecks.TenantQueueQuery -ne 'Failed' -or $script:requests.Count) {throw 'Tenant queue ignored its retry deadline.'}
} finally {
    if ([IO.Directory]::Exists($LogDirectory)) { [IO.Directory]::Delete($LogDirectory,$true) }
}
Write-Host 'Tenant-wide queue counts, interval tracking, complete pagination, throttling, privacy, and independent hourly quarantine verified.'
