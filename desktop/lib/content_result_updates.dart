import 'package:flutter/foundation.dart';

import 'content_index.dart';

Map<String, ContentHit> publishContentHits(
  Map<String, ContentHit> current,
  List<ContentHit> hits, {
  required bool background,
  required bool complete,
}) {
  if (background && !complete) return current;
  final next = {for (final hit in hits) hit.path.toLowerCase(): hit};
  if (!listEquals(current.keys.toList(), next.keys.toList())) return next;
  for (final entry in next.entries) {
    final old = current[entry.key]!;
    final hit = entry.value;
    if (old.path != hit.path ||
        old.text != hit.text ||
        old.first != hit.first ||
        old.last != hit.last ||
        old.words != hit.words ||
        old.kind != hit.kind ||
        old.size != hit.size ||
        old.modified != hit.modified ||
        !listEquals(old.additional, hit.additional)) {
      return next;
    }
  }
  return current;
}
