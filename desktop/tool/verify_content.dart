import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:intelligent_local_search/content_catalog.dart';
import 'package:intelligent_local_search/content_source.dart';
import 'package:intelligent_local_search/content_worker.dart';
import 'package:intelligent_local_search/embedding_selection.dart';
import 'package:intelligent_local_search/gpu_embedding_worker.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void check(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

void writePdf(
  File file,
  List<String> pages, {
  String? paintedPage,
  int paddingBytes = 0,
}) {
  final commands = [
    for (final page in pages) 'BT /F1 14 Tf 50 720 Td ($page) Tj ET',
    if (paintedPage != null) paintedPage,
  ];
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Count ${commands.length} /Kids ['
        '${List.generate(commands.length, (index) => '${4 + index * 2} 0 R').join(' ')}] >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  for (final (index, stream) in commands.indexed) {
    objects.add(
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
      '/Resources << /Font << /F1 3 0 R >> >> /Contents ${5 + index * 2} 0 R >>',
    );
    objects.add('<< /Length ${stream.length} >>\nstream\n$stream\nendstream');
  }
  if (paddingBytes > 0) {
    objects.add(
      '<< /Length $paddingBytes >>\nstream\n${'X' * paddingBytes}\nendstream',
    );
  }
  final pdf = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (final (index, object) in objects.indexed) {
    offsets.add(pdf.length);
    pdf.writeln('${index + 1} 0 obj\n$object\nendobj');
  }
  final table = pdf.length;
  pdf.writeln('xref\n0 ${objects.length + 1}\n0000000000 65535 f ');
  for (final offset in offsets) {
    pdf.writeln('${offset.toString().padLeft(10, '0')} 00000 n ');
  }
  pdf.writeln('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>');
  pdf.writeln('startxref\n$table\n%%EOF');
  file.writeAsBytesSync(ascii.encode(pdf.toString()));
}

Future<ContentStatus> settle(
  ContentWorker worker, {
  Duration timeout = const Duration(milliseconds: 22500),
}) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < timeout) {
    final state = await worker.request<ContentStatus>('status');
    if (!state.busy &&
        state.clear?.stage != 'clearing' &&
        state.clear?.stage != 'resuming') {
      return state;
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  throw StateError('The fixture scan did not finish.');
}

Future<Map<String, int>> verifyFirstLaunch(
  Directory scratch,
  WindowsFiles platform,
  String runtime,
) async {
  final profile = Directory(p.join(scratch.path, 'fresh-profile'))
    ..createSync();
  final root = Directory(p.join(scratch.path, 'fresh-Übung'))..createSync();
  final early = File(p.join(root.path, 'animals.md'))
    ..writeAsStringSync(
      'Puppies benefit from positive reinforcement during obedience lessons.',
    );
  File(p.join(root.path, 'tail.txt')).writeAsStringSync(
    List.filled(
      90,
      'Clay deposits accumulated on the ocean floor.',
    ).join('\n\n'),
  );
  final scope = platform.select(root.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  ContentWorker? worker;
  final elapsed = Stopwatch()..start();
  try {
    metadata.configure([scope], prepareContents: true);
    final service = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = service;
    check(
      (await service.request<ContentStatus>('status')).enabled,
      'Setup did not enable file contents.',
    );
    await metadata.reconcile();
    check(
      await ContentCatalog.estimateChecks(
            p.join(profile.path, 'metadata.sqlite'),
            initialAfter: 0,
            initialEnd: 1 << 60,
            changeAfter: 0,
            changeEnd: 0,
          ) ==
          2,
      'The catalog estimate should include both text candidates and no folders.',
    );
    check(
      metadata
          .search(const SearchSpec('animals'))
          .files
          .any((file) => file.path == early.path),
      'The first-run filename result was missing.',
    );
    final firstName = elapsed.elapsedMilliseconds;
    await service.request<void>('catalog', metadata.revision);
    int? firstWords;
    int? firstMeaning;
    while (elapsed.elapsed < const Duration(seconds: 45)) {
      final status = await service.request<ContentStatus>('status');
      if (firstWords == null && status.files > 0) {
        final words = await service.request<ContentResults>('search', (
          const SearchSpec('positive reinforcement'),
          false,
        ));
        if (words.hits.any((hit) => hit.path == early.path)) {
          firstWords = elapsed.elapsedMilliseconds;
        }
      }
      if (status.meaningFiles > 0) {
        final meaning = await service.request<ContentResults>('search', (
          const SearchSpec('Wie trainiere ich einen jungen Hund?'),
          true,
        ));
        if (meaning.hits.any((hit) => hit.path == early.path)) {
          final after = await service.request<ContentStatus>('status');
          check(
            after.busy && after.pendingPassages > 0,
            'Meaning did not appear before the backlog finished.',
          );
          firstMeaning = elapsed.elapsedMilliseconds;
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 35));
    }
    check(
      firstWords != null && firstMeaning != null,
      'Early content results were missing.',
    );
    await service.request<void>('pause', true);
    final stopped = await settle(service);
    check(
      stopped.pendingPassages > 0,
      'The fixture needs pending embeddings to test resume.',
    );
    List<int> savedPassages() {
      final db = sqlite3.open(
        p.join(profile.path, 'content.sqlite'),
        mode: OpenMode.readOnly,
      );
      try {
        return [
          for (final row in db.select(
            "SELECT id FROM passage WHERE kind = 'text' ORDER BY id",
          ))
            row['id'] as int,
        ];
      } finally {
        db.close();
      }
    }

    final savedBeforeResume = savedPassages();
    await service.close();
    final reopened = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = reopened;
    check((await settle(reopened)).paused, 'Pause did not survive restart.');
    await reopened.request<void>('pause', false);
    final resumed = await settle(reopened);
    check(
      resumed.pendingPassages == 0 &&
          savedBeforeResume.isNotEmpty &&
          savedPassages().join(',') == savedBeforeResume.join(','),
      'Resume replaced or failed to finish saved passages. Rechecked ${resumed.checked} file(s), pending ${resumed.pendingPassages}.',
    );
    await reopened.request<void>('clear');
    await reopened.close();
    final disabled = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = disabled;
    check(
      await settle(disabled).then(
        (status) =>
            !status.enabled && status.files == 0 && status.passages == 0,
      ),
      'An explicit off setting was lost on restart.',
    );
    return {
      'filename': firstName,
      'words': firstWords!,
      'meaning': firstMeaning!,
    };
  } finally {
    await worker?.close();
    metadata.close();
  }
}

Future<void> verifyProcessors(String runtime, {required bool expectGpu}) async {
  final scratch = Directory.current.createTempSync('.verify-processors-');
  final platform = WindowsFiles();
  final root = Directory(p.join(scratch.path, 'corpus'))..createSync();
  File(p.join(root.path, 'animals.md')).writeAsStringSync(
    'Puppies benefit from positive reinforcement during obedience lessons.',
  );
  const passages = [
    'Weather balloons carry instruments to record pressure and temperature.',
    'Electric buses and dedicated cycling lanes serve commuters downtown.',
    'Sedimentary layers preserve the character of a prehistoric ocean.',
    'A string quartet rehearsed the final movement ahead of the concert.',
  ];
  for (var index = 0; index < 39; index++) {
    File(p.join(root.path, 'notes-$index.txt')).writeAsStringSync(
      passages.map((text) => 'Observation $index. $text').join('\n\n'),
    );
  }
  final scope = platform.select(root.path, includeHidden: false);
  final measures = <String, (ContentStatus, int)>{};
  try {
    for (final processor in ['cpu', 'gpu']) {
      final profile = Directory(p.join(scratch.path, processor))..createSync();
      final metadata = MetadataSession(
        p.join(profile.path, 'metadata.sqlite'),
        platform,
      );
      ContentWorker? worker;
      try {
        metadata.configure([scope]);
        await metadata.reconcile();
        worker = await ContentWorker.start(profile.path, runtime, [scope], []);
        await worker.request<void>('processor', processor);
        final elapsed = Stopwatch()..start();
        await worker.request<void>('enable');
        final status = await settle(
          worker,
          timeout: const Duration(seconds: 90),
        );
        elapsed.stop();
        check(
          status.passages == 157 && status.pendingPassages == 0,
          'Incomplete corpus in $processor mode: $status',
        );
        for (final query in [
          'Wie trainiere ich einen jungen Hund?',
          'كيف أدرب جروًا صغيرًا؟',
        ]) {
          final result = await worker.request<ContentResults>('search', (
            SearchSpec(query),
            true,
          ));
          check(
            result.meaning && result.hits.first.path.endsWith('animals.md'),
            'The top result changed in $processor mode.',
          );
        }
        measures[processor] = (status, elapsed.elapsedMilliseconds);
      } finally {
        await worker?.close();
        metadata.close();
      }
    }
    final (cpu, _) = measures['cpu']!;
    final (gpu, _) = measures['gpu']!;
    check(
      cpu.cpuPassages == cpu.passages && cpu.gpuPassages == 0,
      'CPU override sent work to GPU.',
    );
    if (expectGpu) {
      check(
        gpu.gpuPassages == gpu.passages && gpu.cpuPassages == 0,
        'The GPU did not finish the corpus: ${gpu.processorNote}',
      );
    } else {
      check(
        gpu.activeProcessor == 'CPU' &&
            gpu.cpuPassages == gpu.passages &&
            gpu.gpuPassages == 0 &&
            gpu.processor == 'gpu' &&
            gpu.processorNote != null,
        'The unavailable GPU did not fall back to CPU.',
      );
    }
    print(
      jsonEncode({
        'verified': true,
        'gpuExpected': expectGpu,
        for (final entry in measures.entries)
          entry.key: {
            'adapter': entry.value.$1.activeProcessor,
            'deviceStatus': entry.value.$1.processorNote,
            'passages': entry.value.$1.passages,
            'encodeMs': entry.value.$1.stageMs['encode'],
            'wallMs': entry.value.$2,
          },
      }),
    );
  } finally {
    scratch.deleteSync(recursive: true);
  }
}

Future<void> verifyCuda(String runtime, String fallbackRuntime) async {
  final scratch = Directory.current.createTempSync('.verify-cuda-');
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final root = Directory(p.join(scratch.path, 'corpus'))..createSync();
  final puppy = File(p.join(root.path, 'animals.md'))
    ..writeAsStringSync(
      'Puppies benefit from positive reinforcement during obedience lessons.',
    );
  final platform = WindowsFiles();
  final scope = platform.select(root.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  ContentWorker? worker;
  final results = <String, Object>{};
  Future<void> checkMeaning(ContentWorker service) async {
    for (final query in [
      'Wie trainiere ich einen jungen Hund?',
      'كيف أدرب جروًا صغيرًا؟',
      'How should I teach my young dog to obey?',
    ]) {
      final matches = await service.request<ContentResults>('search', (
        SearchSpec(query),
        true,
      ));
      check(
        matches.meaning && matches.hits.firstOrNull?.path == puppy.path,
        'The expected meaning result was not found for $query.',
      );
    }
  }

  try {
    metadata.configure([scope]);
    await metadata.reconcile();
    var service = worker = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    await service.request<void>('processor', 'cpu');
    await service.request<void>('enable');
    check(
      (await settle(service)).cpuPassages == 1,
      'Expected one existing CPU vector.',
    );
    final other = File(p.join(root.path, 'notes.txt'));
    other.writeAsStringSync(
      List.generate(
        120,
        (i) =>
            'Observation $i. Sedimentary layers preserve the character of a prehistoric ocean.',
      ).join('\n\n'),
    );
    await metadata.reconcile();
    final elapsed = Stopwatch()..start();
    await service.request<void>('processor', 'cuda');
    await service.request<void>('catalog', metadata.revision);
    final indexed = await settle(service, timeout: const Duration(seconds: 60));
    elapsed.stop();
    check(
      indexed.cudaPassages == 121 && indexed.pendingPassages == 0,
      'CUDA did not finish its separate vector profile: $indexed',
    );
    check(
      !indexed.checkingFiles &&
          indexed.fileChecksDone == 1 &&
          indexed.fileChecksTotal == 1 &&
          indexed.passages == 121,
      'The CUDA backlog must include saved passages without counting them as file checks.',
    );
    check(
      indexed.cpuPassages == 1,
      'CUDA indexing must leave the CPU vectors alone.',
    );
    await checkMeaning(service);
    results['cudaIndexMs'] = elapsed.elapsedMilliseconds;
    results['cudaEncodeMs'] = indexed.stageMs['encode']!;
    results['cudaPassages'] = indexed.cudaPassages;
    await service.close();

    service = worker = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    final resumed = await settle(service);
    check(
      resumed.processor == 'cuda' &&
          resumed.cudaPassages == 0 &&
          resumed.pendingPassages == 0,
      'CUDA work or preference was lost on restart.',
    );
    await checkMeaning(service);
    other.writeAsStringSync(
      'New archive code CUDA-55798. The project is complete.',
    );
    await metadata.reconcile();
    await service.request<void>('catalog', metadata.revision);
    final edited = await settle(service);
    check(
      edited.cudaPassages == 1 && edited.passages == 2,
      'An edit should replace only the changed document in the CUDA profile.',
    );

    await service.request<void>('processor', 'cpu');
    final cpu = await settle(service);
    check(
      cpu.cpuPassages == 1 && cpu.cudaPassages == 1,
      'Switching to CPU should reuse the original vector and encode only the changed one.',
    );
    await checkMeaning(service);
    await service.request<void>('processor', 'cuda');
    check(
      (await settle(service)).cudaPassages == 1,
      'Switching back to CUDA regenerated completed vectors.',
    );
    await service.close();

    service = worker = await ContentWorker.start(
      profile.path,
      fallbackRuntime,
      [scope],
      [],
    );
    await settle(service);
    await checkMeaning(service);
    final fallback = await settle(service);
    check(
      fallback.processor == 'cuda' &&
          fallback.activeProcessor == 'CPU' &&
          fallback.processorNote!.contains('missing-runtime'),
      'Unavailable CUDA assets should fall back to the existing CPU profile.',
    );
    results['fallback'] = fallback.processorNote!;
    print(jsonEncode(results));
  } finally {
    await worker?.close();
    metadata.close();
    scratch.deleteSync(recursive: true);
  }
}

bool Function() simulatedPowerLimit(String marker) =>
    () => File(marker).existsSync();

Future<void> verifyCudaPower(String runtime) async {
  final scratch = Directory.current.createTempSync('.verify-cuda-power-');
  final platform = WindowsFiles();
  final root = Directory(p.join(scratch.path, 'corpus'))..createSync();
  const subjects = [
    'Climate scientists set up independent measuring stations across the valley.',
    'Electric buses and bicycle lanes help commuters travel without private cars.',
    'Ocean currents move heat away from the equator and toward the poles.',
    'Farmers track the amount of water held in the soil during each season.',
  ];
  for (var file = 0; file < 5; file++) {
    File(p.join(root.path, 'notes-$file.txt')).writeAsStringSync(
      List.generate(
        120,
        (i) => [
          'Observation $file-$i.',
          ...List.generate(
            1 + i % 4,
            (j) => subjects[(i + j) % subjects.length],
          ),
        ].join(' '),
      ).join('\n\n'),
    );
  }
  final scope = platform.select(root.path, includeHidden: false);
  try {
    for (final (mode, largest) in [
      ('quiet', 16),
      ('balanced', 16),
      ('full', 32),
    ]) {
      final profile = Directory(p.join(scratch.path, mode))..createSync();
      final metadata = MetadataSession(
        p.join(profile.path, 'metadata.sqlite'),
        platform,
      );
      ContentWorker? worker;
      try {
        metadata.configure([scope]);
        await metadata.reconcile();
        final service = worker = await ContentWorker.start(
          profile.path,
          runtime,
          [scope],
          [],
        );
        await service.request<void>('processor', 'cuda');
        await service.request<void>('cuda-power', mode);
        final elapsed = Stopwatch()..start();
        await service.request<void>('enable');
        final status = await settle(
          service,
          timeout: const Duration(seconds: 90),
        );
        elapsed.stop();
        check(
          !status.cudaPausedForPower,
          'CUDA indexing is waiting for AC power.',
        );
        check(
          status.cudaPassages == 600 &&
              status.pendingPassages == 0 &&
              status.cudaLargestBatch == largest &&
              (status.cudaPacingMs == 0) == (mode == 'full'),
          'Unexpected CUDA work or scheduling for $mode: $status',
        );
        print(
          jsonEncode({
            'mode': mode,
            'passages': status.cudaPassages,
            'wallMs': elapsed.elapsedMilliseconds,
            'encodingMs': status.stageMs['encode'],
            'pacingMs': status.cudaPacingMs,
            'largestBatch': status.cudaLargestBatch,
          }),
        );
        await service.close();
        final marker = File(p.join(profile.path, 'battery-test'));
        if (mode == 'full') marker.createSync();
        final reopened = worker = await ContentWorker.start(
          profile.path,
          runtime,
          [scope],
          [],
          readPowerLimit: mode == 'full'
              ? simulatedPowerLimit(marker.path)
              : null,
        );
        final saved = await settle(reopened);
        check(
          saved.cudaPower.name == mode &&
              saved.cudaPassages == 0 &&
              saved.pendingPassages == 0,
          'The CUDA mode or saved vectors did not survive restart.',
        );
        if (mode == 'full') {
          File(
            p.join(root.path, 'new-notes.txt'),
          ).writeAsStringSync('A new recording describes a coastal village.');
          await metadata.reconcile();
          await reopened.request<void>('catalog', metadata.revision);
          final onBattery = await settle(reopened);
          check(
            onBattery.cudaPausedForPower &&
                onBattery.passages == 600 &&
                onBattery.cudaPassages == 0,
            'The battery override should pause new work even in Full power.',
          );
          final query = await reopened.request<ContentResults>('search', (
            const SearchSpec('How can I travel to work without a car?'),
            true,
          ));
          check(
            query.meaning,
            'Foreground meaning queries should still work on battery.',
          );
          await reopened.request<void>('cuda-batch', 64);
          final larger = await reopened.request<ContentStatus>('status');
          check(
            larger.cudaFullBatch == 64 && larger.cudaBatchLimit == 64,
            'The larger batch should take effect while work is pending.',
          );
          marker.deleteSync();
          final deadline = DateTime.now().add(const Duration(seconds: 30));
          while (true) {
            final resumed = await reopened.request<ContentStatus>('status');
            if (!resumed.busy &&
                !resumed.cudaPausedForPower &&
                resumed.cudaPassages == 1) {
              break;
            }
            check(
              DateTime.now().isBefore(deadline),
              'CUDA did not resume on restored AC.',
            );
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          print(
            'Simulated battery pause, foreground CUDA query and automatic AC resume passed.',
          );
          final bulk = File(p.join(root.path, 'new-bulk.txt'))
            ..writeAsStringSync(
              List.generate(
                145,
                (i) => 'New observation $i. ${subjects[i % subjects.length]}',
              ).join('\n\n'),
            );
          await metadata.reconcile();
          await reopened.request<void>('catalog', metadata.revision);
          final upToDate = await settle(
            reopened,
            timeout: const Duration(seconds: 45),
          );
          check(
            upToDate.cudaLargestBatch == 64 &&
                (upToDate.cudaLastBatch ?? 0) > 0 &&
                upToDate.cudaPassages == 146 &&
                upToDate.pendingPassages == 0,
            'CUDA should encode new work with the selected batch and reuse existing vectors.',
          );
          await reopened.close();
          final last = worker = await ContentWorker.start(
            profile.path,
            runtime,
            [scope],
            [],
          );
          final persisted = await settle(last);
          check(
            persisted.cudaFullBatch == 64 &&
                persisted.cudaPassages == 0 &&
                persisted.pendingPassages == 0,
            'CUDA batch selection and vectors should survive restart.',
          );
          bulk.deleteSync();
          print('The packaged CUDA worker used and saved a 64-passage limit.');
        }
      } finally {
        await worker?.close();
        metadata.close();
      }
    }
  } finally {
    scratch.deleteSync(recursive: true);
  }
}

Future<void> verifyEmbeddingSelection(String runtime) async {
  final scratch = Directory.current.createTempSync('.verify-selection-');
  final root = Directory(p.join(scratch.path, 'corpus'))..createSync();
  final first = Directory(p.join(root.path, 'Selected'))..createSync();
  final second = Directory(p.join(root.path, 'Selected sibling'))..createSync();
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final original = File(p.join(first.path, 'Original.txt'))
    ..writeAsStringSync('Orchids grow on trees in tropical rain forests.');
  final deferred = File(p.join(second.path, 'Deferred.txt'))
    ..writeAsStringSync('Desert cactus plants store water inside their stems.');
  File(
    p.join(first.path, 'Photo.png'),
  ).writeAsStringSync('invalid image fixture');
  final platform = WindowsFiles();
  final scope = platform.select(root.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  ContentWorker? worker;
  final firstSelection = EmbeddingSelection(
    roots: [first.path],
    types: [EmbeddingFileType.documents],
  );
  try {
    metadata.configure([scope]);
    await metadata.reconcile();
    final service = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = service;
    await service.request<void>('processor', 'cpu');
    await service.request<void>('embedding-selection', firstSelection);
    try {
      await service.request<void>(
        'embedding-selection',
        EmbeddingSelection(roots: [scratch.path]),
      );
      throw ArgumentError('The worker accepted an unapproved location.');
    } on StateError catch (error) {
      check(
        error.message ==
            'Choose folders within your approved search locations.',
        'The location must be rejected against the saved search scope.',
      );
    }
    await service.request<void>('enable');
    var status = await settle(service);
    check(
      status.files == 1 && status.meaningFiles == 1 && status.checked == 1,
      'The first selection must check only the document in that folder.',
    );
    final catalogTotals = await ContentCatalog.countFiles(
      p.join(profile.path, 'metadata.sqlite'),
      selection: firstSelection,
    );
    check(
      catalogTotals.documents == 1 && catalogTotals.photos == 0,
      'The denominator must use the active folder and type.',
    );
    check(
      metadata.search(const SearchSpec('Deferred')).files.single.path ==
          deferred.path,
      'Filename search must still cover sibling folders.',
    );
    await service.request<void>(
      'embedding-selection',
      EmbeddingSelection(
        roots: [second.path],
        types: [EmbeddingFileType.documents],
      ),
    );
    status = await settle(service);
    check(
      status.files == 1 && status.meaningFiles == 1 && status.checked == 1,
      'The counters must follow the new folder.',
    );
    final hits = await service.request<ContentResults>('search', (
      const SearchSpec('tropical rain forests'),
      false,
    ));
    check(
      hits.hits.any((hit) => hit.path == original.path),
      'Previously prepared content must stay searchable.',
    );
    final encoded = status.cpuPassages;
    await service.request<void>('embedding-selection', firstSelection);
    check(
      (await settle(service)).cpuPassages == encoded,
      'Reselecting a folder must reuse unchanged vectors.',
    );
    await service.close();
    final reopened = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = reopened;
    status = await settle(reopened);
    check(
      status.embeddingSelection.preference == firstSelection.preference &&
          status.meaningFiles == 1 &&
          status.cpuPassages == 0,
      'The selection and both saved embeddings must survive restart. '
      'Expected ${firstSelection.preference}, got ${status.embeddingSelection.preference} '
      'with ${status.meaningFiles} ready and ${status.cpuPassages} newly encoded.',
    );
    final arrived = File(p.join(first.path, 'Arrived.txt'))
      ..writeAsStringSync('A new train arrives at the station before noon.');
    File(
      p.join(second.path, 'Delayed.txt'),
    ).writeAsStringSync('An excluded job for this selection.');
    await metadata.refreshFiles({
      arrived.path,
      p.join(second.path, 'Delayed.txt'),
    });
    await reopened.request<void>('catalog', metadata.revision);
    status = await settle(reopened);
    check(
      status.checked == 1 && status.meaningFiles == 2,
      'New catalog changes must also respect the saved selection.',
    );
    await reopened.request<void>(
      'embedding-selection',
      const EmbeddingSelection(types: [EmbeddingFileType.documents]),
    );
    status = await settle(reopened);
    check(
      status.meaningFiles == 4 && status.cpuPassages == 2,
      'Expanding to all locations must process the deferred file and reuse saved vectors.',
    );
    print(
      'Embedding selection, restart, incremental changes and saved vector reuse passed.',
    );
    if (File(p.join(runtime, 'cuda', 'llama-server.exe')).existsSync()) {
      await reopened.request<void>(
        'embedding-selection',
        EmbeddingSelection(
          roots: [second.path],
          types: [EmbeddingFileType.documents],
        ),
      );
      await reopened.request<void>('processor', 'cuda');
      status = await settle(reopened, timeout: const Duration(seconds: 45));
      check(
        status.cudaPassages == 2 && status.meaningFiles == 2,
        'Scoped CUDA vectors must become searchable with older CPU vectors present.',
      );
      for (final (query, expected) in [
        ('Orchids grow on trees in tropical rainforest', original.path),
        (
          'Desert cactus plants store moisture inside their stems',
          deferred.path,
        ),
      ]) {
        final result = await reopened.request<ContentResults>('search', (
          SearchSpec(query),
          true,
        ));
        check(
          result.hits.any((hit) => hit.path == expected && !hit.words),
          'The restricted preview must search both saved CPU and CUDA evidence.',
        );
      }
      print('Scoped CUDA and saved CPU semantic results passed.');
    }
  } finally {
    await worker?.close();
    metadata.close();
    scratch.deleteSync(recursive: true);
  }
}

Future<void> verifyLargeDocuments(String runtime) async {
  final scratch = Directory.current.createTempSync('.verify-pdf-vision-');
  final corpus = Directory(p.join(scratch.path, 'corpus'))..createSync();
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final pdf = File(p.join(corpus.path, 'mixed.pdf'));
  writePdf(
    pdf,
    ['Harbors and freight rail move containers.'],
    paintedPage: '1 0 0 rg 140 224 320 320 re f',
    paddingBytes: 13 * 1024 * 1024,
  );
  final text = File(
    p.join(corpus.path, 'long.txt'),
  )..writeAsStringSync('${' ' * (600 * 1024)}\nLast visible marker ZORB928.\n');
  File(p.join(corpus.path, 'broken.pdf'))
    ..writeAsStringSync('broken PDF input');
  final denied = File(p.join(corpus.path, 'denied.pdf'));
  writePdf(denied, ['Protected fixture text.']);
  final identity = await Process.run('whoami.exe', [
    '/user',
    '/fo',
    'csv',
    '/nh',
  ]);
  final sid = RegExp(
    r'S-1-\d+(?:-\d+)+',
  ).firstMatch(identity.stdout as String)!.group(0);
  final permission = await Process.run('icacls.exe', [
    denied.path,
    '/deny',
    '*$sid:(RD)',
  ]);
  check(permission.exitCode == 0, 'Could not set the fixture ACL.');
  final windows = WindowsFiles();
  final scope = windows.select(corpus.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    windows,
  );
  ContentWorker? worker;
  try {
    check(
      !windows.canRead(denied.path, isDirectory: false),
      'The fixture must deny content reads.',
    );
    check(
      pdf.lengthSync() > 12 * 1024 * 1024 && text.lengthSync() > 512 * 1024,
      'Test files must exceed their old size cutoffs.',
    );
    metadata.configure([scope]);
    await metadata.reconcile();
    check(
      await metadata.mergeNativeSnapshot(scope, (_) async* {
        yield (path: denied.path, isDirectory: false, modified: 0, bytes: 42);
      }),
      'Metadata-only filenames must enter the catalog.',
    );
    final service = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = service;
    await service.request<void>('processor', 'cpu');
    await service.request<void>('enable');
    final status = await settle(service, timeout: const Duration(seconds: 90));
    check(
      status.files == 2 &&
          status.meaningFiles == 2 &&
          status.preparationOutcomes['pdf-page-embedded'] == 1,
      'Expected text and visual PDF evidence: ${status.preparationOutcomes}.',
    );
    check(
      status.preparationOutcomes['pdf-invalid'] == 1 &&
          status.preparationOutcomes['source-unavailable'] == 1,
      'The export must distinguish malformed PDF and permission errors: ${status.preparationOutcomes}.',
    );
    final visual = await service.request<ContentResults>('search', (
      const SearchSpec(
        'a red square on a white page',
        kind: FileKind.documents,
        extension: 'pdf',
      ),
      true,
    ));
    check(
      visual.hits.any(
        (hit) =>
            hit.path == pdf.path && hit.kind == 'pdf-page' && hit.first == 2,
      ),
      'A natural-language visual query must find PDF page 2.',
    );
    final words = await service.request<ContentResults>('search', (
      const SearchSpec('ZORB928'),
      false,
    ));
    check(
      words.hits.single.path == text.path && words.hits.single.first == 2,
      'Read text beyond the old byte cutoff and keep the original line number.',
    );
    await service.close();

    final databasePath = p.join(profile.path, 'content.sqlite');
    final database = sqlite3.open(databasePath);
    final textBefore = database
        .select(
          "SELECT id FROM passage WHERE kind = 'text' AND body LIKE 'Harbors%'",
        )
        .single['id'];
    database.execute("UPDATE document SET media_profile = '' WHERE path = ?", [
      pdf.path,
    ]);
    database.execute("DELETE FROM passage WHERE kind = 'pdf-page'");
    database.execute(
      "UPDATE options SET value = 'old-preview' WHERE name = 'content-formats'",
    );
    database.close();
    final reopened = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = reopened;
    final upgraded = await settle(
      reopened,
      timeout: const Duration(seconds: 90),
    );
    check(
      upgraded.preparationOutcomes['pdf-page-embedded'] == 1 &&
          upgraded.cpuPassages == 0,
      'The upgrade must add page images without re-embedding saved text.',
    );
    final proof = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    try {
      check(
        proof
                .select(
                  "SELECT id FROM passage WHERE kind = 'text' AND body LIKE 'Harbors%'",
                )
                .single['id'] ==
            textBefore,
        'Adding PDF images must preserve the existing text passage identity.',
      );
    } finally {
      proof.close();
    }
    print(
      'Large PDFs and text, visual page search, ACL outcomes, and saved embedding upgrade passed.',
    );
  } finally {
    await worker?.close();
    metadata.close();
    await Process.run('icacls.exe', [denied.path, '/remove:d', '*$sid']);
    scratch.deleteSync(recursive: true);
  }
}

Future<void> verifyDocumentCoverage(
  String runtimeDirectory, {
  String processor = 'cpu',
}) async {
  final runtime = p.absolute(runtimeDirectory);
  const lastPdfPage = 1001;
  const pdfMarker = 'ZORB1001';
  final scratch = Directory.current.createTempSync(
    '.verify-document-coverage-',
  );
  final corpus = Directory(p.join(scratch.path, 'corpus'))..createSync();
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final pdf = File(p.join(corpus.path, 'extended.pdf'));
  writePdf(pdf, [
    for (var page = 1; page < lastPdfPage; page++)
      'Shipping schedule entry for dock $page.',
    'Hummingbirds prefer tubular flowers rich in nectar. $pdfMarker.',
  ]);
  final broken = File(p.join(corpus.path, 'malformed.pdf'))
    ..writeAsStringSync('broken');
  final source = ContentSource.extensions;
  final fixture = [
    for (var i = 1; i < 500; i++)
      'Line $i. ${List.filled(43, 'Fülltext 📝').join(' ')}',
    'Late multilingual appendix ZORB500.',
  ].join('\r\n');
  final utf8File = File(p.join(scratch.path, 'appendix.txt'))
    ..writeAsStringSync('\ufeff$fixture');
  final utf16File = File(p.join(scratch.path, 'appendix-utf16.txt'))
    ..writeAsBytesSync([
      0xff,
      0xfe,
      for (final unit in fixture.codeUnits) ...[unit & 0xff, unit >> 8],
    ]);
  final extractor = await ContentExtractor.start(p.join(runtime, 'pdfium.dll'));
  try {
    final dense = File(p.join(scratch.path, 'dense-page.pdf'));
    writePdf(
      dense,
      [],
      paintedPage: [
        'BT /F1 5 Tf 30 750 Td',
        for (var line = 0; line < 120; line++)
          '(${'dense reference wording ' * 7}) Tj 0 -5 Td',
        '(DENSE-PAGE-TAIL-505) Tj ET',
      ].join('\n'),
    );
    DocumentCursor? denseCursor;
    var foundDenseTail = false;
    do {
      final slice = await extractor.read(
        dense.path,
        false,
        cancelled: () => false,
        cursor: denseCursor,
      );
      check(slice.opened, 'The dense PDF must open.');
      foundDenseTail =
          foundDenseTail ||
          slice.passages.any(
            (p) => p.first == 1 && p.text.contains('DENSE-PAGE-TAIL-505'),
          );
      denseCursor = slice.next;
    } while (denseCursor != null);
    check(
      foundDenseTail,
      'Text at the end of one dense page must remain available.',
    );
    for (final text in [utf8File, utf16File]) {
      DocumentCursor? cursor;
      var batches = 0;
      ContentPassage? marker;
      do {
        final batch = await extractor.read(
          text.path,
          false,
          cancelled: () => false,
          cursor: cursor,
        );
        check(batch.opened, 'The fixture must open.');
        final next = batch.next;
        if (next != null)
          check(
            next.offset > (cursor?.offset ?? 0),
            'The text cursor must advance.',
          );
        cursor = next;
        batches++;
        marker ??= batch.passages
            .where((passage) => passage.text.contains('ZORB500'))
            .firstOrNull;
      } while (cursor != null);
      check(
        batches > 1 && marker?.last == 500,
        'The late text must keep its original line locator.',
      );
    }
  } finally {
    await extractor.close();
  }
  final platform = WindowsFiles();
  final scope = platform.select(corpus.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  ContentWorker? worker;
  try {
    check(source.contains('.pdf'), 'PDFs must be eligible.');
    metadata.configure([scope]);
    await metadata.reconcile();
    final first = await ContentWorker.start(profile.path, runtime, [scope], []);
    worker = first;
    await first.request<void>('processor', processor);
    if (processor == 'cuda') await first.request<void>('cuda-power', 'full');
    await first.request<void>('enable');
    final seen = Stopwatch()..start();
    while ((await first.request<ContentStatus>('status')).pendingDocuments ==
        0) {
      check(
        seen.elapsed < const Duration(seconds: 12),
        'A partial checkpoint must be observable.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    await first.request<void>('pause', true);
    await first.close();
    final restarted = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    worker = restarted;
    check(
      (await settle(restarted)).pendingDocuments == 1,
      'The queued document must survive restart.',
    );
    await restarted.request<void>('pause', false);
    final status = await settle(restarted, timeout: const Duration(minutes: 5));
    check(
      status.pendingDocuments == 0 && status.incompleteDocuments == 1,
      'Only the invalid PDF should be incomplete.',
    );
    check(status.pendingPassages == 0, 'All extracted text must be embedded.');
    final saved = sqlite3.open(
      p.join(profile.path, 'content.sqlite'),
      mode: OpenMode.readOnly,
    );
    try {
      final indexedPages = saved
          .select(
            '''
        SELECT count(DISTINCT first) AS pages FROM passage p
        JOIN document d ON d.id = p.document_id WHERE d.path = ?
          AND (p.vector_ready = 1 OR p.cuda_ready = 1)
      ''',
            [pdf.path],
          )
          .single['pages'];
      check(
        indexedPages == lastPdfPage,
        'Every PDF page must have a saved vector.',
      );
    } finally {
      saved.close();
    }
    final words = await restarted.request<ContentResults>('search', (
      const SearchSpec(pdfMarker),
      false,
    ));
    check(
      words.hits.any((hit) => hit.path == pdf.path && hit.first == lastPdfPage),
      'Word search missed PDF page $lastPdfPage.',
    );
    final meaning = await restarted.request<ContentResults>('search', (
      const SearchSpec(
        'Which birds are attracted to flowers with tubular blossoms?',
      ),
      true,
    ));
    check(
      meaning.hits.any(
        (hit) => hit.path == pdf.path && hit.first == lastPdfPage,
      ),
      'Meaning search missed PDF page $lastPdfPage.',
    );
    final target = words.hits.firstWhere((hit) => hit.path == pdf.path);
    final preview = await restarted.request<(int, Uint8List?)?>('pdf-preview', (
      pdf.path,
      lastPdfPage,
      target.modified ~/ 1000,
      target.size,
    ));
    check(
      preview?.$1 == lastPdfPage && preview?.$2?.first == 137,
      'The last page must render as a PNG.',
    );
    check(
      await restarted.request<Object?>('pdf-preview', (
            pdf.path,
            lastPdfPage,
            target.modified ~/ 1000,
            target.size + 1,
          )) ==
          null,
      'A stale file identity must suppress the preview.',
    );
    final logs = status.recentPreparationEvents;
    check(
      logs.any((event) => event['event'] == 'pdf-invalid'),
      'The invalid PDF must appear in the export.',
    );
    check(
      !jsonEncode(logs).contains(broken.path) &&
          !jsonEncode(logs).contains(pdfMarker),
      'Logs must omit paths and text.',
    );
    await restarted.close();
    worker = await ContentWorker.start(profile.path, runtime, [scope], []);
    check(
      (await settle(worker)).recentPreparationEvents.any(
        (event) => event['event'] == 'pdf-invalid',
      ),
      'Preparation failures must remain available after reopening.',
    );
    print(
      jsonEncode({
        'passed': true,
        'pdfWordsPage': lastPdfPage,
        'pdfMeaningPage': lastPdfPage,
        'processor': status.activeProcessor,
        'lastTextLine': 500,
        'persistedFailure': 'pdf-invalid',
      }),
    );
  } finally {
    await worker?.close();
    metadata.close();
    scratch.deleteSync(recursive: true);
  }
}

Future<void> main(List<String> arguments) async {
  if (arguments.length == 2 && arguments[0] == '--document-coverage') {
    await verifyDocumentCoverage(arguments[1]);
    return;
  }
  if (arguments.length == 2 && arguments[0] == '--document-coverage-cuda') {
    await verifyDocumentCoverage(arguments[1], processor: 'cuda');
    return;
  }
  if (arguments.length == 2 && arguments[0] == '--large-documents') {
    await verifyLargeDocuments(arguments[1]);
    return;
  }
  if (arguments.length == 2 && arguments[0] == '--selection') {
    await verifyEmbeddingSelection(arguments[1]);
    return;
  }
  if (arguments.length == 2 && arguments[0] == '--cuda-power') {
    await verifyCudaPower(p.absolute(arguments[1]));
    return;
  }
  if (arguments.length == 3 && arguments[0] == '--cuda') {
    await verifyCuda(arguments[1], arguments[2]);
    return;
  }
  if (arguments.length == 2 && arguments[0] == '--processors') {
    await verifyProcessors(
      arguments[1],
      expectGpu: File(p.join(arguments[1], gpuWorkerFile)).existsSync(),
    );
    return;
  }
  if (arguments.length != 1) {
    throw ArgumentError(
      'Pass the Windows preview directory with its bundled model.',
    );
  }
  final scratch = Directory.current.createTempSync('.verify-content-');
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final root = Directory(p.join(scratch.path, 'corpus'))..createSync();
  final allowed = Directory(p.join(root.path, 'projects'))..createSync();
  final excluded = Directory(p.join(allowed.path, 'excluded'))..createSync();
  final second = Directory(p.join(scratch.path, 'second-location'))
    ..createSync();
  final outside = Directory(p.join(scratch.path, 'outside'))..createSync();
  final report = File(p.join(allowed.path, 'manual.pdf'));
  writePdf(report, [
    'Photosynthesis transforms sunlight into chemical energy in plant leaves.',
    'Bicycle lanes and electric buses offer reliable alternatives to private motor vehicles.',
  ]);
  final text = File(p.join(allowed.path, 'notes.txt'))
    ..writeAsStringSync(
      'This is a test document.\n\nFallnummer ZELT-8845 steht im Abnahmeprotokoll.\n',
    );
  File(p.join(second.path, 'animals.md')).writeAsStringSync(
    'Puppies benefit from positive reinforcement during obedience lessons.',
  );
  File(
    p.join(excluded.path, 'private.txt'),
  ).writeAsStringSync('SCOPESECRET351');
  final hidden = File(p.join(allowed.path, 'hidden.txt'))
    ..writeAsStringSync('HIDDENSECRET351');
  final attribute = await Process.run('attrib.exe', ['+h', hidden.path]);
  check(attribute.exitCode == 0, 'Could not set the fixture hidden bit.');
  File(p.join(outside.path, 'private.txt')).writeAsStringSync('SCOPESECRET351');

  final platform = WindowsFiles();
  final approved = platform.select(root.path, includeHidden: false);
  final secondScope = platform.select(second.path, includeHidden: false);
  final blocked = platform.select(excluded.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  ContentWorker? worker;
  try {
    metadata.configure([approved, secondScope], exclusions: [blocked]);
    await metadata.reconcile();
    final service = await ContentWorker.start(
      profile.path,
      arguments[0],
      [approved, secondScope],
      [blocked],
    );
    worker = service;
    check(!(await settle(service)).enabled, 'Content search needs consent.');
    await service.request<void>('enable');
    final indexed = await settle(service);
    check(
      indexed.files == 3 && indexed.passages == 5 && indexed.skipped == 0,
      indexed.toString(),
    );
    final timings = <String, int>{'index': indexed.elapsedMs};
    final pdf = await service.request<ContentResults>('search', (
      const SearchSpec('Wie kann ich ohne Auto durch die Stadt fahren?'),
      true,
    ));
    check(
      pdf.meaning &&
          pdf.hits.first.path == report.path &&
          pdf.hits.first.first == 2,
      'Natural language search should reach the correct PDF page.',
    );
    timings['semantic'] = pdf.elapsedMs;
    final genuinelySemantic = await service.request<ContentResults>('search', (
      const SearchSpec('Wie trainiere ich einen jungen Hund?'),
      true,
    ));
    check(
      genuinelySemantic.meaning &&
          genuinelySemantic.hits.first.path.endsWith('animals.md'),
      'German query should retrieve the English puppy passage.',
    );
    final arabic = await service.request<ContentResults>('search', (
      const SearchSpec('كيف أدرب جروًا صغيرًا؟'),
      true,
    ));
    check(
      arabic.hits.first.path.endsWith('animals.md'),
      'Arabic query should retrieve the English puppy passage.',
    );
    final unrelated = await service.request<ContentResults>('search', (
      const SearchSpec('quantum chromodynamics scattering amplitudes'),
      true,
    ));
    check(
      unrelated.hits.isEmpty,
      'An unrelated query returned content evidence.',
    );
    final only = await service.request<ContentResults>('search', (
      const SearchSpec('Wie trainiere ich einen jungen Hund?'),
      false,
    ));
    check(
      only.hits.isEmpty,
      'The meaning-only fixture must be absent in words mode.',
    );
    final exact = await service.request<ContentResults>('search', (
      const SearchSpec('ZELT-8845'),
      false,
    ));
    check(
      exact.hits.first.path == text.path && exact.hits.first.first == 3,
      'Wrong line for exact identifier.',
    );
    timings['words'] = exact.elapsedMs;
    for (final spec in [
      SearchSpec('ZELT-8845', directory: second.path),
      const SearchSpec('ZELT-8845', kind: FileKind.photos),
      const SearchSpec('ZELT-8845', extension: '.pdf'),
      const SearchSpec('ZELT-8845', minimumBytes: 10000),
      SearchSpec('ZELT-8845', modifiedSince: DateTime(2100)),
    ]) {
      final filtered = await service.request<ContentResults>('search', (
        spec,
        false,
      ));
      check(filtered.hits.isEmpty, 'A content hit bypassed a search filter.');
    }
    for (final secret in ['SCOPESECRET351', 'HIDDENSECRET351']) {
      final result = await service.request<ContentResults>('search', (
        SearchSpec(secret),
        false,
      ));
      check(result.hits.isEmpty, 'Protected evidence entered the index.');
    }
    text.writeAsStringSync('The replacement identifier is LOTUS-337492.');
    report.deleteSync();
    final stale = await service.request<ContentResults>('search', (
      const SearchSpec('ZELT-8845'),
      false,
    ));
    check(stale.hits.isEmpty, 'Stale content was returned.');
    final deleted = await service.request<ContentResults>('search', (
      const SearchSpec('Photosynthesis'),
      false,
    ));
    check(deleted.hits.isEmpty, 'Deleted evidence was returned.');
    await metadata.reconcile();
    final revisionBeforeEdit = (await settle(service)).revision;
    await service.request<void>('catalog', metadata.revision);
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    while ((await service.request<ContentStatus>('status')).revision ==
        revisionBeforeEdit) {
      check(
        DateTime.now().isBefore(deadline),
        'The content index missed the catalog update.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    final updated = await settle(service);
    check(updated.files == 2, 'The refresh retained the deleted document.');
    check(updated.checked == 2, 'The change feed rechecked unchanged files.');
    final refreshed = await service.request<ContentResults>('search', (
      const SearchSpec('LOTUS-337492'),
      false,
    ));
    check(
      refreshed.hits.single.path == text.path,
      'Changed content was missed.',
    );
    const newQuery = SearchSpec('DELIVERY-402781');
    final downloaded = File(p.join(second.path, 'downloaded.txt'))
      ..writeAsStringSync('New delivery number DELIVERY-402781.');
    await metadata.reconcile();
    await service.request<void>('catalog', metadata.revision);
    check(
      (await settle(service)).checked == 1,
      'A new file caused a catalog revisit.',
    );
    var changed = await service.request<ContentResults>('search', (
      newQuery,
      false,
    ));
    check(
      changed.hits.single.path == downloaded.path,
      'New content was not picked up.',
    );
    final moved = downloaded.renameSync(p.join(second.path, 'renamed.txt'));
    await metadata.reconcile();
    await service.request<void>('catalog', metadata.revision);
    check(
      (await settle(service)).checked == 2,
      'Rename did not update only its two paths.',
    );
    changed = await service.request<ContentResults>('search', (
      newQuery,
      false,
    ));
    check(
      changed.hits.single.path == moved.path,
      'A content hit kept its old path after rename.',
    );
    moved.deleteSync();
    await metadata.reconcile();
    await service.request<void>('catalog', metadata.revision);
    check(
      (await settle(service)).files == 2,
      'Deleted new content remained indexed.',
    );

    final pending = File(p.join(allowed.path, 'pending.txt'))
      ..writeAsStringSync(
        List.filled(30, 'This passage needs indexing.').join('\n\n'),
      );
    await metadata.reconcile();
    await service.request<void>('pause', true);
    final stopped = await settle(service);
    check(
      stopped.paused,
      'An interrupted scan must finish with a stopped status.',
    );
    check(stopped.files == 2, 'An interrupted file was published.');
    pending.deleteSync();
    await service.close();
    final reopened = await ContentWorker.start(
      profile.path,
      scratch.path,
      [approved, secondScope],
      [blocked],
    );
    worker = reopened;
    final persisted = await reopened.request<ContentResults>('search', (
      const SearchSpec('LOTUS-337492'),
      true,
    ));
    check(
      !persisted.meaning && persisted.hits.single.path == text.path,
      'Saved word evidence must survive restart without the model.',
    );
    await reopened.close();
    final revoked = await ContentWorker.start(
      profile.path,
      arguments[0],
      [approved, secondScope],
      [blocked, approved],
    );
    worker = revoked;
    check(
      (await settle(revoked)).files == 0,
      'Revoked evidence remained cached.',
    );
    final firstLaunch = await verifyFirstLaunch(
      scratch,
      platform,
      arguments[0],
    );
    print(
      jsonEncode({
        'verified': true,
        'indexedFiles': 3,
        'timingsMs': timings,
        'preparationStageMs': indexed.stageMs,
        'semanticLookupMs': pdf.lookupMs,
        'firstLaunchMs': firstLaunch,
        'checkedAfterEditAndDeletion': updated.checked,
      }),
    );
  } finally {
    await worker?.close();
    metadata.close();
    // The test only removes its own, uniquely named temporary fixture.
    scratch.deleteSync(recursive: true);
  }
}
