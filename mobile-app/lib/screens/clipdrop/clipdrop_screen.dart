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
import '../../core/jarvis_controller.dart';
import '../../core/native_media_bridge.dart';
import '../image_preview_screen.dart';

class ClipDropScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final JarvisController? jarvisController;

  const ClipDropScreen({
    super.key,
    required this.connectionManager,
    this.jarvisController,
  });

  @override
  State<ClipDropScreen> createState() => _ClipDropScreenState();
}

class _ClipDropScreenState extends State<ClipDropScreen> {
  late final ClipDropService _service;
  final TextEditingController _clipInputCtrl = TextEditingController();
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  String? _pcClipboardText;
  bool _autoCopyFromPc = true;
  Uint8List? _screenshotBytes;
  bool _capturingScreenshot = false;
  bool _uploadingFile = false;
  String? _pcFolder;
  List<SharedFileItem> _pcFiles = const [];
  final Set<String> _hiddenLocalNames = {};
  final Set<String> _selectedFileNames = {};
  bool _multiSelectFiles = false;
  bool _loadedForOnline = false;

  @override
  void initState() {
    super.initState();
    _service = ClipDropService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    widget.jarvisController?.latestClipDropScreenshot.addListener(_onNaraScreenshot);
    _wsSub = widget.connectionManager.wsEvents.listen(_onWsEvent);
    if (widget.connectionManager.status.isOnline) {
      _refreshAll();
    }
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    widget.jarvisController?.latestClipDropScreenshot.removeListener(_onNaraScreenshot);
    widget.connectionManager.removeListener(_onConnectionChanged);
    _clipInputCtrl.dispose();
    super.dispose();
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
    if (event['type'] != 'clipboard_update') return;
    final text = event['text']?.toString();
    if (text == null || text.isEmpty) return;

    if (mounted) {
      setState(() => _pcClipboardText = text);
    }
    if (_autoCopyFromPc) {
      Clipboard.setData(ClipboardData(text: text));
    }
  }

  Future<void> _refreshAll({bool clearHidden = false}) async {
    _loadedForOnline = true;
    try {
      final clip = await _service.pullClipboard();
      final (folder, files) = await _service.listPcFiles();
      if (!mounted) return;
      setState(() {
        _pcClipboardText = clip;
        _pcFolder = folder;
        if (clearHidden) _hiddenLocalNames.clear();
        _pcFiles = files;
        final existing = files.map((f) => f.name).toSet();
        _selectedFileNames.removeWhere((n) => !existing.contains(n));
      });
    } catch (_) {}
  }

  List<SharedFileItem> get _visibleFiles =>
      _pcFiles.where((f) => !_hiddenLocalNames.contains(f.name)).toList();

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1700)),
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

  Future<void> _pickAndUploadFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(withData: true);
      if (result == null || result.files.isEmpty) return;

      final picked = result.files.first;
      Uint8List? bytes = picked.bytes;
      if (bytes == null && picked.path != null) {
        bytes = await File(picked.path!).readAsBytes();
      }
      if (bytes == null) {
        _snack('Gagal membaca file.');
        return;
      }

      if (bytes.length > 50 * 1024 * 1024) {
        _snack('Ukuran file maksimal 50 MB.');
        return;
      }

      setState(() => _uploadingFile = true);
      final saved = await _service.uploadFile(fileName: picked.name, bytes: bytes);
      if (!mounted) return;
      setState(() {
        _uploadingFile = false;
        _hiddenLocalNames.remove(saved.name);
      });
      _snack('Terkirim ke PC: ${saved.name} (${saved.formattedSize})');
      await _refreshAll();
    } catch (e) {
      if (!mounted) return;
      setState(() => _uploadingFile = false);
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
                    ? 'Hapus "${targetNames.first}" dari daftar ClipDrop?'
                    : 'Hapus ${targetNames.length} file dari daftar ClipDrop?',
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
    final online = widget.connectionManager.status.isOnline;
    final visibleFiles = _visibleFiles;
    final smartMatches = ClipboardSmartParser.parse(_pcClipboardText);

    return RefreshIndicator(
      onRefresh: () => _refreshAll(clearHidden: true),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          // 1. Clipboard Sync Card
          Text(
            'CLIPBOARD SYNC (2 ARAH)',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.7,
              color: theme.colorScheme.secondary,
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
                          'Auto-copy dari PC ke HP',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                      ),
                      Switch(
                        value: _autoCopyFromPc,
                        onChanged: (v) => setState(() => _autoCopyFromPc = v),
                      ),
                    ],
                  ),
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
                            ? theme.colorScheme.secondary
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
                          label: const Text('HP → PC'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: online ? _copyPcClipboardToPhone : null,
                          icon: const Icon(Icons.download_rounded, size: 17),
                          label: const Text('PC → HP'),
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
                ],
              ),
            ),
          ),

          const SizedBox(height: 18),
          // 2. 1-Tap Screenshot Card (Tap to fullscreen pinch-zoom + Save to Gallery + Share)
          Text(
            '1-TAP SCREENSHOT PC → HP',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.7,
              color: theme.colorScheme.secondary,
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
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.screenshot_monitor_rounded, size: 18),
                          label: Text(_capturingScreenshot ? 'Mengambil...' : 'Ambil Screenshot Layar PC'),
                        ),
                      ),
                      if (_screenshotBytes != null) ...[
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          tooltip: 'Save to Gallery',
                          onPressed: _saveScreenshotToGallery,
                          icon: const Icon(Icons.save_alt_rounded, size: 19),
                        ),
                        const SizedBox(width: 6),
                        IconButton.outlined(
                          tooltip: 'Share',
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
          // 3. Fast File Transfer Card with Single + Multi-Select + Clear Delete
          Row(
            children: [
              Expanded(
                child: Text(
                  'TRANSFER FILE (LAN / USB)',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.7,
                    color: theme.colorScheme.secondary,
                  ),
                ),
              ),
              if (visibleFiles.isNotEmpty) ...[
                IconButton(
                  tooltip: _multiSelectFiles ? 'Batal Pilih' : 'Multi-Select',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    _multiSelectFiles ? Icons.checklist_rounded : Icons.check_box_outline_blank_rounded,
                    size: 19,
                    color: _multiSelectFiles ? accent : null,
                  ),
                  onPressed: () {
                    setState(() {
                      _multiSelectFiles = !_multiSelectFiles;
                      if (!_multiSelectFiles) _selectedFileNames.clear();
                    });
                  },
                ),
                TextButton(
                  onPressed: () => _confirmDeleteFiles(
                    visibleFiles.map((f) => f.name).toList(),
                    title: 'Clear Semua File?',
                  ),
                  child: const Text('Clear', style: TextStyle(fontSize: 12)),
                ),
              ],
              TextButton.icon(
                onPressed: (online && !_uploadingFile) ? _pickAndUploadFile : null,
                icon: _uploadingFile
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.upload_file_rounded, size: 18),
                label: Text(_uploadingFile ? 'Mengirim...' : 'Kirim'),
              ),
            ],
          ),
          if (_selectedFileNames.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  foregroundColor: const Color(0xFFF87171),
                ),
                onPressed: () => _confirmDeleteFiles(
                  _selectedFileNames.toList(),
                  title: 'Hapus ${_selectedFileNames.length} File Dipilih?',
                ),
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                label: Text('Hapus Terpilih (${_selectedFileNames.length})'),
              ),
            ),
          ],
          if (_pcFolder != null && _pcFolder!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Folder PC: $_pcFolder',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
              ),
            ),
          if (visibleFiles.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  online
                      ? 'Belum ada file di daftar ClipDrop. Tarik ke bawah untuk refresh atau kirim file dari HP.'
                      : 'Hubungkan ke PC untuk transfer file.',
                  style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                ),
              ),
            )
          else
            for (final f in visibleFiles) ...[
              Card(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: _selectedFileNames.contains(f.name) ? accent : theme.dividerColor,
                    width: _selectedFileNames.contains(f.name) ? 1.4 : 1,
                  ),
                ),
                child: ListTile(
                  dense: true,
                  leading: _multiSelectFiles
                      ? Checkbox(
                          value: _selectedFileNames.contains(f.name),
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
                      : Icon(Icons.insert_drive_file_outlined, color: accent, size: 22),
                  title: Text(
                    f.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    f.formattedSize,
                    style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                  ),
                  onTap: _multiSelectFiles
                      ? () {
                          setState(() {
                            if (_selectedFileNames.contains(f.name)) {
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
                              tooltip: 'Unduh & Share ke HP',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.download_rounded, size: 20),
                              onPressed: online ? () => _downloadAndShareFile(f) : null,
                            ),
                            IconButton(
                              tooltip: 'Hapus',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.delete_outline_rounded, size: 19, color: Color(0xFFF87171)),
                              onPressed: () => _confirmDeleteFiles(
                                [f.name],
                                title: 'Hapus File?',
                              ),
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
  }
}
