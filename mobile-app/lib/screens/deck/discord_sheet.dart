import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/deck_service.dart';

Future<void> showDiscordControlSheet(
  BuildContext context,
  DeckService deckService, {
  String? initialGuildQuery,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.88,
      child: _DiscordSheetBody(
        deckService: deckService,
        initialGuildQuery: initialGuildQuery,
      ),
    ),
  );
}

class _DiscordSheetBody extends StatefulWidget {
  final DeckService deckService;
  final String? initialGuildQuery;

  const _DiscordSheetBody({
    required this.deckService,
    this.initialGuildQuery,
  });

  @override
  State<_DiscordSheetBody> createState() => _DiscordSheetBodyState();
}

class _DiscordSheetBodyState extends State<_DiscordSheetBody> {
  static const _prefPinnedGuildsKey = 'coredeck_discord_pinned_guilds_v1';

  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _clientIdCtrl = TextEditingController();
  final TextEditingController _clientSecretCtrl = TextEditingController();
  final TextEditingController _redirectUriCtrl = TextEditingController(text: 'http://127.0.0.1');

  DiscordStatusModel? _status;
  List<DiscordGuildModel> _guilds = const [];
  Set<String> _pinnedGuildIds = <String>{};
  DiscordGuildModel? _selectedGuild;
  List<DiscordChannelModel> _channels = const [];
  bool _voiceMuted = false;
  bool _voiceDeafened = false;

  bool _loading = true;
  bool _loadingChannels = false;
  bool _busyAction = false;
  bool _showSetup = false;
  bool _showGuide = false;
  String? _error;
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    if (widget.initialGuildQuery != null && widget.initialGuildQuery!.trim().isNotEmpty) {
      _searchCtrl.text = widget.initialGuildQuery!.trim();
    }
    _loadPinnedGuilds();
    _refreshAll();
  }

  Future<void> _loadPinnedGuilds() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(_prefPinnedGuildsKey) ?? const [];
    if (mounted) {
      setState(() => _pinnedGuildIds = saved.toSet());
    }
  }

  Future<void> _togglePinGuild(String guildId) async {
    HapticFeedback.selectionClick();
    final next = Set<String>.from(_pinnedGuildIds);
    if (next.contains(guildId)) {
      next.remove(guildId);
    } else {
      next.add(guildId);
    }
    setState(() => _pinnedGuildIds = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefPinnedGuildsKey, next.toList());
  }

  Future<void> _refreshVoiceSettings() async {
    try {
      final vs = await widget.deckService.getDiscordVoiceSettings();
      if (mounted && vs.ok) {
        setState(() {
          _voiceMuted = vs.mute;
          _voiceDeafened = vs.deaf;
        });
      }
    } catch (_) {}
  }

  Future<void> _toggleDiscordMute() async {
    if (_busyAction) return;
    HapticFeedback.selectionClick();
    setState(() => _busyAction = true);
    try {
      final res = await widget.deckService.setDiscordVoiceSettings(mute: !_voiceMuted);
      if (mounted) {
        setState(() {
          _busyAction = false;
          if (res.ok) {
            _voiceMuted = res.mute;
            _voiceDeafened = res.deaf;
          }
        });
        _snack(res.ok ? (_voiceMuted ? 'Discord Mic Mute' : 'Discord Mic Aktif') : res.message);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busyAction = false);
        _snack('Gagal ubah mute Discord: $e');
      }
    }
  }

  Future<void> _toggleDiscordDeafen() async {
    if (_busyAction) return;
    HapticFeedback.selectionClick();
    setState(() => _busyAction = true);
    try {
      final res = await widget.deckService.setDiscordVoiceSettings(deaf: !_voiceDeafened);
      if (mounted) {
        setState(() {
          _busyAction = false;
          if (res.ok) {
            _voiceMuted = res.mute;
            _voiceDeafened = res.deaf;
          }
        });
        _snack(res.ok ? (_voiceDeafened ? 'Discord Deafen Aktif' : 'Discord Deafen Mati') : res.message);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busyAction = false);
        _snack('Gagal ubah deafen Discord: $e');
      }
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _clientIdCtrl.dispose();
    _clientSecretCtrl.dispose();
    _redirectUriCtrl.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1800)),
    );
  }

  Future<void> _refreshAll() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final st = await widget.deckService.getDiscordStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
        if (!st.configured) _showSetup = true;
      });

      if (st.configured && st.pipeAvailable && (st.authenticated || st.hasAccessToken)) {
        await Future.wait([
          _fetchGuilds(_searchCtrl.text),
          _refreshVoiceSettings(),
        ]);
      } else {
        setState(() {
          _guilds = const [];
          _loading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _fetchGuilds(String query) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final guilds = await widget.deckService.listDiscordGuilds(query: query);
      if (!mounted) return;
      setState(() {
        _guilds = guilds;
        _loading = false;
      });
      if (guilds.length == 1 && _selectedGuild == null) {
        _selectGuild(guilds.first);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _selectGuild(DiscordGuildModel guild) async {
    HapticFeedback.selectionClick();
    setState(() {
      _selectedGuild = guild;
      _loadingChannels = true;
      _channels = const [];
    });
    try {
      final ch = await widget.deckService.listDiscordChannels(guild.id);
      if (!mounted) return;
      setState(() {
        _channels = ch;
        _loadingChannels = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingChannels = false);
      _snack('Gagal memuat channel: $e');
    }
  }

  Future<void> _joinVoice(DiscordChannelModel channel) async {
    if (_busyAction) return;
    HapticFeedback.mediumImpact();
    setState(() => _busyAction = true);
    try {
      final res = await widget.deckService.selectDiscordVoice(
        channelId: channel.id,
        channelQuery: channel.name,
      );
      if (!mounted) return;
      setState(() => _busyAction = false);
      _snack(res.message);
      final st = await widget.deckService.getDiscordStatus();
      if (mounted) setState(() => _status = st);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyAction = false);
      _snack('Gagal masuk voice: $e');
    }
  }

  Future<void> _leaveVoice() async {
    if (_busyAction) return;
    HapticFeedback.mediumImpact();
    setState(() => _busyAction = true);
    try {
      final res = await widget.deckService.selectDiscordVoice(disconnect: true);
      if (!mounted) return;
      setState(() => _busyAction = false);
      _snack(res.message);
      final st = await widget.deckService.getDiscordStatus();
      if (mounted) setState(() => _status = st);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyAction = false);
      _snack('Gagal keluar voice: $e');
    }
  }

  Future<void> _saveAndAuthorize() async {
    final cid = _clientIdCtrl.text.trim();
    if (cid.isEmpty && _status?.configured != true) {
      _snack('Isi Discord Client ID terlebih dahulu.');
      return;
    }
    setState(() {
      _busyAction = true;
      _error = null;
    });
    try {
      if (cid.isNotEmpty) {
        await widget.deckService.saveDiscordConfig(
          clientId: cid,
          clientSecret: _clientSecretCtrl.text.trim(),
          redirectUri: _redirectUriCtrl.text.trim(),
        );
      }
      final authStatus = await widget.deckService.authorizeDiscord();
      if (!mounted) return;
      setState(() {
        _status = authStatus;
        _busyAction = false;
        if (authStatus.authenticated) _showSetup = false;
      });
      if (authStatus.authenticated) {
        _snack('Discord IPC terhubung & terautentikasi!');
        await _fetchGuilds(_searchCtrl.text);
      } else {
        _snack(authStatus.lastError ?? 'Konfirmasi OAuth2 di aplikasi Discord PC.');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyAction = false;
        _error = e.toString();
      });
    }
  }

  Widget _buildGuideCard(ThemeData theme, Color accent) {
    final muted = theme.colorScheme.secondary;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Card(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: _showGuide ? accent.withValues(alpha: 0.45) : theme.dividerColor,
          ),
        ),
        child: Column(
          children: [
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(() => _showGuide = !_showGuide),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                child: Row(
                  children: [
                    Icon(Icons.menu_book_rounded, size: 18, color: accent),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Panduan Setup Discord IPC',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ),
                    AnimatedRotation(
                      turns: _showGuide ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      child: Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: muted),
                    ),
                  ],
                ),
              ),
            ),
            if (_showGuide) ...[
              Divider(height: 1, color: theme.dividerColor),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Apa itu Discord IPC?',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Discord IPC adalah koneksi lokal langsung ke aplikasi Discord desktop di PC kamu. Kamu tidak perlu login ulang akun Discord di CoreDeck — semua perintah berjalan lokal dan aman di PC sendiri.',
                      style: TextStyle(fontSize: 12, color: muted, height: 1.4),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Langkah Setup:',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    const _GuideStepRow(
                      step: '1',
                      text:
                          'Buka Discord Developer Portal (discord.com/developers/applications) di browser PC, lalu klik New Application dan beri nama (misalnya CoreDeck).',
                    ),
                    const _GuideStepRow(
                      step: '2',
                      text:
                          'Masuk ke menu OAuth2 di sisi kiri, lalu salin Client ID dan Client Secret (klik Reset Secret jika secret belum tampil).',
                    ),
                    const _GuideStepRow(
                      step: '3',
                      text:
                          'Pada bagian Redirects, tambahkan URL http://127.0.0.1 lalu klik Save Changes.',
                    ),
                    const _GuideStepRow(
                      step: '4',
                      text:
                          'Masukkan Client ID & Client Secret di form Setup CoreDeck ini, lalu tap Simpan & Authorize.',
                    ),
                    const _GuideStepRow(
                      step: '5',
                      text:
                          'Pastikan aplikasi Discord Desktop sudah terbuka di PC, lalu klik Authorize pada pop-up izin yang muncul di Discord.',
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final errorColor = theme.colorScheme.error;
    final st = _status;
    final voiceChannels = _channels.where((c) => c.isVoice).toList();
    final textChannels = _channels.where((c) => !c.isVoice).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: const Color(0xFF5865F2).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: const Icon(Icons.headset_mic_rounded, size: 18, color: Color(0xFF818CF8)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Discord Local IPC',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    Text(
                      st == null
                          ? 'Memeriksa koneksi Discord di PC...'
                          : (st.authenticated
                              ? 'Terhubung lokal ke Discord PC'
                              : (st.pipeAvailable
                                  ? (st.configured
                                      ? 'Perlu konfirmasi izin di Discord PC'
                                      : 'Setup OAuth2 dibutuhkan')
                                  : 'Discord Desktop belum terbuka di PC')),
                      style: TextStyle(fontSize: 11, color: theme.colorScheme.secondary),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Panduan Setup',
                onPressed: () => setState(() => _showGuide = !_showGuide),
                icon: Icon(
                  Icons.help_outline_rounded,
                  size: 20,
                  color: _showGuide ? accent : null,
                ),
              ),
              IconButton(
                tooltip: 'Setup OAuth2 IPC',
                onPressed: () => setState(() => _showSetup = !_showSetup),
                icon: Icon(
                  Icons.tune_rounded,
                  size: 19,
                  color: _showSetup ? accent : null,
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _refreshAll,
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
              IconButton(
                tooltip: 'Tutup',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: theme.dividerColor),

        // Active Voice Banner + 1-Tap Disconnect
        if (st?.currentVoiceChannelId != null)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: accent.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: [
                Icon(Icons.volume_up_rounded, size: 18, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Voice aktif: ${st!.currentVoiceChannelName ?? st.currentVoiceChannelId}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: accent),
                  ),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: errorColor,
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: _busyAction ? null : _leaveVoice,
                  icon: const Icon(Icons.call_end_rounded, size: 16),
                  label: const Text('Keluar', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),

        // Collapsible Step-by-Step Guide Card
        _buildGuideCard(theme, accent),

        // Collapsible OAuth2 Setup Card (DPAPI encrypted on PC)
        if (_showSetup)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Setup Discord OAuth2 (Aman di PC)',
                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                        if (st?.configured == true)
                          Text(
                            'ID: ${st!.clientIdMasked}',
                            style: TextStyle(fontSize: 11, color: accent),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Salin Client ID & Client Secret dari Discord Developer Portal dengan Redirect URI http://127.0.0.1. Kredensial disimpan terenkripsi di PC kamu.',
                      style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary, height: 1.35),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _clientIdCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Discord Client ID',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _clientSecretCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'Discord Client Secret',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _redirectUriCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Redirect URI',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _busyAction ? null : _saveAndAuthorize,
                            icon: _busyAction
                                ? SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: theme.colorScheme.onPrimary,
                                    ),
                                  )
                                : const Icon(Icons.verified_user_outlined, size: 17),
                            label: const Text('Simpan & Authorize'),
                          ),
                        ),
                        if (st?.configured == true) ...[
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: _busyAction
                                ? null
                                : () async {
                                    await widget.deckService.clearDiscordConfig();
                                    await _refreshAll();
                                  },
                            child: const Text('Reset'),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),

        // Voice Controls (Mute / Deafen / Leave)
        if (st?.authenticated == true)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _voiceMuted ? errorColor : theme.colorScheme.onSurface,
                      side: BorderSide(
                        color: _voiceMuted ? errorColor.withValues(alpha: 0.55) : theme.dividerColor,
                      ),
                      backgroundColor: _voiceMuted ? errorColor.withValues(alpha: 0.12) : null,
                      padding: const EdgeInsets.symmetric(vertical: 9),
                    ),
                    onPressed: _busyAction ? null : _toggleDiscordMute,
                    icon: Icon(
                      _voiceMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                      size: 16,
                    ),
                    label: Text(
                      _voiceMuted ? 'Muted' : 'Mute',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _voiceDeafened ? errorColor : theme.colorScheme.onSurface,
                      side: BorderSide(
                        color: _voiceDeafened ? errorColor.withValues(alpha: 0.55) : theme.dividerColor,
                      ),
                      backgroundColor: _voiceDeafened ? errorColor.withValues(alpha: 0.12) : null,
                      padding: const EdgeInsets.symmetric(vertical: 9),
                    ),
                    onPressed: _busyAction ? null : _toggleDiscordDeafen,
                    icon: Icon(
                      _voiceDeafened ? Icons.headset_off_rounded : Icons.headphones_rounded,
                      size: 16,
                    ),
                    label: Text(
                      _voiceDeafened ? 'Deafened' : 'Deafen',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
          ),

        // Fuzzy Server Search Bar
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  decoration: InputDecoration(
                    hintText: 'Cari server Discord...',
                    prefixIcon: const Icon(Icons.search_rounded, size: 19),
                    isDense: true,
                    suffixIcon: _searchCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear_rounded, size: 17),
                            onPressed: () {
                              _searchCtrl.clear();
                              _fetchGuilds('');
                            },
                          )
                        : null,
                  ),
                  onChanged: (val) {
                    _searchDebounce?.cancel();
                    _searchDebounce = Timer(const Duration(milliseconds: 220), () {
                      if (mounted) _fetchGuilds(val);
                    });
                  },
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: errorColor,
                  side: BorderSide(color: errorColor.withValues(alpha: 0.45)),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: _busyAction ? null : _leaveVoice,
                icon: const Icon(Icons.call_end_rounded, size: 16),
                label: const Text('Leave', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),

        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.info_outline_rounded, size: 30, color: theme.colorScheme.secondary),
                            const SizedBox(height: 8),
                            Text(
                              _error!,
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                            ),
                            const SizedBox(height: 12),
                            if (st?.configured == true && !st!.authenticated)
                              FilledButton.icon(
                                onPressed: _busyAction ? null : _saveAndAuthorize,
                                icon: const Icon(Icons.link_rounded, size: 17),
                                label: const Text('Authorize di Discord PC'),
                              ),
                          ],
                        ),
                      ),
                    )
                  : _selectedGuild != null
                      ? Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                              child: Row(
                                children: [
                                  InkWell(
                                    borderRadius: BorderRadius.circular(8),
                                    onTap: () => setState(() {
                                      _selectedGuild = null;
                                      _channels = const [];
                                    }),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.arrow_back_rounded, size: 17, color: accent),
                                          const SizedBox(width: 4),
                                          Text(
                                            'Server',
                                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: accent),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      _selectedGuild!.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: _loadingChannels
                                  ? const Center(child: CircularProgressIndicator())
                                  : ListView(
                                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 18),
                                      children: [
                                        Text(
                                          'VOICE CHANNELS (${voiceChannels.length})',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            letterSpacing: 0.6,
                                            color: theme.colorScheme.secondary,
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        if (voiceChannels.isEmpty)
                                          Padding(
                                            padding: const EdgeInsets.symmetric(vertical: 12),
                                            child: Text(
                                              'Tidak ada voice channel di server ini.',
                                              style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                                            ),
                                          )
                                        else
                                          for (final vc in voiceChannels) ...[
                                            Card(
                                              shape: RoundedRectangleBorder(
                                                borderRadius: BorderRadius.circular(11),
                                                side: BorderSide(
                                                  color: st?.currentVoiceChannelId == vc.id
                                                      ? accent
                                                      : theme.dividerColor,
                                                  width: st?.currentVoiceChannelId == vc.id ? 1.4 : 1,
                                                ),
                                              ),
                                              child: ListTile(
                                                dense: true,
                                                leading: Icon(
                                                  Icons.volume_up_rounded,
                                                  size: 19,
                                                  color: st?.currentVoiceChannelId == vc.id
                                                      ? accent
                                                      : theme.colorScheme.secondary,
                                                ),
                                                title: Text(
                                                  vc.name,
                                                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                                ),
                                                trailing: Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                                  decoration: BoxDecoration(
                                                    color: accent.withValues(alpha: 0.14),
                                                    borderRadius: BorderRadius.circular(8),
                                                    border: Border.all(color: accent.withValues(alpha: 0.4)),
                                                  ),
                                                  child: Text(
                                                    st?.currentVoiceChannelId == vc.id ? 'Aktif' : 'Join',
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.w700,
                                                      color: accent,
                                                    ),
                                                  ),
                                                ),
                                                onTap: _busyAction ? null : () => _joinVoice(vc),
                                              ),
                                            ),
                                            const SizedBox(height: 6),
                                          ],
                                        if (textChannels.isNotEmpty) ...[
                                          const SizedBox(height: 10),
                                          Text(
                                            'TEXT CHANNELS (${textChannels.length})',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: 0.6,
                                              color: theme.colorScheme.secondary,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          for (final tc in textChannels)
                                            ListTile(
                                              dense: true,
                                              visualDensity: VisualDensity.compact,
                                              leading: Icon(
                                                Icons.tag_rounded,
                                                size: 16,
                                                color: theme.colorScheme.secondary,
                                              ),
                                              title: Text(
                                                tc.name,
                                                style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                                              ),
                                            ),
                                        ],
                                      ],
                                    ),
                            ),
                          ],
                        )
                      : _guilds.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  st?.configured == true
                                      ? 'Tidak ada server yang cocok. Pastikan Discord Desktop terbuka & sudah di-Authorize.'
                                      : 'Masukkan Discord Client ID & Secret di atas lalu tap Simpan & Authorize.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                                ),
                              ),
                            )
                          : Builder(
                              builder: (_) {
                                final sortedGuilds = List<DiscordGuildModel>.from(_guilds)
                                  ..sort((a, b) {
                                    final ap = _pinnedGuildIds.contains(a.id) ? 0 : 1;
                                    final bp = _pinnedGuildIds.contains(b.id) ? 0 : 1;
                                    if (ap != bp) return ap.compareTo(bp);
                                    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
                                  });
                                return ListView.separated(
                                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 18),
                                  itemCount: sortedGuilds.length,
                                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                                  itemBuilder: (_, idx) {
                                    final g = sortedGuilds[idx];
                                    final pinned = _pinnedGuildIds.contains(g.id);
                                    return Card(
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(11),
                                        side: BorderSide(
                                          color: pinned
                                              ? accent.withValues(alpha: 0.45)
                                              : theme.dividerColor,
                                        ),
                                      ),
                                      child: ListTile(
                                        dense: true,
                                        leading: CircleAvatar(
                                          radius: 16,
                                          backgroundColor: accent.withValues(alpha: 0.14),
                                          child: Text(
                                            g.name.isNotEmpty ? g.name[0].toUpperCase() : 'D',
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w700,
                                              color: accent,
                                            ),
                                          ),
                                        ),
                                        title: Text(
                                          g.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        trailing: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            IconButton(
                                              tooltip: pinned ? 'Lepas Pin' : 'Pin Favorit',
                                              visualDensity: VisualDensity.compact,
                                              onPressed: () => _togglePinGuild(g.id),
                                              icon: Icon(
                                                pinned
                                                    ? Icons.push_pin_rounded
                                                    : Icons.push_pin_outlined,
                                                size: 17,
                                                color: pinned
                                                    ? accent
                                                    : theme.colorScheme.secondary,
                                              ),
                                            ),
                                            Icon(
                                              Icons.chevron_right_rounded,
                                              size: 19,
                                              color: theme.colorScheme.secondary,
                                            ),
                                          ],
                                        ),
                                        onTap: () => _selectGuild(g),
                                      ),
                                    );
                                  },
                                );
                              },
                            ),
        ),
      ],
    );
  }
}

class _GuideStepRow extends StatelessWidget {
  final String step;
  final String text;

  const _GuideStepRow({required this.step, required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 20,
            height: 20,
            margin: const EdgeInsets.only(top: 1),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6),
            ),
            alignment: Alignment.center,
            child: Text(
              step,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: accent,
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.secondary,
                height: 1.38,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
