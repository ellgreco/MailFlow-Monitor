# App-only OAuth for the monitor and its read-only trace diagnostic.
function Get-B64Url([byte[]]$Bytes) { [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+','-').Replace('/','_') }
function Get-PrivateCertificate([string]$Thumbprint) {
    $normalized = ($Thumbprint -replace '\s','').ToUpperInvariant()
    if ($normalized -notmatch '^[0-9A-F]{40}$') { throw 'Certificate thumbprint must be SHA-1 hex.' }
    foreach ($location in @('CurrentUser','LocalMachine')) {
        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My',$location)
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
            $certs = $store.Certificates.Find([System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint,$normalized,$false)
            foreach ($cert in $certs) {
                if ($cert.HasPrivateKey -and $cert.NotBefore -le (Get-Date) -and $cert.NotAfter -gt (Get-Date)) { return $cert }
            }
        } catch { if ($location -eq 'LocalMachine') { throw 'Unable to open certificate store or read private key.' } }
        finally { $store.Dispose() }
    }
    throw 'Valid certificate with private key not found.'
}
# GraphMail uses one client per worker. Tokens are attached to each Graph GET,
# never to the shared client's headers or the Entra token POST.
function New-GraphMailClient {
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false
    $client=[Net.Http.HttpClient]::new($handler)
    $client.Timeout=[Threading.Timeout]::InfiniteTimeSpan
    return $client
}
function Send-GraphMailRequest($Context,[Net.Http.HttpRequestMessage]$Request,[string]$Stage,[int]$RequestSeconds) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $remaining=($Context.DeadlineUtc-[datetimeoffset]::UtcNow).TotalMilliseconds
    $limitMs=[int][math]::Floor([math]::Min(1000.0*$RequestSeconds,$remaining))
    $limit=if ($remaining -le 1000*$RequestSeconds) { $Context.Limit } else { 'RequestTimeoutSeconds' }
    if ($limitMs -lt 1) {
        Write-Diagnostic Graph $Stage DeadlineReached @{Attempt=$Context.Attempt;Limit=$Context.Limit}
        throw [TimeoutException]::new('GraphMail budget exhausted before request.')
    }
    Write-Log "GraphMail $Stage request started (attempt $($Context.Attempt), limit ${limitMs} ms, $limit)."
    $cancel=[Threading.CancellationTokenSource]::new($limitMs)
    try {
        $task=$Context.Client.SendAsync($Request,[Net.Http.HttpCompletionOption]::ResponseContentRead,$cancel.Token)
        return $task.WaitAsync($cancel.Token).GetAwaiter().GetResult()
    } catch {
        if ($cancel.IsCancellationRequested) {
            Write-Diagnostic Graph $Stage RequestTimeout @{Attempt=$Context.Attempt;Limit=$limit;LimitMs=$limitMs;ElapsedMs=$clock.ElapsedMilliseconds}
            throw [TimeoutException]::new('GraphMail HTTP request exceeded its deadline.')
        }
        throw
    } finally { $cancel.Dispose() }
}
function Get-AppToken {
    param(
        [guid]$ApplicationId, [string]$Resource, [securestring]$Secret, [string]$Thumbprint,
        [guid]$AuthorityTenantId = $TenantId,
        [int]$HttpTimeoutSeconds = $RequestTimeoutSeconds,
        [int]$MinimumLifetimeSeconds = [math]::Max($TimeoutSeconds + 2*$HttpTimeoutSeconds,600),
        [hashtable]$GraphContext
    )
    $uri = "https://login.microsoftonline.com/$AuthorityTenantId/oauth2/v2.0/token"
    $form = @{ client_id = $ApplicationId.ToString(); grant_type = 'client_credentials'; scope = "$Resource/.default" }
    $rsa = $null; $cert = $null
    try {
        if ($Secret) {
            $form.client_secret = [pscredential]::new('app',$Secret).GetNetworkCredential().Password
        } else {
            # Microsoft Entra certificate assertion: PS256 and SHA-256 certificate thumbprint.
            $cert = Get-PrivateCertificate $Thumbprint
            $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
            if (-not $rsa) { throw 'An RSA certificate is required.' }
            $now = [datetimeoffset]::UtcNow.ToUnixTimeSeconds()
            $header = @{ alg='PS256'; typ='JWT'; 'x5t#S256'=(Get-B64Url ($cert.GetCertHash([System.Security.Cryptography.HashAlgorithmName]::SHA256))) } | ConvertTo-Json -Compress
            $payload = @{ aud=$uri; iss=$ApplicationId.ToString(); sub=$ApplicationId.ToString(); jti=[guid]::NewGuid().ToString(); nbf=($now-30); iat=$now; exp=($now+300) } | ConvertTo-Json -Compress
            $assertion = (Get-B64Url ([Text.Encoding]::UTF8.GetBytes($header))) + '.' + (Get-B64Url ([Text.Encoding]::UTF8.GetBytes($payload)))
            $signature = $rsa.SignData([Text.Encoding]::ASCII.GetBytes($assertion),[System.Security.Cryptography.HashAlgorithmName]::SHA256,[System.Security.Cryptography.RSASignaturePadding]::Pss)
            $form.client_assertion = "$assertion.$(Get-B64Url $signature)"
            $form.client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        }
        if ($GraphContext) {
            $request=[Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post,$uri)
            $http=$null
            try {
                $fields=[Collections.Generic.Dictionary[string,string]]::new()
                foreach ($key in $form.Keys) { $fields.Add($key,$form[$key]) }
                $request.Content=[Net.Http.FormUrlEncodedContent]::new($fields)
                $http=Send-GraphMailRequest $GraphContext $request OAuthToken $HttpTimeoutSeconds
                $text=$http.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if (-not $http.IsSuccessStatusCode) {
                    $aadCodes=@([regex]::Matches($text,'\bAADSTS[0-9]{4,10}\b') | ForEach-Object Value | Select-Object -Unique -First 5)
                    Write-Diagnostic Graph OAuthToken UnexpectedHttpStatus @{HttpStatus=[int]$http.StatusCode; EntraErrorCodes=$aadCodes}
                    $null=$http.EnsureSuccessStatusCode()
                }
                $response=$text | ConvertFrom-Json -ErrorAction Stop
            } finally { if ($http) { $http.Dispose() }; $request.Dispose() }
        } else {
            $response = Invoke-RestMethod -Uri $uri -Method Post -Body $form -ContentType 'application/x-www-form-urlencoded' -TimeoutSec $HttpTimeoutSeconds -MaximumRedirection 0
        }
        if (-not $response.access_token) { throw 'Token not returned.' }
        if ([int]$response.expires_in -lt $MinimumLifetimeSeconds) { throw 'Token lifetime is shorter than configured monitoring window.' }
        return [string]$response.access_token
    } finally { $form.Clear(); if ($rsa) { $rsa.Dispose() }; if ($cert) { $cert.Dispose() } }
}

function Get-TraceDiagnosticToken {
    param([Parameter(Mandatory)][hashtable]$Settings)
    $parameters = @{
        ApplicationId = [guid]$Settings.ClientId
        Resource = 'https://graph.microsoft.com'
        Secret = $Settings.Secret
        Thumbprint = $Settings.Thumbprint
        AuthorityTenantId = [guid]$Settings.TenantId
        HttpTimeoutSeconds = $Settings.RequestTimeoutSeconds
        MinimumLifetimeSeconds = 600
    }
    Get-AppToken @parameters
}
