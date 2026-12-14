#Requires -Version 7.2
<# No network or credentials. Runs only a disposable synthetic worker. #>
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'lib/StatusPublication.ps1')
. (Join-Path $root 'lib/MonitorWatchdog.ps1')
$temp=Join-Path ([IO.Path]::GetTempPath()) ('mailflow-watchdog-test-' + [guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path (Join-Path $temp 'lib') -Force
$entry=Join-Path $temp 'Test-MailServices.ps1'
$ini=Join-Path $temp 'config.ini'
$legacy=$null
try {
    foreach ($asset in @('sekura.css','status-style.css','status-template.html','status-script.js')) {
        Copy-Item (Join-Path $root "lib/$asset") (Join-Path $temp 'lib')
    }
    [IO.File]::WriteAllText($ini,'fixture')
    [IO.File]::WriteAllText($entry,@'
param([string]$ConfigPath,[guid]$WorkerRunId)
Start-Sleep -Seconds 60
'@)
    $settings=@{ LogDirectory=(Join-Path $temp 'private'); StatusDirectory=(Join-Path $temp 'public'); HtmlOutputPath=(Join-Path $temp 'public/index.html'); StaleAfterSeconds=900; MailboxId='fixture'; ImapMailbox='fixture@example.com'; DashboardSettings=@{MaxRunSeconds=3} }
    # Check that a wrong start identity is never treated as the same process.
    $current=Get-MonitorProcessIdentity $PID
    if (-not $current) { throw 'Unable to inspect test process.' }
    $wrong=@{ProcessId=$current.ProcessId;StartIdentity='wrong';Executable=$current.Executable}
    if (Test-MonitorIdentity $wrong $current) { throw 'PID reuse guard failed.' }
    if ($IsLinux) {
        # Simulate an older installation launched directly with -File and no supervisor.
        $start=[Diagnostics.ProcessStartInfo]::new()
        $start.FileName=(Get-Process -Id $PID).Path
        $start.UseShellExecute=$false
        foreach ($arg in @('-NoProfile','-NonInteractive','-File',$entry,'-ConfigPath',$ini)) { $start.ArgumentList.Add($arg) }
        $legacy=[Diagnostics.Process]::Start($start)
        Start-Sleep -Seconds 4
    }
    $sw=[Diagnostics.Stopwatch]::StartNew()
    $exitCode=Invoke-MonitorWatchdog -EntryScript $entry -IniPath $ini -Settings $settings -MaxRunSeconds 3
    if ($exitCode -ne 6 -or $sw.Elapsed.TotalSeconds -gt 20) { throw 'Watchdog did not enforce the worker deadline.' }
    if ($legacy -and -not $legacy.HasExited) { throw 'Hung legacy worker was not recovered.' }
    $data=Get-Content -LiteralPath (Join-Path $settings.StatusDirectory 'status.json') -Raw | ConvertFrom-Json
    if ($data.RunState -ne 'TimedOut' -or $data.Status -ne 'Failed') { throw 'Missing timeout status.' }
    $history=Get-Content -LiteralPath (Join-Path $settings.StatusDirectory 'stats.json') -Raw | ConvertFrom-Json
    if (@($history.Runs).Count -ne 1 -or $history.Runs[0].RunState -ne 'TimedOut') { throw 'Interrupted worker missing from history.' }
    if (Test-Path -LiteralPath (Join-Path $settings.LogDirectory '.monitor.watchdog.json')) { throw 'Exited worker left active state.' }
    Write-Host 'Offline watchdog checks passed.'
} finally {
    if ($legacy) { if (-not $legacy.HasExited) { $legacy.Kill($true); $null=$legacy.WaitForExit(5000) }; $legacy.Dispose() }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
