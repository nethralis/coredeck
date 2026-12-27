import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';

Future<void> showTaskManagerSheet(BuildContext context, ConnectionManager connectionManager) {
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
      child: _TaskManagerSheetBody(connectionManager: connectionManager),
    ),
  );
}

class _TaskManagerSheetBody extends StatefulWidget {
  final ConnectionManager connectionManager;
  const _TaskManagerSheetBody({required this.connectionManager});

  @override
  State<_TaskManagerSheetBody> createState() => _TaskManagerSheetBodyState();
}

class _TaskManagerSheetBodyState extends State<_TaskManagerSheetBody> {
  late final AppsService _apps = AppsService(widget.connectionManager);
  final TextEditingController _searchCtrl = TextEditingController();
  List<TaskProcessItem> _tasks = const [];
  bool _loading = true;
  String? _error;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      if (_tasks.isEmpty) _loading = true;
      _error = null;
    });
    try {
      final list = await _apps.listTasks(query: _searchCtrl.text);
      if (!mounted) return;
      setState(() {
        _tasks = list;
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

  Future<void> _confirmKill(TaskProcessItem task) async {
    if (task.isProtected) return;
    HapticFeedback.mediumImpact();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Force Close Proses?'),
        content: Text(
          'Tutup paksa "${task.windowTitle.isNotEmpty ? task.windowTitle : task.name}" (PID ${task.pid}, RAM ${task.memoryMb.toStringAsFixed(0)} MB)? Perubahan yang belum disimpan bisa hilang.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Batal')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Force Close'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final res = await _apps.forceCloseTask(task.pid);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message), duration: const Duration(seconds: 2)),
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final errorColor = theme.colorScheme.error;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Icon(Icons.memory_rounded, size: 20, color: accent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Task Manager',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: TextField(
            controller: _searchCtrl,
            decoration: const InputDecoration(
              hintText: 'Cari nama proses atau aplikasi...',
              prefixIcon: Icon(Icons.search_rounded, size: 19),
              isDense: true,
            ),
            onChanged: (_) {
              _debounce?.cancel();
              _debounce = Timer(const Duration(milliseconds: 240), () {
                if (mounted) _load();
              });
            },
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
                        child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: muted)),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                      itemCount: _tasks.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (_, idx) {
                        final t = _tasks[idx];
                        return Card(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(11),
                            side: BorderSide(
                              color: t.notResponding ? errorColor : theme.dividerColor,
                              width: t.notResponding ? 1.4 : 1,
                            ),
                          ),
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              t.notResponding
                                  ? Icons.warning_amber_rounded
                                  : (t.isProtected ? Icons.shield_outlined : Icons.apps_rounded),
                              size: 19,
                              color: t.notResponding ? errorColor : (t.isProtected ? muted : accent),
                            ),
                            title: Text(
                              t.windowTitle.isNotEmpty ? t.windowTitle : t.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              '${t.name} · PID ${t.pid} · ${t.memoryMb.toStringAsFixed(0)} MB${t.notResponding ? " · Not Responding" : ""}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: t.notResponding ? errorColor : muted,
                              ),
                            ),
                            trailing: t.isProtected
                                ? Tooltip(
                                    message: 'Proses sistem dilindungi whitelist',
                                    child: Icon(Icons.lock_outline_rounded, size: 17, color: muted),
                                  )
                                : IconButton(
                                    tooltip: 'Force Close',
                                    onPressed: () => _confirmKill(t),
                                    icon: Icon(Icons.close_rounded, size: 18, color: errorColor),
                                  ),
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }
}
