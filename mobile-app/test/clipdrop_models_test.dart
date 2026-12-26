import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/clipdrop_service.dart';

void main() {
  test('SharedFileItem formats bytes, KB, and MB cleanly', () {
    final b = SharedFileItem.fromJson({'name': 'a.txt', 'sizeBytes': 512, 'modifiedAtUtc': ''});
    final kb = SharedFileItem.fromJson({'name': 'b.txt', 'sizeBytes': 2048, 'modifiedAtUtc': ''});
    final mb = SharedFileItem.fromJson({'name': 'c.zip', 'sizeBytes': 5 * 1024 * 1024, 'modifiedAtUtc': ''});

    expect(b.formattedSize, '512 B');
    expect(kb.formattedSize, '2.0 KB');
    expect(mb.formattedSize, '5.00 MB');
  });
}
