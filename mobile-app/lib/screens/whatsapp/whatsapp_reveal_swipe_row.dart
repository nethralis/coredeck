import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

/// Coordinates open swipe rows so at most ONE chat row stays revealed at a time.
class WhatsAppSwipeCoordinator extends ChangeNotifier {
  String? _openRowId;

  String? get openRowId => _openRowId;
  bool get hasOpenRow => _openRowId != null;

  void claimDrag(String rowId) {
    if (_openRowId != null && _openRowId != rowId) {
      _openRowId = null;
      notifyListeners();
    }
  }

  void setOpen(String rowId) {
    if (_openRowId == rowId) return;
    _openRowId = rowId;
    notifyListeners();
  }

  void closeIfOpen(String rowId) {
    if (_openRowId == rowId) {
      _openRowId = null;
      notifyListeners();
    }
  }

  void closeAll() {
    if (_openRowId == null) return;
    _openRowId = null;
    notifyListeners();
  }
}

class WhatsAppSwipeAction {
  final Key? key;
  final IconData icon;
  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final VoidCallback onTap;

  const WhatsAppSwipeAction({
    this.key,
    required this.icon,
    required this.label,
    required this.backgroundColor,
    this.foregroundColor = const Color(0xFFEDE6DA),
    required this.onTap,
  });
}

/// Custom 120fps spring-driven 2-button reveal swipe row for WhatsApp chats:
/// - Swipe Right -> reveals 2 persistent left actions (e.g. Pin/Unpin + Read/Unread)
/// - Swipe Left -> reveals 2 persistent right actions (e.g. Mute/Unmute + Archive/Unarchive)
/// - Interruptible SpringSimulation settle + velocity momentum + rubber-band overscroll damping
/// - Subtle haptic tick when crossing open threshold
/// - Enforces single-open row via [WhatsAppSwipeCoordinator]
/// - Solid matte rows inside scrolling lists (120fps).
class WhatsAppRevealSwipeRow extends StatefulWidget {
  final String rowId;
  final WhatsAppSwipeCoordinator coordinator;
  final List<WhatsAppSwipeAction> leftActions;
  final List<WhatsAppSwipeAction> rightActions;
  final double actionWidth;
  final VoidCallback? onTapForeground;
  final VoidCallback? onLongPressForeground;
  final Widget child;

  const WhatsAppRevealSwipeRow({
    super.key,
    required this.rowId,
    required this.coordinator,
    required this.leftActions,
    required this.rightActions,
    this.actionWidth = 74.0,
    this.onTapForeground,
    this.onLongPressForeground,
    required this.child,
  });

  @override
  State<WhatsAppRevealSwipeRow> createState() => _WhatsAppRevealSwipeRowState();
}

class _WhatsAppRevealSwipeRowState extends State<WhatsAppRevealSwipeRow>
    with SingleTickerProviderStateMixin {
  static const _spring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 32.0,
  );
  static const double _openThreshold = 54.0;
  static const double _flickVelocity = 320.0;

  late final AnimationController _offsetCtrl;
  bool _crossedThreshold = false;
  bool _dragging = false;

  double get _leftExtent => widget.leftActions.length * widget.actionWidth;
  double get _rightExtent => widget.rightActions.length * widget.actionWidth;

  @override
  void initState() {
    super.initState();
    _offsetCtrl = AnimationController.unbounded(vsync: this, value: 0.0);
    widget.coordinator.addListener(_onCoordinatorChanged);
  }

  @override
  void didUpdateWidget(covariant WhatsAppRevealSwipeRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coordinator != widget.coordinator) {
      oldWidget.coordinator.removeListener(_onCoordinatorChanged);
      widget.coordinator.addListener(_onCoordinatorChanged);
    }
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_onCoordinatorChanged);
    _offsetCtrl.dispose();
    super.dispose();
  }

  void _onCoordinatorChanged() {
    if (!mounted || _dragging) return;
    if (widget.coordinator.openRowId != widget.rowId && _offsetCtrl.value.abs() > 0.5) {
      _springTo(0.0);
    }
  }

  void _springTo(double target, {double velocity = 0.0}) {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _offsetCtrl.value = target;
      return;
    }
    final sim = SpringSimulation(_spring, _offsetCtrl.value, target, velocity);
    _offsetCtrl.animateWith(sim);
  }

  void _onDragStart(DragStartDetails details) {
    _dragging = true;
    _offsetCtrl.stop();
    widget.coordinator.claimDrag(widget.rowId);
    _crossedThreshold = _offsetCtrl.value.abs() >= _openThreshold;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0.0;
    if (delta == 0.0) return;

    final current = _offsetCtrl.value;
    var next = current + delta;

    // Apply smooth rubber-band damping past full action reveal instead of hard stop
    if (next > _leftExtent) {
      final overflow = next - _leftExtent;
      next = _leftExtent + overflow * 0.25;
      if (_leftExtent == 0) next = 0;
    } else if (next < -_rightExtent) {
      final overflow = next + _rightExtent;
      next = -_rightExtent + overflow * 0.25;
      if (_rightExtent == 0) next = 0;
    }

    _offsetCtrl.value = next;

    final nowCrossed = next.abs() >= _openThreshold;
    if (nowCrossed && !_crossedThreshold) {
      HapticFeedback.selectionClick();
    }
    _crossedThreshold = nowCrossed;
  }

  void _onDragEnd(DragEndDetails details) {
    _dragging = false;
    final current = _offsetCtrl.value;
    final vx = details.primaryVelocity ?? 0.0;
    double target = 0.0;

    if (current > 0 && _leftExtent > 0) {
      if (vx < -_flickVelocity) {
        target = 0.0;
      } else if (current >= _openThreshold || vx > _flickVelocity) {
        target = _leftExtent;
      }
    } else if (current < 0 && _rightExtent > 0) {
      if (vx > _flickVelocity) {
        target = 0.0;
      } else if (current.abs() >= _openThreshold || vx < -_flickVelocity) {
        target = -_rightExtent;
      }
    }

    if (target != 0.0) {
      widget.coordinator.setOpen(widget.rowId);
    } else {
      widget.coordinator.closeIfOpen(widget.rowId);
    }
    _springTo(target, velocity: vx.clamp(-1400.0, 1400.0));
  }

  void _onDragCancel() {
    _dragging = false;
    if (_offsetCtrl.value.abs() >= _openThreshold) {
      final target = _offsetCtrl.value > 0 ? _leftExtent : -_rightExtent;
      widget.coordinator.setOpen(widget.rowId);
      _springTo(target);
    } else {
      widget.coordinator.closeIfOpen(widget.rowId);
      _springTo(0.0);
    }
  }

  void _handleForegroundTap() {
    if (_offsetCtrl.value.abs() > 2.0) {
      widget.coordinator.closeIfOpen(widget.rowId);
      _springTo(0.0);
      return;
    }
    if (widget.coordinator.hasOpenRow) {
      widget.coordinator.closeAll();
      return;
    }
    widget.onTapForeground?.call();
  }

  void _triggerAction(WhatsAppSwipeAction action) {
    HapticFeedback.lightImpact();
    widget.coordinator.closeIfOpen(widget.rowId);
    _springTo(0.0);
    action.onTap();
  }

  Widget _buildActionStrip({
    required List<WhatsAppSwipeAction> actions,
    required double revealWidth,
    required double maxExtent,
    required Alignment alignment,
  }) {
    if (revealWidth <= 0.5 || actions.isEmpty) {
      return const SizedBox.shrink();
    }
    final progress = (revealWidth / maxExtent).clamp(0.0, 1.0);
    final scale = 0.92 + 0.08 * progress;

    return Positioned.fill(
      child: Align(
        alignment: alignment,
        child: ClipRect(
          child: SizedBox(
            width: revealWidth.clamp(0.0, maxExtent + 48.0),
            height: double.infinity,
            child: Row(
              children: [
                for (final action in actions)
                  Expanded(
                    child: Material(
                      color: action.backgroundColor,
                      child: InkWell(
                        key: action.key,
                        onTap: () => _triggerAction(action),
                        child: Opacity(
                          opacity: progress.clamp(0.25, 1.0),
                          child: Transform.scale(
                            scale: scale,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(action.icon, size: 19, color: action.foregroundColor),
                                  const SizedBox(height: 4),
                                  Text(
                                    action.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                      color: action.foregroundColor,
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
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: _onDragStart,
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      onHorizontalDragCancel: _onDragCancel,
      child: AnimatedBuilder(
        animation: _offsetCtrl,
        child: Material(
          color: const Color(0xFF0A0D12),
          child: InkWell(
            onTap: _handleForegroundTap,
            onLongPress: () {
              if (_offsetCtrl.value.abs() > 2.0) {
                widget.coordinator.closeIfOpen(widget.rowId);
                _springTo(0.0);
                return;
              }
              widget.onLongPressForeground?.call();
            },
            splashColor: Colors.white.withValues(alpha: 0.05),
            highlightColor: Colors.white.withValues(alpha: 0.03),
            child: widget.child,
          ),
        ),
        builder: (context, child) {
          final offset = _offsetCtrl.value;
          return ClipRect(
            child: Stack(
              children: [
                if (offset > 0.5)
                  _buildActionStrip(
                    actions: widget.leftActions,
                    revealWidth: offset,
                    maxExtent: _leftExtent,
                    alignment: Alignment.centerLeft,
                  ),
                if (offset < -0.5)
                  _buildActionStrip(
                    actions: widget.rightActions,
                    revealWidth: -offset,
                    maxExtent: _rightExtent,
                    alignment: Alignment.centerRight,
                  ),
                Transform.translate(
                  offset: Offset(offset, 0),
                  child: child,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Smooth spring swipe-to-reply wrapper for chat room message rows.
/// Dragging right reveals a circular reply indicator, triggers light haptic feedback
/// at the reply threshold, calls [onReply], and springs cleanly back to rest.
class WhatsAppSwipeToReply extends StatefulWidget {
  final VoidCallback onReply;
  final Color accentColor;
  final Widget child;

  const WhatsAppSwipeToReply({
    super.key,
    required this.onReply,
    required this.accentColor,
    required this.child,
  });

  @override
  State<WhatsAppSwipeToReply> createState() => _WhatsAppSwipeToReplyState();
}

class _WhatsAppSwipeToReplyState extends State<WhatsAppSwipeToReply>
    with SingleTickerProviderStateMixin {
  static const _spring = SpringDescription(
    mass: 1.0,
    stiffness: 460.0,
    damping: 30.0,
  );
  static const double _triggerThreshold = 46.0;
  static const double _maxPull = 68.0;

  late final AnimationController _dxCtrl;
  bool _triggeredHaptic = false;

  @override
  void initState() {
    super.initState();
    _dxCtrl = AnimationController.unbounded(vsync: this, value: 0.0);
  }

  @override
  void dispose() {
    _dxCtrl.dispose();
    super.dispose();
  }

  void _springBack() {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _dxCtrl.value = 0.0;
      return;
    }
    final sim = SpringSimulation(_spring, _dxCtrl.value, 0.0, 0.0);
    _dxCtrl.animateWith(sim);
  }

  void _onDragStart(DragStartDetails details) {
    _dxCtrl.stop();
    _triggeredHaptic = false;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0.0;
    if (delta == 0.0) return;

    var next = _dxCtrl.value + delta;
    if (next < 0) next = 0;
    if (next > _maxPull) {
      next = _maxPull + (next - _maxPull) * 0.2;
    }
    _dxCtrl.value = next;

    if (next >= _triggerThreshold && !_triggeredHaptic) {
      _triggeredHaptic = true;
      HapticFeedback.lightImpact();
    }
  }

  void _onDragEnd(DragEndDetails details) {
    final vx = details.primaryVelocity ?? 0.0;
    final shouldReply = _dxCtrl.value >= _triggerThreshold || (_dxCtrl.value > 24 && vx > 400);
    if (shouldReply) {
      if (!_triggeredHaptic) {
        HapticFeedback.lightImpact();
      }
      widget.onReply();
    }
    _springBack();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: _onDragStart,
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      onHorizontalDragCancel: _springBack,
      child: AnimatedBuilder(
        animation: _dxCtrl,
        child: widget.child,
        builder: (context, child) {
          final dx = _dxCtrl.value;
          final progress = (dx / _triggerThreshold).clamp(0.0, 1.0);
          return Stack(
            alignment: Alignment.centerLeft,
            children: [
              if (dx > 2.0)
                Positioned(
                  left: 10,
                  child: Opacity(
                    opacity: progress,
                    child: Transform.scale(
                      scale: 0.85 + 0.15 * progress,
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: widget.accentColor.withValues(alpha: progress >= 1.0 ? 0.26 : 0.14),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: widget.accentColor.withValues(alpha: progress >= 1.0 ? 0.65 : 0.25),
                            width: 1,
                          ),
                        ),
                        child: Icon(
                          Icons.reply_rounded,
                          size: 16,
                          color: widget.accentColor,
                        ),
                      ),
                    ),
                  ),
                ),
              Transform.translate(
                offset: Offset(dx, 0),
                child: child,
              ),
            ],
          );
        },
      ),
    );
  }
}
