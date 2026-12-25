import 'dart:async';
import 'dart:isolate';

import 'metadata.dart';
import 'ntfs_source.dart';
import 'windows_files.dart';

typedef IndexStatus = ({
  bool configured,
  bool scanning,
  bool paused,
  int service,
  bool serviceUpdateRequired,
  int entriesChecked,
  int elapsedSeconds,
  int revision,
  String? notice,
  String? activeLocation,
  bool initialScan,
  int completedLocations,
  List<String> failedLocations,
  List<String> retryingLocations,
});
typedef ScopeSelection = ({
  List<String> roots,
  bool includeHidden,
  List<String> exclusions,
  LocationSelectionMode mode,
});
typedef SavedLocations = ({
  List<SearchScope> scopes,
  List<SearchScope> exclusions,
  LocationSelectionMode mode,
});
typedef _Message = ({String operation, Object? argument, SendPort reply});
typedef _Response = ({Object? value, String? error});

// Keep retries short, independent of other locations, and bounded per failure.
Duration? catchUpRetryDelay(int failures) => switch (failures) {
  1 => const Duration(seconds: 2),
  2 => const Duration(seconds: 8),
  3 => const Duration(seconds: 20),
  _ => null,
};

final class IndexWorker {
  IndexWorker._(this._port, this._isolate);

  final SendPort _port;
  final Isolate _isolate;

  static Future<IndexWorker> start(String databasePath) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(_serve, (databasePath, ready.sendPort));
    try {
      final response = await ready.first.timeout(const Duration(seconds: 90));
      if (response is! SendPort) throw StateError(response.toString());
      return IndexWorker._(response, isolate);
    } catch (_) {
      isolate.kill();
      rethrow;
    } finally {
      ready.close();
    }
  }

  Future<T> request<T>(String operation, [Object? argument]) async {
    final reply = ReceivePort();
    final saving =
        operation == 'configure' || operation == 'configure-first-launch';
    if (saving) _isolate.addOnExitListener(reply.sendPort);
    _port.send((
      operation: operation,
      argument: argument,
      reply: reply.sendPort,
    ));
    try {
      final message = await (saving
          ? reply.first
          : reply.first.timeout(const Duration(seconds: 20)));
      if (message == null)
        throw StateError(
          'Index worker stopped. Reopen iSearch to check saved locations.',
        );
      final response = message as _Response;
      if (response.error case final error?) throw StateError(error);
      return response.value as T;
    } finally {
      if (saving) _isolate.removeOnExitListener(reply.sendPort);
      reply.close();
    }
  }

  Stream<SearchResults> search(SearchSpec spec) async* {
    final reply = ReceivePort();
    _port.send((
      operation: 'progressive-search',
      argument: spec,
      reply: reply.sendPort,
    ));
    try {
      await for (final message in reply.timeout(const Duration(seconds: 20))) {
        final response = message as _Response;
        if (response.error case final error?) throw StateError(error);
        if (response.value case final SearchResults page) {
          yield page;
        } else {
          return;
        }
      }
    } finally {
      reply.close();
    }
  }

  void close() => _isolate.kill(priority: Isolate.beforeNextEvent);
}

void _serve((String, SendPort) startup) {
  try {
    final session = MetadataSession(startup.$1, WindowsFiles());
    final server = _Server(session);
    final operations = ReceivePort();
    operations.listen((message) {
      final request = message as _Message;
      try {
        if (request.operation == 'progressive-search') {
          final results = session.search(
            request.argument as SearchSpec,
            includeCoverage: false,
            onLeading: (page) => request.reply.send((value: page, error: null)),
          );
          request.reply.send((value: results, error: null));
          request.reply.send((value: null, error: null));
          return;
        }
        final value = server.handle(request.operation, request.argument);
        request.reply.send((value: value, error: null));
      } on FormatException catch (error) {
        request.reply.send((value: null, error: error.message));
      } catch (error) {
        if (request.operation.startsWith('configure')) {
          try {
            session.recordIndexEvent('locations-failed', {
              'errorType': error.runtimeType.toString(),
            });
          } catch (_) {}
        }
        request.reply.send((
          value: null,
          error: 'The index operation could not be completed.',
        ));
      }
    });
    startup.$2.send(operations.sendPort);
    server.schedule();
  } catch (_) {
    startup.$2.send('The local metadata index could not be opened.');
  }
}

final class _Server {
  _Server(this.session);

  final MetadataSession session;
  final _withoutJournal = <String, DateTime>{};
  Timer? _timer;
  bool _running = false;
  bool _rebuilding = false;
  bool _rerun = false;
  String? _notice;
  String? _activeLocation;
  bool _initialScan = false;
  final _failedLocations = <String>{};
  final _catchUpRetries = <String, ({int failures, DateTime due})>{};
  final _unavailableLocations = <String>{};
  int _service = -2;
  bool? _readerMatches;

  void _log(String event, [Map<String, Object> metrics = const {}]) {
    session.recordIndexEvent(event, metrics);
  }

  Object? handle(String operation, Object? input) {
    switch (operation) {
      case 'save-theme':
        session.setTheme(input as String);
      case 'save-details-view':
        session.setDetailsView(input as bool);
      case 'content-diagnostic':
        final (event, duration, count, skipped) =
            input as (String, int, int, int);
        if (const [
          'indexed',
          'meaning-search',
          'word-search',
          'failed',
        ].contains(event)) {
          _log('content-$event', {
            'durationMs': duration,
            'count': count,
            if (event == 'indexed') 'skipped': skipped,
          });
        }
      case 'content-clear-diagnostic':
        final (generation, stage, duration) = input as (int, String, int);
        if (const {
          'clearing',
          'resuming',
          'complete',
          'failed',
        }.contains(stage)) {
          _log('content-clear-$stage', {
            'generation': generation,
            'durationMs': duration,
          });
        }
      case 'mcp-diagnostic':
        final (tool, outcome, duration, count) =
            input as (String, String, int, int);
        _log('mcp-$tool', {
          'outcome': outcome,
          'durationMs': duration,
          'count': count,
        });
      case 'file-action-failed':
        if (input case (final String action, final bool unavailable)) {
          if (const ['open', 'reveal', 'copy'].contains(action)) {
            _log('file-action-failed', {
              'action': action,
              'reason': unavailable
                  ? 'access-or-path-changed'
                  : 'operation-failed',
            });
          }
        }
      case 'configure':
        _configure(input as ScopeSelection);
        return _read('locations', null);
      case 'configure-first-launch':
        final (selection, prepareContents) = input as (ScopeSelection, bool);
        _configure(selection, prepareContents: prepareContents);
        return _read('locations', null);
      case 'pause':
        _pause(input as bool);
      case 'rescan':
        _rescan();
      case 'retry-failed':
      case 'service-changed':
        session.interruptDiscovery();
        _readerMatches = null;
        _failedLocations.clear();
        _catchUpRetries.clear();
        _unavailableLocations.clear();
        _notice = null;
        schedule();
      case 'remember-query':
        session.rememberQuery(input as String);
      case 'clear-history':
        session.clearHistory();
      case 'set-history':
        session.setHistory(input as bool);
      default:
        return _read(operation, input);
    }
    return null;
  }

  Object? _read(String operation, Object? input) => switch (operation) {
    'status' => (
      configured: session.configured,
      scanning: _rebuilding || session.scanning,
      paused: session.paused,
      service: _service,
      serviceUpdateRequired: _readerMatches == false,
      entriesChecked: session.entriesChecked,
      elapsedSeconds: session.elapsedSeconds,
      revision: session.revision,
      notice: _notice,
      activeLocation: _activeLocation,
      initialScan: _initialScan,
      completedLocations: session.completedLocations,
      failedLocations: [..._failedLocations, ..._unavailableLocations],
      retryingLocations: _catchUpRetries.keys.toList(),
    ),
    'drives' => session.platform.localDrives(ntfsOnly: true).keys.toList(),
    'locations' => (
      scopes: session.scopes,
      exclusions: session.exclusions,
      mode: session.selectionMode,
    ),
    'scopes' => session.scopes,
    'exclusions' => session.exclusions,
    'selection-mode' => session.selectionMode,
    'theme' => session.theme,
    'details-view' => session.detailsView,
    'search' => session.search(input as SearchSpec),
    'leading-search' => session.search(input as SearchSpec, leadingOnly: true),
    'path' => session.pathFor(input as String),
    'open-path' => session.pathFor(input as String, forOpen: true),
    'connector-path' =>
      session.platform.allowedPath(input as String, includeHidden: false)
          ? session.pathFor(input, forOpen: true)
          : null,
    'coverage' => session.coverage,
    'diagnostics' => session.indexEvents,
    'history' => session.history,
    'keeps-history' => session.keepsHistory,
    _ => throw ArgumentError('Unknown index operation.'),
  };

  void _pause(bool paused) {
    if (paused) session.interruptDiscovery();
    session.setPaused(paused);
    if (!paused) schedule();
  }

  void _configure(ScopeSelection selection, {bool? prepareContents}) {
    final scopes = [
      for (final root in selection.roots)
        session.platform.select(root, includeHidden: selection.includeHidden),
    ];
    final supported = session.platform.localDrives(ntfsOnly: true);
    if (scopes.any((scope) => !supported.containsValue(scope.volume))) {
      throw const FormatException('Choose a folder on an NTFS drive.');
    }
    final exclusions = [
      for (final root in selection.exclusions)
        session.platform.select(root, includeHidden: true),
    ];
    if (exclusions.length > 32) {
      throw const FormatException('Choose up to 32 folders to exclude.');
    }
    session.configure(
      scopes,
      exclusions: exclusions,
      mode: selection.mode,
      prepareContents: prepareContents,
    );
    _withoutJournal.clear();
    _failedLocations.clear();
    _catchUpRetries.clear();
    _unavailableLocations.clear();
    _notice = null;
    schedule();
  }

  void _rescan() {
    session.clearCheckpoints();
    _withoutJournal.clear();
    _failedLocations.clear();
    _catchUpRetries.clear();
    _unavailableLocations.clear();
    _notice = null;
    schedule();
  }

  void schedule() {
    if (_running) {
      _rerun = true;
      return;
    }
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 150), () => unawaited(_poll()));
  }

  Future<void> _poll() async {
    _timer = null;
    if (_running) return;
    _running = true;
    final scopes = session.scopes;
    try {
      final previous = _service;
      try {
        _service = indexService();
        if (_service != -2) {
          if (_readerMatches == null) {
            final matches = await installedReaderMatches();
            if (_rerun) return;
            _readerMatches = matches;
          }
          if (_readerMatches == false) return;
          if (_service == 0 && !session.paused && scopes.isNotEmpty) {
            _service = indexService(start: true);
          }
        } else {
          _readerMatches = null;
        }
      } on ArgumentError {
        // A standalone Dart process has no desktop runner exports.
        _service = -2;
      }
      if ((_service > 0) != (previous > 0) ||
          _service > 0 && _service != previous) {
        _log(_service > 0 ? 'service-running' : 'service-unavailable');
        if (_service > 0) {
          _failedLocations.clear();
          _catchUpRetries.clear();
        }
      }
      if (_service <= 0 || session.paused || scopes.isEmpty) return;
      final drives = session.platform.localDrives(ntfsOnly: true);
      String? issue;
      for (final scope in scopes) {
        if (session.paused || _rerun) break;
        if (!session.eligibleChange(scope, scope.root) ||
            _failedLocations.contains(scope.root))
          continue;
        final retry = _catchUpRetries[scope.root];
        if (retry != null && DateTime.now().isBefore(retry.due)) continue;
        final drive = scope.root.substring(0, 2);
        if (!session.platform.scopeAvailable(scope, drives)) {
          if (_unavailableLocations.add(scope.root)) {
            _log('scope-unavailable', {'drive': drive});
          }
          continue;
        }
        _unavailableLocations.remove(scope.root);
        final due = _withoutJournal[scope.root];
        if (due != null && DateTime.now().isBefore(due)) {
          issue ??=
              'A drive is missing change tracking. It will be refreshed periodically.';
          continue;
        }
        ({JournalCheckpoint checkpoint, bool snapshot})? response;
        final timer = Stopwatch()..start();
        final previousCheckpoint = session.checkpoint(scope);
        final expandCoverage =
            previousCheckpoint != null && session.needsFilenameCoverage(scope);
        String? snapshotReason;
        _initialScan = previousCheckpoint == null;
        if (_initialScan) {
          _activeLocation = scope.root;
          _rebuilding = true;
        }
        try {
          final complete = await session.mergeNativeSnapshot(
            scope,
            (cancelled) => readIndexService(
              _service,
              scope,
              session.exclusions,
              previous: previousCheckpoint,
              expandCoverage: expandCoverage,
              onHeader: (checkpoint, snapshot, reason) {
                response = (checkpoint: checkpoint, snapshot: snapshot);
                snapshotReason = reason;
                _rebuilding = snapshot;
                _activeLocation = snapshot ? scope.root : null;
                if (reason != null) {
                  _log('snapshot-started', {
                    'drive': drive,
                    'phase': reason == filenameCoverageExpansion
                        ? 'coverage'
                        : previousCheckpoint == null
                        ? 'initial'
                        : 'rebuild',
                    'reason': reason,
                  });
                }
              },
              cancelled: cancelled,
            ),
            response: () => response,
            expandsCoverage: () => snapshotReason == filenameCoverageExpansion,
            onPolicyRefresh: (counts) => _log('scope-policy-refresh', {
              'drive': drive,
              'durationMs': timer.elapsedMilliseconds,
              ...counts,
            }),
          );
          if ((complete, response) case (
            true,
            (checkpoint: final checkpoint, snapshot: final snapshot),
          )) {
            if (snapshot) {
              _log('snapshot-complete', {
                'drive': drive,
                'phase': snapshotReason == filenameCoverageExpansion
                    ? 'coverage'
                    : previousCheckpoint == null
                    ? 'initial'
                    : 'rebuild',
                'durationMs': timer.elapsedMilliseconds,
                'entriesChecked': session.entriesChecked,
                'sqliteWriteMs': session.snapshotWriteMs,
              });
            }
            if (_catchUpRetries.remove(scope.root) case final recovered?) {
              _log('scope-update-recovered', {
                'drive': drive,
                'attempt': recovered.failures + 1,
                'phase': snapshot ? 'rebuild' : 'catch-up',
                'durationMs': timer.elapsedMilliseconds,
              });
            }
            if (checkpoint.journalId == 0) {
              _withoutJournal[scope.root] = DateTime.now().add(
                const Duration(minutes: 5),
              );
              issue ??=
                  'A drive is missing change tracking. It will be refreshed periodically.';
            }
          } else if (!session.paused && !_rerun) {
            _failedLocations.add(scope.root);
            _catchUpRetries.remove(scope.root);
            _log('scope-incomplete', {
              'drive': drive,
              'phase': previousCheckpoint == null ? 'initial' : 'catch-up',
              'durationMs': timer.elapsedMilliseconds,
            });
          }
        } catch (error) {
          if (!session.paused && !_rerun) {
            final failures = (retry?.failures ?? 0) + 1;
            final delay =
                previousCheckpoint != null &&
                    response?.snapshot != true &&
                    error is IndexReaderFailure &&
                    error.canRetry
                ? catchUpRetryDelay(failures)
                : null;
            if (delay != null) {
              _catchUpRetries[scope.root] = (
                failures: failures,
                due: DateTime.now().add(delay),
              );
            } else {
              _catchUpRetries.remove(scope.root);
              _failedLocations.add(scope.root);
            }
            _log('scope-read-failed', {
              'drive': drive,
              'durationMs': timer.elapsedMilliseconds,
              'phase': switch (response?.snapshot) {
                true => previousCheckpoint == null ? 'initial' : 'rebuild',
                false => 'catch-up',
                null => previousCheckpoint == null ? 'initial' : 'catch-up',
              },
              'stage': error is IndexReaderFailure
                  ? error.stage
                  : response == null
                  ? 'opening'
                  : 'publishing',
              'reason': switch (error) {
                IndexReadTimeout() => 'scan-timeout',
                IndexReaderFailure() => error.reason,
                _ => 'index-operation-failed',
              },
              if (error is IndexReaderFailure && error.windowsError != null)
                'windowsError': error.windowsError!,
              'attempt': failures,
              if (delay != null) 'retryInMs': delay.inMilliseconds,
              if (response?.snapshot == true)
                'entriesChecked': session.entriesChecked,
              if (response?.snapshot == true)
                'sqliteWriteMs': session.snapshotWriteMs,
            });
          }
        } finally {
          _rebuilding = false;
          _activeLocation = null;
          _initialScan = false;
        }
      }
      _notice = issue;
    } catch (_) {
      _log('worker-update-failed', {'stage': 'poll'});
      _notice = 'Windows could not start the search service.';
    } finally {
      _running = false;
      final delay = _rerun
          ? const Duration(milliseconds: 150)
          : Duration(seconds: _service > 0 ? 2 : 5);
      _rerun = false;
      _timer = Timer(delay, () => unawaited(_poll()));
    }
  }
}
