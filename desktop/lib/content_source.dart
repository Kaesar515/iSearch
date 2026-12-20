import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'pdf_source.dart';
import 'windows_files.dart';

typedef ContentPassage = ({int first, int last, String text});
typedef DocumentCursor = ({int offset, int section, bool skipLf});
typedef ContentRead = ({
  bool opened,
  List<ContentPassage> passages,
  Map<String, int> outcomes,
  Map<String, int> issuePositions,
  DocumentCursor? next,
});
typedef _Open = ({
  String path,
  bool hidden,
  DocumentCursor? cursor,
  SendPort reply,
});
typedef _PdfRead = ({int page, int offset, bool render, SendPort reply});

enum _TextEncoding { utf8, little, big }

/// The worker holds at most one checked source handle and renders one page at a time.
final class ContentExtractor {
  ContentExtractor._(this._inbox, this._isolate);

  final SendPort _inbox;
  final Isolate _isolate;

  static Future<ContentExtractor> start(String pdfLibrary) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(_serve, (pdfLibrary, ready.sendPort));
    try {
      final inbox = await ready.first.timeout(const Duration(seconds: 10));
      return ContentExtractor._(inbox as SendPort, isolate);
    } catch (_) {
      isolate.kill();
      rethrow;
    } finally {
      ready.close();
    }
  }

  Future<Object?> _request(
    Object Function(SendPort) message, {
    int timeout = 30,
  }) async {
    final response = ReceivePort();
    _inbox.send(message(response.sendPort));
    try {
      return await response.first.timeout(Duration(seconds: timeout));
    } finally {
      response.close();
    }
  }

  Future<(int, Uint8List?)?> previewPdf(
    String path,
    bool hidden,
    int page,
  ) async =>
      await _request((reply) => (path, hidden, page, reply))
          as (int, Uint8List?)?;

  Future<ContentRead> read(
    String path,
    bool includeHidden, {
    required bool Function() cancelled,
    DocumentCursor? cursor,
    bool Function(int page)? hasImage,
    Future<void> Function(int page, Uint8List image)? onImage,
  }) async {
    final reply = await _request(
      (port) =>
          (path: path, hidden: includeHidden, cursor: cursor, reply: port),
    );
    if (reply is ContentRead) return reply;
    final pages = reply as int;
    final passages = <ContentPassage>[];
    final outcomes = <String, int>{};
    final issuePositions = <String, int>{};
    void record(String reason) =>
        outcomes.update(reason, (total) => total + 1, ifAbsent: () => 1);
    // Bound a document job independently of the size of its source file.
    const sliceBudget = 12;
    var position = cursor ?? (offset: 0, section: 1, skipLf: false);
    try {
      if (pages <= 0) {
        record('pdf-no-pages');
        issuePositions['pdf-no-pages'] = 1;
      }
      for (
        var slice = 0;
        slice < sliceBudget && position.section <= pages && !cancelled();
        slice++
      ) {
        final index = position.section;
        final cachedImage = hasImage?.call(index) ?? false;
        final page =
            await _request(
                  (port) => (
                    page: index,
                    offset: position.offset,
                    render: onImage != null && !cachedImage,
                    reply: port,
                  ),
                )
                as PdfPage;
        if (page.issue case final issue?
            when !cachedImage || issue != 'pdf-page-no-text') {
          record(issue);
          issuePositions.putIfAbsent(issue, () => index);
        }
        position = switch (page.nextCharacter) {
          final next? => (offset: next, section: index, skipLf: false),
          null => (offset: 0, section: index + 1, skipLf: false),
        };
        if (page.image case final image?) {
          if (!cancelled()) await onImage!(page.number, image);
          continue;
        }
        if (page.text.isEmpty) continue;
        passages.addAll(
          ContentSource._split(
            const LineSplitter()
                .convert(page.text)
                .map((text) => (page.number, text)),
          ),
        );
        if (passages.length >= ContentSource.maxPassages) break;
      }
      if (passages.isNotEmpty) record('pdf-text-extracted');
      return (
        opened: true,
        passages: passages,
        outcomes: outcomes,
        issuePositions: issuePositions,
        next: position.section <= pages ? position : null,
      );
    } finally {
      await _request((port) => (0, port), timeout: 2);
    }
  }

  Future<void> close() async {
    try {
      await _request((port) => port, timeout: 2);
    } on TimeoutException {
      _isolate.kill(priority: Isolate.beforeNextEvent);
    }
  }

  static void _serve((String, SendPort) startup) {
    final windows = WindowsFiles();
    PdfSource? pdf;
    PdfDocument? document;
    final inbox = ReceivePort();
    inbox.listen((request) async {
      if (request is SendPort) {
        document?.close();
        pdf?.close();
        request.send(null);
        inbox.close();
        return;
      }
      if (request case (final int page, final SendPort reply)) {
        if (page == 0) {
          document?.close();
          document = null;
          reply.send(null);
        }
        return;
      }
      // Serialize PDFium work here, without replacing the indexing document.
      if (request case (
        final String path,
        final bool hidden,
        final int page,
        final SendPort reply,
      )) {
        WindowsContentFile? input;
        PdfDocument? preview;
        try {
          input = windows.openContent(path, includeHidden: hidden);
          if (input == null) {
            reply.send(null);
            return;
          }
          final source = pdf ??= PdfSource(startup.$1);
          preview = source.open(input);
          input = null;
          reply.send((preview.pageCount, preview.preview(page)));
        } catch (_) {
          reply.send(null);
        } finally {
          preview?.close();
          input?.close();
        }
        return;
      }
      if (request is _PdfRead) {
        try {
          request.reply.send(
            document!.page(
              request.page,
              startCharacter: request.offset,
              renderEmpty: request.render,
            ),
          );
        } catch (_) {
          final PdfPage failure = (
            number: request.page,
            text: '',
            nextCharacter: null,
            image: null,
            issue: 'pdf-page-failed',
          );
          request.reply.send(failure);
        }
        return;
      }
      final args = request as _Open;
      WindowsContentFile? file;
      try {
        document?.close();
        document = null;
        file = windows.openContent(args.path, includeHidden: args.hidden);
        if (file == null) {
          args.reply.send(_failure('source-read-denied'));
        } else if (p.windows.extension(args.path).toLowerCase() == '.pdf') {
          final source = pdf ??= PdfSource(startup.$1);
          final opened = document = source.open(file);
          file = null; // The document owns the verified handle.
          args.reply.send(opened.pageCount);
        } else {
          args.reply.send(await ContentSource._readText(file, args.cursor));
        }
      } on FormatException catch (error) {
        final reason = error.message.toString();
        args.reply.send(
          _failure(
            reason.startsWith('pdf-') ? reason : 'text-encoding-invalid',
          ),
        );
      } catch (_) {
        args.reply.send(_failure('source-read-failed'));
      } finally {
        file?.close();
      }
    });
    startup.$2.send(inbox.sendPort);
  }

  static ContentRead _failure(String reason) => (
    opened: false,
    passages: const <ContentPassage>[],
    outcomes: {reason: 1},
    issuePositions: const <String, int>{},
    next: null,
  );
}

abstract final class ContentSource {
  static const extensions = {
    '.txt',
    '.md',
    '.csv',
    '.log',
    '.pdf',
    '.rst',
    '.json',
    '.xml',
    '.yaml',
    '.yml',
    '.ini',
    '.conf',
    '.srt',
    '.vtt',
    '.html',
    '.htm',
    '.py',
    '.js',
    '.ts',
    '.dart',
    '.cpp',
    '.h',
    '.cs',
    '.java',
    '.kt',
  };
  static const maxPassages = 240;
  static const maxPassageBytes = 650;

  static Future<ContentRead> _readText(
    WindowsContentFile file,
    DocumentCursor? saved,
  ) async {
    final (encoding, bom) = _textEncoding(file);
    final start = saved ?? (offset: bom, section: 1, skipLf: false);
    if (start.offset < bom ||
        start.offset > file.length ||
        (encoding != _TextEncoding.utf8 &&
            (start.offset.isOdd || file.length.isOdd))) {
      throw const FormatException('text-encoding-invalid');
    }
    final passages = <ContentPassage>[];
    final lines = <(int, String)>[];
    DocumentCursor? next;
    await for (final (number, line, after) in _boundedLines(
      _decoded(file, start.offset, encoding),
      start,
      encoding,
    )) {
      lines.add((number, line));
      if (lines.length < 32) continue;
      passages.addAll(_split(lines));
      lines.clear();
      if (after.offset < file.length &&
          (passages.length >= maxPassages ||
              after.offset - start.offset >= 1024 * 1024)) {
        next = after;
        break;
      }
    }
    passages.addAll(_split(lines));
    return (
      opened: true,
      passages: passages,
      next: next,
      issuePositions: const <String, int>{},
      outcomes: {
        if (passages.isNotEmpty) 'text-extracted': 1,
        if (passages.isEmpty && saved == null && next == null) 'text-empty': 1,
      },
    );
  }

  static (_TextEncoding, int) _textEncoding(WindowsContentFile file) => using((
    arena,
  ) {
    final size = math.min(3, file.length);
    if (size == 0) return (_TextEncoding.utf8, 0);
    final header = arena<Uint8>(size);
    if (!file.readAt(0, header, size)) throw StateError('File read failed.');
    final bytes = header.asTypedList(size);
    if (size >= 2 && bytes[0] == 0xff && bytes[1] == 0xfe)
      return (_TextEncoding.little, 2);
    if (size >= 2 && bytes[0] == 0xfe && bytes[1] == 0xff)
      return (_TextEncoding.big, 2);
    if (size == 3 && bytes[0] == 0xef && bytes[1] == 0xbb && bytes[2] == 0xbf) {
      return (_TextEncoding.utf8, 3);
    }
    return (_TextEncoding.utf8, 0);
  });

  static Stream<String> _decoded(
    WindowsContentFile file,
    int start,
    _TextEncoding encoding,
  ) async* {
    const capacity = 64 * 1024;
    final buffer = calloc<Uint8>(capacity);
    try {
      Uint8List chunk(int offset) {
        final size = math.min(capacity, file.length - offset);
        if (!file.readAt(offset, buffer, size))
          throw StateError('File read failed.');
        return Uint8List.fromList(buffer.asTypedList(size));
      }

      if (encoding == _TextEncoding.utf8) {
        Stream<List<int>> chunks() async* {
          // A resumed decoder must treat any embedded BOM as ordinary text.
          yield const [0];
          for (var offset = start; offset < file.length; offset += capacity) {
            yield chunk(offset);
          }
        }

        var first = true;
        await for (final decoded in utf8.decoder.bind(chunks())) {
          yield first ? decoded.substring(1) : decoded;
          first = false;
        }
        return;
      }

      final endian = encoding == _TextEncoding.little
          ? Endian.little
          : Endian.big;
      var trailingHigh = '';
      for (var offset = start; offset < file.length; offset += capacity) {
        final bytes = ByteData.sublistView(chunk(offset));
        var text =
            trailingHigh +
            String.fromCharCodes([
              for (var i = 0; i < bytes.lengthInBytes; i += 2)
                bytes.getUint16(i, endian),
            ]);
        trailingHigh = '';
        if (text.isNotEmpty && offset + capacity < file.length) {
          final last = text.codeUnitAt(text.length - 1);
          if (last >= 0xd800 && last <= 0xdbff) {
            trailingHigh = text.substring(text.length - 1);
            text = text.substring(0, text.length - 1);
          }
        }
        yield text;
      }
    } finally {
      calloc.free(buffer);
    }
  }

  static Stream<(int, String, DocumentCursor)> _boundedLines(
    Stream<String> input,
    DocumentCursor start,
    _TextEncoding encoding,
  ) async* {
    final buffer = StringBuffer();
    var line = start.section;
    var offset = start.offset;
    var previousWasCr = start.skipLf;
    DocumentCursor after() =>
        (offset: offset, section: line, skipLf: previousWasCr);
    await for (final chunk in input) {
      for (final unit in chunk.runes) {
        offset += encoding == _TextEncoding.utf8
            ? _utf8Width(unit)
            : (unit <= 0xffff ? 2 : 4);
        if (unit == 10 && previousWasCr) {
          previousWasCr = false;
          continue;
        }
        previousWasCr = unit == 13;
        if (previousWasCr || unit == 10) {
          final number = line++;
          yield (number, buffer.toString(), after());
          buffer.clear();
        } else {
          buffer.writeCharCode(unit);
          if (buffer.length >= 4096) {
            yield (line, buffer.toString(), after());
            buffer.clear();
          }
        }
      }
    }
    if (buffer.isNotEmpty) yield (line, buffer.toString(), after());
  }

  static int _utf8Width(int rune) => rune <= 0x7f
      ? 1
      : rune <= 0x7ff
      ? 2
      : rune <= 0xffff
      ? 3
      : 4;

  static final _spacing = RegExp(r'[\s\x00-\x1f]+');

  static Iterable<ContentPassage> _split(Iterable<(int, String)> lines) sync* {
    final paragraph = <String>[];
    var pendingBytes = 0;
    var first = 1;
    var last = 1;

    ContentPassage flush() {
      final passage = (first: first, last: last, text: paragraph.join(' '));
      paragraph.clear();
      pendingBytes = 0;
      return passage;
    }

    for (final (number, line) in lines) {
      final normal = line.replaceAll(_spacing, ' ').trim();
      if (normal.isEmpty) {
        if (paragraph.isNotEmpty) yield flush();
        continue;
      }
      for (final word in normal.split(' ')) {
        for (final part in _splitLongWord(word)) {
          final bytes = utf8.encode(part).length;
          if (paragraph.isNotEmpty &&
              pendingBytes + bytes + 1 > maxPassageBytes) {
            yield flush();
          }
          if (paragraph.isEmpty) first = number;
          last = number;
          paragraph.add(part);
          pendingBytes += bytes + 1;
        }
      }
    }
    if (paragraph.isNotEmpty) yield flush();
  }

  static Iterable<String> _splitLongWord(String word) sync* {
    if (word.length <= maxPassageBytes ~/ 3) {
      yield word;
      return;
    }
    final buffer = StringBuffer();
    var bytes = 0;
    for (final rune in word.runes) {
      final width = rune <= 0x7f
          ? 1
          : rune <= 0x7ff
          ? 2
          : rune <= 0xffff
          ? 3
          : 4;
      if (bytes + width > maxPassageBytes) {
        yield buffer.toString();
        buffer.clear();
        bytes = 0;
      }
      buffer.writeCharCode(rune);
      bytes += width;
    }
    if (buffer.isNotEmpty) yield buffer.toString();
  }
}
