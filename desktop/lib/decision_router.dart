import 'dart:async';

import 'package:mediapipe_decision/mediapipe_decision.dart';

typedef DecisionRoute = ({String route, String state, int elapsedMs});
typedef DecisionRanking = ({List<double>? scores, String state, int elapsedMs});

/// A separate optional task using the installed, verified text model.
final class DecisionRouter {
  // The packaged Windows runtime has not passed the project's outbound audit.
  // Enable only for synthetic runs in a network-restricted test environment.
  static const labEnabled = bool.fromEnvironment('ISEARCH_DECISION_LAB');

  DecisionMaker? _maker;
  Future<Object?>? _inFlight;
  Timer? _idle;
  int _generation = 0;

  Future<DecisionRoute> route(
    String query,
    String modelPath,
    Set<String> lanes,
  ) async {
    if (!labEnabled) {
      return (route: 'mixed', state: 'offline-audit-pending', elapsedMs: 0);
    }
    if (lanes.length < 2) {
      return (route: 'mixed', state: 'single-lane', elapsedMs: 0);
    }
    if (_inFlight != null) {
      return (route: 'mixed', state: 'busy', elapsedMs: 0);
    }
    _idle?.cancel();
    final timer = Stopwatch()..start();
    final generation = _generation;
    final operation = _evaluate(query, modelPath, lanes, generation);
    _inFlight = operation;
    void finish() {
      if (!identical(_inFlight, operation)) return;
      _inFlight = null;
      _idle = Timer(const Duration(seconds: 15), reset);
    }

    unawaited(
      operation.then<void>((_) => finish(), onError: (Object _) => finish()),
    );
    var state = 'cpu';
    var route = 'mixed';
    try {
      route = await operation.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      state = 'timeout';
    } catch (_) {
      state = 'unavailable';
    }
    return (route: route, state: state, elapsedMs: timer.elapsedMilliseconds);
  }

  Future<String> _evaluate(
    String query,
    String modelPath,
    Set<String> lanes,
    int generation,
  ) async {
    final maker = await _open(modelPath, generation);
    if (maker == null) return 'mixed';
    final result = await maker.evaluateChoice(
      query,
      ChoiceQuestion({
        if (lanes.contains('text'))
          'text': 'Find something described in a written document.',
        if (lanes.contains('visual'))
          'visual': 'Find what can be seen in a picture or video frame.',
        if (lanes.contains('sound'))
          'sound': 'Find a sound or speech in a recording or video.',
        'mixed':
            'The type of evidence is unspecified or includes several types.',
      }),
    );
    if (generation != _generation || result.confidence < 0.1) return 'mixed';
    return result.selectedKey;
  }

  Future<DecisionRanking> rank(
    String query,
    String modelPath,
    List<String> passages,
    Duration budget,
  ) async {
    if (!labEnabled) {
      return (scores: null, state: 'offline-audit-pending', elapsedMs: 0);
    }
    if (_inFlight != null || budget <= Duration.zero) {
      return (
        scores: null,
        state: _inFlight != null ? 'busy' : 'deadline',
        elapsedMs: 0,
      );
    }
    _idle?.cancel();
    final clock = Stopwatch()..start();
    final generation = _generation;
    final operation = () async {
      final maker = await _open(modelPath, generation);
      if (maker == null) return null;
      final result = await maker.evaluateScoreBatch(
        passages,
        ScoreQuestion(
          [
            'Unrelated to the question',
            'Related topic without an answer',
            'Directly supports an answer',
          ],
          instructions:
              'Judge relevance using the supplied passage as evidence.',
        ),
        sharedPrefix: 'Search question: $query\nPassage:',
      );
      if (generation != _generation || result.length != passages.length)
        return null;
      return [for (final score in result) score.expectedScore];
    }();
    _inFlight = operation;
    void finish() {
      if (!identical(_inFlight, operation)) return;
      _inFlight = null;
      _idle = Timer(const Duration(seconds: 15), reset);
    }

    unawaited(
      operation.then<void>((_) => finish(), onError: (Object _) => finish()),
    );
    try {
      final scores = await operation.timeout(budget);
      return (
        scores: scores,
        state: scores == null ? 'unavailable' : 'cpu',
        elapsedMs: clock.elapsedMilliseconds,
      );
    } on TimeoutException {
      return (
        scores: null,
        state: 'timeout',
        elapsedMs: clock.elapsedMilliseconds,
      );
    } catch (_) {
      return (
        scores: null,
        state: 'unavailable',
        elapsedMs: clock.elapsedMilliseconds,
      );
    }
  }

  Future<DecisionMaker?> _open(String modelPath, int generation) async {
    final maker =
        _maker ??
        await DecisionMaker.create(
          DecisionMakerOptions(modelPath: modelPath, delegate: Delegate.cpu),
        );
    if (generation != _generation) {
      await maker.dispose();
      return null;
    }
    return _maker = maker;
  }

  void reset() {
    _idle?.cancel();
    _generation++;
    final maker = _maker;
    _maker = null;
    if (maker != null) unawaited(maker.dispose().catchError((Object _) {}));
  }
}
