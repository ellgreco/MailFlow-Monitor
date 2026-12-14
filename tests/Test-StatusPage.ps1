#Requires -Version 7.2
<# Offline rendering test. Load the publisher and group helpers only; no network. #>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$lib = Join-Path $root 'lib'
$engine = Join-Path $lib 'StatusPublication.ps1'
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($engine,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'Monitoring engine contains PowerShell parse errors.' }
. $engine
$testId = [guid]::NewGuid().ToString('D')
$StatusDirectory = Join-Path ([IO.Path]::GetTempPath()) ('mailflow-page-' + $testId)
$HtmlOutputPath = Join-Path $StatusDirectory 'custom-status.html'
$StaleAfterSeconds = 900
$DashboardSettings = @{}
$LogDirectory = Join-Path $StatusDirectory 'private-fixture'
$checks = [ordered]@{}
foreach ($name in @('SMTP','GraphAuthentication','GraphMailAccess','GraphMail','IMAPAuthentication','IMAPMail','MailCleanup','CalendarCreate','Calendar','CalendarDelete','ContactCreate','Contacts','ContactDelete')) {
    $checks[$name] = @{Status='Passed';DurationSeconds=0.1;Detail='PRIVATE_FIXTURE_ONLY'}
}
$checks.IMAPMail.Status = 'Timeout'
$checks.IMAPMail.DurationSeconds = 300
$result = [ordered]@{
    Version='4.2.4'; RunState='Completed'; Status='Degraded'; StartedUtc='2026-12-04T09:59:50+00:00'; FinishedUtc='2026-12-04T10:00:00+00:00'; LastSuccessfulUtc='2026-12-04T09:50:00+00:00'
    DeliverySeconds=1.5; GraphVisibleSeconds=2.1; ImapVisibleSeconds=$null
    Groups=@(Get-ServiceGroups); MailboxId='PRIVATE_FIXTURE_ONLY'; ImapMailbox='fixture@example.com'; TestId=$testId; Checks=$checks
}
function Read-PublishedHistory {
    $html = [IO.File]::ReadAllText($HtmlOutputPath)
    $stats = [IO.File]::ReadAllText((Join-Path $StatusDirectory 'stats.json'))
    $block = [regex]::Match($html, '<script type="application/json" id="dashboard-history">([^<]*)</script>')
    if (-not $block.Success -or $block.Groups[1].Value -cne $stats) { throw 'Embedded history differs from stats.json.' }
    if ($stats -match '[<>&]' -or $stats.Contains('PRIVATE_FIXTURE_ONLY') -or $stats.Contains($testId) -or $stats.Contains('fixture@example.com')) { throw 'Unsafe markup or private data in published history.' }
    return ($stats | ConvertFrom-Json -AsHashtable)
}
try {
    $null = New-Item -ItemType Directory -Path $StatusDirectory
    $privateDirectory = Join-Path $StatusDirectory 'private-fixture'
    $publicDirectory = Join-Path $StatusDirectory 'public-fixture'
    Initialize-OutputDirectories -PrivateDirectory $privateDirectory -PublicDirectory $publicDirectory
    if ($IsLinux) {
        function Assert-Mode([string]$Path,[string]$Expected) {
            $actual = & stat -c '%a' -- $Path
            if ($LASTEXITCODE -ne 0 -or $actual -ne $Expected) { throw "Expected mode $Expected, got $actual for $Path" }
        }
        Assert-Mode $publicDirectory '755'
        & chmod -- 0700 $publicDirectory
        Initialize-OutputDirectories -PrivateDirectory $privateDirectory -PublicDirectory $publicDirectory
        Assert-Mode $publicDirectory '700' # existing directories must not be changed
        Write-Atomic (Join-Path $privateDirectory 'private.json') '{}'
        Assert-Mode (Join-Path $privateDirectory 'private.json') '600'
        # Test replacement of old inaccessible/executable files.
        foreach ($path in @($HtmlOutputPath,(Join-Path $StatusDirectory 'status.json'),(Join-Path $StatusDirectory 'stats.json'))) {
            [IO.File]::WriteAllText($path,'old')
            & chmod -- 0700 $path
        }
    }
    Publish-Status -TemplateRoot $lib
    if ($IsLinux) {
        Assert-Mode $HtmlOutputPath '644'
        Assert-Mode (Join-Path $StatusDirectory 'status.json') '644'
        Assert-Mode (Join-Path $StatusDirectory 'stats.json') '644'
    }
    $html = Get-Content -LiteralPath $HtmlOutputPath -Raw
    $public = Get-Content -LiteralPath (Join-Path $StatusDirectory 'status.json') -Raw
    if (-not $html.Contains('A dash marks an unrecorded limit.') -or -not $html.Contains('The trace monitoring state was not recorded.')) { throw 'Missing configuration must not present defaults as recorded thresholds.' }
    if ($html -match '\{\{[A-Z_]+\}\}' -or $html -notmatch '1 of 2 stages passed' -or $html -notmatch '11 of 12 Exchange Online mailbox checks passed') { throw 'Status template fields were not resolved correctly.' }
    if ($html -notmatch 'id="checked" datetime="2026-12-04T10:00:00(?:\.[0-9]+)?(?:Z|\+00:00)"' -or $html -notmatch '2026-12-04 11:00:00 CET' -or $html -notmatch 'data-group=.{1}LocalSMTP' -or $html -notmatch 'data-group=.{1}ExchangeOnline') { throw 'Missing time or service groups.' }
    if ($html -match 'PRIVATE_FIXTURE_ONLY' -or $public -match 'PRIVATE_FIXTURE_ONLY' -or $html.Contains($testId) -or $public.Contains($testId)) { throw 'Private data escaped into public output.' }
    if (Test-Path -LiteralPath (Join-Path $StatusDirectory 'index.html')) { throw 'Custom filename ignored.' }
    if ($html -notmatch '<footer[\s\S]*?<a href="status\.json">status\.json</a>') { throw 'Public JSON footer link is missing.' }
    if ($html -notmatch '<footer[\s\S]*?<a href="stats\.json">stats\.json</a>') { throw 'Statistics footer link is missing.' }
    $history = Read-PublishedHistory
    if ($history.SchemaVersion -ne 1 -or $history.Runs -isnot [array]) { throw 'Incorrect history schema.' }
    $data = $public | ConvertFrom-Json
    if ($data.Groups[1].Status -ne 'Degraded' -or $data.Groups[1].Children[0].Status -ne 'Operational' -or $data.Groups[1].Children[1].Status -ne 'Degraded' -or $data.Checks.MailCleanup.Status -ne 'Passed') { throw 'Unexpected public group rollup.' }
    if ($html -notmatch '2026-12-04 10:50:00 CET' -or $html -notmatch 'http-equiv="refresh" content="120"') { throw 'Incorrect last-success time or refresh interval.' }
    if ((Format-MonitorTime '2026-07-04T10:00:00+00:00' (Resolve-MonitorTimeZone 'Europe/Stockholm')) -ne '2026-07-04 12:00:00 CEST') { throw 'Daylight-saving time conversion failed.' }
    if ($data.DisplayTimeZone -ne 'Europe/Stockholm' -or ([datetimeoffset]$data.FinishedUtc).UtcDateTime -ne ([datetimeoffset]'2026-12-04T10:00:00+00:00').UtcDateTime) { throw 'Machine-readable timestamp changed.' }
    foreach ($asset in @('sekura.css','status-style.css')) {
        if (-not $html.Contains([IO.File]::ReadAllText((Join-Path $lib $asset)))) { throw "Generated HTML must embed $asset." }
    }
    if ($html -notmatch '<title>Mail services status \| MailFlow Monitor</title>') { throw 'Existing configurations should use the default dashboard title.' }
    $runtime=@{
        SmtpTimeoutSeconds=19; TimeoutSeconds=580; PollIntervalSeconds=13; RequestTimeoutSeconds=23; RequireInternetMessageId=$true
        WorkerLimits=@{SMTP=41; GraphMail=301; IMAP=302; Calendar=71; Contacts=72; Cleanup=51; Transport=131; TenantQueue=132; Quarantine=133}
        TraceSettings=@{StuckAfterMinutes=47; FailureWarningMinCount=14; FailureRateWarningPercent=7; MaxDetails=0; LateAfterMinutes=9; VisibilityGraceMinutes=21; MaxPages=6; Secret='PRIVATE_TRACE_CREDENTIAL'}
        ClientSecret='PRIVATE_MAIL_CREDENTIAL'
    }
    $result.TraceEnabled=$false
    Publish-Status -TemplateRoot $lib -RuntimeSettings $runtime
    $customGuide=[IO.File]::ReadAllText($HtmlOutputPath)
    foreach ($expected in @('These values apply to this run.', 'Tenant message tracing is disabled.',
        'pending for 47 minutes or longer', 'at least 14 failed recipient deliveries', 'at least 7%',
        'Samples up to 0 eligible', 'taking 9 minutes or longer', 'grace period of 21 minutes',
        '6 pages per window and 14 requests', 'token with a reported lifetime of at least 626 s',
        'Original SMTP Message-ID matching is required', 'poll for up to 580 s', 'interval of 13 s', 'timeout setting is 23 s',
        'SMTP submission has a 19 s timeout', 'SMTP 41 s, Graph Mail 301 s, IMAP 302 s and mail cleanup 51 s',
        'calendar operations share a 71 s', 'contact operations share a separate 72 s',
        'Transport checks share a 131 s', 'pending scan has a separate 132 s', 'quarantine checks share a 133 s')) {
        if (-not $customGuide.Contains($expected)) { throw "Missing effective threshold or limit: $expected" }
    }
    foreach ($path in @($HtmlOutputPath,(Join-Path $StatusDirectory 'status.json'),(Join-Path $StatusDirectory 'stats.json'))) {
        if ([IO.File]::ReadAllText($path) -match 'PRIVATE_(?:MAIL|TRACE)_CREDENTIAL') { throw 'Runtime credentials leaked while rendering the guide.' }
    }
    $DashboardSettings.Branding = @{
        Name = 'Example & Co'; Description = 'Ops <EU>'; PageTitle = 'Status {{VERSION}}'
        FooterText = 'Mail </script><x-brand-fixture>'; LogoPath = '/assets/mailflow.svg'
        AccentColor = '#2468ac'; DarkHeaderColor = '#134579'
    }
    Publish-Status -TemplateRoot $lib
    $branded = Get-Content -LiteralPath $HtmlOutputPath -Raw
    if (-not $branded.Contains('<title>Status {{VERSION}} | Example &amp; Co</title>') -or
        -not $branded.Contains('Ops &lt;EU&gt;') -or -not $branded.Contains('Mail &lt;/script&gt;&lt;x-brand-fixture&gt;') -or
        $branded.Contains('<x-brand-fixture>') -or -not $branded.Contains('src="/assets/mailflow.svg"')) {
        throw 'Custom branding text, logo, literal placeholders or HTML encoding failed.'
    }
    $style = [regex]::Match($branded, '(?s)<style>(.*?)</style>').Groups[1].Value
    if ($style -notlike '*#2468ac*' -or $style -notlike '*#134579*') { throw 'Configured light and dark colors did not reach the stylesheet.' }
    $DashboardSettings.TimeZone='America/New_York'
    Publish-Status -TemplateRoot $lib
    $newYork=[IO.File]::ReadAllText($HtmlOutputPath)
    $published=Get-Content (Join-Path $StatusDirectory 'status.json') -Raw | ConvertFrom-Json
    if ($published.DisplayTimeZone -ne 'America/New_York' -or $published.Schedule.TimeZone -ne $published.DisplayTimeZone -or
        -not $newYork.Contains('2026-12-04 05:00:00 UTC-05:00') -or -not $newYork.Contains('Times shown in America/New_York.')) { throw 'Published display did not use configured timezone.' }
    if ((Format-MonitorTime '2026-07-04T10:00:00Z' (Resolve-MonitorTimeZone 'America/New_York')) -ne '2026-07-04 06:00:00 UTC-04:00') { throw 'Configured summer offset was lost.' }
    # A new installation with only the current report must retain an array of one.
    $finished = [datetimeoffset]::UtcNow.AddSeconds(-1)
    $result.StartedUtc = $finished.AddSeconds(-10).ToString('o')
    $result.FinishedUtc = $finished.ToString('o')
    $checks.SMTP.Detail = 'PRIVATE_FIXTURE_ONLY </script><i>private & diagnostic</i>'
    Publish-Status -TemplateRoot $lib
    $history = Read-PublishedHistory
    if (-not $history.Enabled -or $history.Runs -isnot [array] -or $history.Runs.Count -ne 1 -or $history.Runs[0].Checks.IMAPMail.Status -ne 'Timeout') {
        throw 'Enabled snapshot lost the current run or changed its checks.'
    }
    $DashboardSettings.StatisticsEnabled = $false
    Publish-Status -TemplateRoot $lib
    $history = Read-PublishedHistory
    if ($history.Enabled -or $history.Runs -isnot [array] -or $history.Runs.Count -ne 0) { throw 'Disabled history was published with runs.' }
    $DashboardSettings = @{}
    $result.RunState='TimedOut'; $result.Status='Failed'
    foreach ($key in $checks.Keys) { $checks[$key].Status='Skipped'; $checks[$key].DurationSeconds=$null }
    $result.Groups=@(Get-ServiceGroups)
    Publish-Status -TemplateRoot $lib
    $failureHtml=Get-Content -LiteralPath $HtmlOutputPath -Raw
    if ($failureHtml -notmatch 'Execution deadline exceeded' -or $failureHtml -notmatch '0 of 2 stages passed' -or $failureHtml -notmatch '0 of 12 Exchange Online mailbox checks passed') { throw 'Missing watchdog failure status.' }
    Write-Host 'Offline status publication checks passed.' 
} finally { Remove-Item -LiteralPath $StatusDirectory -Recurse -Force -ErrorAction SilentlyContinue }
