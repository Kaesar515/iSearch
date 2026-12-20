import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> arguments) async {
  if (Platform.isWindows &&
      arguments.length == 2 &&
      arguments.first == '--schema-only') {
    final scratch = Directory(arguments[1]).resolveSymbolicLinksSync();
    final path = p.join(scratch, 'metadata.sqlite');
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      stderr.writeln('Choose an unused directory for the schema export.');
      exitCode = 2;
      return;
    }
    MetadataSession(path, WindowsFiles()).close();
    return;
  }
  if (!Platform.isWindows ||
      arguments.length < 2 ||
      arguments.length > 3 ||
      !RegExp(r'^[A-Za-z]:$').hasMatch(arguments.first)) {
    stderr.writeln(
      'Usage: benchmark_volume.dart DRIVE: SCRATCH_DIRECTORY [SCOPE_FOLDER]',
    );
    exitCode = 2;
    return;
  }
  final drive = arguments.first.toUpperCase();
  final scratch = Directory(arguments[1]).resolveSymbolicLinksSync();
  if (p.windows.rootPrefix(scratch).toUpperCase() == '$drive\\') {
    stderr.writeln('Use a scratch directory on a different drive.');
    exitCode = 2;
    return;
  }
  final root = arguments.length == 3
      ? Directory(arguments[2]).resolveSymbolicLinksSync()
      : '$drive\\';
  if (p.windows.rootPrefix(root).toUpperCase() != '$drive\\') {
    stderr.writeln('Select a folder on the specified source drive.');
    exitCode = 2;
    return;
  }
  final databasePath = p.join(scratch, 'metadata.sqlite');
  if (FileSystemEntity.typeSync(databasePath, followLinks: false) !=
      FileSystemEntityType.notFound) {
    stderr.writeln('This benchmark requires an unused scratch database path.');
    exitCode = 2;
    return;
  }

  final windows = WindowsFiles();
  final session = MetadataSession(databasePath, windows);
  final clock = Stopwatch();
  late final bool complete;
  late final String? notice;
  late final int entriesChecked;
  Timer? heartbeat;
  try {
    session.configure([windows.select(root, includeHidden: false)]);
    clock.start();
    heartbeat = Timer.periodic(const Duration(seconds: 5), (_) {
      stdout.writeln(
        jsonEncode({
          'stage': 'progress',
          'elapsedMs': clock.elapsedMilliseconds,
          'entriesChecked': session.entriesChecked,
          'peakProcessRssBytes': ProcessInfo.maxRss,
        }),
      );
    });
    await session.reconcile();
    clock.stop();
    notice = session.indexNotice;
    complete =
        notice == null && session.search(const SearchSpec('')).coverage != null;
    entriesChecked = session.entriesChecked;
  } finally {
    heartbeat?.cancel();
    session.close();
  }

  final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
  try {
    final counts = db.select('''
      SELECT COUNT(*) AS entries, COALESCE(SUM(is_directory), 0) AS directories,
             COALESCE(SUM(byte_count), 0) AS logical_bytes
      FROM file_entry
    ''').single;
    stdout.writeln(
      jsonEncode({
        'stage': 'result',
        'drive': drive,
        'complete': complete,
        'indexNotice': notice,
        'scanMs': clock.elapsedMilliseconds,
        'entriesChecked': entriesChecked,
        'files': (counts['entries'] as int) - (counts['directories'] as int),
        'directories': counts['directories'] as int,
        'logicalBytes': counts['logical_bytes'] as int,
        'databaseBytes': File(databasePath).lengthSync(),
        'peakProcessRssBytes': ProcessInfo.maxRss,
      }),
    );
  } finally {
    db.close();
  }
}
