import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'glass_dialog.dart';

/// Displays a sleek 4-second Double-Bezel Warm Charcoal Matte Undo toast bar
/// so swipe and destructive actions are always safely reversible in 1 tap.
void showUndoBar(
  BuildContext context, {
  required String message,
  required VoidCallback onUndo,
  Duration duration = const Duration(seconds: 4),
  String actionLabel = 'Urungkan',
  IconData icon = Icons.delete_outline_rounded,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final accent = Theme.of(context).colorScheme.primary;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      duration: duration,
      behavior: SnackBarBehavior.floating,
      backgroundColor: Colors.transparent,
      elevation: 0,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      padding: EdgeInsets.zero,
      content: Container(
        padding: const EdgeInsets.all(3.5),
        decoration: BoxDecoration(
          color: GlassDialogTokens.bezelWell,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: GlassDialogTokens.outerRim, width: 1.0),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.48),
              blurRadius: 18,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Container(
          padding: const EdgeInsets.fromLTRB(13, 9, 8, 9),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                GlassDialogTokens.surfaceTop,
                GlassDialogTokens.surfaceBase,
                GlassDialogTokens.surfaceBottom,
              ],
            ),
            borderRadius: BorderRadius.circular(14.5),
            border: Border.all(
              color: const Color(0xFFFFF7EB).withValues(alpha: 0.14),
              width: 0.9,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, size: 16, color: accent),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  message,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: GlassDialogTokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: accent,
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () {
                  HapticFeedback.selectionClick();
                  messenger.hideCurrentSnackBar();
                  onUndo();
                },
                child: Text(
                  actionLabel,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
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
