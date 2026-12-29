import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/virtual_gamepad_layout.dart';

/// Packs CoreDeck v0.21.x binary gamepad, mouse-delta, and direct input packets
/// matching Windows `GamepadState` bit-for-bit:
/// - 13-byte Gamepad State (`0x47`): `[0x47, buttons(u16 LE), lx(i16 LE), ly(i16 LE), rx(i16 LE), ry(i16 LE), lt(u8), rt(u8)]`
/// - 5-byte Relative Mouse Delta (`0x4D`): `[0x4D, dx(i16 LE), dy(i16 LE)]`
/// - 4-byte Direct Keyboard/Mouse Input (`0x4B`): `[0x4B, kind(0=key, 1=mouseBtn, 2=releaseAll), code, pressed(1|0)]`
class VirtualGamepadPacketBuilder {
  static const int packetMagic = 0x47; // 'G'
  static const int packetLength = 13;

  static const int mouseDeltaMagic = 0x4D; // 'M'
  static const int mouseDeltaLength = 5;

  static const int directInputMagic = 0x4B; // 'K'
  static const int directInputLength = 4;
  static const int directKindKey = 0;
  static const int directKindMouse = 1;
  static const int directKindReleaseAll = 2;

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

  static Uint8List packMouseDelta(int dx, int dy) {
    final data = ByteData(mouseDeltaLength);
    data.setUint8(0, mouseDeltaMagic);
    data.setInt16(1, dx.clamp(-32768, 32767), Endian.little);
    data.setInt16(3, dy.clamp(-32768, 32767), Endian.little);
    return data.buffer.asUint8List();
  }

  static Uint8List packDirectInput(int kind, int code, bool pressed) {
    return Uint8List.fromList(<int>[
      directInputMagic,
      kind & 0xFF,
      code & 0xFF,
      pressed ? 1 : 0,
    ]);
  }

  static Uint8List releaseAllDirectInput() =>
      packDirectInput(directKindReleaseAll, 0, false);
}

class _RadialDpadState {
  static const idle = _RadialDpadState(active: false, directionIndex: -1);

  final bool active;
  final int directionIndex; // -1 none, 0 up, 1 right, 2 down, 3 left

  const _RadialDpadState({required this.active, required this.directionIndex});

  @override
  bool operator ==(Object other) =>
      other is _RadialDpadState &&
      other.active == active &&
      other.directionIndex == directionIndex;

  @override
  int get hashCode => Object.hash(active, directionIndex);
}

class _TurboSlot {
  final VirtualControlBinding binding;
  Timer timer;
  bool isCurrentlyDown;

  _TurboSlot({
    required this.binding,
    required this.timer,
    required this.isCurrentlyDown,
  });
}

/// Pro Multi-Touch Dark Glass Virtual Touch Gamepad Overlay (CoreDeck v0.21.2).
///
/// - **Zero 120Hz `setState`:** Joystick knobs, button highlights, radial D-Pad ring,
///   and idle auto-dim run entirely on isolated [ValueNotifier] builders inside [RepaintBoundary]s.
/// - **Zero `BackdropFilter`:** Translucent dark glass fill + hairline borders keep Impeller
///   Vulkan / MediaTek compositing at full 60fps.
/// - Supports Fixed & Floating Left Stick, optional Right Stick, Right-Side Camera Touch-Look
///   Zone (`0x4D` mouse delta or RS), Standalone D-Pad, Center Hold-and-Drag Radial D-Pad
///   (`↑/→/↓/←` or `1/2/3/4`), per-button `Hold` / `Toggle` / `Turbo`, Hybrid `0x4B` direct
///   PC key/mouse bindings, Auto-Dim on idle, and Auto-Hide with physical gamepads.
/// - Automatically emits both `0x4B` release-all AND `0x47` neutral on `dispose()`.
class VirtualGamepadOverlay extends StatefulWidget {
  final Rect safeVideoRect;
  final Color accent;
  final String preset; // Fallback built-in preset ID when [layoutController] is omitted.
  final ValueChanged<Uint8List> onSendPacket;
  final VirtualGamepadLayoutController? layoutController;
  final bool physicalGamepadConnected;
  final bool forceFullDefaultMode;

  const VirtualGamepadOverlay({
    super.key,
    required this.safeVideoRect,
    required this.accent,
    this.preset = VirtualPadBuiltInPresets.defaultId,
    required this.onSendPacket,
    this.layoutController,
    this.physicalGamepadConnected = false,
    this.forceFullDefaultMode = false,
  });

  @override
  State<VirtualGamepadOverlay> createState() => _VirtualGamepadOverlayState();
}

class _VirtualGamepadOverlayState extends State<VirtualGamepadOverlay> {
  static const double _baseStickSize = 118.0;
  static const double _baseKnobSize = 44.0;
  static const double _baseRightStickSize = 96.0;
  static const double _baseRightKnobSize = 38.0;
  static const double _baseFaceBtnSize = 46.0;
  static const double _baseShoulderW = 60.0;
  static const double _baseShoulderH = 30.0;
  static const double _baseSlideShoulderW = 78.0;
  static const double _baseSlideShoulderH = 34.0;
  static const double _baseUtilW = 58.0;
  static const double _baseUtilH = 24.0;
  static const double _baseThumbBtnSize = 34.0;
  static const double _baseDpadSize = 88.0;
  static const double _baseRadialDotSize = 28.0;

  static const Duration _idleDimDelay = Duration(seconds: 3);
  static const Duration _turboHalfPeriod = Duration(milliseconds: 42); // ~11.9Hz
  static const Duration _centerHoldDuration = Duration(milliseconds: 350);
  static const Duration _doubleTapWindow = Duration(milliseconds: 300);
  static const double _slideShoulderThresholdPx = 18.0;
  static const double _slideShoulderReturnThresholdPx = 10.0;
  static const Color _rsAccentColor = Color(0xFF06B6D4);

  // Isolated ValueNotifiers (ZERO setState on 120Hz touch input!)
  final ValueNotifier<Offset> _leftStickNorm = ValueNotifier<Offset>(Offset.zero);
  final ValueNotifier<bool> _leftStickActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _leftStickAsRight = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _leftStickCenterHold = ValueNotifier<bool>(false);
  final ValueNotifier<Offset?> _floatingStickCenter = ValueNotifier<Offset?>(null);

  final ValueNotifier<Offset> _rightStickNorm = ValueNotifier<Offset>(Offset.zero);
  final ValueNotifier<bool> _rightStickActive = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _rightStickCenterHold = ValueNotifier<bool>(false);

  // Slide-shoulder states: 0 = idle, 1 = LB/RB active, 2 = LT/RT slid active
  final ValueNotifier<int> _leftSlideShoulderState = ValueNotifier<int>(0);
  final ValueNotifier<int> _rightSlideShoulderState = ValueNotifier<int>(0);

  final ValueNotifier<int> _pressedVisualMask = ValueNotifier<int>(0);
  final ValueNotifier<int> _toggledVisualMask = ValueNotifier<int>(0);
  final ValueNotifier<int> _dpadVisualMask = ValueNotifier<int>(0);
  final ValueNotifier<_RadialDpadState> _radialState =
      ValueNotifier<_RadialDpadState>(_RadialDpadState.idle);
  final ValueNotifier<bool> _isDimmed = ValueNotifier<bool>(false);

  // Active pointer trackers
  int? _leftStickPointerId;
  Offset _leftStickOriginGlobal = Offset.zero;
  double _leftStickMaxRadius = 37.0;
  bool _leftStickMovedOut = false;
  Timer? _leftCenterHoldTimer;
  VirtualControlBinding? _leftCenterHoldBinding;
  Timer? _leftDoubleTapWindowTimer;
  bool _awaitingLeftSecondTap = false;
  bool _leftTapIsSecondTap = false;
  final Set<int> _leftStickHeldKeyCodes = <int>{};

  int? _rightStickPointerId;
  Offset _rightStickOriginGlobal = Offset.zero;
  double _rightStickMaxRadius = 29.0;
  bool _rightStickMovedOut = false;
  Timer? _rightCenterHoldTimer;
  VirtualControlBinding? _rightCenterHoldBinding;

  // Slide shoulder active pointer state
  int? _leftSlidePointerId;
  Offset _leftSlideOriginGlobal = Offset.zero;
  VirtualControlBinding? _leftSlideActiveBinding;
  bool _leftSlideSwitched = false;

  int? _rightSlidePointerId;
  Offset _rightSlideOriginGlobal = Offset.zero;
  VirtualControlBinding? _rightSlideActiveBinding;
  bool _rightSlideSwitched = false;

  int? _cameraPointerId;
  Offset _cameraLastGlobal = Offset.zero;
  Offset _cameraOriginGlobal = Offset.zero;
  double _cameraSubPixelX = 0.0;
  double _cameraSubPixelY = 0.0;

  int? _dpadPointerId;
  int _dpadHeldMask = 0; // bit 0=Up, 1=Right, 2=Down, 3=Left

  int? _radialPointerId;
  Offset _radialOriginGlobal = Offset.zero;
  int _radialHeldDir = -1;
  VirtualControlBinding? _radialHeldBinding;

  // Per-pointer active hold bindings (for Hold buttons)
  final Map<int, ({VirtualControlId id, VirtualControlBinding binding})>
      _activeHoldPointers = {};

  // Latched toggle buttons
  final Map<VirtualControlId, VirtualControlBinding> _toggledButtons = {};

  // Active turbo timers keyed by pointerId
  final Map<int, ({VirtualControlId id, _TurboSlot slot})> _activeTurboPointers = {};

  // Reference-counted hardware/XInput states so multi-source bindings never clash
  final Map<int, int> _xinputButtonRefCount = <int, int>{};
  int _ltRefCount = 0;
  int _rtRefCount = 0;
  final Map<int, int> _directKeyRefCount = <int, int>{};
  final Map<int, int> _directMouseRefCount = <int, int>{};

  // Current XInput 0x47 payload state
  int _xinputButtons = 0;
  double _lx = 0.0;
  double _ly = 0.0;
  double _rx = 0.0;
  double _ry = 0.0;
  int _lt = 0;
  int _rt = 0;

  int _activeTouchCount = 0;
  Timer? _idleDimTimer;
  bool _disposed = false;

  VirtualPadPreset get _activePreset {
    if (widget.layoutController != null) {
      return widget.layoutController!.activePreset;
    }
    return VirtualPadBuiltInPresets.byId(widget.preset);
  }

  VirtualPadSettings get _settings => _activePreset.settings;

  bool get _isAutoHidden =>
      widget.physicalGamepadConnected && _settings.autoHideWithPhysicalGamepad;

  @override
  void initState() {
    super.initState();
    widget.layoutController?.addListener(_onLayoutChanged);
  }

  @override
  void didUpdateWidget(covariant VirtualGamepadOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layoutController != widget.layoutController) {
      oldWidget.layoutController?.removeListener(_onLayoutChanged);
      widget.layoutController?.addListener(_onLayoutChanged);
    }
    if (widget.physicalGamepadConnected &&
        !oldWidget.physicalGamepadConnected &&
        _settings.autoHideWithPhysicalGamepad) {
      _releaseAllActiveInputs(emitNeutralPackets: true);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    widget.layoutController?.removeListener(_onLayoutChanged);
    _idleDimTimer?.cancel();
    _idleDimTimer = null;
    _leftCenterHoldTimer?.cancel();
    _leftCenterHoldTimer = null;
    _leftDoubleTapWindowTimer?.cancel();
    _leftDoubleTapWindowTimer = null;
    _rightCenterHoldTimer?.cancel();
    _rightCenterHoldTimer = null;
    _cancelAllTurboTimersOnly();
    // Emit 0x4B release-all FIRST, then 13-byte 0x47 neutral SECOND so BOTH
    // direct keys/mouse and Xbox sticks/buttons reset cleanly (and last packet is 0x47 neutral).
    widget.onSendPacket(VirtualGamepadPacketBuilder.releaseAllDirectInput());
    widget.onSendPacket(VirtualGamepadPacketBuilder.neutral());

    _leftStickNorm.dispose();
    _leftStickActive.dispose();
    _leftStickAsRight.dispose();
    _leftStickCenterHold.dispose();
    _floatingStickCenter.dispose();
    _rightStickNorm.dispose();
    _rightStickActive.dispose();
    _rightStickCenterHold.dispose();
    _leftSlideShoulderState.dispose();
    _rightSlideShoulderState.dispose();
    _pressedVisualMask.dispose();
    _toggledVisualMask.dispose();
    _dpadVisualMask.dispose();
    _radialState.dispose();
    _isDimmed.dispose();
    super.dispose();
  }

  void _onLayoutChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _cancelAllTurboTimersOnly() {
    for (final entry in _activeTurboPointers.values) {
      entry.slot.timer.cancel();
    }
    _activeTurboPointers.clear();
  }

  void _releaseAllActiveInputs({required bool emitNeutralPackets}) {
    _idleDimTimer?.cancel();
    _idleDimTimer = null;
    _leftCenterHoldTimer?.cancel();
    _leftCenterHoldTimer = null;
    _leftDoubleTapWindowTimer?.cancel();
    _leftDoubleTapWindowTimer = null;
    _rightCenterHoldTimer?.cancel();
    _rightCenterHoldTimer = null;
    _cancelAllTurboTimersOnly();
    _activeHoldPointers.clear();
    _toggledButtons.clear();
    _xinputButtonRefCount.clear();
    _ltRefCount = 0;
    _rtRefCount = 0;
    _directKeyRefCount.clear();
    _directMouseRefCount.clear();
    _leftStickHeldKeyCodes.clear();
    _leftStickPointerId = null;
    _leftStickMovedOut = false;
    _leftCenterHoldBinding = null;
    _awaitingLeftSecondTap = false;
    _leftTapIsSecondTap = false;
    _rightStickPointerId = null;
    _rightStickMovedOut = false;
    _rightCenterHoldBinding = null;
    _leftSlidePointerId = null;
    _leftSlideActiveBinding = null;
    _leftSlideSwitched = false;
    _rightSlidePointerId = null;
    _rightSlideActiveBinding = null;
    _rightSlideSwitched = false;
    _cameraPointerId = null;
    _dpadPointerId = null;
    _dpadHeldMask = 0;
    _radialPointerId = null;
    _radialHeldDir = -1;
    _radialHeldBinding = null;
    _activeTouchCount = 0;
    _xinputButtons = 0;
    _lx = 0.0;
    _ly = 0.0;
    _rx = 0.0;
    _ry = 0.0;
    _lt = 0;
    _rt = 0;

    if (!_disposed) {
      _leftStickNorm.value = Offset.zero;
      _leftStickActive.value = false;
      _leftStickCenterHold.value = false;
      _floatingStickCenter.value = null;
      _rightStickNorm.value = Offset.zero;
      _rightStickActive.value = false;
      _rightStickCenterHold.value = false;
      _leftSlideShoulderState.value = 0;
      _rightSlideShoulderState.value = 0;
      _pressedVisualMask.value = 0;
      _toggledVisualMask.value = 0;
      _dpadVisualMask.value = 0;
      _radialState.value = _RadialDpadState.idle;
      _isDimmed.value = false;
    }

    if (emitNeutralPackets) {
      widget.onSendPacket(VirtualGamepadPacketBuilder.releaseAllDirectInput());
      widget.onSendPacket(VirtualGamepadPacketBuilder.neutral());
    }
  }

  void _triggerHaptic() {
    if (_settings.hapticEnabled) {
      HapticFeedback.selectionClick();
    }
  }

  void _onTouchStart() {
    _activeTouchCount++;
    _idleDimTimer?.cancel();
    _idleDimTimer = null;
    if (_isDimmed.value) {
      _isDimmed.value = false;
    }
  }

  void _onTouchEnd() {
    _activeTouchCount = math.max(0, _activeTouchCount - 1);
    if (_activeTouchCount == 0 && _settings.autoDimOnIdle && !_disposed) {
      _idleDimTimer?.cancel();
      _idleDimTimer = Timer(_idleDimDelay, () {
        if (!_disposed && _activeTouchCount == 0 && _settings.autoDimOnIdle) {
          _isDimmed.value = true;
        }
      });
    }
  }

  void _emitXInputPacket() {
    widget.onSendPacket(
      VirtualGamepadPacketBuilder.pack(
        buttons: _xinputButtons,
        lx: _lx,
        ly: _ly,
        rx: _rx,
        ry: _ry,
        lt: _lt,
        rt: _rt,
      ),
    );
  }

  void _pressBinding(VirtualControlBinding binding) {
    if (binding.isXInput) {
      if (binding.code == -1) {
        _ltRefCount++;
        if (_lt != 255) {
          _lt = 255;
          _emitXInputPacket();
        }
      } else if (binding.code == -2) {
        _rtRefCount++;
        if (_rt != 255) {
          _rt = 255;
          _emitXInputPacket();
        }
      } else if (binding.code > 0) {
        final next = (_xinputButtonRefCount[binding.code] ?? 0) + 1;
        _xinputButtonRefCount[binding.code] = next;
        final prevMask = _xinputButtons;
        _xinputButtons |= binding.code;
        if (_xinputButtons != prevMask) {
          _emitXInputPacket();
        }
      }
      return;
    }

    if (binding.isKey && binding.code > 0) {
      final prev = _directKeyRefCount[binding.code] ?? 0;
      _directKeyRefCount[binding.code] = prev + 1;
      if (prev == 0) {
        widget.onSendPacket(
          VirtualGamepadPacketBuilder.packDirectInput(
            VirtualGamepadPacketBuilder.directKindKey,
            binding.code,
            true,
          ),
        );
      }
      return;
    }

    if (binding.isMouse && binding.code >= 1 && binding.code <= 3) {
      final prev = _directMouseRefCount[binding.code] ?? 0;
      _directMouseRefCount[binding.code] = prev + 1;
      if (prev == 0) {
        widget.onSendPacket(
          VirtualGamepadPacketBuilder.packDirectInput(
            VirtualGamepadPacketBuilder.directKindMouse,
            binding.code,
            true,
          ),
        );
      }
    }
  }

  void _releaseBinding(VirtualControlBinding binding) {
    if (binding.isXInput) {
      if (binding.code == -1) {
        _ltRefCount = math.max(0, _ltRefCount - 1);
        if (_ltRefCount == 0 && _lt != 0) {
          _lt = 0;
          _emitXInputPacket();
        }
      } else if (binding.code == -2) {
        _rtRefCount = math.max(0, _rtRefCount - 1);
        if (_rtRefCount == 0 && _rt != 0) {
          _rt = 0;
          _emitXInputPacket();
        }
      } else if (binding.code > 0) {
        final next = math.max(0, (_xinputButtonRefCount[binding.code] ?? 0) - 1);
        if (next == 0) {
          _xinputButtonRefCount.remove(binding.code);
          final prevMask = _xinputButtons;
          _xinputButtons &= ~binding.code;
          if (_xinputButtons != prevMask) {
            _emitXInputPacket();
          }
        } else {
          _xinputButtonRefCount[binding.code] = next;
        }
      }
      return;
    }

    if (binding.isKey && binding.code > 0) {
      final prev = _directKeyRefCount[binding.code] ?? 0;
      if (prev <= 1) {
        _directKeyRefCount.remove(binding.code);
        if (prev == 1) {
          widget.onSendPacket(
            VirtualGamepadPacketBuilder.packDirectInput(
              VirtualGamepadPacketBuilder.directKindKey,
              binding.code,
              false,
            ),
          );
        }
      } else {
        _directKeyRefCount[binding.code] = prev - 1;
      }
      return;
    }

    if (binding.isMouse && binding.code >= 1 && binding.code <= 3) {
      final prev = _directMouseRefCount[binding.code] ?? 0;
      if (prev <= 1) {
        _directMouseRefCount.remove(binding.code);
        if (prev == 1) {
          widget.onSendPacket(
            VirtualGamepadPacketBuilder.packDirectInput(
              VirtualGamepadPacketBuilder.directKindMouse,
              binding.code,
              false,
            ),
          );
        }
      } else {
        _directMouseRefCount[binding.code] = prev - 1;
      }
    }
  }

  void _refreshButtonVisualMasks() {
    if (_disposed) return;
    int pressed = 0;
    for (final entry in _activeHoldPointers.values) {
      pressed |= (1 << entry.id.index);
    }
    for (final id in _toggledButtons.keys) {
      pressed |= (1 << id.index);
    }
    for (final entry in _activeTurboPointers.values) {
      if (entry.slot.isCurrentlyDown) {
        pressed |= (1 << entry.id.index);
      }
    }
    _pressedVisualMask.value = pressed;

    int toggled = 0;
    for (final id in _toggledButtons.keys) {
      toggled |= (1 << id.index);
    }
    _toggledVisualMask.value = toggled;
  }

  // ---------------- Button Handlers (Hold / Toggle / Turbo) ----------------

  void _onButtonDown(int pointerId, VirtualControlConfig cfg) {
    if (_disposed || !mounted) return;
    _onTouchStart();
    _triggerHaptic();

    switch (cfg.behavior) {
      case VirtualButtonBehavior.hold:
        _activeHoldPointers[pointerId] = (id: cfg.id, binding: cfg.binding);
        _pressBinding(cfg.binding);
        _refreshButtonVisualMasks();
        break;

      case VirtualButtonBehavior.toggle:
        final existing = _toggledButtons.remove(cfg.id);
        if (existing != null) {
          _releaseBinding(existing);
        } else {
          _toggledButtons[cfg.id] = cfg.binding;
          _pressBinding(cfg.binding);
        }
        _refreshButtonVisualMasks();
        break;

      case VirtualButtonBehavior.turbo:
        _pressBinding(cfg.binding);
        late final _TurboSlot slot;
        slot = _TurboSlot(
          binding: cfg.binding,
          isCurrentlyDown: true,
          timer: Timer.periodic(_turboHalfPeriod, (_) {
            if (_disposed) return;
            if (slot.isCurrentlyDown) {
              slot.isCurrentlyDown = false;
              _releaseBinding(slot.binding);
            } else {
              slot.isCurrentlyDown = true;
              _pressBinding(slot.binding);
            }
            _refreshButtonVisualMasks();
          }),
        );
        _activeTurboPointers[pointerId] = (id: cfg.id, slot: slot);
        _refreshButtonVisualMasks();
        break;
    }
  }

  void _onButtonUp(int pointerId) {
    if (_disposed || !mounted) return;
    _onTouchEnd();

    final held = _activeHoldPointers.remove(pointerId);
    if (held != null) {
      _releaseBinding(held.binding);
      _refreshButtonVisualMasks();
      return;
    }

    final turbo = _activeTurboPointers.remove(pointerId);
    if (turbo != null) {
      turbo.slot.timer.cancel();
      if (turbo.slot.isCurrentlyDown) {
        turbo.slot.isCurrentlyDown = false;
        _releaseBinding(turbo.slot.binding);
      }
      _refreshButtonVisualMasks();
    }
  }

  // ---------------- Left Stick (Fixed or Floating, Double-Tap LS<->RS, Hold Center L3/R3) ----------------

  double _centerHoldRadiusFor(double maxRadius) {
    return math.max(10.0, maxRadius * math.max(_settings.deadzone + 0.14, 0.28));
  }

  void _activateLeftCenterHold() {
    if (_disposed || _leftStickPointerId == null || _leftStickMovedOut) return;
    _leftDoubleTapWindowTimer?.cancel();
    _leftDoubleTapWindowTimer = null;
    _awaitingLeftSecondTap = false;
    _leftTapIsSecondTap = false;

    final binding = _leftStickAsRight.value
        ? const VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnR3, 'R3')
        : const VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnL3, 'L3');
    _leftCenterHoldBinding = binding;
    _pressBinding(binding);
    _leftStickCenterHold.value = true;
    if (_settings.hapticEnabled) {
      HapticFeedback.mediumImpact();
    }
  }

  void _onLeftStickDown(
    PointerDownEvent e,
    VirtualControlConfig cfg,
    double stickSize,
    double knobSize, {
    Offset? floatingCenterInStack,
  }) {
    if (_disposed || !mounted || _leftStickPointerId != null) return;
    _onTouchStart();
    _triggerHaptic();
    _leftStickPointerId = e.pointer;
    _leftStickMaxRadius = math.max(12.0, (stickSize - knobSize) / 2.0);
    _leftStickActive.value = true;

    if (floatingCenterInStack != null) {
      _floatingStickCenter.value = floatingCenterInStack;
      _leftStickOriginGlobal = e.position;
    } else {
      // Fixed stick center in global coordinates derived from localPosition
      final localCenter = Offset(stickSize / 2.0, stickSize / 2.0);
      _leftStickOriginGlobal = e.position - (e.localPosition - localCenter);
    }

    final distFromCenter = (e.position - _leftStickOriginGlobal).distance;
    final nearCenter = distFromCenter <= _centerHoldRadiusFor(_leftStickMaxRadius);
    _leftStickMovedOut = !nearCenter;

    _leftCenterHoldTimer?.cancel();
    _leftCenterHoldTimer = null;
    if (nearCenter) {
      if (_awaitingLeftSecondTap) {
        _leftDoubleTapWindowTimer?.cancel();
        _leftDoubleTapWindowTimer = null;
        _awaitingLeftSecondTap = false;
        _leftTapIsSecondTap = true;
      } else {
        _leftTapIsSecondTap = false;
      }
      _leftCenterHoldTimer = Timer(_centerHoldDuration, _activateLeftCenterHold);
    } else {
      _leftDoubleTapWindowTimer?.cancel();
      _leftDoubleTapWindowTimer = null;
      _awaitingLeftSecondTap = false;
      _leftTapIsSecondTap = false;
    }

    _updateLeftStickFromGlobal(e.position, cfg);
  }

  void _updateLeftStickFromGlobal(Offset globalPos, VirtualControlConfig cfg) {
    if (_disposed || !mounted) return;
    final delta = globalPos - _leftStickOriginGlobal;
    final dist = delta.distance;
    final deadzone = _settings.deadzone;

    if (dist > _centerHoldRadiusFor(_leftStickMaxRadius)) {
      _leftStickMovedOut = true;
      _leftCenterHoldTimer?.cancel();
      _leftCenterHoldTimer = null;
      _leftTapIsSecondTap = false;
    }

    double nextX = 0.0;
    double nextY = 0.0;
    if (dist > 0.001) {
      final clampedDist = math.min(dist, _leftStickMaxRadius);
      final normMag = clampedDist / _leftStickMaxRadius;
      if (normMag > deadzone) {
        final rescaled =
            ((normMag - deadzone) / (1.0 - deadzone)).clamp(0.0, 1.0);
        nextX = ((delta.dx / dist) * rescaled).clamp(-1.0, 1.0);
        // Invert screen Y so UP = +1.0 matching XInput
        nextY = ((-delta.dy / dist) * rescaled).clamp(-1.0, 1.0);
      }
    }

    _leftStickNorm.value = Offset(nextX, nextY);

    if (_leftStickAsRight.value) {
      if ((nextX - _rx).abs() >= 0.015 ||
          (nextY - _ry).abs() >= 0.015 ||
          (nextX == 0.0 && _rx != 0.0) ||
          (nextY == 0.0 && _ry != 0.0)) {
        _rx = nextX;
        _ry = nextY;
        _emitXInputPacket();
      }
      return;
    }

    if (cfg.binding.isKey) {
      _applyLeftStickAsDirectKeys(nextX, nextY, cfg.binding.code == 0x26);
    } else if ((nextX - _lx).abs() >= 0.015 ||
        (nextY - _ly).abs() >= 0.015 ||
        (nextX == 0.0 && _lx != 0.0) ||
        (nextY == 0.0 && _ly != 0.0)) {
      _lx = nextX;
      _ly = nextY;
      _emitXInputPacket();
    }
  }

  void _applyLeftStickAsDirectKeys(double x, double y, bool useArrows) {
    final upVk = useArrows ? 0x26 : 0x57; // Up / W
    final downVk = useArrows ? 0x28 : 0x53; // Down / S
    final leftVk = useArrows ? 0x25 : 0x41; // Left / A
    final rightVk = useArrows ? 0x27 : 0x44; // Right / D

    void updateDir(int vk, double positiveVal) {
      final held = _leftStickHeldKeyCodes.contains(vk);
      if (!held && positiveVal >= 0.30) {
        _leftStickHeldKeyCodes.add(vk);
        _pressBinding(VirtualControlBinding.key(vk, ''));
      } else if (held && positiveVal < 0.20) {
        _leftStickHeldKeyCodes.remove(vk);
        _releaseBinding(VirtualControlBinding.key(vk, ''));
      }
    }

    updateDir(upVk, y);
    updateDir(downVk, -y);
    updateDir(rightVk, x);
    updateDir(leftVk, -x);
  }

  void _onLeftStickUp(int pointerId) {
    if (_disposed || !mounted || pointerId != _leftStickPointerId) return;
    _leftStickPointerId = null;
    _onTouchEnd();

    _leftCenterHoldTimer?.cancel();
    _leftCenterHoldTimer = null;
    final hadCenterHold = _leftCenterHoldBinding != null;
    if (_leftCenterHoldBinding != null) {
      _releaseBinding(_leftCenterHoldBinding!);
      _leftCenterHoldBinding = null;
      _leftStickCenterHold.value = false;
    }

    _leftStickActive.value = false;
    _leftStickNorm.value = Offset.zero;
    _floatingStickCenter.value = null;

    if (_leftStickHeldKeyCodes.isNotEmpty) {
      for (final vk in _leftStickHeldKeyCodes.toList()) {
        _releaseBinding(VirtualControlBinding.key(vk, ''));
      }
      _leftStickHeldKeyCodes.clear();
    }

    if (_leftStickAsRight.value) {
      if (_rx != 0.0 || _ry != 0.0) {
        _rx = 0.0;
        _ry = 0.0;
        _emitXInputPacket();
      }
    } else if (_lx != 0.0 || _ly != 0.0) {
      _lx = 0.0;
      _ly = 0.0;
      _emitXInputPacket();
    }

    // Quick double-tap near center without dragging switches LS <-> RS
    if (!hadCenterHold && !_leftStickMovedOut) {
      if (_leftTapIsSecondTap) {
        _leftTapIsSecondTap = false;
        _awaitingLeftSecondTap = false;
        _leftDoubleTapWindowTimer?.cancel();
        _leftDoubleTapWindowTimer = null;
        _leftStickAsRight.value = !_leftStickAsRight.value;
        if (_settings.hapticEnabled) {
          HapticFeedback.mediumImpact();
        }
      } else {
        _awaitingLeftSecondTap = true;
        _leftDoubleTapWindowTimer?.cancel();
        _leftDoubleTapWindowTimer = Timer(_doubleTapWindow, () {
          _awaitingLeftSecondTap = false;
        });
      }
    } else {
      _leftTapIsSecondTap = false;
    }
  }

  // ---------------- Right Stick (with Hold Center = R3) ----------------

  void _activateRightCenterHold() {
    if (_disposed || _rightStickPointerId == null || _rightStickMovedOut) return;
    const binding = VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnR3, 'R3');
    _rightCenterHoldBinding = binding;
    _pressBinding(binding);
    _rightStickCenterHold.value = true;
    if (_settings.hapticEnabled) {
      HapticFeedback.mediumImpact();
    }
  }

  void _onRightStickDown(
    PointerDownEvent e,
    double stickSize,
    double knobSize,
  ) {
    if (_disposed || !mounted || _rightStickPointerId != null) return;
    _onTouchStart();
    _triggerHaptic();
    _rightStickPointerId = e.pointer;
    _rightStickMaxRadius = math.max(10.0, (stickSize - knobSize) / 2.0);
    final localCenter = Offset(stickSize / 2.0, stickSize / 2.0);
    _rightStickOriginGlobal = e.position - (e.localPosition - localCenter);
    _rightStickActive.value = true;

    final distFromCenter = (e.position - _rightStickOriginGlobal).distance;
    final nearCenter = distFromCenter <= _centerHoldRadiusFor(_rightStickMaxRadius);
    _rightStickMovedOut = !nearCenter;
    _rightCenterHoldTimer?.cancel();
    _rightCenterHoldTimer = null;
    if (nearCenter) {
      _rightCenterHoldTimer = Timer(_centerHoldDuration, _activateRightCenterHold);
    }

    _updateRightStickFromGlobal(e.position);
  }

  void _updateRightStickFromGlobal(Offset globalPos) {
    if (_disposed || !mounted) return;
    final delta = globalPos - _rightStickOriginGlobal;
    final dist = delta.distance;
    final deadzone = _settings.deadzone;

    if (dist > _centerHoldRadiusFor(_rightStickMaxRadius)) {
      _rightStickMovedOut = true;
      _rightCenterHoldTimer?.cancel();
      _rightCenterHoldTimer = null;
    }

    double nextX = 0.0;
    double nextY = 0.0;
    if (dist > 0.001) {
      final clampedDist = math.min(dist, _rightStickMaxRadius);
      final normMag = clampedDist / _rightStickMaxRadius;
      if (normMag > deadzone) {
        final rescaled =
            ((normMag - deadzone) / (1.0 - deadzone)).clamp(0.0, 1.0);
        nextX = ((delta.dx / dist) * rescaled).clamp(-1.0, 1.0);
        nextY = ((-delta.dy / dist) * rescaled).clamp(-1.0, 1.0);
      }
    }

    _rightStickNorm.value = Offset(nextX, nextY);
    if ((nextX - _rx).abs() >= 0.015 ||
        (nextY - _ry).abs() >= 0.015 ||
        (nextX == 0.0 && _rx != 0.0) ||
        (nextY == 0.0 && _ry != 0.0)) {
      _rx = nextX;
      _ry = nextY;
      _emitXInputPacket();
    }
  }

  void _onRightStickUp(int pointerId) {
    if (_disposed || !mounted || pointerId != _rightStickPointerId) return;
    _rightStickPointerId = null;
    _onTouchEnd();
    _rightCenterHoldTimer?.cancel();
    _rightCenterHoldTimer = null;
    if (_rightCenterHoldBinding != null) {
      _releaseBinding(_rightCenterHoldBinding!);
      _rightCenterHoldBinding = null;
      _rightStickCenterHold.value = false;
    }
    _rightStickActive.value = false;
    _rightStickNorm.value = Offset.zero;
    if (_rx != 0.0 || _ry != 0.0) {
      _rx = 0.0;
      _ry = 0.0;
      _emitXInputPacket();
    }
  }

  // ---------------- Slide Shoulders (Top-Left LB/LT & Top-Right RB/RT) ----------------

  void _onSlideShoulderDown({
    required PointerDownEvent event,
    required bool isLeft,
    required VirtualControlConfig primaryCfg,
  }) {
    if (_disposed || !mounted) return;
    if (isLeft && _leftSlidePointerId != null) return;
    if (!isLeft && _rightSlidePointerId != null) return;

    _onTouchStart();
    _triggerHaptic();
    if (isLeft) {
      _leftSlidePointerId = event.pointer;
      _leftSlideOriginGlobal = event.position;
      _leftSlideSwitched = false;
      _leftSlideActiveBinding = primaryCfg.binding;
      _pressBinding(primaryCfg.binding);
      _leftSlideShoulderState.value = 1;
    } else {
      _rightSlidePointerId = event.pointer;
      _rightSlideOriginGlobal = event.position;
      _rightSlideSwitched = false;
      _rightSlideActiveBinding = primaryCfg.binding;
      _pressBinding(primaryCfg.binding);
      _rightSlideShoulderState.value = 1;
    }
  }

  void _onSlideShoulderMove({
    required PointerMoveEvent event,
    required bool isLeft,
    required VirtualControlConfig primaryCfg,
    required VirtualControlConfig secondaryCfg,
  }) {
    if (_disposed || !mounted) return;
    if (isLeft) {
      if (event.pointer != _leftSlidePointerId) return;
      final delta = event.position - _leftSlideOriginGlobal;
      // Continuous & bidirectional: downward (+dy) or inward (+dx for top-left button)
      final slideExtent = math.max(delta.dy, delta.dx);
      if (!_leftSlideSwitched && slideExtent >= _slideShoulderThresholdPx) {
        _leftSlideSwitched = true;
        if (_leftSlideActiveBinding != null) {
          _releaseBinding(_leftSlideActiveBinding!);
        }
        _leftSlideActiveBinding = secondaryCfg.binding;
        _pressBinding(secondaryCfg.binding);
        _leftSlideShoulderState.value = 2;
        if (_settings.hapticEnabled) {
          HapticFeedback.lightImpact();
        }
      } else if (_leftSlideSwitched &&
          slideExtent <= _slideShoulderReturnThresholdPx) {
        _leftSlideSwitched = false;
        if (_leftSlideActiveBinding != null) {
          _releaseBinding(_leftSlideActiveBinding!);
        }
        _leftSlideActiveBinding = primaryCfg.binding;
        _pressBinding(primaryCfg.binding);
        _leftSlideShoulderState.value = 1;
        if (_settings.hapticEnabled) {
          HapticFeedback.selectionClick();
        }
      }
    } else {
      if (event.pointer != _rightSlidePointerId) return;
      final delta = event.position - _rightSlideOriginGlobal;
      // Continuous & bidirectional: downward (+dy) or inward (-dx for top-right button)
      final slideExtent = math.max(delta.dy, -delta.dx);
      if (!_rightSlideSwitched && slideExtent >= _slideShoulderThresholdPx) {
        _rightSlideSwitched = true;
        if (_rightSlideActiveBinding != null) {
          _releaseBinding(_rightSlideActiveBinding!);
        }
        _rightSlideActiveBinding = secondaryCfg.binding;
        _pressBinding(secondaryCfg.binding);
        _rightSlideShoulderState.value = 2;
        if (_settings.hapticEnabled) {
          HapticFeedback.lightImpact();
        }
      } else if (_rightSlideSwitched &&
          slideExtent <= _slideShoulderReturnThresholdPx) {
        _rightSlideSwitched = false;
        if (_rightSlideActiveBinding != null) {
          _releaseBinding(_rightSlideActiveBinding!);
        }
        _rightSlideActiveBinding = primaryCfg.binding;
        _pressBinding(primaryCfg.binding);
        _rightSlideShoulderState.value = 1;
        if (_settings.hapticEnabled) {
          HapticFeedback.selectionClick();
        }
      }
    }
  }

  void _onSlideShoulderUp({required int pointerId, required bool isLeft}) {
    if (_disposed || !mounted) return;
    if (isLeft) {
      if (pointerId != _leftSlidePointerId) return;
      _leftSlidePointerId = null;
      _leftSlideSwitched = false;
      _onTouchEnd();
      if (_leftSlideActiveBinding != null) {
        _releaseBinding(_leftSlideActiveBinding!);
        _leftSlideActiveBinding = null;
      }
      _leftSlideShoulderState.value = 0;
    } else {
      if (pointerId != _rightSlidePointerId) return;
      _rightSlidePointerId = null;
      _rightSlideSwitched = false;
      _onTouchEnd();
      if (_rightSlideActiveBinding != null) {
        _releaseBinding(_rightSlideActiveBinding!);
        _rightSlideActiveBinding = null;
      }
      _rightSlideShoulderState.value = 0;
    }
  }

  // ---------------- Right-Side Camera Touch-Look Zone ----------------

  void _onCameraDown(PointerDownEvent e) {
    if (_disposed || !mounted || _cameraPointerId != null) return;
    _onTouchStart();
    _cameraPointerId = e.pointer;
    _cameraLastGlobal = e.position;
    _cameraOriginGlobal = e.position;
    _cameraSubPixelX = 0.0;
    _cameraSubPixelY = 0.0;
  }

  void _onCameraMove(PointerMoveEvent e) {
    if (_disposed || !mounted || e.pointer != _cameraPointerId) return;
    final sens = _settings.cameraSensitivity;

    if (_settings.cameraLookUsesMouse) {
      final delta = e.position - _cameraLastGlobal;
      _cameraLastGlobal = e.position;
      _cameraSubPixelX += delta.dx * sens * 1.45;
      _cameraSubPixelY += delta.dy * sens * 1.45;
      final mdx = _cameraSubPixelX.truncate();
      final mdy = _cameraSubPixelY.truncate();
      if (mdx != 0 || mdy != 0) {
        _cameraSubPixelX -= mdx;
        _cameraSubPixelY -= mdy;
        widget.onSendPacket(
          VirtualGamepadPacketBuilder.packMouseDelta(mdx, mdy),
        );
      }
    } else {
      final offset = e.position - _cameraOriginGlobal;
      const double fullDeflectPx = 72.0;
      final nextX = ((offset.dx / fullDeflectPx) * sens).clamp(-1.0, 1.0);
      final nextY = ((-offset.dy / fullDeflectPx) * sens).clamp(-1.0, 1.0);
      if ((nextX - _rx).abs() >= 0.02 || (nextY - _ry).abs() >= 0.02) {
        _rx = nextX;
        _ry = nextY;
        _emitXInputPacket();
      }
    }
  }

  void _onCameraUp(int pointerId) {
    if (_disposed || !mounted || pointerId != _cameraPointerId) return;
    _cameraPointerId = null;
    _onTouchEnd();
    _cameraSubPixelX = 0.0;
    _cameraSubPixelY = 0.0;
    if (!_settings.cameraLookUsesMouse && (_rx != 0.0 || _ry != 0.0)) {
      _rx = 0.0;
      _ry = 0.0;
      _emitXInputPacket();
    }
  }

  // ---------------- Standalone D-Pad ----------------

  List<VirtualControlBinding> _dpadBindingsFor(VirtualControlConfig cfg) {
    if (cfg.binding.isKey) {
      return const [
        VirtualControlBinding.key(0x26, '↑'),
        VirtualControlBinding.key(0x27, '→'),
        VirtualControlBinding.key(0x28, '↓'),
        VirtualControlBinding.key(0x25, '←'),
      ];
    }
    return const [
      VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnDpadUp, '↑'),
      VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnDpadRight, '→'),
      VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnDpadDown, '↓'),
      VirtualControlBinding.xinput(VirtualGamepadPacketBuilder.btnDpadLeft, '←'),
    ];
  }

  void _updateDpadFromLocal(Offset localPos, double size, VirtualControlConfig cfg) {
    if (_disposed || !mounted) return;
    final center = Offset(size / 2.0, size / 2.0);
    final delta = localPos - center;
    int nextMask = 0;
    final dead = size * 0.14;
    if (delta.distance >= dead) {
      if (delta.dy < -dead) nextMask |= 1; // Up
      if (delta.dx > dead) nextMask |= 2; // Right
      if (delta.dy > dead) nextMask |= 4; // Down
      if (delta.dx < -dead) nextMask |= 8; // Left
    }
    if (nextMask == _dpadHeldMask) return;

    final bindings = _dpadBindingsFor(cfg);
    final prev = _dpadHeldMask;
    _dpadHeldMask = nextMask;
    _dpadVisualMask.value = nextMask;

    for (int i = 0; i < 4; i++) {
      final bit = 1 << i;
      final wasOn = (prev & bit) != 0;
      final isOn = (nextMask & bit) != 0;
      if (!wasOn && isOn) {
        _pressBinding(bindings[i]);
      } else if (wasOn && !isOn) {
        _releaseBinding(bindings[i]);
      }
    }
  }

  void _releaseDpad(int pointerId, VirtualControlConfig cfg) {
    if (_disposed || !mounted || pointerId != _dpadPointerId) return;
    _dpadPointerId = null;
    _onTouchEnd();
    if (_dpadHeldMask != 0) {
      final bindings = _dpadBindingsFor(cfg);
      for (int i = 0; i < 4; i++) {
        if ((_dpadHeldMask & (1 << i)) != 0) {
          _releaseBinding(bindings[i]);
        }
      }
      _dpadHeldMask = 0;
      _dpadVisualMask.value = 0;
    }
  }

  // ---------------- Center Hold-and-Drag Radial D-Pad ----------------

  void _onRadialDown(PointerDownEvent e, VirtualControlConfig cfg) {
    if (_disposed || !mounted || _radialPointerId != null) return;
    _onTouchStart();
    _triggerHaptic();
    _radialPointerId = e.pointer;
    _radialOriginGlobal = e.position;
    _radialHeldDir = -1;
    _radialHeldBinding = null;
    _radialState.value = const _RadialDpadState(active: true, directionIndex: -1);
  }

  void _onRadialMove(PointerMoveEvent e, VirtualControlConfig cfg) {
    if (_disposed || !mounted || e.pointer != _radialPointerId) return;
    final delta = e.position - _radialOriginGlobal;
    final dist = delta.distance;

    int nextDir = _radialHeldDir;
    if (dist < 10.0) {
      nextDir = -1;
    } else if (dist >= 14.0) {
      if (delta.dx.abs() >= delta.dy.abs()) {
        nextDir = delta.dx >= 0 ? 1 : 3; // 1=Right, 3=Left
      } else {
        nextDir = delta.dy <= 0 ? 0 : 2; // 0=Up, 2=Down
      }
    }

    if (nextDir == _radialHeldDir) return;

    if (_radialHeldBinding != null) {
      _releaseBinding(_radialHeldBinding!);
      _radialHeldBinding = null;
    }

    _radialHeldDir = nextDir;
    if (nextDir >= 0) {
      final dirs = cfg.effectiveRadialBindings;
      final binding = dirs[nextDir];
      _radialHeldBinding = binding;
      _pressBinding(binding);
      _triggerHaptic();
    }

    _radialState.value = _RadialDpadState(
      active: true,
      directionIndex: nextDir,
    );
  }

  void _onRadialUp(int pointerId) {
    if (_disposed || !mounted || pointerId != _radialPointerId) return;
    _radialPointerId = null;
    _onTouchEnd();
    if (_radialHeldBinding != null) {
      _releaseBinding(_radialHeldBinding!);
      _radialHeldBinding = null;
    }
    _radialHeldDir = -1;
    _radialState.value = _RadialDpadState.idle;
  }

  // ---------------- Coordinate Helper ----------------

  Offset _centerOf(VirtualControlConfig cfg) {
    final v = widget.safeVideoRect;
    return Offset(
      v.left + cfg.normX * v.width,
      v.top + cfg.normY * v.height,
    );
  }

  bool _isVisible(VirtualControlConfig cfg) =>
      widget.forceFullDefaultMode ? true : cfg.visible;

  Rect _cameraZoneRect(VirtualControlConfig cfg, Rect video) {
    final w = (video.width * 0.50 * cfg.scale)
        .clamp(video.width * 0.25, video.width * 0.65);
    final h = (video.height * 0.72 * cfg.scale)
        .clamp(video.height * 0.35, video.height * 0.92);
    final center = _centerOf(cfg);
    final left = (center.dx - w / 2.0).clamp(video.left, video.right - w);
    final top = (center.dy - h / 2.0).clamp(video.top, video.bottom - h);
    return Rect.fromLTWH(left, top, w, h);
  }

  @override
  Widget build(BuildContext context) {
    if (_isAutoHidden) {
      return const SizedBox.shrink(key: ValueKey('virtual_gamepad_auto_hidden'));
    }

    final preset = _activePreset;
    final settings = preset.settings;
    final video = widget.safeVideoRect;
    final accent = widget.accent;
    final globalAlpha = settings.globalOpacity;
    final isSlideShoulder =
        !widget.forceFullDefaultMode && settings.isSlideShoulderMode;

    final leftStickCfg = preset.control(VirtualControlId.leftStick);
    final rightStickCfg = preset.control(VirtualControlId.rightStick);
    final cameraZoneCfg = preset.control(VirtualControlId.cameraZone);
    final dpadCfg = preset.control(VirtualControlId.dpad);
    final radialCfg = preset.control(VirtualControlId.centerRadialDpad);

    final leftStickSize = _baseStickSize * leftStickCfg.scale;
    final leftKnobSize = _baseKnobSize * leftStickCfg.scale;
    final camRect = _cameraZoneRect(cameraZoneCfg, video);

    return RepaintBoundary(
      key: const ValueKey('virtual_gamepad_overlay'),
      child: ValueListenableBuilder<bool>(
        valueListenable: _isDimmed,
        builder: (_, dimmed, child) {
          return AnimatedOpacity(
            opacity: dimmed ? 0.36 : 1.0,
            duration: const Duration(milliseconds: 220),
            child: child,
          );
        },
        child: Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            // 1. Floating Left Stick Touch Catcher (underneath left buttons!)
            if (_isVisible(leftStickCfg) && settings.floatingLeftStick)
              Positioned(
                left: video.left,
                top: video.top + video.height * 0.24,
                width: video.width * 0.43,
                height: video.height * 0.76,
                child: Listener(
                  key: const ValueKey('vpad_floating_left_zone'),
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (e) {
                    final zoneOrigin = Offset(
                      video.left,
                      video.top + video.height * 0.24,
                    );
                    final rawCenter = zoneOrigin + e.localPosition;
                    final half = leftStickSize / 2.0;
                    final clamped = Offset(
                      rawCenter.dx.clamp(video.left + half, video.left + video.width * 0.45),
                      rawCenter.dy.clamp(video.top + half, video.bottom - half),
                    );
                    _onLeftStickDown(
                      e,
                      leftStickCfg,
                      leftStickSize,
                      leftKnobSize,
                      floatingCenterInStack: clamped,
                    );
                  },
                  onPointerMove: (e) {
                    if (e.pointer == _leftStickPointerId) {
                      _updateLeftStickFromGlobal(e.position, leftStickCfg);
                    }
                  },
                  onPointerUp: (e) => _onLeftStickUp(e.pointer),
                  onPointerCancel: (e) => _onLeftStickUp(e.pointer),
                  child: const SizedBox.expand(),
                ),
              ),

            // 2. Right-Side Camera Touch-Look Zone (honors Editor position & scale, underneath right buttons!)
            if (settings.rightCameraLookEnabled && _isVisible(cameraZoneCfg))
              Positioned(
                left: camRect.left,
                top: camRect.top,
                width: camRect.width,
                height: camRect.height,
                child: Listener(
                  key: const ValueKey('vpad_camera_zone'),
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: _onCameraDown,
                  onPointerMove: _onCameraMove,
                  onPointerUp: (e) => _onCameraUp(e.pointer),
                  onPointerCancel: (e) => _onCameraUp(e.pointer),
                  child: const SizedBox.expand(),
                ),
              ),

            // 3. Left Analog Stick (Fixed or Floating visual, double-tap LS<->RS, center-hold L3/R3)
            if (_isVisible(leftStickCfg))
              _buildLeftStickWidget(
                cfg: leftStickCfg,
                stickSize: leftStickSize,
                knobSize: leftKnobSize,
                accent: accent,
                alpha: (leftStickCfg.opacity * globalAlpha).clamp(0.10, 1.0),
              ),

            // 4. Optional Right Analog Stick (center-hold R3)
            if (_isVisible(rightStickCfg))
              _buildRightStickWidget(
                cfg: rightStickCfg,
                accent: accent,
                alpha: (rightStickCfg.opacity * globalAlpha).clamp(0.10, 1.0),
              ),

            // 5. Optional Standalone D-Pad
            if (_isVisible(dpadCfg))
              _buildDpadWidget(
                cfg: dpadCfg,
                accent: accent,
                alpha: (dpadCfg.opacity * globalAlpha).clamp(0.10, 1.0),
              ),

            // 6. Shoulder & Trigger Buttons: either Slide (2 compact LB/LT & RB/RT) or Biasa (4 separate)
            if (isSlideShoulder) ...[
              if (_isVisible(preset.control(VirtualControlId.btnLb)) ||
                  _isVisible(preset.control(VirtualControlId.btnLt)))
                _buildSlideShoulderButton(
                  isLeft: true,
                  primaryCfg: preset.control(VirtualControlId.btnLb),
                  secondaryCfg: preset.control(VirtualControlId.btnLt),
                  accent: accent,
                  alpha: (preset.control(VirtualControlId.btnLb).opacity * globalAlpha)
                      .clamp(0.10, 1.0),
                ),
              if (_isVisible(preset.control(VirtualControlId.btnRb)) ||
                  _isVisible(preset.control(VirtualControlId.btnRt)))
                _buildSlideShoulderButton(
                  isLeft: false,
                  primaryCfg: preset.control(VirtualControlId.btnRb),
                  secondaryCfg: preset.control(VirtualControlId.btnRt),
                  accent: accent,
                  alpha: (preset.control(VirtualControlId.btnRb).opacity * globalAlpha)
                      .clamp(0.10, 1.0),
                ),
            ] else ...[
              for (final id in const [
                VirtualControlId.btnLt,
                VirtualControlId.btnLb,
                VirtualControlId.btnRb,
                VirtualControlId.btnRt,
              ])
                if (_isVisible(preset.control(id)))
                  _buildPillButton(
                    cfg: preset.control(id),
                    width: _baseShoulderW,
                    height: _baseShoulderH,
                    accent: accent,
                    alpha: (preset.control(id).opacity * globalAlpha).clamp(0.10, 1.0),
                  ),
            ],

            // 7. Utility Buttons: Select, Start
            for (final id in const [
              VirtualControlId.btnSelect,
              VirtualControlId.btnStart,
            ])
              if (_isVisible(preset.control(id)))
                _buildPillButton(
                  cfg: preset.control(id),
                  width: _baseUtilW,
                  height: _baseUtilH,
                  accent: accent,
                  alpha: (preset.control(id).opacity * globalAlpha).clamp(0.10, 1.0),
                  fontSize: 9.5,
                ),

            // 8. Thumbstick Click Buttons: L3, R3
            for (final id in const [
              VirtualControlId.btnL3,
              VirtualControlId.btnR3,
            ])
              if (_isVisible(preset.control(id)))
                _buildCircleButton(
                  cfg: preset.control(id),
                  baseSize: _baseThumbBtnSize,
                  accent: accent,
                  alpha: (preset.control(id).opacity * globalAlpha).clamp(0.10, 1.0),
                  primaryTextOverride: id == VirtualControlId.btnL3 ? 'L3' : 'R3',
                ),

            // 9. Diamond Face Buttons: Y, X, B, A
            if (_isVisible(preset.control(VirtualControlId.btnY)))
              _buildCircleButton(
                cfg: preset.control(VirtualControlId.btnY),
                baseSize: _baseFaceBtnSize,
                accent: const Color(0xFFF59E0B),
                alpha: (preset.control(VirtualControlId.btnY).opacity * globalAlpha)
                    .clamp(0.10, 1.0),
                primaryTextOverride: 'Y',
              ),
            if (_isVisible(preset.control(VirtualControlId.btnX)))
              _buildCircleButton(
                cfg: preset.control(VirtualControlId.btnX),
                baseSize: _baseFaceBtnSize,
                accent: const Color(0xFF38BDF8),
                alpha: (preset.control(VirtualControlId.btnX).opacity * globalAlpha)
                    .clamp(0.10, 1.0),
                primaryTextOverride: 'X',
              ),
            if (_isVisible(preset.control(VirtualControlId.btnB)))
              _buildCircleButton(
                cfg: preset.control(VirtualControlId.btnB),
                baseSize: _baseFaceBtnSize,
                accent: const Color(0xFFF87171),
                alpha: (preset.control(VirtualControlId.btnB).opacity * globalAlpha)
                    .clamp(0.10, 1.0),
                primaryTextOverride: 'B',
              ),
            if (_isVisible(preset.control(VirtualControlId.btnA)))
              _buildCircleButton(
                cfg: preset.control(VirtualControlId.btnA),
                baseSize: _baseFaceBtnSize,
                accent: accent,
                alpha: (preset.control(VirtualControlId.btnA).opacity * globalAlpha)
                    .clamp(0.10, 1.0),
                primaryTextOverride: 'A',
              ),

            // 10. Center Hold-and-Drag Radial D-Pad (right at center of Y/X/B/A diamond!)
            if (_isVisible(radialCfg))
              _buildCenterRadialDpad(
                cfg: radialCfg,
                accent: accent,
                alpha: (radialCfg.opacity * globalAlpha).clamp(0.10, 1.0),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildLeftStickWidget({
    required VirtualControlConfig cfg,
    required double stickSize,
    required double knobSize,
    required Color accent,
    required double alpha,
  }) {
    final homeCenter = _centerOf(cfg);
    final maxKnobOffset = math.max(10.0, (stickSize - knobSize) / 2.0);
    final label = cfg.displayLabel;

    return ValueListenableBuilder<Offset?>(
      valueListenable: _floatingStickCenter,
      builder: (_, floatingCenter, __) {
        final center = floatingCenter ?? homeCenter;
        return Positioned(
          left: center.dx - stickSize / 2.0,
          top: center.dy - stickSize / 2.0,
          width: stickSize,
          height: stickSize,
          child: RepaintBoundary(
            child: Opacity(
              opacity: alpha,
              child: Listener(
                key: const ValueKey('vpad_left_stick'),
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) =>
                    _onLeftStickDown(e, cfg, stickSize, knobSize),
                onPointerMove: (e) {
                  if (e.pointer == _leftStickPointerId) {
                    _updateLeftStickFromGlobal(e.position, cfg);
                  }
                },
                onPointerUp: (e) => _onLeftStickUp(e.pointer),
                onPointerCancel: (e) => _onLeftStickUp(e.pointer),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _leftStickAsRight,
                  builder: (_, asRight, __) {
                    final stickAccent = asRight ? _rsAccentColor : accent;
                    return ValueListenableBuilder<bool>(
                      valueListenable: _leftStickActive,
                      builder: (_, active, __) {
                        return DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: asRight
                                ? _rsAccentColor.withValues(alpha: 0.14)
                                : const Color.fromRGBO(14, 18, 28, 0.34),
                            border: Border.all(
                              color: active
                                  ? stickAccent.withValues(alpha: 0.80)
                                  : (asRight
                                      ? _rsAccentColor.withValues(alpha: 0.62)
                                      : Colors.white.withValues(alpha: 0.22)),
                              width: asRight ? 1.4 : 1.2,
                            ),
                          ),
                          child: Stack(
                            children: [
                              Center(
                                child: Container(
                                  width: stickSize * 0.44,
                                  height: stickSize * 0.44,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withValues(alpha: 0.08),
                                      width: 1,
                                    ),
                                  ),
                                ),
                              ),
                              ValueListenableBuilder<Offset>(
                                valueListenable: _leftStickNorm,
                                builder: (_, norm, __) {
                                  return ValueListenableBuilder<bool>(
                                    valueListenable: _leftStickCenterHold,
                                    builder: (_, centerHeld, __) {
                                      final badgeLabel = centerHeld
                                          ? (asRight ? 'R3' : 'L3')
                                          : (asRight ? 'RS' : label);
                                      return Positioned(
                                        left: (stickSize - knobSize) / 2.0 +
                                            norm.dx * maxKnobOffset,
                                        top: (stickSize - knobSize) / 2.0 -
                                            norm.dy * maxKnobOffset,
                                        width: knobSize,
                                        height: knobSize,
                                        child: AnimatedScale(
                                          scale: centerHeld ? 1.12 : 1.0,
                                          duration: const Duration(milliseconds: 140),
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: centerHeld
                                                  ? stickAccent.withValues(alpha: 0.72)
                                                  : (active
                                                      ? stickAccent.withValues(alpha: 0.48)
                                                      : (asRight
                                                          ? _rsAccentColor.withValues(alpha: 0.34)
                                                          : const Color.fromRGBO(241, 245, 249, 0.24))),
                                              border: Border.all(
                                                color: centerHeld
                                                    ? Colors.white.withValues(alpha: 0.96)
                                                    : (active || asRight
                                                        ? stickAccent.withValues(alpha: 0.92)
                                                        : Colors.white.withValues(alpha: 0.38)),
                                                width: centerHeld ? 1.8 : 1.2,
                                              ),
                                            ),
                                            child: Center(
                                              child: Text(
                                                badgeLabel,
                                                key: const ValueKey('vpad_left_stick_mode_badge'),
                                                maxLines: 1,
                                                overflow: TextOverflow.clip,
                                                style: TextStyle(
                                                  color: Colors.white.withValues(
                                                    alpha: centerHeld || asRight ? 1.0 : 0.86,
                                                  ),
                                                  fontSize: asRight || centerHeld ? 10.5 : 9.5,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  );
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildRightStickWidget({
    required VirtualControlConfig cfg,
    required Color accent,
    required double alpha,
  }) {
    final stickSize = _baseRightStickSize * cfg.scale;
    final knobSize = _baseRightKnobSize * cfg.scale;
    final maxKnobOffset = math.max(8.0, (stickSize - knobSize) / 2.0);
    final center = _centerOf(cfg);

    return Positioned(
      left: center.dx - stickSize / 2.0,
      top: center.dy - stickSize / 2.0,
      width: stickSize,
      height: stickSize,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Listener(
            key: const ValueKey('vpad_right_stick'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _onRightStickDown(e, stickSize, knobSize),
            onPointerMove: (e) {
              if (e.pointer == _rightStickPointerId) {
                _updateRightStickFromGlobal(e.position);
              }
            },
            onPointerUp: (e) => _onRightStickUp(e.pointer),
            onPointerCancel: (e) => _onRightStickUp(e.pointer),
            child: ValueListenableBuilder<bool>(
              valueListenable: _rightStickActive,
              builder: (_, active, __) {
                return DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color.fromRGBO(14, 18, 28, 0.34),
                    border: Border.all(
                      color: active
                          ? accent.withValues(alpha: 0.72)
                          : Colors.white.withValues(alpha: 0.22),
                      width: 1.2,
                    ),
                  ),
                  child: Stack(
                    children: [
                      ValueListenableBuilder<Offset>(
                        valueListenable: _rightStickNorm,
                        builder: (_, norm, __) {
                          return ValueListenableBuilder<bool>(
                            valueListenable: _rightStickCenterHold,
                            builder: (_, centerHeld, __) {
                              return Positioned(
                                left: (stickSize - knobSize) / 2.0 +
                                    norm.dx * maxKnobOffset,
                                top: (stickSize - knobSize) / 2.0 -
                                    norm.dy * maxKnobOffset,
                                width: knobSize,
                                height: knobSize,
                                child: AnimatedScale(
                                  scale: centerHeld ? 1.12 : 1.0,
                                  duration: const Duration(milliseconds: 140),
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: centerHeld
                                          ? accent.withValues(alpha: 0.72)
                                          : (active
                                              ? accent.withValues(alpha: 0.46)
                                              : const Color.fromRGBO(241, 245, 249, 0.24)),
                                      border: Border.all(
                                        color: centerHeld
                                            ? Colors.white.withValues(alpha: 0.96)
                                            : (active
                                                ? accent.withValues(alpha: 0.90)
                                                : Colors.white.withValues(alpha: 0.38)),
                                        width: centerHeld ? 1.8 : 1.2,
                                      ),
                                    ),
                                    child: Center(
                                      child: Text(
                                        centerHeld ? 'R3' : cfg.displayLabel,
                                        style: TextStyle(
                                          color: Colors.white.withValues(
                                            alpha: centerHeld ? 1.0 : 0.84,
                                          ),
                                          fontSize: centerHeld ? 10.5 : 9.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          );
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDpadWidget({
    required VirtualControlConfig cfg,
    required Color accent,
    required double alpha,
  }) {
    final size = _baseDpadSize * cfg.scale;
    final center = _centerOf(cfg);
    final armW = size * 0.32;

    return Positioned(
      left: center.dx - size / 2.0,
      top: center.dy - size / 2.0,
      width: size,
      height: size,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Listener(
            key: const ValueKey('vpad_dpad'),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) {
              if (_dpadPointerId != null) return;
              _onTouchStart();
              _triggerHaptic();
              _dpadPointerId = e.pointer;
              _updateDpadFromLocal(e.localPosition, size, cfg);
            },
            onPointerMove: (e) {
              if (e.pointer == _dpadPointerId) {
                _updateDpadFromLocal(e.localPosition, size, cfg);
              }
            },
            onPointerUp: (e) => _releaseDpad(e.pointer, cfg),
            onPointerCancel: (e) => _releaseDpad(e.pointer, cfg),
            child: ValueListenableBuilder<int>(
              valueListenable: _dpadVisualMask,
              builder: (_, mask, __) {
                Widget arm(Alignment align, double w, double h, int bit, IconData icon) {
                  final pressed = (mask & bit) != 0;
                  return Align(
                    alignment: align,
                    child: Container(
                      width: w,
                      height: h,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(7),
                        color: pressed
                            ? accent.withValues(alpha: 0.44)
                            : const Color.fromRGBO(14, 18, 28, 0.36),
                        border: Border.all(
                          color: pressed
                              ? accent.withValues(alpha: 0.88)
                              : Colors.white.withValues(alpha: 0.22),
                          width: 1.0,
                        ),
                      ),
                      child: Icon(
                        icon,
                        size: math.max(12.0, size * 0.16),
                        color: Colors.white.withValues(alpha: pressed ? 1.0 : 0.72),
                      ),
                    ),
                  );
                }

                return Stack(
                  children: [
                    arm(Alignment.topCenter, armW, size * 0.36, 1, Icons.keyboard_arrow_up),
                    arm(Alignment.centerRight, size * 0.36, armW, 2, Icons.keyboard_arrow_right),
                    arm(Alignment.bottomCenter, armW, size * 0.36, 4, Icons.keyboard_arrow_down),
                    arm(Alignment.centerLeft, size * 0.36, armW, 8, Icons.keyboard_arrow_left),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCenterRadialDpad({
    required VirtualControlConfig cfg,
    required Color accent,
    required double alpha,
  }) {
    final center = _centerOf(cfg);
    final dotSize = _baseRadialDotSize * cfg.scale;
    const double ringSize = 132.0;
    final dirs = cfg.effectiveRadialBindings;

    return Positioned(
      left: center.dx - ringSize / 2.0,
      top: center.dy - ringSize / 2.0,
      width: ringSize,
      height: ringSize,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              // Expanded 4-way dark glass radial ring while held
              ValueListenableBuilder<_RadialDpadState>(
                valueListenable: _radialState,
                builder: (_, st, __) {
                  if (!st.active) return const SizedBox.shrink();
                  Widget radialChip(Alignment align, int idx, String text) {
                    final selected = st.directionIndex == idx;
                    return Align(
                      alignment: align,
                      child: Container(
                        width: 34,
                        height: 34,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: selected
                              ? accent.withValues(alpha: 0.72)
                              : const Color.fromRGBO(16, 19, 26, 0.86),
                          border: Border.all(
                            color: selected
                                ? Colors.white.withValues(alpha: 0.92)
                                : Colors.white.withValues(alpha: 0.24),
                            width: selected ? 1.4 : 1.0,
                          ),
                        ),
                        child: Text(
                          text,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: selected ? 1.0 : 0.84),
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    );
                  }

                  return IgnorePointer(
                    key: const ValueKey('vpad_radial_dpad_ring'),
                    child: Container(
                      width: ringSize,
                      height: ringSize,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color.fromRGBO(14, 18, 28, 0.56),
                        border: Border.all(
                          color: accent.withValues(alpha: 0.52),
                          width: 1.2,
                        ),
                      ),
                      padding: const EdgeInsets.all(6),
                      child: Stack(
                        children: [
                          radialChip(Alignment.topCenter, 0, dirs[0].label),
                          radialChip(Alignment.centerRight, 1, dirs[1].label),
                          radialChip(Alignment.bottomCenter, 2, dirs[2].label),
                          radialChip(Alignment.centerLeft, 3, dirs[3].label),
                        ],
                      ),
                    ),
                  );
                },
              ),

              // Center mini dot touch target
              SizedBox(
                width: dotSize,
                height: dotSize,
                child: Listener(
                  key: const ValueKey('vpad_center_radial_dpad'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) => _onRadialDown(e, cfg),
                  onPointerMove: (e) => _onRadialMove(e, cfg),
                  onPointerUp: (e) => _onRadialUp(e.pointer),
                  onPointerCancel: (e) => _onRadialUp(e.pointer),
                  child: ValueListenableBuilder<_RadialDpadState>(
                    valueListenable: _radialState,
                    builder: (_, st, __) {
                      return DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: st.active
                              ? accent.withValues(alpha: 0.58)
                              : const Color.fromRGBO(16, 19, 26, 0.62),
                          border: Border.all(
                            color: st.active
                                ? accent.withValues(alpha: 0.95)
                                : Colors.white.withValues(alpha: 0.36),
                            width: 1.15,
                          ),
                        ),
                        child: Center(
                          child: Icon(
                            Icons.control_camera_rounded,
                            size: math.max(12.0, dotSize * 0.54),
                            color: Colors.white.withValues(alpha: st.active ? 1.0 : 0.78),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCircleButton({
    required VirtualControlConfig cfg,
    required double baseSize,
    required Color accent,
    required double alpha,
    String? primaryTextOverride,
  }) {
    final size = baseSize * cfg.scale;
    final center = _centerOf(cfg);
    final bit = 1 << cfg.id.index;

    // Show clean primary + sub-label when custom label differs from primary (e.g. 'A' + 'Space')
    final primaryText = cfg.binding.isXInput && primaryTextOverride != null
        ? primaryTextOverride
        : cfg.displayLabel;
    final subLabel = (cfg.binding.isXInput &&
            primaryTextOverride != null &&
            cfg.customLabel != null &&
            cfg.customLabel!.trim().isNotEmpty &&
            cfg.customLabel!.trim() != primaryTextOverride)
        ? cfg.customLabel!.trim()
        : null;

    return Positioned(
      left: center.dx - size / 2.0,
      top: center.dy - size / 2.0,
      width: size,
      height: size,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Listener(
            key: ValueKey(cfg.id.widgetKeyName),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _onButtonDown(e.pointer, cfg),
            onPointerUp: (e) => _onButtonUp(e.pointer),
            onPointerCancel: (e) => _onButtonUp(e.pointer),
            child: ValueListenableBuilder<int>(
              valueListenable: _pressedVisualMask,
              builder: (_, pressedMask, __) {
                final pressed = (pressedMask & bit) != 0;
                return ValueListenableBuilder<int>(
                  valueListenable: _toggledVisualMask,
                  builder: (_, toggledMask, __) {
                    final latched = (toggledMask & bit) != 0;
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: pressed || latched
                            ? accent.withValues(alpha: 0.44)
                            : const Color.fromRGBO(14, 18, 28, 0.36),
                        border: Border.all(
                          color: latched
                              ? Colors.white.withValues(alpha: 0.92)
                              : (pressed
                                  ? accent.withValues(alpha: 0.90)
                                  : Colors.white.withValues(alpha: 0.24)),
                          width: latched ? 1.6 : 1.15,
                        ),
                      ),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  primaryText,
                                  maxLines: 1,
                                  overflow: TextOverflow.clip,
                                  style: TextStyle(
                                    color: pressed
                                        ? Colors.white
                                        : Colors.white.withValues(alpha: 0.88),
                                    fontSize: (subLabel != null ? 12.0 : 13.5) *
                                        math.min(1.25, math.max(0.8, cfg.scale)),
                                    fontWeight: FontWeight.w600,
                                    height: 1.0,
                                  ),
                                ),
                                if (subLabel != null) ...[
                                  const SizedBox(height: 1.5),
                                  Text(
                                    subLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.clip,
                                    style: TextStyle(
                                      color: pressed
                                          ? Colors.white.withValues(alpha: 0.92)
                                          : accent.withValues(alpha: 0.90),
                                      fontSize: 8.2,
                                      fontWeight: FontWeight.w600,
                                      height: 1.0,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSlideShoulderButton({
    required bool isLeft,
    required VirtualControlConfig primaryCfg,
    required VirtualControlConfig secondaryCfg,
    required Color accent,
    required double alpha,
  }) {
    final scale = primaryCfg.scale;
    final w = _baseSlideShoulderW * scale;
    final h = _baseSlideShoulderH * scale;
    final p1 = _centerOf(primaryCfg);
    final p2 = _centerOf(secondaryCfg);
    final center = Offset((p1.dx + p2.dx) / 2.0, (p1.dy + p2.dy) / 2.0);
    final primaryLabel = primaryCfg.displayLabel;
    final secondaryLabel = secondaryCfg.displayLabel;
    final listenable =
        isLeft ? _leftSlideShoulderState : _rightSlideShoulderState;

    return Positioned(
      left: center.dx - w / 2.0,
      top: center.dy - h / 2.0,
      width: w,
      height: h,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Listener(
            key: ValueKey(
              isLeft
                  ? 'vpad_shoulder_slide_left'
                  : 'vpad_shoulder_slide_right',
            ),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _onSlideShoulderDown(
              event: e,
              isLeft: isLeft,
              primaryCfg: primaryCfg,
            ),
            onPointerMove: (e) => _onSlideShoulderMove(
              event: e,
              isLeft: isLeft,
              primaryCfg: primaryCfg,
              secondaryCfg: secondaryCfg,
            ),
            onPointerUp: (e) =>
                _onSlideShoulderUp(pointerId: e.pointer, isLeft: isLeft),
            onPointerCancel: (e) =>
                _onSlideShoulderUp(pointerId: e.pointer, isLeft: isLeft),
            child: ValueListenableBuilder<int>(
              valueListenable: listenable,
              builder: (_, state, __) {
                final isPrimary = state == 1;
                final isSecondary = state == 2;
                final activeColor = isSecondary ? _rsAccentColor : accent;
                final displayText = isSecondary
                    ? secondaryLabel
                    : (isPrimary
                        ? primaryLabel
                        : '$primaryLabel ⇄ $secondaryLabel');

                return DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: isSecondary
                        ? _rsAccentColor.withValues(alpha: 0.50)
                        : (isPrimary
                            ? accent.withValues(alpha: 0.44)
                            : const Color.fromRGBO(14, 18, 28, 0.40)),
                    border: Border.all(
                      color: isSecondary
                          ? Colors.white.withValues(alpha: 0.92)
                          : (isPrimary
                              ? activeColor.withValues(alpha: 0.90)
                              : Colors.white.withValues(alpha: 0.26)),
                      width: isSecondary ? 1.5 : 1.1,
                    ),
                  ),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          displayText,
                          maxLines: 1,
                          overflow: TextOverflow.clip,
                          style: TextStyle(
                            color: Colors.white.withValues(
                              alpha: state != 0 ? 1.0 : 0.88,
                            ),
                            fontSize: state != 0 ? 11.5 : 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPillButton({
    required VirtualControlConfig cfg,
    required double width,
    required double height,
    required Color accent,
    required double alpha,
    double fontSize = 11.0,
  }) {
    final w = width * cfg.scale;
    final h = height * cfg.scale;
    final center = _centerOf(cfg);
    final bit = 1 << cfg.id.index;

    final primary = cfg.binding.isXInput ? cfg.binding.label : cfg.displayLabel;
    final sub = (cfg.binding.isXInput &&
            cfg.customLabel != null &&
            cfg.customLabel!.trim().isNotEmpty &&
            cfg.customLabel!.trim() != primary)
        ? cfg.customLabel!.trim()
        : null;

    return Positioned(
      left: center.dx - w / 2.0,
      top: center.dy - h / 2.0,
      width: w,
      height: h,
      child: RepaintBoundary(
        child: Opacity(
          opacity: alpha,
          child: Listener(
            key: ValueKey(cfg.id.widgetKeyName),
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _onButtonDown(e.pointer, cfg),
            onPointerUp: (e) => _onButtonUp(e.pointer),
            onPointerCancel: (e) => _onButtonUp(e.pointer),
            child: ValueListenableBuilder<int>(
              valueListenable: _pressedVisualMask,
              builder: (_, pressedMask, __) {
                final pressed = (pressedMask & bit) != 0;
                return ValueListenableBuilder<int>(
                  valueListenable: _toggledVisualMask,
                  builder: (_, toggledMask, __) {
                    final latched = (toggledMask & bit) != 0;
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: pressed || latched
                            ? accent.withValues(alpha: 0.42)
                            : const Color.fromRGBO(14, 18, 28, 0.36),
                        border: Border.all(
                          color: latched
                              ? Colors.white.withValues(alpha: 0.92)
                              : (pressed
                                  ? accent.withValues(alpha: 0.88)
                                  : Colors.white.withValues(alpha: 0.24)),
                          width: latched ? 1.5 : 1.1,
                        ),
                      ),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  primary,
                                  maxLines: 1,
                                  overflow: TextOverflow.clip,
                                  style: TextStyle(
                                    color: Colors.white
                                        .withValues(alpha: pressed ? 1.0 : 0.88),
                                    fontSize: fontSize,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (sub != null) ...[
                                  const SizedBox(width: 3),
                                  Text(
                                    sub,
                                    maxLines: 1,
                                    overflow: TextOverflow.clip,
                                    style: TextStyle(
                                      color: pressed
                                          ? Colors.white
                                          : accent.withValues(alpha: 0.90),
                                      fontSize: 8.8,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
