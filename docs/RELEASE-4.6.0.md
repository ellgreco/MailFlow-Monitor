# MailFlow Monitor 4.6.0

## Optional domain DNS monitoring

The monitor can now check MX, SPF and DMARC records for a comma-separated list of domains. DNS runs in its own bounded worker and has its own results. It does not change end-to-end delivery, Exchange mailbox health, the scheduled monitor exit code or existing mail-flow history.

DNS is disabled by default, including for existing INI files that have no `[DNS]` section. To enable it, edit the private `config.ini`:

```ini
[DNS]
Enabled=true
Domains=example.com,example.org,alerts.example.net
IntervalMinutes=15
TimeoutSeconds=5
MaxConcurrency=4
MaxRunSeconds=120
```

The domain list is normalized and deduplicated, with a maximum of 250 unique domains. The query timeout, domain concurrency and worker deadline are configurable within validated bounds. The resolver uses the host's configured DNS servers and requires no additional mailbox application permissions or DNS PowerShell module.

## Results and limits

- **MX:** checks published exchanger records and target addresses, including recognition of a valid null MX.
- **SPF:** checks published record presence, uniqueness and supported term syntax. It does not evaluate an actual sender or recursively certify SPF dependency limits.
- **DMARC:** performs bounded policy discovery and record validation. A valid `p=none` is accepted.
- Unavailable DNS data remains distinguishable from a missing or invalid record. Timeouts and incomplete discovery do not establish that a domain is healthy or that its policy is absent.

These are DNS record checks. They do not prove the authentication outcome or delivery of an actual message.

DNS observations are cached privately between due runs. Settings or domain changes invalidate that cache. The existing monitor scheduler determines when a due check can start: a 15-minute DNS interval with a 10-minute monitor schedule normally runs DNS on the next eligible execution, about 20 minutes later. There is no separate DNS daemon. Observation and expiry timestamps distinguish a reused result from a current check.

## Dashboard

The existing status summary, performance cards, mail-flow tabs, history and controls remain. DNS uses the same service-group presentation for independent per-domain results, with its own expand/collapse controls and help.

Configuration stays in `config.ini`. The HTML has no application configuration panel, configuration example or editor. The DNS view publishes monitored domain names and sanitized check outcomes.

## Upgrade and verification

Preserve the deployed private `config.ini`, credentials, reports and scheduler. Replace the application scripts and complete `lib/` directory together, including `lib/DnsMonitoring.ps1` and `lib/DnsResolver.cs`. Run `-ValidateOnly` before the next scheduled execution. Enable DNS separately when ready; existing installations keep their previous behavior while it is disabled.

The release package includes the DNS runtime and offline resolver/status suites. The existing test runner discovers these suites automatically. Packaging tests verify inclusion of the C# source and PowerShell files, reject missing DNS components, keep the operator's INI out of the archive and verify reproducible ZIP contents.

See the [DNS configuration and operations reference](OPERATIONS.md#62-domain-dns-monitoring) for supported settings, scheduling behavior and check limits.
