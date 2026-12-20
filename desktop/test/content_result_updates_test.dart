import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/content_index.dart';
import 'package:intelligent_local_search/content_result_updates.dart';

ContentHit hit(String name, {required bool words}) => (
  path: name,
  text: name,
  first: 1,
  last: 1,
  words: words,
  kind: 'text',
  size: 12,
  modified: 6,
  additional: [(kind: 'text', first: 2, last: 2)],
);

void main() {
  test(
    'an unchanged query keeps its rows during background word and meaning passes',
    () {
      final old = {
        'words.pdf': hit('words.pdf', words: true),
        'meaning.pdf': hit('meaning.pdf', words: false),
      };
      final words = [hit('words.pdf', words: true)];
      final interim = publishContentHits(
        old,
        words,
        background: true,
        complete: false,
      );
      expect(identical(old, interim), isTrue);
      final unchanged = publishContentHits(
        interim,
        [words.single, hit('meaning.pdf', words: false)],
        background: true,
        complete: true,
      );
      expect(identical(old, unchanged), isTrue);
      final updated = publishContentHits(
        unchanged,
        words,
        background: true,
        complete: true,
      );
      expect(updated.keys, ['words.pdf']);
    },
  );

  test(
    'foreground results are progressive and changed final order is published',
    () {
      final words = hit('words.pdf', words: true);
      final meaning = hit('meaning.pdf', words: false);
      final initial = publishContentHits(
        {},
        [words],
        background: false,
        complete: false,
      );
      expect(initial.keys, ['words.pdf']);
      final full = publishContentHits(
        initial,
        [words, meaning],
        background: false,
        complete: true,
      );
      final reranked = publishContentHits(
        full,
        [meaning, words],
        background: true,
        complete: true,
      );
      expect(reranked.keys, ['meaning.pdf', 'words.pdf']);
    },
  );
}
