#Requires -Version 7.2
<#
.SYNOPSIS
  Run MailFlow Monitor 4.6.0 using a single INI configuration file.
.DESCRIPTION
  Config values and secrets are never echoed. ValidateOnly checks local configuration
  without authenticating, sending email or creating status files.
  See README.md for mailbox scope setup and standard or Cloud-prefixed commands.
  Runtime does not depend on Exchange Online PowerShell or its cmdlet prefix.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.ini'),
    [switch]$ValidateOnly,
    # Internal worker parameter. The supervisor passes only IDs and paths, never secrets.
    [Parameter(DontShow)][guid]$WorkerRunId = [guid]::Empty,
    [Parameter(DontShow)][ValidateSet('Coordinator','SMTP','GraphMail','IMAP','Calendar','Contacts','Transport','TenantQueue','Quarantine','Cleanup','DNS')][string]$WorkerRole = 'Coordinator'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/MonitorConfig.ps1')

# Explicit schema catches typos and prevents accidental interpretation of secrets.
$schema = @{
    SMTP = @('Server','Port','Username','Password','FromAddress','TimeoutSeconds')
    Mailbox = @('Address','ObjectId')
    Entra = @('TenantId','ClientId','Authentication','ClientSecret','CertificateThumbprint')
    Administration = @('ScopeName','SpObjectId')
    Verification = @('ExpectedCalendarSubject','ExpectedContactName','RequireInternetMessageId')
    Monitoring = @('TimeoutSeconds','PollIntervalSeconds','RequestTimeoutSeconds','StaleAfterSeconds','MaxRunSeconds','StartTime','EndTime','IntervalMinutes','TimeZone')
    Statistics = @('Enabled','RetentionDays')
    Trace = @('Enabled','ClientId','Authentication','ClientSecret','CertificateThumbprint','LookbackHours','VisibilityGraceMinutes','StuckAfterMinutes','LateAfterMinutes','MaxPages','MaxDetails','FailureRateWarningPercent','FailureWarningMinCount')
    DNS = @('Enabled','Domains','IntervalMinutes','TimeoutSeconds','MaxConcurrency','MaxRunSeconds')
    Workers = @('SmtpMaxSeconds','GraphMaxSeconds','ImapMaxSeconds','CalendarMaxSeconds','ContactsMaxSeconds','TransportMaxSeconds','TenantQueueMaxSeconds','QuarantineMaxSeconds','CleanupMaxSeconds')
    Output = @('LogDirectory','StatusDirectory','HtmlOutputPath','RefreshSeconds')
}

try {
    $config = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigPath))
    if (-not [IO.File]::Exists($config)) { throw [MonitorConfigurationException]::new('Configuration file not found. Copy and edit the supplied config.ini.') }
    Assert-NoReparsePoint $config
    . (Join-Path $PSScriptRoot 'lib/Branding.ps1')
    . (Join-Path $PSScriptRoot 'lib/TimeZones.ps1')
    . (Join-Path $PSScriptRoot 'lib/DnsMonitoring.ps1')
    $schema.Branding = @((Get-MonitorBranding).Keys)
    $ini = Read-MonitorIni -Path $config -Schema $schema
    $configRoot = [IO.Path]::GetDirectoryName($config)
    $smtpPassword = Get-Setting SMTP Password -Required
    $smtpUser = Get-Setting SMTP Username -Required
    $params = @{
        SmtpServer = Get-Setting SMTP Server -Required
        SmtpPort = Get-Number SMTP Port 587 1 65535
        SmtpCredential = [pscredential]::new($smtpUser,(ConvertTo-SecureString -String $smtpPassword -AsPlainText -Force))
        # Sender is the configured SMTP identity; the configured mailbox is the recipient.
        FromAddress = Get-Address SMTP FromAddress
        ToAddress = Get-Address Mailbox Address
        TenantId = Get-Id Entra TenantId
        ClientId = Get-Id Entra ClientId
        MailboxId = Get-Id Mailbox ObjectId
        RequireInternetMessageId = Get-Flag RequireInternetMessageId $false
        TimeoutSeconds = Get-Number Monitoring TimeoutSeconds 300 10 3600
        PollIntervalSeconds = Get-Number Monitoring PollIntervalSeconds 10 2 300
        RequestTimeoutSeconds = Get-Number Monitoring RequestTimeoutSeconds 20 5 120
        SmtpTimeoutSeconds = Get-Number SMTP TimeoutSeconds 30 1 300
        StaleAfterSeconds = Get-Number Monitoring StaleAfterSeconds 900 60 86400
    }
    if ($ini.ContainsKey('Verification') -and ($ini.Verification.ContainsKey('ExpectedCalendarSubject') -or $ini.Verification.ContainsKey('ExpectedContactName'))) {
        Write-Warning 'Legacy ExpectedCalendarSubject and ExpectedContactName settings are ignored; calendar and contact tests now create, verify and delete synthetic items.'
    }
    $params.ImapMailbox = $params.ToAddress
    Add-AppAuthentication $params Entra ClientSecret CertificateThumbprint
    $traceEnabled = Get-Flag Enabled $false Trace
    $params.TraceSettings = @{
        Enabled=$traceEnabled
        LookbackHours=(Get-Number Trace LookbackHours 48 1 168)
        VisibilityGraceMinutes=(Get-Number Trace VisibilityGraceMinutes 30 5 180)
        StuckAfterMinutes=(Get-Number Trace StuckAfterMinutes 30 5 1440)
        LateAfterMinutes=(Get-Number Trace LateAfterMinutes 5 1 180)
        FailureRateWarningPercent=(Get-Number Trace FailureRateWarningPercent 5 1 100)
        FailureWarningMinCount=(Get-Number Trace FailureWarningMinCount 5 1 1000000)
        MaxPages=(Get-Number Trace MaxPages 5 1 100)
        MaxDetails=(Get-Number Trace MaxDetails 5 0 15)
    }
    if ($traceEnabled) {
        $params.TraceSettings.ClientId = Get-Id Trace ClientId
        if ($params.TraceSettings.ClientId -eq $params.ClientId) { throw [MonitorConfigurationException]::new('Use a separate trace application; do not broaden the mailbox application.') }
        Add-AppAuthentication $params.TraceSettings Trace Secret Thumbprint
    }
    $dnsDomains = [Collections.Generic.List[string]]::new()
    $domainList = Get-Setting DNS Domains
    if ($domainList) {
        foreach ($domain in $domainList.Split(',')) {
            try { $normalized = ConvertTo-DnsMonitoringDomain $domain.Trim() }
            catch { throw [MonitorConfigurationException]::new('[DNS] Domains must contain comma-separated DNS domain names, without URLs, addresses, wildcards or empty entries.') }
            if (-not $dnsDomains.Contains($normalized)) { $dnsDomains.Add($normalized) }
        }
    }
    $params.DnsSettings = @{
        Enabled = Get-Flag Enabled $false DNS
        Domains = $dnsDomains.ToArray()
        IntervalMinutes = Get-Number DNS IntervalMinutes 15 1 1440
        TimeoutSeconds = Get-Number DNS TimeoutSeconds 5 1 30
        MaxConcurrency = Get-Number DNS MaxConcurrency 4 1 16
        MaxRunSeconds = Get-Number DNS MaxRunSeconds 120 10 600
    }
    if (($params.DnsSettings.Enabled -and $dnsDomains.Count -eq 0) -or $dnsDomains.Count -gt 250) {
        throw [MonitorConfigurationException]::new('[DNS] Enable monitoring with between 1 and 250 unique domain names.')
    }
    $params.WorkerLimits = @{
        SMTP=(Get-Number Workers SmtpMaxSeconds 45 10 600)
        GraphMail=(Get-Number Workers GraphMaxSeconds 350 10 7200)
        IMAP=(Get-Number Workers ImapMaxSeconds 350 10 7200)
        Calendar=(Get-Number Workers CalendarMaxSeconds 90 10 600)
        Contacts=(Get-Number Workers ContactsMaxSeconds 90 10 600)
        Transport=(Get-Number Workers TransportMaxSeconds 120 10 600)
        TenantQueue=(Get-Number Workers TenantQueueMaxSeconds 120 10 600)
        Quarantine=(Get-Number Workers QuarantineMaxSeconds 120 10 600)
        Cleanup=(Get-Number Workers CleanupMaxSeconds 60 10 600)
        DNS=$params.DnsSettings.MaxRunSeconds
    }
    if ($params.SmtpPort -eq 465) { throw [MonitorConfigurationException]::new('SMTP port 465 is not supported; configure a STARTTLS endpoint.') }
    if ([uri]::CheckHostName($params.SmtpServer) -eq [UriHostNameType]::Unknown) { throw [MonitorConfigurationException]::new('[SMTP] Server must be a hostname or IP address, not a URL.') }
    $maxRunSeconds = Get-Number Monitoring MaxRunSeconds 540 60 7200
    $startTime = Get-Setting Monitoring StartTime '07:00'
    $endTime = Get-Setting Monitoring EndTime '20:00'
    if ($startTime -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$' -or $endTime -notmatch '^(?:[01][0-9]|2[0-3]):[0-5][0-9]$') { throw [MonitorConfigurationException]::new('Monitoring StartTime and EndTime must be HH:mm.') }
    $startMinute = [int]$startTime.Substring(0,2)*60 + [int]$startTime.Substring(3,2)
    $endMinute = [int]$endTime.Substring(0,2)*60 + [int]$endTime.Substring(3,2)
    $interval = Get-Number Monitoring IntervalMinutes 10 1 1440
    if ($endMinute -le $startMinute -or ($endMinute-$startMinute)%$interval -ne 0) { throw [MonitorConfigurationException]::new('Monitoring window must be within one day, with EndTime on the interval grid.') }
    try { $displayZone = Resolve-MonitorTimeZone (Get-Setting Monitoring TimeZone 'Europe/Stockholm') }
    catch { throw [MonitorConfigurationException]::new('Invalid or unavailable [Monitoring] TimeZone. Use an installed IANA zone such as Europe/Stockholm, or UTC.') }
    $params.DashboardSettings = @{
        StartTime=$startTime; EndTime=$endTime; IntervalMinutes=$interval; TimeZone=$displayZone.Id
        MaxRunSeconds=$maxRunSeconds; StatisticsEnabled=(Get-Flag Enabled $true Statistics)
        RetentionDays=(Get-Number Statistics RetentionDays 30 1 90); RefreshSeconds=(Get-Number Output RefreshSeconds 120 30 3600)
    }
    try { $params.DashboardSettings.Branding = Get-MonitorBranding $ini.Branding }
    catch [ArgumentException] { throw [MonitorConfigurationException]::new($_.Exception.Message) }
    $params.DashboardSettings.TraceEnabled=$traceEnabled
    $params.DashboardSettings.WorkerLimits=$params.WorkerLimits
    if ($maxRunSeconds -le $params.TimeoutSeconds) { throw [MonitorConfigurationException]::new('MaxRunSeconds must exceed the nominal TimeoutSeconds polling window.') }
    if ($params.PollIntervalSeconds -gt $params.TimeoutSeconds) { throw [MonitorConfigurationException]::new('PollIntervalSeconds must not exceed TimeoutSeconds.') }
    if ($params.StaleAfterSeconds -le $params.TimeoutSeconds) { throw [MonitorConfigurationException]::new('StaleAfterSeconds must exceed TimeoutSeconds.') }
    $params.LogDirectory = [IO.Path]::GetFullPath((Get-Setting Output LogDirectory 'log'),$configRoot)
    $htmlSetting = Get-Setting Output HtmlOutputPath
    if ($htmlSetting) {
        $params.HtmlOutputPath = [IO.Path]::GetFullPath($htmlSetting,$configRoot)
        $params.StatusDirectory = [IO.Path]::GetDirectoryName($params.HtmlOutputPath)
    } else {
        $params.StatusDirectory = [IO.Path]::GetFullPath((Get-Setting Output StatusDirectory 'status'),$configRoot)
        $params.HtmlOutputPath = Join-Path $params.StatusDirectory 'index.html'
    }
    if ([IO.Path]::GetExtension($params.HtmlOutputPath) -notin @('.html','.htm') -or [IO.Directory]::Exists($params.HtmlOutputPath)) { throw [MonitorConfigurationException]::new('HtmlOutputPath must name an .html or .htm file, not a directory.') }
    $engine = Join-Path $PSScriptRoot 'lib/Invoke-MailServices.ps1'
    foreach ($path in @($params.LogDirectory,$params.StatusDirectory,$params.HtmlOutputPath,(Join-Path $params.StatusDirectory 'status.json'),(Join-Path $params.StatusDirectory 'stats.json'),(Join-Path $params.StatusDirectory '.monitor.lock'),(Join-Path $params.LogDirectory '.monitor.watchdog.lock'),(Join-Path $params.LogDirectory '.monitor.watchdog.json'),(Join-Path $params.LogDirectory '.monitor.lock'),(Join-Path $params.LogDirectory 'MailFlow-Monitor.log'),$engine)) { Assert-NoReparsePoint $path }
    if ((Test-Within $params.LogDirectory $params.StatusDirectory) -or (Test-Within $params.StatusDirectory $params.LogDirectory) -or (Test-Within $config $params.StatusDirectory) -or (Test-Within $PSScriptRoot $params.StatusDirectory) -or (Test-Within $engine $params.StatusDirectory)) { throw [MonitorConfigurationException]::new('The effective status output directory must not contain config, application files or logs, and must be separate from LogDirectory.') }
    foreach ($directory in @($params.LogDirectory,$params.StatusDirectory)) {
        if ([IO.File]::Exists($directory)) { throw [MonitorConfigurationException]::new('An output directory is an existing file.') }
    }
    foreach ($filePath in @((Join-Path $params.StatusDirectory 'status.json'),(Join-Path $params.StatusDirectory 'stats.json'),(Join-Path $params.StatusDirectory '.monitor.lock'))) {
        if ([IO.Directory]::Exists($filePath)) { throw [MonitorConfigurationException]::new('An output file or lock is an existing directory.') }
    }
    if (-not [IO.File]::Exists($engine) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/sekura.css')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/status-style.css')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/status-template.html')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/StatusPublication.ps1')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/MonitorWatchdog.ps1')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/Statistics.ps1')) -or -not [IO.File]::Exists((Join-Path $PSScriptRoot 'lib/status-script.js'))) { throw [MonitorConfigurationException]::new('Monitoring engine missing from lib directory.') }
    foreach ($file in @('ParallelWorkers.ps1','MessageTrace.ps1','LogRetention.ps1','AppAuthentication.ps1','DnsMonitoring.ps1','DnsResolver.cs','DnsScheduling.ps1')) { if (-not [IO.File]::Exists((Join-Path $PSScriptRoot ('lib/'+$file)))) { throw [MonitorConfigurationException]::new('Runtime library missing.') } }
    $smtpPassword = $null; $smtpUser = $null; $ini.Clear()
} catch {
    # Validation messages are deliberately constructed without values. Unexpected
    # exceptions may contain a raw INI line or path; suppress those details.
    $message = if ($_.Exception -is [MonitorConfigurationException]) { $_.Exception.Message } else { 'Unable to load or validate configuration; inspect file format and permissions.' }
    [Console]::Error.WriteLine("Configuration failed: $message")
    exit 5
}
if ($ValidateOnly) {
    $params.Clear()
    Write-Host 'Configuration valid. No network requests or email submission performed.'
    exit 0
}
try {
    if ($WorkerRunId -ne [guid]::Empty) {
        if ($env:MAILFLOW_WORKER_RUN_ID -ne $WorkerRunId.ToString('D')) { throw 'Internal worker invocation requires its supervisor.' }
        $params.RunId = $WorkerRunId
        $params.WorkerRole = $WorkerRole
        $params.EntryScript = $PSCommandPath
        $params.IniPath = $config
        & $engine @params
        exit $LASTEXITCODE
    }
    if ($WorkerRole -ne 'Coordinator') { throw 'Worker invocation requires a run ID.' }
    . (Join-Path $PSScriptRoot 'lib/StatusPublication.ps1')
    . (Join-Path $PSScriptRoot 'lib/MonitorWatchdog.ps1')
    $code = Invoke-MonitorWatchdog -EntryScript $PSCommandPath -IniPath $config -Settings $params -MaxRunSeconds $maxRunSeconds
    exit $code
} catch {
    [Console]::Error.WriteLine('Monitoring supervisor or engine could not be started or completed. See private logs.')
    exit 5
} finally { $params.Clear() }
