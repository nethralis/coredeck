import 'package:coredeck_mobile/widgets/tactile_press.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('TactilePress triggers onTap with spring release and respects enabled=false',
      (tester) async {
    int taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              TactilePress(
                onTap: () => taps++,
                child: const Text('ActiveTile'),
              ),
              TactilePress(
                enabled: false,
                onTap: () => taps++,
                child: const Text('DisabledTile'),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.tap(find.text('ActiveTile'));
    await tester.pumpAndSettle();
    expect(taps, 1);

    await tester.tap(find.text('DisabledTile'));
    await tester.pumpAndSettle();
    expect(taps, 1);
  });
}
