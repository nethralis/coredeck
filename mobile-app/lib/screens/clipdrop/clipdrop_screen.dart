import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipboard_smart_parser.dart';
import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
import '../../core/native_media_bridge.dart';
import '../image_preview_screen.dart';
import 'browse_pc_tab.dart';

class ClipDropScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final JarvisController? jarvisController;
  final ValueNotifier<String?>? sharedTextNotifier;

  const ClipDropScreen({
    super.key,
    required this.connectionManager,
    this.jarvisController,
    this.sharedTextNotifier,
  });

  @override
  State<ClipDropScreen> createState() => _ClipDropScreenState();
}

class _ClipDropScreenState extends State<ClipDropScreen> {
  late final ClipDropService _service;
  late final DeckService _deckService;
  final TextEditingController _clipInputCtrl = TextEditingController();
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  int _subTabIndex = 0; // 0 = Drop, 1 = Browse PC
  String? _pcClipboardText;
  List<ClipboardHistoryItem> _clipboardHistory = const [];
  bool _historyExpanded = false;
  bool _autoCopyFromPc = true;
  Uint8List? _screenshotBytes;
  bool _capturingScreenshot = false;
  bool _uploadingFile = false;
  int _uploadCurrentIndex = 0;
  int _uploadTotalCount = 0;
  String? _pcFolder;
  List<SharedFileItem> _pcFiles = const [];
  final Set<String> _hiddenLocalNames = {};
  final Set<String> _selectedFileNames = {};
  bool _multiSelectFiles = false;
  bool _folderExpanded = true;
  bool _loadedForOnline = false;
  String? _incomingHandoffText;

  @override
  void initState() {
    super.initState();
    _service = ClipDropService(widget.connectionManager);
    _deckService = DeckService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    widget.jarvisController?.latestClipDropScreenshot.addListener(_onNaraScreenshot);
    widget.sharedTextNotifier?.addListener(_onSharedHandoffUpdated);
    _wsSub = widget.connectionManager.wsEvents.listen(_onWsEvent);
    if (widget.sharedTextNotifier?.value != null) {
      _incomingHandoffText = widget.sharedTextNotifier!.value;
    }
    if (widget.connectionManager.status.isOnline) {
      _refreshAll();
    }
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    widget.jarvisController?.latestClipDropScreenshot.removeListener(_onNaraScreenshot);
    widget.sharedTextNotifier?.removeListener(_onSharedHandoffUpdated);
    widget.connectionManager.removeListener(_onConnectionChanged);
    _clipInputCtrl.dispose();
    super.dispose();
  }

  void _onSharedHandoffUpdated() {
    final shared = widget.sharedTextNotifier?.value;
    if (shared != null && shared.trim().isNotEmpty && mounted) {
      setState(() {
        _subTabIndex = 0;
        _incomingHandoffText = shared.trim();
      });
    }
  }

  void _onNaraScreenshot() {
    final latest = widget.jarvisController?.latestClipDropScreenshot.value;
    if (latest == null || !mounted) return;
    setState(() => _screenshotBytes = latest.bytes);
    if (widget.connectionManager.status.isOnline) {
      _refreshAll();
    }
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_loadedForOnline) {
      _refreshAll();
    } else if (!online) {
      _loadedForOnline = false;
    }
  }

  void _onWsEvent(Map<String, dynamic> event) {
    final type = event['type']?.toString();
    if (type == 'auto_clip_screenshot') {
      final fname = event['fileName']?.toString() ?? 'Screenshot';
      _snack('Auto-Clip tersimpan di Drop: $fname');
      if (widget.connectionManager.status.isOnline) {
        _refreshAll();
      }
      return;
    }

    if (type != 'clipboard_update') return;
    final text = event['text']?.toString();
    if (text == null || text.isEmpty) return;

    if (mounted) {
      setState(() {
        _pcClipboardText = text;
        _clipboardHistory = [
          ClipboardHistoryItem(
            text: text,
            source: (event['source'] ?? 'pc').toString(),
            updatedAtUtc: (event['updatedAtUtc'] ?? '').toString(),
          ),
          ..._clipboardHistory.where((e) => e.text != text),
        ].take(15).toList();
      });
    }
    if (_autoCopyFromPc) {
      Clipboard.setData(ClipboardData(text: text));
    }
  }

  Future<void> _refreshAll({bool clearHidden = false}) async {
    _loadedForOnline = true;
    try {
      final clipRes = await _service.pullClipboardWithHistory();
      final (folder, files) = await _service.listPcFiles();
      if (!mounted) return;
      setState(() {
        _pcClipboardText = clipRes.latest;
        _clipboardHistory = clipRes.history.take(15).toList();
        _pcFolder = folder;
        if (clearHidden) _hiddenLocalNames.clear();
        _pcFiles = files;
        final existing = files.map((f) => f.name).toSet();
        _selectedFileNames.removeWhere((n) => !existing.contains(n));
        if (_selectedFileNames.isEmpty) _multiSelectFiles = false;
      });
    } catch (_) {}
  }

  Future<void> _handoffPasteLinkToPc({String? overrideText, bool saveReadLater = false}) async {
    try {
      String? raw = overrideText;
      if (raw == null || raw.trim().isEmpty) {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        raw = data?.text?.trim();
      }
      if (raw == null || raw.isEmpty) {
        _snack('Clipboard HP kosong — copy link dulu ya.');
        return;
      }

      final match = RegExp(r'https://[^\s<>"()]+', caseSensitive: false).firstMatch(raw);
      final url = match?.group(0);

      if (saveReadLater) {
        if (url == null) {
          _snack('Tidak ditemukan link https:// untuk disimpan ke Read Later.');
          return;
        }
        final res = await _deckService.addReadLater(url);
        _snack(res.message);
        if (overrideText != null) {
          widget.sharedTextNotifier?.value = null;
          if (mounted) setState(() => _incomingHandoffText = null);
        }
        return;
      }

      if (url != null) {
        final res = await _deckService.openUrlOnPc(url);
        _snack(res.ok ? 'Handoff: link dibuka di Helium PC.' : res.message);
      } else {
        await _service.pushClipboard(raw);
        _snack('Handoff: teks dikirim ke clipboard PC.');
      }

      if (overrideText != null) {
        widget.sharedTextNotifier?.value = null;
        if (mounted) setState(() => _incomingHandoffText = null);
      }
    } catch (e) {
      _snack('Gagal Handoff ke PC: $e');
    }
  }

  List<SharedFileItem> get _visibleFiles =>
      _pcFiles.where((f) => !_hiddenLocalNames.contains(f.name)).toList();

  String get _folderDisplayName {
    final raw = _pcFolder?.trim();
    if (raw == null || raw.isEmpty) return 'Downloads\\CoreDeck';
    final parts = raw.split(RegExp(r'[\\/]+')).where((p) => p.isNotEmpty).toList();
    return parts.isEmpty ? raw : parts.last;
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1800)),
    );
  }

  void _showAutoCopyHelpDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.content_copy_rounded, size: 20),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Cara Kerja Auto Copy',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        content: const Text(
          'Saat fitur ini aktif, setiap teks atau tautan yang kamu salin (Ctrl+C) di laptop akan otomatis langsung tersalin ke clipboard HP ini selama terhubung ke CoreDeck.',
          style: TextStyle(fontSize: 13.5, height: 1.45),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Mengerti'),
          ),
        ],
      ),
    );
  }

  Future<void> _pushPhoneClipboardToPc() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.isEmpty) {
        _snack('Clipboard HP kosong.');
        return;
      }
      await _service.pushClipboard(text);
      if (!mounted) return;
      setState(() => _pcClipboardText = text);
      _snack('Clipboard HP dikirim ke PC.');
    } catch (e) {
      _snack('Gagal kirim clipboard: $e');
    }
  }

  Future<void> _pushTypedTextToPc() async {
    final text = _clipInputCtrl.text.trim();
    if (text.isEmpty) return;
    try {
      await _service.pushClipboard(text);
      _clipInputCtrl.clear();
      if (!mounted) return;
      setState(() => _pcClipboardText = text);
      _snack('Teks disalin ke clipboard PC.');
    } catch (e) {
      _snack('Gagal kirim teks: $e');
    }
  }

  Future<void> _copyPcClipboardToPhone() async {
    try {
      final text = await _service.pullClipboard();
      if (text == null || text.isEmpty) {
        _snack('Clipboard PC kosong.');
        return;
      }
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      setState(() => _pcClipboardText = text);
      _snack('Clipboard PC disalin ke HP.');
    } catch (e) {
      _snack('Gagal ambil clipboard PC: $e');
    }
  }

  Future<void> _takeScreenshot() async {
    setState(() => _capturingScreenshot = true);
    try {
      HapticFeedback.lightImpact();
      final bytes = await _service.captureScreenshot();
      if (!mounted) return;
      setState(() {
        _screenshotBytes = bytes;
        _capturingScreenshot = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _capturingScreenshot = false);
      _snack('Gagal ambil screenshot: $e');
    }
  }

  void _openScreenshotFullscreen() {
    final bytes = _screenshotBytes;
    if (bytes == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImagePreviewScreen(
          imageBytes: bytes,
          title: 'PC Screenshot',
          filePrefix: 'CoreDeck_Screen',
        ),
      ),
    );
  }

  Future<void> _saveScreenshotToGallery() async {
    final bytes = _screenshotBytes;
    if (bytes == null) return;
    try {
      final saved = await NativeMediaBridge.saveJpegToGallery(
        bytes: bytes,
        fileName: 'CoreDeck_Screen_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      _snack('Screenshot disimpan ke Galeri ($saved)');
    } catch (e) {
      _snack('Gagal simpan ke Galeri: $e');
    }
  }

  Future<void> _shareScreenshot() async {
    final bytes = _screenshotBytes;
    if (bytes == null) return;
    try {
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/coredeck_screenshot_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: 'CoreDeck PC Screenshot');
    } catch (e) {
      _snack('Gagal share screenshot: $e');
    }
  }

  Future<void> _pickAndUploadFiles() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;

      final pickedFiles = result.files;
      int uploadedCount = 0;
      int skippedOversize = 0;
      int failedCount = 0;
      String? lastUploadedName;

      setState(() {
        _uploadingFile = true;
        _uploadTotalCount = pickedFiles.length;
        _uploadCurrentIndex = 0;
      });

      for (int i = 0; i < pickedFiles.length; i++) {
        if (!mounted) return;
        setState(() => _uploadCurrentIndex = i + 1);

        final picked = pickedFiles[i];
        try {
          Uint8List? bytes = picked.bytes;
          if (bytes == null && picked.path != null) {
            bytes = await File(picked.path!).readAsBytes();
          }
          if (bytes == null) {
            failedCount++;
            continue;
          }
          if (bytes.length > 50 * 1024 * 1024) {
            skippedOversize++;
            continue;
          }

          final saved = await _service.uploadFile(fileName: picked.name, bytes: bytes);
          _hiddenLocalNames.remove(saved.name);
          uploadedCount++;
          lastUploadedName = '${saved.name} (${saved.formattedSize})';
        } catch (_) {
          failedCount++;
        }
      }

      if (!mounted) return;
      setState(() {
        _uploadingFile = false;
        _uploadCurrentIndex = 0;
        _uploadTotalCount = 0;
        _folderExpanded = true;
      });

      if (uploadedCount == 1 && pickedFiles.length == 1 && lastUploadedName != null) {
        _snack('Terkirim ke PC: $lastUploadedName');
      } else if (uploadedCount > 0) {
        final extras = <String>[];
        if (skippedOversize > 0) extras.add('$skippedOversize melebihi 50 MB');
        if (failedCount > 0) extras.add('$failedCount gagal');
        final suffix = extras.isEmpty ? '' : ' (${extras.join(', ')})';
        _snack('$uploadedCount/${pickedFiles.length} file terkirim ke PC$suffix.');
      } else if (skippedOversize > 0) {
        _snack('Ukuran file maksimal 50 MB.');
      } else {
        _snack('Gagal mengirim file ke PC.');
      }

      await _refreshAll();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadingFile = false;
        _uploadCurrentIndex = 0;
        _uploadTotalCount = 0;
      });
      _snack('Gagal upload file: $e');
    }
  }

  Future<void> _downloadAndShareFile(SharedFileItem item) async {
    try {
      _snack('Mengunduh ${item.name}...');
      final bytes = await _service.downloadPcFile(item.name);
      final dir = await getTemporaryDirectory();
      final outFile = File('${dir.path}/${item.name}');
      await outFile.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(outFile.path)], text: item.name);
    } catch (e) {
      _snack('Gagal unduh file: $e');
    }
  }

  void _toggleSelectAllFiles(List<SharedFileItem> visibleFiles) {
    final allSelected =
        visibleFiles.isNotEmpty && _selectedFileNames.length == visibleFiles.length;
    setState(() {
      if (allSelected) {
        _selectedFileNames.clear();
        _multiSelectFiles = false;
      } else {
        _multiSelectFiles = true;
        _selectedFileNames
          ..clear()
          ..addAll(visibleFiles.map((f) => f.name));
      }
    });
  }

  Future<void> _confirmDeleteFiles(List<String> targetNames, {required String title}) async {
    if (targetNames.isEmpty) return;
    bool alsoDeleteOnPc = false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(title),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                targetNames.length == 1
                    ? 'Hapus "${targetNames.first}" dari daftar Drop?'
                    : 'Hapus ${targetNames.length} file dari daftar Drop?',
                style: const TextStyle(fontSize: 13.5),
              ),
              const SizedBox(height: 12),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
                title: const Text(
                  'Sekalian hapus file di PC',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                subtitle: const Text(
                  'Menghapus permanen dari Downloads\\CoreDeck di laptop',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: alsoDeleteOnPc,
                onChanged: (v) => setDialogState(() => alsoDeleteOnPc = v == true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Batal'),
            ),
            FilledButton(
              style: alsoDeleteOnPc
                  ? FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFDC2626),
                      foregroundColor: Colors.white,
                    )
                  : null,
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(alsoDeleteOnPc ? 'Hapus Permanen' : 'Hapus dari List'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;

    if (alsoDeleteOnPc) {
      try {
        final deleted = targetNames.length == 1
            ? (await _service.deletePcFile(targetNames.first).then((_) => 1))
            : await _service.deletePcFilesBatch(targetNames);
        if (!mounted) return;
        setState(() {
          _selectedFileNames.removeAll(targetNames);
          if (_selectedFileNames.isEmpty) _multiSelectFiles = false;
        });
        _snack('$deleted file dihapus permanen dari PC.');
        await _refreshAll();
      } catch (e) {
        _snack('Gagal hapus file di PC: $e');
      }
    } else {
      setState(() {
        _hiddenLocalNames.addAll(targetNames);
        _selectedFileNames.removeAll(targetNames);
        if (_selectedFileNames.isEmpty) _multiSelectFiles = false;
      });
      _snack('${targetNames.length} item dibersihkan dari list HP (file di PC aman).');
    }
  }

  Future<void> _openSmartUrl(String url) async {
    HapticFeedback.selectionClick();
    final opened = await NativeMediaBridge.openExternalUrl(url);
    if (!opened) {
      await Clipboard.setData(ClipboardData(text: url));
      _snack('Tidak ada browser tersedia — link disalin ke clipboard.');
    }
  }

  Future<void> _copySmartOtp(String code) async {
    HapticFeedback.lightImpact();
    await Clipboard.setData(ClipboardData(text: code));
    _snack('Kode OTP $code disalin ke HP!');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final errorColor = theme.colorScheme.error;
    final online = widget.connectionManager.status.isOnline;
    final visibleFiles = _visibleFiles;
    final allSelected =
        visibleFiles.isNotEmpty && _selectedFileNames.length == visibleFiles.length;
    final smartMatches = ClipboardSmartParser.parse(_pcClipboardText);

    return Column(
      children: [
        // Sub-tab Segmented Switcher: Drop | Browse PC
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              segments: const [
                ButtonSegment(
                  value: 0,
                  icon: Icon(Icons.bolt_rounded, size: 16),
                  label: Text('Drop'),
                ),
                ButtonSegment(
                  value: 1,
                  icon: Icon(Icons.folder_open_rounded, size: 16),
                  label: Text('Browse PC'),
                ),
              ],
              selected: {_subTabIndex},
              onSelectionChanged: (sel) {
                HapticFeedback.selectionClick();
                setState(() => _subTabIndex = sel.first);
              },
            ),
          ),
        ),
        Expanded(
          child: _subTabIndex == 1
              ? BrowsePcTab(
                  connectionManager: widget.connectionManager,
                  service: _service,
                )
              : RefreshIndicator(
                  onRefresh: () => _refreshAll(clearHidden: true),
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 112),
                    children: [
                      // Incoming Android Share Intent Handoff Banner
                      if (_incomingHandoffText != null && _incomingHandoffText!.isNotEmpty) ...[
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.send_to_mobile_rounded, size: 17, color: accent),
                                    const SizedBox(width: 8),
                                    const Expanded(
                                      child: Text(
                                        'Handoff dari Share HP',
                                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                      ),
                                    ),
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(Icons.close_rounded, size: 17),
                                      onPressed: () {
                                        widget.sharedTextNotifier?.value = null;
                                        setState(() => _incomingHandoffText = null);
                                      },
                                    ),
                                  ],
                                ),
                                Text(
                                  _incomingHandoffText!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: muted),
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: FilledButton.icon(
                                        onPressed: online
                                            ? () => _handoffPasteLinkToPc(overrideText: _incomingHandoffText)
                                            : null,
                                        icon: const Icon(Icons.laptop_windows_rounded, size: 16),
                                        label: const Text('Buka di Helium PC'),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton.icon(
                                      onPressed: online
                                          ? () => _handoffPasteLinkToPc(
                                                overrideText: _incomingHandoffText,
                                                saveReadLater: true,
                                              )
                                          : null,
                                      icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                                      label: const Text('Read Later'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Handoff HP -> PC Quick Bar
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'HANDOFF HP KE PC',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.7,
                                color: muted,
                              ),
                            ),
                          ),
                          FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            ),
                            onPressed: online ? () => _handoffPasteLinkToPc() : null,
                            icon: Icon(Icons.link_rounded, size: 16, color: online ? accent : muted),
                            label: const Text('Paste Link', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          ),
                          const SizedBox(width: 6),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            ),
                            onPressed: online ? () => _handoffPasteLinkToPc(saveReadLater: true) : null,
                            icon: const Icon(Icons.bookmark_add_outlined, size: 15),
                            label: const Text('Read Later', style: TextStyle(fontSize: 11.5)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),

                      // 1. Clipboard Sync Card + Clipboard History (10-15 items)
                      Text(
                        'CLIPBOARD SYNC (2 ARAH)',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.7,
                          color: muted,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Auto Copy dari PC ke HP',
                                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Cara kerja Auto Copy',
                                    visualDensity: VisualDensity.compact,
                                    onPressed: _showAutoCopyHelpDialog,
                                    icon: Icon(Icons.help_outline_rounded, size: 19, color: muted),
                                  ),
                                  Switch(
                                    value: _autoCopyFromPc,
                                    onChanged: (v) => setState(() => _autoCopyFromPc = v),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: theme.scaffoldBackgroundColor,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: theme.dividerColor),
                                ),
                                child: Text(
                                  (_pcClipboardText == null || _pcClipboardText!.isEmpty)
                                      ? 'Belum ada teks di clipboard PC.'
                                      : _pcClipboardText!,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: (_pcClipboardText == null || _pcClipboardText!.isEmpty)
                                        ? muted
                                        : null,
                                  ),
                                ),
                              ),
                              if (smartMatches.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    for (final code in smartMatches.otpCodes)
                                      ActionChip(
                                        avatar: Icon(Icons.password_rounded, size: 16, color: accent),
                                        label: Text(
                                          'Copy Kode · $code',
                                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                                        ),
                                        backgroundColor: accent.withValues(alpha: 0.12),
                                        side: BorderSide(color: accent.withValues(alpha: 0.45)),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                        onPressed: () => _copySmartOtp(code),
                                      ),
                                    for (final url in smartMatches.urls)
                                      ActionChip(
                                        avatar: Icon(Icons.open_in_new_rounded, size: 16, color: accent),
                                        label: Text(
                                          'Buka Link · ${ClipboardSmartParser.shortDisplayHost(url)}',
                                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                                        ),
                                        backgroundColor: theme.scaffoldBackgroundColor,
                                        side: BorderSide(color: accent.withValues(alpha: 0.45)),
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                        onPressed: () => _openSmartUrl(url),
                                      ),
                                  ],
                                ),
                              ],
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: FilledButton.tonalIcon(
                                      onPressed: online ? _pushPhoneClipboardToPc : null,
                                      icon: const Icon(Icons.upload_rounded, size: 17),
                                      label: const Text('HP ke PC'),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: online ? _copyPcClipboardToPhone : null,
                                      icon: const Icon(Icons.download_rounded, size: 17),
                                      label: const Text('PC ke HP'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: _clipInputCtrl,
                                      enabled: online,
                                      decoration: const InputDecoration(
                                        hintText: 'Kirim teks/link langsung ke PC...',
                                        isDense: true,
                                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                      ),
                                      onSubmitted: (_) => _pushTypedTextToPc(),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  IconButton.filled(
                                    onPressed: online ? _pushTypedTextToPc : null,
                                    icon: const Icon(Icons.send_rounded, size: 18),
                                  ),
                                ],
                              ),
                              if (_clipboardHistory.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                InkWell(
                                  borderRadius: BorderRadius.circular(8),
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    setState(() => _historyExpanded = !_historyExpanded);
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(vertical: 4),
                                    child: Row(
                                      children: [
                                        Icon(Icons.history_rounded, size: 16, color: accent),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            'Riwayat Clipboard (${_clipboardHistory.length})',
                                            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                                          ),
                                        ),
                                        Icon(
                                          _historyExpanded
                                              ? Icons.keyboard_arrow_up_rounded
                                              : Icons.keyboard_arrow_down_rounded,
                                          size: 18,
                                          color: muted,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                if (_historyExpanded) ...[
                                  const SizedBox(height: 6),
                                  for (final h in _clipboardHistory)
                                    Container(
                                      margin: const EdgeInsets.only(bottom: 6),
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                      decoration: BoxDecoration(
                                        color: theme.scaffoldBackgroundColor,
                                        borderRadius: BorderRadius.circular(9),
                                        border: Border.all(color: theme.dividerColor),
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              h.text,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontSize: 12),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          OutlinedButton.icon(
                                            style: OutlinedButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                              minimumSize: Size.zero,
                                            ),
                                            onPressed: () {
                                              HapticFeedback.lightImpact();
                                              Clipboard.setData(ClipboardData(text: h.text));
                                              _snack('Disalin ke clipboard HP.');
                                            },
                                            icon: const Icon(Icons.copy_rounded, size: 13),
                                            label: const Text('Copy', style: TextStyle(fontSize: 11)),
                                          ),
                                        ],
                                      ),
                                    ),
                                ],
                              ],
                            ],
                          ),
                        ),
                      ),

          const SizedBox(height: 18),
          // 2. 1-Tap Screenshot Card
          Text(
            '1-TAP SCREENSHOT PC KE HP',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.7,
              color: muted,
            ),
          ),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: (online && !_capturingScreenshot) ? _takeScreenshot : null,
                          icon: _capturingScreenshot
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: theme.colorScheme.onPrimary,
                                  ),
                                )
                              : const Icon(Icons.screenshot_monitor_rounded, size: 18),
                          label: Text(
                            _capturingScreenshot ? 'Mengambil...' : 'Ambil Screenshot Layar PC',
                          ),
                        ),
                      ),
                      if (_screenshotBytes != null) ...[
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          tooltip: 'Simpan ke Galeri',
                          onPressed: _saveScreenshotToGallery,
                          icon: const Icon(Icons.save_alt_rounded, size: 19),
                        ),
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          tooltip: 'Bagikan',
                          onPressed: _shareScreenshot,
                          icon: const Icon(Icons.share_rounded, size: 19),
                        ),
                      ],
                    ],
                  ),
                  if (_screenshotBytes != null) ...[
                    const SizedBox(height: 12),
                    GestureDetector(
                      onTap: _openScreenshotFullscreen,
                      child: Stack(
                        alignment: Alignment.bottomRight,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              _screenshotBytes!,
                              width: double.infinity,
                              fit: BoxFit.cover,
                            ),
                          ),
                          Container(
                            margin: const EdgeInsets.all(8),
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.68),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.fullscreen_rounded, color: Colors.white, size: 15),
                                SizedBox(width: 4),
                                Text(
                                  'Tap untuk zoom',
                                  style: TextStyle(color: Colors.white, fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 18),
          // 3. Fast File Transfer Section with Multi-File Upload & Collapsible Folder Dropdown
          Row(
            children: [
              Expanded(
                child: Text(
                  'TRANSFER FILE (LAN / USB)',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.7,
                    color: muted,
                  ),
                ),
              ),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                onPressed: (online && !_uploadingFile) ? _pickAndUploadFiles : null,
                icon: _uploadingFile
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                      )
                    : Icon(Icons.upload_file_rounded, size: 17, color: online ? accent : muted),
                label: Text(
                  _uploadingFile
                      ? 'Mengirim $_uploadCurrentIndex/$_uploadTotalCount...'
                      : 'Kirim File',
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (_uploadingFile) ...[
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.cloud_upload_outlined, size: 17, color: accent),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Mengirim $_uploadCurrentIndex/$_uploadTotalCount file...',
                            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: _uploadTotalCount > 0
                            ? (_uploadCurrentIndex / _uploadTotalCount).clamp(0.0, 1.0)
                            : null,
                        minHeight: 5,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),

          // Collapsible Folder Dropdown Card
          Card(
            child: Column(
              children: [
                InkWell(
                  borderRadius: BorderRadius.vertical(
                    top: const Radius.circular(12),
                    bottom: Radius.circular(_folderExpanded ? 0 : 12),
                  ),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _folderExpanded = !_folderExpanded);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: Icon(
                            _folderExpanded ? Icons.folder_open_rounded : Icons.folder_rounded,
                            size: 18,
                            color: accent,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _folderDisplayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              if (_pcFolder != null && _pcFolder!.isNotEmpty)
                                Text(
                                  _pcFolder!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: muted),
                                ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: theme.scaffoldBackgroundColor,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: theme.dividerColor),
                          ),
                          child: Text(
                            '${visibleFiles.length} file',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: muted,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        AnimatedRotation(
                          turns: _folderExpanded ? 0.5 : 0.0,
                          duration: const Duration(milliseconds: 180),
                          child: Icon(Icons.keyboard_arrow_down_rounded, size: 22, color: muted),
                        ),
                      ],
                    ),
                  ),
                ),

                if (_folderExpanded) ...[
                  Divider(height: 1, color: theme.dividerColor),
                  if (visibleFiles.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        online
                            ? 'Belum ada file di daftar Drop. Tarik ke bawah untuk refresh atau kirim file dari HP.'
                            : 'Hubungkan ke PC untuk transfer file.',
                        style: TextStyle(fontSize: 12.5, color: muted),
                      ),
                    )
                  else ...[
                    // Expanded Folder Toolbar: Select All / Batal Semua + Clear
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
                      child: Row(
                        children: [
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              foregroundColor: allSelected ? accent : null,
                              side: BorderSide(
                                color: allSelected ? accent : theme.dividerColor,
                              ),
                            ),
                            onPressed: () => _toggleSelectAllFiles(visibleFiles),
                            icon: Icon(
                              allSelected
                                  ? Icons.deselect_rounded
                                  : Icons.select_all_rounded,
                              size: 16,
                            ),
                            label: Text(
                              allSelected ? 'Batal Semua' : 'Select All',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: _multiSelectFiles ? 'Keluar Mode Pilih' : 'Pilih Beberapa',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(
                              _multiSelectFiles
                                  ? Icons.checklist_rounded
                                  : Icons.check_box_outline_blank_rounded,
                              size: 19,
                              color: _multiSelectFiles ? accent : muted,
                            ),
                            onPressed: () {
                              setState(() {
                                _multiSelectFiles = !_multiSelectFiles;
                                if (!_multiSelectFiles) _selectedFileNames.clear();
                              });
                            },
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () => _confirmDeleteFiles(
                              visibleFiles.map((f) => f.name).toList(),
                              title: 'Bersihkan Semua File?',
                            ),
                            child: const Text('Clear', style: TextStyle(fontSize: 12)),
                          ),
                        ],
                      ),
                    ),
                    if (_selectedFileNames.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                        child: SizedBox(
                          width: double.infinity,
                          child: FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              foregroundColor: errorColor,
                            ),
                            onPressed: () => _confirmDeleteFiles(
                              _selectedFileNames.toList(),
                              title: 'Hapus ${_selectedFileNames.length} File Dipilih?',
                            ),
                            icon: const Icon(Icons.delete_outline_rounded, size: 18),
                            label: Text('Hapus Terpilih (${_selectedFileNames.length})'),
                          ),
                        ),
                      ),
                    ListView.separated(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
                      itemCount: visibleFiles.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (_, idx) {
                        final f = visibleFiles[idx];
                        final selected = _selectedFileNames.contains(f.name);
                        return Container(
                          decoration: BoxDecoration(
                            color: theme.scaffoldBackgroundColor,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: selected ? accent : theme.dividerColor,
                              width: selected ? 1.3 : 1,
                            ),
                          ),
                          child: ListTile(
                            dense: true,
                            leading: _multiSelectFiles
                                ? Checkbox(
                                    value: selected,
                                    onChanged: (checked) {
                                      setState(() {
                                        if (checked == true) {
                                          _selectedFileNames.add(f.name);
                                        } else {
                                          _selectedFileNames.remove(f.name);
                                        }
                                      });
                                    },
                                  )
                                : Icon(Icons.insert_drive_file_outlined, color: accent, size: 20),
                            title: Text(
                              f.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              f.formattedSize,
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                            onTap: _multiSelectFiles
                                ? () {
                                    setState(() {
                                      if (selected) {
                                        _selectedFileNames.remove(f.name);
                                      } else {
                                        _selectedFileNames.add(f.name);
                                      }
                                    });
                                  }
                                : null,
                            trailing: _multiSelectFiles
                                ? null
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        tooltip: 'Unduh & Bagikan ke HP',
                                        visualDensity: VisualDensity.compact,
                                        icon: const Icon(Icons.download_rounded, size: 20),
                                        onPressed: online ? () => _downloadAndShareFile(f) : null,
                                      ),
                                      IconButton(
                                        tooltip: 'Hapus',
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 19,
                                          color: errorColor,
                                        ),
                                        onPressed: () => _confirmDeleteFiles(
                                          [f.name],
                                          title: 'Hapus File?',
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ],
            ),
          ),
        ],
      ),
                ),
        ),
      ],
    );
  }
}
