#!/bin/sh
# Optional compatibility launcher; cron now invokes pwsh directly.
# Run as the dedicated monitoring account, not root. The PowerShell engine
# appends its own log and uses locks to prevent overlapping executions.
set -eu
app_dir=$(CDPATH= cd "$(dirname "$0")" && pwd -P)
cd "$app_dir"
pwsh_bin=${PWSH_BIN:-/usr/bin/pwsh}
if "$pwsh_bin" -NoLogo -NoProfile -NonInteractive -File "$app_dir/Test-MailServices.ps1" "$@"; then
    exit 0
else
    status=$?
    printf '%s [scheduler] MailFlow Monitor exited with code %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$status" >&2
    exit "$status"
fi
