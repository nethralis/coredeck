import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Packs CoreDeck v0.21.x 13-byte binary gamepad packets matching PC `GamepadState.TryParsePacket`
/// bit-for-bit (`0x47`, uint16 LE buttons, int16 LE lx/ly/rx/ry, uint8 lt/rt).
class VirtualGamepadPacketBuilder {
  static const int packetMagic = 0x47; // 'G'
  static const int packetLength = 13;

  static const int btnA = 0x0001;
  static const int btnB = 0x0002;
  static const int btnX = 0x0004;
  static const int btnY = 0x0008;
  static const int btnLb = 0x0010;
  static const int btnRb = 0x0020;
  static const int btnBack = 0x0040;
  static const int btnStart = 0x0080;
  static const int btnL3 = 0x0100;
  static const int btnR3 = 0x0200;
  static const int btnDpadUp = 0x0400;
  static const int btnDpadDown = 0x0800;
  static const int btnDpadLeft = 0x1000;
  static const int btnDpadRight = 0x2000;

  static int _toInt16Axis(double value) {
    final clamped = value.clamp(-1.0, 1.0);
    return (clamped * 32767.0).round().clamp(-32768, 32767);
  }

  static Uint8List pack({
    int buttons = 0,
    double lx = 0.0,
    double ly = 0.0,
    double rx = 0.0,
    double ry = 0.0,
    int lt = 0,
    int rt = 0,
  }) {
    final data = ByteData(packetLength);
    data.setUint8(0, packetMagic);
    data.setUint16(1, buttons & 0xFFFF, Endian.little);
    data.setInt16(3, _toInt16Axis(lx), Endian.little);
    data.setInt16(5, _toInt16Axis(ly), Endian.little);
    data.setInt16(7, _toInt16Axis(rx), Endian.little);
    data.setInt16(9, _toInt16Axis(ry), Endian.little);
    data.setUint8(11, lt.clamp(0, 255));
    data.setUint8(12, rt.clamp(0, 255));
    return data.buffer.asUint8List();
  }

  static Uint8List neutral() => pack();
}

/// Multi-touch independent dark frosted-glass On-Screen Virtual Touch Gamepad Overlay.
///
/// - Renders ONLY corner controls inside [safeVideoRect], leaving the central screen completely
///   unobstructed for direct touch, camera drag, or pinch-to-zoom.
/// - Tracks pointer IDs independently per control so left analog stick + ABXY + shoulders work
///   simultaneously with zero gesture-arena conflicts.
/// - Wrapped in [RepaintBoundary] with lightweight translucent glass styling (~0.28 alpha, no
///   heavy per-button BackdropFilter) so 60fps video texture rendering stays completely isolated.
/// - Automatically emits a neutral packet on dispose so no button or stick is ever stuck.
class VirtualGamepadOverlay extends StatefulWidget {
  final Rect safeVideoRect;
  final Color accent;
  final String preset; // 'xbox' | 'wuwa'
  final ValueChanged<Uint8List> onSendPacket;

  const VirtualGamepadOverlay({
    super.key,
    required this.safeVideoRect,
    required this.accent,
    this.preset = 'xbox',
    required this.onSendPacket,
  });

  @override
  State<VirtualGamepadOverlay> createState() => _VirtualGamepadOverlayState();
}

class _VirtualGamepadOverlayState extends State<VirtualGamepadOverlay> {
  static const double _stickSize = 122.0;
  static const double _stickKnobSize = 46.0;
  static const double _deadzone = 0.08;

  int? _stickPointerId;
  Offset _stickOrigin = Offset.zero;
  double _lx = 0.0;
  double _ly = 0.0;

  // Map pointerId -> button mask (or trigger tag: -1 = LT, -2 = RT)
  final Map<int, int> _activeButtonPointers = <int, int>{};
  int _pressedButtons = 0;
  int _lt = 0;
  int _rt = 0;
  bool _hasSentNonNeutral = false;

  @override
  void dispose() {
    if (_hasSentNonNeutral || _pressedButtons != 0 || _lt != 0 || _rt != 0 || _lx != 0 || _ly != 0) {
      widget.onSendPacket(VirtualGamepadPacketBuilder.neutral());
    }
    super.dispose();
  }

  void _emitState() {
    final isNeutral = _pressedButtons == 0 && _lt == 0 && _rt == 0 && _lx == 0.0 && _ly == 0.0;
    if (!isNeutral) _hasSentNonNeutral = true;
    widget.onSendPacket(
      VirtualGamepadPacketBuilder.pack(
        buttons: _pressedButtons,
        lx: _lx,
        ly: _ly,
        lt: _lt,
        rt: _rt,
      ),
    );
  }

  void _recomputeButtonsAndTriggers() {
    if (!mounted) return;
    int mask = 0;
    int lt = 0;
    int rt = 0;
    for (final code in _activeButtonPointers.values) {
      if (code == -1) {
        lt = 255;
      } else if (code == -2) {
        rt = 255;
      } else if (code > 0) {
        mask |= code;
      }
    }
    if (mask != _pressedButtons || lt != _lt || rt != _rt) {
      setState(() {
        _pressedButtons = mask;
        _lt = lt;
        _rt = rt;
      });
      _emitState();
    }
  }

  void _handleButtonDown(int pointerId, int code) {
    HapticFeedback.selectionClick();
    _activeButtonPointers[pointerId] = code;
    _recomputeButtonsAndTriggers();
  }

  void _handleButtonUp(int pointerId) {
    if (_activeButtonPointers.remove(pointerId) != null) {
      _recomputeButtonsAndTriggers();
    }
  }

  void _updateStickFromLocal(Offset localPos) {
    if (!mounted) return;
    final maxRadius = (_stickSize - _stickKnobSize) / 2.0;
    final delta = localPos - _stickOrigin;
    final dist = delta.distance;
    if (dist <= 0.001) {
      if (_lx != 0.0 || _ly != 0.0) {
        setState(() {
          _lx = 0.0;
          _ly = 0.0;
        });
        _emitState();
      }
      return;
    }

    final clampedDist = math.min(dist, maxRadius);
    final normMag = clampedDist / maxRadius;
    double nextX = 0.0;
    double nextY = 0.0;
    if (normMag > _deadzone) {
      final rescaled = ((normMag - _deadzone) / (1.0 - _deadzone)).clamp(0.0, 1.0);
      final dirX = delta.dx / dist;
      final dirY = delta.dy / dist;
      nextX = (dirX * rescaled).clamp(-1.0, 1.0);
      // Invert screen Y so UP = +1.0 matching PC GamepadState / XInput
      nextY = (-dirY * rescaled).clamp(-1.0, 1.0);
    }

    if ((nextX - _lx).abs() >= 0.015 || (nextY - _ly).abs() >= 0.015) {
      setState(() {
        _lx = nextX;
        _ly = nextY;
      });
      _emitState();
    }
  }

  void _resetStick() {
    _stickPointerId = null;
    if (!mounted) return;
    if (_lx != 0.0 || _ly != 0.0) {
      setState(() {
        _lx = 0.0;
        _ly = 0.0;
      });
      _emitState();
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final video = widget.safeVideoRect;
    final isWuwa = widget.preset == 'wuwa';
    final accent = widget.accent;

    // Keep controls strictly inside the visible 16:9 safe frame with comfortable margin
    final padX = math.max(14.0, video.width * 0.024);
    final padBottom = math.max(16.0, video.height * 0.045);
    final shoulderTop = video.top + math.max(46.0, video.height * 0.13);

    final stickLeft = video.left + padX;
    final stickTop = math.max(shoulderTop + 44.0, video.bottom - _stickSize - padBottom);

    const double diamondSize = 148.0;
    final diamondLeft = math.max(video.left + padX + _stickSize + 24.0, video.right - diamondSize - padX);
    final diamondTop = math.max(shoulderTop + 44.0, video.bottom - diamondSize - padBottom + 6.0);

    final double maxKnobOffset = (_stickSize - _stickKnobSize) / 2.0;

    return RepaintBoundary(
      key: const ValueKey('virtual_gamepad_overlay'),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Top-Left Shoulders: LT & LB
          Positioned(
            left: video.left + padX,
            top: shoulderTop,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildShoulderPill(
                  key: const ValueKey('vpad_btn_lt'),
                  label: 'LT',
                  subLabel: isWuwa ? 'RMB' : null,
                  pressed: _lt > 0,
                  accent: accent,
                  code: -1,
                ),
                const SizedBox(width: 8),
                _buildShoulderPill(
                  key: const ValueKey('vpad_btn_lb'),
                  label: 'LB',
                  subLabel: isWuwa ? 'Q' : null,
                  pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnLb) != 0,
                  accent: accent,
                  code: VirtualGamepadPacketBuilder.btnLb,
                ),
              ],
            ),
          ),

          // Top-Right Shoulders: RB & RT
          Positioned(
            left: math.max(video.left + padX + 160.0, video.right - padX - 132.0),
            top: shoulderTop,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildShoulderPill(
                  key: const ValueKey('vpad_btn_rb'),
                  label: 'RB',
                  subLabel: isWuwa ? 'R' : null,
                  pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnRb) != 0,
                  accent: accent,
                  code: VirtualGamepadPacketBuilder.btnRb,
                ),
                const SizedBox(width: 8),
                _buildShoulderPill(
                  key: const ValueKey('vpad_btn_rt'),
                  label: 'RT',
                  subLabel: isWuwa ? 'LMB' : null,
                  pressed: _rt > 0,
                  accent: accent,
                  code: -2,
                ),
              ],
            ),
          ),

          // Bottom-Left: Virtual Analog Stick (LX / LY)
          Positioned(
            left: stickLeft,
            top: stickTop,
            width: _stickSize,
            height: _stickSize,
            child: Listener(
              key: const ValueKey('vpad_left_stick'),
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) {
                if (_stickPointerId != null) return;
                HapticFeedback.selectionClick();
                _stickPointerId = e.pointer;
                _stickOrigin = const Offset(_stickSize / 2.0, _stickSize / 2.0);
                _updateStickFromLocal(e.localPosition);
              },
              onPointerMove: (e) {
                if (e.pointer != _stickPointerId) return;
                _updateStickFromLocal(e.localPosition);
              },
              onPointerUp: (e) {
                if (e.pointer != _stickPointerId) return;
                _resetStick();
              },
              onPointerCancel: (e) {
                if (e.pointer != _stickPointerId) return;
                _resetStick();
              },
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color.fromRGBO(14, 18, 28, 0.28),
                  border: Border.all(
                    color: _stickPointerId != null
                        ? accent.withValues(alpha: 0.62)
                        : Colors.white.withValues(alpha: 0.20),
                    width: 1.2,
                  ),
                ),
                child: Stack(
                  children: [
                    // Subtle crosshair ring
                    Center(
                      child: Container(
                        width: _stickSize * 0.44,
                        height: _stickSize * 0.44,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.08),
                            width: 1,
                          ),
                        ),
                      ),
                    ),
                    // Moving thumb nub
                    Positioned(
                      left: (_stickSize - _stickKnobSize) / 2.0 + _lx * maxKnobOffset,
                      top: (_stickSize - _stickKnobSize) / 2.0 - _ly * maxKnobOffset,
                      width: _stickKnobSize,
                      height: _stickKnobSize,
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _stickPointerId != null
                              ? accent.withValues(alpha: 0.42)
                              : const Color.fromRGBO(241, 245, 249, 0.24),
                          border: Border.all(
                            color: _stickPointerId != null
                                ? accent.withValues(alpha: 0.85)
                                : Colors.white.withValues(alpha: 0.36),
                            width: 1.2,
                          ),
                        ),
                        child: Center(
                          child: Text(
                            isWuwa ? 'WASD' : 'LS',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.78),
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Bottom-Right: Diamond ABXY Face Buttons
          Positioned(
            left: diamondLeft,
            top: diamondTop,
            width: diamondSize,
            height: diamondSize,
            child: Stack(
              children: [
                // Top: Y (E)
                Positioned(
                  left: (diamondSize - 46) / 2,
                  top: 0,
                  child: _buildFaceButton(
                    key: const ValueKey('vpad_btn_y'),
                    label: 'Y',
                    subLabel: isWuwa ? 'E' : null,
                    pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnY) != 0,
                    accent: const Color(0xFFF59E0B),
                    code: VirtualGamepadPacketBuilder.btnY,
                  ),
                ),
                // Left: X (Atk / LMB)
                Positioned(
                  left: 0,
                  top: (diamondSize - 46) / 2,
                  child: _buildFaceButton(
                    key: const ValueKey('vpad_btn_x'),
                    label: 'X',
                    subLabel: isWuwa ? 'Atk' : null,
                    pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnX) != 0,
                    accent: const Color(0xFF38BDF8),
                    code: VirtualGamepadPacketBuilder.btnX,
                  ),
                ),
                // Right: B (Dash / Shift)
                Positioned(
                  right: 0,
                  top: (diamondSize - 46) / 2,
                  child: _buildFaceButton(
                    key: const ValueKey('vpad_btn_b'),
                    label: 'B',
                    subLabel: isWuwa ? 'Dash' : null,
                    pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnB) != 0,
                    accent: const Color(0xFFF87171),
                    code: VirtualGamepadPacketBuilder.btnB,
                  ),
                ),
                // Bottom: A (Space / Jump)
                Positioned(
                  left: (diamondSize - 46) / 2,
                  bottom: 0,
                  child: _buildFaceButton(
                    key: const ValueKey('vpad_btn_a'),
                    label: 'A',
                    subLabel: isWuwa ? 'Space' : null,
                    pressed: (_pressedButtons & VirtualGamepadPacketBuilder.btnA) != 0,
                    accent: accent,
                    code: VirtualGamepadPacketBuilder.btnA,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFaceButton({
    required Key key,
    required String label,
    String? subLabel,
    required bool pressed,
    required Color accent,
    required int code,
  }) {
    return Listener(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _handleButtonDown(e.pointer, code),
      onPointerUp: (e) => _handleButtonUp(e.pointer),
      onPointerCancel: (e) => _handleButtonUp(e.pointer),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 70),
        width: 46,
        height: 46,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: pressed
              ? accent.withValues(alpha: 0.40)
              : const Color.fromRGBO(14, 18, 28, 0.28),
          border: Border.all(
            color: pressed
                ? accent.withValues(alpha: 0.88)
                : Colors.white.withValues(alpha: 0.22),
            width: 1.15,
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              style: TextStyle(
                color: pressed ? Colors.white : Colors.white.withValues(alpha: 0.86),
                fontSize: subLabel != null ? 12.5 : 14.5,
                fontWeight: FontWeight.w700,
                height: 1.0,
              ),
            ),
            if (subLabel != null) ...[
              const SizedBox(height: 1.5),
              Text(
                subLabel,
                style: TextStyle(
                  color: pressed
                      ? Colors.white.withValues(alpha: 0.92)
                      : accent.withValues(alpha: 0.88),
                  fontSize: 8.2,
                  fontWeight: FontWeight.w600,
                  height: 1.0,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildShoulderPill({
    required Key key,
    required String label,
    String? subLabel,
    required bool pressed,
    required Color accent,
    required int code,
  }) {
    return Listener(
      key: key,
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) => _handleButtonDown(e.pointer, code),
      onPointerUp: (e) => _handleButtonUp(e.pointer),
      onPointerCancel: (e) => _handleButtonUp(e.pointer),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 70),
        width: 62,
        height: 30,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(11),
          color: pressed
              ? accent.withValues(alpha: 0.38)
              : const Color.fromRGBO(14, 18, 28, 0.28),
          border: Border.all(
            color: pressed
                ? accent.withValues(alpha: 0.85)
                : Colors.white.withValues(alpha: 0.22),
            width: 1.1,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              style: TextStyle(
                color: Colors.white.withValues(alpha: pressed ? 1.0 : 0.86),
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (subLabel != null) ...[
              const SizedBox(width: 3),
              Text(
                subLabel,
                style: TextStyle(
                  color: pressed ? Colors.white : accent.withValues(alpha: 0.88),
                  fontSize: 9,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
