import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/cuda_embedding_worker.dart';
import 'package:intelligent_local_search/cuda_power.dart';

void main() {
  test('Balanced is the new default, existing preferences survive', () {
    expect(CudaPowerMode.fromPreference(null), CudaPowerMode.balanced);
    for (final mode in CudaPowerMode.values) {
      expect(CudaPowerMode.fromPreference(mode.name), mode);
    }
    expect(
      CudaPowerMode.full.pacing(const Duration(milliseconds: 90)),
      Duration.zero,
    );
  });
  test(
    'Split a rejected batch in order without losing duplicate text',
    () async {
      final inputs = ['1', '3', '2', '1', '5'];
      var retries = 0;
      final output = await embedWithRecovery(
        inputs,
        (batch) async {
          if (batch.length > 2) throw const EmbeddingHttpError(400);
          return [
            for (final text in batch)
              Float32List.fromList([double.parse(text)]),
          ];
        },
        cancelled: () => false,
        retry: (_, _) => retries++,
      );
      expect(output.map((v) => v.single), [1, 3, 2, 1, 5]);
      expect(retries, 2);
    },
  );
  test('Cancellation prevents further retries', () async {
    var calls = 0;
    await expectLater(
      embedWithRecovery(
        ['a', 'b'],
        (batch) async {
          calls++;
          throw const EmbeddingHttpError(413);
        },
        cancelled: () => calls > 0,
        retry: (_, _) => fail('cancelled'),
      ),
      throwsA(isA<EmbeddingHttpError>()),
    );
    expect(calls, 1);
  });
  test('A bad singleton stops, partial results do not escape', () async {
    var calls = 0;
    await expectLater(
      embedWithRecovery(
        ['good', 'bad'],
        (batch) async {
          calls++;
          if (batch.contains('bad')) throw const EmbeddingHttpError(400);
          return [Float32List(768)];
        },
        cancelled: () => false,
        retry: (_, _) {},
      ),
      throwsA(isA<EmbeddingHttpError>()),
    );
    expect(calls, 3);
  });
}
