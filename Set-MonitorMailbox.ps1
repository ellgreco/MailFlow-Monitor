#Requires -Version 5.1
<#
.SYNOPSIS
  Preview or switch the dedicated MailFlow Monitor v4 scope to one mailbox.
.DESCRIPTION
  Requires an existing Exchange Online administrative session. No changes without
  -Apply. Check the scope is dedicated to this monitor before applying. Old IMAP
  grants are not removed automatically. See README for the cleanup procedure.
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string]$Mailbox,
    [ValidateNotNullOrEmpty()][string]$Scope,
    [guid]$SpObjectId = [guid]::Empty,
    [guid]$TenantId = [guid]::Empty,
    [guid]$AppId = [guid]::Empty,
    [string]$ConfigPath,
    [AllowEmptyString()][ValidatePattern('^[A-Za-z0-9]*$')][string]$Prefix = 'Cloud',
    [switch]$Apply,
    [switch]$EnableImap
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/AdminConfig.ps1')
if ($ConfigPath) {
    $metadata=Read-MonitorAdminConfig $ConfigPath
    if ($PSBoundParameters.ContainsKey('TenantId') -and $TenantId -ne $metadata.TenantId) { throw 'TenantId disagrees with config.ini.' }
    if ($PSBoundParameters.ContainsKey('AppId') -and $AppId -ne $metadata.AppId) { throw 'AppId disagrees with config.ini.' }
    $TenantId=$metadata.TenantId; $AppId=$metadata.AppId
    if (-not $PSBoundParameters.ContainsKey('Scope') -and $metadata.ScopeName) { $Scope=$metadata.ScopeName }
    if (-not $PSBoundParameters.ContainsKey('SpObjectId')) { $SpObjectId=$metadata.SpObjectId }
    if (-not $PSBoundParameters.ContainsKey('Mailbox')) { $Mailbox=$metadata.Mailbox }
}
if (-not $Mailbox -or -not $Scope) { throw 'Set the target mailbox and existing dedicated scope with -Mailbox/-Scope or [Mailbox] Address and [Administration] ScopeName in -ConfigPath.' }
if ($SpObjectId -eq [guid]::Empty -and $AppId -eq [guid]::Empty) { throw 'Specify -SpObjectId or -ConfigPath for the mailbox app.' }
Assert-MonitorAdminSession $Prefix $TenantId

# Resolve only the requested EXO command family; do not fall back to on-premises.
$commands = @{}
foreach ($name in @('Get-Mailbox','Get-Recipient','Get-ServicePrincipal',
    'Get-ManagementScope','Set-ManagementScope','Get-ManagementRoleAssignment','Get-CASMailbox','Set-CASMailbox',
    'Get-MailboxPermission','Add-MailboxPermission','Test-ServicePrincipalAuthorization')) {
    $verb,$noun = $name -split '-',2
    $commands[$name] = Get-Command -Name "$verb-$Prefix$noun" -ErrorAction Stop
}
if ($SpObjectId -eq [guid]::Empty) {
    $resolved=@(& $commands['Get-ServicePrincipal'] -ErrorAction Stop | Where-Object { [string]$_.AppId -eq $AppId.ToString('D') })
    if ($resolved.Count -ne 1) { throw 'Configured mailbox application must resolve to one registered EXO service principal.' }
    $SpObjectId=[guid]$resolved[0].ObjectId
}
$sp = & $commands['Get-ServicePrincipal'] -Identity $SpObjectId.ToString() -ErrorAction Stop
if (@($sp).Count -ne 1 -or [string]$sp.ObjectId -ne $SpObjectId.ToString() -or -not $sp.Identity) {
    throw 'Unable to resolve the requested registered Exchange service principal.'
}
if ($AppId -ne [guid]::Empty -and [string]$sp.AppId -ne $AppId.ToString('D')) { throw 'Service principal does not match configured mailbox application.' }
$target = & $commands['Get-Mailbox'] -Identity $Mailbox -ErrorAction Stop
if (@($target).Count -ne 1) { throw 'Mailbox must resolve uniquely.' }
$targetId = [guid]$target.ExternalDirectoryObjectId
if ($targetId -eq [guid]::Empty) { throw 'Mailbox object ID missing.' }
if ($ConfigPath -and $Mailbox -eq $metadata.Mailbox -and $targetId -ne $metadata.MailboxId) {
    throw 'The configured mailbox address resolves to a different object ID. Verify the mailbox before changing permissions.'
}
if ([string]$target.PrimarySmtpAddress -ne $Mailbox) {
    throw 'Use the target mailbox primary SMTP address.'
}
$currentScope = & $commands['Get-ManagementScope'] -Identity $Scope -ErrorAction Stop
if (@($currentScope).Count -ne 1 -or -not $currentScope.RecipientFilter) {
    throw 'The existing recipient management scope could not be resolved.'
}
if ([string]$currentScope.Exclusive -eq 'True' -or ($currentScope.ScopeRestrictionType -and [string]$currentScope.ScopeRestrictionType -ne 'RecipientScope') -or -not [string]::IsNullOrWhiteSpace([string]$currentScope.RecipientRoot)) { throw 'Refusing to change an unexpected or restricted management scope.' }
$keys=@(Get-MonitorScopeReferenceKeys $currentScope)
$required=@('Application Mail.ReadWrite','Application Calendars.ReadWrite','Application Contacts.ReadWrite')
$owned=@(& $commands['Get-ManagementRoleAssignment'] -RoleAssignee $SpObjectId.ToString() -ErrorAction Stop)
foreach ($a in $owned) {
    if ([string]$a.RoleAssigneeName -ne $SpObjectId.ToString() -or [string]$a.Role -notin ($required+@('Application Mail.Read','Application Calendars.Read','Application Contacts.Read')) -or -not (Test-MonitorScopeReference $a $keys) -or [string]$a.Delegating -eq 'True') { throw 'Unexpected assignment on mailbox application. Review before changing scope.' }
}
foreach ($role in $required) { if (@($owned | Where-Object { [string]$_.Role -eq $role -and [string]$_.Enabled -eq 'True' }).Count -ne 1) { throw "Required role is missing or ambiguous: $role. Use Reset-ExoMonitorPermissions.ps1 first." } }
$all=@(& $commands['Get-ManagementRoleAssignment'] -ErrorAction Stop)
foreach ($a in $all) {
    if ((Test-MonitorScopeReference $a $keys) -and ([string]$a.RoleAssigneeName -ne $SpObjectId.ToString() -or $owned.Name -notcontains $a.Name)) { throw 'Management scope is shared with another assignment; no change made.' }
}
$filter = "ExternalDirectoryObjectId -eq '$targetId'"
$matched = @(& $commands['Get-Recipient'] -Filter $filter -ResultSize Unlimited -ErrorAction Stop)
if ($matched.Count -ne 1 -or [string]$matched[0].ExternalDirectoryObjectId -ne $targetId.ToString()) {
    throw 'The proposed scope must match exactly the intended mailbox.'
}
$cas = & $commands['Get-CASMailbox'] -Identity $Mailbox -ErrorAction Stop
$permissions = @(& $commands['Get-MailboxPermission'] -Identity $Mailbox -User $sp.Identity -ErrorAction Stop)
if (@($permissions | Where-Object { $_.Deny -and 'FullAccess' -in $_.AccessRights }).Count -gt 0) {
    throw 'A FullAccess deny entry exists. Inspect permissions manually.'
}
$hasFullAccess = @($permissions | Where-Object { -not $_.Deny -and -not $_.IsInherited -and 'FullAccess' -in $_.AccessRights }).Count -gt 0
Write-Host "Service principal: $($sp.DisplayName) ($($sp.ObjectId))"
Write-Host "Scope: $Scope"
Write-Host "Current filter: $($currentScope.RecipientFilter)"
Write-Host "Proposed filter: $filter"
$matched | Format-Table PrimarySmtpAddress,ExternalDirectoryObjectId -AutoSize | Out-Host
Write-Host "New mailbox IMAP enabled: $($cas.ImapEnabled); direct FullAccess: $hasFullAccess"
Write-Warning 'This replaces the scope for all attached role assignments. Confirm it is dedicated to this monitor. Old IMAP grants require separate cleanup.'
if (-not $cas.ImapEnabled -and -not $EnableImap) {
    Write-Warning 'IMAP is disabled. Use -EnableImap only if approved by mailbox security policy.'
    if ($Apply) { throw 'No changes applied because IMAP is disabled.' }
}
if ($Apply) {
    & $commands['Set-ManagementScope'] -Identity $Scope -RecipientRestrictionFilter $filter -ErrorAction Stop | Out-Host
    if (-not $hasFullAccess) {
        & $commands['Add-MailboxPermission'] -Identity $Mailbox -User $sp.Identity -AccessRights FullAccess -ErrorAction Stop | Out-Host
    }
    if (-not $cas.ImapEnabled -and $EnableImap) {
        & $commands['Set-CASMailbox'] -Identity $Mailbox -ImapEnabled $true -ErrorAction Stop | Out-Host
    }
    $updated = & $commands['Get-ManagementScope'] -Identity $Scope -ErrorAction Stop
    $verified = @(& $commands['Get-Recipient'] -Filter $updated.RecipientFilter -ResultSize Unlimited -ErrorAction Stop)
    if ($verified.Count -ne 1 -or [string]$verified[0].ExternalDirectoryObjectId -ne $targetId.ToString('D')) { throw 'Changed scope did not resolve to exactly the requested mailbox. Review immediately.' }
    $updated | Format-List Name,RecipientFilter | Out-Host
    $auth=@(& $commands['Test-ServicePrincipalAuthorization'] -Identity $sp.Identity -Resource $Mailbox -ErrorAction Stop)
    $auth | Format-Table RoleName,GrantedPermissions,AllowedResourceScope,InScope -AutoSize | Out-Host
    foreach ($role in $required) { if (@($auth | Where-Object { $_.RoleName -eq $role -and [string]$_.AllowedResourceScope -eq $Scope -and [string]$_.InScope -eq 'True' }).Count -ne 1) { throw "Administrative authorization failed for $role." } }
    $updatedPermissions=@(& $commands['Get-MailboxPermission'] -Identity $Mailbox -User $sp.Identity -ErrorAction Stop)
    $updatedPermissions | Format-Table User,AccessRights,Deny,IsInherited | Out-Host
    if (@($updatedPermissions | Where-Object { $_.Deny -and 'FullAccess' -in $_.AccessRights }).Count -or -not @($updatedPermissions | Where-Object { -not $_.Deny -and -not $_.IsInherited -and 'FullAccess' -in $_.AccessRights }).Count) { throw 'Final IMAP FullAccess verification failed.' }
    $updatedCas=& $commands['Get-CASMailbox'] -Identity $Mailbox -ErrorAction Stop
    $updatedCas | Format-List ImapEnabled | Out-Host
    if (-not $updatedCas.ImapEnabled) { throw 'Final IMAP enablement verification failed.' }
    Write-Host 'Verify the three Graph roles and allow time for propagation. Review obsolete IMAP grants separately.'
} else {
    Write-Host 'PREVIEW ONLY: no changes made. Review the proposed scope before rerunning with -Apply.'
}
Write-Host 'The separate [Trace] application and Entra consent are unchanged.'
Write-Host "`nUpdate only the [Mailbox] section in your existing private config.ini:"
Write-Host "[Mailbox]`nAddress=$Mailbox`nObjectId=$targetId"
