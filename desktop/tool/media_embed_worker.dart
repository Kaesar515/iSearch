import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:intelligent_local_search/embedding_engine.dart';
import 'package:intelligent_local_search/media_embedding_protocol.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 4 ||
      !const {'cpu', 'gpu', 'audio'}.contains(arguments[3])) {
    exitCode = 2;
    return;
  }
  final reader = MediaFrameReader(stdin);
  final audio = arguments[3] == 'audio';
  EmbeddingEngine? engine;
  try {
    engine = EmbeddingEngine.open(
      arguments[0],
      arguments[1],
      arguments[2],
      vision: !audio,
      audio: audio,
      gpu: arguments[3] == 'gpu',
    );
    await _respond(mediaReadyKind);
    while (true) {
      final request = await reader.read(
        (kind) => switch (kind) {
          mediaTextKind => mediaTextLimit,
          mediaImageKind when !audio => mediaImageLimit,
          mediaAudioKind when audio => mediaAudioLimit,
          _ => -1,
        },
      );
      if (request == null) break;
      final (kind, payload) = request;
      Uint8List? bytes;
      try {
        final vector = switch (kind) {
          mediaTextKind => engine.embed(utf8.decode(payload)),
          mediaAudioKind => engine.embedAudio(_wave(payload)),
          _ => engine.embedImage(_validatedImage(payload)),
        };
        bytes = vector.buffer.asUint8List();
      } on FormatException {
        // The parent receives a fixed status and no user content or file paths.
      } on StateError {
        // An input rejection can be recovered without reloading the model.
      }
      await _respond(bytes == null ? mediaErrorKind : mediaVectorKind, bytes);
    }
  } on Object {
    exitCode = 1;
  } finally {
    engine?.close();
    await reader.close();
  }
}

Future<void> _respond(int kind, [Uint8List? payload]) async {
  stdout.add(mediaHeader(kind, payload?.length ?? 0));
  if (payload != null) stdout.add(payload);
  await stdout.flush();
}

Uint8List _wave(Uint8List pcm) {
  if (pcm.isEmpty || pcm.length.isOdd) {
    throw const FormatException('Invalid sound embedding samples.');
  }
  final wave = Uint8List(44 + pcm.length);
  ByteData.sublistView(wave)
    ..setUint32(0, 0x52494646) // RIFF
    ..setUint32(4, wave.length - 8, Endian.little)
    ..setUint32(8, 0x57415645) // WAVE
    ..setUint32(12, 0x666d7420) // fmt
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little) // PCM
    ..setUint16(22, 1, Endian.little) // mono
    ..setUint32(24, mediaAudioSampleRate, Endian.little)
    ..setUint32(28, mediaAudioSampleRate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(36, 0x64617461) // data
    ..setUint32(40, pcm.length, Endian.little);
  wave.setRange(44, wave.length, pcm);
  return wave;
}

Uint8List _validatedImage(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final (width, height) = _dimensions(data);
  if (width <= 0 ||
      height <= 0 ||
      width > 4096 ||
      height > 4096 ||
      width * height > 12000000) {
    throw const FormatException(
      'Visual input dimensions exceed the decoder limit.',
    );
  }
  return bytes;
}

(int, int) _dimensions(ByteData data) {
  final length = data.lengthInBytes;
  if (length >= 24 &&
      data.getUint32(0) == 0x89504e47 &&
      data.getUint32(4) == 0x0d0a1a0a &&
      data.getUint32(8) == 13 &&
      data.getUint32(12) == 0x49484452) {
    return (data.getUint32(16), data.getUint32(20));
  }
  if (length >= 4 && data.getUint16(0) == 0xffd8) {
    var offset = 2;
    while (offset + 4 <= length && data.getUint8(offset++) == 0xff) {
      while (offset < length && data.getUint8(offset) == 0xff) {
        offset++;
      }
      if (offset + 3 > length) break;
      final marker = data.getUint8(offset++);
      final size = data.getUint16(offset);
      if (size < 2 ||
          offset + size > length ||
          marker >= 0xd9 && marker <= 0xda) {
        break;
      }
      if (const {0xc0, 0xc1, 0xc2}.contains(marker) && size >= 8) {
        return (data.getUint16(offset + 5), data.getUint16(offset + 3));
      }
      offset += size;
    }
  }
  throw const FormatException('Expected an encoded JPEG or PNG image.');
}
