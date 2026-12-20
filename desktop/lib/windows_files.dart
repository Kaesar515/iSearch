import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

typedef DirectoryEntry = ({
  String path,
  bool isDirectory,
  int modified,
  int bytes,
});

final class _IoStatus extends Struct {
  @IntPtr()
  external int status;

  @UintPtr()
  external int information;
}

final class _PowerStatus extends Struct {
  @Uint8()
  external int acLineStatus;
  @Uint8()
  external int batteryFlag;
  @Uint8()
  external int batteryLifePercent;
  @Uint8()
  external int systemStatusFlag;
  @Uint32()
  external int batteryLifeTime;
  @Uint32()
  external int batteryFullLifeTime;
}

enum LocationSelectionMode { selected, allVisible, allIncludingHidden }

final class SearchScope {
  const SearchScope(this.root, this.volume, this.includeHidden);

  final String root;
  final String volume;
  final bool includeHidden;

  bool contains(String path) {
    final normalized = p.windows.normalize(path);
    // Windows directories can be case-sensitive. Check the exact components
    // of the approved path instead of folding differences in their spelling.
    final prefix = root.endsWith('\\') ? root : '$root\\';
    return normalized == root || normalized.startsWith(prefix);
  }
}

final class ContentWorkspaceFull implements Exception {
  const ContentWorkspaceFull();
}

final class WindowsContentFile {
  WindowsContentFile._(this._windows, this._handle, this.length);

  final WindowsFiles _windows;
  final int _handle;
  final int length;
  final _bytesRead = calloc<Uint32>();
  bool _closed = false;

  bool readAt(int offset, Pointer<Uint8> buffer, int count) =>
      !_closed &&
      offset >= 0 &&
      count >= 0 &&
      offset <= length - count &&
      _windows._seek(_handle, offset, nullptr, 0) != 0 &&
      _windows._readFile(_handle, buffer, count, _bytesRead, nullptr) != 0 &&
      _bytesRead.value == count;

  void close() {
    if (_closed) return;
    _closed = true;
    _windows._closeHandle(_handle);
    calloc.free(_bytesRead);
  }
}

final class WindowsFiles {
  final _kernel = DynamicLibrary.open('kernel32.dll');
  final _shell = DynamicLibrary.open('shell32.dll');

  late final _logicalDrives = _kernel
      .lookupFunction<Uint32 Function(), int Function()>('GetLogicalDrives');
  late final _getPowerStatus = _kernel
      .lookupFunction<
        Int32 Function(Pointer<_PowerStatus>),
        int Function(Pointer<_PowerStatus>)
      >('GetSystemPowerStatus');

  /// Off-AC laptops and Windows battery saver pause background CUDA work.
  bool get limitsBackgroundPower => using((arena) {
    final status = arena<_PowerStatus>();
    if (_getPowerStatus(status) == 0) return false;
    final reading = status.ref;
    return reading.systemStatusFlag == 1 ||
        (reading.acLineStatus == 0 && (reading.batteryFlag & 128) == 0);
  });
  late final _driveType = _kernel
      .lookupFunction<
        Uint32 Function(Pointer<Utf16>),
        int Function(Pointer<Utf16>)
      >('GetDriveTypeW');
  late final _volume = _kernel
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
        int Function(Pointer<Utf16>, Pointer<Utf16>, int)
      >('GetVolumeNameForVolumeMountPointW');
  late final _volumeInfo = _kernel
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Utf16>,
          Uint32,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          int,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Utf16>,
          int,
        )
      >('GetVolumeInformationW');
  late final _attributes = _kernel
      .lookupFunction<
        Uint32 Function(Pointer<Utf16>),
        int Function(Pointer<Utf16>)
      >('GetFileAttributesW');
  late final _openExisting = _kernel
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
  late final _closeHandle = _kernel
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  late final _finalPath = _kernel
      .lookupFunction<
        Uint32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32),
        int Function(int, Pointer<Utf16>, int, int)
      >('GetFinalPathNameByHandleW');
  late final _fileInformation = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
        int Function(int, int, Pointer<Void>, int)
      >('GetFileInformationByHandleEx');
  late final _fileSize = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Int64>),
        int Function(int, Pointer<Int64>)
      >('GetFileSizeEx');
  late final _seek = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Int64, Pointer<Int64>, Uint32),
        int Function(int, int, Pointer<Int64>, int)
      >('SetFilePointerEx');
  late final _diskSpace = _kernel
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetDiskFreeSpaceExW');
  late final _readFile = _kernel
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
  late final _queryDirectory = DynamicLibrary.open('ntdll.dll')
      .lookupFunction<
        Int32 Function(
          IntPtr,
          IntPtr,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<_IoStatus>,
          Pointer<Uint8>,
          Uint32,
          Int32,
          Uint8,
          Pointer<Void>,
          Uint8,
        ),
        int Function(
          int,
          int,
          Pointer<Void>,
          Pointer<Void>,
          Pointer<_IoStatus>,
          Pointer<Uint8>,
          int,
          int,
          int,
          Pointer<Void>,
          int,
        )
      >('NtQueryDirectoryFile');
  late final _execute = _shell
      .lookupFunction<
        IntPtr Function(
          IntPtr,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Int32,
        ),
        int Function(
          int,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          Pointer<Utf16>,
          int,
        )
      >('ShellExecuteW');

  static const _contentBlockedDirectories = {
    'windows',
    'program files',
    'program files (x86)',
    'programdata',
    'appdata',
  };
  static const _blockedDirectories = {
    'system volume information',
    r'$recycle.bin',
    '.ssh',
    '.gnupg',
    '.aws',
    '.azure',
    '.git',
    '.codex',
  };
  static const _blockedFiles = {
    '.env',
    '.npmrc',
    '.netrc',
    'id_rsa',
    'id_ed25519',
    'id_ecdsa',
    'pagefile.sys',
    'hiberfil.sys',
    'swapfile.sys',
  };
  static const viewableExtensions = {
    '.txt',
    '.md',
    '.log',
    '.csv',
    '.json',
    '.xml',
    '.pdf',
    '.rtf',
    '.docx',
    '.xlsx',
    '.pptx',
    '.odt',
    '.ods',
    '.odp',
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.bmp',
    '.webp',
    '.tif',
    '.tiff',
    '.wav',
    '.mp3',
    '.flac',
    '.m4a',
    '.ogg',
    '.mp4',
    '.mkv',
    '.mov',
    '.webm',
  };

  Map<String, String> localDrives({bool ntfsOnly = false}) {
    final mask = _logicalDrives();
    final drives = <String, String>{};
    for (var i = 0; i < 26; i++) {
      if (mask & (1 << i) == 0) continue;
      final root = '${String.fromCharCode(65 + i)}:\\';
      if (ntfsOnly && !_isNtfs(root)) continue;
      final volume = _mountedVolume(root);
      if (volume != null) drives[root] = volume;
    }
    return drives;
  }

  bool _isNtfs(String root) => using((arena) {
    final wideRoot = root.toNativeUtf16(allocator: arena);
    final type = _driveType(wideRoot);
    if (type != 2 && type != 3) return false;
    final format = arena<Uint16>(16).cast<Utf16>();
    return _volumeInfo(
              wideRoot,
              nullptr,
              0,
              nullptr,
              nullptr,
              nullptr,
              format,
              16,
            ) !=
            0 &&
        format.toDartString() == 'NTFS';
  });

  SearchScope select(
    String input, {
    required bool includeHidden,
    bool forContent = false,
  }) {
    if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(input) ||
        input.substring(2).contains(':') ||
        input.contains('\u0000')) {
      throw const FormatException('Choose an absolute path on a local drive.');
    }
    final normalized = p.windows.normalize(input);
    final root = normalized[0].toUpperCase() + normalized.substring(1);
    final volume = _mountedVolume(p.windows.rootPrefix(root));
    if (volume == null ||
        !allowedPath(
          root,
          includeHidden: includeHidden,
          forContent: forContent,
        ) ||
        !Directory(root).existsSync()) {
      throw const FormatException('The folder is unavailable or excluded.');
    }
    final resolved = p.windows.normalize(
      Directory(root).resolveSymbolicLinksSync(),
    );
    if (p.windows.rootPrefix(resolved) != p.windows.rootPrefix(root) ||
        !allowedPath(
          resolved,
          includeHidden: includeHidden,
          forContent: forContent,
        )) {
      throw const FormatException('The folder is unavailable or excluded.');
    }
    return SearchScope(resolved, volume, includeHidden);
  }

  bool scopeAvailable(
    SearchScope scope,
    Map<String, String> drives, {
    bool forContent = false,
  }) =>
      drives[p.windows.rootPrefix(scope.root)] == scope.volume &&
      allowedPath(
        scope.root,
        includeHidden: scope.includeHidden,
        forContent: forContent,
      ) &&
      Directory(scope.root).existsSync();

  String? _mountedVolume(String root) => using((arena) {
    final wideRoot = root.toNativeUtf16(allocator: arena);
    final type = _driveType(wideRoot);
    if (type != 2 && type != 3) return null;
    final buffer = arena<Uint16>(64).cast<Utf16>();
    return _volume(wideRoot, buffer, 64) == 0 ? null : buffer.toDartString();
  });

  bool allowedPath(
    String path, {
    required bool includeHidden,
    bool forContent = false,
  }) {
    final root = p.windows.rootPrefix(path);
    var segmentPath = root;
    final segments = p.windows.split(path.substring(root.length));
    return using((arena) {
      for (final segment in segments.where(
        (value) => value.isNotEmpty && value != '.',
      )) {
        if (!_allowedName(segment, forContent: forContent)) return false;
        segmentPath = p.windows.join(segmentPath, segment);
        final flags = _attributes(segmentPath.toNativeUtf16(allocator: arena));
        if (!_allowedAttributes(flags, includeHidden)) return false;
      }
      return true;
    });
  }

  bool _allowedName(String segment, {bool forContent = false}) {
    final name = segment.toLowerCase();
    return !segment.contains(':') &&
        !segment.endsWith('.') &&
        !segment.endsWith(' ') &&
        !_blockedDirectories.contains(name) &&
        (!forContent || !_contentBlockedDirectories.contains(name)) &&
        !_blockedFiles.contains(name) &&
        !name.startsWith('.env.');
  }

  bool _allowedAttributes(int flags, bool includeHidden) {
    // Exclude system items, reparse points and items requiring cloud recall.
    const excluded = 0x4 | 0x400 | 0x1000 | 0x40000 | 0x400000;
    return flags != 0xffffffff &&
        flags & excluded == 0 &&
        (includeHidden || flags & 0x2 == 0);
  }

  bool eligibleWatchPath(String path) => p.windows
      .split(path.substring(p.windows.rootPrefix(path).length))
      .where((part) => part.isNotEmpty)
      .every(_allowedName);

  Stream<DirectoryEntry?> listDirectory(
    String directory, {
    required bool includeHidden,
    bool forContent = false,
  }) async* {
    final handle = using(
      (arena) => _openExisting(
        directory.toNativeUtf16(allocator: arena),
        0x80000000,
        7,
        nullptr,
        3,
        0x02200000,
        0,
      ),
    );
    if (handle == -1)
      throw FileSystemException('Cannot open this directory.', directory);
    const capacity = 64 * 1024;
    final data = calloc<Uint8>(capacity);
    final io = calloc<_IoStatus>();
    final fields = ByteData.sublistView(data.asTypedList(capacity));
    try {
      while (true) {
        final status =
            _queryDirectory(
              handle,
              0,
              nullptr,
              nullptr,
              io,
              data,
              capacity,
              1,
              0,
              nullptr,
              0,
            ) &
            0xffffffff;
        if (status == 0x80000006 || status == 0xc000000f) return;
        final bytesReturned = io.ref.information;
        if (status != 0 || bytesReturned < 64 || bytesReturned > capacity) {
          throw FileSystemException(
            'Directory listing was interrupted.',
            directory,
            OSError('NtQueryDirectoryFile', status),
          );
        }
        var offset = 0;
        while (true) {
          // FILE_DIRECTORY_INFORMATION has a 64-byte header and a UTF-16 name.
          final next = fields.getUint32(offset, Endian.little);
          final attributes = fields.getUint32(offset + 56, Endian.little);
          final nameLength = fields.getUint32(offset + 60, Endian.little);
          if (nameLength.isOdd ||
              nameLength == 0 ||
              offset + 64 + nameLength > bytesReturned ||
              next != 0 &&
                  (next % 8 != 0 ||
                      next < 64 + nameLength ||
                      offset + next + 64 > bytesReturned)) {
            throw FileSystemException(
              'Windows returned an invalid directory entry.',
              directory,
            );
          }
          if (_allowedAttributes(attributes, includeHidden)) {
            final name = String.fromCharCodes(
              (data + offset + 64).cast<Uint16>().asTypedList(nameLength ~/ 2),
            );
            if (_allowedName(name, forContent: forContent)) {
              final isDirectory = attributes & 0x10 != 0;
              yield (
                path: p.windows.join(directory, name),
                isDirectory: isDirectory,
                modified:
                    (fields.getInt64(offset + 24, Endian.little) -
                        116444736000000000) ~/
                    10000,
                bytes: isDirectory
                    ? 0
                    : fields.getInt64(offset + 40, Endian.little),
              );
            } else {
              yield null;
            }
          } else {
            yield null;
          }
          if (next == 0) break;
          offset += next;
        }
      }
    } finally {
      _closeHandle(handle);
      calloc.free(io);
      calloc.free(data);
    }
  }

  bool canRead(String path, {required bool isDirectory}) =>
      _checkAccess(path, 0x80000000, isDirectory);

  bool canReadMetadata(String path) => _checkAccess(path, 0x80, false);

  WindowsContentFile? openContent(String path, {required bool includeHidden}) =>
      using((arena) {
        final opened = _openContent(path, includeHidden, arena);
        if (opened == null) return null;
        final (handle, size) = opened;
        return WindowsContentFile._(this, handle, size);
      });

  /// Copies an authorized input in bounded chunks from the verified handle.
  /// The destination must be a new file in the caller's private directory.
  Future<bool> copyContentTo(
    String path,
    File destination, {
    required bool includeHidden,
    required bool Function() cancelled,
  }) async {
    final arena = Arena();
    try {
      final opened = _openContent(path, includeHidden, arena);
      if (opened == null) return false;
      final (handle, size) = opened;
      try {
        final available = arena<Uint64>();
        final parent = destination.parent.path.toNativeUtf16(allocator: arena);
        if (_diskSpace(parent, available, nullptr, nullptr) != 0 &&
            size >= available.value) {
          throw const ContentWorkspaceFull();
        }
        final sink = await destination.open(mode: FileMode.writeOnly);
        try {
          const capacity = 256 * 1024;
          final bytes = arena<Uint8>(capacity);
          final read = arena<Uint32>();
          var remaining = size;
          while (remaining > 0) {
            if (cancelled()) return false;
            final count = remaining < capacity ? remaining : capacity;
            if (_readFile(handle, bytes, count, read, nullptr) == 0 ||
                read.value != count) {
              return false;
            }
            await sink.writeFrom(bytes.asTypedList(count));
            remaining -= count;
          }
          return !cancelled();
        } finally {
          await sink.close();
        }
      } finally {
        _closeHandle(handle);
      }
    } finally {
      arena.releaseAll();
    }
  }

  (int, int)? _openContent(String path, bool includeHidden, Arena arena) {
    final handle = _openExisting(
      path.toNativeUtf16(allocator: arena),
      0x80000000,
      1, // Allow concurrent readers. An active writer leaves the file for retry.
      nullptr,
      3,
      0x00300000, // Open the reparse point itself and disable recall.
      0,
    );
    if (handle == -1) return null;
    var valid = false;
    try {
      final name = arena<Uint16>(32768).cast<Utf16>();
      final length = _finalPath(handle, name, 32768, 0);
      if (length <= 4 || length >= 32768) return null;
      final resolved = name.toDartString(length: length);
      if (!resolved.startsWith(r'\\?\') || resolved.substring(4) != path) {
        return null;
      }
      final information = arena<Uint32>(2);
      if (_fileInformation(handle, 9, information.cast(), 8) == 0 ||
          !_allowedAttributes(information[0], includeHidden) ||
          information[0] & 0x10 != 0) {
        return null;
      }
      final size = arena<Int64>();
      if (_fileSize(handle, size) == 0 || size.value < 0) {
        return null;
      }
      valid = true;
      return (handle, size.value);
    } finally {
      if (!valid) _closeHandle(handle);
    }
  }

  bool _checkAccess(String path, int access, bool isDirectory) => using((
    arena,
  ) {
    final handle = _openExisting(
      path.toNativeUtf16(allocator: arena),
      access,
      7, // Share reads, writes and deletes.
      nullptr,
      3, // OPEN_EXISTING
      0x00300000 |
          (isDirectory ? 0x02000000 : 0), // Open reparse points without recall.
      0,
    );
    if (handle == -1) return false;
    _closeHandle(handle);
    return true;
  });

  void open(String path, {required bool reveal, bool isDirectory = false}) {
    if (!reveal &&
        !isDirectory &&
        !viewableExtensions.contains(p.windows.extension(path).toLowerCase())) {
      throw const FormatException('Open this file from its folder.');
    }
    final result = using(
      (arena) => _execute(
        0,
        'open'.toNativeUtf16(allocator: arena),
        (reveal ? p.windows.dirname(path) : path).toNativeUtf16(
          allocator: arena,
        ),
        nullptr,
        nullptr,
        1,
      ),
    );
    if (result <= 32)
      throw const FileSystemException('Windows could not open this location.');
  }
}
