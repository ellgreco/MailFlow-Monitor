# Worker processes share only private, per-run checkpoint files. The coordinator
# alone publishes public files and appends to the continuous log.
function Get-WorkerChecks([string]$Role) {
    switch ($Role) {
        SMTP { 'SMTP' }
        GraphMail { 'GraphAuthentication'; 'GraphMailAccess'; 'GraphMail' }
        IMAP { 'IMAPAuthentication'; 'IMAPMail' }
        Calendar { 'CalendarCreate'; 'Calendar'; 'CalendarDelete' }
        Contacts { 'ContactCreate'; 'Contacts'; 'ContactDelete' }
        Cleanup { 'MailCleanup' }
        Transport { 'TraceQuery'; 'TransportDelivery'; 'TransportCoverage'; 'TransportDetails' }
        TenantQueue { 'TenantQueueQuery'; 'TransportPending' }
        Quarantine { 'QuarantineQuery'; 'QuarantineDisposition' }
        DNS { } # DNS has its own snapshot and never owns a mail-delivery check.
        default { throw 'Unknown worker role.' }
    }
}
function Save-WorkerCheckpoint {
    $result.FinishedUtc = [datetimeoffset]::UtcNow.ToString('o')
    Write-Atomic (Join-Path $workerDir "$WorkerRole.json") ($result | ConvertTo-Json -Depth 15 -Compress)
}
function Invoke-ServiceWorker {
    $workerDir=Join-Path $LogDirectory ('.workers-'+$testId)
    if (-not [IO.Directory]::Exists($workerDir) -or ((Get-Item -LiteralPath $workerDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Missing or unsafe private worker directory.' }
    $context=Get-Content -LiteralPath (Join-Path $workerDir "$WorkerRole.input.json") -Raw | ConvertFrom-Json -AsHashtable
    if ($context.TestId -ne $testId -or $context.WorkerRole -ne $WorkerRole -or $context.MailboxId -ne $MailboxId -or $context.ClientId -ne $ClientId.ToString('D') -or $context.TenantId -ne $TenantId.ToString('D') -or $context.ImapMailbox -ne $ImapMailbox -or $context.SmtpFromAddress -ne $FromAddress) { throw 'Worker configuration differs from the coordinator configuration.' }
    if ($WorkerRole -eq 'DNS' -and $context.DnsFingerprint -cne (Get-DnsSettingsFingerprint $DnsSettings)) { throw 'DNS settings changed after the coordinator started.' }
    $script:WorkerDeadlineUtc=[datetimeoffset](ConvertTo-UtcTimestamp $context.WorkerDeadlineUtc)
    $logFile=Join-Path $workerDir "$WorkerRole.log"
    [IO.File]::WriteAllText($logFile,''); Set-UnixOutputMode $logFile '0600'
    $result.WorkerRole=$WorkerRole; $result.WorkerComplete=$false
    # No worker owns another worker's checks. For dependent mail operations the
    # prerequisite result is immutable input, not a second output writer.
    $owned=@(Get-WorkerChecks $WorkerRole)
    foreach ($key in @($checks.Keys)) { if ($key -notin $owned -and $key -notin @('SMTP','GraphMail','IMAPMail')) { $checks.Remove($key) } }
    foreach ($key in @('SMTP','GraphMail','IMAPMail')) { if ($key -notin $owned -and $context.Checks[$key]) { $checks[$key]=$context.Checks[$key] } }
    foreach ($key in @('SmtpStartedUtc','SmtpAcceptedUtc','ReceivedUtc','ReceivedInternetMessageId','GraphMessageId','GraphVerification','ImapVerification','DeliverySeconds','GraphVisibleSeconds','ImapVisibleSeconds')) { $result[$key]=$context[$key] }
    $graphToken=$null; $imapToken=$null; $imapConnection=$null; $GraphMailContext=$null
    $sw=[Diagnostics.Stopwatch]::StartNew()
    try {
        Write-Log "BEGIN $WorkerRole worker."
        switch ($WorkerRole) {
            SMTP {
                $result.SmtpStartedUtc=[datetimeoffset]::UtcNow.ToString('o')
                $result.SmtpFromAddress=$sender.Address; $result.SmtpToAddress=$recipient.Address
                try {
                    Send-Probe -ConfiguredSender $sender -ConfiguredRecipient $recipient
                    $result.SmtpAcceptedUtc=[datetimeoffset]::UtcNow.ToString('o')
                    # Keep a minimal durable receipt even if the coordinator is
                    # killed after SMTP acceptance. A complete report takes precedence.
                    try {
                        $receipt=@{TestId=$testId;TenantId=$TenantId.ToString('D');ClientId=$ClientId.ToString('D');MailboxId=$MailboxId;ImapMailbox=$ImapMailbox;SmtpFromAddress=$sender.Address;SmtpToAddress=$recipient.Address;SmtpAcceptedUtc=$result.SmtpAcceptedUtc;ExpectedInternetMessageId=$result.ExpectedInternetMessageId;Checks=@{SMTP=@{Status='Passed'}}}
                        Write-Atomic (Join-Path $LogDirectory "probe-$testId.json") ($receipt | ConvertTo-Json -Depth 5 -Compress)
                    } catch { Write-FailureDiagnostic SMTP SaveReceipt $_ }
                    Set-Check SMTP Passed 'Message accepted by SMTP server.' (Get-Elapsed $sw)
                } catch { Write-FailureDiagnostic SMTP Submission $_; Set-Check SMTP Failed 'SMTP submission failed; inspect private diagnostics.' (Get-Elapsed $sw) }
            }
            { $_ -in @('GraphMail','Calendar','Contacts','Cleanup') } {
                try {
                    $tokenOptions=@{}
                    if ($WorkerRole -eq 'GraphMail') {
                        $GraphMailContext=@{Client=(New-GraphMailClient);DeadlineUtc=$script:WorkerDeadlineUtc.AddSeconds(-5);Limit='WorkerBudget';Attempt=0}
                        $tokenOptions.GraphContext=$GraphMailContext
                    }
                    $graphToken=Get-AppToken $ClientId 'https://graph.microsoft.com' $ClientSecret $CertificateThumbprint @tokenOptions
                    if ($WorkerRole -eq 'GraphMail') { Set-Check GraphAuthentication Passed 'App-only token acquired.' (Get-Elapsed $sw) }
                } catch {
                    Write-FailureDiagnostic $WorkerRole OAuthToken $_
                    if ($WorkerRole -eq 'GraphMail' -and $_.Exception -is [TimeoutException]) {
                        Set-Check GraphAuthentication Timeout 'Graph token request exceeded its deadline.' (Get-Elapsed $sw)
                    } else { Set-Check $owned[0] Failed 'Graph token acquisition failed.' (Get-Elapsed $sw) }
                    break
                }
                switch ($WorkerRole) {
                    GraphMail {
                        Test-GraphInbox
                        if ($checks.GraphMailAccess.Status -eq 'Passed' -and $checks.SMTP.Status -eq 'Passed') { Invoke-ProbePolling Graph }
                        else { Set-Check GraphMail Skipped 'SMTP or Graph Inbox prerequisite failed.' }
                    }
                    Calendar { Test-GraphLifecycle Calendar }
                    Contacts { Test-GraphLifecycle Contacts }
                    Cleanup { Remove-VerifiedProbe }
                }
            }
            IMAP {
                if ($checks.SMTP.Status -eq 'Passed') { Invoke-ProbePolling IMAP }
                else {
                    try {
                        $imapToken=Get-AppToken $ClientId 'https://outlook.office365.com' $ClientSecret $CertificateThumbprint
                        Test-ImapTokenRole $imapToken
                        $conn=Open-Imap $ImapMailbox; Assert-ImapConnection $conn
                        Set-Check IMAPAuthentication Passed 'OAuth and read-only Inbox access succeeded.' (Get-Elapsed $sw)
                        Close-Imap $conn
                    } catch { Write-FailureDiagnostic IMAP OpenInbox $_; Set-Check IMAPAuthentication Failed 'IMAP access failed.' (Get-Elapsed $sw) }
                    Set-Check IMAPMail Skipped 'SMTP prerequisite failed.'
                }
            }
            Transport { Invoke-TraceWorker Transport ([datetimeoffset](ConvertTo-UtcTimestamp $context.CoordinatorStartedUtc)) }
            TenantQueue { Invoke-TenantQueueWorker ([datetimeoffset](ConvertTo-UtcTimestamp $context.CoordinatorStartedUtc)) }
            Quarantine { Invoke-TraceWorker Quarantine ([datetimeoffset](ConvertTo-UtcTimestamp $context.CoordinatorStartedUtc)) }
            DNS {
                $result.DnsFingerprint = Get-DnsSettingsFingerprint $DnsSettings
                $result.Dns = Invoke-DnsMonitoring -Settings $DnsSettings -DeadlineUtc $script:WorkerDeadlineUtc.AddSeconds(-5)
                foreach ($domain in $result.Dns.Domains) {
                    Write-Log ("DNS {0}: {1}; MX={2}, SPF={3}, DMARC={4}." -f $domain.Domain,$domain.Status,$domain.Checks.MX.Status,$domain.Checks.SPF.Status,$domain.Checks.DMARC.Status)
                }
            }
        }
    } catch {
        Write-FailureDiagnostic $WorkerRole Worker $_
        $first=@($owned | Where-Object { $checks[$_].Status -eq 'Pending' } | Select-Object -First 1)
        if ($first.Count) { Set-Check $first[0] Failed 'Worker error; inspect private diagnostics.' (Get-Elapsed $sw) }
    } finally {
        if ($GraphMailContext) { $GraphMailContext.Client.Dispose() }
        foreach ($key in $owned) { if ($checks[$key].Status -eq 'Pending') { Set-Check $key Skipped 'Prerequisite failed.' } }
        $result.WorkerComplete=$true
        Save-WorkerCheckpoint
        Write-Log "END $WorkerRole worker."
    }
}
function Invoke-ProbePolling([string]$Protocol) {
    # Each worker has its own token, connection and polling loop. The supervisor
    # imposes an additional wall-clock deadline, including slow API calls.
    $watch=[Diagnostics.Stopwatch]::StartNew(); $mismatch=$false; $apiError=$false
    $name=if ($Protocol -eq 'Graph') {'GraphMail'} else {'IMAPMail'}
    $connection=$null; $imapToken=$null
    $authWatch=[Diagnostics.Stopwatch]::StartNew()
    if ($Protocol -eq 'Graph') {
        $pollDeadline=[datetimeoffset]::UtcNow.AddSeconds($TimeoutSeconds)
        if ($pollDeadline -lt $GraphMailContext.DeadlineUtc) {
            $GraphMailContext.DeadlineUtc=$pollDeadline
            $GraphMailContext.Limit='PollingWindow'
        }
        Write-Diagnostic Graph MailPolling Started @{DeadlineUtc=$GraphMailContext.DeadlineUtc.ToString('o');Limit=$GraphMailContext.Limit;PollIntervalSeconds=$PollIntervalSeconds} INFO
    }
    try {
        do {
            $retryDelay=$PollIntervalSeconds
            $requestTimedOut=$false
            try {
                if ($Protocol -eq 'Graph') { $GraphMailContext.Attempt++; $found=Find-GraphProbe }
                else {
                    if (-not $connection) {
                        $authWatch.Restart()
                        if (-not $imapToken) { $imapToken=Get-AppToken $ClientId 'https://outlook.office365.com' $ClientSecret $CertificateThumbprint; Test-ImapTokenRole $imapToken }
                        $connection=Open-Imap $ImapMailbox; Assert-ImapConnection $connection
                        Set-Check IMAPAuthentication Passed 'OAuth and read-only Inbox access succeeded.' (Get-Elapsed $authWatch)
                    }
                    $found=Find-ImapProbe $connection
                }
                $apiError=$false
                if ($found -eq 'Found') {
                    $elapsed=[math]::Round([math]::Max(0.0,([datetimeoffset]::UtcNow-[datetimeoffset]$result.SmtpStartedUtc).TotalSeconds),3)
                    if ($Protocol -eq 'Graph') { $result.GraphVisibleSeconds=$elapsed } else { $result.ImapVisibleSeconds=$elapsed }
                    Set-Check $name Passed 'Unique probe verified.' $elapsed
                    return
                }
                if ($found -eq 'Mismatch') { $mismatch=$true }
            } catch {
                $apiError=$true
                Write-FailureDiagnostic $Protocol MailPolling $_
                if ($Protocol -eq 'Graph') {
                    $requestTimedOut=$_.Exception -is [TimeoutException]
                    if ($_.Exception.Data['HttpStatus'] -in @(400,401,403)) {
                        Set-Check GraphMail Failed "Graph rejected the probe lookup (HTTP $($_.Exception.Data['HttpStatus']))." (Get-Elapsed $watch)
                        return
                    }
                    if ($_.Exception.Data['HttpStatus'] -in @(429,503) -and $null -ne $_.Exception.Data['RetryAfterSeconds']) {
                        $retryDelay=[math]::Max($retryDelay,$_.Exception.Data['RetryAfterSeconds'])
                        Write-Diagnostic Graph MailPolling RetryAfter @{Attempt=$GraphMailContext.Attempt;DelaySeconds=$retryDelay}
                    }
                } else {
                    Close-Imap $connection; $connection=$null
                    if ($checks.IMAPAuthentication.Status -ne 'Passed') { Set-Check IMAPAuthentication Failed 'OAuth or Inbox access failed; retrying.' (Get-Elapsed $authWatch) }
                    if (Test-ImapLocalFailure $_) { Set-Check $name Failed 'Local IMAP polling error; see private diagnostics.' (Get-Elapsed $watch); return }
                }
            }
            $remaining=$TimeoutSeconds-$watch.Elapsed.TotalSeconds
            if ($Protocol -eq 'Graph') { $remaining=($GraphMailContext.DeadlineUtc-[datetimeoffset]::UtcNow).TotalSeconds }
            if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][math]::Ceiling(1000*[math]::Min([double]$retryDelay,$remaining))) }
        } while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds -and ($Protocol -ne 'Graph' -or [datetimeoffset]::UtcNow -lt $GraphMailContext.DeadlineUtc))
        if ($Protocol -eq 'Graph') {
            Write-Diagnostic Graph MailPolling PollingEnded @{Attempts=$GraphMailContext.Attempt;Limit=$GraphMailContext.Limit;ElapsedMs=$watch.ElapsedMilliseconds;MismatchSeen=$mismatch;LastRequestFailed=$apiError}
        }
        if ($mismatch) { Set-Check $name Mismatch 'Candidate failed verification.' (Get-Elapsed $watch) }
        elseif ($requestTimedOut) { Set-Check $name Timeout 'Graph request timed out before probe verification.' (Get-Elapsed $watch) }
        elseif ($apiError) { Set-Check $name Failed 'Last polling request failed.' (Get-Elapsed $watch) }
        else { Set-Check $name Timeout 'Unique probe not observed within polling window.' (Get-Elapsed $watch) }
    } finally { Close-Imap $connection }
}
function Get-WorkerDependencies([string]$Role) {
    switch ($Role) {
        GraphMail { 'SMTP' }
        IMAP { 'SMTP' }
        Cleanup { 'SMTP'; 'GraphMail'; 'IMAP' }
    }
}
function Start-ServiceWorker([string]$Role,[datetimeoffset]$CoordinatorDeadlineUtc) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $startedUtc=[datetimeoffset]::UtcNow
    $workerDeadline=$startedUtc.AddSeconds($WorkerLimits[$Role])
    if ($CoordinatorDeadlineUtc -lt $workerDeadline) { $workerDeadline=$CoordinatorDeadlineUtc }
    $context=[ordered]@{TestId=$testId;CoordinatorStartedUtc=$result.StartedUtc;WorkerRole=$Role;TenantId=$TenantId.ToString('D');ClientId=$ClientId.ToString('D');MailboxId=$MailboxId;ImapMailbox=$ImapMailbox;SmtpFromAddress=$FromAddress;Checks=$checks}
    $context.WorkerDeadlineUtc=$workerDeadline.ToString('o')
    if ($Role -eq 'DNS') { $context.DnsFingerprint=Get-DnsSettingsFingerprint $DnsSettings }
    foreach ($key in @('SmtpStartedUtc','SmtpAcceptedUtc','ReceivedUtc','ReceivedInternetMessageId','GraphMessageId','GraphVerification','ImapVerification','DeliverySeconds','GraphVisibleSeconds','ImapVisibleSeconds')) { $context[$key]=$result[$key] }
    Write-Atomic (Join-Path $workerDir "$Role.input.json") ($context | ConvertTo-Json -Depth 12 -Compress)
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=[Environment]::ProcessPath; $psi.UseShellExecute=$false
    $psi.WorkingDirectory=[IO.Path]::GetDirectoryName($EntryScript)
    foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-File',$EntryScript,'-ConfigPath',$IniPath,'-WorkerRunId',$testId,'-WorkerRole',$Role)) { $psi.ArgumentList.Add($arg) }
    $psi.Environment['MAILFLOW_WORKER_RUN_ID']=$testId
    $proc=[Diagnostics.Process]::Start($psi)
    Write-Log "Started $Role worker; maximum $($WorkerLimits[$Role]) seconds."
    return @{Process=$proc;Clock=$clock;StartedUtc=$startedUtc.ToString('o')}
}
function Merge-ServiceWorker([string]$Role,$State,[string]$EndState,[string]$TimeoutReason) {
    $path=Join-Path $workerDir "$Role.json"; $report=$null
    try { if ([IO.File]::Exists($path)) { $report=Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable } } catch {}
    $valid=$report -and $report.TestId -eq $testId -and $report.WorkerRole -eq $Role -and $report.MailboxId -eq $MailboxId -and $report.ClientId -eq $ClientId.ToString('D')
    if ($EndState -eq 'Completed' -and (-not $valid -or -not $report.WorkerComplete -or $State.Process.ExitCode -ne 0)) { $EndState='Aborted' }
    $owned=@(Get-WorkerChecks $Role)
    foreach ($key in $owned) {
        if ($valid -and $report.Checks[$key].Status -in @('Passed','Failed','Timeout','Mismatch','Skipped')) { $checks[$key]=$report.Checks[$key] }
        else {
            $detail=if ($TimeoutReason) { $TimeoutReason } else { 'Worker did not return this check.' }
            Set-Check $key $(if ($EndState -eq 'TimedOut') {'Timeout'} else {'Failed'}) $detail
        }
    }
    # A worker killed after its last checkpoint is still not a clean execution.
    if ($owned.Count -gt 0 -and $EndState -ne 'Completed' -and @($owned | Where-Object { $checks[$_].Status -in @('Failed','Timeout','Mismatch') }).Count -eq 0) {
        $detail=if ($TimeoutReason) { $TimeoutReason } else { 'Worker did not complete normally.' }
        Set-Check $owned[-1] $(if ($EndState -eq 'TimedOut') {'Timeout'} else {'Failed'}) $detail
    }
    if ($Role -eq 'DNS') {
        $result.Dns=New-DnsUnavailableSnapshot -Settings $DnsSettings -TimedOut:($EndState -eq 'TimedOut')
        if ($valid -and $EndState -eq 'Completed' -and
            $report.DnsFingerprint -ceq (Get-DnsSettingsFingerprint $DnsSettings) -and
            (Test-DnsSnapshotCoverage $report.Dns $DnsSettings.Domains)) {
            try {
                Set-DnsSnapshotExpiry -Snapshot $report.Dns -Settings $DnsSettings -SchedulerSettings $DashboardSettings
                $result.Dns=$report.Dns
            } catch { Write-Log 'DNS observation timestamps were invalid; no result was accepted.' 'WARN' }
            try { Save-DnsCachedSnapshot -Settings $DnsSettings -Directory $LogDirectory -Snapshot $result.Dns }
            catch { Write-Log 'DNS results could not be cached; checks will run again next time.' 'WARN' }
        }
    }
    if ($Role -eq 'TenantQueue' -and ($EndState -ne 'Completed' -or $checks.TenantQueueQuery.Status -ne 'Passed')) {
        $result.TenantQueue = $null
        if ($EndState -ne 'Completed' -and $checks.TenantQueueQuery.Status -eq 'Passed') {
            $detail=if ($TimeoutReason) { $TimeoutReason } else { 'Queue worker did not complete normally.' }
            Set-Check TenantQueueQuery $(if ($EndState -eq 'TimedOut') {'Timeout'} else {'Failed'}) $detail
        }
        Set-Check TransportPending Skipped 'The one-hour pending query did not complete; pending age is unavailable.'
    }
    if ($valid) {
        foreach ($diag in @($report.Diagnostics)) { if ($diag) { $result.Diagnostics.Add($diag) } }
        $fields=switch ($Role) {
            SMTP { 'SmtpStartedUtc';'SmtpAcceptedUtc';'SmtpFromAddress';'SmtpToAddress' }
            GraphMail { 'ReceivedUtc';'ReceivedInternetMessageId';'GraphMessageId';'GraphVerification';'DeliverySeconds';'GraphVisibleSeconds' }
            IMAP { 'ImapVerification';'ImapVisibleSeconds' }
            Cleanup { 'MailDeleted' }
            Transport { 'Transport' }
            TenantQueue { if ($EndState -eq 'Completed' -and $checks.TenantQueueQuery.Status -eq 'Passed') { 'TenantQueue' } }
            Quarantine { 'Quarantine' }
        }
        if ($fields) { foreach ($key in @($fields)) { $result[$key]=$report[$key] } }
        if ($Role -in @('Calendar','Contacts')) { $result.Lifecycle[$Role]=$report.Lifecycle[$Role] }
    }
    $workerLog=Join-Path $workerDir "$Role.log"
    if ([IO.File]::Exists($workerLog)) {
        # Single continuous-log writer; bounded copy of diagnostics from this worker.
        foreach ($line in [IO.File]::ReadLines($workerLog)) { Add-Content -LiteralPath $logFile -Value $line -Encoding utf8 }
    }
    $result.Workers[$Role]=[ordered]@{State=$EndState;StartedUtc=$State.StartedUtc;FinishedUtc=[datetimeoffset]::UtcNow.ToString('o');DurationSeconds=(Get-Elapsed $State.Clock)}
    Write-Log "Finished $Role worker: $EndState."
}
function Set-UnstartedWorkerChecks([string]$Role,[string]$Status,[string]$Detail) {
    if ($Role -eq 'DNS') {
        $result.Dns=New-DnsUnavailableSnapshot -Settings $DnsSettings -TimedOut:($Status -eq 'Timeout')
        return
    }
    foreach ($key in @(Get-WorkerChecks $Role)) {
        if ($Role -eq 'TenantQueue' -and $key -eq 'TransportPending') {
            Set-Check $key Skipped 'The one-hour pending query did not start; pending age is unavailable.'
        } else { Set-Check $key $Status $Detail }
    }
}
function Invoke-ParallelMonitoring {
    $workerDir=Join-Path $LogDirectory ('.workers-'+$testId)
    if (Test-Path -LiteralPath $workerDir) { throw 'Worker directory already exists.' }
    $null=New-Item -ItemType Directory -Path $workerDir; Set-UnixOutputMode $workerDir '0700'
    $todo=@('SMTP','Calendar','Contacts','GraphMail','IMAP','Cleanup')
    if ($TraceSettings.Enabled) { $todo=@('SMTP','Calendar','Contacts','Transport','TenantQueue','Quarantine','GraphMail','IMAP','Cleanup') }
    if ($DnsSettings.Enabled) {
        $cached=Get-DnsCachedSnapshot -Settings $DnsSettings -Directory $LogDirectory
        if ($cached) {
            Set-DnsSnapshotExpiry -Snapshot $cached -Settings $DnsSettings -SchedulerSettings $DashboardSettings
            $result.Dns=$cached
            Write-Log 'DNS scan is not due; retained its last completed observations.'
        } else { $todo+=@('DNS') }
    }
    $active=@{}; $done=@{}; $cycle=[Diagnostics.Stopwatch]::StartNew()
    # Reserve time for sanitization and publication before the outer watchdog.
    $deadline=[math]::Max(1,$DashboardSettings.MaxRunSeconds-30)
    $coordinatorDeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds($deadline)
    try {
        while ($done.Count -lt $todo.Count) {
            foreach ($role in $todo) {
                if ($done.ContainsKey($role) -or $active.ContainsKey($role)) { continue }
                $deps=@(Get-WorkerDependencies $role)
                if (@($deps | Where-Object { -not $done.ContainsKey($_) }).Count) { continue }
                if ($role -eq 'Cleanup') {
                    Confirm-ImapCorrelation
                    if ($checks.SMTP.Status -ne 'Passed' -or $checks.GraphMail.Status -ne 'Passed') { Set-Check MailCleanup Skipped 'SMTP or Graph verification failed.'; $done[$role]=$true; continue }
                }
                if ($cycle.Elapsed.TotalSeconds -ge $deadline) {
                    Set-UnstartedWorkerChecks $role Timeout 'Global worker budget exhausted before start.'
                    $done[$role]=$true; continue
                }
                try { $active[$role]=Start-ServiceWorker $role $coordinatorDeadlineUtc }
                catch {
                    Write-FailureDiagnostic $role StartWorker $_
                    Set-UnstartedWorkerChecks $role Failed 'Unable to start worker.'
                    $done[$role]=$true
                }
            }
            foreach ($role in @($active.Keys)) {
                $state=$active[$role]; $proc=$state.Process; $end=$null; $timeoutReason=$null
                if ($proc.HasExited) { $end='Completed' }
                elseif ($state.Clock.Elapsed.TotalSeconds -ge $WorkerLimits[$role] -or $cycle.Elapsed.TotalSeconds -ge $deadline) {
                    $end='TimedOut'
                    $limit=if ($cycle.Elapsed.TotalSeconds -ge $deadline) { "coordinator budget (${deadline} s)" } else { "worker limit ($($WorkerLimits[$role]) s)" }
                    $timeoutReason="$role reached the $limit after $([math]::Round($state.Clock.Elapsed.TotalSeconds,1)) s of worker runtime."
                    Write-Log "Terminating timed-out $role worker. $timeoutReason" 'WARN'
                    try { $proc.Kill($true) } catch { if (-not $proc.HasExited) { throw } }
                    if (-not $proc.WaitForExit(3000)) { throw 'Worker termination failed; outer watchdog must recover.' }
                }
                if ($end) { Merge-ServiceWorker $role $state $end $timeoutReason; $proc.Dispose(); $active.Remove($role); $done[$role]=$true }
            }
            if ($done.Count -lt $todo.Count) { Start-Sleep -Milliseconds 150 }
        }
    } finally {
        foreach ($state in @($active.Values)) { try { if (-not $state.Process.HasExited) { $state.Process.Kill($true); $null=$state.Process.WaitForExit(3000) } } catch {} finally { $state.Process.Dispose() } }
    }
    # Successful collection leaves only per-run JSON + continuous log. Aborted
    # coordinator directories are retained for controlled incident recovery.
    Remove-Item -LiteralPath $workerDir -Recurse -Force
}
