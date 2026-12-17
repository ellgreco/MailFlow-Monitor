# Monitor supervisor. All network and mailbox operations run in a separate pwsh
# process. This library never authenticates, sends mail or modifies permissions.
. (Join-Path $PSScriptRoot 'LogRetention.ps1')
. (Join-Path $PSScriptRoot 'DnsScheduling.ps1')
function Get-MonitorProcessIdentity([int]$ProcessId) {
    try {
        $p = [Diagnostics.Process]::GetProcessById($ProcessId)
        try {
            # Linux start ticks come from procfs (not wall clock or a reused PID).
            if ($IsLinux) {
                $stat = [IO.File]::ReadAllText("/proc/$ProcessId/stat")
                $parts = $stat.Substring($stat.LastIndexOf(')') + 2).Split(' ',[StringSplitOptions]::RemoveEmptyEntries)
                $start = 'linux:' + $parts[19]
            } else { $start = 'utc:' + $p.StartTime.ToUniversalTime().Ticks }
            return @{ ProcessId=$ProcessId; StartIdentity=$start; StartedUtc=$p.StartTime.ToUniversalTime().ToString('o'); Executable=$p.MainModule.FileName }
        } finally { $p.Dispose() }
    } catch { return $null }
}
function Test-MonitorIdentity($Expected,$Actual) {
    if (-not $Expected -or -not $Actual) { return $false }
    return ($Expected.ProcessId -eq $Actual.ProcessId -and $Expected.StartIdentity -ceq $Actual.StartIdentity -and $Expected.Executable -ceq $Actual.Executable)
}
function Stop-IdentifiedMonitorProcess($Identity) {
    if (-not $Identity -or [int]$Identity.ProcessId -eq $PID) { return }
    $processId = [int]$Identity.ProcessId
    $p = $null
    try {
        $p = [Diagnostics.Process]::GetProcessById($processId)
        # Revalidate identity immediately before terminating; do not kill a
        # process merely because a stale file refers to the same numeric PID.
        if (-not (Test-MonitorIdentity $Identity (Get-MonitorProcessIdentity $processId))) { return }
        $p.Kill($true)
        if (-not $p.WaitForExit(5000)) { throw 'Monitor process did not terminate within the recovery grace period.' }
    } catch [ArgumentException] {
        # Process already exited.
    } catch [InvalidOperationException] {
        if ($p -and -not $p.HasExited) { throw }
    } finally { if ($p) { $p.Dispose() } }
}
function Open-MonitorLock([string]$Path) {
    try { return [IO.File]::Open($Path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
    catch [IO.IOException] { return $null }
}
function Read-MonitorState([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    try { return ([IO.File]::ReadAllText($Path) | ConvertFrom-Json) }
    catch { return $null }
}
function Test-MonitorStateTarget($State,[string]$EntryScript,[string]$IniPath) {
    if (-not $State -or $State.Schema -ne 1 -or $State.HostName -cne [Environment]::MachineName) { return $false }
    $cmp = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    return ([string]::Equals($State.EntryScript,$EntryScript,$cmp) -and [string]::Equals($State.ConfigPath,$IniPath,$cmp))
}
function Test-MonitorDeadlineExpired($State) {
    try { return ([datetimeoffset]::Parse((ConvertTo-UtcTimestamp $State.DeadlineUtc)) -lt [datetimeoffset]::UtcNow) }
    catch { return $false }
}
function Get-LinuxLegacyMonitors([string]$EntryScript,[string]$IniPath) {
    # Upgrade recovery for old versions without a watchdog state record. Match
    # same effective UID, pwsh executable, exact -File path and effective INI.
    # Never match by process name or a substring of its command line.
    if (-not $IsLinux) { return }
    $uid = [regex]::Match([IO.File]::ReadAllText('/proc/self/status'),'(?m)^Uid:\s+\d+\s+(\d+)').Groups[1].Value
    if (-not $uid) { throw 'Cannot identify current Unix account for legacy recovery.' }
    foreach ($directory in [IO.Directory]::EnumerateDirectories('/proc')) {
        $processId = 0
        if (-not [int]::TryParse([IO.Path]::GetFileName($directory),[ref]$processId) -or $processId -eq $PID) { continue }
        try {
            $otherUid = [regex]::Match([IO.File]::ReadAllText("$directory/status"),'(?m)^Uid:\s+\d+\s+(\d+)').Groups[1].Value
            if ($otherUid -cne $uid) { continue }
            $identity = Get-MonitorProcessIdentity $processId
            if (-not $identity -or [IO.Path]::GetFileName($identity.Executable) -cne 'pwsh') { continue }
            $argv = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes("$directory/cmdline")).Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)
            if ($argv.Count -lt 3) { continue }
            $fileIndex = -1
            for ($i=1; $i -lt ($argv.Count-1); $i++) {
                if ($argv[$i] -in @('-File','-f')) { $fileIndex=$i; break }
                if ($argv[$i] -in @('-Command','-c','-EncodedCommand','-ec')) { break }
            }
            if ($fileIndex -lt 0) { continue }
            $cwd = [IO.DirectoryInfo]::new("$directory/cwd").ResolveLinkTarget($true).FullName
            $script = [IO.Path]::GetFullPath($argv[$fileIndex+1],$cwd)
            if ($script -cne $EntryScript) { continue }
            $config = Join-Path ([IO.Path]::GetDirectoryName($script)) 'config.ini'
            $safe = $true
            for ($i=$fileIndex+2; $i -lt $argv.Count; $i++) {
                if ($argv[$i] -eq '-ConfigPath' -and ($i+1) -lt $argv.Count) { $i++; $config=[IO.Path]::GetFullPath($argv[$i],$cwd) }
                elseif ($argv[$i] -eq '-WorkerRunId' -and ($i+1) -lt $argv.Count) { $i++; $runGuid=[guid]::Empty; if (-not [guid]::TryParse($argv[$i],[ref]$runGuid)) { $safe=$false; break } }
                elseif ($argv[$i] -eq '-WorkerRole' -and ($i+1) -lt $argv.Count -and $argv[$i+1] -in @('Coordinator','SMTP','GraphMail','IMAP','Calendar','Contacts','Transport','TenantQueue','Quarantine','Cleanup','DNS')) { $i++ }
                else { $safe=$false; break } # excludes ValidateOnly, ambiguous args
            }
            if ($safe -and $config -ceq $IniPath) { $identity }
        } catch { continue } # vanished / inaccessible / unrelated process
    }
}
function Write-SupervisorLog([string]$Message,[string]$Level='INFO') {
    $line = '{0} [{1}] [{2}] Watchdog: {3}' -f [datetimeoffset]::UtcNow.ToString('o'),$Level,$testId,$Message
    Add-Content -LiteralPath (Join-Path $LogDirectory 'MailFlow-Monitor.log') -Value $line -Encoding utf8
    Write-Host $line
}
function Publish-MonitorAbort([string]$RunState,[int]$ExitCode,[string]$StartedUtc,[string]$LastSuccess,[string]$TemplateRoot) {
    # Interrupted runs cannot claim individual successes. Never infer service
    # health or delete items using partial results from a killed worker.
    $checks = [ordered]@{}
    $finished = [datetimeoffset]::UtcNow.ToString('o')
    foreach ($name in (Get-StatisticsCheckNames)) {
        if (-not $Settings.TraceSettings.Enabled -and $name -in @('TraceQuery','TransportPending','TransportDelivery','TransportCoverage','TransportDetails','TenantQueueQuery','QuarantineQuery','QuarantineDisposition')) { continue }
        $checks[$name]=[ordered]@{Status='Skipped';DurationSeconds=$null;Detail='No complete result from interrupted worker.';CheckedUtc=$finished}
    }
    $reason = if ($RunState -eq 'TimedOut') { 'Execution deadline exceeded; worker forcibly terminated.' } else { 'Worker exited without a complete result.' }
    $result = [ordered]@{ Version='4.6.1'; RunState=$RunState; TestId=$testId; StartedUtc=$StartedUtc; FinishedUtc=$finished; Status='Failed'; ExitCode=$ExitCode; LastSuccessfulUtc=$LastSuccess; Checks=$checks; Groups=@(Get-ServiceGroups); TenantId=[string]$Settings.TenantId; ClientId=[string]$Settings.ClientId; MailboxId=$Settings.MailboxId; ImapMailbox=$Settings.ImapMailbox; DeliverySeconds=$null; GraphVisibleSeconds=$null; ImapVisibleSeconds=$null; TraceEnabled=[bool]$Settings.TraceSettings.Enabled; Transport=$null; Quarantine=$null; TenantQueue=$null; Dns=(New-DnsUnavailableSnapshot -Settings $Settings.DnsSettings -TimedOut:($RunState -eq 'TimedOut')); Workers=@{}; Error=$reason }
    Set-ReportServiceSummaries $result
    $json = $result | ConvertTo-Json -Depth 10
    Write-Atomic (Join-Path $LogDirectory "$testId.json") $json
    Write-Atomic (Join-Path $LogDirectory 'latest.json') $json
    try { Publish-Status -TemplateRoot $TemplateRoot -RuntimeSettings $Settings }
    catch {
        try { Write-PublicationFailure } catch { Write-Warning 'Unable to publish interrupted status.' }
        throw
    }
}
function Invoke-MonitorWatchdog {
    [CmdletBinding()]
    param([string]$EntryScript,[string]$IniPath,[hashtable]$Settings,[int]$MaxRunSeconds=540)
    $testId=[guid]::NewGuid().ToString('D')
    $LogDirectory=$Settings.LogDirectory; $StatusDirectory=$Settings.StatusDirectory
    $HtmlOutputPath=$Settings.HtmlOutputPath; $StaleAfterSeconds=$Settings.StaleAfterSeconds
    $DashboardSettings=$Settings.DashboardSettings
    $templateRoot=Join-Path ([IO.Path]::GetDirectoryName($EntryScript)) 'lib'
    Initialize-OutputDirectories -PrivateDirectory $LogDirectory -PublicDirectory $StatusDirectory
    $statePath=Join-Path $LogDirectory '.monitor.watchdog.json'
    $lockPath=Join-Path $LogDirectory '.monitor.watchdog.lock'
    $guard=$null; $worker=$null; $state=$null; $started=[datetimeoffset]::UtcNow.ToString('o'); $lastSuccess=$null
    try {
        $guard=Open-MonitorLock $lockPath
        if (-not $guard) {
            $old=Read-MonitorState $statePath
            if (-not (Test-MonitorStateTarget $old $EntryScript $IniPath) -or -not (Test-MonitorDeadlineExpired $old)) {
                Write-Warning 'Another monitor is active or cannot be safely identified; no overlapping run started.'
                return 7
            }
            # A hung supervisor can retain its lock. Stop only the recorded,
            # expired process identity; a reused PID must never be terminated.
            Stop-IdentifiedMonitorProcess $old.Supervisor
            Stop-IdentifiedMonitorProcess $old.Worker
            $guard=Open-MonitorLock $lockPath
            if (-not $guard) { Write-Warning 'Previous monitor lock remains held; no overlapping run started.'; return 7 }
        }
        Set-UnixOutputMode -Path $lockPath -Mode '0600'
        $logFile=Join-Path $LogDirectory 'MailFlow-Monitor.log'
        # Rotate before the first watchdog write changes the log's last-write date.
        # An existing coordinator can still own this lock after its supervisor exits.
        $privateLockPath=Join-Path $LogDirectory '.monitor.lock'
        $rotationLock=Open-MonitorLock $privateLockPath
        $archived=$null
        $rotationError=$null
        try {
            if ([IO.File]::Exists($logFile)) { Set-UnixOutputMode -Path $logFile -Mode '0600' }
            if ($rotationLock) {
                Set-UnixOutputMode -Path $privateLockPath -Mode '0600'
                try { $archived=Move-MonitorDailyLog -Directory $LogDirectory }
                catch { $rotationError=$_.Exception.GetBaseException().GetType().Name }
            }
            if (-not [IO.File]::Exists($logFile)) {
                $newLog=[IO.File]::Open($logFile,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite)
                $newLog.Dispose()
                Set-UnixOutputMode -Path $logFile -Mode '0600'
            }
        } finally { if ($rotationLock) { $rotationLock.Dispose() } }
        if ($archived) { Write-SupervisorLog "Rotated private log to $archived." }
        if ($rotationError) { Write-SupervisorLog "Private log rotation failed ($rotationError); continuing monitoring." 'WARN' }
        $old=Read-MonitorState $statePath
        if ((Test-MonitorStateTarget $old $EntryScript $IniPath) -and $old.Worker -and (Test-MonitorIdentity $old.Worker (Get-MonitorProcessIdentity $old.Worker.ProcessId))) {
            if (-not (Test-MonitorDeadlineExpired $old)) { Write-SupervisorLog 'Previous worker has not reached its deadline; skipping overlap.' 'WARN'; return 7 }
            Stop-IdentifiedMonitorProcess $old.Worker
            Write-SupervisorLog 'Terminated a stale recorded worker.' 'WARN'
        }
        if ($IsLinux) {
            foreach ($legacy in @(Get-LinuxLegacyMonitors $EntryScript $IniPath)) {
                $age=([datetimeoffset]::UtcNow - [datetimeoffset]::Parse((ConvertTo-UtcTimestamp $legacy.StartedUtc))).TotalSeconds
                if ($age -lt $MaxRunSeconds) { Write-SupervisorLog 'Matching older monitor has not reached its deadline; skipping overlap.' 'WARN'; return 7 }
                Stop-IdentifiedMonitorProcess $legacy
                Write-SupervisorLog ('Terminated stale monitor PID ' + $legacy.ProcessId + '.') 'WARN'
            }
        }
        # Do not delete lock files. A lock with an unknown owner is not permission
        # to terminate another process or run two workers against the mailbox.
        foreach ($path in @((Join-Path $LogDirectory '.monitor.lock'),(Join-Path $StatusDirectory '.monitor.lock'))) {
            $probe=Open-MonitorLock $path
            if (-not $probe) { Write-SupervisorLog 'Existing worker lock held by unknown process; skipping overlap.' 'WARN'; return 7 }
            try { Set-UnixOutputMode -Path $path -Mode '0600' } finally { $probe.Dispose() }
        }
        $previous=Read-MonitorState (Join-Path $LogDirectory 'latest.json')
        if ($previous -and $previous.MailboxId -eq $Settings.MailboxId -and $previous.ImapMailbox -eq $Settings.ImapMailbox) { $lastSuccess=Get-PreviousServiceSuccess $previous }
        $started=[datetimeoffset]::UtcNow.ToString('o')
        $state=[ordered]@{Schema=1;HostName=[Environment]::MachineName;EntryScript=$EntryScript;ConfigPath=$IniPath;RunId=$testId;DeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds($MaxRunSeconds).ToString('o');Supervisor=(Get-MonitorProcessIdentity $PID);Worker=$null}
        if (-not $state.Supervisor) { throw 'Unable to record supervisor identity.' }
        Write-Atomic $statePath ($state | ConvertTo-Json -Depth 5)
        $launch=[Diagnostics.ProcessStartInfo]::new()
        $launch.FileName=$state.Supervisor.Executable
        $launch.WorkingDirectory=[IO.Path]::GetDirectoryName($EntryScript)
        $launch.UseShellExecute=$false
        foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',$EntryScript,'-ConfigPath',$IniPath,'-WorkerRunId',$testId)) { $launch.ArgumentList.Add($arg) }
        $launch.Environment['MAILFLOW_WORKER_RUN_ID']=$testId
        Write-SupervisorLog "Starting worker; maximum runtime $MaxRunSeconds seconds."
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $worker=[Diagnostics.Process]::Start($launch)
        $state.Worker=Get-MonitorProcessIdentity $worker.Id
        Write-Atomic $statePath ($state | ConvertTo-Json -Depth 5)
        $remaining=[int][math]::Max(0,[math]::Floor($MaxRunSeconds*1000-$clock.ElapsedMilliseconds))
        if (-not $worker.WaitForExit($remaining)) {
            # This Process instance is the exact child just started by us.
            Write-SupervisorLog 'Hard deadline exceeded; terminating worker.' 'ERROR'
            if (-not $worker.HasExited) { $worker.Kill($true) }
            if (-not $worker.WaitForExit(5000)) { throw 'Worker did not terminate after deadline.' }
            Publish-MonitorAbort 'TimedOut' 6 $started $lastSuccess $templateRoot
            Write-SupervisorLog 'END monitoring run: TimedOut; exit code 6.' 'ERROR'
            return 6
        }
        $code=$worker.ExitCode
        $completed=Read-MonitorState (Join-Path $LogDirectory "$testId.json")
        if (-not $completed -or $completed.TestId -ne $testId -or -not $completed.FinishedUtc -or $completed.ExitCode -ne $code) {
            Publish-MonitorAbort 'Aborted' 5 $started $lastSuccess $templateRoot
            Write-SupervisorLog 'END monitoring run: worker exited without matching result; exit code 5.' 'ERROR'
            return 5
        }
        return $code
    } finally {
        try {
            $workerExited = $true
            if ($worker) {
                try {
                    if (-not $worker.HasExited) { $worker.Kill($true); $workerExited=$worker.WaitForExit(5000) }
                } finally { $worker.Dispose() }
            }
            # Keep the private state for an orphaned worker if termination fails.
            if ($state -and $guard -and $workerExited -and [IO.File]::Exists($statePath)) { [IO.File]::Delete($statePath) }
        } finally { if ($guard) { $guard.Dispose() } }
    }
}
