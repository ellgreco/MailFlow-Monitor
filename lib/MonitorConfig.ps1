# Shared configuration parsing and value validation. This file only defines functions and types.
class MonitorConfigurationException : System.Exception {
    MonitorConfigurationException([string]$message) : base($message) {}
}

function Read-MonitorIni {
    param([string]$Path, [hashtable]$Schema, [hashtable]$SelectedFields)
    $settings = @{}
    $sections = @{}
    $section = $null
    $lineNumber = 0
    foreach ($line in [IO.File]::ReadLines($Path, [Text.Encoding]::UTF8)) {
        $lineNumber++
        if ($line -match '^\s*(?:[;#].*)?$') { continue }
        if ($line -match '^\s*\[([A-Za-z]+)\]\s*$') {
            $section = $Matches[1]
            if (($Schema -and -not $Schema.ContainsKey($section)) -or $sections.ContainsKey($section)) {
                throw [MonitorConfigurationException]::new("Unknown or duplicate INI section at line $lineNumber.")
            }
            $sections[$section] = $true
            if (-not $SelectedFields -or $SelectedFields.ContainsKey($section)) { $settings[$section] = @{} }
            continue
        }
        if (-not $section -or $line -notmatch '^\s*([A-Za-z][A-Za-z0-9]*)\s*=(.*)$') {
            throw [MonitorConfigurationException]::new("Invalid INI syntax at line $lineNumber.")
        }
        $key = $Matches[1]
        if ($SelectedFields -and ($key -notin $SelectedFields[$section])) { continue }
        if (($Schema -and $key -notin $Schema[$section]) -or $settings[$section].ContainsKey($key)) {
            throw [MonitorConfigurationException]::new("Unknown or duplicate INI key at line $lineNumber.")
        }
        # Secrets can contain whitespace, equals signs, hashes and semicolons.
        $value = $Matches[2]
        if ($key -notin @('Password','ClientSecret')) { $value = $value.Trim() }
        $settings[$section][$key] = $value
    }
    return $settings
}
function Get-Setting([string]$Section,[string]$Key,[string]$Default = '',[switch]$Required) {
    $value = if ($ini.ContainsKey($Section) -and $ini[$Section].ContainsKey($Key)) { [string]$ini[$Section][$Key] } else { $Default }
    if ($value.Trim() -eq 'REPLACE_ME' -or ($Required -and [string]::IsNullOrWhiteSpace($value))) { throw [MonitorConfigurationException]::new("Set [$Section] $Key in config.ini.") }
    return $value
}
function Get-Id([string]$Section,[string]$Key,[switch]$Optional) {
    $value = Get-Setting $Section $Key
    if ($Optional -and -not $value) { return '' }
    $id = [guid]::Empty
    if (-not [guid]::TryParse($value,[ref]$id) -or $id -eq [guid]::Empty) { throw [MonitorConfigurationException]::new("[$Section] $Key must be a non-empty GUID.") }
    return $id.ToString('D')
}
function Get-Number([string]$Section,[string]$Key,[int]$Default,[int]$Min,[int]$Max) {
    $value = Get-Setting $Section $Key ([string]$Default)
    $number = 0
    if (-not [int]::TryParse($value,[ref]$number) -or $number -lt $Min -or $number -gt $Max) { throw [MonitorConfigurationException]::new("[$Section] $Key must be between $Min and $Max.") }
    return $number
}
function Get-Flag([string]$Key,[bool]$Default,[string]$Section='Verification') {
    $value = Get-Setting $Section $Key ($Default.ToString())
    $flag = $false
    if (-not [bool]::TryParse($value,[ref]$flag)) { throw [MonitorConfigurationException]::new("[$Section] $Key must be true or false.") }
    return $flag
}
function Get-Address([string]$Section,[string]$Key,[switch]$Optional) {
    $value = Get-Setting $Section $Key
    if ($Optional -and -not $value) { return '' }
    $parsed = $null
    if ($value -match '[\x00-\x1f\x7f]' -or -not [Net.Mail.MailAddress]::TryCreate($value,[ref]$parsed) -or $parsed.Address -cne $value) { throw [MonitorConfigurationException]::new("[$Section] $Key must be a plain email address.") }
    return $value
}
function Add-AppAuthentication([hashtable]$Parameters,[string]$Section,[string]$SecretParameter,[string]$ThumbParameter) {
    $mode = Get-Setting $Section 'Authentication' 'ClientSecret'
    $secret = Get-Setting $Section 'ClientSecret'
    $thumb = (Get-Setting $Section 'CertificateThumbprint') -replace '\s',''
    switch ($mode) {
        'ClientSecret' {
            if ([string]::IsNullOrWhiteSpace($secret) -or $thumb) { throw [MonitorConfigurationException]::new("[$Section] ClientSecret requires a secret and an empty CertificateThumbprint.") }
            $Parameters[$SecretParameter] = ConvertTo-SecureString -String $secret -AsPlainText -Force
        }
        'Certificate' {
            if ($secret -or $thumb -notmatch '^[0-9a-fA-F]{40}$') { throw [MonitorConfigurationException]::new("[$Section] Certificate requires an empty ClientSecret and a 40-character thumbprint.") }
            $Parameters[$ThumbParameter] = $thumb
        }
        default { throw [MonitorConfigurationException]::new("[$Section] Authentication must be ClientSecret or Certificate.") }
    }
}
function Test-Within([string]$Path,[string]$Directory) {
    $relative = [IO.Path]::GetRelativePath($Directory,$Path)
    return (-not [IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and -not $relative.StartsWith('..' + [IO.Path]::DirectorySeparatorChar))
}
function Assert-NoReparsePoint([string]$Path) {
    # Reject existing symlink/junction components for secret/output isolation.
    $current = $Path
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw [MonitorConfigurationException]::new('Configuration and output paths must not traverse symlinks or junctions.') }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Get-TraceDiagnosticConfig {
    param([Parameter(Mandatory)][string]$ConfigPath)
    $config = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigPath))
    if (-not [IO.File]::Exists($config)) { throw [MonitorConfigurationException]::new('Configuration file not found.') }
    Assert-NoReparsePoint $config
    $fields = @{
        Mailbox = @('Address')
        Entra = @('TenantId','ClientId')
        SMTP = @('FromAddress')
        Trace = @('Enabled','ClientId','Authentication','ClientSecret','CertificateThumbprint','LookbackHours')
        Monitoring = @('RequestTimeoutSeconds')
        Output = @('LogDirectory','HtmlOutputPath','StatusDirectory')
    }
    $ini = Read-MonitorIni -Path $config -SelectedFields $fields
    try {
        $configRoot = [IO.Path]::GetDirectoryName($config)
        $settings = @{
            TenantId = Get-Id Entra TenantId
            ClientId = Get-Id Trace ClientId
            FromAddress = Get-Address SMTP FromAddress
            ToAddress = Get-Address Mailbox Address
            Enabled = Get-Flag Enabled $false Trace
            Authentication = Get-Setting Trace Authentication 'ClientSecret'
            RequestTimeoutSeconds = Get-Number Monitoring RequestTimeoutSeconds 20 5 120
            LookbackHours = Get-Number Trace LookbackHours 48 1 168
            LogDirectory = [IO.Path]::GetFullPath((Get-Setting Output LogDirectory 'log'),$configRoot)
        }
        $mailboxApp = $ini.Entra.ClientId
        if ($mailboxApp -and $mailboxApp -ne 'REPLACE_ME' -and (Get-Id Entra ClientId) -eq $settings.ClientId) {
            throw [MonitorConfigurationException]::new('Use a separate trace application. The trace and mailbox client IDs match.')
        }
        $htmlPath = Get-Setting Output HtmlOutputPath
        $settings.StatusDirectory = if ($htmlPath) {
            [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($htmlPath,$configRoot))
        } else {
            [IO.Path]::GetFullPath((Get-Setting Output StatusDirectory 'status'),$configRoot)
        }
        Assert-NoReparsePoint $settings.LogDirectory
        Assert-NoReparsePoint $settings.StatusDirectory
        if ((Test-Within $settings.LogDirectory $settings.StatusDirectory) -or
            (Test-Within $settings.StatusDirectory $settings.LogDirectory) -or
            (Test-Within $config $settings.StatusDirectory)) {
            throw [MonitorConfigurationException]::new('Use separate private log and public status directories. The public directory must also exclude the INI.')
        }
        if ([IO.File]::Exists($settings.LogDirectory)) {
            throw [MonitorConfigurationException]::new('[Output] LogDirectory must be a directory.')
        }
        Add-AppAuthentication $settings Trace Secret Thumbprint
        return $settings
    } finally {
        $ini.Clear()
    }
}
