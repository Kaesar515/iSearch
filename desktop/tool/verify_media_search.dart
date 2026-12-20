import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:intelligent_local_search/content_worker.dart';
import 'package:intelligent_local_search/media_embedding_worker.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'verify_content.dart' show check, settle;

Future<void> main(List<String> arguments) async {
  if (!Platform.isWindows || arguments.length < 2) {
    throw ArgumentError(
      'Pass the Windows runtime and a JFK speech WAV fixture.',
    );
  }
  final runtime = p.normalize(p.absolute(arguments[0]));
  final speech = File(p.absolute(arguments[1]));
  final processor = arguments.length > 2 ? arguments[2] : 'cpu';
  final fixture = await Directory.current.createTemp('.verify-media-');
  final files = Directory(p.join(fixture.path, 'files'))..createSync();
  final profile = Directory(p.join(fixture.path, 'profile'))..createSync();
  final alice = p.join(files.path, 'a.png');
  final bob = p.join(files.path, 'b.jpg');
  final recording = p.join(files.path, 'c.wav');
  final movie = p.join(files.path, 'd.mp4');
  final silent = p.join(files.path, 'e.avi');
  final hidden = p.join(files.path, 'hidden.png');
  final corrupt = p.join(files.path, 'invalid.png');
  final document = p.join(files.path, 'note.txt');
  final tone = p.join(files.path, 'tone.wav');
  final withSound = AudioEmbeddingWorker.bundled(runtime);
  final windows = WindowsFiles();
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    windows,
  );
  ContentWorker? worker;
  final queryTimes = <String, int>{};
  final comparisons = <Map<String, Object>>[];
  Future<void> ffmpeg(List<String> args) async {
    final result = await Process.run(
      p.join(runtime, 'media', 'ffmpeg', 'ffmpeg.exe'),
      ['-hide_banner', '-loglevel', 'error', '-y', ...args],
    );
    check(result.exitCode == 0, 'Fixture generation failed. ${result.stderr}');
  }

  Future<ContentResults> search(
    String query,
    FileKind kind,
    bool meaning,
  ) async {
    final result = await worker!.request<ContentResults>('search', (
      SearchSpec(query, kind: kind),
      meaning,
    ));
    queryTimes[query] = result.elapsedMs;
    return result;
  }

  try {
    await ffmpeg([
      '-f',
      'lavfi',
      '-i',
      'color=red:s=192x192',
      '-frames:v',
      '1',
      '-threads',
      '1',
      alice,
    ]);
    await ffmpeg([
      '-f',
      'lavfi',
      '-i',
      'color=blue:s=192x192',
      '-frames:v',
      '1',
      '-threads',
      '1',
      bob,
    ]);
    await ffmpeg([
      '-f',
      'lavfi',
      '-i',
      'color=red:s=192x192',
      '-i',
      speech.path,
      '-shortest',
      '-c:v',
      'mpeg4',
      '-threads',
      '1',
      '-c:a',
      'aac',
      movie,
    ]);
    await ffmpeg([
      '-f',
      'lavfi',
      '-i',
      'color=blue:s=192x192:d=2',
      '-c:v',
      'mpeg4',
      '-threads',
      '1',
      silent,
    ]);
    await speech.copy(recording);
    if (withSound) {
      final samples = ByteData(16000 * 5 * 2);
      for (var index = 0; index < samples.lengthInBytes ~/ 2; index++) {
        final time = index / 16000;
        if (time % 0.5 < 0.23) {
          samples.setInt16(
            index * 2,
            (11000 * math.sin(2 * math.pi * 880 * time)).round(),
            Endian.little,
          );
        }
      }
      final rawTone = p.join(fixture.path, 'synthetic-tone.pcm');
      await File(rawTone).writeAsBytes(samples.buffer.asUint8List());
      await ffmpeg([
        '-f',
        's16le',
        '-ar',
        '16000',
        '-ac',
        '1',
        '-i',
        rawTone,
        tone,
      ]);
    }
    await File(alice).copy(hidden);
    final marked = await Process.run('attrib.exe', ['+h', hidden]);
    check(marked.exitCode == 0, 'Hidden file fixture could not be marked.');
    await File(corrupt).writeAsString('Not valid image data.');
    await File(
      document,
    ).writeAsString('Puppies learn obedience from positive reinforcement.');
    final scope = windows.select(files.path, includeHidden: false);
    metadata.configure([scope]);
    await metadata.reconcile();
    check(
      metadata
          .search(const SearchSpec('invalid'))
          .files
          .any((hit) => hit.path == corrupt),
      'An unsupported file should still match by filename.',
    );
    worker = await ContentWorker.start(
      profile.path,
      runtime,
      [scope],
      [],
      readPowerLimit: () => false,
    );
    await worker.request<void>('processor', processor);
    await worker.request<void>('enable');
    final scanTimer = Stopwatch()..start();
    final status = await settle(worker, timeout: const Duration(minutes: 4));
    scanTimer.stop();
    check(status.visualAvailable, 'Packaged media assets are missing.');
    check(
      status.visualFiles == 4 && status.files == 1 && status.meaningFiles == 1,
      'Unexpected searchable coverage. $status',
    );
    final coverageTimer = Stopwatch()..start();
    var coverage = await worker.request<ContentStatus>('status', true);
    while (coverage.contentTotals == null &&
        coverageTimer.elapsed < const Duration(seconds: 8)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      coverage = await worker.request<ContentStatus>('status', true);
    }
    check(
      coverage.contentTotals ==
              (
                documents: 1,
                emptyDocuments: 0,
                photos: 3,
                recordings: withSound ? 2 : 1,
                videos: 2,
              ) &&
          coverage.photos == 2 &&
          coverage.recordings == (withSound ? 2 : 0) &&
          coverage.videos == 2,
      'Per-type coverage did not distinguish discovered and ready files. $coverage',
    );
    if (processor == 'vulkan') {
      check(
        status.gpuPassages > 0 &&
            status.cudaPassages == 0 &&
            status.activeProcessor != 'CPU',
        'The app fell back from Vulkan. $status',
      );
    }
    if (processor == 'cuda') {
      check(
        status.cudaPassages > 0 && status.activeProcessor == 'NVIDIA CUDA',
        'The app fell back from CUDA. $status',
      );
    }
    for (final query in ['a red square', 'ein rotes Quadrat', 'مربع أحمر']) {
      final matches = await search(query, FileKind.photos, true);
      check(
        matches.hits.firstOrNull?.path == alice &&
            matches.hits.first.kind == 'photo' &&
            matches.hits.every(
              (match) => match.path != hidden && match.path != corrupt,
            ),
        'Visual query failed or disclosed an ineligible result. $query',
      );
    }
    final visual = await search(
      'a red square in a video',
      FileKind.videos,
      true,
    );
    check(
      visual.hits.firstOrNull?.path == movie &&
          visual.hits.first.kind == 'frame',
      'The visual video result is missing.',
    );
    final combined = await search('a red square', FileKind.all, true);
    check(
      combined.hits.any((hit) => hit.path == alice) &&
          combined.hits.any((hit) => hit.path == movie),
      'The all-types query did not search both pictures and video.',
    );
    if (arguments.contains('--compare')) {
      final expected = [
        for (final hit in combined.hits) (hit.path, hit.kind, hit.first),
      ];
      for (final round in [0, 1]) {
        const order = [
          (false, false),
          (true, false),
          (false, true),
          (true, true),
        ];
        for (final (tree, decision) in round == 0 ? order : order.reversed) {
          final result = await worker.request<ContentResults>('search', (
            SearchSpec('a red square', tree: tree, decisionMaker: decision),
            true,
          ));
          final actual = [
            for (final hit in result.hits) (hit.path, hit.kind, hit.first),
          ];
          check(
            actual.toString() == expected.toString(),
            'Comparison changed judged media results.',
          );
          comparisons.add({
            'round': round + 1,
            'elapsedMs': result.elapsedMs,
            'encodingMs': result.queryEncodingMs,
            'lookupMs': result.lookupMs,
            ...result.retrieval,
          });
        }
      }
      check(
        comparisons.any((entry) => entry['decisionMakerState'] == 'cpu'),
        'The verified Windows Decision Maker runtime did not answer. $comparisons',
      );
    }
    final frame = await worker.request<Uint8List?>('preview', (
      movie,
      visual.hits.first.first,
    ));
    check(
      frame?.isNotEmpty == true,
      'Selected video frame could not be previewed.',
    );
    final photo = await worker.request<Uint8List?>('preview', (alice, null));
    check(photo?.isNotEmpty == true, 'Selected photo could not be previewed.');
    check(
      await worker.request<Uint8List?>('preview', (hidden, null)) == null,
      'Hidden photo preview should be blocked.',
    );
    if (withSound) {
      final sound = await search(
        'a series of electronic beeps',
        FileKind.audio,
        true,
      );
      check(
        status.soundFiles == 3 &&
            sound.hits.firstOrNull?.path == tone &&
            sound.hits.first.kind == 'sound' &&
            sound.hits.first.last > sound.hits.first.first,
        'A recording description did not resolve to a sound match. $status',
      );
    }
    final text = await search(
      'Wie trainiere ich einen jungen Hund?',
      FileKind.documents,
      true,
    );
    check(
      text.hits.firstOrNull?.path == document,
      'Text meaning search regressed.',
    );
    check(
      (await search('a red square', FileKind.photos, false)).hits.isEmpty,
      'The meaning flag did not stop visual results.',
    );
    await worker.close();
    const retired =
        ':422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898';
    const archivedPhrase = 'Archive sentinel 74398';
    final savedIndex = sqlite3.open(p.join(profile.path, 'content.sqlite'));
    try {
      savedIndex.execute(
        'UPDATE options SET value = value || ? WHERE name = ?',
        [retired, 'content-formats'],
      );
      if (withSound) {
        savedIndex.execute(
          'UPDATE document SET media_profile = media_profile || ? WHERE path = ?',
          [retired, recording],
        );
        savedIndex.execute(
          '''
          INSERT INTO passage(document_id, first, last, body, vector, vector_ready, kind)
          SELECT id, 0, 1000, ?, zeroblob(3072), 1, 'transcript'
          FROM document WHERE path = ?
        ''',
          [archivedPhrase, recording],
        );
        check(savedIndex.updatedRows == 1, 'Legacy fixture was not inserted.');
      }
    } finally {
      savedIndex.close();
    }
    worker = await ContentWorker.start(
      profile.path,
      runtime,
      [scope],
      [],
      readPowerLimit: () => false,
    );
    final reopened = await settle(worker);
    check(
      reopened.fileChecksDone == 0 &&
          reopened.recordings == coverage.recordings &&
          reopened.passages == status.passages &&
          reopened.pendingPassages == 0,
      'The upgrade should reuse saved vectors and ignore dormant transcripts.',
    );
    check(
      (await search(archivedPhrase, FileKind.all, false)).hits.isEmpty,
      'An archived transcript appeared in word search.',
    );
    check(
      (await search(
            'a red square',
            FileKind.photos,
            true,
          )).hits.firstOrNull?.path ==
          alice,
      'Saved visual vectors did not survive restart.',
    );
    await File(alice).delete();
    check(
      (await search(
        'a red square',
        FileKind.photos,
        true,
      )).hits.every((hit) => hit.path != alice),
      'A stale photo was returned before catalog reconciliation.',
    );
    await metadata.reconcile();
    await worker.request<void>('catalog', metadata.revision);
    check(
      (await settle(worker)).visualFiles == 3,
      'Catalog deletion was not applied.',
    );
    stdout.writeln(
      jsonEncode({
        'result': 'passed',
        'processor': status.activeProcessor,
        'visualProcessor': status.visualProcessor,
        'indexedVisualFiles': status.visualFiles,
        'indexedFilesByWords': status.files,
        'indexedFilesBySound': status.soundFiles,
        'preparationMs': scanTimer.elapsedMilliseconds,
        'stagesMs': status.stageMs,
        'queryMs': queryTimes,
        if (comparisons.isNotEmpty) 'modeComparisons': comparisons,
        'videoDecoder': status.videoDecoder,
      }),
    );
  } finally {
    await worker?.close();
    metadata.close();
    await fixture.delete(recursive: true);
  }
}
