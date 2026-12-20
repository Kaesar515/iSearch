import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'media_embedding_protocol.dart';
import 'windows_process_job.dart';

part 'audio_embedding_worker.dart';

const mediaWorkerFile = 'ISearchMediaWorker.exe';
const mediaModelFile = 'embeddinggemma-2-text-vision-440m.litertlm';
const mediaModelBytes = 387710976;
const mediaModelHash =
    '92dcbea108899e5d6e30d919b0744f90d9967e80c67a4ab5503ac16d54f62eb0';
const mediaProfile =
    'embeddinggemma2-440m-litert020-search-v1-768:$mediaModelHash';
const mediaSimilarityFloor = 0.66;

const _queryPrefix = 'task: search result | query: ';
const _qualificationPngs = [
  // Red square and blue circle drawn on separate white backgrounds.
  'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAAZklEQVR42u3aQQoAIAgE'
      'QI3+/2X7QlBgwezZgwMeBM2qip8z4vMAAAAAAAAAdGZuVWX2dLexpxkhAAAAAAAAAA'
      'AAAAAAAAAAAAAAAAAAAAAAAAAAgLh/J374r84IAQAAAAAAABxkAb3gB391ec3fAAAAAElFTkSuQmCC',
  'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAIAAAAlC+aJAAAA4UlEQVR42u2ZQQ7DMAgE'
      'Y8T/v+ze2x5sMGCU4Rg1uwzZKFQec86nc8nTvAAAAAAAAAAAgMrSCNEx/l+PWLs0'
      'oe/fHxwk0YS+Q0kkv/uDt3sB/PZ+ES1s/UvNFicp794p+74PWdD4zeJyT/c2C7mqe'
      '4MRy1wXgLT87NoRoRYAyfnZMiVCAAAAAADxACXHaIumRKgLQHKK1u2IUCOAtBRtGU'
      'mcdEL3lgiFMhjEX/kSBz0Em6x6zE791fRMRKqMT4lIrb1/BHpwhOuJuuuQb53k9mP'
      'Wks2PZQ4AAAAAAAAAAHDUB94EOYtS+EArAAAAAElFTkSuQmCC',
];
const _qualificationQueries = [
  'a red square on a white background',
  'a blue circle on a white background',
  'a motorcycle engine making noise',
];
typedef _QualificationVectors = ({
  List<Float32List> queries,
  List<Float32List> photos,
  int imageMicros,
});

/// One resident model in a child process. A stalled or crashed native runtime
/// cannot take down metadata search or block the Flutter isolate.
final class MediaEmbeddingWorker {
  MediaEmbeddingWorker._(this._process, this._job, this.processor)
    : _responses = MediaFrameReader(_process.stdout) {
    unawaited(_process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
    _logs = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          final match = _selected.firstMatch(line);
          if (match != null) {
            adapter = match.group(1)!.trim();
            backend = match.group(2)!.trim();
          }
        });
  }

  static final _selected = RegExp(
    r'Selected adapter: ([^,]+), .*backend=([^,]+)',
  );
  static const _callTimeout = Duration(seconds: 15);
  final Process _process;
  final WindowsProcessJob _job;
  final MediaFrameReader _responses;
  late final StreamSubscription<String> _logs;
  final String processor;
  String? adapter;
  String? backend;
  String? processorNote;
  Future<void> _tail = Future<void>.value();
  Future<void>? _closing;
  int _pending = 0;

  bool get isClosed => _closing != null;

  static File model(String runtime) =>
      File(p.join(runtime, 'models', mediaModelFile));

  static bool bundled(String runtime) =>
      File(p.join(runtime, mediaWorkerFile)).existsSync() &&
      File(p.join(runtime, 'litert-lm.dll')).existsSync() &&
      model(runtime).existsSync();

  static Future<MediaEmbeddingWorker> start(
    String runtime,
    String profile, {
    String processor = 'auto',
  }) async {
    runtime = p.absolute(runtime);
    profile = p.absolute(profile);
    if (!bundled(runtime)) {
      throw StateError('The visual search runtime or model is unavailable.');
    }
    final modelFile = model(runtime);
    await _verifyModel(modelFile, mediaModelBytes, mediaModelHash);
    final cpu = await _open(
      runtime,
      profile,
      modelFile,
      'media-embedding-440m-litert020-cpu',
      'cpu',
    );
    final shadersAvailable = [
      'dxcompiler.dll',
      'dxil.dll',
    ].every((file) => File(p.join(runtime, file)).existsSync());
    if (processor != 'auto' && processor != 'gpu') return cpu;
    if (!shadersAvailable) {
      if (processor == 'gpu') {
        cpu.processorNote =
            'The visual GPU runtime is unavailable. Photos use CPU.';
      }
      return cpu;
    }

    // Keep CPU as the reference for vectors already committed to this profile.
    // CUDA is a different executable and is used only for the document model.
    MediaEmbeddingWorker? gpu;
    try {
      gpu = await _open(
        runtime,
        profile,
        modelFile,
        'media-embedding-440m-litert020-gpu',
        'gpu',
      );
      final cpuReference = await _qualificationVectors(cpu);
      final candidate = await _qualificationVectors(gpu);
      if (gpu.adapter == null || gpu.backend != 'Direct3D 12') {
        throw StateError('No Direct3D visual adapter was identified.');
      }
      if (!_rankingsAgree(cpuReference, candidate)) {
        throw StateError(
          'Visual GPU inference did not match the CPU reference.',
        );
      }
      if (candidate.imageMicros >= cpuReference.imageMicros * 0.85) {
        await gpu.close();
        cpu.processorNote = 'CPU was faster for this visual workload.';
        return cpu;
      }
      await cpu.close();
      return gpu;
    } catch (_) {
      await gpu?.close();
      cpu.processorNote = 'Visual GPU qualification failed. Photos use CPU.';
      return cpu;
    }
  }

  static Future<_QualificationVectors> _qualificationVectors(
    MediaEmbeddingWorker worker,
  ) async {
    final queries = [
      for (final query in _qualificationQueries) await worker.embedText(query),
    ];
    final images = _qualificationPngs.map(base64Decode).toList();
    final timer = Stopwatch()..start();
    final photos = [for (final image in images) await worker.embedImage(image)];
    return (
      queries: queries,
      photos: photos,
      imageMicros: timer.elapsedMicroseconds,
    );
  }

  static bool _rankingsAgree(
    _QualificationVectors cpu,
    _QualificationVectors gpu,
  ) {
    final referenceVectors = [...cpu.queries, ...cpu.photos];
    final gpuVectors = [...gpu.queries, ...gpu.photos];
    for (var index = 0; index < referenceVectors.length; index++) {
      final reference = referenceVectors[index];
      final candidate = gpuVectors[index];
      final norms = math.sqrt(
        _dot(reference, reference) * _dot(candidate, candidate),
      );
      if (_dot(reference, candidate) / norms < 0.995) return false;
    }

    // Check an existing CPU index queried by GPU, a GPU-built index queried
    // after fallback, and like-device matches. Check the unrelated query too.
    for (var index = 0; index < cpu.queries.length; index++) {
      final reference = cpu.photos
          .map((v) => _dot(cpu.queries[index], v))
          .toList();
      for (final queries in [cpu.queries, gpu.queries]) {
        for (final photos in [cpu.photos, gpu.photos]) {
          final scores = photos.map((v) => _dot(queries[index], v)).toList();
          for (var photo = 0; photo < photos.length; photo++) {
            if ((reference[photo] - scores[photo]).abs() > 0.025 ||
                (scores[photo] >= mediaSimilarityFloor) != (index == photo)) {
              return false;
            }
          }
          if (index < photos.length &&
              scores[index] - scores[1 - index] < 0.1) {
            return false;
          }
        }
      }
    }
    return true;
  }

  static double _dot(Float32List first, Float32List second) {
    var result = 0.0;
    for (var index = 0; index < first.length; index++) {
      result += first[index] * second[index];
    }
    return result;
  }

  static Future<void> _verifyModel(File model, int bytes, String hash) async {
    if (await model.length() != bytes ||
        (await sha256.bind(model.openRead()).first).toString() != hash) {
      throw StateError('The media search model failed verification.');
    }
  }

  static Future<MediaEmbeddingWorker> _open(
    String runtime,
    String profile,
    File modelFile,
    String cacheName,
    String mode,
  ) async {
    final cache = await Directory(
      p.join(profile, cacheName),
    ).create(recursive: true);
    final windows = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final process = await Process.start(
      p.join(runtime, mediaWorkerFile),
      [p.join(runtime, 'litert-lm.dll'), modelFile.path, cache.path, mode],
      workingDirectory: cache.path,
      includeParentEnvironment: false,
      environment: {
        'SystemRoot': windows,
        'PATH': p.join(windows, 'System32'),
        'LOCALAPPDATA': cache.path,
      },
    );
    final WindowsProcessJob job;
    try {
      job = WindowsProcessJob.attach(process.pid);
    } catch (_) {
      process.kill();
      rethrow;
    }
    final worker = MediaEmbeddingWorker._(
      process,
      job,
      mode == 'gpu' ? 'gpu' : 'cpu',
    );
    try {
      final ready = await worker._read().timeout(const Duration(seconds: 30));
      if (ready.$1 != mediaReadyKind) {
        throw StateError('Visual search model initialization failed.');
      }
      return worker;
    } catch (_) {
      await worker.close();
      rethrow;
    }
  }

  Future<MediaFrame> _read() async {
    final frame = await _responses.read(
      (kind) => switch (kind) {
        mediaReadyKind || mediaErrorKind => 0,
        mediaVectorKind => mediaVectorBytes,
        _ => -1,
      },
    );
    if (frame == null) throw StateError('The visual search worker exited.');
    return frame;
  }

  Future<Float32List> embedImage(Uint8List encoded) {
    if (encoded.isEmpty || encoded.length > mediaImageLimit) {
      return Future.error(
        const FormatException('Visual input is too large or empty.'),
      );
    }
    return _submit(mediaImageKind, encoded);
  }

  /// Accepts the unformatted user query and applies the pinned retrieval prompt.
  Future<Float32List> embedText(String text) {
    final query = text.trim();
    if (query.isEmpty || query.length > mediaTextLimit) {
      return Future.error(
        const FormatException('Visual search query is too large or empty.'),
      );
    }
    final bytes = utf8.encode('$_queryPrefix$query');
    if (bytes.length > mediaTextLimit) {
      return Future.error(
        const FormatException('Visual search query is too large.'),
      );
    }
    return _submit(mediaTextKind, bytes);
  }

  Future<Float32List> _submit(int kind, Uint8List payload) {
    if (isClosed)
      return Future.error(StateError('The visual search worker is closed.'));
    if (_pending >= 3)
      return Future.error(StateError('The visual search worker is busy.'));
    // A caller can reuse its decoder buffer while this request waits in line.
    final bytes = Uint8List.fromList(payload);
    _pending++;
    final request = _tail.then((_) => _embed(kind, bytes));
    _tail = request
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() => _pending--);
    return request;
  }

  Future<Float32List> _embed(int kind, Uint8List payload) async {
    if (isClosed) throw StateError('The visual search worker is closed.');
    late final MediaFrame response;
    try {
      response = await _exchange(kind, payload).timeout(_callTimeout);
      if (response.$1 != mediaErrorKind &&
          (response.$1 != mediaVectorKind ||
              response.$2.length != mediaVectorBytes)) {
        throw const FormatException('Invalid visual search response.');
      }
    } catch (_) {
      _process.kill();
      unawaited(close());
      rethrow;
    }
    if (response.$1 == mediaErrorKind) {
      throw const FormatException(
        'The visual search model could not encode this input.',
      );
    }
    return Float32List.view(response.$2.buffer);
  }

  Future<MediaFrame> _exchange(int kind, Uint8List payload) async {
    _process.stdin.add(mediaHeader(kind, payload.length));
    _process.stdin.add(payload);
    await _process.stdin.flush();
    return _read();
  }

  Future<void> close() => _closing ??= _dispose();

  Future<void> _dispose() async {
    try {
      await _process.stdin.close().timeout(const Duration(seconds: 2));
      await _process.exitCode.timeout(const Duration(seconds: 2));
    } catch (_) {
      _process.kill();
      await _process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
    } finally {
      _job.close();
      await _responses.close();
      await _logs.cancel();
    }
  }
}
