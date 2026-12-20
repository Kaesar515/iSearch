import 'dart:math' as math;
import 'dart:typed_data';

typedef RetrievalModes = ({bool tree, bool decisionMaker, int decisionRanking});

final class RetrievalOverrides {
  const RetrievalOverrides({
    this.tree,
    this.decisionMaker,
    this.decisionRanking,
  });

  final bool? tree;
  final bool? decisionMaker;
  final int? decisionRanking;

  RetrievalModes apply(RetrievalModes defaults) => (
    tree: tree ?? defaults.tree,
    decisionMaker: decisionMaker ?? defaults.decisionMaker,
    decisionRanking: decisionRanking ?? defaults.decisionRanking,
  );

  factory RetrievalOverrides.parse(Map<dynamic, dynamic> args) {
    bool? option(String key) => switch (args[key]) {
      'inherit' => null,
      'on' => true,
      'off' => false,
      null when !args.containsKey(key) => null,
      _ => throw const FormatException('Unknown search mode.'),
    };
    return RetrievalOverrides(
      tree: option('tree'),
      decisionMaker: option('decisionMaker'),
      decisionRanking: switch (args['decisionRanking']) {
        'inherit' => null,
        'off' => 0,
        'top3' => 3,
        'top10' => 10,
        null when !args.containsKey('decisionRanking') => null,
        _ => throw const FormatException('Unknown ranking depth.'),
      },
    );
  }
}

double dotProduct(Float32List query, Float32List vector) {
  var total = 0.0;
  for (var index = 0; index < query.length; index++) {
    total += query[index] * vector[index];
  }
  return total;
}

final class VectorBound {
  VectorBound._(this._center, this._radius);

  final Float64List _center;
  final double _radius;
  int get bytes => _center.lengthInBytes + 8;

  factory VectorBound.from(List<Float32List> vectors) {
    final center = Float64List(vectors.first.length);
    for (final vector in vectors) {
      for (var index = 0; index < center.length; index++) {
        center[index] += vector[index];
      }
    }
    for (var index = 0; index < center.length; index++) {
      center[index] /= vectors.length;
    }
    var radiusSquared = 0.0;
    for (final vector in vectors) {
      var distance = 0.0;
      for (var index = 0; index < center.length; index++) {
        final difference = vector[index] - center[index];
        distance += difference * difference;
      }
      radiusSquared = math.max(radiusSquared, distance);
    }
    return VectorBound._(center, math.sqrt(radiusSquared));
  }

  double upper(Float32List query, {double? queryNorm}) {
    if (query.length != _center.length) return double.infinity;
    var centerScore = 0.0;
    var squaredNorm = 0.0;
    for (var index = 0; index < _center.length; index++) {
      final value = query[index];
      centerScore += value * _center[index];
      if (queryNorm == null) squaredNorm += value * value;
    }
    final bound = centerScore + (queryNorm ?? math.sqrt(squaredNorm)) * _radius;
    if (!bound.isFinite) return double.infinity;
    return bound + 1e-10 * (1 + bound.abs());
  }
}

/// Keep early and late coverage while capping the number of decoded windows.
List<int> distributedSampleStarts(
  int durationMs,
  int limit,
  int minimumSpacingMs, {
  required int windowMs,
}) {
  if (durationMs <= 0) return const [0];
  final count = math.min(
    limit,
    math.max(1, (durationMs + minimumSpacingMs - 1) ~/ minimumSpacingMs),
  );
  if (count == 1) return const [0];
  final last = math.max(0, durationMs - windowMs);
  return [
    for (var index = 0; index < count; index++) last * index ~/ (count - 1),
  ];
}
