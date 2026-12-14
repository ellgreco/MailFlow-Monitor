# The public identifier is also passed to Intl.DateTimeFormat in the browser.
function Resolve-MonitorTimeZone([string]$Id) {
    if ($Id -eq 'UTC') { return @{Id='UTC'; Zone=[TimeZoneInfo]::Utc} }
    $iana = $null
    if ([TimeZoneInfo]::TryConvertWindowsIdToIanaId($Id, [ref]$iana)) { $Id = $iana }
    if ($Id -cnotmatch '^[A-Za-z][A-Za-z0-9_+\-]*(/[A-Za-z][A-Za-z0-9_+\-]*)+$') {
        throw 'Specify an IANA time zone, for example Europe/Stockholm, or UTC.'
    }
    try { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Id) }
    catch {
        $windows = $null
        if ($IsWindows -and $Id -ceq 'Europe/Stockholm') { $windows = 'W. Europe Standard Time' }
        elseif (-not [TimeZoneInfo]::TryConvertIanaIdToWindowsId($Id, [ref]$windows)) { throw }
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($windows)
    }
    return @{Id=$Id; Zone=$zone}
}
