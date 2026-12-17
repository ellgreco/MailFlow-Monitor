. (Join-Path $PSScriptRoot 'Branding.ps1')
. (Join-Path $PSScriptRoot 'Statistics.ps1')
# Shared status publication; called by the worker and the watchdog.
function Set-UnixOutputMode {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('0600','0644','0700','0755')][string]$Mode
    )
    if (-not ($IsLinux -or $IsMacOS)) { return }
    # Use the system chmod rather than .NET UnixFileMode APIs unavailable in PS 7.2.
    $chmod = Get-Command -Name chmod -CommandType Application -ErrorAction Stop | Select-Object -First 1
    & $chmod.Source -- $Mode $Path
    if ($LASTEXITCODE -ne 0) { throw 'Unable to set required Unix output permissions.' }
}
function Write-Atomic {
    param([string]$Path,[string]$Content,[switch]$Public)
    $temp = "$Path.$testId.tmp"
    try {
        [IO.File]::WriteAllText($temp,$Content,[Text.UTF8Encoding]::new($false))
        # Set the mode on the replacement inode, not the previous destination.
        # Only sanitized status files opt into public read access.
        $mode = if ($Public) { '0644' } else { '0600' }
        Set-UnixOutputMode -Path $temp -Mode $mode
        [IO.File]::Move($temp,$Path,$true)
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
function Initialize-OutputDirectories {
    param([string]$PrivateDirectory,[string]$PublicDirectory)
    if (-not [IO.Directory]::Exists($PrivateDirectory)) {
        $null = New-Item -ItemType Directory -Path $PrivateDirectory -Force
        Set-UnixOutputMode -Path $PrivateDirectory -Mode '0700'
    }
    if (-not [IO.Directory]::Exists($PublicDirectory)) {
        $null = New-Item -ItemType Directory -Path $PublicDirectory -Force
        # Open only the newly created publication directory. Existing directory
        # permissions (including administrator-defined ACL/group policy) are kept.
        Set-UnixOutputMode -Path $PublicDirectory -Mode '0755'
    }
}
function New-ServiceGroup([string]$Name,[string]$Label,[string[]]$CheckNames,[object[]]$Children=@()) {
    $summary = Get-CheckSummary $checks $CheckNames
    if ($Name -in @('Transport','Quarantine')) {
        $query = if ($Name -eq 'Transport') { 'TraceQuery' } else { 'QuarantineQuery' }
        $snapshot = $result.$Name
        $isTenant = $snapshot.Scope -eq 'Tenant'
        $rolling = $Name -eq 'Transport' -and ($snapshot.WindowKind -eq 'Rolling' -or $result.TenantQueue.WindowKind -eq 'Rolling')
        $queue = if ($rolling) { ConvertTo-PublicTenantQueue $result.TenantQueue $checks.TenantQueueQuery.Status }
        if ($rolling -and $queue -and $checks.TransportPending.Status -in @('Failed','Timeout','Mismatch')) {
            # The queue worker can assess pending age even when the independent transport query is unavailable.
            $summary.Status = 'Degraded'
        } elseif ($checks[$query].Status -ne 'Passed' -or (($isTenant -or $rolling) -and -not (ConvertTo-PublicTraceSummary $snapshot).Complete) -or
            ($rolling -and -not $queue)) {
            $summary.Status = 'Unknown'
        } elseif ($summary.Failed -gt 0) {
            $summary.Status = 'Degraded'
        } elseif ($isTenant) {
            $unassessed = @($CheckNames | Where-Object {
                $checks[$_].Status -ne 'Passed' -and -not (
                    $checks[$_].Status -eq 'Skipped' -and ($_ -eq 'TransportDetails' -or (-not $rolling -and $snapshot.Total -eq 0)))
            })
            $summary.Status = if ($unassessed.Count) { 'Unknown' } else { 'Operational' }
        } elseif ($null -ne $snapshot.Observed -and $snapshot.Observed -eq 0) {
            $summary.Status = 'Operational'
        }
    }
    $last=@($CheckNames | ForEach-Object { if ($checks[$_].CheckedUtc) { ConvertTo-UtcTimestamp $checks[$_].CheckedUtc } } | Sort-Object -Descending | Select-Object -First 1)
    return [ordered]@{ LastCheckedUtc=$(if ($last.Count) {$last[0]}else{$null}); Id=$Name; Label=$Label; Status=$summary.Status; Passed=$summary.Passed; Failed=$summary.Failed; Skipped=$summary.Skipped; Total=$summary.Total; CheckNames=$CheckNames; Children=$Children }
}
function Get-ServiceGroups {
    $graph = New-ServiceGroup 'GraphMail' 'Graph Mail' @('GraphAuthentication','GraphMailAccess','GraphMail','MailCleanup')
    $imap = New-ServiceGroup 'Imap' 'IMAP' @('IMAPAuthentication','IMAPMail')
    $calendar = New-ServiceGroup 'Calendar' 'Calendar' @('CalendarCreate','Calendar','CalendarDelete')
    $contacts = New-ServiceGroup 'Contacts' 'Contacts' @('ContactCreate','Contacts','ContactDelete')
    $children = @($graph,$imap,$calendar,$contacts)
    $exoChecks = @($children | ForEach-Object { $_.CheckNames })
    $groups = @(
        (New-ServiceGroup 'LocalSMTP' 'Local SMTP server' @('SMTP'))
        (New-ServiceGroup 'ExchangeOnline' 'Exchange Online mailbox services' $exoChecks $children)
    )
    if ($checks.Contains('TraceQuery')) {
        $transportNames=@('TraceQuery','TransportPending','TransportDelivery','TransportCoverage','TransportDetails')
        if ($checks.Contains('TenantQueueQuery')) { $transportNames += 'TenantQueueQuery' }
        $groups += (New-ServiceGroup 'Transport' 'Exchange Online transport' $transportNames)
        $groups += (New-ServiceGroup 'Quarantine' 'Exchange Online quarantine' @('QuarantineQuery','QuarantineDisposition'))
    }
    return $groups
}
function Get-PublicTraceSkipReason([string]$Name) {
    if ($checks[$Name].Status -ne 'Skipped') { return }
    if ($Name -eq 'TransportPending' -and ($result.Transport.WindowKind -eq 'Rolling' -or $result.TenantQueue.WindowKind -eq 'Rolling' -or
        (-not $result.Transport -and $checks.Contains('TenantQueueQuery')))) {
        if ($checks.TenantQueueQuery.Status -ne 'Passed' -or -not $result.TenantQueue) { return 'Pending queue data unavailable.' }
        if (-not (ConvertTo-PublicTenantQueue $result.TenantQueue $checks.TenantQueueQuery.Status)) { return 'Pending queue collection incomplete.' }
        return 'Pending-age assessment unavailable.'
    }
    if ($Name -in @('TransportPending','TransportDelivery','TransportCoverage','TransportDetails')) {
        $snapshot = $result.Transport
        $query = 'TraceQuery'
    } elseif ($Name -eq 'QuarantineDisposition') {
        $snapshot = $result.Quarantine
        $query = 'QuarantineQuery'
    } else { return }
    if ($checks[$query].Status -ne 'Passed' -or -not $snapshot) { return 'Trace data unavailable.' }
    if ($snapshot.Scope -eq 'Tenant') {
        if (-not (ConvertTo-PublicTraceSummary $snapshot).Complete) { return 'Trace collection incomplete.' }
        if ($Name -eq 'TransportDetails') {
            switch -Exact ($checks[$Name].Detail) {
                'Detail sampling disabled.' { return 'Detail sampling disabled.' }
                'No eligible recipient deliveries for detail sampling.' { return 'No eligible recipient deliveries for detail sampling.' }
                'Detail queries succeeded; no detail events available.' { return 'The detail query returned no events.' }
            }
        }
        if ($snapshot.Total -eq 0) {
            if ($snapshot.WindowKind -eq 'Rolling') { return 'No recipient deliveries visible in the last 15 minutes.' }
            if ($snapshot.WindowKind -eq 'SinceLastRun') { return 'No recipient deliveries visible in this interval.' }
            return 'No recipient deliveries in this hour.'
        }
        if ($Name -eq 'TransportDetails') { return 'No detail sample collected.' }
    } elseif ($snapshot.AwaitingTrace -gt 0 -and $snapshot.Observed -eq 0) { return 'Awaiting a matching probe trace.' }
    return 'No applicable observations.'
}
function Get-GroupHtml($Group,[hashtable]$Labels) {
    $class = $Group.Status.ToLowerInvariant()
    $open = if ($Group.Status -in @('Failed','Degraded','Unknown')) { ' open' } else { '' }
    $content = if ($Group.Children.Count) {
        ($Group.Children | ForEach-Object { Get-GroupHtml $_ $Labels }) -join "`n"
    } else {
        $table = foreach ($key in $Group.CheckNames) {
            $check = $checks[$key]; $css = $check.Status.ToLowerInvariant() -replace '[^a-z]',''
            $duration = if ($null -eq $check.DurationSeconds) {'&mdash;'} else { '{0:0.000} s' -f $check.DurationSeconds }
            $reason = Get-PublicTraceSkipReason $key
            $reasonHtml = if ($reason) { ' <small>' + [Net.WebUtility]::HtmlEncode($reason) + '</small>' } else { '' }
            "<tr data-check='$key'><th scope='row'>$($Labels[$key])</th><td><span class='pill $css'>$($check.Status)</span>$reasonHtml</td><td>$duration</td></tr>"
        }
        "<div class='table-wrap'><table aria-label='$($Group.Label) checks'><thead><tr><th scope='col'>Service check</th><th scope='col'>Status</th><th scope='col'>Duration</th></tr></thead><tbody>$($table -join "`n")</tbody></table></div>"
    }
    $checked = if ($Group.LastCheckedUtc) { '<p class="chart-hint">Last checked: ' + [Net.WebUtility]::HtmlEncode((Format-MonitorTime $Group.LastCheckedUtc $displayZone)) + '</p>' } else { '' }
    $countText = if ($Group.Id -in @('Transport','Quarantine')) {
        "$($Group.Passed) passed · $($Group.Failed) failed · $($Group.Skipped) skipped"
    } else { "$($Group.Passed)/$($Group.Total) passed" }
    return "<details class='service-group' data-group='$($Group.Id)' data-checked='$($Group.LastCheckedUtc)'$open><summary><span class='group-label'>$($Group.Label)</span><span class='group-count'>$countText</span><span class='pill group-status $class'>$($Group.Status)</span></summary><div class='group-content'>$checked$content</div></details>"
}
function ConvertTo-UtcTimestamp($Value) {
    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString('o') }
    return [datetimeoffset]::Parse([string]$Value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal).ToUniversalTime().ToString('o')
}
function ConvertTo-PublicDnsTime($Value) {
    try { return (ConvertTo-UtcTimestamp $Value) } catch { return $null }
}
function ConvertTo-PublicDnsName($Value,[switch]$RecordName) {
    if ($Value -isnot [string] -or $Value.Length -gt 254) { return $null }
    $name=$Value.ToLowerInvariant()
    if ($name.EndsWith('.')) { $name=$name.Substring(0,$name.Length-1) }
    if (-not $name -or $name.Length -gt 253) { return $null }
    $hostName=if ($RecordName -and $name.StartsWith('_dmarc.')) { $name.Substring(7) } else { $name }
    foreach ($label in $hostName.Split('.')) {
        if ($label -cnotmatch '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$') { return $null }
    }
    return $name
}
function Get-PublicDnsDetail([string]$Code) {
    # Worker diagnostics and configuration remain private. Publish fixed reasons only.
    $messages=@{
        Disabled='This DNS check is disabled.'
        DeadlineExceeded='The DNS assessment did not complete before its deadline.'
        DnsTimeout='The DNS lookup timed out; record presence is unavailable.'
        DnsUnavailable='The DNS lookup did not return a usable response.'
        DnsResponseInvalid='The DNS response could not be validated.'
        DnsWorkLimit='The DNS assessment was incomplete.'
        DnsConfigurationInvalid='The DNS assessment is unavailable.'
        WorkerTimeout='The DNS worker timed out; current results are unavailable.'
        WorkerUnavailable='The DNS worker did not return a complete result.'
        MxValid='MX records and target addresses were validated.'
        MxNull='The domain publishes a valid Null MX record and accepts no inbound mail.'
        MxMissing='No explicit MX record was found.'
        MxNullInvalid='The published Null MX record is not valid.'
        MxTargetInvalid='An MX target is not a valid mail exchange name.'
        MxTargetAlias='An MX target is a CNAME alias.'
        MxTargetMissing='An MX target has no usable address record.'
        SpfValid='One SPF record was found and its published syntax was validated.'
        SpfMissing='No SPF record was found.'
        SpfMultiple='More than one SPF record was found.'
        SpfSyntax='The published SPF record has invalid syntax.'
        DmarcValid='An applicable DMARC policy was found and validated.'
        DmarcInherited='An applicable DMARC policy was found at a parent domain.'
        DmarcMissing='No applicable DMARC policy was found after policy discovery.'
        DmarcMultiple='More than one DMARC policy record was found.'
        DmarcSyntax='The published DMARC policy has invalid syntax.'
    }
    if ($messages.ContainsKey($Code)) { return $messages[$Code] }
    return $null
}
function ConvertTo-PublicDnsSnapshot($Snapshot) {
    $public=[ordered]@{Enabled=$false;Status='Disabled';CheckedUtc=$null;FinishedUtc=$null;ExpiresUtc=$null;Domains=@()}
    if ($null -eq $Snapshot -or ($Snapshot.Enabled -is [bool] -and -not $Snapshot.Enabled)) { return $public }
    $public.Enabled=$true; $public.Status='Unknown'
    $public.CheckedUtc=ConvertTo-PublicDnsTime $Snapshot.CheckedUtc
    $public.FinishedUtc=ConvertTo-PublicDnsTime $Snapshot.FinishedUtc
    $public.ExpiresUtc=ConvertTo-PublicDnsTime $Snapshot.ExpiresUtc
    if ($Snapshot.Enabled -isnot [bool] -or $Snapshot.Domains -isnot [array] -or $Snapshot.Domains.Count -gt 250) { return $public }
    $domains=[Collections.Generic.List[object]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $invalid=$false
    foreach ($source in $Snapshot.Domains) {
        $name=ConvertTo-PublicDnsName $source.Domain
        if (-not $name -or -not $seen.Add($name)) { $invalid=$true; continue }
        $domain=[ordered]@{Domain=$name;Status='Unknown';CheckedUtc=(ConvertTo-PublicDnsTime $source.CheckedUtc);Checks=[ordered]@{};Records=@()}
        foreach ($kind in @('MX','SPF','DMARC')) {
            $check=$source.Checks.$kind
            $code=[string]$check.Code
            $status=[string]$check.Status
            $detail=Get-PublicDnsDetail $code
            $wrongKind=($code -match '^Mx' -and $kind -ne 'MX') -or ($code -match '^Spf' -and $kind -ne 'SPF') -or ($code -match '^Dmarc' -and $kind -ne 'DMARC')
            if (-not $detail -or $wrongKind -or $status -cnotin @('Passed','Failed','Timeout','Unknown','Skipped')) {
                $code='DnsUnavailable'; $status='Unknown'; $detail=Get-PublicDnsDetail $code
            }
            $domain.Checks[$kind]=[ordered]@{Status=$status;Code=$code;Detail=$detail;DurationSeconds=(ConvertTo-StatNumber $check.DurationSeconds);CheckedUtc=(ConvertTo-PublicDnsTime $check.CheckedUtc)}
        }
        $records=[Collections.Generic.List[object]]::new()
        $recordsValid=$source.Records -is [array] -and $source.Records.Count -le 64
        if ($recordsValid) {
            foreach ($record in $source.Records) {
                $type=[string]$record.Type
                $owner=ConvertTo-PublicDnsName $record.Name -RecordName
                $value=$record.Value
                $valid=$type -cin @('MX','SPF','DMARC') -and $owner -and $value -is [string] -and $value.Length -le 4096 -and $value.Replace([char]9,[char]32) -notmatch '\p{C}'
                if ($valid -and $type -eq 'DMARC') {
                    $policyOwner=if ($owner.StartsWith('_dmarc.')) { $owner.Substring(7) } else { '' }
                    $valid=$policyOwner -and ($name -eq $policyOwner -or $name.EndsWith('.'+$policyOwner)) -and $value -cmatch '^(?i:v)[ \t]*=[ \t]*DMARC1(?:[ \t]*;|[ \t]*$)'
                } elseif ($valid) {
                    $valid=$owner -ceq $name
                    if ($type -eq 'SPF') { $valid=$valid -and $value -match '^v=spf1(?:[ \t]|$)' }
                    else {
                        $mx=[regex]::Match($value,'^([0-9]{1,5}) +([^ ]+)$')
                        $valid=$valid -and $mx.Success -and [int]$mx.Groups[1].Value -le 65535 -and
                            ($mx.Groups[2].Value -eq '.' -or (ConvertTo-PublicDnsName $mx.Groups[2].Value))
                    }
                }
                if ($valid) { $records.Add([ordered]@{Type=$type;Name=$owner;Value=$value}) }
                else { $recordsValid=$false }
            }
        }
        $domain.Records=@($records.ToArray())
        $states=@($domain.Checks.Values | ForEach-Object { $_.Status })
        if ($source.Status -cin @('Operational','Degraded','Unknown') -and $domain.CheckedUtc -and $recordsValid) { $domain.Status=[string]$source.Status }
        if ($domain.Status -eq 'Operational' -and @($states | Where-Object { $_ -ne 'Passed' }).Count) {
            $domain.Status=if ($states -contains 'Failed') { 'Degraded' } else { 'Unknown' }
        }
        $domains.Add($domain)
    }
    $public.Domains=@($domains.ToArray())
    if (-not $invalid -and $domains.Count -and $Snapshot.Status -cin @('Operational','Degraded','Unknown')) { $public.Status=[string]$Snapshot.Status }
    if ($public.Status -eq 'Operational') {
        if (@($domains | Where-Object Status -eq 'Degraded').Count) { $public.Status='Degraded' }
        elseif (@($domains | Where-Object Status -ne 'Operational').Count) { $public.Status='Unknown' }
    }
    return $public
}
function Get-DnsDisplayState($Snapshot,[datetimeoffset]$Now=[datetimeoffset]::UtcNow) {
    if (-not $Snapshot.Enabled) { return @{Status='Disabled';Label='Disabled';Class='skipped';Message='DNS monitoring is disabled.';State='disabled'} }
    $unavailable=@{Status='Unknown';Label='Unknown';Class='unknown';Message='Current DNS observations are unavailable.';State='unavailable'}
    if (-not $Snapshot.CheckedUtc -or -not $Snapshot.FinishedUtc -or -not $Snapshot.ExpiresUtc -or -not $Snapshot.Domains.Count) { return $unavailable }
    $checked=[datetimeoffset]$Snapshot.CheckedUtc; $finished=[datetimeoffset]$Snapshot.FinishedUtc; $expires=[datetimeoffset]$Snapshot.ExpiresUtc
    if ($finished -lt $checked -or $expires -lt $finished -or $checked -gt $Now.AddMinutes(1) -or $finished -gt $Now.AddMinutes(1)) { return $unavailable }
    if ($Now -ge $expires) { return @{Status='Unknown';Label='Unknown / stale';Class='stale';Message='DNS observations are stale. Showing last observed results.';State='stale'} }
    return @{Status=$Snapshot.Status;Label=$Snapshot.Status;Class=$Snapshot.Status.ToLowerInvariant();Message='DNS results are current.';State='current'}
}
function Get-DnsStatusHtml($Snapshot,$DisplayZone,[datetimeoffset]$Now=[datetimeoffset]::UtcNow) {
    $state=Get-DnsDisplayState $Snapshot $Now
    $parts=[Collections.Generic.List[string]]::new()
    $counts=if ($Snapshot.Enabled) {
        '{0} domains · {1} operational · {2} degraded · {3} unknown' -f $Snapshot.Domains.Count,
            @($Snapshot.Domains | Where-Object Status -eq 'Operational').Count,
            @($Snapshot.Domains | Where-Object Status -eq 'Degraded').Count,
            @($Snapshot.Domains | Where-Object Status -eq 'Unknown').Count
    } else { '' }
    $parts.Add("<div class='dns-summary'><span class='pill $($state.Class)' id='dns-status'>$($state.Label)</span><p class='chart-hint'>$counts</p></div>")
    if ($Snapshot.Enabled -and $Snapshot.FinishedUtc) {
        $stamp=[Net.WebUtility]::HtmlEncode((Format-MonitorTime $Snapshot.FinishedUtc $DisplayZone))
        $parts.Add("<p class='chart-hint'>Last DNS check: <time datetime='$($Snapshot.FinishedUtc)'>$stamp</time></p>")
    }
    $parts.Add("<p class='chart-hint' id='dns-freshness' role='status'>$($state.Message)</p>")
    $labels=@{MX='MX records';SPF='SPF record validation';DMARC='DMARC policy'}
    $help=@{MX='dns-mx';SPF='dns-spf';DMARC='dns-dmarc'}
    foreach ($domain in $Snapshot.Domains) {
        $name=[Net.WebUtility]::HtmlEncode($domain.Domain)
        $badge=if ($state.State -eq 'current') { $domain.Status } else { $state.Label }
        $badgeClass=if ($state.State -eq 'current') { $domain.Status.ToLowerInvariant() } else { $state.Class }
        $open=if ($domain.Status -ne 'Operational' -or $state.State -ne 'current') { ' open' } else { '' }
        $passed=@($domain.Checks.Values | Where-Object Status -eq 'Passed').Count
        $parts.Add("<details class='service-group' data-dns-group='$name' data-dns-status='$($domain.Status)'$open><summary><span class='group-label'>$name</span><span class='group-count'>$passed/3 passed</span><span class='pill group-status $badgeClass' data-dns-badge>$badge</span></summary><div class='group-content'>")
        $stamp=[Net.WebUtility]::HtmlEncode((Format-MonitorTime $domain.CheckedUtc $DisplayZone))
        $parts.Add("<p class='chart-hint'>Last checked: $stamp</p><div class='table-wrap'><table aria-label='$name DNS checks'><thead><tr><th scope='col'>DNS check</th><th scope='col'>Status</th><th scope='col'>Duration</th></tr></thead><tbody>")
        foreach ($kind in @('MX','SPF','DMARC')) {
            $check=$domain.Checks[$kind]; $css=$check.Status.ToLowerInvariant()
            $detail=[Net.WebUtility]::HtmlEncode($check.Detail)
            $duration=if ($null -eq $check.DurationSeconds) { '&mdash;' } else { ([double]$check.DurationSeconds).ToString('0.000',[Globalization.CultureInfo]::InvariantCulture)+' s' }
            $parts.Add("<tr data-help='$($help[$kind])' tabindex='0'><th scope='row'>$($labels[$kind])</th><td><span class='pill $css'>$($check.Status)</span><small class='dns-reason'>$detail</small></td><td data-help='duration'>$duration</td></tr>")
        }
        $parts.Add('</tbody></table></div>')
        if ($domain.Records.Count) {
            $parts.Add("<details class='history-details'><summary>Observed records</summary><div class='table-wrap'><table class='dns-evidence' aria-label='$name observed DNS records'><thead><tr><th scope='col'>Type</th><th scope='col'>Name</th><th scope='col'>Value</th></tr></thead><tbody>")
            foreach ($record in $domain.Records) {
                $type=if ($record.Type -eq 'MX') { 'MX' } else { 'TXT ('+$record.Type+')' }
                $owner=[Net.WebUtility]::HtmlEncode($record.Name); $value=[Net.WebUtility]::HtmlEncode($record.Value)
                $parts.Add("<tr><th scope='row'>$type</th><td>$owner</td><td><code>$value</code></td></tr>")
            }
            $parts.Add('</tbody></table></div></details>')
        } else { $parts.Add('<p class="chart-hint">No record values are available for this assessment.</p>') }
        $parts.Add('</div></details>')
    }
    return ($parts -join [Environment]::NewLine)
}
function Get-PreviousServiceSuccess($Report) {
    if ((Get-ReportHealth $Report).Status -eq 'Operational') {
        return (ConvertTo-UtcTimestamp $Report.FinishedUtc)
    }
    return (ConvertTo-UtcTimestamp $Report.LastSuccessfulUtc)
}
function Set-ReportServiceSummaries($Report) {
    if ($Report.RunState -ne 'Completed' -or $Report.Error -or $Report.ExitCode -in @(5,6)) {
        $Report.EndToEnd = [ordered]@{ Status='Unknown'; Passed=0; Total=2; SMTP='Skipped'; Delivery='Skipped'; VerifiedBy=@() }
        $count = @(Get-ExchangeServiceCheckNames).Count
        $Report.ExchangeServices = [ordered]@{ Status='Unknown'; Passed=0; Failed=0; Skipped=$count; Total=$count }
        return
    }
    $Report.EndToEnd = (Get-OverallServiceResult $Report.Checks).EndToEnd
    $Report.ExchangeServices = Get-ExchangeServiceResult $Report.Checks
    $Report.Status = $Report.EndToEnd.Status
}
function Format-MonitorTime($Value,$DisplayZone) {
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return 'Never recorded' }
    $instant = [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $Value),[Globalization.CultureInfo]::InvariantCulture)
    $local = [TimeZoneInfo]::ConvertTime($instant,$DisplayZone.Zone)
    $suffix = if ($DisplayZone.Id -eq 'Europe/Stockholm') {
        if ($DisplayZone.Zone.IsDaylightSavingTime($instant)) { 'CEST' } else { 'CET' }
    } elseif ($local.Offset -eq [TimeSpan]::Zero) { 'UTC' }
      else { 'UTC' + $local.ToString('zzz',[Globalization.CultureInfo]::InvariantCulture) }
    return $local.ToString('yyyy-MM-dd HH:mm:ss',[Globalization.CultureInfo]::InvariantCulture) + ' ' + $suffix
}
function Get-LifecycleDisplay([string[]]$Names) {
    $sum=0.0
    foreach ($name in $Names) {
        if ($checks[$name].Status -ne 'Passed' -or $null -eq $checks[$name].DurationSeconds) { return '&mdash;' }
        $sum += [double]$checks[$name].DurationSeconds
    }
    return ($sum.ToString('0.###',[Globalization.CultureInfo]::InvariantCulture) + ' s')
}
function Get-TestGuideFields([System.Collections.IDictionary]$RuntimeSettings,$RunSeconds,$StaleSeconds,$TraceEnabled) {
    # The two configuration objects also hold credentials. Only the individual
    # numeric fields selected here may be rendered into the public guide.
    $trace=$RuntimeSettings.TraceSettings
    $workers=$RuntimeSettings.WorkerLimits
    $fields=@{
        GUIDE_SMTP=$RuntimeSettings.SmtpTimeoutSeconds; GUIDE_REQUEST=$RuntimeSettings.RequestTimeoutSeconds
        GUIDE_POLL=$RuntimeSettings.TimeoutSeconds; GUIDE_INTERVAL=$RuntimeSettings.PollIntervalSeconds
        GUIDE_RUN=$RunSeconds; GUIDE_STALE=$StaleSeconds
        GUIDE_SMTP_WORKER=$workers.SMTP; GUIDE_GRAPH_WORKER=$workers.GraphMail; GUIDE_IMAP_WORKER=$workers.IMAP
        GUIDE_CLEANUP_WORKER=$workers.Cleanup; GUIDE_CALENDAR_WORKER=$workers.Calendar; GUIDE_CONTACTS_WORKER=$workers.Contacts
        GUIDE_QUEUE_WORKER=$workers.TenantQueue; GUIDE_TRANSPORT_WORKER=$workers.Transport; GUIDE_QUARANTINE_WORKER=$workers.Quarantine
        GUIDE_GRACE=$trace.VisibilityGraceMinutes; GUIDE_STUCK=$trace.StuckAfterMinutes; GUIDE_LATE=$trace.LateAfterMinutes
        GUIDE_FAILURE_COUNT=$trace.FailureWarningMinCount; GUIDE_FAILURE_RATE=$trace.FailureRateWarningPercent
        GUIDE_PAGES=$trace.MaxPages; GUIDE_DETAILS=$trace.MaxDetails
    }
    $missing=$false
    foreach ($key in @($fields.Keys)) {
        $value=$fields[$key]
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0) {
            $fields[$key]='—'
            $missing=$true
        }
    }
    $fields.GUIDE_TOKEN=if ($fields.GUIDE_POLL -is [string] -or $fields.GUIDE_REQUEST -is [string]) { '—' }
        else { [math]::Max(600, $fields.GUIDE_POLL + 2*$fields.GUIDE_REQUEST) }
    $fields.GUIDE_ORIGINAL_ID=if ($RuntimeSettings.RequireInternetMessageId -isnot [bool]) { $missing=$true; 'unrecorded' }
        elseif ($RuntimeSettings.RequireInternetMessageId) { 'required' } else { 'optional' }
    $fields.GUIDE_CONTEXT=if ($missing) { 'Some settings are unavailable for this snapshot. A dash marks an unrecorded limit.' }
        else { 'These values apply to this run. Earlier runs may have used different settings.' }
    $fields.GUIDE_TRACE_STATE=if ($TraceEnabled -isnot [bool]) { 'The trace monitoring state was not recorded.' }
        elseif ($TraceEnabled) { 'Tenant message tracing is enabled.' }
        else { 'Tenant message tracing is disabled. Transport and quarantine measurements are unavailable for this run.' }
    return $fields
}
function New-PublicMonitorStatus($dashboard,$displayZone) {
    # Mail data and diagnostics stay private. DNS exports only validated outcomes and observed records.
    $rows = [ordered]@{}
    foreach ($key in $checks.Keys) { $rows[$key] = @{ Status=$checks[$key].Status; DurationSeconds=$checks[$key].DurationSeconds; CheckedUtc=(ConvertTo-UtcTimestamp $checks[$key].CheckedUtc) } }
    foreach ($name in @($rows.Keys)) {
        $reason = Get-PublicTraceSkipReason $name
        if ($reason) { $rows[$name].Reason = $reason }
    }
    $public = [ordered]@{ Status=$result.Status; RunState=$result.RunState; DisplayTimeZone=$displayZone.Id; StartedUtc=$result.StartedUtc; Schedule=@{StartTime=$dashboard.StartTime;EndTime=$dashboard.EndTime;IntervalMinutes=$dashboard.IntervalMinutes;TimeZone=$dashboard.TimeZone;MaxRunSeconds=$dashboard.MaxRunSeconds}; RefreshSeconds=$dashboard.RefreshSeconds; StatisticsEnabled=$dashboard.StatisticsEnabled; FinishedUtc=$result.FinishedUtc; LastSuccessfulUtc=$result.LastSuccessfulUtc; StaleAfterSeconds=$StaleAfterSeconds; DeliverySeconds=$result.DeliverySeconds; GraphVisibleSeconds=$result.GraphVisibleSeconds; ImapVisibleSeconds=$result.ImapVisibleSeconds; Checks=$rows; Groups=$result.Groups; Transport=(ConvertTo-PublicTraceSummary $result.Transport $checks.TraceQuery.Status); Quarantine=(ConvertTo-PublicTraceSummary $result.Quarantine); TraceEnabled=[bool]$result.TraceEnabled; Workers=@{} }
    $public.TenantQueue=ConvertTo-PublicTenantQueue $result.TenantQueue $checks.TenantQueueQuery.Status
    $public.Dns=ConvertTo-PublicDnsSnapshot $result.Dns
    $public.EndToEnd = $result.EndToEnd
    $public.ExchangeServices = $result.ExchangeServices
    foreach ($role in @('SMTP','GraphMail','IMAP','Calendar','Contacts','Cleanup','Transport','TenantQueue','Quarantine')) {
        if ($result.Workers -and $result.Workers[$role]) { $w=$result.Workers[$role]; $public.Workers[$role]=@{State=$w.State;StartedUtc=(ConvertTo-UtcTimestamp $w.StartedUtc);FinishedUtc=(ConvertTo-UtcTimestamp $w.FinishedUtc);DurationSeconds=(ConvertTo-StatNumber $w.DurationSeconds)} }
    }
    return $public
}
function Write-PublicationFailure {
    # The HTML renderer or history writer may be unavailable. Update the
    # machine-readable status independently using the same public allowlist.
    $dashboard = Get-DashboardSettings $DashboardSettings
    $displayZone = Resolve-MonitorTimeZone $dashboard.TimeZone
    $public = New-PublicMonitorStatus $dashboard $displayZone
    Write-Atomic (Join-Path $StatusDirectory 'status.json') ($public | ConvertTo-Json -Depth 10 -EscapeHandling EscapeHtml) -Public
}
function Publish-Status {
    param([string]$TemplateRoot = $PSScriptRoot,[System.Collections.IDictionary]$RuntimeSettings)
    Set-ReportServiceSummaries $result
    $dashboard=Get-DashboardSettings $DashboardSettings
    $displayZone=Resolve-MonitorTimeZone $dashboard.TimeZone
    $dashboard.TimeZone=$displayZone.Id
    $history=Get-StatisticsHistory -Directory $LogDirectory -CurrentReport $result -Settings $dashboard
    # Publish the same sanitized snapshot in both formats. Escape HTML delimiters
    # because a script data block is parsed as raw text even for application/json.
    $historyJson = $history | ConvertTo-Json -Depth 10 -Compress -EscapeHandling EscapeHtml
    $public = New-PublicMonitorStatus $dashboard $displayZone
    $labels = @{ SMTP='SMTP submission'; GraphAuthentication='Graph authentication'; GraphMailAccess='Graph Inbox access'; GraphMail='Graph mail verification'; IMAPAuthentication='IMAP authentication / Inbox'; IMAPMail='IMAP mail visibility'; MailCleanup='Graph mail cleanup'; CalendarCreate='Calendar create'; Calendar='Calendar verify'; CalendarDelete='Calendar delete'; ContactCreate='Contact create'; Contacts='Contact verify'; ContactDelete='Contact delete'; TraceQuery='Message Trace API'; TenantQueueQuery='Pending queue query'; TransportPending='Pending recipient age'; TransportDelivery='Delivery failure rate'; TransportCoverage='Trace coverage'; TransportDetails='Connector / deferred details'; QuarantineQuery='Quarantine trace API'; QuarantineDisposition='Quarantine / spam-filtered recipient deliveries' }
    $groupsHtml = ($result.Groups | ForEach-Object { Get-GroupHtml $_ $labels }) -join "`n"
    $last = Format-MonitorTime $result.LastSuccessfulUtc $displayZone
    $checked = Format-MonitorTime $result.FinishedUtc $displayZone
    $notice = switch ($result.RunState) {
        'TimedOut' { '<p class="run-notice">Execution deadline exceeded. The interrupted run has no complete service results.</p>' }
        'Aborted' { '<p class="run-notice">Monitoring stopped before a complete result was available.</p>' }
        default { '' }
    }
    $delivery = if ($null -eq $result.DeliverySeconds) { '&mdash;' } else { "$($result.DeliverySeconds) s" }
    $graph = if ($null -eq $result.GraphVisibleSeconds) { '&mdash;' } else { "$($result.GraphVisibleSeconds) s" }
    $imap = if ($null -eq $result.ImapVisibleSeconds) { '&mdash;' } else { "$($result.ImapVisibleSeconds) s" }
    $overallClass = $public.EndToEnd.Status.ToLowerInvariant()
    $verification = if ($public.EndToEnd.Status -eq 'Unknown') { 'Delivery verification unavailable' }
        elseif ($public.EndToEnd.SMTP -ne 'Passed') { 'SMTP submission unsuccessful' }
        elseif ($public.EndToEnd.Delivery -eq 'Passed') { 'Verified by Graph and IMAP' }
        elseif ($public.EndToEnd.VerifiedBy.Count -eq 1) { 'Verified by ' + $public.EndToEnd.VerifiedBy[0] + ' only' }
        else { 'Delivery unverified' }
    $style = @(
        Get-Content -LiteralPath (Join-Path $TemplateRoot 'sekura.css') -Raw -ErrorAction Stop
        Get-Content -LiteralPath (Join-Path $TemplateRoot 'status-style.css') -Raw -ErrorAction Stop
    ) -join [Environment]::NewLine
    $html = Get-Content -LiteralPath (Join-Path $TemplateRoot 'status-template.html') -Raw
    # All public values are sanitized enums, numeric timings or timestamps. HTML-encode
    # text/attribute values; only CSS, generated group markup and static HTML are raw.
    $fields = @{
        STYLE=$style; GROUPS=$groupsHtml; IS_PREVIEW='false'; PREVIEW_NOTICE=''
        REFRESH_META=('<meta http-equiv="refresh" content="{0}">' -f $dashboard.RefreshSeconds)
        SCRIPT=(Get-Content -LiteralPath (Join-Path $TemplateRoot 'status-script.js') -Raw)
        SETTINGS_JSON=($dashboard | ConvertTo-Json -Compress -EscapeHandling EscapeHtml)
        HISTORY_JSON=$historyJson; TRACE_LATEST_JSON=(@{Enabled=[bool]$result.TraceEnabled;Transport=$public.Transport;Quarantine=$public.Quarantine;TenantQueue=$public.TenantQueue} | ConvertTo-Json -Depth 5 -Compress)
        DNS_CONTENT=(Get-DnsStatusHtml $public.Dns $displayZone)
        DNS_LATEST_JSON=($public.Dns | ConvertTo-Json -Depth 8 -Compress -EscapeHandling EscapeHtml)
        STARTED_ISO=[Net.WebUtility]::HtmlEncode((ConvertTo-UtcTimestamp $result.StartedUtc))
        CALENDAR=(Get-LifecycleDisplay @('CalendarCreate','Calendar','CalendarDelete'))
        CONTACTS=(Get-LifecycleDisplay @('ContactCreate','Contacts','ContactDelete'))
        SMTP_DURATION=(Get-LifecycleDisplay @('SMTP'))
        RUN_NOTICE=$notice
        OVERALL_CLASS=$overallClass; OVERALL_STATUS=$public.EndToEnd.Status
        PASS_COUNT=[string]$public.EndToEnd.Passed; TOTAL_COUNT=[string]$public.EndToEnd.Total
        DELIVERY_VERIFICATION=$verification; EXCHANGE_CLASS=$public.ExchangeServices.Status.ToLowerInvariant()
        EXCHANGE_STATUS=$public.ExchangeServices.Status
        EXCHANGE_PASSED=[string]$public.ExchangeServices.Passed; EXCHANGE_TOTAL=[string]$public.ExchangeServices.Total
        CHECKED_ISO=[Net.WebUtility]::HtmlEncode((ConvertTo-UtcTimestamp $result.FinishedUtc))
        TIME_ZONE=[Net.WebUtility]::HtmlEncode($displayZone.Id)
        CHECKED_DISPLAY=[Net.WebUtility]::HtmlEncode($checked)
        LAST_SUCCESS=[Net.WebUtility]::HtmlEncode($last)
        STALE_SECONDS=[string]$StaleAfterSeconds; DELIVERY=$delivery; GRAPH_VISIBLE=$graph; IMAP_VISIBLE=$imap
        VERSION=[Net.WebUtility]::HtmlEncode($result.Version)
        STATUS_JSON_URL='status.json'; STATS_JSON_URL='stats.json'; FOOTER_TEXT=[Net.WebUtility]::HtmlEncode(('Refresh every {0} seconds. Times shown in {1}.' -f $dashboard.RefreshSeconds,$displayZone.Id))
    }
    $fields += Get-BrandingTemplateFields $DashboardSettings.Branding
    $fields += Get-TestGuideFields $RuntimeSettings $dashboard.MaxRunSeconds $StaleAfterSeconds $result.TraceEnabled
    # Expand only the original template. Literal braces in a configured name remain text.
    $html = [regex]::Replace($html, '\{\{([A-Z][A-Z0-9_]*)\}\}', {
        param($match)
        $key = $match.Groups[1].Value
        if (-not $fields.ContainsKey($key)) { throw "Unknown status template field: $key" }
        return [string]$fields[$key]
    })
    # Render everything before touching public files. Publish status last.
    $statusJson = $public | ConvertTo-Json -Depth 10 -EscapeHandling EscapeHtml
    Write-Atomic (Join-Path $StatusDirectory 'stats.json') $historyJson -Public
    Write-Atomic $HtmlOutputPath $html -Public
    Write-Atomic (Join-Path $StatusDirectory 'status.json') $statusJson -Public
}

