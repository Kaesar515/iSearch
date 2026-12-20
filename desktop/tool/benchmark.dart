import 'dart:convert';
import 'dart:io';

import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  final groups = arguments.isEmpty ? 60 : int.parse(arguments.first);
  final workspace = Directory.current.createTempSync('.verify-performance-');
  final Directory corpus;
  if (arguments.length > 1) {
    final scratch = Directory(
      p.join(Directory.current.path, '.dart_tool'),
    ).resolveSymbolicLinksSync();
    final path = Directory(arguments[1]).resolveSymbolicLinksSync();
    if (!p.isWithin(scratch, path) || p.basename(path) != 'SyntheticCorpus') {
      throw ArgumentError(
        'The fixture must be a SyntheticCorpus under .dart_tool.',
      );
    }
    corpus = Directory(path);
  } else {
    corpus = Directory(p.join(workspace.path, 'Corpus'))..createSync();
    for (var group = 0; group < groups; group++) {
      final folder = Directory(p.join(corpus.path, 'Group-$group'))
        ..createSync();
      for (var item = 0; item < 50; item++) {
        File(
          p.join(folder.path, 'Fixture-$group-$item.txt'),
        ).writeAsStringSync('synthetic');
      }
    }
  }
  final platform = WindowsFiles();
  final db = File(p.join(workspace.path, 'metadata.sqlite'));
  final session = MetadataSession(db.path, platform);
  try {
    session.configure([platform.select(corpus.path, includeHidden: false)]);
    final watch = Stopwatch()..start();
    final scan = session.reconcile();
    int? first;
    while (session.scanning) {
      if (first == null &&
          session.search(const SearchSpec('Fixture')).files.isNotEmpty) {
        first = watch.elapsedMilliseconds;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await scan;
    final scanMilliseconds = watch.elapsedMilliseconds;
    final samples = <int>[];
    for (var i = 0; i < 30; i++) {
      final timer = Stopwatch()..start();
      final matches = session
          .search(SearchSpec('Fixture-${i % groups}-49.txt'))
          .files;
      if (matches.length != 1)
        throw StateError('Expected one synthetic filename result.');
      samples.add(timer.elapsedMicroseconds);
    }
    final coverage = session.search(const SearchSpec('Fixture')).coverage;
    if (coverage?.files != groups * 50)
      throw StateError(
        'Incomplete indexed coverage (${coverage?.files}/${groups * 50}). ${session.indexNotice}',
      );
    samples.sort();
    stdout.writeln(
      jsonEncode({
        'syntheticFiles': groups * 50,
        'logicalBytes': coverage!.bytes,
        'firstSearchHitMs': first,
        'scanMs': scanMilliseconds,
        'warmSearchP50Us': samples[14],
        'warmSearchP95Us': samples[28],
        'workingSetBytes': ProcessInfo.currentRss,
      }),
    );
  } finally {
    session.close();
    final target = workspace.resolveSymbolicLinksSync();
    if (p.isWithin(Directory.current.resolveSymbolicLinksSync(), target)) {
      Directory(target).deleteSync(recursive: true);
    }
  }
}
