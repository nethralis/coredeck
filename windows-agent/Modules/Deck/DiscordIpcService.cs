using System.Buffers.Binary;
using System.IO.Pipes;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace CoreDeck.Agent.Modules.Deck;

public sealed record DiscordGuildInfo(string Id, string Name, string? IconUrl);

public sealed record DiscordChannelInfo(
    string Id,
    string Name,
    int Type,
    bool IsVoice);

public sealed record DiscordStatusInfo(
    bool Configured,
    bool PipeAvailable,
    bool Connected,
    bool Authenticated,
    bool HasAccessToken,
    string? ClientIdMasked,
    string? CurrentVoiceChannelId,
    string? CurrentVoiceChannelName,
    string? LastError);

public sealed record DiscordVoiceActionResult(
    bool Ok,
    string Action,
    string? GuildName,
    string? ChannelId,
    string? ChannelName,
    string Message);

public sealed record DiscordVoiceSettingsResult(
    bool Ok,
    bool Mute,
    bool Deaf,
    string Message);

/// <summary>
/// Official Discord Local IPC / RPC integration via Windows Named Pipe (\\?\pipe\discord-ipc-0..9).
/// Uses OAuth2 AUTHORIZE / AUTHENTICATE with credentials encrypted in Windows DPAPI (CurrentUser).
/// Zero token scraping, zero background polling when idle, zero dGPU usage.
/// </summary>
public sealed class DiscordIpcService : IDisposable
{
    private const int OpHandshake = 0;
    private const int OpFrame = 1;
    private const int OpClose = 2;
    private const int OpPing = 3;
    private const int OpPong = 4;

    private static readonly byte[] DpapiEntropy = Encoding.UTF8.GetBytes("CoreDeck.DiscordIpcStore.v1");
    private static readonly HttpClient SharedHttp = new() { Timeout = TimeSpan.FromSeconds(10) };

    private readonly string _storePath;
    private readonly SemaphoreSlim _ipcLock = new(1, 1);

    private StoredDiscordConfig _config = new();
    private NamedPipeClientStream? _pipe;
    private bool _authenticated;
    private string? _currentVoiceChannelId;
    private string? _currentVoiceChannelName;
    private string? _lastError;
    private bool _disposed;

    public string StorePath => _storePath;

    public DiscordIpcService(string? storePath = null)
    {
        _storePath = storePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "CoreDeck",
            "discord_ipc.dpapi");
        LoadConfigFromDisk();
    }

    public static bool IsDiscordPipeAvailable()
    {
        for (int i = 0; i < 10; i++)
        {
            if (File.Exists($@"\\.\pipe\discord-ipc-{i}")) return true;
        }
        return false;
    }

    public DiscordStatusInfo GetStatus()
    {
        var configured = !string.IsNullOrWhiteSpace(_config.ClientId);
        return new DiscordStatusInfo(
            Configured: configured,
            PipeAvailable: IsDiscordPipeAvailable(),
            Connected: _pipe is { IsConnected: true },
            Authenticated: _authenticated && _pipe is { IsConnected: true },
            HasAccessToken: !string.IsNullOrWhiteSpace(_config.AccessToken),
            ClientIdMasked: MaskClientId(_config.ClientId),
            CurrentVoiceChannelId: _currentVoiceChannelId,
            CurrentVoiceChannelName: _currentVoiceChannelName,
            LastError: _lastError);
    }

    public DiscordStatusInfo SaveConfig(
        string? clientId,
        string? clientSecret = null,
        string? accessToken = null,
        string? redirectUri = null)
    {
        if (!string.IsNullOrWhiteSpace(clientId))
        {
            _config.ClientId = clientId.Trim();
        }
        if (clientSecret is not null)
        {
            _config.ClientSecret = clientSecret.Trim();
        }
        if (accessToken is not null && !string.IsNullOrWhiteSpace(accessToken))
        {
            _config.AccessToken = accessToken.Trim();
        }
        if (!string.IsNullOrWhiteSpace(redirectUri))
        {
            _config.RedirectUri = redirectUri.Trim();
        }
        if (string.IsNullOrWhiteSpace(_config.RedirectUri))
        {
            _config.RedirectUri = "http://127.0.0.1";
        }

        _lastError = null;
        PersistConfigToDisk();
        DisconnectPipe();
        return GetStatus();
    }

    public DiscordStatusInfo ClearConfig()
    {
        DisconnectPipe();
        _config = new StoredDiscordConfig();
        _lastError = null;
        try
        {
            if (File.Exists(_storePath)) File.Delete(_storePath);
        }
        catch { }
        return GetStatus();
    }

    public async Task<DiscordStatusInfo> AuthorizeAsync(CancellationToken ct = default)
    {
        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: true, ct);
            return GetStatus();
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return GetStatus();
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public async Task<(bool Ok, IReadOnlyList<DiscordGuildInfo> Guilds, string? Error)> GetGuildsAsync(
        string? query = null,
        CancellationToken ct = default)
    {
        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: false, ct);
            var resp = await SendRpcCommandLockedAsync("GET_GUILDS", new { }, ct);
            if (!TryGetData(resp, out var data, out var err))
            {
                _lastError = err;
                return (false, Array.Empty<DiscordGuildInfo>(), err);
            }

            var guilds = new List<DiscordGuildInfo>();
            if (data.TryGetProperty("guilds", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in arr.EnumerateArray())
                {
                    var id = item.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? string.Empty : string.Empty;
                    var name = item.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? string.Empty : string.Empty;
                    var icon = item.TryGetProperty("icon_url", out var icEl) ? icEl.GetString() : null;
                    if (!string.IsNullOrWhiteSpace(id) && !string.IsNullOrWhiteSpace(name))
                    {
                        guilds.Add(new DiscordGuildInfo(id, name, icon));
                    }
                }
            }

            var filtered = FilterAndRankGuilds(guilds, query);
            return (true, filtered, null);
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return (false, Array.Empty<DiscordGuildInfo>(), ex.Message);
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public async Task<(bool Ok, IReadOnlyList<DiscordChannelInfo> Channels, string? Error)> GetChannelsAsync(
        string guildId,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(guildId))
        {
            return (false, Array.Empty<DiscordChannelInfo>(), "Guild ID kosong.");
        }

        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: false, ct);
            var resp = await SendRpcCommandLockedAsync("GET_CHANNELS", new { guild_id = guildId.Trim() }, ct);
            if (!TryGetData(resp, out var data, out var err))
            {
                _lastError = err;
                return (false, Array.Empty<DiscordChannelInfo>(), err);
            }

            var channels = new List<DiscordChannelInfo>();
            if (data.TryGetProperty("channels", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in arr.EnumerateArray())
                {
                    var id = item.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? string.Empty : string.Empty;
                    var name = item.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? string.Empty : string.Empty;
                    var type = item.TryGetProperty("type", out var tEl) && tEl.TryGetInt32(out var tv) ? tv : 0;
                    // Discord channel types: 2 = GUILD_VOICE, 13 = GUILD_STAGE_VOICE, 0 = GUILD_TEXT
                    bool isVoice = type == 2 || type == 13;
                    if (!string.IsNullOrWhiteSpace(id) && !string.IsNullOrWhiteSpace(name) && (isVoice || type == 0))
                    {
                        channels.Add(new DiscordChannelInfo(id, name, type, isVoice));
                    }
                }
            }

            // Voice channels first for 1-tap voice control, then alphabetical
            var ordered = channels
                .OrderByDescending(c => c.IsVoice)
                .ThenBy(c => c.Name, StringComparer.OrdinalIgnoreCase)
                .ToList();
            return (true, ordered, null);
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return (false, Array.Empty<DiscordChannelInfo>(), ex.Message);
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public async Task<DiscordVoiceActionResult> SelectVoiceChannelAsync(
        string? channelId,
        string? guildQuery = null,
        string? channelQuery = null,
        bool disconnect = false,
        CancellationToken ct = default)
    {
        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: false, ct);

            if (disconnect || (string.IsNullOrWhiteSpace(channelId) && string.IsNullOrWhiteSpace(channelQuery)))
            {
                var leaveResp = await SendRpcCommandLockedAsync(
                    "SELECT_VOICE_CHANNEL",
                    new { channel_id = (string?)null, force = true },
                    ct);

                if (!TryGetData(leaveResp, out _, out var err))
                {
                    _lastError = err;
                    return new DiscordVoiceActionResult(false, "leave", null, null, null, err ?? "Gagal keluar voice.");
                }

                _currentVoiceChannelId = null;
                _currentVoiceChannelName = null;
                return new DiscordVoiceActionResult(true, "leave", null, null, null, "Berhasil keluar dari voice channel Discord.");
            }

            string? resolvedGuildName = null;
            string? resolvedChannelId = channelId?.Trim();
            string? resolvedChannelName = channelQuery?.Trim();

            // Voice-assistant friendly fuzzy resolution: guildQuery + channelQuery -> real channel ID
            if (string.IsNullOrWhiteSpace(resolvedChannelId))
            {
                var guildsResp = await SendRpcCommandLockedAsync("GET_GUILDS", new { }, ct);
                if (!TryGetData(guildsResp, out var guildsData, out var gErr))
                {
                    return new DiscordVoiceActionResult(false, "join", null, null, null, gErr ?? "Gagal membaca daftar server Discord.");
                }

                var guilds = new List<DiscordGuildInfo>();
                if (guildsData.TryGetProperty("guilds", out var gArr) && gArr.ValueKind == JsonValueKind.Array)
                {
                    foreach (var g in gArr.EnumerateArray())
                    {
                        var id = g.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "";
                        var name = g.TryGetProperty("name", out var nEl) ? nEl.GetString() ?? "" : "";
                        if (!string.IsNullOrWhiteSpace(id) && !string.IsNullOrWhiteSpace(name))
                        {
                            guilds.Add(new DiscordGuildInfo(id, name, null));
                        }
                    }
                }

                var candidateGuilds = string.IsNullOrWhiteSpace(guildQuery)
                    ? guilds
                    : FilterAndRankGuilds(guilds, guildQuery).ToList();

                if (candidateGuilds.Count == 0)
                {
                    return new DiscordVoiceActionResult(false, "join", guildQuery, null, channelQuery,
                        $"Server Discord '{guildQuery}' tidak ditemukan.");
                }

                DiscordChannelInfo? matchedChannel = null;
                foreach (var guild in candidateGuilds.Take(3))
                {
                    var chResp = await SendRpcCommandLockedAsync("GET_CHANNELS", new { guild_id = guild.Id }, ct);
                    if (!TryGetData(chResp, out var chData, out _)) continue;
                    var voiceChannels = new List<DiscordChannelInfo>();
                    if (chData.TryGetProperty("channels", out var cArr) && cArr.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var c in cArr.EnumerateArray())
                        {
                            var cid = c.TryGetProperty("id", out var cidEl) ? cidEl.GetString() ?? "" : "";
                            var cname = c.TryGetProperty("name", out var cnEl) ? cnEl.GetString() ?? "" : "";
                            var ctype = c.TryGetProperty("type", out var ctEl) && ctEl.TryGetInt32(out var tv) ? tv : 0;
                            if ((ctype == 2 || ctype == 13) && !string.IsNullOrWhiteSpace(cid))
                            {
                                voiceChannels.Add(new DiscordChannelInfo(cid, cname, ctype, true));
                            }
                        }
                    }

                    matchedChannel = voiceChannels
                        .Select(c => (Channel: c, Score: FuzzyScore(c.Name, channelQuery ?? string.Empty)))
                        .Where(x => x.Score > 0)
                        .OrderByDescending(x => x.Score)
                        .Select(x => x.Channel)
                        .FirstOrDefault();

                    if (matchedChannel is not null)
                    {
                        resolvedGuildName = guild.Name;
                        resolvedChannelId = matchedChannel.Id;
                        resolvedChannelName = matchedChannel.Name;
                        break;
                    }
                }

                if (string.IsNullOrWhiteSpace(resolvedChannelId))
                {
                    return new DiscordVoiceActionResult(false, "join", candidateGuilds[0].Name, null, channelQuery,
                        $"Voice channel '{channelQuery}' tidak ditemukan.");
                }
            }

            var joinResp = await SendRpcCommandLockedAsync(
                "SELECT_VOICE_CHANNEL",
                new { channel_id = resolvedChannelId, force = true },
                ct);

            if (!TryGetData(joinResp, out var joinData, out var jErr))
            {
                _lastError = jErr;
                return new DiscordVoiceActionResult(false, "join", resolvedGuildName, resolvedChannelId, resolvedChannelName,
                    jErr ?? "Gagal masuk voice channel.");
            }

            if (joinData.TryGetProperty("name", out var nameEl) && !string.IsNullOrWhiteSpace(nameEl.GetString()))
            {
                resolvedChannelName = nameEl.GetString();
            }

            _currentVoiceChannelId = resolvedChannelId;
            _currentVoiceChannelName = resolvedChannelName;
            return new DiscordVoiceActionResult(
                Ok: true,
                Action: "join",
                GuildName: resolvedGuildName,
                ChannelId: resolvedChannelId,
                ChannelName: resolvedChannelName,
                Message: resolvedGuildName is not null
                    ? $"Masuk voice {resolvedChannelName} di {resolvedGuildName}."
                    : $"Masuk voice {resolvedChannelName ?? resolvedChannelId}.");
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return new DiscordVoiceActionResult(false, disconnect ? "leave" : "join", null, channelId, null, ex.Message);
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public async Task<DiscordVoiceSettingsResult> GetVoiceSettingsAsync(CancellationToken ct = default)
    {
        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: false, ct);
            var resp = await SendRpcCommandLockedAsync("GET_VOICE_SETTINGS", new { }, ct);
            if (!TryGetData(resp, out var data, out var err))
            {
                _lastError = err;
                return new DiscordVoiceSettingsResult(false, false, false, err ?? "Gagal membaca status voice Discord.");
            }
            bool mute = data.TryGetProperty("mute", out var mEl) && mEl.ValueKind == JsonValueKind.True;
            bool deaf = data.TryGetProperty("deaf", out var dEl) && dEl.ValueKind == JsonValueKind.True;
            return new DiscordVoiceSettingsResult(true, mute, deaf, "OK");
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return new DiscordVoiceSettingsResult(false, false, false, ex.Message);
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public async Task<DiscordVoiceSettingsResult> SetVoiceSettingsAsync(
        bool? mute = null,
        bool? deaf = null,
        CancellationToken ct = default)
    {
        await _ipcLock.WaitAsync(ct);
        try
        {
            await EnsureConnectedAndAuthenticatedLockedAsync(allowInteractiveAuthorize: false, ct);
            var args = new Dictionary<string, object>();
            if (mute.HasValue) args["mute"] = mute.Value;
            if (deaf.HasValue) args["deaf"] = deaf.Value;

            var resp = await SendRpcCommandLockedAsync("SET_VOICE_SETTINGS", args, ct);
            if (!TryGetData(resp, out var data, out var err))
            {
                _lastError = err;
                return new DiscordVoiceSettingsResult(false, mute ?? false, deaf ?? false, err ?? "Gagal mengubah voice settings Discord.");
            }
            bool resMute = data.TryGetProperty("mute", out var mEl) && mEl.ValueKind == JsonValueKind.True;
            bool resDeaf = data.TryGetProperty("deaf", out var dEl) && dEl.ValueKind == JsonValueKind.True;
            return new DiscordVoiceSettingsResult(true, resMute, resDeaf, "Voice settings Discord diperbarui.");
        }
        catch (Exception ex)
        {
            _lastError = ex.Message;
            DisconnectPipe();
            return new DiscordVoiceSettingsResult(false, mute ?? false, deaf ?? false, ex.Message);
        }
        finally
        {
            _ipcLock.Release();
        }
    }

    public static IReadOnlyList<DiscordGuildInfo> FilterAndRankGuilds(
        IEnumerable<DiscordGuildInfo> guilds,
        string? query)
    {
        if (string.IsNullOrWhiteSpace(query))
        {
            return guilds.OrderBy(g => g.Name, StringComparer.OrdinalIgnoreCase).ToList();
        }

        return guilds
            .Select(g => (Guild: g, Score: FuzzyScore(g.Name, query)))
            .Where(x => x.Score > 0)
            .OrderByDescending(x => x.Score)
            .ThenBy(x => x.Guild.Name, StringComparer.OrdinalIgnoreCase)
            .Select(x => x.Guild)
            .ToList();
    }

    /// <summary>
    /// Fast, zero-dependency fuzzy scorer supporting exact, prefix, substring, word-initials, and ordered subsequence.
    /// </summary>
    public static int FuzzyScore(string candidate, string query)
    {
        if (string.IsNullOrWhiteSpace(candidate)) return 0;
        var q = query.Trim().ToLowerInvariant();
        if (q.Length == 0) return 1;

        var c = candidate.Trim().ToLowerInvariant();
        if (c == q) return 1000;
        if (c.StartsWith(q, StringComparison.Ordinal)) return 800 - (c.Length - q.Length);
        var idx = c.IndexOf(q, StringComparison.Ordinal);
        if (idx >= 0) return 600 - idx * 2;

        // Ordered subsequence match (e.g. "mbs" matches "Mabar Squad")
        int qi = 0;
        int consecutive = 0;
        int bonus = 0;
        for (int ci = 0; ci < c.Length && qi < q.Length; ci++)
        {
            if (c[ci] == q[qi])
            {
                qi++;
                consecutive++;
                bonus += consecutive * 10;
                if (ci == 0 || c[ci - 1] == ' ' || c[ci - 1] == '-' || c[ci - 1] == '_')
                {
                    bonus += 25;
                }
            }
            else
            {
                consecutive = 0;
            }
        }

        return qi == q.Length ? 150 + bonus : 0;
    }

    /// <summary>
    /// Encodes a Discord Local IPC binary frame: [int32 LE opcode][int32 LE length][UTF-8 JSON].
    /// </summary>
    public static byte[] EncodeIpcFrame(int opcode, string jsonPayload)
    {
        var payloadBytes = Encoding.UTF8.GetBytes(jsonPayload);
        var frame = new byte[8 + payloadBytes.Length];
        BinaryPrimitives.WriteInt32LittleEndian(frame.AsSpan(0, 4), opcode);
        BinaryPrimitives.WriteInt32LittleEndian(frame.AsSpan(4, 4), payloadBytes.Length);
        Buffer.BlockCopy(payloadBytes, 0, frame, 8, payloadBytes.Length);
        return frame;
    }

    private async Task EnsureConnectedAndAuthenticatedLockedAsync(bool allowInteractiveAuthorize, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(_config.ClientId))
        {
            throw new InvalidOperationException("Discord Client ID belum dikonfigurasi. Buka menu Discord di tab Deck untuk setup OAuth2.");
        }

        if (_pipe is null || !_pipe.IsConnected)
        {
            DisconnectPipe();
            NamedPipeClientStream? connected = null;
            for (int i = 0; i < 10; i++)
            {
                var candidate = new NamedPipeClientStream(".", $"discord-ipc-{i}", PipeDirection.InOut, PipeOptions.Asynchronous);
                try
                {
                    using var connectCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    connectCts.CancelAfter(600);
                    await candidate.ConnectAsync(connectCts.Token);
                    connected = candidate;
                    break;
                }
                catch
                {
                    candidate.Dispose();
                }
            }

            if (connected is null)
            {
                throw new InvalidOperationException("Aplikasi Discord Desktop belum berjalan di PC (pipe discord-ipc-0 tidak ditemukan).");
            }

            _pipe = connected;
            var handshakeJson = JsonSerializer.Serialize(new { v = 1, client_id = _config.ClientId });
            await WriteIpcFrameLockedAsync(OpHandshake, handshakeJson, ct);
            var (_, readyJson) = await ReadIpcFrameLockedAsync(ct);
            using var readyDoc = JsonDocument.Parse(readyJson);
            if (readyDoc.RootElement.TryGetProperty("evt", out var evtEl) &&
                string.Equals(evtEl.GetString(), "ERROR", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("Handshake Discord IPC ditolak (cek Client ID).");
            }
            _authenticated = false;
        }

        if (_authenticated) return;

        // 1. Try existing DPAPI access token first
        if (!string.IsNullOrWhiteSpace(_config.AccessToken))
        {
            var authResp = await SendRpcCommandLockedAsync("AUTHENTICATE", new { access_token = _config.AccessToken }, ct);
            if (TryGetData(authResp, out _, out _))
            {
                _authenticated = true;
                _lastError = null;
                return;
            }

            // Try refresh token if available
            if (!string.IsNullOrWhiteSpace(_config.RefreshToken) && !string.IsNullOrWhiteSpace(_config.ClientSecret))
            {
                if (await TryExchangeTokenAsync("refresh_token", _config.RefreshToken, ct))
                {
                    var retryResp = await SendRpcCommandLockedAsync("AUTHENTICATE", new { access_token = _config.AccessToken }, ct);
                    if (TryGetData(retryResp, out _, out _))
                    {
                        _authenticated = true;
                        _lastError = null;
                        return;
                    }
                }
            }
        }

        if (!allowInteractiveAuthorize)
        {
            throw new InvalidOperationException("Discord belum terautentikasi. Tap 'Hubungkan / Authorize' di menu Discord terlebih dahulu.");
        }

        // 2. Official Discord in-app OAuth2 AUTHORIZE consent modal
        var authorizeResp = await SendRpcCommandLockedAsync(
            "AUTHORIZE",
            new
            {
                client_id = _config.ClientId,
                scopes = new[] { "rpc", "rpc.voice.read", "rpc.voice.write" }
            },
            ct,
            timeoutSeconds: 45);

        if (!TryGetData(authorizeResp, out var authData, out var authErr) ||
            !authData.TryGetProperty("code", out var codeEl) ||
            string.IsNullOrWhiteSpace(codeEl.GetString()))
        {
            throw new InvalidOperationException(authErr ?? "Otorisasi Discord dibatalkan atau gagal.");
        }

        var code = codeEl.GetString()!;
        if (string.IsNullOrWhiteSpace(_config.ClientSecret))
        {
            throw new InvalidOperationException("Kode OAuth2 diterima, tapi Client Secret belum diisi untuk menukar access token.");
        }

        var exchanged = await TryExchangeTokenAsync("authorization_code", code, ct);
        if (!exchanged)
        {
            throw new InvalidOperationException("Gagal menukar kode OAuth2 Discord menjadi access token (cek Client Secret & Redirect URI).");
        }

        var finalAuth = await SendRpcCommandLockedAsync("AUTHENTICATE", new { access_token = _config.AccessToken }, ct);
        if (!TryGetData(finalAuth, out _, out var finalErr))
        {
            throw new InvalidOperationException(finalErr ?? "AUTHENTICATE Discord IPC gagal.");
        }

        _authenticated = true;
        _lastError = null;
    }

    private async Task<bool> TryExchangeTokenAsync(string grantType, string codeOrRefresh, CancellationToken ct)
    {
        try
        {
            var form = new Dictionary<string, string>
            {
                ["client_id"] = _config.ClientId,
                ["client_secret"] = _config.ClientSecret,
                ["grant_type"] = grantType,
                ["redirect_uri"] = string.IsNullOrWhiteSpace(_config.RedirectUri) ? "http://127.0.0.1" : _config.RedirectUri
            };
            if (grantType == "authorization_code") form["code"] = codeOrRefresh;
            else form["refresh_token"] = codeOrRefresh;

            using var req = new HttpRequestMessage(HttpMethod.Post, "https://discord.com/api/oauth2/token")
            {
                Content = new FormUrlEncodedContent(form)
            };
            using var resp = await SharedHttp.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return false;

            var body = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(body);
            var token = doc.RootElement.TryGetProperty("access_token", out var atEl) ? atEl.GetString() : null;
            if (string.IsNullOrWhiteSpace(token)) return false;

            _config.AccessToken = token;
            if (doc.RootElement.TryGetProperty("refresh_token", out var rtEl) && !string.IsNullOrWhiteSpace(rtEl.GetString()))
            {
                _config.RefreshToken = rtEl.GetString()!;
            }
            if (doc.RootElement.TryGetProperty("expires_in", out var expEl) && expEl.TryGetInt32(out var secs))
            {
                _config.ExpiresAtUtc = DateTimeOffset.UtcNow.AddSeconds(secs);
            }
            PersistConfigToDisk();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private async Task<JsonElement> SendRpcCommandLockedAsync(
        string cmd,
        object args,
        CancellationToken ct,
        int timeoutSeconds = 8)
    {
        var nonce = Guid.NewGuid().ToString("N");
        var payload = JsonSerializer.Serialize(new { cmd, args, nonce });
        await WriteIpcFrameLockedAsync(OpFrame, payload, ct);

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        while (!timeoutCts.IsCancellationRequested)
        {
            var (op, json) = await ReadIpcFrameLockedAsync(timeoutCts.Token);
            if (op == OpPing)
            {
                await WriteIpcFrameLockedAsync(OpPong, json, timeoutCts.Token);
                continue;
            }
            if (op == OpClose)
            {
                DisconnectPipe();
                throw new InvalidOperationException("Koneksi Discord IPC ditutup oleh Discord.");
            }

            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("nonce", out var nEl) &&
                string.Equals(nEl.GetString(), nonce, StringComparison.Ordinal))
            {
                return doc.RootElement.Clone();
            }
        }

        throw new TimeoutException($"Timeout menunggu respons Discord IPC untuk {cmd}.");
    }

    private async Task WriteIpcFrameLockedAsync(int opcode, string json, CancellationToken ct)
    {
        if (_pipe is null || !_pipe.IsConnected)
        {
            throw new InvalidOperationException("Pipe Discord IPC tidak terhubung.");
        }
        var frame = EncodeIpcFrame(opcode, json);
        await _pipe.WriteAsync(frame, ct);
        await _pipe.FlushAsync(ct);
    }

    private async Task<(int Opcode, string Json)> ReadIpcFrameLockedAsync(CancellationToken ct)
    {
        if (_pipe is null || !_pipe.IsConnected)
        {
            throw new InvalidOperationException("Pipe Discord IPC terputus.");
        }

        var header = new byte[8];
        await ReadExactAsync(_pipe, header, 8, ct);
        var op = BinaryPrimitives.ReadInt32LittleEndian(header.AsSpan(0, 4));
        var len = BinaryPrimitives.ReadInt32LittleEndian(header.AsSpan(4, 4));
        if (len < 0 || len > 4 * 1024 * 1024)
        {
            throw new InvalidDataException($"Frame Discord IPC tidak valid (length={len}).");
        }

        var payload = new byte[len];
        if (len > 0)
        {
            await ReadExactAsync(_pipe, payload, len, ct);
        }
        return (op, Encoding.UTF8.GetString(payload));
    }

    private static async Task ReadExactAsync(Stream stream, byte[] buffer, int count, CancellationToken ct)
    {
        int readTotal = 0;
        while (readTotal < count)
        {
            int n = await stream.ReadAsync(buffer.AsMemory(readTotal, count - readTotal), ct);
            if (n == 0) throw new EndOfStreamException("Pipe Discord IPC ditutup.");
            readTotal += n;
        }
    }

    private static bool TryGetData(JsonElement response, out JsonElement data, out string? error)
    {
        data = default;
        error = null;

        if (response.TryGetProperty("evt", out var evtEl) &&
            string.Equals(evtEl.GetString(), "ERROR", StringComparison.OrdinalIgnoreCase))
        {
            if (response.TryGetProperty("data", out var errData) &&
                errData.TryGetProperty("message", out var msgEl))
            {
                error = msgEl.GetString();
            }
            error ??= "Discord IPC mengembalikan error.";
            return false;
        }

        if (response.TryGetProperty("data", out data))
        {
            return true;
        }

        return true;
    }

    private static string? MaskClientId(string? id)
    {
        if (string.IsNullOrWhiteSpace(id)) return null;
        var t = id.Trim();
        return t.Length <= 8 ? t : $"{t[..4]}...{t[^4..]}";
    }

    private void DisconnectPipe()
    {
        _authenticated = false;
        var p = _pipe;
        _pipe = null;
        if (p is not null)
        {
            try { p.Dispose(); } catch { }
        }
    }

    private void LoadConfigFromDisk()
    {
        if (!File.Exists(_storePath)) return;
        try
        {
            var encrypted = File.ReadAllBytes(_storePath);
            var plain = ProtectedData.Unprotect(encrypted, DpapiEntropy, DataProtectionScope.CurrentUser);
            var parsed = JsonSerializer.Deserialize<StoredDiscordConfig>(plain);
            Array.Clear(plain, 0, plain.Length);
            if (parsed is not null) _config = parsed;
        }
        catch
        {
            _config = new StoredDiscordConfig();
        }
    }

    private void PersistConfigToDisk()
    {
        var dir = Path.GetDirectoryName(_storePath);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
        var plain = JsonSerializer.SerializeToUtf8Bytes(_config);
        var encrypted = ProtectedData.Protect(plain, DpapiEntropy, DataProtectionScope.CurrentUser);
        Array.Clear(plain, 0, plain.Length);

        var tmp = _storePath + ".tmp";
        File.WriteAllBytes(tmp, encrypted);
        File.Move(tmp, _storePath, overwrite: true);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        DisconnectPipe();
        _ipcLock.Dispose();
    }

    private sealed class StoredDiscordConfig
    {
        public string ClientId { get; set; } = string.Empty;
        public string ClientSecret { get; set; } = string.Empty;
        public string AccessToken { get; set; } = string.Empty;
        public string RefreshToken { get; set; } = string.Empty;
        public string RedirectUri { get; set; } = "http://127.0.0.1";
        public DateTimeOffset? ExpiresAtUtc { get; set; }
    }
}
