import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/content_index.dart';
import 'package:intelligent_local_search/connector_search.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a stronger meaning page can replace a loose word locator', () async {
    final workspace = Directory.systemTemp.createTempSync('isearch-page-');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final index = ContentIndex('${workspace.path}/content.sqlite', 'test');
    addTearDown(index.close);
    final db = sqlite3.open('${workspace.path}/content.sqlite');
    addTearDown(db.close);
    db.execute('INSERT INTO document VALUES (1, ?, 0, 0, 1, ?)', [
      r'C:\test\report.pdf',
      '',
    ]);
    for (final (page, body, strength) in [
      (1, 'Position of a robot', .70),
      (945, 'A landmark reduces uncertainty about location', .95),
    ]) {
      final vector = Float32List(768)..[0] = strength;
      db.execute(
        'INSERT INTO passage(document_id,first,last,body,vector) VALUES (1,?,?,?,?)',
        [page, page, body, vector.buffer.asUint8List()],
      );
    }
    final queryVector = Float32List(768)..[0] = 1;
    Future<ContentHit> search(String query) async => (await index.search(
      query,
      queryVector,
      '',
      [],
      (_) => true,
      () => false,
    )).single;
    expect((await search('robot position')).first, 945);
    expect((await search('Position of a robot')).first, 1);
    final pendingVisual = Completer<Float32List?>();
    final progress = Completer<List<ContentHit>>();
    Map<String, Object> diagnostics = {};
    final pending = index.search(
      'robot position',
      queryVector,
      '',
      [],
      (_) => true,
      () => false,
      pendingVisual: pendingVisual.future,
      tracePage: (path: r'C:\test\report.pdf', page: 945),
      onProgress: (hits) {
        if (hits.isNotEmpty && !progress.isCompleted) progress.complete(hits);
      },
      onDiagnostics: (result) => diagnostics = result,
    );
    expect(
      (await progress.future.timeout(const Duration(seconds: 2))).first.first,
      945,
    );
    pendingVisual.complete(null);
    expect((await pending).first.first, 945);
    expect(diagnostics['traceWithinFileRank'], 1);
    expect(diagnostics['vectorsChecked'], 2);
  });

  test('isolated comparison can extend only the meaning budget', () {
    Duration budget(String query, {int? seconds}) => connectorMeaningBudget(
      query: query,
      names: [],
      words: [
        (
          path: r'C:\test\report.pdf',
          size: 20,
          modified: 6,
          first: 1,
          last: 1,
          text: 'a confirmed phrase',
          words: true,
          kind: 'text',
          additional: [],
        ),
      ],
      titleFallback: false,
      comparisonSeconds: seconds,
    );
    expect(budget('concept'), const Duration(seconds: 8));
    expect(budget('concept', seconds: 20), const Duration(seconds: 20));
    expect(budget('confirmed phrase', seconds: 20), const Duration(seconds: 2));
  });

  test(
    'document checkpoints and failures survive reopen without duplicating evidence',
    () {
      final workspace = Directory.systemTemp.createTempSync(
        'isearch-document-work-',
      );
      addTearDown(() => workspace.deleteSync(recursive: true));
      final database = '${workspace.path}/content.sqlite';
      const file = (path: r'C:\test\report.pdf', modified: 6, size: 20);
      const prior = (first: 1, last: 1, text: 'Original paragraph');
      const cursor = (offset: 0, section: 13, skipLf: false);
      const profile = 'pdf-v3:text';
      final first = ContentIndex(database, 'test');
      first.prepare(file, 1, [prior], mediaProfile: 'pdf-v2:text');
      first.prepare(
        file,
        1,
        [prior],
        mediaProfile: profile,
        documentBatch: true,
        next: cursor,
      );
      first.preparationEvent('pdf-page-unreadable', '.pdf', 'page', 13, 1);
      first.close();
      final reopened = ContentIndex(database, 'test');
      addTearDown(reopened.close);
      expect(reopened.documentWork(file, profile)?.cursor, cursor);
      expect(reopened.pendingCount(), 1);
      expect(reopened.recentPreparationEvents.single['position'], 13);
      reopened.prepare(
        file,
        1,
        [(first: 201, last: 201, text: 'An appendix paragraph')],
        mediaProfile: profile,
        documentBatch: true,
        documentError: true,
      );
      expect(reopened.documentWork(file, profile)?.queued, isFalse);
      expect(reopened.pendingCount(), 2);
      expect(
        reopened
            .measureProgress(cudaSearch: false, cudaIndex: false)
            .incompleteDocuments,
        1,
      );
      reopened.discard(file.path);
      expect(reopened.documentWork(file, profile), isNull);
    },
  );

  test(
    'meaning search retains a title acronym and multilingual topic match',
    () async {
      final workspace = Directory.systemTemp.createTempSync('isearch-ranking-');
      addTearDown(() => workspace.deleteSync(recursive: true));
      final path = '${workspace.path}/content.sqlite';
      final index = ContentIndex(path, 'test');
      addTearDown(index.close);
      final db = sqlite3.open(path);
      addTearDown(db.close);
      final queryVector = Float32List(768)..[0] = 1;
      final strongDistractor = Float32List(768)..[0] = .94;
      final weak = Float32List(768)..[0] = .55;
      final fixtures = [
        (
          r'C:\test\CourseNotes.pdf',
          'Exercises about UML diagrams.',
          strongDistractor,
        ),
        (
          r'C:\test\UML_cheatsheet.pdf',
          'UML notation and class relationships.',
          weak,
        ),
        (
          r'C:\test\EmploymentApplication.pdf',
          'Application for an English-speaking job.',
          strongDistractor,
        ),
        (
          r'C:\test\Antrag_auf_Einbuergerung.pdf',
          'Antrag auf Einbürgerung eines ausländischen Staatsangehörigen.',
          weak,
        ),
      ];
      for (final (offset, (name, body, vector)) in fixtures.indexed) {
        final id = offset + 1;
        db.execute('INSERT INTO document VALUES (?, ?, 0, 0, 1, ?)', [
          id,
          name,
          '',
        ]);
        db.execute(
          'INSERT INTO passage(document_id,first,last,body,vector) VALUES (?,1,1,?,?)',
          [id, body, vector.buffer.asUint8List()],
        );
      }
      Future<List<ContentHit>> search(String query, {bool improved = true}) =>
          index.search(
            query,
            queryVector,
            '',
            [],
            (_) => true,
            () => false,
            improveRelevance: improved,
          );
      expect(
        (await search('UML diagrams', improved: false)).first.path,
        endsWith('CourseNotes.pdf'),
      );
      expect(
        (await search('UML diagrams')).first.path,
        endsWith('UML_cheatsheet.pdf'),
      );
      expect(
        (await search('application for German citizenship')).first.path,
        endsWith('Einbuergerung.pdf'),
      );
      expect(
        (await search('Antrag auf Einbürgerung')).first.path,
        endsWith('Einbuergerung.pdf'),
      );
    },
  );

  test('meaning pages converge to the best verified evidence', () async {
    final workspace = Directory.systemTemp.createTempSync('isearch-query-');
    addTearDown(() => workspace.deleteSync(recursive: true));
    final path = '${workspace.path}/content.sqlite';
    final index = ContentIndex(path, 'test');
    addTearDown(index.close);
    final db = sqlite3.open(path);
    addTearDown(db.close);
    final vector = Float32List(768)..[0] = 1;
    final early = Float32List(768)..[0] = 0.8;
    db.execute(
      'INSERT INTO document VALUES (1, ?, 0, 0, 1, ?), (2, ?, 0, 0, 1, ?)',
      [r'C:\test\earlier.txt', '', r'C:\test\best.txt', ''],
    );
    db.execute(
      '''
      WITH RECURSIVE items(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM items WHERE x<97)
      INSERT INTO passage (document_id, first, last, body, vector)
      SELECT 1, x, x, 'earlier evidence', ? FROM items
    ''',
      [early.buffer.asUint8List()],
    );
    db.execute(
      '''
      INSERT INTO passage (document_id, first, last, body, vector)
      VALUES (2, 1, 1, 'best evidence', ?)
    ''',
      [vector.buffer.asUint8List()],
    );
    final pages = <List<ContentHit>>[];
    final result = await index.search(
      'description',
      vector,
      '',
      [],
      (_) => true,
      () => false,
      progressInterval: Duration.zero,
      onProgress: pages.add,
    );
    expect(pages.first.single.path, endsWith('earlier.txt'));
    expect(result.first.path, endsWith('best.txt'));
    List<(String, int)> positions(List<ContentHit> hits) => [
      for (final hit in hits) (hit.path, hit.first),
    ];
    expect(positions(pages.last), positions(result));

    final traversal = <String>[];
    Future<List<ContentHit>> tree() => index.search(
      'description',
      vector,
      '',
      [],
      (_) => true,
      () => false,
      tree: true,
      onTraversal: traversal.add,
    );
    expect(positions(await tree()), positions(result));
    expect(positions(await tree()), positions(result));
    expect(traversal, ['flat-building-tree', 'scored-tree']);
    db.execute('UPDATE passage SET vector = ? WHERE document_id = 2', [
      Float32List(768).buffer.asUint8List(),
    ]);
    expect((await tree()).single.path, endsWith('earlier.txt'));
    expect(traversal.last, 'flat-building-tree');
    db.execute('UPDATE passage SET vector = ? WHERE id = 97', [
      vector.buffer.asUint8List(),
    ]);
    final grouped = await index.search(
      'earlier evidence',
      vector,
      '',
      [],
      (_) => true,
      () => false,
    );
    expect(grouped.single.first, 1);
    expect(grouped.single.additional, [(kind: 'text', first: 97, last: 97)]);

    var stopped = false;
    final abandoned = await index.search(
      'description',
      vector,
      '',
      [],
      (_) => true,
      () => stopped,
      progressInterval: Duration.zero,
      onProgress: (_) => stopped = true,
    );
    expect(stopped, isTrue);
    expect(abandoned, isEmpty);
  });
}
