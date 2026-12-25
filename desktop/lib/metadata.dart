import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'content_catalog.dart';
import 'ntfs_source.dart'
    show
        JournalCheckpoint,
        folderRefreshHints,
        refreshSubtreeHint,
        securityRefreshHint,
        reparseRefreshHint;
import 'windows_files.dart';

enum SearchOrder { relevance, name, modified }

enum FileKind {
  all('All types', []),
  folders('Folders', []),
  documents('Documents', [
    'pdf',
    'txt',
    'doc',
    'docx',
    'odt',
    'rtf',
    'md',
    'xlsx',
    'xls',
    'ppt',
    'pptx',
    'csv',
  ]),
  photos('Photos', [
    'jpg',
    'jpeg',
    'png',
    'webp',
    'heic',
    'gif',
    'bmp',
    'tif',
    'tiff',
    'avif',
  ]),
  audio('Audio', ['mp3', 'wav', 'flac', 'm4a', 'aac', 'ogg', 'opus', 'wma']),
  videos('Videos', ['mp4', 'mkv', 'mov', 'avi', 'webm', 'm4v', 'wmv']);

  const FileKind(this.label, this.extensions);
  final String label;
  final List<String> extensions;
}

final _aVariants = RegExp('ä|a\u0308|ae');
final _oVariants = RegExp('ö|o\u0308|oe');
final _uVariants = RegExp('ü|u\u0308|ue');
final _nameSeparators = RegExp(r'[\s_-]+');
final _queryWhitespace = RegExp(r'\s+');

String _nameKey(String text) => text
    .toLowerCase()
    .replaceAll(_aVariants, 'a')
    .replaceAll(_oVariants, 'o')
    .replaceAll(_uVariants, 'u')
    .replaceAll('ß', 'ss')
    .replaceAll(_nameSeparators, '');

bool _nearName(String candidate, String query) {
  final end = candidate.indexOf('.');
  final name = end > 0 ? candidate.substring(0, end) : candidate;
  if ((name.length - query.length).abs() > 1) return false;
  if (name.length == query.length) {
    final differences = <int>[];
    for (var i = 0; i < name.length; i++) {
      if (name[i] != query[i]) differences.add(i);
      if (differences.length > 2) return false;
    }
    return differences.length < 2 ||
        (differences[1] == differences[0] + 1 &&
            name[differences[0]] == query[differences[1]] &&
            name[differences[1]] == query[differences[0]]);
  }
  final shorter = name.length < query.length ? name : query;
  final longer = name.length < query.length ? query : name;
  var first = 0;
  while (first < shorter.length && shorter[first] == longer[first]) {
    first++;
  }
  return shorter.substring(first) == longer.substring(first + 1);
}

final class SearchSpec {
  const SearchSpec(
    this.text, {
    this.extension = '',
    this.directory = '',
    this.drive = '',
    this.modifiedSince,
    this.minimumBytes,
    this.order = SearchOrder.relevance,
    this.kind = FileKind.all,
    this.offset = 0,
    this.tree,
    this.decisionMaker,
    this.decisionRanking,
    this.tracePage,
    this.meaningBudget,
  });
  final String text;
  final String extension;
  final String directory;
  final String drive;
  final DateTime? modifiedSince;
  final int? minimumBytes;
  final SearchOrder order;
  final FileKind kind;
  final int offset;
  final bool? tree;
  final bool? decisionMaker;
  final int? decisionRanking;
  final ({String path, int page})? tracePage;
  final Duration? meaningBudget;
}

typedef FileResult = ({
  String path,
  String name,
  int bytes,
  int modified,
  bool isDirectory,
});
typedef Coverage = ({int files, int folders, int bytes});
typedef _Grant = ({int id, SearchScope scope});

final class SearchResults {
  const SearchResults(
    this.files, {
    required this.limited,
    this.coverage,
    this.nextOffset,
  });
  final List<FileResult> files;
  final bool limited;
  final Coverage? coverage;
  final int? nextOffset;
}

final class MetadataSession {
  MetadataSession(String file, this.platform) : _db = sqlite3.open(file) {
    try {
      _db.execute('PRAGMA busy_timeout = 5000');
      _db.execute('PRAGMA foreign_keys = ON');
      _db.execute('PRAGMA journal_mode = WAL');
      _db.createFunction(
        functionName: 'name_key',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) => _nameKey(args.single as String),
      );
      _db.createFunction(
        functionName: 'parent_path',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) => p.windows.dirname(args.single as String),
      );
      _db.createFunction(
        functionName: 'search_path_key',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) => (args.single as String).toLowerCase(),
      );
      _transaction(() {
        _migrate();
        final catalog = ContentCatalog(_db)..install();
        // Older versions queued each revoked file as a physical deletion.
        // Keep real tombstones under current roots, including offline drives.
        final roots = scopes;
        if (roots.isNotEmpty &&
            roots.length <= 32 &&
            catalog.changeEnd > 10000 &&
            _db
                .select('SELECT 1 FROM content_change LIMIT 1 OFFSET 10000')
                .isNotEmpty &&
            _db
                .select('SELECT 1 FROM file_entry LIMIT 1 OFFSET 10000')
                .isEmpty) {
          final ranges = List.filled(
            roots.length,
            '(path >= ? AND path < ?)',
          ).join(' OR ');
          _db.execute(
            'DELETE FROM content_change WHERE NOT ($ranges) AND NOT EXISTS (SELECT 1 FROM file_entry f WHERE f.path=content_change.path)',
            [for (final scope in roots) ..._descendants(scope.root)],
          );
        }
      });
      _loadExclusions();
      paused = _db.select('SELECT paused FROM settings').single['paused'] == 1;
    } catch (_) {
      _db.close();
      rethrow;
    }
  }

  void _migrate() {
    final version =
        _db.select('PRAGMA user_version').single.values.single as int;
    if (version < 0 || version > 8) {
      throw StateError('The metadata database uses an unsupported version.');
    }
    if (version == 0) {
      _db.execute('''
          CREATE TABLE settings (id INTEGER PRIMARY KEY CHECK(id = 1), configured INTEGER NOT NULL);
          INSERT INTO settings VALUES (1, 0);
          CREATE TABLE scope (
            id INTEGER PRIMARY KEY AUTOINCREMENT, root TEXT NOT NULL, volume TEXT NOT NULL,
            include_hidden INTEGER NOT NULL, epoch INTEGER NOT NULL DEFAULT 0,
            UNIQUE(root, volume, include_hidden)
          );
          CREATE TABLE file_entry (
            id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL, folded_name TEXT NOT NULL, extension TEXT NOT NULL,
            modified INTEGER NOT NULL, byte_count INTEGER NOT NULL
          );
          CREATE TABLE scope_entry (
            scope_id INTEGER NOT NULL REFERENCES scope(id) ON DELETE CASCADE,
            file_id INTEGER NOT NULL REFERENCES file_entry(id) ON DELETE CASCADE,
            seen INTEGER NOT NULL, PRIMARY KEY(scope_id, file_id)
          );
          CREATE INDEX scope_entry_file ON scope_entry(file_id);
          PRAGMA user_version = 1;
      ''');
    }
    if (version < 2) {
      _db.execute('''
          ALTER TABLE file_entry ADD COLUMN is_directory INTEGER NOT NULL DEFAULT 0;
          ALTER TABLE settings ADD COLUMN paused INTEGER NOT NULL DEFAULT 0;
          UPDATE settings SET paused = 1 WHERE EXISTS (SELECT 1 FROM scope WHERE length(root) = 3);
          CREATE TABLE excluded_root (root TEXT NOT NULL, volume TEXT NOT NULL, PRIMARY KEY(root, volume));
          PRAGMA user_version = 2;
      ''');
    }
    if (version < 3) {
      _db.execute('''
          CREATE INDEX file_name_lookup ON file_entry(folded_name);
          PRAGMA user_version = 3;
      ''');
    }
    if (version < 4) {
      _db.execute('''
          ALTER TABLE file_entry ADD COLUMN name_key TEXT NOT NULL DEFAULT '';
          UPDATE file_entry SET name_key = name_key(name);
          CREATE INDEX file_name_key ON file_entry(name_key);
          ALTER TABLE file_entry ADD COLUMN parent_path TEXT NOT NULL DEFAULT '';
          UPDATE file_entry SET parent_path = parent_path(path);
          CREATE INDEX file_parent_lookup ON file_entry(parent_path);
          ALTER TABLE settings ADD COLUMN theme TEXT NOT NULL DEFAULT 'system';
          ALTER TABLE settings ADD COLUMN keep_history INTEGER NOT NULL DEFAULT 0;
          CREATE TABLE journal_checkpoint (
            scope_id INTEGER PRIMARY KEY REFERENCES scope(id) ON DELETE CASCADE,
            journal_id INTEGER NOT NULL, cursor INTEGER NOT NULL, root_id INTEGER NOT NULL
          );
          CREATE TABLE search_history (query TEXT PRIMARY KEY, used_at INTEGER NOT NULL);
          CREATE TABLE diagnostic_event (
            id INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL
          );
          PRAGMA user_version = 4;
      ''');
    }
    if (version < 5) {
      _db.execute('''
        ALTER TABLE settings ADD COLUMN selection_mode TEXT NOT NULL DEFAULT 'selected';
        PRAGMA user_version = 5;
      ''');
    }
    if (version < 6) {
      // Older snapshots omitted files whose metadata was readable.
      _db.execute('DELETE FROM journal_checkpoint; PRAGMA user_version = 6;');
    }
    if (version < 7) {
      _db.execute('''
        ALTER TABLE settings ADD COLUMN result_view TEXT NOT NULL DEFAULT 'details';
        PRAGMA user_version = 7;
      ''');
    }
    if (version < 8) {
      _db.execute('''
        ALTER TABLE scope ADD COLUMN coverage_revision INTEGER NOT NULL DEFAULT 0;
        PRAGMA user_version = 8;
      ''');
    }
  }

  final Database _db;
  final WindowsFiles platform;
  int _revision = 0;
  int _scopeRevision = 0;
  bool scanning = false;
  bool paused = false;
  int entriesChecked = 0;
  int _snapshotWriteMicros = 0;
  int get snapshotWriteMs => _snapshotWriteMicros ~/ 1000;
  Stopwatch? _indexClock;
  List<SearchScope> _exclusions = [];
  String? indexNotice;
  Coverage? _coverage;
  int _coverageRevision = -1;
  final _lastCoverage = Stopwatch()..start();
  int get elapsedSeconds => _indexClock?.elapsed.inSeconds ?? 0;
  int get revision => _revision;
  bool get configured =>
      _db.select('SELECT configured FROM settings').single['configured'] == 1;
  List<SearchScope> get scopes =>
      _grants().map((entry) => entry.scope).toList();
  List<SearchScope> get exclusions => List.unmodifiable(_exclusions);
  int get completedLocations =>
      _db
              .select('''
    SELECT count(*) FROM journal_checkpoint
    JOIN scope ON id = scope_id WHERE coverage_revision = 1
  ''')
              .single
              .values
              .single
          as int;
  LocationSelectionMode get selectionMode =>
      LocationSelectionMode.values.byName(
        _db
                .select('SELECT selection_mode FROM settings')
                .single['selection_mode']
            as String,
      );

  String get theme =>
      _db.select('SELECT theme FROM settings').single['theme'] as String;

  void setTheme(String theme) {
    if (!['system', 'light', 'dark'].contains(theme)) return;
    _db.execute('UPDATE settings SET theme = ? WHERE id = 1', [theme]);
  }

  bool get detailsView =>
      _db.select('SELECT result_view FROM settings').single['result_view'] ==
      'details';

  void setDetailsView(bool details) => _db.execute(
    'UPDATE settings SET result_view = ? WHERE id = 1',
    [details ? 'details' : 'list'],
  );

  List<String> get history => [
    for (final row in _db.select(
      'SELECT query FROM search_history ORDER BY used_at DESC',
    ))
      row['query'] as String,
  ];

  bool get keepsHistory =>
      _db.select('SELECT keep_history FROM settings').single['keep_history'] ==
      1;

  void setHistory(bool enabled) {
    _transaction(() {
      _db.execute('UPDATE settings SET keep_history = ?', [enabled ? 1 : 0]);
      if (!enabled) clearHistory();
    });
  }

  void rememberQuery(String query) {
    if (!keepsHistory || query.isEmpty || query.length > 256) return;
    _transaction(() {
      _db.execute('INSERT OR REPLACE INTO search_history VALUES (?, ?)', [
        query,
        DateTime.now().microsecondsSinceEpoch,
      ]);
      _db.execute('''
        DELETE FROM search_history WHERE query NOT IN (
          SELECT query FROM search_history ORDER BY used_at DESC LIMIT 20
        )
      ''');
    });
  }

  void clearHistory() => _db.execute('DELETE FROM search_history');

  void recordIndexEvent(String event, Map<String, Object> metrics) {
    final payload = jsonEncode({
      'timeUtc': DateTime.now().toUtc().toIso8601String(),
      'event': event,
      ...metrics,
    });
    _transaction(() {
      _db.execute('INSERT INTO diagnostic_event(payload) VALUES (?)', [
        payload,
      ]);
      _db.execute(
        'DELETE FROM diagnostic_event WHERE id <= last_insert_rowid() - 50',
      );
    });
  }

  List<Map<String, Object>> get indexEvents => [
    for (final row in _db.select(
      'SELECT payload FROM diagnostic_event ORDER BY id',
    ))
      (jsonDecode(row['payload'] as String) as Map).cast<String, Object>(),
  ];

  JournalCheckpoint? checkpoint(SearchScope scope) {
    final rows = _db.select(
      '''
      SELECT journal_id, cursor, root_id FROM journal_checkpoint
      JOIN scope ON id = scope_id
      WHERE root = ? AND volume = ? AND include_hidden = ?
    ''',
      [scope.root, scope.volume, scope.includeHidden ? 1 : 0],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      journalId: row['journal_id'] as int,
      cursor: row['cursor'] as int,
      rootId: row['root_id'] as int,
    );
  }

  bool needsFilenameCoverage(SearchScope scope) =>
      _db
          .select(
            '''
    SELECT coverage_revision FROM scope
    WHERE root = ? AND volume = ? AND include_hidden = ?
    ''',
            [scope.root, scope.volume, scope.includeHidden ? 1 : 0],
          )
          .singleOrNull?['coverage_revision'] ==
      0;

  void clearCheckpoints() {
    interruptDiscovery();
    _db.execute('DELETE FROM journal_checkpoint');
  }

  void setPaused(bool value) {
    _db.execute('UPDATE settings SET paused = ? WHERE id = 1', [value ? 1 : 0]);
    paused = value;
    _revision++;
  }

  List<_Grant> _grants() => [
    for (final row in _db.select(
      'SELECT id, root, volume, include_hidden FROM scope ORDER BY id',
    ))
      (
        id: row['id'] as int,
        scope: SearchScope(
          row['root'] as String,
          row['volume'] as String,
          row['include_hidden'] == 1,
        ),
      ),
  ];

  void _loadExclusions() {
    _exclusions = [
      for (final row in _db.select(
        'SELECT root, volume FROM excluded_root ORDER BY root',
      ))
        SearchScope(row['root'] as String, row['volume'] as String, true),
    ];
  }

  void configure(
    List<SearchScope> scopes, {
    List<SearchScope>? exclusions,
    LocationSelectionMode mode = LocationSelectionMode.selected,
    bool? prepareContents,
  }) {
    final verified = [for (final scope in scopes) _verifyScope(scope)];
    final excluded = exclusions == null
        ? null
        : [for (final scope in exclusions) _verifyScope(scope)];
    final exclusionsChanged =
        excluded != null &&
        (excluded.length != _exclusions.length ||
            excluded.any(
              (scope) =>
                  !_exclusions.any((stored) => _sameScope(scope, stored)),
            ));
    final clock = Stopwatch()..start();
    var scopeMs = 0, purgeMs = 0, removed = 0;
    _transaction(() {
      final original = _grants();
      final retained = original
          .where((g) => verified.any((s) => _sameScope(s, g.scope)))
          .length;
      final revoke = retained < original.length || exclusionsChanged;
      if (revoke) {
        // Scope changes invalidate the old feed. Seed the remaining rows
        // atomically and resume ordinary deletion events before commit.
        _db.execute('DROP TRIGGER IF EXISTS content_file_removed');
        _db.execute('DELETE FROM content_change');
        if (retained == 0) _db.execute('DELETE FROM scope_entry');
      }
      for (final stored in original) {
        if (!verified.any((scope) => _sameScope(scope, stored.scope))) {
          _db.execute('DELETE FROM scope WHERE id = ?', [stored.id]);
        }
      }
      for (final scope in verified) {
        _db.execute(
          'INSERT OR IGNORE INTO scope(root, volume, include_hidden) VALUES (?, ?, ?)',
          [scope.root, scope.volume, scope.includeHidden ? 1 : 0],
        );
      }
      if (exclusionsChanged) {
        _db.execute('DELETE FROM excluded_root');
        _db.execute('DELETE FROM journal_checkpoint');
        for (final scope in excluded) {
          _db.execute('INSERT OR IGNORE INTO excluded_root VALUES (?, ?)', [
            scope.root,
            scope.volume,
          ]);
          _db.execute(
            '''
            DELETE FROM scope_entry WHERE scope_id IN (SELECT id FROM scope WHERE volume = ?)
              AND file_id IN (SELECT id FROM file_entry WHERE path = ? OR (path >= ? AND path < ?))
          ''',
            [scope.volume, scope.root, ..._descendants(scope.root)],
          );
        }
      }
      _db.execute(
        'UPDATE settings SET configured = 1, selection_mode = ? WHERE id = 1',
        [mode.name],
      );
      if (prepareContents != null) {
        ContentCatalog(_db).setDefault(prepareContents);
      }
      scopeMs = clock.elapsedMilliseconds;
      if (revoke) {
        if (retained == 0) {
          _db.execute('DELETE FROM file_entry');
        } else {
          _purgeOrphans();
        }
        removed = _db.updatedRows;
        purgeMs = clock.elapsedMilliseconds - scopeMs;
        ContentCatalog(_db).install();
        _db.execute(
          'UPDATE content_catalog SET identity=lower(hex(randomblob(16))), seed_end=coalesce((SELECT max(id) FROM file_entry),0)',
        );
      }
    });
    try {
      recordIndexEvent('locations-saved', {
        'durationMs': clock.elapsedMilliseconds,
        'scopeMs': scopeMs,
        'purgeMs': purgeMs,
        'removedEntries': removed,
        'locations': verified.length,
      });
    } catch (_) {
      /* A committed save stays successful if diagnostics fail. */
    }
    _loadExclusions();
    _coverage = null;
    _scopeRevision++;
    _revision++;
  }

  SearchScope _verifyScope(SearchScope scope) {
    final current = platform.select(
      scope.root,
      includeHidden: scope.includeHidden,
    );
    if (current.volume != scope.volume)
      throw StateError('The selected drive changed.');
    return current;
  }

  bool _sameScope(SearchScope a, SearchScope b) =>
      a.root == b.root &&
      a.volume == b.volume &&
      a.includeHidden == b.includeHidden;

  bool _isExcluded(SearchScope scope, String path) => _exclusions.any(
    (root) => root.volume == scope.volume && root.contains(path),
  );

  bool eligibleChange(SearchScope scope, String path) =>
      scope.contains(path) &&
      platform.eligibleWatchPath(path) &&
      !_isExcluded(scope, path);

  void _beginIndex() {
    scanning = true;
    entriesChecked = 0;
    _snapshotWriteMicros = 0;
    _indexClock = Stopwatch()..start();
    _coverage = null;
  }

  void _endIndex() {
    scanning = false;
    _indexClock?.stop();
    _revision++;
  }

  Future<void> reconcile() async {
    if (scanning || paused) return;
    _beginIndex();
    indexNotice = null;
    final revision = _scopeRevision;
    var coverageKnown = true;
    try {
      final drives = platform.localDrives();
      for (final grant in _grants()) {
        if (revision != _scopeRevision) return;
        if (!platform.scopeAvailable(grant.scope, drives)) {
          coverageKnown = false;
          indexNotice = 'A selected location is unavailable.';
          continue;
        }
        if (_isExcluded(grant.scope, grant.scope.root)) continue;
        if (!await _scan(grant, grant.scope.root, revision))
          coverageKnown = false;
      }
      if (coverageKnown && revision == _scopeRevision) _updateCoverage();
    } finally {
      _endIndex();
    }
  }

  void interruptDiscovery() => _scopeRevision++;

  Future<bool> mergeNativeSnapshot(
    SearchScope scope,
    Stream<DirectoryEntry> Function(bool Function()) read, {
    ({JournalCheckpoint checkpoint, bool snapshot})? Function()? response,
    bool Function()? expandsCoverage,
    void Function(Map<String, int>)? onPolicyRefresh,
  }) async {
    if (paused || scanning) return false;
    final matches = _availableGrants().where(
      (grant) =>
          grant.scope.root == scope.root &&
          grant.scope.volume == scope.volume &&
          grant.scope.includeHidden == scope.includeHidden,
    );
    if (matches.isEmpty || _isExcluded(scope, scope.root)) return false;
    final grant = matches.single;
    final revision = _scopeRevision;
    bool cancelled() => revision != _scopeRevision;
    final previousEpoch = _epoch(grant.id);
    var epoch = previousEpoch;
    final batch = <DirectoryEntry>[];
    final dirtyFolders = <String, int>{};
    final slice = Stopwatch()..start();
    var firstBatch = true;
    var batchLimit = 1024;
    if (response == null) _beginIndex();
    indexNotice = null;
    try {
      await for (final entry in read(cancelled)) {
        if (cancelled()) return false;
        if (!scope.contains(entry.path) ||
            p.windows.normalize(entry.path) != entry.path ||
            !platform.eligibleWatchPath(entry.path) ||
            _isExcluded(scope, entry.path))
          continue;
        if (response?.call()?.snapshot == false) {
          if (!entry.isDirectory ||
              (entry.bytes & ~folderRefreshHints) != 0 ||
              (dirtyFolders.length >= 128 &&
                  !dirtyFolders.containsKey(entry.path))) {
            return false;
          }
          dirtyFolders.update(
            entry.path,
            (hints) => hints | entry.bytes,
            ifAbsent: () => entry.bytes,
          );
          continue;
        }
        if (!scanning) {
          _beginIndex();
          if (expandsCoverage?.call() != true) {
            epoch = previousEpoch + 1;
            _db.execute('UPDATE scope SET epoch = ? WHERE id = ?', [
              epoch,
              grant.id,
            ]);
          }
        }
        batch.add(entry);
        entriesChecked++;
        if (batch.length >= (firstBatch ? 128 : batchLimit) ||
            (batch.length >= 256 && slice.elapsedMilliseconds >= 60) ||
            paused) {
          if (!await _yieldIndex(revision, paced: false)) return false;
          final writeStarted = _snapshotWriteMicros;
          _writeSnapshotBatch(grant.id, epoch, batch);
          if (!firstBatch) {
            final writeMicros = _snapshotWriteMicros - writeStarted;
            if (writeMicros > 50000 && batchLimit > 256) {
              batchLimit ~/= 2;
            } else if (writeMicros < 20000 &&
                batchLimit < 4096 &&
                batch.length == batchLimit) {
              batchLimit *= 2;
            }
          }
          batch.clear();
          firstBatch = false;
          slice.reset();
        }
      }
      if (!await _yieldIndex(revision, paced: false)) return false;
      if (batch.isNotEmpty) _writeSnapshotBatch(grant.id, epoch, batch);
      if (response != null) {
        final complete = response();
        if (complete == null ||
            !platform.scopeAvailable(scope, platform.localDrives())) {
          return false;
        }
        final checkpoint = complete.checkpoint;
        var permissionFolders = 0;
        var linkFolders = 0;
        var subtrees = 0;
        if (dirtyFolders.isNotEmpty) {
          _beginIndex();
          final refreshedSubtrees = <String>{};
          final folders = dirtyFolders.keys.toList()
            ..sort((first, second) => first.length.compareTo(second.length));
          // A shallow parent hint can discover a new policy-affected child first.
          final policyReplay = dirtyFolders.values.any(
            (hints) => hints & (securityRefreshHint | reparseRefreshHint) != 0,
          );
          for (final folder in folders) {
            final hints = dirtyFolders[folder]!;
            final subtree = hints & refreshSubtreeHint != 0;
            if (subtree) subtrees++;
            if (hints & securityRefreshHint != 0) permissionFolders++;
            if (hints & reparseRefreshHint != 0) linkFolders++;
            if (!await _refreshNativeFolder(
              grant,
              folder,
              revision,
              refreshedSubtrees,
              subtree: subtree,
              policyReplay: policyReplay,
            )) {
              return false;
            }
          }
        }
        if (cancelled() ||
            (!complete.snapshot &&
                (!platform.scopeAvailable(scope, platform.localDrives()) ||
                    !_authorized(scope.root, [grant], isDirectory: true)))) {
          return false;
        }
        _transaction(() {
          if (complete.snapshot) {
            final additive = expandsCoverage?.call() == true;
            if (!additive) {
              // An empty full snapshot still replaces the prior generation.
              epoch = previousEpoch + 1;
              _db.execute(
                'DELETE FROM scope_entry WHERE scope_id = ? AND seen <> ?',
                [grant.id, epoch],
              );
              _purgeOrphans();
            }
            _db.execute(
              'UPDATE scope SET epoch = ?, coverage_revision = 1 WHERE id = ?',
              [epoch, grant.id],
            );
          }
          _db.execute(
            '''
            INSERT INTO journal_checkpoint VALUES (?, ?, ?, ?)
            ON CONFLICT(scope_id) DO UPDATE SET
              journal_id = excluded.journal_id, cursor = excluded.cursor,
              root_id = excluded.root_id
            WHERE journal_checkpoint.journal_id <> excluded.journal_id OR
                  journal_checkpoint.cursor <> excluded.cursor OR
                  journal_checkpoint.root_id <> excluded.root_id
          ''',
            [
              grant.id,
              checkpoint.journalId,
              checkpoint.cursor,
              checkpoint.rootId,
            ],
          );
        });
        if (permissionFolders != 0 || linkFolders != 0) {
          onPolicyRefresh?.call({
            'folderHints': dirtyFolders.length,
            'subtreeHints': subtrees,
            'permissionFolders': permissionFolders,
            'linkFolders': linkFolders,
            'entriesChecked': entriesChecked,
          });
        }
        if (complete.snapshot && !scanning) _revision++;
      }
      return true;
    } finally {
      if (scanning) _endIndex();
    }
  }

  Future<bool> _refreshNativeFolder(
    _Grant grant,
    String folder,
    int revision,
    Set<String> refreshedSubtrees, {
    required bool subtree,
    required bool policyReplay,
  }) async {
    if (revision != _scopeRevision) return false;
    if (refreshedSubtrees.contains(folder)) return true;
    if (!_authorized(folder, [grant], isDirectory: true)) {
      if (policyReplay) return _pruneUnavailableNativeBranch(grant, folder);
      // Topology changes also queue the parent, which handles removed branches.
      return subtree &&
          FileSystemEntity.typeSync(folder, followLinks: false) ==
              FileSystemEntityType.notFound;
    }
    final previous = _db.select(
      '''
      SELECT id, path, is_directory FROM file_entry
      JOIN scope_entry ON file_id = id
      WHERE parent_path = ? AND scope_id = ?
      ''',
      [folder, grant.id],
    );
    final knownDirectories = {
      for (final row in previous)
        if (row['is_directory'] == 1) row['path'] as String,
    };
    final present = <String, bool>{};
    final entries = <DirectoryEntry>[];
    final changedDirectories = <DirectoryEntry>[];
    final listableFolders = <String, bool>{};
    var listed = 0;
    await for (final entry in platform.listDirectory(
      folder,
      includeHidden: grant.scope.includeHidden,
    )) {
      if (revision != _scopeRevision) return false;
      if (policyReplay && ++listed % 256 == 0 && !await _yieldIndex(revision))
        return false;
      if (entry == null ||
          !eligibleChange(grant.scope, entry.path) ||
          !_authorized(
            entry.path,
            [grant],
            isDirectory: entry.isDirectory,
            listableFolders: listableFolders,
          ))
        continue;
      present[entry.path] = entry.isDirectory;
      entriesChecked++;
      if (entry.isDirectory &&
          (subtree || !knownDirectories.contains(entry.path))) {
        changedDirectories.add(entry);
        continue;
      }
      entries.add(entry);
      if (entries.length >= 512) {
        if (!await _yieldIndex(revision)) return false;
        _writeBatch(grant.id, _epoch(grant.id), entries);
        entries.clear();
      }
    }
    if (!await _yieldIndex(revision)) return false;
    if (!_authorized(folder, [grant], isDirectory: true)) {
      return policyReplay && _pruneUnavailableNativeBranch(grant, folder);
    }
    if (entries.isNotEmpty) _writeBatch(grant.id, _epoch(grant.id), entries);
    for (final directory in changedDirectories) {
      if (!await _refreshNativeFolder(
        grant,
        directory.path,
        revision,
        refreshedSubtrees,
        subtree: true,
        policyReplay: policyReplay,
      )) {
        return false;
      }
      // Record the directory only once its subtree is ready for checkpointing.
      if (policyReplay &&
          !_authorized(directory.path, [grant], isDirectory: true)) {
        if (!_pruneUnavailableNativeBranch(grant, directory.path)) return false;
        continue;
      }
      _writeBatch(grant.id, _epoch(grant.id), [directory]);
    }
    _transaction(() {
      for (final row in previous) {
        final path = row['path'] as String;
        final stillPresent = present.containsKey(path);
        if (stillPresent &&
            (row['is_directory'] != 1 || present[path] == true)) {
          continue;
        }
        if (row['is_directory'] == 1) {
          _db.execute(
            '''
            DELETE FROM scope_entry WHERE scope_id = ? AND file_id IN (
              SELECT id FROM file_entry WHERE (path = ? AND ?) OR (path >= ? AND path < ?)
            )
          ''',
            [grant.id, path, stillPresent ? 0 : 1, ..._descendants(path)],
          );
        } else {
          _db.execute(
            'DELETE FROM scope_entry WHERE scope_id = ? AND file_id = ?',
            [grant.id, row['id']],
          );
        }
        _purgeOrphans(path: path);
      }
    });
    if (subtree) refreshedSubtrees.add(folder);
    return true;
  }

  bool _pruneUnavailableNativeBranch(_Grant grant, String folder) {
    final scope = grant.scope;
    if (folder == scope.root ||
        !platform.scopeAvailable(scope, platform.localDrives()) ||
        !_authorized(scope.root, [grant], isDirectory: true)) {
      return false;
    }
    _removeScopePath(grant.id, folder);
    return true;
  }

  void _removeScopePath(int grantId, String path) {
    _transaction(() {
      _db.execute(
        '''
        DELETE FROM scope_entry WHERE scope_id = ? AND file_id IN
          (SELECT id FROM file_entry WHERE path = ? OR (path >= ? AND path < ?))
        ''',
        [grantId, path, ..._descendants(path)],
      );
      _purgeOrphans(path: path);
    });
  }

  Future<void> refreshFiles(Set<String> paths) async {
    if (paused || scanning || paths.isEmpty) return;
    _beginIndex();
    final grants = _availableGrants();
    final revision = _scopeRevision;
    try {
      for (final path in paths) {
        if (!await _yieldIndex(revision)) return;
        for (final grant in grants) {
          if (!eligibleChange(grant.scope, path)) continue;
          final type = FileSystemEntity.typeSync(path, followLinks: false);
          final directory = type == FileSystemEntityType.directory;
          if ((directory || type == FileSystemEntityType.file) &&
              _authorized(path, [grant], isDirectory: directory)) {
            if (directory) {
              await _scan(
                grant,
                path,
                revision,
                full: path == grant.scope.root,
              );
            } else {
              final stat = FileStat.statSync(path);
              if (stat.type == FileSystemEntityType.file) {
                _writeBatch(grant.id, _epoch(grant.id), [
                  (
                    path: path,
                    isDirectory: false,
                    modified: stat.modified.millisecondsSinceEpoch,
                    bytes: stat.size,
                  ),
                ]);
                entriesChecked++;
              }
            }
          } else {
            _removeScopePath(grant.id, path);
          }
          if (revision != _scopeRevision) return;
        }
      }
      if (_lastCoverage.elapsed.inSeconds >= 10 &&
          indexNotice == null &&
          grants.length == _grants().length)
        _updateCoverage();
    } finally {
      _endIndex();
    }
  }

  List<String> _descendants(String parent) {
    final prefix = parent.endsWith('\\') ? parent : '$parent\\';
    // The byte after backslash in SQLite's binary collation is ']'.
    return [prefix, '${prefix.substring(0, prefix.length - 1)}]'];
  }

  int _epoch(int id) =>
      _db.select('SELECT epoch FROM scope WHERE id = ?', [id]).single['epoch']
          as int;

  Future<bool> _yieldIndex(int revision, {bool paced = true}) async {
    await Future<void>.delayed(
      paced ? const Duration(milliseconds: 14) : Duration.zero,
    );
    while (paused && revision == _scopeRevision) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return revision == _scopeRevision;
  }

  Future<bool> _scan(
    _Grant grant,
    String root,
    int revision, {
    bool full = true,
  }) async {
    if (!await _yieldIndex(revision)) return false;
    final id = grant.id;
    final scope = grant.scope;
    if (full)
      _db.execute('UPDATE scope SET epoch = epoch + 1 WHERE id = ?', [id]);
    final epoch = _epoch(id);
    final pending = [root];
    final batch = <DirectoryEntry>[];
    final slice = Stopwatch()..start();
    final rootStat = FileStat.statSync(root);
    if (rootStat.type != FileSystemEntityType.directory) return false;
    if (p.windows.basename(root).isNotEmpty) {
      batch.add((
        path: root,
        isDirectory: true,
        modified: rootStat.modified.millisecondsSinceEpoch,
        bytes: 0,
      ));
    }
    var complete = true;
    while (pending.isNotEmpty && revision == _scopeRevision) {
      final directory = pending.removeLast();
      if (!platform.allowedPath(
        directory,
        includeHidden: scope.includeHidden,
      )) {
        complete = false;
        continue;
      }
      try {
        await for (final entry in platform.listDirectory(
          directory,
          includeHidden: scope.includeHidden,
        )) {
          if (revision != _scopeRevision) return false;
          entriesChecked++;
          if (entry != null && !_isExcluded(scope, entry.path)) {
            if (entry.isDirectory) pending.add(entry.path);
            batch.add(entry);
          }
          if (batch.length >= 128 || slice.elapsedMilliseconds >= 8 || paused) {
            if (!await _yieldIndex(revision)) return false;
            _writeBatch(id, epoch, batch);
            batch.clear();
            slice.reset();
          }
        }
      } on FileSystemException catch (error) {
        complete = false;
        indexNotice =
            'Some folders could not be read${error.osError == null ? '' : ' (Windows code ${error.osError!.errorCode})'}.';
      }
    }
    if (!await _yieldIndex(revision)) return false;
    if (batch.isNotEmpty) _writeBatch(id, epoch, batch);
    if (!full) return complete;
    if (complete && platform.scopeAvailable(scope, platform.localDrives())) {
      _transaction(() {
        _db.execute(
          'DELETE FROM scope_entry WHERE scope_id = ? AND seen <> ?',
          [id, epoch],
        );
        _purgeOrphans();
      });
      return true;
    }
    indexNotice ??= 'A selected location changed during indexing.';
    return false;
  }

  void _writeSnapshotBatch(int id, int epoch, List<DirectoryEntry> batch) {
    final timer = Stopwatch()..start();
    _writeBatch(id, epoch, batch);
    _snapshotWriteMicros += timer.elapsedMicroseconds;
  }

  void _writeBatch(int id, int epoch, List<DirectoryEntry> batch) {
    _transaction(() {
      final fileStatement = _db.prepare('''
        INSERT INTO file_entry(path, name, folded_name, extension, modified, byte_count, is_directory, name_key, parent_path)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(path) DO UPDATE SET
        modified = excluded.modified, byte_count = excluded.byte_count,
        extension = excluded.extension, is_directory = excluded.is_directory
      ''');
      final scopeStatement = _db.prepare('''
        INSERT INTO scope_entry(scope_id, file_id, seen)
        SELECT ?, id, ? FROM file_entry WHERE path = ?
        ON CONFLICT(scope_id, file_id) DO UPDATE SET seen = excluded.seen
      ''');
      try {
        for (final entry in batch) {
          final name = p.windows.basename(entry.path);
          fileStatement.execute([
            entry.path,
            name,
            name.toLowerCase(),
            entry.isDirectory ? '' : p.windows.extension(name).toLowerCase(),
            entry.modified,
            entry.bytes,
            entry.isDirectory ? 1 : 0,
            _nameKey(name),
            p.windows.dirname(entry.path),
          ]);
          scopeStatement.execute([id, epoch, entry.path]);
        }
      } finally {
        scopeStatement.close();
        fileStatement.close();
      }
    });
    _revision++;
  }

  void _purgeOrphans({String? path}) => _db.execute('''
    DELETE FROM file_entry WHERE NOT EXISTS (
      SELECT 1 FROM scope_entry WHERE file_id = file_entry.id
    )
    ${path == null ? '' : 'AND (path = ? OR (path >= ? AND path < ?))'}
  ''', path == null ? [] : [path, ..._descendants(path)]);

  void _updateCoverage() {
    final grants = _availableGrants();
    if (grants.isEmpty) {
      _coverage = (files: 0, folders: 0, bytes: 0);
      _coverageRevision = _revision;
      return;
    }
    final ids = List.filled(grants.length, '?').join(',');
    final row = _db
        .select(
          '''SELECT count(*) - coalesce(sum(is_directory), 0) AS files,
                    coalesce(sum(is_directory), 0) AS folders,
                    coalesce(sum(byte_count), 0) AS bytes
             FROM file_entry
             WHERE EXISTS (
               SELECT 1 FROM scope_entry WHERE file_id = file_entry.id AND scope_id IN ($ids)
             )''',
          [for (final grant in grants) grant.id],
        )
        .single;
    _coverage = (
      files: row['files'] as int,
      folders: row['folders'] as int,
      bytes: row['bytes'] as int,
    );
    _coverageRevision = _revision;
    _lastCoverage.reset();
  }

  Coverage? get coverage {
    if (_coverageRevision != _revision &&
        (!scanning || _lastCoverage.elapsed.inSeconds >= 3)) {
      _updateCoverage();
    }
    return _coverage;
  }

  SearchResults search(
    SearchSpec spec, {
    bool leadingOnly = false,
    bool includeCoverage = true,
    void Function(SearchResults)? onLeading,
  }) {
    final grants = _availableGrants();
    if (grants.isEmpty) return const SearchResults([], limited: false);
    final needle = spec.text.trim().toLowerCase();
    final terms = needle.split(_queryWhitespace).toSet().toList()
      ..sort((first, second) => second.length.compareTo(first.length));
    final useFragments = terms.length > 1 && terms.length <= 12;
    final fragmentPredicates = <String>[];
    final fragmentParameters = <String>[];
    if (useFragments) {
      for (final term in terms) {
        final key = _nameKey(term);
        fragmentParameters.add(term);
        if (key.isEmpty) {
          fragmentPredicates.add('instr(folded_name, ?) > 0');
        } else {
          fragmentPredicates.add(
            '(instr(folded_name, ?) > 0 OR instr(name_key, ?) > 0)',
          );
          fragmentParameters.add(key);
        }
      }
    }
    final fragmentMatch = fragmentPredicates.join(' AND ');
    final extension = spec.extension.trim().toLowerCase();
    final ids = List.filled(grants.length, '?').join(',');
    final kindFilter = switch (spec.kind) {
      FileKind.all => '',
      FileKind.folders => 'AND is_directory = 1',
      final kind =>
        'AND extension IN (${kind.extensions.map((ext) => "'.$ext'").join(',')})',
    };
    final constraints = [
      extension,
      extension.isEmpty || extension.startsWith('.')
          ? extension
          : '.$extension',
      spec.modifiedSince?.millisecondsSinceEpoch,
      spec.modifiedSince?.millisecondsSinceEpoch,
      spec.minimumBytes,
      spec.minimumBytes,
      spec.directory.trim(),
      _directoryPrefix(spec.directory).toLowerCase(),
      spec.drive,
      spec.drive.toLowerCase(),
      for (final grant in grants) grant.id,
    ];
    ResultSet select(
      String match,
      List<Object?> parameters,
      String order,
      int limit, {
      List<Object?> orderParameters = const [],
    }) => _db.select(
      '''
      SELECT path, name, byte_count, modified, is_directory FROM file_entry
      WHERE $match
        AND (? = '' OR extension = ?)
        AND (? IS NULL OR modified >= ?)
        AND (? IS NULL OR byte_count >= ?)
        AND (? = '' OR instr(search_path_key(path), ?) = 1)
        AND (? = '' OR instr(lower(path), ?) = 1)
        $kindFilter
        AND EXISTS (SELECT 1 FROM scope_entry WHERE file_id = file_entry.id AND scope_id IN ($ids))
      ORDER BY $order LIMIT ? OFFSET ?
    ''',
      [...parameters, ...constraints, ...orderParameters, limit, spec.offset],
    );

    const candidateLimit = 400;
    const nameOrder = 'folded_name, path';
    final files = <FileResult>[];
    final listableFolders = <String, bool>{};
    var candidateCount = 0;
    var limited = false;
    var capped = false;
    void acceptRows(Iterable<Row> rows) {
      for (final row in rows) {
        candidateCount++;
        final path = row['path'] as String;
        final directory = row['is_directory'] == 1;
        if (!_authorized(
          path,
          grants,
          isDirectory: directory,
          listableFolders: listableFolders,
        ))
          continue;
        if (files.length == 100) {
          limited = true;
          return;
        }
        files.add((
          path: path,
          name: row['name'] as String,
          bytes: row['byte_count'] as int,
          modified: row['modified'] as int,
          isDirectory: directory,
        ));
      }
    }

    void acceptPrimary(ResultSet rows) {
      capped = capped || rows.length == candidateLimit;
      acceptRows(rows);
    }

    if (spec.order == SearchOrder.relevance && needle.isNotEmpty) {
      final end = _prefixEnd(needle);
      // Binary ordering places an exact name before its longer prefixes.
      final leading = end == null
          ? select(
              'folded_name >= ? AND instr(folded_name, ?) = 1',
              [needle, needle],
              nameOrder,
              candidateLimit,
            )
          : select(
              'folded_name >= ? AND folded_name < ?',
              [needle, end],
              nameOrder,
              candidateLimit,
            );
      acceptPrimary(leading);
      if (!leadingOnly && !limited) {
        if (files.isNotEmpty) {
          onLeading?.call(SearchResults(List.of(files), limited: true));
        }
        acceptPrimary(
          select(
            useFragments
                ? '$fragmentMatch AND instr(folded_name, ?) != 1'
                : 'instr(folded_name, ?) > 1',
            [...fragmentParameters, needle],
            useFragments
                ? 'CASE WHEN instr(folded_name, ?) > 1 THEN 0 ELSE 1 END, $nameOrder'
                : nameOrder,
            candidateLimit,
            orderParameters: useFragments ? [needle] : const [],
          ),
        );
      }
    } else {
      final order = spec.order == SearchOrder.modified
          ? 'modified DESC, $nameOrder'
          : nameOrder;
      acceptPrimary(
        select(
          useFragments
              ? fragmentMatch
              : needle.isEmpty
              ? '1'
              : 'instr(folded_name, ?) > 0',
          useFragments
              ? fragmentParameters
              : needle.isEmpty
              ? []
              : [needle],
          order,
          candidateLimit,
        ),
      );
    }
    if (!leadingOnly &&
        !useFragments &&
        spec.offset == 0 &&
        files.length < 100 &&
        needle.length >= 3) {
      final hasLiteral = files.isNotEmpty;
      final key = _nameKey(needle);
      final end = _prefixEnd(key);
      if (key.isNotEmpty && end != null) {
        final aliases = select(
          'name_key >= ? AND name_key < ? AND instr(folded_name, ?) = 0',
          [key, end, needle],
          nameOrder,
          100,
        );
        capped = capped || aliases.length == 100;
        acceptRows(aliases);
      }
      if (!hasLiteral && files.length < 100 && key.length >= 5) {
        final prefix = key.substring(0, 2);
        final prefixEnd = _prefixEnd(prefix);
        if (prefixEnd != null) {
          final nearby = select(
            'name_key >= ? AND name_key < ? AND instr(name_key, ?) != 1',
            [prefix, prefixEnd, key],
            'name_key, path',
            200,
          );
          capped = capped || nearby.length == 200;
          acceptRows(
            nearby.where(
              (row) => _nearName(_nameKey(row['name'] as String), key),
            ),
          );
        }
      }
    }

    return SearchResults(
      files,
      limited: leadingOnly || limited || capped,
      coverage: includeCoverage && !leadingOnly ? coverage : null,
      nextOffset: needle.isEmpty && limited
          ? spec.offset + candidateCount - 1
          : needle.isEmpty && capped
          ? spec.offset + candidateCount
          : null,
    );
  }

  String? _prefixEnd(String prefix) {
    final points = prefix.runes.toList();
    while (points.isNotEmpty) {
      final last = points.removeLast();
      if (last == 0x10ffff) continue;
      // Skip UTF-16 surrogate code units in the Unicode scalar range.
      return String.fromCharCodes([
        ...points,
        last == 0xd7ff ? 0xe000 : last + 1,
      ]);
    }
    return null;
  }

  String _directoryPrefix(String directory) {
    if (directory.trim().isEmpty) return '';
    final normalized = p.windows.normalize(directory.trim());
    return normalized.endsWith('\\') ? normalized : '$normalized\\';
  }

  List<_Grant> _availableGrants() {
    final drives = platform.localDrives();
    return _grants()
        .where((grant) => platform.scopeAvailable(grant.scope, drives))
        .toList();
  }

  bool _authorized(
    String path,
    List<_Grant> grants, {
    required bool isDirectory,
    Map<String, bool>? listableFolders,
  }) =>
      grants.any(
        (grant) =>
            grant.scope.contains(path) &&
            !_isExcluded(grant.scope, path) &&
            platform.allowedPath(
              path,
              includeHidden: grant.scope.includeHidden,
            ),
      ) &&
      FileSystemEntity.typeSync(path, followLinks: false) ==
          (isDirectory
              ? FileSystemEntityType.directory
              : FileSystemEntityType.file) &&
      _listable(
        isDirectory ? path : p.windows.dirname(path),
        listableFolders ?? <String, bool>{},
      ) &&
      (isDirectory || platform.canReadMetadata(path));

  bool _listable(String folder, Map<String, bool> checked) {
    final known = checked[folder];
    if (known != null) return known;
    final parent = p.windows.dirname(folder);
    final allowed =
        (parent == folder || _listable(parent, checked)) &&
        platform.canRead(folder, isDirectory: true);
    checked[folder] = allowed;
    return allowed;
  }

  String? pathFor(String path, {bool forOpen = false}) {
    final row = _db.select(
      'SELECT is_directory FROM file_entry WHERE path = ?',
      [path],
    );
    if (row.isEmpty) return null;
    final directory = row.single['is_directory'] == 1;
    return _authorized(path, _availableGrants(), isDirectory: directory) &&
            (!forOpen ||
                directory ||
                platform.canRead(path, isDirectory: false))
        ? path
        : null;
  }

  void _transaction(void Function() operation) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      operation();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void close() => _db.close();
}
