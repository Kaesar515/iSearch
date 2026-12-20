import 'dart:io';
import 'dart:typed_data';

import 'package:intelligent_local_search/media_embedding_worker.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  if (arguments.length < 3 || arguments.length > 4) {
    stderr.writeln(
      'Usage: verify_media_embedding <release-dir> <profile-dir> <fixture-dir> '
      '[cpu|gpu|auto]',
    );
    exitCode = 2;
    return;
  }
  final processor = arguments.length == 4 ? arguments.last : 'cpu';
  final timer = Stopwatch()..start();
  final worker = await MediaEmbeddingWorker.start(
    arguments[0],
    arguments[1],
    processor: processor,
  );
  stdout.writeln(
    'Ready in ${timer.elapsedMilliseconds} ms using ${worker.processor}'
    '${worker.adapter == null ? '' : ' (${worker.adapter})'}',
  );
  if (worker.processorNote case final note?) stdout.writeln(note);
  try {
    await _reject(worker.embedImage(Uint8List.fromList([0xff, 0xd8, 0xff])));
    await _reject(worker.embedImage(Uint8List(4 * 1024 * 1024 + 1)));
    await _reject(worker.embedText(''));
    final png = await File(
      p.join(arguments[2], 'red-square.png'),
    ).readAsBytes();
    final oversizedDimensions = Uint8List.fromList(png);
    ByteData.sublistView(oversizedDimensions).setUint32(16, 20000);
    await _reject(worker.embedImage(oversizedDimensions));

    timer.reset();
    final vectors = await Future.wait([
      worker.embedImage(png),
      worker.embedImage(
        await File(p.join(arguments[2], 'blue-circle.png')).readAsBytes(),
      ),
    ]);
    stdout.writeln('Two visual vectors in ${timer.elapsedMilliseconds} ms');

    final queries = [
      'a red square on a white background',
      'ein rotes Quadrat auf weißem Hintergrund',
      'مربع أحمر على خلفية بيضاء',
    ];
    for (final query in queries) {
      timer.reset();
      final vector = await worker.embedText(query);
      final red = _cosine(vector, vectors.first);
      final blue = _cosine(vector, vectors.last);
      if (red < mediaSimilarityFloor || blue >= mediaSimilarityFloor) {
        throw StateError(
          'The photo scores did not separate at the search threshold.',
        );
      }
      stdout.writeln(
        'Red ${red.toStringAsFixed(4)} > blue ${blue.toStringAsFixed(4)} '
        'in ${timer.elapsedMilliseconds} ms',
      );
    }

    final unrelated = await worker.embedText(
      'a motorcycle engine making noise',
    );
    if (vectors.any(
      (photo) => _cosine(unrelated, photo) >= mediaSimilarityFloor,
    )) {
      throw StateError(
        'An unrelated query crossed the photo search threshold.',
      );
    }

    final jpeg = File(p.join(arguments[2], 'red-square.jpg'));
    if (await jpeg.exists()) {
      final vector = await worker.embedImage(await jpeg.readAsBytes());
      final similarity = _cosine(vector, vectors.first);
      if (similarity < 0.95) throw StateError('JPEG encoding drifted.');
      stdout.writeln('JPEG/PNG cosine ${similarity.toStringAsFixed(4)}');
    }
  } finally {
    await worker.close();
    await worker.close();
  }
  try {
    await worker.embedText('red square');
    throw const FormatException('The closed worker accepted a request.');
  } on StateError {
    stdout.writeln('Rejected invalid input, recovered, and closed cleanly.');
  }
}

Future<void> _reject(Future<Float32List> request) async {
  try {
    await request;
  } on FormatException {
    return;
  }
  throw StateError('The worker accepted invalid input.');
}

double _cosine(Float32List query, Float32List candidate) {
  if (query.length != 768 || candidate.length != 768) {
    throw StateError('Unexpected vector dimensions.');
  }
  var similarity = 0.0;
  for (var index = 0; index < query.length; index++) {
    similarity += query[index] * candidate[index];
  }
  if (!similarity.isFinite) throw StateError('The vector is not finite.');
  return similarity;
}
