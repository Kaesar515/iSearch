import 'dart:async';
import 'dart:io';

import 'content_index.dart';
import 'content_worker.dart';
import 'index_worker.dart';
import 'mcp_share.dart';
import 'metadata.dart';
import 'query_relevance.dart';
import 'retrieval_modes.dart';

Future<bool> sharedMatchIsCurrent(IndexWorker worker, SharedMatch match) async {
  if (await worker.request<String?>('connector-path', match.path) !=
      match.path) {
    return false;
  }
  final info = await FileStat.stat(match.path);
  return info.type == FileSystemEntityType.file &&
      info.size == match.size &&
      info.modified.microsecondsSinceEpoch == match.modified;
}

Duration connectorMeaningBudget({
  required String query,
  required List<FileResult> names,
  required List<ContentHit> words,
  required bool titleFallback,
  int? comparisonSeconds,
}) {
  String normalize(String value) =>
      value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  final phrase = normalize(query);
  if (phrase.isNotEmpty &&
      (names.any(
            (file) => !file.isDirectory && normalize(file.name) == phrase,
          ) ||
          words.any(
            (hit) => hit.words && normalize(hit.text).contains(phrase),
          ))) {
    return const Duration(seconds: 2);
  }
  return Duration(
    seconds: comparisonSeconds ?? (titleFallback && names.isNotEmpty ? 3 : 8),
  );
}

Future<SharedSearch> searchSharedFolder(
  IndexWorker worker,
  ContentWorker? content,
  String? root,
  String query, {
  required bool includeExcerpts,
  RetrievalOverrides overrides = const RetrievalOverrides(),
  int? comparisonSeconds,
  ({String path, int page})? tracePage,
  required bool Function() cancelled,
}) async {
  final namesClock = Stopwatch()..start();
  final wordsClock = Stopwatch()..start();
  final queryClock = Stopwatch()..start();
  SearchSpec specWithBudget([Duration? budget]) => SearchSpec(
    query,
    directory: root ?? '',
    tree: overrides.tree,
    decisionMaker: overrides.decisionMaker,
    decisionRanking: overrides.decisionRanking,
    tracePage: tracePage,
    meaningBudget: budget,
  );
  final spec = specWithBudget();
  Future<(SearchResults?, bool)> filenamePages(SearchSpec requested) async {
    SearchResults? latest;
    final pages = StreamIterator(worker.search(requested));
    try {
      while (!cancelled()) {
        final remaining = const Duration(seconds: 4) - namesClock.elapsed;
        if (remaining <= Duration.zero) return (latest, false);
        if (!await pages.moveNext().timeout(remaining)) return (latest, true);
        latest = pages.current;
      }
      return (latest, false);
    } catch (_) {
      return (latest, false);
    } finally {
      unawaited(pages.cancel().catchError((Object _) {}));
    }
  }

  final relevance = QueryRelevance(query);
  final anchor = relevance.titleAnchor;
  final namesFuture = (() async {
    try {
      final (original, complete) = await filenamePages(spec);
      if (!complete ||
          original?.files.isNotEmpty == true ||
          anchor == null ||
          query.length <= anchor.length) {
        return (original?.files ?? const <FileResult>[], complete, false);
      }
      final (additional, finished) = await filenamePages(
        SearchSpec(anchor, directory: spec.directory),
      );
      final titles =
          (additional?.files ?? const <FileResult>[])
              .where((file) => !file.isDirectory)
              .map(
                (file) => (file: file, score: relevance.titleBoost(file.path)),
              )
              .where((item) => item.score >= .030)
              .toList()
            ..sort((a, b) {
              final score = b.score.compareTo(a.score);
              return score != 0 ? score : a.file.path.compareTo(b.file.path);
            });
      return ([for (final item in titles.take(12)) item.file], finished, true);
    } finally {
      namesClock.stop();
    }
  })();
  final wordsFuture =
      (content == null
              ? Future<ContentResults?>.value()
              : content
                    .request<ContentResults>('connector-search', (spec, false))
                    .timeout(const Duration(seconds: 4))
                    .then<ContentResults?>(
                      (results) => results,
                      onError: (Object _) => null,
                    ))
          .whenComplete(wordsClock.stop);
  final (names, namesComplete, titleFallback) = await namesFuture;
  final words = await wordsFuture;
  ContentResults? meaning;
  ContentResults? latestMeaning;
  var meaningComplete = false;
  Duration? meaningBudget;
  final meaningClock = Stopwatch();
  if (!cancelled() && content != null && words != null) {
    meaningClock.start();
    final budget = meaningBudget = connectorMeaningBudget(
      query: query,
      names: names,
      words: words.hits,
      titleFallback: titleFallback,
      comparisonSeconds: comparisonSeconds,
    );
    final remaining = budget - queryClock.elapsed;
    final pages = StreamIterator(
      content.meaningPages(specWithBudget(remaining), connector: true),
    );
    try {
      while (!cancelled()) {
        final remaining = budget - queryClock.elapsed;
        if (remaining <= Duration.zero ||
            !await pages.moveNext().timeout(remaining))
          break;
        final page = pages.current;
        latestMeaning = page.result;
        if (page.complete || page.result.hits.isNotEmpty) meaning = page.result;
        if (page.complete) {
          meaningComplete = true;
          break;
        }
      }
    } catch (_) {
      // Retain results from pages received before the timeout.
    } finally {
      if (!meaningComplete) {
        unawaited(
          content
              .request<void>('cancel-connector-search')
              .catchError((Object _) {}),
        );
      }
      // The reply may still be waiting on a native encoder. Return the
      // partial result at the deadline and drain its listener independently.
      unawaited(pages.cancel().catchError((Object _) {}));
      meaningClock.stop();
    }
  }
  if (cancelled()) {
    return (
      matches: <SharedMatch>[],
      status: 'cancelled',
      retrieval: const <String, Object>{},
    );
  }
  final byPath = <String, SharedMatch>{};
  for (final hit in (meaning ?? words)?.hits ?? const <ContentHit>[]) {
    String? locator(String kind, int first) => switch (kind) {
      'photo' => null,
      'frame' => 'video at ${first ~/ 1000}s',
      'sound' => 'sound at ${first ~/ 1000}s',
      'pdf-page' => 'page $first',
      _ when hit.path.toLowerCase().endsWith('.pdf') => 'page $first',
      _ => 'line $first',
    };
    final units = {
      ?locator(hit.kind, hit.first),
      for (final evidence in hit.additional)
        ?locator(evidence.kind, evidence.first),
    };
    final excerpt = includeExcerpts && hit.kind == 'text'
        ? String.fromCharCodes(hit.text.runes.take(600))
        : null;
    byPath[hit.path] = (
      path: hit.path,
      size: hit.size,
      modified: hit.modified,
      locator: units.isEmpty ? null : units.join(' · '),
      excerpt: excerpt,
      kind: hit.kind,
    );
  }
  final matches = <SharedMatch>[];
  final nameLimit = byPath.isEmpty ? 12 : (titleFallback ? 3 : 8);
  for (final file
      in titleFallback && meaningComplete ? const <FileResult>[] : names) {
    if (matches.length == nameLimit) break;
    if (file.isDirectory) continue;
    if (byPath.remove(file.path) case final hit?) {
      matches.add(hit);
      continue;
    }
    final stat = await FileStat.stat(file.path);
    if (stat.type != FileSystemEntityType.file) continue;
    matches.add((
      path: file.path,
      size: stat.size,
      modified: stat.modified.microsecondsSinceEpoch,
      locator: null,
      excerpt: null,
      kind: null,
    ));
  }
  matches.addAll(byPath.values.take(12 - matches.length));
  return (
    matches: matches,
    retrieval: {
      ...?latestMeaning?.retrieval,
      if (latestMeaning == null) ...{
        if (overrides.tree case final value?) 'treeRequested': value,
        if (overrides.decisionMaker case final value?)
          'decisionMakerRequested': value,
        'traversal': 'unavailable',
        'decisionMakerState': 'not-run',
      },
      'filenameMs': namesClock.elapsedMilliseconds,
      'wordsMs': wordsClock.elapsedMilliseconds,
      'meaningWaitMs': meaningClock.elapsedMilliseconds,
      if (meaningBudget != null)
        'meaningBudgetMs': meaningBudget.inMilliseconds,
      if (latestMeaning != null) ...{
        'queryEncodingMs': latestMeaning.queryEncodingMs,
        'lookupMs': latestMeaning.lookupMs,
      },
    },
    status: !namesComplete || !meaningComplete && content != null
        ? 'partial'
        : meaning?.meaning == true
        ? 'complete'
        : 'words-and-filenames',
  );
}
