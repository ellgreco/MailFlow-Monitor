# Tenant-wide Exchange Online trace collection. Only aggregates are persisted.
class TracePageLimitException : System.Exception {
    TracePageLimitException() : base('Trace list exceeds the configured maximum page count.') {}
}
function Get-TraceCheckNames {
    'TraceQuery'; 'TransportPending'; 'TransportDelivery'; 'TransportCoverage'; 'TransportDetails'; 'QuarantineQuery'; 'QuarantineDisposition'; 'TenantQueueQuery'
}
function Invoke-TraceGet([string]$Uri,[string]$Token,[string]$Service) {
    # Next links are service-supplied. Never send a bearer token elsewhere.
    $u=[uri]$Uri
    if ($u.Scheme -cne 'https' -or $u.Host -cne 'graph.microsoft.com' -or -not $u.IsDefaultPort -or $u.UserInfo -or $u.Fragment -or $u.AbsolutePath -notmatch '^/v1\.0/admin/exchange/tracing/messageTraces(?:/[^/]+/getDetailsByRecipient\([^/]*\))?$') { throw 'Unexpected trace URL.' }
    $r=Invoke-WebRequest -Method GET -Uri $u -Headers @{Authorization="Bearer $Token"} -SkipHttpErrorCheck -TimeoutSec $RequestTimeoutSeconds -MaximumRedirection 0
    if ([int]$r.StatusCode -ne 200) {
        $code=$null; $requestId=$null; $retry=$null
        try { $c=($r.Content | ConvertFrom-Json).error.code; if ($c -match '^[A-Za-z0-9_.-]{1,100}$') { $code=$c } } catch {}
        $g=[guid]::Empty; if ([guid]::TryParse([string](@($r.Headers['request-id'])[0]),[ref]$g)) { $requestId=$g.ToString('D') }
        $n=0; if ([int]::TryParse([string](@($r.Headers['Retry-After'])[0]),[ref]$n)) { $retry=[math]::Max(0,$n) }
        Write-Diagnostic $Service TraceRequest HttpError @{HttpStatus=[int]$r.StatusCode;GraphErrorCode=$code;RequestId=$requestId;RetryAfterSeconds=$retry}
        if ([int]$r.StatusCode -eq 429) {
            # A bounded, private per-worker backoff survives later cron runs.
            $until=[datetimeoffset]::UtcNow.AddSeconds([math]::Max(300,[math]::Min(86400,[int]$retry)))
            Write-Atomic (Join-Path $LogDirectory ('.trace-backoff-'+$Service+'.json')) (@{UntilUtc=$until.ToString('o');ClientId=$TraceSettings.ClientId;TenantId=$TenantId.ToString('D')} | ConvertTo-Json -Compress)
        }
        throw 'Trace API returned an unsuccessful status.'
    }
    return ($r.Content | ConvertFrom-Json -Depth 30)
}
function Get-TenantTraceWindow([datetimeoffset]$RunStarted,[int]$GraceMinutes) {
    $mature = $RunStarted.UtcDateTime.AddMinutes(-$GraceMinutes)
    $end = [datetimeoffset]($mature.Date.AddHours($mature.Hour))
    return @{ Start=$end.AddHours(-1); End=$end }
}

function ConvertTo-TransportCutoff($Value) {
    if ($Value -is [string]) {
        if ($Value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.0{1,7})?(Z|\+00:00)$') { throw 'Invalid transport cutoff format.' }
    } elseif ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { throw 'Transport cutoff is missing a timezone.' }
    } elseif ($Value -isnot [datetimeoffset]) { throw 'Missing transport cutoff.' }
    $cutoff = [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $Value))
    if ($cutoff.Ticks % [TimeSpan]::TicksPerSecond -ne 0) { throw 'Invalid transport cutoff precision.' }
    return $cutoff
}

function Get-TransportPendingIndex($TrackingRows,[datetimeoffset]$End) {
    if ($TrackingRows -isnot [array]) { throw 'Pending recipient index is missing.' }
    $index = @{}
    foreach ($entry in $TrackingRows) {
        if ($entry.Key -isnot [string] -or $entry.Key -cnotmatch '^[0-9a-f]{64}$' -or $index.ContainsKey($entry.Key)) { throw 'Invalid pending recipient key.' }
        $received = ConvertTo-TransportCutoff $entry.ReceivedUtc
        if ($received -ge $End) { throw 'Pending receipt lies beyond the prior poll.' }
        $index.Add($entry.Key,$received)
    }
    return $index
}

function Read-TransportCursor([switch]$IncludePending) {
    $path = Join-Path $LogDirectory '.transport-cursor.json'
    try {
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.FileNotFoundException] { return }
        catch [IO.DirectoryNotFoundException] { return }
        if ($attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid cursor file.' }
        $cursor = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($cursor.SchemaVersion -ne 1 -or -not $cursor.TenantId -or -not $cursor.ClientId) { throw 'Invalid cursor schema.' }
        $storedTenant = [guid]::Parse($cursor.TenantId)
        $storedApp = [guid]::Parse($cursor.ClientId)
        if ($storedTenant -ne $TenantId -or $storedApp -ne $TraceSettings.ClientId) {
            Write-Diagnostic Transport Cursor IdentityChanged @{} INFO
            return
        }
        $end = ConvertTo-TransportCutoff $cursor.WindowEndUtc
        $index = Get-TransportPendingIndex $cursor.PendingRows $end
        if ($IncludePending) { return @{End=$end; Pending=$index} }
        return $end
    } catch {
        Write-Diagnostic Transport Cursor InvalidCursor @{}
        throw 'Unable to read the last successful transport poll.'
    }
}

function Save-TransportCursor($Snapshot,$TrackingRows) {
    # The coordinator holds the run lock and calls this after writing the private report.
    if ($Snapshot.Scope -ne 'Tenant' -or $Snapshot.WindowKind -ne 'SinceLastRun' -or
        $Snapshot.Complete -isnot [bool] -or -not $Snapshot.Complete) { throw 'Incomplete transport results cannot advance the cursor.' }
    $end = ConvertTo-TransportCutoff $Snapshot.WindowEndUtc
    $start = ConvertTo-TransportCutoff $Snapshot.WindowStartUtc
    if ($start -ge $end -or $start -lt $end.AddDays(-10)) { throw 'Invalid transport poll interval.' }
    $previous = Read-TransportCursor
    if ($previous -and $end -le $previous) { return }
    $index = Get-TransportPendingIndex $TrackingRows $end
    if ($index.Count -lt $Snapshot.Pending -or ($Snapshot.PreviousPendingAssessed -and
        $index.Count -ne ([long]$Snapshot.Pending + [long]$Snapshot.PreviouslyPendingRecipients))) { throw 'Pending index count differs from its snapshot.' }
    $clean = @(foreach ($entry in $index.GetEnumerator()) { @{Key=$entry.Key; ReceivedUtc=$entry.Value.ToString('o')} })
    $cursor = [ordered]@{SchemaVersion=1; TenantId=$TenantId.ToString('D'); ClientId=([guid]$TraceSettings.ClientId).ToString('D'); WindowEndUtc=$end.ToString('o'); PendingRows=$clean}
    Write-Atomic (Join-Path $LogDirectory '.transport-cursor.json') ($cursor | ConvertTo-Json -Depth 4 -Compress)
}

function Reset-TransportArrivalWindow($Window,[int]$IntervalMinutes) {
    if (-not $Window.GapStart) { $Window.GapStart=$Window.Start }
    $Window.Start=$Window.End.AddMinutes(-$IntervalMinutes)
    $Window.BaselineKind='CoverageReset'
    Write-Diagnostic Transport TraceWindow CoverageReset @{GapStartUtc=$Window.GapStart.ToString('o'); IntervalMinutes=$IntervalMinutes}
}

function Get-TransportTraceWindow([datetimeoffset]$RunStarted,[int]$IntervalMinutes) {
    # Graph accepts UTC filters at second precision. Persist the exact exclusive upper bound.
    $end = [datetimeoffset]::FromUnixTimeSeconds($RunStarted.ToUnixTimeSeconds())
    $cursor = Read-TransportCursor -IncludePending
    if ($null -eq $cursor) { return @{Start=$end.AddMinutes(-$IntervalMinutes); End=$end; BaselineKind='FirstRun'; PreviousPendingAssessed=$false} }
    $previous = $cursor.End
    if ($previous -ge $end) {
        Write-Diagnostic Transport Cursor NonIncreasingCutoff @{}
        throw 'Current run does not follow the last successful transport poll.'
    }
    $window=@{Start=$previous; End=$end; BaselineKind='PreviousSuccess'; PreviousPending=$cursor.Pending; PreviousPendingAssessed=$true}
    $horizon=$end.AddDays(-90)
    foreach ($key in @($cursor.Pending.Keys)) {
        $received=$cursor.Pending[$key]
        if ($received -le $horizon) {
            if (-not $window.GapStart -or $received -lt $window.GapStart) { $window.GapStart=$received }
            $cursor.Pending.Remove($key)
        }
    }
    if ($window.GapStart) {
        $window.PreviousPendingAssessed=$false
        $window.BaselineKind='CoverageReset'
        Write-Diagnostic Transport TraceWindow PendingRetentionExpired @{OldestUnverifiableUtc=$window.GapStart.ToString('o')}
    }
    # Graph permits a maximum ten-day arrival interval per request.
    if ($previous -lt $end.AddDays(-10)) { Reset-TransportArrivalWindow $window $IntervalMinutes }
    return $window
}

function Get-TenantTraceRows($Window,[string]$Token,[string]$Service,[switch]$OnlyPending,[hashtable]$PageBudget) {
    # Graph supports ge/le. Exclude exactly End locally to avoid double-counting
    # boundary deliveries in adjacent half-open intervals.
    $start = $Window.Start.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $end = $Window.End.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $filter = "receivedDateTime ge $start and receivedDateTime le $end"
    if ($OnlyPending) { $filter += " and status eq 'pending'" }
    $uri = 'https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces?$top=5000&$filter=' + [uri]::EscapeDataString($filter)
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
        if ($response.value -isnot [array]) { throw 'Trace response missing an array of rows.' }
        foreach ($row in $response.value) {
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
            if ($rows.ContainsKey($key)) {
                $prior = $rows[$key]
                if ($prior.Status -ne $status -or $prior.ReceivedUtc -ne $received) { throw 'Conflicting trace rows across pages.' }
                continue
            }
            $rows[$key] = [pscustomobject]@{TraceId=$traceId; Recipient=$recipient; Status=$status; ReceivedUtc=$received}
        }
        $uri = [string]$response.'@odata.nextLink'
    }
    return $rows
}

function Get-TransportPendingKey($Row) {
    $normalized = $Row.TraceId.ToLowerInvariant() + [char]0 + $Row.Recipient.ToLowerInvariant()
    $bytes = [Text.Encoding]::UTF8.GetBytes($normalized)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-PreviouslyPendingRows($Window,[string]$Token) {
    $index = $Window.PreviousPending
    $confirmed = @{}
    if (-not $index -or -not $index.Count) { return $confirmed }
    # Re-read only receipt ranges that contain tracked deliveries. Graph requires
    # second-precision bounds at most ten days apart. All ranges share a page limit.
    $ranges = [Collections.Generic.List[object]]::new()
    $range = $null
    foreach ($received in ($index.Values | Sort-Object -Unique)) {
        if (-not $range -or $received -ge $range.Start.AddDays(10)) {
            $range = @{Start=$received; End=$null}
            $ranges.Add($range)
        }
        $range.End = $received.AddSeconds(1)
    }
    $budget = @{Remaining=$TraceSettings.MaxPages}
    foreach ($range in $ranges) {
        $rows = Get-TenantTraceRows $range $Token Transport -OnlyPending -PageBudget $budget
        foreach ($row in $rows.Values) {
            $key = Get-TransportPendingKey $row
            if ($index.ContainsKey($key)) { $confirmed[$key]=$row }
        }
    }
    return $confirmed
}

function Get-TenantTraceSummary([string]$Kind,$Window,[hashtable]$Rows,[datetimeoffset]$CollectedUtc,[hashtable]$PreviouslyPending) {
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
    if ($Window.BaselineKind) {
        $summary.WindowKind = 'SinceLastRun'
        $summary.BaselineKind = $Window.BaselineKind
        if ($Window.GapStart) { $summary.GapStartUtc = $Window.GapStart.ToString('o') }
    }
    $pendingMessageIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pendingRows = [Collections.Generic.List[object]]::new()
    $summary += [ordered]@{
        Pending=0; Stuck=0; StuckAfterMinutes=$TraceSettings.StuckAfterMinutes; OldestPendingSeconds=$null; Failed=0; Delivered=0
        DetailCandidates=0; DetailsSampled=$null; Deferred=$null; ConnectorErrors=$null
        LateDelivered=$null; TransportSamples=$null; TransportSecondsSum=$null
    }
    foreach ($row in $Rows.Values) {
        switch ($row.Status) {
            'pending' {
                $summary.Pending++
                $null = $pendingMessageIds.Add($row.TraceId)
                $pendingRows.Add($row)
            }
            'delivered' { $summary.Delivered++ }
            'failed' { $summary.Failed++ }
        }
    }
    $summary.PendingMessages = $pendingMessageIds.Count
    $summary.PreviousPendingAssessed = [bool]$Window.PreviousPendingAssessed
    $summary.PreviouslyPendingMessages = $null
    $summary.PreviouslyPendingRecipients = $null
    $summary.ObservedPendingMessages = $null
    $summary.ObservedPendingRecipients = $null
    $olderMessageIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $PreviouslyPending.Values) {
        $pendingRows.Add($row)
        $null = $pendingMessageIds.Add($row.TraceId)
        $null = $olderMessageIds.Add($row.TraceId)
    }
    if ($summary.PreviousPendingAssessed) {
        if ($null -eq $PreviouslyPending) { throw 'Missing recheck for previously observed pending deliveries.' }
        $summary.PreviouslyPendingMessages = $olderMessageIds.Count
        $summary.PreviouslyPendingRecipients = $PreviouslyPending.Count
        $summary.ObservedPendingMessages = $pendingMessageIds.Count
        $summary.ObservedPendingRecipients = $pendingRows.Count
    }
    $summary.InternalPendingRows = @(foreach ($row in $pendingRows) {
        $age = ($CollectedUtc - $row.ReceivedUtc).TotalSeconds
        if ($age -ge 60*$TraceSettings.StuckAfterMinutes) { $summary.Stuck++ }
        $summary.OldestPendingSeconds = [math]::Round([math]::Max([double]$summary.OldestPendingSeconds,$age),0)
        $second = [datetimeoffset]::FromUnixTimeSeconds($row.ReceivedUtc.ToUnixTimeSeconds())
        @{Key=(Get-TransportPendingKey $row); ReceivedUtc=$second.ToString('o')}
    })
    $summary.DetailCandidates = $summary.Pending + $summary.Failed + $summary.Delivered
    return $summary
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
            $kind = [string]$event.event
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

function Invoke-TenantQueueWorker([datetimeoffset]$RunStarted) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $result.TenantQueue = $null
    try {
        if (Test-TraceBackoff TenantQueue) {
            Set-Check TenantQueueQuery Failed 'Tenant pending scan deferred by previous throttling response.'
            return
        }
        $token = Get-AppToken ([guid]$TraceSettings.ClientId) 'https://graph.microsoft.com' $TraceSettings.Secret $TraceSettings.Thumbprint
        $end = [datetimeoffset]::FromUnixTimeSeconds($RunStarted.ToUnixTimeSeconds())
        $start = [datetimeoffset]($end.UtcDateTime.Date.AddDays(-89))
        $budget = @{Remaining=9 + $TraceSettings.MaxPages - 1}
        $messages = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $recipients = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        # The current UTC date plus the previous 89 dates fit in nine API ranges.
        # Hold identifiers in worker memory only; publish counts after every page succeeds.
        for ($lower=$start; $lower -lt $end; $lower=$upper) {
            $upper=$lower.AddDays(10)
            if ($upper -gt $end) { $upper=$end }
            $rows = Get-TenantTraceRows @{Start=$lower; End=$upper} $token TenantQueue -OnlyPending -PageBudget $budget
            foreach ($item in $rows.GetEnumerator()) {
                $null = $recipients.Add($item.Key)
                $null = $messages.Add($item.Value.TraceId)
            }
        }
        $result.TenantQueue = [ordered]@{
            Complete=$true; WindowStartUtc=$start.ToString('o'); WindowEndUtc=$end.ToString('o')
            CollectedUtc=[datetimeoffset]::UtcNow.ToString('o'); PendingMessages=$messages.Count; PendingRecipients=$recipients.Count
        }
        Set-Check TenantQueueQuery Passed 'Tenant pending trace scan completed across the retained receipt dates.' (Get-Elapsed $sw)
    } catch {
        $result.TenantQueue = $null
        Write-FailureDiagnostic TenantQueue TraceQuery $_
        Set-Check TenantQueueQuery Failed 'Tenant pending trace scan incomplete; queue count unavailable.' (Get-Elapsed $sw)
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
        $interval = (Get-DashboardSettings $DashboardSettings).IntervalMinutes
        $window = if ($Kind -eq 'Transport') { Get-TransportTraceWindow $RunStarted $interval }
                  else { Get-TenantTraceWindow $RunStarted $TraceSettings.VisibilityGraceMinutes }
        $token = Get-AppToken ([guid]$TraceSettings.ClientId) 'https://graph.microsoft.com' $TraceSettings.Secret $TraceSettings.Thumbprint
        try { $rows = Get-TenantTraceRows $window $token $Kind }
        catch [TracePageLimitException] {
            if ($Kind -ne 'Transport' -or $window.BaselineKind -eq 'FirstRun' -or
                $window.Start -ge $window.End.AddMinutes(-$interval)) { throw }
            Reset-TransportArrivalWindow $window $interval
            $rows = Get-TenantTraceRows $window $token $Kind
        }
        $previouslyPending = if ($Kind -eq 'Transport') { Get-PreviouslyPendingRows $window $token }
        $summary = Get-TenantTraceSummary $Kind $window $rows ([datetimeoffset]::UtcNow) $previouslyPending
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
    $previousCount = if ($summary.PreviousPendingAssessed) { $summary.PreviouslyPendingMessages } else { 'unknown' }
    Set-Check TransportPending $(if ($summary.Stuck) {'Failed'} else {'Passed'}) "New pending messages: $($summary.PendingMessages). Previously observed messages still pending: $previousCount. Recipient deliveries at or above the configured age threshold: $($summary.Stuck)."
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
