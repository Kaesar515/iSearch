import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'retrieval_modes.dart';
import 'windows_files.dart';
import 'windows_process_job.dart';

typedef MediaFrame = ({int startMs, Uint8List image});
typedef MediaSoundClip = ({int startMs, int endMs, Uint8List pcm});
typedef VideoEvidence = ({
  List<MediaFrame> frames,
  List<MediaSoundClip> clips,
  MediaDecodeException? visualError,
  MediaDecodeException? soundError,
});
typedef _Probe = ({bool hasVideo, bool hasAudio, int durationMs});

enum MediaDecodeFailure {
  unavailable,
  unsupported,
  unreadable,
  insufficientSpace,
  invalid,
  timedOut,
  cancelled,
}

final class MediaDecodeException implements Exception {
  const MediaDecodeException(this.reason);
  final MediaDecodeFailure reason;

  @override
  String toString() => 'Media decoding failed (${reason.name}).';
}

/// Local decoding of one already scoped source at a time. The native tools
/// receive a private copy from the app's verified Windows file handle.
final class MediaDecoder {
  MediaDecoder(String runtime, String profile)
    : _runtime = p.normalize(p.absolute(runtime)),
      _scratch = Directory(p.normalize(p.absolute(profile, 'media-work'))) {
    if (_checkedScratch.add(_scratch.path)) unawaited(_reapAbandoned());
  }

  static const maxFrames = 24;
  static const soundLimitSeconds = 120;
  static const soundClipMs = 10000;
  static const maxSoundClips = 4;

  static const photos = {
    '.jpg': 'jpeg_pipe',
    '.jpeg': 'jpeg_pipe',
    '.png': 'png_pipe',
    '.gif': 'gif',
    '.bmp': 'bmp_pipe',
    '.webp': 'webp_pipe',
    '.tif': 'tiff_pipe',
    '.tiff': 'tiff_pipe',
    '.avif': 'mov',
  };
  static const recordings = {
    '.wav': 'wav',
    '.mp3': 'mp3',
    '.m4a': 'mov',
    '.aac': 'aac',
    '.flac': 'flac',
    '.ogg': 'ogg',
    '.opus': 'ogg',
    '.wma': 'asf',
  };
  static const videos = {
    '.mp4': 'mov',
    '.m4v': 'mov',
    '.mov': 'mov',
    '.mkv': 'matroska,webm',
    '.webm': 'matroska,webm',
    '.avi': 'avi',
  };
  static const _audioFormats = {...recordings, ...videos};

  static const _sampleRate = 16000;
  static const _bytesPerMillisecond = _sampleRate * 2 ~/ 1000;
  static const _frameBytes = 1024 * 1024;
  static const _childCommitBytes = 768 * 1024 * 1024;
  static const _decodeTimeout = Duration(seconds: 12);
  static final _ptsTime = RegExp(r'\bpts_time:([\d.]+)');
  static final _ownedScratch = RegExp(r'^decode-(\d+)-[A-Za-z0-9]+$');
  static final _checkedScratch = <String>{};

  final String _runtime;
  final Directory _scratch;
  final _windows = WindowsFiles();
  final _processes = <Process>{};
  var _closed = false;
  String? lastVideoBackend;

  String get _ffmpeg => p.join(_runtime, 'media', 'ffmpeg', 'ffmpeg.exe');
  String get _ffprobe => p.join(_runtime, 'media', 'ffmpeg', 'ffprobe.exe');
  bool get visualAvailable =>
      File(_ffmpeg).existsSync() && File(_ffprobe).existsSync();
  Future<Uint8List?> photo(String path, {bool includeHidden = false}) =>
      _withInput(path, photos, includeHidden, (input) async {
        return (await _frame(input))?.image;
      });

  Future<Uint8List?> videoFrame(
    String path,
    int startMs, {
    bool includeHidden = false,
  }) async {
    if (startMs < 0) return null;
    return _withInput(path, videos, includeHidden, (input) async {
      return (await _frame(input, startMs: startMs))?.image;
    });
  }

  Future<List<MediaFrame>> videoFrames(
    String path, {
    bool includeHidden = false,
  }) async {
    final result = await videoEvidence(
      path,
      visual: true,
      sound: false,
      includeHidden: includeHidden,
    );
    if (result.visualError case final error?) throw error;
    return result.frames;
  }

  Future<VideoEvidence> videoEvidence(
    String path, {
    required bool visual,
    required bool sound,
    required bool includeHidden,
    String? acceleration,
  }) => _withInput(path, videos, includeHidden, (input) async {
    final probe = await _probe(input);
    var frames = const <MediaFrame>[];
    var clips = const <MediaSoundClip>[];
    MediaDecodeException? visualError;
    MediaDecodeException? soundError;
    if (visual && probe.hasVideo) {
      try {
        frames = await _videoFrames(input, probe, acceleration);
      } on MediaDecodeException catch (error) {
        if (error.reason == MediaDecodeFailure.cancelled) rethrow;
        visualError = error;
      }
    }
    if (sound && probe.hasAudio) {
      try {
        clips = await _soundClips(input, probe);
      } on MediaDecodeException catch (error) {
        if (error.reason == MediaDecodeFailure.cancelled) rethrow;
        soundError = error;
      }
    }
    return (
      frames: frames,
      clips: clips,
      visualError: visualError,
      soundError: soundError,
    );
  });

  Future<List<MediaFrame>> _videoFrames(
    _MediaInput input,
    _Probe probe,
    String? acceleration,
  ) async {
    if (!probe.hasVideo) return const [];
    const spacing = 2500;
    final starts = probe.durationMs <= maxFrames * spacing
        ? [
            for (
              var start = 0;
              start == 0 || start < probe.durationMs;
              start += spacing
            )
              start,
          ]
        : distributedSampleStarts(
            probe.durationMs,
            maxFrames,
            spacing,
            windowMs: 1000,
          );
    final frames = <MediaFrame>[];
    final deadline = Stopwatch()..start();
    var hardware = acceleration;
    Duration remaining() => const Duration(seconds: 45) - deadline.elapsed;
    for (final start in starts) {
      if (remaining() <= Duration.zero) {
        throw const MediaDecodeException(MediaDecodeFailure.timedOut);
      }
      MediaFrame? frame;
      if (hardware != null) {
        try {
          frame = await _frame(
            input,
            startMs: start,
            timeout: remaining(),
            acceleration: hardware,
          );
        } on MediaDecodeException catch (error) {
          if (error.reason != MediaDecodeFailure.invalid) rethrow;
          hardware = null;
        }
      }
      if (hardware == null) {
        if (remaining() <= Duration.zero) {
          throw const MediaDecodeException(MediaDecodeFailure.timedOut);
        }
        frame = await _frame(input, startMs: start, timeout: remaining());
      }
      if (frame != null) {
        lastVideoBackend = switch (hardware) {
          'cuda' => 'NVIDIA video decoding',
          'd3d11va' => 'Direct3D 11 video decoding',
          _ when acceleration != null => 'CPU fallback',
          _ => 'CPU',
        };
      }
      if (frame != null &&
          (frames.isEmpty || frames.last.startMs != frame.startMs)) {
        frames.add(frame);
      }
    }
    return frames;
  }

  Future<List<MediaSoundClip>> soundClips(
    String path, {
    bool includeHidden = false,
  }) => _withInput(path, _audioFormats, includeHidden, (input) async {
    return _soundClips(input, await _probe(input));
  });

  Future<List<MediaSoundClip>> _soundClips(
    _MediaInput input,
    _Probe probe,
  ) async {
    if (!probe.hasAudio) return const [];
    if (probe.durationMs > soundLimitSeconds * 1000) {
      final clips = <MediaSoundClip>[];
      final deadline = Stopwatch()..start();
      for (final start in distributedSampleStarts(
        probe.durationMs,
        maxSoundClips,
        soundClipMs,
        windowMs: soundClipMs,
      )) {
        final remaining = const Duration(seconds: 45) - deadline.elapsed;
        if (remaining <= Duration.zero) {
          throw const MediaDecodeException(MediaDecodeFailure.timedOut);
        }
        final pcm = await _audioSamples(
          input,
          startMs: start,
          limitMs: soundClipMs,
          timeout: remaining,
        );
        if (_signalStartMs(pcm) != null) {
          clips.add((
            startMs: start,
            endMs: start + pcm.length ~/ _bytesPerMillisecond,
            pcm: pcm,
          ));
        }
      }
      return clips;
    }
    final samples = await _audioSamples(input);
    if (samples.isEmpty) return const [];
    final duration = samples.length ~/ _bytesPerMillisecond;
    final count = math.min(
      maxSoundClips,
      (duration + soundClipMs - 1) ~/ soundClipMs,
    );
    final clips = <MediaSoundClip>[];
    for (var index = 0; index < count; index++) {
      final start = count == 1
          ? 0
          : (duration - soundClipMs) * index ~/ (count - 1);
      final end = math.min(start + soundClipMs, duration);
      final window = Uint8List.sublistView(
        samples,
        start * _bytesPerMillisecond,
        end * _bytesPerMillisecond,
      );
      if (_signalStartMs(window) != null) {
        clips.add((
          startMs: start,
          endMs: end,
          pcm: Uint8List.fromList(window),
        ));
      }
    }
    return clips;
  }

  Future<Uint8List> _audioSamples(
    _MediaInput input, {
    int startMs = 0,
    int limitMs = soundLimitSeconds * 1000,
    Duration timeout = _decodeTimeout,
  }) async {
    return (await _run(
      _ffmpeg,
      [
        ..._ffmpegOptions(),
        if (startMs > 0) ...['-ss', (startMs / 1000).toStringAsFixed(3)],
        ..._inputOptions(input),
        '-map',
        '0:a:0',
        '-af',
        'aresample=async=1:first_pts=0',
        '-t',
        (limitMs / 1000).toStringAsFixed(3),
        '-ac',
        '1',
        '-ar',
        '$_sampleRate',
        '-c:a',
        'pcm_s16le',
        '-f',
        's16le',
        'pipe:1',
      ],
      maxStdout: limitMs * _bytesPerMillisecond,
      timeout: timeout < _decodeTimeout ? timeout : _decodeTimeout,
    )).stdout;
  }

  Future<T> _withInput<T>(
    String path,
    Map<String, String> formats,
    bool includeHidden,
    Future<T> Function(_MediaInput) decode,
  ) async {
    _checkOpen();
    if (!visualAvailable) {
      throw const MediaDecodeException(MediaDecodeFailure.unavailable);
    }
    final extension = p.windows.extension(path).toLowerCase();
    final demuxers = formats[extension];
    if (demuxers == null) {
      throw const MediaDecodeException(MediaDecodeFailure.unsupported);
    }
    if (!RegExp(r'^[A-Za-z]:\\').hasMatch(path) ||
        p.windows.normalize(path) != path ||
        path.substring(2).contains(':') ||
        !_windows.allowedPath(
          path,
          includeHidden: includeHidden,
          forContent: true,
        )) {
      throw const MediaDecodeException(MediaDecodeFailure.unreadable);
    }
    await _scratch.create(recursive: true);
    final temp = await _scratch.createTemp('decode-$pid-');
    try {
      final input = File(p.join(temp.path, 'input$extension'));
      final saved = await _windows.copyContentTo(
        path,
        input,
        includeHidden: includeHidden,
        cancelled: () => _closed,
      );
      _checkOpen();
      if (!saved)
        throw const MediaDecodeException(MediaDecodeFailure.unreadable);
      final detected = identical(formats, photos)
          ? await _photoDemuxer(input)
          : null;
      return await decode((file: input, demuxers: detected ?? demuxers));
    } on ContentWorkspaceFull {
      throw const MediaDecodeException(MediaDecodeFailure.insufficientSpace);
    } on FileSystemException {
      throw const MediaDecodeException(MediaDecodeFailure.unreadable);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<String?> _photoDemuxer(File input) async {
    final reader = await input.open();
    try {
      final bytes = await reader.read(32);
      bool matches(List<int> signature, [int offset = 0]) =>
          bytes.length >= offset + signature.length &&
          signature.indexed.every(
            (entry) => bytes[offset + entry.$1] == entry.$2,
          );
      bool tag(String text, [int offset = 0]) =>
          matches(text.codeUnits, offset);
      if (matches(const [137, 80, 78, 71, 13, 10, 26, 10])) return 'png_pipe';
      if (matches(const [255, 216, 255])) return 'jpeg_pipe';
      if (tag('GIF87a') || tag('GIF89a')) return 'gif';
      if (tag('RIFF') && tag('WEBP', 8)) return 'webp_pipe';
      if (tag('BM')) return 'bmp_pipe';
      if (matches(const [73, 73, 42, 0]) || matches(const [77, 77, 0, 42])) {
        return 'tiff_pipe';
      }
      if (tag('ftyp', 4) && (tag('avif', 8) || tag('avis', 8))) return 'mov';
      return null;
    } finally {
      await reader.close();
    }
  }

  Future<void> _reapAbandoned() async {
    try {
      if (!await _scratch.exists() ||
          !p.equals(await _scratch.resolveSymbolicLinks(), _scratch.path))
        return;
      await for (final entry in _scratch.list(followLinks: false).take(128)) {
        if (entry is! Directory) continue;
        final owner = _ownedScratch
            .firstMatch(p.basename(entry.path))
            ?.group(1);
        if (owner == null ||
            !WindowsProcessJob.processDefinitelyExited(
              int.tryParse(owner) ?? 0,
            ))
          continue;
        try {
          if (!p.equals(await entry.resolveSymbolicLinks(), entry.path))
            continue;
          final files = await entry.list(followLinks: false).take(4).toList();
          if (files.length > 3 || !files.every(_isScratchFile)) continue;
          for (final file in files) {
            await file.delete();
          }
          await entry.delete();
        } on FileSystemException {
          // A locked or already removed directory can be revisited next run.
        }
      }
    } on FileSystemException {
      // Stale data cleanup must not prevent a new decode.
    }
  }

  bool _isScratchFile(FileSystemEntity entry) {
    if (entry is! File) return false;
    final name = p.basename(entry.path);
    if (name == 'audio.wav' || name == 'speech.json') return true;
    final extension = p.extension(name);
    return p.basenameWithoutExtension(name) == 'input' &&
        (photos.containsKey(extension) || _audioFormats.containsKey(extension));
  }

  List<String> _inputOptions(_MediaInput input) => [
    '-protocol_whitelist', 'file,pipe', '-format_whitelist', input.demuxers,
    '-f', input.demuxers.split(',').first,
    '-probesize',
    '8388608',
    '-analyzeduration',
    '3000000',
    '-max_streams',
    '32',
    // The MOV demuxer can follow external data references when enabled.
    if (input.demuxers == 'mov') ...[
      '-enable_drefs',
      '0',
      '-use_absolute_path',
      '0',
    ],
    '-i', input.file.path,
  ];

  List<String> _ffmpegOptions({bool info = false}) => [
    '-hide_banner',
    '-nostdin',
    '-nostats',
    '-loglevel',
    info ? 'info' : 'error',
    '-max_alloc',
    '67108864',
    '-filter_threads',
    '1',
    '-threads',
    '2',
  ];

  Future<({bool hasVideo, bool hasAudio, int durationMs})> _probe(
    _MediaInput input,
  ) async {
    final result = await _run(_ffprobe, [
      '-v',
      'error',
      '-max_alloc',
      '67108864',
      '-show_entries',
      'stream=codec_type,duration:stream_disposition=attached_pic:format=duration',
      '-of',
      'json',
      ..._inputOptions(input),
    ]);
    final json = _decodeJson(result.stdout);
    final streams = json['streams'];
    if (streams is! List)
      throw const MediaDecodeException(MediaDecodeFailure.invalid);
    var hasVideo = false;
    var hasAudio = false;
    var durationMs = _durationMs(json['format']);
    for (final stream in streams.whereType<Map>()) {
      final disposition = stream['disposition'];
      if (stream['codec_type'] == 'video' &&
          (disposition is! Map || disposition['attached_pic'] != 1)) {
        hasVideo = true;
      }
      hasAudio = hasAudio || stream['codec_type'] == 'audio';
      durationMs = math.max(durationMs, _durationMs(stream));
    }
    return (hasVideo: hasVideo, hasAudio: hasAudio, durationMs: durationMs);
  }

  int _durationMs(Object? entry) {
    final raw = entry is Map ? entry['duration'] : null;
    final seconds = raw is String ? double.tryParse(raw) : null;
    return seconds != null && seconds.isFinite && seconds > 0 && seconds < 1e12
        ? (seconds * 1000).round()
        : 0;
  }

  Future<MediaFrame?> _frame(
    _MediaInput input, {
    int? startMs,
    Duration timeout = _decodeTimeout,
    String? acceleration,
  }) async {
    final isVideo = startMs != null;
    final output = await _run(
      _ffmpeg,
      [
        ..._ffmpegOptions(info: isVideo),
        if (acceleration != null) ...[
          '-loglevel',
          'debug',
          '-hwaccel',
          acceleration,
        ],
        if (isVideo) ...[
          '-ss',
          (startMs / 1000).toStringAsFixed(3),
          '-copyts',
          '-start_at_zero',
        ],
        ..._inputOptions(input),
        '-map',
        isVideo ? '0:V:0' : '0:v:0',
        '-vf',
        'scale=512:512:force_original_aspect_ratio=decrease:force_divisible_by=2,setsar=1${isVideo ? ',showinfo' : ''}',
        '-frames:v',
        '1',
        '-c:v',
        'mjpeg',
        '-q:v',
        '3',
        '-threads',
        '1',
        '-f',
        'image2pipe',
        'pipe:1',
      ],
      maxStdout: _frameBytes,
      timeout: timeout < _decodeTimeout ? timeout : _decodeTimeout,
    );
    if (output.stdout.isEmpty) return null;
    if (acceleration != null) {
      final formats = acceleration == 'cuda'
          ? ['cuda']
          : ['d3d11', 'd3d11va_vld'];
      if (!formats.any(
        (format) =>
            output.stderr.contains('Format $format chosen by get_format()'),
      )) {
        throw const MediaDecodeException(MediaDecodeFailure.invalid);
      }
    }
    final timestamp = isVideo
        ? _ptsTime.firstMatch(output.stderr)?.group(1)
        : null;
    final time = timestamp == null ? null : double.tryParse(timestamp);
    if (time == null && isVideo) {
      throw const MediaDecodeException(MediaDecodeFailure.invalid);
    }
    return (
      startMs: time == null ? 0 : (time * 1000).round(),
      image: output.stdout,
    );
  }

  int? _signalStartMs(Uint8List samples) {
    final signal = ByteData.sublistView(samples);
    const windowBytes = 20 * _bytesPerMillisecond;
    for (var start = 0; start < samples.length; start += windowBytes) {
      var aboveFloor = 0;
      final end = math.min(start + windowBytes, samples.length);
      for (var i = start; i + 1 < end; i += 2) {
        if (signal.getInt16(i, Endian.little).abs() >= 40 &&
            ++aboveFloor >= 16) {
          return start ~/ _bytesPerMillisecond;
        }
      }
    }
    return null;
  }

  Map<String, Object?> _decodeJson(Uint8List bytes) {
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is Map<String, Object?>) return json;
    } on FormatException {
      throw const MediaDecodeException(MediaDecodeFailure.invalid);
    }
    throw const MediaDecodeException(MediaDecodeFailure.invalid);
  }

  Future<({Uint8List stdout, String stderr})> _run(
    String executable,
    List<String> args, {
    int maxStdout = 64 * 1024,
    Duration timeout = _decodeTimeout,
    String? workingDirectory,
  }) async {
    _checkOpen();
    late final Process process;
    try {
      final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
      process = await Process.start(
        executable,
        args,
        workingDirectory: workingDirectory ?? p.dirname(executable),
        includeParentEnvironment: false,
        environment: {
          'SystemRoot': systemRoot,
          'PATH': p.join(systemRoot, 'System32'),
        },
      );
    } on ProcessException {
      throw const MediaDecodeException(MediaDecodeFailure.unavailable);
    }
    _processes.add(process);
    if (_closed) process.kill();
    final stdout = BytesBuilder(copy: false);
    final stderr = BytesBuilder(copy: false);
    var overflow = false;
    var expired = false;
    final timer = Timer(timeout, () {
      expired = true;
      process.kill();
    });
    WindowsProcessJob? job;
    try {
      try {
        job = WindowsProcessJob.attach(
          process.pid,
          mediaCommitLimit: _childCommitBytes,
        );
      } on StateError {
        process.kill();
      }
      final results = await Future.wait([
        process.exitCode,
        process.stdout.forEach((chunk) {
          if (stdout.length + chunk.length <= maxStdout) {
            stdout.add(chunk);
          } else {
            overflow = true;
            process.kill();
          }
        }),
        process.stderr.forEach((chunk) {
          if (stderr.length + chunk.length <= 128 * 1024) stderr.add(chunk);
        }),
        process.stdin.close(),
      ]);
      _checkOpen();
      if (expired)
        throw const MediaDecodeException(MediaDecodeFailure.timedOut);
      if (job == null) {
        throw const MediaDecodeException(MediaDecodeFailure.unavailable);
      }
      if (overflow || results.first != 0) {
        throw const MediaDecodeException(MediaDecodeFailure.invalid);
      }
      return (
        stdout: stdout.takeBytes(),
        stderr: utf8.decode(stderr.takeBytes(), allowMalformed: true),
      );
    } finally {
      timer.cancel();
      job?.close();
      _processes.remove(process);
    }
  }

  void _checkOpen() {
    if (_closed) throw const MediaDecodeException(MediaDecodeFailure.cancelled);
  }

  void close() {
    _closed = true;
    for (final process in _processes) {
      process.kill();
    }
  }
}

typedef _MediaInput = ({File file, String demuxers});
