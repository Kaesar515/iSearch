import 'dart:convert';

import 'content_source.dart';
import 'media_formats.dart';

enum EmbeddingFileType {
  documents('Documents', ContentSource.extensions),
  photos('Photos', MediaFormats.photos),
  recordings('Recordings', MediaFormats.recordings),
  videos('Videos', MediaFormats.videos);

  const EmbeddingFileType(this.label, this.extensions);
  final String label;
  final Set<String> extensions;
}

final class EmbeddingSelection {
  const EmbeddingSelection({this.roots, this.types = EmbeddingFileType.values});

  static const all = EmbeddingSelection();
  final List<String>? roots;
  final List<EmbeddingFileType> types;
  bool get restricted =>
      roots != null || types.length != EmbeddingFileType.values.length;

  String get preference => jsonEncode([
    roots == null ? null : (roots!.toSet().toList()..sort()),
    [
      for (final type in EmbeddingFileType.values)
        if (types.contains(type)) type.name,
    ],
  ]);

  static EmbeddingSelection read(String? value) {
    if (value == null) return all;
    try {
      final [roots, types] = jsonDecode(value) as List<dynamic>;
      return EmbeddingSelection(
        roots: (roots as List<dynamic>?)?.cast<String>(),
        types: (types as List<dynamic>)
            .map((type) => EmbeddingFileType.values.byName(type as String))
            .toList(),
      );
    } catch (_) {
      return const EmbeddingSelection(roots: [], types: []);
    }
  }

  static String prefix(String root) => root.endsWith(r'\') ? root : '$root\\';

  ({String sql, List<String> parameters}) catalogFilter({
    String path = 'f.path',
    String extension = 'f.extension',
    bool includeRemoved = false,
  }) {
    final selected = roots;
    if (types.isEmpty || selected?.isEmpty == true) {
      return (sql: ' AND 0', parameters: const []);
    }
    final extensions = {
      for (final type in types) ...type.extensions,
    }.map((extension) => "'$extension'").join(', ');
    final conditions = [
      if (selected != null)
        "(${List.filled(selected.length, '($path >= ? AND $path < ?)').join(' OR ')})",
      if (types.length != EmbeddingFileType.values.length)
        "($extension IN ($extensions)${includeRemoved ? ' OR f.path IS NULL' : ''})",
    ];
    return (
      sql: conditions.isEmpty ? '' : " AND ${conditions.join(' AND ')}",
      parameters: [
        if (selected != null)
          for (final root in selected) ...[
            prefix(root),
            "${prefix(root).substring(0, prefix(root).length - 1)}]",
          ],
      ],
    );
  }
}
