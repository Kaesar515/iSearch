import 'dart:async';
import 'package:flutter/material.dart';
import 'package:intelligent_local_search/scope_setup.dart';
import 'dart:io';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:intelligent_local_search/content_catalog.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/content_index.dart';
import 'dart:convert';

void main() {
  testWidgets('A pending save keeps diagnostics accessible', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(900, 1080));
    final done = Completer<void>();
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: ScopeSetup(
          drives: const ['C:'],
          current: const [],
          excluded: const [],
          mode: LocationSelectionMode.selected,
          onDiagnostics: () {
            opened = true;
          },
          onSave: (_, _, _, _, _) => done.future,
        ),
      ),
    );
    await tester.tap(find.text('All local NTFS drives'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save and continue'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsWidgets);
    await tester.tap(find.byTooltip('Diagnostics'));
    expect(opened, isTrue);
    done.complete();
    await tester.pumpAndSettle();
  });

  test(
    'Legacy queue cleanup preserves current deletes and new events',
    () {
      final w = Directory.current.createTempSync('.verify-switch-');
      final a = Directory('${w.path}\\a')..createSync();
      final b = Directory('${w.path}\\b')..createSync();
      final platform = WindowsFiles();
      final path = '${w.path}\\metadata.sqlite';

      addTearDown(() => w.deleteSync(recursive: true));
      final old = platform.select(a.path, includeHidden: false);
      final keep = platform.select(b.path, includeHidden: false);
      final session = MetadataSession(path, platform);
      final parent = platform.select(w.path, includeHidden: false);
      session.configure([old, keep, parent]);
      final db = sqlite3.open(path);
      addTearDown(db.close);
      void add(String root, int id) {
        db.execute(
          "INSERT INTO file_entry(path,name,folded_name,extension,modified,byte_count,is_directory,name_key,parent_path) VALUES (?,'x.txt','x.txt','.txt',1,20,0,?,?)",
          [root + r'\x.txt', id, root],
        );
        db.execute(
          'INSERT INTO scope_entry SELECT id,last_insert_rowid(),1 FROM scope WHERE root=?',
          [root],
        );
      }

      add(old.root, 1);
      add(keep.root, 2);
      db.execute(
        'INSERT INTO scope_entry SELECT id,last_insert_rowid(),1 FROM scope WHERE root=?',
        [parent.root],
      );
      final catalog = ContentCatalog(db);
      db.execute('BEGIN');
      expect(db.select('SELECT * FROM file_entry').length, 2);
      final original = catalog.state.identity;
      session.configure([keep]);
      // A concurrent WAL reader sees its original consistent snapshot.
      expect(catalog.state.identity, original);
      expect(db.select('SELECT * FROM file_entry').length, 2);
      db.execute('COMMIT');
      expect(catalog.state.identity, isNot(original));
      expect(catalog.changes(0), isEmpty);
      expect(
        db.select('SELECT parent_path FROM file_entry').single['parent_path'],
        keep.root,
      );
      expect(catalog.state.seedEnd, greaterThan(0));
      session.close();
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('DELETE FROM file_entry');
      db.execute(
        "WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<10001) INSERT INTO content_change(path) SELECT ?||i FROM seq",
        [old.root + r'\'],
      );
      final reopened = MetadataSession(path, platform);
      addTearDown(reopened.close);
      expect(catalog.changes(0).single['path'], keep.root + r'\x.txt');
      add(keep.root, 3);
      expect(catalog.changes(0).length, 1);
      reopened.configure([]);
      expect(db.select('SELECT * FROM file_entry'), isEmpty);
      expect(catalog.changes(0), isEmpty);
    },
    skip: !Platform.isWindows,
  );

  test('Keep unchanged roots and invalidate on hidden policy changes', () {
    final dir = Directory.systemTemp.createTempSync('isearch-policy-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = dir.path + '/test.sqlite';
    String policy(List<String> roots, [bool hidden = false]) => jsonEncode([
      'model',
      'hash',
      [
        for (final root in roots) jsonEncode([root, 'v', hidden]),
      ],
      [],
    ]);
    ContentIndex(path, policy([r'C:\work', r'C:\work2'])).close();
    final db = sqlite3.open(path);
    addTearDown(db.close);
    for (final p in [r'C:\work\x.txt', r'C:\work2\x.txt']) {
      db.execute(
        'INSERT INTO document(path,size,modified,generation) VALUES (?,1,1,1)',
        [p],
      );
      db.execute(
        'INSERT INTO passage(document_id,first,last,body,vector) VALUES(last_insert_rowid(),1,1,?,zeroblob(3072))',
        [p],
      );
    }
    ContentIndex(path, policy([r'C:\work'])).close();
    expect(
      db.select('SELECT body FROM passage').single['body'],
      r'C:\work\x.txt',
    );
    ContentIndex(path, policy([r'C:\work'], true)).close();
    expect(db.select('SELECT * FROM passage'), isEmpty);
  });
}
