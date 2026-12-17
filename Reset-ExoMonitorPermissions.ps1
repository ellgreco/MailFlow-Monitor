#Requires -Version 5.1
<#
.SYNOPSIS
    Rebuilds the dedicated MailFlow Monitor v4 mailbox application RBAC scope.
.DESCRIPTION
    Preview by default. -Apply removes the monitor's existing six read/read-write
    role assignments (or the subset present), deletes/recreates the scope, and
    creates only the three required ReadWrite assignments. The new scope is
    restricted to exactly one mailbox using ExternalDirectoryObjectId.
    Existing IMAP access is preserved if correct, or added if missing.
    -RecreateImap also removes and re-adds the target mailbox's direct FullAccess.
    No Entra objects, credentials, API consents, mailbox data or other mailbox
    permissions are changed. A partial failure stops subsequent mutations;
    review the snapshot/log and rerun after resolving the error.
.EXAMPLE
    .\Reset-ExoMonitorPermissions.ps1 -ConfigPath .\config.ini
.EXAMPLE
    .\Reset-ExoMonitorPermissions.ps1 -ConfigPath .\config.ini -Apply -RecreateImap
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string]$Mailbox,
    [guid]$TenantId = [guid]::Empty,
    [guid]$AppId = [guid]::Empty,
    [guid]$SpObjectId = [guid]::Empty,
    [guid]$ExpectedMailboxId = [guid]::Empty,
    [ValidateNotNullOrEmpty()][string]$ScopeName,
    [ValidatePattern('^[A-Za-z0-9]*$')][AllowEmptyString()][string]$Prefix = 'Cloud',
    [ValidateNotNullOrEmpty()][string]$LogDirectory,
    [string]$ConfigPath,
    [switch]$Apply,
    [switch]$RecreateImap
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/AdminConfig.ps1')
# Explicit -ConfigPath selects the v4 mailbox app and target; never the trace app.
if ($ConfigPath) {
    $metadata=Read-MonitorAdminConfig $ConfigPath
    foreach ($name in @('TenantId','AppId','Mailbox','ExpectedMailboxId')) {
        $key=if ($name -eq 'ExpectedMailboxId') {'MailboxId'} else {$name}; $configured=$metadata[$key]
        if ($PSBoundParameters.ContainsKey($name) -and (Get-Variable -Name $name -ValueOnly) -ne $configured) { throw "Explicit $name disagrees with config.ini." }
        Set-Variable -Name $name -Value $configured
    }
    if (-not $PSBoundParameters.ContainsKey('SpObjectId')) { $SpObjectId=$metadata.SpObjectId }
    if (-not $PSBoundParameters.ContainsKey('ScopeName') -and $metadata.ScopeName) { $ScopeName=$metadata.ScopeName }
}
if (-not $Mailbox -or -not $ScopeName -or $TenantId -eq [guid]::Empty -or $AppId -eq [guid]::Empty -or $ExpectedMailboxId -eq [guid]::Empty) {
    throw 'Supply -ConfigPath with [Administration] ScopeName (or pass -ScopeName) or specify the mailbox, scope, tenant, application and expected mailbox object ID explicitly.'
}
$configRoot = if ($ConfigPath) { Split-Path -Parent (Convert-Path -LiteralPath $ConfigPath) } else { $PSScriptRoot }
$defaultIni = Join-Path $PSScriptRoot 'config.ini'
$outputSettings = if ($ConfigPath) { $metadata.Output }
    elseif ([IO.File]::Exists($defaultIni)) {
        # Explicit identities still need to respect the local publication directory.
        Read-MonitorAdminConfig $defaultIni -OutputOnly
    } else { @{} }
$LogDirectory = Get-MonitorAdminLogDirectory $configRoot $outputSettings 'permissions-rebuild' $LogDirectory
$RunId = [guid]::NewGuid().ToString()
$null = [IO.Directory]::CreateDirectory($LogDirectory)
$LogFile = Join-Path $LogDirectory "$RunId.log"
$SnapshotFile = Join-Path $LogDirectory "$RunId.before.json"

$RequiredRoles = @('Application Mail.ReadWrite', 'Application Calendars.ReadWrite', 'Application Contacts.ReadWrite')
$ManagedRoles = @('Application Mail.Read', 'Application Calendars.Read', 'Application Contacts.Read') + $RequiredRoles
$NewNames = @($RequiredRoles | ForEach-Object { 'MailFlow-' + ($_ -replace '^Application ', '') })

function Write-Log {
    param([string]$Message, [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO')
    $Line = '{0} [{1}] {2}' -f [datetime]::UtcNow.ToString('o'), $Level, $Message
    Add-Content -LiteralPath $LogFile -Value $Line -Encoding UTF8
    Write-Host $Line
}

function Get-ExoCommandName {
    param([Parameter(Mandatory)][string]$Name)
    $Parts = $Name -split '-', 2
    return ('{0}-{1}{2}' -f $Parts[0], $Prefix, $Parts[1])
}

function Invoke-Exo {
    param([Parameter(Mandatory)][string]$Name, [hashtable]$Arguments = @{})
    $Command = Get-ExoCommandName $Name
    & $Command @Arguments -ErrorAction Stop
}

function Test-ScopeReference {
    param($Assignment, [string[]]$ScopeKeys)
    foreach ($Property in @('CustomResourceScope', 'CustomRecipientWriteScope', 'ExclusiveRecipientWriteScope', 'CustomConfigWriteScope', 'ExclusiveConfigWriteScope')) {
        $Value = [string]$Assignment.$Property
        if ($Value -and $ScopeKeys -contains $Value) { return $true }
    }
    return $false
}

function Get-DirectFullAccess {
    param([object[]]$Permissions)
    @($Permissions | Where-Object {
        $_.AccessRights -contains 'FullAccess' -and [string]$_.Deny -eq 'False' -and [string]$_.IsInherited -eq 'False'
    })
}

function Assert-SingleRecipient {
    param([string]$Filter, [guid]$TargetId)
    if ([string]::IsNullOrWhiteSpace($Filter)) { throw 'Empty recipient filter.' }
    $MatchesFound = @(Invoke-Exo 'Get-Recipient' @{Filter=$Filter; ResultSize='Unlimited'})
    if ($MatchesFound.Count -ne 1 -or [string]$MatchesFound[0].ExternalDirectoryObjectId -ne $TargetId.ToString()) {
        throw 'Recipient filter does not resolve to exactly the intended mailbox. No new role grants will be made.'
    }
    Write-Log "Scope filter resolves to exactly one recipient: $($MatchesFound[0].PrimarySmtpAddress)" 'OK'
}

try {
    Write-Log "Mode: $(if ($Apply) {'APPLY'} else {'PREVIEW'}). Mailbox: $Mailbox; Scope: $ScopeName; Prefix: $Prefix"

    # Require the selected EXO session to belong to the expected tenant.
    $Connections = @(Get-ConnectionInformation -ErrorAction Stop | Where-Object {
        [string]$_.ModulePrefix -eq $Prefix -and [string]$_.State -eq 'Connected' -and [string]$_.IsEopSession -ne 'True'
    })
    if ($Connections.Count -ne 1 -or [string]$Connections[0].TenantID -ne $TenantId.ToString() -or [string]$Connections[0].TokenStatus -ne 'Active') {
        throw "Expected one active Exchange Online connection for tenant $TenantId with prefix '$Prefix'. Connect-ExchangeOnline first."
    }
    Write-Log "Connected tenant verified: $TenantId" 'OK'

    $Commands = @('Get-ServicePrincipal','Get-Mailbox','Get-Recipient','Get-ManagementScope',
        'Get-ManagementRoleAssignment','Test-ServicePrincipalAuthorization','Get-CASMailbox','Get-MailboxPermission',
        'Remove-ManagementRoleAssignment','Remove-ManagementScope','New-ManagementScope','New-ManagementRoleAssignment',
        'Set-CASMailbox','Add-MailboxPermission')
    if ($RecreateImap) { $Commands += 'Remove-MailboxPermission' }
    foreach ($Name in $Commands) {
        $null = Get-Command (Get-ExoCommandName $Name) -ErrorAction Stop
    }

    if ($SpObjectId -eq [guid]::Empty) {
        $resolved=@(Invoke-Exo 'Get-ServicePrincipal' | Where-Object { [string]$_.AppId -eq $AppId.ToString('D') })
        if ($resolved.Count -ne 1) { throw 'The configured mailbox application must resolve to one registered EXO service principal.' }
        $SpObjectId=[guid]$resolved[0].ObjectId
    }
    Write-Log 'v4 mailbox permissions only; the separate trace app is not managed here.'
    $Sp = Invoke-Exo 'Get-ServicePrincipal' @{Identity=$SpObjectId.ToString()}
    if ([string]$Sp.AppId -ne $AppId.ToString() -or [string]$Sp.ObjectId -ne $SpObjectId.ToString() -or -not $Sp.Identity) {
        throw 'Existing Exchange service principal does not match the supplied Entra IDs.'
    }
    $Target = Invoke-Exo 'Get-Mailbox' @{Identity=$Mailbox}
    $TargetId = [guid]$Target.ExternalDirectoryObjectId
    if ($TargetId -eq [guid]::Empty -or $TargetId -ne $ExpectedMailboxId -or [string]$Target.PrimarySmtpAddress -ne $Mailbox) {
        throw 'Mailbox address or Entra object ID does not match the expected target.'
    }
    $Filter = "ExternalDirectoryObjectId -eq '$TargetId'"
    Assert-SingleRecipient $Filter $TargetId

    # Inventory scope references before deleting anything. Never remove another
    # service principal's assignments or assignments from a different scope.
    $ScopeMatches = @(Invoke-Exo 'Get-ManagementScope' | Where-Object { $_.Name -eq $ScopeName })
    if ($ScopeMatches.Count -gt 1) { throw 'Management scope name is ambiguous.' }
    $Scope = $null
    $ScopeKeys = @($ScopeName)
    if ($ScopeMatches.Count -eq 1) {
        $Scope = $ScopeMatches[0]
        if ([string]$Scope.Exclusive -eq 'True') { throw 'Refusing to delete an exclusive management scope.' }
        if ($Scope.ScopeRestrictionType -and [string]$Scope.ScopeRestrictionType -ne 'RecipientScope') {
            throw 'Existing scope is not a recipient scope.'
        }
        $ScopeKeys += @(@($Scope.Identity, $Scope.Guid, $Scope.DistinguishedName, $Scope.Id) | ForEach-Object { [string]$_ } | Where-Object { $_ })
    }
    $Assignments = @(Invoke-Exo 'Get-ManagementRoleAssignment' @{RoleAssignee=$SpObjectId.ToString()})
    foreach ($Assignment in $Assignments) {
        if ([string]$Assignment.RoleAssigneeName -ne $SpObjectId.ToString() -or
            $ManagedRoles -notcontains [string]$Assignment.Role -or
            -not (Test-ScopeReference $Assignment $ScopeKeys) -or
            [string]$Assignment.Delegating -eq 'True' -or -not $Assignment.Name) {
            throw "Unexpected assignment '$($Assignment.Name)'. Review it manually; no permissions changed."
        }
    }
    if (-not $Scope -and $Assignments.Count -gt 0) { throw 'Assignments reference a missing scope; review manually.' }

    $OwnedNames = @($Assignments | ForEach-Object { [string]$_.Name })
    $AllAssignments = @(Invoke-Exo 'Get-ManagementRoleAssignment')
    foreach ($Assignment in $AllAssignments) {
        $IsOwned = ($OwnedNames -contains [string]$Assignment.Name -and [string]$Assignment.RoleAssigneeName -eq $SpObjectId.ToString())
        if (-not $IsOwned -and ((Test-ScopeReference $Assignment $ScopeKeys) -or $NewNames -contains [string]$Assignment.Name)) {
            throw "Scope or replacement assignment name is used by another assignment: '$($Assignment.Name)'. No permissions changed."
        }
    }

    $Cas = Invoke-Exo 'Get-CASMailbox' @{Identity=$Mailbox}
    $Acl = @(Invoke-Exo 'Get-MailboxPermission' @{Identity=$Mailbox; User=[string]$Sp.Identity})
    $Denies = @($Acl | Where-Object { $_.AccessRights -contains 'FullAccess' -and [string]$_.Deny -eq 'True' })
    if ($Denies.Count -gt 0) { throw 'FullAccess deny entry exists for the app. Review it manually; no permissions changed.' }
    $Direct = @(Get-DirectFullAccess $Acl)
    if ($RecreateImap -and $Direct.Count -gt 1) { throw 'Multiple direct FullAccess entries found. Review before rebuilding the IMAP grant.' }
    if ($RecreateImap -and $Direct.Count -eq 1 -and $Direct[0].InheritanceType -and [string]$Direct[0].InheritanceType -ne 'All') {
        throw 'Unexpected FullAccess inheritance type. Review before rebuilding the IMAP grant.'
    }

    $Snapshot = [ordered]@{
        TimestampUtc = [datetime]::UtcNow.ToString('o')
        TenantId = $TenantId.ToString()
        AppId = $AppId.ToString()
        SpObjectId = $SpObjectId.ToString()
        Mailbox = $Mailbox
        MailboxId = $TargetId.ToString()
        Scope = $(if ($Scope) { $Scope | Select-Object Name,Identity,Guid,RecipientFilter,RecipientRoot,Exclusive,ScopeRestrictionType } else { $null })
        RoleAssignments = @($Assignments | Select-Object Name,Identity,Role,RoleAssigneeName,CustomResourceScope,CustomRecipientWriteScope,Enabled,Delegating)
        ImapEnabled = $Cas.ImapEnabled
        MailboxPermissions = @($Acl | Select-Object User,AccessRights,Deny,IsInherited,InheritanceType)
        DesiredFilter = $Filter
        DesiredRoles = $RequiredRoles
    }
    $Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $SnapshotFile -Encoding UTF8
    Write-Log "Pre-change snapshot: $SnapshotFile"
    Write-Log "Remove $($Assignments.Count) existing monitor role assignment(s)."
    foreach ($Assignment in $Assignments) { Write-Log "  Remove: $($Assignment.Name) [$($Assignment.Role)]" }
    if ($Scope) { Write-Log "Remove existing management scope: $ScopeName" }
    Write-Log "Create management scope with filter: $Filter"
    foreach ($Role in $RequiredRoles) { Write-Log "  Create: $Role (scope $ScopeName)" }
    if ([string]$Cas.ImapEnabled -ne 'True') { Write-Log 'Enable IMAP on the target mailbox.' }
    if ($RecreateImap -and $Direct.Count -gt 0) { Write-Log 'Remove and re-add direct FullAccess for the app on the target mailbox.' }
    elseif ($Direct.Count -eq 0) { Write-Log 'Add missing direct FullAccess for the app on the target mailbox.' }
    else { Write-Log 'Keep existing correct direct FullAccess.' }

    if (-not $Apply) {
        Write-Log 'Preview complete. No Exchange changes made. Use -Apply to rebuild.' 'OK'
        return
    }

    Write-Log 'Beginning rebuild; Graph access may be interrupted until the new grants propagate.' 'WARN'
    foreach ($Assignment in $Assignments) {
        Write-Log "Removing assignment: $($Assignment.Name)"
        Invoke-Exo 'Remove-ManagementRoleAssignment' @{Identity=[string]$Assignment.Name; Confirm=$false} | Out-Null
    }
    if ($Scope) {
        Write-Log "Removing scope: $ScopeName"
        Invoke-Exo 'Remove-ManagementScope' @{Identity=$ScopeName; Confirm=$false} | Out-Null
    }
    Write-Log "Creating scope: $ScopeName"
    Invoke-Exo 'New-ManagementScope' @{Name=$ScopeName; RecipientRestrictionFilter=$Filter} | Out-Null

    # Check the scope returned by Exchange before granting any access.
    $NewScope = Invoke-Exo 'Get-ManagementScope' @{Identity=$ScopeName}
    if ([string]$NewScope.Exclusive -eq 'True' -or -not [string]::IsNullOrWhiteSpace([string]$NewScope.RecipientRoot)) {
        throw 'New scope has unexpected restrictions. No new role grants made.'
    }
    Assert-SingleRecipient ([string]$NewScope.RecipientFilter) $TargetId

    foreach ($Role in $RequiredRoles) {
        $Name = 'MailFlow-' + ($Role -replace '^Application ', '')
        Write-Log "Creating assignment: $Name"
        Invoke-Exo 'New-ManagementRoleAssignment' @{Name=$Name; App=$SpObjectId.ToString(); Role=$Role; CustomResourceScope=$ScopeName} | Out-Null
    }

    if ($RecreateImap -and $Direct.Count -eq 1) {
        Write-Log 'Removing the target mailbox direct FullAccess grant.'
        Invoke-Exo 'Remove-MailboxPermission' @{Identity=$Mailbox; User=[string]$Sp.Identity; AccessRights='FullAccess'; InheritanceType='All'; Confirm=$false} | Out-Null
    }
    if ($RecreateImap -or $Direct.Count -eq 0) {
        Write-Log 'Granting the app FullAccess on the target mailbox.'
        Invoke-Exo 'Add-MailboxPermission' @{Identity=$Mailbox; User=[string]$Sp.Identity; AccessRights='FullAccess'; InheritanceType='All'} | Out-Null
    }
    if ([string]$Cas.ImapEnabled -ne 'True') {
        Write-Log 'Enabling IMAP on the target mailbox.'
        Invoke-Exo 'Set-CASMailbox' @{Identity=$Mailbox; ImapEnabled=$true} | Out-Null
    }

    # Administrative verification does not establish live API authorization.
    $Auth = @(Invoke-Exo 'Test-ServicePrincipalAuthorization' @{Identity=$SpObjectId.ToString(); Resource=$Mailbox})
    $Auth | Format-Table RoleName,GrantedPermissions,AllowedResourceScope,InScope -AutoSize | Out-Host
    foreach ($Role in $RequiredRoles) {
        $Valid = @($Auth | Where-Object { $_.RoleName -eq $Role -and [string]$_.AllowedResourceScope -eq $ScopeName -and [string]$_.InScope -eq 'True' })
        if ($Valid.Count -ne 1) { throw "Administrative verification failed for $Role." }
        Write-Log "$Role is in scope." 'OK'
    }
    $FinalAssignments = @(Invoke-Exo 'Get-ManagementRoleAssignment' @{RoleAssignee=$SpObjectId.ToString()})
    if ($FinalAssignments.Count -ne $RequiredRoles.Count -or @($FinalAssignments | Where-Object {
        $RequiredRoles -notcontains [string]$_.Role -or [string]$_.Enabled -ne 'True' -or -not (Test-ScopeReference $_ @($ScopeName))
    }).Count -ne 0) { throw 'Final role assignment inventory is not exactly the expected three enabled scoped assignments.' }
    $FinalAcl = @(Invoke-Exo 'Get-MailboxPermission' @{Identity=$Mailbox; User=[string]$Sp.Identity})
    $FinalCas = Invoke-Exo 'Get-CASMailbox' @{Identity=$Mailbox}
    if (@(Get-DirectFullAccess $FinalAcl).Count -lt 1 -or [string]$FinalCas.ImapEnabled -ne 'True' -or @($FinalAcl | Where-Object { $_.AccessRights -contains 'FullAccess' -and [string]$_.Deny -eq 'True' }).Count -gt 0) {
        throw 'IMAP mailbox permission or enabled status verification failed.'
    }
    Write-Log 'IMAP enabled and direct FullAccess verified.' 'OK'
    Write-Log 'Administrative mailbox rebuild completed. Trace application and its Entra permissions were not changed. Test live Graph and IMAP authorization.' 'OK'
    Write-Host "`n[Mailbox]`nAddress=$Mailbox`nObjectId=$TargetId"
    Write-Host "`nLog: $LogFile`nSnapshot: $SnapshotFile"
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    Write-Log 'Stopped. If -Apply was used, some changes may already be committed. Review the saved snapshot and log; resolve the error and rerun the preview before applying again. No automatic rollback or permission broadening is attempted.' 'WARN'
    throw
}
