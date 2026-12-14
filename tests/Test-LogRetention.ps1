#Requires -Version 7.2
# Offline retention and rotation tests. All files belong to this disposable fixture.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../lib/LogRetention.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mailflow-retention-' + [guid]::NewGuid().ToString('N'))
$log = Join-Path $temp 'private'
$now = [datetimeoffset]'2026-01-10T00:05:00Z'
$cutoff = $now.UtcDateTime.AddDays(-30)
$old = $cutoff.AddSeconds(-1)
$null = [IO.Directory]::CreateDirectory($log)

function New-FixtureFile([string]$Name, [datetime]$Modified, [string]$Content = 'fixture') {
    $path = Join-Path $log $Name
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $Content)
    [IO.File]::SetLastWriteTimeUtc($path, $Modified)
    return $path
}

function Assert-Exists([string]$Path, [bool]$Expected) {
    if ((Test-Path -LiteralPath $Path) -ne $Expected) {
        throw "Unexpected retention result for $Path (should exist: $Expected)."
    }
}

try {
    $expired = @(
        New-FixtureFile "$([guid]::NewGuid()).json" $old
        New-FixtureFile "$([guid]::NewGuid()).log" $old
        New-FixtureFile "probe-$([guid]::NewGuid()).json" $old
        New-FixtureFile 'MailFlow-Monitor.2025-12-09.log' $old
        New-FixtureFile "MailFlow-Monitor.2025-12-09.$([guid]::NewGuid()).log" $old
        New-FixtureFile "message-trace-debug/trace-$([guid]::NewGuid()).json" $old
    )
    $keep = @(
        New-FixtureFile "$([guid]::NewGuid()).json" $cutoff
        New-FixtureFile "probe-$([guid]::NewGuid()).json" $cutoff.AddSeconds(1)
        New-FixtureFile 'MailFlow-Monitor.log' $old
        New-FixtureFile 'cron-errors.log' $old
        New-FixtureFile 'latest.json' $old
        New-FixtureFile '.monitor.lock' $old
        New-FixtureFile '.monitor.watchdog.lock' $old
        New-FixtureFile '.monitor.watchdog.json' $old
        New-FixtureFile '.trace-backoff-Transport.json' $old
        New-FixtureFile 'operator-notes.log' $old
        New-FixtureFile "admin/$([guid]::NewGuid()).json" $old
        New-FixtureFile "message-trace-debug/trace-$([guid]::NewGuid()).json" $cutoff
        New-FixtureFile "message-trace-debug/trace-$([guid]::NewGuid()).json" $now.UtcDateTime
        New-FixtureFile "message-trace-debug/nested/trace-$([guid]::NewGuid()).json" $old
        New-FixtureFile "message-trace-debug/trace-$([guid]::NewGuid()).json.tmp" $old
        New-FixtureFile 'message-trace-debug/trace-summary.json' $old
        New-FixtureFile "other-diagnostics/trace-$([guid]::NewGuid()).json" $old
    )
    $worker = ".workers-$([guid]::NewGuid())"
    $expired += New-FixtureFile "$worker/SMTP.log" $old
    $expired += New-FixtureFile "$worker/SMTP.input.json" $old
    $expired += New-FixtureFile "$worker/SMTP.json" $old
    $expiredWorker = Join-Path $log $worker
    [IO.Directory]::SetLastWriteTimeUtc($expiredWorker, $old)
    $mixed = ".workers-$([guid]::NewGuid())"
    $expired += New-FixtureFile "$mixed/Transport.log" $old
    $keep += New-FixtureFile "$mixed/IMAP.log" $cutoff
    $keep += New-FixtureFile "$mixed/recovery-notes.txt" $old
    if ($IsLinux -or $IsMacOS) {
        $external = Join-Path $temp 'outside'
        $null = [IO.Directory]::CreateDirectory($external)
        $target = Join-Path $external 'SMTP.log'
        [IO.File]::WriteAllText($target, 'outside the private directory')
        [IO.File]::SetLastWriteTimeUtc($target, $old)
        $link = Join-Path $log "$([guid]::NewGuid()).json"
        $dirLink = Join-Path $log ".workers-$([guid]::NewGuid())"
        $workerLink = Join-Path $log "$mixed/Cleanup.log"
        $traceLink = Join-Path $log "message-trace-debug/trace-$([guid]::NewGuid()).json"
        $null = New-Item -ItemType SymbolicLink -Path $link -Target $target
        $null = New-Item -ItemType SymbolicLink -Path $dirLink -Target $external
        $null = New-Item -ItemType SymbolicLink -Path $workerLink -Target $target
        $null = New-Item -ItemType SymbolicLink -Path $traceLink -Target $target
        # Date the links themselves before the cutoff, without changing the target.
        & touch -h -t 202512010000 $link $dirLink $workerLink $traceLink
        if ($LASTEXITCODE -ne 0) { throw 'Unable to timestamp the symlink fixtures.' }
        $keep += @($target, $link, $dirLink, $workerLink, $traceLink)
        $rootLink = Join-Path $temp 'linked-log-root'
        $null = New-Item -ItemType SymbolicLink -Path $rootLink -Target $log
        $null = Invoke-LogRetention -Directory $rootLink -Now $now
        foreach ($path in $expired) { Assert-Exists $path $true }
        if (Move-MonitorDailyLog -Directory $rootLink -Now $now) { throw 'Rotated through a symlinked log root.' }
    }
    # Writing a new checkpoint or removing some old files updates the folder timestamp.
    [IO.Directory]::SetLastWriteTimeUtc((Join-Path $log $mixed), $now.UtcDateTime)
    $result = Invoke-LogRetention -Directory $log -Now $now
    foreach ($path in $expired) { Assert-Exists $path $false }
    foreach ($path in $keep) { Assert-Exists $path $true }
    Assert-Exists $expiredWorker $false
    if ($result.DeletedFiles -ne $expired.Count -or $result.DeletedDirectories -ne 1 -or $result.Errors -ne 0) {
        throw 'Retention totals did not match the removed files and directories.'
    }
    $again = Invoke-LogRetention -Directory $log -Now $now
    if ($again.DeletedFiles -ne 0 -or $again.DeletedDirectories -ne 0 -or $again.Errors -ne 0) {
        throw 'Repeating retention changed an already pruned log directory.'
    }

    $report = New-FixtureFile "$([guid]::NewGuid()).json" $now.UtcDateTime.AddDays(-45)
    $receipt = New-FixtureFile "probe-$([guid]::NewGuid()).json" $now.UtcDateTime.AddDays(-45)
    $obsoleteReport = New-FixtureFile "$([guid]::NewGuid()).json" $now.UtcDateTime.AddDays(-61)
    $debugReport = New-FixtureFile "message-trace-debug/trace-$([guid]::NewGuid()).json" $now.UtcDateTime.AddDays(-45)
    $null = Invoke-LogRetention -Directory $log -Now $now -ReportRetentionDays 60
    Assert-Exists $report $true
    Assert-Exists $receipt $false
    Assert-Exists $obsoleteReport $false
    Assert-Exists $debugReport $false

    # Keep the report directory even after its final eligible report expires.
    $isolated = Join-Path $temp 'isolated'
    $debugDir = Join-Path $isolated 'message-trace-debug'
    $null = [IO.Directory]::CreateDirectory($debugDir)
    $onlyReport = Join-Path $debugDir "trace-$([guid]::NewGuid()).json"
    [IO.File]::WriteAllText($onlyReport, 'fixture')
    [IO.File]::SetLastWriteTimeUtc($onlyReport, $old)
    [IO.Directory]::SetLastWriteTimeUtc($debugDir, $old)
    $null = Invoke-LogRetention -Directory $isolated -Now $now
    Assert-Exists $onlyReport $false
    Assert-Exists $debugDir $true
    if ($IsLinux -or $IsMacOS) {
        [IO.Directory]::Delete($debugDir)
        $externalReport = Join-Path $external "trace-$([guid]::NewGuid()).json"
        [IO.File]::WriteAllText($externalReport, 'external fixture')
        [IO.File]::SetLastWriteTimeUtc($externalReport, $old)
        $null = New-Item -ItemType SymbolicLink -Path $debugDir -Target $external
        $null = Invoke-LogRetention -Directory $isolated -Now $now
        Assert-Exists $externalReport $true
        Assert-Exists $debugDir $true
    }

    $yesterday = $now.UtcDateTime.AddMinutes(-10)
    $active = New-FixtureFile 'MailFlow-Monitor.log' $yesterday 'prior events'
    $archiveName = Move-MonitorDailyLog -Directory $log -Now $now
    if ($archiveName -ne 'MailFlow-Monitor.2026-01-09.log') { throw 'Unexpected archive name for prior UTC day.' }
    $archive = Join-Path $log $archiveName
    if ([IO.File]::ReadAllText($archive) -ne 'prior events') { throw 'Rotation lost events.' }
    $active = New-FixtureFile 'MailFlow-Monitor.log' $yesterday 'additional events'
    $next = Move-MonitorDailyLog -Directory $log -Now $now
    if ($next -eq $archiveName -or [IO.File]::ReadAllText((Join-Path $log $next)) -ne 'additional events' -or
        [IO.File]::ReadAllText($archive) -ne 'prior events') { throw 'Archive name collision lost data.' }
    $active = New-FixtureFile 'MailFlow-Monitor.log' $now.UtcDateTime 'current events'
    if (Move-MonitorDailyLog -Directory $log -Now $now) { throw 'Current UTC-day log was rotated.' }
    if ([IO.File]::ReadAllText($active) -ne 'current events') { throw 'Current log contents changed.' }

    if ($IsLinux -and (& id -u) -ne '0') {
        $blocked = ".workers-$([guid]::NewGuid())"
        $blockedDir = Join-Path $log $blocked
        $blockedFile = New-FixtureFile "$blocked/Calendar.log" $old
        $otherFile = New-FixtureFile "probe-$([guid]::NewGuid()).json" $old
        & chmod 0500 -- $blockedDir
        try {
            $partial = Invoke-LogRetention -Directory $log -Now $now
            if ($partial.Errors -lt 1) { throw 'An undeletable file was silently ignored.' }
            Assert-Exists $blockedFile $true
            Assert-Exists $otherFile $false
        } finally { & chmod 0700 -- $blockedDir }
        $retry = Invoke-LogRetention -Directory $log -Now $now
        Assert-Exists $blockedFile $false
        if ($retry.Errors -ne 0) { throw 'Retry after restoring file access failed.' }
    }
    Write-Host 'Offline log retention and rotation checks passed.'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}
