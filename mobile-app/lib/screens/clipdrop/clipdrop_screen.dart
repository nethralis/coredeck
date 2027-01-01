import 'dart:async';
import 'dart:io';
import 'dart:ui' show lerpDouble;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipboard_smart_parser.dart';
import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/download_manager.dart';
import '../../core/jarvis_controller.dart';
import '../../core/native_media_bridge.dart';
import '../../core/sync_utils_controller.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import '../image_preview_screen.dart';
import 'browse_pc_tab.dart';
import 'file_reader_screen.dart';

class ClipDropScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final JarvisController? jarvisController;
  final ValueNotifier<String?>? sharedTextNotifier;
  final ValueNotifier<int>? openDownloadsRequestNotifier;
  final ValueChanged<int>? onRequestAdjacentMainTab;

  const ClipDropScreen({
    super.key,
    required this.connectionManager,
    this.jarvisController,
    this.sharedTextNotifier,
    this.openDownloadsRequestNotifier,
    this.onRequestAdjacentMainTab,
  });

  @override
  State<ClipDropScreen> createState() => _ClipDropScreenState();
}

class _ClipDropScreenState extends State<ClipDropScreen> {
  late final ClipDropService _service;
  late final DeckService _deckService;
  late final PageController _subTabPageCtrl;
  final TextEditingController _clipInputCtrl = TextEditingController();
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  int _subTabIndex = 0; // 0 = Drop, 1 = Files, 2 = Downloads
  int? _programmaticSubTabTarget;
  bool _edgeHapticFired = false;
  bool _lockInnerSwipe = false;
  final Set<int> _bottomZonePointers = <int>{};
  bool _dragStartedAtLeftEdge = false;
  bool _dragStartedAtRightEdge = false;
  bool _edgeHandoffTriggered = false;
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
    if ((widget.openDownloadsRequestNotifier?.value ?? 0) > 0) {
      _subTabIndex = 2;
    }
    _subTabPageCtrl = PageController(initialPage: _subTabIndex);
    DownloadManager.instance.init();
    widget.connectionManager.addListener(_onConnectionChanged);
    widget.jarvisController?.latestClipDropScreenshot.addListener(_onNaraScreenshot);
    widget.sharedTextNotifier?.addListener(_onSharedHandoffUpdated);
    widget.openDownloadsRequestNotifier?.addListener(_onOpenDownloadsRequested);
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
    widget.openDownloadsRequestNotifier?.removeListener(_onOpenDownloadsRequested);
    widget.connectionManager.removeListener(_onConnectionChanged);
    _subTabPageCtrl.dispose();
    _clipInputCtrl.dispose();
    super.dispose();
  }

  void _selectSubTab(int idx) {
    final target = idx.clamp(0, 2);
    if (target == _subTabIndex) return;
    _programmaticSubTabTarget = target;
    setState(() => _subTabIndex = target);
    if (_subTabPageCtrl.hasClients) {
      _subTabPageCtrl
          .animateToPage(
            target,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
        if (_programmaticSubTabTarget == target) {
          _programmaticSubTabTarget = null;
        }
      });
    } else {
      _programmaticSubTabTarget = null;
    }
  }

  void _onOpenDownloadsRequested() {
    if (!mounted) return;
    _selectSubTab(2);
  }

  void _handleZonePointerDown(PointerDownEvent event, double splitY) {
    final isBottomThird = event.localPosition.dy >= splitY;
    if (isBottomThird) {
      _bottomZonePointers.add(event.pointer);
      if (!_lockInnerSwipe) {
        setState(() => _lockInnerSwipe = true);
      }
    } else if (_bottomZonePointers.isEmpty && _lockInnerSwipe) {
      setState(() => _lockInnerSwipe = false);
    }
  }

  void _handleZonePointerUpOrCancel(PointerEvent event) {
    _bottomZonePointers.remove(event.pointer);
    if (_bottomZonePointers.isEmpty && _lockInnerSwipe) {
      setState(() => _lockInnerSwipe = false);
    }
  }

  void _onSharedHandoffUpdated() {
    final shared = widget.sharedTextNotifier?.value;
    if (shared != null && shared.trim().isNotEmpty && mounted) {
      setState(() {
        _subTabIndex = 0;
        _incomingHandoffText = shared.trim();
      });
      if (_subTabPageCtrl.hasClients) {
        _subTabPageCtrl.animateToPage(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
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
      _snack('Gambar dari Clipboard PC siap: $fname');
      if (widget.connectionManager.status.isOnline) {
        unawaited(
          SyncUtilsController.instance.handleIncomingPcClipboardImage(
            widget.connectionManager,
            fname,
          ),
        );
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
        _snack('Clipboard HP kosong, salin link dulu.');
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
    showGlassConfirmDialog(
      context: context,
      title: 'Cara Kerja Auto Copy',
      message:
          'Saat fitur ini aktif, setiap teks atau tautan yang disalin (Ctrl+C) di laptop otomatis tersalin ke clipboard HP selama terhubung ke CoreDeck.',
      icon: Icons.content_copy_rounded,
      showCancel: false,
      confirmLabel: 'Mengerti',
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
    HapticFeedback.lightImpact();
    _snack('Mengunduh ${item.name}...');
    try {
      final rec = await DownloadManager.instance.downloadClipDropFile(
        connectionManager: widget.connectionManager,
        fileName: item.name,
        expectedBytes: item.sizeBytes,
      );
      if (!mounted) return;
      if (rec != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${rec.fileName} tersimpan di ${DownloadManager.instance.shortFolderName}'),
            duration: const Duration(milliseconds: 2200),
            action: SnackBarAction(
              label: 'Downloads',
              onPressed: () {
                if (mounted) _selectSubTab(2);
              },
            ),
          ),
        );
      } else {
        _snack('Gagal mengunduh ${item.name}.');
      }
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

    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => GlassDialogShell(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              Text(
                targetNames.length == 1
                    ? 'Hapus "${targetNames.first}" dari daftar Drop?'
                    : 'Hapus ${targetNames.length} file dari daftar Drop?',
                style: const TextStyle(
                  fontSize: 13.5,
                  color: GlassDialogTokens.textMuted,
                ),
              ),
              const SizedBox(height: 10),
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
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Batal'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: alsoDeleteOnPc
                        ? FilledButton.styleFrom(
                            backgroundColor: const Color(0xFFD16969),
                            foregroundColor: Colors.white,
                          )
                        : null,
                    onPressed: () => Navigator.of(ctx).pop(true),
                    child: Text(alsoDeleteOnPc ? 'Hapus Permanen' : 'Hapus dari List'),
                  ),
                ],
              ),
            ],
          ),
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
      _snack('Tidak ada browser tersedia, link disalin ke clipboard.');
    }
  }

  Future<void> _copySmartOtp(String code) async {
    HapticFeedback.lightImpact();
    await Clipboard.setData(ClipboardData(text: code));
    _snack('Kode OTP $code disalin ke HP!');
  }

  Future<void> _copyPcClipboardImageToPhone(PcClipboardImage img) async {
    HapticFeedback.lightImpact();
    final ok = await NativeMediaBridge.copyImageToClipboard(
      bytes: img.bytes,
      fileName: img.fileName,
    );
    _snack(ok ? 'Gambar disalin ke Clipboard HP!' : 'Gagal menyalin gambar ke Clipboard HP.');
  }

  Future<void> _savePcClipboardImageToGallery(PcClipboardImage img) async {
    HapticFeedback.lightImpact();
    try {
      final saved = await NativeMediaBridge.saveJpegToGallery(
        bytes: img.bytes,
        fileName: img.fileName,
      );
      _snack('Disimpan ke Galeri ($saved)');
    } catch (e) {
      _snack('Gagal simpan ke Galeri: $e');
    }
  }

  Future<void> _pickAndPushImageToPcClipboard() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) return;
      final file = picked.files.first;
      Uint8List? bytes = file.bytes;
      if (bytes == null && file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      }
      if (bytes == null || bytes.isEmpty) {
        _snack('Gagal membaca file gambar.');
        return;
      }
      await _service.pushClipboardImage(bytes: bytes, fileName: file.name);
      _snack('Gambar disalin ke Clipboard PC! (Siap Ctrl+V)');
    } catch (e) {
      _snack('Gagal kirim gambar ke Clipboard PC: $e');
    }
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
    final topPad = MediaQuery.paddingOf(context).top;

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportHeight =
            constraints.maxHeight.isFinite && constraints.maxHeight > 0
                ? constraints.maxHeight
                : MediaQuery.sizeOf(context).height;
        final splitY = viewportHeight * (2.0 / 3.0);

        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (event) => _handleZonePointerDown(event, splitY),
          onPointerUp: _handleZonePointerUpOrCancel,
          onPointerCancel: _handleZonePointerUpOrCancel,
          child: Padding(
            padding: EdgeInsets.only(top: topPad),
            child: Column(
              children: [
                // Sub-tab Segmented Switcher: Drop | Browse PC | Downloads
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: AnimatedBuilder(
                    animation: DownloadManager.instance,
                    builder: (_, __) {
                      final activeDownloads = DownloadManager.instance.activeCount;
                      return _FilesSegmentedBar(
                        selectedIndex: _subTabIndex,
                        activeDownloadCount: activeDownloads,
                        accent: accent,
                        muted: muted,
                        onSelected: (idx) {
                          _selectSubTab(idx);
                        },
                      );
                    },
                  ),
                ),
                Expanded(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      if (notification.depth != 0) return false;
                      if (notification is ScrollStartNotification) {
                        _edgeHapticFired = false;
                        _edgeHandoffTriggered = false;
                        if (notification.dragDetails != null && !_lockInnerSwipe) {
                          final m = notification.metrics;
                          _dragStartedAtLeftEdge =
                              _subTabIndex == 0 && m.pixels <= m.minScrollExtent + 1.0;
                          _dragStartedAtRightEdge =
                              _subTabIndex == 2 && m.pixels >= m.maxScrollExtent - 1.0;
                        } else {
                          _dragStartedAtLeftEdge = false;
                          _dragStartedAtRightEdge = false;
                        }
                      } else if (notification is ScrollUpdateNotification &&
                          notification.dragDetails != null &&
                          !_lockInnerSwipe) {
                        final m = notification.metrics;
                        final overscrolledLeft = m.pixels < m.minScrollExtent - 18;
                        final overscrolledRight = m.pixels > m.maxScrollExtent + 18;
                        final overscrolled = overscrolledLeft || overscrolledRight;
                        if (overscrolled && !_edgeHapticFired) {
                          _edgeHapticFired = true;
                          HapticFeedback.selectionClick();
                        } else if (!overscrolled &&
                            m.pixels >= m.minScrollExtent &&
                            m.pixels <= m.maxScrollExtent) {
                          _edgeHapticFired = false;
                        }

                        if (!_edgeHandoffTriggered &&
                            widget.onRequestAdjacentMainTab != null) {
                          if (_dragStartedAtLeftEdge &&
                              m.pixels < m.minScrollExtent - 36.0) {
                            _edgeHandoffTriggered = true;
                            widget.onRequestAdjacentMainTab!(-1);
                          } else if (_dragStartedAtRightEdge &&
                              m.pixels > m.maxScrollExtent + 36.0) {
                            _edgeHandoffTriggered = true;
                            widget.onRequestAdjacentMainTab!(1);
                          }
                        }
                      } else if (notification is ScrollEndNotification) {
                        _edgeHapticFired = false;
                        _dragStartedAtLeftEdge = false;
                        _dragStartedAtRightEdge = false;
                        _edgeHandoffTriggered = false;
                      }
                      return false;
                    },
                    child: PageView(
                      key: const ValueKey('files_inner_page_view'),
                      controller: _subTabPageCtrl,
                      physics: _lockInnerSwipe
                          ? const NeverScrollableScrollPhysics()
                          : const BouncingScrollPhysics(),
                      onPageChanged: (idx) {
                if (_programmaticSubTabTarget != null) {
                  if (idx == _programmaticSubTabTarget) {
                    _programmaticSubTabTarget = null;
                  } else {
                    return;
                  }
                }
                if (idx != _subTabIndex) {
                  HapticFeedback.selectionClick();
                  setState(() => _subTabIndex = idx);
                }
              },
            children: [
              RefreshIndicator(
                onRefresh: () => _refreshAll(clearHidden: true),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 148),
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
                              'Handoff ke PC',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                letterSpacing: -0.1,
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
                            icon: Icon(Icons.link_rounded, size: 16, color: online ? theme.colorScheme.onPrimary : muted),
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
                        'Clipboard Sync',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.1,
                          color: muted,
                        ),
                      ),
                      const SizedBox(height: 8),
                      GlassSurface(
                        borderRadius: BorderRadius.circular(18),
                        padding: EdgeInsets.zero,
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
                                    onChanged: (v) {
                                      HapticFeedback.selectionClick();
                                      setState(() => _autoCopyFromPc = v);
                                    },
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
                              const SizedBox(height: 8),
                              SizedBox(
                                width: double.infinity,
                                child: OutlinedButton.icon(
                                  onPressed: online ? _pickAndPushImageToPcClipboard : null,
                                  icon: const Icon(Icons.add_photo_alternate_outlined, size: 17),
                                  label: const Text('Kirim Gambar ke Clipboard PC'),
                                ),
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

          const SizedBox(height: 14),
          // 1b. Live PC Clipboard Image Card (PC -> HP)
          ValueListenableBuilder<PcClipboardImage?>(
            valueListenable: SyncUtilsController.instance.latestPcImage,
            builder: (context, pcImg, _) {
              if (pcImg == null) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Gambar Clipboard PC',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.1,
                              color: muted,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Tutup pratinjau',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.close_rounded, size: 17, color: muted),
                          onPressed: () {
                            SyncUtilsController.instance.latestPcImage.value = null;
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    GlassSurface(
                      enableBlur: false,
                      borderRadius: BorderRadius.circular(18),
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          GestureDetector(
                            onTap: () {
                              Navigator.of(context).push(
                                MaterialPageRoute(
                                  builder: (_) => ImagePreviewScreen(
                                    imageBytes: pcImg.bytes,
                                    title: pcImg.fileName,
                                    filePrefix: 'Qove_Clip',
                                  ),
                                ),
                              );
                            },
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: Image.memory(
                                pcImg.bytes,
                                width: double.infinity,
                                height: 180,
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            pcImg.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: () => _copyPcClipboardImageToPhone(pcImg),
                                  icon: const Icon(Icons.content_copy_rounded, size: 16),
                                  label: const Text('Copy ke Clipboard HP'),
                                ),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton.icon(
                                onPressed: () => _savePcClipboardImageToGallery(pcImg),
                                icon: const Icon(Icons.save_alt_rounded, size: 16),
                                label: const Text('Save'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),

          // 2. 1-Tap Screenshot Card
          Text(
            'Screenshot PC',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: muted,
            ),
          ),
          const SizedBox(height: 8),
          GlassSurface(
            borderRadius: BorderRadius.circular(18),
            padding: EdgeInsets.zero,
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
                  'Transfer File',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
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
                        child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.onPrimary),
                      )
                    : Icon(Icons.upload_file_rounded, size: 17, color: online ? theme.colorScheme.onPrimary : muted),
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
          GlassSurface(
            borderRadius: BorderRadius.circular(18),
            padding: EdgeInsets.zero,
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
                        Text(
                          '${visibleFiles.length} file',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: muted,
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
                                        tooltip: 'Download ke HP',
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
              BrowsePcTab(
                connectionManager: widget.connectionManager,
                service: _service,
                onOpenDownloads: () => _selectSubTab(2),
              ),
              _DownloadsTabView(
                accent: accent,
                muted: muted,
                errorColor: errorColor,
                onSnack: _snack,
              ),
            ],
          ),
          ),
        ),
      ],
    ),
          ),
        );
      },
    );
  }
}

/// Draggable / swipeable top segmented navbar (`Drop / Files / Downloads`) matching
/// the buttery horizontal slide physics & haptics of the main bottom pill navbar.
class _FilesSegmentedBar extends StatefulWidget {
  final int selectedIndex;
  final int activeDownloadCount;
  final Color accent;
  final Color muted;
  final ValueChanged<int> onSelected;

  const _FilesSegmentedBar({
    required this.selectedIndex,
    required this.activeDownloadCount,
    required this.accent,
    required this.muted,
    required this.onSelected,
  });

  @override
  State<_FilesSegmentedBar> createState() => _FilesSegmentedBarState();
}

class _FilesSegmentedBarState extends State<_FilesSegmentedBar>
    with SingleTickerProviderStateMixin {
  static const _snapCurve = Curves.easeOutCubic;
  static const _tabs = [
    (label: 'Drop', icon: Icons.bolt_rounded),
    (label: 'Files', icon: Icons.folder_open_rounded),
    (label: 'Downloads', icon: Icons.download_rounded),
  ];

  late final AnimationController _pillAnimCtrl;
  double? _dragOffset;
  int _lastCrossedTab = 0;
  double _animFrom = 0.0;
  double _animTo = 0.0;

  double get _maxIndex => (_tabs.length - 1).toDouble();

  double get _animatedOffset {
    final t = _snapCurve.transform(_pillAnimCtrl.value);
    return lerpDouble(_animFrom, _animTo, t) ?? _animTo;
  }

  double get _indicatorOffset => _dragOffset ?? _animatedOffset;

  double _dxToTabOffset(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return widget.selectedIndex.toDouble();
    final pillW = trackWidth / _tabs.length;
    final travel = trackWidth - pillW;
    if (travel <= 1.0) return 0.0;
    final norm = ((localDx - pillW * 0.5) / travel).clamp(0.0, 1.0);
    return norm * _maxIndex;
  }

  int _dxToTabIndex(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return widget.selectedIndex;
    final raw = (localDx / (trackWidth / _tabs.length)).floor();
    return raw.clamp(0, _tabs.length - 1);
  }

  @override
  void initState() {
    super.initState();
    _animFrom = widget.selectedIndex.toDouble();
    _animTo = _animFrom;
    _lastCrossedTab = widget.selectedIndex;
    _pillAnimCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1.0,
    );
  }

  @override
  void didUpdateWidget(covariant _FilesSegmentedBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_dragOffset != null) return;
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      final target = widget.selectedIndex.toDouble();
      if ((_animTo - target).abs() > 0.001) {
        _animFrom = _animatedOffset;
        _animTo = target;
        _lastCrossedTab = widget.selectedIndex;
        _pillAnimCtrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _pillAnimCtrl.dispose();
    super.dispose();
  }

  void _commitToTab(int target, {required double fromOffset}) {
    final clampedTarget = target.clamp(0, _tabs.length - 1);
    setState(() {
      _dragOffset = null;
      _lastCrossedTab = clampedTarget;
      _animFrom = fromOffset;
      _animTo = clampedTarget.toDouble();
    });
    _pillAnimCtrl.forward(from: 0.0);
    widget.onSelected(clampedTarget);
  }

  void _handleTapUp(TapUpDetails details, double trackWidth) {
    final target = _dxToTabIndex(details.localPosition.dx, trackWidth);
    HapticFeedback.selectionClick();
    _commitToTab(target, fromOffset: _indicatorOffset);
  }

  void _handleDragStart(DragStartDetails details, double trackWidth) {
    _pillAnimCtrl.stop();
    final nextOffset = _dxToTabOffset(details.localPosition.dx, trackWidth);
    final crossed = nextOffset.round().clamp(0, _tabs.length - 1);
    HapticFeedback.selectionClick();
    setState(() {
      _dragOffset = nextOffset;
      _lastCrossedTab = crossed;
    });
  }

  void _handleDragUpdate(DragUpdateDetails details, double trackWidth) {
    final nextOffset = _dxToTabOffset(details.localPosition.dx, trackWidth);
    final crossed = nextOffset.round().clamp(0, _tabs.length - 1);
    if (crossed != _lastCrossedTab) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _dragOffset = nextOffset;
      _lastCrossedTab = crossed;
    });
  }

  void _handleDragEnd(DragEndDetails details) {
    final start = _dragOffset ?? _animatedOffset;
    final velocity = details.primaryVelocity ?? 0.0;
    int target = start.round().clamp(0, _tabs.length - 1);
    if (velocity > 380 && target < _tabs.length - 1 && (start - target) > -0.25) {
      target += 1;
    } else if (velocity < -380 && target > 0 && (start - target) < 0.25) {
      target -= 1;
    }
    if (target != _lastCrossedTab) {
      HapticFeedback.selectionClick();
    }
    _commitToTab(target, fromOffset: start);
  }

  void _handleDragCancel() {
    final start = _dragOffset ?? _animatedOffset;
    _commitToTab(start.round().clamp(0, _tabs.length - 1), fromOffset: start);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = widget.accent;
    final muted = widget.muted;

    return GlassSurface(
      key: const ValueKey('files_swipeable_segmented_bar'),
      enableBlur: false,
      borderRadius: BorderRadius.circular(22),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: SizedBox(
        height: 40,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final trackWidth = constraints.maxWidth;

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (d) => _handleTapUp(d, trackWidth),
              onHorizontalDragStart: (d) => _handleDragStart(d, trackWidth),
              onHorizontalDragUpdate: (d) => _handleDragUpdate(d, trackWidth),
              onHorizontalDragEnd: _handleDragEnd,
              onHorizontalDragCancel: _handleDragCancel,
              child: AnimatedBuilder(
                animation: _pillAnimCtrl,
                builder: (context, _) {
                  final offset = _indicatorOffset;
                  final activeIdx = offset.round().clamp(0, _tabs.length - 1);

                  return Row(
                    children: [
                      for (int i = 0; i < _tabs.length; i++)
                        Expanded(
                          child: Builder(
                            builder: (_) {
                              final proximity =
                                  (1.0 - (offset - i).abs()).clamp(0.0, 1.0);
                              final isPrimary = activeIdx == i;
                              final color =
                                  Color.lerp(muted, accent, proximity) ?? muted;

                              return Center(
                                child: AnimatedScale(
                                  duration: const Duration(milliseconds: 160),
                                  curve: Curves.easeOutCubic,
                                  scale: isPrimary ? 1.03 : 1.0,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          _tabs[i].icon,
                                          size: 15,
                                          color: color,
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(
                                          child: Text(
                                            _tabs[i].label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: isPrimary
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                              color: color,
                                            ),
                                          ),
                                        ),
                                        if (i == 2 && widget.activeDownloadCount > 0) ...[
                                          const SizedBox(width: 4),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 5,
                                              vertical: 1,
                                            ),
                                            decoration: BoxDecoration(
                                              color: accent,
                                              borderRadius: BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              '${widget.activeDownloadCount}',
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w700,
                                                color: theme.colorScheme.onPrimary,
                                                fontFeatures: const [
                                                  FontFeature.tabularFigures(),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                    ],
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }
}

class _DownloadsTabView extends StatelessWidget {
  final Color accent;
  final Color muted;
  final Color errorColor;
  final ValueChanged<String> onSnack;

  const _DownloadsTabView({
    required this.accent,
    required this.muted,
    required this.errorColor,
    required this.onSnack,
  });

  IconData _iconForRecord(DownloadedFileRecord rec) {
    if (rec.isImage) return Icons.image_outlined;
    final lower = rec.fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return Icons.picture_as_pdf_outlined;
    if (rec.isDocument) return Icons.description_outlined;
    if (lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.webm')) {
      return Icons.play_circle_outline_rounded;
    }
    if (lower.endsWith('.mp3') || lower.endsWith('.wav') || lower.endsWith('.flac')) {
      return Icons.audiotrack_rounded;
    }
    if (lower.endsWith('.zip') || lower.endsWith('.rar') || lower.endsWith('.7z')) {
      return Icons.folder_zip_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  Future<void> _openRecord(BuildContext context, DownloadedFileRecord rec) async {
    final file = File(rec.localPath);
    if (!await file.exists()) {
      onSnack('File sudah tidak ada di penyimpanan HP.');
      return;
    }
    try {
      if (rec.isImage) {
        final bytes = await file.readAsBytes();
        if (!context.mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ImagePreviewScreen(
              imageBytes: bytes,
              title: rec.fileName,
              filePrefix: 'CoreDeck_DL',
            ),
          ),
        );
        return;
      }
      if (rec.isDocument) {
        final bytes = await file.readAsBytes();
        if (!context.mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => FileReaderScreen(
              fileName: rec.fileName,
              bytes: bytes,
              mimeType: rec.mimeType,
            ),
          ),
        );
        return;
      }
      await DownloadManager.instance.shareRecord(rec);
    } catch (e) {
      onSnack('Gagal membuka file: $e');
    }
  }

  Future<void> _confirmDeleteRecord(
    BuildContext context,
    DownloadedFileRecord rec,
  ) async {
    final ok = await showGlassConfirmDialog(
      context: context,
      title: 'Hapus File Download?',
      message: 'Hapus "${rec.fileName}" dari riwayat dan penyimpanan HP?',
      icon: Icons.delete_outline_rounded,
      cancelLabel: 'Batal',
      confirmLabel: 'Hapus',
      danger: true,
    );
    if (ok == true) {
      await DownloadManager.instance.deleteRecord(rec, deleteFileFromStorage: true);
      onSnack('${rec.fileName} dihapus.');
    }
  }

  Future<void> _openRecordMenu(
    BuildContext context,
    DownloadedFileRecord rec,
  ) async {
    final action = await showGlassOptionsSheet<String>(
      context: context,
      title: rec.fileName,
      subtitle: rec.formattedSize,
      options: [
        const GlassOptionItem<String>(
          value: 'open',
          label: 'Buka',
          icon: Icons.open_in_new_rounded,
        ),
        const GlassOptionItem<String>(
          value: 'share',
          label: 'Share',
          icon: Icons.share_rounded,
        ),
        if (rec.isImage)
          const GlassOptionItem<String>(
            value: 'gallery',
            label: 'Simpan ke Galeri',
            icon: Icons.photo_library_outlined,
          ),
        const GlassOptionItem<String>(
          value: 'delete',
          label: 'Hapus',
          icon: Icons.delete_outline_rounded,
          danger: true,
        ),
      ],
    );
    if (!context.mounted || action == null) return;
    if (action == 'open') {
      await _openRecord(context, rec);
    } else if (action == 'share') {
      try {
        await DownloadManager.instance.shareRecord(rec);
      } catch (e) {
        onSnack('Gagal share: $e');
      }
    } else if (action == 'gallery') {
      try {
        final saved = await DownloadManager.instance.saveRecordToGallery(rec);
        onSnack('Disimpan ke Galeri ($saved)');
      } catch (e) {
        onSnack('Gagal simpan ke Galeri: $e');
      }
    } else if (action == 'delete') {
      await _confirmDeleteRecord(context, rec);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dm = DownloadManager.instance;

    return AnimatedBuilder(
      animation: dm,
      builder: (context, _) {
        final active = dm.activeTasks;
        final failed = dm.failedTasks;
        final completed = dm.completedFiles;

        return RefreshIndicator(
          onRefresh: dm.refreshExistence,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
            children: [
              // Destination Folder Banner
              GlassSurface(
                enableBlur: false,
                borderRadius: BorderRadius.circular(18),
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(Icons.folder_outlined, size: 19, color: accent),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Folder Tujuan Download',
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                dm.displayFolderPath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.tonalIcon(
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 38),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                            ),
                            onPressed: () async {
                              HapticFeedback.selectionClick();
                              try {
                                final picked = await dm.pickCustomFolder();
                                if (picked != null) {
                                  onSnack('Folder download diubah ke $picked');
                                }
                              } catch (e) {
                                onSnack('Gagal memilih folder: $e');
                              }
                            },
                            icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                            label: const Text('Ganti Folder'),
                          ),
                        ),
                        if (dm.customFolderPath != null) ...[
                          const SizedBox(width: 8),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(0, 38),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                            ),
                            onPressed: () async {
                              HapticFeedback.selectionClick();
                              await dm.resetDefaultFolder();
                              onSnack('Folder download dikembalikan ke default.');
                            },
                            child: const Text('Default'),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),

              // Active Downloads
              if (active.isNotEmpty) ...[
                const SizedBox(height: 18),
                Text(
                  'Sedang Mengunduh (${active.length})',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: muted,
                  ),
                ),
                const SizedBox(height: 8),
                for (final task in active) ...[
                  GlassSurface(
                    enableBlur: false,
                    borderRadius: BorderRadius.circular(16),
                    highlightColor: accent,
                    padding: const EdgeInsets.all(13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.downloading_rounded, size: 18, color: accent),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                task.fileName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              task.progress != null
                                  ? '${(task.progress! * 100).round()}%'
                                  : '...',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: accent,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: LinearProgressIndicator(
                            value: task.progress,
                            minHeight: 5,
                            backgroundColor: theme.dividerColor,
                            valueColor: AlwaysStoppedAnimation<Color>(accent),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Text(
                              task.formattedTransfer,
                              style: TextStyle(
                                fontSize: 11,
                                color: muted,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                            const Spacer(),
                            if (task.formattedSpeed.isNotEmpty)
                              Text(
                                task.formattedSpeed,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: muted,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ],

              // Failed Downloads
              if (failed.isNotEmpty) ...[
                const SizedBox(height: 14),
                for (final task in failed) ...[
                  GlassSurface(
                    enableBlur: false,
                    borderRadius: BorderRadius.circular(14),
                    borderColor: errorColor.withValues(alpha: 0.45),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline_rounded, size: 18, color: errorColor),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                task.fileName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                task.error ?? 'Download gagal',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: errorColor),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: 'Tutup',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.close_rounded, size: 17, color: muted),
                          onPressed: () => dm.clearFailedTask(task.id),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ],

              // Completed Files
              const SizedBox(height: 18),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'File Terunduh (${completed.length})',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                  ),
                  if (completed.any((r) => !r.exists))
                    TextButton(
                      onPressed: dm.clearMissingRecords,
                      child: const Text('Bersihkan hilang', style: TextStyle(fontSize: 12)),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (completed.isEmpty)
                GlassSurface(
                  enableBlur: false,
                  borderRadius: BorderRadius.circular(16),
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    children: [
                      Icon(Icons.download_done_rounded, size: 28, color: muted),
                      const SizedBox(height: 8),
                      const Text(
                        'Belum ada file terunduh',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Download file dari tab Browse PC atau Drop untuk memantau progres di sini.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  ),
                )
              else
                for (final rec in completed) ...[
                  TactilePress(
                    onTap: () => _openRecord(context, rec),
                    pressedScale: 0.985,
                    child: GlassSurface(
                      enableBlur: false,
                      borderRadius: BorderRadius.circular(15),
                      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                      child: Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: (rec.exists ? accent : errorColor)
                                  .withValues(alpha: 0.13),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              _iconForRecord(rec),
                              size: 19,
                              color: rec.exists ? accent : errorColor,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  rec.fileName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    Text(
                                      rec.exists ? rec.formattedSize : 'File dipindah/dihapus',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: rec.exists ? muted : errorColor,
                                      ),
                                    ),
                                    if (rec.formattedDate.isNotEmpty) ...[
                                      const SizedBox(width: 8),
                                      Text(
                                        rec.formattedDate,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: muted,
                                          fontFeatures: const [FontFeature.tabularFigures()],
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                          if (rec.isImage && rec.exists)
                            IconButton(
                              tooltip: 'Simpan ke Galeri',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(Icons.photo_library_outlined, size: 18, color: accent),
                              onPressed: () async {
                                try {
                                  final saved = await dm.saveRecordToGallery(rec);
                                  onSnack('Disimpan ke Galeri ($saved)');
                                } catch (e) {
                                  onSnack('Gagal simpan: $e');
                                }
                              },
                            ),
                          IconButton(
                            tooltip: 'Share',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.share_rounded, size: 18, color: muted),
                            onPressed: rec.exists
                                ? () async {
                                    try {
                                      await dm.shareRecord(rec);
                                    } catch (e) {
                                      onSnack('Gagal share: $e');
                                    }
                                  }
                                : null,
                          ),
                          IconButton(
                            tooltip: 'Opsi lainnya',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.more_vert_rounded, size: 18, color: muted),
                            onPressed: () => _openRecordMenu(context, rec),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
            ],
          ),
        );
      },
    );
  }
}
