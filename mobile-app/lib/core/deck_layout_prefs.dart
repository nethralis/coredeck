import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Tile display sizes supported for both Bento tiles and Shortcut Pad tiles.
enum DeckTileSize {
  compact,
  medium,
  large,
}

extension DeckTileSizeExt on DeckTileSize {
  String get badgeLabel => switch (this) {
        DeckTileSize.compact => 'S',
        DeckTileSize.medium => 'M',
        DeckTileSize.large => 'L',
      };

  DeckTileSize get next => switch (this) {
        DeckTileSize.compact => DeckTileSize.medium,
        DeckTileSize.medium => DeckTileSize.large,
        DeckTileSize.large => DeckTileSize.compact,
      };

  static DeckTileSize parse(String? raw, {DeckTileSize fallback = DeckTileSize.compact}) {
    final normalized = (raw ?? '').trim().toLowerCase();
    for (final v in DeckTileSize.values) {
      if (v.name == normalized) return v;
    }
    return fallback;
  }
}

/// Canonical Bento tile identifiers for CoreDeck v0.18.0 Deck grid.
class DeckBentoIds {
  static const String monitor = 'monitor';
  static const String audio = 'audio';
  static const String touchpad = 'touchpad';
  static const String mic = 'mic';
  static const String power = 'power';
  static const String windows = 'windows';
  static const String pcCamera = 'pc_camera';
  static const String phoneWebcam = 'phone_webcam';
  static const String phoneMic = 'phone_mic';

  static const List<String> defaultOrder = [
    monitor,
    audio,
    touchpad,
    power,
    mic,
    pcCamera,
    windows,
    phoneWebcam,
    phoneMic,
  ];

  static const Map<String, DeckTileSize> defaultSizes = {
    monitor: DeckTileSize.medium,
    audio: DeckTileSize.compact,
    touchpad: DeckTileSize.compact,
    power: DeckTileSize.large,
    mic: DeckTileSize.compact,
    pcCamera: DeckTileSize.compact,
    windows: DeckTileSize.compact,
    phoneWebcam: DeckTileSize.compact,
    phoneMic: DeckTileSize.large,
  };
}

/// Persisted custom order and per-tile size preferences for every Bento tile
/// and every Shortcut Pad tile on the Deck screen.
class DeckLayoutPrefs {
  static const _prefBentoOrderKey = 'coredeck_deck_bento_order_v2';
  static const _prefBentoSizesKey = 'coredeck_deck_bento_sizes_v2';
  static const _prefShortcutOrderKey = 'coredeck_deck_shortcut_order_v1';
  static const _prefShortcutSizesKey = 'coredeck_deck_shortcut_sizes_v2';

  final List<String> bentoOrder;
  final Map<String, DeckTileSize> bentoSizes;
  final List<String> shortcutOrder;
  final Map<String, DeckTileSize> shortcutSizes;

  const DeckLayoutPrefs({
    required this.bentoOrder,
    required this.bentoSizes,
    required this.shortcutOrder,
    required this.shortcutSizes,
  });

  factory DeckLayoutPrefs.defaults() {
    return DeckLayoutPrefs(
      bentoOrder: List<String>.of(DeckBentoIds.defaultOrder),
      bentoSizes: Map<String, DeckTileSize>.of(DeckBentoIds.defaultSizes),
      shortcutOrder: const [],
      shortcutSizes: const {},
    );
  }

  DeckTileSize bentoSizeFor(String tileId) {
    return bentoSizes[tileId] ??
        DeckBentoIds.defaultSizes[tileId] ??
        DeckTileSize.compact;
  }

  DeckTileSize shortcutSizeFor(String shortcutId) {
    return shortcutSizes[shortcutId] ?? DeckTileSize.compact;
  }

  DeckLayoutPrefs copyWith({
    List<String>? bentoOrder,
    Map<String, DeckTileSize>? bentoSizes,
    List<String>? shortcutOrder,
    Map<String, DeckTileSize>? shortcutSizes,
  }) {
    return DeckLayoutPrefs(
      bentoOrder: bentoOrder ?? this.bentoOrder,
      bentoSizes: bentoSizes ?? this.bentoSizes,
      shortcutOrder: shortcutOrder ?? this.shortcutOrder,
      shortcutSizes: shortcutSizes ?? this.shortcutSizes,
    );
  }

  static Future<DeckLayoutPrefs> load() async {
    final prefs = await SharedPreferences.getInstance();
    final savedOrder = prefs.getStringList(_prefBentoOrderKey) ?? const [];
    final validSet = DeckBentoIds.defaultOrder.toSet();
    final mergedOrder = <String>[
      for (final id in savedOrder)
        if (validSet.contains(id)) id,
      for (final id in DeckBentoIds.defaultOrder)
        if (!savedOrder.contains(id)) id,
    ];

    final bentoSizes = Map<String, DeckTileSize>.of(DeckBentoIds.defaultSizes);
    final rawBentoSizes = prefs.getString(_prefBentoSizesKey);
    if (rawBentoSizes != null && rawBentoSizes.isNotEmpty) {
      try {
        final map = jsonDecode(rawBentoSizes);
        if (map is Map) {
          for (final entry in map.entries) {
            final k = entry.key.toString();
            if (validSet.contains(k)) {
              bentoSizes[k] = DeckTileSizeExt.parse(
                entry.value?.toString(),
                fallback: bentoSizes[k] ?? DeckTileSize.compact,
              );
            }
          }
        }
      } catch (_) {}
    }

    final shortcutOrder = prefs.getStringList(_prefShortcutOrderKey) ?? const [];
    final shortcutSizes = <String, DeckTileSize>{};
    final rawShortcutSizes = prefs.getString(_prefShortcutSizesKey);
    if (rawShortcutSizes != null && rawShortcutSizes.isNotEmpty) {
      try {
        final map = jsonDecode(rawShortcutSizes);
        if (map is Map) {
          for (final entry in map.entries) {
            shortcutSizes[entry.key.toString()] = DeckTileSizeExt.parse(
              entry.value?.toString(),
            );
          }
        }
      } catch (_) {}
    }

    return DeckLayoutPrefs(
      bentoOrder: mergedOrder,
      bentoSizes: bentoSizes,
      shortcutOrder: shortcutOrder,
      shortcutSizes: shortcutSizes,
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setStringList(_prefBentoOrderKey, bentoOrder),
      prefs.setString(
        _prefBentoSizesKey,
        jsonEncode({for (final e in bentoSizes.entries) e.key: e.value.name}),
      ),
      prefs.setStringList(_prefShortcutOrderKey, shortcutOrder),
      prefs.setString(
        _prefShortcutSizesKey,
        jsonEncode({for (final e in shortcutSizes.entries) e.key: e.value.name}),
      ),
    ]);
  }

  static Future<DeckLayoutPrefs> resetBentoAndShortcutSizes({
    List<String> keepShortcutOrder = const [],
  }) async {
    final reset = DeckLayoutPrefs(
      bentoOrder: List<String>.of(DeckBentoIds.defaultOrder),
      bentoSizes: Map<String, DeckTileSize>.of(DeckBentoIds.defaultSizes),
      shortcutOrder: List<String>.of(keepShortcutOrder),
      shortcutSizes: const {},
    );
    await reset.save();
    return reset;
  }
}

/// Placed slot inside a multi-column integer Bento/Shortcut grid.
class PlacedGridTile {
  final String id;
  final int col;
  final int row;
  final int colSpan;
  final int rowSpan;

  const PlacedGridTile({
    required this.id,
    required this.col,
    required this.row,
    required this.colSpan,
    required this.rowSpan,
  });
}

/// Deterministic top-left-first grid packer used by both the 2-column Bento
/// cluster and 3-column Shortcut Pad so arbitrary tile orders and sizes
/// (`compact` / `medium` / `large`) never overlap and animate smoothly.
({List<PlacedGridTile> placements, int totalRows}) packDeckGrid({
  required List<String> orderedIds,
  required int columns,
  required ({int colSpan, int rowSpan}) Function(String id) spanFor,
}) {
  final occupied = <List<bool>>[];
  final placements = <PlacedGridTile>[];

  void ensureRow(int r) {
    while (occupied.length <= r) {
      occupied.add(List<bool>.filled(columns, false));
    }
  }

  bool canPlace(int col, int row, int colSpan, int rowSpan) {
    if (col + colSpan > columns) return false;
    for (int r = row; r < row + rowSpan; r++) {
      ensureRow(r);
      for (int c = col; c < col + colSpan; c++) {
        if (occupied[r][c]) return false;
      }
    }
    return true;
  }

  void mark(int col, int row, int colSpan, int rowSpan) {
    for (int r = row; r < row + rowSpan; r++) {
      ensureRow(r);
      for (int c = col; c < col + colSpan; c++) {
        occupied[r][c] = true;
      }
    }
  }

  for (final id in orderedIds) {
    final span = spanFor(id);
    final cSpan = span.colSpan.clamp(1, columns);
    final rSpan = span.rowSpan.clamp(1, 3);

    int row = 0;
    bool placed = false;
    while (!placed) {
      ensureRow(row);
      for (int col = 0; col <= columns - cSpan; col++) {
        if (canPlace(col, row, cSpan, rSpan)) {
          mark(col, row, cSpan, rSpan);
          placements.add(
            PlacedGridTile(
              id: id,
              col: col,
              row: row,
              colSpan: cSpan,
              rowSpan: rSpan,
            ),
          );
          placed = true;
          break;
        }
      }
      if (!placed) row++;
    }
  }

  return (placements: placements, totalRows: occupied.length);
}
