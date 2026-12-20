import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'media_embedding_protocol.dart';
import 'windows_files.dart';

typedef _Handle = Pointer<Void>;
typedef _ReadPdfBlock =
    Int32 Function(Pointer<Void>, Uint32, Pointer<Uint8>, Uint32);
typedef PdfPage = ({
  int number,
  String text,
  int? nextCharacter,
  Uint8List? image,
  String? issue,
});

final class _PdfAccess extends Struct {
  @Uint32()
  external int length;
  external Pointer<NativeFunction<_ReadPdfBlock>> read;
  external Pointer<Void> parameter;
}

final class PdfSource {
  PdfSource(String library) : _dll = DynamicLibrary.open(library) {
    _dll.lookupFunction<Void Function(), void Function()>('FPDF_InitLibrary')();
  }

  final DynamicLibrary _dll;
  late final _open = _dll
      .lookupFunction<
        _Handle Function(Pointer<_PdfAccess>, Pointer<Utf8>),
        _Handle Function(Pointer<_PdfAccess>, Pointer<Utf8>)
      >('FPDF_LoadCustomDocument');
  late final _pageCount = _count('FPDF_GetPageCount');
  late final _error = _dll.lookupFunction<Uint32 Function(), int Function()>(
    'FPDF_GetLastError',
  );
  late final _load = _dll
      .lookupFunction<
        _Handle Function(_Handle, Int32),
        _Handle Function(_Handle, int)
      >('FPDF_LoadPage');
  late final _textPage = _dll
      .lookupFunction<_Handle Function(_Handle), _Handle Function(_Handle)>(
        'FPDFText_LoadPage',
      );
  late final _characters = _count('FPDFText_CountChars');
  late final _getText = _dll
      .lookupFunction<
        Int32 Function(_Handle, Int32, Int32, Pointer<Uint16>),
        int Function(_Handle, int, int, Pointer<Uint16>)
      >('FPDFText_GetText');
  late final _width = _dimension('FPDF_GetPageWidth');
  late final _height = _dimension('FPDF_GetPageHeight');
  late final _bitmap = _dll
      .lookupFunction<
        _Handle Function(Int32, Int32, Int32),
        _Handle Function(int, int, int)
      >('FPDFBitmap_Create');
  late final _fill = _dll
      .lookupFunction<
        Int32 Function(_Handle, Int32, Int32, Int32, Int32, Uint32),
        int Function(_Handle, int, int, int, int, int)
      >('FPDFBitmap_FillRect');
  late final _render = _dll
      .lookupFunction<
        Void Function(
          _Handle,
          _Handle,
          Int32,
          Int32,
          Int32,
          Int32,
          Int32,
          Int32,
        ),
        void Function(_Handle, _Handle, int, int, int, int, int, int)
      >('FPDF_RenderPageBitmap');
  late final _buffer = _dll
      .lookupFunction<
        Pointer<Uint8> Function(_Handle),
        Pointer<Uint8> Function(_Handle)
      >('FPDFBitmap_GetBuffer');
  late final _stride = _count('FPDFBitmap_GetStride');
  late final _closeText = _dispose('FPDFText_ClosePage');
  late final _closePage = _dispose('FPDF_ClosePage');
  late final _closeDocument = _dispose('FPDF_CloseDocument');
  late final _closeBitmap = _dispose('FPDFBitmap_Destroy');
  static final _indexable = RegExp(r'[\p{L}\p{N}]', unicode: true);

  PdfDocument open(WindowsContentFile file) {
    // FPDF_FILEACCESS uses 32-bit unsigned long offsets on Windows.
    if (file.length > 0xffffffff)
      throw const FormatException('pdf-address-range');
    final read = NativeCallable<_ReadPdfBlock>.isolateLocal(
      (Pointer<Void> _, int offset, Pointer<Uint8> buffer, int length) =>
          file.readAt(offset, buffer, length) ? 1 : 0,
      exceptionalReturn: 0,
    );
    try {
      final (document, error) = using((arena) {
        final access = arena<_PdfAccess>();
        access.ref
          ..length = file.length
          ..read = read.nativeFunction
          ..parameter = nullptr;
        final opened = _open(access, nullptr);
        return (opened, opened == nullptr ? _error() : 0);
      });
      if (document == nullptr) {
        throw FormatException(switch (error) {
          2 => 'pdf-read-failed',
          3 => 'pdf-invalid',
          4 => 'pdf-password-required',
          5 => 'pdf-security-unsupported',
          _ => _hasHeader(file) ? 'pdf-open-failed' : 'pdf-invalid',
        });
      }
      return PdfDocument._(this, document, read, file);
    } catch (_) {
      read.close();
      rethrow;
    }
  }

  bool _hasHeader(WindowsContentFile file) => using((arena) {
    final size = math.min(file.length, 1024);
    if (size < 5) return false;
    final buffer = arena<Uint8>(size);
    return file.readAt(0, buffer, size) &&
        String.fromCharCodes(buffer.asTypedList(size)).contains('%PDF-');
  });

  PdfPage page(
    _Handle document,
    int number,
    int startCharacter,
    bool renderEmpty,
  ) {
    final page = _load(document, number - 1);
    if (page == nullptr) {
      return (
        number: number,
        text: '',
        nextCharacter: null,
        image: null,
        issue: 'pdf-page-unreadable',
      );
    }
    try {
      final (text, next, issue) = _extract(page, startCharacter);
      if (_indexable.hasMatch(text) || next != null || startCharacter != 0) {
        return (
          number: number,
          text: text,
          nextCharacter: next,
          image: null,
          issue: issue,
        );
      }
      if (!renderEmpty) {
        return (
          number: number,
          text: '',
          nextCharacter: null,
          image: null,
          issue: issue ?? 'pdf-page-no-text',
        );
      }
      var image = _image(page, 1800);
      if (image != null && image.length > mediaImageLimit) {
        image = _image(page, 1024);
      }
      return (
        number: number,
        text: '',
        nextCharacter: null,
        image: image,
        issue: image == null ? 'pdf-page-render-failed' : issue,
      );
    } finally {
      _closePage(page);
    }
  }

  (String, int?, String?) _extract(_Handle page, int start) {
    final text = _textPage(page);
    if (text == nullptr) return ('', null, 'pdf-page-text-unreadable');
    try {
      final count = _characters(text);
      if (count < 0 || count < start)
        return ('', null, 'pdf-page-text-unreadable');
      if (count == start) return ('', null, null);
      const maxCharacters = 16000;
      const overlap = 256;
      final length = math.min(count - start, maxCharacters);
      return using((arena) {
        final buffer = arena<Uint16>(length * 2 + 1);
        final used = _getText(text, start, length, buffer);
        if (used < 1 || used > length * 2 + 1) {
          return ('', null, 'pdf-page-text-unreadable');
        }
        return (
          String.fromCharCodes(buffer.asTypedList(used - 1)),
          // Retain words and short phrases that straddle two text slices.
          start + length < count ? start + length - overlap : null,
          null,
        );
      });
    } finally {
      _closeText(text);
    }
  }

  Uint8List? _image(_Handle page, int longestSide) {
    final width = _width(page), height = _height(page);
    if (!width.isFinite || !height.isFinite || width <= 0 || height <= 0) {
      return null;
    }
    final scale = longestSide / math.max(width, height);
    final w = math.max(1, (width * scale).round());
    final h = math.max(1, (height * scale).round());
    final bitmap = _bitmap(w, h, 0);
    if (bitmap == nullptr) return null;
    try {
      _fill(bitmap, 0, 0, w, h, 0xffffffff);
      _render(bitmap, page, 0, 0, w, h, 0, 1); // Include annotations.
      final stride = _stride(bitmap);
      final buffer = _buffer(bitmap);
      if (stride < w * 4 || buffer == nullptr) return null;
      return _encodePng(buffer.asTypedList(h * stride), stride, w, h);
    } finally {
      _closeBitmap(bitmap);
    }
  }

  static Uint8List _encodePng(
    Uint8List bgra,
    int stride,
    int width,
    int height,
  ) {
    final rowBytes = width * 3 + 1;
    final pixels = Uint8List(height * rowBytes);
    for (var y = 0; y < height; y++) {
      var source = y * stride;
      var target = y * rowBytes + 1;
      for (var x = 0; x < width; x++) {
        pixels[target++] = bgra[source + 2];
        pixels[target++] = bgra[source + 1];
        pixels[target++] = bgra[source];
        source += 4;
      }
    }
    final info = ByteData(13)
      ..setUint32(0, width)
      ..setUint32(4, height)
      ..setUint8(8, 8)
      ..setUint8(9, 2);
    final result = BytesBuilder(copy: false)
      ..add(const [137, 80, 78, 71, 13, 10, 26, 10]);
    void chunk(int tag, List<int> data) {
      final header = ByteData(8)
        ..setUint32(0, data.length)
        ..setUint32(4, tag);
      final bytes = header.buffer.asUint8List();
      var crc = 0xffffffff;
      for (var i = 4; i < bytes.length; i++) {
        crc = _crc[(crc ^ bytes[i]) & 255] ^ (crc >> 8);
      }
      for (final byte in data) {
        crc = _crc[(crc ^ byte) & 255] ^ (crc >> 8);
      }
      final checksum = ByteData(4)..setUint32(0, crc ^ 0xffffffff);
      result
        ..add(bytes)
        ..add(data)
        ..add(checksum.buffer.asUint8List());
    }

    chunk(0x49484452, info.buffer.asUint8List()); // IHDR
    chunk(0x49444154, ZLibEncoder(level: 3).convert(pixels)); // IDAT
    chunk(0x49454e44, const []); // IEND
    return result.takeBytes();
  }

  static final _crc = List<int>.generate(256, (index) {
    var value = index;
    for (var bit = 0; bit < 8; bit++) {
      value = (value >> 1) ^ (value.isOdd ? 0xedb88320 : 0);
    }
    return value;
  });

  int Function(_Handle) _count(String symbol) => _dll
      .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(symbol);
  double Function(_Handle) _dimension(String symbol) =>
      _dll.lookupFunction<Double Function(_Handle), double Function(_Handle)>(
        symbol,
      );
  void Function(_Handle) _dispose(String symbol) => _dll
      .lookupFunction<Void Function(_Handle), void Function(_Handle)>(symbol);

  void close() => _dll.lookupFunction<Void Function(), void Function()>(
    'FPDF_DestroyLibrary',
  )();
}

final class PdfDocument {
  PdfDocument._(this._source, this._handle, this._read, this._file);

  final PdfSource _source;
  final _Handle _handle;
  final NativeCallable<_ReadPdfBlock> _read;
  final WindowsContentFile _file;

  Uint8List? preview(int number) {
    if (number < 1 || number > pageCount) return null;
    final page = _source._load(_handle, number - 1);
    if (page == nullptr) return null;
    try {
      return _source._image(page, 1400);
    } finally {
      _source._closePage(page);
    }
  }

  int get pageCount => _source._pageCount(_handle);

  PdfPage page(
    int number, {
    required int startCharacter,
    required bool renderEmpty,
  }) => _source.page(_handle, number, startCharacter, renderEmpty);

  void close() {
    _source._closeDocument(_handle);
    _read.close();
    _file.close();
  }
}
