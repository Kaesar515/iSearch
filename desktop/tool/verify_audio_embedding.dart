import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:intelligent_local_search/media_embedding_worker.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 2) {
    stderr.writeln('Usage: verify_audio_embedding <release-dir> <profile-dir>');
    exitCode = 2;
    return;
  }
  final timer = Stopwatch()..start();
  final worker = await AudioEmbeddingWorker.start(arguments[0], arguments[1]);
  stdout.writeln('Sound model ready in ${timer.elapsedMilliseconds} ms');
  try {
    try {
      await worker.embedPcm(Uint8List(3));
      throw StateError('The worker accepted a partial PCM sample.');
    } on FormatException {
      // The next calls must work with the same worker.
    }

    final beeps = _wave((sample) {
      final time = sample / 16000;
      final pulse = time % 0.5 < 0.23;
      return pulse ? (11000 * math.sin(2 * math.pi * 880 * time)).round() : 0;
    });
    final random = math.Random(2026);
    final noise = _wave((_) => random.nextInt(22001) - 11000);
    timer.reset();
    final beepVector = await worker.embedPcm(beeps);
    final noiseVector = await worker.embedPcm(noise);
    stdout.writeln('Two five-second sounds in ${timer.elapsedMilliseconds} ms');
    final beepQuery = await worker.embedText('a series of electronic beeps');
    final noiseQuery = await worker.embedText(
      'the sound of static white noise',
    );
    final beepMatch = _dot(beepQuery, beepVector);
    final beepOther = _dot(beepQuery, noiseVector);
    final noiseMatch = _dot(noiseQuery, noiseVector);
    final noiseOther = _dot(noiseQuery, beepVector);
    stdout.writeln(
      'Beeps: ${beepMatch.toStringAsFixed(4)} vs ${beepOther.toStringAsFixed(4)}',
    );
    stdout.writeln(
      'Noise: ${noiseMatch.toStringAsFixed(4)} vs ${noiseOther.toStringAsFixed(4)}',
    );
    if (beepMatch <= beepOther || noiseMatch <= noiseOther) {
      throw StateError('The sound model failed the synthetic ranking check.');
    }
    for (final (label, query) in [
      ('German beeps', 'eine Reihe elektronischer Pieptöne'),
      ('Arabic beeps', 'سلسلة أصوات صفير إلكترونية'),
      ('Unrelated query', 'a photograph of a red square'),
    ]) {
      timer.reset();
      final vector = await worker.embedText(query);
      final beep = _dot(vector, beepVector);
      final noise = _dot(vector, noiseVector);
      stdout.writeln(
        '$label ${beep.toStringAsFixed(4)} and ${noise.toStringAsFixed(4)} '
        'in ${timer.elapsedMilliseconds} ms',
      );
      if (label == 'Unrelated query' && math.max(beep, noise) >= 0.70) {
        throw StateError('The unrelated query crossed the sound threshold.');
      }
    }
  } finally {
    await worker.close();
  }
}

Uint8List _wave(int Function(int) sampleAt) {
  final payload = ByteData(16000 * 5 * 2);
  for (var index = 0; index < payload.lengthInBytes ~/ 2; index++) {
    payload.setInt16(index * 2, sampleAt(index), Endian.little);
  }
  return payload.buffer.asUint8List();
}

double _dot(Float32List query, Float32List candidate) {
  if (query.length != 768 || candidate.length != 768) {
    throw StateError('Unexpected sound vector dimensions.');
  }
  var similarity = 0.0;
  for (var index = 0; index < query.length; index++) {
    similarity += query[index] * candidate[index];
  }
  if (!similarity.isFinite) throw StateError('The sound vector is not finite.');
  return similarity;
}
