# Tenant-wide Exchange Online trace collection. Only aggregates are persisted.
class TracePageLimitException : System.Exception {
    TracePageLimitException() : base('Trace list exceeds the configured maximum page count.') {}
}
function Get-TraceCheckNames {
    'TraceQuery'; 'TransportPending'; 'TransportDelivery'; 'TransportCoverage'; 'TransportDetails'; 'QuarantineQuery'; 'QuarantineDisposition'; 'TenantQueueQuery'
}
function Get-VerifiedTraceUri([string]$Uri) {
    # Next links are service-supplied. Never send a bearer token elsewhere.
    $u=[uri]$Uri
    if ($u.Scheme -cne 'https' -or $u.Host -cne 'graph.microsoft.com' -or -not $u.IsDefaultPort -or $u.UserInfo -or $u.Fragment -or $u.AbsolutePath -notmatch '^/v1\.0/admin/exchange/tracing/messageTraces(?:/[^/]+/getDetailsByRecipient\([^/]*\))?$') { throw 'Unexpected trace URL.' }
    return $u
}
function Stop-TraceHttpError([string]$Service,[int]$Status,[string]$Content,$Headers) {
    $code=$null; $requestId=$null; $retry=$null
    try { $c=($Content | ConvertFrom-Json).error.code; if ($c -match '^[A-Za-z0-9_.-]{1,100}$') { $code=$c } } catch {}
    $g=[guid]::Empty; if ([guid]::TryParse([string](@($Headers['request-id'])[0]),[ref]$g)) { $requestId=$g.ToString('D') }
    $n=0; if ([int]::TryParse([string](@($Headers['Retry-After'])[0]),[ref]$n)) { $retry=[math]::Max(0,$n) }
    Write-Diagnostic $Service TraceRequest HttpError @{HttpStatus=$Status;GraphErrorCode=$code;RequestId=$requestId;RetryAfterSeconds=$retry}
    if ($Status -eq 429) {
        # A bounded, private per-worker backoff survives later cron runs.
        $until=[datetimeoffset]::UtcNow.AddSeconds([math]::Max(300,[math]::Min(86400,[int]$retry)))
        Write-Atomic (Join-Path $LogDirectory ('.trace-backoff-'+$Service+'.json')) (@{UntilUtc=$until.ToString('o');ClientId=$TraceSettings.ClientId;TenantId=$TenantId.ToString('D')} | ConvertTo-Json -Compress)
    }
    throw 'Trace API returned an unsuccessful status.'
}
function Invoke-TraceGet([string]$Uri,[string]$Token,[string]$Service) {
    $u = Get-VerifiedTraceUri $Uri
    $r=Invoke-WebRequest -Method GET -Uri $u -Headers @{Authorization="Bearer $Token"} -SkipHttpErrorCheck -TimeoutSec $RequestTimeoutSeconds -MaximumRedirection 0
    if ([int]$r.StatusCode -ne 200) { Stop-TraceHttpError $Service $r.StatusCode $r.Content $r.Headers }
    return ($r.Content | ConvertFrom-Json -Depth 30)
}
function Get-TenantTraceWindow([datetimeoffset]$RunStarted,[int]$GraceMinutes) {
    $mature = $RunStarted.UtcDateTime.AddMinutes(-$GraceMinutes)
    $end = [datetimeoffset]($mature.Date.AddHours($mature.Hour))
    return @{ Start=$end.AddHours(-1); End=$end }
}

function Get-TransportTraceWindow([datetimeoffset]$RunStarted) {
    # A rolling snapshot is independent of prior runs, restarts and scheduler gaps.
    $end = [datetimeoffset]::FromUnixTimeSeconds($RunStarted.ToUnixTimeSeconds())
    return @{Start=$end.AddMinutes(-15); End=$end; WindowKind='Rolling'; LookbackMinutes=15}
}

function Get-TraceWindowUri($Window,[bool]$OnlyPending) {
    # Graph supports ge/le. Exclude exactly End locally to avoid double-counting
    # boundary deliveries in adjacent half-open intervals.
    $start = $Window.Start.ToString('yyyy-MM-ddTHH:mm:ssZ',[Globalization.CultureInfo]::InvariantCulture)
    $end = $Window.End.ToString('yyyy-MM-ddTHH:mm:ssZ',[Globalization.CultureInfo]::InvariantCulture)
    $filter = "receivedDateTime ge $start and receivedDateTime le $end"
    if ($OnlyPending) { $filter += " and status eq 'pending'" }
    return 'https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$top=5000&$filter=' + [uri]::EscapeDataString($filter)
}
function Add-TracePageRows([hashtable]$Rows,$Window,$Response,[bool]$OnlyPending,[datetimeoffset]$DeadlineUtc=[datetimeoffset]::MaxValue,[Collections.Generic.HashSet[string]]$MessageIds) {
    if ($response.value -isnot [array]) { throw 'Trace response missing an array of rows.' }
    foreach ($row in $response.value) {
        if ([datetimeoffset]::UtcNow -ge $DeadlineUtc) { throw [TimeoutException]::new('Trace row processing exceeded its deadline.') }
        $received = [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $row.receivedDateTime))
        if ($received -eq $Window.End) { continue }
        $traceId = [string]$row.id
        $recipient = [string]$row.recipientAddress
        $status = [string]$row.status
        if ($received -lt $Window.Start -or $received -gt $Window.End -or
            [string]::IsNullOrWhiteSpace($traceId) -or $traceId -match '[\p{C}/\\]' -or $traceId -in @('.','..') -or
            [string]::IsNullOrWhiteSpace($recipient) -or $recipient -match '\p{C}' -or
            [string]::IsNullOrWhiteSpace($status) -or ($OnlyPending -and $status -ne 'pending')) { throw 'Incomplete or out-of-window trace row.' }
        # Trace IDs can span several recipients. Keep the minimal row only in
        # worker memory. Duplicate rows must agree for the snapshot to count.
        $key = $traceId + [char]0 + $recipient
        if ($null -ne $MessageIds) {
            # A queue-wide scan only needs identifiers and a timestamp for
            # consistency checks. Keep a compact index across pages and windows.
            if ($rows.ContainsKey($key) -and $rows[$key] -ne $received.UtcTicks) { throw 'Conflicting trace rows across pages.' }
            $rows[$key] = $received.UtcTicks
            $null = $MessageIds.Add($traceId)
            continue
        }
        if ($rows.ContainsKey($key)) {
            $prior = $rows[$key]
            if ($prior.Status -ne $status -or $prior.ReceivedUtc -ne $received) { throw 'Conflicting trace rows across pages.' }
            continue
        }
        $rows[$key] = [pscustomobject]@{TraceId=$traceId; Recipient=$recipient; Status=$status; ReceivedUtc=$received}
    }
}
function Get-TenantTraceRows($Window,[string]$Token,[string]$Service,[switch]$OnlyPending,[hashtable]$PageBudget) {
    $uri = Get-TraceWindowUri $Window $OnlyPending
    $rows = @{}
    $seenPages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    while ($uri) {
        if ($seenPages.Contains($uri)) { throw 'Repeated trace pagination URL.' }
        if ($seenPages.Count -ge $TraceSettings.MaxPages -or ($PageBudget -and $PageBudget.Remaining -le 0)) {
            Write-Diagnostic $Service TraceList PageLimit @{MaxPages=$TraceSettings.MaxPages}
            throw [TracePageLimitException]::new()
        }
        $null = $seenPages.Add($uri)
        if ($PageBudget) { $PageBudget.Remaining-- }
        $response = Invoke-TraceGet $uri $Token $Service
        Add-TracePageRows $rows $Window $response $OnlyPending
        $uri = [string]$response.'@odata.nextLink'
    }
    return $rows
}

function Get-TenantTraceSummary([string]$Kind,$Window,[hashtable]$Rows,[datetimeoffset]$CollectedUtc) {
    $summary = [ordered]@{
        Scope='Tenant'; Complete=$true
        WindowStartUtc=$Window.Start.ToString('o'); WindowEndUtc=$Window.End.ToString('o')
        CollectedUtc=$CollectedUtc.ToUniversalTime().ToString('o'); Total=$Rows.Count
    }
    if ($Kind -eq 'Quarantine') {
        $summary.Quarantined=0; $summary.FilteredAsSpam=0
        foreach ($row in $Rows.Values) {
            if ($row.Status -eq 'quarantined') { $summary.Quarantined++ }
            elseif ($row.Status -eq 'filteredAsSpam') { $summary.FilteredAsSpam++ }
        }
        return $summary
    }
    $summary.WindowKind = $Window.WindowKind
    $summary.LookbackMinutes = $Window.LookbackMinutes
    $pendingMessageIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $summary += [ordered]@{
        Pending=0; PendingMessages=0; Failed=0; Delivered=0
        DetailCandidates=0; DetailsSampled=$null; Deferred=$null; ConnectorErrors=$null
        LateDelivered=$null; TransportSamples=$null; TransportSecondsSum=$null
    }
    foreach ($row in $Rows.Values) {
        switch ($row.Status) {
            'pending' {
                $summary.Pending++
                $null = $pendingMessageIds.Add($row.TraceId)
            }
            'delivered' { $summary.Delivered++ }
            'failed' { $summary.Failed++ }
        }
    }
    $summary.PendingMessages = $pendingMessageIds.Count
    $summary.DetailCandidates = $summary.Pending + $summary.Failed + $summary.Delivered
    return $summary
}

function Get-PendingAgeSummary($ReceivedTicks,[datetimeoffset]$CollectedUtc,[datetimeoffset]$DeadlineUtc=[datetimeoffset]::MaxValue) {
    $ages = @{Stuck=0; StuckAfterMinutes=$TraceSettings.StuckAfterMinutes; OldestPendingSeconds=$null; AveragePendingSeconds=$null}
    $totalSeconds = 0.0
    $count = 0
    foreach ($ticks in $ReceivedTicks) {
        if ([datetimeoffset]::UtcNow -ge $DeadlineUtc) { throw [TimeoutException]::new('Queue age aggregation exceeded its deadline.') }
        $seconds = ($CollectedUtc.UtcTicks - [long]$ticks) / [double][TimeSpan]::TicksPerSecond
        if ($seconds -lt 0) { throw 'Pending receipt is later than collection.' }
        if ($seconds -ge 60*$TraceSettings.StuckAfterMinutes) { $ages.Stuck++ }
        $ages.OldestPendingSeconds = [math]::Max([double]$ages.OldestPendingSeconds,$seconds)
        $totalSeconds += $seconds
        $count++
    }
    if ($count) {
        $ages.OldestPendingSeconds = [math]::Round($ages.OldestPendingSeconds,3)
        $ages.AveragePendingSeconds = [math]::Round($totalSeconds/$count,3)
    }
    return $ages
}

function Get-TenantDetailSample([hashtable]$Rows,[string]$Token) {
    # The sample favours pending/failed recipients. Its counts are independent
    # of the complete list aggregates; a partial sample is never committed.
    $candidates = $Rows.Values | Where-Object { $_.Status -in @('pending','failed','delivered') } |
        Sort-Object @{Expression={$_.Status -eq 'delivered'}},@{Expression={$_.ReceivedUtc};Descending=$true},TraceId,Recipient |
        Select-Object -First $TraceSettings.MaxDetails
    $sample = @{DetailsSampled=0; Deferred=0; ConnectorErrors=0; LateDelivered=0; TransportSamples=0; TransportSecondsSum=0.0}
    foreach ($row in $candidates) {
        $recipient = [uri]::EscapeDataString($row.Recipient.Replace("'","''"))
        $id = [uri]::EscapeDataString($row.TraceId)
        $uri = "https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces/$id/getDetailsByRecipient(recipientAddress='$recipient')"
        $response = Invoke-TraceGet $uri $Token Transport
        if ($response.value -isnot [array] -or $response.'@odata.nextLink') { throw 'Trace detail sample incomplete.' }
        if (-not $response.value.Count) { continue }
        $deferred=$false; $connector=$false; $deliveredAt=$null
        foreach ($event in $response.value) {
            if ($event.event -isnot [string] -or [string]::IsNullOrWhiteSpace($event.event)) {
                throw 'Trace detail event missing its type.'
            }
            $kind = $event.event
            if ($kind -in @('Defer','Deferred')) { $deferred=$true }
            if ($kind -in @('Fail','Failed','Defer','Deferred') -and
                ([string]$event.description+' '+[string]$event.action) -match '(?i)\b(connector|TLS|certificate|routing|smart host|smarthost)\b') { $connector=$true }
            if ($kind -eq 'Deliver' -and $event.dateTime) {
                $time = [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $event.dateTime))
                if (-not $deliveredAt -or $time -lt $deliveredAt) { $deliveredAt=$time }
            }
        }
        $sample.DetailsSampled++
        if ($deferred) { $sample.Deferred++ }
        if ($connector) { $sample.ConnectorErrors++ }
        if ($deliveredAt -and $deliveredAt -ge $row.ReceivedUtc) {
            $duration = $deliveredAt - $row.ReceivedUtc
            $sample.TransportSamples++; $sample.TransportSecondsSum += [math]::Round($duration.TotalSeconds,3)
            if ($duration.TotalMinutes -ge $TraceSettings.LateAfterMinutes) { $sample.LateDelivered++ }
        }
    }
    return $sample
}

function Test-TraceBackoff([string]$Kind) {
    $path = Join-Path $LogDirectory ('.trace-backoff-'+$Kind+'.json')
    if (-not [IO.File]::Exists($path)) { return $false }
    $state = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    return $state.ClientId -eq $TraceSettings.ClientId -and $state.TenantId -eq $TenantId.ToString('D') -and
        [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $state.UntilUtc)) -gt [datetimeoffset]::UtcNow
}

function Test-TraceTimeoutException([Exception]$Exception) {
    while ($Exception) {
        if ($Exception -is [TimeoutException] -or $Exception -is [OperationCanceledException]) { return $true }
        $Exception = $Exception.InnerException
    }
    return $false
}
function New-TenantQueueClient([string]$Token) {
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [timespan]::FromSeconds($RequestTimeoutSeconds)
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$Token)
    return $client
}
function Get-TenantQueueCounts([datetimeoffset]$Start,[datetimeoffset]$End,[string]$Token,[datetimeoffset]$DeadlineUtc) {
    if ($Start -ne $End.AddHours(-1)) { throw 'Queue receipt window must cover exactly one hour.' }
    $waiting = [Collections.Generic.Queue[object]]::new()
    $range = @{Index=1; Start=$Start; End=$End; Seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)}
    $range.Uri = Get-TraceWindowUri $range $true
    $waiting.Enqueue($range)
    $windowCount = 1
    $maxRequests = $TraceSettings.MaxPages
    $sent = 0
    $finished = 0
    $recipients = @{}
    $messages = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $requestRange = $null
    $active = [Collections.Generic.List[object]]::new()
    $client = New-TenantQueueClient $Token
    $cancel = [Threading.CancellationTokenSource]::new()
    try {
        while ($waiting.Count -or $active.Count) {
            while ($active.Count -lt 1 -and $waiting.Count) {
                if ([datetimeoffset]::UtcNow -ge $DeadlineUtc) { throw [TimeoutException]::new('Queue scan deadline reached.') }
                $range = $waiting.Dequeue()
                if ($range.Seen.Count -ge $TraceSettings.MaxPages -or $sent -ge $maxRequests) {
                    Write-Diagnostic TenantQueue TraceList PageLimit @{Window=$range.Index; Requests=$sent; MaxRequests=$maxRequests}
                    throw [TracePageLimitException]::new()
                }
                $uri = Get-VerifiedTraceUri $range.Uri
                if ($uri.AbsolutePath -cne '/v1.0/admin/exchange/tracing/messageTraces' -or -not $range.Seen.Add($range.Uri)) {
                    throw 'Invalid queue pagination URL.'
                }
                $sent++
                Write-Diagnostic TenantQueue TraceList PageStarted @{Window=$range.Index; Windows=$windowCount; Page=$range.Seen.Count} INFO
                $range.SentUtc = [datetimeoffset]::UtcNow
                $requestRange = $range
                $range.Task = $client.GetAsync($uri,$cancel.Token)
                $requestRange = $null
                $active.Add($range)
            }
            $remaining = [int][math]::Floor(($DeadlineUtc - [datetimeoffset]::UtcNow).TotalMilliseconds)
            if ($remaining -le 0) { throw [TimeoutException]::new('Queue scan deadline reached.') }
            $index = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$active.Task,$remaining)
            if ($index -lt 0) { throw [TimeoutException]::new('Queue scan deadline reached.') }
            $range = $active[$index]
            $active.RemoveAt($index)
            $requestRange = $range
            $response = $range.Task.GetAwaiter().GetResult()
            try {
                # GetAsync buffers the complete body under the request timeout.
                $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if ([int]$response.StatusCode -ne 200) {
                    $headers = @{}
                    foreach ($header in $response.Headers) { $headers[$header.Key] = $header.Value }
                    Stop-TraceHttpError TenantQueue $response.StatusCode $content $headers
                }
                $page = ConvertFrom-Json -InputObject $content -Depth 30 -ErrorAction Stop
            } finally { $response.Dispose() }
            $requestRange = $null
            Add-TracePageRows $recipients $range $page $true $DeadlineUtc $messages
            $range.Uri = [string]$page.'@odata.nextLink'
            if ($range.Uri) { $waiting.Enqueue($range) } else { $finished++ }
            Write-Diagnostic TenantQueue TraceList PageCompleted @{
                Window=$range.Index; Page=$range.Seen.Count; CompletedWindows=$finished; Windows=$windowCount
                ElapsedMs=[int]([datetimeoffset]::UtcNow-$range.SentUtc).TotalMilliseconds; HasNextPage=[bool]$range.Uri
            } INFO
        }
        if ([datetimeoffset]::UtcNow -ge $DeadlineUtc) { throw [TimeoutException]::new('Queue scan deadline reached.') }
        $collected = [datetimeoffset]::UtcNow
        $counts = @{PendingMessages=$messages.Count; PendingRecipients=$recipients.Count; CollectedUtc=$collected.ToString('o')}
        $counts += Get-PendingAgeSummary $recipients.Values $collected $DeadlineUtc
        return $counts
    } catch {
        $now = [datetimeoffset]::UtcNow
        if (Test-TraceTimeoutException $_.Exception) {
            if ($requestRange) {
                Write-Diagnostic TenantQueue TraceList RequestTimeout @{
                    Window=$requestRange.Index; Page=$requestRange.Seen.Count
                    RequestLimitSeconds=$RequestTimeoutSeconds; ElapsedMs=[int]($now-$requestRange.SentUtc).TotalMilliseconds
                }
            } else {
                $outstanding = @(foreach ($item in $active) {
                    @{Window=$item.Index; Page=$item.Seen.Count; ElapsedMs=[int]($now-$item.SentUtc).TotalMilliseconds}
                })
                Write-Diagnostic TenantQueue TraceList ScanDeadline @{DeadlineUtc=$DeadlineUtc.ToString('o'); OutstandingPages=$outstanding}
            }
        }
        Write-Diagnostic TenantQueue TraceList ScanIncomplete @{CompletedWindows=$finished; Windows=$windowCount; Requests=$sent}
        throw
    } finally {
        $cancel.Cancel()
        $client.Dispose()
        $cancel.Dispose()
    }
}

function Invoke-TenantQueueWorker([datetimeoffset]$RunStarted) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $result.TenantQueue = $null
    $stage = 'OAuthToken'
    Set-Check TransportPending Skipped 'The one-hour pending query has not completed.'
    try {
        if (Test-TraceBackoff TenantQueue) {
            Set-Check TenantQueueQuery Failed 'Tenant pending scan deferred by previous throttling response.'
            return
        }
        # Account for process startup and reserve time for the worker checkpoint.
        $hardDeadline = Get-Variable WorkerDeadlineUtc -ValueOnly -ErrorAction SilentlyContinue
        if (-not $hardDeadline) { $hardDeadline = [datetimeoffset]::UtcNow.AddSeconds($WorkerLimits.TenantQueue) }
        $deadline = ([datetimeoffset]$hardDeadline).AddSeconds(-5)
        $remaining = [int][math]::Floor(($deadline - [datetimeoffset]::UtcNow).TotalSeconds)
        if ($remaining -lt 1) {
            Write-Diagnostic TenantQueue OAuthToken WorkerBudgetExpired @{DeadlineUtc=$deadline.ToString('o')}
            throw [TimeoutException]::new('Queue worker budget exhausted before token acquisition.')
        }
        $tokenTimeout = [math]::Min($RequestTimeoutSeconds,$remaining)
        Write-Diagnostic TenantQueue OAuthToken Starting @{RemainingSeconds=$remaining; RequestLimitSeconds=$tokenTimeout} INFO
        $token = Get-AppToken ([guid]$TraceSettings.ClientId) 'https://graph.microsoft.com' $TraceSettings.Secret $TraceSettings.Thumbprint -HttpTimeoutSeconds $tokenTimeout
        $stage = 'TraceQuery'
        $end = [datetimeoffset]::FromUnixTimeSeconds($RunStarted.ToUnixTimeSeconds())
        $start = $end.AddHours(-1)
        $counts = Get-TenantQueueCounts $start $end $token $deadline
        $result.TenantQueue = [ordered]@{
            Complete=$true; WindowKind='Rolling'; LookbackMinutes=60
            WindowStartUtc=$start.ToString('o'); WindowEndUtc=$end.ToString('o')
            CollectedUtc=$counts.CollectedUtc; PendingMessages=$counts.PendingMessages; PendingRecipients=$counts.PendingRecipients
            Stuck=$counts.Stuck; StuckAfterMinutes=$counts.StuckAfterMinutes
            OldestPendingSeconds=$counts.OldestPendingSeconds; AveragePendingSeconds=$counts.AveragePendingSeconds
        }
        Set-Check TenantQueueQuery Passed 'Pending trace scan completed for messages received in the last hour.' (Get-Elapsed $sw)
        Set-Check TransportPending $(if ($counts.Stuck) {'Failed'} else {'Passed'}) "Pending messages received in the last hour: $($counts.PendingMessages). Pending recipient deliveries at or above the configured age threshold: $($counts.Stuck)."
    } catch {
        $result.TenantQueue = $null
        $timedOut = Test-TraceTimeoutException $_.Exception
        if ($timedOut -and $stage -eq 'OAuthToken' -and $tokenTimeout) {
            Write-Diagnostic TenantQueue OAuthToken TokenTimeout @{RequestLimitSeconds=$tokenTimeout; DeadlineUtc=$deadline.ToString('o')}
        }
        Write-FailureDiagnostic TenantQueue $stage $_
        if ($timedOut) {
            Set-Check TenantQueueQuery Timeout 'Tenant pending trace scan timed out; queue count unavailable.' (Get-Elapsed $sw)
        } else {
            Set-Check TenantQueueQuery Failed 'Tenant pending trace scan incomplete; queue count unavailable.' (Get-Elapsed $sw)
        }
    }
}

function Invoke-TraceWorker([ValidateSet('Transport','Quarantine')][string]$Kind,[datetimeoffset]$RunStarted) {
    $queryCheck = if ($Kind -eq 'Transport') {'TraceQuery'} else {'QuarantineQuery'}
    $result[$Kind] = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (Test-TraceBackoff $Kind) {
            Set-Check $queryCheck Failed 'Trace request deferred by previous throttling response.'
            return
        }
        $window = if ($Kind -eq 'Transport') { Get-TransportTraceWindow $RunStarted }
                  else { Get-TenantTraceWindow $RunStarted $TraceSettings.VisibilityGraceMinutes }
        $token = Get-AppToken ([guid]$TraceSettings.ClientId) 'https://graph.microsoft.com' $TraceSettings.Secret $TraceSettings.Thumbprint
        $rows = Get-TenantTraceRows $window $token $Kind
        $summary = Get-TenantTraceSummary $Kind $window $rows ([datetimeoffset]::UtcNow)
        $result[$Kind] = $summary
        Set-Check $queryCheck Passed 'Tenant trace query completed for the full receipt interval.' (Get-Elapsed $sw)
    } catch {
        Write-FailureDiagnostic $Kind TraceQuery $_
        Set-Check $queryCheck Failed 'Tenant trace query incomplete; measures unavailable.' (Get-Elapsed $sw)
        return
    }
    if ($Kind -eq 'Quarantine') {
        Set-Check QuarantineDisposition Passed "Quarantined recipient deliveries: $($summary.Quarantined). Filtered as spam: $($summary.FilteredAsSpam)."
        return
    }
    Set-Check TransportCoverage Passed "All trace pages read for the reported interval; $($summary.Total) recipient deliveries."
    $elevated = $summary.Total -gt 0 -and $summary.Failed -ge $TraceSettings.FailureWarningMinCount -and
        100.0*$summary.Failed -ge $TraceSettings.FailureRateWarningPercent*$summary.Total
    Set-Check TransportDelivery $(if ($elevated) {'Failed'} else {'Passed'}) "Failed recipient deliveries: $($summary.Failed) of $($summary.Total)."
    if ($TraceSettings.MaxDetails -eq 0 -or $summary.DetailCandidates -eq 0) {
        $reason = if ($TraceSettings.MaxDetails -eq 0) { 'Detail sampling disabled.' } else { 'No eligible recipient deliveries for detail sampling.' }
        Set-Check TransportDetails Skipped $reason
        return
    }
    $sw.Restart()
    try {
        $sample = Get-TenantDetailSample $rows $token
        foreach ($k in $sample.Keys) { $summary[$k] = $sample[$k] }
        $state = if ($sample.ConnectorErrors) { 'Failed' } elseif ($sample.DetailsSampled) { 'Passed' } else { 'Skipped' }
        $reason = if ($sample.DetailsSampled) { "Sampled recipient deliveries: $($sample.DetailsSampled). Connector error indications: $($sample.ConnectorErrors)." } else { 'Detail queries succeeded; no detail events available.' }
        Set-Check TransportDetails $state $reason (Get-Elapsed $sw)
    } catch {
        Write-FailureDiagnostic Transport Details $_
        Set-Check TransportDetails Failed 'Trace detail sample incomplete; sample measurements unavailable.' (Get-Elapsed $sw)
    }
}
