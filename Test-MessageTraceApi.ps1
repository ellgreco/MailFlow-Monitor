#Requires -Version 7.2
<#
.SYNOPSIS
    Test Microsoft Graph message trace list and per-recipient detail access using the monitor's config.ini.
.DESCRIPTION
    Uses the dedicated trace application's secret or certificate and one Graph token per invocation.
    Each attempt reads one page of synthetic probes and, if available, one matching probe's details.
    UTC timestamps and Graph correlation IDs are saved in the private log directory.
.PARAMETER ShowServiceMessage
    Also print bounded service error text to the current console. This text may include tenant or
    recipient information and is excluded from the diagnostic JSON.
.EXAMPLE
    pwsh -NoProfile -File ./Test-MessageTraceApi.ps1 -ConfigPath ./config.ini -Attempts 3
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.ini'),
    [ValidateRange(1,5)][int]$Attempts = 1,
    [switch]$ShowServiceMessage
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'lib/MonitorConfig.ps1')
. (Join-Path $PSScriptRoot 'lib/AppAuthentication.ps1')

function Get-SafeCode($Value) {
    if ($Value -is [string] -and $Value -cmatch '^[a-zA-Z0-9_.-]{1,100}$') { return $Value }
}
function Get-SafeGuid($Value) {
    $id = [guid]::Empty
    if ([guid]::TryParse([string]$Value, [ref]$id)) { return $id.ToString('D') }
}
function Get-ResponseHeader($Headers, [string]$Name) {
    if ($null -ne $Headers -and $Headers[$Name]) { return [string](@($Headers[$Name])[0]) }
}
function Show-TraceServiceMessage([string]$Stage,$Message) {
    if (-not $ShowServiceMessage -or $Message -isnot [string] -or -not $Message) { return }
    $text = $Message
    if ($accessToken) { $text = $text.Replace($accessToken,'[token]') }
    if ($settings.Secret) {
        $secretText = [pscredential]::new('trace',$settings.Secret).GetNetworkCredential().Password
        try {
            if ($secretText) { $text = $text.Replace($secretText,'[secret]').Replace([uri]::EscapeDataString($secretText),'[secret]') }
        } finally { $secretText = $null }
    }
    $text = $text -replace '\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b','[token]' -replace '[\p{C}]',' '
    Write-Host ("$Stage service message (console only): " + $text.Substring(0,[math]::Min(800,$text.Length)))
}
function Get-TraceTokenEvidence([string]$Token,$Settings) {
    # Access tokens for another service may be opaque. Only Graph decides whether the token is valid.
    $evidence = [ordered]@{ ReadableClaims=$false; TenantMatches=$null; ClientMatches=$null; GraphAudience=$null; TraceRole=$null; ExpiresUtc=$null }
    $parts = $Token.Split('.')
    if ($parts.Count -ne 3) { return $evidence }
    try {
        $part = $parts[1].Replace('-','+').Replace('_','/')
        $part = $part.PadRight($part.Length + ((4 - $part.Length % 4) % 4),'=')
        $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($part)) | ConvertFrom-Json -AsHashtable
        $client = $claims.azp
        if (-not $client) { $client = $claims.appid }
        if ($client) { $evidence.ClientMatches = $client -eq $Settings.ClientId }
        if ($claims.tid) { $evidence.TenantMatches = $claims.tid -eq $Settings.TenantId }
        if ($claims.aud) { $evidence.GraphAudience = ([string]$claims.aud).TrimEnd('/') -in @('00000003-0000-0000-c000-000000000000','https://graph.microsoft.com') }
        $evidence.TraceRole = @($claims.roles) -ccontains 'ExchangeMessageTrace.Read.All'
        if ($claims.exp) { $evidence.ExpiresUtc = [datetimeoffset]::FromUnixTimeSeconds([long]$claims.exp).UtcDateTime.ToString('o') }
        $evidence.ReadableClaims = $true
    } catch { } # Send the original token even when its diagnostic claims cannot be inspected.
    return $evidence
}
function Set-PrivateTraceMode([string]$Path,[string]$Mode) {
    if ($IsLinux -or $IsMacOS) {
        $chmod = Get-Command chmod -CommandType Application -ErrorAction Stop | Select-Object -First 1
        & $chmod.Source -- $Mode $Path
        if ($LASTEXITCODE -ne 0) { throw 'Unable to secure private diagnostic output.' }
    }
}
function Write-TraceReport($Report,[string]$Directory) {
    $path = Join-Path $Directory ("trace-" + $Report.RunId + '.json')
    Assert-NoReparsePoint $Directory
    $temp = "$path.tmp"
    $stream = [IO.File]::Open($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try {
        try {
            Set-PrivateTraceMode $temp '0600'
            $bytes = [Text.Encoding]::UTF8.GetBytes(($Report | ConvertTo-Json -Depth 10))
            $stream.Write($bytes,0,$bytes.Length)
        } finally { $stream.Dispose() }
        [IO.File]::Move($temp,$path)
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    return $path
}
function New-TraceStep([int]$Attempt,[string]$Operation) {
    return [ordered]@{ Attempt=$Attempt; Operation=$Operation; Utc=[datetimeoffset]::UtcNow.ToString('o')
        Outcome='Skipped'; Reason=$null; HttpStatus=$null; DurationMs=$null; ClientRequestId=$null
        RequestId=$null; GraphCode=$null; InnerCodes=@(); RetryAfter=$null; Rows=$null; HasNextPage=$null; Server=$null }
}
function Invoke-DiagnosticGet($Step,[string]$Uri) {
    $Step.ClientRequestId = [guid]::NewGuid().ToString('D')
    $headers = @{Authorization="Bearer $accessToken"; 'client-request-id'=$Step.ClientRequestId; 'return-client-request-id'='true'; Accept='application/json'}
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        $response = Invoke-WebRequest -Method Get -Uri $Uri -Headers $headers -TimeoutSec $settings.RequestTimeoutSeconds -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
        $Step.HttpStatus = [int]$response.StatusCode
        $Step.RequestId = Get-SafeGuid (Get-ResponseHeader $response.Headers 'request-id')
        $retry = Get-ResponseHeader $response.Headers 'Retry-After'
        if ($retry -match '^\d{1,10}$') { $Step.RetryAfter = $retry }
        $serverHeader = Get-ResponseHeader $response.Headers 'x-ms-ags-diagnostic'
        if ($serverHeader) {
            try {
                $server = ($serverHeader | ConvertFrom-Json -AsHashtable).ServerInfo
                $selected = [ordered]@{}
                foreach ($key in @('DataCenter','Slice','Ring','ScaleUnit','RoleInstance')) {
                    if ($server -and [string]$server[$key] -match '^[A-Za-z0-9 _.-]{1,80}$') { $selected[$key] = [string]$server[$key] }
                }
                if ($selected.Count) { $Step.Server = $selected }
            } catch { }
        }
        $data = $null
        try { $data = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { }
        if ($Step.HttpStatus -ne 200) {
            $Step.Outcome = 'Failed'; $Step.Reason = 'HTTP error'
            if ($data -is [System.Collections.IDictionary] -and $data.error -is [System.Collections.IDictionary]) {
                $Step.GraphCode = Get-SafeCode $data.error.code
                $inner = $data.error.innerError
                for ($i=0; $i -lt 6 -and $inner -is [System.Collections.IDictionary]; $i++) {
                    $code = Get-SafeCode $inner.code
                    if ($code) { $Step.InnerCodes += $code }
                    if (-not $Step.RequestId) { $Step.RequestId = Get-SafeGuid $inner.'request-id' }
                    $inner = $inner.innerError
                }
                Show-TraceServiceMessage "[$($Step.Attempt)] $($Step.Operation)" $data.error.message
            }
            return
        }
        if ($data -isnot [System.Collections.IDictionary] -or $data.value -isnot [array]) {
            $Step.Outcome = 'Failed'; $Step.Reason = 'Unexpected Graph response format'
            return
        }
        $Step.Rows = $data.value.Count
        $Step.HasNextPage = [bool]$data.'@odata.nextLink'
        $Step.Outcome = 'Passed'
        return $data
    } catch {
        $Step.Outcome = 'Failed'
        $Step.Reason = 'Request exception: ' + $_.Exception.GetBaseException().GetType().Name
        if ($_.Exception.Response.StatusCode) { $Step.HttpStatus = [int]$_.Exception.Response.StatusCode }
    } finally {
        $Step.DurationMs = $clock.ElapsedMilliseconds
        $headers.Clear()
    }
}

try {
    $settings = Get-TraceDiagnosticConfig -ConfigPath $ConfigPath
    $directory = Join-Path $settings.LogDirectory 'message-trace-debug'
    Assert-NoReparsePoint $directory
    if (-not [IO.Directory]::Exists($settings.LogDirectory)) {
        $null = [IO.Directory]::CreateDirectory($settings.LogDirectory)
        Set-PrivateTraceMode $settings.LogDirectory '0700'
    }
    $null = [IO.Directory]::CreateDirectory($directory)
    Set-PrivateTraceMode $directory '0700'
} catch {
    $message = if ($_.Exception.GetType().Name -eq 'MonitorConfigurationException') { $_.Exception.Message } else { 'Check the INI and permissions on the private diagnostic directory.' }
    [Console]::Error.WriteLine("Local configuration/output error: $message")
    exit 5
}

$report = [ordered]@{ SchemaVersion=1; RunId=[guid]::NewGuid().ToString('D'); StartedUtc=[datetimeoffset]::UtcNow.ToString('o')
    FinishedUtc=$null; Authentication=$settings.Authentication; MonitoringTraceEnabled=$settings.Enabled; LookbackHours=$settings.LookbackHours
    RequestedAttempts=$Attempts; Token=[ordered]@{Outcome='Failed'; HttpStatus=$null; Code=$null; Reason=$null; AadstsCodes=@(); CorrelationId=$null; TraceId=$null; Claims=$null}
    Requests=[Collections.Generic.List[object]]::new(); ExitCode=2 }
$accessToken = $null
try {
    $accessToken = Get-TraceDiagnosticToken -Settings $settings
    $report.Token.Outcome = 'Passed'
    $report.Token.Claims = Get-TraceTokenEvidence $accessToken $settings
} catch {
    $failure = $_
    if ($failure.Exception.Response.StatusCode) { $report.Token.HttpStatus = [int]$failure.Exception.Response.StatusCode }
    try {
        $authError = $failure.ErrorDetails.Message | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $report.Token.Code = Get-SafeCode $authError.error
        $report.Token.AadstsCodes = @($authError.error_codes | Where-Object { "$_" -match '\A[0-9]{1,10}\z' } | ForEach-Object { [string]$_ })
        $report.Token.CorrelationId = Get-SafeGuid $authError.correlation_id
        $report.Token.TraceId = Get-SafeGuid $authError.trace_id
        Show-TraceServiceMessage 'Token' $authError.error_description
    } catch { }
    if (-not $report.Token.Code) {
        $cause = $failure.Exception.GetBaseException()
        $report.Token.Code = $cause.GetType().Name
        # Only include known local diagnostics. Arbitrary exception messages may contain request data.
        if ($cause.Message -cin @('Valid certificate with private key not found.', 'An RSA certificate is required.',
            'Unable to open certificate store or read private key.', 'Token not returned.',
            'Token lifetime is shorter than configured monitoring window.')) {
            $report.Token.Reason = $cause.Message
        }
    }
}
if ($accessToken) {
    $base = 'https://graph.microsoft.com/v1.0/admin/exchange/tracing/messageTraces'
    $end = [datetimeoffset]::UtcNow
    $start = $end.AddHours(-$settings.LookbackHours)
    $from = $settings.FromAddress.Replace("'","''")
    $to = $settings.ToAddress.Replace("'","''")
    $filter = "receivedDateTime ge $($start.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ',[Globalization.CultureInfo]::InvariantCulture)) and receivedDateTime le $($end.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ',[Globalization.CultureInfo]::InvariantCulture)) and recipientAddress eq '$to' and senderAddress eq '$from' and startswith(subject,'SMTP-MAILFLOW-TEST ')"
    $listUri = $base + '?$top=1000&$filter=' + [uri]::EscapeDataString($filter)
    $report.ExitCode = 0
    for ($attempt=1; $attempt -le $Attempts; $attempt++) {
        $list = New-TraceStep $attempt List
        $report.Requests.Add($list)
        $page = Invoke-DiagnosticGet $list $listUri
        $detail = New-TraceStep $attempt Details
        $report.Requests.Add($detail)
        if ($list.Outcome -eq 'Passed') {
            $match = $null
            foreach ($row in $page.value) {
                if ($row.senderAddress -ieq $settings.FromAddress -and $row.recipientAddress -ieq $settings.ToAddress -and
                    $row.subject -cmatch '^SMTP-MAILFLOW-TEST ([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$') {
                    $match = Get-SafeGuid $row.id
                    if ($match) { break }
                }
            }
            if ($match) {
                $uri = "$base/$match/getDetailsByRecipient(recipientAddress='" + [uri]::EscapeDataString($to) + "')"
                $null = Invoke-DiagnosticGet $detail $uri
            } else {
                $detail.Reason = 'No matching synthetic probe on the inspected page'
            }
        } else {
            $detail.Reason = 'List request failed'
        }
        if ($list.Outcome -eq 'Failed' -or $detail.Outcome -eq 'Failed') { $report.ExitCode = 2 }
        elseif ($detail.Outcome -eq 'Skipped' -and $report.ExitCode -eq 0) { $report.ExitCode = 1 }
        if ($list.HttpStatus -eq 429 -or $detail.HttpStatus -eq 429) { break }
    }
}
$accessToken = $null
$report.FinishedUtc = [datetimeoffset]::UtcNow.ToString('o')
try { $reportPath = Write-TraceReport $report $directory }
catch { [Console]::Error.WriteLine('Could not save the private trace diagnostic report. Check the log directory permissions and free space.'); exit 5 }
Write-Host "Token: $($report.Token.Outcome)  Auth: $($report.Authentication)"
if ($report.Token.Outcome -eq 'Failed') {
    Write-Host "  HTTP $($report.Token.HttpStatus)  $($report.Token.Code)  $($report.Token.AadstsCodes -join ', ')  correlation-id=$($report.Token.CorrelationId)"
    if ($report.Token.Reason) { Write-Host "  $($report.Token.Reason)" }
} elseif ($report.Token.Claims.ReadableClaims) {
    $claims = $report.Token.Claims
    Write-Host "  Token claims: Graph audience=$($claims.GraphAudience)  tenant matches=$($claims.TenantMatches)  app matches=$($claims.ClientMatches)  ExchangeMessageTrace.Read.All=$($claims.TraceRole)"
} else {
    Write-Host '  Token claims could not be inspected locally. The Graph results below show actual access.'
}
foreach ($step in $report.Requests) {
    Write-Host ("[{0}] {1}: {2}  HTTP {3}  {4}  {5}  request-id={6}" -f $step.Attempt,$step.Operation,$step.Outcome,$step.HttpStatus,$step.GraphCode,$step.Reason,$step.RequestId)
}
Write-Host "Private diagnostic report: $reportPath"
exit $report.ExitCode
