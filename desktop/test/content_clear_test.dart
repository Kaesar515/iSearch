import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/content_index.dart';
import 'package:intelligent_local_search/content_worker.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('clearing content releases pages for reuse without compacting', () {
    final workspace = Directory.systemTemp.createTempSync('isearch-clear-');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final path = '${workspace.path}/content.sqlite';
    final index = ContentIndex(path, 'test');
    addTearDown(index.close);
    final db = sqlite3.open(path);
    addTearDown(db.close);
    db.execute('INSERT INTO document VALUES (1, ?, 0, 0, 1, ?)', [
      r'C:\test\document.txt',
      '',
    ]);
    db.execute('''
      WITH RECURSIVE items(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM items WHERE x<32)
      INSERT INTO passage (document_id, first, last, body, vector)
      SELECT 1, x, x, 'synthetic evidence', zeroblob(3072) FROM items
    ''');
    index.save('processor', 'cuda');
    final length = File(path).lengthSync();

    index.clear();

    expect(index.hasDocuments, isFalse);
    expect(index.setting('processor'), 'cuda');
    expect(File(path).lengthSync(), length);
    expect(
      db.select('PRAGMA freelist_count').single['freelist_count'],
      greaterThan(0),
    );
  });

  test('an interrupted clear resumes on worker startup', () async {
    final workspace = Directory.systemTemp.createTempSync('isearch-resume-');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final metadata = sqlite3.open('${workspace.path}/metadata.sqlite');
    metadata.close();
    final runtime = '${workspace.path}/runtime';
    final initial = await ContentWorker.start(workspace.path, runtime, [], []);
    await initial.close();
    final path = '${workspace.path}/content.sqlite';
    final raw = sqlite3.open(path);
    final policy =
        raw
                .select("SELECT value FROM options WHERE name='policy'")
                .single['value']
            as String;
    raw.execute('''
      WITH RECURSIVE items(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM items WHERE x<24)
      INSERT INTO document (id, path, size, modified, generation)
      SELECT x, 'C:/test/sample-' || x, 0, 0, 1 FROM items
    ''');
    raw.close();
    final index = ContentIndex(path, policy);
    index.beginClear();
    expect(index.clearBatch(), isTrue);
    expect(index.clearPending, isTrue);
    index.close();

    final reopened = await ContentWorker.start(workspace.path, runtime, [], []);
    addTearDown(reopened.close);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      final status = await reopened.request<ContentStatus>('status');
      expect(status.enabled, isFalse);
      if (status.clear?.stage == 'complete') {
        expect(status.clear?.generation, 1);
        break;
      }
      expect(status.clear?.stage, 'resuming');
      if (DateTime.now().isAfter(deadline)) fail('Clear did not resume.');
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    final verified = sqlite3.open(path, mode: OpenMode.readOnly);
    addTearDown(verified.close);
    expect(verified.select('SELECT id FROM document'), isEmpty);
    expect(
      verified.select("SELECT value FROM options WHERE name='clear-pending'"),
      isEmpty,
    );
  });
}
