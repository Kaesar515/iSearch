import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'content_source.dart';
import 'embedding_selection.dart';
import 'media_formats.dart';
import 'query_relevance.dart';
import 'retrieval_modes.dart';

typedef ContentHit = ({
  String path,
  String text,
  int first,
  int last,
  bool words,
  String kind,
  int size,
  int modified,
  List<EvidenceLocation> additional,
});
typedef EvidenceLocation = ({String kind, int first, int last});
typedef ContentFile = ({String path, int modified, int size});
typedef MediaPassage = ({
  String kind,
  int first,
  int last,
  String text,
  Float32List? vector,
});
typedef PendingPassage = ({
  int id,
  int document,
  ContentFile file,
  String text,
});
typedef DocumentWork = ({DocumentCursor cursor, bool queued, bool hadErrors});
typedef _Match = ({int document, int passage, double score, ContentFile file});

enum _Lane { text, acceleratedText, visual, sound }

typedef _Branch = ({int after, int through, Map<_Lane, VectorBound> bounds});
typedef _Revision = (int, int);
typedef _Tree = ({
  String key,
  _Revision revision,
  List<_Branch> branches,
  String fallback,
});

final class _TreeDraft {
  _TreeDraft(this.key, this.revision);

  final String key;
  final _Revision revision;
  final List<_Branch> branches = [];
  int after = 0;
  int bytes = 0;
}

typedef ContentIndexProgress = ({
  int files,
  int meaningFiles,
  int visualOnlyDocuments,
  int visualFiles,
  int soundFiles,
  int photos,
  int recordings,
  int videos,
  int passages,
  int pendingPassages,
  int pendingDocuments,
  int incompleteDocuments,
});

final class ContentIndex {
  // Preview cutoff measured with the pinned model and the multilingual fixture.
  static const _minimumSimilarity = 0.66;

  ContentIndex(String database, String policy, {String? cudaProfile})
    : _db = sqlite3.open(database) {
    try {
      _db.execute(
        'PRAGMA foreign_keys = ON; PRAGMA secure_delete = ON; PRAGMA busy_timeout = 2000;',
      );
      _db.createFunction(
        functionName: 'content_path_key',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) => (args.single as String).toLowerCase(),
      );
      _db.createFunction(
        functionName: 'content_extension',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) =>
            p.windows.extension(args.single as String).toLowerCase(),
      );
      _db.createFunction(
        functionName: 'content_is_video',
        argumentCount: const AllowedArgumentCount(1),
        function: (args) =>
            MediaFormats.kindOf(args.single as String) == MediaKind.video
            ? 1
            : 0,
      );
      _db.execute('''
        CREATE TABLE IF NOT EXISTS options (name TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS document (
          id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE,
          modified INTEGER NOT NULL, size INTEGER NOT NULL, generation INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS passage (
          id INTEGER PRIMARY KEY, document_id INTEGER NOT NULL
            REFERENCES document(id) ON DELETE CASCADE,
          first INTEGER NOT NULL, last INTEGER NOT NULL, body TEXT NOT NULL,
          vector BLOB NOT NULL CHECK(length(vector) = 3072)
        );
        CREATE INDEX IF NOT EXISTS passages_by_document ON passage(document_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS words USING fts5(
          body, content='passage', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER IF NOT EXISTS index_passage AFTER INSERT ON passage BEGIN
          INSERT INTO words(rowid, body) VALUES(new.id, new.body);
        END;
        CREATE TRIGGER IF NOT EXISTS unindex_passage AFTER DELETE ON passage BEGIN
          INSERT INTO words(words, rowid, body) VALUES('delete', old.id, old.body);
        END;
        INSERT INTO words(words, rank) VALUES('secure-delete', 1);
      ''');
      final columns = _db
          .select('PRAGMA table_info(passage)')
          .map((column) => column['name'])
          .toSet();
      if (!columns.contains('vector_ready')) {
        _db.execute(
          'ALTER TABLE passage ADD COLUMN vector_ready INTEGER NOT NULL DEFAULT 1',
        );
      }
      if (!columns.contains('cuda_ready')) {
        _db.execute(
          'ALTER TABLE passage ADD COLUMN cuda_ready INTEGER NOT NULL DEFAULT 0',
        );
      }
      if (!columns.contains('kind')) {
        _db.execute(
          "ALTER TABLE passage ADD COLUMN kind TEXT NOT NULL DEFAULT 'text'",
        );
      }
      if (!_db
          .select('PRAGMA table_info(document)')
          .any((col) => col['name'] == 'media_profile')) {
        _db.execute(
          "ALTER TABLE document ADD COLUMN media_profile TEXT NOT NULL DEFAULT ''",
        );
      }
      _db.execute('''
        CREATE INDEX IF NOT EXISTS pending_passages ON passage(id)
          WHERE vector_ready = 0;
        CREATE INDEX IF NOT EXISTS pending_cuda_passages ON passage(id)
          WHERE cuda_ready = 0;
        CREATE INDEX IF NOT EXISTS passage_coverage
          ON passage(document_id, kind, vector_ready, cuda_ready)
          WHERE kind != 'transcript';
        CREATE TABLE IF NOT EXISTS cuda_vector (
          passage_id INTEGER PRIMARY KEY REFERENCES passage(id) ON DELETE CASCADE,
          vector BLOB NOT NULL CHECK(length(vector) = 3072)
        );
        CREATE INDEX IF NOT EXISTS passages_by_position ON passage(document_id, first);
        CREATE TABLE IF NOT EXISTS document_work (
          document_id INTEGER PRIMARY KEY REFERENCES document(id) ON DELETE CASCADE,
          offset INTEGER NOT NULL,
          section INTEGER NOT NULL,
          skip_lf INTEGER NOT NULL,
          queued INTEGER NOT NULL,
          had_errors INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS content_preparation_event (
          id INTEGER PRIMARY KEY,
          time_utc TEXT NOT NULL,
          event TEXT NOT NULL,
          format TEXT NOT NULL,
          position_type TEXT NOT NULL,
          position INTEGER NOT NULL,
          count INTEGER NOT NULL
        );
      ''');
      final previousPolicy = setting('policy');
      if (previousPolicy != policy) {
        if (previousPolicy != null) {
          final roots = _unchangedRoots(previousPolicy, policy);
          if (roots.isEmpty || clearPending) {
            clear();
          } else {
            _transaction(() {
              final ranges = List.filled(
                roots.length,
                '(path >= ? AND path < ?)',
              ).join(' OR ');
              _db.execute('DELETE FROM document WHERE NOT ($ranges)', [
                for (final root in roots) ...[
                  root,
                  root.substring(0, root.length - 1) + ']',
                ],
              ]);
              finishClear();
            });
          }
        }
        save('policy', policy);
      }
      if (cudaProfile != null && setting('cuda-profile') != cudaProfile) {
        _transaction(() {
          _db.execute('DELETE FROM cuda_vector');
          _db.execute('UPDATE passage SET cuda_ready = 0 WHERE cuda_ready = 1');
          save('cuda-profile', cudaProfile);
          save('cuda-search-ready', 'false');
        });
      }
    } catch (_) {
      _db.close();
      rethrow;
    }
  }

  final Database _db;
  _Tree? _tree;
  _TreeDraft? _treeDraft;
  _Revision get _revision => (
    _db.select('SELECT total_changes() AS revision').single['revision'] as int,
    _db.select('PRAGMA data_version').single['data_version'] as int,
  );

  String? setting(String name) =>
      _db.select('SELECT value FROM options WHERE name = ?', [
            name,
          ]).firstOrNull?['value']
          as String?;

  void save(String name, String value) => _db.execute(
    'INSERT OR REPLACE INTO options VALUES (?, ?)',
    [name, value],
  );

  void archiveTranscripts() {
    // Drop the retired extractor from existing cache keys so compatible media
    // vectors and the saved catalog checkpoint are reusable after upgrading.
    const retired =
        ':422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898';
    final formats = setting('content-formats');
    if (formats == null || !formats.contains(retired)) return;
    _transaction(() {
      _db.execute(
        'UPDATE document SET media_profile = replace(media_profile, ?, \'\') '
        'WHERE instr(media_profile, ?) > 0',
        [retired, retired],
      );
      save('content-formats', formats.replaceAll(retired, ''));
    });
  }

  ContentIndexProgress measureProgress({
    required bool cudaSearch,
    required bool cudaIndex,
    EmbeddingSelection selection = EmbeddingSelection.all,
  }) {
    final filter = selection.catalogFilter(
      path: 'd.path',
      extension: 'content_extension(d.path)',
    );
    final textReady = cudaSearch
        ? '(p.cuda_ready = 1 OR p.vector_ready = 1)'
        : 'p.${_readyColumn(cudaSearch)} = 1';
    final counts = _db.select('''
      SELECT coalesce(sum(text_count > 0), 0) AS files,
        coalesce(sum(text_meaning OR pdf_page), 0) AS meaning,
        coalesce(sum(pdf_page AND text_count = 0), 0) AS visual_only_documents,
        coalesce(sum(photo OR frame OR pdf_page), 0) AS visual,
        coalesce(sum(sound), 0) AS sound,
        coalesce(sum(photo), 0) AS photos,
        coalesce(sum(sound AND NOT is_video), 0) AS recordings,
        coalesce(sum(frame OR (sound AND is_video)), 0) AS videos,
        coalesce(sum(text_count), 0) AS passages,
        coalesce(sum(text_pending), 0) AS pending
      FROM (
        SELECT sum(p.kind = 'text') AS text_count,
          max(p.kind = 'text' AND $textReady) AS text_meaning,
          sum(p.kind = 'text' AND p.${_readyColumn(cudaIndex)} = 0) AS text_pending,
          max(p.kind = 'photo' AND p.vector_ready = 1) AS photo,
          max(p.kind = 'frame' AND p.vector_ready = 1) AS frame,
          max(p.kind = 'pdf-page' AND p.vector_ready = 1) AS pdf_page,
          max(p.kind = 'sound' AND p.vector_ready = 1) AS sound,
          CASE WHEN max(p.kind = 'sound') = 1 THEN content_is_video(d.path) ELSE 0 END AS is_video
        FROM ${selection.restricted ? 'document d CROSS JOIN passage p ON p.document_id = d.id' : 'passage p INDEXED BY passage_coverage JOIN document d ON d.id = p.document_id'}
        WHERE p.kind != 'transcript'${filter.sql}
        GROUP BY p.document_id
      )
    ''', filter.parameters).single;
    final work = _db.select('''
      SELECT coalesce(sum(w.queued), 0) AS pending,
        coalesce(sum(w.queued = 0), 0) AS incomplete
      FROM document_work w JOIN document d ON d.id = w.document_id
      WHERE 1 = 1 ${filter.sql}
    ''', filter.parameters).single;
    return (
      files: counts['files'] as int,
      meaningFiles: counts['meaning'] as int,
      visualOnlyDocuments: counts['visual_only_documents'] as int,
      visualFiles: counts['visual'] as int,
      soundFiles: counts['sound'] as int,
      photos: counts['photos'] as int,
      recordings: counts['recordings'] as int,
      videos: counts['videos'] as int,
      passages: counts['passages'] as int,
      pendingPassages: counts['pending'] as int,
      pendingDocuments: work['pending'] as int,
      incompleteDocuments: work['incomplete'] as int,
    );
  }

  bool get hasDocuments =>
      _db.select('SELECT 1 FROM passage LIMIT 1').isNotEmpty;
  bool get hasVisual => _db
      .select(
        "SELECT 1 FROM passage WHERE kind IN ('photo','frame','pdf-page') LIMIT 1",
      )
      .isNotEmpty;
  bool get hasSound => _db
      .select("SELECT 1 FROM passage WHERE kind = 'sound' LIMIT 1")
      .isNotEmpty;
  static String _readyColumn(bool cuda) => cuda ? 'cuda_ready' : 'vector_ready';

  bool hasVectors({bool cuda = false}) => _db
      .select(
        "SELECT 1 FROM passage WHERE ${_readyColumn(cuda)} = 1 AND kind = 'text' LIMIT 1",
      )
      .isNotEmpty;

  bool get hasCpuOnlyVectors => _db
      .select(
        "SELECT 1 FROM passage WHERE kind = 'text' AND cuda_ready = 0 AND vector_ready = 1 LIMIT 1",
      )
      .isNotEmpty;
  int pendingCount({bool cuda = false}) =>
      _db
              .select(
                "SELECT count(*) AS n FROM passage WHERE ${_readyColumn(cuda)} = 0 AND kind = 'text'",
              )
              .single['n']
          as int;

  bool keepIfCurrent(
    ContentFile file,
    int generation, {
    String mediaProfile = '',
  }) {
    final rows = _db.select(
      '''
      SELECT id, generation, EXISTS (
        SELECT 1 FROM document_work w WHERE w.document_id = d.id
      ) AS has_work FROM document d
      WHERE path = ? AND modified = ? AND size = ? AND media_profile = ?
      ''',
      [file.path, file.modified, file.size, mediaProfile],
    );
    if (rows.isEmpty) return false;
    if (rows.single['generation'] != generation) {
      _db.execute('UPDATE document SET generation = ? WHERE id = ?', [
        generation,
        rows.single['id'],
      ]);
    }
    return rows.single['has_work'] == 0;
  }

  DocumentWork? documentWork(ContentFile file, String sourceProfile) {
    final row = _db
        .select(
          '''
      SELECT w.* FROM document_work w JOIN document d ON d.id = w.document_id
      WHERE d.path = ? AND d.modified = ? AND d.size = ? AND d.media_profile = ?
    ''',
          [file.path, file.modified, file.size, sourceProfile],
        )
        .firstOrNull;
    if (row == null) return null;
    return (
      cursor: (
        offset: row['offset'] as int,
        section: row['section'] as int,
        skipLf: row['skip_lf'] == 1,
      ),
      queued: row['queued'] == 1,
      hadErrors: row['had_errors'] == 1,
    );
  }

  List<String> queuedDocuments(
    EmbeddingSelection selection,
    List<String> roots,
  ) {
    if (roots.isEmpty) return const [];
    final filter = selection.catalogFilter(
      path: 'd.path',
      extension: 'content_extension(d.path)',
    );
    return [
      for (final row in _db.select(
        '''
        SELECT d.path FROM document_work w JOIN document d ON d.id = w.document_id
        WHERE w.queued = 1 AND (${_withinRoots(roots)}) ${filter.sql}
        ORDER BY w.document_id LIMIT 4
      ''',
        [...roots, ...filter.parameters],
      ))
        row['path'] as String,
    ];
  }

  bool hasPdfImage(ContentFile file, int page, String mediaProfile) {
    return _db
        .select(
          '''
      SELECT 1 FROM document d JOIN passage p ON p.document_id = d.id
      WHERE d.path = ? AND d.modified = ? AND d.size = ?
        AND d.media_profile IN (?, ?) AND p.kind = 'pdf-page'
        AND p.first = ? AND p.vector_ready = 1 LIMIT 1
    ''',
          [
            file.path,
            file.modified,
            file.size,
            'pdf-v2:$mediaProfile',
            'pdf-v3:$mediaProfile',
            page,
          ],
        )
        .isNotEmpty;
  }

  void preparationEvent(
    String event,
    String format,
    String positionType,
    int position,
    int count,
  ) {
    try {
      _db.execute(
        '''
        INSERT INTO content_preparation_event(time_utc, event, format, position_type, position, count)
        VALUES (?, ?, ?, ?, ?, ?)
      ''',
        [
          DateTime.now().toUtc().toIso8601String(),
          event,
          format,
          positionType,
          position,
          count,
        ],
      );
      _db.execute(
        'DELETE FROM content_preparation_event WHERE id <= last_insert_rowid() - 128',
      );
    } on SqliteException {
      // The session diagnostics still report errors when the disk cannot log them.
    }
  }

  List<Map<String, Object?>> get recentPreparationEvents => [
    for (final row in _db.select('''
      SELECT time_utc AS timeUtc, event, format, position_type AS positionType,
        position, count FROM content_preparation_event
      ORDER BY id DESC LIMIT 50
    '''))
      Map<String, Object?>.of(row),
  ];

  void prepare(
    ContentFile file,
    int generation,
    List<ContentPassage> passages, {
    List<MediaPassage> media = const [],
    String mediaProfile = '',
    bool documentBatch = false,
    DocumentCursor? next,
    bool documentError = false,
  }) {
    _transaction(() {
      final previous = documentBatch
          ? _db.select(
              'SELECT id FROM document WHERE path = ? AND modified = ? AND size = ?',
              [file.path, file.modified, file.size],
            ).firstOrNull
          : null;
      final int id;
      if (previous == null) {
        discard(file.path);
        _db.execute(
          'INSERT INTO document(path, modified, size, generation, media_profile) VALUES (?, ?, ?, ?, ?)',
          [file.path, file.modified, file.size, generation, mediaProfile],
        );
        id = _db.lastInsertRowId;
      } else {
        id = previous['id'] as int;
        _db.execute(
          'UPDATE document SET generation = ?, media_profile = ? WHERE id = ?',
          [generation, mediaProfile, id],
        );
      }
      final saved = previous == null || passages.isEmpty
          ? const <ContentPassage>{}
          : {
              for (final row in _db.select(
                '''
                SELECT first, last, body FROM passage WHERE document_id = ?
                  AND kind = 'text' AND first BETWEEN ? AND ?
              ''',
                [id, passages.first.first, passages.last.first],
              ))
                (
                  first: row['first'] as int,
                  last: row['last'] as int,
                  text: row['body'] as String,
                ),
            };
      final insert = _db.prepare('''
        INSERT INTO passage(document_id, first, last, body, vector, vector_ready, kind)
        VALUES (?, ?, ?, ?, coalesce(?, zeroblob(3072)), ?, ?)
      ''');
      try {
        for (final entry in passages) {
          if (saved.contains(entry)) continue;
          insert.execute([
            id,
            entry.first,
            entry.last,
            entry.text,
            null,
            0,
            'text',
          ]);
        }
        for (final entry in media) {
          if (previous != null && entry.kind == 'pdf-page') {
            _db.execute(
              "DELETE FROM passage WHERE document_id = ? AND kind = 'pdf-page' AND first = ?",
              [id, entry.first],
            );
          }
          final vector = entry.vector;
          insert.execute([
            id,
            entry.first,
            entry.last,
            entry.text,
            vector?.buffer.asUint8List(
              vector.offsetInBytes,
              vector.lengthInBytes,
            ),
            vector == null ? 0 : 1,
            entry.kind,
          ]);
        }
      } finally {
        insert.close();
      }
      if (documentBatch) {
        if (next != null || documentError) {
          _db.execute(
            '''
            INSERT OR REPLACE INTO document_work VALUES (?, ?, ?, ?, ?, ?)
          ''',
            [
              id,
              next?.offset ?? 0,
              next?.section ?? 1,
              next?.skipLf == true ? 1 : 0,
              next == null ? 0 : 1,
              documentError ? 1 : 0,
            ],
          );
        } else {
          _db.execute('DELETE FROM document_work WHERE document_id = ?', [id]);
        }
      }
    });
  }

  static String _withinRoots(List<String> roots) =>
      List.filled(roots.length, 'instr(d.path, ?) = 1').join(' OR ');

  bool hasPendingIn(List<String> roots, {int atLeast = 1, bool cuda = false}) =>
      roots.isNotEmpty &&
      _db
          .select(
            '''
        SELECT 1 FROM passage p JOIN document d ON d.id = p.document_id
        WHERE p.${_readyColumn(cuda)} = 0 AND p.kind = 'text'
          AND (${_withinRoots(roots)}) LIMIT 1 OFFSET ?
        ''',
            [...roots, atLeast - 1],
          )
          .isNotEmpty;

  List<PendingPassage> pending(
    List<String> roots, {
    bool cuda = false,
    int limit = 8,
  }) => [
    if (roots.isNotEmpty)
      for (final row in _db.select(
        '''
      SELECT p.id, p.document_id, d.path, d.modified, d.size, p.body
      FROM passage p JOIN document d ON d.id = p.document_id
      WHERE p.${_readyColumn(cuda)} = 0 AND p.kind = 'text'
        AND (${_withinRoots(roots)}) ORDER BY p.id LIMIT ?
    ''',
        [...roots, limit],
      ))
        (
          id: row['id'] as int,
          document: row['document_id'] as int,
          file: (
            path: row['path'] as String,
            modified: row['modified'] as int,
            size: row['size'] as int,
          ),
          text: row['body'] as String,
        ),
  ];

  void publishVectors(
    List<(PendingPassage, Float32List)> batch, {
    bool cuda = false,
  }) {
    if (batch.isEmpty) return;
    _transaction(() {
      final ready = _readyColumn(cuda);
      final update = _db.prepare('''
        UPDATE passage SET ${cuda ? '' : 'vector = ?, '} $ready = 1
        WHERE id = ? AND document_id = ? AND $ready = 0 AND EXISTS (
          SELECT 1 FROM document WHERE id = passage.document_id
            AND path = ? AND modified = ? AND size = ?
        )
      ''');
      final insert = cuda
          ? _db.prepare('INSERT INTO cuda_vector VALUES (?, ?)')
          : null;
      try {
        for (final (passage, vector) in batch) {
          final bytes = vector.buffer.asUint8List(
            vector.offsetInBytes,
            vector.lengthInBytes,
          );
          update.execute([
            if (!cuda) bytes,
            passage.id,
            passage.document,
            passage.file.path,
            passage.file.modified,
            passage.file.size,
          ]);
          if (insert != null && _db.updatedRows == 1) {
            insert.execute([passage.id, bytes]);
          }
        }
      } finally {
        insert?.close();
        update.close();
      }
    });
  }

  bool discard(String path) {
    _db.execute('DELETE FROM document WHERE path = ?', [path]);
    return _db.updatedRows != 0;
  }

  void finish(int generation) =>
      _db.execute('DELETE FROM document WHERE generation != ?', [generation]);

  // Reuse only unchanged grants with identical preparation and exclusion rules.
  // Unknown formats and overlapping grants with different permissions fail closed.
  static List<String> _unchangedRoots(String oldPolicy, String policy) {
    try {
      final a = jsonDecode(oldPolicy) as List, b = jsonDecode(policy) as List;
      if (a.length != 4 ||
          b.length != 4 ||
          a[0] != b[0] ||
          a[1] != b[1] ||
          jsonEncode(a[3]) != jsonEncode(b[3]))
        return [];
      final before = (a[2] as List).cast<String>(),
          after = (b[2] as List).cast<String>();
      if (after.length > 32) return [];
      final keep = <String>[];
      for (final key in after.where(before.contains)) {
        final grant = jsonDecode(key) as List;
        final prefix = EmbeddingSelection.prefix(grant[0] as String);
        if (grant.length != 3 || !p.windows.isAbsolute(prefix)) return [];
        for (final other in before) {
          final prior = jsonDecode(other) as List;
          final path = EmbeddingSelection.prefix(
            prior[0] as String,
          ).toLowerCase();
          if ((prefix.toLowerCase().startsWith(path) ||
                  path.startsWith(prefix.toLowerCase())) &&
              (prior[1] != grant[1] || prior[2] != grant[2]))
            return [];
        }
        keep.add(prefix);
      }
      return keep;
    } catch (_) {
      return [];
    }
  }

  void clear() {
    _transaction(() {
      _db.execute('DELETE FROM document');
      finishClear();
    });
  }

  int get clearGeneration =>
      int.tryParse(setting('clear-generation') ?? '') ?? 0;
  bool get clearPending => setting('clear-pending') == 'true';

  void beginClear() {
    _tree = null;
    _treeDraft = null;
    if (clearPending) return;
    final generation = clearGeneration + 1;
    _transaction(() {
      save('enabled', 'false');
      save('clear-generation', '$generation');
      save('clear-pending', 'true');
    });
  }

  bool clearBatch() {
    _db.execute('''
      DELETE FROM document WHERE id IN (SELECT id FROM document ORDER BY id LIMIT 16)
    ''');
    return _db.updatedRows > 0;
  }

  void finishClear() => _db.execute('''
    DELETE FROM content_preparation_event;
    DELETE FROM options WHERE name NOT IN (
      'policy', 'enabled', 'paused', 'processor', 'cuda-profile', 'cuda-power',
      'cuda-batch', 'embedding-selection', 'clear-generation',
      'tree-search', 'decision-maker', 'decision-ranking'
    )
  ''');

  Future<List<ContentHit>> search(
    String query,
    Float32List? vector,
    String filter,
    List<Object?> parameters,
    bool Function(ContentFile) current,
    bool Function() cancelled, {
    bool cuda = false,
    Float32List? cpuFallbackVector,
    Float32List? visualVector,
    Float32List? soundVector,
    Future<Float32List?>? pendingVisual,
    Future<Float32List?>? pendingSound,
    bool tree = false,
    bool improveRelevance = false,
    void Function(String)? onTraversal,
    void Function(String)? onLaneWait,
    void Function(Map<String, Object>)? onDiagnostics,
    ({String path, int page})? tracePage,
    Future<List<double>?> Function(List<ContentHit>)? rerank,
    void Function(List<ContentHit>)? onProgress,
    Duration progressInterval = const Duration(milliseconds: 1250),
  }) async {
    final reads = Stopwatch();
    final scoring = Stopwatch();
    final access = Stopwatch();
    final evidence = Stopwatch();
    var vectorsChecked = 0;
    T time<T>(Stopwatch timer, T Function() action) {
      if (onDiagnostics == null) return action();
      timer.start();
      try {
        return action();
      } finally {
        timer.stop();
      }
    }

    final allowed = <int, bool>{};
    ContentFile fileOf(Row row) => (
      path: row['path'] as String,
      size: row['size'] as int,
      modified: row['modified'] as int,
    );
    bool eligible(Row row) {
      if (allowed.length >= 512) allowed.clear();
      return allowed.putIfAbsent(
        row['document'] as int,
        () => time(access, () => current(fileOf(row))),
      );
    }

    final lexical = <int, _Match>{};
    final literalWords = <int>{};
    final exactWords = <int>{};
    final relevance = improveRelevance ? QueryRelevance(query) : null;
    final tokens = RegExp(r'[\p{L}\p{N}]+', unicode: true)
        .allMatches(query.toLowerCase())
        .map((match) => match[0]!)
        .toSet()
        .take(24)
        .map((term) => '"$term"')
        .join(' AND ');
    void readWords(String expression, {required bool literal}) {
      if (expression.isEmpty) return;
      final rows = _db.select(
        '''
        SELECT d.id AS document, p.id, d.path, d.size, d.modified,
          instr(lower(p.body), lower(?)) > 0 AS exact
        FROM words JOIN passage p ON p.id=words.rowid
        JOIN document d ON d.id=p.document_id
        WHERE words MATCH ? AND p.kind = 'text' $filter ORDER BY exact DESC, rank, p.id LIMIT 256
      ''',
        [query, expression, ...parameters],
      );
      for (final row in rows) {
        if (!eligible(row)) continue;
        final document = row['document'] as int;
        if (literal) {
          literalWords.add(document);
          if (row['exact'] == 1) exactWords.add(document);
        }
        lexical.putIfAbsent(
          document,
          () => (
            document: document,
            passage: row['id'] as int,
            score: 0,
            file: fileOf(row),
          ),
        );
      }
    }

    readWords(tokens, literal: true);
    if (relevance != null) {
      readWords(
        relevance.recallTerms.map((term) => '"$term"').join(' OR '),
        literal: false,
      );
    }

    final semantic = <int, _Match>{};
    final cudaSemantic = <int, _Match>{};
    final visual = <int, _Match>{};
    final sound = <int, _Match>{};
    final alternates = <int, List<_Match>>{};
    final traceScores = <double>[];
    double? traceScore;
    _Lane? traceLane;
    int? traceDocument;
    var traceReferenceComplete = false;
    var traceAtScoreGate = false;
    var traceCount = 0;
    var traceTruncated = false;
    final cudaText = cuda ? "p.kind = 'text' AND p.cuda_ready = 1" : '0';
    int? pageOf(_Match? match) => match == null
        ? null
        : _db.select('SELECT first FROM passage WHERE id = ?', [
                match.passage,
              ]).firstOrNull?['first']
              as int?;
    void report(List<ContentHit> hits) => onDiagnostics?.call({
      'sqliteReadMs': reads.elapsedMilliseconds,
      'candidateMs': scoring.elapsedMilliseconds,
      'authorizationMs': access.elapsedMilliseconds,
      'evidenceMs': evidence.elapsedMilliseconds,
      'vectorsChecked': vectorsChecked,
      if (tracePage != null) ...{
        'traceWithinFilePassages': traceCount,
        'traceTruncated': traceTruncated,
        'traceReferenceComplete': traceReferenceComplete,
        if (traceDocument case final document?) ...{
          if (pageOf(lexical[document]) case final page?)
            'traceLexicalPage': page,
          if (pageOf(
                traceLane == _Lane.acceleratedText
                    ? cudaSemantic[document]
                    : semantic[document],
              )
              case final page?)
            'traceBestSemanticPage': page,
        },
        if (traceScore != null && !traceTruncated) ...{
          'traceExpectedPageScore': traceScore!,
          'traceWithinFileRank':
              1 + traceScores.where((score) => score > traceScore!).length,
          'traceAboveCutoff': traceAtScoreGate,
          'traceProfile': traceLane!.name,
        },
        'traceResultRank':
            hits.indexWhere((hit) => hit.path == tracePage.path) + 1,
        if (hits.where((hit) => hit.path == tracePage.path).firstOrNull
            case final hit?) ...{
          'traceDisplayedPage': hit.first,
          'traceAlternativePage': hit.additional.any(
            (evidence) => evidence.first == tracePage.page,
          ),
        },
      },
    });
    List<ContentHit> matchedHits() => time(
      evidence,
      () => _rankHits(
        lexical,
        semantic,
        cudaSemantic,
        visual,
        sound,
        (file) => time(access, () => current(file)),
        literalWords: literalWords,
        exactWords: exactWords,
        relevance: relevance,
      ),
    );
    if (vector != null ||
        visualVector != null ||
        soundVector != null ||
        pendingVisual != null ||
        pendingSound != null) {
      final progress = Stopwatch()..start();
      final end =
          _db
                  .select('SELECT COALESCE(max(id), 0) AS id FROM passage')
                  .single['id']
              as int;
      final queryVectors = <_Lane, Float32List>{
        if (cuda ? cpuFallbackVector != null : vector != null)
          _Lane.text: (cuda ? cpuFallbackVector : vector)!,
        if (cuda && vector != null) _Lane.acceleratedText: vector,
        if (visualVector != null) _Lane.visual: visualVector,
        if (soundVector != null) _Lane.sound: soundVector,
      };
      final candidates = {
        _Lane.text: semantic,
        _Lane.acceleratedText: cudaSemantic,
        _Lane.visual: visual,
        _Lane.sound: sound,
      };
      _Lane laneOf(Row row) => switch (row['kind']) {
        'photo' || 'frame' || 'pdf-page' => _Lane.visual,
        'sound' => _Lane.sound,
        _ when row['cuda_text'] == 1 => _Lane.acceleratedText,
        _ => _Lane.text,
      };
      Float32List vectorOf(Row row) =>
          Float32List.sublistView(row['vector'] as Uint8List);
      var activeLanes = queryVectors.keys.toSet();
      ResultSet read(int after, int through) => time(
        reads,
        () => _db.select(
          '''
          SELECT d.id AS document, p.id, d.path, d.size, d.modified, p.kind, p.first,
            ($cudaText) AS cuda_text,
            ${cuda ? 'CASE WHEN $cudaText THEN c.vector ELSE p.vector END' : 'p.vector'} AS vector
          FROM passage p JOIN document d ON d.id=p.document_id
          ${cuda ? 'LEFT JOIN cuda_vector c ON c.passage_id=p.id' : ''}
          WHERE p.id > ? AND p.id <= ? AND (
            (p.kind IN ('photo','frame','pdf-page') AND p.vector_ready = 1 AND ?) OR
            (p.kind = 'sound' AND p.vector_ready = 1 AND ?) OR
            (p.kind = 'text' AND p.${_readyColumn(cuda)} = 1 AND ?) OR
            (p.kind = 'text' AND p.cuda_ready = 0 AND p.vector_ready = 1 AND ?)
          ) $filter ORDER BY p.id LIMIT 96
        ''',
          [
            after,
            through,
            activeLanes.contains(_Lane.visual) ? 1 : 0,
            activeLanes.contains(_Lane.sound) ? 1 : 0,
            activeLanes.contains(cuda ? _Lane.acceleratedText : _Lane.text)
                ? 1
                : 0,
            cuda && activeLanes.contains(_Lane.text) ? 1 : 0,
            ...parameters,
          ],
        ),
      );
      bool better(double score, int passage, _Match other) =>
          score > other.score ||
          score == other.score && passage < other.passage;
      void consider(ResultSet rows) => time(scoring, () {
        for (final row in rows) {
          final lane = laneOf(row);
          final matches = candidates[lane]!;
          final document = row['document'] as int;
          final passage = row['id'] as int;
          final similarity = dotProduct(queryVectors[lane]!, vectorOf(row));
          vectorsChecked++;
          if (tracePage != null &&
              !traceTruncated &&
              row['path'] == tracePage.path &&
              (lane == _Lane.text || lane == _Lane.acceleratedText) &&
              similarity.isFinite &&
              eligible(row)) {
            // Use one query space for the within-file reference ranking.
            if (traceLane != lane && traceLane != _Lane.acceleratedText) {
              traceScores.clear();
              traceScore = null;
              traceCount = 0;
              traceAtScoreGate = false;
              traceLane = lane;
            }
            if (traceLane == lane) {
              traceDocument = document;
              traceCount++;
              if (traceCount <= 100000) {
                traceScores.add(similarity);
                if (row['first'] == tracePage.page &&
                    (traceScore == null || traceScore! < similarity)) {
                  traceScore = similarity;
                  traceAtScoreGate = similarity >= _minimumSimilarity;
                }
              } else {
                traceTruncated = true;
              }
            }
          }
          if (rerank != null &&
              similarity.isFinite &&
              similarity >= _minimumSimilarity &&
              (lane == _Lane.text || lane == _Lane.acceleratedText) &&
              (matches.containsKey(document) ||
                  alternates.containsKey(document))) {
            final top = alternates[document] ??= [];
            final existing = top.indexWhere(
              (match) => match.passage == passage,
            );
            if (existing < 0 &&
                (top.length < 3 || better(similarity, passage, top.last))) {
              top.add((
                document: document,
                passage: passage,
                score: similarity,
                file: fileOf(row),
              ));
              top.sort((a, b) => better(a.score, a.passage, b) ? -1 : 1);
              if (top.length > 3) top.removeLast();
            }
          }
          final prior = matches[document];
          if (!similarity.isFinite ||
              similarity < _minimumSimilarity ||
              prior != null && !better(similarity, passage, prior)) {
            continue;
          }
          if (matches.length == 36 && !matches.containsKey(document)) {
            final worst = matches.values.reduce(
              (a, b) => better(a.score, a.passage, b) ? b : a,
            );
            if (!better(similarity, passage, worst) || !eligible(row)) continue;
            matches.remove(worst.document);
            if (lane == _Lane.text || lane == _Lane.acceleratedText) {
              alternates.remove(worst.document);
            }
          } else if (!eligible(row)) {
            continue;
          }
          matches[document] = (
            document: document,
            passage: passage,
            score: similarity,
            file: fileOf(row),
          );
          if (rerank != null &&
              (lane == _Lane.text || lane == _Lane.acceleratedText)) {
            alternates.putIfAbsent(document, () => [matches[document]!]);
          }
        }
      });

      void publishProgress() {
        if (onProgress != null && progress.elapsed >= progressInterval) {
          progress.reset();
          final hits = matchedHits();
          report(hits);
          onProgress(hits);
        }
      }

      Future<void> scan({required bool useTree}) async {
        if (activeLanes.isEmpty) return;
        final key = useTree
            ? jsonEncode([
                filter,
                parameters,
                cuda,
                ...queryVectors.keys.map((lane) => lane.name),
              ])
            : '';
        final revision = useTree ? _revision : (0, 0);
        if (_tree case final cached?
            when useTree &&
                cached.key == key &&
                cached.revision == revision &&
                cached.branches.isNotEmpty) {
          final norms = queryVectors.map(
            (lane, values) =>
                MapEntry(lane, math.sqrt(dotProduct(values, values))),
          );
          final scored =
              [
                for (final branch in cached.branches)
                  (
                    branch: branch,
                    upper: branch.bounds.map(
                      (lane, bound) => MapEntry(
                        lane,
                        bound.upper(
                          queryVectors[lane]!,
                          queryNorm: norms[lane],
                        ),
                      ),
                    ),
                  ),
              ]..sort(
                (a, b) => b.upper.values
                    .reduce(math.max)
                    .compareTo(a.upper.values.reduce(math.max)),
              );
          onTraversal?.call('scored-tree');
          var fallback = false;
          var pruned = false;
          for (final entry in scored) {
            await Future<void>.delayed(Duration.zero);
            if (cancelled()) return;
            if (revision != _revision) {
              fallback = true;
              break;
            }
            final useful = entry.upper.entries.any((item) {
              final known = candidates[item.key]!;
              final cutoff = known.length < 36
                  ? _minimumSimilarity
                  : known.values.map((match) => match.score).reduce(math.min);
              return item.value >= cutoff;
            });
            if (useful) {
              consider(read(entry.branch.after, entry.branch.through));
              publishProgress();
            } else {
              pruned = true;
            }
          }
          // A live access change must not leave the result bounded by a stale hit.
          if (!fallback &&
              (!pruned ||
                  candidates.values.every(
                    (lane) => lane.values.every((match) => current(match.file)),
                  ))) {
            return;
          }
          onTraversal?.call('flat-after-change');
          for (final lane in activeLanes) {
            candidates[lane]!.clear();
          }
          alternates.clear();
          traceScores.clear();
          traceScore = null;
          traceLane = null;
          traceCount = 0;
          traceTruncated = false;
          return scan(useTree: false);
        }
        final buildTree =
            useTree && !(_tree?.key == key && _tree?.revision == revision);
        if (useTree) {
          onTraversal?.call(buildTree ? 'flat-building-tree' : _tree!.fallback);
        }
        var after = 0;
        final draft = buildTree
            ? (_treeDraft?.key == key && _treeDraft?.revision == revision
                  ? _treeDraft!
                  : _treeDraft = _TreeDraft(key, revision))
            : null;
        while (after < end) {
          await Future<void>.delayed(Duration.zero);
          if (cancelled()) return;
          final rows = read(after, end);
          if (rows.isEmpty) break;
          final through = rows.last['id'] as int;
          if (draft != null &&
              identical(_treeDraft, draft) &&
              through > draft.after &&
              draft.bytes < 16 * 1024 * 1024) {
            final start = draft.after;
            final groups = <_Lane, List<Float32List>>{};
            for (final row in rows) {
              if ((row['id'] as int) <= start) continue;
              (groups[laneOf(row)] ??= []).add(vectorOf(row));
            }
            final bounds = groups.map(
              (lane, vectors) => MapEntry(lane, VectorBound.from(vectors)),
            );
            draft.bytes += bounds.values.fold(
              0,
              (total, bound) => total + bound.bytes,
            );
            if (draft.bytes >= 16 * 1024 * 1024) {
              draft.branches.clear();
            } else {
              draft.branches.add((
                after: start,
                through: through,
                bounds: bounds,
              ));
              draft.after = through;
            }
          }
          after = through;
          consider(rows);
          publishProgress();
        }
        if (draft != null &&
            identical(_treeDraft, draft) &&
            revision == _revision) {
          _tree = (
            key: key,
            revision: revision,
            branches: draft.branches.length < 2 ? [] : draft.branches,
            fallback: draft.bytes >= 16 * 1024 * 1024
                ? 'flat-tree-budget'
                : 'flat-small-scope',
          );
          _treeDraft = null;
        }
      }

      final late = <_Lane, Future<(_Lane, Float32List?)>>{
        if (pendingVisual != null)
          _Lane.visual: pendingVisual.then((value) => (_Lane.visual, value)),
        if (pendingSound != null)
          _Lane.sound: pendingSound.then((value) => (_Lane.sound, value)),
      };
      await scan(useTree: tree && tracePage == null && rerank == null);
      traceReferenceComplete = tracePage != null && !cancelled();
      while (late.isNotEmpty && !cancelled()) {
        final readyHits = onProgress == null ? null : matchedHits();
        if (readyHits != null && readyHits.isNotEmpty) {
          report(readyHits);
          onProgress!(readyHits);
        }
        onLaneWait?.call(
          late.containsKey(_Lane.visual) ? 'encoding-visual' : 'encoding-sound',
        );
        final (lane, embedded) = await Future.any(late.values);
        late.remove(lane);
        if (cancelled()) return [];
        if (embedded == null) continue;
        queryVectors[lane] = embedded;
        activeLanes = {lane};
        onLaneWait?.call('lookup');
        await scan(useTree: false);
      }
    }
    if (cancelled()) return [];
    var hits = matchedHits();
    if (rerank != null && hits.isNotEmpty) {
      final shortlist = <ContentHit>[];
      for (final hit in hits) {
        if (hit.kind != 'text' || !hit.path.toLowerCase().endsWith('.pdf'))
          continue;
        final document = (cudaSemantic.values.followedBy(
          semantic.values,
        )).where((match) => match.file.path == hit.path).firstOrNull?.document;
        if (document == null || exactWords.contains(document)) continue;
        shortlist.add(hit);
        for (final match in alternates[document] ?? const <_Match>[]) {
          if (shortlist.length >= 10) break;
          final extra = _hit(match, false, const []);
          if (extra != null &&
              !shortlist.any(
                (other) =>
                    other.path == extra.path && other.first == extra.first,
              )) {
            shortlist.add(extra);
          }
        }
        if (shortlist.length >= 10) break;
      }
      if (shortlist.isNotEmpty && onProgress != null) {
        report(hits);
        onProgress(hits);
      }
      final scores = shortlist.isEmpty ? null : await rerank(shortlist);
      if (cancelled()) return [];
      if (scores != null &&
          scores.length <= shortlist.length &&
          scores.every((score) => score.isFinite)) {
        final scored =
            [
              for (final (position, score) in scores.indexed)
                (hit: shortlist[position], score: score, position: position),
            ]..sort((a, b) {
              final score = b.score.compareTo(a.score);
              return score != 0 ? score : a.position.compareTo(b.position);
            });
        final winners = <String, ContentHit>{};
        for (final item in scored) {
          final hit = item.hit;
          if (current((
            path: hit.path,
            modified: hit.modified,
            size: hit.size,
          ))) {
            winners.putIfAbsent(hit.path, () => hit);
          }
        }
        final winnerOrder = winners.values.iterator;
        hits = [
          for (final hit in hits)
            if (winners.containsKey(hit.path) && winnerOrder.moveNext())
              winnerOrder.current
            else
              hit,
        ];
      }
      hits = [
        for (final hit in hits)
          if (current((path: hit.path, modified: hit.modified, size: hit.size)))
            hit,
      ];
    }
    report(hits);
    return hits;
  }

  List<ContentHit> _rankHits(
    Map<int, _Match> lexical,
    Map<int, _Match> semantic,
    Map<int, _Match> cudaSemantic,
    Map<int, _Match> visual,
    Map<int, _Match> sound,
    bool Function(ContentFile) current, {
    required Set<int> literalWords,
    required Set<int> exactWords,
    QueryRelevance? relevance,
  }) {
    List<_Match> orderedMatches(Map<int, _Match> matches) =>
        matches.values.toList()..sort((a, b) {
          final byScore = b.score.compareTo(a.score);
          return byScore != 0 ? byScore : a.passage.compareTo(b.passage);
        });
    // Text profiles use separate rankings. Count each document once.
    final rank = <int, double>{};
    final rankedPaths = <int, String>{};
    for (final ranked in [
      lexical.values.take(36),
      orderedMatches(cudaSemantic),
      orderedMatches(
        semantic,
      ).where((match) => !cudaSemantic.containsKey(match.document)),
      orderedMatches(visual),
      orderedMatches(sound),
    ]) {
      for (final (i, match) in ranked.indexed) {
        rankedPaths[match.document] = match.file.path;
        rank.update(
          match.document,
          (score) => score + 1 / (61 + i),
          ifAbsent: () => 1 / (61 + i),
        );
      }
    }
    if (relevance != null) {
      for (final entry in rankedPaths.entries) {
        rank[entry.key] = rank[entry.key]! + relevance.titleBoost(entry.value);
      }
    }
    final ordered = rank.keys.toList()
      ..sort((a, b) {
        final byScore = rank[b]!.compareTo(rank[a]!);
        return byScore != 0 ? byScore : a.compareTo(b);
      });
    final hits = <ContentHit>[];
    for (final id in ordered) {
      final matches = [
        if (exactWords.contains(id) && lexical[id] != null) lexical[id]!,
        if (cudaSemantic[id] case final match?) match,
        if (semantic[id] case final match?) match,
        if (visual[id] case final match?) match,
        if (sound[id] case final match?) match,
        if (!exactWords.contains(id) && lexical[id] != null) lexical[id]!,
      ];
      final primary = matches.first;
      if (!current(primary.file)) continue;
      final additional = <EvidenceLocation>[];
      final hit = _hit(primary, literalWords.contains(id), additional);
      if (hit == null) continue;
      final locations = [(kind: hit.kind, first: hit.first, last: hit.last)];
      final seen = {primary.passage};
      for (final match in matches.skip(1)) {
        if (match.file != primary.file || !seen.add(match.passage)) continue;
        final alternate = _hit(match, false, const []);
        if (alternate == null ||
            locations.any(
              (existing) =>
                  existing.kind == alternate.kind &&
                  existing.first <= alternate.last &&
                  alternate.first <= existing.last,
            ))
          continue;
        final location = (
          kind: alternate.kind,
          first: alternate.first,
          last: alternate.last,
        );
        additional.add(location);
        locations.add(location);
        if (additional.length == 2) break;
      }
      hits.add(hit);
      if (hits.length == 12) break;
    }
    return hits;
  }

  ContentHit? _hit(
    _Match match,
    bool words,
    List<EvidenceLocation> additional,
  ) {
    final row = _db
        .select(
          '''
      SELECT path, body, first, last, size, modified, kind FROM passage
      JOIN document ON document.id = passage.document_id WHERE passage.id = ? AND document.id = ?
    ''',
          [match.passage, match.document],
        )
        .firstOrNull;
    if (row == null ||
        row['path'] != match.file.path ||
        row['size'] != match.file.size ||
        row['modified'] != match.file.modified) {
      return null;
    }
    return (
      path: row['path'] as String,
      text: row['body'] as String,
      first: row['first'] as int,
      last: row['last'] as int,
      words: words,
      kind: row['kind'] as String,
      size: row['size'] as int,
      modified: row['modified'] as int,
      additional: additional,
    );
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
