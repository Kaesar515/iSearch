import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'windows_files.dart';

int _launch(String arguments) => using((arena) {
  final launch = DynamicLibrary.executable()
      .lookupFunction<
        IntPtr Function(Pointer<Utf16>),
        int Function(Pointer<Utf16>)
      >('IlsLaunchNtfsReader');
  return launch(arguments.toNativeUtf16(allocator: arena));
});

String _hex(String text) =>
    text.codeUnits.map((unit) => unit.toRadixString(16).padLeft(4, '0')).join();

typedef JournalCheckpoint = ({int journalId, int cursor, int rootId});

const filenameCoverageExpansion = 'filename-coverage-expanded';
const refreshSubtreeHint = 1;
const securityRefreshHint = 2;
const reparseRefreshHint = 4;
const folderRefreshHints =
    refreshSubtreeHint | securityRefreshHint | reparseRefreshHint;
const _indexReceiveLimit = Duration(minutes: 34, seconds: 15);

bool indexReceiveTimedOut(Duration elapsed, Duration? lastEntryAt) =>
    elapsed >= _indexReceiveLimit ||
    (lastEntryAt == null
        ? elapsed >= const Duration(seconds: 250)
        : elapsed - lastEntryAt >= const Duration(seconds: 90));

final class IndexReadTimeout implements Exception {
  const IndexReadTimeout();
}

final class IndexReaderFailure implements Exception {
  const IndexReaderFailure(
    this.stage,
    this.reason, {
    this.windowsError,
    this.canRetry = false,
  });

  final String stage;
  final String reason;
  final int? windowsError;
  final bool canRetry;
}

String? saveDiagnosticsPath() => using((arena) {
  final choose = DynamicLibrary.executable()
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Uint32),
        int Function(Pointer<Utf16>, int)
      >('IlsSaveDiagnostics');
  final path = arena<Uint16>(32768).cast<Utf16>();
  return choose(path, 32768) == 1 ? path.toDartString() : null;
});

int indexService({bool start = false}) {
  final query = DynamicLibrary.executable()
      .lookupFunction<Int32 Function(Int32), int Function(int)>(
        'IlsIndexService',
      );
  return query(start ? 1 : 0);
}

Future<bool> installedReaderMatches() async {
  final programs = Platform.environment['ProgramFiles'];
  if (programs == null) return true;
  final installed = File(
    p.join(programs, 'IntelligentLocalSearch-Index', 'ils_ntfs_reader.exe'),
  );
  final bundled = File(
    p.join(p.dirname(Platform.resolvedExecutable), 'ils_ntfs_reader.exe'),
  );
  try {
    final actual = await installed.readAsBytes();
    final expected = await bundled.readAsBytes();
    if (actual.length != expected.length) return false;
    for (var i = 0; i < actual.length; i++) {
      if (actual[i] != expected[i]) return false;
    }
    return true;
  } on FileSystemException {
    return false;
  }
}

Future<bool> configureIndexService({required bool install}) async {
  final process = await Isolate.run(
    () => _launch(install ? '--install-service' : '--remove-service'),
  );
  if (process == 0) return false;
  final windows = DynamicLibrary.open('kernel32.dll');
  final close = windows
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final wait = windows
      .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
        'WaitForSingleObject',
      );
  final exitCode = windows
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint32>),
        int Function(int, Pointer<Uint32>)
      >('GetExitCodeProcess');
  try {
    final timer = Stopwatch()..start();
    while (wait(process, 0) == 258 && timer.elapsed.inSeconds < 60) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return using((arena) {
      final code = arena<Uint32>();
      return exitCode(process, code) != 0 && code.value == 0;
    });
  } finally {
    close(process);
  }
}

Stream<DirectoryEntry> readIndexService(
  int servicePid,
  SearchScope scope,
  Iterable<SearchScope> exclusions, {
  required JournalCheckpoint? previous,
  required bool expandCoverage,
  required void Function(JournalCheckpoint, bool, String?) onHeader,
  required bool Function() cancelled,
}) async* {
  final request = ascii.encode(
    [
          '5',
          previous == null
              ? '0'
              : BigInt.from(previous.journalId).toUnsigned(64).toString(),
          '${previous?.cursor ?? 0}',
          previous == null
              ? '0'
              : BigInt.from(previous.rootId).toUnsigned(64).toString(),
          scope.includeHidden ? '1' : '0',
          expandCoverage ? '1' : '0',
          _hex(scope.root),
          _hex(scope.volume),
          for (final excluded in exclusions)
            if (excluded.volume == scope.volume &&
                scope.contains(excluded.root))
              _hex(excluded.root),
        ].join(' ') +
        '\n',
  );
  if (request.length >= 32760) {
    throw const IndexReaderFailure('request', 'request-too-large');
  }
  final windows = DynamicLibrary.open('kernel32.dll');
  final close = windows
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final lastError = windows.lookupFunction<Uint32 Function(), int Function()>(
    'GetLastError',
  );
  final arena = Arena();
  var pipe = -1;
  try {
    final connect = windows
        .lookupFunction<
          IntPtr Function(
            Pointer<Utf16>,
            Uint32,
            Uint32,
            Pointer<Void>,
            Uint32,
            Uint32,
            IntPtr,
          ),
          int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
        >('CreateFileW');
    final path = r'\\.\pipe\IntelligentLocalSearch.Index.v1'.toNativeUtf16(
      allocator: arena,
    );
    final timer = Stopwatch()..start();
    do {
      if (cancelled()) return;
      pipe = connect(path, 0x80000002, 0, nullptr, 3, 0x00120000, 0);
      if (pipe != -1) break;
      final code = lastError();
      if (timer.elapsed.inSeconds >= 3) {
        throw IndexReaderFailure(
          'connecting',
          'pipe-connection-timeout',
          windowsError: code,
          canRetry: true,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    } while (true);

    final server = windows
        .lookupFunction<
          Int32 Function(IntPtr, Pointer<Uint32>),
          int Function(int, Pointer<Uint32>)
        >('GetNamedPipeServerProcessId');
    final pid = arena<Uint32>();
    if (server(pipe, pid) == 0) {
      throw IndexReaderFailure(
        'verifying',
        'reader-identity-unavailable',
        windowsError: lastError(),
      );
    }
    if (pid.value != servicePid) {
      throw const IndexReaderFailure('verifying', 'reader-identity-mismatch');
    }

    final write = windows
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Uint8>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Void>,
          ),
          int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
        >('WriteFile');
    final read = windows
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Uint8>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Void>,
          ),
          int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
        >('ReadFile');
    final peek = windows
        .lookupFunction<
          Int32 Function(
            IntPtr,
            Pointer<Void>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
          ),
          int Function(
            int,
            Pointer<Void>,
            int,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
          )
        >('PeekNamedPipe');
    final count = arena<Uint32>();
    final available = arena<Uint32>();
    const capacity = 64 * 1024;
    final bytes = arena<Uint8>(capacity);
    bytes.asTypedList(request.length).setAll(0, request);
    final requestSent = write(pipe, bytes, request.length, count, nullptr) != 0;
    if (!requestSent || count.value != request.length) {
      throw IndexReaderFailure(
        'sending',
        'pipe-request-not-sent',
        windowsError: requestSent ? null : lastError(),
        canRetry: true,
      );
    }

    timer.reset();
    var pending = Uint8List(0);
    var receivedHeader = false;
    Duration? lastEntryAt;
    int? disconnectCode;
    while (true) {
      if (cancelled()) return;
      if (timer.elapsed >= _indexReceiveLimit) {
        throw const IndexReadTimeout();
      }
      if (peek(pipe, nullptr, 0, nullptr, available, nullptr) == 0) {
        disconnectCode = lastError();
        break;
      }
      if (available.value == 0) {
        if (indexReceiveTimedOut(timer.elapsed, lastEntryAt)) {
          throw const IndexReadTimeout();
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
        continue;
      }
      if (read(
            pipe,
            bytes,
            available.value < capacity ? available.value : capacity,
            count,
            nullptr,
          ) ==
          0) {
        disconnectCode = lastError();
        break;
      }
      final incoming = Uint8List(pending.length + count.value)
        ..setAll(0, pending)
        ..setAll(pending.length, bytes.asTypedList(count.value));
      final data = ByteData.sublistView(incoming);
      var offset = 0;
      if (!receivedHeader) {
        if (data.lengthInBytes < 32) {
          pending = incoming;
          continue;
        }
        final mode = data.getUint32(0, Endian.little);
        if (mode < 1 || mode > 3) {
          throw const IndexReaderFailure('header', 'unknown-response-mode');
        }
        const causes = [
          'no-checkpoint',
          'journal-unavailable',
          'journal-replaced',
          'root-changed',
          'cursor-unavailable',
          'journal-read-failed',
          'journal-record-invalid',
          'directory-policy-changed',
          filenameCoverageExpansion,
        ];
        final cause = data.getUint32(28, Endian.little);
        if (cause > causes.length || (mode == 1) != (cause != 0)) {
          throw const IndexReaderFailure('header', 'invalid-rebuild-reason');
        }
        onHeader(
          (
            journalId: data.getUint64(4, Endian.little),
            cursor: data.getInt64(12, Endian.little),
            rootId: data.getUint64(20, Endian.little),
          ),
          mode == 1,
          cause == 0 ? null : causes[cause - 1],
        );
        receivedHeader = true;
        offset = 32;
        if (mode == 2) {
          bytes.value = 2;
          write(pipe, bytes, 1, count, nullptr);
          return;
        }
      }
      while (data.lengthInBytes - offset >= 4) {
        final units = data.getUint32(offset, Endian.little);
        if (units == 0) {
          bytes.value = 2;
          write(pipe, bytes, 1, count, nullptr);
          return;
        }
        if (units > 1024)
          throw const IndexReaderFailure('publishing', 'invalid-path-length');
        final length = 24 + units * 2;
        if (data.lengthInBytes - offset < length) break;
        final flags = data.getUint32(offset + 4, Endian.little);
        final path = String.fromCharCodes([
          for (var unit = offset + 24; unit < offset + length; unit += 2)
            data.getUint16(unit, Endian.little),
        ]);
        if (flags > 1 || !scope.contains(path)) {
          throw const IndexReaderFailure(
            'publishing',
            'invalid-or-out-of-scope-entry',
          );
        }
        lastEntryAt = timer.elapsed;
        yield (
          path: path,
          isDirectory: flags == 1,
          modified: data.getInt64(offset + 8, Endian.little),
          bytes: data.getInt64(offset + 16, Endian.little),
        );
        offset += length;
      }
      pending = incoming.sublist(offset);
    }
    throw IndexReaderFailure(
      receivedHeader ? 'publishing' : 'header',
      receivedHeader
          ? 'pipe-closed-before-completion'
          : 'pipe-closed-before-header',
      windowsError: disconnectCode,
      canRetry: true,
    );
  } finally {
    if (pipe != -1) close(pipe);

    arena.releaseAll();
  }
}
