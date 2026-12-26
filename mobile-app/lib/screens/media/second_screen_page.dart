import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/media_service.dart';

class SecondScreenPage extends StatefulWidget {
  final ConnectionManager connectionManager;

  const SecondScreenPage({super.key, required this.connectionManager});

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> {
  late final MediaService _mediaService;
  List<DisplayDescriptorModel> _displays = const [];
  int _selectedDisplay = 0;
  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  Uint8List? _currentFrame;
  bool _showOverlay = true;
  bool _pausedForGame = false;
  String? _statusMessage = 'Menghubungkan ke layar PC...';
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _mediaService = MediaService(widget.connectionManager);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _initAndConnect();
  }

  @override
  void dispose() {
    _closeStream();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  Future<void> _initAndConnect() async {
    try {
      final (displays, recommended) = await _mediaService.listDisplays();
      if (!mounted) return;
      setState(() {
        _displays = displays;
        _selectedDisplay = recommended;
      });
      await _openStream(recommended);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Gagal memuat daftar layar: $e');
    }
  }

  Future<void> _openStream(int displayIndex) async {
    await _closeStream();
    setState(() {
      _pausedForGame = false;
      _statusMessage = 'Menyambung ke Monitor ${displayIndex + 1}...';
    });

    try {
      final ws = await _mediaService.connectDisplayStream(
        displayIndex: displayIndex,
        maxWidth: 1280,
        quality: 70,
        fps: 16,
      );
      _ws = ws;
      _wsSub = ws.stream.listen(
        (event) {
          if (event is Uint8List) {
            if (mounted) {
              setState(() {
                _currentFrame = event;
                _statusMessage = null;
                _pausedForGame = false;
              });
            }
          } else if (event is List<int>) {
            if (mounted) {
              setState(() {
                _currentFrame = Uint8List.fromList(event);
                _statusMessage = null;
                _pausedForGame = false;
              });
            }
          } else {
            try {
              final map = jsonDecode(event.toString());
              if (map is Map<String, dynamic>) {
                if (map['type'] == 'display_paused') {
                  if (mounted) {
                    setState(() {
                      _pausedForGame = true;
                      _statusMessage = 'Auto-paused saat game fullscreen aktif (hemat GPU/FPS).';
                    });
                  }
                } else if (map['type'] == 'display_resumed') {
                  if (mounted) setState(() => _pausedForGame = false);
                }
              }
            } catch (_) {}
          }
        },
        onError: (_) {
          if (mounted) setState(() => _statusMessage = 'Stream layar terputus.');
        },
        onDone: () {
          if (mounted) setState(() => _statusMessage = 'Stream layar dihentikan.');
        },
      );
    } catch (e) {
      if (mounted) setState(() => _statusMessage = 'Gagal konek stream: $e');
    }
  }

  Future<void> _closeStream() async {
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.sink.close();
    } catch (_) {}
    _ws = null;
  }

  void _switchDisplay(int index) {
    setState(() => _selectedDisplay = index);
    _ws?.sink.add(jsonEncode({'type': 'select_display', 'displayIndex': index}));
  }

  void _sendTouch(String action, Offset localPos, Size boxSize, {int dy = 0}) {
    final ws = _ws;
    if (ws == null || boxSize.width <= 0 || boxSize.height <= 0) return;

    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 16) return;
      _lastMoveSent = now;
    }

    final nx = (localPos.dx / boxSize.width).clamp(0.0, 1.0);
    final ny = (localPos.dy / boxSize.height).clamp(0.0, 1.0);
    ws.sink.add(jsonEncode({
      'type': 'touch',
      'action': action,
      'x': nx,
      'y': ny,
      if (dy != 0) 'dy': dy,
    }));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Interactive Display Canvas
          LayoutBuilder(
            builder: (context, constraints) {
              final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (d) => _sendTouch('tap', d.localPosition, boxSize),
                onLongPressStart: (d) {
                  HapticFeedback.mediumImpact();
                  _sendTouch('right_click', d.localPosition, boxSize);
                },
                onPanStart: (d) => _sendTouch('down', d.localPosition, boxSize),
                onPanUpdate: (d) => _sendTouch('move', d.localPosition, boxSize),
                onPanEnd: (_) => _ws?.sink.add(jsonEncode({'type': 'touch', 'action': 'up', 'x': 0.5, 'y': 0.5})),
                child: _currentFrame != null
                    ? Image.memory(
                        _currentFrame!,
                        fit: BoxFit.fill,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.low,
                      )
                    : Center(
                        child: Text(
                          _statusMessage ?? 'Menunggu frame...',
                          style: const TextStyle(color: Colors.white70, fontSize: 13),
                        ),
                      ),
              );
            },
          ),

          if (_pausedForGame)
            Container(
              color: Colors.black87,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.sports_esports_rounded, color: accent, size: 36),
                    const SizedBox(height: 10),
                    Text(
                      _statusMessage ?? 'Auto-paused untuk gaming.',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ),

          // Collapsible Floating Control Bar
          Positioned(
            top: 10,
            right: 12,
            child: SafeArea(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_showOverlay) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xCC14161B),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF23262F)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_displays.isNotEmpty)
                            DropdownButtonHideUnderline(
                              child: DropdownButton<int>(
                                value: _selectedDisplay.clamp(0, _displays.length - 1),
                                dropdownColor: const Color(0xFF14161B),
                                style: const TextStyle(color: Colors.white, fontSize: 12),
                                items: [
                                  for (final d in _displays)
                                    DropdownMenuItem(
                                      value: d.index,
                                      child: Text(d.displayLabel),
                                    ),
                                ],
                                onChanged: (idx) {
                                  if (idx != null) _switchDisplay(idx);
                                },
                              ),
                            ),
                          const SizedBox(width: 8),
                          IconButton(
                            tooltip: 'Keluar',
                            visualDensity: VisualDensity.compact,
                            color: Colors.white,
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Material(
                    color: const Color(0xCC14161B),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: _showOverlay ? 'Sembunyikan Toolbar' : 'Tampilkan Toolbar',
                      color: accent,
                      icon: Icon(
                        _showOverlay ? Icons.visibility_off_rounded : Icons.tune_rounded,
                        size: 18,
                      ),
                      onPressed: () => setState(() => _showOverlay = !_showOverlay),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
