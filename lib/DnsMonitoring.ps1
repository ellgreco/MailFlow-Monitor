# DNS publication checks are independent of mailbox and message delivery tests.
# Definitions only: validation does not compile a resolver or make network requests.
function ConvertTo-DnsMonitoringDomain {
    param([Parameter(Mandatory)][string]$Domain)
    $name=$Domain.Trim()
    if ($name.EndsWith('.')) { $name=$name.Substring(0,$name.Length-1) }
    if (-not $name -or $name -match '[\x00-\x20\x7f/:@\\*]') { throw [ArgumentException]::new('Invalid DNS monitoring domain.') }
    try {
        $idn=[Globalization.IdnMapping]::new(); $idn.UseStd3AsciiRules=$true
        $name=$idn.GetAscii($name).ToLowerInvariant()
    } catch { throw [ArgumentException]::new('Invalid DNS monitoring domain.') }
    $ip=$null
    if ($name.Length -gt 253 -or -not $name.Contains('.') -or [Net.IPAddress]::TryParse($name,[ref]$ip)) {
        throw [ArgumentException]::new('DNS monitoring requires a fully qualified domain name.')
    }
    foreach ($label in $name.Split('.')) {
        if ($label.Length -lt 1 -or $label.Length -gt 63 -or $label -notmatch '^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$') {
            throw [ArgumentException]::new('Invalid DNS monitoring domain label.')
        }
    }
    return $name
}

function Initialize-DnsMonitoringResolver {
    if (-not ('MailFlowMonitoring.DnsQueryClient' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'DnsResolver.cs') -ErrorAction Stop
    }
}

function New-DnsMonitoringCheck {
    param([string]$Status,[string]$Code,[double]$Seconds=0,[string]$Detail='')
    if (-not $Detail) {
        $Detail=switch ($Code) {
            MxValid { 'Published MX targets have address records.' }
            MxNull { 'A valid null MX explicitly declares that this domain accepts no mail.' }
            MxMissing { 'No explicit MX record was found. Implicit SMTP fallback is not tested.' }
            MxNullInvalid { 'A null MX has an invalid preference or is mixed with other MX records.' }
            MxTargetInvalid { 'An MX target is not a valid host name.' }
            MxTargetAlias { 'An MX target is an alias rather than a host with direct address records.' }
            MxTargetMissing { 'An MX target has no usable A or AAAA address record.' }
            SpfValid { 'One SPF record has valid term syntax. Message authorization and recursive lookup limits are not evaluated.' }
            SpfMissing { 'No SPF policy record was found.' }
            SpfMultiple { 'Multiple separate SPF policy records were found.' }
            SpfSyntax { 'The SPF record contains invalid term syntax.' }
            DmarcValid { 'An applicable DMARC policy was found at this domain.' }
            DmarcInherited { 'An applicable DMARC policy was discovered at an ancestor domain.' }
            DmarcMissing { 'No applicable DMARC policy was found after completed policy discovery.' }
            DmarcMultiple { 'Multiple separate DMARC policy records were found at this domain.' }
            DmarcSyntax { 'The DMARC policy record is malformed or has no usable policy.' }
            DnsTimeout { 'The DNS lookup timed out; record presence is unknown.' }
            DeadlineExceeded { 'The DNS worker deadline was reached; this result is incomplete.' }
            DnsWorkLimit { 'The DNS response or lookup chain exceeded a monitoring limit.' }
            DnsResponseInvalid { 'The DNS response could not be validated.' }
            default { 'DNS observations were unavailable.' }
        }
    }
    return [ordered]@{
        Status=$Status; Code=$Code; Detail=$Detail
        DurationSeconds=[math]::Round([math]::Max(0,$Seconds),3)
        CheckedUtc=[datetimeoffset]::UtcNow.ToString('o')
    }
}

function Get-DnsMonitoringFailure {
    param($Answer,[double]$Seconds=0)
    switch ([string]$Answer.Status) {
        Timeout { return (New-DnsMonitoringCheck Timeout $(if ($Answer.Reason -eq 'DeadlineExceeded') {'DeadlineExceeded'} else {'DnsTimeout'}) $Seconds) }
        Invalid { return (New-DnsMonitoringCheck Unknown DnsResponseInvalid $Seconds) }
        Limit { return (New-DnsMonitoringCheck Unknown DnsWorkLimit $Seconds) }
        NoError { return $null }
        NxDomain { return $null }
        default { return (New-DnsMonitoringCheck Unknown DnsUnavailable $Seconds) }
    }
}

function Get-DnsMonitoringAnswer {
    param([hashtable]$Context,[string]$Name,[ValidateSet('MX','TXT','A','AAAA')][string]$Type)
    $key=$Type+':'+$Name.ToLowerInvariant()
    if ($Context.Cache.ContainsKey($key)) { return $Context.Cache[$key] }
    if ([datetimeoffset]::UtcNow -ge $Context.DeadlineUtc) {
        return @{Name=$Name;QueryType=$Type;Status='Timeout';Reason='DeadlineExceeded';Records=@();DurationSeconds=0}
    }
    if (++$Context.QueryCount -gt 8192) { return @{Name=$Name;QueryType=$Type;Status='Limit';Records=@();DurationSeconds=0} }
    try {
        $answer=if ($Context.Query) { & $Context.Query $Name $Type } else { $Context.Client.Query($Name,$Type) }
        if (-not $answer -or $answer.Status -notin @('NoError','NxDomain','Timeout','Unavailable','Invalid','Limit')) {
            throw [IO.InvalidDataException]::new('Invalid resolver result.')
        }
    } catch {
        $answer=@{Name=$Name;QueryType=$Type;Status='Unavailable';Records=@();DurationSeconds=0}
    }
    $Context.Cache[$key]=$answer
    return $answer
}

function Initialize-DnsMonitoringQueries {
    param([hashtable]$Context,[object[]]$Questions)
    if ($Context.Query) {
        foreach ($question in $Questions) { $null=Get-DnsMonitoringAnswer $Context $question.Name $question.Type }
        return
    }
    $pending=@($Questions | Where-Object { -not $Context.Cache.ContainsKey($_.Type+':'+$_.Name.ToLowerInvariant()) })
    if (-not $pending.Count -or [datetimeoffset]::UtcNow -ge $Context.DeadlineUtc) { return }
    $batch=[MailFlowMonitoring.DnsQuestion[]]@($pending | ForEach-Object { [MailFlowMonitoring.DnsQuestion]::new($_.Name,$_.Type) })
    foreach ($answer in $Context.Client.QueryMany($batch)) {
        $Context.Cache[$answer.QueryType+':'+$answer.Name.ToLowerInvariant()]=$answer
    }
}

function Add-DnsMonitoringRecords {
    param([Collections.Generic.List[object]]$Records,[string]$Type,[string]$Name,[object[]]$Observed)
    foreach ($record in $Observed) {
        if ($Records.Count -ge 64 -or ([string]$record.Value).Length -gt 4096) { return $false }
        $Records.Add([ordered]@{Type=$Type;Name=$Name;Value=[string]$record.Value})
    }
    return $true
}

function Test-DnsMxPublication {
    param([hashtable]$Context,[string]$Domain,[Collections.Generic.List[object]]$Records)
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $answer=Get-DnsMonitoringAnswer $Context $Domain MX
    $elapsed=[double]$answer.DurationSeconds
    $failure=Get-DnsMonitoringFailure $answer $elapsed
    if ($failure) { return $failure }
    $mx=@($answer.Records | Where-Object Type -eq MX)
    if (-not (Add-DnsMonitoringRecords $Records MX $Domain $mx)) { return (New-DnsMonitoringCheck Unknown DnsWorkLimit $elapsed) }
    if (-not $mx.Count) { return (New-DnsMonitoringCheck Failed MxMissing $elapsed) }
    if ($mx.Count -gt 32) { return (New-DnsMonitoringCheck Unknown DnsWorkLimit $elapsed) }
    $nullMx=@($mx | Where-Object Target -eq '.')
    if ($nullMx.Count) {
        if ($mx.Count -eq 1 -and $mx[0].Preference -eq 0) { return (New-DnsMonitoringCheck Passed MxNull $elapsed) }
        return (New-DnsMonitoringCheck Failed MxNullInvalid $elapsed)
    }
    $targets=@($mx | ForEach-Object Target | Select-Object -Unique)
    $questions=[Collections.Generic.List[object]]::new()
    foreach ($target in $targets) {
        $ip=$null
        if (-not $target -or $target.Length -gt 253 -or [Net.IPAddress]::TryParse($target,[ref]$ip) -or
            @($target.Split('.') | Where-Object { $_.Length -gt 63 -or $_ -notmatch '^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$' }).Count) {
            return (New-DnsMonitoringCheck Failed MxTargetInvalid $elapsed)
        }
        $questions.Add(@{Name=$target;Type='A'}); $questions.Add(@{Name=$target;Type='AAAA'})
    }
    Initialize-DnsMonitoringQueries $Context $questions.ToArray()
    $unavailable=$null; $missing=$false
    foreach ($target in $targets) {
        $a=Get-DnsMonitoringAnswer $Context $target A
        $aaaa=Get-DnsMonitoringAnswer $Context $target AAAA
        if ($a.HasAlias -or $aaaa.HasAlias) { return (New-DnsMonitoringCheck Failed MxTargetAlias ($elapsed+$watch.Elapsed.TotalSeconds)) }
        if (@($a.Records | Where-Object Type -eq A).Count -or @($aaaa.Records | Where-Object Type -eq AAAA).Count) { continue }
        $errorA=Get-DnsMonitoringFailure $a
        $errorAAAA=Get-DnsMonitoringFailure $aaaa
        if ($errorA -or $errorAAAA) { $unavailable=if ($errorA) {$errorA} else {$errorAAAA} }
        else { $missing=$true }
    }
    if ($missing) { return (New-DnsMonitoringCheck Failed MxTargetMissing ($elapsed+$watch.Elapsed.TotalSeconds)) }
    if ($unavailable) { $unavailable.DurationSeconds=[math]::Round($elapsed+$watch.Elapsed.TotalSeconds,3); return $unavailable }
    return (New-DnsMonitoringCheck Passed MxValid ($elapsed+$watch.Elapsed.TotalSeconds))
}

function Test-SpfMacroString {
    param([string]$Value,[switch]$DomainSpec)
    if ($Value -match '[^\x21-\x7e]') { return $false }
    $remainder=[regex]::Replace($Value,'%[%_-]|%\{[slodipvhSLODIPVH][0-9]*[rR]?[.\-+,/_=]*\}','')
    if ($remainder.Contains('%')) { return $false }
    if (-not $DomainSpec) { return $true }
    if (-not $Value) { return $false }
    # RFC 7208 domain-end is either a dot plus a top label or a macro expansion.
    if ($Value -match '%(?:[%_-]|\{[slodipvhSLODIPVH][0-9]*[rR]?[.\-+,/_=]*\})$') { return $true }
    return $Value -match '\.(?=[A-Za-z0-9-]*[A-Za-z])[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.?$'
}

function Test-SpfRecordSyntax {
    param([string]$Record)
    if ($Record.Length -gt 4096 -or $Record -notmatch '^(?i:v=spf1)(?: |$)' -or $Record -match '[^\x20-\x7e]') { return $false }
    $terms=@($Record.TrimEnd(' ').Split(' ',[StringSplitOptions]::RemoveEmptyEntries))
    $modifiers=@{}
    foreach ($term in @($terms | Select-Object -Skip 1)) {
        if ($term -match '^(?<name>[A-Za-z][A-Za-z0-9_.-]*)=(?<value>.*)$') {
            $name=$Matches.name.ToLowerInvariant(); $value=$Matches.value
            if ($name -in @('redirect','exp')) {
                if ($modifiers.ContainsKey($name) -or -not (Test-SpfMacroString $value -DomainSpec)) { return $false }
                $modifiers[$name]=$true
            } elseif (-not (Test-SpfMacroString $value)) { return $false }
            continue
        }
        $mechanism=$term -replace '^[+~?\-]',''
        if ($mechanism -ieq 'all') { continue }
        if ($mechanism -match '^(?i:include|exists):(.+)$') {
            if (-not (Test-SpfMacroString $Matches[1] -DomainSpec)) { return $false }
            continue
        }
        if ($mechanism -match '^(?i:ptr)(?::(.+))?$') {
            if ($Matches.ContainsKey(1) -and -not (Test-SpfMacroString $Matches[1] -DomainSpec)) { return $false }
            continue
        }
        if ($mechanism -match '^(?i:ip(?<family>[46])):(?<network>[^/]+)(?:/(?<prefix>0|[1-9][0-9]{0,2}))?$') {
            $family=[int]$Matches.family; $network=$Matches.network; $prefix=$Matches.prefix; $address=$null
            if ($network.Contains('%') -or -not [Net.IPAddress]::TryParse($network,[ref]$address)) { return $false }
            if ($family -eq 4) {
                if ($address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
                    $network -notmatch '^(?:0|[1-9][0-9]{0,2})(?:\.(?:0|[1-9][0-9]{0,2})){3}$' -or ($prefix -and [int]$prefix -gt 32)) { return $false }
            } elseif ($address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetworkV6 -or ($prefix -and [int]$prefix -gt 128)) { return $false }
            continue
        }
        if ($mechanism -match '^(?i:a|mx)(?=[:/]|$)') {
            $rest=$mechanism.Substring($Matches[0].Length)
            $depth=0; $slash=-1
            for ($i=0;$i -lt $rest.Length;$i++) {
                if ($rest[$i] -eq '{') { $depth++ }
                elseif ($rest[$i] -eq '}') { $depth-- }
                elseif ($rest[$i] -eq '/' -and $depth -eq 0) { $slash=$i; break }
            }
            $domainPart=if ($slash -ge 0) {$rest.Substring(0,$slash)} else {$rest}
            $cidr=if ($slash -ge 0) {$rest.Substring($slash)} else {''}
            if ($domainPart -and (-not $domainPart.StartsWith(':') -or -not (Test-SpfMacroString $domainPart.Substring(1) -DomainSpec))) { return $false }
            if ($cidr) {
                if ($cidr -notmatch '^(?:/(?<v4>0|[1-9][0-9]?))?(?://(?<v6>0|[1-9][0-9]{0,2}))?$' -or
                    ($Matches.v4 -and [int]$Matches.v4 -gt 32) -or ($Matches.v6 -and [int]$Matches.v6 -gt 128)) { return $false }
            }
            continue
        }
        return $false
    }
    return $true
}

function Test-DnsSpfPublication {
    param([hashtable]$Context,[string]$Domain,[Collections.Generic.List[object]]$Records)
    $answer=Get-DnsMonitoringAnswer $Context $Domain TXT
    $seconds=[double]$answer.DurationSeconds
    $failure=Get-DnsMonitoringFailure $answer $seconds
    if ($failure) { return $failure }
    $spf=@($answer.Records | Where-Object { $_.Type -eq 'TXT' -and $_.Value -match '^(?i:v=spf1)(?:[ \t\r\n]|$)' })
    if (-not (Add-DnsMonitoringRecords $Records SPF $Domain $spf)) { return (New-DnsMonitoringCheck Unknown DnsWorkLimit $seconds) }
    if (-not $spf.Count) { return (New-DnsMonitoringCheck Failed SpfMissing $seconds) }
    if ($spf.Count -gt 1) { return (New-DnsMonitoringCheck Failed SpfMultiple $seconds) }
    if (-not (Test-SpfRecordSyntax $spf[0].Value)) { return (New-DnsMonitoringCheck Failed SpfSyntax $seconds) }
    return (New-DnsMonitoringCheck Passed SpfValid $seconds)
}

function ConvertFrom-DmarcPolicyRecord {
    param([string]$Record)
    if ($Record.Length -gt 4096 -or $Record -cnotmatch '^(?i:v)[ \t]*=[ \t]*DMARC1(?:[ \t]*;|[ \t]*$)' -or $Record -match '[^\x09\x20-\x7e]') { return $null }
    $tags=@{}; $parts=$Record.Split(';')
    for ($i=0;$i -lt $parts.Count;$i++) {
        $part=$parts[$i].Trim()
        if (-not $part -and $i -eq $parts.Count-1) { continue }
        if ($part -notmatch '^(?<tag>[A-Za-z]+)[ \t]*=[ \t]*(?<value>[^;]+)$') { return $null }
        $tag=$Matches.tag.ToLowerInvariant(); $value=$Matches.value.Trim()
        if ($tags.ContainsKey($tag) -or -not $value) { return $null }
        $tags[$tag]=$value
    }
    $validRua=$false
    if ($tags.rua) {
        foreach ($raw in $tags.rua.Split(',')) {
            $uri=$null; $uriText=$raw.Trim() -replace '!\d+[kmgtKMGT]?$',''
            if ($uriText -notmatch '[\s!]' -and [uri]::TryCreate($uriText,[UriKind]::Absolute,[ref]$uri)) { $validRua=$true }
        }
    }
    $badPolicy=-not $tags.p -or $tags.p -notin @('none','quarantine','reject') -or
        ($tags.ContainsKey('sp') -and $tags.sp -notin @('none','quarantine','reject')) -or
        ($tags.ContainsKey('np') -and $tags.np -notin @('none','quarantine','reject'))
    if ($badPolicy) {
        if (-not $validRua) { return $null }
        # RFC 9989 4.10.1 falls back to monitoring mode when a usable rua is present.
        $tags.p='none'; $tags.Remove('sp'); $tags.Remove('np')
    }
    $tags.p=([string]$tags.p).ToLowerInvariant()
    if ($tags.psd -notin @('y','n','u')) { $tags.psd='u' } else { $tags.psd=$tags.psd.ToLowerInvariant() }
    if ($tags.t -notin @('y','n')) { $tags.t='n' } else { $tags.t=$tags.t.ToLowerInvariant() }
    return $tags
}

function Get-DmarcPolicyObservation {
    param([hashtable]$Context,[string]$Domain,[Collections.Generic.List[object]]$Records)
    if ($Domain.Length -gt 246) { return @{Failure=(New-DnsMonitoringCheck Unknown DnsWorkLimit);Count=0} }
    $answer=Get-DnsMonitoringAnswer $Context ('_dmarc.'+$Domain) TXT
    $failure=Get-DnsMonitoringFailure $answer ([double]$answer.DurationSeconds)
    if ($failure) { return @{Failure=$failure;Count=0} }
    $policies=@($answer.Records | Where-Object { $_.Type -eq 'TXT' -and $_.Value -cmatch '^(?i:v)[ \t]*=[ \t]*DMARC1(?:[ \t]*;|[ \t]*$)' })
    if (-not (Add-DnsMonitoringRecords $Records DMARC ('_dmarc.'+$Domain) $policies)) { return @{Failure=(New-DnsMonitoringCheck Unknown DnsWorkLimit);Count=$policies.Count} }
    $policy=if ($policies.Count -eq 1) { ConvertFrom-DmarcPolicyRecord $policies[0].Value } else { $null }
    return @{Failure=$null;Count=$policies.Count;Policy=$policy;Domain=$Domain;DurationSeconds=[double]$answer.DurationSeconds}
}

function New-DmarcPublicationCheck {
    param($Observation,[bool]$Inherited,[bool]$Exists,[double]$Seconds)
    $policy=[string]$Observation.Policy.p
    if ($Inherited) {
        if (-not $Exists -and $Observation.Policy.np) { $policy=[string]$Observation.Policy.np }
        elseif ($Observation.Policy.sp) { $policy=[string]$Observation.Policy.sp }
    }
    $policy=$policy.ToLowerInvariant()
    if ($Observation.Policy.t -eq 'y') {
        if ($policy -eq 'reject') { $policy='quarantine' }
        elseif ($policy -eq 'quarantine') { $policy='none' }
    }
    $check=New-DnsMonitoringCheck Passed $(if ($Inherited) {'DmarcInherited'} else {'DmarcValid'}) $Seconds
    $check.PolicyDomain=[string]$Observation.Domain
    $check.Policy=$policy
    $check.TestMode=$Observation.Policy.t -eq 'y'
    return $check
}

function Test-DnsDmarcPublication {
    param([hashtable]$Context,[string]$Domain,[Collections.Generic.List[object]]$Records)
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $direct=Get-DmarcPolicyObservation $Context $Domain $Records
    if ($direct.Failure) { return $direct.Failure }
    $seconds=$direct.DurationSeconds
    if ($direct.Count -gt 1) { return (New-DnsMonitoringCheck Failed DmarcMultiple $seconds) }
    if ($direct.Count -eq 1 -and -not $direct.Policy) { return (New-DnsMonitoringCheck Failed DmarcSyntax $seconds) }
    if ($direct.Policy) { return (New-DmarcPublicationCheck $direct $false $true $seconds) }
    # RFC 9989 replaces PSL guesses with at most eight policy lookups, including the author domain.
    $labels=$Domain.Split('.')
    $next=if ($labels.Count -gt 8) {$labels.Count-7} else {1}
    $found=[Collections.Generic.List[object]]::new(); $selected=$null
    for ($index=$next;$index -lt $labels.Count;$index++) {
        $ancestor=$labels[$index..($labels.Count-1)] -join '.'
        $observation=Get-DmarcPolicyObservation $Context $ancestor $Records
        if ($observation.Failure) { $observation.Failure.DurationSeconds=[math]::Round($seconds+$watch.Elapsed.TotalSeconds,3); return $observation.Failure }
        if (-not $observation.Policy) { continue }
        $found.Add($observation)
        if ($observation.Policy.psd -eq 'n') { $selected=$observation; break }
        if ($observation.Policy.psd -eq 'y') {
            $organizational=$labels[($index-1)..($labels.Count-1)] -join '.'
            $selected=@($found | Where-Object Domain -eq $organizational | Select-Object -First 1)
            if (-not $selected.Count) { $selected=$observation } else { $selected=$selected[0] }
            break
        }
        $selected=$observation
    }
    if (-not $selected) { return (New-DnsMonitoringCheck Failed DmarcMissing ($seconds+$watch.Elapsed.TotalSeconds)) }
    # An inherited np policy needs an existence result; a timeout must not become NXDOMAIN.
    $mx=Get-DnsMonitoringAnswer $Context $Domain MX
    $txt=Get-DnsMonitoringAnswer $Context $Domain TXT
    if ($selected.Policy.np -and $mx.Status -ne 'NoError' -and $txt.Status -ne 'NoError' -and
        -not ($mx.Status -eq 'NxDomain' -and $txt.Status -eq 'NxDomain')) {
        $failure=Get-DnsMonitoringFailure $mx
        if (-not $failure) { $failure=Get-DnsMonitoringFailure $txt }
        if ($failure) { $failure.DurationSeconds=[math]::Round($seconds+$watch.Elapsed.TotalSeconds,3); return $failure }
    }
    $exists=$mx.Status -eq 'NoError' -or $txt.Status -eq 'NoError'
    return (New-DmarcPublicationCheck $selected $true $exists ($seconds+$watch.Elapsed.TotalSeconds))
}

function Get-DnsMonitoringHealth {
    param([string[]]$Statuses)
    if (@($Statuses | Where-Object { $_ -in @('Failed','Degraded') }).Count) { return 'Degraded' }
    if (-not $Statuses.Count -or @($Statuses | Where-Object { $_ -notin @('Passed','Operational') }).Count) { return 'Unknown' }
    return 'Operational'
}

function Invoke-DnsMonitoring {
    param(
        [Parameter(Mandatory)][hashtable]$Settings,
        [Parameter(Mandatory)][datetimeoffset]$DeadlineUtc,
        [scriptblock]$Query
    )
    $started=[datetimeoffset]::UtcNow.ToString('o')
    $snapshot=[ordered]@{Enabled=[bool]$Settings.Enabled;Status='Disabled';CheckedUtc=$started;FinishedUtc=$started;Domains=@()}
    if (-not $Settings.Enabled) { return $snapshot }
    $domains=@($Settings.Domains | ForEach-Object { ConvertTo-DnsMonitoringDomain $_ } | Select-Object -Unique)
    if (-not $domains.Count -or $domains.Count -gt 250) { throw [ArgumentException]::new('DNS monitoring requires between one and 250 unique domains.') }
    $timeout=if ($Settings.ContainsKey('TimeoutSeconds')) {[int]$Settings.TimeoutSeconds} else {5}
    $concurrency=if ($Settings.ContainsKey('MaxConcurrency')) {[int]$Settings.MaxConcurrency} else {4}
    if ($timeout -lt 1 -or $timeout -gt 30 -or $concurrency -lt 1 -or $concurrency -gt 16) { throw [ArgumentException]::new('Invalid DNS monitoring limits.') }
    $context=@{DeadlineUtc=$DeadlineUtc;Cache=@{};Client=$null;Query=$Query;QueryCount=0}
    $results=[Collections.Generic.List[object]]::new()
    try {
        if (-not $Query) {
            Initialize-DnsMonitoringResolver
            $context.Client=[MailFlowMonitoring.DnsQueryClient]::new($null,1000*$timeout,$concurrency,$DeadlineUtc,8192)
        }
        $questions=[Collections.Generic.List[object]]::new()
        foreach ($domain in $domains) {
            $questions.Add(@{Name=$domain;Type='MX'}); $questions.Add(@{Name=$domain;Type='TXT'})
            if ($domain.Length -le 246) { $questions.Add(@{Name='_dmarc.'+$domain;Type='TXT'}) }
        }
        Initialize-DnsMonitoringQueries $context $questions.ToArray()
        foreach ($domain in $domains) {
            $records=[Collections.Generic.List[object]]::new()
            $checks=[ordered]@{
                MX=(Test-DnsMxPublication $context $domain $records)
                SPF=(Test-DnsSpfPublication $context $domain $records)
                DMARC=(Test-DnsDmarcPublication $context $domain $records)
            }
            $results.Add([ordered]@{
                Domain=$domain;Status=(Get-DnsMonitoringHealth @($checks.Values | ForEach-Object Status))
                CheckedUtc=[datetimeoffset]::UtcNow.ToString('o');Checks=$checks;Records=$records.ToArray()
            })
        }
    } finally { if ($context.Client) { $context.Client.Dispose() } }
    $snapshot.Domains=$results.ToArray()
    $snapshot.Status=Get-DnsMonitoringHealth @($results | ForEach-Object Status)
    $snapshot.FinishedUtc=[datetimeoffset]::UtcNow.ToString('o')
    return $snapshot
}
