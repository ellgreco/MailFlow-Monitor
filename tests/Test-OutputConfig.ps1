#Requires -Version 7.2
<# Offline INI validation checks. ValidateOnly never authenticates or sends mail. #>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$wrapper = Join-Path $root 'Test-MailServices.ps1'
$pwsh = (Get-Process -Id $PID).Path
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mailflow-config-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
try {
    $ini = Join-Path $temp 'config.ini'
    $template = @'
[SMTP]
Server=smtp.example.com
Port=587
Username=fixture
Password=fixture-not-a-secret
FromAddress=sender@example.com
[Mailbox]
Address=monitor@example.com
ObjectId=11111111-1111-1111-1111-111111111111
[Entra]
TenantId=22222222-2222-2222-2222-222222222222
ClientId=33333333-3333-3333-3333-333333333333
Authentication=ClientSecret
ClientSecret=fixture-not-a-secret
[Output]
LogDirectory=private-log
'@
    function Assert-Validation([string]$OutputSettings,[int]$Expected,[string]$Label) {
        [IO.File]::WriteAllText($ini,($template + "`n" + $OutputSettings + "`n"))
        # Do not let a deliberately failing subprocess stop this test harness.
        $PSNativeCommandUseErrorActionPreference = $false
        $messages = & $pwsh -NoProfile -NonInteractive -File $wrapper -ConfigPath $ini -ValidateOnly 2>&1
        if ($LASTEXITCODE -ne $Expected) { throw "$Label : expected exit $Expected, received $LASTEXITCODE. $messages" }
        if ([IO.Directory]::Exists((Join-Path $temp 'private-log'))) { throw 'ValidateOnly created output directories.' }
    }
    Assert-Validation 'StatusDirectory=public' 0 'Legacy config without HtmlOutputPath'
    Assert-Validation "StatusDirectory=public`nHtmlOutputPath=" 0 'Blank override'
    Assert-Validation 'HtmlOutputPath=public/monitor.html' 0 'Relative HTML filename'
    $absolute = Join-Path $temp 'web/status.htm'
    Assert-Validation "HtmlOutputPath=$absolute" 0 'Absolute HTML filename'
    Assert-Validation "StatusDirectory=private-log`nHtmlOutputPath=public/status.html" 0 'HTML override selects effective publication directory'
    Assert-Validation 'HtmlOutputPath=public/status.json' 5 'Non-HTML output rejected'
    Assert-Validation 'HtmlOutputPath=private-log/status.html' 5 'Private log publication rejected'
    Assert-Validation 'HtmlOutputPath=index.html' 5 'Publication directory containing config rejected'
    $null = New-Item -ItemType Directory -Path (Join-Path $temp 'public/existing.html') -Force
    Assert-Validation 'HtmlOutputPath=public/existing.html' 5 'Existing directory is not an HTML file'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nMaxRunSeconds=540" 0 'Explicit watchdog timeout'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nMaxRunSeconds=300" 5 'Hard deadline must exceed polling window'
    Assert-Validation "StatusDirectory=public`nRefreshSeconds=120`n[Statistics]`nEnabled=true`nRetentionDays=30`n[Monitoring]`nStartTime=07:00`nEndTime=20:00`nIntervalMinutes=10`nTimeZone=Europe/Stockholm" 0 'Dashboard configuration'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nStartTime=20:00`nEndTime=07:00" 5 'Overnight schedule rejected'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nEndTime=20:05" 5 'Misaligned schedule rejected'
    Assert-Validation "StatusDirectory=public`n[Statistics]`nRetentionDays=0" 5 'Invalid retention rejected'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nTimeZone=UTC" 0 'UTC configuration'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nTimeZone=America/New_York" 0 'Non-European IANA timezone'
    Assert-Validation "StatusDirectory=public`n[Monitoring]`nTimeZone=Bogus/Example" 5 'Invalid timezone rejected'
    Assert-Validation "StatusDirectory=public`n[Trace]`nEnabled=false`nClientId=REPLACE_ME" 0 'Disabled trace needs no credentials'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=false`nDomains=" 0 'Disabled DNS accepts no domain list'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com, Example.COM.,example.org`nIntervalMinutes=15`nTimeoutSeconds=5`nMaxConcurrency=4`nMaxRunSeconds=120" 0 'Independent multi-domain DNS configuration'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=" 5 'Enabled DNS needs domains'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com,,example.org" 5 'Empty DNS list entries rejected'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=https://example.com" 5 'DNS URLs rejected'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=192.0.2.1" 5 'DNS address literals rejected'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com`nMaxConcurrency=0" 5 'DNS concurrency must be bounded'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com`nTimeoutSeconds=31" 5 'DNS query timeout bounded'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com`nIntervalMinutes=0" 5 'DNS interval must be positive'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com`nMaxRunSeconds=601" 5 'DNS worker deadline bounded'
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=example.com`nDisplayConfiguration=true" 5 'No dashboard configuration switch'
    $manyDomains = (1..251 | ForEach-Object { "d$_.example.com" }) -join ','
    Assert-Validation "StatusDirectory=public`n[DNS]`nEnabled=true`nDomains=$manyDomains" 5 'DNS domain count bounded'
    Assert-Validation "StatusDirectory=public`n[Trace]`nEnabled=true`nClientId=33333333-3333-3333-3333-333333333333`nClientSecret=fixture-secret" 5 'Trace app cannot reuse mailbox app'
    Assert-Validation "StatusDirectory=public`n[Trace]`nEnabled=true`nClientId=44444444-4444-4444-4444-444444444444`nAuthentication=ClientSecret`nClientSecret=fixture-secret`n[Workers]`nImapMaxSeconds=350" 0 'Independent trace app and worker limit'
    Assert-Validation "StatusDirectory=public`n[Trace]`nStuckAfterMinutes=60" 0 'Queue age can equal the scan window'
    Assert-Validation "StatusDirectory=public`n[Trace]`nStuckAfterMinutes=61" 5 'Queue age cannot exceed the scan window'
    Assert-Validation "StatusDirectory=public`n[Branding]`nName=Example & Co`nPageTitle=Mail status`nLogoPath=/assets/mailflow.svg`nAccentColor=#3762ad`nDarkHeaderColor=#1A2B3C" 0 'Organization branding'
    Assert-Validation "StatusDirectory=public`n[Branding]`nAccentColor=#3762ad} body {display:none}" 5 'Invalid theme color rejected'
    Assert-Validation "StatusDirectory=public`n[Branding]`nLogoPath=//assets.example.com/logo.svg" 5 'External logo rejected'
    Write-Host 'Offline output configuration checks passed.'  
} finally { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue }
