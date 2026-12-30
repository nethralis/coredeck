using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace CoreDeck.Agent.Modules.Media;

/// <summary>
/// Parsed 20-byte Little-Endian header for CoreDeck LAN UDP + XOR FEC video datagrams.
/// Layout:
///   byte[0..1]   = magic 0x43, 0x44 ("CD")
///   byte[2]      = flags (bit 0 = isKeyFrame, bit 1 = isParity)
///   byte[3]      = version (1)
///   byte[4..7]   = uint32 LE sessionToken
///   byte[8..11]  = uint32 LE frameSeq (monotonic per frame)
///   byte[12]     = uint8 shardIndex (0..totalDataShards-1 for data, totalDataShards for XOR parity)
///   byte[13]     = uint8 totalDataShards (1..240)
///   byte[14..15] = uint16 LE payloadLen (exact bytes following header, max 1360)
///   byte[16..19] = uint32 LE frameTotalBytes (exact Annex-B Access Unit byte length)
/// </summary>
public readonly record struct UdpVideoDatagramHeader(
    byte Flags,
    byte Version,
    uint SessionToken,
    uint FrameSeq,
    byte ShardIndex,
    byte TotalDataShards,
    ushort PayloadLen,
    uint FrameTotalBytes)
{
    public bool IsKeyFrame => (Flags & UdpVideoTransport.FlagKeyFrame) != 0;
    public bool IsParity => (Flags & UdpVideoTransport.FlagParity) != 0;
}

/// <summary>
/// Moonlight-style session-bound LAN UDP + XOR FEC video transport for H.264 Annex-B Access Units.
/// Keeps control, UI, Virtual Gamepad, Rumble, Audio, Nara, Extension, and Touch strictly on WebSocket.
/// </summary>
public sealed class UdpVideoTransport : IDisposable
{
    public const int DefaultUdpPort = 51821;
    public const int DefaultPortFallbackAttempts = 8;
    public const int BurstPacingThresholdShards = 8;
    public const int BurstGroupSize = 6;
    public const double BurstPauseMilliseconds = 0.5;
    public const int KeyframeAdaptiveThresholdShards = 16;
    public const int KeyframeBurstGroupSize = 4;
    public const double KeyframeBurstPauseMilliseconds = 0.75;
    public const double KeyframeMaxTotalPacingMs = 8.0;

    public const string TransportUdpFec = "udp_fec";
    public const string TransportWsTcp = "ws_tcp";
    public const string ReasonUsbOrLoopback = "usb_or_loopback";
    public const string ReasonUdpOfferDisabled = "udp_offer_disabled";
    public const string ReasonUdpBindFailed = "udp_bind_failed";
    public const string ReasonUdpTimeout = "udp_timeout";
    public const string ReasonUdpFallbackTcp = "udp_fallback_tcp";
    public const string ReasonUdpSendError = "udp_send_error";
    public const string ReasonNonH264Codec = "non_h264_codec";

    public const int HeaderSize = 20;
    public const int MaxShardPayload = 1360;
    public const int MaxDataShards = 240;
    public const int MaxUdpFrameBytes = MaxDataShards * MaxShardPayload; // 326,400 bytes

    public const byte Magic0 = 0x43; // 'C'
    public const byte Magic1 = 0x44; // 'D'
    public const byte ProtocolVersion = 1;
    public const byte FlagKeyFrame = 0x01;
    public const byte FlagParity = 0x02;

    public const int HelloPacketSize = 8;
    private const byte Hello0 = 0x55; // 'U'
    private const byte Hello1 = 0x44; // 'D'
    private const byte Hello2 = 0x50; // 'P'
    private const byte Hello3 = 0x48; // 'H'

    // Lightweight 20-byte UDP Ping/Pong heartbeat on port 51821 (immune to TCP HOL blocking):
    //   [0..3]   = "UDPP" (client -> PC) or "UDPR" (PC -> client)
    //   [4..7]   = uint32 LE sessionToken
    //   [8..11]  = uint32 LE pingSeq
    //   [12..19] = int64 LE clientTimestampNs (echoed verbatim)
    public const int PingPacketSize = 20;
    private const byte Ping0 = 0x55; // 'U'
    private const byte Ping1 = 0x44; // 'D'
    private const byte Ping2 = 0x50; // 'P'
    private const byte Ping3 = 0x50; // 'P'
    private const byte Pong0 = 0x55; // 'U'
    private const byte Pong1 = 0x44; // 'D'
    private const byte Pong2 = 0x50; // 'P'
    private const byte Pong3 = 0x52; // 'R'

    private const int SioUdpConnReset = -1744830452;

    private readonly UdpClient _udpClient;
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private readonly object _stateGate = new();
    private readonly bool _enableBurstPacing;
    private volatile IPEndPoint? _remoteEndPoint;
    private volatile bool _udpActive;
    private volatile bool _fallbackToTcp;
    private volatile string? _fallbackReason;
    private volatile bool _disposed;
    private uint _frameSeq;
    private long _udpPongsSent;
    private Task? _listenTask;

    public int RequestedPort { get; }
    public int LocalPort { get; }
    public bool UsedPortFallback => RequestedPort > 0 && LocalPort != RequestedPort;
    public bool EnableBurstPacing => _enableBurstPacing;
    public uint SessionToken { get; }
    public long UdpPongsSent => Interlocked.Read(ref _udpPongsSent);
    public bool IsActive => _udpActive && !_fallbackToTcp && !_disposed && _remoteEndPoint is not null;
    public bool IsFallbackToTcp => _fallbackToTcp;
    public string? FallbackReason => _fallbackReason;
    public string ActiveVideoTransport => IsActive ? TransportUdpFec : TransportWsTcp;
    public IPEndPoint? RemoteEndPoint => _remoteEndPoint;

    /// <summary>
    /// Raised once when the first valid "UDPH" hello punch matching <see cref="SessionToken"/> arrives.
    /// </summary>
    public event Action<IPEndPoint>? ClientActivated;

    /// <summary>
    /// Raised once when UDP permanently falls back to WS/TCP for this session, passing the reason code.
    /// </summary>
    public event Action<string>? FallbackTriggered;

    public UdpVideoTransport(
        uint? sessionTokenOverride = null,
        int bindPort = DefaultUdpPort,
        bool enableBurstPacing = true)
    {
        SessionToken = sessionTokenOverride ?? GenerateSessionToken();
        RequestedPort = Math.Clamp(bindPort, 0, 65535);
        _enableBurstPacing = enableBurstPacing;
        _udpClient = BindUdpClientWithFallback(RequestedPort);
        try
        {
            _udpClient.Client.SendBufferSize = 512 * 1024;
            _udpClient.Client.ReceiveBufferSize = 64 * 1024;
            if (OperatingSystem.IsWindows())
            {
                // Prevent ICMP Port Unreachable from throwing SocketException on ReceiveAsync.
                _udpClient.Client.IOControl(SioUdpConnReset, new byte[] { 0 }, null);
            }
        }
        catch
        {
            // Best-effort socket tuning.
        }

        LocalPort = ((IPEndPoint)_udpClient.Client.LocalEndPoint!).Port;
    }

    private static UdpClient BindUdpClientWithFallback(int requestedPort)
    {
        if (requestedPort == 0)
        {
            return new UdpClient(new IPEndPoint(IPAddress.Any, 0));
        }

        for (int offset = 0; offset <= DefaultPortFallbackAttempts; offset++)
        {
            int candidate = requestedPort + offset;
            if (candidate > 65535) break;
            try
            {
                return new UdpClient(new IPEndPoint(IPAddress.Any, candidate));
            }
            catch (SocketException ex) when (ex.SocketErrorCode is SocketError.AddressAlreadyInUse or SocketError.AccessDenied)
            {
                // Port busy or reserved — try next sequential port before ephemeral fallback.
            }
        }

        return new UdpClient(new IPEndPoint(IPAddress.Any, 0));
    }

    public static string ResolveUdpNotOfferedReason(bool wantH264, bool isUsbTransport, IPAddress? remoteIp)
    {
        if (!wantH264)
        {
            return ReasonNonH264Codec;
        }
        if (isUsbTransport)
        {
            return ReasonUsbOrLoopback;
        }
        if (remoteIp is not null)
        {
            if (IPAddress.IsLoopback(remoteIp))
            {
                return ReasonUsbOrLoopback;
            }
            if (remoteIp.IsIPv4MappedToIPv6 && IPAddress.IsLoopback(remoteIp.MapToIPv4()))
            {
                return ReasonUsbOrLoopback;
            }
        }
        return ReasonUdpOfferDisabled;
    }

    public static string FormatTransportLogEntry(string videoTransport, int? udpPort = null, string? reason = null)
    {
        if (string.Equals(videoTransport, TransportUdpFec, StringComparison.OrdinalIgnoreCase))
        {
            return udpPort.HasValue && udpPort.Value > 0
                ? $"videoTransport={TransportUdpFec} port={udpPort.Value}"
                : $"videoTransport={TransportUdpFec}";
        }

        var safeReason = string.IsNullOrWhiteSpace(reason) ? ReasonUdpOfferDisabled : reason.Trim();
        return $"videoTransport={TransportWsTcp} reason={safeReason}";
    }

    public static bool ShouldPaceBurst(int totalShards, int thresholdShards = BurstPacingThresholdShards) =>
        totalShards > Math.Max(1, thresholdShards);

    /// <summary>
    /// Computes contiguous shard send groups for a frame. Small frames (&lt;= threshold) send in a
    /// single unpaced burst; large multi-shard IDR/P frames (&gt; threshold) are grouped into chunks
    /// of <paramref name="groupSize"/> shards with micro-pacing pauses between groups to prevent
    /// saturating 2.4 GHz Wi-Fi router queues and spiking ping.
    /// </summary>
    public static IReadOnlyList<(int StartIndex, int Count)> PlanBurstGroups(
        int totalShards,
        int thresholdShards = BurstPacingThresholdShards,
        int groupSize = BurstGroupSize)
    {
        if (totalShards <= 0)
        {
            return Array.Empty<(int, int)>();
        }

        int clampedThreshold = Math.Max(1, thresholdShards);
        if (totalShards <= clampedThreshold)
        {
            return new[] { (0, totalShards) };
        }

        int clampedGroup = Math.Max(1, groupSize);
        int groupCount = (totalShards + clampedGroup - 1) / clampedGroup;
        var groups = new List<(int StartIndex, int Count)>(groupCount);
        for (int start = 0; start < totalShards; start += clampedGroup)
        {
            int count = Math.Min(clampedGroup, totalShards - start);
            groups.Add((start, count));
        }
        return groups;
    }

    /// <summary>
    /// Adaptive micro-pacing plan for LAN Wi-Fi anti-bufferbloat:
    /// - Small frames (&lt;= 8 shards): unpaced single burst (0.0ms added latency).
    /// - Medium P-frames / small IDRs (9..16 shards): standard 6-shard groups @ 0.5ms.
    /// - Large IDR keyframes (&gt; 16 shards): smoother 4-shard groups with adaptive pause
    ///   capped at <see cref="KeyframeMaxTotalPacingMs"/> (8.0ms) total spread so 2.4 GHz AP queues
    ///   never spike without overlapping the next frame interval.
    /// </summary>
    public static (IReadOnlyList<(int StartIndex, int Count)> Groups, double PauseMs) PlanAdaptiveBurst(
        int totalShards,
        bool isKeyFrame)
    {
        if (totalShards <= 0)
        {
            return (Array.Empty<(int, int)>(), 0.0);
        }

        if (!ShouldPaceBurst(totalShards))
        {
            return (new[] { (0, totalShards) }, 0.0);
        }

        if (isKeyFrame && totalShards > KeyframeAdaptiveThresholdShards)
        {
            var kfGroups = PlanBurstGroups(totalShards, BurstPacingThresholdShards, KeyframeBurstGroupSize);
            int pauseCount = Math.Max(1, kfGroups.Count - 1);
            double pauseMs = Math.Min(KeyframeBurstPauseMilliseconds, KeyframeMaxTotalPacingMs / pauseCount);
            return (kfGroups, pauseMs);
        }

        return (PlanBurstGroups(totalShards, BurstPacingThresholdShards, BurstGroupSize), BurstPauseMilliseconds);
    }

    public static bool ShouldOfferUdpVideo(bool wantH264, bool isUsbTransport, IPAddress? remoteIp)
    {
        if (!wantH264 || isUsbTransport)
        {
            return false;
        }

        if (remoteIp is not null)
        {
            if (IPAddress.IsLoopback(remoteIp))
            {
                return false;
            }
            if (remoteIp.IsIPv4MappedToIPv6 && IPAddress.IsLoopback(remoteIp.MapToIPv4()))
            {
                return false;
            }
        }

        return true;
    }

    public static uint GenerateSessionToken()
    {
        Span<byte> buf = stackalloc byte[4];
        uint token;
        do
        {
            RandomNumberGenerator.Fill(buf);
            token = BinaryPrimitives.ReadUInt32LittleEndian(buf);
        }
        while (token == 0);
        return token;
    }

    public static byte[] BuildHelloPacket(uint sessionToken)
    {
        var packet = new byte[HelloPacketSize];
        packet[0] = Hello0;
        packet[1] = Hello1;
        packet[2] = Hello2;
        packet[3] = Hello3;
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(4, 4), sessionToken);
        return packet;
    }

    public static bool TryParseHelloPacket(ReadOnlySpan<byte> packet, out uint sessionToken)
    {
        sessionToken = 0;
        if (packet.Length < HelloPacketSize)
        {
            return false;
        }
        if (packet[0] != Hello0 || packet[1] != Hello1 || packet[2] != Hello2 || packet[3] != Hello3)
        {
            return false;
        }

        sessionToken = BinaryPrimitives.ReadUInt32LittleEndian(packet.Slice(4, 4));
        return true;
    }

    public static byte[] BuildPingPacket(uint sessionToken, uint pingSeq, long clientTimestampNs)
    {
        var packet = new byte[PingPacketSize];
        packet[0] = Ping0;
        packet[1] = Ping1;
        packet[2] = Ping2;
        packet[3] = Ping3;
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(4, 4), sessionToken);
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(8, 4), pingSeq);
        BinaryPrimitives.WriteInt64LittleEndian(packet.AsSpan(12, 8), clientTimestampNs);
        return packet;
    }

    public static bool TryParsePingPacket(
        ReadOnlySpan<byte> packet,
        out uint sessionToken,
        out uint pingSeq,
        out long clientTimestampNs)
    {
        sessionToken = 0;
        pingSeq = 0;
        clientTimestampNs = 0;
        if (packet.Length < PingPacketSize)
        {
            return false;
        }
        if (packet[0] != Ping0 || packet[1] != Ping1 || packet[2] != Ping2 || packet[3] != Ping3)
        {
            return false;
        }

        sessionToken = BinaryPrimitives.ReadUInt32LittleEndian(packet.Slice(4, 4));
        pingSeq = BinaryPrimitives.ReadUInt32LittleEndian(packet.Slice(8, 4));
        clientTimestampNs = BinaryPrimitives.ReadInt64LittleEndian(packet.Slice(12, 8));
        return true;
    }

    public static byte[] BuildPongPacket(uint sessionToken, uint pingSeq, long clientTimestampNs)
    {
        var packet = new byte[PingPacketSize];
        packet[0] = Pong0;
        packet[1] = Pong1;
        packet[2] = Pong2;
        packet[3] = Pong3;
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(4, 4), sessionToken);
        BinaryPrimitives.WriteUInt32LittleEndian(packet.AsSpan(8, 4), pingSeq);
        BinaryPrimitives.WriteInt64LittleEndian(packet.AsSpan(12, 8), clientTimestampNs);
        return packet;
    }

    public static bool TryParsePongPacket(
        ReadOnlySpan<byte> packet,
        out uint sessionToken,
        out uint pingSeq,
        out long clientTimestampNs)
    {
        sessionToken = 0;
        pingSeq = 0;
        clientTimestampNs = 0;
        if (packet.Length < PingPacketSize)
        {
            return false;
        }
        if (packet[0] != Pong0 || packet[1] != Pong1 || packet[2] != Pong2 || packet[3] != Pong3)
        {
            return false;
        }

        sessionToken = BinaryPrimitives.ReadUInt32LittleEndian(packet.Slice(4, 4));
        pingSeq = BinaryPrimitives.ReadUInt32LittleEndian(packet.Slice(8, 4));
        clientTimestampNs = BinaryPrimitives.ReadInt64LittleEndian(packet.Slice(12, 8));
        return true;
    }

    /// <summary>
    /// Splits an Annex-B Access Unit into K data shards + 1 XOR FEC parity shard (each prefixed with the 20-byte LE header).
    /// Returns false if frame is empty or exceeds <see cref="MaxUdpFrameBytes"/> so caller sends over WS TCP.
    /// </summary>
    public static bool TryBuildFrameDatagrams(
        ReadOnlySpan<byte> frame,
        uint sessionToken,
        uint frameSeq,
        bool isKeyFrame,
        out List<byte[]> datagrams,
        int maxShardPayload = MaxShardPayload)
    {
        datagrams = new List<byte[]>();
        int clampedMtu = Math.Clamp(maxShardPayload, 64, MaxShardPayload);
        if (frame.IsEmpty || frame.Length > MaxDataShards * clampedMtu)
        {
            return false;
        }

        int totalDataShards = (frame.Length + clampedMtu - 1) / clampedMtu;
        if (totalDataShards < 1 || totalDataShards > MaxDataShards)
        {
            return false;
        }

        int parityLen = Math.Min(clampedMtu, frame.Length);
        var parityPayload = new byte[parityLen];
        byte baseFlags = isKeyFrame ? FlagKeyFrame : (byte)0;

        datagrams = new List<byte[]>(totalDataShards + 1);

        for (int shardIdx = 0; shardIdx < totalDataShards; shardIdx++)
        {
            int offset = shardIdx * clampedMtu;
            int chunkLen = Math.Min(clampedMtu, frame.Length - offset);
            var chunk = frame.Slice(offset, chunkLen);

            var dgram = new byte[HeaderSize + chunkLen];
            WriteHeader(
                dgram.AsSpan(0, HeaderSize),
                flags: baseFlags,
                sessionToken: sessionToken,
                frameSeq: frameSeq,
                shardIndex: (byte)shardIdx,
                totalDataShards: (byte)totalDataShards,
                payloadLen: (ushort)chunkLen,
                frameTotalBytes: (uint)frame.Length);
            chunk.CopyTo(dgram.AsSpan(HeaderSize, chunkLen));
            datagrams.Add(dgram);

            // XOR accumulate into parity shard (shorter last shard is implicitly zero-padded).
            for (int b = 0; b < chunkLen; b++)
            {
                parityPayload[b] ^= chunk[b];
            }
        }

        // Append 1 XOR FEC parity shard (shardIndex == totalDataShards, FlagParity set).
        var parityDgram = new byte[HeaderSize + parityLen];
        WriteHeader(
            parityDgram.AsSpan(0, HeaderSize),
            flags: (byte)(baseFlags | FlagParity),
            sessionToken: sessionToken,
            frameSeq: frameSeq,
            shardIndex: (byte)totalDataShards,
            totalDataShards: (byte)totalDataShards,
            payloadLen: (ushort)parityLen,
            frameTotalBytes: (uint)frame.Length);
        parityPayload.CopyTo(parityDgram.AsSpan(HeaderSize, parityLen));
        datagrams.Add(parityDgram);

        return true;
    }

    public static void WriteHeader(
        Span<byte> dest,
        byte flags,
        uint sessionToken,
        uint frameSeq,
        byte shardIndex,
        byte totalDataShards,
        ushort payloadLen,
        uint frameTotalBytes)
    {
        dest[0] = Magic0;
        dest[1] = Magic1;
        dest[2] = flags;
        dest[3] = ProtocolVersion;
        BinaryPrimitives.WriteUInt32LittleEndian(dest.Slice(4, 4), sessionToken);
        BinaryPrimitives.WriteUInt32LittleEndian(dest.Slice(8, 4), frameSeq);
        dest[12] = shardIndex;
        dest[13] = totalDataShards;
        BinaryPrimitives.WriteUInt16LittleEndian(dest.Slice(14, 2), payloadLen);
        BinaryPrimitives.WriteUInt32LittleEndian(dest.Slice(16, 4), frameTotalBytes);
    }

    public static bool TryParseDatagramHeader(ReadOnlySpan<byte> datagram, out UdpVideoDatagramHeader header)
    {
        header = default;
        if (datagram.Length < HeaderSize)
        {
            return false;
        }
        if (datagram[0] != Magic0 || datagram[1] != Magic1 || datagram[3] != ProtocolVersion)
        {
            return false;
        }

        byte flags = datagram[2];
        uint sessionToken = BinaryPrimitives.ReadUInt32LittleEndian(datagram.Slice(4, 4));
        uint frameSeq = BinaryPrimitives.ReadUInt32LittleEndian(datagram.Slice(8, 4));
        byte shardIndex = datagram[12];
        byte totalDataShards = datagram[13];
        ushort payloadLen = BinaryPrimitives.ReadUInt16LittleEndian(datagram.Slice(14, 2));
        uint frameTotalBytes = BinaryPrimitives.ReadUInt32LittleEndian(datagram.Slice(16, 4));

        if (totalDataShards < 1 || totalDataShards > MaxDataShards)
        {
            return false;
        }
        if (payloadLen < 1 || payloadLen > MaxShardPayload || HeaderSize + payloadLen > datagram.Length)
        {
            return false;
        }
        if (frameTotalBytes == 0 || frameTotalBytes > MaxUdpFrameBytes)
        {
            return false;
        }

        bool isParity = (flags & FlagParity) != 0;
        if (isParity)
        {
            if (shardIndex != totalDataShards) return false;
        }
        else
        {
            if (shardIndex >= totalDataShards) return false;
        }

        header = new UdpVideoDatagramHeader(
            Flags: flags,
            Version: ProtocolVersion,
            SessionToken: sessionToken,
            FrameSeq: frameSeq,
            ShardIndex: shardIndex,
            TotalDataShards: totalDataShards,
            PayloadLen: payloadLen,
            FrameTotalBytes: frameTotalBytes);
        return true;
    }

    /// <summary>
    /// Starts listening for the client's 8-byte "UDPH" hello punch matching <see cref="SessionToken"/>.
    /// </summary>
    public void StartListening(CancellationToken ct)
    {
        if (_disposed || _listenTask is not null) return;
        _listenTask = Task.Run(async () =>
        {
            try
            {
                while (!_disposed && !_fallbackToTcp && !ct.IsCancellationRequested)
                {
                    UdpReceiveResult received;
                    try
                    {
                        received = await _udpClient.ReceiveAsync(ct);
                    }
                    catch (OperationCanceledException)
                    {
                        break;
                    }
                    catch (ObjectDisposedException)
                    {
                        break;
                    }
                    catch (SocketException)
                    {
                        if (_disposed || _fallbackToTcp || ct.IsCancellationRequested) break;
                        continue;
                    }

                    if (_fallbackToTcp || _disposed)
                    {
                        break;
                    }

                    // Echo lightweight "UDPP" heartbeat immediately as "UDPR" without waiting on _sendLock
                    // so UDP RTT stays immune to TCP head-of-line blocking and video burst pacing!
                    if (TryParsePingPacket(received.Buffer, out var pingToken, out var pingSeq, out var clientTsNs))
                    {
                        if (pingToken == SessionToken)
                        {
                            var pong = BuildPongPacket(SessionToken, pingSeq, clientTsNs);
                            try
                            {
                                await _udpClient.SendAsync(pong, received.RemoteEndPoint, ct);
                                Interlocked.Increment(ref _udpPongsSent);
                            }
                            catch (OperationCanceledException)
                            {
                                break;
                            }
                            catch
                            {
                                // Non-fatal pong send failure; video transport continues cleanly.
                            }
                        }
                        continue;
                    }

                    if (!TryParseHelloPacket(received.Buffer, out var token) || token != SessionToken)
                    {
                        continue;
                    }

                    bool justActivated = false;
                    lock (_stateGate)
                    {
                        if (_fallbackToTcp || _disposed)
                        {
                            break;
                        }
                        _remoteEndPoint = received.RemoteEndPoint;
                        if (!_udpActive)
                        {
                            _udpActive = true;
                            justActivated = true;
                        }
                    }

                    if (justActivated)
                    {
                        try { ClientActivated?.Invoke(received.RemoteEndPoint); } catch { }
                    }
                }
            }
            catch
            {
                // Expected on dispose/cancel.
            }
        }, CancellationToken.None);
    }

    /// <summary>
    /// Permanently disables UDP for this session and switches H.264 delivery back to WebSocket TCP.
    /// </summary>
    public void FallbackToTcp() => FallbackToTcp(ReasonUdpFallbackTcp);

    /// <summary>
    /// Permanently disables UDP for this session with an explicit reason code and switches to WebSocket TCP.
    /// Once latched, any late or stray "UDPH" packets are ignored and cannot re-enable UDP mid-session.
    /// </summary>
    public void FallbackToTcp(string reason)
    {
        var safeReason = string.IsNullOrWhiteSpace(reason) ? ReasonUdpFallbackTcp : reason.Trim();
        bool shouldNotify = false;
        lock (_stateGate)
        {
            if (!_fallbackToTcp && !_disposed)
            {
                _fallbackToTcp = true;
                _udpActive = false;
                _fallbackReason = safeReason;
                shouldNotify = true;
            }
        }

        if (shouldNotify)
        {
            try { FallbackTriggered?.Invoke(safeReason); } catch { }
        }
    }

    /// <summary>
    /// Atomically latches TCP fallback only if UDP has not yet activated (used by handshake timeout watchdogs
    /// so an active handshake cannot race with timeout fallback).
    /// </summary>
    public bool TryFallbackToTcpIfInactive(string reason)
    {
        var safeReason = string.IsNullOrWhiteSpace(reason) ? ReasonUdpTimeout : reason.Trim();
        bool shouldNotify = false;
        lock (_stateGate)
        {
            if (_udpActive || _fallbackToTcp || _disposed)
            {
                return false;
            }
            _fallbackToTcp = true;
            _udpActive = false;
            _fallbackReason = safeReason;
            shouldNotify = true;
        }

        if (shouldNotify)
        {
            try { FallbackTriggered?.Invoke(safeReason); } catch { }
        }
        return true;
    }

    /// <summary>
    /// Sends a single Annex-B Access Unit over UDP with 1 XOR FEC parity shard.
    /// Large multi-shard frames (&gt; <see cref="BurstPacingThresholdShards"/>) are paced in groups of
    /// <see cref="BurstGroupSize"/> shards with sub-millisecond inter-burst gaps to avoid Wi-Fi queue spikes.
    /// Returns false (so caller seamlessly falls back to WS TCP) when UDP is inactive,
    /// the frame exceeds <see cref="MaxUdpFrameBytes"/>, or a socket send error occurs.
    /// </summary>
    public async Task<bool> TrySendFrameAsync(ReadOnlyMemory<byte> frame, bool isKeyFrame, CancellationToken ct)
    {
        if (!IsActive || frame.IsEmpty || frame.Length > MaxUdpFrameBytes)
        {
            return false;
        }

        var remote = _remoteEndPoint;
        if (remote is null)
        {
            return false;
        }

        uint seq = Interlocked.Increment(ref _frameSeq);
        if (!TryBuildFrameDatagrams(frame.Span, SessionToken, seq, isKeyFrame, out var datagrams))
        {
            return false;
        }

        await _sendLock.WaitAsync(ct);
        try
        {
            if (!IsActive || _remoteEndPoint is null)
            {
                return false;
            }
            var target = _remoteEndPoint;
            if (_enableBurstPacing && ShouldPaceBurst(datagrams.Count))
            {
                var (groups, pauseMs) = PlanAdaptiveBurst(datagrams.Count, isKeyFrame);
                for (int g = 0; g < groups.Count; g++)
                {
                    var (startIdx, count) = groups[g];
                    for (int i = 0; i < count; i++)
                    {
                        await _udpClient.SendAsync(datagrams[startIdx + i], target, ct);
                    }
                    if (g + 1 < groups.Count && pauseMs > 0)
                    {
                        MicroPaceBurst(pauseMs, ct);
                    }
                }
            }
            else
            {
                for (int i = 0; i < datagrams.Count; i++)
                {
                    await _udpClient.SendAsync(datagrams[i], target, ct);
                }
            }
            return true;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception)
        {
            FallbackToTcp(ReasonUdpSendError);
            return false;
        }
        finally
        {
            try { _sendLock.Release(); } catch (ObjectDisposedException) { }
        }
    }

    private static void MicroPaceBurst(double pauseMs, CancellationToken ct)
    {
        if (pauseMs <= 0) return;
        long targetTicks = (long)(pauseMs * Stopwatch.Frequency / 1000.0);
        if (targetTicks <= 0) return;

        long start = Stopwatch.GetTimestamp();
        while ((Stopwatch.GetTimestamp() - start) < targetTicks)
        {
            ct.ThrowIfCancellationRequested();
            Thread.Yield();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        lock (_stateGate)
        {
            if (_disposed) return;
            _disposed = true;
            _udpActive = false;
        }
        try { _udpClient.Close(); } catch { }
        try { _udpClient.Dispose(); } catch { }
        try { _sendLock.Dispose(); } catch { }
    }

    /// <summary>
    /// Managed reference reassembler matching Android's <c>UdpFecVideoReceiver</c> algorithm
    /// (windowed frame buckets + single-shard XOR FEC reconstruction + exact frameTotalBytes trimming).
    /// </summary>
    public sealed class UdpFecReassembler
    {
        private sealed class FrameBucket
        {
            public readonly uint FrameSeq;
            public readonly int TotalDataShards;
            public readonly int FrameTotalBytes;
            public readonly bool IsKeyFrame;
            public readonly byte[]?[] DataShards;
            public int ReceivedDataCount;
            public byte[]? ParityShard;
            public bool Delivered;

            public FrameBucket(uint frameSeq, int totalDataShards, int frameTotalBytes, bool isKeyFrame)
            {
                FrameSeq = frameSeq;
                TotalDataShards = totalDataShards;
                FrameTotalBytes = frameTotalBytes;
                IsKeyFrame = isKeyFrame;
                DataShards = new byte[]?[totalDataShards];
            }
        }

        private readonly uint _sessionToken;
        private readonly int _maxWindowFrames;
        private readonly int _maxShardPayload;
        private readonly Dictionary<uint, FrameBucket> _buckets = new();
        private bool _hasHighest;
        private uint _highestSeenSeq;
        private bool _hasLastDelivered;
        private uint _lastDeliveredSeq;

        public int UnrecoverableDrops { get; private set; }
        public int FecRecoveries { get; private set; }
        public int ActiveBucketCount => _buckets.Count;

        public UdpFecReassembler(uint sessionToken, int maxWindowFrames = 6, int maxShardPayload = MaxShardPayload)
        {
            _sessionToken = sessionToken;
            _maxWindowFrames = Math.Max(2, maxWindowFrames);
            _maxShardPayload = Math.Clamp(maxShardPayload, 64, MaxShardPayload);
        }

        public byte[]? FeedDatagram(ReadOnlySpan<byte> datagram, out bool recoveredByFec)
        {
            recoveredByFec = false;
            if (!TryParseDatagramHeader(datagram, out var h) || h.SessionToken != _sessionToken)
            {
                return null;
            }

            if (_hasLastDelivered && CompareSeq(h.FrameSeq, _lastDeliveredSeq) <= 0)
            {
                return null;
            }

            if (!_hasHighest || CompareSeq(h.FrameSeq, _highestSeenSeq) > 0)
            {
                _highestSeenSeq = h.FrameSeq;
                _hasHighest = true;
                EvictStaleBuckets();
            }

            if (!_buckets.TryGetValue(h.FrameSeq, out var bucket))
            {
                bucket = new FrameBucket(h.FrameSeq, h.TotalDataShards, (int)h.FrameTotalBytes, h.IsKeyFrame);
                _buckets[h.FrameSeq] = bucket;
            }
            else if (bucket.Delivered ||
                     bucket.TotalDataShards != h.TotalDataShards ||
                     bucket.FrameTotalBytes != (int)h.FrameTotalBytes)
            {
                return null;
            }

            var payload = datagram.Slice(HeaderSize, h.PayloadLen).ToArray();
            if (h.IsParity)
            {
                bucket.ParityShard ??= payload;
            }
            else if (bucket.DataShards[h.ShardIndex] is null)
            {
                bucket.DataShards[h.ShardIndex] = payload;
                bucket.ReceivedDataCount++;
            }

            byte[]? assembled = null;
            if (bucket.ReceivedDataCount == bucket.TotalDataShards)
            {
                assembled = Assemble(bucket);
            }
            else if (bucket.ReceivedDataCount == bucket.TotalDataShards - 1 && bucket.ParityShard is not null)
            {
                if (TryRecoverMissingShard(bucket))
                {
                    assembled = Assemble(bucket);
                    if (assembled is not null)
                    {
                        recoveredByFec = true;
                        FecRecoveries++;
                    }
                }
            }

            if (assembled is not null)
            {
                bucket.Delivered = true;
                _buckets.Remove(h.FrameSeq);
                _lastDeliveredSeq = h.FrameSeq;
                _hasLastDelivered = true;
            }

            return assembled;
        }

        private bool TryRecoverMissingShard(FrameBucket bucket)
        {
            int missingIdx = -1;
            for (int i = 0; i < bucket.TotalDataShards; i++)
            {
                if (bucket.DataShards[i] is null)
                {
                    if (missingIdx >= 0) return false;
                    missingIdx = i;
                }
            }
            if (missingIdx < 0 || bucket.ParityShard is null) return false;

            int remaining = bucket.FrameTotalBytes - (missingIdx * _maxShardPayload);
            int expectedLen = Math.Min(_maxShardPayload, remaining);
            if (expectedLen <= 0 || bucket.ParityShard.Length < expectedLen)
            {
                return false;
            }

            var recovered = new byte[expectedLen];
            Buffer.BlockCopy(bucket.ParityShard, 0, recovered, 0, expectedLen);

            for (int i = 0; i < bucket.TotalDataShards; i++)
            {
                if (i == missingIdx) continue;
                var shard = bucket.DataShards[i]!;
                int xorLen = Math.Min(expectedLen, shard.Length);
                for (int b = 0; b < xorLen; b++)
                {
                    recovered[b] ^= shard[b];
                }
            }

            bucket.DataShards[missingIdx] = recovered;
            bucket.ReceivedDataCount++;
            return true;
        }

        private static byte[]? Assemble(FrameBucket bucket)
        {
            var output = new byte[bucket.FrameTotalBytes];
            int offset = 0;
            for (int i = 0; i < bucket.TotalDataShards; i++)
            {
                var shard = bucket.DataShards[i];
                if (shard is null) return null;
                int copyLen = Math.Min(shard.Length, output.Length - offset);
                if (copyLen < 0) return null;
                Buffer.BlockCopy(shard, 0, output, offset, copyLen);
                offset += copyLen;
            }

            return offset == bucket.FrameTotalBytes ? output : null;
        }

        private void EvictStaleBuckets()
        {
            List<uint>? toRemove = null;
            foreach (var kv in _buckets)
            {
                int age = unchecked((int)(_highestSeenSeq - kv.Key));
                if (age >= _maxWindowFrames)
                {
                    toRemove ??= new List<uint>();
                    toRemove.Add(kv.Key);
                    if (!kv.Value.Delivered)
                    {
                        UnrecoverableDrops++;
                    }
                }
            }
            if (toRemove is not null)
            {
                foreach (var key in toRemove)
                {
                    _buckets.Remove(key);
                }
            }
        }

        private static int CompareSeq(uint a, uint b) => unchecked((int)(a - b));
    }
}
