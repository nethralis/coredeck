import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Displays a sleek 4-second Undo bar (e.g. "Dihapus · Urungkan", "Diarsipkan · Batal")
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
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      duration: duration,
      behavior: SnackBarBehavior.floating,
      backgroundColor: const Color(0xFF181D27),
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.12), width: 0.9),
      ),
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      content: Row(
        children: [
          Icon(icon, size: 16, color: const Color(0xFFF1F5F9)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: Color(0xFFF1F5F9),
              ),
            ),
          ),
        ],
      ),
      action: SnackBarAction(
        label: actionLabel,
        onPressed: () {
          HapticFeedback.selectionClick();
          onUndo();
        },
      ),
    ),
  );
}
