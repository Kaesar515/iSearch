import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// The status-returning LiteRT-LM 0.20.0 C ABI. An engine belongs to one worker.
typedef _Handle = Pointer<Void>;
typedef _Slot = Pointer<_Handle>;

final class _Bindings {
  _Bindings(this.library);

  final DynamicLibrary library;

  late final settingsCreate = library
      .lookupFunction<
        Int32 Function(
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          _Slot,
        ),
        int Function(
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          Pointer<Utf8>,
          _Slot,
        )
      >('litert_lm_embedding_engine_settings_create');
  late final settingsDelete = _release(
    'litert_lm_embedding_engine_settings_delete',
  );
  late final cacheDirectory = library
      .lookupFunction<
        Int32 Function(_Handle, Pointer<Utf8>),
        int Function(_Handle, Pointer<Utf8>)
      >('litert_lm_embedding_engine_settings_set_cache_dir');
  late final engineCreate = library
      .lookupFunction<
        Int32 Function(_Handle, _Slot),
        int Function(_Handle, _Slot)
      >('litert_lm_embedding_engine_create');
  late final engineDelete = _release('litert_lm_embedding_engine_delete');
  late final optionsCreate = library
      .lookupFunction<Int32 Function(_Slot), int Function(_Slot)>(
        'litert_lm_embedding_options_create',
      );
  late final optionsDelete = _release('litert_lm_embedding_options_delete');
  late final overflow = library
      .lookupFunction<
        Int32 Function(_Handle, Int32),
        int Function(_Handle, int)
      >('litert_lm_embedding_options_set_input_overflow_strategy');
  late final inputCreate = library
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>, Size, _Slot),
        int Function(int, Pointer<Uint8>, int, _Slot)
      >('litert_lm_input_data_create');
  late final inputDelete = _release('litert_lm_input_data_delete');
  late final compute = library
      .lookupFunction<
        Int32 Function(_Handle, _Slot, Size, _Handle, _Slot),
        int Function(_Handle, _Slot, int, _Handle, _Slot)
      >('litert_lm_embedding_engine_compute_embedding');
  late final responseSize = library
      .lookupFunction<
        Int32 Function(_Handle, Pointer<Size>),
        int Function(_Handle, Pointer<Size>)
      >('litert_lm_embedding_response_get_size');
  late final responseValues = library
      .lookupFunction<
        Int32 Function(_Handle, Pointer<Pointer<Float>>),
        int Function(_Handle, Pointer<Pointer<Float>>)
      >('litert_lm_embedding_response_get_values');
  late final responseDelete = _release('litert_lm_embedding_response_delete');
  late final error = library
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'litert_lm_get_last_error_message',
      );

  void Function(_Handle) _release(String symbol) => library
      .lookupFunction<Void Function(_Handle), void Function(_Handle)>(symbol);

  void require(int status, String operation) {
    if (status == 0) return;
    final detail = error();
    throw StateError(
      '$operation failed ($status)${detail == nullptr ? '' : ': ${detail.toDartString()}'}',
    );
  }
}

final class EmbeddingEngine {
  EmbeddingEngine._(this._api, this._engine);

  final _Bindings _api;
  _Handle _engine;

  static EmbeddingEngine open(
    String library,
    String model,
    String cache, {
    bool gpu = false,
    bool vision = false,
    bool audio = false,
  }) {
    final api = _Bindings(DynamicLibrary.open(library));
    return using((arena) {
      final settings = arena<_Handle>();
      final backend = (gpu ? 'gpu' : 'cpu').toNativeUtf8(allocator: arena);
      api.require(
        api.settingsCreate(
          model.toNativeUtf8(allocator: arena),
          backend,
          vision ? backend : nullptr,
          audio ? backend : nullptr,
          settings,
        ),
        'Open embedding model settings',
      );
      try {
        api.require(
          api.cacheDirectory(
            settings.value,
            cache.toNativeUtf8(allocator: arena),
          ),
          'Set compiled model cache directory',
        );
        final handle = arena<_Handle>();
        api.require(
          api.engineCreate(settings.value, handle),
          'Create embedding engine',
        );
        return EmbeddingEngine._(api, handle.value);
      } finally {
        api.settingsDelete(settings.value);
      }
    });
  }

  // Input kinds in the pinned LiteRT-LM 0.20.0 C ABI.
  Float32List embed(String text) => _embed(0, utf8.encode(text));

  Float32List embedImage(Uint8List encoded) => _embed(1, encoded);

  Float32List embedAudio(Uint8List wave) => _embed(3, wave);

  Float32List _embed(int kind, List<int> bytes) {
    if (_engine == nullptr) throw StateError('The embedding engine is closed.');
    return using((arena) {
      final input = arena<_Handle>();
      final data = arena<Uint8>(bytes.length);
      data.asTypedList(bytes.length).setAll(0, bytes);
      _api.require(
        _api.inputCreate(kind, data, bytes.length, input),
        'Create embedding input',
      );
      try {
        final options = arena<_Handle>();
        _api.require(_api.optionsCreate(options), 'Create embedding options');
        try {
          // The pinned ABI uses overflow strategy 2 to reject oversized input.
          _api.require(
            _api.overflow(options.value, 2),
            'Set the input overflow policy',
          );
          final response = arena<_Handle>();
          _api.require(
            _api.compute(_engine, input, 1, options.value, response),
            'Generate embedding',
          );
          try {
            final size = arena<Size>();
            final values = arena<Pointer<Float>>();
            _api.require(
              _api.responseSize(response.value, size),
              'Read embedding size',
            );
            _api.require(
              _api.responseValues(response.value, values),
              'Read embedding components',
            );
            if (size.value != 768 || values.value == nullptr) {
              throw StateError('Expected a 768-dimensional float32 embedding.');
            }
            final copy = Float32List.fromList(
              values.value.asTypedList(size.value),
            );
            final normSquared = copy.fold<double>(
              0,
              (sum, component) => sum + component * component,
            );
            if (!normSquared.isFinite || (normSquared - 1).abs() > 0.002) {
              throw StateError(
                'Embedding normalization failed (squared norm $normSquared).',
              );
            }
            return copy;
          } finally {
            _api.responseDelete(response.value);
          }
        } finally {
          _api.optionsDelete(options.value);
        }
      } finally {
        _api.inputDelete(input.value);
      }
    });
  }

  void close() {
    if (_engine == nullptr) return;
    _api.engineDelete(_engine);
    _engine = nullptr;
  }
}
