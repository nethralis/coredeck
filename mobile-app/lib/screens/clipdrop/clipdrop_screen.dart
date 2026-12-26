import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';

class ClipDropScreen extends StatefulWidget {
  final ConnectionManager connectionManager;

  const ClipDropScreen({super.key, required this.connectionManager});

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
  bool _loadedForOnline = false;

  @override
  void initState() {
    super.initState();
    _service = ClipDropService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    _wsSub = widget.connectionManager.wsEvents.listen(_onWsEvent);
    if (widget.connectionManager.status.isOnline) {
      _refreshAll();
    }
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    widget.connectionManager.removeListener(_onConnectionChanged);
    _clipInputCtrl.dispose();
    super.dispose();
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

  Future<void> _refreshAll() async {
    _loadedForOnline = true;
    try {
      final clip = await _service.pullClipboard();
      final (folder, files) = await _service.listPcFiles();
      if (!mounted) return;
      setState(() {
        _pcClipboardText = clip;
        _pcFolder = folder;
        _pcFiles = files;
      });
    } catch (_) {}
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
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
      setState(() => _uploadingFile = false);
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final online = widget.connectionManager.status.isOnline;

    return RefreshIndicator(
      onRefresh: _refreshAll,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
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
                      Expanded(
                        child: Text(
                          'Auto-copy dari PC ke HP',
                          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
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
          // 2. 1-Tap Screenshot Card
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
                        const SizedBox(width: 8),
                        IconButton.outlined(
                          tooltip: 'Simpan / Share',
                          onPressed: _shareScreenshot,
                          icon: const Icon(Icons.share_rounded, size: 19),
                        ),
                      ],
                    ],
                  ),
                  if (_screenshotBytes != null) ...[
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.memory(
                        _screenshotBytes!,
                        width: double.infinity,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 18),
          // 3. Fast File Transfer Card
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
              TextButton.icon(
                onPressed: (online && !_uploadingFile) ? _pickAndUploadFile : null,
                icon: _uploadingFile
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.upload_file_rounded, size: 18),
                label: Text(_uploadingFile ? 'Mengirim...' : 'Kirim File'),
              ),
            ],
          ),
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
          if (_pcFiles.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  online
                      ? 'Belum ada file di folder CoreDeck PC. Taruh file di Downloads\\CoreDeck atau kirim dari HP.'
                      : 'Hubungkan ke PC untuk transfer file.',
                  style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                ),
              ),
            )
          else
            for (final f in _pcFiles) ...[
              Card(
                child: ListTile(
                  dense: true,
                  leading: Icon(Icons.insert_drive_file_outlined, color: accent, size: 22),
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
                  trailing: IconButton(
                    tooltip: 'Unduh & Share ke HP',
                    icon: const Icon(Icons.download_rounded, size: 20),
                    onPressed: online ? () => _downloadAndShareFile(f) : null,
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
