enum CudaPowerMode {
  quiet('Quiet', 16),
  balanced('Balanced', 16),
  full('Full power', 32);

  const CudaPowerMode(this.label, this.batchSize);

  final String label;
  final int batchSize;
  static const fullBatchSizes = [32, 64];

  static int fullBatchFromPreference(String? value) {
    final size = int.tryParse(value ?? '');
    return fullBatchSizes.contains(size) ? size! : full.batchSize;
  }

  static CudaPowerMode fromPreference(String? value) =>
      values.where((mode) => mode.name == value).firstOrNull ?? balanced;

  Duration pacing(Duration elapsed) => switch (this) {
    quiet => Duration(milliseconds: (elapsed.inMilliseconds ~/ 2).clamp(2, 60)),
    balanced => Duration(
      milliseconds: (elapsed.inMilliseconds ~/ 4).clamp(0, 20),
    ),
    full => Duration.zero,
  };
}
