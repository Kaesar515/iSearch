import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/decision_router.dart';
import 'package:intelligent_local_search/retrieval_modes.dart';

void main() {
  test('ranking depth is independent of route selection', () {
    final mode = RetrievalOverrides.parse({
      'tree': 'inherit',
      'decisionMaker': 'off',
      'decisionRanking': 'top3',
    }).apply((tree: true, decisionMaker: true, decisionRanking: 10));
    expect(mode, (tree: true, decisionMaker: false, decisionRanking: 3));
    expect(
      () => RetrievalOverrides.parse({'decisionRanking': 'on'}),
      throwsFormatException,
    );
  });

  const rankingModel = String.fromEnvironment('ISEARCH_RANK_TEST_MODEL');
  test(
    'native scorer handles bounded ranking batches on CPU',
    () async {
      const passages = [
        'Class diagrams use a hollow triangle to show inheritance.',
        'An inheritance arrow points from the subclass toward its superclass.',
        'An association shows which instances reference other instances.',
        'Cooking instructions for dried lentils.',
        'A weather forecast for the weekend.',
        'A mobile phone can use satellite navigation.',
        'Marketing results for a small business.',
        'A subclass extends the public interface of its superclass.',
        'Author names in the bibliography.',
        'Bus routes in a city center.',
      ];
      final router = DecisionRouter();
      addTearDown(router.reset);
      for (final count in [3, 10]) {
        final result = await router.rank(
          'Which end of a class diagram inheritance arrow indicates the superclass?',
          rankingModel,
          passages.take(count).toList(),
          const Duration(seconds: 15),
        );
        expect(result.state, 'cpu');
        expect(result.scores, hasLength(count));
        expect(result.scores!.every((score) => score.isFinite), isTrue);
        print(
          'CPU scoring $count passages in ${result.elapsedMs} ms: ${result.scores}',
        );
      }
    },
    skip: rankingModel.isEmpty || !DecisionRouter.labEnabled,
  );

  test('a branch bound includes an unusually strong member', () {
    final bound = VectorBound.from([
      Float32List.fromList([0, 1]),
      Float32List.fromList([0, 1]),
      Float32List.fromList([1, 0]),
    ]);
    expect(bound.upper(Float32List.fromList([1, 0])), greaterThanOrEqualTo(1));
  });

  test('late video and audio coverage uses bounded windows', () {
    const duration = 2160000;
    final frames = distributedSampleStarts(duration, 12, 2500, windowMs: 1);
    final sound = distributedSampleStarts(duration, 4, 10000, windowMs: 10000);
    expect(frames.first, 0);
    expect(frames.last, greaterThan(duration * 0.9));
    expect(frames.length, 12);
    expect(sound.length, 4);
    expect(sound.last, duration - 10000);
    expect(distributedSampleStarts(1800, 4, 10000, windowMs: 10000), [0]);
  });
}
