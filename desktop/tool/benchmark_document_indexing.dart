import 'dart:convert';
import 'dart:io';

import 'package:intelligent_local_search/content_worker.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;

import 'verify_content.dart' show check, settle, writePdf;

Map<String, int?> latency(List<int> samples) {
  samples.sort();
  return {
    'count': samples.length,
    'medianMs': samples.isEmpty ? null : samples[(samples.length - 1) ~/ 2],
    'p95Ms': samples.isEmpty
        ? null
        : samples[(samples.length * .95).ceil() - 1],
  };
}

Future<void> main(List<String> arguments) async {
  if (arguments.length < 2 || arguments.length > 3) {
    throw ArgumentError(
      'Pass the Windows runtime, CPU, Auto, GPU, Vulkan or CUDA, and optionally the number of eight-page PDFs.',
    );
  }
  final runtime = p.absolute(arguments[0]);
  final processor = arguments[1].toLowerCase();
  check(
    ['cpu', 'cuda', 'vulkan', 'auto', 'gpu'].contains(processor),
    'Select CPU, Auto, GPU, Vulkan or CUDA.',
  );
  final pdfs = arguments.length == 3 ? int.parse(arguments[2]) : 48;
  check(pdfs >= 4, 'Use at least four PDFs.');
  final scratch = Directory.current.createTempSync('.benchmark-document-');
  final profile = Directory(p.join(scratch.path, 'profile'))..createSync();
  final folder = Directory(p.join(scratch.path, 'documents'))..createSync();
  final platform = WindowsFiles();
  final scope = platform.select(folder.path, includeHidden: false);
  final metadata = MetadataSession(
    p.join(profile.path, 'metadata.sqlite'),
    platform,
  );
  final target = File(p.join(folder.path, '000-wildlife.txt'));
  final topics = [
    'Orchids bloom in tropical forests and attach to tree branches.',
    'Electric buses reduce diesel emissions on urban commuter routes.',
    'Beavers build dams that create wetlands and alter water flow.',
    'Precision bearings keep the shafts aligned in a factory motor.',
  ];
  ContentWorker? worker;
  try {
    target.writeAsStringSync(
      'WILDLIFE408. Hummingbirds drink nectar from tubular flowers.',
    );
    for (var index = 0; index < pdfs; index++) {
      writePdf(File(p.join(folder.path, 'report-$index.pdf')), [
        for (var page = 1; page <= 8; page++)
          'Report $index page $page. ${topics[(index + page) % topics.length]}',
      ]);
      File(p.join(folder.path, 'note-$index.txt')).writeAsStringSync(
        'Visit number $index. ${topics[index % topics.length]}',
      );
    }
    final bytes = folder.listSync().whereType<File>().fold<int>(
      0,
      (total, file) => total + file.lengthSync(),
    );
    final catalog = Stopwatch()..start();
    metadata.configure([scope]);
    await metadata.reconcile();
    catalog.stop();
    check(
      metadata
          .search(const SearchSpec('000-wildlife'), includeCoverage: false)
          .files
          .isNotEmpty,
      'The filename should already be searchable.',
    );
    final service = worker = await ContentWorker.start(profile.path, runtime, [
      scope,
    ], []);
    await service.request<void>('processor', processor);
    if (processor != 'cpu') await service.request<void>('cuda-power', 'full');
    final elapsed = Stopwatch()..start();
    await service.request<void>('enable');
    final wordMs = <int>[];
    final queryMs = <int>[];
    final idleQueryMs = <int>[];
    int? firstWords;
    int? firstMeaning;
    var nextQuery = 0;
    const query = SearchSpec(
      'Which birds feed on nectar in trumpet-shaped flowers?',
    );
    var status = await service.request<ContentStatus>('status');
    while (status.busy) {
      check(
        elapsed.elapsed < const Duration(minutes: 4),
        'The corpus did not finish in four minutes.',
      );
      final timer = Stopwatch()..start();
      final words = await service.request<ContentResults>('search', (
        const SearchSpec('WILDLIFE408'),
        false,
      ));
      wordMs.add(timer.elapsedMilliseconds);
      if (words.hits.any((hit) => hit.path == target.path))
        firstWords ??= elapsed.elapsedMilliseconds;
      if (status.meaningFiles > 0 && elapsed.elapsedMilliseconds >= nextQuery) {
        timer.reset();
        final meaning = await service.request<ContentResults>('search', (
          query,
          true,
        ));
        queryMs.add(timer.elapsedMilliseconds);
        if (meaning.hits.firstOrNull?.path == target.path)
          firstMeaning ??= elapsed.elapsedMilliseconds;
        nextQuery = elapsed.elapsedMilliseconds + 1000;
      }
      await Future<void>.delayed(const Duration(milliseconds: 275));
      status = await service.request<ContentStatus>('status');
    }
    elapsed.stop();
    check(
      status.files == pdfs * 2 + 1 &&
          status.meaningFiles == status.files &&
          status.pendingPassages == 0 &&
          status.incompleteDocuments == 0,
      'The corpus must have complete word and meaning coverage: ${status.preparationOutcomes}.',
    );
    check(
      processor == 'cpu' || status.gpuPassages == status.passages,
      'The requested GPU must encode the full corpus.',
    );
    for (var i = 0; i < 10; i++) {
      final timer = Stopwatch()..start();
      final result = await service.request<ContentResults>('search', (
        query,
        true,
      ));
      idleQueryMs.add(timer.elapsedMilliseconds);
      check(
        result.hits.firstOrNull?.path == target.path,
        'Meaning search must rank the known result first.',
      );
    }
    final refresh = Stopwatch()..start();
    target.writeAsStringSync(
      'WILDLIFE842. Hummingbirds drink nectar from trumpet-shaped blossoms.',
    );
    await metadata.reconcile();
    final metadataEditMs = refresh.elapsedMilliseconds;
    await service.request<void>('catalog', metadata.revision);
    final edited = await settle(service);
    final updated = await service.request<ContentResults>('search', (
      const SearchSpec('WILDLIFE842'),
      false,
    ));
    check(
      edited.checked == 1 && updated.hits.firstOrNull?.path == target.path,
      'The catalog update must prepare only the edited file.',
    );
    stdout.writeln(
      jsonEncode({
        'processor': status.activeProcessor,
        'gpu': status.gpuPassages,
        'cpu': status.cpuPassages,
        'power': status.cudaPower.name,
        'files': status.files,
        'pdfPages': pdfs * 8,
        'sourceBytes': bytes,
        'passages': status.passages,
        'catalogMs': catalog.elapsedMilliseconds,
        'firstWordHitMs': firstWords,
        'firstMeaningTopHitMs': firstMeaning,
        'wallMs': elapsed.elapsedMilliseconds,
        'workerMs': status.elapsedMs,
        'stagesMs': status.stageMs,
        'cudaPacingMs': status.cudaPacingMs,
        'cudaLargestBatch': status.cudaLargestBatch,
        'wordDuringIndex': latency(wordMs),
        'meaningDuringIndex': latency(queryMs),
        'meaningIdle': latency(idleQueryMs),
        'editCatalogMs': metadataEditMs,
        'editToHitMs': refresh.elapsedMilliseconds,
        'editFilesChecked': edited.checked,
      }),
    );
  } finally {
    await worker?.close();
    metadata.close();
    scratch.deleteSync(recursive: true);
  }
}
