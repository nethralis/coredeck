import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/models/deck_feature_models.dart';

void main() {
  test('AudioMixerSnapshot parses master, outputs, and per-app sessions', () {
    final snap = AudioMixerSnapshot.fromJson({
      'masterVolumePercent': 72,
      'masterMuted': false,
      'hasMicrophone': true,
      'micMuted': true,
      'defaultOutputId': 'dev-headset',
      'outputDevices': [
        {'id': 'dev-headset', 'name': 'Headset Earphone', 'isDefault': true},
        {'id': 'dev-speaker', 'name': 'Realtek Speakers', 'isDefault': false},
      ],
      'sessions': [
        {'pid': 1234, 'name': 'Spotify', 'volumePercent': 80, 'muted': false, 'isActive': true},
      ],
    });

    expect(snap.masterVolumePercent, 72);
    expect(snap.hasMicrophone, isTrue);
    expect(snap.micMuted, isTrue);
    expect(snap.outputDevices.length, 2);
    expect(snap.outputDevices.first.isDefault, isTrue);
    expect(snap.sessions.single.name, 'Spotify');
  });

  test('WindowItem preserves isProtected whitelist flag', () {
    final protectedWin = WindowItem.fromJson({
      'hwnd': 1001,
      'pid': 500,
      'title': 'CoreDeck',
      'processName': 'CoreDeck.Agent',
      'isMinimized': false,
      'isMaximized': false,
      'isProtected': true,
    });
    final normalWin = WindowItem.fromJson({
      'hwnd': 1002,
      'pid': 600,
      'title': 'Notepad',
      'processName': 'notepad',
      'isMinimized': true,
      'isMaximized': false,
      'isProtected': false,
    });

    expect(protectedWin.isProtected, isTrue);
    expect(normalWin.isProtected, isFalse);
    expect(normalWin.isMinimized, isTrue);
  });
}
