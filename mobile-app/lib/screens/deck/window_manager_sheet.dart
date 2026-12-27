import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/deck_service.dart';
import '../../models/deck_feature_models.dart';

Future<void> showWindowManagerSheet(BuildContext context, DeckService deckService) {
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
      child: _WindowManagerSheetBody(deckService: deckService),
    ),
  );
}

class _WindowManagerSheetBody extends StatefulWidget {
  final DeckService deckService;

  const _WindowManagerSheetBody({required this.deckService});

  @override
  State<_WindowManagerSheetBody> createState() => _WindowManagerSheetBodyState();
}

class _WindowManagerSheetBodyState extends State<_WindowManagerSheetBody> {
  List<WindowItem> _windows = const [];
  final Set<int> _selectedHwnds = {};
  bool _multiSelectMode = false;
  bool _loading = true;
  int _restorableCount = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      if (_windows.isEmpty) _loading = true;
      _error = null;
    });
    try {
      final list = await widget.deckService.listWindows();
      final restorable = await widget.deckService.getLastClosedWindowsCount();
      if (!mounted) return;
      final validHwnds = list.where((w) => !w.isProtected).map((w) => w.hwnd).toSet();
      setState(() {
        _windows = list;
        _restorableCount = restorable;
        _selectedHwnds.removeWhere((h) => !validHwnds.contains(h));
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _selectAllSafe() {
    final closable = _windows.where((w) => !w.isProtected).map((w) => w.hwnd).toSet();
    setState(() {
      _multiSelectMode = true;
      if (_selectedHwnds.length == closable.length && closable.isNotEmpty) {
        _selectedHwnds.clear();
      } else {
        _selectedHwnds
          ..clear()
          ..addAll(closable);
      }
    });
  }

  Future<void> _runSingleAction(WindowItem item, String action) async {
    if (action == 'close' && item.isProtected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Window sistem/CoreDeck dilindungi whitelist.')),
      );
      return;
    }

    try {
      await widget.deckService.windowAction(item.hwnd, action);
      if (action == 'close' || action == 'minimize' || action == 'maximize') {
        await Future<void>.delayed(const Duration(milliseconds: 220));
        await _load();
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Fokus ke ${item.title}'),
            duration: const Duration(milliseconds: 1100),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal ($action): $e')),
      );
    }
  }

  Future<void> _confirmCloseSelected() async {
    if (_selectedHwnds.isEmpty) return;

    final count = _selectedHwnds.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Tutup $count Window?'),
        content: const Text(
          'CoreDeck akan mengirim sinyal tutup sopan (WM_CLOSE) ke semua window yang dipilih. '
          'CoreDeck Agent dan Explorer/Taskbar tetap dilindungi whitelist.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Tutup Semua'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      final (closed, skipped) =
          await widget.deckService.closeWindowsBatch(_selectedHwnds.toList());
      if (!mounted) return;
      setState(() {
        _selectedHwnds.clear();
        _multiSelectMode = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            skipped > 0
                ? 'Menutup $closed window ($skipped dilindungi whitelist).'
                : 'Menutup $closed window.',
          ),
          action: closed > 0
              ? SnackBarAction(
                  label: 'Restore All',
                  onPressed: _restoreLastClosed,
                )
              : null,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal menutup batch: $e')),
      );
    }
  }

  Future<void> _restoreLastClosed() async {
    try {
      final res = await widget.deckService.restoreLastClosedWindows();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal restore: $e')));
    }
  }

  Widget _buildIcon(WindowItem item, Color accent) {
    if (item.iconBase64 != null && item.iconBase64!.isNotEmpty) {
      try {
        final bytes = base64Decode(item.iconBase64!);
        return ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Image.memory(bytes, width: 24, height: 24, fit: BoxFit.contain),
        );
      } catch (_) {}
    }
    return Icon(Icons.web_asset_rounded, size: 22, color: accent);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final closableCount = _windows.where((w) => !w.isProtected).length;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Window Manager (${_windows.length})',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                ),
              ),
              if (_restorableCount > 0)
                TextButton.icon(
                  onPressed: _restoreLastClosed,
                  icon: const Icon(Icons.restore_rounded, size: 16),
                  label: const Text('Restore All'),
                ),
              TextButton(
                onPressed: closableCount == 0 ? null : _selectAllSafe,
                child: Text(
                  _selectedHwnds.length == closableCount && closableCount > 0
                      ? 'Unselect'
                      : 'Select All',
                ),
              ),
              IconButton(
                tooltip: 'Multi-Select',
                onPressed: () {
                  setState(() {
                    _multiSelectMode = !_multiSelectMode;
                    if (!_multiSelectMode) _selectedHwnds.clear();
                  });
                },
                icon: Icon(
                  _multiSelectMode ? Icons.checklist_rounded : Icons.check_box_outline_blank_rounded,
                  size: 20,
                  color: _multiSelectMode ? accent : null,
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _load,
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
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          _error!,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.colorScheme.secondary),
                        ),
                      ),
                    )
                  : _windows.isEmpty
                      ? Center(
                          child: Text(
                            'Tidak ada window aktif terdeteksi.',
                            style: TextStyle(color: theme.colorScheme.secondary),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.all(14),
                          itemCount: _windows.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 8),
                          itemBuilder: (_, idx) {
                            final item = _windows[idx];
                            final selected = _selectedHwnds.contains(item.hwnd);

                            return Card(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                                side: BorderSide(
                                  color: selected ? accent : theme.dividerColor,
                                  width: selected ? 1.4 : 1,
                                ),
                              ),
                              child: ListTile(
                                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                                leading: _multiSelectMode
                                    ? Checkbox(
                                        value: selected,
                                        onChanged: item.isProtected
                                            ? null
                                            : (checked) {
                                                setState(() {
                                                  if (checked == true) {
                                                    _selectedHwnds.add(item.hwnd);
                                                  } else {
                                                    _selectedHwnds.remove(item.hwnd);
                                                  }
                                                });
                                              },
                                      )
                                    : _buildIcon(item, accent),
                                title: Text(
                                  item.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                ),
                                subtitle: Row(
                                  children: [
                                    Text(
                                      item.processName,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: theme.colorScheme.secondary,
                                      ),
                                    ),
                                    if (item.isProtected) ...[
                                      const SizedBox(width: 6),
                                      Text(
                                        '• Protected',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: accent,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ] else if (item.isMinimized) ...[
                                      const SizedBox(width: 6),
                                      Text(
                                        '• Minimized',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: theme.colorScheme.secondary,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                onTap: () {
                                  if (_multiSelectMode) {
                                    if (item.isProtected) return;
                                    setState(() {
                                      if (selected) {
                                        _selectedHwnds.remove(item.hwnd);
                                      } else {
                                        _selectedHwnds.add(item.hwnd);
                                      }
                                    });
                                  } else {
                                    _runSingleAction(item, 'focus');
                                  }
                                },
                                trailing: _multiSelectMode
                                    ? _buildIcon(item, accent)
                                    : Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            tooltip: 'Minimize',
                                            visualDensity: VisualDensity.compact,
                                            icon: const Icon(Icons.minimize_rounded, size: 18),
                                            onPressed: () => _runSingleAction(item, 'minimize'),
                                          ),
                                          IconButton(
                                            tooltip: item.isMaximized ? 'Restore' : 'Maximize',
                                            visualDensity: VisualDensity.compact,
                                            icon: Icon(
                                              item.isMaximized
                                                  ? Icons.filter_none_rounded
                                                  : Icons.crop_square_rounded,
                                              size: 16,
                                            ),
                                            onPressed: () => _runSingleAction(item, 'maximize'),
                                          ),
                                          IconButton(
                                            tooltip: item.isProtected ? 'Dilindungi Whitelist' : 'Close (WM_CLOSE)',
                                            visualDensity: VisualDensity.compact,
                                            icon: Icon(
                                              Icons.close_rounded,
                                              size: 18,
                                              color: item.isProtected
                                                  ? theme.colorScheme.secondary.withValues(alpha: 0.35)
                                                  : theme.colorScheme.error,
                                            ),
                                            onPressed: item.isProtected
                                                ? null
                                                : () => _runSingleAction(item, 'close'),
                                          ),
                                        ],
                                      ),
                              ),
                            );
                          },
                        ),
        ),
        if (_selectedHwnds.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              border: Border(top: BorderSide(color: theme.dividerColor)),
            ),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                minimumSize: const Size.fromHeight(44),
              ),
              onPressed: _confirmCloseSelected,
              icon: const Icon(Icons.close_fullscreen_rounded, size: 18),
              label: Text('Close Selected (${_selectedHwnds.length})'),
            ),
          ),
      ],
    );
  }
}
