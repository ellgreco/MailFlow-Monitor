#Requires -Version 7.2
<#
.SYNOPSIS
  SMTP, Graph Mail/Calendar/Contacts and Exchange Online IMAP monitoring.
.DESCRIPTION
  Uses HTTPS OAuth client credentials, authenticated STARTTLS SMTP and TLS IMAP.
  Writes a private append-only log and per-run JSON and a sanitized, static HTML/JSON status page.
  Run as a dedicated scheduled process. No PowerShell modules are required.
#>
[CmdletBinding(DefaultParameterSetName='AppCertificate')]
param(
    [Parameter(Mandatory)] [string]$SmtpServer,
    [ValidateRange(1,65535)] [int]$SmtpPort = 587,
    [Parameter(Mandatory)] [pscredential]$SmtpCredential,
    [Parameter(Mandatory)] [string]$FromAddress,
    [Parameter(Mandatory)] [string]$ToAddress,
    [Parameter(Mandatory)] [guid]$TenantId,
    [Parameter(Mandatory)] [guid]$ClientId,
    [Parameter(Mandatory,ParameterSetName='AppCertificate')] [string]$CertificateThumbprint,
    [Parameter(Mandatory,ParameterSetName='AppSecret')] [securestring]$ClientSecret,
    [Parameter(Mandatory)] [string]$MailboxId,
    [string]$ImapMailbox = $ToAddress,
    [ValidateRange(10,3600)] [int]$TimeoutSeconds = 300,
    [ValidateRange(2,300)] [int]$PollIntervalSeconds = 10,
    [ValidateRange(5,120)] [int]$RequestTimeoutSeconds = 20,
    [ValidateRange(1,300)] [int]$SmtpTimeoutSeconds = 30,
    [switch]$RequireInternetMessageId,
    [ValidateRange(60,86400)] [int]$StaleAfterSeconds = 900,
    [string]$LogDirectory = (Join-Path $PSScriptRoot 'log'),
    [string]$StatusDirectory = (Join-Path $PSScriptRoot 'status'),
    [string]$HtmlOutputPath = '',
    [hashtable]$DashboardSettings = @{},
    [guid]$RunId = [guid]::Empty,
    [string]$WorkerRole = 'Coordinator',
    [string]$EntryScript, [string]$IniPath,
    [hashtable]$TraceSettings = @{Enabled=$false},
    [hashtable]$DnsSettings = @{Enabled=$false},
    [hashtable]$WorkerLimits = @{}
)
$ErrorActionPreference = 'Stop'
$testId = if ($RunId -eq [guid]::Empty) { [guid]::NewGuid().ToString('D') } else { $RunId.ToString('D') }
$subject = "SMTP-MAILFLOW-TEST $testId"
$body = "Mail flow verification ID: $testId"
$started = [datetimeoffset]::UtcNow
. (Join-Path $PSScriptRoot 'StatusPublication.ps1')
$checks = [ordered]@{}
foreach ($name in (Get-ServiceStatusCheckNames)) {
    $checks[$name] = [ordered]@{ Status = 'Pending'; DurationSeconds = $null; Detail = ''; CheckedUtc = $null }
}
$result = [ordered]@{
    Version = '4.6.1'; RunState = 'Completed'; TestId = $testId; StartedUtc = $started.ToString('o'); FinishedUtc = $null
    Status = 'Failed'; ExitCode = 5; LastSuccessfulUtc = $null; Checks = $checks; Groups = $null
    Subject = $subject; TenantId = $TenantId.ToString('D'); ClientId = $ClientId.ToString('D'); MailboxId = $MailboxId; ImapMailbox = $ImapMailbox
    ExpectedInternetMessageId = $null; ReceivedInternetMessageId = $null
    SmtpServer = $SmtpServer; SmtpPort = $SmtpPort
    SmtpFromAddress = $null; SmtpToAddress = $null
    SmtpStartedUtc = $null; SmtpAcceptedUtc = $null; ReceivedUtc = $null
    DeliverySeconds = $null; GraphVisibleSeconds = $null; ImapVisibleSeconds = $null
    GraphVerification = $null; ImapVerification = $null; Error = $null
    GraphMessageId = $null; MailDeleted = $false
    Lifecycle = [ordered]@{
        Calendar = [ordered]@{ Marker = "MAILFLOW-CALENDAR-TEST $testId"; ItemId = $null; Created = $false; Verified = $false; Deleted = $false }
        Contacts = [ordered]@{ Marker = "MAILFLOW-CONTACT-TEST $testId"; ItemId = $null; Created = $false; Verified = $false; Deleted = $false }
    }
    Diagnostics = [Collections.Generic.List[object]]::new()
}
$logFile = Join-Path $LogDirectory 'MailFlow-Monitor.log'
$exitCode = 5
$lock = $null
$logLock = $null
$imapConnection = $null
$canPublish = $false
$graphToken = $null
$imapToken = $null
$imapHost = 'outlook.office365.com'
$graphBase = 'https://graph.microsoft.com/v1.0/users/'

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0} [{1}] [{2}] {3}' -f [datetimeoffset]::UtcNow.ToString('o'),$Level,$testId,($Message -replace '[\r\n]+',' ')
    Add-Content -LiteralPath $logFile -Value $line -Encoding utf8
    Write-Host $line
}
function Write-Diagnostic([string]$Service,[string]$Stage,[string]$Code,[object]$Details = $null,[string]$Level = 'WARN') {
    # Only caller-defined stages, status codes and exception metadata. Never pass
    # raw server responses, tokens, credentials or arbitrary exception messages.
    $entry = [ordered]@{ Utc=[datetimeoffset]::UtcNow.ToString('o'); Service=$Service; Stage=$Stage; Code=$Code; Details=$Details }
    $result.Diagnostics.Add($entry)
    Write-Log ("Diagnostic: " + ($entry | ConvertTo-Json -Depth 5 -Compress)) $Level
}
function Write-FailureDiagnostic([string]$Service,[string]$Stage,[System.Management.Automation.ErrorRecord]$Record) {
    $types = [Collections.Generic.List[string]]::new()
    $smtpStatus = $null; $smtpEnhanced = $null; $socketStatus = $null; $httpStatus = $null; $aadCodes = @(); $tlsFailure = $false; $timedOut = $false; $imapStatus = $null
    # Keep only safe engine metadata, never exception messages, command arguments,
    # script source text or position messages (which can contain credentials).
    $errorId = ([string]$Record.FullyQualifiedErrorId -split ',',2)[0]
    if ($errorId -notmatch '^[A-Za-z][A-Za-z0-9_.-]{0,119}$') { $errorId = 'RuntimeError' }
    $frames = @([regex]::Matches([string]$Record.ScriptStackTrace,'(?m)^at ([A-Za-z0-9_-]+|<ScriptBlock>), [^\r\n]*: line ([0-9]+)[ \t\r]*$') | Select-Object -First 8 | ForEach-Object {
        [ordered]@{ Function=$_.Groups[1].Value; Line=[int]$_.Groups[2].Value }
    })
    $imapCommand = $null; $imapFailureCode = $null
    $exception = $Record.Exception
    for ($i=0; $exception -and $i -lt 12; $i++) {
        $types.Add($exception.GetType().FullName)
        if ($exception -is [Net.Mail.SmtpException]) {
            $smtpStatus = [int]$exception.StatusCode
            # Extract only an enhanced SMTP status, not the accompanying text.
            $match = [regex]::Match($exception.Message,'(?<![0-9.])[245]\.[0-9]{1,3}\.[0-9]{1,3}(?![0-9.])')
            if ($match.Success) { $smtpEnhanced = $match.Value }
        }
        if ($exception -is [Net.Sockets.SocketException]) { $socketStatus = $exception.SocketErrorCode.ToString(); if ($socketStatus -eq 'TimedOut') { $timedOut = $true } }
        if ($exception -is [Security.Authentication.AuthenticationException]) { $tlsFailure = $true }
        if ($exception -is [TimeoutException] -or $exception -is [OperationCanceledException]) { $timedOut = $true }
        if ($exception -is [Net.Http.HttpRequestException] -and $null -ne $exception.StatusCode) { $httpStatus = [int]$exception.StatusCode }
        if ($exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) { $httpStatus = [int]$exception.Response.StatusCode }
        if ($exception.Data.Contains('ImapStatus') -and $exception.Data['ImapStatus'] -in @('NO','BAD')) { $imapStatus = [string]$exception.Data['ImapStatus'] }
        if ($exception.Data['ImapCommand'] -in @('Capability','Authenticate','ExamineInbox','UidSearch','UidFetch','Fetch','Other')) { $imapCommand = [string]$exception.Data['ImapCommand'] }
        if ($exception.Data['ImapFailureCode'] -in @('InvalidConnectionObject','MissingConnectionMember','InvalidConnectionSequence','UnexpectedEndOfStream','ResponseLineTooLong','ServerClosedSession','UnexpectedContinuation','LiteralTooLarge','IncompleteLiteral','UnexpectedLiteralSuffix','ResponseLimit','CommandRejected')) { $imapFailureCode = [string]$exception.Data['ImapFailureCode'] }
        $exception = $exception.InnerException
    }
    if ($Stage -eq 'OAuthToken') {
        # Entra errors can include credentials or request details; only keep AADSTS identifiers.
        $aadCodes = @([regex]::Matches([string]$Record.ErrorDetails.Message,'\bAADSTS[0-9]{4,10}\b') | ForEach-Object Value | Select-Object -Unique -First 5)
    }
    $detail = [ordered]@{ ExceptionTypes=$types.ToArray(); HttpStatus=$httpStatus; EntraErrorCodes=$aadCodes; SmtpStatus=$smtpStatus; SmtpEnhancedStatus=$smtpEnhanced; SocketError=$socketStatus; TlsAuthenticationError=$tlsFailure; Timeout=$timedOut; ImapStatus=$imapStatus; ErrorId=$errorId; ErrorCategory=[string]$Record.CategoryInfo.Category; ScriptLine=$Record.InvocationInfo.ScriptLineNumber; Stack=$frames; ImapCommand=$imapCommand; ImapFailureCode=$imapFailureCode }
    Write-Diagnostic $Service $Stage 'Failure' $detail
}
function Test-ImapTokenRole([string]$Token) {
    # Diagnostic only: a token is an opaque credential to the client. A JWT
    # may be readable, but decoding it is not cryptographic validation.
    $roleState = 'Unknown'
    try {
        $parts = $Token.Split('.')
        if ($parts.Count -eq 3) {
            $payload = $parts[1].Replace('-','+').Replace('_','/')
            $payload = $payload.PadRight($payload.Length + ((4 - ($payload.Length % 4)) % 4),'=')
            $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json -Depth 20
            $roleState = if (@($claims.roles) -ccontains 'IMAP.AccessAsApp') { 'Present' } else { 'Missing' }
        }
    } catch { $roleState = 'Unknown' }
    $level = if ($roleState -eq 'Present') { 'INFO' } else { 'WARN' }
    Write-Diagnostic 'IMAP' 'OAuthToken' 'ImapApplicationRole' @{ IMAPAccessAsApp=$roleState } $level
}
function Set-Check([string]$Name,[string]$State,[string]$Detail,[object]$Seconds = $null) {
    $checks[$Name].Status = $State
    $checks[$Name].Detail = $Detail
    $checks[$Name].DurationSeconds = $Seconds
    $checks[$Name].CheckedUtc = [datetimeoffset]::UtcNow.ToString('o')
    Write-Log "$Name : $State - $Detail"
    if ($WorkerRole -and $WorkerRole -ne 'Coordinator') { Save-WorkerCheckpoint }
}
function Get-Elapsed([System.Diagnostics.Stopwatch]$Watch) { [math]::Round($Watch.Elapsed.TotalSeconds,3) }
. (Join-Path $PSScriptRoot 'AppAuthentication.ps1')
function Invoke-GraphRequest {
    param(
        [Parameter(Mandatory)][ValidateSet('GET','POST','DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Payload,
        [string]$Stage = 'InboxAccess'
    )
    # All requests are confined to the configured mailbox; no external pagination URLs.
    if ($Path -notmatch '^(?:mailFolders/inbox/messages|calendar/events|contacts)(?:[/?]|$)') { throw 'Unexpected Graph resource path.' }
    $uri = $graphBase + [uri]::EscapeDataString($MailboxId) + '/' + $Path
    $request = @{
        Method=$Method; Uri=$uri
        Headers=@{ Authorization="Bearer $graphToken"; Prefer='outlook.body-content-type="text"' }
        SkipHttpErrorCheck=$true; TimeoutSec=$RequestTimeoutSeconds; MaximumRedirection=0
    }
    if ($Method -eq 'POST') {
        $request.Body = $Payload | ConvertTo-Json -Depth 10 -Compress
        $request.ContentType = 'application/json; charset=utf-8'
    }
    $retryAfter=$null
    if ($GraphMailContext -and $WorkerRole -eq 'GraphMail') {
        $message=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get,$uri)
        $http=$null
        try {
            $message.Headers.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$graphToken)
            $message.Headers.Add('Prefer',$request.Headers.Prefer)
            $http=Send-GraphMailRequest $GraphMailContext $message $Stage $RequestTimeoutSeconds
            $headers=@{}
            foreach ($header in $http.Headers) { $headers[$header.Key]=$header.Value }
            $retry=$http.Headers.RetryAfter
            if ($null -ne $retry.Delta) { $retryAfter=$retry.Delta.TotalSeconds }
            elseif ($retry.Date) { $retryAfter=[math]::Max(0,($retry.Date-[datetimeoffset]::UtcNow).TotalSeconds) }
            $response=@{StatusCode=[int]$http.StatusCode;Headers=$headers;Content=$http.Content.ReadAsStringAsync().GetAwaiter().GetResult()}
        } finally { if ($http) { $http.Dispose() }; $message.Dispose() }
    } else {
        $response = Invoke-WebRequest @request
    }
    $status = [int]$response.StatusCode
    $data = $null
    if ($status -in @(200,201) -and $response.Content) { $data = $response.Content | ConvertFrom-Json -Depth 30 }
    $errorCode = $null
    if ($status -ge 400 -and $response.Content) {
        try {
            $candidate = [string](($response.Content | ConvertFrom-Json -Depth 30).error.code)
            if ($candidate -match '^[A-Za-z0-9_.-]{1,100}$') { $errorCode = $candidate }
        } catch { }
    }
    $requestId = $null
    $parsed = [guid]::Empty
    $responseId = @($response.Headers['request-id']) | Select-Object -First 1
    if ([guid]::TryParse([string]$responseId,[ref]$parsed)) { $requestId = $parsed.ToString('D') }
    return [pscustomobject]@{ StatusCode=$status; Data=$data; ErrorCode=$errorCode; RequestId=$requestId; RetryAfterSeconds=$retryAfter }
}
function Get-Graph([string]$Identity,[string]$Path,[string]$Stage='InboxAccess') {
    if ($Identity -ne $MailboxId) { throw 'Graph request outside configured mailbox.' }
    Invoke-GraphRequest -Method GET -Path $Path -Stage $Stage
}
function Assert-GraphStatus($Response,[int]$Expected,[string]$Service,[string]$Stage) {
    if ($Response.StatusCode -ne $Expected) {
        Write-Diagnostic $Service $Stage 'UnexpectedHttpStatus' @{ HttpStatus=$Response.StatusCode; Expected=$Expected; GraphErrorCode=$Response.ErrorCode; RequestId=$Response.RequestId }
        $failure=[InvalidOperationException]::new('Unexpected Graph HTTP status.')
        $failure.Data['HttpStatus']=[int]$Response.StatusCode
        if ($null -ne $Response.RetryAfterSeconds) { $failure.Data['RetryAfterSeconds']=$Response.RetryAfterSeconds }
        throw $failure
    }
}
function Test-GraphInbox {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $response = Get-Graph $MailboxId 'mailFolders/inbox/messages?$top=1&$select=id'
        Assert-GraphStatus $response 200 'Graph' 'InboxAccess'
        if ($response.Data.value -isnot [array]) { throw 'Graph Inbox response lacks a message collection.' }
        Set-Check 'GraphMailAccess' 'Passed' 'Read succeeded (empty collection is valid).' (Get-Elapsed $sw)
    } catch {
        Write-FailureDiagnostic 'Graph' 'InboxAccess' $_
        if ($_.Exception -is [TimeoutException]) { Set-Check GraphMailAccess Timeout 'Graph Inbox read exceeded its deadline.' (Get-Elapsed $sw) }
        else { Set-Check GraphMailAccess Failed 'Graph Inbox read failed.' (Get-Elapsed $sw) }
    }
}
function Confirm-GraphAbsent([string]$Path,[string]$Service) {
    # A successful DELETE must be followed by an independent GET returning 404.
    for ($attempt=1; $attempt -le 3; $attempt++) {
        $response = Invoke-GraphRequest -Method GET -Path $Path
        if ($response.StatusCode -eq 404) { return }
        if ($response.StatusCode -ne 200 -or $attempt -eq 3) {
            Assert-GraphStatus $response 404 $Service 'ConfirmDeletion'
        }
        Start-Sleep -Seconds 1
    }
}
function Test-GraphLifecycle([ValidateSet('Calendar','Contacts')][string]$Kind) {
    $state = $result.Lifecycle[$Kind]
    $isCalendar = $Kind -eq 'Calendar'
    $collection = if ($isCalendar) {'calendar/events'} else {'contacts'}
    $createCheck = if ($isCalendar) {'CalendarCreate'} else {'ContactCreate'}
    $deleteCheck = if ($isCalendar) {'CalendarDelete'} else {'ContactDelete'}
    $markerProperty = if ($isCalendar) {'subject'} else {'displayName'}
    $select = if ($isCalendar) {'id,subject,showAs,isReminderOn,attendees,transactionId'} else {'id,displayName,givenName,surname'}
    $payload = if ($isCalendar) {
        $start = [datetime]::UtcNow.AddDays(1)
        @{
            subject=$state.Marker; transactionId=$testId
            start=@{ dateTime=$start.ToString('yyyy-MM-ddTHH:mm:ss',[Globalization.CultureInfo]::InvariantCulture); timeZone='UTC' }
            end=@{ dateTime=$start.AddMinutes(5).ToString('yyyy-MM-ddTHH:mm:ss',[Globalization.CultureInfo]::InvariantCulture); timeZone='UTC' }
            showAs='free'; isReminderOn=$false; attendees=@()
            body=@{ contentType='text'; content="MailFlow calendar verification ID: $testId" }
        }
    } else {
        @{ displayName=$state.Marker; givenName='MailFlow Monitor'; surname=$testId }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $itemPath = $null
    try {
        # Never retry POST automatically: a timed-out request may have created an item.
        $created = Invoke-GraphRequest -Method POST -Path $collection -Payload $payload
        Assert-GraphStatus $created 201 $Kind 'Create'
        if ([string]::IsNullOrWhiteSpace([string]$created.Data.id)) { throw 'Graph creation did not return an ID.' }
        $state.ItemId = [string]$created.Data.id
        $state.Created = $true
        $itemPath = $collection + '/' + [uri]::EscapeDataString($state.ItemId)
        Set-Check $createCheck 'Passed' 'Synthetic item created; returned ID recorded.' (Get-Elapsed $sw)
    } catch {
        Write-FailureDiagnostic $Kind 'Create' $_
        Set-Check $createCheck 'Failed' 'Creation failed or outcome unknown; inspect private log and GUID.' (Get-Elapsed $sw)
        Write-Log "$Kind creation may have left an item with marker $($state.Marker); no blind POST retry." 'WARN'
    }
    if (-not $itemPath) { return }
    try {
        $sw.Restart()
        $observed = Invoke-GraphRequest -Method GET -Path ($itemPath + '?$select=' + $select)
        Assert-GraphStatus $observed 200 $Kind 'Verify'
        $itemMatches = $observed.Data.id -ceq $state.ItemId -and $observed.Data.$markerProperty -ceq $state.Marker
        if ($isCalendar) {
            $itemMatches = $itemMatches -and $observed.Data.transactionId -ceq $testId -and $observed.Data.showAs -eq 'free' -and $observed.Data.isReminderOn -eq $false -and @($observed.Data.attendees).Count -eq 0
        } else {
            $itemMatches = $itemMatches -and $observed.Data.givenName -ceq 'MailFlow Monitor' -and $observed.Data.surname -ceq $testId
        }
        if ($itemMatches) {
            $state.Verified = $true
            Set-Check $Kind 'Passed' 'Created item retrieved by ID; unique GUID and test properties verified.' (Get-Elapsed $sw)
        } else { Set-Check $Kind 'Mismatch' 'Retrieved item did not match test properties.' (Get-Elapsed $sw) }
    } catch {
        Write-FailureDiagnostic $Kind 'Verify' $_
        Set-Check $Kind 'Failed' 'Unable to retrieve created item.' (Get-Elapsed $sw)
    } finally {
        # Delete only the ID returned by this run's successful POST, even if GET verification failed.
        $sw.Restart()
        try {
            $deleted = Invoke-GraphRequest -Method DELETE -Path $itemPath
            Assert-GraphStatus $deleted 204 $Kind 'Delete'
            Confirm-GraphAbsent $itemPath $Kind
            $state.Deleted = $true
            Set-Check $deleteCheck 'Passed' 'Synthetic item deleted; subsequent GET returned HTTP 404.' (Get-Elapsed $sw)
        } catch {
            Write-FailureDiagnostic $Kind 'Delete' $_
            Set-Check $deleteCheck 'Failed' 'Deletion failed or could not be confirmed; inspect private item ID.' (Get-Elapsed $sw)
        }
    }
}
function New-ImapFailure([string]$Code) {
    # Caller supplies a fixed internal code, never raw protocol text.
    $failure = [InvalidOperationException]::new("IMAP failure: $Code")
    $failure.Data['ImapFailureCode'] = $Code
    return $failure
}
function Wait-ImapOperation([System.Threading.Tasks.Task]$Task,[int]$Seconds) {
    # Non-generic Task implementations may actually return an internal
    # VoidTaskResult. Never allow any awaiter result into the PS pipeline.
    $null = $Task.WaitAsync([timespan]::FromSeconds($Seconds)).GetAwaiter().GetResult()
}
function Assert-ImapConnection($Connection) {
    if ($null -eq $Connection -or $Connection -is [array] -or $Connection -isnot [pscustomobject]) {
        throw (New-ImapFailure 'InvalidConnectionObject')
    }
    foreach ($name in @('Reader','Writer','Sequence')) {
        if ($null -eq $Connection.PSObject.Properties[$name] -or $null -eq $Connection.$name) {
            throw (New-ImapFailure 'MissingConnectionMember')
        }
    }
    if ($Connection.Sequence -isnot [int] -or $Connection.Sequence -lt 0) {
        throw (New-ImapFailure 'InvalidConnectionSequence')
    }
}
function Test-ImapLocalFailure([System.Management.Automation.ErrorRecord]$Record) {
    $exception = $Record.Exception
    for ($i=0; $exception -and $i -lt 12; $i++) {
        if ($exception.Data['ImapFailureCode'] -in @('InvalidConnectionObject','MissingConnectionMember','InvalidConnectionSequence')) { return $true }
        $exception = $exception.InnerException
    }
    return $false
}
function Close-Imap($Connection) {
    # Also dispose the usable connection if a caller accidentally received
    # extra pipeline output; never try to use such an array as a connection.
    foreach ($entry in @($Connection)) {
        if ($null -eq $entry) { continue }
        foreach ($name in @('Reader','Writer','Stream','Client')) {
            if ($entry.PSObject.Properties[$name]) {
                $part = $entry.$name
                if ($part) { try { $part.Dispose() } catch {} }
            }
        }
    }
}
function Read-ImapLine($Connection) {
    $line = $Connection.Reader.ReadLine()
    if ($null -eq $line) { throw (New-ImapFailure 'UnexpectedEndOfStream') }
    if ($line.Length -gt 65536) { throw (New-ImapFailure 'ResponseLineTooLong') }
    return $line
}
function Get-ImapCommandKind([string]$Command) {
    switch -Regex ($Command) {
        '^CAPABILITY$' { return 'Capability' }
        '^AUTHENTICATE XOAUTH2(?: |$)' { return 'Authenticate' }
        '^EXAMINE INBOX$' { return 'ExamineInbox' }
        '^UID SEARCH(?: |$)' { return 'UidSearch' }
        '^UID FETCH(?: |$)' { return 'UidFetch' }
        '^FETCH(?: |$)' { return 'Fetch' }
        default { return 'Other' }
    }
}
function Invoke-Imap($Connection,[string]$Command,[string]$SaslPayload = '') {
    # Log only the command classification, not the command or its arguments.
    $kind = Get-ImapCommandKind $Command
    try {
        Assert-ImapConnection $Connection
        if ($kind -in @('ExamineInbox','UidSearch','UidFetch','Fetch')) {
            Write-Diagnostic 'IMAP' 'Command' 'Start' @{ Command=$kind; NextSequence=($Connection.Sequence+1) } 'INFO'
        }
        $response = Invoke-ImapCore $Connection $Command $SaslPayload
        $response | Add-Member -NotePropertyName CommandKind -NotePropertyValue $kind
        return $response
    } catch {
        $_.Exception.Data['ImapCommand'] = $kind
        throw
    }
}
function Invoke-ImapCore($Connection,[string]$Command,[string]$SaslPayload = '') {
    # Never log commands or responses: AUTH includes a bearer token; FETCH includes mail headers.
    $Connection.Sequence = [int]$Connection.Sequence + 1
    $tag = 'A{0:D4}' -f $Connection.Sequence
    $Connection.Writer.WriteLine("$tag $Command")
    $lines = [Collections.Generic.List[string]]::new()
    $frames = [Collections.Generic.List[object]]::new()
    $continuations = 0
    for ($i=0; $i -lt 2000; $i++) {
        $line = Read-ImapLine $Connection
        if ($line -match '^\* BYE(?: |$)') { throw (New-ImapFailure 'ServerClosedSession') }
        if ($line -match ('^'+$tag+' (OK|NO|BAD)(?: |$)')) {
            return [pscustomobject]@{ Status=$Matches[1]; Lines=$lines.ToArray(); FetchHeaders=$frames.ToArray() }
        }
        if ($line.StartsWith('+')) {
            $continuations++
            if ($Command -notmatch '^AUTHENTICATE XOAUTH2(?: |$)' -or $continuations -gt 2) { throw (New-ImapFailure 'UnexpectedContinuation') }
            # Without SASL-IR, send the payload after the initial challenge.
            # For a subsequent error challenge acknowledge with an empty line.
            if ($SaslPayload -and $continuations -eq 1) { $Connection.Writer.WriteLine($SaslPayload); $SaslPayload = '' }
            else { $Connection.Writer.WriteLine('') }
            continue
        }
        $lines.Add($line)
        if ($line -match '\{(\d+)\+?\}$') {
            $length = [int]$Matches[1]
            if ($length -gt 65536) { throw (New-ImapFailure 'LiteralTooLarge') }
            $buffer = [char[]]::new($length)
            if ($Connection.Reader.ReadBlock($buffer,0,$length) -ne $length) { throw (New-ImapFailure 'IncompleteLiteral') }
            # Requested header FETCH has one literal; UID may follow that literal.
            $suffix = Read-ImapLine $Connection
            if ($suffix -notmatch '^\s*(?:UID [1-9][0-9]*\s*)?\)\s*$') { throw (New-ImapFailure 'UnexpectedLiteralSuffix') }
            if ($line -match '^\* [0-9]+ FETCH \(' -and $line -match '(?i)BODY\[HEADER\.FIELDS \(') {
                $uidMatch = [regex]::Match(($line + ' ' + $suffix),'(?i)(?:^|[ (])UID ([1-9][0-9]*)(?=[ )]|$)')
                if ($uidMatch.Success) { $frames.Add([pscustomobject]@{ UID=$uidMatch.Groups[1].Value; Header=(-join $buffer) }) }
            }
        }
    }
    throw (New-ImapFailure 'ResponseLimit')
}
function Assert-ImapStatus($Response,[string]$Stage) {
    if ($Response.Status -ne 'OK') {
        $failure = New-ImapFailure 'CommandRejected'
        $failure.Data['ImapStatus'] = $Response.Status
        $failure.Data['ImapCommand'] = $Response.CommandKind
        throw $failure
    }
}
function Open-Imap([string]$Mailbox) {
    $conn = [pscustomobject]@{ Client=[Net.Sockets.TcpClient]::new(); Stream=$null; Reader=$null; Writer=$null; Sequence=0 }
    $stage = 'TcpConnect'
    try {
        Wait-ImapOperation ($conn.Client.ConnectAsync([string]$imapHost,[int]993)) $RequestTimeoutSeconds
        $conn.Client.ReceiveTimeout = 1000*$RequestTimeoutSeconds
        $conn.Client.SendTimeout = 1000*$RequestTimeoutSeconds
        $stage = 'TlsHandshake'
        $conn.Stream = [Net.Security.SslStream]::new($conn.Client.GetStream(),$false)
        $conn.Stream.ReadTimeout = 1000*$RequestTimeoutSeconds
        $conn.Stream.WriteTimeout = 1000*$RequestTimeoutSeconds
        $opts = [Net.Security.SslClientAuthenticationOptions]::new()
        $opts.TargetHost = $imapHost
        $opts.EnabledSslProtocols = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
        Wait-ImapOperation ($conn.Stream.AuthenticateAsClientAsync($opts,[Threading.CancellationToken]::None)) $RequestTimeoutSeconds
        $stage = 'ServerGreeting'
        # Latin-1 gives a one-byte-to-one-character mapping for IMAP literals.
        $conn.Reader = [IO.StreamReader]::new($conn.Stream,[Text.Encoding]::Latin1,$false,4096,$true)
        $conn.Writer = [IO.StreamWriter]::new($conn.Stream,[Text.Encoding]::ASCII,4096,$true)
        $conn.Writer.NewLine = "`r`n"; $conn.Writer.AutoFlush = $true
        if ((Read-ImapLine $conn) -notmatch '^\* OK(?: |$)') { throw 'Unexpected IMAP greeting.' }
        $stage = 'Capability'
        $cap = Invoke-Imap $conn 'CAPABILITY'
        Assert-ImapStatus $cap $stage
        $caps = @(($cap.Lines | Where-Object { $_ -match '^\* CAPABILITY ' }) -split '\s+')
        $hasXOAuth = $caps -contains 'AUTH=XOAUTH2'
        $hasInitialResponse = $caps -contains 'SASL-IR'
        Write-Diagnostic 'IMAP' $stage 'Capabilities' @{ XOAuth2=$hasXOAuth; SaslInitialResponse=$hasInitialResponse } 'INFO'
        if (-not $hasXOAuth) { throw 'IMAP server did not advertise XOAUTH2.' }
        $stage = 'XOAuth2'
        $sasl = "user=$Mailbox$([char]1)auth=Bearer $imapToken$([char]1)$([char]1)"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sasl))
        $auth = if ($hasInitialResponse) { Invoke-Imap $conn "AUTHENTICATE XOAUTH2 $encoded" } else { Invoke-Imap $conn 'AUTHENTICATE XOAUTH2' $encoded }
        Assert-ImapStatus $auth $stage
        $stage = 'ExamineInbox'
        $open = Invoke-Imap $conn 'EXAMINE INBOX'
        Assert-ImapStatus $open $stage
        Assert-ImapConnection $conn
        $out = $conn; $conn = $null; return $out
    } catch {
        Write-FailureDiagnostic 'IMAP' $stage $_
        throw
    } finally { Close-Imap $conn }
}
function Get-ImapSearchUids($Response) {
    # A basic SEARCH returns UIDs, not message sequence numbers. Bound the candidate list.
    return @($Response.Lines | Where-Object { $_ -match '^\* SEARCH(?: |$)' } | ForEach-Object { ($_ -replace '^\* SEARCH\s*','') -split '\s+' } | Where-Object { $_ -match '^[1-9][0-9]{0,9}$' } | Select-Object -Unique -First 50)
}
function Convert-ImapSubject([string]$Value) {
    # Decode common RFC 2047 encoded words added by a transport agent.
    $value = $Value -replace '(?<=\?=)[ \t]+(?==\?)',''
    return [regex]::Replace($value,'=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?=',[Text.RegularExpressions.MatchEvaluator]{param($m)
        try {
            $enc = [Text.Encoding]::GetEncoding($m.Groups[1].Value)
            $text = $m.Groups[3].Value
            if ($m.Groups[2].Value -ieq 'B') { return $enc.GetString([Convert]::FromBase64String($text)) }
            $text = $text.Replace('_',' ')
            $bytes = [Collections.Generic.List[byte]]::new()
            for ($i=0; $i -lt $text.Length; $i++) {
                if ($text[$i] -eq '=' -and $i+2 -lt $text.Length -and $text.Substring($i+1,2) -match '^[0-9A-Fa-f]{2}$') {
                    $bytes.Add([Convert]::ToByte($text.Substring($i+1,2),16)); $i += 2
                } else { $bytes.Add([byte][char]$text[$i]) }
            }
            return $enc.GetString($bytes.ToArray())
        } catch { return $m.Value }
    })
}
function Test-ImapHeaders($Frames,[string]$Method) {
    $mismatch = $false
    foreach ($frame in $Frames) {
        $headers = $frame.Header -replace '\r?\n[ \t]+',' '
        $subjects = [regex]::Matches($headers,'(?im)^Subject:[ \t]*([^\r\n]*)')
        if (-not $subjects.Count) { continue }
        $decoded = (Convert-ImapSubject $subjects[0].Groups[1].Value).Trim()
        if (-not $decoded.Contains($testId)) { continue } # Ignore unrelated mail, including in the fallback scan.
        $ids = [regex]::Matches($headers,'(?im)^Message-ID:[ \t]*([^\r\n]*)')
        if ($subjects.Count -ne 1 -or $ids.Count -gt 1) {
            Write-Diagnostic IMAP MailSearch AmbiguousHeaders @{Method=$Method} WARN
            $mismatch = $true
            continue
        }
        $observedId = if ($ids.Count) { $ids[0].Groups[1].Value.Trim() } else { '' }
        $subjectOk = $decoded -ceq $subject
        $idOk = $observedId -ceq $result.ExpectedInternetMessageId
        $graphMatch = (-not $result.ReceivedInternetMessageId -or $observedId -ceq $result.ReceivedInternetMessageId)
        $verification = @{ GuidMatches=$decoded.Contains($testId); SubjectMatches=$subjectOk; InternetMessageIdMatches=$idOk; GraphInternetMessageIdMatches=$graphMatch; ObservedMessageId=$observedId; UID=$frame.UID; Method=$Method }
        $result.ImapVerification = $verification
        if ($subjectOk -and $observedId -and $graphMatch -and (-not $RequireInternetMessageId -or $idOk)) {
            Write-Diagnostic 'IMAP' 'MailSearch' 'Verified' @{ Method=$Method } 'INFO'
            return 'Found'
        }
        Write-Diagnostic 'IMAP' 'MailSearch' 'CandidateMismatch' @{ Method=$Method; SubjectMatches=$subjectOk; HasMessageId=[bool]$observedId; OriginalMessageIdMatches=$idOk; GraphInternetMessageIdMatches=$graphMatch } 'WARN'
        $mismatch = $true
    }
    if ($mismatch) { return 'Mismatch' }; return 'NotFound'
}
function Find-ImapProbe($Connection) {
    # Refresh selected Inbox state. EXAMINE also gives a current message count.
    $open = Invoke-Imap $Connection 'EXAMINE INBOX'
    Assert-ImapStatus $open 'ExamineInbox'
    $count = $null
    foreach ($line in $open.Lines) { if ($line -match '^\* ([0-9]+) EXISTS$') { $count = [int]$Matches[1] } }
    if ($null -eq $count) { Write-Diagnostic 'IMAP' 'MailSearch' 'InboxCountUnavailable' $null 'WARN' }
    $mismatch = $false
    $searches = [Collections.Generic.List[object]]::new()
    $rejected = $null
    # Use the actual delivered ID if Graph has already seen the mail. Never inject untrusted header text.
    $receivedId = [string]$result.ReceivedInternetMessageId
    if ($receivedId -match '^<[^<>"\\\x00-\x20\x7f]+>$' -and $receivedId.Length -le 998) {
        $searches.Add(@{ Name='GraphMessageId'; Command=('UID SEARCH HEADER MESSAGE-ID "' + $receivedId + '"') })
    }
    $searches.Add(@{ Name='GuidSubject'; Command=('UID SEARCH SUBJECT "' + $testId + '"') })
    foreach ($query in $searches) {
        $search = Invoke-Imap $Connection $query.Command
        $uids = @(Get-ImapSearchUids $search)
        Write-Diagnostic 'IMAP' 'MailSearch' 'SearchResult' @{ Method=$query.Name; Status=$search.Status; Candidates=$uids.Count; InboxCount=$count } 'INFO'
        if ($search.Status -ne 'OK') { $rejected=$search; continue }
        if (-not $uids.Count) { continue }
        $fetch = Invoke-Imap $Connection ('UID FETCH ' + ($uids -join ',') + ' (UID BODY.PEEK[HEADER.FIELDS (SUBJECT MESSAGE-ID)])')
        Write-Diagnostic 'IMAP' 'MailSearch' 'FetchResult' @{ Method=$query.Name; Status=$fetch.Status; HeadersReturned=$fetch.FetchHeaders.Count } 'INFO'
        if ($fetch.Status -ne 'OK') { $rejected=$fetch; continue }
        $state = Test-ImapHeaders @($fetch.FetchHeaders | Where-Object { $_.UID -in $uids }) $query.Name
        if ($state -eq 'Found') { return $state }
        if ($state -eq 'Mismatch') { $mismatch = $true }
    }
    # Search indexes or ESEARCH-only responses may omit the matching UID. Bypass SEARCH entirely,
    # examining only the newest 50 Inbox sequence numbers, with read-only header FETCH.
    if ($count -gt 0) {
        $first = [math]::Max(1,$count-49)
        $fetch = Invoke-Imap $Connection ("FETCH ${first}:${count} (UID BODY.PEEK[HEADER.FIELDS (SUBJECT MESSAGE-ID)])")
        Assert-ImapStatus $fetch 'RecentHeaderScan'
        Write-Diagnostic 'IMAP' 'MailSearch' 'FallbackScan' @{ Method='RecentHeaders'; InboxCount=$count; HeadersReturned=$fetch.FetchHeaders.Count; Maximum=50 } 'INFO'
        $state = Test-ImapHeaders $fetch.FetchHeaders 'RecentHeaders'
        if ($state -eq 'Found') { return $state }
        if ($state -eq 'Mismatch') { $mismatch = $true }
    }
    if ($mismatch) { return 'Mismatch' }
    # A successful fallback can verify the probe despite a rejected command.
    # Otherwise an incomplete search is a protocol failure, not a delivery timeout.
    if ($rejected) { Assert-ImapStatus $rejected 'MailSearch' }
    return 'NotFound'
}
function Test-GraphProbe($Mail) {
    $senderOk = $Mail.from.emailAddress.address -ieq $sender.Address
    $recipientOk = @($Mail.toRecipients | ForEach-Object { $_.emailAddress.address }) -icontains $recipient.Address
    $subjectOk = $Mail.subject -ceq $subject
    $bodyOk = $Mail.body.contentType -ieq 'text' -and ([string]$Mail.body.content).Trim() -ceq $body
    $guidOk = ([string]$Mail.subject).Contains($testId) -and ([string]$Mail.body.content).Contains($testId)
    $hasId = $Mail.internetMessageId -is [string] -and -not [string]::IsNullOrWhiteSpace($Mail.internetMessageId)
    $idOk = $hasId -and $Mail.internetMessageId -ceq $result.ExpectedInternetMessageId
    $result.GraphVerification = @{ HasMessageId=$hasId; SenderMatches=$senderOk; RecipientMatches=$recipientOk; SubjectMatches=$subjectOk; BodyMatches=$bodyOk; GuidMatches=$guidOk; InternetMessageIdMatches=$idOk }
    return ($senderOk -and $recipientOk -and $subjectOk -and $bodyOk -and $guidOk -and $hasId -and (-not $RequireInternetMessageId -or $idOk))
}
function Find-GraphProbe {
    # Look for the exact subject amongst recent headers without fetching unrelated bodies.
    # If there are older messages, use a targeted query across the Inbox before the next poll.
    $recent=Get-Graph $MailboxId 'mailFolders/inbox/messages?$orderby=receivedDateTime%20desc&$top=50&$select=id,subject' RecentInbox
    Assert-GraphStatus $recent 200 Graph RecentInbox
    if ($recent.Data.value -isnot [array]) { throw 'Graph Inbox response lacks a message collection.' }
    $candidates=@($recent.Data.value | Where-Object { $_.id -and $_.subject -ceq $subject })
    $more=[bool]$recent.Data.'@odata.nextLink' -or $recent.Data.value.Count -ge 50
    Write-Diagnostic Graph RecentInbox SearchResult @{Attempt=$GraphMailContext.Attempt;Rows=$recent.Data.value.Count;Candidates=$candidates.Count;MoreAvailable=$more} INFO
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $mismatch=$false
    foreach ($method in @('RecentInbox','SubjectFilter')) {
        if ($method -eq 'SubjectFilter') {
            if (-not $more) { break }
            $filter=[uri]::EscapeDataString("subject eq '$subject'")
            $path="mailFolders/inbox/messages?`$filter=$filter&`$top=50&`$select=id"
            $list=Get-Graph $MailboxId $path SubjectFilter
            Assert-GraphStatus $list 200 Graph SubjectFilter
            if ($list.Data.value -isnot [array]) { throw 'Graph subject response lacks a message collection.' }
            $candidates=@($list.Data.value)
            Write-Diagnostic Graph SubjectFilter SearchResult @{Attempt=$GraphMailContext.Attempt;Candidates=$candidates.Count} INFO
        }
        foreach ($item in $candidates) {
            if (-not $item.id -or -not $seen.Add([string]$item.id)) { continue }
            $id=[uri]::EscapeDataString([string]$item.id)
            $response=Get-Graph $MailboxId ('mailFolders/inbox/messages/'+$id+'?$select=id,subject,from,toRecipients,body,receivedDateTime,internetMessageId') ReadCandidate
            if ($response.StatusCode -eq 404) {
                Write-Diagnostic Graph ReadCandidate CandidateDisappeared @{Attempt=$GraphMailContext.Attempt;Method=$method} INFO
                continue
            }
            Assert-GraphStatus $response 200 Graph ReadCandidate
            $mail=$response.Data
            $itemIdMatches=$mail.id -ceq $item.id
            $verified=Test-GraphProbe $mail
            if ($itemIdMatches -and $verified) {
                $received=[datetimeoffset]$mail.receivedDateTime
                $result.GraphMessageId=[string]$mail.id
                $result.ReceivedInternetMessageId=$mail.internetMessageId
                $result.ReceivedUtc=$received.ToUniversalTime().ToString('o')
                $result.DeliverySeconds=[math]::Round(($received-[datetimeoffset]$result.SmtpStartedUtc).TotalSeconds,3)
                return 'Found'
            }
            $mismatch=$true
            Write-Diagnostic Graph ReadCandidate VerificationMismatch @{Attempt=$GraphMailContext.Attempt;Method=$method;ItemIdMatches=$itemIdMatches;Fields=$result.GraphVerification}
        }
    }
    if ($mismatch) { return 'Mismatch' }
    return 'NotFound'
}
function Confirm-ImapCorrelation {
    # IMAP may find the probe before Graph does. Reconcile IDs after both checks
    # finish, reporting a mismatch on IMAP without blocking Graph-only cleanup.
    if ($checks.GraphMail.Status -ne 'Passed' -or $checks.IMAPMail.Status -ne 'Passed') { return }
    $observed = $result.ImapVerification.ObservedMessageId
    $matchesGraph = [bool]($observed -and $result.ReceivedInternetMessageId -and $observed -ceq $result.ReceivedInternetMessageId)
    if ($result.ImapVerification) { $result.ImapVerification.GraphInternetMessageIdMatches = $matchesGraph }
    if (-not $matchesGraph) {
        Set-Check 'IMAPMail' 'Mismatch' 'IMAP and Graph observed different received Message-IDs.' $checks.IMAPMail.DurationSeconds
    }
}
function Remove-VerifiedProbe {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # Run after the delivery polling loop finishes. IMAP is a separate check, not
    # a deletion prerequisite; a failed IMAP search must not accumulate verified mail.
    if ($checks.SMTP.Status -ne 'Passed' -or $checks.GraphMail.Status -ne 'Passed') {
        Set-Check 'MailCleanup' 'Skipped' 'Mail retained because SMTP submission or Graph verification did not pass.'
        return
    }
    if (-not $result.GraphMessageId -or -not $result.ReceivedInternetMessageId) {
        Set-Check 'MailCleanup' 'Mismatch' 'Verified Graph item ID or received Message-ID is missing; no email deleted.' (Get-Elapsed $sw)
        return
    }
    $path = 'mailFolders/inbox/messages/' + [uri]::EscapeDataString($result.GraphMessageId)
    try {
        # Re-read the exact message to avoid deleting an unrelated item or a changed candidate.
        $current = Get-Graph $MailboxId ($path + '?$select=id,subject,from,toRecipients,body,internetMessageId')
        Assert-GraphStatus $current 200 'Graph' 'MailCleanupRead'
        if ($current.Data.id -cne $result.GraphMessageId -or $current.Data.internetMessageId -cne $result.ReceivedInternetMessageId -or -not (Test-GraphProbe $current.Data)) {
            Set-Check 'MailCleanup' 'Mismatch' 'Message changed since verification; no email deleted.' (Get-Elapsed $sw)
            return
        }
        $deleted = Invoke-GraphRequest -Method DELETE -Path $path
        Assert-GraphStatus $deleted 204 'Graph' 'MailDelete'
        Confirm-GraphAbsent $path 'Graph'
        $result.MailDeleted = $true
        $detail = if ($checks.IMAPMail.Status -eq 'Passed') { 'Verified GUID message deleted; absent from Inbox.' }
            else { 'Graph-verified GUID message deleted; absent from Inbox. IMAP result is reported separately.' }
        Set-Check 'MailCleanup' 'Passed' $detail (Get-Elapsed $sw)
    } catch {
        Write-FailureDiagnostic 'Graph' 'MailCleanup' $_
        Set-Check 'MailCleanup' 'Failed' 'Deletion failed or could not be confirmed; inspect private message ID.' (Get-Elapsed $sw)
    }
}
function Send-Probe {
    param(
        [Parameter(Mandatory)][Net.Mail.MailAddress]$ConfiguredSender,
        [Parameter(Mandatory)][Net.Mail.MailAddress]$ConfiguredRecipient
    )
    $message = [Net.Mail.MailMessage]::new($ConfiguredSender,$ConfiguredRecipient)
    $smtp = [Net.Mail.SmtpClient]::new($SmtpServer,$SmtpPort)
    try {
        $message.SubjectEncoding = [Text.Encoding]::ASCII
        $message.Subject = $subject; $message.Body = $body; $message.IsBodyHtml = $false
        $message.BodyEncoding = [Text.Encoding]::UTF8
        $message.Headers.Add('Message-ID',$result.ExpectedInternetMessageId)
        $smtp.EnableSsl = $true; $smtp.UseDefaultCredentials = $false
        $smtp.DeliveryMethod = [Net.Mail.SmtpDeliveryMethod]::Network
        $smtp.Credentials = $SmtpCredential.GetNetworkCredential()
        $smtp.Timeout = 1000*$SmtpTimeoutSeconds
        $smtp.Send($message)
    } finally { $smtp.Dispose(); $message.Dispose() }
}
. (Join-Path $PSScriptRoot 'MessageTrace.ps1')
. (Join-Path $PSScriptRoot 'DnsMonitoring.ps1')
. (Join-Path $PSScriptRoot 'DnsScheduling.ps1')
. (Join-Path $PSScriptRoot 'ParallelWorkers.ps1')
$sender = [Net.Mail.MailAddress]::new($FromAddress)
$recipient = [Net.Mail.MailAddress]::new($ToAddress)
$result.ExpectedInternetMessageId = '<{0}@{1}>' -f $testId,$sender.Host
if ($TraceSettings.Enabled) {
    foreach ($name in (Get-TraceCheckNames)) { $checks[$name]=[ordered]@{Status='Pending';DurationSeconds=$null;Detail='';CheckedUtc=$null} }
}
$result.TraceEnabled=[bool]$TraceSettings.Enabled
$result.Workers=[ordered]@{}
$result.Transport=$null; $result.Quarantine=$null; $result.TenantQueue=$null
$result.Dns=New-DnsUnavailableSnapshot -Settings $DnsSettings
if ($WorkerRole -ne 'Coordinator') {
    Invoke-ServiceWorker
    exit 0
}


try {
    $LogDirectory = [IO.Path]::GetFullPath($LogDirectory)
    # One publication directory for both files and the existing status lock.
    # A full HTML filename overrides StatusDirectory when explicitly configured.
    if ([string]::IsNullOrWhiteSpace($HtmlOutputPath)) {
        $StatusDirectory = [IO.Path]::GetFullPath($StatusDirectory)
        $HtmlOutputPath = Join-Path $StatusDirectory 'index.html'
    } else {
        $HtmlOutputPath = [IO.Path]::GetFullPath($HtmlOutputPath)
        $StatusDirectory = [IO.Path]::GetDirectoryName($HtmlOutputPath)
    }
    if ([IO.Path]::GetExtension($HtmlOutputPath) -notin @('.html','.htm') -or [IO.Directory]::Exists($HtmlOutputPath)) { throw 'HTML output must be an .html or .htm file.' }
    $cmp = if ($IsWindows) {[StringComparison]::OrdinalIgnoreCase} else {[StringComparison]::Ordinal}
    $logRoot = $LogDirectory.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $statusRoot = $StatusDirectory.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if ($logRoot.StartsWith($statusRoot,$cmp) -or $statusRoot.StartsWith($logRoot,$cmp)) { throw 'Private logs and public status must be in separate directory trees.' }
    Initialize-OutputDirectories -PrivateDirectory $LogDirectory -PublicDirectory $StatusDirectory
    $logFile = Join-Path $LogDirectory 'MailFlow-Monitor.log'
    foreach ($outputPath in @($logFile,(Join-Path $LogDirectory '.monitor.lock'),$HtmlOutputPath,(Join-Path $StatusDirectory 'status.json'),(Join-Path $StatusDirectory 'stats.json'),(Join-Path $StatusDirectory '.monitor.lock'))) {
        if ((Test-Path -LiteralPath $outputPath) -and ((Get-Item -LiteralPath $outputPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Output file or lock must not be a symlink or junction.' }
        if ([IO.Directory]::Exists($outputPath)) { throw 'An output file or lock is an existing directory.' }
    }
    $logLock = [IO.File]::Open((Join-Path $LogDirectory '.monitor.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $lock = [IO.File]::Open((Join-Path $StatusDirectory '.monitor.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    $canPublish = $true
    # Existing public files are replaced atomically; private log is never published.
    if (-not [IO.File]::Exists($logFile)) { [IO.File]::WriteAllText($logFile,'') }
    Set-UnixOutputMode -Path $logFile -Mode '0600'
    Write-Log 'BEGIN monitoring run (v4.6.1).'
    . (Join-Path $PSScriptRoot 'LogRetention.ps1')
    $historySettings=Get-DashboardSettings $DashboardSettings
    $reportDays=if ($historySettings.StatisticsEnabled) { $historySettings.RetentionDays } else { 30 }
    $pruned=Invoke-LogRetention -Directory $LogDirectory -ReportRetentionDays $reportDays
    if ($pruned.DeletedFiles -or $pruned.DeletedDirectories -or $pruned.Errors) {
        $message="Private log cleanup removed $($pruned.DeletedFiles) files and $($pruned.DeletedDirectories) empty worker directories."
        if ($pruned.Errors) { Write-Log "$message $($pruned.Errors) cleanup errors; first: $($pruned.FirstError)." 'WARN' }
        else { Write-Log $message }
    }
    $latestPath = Join-Path $LogDirectory 'latest.json'
    if (Test-Path -LiteralPath $latestPath) {
        try {
            $previous = Get-Content -LiteralPath $latestPath -Raw | ConvertFrom-Json
            # A previous success must refer to the current monitoring target.
            if ($previous.Version -in @('3.8','3.9','3.9.1','3.9.2','3.9.3','3.9.4','3.10.0','4.0.0','4.1.0','4.1.1','4.2.0','4.2.1','4.2.2','4.2.3','4.2.4','4.3.0','4.4.0','4.4.1','4.4.2','4.4.3','4.4.4','4.4.5','4.5.0','4.6.0','4.6.1') -and $previous.MailboxId -eq $MailboxId -and $previous.ImapMailbox -eq $ImapMailbox) {
                $result.LastSuccessfulUtc = Get-PreviousServiceSuccess $previous
            } else {
                Write-Log 'Monitoring version or target changed; previous success not carried forward.'
            }
        } catch { Write-Log 'Prior result unavailable.' 'WARN' }
    }
    if ($SmtpPort -eq 465) { throw 'Port 465 implicit TLS is not supported; use STARTTLS.' }
    if ($TenantId -eq [guid]::Empty -or $ClientId -eq [guid]::Empty) { throw 'Empty application or tenant ID.' }
    if ($SmtpCredential.Password.Length -eq 0) { throw 'SMTP password is empty.' }
    if ($ClientSecret -and $ClientSecret.Length -eq 0) { throw 'Client secret is empty.' }
    if ($ImapMailbox -match '[\x00-\x1f\x7f]') { throw 'Invalid IMAP identity.' }
    $sender = [Net.Mail.MailAddress]::new($FromAddress); $recipient = [Net.Mail.MailAddress]::new($ToAddress)
    $result.ExpectedInternetMessageId = '<{0}@{1}>' -f $testId,$sender.Host
    Invoke-ParallelMonitoring
    $service = Get-OverallServiceResult $checks
    $result.Status = $service.Status
    $exitCode = $service.ExitCode
} catch {
    # Avoid logging potentially sensitive exceptions or HTTP response bodies.
    if ($exitCode -eq 0) { $exitCode = 5; $result.Status = 'Failed' }
    $result.RunState = 'Aborted'
    $result.Error = 'Monitoring run aborted; check configuration and individual service results.'
    if ($canPublish) { try { Write-Log ("$($result.Error) Exception type: $($_.Exception.GetType().Name)") 'ERROR' } catch {} } else { Write-Warning 'Cannot initialize output directories or acquire monitoring lock.' }
} finally {
    if ($canPublish) {
        foreach ($name in $checks.Keys) { if ($checks[$name].Status -eq 'Pending') { try { Set-Check $name 'Skipped' 'Prerequisite failed or monitoring run aborted.' } catch { $checks[$name].Status='Skipped' } } }
        $result.Groups = @(Get-ServiceGroups)
        $result.FinishedUtc = [datetimeoffset]::UtcNow.ToString('o')
        $result.ExitCode = $exitCode
        Set-ReportServiceSummaries $result
        $previousSuccess = $result.LastSuccessfulUtc
        if ($exitCode -eq 0) { $result.LastSuccessfulUtc = $result.FinishedUtc }
        try {
            $json = $result | ConvertTo-Json -Depth 10
            Write-Atomic (Join-Path $LogDirectory "$testId.json") $json
            # The complete accepted report supersedes the durable SMTP receipt.
            if ($checks.SMTP.Status -eq 'Passed' -and $result.SmtpAcceptedUtc) {
                try { [IO.File]::Delete((Join-Path $LogDirectory "probe-$testId.json")) } catch { Write-Log 'Redundant SMTP receipt retained.' 'WARN' }
            }
            Write-Atomic (Join-Path $LogDirectory 'latest.json') $json
            Publish-Status -TemplateRoot $PSScriptRoot -RuntimeSettings $PSBoundParameters
            Write-Log ("END monitoring run: {0}; exit code {1}." -f $result.Status,$exitCode)
        } catch {
            $exitCode=5; $result.ExitCode=5; $result.Status='Failed'; $result.LastSuccessfulUtc=$previousSuccess; $result.Error='Result publication failed.'; Write-Warning $result.Error
            Set-ReportServiceSummaries $result
            try { Write-PublicationFailure } catch { Write-Warning 'Unable to publish failed status.' }
            try {
                $failedJson = $result | ConvertTo-Json -Depth 10
                Write-Atomic (Join-Path $LogDirectory "$testId.json") $failedJson
                Write-Atomic (Join-Path $LogDirectory 'latest.json') $failedJson
            } catch { Write-Warning 'Unable to persist publication failure.' }
            try { Write-Log 'END monitoring run: result publication failed; exit code 5.' 'ERROR' } catch {}
        }
    }
    Close-Imap $imapConnection
    if ($lock) { $lock.Dispose() }
    if ($logLock) { $logLock.Dispose() }
    $graphToken=$null; $imapToken=$null
}
$result.ExitCode = $exitCode
if (-not $result.FinishedUtc) { $result.FinishedUtc = [datetimeoffset]::UtcNow.ToString('o') }
[pscustomobject]$result
exit $exitCode
