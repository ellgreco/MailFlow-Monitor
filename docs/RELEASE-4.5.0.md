# MailFlow Monitor 4.5.0

## Recent queue and transport observations

- The pending queue covers messages received in the last **60 minutes**.
- Transport covers recipient deliveries received in the last **15 minutes**.
- Both windows end at the current run's UTC start time and retain the same width after a failure, restart or scheduled pause.
- Queue observations include distinct messages, pending recipient deliveries, oldest pending age, average pending age and recipients at or above the configured pending-age threshold.
- The queue worker assesses `TransportPending`, keeping the default 30-minute threshold useful independently of the shorter transport window.
- Complete empty queries produce zero counts and no age measurement. Failed or incomplete queries produce unavailable measurements.

The monitor no longer scans the full trace-retention horizon or maintains a transport catch-up cursor. Existing cursor files are ignored. Messages older than the one-hour receipt window are outside the queue scope; a falling count can reflect messages leaving that window without delivery confirmation. Message trace can lag the live queue.

## Dashboard

- The queue card shows its receipt window, collection time, count change, oldest age and average age. Current age values and changes are displayed in minutes.
- Separate history charts show rolling counts and pending ages. Overlapping snapshots contribute daily peaks and are never summed as unique traffic.
- Historical hourly, between-run and full-scan measurements remain readable in their original scopes. They do not provide comparison baselines for the new rolling snapshots.
- The delivered-volume history series starts hidden to keep pending-count changes visible; it can be enabled in the legend.
- Updated synthetic examples and desktop/mobile screenshots demonstrate the new views.

## Compatibility and upgrade

Keep the existing private `config.ini`, credentials, retained reports and scheduler. Replace the application scripts and the complete `lib/` directory together. No new configuration keys or permissions are required. Quarantine retains its closed-hour collection and configured grace period.

Public rolling observations use `WindowKind="Rolling"` with `LookbackMinutes=60` for `TenantQueue` and `LookbackMinutes=15` for `Transport`. Queue ages are expressed in seconds in JSON and apply to pending recipients. Transport no longer emits cursor, baseline or carryover fields. Integrations reading those fields should use the queue snapshot for pending-age monitoring.

The `MaxPages` and worker/request limits still bound work. Tune them against actual message volume; the user count alone does not determine the number of trace rows.

## Regression coverage

Offline tests cover UTC/offset and daylight-saving boundaries, exclusive end timestamps, ignored stale/corrupt cursors, duplicate recipients and message fan-out, empty results, partial-page failures, unsafe continuations, throttling, request and worker deadlines, queue-worker launch failures, and historical/current scope separation.

Generated paging fixtures include 4,999, 5,000 and 5,001 rows, plus 50,000 rows over ten pages. The larger fixture contains 49,000 distinct recipients across 24,500 messages after deduplication. This validates the collection path for that workload; it is not a production capacity certification based on tenant user count.
