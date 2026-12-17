# MailFlow Monitor 4.6.1 operations guide

MailFlow Monitor checks authenticated SMTP submission and Exchange Online mailbox services. Three optional PowerShell workers independently query tenant-wide pending messages, transport activity and quarantine activity using Microsoft Graph Message Trace. An optional DNS worker checks MX, SPF and DMARC records for the configured domains. The status page is static HTML with embedded JavaScript. The page includes the sanitized run history. The browser calculates the historical statistics and renders the charts and paginates the failed-test history locally.

[Open the interactive sample dashboard](../example-status.html) · [Test guide](../example-status.html#test-help) · [4.5.0 desktop preview](../screenshots/MailFlow-Monitor-v4.5.0-desktop.png) · [4.5.0 mobile preview](../screenshots/MailFlow-Monitor-v4.5.0-mobile.png). All sample measurements are synthetic; the screenshots illustrate the existing mail-flow views.

## 1. Upgrade to 4.6.1

**From 4.6.0.** Install all scripts and the complete `lib/` directory together. Check that `[Trace] StuckAfterMinutes` is between 5 and 60, then run `Test-MailServices.ps1 -ValidateOnly`. Review the published directory for any older permission reports or backups and move them to private storage. See the [4.6.1 release notes](RELEASE-4.6.1.md).

**From 4.5.0.** Keep the private `config.ini`, credentials, retained reports and scheduler. Replace the application scripts and complete `lib/` directory, including `DnsMonitoring.ps1` and `DnsResolver.cs`. Existing INI files without `[DNS]` leave DNS monitoring disabled. To enable it, add the section documented in section 6.2 and list the domains to monitor. DNS checks need access to the host's configured resolvers and no additional mailbox or trace application permissions. They have independent results and do not change delivery health, mailbox health or the scheduled exit code. The existing dashboard views remain; the DNS view contains results and help only. All application settings stay in the INI. Update pinned inline script or style hashes after deployment if your web server uses them.

**From 4.4.5.** Queue collection now covers messages received in the last 60 minutes, and transport collection covers the last 15 minutes. Existing configuration and credentials still apply. The 30-minute pending-age threshold is assessed by the queue worker. Prior transport cursor files are no longer read or updated. Retained reports remain readable; historical full-queue counts and current one-hour counts have different scopes and are not compared as a continuous trend. Install the complete `lib/` directory together.

**From 4.4.4.** Install the release scripts and complete `lib/` directory, then run the monitor to publish the dashboard help bubbles. Use your existing `config.ini` and retained reports. Update pinned inline script or style hashes for the new page when your web server uses them.

**From 4.4.3.** Keep your deployed `config.ini`, scheduler and private `log/` directory. Install the release scripts and complete `lib/` directory. The next run rebuilds the history and the failed-check log from the retained reports. Update pinned dashboard script or style hashes after deployment if your web server uses them.

**From 4.4.2.** Keep your deployed `config.ini`, scheduler and private `log/` directory. Install the updated scripts and the complete `lib/` directory. On the next run, the publisher uses your monitoring settings in the Help guide and applies the new dashboard spacing. If your web server pins inline script or style hashes, update both for the new page.

**From 4.4.1.** Keep your deployed `config.ini`, scheduler and private `log/` directory. Replace the application scripts and the complete `lib/` directory together. The next run publishes the dashboard Help link. If your web server pins the hash of the inline script or style, update the affected hashes when deploying the new page.

**From 4.4.0.** Keep your deployed `config.ini`, private `log/` directory and cron entries. Install the release scripts and complete `lib/` directory together. The next publication adds the dashboard tabs. The tenant queue scan uses the existing trace credentials and configured timeouts. If your web server pins the dashboard script hash, update it using section 9.

**From 4.3.0.** Keep your private `config.ini`, `log/` and scheduler. Install the release scripts and complete `lib/` directory together. The dashboard uses the configured site header as its heading. The independent tenant-wide pending count is available on the first complete scan. The first interval poll covers one configured monitoring interval and establishes the baseline for subsequent rechecks. Older hourly results remain available as historical data. The new transport counts use the existing trace app and permissions. Update any Content Security Policy hash pinned to the embedded dashboard script (section 9).

**From 4.2.4.** Keep your existing private `config.ini`, `log/` and scheduler. Replace the scripts and the complete `lib/` directory. With `[Trace] Enabled=true`, the next run switches the two trace workers from synthetic probes to tenant-wide recipient delivery counts. The existing separately consented trace app supplies the read access. Review who can see the dashboard and its public JSON now that these surfaces include organization-wide volumes. New transport history starts with the first complete interval. New quarantine history starts with the first complete hourly collection. The dashboard retains older synthetic probe history under **Legacy synthetic probes** for periods that contain it. Update any CSP hash covering the embedded dashboard script (section 9).

**From 4.2.3 or 4.2.2.** Install the updated scripts and the complete `lib/` directory together. Preserve the deployed `config.ini`, private `log/` directory and cron entries. The next scheduled run publishes the updated dashboard and rebuilds the public history. If you pin the dashboard script with a Content Security Policy hash, update it as described in section 9.

**Trace diagnostics introduced in 4.2.3.** Keep your private `config.ini`, `log/` directory and cron entries. Install the release scripts and the complete `lib/` directory. To troubleshoot the trace app independently, run the Message Trace API diagnostic in section 10 using your existing configuration.

**From 4.2.1.** Install the release scripts and the complete `lib/` directory. Keep your existing `config.ini`, cron entries and `log/` directory. The first coordinated run applies the retention rules in section 9 to existing files. The next daily rotation archives the existing continuous log intact.

**From 4.2.0.** Keep your private `config.ini` and `log/`. Install the release scripts and the complete `lib/` directory together. The next scheduled run rebuilds the live HTML with embedded history from your existing reports. Verify the footer reads **4.6.1** after reloading the page. If your web server uses script hashes, update the allowed dashboard script hash (section 9).

**From 4.1.1.** Install the new application files, including the new `lib/sekura.css` stylesheet and the rest of `lib/`. Keep your private `config.ini` and `log/` directory. Your existing monitoring history and branding settings carry over to the next published dashboard.

**From 4.1.0.** Keep your private `config.ini` and `log/` directory. Install the updated application files. The release introduced latest transport observations. Open the Tenant mail flow tab to see current measurements.

**From 4.0.0.** Keep your private `config.ini` and `log/` directory. Replace the application files, including the complete `lib/` directory. The next publication generates the new layout from your existing history. The runtime supports the old INI. Add the optional `[Branding]` section to restore your organization’s name, or to customize the title, logo, footer and colors. Before running the administrative helpers, set `[Administration] ScopeName` to the name of your **existing** dedicated scope or pass it explicitly. For the permissions diagnostic also supply your mailbox app’s enterprise application object ID. See sections 6 and 7. Validate the configuration with `pwsh -NoProfile -File ./Test-MailServices.ps1 -ValidateOnly`.

**From 3.10.0.** Also account for the v4 worker and trace settings.

1. Stop the old cron job or scheduled task and ensure the previous execution has finished. Back up your private `config.ini` and log directory.
2. Extract this release into a temporary directory. Replace the application scripts, complete `lib` directory, `deploy`, tests and documentation. Do **not** overwrite the existing real `config.ini` or delete `log/`. Restore existing file ownership and access controls.
3. Existing mailbox permissions and INI settings continue to work. Trace monitoring defaults to disabled. Do not recreate working permissions merely to upgrade. Add the optional `[Trace]` and `[Workers]` sections from `config.example.ini` if desired.
4. Run `pwsh -NoLogo -NoProfile -File ./Test-MailServices.ps1 -ValidateOnly` using the runtime account. This only checks configuration. Run a live test separately, inspect `log/latest.json`, and review the public files.
5. For the new transport and quarantine checks, complete section 5 before enabling Trace. Resume cron after verification. Do not run two installations against the same log or publication directory.

The included administrative helpers are the supplied `Set-MonitorMailbox.ps1` and `Reset-ExoMonitorPermissions.ps1`, updated for v4. They operate on the mailbox application only. The optional `-ConfigPath` argument reads its identity from the v4 INI and does not change the trace application's consent or credentials. Both helpers require an administrative EXO connection and default to preview (no writes without `-Apply`).

## 2. Monitoring architecture

### End-to-end delivery and Exchange service status

**End-to-end status** is the headline result. The monitor checks that SMTP accepted the synthetic message and that both Graph Mail and IMAP verified the same probe in the destination Inbox. A completed run is Operational when both stages pass. If SMTP accepts the message but either verification is missing, the end-to-end test is Degraded. The dashboard identifies any protocol that verified receipt. If SMTP fails to submit, the test is Failed. The **Delivery to mailbox** KPI uses the Graph-reported message receipt timestamp. Graph can supply the delivery duration while IMAP verification is still missing. An IMAP-only observation has no Graph receipt timestamp.

**Overall service status** summarises 12 Exchange Online mailbox checks. These cover Graph authentication, Inbox access and probe verification, IMAP authentication and probe verification, mailbox cleanup, and create/verify/delete for calendar and contacts. Their individual outcomes determine the Exchange status. For example, if both protocols verify delivery but the contact deletion fails, end-to-end delivery is Operational and Exchange services are Degraded (11 of 12 passed).

The six transport checks and two quarantine checks have their own group statuses and stay visible in history. Both headline calculations exclude these eight checks and the optional per-domain DNS results. DNS also stays outside the existing mail-flow performance and failure history. The scheduled monitor exit code and last successful delivery timestamp follow the end-to-end result. For independent alerts, read `EndToEnd.Status` and `ExchangeServices.Status` in `status.json`. The top-level `Status` follows end-to-end delivery on completed runs and reports monitor failure if execution or publication fails. For trace alerts read the transport and quarantine entries under `Groups` or `Checks`. When a watchdog interrupts a run, the dashboard identifies the interruption and marks unassessed results as unknown.

### Worker responsibilities

| Worker | Starts | Default hard limit | Responsibility |
|---|---|---:|---|
| SMTP | Immediately | 45 s | Authenticated STARTTLS submission of one uniquely identified message |
| Calendar | Immediately | 90 s | Create, retrieve, verify, delete and confirm absence of synthetic appointment |
| Contacts | Immediately | 90 s | Create, retrieve, verify, delete and confirm absence of synthetic contact |
| Transport (optional) | Immediately | 120 s | Count recipient deliveries received in the last 15 minutes, assess failure rate and sample connector/defer details |
| TenantQueue (optional) | Immediately | 120 s | Count messages received in the last hour that are still reported pending; measure pending-recipient ages and assess the age threshold |
| Quarantine (optional) | Immediately | 120 s | Independently count tenant recipient deliveries classified as quarantined or filtered as spam in the observation hour |
| DNS (optional) | When enabled and due | 120 s | Check the configured domains' MX, SPF and DMARC records with bounded concurrency; reuse a valid private snapshot between due runs |
| GraphMail | After SMTP worker completes | 350 s | App-only authentication, Inbox read and unique message verification |
| IMAP | After SMTP worker completes | 350 s | App-only OAuth, read-only Inbox and independent message verification |
| Cleanup | After both mail workers complete or time out | 60 s | Re-read and delete only the verified Graph probe, independently of IMAP success |

SMTP, calendar, contacts, DNS and the three trace workers do not depend on each other. Graph and IMAP poll independently after submission; if submission fails, their authentication/access checks can still run, but message verification is skipped. Cleanup requires successful SMTP and Graph verification, **not** IMAP success. It waits for the IMAP worker to finish or time out so it does not delete the probe prematurely. It verifies the returned message ID, exact GUID, subject, body, sender and recipient before deleting. It uses ordinary Graph deletion, not a bulk purge. Calendar and contacts use only the created item's ID and a unique marker; the appointment has no attendees.

The coordinator owns the run GUID, starts workers, reads their private checkpoints, combines results and appends their logs to the continuous log. Each worker writes its private checkpoint and log. Queue and transport snapshots use the same run-start cutoff with independent receipt windows. There is one public publication per coordinated execution, after completed or timed-out workers are collected. A worker timeout does not block unrelated checks. A separate outer watchdog imposes `MaxRunSeconds` (540 seconds by default); the coordinator reserves the final 30 seconds for collection/publication. A hung worker is killed independently; a hung coordinator is terminated with its process tree. If the entire coordinator is interrupted, the outer watchdog publishes an interrupted result rather than inferring success from incomplete checkpoints. The Linux recovery mechanism only targets identifiable monitor processes using the same script/configuration/account; do not use general `killall pwsh` commands. Forced termination can leave synthetic items or private checkpoints behind; inspect the run GUID before any manual cleanup.

## 3. Prerequisites and identities

- Runtime: PowerShell 7.2 or newer (use a currently supported release), Linux or Windows, system certificate trust, DNS and `chmod` on Unix. Runtime needs no EXO or Graph PowerShell modules, administrator credentials or interactive EXO session.
- Network: TCP 443 to `login.microsoftonline.com` and `graph.microsoft.com`, TCP 993 to `outlook.office365.com`, TCP 587 to your configured authenticated STARTTLS server.
- Optional DNS checks: UDP and TCP 53 to the DNS resolvers configured on the monitoring host. The DNS worker uses the system resolver configuration and does not require a separate PowerShell DNS module or application credential.
- Setup: Windows PowerShell 5.1 or later with a current ExchangeOnlineManagement module that supports REST-based connections and Application RBAC cmdlets. The trace first-party service provisioning procedure also uses Microsoft Graph PowerShell, on the **administrative** computer only.
- Dedicated monitoring mailbox: your configured address (e.g. `monitor@example.com`), with a working Exchange Online Inbox, calendar, contacts and IMAP enabled. SMTP can use a different authorized sender. Use the same target SMTP address and directory object ID in the INI.

| Credential | API / permission | Scope |
|---|---|---|
| SMTP username/password | Authenticated STARTTLS | Configured SMTP server |
| Mailbox app `[Entra]` | Exchange Application RBAC `Application Mail.ReadWrite`, `Application Calendars.ReadWrite`, `Application Contacts.ReadWrite` | Exactly one mailbox |
| Same mailbox app | Office 365 Exchange Online `IMAP.AccessAsApp` application permission + explicit mailbox FullAccess | Explicitly granted mailbox only |
| Separate trace app `[Trace]` (optional) | Microsoft Graph `ExchangeMessageTrace.Read.All` application permission | **Tenant-wide trace metadata** |

Do not grant unscoped Graph Mail/Calendar/Contacts application permissions in Entra to the mailbox app. Direct Entra grants are additive to Exchange RBAC. IMAP FullAccess allows modification even though the monitor opens Inbox read-only. The trace app has no mailbox roles or IMAP permissions; the mailbox RBAC scope cannot restrict the trace API. When enabled, the trace workers read organization-wide trace metadata. They retain aggregate values. Message subjects, addresses, trace IDs, event text and connector names from tenant traffic stay out of the public HTML and JSON. Keep it separate, restrict credential access and review consent. No quarantine release/delete or on-premises queue permissions are used.

### Which ID goes where?

| Value | Location |
|---|---|
| TenantId | Entra Overview / Directory (tenant) ID |
| ClientId | App registrations / Application (client) ID |
| SpObjectId | Enterprise applications / Object ID, **not** the app registration Object ID |
| Mailbox.ObjectId | Exchange `ExternalDirectoryObjectId` for the target mailbox (Entra user Object ID) |
| ClientSecret | Secret **Value**, not secret ID |

## 4. Set up the mailbox application (one-time, new installations)

### 4.1 Register the app

In [Entra admin center](https://entra.microsoft.com), go to **App registrations → New registration**. Name it `MailFlow-Monitor`, choose single tenant, no redirect URI. Record tenant and client IDs. Remove default delegated `User.Read` and do not add direct Graph mail/calendar/contact permissions. If reusing an app, inspect and remove actual unintended consent grants as well as requested permissions.

Create a client secret and copy its value to the protected `[Entra] ClientSecret`, or register an RSA certificate and use `Authentication=Certificate`, `CertificateThumbprint` and a private key accessible to the runtime account. The implementation searches the account/machine certificate stores for the private key; verify the store support on your platform. Client-secret mode is the documented Linux deployment example. Do not upload a private key to Entra.

Under **API permissions → Add a permission → APIs my organization uses → Office 365 Exchange Online → Application permissions**, add `IMAP.AccessAsApp`. Grant admin consent. Locate the Enterprise application Object ID.

### 4.2 Connect and create scope

Use an account with administrative Exchange RBAC permissions. The examples below use `Cloud` prefix so they can coexist with on-premises Exchange cmdlets. If connected without a prefix, remove `Cloud` from each imported cmdlet noun (e.g. `Get-CloudMailbox` becomes `Get-Mailbox`). The connection commands are not renamed.

```powershell
Install-Module ExchangeOnlineManagement -Scope CurrentUser
Connect-ExchangeOnline -Prefix Cloud
Get-ConnectionInformation -ModulePrefix Cloud

$ErrorActionPreference = 'Stop'
$Mailbox = 'monitor@example.com'
$AppId = '<APPLICATION-CLIENT-ID>'
$SpObjectId = '<ENTERPRISE-APPLICATION-OBJECT-ID>'
$Scope = 'EXO-MailFlow-Monitor-Scope'
$Target = Get-CloudMailbox -Identity $Mailbox
$TargetId = [guid]$Target.ExternalDirectoryObjectId
if ($TargetId -eq [guid]::Empty) { throw 'Mailbox object ID missing' }
$Filter = "ExternalDirectoryObjectId -eq '$TargetId'"
$Matches = @(Get-CloudRecipient -Filter $Filter -ResultSize Unlimited)
if ($Matches.Count -ne 1 -or [string]$Matches[0].ExternalDirectoryObjectId -ne $TargetId.ToString('D')) {
    throw 'Scope must match exactly the intended mailbox'
}
# New deployment only; reuse existing registrations/scopes on upgrade.
New-CloudServicePrincipal -AppId $AppId -ObjectId $SpObjectId -DisplayName 'MailFlow-Monitor'
New-CloudManagementScope -Name $Scope -RecipientRestrictionFilter $Filter
foreach ($Role in @('Application Mail.ReadWrite','Application Calendars.ReadWrite','Application Contacts.ReadWrite')) {
    New-CloudManagementRoleAssignment -Name ('MailFlow-' + ($Role -replace '^Application ','')) `
        -App $SpObjectId -Role $Role -CustomResourceScope $Scope
}
```

On an existing deployment, enter the actual scope name in `[Administration] ScopeName`. The dashboard upgrade requires no permission changes.

### 4.3 Explicit IMAP grant and verification

```powershell
$ExoSp = Get-CloudServicePrincipal -Identity $SpObjectId
# Grant only if the direct permission is missing.
Add-CloudMailboxPermission -Identity $Mailbox -User $ExoSp.Identity -AccessRights FullAccess
Set-CloudCASMailbox -Identity $Mailbox -ImapEnabled $true

Test-CloudServicePrincipalAuthorization -Identity $SpObjectId -Resource $Mailbox |
    Format-Table RoleName,GrantedPermissions,AllowedResourceScope,InScope -AutoSize
Get-CloudMailboxPermission -Identity $Mailbox -User $ExoSp.Identity
Get-CloudCASMailbox -Identity $Mailbox | Format-List ImapEnabled
Get-CloudManagementScope -Identity $Scope | Format-List Name,RecipientFilter
Get-CloudRecipient -Filter $Filter -ResultSize Unlimited | Format-Table PrimarySmtpAddress,ExternalDirectoryObjectId
Write-Host "[Mailbox]`nAddress=$Mailbox`nObjectId=$TargetId"
```

All three ReadWrite roles should return `InScope=True` for the named scope; the filter should match one mailbox, and IMAP should have explicit FullAccess. Previously granted IMAP access to retired monitoring mailboxes must be removed separately. No second-mailbox test is required or performed by the monitoring application. Exchange permission changes may take 30 minutes to two hours to propagate to live API requests; the administrative test bypasses the authorization cache.

## 5. Enable Exchange Online transport and quarantine (optional)

### 5.1 Create the separate app and consent

1. Create a second single-tenant app registration, e.g. `EXO-MailFlow-Trace`. Copy its Application (client) ID.
2. In **API permissions → Add a permission → Microsoft Graph → Application permissions**, select `ExchangeMessageTrace.Read.All`. Grant admin consent. This is tenant-wide message-trace access, not mailbox content access.
3. Create its own secret or certificate. Do not reuse the mailbox app credentials. Do not assign Mail.ReadWrite, IMAP.AccessAsApp, Exchange Administrator or mailbox FullAccess to the trace app.
4. Ensure the Microsoft first-party Message Trace service principal is provisioned in the tenant. Run the following separately on an administrative machine as an appropriately authorized Entra admin. Do not confuse this Microsoft app ID with your trace app ID. No such administrative consent is needed on the Linux runtime machine.

```powershell
Install-Module Microsoft.Graph.Applications -Scope CurrentUser
Connect-MgGraph -Scopes 'Application.ReadWrite.All'
$FirstPartyApp = '8bd644d1-64a1-4d4b-ae52-2e0cbf64e373'
$Existing = @(Get-MgServicePrincipal -Filter "appId eq '$FirstPartyApp'")
if ($Existing.Count -eq 0) {
    New-MgServicePrincipal -AppId $FirstPartyApp
} elseif ($Existing.Count -eq 1) {
    $Existing | Format-List Id,AppId,DisplayName
} else { throw 'Unexpected first-party service principal result' }
Disconnect-MgGraph
```

Provisioning/consent may take time to become effective. See the [Microsoft Message Trace API documentation](https://learn.microsoft.com/en-us/graph/api/messagetracingroot-list-messagetraces?view=graph-rest-1.0) for tenant prerequisites and throttling. Verify the app and consent in Entra before proceeding. No EXO RBAC scope is created for the trace app.

### 5.2 Configure and run

Add to the existing INI (merge into a single section if one exists):

```ini
[Trace]
Enabled=true
ClientId=<SEPARATE-TRACE-APPLICATION-CLIENT-ID>
Authentication=ClientSecret
ClientSecret=<TRACE-SECRET-VALUE>
CertificateThumbprint=
LookbackHours=48
VisibilityGraceMinutes=30
StuckAfterMinutes=30
LateAfterMinutes=5
MaxPages=5
MaxDetails=5
FailureRateWarningPercent=5
FailureWarningMinCount=5
```

TenantId is shared from `[Entra]`. Use a different ClientId; validation rejects reuse. `Enabled=false` disables all three trace workers; no trace credential is required in that mode. With certificate authentication clear the secret and configure the trace certificate's thumbprint.

Run `-ValidateOnly`, then a monitored execution. In `log/latest.json` inspect `TenantQueueQuery`, `TraceQuery` and `QuarantineQuery` for the outcome of each independent query. A complete transport or quarantine summary contains `Scope="Tenant"`, `Complete=true`, `WindowStartUtc`, `WindowEndUtc`, `CollectedUtc` and `Total`. `Total` counts recipient deliveries. A single message to several recipients can contribute several rows. For the queue in `status.json`, read `TenantQueue.PendingMessages`, `PendingRecipients`, `OldestPendingSeconds`, `AveragePendingSeconds` and `CollectedUtc`. A null `TenantQueue` means unavailable. Rolling summaries carry `WindowKind="Rolling"` and `LookbackMinutes` (60 for queue, 15 for transport).

### 5.3 What each worker measures

**Queue** checks messages received during the last 60 minutes. **Transport** checks recipient deliveries received during the last 15 minutes. Both use the coordinator's start time, truncated to a whole UTC second, as the exclusive cutoff. At 11:20, the queue covers 10:20 inclusive to 11:20 exclusive, and transport covers 11:05 inclusive to 11:20 exclusive. These are elapsed-time windows, including across midnight and daylight-saving transitions. Neither window grows after an overnight pause, failed run or restart.

| Observation | How to read it |
|---|---|
| Pending messages, last hour | Distinct message trace IDs received in the last hour with at least one recipient still reported pending. The worker requests only pending rows, reads every page and deduplicates messages and recipients. A message pending for three recipients counts as one message and three pending recipient deliveries. An incomplete scan leaves all queue measurements unavailable. |
| Oldest and average pending age | Age from receipt to collection for the pending recipients in the one-hour queue. Average age is weighted by recipient deliveries. Both ages are unavailable when the complete queue is empty; counts are zero. These are pending ages, not completed-delivery latency. |
| Pending-age check | The queue worker owns `TransportPending`. It fails when at least one recipient in the one-hour queue reaches `StuckAfterMinutes` (default 30). Queue failure makes this check skipped because age is unassessed. The allowed range is 5 to 60 minutes. Choose a threshold below 60 minutes to give scheduled scans time to observe the problem before a message leaves the window. |
| Pending messages, last 15 minutes | Distinct message trace IDs received in the transport window with at least one recipient still pending. Repeated snapshots can observe the same message. These are not new messages since the previous run. |
| Delivery failure rate | Failed recipient deliveries divided by all visible recipient deliveries in the 15-minute transport window. The check flags an issue when both `FailureWarningMinCount` and `FailureRateWarningPercent` are reached (defaults 5 recipients and 5%). |
| Connector/deferred details | Up to `MaxDetails` eligible recipient deliveries from the 15-minute transport window, prioritizing pending and failed deliveries. The sample counts deferrals and connector, TLS, certificate, routing or smart-host indications in sampled failures or deferrals. Where trace events provide a delivery time, `LateAfterMinutes` sets the sampled latency threshold. |

**Interpreting trends.** Compare queue message counts and pending ages between successful snapshots of the same scope. A larger count indicates more pending messages within the receipt window; rising oldest or average age indicates that the currently observed pending recipients are older. A count can fall because messages leave the one-hour receipt window, even while still pending. Messages older than that window are outside this monitor's queue scope. At a ten-minute schedule, adjacent transport snapshots overlap by five minutes. The dashboard compares snapshots and shows daily peaks; it does not sum overlapping observations as unique deliveries. Legacy full-queue and since-last-run measurements remain historical data and do not provide a baseline for rolling-window deltas.

**Quarantine** continues to use the latest complete UTC receipt hour ending at least `VisibilityGraceMinutes` before the run. At 11:20 Swedish time with the default 30-minute grace, it checks arrivals from 09:00 to 10:00. It counts quarantined and spam-filtered recipient deliveries and calculates the quarantine rate. Quarantine volume is informational. Quarantine, transport and queue run independently.

**Visibility and coverage.** Graph can publish traces after a run has finished. Repeated rolling windows can pick up late-visible records while their receipt timestamps remain within the window; records appearing only after leaving it are outside the collection scope. These observations are based on message trace and can lag the live queue. For connector details use the Exchange admin center's queued messages report. For current held items and release requests use Microsoft Defender quarantine. [Message trace FAQ](https://learn.microsoft.com/en-us/exchange/monitoring/trace-an-email-message/message-trace-faq) · [Queued messages report](https://learn.microsoft.com/en-us/exchange/monitoring/mail-flow-reports/mfr-queued-messages-report) · [Quarantine in Microsoft Defender](https://learn.microsoft.com/en-us/defender-office-365/quarantine-admin-manage-messages-files)

**Failures and restarts.** A fully read empty window produces measured zero counts. Failure or incomplete pagination makes that window unavailable, rather than publishing a partial count or zero. The next run queries its own 60- or 15-minute window. There is no catch-up scan or saved transport cursor. Existing cursor files from previous versions are ignored and may be removed during an operator's normal log maintenance. A failed optional detail query can degrade the transport group while preserving complete list counts. End-to-end delivery and Exchange mailbox health remain independent.

Graph returns up to 5,000 recipient rows per page. Queue, transport and quarantine each use one receipt window and follow its pagination chain, bounded by `MaxPages` (default 5), request timeouts and the worker deadline. The queue usually needs one list request when its pending rows fit on one page. High-volume installations can raise `MaxPages` within the supported configuration range after measuring their actual traffic; user count alone does not determine trace volume. The worker publishes counts only after all pages finish. A 429 response records a private backoff for the affected worker. `LookbackHours` controls only the standalone probe diagnostic. [Graph Message Trace limits and paging](https://learn.microsoft.com/en-us/graph/api/messagetracingroot-list-messagetraces?view=graph-rest-1.0)

### Diagnose a tenant queue timeout

Find the run ID in the private `log/MailFlow-Monitor.log`. The queue worker records token acquisition, the window and page number as each request starts, and elapsed milliseconds as each page completes. `ScanIncomplete` records how many windows finished and how many requests were issued. `RequestTimeout` identifies the affected window and page, its elapsed time and the configured request limit. `ScanDeadline` lists the requests still outstanding when the scan budget expired. `TokenTimeout` points to authentication. A hard termination records whether the individual worker or the coordinator reached its limit. If a worker is killed before it writes its final checkpoint, the continuous log can contain more detail than `latest.json`.

```powershell
Select-String -LiteralPath ./log/MailFlow-Monitor.log -Pattern 'TenantQueue' |
    Select-Object -Last 40 | ForEach-Object { $_.Line }
```

`[Monitoring] RequestTimeoutSeconds` limits an individual HTTP request. `[Workers] TenantQueueMaxSeconds` includes process startup, authentication, paging and result processing. The queue worker reserves five seconds to save its result before the earlier of its own deadline and the coordinator deadline. Any incomplete scan displays **Unavailable**. A count of **0** means every page of the one-hour window completed and no messages received in that window were reported pending.

### Diagnose a GraphMail timeout after Inbox access passes

`GraphAuthentication` records token acquisition. `GraphMailAccess` checks whether Graph can read the Inbox message list. `GraphMail` looks for this run’s exact subject and then reads the candidate by ID to verify its fields. A passing IMAP check confirms the message reached the monitored Inbox. End-to-end delivery requires both readers. Cleanup requires Graph verification to identify the item for deletion.

Version 4.4.2 introduced a lookup that checks the 50 most recent Inbox entries using only IDs and subjects. If the probe is still unverified and the Inbox may extend beyond that page, it also queries by exact subject. Only matching candidates get a full read. The worker bounds each HTTP request, including the response body, by the smaller of the configured request timeout and the time left. Polling uses the earlier of `[Monitoring] TimeoutSeconds` and the worker deadline, with five seconds reserved before forced termination to save the checkpoint.

The coordinator appends a worker’s log entries together when collecting its result, so lines from different workers can appear out of timestamp order. To inspect one completed run, substitute its ID for the placeholder.

```powershell
$runId = '<run GUID>'
Select-String -LiteralPath ./log/MailFlow-Monitor.log -SimpleMatch "[$runId]" |
    ForEach-Object { $_.Line } |
    Where-Object { $_ -match 'GraphMail|"Service":"Graph"|MailCleanup' }
```

| Private diagnostic | Interpretation |
|---|---|
| `RecentInbox / SearchResult` | Shows the attempt, rows examined, count of exact-subject candidates, and whether older entries may exist. Repeated successful polls with zero candidates mean Graph did not return a match in those polls. |
| `SubjectFilter / SearchResult` | Shows how many candidate IDs the exact-subject query returned. |
| `ReadCandidate / VerificationMismatch` | A candidate was read. The field flags identify which identity or content checks failed. |
| `RequestTimeout` | The named HTTP operation exceeded its remaining time. `Limit` identifies the request timeout, polling window or worker budget. |
| `PollingEnded` | Shows how many attempts ran and which deadline bounded polling. A hard termination by the coordinator instead appears as `Terminating timed-out GraphMail worker`. |

## 6. Configuration reference

Use `config.example.ini` as the full commented schema. Every setting is case-insensitive, one `key=value` per line; sections/keys must not be duplicated, comments on their own lines, no surrounding quotes. Passwords and secrets preserve text after the first `=`. Relative paths resolve from the config file directory. Protect the file as plaintext credential material.

| Section / setting | Default / purpose |
|---|---|
| SMTP.Server, Port | Your SMTP hostname and STARTTLS submission port (example `smtp.example.com:587`) |
| SMTP.Username, Password, FromAddress | SMTP credential and authorized sender in the format required by your SMTP service |
| SMTP.TimeoutSeconds | 30 s, SMTP client timeout |
| Mailbox.Address, ObjectId | Your monitoring mailbox address and its actual Entra object GUID. SMTP and IMAP use the address. Graph uses the GUID |
| Entra.TenantId, ClientId | Mailbox application and tenant IDs |
| Entra.Authentication | ClientSecret or Certificate; configure corresponding value |
| Verification.RequireInternetMessageId | Defaults to false. Both readers must see the same nonempty Message-ID. Set true to require the original SMTP Message-ID as well. Graph always verifies the GUID, sender, recipient, subject and body. |
| Monitoring.TimeoutSeconds, PollIntervalSeconds | 300 s, 10 s; per-mail-protocol polling window |
| Monitoring.RequestTimeoutSeconds | 20 s; individual request timeout |
| Monitoring.MaxRunSeconds | 540 s; entire watchdog deadline |
| Monitoring.StaleAfterSeconds | 900 s |
| Monitoring.StartTime, EndTime, IntervalMinutes | 07:00, 20:00, 10; schedule in the configured time zone used by the browser (does not configure cron or prohibit manual runs) |
| Monitoring.TimeZone | Europe/Stockholm by default. Set an IANA zone such as America/New_York or Asia/Kolkata, or UTC. This controls dashboard display, chart dates and schedule logic. Configure the scheduler’s own time zone separately. |
| Workers.*MaxSeconds | Individual process limits, listed in section 2 and template |
| Trace.* | Optional separate Graph app, observation-window grace, pending age, failure thresholds, page/detail caps and diagnostic lookback (section 5) |
| DNS.Enabled, Domains | Disabled by default. Comma-separated domain names; required when enabled, normalized and deduplicated, maximum 250 unique domains |
| DNS.IntervalMinutes | 15; minimum interval between due DNS observations, from 1 to 1440 minutes |
| DNS.TimeoutSeconds | 5; DNS query timeout, from 1 to 30 seconds |
| DNS.MaxConcurrency | 4; concurrent domains, from 1 to 16 |
| DNS.MaxRunSeconds | 120; DNS worker limit, from 10 to 600 seconds. Subject to the overall monitor deadline; there is no corresponding `[Workers]` DNS setting |
| Statistics.Enabled, RetentionDays | Enabled by default, with a 30-day public history window. Longer enabled windows also extend private run report retention (section 9) |
| Output.LogDirectory | `log` by default. Private monitor logs and reports follow the retention rules in section 9 |
| Output.StatusDirectory | status; used if HtmlOutputPath unset |
| Output.HtmlOutputPath | Optional full HTML filename; status.json and stats.json are alongside it |
| Output.RefreshSeconds | 120 |
| Administration.ScopeName | Dedicated EXO recipient management scope, read by administrative helpers |
| Administration.SpObjectId | Mailbox enterprise application object ID. The permissions diagnostic requires it here or via `-SpObjectId`. Set/reset helpers can resolve it from the client ID |

Maintain enough overall time for SMTP + the slower of Graph/IMAP + cleanup + publication. The default 540-second limit fits the ten-minute schedule. A larger per-worker limit does not override the outer watchdog. Set the cron schedule and dashboard monitoring window consistently. The obsolete fixed expected calendar/contact names are accepted for compatibility but ignored; v4 creates unique objects.

### 6.1 Dashboard branding

Set public-facing values under `[Branding]` in your **private** `config.ini`. Only the generated HTML and public JSON belong in the status directory. The next monitor publication applies configuration changes. Start with `config.example.ini` for a new deployment. The release ZIP also includes a clean starter `config.ini`.

```ini
[Branding]
Name=Example University
Description=IT Operations
PageTitle=Mail services status
FooterText=Messaging Operations
LogoPath=
AccentColor=
HeaderColor=
HeaderTextColor=
DarkAccentColor=
DarkHeaderColor=
DarkHeaderTextColor=
```

`Name` and `Description` appear in the header. `PageTitle` sets the main heading and browser title. `FooterText` adds a footer label. `LogoPath` can point to an image you serve on the same site, for example `/assets/mailflow.svg`. Leave name, description and logo blank to omit the header. With the entire section omitted, the header reads **MailFlow Monitor**.

Color overrides accept six-digit hex values such as `#004791`. The three unprefixed keys set the light-theme accent, header/footer background and header/footer text colors. The `Dark` keys set their dark-theme equivalents. Blank values use the built-in palette. Set foreground and background together for readable contrast.

### 6.2 Domain DNS monitoring

DNS monitoring is optional. Omit `[DNS]` or leave `Enabled=false` to keep it disabled. Enable it by editing the private `config.ini`; the dashboard has no configuration panel, configuration example or editor.

```ini
[DNS]
Enabled=true
Domains=example.com,example.org,alerts.example.net
IntervalMinutes=15
TimeoutSeconds=5
MaxConcurrency=4
MaxRunSeconds=120
```

Use a comma-separated list of domain names, without URLs, mailbox addresses or ports. Internationalized domain names are normalized to their DNS form, and repeated names are deduplicated. Up to 250 unique domains are accepted. Run `-ValidateOnly` after editing the INI to check the settings without performing a DNS lookup.

The worker uses the monitoring host's configured DNS resolvers. It bounds queries by `TimeoutSeconds`, domain concurrency by `MaxConcurrency`, and the entire DNS worker by its own `MaxRunSeconds`. The global monitor deadline still applies. `MaxRunSeconds` belongs under `[DNS]`; it is independent of the mailbox and trace worker settings.

| Check | What the result covers |
|---|---|
| MX | Published MX records and the addresses of their targets, including recognition of a valid null MX. It does not submit a message or connect to a target SMTP service. |
| SPF | Published SPF record presence, uniqueness and supported term syntax. It does not evaluate an actual sender or recursively certify dependencies and lookup budgets. |
| DMARC | Applicable policy discovery and record validation. Explicit subdomain policies and inherited policies are evaluated by the resolver's bounded discovery process. A valid `p=none` is accepted. |

An invalid or missing required record is different from an unavailable lookup. A resolver timeout, incomplete discovery or exhausted worker deadline must not be interpreted as a missing policy or a healthy domain. Review the per-check outcome and recorded observation time. These checks describe DNS records; they do not prove that a particular message passed SPF or DMARC, or that mail was delivered.

**Scheduling and cached observations.** DNS runs inside the existing monitor schedule, with no separate daemon or cron entry. `IntervalMinutes` sets the minimum interval before another DNS observation is due. With a 15-minute DNS interval and a monitor that runs every 10 minutes, the next eligible run normally occurs about 20 minutes after the preceding observation. Runs between due checks reuse the private `dns-latest.json` cache in the log directory and retain the original DNS check time. Only complete assessments whose checks are Passed or Failed can be reused; unavailable or incomplete observations are retried on the next monitor run. Changing the domain list or DNS settings invalidates that cache. Cached timestamps are bounded, and the published expiry includes scheduler grace so a reused observation is not immediately stale. The displayed freshness must be read with the result; a failed refresh does not establish a healthy current observation.

The DNS panel lists the monitored domain names and sanitized check outcomes. It uses the existing dashboard layout and independent expand/collapse controls. DNS results do not alter end-to-end delivery, the twelve Exchange mailbox checks, mail-flow history, or the scheduled monitor exit code. Existing reports without DNS data remain readable.

**Public results and freshness.** `status.json` adds a `Dns` object containing `Enabled`, `Status`, `CheckedUtc`, `FinishedUtc`, `ExpiresUtc` and `Domains`. Each domain has its own status, observation time, `MX`, `SPF` and `DMARC` checks, and sanitized observed records. Checks expose an allowlisted code and explanation, duration and timestamp. Records expose type, name and value; the UI labels SPF and DMARC entries as TXT records. Application settings are not included. Alert integrations should check `Dns.ExpiresUtc` together with `Dns.Status`: the JSON is a saved snapshot, and an expired Operational observation is not current evidence of health. The browser marks an expired DNS panel **Unknown / stale** and preserves its last observed rows without changing the mailbox status. Disabled DNS displays **DNS monitoring is disabled.**

**Troubleshooting.** Confirm the runtime host can reach its configured DNS resolvers and inspect the private run report and DNS worker log. A timeout is a collection problem; it does not prove a record is absent. If the domain list is large, inspect how much work completed within the DNS worker limit before changing concurrency or timeouts. A 250-domain configuration limit is not a guarantee that every set of domains can complete within a particular worker budget. No mailbox permissions need to be broadened for DNS checks.

## 7. Administrative helpers — supplied and updated

**These are not runtime scripts and are not part of cron.** Run in an existing Windows PowerShell 5.1+ EXO admin session. Both use `lib/AdminConfig.ps1`; keep the complete library beside them. `-Prefix Cloud` is the default; use `-Prefix ''` for ordinary unprefixed EXO commands. `-ConfigPath` reads mailbox app metadata only and resolves its registered EXO service principal from the application ID. Supply your deployment’s scope name via the INI or the scope parameter. When running without an INI, supply the identities explicitly. If you omit `-ConfigPath`, the reset helper checks the local `config.ini` for output paths when present. For a configuration stored elsewhere, pass its path so the helper can check the public directory. The helpers refuse shared scopes/unexpected assignments and do not modify `[Trace]`, grant tenant-wide Graph roles, or perform a second-mailbox access test.

### 7.1 Rebuild existing mailbox permissions

Only if necessary (e.g. persistent authorization discrepancy), stop the monitor. Verify correct tenant, registered mailbox SP and scope. Preview:

```powershell
Connect-ExchangeOnline -Prefix Cloud
.\Reset-ExoMonitorPermissions.ps1 -ConfigPath .\config.ini
```

Review the proposed changes, then explicitly apply:

```powershell
.\Reset-ExoMonitorPermissions.ps1 -ConfigPath .\config.ini -Apply
# If explicitly authorized, also recreate the target's direct IMAP grant:
.\Reset-ExoMonitorPermissions.ps1 -ConfigPath .\config.ini -Apply -RecreateImap
```

Use one Apply invocation, not both. The script saves a private snapshot and log under `[Output] LogDirectory/permissions-rebuild` by default, removes existing monitor-owned read/read-write assignments and its dedicated scope, recreates the single-mailbox scope and three ReadWrite assignments, verifies/enables target IMAP and checks direct FullAccess. It retains the SP registration and Entra permissions. Existing mailbox-app permissions may be temporarily unavailable while rebuilding or propagating. Unexpected/partial failures require inspection of the saved snapshot; no automatic rollback. This does not revoke grants on other mailboxes. Do not reset trace permissions with this helper.

### 7.2 Change the monitored mailbox

Stop the scheduled monitor; save the old `[Mailbox]` settings and the old scope filter. Confirm the new target has a mailbox and that its primary SMTP address is correct. Preview then apply (use `-EnableImap` on both invocations if the new mailbox requires IMAP enablement and policy permits it):

```powershell
Connect-ExchangeOnline -Prefix Cloud
.\Set-MonitorMailbox.ps1 -ConfigPath .\config.ini -Mailbox 'new-monitor@example.com'
.\Set-MonitorMailbox.ps1 -ConfigPath .\config.ini -Mailbox 'new-monitor@example.com' -Apply
```

When the requested address matches the configured mailbox, its directory object ID must also match. Supply a different primary address with `-Mailbox` for an intentional switch. The helper replaces the filter on the existing dedicated scope, grants new explicit IMAP FullAccess if missing, verifies the scope and RBAC, and prints the new mailbox settings. It does not edit the INI automatically. If the scope or required roles are missing, use the initial setup/reset procedure before switching. Update the real INI with the printed address/GUID. Reconfirm `SMTP.FromAddress` authorization; it is independent of the mailbox recipient.

Manual commands if not using the helper (verify scope is dedicated, record old filter and verify the registered app first):

```powershell
$Mailbox = 'new-monitor@example.com'
$Scope = 'EXO-MailFlow-Monitor-Scope'
$SpObjectId = '<MAILBOX-ENTERPRISE-APPLICATION-OBJECT-ID>'
$OldScopeFilter = (Get-CloudManagementScope -Identity $Scope).RecipientFilter
$TargetId = [guid](Get-CloudMailbox -Identity $Mailbox).ExternalDirectoryObjectId
if ($TargetId -eq [guid]::Empty) { throw 'Missing mailbox ID' }
$Filter = "ExternalDirectoryObjectId -eq '$TargetId'"
$Recipients = @(Get-CloudRecipient -Filter $Filter -ResultSize Unlimited)
if ($Recipients.Count -ne 1 -or [string]$Recipients[0].ExternalDirectoryObjectId -ne $TargetId.ToString('D')) { throw 'Scope must match one intended mailbox' }
$Sp = Get-CloudServicePrincipal -Identity $SpObjectId
Set-CloudManagementScope -Identity $Scope -RecipientRestrictionFilter $Filter
# Add only if the direct grant is missing:
Add-CloudMailboxPermission -Identity $Mailbox -User $Sp.Identity -AccessRights FullAccess
# Enable only if needed and approved:
Set-CloudCASMailbox -Identity $Mailbox -ImapEnabled $true
Test-CloudServicePrincipalAuthorization -Identity $SpObjectId -Resource $Mailbox
Get-CloudMailboxPermission -Identity $Mailbox -User $Sp.Identity
Write-Host "[Mailbox]`nAddress=$Mailbox`nObjectId=$TargetId"
```

**Retired mailbox cleanup:** changing the scope does not revoke earlier IMAP FullAccess. For each explicitly known former monitoring mailbox, confirm the grant belongs to this app and remove it only if no longer authorized:

```powershell
$OldMailbox = '<RETIRED-MONITORING-MAILBOX>'
$Sp = Get-CloudServicePrincipal -Identity $SpObjectId
Get-CloudMailboxPermission -Identity $OldMailbox -User $Sp.Identity
Remove-CloudMailboxPermission -Identity $OldMailbox -User $Sp.Identity -AccessRights FullAccess -WhatIf
# After review, repeat without -WhatIf.
```

If rollback is needed, stop the monitor, restore the saved old scope filter, restore only the original authorized IMAP grant(s), remove the new obsolete grant, restore the saved INI values and validate. Use the exact saved filter, not an unrestricted filter. The tenant trace application can continue collecting organization-wide aggregates when the target mailbox changes. Dashboard history is scoped to the monitored installation’s configured identity. Permission propagation is asynchronous.

## 8. Linux installation and publishing

Run as OS administrator, using an appropriately supported Ubuntu version. For other distributions follow [Microsoft's Linux installation guide](https://learn.microsoft.com/en-us/powershell/scripting/install/installing-powershell-on-linux); use the Debian-specific instructions on Debian. Skip steps already completed.

```bash
sudo apt-get update
sudo apt-get install -y wget ca-certificates unzip cron nginx tzdata
. /etc/os-release
wget -O /tmp/packages-microsoft-prod.deb "https://packages.microsoft.com/config/ubuntu/$VERSION_ID/packages-microsoft-prod.deb"
sudo dpkg -i /tmp/packages-microsoft-prod.deb
rm /tmp/packages-microsoft-prod.deb
sudo apt-get update
sudo apt-get install -y powershell
command -v pwsh
pwsh -NoProfile -Command '$PSVersionTable.PSVersion'
```

Create a dedicated account and paths for a **new installation**. Use the existing service account for upgrades. Adjust the nginx group if different from `www-data`.

```bash
sudo useradd --system --user-group --create-home --home-dir /var/lib/mailflow-monitor --shell /usr/sbin/nologin mailflow
sudo install -d -o root -g mailflow -m 0750 /opt/mailflow-monitor
mkdir -p ./mailflow-release
unzip MailFlow-Monitor-v4.6.1.zip -d ./mailflow-release
sudo cp -a ./mailflow-release/. /opt/mailflow-monitor/
sudo chown -R root:mailflow /opt/mailflow-monitor
sudo chmod -R u=rwX,g=rX,o= /opt/mailflow-monitor
# A source checkout contains config.example.ini; the release ZIP includes config.ini.
test -f /opt/mailflow-monitor/config.ini || sudo cp /opt/mailflow-monitor/config.example.ini /opt/mailflow-monitor/config.ini
sudo chown mailflow:mailflow /opt/mailflow-monitor/config.ini
sudo chmod 0600 /opt/mailflow-monitor/config.ini
sudo install -d -o mailflow -g mailflow -m 0700 /opt/mailflow-monitor/log
sudo -u mailflow touch /opt/mailflow-monitor/log/cron-errors.log
sudo chmod 0600 /opt/mailflow-monitor/log/cron-errors.log
sudo install -d -o mailflow -g www-data -m 2750 /var/www/mailflow-status
sudo -u mailflow -H nano /opt/mailflow-monitor/config.ini
```

Enter real credentials and the actual mailbox GUID. Configure publishing:

```ini
[Output]
LogDirectory=/opt/mailflow-monitor/log
StatusDirectory=status
HtmlOutputPath=/var/www/mailflow-status/index.html
RefreshSeconds=120
```

Never publish the application or private log directory. On Unix the runtime sets sanitized public files to 0644 and private reports/continuous log to 0600; newly created public directories use 0755, private directories 0700. Existing directory modes are deliberately preserved. The administrator must protect the existing INI, scheduler error log, private directory and Windows ACLs. The web server must be able to traverse the publication directory, not the app directory. Validate and run as the service account:

```bash
sudo -u mailflow -H /usr/bin/pwsh -NoLogo -NoProfile -NonInteractive -File /opt/mailflow-monitor/Test-MailServices.ps1 -ValidateOnly
sudo -u mailflow -H /usr/bin/pwsh -NoLogo -NoProfile -NonInteractive -File /opt/mailflow-monitor/Test-MailServices.ps1
sudo -u mailflow tail -n 100 /opt/mailflow-monitor/log/MailFlow-Monitor.log
sudo stat -c '%a %U:%G %n' /var/www/mailflow-status/{index.html,status.json,stats.json}
sudo -u www-data test -r /var/www/mailflow-status/index.html
```

Use `deploy/nginx-mailflow.conf` inside an existing HTTPS server block (include the three explicit aliases; access-control rules belong on your server). Check `sudo nginx -t` and reload. Open `https://<server>/mailflow/`. The public website consists of only `index.html`, `status.json`, `stats.json`; the footer links use relative URLs. The HTML refreshes every two minutes. JS/CSS are embedded, no CDN. Configure appropriate CSP for the inline script/style, ideally through hashes updated when generating the page if your environment requires CSP. Restrict HTTP access to authorized readers. Do not serve private reports or preview fixtures through the production location.

### Cron (every ten minutes, 07:00–20:00 Swedish time)

Check the system/cron timezone (`timedatectl`) and use `Europe/Stockholm` if appropriate for the host. Edit `sudo crontab -u mailflow -e`, preserving other jobs. Use the absolute `pwsh` path from `command -v pwsh`. No shell launcher or `umask` command is required.

```cron
*/10 7-19 * * * /usr/bin/pwsh -NoLogo -NoProfile -NonInteractive -File /opt/mailflow-monitor/Test-MailServices.ps1 >/dev/null 2>>/opt/mailflow-monitor/log/cron-errors.log
0 20 * * * /usr/bin/pwsh -NoLogo -NoProfile -NonInteractive -File /opt/mailflow-monitor/Test-MailServices.ps1 >/dev/null 2>>/opt/mailflow-monitor/log/cron-errors.log
```

79 scheduled starts daily, including the final 20:00 slot. The dashboard treats off-hours as a scheduled pause, retaining last-known status. Cron controls the schedule; a manual execution outside hours is allowed. Ensure the cron error log exists with mode 0600. On Windows, use Task Scheduler with the same direct `pwsh.exe -NoProfile -NonInteractive -File` command, dedicated service account and repetition interval; do not use the PowerShell 5.1 administrative shell for the runtime. Keep host time synchronized.

## 9. Dashboard, reports and statistics

The dashboard uses design tokens and component styles from Sekura Design MCP 3.2.2 and follows its dashboard layout guidance. The publisher embeds the styles in the generated HTML, so the browser can display the page without contacting the design service. The default header reads **MailFlow Monitor**. Set your own identity and color overrides under `[Branding]` in `config.ini`. [Sekura Design](https://apps.tsiortos.com/sekuradesign)

The status panel beneath the site header shows end-to-end delivery and overall Exchange mailbox health side by side, followed by the last completed check, the last successful delivery run and the monitoring schedule. The five performance KPIs follow immediately below it. Open **Help** beside the tabs to see what the mail-flow and optional DNS checks measure, which checks contribute to the two headline statuses, and how to interpret durations and skipped results. The guide is included in the generated HTML and the offline example. Mail-flow Help shows effective runtime limits, while the DNS view displays results without application settings. For example, with the starter configuration, the pending check fails at 30 minutes and the delivery failure check requires at least five failed recipient deliveries and a failure rate of at least 5% in the same interval. A positive quarantine count is a measurement. It does not fail the quarantine check by itself. Changing these settings applies to later runs. **Monitoring history** opens by default. **Service checks** shows the latest run by group. **Tenant mail flow** shows tenant transport and quarantine measurements. **Failed tests** lists individual failed mail-flow checks from retained runs. Optional **DNS checks** display independent domain results in the same dashboard.

Select a tab with a click or tap. With keyboard focus on a tab, use Left or Right to change tabs and Home or End to jump to the first or last one. The chosen tab has a linkable URL and stays selected on refresh. The per-run transport and hourly quarantine/transport graphs are both visible in Monitoring history. Select 7, 14 or 30 days to change the chart period. Each period ends on the configured local date when the snapshot was published. Freshness and the monitoring schedule continue to use the browser’s current time.

| Graph | Reading the graph |
|---|---|
| Service group performance | Percentage of executed checks that passed in each service group during the selected period |
| Average response time | Daily mean duration in seconds for successful measurements. Use the legend to select categories |
| Failed tests | Daily percentage of executed checks that failed, timed out or mismatched, with the overall percentage for the selected period |
| Transport per run | Daily peaks of rolling queue and transport snapshots, with legacy observation scopes kept distinct |
| Hourly quarantine and transport | Highest complete hourly recipient delivery counts per local day for quarantine and historical hourly transport |

Each transport graph has its own legend. If the selected period includes measurements from older synthetic probes, expand **Legacy synthetic probes** to see them separately.

### Help bubbles

Hover over a headline status, measurement, service check or chart label to read its explanation. Keyboard users can focus a help target. On touch screens, tap the target. Escape dismisses the bubble. Test explanations use the same text and effective thresholds as the Help guide. Failed-test history rows also expose the corresponding test explanation.

### Failed test history

The **Failed tests** tab shows three columns: **Date**, **Time** and **Test**. It lists the newest failures first, 25 checks per page, across the full retained history. The chart period selector applies only to Monitoring history. A row represents one check recorded as `Failed`, `Timeout` or `Mismatch`. A skipped check or an interrupted run without a recorded check failure adds no row.

Date and time use `[Monitoring] TimeZone` from `config.ini`. The publisher uses the recorded check time when available. Older reports without a usable check timestamp display the run completion time.

### Tenant activity KPIs

Transport leads with **Pending messages, last hour**, including collection time and receipt window, with oldest and average pending-recipient ages. These remain assessable when the independent transport query fails. A failed queue scan shows unavailable measurements. The transport cards report pending messages, pending recipient deliveries and the delivery failure rate for the last 15 minutes. Sampled detail observations use that same receipt window. Counts can fall when messages age out, so a lower count alone is not delivery confirmation. The dashboard suppresses deltas across different measurement scopes and keeps older hourly counts separate.

Quarantine shows hourly **Quarantined deliveries**, **Quarantine rate**, and **Spam-filtered deliveries**. Repeated collections of a receipt hour contribute its latest complete snapshot. Changes in percentages use percentage points. Missing measurements appear as gaps.

The latest service checks expand independently, with the last check time for each group. All dashboard timestamps, chart dates, retention days, and schedule or freshness messages use `[Monitoring] TimeZone`. Europe/Stockholm is the default. UTC remains the storage and API time base. Outside the monitoring window the page shows when monitoring resumes. Every published HTML file carries the same sanitized run history as its companion `stats.json`. A saved or shared copy of the HTML includes the full configured retention period and displays its history when opened locally. Apply the same access rules to the HTML and public JSON files. The sample uses synthetic measurements.

Private files:

```text
log/MailFlow-Monitor.log             active run and worker log
log/MailFlow-Monitor.YYYY-MM-DD.log  daily archive (UTC)
log/<GUID>.json                     private run report
log/latest.json                     latest private run report
log/probe-<GUID>.json                accepted SMTP receipt if full report unavailable
log/.workers-<GUID>/                 private checkpoints during execution or after interruption
log/.trace-backoff-*.json            private trace throttling state
```

Monitoring data in the public files consists of sanitized check names, states, timestamps, durations, counts and worker outcomes. The HTML also contains your deliberately public branding values. Historical measurements are imported from compatible private reports for the same mailbox/app/tenant, rolling 30 days by default. Previous versions without trace data have unrecorded trace checks, not failures.

The browser calculates daily averages of successful measurements, failure % = failed/timeouts/mismatches divided by all executed checks (including transport and quarantine, with skipped/unrecorded excluded), non-operational end-to-end runs, non-operational Exchange service runs, missing scheduled slots, and 7/14/30-day trends. Calendar/contact latency sums successful lifecycle operations. Graph/IMAP visibility runs from SMTP start to visibility, not merely API response time. Trace query latency is independent of mail delivery; sampled transport processing time is based on receipt/delivery events. The history chart plots daily maxima using the observation units of its selected source. Older synthetic-probe observations remain in their own history series. For older reports, the monitor derives end-to-end and Exchange service status separately from the recorded checks. The dashboard shows interruptions separately. The history totals use only assessable outcomes for each measure. Private run reports keep the status originally recorded. The footer links the latest result and history.

### Private log retention

The monitor rotates a nonempty `MailFlow-Monitor.log` on the first run after the UTC date changes. It keeps writing to the same active filename and gives the archive a date, for example `MailFlow-Monitor.2026-12-05.log`. When that archive name already exists, the monitor adds a unique suffix. The first rotation after an upgrade keeps the pre-upgrade log together in one archive.

Each coordinated run removes monitor-owned files in `[Output] LogDirectory` when their last modification time is **older than 30 full days** in UTC. A file exactly 30 days old stays until a later run. Eligible files include daily monitor log archives, older per-run `<GUID>.log` files, `probe-<GUID>.json` receipts, `<GUID>.json` run reports and recognized logs and checkpoints left behind by abandoned workers. With statistics enabled, a `[Statistics] RetentionDays` value above 30 extends **run report** retention to that many days so the dashboard can rebuild its longer history.

Message Trace diagnostic reports matching `message-trace-debug/trace-<GUID>.json` expire after 30 full days, independently of the dashboard history setting. The report directory is retained. The active monitor log, scheduler error log, latest result, locks and operational state remain in place. Cleanup skips symbolic links, unrelated files and other administrative or diagnostic directories. The existing monitor schedule handles rotation and expiry automatically.

### Reading the chart status

The message under **Monitoring history** distinguishes disabled collection, empty history, unusable records, an incompatible snapshot and a rendering failure. If one trace worker fails, the other groups can still display their measurements. A day with one observation can display a point. Missing observations leave gaps.

If the startup message stays on screen, check whether JavaScript is enabled and inspect the browser console for a Content Security Policy violation. A deployment that uses script hashes can allow the executable dashboard script by including its exact SHA-256 source in its existing script policy. Use the following PowerShell commands against the generated HTML whenever you update the release. The hash includes the whitespace inside the script element. [MDN script-src reference](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Content-Security-Policy/script-src)

```powershell
$page = [IO.File]::ReadAllText('/var/www/mailflow-status/index.html')
$scriptTag = [regex]::Match($page, '(?s)<script>(.*?)</script>')
if (-not $scriptTag.Success) { throw 'Executable dashboard script missing from HTML.' }
$source = $scriptTag.Groups[1].Value.Replace("`r`n", "`n").Replace("`r", "`n")
$bytes = [Text.Encoding]::UTF8.GetBytes($source)
"'sha256-{0}'" -f [Convert]::ToBase64String([Security.Cryptography.SHA256]::HashData($bytes))
```

## 10. Troubleshooting and diagnostics

| Issue | What to check |
|---|---|
| SMTP 553 / 5.7.1 | Configured sender authorization and recipient/relay policy. Use Test-SmtpDiagnostics.ps1 with the same private INI. |
| Graph token works, Graph returns 403 | Mailbox GUID, registered enterprise app ID, scope/role assignment and server-side cache. Run PS5.1 permission diagnostic. Do not add broad Graph permissions. |
| IMAP authentication failure | IMAP.AccessAsApp admin consent, direct FullAccess, enabled mailbox, TCP/TLS and OAuth audience. |
| GraphMail times out after Graph Inbox access passes | Read the run’s private Graph request and polling events in section 5. Confirm which stage timed out and whether Graph saw a candidate. |
| IMAP retrieval failure after login | Check the private log for `CommandRejected` on SEARCH or FETCH. The recent-header scan can still verify the probe. `AmbiguousHeaders` indicates duplicate Subject or Message-ID headers. Graph cleanup remains independent. |
| TransportDetails failed while TraceQuery passed | Check the private log for a failed or incomplete detail request. An event without a type invalidates the sample. Complete delivery counts remain available. |
| Trace 401/403 | Run `Test-MessageTraceApi.ps1` with the monitor’s configuration. Check the failed request’s operation and Graph request ID. See section 5 for dedicated trace app setup and consent. |
| Trace 429 | Review the private backoff and tenant-wide usage. Adjust scheduling or detail sampling. Size the page budget for tenant volume in the interval and any older pending rechecks. |
| Tenant KPIs show No traffic observed | The successful list returned no visible recipient deliveries for the displayed period. Check the same time range in message trace and allow for reporting latency. |
| Prior hour unavailable | The preceding hour lacks a complete comparable observation, e.g. after enabling collection or resuming the schedule. |
| Current collection unavailable | Inspect `TraceQuery` or `QuarantineQuery`, worker state, pagination cap, backoff and trace credential. A healthy mailbox probe can coexist with unavailable tenant data. |
| Worker timed out | Inspect worker outcome and last checkpoint; other workers may still pass. Tune role budget and overall deadline conservatively. |
| Cannot read HTML/JSON | Check effective directory traversal and 0644 files, nginx aliases, private/public path separation. |
| Missing EXO cmdlet | Verify prefix with Get-ConnectionInformation, Get-Command *ServicePrincipal*, active PIM and administrative Exchange RBAC. Runtime does not need these cmdlets. |

```powershell
# All use existing config.ini by default; neither needs an EXO admin session in default mode.
.\Test-SmtpDiagnostics.ps1
.\Test-ExoMonitorPermissions-PS51-v1.2.ps1
# Only on an administrator's computer, with an existing EXO connection:
.\Test-ExoMonitorPermissions-PS51-v1.2.ps1 -AdminChecks
```

Supply `[Administration] SpObjectId` or `-SpObjectId` for the PS5.1 diagnostic, and the configured management scope name for `-AdminChecks`. The diagnostic checks the mailbox app, not the new trace app. Use the Message Trace API diagnostic below to test the dedicated trace app. Keep `lib/AdminConfig.ps1` with the permissions diagnostic. Reports go to `exo-permissions` under the configured private log directory. Both the permissions and SMTP diagnostics use the parent of `HtmlOutputPath` as the public directory when set. `Test-SmtpDiagnostics.ps1` submits a diagnostic email unless `-ConnectivityOnly` is specified; that email is not automatically deleted. After changing a mailbox, validate its correct ObjectId and permit RBAC propagation.

### Debug the Exchange Online Message Trace API

Run the diagnostic manually under the account that normally runs MailFlow Monitor. The standalone download can run beside an existing 4.2.2 installation. The copy in the release ZIP uses the adjacent `lib/` directory. Both read the private `config.ini` beside the script by default. To test a different installation, pass its INI path explicitly. The trace identity comes from `[Entra] TenantId` and the dedicated `[Trace]` client ID and secret or certificate. This diagnostic tests list and detail authentication against synthetic probes using the configured sender, recipient and `LookbackHours`. The scheduled tenant collectors use the transport and quarantine windows described in section 5.

```powershell
pwsh -NoLogo -NoProfile -File ./Test-MessageTraceApi.ps1
pwsh -NoLogo -NoProfile -File ./Test-MessageTraceApi.ps1 -ConfigPath /opt/mailflow-monitor/config.ini -Attempts 3
```

Each invocation requests one trace-app token. Each attempt uses that token to read one page of up to 1,000 matching message traces. If the page contains a matching monitor probe, the script requests per-recipient details for one such trace. Choose 1–5 attempts (default 1) to compare outcomes for the same token. An attempt makes at most two Graph GET requests. A 429 ends the diagnostic. The diagnostic runs independently of scheduled monitoring and does not send a probe.

| Result | Interpretation |
|---|---|
| List and details both succeed | The trace app could perform both operations during this attempt. |
| List succeeds, details return 403 | The same token worked for the list request. Use the failed detail request’s UTC time and request ID to investigate the denial. |
| List returns 403 | The API denied that list request. Detail access could not be tested in this attempt. |
| List succeeds with no matching probe | There is no eligible probe in the retrieved page. Run again after an accepted monitor message becomes visible in trace. |

The diagnostic writes its private JSON report under `[Output] LogDirectory/message-trace-debug/trace-<GUID>.json`. Compare the operation, UTC time, HTTP status, Graph error code and request ID for each attempt. To see Microsoft’s error message locally, add `-ShowServiceMessage`. That message can contain tenant information and is excluded from the JSON report.

| Diagnostic exit code | Meaning |
|---|---|
| 0 | All attempted list and detail tests passed. |
| 1 | Insufficient data to complete the detail test. |
| 2 | Token acquisition, an API call or response validation failed. |
| 5 | A local configuration or report-writing error occurred. |

### Scheduled monitor exit codes

The monitor renders the dashboard before publishing the new status. If rendering fails, the monitor attempts to write a failed `status.json` with the previous successful delivery time. The HTML page may still show an earlier run. Check `FinishedUtc` and the scheduler exit code if the output directory becomes unwritable.

| Exit code | Meaning |
|---:|---|
| 0 | SMTP accepted the probe and both Graph Mail and IMAP verified it |
| 1 | SMTP accepted the probe but a required delivery verification timed out or was incomplete |
| 2 | SMTP not passed |
| 3 | A required delivery verification failed after SMTP acceptance |
| 4 | A required delivery verification detected a mismatch after SMTP acceptance |
| 5 | Configuration, unexpected execution or publication failure |
| 6 | Outer watchdog execution deadline exceeded |
| 7 | Another execution active or safe recovery unavailable |

Inspect individual worker states and check statuses rather than relying solely on the exit code. Restarting PowerShell does not invalidate server-side authorization cache. No automatic broadening, quarantine release, production queue mutation or mail purge is performed.

## 11. Validation and release checklist

Run the offline release suite on a PowerShell 7.2+ machine with Node.js available:

```powershell
pwsh -NoProfile -NonInteractive -File ./scripts/Test-Release.ps1
```

Run `node tests/test-dashboard.cjs` on a development machine to verify aggregation, schedule boundaries and the graph order in both the published template and the synthetic example. It also verifies that the Help guide covers every published check, preserves tab navigation and supplies the dashboard help bubbles. The static dashboard has no Node.js dependency.

The runner discovers `tests/Test-*.ps1` and `tests/*.cjs` automatically and uses a separate PowerShell process for each PowerShell suite. This includes `Test-DnsMonitoring.ps1` and `Test-DnsStatus.ps1`, with offline resolver and public-status fixtures. The existing regressions cover end-to-end delivery, Exchange mailbox status, public history, worker deadlines, log retention, tenant pagination, trend calculations and Message Trace diagnostics. `Test-GraphMailPolling.ps1` exercises candidate verification, HTTP cancellation, timeouts and throttling. `Test-ServiceStatus.ps1` covers the independent delivery and mailbox outcomes, including runs with trace failures.

Run the release-tooling tests and build a package with Python:

```sh
python -m unittest discover --start-directory tests --pattern test_release_tooling.py --verbose
python scripts/build-release.py --output-dir dist
```

The builder includes the C# resolver source, DNS monitor and both DNS suites. It refuses to package a release missing those files and generates the starter INI from `config.example.ini`, without reading the deployed `config.ini`. Package tests verify the DNS files, template-only configuration and reproducible archive digest.

GitHub Actions runs the offline suites and release-tooling tests on Ubuntu and Windows for pushes, pull requests and manual runs. Linux also validates the release package. After both platform jobs pass for a non-PR commit on `main`, the release job builds the archive and runs `python scripts/publish-release.py --artifact-dir dist`. The publisher reads `VERSION`, creates `vX.Y.Z` at the tested commit, verifies the ZIP and checksum assets, and publishes the release. A version already published is left unchanged. Updating a release therefore requires a new version and matching application version markers in the same commit.

Build each release from the clean `config.example.ini` template. Generate the packaged starter `config.ini` from that template. Keep the operator’s private `config.ini` out of source control. Future releases must include the complete monitor/lib, current configuration templates, both supplied administrative helpers, diagnostics including `Test-MessageTraceApi.ps1`, deployment files, tests, current README, example HTML/JSON and desktop/mobile screenshots. Preserve config/logs on upgrade; no credentials in archives. Only the dedicated publication files belong in the web root.

## 12. Microsoft documentation

- [Role Based Access Control for Applications in Exchange Online](https://learn.microsoft.com/en-us/exchange/permissions-exo/application-rbac)
- [OAuth authentication for IMAP, POP and SMTP](https://learn.microsoft.com/en-us/exchange/client-developer/legacy-protocols/how-to-authenticate-an-imap-pop-smtp-application-by-using-oauth)
- [List Exchange message traces](https://learn.microsoft.com/en-us/graph/api/messagetracingroot-list-messagetraces?view=graph-rest-1.0)
- [Message trace details by recipient](https://learn.microsoft.com/en-us/graph/api/exchangemessagetrace-getdetailsbyrecipient?view=graph-rest-1.0)
- [Exchange message trace resource](https://learn.microsoft.com/en-us/graph/api/resources/exchangemessagetrace?view=graph-rest-1.0)
- [Message trace in Exchange Online](https://learn.microsoft.com/en-us/exchange/monitoring/trace-an-email-message/message-trace-modern-eac)
- [Connect-ExchangeOnline](https://learn.microsoft.com/en-us/powershell/module/exchange/connect-exchangeonline)
- [PowerShell on Linux](https://learn.microsoft.com/en-us/powershell/scripting/install/installing-powershell-on-linux)
