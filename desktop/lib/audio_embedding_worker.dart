part of 'media_embedding_worker.dart';

const audioEmbeddingModelFile = 'embeddinggemma-2-740m.litertlm';
const audioEmbeddingModelHash =
    'e7a8a2204b91e0f96e92960e84a09a89212e1633dcb7575a9bf3378b4df77f4c';
const audioEmbeddingModelBytes = 484622336;
const audioEmbeddingProfile =
    'embeddinggemma2-740m-litert020-audio-search-v1-768:$audioEmbeddingModelHash';

/// Optional sound embeddings. The 740M bundle and its vector profile are
/// independent of the photo engine and the document model.
final class AudioEmbeddingWorker {
  AudioEmbeddingWorker._(this._worker);

  final MediaEmbeddingWorker _worker;

  static File model(String runtime) =>
      File(p.join(runtime, 'models', audioEmbeddingModelFile));

  static bool bundled(String runtime) =>
      File(p.join(runtime, mediaWorkerFile)).existsSync() &&
      File(p.join(runtime, 'litert-lm.dll')).existsSync() &&
      model(runtime).existsSync();

  static Future<AudioEmbeddingWorker> start(
    String runtime,
    String profile,
  ) async {
    runtime = p.absolute(runtime);
    if (!bundled(runtime))
      throw StateError('The sound embedding model is unavailable.');
    final modelFile = model(runtime);
    await MediaEmbeddingWorker._verifyModel(
      modelFile,
      audioEmbeddingModelBytes,
      audioEmbeddingModelHash,
    );
    return AudioEmbeddingWorker._(
      await MediaEmbeddingWorker._open(
        runtime,
        p.absolute(profile),
        modelFile,
        'media-embedding-740m-litert020-audio-cpu',
        'audio',
      ),
    );
  }

  bool get isClosed => _worker.isClosed;

  /// Samples are mono, signed little-endian 16-bit PCM at 16 kHz.
  Future<Float32List> embedPcm(Uint8List samples) {
    if (samples.isEmpty ||
        samples.length.isOdd ||
        samples.length > mediaAudioLimit) {
      return Future.error(
        const FormatException('Invalid sound embedding samples.'),
      );
    }
    return _worker._submit(mediaAudioKind, samples);
  }

  Future<Float32List> embedText(String query) => _worker.embedText(query);

  Future<void> close() => _worker.close();
}
