import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// All configurable controls in CoreDeck v0.21.2 Pro Virtual Pad.
enum VirtualControlId {
  leftStick,
  rightStick,
  cameraZone,
  dpad,
  centerRadialDpad,
  btnA,
  btnB,
  btnX,
  btnY,
  btnLb,
  btnRb,
  btnLt,
  btnRt,
  btnStart,
  btnSelect,
  btnL3,
  btnR3,
}

extension VirtualControlIdMeta on VirtualControlId {
  String get displayName => switch (this) {
        VirtualControlId.leftStick => 'Left Stick',
        VirtualControlId.rightStick => 'Right Stick',
        VirtualControlId.cameraZone => 'Camera Zone',
        VirtualControlId.dpad => 'D-Pad',
        VirtualControlId.centerRadialDpad => 'Center Radial D-Pad',
        VirtualControlId.btnA => 'A Button',
        VirtualControlId.btnB => 'B Button',
        VirtualControlId.btnX => 'X Button',
        VirtualControlId.btnY => 'Y Button',
        VirtualControlId.btnLb => 'LB',
        VirtualControlId.btnRb => 'RB',
        VirtualControlId.btnLt => 'LT',
        VirtualControlId.btnRt => 'RT',
        VirtualControlId.btnStart => 'Start',
        VirtualControlId.btnSelect => 'Select',
        VirtualControlId.btnL3 => 'L3',
        VirtualControlId.btnR3 => 'R3',
      };

  String get widgetKeyName => switch (this) {
        VirtualControlId.leftStick => 'vpad_left_stick',
        VirtualControlId.rightStick => 'vpad_right_stick',
        VirtualControlId.cameraZone => 'vpad_camera_zone',
        VirtualControlId.dpad => 'vpad_dpad',
        VirtualControlId.centerRadialDpad => 'vpad_center_radial_dpad',
        VirtualControlId.btnA => 'vpad_btn_a',
        VirtualControlId.btnB => 'vpad_btn_b',
        VirtualControlId.btnX => 'vpad_btn_x',
        VirtualControlId.btnY => 'vpad_btn_y',
        VirtualControlId.btnLb => 'vpad_btn_lb',
        VirtualControlId.btnRb => 'vpad_btn_rb',
        VirtualControlId.btnLt => 'vpad_btn_lt',
        VirtualControlId.btnRt => 'vpad_btn_rt',
        VirtualControlId.btnStart => 'vpad_btn_start',
        VirtualControlId.btnSelect => 'vpad_btn_select',
        VirtualControlId.btnL3 => 'vpad_btn_l3',
        VirtualControlId.btnR3 => 'vpad_btn_r3',
      };

  bool get isButton => switch (this) {
        VirtualControlId.leftStick ||
        VirtualControlId.rightStick ||
        VirtualControlId.cameraZone ||
        VirtualControlId.dpad ||
        VirtualControlId.centerRadialDpad =>
          false,
        _ => true,
      };
}

/// Per-button press behavior.
enum VirtualButtonBehavior { hold, toggle, turbo }

/// Binding target for a Virtual Pad control:
/// - `type == 'xinput'`: Xbox 360 bitmask (`0x0001..0x2000`), `-1` (LT), `-2` (RT), or `0` (analog/stick/radial default)
/// - `type == 'key'`: Windows Virtual-Key code sent via 4-byte `0x4B` direct input packet (`kind = 0`)
/// - `type == 'mouse'`: Mouse button (`1 = LMB, 2 = RMB, 3 = MMB`) sent via 4-byte `0x4B` (`kind = 1`)
class VirtualControlBinding {
  final String type; // 'xinput' | 'key' | 'mouse'
  final int code;
  final String label;

  const VirtualControlBinding({
    required this.type,
    required this.code,
    required this.label,
  });

  const VirtualControlBinding.xinput(this.code, this.label) : type = 'xinput';
  const VirtualControlBinding.key(this.code, this.label) : type = 'key';
  const VirtualControlBinding.mouse(this.code, this.label) : type = 'mouse';

  bool get isXInput => type == 'xinput';
  bool get isKey => type == 'key';
  bool get isMouse => type == 'mouse';

  VirtualControlBinding copyWith({String? type, int? code, String? label}) {
    return VirtualControlBinding(
      type: type ?? this.type,
      code: code ?? this.code,
      label: label ?? this.label,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'code': code,
        'label': label,
      };

  factory VirtualControlBinding.fromJson(Map<String, dynamic> json) {
    final rawType = (json['type'] ?? 'xinput').toString();
    final safeType =
        (rawType == 'xinput' || rawType == 'key' || rawType == 'mouse')
            ? rawType
            : 'xinput';
    final code = (json['code'] as num?)?.toInt() ?? 0;
    final label = (json['label'] ?? '').toString();
    return VirtualControlBinding(type: safeType, code: code, label: label);
  }

  @override
  bool operator ==(Object other) =>
      other is VirtualControlBinding &&
      other.type == type &&
      other.code == code &&
      other.label == label;

  @override
  int get hashCode => Object.hash(type, code, label);

  /// Standard XInput button & trigger options for the Manual Remap Picker.
  static const List<VirtualControlBinding> xinputOptions = [
    VirtualControlBinding.xinput(0x0001, 'A'),
    VirtualControlBinding.xinput(0x0002, 'B'),
    VirtualControlBinding.xinput(0x0004, 'X'),
    VirtualControlBinding.xinput(0x0008, 'Y'),
    VirtualControlBinding.xinput(0x0010, 'LB'),
    VirtualControlBinding.xinput(0x0020, 'RB'),
    VirtualControlBinding.xinput(-1, 'LT'),
    VirtualControlBinding.xinput(-2, 'RT'),
    VirtualControlBinding.xinput(0x0080, 'Start'),
    VirtualControlBinding.xinput(0x0040, 'Select'),
    VirtualControlBinding.xinput(0x0100, 'L3'),
    VirtualControlBinding.xinput(0x0200, 'R3'),
    VirtualControlBinding.xinput(0x0400, 'D-Up'),
    VirtualControlBinding.xinput(0x0800, 'D-Down'),
    VirtualControlBinding.xinput(0x1000, 'D-Left'),
    VirtualControlBinding.xinput(0x2000, 'D-Right'),
  ];

  /// PC Keyboard Virtual-Key & Mouse button options for 0x4B Manual Remap Picker.
  static const List<VirtualControlBinding> pcKeyMouseOptions = [
    VirtualControlBinding.mouse(1, 'LMB'),
    VirtualControlBinding.mouse(2, 'RMB'),
    VirtualControlBinding.mouse(3, 'MMB'),
    VirtualControlBinding.key(0x20, 'Space'),
    VirtualControlBinding.key(0x10, 'Shift'),
    VirtualControlBinding.key(0x11, 'Ctrl'),
    VirtualControlBinding.key(0x12, 'Alt'),
    VirtualControlBinding.key(0x1B, 'Esc'),
    VirtualControlBinding.key(0x09, 'Tab'),
    VirtualControlBinding.key(0x0D, 'Enter'),
    VirtualControlBinding.key(0x57, 'W'),
    VirtualControlBinding.key(0x41, 'A'),
    VirtualControlBinding.key(0x53, 'S'),
    VirtualControlBinding.key(0x44, 'D'),
    VirtualControlBinding.key(0x45, 'E'),
    VirtualControlBinding.key(0x46, 'F'),
    VirtualControlBinding.key(0x51, 'Q'),
    VirtualControlBinding.key(0x52, 'R'),
    VirtualControlBinding.key(0x4D, 'M'),
    VirtualControlBinding.key(0x31, '1'),
    VirtualControlBinding.key(0x32, '2'),
    VirtualControlBinding.key(0x33, '3'),
    VirtualControlBinding.key(0x34, '4'),
    VirtualControlBinding.key(0x26, 'Up'),
    VirtualControlBinding.key(0x28, 'Down'),
    VirtualControlBinding.key(0x25, 'Left'),
    VirtualControlBinding.key(0x27, 'Right'),
    VirtualControlBinding.key(0x70, 'F1'),
    VirtualControlBinding.key(0x71, 'F2'),
    VirtualControlBinding.key(0x72, 'F3'),
    VirtualControlBinding.key(0x73, 'F4'),
    VirtualControlBinding.key(0x74, 'F5'),
    VirtualControlBinding.key(0x75, 'F6'),
    VirtualControlBinding.key(0x76, 'F7'),
    VirtualControlBinding.key(0x77, 'F8'),
    VirtualControlBinding.key(0x78, 'F9'),
    VirtualControlBinding.key(0x79, 'F10'),
    VirtualControlBinding.key(0x7A, 'F11'),
    VirtualControlBinding.key(0x7B, 'F12'),
  ];
}

/// Configuration for a single Virtual Pad control on the 16:9 canvas.
class VirtualControlConfig {
  static const double minScale = 0.60;
  static const double maxScale = 1.80;
  static const double minOpacity = 0.15;
  static const double maxOpacity = 1.00;

  final VirtualControlId id;
  final double normX;
  final double normY;
  final double scale;
  final double opacity;
  final bool visible;
  final VirtualControlBinding binding;
  final VirtualButtonBehavior behavior;
  final String? customLabel;

  /// Optional 4-way radial bindings `[up, right, down, left]` used by [VirtualControlId.centerRadialDpad].
  final List<VirtualControlBinding>? radialBindings;

  VirtualControlConfig({
    required this.id,
    required double normX,
    required double normY,
    double scale = 1.0,
    double opacity = 1.0,
    this.visible = true,
    required this.binding,
    this.behavior = VirtualButtonBehavior.hold,
    this.customLabel,
    this.radialBindings,
  })  : normX = normX.clamp(0.03, 0.97),
        normY = normY.clamp(0.03, 0.97),
        scale = scale.clamp(minScale, maxScale),
        opacity = opacity.clamp(minOpacity, maxOpacity);

  String get displayLabel {
    final trimmed = customLabel?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    return binding.label;
  }

  /// Effective 4-way radial bindings `[up, right, down, left]`.
  List<VirtualControlBinding> get effectiveRadialBindings {
    if (radialBindings != null && radialBindings!.length == 4) {
      return radialBindings!;
    }
    if (binding.isKey) {
      if (binding.code == 0x26) {
        return const [
          VirtualControlBinding.key(0x26, '↑'),
          VirtualControlBinding.key(0x27, '→'),
          VirtualControlBinding.key(0x28, '↓'),
          VirtualControlBinding.key(0x25, '←'),
        ];
      }
      return const [
        VirtualControlBinding.key(0x31, '1'),
        VirtualControlBinding.key(0x32, '2'),
        VirtualControlBinding.key(0x33, '3'),
        VirtualControlBinding.key(0x34, '4'),
      ];
    }
    return const [
      VirtualControlBinding.xinput(0x0400, '↑'),
      VirtualControlBinding.xinput(0x2000, '→'),
      VirtualControlBinding.xinput(0x0800, '↓'),
      VirtualControlBinding.xinput(0x1000, '←'),
    ];
  }

  VirtualControlConfig copyWith({
    double? normX,
    double? normY,
    double? scale,
    double? opacity,
    bool? visible,
    VirtualControlBinding? binding,
    VirtualButtonBehavior? behavior,
    String? customLabel,
    bool clearCustomLabel = false,
    List<VirtualControlBinding>? radialBindings,
  }) {
    return VirtualControlConfig(
      id: id,
      normX: normX ?? this.normX,
      normY: normY ?? this.normY,
      scale: scale ?? this.scale,
      opacity: opacity ?? this.opacity,
      visible: visible ?? this.visible,
      binding: binding ?? this.binding,
      behavior: behavior ?? this.behavior,
      customLabel: clearCustomLabel ? null : (customLabel ?? this.customLabel),
      radialBindings: radialBindings ?? this.radialBindings,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id.name,
        'normX': normX,
        'normY': normY,
        'scale': scale,
        'opacity': opacity,
        'visible': visible,
        'binding': binding.toJson(),
        'behavior': behavior.name,
        if (customLabel != null) 'customLabel': customLabel,
        if (radialBindings != null)
          'radialBindings': radialBindings!.map((b) => b.toJson()).toList(),
      };

  static VirtualControlConfig? fromJson(Map<String, dynamic> json) {
    final idName = json['id']?.toString();
    VirtualControlId? id;
    for (final v in VirtualControlId.values) {
      if (v.name == idName) {
        id = v;
        break;
      }
    }
    if (id == null) return null;

    final behaviorName = json['behavior']?.toString();
    var behavior = VirtualButtonBehavior.hold;
    for (final b in VirtualButtonBehavior.values) {
      if (b.name == behaviorName) {
        behavior = b;
        break;
      }
    }

    final bindingMap = json['binding'] is Map<String, dynamic>
        ? json['binding'] as Map<String, dynamic>
        : <String, dynamic>{};

    List<VirtualControlBinding>? radial;
    if (json['radialBindings'] is List) {
      final parsed = (json['radialBindings'] as List)
          .whereType<Map<String, dynamic>>()
          .map(VirtualControlBinding.fromJson)
          .toList();
      if (parsed.length == 4) radial = parsed;
    }

    return VirtualControlConfig(
      id: id,
      normX: (json['normX'] as num?)?.toDouble() ?? 0.5,
      normY: (json['normY'] as num?)?.toDouble() ?? 0.5,
      scale: (json['scale'] as num?)?.toDouble() ?? 1.0,
      opacity: (json['opacity'] as num?)?.toDouble() ?? 1.0,
      visible: json['visible'] != false,
      binding: VirtualControlBinding.fromJson(bindingMap),
      behavior: behavior,
      customLabel: json['customLabel']?.toString(),
      radialBindings: radial,
    );
  }
}

/// Global pro behavior settings for a Virtual Pad preset.
class VirtualPadSettings {
  static const double minDeadzone = 0.04;
  static const double maxDeadzone = 0.30;
  static const double minCameraSensitivity = 0.30;
  static const double maxCameraSensitivity = 2.50;
  static const double minGlobalOpacity = 0.25;
  static const double maxGlobalOpacity = 1.00;

  final bool floatingLeftStick;
  final bool rightCameraLookEnabled;
  final bool cameraLookUsesMouse;
  final bool autoDimOnIdle;
  final bool autoHideWithPhysicalGamepad;
  final double deadzone;
  final double cameraSensitivity;
  final double globalOpacity;
  final bool hapticEnabled;

  VirtualPadSettings({
    this.floatingLeftStick = false,
    this.rightCameraLookEnabled = true,
    this.cameraLookUsesMouse = true,
    this.autoDimOnIdle = true,
    this.autoHideWithPhysicalGamepad = true,
    double deadzone = 0.08,
    double cameraSensitivity = 1.0,
    double globalOpacity = 0.88,
    this.hapticEnabled = true,
  })  : deadzone = deadzone.clamp(minDeadzone, maxDeadzone),
        cameraSensitivity =
            cameraSensitivity.clamp(minCameraSensitivity, maxCameraSensitivity),
        globalOpacity =
            globalOpacity.clamp(minGlobalOpacity, maxGlobalOpacity);

  VirtualPadSettings copyWith({
    bool? floatingLeftStick,
    bool? rightCameraLookEnabled,
    bool? cameraLookUsesMouse,
    bool? autoDimOnIdle,
    bool? autoHideWithPhysicalGamepad,
    double? deadzone,
    double? cameraSensitivity,
    double? globalOpacity,
    bool? hapticEnabled,
  }) {
    return VirtualPadSettings(
      floatingLeftStick: floatingLeftStick ?? this.floatingLeftStick,
      rightCameraLookEnabled:
          rightCameraLookEnabled ?? this.rightCameraLookEnabled,
      cameraLookUsesMouse: cameraLookUsesMouse ?? this.cameraLookUsesMouse,
      autoDimOnIdle: autoDimOnIdle ?? this.autoDimOnIdle,
      autoHideWithPhysicalGamepad:
          autoHideWithPhysicalGamepad ?? this.autoHideWithPhysicalGamepad,
      deadzone: deadzone ?? this.deadzone,
      cameraSensitivity: cameraSensitivity ?? this.cameraSensitivity,
      globalOpacity: globalOpacity ?? this.globalOpacity,
      hapticEnabled: hapticEnabled ?? this.hapticEnabled,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'floatingLeftStick': floatingLeftStick,
        'rightCameraLookEnabled': rightCameraLookEnabled,
        'cameraLookUsesMouse': cameraLookUsesMouse,
        'autoDimOnIdle': autoDimOnIdle,
        'autoHideWithPhysicalGamepad': autoHideWithPhysicalGamepad,
        'deadzone': deadzone,
        'cameraSensitivity': cameraSensitivity,
        'globalOpacity': globalOpacity,
        'hapticEnabled': hapticEnabled,
      };

  factory VirtualPadSettings.fromJson(Map<String, dynamic> json) {
    return VirtualPadSettings(
      floatingLeftStick: json['floatingLeftStick'] == true,
      rightCameraLookEnabled: json['rightCameraLookEnabled'] != false,
      cameraLookUsesMouse: json['cameraLookUsesMouse'] != false,
      autoDimOnIdle: json['autoDimOnIdle'] != false,
      autoHideWithPhysicalGamepad: json['autoHideWithPhysicalGamepad'] != false,
      deadzone: (json['deadzone'] as num?)?.toDouble() ?? 0.08,
      cameraSensitivity: (json['cameraSensitivity'] as num?)?.toDouble() ?? 1.0,
      globalOpacity: (json['globalOpacity'] as num?)?.toDouble() ?? 0.88,
      hapticEnabled: json['hapticEnabled'] != false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is VirtualPadSettings &&
      other.floatingLeftStick == floatingLeftStick &&
      other.rightCameraLookEnabled == rightCameraLookEnabled &&
      other.cameraLookUsesMouse == cameraLookUsesMouse &&
      other.autoDimOnIdle == autoDimOnIdle &&
      other.autoHideWithPhysicalGamepad == autoHideWithPhysicalGamepad &&
      other.deadzone == deadzone &&
      other.cameraSensitivity == cameraSensitivity &&
      other.globalOpacity == globalOpacity &&
      other.hapticEnabled == hapticEnabled;

  @override
  int get hashCode => Object.hash(
        floatingLeftStick,
        rightCameraLookEnabled,
        cameraLookUsesMouse,
        autoDimOnIdle,
        autoHideWithPhysicalGamepad,
        deadzone,
        cameraSensitivity,
        globalOpacity,
        hapticEnabled,
      );
}

/// Complete Virtual Pad layout preset (controls + pro settings).
class VirtualPadPreset {
  final String id;
  final String name;
  final bool isBuiltIn;
  final Map<VirtualControlId, VirtualControlConfig> controls;
  final VirtualPadSettings settings;

  const VirtualPadPreset({
    required this.id,
    required this.name,
    required this.isBuiltIn,
    required this.controls,
    required this.settings,
  });

  VirtualControlConfig control(VirtualControlId id) {
    return controls[id] ?? VirtualPadBuiltInPresets.xbox().controls[id]!;
  }

  VirtualPadPreset copyWith({
    String? id,
    String? name,
    bool? isBuiltIn,
    Map<VirtualControlId, VirtualControlConfig>? controls,
    VirtualPadSettings? settings,
  }) {
    return VirtualPadPreset(
      id: id ?? this.id,
      name: name ?? this.name,
      isBuiltIn: isBuiltIn ?? this.isBuiltIn,
      controls: controls ?? Map<VirtualControlId, VirtualControlConfig>.from(this.controls),
      settings: settings ?? this.settings,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'isBuiltIn': isBuiltIn,
        'controls': controls.values.map((c) => c.toJson()).toList(),
        'settings': settings.toJson(),
      };

  static VirtualPadPreset? fromJson(Map<String, dynamic> json) {
    final id = (json['id'] ?? '').toString().trim();
    final name = (json['name'] ?? '').toString().trim();
    if (id.isEmpty || name.isEmpty) return null;

    final isBuiltIn = json['isBuiltIn'] == true;
    final defaults = VirtualPadBuiltInPresets.byId(id).controls;
    final parsedControls = Map<VirtualControlId, VirtualControlConfig>.from(defaults);

    if (json['controls'] is List) {
      for (final item in (json['controls'] as List)) {
        if (item is Map<String, dynamic>) {
          final cfg = VirtualControlConfig.fromJson(item);
          if (cfg != null) {
            parsedControls[cfg.id] = cfg;
          }
        }
      }
    }

    final settingsMap = json['settings'] is Map<String, dynamic>
        ? json['settings'] as Map<String, dynamic>
        : <String, dynamic>{};

    return VirtualPadPreset(
      id: id,
      name: name,
      isBuiltIn: isBuiltIn,
      controls: parsedControls,
      settings: VirtualPadSettings.fromJson(settingsMap),
    );
  }
}

/// Factory definitions for the 5 built-in CoreDeck v0.21.2 presets:
/// `xbox`, `wuwa`, `genshin`, `fps`, `desktop`.
class VirtualPadBuiltInPresets {
  static const List<String> builtInIds = [
    'xbox',
    'wuwa',
    'genshin',
    'fps',
    'desktop',
  ];

  static Map<VirtualControlId, VirtualControlConfig> _baseControls({
    bool showRightStick = false,
    bool showDpad = true,
    bool showCameraZone = true,
    bool showL3R3 = true,
    VirtualControlBinding? radialBinding,
    List<VirtualControlBinding>? radialDirs,
  }) {
    return <VirtualControlId, VirtualControlConfig>{
      VirtualControlId.leftStick: VirtualControlConfig(
        id: VirtualControlId.leftStick,
        normX: 0.13,
        normY: 0.76,
        binding: const VirtualControlBinding.xinput(0, 'LS'),
      ),
      VirtualControlId.rightStick: VirtualControlConfig(
        id: VirtualControlId.rightStick,
        normX: 0.65,
        normY: 0.79,
        visible: showRightStick,
        binding: const VirtualControlBinding.xinput(0, 'RS'),
      ),
      VirtualControlId.cameraZone: VirtualControlConfig(
        id: VirtualControlId.cameraZone,
        normX: 0.67,
        normY: 0.44,
        visible: showCameraZone,
        opacity: 0.45,
        binding: const VirtualControlBinding.xinput(0, 'Cam'),
      ),
      VirtualControlId.dpad: VirtualControlConfig(
        id: VirtualControlId.dpad,
        normX: 0.30,
        normY: 0.79,
        visible: showDpad,
        binding: const VirtualControlBinding.xinput(0x0400, 'D-Pad'),
      ),
      VirtualControlId.centerRadialDpad: VirtualControlConfig(
        id: VirtualControlId.centerRadialDpad,
        normX: 0.87,
        normY: 0.70,
        visible: true,
        binding: radialBinding ?? const VirtualControlBinding.xinput(0x0400, 'D-Pad'),
        radialBindings: radialDirs,
      ),
      VirtualControlId.btnY: VirtualControlConfig(
        id: VirtualControlId.btnY,
        normX: 0.87,
        normY: 0.56,
        binding: const VirtualControlBinding.xinput(0x0008, 'Y'),
      ),
      VirtualControlId.btnX: VirtualControlConfig(
        id: VirtualControlId.btnX,
        normX: 0.79,
        normY: 0.70,
        binding: const VirtualControlBinding.xinput(0x0004, 'X'),
      ),
      VirtualControlId.btnB: VirtualControlConfig(
        id: VirtualControlId.btnB,
        normX: 0.95,
        normY: 0.70,
        binding: const VirtualControlBinding.xinput(0x0002, 'B'),
      ),
      VirtualControlId.btnA: VirtualControlConfig(
        id: VirtualControlId.btnA,
        normX: 0.87,
        normY: 0.84,
        binding: const VirtualControlBinding.xinput(0x0001, 'A'),
      ),
      VirtualControlId.btnLt: VirtualControlConfig(
        id: VirtualControlId.btnLt,
        normX: 0.07,
        normY: 0.16,
        binding: const VirtualControlBinding.xinput(-1, 'LT'),
      ),
      VirtualControlId.btnLb: VirtualControlConfig(
        id: VirtualControlId.btnLb,
        normX: 0.17,
        normY: 0.16,
        binding: const VirtualControlBinding.xinput(0x0010, 'LB'),
      ),
      VirtualControlId.btnRb: VirtualControlConfig(
        id: VirtualControlId.btnRb,
        normX: 0.83,
        normY: 0.16,
        binding: const VirtualControlBinding.xinput(0x0020, 'RB'),
      ),
      VirtualControlId.btnRt: VirtualControlConfig(
        id: VirtualControlId.btnRt,
        normX: 0.93,
        normY: 0.16,
        binding: const VirtualControlBinding.xinput(-2, 'RT'),
      ),
      VirtualControlId.btnSelect: VirtualControlConfig(
        id: VirtualControlId.btnSelect,
        normX: 0.43,
        normY: 0.14,
        binding: const VirtualControlBinding.xinput(0x0040, 'Select'),
      ),
      VirtualControlId.btnStart: VirtualControlConfig(
        id: VirtualControlId.btnStart,
        normX: 0.57,
        normY: 0.14,
        binding: const VirtualControlBinding.xinput(0x0080, 'Start'),
      ),
      VirtualControlId.btnL3: VirtualControlConfig(
        id: VirtualControlId.btnL3,
        normX: 0.06,
        normY: 0.44,
        visible: showL3R3,
        binding: const VirtualControlBinding.xinput(0x0100, 'L3'),
      ),
      VirtualControlId.btnR3: VirtualControlConfig(
        id: VirtualControlId.btnR3,
        normX: 0.94,
        normY: 0.41,
        visible: showL3R3,
        binding: const VirtualControlBinding.xinput(0x0200, 'R3'),
      ),
    };
  }

  static VirtualPadPreset xbox() {
    return VirtualPadPreset(
      id: 'xbox',
      name: 'Xbox',
      isBuiltIn: true,
      controls: _baseControls(
        showRightStick: true,
        showDpad: true,
        showCameraZone: true,
      ),
      settings: VirtualPadSettings(
        floatingLeftStick: false,
        rightCameraLookEnabled: true,
        cameraLookUsesMouse: true,
      ),
    );
  }

  static VirtualPadPreset wuwa() {
    final c = _baseControls(
      showRightStick: false,
      showDpad: false,
      showCameraZone: true,
      radialBinding: const VirtualControlBinding.key(0x31, '1-4'),
      radialDirs: const [
        VirtualControlBinding.key(0x31, '1'),
        VirtualControlBinding.key(0x32, '2'),
        VirtualControlBinding.key(0x33, '3'),
        VirtualControlBinding.key(0x34, '4'),
      ],
    );
    c[VirtualControlId.leftStick] =
        c[VirtualControlId.leftStick]!.copyWith(customLabel: 'WASD');
    c[VirtualControlId.btnA] =
        c[VirtualControlId.btnA]!.copyWith(customLabel: 'Space');
    c[VirtualControlId.btnB] =
        c[VirtualControlId.btnB]!.copyWith(customLabel: 'Dash');
    c[VirtualControlId.btnX] =
        c[VirtualControlId.btnX]!.copyWith(customLabel: 'Atk');
    c[VirtualControlId.btnY] =
        c[VirtualControlId.btnY]!.copyWith(customLabel: 'E');
    c[VirtualControlId.btnLb] =
        c[VirtualControlId.btnLb]!.copyWith(customLabel: 'Q');
    c[VirtualControlId.btnRb] =
        c[VirtualControlId.btnRb]!.copyWith(customLabel: 'R');
    c[VirtualControlId.btnLt] =
        c[VirtualControlId.btnLt]!.copyWith(customLabel: 'RMB');
    c[VirtualControlId.btnRt] =
        c[VirtualControlId.btnRt]!.copyWith(customLabel: 'LMB');

    return VirtualPadPreset(
      id: 'wuwa',
      name: 'WuWa',
      isBuiltIn: true,
      controls: c,
      settings: VirtualPadSettings(
        floatingLeftStick: true,
        rightCameraLookEnabled: true,
        cameraLookUsesMouse: true,
        cameraSensitivity: 1.15,
      ),
    );
  }

  static VirtualPadPreset genshin() {
    final c = _baseControls(
      showRightStick: false,
      showDpad: false,
      showCameraZone: true,
      radialBinding: const VirtualControlBinding.key(0x31, '1-4'),
      radialDirs: const [
        VirtualControlBinding.key(0x31, '1'),
        VirtualControlBinding.key(0x32, '2'),
        VirtualControlBinding.key(0x33, '3'),
        VirtualControlBinding.key(0x34, '4'),
      ],
    );
    c[VirtualControlId.btnA] =
        c[VirtualControlId.btnA]!.copyWith(customLabel: 'Jump');
    c[VirtualControlId.btnB] =
        c[VirtualControlId.btnB]!.copyWith(customLabel: 'Sprint');
    c[VirtualControlId.btnX] =
        c[VirtualControlId.btnX]!.copyWith(customLabel: 'Atk');
    c[VirtualControlId.btnY] =
        c[VirtualControlId.btnY]!.copyWith(customLabel: 'Skill');
    c[VirtualControlId.btnLb] =
        c[VirtualControlId.btnLb]!.copyWith(customLabel: 'Wheel');
    c[VirtualControlId.btnRb] =
        c[VirtualControlId.btnRb]!.copyWith(customLabel: 'Burst');
    c[VirtualControlId.btnLt] =
        c[VirtualControlId.btnLt]!.copyWith(customLabel: 'Aim');
    c[VirtualControlId.btnRt] =
        c[VirtualControlId.btnRt]!.copyWith(customLabel: 'Dash');

    return VirtualPadPreset(
      id: 'genshin',
      name: 'Genshin',
      isBuiltIn: true,
      controls: c,
      settings: VirtualPadSettings(
        floatingLeftStick: true,
        rightCameraLookEnabled: true,
        cameraLookUsesMouse: true,
        cameraSensitivity: 1.10,
      ),
    );
  }

  static VirtualPadPreset fps() {
    final c = _baseControls(
      showRightStick: false,
      showDpad: true,
      showCameraZone: true,
    );
    c[VirtualControlId.btnRt] =
        c[VirtualControlId.btnRt]!.copyWith(customLabel: 'Fire');
    c[VirtualControlId.btnLt] =
        c[VirtualControlId.btnLt]!.copyWith(customLabel: 'ADS');
    c[VirtualControlId.btnA] =
        c[VirtualControlId.btnA]!.copyWith(customLabel: 'Jump');
    c[VirtualControlId.btnB] =
        c[VirtualControlId.btnB]!.copyWith(customLabel: 'Crouch');
    c[VirtualControlId.btnX] =
        c[VirtualControlId.btnX]!.copyWith(customLabel: 'Reload');
    c[VirtualControlId.btnY] =
        c[VirtualControlId.btnY]!.copyWith(customLabel: 'Swap');
    c[VirtualControlId.btnL3] = c[VirtualControlId.btnL3]!.copyWith(
      customLabel: 'Sprint',
      behavior: VirtualButtonBehavior.toggle,
    );

    return VirtualPadPreset(
      id: 'fps',
      name: 'FPS',
      isBuiltIn: true,
      controls: c,
      settings: VirtualPadSettings(
        floatingLeftStick: true,
        rightCameraLookEnabled: true,
        cameraLookUsesMouse: true,
        cameraSensitivity: 1.40,
        deadzone: 0.06,
      ),
    );
  }

  /// Desktop / Launcher preset: sends 0x4B direct PC keyboard/mouse inputs + 0x4D mouse look
  /// so users can navigate Windows Desktop & Game Launchers before opening any game!
  static VirtualPadPreset desktop() {
    final c = _baseControls(
      showRightStick: false,
      showDpad: true,
      showCameraZone: true,
      radialBinding: const VirtualControlBinding.key(0x26, 'Arrows'),
      radialDirs: const [
        VirtualControlBinding.key(0x26, '↑'),
        VirtualControlBinding.key(0x27, '→'),
        VirtualControlBinding.key(0x28, '↓'),
        VirtualControlBinding.key(0x25, '←'),
      ],
    );
    c[VirtualControlId.leftStick] = c[VirtualControlId.leftStick]!.copyWith(
      binding: const VirtualControlBinding.key(0x57, 'WASD'),
      customLabel: 'WASD',
    );
    c[VirtualControlId.dpad] = c[VirtualControlId.dpad]!.copyWith(
      binding: const VirtualControlBinding.key(0x26, 'Arrows'),
    );
    c[VirtualControlId.btnA] = c[VirtualControlId.btnA]!.copyWith(
      binding: const VirtualControlBinding.key(0x20, 'Space'),
    );
    c[VirtualControlId.btnB] = c[VirtualControlId.btnB]!.copyWith(
      binding: const VirtualControlBinding.key(0x1B, 'Esc'),
    );
    c[VirtualControlId.btnX] = c[VirtualControlId.btnX]!.copyWith(
      binding: const VirtualControlBinding.key(0x0D, 'Enter'),
    );
    c[VirtualControlId.btnY] = c[VirtualControlId.btnY]!.copyWith(
      binding: const VirtualControlBinding.key(0x09, 'Tab'),
    );
    c[VirtualControlId.btnRt] = c[VirtualControlId.btnRt]!.copyWith(
      binding: const VirtualControlBinding.mouse(1, 'LMB'),
    );
    c[VirtualControlId.btnLt] = c[VirtualControlId.btnLt]!.copyWith(
      binding: const VirtualControlBinding.mouse(2, 'RMB'),
    );
    c[VirtualControlId.btnLb] = c[VirtualControlId.btnLb]!.copyWith(
      binding: const VirtualControlBinding.key(0x11, 'Ctrl'),
    );
    c[VirtualControlId.btnRb] = c[VirtualControlId.btnRb]!.copyWith(
      binding: const VirtualControlBinding.key(0x12, 'Alt'),
    );
    c[VirtualControlId.btnStart] = c[VirtualControlId.btnStart]!.copyWith(
      binding: const VirtualControlBinding.key(0x1B, 'Esc'),
    );
    c[VirtualControlId.btnSelect] = c[VirtualControlId.btnSelect]!.copyWith(
      binding: const VirtualControlBinding.key(0x09, 'Tab'),
    );
    c[VirtualControlId.btnL3] = c[VirtualControlId.btnL3]!.copyWith(
      binding: const VirtualControlBinding.key(0x10, 'Shift'),
    );
    c[VirtualControlId.btnR3] = c[VirtualControlId.btnR3]!.copyWith(
      binding: const VirtualControlBinding.mouse(3, 'MMB'),
    );

    return VirtualPadPreset(
      id: 'desktop',
      name: 'Desktop',
      isBuiltIn: true,
      controls: c,
      settings: VirtualPadSettings(
        floatingLeftStick: false,
        rightCameraLookEnabled: true,
        cameraLookUsesMouse: true,
        cameraSensitivity: 1.0,
      ),
    );
  }

  static List<VirtualPadPreset> all() => <VirtualPadPreset>[
        xbox(),
        wuwa(),
        genshin(),
        fps(),
        desktop(),
      ];

  static VirtualPadPreset byId(String id) => switch (id) {
        'wuwa' => wuwa(),
        'genshin' => genshin(),
        'fps' => fps(),
        'desktop' => desktop(),
        _ => xbox(),
      };
}

/// Persistent CRUD manager for Virtual Pad layouts, remaps, and pro settings.
class VirtualGamepadLayoutController extends ChangeNotifier {
  static const String _defaultStorageKey = 'coredeck_vpad_layouts_v1';
  static const int directInputPacketMagic = 0x4B; // 'K'
  static const int directInputPacketLength = 4;

  static final VirtualGamepadLayoutController instance =
      VirtualGamepadLayoutController._();

  final String _storageKey;
  final Map<String, VirtualPadPreset> _presets = <String, VirtualPadPreset>{};
  String _activePresetId = 'xbox';
  bool _loaded = false;

  VirtualGamepadLayoutController._() : _storageKey = _defaultStorageKey {
    _seedBuiltIns();
  }

  /// Injectable constructor for isolated unit/widget tests.
  VirtualGamepadLayoutController({String storageKey = _defaultStorageKey})
      : _storageKey = storageKey {
    _seedBuiltIns();
  }

  bool get isLoaded => _loaded;
  String get activePresetId => _activePresetId;

  List<VirtualPadPreset> get presets => List<VirtualPadPreset>.unmodifiable(_presets.values);

  VirtualPadPreset get activePreset =>
      _presets[_activePresetId] ?? _presets['xbox'] ?? VirtualPadBuiltInPresets.xbox();

  VirtualPadPreset? presetById(String id) => _presets[id];

  void _seedBuiltIns() {
    _presets.clear();
    for (final preset in VirtualPadBuiltInPresets.all()) {
      _presets[preset.id] = preset;
    }
    _activePresetId = 'xbox';
  }

  Future<void> load() async {
    _seedBuiltIns();
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storageKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final presetsList = decoded['presets'];
          if (presetsList is List) {
            for (final item in presetsList) {
              if (item is Map<String, dynamic>) {
                final parsed = VirtualPadPreset.fromJson(item);
                if (parsed != null) {
                  _presets[parsed.id] = parsed;
                }
              }
            }
          }
          final savedActive = decoded['activePresetId']?.toString();
          if (savedActive != null && _presets.containsKey(savedActive)) {
            _activePresetId = savedActive;
          }
        }
      }
    } catch (_) {
      // Keep clean built-in defaults if persisted JSON is corrupt.
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = <String, dynamic>{
        'version': 1,
        'activePresetId': _activePresetId,
        'presets': _presets.values.map((p) => p.toJson()).toList(),
      };
      await prefs.setString(_storageKey, jsonEncode(payload));
    } catch (_) {}
  }

  Future<void> selectPreset(String id) async {
    if (!_presets.containsKey(id)) return;
    if (_activePresetId == id) return;
    _activePresetId = id;
    notifyListeners();
    await _persist();
  }

  void updateControl(VirtualControlConfig config) {
    final current = activePreset;
    final nextControls =
        Map<VirtualControlId, VirtualControlConfig>.from(current.controls)
          ..[config.id] = config;
    _presets[current.id] = current.copyWith(controls: nextControls);
    notifyListeners();
  }

  void updateSettings(VirtualPadSettings settings) {
    final current = activePreset;
    _presets[current.id] = current.copyWith(settings: settings);
    notifyListeners();
  }

  Future<void> saveCurrentPreset() async {
    notifyListeners();
    await _persist();
  }

  Future<VirtualPadPreset> savePresetAs(String name) async {
    final cleanName = name.trim().isEmpty ? 'Custom' : name.trim();
    final slug = cleanName
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final baseId = 'custom_${slug.isEmpty ? 'layout' : slug}';
    var uniqueId = baseId;
    var suffix = 2;
    while (_presets.containsKey(uniqueId)) {
      uniqueId = '${baseId}_$suffix';
      suffix++;
    }

    final cloned = activePreset.copyWith(
      id: uniqueId,
      name: cleanName,
      isBuiltIn: false,
    );
    _presets[uniqueId] = cloned;
    _activePresetId = uniqueId;
    notifyListeners();
    await _persist();
    return cloned;
  }

  Future<bool> renamePreset(String id, String newName) async {
    final target = _presets[id];
    final cleanName = newName.trim();
    if (target == null || target.isBuiltIn || cleanName.isEmpty) {
      return false;
    }
    _presets[id] = target.copyWith(name: cleanName);
    notifyListeners();
    await _persist();
    return true;
  }

  Future<bool> deletePreset(String id) async {
    final target = _presets[id];
    if (target == null || target.isBuiltIn) {
      return false;
    }
    _presets.remove(id);
    if (_activePresetId == id) {
      _activePresetId = 'xbox';
    }
    notifyListeners();
    await _persist();
    return true;
  }

  Future<void> resetCurrentPreset() async {
    final current = activePreset;
    if (current.isBuiltIn) {
      _presets[current.id] = VirtualPadBuiltInPresets.byId(current.id);
    } else {
      final factoryXbox = VirtualPadBuiltInPresets.xbox();
      _presets[current.id] = current.copyWith(
        controls: factoryXbox.controls,
        settings: factoryXbox.settings,
      );
    }
    notifyListeners();
    await _persist();
  }

  /// Packs the shared 4-byte `0x4B` Direct Keyboard/Mouse Input packet:
  /// `[0x4B, kind (0=key, 1=mouseBtn, 2=releaseAll), code, pressed (1|0)]`.
  Uint8List packDirectInputPacket(int kind, int code, bool pressed) {
    return Uint8List.fromList(<int>[
      directInputPacketMagic,
      kind & 0xFF,
      code & 0xFF,
      pressed ? 1 : 0,
    ]);
  }
}
