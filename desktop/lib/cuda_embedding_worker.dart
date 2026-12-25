import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'windows_process_job.dart';

const cudaModelFile = 'embeddinggemma-2-Q8_0.gguf';
const cudaModelHash =
    '2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135';
const cudaModelBytes = 309855456;
const cudaProfile =
    'embeddinggemma2-q8-0-llama-b12977-search-v1-768:$cudaModelHash';

final class EmbeddingHttpError implements Exception {
  const EmbeddingHttpError(this.status);
  final int status;
  @override
  String toString() => 'Embedding request returned HTTP $status';
}

// Split rejected batches without publishing partial or out-of-order results.
// Cancellation and transport failures must not enqueue more work.
Future<List<Float32List>> embedWithRecovery(
  List<String> texts,
  Future<List<Float32List>> Function(List<String>) encode, {
  required bool Function() cancelled,
  required void Function(int, int) retry,
}) async {
  Future<List<Float32List>> run(List<String> batch) async {
    if (cancelled()) throw StateError('Batch cancelled');
    try {
      return await encode(batch);
    } on EmbeddingHttpError catch (e) {
      if (cancelled() ||
          batch.length < 2 ||
          !const [400, 413, 422, 500, 503].contains(e.status))
        rethrow;
      retry(batch.length, e.status);
      final mid = batch.length ~/ 2;
      final left = await run(batch.sublist(0, mid));
      final right = await run(batch.sublist(mid));
      return [...left, ...right];
    }
  }

  return run(texts);
}

final class CudaEmbeddingWorker {
  CudaEmbeddingWorker._(
    this._process,
    this._job,
    this._port,
    this._key,
    this.batchSize,
    this.adapter,
  ) {
    void read(String line) {
      if (line.contains('offloaded 25/25 layers to GPU')) _gpuOffloaded = true;
      if (!_ready.isCompleted &&
          line.contains('listening on http://127.0.0.1:$_port')) {
        _ready.complete(adapter == null || _gpuOffloaded);
      }
    }

    _logs = [
      for (final stream in [_process.stdout, _process.stderr])
        stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen(read),
    ];
    unawaited(_process.exitCode.then((_) => close()));
  }

  final int batchSize;
  final String? adapter;
  final Process _process;
  final WindowsProcessJob _job;
  final int _port;
  final String _key;
  final _ready = Completer<bool>();
  final _http = HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = const Duration(seconds: 2);
  late final List<StreamSubscription<String>> _logs;
  bool _closed = false;
  bool _gpuOffloaded = false;

  static String executable(String runtime) =>
      p.join(runtime, 'cuda', 'llama-server.exe');
  static File model(String runtime) =>
      File(p.join(runtime, 'models', cudaModelFile));
  static bool bundled(String runtime) =>
      File(executable(runtime)).existsSync() && model(runtime).existsSync();
  static String vulkanExecutable(String runtime) =>
      p.join(runtime, 'vulkan', 'llama-server.exe');
  static bool vulkanBundled(String runtime) =>
      File(vulkanExecutable(runtime)).existsSync() &&
      model(runtime).existsSync();
  static bool get cudaDriverAvailable => File(
    p.join(
      Platform.environment['SystemRoot'] ?? r'C:\Windows',
      'System32',
      'nvcuda.dll',
    ),
  ).existsSync();

  static Future<CudaEmbeddingWorker> start(
    String runtime, {
    required int batchSize,
    bool vulkan = false,
    bool alternate = false,
  }) async {
    final program = vulkan ? vulkanExecutable(runtime) : executable(runtime);
    final windows = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final environment = {
      'SystemRoot': windows,
      'PATH': p.join(windows, 'System32'),
    };
    var device = 'CUDA0';
    String? adapter;
    if (vulkan) {
      final process = await Process.start(
        program,
        ['--list-devices'],
        workingDirectory: p.dirname(program),
        includeParentEnvironment: false,
        environment: environment,
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.drain<void>();
      try {
        await process.exitCode.timeout(const Duration(seconds: 5));
      } on TimeoutException {
        process.kill();
        rethrow;
      } finally {
        await errors;
      }
      final devices = RegExp(
        r'^\s*(Vulkan\d+): (.+?) \(\d+ MiB',
        multiLine: true,
      ).allMatches(await output).toList();
      if (devices.isEmpty) throw StateError('No Vulkan GPU available.');
      final preferred = devices.firstWhere(
        (entry) => entry.group(2)!.toLowerCase().contains('nvidia'),
        orElse: () => devices.first,
      );
      final selected = alternate
          ? devices.firstWhere(
              (d) => d != preferred,
              orElse: () => throw StateError('No other Vulkan adapter.'),
            )
          : preferred;
      device = selected.group(1)!;
      adapter = selected.group(2)!;
    }
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final port = reservation.port;
    await reservation.close();
    final random = Random.secure();
    final key = base64UrlEncode(List.generate(32, (_) => random.nextInt(256)));
    final process = await Process.start(
      program,
      [
        '--host',
        '127.0.0.1',
        '--port',
        '$port',
        '--model',
        model(runtime).path,
        '--embeddings',
        '--device',
        device,
        '--n-gpu-layers',
        'all',
        '--ctx-size',
        '${batchSize * 1024}',
        '--batch-size',
        '4096',
        '--ubatch-size',
        '4096',
        '--parallel',
        '$batchSize',
        '--threads-http',
        '2',
        '--no-ui',
        '--no-agent',
        '--no-slots',
        '--no-warmup',
        if (vulkan) ...['--verbosity', '4'],
        '--no-cache-prompt',
        '--offline',
        '--cors-origins',
        'none',
      ],
      workingDirectory: p.dirname(program),
      includeParentEnvironment: false,
      environment: {...environment, 'LLAMA_API_KEY': key},
    );
    try {
      return CudaEmbeddingWorker._(
        process,
        WindowsProcessJob.attach(process.pid),
        port,
        key,
        batchSize,
        adapter,
      );
    } catch (_) {
      process.kill();
      rethrow;
    }
  }

  Future<void> waitUntilReady() async {
    if (!await _ready.future.timeout(const Duration(seconds: 25))) {
      throw StateError('CUDA worker exited during setup.');
    }
  }

  bool _cold = true;
  Future<List<Float32List>> embed(List<String> texts) async {
    // Cold Vulkan startup can take longer than a steady-state batch.
    final seconds = adapter == null
        ? 8
        : _cold
        ? 90
        : 20;
    final result = await _embed(texts).timeout(Duration(seconds: seconds));
    _cold = false;
    return result;
  }

  Future<List<Float32List>> _embed(List<String> texts) async {
    if (_closed) throw StateError('CUDA worker closed.');
    if (texts.isEmpty || texts.length > batchSize) {
      throw const FormatException('Invalid CUDA batch.');
    }
    final request = await _http.postUrl(
      Uri.http('127.0.0.1:$_port', '/v1/embeddings'),
    );
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_key');
    request.write(jsonEncode({'input': texts}));
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw EmbeddingHttpError(response.statusCode);
    }
    final bytes = BytesBuilder(copy: false);
    final maximumBytes = 4096 + texts.length * 768 * 32;
    await for (final chunk in response) {
      if (bytes.length + chunk.length > maximumBytes) {
        throw const FormatException('CUDA response is too large.');
      }
      bytes.add(chunk);
    }
    final data =
        (jsonDecode(utf8.decode(bytes.takeBytes())) as Map)['data'] as List;
    if (data.length != texts.length) {
      throw const FormatException('Incomplete CUDA embedding batch.');
    }
    final vectors = List<Float32List?>.filled(texts.length, null);
    for (final hit in data.cast<Map>()) {
      final index = hit['index'] as int;
      final values = hit['embedding'] as List;
      if (index < 0 ||
          index >= vectors.length ||
          vectors[index] != null ||
          values.length != 768) {
        throw const FormatException('Invalid CUDA embedding response.');
      }
      final vector = Float32List(768);
      var norm = 0.0;
      for (var i = 0; i < vector.length; i++) {
        final value = vector[i] = (values[i] as num).toDouble();
        norm += value * value;
      }
      if (!norm.isFinite || (norm - 1).abs() > 0.003) {
        throw const FormatException('Invalid CUDA vector normalization.');
      }
      vectors[index] = vector;
    }
    return vectors.cast<Float32List>();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted) _ready.complete(false);
    _http.close(force: true);
    _job.close();
    for (final log in _logs) {
      unawaited(log.cancel());
    }
  }
}
