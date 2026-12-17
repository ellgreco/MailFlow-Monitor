# MailFlow Monitor

PowerShell monitoring for SMTP submission and Exchange Online mailbox services. Each run sends a uniquely identified message, verifies it through both Microsoft Graph and IMAP, and publishes a static dashboard with service results and historical statistics.

[Download the latest release](https://github.com/ellgreco/MailFlow-Monitor/releases/latest) · [Operations guide](docs/OPERATIONS.md) · [Release history](https://github.com/ellgreco/MailFlow-Monitor/releases) · [MIT license](LICENSE)

![MailFlow Monitor dashboard with synthetic data](screenshots/MailFlow-Monitor-v4.5.0-desktop.png)

The downloadable example HTML includes synthetic history and opens locally in a browser. Its Help guide explains the checks, thresholds and measurements. The linked screenshots illustrate the 4.5.0 mail-flow views. [Example dashboard](example-status.html) · [Mobile screenshot](screenshots/MailFlow-Monitor-v4.5.0-mobile.png)

## What it monitors

| Area | Checks and measurements |
|---|---|
| End-to-end mail delivery | Authenticated SMTP submission, then verification of the same probe in the destination Inbox through Graph and IMAP |
| Exchange Online mailbox services | Graph authentication and Inbox access, IMAP authentication and probe verification, mailbox cleanup, and calendar/contact create–verify–delete operations |
| Tenant transport, optional | Pending-message count and recipient ages for the last hour; delivery failures, pending counts and sampled connector/deferred events for the last 15 minutes |
| Quarantine activity, optional | Recipient deliveries classified as quarantined or spam-filtered during a complete receipt hour |
| Domain DNS, optional | MX records and target addresses, published SPF record checks, and applicable DMARC policies for multiple configured domains |

**End-to-end status** is Operational when SMTP submission and both readers' verification succeed. **Overall service status** reflects the twelve Exchange Online mailbox checks. Transport, quarantine and DNS have independent results. DNS findings do not change the delivery result, mailbox health, scheduled monitor exit code or existing mail-flow history. The operations guide explains how incomplete, skipped, failed and timed-out checks affect each calculation. [Status definitions](docs/OPERATIONS.md#end-to-end-delivery-and-exchange-service-status)

Queue and transport are rolling snapshots ending at each run start. The queue shows messages received in the last **60 minutes**, with oldest and average pending-recipient age. Transport covers the last **15 minutes**. Each run reads all pages within its configured limit. Restarts and missed runs keep the same window widths. A falling queue count can include messages leaving the one-hour window; it does not by itself prove delivery. Overlapping snapshots are compared as measurements and are never added together as unique traffic totals.

Workers have individual time limits, and an outer watchdog bounds the complete run. The monitor records continuous logs and private run reports, performs retention cleanup, and publishes the latest result after collecting completed or timed-out workers.

## Dashboard

- Separate delivery and mailbox service statuses, with response-time KPIs at the top.
- Monitoring history, Service checks, Tenant mail flow and Failed tests tabs.
- Optional DNS checks use the existing dashboard layout and service-group badges, with independent per-domain results.
- Thirty days of history by default, with browser-calculated averages, failure percentages and transport trends.
- Separate per-run transport and hourly quarantine/transport graphs.
- A paged failed-test table showing date, time and test.
- Help bubbles on hover, keyboard focus or touch, using the configured thresholds.
- Configurable branding and time zone, a scheduled-pause message, and automatic refresh every two minutes by default.

The generated HTML embeds its JavaScript, styles and sanitized history. A saved copy can display the historical dashboard locally. The footer links the latest `status.json` and historical `stats.json` files.

DNS configuration is managed only in `config.ini`. The HTML contains DNS results and help, with no configuration example, settings panel or editor.

## Requirements

Use PowerShell 7.2 or newer on Linux or Windows, choosing a currently supported PowerShell release. The monitoring host needs network access to the configured SMTP server, Microsoft sign-in and Graph endpoints, and Exchange Online IMAP.

Optional DNS monitoring uses the host's configured DNS resolvers over UDP and TCP. It does not need another application identity or a DNS PowerShell module.

Set up a dedicated monitoring mailbox and a mailbox application with the scoped permissions described in the operations guide. Optional tenant tracing uses a separate application. Administrative provisioning uses the supplied PowerShell helpers and the documented Exchange Online connection. [Prerequisites and identities](docs/OPERATIONS.md#3-prerequisites-and-identities) · [Mailbox application setup](docs/OPERATIONS.md#4-set-up-the-mailbox-application-one-time-new-installations)

Node.js and Python are development tools used by the tests and release packaging.

## Quick start

1. Download and extract the latest release. For a new source checkout, copy `config.example.ini` to `config.ini`.
2. Follow the mailbox application setup guide, then enter the SMTP, mailbox and application settings in `config.ini`.
3. Validate the configuration and run the monitor from its installation directory.

```powershell
pwsh -NoLogo -NoProfile -NonInteractive -File ./Test-MailServices.ps1 -ConfigPath ./config.ini -ValidateOnly
pwsh -NoLogo -NoProfile -NonInteractive -File ./Test-MailServices.ps1 -ConfigPath ./config.ini
```

4. Open the generated `index.html` from the configured output directory. Review the service checks and `log/latest.json` before enabling scheduled execution.
5. Serve the generated HTML, `status.json` and `stats.json` from a dedicated publication directory, and schedule the monitor with cron or Windows Task Scheduler.

The default schedule is every ten minutes from 07:00 through 20:00. Configure the scheduler to match `[Monitoring]` in the INI. The supplied cron example invokes `pwsh` directly. [Cron example](deploy/mailflow-monitor.crontab) · [Linux deployment guide](docs/OPERATIONS.md#8-linux-installation-and-publishing)

`config.ini` contains credentials and is excluded from Git. Apply the documented file permissions to the private configuration and logs. A release archive includes a clean starter configuration generated from `config.example.ini`.

## Configuration

| INI section | Purpose |
|---|---|
| `[SMTP]`, `[Mailbox]` | Submission server, sender and destination mailbox |
| `[Entra]`, `[Administration]` | Mailbox application authentication and administrative scope |
| `[Monitoring]`, `[Workers]` | Polling, request and worker limits, monitoring window, and display time zone |
| `[Trace]` | Optional tenant transport and quarantine collection, thresholds and sampling limits |
| `[DNS]` | Optional domain list, DNS check interval, query timeout, concurrency and worker deadline |
| `[Statistics]` | Historical collection and retention period |
| `[Branding]` | Site name, title, logo, footer and colors |
| `[Output]` | Private logs, public output paths and dashboard refresh interval |

Start with the included template and consult the reference for each setting. [Configuration template](config.example.ini) · [Configuration reference](docs/OPERATIONS.md#6-configuration-reference)

### Optional domain DNS checks

DNS monitoring defaults to disabled. Add the following section to the private INI and replace the example domains with the domains to monitor:

```ini
[DNS]
Enabled=true
Domains=example.com,example.org,alerts.example.net
IntervalMinutes=15
TimeoutSeconds=5
MaxConcurrency=4
MaxRunSeconds=120
```

The comma-separated list accepts up to 250 unique domains. Names are normalized and deduplicated. A due DNS worker checks the domains independently of mail submission and trace collection, using at most the configured number of concurrent domains. Between due runs, the dashboard uses the private cached observation with its recorded check time. Changing DNS settings or domains invalidates that cache.

The existing monitor scheduler determines when due checks can run. For example, a 15-minute DNS interval and a monitor that runs every 10 minutes normally produce a DNS check on the next eligible run, about 20 minutes after the previous observation. `MaxRunSeconds` is the DNS worker's limit and remains subject to the overall monitor deadline.

SPF checks validate the published record's presence, uniqueness and supported syntax; they do not evaluate sender authorization or recursively certify SPF dependency limits. DMARC policy discovery accepts a valid `p=none` policy. A timeout leaves the affected assessment unavailable. DNS record checks do not establish an authentication or delivery result for an actual message. [DNS operation and limits](docs/OPERATIONS.md#62-domain-dns-monitoring)

## Upgrade

[Version 4.6.1 release notes](docs/RELEASE-4.6.1.md) cover monitoring fixes and private diagnostic output. Check that `[Trace] StuckAfterMinutes` is between 5 and 60 before upgrading.

[Version 4.6.0 release notes](docs/RELEASE-4.6.0.md) describe optional domain DNS monitoring. DNS stays disabled when upgrading an existing INI without a `[DNS]` section.

Extract a new release into a temporary directory, then replace the application scripts, complete `lib/` directory, deployment files and documentation. Include `lib/DnsMonitoring.ps1` and `lib/DnsResolver.cs`. Use the existing private `config.ini` and retained reports. Validate the configuration before the next scheduled run. The operations guide includes the version-specific upgrade steps. [Upgrade instructions](docs/OPERATIONS.md#1-upgrade-to-461)

## Tests and releases

Run the offline test suite from the repository root.

```powershell
pwsh -NoProfile -File ./scripts/Test-Release.ps1
```

The suite includes the PowerShell monitoring regressions and JavaScript dashboard tests. Its fixtures exercise mailbox verification, worker deadlines, status calculations, retention, trace handling, DNS records and dashboard history. DNS resolver and status tests use offline fixtures.

GitHub Actions runs tests on pushes, pull requests and manual workflow runs. After the tests pass for a commit on `main`, the release job reads `VERSION`. A new version produces a `vX.Y.Z` tag and GitHub release. An already published version is skipped. Prepare a release commit by updating `VERSION` and the application's version strings together.

To build a release archive locally, run the packaging helper from the repository root.

```sh
python scripts/build-release.py --output-dir dist
```

Release archives include the monitor, libraries, configuration template and starter INI, administrative helpers, diagnostics, documentation, tests, sample dashboard and screenshots.

## Documentation and diagnostics

The operations guide covers app permissions, configuration, publishing, upgrades, each worker's responsibilities and troubleshooting. Use `Test-MessageTraceApi.ps1` to diagnose trace requests with the existing configuration, or `Test-SmtpDiagnostics.ps1` to investigate SMTP submission. [Operations guide](docs/OPERATIONS.md) · [Troubleshooting](docs/OPERATIONS.md#10-troubleshooting-and-diagnostics)

## License

MailFlow Monitor is available under the MIT license. The bundled Sekura Design System stylesheet carries its own MIT notice. [License](LICENSE) · [Stylesheet notice](lib/sekura.css)
