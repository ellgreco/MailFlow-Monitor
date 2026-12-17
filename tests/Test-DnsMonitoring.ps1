#Requires -Version 7.2
# Offline protocol, publication and transport-boundary regressions. No public DNS queries.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../lib/DnsMonitoring.ps1')
function Assert($Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action,[string]$Message) {
    $threw=$false; try { $null=& $Action } catch { $threw=$true }; Assert $threw $Message
}
function New-Record([string]$Type,[string]$Value,[string]$Target='',[int]$Preference=0) {
    @{Type=$Type;Value=$Value;Target=$Target;Preference=$Preference}
}
function New-Answer([string]$Status='NoError',[object[]]$Records=@(),[bool]$Alias=$false) {
    @{Status=$Status;Records=$Records;HasAlias=$Alias;DurationSeconds=0.01}
}
$script:fixture=@{}; $script:queries=[Collections.Generic.List[string]]::new()
$query={param($Name,$Type)
    $key=$Type+':'+$Name; $script:queries.Add($key)
    if ($script:fixture.ContainsKey($key)) { return $script:fixture[$key] }
    return (New-Answer NxDomain)
}
function Reset-Fixture([string[]]$Domains=@('example.com')) {
    $script:fixture=@{}; $script:queries.Clear()
    foreach ($domain in $Domains) {
        $script:fixture['MX:'+$domain]=New-Answer NoError @((New-Record MX ('10 mx.'+$domain+'.') ('mx.'+$domain) 10))
        $script:fixture['A:mx.'+$domain]=New-Answer NoError @((New-Record A '192.0.2.10'))
        $script:fixture['AAAA:mx.'+$domain]=New-Answer NoError
        $script:fixture['TXT:'+$domain]=New-Answer NoError @((New-Record TXT 'v=spf1 ip4:192.0.2.0/24 -all'),(New-Record TXT 'PRIVATE_UNRELATED_TXT'))
        $script:fixture['TXT:_dmarc.'+$domain]=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=none'))
    }
}
function Invoke-Fixture([string[]]$Domains=@('example.com'),[datetimeoffset]$Deadline=([datetimeoffset]::UtcNow.AddMinutes(1))) {
    Invoke-DnsMonitoring -Settings @{Enabled=$true;Domains=$Domains;TimeoutSeconds=1;MaxConcurrency=2} -DeadlineUtc $Deadline -Query $query
}

# Dot-sourcing and disabled monitoring must not compile code or contact a resolver.
Assert (-not ('MailFlowMonitoring.DnsQueryClient' -as [type])) 'DNS resolver compiled during configuration import.'
$disabled=Invoke-DnsMonitoring -Settings @{Enabled=$false} -DeadlineUtc ([datetimeoffset]::UtcNow) -Query { throw 'Disabled DNS queried the network.' }
Assert ($disabled.Status -eq 'Disabled' -and -not $disabled.Domains.Count) 'Disabled DNS produced monitoring results.'
Assert (-not ('MailFlowMonitoring.DnsQueryClient' -as [type])) 'Disabled DNS compiled the resolver.'
Assert ((ConvertTo-DnsMonitoringDomain ' EXAMPLE.COM. ') -ceq 'example.com') 'DNS domain normalization failed.'
Assert ((ConvertTo-DnsMonitoringDomain 'bücher.example') -ceq 'xn--bcher-kva.example') 'IDNA conversion failed.'
foreach ($invalid in @('example.com..','https://example.com','user@example.com','192.0.2.1','*.example.com','example..com','-bad.example','bad-.example','_spf.example','localhost',('a'*64+'.example'),"bad`n.example")) {
    Assert-Throws {ConvertTo-DnsMonitoringDomain $invalid} 'A malformed domain was accepted.'
}

Reset-Fixture
$result=Invoke-Fixture @('example.com','EXAMPLE.COM.')
Assert ($result.Status -eq 'Operational' -and $result.Domains.Count -eq 1) 'Duplicate normalized domains were queried separately.'
Assert ($result.Domains[0].Checks.MX.Code -eq 'MxValid' -and $result.Domains[0].Checks.SPF.Code -eq 'SpfValid') 'Healthy MX/SPF publication failed.'
Assert ($result.Domains[0].Checks.DMARC.Policy -eq 'none' -and $result.Domains[0].Checks.DMARC.PolicyDomain -eq 'example.com') 'A valid monitoring-only DMARC policy failed.'
Assert (($result|ConvertTo-Json -Depth 10) -notmatch 'PRIVATE_UNRELATED_TXT|TimeoutSeconds|MaxConcurrency|ClientSecret') 'Non-policy TXT data or application configuration escaped the snapshot.'
Assert (@($script:queries|Select-Object -Unique).Count -eq $script:queries.Count) 'Shared DNS results were not cached within a run.'

$script:fixture['MX:example.com']=New-Answer NoError @((New-Record MX '0 .' '.' 0))
$result=Invoke-Fixture
Assert ($result.Domains[0].Checks.MX.Code -eq 'MxNull' -and $result.Domains[0].Checks.MX.Status -eq 'Passed') 'Valid null MX was treated as a delivery failure.'
$script:fixture['MX:example.com']=New-Answer NoError @((New-Record MX '0 .' '.' 0),(New-Record MX '10 mx.example.com.' 'mx.example.com' 10))
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Code -eq 'MxNullInvalid') 'Mixed null MX and ordinary MX was accepted.'
$script:fixture['MX:example.com']=New-Answer NoError
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Code -eq 'MxMissing') 'Missing explicit MX did not report its own result.'
Reset-Fixture
$script:fixture['A:mx.example.com']=New-Answer NoError @((New-Record A '192.0.2.10')) $true
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Code -eq 'MxTargetAlias') 'MX host alias was accepted.'
$script:fixture['A:mx.example.com']=New-Answer NxDomain
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Code -eq 'MxTargetMissing') 'MX without any address record was accepted.'
$script:fixture['A:mx.example.com']=New-Answer Timeout
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Status -eq 'Timeout') 'An MX address timeout became a missing-record conclusion.'
$script:fixture['A:mx.example.com']=New-Answer NoError @((New-Record A '192.0.2.10'))
$script:fixture['AAAA:mx.example.com']=New-Answer Timeout
Assert ((Invoke-Fixture).Domains[0].Checks.MX.Status -eq 'Passed') 'A usable IPv4 MX failed solely because IPv6 lookup was unavailable.'

foreach ($valid in @(
    'v=spf1 -all','V=SPF1 ip4:192.0.2.0/24 ip6:2001:db8::/32 ~all',
    'v=spf1 include:_spf.example.com a mx ptr:example.com exists:%{ir}.%{l1r+-}._spf.%{d} -all',
    'v=spf1 a/24//64 mx//128 redirect=example.org',
    'v=spf1 exp=%{d} -all future=value future=another',
    ('v=spf1 '+(('a '*11).Trim())+' -all')
)) { Assert (Test-SpfRecordSyntax $valid) 'A valid SPF term grammar or ignored modifier was rejected.' }
foreach ($invalid in @(
    'v=spf1 unknown:example.com -all','v=spf1 ip4:999.2.3.4 -all','v=spf1 ip4:192.0.2.1/33 -all',
    'v=spf1 ip4:192.0.2 -all','v=spf1 ip6:192.0.2.1 -all','v=spf1 ip6:2001:db8::/129 -all',
    'v=spf1 include: -all','v=spf1 redirect=example.org redirect=example.net','v=spf1 exp=example.org exp=example.net',
    'v=spf1 exists:%{z}.example.com -all','v=spf1 a/24/64 -all','v=spf1 a//129 -all',
    "v=spf1`t-all",'v=spf1 -all:example.com'
)) { Assert (-not (Test-SpfRecordSyntax $invalid)) 'Malformed SPF term grammar was accepted.' }
Reset-Fixture
$script:fixture['TXT:example.com']=New-Answer NoError @((New-Record TXT 'v=spf1 -all'),(New-Record TXT 'v=spf1 ~all'))
Assert ((Invoke-Fixture).Domains[0].Checks.SPF.Code -eq 'SpfMultiple') 'Multiple separate SPF records were merged.'
$script:fixture['TXT:example.com']=New-Answer Timeout
$spfTimeout=(Invoke-Fixture).Domains[0].Checks.SPF
Assert ($spfTimeout.Status -eq 'Timeout' -and $spfTimeout.Code -eq 'DnsTimeout') 'SPF timeout became missing SPF.'

Reset-Fixture @('alerts.example.com')
$script:fixture['TXT:_dmarc.alerts.example.com']=New-Answer NxDomain
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=none; sp=reject'))
$dmarc=(Invoke-Fixture @('alerts.example.com')).Domains[0].Checks.DMARC
Assert ($dmarc.Code -eq 'DmarcInherited' -and $dmarc.PolicyDomain -eq 'example.com' -and $dmarc.Policy -eq 'reject') 'Inherited subdomain policy was not discovered.'
Assert ($script:queries.Contains('TXT:_dmarc.com')) 'Tree walk did not evaluate its required ancestor boundary.'
$script:fixture['TXT:_dmarc.com']=New-Answer Timeout
Assert ((Invoke-Fixture @('alerts.example.com')).Domains[0].Checks.DMARC.Status -eq 'Timeout') 'Incomplete DMARC discovery was reported as valid.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=reject; psd=n'))
$script:queries.Clear()
$dmarc=(Invoke-Fixture @('alerts.example.com')).Domains[0].Checks.DMARC
Assert ($dmarc.Status -eq 'Passed' -and -not $script:queries.Contains('TXT:_dmarc.com')) 'psd=n did not stop the tree walk.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=reject; sp=quarantine'))
$script:fixture['TXT:_dmarc.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=none; psd=y'))
$dmarc=(Invoke-Fixture @('alerts.example.com')).Domains[0].Checks.DMARC
Assert ($dmarc.PolicyDomain -eq 'example.com' -and $dmarc.Policy -eq 'quarantine') 'PSD policy incorrectly replaced the organizational policy.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NxDomain
$dmarc=(Invoke-Fixture @('alerts.example.com')).Domains[0].Checks.DMARC
Assert ($dmarc.PolicyDomain -eq 'com' -and $dmarc.Policy -eq 'none') 'Applicable PSD policy was lost.'
Reset-Fixture @('absent.example.com')
$script:fixture['MX:absent.example.com']=New-Answer NxDomain
$script:fixture['TXT:absent.example.com']=New-Answer NxDomain
$script:fixture['TXT:_dmarc.absent.example.com']=New-Answer NxDomain
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=none; sp=quarantine; np=reject; psd=n'))
Assert ((Invoke-Fixture @('absent.example.com')).Domains[0].Checks.DMARC.Policy -eq 'reject') 'Non-existent subdomain policy was not applied.'
$script:fixture['MX:absent.example.com']=New-Answer Timeout
Assert ((Invoke-Fixture @('absent.example.com')).Domains[0].Checks.DMARC.Status -eq 'Timeout') 'Unknown domain existence was treated as non-existence.'
Reset-Fixture
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=reject; t=y'))
Assert ((Invoke-Fixture).Domains[0].Checks.DMARC.Policy -eq 'quarantine') 'DMARC test mode was represented as full rejection.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=broken; rua=mailto:reports@example.com'))
Assert ((Invoke-Fixture).Domains[0].Checks.DMARC.Policy -eq 'none') 'DMARC reporting fallback was ignored.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=reject; p=none'))
Assert ((Invoke-Fixture).Domains[0].Checks.DMARC.Code -eq 'DmarcSyntax') 'Duplicate DMARC tags were accepted.'
$script:fixture['TXT:_dmarc.example.com']=New-Answer NoError @((New-Record TXT 'v=DMARC1; p=reject'),(New-Record TXT 'v=DMARC1; p=none'))
Assert ((Invoke-Fixture).Domains[0].Checks.DMARC.Code -eq 'DmarcMultiple') 'Multiple direct DMARC policies were accepted.'
$deep='a.b.c.d.e.f.g.h.i.j.mail.example.com'
Reset-Fixture @($deep); $script:fixture['TXT:_dmarc.'+$deep]=New-Answer NxDomain
$null=Invoke-Fixture @($deep)
$walk=@($script:queries | Where-Object { $_ -like 'TXT:_dmarc.*' })
Assert ($walk.Count -eq 8 -and $walk[1] -eq 'TXT:_dmarc.g.h.i.j.mail.example.com') 'Deep DMARC discovery exceeded or shortened the eight-query algorithm incorrectly.'
Reset-Fixture
$deadlineResult=Invoke-Fixture @('example.com') ([datetimeoffset]::UtcNow.AddSeconds(-1))
Assert ($deadlineResult.Status -eq 'Unknown' -and $script:queries.Count -eq 0 -and $deadlineResult.Domains[0].Checks.MX.Code -eq 'DeadlineExceeded') 'Expired worker budget queried DNS or fabricated failure.'

# Native wire parser and local UDP/TCP transport tests exercise real packet boundaries.
Initialize-DnsMonitoringResolver
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
public sealed class MonitorDnsFixture : IDisposable {
    readonly UdpClient udp; readonly TcpListener tcp; readonly CancellationTokenSource stop = new CancellationTokenSource();
    readonly string mode; readonly int delay; readonly Task udpLoop; readonly Task tcpLoop;
    public int Port {get;} public int Requests; public int TcpRequests; public int Active; public int MaxActive;
    public MonitorDnsFixture(string mode, int delay=0) {
        this.mode=mode; this.delay=delay; udp=new UdpClient(new IPEndPoint(IPAddress.Loopback,0));
        Port=((IPEndPoint)udp.Client.LocalEndPoint).Port; tcp=new TcpListener(IPAddress.Loopback,Port); tcp.Start();
        udpLoop=UdpLoop(); tcpLoop=TcpLoop();
    }
    public static byte[] Packet(byte[] question, byte[] data, ushort type=1, int flags=0x8180) {
        var result=new List<byte>(question); result[2]=(byte)(flags>>8); result[3]=(byte)flags;
        result[6]=0; result[7]=(byte)(data==null?0:1);
        if(data!=null) { result.AddRange(new byte[]{192,12,(byte)(type>>8),(byte)type,0,1,0,0,0,60,(byte)(data.Length>>8),(byte)data.Length}); result.AddRange(data); }
        return result.ToArray();
    }
    async Task UdpLoop() {
        try { while(!stop.IsCancellationRequested) {
            var request=await udp.ReceiveAsync(stop.Token); Interlocked.Increment(ref Requests);
            if(mode=="silent") continue;
            int now=Interlocked.Increment(ref Active), current;
            do { current=MaxActive; if(current>=now) break; } while(Interlocked.CompareExchange(ref MaxActive,now,current)!=current);
            _=Respond(request);
        }} catch(OperationCanceledException){} catch(SocketException){} catch(ObjectDisposedException){}
    }
    async Task Respond(UdpReceiveResult request) {
        try {
            if(delay>0) await Task.Delay(delay,stop.Token);
            byte[] response=mode=="tcp"?Packet(request.Buffer,null,1,0x8380):Packet(request.Buffer,new byte[]{192,0,2,10});
            await udp.SendAsync(response,request.RemoteEndPoint,stop.Token);
        } catch(OperationCanceledException){} catch(SocketException){} catch(ObjectDisposedException){}
        finally {Interlocked.Decrement(ref Active);}
    }
    async Task<byte[]> Read(Stream stream,int length) {
        byte[] data=new byte[length];int offset=0;
        while(offset<length) {int count=await stream.ReadAsync(data.AsMemory(offset),stop.Token);if(count==0)throw new IOException();offset+=count;}return data;
    }
    async Task TcpLoop() {
        try { while(!stop.IsCancellationRequested) {
            using(var client=await tcp.AcceptTcpClientAsync(stop.Token)) using(var stream=client.GetStream()) {
                Interlocked.Increment(ref TcpRequests); byte[] length=await Read(stream,2);
                byte[] query=await Read(stream,(length[0]<<8)|length[1]); byte[] response=Packet(query,new byte[]{192,0,2,10});
                await stream.WriteAsync(new byte[]{(byte)(response.Length>>8),(byte)response.Length},stop.Token);
                await stream.WriteAsync(response,stop.Token);
            }
        }}catch(OperationCanceledException){}catch(SocketException){}catch(ObjectDisposedException){}catch(IOException){}
    }
    public void Dispose() {stop.Cancel();udp.Dispose();tcp.Stop();Task.WhenAll(udpLoop,tcpLoop).GetAwaiter().GetResult();stop.Dispose();}
}
'@
$wireQuery=[MailFlowMonitoring.DnsQueryClient]::BuildQuery('example.com','TXT',123)
$one=[Text.Encoding]::ASCII.GetBytes('v=spf1 ');$two=[Text.Encoding]::ASCII.GetBytes('-all')
$txtData=[byte[]](@($one.Length)+$one+@($two.Length)+$two)
$packet=[MonitorDnsFixture]::Packet($wireQuery,$txtData,16)
$parsed=[MailFlowMonitoring.DnsQueryClient]::ParseResponse($packet,'example.com','TXT',123)
Assert ($parsed.Records.Count -eq 1 -and $parsed.Records[0].Value -ceq 'v=spf1 -all') 'TXT character strings were split into separate policies or joined with added spaces.'
$negative=[MonitorDnsFixture]::Packet($wireQuery,$null,16,0x8183)
Assert ([MailFlowMonitoring.DnsQueryClient]::ParseResponse($negative,'example.com','TXT',123).Status -eq 'NxDomain') 'DNS name error was not retained as authoritative absence.'
$unavailable=[MonitorDnsFixture]::Packet($wireQuery,$null,16,0x8182)
Assert ([MailFlowMonitoring.DnsQueryClient]::ParseResponse($unavailable,'example.com','TXT',123).Status -eq 'Unavailable') 'SERVFAIL was treated as absent records.'
$referral=[MonitorDnsFixture]::Packet($wireQuery,$null,16,0x8180)
$referral[9]=1
$referral=[byte[]]($referral+@(192,12,0,2,0,1,0,0,0,60,0,2,192,12))
Assert ([MailFlowMonitoring.DnsQueryClient]::ParseResponse($referral,'example.com','TXT',123).IsReferral) 'A DNS referral was treated as a completed negative answer.'
Assert-Throws {[MailFlowMonitoring.DnsQueryClient]::ParseResponse($packet,'example.com','TXT',124)} 'A mismatched DNS transaction was accepted.'
Assert-Throws {[MailFlowMonitoring.DnsQueryClient]::ParseResponse($packet,'other.example','TXT',123)} 'A mismatched DNS question was accepted.'
$truncated=$packet[0..($packet.Length-2)]
Assert-Throws {[MailFlowMonitoring.DnsQueryClient]::ParseResponse($truncated,'example.com','TXT',123)} 'Truncated TXT data was accepted.'
$loop=[byte[]]$packet.Clone();$loop[12]=192;$loop[13]=12
Assert-Throws {[MailFlowMonitoring.DnsQueryClient]::ParseResponse($loop,'example.com','TXT',123)} 'Cyclic DNS compression was accepted.'
foreach ($case in @(@{Mode='tcp';Delay=0},@{Mode='udp';Delay=40},@{Mode='silent';Delay=0})) {
    $server=[MonitorDnsFixture]::new($case.Mode,$case.Delay)
    $client=[MailFlowMonitoring.DnsQueryClient]::new(@('127.0.0.1'),300,2,[datetimeoffset]::UtcNow.AddSeconds(5),100,$server.Port)
    try {
        if ($case.Mode -eq 'silent') {
            $clock=[Diagnostics.Stopwatch]::StartNew();$answer=$client.Query('example.com','A')
            Assert ($answer.Status -eq 'Timeout' -and $clock.Elapsed.TotalSeconds -lt 2) 'DNS query timeout was not bounded.'
        } else {
            $questions=[MailFlowMonitoring.DnsQuestion[]]@(1..6 | ForEach-Object {[MailFlowMonitoring.DnsQuestion]::new(('host'+$_+'.example'),'A')})
            $answers=$client.QueryMany($questions)
            Assert ($answers.Count -eq $questions.Count) 'DNS batch returned an incomplete result.'
            foreach ($question in $questions) {
                $matching=@($answers | Where-Object { $_.Name -eq $question.Name -and $_.QueryType -eq $question.Type })
                Assert ($matching.Count -eq 1 -and $matching[0].Status -eq 'NoError' -and
                    $matching[0].Records.Count -eq 1 -and $matching[0].Records[0].Value -eq '192.0.2.10') 'Missing, duplicate or incorrect DNS answer.'
            }
            Assert ($server.MaxActive -le 2) 'DNS transport exceeded MaxConcurrency.'
            $count=$server.Requests;$null=$client.Query('host1.example','A')
            Assert ($server.Requests -eq $count) 'Cached DNS answer caused another network request.'
            if ($case.Mode -eq 'tcp') { Assert ($server.TcpRequests -eq 6) 'Truncated UDP responses did not use TCP fallback.' }
        }
    } finally { $client.Dispose();$server.Dispose() }
}
Write-Host 'DNS normalization, policy discovery, SPF syntax, result separation, wire parsing, TCP fallback, concurrency, cache and deadline checks passed.'
