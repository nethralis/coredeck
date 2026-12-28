import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import '../../widgets/undo_toast.dart';

Future<void> showNaraMemorySheet(
  BuildContext context,
  ConnectionManager connectionManager, {
  JarvisController? jarvisController,
  String? initialTrigger,
}) {
  return showGlassBottomSheet<void>(
    context: context,
    heightFactor: 0.86,
    builder: (ctx) => NaraMemorySheet(
      connectionManager: connectionManager,
      jarvisController: jarvisController,
      initialTrigger: initialTrigger,
    ),
  );
}

/// Settings -> Nara Memory manager:
/// - Permanent SQLite Trigger -> Action skills loaded into Nara's systemInstruction every session
/// - Add / Edit / Delete (with 4s Undo Bar), 1-tap Run (Test), Import / Export JSON
/// - Lightweight automatic suggestions from repeated commands
class NaraMemorySheet extends StatefulWidget {
  final ConnectionManager connectionManager;
  final JarvisController? jarvisController;
  final String? initialTrigger;

  const NaraMemorySheet({
    super.key,
    required this.connectionManager,
    this.jarvisController,
    this.initialTrigger,
  });

  @override
  State<NaraMemorySheet> createState() => _NaraMemorySheetState();
}

class _NaraMemorySheetState extends State<NaraMemorySheet> {
  late final DeckService _deck;
  List<NaraMemoryItem> _items = const [];
  List<NaraMemorySuggestion> _suggestions = const [];
  bool _initialLoaded = false;
  bool _refreshing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _deck = DeckService(widget.connectionManager);
    _load(inPlace: false);
    if (widget.initialTrigger != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _openEditor(initialTrigger: widget.initialTrigger);
        }
      });
    }
  }

  Future<void> _load({bool inPlace = true}) async {
    if (!widget.connectionManager.status.isOnline) {
      if (mounted) {
        setState(() {
          _initialLoaded = true;
          _refreshing = false;
          _error = 'PC sedang offline. Hubungkan via USB atau LAN dulu.';
        });
      }
      return;
    }
    if (mounted) setState(() => _refreshing = true);
    try {
      final res = await _deck.listNaraMemories();
      if (!mounted) return;
      setState(() {
        _items = res.items;
        _suggestions = res.suggestions;
        _initialLoaded = true;
        _refreshing = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _initialLoaded = true;
        _refreshing = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _runMemory(NaraMemoryItem item) async {
    HapticFeedback.lightImpact();
    try {
      final res = await _deck.runNaraMemory(item.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(res.message),
          duration: const Duration(milliseconds: 1800),
        ),
      );
      _load(inPlace: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal menjalankan: $e')),
      );
    }
  }

  Future<void> _deleteWithUndo(NaraMemoryItem item) async {
    HapticFeedback.selectionClick();
    final backup = item;
    setState(() {
      _items = _items.where((m) => m.id != item.id).toList();
    });
    try {
      await _deck.deleteNaraMemory(item.id);
    } catch (_) {}

    if (!mounted) return;
    showUndoBar(
      context,
      message: 'Memory "${backup.triggerPhrase}" dihapus',
      onUndo: () async {
        try {
          await _deck.saveNaraMemory(
            id: backup.id,
            triggerPhrase: backup.triggerPhrase,
            actionType: backup.actionType,
            actionPayload: backup.actionPayload,
            description: backup.description,
          );
          _load(inPlace: true);
        } catch (_) {}
      },
    );
  }

  Future<void> _exportJson() async {
    HapticFeedback.selectionClick();
    final jsonStr = const JsonEncoder.withIndent('  ').convert(
      _items.map((e) => e.toJson()).toList(),
    );
    await Clipboard.setData(ClipboardData(text: jsonStr));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${_items.length} Nara Memory disalin ke clipboard (JSON).'),
        duration: const Duration(milliseconds: 1800),
      ),
    );
  }

  Future<void> _importJson() async {
    final ctrl = TextEditingController();
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    if (clip?.text != null && clip!.text!.trim().startsWith('[')) {
      ctrl.text = clip.text!.trim();
    }
    if (!mounted) return;

    final raw = await showGlassDialog<String>(
      context: context,
      builder: (ctx) => GlassDialogShell(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Import Nara Memory (JSON)',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              maxLines: 7,
              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
              decoration: const InputDecoration(
                hintText:
                    '[{"triggerPhrase":"mode fokus","actionType":"hotkey","actionPayload":"F11"}]',
              ),
            ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Batal'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, ctrl.text),
                  child: const Text('Import'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (raw == null || raw.trim().isEmpty) return;

    try {
      final decoded = jsonDecode(raw.trim());
      if (decoded is! List) throw const FormatException('Format harus JSON Array [...]');
      final list = decoded.whereType<Map<String, dynamic>>().toList();
      final res = await _deck.importNaraMemories(list);
      if (!mounted) return;
      setState(() => _items = res.items);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${res.imported} memory berhasil di-import.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('JSON tidak valid: $e')),
      );
    }
  }

  Future<void> _openEditor({
    NaraMemoryItem? existing,
    String? initialTrigger,
    String? initialType,
    String? initialPayload,
  }) async {
    final triggerCtrl = TextEditingController(
      text: existing?.triggerPhrase ?? initialTrigger ?? '',
    );
    final payloadCtrl = TextEditingController(
      text: existing?.actionPayload ?? initialPayload ?? '',
    );
    final descCtrl = TextEditingController(text: existing?.description ?? '');
    String actionType = existing?.actionType ?? initialType ?? 'hotkey';
    final jarvis = widget.jarvisController;

    const actionLabels = <String, String>{
      'hotkey': 'Hotkey Keyboard (mis. F11 / CTRL+SHIFT+T)',
      'open_app': 'Buka Aplikasi (mis. helium / discord)',
      'open_url': 'Buka URL (https://...)',
      'window_action': 'Aksi Window (minimize / maximize)',
      'macro': 'Macro Multi-Step (dipisah ;)',
      'instruction': 'Instruksi Custom untuk Nara',
    };

    final saved = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => GlassDialogShell(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  existing == null ? 'Tambah Nara Memory' : 'Edit Nara Memory',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: triggerCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Nama Trigger',
                          hintText: 'contoh: mode fokus / buka kerjaan',
                        ),
                      ),
                    ),
                    if (jarvis != null) ...[
                      const SizedBox(width: 8),
                      Listener(
                        onPointerDown: (_) => jarvis.startHoldToTalk(),
                        onPointerUp: (_) async {
                          await jarvis.finishHoldToTalk();
                          await Future<void>.delayed(const Duration(milliseconds: 350));
                          if (jarvis.liveTranscript.trim().isNotEmpty) {
                            triggerCtrl.text = jarvis.liveTranscript.trim();
                          }
                        },
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: Theme.of(ctx).colorScheme.primary.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(
                              color: Theme.of(ctx).colorScheme.primary.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Icon(
                            Icons.mic_rounded,
                            size: 20,
                            color: Theme.of(ctx).colorScheme.primary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 12),
                const Text(
                  'Jenis Aksi',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textMuted,
                  ),
                ),
                const SizedBox(height: 6),
                TactilePress(
                  onTap: () async {
                    final picked = await showGlassOptionsSheet<String>(
                      context: ctx,
                      title: 'Pilih Jenis Aksi',
                      options: [
                        for (final entry in actionLabels.entries)
                          GlassOptionItem<String>(
                            value: entry.key,
                            label: entry.value,
                            selected: entry.key == actionType,
                          ),
                      ],
                    );
                    if (picked != null) {
                      setDlg(() => actionType = picked);
                    }
                  },
                  pressedScale: 0.98,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                    decoration: BoxDecoration(
                      color: GlassDialogTokens.fieldFill,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: GlassDialogTokens.hairline),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            actionLabels[actionType] ?? actionType,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                        const Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 19,
                          color: GlassDialogTokens.textMuted,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: payloadCtrl,
                  decoration: InputDecoration(
                    labelText: 'Aksi / Payload',
                    hintText: switch (actionType) {
                      'hotkey' => 'F11 atau CTRL+SHIFT+T',
                      'open_app' => 'helium',
                      'open_url' => 'https://youtube.com',
                      'window_action' => 'minimize atau maximize:helium',
                      'macro' => 'open_app:helium; open_url:https://youtube.com; hotkey:F11',
                      _ => 'Contoh: selalu buka YouTube di Monitor 2',
                    },
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: descCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Catatan (opsional)',
                    hintText: 'Penjelasan singkat untuk Nara',
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('Batal'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () async {
                        if (triggerCtrl.text.trim().isEmpty || payloadCtrl.text.trim().isEmpty) {
                          return;
                        }
                        await _deck.saveNaraMemory(
                          id: existing?.id,
                          triggerPhrase: triggerCtrl.text.trim(),
                          actionType: actionType,
                          actionPayload: payloadCtrl.text.trim(),
                          description: descCtrl.text.trim(),
                        );
                        if (ctx.mounted) Navigator.pop(ctx, true);
                      },
                      child: const Text('Simpan'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );

    triggerCtrl.dispose();
    payloadCtrl.dispose();
    descCtrl.dispose();

    if (saved == true) {
      _load(inPlace: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return SafeArea(
      top: false,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Nara Memory', style: theme.textTheme.titleMedium),
                      Text(
                        'Skill & trigger permanen di SQLite PC',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (_refreshing)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
                    ),
                  ),
                IconButton(
                  tooltip: 'Export JSON',
                  onPressed: _items.isEmpty ? null : _exportJson,
                  icon: const Icon(Icons.upload_file_rounded, size: 19),
                ),
                IconButton(
                  tooltip: 'Import JSON',
                  onPressed: _importJson,
                  icon: const Icon(Icons.download_rounded, size: 19),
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
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                    children: [
                      if (_error != null) ...[
                        GlassSurface(
                          padding: const EdgeInsets.all(12),
                          borderRadius: BorderRadius.circular(12),
                          borderColor: const Color(0xFFF59E0B).withValues(alpha: 0.45),
                          child: Text(_error!, style: const TextStyle(fontSize: 12.5)),
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_suggestions.isNotEmpty) ...[
                        Text(
                          'Saran Otomatis (Sering Dipakai)',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.secondary),
                        ),
                        const SizedBox(height: 8),
                        for (final sug in _suggestions)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: GlassSurface(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              borderRadius: BorderRadius.circular(12),
                              child: Row(
                                children: [
                                  Icon(Icons.lightbulb_outline_rounded, size: 17, color: cs.primary),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          sug.sampleText,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                        ),
                                        Text(
                                          '${sug.actionType} · ${sug.actionPayload} (${sug.count}x)',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(fontSize: 11.5, color: cs.secondary),
                                        ),
                                      ],
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: () => _openEditor(
                                      initialTrigger: sug.sampleText,
                                      initialType: sug.actionType,
                                      initialPayload: sug.actionPayload,
                                    ),
                                    child: const Text('Simpan'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        const SizedBox(height: 8),
                      ],
                      if (_initialLoaded && _items.isEmpty && _error == null)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 28),
                          child: Column(
                            children: [
                              Icon(Icons.psychology_alt_outlined, size: 34, color: cs.secondary),
                              const SizedBox(height: 10),
                              const Text(
                                'Belum ada memory tersimpan',
                                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Tambahkan skill kustom di bawah atau bilang "save memory" ke Nara.',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 12, color: cs.secondary),
                              ),
                            ],
                          ),
                        )
                      else
                        for (final item in _items)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: GlassSurface(
                              padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                              borderRadius: BorderRadius.circular(14),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () => _openEditor(existing: item),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.triggerPhrase,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '${item.actionType} · ${item.actionPayload}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 11.5, color: cs.secondary),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  TactilePress(
                                    onTap: () => _runMemory(item),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(
                                        color: cs.primary.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                                      ),
                                      child: Text(
                                        'Run',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                          color: cs.primary,
                                        ),
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Hapus',
                                    icon: Icon(Icons.delete_outline_rounded, size: 18, color: cs.error),
                                    onPressed: () => _deleteWithUndo(item),
                                  ),
                                ],
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _openEditor(),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('Tambah Memory Baru'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
