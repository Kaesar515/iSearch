import 'dart:isolate';

import 'package:sqlite3/sqlite3.dart';

import 'content_source.dart';
import 'embedding_selection.dart';
import 'media_formats.dart';

final class ContentCatalog {
  ContentCatalog(this.database);

  final Database database;
  static final _extensions = {
    ...ContentSource.extensions,
    ...MediaFormats.extensions,
  }.map((extension) => "'$extension'").join(', ');

  // An additive change feed keeps the metadata schema compatible with the
  // previous desktop release. All changes commit with the filename catalog.
  void install() {
    database.execute('''
      CREATE TABLE IF NOT EXISTS content_catalog (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        identity TEXT NOT NULL,
        enabled INTEGER NOT NULL,
        seed_end INTEGER NOT NULL
      );
      INSERT OR IGNORE INTO content_catalog
        SELECT 1, lower(hex(randomblob(16))), 0, coalesce(max(id), 0) FROM file_entry;
      CREATE TABLE IF NOT EXISTS content_change (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE
      );
      DROP TRIGGER IF EXISTS content_file_added;
      DROP TRIGGER IF EXISTS content_file_changed;
      DROP TRIGGER IF EXISTS content_file_removed;
      CREATE TRIGGER content_file_added AFTER INSERT ON file_entry
      WHEN NEW.extension IN ($_extensions) BEGIN
        DELETE FROM content_change WHERE path = NEW.path;
        INSERT INTO content_change(path) VALUES (NEW.path);
      END;
      CREATE TRIGGER content_file_changed AFTER UPDATE ON file_entry
      WHEN (OLD.extension IN ($_extensions) OR NEW.extension IN ($_extensions))
        AND (NEW.modified != OLD.modified OR NEW.byte_count != OLD.byte_count
          OR NEW.extension != OLD.extension OR NEW.is_directory != OLD.is_directory)
      BEGIN
        DELETE FROM content_change WHERE path = NEW.path;
        INSERT INTO content_change(path) VALUES (NEW.path);
      END;
      CREATE TRIGGER content_file_removed AFTER DELETE ON file_entry
      WHEN OLD.extension IN ($_extensions) BEGIN
        DELETE FROM content_change WHERE path = OLD.path;
        INSERT INTO content_change(path) VALUES (OLD.path);
      END;
    ''');
  }

  void setDefault(bool enabled) => database.execute(
    'UPDATE content_catalog SET enabled = ? WHERE id = 1',
    [enabled ? 1 : 0],
  );

  ({String identity, bool enabled, int seedEnd}) get state {
    final row = database
        .select('SELECT identity, enabled, seed_end FROM content_catalog')
        .single;
    return (
      identity: row['identity'] as String,
      enabled: row['enabled'] == 1,
      seedEnd: row['seed_end'] as int,
    );
  }

  int get end =>
      database
              .select('SELECT coalesce(max(id), 0) AS id FROM file_entry')
              .single['id']
          as int;

  int get changeEnd =>
      database
              .select(
                'SELECT coalesce(max(sequence), 0) AS id FROM content_change',
              )
              .single['id']
          as int;

  static Future<ContentFileTotals> countFiles(
    String path, {
    EmbeddingSelection selection = EmbeddingSelection.all,
  }) => Isolate.run(() {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      final filter = selection.catalogFilter();
      final rows = db.select('''
        SELECT extension, count(*) AS total, sum(byte_count = 0) AS empty
        FROM file_entry f
        WHERE $_candidate${filter.sql} GROUP BY extension
      ''', filter.parameters);
      var documents = 0,
          emptyDocuments = 0,
          photos = 0,
          recordings = 0,
          videos = 0;
      for (final row in rows) {
        final total = row['total'] as int;
        switch (MediaFormats.kindOf('file${row['extension']}')) {
          case MediaKind.photo:
            photos += total;
          case MediaKind.recording:
            recordings += total;
          case MediaKind.video:
            videos += total;
          case null:
            documents += total;
            emptyDocuments += row['empty'] as int;
        }
      }
      return (
        documents: documents,
        emptyDocuments: emptyDocuments,
        photos: photos,
        recordings: recordings,
        videos: videos,
      );
    } finally {
      db.close();
    }
  });

  /// Count one pass on a separate read connection so opening Settings never
  /// blocks search on a whole-volume catalog count.
  static Future<int> estimateChecks(
    String path, {
    required int initialAfter,
    required int initialEnd,
    required int changeAfter,
    required int changeEnd,
    EmbeddingSelection selection = EmbeddingSelection.all,
  }) {
    if (initialAfter >= initialEnd && changeAfter >= changeEnd)
      return Future.value(0);
    return Isolate.run(() {
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        var count = 0;
        final initial = selection.catalogFilter();
        final changes = selection.catalogFilter(
          path: 'c.path',
          includeRemoved: true,
        );
        if (initialAfter < initialEnd) {
          count +=
              db
                      .select(
                        '''
            SELECT count(*) AS n FROM file_entry f
            WHERE id > ? AND id <= ? AND $_candidate${initial.sql}
          ''',
                        [initialAfter, initialEnd, ...initial.parameters],
                      )
                      .single['n']
                  as int;
        }
        if (changeAfter < changeEnd) {
          count +=
              db
                      .select(
                        '''
            SELECT count(*) AS n FROM content_change c
            ${selection.restricted ? 'LEFT JOIN file_entry f ON f.path = c.path' : ''}
            WHERE sequence > ? AND sequence <= ?${changes.sql}
          ''',
                        [changeAfter, changeEnd, ...changes.parameters],
                      )
                      .single['n']
                  as int;
        }
        return count;
      } finally {
        db.close();
      }
    });
  }

  static String get _candidate =>
      '''
    is_directory = 0 AND extension IN ($_extensions)
    AND EXISTS (SELECT 1 FROM scope_entry WHERE file_id = f.id)
  ''';

  ResultSet initial(
    int after,
    int end, [
    EmbeddingSelection selection = EmbeddingSelection.all,
  ]) {
    final filter = selection.catalogFilter();
    return database.select(
      '''
    SELECT id, path FROM file_entry f
    WHERE id > ? AND id <= ? AND $_candidate${filter.sql}
    ORDER BY id LIMIT 32
    ''',
      [after, end, ...filter.parameters],
    );
  }

  ResultSet changes(
    int after, [
    EmbeddingSelection selection = EmbeddingSelection.all,
  ]) {
    final filter = selection.catalogFilter(
      path: 'c.path',
      includeRemoved: true,
    );
    return database.select(
      '''
      SELECT c.sequence, c.path FROM content_change c
      ${selection.restricted ? 'LEFT JOIN file_entry f ON f.path = c.path' : ''}
      WHERE c.sequence > ?${filter.sql} ORDER BY c.sequence LIMIT 32
      ''',
      [after, ...filter.parameters],
    );
  }

  bool contains(String path) => database
      .select(
        '''
    SELECT 1 FROM file_entry f WHERE path = ? AND $_candidate
    ''',
        [path],
      )
      .isNotEmpty;
}
