# Collect only raw, sanitized measurements. All aggregation is done in the browser.
. (Join-Path $PSScriptRoot 'TimeZones.ps1')
function Get-DashboardSettings([hashtable]$Overrides) {
    $settings = @{ StartTime='07:00'; EndTime='20:00'; IntervalMinutes=10; TimeZone='Europe/Stockholm'; MaxRunSeconds=540; StatisticsEnabled=$true; RetentionDays=30; RefreshSeconds=120; TraceEnabled=$false }
    if ($Overrides) { foreach ($key in @($settings.Keys)) { if ($Overrides.ContainsKey($key)) { $settings[$key]=$Overrides[$key] } } }
    return $settings
}
function Get-ExchangeServiceCheckNames {
    'GraphAuthentication','GraphMailAccess','GraphMail','IMAPAuthentication','IMAPMail','MailCleanup','CalendarCreate','Calendar','CalendarDelete','ContactCreate','Contacts','ContactDelete'
}
function Get-ServiceStatusCheckNames {
    'SMTP'
    Get-ExchangeServiceCheckNames
}
function Get-StatisticsCheckNames {
    Get-ServiceStatusCheckNames
    'TraceQuery','TransportPending','TransportDelivery','TransportCoverage','TransportDetails','TenantQueueQuery','QuarantineQuery','QuarantineDisposition'
}
function Get-OverallServiceResult($CheckResults) {
    $smtp = [string]$CheckResults.SMTP.Status
    $readers = @($CheckResults.GraphMail.Status,$CheckResults.IMAPMail.Status)
    $verifiedBy = @(
        if ($smtp -eq 'Passed') {
            if ($CheckResults.GraphMail.Status -eq 'Passed') { 'Graph' }
            if ($CheckResults.IMAPMail.Status -eq 'Passed') { 'IMAP' }
        }
    )
    $delivery = if ($smtp -ne 'Passed') { 'Skipped' }
        elseif ($verifiedBy.Count -eq 2) { 'Passed' }
        elseif ($readers -contains 'Mismatch') { 'Mismatch' }
        elseif ($readers -contains 'Failed') { 'Failed' }
        elseif ($readers -contains 'Timeout') { 'Timeout' }
        else { 'Skipped' }
    $passed = [int]($smtp -eq 'Passed') + [int]($delivery -eq 'Passed')
    $status = if ($passed -eq 2) { 'Operational' } elseif ($passed -eq 1) { 'Degraded' } else { 'Failed' }
    $code = if ($smtp -ne 'Passed') { 2 }
        elseif ($delivery -eq 'Passed') { 0 }
        elseif ($delivery -eq 'Mismatch') { 4 }
        elseif ($delivery -eq 'Failed') { 3 }
        else { 1 }
    $detail = [ordered]@{ Status=$status; Passed=$passed; Total=2; SMTP=$smtp; Delivery=$delivery; VerifiedBy=$verifiedBy }
    return [ordered]@{ Status=$status; ExitCode=$code; Passed=$passed; Total=2; EndToEnd=$detail }
}
function Get-CheckSummary($CheckResults, [string[]]$Names) {
    $states = @(foreach ($name in $Names) { [string]$CheckResults.$name.Status })
    $passed = @($states | Where-Object { $_ -eq 'Passed' }).Count
    $failed = @($states | Where-Object { $_ -in @('Failed','Timeout','Mismatch') }).Count
    $skipped = $Names.Count - $passed - $failed
    $status = if ($passed -eq $Names.Count) { 'Operational' }
        elseif ($failed -gt 0 -and $passed -eq 0) { 'Failed' }
        elseif ($skipped -eq $Names.Count) { 'Skipped' }
        else { 'Degraded' }
    return [ordered]@{ Status=$status; Passed=$passed; Failed=$failed; Skipped=$skipped; Total=$Names.Count }
}
function Get-ExchangeServiceResult($CheckResults) {
    $summary = Get-CheckSummary $CheckResults (Get-ExchangeServiceCheckNames)
    if ($summary.Status -eq 'Skipped') { $summary.Status = 'Unknown' }
    return $summary
}
function ConvertTo-StatNumber($Value) {
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [bool]) { return $null }
    try { $number=[double]$Value; if ([double]::IsFinite($number) -and $number -ge 0 -and $number -le 86400) { return [math]::Round($number,3) } } catch {}
    return $null
}
function ConvertTo-PublicCount($Value) {
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [bool]) { return $null }
    try {
        $number=[double]$Value
        if ([double]::IsFinite($number) -and $number -ge 0 -and $number -le 1000000000 -and $number -eq [math]::Truncate($number)) {
            return [long]$number
        }
    } catch {}
    return $null
}
function ConvertTo-PublicRollingWindow($Value,[int]$Minutes) {
    if ($Value.WindowKind -cne 'Rolling' -or $Value.Complete -isnot [bool] -or -not $Value.Complete -or
        (ConvertTo-PublicCount $Value.LookbackMinutes) -ne $Minutes) { return $null }
    try {
        $safe=[ordered]@{Complete=$true; WindowKind='Rolling'; LookbackMinutes=$Minutes}
        foreach ($name in @('WindowStartUtc','WindowEndUtc','CollectedUtc')) {
            $safe[$name]=ConvertTo-UtcTimestamp $Value.$name
            if (-not $safe[$name]) { return $null }
        }
        $start=[datetimeoffset]::Parse($safe.WindowStartUtc)
        $end=[datetimeoffset]::Parse($safe.WindowEndUtc)
        if ($end.UtcTicks % [TimeSpan]::TicksPerSecond -ne 0 -or $start -ne $end.AddMinutes(-$Minutes) -or
            [datetimeoffset]::Parse($safe.CollectedUtc) -lt $end) { return $null }
        return $safe
    } catch { return $null }
}
function ConvertTo-PublicRollingTransport($Value) {
    if ($Value.Scope -cne 'Tenant') { return $null }
    $window=ConvertTo-PublicRollingWindow $Value 15
    if (-not $window) { return $null }
    $safe=[ordered]@{Scope='Tenant'}
    foreach ($key in $window.Keys) { $safe[$key]=$window[$key] }
    foreach ($name in @('Total','Pending','PendingMessages','Failed','Delivered')) {
        $safe[$name]=ConvertTo-PublicCount $Value.$name
        if ($null -eq $safe[$name]) { return $null }
    }
    if ($safe.PendingMessages -gt $safe.Pending -or ($safe.PendingMessages -eq 0) -ne ($safe.Pending -eq 0) -or
        $safe.Pending + $safe.Failed + $safe.Delivered -gt $safe.Total) { return $null }
    foreach ($name in @('DetailCandidates','DetailsSampled','Deferred','ConnectorErrors','LateDelivered','TransportSamples')) {
        if ($null -eq $Value.$name) { continue }
        $safe[$name]=ConvertTo-PublicCount $Value.$name
        if ($null -eq $safe[$name]) { return $null }
    }
    if ($null -ne $Value.TransportSecondsSum) {
        if ($Value.TransportSecondsSum -is [string] -or $Value.TransportSecondsSum -is [bool]) { return $null }
        try {
            $seconds=[double]$Value.TransportSecondsSum
            if (-not [double]::IsFinite($seconds) -or $seconds -lt 0 -or $seconds -gt 1000000000) { return $null }
            $safe.TransportSecondsSum=$seconds
        } catch { return $null }
    }
    return $safe
}
function ConvertTo-PublicTenantQueue($Value,[string]$QueryStatus) {
    if ($QueryStatus -ne 'Passed' -or $Value.Complete -isnot [bool] -or -not $Value.Complete) { return $null }
    if ($Value.WindowKind -ceq 'Rolling') {
        $safe=ConvertTo-PublicRollingWindow $Value 60
        if (-not $safe) { return $null }
        foreach ($name in @('PendingMessages','PendingRecipients','Stuck','StuckAfterMinutes')) {
            $safe[$name]=ConvertTo-PublicCount $Value.$name
            if ($null -eq $safe[$name]) { return $null }
        }
        if ($safe.PendingMessages -gt $safe.PendingRecipients -or ($safe.PendingMessages -eq 0) -ne ($safe.PendingRecipients -eq 0) -or
            $safe.Stuck -gt $safe.PendingRecipients -or $safe.StuckAfterMinutes -lt 1) { return $null }
        $maxAge=([datetimeoffset]::Parse($safe.CollectedUtc)-[datetimeoffset]::Parse($safe.WindowStartUtc)).TotalSeconds
        foreach ($name in @('OldestPendingSeconds','AveragePendingSeconds')) {
            $safe[$name]=$null
            if ($safe.PendingRecipients -eq 0) {
                if ($null -ne $Value.$name) { return $null }
            } else {
                $age=$Value.$name
                if ($null -eq $age -or $age -is [string] -or $age -is [bool]) { return $null }
                try {
                    $seconds=[double]$age
                    # The collector rounds ages to milliseconds after measuring every recipient at one instant.
                    if (-not [double]::IsFinite($seconds) -or $seconds -lt 0 -or $seconds -gt $maxAge+0.001) { return $null }
                    $safe[$name]=[math]::Round($seconds,3)
                } catch { return $null }
            }
        }
        if ($safe.AveragePendingSeconds -gt $safe.OldestPendingSeconds) { return $null }
        return $safe
    }
    # Saved reports from older versions used a full trace-retention scan.
    if ($Value.WindowKind -or $null -ne $Value.LookbackMinutes) { return $null }
    try {
        $safe=[ordered]@{Complete=$true}
        foreach ($name in @('WindowStartUtc','WindowEndUtc','CollectedUtc')) {
            $safe[$name]=ConvertTo-UtcTimestamp $Value.$name
            if (-not $safe[$name]) { return $null }
        }
        $end=[datetimeoffset]::Parse($safe.WindowEndUtc)
        $start=[datetimeoffset]::Parse($safe.WindowStartUtc)
        if ($start.UtcDateTime -ne $end.UtcDateTime.Date.AddDays(-89) -or [datetimeoffset]::Parse($safe.CollectedUtc) -lt $end) { return $null }
        foreach ($name in @('PendingMessages','PendingRecipients')) {
            $v=$Value.$name
            if ($null -eq $v -or $v -is [string] -or $v -is [bool]) { return $null }
            $n=[double]$v
            if (-not [double]::IsFinite($n) -or $n -lt 0 -or $n -gt 1000000000 -or $n -ne [math]::Truncate($n)) { return $null }
            $safe[$name]=[long]$n
        }
        if ($safe.PendingMessages -gt $safe.PendingRecipients) { return $null }
        return $safe
    } catch { return $null }
}
function ConvertTo-PublicTraceSummary($Value,[string]$QueryStatus) {
    if (-not $Value) { return $null }
    if ($Value.WindowKind -ceq 'Rolling') {
        if ($PSBoundParameters.ContainsKey('QueryStatus') -and $QueryStatus -ne 'Passed') { return $null }
        return ConvertTo-PublicRollingTransport $Value
    }
    $safe=[ordered]@{}
    $fields = @('Known','Observed','Pending','Stuck','OldestPendingSeconds','Failed','Delivered','Quarantined','FilteredAsSpam','AwaitingTrace','MissingTrace','UnresolvedMissing','Other','Deferred','ConnectorErrors','DetailsSampled','DetailCandidates','LateDelivered','DeliveryDetails','TransportSamples','TransportSecondsSum','Ambiguous','LookbackHours')
    if ($Value.Scope -eq 'Tenant') {
        $safe.Scope = 'Tenant'
        $safe.Complete = $false
        try {
            foreach ($key in @('WindowStartUtc','WindowEndUtc','CollectedUtc')) {
                $timestamp = ConvertTo-UtcTimestamp $Value.$key
                if ($timestamp) { $safe[$key] = $timestamp }
            }
            $start = [datetimeoffset]::Parse($safe.WindowStartUtc)
            $end = [datetimeoffset]::Parse($safe.WindowEndUtc)
            $collected = [datetimeoffset]::Parse($safe.CollectedUtc)
            if ($collected -lt $end) { return $safe }
            if ($Value.WindowKind -ceq 'SinceLastRun') {
                if ($start -ge $end -or ($end-$start).TotalDays -gt 10 -or
                    $Value.BaselineKind -cnotin @('PreviousSuccess','FirstRun','CoverageReset')) { return $safe }
                $safe.WindowKind = 'SinceLastRun'
                $safe.BaselineKind = [string]$Value.BaselineKind
                if ($Value.PreviousPendingAssessed -isnot [bool]) { return $safe }
                $safe.PreviousPendingAssessed = $Value.PreviousPendingAssessed
                if (($safe.BaselineKind -eq 'FirstRun' -and $safe.PreviousPendingAssessed) -or
                    ($safe.BaselineKind -eq 'PreviousSuccess' -and -not $safe.PreviousPendingAssessed)) { return $safe }
                if ($Value.BaselineKind -eq 'CoverageReset') {
                    $gapStart = ConvertTo-UtcTimestamp $Value.GapStartUtc
                    if (-not $gapStart -or [datetimeoffset]::Parse($gapStart) -ge $start) { return $safe }
                    $safe.GapStartUtc = $gapStart
                }
            } elseif ($Value.WindowKind -or $start -ne $end.AddHours(-1) -or $start.TimeOfDay.Ticks % [TimeSpan]::TicksPerHour -ne 0) { return $safe }
        } catch { return $safe }
        $total = $Value.Total
        if ($Value.Complete -isnot [bool] -or -not $Value.Complete -or $null -eq $total -or $total -is [string] -or $total -is [bool]) { return $safe }
        try {
            $count = [double]$total
            if (-not [double]::IsFinite($count) -or $count -lt 0 -or $count -gt 1000000000 -or $count -ne [math]::Truncate($count)) { return $safe }
            if ($safe.WindowKind -eq 'SinceLastRun') {
                $required = @('Pending','PendingMessages','Stuck')
                if ($safe.PreviousPendingAssessed) { $required += 'PreviouslyPendingMessages','PreviouslyPendingRecipients' }
                foreach ($name in $required) {
                    $field = $Value.$name
                    if ($null -eq $field -or $field -is [bool] -or $field -is [string]) { return $safe }
                    $n = [double]$field
                    if (-not [double]::IsFinite($n) -or $n -lt 0 -or $n -gt 1000000000 -or $n -ne [math]::Truncate($n)) { return $safe }
                }
                if ($Value.PendingMessages -gt $Value.Pending -or $Value.Pending -gt $count -or
                    ($safe.PreviousPendingAssessed -and $Value.PreviouslyPendingMessages -gt $Value.PreviouslyPendingRecipients)) { return $safe }
            }
        } catch { return $safe }
        $safe.Complete = $true
        $fields = @('Total','Pending','Stuck','Failed','Delivered','Quarantined','FilteredAsSpam','OldestPendingSeconds','Deferred','ConnectorErrors','DetailsSampled','DetailCandidates','LateDelivered','TransportSamples','TransportSecondsSum','StuckAfterMinutes')
        if ($safe.WindowKind -eq 'SinceLastRun') {
            $fields += 'PendingMessages'
            if ($safe.PreviousPendingAssessed) { $fields += 'PreviouslyPendingMessages','PreviouslyPendingRecipients','ObservedPendingMessages','ObservedPendingRecipients' }
        }
    } elseif ($Value.Scope) { return $null }
    foreach ($key in $fields) {
        $v=$Value.$key
        if ($null -ne $v -and $v -isnot [string] -and $v -isnot [bool]) {
            try { $n=[double]$v; if ([double]::IsFinite($n) -and $n -ge 0 -and $n -le 1000000000) { $safe[$key]=$n } } catch {}
        }
    }
    return $safe
}
function Get-ReportHealth($Report) {
    $health = [ordered]@{ Status=$null; EndToEndStatus=$null; ServiceStatus=$null }
    if ($Report.RunState -in @('Aborted','TimedOut') -or $Report.Error -or $Report.ExitCode -in @(5,6)) {
        $health.Status = 'Failed'
        return $health
    }
    if (($Report.RunState -and $Report.RunState -ne 'Completed') -or -not $Report.Checks) { return $health }

    $nonpass = @('Failed','Skipped','Mismatch','Timeout')
    $recorded = @('Passed') + $nonpass
    $checks = $Report.Checks
    $smtp = $checks.SMTP.Status
    $graph = $checks.GraphMail.Status
    $imap = $checks.IMAPMail.Status
    # Both readers must verify the message. A recorded nonpass on either one
    # already establishes degraded delivery after SMTP accepted it.
    if ($smtp -in $recorded -and ($smtp -ne 'Passed' -or ($graph -eq 'Passed' -and $imap -eq 'Passed') -or
        $graph -in $nonpass -or $imap -in $nonpass)) {
        $health.EndToEndStatus = (Get-OverallServiceResult $checks).Status
        $health.Status = $health.EndToEndStatus
    }
    $missing = @(Get-ExchangeServiceCheckNames | Where-Object { $checks.$_.Status -notin $recorded })
    if ($missing.Count -eq 0) {
        $service = Get-ExchangeServiceResult $checks
        if ($service.Status -ne 'Unknown') { $health.ServiceStatus = $service.Status }
    }
    return $health
}
function ConvertTo-PublicStatRun($Report) {
    # No identity, subject, item ID, detail, error or raw diagnostic is copied.
    $startedUtc=ConvertTo-UtcTimestamp $Report.StartedUtc
    $finishedUtc=ConvertTo-UtcTimestamp $Report.FinishedUtc
    $outChecks=[ordered]@{}
    foreach ($name in (Get-StatisticsCheckNames)) {
        $check = if ($Report.Checks -is [System.Collections.IDictionary]) { $Report.Checks[$name] } else { $Report.Checks.$name }
        if ($null -eq $check) { continue }
        if ($name -in @('TraceQuery','TransportPending','TransportDelivery','TransportCoverage','TransportDetails','TenantQueueQuery','QuarantineQuery','QuarantineDisposition') -and -not $Report.TraceEnabled) { continue }
        $status=[string]$check.Status
        if ($status -notin @('Passed','Failed','Timeout','Mismatch','Skipped','Pending')) { continue }
        if ($status -eq 'Pending') { $status='Skipped' }
        $outChecks[$name]=[ordered]@{ Status=$status; DurationSeconds=(ConvertTo-StatNumber $check.DurationSeconds) }
        if ($status -in @('Failed','Timeout','Mismatch') -and $check.CheckedUtc) {
            # Omit unusable timestamps so older records can use the run finish time.
            $stamp=$check.CheckedUtc
            $instant=[datetimeoffset]::MinValue
            if ($stamp -is [datetimeoffset] -or $stamp -is [datetime]) {
                $instant=[datetimeoffset]$stamp
            } elseif ($stamp -isnot [string] -or $stamp -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$' -or
                -not [datetimeoffset]::TryParse($stamp,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$instant)) {
                continue
            }
            if ($instant -ge [datetimeoffset]$startedUtc -and $instant -le [datetimeoffset]$finishedUtc) {
                $outChecks[$name].CheckedUtc=$instant.ToUniversalTime().ToString('o')
            }
        }
    }
    $state=if ($Report.RunState -in @('Completed','TimedOut','Aborted')) { [string]$Report.RunState } else { 'Completed' }
    $health = Get-ReportHealth $Report
    return [ordered]@{
        StartedUtc=$startedUtc; FinishedUtc=$finishedUtc
        Status=$health.Status; EndToEndStatus=$health.EndToEndStatus; ServiceStatus=$health.ServiceStatus
        RunState=$state; Checks=$outChecks
        DeliverySeconds=(ConvertTo-StatNumber $Report.DeliverySeconds)
        GraphVisibleSeconds=(ConvertTo-StatNumber $Report.GraphVisibleSeconds)
        ImapVisibleSeconds=(ConvertTo-StatNumber $Report.ImapVisibleSeconds)
        Transport=(ConvertTo-PublicTraceSummary $Report.Transport $Report.Checks.TraceQuery.Status); Quarantine=(ConvertTo-PublicTraceSummary $Report.Quarantine)
        TenantQueue=(ConvertTo-PublicTenantQueue $Report.TenantQueue $Report.Checks.TenantQueueQuery.Status)
    }
}
function Get-StatisticsHistory {
    param([string]$Directory,$CurrentReport,[hashtable]$Settings,[datetimeoffset]$Now=[datetimeoffset]::UtcNow)
    $settings=Get-DashboardSettings $Settings
    $history=[ordered]@{ SchemaVersion=1; GeneratedUtc=$Now.ToUniversalTime().ToString('o'); Enabled=$settings.StatisticsEnabled; RetentionDays=$settings.RetentionDays; UnreadableReports=0; Runs=@() }
    if (-not $settings.StatisticsEnabled) { return $history }
    $zone=(Resolve-MonitorTimeZone $settings.TimeZone).Zone
    $localToday=[TimeZoneInfo]::ConvertTime($Now,$zone).Date
    $firstLocal=[datetime]::SpecifyKind($localToday.AddDays(1-$settings.RetentionDays),[DateTimeKind]::Unspecified)
    # Some zones advance or repeat the clock at midnight. Keep the first valid instant of that day.
    while ($zone.IsInvalidTime($firstLocal)) { $firstLocal=$firstLocal.AddMinutes(1) }
    $offset = if ($zone.IsAmbiguousTime($firstLocal)) { ($zone.GetAmbiguousTimeOffsets($firstLocal) | Sort-Object -Descending)[0] }
              else { $zone.GetUtcOffset($firstLocal) }
    $cutoff=[datetimeoffset]::new($firstLocal,$offset).ToUniversalTime()
    $runs=[Collections.Generic.List[object]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    # Current result is authoritative; old report files are immutable except for a
    # watchdog replacing the same GUID after an interrupted publication.
    $sources=[Collections.Generic.List[object]]::new()
    if ($CurrentReport) { $sources.Add([pscustomobject]@{ Report=$CurrentReport; File=$null }) }
    if ($Directory -and [IO.Directory]::Exists($Directory)) {
        foreach ($file in (Get-ChildItem -LiteralPath $Directory -File -Filter '*.json')) {
            $id=[guid]::Empty
            if (-not [guid]::TryParseExact($file.BaseName,'D',[ref]$id)) { continue }
            if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            # Skip obviously old files without reading them; allow copied/restored recent files.
            if ($file.LastWriteTimeUtc -lt $cutoff.UtcDateTime.AddDays(-1)) { continue }
            $sources.Add([pscustomobject]@{ Report=$null; File=$file })
        }
    }
    foreach ($source in $sources) {
        try {
            $report=$source.Report
            if ($source.File) {
                if ($source.File.Length -gt 4MB) { $history.UnreadableReports++; continue }
                $report=Get-Content -LiteralPath $source.File.FullName -Raw | ConvertFrom-Json -AsHashtable
                if ([string]$report.TestId -ne $source.File.BaseName) { $history.UnreadableReports++; continue }
            }
            if (-not $report -or -not $report.TestId -or -not $report.StartedUtc -or -not $report.FinishedUtc -or -not $report.Checks) { $history.UnreadableReports++; continue }
            if ([string]$report.MailboxId -ne [string]$CurrentReport.MailboxId -or [string]$report.ImapMailbox -ne [string]$CurrentReport.ImapMailbox) { continue }
            # Older reports do not store app/tenant IDs; use mailbox identity for
            # those compatible v3.8+ reports. Current reports additionally check IDs.
            if ($report.TenantId -and $CurrentReport.TenantId -and $report.TenantId -ne $CurrentReport.TenantId) { continue }
            if ($report.ClientId -and $CurrentReport.ClientId -and $report.ClientId -ne $CurrentReport.ClientId) { continue }
            if ($source.File -and ([version]$report.Version -lt [version]'3.8' -or [version]$report.Version -gt [version]'4.6.1')) { continue }
            $start=[datetimeoffset]::Parse((ConvertTo-UtcTimestamp $report.StartedUtc))
            $finish=[datetimeoffset]::Parse((ConvertTo-UtcTimestamp $report.FinishedUtc))
            if ($start -lt $cutoff -or $start -gt $Now.AddMinutes(1)) { continue }
            if ($finish -lt $start -or $finish -gt $Now.AddMinutes(1)) { $history.UnreadableReports++; continue }
            if (-not $seen.Add([string]$report.TestId)) { continue }
            $runs.Add((ConvertTo-PublicStatRun $report))
        } catch { $history.UnreadableReports++ }
    }
    $history.Runs=@($runs | Sort-Object -Property { $_.StartedUtc })
    return $history
}
