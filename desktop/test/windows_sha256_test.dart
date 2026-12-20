import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/windows_sha256.dart';
import 'package:path/path.dart' as p;

void main() {
  test('file SHA-256 agrees with Dart across read boundaries', () async {
    final dir = Directory.systemTemp.createTempSync('isearch-sha256-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(p.join(dir.path, 'input.bin'));
    for (final length in [0, 3, 1024 * 1024 + 17]) {
      final bytes = Uint8List.fromList(
        List.generate(length, (i) => (i * 13 + 19) & 255),
      );
      await file.writeAsBytes(bytes);
      expect(
        (await fileSha256(file)).toString(),
        sha256.convert(bytes).toString(),
      );
    }
  });
}
