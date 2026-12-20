import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

const gpuWorkerFile = 'ISearchGpuWorker.exe';

/// One private pipe and one request at a time. Native GPU failures stay in
/// the child process, and the indexing worker owns the recovery decision.
final class GpuEmbeddingWorker {
  GpuEmbeddingWorker._(this._process)
    : _responses = StreamIterator(
        _process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ) {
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
  final Process _process;
  final StreamIterator<String> _responses;
  late final StreamSubscription<String> _logs;
  bool _closed = false;
  String? adapter;
  String? backend;

  static Future<GpuEmbeddingWorker> start(
    String runtime,
    String model,
    String cache,
  ) async {
    final process = await Process.start(p.join(runtime, gpuWorkerFile), [
      p.join(runtime, 'litert-lm.dll'),
      model,
      cache,
    ], workingDirectory: runtime);
    return GpuEmbeddingWorker._(process);
  }

  Future<void> waitUntilReady() async {
    if (await _line(const Duration(seconds: 30)) != 'ready') {
      throw StateError('GPU initialization failed.');
    }
  }

  Future<String> _line(Duration timeout) async {
    if (!await _responses.moveNext().timeout(timeout)) {
      throw StateError('GPU worker exited.');
    }
    return _responses.current;
  }

  Future<Float32List> embed(String text) async {
    if (_closed) throw StateError('GPU worker closed.');
    _process.stdin.writeln(jsonEncode(text));
    await _process.stdin.flush().timeout(const Duration(seconds: 2));
    final values = jsonDecode(await _line(const Duration(seconds: 5))) as List;
    if (values.length != 768)
      throw const FormatException('Invalid GPU vector.');
    final vector = Float32List.fromList(
      values.cast<num>().map((v) => v.toDouble()).toList(),
    );
    if (vector.any((value) => !value.isFinite)) {
      throw const FormatException('Invalid GPU vector.');
    }
    return vector;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _process.kill();
    unawaited(_responses.cancel());
    unawaited(_logs.cancel());
    unawaited(
      _process.stdin.close().then<void>((_) {}, onError: (Object _) {}),
    );
  }
}
