import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/apps_service.dart';
import '../core/audio_routing_controller.dart';
import '../core/clipdrop_service.dart';
import '../core/connection_manager.dart';
import '../core/deck_service.dart';
import '../core/jarvis_controller.dart';
import '../core/phone_mic_controller.dart';
import '../core/quick_access_prefs.dart';
import '../core/ui_style_prefs.dart';
import '../screens/deck/audio_mixer_sheet.dart';
import '../screens/deck/touchpad_screen.dart';
import '../screens/deck/window_manager_sheet.dart';
import '../screens/media/second_screen_page.dart';
import 'glass_surface.dart';

class FloatingQuickAccessOverlay extends StatefulWidget {
  final ConnectionManager connectionManager;
  final QuickAccessController controller;
  final AudioRoutingController? audioRoutingController;
  final JarvisController? jarvisController;
  final PhoneMicController? phoneMicController;
  final AppsService? appsService;
  final DeckService? deckService;

  const FloatingQuickAccessOverlay({
    super.key,
    required this.connectionManager,
    required this.controller,
    this.audioRoutingController,
    this.jarvisController,
    this.phoneMicController,
    this.appsService,
    this.deckService,
  });

  @override
  State<FloatingQuickAccessOverlay> createState() => _FloatingQuickAccessOverlayState();
}

class _FloatingQuickAccessOverlayState extends State<FloatingQuickAccessOverlay>
    with TickerProviderStateMixin {
  static const double _btnSize = 52.0;
  static const double _edgeMargin = 14.0;
  static const double _navClearance = 78.0;

  late final AnimationController _snapCtrl;
  late final AnimationController _menuCtrl;
  late final Animation<double> _menuScale;
  late final Animation<double> _menuFade;

  final ValueNotifier<Offset?> _livePos = ValueNotifier<Offset?>(null);
  Animation<Offset>? _snapAnim;
  bool _isDragging = false;
  bool _expanded = false;
  Size _lastViewport = Size.zero;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 340),
    )..addListener(() {
        if (_snapAnim != null) {
          _livePos.value = _snapAnim!.value;
        }
      });

    _menuCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 210),
    );
    _menuScale = Tween<double>(begin: 0.88, end: 1.0).animate(
      CurvedAnimation(parent: _menuCtrl, curve: Curves.easeOutCubic),
    );
    _menuFade = CurvedAnimation(parent: _menuCtrl, curve: Curves.easeOut);

    widget.controller.addListener(_onControllerResetOrUpdate);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerResetOrUpdate);
    _snapCtrl.dispose();
    _menuCtrl.dispose();
    _livePos.dispose();
    super.dispose();
  }

  void _onControllerResetOrUpdate() {
    if (!_isDragging && !_snapCtrl.isAnimating && _lastViewport != Size.zero) {
      _livePos.value = null;
    }
  }

  void _setExpanded(bool open) {
    if (_expanded == open) return;
    setState(() => _expanded = open);
    if (open) {
      _menuCtrl.forward(from: 0);
    } else {
      _menuCtrl.reverse();
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1500)),
    );
  }

  Future<void> _executeAction(QuickAccessActionId actionId) async {
    _setExpanded(false);
    HapticFeedback.selectionClick();

    if (!widget.connectionManager.status.isOnline) {
      _snack('PC sedang offline. Hubungkan via USB atau LAN dulu.');
      return;
    }

    final deckService = widget.deckService ?? DeckService(widget.connectionManager);
    try {
      switch (actionId) {
        case QuickAccessActionId.touchpad:
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => TouchpadScreen(deckService: deckService)),
          );
          break;

        case QuickAccessActionId.micMute:
          final muted = await deckService.toggleMicMute(toggle: true);
          _snack(muted ? 'Mikrofon PC di-mute' : 'Mikrofon PC aktif');
          break;

        case QuickAccessActionId.screenshot:
          _snack('Mengambil screenshot PC...');
          final clipService = ClipDropService(widget.connectionManager);
          final bytes = await clipService.captureScreenshot();
          final dir = await getTemporaryDirectory();
          final file = File(
            '${dir.path}/coredeck_quick_ss_${DateTime.now().millisecondsSinceEpoch}.jpg',
          );
          await file.writeAsBytes(bytes, flush: true);
          await Share.shareXFiles([XFile(file.path)], text: 'CoreDeck PC Screenshot');
          break;

        case QuickAccessActionId.windows:
          await showWindowManagerSheet(context, deckService);
          break;

        case QuickAccessActionId.lockPc:
          await deckService.sendPowerAction('lock');
          _snack('Windows dikunci.');
          break;

        case QuickAccessActionId.audioMixer:
          await showAudioMixerSheet(context, deckService);
          break;

        case QuickAccessActionId.secondScreen:
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => SecondScreenPage(
                connectionManager: widget.connectionManager,
                audioRoutingController: widget.audioRoutingController,
                jarvisController: widget.jarvisController,
                phoneMicController: widget.phoneMicController,
              ),
            ),
          );
          break;

        case QuickAccessActionId.playPause:
          final appsService = widget.appsService ?? AppsService(widget.connectionManager);
          RefrytSnapshot? refrytSnap;
          try {
            refrytSnap = await appsService
                .getRefrytSnapshot()
                .timeout(const Duration(milliseconds: 1200));
          } catch (_) {
            refrytSnap = null;
          }

          if (refrytSnap != null && refrytSnap.isRunning) {
            final res = await appsService.refrytControl('play_pause');
            if (res.ok) {
              _snack(refrytSnap.isPlaying ? 'Refryt Dijeda' : 'Refryt Diputar');
            } else {
              _snack(res.message.isNotEmpty ? res.message : 'Refryt Play/Pause');
            }
          } else {
            deckService.sendKeyboardCombo(const ['MEDIA_PLAY_PAUSE']);
            _snack('Media Play/Pause dikirim');
          }
          break;
      }
    } catch (e) {
      _snack('Gagal: $e');
    }
  }

  Rect _dragBounds(Size viewport, EdgeInsets safePadding) {
    final minX = _edgeMargin;
    final maxX = (viewport.width - _btnSize - _edgeMargin).clamp(minX, viewport.width);
    final minY = safePadding.top + 12.0;
    final maxY = (viewport.height - safePadding.bottom - _navClearance - _btnSize)
        .clamp(minY, viewport.height);
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  Offset _positionFromSaved(Rect bounds) {
    final x = bounds.left + widget.controller.normX * (bounds.width);
    final y = bounds.top + widget.controller.normY * (bounds.height);
    return Offset(
      x.clamp(bounds.left, bounds.right),
      y.clamp(bounds.top, bounds.bottom),
    );
  }

  void _animateEdgeSnap(Offset current, Rect bounds, Offset velocityPxPerSec) {
    // Factor in slight fling momentum so flicking toward the opposite edge feels natural
    final projectedX = current.dx + (velocityPxPerSec.dx * 0.08);
    final snapRight = (projectedX + _btnSize / 2) >= (_lastViewport.width / 2);
    final targetX = snapRight ? bounds.right : bounds.left;
    final targetY = (current.dy + velocityPxPerSec.dy * 0.04).clamp(bounds.top, bounds.bottom);
    final target = Offset(targetX, targetY);

    _snapAnim = Tween<Offset>(begin: current, end: target).animate(
      CurvedAnimation(
        parent: _snapCtrl,
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      ),
    );

    _snapCtrl.forward(from: 0).whenComplete(() {
      if (!mounted) return;
      HapticFeedback.selectionClick();
      final normX = snapRight ? 1.0 : 0.0;
      final normY = bounds.height > 0 ? ((target.dy - bounds.top) / bounds.height) : 1.0;
      widget.controller.setNormalizedPosition(normX, normY);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([widget.controller, widget.connectionManager]),
      builder: (context, _) {
        if (!widget.controller.enabled || !widget.connectionManager.isPaired) {
          return const SizedBox.shrink();
        }

        final media = MediaQuery.of(context);
        final viewport = media.size;
        _lastViewport = viewport;
        final bounds = _dragBounds(viewport, media.padding);
        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;
        final accent = theme.colorScheme.primary;
        final online = widget.connectionManager.status.isOnline;
        final actions = widget.controller.actions;

        return ValueListenableBuilder<Offset?>(
          valueListenable: _livePos,
          builder: (context, live, _) {
            final pos = live ?? _positionFromSaved(bounds);
            final clamped = Offset(
              pos.dx.clamp(bounds.left, bounds.right),
              pos.dy.clamp(bounds.top, bounds.bottom),
            );

            final onRightSide = (clamped.dx + _btnSize / 2) >= viewport.width / 2;
            final openUpward = (clamped.dy + _btnSize / 2) > viewport.height * 0.45;
            final alignment = Alignment(
              onRightSide ? 1.0 : -1.0,
              openUpward ? 1.0 : -1.0,
            );

            return Stack(
              children: [
                // Dismiss backdrop when expanded
                if (_expanded)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _setExpanded(false),
                      child: FadeTransition(
                        opacity: _menuFade,
                        child: Container(
                          color: Colors.black.withValues(alpha: isDark ? 0.40 : 0.16),
                        ),
                      ),
                    ),
                  ),

                // Clean Popup Menu Card (static chrome: RepaintBoundary + GlassSurface blur)
                if (_expanded)
                  Positioned(
                    left: onRightSide ? null : clamped.dx,
                    right: onRightSide ? (viewport.width - clamped.dx - _btnSize) : null,
                    top: openUpward ? null : (clamped.dy + _btnSize + 10),
                    bottom: openUpward ? (viewport.height - clamped.dy + 10) : null,
                    child: FadeTransition(
                      opacity: _menuFade,
                      child: ScaleTransition(
                        scale: _menuScale,
                        alignment: alignment,
                        child: Material(
                          color: Colors.transparent,
                          child: SizedBox(
                            width: 224,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: viewport.height * 0.56),
                              child: GlassSurface(
                                enableBlur: UiStyleController.instance.isGlass,
                                blurSigma: 18,
                                borderRadius: BorderRadius.circular(18),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(14, 11, 12, 9),
                                      child: Row(
                                        children: [
                                          Text(
                                            'Quick Access',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: 0.1,
                                              color: theme.colorScheme.secondary,
                                            ),
                                          ),
                                          const Spacer(),
                                          Container(
                                            width: 7,
                                            height: 7,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: online ? accent : theme.colorScheme.secondary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Divider(height: 1, color: theme.dividerColor.withValues(alpha: 0.6)),
                                    Flexible(
                                      child: ListView.separated(
                                        shrinkWrap: true,
                                        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
                                        itemCount: actions.length,
                                        separatorBuilder: (_, __) => const SizedBox(height: 2),
                                        itemBuilder: (_, idx) {
                                          final meta = quickAccessMetaFor(actions[idx]);
                                          final displayLabel = meta.id == QuickAccessActionId.secondScreen
                                              ? 'Monitor'
                                              : meta.label;
                                          return InkWell(
                                            borderRadius: BorderRadius.circular(11),
                                            onTap: () => _executeAction(meta.id),
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                              child: Row(
                                                children: [
                                                  Container(
                                                    width: 30,
                                                    height: 30,
                                                    decoration: BoxDecoration(
                                                      color: (online ? accent : theme.colorScheme.secondary)
                                                          .withValues(alpha: isDark ? 0.16 : 0.12),
                                                      borderRadius: BorderRadius.circular(9),
                                                    ),
                                                    child: Icon(
                                                      meta.icon,
                                                      size: 16,
                                                      color: online ? accent : theme.colorScheme.secondary,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Expanded(
                                                    child: Text(
                                                      displayLabel,
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontSize: 12.5,
                                                        fontWeight: FontWeight.w600,
                                                        color: online ? null : theme.colorScheme.secondary,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                // Free-Draggable Floating Orb Button
                Positioned(
                  left: clamped.dx,
                  top: clamped.dy,
                  child: GestureDetector(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _setExpanded(!_expanded);
                    },
                    onPanStart: (_) {
                      HapticFeedback.lightImpact();
                      _snapCtrl.stop();
                      if (_expanded) _setExpanded(false);
                      setState(() => _isDragging = true);
                      _livePos.value = clamped;
                    },
                    onPanUpdate: (d) {
                      final cur = _livePos.value ?? clamped;
                      _livePos.value = Offset(
                        (cur.dx + d.delta.dx).clamp(bounds.left, bounds.right),
                        (cur.dy + d.delta.dy).clamp(bounds.top, bounds.bottom),
                      );
                    },
                    onPanEnd: (d) {
                      setState(() => _isDragging = false);
                      final cur = _livePos.value ?? clamped;
                      _animateEdgeSnap(cur, bounds, d.velocity.pixelsPerSecond);
                    },
                    child: AnimatedScale(
                      scale: _isDragging ? 1.08 : 1.0,
                      duration: const Duration(milliseconds: 140),
                      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        width: _btnSize,
                        height: _btnSize,
                        decoration: BoxDecoration(
                          color: _expanded
                              ? accent
                              : theme.colorScheme.surface.withValues(alpha: 0.96),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: _expanded || _isDragging
                                ? accent
                                : (online
                                    ? accent.withValues(alpha: 0.65)
                                    : theme.dividerColor),
                            width: _expanded || _isDragging ? 2.0 : 1.4,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                alpha: _isDragging
                                    ? (isDark ? 0.62 : 0.24)
                                    : (isDark ? 0.42 : 0.14),
                              ),
                              blurRadius: _isDragging ? 24 : 14,
                              spreadRadius: _isDragging ? 2 : 0,
                              offset: Offset(0, _isDragging ? 10 : 5),
                            ),
                            if (_expanded || _isDragging || online)
                              BoxShadow(
                                color: accent.withValues(
                                  alpha: _isDragging
                                      ? (isDark ? 0.34 : 0.22)
                                      : (isDark ? 0.18 : 0.10),
                                ),
                                blurRadius: _isDragging ? 20 : 12,
                                spreadRadius: 0,
                              ),
                          ],
                        ),
                        child: Center(
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 180),
                            transitionBuilder: (child, anim) => RotationTransition(
                              turns: Tween<double>(begin: 0.75, end: 1.0).animate(anim),
                              child: FadeTransition(opacity: anim, child: child),
                            ),
                            child: Icon(
                              _expanded ? Icons.close_rounded : Icons.widgets_rounded,
                              key: ValueKey(_expanded),
                              size: 22,
                              color: _expanded
                                  ? theme.colorScheme.onPrimary
                                  : (online ? accent : theme.colorScheme.secondary),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
