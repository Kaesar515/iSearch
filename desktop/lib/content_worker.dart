import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'content_catalog.dart';
import 'content_index.dart';
import 'content_source.dart';
import 'cuda_embedding_worker.dart';
import 'cuda_power.dart';
import 'decision_router.dart';
import 'embedding_engine.dart';
import 'embedding_selection.dart';
import 'gpu_embedding_worker.dart';
import 'media_decoder.dart';
import 'media_embedding_worker.dart';
import 'media_formats.dart';
import 'metadata.dart';
import 'query_relevance.dart';
import 'retrieval_modes.dart';
import 'windows_files.dart';
import 'windows_sha256.dart';

const contentModelFile = 'embeddinggemma-2-text-270m.litertlm';
const _modelHash =
    '2d079ee2f6f066b1f368e8d7c819f55214eaef1d0513b312321901f30ab286fb';
const _modelBytes = 164626432;
const _profile = 'litert-lm-0.20.0-search-v1-768';

typedef ContentStatus = ({
  bool enabled,
  bool paused,
  bool model,
  bool busy,
  RetrievalModes searchModes,
  ({int generation, String stage, int elapsedMs})? clear,
  EmbeddingSelection embeddingSelection,
  int files,
  int meaningFiles,
  int visualOnlyDocuments,
  int visualFiles,
  int soundFiles,
  int photos,
  int recordings,
  int videos,
  ContentFileTotals? contentTotals,
  bool visualAvailable,
  bool soundAvailable,
  String? visualProcessor,
  String? videoDecoder,
  int mediaVisualFailures,
  int mediaSoundFailures,
  Map<String, int> preparationOutcomes,
  String? preparingMedia,
  int passages,
  int pendingPassages,
  int pendingDocuments,
  int incompleteDocuments,
  List<Map<String, Object?>> recentPreparationEvents,
  int? documentEtaMs,
  bool checkingFiles,
  int fileChecksDone,
  int? fileChecksTotal,
  int checked,
  int skipped,
  int elapsedMs,
  Map<String, int> stageMs,
  int revision,
  String processor,
  String activeProcessor,
  String? processorNote,
  int cpuPassages,
  int gpuPassages,
  int cudaPassages,
  bool cudaBundled,
  bool vulkanBundled,
  CudaPowerMode cudaPower,
  int cudaFullBatch,
  int cudaBatchLimit,
  bool cudaPausedForPower,
  int cudaLargestBatch,
  int? cudaLastBatch,
  int cudaPacingMs,
  String embeddingProfile,
  String? notice,
});
typedef ContentResults = ({
  List<ContentHit> hits,
  int elapsedMs,
  int queryEncodingMs,
  int lookupMs,
  bool meaning,
  Map<String, Object> retrieval,
});
typedef ContentQueryPage = ({ContentResults result, bool complete});
typedef _Request = ({String name, Object? argument, SendPort reply});

final class ContentWorker {
  ContentWorker._(this._inbox, this._isolate);

  final SendPort _inbox;
  final Isolate _isolate;
  bool _closed = false;

  static Future<ContentWorker> start(
    String profile,
    String runtime,
    List<SearchScope> scopes,
    List<SearchScope> exclusions, {
    bool Function()? readPowerLimit,
  }) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(_serve, (
      profile,
      runtime,
      scopes,
      exclusions,
      ready.sendPort,
      readPowerLimit,
    ));
    try {
      final port = await ready.first.timeout(const Duration(seconds: 15));
      if (port is! SendPort)
        throw StateError('Could not open the content index.');
      return ContentWorker._(port, isolate);
    } catch (_) {
      isolate.kill();
      rethrow;
    } finally {
      ready.close();
    }
  }

  Future<T> request<T>(String name, [Object? argument]) async {
    if (_closed) throw StateError('The content search window closed.');
    final reply = ReceivePort();
    _inbox.send((name: name, argument: argument, reply: reply.sendPort));
    try {
      final (value, error) =
          await reply.first.timeout(const Duration(seconds: 45))
              as (Object?, String?);
      if (error != null) throw StateError(error);
      return value as T;
    } finally {
      reply.close();
    }
  }

  Stream<ContentQueryPage> meaningPages(
    SearchSpec spec, {
    bool connector = false,
  }) async* {
    if (_closed) throw StateError('The content search window closed.');
    final reply = ReceivePort();
    _inbox.send((
      name: connector ? 'connector-meaning-pages' : 'progressive-meaning',
      argument: spec,
      reply: reply.sendPort,
    ));
    try {
      await for (final message in reply.timeout(const Duration(seconds: 45))) {
        final (value, error) = message as (Object?, String?);
        if (error != null) throw StateError(error);
        final page = value as ContentQueryPage;
        yield page;
        if (page.complete) return;
      }
    } finally {
      reply.close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    final pending = request<void>('close');
    _closed = true;
    try {
      await pending;
    } catch (_) {
      _isolate.kill(priority: Isolate.beforeNextEvent);
    }
  }
}

void _serve(
  (
    String,
    String,
    List<SearchScope>,
    List<SearchScope>,
    SendPort,
    bool Function()?,
  )
  start,
) {
  try {
    final service = _ContentService(
      start.$1,
      start.$2,
      start.$3,
      start.$4,
      start.$6,
    );
    final inbox = ReceivePort();
    inbox.listen((message) async {
      final request = message as _Request;
      try {
        if (request.name == 'progressive-meaning' ||
            request.name == 'connector-meaning-pages') {
          final result = await service._search(
            request.argument as SearchSpec,
            meaning: true,
            connector: request.name == 'connector-meaning-pages',
            onProgress: (page) =>
                request.reply.send(((result: page, complete: false), null)),
          );
          request.reply.send(((result: result, complete: true), null));
          return;
        }
        final value = await service.handle(request.name, request.argument);
        request.reply.send((value, null));
      } on FormatException catch (error) {
        request.reply.send((null, error.message));
      } catch (_) {
        request.reply.send((
          null,
          'The local content operation could not finish.',
        ));
      } finally {
        if (request.name == 'close') inbox.close();
      }
    });
    start.$5.send(inbox.sendPort);
    service.start();
  } catch (_) {
    start.$5.send(null);
  }
}

final class _ContentService {
  _ContentService(
    this.profile,
    this.runtime,
    this.scopes,
    this.exclusions,
    this._readPowerLimit,
  ) : _index = ContentIndex(
        p.join(profile, 'content.sqlite'),
        _policySignature(scopes, exclusions),
        cudaProfile: cudaProfile,
      ),
      _metadata = sqlite3.open(
        p.join(profile, 'metadata.sqlite'),
        mode: OpenMode.readOnly,
      );

  final String profile;
  final String runtime;
  final List<SearchScope> scopes;
  final List<SearchScope> exclusions;
  final _windows = WindowsFiles();
  final bool Function()? _readPowerLimit;
  final ContentIndex _index;
  final Database _metadata;
  late var _embeddingSelection = EmbeddingSelection.read(
    _index.setting('embedding-selection'),
  );
  late final _catalog = ContentCatalog(_metadata);
  late var _decoder = MediaDecoder(runtime, profile);
  MediaDecoder? _previewDecoder;
  MediaDecoder? _thumbDecoder;
  MediaEmbeddingWorker? _vision;
  AudioEmbeddingWorker? _audio;
  Future<MediaEmbeddingWorker?>? _warmingVision;
  Future<AudioEmbeddingWorker?>? _warmingAudio;
  bool _visionFailed = false;
  bool _visionGpuFailed = false;
  bool _audioFailed = false;
  int _visionRevision = 0;
  String? _lastVisualProcessor;
  static const _contentExtensions = {
    ...ContentSource.extensions,
    ...MediaFormats.extensions,
  };
  ContentExtractor? _extractor;
  Future<ContentExtractor>? _openingExtractor;
  Future<ContentExtractor> _getExtractor() async {
    if (_extractor != null) return _extractor!;
    try {
      return _extractor = await (_openingExtractor ??= ContentExtractor.start(
        p.join(runtime, 'pdfium.dll'),
      ));
    } finally {
      _openingExtractor = null;
    }
  }

  int _previewId = 0;
  EmbeddingEngine? _engine;
  Future<EmbeddingEngine>? _warming;
  GpuEmbeddingWorker? _gpu;
  GpuEmbeddingWorker? _startingGpu;
  CudaEmbeddingWorker? _cuda;
  CudaEmbeddingWorker? _startingCuda;
  Future<CudaEmbeddingWorker?>? _warmingCuda;
  bool _cudaVerified = false;
  bool _cudaFailed = false;
  bool _autoCudaFailed = false;
  bool _alternateVulkan = false;
  int? _cudaReducedBatch;
  bool _limitedPower = false;
  int _cudaLargestBatch = 0;
  int? _cudaLastBatch;
  int _cudaPacingMs = 0;
  int _processorRevision = 0;
  int _cpuPassages = 0;
  int _gpuPassages = 0;
  int _cudaPassages = 0;
  String _activeProcessor = 'CPU';
  String? _processorNote;
  bool _gpuRejected = false;
  Future<void>? _scan;
  Future<void>? _clearing;
  ({int generation, String stage, int elapsedMs})? _clearState;
  Timer? _updates;
  Timer? _idle;
  bool _cancelled = false;
  bool _closing = false;
  bool _verified = false;
  int _queryEncoders = 0;
  bool _engineFailed = false;
  int _catalogRevision = 0;
  int? _scannedRevision;
  int _searchGeneration = 0;
  int _connectorSearchGeneration = 0;
  int _revision = 0;
  ({
    int revision,
    bool busy,
    bool searchingCuda,
    bool indexingCuda,
    ContentIndexProgress data,
  })?
  _cachedProgress;
  final _progressAge = Stopwatch();
  ContentFileTotals? _totals;
  int? _totalsRevision;
  bool _countingTotals = false;
  final _totalsAge = Stopwatch();
  int _checked = 0;
  bool _checkingFiles = false;
  int _fileChecksDone = 0;
  int? _firstCatalogBatchMs;
  int? _fileChecksTotal;
  int _fileCheckPass = 0;
  int _skipped = 0;
  int _mediaVisualFailures = 0;
  int _mediaSoundFailures = 0;
  final _preparationOutcomes = <String, int>{};
  String? _preparingMedia;
  final _mediaTimer = Stopwatch();
  final _documentDrain = Stopwatch();
  int _initialDrainPending = 0;
  bool _drainingCuda = false;
  final _timer = Stopwatch();
  final _extractTimer = Stopwatch();
  final _embedTimer = Stopwatch();
  final _writeTimer = Stopwatch();
  final _modelTimer = Stopwatch();
  int _acceleratorVerifyMs = 0;
  int _acceleratorLoadMs = 0;
  String? _notice;
  final _decision = DecisionRouter();

  File get _model => File(p.join(runtime, 'models', contentModelFile));
  bool get _enabled => switch (_index.setting('enabled')) {
    'true' => true,
    'false' => false,
    _ => _catalog.state.enabled,
  };
  bool get _paused => _index.setting('paused') == 'true';
  RetrievalModes get _searchModes => (
    tree: _index.setting('tree-search') == 'true',
    decisionMaker: _index.setting('decision-maker') == 'true',
    decisionRanking: _index.setting('decision-ranking') == 'true' ? 10 : 0,
  );
  String get _processor => switch (_index.setting('processor')) {
    'cpu' => 'cpu',
    'gpu' => 'gpu',
    'cuda' => 'cuda',
    'vulkan' => 'vulkan',
    _ => 'auto',
  };
  late final _hasCuda = CudaEmbeddingWorker.bundled(runtime);
  late final _hasVulkan = CudaEmbeddingWorker.vulkanBundled(runtime);
  late final _hasCudaDriver = CudaEmbeddingWorker.cudaDriverAvailable;
  String? get _accelerator => switch (_processor) {
    'cuda' => 'cuda',
    'vulkan' => 'vulkan',
    'auto' ||
    'gpu' when !_autoCudaFailed && _hasCuda && _hasCudaDriver => 'cuda',
    'auto' || 'gpu' when _hasVulkan => 'vulkan',
    _ => null,
  };
  bool get _useCuda => _accelerator != null && !_cudaFailed;
  CudaPowerMode get _cudaPower =>
      CudaPowerMode.fromPreference(_index.setting('cuda-power'));
  int get _cudaFullBatch =>
      CudaPowerMode.fullBatchFromPreference(_index.setting('cuda-batch'));
  int get _cudaBatchSize =>
      _cudaReducedBatch ??
      (_cudaPower == CudaPowerMode.full
          ? _cudaFullBatch
          : _cudaPower.batchSize);
  bool get _cudaPausedForPower => _accelerator != null && _limitedPower;
  bool get _stopScan => _cancelled || _cudaPausedForPower;
  bool get _useCudaForSearch => _useCuda && _index.hasVectors(cuda: true);

  static String _policySignature(
    List<SearchScope> scopes,
    List<SearchScope> exclusions,
  ) {
    List<String> encoded(List<SearchScope> entries) =>
        entries
            .map(
              (scope) =>
                  jsonEncode([scope.root, scope.volume, scope.includeHidden]),
            )
            .toList()
          ..sort();
    return jsonEncode([
      _profile,
      _modelHash,
      encoded(scopes),
      encoded(exclusions),
    ]);
  }

  ContentIndexProgress _progress(bool searchingCuda, bool indexingCuda) {
    final busy = _scan != null;
    final cached = _cachedProgress;
    if (cached != null &&
        cached.busy == busy &&
        cached.searchingCuda == searchingCuda &&
        cached.indexingCuda == indexingCuda &&
        (cached.revision == _revision ||
            busy && _progressAge.elapsed < const Duration(seconds: 3))) {
      return cached.data;
    }
    final data = _index.measureProgress(
      cudaSearch: searchingCuda,
      cudaIndex: indexingCuda,
      selection: _embeddingSelection,
    );
    _cachedProgress = (
      revision: _revision,
      busy: busy,
      searchingCuda: searchingCuda,
      indexingCuda: indexingCuda,
      data: data,
    );
    _progressAge
      ..reset()
      ..start();
    return data;
  }

  void _refreshTotals() {
    if (_countingTotals ||
        _totalsRevision == _catalogRevision ||
        _totalsAge.isRunning &&
            _totalsAge.elapsed < const Duration(seconds: 5)) {
      return;
    }
    final revision = _catalogRevision;
    final selection = _embeddingSelection;
    _countingTotals = true;
    _totalsAge
      ..reset()
      ..start();
    unawaited(
      ContentCatalog.countFiles(
            p.join(profile, 'metadata.sqlite'),
            selection: selection,
          )
          .then<void>(
            (counts) {
              if (!identical(selection, _embeddingSelection)) return;
              _totals = counts;
              _totalsRevision = revision;
            },
            onError: (Object _) {
              // A closed or busy catalog will be checked on the next poll.
            },
          )
          .whenComplete(() => _countingTotals = false),
    );
  }

  ContentStatus get _status {
    final progress = _progress(_useCudaForSearch, _useCuda);
    return (
      enabled: _enabled,
      paused: _paused,
      model: _model.existsSync(),
      busy: _scan != null,
      searchModes: _searchModes,
      clear: _clearState,
      embeddingSelection: _embeddingSelection,
      files: progress.files,
      meaningFiles: progress.meaningFiles,
      visualOnlyDocuments: progress.visualOnlyDocuments,
      visualFiles: progress.visualFiles,
      soundFiles: progress.soundFiles,
      photos: progress.photos,
      recordings: progress.recordings,
      videos: progress.videos,
      contentTotals: _totals,
      visualAvailable: _visualAvailable,
      soundAvailable: _soundAvailable,
      visualProcessor: _lastVisualProcessor,
      videoDecoder: _decoder.lastVideoBackend,
      mediaVisualFailures: _mediaVisualFailures,
      mediaSoundFailures: _mediaSoundFailures,
      preparationOutcomes: Map.of(_preparationOutcomes),
      preparingMedia: _preparingMedia,
      passages: progress.passages,
      pendingPassages: progress.pendingPassages,
      pendingDocuments: progress.pendingDocuments,
      incompleteDocuments: progress.incompleteDocuments,
      recentPreparationEvents: _index.recentPreparationEvents,
      documentEtaMs: _embeddingSelection.restricted
          ? null
          : _estimateDocumentTime(progress.pendingPassages),
      checkingFiles: _checkingFiles,
      fileChecksDone: _fileChecksDone,
      fileChecksTotal: _fileChecksTotal,
      checked: _checked,
      skipped: _skipped,
      elapsedMs: _timer.elapsedMilliseconds,
      stageMs: {
        if (_firstCatalogBatchMs != null)
          'firstCatalogBatch': _firstCatalogBatchMs!,
        'extract': _extractTimer.elapsedMilliseconds,
        'encode': _embedTimer.elapsedMilliseconds,
        'write': _writeTimer.elapsedMilliseconds,
        'modelLoad': _modelTimer.elapsedMilliseconds,
        'acceleratorVerify': _acceleratorVerifyMs,
        'acceleratorLoad': _acceleratorLoadMs,
        'mediaPreparation': _mediaTimer.elapsedMilliseconds,
      },
      revision: _revision,
      processor: _processor,
      activeProcessor: _activeProcessor,
      processorNote: _processorNote,
      cpuPassages: _cpuPassages,
      gpuPassages: _gpuPassages,
      cudaPassages: _cudaPassages,
      cudaBundled: _hasCuda,
      vulkanBundled: _hasVulkan,
      cudaPower: _cudaPower,
      cudaFullBatch: _cudaFullBatch,
      cudaBatchLimit: _cudaBatchSize,
      cudaPausedForPower: _cudaPausedForPower,
      cudaLargestBatch: _cudaLargestBatch,
      cudaLastBatch: _cudaLastBatch,
      cudaPacingMs: _cudaPacingMs,
      embeddingProfile: _useCuda ? cudaProfile : _profile,
      notice: _notice,
    );
  }

  int? _estimateDocumentTime(int pending) {
    final measuredMs = _documentDrain.elapsedMilliseconds;
    final completed = _initialDrainPending - pending;
    if (!_documentDrain.isRunning ||
        _stopScan ||
        _paused ||
        _useCuda != _drainingCuda ||
        measuredMs < 15000 ||
        completed < 32 ||
        pending == 0) {
      return null;
    }
    return (measuredMs * pending / completed).round();
  }

  Future<Object?> handle(String name, Object? argument) async {
    if (_closing) return null;
    switch (name) {
      case 'status':
        if (argument == true && _enabled) _refreshTotals();
        return _status;
      case 'warm-search':
        unawaited(_warmSearchModels());
      case 'tree-search':
      case 'decision-maker':
      case 'decision-ranking':
        if (argument is! bool) throw const FormatException('Choose on or off.');
        _index.save(name, '$argument');
        _searchGeneration++;
        if (name == 'decision-maker' && !argument) _decision.reset();
      case 'embedding-selection':
        final selection = _validateEmbeddingSelection(
          argument as EmbeddingSelection,
        );
        if (selection.preference == _embeddingSelection.preference) return null;
        _index.save('embedding-selection', selection.preference);
        _embeddingSelection = selection;
        _cachedProgress = null;
        _totals = null;
        _totalsRevision = null;
        _totalsAge.stop();
        _revision++;
        if (_scan != null) {
          _cancelled = true;
          _stopDecoding();
          await _scan;
        }
        _fileCheckPass++;
        _fileChecksDone = 0;
        _fileChecksTotal = null;
        _maybeScan(force: true);
      case 'cuda-power':
        final mode = CudaPowerMode.fromPreference(argument as String?);
        if (mode.name != argument)
          throw const FormatException('Choose a GPU power mode.');
        if (mode == _cudaPower) return null;
        final previousBatch = _cudaBatchSize;
        _index.save('cuda-power', mode.name);
        await _applyCudaSettings(previousBatch);
      case 'cuda-batch':
        if (argument is! int ||
            !CudaPowerMode.fullBatchSizes.contains(argument)) {
          throw const FormatException('Choose a supported CUDA batch size.');
        }
        if (argument == _cudaFullBatch &&
            _cudaReducedBatch == null &&
            !_cudaFailed) {
          return null;
        }
        final previousBatch = _cudaBatchSize;
        _index.save('cuda-batch', '$argument');
        await _applyCudaSettings(previousBatch);
      case 'processor':
        if (!const [
          'auto',
          'cpu',
          'gpu',
          'cuda',
          'vulkan',
        ].contains(argument)) {
          throw const FormatException('Choose an available content processor.');
        }
        _index.save('processor', argument as String);
        _searchGeneration++;
        _connectorSearchGeneration++;
        _decision.reset();
        if (_scan != null) _cancelled = true;
        _stopAccelerators();
        final revision = _processorRevision;
        _stopDecoding();
        await _stopVision();
        await _scan;
        if (revision != _processorRevision || _closing) return null;
        _gpuRejected = false;
        _cudaFailed = false;
        _autoCudaFailed = false;
        _alternateVulkan = false;
        _cudaReducedBatch = null;
        _visionFailed = false;
        _visionGpuFailed = false;
        _audioFailed = false;
        _processorNote = null;
        _activeProcessor = 'CPU';
        _maybeScan(force: true);
      case 'enable':
        if (_index.clearPending) {
          throw const FormatException('Finish clearing saved contents first.');
        }
        _index.save('enabled', 'true');
        _index.save('paused', 'false');
        _maybeScan(force: true);
      case 'pause':
        final paused = argument as bool;
        _index.save('paused', paused.toString());
        if (paused) {
          _cancelled = true;
          _stopAccelerators();
          _stopDecoding();
          await _stopVision();
          await _scan;
        } else {
          _maybeScan(force: true);
        }
      case 'refresh':
        _scannedRevision = null;
        _visionFailed = false;
        _visionGpuFailed = false;
        _audioFailed = false;
        if (_scan != null) {
          _cancelled = true;
          _stopAccelerators();
          _stopDecoding();
          await _stopVision();
          await _scan;
        }
        _index.save('available', '');
        _maybeScan(force: true);
      case 'catalog':
        _catalogRevision = argument as int;
        _maybeScan();
      case 'cancel-search':
        _searchGeneration++;
      case 'cancel-connector-search':
        _connectorSearchGeneration++;
      case 'cancel-preview':
        _previewId++;
        _thumbDecoder?.close();
        _previewDecoder?.close();
        _previewDecoder = null;
      case 'search':
        final (spec, meaning) = argument as (SearchSpec, bool);
        return await _search(spec, meaning: meaning);
      case 'connector-search':
        final (spec, meaning) = argument as (SearchSpec, bool);
        return await _search(spec, meaning: meaning, connector: true);
      case 'pdf-preview':
        final id = ++_previewId;
        final (path, page, modified, size) =
            argument as (String, int, int, int);
        if (p.extension(path).toLowerCase() != '.pdf' || page < 1) return null;
        final scope = _grant(path, _availableScopes(), {});
        if (scope == null || !_eligibleFile(scope, path)) return null;
        final file = _fingerprint(path);
        if (file == null ||
            file.modified ~/ 1000 != modified ||
            file.size != size)
          return null;
        final extractor = await _getExtractor();
        if (id != _previewId || _closing) return null;
        final result = await extractor.previewPdf(
          path,
          scope.includeHidden,
          page,
        );
        return id == _previewId &&
                !_closing &&
                _fingerprint(path) == file &&
                _grant(path, _availableScopes(), {}) != null &&
                _eligibleFile(scope, path)
            ? result
            : null;
      case 'thumbnail':
      case 'preview':
        final thumb = name == 'thumbnail';
        final decoder = MediaDecoder(runtime, profile);
        if (thumb) {
          _thumbDecoder?.close();
          _thumbDecoder = decoder;
        } else {
          _previewDecoder?.close();
          _previewDecoder = decoder;
        }
        final (path, timestamp) = argument as (String, int?);
        final scope = _grant(path, _availableScopes(), {});
        final file = scope == null ? null : _fingerprint(path);
        if (file == null || scope == null || !decoder.visualAvailable) {
          return null;
        }
        try {
          final image = switch (MediaFormats.kindOf(path)) {
            MediaKind.photo => await decoder.photo(
              path,
              includeHidden: scope.includeHidden,
            ),
            MediaKind.video when timestamp != null => await decoder.videoFrame(
              path,
              timestamp,
              includeHidden: scope.includeHidden,
            ),
            _ => null,
          };
          return !_closing &&
                  identical(thumb ? _thumbDecoder : _previewDecoder, decoder) &&
                  _fingerprint(path) == file &&
                  _eligibleFile(scope, path)
              ? image
              : null;
        } catch (_) {
          return null;
        }
      case 'clear':
        if (_clearing == null) {
          _index.beginClear();
          _startClear('clearing');
        }
      case 'close':
        _closing = _cancelled = true;
        _decision.reset();
        _stopAccelerators();
        _stopDecoding();
        _thumbDecoder?.close();
        _previewDecoder?.close();
        await _stopVision();
        _searchGeneration++;
        _connectorSearchGeneration++;
        _updates?.cancel();
        try {
          await _scan;
          await _clearing;
        } finally {
          _idle?.cancel();
          _engine?.close();
          await _extractor?.close();
          _index.close();
          _metadata.close();
        }
      default:
        throw const FormatException('Unknown content operation.');
    }
    return null;
  }

  void _stopDecoding() {
    _decoder.close();
    _decoder = MediaDecoder(runtime, profile);
  }

  EmbeddingSelection _validateEmbeddingSelection(EmbeddingSelection choice) {
    final selected = choice.roots;
    if (choice.types.isEmpty || selected?.isEmpty == true) {
      throw const FormatException(
        'Choose at least one location and file type.',
      );
    }
    if (selected == null) return choice;
    if (selected.length > 32) {
      throw const FormatException('Choose up to 32 drives and folders.');
    }
    final roots = <String>{};
    for (final input in selected) {
      final folder = _windows.select(
        input,
        includeHidden: true,
        forContent: true,
      );
      if (_excluded(folder.root, folder.volume) ||
          !scopes.any(
            (scope) =>
                scope.volume == folder.volume &&
                scope.contains(folder.root) &&
                _windows.allowedPath(
                  folder.root,
                  includeHidden: scope.includeHidden,
                  forContent: true,
                ),
          )) {
        throw const FormatException(
          'Choose folders within your approved search locations.',
        );
      }
      roots.add(folder.root);
    }
    return EmbeddingSelection(roots: roots.toList(), types: choice.types);
  }

  Future<void> _applyCudaSettings(int previousBatch) async {
    if (_accelerator == null) return;
    _cudaReducedBatch = null;
    if (previousBatch != _cudaBatchSize || _cudaFailed) {
      _searchGeneration++;
      if (_scan != null) _cancelled = true;
      _stopAccelerators();
      _stopDecoding();
      await _stopVision();
      final revision = _processorRevision;
      await _scan;
      if (revision != _processorRevision || _closing) return;
    }
    _cudaFailed = false;
    _processorNote = null;
    _maybeScan(force: true);
  }

  void start() {
    if (_index.clearPending) _startClear('resuming');
    _index.archiveTranscripts();
    _limitedPower = _powerLimited();
    _updates = Timer.periodic(const Duration(seconds: 5), (_) {
      final previous = _limitedPower;
      _limitedPower = _powerLimited();
      if (_limitedPower != previous && _accelerator != null)
        _scannedRevision = null;
      _maybeScan(checkAvailability: true);
    });
    _maybeScan();
  }

  void _startClear(String stage) {
    final generation = _index.clearGeneration;
    _clearState = (generation: generation, stage: stage, elapsedMs: 0);
    _clearing = _clearSavedContents(
      generation,
    ).whenComplete(() => _clearing = null);
  }

  Future<void> _clearSavedContents(int generation) async {
    final timer = Stopwatch()..start();
    try {
      _searchGeneration++;
      _connectorSearchGeneration++;
      _cancelled = true;
      _stopAccelerators();
      _stopDecoding();
      _thumbDecoder?.close();
      _previewDecoder?.close();
      _previewDecoder = null;
      await _stopVision();
      await _scan;
      while (!_closing && _index.clearBatch()) {
        await Future<void>.delayed(Duration.zero);
      }
      if (_closing) return;
      _index.finishClear();
      _skipped = _checked = 0;
      _fileCheckPass++;
      _fileChecksDone = 0;
      _fileChecksTotal = null;
      _timer.reset();
      _notice = null;
      _clearState = (
        generation: generation,
        stage: 'complete',
        elapsedMs: timer.elapsedMilliseconds,
      );
    } catch (_) {
      _clearState = (
        generation: generation,
        stage: 'failed',
        elapsedMs: timer.elapsedMilliseconds,
      );
    } finally {
      _revision++;
    }
  }

  bool _powerLimited() =>
      _readPowerLimit?.call() ?? _windows.limitsBackgroundPower;

  void _maybeScan({bool force = false, bool checkAvailability = false}) {
    if (_closing ||
        !_enabled ||
        _paused ||
        _cudaPausedForPower ||
        scopes.isEmpty ||
        _scan != null) {
      return;
    }
    if (!force && _catalogRevision == _scannedRevision) {
      if (!checkAvailability ||
          _availableScopes().map((scope) => scope.root).join('|') ==
              _index.setting('available')) {
        return;
      }
    }
    _scannedRevision = _catalogRevision;
    _cancelled = false;
    _scan = _build().whenComplete(() => _scan = null);
  }

  Future<EmbeddingEngine> _getEngine() {
    if (_engine case final existing?) return Future.value(existing);
    return _warming ??= _warmEngine().whenComplete(() => _warming = null);
  }

  bool get _visualAvailable =>
      _decoder.visualAvailable && MediaEmbeddingWorker.bundled(runtime);
  late final _hasSoundModel = AudioEmbeddingWorker.bundled(runtime);
  bool get _soundAvailable => _decoder.visualAvailable && _hasSoundModel;

  String _mediaProfileFor(MediaKind kind) => [
    'media-v1',
    if (kind != MediaKind.photo) 'distributed-sampling-v1',
    if (kind != MediaKind.recording && _visualAvailable) mediaProfile,
    if (kind != MediaKind.photo && _soundAvailable) audioEmbeddingProfile,
  ].join(':');

  Future<MediaEmbeddingWorker?> _getVision() {
    if (_vision case final worker? when !worker.isClosed) {
      return Future.value(worker);
    }
    if (_vision?.processor == 'gpu') _visionGpuFailed = true;
    if (_visionFailed || _closing || !_visualAvailable) {
      return Future.value(null);
    }
    return _warmingVision ??= _openVision().whenComplete(
      () => _warmingVision = null,
    );
  }

  Future<MediaEmbeddingWorker?> _openVision() async {
    final revision = _visionRevision;
    try {
      final choice = _processor == 'cpu' || _visionGpuFailed
          ? 'cpu'
          : _processor == 'auto'
          ? 'auto'
          : 'gpu';
      final worker = await MediaEmbeddingWorker.start(
        runtime,
        profile,
        processor: choice,
      );
      if (_closing || revision != _visionRevision) {
        await worker.close();
        return null;
      }
      _lastVisualProcessor = worker.adapter ?? 'CPU';
      if (worker.processor == 'cpu' && choice != 'cpu') _visionGpuFailed = true;
      return _vision = worker;
    } catch (_) {
      if (revision == _visionRevision) {
        _visionFailed = true;
        _notice = 'Photo and video meaning search could not start.';
      }
      return null;
    }
  }

  Future<void> _stopVision() async {
    _visionRevision++;
    final worker = _vision;
    final audio = _audio;
    _vision = null;
    _audio = null;
    await worker?.close();
    await audio?.close();
  }

  Future<AudioEmbeddingWorker?> _getAudio() {
    if (_audio case final worker? when !worker.isClosed) {
      return Future.value(worker);
    }
    if (_audioFailed || _closing || !_soundAvailable) return Future.value(null);
    return _warmingAudio ??= _openAudio().whenComplete(
      () => _warmingAudio = null,
    );
  }

  Future<AudioEmbeddingWorker?> _openAudio() async {
    final revision = _visionRevision;
    try {
      final worker = await AudioEmbeddingWorker.start(runtime, profile);
      if (_closing || revision != _visionRevision) {
        await worker.close();
        return null;
      }
      return _audio = worker;
    } catch (_) {
      if (revision == _visionRevision) _audioFailed = true;
      return null;
    }
  }

  Future<EmbeddingEngine> _warmEngine() async {
    _modelTimer.start();
    try {
      return await _openEngine();
    } finally {
      _modelTimer.stop();
    }
  }

  Future<void> _verifyTextModel() async {
    if (!_verified) {
      if (!await _model.exists() ||
          await _model.length() != _modelBytes ||
          (await sha256.bind(_model.openRead()).first).toString() !=
              _modelHash) {
        throw const FormatException(
          'Set up the verified EmbeddingGemma text model.',
        );
      }
      _verified = true;
    }
  }

  Future<EmbeddingEngine> _openEngine() async {
    await _verifyTextModel();
    if (_closing) throw const FormatException('Content search closed.');
    final cache = Directory(p.join(profile, _profile))
      ..createSync(recursive: true);
    return _engine ??= EmbeddingEngine.open(
      p.join(runtime, 'litert-lm.dll'),
      _model.path,
      cache.path,
    );
  }

  Future<void> _warmSearchModels() async {
    if (!_enabled ||
        _closing ||
        _clearState != null ||
        _queryEncoders != 0 ||
        !_index.hasDocuments)
      return;
    _idle?.cancel();
    _queryEncoders++;
    try {
      await Future.wait([
        if (_useCudaForSearch)
          _getCuda()
        else if (_index.hasVectors())
          _getEngine(),
        if (_index.hasVisual) _getVision(),
        if (_index.hasSound) _getAudio(),
      ]);
    } catch (_) {
      // The next query can still serve filenames and saved word matches.
    } finally {
      _queryEncoders--;
      if (!_closing) _unloadWhenIdle(afterSearch: true);
    }
  }

  void _unloadWhenIdle({bool afterSearch = false}) {
    if (_queryEncoders != 0) return;
    _idle?.cancel();
    _idle = Timer(Duration(seconds: afterSearch ? 120 : 45), () {
      if (_scan == null) {
        _engine?.close();
        _engine = null;
        _stopAccelerators();
        unawaited(_stopVision());
      }
    });
  }

  void _stopGpu() {
    _processorRevision++;
    _startingGpu?.close();
    _startingGpu = null;
    _gpu?.close();
    _gpu = null;
  }

  void _stopAccelerators() {
    _stopGpu();
    _startingCuda?.close();
    _startingCuda = null;
    _cuda?.close();
    _cuda = null;
    _warmingCuda = null;
  }

  Future<CudaEmbeddingWorker?> _getCuda() async {
    if (_cuda case final existing?) return existing;
    if (_warmingCuda case final warming?) return warming;
    final warming = _openCuda();
    _warmingCuda = warming;
    try {
      return await warming;
    } finally {
      if (identical(_warmingCuda, warming)) _warmingCuda = null;
    }
  }

  Future<CudaEmbeddingWorker?> _openCuda() async {
    final load = Stopwatch();
    final verify = Stopwatch();
    final scan = _scan;
    final generation = _processorRevision;
    final vulkan = _accelerator == 'vulkan';
    CudaEmbeddingWorker? candidate;
    var reason = 'setup';
    try {
      if (!(vulkan ? _hasVulkan : _hasCuda)) {
        reason = 'missing-runtime';
        return null;
      }
      if (!_cudaVerified) {
        verify.start();
        final model = CudaEmbeddingWorker.model(runtime);
        if (await model.length() != cudaModelBytes ||
            (await fileSha256(model)).toString() != cudaModelHash) {
          reason = 'model-verification';
          return null;
        }
        _cudaVerified = true;
        verify.stop();
      }
      if (generation != _processorRevision) return null;
      load.start();
      _processorNote = vulkan
          ? 'Starting Vulkan. First use may take a minute.'
          : 'Starting NVIDIA CUDA…';
      candidate = await CudaEmbeddingWorker.start(
        runtime,
        batchSize: _cudaBatchSize,
        vulkan: vulkan,
        alternate: vulkan && _alternateVulkan,
      );
      if (generation != _processorRevision) return null;
      _startingCuda = candidate;
      await candidate.waitUntilReady();
      if (vulkan) await candidate.embed(['task: search result | query: setup']);
      if (generation != _processorRevision) return null;
      _processorNote =
          'Using ' +
          (candidate.adapter ?? 'NVIDIA CUDA') +
          ' for document indexing.';
      _cuda = candidate;
      return candidate;
    } on TimeoutException {
      reason = 'startup-timeout';
      return null;
    } catch (_) {
      return null;
    } finally {
      if (identical(_scan, scan) && generation == _processorRevision) {
        _acceleratorVerifyMs += verify.elapsedMilliseconds;
        _acceleratorLoadMs += load.elapsedMilliseconds;
      }
      if (_startingCuda == candidate) _startingCuda = null;
      if (_cuda != candidate) candidate?.close();
      if (candidate == null || _cuda != candidate) {
        if (generation == _processorRevision) _cudaFallback(reason);
      }
    }
  }

  void _cudaFallback(String reason, {int batch = 0}) {
    final backend = _accelerator == 'vulkan' ? 'Vulkan' : 'CUDA';
    _index.preparationEvent(
      'embedding-${backend.toLowerCase()}-$reason',
      '',
      batch == 0 ? '' : 'batch',
      batch,
      1,
    );
    final retrySmaller =
        _cudaBatchSize > CudaPowerMode.full.batchSize &&
        reason != 'missing-runtime' &&
        reason != 'model-verification';
    _stopAccelerators();
    if (retrySmaller) {
      _cudaReducedBatch = CudaPowerMode.full.batchSize;
      _processorNote =
          '$backend reduced its batch size to $_cudaReducedBatch ($reason).';
      _maybeScan(force: true);
      return;
    }
    if (backend == 'Vulkan' &&
        !_alternateVulkan &&
        reason != 'missing-runtime' &&
        reason != 'model-verification') {
      _alternateVulkan = true;
      _cudaReducedBatch = null;
      _processorNote =
          'Vulkan could not continue ($reason). Checking another adapter.';
      return;
    }
    if ((_processor == 'auto' || _processor == 'gpu') &&
        backend == 'CUDA' &&
        _hasVulkan &&
        reason != 'model-verification') {
      _cudaReducedBatch = null;
      _autoCudaFailed = true;
      _processorNote = 'CUDA could not continue ($reason). Trying Vulkan.';
      return;
    }
    _cudaFailed = true;
    _activeProcessor = 'CPU';
    _processorNote =
        '$backend could not continue ($reason). Content indexing is using CPU.';
    _maybeScan(force: true);
  }

  Future<GpuEmbeddingWorker?> _qualifiedGpu(EmbeddingEngine cpu) async {
    if (_gpu case final existing?) return existing;
    if (_gpuRejected ||
        _accelerator != null ||
        _processor == 'cpu' ||
        _processor == 'cuda' ||
        _processor == 'vulkan' ||
        (_processor == 'auto' &&
            (!_index.hasVectors() ||
                (_checked < 32 && _index.pendingCount() < 64)))) {
      return null;
    }
    final revision = _processorRevision;
    final timer = Stopwatch()..start();
    GpuEmbeddingWorker? candidate;
    try {
      _processorNote = 'Checking GPU speed and compatibility…';
      final cache = Directory(p.join(profile, '$_profile-gpu'))
        ..createSync(recursive: true);
      candidate = await GpuEmbeddingWorker.start(
        runtime,
        _model.path,
        cache.path,
      );
      if (revision != _processorRevision || _cancelled) return null;
      _startingGpu = candidate;
      await candidate.waitUntilReady();
      if (revision != _processorRevision || _cancelled) return null;
      const sample =
          'title: Test notes | text: Electric buses and cycling lanes help people travel without a private car.';
      final cpuTime = Stopwatch()..start();
      final reference = cpu.embed(sample);
      cpuTime.stop();
      final first = await candidate.embed(sample);
      var cosine = 0.0;
      for (var index = 0; index < reference.length; index++) {
        cosine += reference[index] * first[index];
      }
      if (candidate.adapter == null || cosine < 0.995) {
        throw StateError('The GPU could not be verified.');
      }
      timer.reset();
      for (var attempt = 0; attempt < 3; attempt++) {
        if (revision != _processorRevision || _cancelled) return null;
        final repeated = await candidate.embed(sample);
        var repeatSimilarity = 0.0;
        for (var index = 0; index < first.length; index++) {
          repeatSimilarity += first[index] * repeated[index];
        }
        if (repeatSimilarity < 0.999)
          throw StateError('The GPU result changed.');
      }
      if (revision != _processorRevision || _cancelled) return null;
      final gpuUs = timer.elapsedMicroseconds ~/ 3;
      if (_processor == 'auto' && gpuUs >= cpuTime.elapsedMicroseconds * 0.85) {
        _gpuRejected = true;
        _processorNote = 'CPU was faster for this indexing workload.';
        return null;
      }
      _gpu = candidate;
      _processorNote =
          '${candidate.backend} · GPU check ${(gpuUs / 1000).toStringAsFixed(1)} ms per passage';
      return candidate;
    } catch (_) {
      if (revision == _processorRevision && !_cancelled)
        _fallbackToCpu('verification');
      return null;
    } finally {
      if (_startingGpu == candidate) _startingGpu = null;
      if (_gpu != candidate) candidate?.close();
    }
  }

  void _fallbackToCpu(String stage) {
    _index.preparationEvent('embedding-windows-$stage-failed', '', '', 0, 1);
    _stopGpu();
    _gpuRejected = true;
    _activeProcessor = 'CPU';
    _processorNote = 'Windows GPU $stage failed. Using CPU.';
  }

  Future<Float32List> _embedForIndex(String text, EmbeddingEngine cpu) async {
    final revision = _processorRevision;
    final gpu = _gpu;
    if (gpu != null) {
      try {
        final vector = await gpu.embed(text);
        if (revision == _processorRevision) {
          _activeProcessor = gpu.adapter!;
          _gpuPassages++;
          return vector;
        }
      } catch (_) {
        if (revision == _processorRevision && !_cancelled)
          _fallbackToCpu('encode');
      }
    }
    _activeProcessor = 'CPU';
    _cpuPassages++;
    return cpu.embed(text);
  }

  List<SearchScope> _availableScopes() {
    final mounted = _windows.localDrives(ntfsOnly: true);
    return scopes
        .where(
          (scope) => _windows.scopeAvailable(scope, mounted, forContent: true),
        )
        .toList();
  }

  SearchScope? _grant(
    String path,
    List<SearchScope> available,
    Map<String, bool> parents,
  ) {
    for (final scope in available) {
      if (_eligibleFile(scope, path, parents)) return scope;
    }
    return null;
  }

  bool _excluded(String path, String volume) =>
      exclusions.any((scope) => scope.volume == volume && scope.contains(path));

  bool _listable(String directory, Map<String, bool> checked) =>
      checked.putIfAbsent(directory, () {
        final parent = p.windows.dirname(directory);
        return (parent == directory || _listable(parent, checked)) &&
            _windows.canRead(directory, isDirectory: true);
      });

  bool _eligibleFile(
    SearchScope scope,
    String path, [
    Map<String, bool>? parents,
  ]) =>
      scope.contains(path) &&
      !_excluded(path, scope.volume) &&
      _windows.allowedPath(
        path,
        includeHidden: scope.includeHidden,
        forContent: true,
      ) &&
      _listable(p.windows.dirname(path), parents ?? {}) &&
      FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file &&
      _windows.canRead(path, isDirectory: false);

  ContentFile? _fingerprint(String path) {
    final stat = FileStat.statSync(path);
    return stat.type == FileSystemEntityType.file
        ? (
            path: path,
            size: stat.size,
            modified: stat.modified.microsecondsSinceEpoch,
          )
        : null;
  }

  Future<void> _build() async {
    _checked = _skipped = 0;
    _mediaVisualFailures = 0;
    _mediaSoundFailures = 0;
    _cudaLargestBatch = _cudaPacingMs = 0;
    _acceleratorVerifyMs = 0;
    _acceleratorLoadMs = 0;
    final filePass = ++_fileCheckPass;
    _firstCatalogBatchMs = null;
    _fileChecksDone = 0;
    _fileChecksTotal = null;
    _engineFailed = false;
    _notice = null;
    for (final timer in [
      _timer,
      _extractTimer,
      _embedTimer,
      _writeTimer,
      _modelTimer,
      _mediaTimer,
    ]) {
      timer.reset();
    }
    _timer.start();
    _idle?.cancel();
    try {
      final available = _availableScopes();
      if (available.isEmpty) {
        _index.save('available', '');
        return;
      }
      final state = _catalog.state;
      final identity = state.identity;
      final availability = available.map((scope) => scope.root).join('|');
      final changedCatalog = _index.setting('catalog-identity') != identity;
      final formats = '${_mediaProfileFor(MediaKind.video)}:bounded-input-v3';
      final changedFormats = _index.setting('content-formats') != formats;
      if (changedCatalog ||
          changedFormats ||
          _index.setting('available') != availability) {
        _index.save('bootstrap', '');
        _index.save('bootstrap-after', '0');
        _index.save(
          'bootstrap-end',
          '${changedCatalog ? state.seedEnd : _catalog.end}',
        );
        _index.save(
          'bootstrap-generation',
          '${DateTime.now().microsecondsSinceEpoch}',
        );
        if (changedCatalog) _index.save('changes-after', '0');
        _index.save('catalog-identity', identity);
        _index.save('content-formats', formats);
        _index.save('available', availability);
      }
      final generation = _checkpoint('bootstrap-generation');
      final requested = _embeddingSelection;
      final selection = EmbeddingSelection(
        roots: requested.roots
            ?.where((root) => available.any((scope) => scope.contains(root)))
            .toList(),
        types: requested.types,
      );
      final restricted = selection.restricted;
      final prefix = restricted ? 'selected-' : '';
      final selectionKey = '$generation:${selection.preference}';
      if (restricted && _index.setting('selected-key') != selectionKey) {
        final changeEnd = _catalog.changeEnd;
        _index.save('selected-bootstrap', '');
        _index.save('selected-bootstrap-after', '0');
        _index.save('selected-changes-after', '$changeEnd');
        _index.save('selected-bootstrap-end', '${_catalog.end}');
        _index.save('selected-key', selectionKey);
      }
      final end = _checkpoint('${prefix}bootstrap-end');
      var initialAfter = _checkpoint('${prefix}bootstrap-after');
      var changeAfter = _checkpoint('${prefix}changes-after');
      var initialDone = _index.setting('${prefix}bootstrap') == 'true';
      final hadFinishedCatalog = initialDone;
      final changeEnd = _catalog.changeEnd;
      _checkingFiles = !initialDone || changeAfter < changeEnd;
      if (_checkingFiles) {
        unawaited(
          _estimateFileChecks(
            filePass,
            initialAfter: initialAfter,
            initialEnd: initialDone ? initialAfter : end,
            changeAfter: changeAfter,
            changeEnd: changeEnd,
            selection: selection,
          ),
        );
      }
      final parents = <String, bool>{};
      final roots = selection.types.contains(EmbeddingFileType.documents)
          ? (selection.roots ?? available.map((scope) => scope.root))
                .map(EmbeddingSelection.prefix)
                .toList()
          : <String>[];
      var preferChanges = true;
      Future<void> prepareAndEmbed(
        String path, {
        bool continuation = false,
      }) async {
        await Future.wait([
          _prepare(
            path,
            available,
            parents,
            generation,
            continuation: continuation,
          ),
          if (!_useCuda ||
              !_index.hasVectors(cuda: true) ||
              _index.hasPendingIn(roots, atLeast: _cudaBatchSize, cuda: true))
            _embedBatch(available, parents, roots),
        ]);
      }

      while (!_stopScan) {
        var changes = preferChanges || initialDone;
        var rows = changes
            ? _catalog.changes(changeAfter, selection)
            : _catalog.initial(initialAfter, end, selection);
        if (rows.isEmpty && !initialDone) {
          changes = false;
          rows = _catalog.initial(initialAfter, end, selection);
          if (rows.isEmpty) initialDone = true;
        }
        if (rows.isEmpty && !changes) {
          changes = true;
          rows = _catalog.changes(changeAfter, selection);
        }
        if (rows.isEmpty) {
          final queued = _index.queuedDocuments(selection, roots);
          if (queued.isEmpty) break;
          _checkingFiles = false;
          _fileChecksTotal = _fileChecksDone;
          if (parents.length > 256) parents.clear();
          for (final path in queued) {
            if (_stopScan) break;
            await prepareAndEmbed(path, continuation: true);
            await Future<void>.delayed(Duration.zero);
          }
          continue;
        }
        _checkingFiles = true;
        preferChanges = !changes;
        if (parents.length > 256) parents.clear();
        // Alternate new changes and the saved catalog during the initial run.
        final before = _fileChecksDone;
        try {
          for (final row in rows.take(4)) {
            if (_stopScan) break;
            await prepareAndEmbed(row['path'] as String);
            if (_cancelled) break;
            if (changes) {
              changeAfter = row['sequence'] as int;
            } else {
              initialAfter = row['id'] as int;
            }
            _fileChecksDone++;
            await Future<void>.delayed(Duration.zero);
          }
        } finally {
          if (_fileChecksDone != before) {
            _firstCatalogBatchMs ??= _timer.elapsedMilliseconds;
            if (changes) {
              _index.save('${prefix}changes-after', '$changeAfter');
            } else {
              _index.save('${prefix}bootstrap-after', '$initialAfter');
            }
          }
        }
      }
      if (!_stopScan) {
        if (restricted && changeAfter < changeEnd) {
          _index.save('selected-changes-after', '$changeEnd');
        }
        _checkingFiles = false;
        _fileChecksTotal = _fileChecksDone;
      }
      if (!_stopScan &&
          initialDone &&
          _index.setting('${prefix}bootstrap') != 'true') {
        if (!restricted && available.length == scopes.length)
          _index.finish(generation);
        _index.save('${prefix}bootstrap', 'true');
        _revision++;
      }
      if (!_stopScan &&
          initialDone &&
          _visualAvailable &&
          selection.types.contains(EmbeddingFileType.photos)) {
        await _repairPhotoDecodes(
          selection,
          available,
          generation,
          hadFinishedCatalog,
        );
      }
      if (!restricted &&
          !_stopScan &&
          _canEmbed &&
          available.length == scopes.length) {
        _drainingCuda = _useCuda;
        _initialDrainPending = _index.pendingCount(cuda: _drainingCuda);
        _documentDrain
          ..reset()
          ..start();
      }
      while (!_stopScan &&
          _canEmbed &&
          _index.hasPendingIn(roots, cuda: _useCuda)) {
        await _embedBatch(available, parents, roots);
      }
      if (!restricted &&
          !_stopScan &&
          _useCuda &&
          !_engineFailed &&
          _index.hasVectors(cuda: true) &&
          !_index.hasPendingIn(roots, cuda: true) &&
          _index.setting('cuda-search-ready') != 'true') {
        _index.save('cuda-search-ready', 'true');
        _revision++;
      }
      if (!_useCuda && !_model.existsSync() && _index.hasPendingIn(roots)) {
        _notice =
            'Word search is ready. This build needs its model for meaning search.';
      }
    } on FormatException catch (error) {
      _notice = error.message;
    } catch (_) {
      _recordPreparation('content-preparation-failed');
      _index.preparationEvent('content-preparation-failed', '', '', 0, 1);
      _notice =
          'Some file contents could not be prepared. Refresh in Settings to retry.';
    } finally {
      _documentDrain.stop();
      _checkingFiles = false;
      _timer.stop();
      if (!_closing) _unloadWhenIdle();
    }
  }

  Future<void> _estimateFileChecks(
    int filePass, {
    required int initialAfter,
    required int initialEnd,
    required int changeAfter,
    required int changeEnd,
    required EmbeddingSelection selection,
  }) async {
    try {
      final total = await ContentCatalog.estimateChecks(
        p.join(profile, 'metadata.sqlite'),
        initialAfter: initialAfter,
        initialEnd: initialEnd,
        changeAfter: changeAfter,
        changeEnd: changeEnd,
        selection: selection,
      );
      if (_checkingFiles && filePass == _fileCheckPass)
        _fileChecksTotal = total;
    } catch (_) {
      // Progress can still show completed checks if the estimate is unavailable.
    }
  }

  int _checkpoint(String name) => int.tryParse(_index.setting(name) ?? '') ?? 0;

  Future<void> _repairPhotoDecodes(
    EmbeddingSelection selection,
    List<SearchScope> available,
    int generation,
    bool hadFinishedCatalog,
  ) async {
    final photos = EmbeddingSelection(
      roots: selection.roots,
      types: const [EmbeddingFileType.photos],
    );
    final key = 'photo-signatures-v1:$generation:${photos.preference}';
    if (_index.setting('photo-repair-complete') == key) return;
    if (hadFinishedCatalog) {
      if (_index.setting('photo-repair-key') != key) {
        _index.save('photo-repair-after', '0');
        _index.save('photo-repair-key', key);
      }
      var after = _checkpoint('photo-repair-after');
      final end = _catalog.end;
      final parents = <String, bool>{};
      while (!_stopScan) {
        final rows = _catalog.initial(after, end, photos);
        if (rows.isEmpty) break;
        _checkingFiles = true;
        _fileChecksTotal = null;
        for (final row in rows) {
          if (parents.length > 256) parents.clear();
          await _prepare(row['path'] as String, available, parents, generation);
          if (_stopScan) break;
          after = row['id'] as int;
          _fileChecksDone++;
          await Future<void>.delayed(Duration.zero);
        }
        _index.save('photo-repair-after', '$after');
      }
    }
    if (!_stopScan) _index.save('photo-repair-complete', key);
    _checkingFiles = false;
  }

  bool get _canEmbed =>
      !_engineFailed && (_useCuda || _engine != null || _model.existsSync());

  Future<void> _prepare(
    String path,
    List<SearchScope> available,
    Map<String, bool> parents,
    int generation, {
    bool continuation = false,
  }) async {
    if (!continuation) _checked++;
    final listed = _catalog.contains(path);
    final scope = listed ? _grant(path, available, parents) : null;
    final file = scope == null ? null : _fingerprint(path);
    final mediaKind = MediaFormats.kindOf(path);
    if (file == null || scope == null) {
      if (!listed || available.any((scope) => scope.contains(path))) {
        if (_index.discard(path)) _revision++;
      }
      if (listed) {
        _recordPreparation('source-unavailable');
        if (mediaKind == null) _logDocument(path, 'source-unavailable', 1);
      }
      _skipped++;
      return;
    }
    final pdf = p.windows.extension(path).toLowerCase() == '.pdf';
    final sourceProfile = pdf
        ? 'pdf-v3:${_visualAvailable ? mediaProfile : 'text'}'
        : mediaKind == null
        ? 'document-v3'
        : _mediaProfileFor(mediaKind);
    if (_index.keepIfCurrent(file, generation, mediaProfile: sourceProfile))
      return;
    if (mediaKind != null) {
      _preparingMedia = p.windows.rootPrefix(path);
      _mediaTimer.start();
      try {
        await _prepareMedia(file, scope, mediaKind, generation, sourceProfile);
      } finally {
        _mediaTimer.stop();
        _preparingMedia = null;
      }
      return;
    }

    final work = _index.documentWork(file, sourceProfile);
    final cursor = work?.queued == true ? work!.cursor : null;
    final position = cursor?.section ?? 1;
    final savedPdfImages = <int>{};
    var hadErrors = work?.queued == true && work!.hadErrors;
    _extractTimer.start();
    final ContentRead prepared;
    final images = <MediaPassage>[];
    try {
      final extractor = await _getExtractor();
      prepared = await extractor.read(
        file.path,
        scope.includeHidden,
        cancelled: () => _stopScan,
        cursor: cursor,
        hasImage: pdf && _visualAvailable
            ? (page) {
                final saved = _index.hasPdfImage(file, page, mediaProfile);
                if (saved) savedPdfImages.add(page);
                return saved;
              }
            : null,
        onImage: pdf && _visualAvailable
            ? (page, image) async {
                _extractTimer.stop();
                _mediaTimer.start();
                try {
                  while (_queryEncoders != 0 && !_stopScan) {
                    await Future<void>.delayed(
                      const Duration(milliseconds: 12),
                    );
                  }
                  if (_stopScan) return;
                  try {
                    final vision = await _getVision();
                    if (vision == null)
                      throw StateError('PDF vision unavailable.');
                    if (_stopScan) return;
                    images.add((
                      kind: 'pdf-page',
                      first: page,
                      last: page,
                      text: '',
                      vector: await vision.embedImage(image),
                    ));
                    _recordPreparation('pdf-page-embedded');
                  } catch (_) {
                    if (!_stopScan) {
                      hadErrors = true;
                      _recordPreparation('pdf-page-embedding-failed');
                      _logDocument(path, 'pdf-page-embedding-failed', page);
                    }
                  }
                } finally {
                  _mediaTimer.stop();
                  _extractTimer.start();
                }
              }
            : null,
      );
    } on TimeoutException {
      _recordPreparation('extraction-timed-out');
      if (!_stopScan &&
          _fingerprint(path) == file &&
          _eligibleFile(scope, path)) {
        _logDocument(path, 'extraction-timed-out', position);
        _index.prepare(
          file,
          generation,
          const [],
          mediaProfile: sourceProfile,
          documentBatch: true,
          documentError: true,
        );
        _revision++;
      }
      _skipped++;
      await _extractor?.close();
      _extractor = null;
      return;
    } finally {
      _extractTimer.stop();
    }
    if (_stopScan) return;
    if (!_catalog.contains(file.path) ||
        _fingerprint(file.path) != file ||
        !_eligibleFile(scope, file.path)) {
      if (_index.discard(path)) _revision++;
      _logDocument(path, 'source-changed-or-unavailable', position);
      return;
    }
    for (final entry in prepared.outcomes.entries) {
      _recordPreparation(entry.key, entry.value);
      if (entry.key != 'pdf-text-extracted' &&
          entry.key != 'text-extracted' &&
          entry.key != 'text-empty') {
        hadErrors = true;
        _logDocument(
          path,
          entry.key,
          prepared.issuePositions[entry.key] ?? position,
          entry.value,
        );
      }
    }
    if (!prepared.opened) {
      _skipped++;
      hadErrors = true;
    }
    _writeTimer.start();
    try {
      _index.prepare(
        file,
        generation,
        prepared.passages,
        media: images,
        mediaProfile: sourceProfile,
        documentBatch: true,
        next: prepared.next,
        documentError: hadErrors,
      );
      if (prepared.opened &&
          cursor == null &&
          prepared.next == null &&
          prepared.passages.isEmpty &&
          images.isEmpty &&
          savedPdfImages.isEmpty)
        _skipped++;
      _revision++;
    } finally {
      _writeTimer.stop();
    }
  }

  void _recordPreparation(String reason, [int count = 1]) =>
      _preparationOutcomes.update(
        reason,
        (total) => total + count,
        ifAbsent: () => count,
      );

  void _logDocument(String path, String reason, int position, [int count = 1]) {
    final format = p.windows.extension(path).toLowerCase();
    _index.preparationEvent(
      reason,
      format,
      format == '.pdf' ? 'page' : 'line',
      position,
      count,
    );
  }

  Future<void> _prepareMedia(
    ContentFile file,
    SearchScope scope,
    MediaKind kind,
    int generation,
    String sourceProfile,
  ) async {
    final media = <MediaPassage>[];
    var failed = false;
    final path = file.path;
    final hidden = scope.includeHidden;
    Future<VideoEvidence>? decodedVideo;
    Future<VideoEvidence> decodeVideo() =>
        decodedVideo ??= _decoder.videoEvidence(
          path,
          includeHidden: hidden,
          visual: _visualAvailable,
          sound: _soundAvailable,
          acceleration: switch (_processor) {
            'cuda' => 'cuda',
            'gpu' || 'vulkan' => 'd3d11va',
            _ => null,
          },
        );
    if (kind != MediaKind.recording && _visualAvailable) {
      try {
        final vision = await _getVision();
        if (vision == null) failed = true;
        if (vision != null && !_stopScan) {
          if (kind == MediaKind.photo) {
            final image = await _decoder.photo(path, includeHidden: hidden);
            if (image != null && !_stopScan) {
              media.add((
                kind: 'photo',
                first: 0,
                last: 0,
                text: '',
                vector: await vision.embedImage(image),
              ));
            }
          } else {
            final decoded = await decodeVideo();
            if (decoded.visualError case final error?) throw error;
            for (final frame in decoded.frames) {
              while (_queryEncoders != 0 && !_stopScan) {
                await Future<void>.delayed(const Duration(milliseconds: 12));
              }
              if (_stopScan) break;
              media.add((
                kind: 'frame',
                first: frame.startMs,
                last: frame.startMs,
                text: '',
                vector: await vision.embedImage(frame.image),
              ));
            }
          }
        }
      } catch (error) {
        if (!_stopScan)
          _recordPreparation(
            error is MediaDecodeException
                ? '${kind == MediaKind.photo ? 'photo' : 'visual'}-decode-${error.reason.name}'
                : 'visual-embedding-failed',
          );
        _mediaVisualFailures++;
        failed = true;
      }
    }
    if (kind != MediaKind.photo && _soundAvailable && !_stopScan) {
      try {
        final audio = await _getAudio();
        if (audio == null) failed = true;
        if (audio != null && !_stopScan) {
          final List<MediaSoundClip> clips;
          if (kind == MediaKind.video) {
            final decoded = await decodeVideo();
            if (decoded.soundError case final error?) throw error;
            clips = decoded.clips;
          } else {
            clips = await _decoder.soundClips(path, includeHidden: hidden);
          }
          for (final clip in clips) {
            while (_queryEncoders != 0 && !_stopScan) {
              await Future<void>.delayed(const Duration(milliseconds: 12));
            }
            if (_stopScan) break;
            media.add((
              kind: 'sound',
              first: clip.startMs,
              last: clip.endMs,
              text: '',
              vector: await audio.embedPcm(clip.pcm),
            ));
          }
        }
      } catch (error) {
        if (!_stopScan)
          _recordPreparation(
            error is MediaDecodeException
                ? 'sound-decode-${error.reason.name}'
                : 'sound-embedding-failed',
          );
        _mediaSoundFailures++;
        failed = true;
      }
    }
    if (_stopScan ||
        !_catalog.contains(path) ||
        _fingerprint(path) != file ||
        !_eligibleFile(scope, path))
      return;
    if (media.isEmpty) {
      if (!failed) _recordPreparation('media-no-usable-samples');
      if (_index.discard(path)) _revision++;
      _skipped++;
      return;
    }
    _index.prepare(
      file,
      generation,
      const [],
      media: media,
      mediaProfile: failed ? '' : sourceProfile,
    );
    _revision++;
  }

  Future<void> _embedBatch(
    List<SearchScope> available,
    Map<String, bool> parents,
    List<String> roots,
  ) async {
    if (_stopScan || !_canEmbed || !_index.hasPendingIn(roots, cuda: _useCuda))
      return;
    await Future<void>.delayed(Duration.zero);
    while (_queryEncoders != 0 && !_stopScan) {
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    if (_stopScan) return;
    try {
      if (_useCuda) {
        await _embedCudaBatch(available, parents, roots);
        return;
      }
      final engine = await _getEngine();
      await _qualifiedGpu(engine);
      final entries = <(PendingPassage, Float32List)>[];
      final checked = <ContentFile, bool>{};
      final slice = Stopwatch()..start();
      for (final passage in _index.pending(roots)) {
        if (_cancelled || _queryEncoders != 0) break;
        final file = passage.file;
        if (!checked.putIfAbsent(
          file,
          () => _canPublish(file, available, parents),
        )) {
          if (_index.discard(file.path)) _revision++;
          continue;
        }
        _embedTimer.start();
        try {
          entries.add((
            passage,
            await _embedForIndex(_documentPrompt(passage), engine),
          ));
        } finally {
          _embedTimer.stop();
        }
        await Future<void>.delayed(Duration.zero);
        if (slice.elapsedMilliseconds >= 80) break;
      }
      if (!_cancelled) _publish(entries);
      // Pace background work proportionally to the last slice instead of
      // sleeping after every passage. The isolate remains available to search.
      await Future<void>.delayed(
        Duration(milliseconds: (slice.elapsedMilliseconds ~/ 2).clamp(2, 60)),
      );
    } catch (_) {
      if (!_cancelled) {
        _engineFailed = true;
        _recordPreparation('embedding-failed');
        _index.preparationEvent('embedding-failed', '', '', 0, 1);
        _notice =
            'Word search is ready. Meaning search will retry with the next update.';
      }
    }
  }

  bool _canPublish(
    ContentFile file,
    List<SearchScope> available,
    Map<String, bool> parents,
  ) =>
      _catalog.contains(file.path) &&
      _grant(file.path, available, parents) != null &&
      _fingerprint(file.path) == file;

  String _documentPrompt(PendingPassage passage) {
    final title = String.fromCharCodes(
      p.windows.basename(passage.file.path).runes.take(40),
    );
    return 'title: $title | text: ${passage.text}';
  }

  void _publish(
    List<(PendingPassage, Float32List)> entries, {
    bool cuda = false,
  }) {
    if (entries.isEmpty) return;
    _writeTimer.start();
    try {
      _index.publishVectors(entries, cuda: cuda);
      _revision++;
    } finally {
      _writeTimer.stop();
    }
  }

  Future<void> _embedCudaBatch(
    List<SearchScope> available,
    Map<String, bool> parents,
    List<String> roots,
  ) async {
    final generation = _processorRevision;
    final worker = await _getCuda();
    if (worker == null || _stopScan || generation != _processorRevision) return;
    final pending = <PendingPassage>[];
    final allowed = <ContentFile, bool>{};
    for (final passage in _index.pending(
      roots,
      cuda: true,
      limit: worker.batchSize,
    )) {
      final file = passage.file;
      if (allowed.putIfAbsent(
        file,
        () => _canPublish(file, available, parents),
      )) {
        pending.add(passage);
      } else if (_index.discard(file.path)) {
        _revision++;
      }
    }
    if (pending.isEmpty) return;
    if (pending.length > _cudaLargestBatch) _cudaLargestBatch = pending.length;
    _cudaLastBatch = pending.length;
    final slice = Stopwatch()..start();
    final List<Float32List> vectors;
    _embedTimer.start();
    try {
      final backend = worker.adapter == null ? 'cuda' : 'vulkan';
      var splits = 0;
      vectors = await embedWithRecovery(
        pending.map(_documentPrompt).toList(),
        worker.embed,
        cancelled: () => generation != _processorRevision || _stopScan,
        retry: (size, status) {
          splits++;
          _index.preparationEvent(
            'embedding-$backend-retry-http-$status',
            '',
            'batch',
            size,
            1,
          );
        },
      );
      if (splits > 0)
        _index.preparationEvent(
          'embedding-$backend-recovered',
          '',
          'batch',
          pending.length,
          splits,
        );
    } catch (error) {
      if (generation == _processorRevision && !_stopScan) {
        final reason = switch (error) {
          TimeoutException() => 'batch-timeout',
          EmbeddingHttpError(:final status) => 'batch-http-$status',
          FormatException() => 'batch-invalid-vector',
          SocketException() => 'batch-connection',
          _ => 'batch-worker-failure',
        };
        _cudaFallback(reason, batch: pending.length);
      }
      return;
    } finally {
      _embedTimer.stop();
    }
    if (_cancelled || generation != _processorRevision) return;
    allowed.clear();
    final finished = [
      for (final (i, passage) in pending.indexed)
        if (allowed.putIfAbsent(
          passage.file,
          () => _canPublish(passage.file, available, parents),
        ))
          (passage, vectors[i]),
    ];
    // A changed file remains pending only until the catalog delivers its replacement.
    for (final file in allowed.keys.where((file) => !allowed[file]!)) {
      if (_index.discard(file.path)) _revision++;
    }
    _publish(finished, cuda: true);
    _activeProcessor = worker.adapter ?? 'NVIDIA CUDA';
    if (worker.adapter == null) {
      _cudaPassages += finished.length;
    }
    _gpuPassages += finished.length;
    final delay = _cudaPower.pacing(slice.elapsed);
    _cudaPacingMs += delay.inMilliseconds;
    await Future<void>.delayed(delay);
  }

  Future<ContentResults> _search(
    SearchSpec spec, {
    required bool meaning,
    bool connector = false,
    void Function(ContentResults)? onProgress,
  }) async {
    final query = spec.text.trim();
    final modes = RetrievalOverrides(
      tree: spec.tree,
      decisionMaker: spec.decisionMaker,
      decisionRanking: spec.decisionRanking,
    ).apply(_searchModes);
    final retrieval = <String, Object>{
      'treeRequested': modes.tree,
      'decisionMakerRequested': modes.decisionMaker,
      'decisionMakerState': modes.decisionMaker ? 'not-needed' : 'off',
      'decisionRoute': 'mixed',
      'decisionMs': 0,
      'decisionRankingRequested': modes.decisionRanking,
      'decisionRankingState': modes.decisionRanking == 0
          ? 'off'
          : DecisionRouter.labEnabled
          ? 'not-needed'
          : 'offline-audit-pending',
      'traversal': 'flat',
    };
    final timer = Stopwatch()..start();
    final id = connector ? ++_connectorSearchGeneration : ++_searchGeneration;
    bool cancelled() =>
        _closing ||
        id != (connector ? _connectorSearchGeneration : _searchGeneration);
    final empty = (
      hits: const <ContentHit>[],
      elapsedMs: 0,
      queryEncodingMs: 0,
      lookupMs: 0,
      meaning: false,
      retrieval: Map<String, Object>.unmodifiable(retrieval),
    );
    void announceMeaningPhase(String phase) {
      if (!connector || onProgress == null || cancelled()) return;
      retrieval['meaningPhase'] = phase;
      onProgress((
        hits: const <ContentHit>[],
        elapsedMs: timer.elapsedMilliseconds,
        queryEncodingMs: 0,
        lookupMs: 0,
        meaning: false,
        retrieval: Map<String, Object>.unmodifiable({
          ...retrieval,
          'traversal': 'unavailable',
        }),
      ));
    }

    if (!_enabled ||
        query.isEmpty ||
        !_index.hasDocuments ||
        spec.kind == FileKind.folders) {
      return empty;
    }
    final available = _availableScopes();
    if (available.isEmpty) return empty;
    Float32List? vector;
    Float32List? cpuFallbackVector;
    Future<Float32List?>? visualQuery;
    Future<Float32List?>? soundQuery;
    var cuda = false;
    var queryEncodingMs = 0;
    final extension = spec.extension.trim().toLowerCase();
    final extensionMedia = MediaFormats.kindOf(
      'file${extension.startsWith('.') ? extension : '.$extension'}',
    );
    final searchText =
        meaning &&
        (spec.kind == FileKind.all || spec.kind == FileKind.documents) &&
        extensionMedia == null &&
        (_index.hasVectors() || _useCudaForSearch);
    final searchVisual =
        meaning &&
        _index.hasVisual &&
        const {
          FileKind.all,
          FileKind.documents,
          FileKind.photos,
          FileKind.videos,
        }.contains(spec.kind) &&
        (extension.isEmpty ||
            extension == 'pdf' ||
            extension == '.pdf' ||
            extensionMedia == MediaKind.photo ||
            extensionMedia == MediaKind.video);
    final searchSound =
        meaning &&
        _index.hasSound &&
        const {
          FileKind.all,
          FileKind.audio,
          FileKind.videos,
        }.contains(spec.kind) &&
        (extension.isEmpty ||
            extensionMedia == MediaKind.recording ||
            extensionMedia == MediaKind.video);
    if (meaning &&
        (searchText || searchVisual || searchSound) &&
        utf8.encode(query).length <= 700) {
      _idle?.cancel();
      _queryEncoders++;
      final encoding = Stopwatch()..start();
      try {
        announceMeaningPhase('routing-and-encoding');
        var route = 'mixed';
        if (modes.decisionMaker) {
          final lanes = {
            if (searchText) 'text',
            if (searchVisual) 'visual',
            if (searchSound) 'sound',
          };
          try {
            if (DecisionRouter.labEnabled && lanes.length > 1) {
              await _verifyTextModel();
            }
            if (cancelled()) return empty;
            final decision = await _decision.route(query, _model.path, lanes);
            retrieval['decisionMakerState'] = decision.state;
            retrieval['decisionRoute'] = route = decision.route;
            retrieval['decisionMs'] = decision.elapsedMs;
            if (decision.state == 'cpu' && _processor != 'cpu') {
              retrieval['decisionProcessorNote'] =
                  'Decision Maker has no qualified Windows GPU delegate.';
            }
          } catch (_) {
            retrieval['decisionMakerState'] = 'unavailable';
          }
        }
        if (cancelled()) return empty;
        if (route != 'text') {
          if (searchVisual) {
            visualQuery = _encodeVisualQuery(query, cancelled);
          }
          if (searchSound) {
            soundQuery = _encodeSoundQuery(query, cancelled);
          }
        }
        final prompt = 'task: search result | query: $query';
        if (searchText && _useCudaForSearch) {
          announceMeaningPhase('encoding-text');
          final generation = _processorRevision;
          final worker = await _getCuda();
          if (cancelled()) return empty;
          if (worker != null) {
            try {
              vector = (await worker.embed([prompt])).single;
              cuda = generation == _processorRevision;
              if (!cuda) vector = null;
            } catch (error) {
              if (generation == _processorRevision) {
                _cudaFallback(
                  error is TimeoutException ? 'query-timeout' : 'query-failed',
                );
              }
            }
          }
        }
        if (cancelled()) return empty;
        if (searchText && vector == null && _index.hasVectors()) {
          announceMeaningPhase('encoding-text');
          final engine = await _getEngine();
          if (cancelled()) return empty;
          vector = engine.embed(prompt);
        } else if (cuda && _index.hasCpuOnlyVectors) {
          final engine = await _getEngine();
          if (cancelled()) return empty;
          cpuFallbackVector = engine.embed(prompt);
        }
      } catch (_) {
        _notice = 'Meaning search is unavailable. Showing word matches.';
      } finally {
        if (!cancelled() && searchVisual) {
          visualQuery ??= _encodeVisualQuery(query, cancelled);
        }
        if (!cancelled() && searchSound) {
          soundQuery ??= _encodeSoundQuery(query, cancelled);
        }
        queryEncodingMs = encoding.elapsedMilliseconds;
        unawaited(
          Future.wait([
            if (visualQuery != null) visualQuery,
            if (soundQuery != null) soundQuery,
          ]).whenComplete(() {
            _queryEncoders--;
            if (!_closing) _unloadWhenIdle(afterSearch: true);
          }),
        );
      }
    }
    if (cancelled()) return empty;
    final conditions = <String>[];
    final parameters = <Object?>[];
    void prefix(String input) {
      if (input.isEmpty) return;
      conditions.add('instr(content_path_key(d.path), ?) = 1');
      parameters.add(input.toLowerCase());
    }

    prefix(spec.drive);
    final directory = spec.directory.trim();
    if (directory.isNotEmpty) {
      final normalized = p.windows.normalize(directory);
      prefix(normalized.endsWith(r'\') ? normalized : '$normalized\\');
    }
    final extensions = _contentExtensions
        .where(
          (ext) =>
              (extension.isEmpty || ext == extension || ext == '.$extension') &&
              (spec.kind == FileKind.all ||
                  (spec.kind == FileKind.documents &&
                      ContentSource.extensions.contains(ext)) ||
                  spec.kind.extensions.contains(ext.substring(1))),
        )
        .toList();
    if (extensions.isEmpty) return empty;
    if (extensions.length != _contentExtensions.length) {
      conditions.add(
        "(${extensions.map((_) => 'substr(lower(d.path), ?) = ?').join(' OR ')})",
      );
      for (final ext in extensions) {
        parameters.addAll([-ext.length, ext]);
      }
    }
    if (spec.minimumBytes case final size?) {
      conditions.add('d.size >= ?');
      parameters.add(size);
    }
    if (spec.modifiedSince case final date?) {
      conditions.add('d.modified >= ?');
      parameters.add(date.microsecondsSinceEpoch);
    }
    final parents = <String, bool>{};
    announceMeaningPhase('lookup');
    final lookup = Stopwatch()..start();
    ContentResults page(List<ContentHit> hits) => (
      hits: hits,
      elapsedMs: timer.elapsedMilliseconds,
      queryEncodingMs: queryEncodingMs,
      lookupMs: lookup.elapsedMilliseconds,
      meaning: vector != null || retrieval['mediaEncoded'] == true,
      retrieval: Map<String, Object>.unmodifiable(retrieval),
    );
    final hits = await _index.search(
      query,
      vector,
      conditions.map((condition) => 'AND $condition').join(' '),
      parameters,
      (file) {
        if (parents.length >= 512) parents.clear();
        return _catalog.contains(file.path) &&
            _grant(file.path, available, parents) != null &&
            _fingerprint(file.path) == file;
      },
      cancelled,
      cuda: cuda,
      cpuFallbackVector: cpuFallbackVector,
      pendingVisual: visualQuery?.then((value) {
        if (value != null) retrieval['mediaEncoded'] = true;
        return value;
      }),
      pendingSound: soundQuery?.then((value) {
        if (value != null) retrieval['mediaEncoded'] = true;
        return value;
      }),
      tree: modes.tree,
      improveRelevance: meaning || connector,
      onTraversal: (value) => retrieval['traversal'] = value,
      onLaneWait: announceMeaningPhase,
      onDiagnostics: retrieval.addAll,
      tracePage: spec.tracePage,
      rerank: meaning && modes.decisionRanking > 0 && DecisionRouter.labEnabled
          ? (shortlist) async {
              final budget =
                  (spec.meaningBudget ?? const Duration(seconds: 3)) -
                  (spec.meaningBudget == null ? Duration.zero : timer.elapsed);
              if (budget <= Duration.zero || cancelled()) return null;
              try {
                await _verifyTextModel();
              } catch (_) {
                retrieval['decisionRankingState'] = 'unavailable';
                return null;
              }
              if (cancelled()) return null;
              final remaining = spec.meaningBudget == null
                  ? budget
                  : spec.meaningBudget! - timer.elapsed;
              final selected = shortlist.take(modes.decisionRanking).toList();
              final result = await _decision.rank(
                query,
                _model.path,
                [for (final hit in selected) hit.text],
                remaining < const Duration(seconds: 3)
                    ? remaining
                    : const Duration(seconds: 3),
              );
              retrieval['decisionRankingState'] = result.state;
              retrieval['decisionRankingMs'] = result.elapsedMs;
              retrieval['decisionRankingScored'] = result.scores?.length ?? 0;
              return result.scores;
            }
          : null,
      onProgress: onProgress == null
          ? null
          : (hits) {
              if (hits.isNotEmpty) {
                retrieval.putIfAbsent(
                  'firstContentEvidenceMs',
                  () => timer.elapsedMilliseconds,
                );
              }
              onProgress(page(hits));
            },
    );
    if (connector && meaning) retrieval['meaningPhase'] = 'complete';
    return page(hits);
  }

  Future<Float32List?> _encodeVisualQuery(
    String query,
    bool Function() cancelled,
  ) async {
    try {
      final vision = await _getVision();
      if (!cancelled())
        return await vision?.embedText(QueryRelevance(query).visualPrompt);
    } catch (_) {
      _notice = 'Photo and video meaning search could not finish.';
    }
    return null;
  }

  Future<Float32List?> _encodeSoundQuery(
    String query,
    bool Function() cancelled,
  ) async {
    try {
      final audio = await _getAudio();
      if (!cancelled()) return await audio?.embedText(query);
    } catch (_) {
      _notice = 'Sound meaning search could not finish.';
    }
    return null;
  }
}
