#Requires -Version 7.2
<# Offline regression checks. Loads selected function definitions from the engine;
   does not invoke its main script, authenticate or make network requests. #>
$ErrorActionPreference = 'Stop'
$engine = Join-Path (Split-Path $PSScriptRoot -Parent) 'lib/Invoke-MailServices.ps1'
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($engine,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'Monitoring engine contains PowerShell parse errors.' }
$load = @('Get-Elapsed','Get-Graph','Assert-GraphStatus','Confirm-GraphAbsent','Test-GraphLifecycle','Test-GraphProbe','Confirm-ImapCorrelation','Remove-VerifiedProbe')
foreach ($fn in $ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    if ($fn.Name -in $load) { Invoke-Expression $fn.Extent.Text }
}
function Write-Log { param($Message,$Level) }
function Write-Diagnostic { param($Service,$Stage,$Code,$Details,$Level) }
function Write-FailureDiagnostic { param($Service,$Stage,$Record) }
function Set-Check($Name,$State,$Detail,$Seconds) { $checks[$Name].Status = $State }
function Assert-Equal($Actual,$Expected,[string]$Label) {
    if ($Actual -cne $Expected) { throw "$Label : expected '$Expected', got '$Actual'." }
}
function Expect-Request([string]$Method,[string]$Path,[int]$StatusCode,$Data=$null) {
    $requests.Enqueue(@{Method=$Method;Path=$Path;StatusCode=$StatusCode;Data=$Data})
}
function Invoke-GraphRequest([string]$Method,[string]$Path,[hashtable]$Payload) {
    if ($requests.Count -eq 0) { $unexpected.Add("$Method $Path"); throw 'Unexpected request.' }
    $expected = $requests.Dequeue()
    if ($Method -cne $expected.Method -or $Path -cne $expected.Path) {
        $unexpected.Add("$Method $Path"); throw 'Unexpected method or path.'
    }
    if ($Method -eq 'POST' -and (-not $Payload -or ($Payload | ConvertTo-Json -Depth 10) -notmatch [regex]::Escape($testId))) {
        $unexpected.Add('POST missing current GUID'); throw 'Incorrect create payload.'
    }
    [pscustomobject]@{StatusCode=$expected.StatusCode;Data=$expected.Data}
}
function Reset-Fixture {
    $script:checks = @{}
    foreach ($name in @('SMTP','GraphMail','IMAPMail','MailCleanup','CalendarCreate','Calendar','CalendarDelete','ContactCreate','Contacts','ContactDelete')) {
        $checks[$name] = @{Status='Pending'}
    }
    $script:requests = [Collections.Generic.Queue[object]]::new()
    $script:unexpected = [Collections.Generic.List[string]]::new()
    $script:result = @{
        GraphMessageId='mail-id'; MailDeleted=$false
        ExpectedInternetMessageId="<$testId@example.com>"
        ReceivedInternetMessageId="<$testId@example.com>"
        ImapVerification=@{ObservedMessageId="<$testId@example.com>"}
        GraphVerification=$null
        Lifecycle=@{
            Calendar=@{Marker="MAILFLOW-CALENDAR-TEST $testId";ItemId=$null;Created=$false;Verified=$false;Deleted=$false}
            Contacts=@{Marker="MAILFLOW-CONTACT-TEST $testId";ItemId=$null;Created=$false;Verified=$false;Deleted=$false}
        }
    }
    foreach ($name in @('SMTP','GraphMail','IMAPMail')) { $checks[$name].Status='Passed' }
}
function Assert-QueueEmpty([string]$Label) {
    Assert-Equal $requests.Count 0 "$Label unused requests"
    Assert-Equal $unexpected.Count 0 "$Label unexpected requests"
}
$testId = [guid]::NewGuid().ToString('D')
$MailboxId = [guid]::NewGuid().ToString('D')
$subject = "SMTP-MAILFLOW-TEST $testId"
$body = "Mail flow verification ID: $testId"
$sender = [Net.Mail.MailAddress]::new('sender@example.com')
$recipient = [Net.Mail.MailAddress]::new('monitor@example.com')
$RequireInternetMessageId = $false
$mailPath = 'mailFolders/inbox/messages/mail-id'
$mailReadPath = $mailPath + '?$select=id,subject,from,toRecipients,body,internetMessageId'
function New-TestMail {
    @{
        id='mail-id'; subject=$subject; body=@{contentType='text';content=$body}
        from=@{emailAddress=@{address=$sender.Address}}
        toRecipients=@(@{emailAddress=@{address=$recipient.Address}})
        internetMessageId=$result.ReceivedInternetMessageId
    }
}
Reset-Fixture
$rewritten = New-TestMail
$rewritten.internetMessageId = '<rewritten@example.com>'
Assert-Equal (Test-GraphProbe $rewritten) $true 'Allow rewritten Message-ID'
$RequireInternetMessageId = $true
Assert-Equal (Test-GraphProbe $rewritten) $false 'Require original Message-ID'
$RequireInternetMessageId = $false
foreach ($missing in @($null,'','  ')) {
    $rewritten.internetMessageId = $missing
    Assert-Equal (Test-GraphProbe $rewritten) $false 'Missing received Message-ID'
}
# Positive cleanup: only re-verified message ID is deleted.
Reset-Fixture
Expect-Request GET $mailReadPath 200 (New-TestMail)
Expect-Request DELETE $mailPath 204
Expect-Request GET $mailPath 404
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Passed' 'Mail cleanup'
Assert-Equal $result.MailDeleted $true 'MailDeleted'
Assert-QueueEmpty 'Mail cleanup'
# IMAP failure, timeout, skip or mismatch must not block Graph cleanup.
foreach ($state in @('Failed','Timeout','Skipped','Mismatch')) {
    Reset-Fixture
    $checks.IMAPMail.Status=$state
    $result.ImapVerification=$null
    Expect-Request GET $mailReadPath 200 (New-TestMail)
    Expect-Request DELETE $mailPath 204
    Expect-Request GET $mailPath 404
    Remove-VerifiedProbe
    Assert-Equal $checks.MailCleanup.Status 'Passed' "Cleanup with IMAP $state"
    Assert-Equal $result.MailDeleted $true "MailDeleted with IMAP $state"
    Assert-Equal $checks.IMAPMail.Status $state 'IMAP result unchanged'
    Assert-QueueEmpty "Cleanup with IMAP $state"
}
# Even a conflicting IMAP observation cannot select or change the item to delete.
Reset-Fixture
$result.ImapVerification.ObservedMessageId='<different@example.com>'
Confirm-ImapCorrelation
Assert-Equal $checks.IMAPMail.Status 'Mismatch' 'Cross-protocol mismatch attributed to IMAP'
Assert-Equal $result.ImapVerification.GraphInternetMessageIdMatches $false 'Cross-protocol mismatch flag'
Expect-Request GET $mailReadPath 200 (New-TestMail)
Expect-Request DELETE $mailPath 204
Expect-Request GET $mailPath 404
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Passed' 'Independent Graph cleanup'
Assert-Equal $checks.IMAPMail.Status 'Mismatch' 'IMAP mismatch unchanged'
Assert-QueueEmpty 'Independent Graph cleanup'
# SMTP and Graph remain mandatory gates; no deletes on an unverified message.
foreach ($gate in @('SMTP','GraphMail')) {
    Reset-Fixture
    $checks[$gate].Status='Failed'
    Remove-VerifiedProbe
    Assert-Equal $checks.MailCleanup.Status 'Skipped' "Cleanup gated by $gate"
    Assert-QueueEmpty "Cleanup gated by $gate"
}
Reset-Fixture
$result.GraphMessageId=$null
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Mismatch' 'Missing Graph ID'
Assert-QueueEmpty 'Missing Graph ID'
Reset-Fixture
$result.ReceivedInternetMessageId=$null
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Mismatch' 'Missing received Message-ID'
Assert-QueueEmpty 'Missing received Message-ID'
Reset-Fixture
$changedId = New-TestMail; $changedId.internetMessageId='<different@example.com>'
Expect-Request GET $mailReadPath 200 $changedId
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Mismatch' 'Changed Graph Message-ID'
Assert-QueueEmpty 'Changed Graph Message-ID'
Reset-Fixture
$changed = New-TestMail; $changed.body.content="Different body $testId"
Expect-Request GET $mailReadPath 200 $changed
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Mismatch' 'Changed message'
Assert-QueueEmpty 'Changed message'
Reset-Fixture
Expect-Request GET $mailReadPath 200 (New-TestMail)
Expect-Request DELETE $mailPath 403
Remove-VerifiedProbe
Assert-Equal $checks.MailCleanup.Status 'Failed' 'Mail delete rejected'
Assert-Equal $result.MailDeleted $false 'Unconfirmed mail deletion'
Assert-QueueEmpty 'Mail delete rejected'
# Calendar full lifecycle.
Reset-Fixture
$eventPath = 'calendar/events/event-id'
$eventReadPath = $eventPath + '?$select=id,subject,showAs,isReminderOn,attendees,transactionId'
Expect-Request POST 'calendar/events' 201 @{id='event-id'}
Expect-Request GET $eventReadPath 200 @{id='event-id';subject=$result.Lifecycle.Calendar.Marker;showAs='free';isReminderOn=$false;attendees=@();transactionId=$testId}
Expect-Request DELETE $eventPath 204
Expect-Request GET $eventPath 404
Test-GraphLifecycle Calendar
foreach ($name in @('CalendarCreate','Calendar','CalendarDelete')) { Assert-Equal $checks[$name].Status 'Passed' $name }
Assert-QueueEmpty 'Calendar lifecycle'
# Failed calendar verification still cleans up the item created by this POST.
Reset-Fixture
Expect-Request POST 'calendar/events' 201 @{id='event-id'}
Expect-Request GET $eventReadPath 200 @{id='event-id';subject='Incorrect marker'}
Expect-Request DELETE $eventPath 204
Expect-Request GET $eventPath 404
Test-GraphLifecycle Calendar
Assert-Equal $checks.Calendar.Status 'Mismatch' 'Calendar verification mismatch'
Assert-Equal $checks.CalendarDelete.Status 'Passed' 'Calendar cleanup after mismatch'
Assert-QueueEmpty 'Calendar mismatch'
# Contacts full lifecycle and rejected creation (no delete).
Reset-Fixture
$contactPath = 'contacts/contact-id'
$contactReadPath = $contactPath + '?$select=id,displayName,givenName,surname'
Expect-Request POST 'contacts' 201 @{id='contact-id'}
Expect-Request GET $contactReadPath 200 @{id='contact-id';displayName=$result.Lifecycle.Contacts.Marker;givenName='MailFlow Monitor';surname=$testId}
Expect-Request DELETE $contactPath 204
Expect-Request GET $contactPath 404
Test-GraphLifecycle Contacts
foreach ($name in @('ContactCreate','Contacts','ContactDelete')) { Assert-Equal $checks[$name].Status 'Passed' $name }
Assert-QueueEmpty 'Contact lifecycle'
Reset-Fixture
Expect-Request POST 'contacts' 403
Test-GraphLifecycle Contacts
Assert-Equal $checks.ContactCreate.Status 'Failed' 'Contact create rejected'
Assert-Equal $checks.ContactDelete.Status 'Pending' 'No delete without created ID'
Assert-QueueEmpty 'Contact create rejected'
Write-Host 'Offline lifecycle regression checks passed.'
