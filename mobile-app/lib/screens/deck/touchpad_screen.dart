import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/deck_service.dart';

class TouchpadScreen extends StatefulWidget {
  final DeckService deckService;

  const TouchpadScreen({super.key, required this.deckService});

  @override
  State<TouchpadScreen> createState() => _TouchpadScreenState();
}

class _TouchpadScreenState extends State<TouchpadScreen> {
  static const _prefSensitivityKey = 'coredeck_touchpad_sensitivity_v1';

  final TextEditingController _textController = TextEditingController();
  double _sensitivity = 1.6;
  int _lastSensHapticStep = 16;
  bool _showKeyboard = false;
  int _pointerCount = 0;
  DateTime _lastSend = DateTime.fromMillisecondsSinceEpoch(0);
  double _accumDx = 0;
  double _accumDy = 0;

  @override
  void initState() {
    super.initState();
    _loadSensitivity();
  }

  Future<void> _loadSensitivity() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getDouble(_prefSensitivityKey);
    if (saved != null && mounted) {
      setState(() => _sensitivity = saved.clamp(0.6, 3.5));
    }
  }

  Future<void> _saveSensitivity(double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefSensitivityKey, value.clamp(0.6, 3.5));
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  void _flushDelta({bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastSend).inMilliseconds < 16) return;

    final dx = _accumDx.round();
    final dy = _accumDy.round();
    if (dx == 0 && dy == 0) return;

    _accumDx -= dx;
    _accumDy -= dy;
    _lastSend = now;

    if (_pointerCount >= 2) {
      widget.deckService.sendTouchpadScroll((-dy * 8).clamp(-480, 480));
    } else {
      widget.deckService.sendTouchpadMove(dx, dy);
    }
  }

  void _sendTypedText() {
    final text = _textController.text;
    if (text.isEmpty) return;
    widget.deckService.sendKeyboardText(text);
    _textController.clear();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Touchpad & Keyboard',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
        actions: [
          IconButton(
            tooltip: _showKeyboard ? 'Hide Keyboard' : 'Show Keyboard',
            icon: Icon(
              _showKeyboard ? Icons.keyboard_hide_rounded : Icons.keyboard_rounded,
              color: _showKeyboard ? accent : null,
            ),
            onPressed: () => setState(() => _showKeyboard = !_showKeyboard),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            children: [
              // Touchpad Surface
              Expanded(
                child: Listener(
                  onPointerDown: (_) => _pointerCount++,
                  onPointerUp: (_) => _pointerCount = (_pointerCount - 1).clamp(0, 10),
                  onPointerCancel: (_) => _pointerCount = 0,
                  child: GestureDetector(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      widget.deckService.sendTouchpadClick(button: 'left');
                    },
                    onDoubleTap: () {
                      HapticFeedback.lightImpact();
                      widget.deckService.sendTouchpadClick(button: 'left', doubleClick: true);
                    },
                    onLongPress: () {
                      HapticFeedback.mediumImpact();
                      widget.deckService.sendTouchpadClick(button: 'right');
                    },
                    onScaleUpdate: (details) {
                      _accumDx += details.focalPointDelta.dx * _sensitivity;
                      _accumDy += details.focalPointDelta.dy * _sensitivity;
                      _flushDelta();
                    },
                    onScaleEnd: (_) => _flushDelta(force: true),
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: theme.dividerColor, width: 1),
                      ),
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.touch_app_rounded,
                              size: 32,
                              color: theme.colorScheme.secondary.withValues(alpha: 0.45),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '1 finger: cursor / tap click  ·  2 fingers: scroll  ·  hold: right click',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color: theme.colorScheme.secondary.withValues(alpha: 0.75),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),

              // Left / Right Mouse Buttons
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(46),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        widget.deckService.sendTouchpadClick(button: 'left');
                      },
                      child: const Text('Left Click'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size.fromHeight(46),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        widget.deckService.sendTouchpadClick(button: 'right');
                      },
                      child: const Text('Right Click'),
                    ),
                  ),
                ],
              ),

              // Sensitivity slider
              Row(
                children: [
                  Text(
                    'Sensitivity',
                    style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                  ),
                  Expanded(
                    child: Slider(
                      value: _sensitivity,
                      min: 0.6,
                      max: 3.5,
                      onChangeStart: (v) {
                        _lastSensHapticStep = (v * 10).round();
                        HapticFeedback.selectionClick();
                      },
                      onChanged: (v) {
                        final step = (v * 10).round();
                        if (step != _lastSensHapticStep) {
                          _lastSensHapticStep = step;
                          HapticFeedback.selectionClick();
                        }
                        setState(() => _sensitivity = v);
                      },
                      onChangeEnd: (v) => _saveSensitivity(v),
                    ),
                  ),
                  Text(
                    '${_sensitivity.toStringAsFixed(1)}x',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ],
              ),

              // Optional Remote Keyboard Panel
              if (_showKeyboard) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _textController,
                        decoration: const InputDecoration(
                          hintText: 'Type text to send to PC...',
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        ),
                        onSubmitted: (_) => _sendTypedText(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _sendTypedText,
                      child: const Text('Send'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final entry in const [
                      ('Esc', ['ESC']),
                      ('Tab', ['TAB']),
                      ('Enter', ['ENTER']),
                      ('Bksp', ['BACKSPACE']),
                      ('Win', ['WIN']),
                    ])
                      ActionChip(
                        label: Text(entry.$1, style: const TextStyle(fontSize: 12)),
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          widget.deckService.sendKeyboardCombo(entry.$2);
                        },
                      ),
                    for (final arrow in const [
                      (Icons.keyboard_arrow_up_rounded, 'Up', ['UP']),
                      (Icons.keyboard_arrow_down_rounded, 'Down', ['DOWN']),
                      (Icons.keyboard_arrow_left_rounded, 'Left', ['LEFT']),
                      (Icons.keyboard_arrow_right_rounded, 'Right', ['RIGHT']),
                    ])
                      ActionChip(
                        tooltip: arrow.$2,
                        label: Icon(arrow.$1, size: 17),
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          widget.deckService.sendKeyboardCombo(arrow.$3);
                        },
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
