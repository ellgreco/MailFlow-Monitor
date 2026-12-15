// Bounded DNS transport for the monitor. Uses the host's DNS servers, never a public fallback.
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace MailFlowMonitoring
{
    public sealed class DnsRecord
    {
        public string Name { get; set; } = "";
        public string Type { get; set; } = "";
        public string Value { get; set; } = "";
        public string Target { get; set; } = "";
        public int Preference { get; set; }
    }

    public sealed class DnsAnswer
    {
        public string Name { get; set; } = "";
        public string QueryType { get; set; } = "";
        public string Status { get; set; } = "Unavailable";
        public DnsRecord[] Records { get; set; } = Array.Empty<DnsRecord>();
        public bool HasAlias { get; set; }
        public bool IsReferral { get; set; }
        public double DurationSeconds { get; set; }
    }

    public sealed class DnsQuestion
    {
        public string Name { get; set; } = "";
        public string Type { get; set; } = "";
        public DnsQuestion() { }
        public DnsQuestion(string name, string type) { Name = name; Type = type; }
    }

    public sealed class DnsQueryClient : IDisposable
    {
        private readonly IPAddress[] servers;
        private readonly int timeoutMilliseconds;
        private readonly int port;
        private readonly int maxQueries;
        private readonly DateTimeOffset deadlineUtc;
        private readonly SemaphoreSlim slots;
        private readonly ConcurrentDictionary<string, Lazy<Task<DnsAnswer>>> cache =
            new ConcurrentDictionary<string, Lazy<Task<DnsAnswer>>>(StringComparer.OrdinalIgnoreCase);
        private int queryCount;
        private bool disposed;

        public DnsQueryClient(string[] addresses, int timeoutMilliseconds, int maxConcurrency,
            DateTimeOffset deadlineUtc, int maxQueries = 8192, int port = 53)
        {
            if (timeoutMilliseconds < 1 || timeoutMilliseconds > 30000 || maxConcurrency < 1 ||
                maxConcurrency > 16 || maxQueries < 1 || maxQueries > 32768 || port < 1 || port > 65535)
                throw new ArgumentOutOfRangeException("DNS transport limits");
            this.servers = (addresses ?? GetSystemServers()).Select(IPAddress.Parse).Distinct().Take(4).ToArray();
            this.timeoutMilliseconds = timeoutMilliseconds;
            this.deadlineUtc = deadlineUtc;
            this.maxQueries = maxQueries;
            this.port = port;
            this.slots = new SemaphoreSlim(maxConcurrency, maxConcurrency);
        }

        public static string[] GetSystemServers()
        {
            var addresses = new List<string>();
            // On Unix this includes the local stub resolver and honors the configured server order.
            if (!OperatingSystem.IsWindows() && File.Exists("/etc/resolv.conf"))
            {
                foreach (string line in File.ReadLines("/etc/resolv.conf").Take(512))
                {
                    string[] parts = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                    IPAddress address;
                    if (parts.Length >= 2 && parts[0] == "nameserver" && IPAddress.TryParse(parts[1], out address))
                        addresses.Add(address.ToString());
                }
            }
            if (addresses.Count == 0)
            {
                foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (adapter.OperationalStatus != OperationalStatus.Up) continue;
                    foreach (var address in adapter.GetIPProperties().DnsAddresses) addresses.Add(address.ToString());
                }
            }
            return addresses.Distinct(StringComparer.OrdinalIgnoreCase).Take(4).ToArray();
        }

        public DnsAnswer Query(string name, string type)
        {
            return CachedQuery(name, type).GetAwaiter().GetResult();
        }

        public DnsAnswer[] QueryMany(DnsQuestion[] questions)
        {
            if (questions == null || questions.Length > 8192) throw new ArgumentException("DNS batch limit");
            return Task.WhenAll(questions.Select(q => CachedQuery(q.Name, q.Type))).GetAwaiter().GetResult();
        }

        private Task<DnsAnswer> CachedQuery(string name, string type)
        {
            if (disposed) throw new ObjectDisposedException(nameof(DnsQueryClient));
            name = NormalizeWireName(name);
            type = type.ToUpperInvariant();
            QueryType(type);
            string key = type + ":" + name;
            return cache.GetOrAdd(key, _ => new Lazy<Task<DnsAnswer>>(
                () => Resolve(name, type), LazyThreadSafetyMode.ExecutionAndPublication)).Value;
        }

        private async Task<DnsAnswer> Resolve(string name, string type)
        {
            var watch = System.Diagnostics.Stopwatch.StartNew();
            var answer = new DnsAnswer { Name = name, QueryType = type };
            double remaining = (deadlineUtc - DateTimeOffset.UtcNow).TotalMilliseconds;
            if (remaining <= 0) { answer.Status = "Timeout"; return answer; }
            if (servers.Length == 0) return answer;
            using (var budget = new CancellationTokenSource((int)Math.Max(1, Math.Min(int.MaxValue, remaining))))
            {
                bool entered = false;
                try
                {
                    await slots.WaitAsync(budget.Token).ConfigureAwait(false);
                    entered = true;
                    // Queueing consumes the worker budget; each active question also has its own deadline.
                    budget.CancelAfter((int)Math.Max(1, Math.Min(timeoutMilliseconds,
                        (deadlineUtc - DateTimeOffset.UtcNow).TotalMilliseconds)));
                    string current = name;
                    var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { current };
                    for (int hop = 0; hop <= 8; hop++)
                    {
                        budget.Token.ThrowIfCancellationRequested();
                        var response = await AskServers(current, type, budget.Token).ConfigureAwait(false);
                        if (response.Status != "NoError")
                        {
                            answer.Status = response.Status;
                            return answer;
                        }
                        bool followed = false;
                        for (int inPacket = 0; inPacket <= 8; inPacket++)
                        {
                            var records = response.Records.Where(r => r.Name.Equals(current, StringComparison.OrdinalIgnoreCase)).ToArray();
                            var aliases = records.Where(r => r.Type == "CNAME").ToArray();
                            var requested = records.Where(r => r.Type == type).ToArray();
                            if (aliases.Length > 1 || (aliases.Length > 0 && requested.Length > 0))
                            { answer.Status = "Invalid"; return answer; }
                            if (requested.Length > 0)
                            { answer.Status = "NoError"; answer.Records = requested; return answer; }
                            if (aliases.Length == 0)
                            {
                                if (!followed) { answer.Status = response.IsReferral ? "Unavailable" : "NoError"; return answer; }
                                break;
                            }
                            if (seen.Count > 8 || !seen.Add(aliases[0].Target))
                            { answer.Status = "Limit"; return answer; }
                            current = NormalizeWireName(aliases[0].Target);
                            answer.HasAlias = true;
                            followed = true;
                        }
                        if (!followed) { answer.Status = "NoError"; return answer; }
                    }
                    answer.Status = "Limit";
                }
                catch (OperationCanceledException) { answer.Status = "Timeout"; }
                catch (TimeoutException) { answer.Status = "Timeout"; }
                catch (InvalidDataException) { answer.Status = "Invalid"; }
                catch (ArgumentException) { answer.Status = "Invalid"; }
                catch (SocketException) { answer.Status = "Unavailable"; }
                catch (IOException) { answer.Status = "Unavailable"; }
                finally
                {
                    if (entered) slots.Release();
                    answer.DurationSeconds = Math.Round(watch.Elapsed.TotalSeconds, 3);
                }
            }
            return answer;
        }

        private async Task<DnsAnswer> AskServers(string name, string type, CancellationToken token)
        {
            var last = new DnsAnswer { Name = name, QueryType = type, Status = "Unavailable" };
            foreach (var server in servers)
            {
                token.ThrowIfCancellationRequested();
                if (Interlocked.Increment(ref queryCount) > maxQueries)
                { last.Status = "Limit"; return last; }
                using (var attempt = CancellationTokenSource.CreateLinkedTokenSource(token))
                {
                    attempt.CancelAfter(Math.Max(100, timeoutMilliseconds / servers.Length));
                    try
                    {
                        ushort id = (ushort)RandomNumberGenerator.GetInt32(65536);
                        byte[] query = BuildQuery(name, type, id);
                        byte[] packet;
                        using (var udp = new UdpClient(server.AddressFamily))
                        {
                            udp.Connect(server, port);
                            await udp.SendAsync(query.AsMemory(), attempt.Token).ConfigureAwait(false);
                            packet = (await udp.ReceiveAsync(attempt.Token).ConfigureAwait(false)).Buffer;
                        }
                        last = ParseResponse(packet, name, type, id);
                        if (last.Status == "Truncated")
                        {
                            using (var tcp = new TcpClient(server.AddressFamily))
                            {
                                await tcp.ConnectAsync(server, port, attempt.Token).ConfigureAwait(false);
                                using (var stream = tcp.GetStream())
                                {
                                    byte[] framed = new byte[query.Length + 2];
                                    framed[0] = (byte)(query.Length >> 8); framed[1] = (byte)query.Length;
                                    Buffer.BlockCopy(query, 0, framed, 2, query.Length);
                                    await stream.WriteAsync(framed.AsMemory(), attempt.Token).ConfigureAwait(false);
                                    byte[] length = await ReadExact(stream, 2, attempt.Token).ConfigureAwait(false);
                                    int size = (length[0] << 8) | length[1];
                                    if (size < 12) throw new InvalidDataException("Invalid DNS frame");
                                    packet = await ReadExact(stream, size, attempt.Token).ConfigureAwait(false);
                                    last = ParseResponse(packet, name, type, id);
                                    if (last.Status == "Truncated") last.Status = "Invalid";
                                }
                            }
                        }
                        if (last.Status == "NoError" || last.Status == "NxDomain" || last.Status == "Limit") return last;
                    }
                    catch (OperationCanceledException) { last.Status = "Timeout"; }
                    catch (SocketException) { last.Status = "Unavailable"; }
                    catch (IOException) { last.Status = "Unavailable"; }
                    catch (InvalidDataException) { last.Status = "Invalid"; }
                }
            }
            return last;
        }

        private static async Task<byte[]> ReadExact(Stream stream, int length, CancellationToken token)
        {
            byte[] data = new byte[length];
            int offset = 0;
            while (offset < length)
            {
                int count = await stream.ReadAsync(data.AsMemory(offset, length - offset), token).ConfigureAwait(false);
                if (count == 0) throw new IOException("Incomplete DNS frame");
                offset += count;
            }
            return data;
        }

        private static ushort QueryType(string type)
        {
            switch (type) { case "A": return 1; case "MX": return 15; case "TXT": return 16; case "AAAA": return 28; }
            throw new ArgumentException("Unsupported DNS query type");
        }

        public static string NormalizeWireName(string name)
        {
            if (name == null) throw new ArgumentException("Invalid DNS name");
            name = name.TrimEnd('.').ToLowerInvariant();
            if (name.Length < 1 || name.Length > 253) throw new ArgumentException("Invalid DNS name length");
            foreach (string label in name.Split('.'))
            {
                if (label.Length < 1 || label.Length > 63 || label.Any(c =>
                    !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_')))
                    throw new ArgumentException("Invalid DNS label");
            }
            return name;
        }

        public static byte[] BuildQuery(string name, string type, ushort id)
        {
            name = NormalizeWireName(name);
            var data = new List<byte> { (byte)(id >> 8), (byte)id, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0 };
            foreach (string label in name.Split('.')) { data.Add((byte)label.Length); data.AddRange(Encoding.ASCII.GetBytes(label)); }
            ushort qtype = QueryType(type);
            data.AddRange(new byte[] { 0, (byte)(qtype >> 8), (byte)qtype, 0, 1 });
            return data.ToArray();
        }

        private static int U16(byte[] data, ref int offset)
        {
            if (offset + 2 > data.Length) throw new InvalidDataException("Truncated DNS integer");
            int value = (data[offset] << 8) | data[offset + 1]; offset += 2; return value;
        }

        private static string ReadName(byte[] data, ref int offset)
        {
            int position = offset, afterPointer = -1, size = 0;
            var labels = new List<string>();
            var visited = new HashSet<int>();
            while (true)
            {
                if (position >= data.Length || !visited.Add(position) || visited.Count > 128)
                    throw new InvalidDataException("Invalid DNS name compression");
                int start = position;
                int length = data[position++];
                if ((length & 0xC0) == 0xC0)
                {
                    if (position >= data.Length) throw new InvalidDataException("Truncated DNS pointer");
                    int target = ((length & 0x3F) << 8) | data[position++];
                    if (target >= start) throw new InvalidDataException("Invalid DNS pointer");
                    if (afterPointer < 0) afterPointer = position;
                    position = target;
                    continue;
                }
                if (length == 0) break;
                if (length > 63 || position + length > data.Length)
                    throw new InvalidDataException("Truncated DNS label");
                size += length + 1;
                if (size > 254) throw new InvalidDataException("DNS name too long");
                for (int index = 0; index < length; index++)
                    if (data[position + index] < 33 || data[position + index] > 126 || data[position + index] == '.')
                        throw new InvalidDataException("Invalid DNS label encoding");
                labels.Add(Encoding.ASCII.GetString(data, position, length).ToLowerInvariant());
                position += length;
            }
            offset = afterPointer >= 0 ? afterPointer : position;
            return labels.Count == 0 ? "." : string.Join(".", labels);
        }

        // Public for deterministic wire-format regressions; no external parser dependency.
        public static DnsAnswer ParseResponse(byte[] data, string name, string type, ushort id)
        {
            name = NormalizeWireName(name);
            var result = new DnsAnswer { Name = name, QueryType = type, Status = "Invalid" };
            if (data == null || data.Length < 12 || data.Length > 65535) throw new InvalidDataException("Invalid DNS packet size");
            int offset = 0;
            if (U16(data, ref offset) != id) throw new InvalidDataException("DNS transaction mismatch");
            int flags = U16(data, ref offset);
            if ((flags & 0x8000) == 0 || (flags & 0x7800) != 0) throw new InvalidDataException("Invalid DNS response header");
            int questions = U16(data, ref offset), answers = U16(data, ref offset);
            int authority = U16(data, ref offset), additional = U16(data, ref offset);
            if (questions != 1) throw new InvalidDataException("DNS question count mismatch");
            string questionName = ReadName(data, ref offset);
            if (!questionName.Equals(name, StringComparison.OrdinalIgnoreCase) ||
                U16(data, ref offset) != QueryType(type) || U16(data, ref offset) != 1)
                throw new InvalidDataException("DNS question mismatch");
            if ((flags & 0x0200) != 0) { result.Status = "Truncated"; return result; }
            int rcode = flags & 15;
            if (rcode != 0 && rcode != 3) { result.Status = "Unavailable"; return result; }
            if (answers + authority + additional > 512) { result.Status = "Limit"; return result; }
            var records = new List<DnsRecord>();
            bool authorityNs = false, authoritySoa = false;
            for (int index = 0; index < answers + authority + additional; index++)
            {
                string owner = ReadName(data, ref offset);
                int kind = U16(data, ref offset), recordClass = U16(data, ref offset);
                if (offset + 4 > data.Length) throw new InvalidDataException("Truncated DNS TTL");
                offset += 4;
                int length = U16(data, ref offset), end = offset + length;
                if (end > data.Length) throw new InvalidDataException("Truncated DNS data");
                var record = new DnsRecord { Name = owner };
                if (index >= answers && index < answers + authority && recordClass == 1)
                {
                    if (kind == 2) authorityNs = true;
                    if (kind == 6) authoritySoa = true;
                }
                if (index >= answers || recordClass != 1) { offset = end; continue; }
                switch (kind)
                {
                    case 1:
                    case 28:
                        if (length != (kind == 1 ? 4 : 16)) throw new InvalidDataException("Invalid DNS address length");
                        record.Type = kind == 1 ? "A" : "AAAA";
                        record.Value = new IPAddress(data.AsSpan(offset, length)).ToString();
                        offset = end;
                        break;
                    case 5:
                    case 15:
                        if (kind == 15) record.Preference = U16(data, ref offset);
                        record.Target = ReadName(data, ref offset);
                        if (offset != end) throw new InvalidDataException("Invalid DNS name data length");
                        record.Type = kind == 5 ? "CNAME" : "MX";
                        record.Value = kind == 5 ? record.Target : record.Preference.ToString(CultureInfo.InvariantCulture) + " " +
                            (record.Target == "." ? "." : record.Target + ".");
                        break;
                    case 16:
                        if (length == 0 || length > 16384) { result.Status = "Limit"; return result; }
                        var text = new StringBuilder();
                        while (offset < end)
                        {
                            int part = data[offset++];
                            if (offset + part > end) throw new InvalidDataException("Truncated DNS TXT string");
                            text.Append(Encoding.Latin1.GetString(data, offset, part));
                            offset += part;
                        }
                        record.Type = "TXT"; record.Value = text.ToString();
                        break;
                    default: offset = end; continue;
                }
                records.Add(record);
            }
            if (offset != data.Length) throw new InvalidDataException("Unexpected trailing DNS data");
            result.Status = rcode == 3 ? "NxDomain" : "NoError";
            result.IsReferral = authorityNs && !authoritySoa;
            result.Records = records.ToArray();
            return result;
        }

        public void Dispose()
        {
            if (!disposed) { disposed = true; slots.Dispose(); }
        }
    }
}
