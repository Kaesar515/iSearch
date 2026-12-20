import 'dart:io';

import 'package:intelligent_local_search/index_worker.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/ntfs_source.dart'
    show
        IndexReaderFailure,
        indexReceiveTimedOut,
        refreshSubtreeHint,
        securityRefreshHint,
        reparseRefreshHint;
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

void expectEqual(Object? actual, Object? expected) {
  if (actual != expected) throw StateError('Expected $expected, got $actual.');
}

Future<void> main() async {
  expectEqual(catchUpRetryDelay(1), const Duration(seconds: 2));
  expectEqual(catchUpRetryDelay(2), const Duration(seconds: 8));
  expectEqual(catchUpRetryDelay(3), const Duration(seconds: 20));
  expectEqual(catchUpRetryDelay(4), null);
  expectEqual(indexReceiveTimedOut(const Duration(seconds: 249), null), false);
  expectEqual(indexReceiveTimedOut(const Duration(seconds: 250), null), true);
  expectEqual(
    indexReceiveTimedOut(
      const Duration(minutes: 8),
      const Duration(minutes: 7, seconds: 40),
    ),
    false,
  );
  expectEqual(
    indexReceiveTimedOut(
      const Duration(minutes: 8),
      const Duration(minutes: 6, seconds: 30),
    ),
    true,
  );
  expectEqual(
    indexReceiveTimedOut(
      const Duration(minutes: 34, seconds: 15),
      const Duration(minutes: 34),
    ),
    true,
  );
  final workspace = Directory.current.createTempSync('.verify-');
  final root = Directory(path.join(workspace.path, 'corpus'))..createSync();
  final child = Directory(path.join(root.path, 'Reports'))..createSync();
  final hidden = File(path.join(child.path, 'private.txt'))
    ..writeAsStringSync('');
  final excluded = File(path.join(child.path, '.env'))..writeAsStringSync('');
  final first = File(path.join(child.path, 'Invoice_100%.txt'))
    ..writeAsStringSync('sample');
  final second = File(path.join(root.path, 'InvoiceX100Y.txt'))
    ..writeAsStringSync('distractor');
  final attributes = await Process.run('attrib.exe', ['+h', hidden.path]);
  expectEqual(attributes.exitCode, 0);

  final databasePath = path.join(workspace.path, 'metadata.sqlite');
  final platform = WindowsFiles();
  var session = MetadataSession(databasePath, platform);
  try {
    expectEqual(session.configured, false);
    expectEqual(
      session.search(const SearchSpec('Invoice')).files.isEmpty,
      true,
    );
    final broad = platform.select(root.path, includeHidden: false);
    final nested = platform.select(child.path, includeHidden: false);
    expectEqual(
      nested.contains(path.join(root.path, 'reports', 'other.txt')),
      false,
    );
    session.configure([broad, nested]);
    await session.reconcile();
    expectEqual(session.configured, true);
    expectEqual(session.search(const SearchSpec('voice')).files.length, 2);
    expectEqual(session.search(const SearchSpec('voice')).coverage?.files, 2);
    final cafe = File(path.join(child.path, 'Café notes.txt'))
      ..writeAsStringSync('');
    await session.reconcile();
    final leading = session.search(const SearchSpec('CAFÉ'), leadingOnly: true);
    expectEqual(leading.files.single.path, cafe.path);
    expectEqual(
      session
          .search(const SearchSpec('voice'), leadingOnly: true)
          .files
          .isEmpty,
      true,
    );
    expectEqual(session.search(const SearchSpec('voice')).files.length, 2);
    expectEqual(
      session
          .search(const SearchSpec('Invoice_100%.txt'), leadingOnly: true)
          .files
          .single
          .path,
      first.path,
    );
    expectEqual(
      session
          .search(
            const SearchSpec('Invoice', extension: '.pdf'),
            leadingOnly: true,
          )
          .files
          .isEmpty,
      true,
    );
    cafe.deleteSync();
    expectEqual(
      session.search(const SearchSpec('café'), leadingOnly: true).files.isEmpty,
      true,
    );
    await session.reconcile();
    final folderMatch = session.search(const SearchSpec('ports')).files.single;
    expectEqual(folderMatch.path, child.path);
    expectEqual(folderMatch.isDirectory, true);
    expectEqual(
      session
          .search(const SearchSpec('Invoice', minimumBytes: 8))
          .files
          .single
          .path,
      second.path,
    );
    expectEqual(
      session
          .search(const SearchSpec('Invoice', order: SearchOrder.name))
          .files
          .first
          .path,
      first.path,
    );
    expectEqual(
      session.search(const SearchSpec('_100%')).files.single.path,
      first.path,
    );
    expectEqual(
      session
          .search(const SearchSpec('Invoice', extension: '.pdf'))
          .files
          .isEmpty,
      true,
    );
    expectEqual(
      session
          .search(SearchSpec('Invoice', directory: child.path))
          .files
          .single
          .path,
      first.path,
    );
    expectEqual(
      session.search(const SearchSpec('private')).files.isEmpty,
      true,
    );
    expectEqual(session.search(const SearchSpec('.env')).files.isEmpty, true);

    session.configure([nested]);
    expectEqual(
      session.search(const SearchSpec('Invoice')).files.single.path,
      first.path,
    );
    expectEqual(session.pathFor(second.path), null);
    final native = File(path.join(child.path, 'NativeCandidate.txt'))
      ..writeAsStringSync('native');
    DirectoryEntry candidate(File file) => (
      path: file.path,
      isDirectory: false,
      modified: file.lastModifiedSync().millisecondsSinceEpoch,
      bytes: file.lengthSync(),
    );
    expectEqual(
      await session.mergeNativeSnapshot(nested, (_) async* {
        yield candidate(native);
        yield candidate(second);
        yield candidate(excluded);
      }),
      true,
    );
    expectEqual(
      session.search(const SearchSpec('NativeCandidate')).files.single.path,
      native.path,
    );
    expectEqual(session.pathFor(second.path), null);
    expectEqual(session.pathFor(first.path), first.path);
    final nativeDb = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    try {
      expectEqual(
        nativeDb.select(
          'SELECT COUNT(*) AS count FROM file_entry WHERE path IN (?, ?)',
          [second.path, excluded.path],
        ).single['count'],
        0,
      );
    } finally {
      nativeDb.close();
    }
    native.deleteSync();
    final renamed = first.renameSync(path.join(child.path, 'Renamed.txt'));
    expectEqual(session.pathFor(first.path), null);
    await session.reconcile();
    expectEqual(
      session.search(const SearchSpec('rename')).files.single.path,
      renamed.path,
    );

    session.close();
    final oldDatabase = sqlite3.open(databasePath);
    oldDatabase.execute('PRAGMA foreign_keys = ON');
    oldDatabase.execute('DROP INDEX IF EXISTS file_name_lookup');
    oldDatabase.execute('DROP INDEX file_name_key');
    oldDatabase.execute('DROP INDEX file_parent_lookup');
    oldDatabase.execute('DROP TABLE diagnostic_event');
    oldDatabase.execute('DROP TABLE search_history');
    oldDatabase.execute('DROP TABLE journal_checkpoint');
    oldDatabase.execute('DROP TABLE IF EXISTS excluded_root');
    // The fixture recreates the legacy schema, including the absence of the
    // additive content feed and its triggers.
    oldDatabase.execute('DROP TRIGGER content_file_added');
    oldDatabase.execute('DROP TRIGGER content_file_changed');
    oldDatabase.execute('DROP TRIGGER content_file_removed');
    oldDatabase.execute('DROP TABLE content_change');
    oldDatabase.execute('DROP TABLE content_catalog');
    oldDatabase.execute('DELETE FROM file_entry WHERE is_directory = 1');
    oldDatabase.execute('ALTER TABLE file_entry DROP COLUMN is_directory');
    oldDatabase.execute('ALTER TABLE file_entry DROP COLUMN name_key');
    oldDatabase.execute('ALTER TABLE file_entry DROP COLUMN parent_path');
    oldDatabase.execute('ALTER TABLE settings DROP COLUMN paused');
    oldDatabase.execute('ALTER TABLE settings DROP COLUMN theme');
    oldDatabase.execute('ALTER TABLE settings DROP COLUMN keep_history');
    oldDatabase.execute('ALTER TABLE settings DROP COLUMN selection_mode');
    oldDatabase.execute('ALTER TABLE settings DROP COLUMN result_view');
    oldDatabase.execute('ALTER TABLE scope DROP COLUMN coverage_revision');
    oldDatabase.execute('PRAGMA user_version = 1');
    oldDatabase.close();
    session = MetadataSession(databasePath, platform);
    expectEqual(session.configured, true);
    expectEqual(session.search(const SearchSpec('rename')).files.length, 1);
    renamed.deleteSync();
    expectEqual(session.search(const SearchSpec('rename')).files.isEmpty, true);

    session.configure([platform.select(child.path, includeHidden: true)]);
    await session.reconcile();
    expectEqual(
      session.search(const SearchSpec('private')).files.single.path,
      hidden.path,
    );
    expectEqual(session.search(const SearchSpec('.env')).files.isEmpty, true);
    session.configure([]);
    expectEqual(
      session.search(const SearchSpec('private')).files.isEmpty,
      true,
    );
    expectEqual(session.pathFor(hidden.path), null);
    expectEqual(excluded.existsSync(), true);
    session.configure([broad]);
    await session.reconcile();
    expectEqual(session.search(const SearchSpec('Invoice')).files.length, 1);
    session.configure([broad], exclusions: [broad]);
    expectEqual(session.pathFor(second.path), null);
    expectEqual(
      session.search(const SearchSpec('Invoice')).files.isEmpty,
      true,
    );
    session.close();
    session = MetadataSession(databasePath, platform);
    await session.reconcile();
    expectEqual(session.exclusions.single.root, root.path);
    expectEqual(
      session.search(const SearchSpec('Invoice')).files.isEmpty,
      true,
    );
    session.configure([broad], exclusions: []);
    await session.reconcile();
    expectEqual(session.pathFor(second.path), second.path);

    final offlineRoot = root.renameSync(
      path.join(workspace.path, 'offline-root'),
    );
    try {
      await session.reconcile();
      expectEqual(session.pathFor(second.path), null);
      expectEqual(
        session.search(const SearchSpec('Invoice')).files.isEmpty,
        true,
      );
    } finally {
      offlineRoot.renameSync(root.path);
    }
    await session.reconcile();
    expectEqual(session.pathFor(second.path), second.path);
    await _verifyProgressiveSearch(session, root);
    await _verifyFilenameFragments(session, root);
    await _verifyVisibleFilenameScope(session, root, platform);
    await _verifyNativeUpdates(session, broad, root);
    await _verifyWorker(workspace, child);
  } finally {
    session.close();
    final workspaceRoot = Directory.current.resolveSymbolicLinksSync();
    final fixturePath = workspace.resolveSymbolicLinksSync();
    if (!path.isWithin(workspaceRoot, fixturePath))
      throw StateError('Unexpected fixture directory.');
    Directory(fixturePath).deleteSync(recursive: true);
  }
  stdout.writeln('Windows metadata integration checks passed.');
}

Future<void> _verifyProgressiveSearch(
  MetadataSession session,
  Directory root,
) async {
  final prefix = File(path.join(root.path, 'Progressive prefix.txt'))
    ..writeAsStringSync('');
  final infix = File(path.join(root.path, 'A Progressive infix.txt'))
    ..writeAsStringSync('');
  final stale = [
    for (var index = 0; index < 400; index++)
      File(path.join(root.path, 'Crowded $index.txt'))..writeAsStringSync(''),
  ];
  final survivor = File(path.join(root.path, 'A Crowded survivor.txt'))
    ..writeAsStringSync('');
  await session.reconcile();
  for (final file in stale) {
    file.deleteSync();
  }
  final leading = <SearchResults>[];
  final complete = session.search(
    const SearchSpec('Progressive'),
    includeCoverage: false,
    onLeading: leading.add,
  );
  expectEqual(leading.single.files.single.path, prefix.path);
  expectEqual(complete.files.length, 2);
  expectEqual(complete.files.first.path, prefix.path);
  expectEqual(complete.files.last.path, infix.path);
  expectEqual(complete.coverage, null);
  final crowded = session.search(const SearchSpec('Crowded'));
  expectEqual(crowded.files.single.path, survivor.path);
  expectEqual(crowded.limited, true);
}

Future<void> _verifyFilenameFragments(
  MetadataSession session,
  Directory root,
) async {
  final photos = Directory(path.join(root.path, 'Fragment photos'))
    ..createSync();
  final phrase = File(path.join(photos.path, 'Photo Rosa.jpg'))
    ..writeAsStringSync('');
  final normalized = File(path.join(photos.path, 'Photo_Rosa.jpg'))
    ..writeAsStringSync('');
  final reversed = File(path.join(photos.path, 'rosa_photo_final.jpg'))
    ..writeAsStringSync('');
  final gap = File(path.join(photos.path, 'photo-final-rosa.jpg'))
    ..writeAsStringSync('');
  File(path.join(photos.path, 'Photo Dana.jpg')).writeAsStringSync('');
  File(path.join(photos.path, 'Rosa report.txt')).writeAsStringSync('');
  File(path.join(photos.path, 'Photo Rosa.txt')).writeAsStringSync('');
  final german = File(path.join(photos.path, 'Müller Bericht.pdf'))
    ..writeAsStringSync('');
  final hidden = File(path.join(photos.path, 'Rosa Photo Hidden.jpg'))
    ..writeAsStringSync('');
  expectEqual(
    (await Process.run('attrib.exe', ['+h', hidden.path])).exitCode,
    0,
  );
  await session.reconcile();

  final expected = {phrase.path, normalized.path, reversed.path, gap.path};
  for (final (query, order) in [
    ('photo rosa', SearchOrder.relevance),
    ('phot rosa', SearchOrder.relevance),
    ('rosa photo', SearchOrder.name),
    ('photo rosa', SearchOrder.modified),
  ]) {
    final result = session.search(
      SearchSpec(query, kind: FileKind.photos, order: order),
    );
    final found = result.files.map((file) => file.path).toSet();
    expectEqual(found.length, expected.length);
    expectEqual(found.containsAll(expected), true);
    if (query == 'photo rosa' && order == SearchOrder.relevance) {
      expectEqual(result.files.first.path, phrase.path);
    }
  }
  expectEqual(
    session.search(const SearchSpec('bericht mueller')).files.single.path,
    german.path,
  );
}

Future<void> _verifyVisibleFilenameScope(
  MetadataSession session,
  Directory root,
  WindowsFiles platform,
) async {
  final programs = Directory(path.join(root.path, 'Program Files'))
    ..createSync();
  final visible = File(path.join(programs.path, 'VisibleProgramFixture.exe'))
    ..writeAsStringSync('synthetic');
  final hidden = Directory(path.join(programs.path, 'HiddenFolder'))
    ..createSync();
  final hiddenFile = File(path.join(hidden.path, 'HiddenProgramFixture.exe'))
    ..writeAsStringSync('synthetic');
  final secret = File(path.join(programs.path, '.env'))..writeAsStringSync('');
  expectEqual(
    (await Process.run('attrib.exe', ['+h', hidden.path])).exitCode,
    0,
  );
  expectEqual(platform.eligibleWatchPath(visible.path), true);
  expectEqual(platform.allowedPath(visible.path, includeHidden: false), true);
  expectEqual(
    platform.allowedPath(visible.path, includeHidden: false, forContent: true),
    false,
  );
  expectEqual(
    platform.allowedPath(hiddenFile.path, includeHidden: false),
    false,
  );
  expectEqual(platform.eligibleWatchPath(secret.path), false);
  await session.reconcile();
  expectEqual(
    session.search(const SearchSpec('VisibleProgramFixture')).files.single.path,
    visible.path,
  );
  expectEqual(
    session.search(const SearchSpec('HiddenProgramFixture')).files.isEmpty,
    true,
  );
  final old = File(path.join(root.path, 'AlreadyIndexedFixture.txt'))
    ..writeAsStringSync('synthetic');
  final scope = platform.select(root.path, includeHidden: false);
  const checkpoint = (journalId: 31, cursor: 120, rootId: 42);
  expectEqual(
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield (path: old.path, isDirectory: false, modified: 0, bytes: 9);
    }, response: () => (checkpoint: checkpoint, snapshot: true)),
    true,
  );
  expectEqual(
    await session.mergeNativeSnapshot(
      scope,
      (_) async* {
        yield (path: visible.path, isDirectory: false, modified: 0, bytes: 9);
      },
      response: () => (checkpoint: checkpoint, snapshot: true),
      expandsCoverage: () => true,
    ),
    true,
  );
  expectEqual(session.pathFor(old.path), old.path);
  expectEqual(session.pathFor(visible.path), visible.path);
  expectEqual(session.checkpoint(scope), checkpoint);
  expectEqual(session.needsFilenameCoverage(scope), false);
}

Future<void> _verifyNativeUpdates(
  MetadataSession session,
  SearchScope scope,
  Directory root,
) async {
  session.configure([scope]);
  final german = File(path.join(root.path, 'Müller Vertrag.pdf'))
    ..writeAsStringSync('synthetic');
  final entry = (path: german.path, isDirectory: false, modified: 0, bytes: 9);
  const first = (journalId: 31, cursor: 120, rootId: 42);
  expectEqual(
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield entry;
    }, response: () => (checkpoint: first, snapshot: true)),
    true,
  );
  expectEqual(session.checkpoint(scope), first);
  session.configure(
    [scope],
    exclusions: const [],
    mode: LocationSelectionMode.allVisible,
  );
  expectEqual(session.checkpoint(scope), first);
  expectEqual(session.selectionMode, LocationSelectionMode.allVisible);
  expectEqual(
    session.search(const SearchSpec('muellervertrag')).files.single.path,
    german.path,
  );
  expectEqual(
    session.search(const SearchSpec('mulervertrag')).files.single.path,
    german.path,
  );
  expectEqual(
    session
        .search(const SearchSpec('', kind: FileKind.documents))
        .files
        .single
        .path,
    german.path,
  );
  expectEqual(
    session.search(const SearchSpec('', kind: FileKind.photos)).files.isEmpty,
    true,
  );

  final renamed = german.renameSync(path.join(root.path, 'Straße.pdf'));
  const next = (journalId: 31, cursor: 240, rootId: 42);
  expectEqual(
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield (path: root.path, isDirectory: true, modified: 0, bytes: 0);
    }, response: () => (checkpoint: next, snapshot: false)),
    true,
  );
  expectEqual(session.checkpoint(scope), next);
  expectEqual(
    session.search(const SearchSpec('strasse')).files.single.path,
    renamed.path,
  );
  expectEqual(
    session.search(const SearchSpec('muellervertrag')).files.isEmpty,
    true,
  );
  expectEqual(session.pathFor(german.path), null);

  final arrived = File(path.join(root.path, 'Arrived while delayed.txt'))
    ..writeAsStringSync('synthetic');
  try {
    await session.mergeNativeSnapshot(scope, (_) async* {
      throw const IndexReaderFailure(
        'header',
        'pipe-closed-before-header',
        canRetry: true,
      );
    }, response: () => null);
    throw ArgumentError('The fixture request should fail before its header.');
  } on IndexReaderFailure {
    expectEqual(session.checkpoint(scope), next);
    expectEqual(
      session.search(const SearchSpec('Arrived while delayed')).files.isEmpty,
      true,
    );
  }
  const recovered = (journalId: 31, cursor: 280, rootId: 42);
  expectEqual(
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield (path: root.path, isDirectory: true, modified: 0, bytes: 0);
    }, response: () => (checkpoint: recovered, snapshot: false)),
    true,
  );
  expectEqual(session.checkpoint(scope), recovered);
  expectEqual(
    session.search(const SearchSpec('Arrived while delayed')).files.single.path,
    arrived.path,
  );

  try {
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield entry;
      throw StateError('Interrupted fixture stream.');
    }, response: () => (checkpoint: first, snapshot: true));
    throw ArgumentError('An interrupted snapshot should fail.');
  } on StateError {
    expectEqual(session.checkpoint(scope), recovered);
    expectEqual(session.pathFor(renamed.path), renamed.path);
  }

  Future<void> replayRoot(int cursor, {String? replacedFolder}) async {
    final checkpoint = (journalId: 31, cursor: cursor, rootId: 42);
    expectEqual(
      await session.mergeNativeSnapshot(scope, (_) async* {
        yield (path: root.path, isDirectory: true, modified: 0, bytes: 0);
        if (replacedFolder != null) {
          yield (
            path: replacedFolder,
            isDirectory: true,
            modified: 0,
            bytes: 1,
          );
        }
      }, response: () => (checkpoint: checkpoint, snapshot: false)),
      true,
    );
    expectEqual(session.checkpoint(scope), checkpoint);
  }

  final moved = Directory(path.join(root.path, 'Incoming', 'Nested'))
    ..createSync(recursive: true);
  final nestedFile = File(path.join(moved.path, 'Nested proof.txt'))
    ..writeAsStringSync('synthetic');
  await replayRoot(300);
  expectEqual(
    session.search(const SearchSpec('Nested proof')).files.single.path,
    nestedFile.path,
  );
  final previousFolder = moved.parent;
  final movedFolder = previousFolder.renameSync(
    path.join(root.path, 'Renamed folder'),
  );
  await replayRoot(320);
  expectEqual(session.pathFor(nestedFile.path), null);
  final movedPath = path.join(movedFolder.path, 'Nested', 'Nested proof.txt');
  expectEqual(
    session.search(const SearchSpec('Nested proof')).files.single.path,
    movedPath,
  );
  File(movedPath).deleteSync();
  Directory(path.dirname(movedPath)).deleteSync();
  movedFolder.deleteSync();
  await replayRoot(340);
  expectEqual(session.pathFor(movedPath), null);

  final replacementRoot = Directory(path.join(root.path, 'Reusable'));
  Directory(
    path.join(replacementRoot.path, 'Nested'),
  ).createSync(recursive: true);
  final previousFile = File(
    path.join(replacementRoot.path, 'Nested', 'Old name.txt'),
  )..writeAsStringSync('synthetic');
  await replayRoot(360);
  expectEqual(session.pathFor(previousFile.path), previousFile.path);
  final movedAway = replacementRoot.renameSync(
    path.join(root.path, 'Moved away'),
  );
  Directory(
    path.join(replacementRoot.path, 'Nested'),
  ).createSync(recursive: true);
  final replacementFile = File(
    path.join(replacementRoot.path, 'Nested', 'Replacement proof.txt'),
  )..writeAsStringSync('synthetic');
  await replayRoot(380, replacedFolder: replacementRoot.path);
  expectEqual(session.pathFor(previousFile.path), null);
  expectEqual(
    session.search(const SearchSpec('Replacement proof')).files.single.path,
    replacementFile.path,
  );
  expectEqual(
    session.pathFor(path.join(movedAway.path, 'Nested', 'Old name.txt')),
    path.join(movedAway.path, 'Nested', 'Old name.txt'),
  );
  replacementFile.deleteSync();
  replacementFile.parent.deleteSync();
  replacementRoot.deleteSync();
  File(replacementRoot.path).writeAsStringSync('synthetic');
  await replayRoot(400);
  expectEqual(session.pathFor(replacementFile.path), null);
  expectEqual(session.pathFor(replacementRoot.path), replacementRoot.path);

  final identity = await Process.run('whoami.exe', [
    '/user',
    '/fo',
    'csv',
    '/nh',
  ]);
  final sid = RegExp(
    r'S-1-\d+(?:-\d+)+',
  ).firstMatch(identity.stdout as String)!.group(0);

  final branch = Directory(path.join(root.path, 'Policy branch'))..createSync();
  final sibling = Directory(path.join(root.path, 'Policy sibling'))
    ..createSync();
  await replayRoot(420);
  final proof = File(path.join(branch.path, 'Policy evidence.txt'))
    ..writeAsStringSync('synthetic');
  final unrelated = File(path.join(sibling.path, 'Unrelated evidence.txt'))
    ..writeAsStringSync('synthetic');
  Map<String, int>? policyCounts;
  final parentHint = (
    path: root.path,
    isDirectory: true,
    modified: 0,
    bytes: 0,
  );
  final branchHint = (
    path: branch.path,
    isDirectory: true,
    modified: 0,
    bytes: refreshSubtreeHint | securityRefreshHint,
  );
  Future<bool> policyReplay(
    int cursor,
    List<DirectoryEntry> hints, {
    bool interrupted = false,
  }) => session.mergeNativeSnapshot(
    scope,
    (_) async* {
      yield* Stream.fromIterable(hints);
      if (interrupted) session.interruptDiscovery();
    },
    response: () => (
      checkpoint: (journalId: 31, cursor: cursor, rootId: 42),
      snapshot: false,
    ),
    onPolicyRefresh: (counts) => policyCounts = counts,
  );
  expectEqual(
    await policyReplay(440, [parentHint, branchHint], interrupted: true),
    false,
  );
  expectEqual(
    await policyReplay(440, [
      (path: branch.path, isDirectory: true, modified: 0, bytes: 8),
    ]),
    false,
  );
  expectEqual(session.checkpoint(scope)?.cursor, 420);
  expectEqual(policyCounts, null);
  expectEqual(await policyReplay(440, [parentHint, branchHint]), true);
  expectEqual(session.checkpoint(scope)?.cursor, 440);
  expectEqual(policyCounts?['subtreeHints'], 1);
  expectEqual(policyCounts?['permissionFolders'], 1);
  expectEqual(session.pathFor(proof.path), proof.path);
  expectEqual(session.pathFor(unrelated.path), null);

  final permission = await Process.run('icacls.exe', [
    branch.path,
    '/deny',
    '*$sid:(RD)',
  ]);
  expectEqual(permission.exitCode, 0);
  try {
    expectEqual(session.pathFor(proof.path), null);
    // Permission may be lost after the reader successfully queued the subtree.
    expectEqual(await policyReplay(460, [parentHint, branchHint]), true);
    expectEqual(session.checkpoint(scope)?.cursor, 460);
  } finally {
    final restored = await Process.run('icacls.exe', [
      branch.path,
      '/remove:d',
      '*$sid',
    ]);
    expectEqual(restored.exitCode, 0);
  }
  expectEqual(session.pathFor(proof.path), null);
  expectEqual(await policyReplay(480, [parentHint, branchHint]), true);
  expectEqual(session.pathFor(proof.path), proof.path);

  final hidden = await Process.run('attrib.exe', ['+h', branch.path]);
  expectEqual(hidden.exitCode, 0);
  try {
    final blocked = (
      path: root.path,
      isDirectory: true,
      modified: 0,
      bytes: reparseRefreshHint,
    );
    expectEqual(await policyReplay(500, [blocked]), true);
    expectEqual(session.checkpoint(scope)?.cursor, 500);
    expectEqual(policyCounts?['linkFolders'], 1);
    expectEqual(policyCounts?['subtreeHints'], 0);
  } finally {
    final visible = await Process.run('attrib.exe', ['-h', branch.path]);
    expectEqual(visible.exitCode, 0);
  }
  expectEqual(session.pathFor(proof.path), null);
  expectEqual(session.pathFor(unrelated.path), null);
  expectEqual(
    await policyReplay(520, [
      (
        path: root.path,
        isDirectory: true,
        modified: 0,
        bytes: refreshSubtreeHint | securityRefreshHint,
      ),
    ]),
    true,
  );
  expectEqual(session.pathFor(proof.path), proof.path);
  expectEqual(session.pathFor(unrelated.path), unrelated.path);

  session.clearCheckpoints();
  expectEqual(session.checkpoint(scope), null);

  final restricted = File(path.join(root.path, 'MetadataOnly.txt'))
    ..writeAsStringSync('synthetic');
  final deny = await Process.run('icacls.exe', [
    restricted.path,
    '/deny',
    '*$sid:(RD)',
  ]);
  expectEqual(deny.exitCode, 0);
  expectEqual(
    session.platform.canRead(restricted.path, isDirectory: false),
    false,
  );
  expectEqual(
    await session.mergeNativeSnapshot(scope, (_) async* {
      yield (path: restricted.path, isDirectory: false, modified: 0, bytes: 9);
    }),
    true,
  );
  expectEqual(session.search(const SearchSpec('MetadataOnly')).files.length, 1);
  expectEqual(session.pathFor(restricted.path), restricted.path);
  expectEqual(session.pathFor(restricted.path, forOpen: true), null);
}

Future<void> _verifyWorker(Directory workspace, Directory corpus) async {
  final worker = await IndexWorker.start(
    path.join(workspace.path, 'worker.sqlite'),
  );
  try {
    final initial = await worker.request<IndexStatus>('status');
    expectEqual(initial.configured, false);
    final added = File(path.join(corpus.path, 'native-required.txt'))
      ..writeAsStringSync('');
    await worker.request<Object?>('configure', (
      roots: [corpus.path],
      includeHidden: false,
      exclusions: <String>[],
      mode: LocationSelectionMode.selected,
    ));
    await Future<void>.delayed(const Duration(seconds: 1));
    expectEqual((await worker.request<IndexStatus>('status')).service, -2);
    expectEqual(await worker.request<String?>('path', added.path), null);
    final pages = await worker
        .search(const SearchSpec('native-required'))
        .toList();
    expectEqual(pages.single.files.isEmpty, true);
    expectEqual(await worker.request<String>('theme'), 'system');
    expectEqual(await worker.request<bool>('details-view'), true);
    await worker.request<Object?>('save-details-view', false);
    expectEqual(await worker.request<bool>('details-view'), false);
    await worker.request<Object?>('file-action-failed', ('copy', true));
    final events = await worker.request<List<Map<String, Object>>>(
      'diagnostics',
    );
    expectEqual(events.last['event'], 'file-action-failed');
    expectEqual(events.last['action'], 'copy');
    await worker.request<Object?>('save-theme', 'dark');
    expectEqual(await worker.request<String>('theme'), 'dark');
    expectEqual(await worker.request<bool>('keeps-history'), false);
    await worker.request<Object?>('remember-query', 'private query');
    expectEqual((await worker.request<List<String>>('history')).isEmpty, true);
    await worker.request<Object?>('set-history', true);
    await worker.request<Object?>('remember-query', 'sample');
    expectEqual(
      (await worker.request<List<String>>('history')).single,
      'sample',
    );
    await worker.request<Object?>('set-history', false);
    expectEqual((await worker.request<List<String>>('history')).isEmpty, true);
    await worker.request<Object?>('pause', true);
    expectEqual((await worker.request<IndexStatus>('status')).paused, true);
    await worker.request<Object?>('pause', false);
    await worker.request<Object?>('configure', (
      roots: <String>[],
      includeHidden: false,
      exclusions: <String>[],
      mode: LocationSelectionMode.selected,
    ));
    expectEqual(await worker.request<String?>('path', added.path), null);
  } finally {
    worker.close();
    // Let the worker release open files before removing fixtures on Windows.
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
