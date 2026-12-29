import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/connection_manager.dart';
import '../core/deck_service.dart';
import '../core/ui_style_prefs.dart';
import 'glass_dialog.dart';
import 'glass_surface.dart';
import 'tactile_press.dart';

/// Multi-provider AI configuration & live quota/usage card for Nara:
/// - Routing Mode (`Smart Hybrid` or force single provider) + Auto-Fallback toggle
/// - Separate cards for **Gemini**, **Groq**, and **OpenRouter**
/// - Password-masked API key input + Show/Hide + Copy (backed by `FlutterSecureStorage`
///   locally on device in addition to PC DPAPI)
/// - Model selector dropdown per provider
/// - Live `Test Connection` button with latency & status feedback
/// - Per-provider Usage `%` bar + token counter + reset countdown
class NaraApiKeysCard extends StatefulWidget {
  final ConnectionManager connectionManager;

  const NaraApiKeysCard({
    super.key,
    required this.connectionManager,
  });

  @override
  State<NaraApiKeysCard> createState() => _NaraApiKeysCardState();
}

class _ProviderTestResult {
  final bool ok;
  final int? latencyMs;
  final String message;

  const _ProviderTestResult({
    required this.ok,
    required this.message,
    this.latencyMs,
  });
}

class _NaraApiKeysCardState extends State<NaraApiKeysCard> {
  static const _secKeyGemini = 'coredeck_nara_api_key_gemini_v1';
  static const _secKeyGroq = 'coredeck_nara_api_key_groq_v1';
  static const _secKeyOpenRouter = 'coredeck_nara_api_key_openrouter_v1';

  static const List<String> _defaultGeminiModels = [
    'gemini-3.8-flash',
    'gemini-2.5-flash-native-audio-preview-12-2025',
    'gemini-2.5-flash',
    'gemini-2.5-pro',
  ];

  static const List<String> _defaultGroqModels = [
    'openai/gpt-oss-120b',
    'qwen/qwen3-32b',
    'llama-3.3-70b-versatile',
  ];

  static const List<String> _defaultOpenRouterModels = [
    'openrouter/free',
    'meta-llama/llama-3.3-70b-instruct:free',
    'google/gemma-3-27b-it:free',
    'qwen/qwen3-32b:free',
  ];

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  final TextEditingController _geminiCtrl = TextEditingController();
  final TextEditingController _groqCtrl = TextEditingController();
  final TextEditingController _openRouterCtrl = TextEditingController();

  // Track whether user actually modified the text field vs preloaded from local secure storage
  bool _geminiDirty = false;
  bool _groqDirty = false;
  bool _openRouterDirty = false;

  // Remote config state
  String _routingMode = 'smart_hybrid'; // smart_hybrid | single
  String _preferredProvider = 'auto'; // auto | gemini | groq | openrouter
  bool _autoFallback = true;

  bool _hasGeminiKey = false;
  bool _hasGroqKey = false;
  bool _hasOpenRouterKey = false;

  String? _geminiKeyHint;
  String? _groqKeyHint;
  String? _openRouterKeyHint;

  String _geminiModel = _defaultGeminiModels.first;
  String _groqModel = _defaultGroqModels.first;
  String _openRouterModel = _defaultOpenRouterModels.first;

  List<String> _geminiModels = List<String>.from(_defaultGeminiModels);
  List<String> _groqModels = List<String>.from(_defaultGroqModels);
  List<String> _openRouterModels = List<String>.from(_defaultOpenRouterModels);

  // Local cached copies in FlutterSecureStorage so Show/Hide & Copy always work cleanly
  String _localGeminiKey = '';
  String _localGroqKey = '';
  String _localOpenRouterKey = '';

  // Usage state
  Map<String, NaraProviderUsageModel> _usageByProvider = const {};
  Map<String, double> _remainingPercentByProvider = const {};
  DateTime _usageFetchedAt = DateTime.now();
  Timer? _countdownTimer;

  // UI state
  bool _loading = false;
  bool _saving = false;
  bool _obscureGemini = true;
  bool _obscureGroq = true;
  bool _obscureOpenRouter = true;
  bool _lastOnline = false;
  String? _statusMessage;
  bool _statusIsError = false;

  final Map<String, bool> _testingProvider = {};
  final Map<String, _ProviderTestResult> _testResults = {};

  @override
  void initState() {
    super.initState();
    _lastOnline = widget.connectionManager.status.isOnline;
    widget.connectionManager.addListener(_onConnectionChanged);
    _loadLocalSecureKeys();
    if (_lastOnline) {
      _loadAll();
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    widget.connectionManager.removeListener(_onConnectionChanged);
    _geminiCtrl.dispose();
    _groqCtrl.dispose();
    _openRouterCtrl.dispose();
    super.dispose();
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_lastOnline) {
      _loadAll();
    }
    _lastOnline = online;
    if (mounted) setState(() {});
  }

  Future<void> _loadLocalSecureKeys() async {
    try {
      final results = await Future.wait<String?>([
        _secureStorage.read(key: _secKeyGemini),
        _secureStorage.read(key: _secKeyGroq),
        _secureStorage.read(key: _secKeyOpenRouter),
      ]);
      if (!mounted) return;
      setState(() {
        _localGeminiKey = (results[0] ?? '').trim();
        _localGroqKey = (results[1] ?? '').trim();
        _localOpenRouterKey = (results[2] ?? '').trim();
        if (!_geminiDirty && _geminiCtrl.text.isEmpty && _localGeminiKey.isNotEmpty) {
          _geminiCtrl.text = _localGeminiKey;
        }
        if (!_groqDirty && _groqCtrl.text.isEmpty && _localGroqKey.isNotEmpty) {
          _groqCtrl.text = _localGroqKey;
        }
        if (!_openRouterDirty &&
            _openRouterCtrl.text.isEmpty &&
            _localOpenRouterKey.isNotEmpty) {
          _openRouterCtrl.text = _localOpenRouterKey;
        }
      });
    } catch (_) {
      // Ignore secure storage unavailable in unit test environments.
    }
  }

  Future<void> _persistLocalSecureKey(String providerId, String value) async {
    final storageKey = switch (providerId) {
      'gemini' => _secKeyGemini,
      'groq' => _secKeyGroq,
      _ => _secKeyOpenRouter,
    };
    try {
      if (value.isEmpty) {
        await _secureStorage.delete(key: storageKey);
      } else {
        await _secureStorage.write(key: storageKey, value: value);
      }
    } catch (_) {}
  }

  void _syncCountdownTimer() {
    final hasActiveCountdown = _usageByProvider.values.any(
      (u) => u.configured && (u.resetAtUtc != null || (u.resetInSeconds ?? 0) > 0),
    );
    if (!hasActiveCountdown) {
      _countdownTimer?.cancel();
      _countdownTimer = null;
      return;
    }
    _countdownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _countdownTimer?.cancel();
        _countdownTimer = null;
        return;
      }
      setState(() {});
    });
  }

  static List<String> _mergeModels(dynamic rawList, List<String> defaults, String selected) {
    final result = <String>[];
    if (rawList is List) {
      for (final item in rawList) {
        final v = item.toString().trim();
        if (v.isNotEmpty && !result.contains(v)) result.add(v);
      }
    }
    for (final d in defaults) {
      if (!result.contains(d)) result.add(d);
    }
    final sel = selected.trim();
    if (sel.isNotEmpty && !result.contains(sel)) {
      result.insert(0, sel);
    }
    return result;
  }

  void _applyConfigJson(Map<String, dynamic> json) {
    final rawRouting = (json['routingMode'] ?? '').toString().trim().toLowerCase();
    final rawPreferred = (json['preferredProvider'] ?? json['provider'] ?? 'auto')
        .toString()
        .trim()
        .toLowerCase();

    if (rawRouting == 'single' || rawRouting == 'forced') {
      _routingMode = 'single';
    } else if (rawRouting == 'smart_hybrid' || rawRouting == 'hybrid' || rawRouting == 'auto') {
      _routingMode = 'smart_hybrid';
    } else if (rawPreferred == 'gemini' || rawPreferred == 'groq' || rawPreferred == 'openrouter') {
      _routingMode = 'single';
    } else {
      _routingMode = 'smart_hybrid';
    }

    if (rawPreferred == 'gemini' || rawPreferred == 'groq' || rawPreferred == 'openrouter') {
      _preferredProvider = rawPreferred;
    } else {
      _preferredProvider = 'auto';
    }

    if (json.containsKey('autoFallback')) {
      _autoFallback = json['autoFallback'] != false;
    }

    _hasGeminiKey = json['hasGeminiKey'] == true || json['geminiConfigured'] == true;
    _hasGroqKey = json['hasGroqKey'] == true || json['groqConfigured'] == true;
    _hasOpenRouterKey =
        json['hasOpenRouterKey'] == true || json['openRouterConfigured'] == true;

    _geminiKeyHint = json['geminiKeyHint']?.toString();
    _groqKeyHint = json['groqKeyHint']?.toString();
    _openRouterKeyHint = json['openRouterKeyHint']?.toString();

    final gModel = (json['geminiModel'] ?? '').toString().trim();
    final qModel = (json['groqModel'] ?? '').toString().trim();
    final oModel = (json['openRouterModel'] ?? '').toString().trim();

    if (gModel.isNotEmpty) _geminiModel = gModel;
    if (qModel.isNotEmpty) _groqModel = qModel;
    if (oModel.isNotEmpty) _openRouterModel = oModel;

    final avail = json['availableModels'];
    if (avail is Map) {
      _geminiModels = _mergeModels(avail['gemini'], _defaultGeminiModels, _geminiModel);
      _groqModels = _mergeModels(avail['groq'], _defaultGroqModels, _groqModel);
      _openRouterModels = _mergeModels(
        avail['openrouter'] ?? avail['openRouter'],
        _defaultOpenRouterModels,
        _openRouterModel,
      );
    } else {
      _geminiModels = _mergeModels(null, _defaultGeminiModels, _geminiModel);
      _groqModels = _mergeModels(null, _defaultGroqModels, _groqModel);
      _openRouterModels = _mergeModels(null, _defaultOpenRouterModels, _openRouterModel);
    }
  }

  Future<void> _loadAll() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      return;
    }
    setState(() {
      _loading = true;
      _statusMessage = null;
    });
    try {
      final cfgJson = await widget.connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/config',
        creds: creds,
      );
      Map<String, NaraProviderUsageModel> usageMap = Map.from(_usageByProvider);
      Map<String, double> remainingMap = Map.from(_remainingPercentByProvider);
      try {
        final usageJson = await widget.connectionManager.apiClient.signedGet(
          baseUrl: baseUrl,
          pathAndQuery: '/api/v1/nara/usage',
          creds: creds,
        );
        final parsed = _parseUsageResponse(usageJson);
        usageMap = parsed.models;
        remainingMap = parsed.remainingPercents;
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _applyConfigJson(cfgJson);
        _usageByProvider = usageMap;
        _remainingPercentByProvider = remainingMap;
        _usageFetchedAt = DateTime.now();
      });
      _syncCountdownTimer();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal memuat konfigurasi AI: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  ({
    Map<String, NaraProviderUsageModel> models,
    Map<String, double> remainingPercents,
  }) _parseUsageResponse(Map<String, dynamic> json) {
    final result = <String, NaraProviderUsageModel>{};
    final remainingMap = <String, double>{};

    void ingest(String fallbackKey, Map<String, dynamic> item) {
      final merged = item.containsKey('provider')
          ? item
          : {'provider': fallbackKey, ...item};
      final model = NaraProviderUsageModel.fromJson(merged);
      final key = model.provider.trim().toLowerCase();
      if (key.isEmpty) return;
      result[key] = model;
      final rawRemaining = item['remainingPercent'];
      final remaining = rawRemaining is num
          ? rawRemaining.toDouble().clamp(0.0, 100.0)
          : (100.0 - model.usedPercent).clamp(0.0, 100.0);
      remainingMap[key] = remaining;
    }

    final raw = json['providers'];
    if (raw is List) {
      for (final item in raw.whereType<Map<String, dynamic>>()) {
        ingest((item['provider'] ?? '').toString(), item);
      }
    } else if (raw is Map) {
      raw.forEach((k, v) {
        if (v is Map<String, dynamic>) {
          ingest(k.toString(), v);
        }
      });
    }
    return (models: result, remainingPercents: remainingMap);
  }

  Future<void> _refreshUsageOnly() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      return;
    }
    try {
      final usageJson = await widget.connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/usage',
        creds: creds,
      );
      if (!mounted) return;
      final parsed = _parseUsageResponse(usageJson);
      setState(() {
        _usageByProvider = parsed.models;
        _remainingPercentByProvider = parsed.remainingPercents;
        _usageFetchedAt = DateTime.now();
      });
      _syncCountdownTimer();
    } catch (_) {}
  }

  String? _validateKey(String providerId, String key) {
    if (key.isEmpty) return null;
    if (key.length < 16) return '${_providerDisplayName(providerId)} API Key terlalu pendek.';
    if (providerId == 'gemini' && !key.startsWith('AQ') && !key.startsWith('AIza')) {
      return 'Format Gemini API Key umumnya diawali AIza... atau AQ...';
    }
    if (providerId == 'groq' && !key.startsWith('gsk_')) {
      return 'Format Groq API Key umumnya diawali gsk_...';
    }
    if (providerId == 'openrouter' && !key.startsWith('sk-or-')) {
      return 'Format OpenRouter API Key umumnya diawali sk-or-...';
    }
    return null;
  }

  Future<void> _saveConfig() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline || _saving) {
      return;
    }

    final geminiInput = _geminiCtrl.text.trim();
    final groqInput = _groqCtrl.text.trim();
    final openRouterInput = _openRouterCtrl.text.trim();

    final sendGemini = _geminiDirty || (geminiInput.isNotEmpty && !_hasGeminiKey);
    final sendGroq = _groqDirty || (groqInput.isNotEmpty && !_hasGroqKey);
    final sendOpenRouter =
        _openRouterDirty || (openRouterInput.isNotEmpty && !_hasOpenRouterKey);

    for (final check in [
      if (sendGemini) ('gemini', geminiInput),
      if (sendGroq) ('groq', groqInput),
      if (sendOpenRouter) ('openrouter', openRouterInput),
    ]) {
      final err = _validateKey(check.$1, check.$2);
      if (err != null) {
        setState(() {
          _statusMessage = err;
          _statusIsError = true;
        });
        return;
      }
    }

    HapticFeedback.lightImpact();
    setState(() {
      _saving = true;
      _statusMessage = null;
    });

    try {
      final effectivePreferred =
          _routingMode == 'smart_hybrid' ? 'auto' : _preferredProvider;
      final payload = <String, dynamic>{
        'routingMode': _routingMode,
        'preferredProvider': effectivePreferred,
        'provider': effectivePreferred,
        'autoFallback': _autoFallback,
        'geminiModel': _geminiModel,
        'groqModel': _groqModel,
        'openRouterModel': _openRouterModel,
        if (sendGemini && geminiInput.isNotEmpty) 'geminiApiKey': geminiInput,
        if (sendGroq && groqInput.isNotEmpty) 'groqApiKey': groqInput,
        if (sendOpenRouter && openRouterInput.isNotEmpty) 'openRouterApiKey': openRouterInput,
      };

      final updatedJson = await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/config',
        creds: creds,
        payload: payload,
      );

      // Persist user-entered keys locally in FlutterSecureStorage so Show/Hide & Copy always work
      if (sendGemini && geminiInput.isNotEmpty) {
        _localGeminiKey = geminiInput;
        await _persistLocalSecureKey('gemini', geminiInput);
      }
      if (sendGroq && groqInput.isNotEmpty) {
        _localGroqKey = groqInput;
        await _persistLocalSecureKey('groq', groqInput);
      }
      if (sendOpenRouter && openRouterInput.isNotEmpty) {
        _localOpenRouterKey = openRouterInput;
        await _persistLocalSecureKey('openrouter', openRouterInput);
      }

      if (!mounted) return;
      setState(() {
        _applyConfigJson(updatedJson);
        _geminiDirty = false;
        _groqDirty = false;
        _openRouterDirty = false;
        _statusMessage = 'Pengaturan Nara AI tersimpan aman.';
        _statusIsError = false;
      });
      await _refreshUsageOnly();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal menyimpan: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearKey(String providerId) async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline || _saving) {
      return;
    }
    HapticFeedback.selectionClick();
    setState(() {
      _saving = true;
      _statusMessage = null;
    });
    try {
      final payload = <String, dynamic>{
        if (providerId == 'gemini') 'geminiApiKey': '',
        if (providerId == 'groq') 'groqApiKey': '',
        if (providerId == 'openrouter') 'openRouterApiKey': '',
      };
      final updatedJson = await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/config',
        creds: creds,
        payload: payload,
      );
      await _persistLocalSecureKey(providerId, '');
      if (!mounted) return;
      if (providerId == 'gemini') {
        _geminiCtrl.clear();
        _localGeminiKey = '';
        _geminiDirty = false;
      } else if (providerId == 'groq') {
        _groqCtrl.clear();
        _localGroqKey = '';
        _groqDirty = false;
      } else {
        _openRouterCtrl.clear();
        _localOpenRouterKey = '';
        _openRouterDirty = false;
      }
      setState(() {
        _applyConfigJson(updatedJson);
        _testResults.remove(providerId);
        _statusMessage = '${_providerDisplayName(providerId)} API Key dihapus.';
        _statusIsError = false;
      });
      await _refreshUsageOnly();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal menghapus key: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _testProvider(String providerId) async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      return;
    }
    if (_testingProvider[providerId] == true) return;

    final rawKey = switch (providerId) {
      'gemini' => _geminiCtrl.text.trim(),
      'groq' => _groqCtrl.text.trim(),
      _ => _openRouterCtrl.text.trim(),
    };
    final model = switch (providerId) {
      'gemini' => _geminiModel,
      'groq' => _groqModel,
      _ => _openRouterModel,
    };

    HapticFeedback.selectionClick();
    setState(() {
      _testingProvider[providerId] = true;
    });

    try {
      final res = await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/test-provider',
        creds: creds,
        payload: {
          'provider': providerId,
          if (rawKey.isNotEmpty) 'apiKey': rawKey,
          if (model.isNotEmpty) 'model': model,
        },
        timeout: const Duration(seconds: 20),
      );
      if (!mounted) return;
      final ok = res['ok'] == true;
      final latency = res['latencyMs'] is num ? (res['latencyMs'] as num).round() : null;
      final msg = (res['message'] ?? (ok ? 'Terhubung' : 'Koneksi gagal')).toString();
      setState(() {
        _testResults[providerId] = _ProviderTestResult(
          ok: ok,
          latencyMs: latency,
          message: msg,
        );
      });
      if (ok) {
        await _refreshUsageOnly();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testResults[providerId] = _ProviderTestResult(
          ok: false,
          message: e.toString().replaceFirst('CoreDeckApiException', 'HTTP'),
        );
      });
    } finally {
      if (mounted) {
        setState(() => _testingProvider[providerId] = false);
      }
    }
  }

  Future<void> _copyKey(String providerId) async {
    final text = switch (providerId) {
      'gemini' => _geminiCtrl.text.trim().isNotEmpty
          ? _geminiCtrl.text.trim()
          : _localGeminiKey,
      'groq' =>
        _groqCtrl.text.trim().isNotEmpty ? _groqCtrl.text.trim() : _localGroqKey,
      _ => _openRouterCtrl.text.trim().isNotEmpty
          ? _openRouterCtrl.text.trim()
          : _localOpenRouterKey,
    };

    if (text.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Key ${_providerDisplayName(providerId)} belum tersimpan lokal di HP. Masukkan ulang untuk menyimpan.',
          ),
          duration: const Duration(milliseconds: 2200),
        ),
      );
      return;
    }

    HapticFeedback.selectionClick();
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${_providerDisplayName(providerId)} API Key disalin.'),
        duration: const Duration(milliseconds: 1400),
      ),
    );
  }

  int? _remainingResetSeconds(NaraProviderUsageModel item) {
    final nowUtc = DateTime.now().toUtc();
    if (item.resetAtUtc != null && item.resetAtUtc!.isNotEmpty) {
      final target = DateTime.tryParse(item.resetAtUtc!)?.toUtc();
      if (target != null) {
        final diff = target.difference(nowUtc).inSeconds;
        return diff > 0 ? diff : 0;
      }
    }
    if (item.resetInSeconds != null) {
      final elapsed = DateTime.now().difference(_usageFetchedAt).inSeconds;
      final rem = item.resetInSeconds! - elapsed;
      return rem > 0 ? rem : 0;
    }
    return null;
  }

  static String _formatCountdown(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final hours = safe ~/ 3600;
    final mins = (safe % 3600) ~/ 60;
    final secs = safe % 60;
    final hh = hours.toString().padLeft(2, '0');
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    return hours > 0 ? '$hh:$mm:$ss' : '$mm:$ss';
  }

  static String _formatTokens(int tokens) {
    if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(1)}M';
    if (tokens >= 1000) return '${(tokens / 1000).toStringAsFixed(1)}K';
    return '$tokens';
  }

  static String _providerDisplayName(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'gemini' => 'Gemini',
      'groq' => 'Groq',
      'openrouter' => 'OpenRouter',
      _ => raw,
    };
  }

  String get _activeRoutingChip =>
      _routingMode == 'smart_hybrid' ? 'smart_hybrid' : _preferredProvider;

  void _selectRouting(String choice) {
    HapticFeedback.selectionClick();
    setState(() {
      if (choice == 'smart_hybrid') {
        _routingMode = 'smart_hybrid';
        _preferredProvider = 'auto';
      } else {
        _routingMode = 'single';
        _preferredProvider = choice;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final online = widget.connectionManager.status.isOnline;

    final configuredCount = [
      _hasGeminiKey,
      _hasGroqKey,
      _hasOpenRouterKey,
    ].where((e) => e).length;

    final badgeText = !online
        ? 'PC Offline'
        : (_loading
            ? 'Memuat...'
            : (configuredCount > 0 ? '$configuredCount aktif' : 'Belum diatur'));
    final badgeColor = !online
        ? cs.secondary
        : (configuredCount > 0 ? cs.primary : const Color(0xFFF59E0B));

    final hairline = isGlass
        ? (isDark
            ? Colors.white.withValues(alpha: 0.08)
            : theme.dividerColor.withValues(alpha: 0.65))
        : theme.dividerColor;

    return GlassSurface(
      enableBlur: false,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Row(
            children: [
              Icon(Icons.hub_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Multi-Provider AI',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: isDark ? 0.16 : 0.12),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: badgeColor.withValues(alpha: 0.36),
                    width: 0.85,
                  ),
                ),
                child: Text(
                  badgeText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: badgeColor,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 14),

          // Routing Mode Selector (2x2 grid: Smart Hybrid + force single provider)
          Text(
            'Mode routing',
            style: TextStyle(
              fontSize: 12,
              color: cs.secondary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _ProviderOptionChip(
                label: 'Smart Hybrid',
                selected: _activeRoutingChip == 'smart_hybrid',
                enabled: online && !_saving,
                onTap: () => _selectRouting('smart_hybrid'),
              ),
              const SizedBox(width: 8),
              _ProviderOptionChip(
                label: 'Gemini',
                selected: _activeRoutingChip == 'gemini',
                enabled: online && !_saving,
                onTap: () => _selectRouting('gemini'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _ProviderOptionChip(
                label: 'Groq',
                selected: _activeRoutingChip == 'groq',
                enabled: online && !_saving,
                onTap: () => _selectRouting('groq'),
              ),
              const SizedBox(width: 8),
              _ProviderOptionChip(
                label: 'OpenRouter',
                selected: _activeRoutingChip == 'openrouter',
                enabled: online && !_saving,
                onTap: () => _selectRouting('openrouter'),
              ),
            ],
          ),

          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text(
              'Auto-Fallback',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              'Pindah otomatis ke provider cadangan saat limit atau error.',
              style: TextStyle(fontSize: 11.5, color: cs.secondary),
            ),
            value: _autoFallback,
            onChanged: online && !_saving
                ? (v) {
                    HapticFeedback.selectionClick();
                    setState(() => _autoFallback = v);
                  }
                : null,
          ),

          Divider(height: 18, color: hairline),

          // 1. Gemini Card
          _buildProviderCard(
            context,
            providerId: 'gemini',
            title: 'Gemini',
            subtitle: 'Live Voice & Vision',
            icon: Icons.graphic_eq_rounded,
            controller: _geminiCtrl,
            configured: _hasGeminiKey,
            keyHint: _geminiKeyHint,
            placeholder: 'AIza... atau AQ...',
            obscure: _obscureGemini,
            onToggleObscure: () => setState(() => _obscureGemini = !_obscureGemini),
            onKeyChanged: () => setState(() => _geminiDirty = true),
            selectedModel: _geminiModel,
            models: _geminiModels,
            onModelChanged: (m) => setState(() => _geminiModel = m),
            usage: _usageByProvider['gemini'],
            enabled: online && !_saving,
          ),

          const SizedBox(height: 12),

          // 2. Groq Card
          _buildProviderCard(
            context,
            providerId: 'groq',
            title: 'Groq',
            subtitle: 'Fast Text & Routing',
            icon: Icons.bolt_rounded,
            controller: _groqCtrl,
            configured: _hasGroqKey,
            keyHint: _groqKeyHint,
            placeholder: 'gsk_...',
            obscure: _obscureGroq,
            onToggleObscure: () => setState(() => _obscureGroq = !_obscureGroq),
            onKeyChanged: () => setState(() => _groqDirty = true),
            selectedModel: _groqModel,
            models: _groqModels,
            onModelChanged: (m) => setState(() => _groqModel = m),
            usage: _usageByProvider['groq'],
            enabled: online && !_saving,
          ),

          const SizedBox(height: 12),

          // 3. OpenRouter Card
          _buildProviderCard(
            context,
            providerId: 'openrouter',
            title: 'OpenRouter',
            subtitle: 'Model :free',
            icon: Icons.alt_route_rounded,
            controller: _openRouterCtrl,
            configured: _hasOpenRouterKey,
            keyHint: _openRouterKeyHint,
            placeholder: 'sk-or-...',
            obscure: _obscureOpenRouter,
            onToggleObscure: () =>
                setState(() => _obscureOpenRouter = !_obscureOpenRouter),
            onKeyChanged: () => setState(() => _openRouterDirty = true),
            selectedModel: _openRouterModel,
            models: _openRouterModels,
            onModelChanged: (m) => setState(() => _openRouterModel = m),
            usage: _usageByProvider['openrouter'],
            enabled: online && !_saving,
          ),

          if (_statusMessage != null) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: (_statusIsError ? cs.error : cs.primary)
                    .withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: (_statusIsError ? cs.error : cs.primary)
                      .withValues(alpha: 0.34),
                  width: 0.9,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    _statusIsError
                        ? Icons.error_outline_rounded
                        : Icons.check_circle_outline_rounded,
                    size: 15,
                    color: _statusIsError ? cs.error : cs.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _statusMessage!,
                      style: TextStyle(
                        fontSize: 12,
                        color: _statusIsError ? cs.error : cs.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.lock_outline_rounded, size: 13.5, color: cs.secondary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Key tersimpan di Android Keystore & PC Windows DPAPI.',
                  style: TextStyle(color: cs.secondary, fontSize: 11),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              SizedBox(
                width: 40,
                height: 42,
                child: IconButton(
                  tooltip: 'Segarkan status dan kuota',
                  onPressed: online && !_loading && !_saving ? _loadAll : null,
                  icon: _loading
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.primary,
                          ),
                        )
                      : const Icon(Icons.refresh_rounded, size: 19),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: FilledButton.icon(
                  onPressed: online && !_saving ? _saveConfig : null,
                  icon: _saving
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.onPrimary,
                          ),
                        )
                      : const Icon(Icons.save_rounded, size: 17),
                  label: Text(
                    _saving ? 'Menyimpan...' : 'Simpan Pengaturan AI',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildProviderCard(
    BuildContext context, {
    required String providerId,
    required String title,
    required String subtitle,
    required IconData icon,
    required TextEditingController controller,
    required bool configured,
    required String? keyHint,
    required String placeholder,
    required bool obscure,
    required VoidCallback onToggleObscure,
    required VoidCallback onKeyChanged,
    required String selectedModel,
    required List<String> models,
    required ValueChanged<String> onModelChanged,
    required NaraProviderUsageModel? usage,
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final isTesting = _testingProvider[providerId] == true;
    final testRes = _testResults[providerId];

    final safeModels = models.contains(selectedModel)
        ? models
        : [selectedModel, ...models];

    final innerSurface = isGlass
        ? (isDark
            ? Colors.white.withValues(alpha: 0.04)
            : Colors.white.withValues(alpha: 0.56))
        : theme.scaffoldBackgroundColor;
    final innerBorder = isGlass
        ? (isDark
            ? Colors.white.withValues(alpha: 0.09)
            : Colors.white.withValues(alpha: 0.78))
        : theme.dividerColor;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: innerSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: innerBorder, width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Provider Header
          Row(
            children: [
              Icon(icon, size: 16, color: configured ? cs.primary : cs.secondary),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: cs.secondary),
                    ),
                  ],
                ),
              ),
              if (configured)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    keyHint != null && keyHint.isNotEmpty ? keyHint : 'Aktif',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontFamily: keyHint != null && keyHint.isNotEmpty ? 'monospace' : null,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                ),
              if (enabled && configured) ...[
                const SizedBox(width: 4),
                Tooltip(
                  message: 'Hapus API Key',
                  child: TactilePress(
                    onTap: () => _clearKey(providerId),
                    pressedScale: 0.90,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.delete_outline_rounded,
                        size: 16,
                        color: cs.error,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),

          const SizedBox(height: 10),

          // Masked API Key Field + Show/Hide + Copy
          TextField(
            controller: controller,
            enabled: enabled,
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
              hintText: configured
                  ? 'Tersimpan di PC (isi untuk ganti)'
                  : placeholder,
              hintStyle: TextStyle(
                color: cs.secondary,
                fontSize: 12,
                fontFamily: null,
              ),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: obscure ? 'Tampilkan' : 'Sembunyikan',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 17,
                    ),
                    onPressed: onToggleObscure,
                  ),
                  IconButton(
                    tooltip: 'Salin API Key',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    onPressed: () => _copyKey(providerId),
                  ),
                ],
              ),
            ),
            onChanged: (_) => onKeyChanged(),
          ),

          const SizedBox(height: 8),

          // Model Picker (Unified Dark Frosted Glass Options Sheet) + Test Connection button
          Row(
            children: [
              Expanded(
                child: InkWell(
                  key: ValueKey('api_model_picker_$providerId'),
                  borderRadius: BorderRadius.circular(11),
                  onTap: enabled
                      ? () async {
                          HapticFeedback.selectionClick();
                          final picked = await showGlassOptionsSheet<String>(
                            context: context,
                            title: 'Pilih Model ($title)',
                            subtitle: 'Model aktif untuk provider ini',
                            options: [
                              for (final m in safeModels)
                                GlassOptionItem<String>(
                                  value: m,
                                  label: m,
                                  icon: Icons.auto_awesome_rounded,
                                  selected: m == selectedModel,
                                ),
                            ],
                          );
                          if (picked != null && picked != selectedModel) {
                            onModelChanged(picked);
                          }
                        }
                      : null,
                  child: Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: GlassDialogTokens.fieldFill,
                      borderRadius: BorderRadius.circular(11),
                      border: Border.all(color: GlassDialogTokens.hairline),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            selectedModel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: enabled ? cs.onSurface : cs.secondary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 18,
                          color: cs.secondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 38),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                onPressed: enabled && !isTesting && (configured || controller.text.trim().isNotEmpty)
                    ? () => _testProvider(providerId)
                    : null,
                child: isTesting
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: cs.primary,
                        ),
                      )
                    : const Text('Test', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),

          // Live Test Result Feedback
          if (testRes != null) ...[
            const SizedBox(height: 7),
            Row(
              children: [
                Icon(
                  testRes.ok
                      ? Icons.check_circle_outline_rounded
                      : Icons.error_outline_rounded,
                  size: 13.5,
                  color: testRes.ok ? cs.primary : cs.error,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    testRes.latencyMs != null
                        ? '${testRes.message} (${testRes.latencyMs}ms)'
                        : testRes.message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: testRes.ok ? cs.primary : cs.error,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
          ],

          // Per-provider Usage % Bar + Token Counter + Reset Countdown
          if (usage != null && (usage.configured || configured)) ...[
            const SizedBox(height: 10),
            _buildUsageStrip(context, usage),
          ],
        ],
      ),
    );
  }

  Widget _buildUsageStrip(BuildContext context, NaraProviderUsageModel item) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final key = item.provider.trim().toLowerCase();
    final remainingPct = (_remainingPercentByProvider[key] ??
            (100.0 - item.usedPercent))
        .clamp(0.0, 100.0);
    // Color thresholds on remaining quota (100% -> 0%):
    // emerald >= 35%, amber 15%-34%, red < 15%
    final Color barColor = remainingPct >= 35.0
        ? const Color(0xFF10B981)
        : (remainingPct >= 15.0
            ? const Color(0xFFF59E0B)
            : const Color(0xFFF87171));
    final resetSec = _remainingResetSeconds(item);
    final tokenStats = item.limitLabel.isNotEmpty
        ? '${_formatTokens(item.tokensUsed)} tok (${item.requestsUsed} req) / ${item.limitLabel}'
        : '${_formatTokens(item.tokensUsed)} tok, ${item.requestsUsed} req';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                tokenStats,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  color: cs.secondary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${remainingPct.round()}% tersisa',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: barColor,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: (remainingPct / 100.0).clamp(0.0, 1.0),
            minHeight: 4.5,
            backgroundColor: theme.dividerColor.withValues(alpha: 0.45),
            valueColor: AlwaysStoppedAnimation<Color>(barColor),
          ),
        ),
        if (resetSec != null || item.remainingLabel.isNotEmpty) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              if (item.remainingLabel.isNotEmpty)
                Expanded(
                  child: Text(
                    item.remainingLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 10.5, color: cs.secondary),
                  ),
                )
              else
                const Spacer(),
              if (resetSec != null) ...[
                Icon(Icons.schedule_rounded, size: 11.5, color: cs.secondary),
                const SizedBox(width: 3),
                Text(
                  'Reset ${_formatCountdown(resetSec)}',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface.withValues(alpha: 0.80),
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

class _ProviderOptionChip extends StatelessWidget {
  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  const _ProviderOptionChip({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;

    return Expanded(
      child: TactilePress(
        enabled: enabled,
        onTap: onTap,
        pressedScale: 0.96,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? cs.primary.withValues(alpha: isDark ? 0.20 : 0.14)
                : (isGlass
                    ? (isDark
                        ? Colors.white.withValues(alpha: 0.045)
                        : Colors.white.withValues(alpha: 0.56))
                    : theme.scaffoldBackgroundColor),
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: selected
                  ? cs.primary.withValues(alpha: 0.65)
                  : (isGlass
                      ? (isDark
                          ? Colors.white.withValues(alpha: 0.10)
                          : Colors.white.withValues(alpha: 0.78))
                      : theme.dividerColor),
              width: selected ? 1.2 : 0.9,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected
                  ? cs.primary
                  : cs.onSurface.withValues(alpha: enabled ? 0.85 : 0.45),
            ),
          ),
        ),
      ),
    );
  }
}
