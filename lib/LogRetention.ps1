# Private log maintenance runs under the monitor's locks.
function Move-MonitorDailyLog {
    param([string]$Directory, [datetimeoffset]$Now = [datetimeoffset]::UtcNow)

    $root = [IO.DirectoryInfo]::new($Directory)
    if (-not $root.Exists -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
    $active = [IO.FileInfo]::new((Join-Path $Directory 'MailFlow-Monitor.log'))
    if (-not $active.Exists -or ($active.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $active.Length -eq 0) { return }
    if ($active.LastWriteTimeUtc.Date -ge $Now.UtcDateTime.Date) { return }

    $day = $active.LastWriteTimeUtc.ToString('yyyy-MM-dd',[cultureinfo]::InvariantCulture)
    $name = "MailFlow-Monitor.$day.log"
    if (Test-Path -LiteralPath (Join-Path $Directory $name)) {
        $name = "MailFlow-Monitor.$day.$([guid]::NewGuid().ToString('D')).log"
    }
    # Move without overwrite. The caller recreates the active log with private permissions.
    $active.MoveTo((Join-Path $Directory $name))
    return $name
}

function Remove-ExpiredMonitorFile {
    param([IO.FileInfo]$File, [datetime]$Cutoff, $Summary)
    try {
        $File.Refresh()
        if (-not $File.Exists -or ($File.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $File.LastWriteTimeUtc -ge $Cutoff) { return }
        if ($File.Directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        $File.Delete()
        $Summary.DeletedFiles++
    } catch {
        $Summary.Errors++
        if (-not $Summary.FirstError) { $Summary.FirstError = "$($File.Name): $($_.Exception.GetBaseException().GetType().Name)" }
    }
}

function Invoke-LogRetention {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Directory,
        [ValidateRange(1,90)][int]$ReportRetentionDays = 30,
        [datetimeoffset]$Now = [datetimeoffset]::UtcNow
    )
    $summary = [pscustomobject]@{ DeletedFiles = 0; DeletedDirectories = 0; Errors = 0; FirstError = $null }
    $cutoff = $Now.UtcDateTime.AddDays(-30)
    $reportCutoff = $Now.UtcDateTime.AddDays(-[math]::Max(30,$ReportRetentionDays))
    $guid = '[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
    $archivePattern = "^MailFlow-Monitor\.\d{4}-\d{2}-\d{2}(?:\.$guid)?\.log$"
    $workerFilePattern = '^(SMTP|GraphMail|IMAP|Calendar|Contacts|Transport|TenantQueue|Quarantine|Cleanup|DNS)\.(log|(?:input\.)?json(?:\.' + $guid + '\.tmp)?)$'
    try {
        $root = [IO.DirectoryInfo]::new($Directory)
        if (-not $root.Exists -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $summary }
        foreach ($item in $root.EnumerateFileSystemInfos()) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($item -is [IO.FileInfo]) {
                if ($item.Name -match "^$guid\.json$") {
                    Remove-ExpiredMonitorFile $item $reportCutoff $summary
                } elseif ($item.Name -match $archivePattern -or $item.Name -match "^(?:probe-$guid\.json|$guid\.log)$") {
                    Remove-ExpiredMonitorFile $item $cutoff $summary
                }
                continue
            }
            try {
                if ($item.Name -ceq 'message-trace-debug') {
                    foreach ($child in $item.EnumerateFiles()) {
                        if ($child.Name -cmatch "^trace-(?i:$guid)\.json\z") { Remove-ExpiredMonitorFile $child $cutoff $summary }
                    }
                    continue
                }
                if ($item.Name -notmatch "^\.workers-$guid$") { continue }
                $oldDirectory = $item.LastWriteTimeUtc -lt $cutoff
                # Only known files immediately inside an abandoned worker directory are eligible.
                foreach ($child in $item.EnumerateFiles()) {
                    if ($child.Name -match $workerFilePattern) { Remove-ExpiredMonitorFile $child $cutoff $summary }
                }
                $item.Refresh()
                if ($oldDirectory -and $item.Exists -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                    -not ($item.EnumerateFileSystemInfos() | Select-Object -First 1)) {
                    $item.Delete($false)
                    $summary.DeletedDirectories++
                }
            } catch {
                $summary.Errors++
                if (-not $summary.FirstError) { $summary.FirstError = "$($item.Name): $($_.Exception.GetBaseException().GetType().Name)" }
            }
        }
    } catch {
        $summary.Errors++
        if (-not $summary.FirstError) { $summary.FirstError = $_.Exception.GetBaseException().GetType().Name }
    }
    return $summary
}
