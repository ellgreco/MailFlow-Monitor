#Requires -Version 7.2
# The diagnostic runs against in-process Entra and Graph fixtures, never a tenant.
$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mailflow-trace-diagnostic-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory((Join-Path $temp 'private-log'))
$fixtureTenant = '11111111-1111-4111-8111-111111111111'
$fixtureMailboxApp = '22222222-2222-4222-8222-222222222222'
$fixtureTraceApp = '33333333-3333-4333-8333-333333333333'
$fixtureMailboxId = '44444444-4444-4444-8444-444444444444'
$fixtureProbe = [guid]::NewGuid().ToString('D')
$fixtureTrace = [guid]::NewGuid().ToString('D')
$fixtureGraphRequest = [guid]::NewGuid().ToString('D')
$fixtureFrom = 'probe-sender@example.invalid'
$fixtureTo = 'probe-recipient@example.invalid'
$fixtureSecret = 'synthetic=trace;credential'
$fixtureMessageId = '<fixture@example.invalid>'
$fixtureTime = [datetimeoffset]::UtcNow.AddMinutes(-60)
function ConvertTo-TestSegment([hashtable]$Data) {
    $json = $Data | ConvertTo-Json -Compress
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('=').Replace('+','-').Replace('/','_')
}
$fixtureToken = (ConvertTo-TestSegment @{alg='RS256'}) + '.' + (ConvertTo-TestSegment @{
    tid=$fixtureTenant; appid=$fixtureTraceApp; aud='00000003-0000-0000-c000-000000000000'
    roles=@('ExchangeMessageTrace.Read.All'); exp=[datetimeoffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
}) + '.syntheticsignature'
$configFile = Join-Path $temp 'config.ini'
$configText = @"
[Entra]
TenantId=$fixtureTenant
ClientId=$fixtureMailboxApp
[Trace]
Enabled=true
ClientId=$fixtureTraceApp
Authentication=ClientSecret
ClientSecret=$fixtureSecret
[Mailbox]
Address=$fixtureTo
ObjectId=$fixtureMailboxId
[SMTP]
FromAddress=$fixtureFrom
[Output]
LogDirectory=private-log
"@
[IO.File]::WriteAllText($configFile, $configText)
# All outbound operations must pass these doubles. Track one token and every GET.
function Invoke-RestMethod {
    param($Method, [uri]$Uri, $Body, $ContentType, $TimeoutSec, $MaximumRedirection)
    $traceTestLog.Add('Token')
    if ($Method -ne 'POST' -or $Uri.AbsoluteUri -cne "https://login.microsoftonline.com/$fixtureTenant/oauth2/v2.0/token" -or
        $Body.client_id -ne $fixtureTraceApp -or $Body.client_secret -cne $fixtureSecret -or
        $Body.scope -ne 'https://graph.microsoft.com/.default' -or $Body.grant_type -ne 'client_credentials') {
        $traceTestIssues.Add('Unexpected token URL, credentials or OAuth parameters.')
    }
    if ($traceTestCase -eq 'TokenDenied') {
        $failure = [Management.Automation.ErrorRecord]::new([Exception]::new('Private token-service exception'), 'FixtureError', 'SecurityError', $null)
        $errorBody = @{
            error='invalid_client'; error_codes=@(7000215, '70002,70003', '700 21', '700016'); correlation_id=$fixtureGraphRequest
            error_description="Private token-service message $fixtureSecret $([uri]::EscapeDataString($fixtureSecret))"
        }
        $failure.ErrorDetails = [Management.Automation.ErrorDetails]::new(($errorBody | ConvertTo-Json -Compress))
        throw $failure
    }
    if ($traceTestCase -eq 'EmptyToken') { return @{expires_in=3600} }
    return @{ access_token = $fixtureToken; expires_in = 3600 }
}
function Invoke-WebRequest {
    param($Method, [uri]$Uri, $Headers, $TimeoutSec, $MaximumRedirection, [switch]$SkipHttpErrorCheck)
    $listPath = '/v1.0/admin/exchange/tracing/messageTraces'
    $operation = if ($Uri.AbsolutePath -ceq $listPath) { 'List' } else { 'Details' }
    $traceTestLog.Add($operation)
    if ($Method -ne 'GET' -or $Uri.Scheme -ne 'https' -or $Uri.Host -ne 'graph.microsoft.com' -or
        $Headers.Authorization -cne "Bearer $fixtureToken" -or $MaximumRedirection -ne 0 -or $TimeoutSec -le 0) {
        $traceTestIssues.Add('Unexpected outbound Graph request.')
    }
    if ($operation -eq 'List') {
        $query = [uri]::UnescapeDataString($Uri.Query)
        $year=[datetimeoffset]::UtcNow.Year
        if ($query -notmatch "receivedDateTime le ($year|$($year-1))-") { $traceTestIssues.Add('Trace diagnostic used the local calendar.') }
        foreach ($required in @($fixtureFrom,$fixtureTo,'SMTP-MAILFLOW-TEST')) {
            if (-not $query.Contains($required)) { $traceTestIssues.Add('Missing narrow trace filter.') }
        }
        # An unrelated result must never become a follow-up detail request.
        $unrelated = @{id=[guid]::NewGuid().ToString(); subject='Unrelated private subject'; senderAddress=$fixtureFrom; recipientAddress=$fixtureTo}
        $valid = @{id=$fixtureTrace; subject="SMTP-MAILFLOW-TEST $fixtureProbe"; messageId=$fixtureMessageId; senderAddress=$fixtureFrom; recipientAddress=$fixtureTo; receivedDateTime=$fixtureTime.ToString('o'); status='delivered'}
        $otherRecipient = $valid.Clone()
        $otherRecipient.recipientAddress = 'other@example.invalid'
        $otherRecipient.id = [guid]::NewGuid().ToString()
        $wrongPrefix = $valid.Clone()
        $wrongPrefix.subject = "smtp-mailflow-test $fixtureProbe"
        $wrongPrefix.id = [guid]::NewGuid().ToString()
        $data = @{value=@($unrelated,$otherRecipient,$wrongPrefix,$valid)}
    } else {
        $targetPath = [uri]::UnescapeDataString($Uri.AbsolutePath)
        if ($targetPath -cne "$listPath/$fixtureTrace/getDetailsByRecipient(recipientAddress='$fixtureTo')") {
            $traceTestIssues.Add('Details did not use the returned synthetic trace ID and recipient.')
        }
        $data = @{value=@(@{event='Deliver'; description='Private sample event text'})}
    }
    $http = 200
    $responseHeaders = @{'request-id'=@($fixtureGraphRequest); 'Date'=@([datetimeoffset]::UtcNow.ToString('r'))}
    if ($traceTestCase -eq 'Empty') { $data = @{value=@()} }
    if ($traceTestCase -eq 'InvalidJson') { return @{StatusCode=200;Headers=$responseHeaders;Content='{broken fixture'} }
    if (($traceTestCase -eq 'Intermittent' -and $traceTestLog.Count -eq 2) -or
        ($traceTestCase -eq 'ListDenied' -and $operation -eq 'List') -or
        ($traceTestCase -eq 'DetailsDenied' -and $operation -eq 'Details')) { $http=403 }
    if ($traceTestCase -eq 'Throttled') { $http=429; $responseHeaders['Retry-After']=@('60') }
    if ($http -ge 400) {
        $code = if ($http -eq 429) {'TooManyRequests'} else {'Forbidden'}
        $data = @{error=@{code=$code;message="Private service error fixture $fixtureToken $fixtureSecret $([uri]::EscapeDataString($fixtureSecret))";innerError=@{code='TracePolicy';'request-id'=$fixtureGraphRequest}}}
    }
    return [pscustomobject]@{StatusCode=$http; Headers=$responseHeaders; Content=($data | ConvertTo-Json -Depth 7 -Compress)}
}

function Test-DiagnosticCase([string]$Case, [string]$Calls, [int]$ExpectedExit, [int]$Attempts=1, [switch]$ShowMessage) {
    $traceTestCase = $Case
    $traceTestLog = [Collections.Generic.List[string]]::new()
    $traceTestIssues = [Collections.Generic.List[string]]::new()
    $reportDir = Join-Path $temp 'private-log/message-trace-debug'
    $oldNames = @(if ([IO.Directory]::Exists($reportDir)) { (Get-ChildItem -LiteralPath $reportDir -File).Name })
    $console = (& (Join-Path $project 'Test-MessageTraceApi.ps1') -ConfigPath $configFile -Attempts $Attempts -ShowServiceMessage:$ShowMessage *>&1 | Out-String)
    if ($traceTestIssues.Count) { throw "$Case reported a request mismatch: $($traceTestIssues -join ' ')" }
    if ($LASTEXITCODE -ne $ExpectedExit -or ($traceTestLog -join ',') -ne $Calls) {
        throw "$Case returned exit $LASTEXITCODE with calls '$($traceTestLog -join ',')'; expected exit $ExpectedExit with '$Calls'."
    }
    $newReports = @(Get-ChildItem -LiteralPath $reportDir -File -Filter 'trace-*.json' | Where-Object Name -notin $oldNames)
    if ($newReports.Count -ne 1) { throw "$Case did not write exactly one new private report." }
    $rawReport = [IO.File]::ReadAllText($newReports[0].FullName)
    foreach ($value in @($fixtureSecret,[uri]::EscapeDataString($fixtureSecret),$fixtureToken,$fixtureFrom,$fixtureTo,$fixtureMessageId,
                         'Unrelated private subject','Private sample event text','Private token-service exception')) {
        if ($rawReport.Contains($value) -or $console.Contains($value)) { throw "$Case exposed sensitive fixture text." }
    }
    $message = if ($Case -eq 'TokenDenied') { 'Private token-service message' } else { 'Private service error fixture' }
    if ($rawReport.Contains($message) -or $console.Contains($message) -ne $ShowMessage.IsPresent) {
        throw "$Case displayed or persisted the optional service message incorrectly."
    }
    if ($IsLinux) {
        if ((& stat -c '%a' -- $reportDir) -ne '700' -or (& stat -c '%a' -- $newReports[0].FullName) -ne '600') {
            throw "$Case wrote a diagnostic directory or report with incorrect permissions."
        }
    }
    $report = $rawReport | ConvertFrom-Json
    if ($Case -notin @('TokenDenied','EmptyToken') -and (-not $report.Token.Claims.TenantMatches -or -not $report.Token.Claims.ClientMatches -or
        -not $report.Token.Claims.GraphAudience -or -not $report.Token.Claims.TraceRole)) {
        throw "$Case did not report the trace token's diagnostic claims."
    }
    if ($Case -eq 'TokenDenied' -and ($report.Token.Outcome -ne 'Failed' -or $report.Token.Code -ne 'invalid_client' -or
        $report.Token.CorrelationId -ne $fixtureGraphRequest -or ($report.Token.AadstsCodes -join ',') -ne '7000215,700016')) {
        throw 'Structured Entra failure did not preserve the valid AADSTS codes and correlation ID.'
    }
    if ($Case -eq 'EmptyToken' -and $report.Token.Reason -ne 'Token not returned.') { throw 'Missing token must produce a local diagnostic reason.' }
    $realRequests = @($report.Requests | Where-Object { $_.Outcome -in @('Passed','Failed') })
    if ($Case -ne 'TokenDenied' -and $realRequests.Count -ne $traceTestLog.Count - 1) { throw "$Case lost Graph request evidence." }
    foreach ($row in $realRequests) {
        $requestGuid = [guid]::Empty
        if (-not [guid]::TryParse([string]$row.ClientRequestId,[ref]$requestGuid) -or $row.RequestId -ne $fixtureGraphRequest) {
            throw "$Case lost request IDs."
        }
    }
    if ($Case -in @('ListDenied','DetailsDenied','Throttled')) {
        $failed = @($realRequests | Where-Object Outcome -eq 'Failed')
        $stage = if ($Case -eq 'DetailsDenied') { 'Details' } else { 'List' }
        $status = if ($Case -eq 'Throttled') { 429 } else { 403 }
        $code = if ($Case -eq 'Throttled') { 'TooManyRequests' } else { 'Forbidden' }
        if ($failed.Count -ne 1 -or $failed[0].Operation -ne $stage -or $failed[0].HttpStatus -ne $status -or
            $failed[0].GraphCode -ne $code -or $failed[0].InnerCodes -notcontains 'TracePolicy') {
            throw "$Case did not preserve the denied operation, response status and service error codes."
        }
    } elseif ($Case -eq 'Empty' -and @($report.Requests | Where-Object { $_.Operation -eq 'Details' -and $_.Outcome -eq 'Skipped' }).Count -ne 1) {
        throw 'A successful empty list must leave the detail endpoint untested.'
    }
}
try {
    $originalCulture=[cultureinfo]::CurrentCulture
    try {
        [cultureinfo]::CurrentCulture=[cultureinfo]'th-TH'
        Test-DiagnosticCase 'Success' 'Token,List,Details' 0
    } finally { [cultureinfo]::CurrentCulture=$originalCulture }
    Test-DiagnosticCase 'ListDenied' 'Token,List' 2
    Test-DiagnosticCase 'DetailsDenied' 'Token,List,Details' 2 -ShowMessage
    Test-DiagnosticCase 'Intermittent' 'Token,List,List,Details' 2 2
    Test-DiagnosticCase 'Empty' 'Token,List' 1
    Test-DiagnosticCase 'InvalidJson' 'Token,List' 2
    Test-DiagnosticCase 'Throttled' 'Token,List' 2 2
    Test-DiagnosticCase 'TokenDenied' 'Token' 2
    Test-DiagnosticCase 'TokenDenied' 'Token' 2 -ShowMessage
    Test-DiagnosticCase 'EmptyToken' 'Token' 2
    $traceTestLog = [Collections.Generic.List[string]]::new()
    $null = & (Join-Path $project 'Test-MessageTraceApi.ps1') -ConfigPath (Join-Path $temp 'missing.ini') *>&1
    if ($LASTEXITCODE -ne 5 -or $traceTestLog.Count) { throw 'Invalid config must fail before any HTTP request.' }
    Write-Host 'Offline Message Trace API diagnostic checks passed.'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
