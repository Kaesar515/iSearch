import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

typedef _Open =
    Int32 Function(
      Pointer<Pointer<Void>>,
      Pointer<Utf16>,
      Pointer<Utf16>,
      Uint32,
    );
typedef _Create =
    Int32 Function(
      Pointer<Void>,
      Pointer<Pointer<Void>>,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint8>,
      Uint32,
      Uint32,
    );
typedef _BufferOperation =
    Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Uint32);

final _bcrypt = DynamicLibrary.open('bcrypt.dll');

/// Hashes every byte of the file using a bounded buffer.
Future<Digest> fileSha256(File file) async {
  if (Platform.isWindows) {
    try {
      return await _windowsSha256(file);
    } on ArgumentError {
      // The bundled Dart implementation covers unavailable native bindings.
    } on StateError {
      // A provider error still requires the same full-file integrity check.
    }
  }
  return sha256.bind(file.openRead()).first;
}

Future<Digest> _windowsSha256(File file) async {
  final open = _bcrypt
      .lookupFunction<
        _Open,
        int Function(
          Pointer<Pointer<Void>>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          int,
        )
      >('BCryptOpenAlgorithmProvider');
  final create = _bcrypt
      .lookupFunction<
        _Create,
        int Function(
          Pointer<Void>,
          Pointer<Pointer<Void>>,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          int,
        )
      >('BCryptCreateHash');
  final update = _bcrypt
      .lookupFunction<
        _BufferOperation,
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)
      >('BCryptHashData');
  final finish = _bcrypt
      .lookupFunction<
        _BufferOperation,
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)
      >('BCryptFinishHash');
  final destroy = _bcrypt
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('BCryptDestroyHash');
  final close = _bcrypt
      .lookupFunction<
        Int32 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('BCryptCloseAlgorithmProvider');

  void check(int status) {
    if (status != 0) throw StateError('Windows SHA-256 failed ($status).');
  }

  final arena = Arena();
  final algorithm = arena<Pointer<Void>>();
  final hash = arena<Pointer<Void>>();
  RandomAccessFile? source;
  try {
    check(
      open(algorithm, 'SHA256'.toNativeUtf16(allocator: arena), nullptr, 0),
    );
    check(create(algorithm.value, hash, nullptr, 0, nullptr, 0, 0));
    final block = arena<Uint8>(1024 * 1024);
    final bytes = block.asTypedList(1024 * 1024);
    source = await file.open();
    while (true) {
      final count = await source.readInto(bytes);
      if (count == 0) break;
      check(update(hash.value, block, count, 0));
    }
    final digest = arena<Uint8>(32);
    check(finish(hash.value, digest, 32, 0));
    return Digest(digest.asTypedList(32).toList(growable: false));
  } finally {
    if (hash.value != nullptr) destroy(hash.value);
    if (algorithm.value != nullptr) close(algorithm.value, 0);
    arena.releaseAll();
    await source?.close();
  }
}
