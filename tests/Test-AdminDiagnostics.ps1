#Requires -Version 7.2
# Offline administrative previews, Graph collection checks and diagnostic paths.
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$temp=Join-Path ([IO.Path]::GetTempPath()) ('monitor-admin-'+[guid]::NewGuid())
$null=New-Item -ItemType Directory -Path $temp
$ini=Join-Path $temp 'config.ini'
$tenant='22222222-2222-2222-2222-222222222222'
$app='33333333-3333-3333-3333-333333333333'
$principal='55555555-5555-5555-5555-555555555555'
$configuredId='11111111-1111-1111-1111-111111111111'
$resolvedId=$configuredId
$address='monitor@example.com'
function Write-FixtureConfig($HtmlPath,$StatusPath="private") {
    [IO.File]::WriteAllText($ini,@"
[Entra]
TenantId=$tenant
ClientId=$app
Authentication=ClientSecret
ClientSecret=offline
[Administration]
ScopeName=scope
SpObjectId=$principal
[Mailbox]
Address=monitor@example.com
ObjectId=$configuredId
[SMTP]
Server=127.0.0.1
Port=587
FromAddress=sender@example.com
[Output]
LogDirectory=private
StatusDirectory=$StatusPath
HtmlOutputPath=$HtmlPath
"@)
}
function Get-ConnectionInformation { @{ModulePrefix='Fixture';State='Connected';TokenStatus='Active';TenantID=$tenant} }
function Get-FixtureServicePrincipal { [pscustomobject]@{AppId=$app;ObjectId=$principal;Identity='fixture'} }
function Get-FixtureMailbox { [pscustomobject]@{PrimarySmtpAddress=$address;ExternalDirectoryObjectId=$resolvedId} }
function Get-FixtureRecipient { Get-FixtureMailbox }
function Get-FixtureManagementScope { [pscustomobject]@{Name='scope';RecipientFilter='old'} }
function Get-FixtureManagementRoleAssignment {
    foreach ($role in 'Mail','Calendars','Contacts') {
        [pscustomobject]@{RoleAssigneeName=$principal;Name=$role;Role="Application $role.ReadWrite";Enabled=$true;CustomResourceScope='scope'}
    }
}
function Get-FixtureCASMailbox { @{ImapEnabled=$true} }
function Get-FixtureMailboxPermission {}
foreach ($name in 'Set-FixtureManagementScope','Set-FixtureCASMailbox','Add-FixtureMailboxPermission',
    'Remove-FixtureManagementRoleAssignment','Remove-FixtureManagementScope','New-FixtureManagementScope',
    'New-FixtureManagementRoleAssignment','Test-FixtureServicePrincipalAuthorization') {
    Set-Item "Function:$name" { throw 'Unexpected administrative operation in preview.' }
}
function Assert-Rejection([scriptblock]$Action,$Reason) {
    try { & $Action } catch {
        if ($_.Exception.Message -notlike $Reason) { throw }
        return
    }
    throw "Expected rejection matching $Reason"
}
try {
    Write-FixtureConfig 'public/index.html'
    $switchScript=Join-Path $root 'Set-MonitorMailbox.ps1'
    $resetScript=Join-Path $root 'Reset-ExoMonitorPermissions.ps1'
    & $switchScript -ConfigPath $ini -Prefix Fixture *> $null
    $resolvedId=[guid]::NewGuid().ToString()
    Assert-Rejection { & $switchScript -ConfigPath $ini -Prefix Fixture } '*different object ID*'
    Assert-Rejection { & $switchScript -ConfigPath $ini -Prefix Fixture -Mailbox $address } '*different object ID*'
    $address='new@example.com'
    & $switchScript -ConfigPath $ini -Prefix Fixture -Mailbox $address *> $null
    $address='monitor@example.com'; $resolvedId=$configuredId
    & $resetScript -ConfigPath $ini -Prefix Fixture *> $null
    if (@(Get-ChildItem (Join-Path $temp 'private/permissions-rebuild') -Filter '*.before.json').Count -ne 1) {
        throw 'Missing private preview backup.'
    }
    Assert-Rejection { & $resetScript -ConfigPath $ini -Prefix Fixture -LogDirectory (Join-Path $temp 'public/backup') } '*overlap*'

    # Replace only the HTTP transport in a disposable copy. No tenant requests.
    $path=Join-Path $root 'Test-ExoMonitorPermissions-PS51-v1.2.ps1'
    $source=[IO.File]::ReadAllText($path)
    $ast=[Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null)
    $http=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-DiagnosticHttp'},$true)
    if (-not $http) { throw 'Could not isolate HTTP transport.' }
    $mock=@'
function Invoke-DiagnosticHttp($Method,$Uri,$Headers,$Form) {
    if ($Method -eq 'POST') { return @{StatusCode=200;Content='{"access_token":"opaque"}'} }
    return @{StatusCode=200;Headers=@{};Content=$fixtureContent}
}
'@
    $diagnostic=Join-Path $temp 'diagnostic.ps1'
    $null=New-Item -ItemType Directory -Path (Join-Path $temp 'lib')
    Copy-Item (Join-Path $root 'lib/AdminConfig.ps1') (Join-Path $temp 'lib')
    [IO.File]::WriteAllText($diagnostic,$source.Replace($http.Extent.Text,$mock))
    foreach ($fixtureContent in '{"value":[]}','{"value":[{"id":"sample"}]}','{}','{"value":{}}','{"value":[{}]}','invalid') {
        & $diagnostic -ConfigPath $ini *> $null
        $expected=if ($fixtureContent -in @('{"value":[]}','{"value":[{"id":"sample"}]}')) { 'PASS' } else { 'FAIL' }
        $file=Get-ChildItem (Join-Path $temp 'private/exo-permissions') -Filter '*.json'
        $reports=Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        $reads=@($reports.Checks | Where-Object Check -in 'Graph Inbox','Graph Calendar','Graph Contacts')
        if ($reads.Count -ne 3 -or @($reads | Where-Object Status -ne $expected).Count) { throw 'Incorrect Graph collection verdict.' }
        Remove-Item -LiteralPath $file.FullName
    }
    Write-FixtureConfig 'private/status.html' 'public'
    Assert-Rejection { & $diagnostic -ConfigPath $ini } '*overlap*'
    Assert-Rejection { & $resetScript -ConfigPath $ini -Prefix Fixture } '*overlap*'
    & (Join-Path $root 'Test-SmtpDiagnostics.ps1') -ConfigPath $ini -ConnectivityOnly *> $null
    if ($LASTEXITCODE -ne 5 -or (Test-Path (Join-Path $temp 'private/smtp-diag'))) { throw 'SMTP wrote to a public directory.' }
    if (Test-Path (Join-Path $temp 'public')) { throw 'Administrative previews wrote to the public directory.' }
    Write-Host 'Administrative preview, mailbox identity, diagnostic paths and Graph collection checks passed.'
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
