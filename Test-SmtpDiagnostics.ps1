#Requires -Version 7.2
<#
.SYNOPSIS
    Diagnose SMTP submission using the MailFlow Monitor config.ini.
.DESCRIPTION
    Uses the same System.Net.Mail.SmtpClient settings and message format as
    MailFlow Monitor 3.8. Performs DNS and TCP checks, then sends one test mail
    over mandatory STARTTLS. Captures exception messages and SMTP reply codes.
    No Graph/IMAP access, mailbox modifications or public status updates.
    Logs are private and separate from the monitor's latest.json.
.EXAMPLE
    pwsh -NoProfile -File .\Test-SmtpDiagnostics.ps1
.EXAMPLE
    pwsh -NoProfile -File .\Test-SmtpDiagnostics.ps1 -ConfigPath C:\Monitor\config.ini
.EXAMPLE
    pwsh -NoProfile -File .\Test-SmtpDiagnostics.ps1 -ConnectivityOnly
.NOTES
    Exit codes: 0 success; 1 DNS/TCP failure; 2 SMTP failure; 5 config/log error.
    A successful submission leaves a test message in the recipient mailbox.
    ConnectivityOnly does not test TLS, SMTP authentication or submission.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.ini'),
    [switch]$ConnectivityOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

class SmtpDiagnosticConfigurationException : System.Exception {
    SmtpDiagnosticConfigurationException([string]$message) : base($message) {}
}

function Read-SmtpIni {
    param([string]$Path)
    $settings = @{}
    $section = ''
    $lineNumber = 0
    foreach ($line in [IO.File]::ReadLines($Path, [Text.Encoding]::UTF8)) {
        $lineNumber++
        if ($line -match '^\s*(?:[;#].*)?$') { continue }
        if ($line -match '^\s*\[([^\]]+)\]\s*$') {
            $section = $Matches[1].Trim()
            if ($section -notin @('SMTP','Mailbox','Output')) { continue }
            if ($settings.ContainsKey($section)) { throw [SmtpDiagnosticConfigurationException]::new("Duplicate INI section at line $lineNumber.") }
            $settings[$section] = @{}
            continue
        }
        # Entra credentials and other unrelated sections are not loaded.
        if ($section -notin @('SMTP','Mailbox','Output')) { continue }
        if ($line -notmatch '^\s*([A-Za-z][A-Za-z0-9]*)\s*=(.*)$') { throw [SmtpDiagnosticConfigurationException]::new("Invalid INI syntax at line $lineNumber.") }
        $key = $Matches[1]
        $value = $Matches[2]
        if ($settings[$section].ContainsKey($key)) { throw [SmtpDiagnosticConfigurationException]::new("Duplicate INI key at line $lineNumber.") }
        # Preserve whitespace, equals signs and inline comment characters in passwords.
        if ($key -ne 'Password') { $value = $value.Trim() }
        $settings[$section][$key] = $value
    }
    return $settings
}

function Get-IniValue {
    param([string]$Section,[string]$Key,[string]$Default = '',[switch]$Required)
    $value = $Default
    if ($ini.ContainsKey($Section) -and $ini[$Section].ContainsKey($Key)) { $value = [string]$ini[$Section][$Key] }
    if ($Required -and ([string]::IsNullOrWhiteSpace($value) -or $value.Trim() -eq 'REPLACE_ME')) {
        throw [SmtpDiagnosticConfigurationException]::new("Missing or placeholder setting: [$Section] $Key.")
    }
    return $value
}

function Get-IniNumber {
    param([string]$Key,[int]$Default,[int]$Min,[int]$Max)
    $value = Get-IniValue SMTP $Key ([string]$Default)
    $number = 0
    if (-not [int]::TryParse($value,[ref]$number) -or $number -lt $Min -or $number -gt $Max) { throw [SmtpDiagnosticConfigurationException]::new("[SMTP] $Key must be between $Min and $Max.") }
    return $number
}

function Get-IniAddress {
    param([string]$Section,[string]$Key)
    $value = Get-IniValue $Section $Key -Required
    $address = $null
    if ($value -match '[\x00-\x1f\x7f]' -or -not [Net.Mail.MailAddress]::TryCreate($value,[ref]$address) -or $address.Address -cne $value) {
        throw [SmtpDiagnosticConfigurationException]::new("[$Section] $Key must be a plain email address.")
    }
    return $address
}

function Test-WithinPath {
    param([string]$Path,[string]$Directory)
    $relative = [IO.Path]::GetRelativePath($Directory,$Path)
    return (-not [IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and -not $relative.StartsWith('..' + [IO.Path]::DirectorySeparatorChar))
}

function Assert-NoReparsePoint {
    param([string]$Path)
    $current = $Path
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw [SmtpDiagnosticConfigurationException]::new('Configuration and log paths must not traverse symlinks or junctions.') }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

function Protect-DiagnosticText {
    param([AllowEmptyString()][string]$Text)
    # Redact known SMTP credentials and common AUTH encodings. Never record
    # raw protocol exchanges, configuration contents or Entra tokens.
    foreach ($secret in $redactions) {
        if (-not [string]::IsNullOrEmpty($secret)) { $Text = $Text.Replace($secret,'[REDACTED]') }
    }
    # Prevent control characters and multiline responses from forging log records.
    $Text = $Text -replace '[\r\n]+',' | '
    return ($Text -replace '[\x00-\x1f\x7f]','?')
}

function Write-DiagnosticLog {
    param([string]$Level,[string]$Message)
    $safe = Protect-DiagnosticText $Message
    $entry = '{0} [{1}] {2}' -f [DateTimeOffset]::UtcNow.ToString('o'),$Level,$safe
    [IO.File]::AppendAllText($logFile,$entry + [Environment]::NewLine,[Text.UTF8Encoding]::new($false))
    $color = switch ($Level) { 'ERROR' {'Red'} 'PASS' {'Green'} 'WARN' {'Yellow'} default {'Gray'} }
    Write-Host $entry -ForegroundColor $color
}

function Write-ExceptionDetails {
    param([System.Exception]$Exception)
    $depth = 0
    while ($null -ne $Exception -and $depth -lt 20) {
        Write-DiagnosticLog ERROR "Exception[$depth]: $($Exception.GetType().FullName)"
        Write-DiagnosticLog ERROR "Message: $($Exception.Message)"
        if ($Exception -is [Net.Mail.SmtpException]) {
            Write-DiagnosticLog ERROR "SMTP status: $([int]$Exception.StatusCode) ($($Exception.StatusCode))"
            if ($Exception.Message -match '\b[245]\.\d{1,3}\.\d{1,3}\b') { Write-DiagnosticLog ERROR "Enhanced SMTP status: $($Matches[0])" }
        }
        if ($Exception -is [Net.Mail.SmtpFailedRecipientException]) {
            Write-DiagnosticLog ERROR "Failed recipient: $($Exception.FailedRecipient)"
            Write-DiagnosticLog ERROR 'Recipient rejected during SMTP submission; examine the server response above.'
        }
        if ($Exception -is [Net.Sockets.SocketException]) {
            Write-DiagnosticLog ERROR "Socket error: $($Exception.SocketErrorCode)"
        }
        if ($Exception -is [Security.Authentication.AuthenticationException]) {
            Write-DiagnosticLog ERROR 'TLS authentication or certificate validation failed.'
        }
        $Exception = $Exception.InnerException
        $depth++
    }
}

# Read the existing INI without validating unrelated Graph/IMAP settings.
try {
    $config = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigPath))
    Assert-NoReparsePoint $config
    if (-not [IO.File]::Exists($config)) { throw [SmtpDiagnosticConfigurationException]::new('config.ini was not found.') }
    $ini = Read-SmtpIni $config
    $server = Get-IniValue SMTP Server -Required
    if ([Uri]::CheckHostName($server) -eq [UriHostNameType]::Unknown) { throw [SmtpDiagnosticConfigurationException]::new('[SMTP] Server must be a hostname or IP address.') }
    $port = Get-IniNumber Port 587 1 65535
    if ($port -eq 465) { throw [SmtpDiagnosticConfigurationException]::new('Port 465 uses implicit TLS, which the monitor SMTP client does not support. Use a STARTTLS endpoint.') }
    $timeout = Get-IniNumber TimeoutSeconds 30 1 300
    $username = Get-IniValue SMTP Username -Required:(-not $ConnectivityOnly)
    $password = Get-IniValue SMTP Password -Required:(-not $ConnectivityOnly)
    $from = Get-IniAddress SMTP FromAddress
    $to = Get-IniAddress Mailbox Address
    $root = [IO.Path]::GetDirectoryName($config)
    $logRoot = [IO.Path]::GetFullPath((Get-IniValue Output LogDirectory 'log'),$root)
    $htmlPath = Get-IniValue Output HtmlOutputPath
    $statusRoot = if ($htmlPath) {
        [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($htmlPath,$root))
    } else {
        [IO.Path]::GetFullPath((Get-IniValue Output StatusDirectory 'status'),$root)
    }
    $diagDirectory = Join-Path $logRoot 'smtp-diag'
    foreach ($path in @($logRoot,$statusRoot,$diagDirectory)) { Assert-NoReparsePoint $path }
    if ((Test-WithinPath $logRoot $statusRoot) -or (Test-WithinPath $statusRoot $logRoot) -or (Test-WithinPath $config $statusRoot)) { throw [SmtpDiagnosticConfigurationException]::new('Public status and private configuration/logs must be in separate directory trees.') }
    $testId = [guid]::NewGuid().ToString('D')
    $null = [IO.Directory]::CreateDirectory($diagDirectory)
    $logFile = Join-Path $diagDirectory "smtp-$testId.log"
    $redactions = @()
    if ($password) {
        $redactions = @(
            $password
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($password))
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("`0$username`0$password"))
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$username`0$username`0$password"))
        ) | Sort-Object -Property Length -Descending
    }
    $ini.Clear()
} catch {
    # Avoid displaying configuration parser errors containing raw source lines.
    $reason = $_.Exception.Message
    if ($_.Exception -isnot [SmtpDiagnosticConfigurationException]) { $reason = 'Unable to load configuration or initialize private logs. Check paths, INI syntax and permissions.' }
    [Console]::Error.WriteLine("Configuration failed: $reason")
    exit 5
}

$stage = 'Initialization'
$exitCode = 5
$tcp = $null
$smtp = $null
$mail = $null
try {
    Write-DiagnosticLog INFO "SMTP diagnostic $testId"
    Write-DiagnosticLog INFO "Endpoint: ${server}:$port; STARTTLS required; timeout ${timeout}s"
    Write-DiagnosticLog INFO "Sender: $($from.Address); recipient: $($to.Address)"
    Write-DiagnosticLog INFO "PowerShell version: $($PSVersionTable.PSVersion)"
    Write-DiagnosticLog INFO "Authentication: configured username/password; credentials not logged."
    $limit = [TimeSpan]::FromSeconds($timeout)

    $stage = 'DNS'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $addresses = @([Net.Dns]::GetHostAddressesAsync($server).WaitAsync($limit).GetAwaiter().GetResult())
    if (-not $addresses -or $addresses.Count -eq 0) { throw 'DNS returned no addresses.' }
    Write-DiagnosticLog PASS "DNS: $($addresses -join ', '); $($sw.ElapsedMilliseconds) ms"

    $stage = 'TCP'
    $sw.Restart()
    $tcp = [Net.Sockets.TcpClient]::new()
    $tcp.ConnectAsync($server,$port).WaitAsync($limit).GetAwaiter().GetResult()
    Write-DiagnosticLog PASS "TCP: connected to $($tcp.Client.RemoteEndPoint); $($sw.ElapsedMilliseconds) ms"
    $tcp.Dispose()
    $tcp = $null

    if ($ConnectivityOnly) {
        Write-DiagnosticLog INFO 'Connectivity-only mode: no TLS, AUTH or email submission attempted.'
        $exitCode = 0
    } else {
        $stage = 'SMTP'
        $mail = [Net.Mail.MailMessage]::new($from,$to)
        $mail.SubjectEncoding = [Text.Encoding]::ASCII
        $mail.BodyEncoding = [Text.Encoding]::UTF8
        $mail.Subject = "SMTP-MAILFLOW-TEST $testId"
        $mail.Body = "Mail flow verification ID: $testId"
        $mail.IsBodyHtml = $false
        $mail.Headers.Add('Message-ID',('<{0}@{1}>' -f $testId,$from.Host))
        $smtp = [Net.Mail.SmtpClient]::new($server,$port)
        $smtp.EnableSsl = $true
        $smtp.UseDefaultCredentials = $false
        $smtp.DeliveryMethod = [Net.Mail.SmtpDeliveryMethod]::Network
        $smtp.Credentials = [Net.NetworkCredential]::new($username,$password)
        $smtp.Timeout = 1000 * $timeout
        Write-DiagnosticLog INFO "Submitting test message: $($mail.Subject)"
        $sw.Restart()
        $smtp.Send($mail)
        Write-DiagnosticLog PASS "SMTP server accepted the message; $($sw.ElapsedMilliseconds) ms."
        Write-DiagnosticLog INFO 'Mailbox delivery was not checked. Test email is not automatically deleted.'
        $exitCode = 0
    }
} catch {
    $exitCode = switch ($stage) { 'DNS' {1} 'TCP' {1} 'SMTP' {2} default {5} }
    try {
        Write-DiagnosticLog ERROR "Failed stage: $stage"
        Write-ExceptionDetails $_.Exception
    } catch {
        [Console]::Error.WriteLine('Could not write private diagnostic log.')
        $exitCode = 5
    }
} finally {
    if ($null -ne $tcp) { $tcp.Dispose() }
    if ($null -ne $smtp) { $smtp.Dispose() }
    if ($null -ne $mail) { $mail.Dispose() }
    $password = $null
    try { Write-DiagnosticLog INFO "Exit code: $exitCode" } catch { $exitCode = 5 }
    $redactions = @()
    Write-Host "Private diagnostic log: $logFile"
}
exit $exitCode
