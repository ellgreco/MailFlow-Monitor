# DNS results have a private cache and an independent worker deadline.
# No DNS settings are copied into public dashboard settings or mail statistics.
function Get-DnsSettingsFingerprint([hashtable]$Settings) {
    $identity = [ordered]@{
        Schema = 1
        Domains = @($Settings.Domains | Sort-Object)
        IntervalMinutes = [int]$Settings.IntervalMinutes
        TimeoutSeconds = [int]$Settings.TimeoutSeconds
        MaxConcurrency = [int]$Settings.MaxConcurrency
        MaxRunSeconds = [int]$Settings.MaxRunSeconds
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($identity | ConvertTo-Json -Compress))
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
}

function New-DnsUnavailableSnapshot {
    param([hashtable]$Settings, [switch]$TimedOut)
    $enabled = $Settings -and $Settings.Enabled -eq $true
    $now = [datetimeoffset]::UtcNow.ToString('o')
    $domains = @(if ($enabled) {
        foreach ($domain in $Settings.Domains) {
            $domainChecks = [ordered]@{}
            foreach ($name in @('MX','SPF','DMARC')) {
                $domainChecks[$name] = [ordered]@{
                    Status = $(if ($TimedOut) { 'Timeout' } else { 'Unknown' })
                    Code = $(if ($TimedOut) { 'WorkerTimeout' } else { 'WorkerUnavailable' })
                    Detail = $(if ($TimedOut) { 'The DNS worker exceeded its deadline.' } else { 'No complete DNS observation is available.' })
                    DurationSeconds = $null
                    CheckedUtc = $null
                }
            }
            [ordered]@{ Domain=$domain; Status='Unknown'; CheckedUtc=$null; Checks=$domainChecks; Records=@() }
        }
    })
    return [ordered]@{
        Enabled = [bool]$enabled
        Status = $(if ($enabled) { 'Unknown' } else { 'Disabled' })
        CheckedUtc = $null
        FinishedUtc = $(if ($enabled) { $now } else { $null })
        ExpiresUtc = $null
        Domains = $domains
    }
}

function Test-DnsSnapshotCoverage {
    param($Snapshot, [string[]]$ExpectedDomains)
    try {
        if ($Snapshot -isnot [Collections.IDictionary] -or $Snapshot.Enabled -isnot [bool] -or -not $Snapshot.Enabled -or
            $Snapshot.Domains -isnot [array] -or $Snapshot.Domains.Count -gt 250 -or
            $Snapshot.Status -notin @('Operational','Degraded','Unknown')) { return $false }
        $actual = @($Snapshot.Domains | ForEach-Object { [string]$_.Domain })
        if ($actual.Count -ne $ExpectedDomains.Count -or
            (($actual | Sort-Object) -join "`n") -cne (($ExpectedDomains | Sort-Object) -join "`n")) { return $false }
        foreach ($domain in $Snapshot.Domains) {
            if ($domain -isnot [Collections.IDictionary] -or $domain.Checks -isnot [Collections.IDictionary] -or
                $domain.Status -notin @('Operational','Degraded','Unknown')) { return $false }
            foreach ($name in @('MX','SPF','DMARC')) {
                if ($domain.Checks[$name] -isnot [Collections.IDictionary] -or
                    $domain.Checks[$name].Status -notin @('Passed','Failed','Timeout','Unknown','Skipped')) { return $false }
            }
        }
        return $true
    } catch { return $false }
}

function Set-DnsSnapshotExpiry {
    param([Collections.IDictionary]$Snapshot, [hashtable]$Settings, [hashtable]$SchedulerSettings)
    # Allow the next eligible scheduler tick and DNS worker to complete, including
    # the scheduled overnight pause. ExpiresUtc is observation freshness metadata.
    $finished = [datetimeoffset](ConvertTo-UtcTimestamp $Snapshot.FinishedUtc)
    $due = $finished.AddMinutes([int]$Settings.IntervalMinutes)
    $schedule = Get-DashboardSettings $SchedulerSettings
    $zone = (Resolve-MonitorTimeZone $schedule.TimeZone).Zone
    $localDate = [TimeZoneInfo]::ConvertTime($due,$zone).Date
    $start = [timespan]::ParseExact($schedule.StartTime,'hh\:mm',[cultureinfo]::InvariantCulture).TotalMinutes
    $end = [timespan]::ParseExact($schedule.EndTime,'hh\:mm',[cultureinfo]::InvariantCulture).TotalMinutes
    for ($day=0; $day -lt 3; $day++) {
        $candidates = [Collections.Generic.List[datetimeoffset]]::new()
        for ($minute=$start; $minute -le $end; $minute+=[int]$schedule.IntervalMinutes) {
            $local = [datetime]::SpecifyKind($localDate.AddDays($day).AddMinutes($minute),[DateTimeKind]::Unspecified)
            if ($zone.IsInvalidTime($local)) { continue }
            $offsets = if ($zone.IsAmbiguousTime($local)) { $zone.GetAmbiguousTimeOffsets($local) } else { @($zone.GetUtcOffset($local)) }
            foreach ($offset in $offsets) {
                $candidate = [datetimeoffset]::new($local,$offset).ToUniversalTime()
                if ($candidate -ge $due) { $candidates.Add($candidate) }
            }
        }
        if ($candidates.Count) {
            $next = $candidates | Sort-Object | Select-Object -First 1
            $Snapshot.ExpiresUtc = $next.AddSeconds([int]$Settings.MaxRunSeconds+30).ToString('o')
            return
        }
    }
    throw 'No eligible DNS monitoring schedule slot was found.'
}

function Get-DnsCachedSnapshot {
    param([hashtable]$Settings, [string]$Directory, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)
    if (-not $Settings.Enabled) { return $null }
    $path = Join-Path $Directory 'dns-latest.json'
    try {
        $file = [IO.FileInfo]::new($path)
        if (-not $file.Exists -or $file.Length -gt 16777216 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $null }
        $cache = [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable -Depth 20
        if ($cache.Schema -ne 1 -or $cache.Fingerprint -cne (Get-DnsSettingsFingerprint $Settings) -or
            -not (Test-DnsSnapshotCoverage $cache.Snapshot $Settings.Domains)) { return $null }
        $snapshot = $cache.Snapshot
        # Unavailable results are retried on the next monitor run.
        if ($snapshot.Status -notin @('Operational','Degraded')) { return $null }
        foreach ($domain in $snapshot.Domains) {
            foreach ($name in @('MX','SPF','DMARC')) {
                if ($domain.Checks[$name].Status -notin @('Passed','Failed')) { return $null }
            }
        }
        $finished = [datetimeoffset](ConvertTo-UtcTimestamp $snapshot.FinishedUtc)
        $checked = [datetimeoffset](ConvertTo-UtcTimestamp $snapshot.CheckedUtc)
        if ($finished -gt $Now.AddSeconds(5) -or $checked -gt $finished -or
            $checked -lt $finished.AddSeconds(-[int]$Settings.MaxRunSeconds-10) -or
            $finished.AddMinutes([int]$Settings.IntervalMinutes) -le $Now) { return $null }
        return $snapshot
    } catch { return $null }
}

function Save-DnsCachedSnapshot {
    param([hashtable]$Settings, [string]$Directory, $Snapshot)
    if (-not (Test-DnsSnapshotCoverage $Snapshot $Settings.Domains)) { return }
    if ($Snapshot.Status -notin @('Operational','Degraded')) { return }
    foreach ($domain in $Snapshot.Domains) {
        foreach ($name in @('MX','SPF','DMARC')) {
            if ($domain.Checks[$name].Status -notin @('Passed','Failed')) { return }
        }
    }
    $path = Join-Path $Directory 'dns-latest.json'
    if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'DNS cache must not be a symlink or junction.'
    }
    $cache = [ordered]@{ Schema=1; Fingerprint=(Get-DnsSettingsFingerprint $Settings); Snapshot=$Snapshot }
    Write-Atomic $path ($cache | ConvertTo-Json -Depth 15 -Compress)
}
