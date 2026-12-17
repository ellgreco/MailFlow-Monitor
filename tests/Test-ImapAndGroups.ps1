#Requires -Version 7.2
<# Offline protocol transcripts and rollup fixtures. No network or mailbox writes. #>
$ErrorActionPreference = 'Stop'
$engine = Join-Path (Split-Path $PSScriptRoot -Parent) 'lib/Invoke-MailServices.ps1'
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($engine,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
. (Join-Path (Split-Path $engine -Parent) 'StatusPublication.ps1')
$load = @('New-ImapFailure','Wait-ImapOperation','Assert-ImapConnection','Test-ImapLocalFailure','Get-ImapCommandKind','Read-ImapLine','Invoke-Imap','Invoke-ImapCore','Assert-ImapStatus','Get-ImapSearchUids','Convert-ImapSubject','Test-ImapHeaders','Find-ImapProbe','Write-Log')
foreach ($fn in $ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    if ($fn.Name -in $load) { Invoke-Expression $fn.Extent.Text }
}
function Write-Diagnostic { param($Service,$Stage,$Code,$Details,$Level) }
function Assert-Equal($Actual,$Expected,[string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label : expected '$Expected', got '$Actual'." }
}
function New-Transcript([string]$Text) {
    $writer = [IO.StringWriter]::new(); $writer.NewLine = "`r`n"
    [pscustomobject]@{ Reader=[IO.StringReader]::new($Text); Writer=$writer; Sequence=0 }
}
# Any async result, including a non-void result, must be discarded.
$asyncOutput = @(Wait-ImapOperation ([Threading.Tasks.Task]::FromResult(123)) 5)
Assert-Equal $asyncOutput.Count 0 'Async helper emits no pipeline output'
$fixture = New-Transcript "A0001 OK done`r`n"
Assert-ImapConnection $fixture
# A successful login must not mask a malformed return value from Open-Imap.
try {
    Assert-ImapConnection @('unexpected-await-result',$fixture)
    throw 'Expected invalid connection rejection.'
} catch {
    Assert-Equal (Test-ImapLocalFailure $_) $true 'Reject polluted connection array'
    Assert-Equal $_.Exception.Data['ImapFailureCode'] 'InvalidConnectionObject' 'Connection failure code'
}
try {
    $invalid = [pscustomobject]@{ Reader=$fixture.Reader; Writer=$fixture.Writer; Sequence='0' }
    Assert-ImapConnection $invalid
    throw 'Expected sequence validation failure.'
} catch {
    Assert-Equal (Test-ImapLocalFailure $_) $true 'Reject malformed sequence'
}
Assert-Equal (Get-ImapCommandKind 'AUTHENTICATE XOAUTH2 secret-payload') 'Authenticate' 'Safe command classification'
Assert-Equal (Get-ImapCommandKind 'UID SEARCH HEADER MESSAGE-ID "<fixture@example.com>"') 'UidSearch' 'Safe search classification'
try {
    $c = New-Transcript ''
    Invoke-Imap $c 'EXAMINE INBOX' | Out-Null
    throw 'Expected unexpected EOF.'
} catch {
    Assert-Equal $_.Exception.Data['ImapCommand'] 'ExamineInbox' 'Command attached to protocol failure'
    Assert-Equal $_.Exception.Data['ImapFailureCode'] 'UnexpectedEndOfStream' 'Protocol failure classified'
}
$testId = [guid]::NewGuid().ToString('D')
$subject = "SMTP-MAILFLOW-TEST $testId"
$result = @{ ExpectedInternetMessageId="<$testId@example.com>"; ReceivedInternetMessageId="<$testId@example.com>"; ImapVerification=$null }
$RequireInternetMessageId = $false
$header = "Subject: $subject`r`nMessage-ID: $($result.ReceivedInternetMessageId)`r`n`r`n"
# SASL continuation versus initial-response flows; rejection challenge acknowledgment.
$c = New-Transcript "+ `r`nA0001 OK Authenticated`r`n"
$r = Invoke-Imap $c 'AUTHENTICATE XOAUTH2' 'fixture-payload'
Assert-Equal $r.Status 'OK' 'SASL continuation'
Assert-Equal $c.Writer.ToString() "A0001 AUTHENTICATE XOAUTH2`r`nfixture-payload`r`n" 'SASL command'
$c = New-Transcript "+ error-challenge`r`nA0001 NO Rejected`r`n"
$r = Invoke-Imap $c 'AUTHENTICATE XOAUTH2 fixture-payload'
Assert-Equal $r.Status 'NO' 'SASL rejected'
Assert-Equal $c.Writer.ToString() "A0001 AUTHENTICATE XOAUTH2 fixture-payload`r`n`r`n" 'SASL rejection acknowledgment'
# FETCH with UID before and after the literal.
$c = New-Transcript "* 1 FETCH (UID 42 BODY[HEADER.FIELDS (SUBJECT MESSAGE-ID)] {$($header.Length)}`r`n$header)`r`nA0001 OK FETCH complete`r`n"
$r = Invoke-Imap $c 'UID FETCH 42 (UID BODY.PEEK[HEADER.FIELDS (SUBJECT MESSAGE-ID)])'
Assert-Equal $r.FetchHeaders.Count 1 'UID before literal'
Assert-Equal $r.FetchHeaders[0].UID '42' 'UID before literal value'
Assert-Equal (Test-ImapHeaders $r.FetchHeaders 'Fixture') 'Found' 'Verify fetched header'
$c = New-Transcript "* 1 FETCH (BODY[HEADER.FIELDS (SUBJECT MESSAGE-ID)] {$($header.Length)}`r`n$header UID 43)`r`nA0001 OK FETCH complete`r`n"
$r = Invoke-Imap $c 'UID FETCH 43 (UID BODY.PEEK[HEADER.FIELDS (SUBJECT MESSAGE-ID)])'
Assert-Equal $r.FetchHeaders[0].UID '43' 'UID after literal value'
# Unrelated subjects are not counted as probe mismatches. GUID candidates with wrong ID are.
Assert-Equal (Test-ImapHeaders @(@{UID='1';Header="Subject: unrelated`r`nMessage-ID: <other@example.com>"}) 'Fixture') 'NotFound' 'Unrelated header'
Assert-Equal (Test-ImapHeaders @(@{UID='2';Header="Subject: $subject`r`nMessage-ID: <wrong@example.com>"}) 'Fixture') 'Mismatch' 'Wrong observed ID'
$encoded = '=?UTF-8?B?' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($subject)) + '?='
Assert-Equal (Convert-ImapSubject $encoded) $subject 'RFC 2047 base64 subject'
Assert-Equal (Convert-ImapSubject '=?UTF-8?Q?SMTP_MAILFLOW=2DTEST?=') 'SMTP MAILFLOW-TEST' 'RFC 2047 quoted subject'
foreach ($extra in @("Subject: $subject", 'Message-ID: <another@example.com>')) {
    Assert-Equal (Test-ImapHeaders @(@{UID='3';Header="$extra`r`n$header"}) 'Fixture') 'Mismatch' 'Ambiguous probe headers'
}
Assert-Equal (Test-ImapHeaders @(@{UID='4';Header="Subject: $subject`r`n"}) 'Fixture') 'Mismatch' 'Missing Message-ID'
# A rejected lookup must not silently turn into a delivery timeout.
foreach ($transcript in @(
    "* 0 EXISTS`r`nA0001 OK EXAMINE`r`nA0002 NO denied`r`nA0003 BAD denied`r`n"
    "* 1 EXISTS`r`nA0001 OK EXAMINE`r`n* SEARCH 42`r`nA0002 OK SEARCH`r`nA0003 NO denied`r`n* SEARCH`r`nA0004 OK SEARCH`r`nA0005 OK FETCH`r`n"
)) {
    try {
        $null=Find-ImapProbe (New-Transcript $transcript)
        throw 'Rejected command was ignored.'
    } catch {
        Assert-Equal $_.Exception.Data['ImapFailureCode'] 'CommandRejected' 'Rejected IMAP lookup'
    }
}
$c = New-Transcript "* 1 EXISTS`r`nA0001 OK EXAMINE`r`nA0002 NO denied`r`nA0003 BAD denied`r`n* 1 FETCH (UID 90 BODY[HEADER.FIELDS (SUBJECT MESSAGE-ID)] {$($header.Length)}`r`n$header)`r`nA0004 OK FETCH`r`n"
Assert-Equal (Find-ImapProbe $c) 'Found' 'Fallback after rejected search'
# Empty SEARCH results followed by direct bounded header FETCH, using a single connection.
$c = New-Transcript ("* 80 EXISTS`r`nA0001 OK EXAMINE`r`n* SEARCH`r`nA0002 OK SEARCH`r`n* SEARCH`r`nA0003 OK SEARCH`r`n* 80 FETCH (UID 90 BODY[HEADER.FIELDS (SUBJECT MESSAGE-ID)] {$($header.Length)}`r`n$header)`r`nA0004 OK FETCH`r`n")
Assert-Equal (Find-ImapProbe $c) 'Found' 'Fallback finds probe'
Assert-Equal $result.ImapVerification.Method 'RecentHeaders' 'Fallback verification method'
Assert-Equal $c.Sequence 4 'Connection reused'
if ($c.Writer.ToString() -notmatch 'FETCH 31:80 \(UID BODY\.PEEK') { throw 'Fallback scan was not bounded to the last 50 messages.' }
# Group rollups: all 13 checks assigned exactly once to top-level groups.
$checks = [ordered]@{}
foreach ($name in @('SMTP','GraphAuthentication','GraphMailAccess','GraphMail','IMAPAuthentication','IMAPMail','MailCleanup','CalendarCreate','Calendar','CalendarDelete','ContactCreate','Contacts','ContactDelete')) { $checks[$name] = @{Status='Passed';DurationSeconds=0.1} }
$groups = @(Get-ServiceGroups)
Assert-Equal $groups.Count 2 'Top-level groups'
Assert-Equal $groups[0].Total 1 'Local SMTP total'
Assert-Equal $groups[1].Total 12 'Exchange Online total'
Assert-Equal $groups[1].Children.Count 4 'Exchange subgroup count'
Assert-Equal $groups[1].Status 'Operational' 'All Exchange checks passed'
$checks.IMAPMail.Status = 'Timeout'
# Graph cleanup passed despite the separate IMAP timeout.
$groups = @(Get-ServiceGroups)
Assert-Equal $groups[0].Status 'Operational' 'SMTP unaffected by Exchange failure'
Assert-Equal $groups[1].Status 'Degraded' 'Exchange rollup'
Assert-Equal $groups[1].Passed 11 'Exchange passed count'
Assert-Equal $groups[1].Failed 1 'Exchange failure count'
Assert-Equal $groups[1].Skipped 0 'Exchange skipped count'
Assert-Equal $groups[1].Children[0].Status 'Operational' 'Graph rollup independent of IMAP'
Assert-Equal $groups[1].Children[1].Status 'Degraded' 'IMAP rollup'
$checks.SMTP.Status = 'Failed'
Assert-Equal (@(Get-ServiceGroups)[0].Status) 'Failed' 'SMTP failure rollup'
# Continuous log appends rather than replacing content.
$logFile = Join-Path ([IO.Path]::GetTempPath()) ("mailflow-test-$testId.log")
try {
    Write-Log 'fixture first'; Write-Log 'fixture second'
    $lines = @(Get-Content -LiteralPath $logFile)
    Assert-Equal $lines.Count 2 'Append two log lines'
    if ($lines[0] -notlike '*fixture first' -or $lines[1] -notlike '*fixture second') { throw 'Log append content mismatch.' }
} finally { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }
Write-Host 'Offline IMAP, group and logging regression checks passed.'
