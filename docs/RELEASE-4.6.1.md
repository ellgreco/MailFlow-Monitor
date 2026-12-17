# MailFlow Monitor 4.6.1

## Upgrade

Replace the scripts and the complete `lib/` directory together. Keep your private INI and history. Run `pwsh -NoProfile -File ./Test-MailServices.ps1 -ValidateOnly` before restarting the schedule.

- The one-hour pending queue now accepts `StuckAfterMinutes` from 5 to 60. The default remains 30.
- Administrative reports and backups now use `exo-permissions` and `permissions-rebuild` under the configured private log directory. The permissions diagnostic requires `lib/AdminConfig.ps1`. Review the public directory for older reports and backups. Upgrading does not move existing files.

## Monitoring fixes

- Graph checks reject malformed collections. Both mail readers require a received Message-ID, and IMAP rejects ambiguous headers. Rejected IMAP commands are distinguished from delivery timeouts.
- Trace queries use Gregorian UTC timestamps across regional settings. Incomplete detail samples leave valid delivery totals available.
- Status publication writes `status.json` last and attempts to record failure independently if dashboard rendering fails.
- Administrative previews and SMTP diagnostics respect the effective HTML output directory. Mailbox changes check the configured object ID when the address stays the same.
