#Requires -Version 7.2
# Deterministic mailbox fixtures and real cancellation on a non-completing HTTP body.
$ErrorActionPreference='Stop'
$lib=Join-Path $PSScriptRoot ../lib
. (Join-Path $lib AppAuthentication.ps1)
. (Join-Path $lib ParallelWorkers.ps1)
$tokens=$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $lib Invoke-MailServices.ps1),[ref]$tokens,[ref]$errors)
$names=@('Invoke-GraphRequest','Get-Graph','Assert-GraphStatus','Test-GraphInbox','Find-GraphProbe','Test-GraphProbe','Get-Elapsed')
foreach ($fn in $ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
    if ($fn.Name -in $names) { Invoke-Expression $fn.Extent.Text }
}
function Write-Log($Message,$Level) {}
function Write-Diagnostic($Service,$Stage,$Code,$Details,$Level) { $events.Add(@{Stage=$Stage;Code=$Code;Details=$Details}) }
function Write-FailureDiagnostic($Service,$Stage,$Record) {}
function Close-Imap($Connection) {}
function Set-Check($Name,$State,$Detail,$Seconds) { $checks[$Name]=$State }
function Assert($condition,[string]$message) { if (-not $condition) { throw $message } }

# A fake handler returns tasks and response bodies to the production HTTP client.
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;
public sealed class MonitorGraphFixtureHandler : HttpMessageHandler {
    public readonly Queue<HttpResponseMessage> Replies = new Queue<HttpResponseMessage>();
    public readonly List<string> Paths = new List<string>();
    public readonly List<string> Methods = new List<string>();
    public readonly List<bool> Bearer = new List<bool>();
    public CancellationToken LastToken;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage m, CancellationToken t) {
        Paths.Add(Uri.UnescapeDataString(m.RequestUri.AbsoluteUri));
        Methods.Add(m.Method.Method);
        Bearer.Add(m.Headers.Authorization != null);
        LastToken=t;
        if (Replies.Count==0) throw new InvalidOperationException("Unexpected fixture request.");
        return Task.FromResult(Replies.Dequeue());
    }
}
public sealed class MonitorGraphSlowBody : HttpContent {
    private readonly TaskCompletionSource<bool> blocked = new TaskCompletionSource<bool>();
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext ctx) { return blocked.Task; }
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext ctx, CancellationToken token) {
        return blocked.Task.WaitAsync(token);
    }
    protected override bool TryComputeLength(out long length) { length=0; return false; }
}
'@
function Add-Reply([int]$Status,$Data) {
    $reply=[Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$Status)
    $reply.Content=[Net.Http.StringContent]::new(($Data|ConvertTo-Json -Depth 12 -Compress))
    $handler.Replies.Enqueue($reply)
    return $reply
}
function Reset-Run {
    $script:checks=@{}
    $script:result=@{ExpectedInternetMessageId='<sample@fixture.invalid>';SmtpStartedUtc=[datetimeoffset]::UtcNow.AddSeconds(-1).ToString('o')}
    $events.Clear(); $handler.Paths.Clear()
    $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddSeconds(12)
    $GraphMailContext.Limit='WorkerBudget'; $GraphMailContext.Attempt=0
}
function Expect-Found($mail) {
    $null=Add-Reply 200 $mail
    Invoke-ProbePolling Graph
    Assert ($checks.GraphMail -eq 'Passed' -and $result.GraphMessageId -eq 'verified' -and $null -ne $result.DeliverySeconds) 'Valid candidate failed verification.'
}
$WorkerRole='GraphMail'; $graphBase='https://graph.microsoft.com/v1.0/users/'; $graphToken='offline-token'
$MailboxId='11111111-1111-1111-1111-111111111111'; $testId=[guid]::NewGuid().ToString()
$subject="SMTP-MAILFLOW-TEST $testId"; $body="Mail flow verification ID: $testId"
$sender=[Net.Mail.MailAddress]'sender@fixture.invalid'; $recipient=[Net.Mail.MailAddress]'mailbox@fixture.invalid'
$RequireInternetMessageId=$true; $RequestTimeoutSeconds=2; $TimeoutSeconds=3; $PollIntervalSeconds=1
$mail=@{id='verified';subject=$subject;body=@{contentType='text';content=$body};from=@{emailAddress=@{address=$sender.Address}};toRecipients=@(@{emailAddress=@{address=$recipient.Address}});receivedDateTime=[datetimeoffset]::UtcNow.ToString('o');internetMessageId='<sample@fixture.invalid>'}
$events=[Collections.Generic.List[object]]::new()
$handler=[MonitorGraphFixtureHandler]::new()
$GraphMailContext=@{Client=[Net.Http.HttpClient]::new($handler)}
$GraphMailContext.Client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
try {
    Reset-Run
    $null=Add-Reply 200 @{access_token='fixture';expires_in=3600}
    $token=Get-AppToken -ApplicationId ([guid]$MailboxId) -AuthorityTenantId ([guid]$MailboxId) -Resource https://graph.microsoft.com -Secret (ConvertTo-SecureString 'offline' -AsPlainText -Force) -GraphContext $GraphMailContext
    Assert ($token -eq 'fixture' -and $handler.Methods[0] -eq 'POST' -and -not $handler.Bearer[0]) 'Token exchange changed or sent a Graph bearer to Entra.'

    foreach ($case in @(
        @{Data=@{value=@()};Expected='Passed'}
        @{Data=@{value=@(@{id='message'})};Expected='Passed'}
        @{Data=@{};Expected='Failed'}
        @{Data=@{value=@{id='message'}};Expected='Failed'}
    )) {
        Reset-Run
        $null=Add-Reply 200 $case.Data
        Test-GraphInbox
        Assert ($checks.GraphMailAccess -eq $case.Expected) 'Inbox access must return a collection, including an empty one.'
    }

    Reset-Run
    $null=Add-Reply 200 @{value=@(@{id='other';subject='unrelated'},@{id='verified';subject=$subject})}
    $sent=[datetimeoffset]::UtcNow.AddMilliseconds(-2310)
    $result.SmtpStartedUtc=$sent.ToString('o')
    $before=([datetimeoffset]::UtcNow-$sent).TotalSeconds
    Expect-Found $mail
    $after=([datetimeoffset]::UtcNow-$sent).TotalSeconds
    Assert ($result.GraphVisibleSeconds -ge $before-0.001 -and $result.GraphVisibleSeconds -le $after+0.001) 'Visibility time rounded to a whole second.'
    Assert ($handler.Paths.Count -eq 2 -and $handler.Paths[0].Contains('$select=id,subject') -and $handler.Paths[1].Contains('/messages/verified?') -and $handler.Bearer[-1]) 'Recent Inbox queried unrelated bodies.'

    Reset-Run
    $null=Add-Reply 200 @{value=@(@{id='other';subject='unrelated'});'@odata.nextLink'='https://unexpected.invalid/page'}
    $null=Add-Reply 200 @{value=@(@{id='verified'},@{id='verified'})}
    Expect-Found $mail
    Assert ($handler.Paths.Count -eq 3 -and $handler.Paths[1].Contains("subject eq '$subject'") -and $handler.Paths[2].Contains('/messages/verified?')) 'Older mail fallback or continuation confinement failed.'

    Reset-Run
    $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddMilliseconds(300)
    $null=Add-Reply 200 @{value=@(@{id='verified';subject=$subject})}
    $wrong=$mail.Clone();$wrong.body=@{contentType='text';content="Changed text $testId"}
    $null=Add-Reply 200 $wrong
    Invoke-ProbePolling Graph
    $diag=$events | Where-Object Code -eq VerificationMismatch
    Assert ($checks.GraphMail -eq 'Mismatch' -and -not $result.GraphMessageId -and $diag.Details.Fields.GuidMatches -eq $true -and $diag.Details.Fields.BodyMatches -eq $false) 'Mismatch was lost or admitted for cleanup.'

    Reset-Run
    $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddMilliseconds(300)
    $null=Add-Reply 200 @{value=@()}
    Invoke-ProbePolling Graph
    Assert ($checks.GraphMail -eq 'Timeout' -and $handler.Paths.Count -eq 1 -and ($events | Where-Object Code -eq SearchResult).Details.Candidates -eq 0) 'Empty Inbox counted as verification or lacked diagnostics.'

    Reset-Run
    $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddMilliseconds(300)
    $reply=Add-Reply 429 @{error=@{code='TooManyRequests'}}
    $reply.Headers.RetryAfter=[Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(60))
    Invoke-ProbePolling Graph
    Assert ($checks.GraphMail -eq 'Failed' -and $handler.Paths.Count -eq 1 -and ($events | Where-Object Code -eq RetryAfter).Details.DelaySeconds -eq 60) 'Throttled lookup ignored Retry-After or worker deadline.'

    Reset-Run
    $null=Add-Reply 403 @{error=@{code='ErrorAccessDenied'}}
    Invoke-ProbePolling Graph
    Assert ($checks.GraphMail -eq 'Failed' -and $handler.Paths.Count -eq 1) 'Access denial kept the poll alive.'

    foreach ($limit in @('RequestTimeoutSeconds','WorkerBudget')) {
        Reset-Run
        $RequestTimeoutSeconds=1
        if ($limit -eq 'WorkerBudget') { $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddMilliseconds(300) }
        else { $GraphMailContext.DeadlineUtc=[datetimeoffset]::UtcNow.AddMilliseconds(1500) }
        $reply=[Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
        $reply.Content=[MonitorGraphSlowBody]::new()
        $handler.Replies.Enqueue($reply)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        Invoke-ProbePolling Graph
        $timeout=$events | Where-Object Code -eq RequestTimeout
        Assert ($checks.GraphMail -eq 'Timeout' -and $timeout.Stage -eq 'RecentInbox' -and $timeout.Details.Limit -eq $limit -and $handler.LastToken.IsCancellationRequested -and $clock.Elapsed.TotalSeconds -lt 5) 'Streaming response body exceeded its budget or lost its timeout reason.'
    }
    Assert (-not $handler.Replies.Count) 'Unused test reply.'
} finally { $GraphMailContext.Client.Dispose() }
Write-Host 'GraphMail deadlines, bounded body reads, lookup fallbacks and exact verification passed.'
