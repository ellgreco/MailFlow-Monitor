# Windows PowerShell 5.1 compatible. Read only the non-secret metadata required
# for administering the mailbox app, not the independent Message Trace app.
function Read-MonitorAdminConfig([string]$Path) {
    $settings=@{}; $section=''; $n=0
    foreach ($line in [IO.File]::ReadLines((Convert-Path -LiteralPath $Path),[Text.Encoding]::UTF8)) {
        $n++
        if ($line -match '^\s*(?:[#;].*)?$') { continue }
        if ($line -match '^\s*\[([A-Za-z]+)\]\s*$') {
            $section=$Matches[1]; if ($settings.ContainsKey($section)) { throw "Duplicate INI section at line $n." }
            $settings[$section]=@{}; continue
        }
        if (-not $section -or $line -notmatch '^\s*([A-Za-z][A-Za-z0-9]*)\s*=(.*)$') { throw "Invalid INI syntax at line $n." }
        $key=$Matches[1]; $value=$Matches[2].Trim()
        if ($settings[$section].ContainsKey($key)) { throw "Duplicate INI key at line $n." }
        # Never retain secret values in the metadata map.
        $settings[$section][$key]=if ($key -in @('Password','ClientSecret')) { '' } else { $value }
    }
    $tenant=[guid]::Empty; $app=[guid]::Empty; $mailboxId=[guid]::Empty
    if (-not [guid]::TryParse([string]$settings.Entra.TenantId,[ref]$tenant) -or $tenant -eq [guid]::Empty -or
        -not [guid]::TryParse([string]$settings.Entra.ClientId,[ref]$app) -or $app -eq [guid]::Empty -or
        -not [guid]::TryParse([string]$settings.Mailbox.ObjectId,[ref]$mailboxId) -or $mailboxId -eq [guid]::Empty) { throw 'Set the mailbox app TenantId, ClientId and mailbox ObjectId before running the administrative helper.' }
    $address=[string]$settings.Mailbox.Address
    try { if ([Net.Mail.MailAddress]::new($address).Address -ne $address) { throw 'Invalid address.' } } catch { throw 'Invalid [Mailbox] Address.' }
    if ([string]$settings.Trace.Enabled -eq 'true' -and [string]$settings.Trace.ClientId -eq $app.ToString('D')) { throw 'Trace and mailbox applications must be separate.' }
    $spId=[guid]::Empty
    if ($settings.Administration.SpObjectId -and
        (-not [guid]::TryParse([string]$settings.Administration.SpObjectId,[ref]$spId) -or $spId -eq [guid]::Empty)) { throw 'Invalid [Administration] SpObjectId.' }
    return @{TenantId=$tenant; AppId=$app; Mailbox=$address; MailboxId=$mailboxId; ScopeName=[string]$settings.Administration.ScopeName; SpObjectId=$spId}
}
function Assert-MonitorAdminSession([string]$Prefix,[guid]$TenantId=[guid]::Empty) {
    $connections=@(Get-ConnectionInformation -ErrorAction Stop | Where-Object { [string]$_.ModulePrefix -eq $Prefix -and [string]$_.State -eq 'Connected' -and [string]$_.IsEopSession -ne 'True' -and [string]$_.TokenStatus -eq 'Active' })
    if ($connections.Count -ne 1 -or ($TenantId -ne [guid]::Empty -and [string]$connections[0].TenantID -ne $TenantId.ToString('D'))) { throw 'Expected one active EXO connection with the selected prefix and tenant. Run Connect-ExchangeOnline first.' }
}
function Get-MonitorScopeReferenceKeys($Scope) {
    @(@($Scope.Name,$Scope.Identity,$Scope.Guid,$Scope.DistinguishedName,$Scope.Id) | ForEach-Object {[string]$_} | Where-Object {$_})
}
function Test-MonitorScopeReference($Assignment,[string[]]$Keys) {
    foreach ($property in @('CustomResourceScope','CustomRecipientWriteScope','ExclusiveRecipientWriteScope','CustomConfigWriteScope','ExclusiveConfigWriteScope')) {
        if ([string]$Assignment.$property -and $Keys -contains [string]$Assignment.$property) { return $true }
    }
    return $false
}
