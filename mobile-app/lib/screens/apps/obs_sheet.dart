import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';
import '../media/phone_webcam_screen.dart';

Future<void> showObsControlSheet(BuildContext context, ConnectionManager connectionManager) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.72,
      child: _ObsSheetBody(connectionManager: connectionManager),
    ),
  );
}

class _ObsSheetBody extends StatefulWidget {
  final ConnectionManager connectionManager;
  const _ObsSheetBody({required this.connectionManager});

  @override
  State<_ObsSheetBody> createState() => _ObsSheetBodyState();
}

class _ObsSheetBodyState extends State<_ObsSheetBody> {
  late final AppsService _apps = AppsService(widget.connectionManager);
  ObsStatusModel? _status;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      if (_status == null) _loading = true;
      _error = null;
    });
    try {
      final st = await _apps.getObsStatus();
      if (!mounted) return;
      setState(() {
        _status = st;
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

  Future<void> _runAction(String action) async {
    if (_busy) return;
    HapticFeedback.mediumImpact();
    setState(() => _busy = true);
    try {
      final res = await _apps.sendObsAction(action);
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res.message), duration: const Duration(seconds: 2)),
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal: $e')));
    }
  }

  void _copyUrl(String url) {
    Clipboard.setData(ClipboardData(text: url));
    HapticFeedback.selectionClick();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('URL OBS disalin ke clipboard.'), duration: Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final errorColor = theme.colorScheme.error;
    final st = _status;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Icon(Icons.videocam_rounded, size: 20, color: accent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'OBS Studio & Virtual Cam',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(onPressed: _load, icon: const Icon(Icons.refresh_rounded, size: 20)),
              IconButton(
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
                        child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: muted)),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _StatusRow(
                                  label: 'OBS Studio',
                                  value: st!.obsRunning
                                      ? 'Berjalan'
                                      : (st.obsInstalled ? 'Terpasang (Belum Dibuka)' : 'Tidak Terpasang'),
                                  highlight: st.obsRunning ? accent : muted,
                                ),
                                _StatusRow(
                                  label: 'Phone Webcam',
                                  value: st.webcamStreaming ? 'Streaming Aktif' : 'Standby',
                                  highlight: st.webcamStreaming ? accent : muted,
                                ),
                                _StatusRow(
                                  label: 'OBS Virtual Cam',
                                  value: st.virtualCamActive ? 'Aktif' : 'Mati / Tidak Terdeteksi',
                                  highlight: st.virtualCamActive ? accent : muted,
                                ),
                                _StatusRow(
                                  label: 'OBS WebSocket (4455)',
                                  value: st.obsWebSocketReachable ? 'Terhubung' : 'Belum Aktif',
                                  highlight: st.obsWebSocketReachable ? accent : muted,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),

                        // 1-tap Copy OBS Browser Source URL
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'URL Browser Source (Phone Webcam)',
                                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  st.localViewerUrl ?? 'Mulai Phone Webcam dulu untuk membuat URL lokal OBS.',
                                  style: TextStyle(fontSize: 11.5, color: muted),
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: FilledButton.icon(
                                        onPressed: st.localViewerUrl != null
                                            ? () => _copyUrl(st.localViewerUrl!)
                                            : null,
                                        icon: const Icon(Icons.copy_rounded, size: 16),
                                        label: const Text('Copy URL 1-Tap'),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton.icon(
                                      onPressed: () {
                                        Navigator.of(context).pop();
                                        Navigator.of(context).push(
                                          MaterialPageRoute(
                                            builder: (_) => PhoneWebcamScreen(
                                              connectionManager: widget.connectionManager,
                                            ),
                                          ),
                                        );
                                      },
                                      icon: const Icon(Icons.camera_alt_outlined, size: 16),
                                      label: const Text('Webcam'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),

                        // Stream & OBS Actions
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: st.isStreaming ? errorColor : accent,
                                ),
                                onPressed: _busy
                                    ? null
                                    : () => _runAction(st.isStreaming ? 'stop_stream' : 'start_stream'),
                                icon: Icon(
                                  st.isStreaming ? Icons.stop_rounded : Icons.podcasts_rounded,
                                  size: 18,
                                ),
                                label: Text(st.isStreaming ? 'Stop Stream' : 'Start Stream'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy
                                    ? null
                                    : () => _runAction(st.obsRunning ? 'toggle_vcam' : 'launch'),
                                icon: Icon(
                                  st.obsRunning ? Icons.switch_video_rounded : Icons.open_in_new_rounded,
                                  size: 18,
                                ),
                                label: Text(st.obsRunning ? 'Toggle VCam' : 'Buka OBS'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
        ),
      ],
    );
  }
}

class _StatusRow extends StatelessWidget {
  final String label;
  final String value;
  final Color highlight;

  const _StatusRow({
    required this.label,
    required this.value,
    required this.highlight,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.secondary)),
          Text(value, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: highlight)),
        ],
      ),
    );
  }
}
