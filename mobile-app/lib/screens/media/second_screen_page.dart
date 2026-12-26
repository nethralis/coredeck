import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/media_service.dart';

class SecondScreenPage extends StatefulWidget {
  final ConnectionManager connectionManager;

  const SecondScreenPage({super.key, required this.connectionManager});

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> {
  late final MediaService _mediaService;
  late final DeckService _deckService;
  final TextEditingController _kbController = TextEditingController();
  final FocusNode _kbFocusNode = FocusNode();
  List<DisplayDescriptorModel> _displays = const [];
  int _selectedDisplay = 0;
  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  Uint8List? _currentFrame;
  bool _showOverlay = true;
  bool _scrollMode = true; // Default ON: 1-finger swipe sends mouse wheel scroll instead of drag-hold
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
    _initAndConnect();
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
      resizeToAvoidBottomInset: false,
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
                          const SizedBox(width: 4),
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
                          const SizedBox(width: 4),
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
