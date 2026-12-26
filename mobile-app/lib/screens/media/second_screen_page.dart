import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/media_service.dart';
import '../../models/deck_models.dart';

enum DisplayFitMode {
  fit,
  fill,
  stretch,
}

enum DisplayFpsOverride {
  auto,
  fps30,
  fps60,
}

class DisplayTouchMapper {
  static BoxFit boxFitFor(DisplayFitMode mode) => switch (mode) {
        DisplayFitMode.fit => BoxFit.contain,
        DisplayFitMode.fill => BoxFit.cover,
        DisplayFitMode.stretch => BoxFit.fill,
      };

  static String labelForFit(DisplayFitMode mode) => switch (mode) {
        DisplayFitMode.fit => 'Fit',
        DisplayFitMode.fill => 'Fill',
        DisplayFitMode.stretch => 'Stretch',
      };

  /// Maps a tap/pan position in widget coordinates to exact [0..1] normalized coordinates
  /// on the target PC display, accurately handling Fit (letterbox/pillarbox), Fill (cropped),
  /// and Stretch modes.
  static Offset mapTouchToNormalized({
    required Offset localPos,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
  }) {
    if (boxSize.width <= 0 || boxSize.height <= 0) {
      return const Offset(0.5, 0.5);
    }

    if (fitMode == DisplayFitMode.stretch ||
        sourceSize.width <= 0 ||
        sourceSize.height <= 0) {
      return Offset(
        (localPos.dx / boxSize.width).clamp(0.0, 1.0),
        (localPos.dy / boxSize.height).clamp(0.0, 1.0),
      );
    }

    final srcAspect = sourceSize.width / sourceSize.height;
    final boxAspect = boxSize.width / boxSize.height;

    double renderW;
    double renderH;
    double offsetX;
    double offsetY;

    if (fitMode == DisplayFitMode.fit) {
      if (boxAspect > srcAspect) {
        renderH = boxSize.height;
        renderW = renderH * srcAspect;
        offsetX = (boxSize.width - renderW) / 2.0;
        offsetY = 0;
      } else {
        renderW = boxSize.width;
        renderH = renderW / srcAspect;
        offsetX = 0;
        offsetY = (boxSize.height - renderH) / 2.0;
      }
    } else {
      // DisplayFitMode.fill (BoxFit.cover)
      if (boxAspect > srcAspect) {
        renderW = boxSize.width;
        renderH = renderW / srcAspect;
        offsetX = 0;
        offsetY = (boxSize.height - renderH) / 2.0;
      } else {
        renderH = boxSize.height;
        renderW = renderH * srcAspect;
        offsetX = (boxSize.width - renderW) / 2.0;
        offsetY = 0;
      }
    }

    final nx = ((localPos.dx - offsetX) / renderW).clamp(0.0, 1.0);
    final ny = ((localPos.dy - offsetY) / renderH).clamp(0.0, 1.0);
    return Offset(nx, ny);
  }
}

class SecondScreenPage extends StatefulWidget {
  final ConnectionManager connectionManager;

  const SecondScreenPage({super.key, required this.connectionManager});

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> {
  static const _prefFitModeKey = 'coredeck_2nd_screen_fit_v1';
  static const _prefFpsOverrideKey = 'coredeck_2nd_screen_fps_v1';

  late final MediaService _mediaService;
  late final DeckService _deckService;
  final TextEditingController _kbController = TextEditingController();
  final FocusNode _kbFocusNode = FocusNode();

  List<DisplayDescriptorModel> _displays = const [];
  int _selectedDisplay = 0;
  Size _sourceSize = const Size(1920, 1080);
  DisplayFitMode _fitMode = DisplayFitMode.fit;
  DisplayFpsOverride _fpsOverride = DisplayFpsOverride.auto;
  String _activeEngineLabel = '';

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  Uint8List? _currentFrame;
  bool _showOverlay = true;
  bool _scrollMode = true;
  bool _showKeyboard = false;
  bool _pausedForGame = false;
  String? _statusMessage = 'Menghubungkan ke layar PC...';
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);
  double _accumScrollDy = 0;

  @override
  void initState() {
    super.initState();
    _mediaService = MediaService(widget.connectionManager);
    _deckService = DeckService(widget.connectionManager);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _initPrefsAndConnect();
  }

  @override
  void dispose() {
    _kbController.dispose();
    _kbFocusNode.dispose();
    _closeStream();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  Future<void> _initPrefsAndConnect() async {
    final prefs = await SharedPreferences.getInstance();
    final savedFit = prefs.getString(_prefFitModeKey);
    final savedFps = prefs.getString(_prefFpsOverrideKey);

    if (mounted) {
      setState(() {
        _fitMode = switch (savedFit) {
          'fill' => DisplayFitMode.fill,
          'stretch' => DisplayFitMode.stretch,
          _ => DisplayFitMode.fit,
        };
        _fpsOverride = switch (savedFps) {
          'fps30' => DisplayFpsOverride.fps30,
          'fps60' => DisplayFpsOverride.fps60,
          _ => DisplayFpsOverride.auto,
        };
      });
    }

    await _initAndConnect();
  }

  Future<void> _cycleFitMode() async {
    final next = switch (_fitMode) {
      DisplayFitMode.fit => DisplayFitMode.fill,
      DisplayFitMode.fill => DisplayFitMode.stretch,
      DisplayFitMode.stretch => DisplayFitMode.fit,
    };
    HapticFeedback.selectionClick();
    setState(() => _fitMode = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFitModeKey, next.name);
  }

  Future<void> _cycleFpsOverride() async {
    final next = switch (_fpsOverride) {
      DisplayFpsOverride.auto => DisplayFpsOverride.fps30,
      DisplayFpsOverride.fps30 => DisplayFpsOverride.fps60,
      DisplayFpsOverride.fps60 => DisplayFpsOverride.auto,
    };
    HapticFeedback.selectionClick();
    setState(() => _fpsOverride = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFpsOverrideKey, next.name);
    await _openStream(_selectedDisplay);
  }

  ({int fps, int maxWidth, int quality, String engine, String label}) _resolveStreamProfile() {
    final isUsb = widget.connectionManager.status.mode == TransportMode.usb;
    final useHigh60 = switch (_fpsOverride) {
      DisplayFpsOverride.fps60 => true,
      DisplayFpsOverride.fps30 => false,
      DisplayFpsOverride.auto => isUsb,
    };

    if (useHigh60) {
      return (
        fps: 60,
        maxWidth: 1600,
        quality: 82,
        engine: 'qsv',
        label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·60' : '60 FPS',
      );
    }
    return (
      fps: 30,
      maxWidth: 1280,
      quality: 68,
      engine: 'auto',
      label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·30' : '30 FPS',
    );
  }

  void _sendKeyboardText({bool withEnter = false}) {
    final text = _kbController.text;
    if (text.isNotEmpty) {
      _deckService.sendKeyboardText(text);
      _kbController.clear();
    }
    if (withEnter) {
      _deckService.sendKeyboardCombo(const ['ENTER']);
    }
  }

  Future<void> _initAndConnect() async {
    try {
      final (displays, recommended) = await _mediaService.listDisplays();
      if (!mounted) return;
      final recIdx = displays.isEmpty ? 0 : recommended.clamp(0, displays.length - 1);
      final recDisp = displays.isNotEmpty ? displays[recIdx] : null;
      setState(() {
        _displays = displays;
        _selectedDisplay = recIdx;
        if (recDisp != null) {
          _sourceSize = Size(recDisp.width.toDouble(), recDisp.height.toDouble());
        }
      });
      await _openStream(recIdx);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Gagal memuat daftar layar: $e');
    }
  }

  Future<void> _openStream(int displayIndex) async {
    await _closeStream();
    final profile = _resolveStreamProfile();

    setState(() {
      _pausedForGame = false;
      _statusMessage = 'Menyambung ke Monitor ${displayIndex + 1} (${profile.fps} FPS)...';
    });

    try {
      final ws = await _mediaService.connectDisplayStream(
        displayIndex: displayIndex,
        maxWidth: profile.maxWidth,
        quality: profile.quality,
        fps: profile.fps,
        engine: profile.engine,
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
                final type = map['type']?.toString();
                if (type == 'display_info') {
                  final w = (map['width'] is num) ? (map['width'] as num).toDouble() : _sourceSize.width;
                  final h = (map['height'] is num) ? (map['height'] as num).toDouble() : _sourceSize.height;
                  final eng = map['engine']?.toString() ?? '';
                  if (mounted) {
                    setState(() {
                      if (w > 0 && h > 0) _sourceSize = Size(w, h);
                      _activeEngineLabel = eng == 'intel_qsv' ? 'QSV' : 'GDI';
                    });
                  }
                } else if (type == 'display_paused') {
                  if (mounted) {
                    setState(() {
                      _pausedForGame = true;
                      _statusMessage = 'Auto-paused saat game fullscreen aktif (hemat GPU/FPS).';
                    });
                  }
                } else if (type == 'display_resumed') {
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
    final disp = (index >= 0 && index < _displays.length) ? _displays[index] : null;
    setState(() {
      _selectedDisplay = index;
      if (disp != null) {
        _sourceSize = Size(disp.width.toDouble(), disp.height.toDouble());
      }
    });
    _ws?.sink.add(jsonEncode({'type': 'select_display', 'displayIndex': index}));
  }

  void _sendTouch(String action, Offset localPos, Size boxSize, {int dy = 0}) {
    final ws = _ws;
    if (ws == null || boxSize.width <= 0 || boxSize.height <= 0) return;

    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 14) return;
      _lastMoveSent = now;
    }

    final norm = DisplayTouchMapper.mapTouchToNormalized(
      localPos: localPos,
      boxSize: boxSize,
      sourceSize: _sourceSize,
      fitMode: _fitMode,
    );

    ws.sink.add(jsonEncode({
      'type': 'touch',
      'action': action,
      'x': norm.dx,
      'y': norm.dy,
      if (dy != 0) 'dy': dy,
    }));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final profile = _resolveStreamProfile();

    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Interactive Display Canvas with Fit / Fill / Stretch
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
                onPanStart: (d) {
                  _accumScrollDy = 0;
                  if (!_scrollMode) {
                    _sendTouch('down', d.localPosition, boxSize);
                  }
                },
                onPanUpdate: (d) {
                  if (_scrollMode) {
                    _accumScrollDy += d.delta.dy * 4.0;
                    final dy = _accumScrollDy.round();
                    if (dy.abs() >= 18) {
                      _accumScrollDy -= dy;
                      _sendTouch('scroll', d.localPosition, boxSize, dy: dy.clamp(-480, 480));
                    }
                  } else {
                    _sendTouch('move', d.localPosition, boxSize);
                  }
                },
                onPanEnd: (_) {
                  if (!_scrollMode) {
                    _ws?.sink.add(jsonEncode({'type': 'touch', 'action': 'up', 'x': 0.5, 'y': 0.5}));
                  }
                },
                child: _currentFrame != null
                    ? Image.memory(
                        _currentFrame!,
                        width: boxSize.width,
                        height: boxSize.height,
                        fit: DisplayTouchMapper.boxFitFor(_fitMode),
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
                        color: const Color(0xD914161B),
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
                                style: const TextStyle(color: Colors.white, fontSize: 11.5),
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
                          const SizedBox(width: 6),
                          // Fit / Fill / Stretch toggle chip
                          _ToolbarPill(
                            label: DisplayTouchMapper.labelForFit(_fitMode),
                            icon: Icons.aspect_ratio_rounded,
                            accent: accent,
                            onTap: _cycleFitMode,
                          ),
                          const SizedBox(width: 6),
                          // Auto / 30 / 60 FPS override chip
                          _ToolbarPill(
                            label: _activeEngineLabel.isNotEmpty
                                ? '${profile.label} $_activeEngineLabel'
                                : profile.label,
                            icon: Icons.speed_rounded,
                            accent: accent,
                            onTap: _cycleFpsOverride,
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: _scrollMode ? 'Mode: Scroll (tap untuk Drag)' : 'Mode: Drag (tap untuk Scroll)',
                            visualDensity: VisualDensity.compact,
                            color: _scrollMode ? accent : Colors.white70,
                            icon: Icon(
                              _scrollMode ? Icons.swap_vert_rounded : Icons.pan_tool_alt_rounded,
                              size: 18,
                            ),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              setState(() => _scrollMode = !_scrollMode);
                            },
                          ),
                          IconButton(
                            tooltip: _showKeyboard ? 'Tutup Keyboard' : 'Buka Keyboard',
                            visualDensity: VisualDensity.compact,
                            color: _showKeyboard ? accent : Colors.white70,
                            icon: Icon(
                              _showKeyboard ? Icons.keyboard_hide_rounded : Icons.keyboard_rounded,
                              size: 18,
                            ),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              setState(() => _showKeyboard = !_showKeyboard);
                              if (_showKeyboard) {
                                _kbFocusNode.requestFocus();
                              } else {
                                _kbFocusNode.unfocus();
                              }
                            },
                          ),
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
                    color: const Color(0xD914161B),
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

          // Floating Keyboard Overlay with Live Text Preview
          if (_showKeyboard)
            Positioned(
              left: 12,
              right: 12,
              bottom: MediaQuery.of(context).viewInsets.bottom + 10,
              child: SafeArea(
                top: false,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                  decoration: BoxDecoration(
                    color: const Color(0xEB14161B),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF23262F)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (final item in const [
                              ('Bksp', ['BACKSPACE']),
                              ('Enter', ['ENTER']),
                              ('Esc', ['ESC']),
                              ('Tab', ['TAB']),
                              ('Ctrl+A', ['CTRL', 'A']),
                              ('Ctrl+C', ['CTRL', 'C']),
                              ('Ctrl+V', ['CTRL', 'V']),
                              ('Win', ['WIN']),
                            ]) ...[
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  _deckService.sendKeyboardCombo(item.$2);
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF0A0B0E),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: const Color(0xFF23262F)),
                                  ),
                                  child: Text(
                                    item.$1,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _kbController,
                              focusNode: _kbFocusNode,
                              style: const TextStyle(color: Colors.white, fontSize: 13.5),
                              textInputAction: TextInputAction.send,
                              decoration: InputDecoration(
                                hintText: 'Ketik di sini (terlihat sebelum dikirim)...',
                                hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
                                filled: true,
                                fillColor: const Color(0xFF0A0B0E),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(color: Color(0xFF23262F)),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(color: Color(0xFF23262F)),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide(color: accent),
                                ),
                              ),
                              onSubmitted: (_) => _sendKeyboardText(withEnter: true),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              minimumSize: Size.zero,
                            ),
                            onPressed: () => _sendKeyboardText(withEnter: false),
                            child: const Text('Kirim', style: TextStyle(fontSize: 12.5)),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: 'Tutup Keyboard',
                            visualDensity: VisualDensity.compact,
                            color: Colors.white70,
                            icon: const Icon(Icons.keyboard_hide_rounded, size: 19),
                            onPressed: () {
                              _kbFocusNode.unfocus();
                              setState(() => _showKeyboard = false);
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ToolbarPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color accent;
  final VoidCallback onTap;

  const _ToolbarPill({
    required this.label,
    required this.icon,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFF0A0B0E),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
