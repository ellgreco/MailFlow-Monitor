#Requires -Version 7.2
# Offline DNS publication, privacy, freshness and mail-status isolation checks.
$ErrorActionPreference='Stop'
$lib=Join-Path $PSScriptRoot '../lib'
. (Join-Path $lib 'StatusPublication.ps1')
function Assert($Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function New-DnsFixtureCheck([string]$Code,[string]$Status='Passed') {
    @{Status=$Status;Code=$Code;Detail='PRIVATE_DNS_DIAGNOSTIC';DurationSeconds=0.125;CheckedUtc=$fixtureTime.AddSeconds(-10).ToString('o');Secret='PRIVATE_DNS_CREDENTIAL'}
}
function New-DnsFixtureDomain([string]$Domain='example.org') {
    @{
        Domain=$Domain;Status='Operational';CheckedUtc=$fixtureTime.AddSeconds(-10).ToString('o')
        Checks=@{MX=(New-DnsFixtureCheck MxValid);SPF=(New-DnsFixtureCheck SpfValid);DMARC=(New-DnsFixtureCheck DmarcValid)}
        Records=@(
            @{Type='MX';Name=$Domain;Value='10 mx.example.org.';Server='PRIVATE_DNS_RESOLVER'}
            @{Type='SPF';Name=$Domain;Value='v=spf1 ip4:192.0.2.0/24 -all'}
            @{Type='DMARC';Name=('_dmarc.'+$Domain);Value='v=DMARC1; p=reject; rua=mailto:reports@example.org'}
        )
        Settings=@{ExpectedMx='PRIVATE_DNS_EXPECTATION'}
    }
}
function New-DnsFixture {
    @{
        Enabled=$true;Status='Operational';CheckedUtc=$fixtureTime.AddSeconds(-20).ToString('o')
        FinishedUtc=$fixtureTime.AddSeconds(-10).ToString('o');ExpiresUtc=$fixtureTime.AddMinutes(15).ToString('o')
        Domains=@((New-DnsFixtureDomain));Resolver='PRIVATE_DNS_RESOLVER'
        Configuration=@{IntervalMinutes=731;Secret='PRIVATE_DNS_CREDENTIAL'};Error='PRIVATE_DNS_EXCEPTION'
    }
}
$fixtureTime=[datetimeoffset]'2026-12-04T20:43:00Z'
$zone=Resolve-MonitorTimeZone 'Europe/Stockholm'
$source=New-DnsFixture
$public=ConvertTo-PublicDnsSnapshot $source
Assert ($public.Enabled -and $public.Status -eq 'Operational' -and $public.Domains.Count -eq 1) 'A complete DNS snapshot was lost.'
Assert ($public.Domains[0].Checks.MX.Code -eq 'MxValid' -and $public.Domains[0].Checks.SPF.Status -eq 'Passed' -and
    $public.Domains[0].Records.Count -eq 3 -and $public.Domains[0].Checks.MX.Detail -eq 'MX records and target addresses were validated.') 'DNS checks or observed records were not preserved.'
$json=$public|ConvertTo-Json -Depth 10 -Compress -EscapeHandling EscapeHtml
Assert ($json -notmatch 'PRIVATE_DNS|ExpectedMx|IntervalMinutes|Configuration|Secret|Resolver|"Error"') 'Private DNS diagnostics or configuration escaped the allowlist.'
Assert (($public.Keys -join ',') -eq 'Enabled,Status,CheckedUtc,FinishedUtc,ExpiresUtc,Domains') 'Public DNS snapshot fields changed unexpectedly.'
Assert (($public.Domains[0].Checks.MX.Keys -join ',') -eq 'Status,Code,Detail,DurationSeconds,CheckedUtc') 'Unexpected public DNS check fields.'
Assert (($public.Domains[0].Records[0].Keys -join ',') -eq 'Type,Name,Value') 'Unexpected public DNS record fields.'

$html=Get-DnsStatusHtml $public $zone $fixtureTime
Assert ($html -match 'data-dns-group=' -and $html -notmatch '\bdata-(group|metric|check)=' -and
    $html.Contains('TXT (SPF)') -and $html.Contains('TXT (DMARC)') -and $html.Contains('21:42:50 CET') -and
    $html.Contains('DNS results are current.')) 'DNS rendering lost the existing group layout, labels or independent timestamp.'
Assert ($html -notmatch 'PRIVATE_DNS|<(form|input|select|textarea)\b|config\.ini|configuration example|mockup|illustrative') 'DNS rendering exposed configuration or mockup content.'

# DNS freshness follows observation expiry, including exact expiry and UTC offsets.
Assert ((Get-DnsDisplayState $public $fixtureTime.AddMinutes(15).AddTicks(-1)).State -eq 'current') 'DNS expired before its observation deadline.'
Assert ((Get-DnsDisplayState $public $fixtureTime.AddMinutes(15)).State -eq 'stale') 'DNS did not become stale at its deadline.'
$source.ExpiresUtc='2026-12-04T21:58:00+01:00'
Assert ((Get-DnsDisplayState (ConvertTo-PublicDnsSnapshot $source) $fixtureTime.AddMinutes(15)).State -eq 'stale') 'DNS expiry depends on the timestamp display offset.'
$staleHtml=Get-DnsStatusHtml $public $zone $fixtureTime.AddMinutes(15)
Assert ($staleHtml.Contains('Unknown / stale') -and $staleHtml.Contains('Showing last observed results.') -and $staleHtml.Contains('10 mx.example.org.')) 'A stale assessment lost its unavailable state or last observed records.'
foreach ($key in @('CheckedUtc','FinishedUtc','ExpiresUtc')) {
    $source=New-DnsFixture;$source[$key]='not-a-timestamp'
    Assert ((Get-DnsDisplayState (ConvertTo-PublicDnsSnapshot $source) $fixtureTime).Status -eq 'Unknown') 'Malformed DNS timing was treated as current.'
}
$source=New-DnsFixture;$source.FinishedUtc=$fixtureTime.AddMinutes(2).ToString('o')
Assert ((Get-DnsDisplayState (ConvertTo-PublicDnsSnapshot $source) $fixtureTime).Status -eq 'Unknown') 'A future DNS observation was treated as current.'
foreach ($source in @($null,@{Enabled=$false;Domains=@((New-DnsFixtureDomain));Configuration='PRIVATE_DNS_CONFIGURATION'})) {
    $disabled=ConvertTo-PublicDnsSnapshot $source
    Assert (-not $disabled.Enabled -and $disabled.Status -eq 'Disabled' -and $disabled.Domains.Count -eq 0) 'Disabled DNS retained domains or a live state.'
    $disabledHtml=Get-DnsStatusHtml $disabled $zone $fixtureTime
    Assert ($disabledHtml.Contains('DNS monitoring is disabled.') -and $disabledHtml -notmatch 'PRIVATE_DNS|data-dns-group=|config\.ini|enable.*config') 'Disabled DNS exposed configuration or instructions.'
}

# Domain validation, record bounds and unknown outcomes never produce a healthy partial export.
$source=New-DnsFixture;$source.Domains[0].Domain='EXAMPLE.ORG.'
$normalized=ConvertTo-PublicDnsSnapshot $source
Assert ($normalized.Domains[0].Domain -ceq 'example.org') 'DNS domain normalization changed.'
$source=New-DnsFixture;$source.Domains+=New-DnsFixtureDomain 'EXAMPLE.ORG.'
$duplicate=ConvertTo-PublicDnsSnapshot $source
Assert ($duplicate.Status -eq 'Unknown' -and $duplicate.Domains.Count -eq 1) 'Duplicate domain outcomes were silently counted twice.'
$source=New-DnsFixture;$source.Domains[0].Domain='<img src=x onerror=alert(1)>'
$invalid=ConvertTo-PublicDnsSnapshot $source
Assert ($invalid.Status -eq 'Unknown' -and $invalid.Domains.Count -eq 0) 'Unsafe domain input was published.'
$source=New-DnsFixture;$source.Domains[0].Checks.MX.Code='PRIVATE_DNS_UNRECOGNIZED'
$source.Domains[0].Checks.SPF.DurationSeconds=[double]::NaN
$unknown=ConvertTo-PublicDnsSnapshot $source
Assert ($unknown.Domains[0].Status -eq 'Unknown' -and $unknown.Domains[0].Checks.MX.Status -eq 'Unknown' -and
    $unknown.Domains[0].Checks.MX.Code -eq 'DnsUnavailable' -and $null -eq $unknown.Domains[0].Checks.SPF.DurationSeconds) 'Unrecognized DNS diagnostics or invalid durations became public measurements.'
foreach ($case in @(@{Code='WorkerTimeout';Status='Timeout'},@{Code='WorkerUnavailable';Status='Unknown'},@{Code='DnsConfigurationInvalid';Status='Unknown'})) {
    $source=New-DnsFixture;$source.Status='Unknown';$source.Domains[0].Status='Unknown'
    foreach ($kind in @('MX','SPF','DMARC')) { $source.Domains[0].Checks[$kind]=New-DnsFixtureCheck $case.Code $case.Status }
    $unavailable=ConvertTo-PublicDnsSnapshot $source
    Assert ($unavailable.Status -eq 'Unknown' -and $unavailable.Domains[0].Checks.MX.Code -eq $case.Code -and
        $unavailable.Domains[0].Checks.MX.Detail -notmatch 'PRIVATE_DNS') 'A worker failure lost its safe DNS outcome.'
}
$source=New-DnsFixture;$source.Domains[0].Records=@(1..65|ForEach-Object {@{Type='MX';Name='example.org';Value='10 mx.example.org.'}})
$overLimit=ConvertTo-PublicDnsSnapshot $source
Assert ($overLimit.Status -eq 'Unknown' -and $overLimit.Domains[0].Records.Count -eq 0) 'A partial oversized DNS record set was published as healthy.'
$source=New-DnsFixture;$source.Domains[0].Records[1].Value='v=spf1 '+('x'*4090)
$overLimit=ConvertTo-PublicDnsSnapshot $source
Assert ($overLimit.Status -eq 'Unknown' -and @($overLimit.Domains[0].Records|Where-Object Type -eq 'SPF').Count -eq 0) 'An oversized DNS value was truncated or accepted.'
foreach ($record in @(
    @{Type='TXT';Name='example.org';Value='PRIVATE_DNS_VERIFICATION_TOKEN'}
    @{Type='DMARC';Name='_dmarc.unrelated.example.net';Value='v=DMARC1; p=reject'}
    @{Type='MX';Name='example.org';Value="10 mx.example.org.`nPRIVATE_DNS_CONTROL"}
)) {
    $source=New-DnsFixture;$source.Domains[0].Records=@($record)
    $invalid=ConvertTo-PublicDnsSnapshot $source
    Assert ($invalid.Status -eq 'Unknown' -and $invalid.Domains[0].Records.Count -eq 0) 'Unrelated TXT, unrelated policy or control characters escaped into DNS records.'
}
$source=New-DnsFixture;$source.Domains=@((New-DnsFixtureDomain 'alerts.example.org'))
$source.Domains[0].Checks.DMARC=New-DnsFixtureCheck DmarcInherited
$source.Domains[0].Records[2].Name='_dmarc.example.org'
Assert ((ConvertTo-PublicDnsSnapshot $source).Domains[0].Records.Count -eq 3) 'An observed parent-domain DMARC policy was discarded.'
$source=New-DnsFixture;$source.Domains[0].Records[2].Value="v `t= `tDMARC1; p=none"
$whitespace=ConvertTo-PublicDnsSnapshot $source
Assert ($whitespace.Status -eq 'Operational' -and $whitespace.Domains[0].Records[2].Value -ceq $source.Domains[0].Records[2].Value) 'Valid DMARC whitespace was rejected or changed.'
$source=New-DnsFixture;$source.Domains=@(for ($i=0;$i -lt 250;$i++) {New-DnsFixtureDomain ('domain-'+$i+'.example.org')})
$many=ConvertTo-PublicDnsSnapshot $source
Assert ($many.Status -eq 'Operational' -and $many.Domains.Count -eq 250) 'The supported domain count was truncated.'
$source.Domains+=New-DnsFixtureDomain 'one-too-many.example.org'
$many=ConvertTo-PublicDnsSnapshot $source
Assert ($many.Status -eq 'Unknown' -and $many.Domains.Count -eq 0) 'An unsupported domain count produced a healthy partial snapshot.'

# Record text is evidence, never markup. The same sanitized snapshot reaches JSON and HTML.
$fixtureTime=[datetimeoffset]::UtcNow
$source=New-DnsFixture
$source.Status='Degraded';$source.Domains[0].Status='Degraded';$source.Domains[0].Checks.SPF=New-DnsFixtureCheck SpfSyntax Failed
$payload='v=spf1 exp=</code></td></tr><script>DNS_MARKUP_FIXTURE</script> -all'
$source.Domains[0].Records[1].Value=$payload
$public=ConvertTo-PublicDnsSnapshot $source
$encoded=Get-DnsStatusHtml $public $zone $fixtureTime
Assert ($public.Domains[0].Records[1].Value -ceq $payload -and $encoded -notmatch '<script>DNS_MARKUP_FIXTURE' -and
    $encoded.Contains('&lt;script&gt;DNS_MARKUP_FIXTURE&lt;/script&gt;')) 'Observed DNS text was dropped or interpreted as HTML.'
$testId=[guid]::NewGuid().ToString('D')
$StatusDirectory=Join-Path ([IO.Path]::GetTempPath()) ('mailflow-dns-status-'+$testId)
$LogDirectory=Join-Path $StatusDirectory 'private';$HtmlOutputPath=Join-Path $StatusDirectory 'index.html'
$DashboardSettings=@{};$StaleAfterSeconds=900
$checks=[ordered]@{}
foreach ($name in @(Get-ServiceStatusCheckNames)) { $checks[$name]=@{Status='Passed';DurationSeconds=0.1;CheckedUtc=$fixtureTime.ToString('o')} }
$result=@{Version='4.5.0';RunState='Completed';Status='Operational';StartedUtc=$fixtureTime.AddSeconds(-40).ToString('o');FinishedUtc=$fixtureTime.ToString('o');LastSuccessfulUtc=$fixtureTime.ToString('o');Checks=$checks;Groups=@(Get-ServiceGroups);TraceEnabled=$false;Dns=$null}
try {
    $null=New-Item -ItemType Directory -Path $StatusDirectory
    $null=New-Item -ItemType Directory -Path $LogDirectory
    Publish-Status -TemplateRoot $lib
    $before=Get-Content -LiteralPath (Join-Path $StatusDirectory 'status.json') -Raw|ConvertFrom-Json
    $beforeHistory=Get-Content -LiteralPath (Join-Path $StatusDirectory 'stats.json') -Raw|ConvertFrom-Json
    $result.Dns=$source
    Publish-Status -TemplateRoot $lib -RuntimeSettings @{DnsSettings=@{Resolver='PRIVATE_DNS_RESOLVER';ExpectedMx='PRIVATE_DNS_EXPECTATION';Secret='PRIVATE_DNS_CREDENTIAL';IntervalMinutes=731}}
    $html=[IO.File]::ReadAllText($HtmlOutputPath)
    $published=Get-Content -LiteralPath (Join-Path $StatusDirectory 'status.json') -Raw|ConvertFrom-Json
    $history=Get-Content -LiteralPath (Join-Path $StatusDirectory 'stats.json') -Raw|ConvertFrom-Json
    $block=[regex]::Match($html,'<script type="application/json" id="dns-latest">([^<]*)</script>')
    Assert $block.Success 'The DNS payload was not safely embedded.'
    $embedded=$block.Groups[1].Value|ConvertFrom-Json
    Assert (($published.Dns|ConvertTo-Json -Depth 10 -Compress) -ceq ($embedded|ConvertTo-Json -Depth 10 -Compress)) 'HTML and JSON used different DNS snapshots.'
    foreach ($file in @($HtmlOutputPath,(Join-Path $StatusDirectory 'status.json'),(Join-Path $StatusDirectory 'stats.json'))) {
        $text=[IO.File]::ReadAllText($file)
        Assert ($text -notmatch 'PRIVATE_DNS|<script>DNS_MARKUP_FIXTURE') 'Unsafe DNS data escaped into a public file.'
    }
    Assert ($published.Dns.Status -eq 'Degraded' -and $published.EndToEnd.Status -eq 'Operational' -and $published.ExchangeServices.Status -eq 'Operational' -and
        ($published.Checks|ConvertTo-Json -Depth 10 -Compress) -ceq ($before.Checks|ConvertTo-Json -Depth 10 -Compress) -and
        ($published.Groups|ConvertTo-Json -Depth 10 -Compress) -ceq ($before.Groups|ConvertTo-Json -Depth 10 -Compress) -and
        ($history.Runs|ConvertTo-Json -Depth 10 -Compress) -ceq ($beforeHistory.Runs|ConvertTo-Json -Depth 10 -Compress)) 'DNS health changed mail checks, service groups or retained mail history.'
    $panel=[regex]::Match($html,'<section class="checks-panel" id="dns-monitoring"[^>]*>([\s\S]*?)</section>').Groups[1].Value
    Assert ($panel -match 'data-dns-group=' -and $panel -notmatch '\bdata-(group|metric|check)=|<(form|input|select|textarea)\b|config\.ini|configuration example|mockup') 'The DNS panel violated isolation or displayed configuration.'
    Write-Host 'DNS publication allowlists, observed-record escaping, independent freshness, 250 domains and mail-status isolation passed.'
} finally {
    if ([IO.Directory]::Exists($StatusDirectory)) { [IO.Directory]::Delete($StatusDirectory,$true) }
}
