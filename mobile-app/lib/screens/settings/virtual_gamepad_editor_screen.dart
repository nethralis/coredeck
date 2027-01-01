import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/virtual_gamepad_layout.dart';
import '../../widgets/glass_dialog.dart';

enum _HudPreviewTile { toolbar, latency, exit }

/// Fullscreen landscape Virtual Pad Layout & Manual Remap Editor (CoreDeck v0.21.2).
///
/// - Renders a centered 16:9 alignment grid with all 17 Virtual Pad controls plus
///   Monitor HUD reference tiles (Toolbar, Latency, Exit).
/// - Tap any control to select, drag freely to reposition, tune Size (60–180%),
///   Opacity (15–100%), Show/Hide, Behavior (Hold / Toggle / Turbo), and Manual Remap
///   to any XInput button or PC Keyboard/Mouse (0x4B) binding + custom label.
/// - Includes Preset CRUD (Select, Save As, Rename, Delete, Reset, Save & Exit) and
///   an inline Pro Settings side drawer.
class VirtualGamepadEditorScreen extends StatefulWidget {
  final VirtualGamepadLayoutController? controller;
  final Color accent;
  final bool lockLandscape;

  const VirtualGamepadEditorScreen({
    super.key,
    this.controller,
    this.accent = const Color(0xFFD9A773),
    this.lockLandscape = true,
  });

  @override
  State<VirtualGamepadEditorScreen> createState() =>
      _VirtualGamepadEditorScreenState();
}

class _VirtualGamepadEditorScreenState
    extends State<VirtualGamepadEditorScreen> {
  late final VirtualGamepadLayoutController _ctrl;
  VirtualControlId? _selectedControl = VirtualControlId.btnA;
  _HudPreviewTile? _selectedHudTile;
  bool _showProSettings = false;
  bool _showHudGuides = true;

  @override
  void initState() {
    super.initState();
    _ctrl = widget.controller ?? VirtualGamepadLayoutController.instance;
    _ctrl.addListener(_onControllerChanged);
    if (!_ctrl.isLoaded) {
      unawaited(_ctrl.load());
    }
    if (widget.lockLandscape) {
      unawaited(SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]));
      unawaited(SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.immersiveSticky,
      ));
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onControllerChanged);
    if (widget.lockLandscape) {
      unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  VirtualPadPreset get _preset => _ctrl.activePreset;

  /// High-contrast primary button colors so white/bright themes NEVER produce
  /// white-on-white or low-contrast unreadable buttons (WCAG AA >= 4.5:1).
  Color get _primaryBtnBg => widget.accent.computeLuminance() > 0.65
      ? const Color(0xFF8FB573)
      : widget.accent;

  Color get _primaryBtnFg => _primaryBtnBg.computeLuminance() > 0.18
      ? const Color(0xFF07110D)
      : Colors.white;

  Future<void> _saveAndExit() async {
    await _ctrl.saveCurrentPreset();
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _openSaveAsDialog() async {
    final textCtrl = TextEditingController(text: '${_preset.name} Custom');
    final name = await showGlassDialog<String>(
      context: context,
      builder: (ctx) {
        return GlassDialogShell(
          maxWidth: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Save preset as',
                style: TextStyle(
                  color: GlassDialogTokens.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: textCtrl,
                autofocus: true,
                style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                decoration: const InputDecoration(
                  labelText: 'Preset name',
                ),
                onSubmitted: (v) => Navigator.of(ctx).pop(v),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: _primaryBtnBg,
                      foregroundColor: _primaryBtnFg,
                    ),
                    onPressed: () => Navigator.of(ctx).pop(textCtrl.text),
                    child: const Text('Save'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
    textCtrl.dispose();
    if (name != null && name.trim().isNotEmpty) {
      await _ctrl.savePresetAs(name.trim());
    }
  }

  Future<void> _openRenameDialog() async {
    if (_preset.isBuiltIn) return;
    final textCtrl = TextEditingController(text: _preset.name);
    final newName = await showGlassDialog<String>(
      context: context,
      builder: (ctx) {
        return GlassDialogShell(
          maxWidth: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Rename preset',
                style: TextStyle(
                  color: GlassDialogTokens.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: textCtrl,
                autofocus: true,
                style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                decoration: const InputDecoration(
                  labelText: 'New name',
                ),
                onSubmitted: (v) => Navigator.of(ctx).pop(v),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: _primaryBtnBg,
                      foregroundColor: _primaryBtnFg,
                    ),
                    onPressed: () => Navigator.of(ctx).pop(textCtrl.text),
                    child: const Text('Rename'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
    textCtrl.dispose();
    if (newName != null && newName.trim().isNotEmpty) {
      await _ctrl.renamePreset(_preset.id, newName.trim());
    }
  }

  Future<void> _confirmDeletePreset() async {
    if (_preset.isBuiltIn) return;
    final confirmed = await showGlassConfirmDialog(
      context: context,
      title: 'Delete preset',
      message: 'Delete "${_preset.name}"? This cannot be undone.',
      icon: Icons.delete_outline_rounded,
      cancelLabel: 'Cancel',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (confirmed == true) {
      await _ctrl.deletePreset(_preset.id);
    }
  }

  Future<void> _openRemapDialog(VirtualControlConfig cfg) async {
    var selectedBinding = cfg.binding;
    var tabIndex = cfg.binding.isXInput ? 0 : 1;
    final labelCtrl = TextEditingController(text: cfg.customLabel ?? '');

    final result = await showGlassDialog<({VirtualControlBinding binding, String? customLabel})>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final options = tabIndex == 0
                ? VirtualControlBinding.xinputOptions
                : VirtualControlBinding.pcKeyMouseOptions;

            return GlassDialogShell(
              maxWidth: 520,
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
              child: SingleChildScrollView(
                child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Remap ${cfg.id.displayName}',
                          style: const TextStyle(
                            color: GlassDialogTokens.textPrimary,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      SegmentedButton<int>(
                        segments: const [
                          ButtonSegment<int>(value: 0, label: Text('XInput')),
                          ButtonSegment<int>(value: 1, label: Text('PC Key / Mouse')),
                        ],
                        selected: <int>{tabIndex},
                        onSelectionChanged: (s) {
                          HapticFeedback.selectionClick();
                          setDialogState(() => tabIndex = s.first);
                        },
                        style: ButtonStyle(
                          visualDensity: VisualDensity.compact,
                          textStyle: WidgetStateProperty.all(
                            const TextStyle(fontSize: 11, fontWeight: FontWeight.w500),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 120,
                    child: SingleChildScrollView(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: options.map((opt) {
                          final isSelected = selectedBinding.type == opt.type &&
                              selectedBinding.code == opt.code;
                          return ChoiceChip(
                            label: Text(
                              opt.label,
                              style: TextStyle(
                                color: isSelected
                                    ? const Color(0xFF1C1B1A)
                                    : GlassDialogTokens.textPrimary,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            selected: isSelected,
                            selectedColor: widget.accent,
                            backgroundColor: GlassDialogTokens.cardFill,
                            side: BorderSide(
                              color: isSelected
                                  ? widget.accent
                                  : GlassDialogTokens.hairline,
                            ),
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              HapticFeedback.selectionClick();
                              setDialogState(() => selectedBinding = opt);
                            },
                          );
                        }).toList(),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 42,
                    child: TextField(
                      controller: labelCtrl,
                      style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 13),
                      decoration: const InputDecoration(
                        labelText: 'Custom label (optional)',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: _primaryBtnBg,
                          foregroundColor: _primaryBtnFg,
                        ),
                        onPressed: () {
                          final raw = labelCtrl.text.trim();
                          Navigator.of(ctx).pop((
                            binding: selectedBinding,
                            customLabel: raw.isEmpty ? null : raw,
                          ));
                        },
                        child: const Text('Apply'),
                      ),
                    ],
                  ),
                ],
              ),
              ),
            );
          },
        );
      },
    );
    labelCtrl.dispose();

    if (result != null) {
      _ctrl.updateControl(
        cfg.copyWith(
          binding: result.binding,
          customLabel: result.customLabel,
          clearCustomLabel: result.customLabel == null,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final preset = _preset;
    final selectedCfg =
        _selectedControl != null ? preset.control(_selectedControl!) : null;

    return Scaffold(
      key: const ValueKey('virtual_gamepad_editor_screen'),
      backgroundColor: const Color(0xFF090C12),
      body: SafeArea(
        child: Stack(
          children: [
            Column(
              children: [
                _buildTopBar(preset),
                Expanded(
                  child: _buildCanvasArea(preset),
                ),
                _buildBottomInspector(selectedCfg),
              ],
            ),

            // Slide-over Pro Settings Drawer
            if (_showProSettings)
              Positioned(
                top: 44,
                right: 0,
                bottom: 0,
                width: 284,
                child: _buildProSettingsDrawer(preset.settings),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar(VirtualPadPreset preset) {
    final canModifyPreset = !preset.isBuiltIn;

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: const Color.fromRGBO(16, 19, 26, 0.94),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Back',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: Colors.white.withValues(alpha: 0.84),
            ),
            onPressed: () {
              if (Navigator.of(context).canPop()) {
                Navigator.of(context).pop(false);
              }
            },
          ),
          const SizedBox(width: 6),

          // Preset selector (unified Double-Bezel options sheet)
          GestureDetector(
            key: const ValueKey('vpad_editor_preset_dropdown'),
            onTap: () async {
              final picked = await showGlassOptionsSheet<String>(
                context: context,
                title: 'Select Virtual Pad preset',
                options: _ctrl.presets
                    .map(
                      (p) => GlassOptionItem<String>(
                        value: p.id,
                        label: p.name,
                        icon: Icons.sports_esports_rounded,
                        selected: p.id == preset.id,
                      ),
                    )
                    .toList(),
              );
              if (picked != null) {
                unawaited(_ctrl.selectPreset(picked));
              }
            },
            child: Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: GlassDialogTokens.surfaceBase,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: GlassDialogTokens.hairline),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    preset.name,
                    style: const TextStyle(
                      color: GlassDialogTokens.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 16,
                    color: GlassDialogTokens.textMuted,
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(width: 8),

          // Action strip (horizontally scrollable so narrow landscape widths never overflow)
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _topActionButton(
                    key: const ValueKey('vpad_editor_save_as'),
                    label: 'Save As',
                    onTap: _openSaveAsDialog,
                  ),
                  const SizedBox(width: 5),
                  _topActionButton(
                    key: const ValueKey('vpad_editor_rename'),
                    label: 'Rename',
                    onTap: canModifyPreset ? _openRenameDialog : null,
                  ),
                  const SizedBox(width: 5),
                  _topActionButton(
                    key: const ValueKey('vpad_editor_delete'),
                    label: 'Delete',
                    onTap: canModifyPreset ? _confirmDeletePreset : null,
                  ),
                  const SizedBox(width: 5),
                  _topActionButton(
                    key: const ValueKey('vpad_editor_reset'),
                    label: 'Reset',
                    onTap: () => unawaited(_ctrl.resetCurrentPreset()),
                  ),
                  const SizedBox(width: 5),
                  _topActionButton(
                    key: const ValueKey('vpad_editor_hud_guides'),
                    label: _showHudGuides ? 'HUD On' : 'HUD Off',
                    active: _showHudGuides,
                    onTap: () => setState(() => _showHudGuides = !_showHudGuides),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(width: 6),

          // Pinned Pro Settings drawer toggle (always immediately reachable!)
          _topActionButton(
            key: const ValueKey('vpad_editor_pro_settings'),
            label: 'Settings',
            active: _showProSettings,
            onTap: () => setState(() => _showProSettings = !_showProSettings),
          ),

          const SizedBox(width: 6),

          // Single filled primary button: Save & Exit (strictly high-contrast!)
          SizedBox(
            height: 30,
            child: FilledButton(
              key: const ValueKey('vpad_editor_save_exit'),
              style: FilledButton.styleFrom(
                backgroundColor: _primaryBtnBg,
                foregroundColor: _primaryBtnFg,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              onPressed: _saveAndExit,
              child: const Text('Save & Exit'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _topActionButton({
    Key? key,
    required String label,
    VoidCallback? onTap,
    bool active = false,
  }) {
    final enabled = onTap != null;
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(7),
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(7),
          color: active
              ? widget.accent.withValues(alpha: 0.24)
              : const Color(0xFF161B26),
          border: Border.all(
            color: active
                ? widget.accent.withValues(alpha: 0.78)
                : Colors.white.withValues(alpha: enabled ? 0.14 : 0.06),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: Colors.white.withValues(alpha: enabled ? 0.88 : 0.34),
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _buildCanvasArea(VirtualPadPreset preset) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final maxH = constraints.maxHeight;
        // Fit strict 16:9 safe frame centered inside available landscape area
        const aspect = 16.0 / 9.0;
        double frameW = maxW;
        double frameH = frameW / aspect;
        if (frameH > maxH) {
          frameH = maxH;
          frameW = frameH * aspect;
        }
        final frameSize = Size(
          math.max(160.0, frameW - 12.0),
          math.max(90.0, frameH - 8.0),
        );

        return Center(
          child: Container(
            key: const ValueKey('vpad_editor_canvas'),
            width: frameSize.width,
            height: frameSize.height,
            decoration: BoxDecoration(
              color: const Color(0xFF0E131D),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  // 16:9 alignment grid
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _Grid16x9Painter(),
                    ),
                  ),

                  // Optional Monitor HUD reference tiles
                  if (_showHudGuides) ..._buildHudReferenceTiles(frameSize),

                  // All 17 Virtual Pad controls (draggable + tappable)
                  for (final id in VirtualControlId.values)
                    _buildDraggableControl(
                      cfg: preset.control(id),
                      frameSize: frameSize,
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildHudReferenceTiles(Size frameSize) {
    Widget hudTile({
      required _HudPreviewTile tile,
      required double left,
      required double top,
      required String label,
    }) {
      final selected = _selectedHudTile == tile;
      return Positioned(
        left: left,
        top: top,
        child: GestureDetector(
          onTap: () {
            setState(() {
              _selectedControl = null;
              _selectedHudTile = tile;
            });
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              color: const Color.fromRGBO(16, 19, 26, 0.72),
              border: Border.all(
                color: selected
                    ? widget.accent
                    : Colors.white.withValues(alpha: 0.18),
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.65),
                fontSize: 9.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ),
      );
    }

    return [
      hudTile(
        tile: _HudPreviewTile.toolbar,
        left: 8,
        top: 6,
        label: 'Toolbar',
      ),
      hudTile(
        tile: _HudPreviewTile.exit,
        left: math.max(8, frameSize.width - 44),
        top: 6,
        label: 'Exit',
      ),
      hudTile(
        tile: _HudPreviewTile.latency,
        left: 8,
        top: math.max(8, frameSize.height - 26),
        label: '12 ms',
      ),
    ];
  }

  Size _editorBaseSizeFor(VirtualControlId id, Size frameSize) {
    final unit = frameSize.height / 412.0;
    return switch (id) {
      VirtualControlId.leftStick => Size(112 * unit, 112 * unit),
      VirtualControlId.rightStick => Size(92 * unit, 92 * unit),
      VirtualControlId.cameraZone => Size(110 * unit, 54 * unit),
      VirtualControlId.dpad => Size(84 * unit, 84 * unit),
      VirtualControlId.centerRadialDpad => Size(30 * unit, 30 * unit),
      VirtualControlId.btnLt ||
      VirtualControlId.btnLb ||
      VirtualControlId.btnRb ||
      VirtualControlId.btnRt =>
        Size(60 * unit, 30 * unit),
      VirtualControlId.btnStart || VirtualControlId.btnSelect =>
        Size(50 * unit, 24 * unit),
      VirtualControlId.btnL3 || VirtualControlId.btnR3 =>
        Size(34 * unit, 34 * unit),
      _ => Size(46 * unit, 46 * unit),
    };
  }

  Widget _buildDraggableControl({
    required VirtualControlConfig cfg,
    required Size frameSize,
  }) {
    final base = _editorBaseSizeFor(cfg.id, frameSize);
    final w = math.max(24.0, base.width * cfg.scale);
    final h = math.max(20.0, base.height * cfg.scale);
    final cx = cfg.normX * frameSize.width;
    final cy = cfg.normY * frameSize.height;
    final selected = _selectedControl == cfg.id;

    final isCircle = cfg.id == VirtualControlId.leftStick ||
        cfg.id == VirtualControlId.rightStick ||
        cfg.id == VirtualControlId.centerRadialDpad ||
        cfg.id == VirtualControlId.btnA ||
        cfg.id == VirtualControlId.btnB ||
        cfg.id == VirtualControlId.btnX ||
        cfg.id == VirtualControlId.btnY ||
        cfg.id == VirtualControlId.btnL3 ||
        cfg.id == VirtualControlId.btnR3;

    return Positioned(
      left: cx - w / 2.0,
      top: cy - h / 2.0,
      width: w,
      height: h,
      child: GestureDetector(
        key: ValueKey('editor_ctrl_${cfg.id.name}'),
        onTap: () {
          setState(() {
            _selectedControl = cfg.id;
            _selectedHudTile = null;
          });
        },
        onPanStart: (_) {
          if (_selectedControl != cfg.id) {
            setState(() {
              _selectedControl = cfg.id;
              _selectedHudTile = null;
            });
          }
        },
        onPanUpdate: (details) {
          final nextX =
              (cfg.normX + details.delta.dx / frameSize.width).clamp(0.04, 0.96);
          final nextY =
              (cfg.normY + details.delta.dy / frameSize.height).clamp(0.04, 0.96);
          _ctrl.updateControl(cfg.copyWith(normX: nextX, normY: nextY));
        },
        child: Opacity(
          opacity: cfg.visible ? cfg.opacity.clamp(0.25, 1.0) : 0.22,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: isCircle ? BoxShape.circle : BoxShape.rectangle,
              borderRadius: isCircle ? null : BorderRadius.circular(8),
              color: selected
                  ? widget.accent.withValues(alpha: 0.32)
                  : const Color.fromRGBO(20, 26, 38, 0.72),
              border: Border.all(
                color: selected
                    ? widget.accent
                    : Colors.white.withValues(alpha: cfg.visible ? 0.32 : 0.16),
                width: selected ? 1.6 : 1.0,
              ),
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  cfg.id == VirtualControlId.centerRadialDpad
                      ? '+'
                      : cfg.displayLabel,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.92),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomInspector(VirtualControlConfig? cfg) {
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: const Color.fromRGBO(16, 19, 26, 0.94),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
        ),
      ),
      child: cfg == null
          ? Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _selectedHudTile != null
                    ? 'HUD reference tile (${_selectedHudTile!.name}). Adjust HUD placement in Monitor UI settings.'
                    : 'Tap any control to resize, adjust opacity, or remap.',
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.72),
                  fontSize: 12,
                ),
              ),
            )
          : Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        Text(
                          cfg.id.displayName,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),

                        // Visible toggle
                        Text(
                          'Show',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.70),
                            fontSize: 11.5,
                          ),
                        ),
                        Transform.scale(
                          scale: 0.76,
                          child: Switch(
                            key: const ValueKey('vpad_editor_visible_switch'),
                            value: cfg.visible,
                            onChanged: (v) {
                              HapticFeedback.selectionClick();
                              _ctrl.updateControl(cfg.copyWith(visible: v));
                            },
                          ),
                        ),

                        const SizedBox(width: 6),

                        // Size slider (60–180%)
                        _compactSlider(
                          label: 'Size',
                          valueText: '${(cfg.scale * 100).round()}%',
                          value: cfg.scale,
                          min: VirtualControlConfig.minScale,
                          max: VirtualControlConfig.maxScale,
                          onChanged: (v) =>
                              _ctrl.updateControl(cfg.copyWith(scale: v)),
                        ),

                        const SizedBox(width: 8),

                        // Opacity slider (15–100%)
                        _compactSlider(
                          label: 'Opacity',
                          valueText: '${(cfg.opacity * 100).round()}%',
                          value: cfg.opacity,
                          min: VirtualControlConfig.minOpacity,
                          max: VirtualControlConfig.maxOpacity,
                          onChanged: (v) =>
                              _ctrl.updateControl(cfg.copyWith(opacity: v)),
                        ),

                        if (cfg.id.isButton) ...[
                          const SizedBox(width: 8),
                          // Behavior selector (Hold | Toggle | Turbo)
                          for (final b in VirtualButtonBehavior.values) ...[
                            _behaviorChip(cfg, b),
                            const SizedBox(width: 4),
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),

                // Pinned Remap button (always 1-tap reachable!)
                OutlinedButton(
                  key: const ValueKey('vpad_editor_remap_btn'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: BorderSide(
                      color: widget.accent.withValues(alpha: 0.72),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    minimumSize: const Size(0, 30),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(7),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  onPressed: () => _openRemapDialog(cfg),
                  child: Text('Remap (${cfg.binding.label})'),
                ),
              ],
            ),
    );
  }

  Widget _behaviorChip(
    VirtualControlConfig cfg,
    VirtualButtonBehavior behavior,
  ) {
    final selected = cfg.behavior == behavior;
    final label = switch (behavior) {
      VirtualButtonBehavior.hold => 'Hold',
      VirtualButtonBehavior.toggle => 'Toggle',
      VirtualButtonBehavior.turbo => 'Turbo',
    };
    return InkWell(
      onTap: () {
        HapticFeedback.selectionClick();
        _ctrl.updateControl(cfg.copyWith(behavior: behavior));
      },
      borderRadius: BorderRadius.circular(6),
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          color: selected
              ? widget.accent.withValues(alpha: 0.30)
              : const Color(0xFF161B26),
          border: Border.all(
            color: selected
                ? widget.accent
                : Colors.white.withValues(alpha: 0.14),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: Colors.white.withValues(alpha: selected ? 1.0 : 0.72),
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _compactSlider({
    required String label,
    required String valueText,
    required double value,
    required double min,
    required double max,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.70),
            fontSize: 11.5,
          ),
        ),
        SizedBox(
          width: 92,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2.5,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              activeTrackColor: widget.accent,
              thumbColor: widget.accent,
              inactiveTrackColor: Colors.white.withValues(alpha: 0.18),
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChangeStart: (_) => HapticFeedback.selectionClick(),
              onChanged: (v) {
                final span = (max - min).abs();
                final prevBucket = span > 0 ? (((value - min) / span) * 20).round() : 0;
                final nextBucket = span > 0 ? (((v - min) / span) * 20).round() : 0;
                if (nextBucket != prevBucket) {
                  HapticFeedback.selectionClick();
                }
                onChanged(v);
              },
            ),
          ),
        ),
        SizedBox(
          width: 36,
          child: Text(
            valueText,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProSettingsDrawer(VirtualPadSettings settings) {
    Widget switchRow(String title, bool value, ValueChanged<bool> onChanged) {
      return SizedBox(
        height: 36,
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.88),
                  fontSize: 12,
                ),
              ),
            ),
            Transform.scale(
              scale: 0.76,
              child: Switch(
                value: value,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  onChanged(v);
                },
              ),
            ),
          ],
        ),
      );
    }

    Widget sliderRow({
      required String title,
      required String valueText,
      required double value,
      required double min,
      required double max,
      required ValueChanged<double> onChanged,
    }) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.78),
                    fontSize: 11.5,
                  ),
                ),
              ),
              Text(
                valueText,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2.5,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
              activeTrackColor: widget.accent,
              thumbColor: widget.accent,
              inactiveTrackColor: Colors.white.withValues(alpha: 0.16),
            ),
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              onChangeStart: (_) => HapticFeedback.selectionClick(),
              onChanged: (v) {
                final span = (max - min).abs();
                final prevBucket = span > 0 ? (((value - min) / span) * 20).round() : 0;
                final nextBucket = span > 0 ? (((v - min) / span) * 20).round() : 0;
                if (nextBucket != prevBucket) {
                  HapticFeedback.selectionClick();
                }
                onChanged(v);
              },
            ),
          ),
        ],
      );
    }

    return Container(
      key: const ValueKey('vpad_editor_pro_settings_drawer'),
      decoration: BoxDecoration(
        color: const Color.fromRGBO(16, 19, 26, 0.96),
        border: Border(
          left: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
        ),
      ),
      child: Column(
        children: [
          Container(
            height: 38,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
              ),
            ),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Pro Settings',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Close settings',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  icon: const Icon(Icons.close, size: 16, color: Colors.white70),
                  onPressed: () => setState(() => _showProSettings = false),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              children: [
                Text(
                  'Shoulder mode',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.78),
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<String>(
                    key: const ValueKey('vpad_editor_shoulder_mode'),
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment<String>(
                        value: VirtualPadSettings.shoulderModeNormal,
                        label: Text('Standard (4)'),
                      ),
                      ButtonSegment<String>(
                        value: VirtualPadSettings.shoulderModeSlide,
                        label: Text('Slide (2)'),
                      ),
                    ],
                    selected: <String>{settings.shoulderMode},
                    onSelectionChanged: (set) {
                      HapticFeedback.selectionClick();
                      _ctrl.updateSettings(
                        settings.copyWith(shoulderMode: set.first),
                      );
                    },
                    style: ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      textStyle: WidgetStateProperty.all(
                        const TextStyle(fontSize: 11, fontWeight: FontWeight.w500),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                switchRow(
                  'Floating left stick',
                  settings.floatingLeftStick,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(floatingLeftStick: v),
                  ),
                ),
                switchRow(
                  'Right camera look',
                  settings.rightCameraLookEnabled,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(rightCameraLookEnabled: v),
                  ),
                ),
                switchRow(
                  'Camera uses mouse delta',
                  settings.cameraLookUsesMouse,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(cameraLookUsesMouse: v),
                  ),
                ),
                switchRow(
                  'Auto-dim on idle',
                  settings.autoDimOnIdle,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(autoDimOnIdle: v),
                  ),
                ),
                switchRow(
                  'Auto-hide with gamepad',
                  settings.autoHideWithPhysicalGamepad,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(autoHideWithPhysicalGamepad: v),
                  ),
                ),
                switchRow(
                  'Haptic feedback',
                  settings.hapticEnabled,
                  (v) => _ctrl.updateSettings(
                    settings.copyWith(hapticEnabled: v),
                  ),
                ),
                const SizedBox(height: 8),
                sliderRow(
                  title: 'Stick deadzone',
                  valueText: '${(settings.deadzone * 100).round()}%',
                  value: settings.deadzone,
                  min: VirtualPadSettings.minDeadzone,
                  max: VirtualPadSettings.maxDeadzone,
                  onChanged: (v) =>
                      _ctrl.updateSettings(settings.copyWith(deadzone: v)),
                ),
                sliderRow(
                  title: 'Camera sensitivity',
                  valueText: '${settings.cameraSensitivity.toStringAsFixed(2)}x',
                  value: settings.cameraSensitivity,
                  min: VirtualPadSettings.minCameraSensitivity,
                  max: VirtualPadSettings.maxCameraSensitivity,
                  onChanged: (v) => _ctrl.updateSettings(
                    settings.copyWith(cameraSensitivity: v),
                  ),
                ),
                sliderRow(
                  title: 'Global opacity',
                  valueText: '${(settings.globalOpacity * 100).round()}%',
                  value: settings.globalOpacity,
                  min: VirtualPadSettings.minGlobalOpacity,
                  max: VirtualPadSettings.maxGlobalOpacity,
                  onChanged: (v) => _ctrl.updateSettings(
                    settings.copyWith(globalOpacity: v),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Grid16x9Painter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.06)
      ..strokeWidth = 0.8;
    final centerPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.14)
      ..strokeWidth = 1.0;

    // 16 vertical columns, 9 horizontal rows
    for (int i = 1; i < 16; i++) {
      final x = size.width * (i / 16.0);
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        i == 8 ? centerPaint : gridPaint,
      );
    }
    for (int j = 1; j < 9; j++) {
      final y = size.height * (j / 9.0);
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        j == 4 ? centerPaint : gridPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
