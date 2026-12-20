import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../lib/media_decoder.dart';

void check(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

Future<void> verifyLargeSources(
  MediaDecoder decoder,
  Future<String> Function(String, List<String>) make,
) async {
  final photo = await make('large.bmp', [
    '-f',
    'lavfi',
    '-i',
    'color=red:s=4096x4096',
    '-frames:v',
    '1',
  ]);
  check(
    await File(photo).length() > 40 * 1024 * 1024 &&
        await decoder.photo(photo) != null,
    'The large photo must decode.',
  );

  const formerMediaCap = 256 * 1024 * 1024;
  final audio = await make('large.wav', [
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=880:sample_rate=16000:duration=8400',
    '-c:a',
    'pcm_s16le',
  ]);
  check(
    await File(audio).length() > formerMediaCap &&
        (await decoder.soundClips(audio)).isNotEmpty,
    'The large WAV must decode.',
  );

  final video = await make('large.mp4', [
    '-f',
    'lavfi',
    '-i',
    'testsrc2=s=160x96:r=5:d=2',
    '-c:v',
    'mpeg4',
  ]);
  final file = File(video);
  final original = await file.length();
  final box = ByteData(8)
    ..setUint32(0, formerMediaCap)
    ..setUint32(4, 0x66726565);
  final writer = await file.open(mode: FileMode.append);
  try {
    await writer.writeFrom(box.buffer.asUint8List());
    await writer.truncate(original + formerMediaCap);
  } finally {
    await writer.close();
  }
  check(
    await file.length() > formerMediaCap &&
        (await decoder.videoFrames(video)).isNotEmpty,
    'The large MP4 must decode.',
  );
  print('Photo, audio and video above their former byte cutoffs decoded.');
}

Future<void> main(List<String> args) async {
  if (args.length < 2 ||
      args.length > 3 ||
      (args.length == 3 &&
          !const {'--large', '--hardware'}.contains(args[2]))) {
    throw ArgumentError('Pass RUNTIME WORKSPACE [--large|--hardware].');
  }
  final runtime = p.normalize(p.absolute(args[0]));
  final workspace = Directory(p.normalize(p.absolute(args[1])));
  await workspace.create(recursive: true);
  final root = await workspace.createTemp('decoder-check-');
  final profile = p.join(root.path, 'profile بحث');
  final working = Directory(p.join(profile, 'media-work'));
  final abandoned = Directory(
    p.join(working.path, 'decode-2147483644-fixture'),
  );
  final active = Directory(p.join(working.path, 'decode-$pid-fixture'));
  for (final directory in [abandoned, active]) {
    await directory.create(recursive: true);
    await File(p.join(directory.path, 'input.wav')).writeAsString('fixture');
  }
  final decoder = MediaDecoder(runtime, profile);
  final ffmpeg = p.join(runtime, 'media', 'ffmpeg', 'ffmpeg.exe');

  Future<String> make(String name, List<String> options) async {
    final path = p.join(root.path, name);
    final result = await Process.run(ffmpeg, [
      '-hide_banner',
      '-nostdin',
      '-loglevel',
      'error',
      '-filter_threads',
      '1',
      ...options,
      '-threads',
      '1',
      path,
    ]);
    check(result.exitCode == 0, 'Fixture failure for $name: ${result.stderr}');
    return path;
  }

  final elapsed = <String, int>{};
  final counts = <String, Object>{};
  Future<T> measure<T>(String field, Future<T> Function() work) async {
    final clock = Stopwatch()..start();
    try {
      return await work();
    } finally {
      elapsed[field] = clock.elapsedMilliseconds;
    }
  }

  try {
    check(decoder.visualAvailable, 'Packaged native visual tools missing.');
    if (args.contains('--large')) {
      await verifyLargeSources(decoder, make);
      return;
    }
    if (args.contains('--hardware')) {
      final path = await make('decode-backends.mp4', [
        '-f',
        'lavfi',
        '-i',
        'testsrc2=s=1280x720:r=24:d=4',
        '-c:v',
        'libopenh264',
      ]);
      List<String>? baseline;
      for (final acceleration in [null, 'cuda', 'd3d11va']) {
        final label = acceleration ?? 'software';
        final result = await measure(
          label,
          () => decoder.videoEvidence(
            path,
            visual: true,
            sound: false,
            includeHidden: false,
            acceleration: acceleration,
          ),
        );
        check(
          result.visualError == null && result.frames.isNotEmpty,
          '$label failed to decode video.',
        );
        final proof = [
          for (final frame in result.frames)
            '${frame.startMs}:${base64Encode(frame.image)}',
        ];
        baseline ??= proof;
        check(
          proof.toString() == baseline.toString(),
          '$label returned different frames or timestamps.',
        );
        counts[label] = decoder.lastVideoBackend ?? 'unknown';
      }
      print(
        jsonEncode({'passed': true, 'decodeMs': elapsed, 'effective': counts}),
      );
      return;
    }
    for (final extension in [
      'jpg',
      'png',
      'gif',
      'bmp',
      'webp',
      'tiff',
      'avif',
    ]) {
      final path = await make('checker.$extension', [
        '-f',
        'lavfi',
        '-i',
        'testsrc2=s=160x96:r=1',
        '-frames:v',
        '1',
        if (extension == 'avif') ...['-c:v', 'libaom-av1'],
      ]);
      final image = await measure(extension, () => decoder.photo(path));
      check(
        image != null &&
            image.length > 100 &&
            image[0] == 255 &&
            image[1] == 216,
        'The $extension photo did not produce a JPEG preview.',
      );
    }

    final png = await make('signature.png', [
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=160x96:r=1',
      '-frames:v',
      '1',
    ]);
    final wrongExtension = File(p.join(p.dirname(png), 'signature.jpg'));
    await File(png).copy(wrongExtension.path);
    final identified = await decoder.photo(wrongExtension.path);
    check(
      identified != null && identified.isNotEmpty,
      'A supported PNG with a JPEG filename should still decode.',
    );

    final video = await make('visual clip.mp4', [
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=160x96:r=5:d=8',
      '-c:v',
      'mpeg4',
    ]);
    final frames = await measure(
      'video_frames',
      () => decoder.videoFrames(video),
    );
    final times = frames.map((frame) => frame.startMs).toList();
    check(
      times.join(',') == '0,2600,5000,7600',
      'Unexpected video timestamps $times.',
    );
    counts['frame_timestamps_ms'] = times;
    for (final frame in frames) {
      final preview = await decoder.videoFrame(video, frame.startMs);
      check(
        preview != null && base64Encode(preview) == base64Encode(frame.image),
        'Timestamp replay did not return the same sampled frame.',
      );
    }
    final lateVideo = await make('late-evidence.mp4', [
      '-f',
      'lavfi',
      '-i',
      'testsrc2=s=160x96:r=1:d=620',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=880:sample_rate=16000:duration=620',
      '-c:v',
      'mpeg4',
      '-c:a',
      'aac',
    ]);
    final late = await measure(
      'late_video',
      () => decoder.videoEvidence(
        lateVideo,
        visual: true,
        sound: true,
        includeHidden: false,
      ),
    );
    check(
      late.visualError == null &&
          late.soundError == null &&
          late.frames.last.startMs > 600000 &&
          late.clips.last.endMs > 600000,
      'A long video lost evidence after ten minutes.',
    );
    counts['late_frame_timestamp_ms'] = late.frames.last.startMs;
    counts['late_sound_end_ms'] = late.clips.last.endMs;
    for (final (extension, codec, muxer) in const [
      ('m4v', 'mpeg4', 'mp4'),
      ('mov', 'mpeg4', 'mov'),
      ('mkv', 'mpeg4', 'matroska'),
      ('webm', 'libvpx-vp9', 'webm'),
      ('avi', 'mpeg4', 'avi'),
    ]) {
      final path = await make('test.$extension', [
        '-f',
        'lavfi',
        '-i',
        'testsrc2=s=160x96:r=5:d=1',
        '-c:v',
        codec,
        '-f',
        muxer,
      ]);
      final frames = await decoder.videoFrames(path);
      check(
        frames.length == 1 && frames.first.startMs == 0,
        'No frame for $extension.',
      );
    }

    final silence = await make('silence.wav', [
      '-f',
      'lavfi',
      '-i',
      'anullsrc=r=16000:cl=mono',
      '-t',
      '3',
    ]);
    check(
      (await decoder.soundClips(silence)).isEmpty,
      'Silent audio must yield no sound clips.',
    );

    final tone = await make('steady tone.wav', [
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=16000:duration=125',
    ]);
    final clips = await measure(
      'sound_windows',
      () => decoder.soundClips(tone),
    );
    check(
      clips.length == 4 &&
          clips.last.endMs == 125000 &&
          clips.every(
            (clip) =>
                clip.endMs - clip.startMs == 10000 && clip.pcm.length == 320000,
          ),
      'Expected four bounded 16 kHz PCM sound clips.',
    );
    counts['sound_timestamps_ms'] = clips.map((clip) => clip.startMs).toList();
    for (final (extension, codec) in const [
      ('mp3', 'libmp3lame'),
      ('m4a', 'aac'),
      ('aac', 'aac'),
      ('flac', 'flac'),
      ('ogg', 'libvorbis'),
      ('opus', 'libopus'),
      ('wma', 'wmav2'),
    ]) {
      final path = await make('tone.$extension', [
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=48000:duration=1',
        '-c:a',
        codec,
      ]);
      final clips = await decoder.soundClips(path);
      check(
        clips.length == 1 && clips.single.pcm.length > 20000,
        'No PCM for $extension.',
      );
    }

    final corrupt = File(p.join(root.path, 'corrupt.mp4'));
    await corrupt.writeAsString('not a video');
    try {
      await decoder.videoFrames(corrupt.path);
      throw StateError('A corrupt video was accepted.');
    } on MediaDecodeException catch (error) {
      check(
        error.reason == MediaDecodeFailure.invalid,
        'Wrong corrupt video outcome.',
      );
    }
    check(!await abandoned.exists(), 'An abandoned decode directory remained.');
    check(
      await active.exists(),
      'Scratch data belonging to a live PID was removed.',
    );
    await File(p.join(active.path, 'input.wav')).delete();
    await active.delete();
    check(
      await working.list().isEmpty,
      'Decoder scratch data was left behind.',
    );
    print(jsonEncode({'passed': true, 'elapsed_ms': elapsed, ...counts}));
  } finally {
    decoder.close();
    await root.delete(recursive: true);
  }
}
