#Requires -Version 5.1
<#
.SYNOPSIS
  Read-only live API diagnostics with optional Exchange Online administrative checks.
.DESCRIPTION
  Default mode is intended for an unattended monitoring computer with no Exchange
  Online PowerShell module or session. Uses config.ini to acquire app-only Graph
  and Exchange Online IMAP tokens and perform read-only Graph requests.
  The IMAP token check does not open an IMAP connection. Graph GETs do not prove
  write access or that access to other mailboxes is restricted.
  Specify -AdminChecks only on an administrator's computer with an existing
  Exchange Online session to inspect management scopes, RBAC and mailbox grants.
  No changes to permissions, messages, contacts or appointments are performed.
  Reports are private and contain tenant identifiers and API errors.
  Uses .NET HttpClient for Windows PowerShell 5.1 (.NET Framework 4.8 recommended).
.EXAMPLE
  .\Test-ExoMonitorPermissions-PS51-v1.2.ps1
.EXAMPLE
  Connect-ExchangeOnline -Prefix Cloud
  .\Test-ExoMonitorPermissions-PS51-v1.2.ps1 -AdminChecks
.EXAMPLE
  .\Test-ExoMonitorPermissions-PS51-v1.2.ps1 -AdminChecks -SkipGraph
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.ini'),
    [AllowEmptyString()][ValidatePattern('^[A-Za-z]*$')][string]$Prefix = 'Cloud',
    [ValidateNotNullOrEmpty()][string]$ScopeName,
    [guid]$SpObjectId = [guid]::Empty,
    [ValidateRange(5,120)][int]$TimeoutSeconds = 30,
    [switch]$AdminChecks,
    [switch]$SkipGraph
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'

if ($SkipGraph -and -not $AdminChecks) {
    throw 'Specify -AdminChecks together with -SkipGraph for administrative-only checks. By default the script tests live APIs without an EXO session.'
}

# Load the .NET Framework HTTP assembly; no Graph module is needed.
Add-Type -AssemblyName System.Net.Http

function Read-Config([string]$Path) {
    $settings = @{}; $section = ''; $n = 0
    foreach ($line in [IO.File]::ReadLines($Path, [Text.Encoding]::UTF8)) {
        $n++
        if ($line -match '^\s*(?:[#;].*)?$') { continue }
        if ($line -match '^\s*\[([A-Za-z]+)\]\s*$') {
            $section = $Matches[1]
            if ($settings.ContainsKey($section)) { throw "Duplicate INI section at line $n." }
            $settings[$section] = @{}; continue
        }
        if (-not $section -or $line -notmatch '^\s*([A-Za-z][A-Za-z0-9]*)\s*=(.*)$') { throw "Invalid INI syntax at line $n." }
        $key = $Matches[1]; $value = $Matches[2]
        if ($settings[$section].ContainsKey($key)) { throw "Duplicate INI key at line $n." }
        if ($key -notin @('ClientSecret','Password')) { $value = $value.Trim() }
        $settings[$section][$key] = $value
    }
    return $settings
}
function Read-Id([string]$Value,[string]$Label) {
    $id = [guid]::Empty
    if (-not [guid]::TryParse($Value,[ref]$id) -or $id -eq [guid]::Empty) { throw "Invalid $Label in config.ini." }
    return $id.ToString('D')
}
function Protect-Text([string]$Value) {
    if (-not $Value) { return '' }
    foreach ($secret in @($ini.Entra.ClientSecret,$ini.SMTP.Password,$script:GraphToken,$script:ImapToken)) {
        if ($secret) {
            $Value = $Value.Replace([string]$secret,'[REDACTED]')
            $Value = $Value.Replace([uri]::EscapeDataString([string]$secret),'[REDACTED]')
        }
    }
    $Value = $Value -replace '(?i)Bearer\s+[^\s"\x27]+','Bearer [REDACTED]'
    $Value = $Value -replace 'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+','[REDACTED JWT]'
    return $Value
}
function Write-Check([string]$Name,[string]$Status,[object]$Details) {
    $data = [pscustomobject]@{ Check=$Name; Status=$Status; Details=$Details }
    $checks.Add($data)
    $color = switch ($Status) { 'PASS' {'Green'} 'FAIL' {'Red'} 'WARN' {'Yellow'} default {'Gray'} }
    Write-Host "`n[$Status] $Name" -ForegroundColor $color
    if ($null -ne $Details) { Write-Host (Protect-Text ($Details | ConvertTo-Json -Depth 15)) }
}
function Get-ExoCommand([string]$Name) {
    $verb,$noun = $Name -split '-',2
    # Resolve the actual imported prefixed function, not an on-premises command
    # or an unprefixed export from the temporary module.
    $commandName = "$verb-$Prefix$noun"
    $found = @(Get-Command -Name $commandName -All -ErrorAction Stop | Where-Object {
        $_.ModuleName -eq $script:ExoCommandModule
    })
    if ($found.Count -ne 1) { throw "Could not resolve '$commandName' uniquely in the selected EXO module." }
    return $found[0]
}
function Invoke-Exo([string]$Name,[hashtable]$Parameters = @{}) {
    $command = Get-ExoCommand $Name
    & $command @Parameters -ErrorAction Stop
}
function Invoke-Check([string]$Name,[scriptblock]$Action) {
    try { & $Action }
    catch {
        $chain = @()
        $exception = $_.Exception
        while ($null -ne $exception) {
            $chain += [pscustomobject]@{ Type=$exception.GetType().FullName; Message=(Protect-Text $exception.Message) }
            $exception = $exception.InnerException
        }
        Write-Check $Name 'UNKNOWN' @{ Error=(Protect-Text $_.Exception.Message); Exceptions=$chain; Note='Check could not be completed; inspect the reported error.' }
    }
}
function ConvertTo-B64Url([byte[]]$Bytes) {
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_')
}
function Find-Certificate([string]$Thumbprint) {
    $thumb = $Thumbprint -replace '\s',''
    if ($thumb -notmatch '^[A-Fa-f0-9]{40}$') { throw 'Invalid certificate thumbprint.' }
    foreach ($location in @('CurrentUser','LocalMachine')) {
        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My',$location)
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
            foreach ($cert in $store.Certificates.Find([System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint,$thumb,$false)) {
                if ($cert.HasPrivateKey -and $cert.NotBefore -le (Get-Date) -and $cert.NotAfter -gt (Get-Date)) { return $cert }
            }
        } catch { continue } finally { $store.Close() }
    }
    throw 'No valid certificate with private key found in CurrentUser or LocalMachine My store.'
}
# Return HTTP status, headers and body even for HTTP 4xx/5xx.
# No redirects: secrets and bearer tokens must stay on the intended endpoint.
function Invoke-DiagnosticHttp {
    param(
        [Parameter(Mandatory=$true)][ValidateSet('GET','POST')][string]$Method,
        [Parameter(Mandatory=$true)][uri]$Uri,
        [hashtable]$Headers = @{},
        [hashtable]$Form
    )
    if ($Uri.Scheme -ne 'https' -or $Uri.Host -notin @('login.microsoftonline.com','graph.microsoft.com')) {
        throw 'Unexpected HTTP endpoint.'
    }
    $handler = $null; $client = $null; $request = $null; $response = $null
    $previousTls = [Net.ServicePointManager]::SecurityProtocol
    try {
        # On older Windows PowerShell installations TLS 1.2 might not be enabled.
        # Prefer the OS default when already selected; otherwise permit TLS 1.2.
        if ([int]$previousTls -ne 0) {
            [Net.ServicePointManager]::SecurityProtocol = $previousTls -bor [Net.SecurityProtocolType]::Tls12
        }
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.UseCookies = $false
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Uri)
        foreach ($key in $Headers.Keys) {
            if (-not $request.Headers.TryAddWithoutValidation([string]$key,[string]$Headers[$key])) {
                throw 'Could not set a required HTTP request header.'
            }
        }
        if ($Method -eq 'POST') {
            $fields = [System.Collections.Generic.Dictionary[string,string]]::new()
            foreach ($key in $Form.Keys) { $fields.Add([string]$key,[string]$Form[$key]) }
            $request.Content = [System.Net.Http.FormUrlEncodedContent]::new($fields)
            $fields.Clear()
        }
        # HttpClient does not throw on HTTP 403 unless EnsureSuccessStatusCode is called.
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $responseHeaders = @{}
        foreach ($header in $response.Headers) { $responseHeaders[[string]$header.Key] = $header.Value -join ',' }
        $body = ''
        if ($response.Content) {
            foreach ($header in $response.Content.Headers) { $responseHeaders[[string]$header.Key] = $header.Value -join ',' }
            $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        return [pscustomobject]@{ StatusCode=[int]$response.StatusCode; Headers=$responseHeaders; Content=$body }
    } finally {
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        if ($client) { $client.Dispose() } elseif ($handler) { $handler.Dispose() }
        [Net.ServicePointManager]::SecurityProtocol = $previousTls
    }
}

function Get-AppToken([string]$Resource) {
    $uri = "https://login.microsoftonline.com/$tenantId/oauth2/v2.0/token"
    $form = @{ client_id=$clientId; grant_type='client_credentials'; scope="$Resource/.default" }
    $cert = $null; $rsa = $null
    try {
        switch ($ini.Entra.Authentication) {
            'ClientSecret' {
                if ([string]::IsNullOrWhiteSpace($ini.Entra.ClientSecret) -or $ini.Entra.ClientSecret -eq 'REPLACE_ME') { throw 'Configure Entra ClientSecret.' }
                $form.client_secret = $ini.Entra.ClientSecret
            }
            'Certificate' {
                $cert = Find-Certificate $ini.Entra.CertificateThumbprint
                $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
                if (-not $rsa) { throw 'RSA private key unavailable.' }
                $now = [datetimeoffset]::UtcNow.ToUnixTimeSeconds()
                # The GetCertHash(HashAlgorithmName) overload is not available in .NET Framework.
                $sha256 = [System.Security.Cryptography.SHA256]::Create()
                try { $certHash = $sha256.ComputeHash($cert.RawData) } finally { $sha256.Dispose() }
                $header = @{ alg='PS256'; typ='JWT'; 'x5t#S256'=(ConvertTo-B64Url $certHash) } | ConvertTo-Json -Compress
                $payload = @{ aud=$uri; iss=$clientId; sub=$clientId; jti=[guid]::NewGuid().ToString(); nbf=($now-30); iat=$now; exp=($now+300) } | ConvertTo-Json -Compress
                $unsigned = (ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes($header))) + '.' + (ConvertTo-B64Url ([Text.Encoding]::UTF8.GetBytes($payload)))
                try {
                    $signature = $rsa.SignData([Text.Encoding]::ASCII.GetBytes($unsigned),[System.Security.Cryptography.HashAlgorithmName]::SHA256,[System.Security.Cryptography.RSASignaturePadding]::Pss)
                } catch {
                    throw 'Certificate signing with PS256 failed. Use an RSA key/provider supporting PSS (e.g. CNG), or the configured client-secret authentication.'
                }
                $form.client_assertion = "$unsigned.$(ConvertTo-B64Url $signature)"
                $form.client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
            }
            default { throw 'Authentication must be ClientSecret or Certificate.' }
        }
        $response = Invoke-DiagnosticHttp -Method POST -Uri $uri -Form $form
        try { $data = $response.Content | ConvertFrom-Json } catch { throw "Token endpoint returned a non-JSON response (HTTP $($response.StatusCode))." }
        if ($response.StatusCode -ne 200 -or -not $data.access_token) {
            # Never log the token endpoint's entire response or client assertion.
            throw "Token request failed: HTTP $($response.StatusCode); error=$($data.error); Entra codes=$($data.error_codes -join ','); correlation=$($data.correlation_id)"
        }
        return [string]$data.access_token
    } finally { $form.Clear(); if ($rsa) { $rsa.Dispose() }; if ($cert) { $cert.Dispose() } }
}
function Read-TokenClaims([string]$Token) {
    try {
        $parts = $Token.Split('.')
        if ($parts.Length -ne 3) { return $null }
        $b64 = $parts[1].Replace('-','+').Replace('_','/')
        $b64 += '=' * ((4 - ($b64.Length % 4)) % 4)
        $data = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) | ConvertFrom-Json
        # Diagnostic inspection only, not validation of the token signature.
        $caller = if ($data.appid) { $data.appid } else { $data.azp }
        return [pscustomobject]@{ Audience=$data.aud; TenantId=$data.tid; ClientId=$caller; ObjectId=$data.oid; Roles=@($data.roles | Where-Object { $_ }); DelegatedScope=$data.scp; IdType=$data.idtyp; ExpiresUnix=$data.exp }
    } catch { return $null }
}

# Read configuration before contacting any service.
$configFile = (Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).ProviderPath
$ini = Read-Config $configFile
$tenantId = Read-Id $ini.Entra.TenantId 'Entra TenantId'
$clientId = Read-Id $ini.Entra.ClientId 'Entra ClientId'
$mailboxId = Read-Id $ini.Mailbox.ObjectId 'Mailbox ObjectId'
$mailbox = [string]$ini.Mailbox.Address
if (-not $PSBoundParameters.ContainsKey('ScopeName') -and $ini.Administration.ScopeName) { $ScopeName=[string]$ini.Administration.ScopeName }
if (-not $PSBoundParameters.ContainsKey('SpObjectId') -and $ini.Administration.SpObjectId) {
    $SpObjectId=[guid](Read-Id $ini.Administration.SpObjectId 'Administration SpObjectId')
}
if ($AdminChecks -and -not $ScopeName) { throw 'Set [Administration] ScopeName or pass -ScopeName for administrative checks.' }
if ($SpObjectId -eq [guid]::Empty) { throw 'Set [Administration] SpObjectId or pass -SpObjectId with the mailbox enterprise application object ID.' }
if ($mailbox -notmatch '^[^\s@<>]+@[^\s@<>]+$') { throw 'Invalid mailbox address.' }
$script:GraphToken = $null; $script:ImapToken = $null
$checks = [System.Collections.Generic.List[object]]::new()
$started = [datetimeoffset]::UtcNow
Write-Check 'Configuration' 'INFO' @{ Mailbox=$mailbox; MailboxId=$mailboxId; TenantId=$tenantId; ClientId=$clientId; SpObjectId=$SpObjectId.ToString(); ScopeName=$ScopeName; Prefix=$Prefix; Authentication=$ini.Entra.Authentication; AdminChecksRequested=[bool]$AdminChecks }

# Administrative inspection is opt-in. The default path never discovers,
# imports or invokes ExchangeOnlineManagement or administrative cmdlets.
if ($AdminChecks) {
    # Identify the selected EXO session. Never silently fall back to on-premises cmdlets.
    $adminOk = $false
    $script:ExoCommandModule = $null
    $sessionInventory = @()
    try {
        $connectionCommand = Get-Command Get-ConnectionInformation -ErrorAction Stop
        $allConnections = @(& $connectionCommand -ErrorAction Stop)
        $sessionInventory = @($allConnections | Select-Object ConnectionId,State,ModulePrefix,TenantID,TokenStatus,IsEopSession,UserPrincipalName,ModuleName)
        Write-Check 'Exchange Online session inventory' 'INFO' @{ Connections=$sessionInventory; RequestedPrefix=$Prefix; ExpectedTenant=$tenantId }

        # ModulePrefix is available in EXO module 3.2 and later.
        if ($Prefix -and $connectionCommand.Parameters.ContainsKey('ModulePrefix')) {
            $prefixConnections = @(& $connectionCommand -ModulePrefix $Prefix -ErrorAction Stop)
        } else {
            $prefixConnections = @($allConnections | Where-Object { [string]$_.ModulePrefix -eq $Prefix })
        }
        $connected = @($prefixConnections | Where-Object { $_.State -eq 'Connected' -and $_.IsEopSession -ne $true })
        $candidates = @($connected | Where-Object { [string]$_.TenantID -eq $tenantId })
        if ($candidates.Count -eq 0) {
            throw "No connected EXO session matches prefix '$Prefix' and configured tenant. Found $($allConnections.Count) total session(s), $($connected.Count) connected with the requested prefix. Inspect the inventory."
        }

        # Verify the exported administrative cmdlet belongs to the selected EXO module.
        $probeName = "Get-${Prefix}ServicePrincipal"
        $probe = Get-Command -Name $probeName -ErrorAction Stop
        $matching = @($candidates | Where-Object {
            $sessionModule = [string]$_.ModuleName
            if ($sessionModule -and $probe.Module) {
                $leaf = [IO.Path]::GetFileName($sessionModule.TrimEnd([char[]]@('\','/')))
                if ($leaf -match '\.(psm1|psd1)$') { $leaf = [IO.Path]::GetFileNameWithoutExtension($leaf) }
                $leaf -eq $probe.ModuleName -or $sessionModule -eq $probe.Module.Path -or $sessionModule -eq $probe.Module.ModuleBase
            } else { $false }
        })
        if ($matching.Count -eq 1) {
            $connection = $matching[0]
            $script:ExoCommandModule = $probe.ModuleName
        } elseif ($candidates.Count -eq 1 -and $connected.Count -eq 1 -and $Prefix -and $probe.ModuleName -like 'tmpEXO*') {
            # Older module releases may report the temporary path in another format.
            # Only permit this fallback for a unique, explicitly prefixed EXO session.
            $connection = $candidates[0]
            $script:ExoCommandModule = $probe.ModuleName
            Write-Check 'Exchange Online module binding' 'WARN' @{ Module=$probe.ModuleName; Note='Unique prefixed EXO session found, but module-path metadata did not match exactly.' }
        } else {
            throw "Could not bind '$probeName' unambiguously to the configured EXO tenant. Inspect session inventory and use a unique Cloud-prefixed connection."
        }
        $adminOk = $true
        Write-Check 'Exchange Online connection' 'PASS' ($connection | Select-Object ConnectionId,UserPrincipalName,TenantID,State,ModulePrefix,TokenStatus,ModuleName)
    } catch {
        Write-Check 'Exchange Online connection' 'FAIL' @{ Error=(Protect-Text $_.Exception.Message); Connections=$sessionInventory; Note='Administrative checks skipped. Independent app-token and Graph checks will still run unless SkipGraph is specified.' }
    }

    if ($adminOk) {
        Invoke-Check 'Registered service principal' {
            $sp = Invoke-Exo 'Get-ServicePrincipal' @{ Identity=$SpObjectId.ToString() }
            $ok = @($sp).Count -eq 1 -and [string]$sp.AppId -eq $clientId -and [string]$sp.ObjectId -eq $SpObjectId.ToString()
            Write-Check 'Registered service principal' $(if ($ok) {'PASS'} else {'FAIL'}) ($sp | Select-Object DisplayName,AppId,ObjectId,Identity)
        }
        Invoke-Check 'Mailbox object ID' {
            $target = Invoke-Exo 'Get-Mailbox' @{ Identity=$mailbox }
            $ok = @($target).Count -eq 1 -and [string]$target.ExternalDirectoryObjectId -eq $mailboxId
            Write-Check 'Mailbox object ID' $(if ($ok) {'PASS'} else {'FAIL'}) ($target | Select-Object PrimarySmtpAddress,UserPrincipalName,ExternalDirectoryObjectId,RecipientTypeDetails,ExchangeGuid)
        }
        Invoke-Check 'Management scope' {
            $scope = Invoke-Exo 'Get-ManagementScope' @{ Identity=$ScopeName }
            if (@($scope).Count -ne 1 -or -not $scope.RecipientFilter) { throw 'No unique recipient scope/filter returned.' }
            $members = @(Invoke-Exo 'Get-Recipient' @{ Filter=[string]$scope.RecipientFilter; ResultSize='Unlimited' })
            $ok = $members.Count -eq 1 -and [string]$members[0].ExternalDirectoryObjectId -eq $mailboxId
            $status = if (-not $ok) {'FAIL'} elseif ($scope.RecipientRoot) {'WARN'} else {'PASS'}
            Write-Check 'Management scope' $status @{ Name=$scope.Name; RecipientFilter=$scope.RecipientFilter; RecipientRoot=[string]$scope.RecipientRoot; FilterMatchCount=$members.Count; FilterMatches=@($members | Select-Object -First 20 PrimarySmtpAddress,ExternalDirectoryObjectId,RecipientTypeDetails); Note='Preview uses the recipient filter; if RecipientRoot is set, review it separately. At most 20 matches shown.' }
        }
        Invoke-Check 'Application RBAC' {
            $auth = @(Invoke-Exo 'Test-ServicePrincipalAuthorization' @{ Identity=$SpObjectId.ToString(); Resource=$mailbox })
            $required = @('Application Mail.ReadWrite','Application Calendars.ReadWrite','Application Contacts.ReadWrite')
            $missing = @($required | Where-Object { $role=$_; -not ($auth | Where-Object { $_.RoleName -eq $role -and [string]$_.InScope -eq 'True' -and [string]$_.AllowedResourceScope -eq $ScopeName }) })
            $otherScopes = @($auth | Where-Object { [string]$_.AllowedResourceScope -ne $ScopeName } | Select-Object RoleName,AllowedResourceScope,InScope)
            $status = if ($missing.Count) {'FAIL'} elseif ($otherScopes.Count) {'WARN'} else {'PASS'}
            Write-Check 'Application RBAC' $status @{ Assignments=@($auth | Select-Object RoleName,GrantedPermissions,AllowedResourceScope,InScope); MissingRequiredRoles=$missing; OtherScopes=$otherScopes; Note='RBAC simulation bypasses API cache and excludes separate Entra grants.' }
        }
        Invoke-Check 'Role assignment inventory' {
            $assignments = @(Invoke-Exo 'Get-ManagementRoleAssignment' @{ RoleAssignee=$SpObjectId.ToString() })
            Write-Check 'Role assignment inventory' $(if ($assignments.Count) {'INFO'} else {'WARN'}) @($assignments | Select-Object Name,Role,RoleAssigneeName,Enabled,RecipientWriteScope,CustomRecipientWriteScope,CustomResourceScope)
        }
        Invoke-Check 'Mailbox IMAP and EWS settings' {
            $cas = Invoke-Exo 'Get-CASMailbox' @{ Identity=$mailbox }
            Write-Check 'Mailbox IMAP and EWS settings' $(if ($cas.ImapEnabled -eq $true) {'PASS'} else {'FAIL'}) ($cas | Select-Object ImapEnabled,EwsEnabled,EwsApplicationAccessPolicy,EwsAllowList,EwsBlockList)
        }
        Invoke-Check 'IMAP mailbox FullAccess' {
            $sp = Invoke-Exo 'Get-ServicePrincipal' @{ Identity=$SpObjectId.ToString() }
            if ([string]$sp.AppId -ne $clientId) { throw 'Exchange service principal does not match configured app.' }
            $permissions = @(Invoke-Exo 'Get-MailboxPermission' @{ Identity=$mailbox; User=[string]$sp.Identity })
            $allow = @($permissions | Where-Object { -not $_.Deny -and -not $_.IsInherited -and 'FullAccess' -in $_.AccessRights })
            $deny = @($permissions | Where-Object { $_.Deny -and 'FullAccess' -in $_.AccessRights })
            Write-Check 'IMAP mailbox FullAccess' $(if ($allow.Count -and -not $deny.Count) {'PASS'} else {'FAIL'}) @($permissions | Select-Object User,AccessRights,Deny,IsInherited)
        }
        Invoke-Check 'Organization EWS policy' {
            $org = Invoke-Exo 'Get-OrganizationConfig'
            Write-Check 'Organization EWS policy' 'INFO' ($org | Select-Object EwsEnabled,EwsApplicationAccessPolicy,EwsAllowList,EwsBlockList)
        }
        Invoke-Check 'EWS application ID policy (if supported)' {
            $command = Get-ExoCommand 'Get-OrganizationConfig'
            if (-not $command.Parameters.ContainsKey('RetrieveEwsOperationAccessPolicy')) {
                Write-Check 'EWS application ID policy (if supported)' 'UNKNOWN' 'RetrieveEwsOperationAccessPolicy unavailable in this session.'; return
            }
            $org = Invoke-Exo 'Get-OrganizationConfig' @{ RetrieveEwsOperationAccessPolicy=$true }
            Write-Check 'EWS application ID policy (if supported)' 'INFO' ($org | Select-Object EwsEnabled,EwsAllowedAppIDs)
        }
        Invoke-Check 'Legacy application access policy' {
            $policy = Invoke-Exo 'Test-ApplicationAccessPolicy' @{ Identity=$mailbox; AppId=$clientId }
            Write-Check 'Legacy application access policy' 'INFO' @{ Result=($policy | Select-Object AppId,Mailbox,AccessCheckResult); Note='Legacy policy applies to Entra-granted permissions; not a substitute for the Application RBAC test.' }
        }
    }
} else {
    Write-Check 'Administrative EXO checks' 'INFO' 'Not requested; no EXO module or connected administrator session required. Management scopes and RBAC assignments have not been inspected.'
}

if (-not $SkipGraph) {
    Invoke-Check 'Graph token' {
        $script:GraphToken = Get-AppToken 'https://graph.microsoft.com'
        $claims = Read-TokenClaims $script:GraphToken
        if ($null -eq $claims) { Write-Check 'Graph token' 'WARN' 'Token acquired; claims are opaque/unreadable. Live requests are authoritative.'; return }
        $ok = $claims.TenantId -eq $tenantId -and $claims.ClientId -eq $clientId -and $claims.ObjectId -eq $SpObjectId.ToString() -and -not $claims.DelegatedScope -and $claims.Audience -in @('https://graph.microsoft.com','00000003-0000-0000-c000-000000000000')
        $status = if (-not $ok) {'WARN'} elseif ($claims.Roles.Count) {'WARN'} else {'PASS'}
        Write-Check 'Graph token' $status @{ Claims=$claims; Note='Role-less Graph tokens can be valid with Exchange Application RBAC. Direct Graph roles require separate scope/consent review. Decoding is diagnostic only.' }
    }
    if ($script:GraphToken) {
        foreach ($endpoint in @(@{Name='Graph Inbox';Path='mailFolders/inbox/messages'},@{Name='Graph Calendar';Path='calendar/events'},@{Name='Graph Contacts';Path='contacts'})) {
            Invoke-Check $endpoint.Name {
                $uri = "https://graph.microsoft.com/v1.0/users/$mailboxId/$($endpoint.Path)?`$top=1&`$select=id"
                $clientRequestId = [guid]::NewGuid().ToString()
                $response = Invoke-DiagnosticHttp -Method GET -Uri $uri -Headers @{ Authorization="Bearer $script:GraphToken"; Prefer='outlook.body-content-type="text"'; 'client-request-id'=$clientRequestId; 'return-client-request-id'='true' }
                $body = $null; $errorCode = $null; $errorMessage = $null
                if ($response.StatusCode -ne 200) {
                    $body = Protect-Text $response.Content
                    try {
                        $errorData = $response.Content | ConvertFrom-Json
                        $errorCode = Protect-Text $errorData.error.code
                        $errorMessage = Protect-Text $errorData.error.message
                    } catch { }
                }
                Write-Check $endpoint.Name $(if ($response.StatusCode -eq 200) {'PASS'} else {'FAIL'}) @{ HttpStatus=[int]$response.StatusCode; ClientRequestId=$clientRequestId; RequestId=($response.Headers['request-id'] -join ','); Date=($response.Headers['Date'] -join ','); EwsPolicyReason=(Protect-Text ($response.Headers['X-EWS-Policy-Reason'] -join ',')); ErrorCode=$errorCode; ErrorMessage=$errorMessage; ErrorBody=$body; Note='Read-only request. Success body not stored; HTTP 200 does not prove write permissions.' }
            }
        }
    } else { Write-Check 'Graph live requests' 'UNKNOWN' 'No token available.' }
    Invoke-Check 'Exchange Online IMAP token' {
        $script:ImapToken = Get-AppToken 'https://outlook.office365.com'
        $claims = Read-TokenClaims $script:ImapToken
        if ($null -eq $claims) { Write-Check 'Exchange Online IMAP token' 'UNKNOWN' 'Token acquired but claims are not readable.'; return }
        $ok = 'IMAP.AccessAsApp' -in $claims.Roles -and $claims.ClientId -eq $clientId -and $claims.TenantId -eq $tenantId -and $claims.ObjectId -eq $SpObjectId.ToString() -and $claims.Audience -in @('https://outlook.office365.com','https://outlook.office365.com/','https://outlook.office.com','00000002-0000-0ff1-ce00-000000000000')
        Write-Check 'Exchange Online IMAP token' $(if ($ok) {'PASS'} else {'FAIL'}) @{ Claims=$claims; Note='Token role check only; no IMAP session is opened.' }
    }
} else { Write-Check 'Live API checks' 'INFO' 'Administrative-only mode: live Graph and IMAP token checks were not requested.' }

# Do not use the published status folder. Log private diagnostic metadata only.
function Resolve-FullPath([string]$Path,[string]$BasePath) {
    if ([IO.Path]::IsPathRooted($Path)) {
        # Reject drive-relative paths such as C:log or root-relative paths such as \status.
        if ($Path -notmatch '^(?:[A-Za-z]:[\\/]|[\\/]{2})') { throw 'Output path must be absolute or relative to the configuration directory.' }
        return [IO.Path]::GetFullPath($Path)
    }
    return [IO.Path]::GetFullPath([IO.Path]::Combine($BasePath,$Path))
}
$configRoot = Split-Path -Parent $configFile
$logDir = Resolve-FullPath 'log/exo-permissions' $configRoot
$statusSetting = if ($ini.Output.StatusDirectory) { [string]$ini.Output.StatusDirectory } else { 'status' }
$statusDir = Resolve-FullPath $statusSetting $configRoot
$statusPrefix = $statusDir.TrimEnd([char[]]@('\','/')) + [IO.Path]::DirectorySeparatorChar
$logPrefix = $logDir.TrimEnd([char[]]@('\','/')) + [IO.Path]::DirectorySeparatorChar
if ($logPrefix.StartsWith($statusPrefix,[StringComparison]::OrdinalIgnoreCase) -or $statusPrefix.StartsWith($logPrefix,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Refusing to overlap the private diagnostic directory and public status directory.'
}
foreach ($rootPath in @($logDir,$statusDir)) {
    $current = $rootPath
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            if ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing diagnostic output when the private or public directory uses a symlink or junction.' }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}
[IO.Directory]::CreateDirectory($logDir) | Out-Null
$reportPath = Join-Path $logDir ('permissions-' + [guid]::NewGuid().ToString() + '.json')
$report = [ordered]@{ Version='1.2-PS51'; Mode=$(if (-not $AdminChecks) {'LiveApi'} elseif ($SkipGraph) {'AdministrativeOnly'} else {'Combined'}); PowerShellVersion=$PSVersionTable.PSVersion.ToString(); StartedUtc=$started.ToString('o'); FinishedUtc=[datetimeoffset]::UtcNow.ToString('o'); Checks=$checks.ToArray() }
[IO.File]::WriteAllText($reportPath,($report | ConvertTo-Json -Depth 20),[Text.UTF8Encoding]::new($false))
$script:GraphToken = $null; $script:ImapToken = $null
Write-Host "`nPrivate report: $reportPath"
Write-Host 'No EXO settings or mailbox items were changed. UNKNOWN is not a pass.'
if (-not $AdminChecks) { Write-Host 'Live API checks do not verify the configured management scope or the full authorization boundary.' }
if (@($checks | Where-Object Status -eq 'FAIL').Count) { exit 1 }
if (@($checks | Where-Object Status -in @('WARN','UNKNOWN','SKIPPED')).Count) { exit 2 }
exit 0
