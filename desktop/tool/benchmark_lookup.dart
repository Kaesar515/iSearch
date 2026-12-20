import 'dart:convert';
import 'dart:io';

import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> arguments) async {
  final rows = int.parse(arguments.single);
  if (rows < 1000 || rows > 1000000)
    throw ArgumentError('Use 1,000 to one million rows.');
  final workspace = Directory.current.createTempSync('.verify-lookup-');
  final corpus = Directory(p.join(workspace.path, 'Corpus'))..createSync();
  final exact = Directory(p.join(corpus.path, 'Project needle'))..createSync();
  final prefix = File(p.join(corpus.path, 'Project needle report.txt'))
    ..writeAsStringSync('synthetic');
  final fragment = File(p.join(corpus.path, '2026 Project needle.txt'))
    ..writeAsStringSync('synthetic');
  final file = File(p.join(workspace.path, 'metadata.sqlite'));
  final platform = WindowsFiles();
  try {
    final seed = MetadataSession(file.path, platform);
    try {
      seed.configure([platform.select(corpus.path, includeHidden: false)]);
      await seed.reconcile();
      seed.setPaused(true);
    } finally {
      seed.close();
    }
    final raw = sqlite3.open(file.path);
    try {
      // The seed already has the current schema. Migration has separate fixtures.
      raw.execute('BEGIN IMMEDIATE');
      raw.execute(
        '''
        WITH RECURSIVE seq(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM seq WHERE id < ?)
        INSERT INTO file_entry(path, name, folded_name, extension, modified, byte_count, is_directory, name_key, parent_path)
        SELECT ? || printf('Filler-%07d.txt', id), printf('Filler-%07d.txt', id),
               printf('filler-%07d.txt', id), '.txt', 0, 0, 0,
               printf('filler%07d.txt', id), ? FROM seq
      ''',
        [rows, '${corpus.path}\\', corpus.path],
      );
      raw.execute('''
        INSERT INTO scope_entry(scope_id, file_id, seen)
        SELECT (SELECT id FROM scope LIMIT 1), id, 0 FROM file_entry WHERE folded_name >= 'filler-' AND folded_name < 'filler.'
      ''');
      raw.execute('COMMIT');
    } finally {
      raw.close();
    }
    final clock = Stopwatch()..start();
    final indexed = MetadataSession(file.path, platform);
    final upgradeMs = clock.elapsedMilliseconds;
    try {
      if (!indexed.paused || !indexed.configured)
        throw StateError('Saved settings changed during upgrade.');
      final leading = _measure(indexed, [
        exact.path,
        prefix.path,
      ], leadingOnly: true);
      final complete = _measure(indexed, [
        exact.path,
        prefix.path,
        fragment.path,
      ]);
      final check = sqlite3.open(file.path, mode: OpenMode.readOnly);
      try {
        final plan = check.select(
          '''
          EXPLAIN QUERY PLAN SELECT path FROM file_entry
          WHERE folded_name >= ? AND folded_name < ? ORDER BY folded_name, path LIMIT 400
        ''',
          ['project needle', 'project needlf'],
        );
        if (!plan.any(
          (row) => row['detail'].toString().contains('file_name_lookup'),
        )) {
          throw StateError('Query plan did not use the name index.');
        }
      } finally {
        check.close();
      }
      stdout.writeln(
        jsonEncode({
          'syntheticRows': rows,
          'physicalFileAndFolderHits': 3,
          'warmSamplesPerPath': 30,
          'reopenMs': upgradeMs,
          'databaseBytes': file.lengthSync(),
          'leadingP95Us': leading,
          'completeP95Us': complete,
        }),
      );
    } finally {
      indexed.close();
    }
  } finally {
    final fixture = workspace.resolveSymbolicLinksSync();
    if (p.isWithin(Directory.current.resolveSymbolicLinksSync(), fixture)) {
      Directory(fixture).deleteSync(recursive: true);
    }
  }
}

int _measure(
  MetadataSession index,
  List<String> expected, {
  bool leadingOnly = false,
}) {
  final samples = <int>[];
  for (var i = 0; i < 32; i++) {
    final timer = Stopwatch()..start();
    final result = index.search(
      const SearchSpec('Project needle'),
      leadingOnly: leadingOnly,
    );
    timer.stop();
    if (result.files.map((file) => file.path).join('\n') !=
        expected.join('\n')) {
      throw StateError('The metadata query returned a different result order.');
    }
    if (i > 1) samples.add(timer.elapsedMicroseconds);
  }
  samples.sort();
  return samples[28];
}
