import 'dart:async';
import 'dart:typed_data';

const mediaTextKind = 1;
const mediaImageKind = 2;
const mediaReadyKind = 3;
const mediaVectorKind = 4;
const mediaErrorKind = 5;
const mediaAudioKind = 6;
const mediaTextLimit = 4096;
const mediaImageLimit = 4 * 1024 * 1024;
const mediaAudioSampleRate = 16000;
const mediaAudioLimit = 10 * mediaAudioSampleRate * 2;
const mediaVectorLength = 768;
const mediaVectorBytes = mediaVectorLength * 4;

typedef MediaFrame = (int kind, Uint8List payload);

Uint8List mediaHeader(int kind, int length) =>
    (ByteData(5)
          ..setUint8(0, kind)
          ..setUint32(1, length, Endian.little))
        .buffer
        .asUint8List();

/// A length limit is checked before allocating any frame payload.
final class MediaFrameReader {
  MediaFrameReader(Stream<List<int>> stream) : _stream = StreamIterator(stream);

  final StreamIterator<List<int>> _stream;
  List<int> _chunk = const [];
  int _position = 0;

  Future<MediaFrame?> read(int Function(int) limitForKind) async {
    final header = await _readBytes(5, allowEof: true);
    if (header == null) return null;
    final data = ByteData.sublistView(header);
    final kind = data.getUint8(0);
    final length = data.getUint32(1, Endian.little);
    if (length > limitForKind(kind)) {
      throw const FormatException('Invalid media embedding frame.');
    }
    return (kind, (await _readBytes(length))!);
  }

  Future<Uint8List?> _readBytes(int length, {bool allowEof = false}) async {
    final bytes = Uint8List(length);
    var written = 0;
    while (written < length) {
      if (_position == _chunk.length) {
        if (!await _stream.moveNext()) {
          if (allowEof && written == 0) return null;
          throw const FormatException('Truncated media embedding frame.');
        }
        _chunk = _stream.current;
        _position = 0;
        if (_chunk.isEmpty) continue;
      }
      final remaining = _chunk.length - _position;
      final amount = remaining < length - written
          ? remaining
          : length - written;
      bytes.setRange(written, written + amount, _chunk, _position);
      written += amount;
      _position += amount;
    }
    return bytes;
  }

  Future<void> close() => _stream.cancel();
}
