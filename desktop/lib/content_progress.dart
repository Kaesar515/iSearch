import 'package:flutter/material.dart';

import 'embedding_selection.dart';
import 'media_formats.dart';

class ContentFileProgress extends StatelessWidget {
  const ContentFileProgress({
    super.key,
    required this.totals,
    required this.documentsByWords,
    required this.documentsByMeaning,
    required this.photos,
    required this.recordings,
    required this.videos,
    this.visualOnlyDocuments = 0,
    this.pendingDocuments = 0,
    this.incompleteDocuments = 0,
    this.photoDecodeErrors = 0,
    this.settled = false,
    this.types = EmbeddingFileType.values,
  });

  final ContentFileTotals? totals;
  final int documentsByWords;
  final int documentsByMeaning;
  final int photos;
  final int recordings;
  final int videos;
  final int visualOnlyDocuments;
  final int pendingDocuments;
  final int incompleteDocuments;
  final int photoDecodeErrors;
  final bool settled;
  final List<EmbeddingFileType> types;

  @override
  Widget build(BuildContext context) {
    final number = MaterialLocalizations.of(context).formatDecimal;
    final sections = [
      (
        EmbeddingFileType.documents,
        totals?.documents,
        [(documentsByWords, 'by words'), (documentsByMeaning, 'by meaning')],
      ),
      (EmbeddingFileType.photos, totals?.photos, [(photos, 'by meaning')]),
      (
        EmbeddingFileType.recordings,
        totals?.recordings,
        [(recordings, 'by meaning')],
      ),
      (EmbeddingFileType.videos, totals?.videos, [(videos, 'by meaning')]),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (totals == null) const Text('Counting supported files…'),
        for (final (type, total, counts) in sections)
          if (types.contains(type))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    type.label,
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  for (final (ready, mode) in counts) ...[
                    if (total != null && total > 0 && ready <= total)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: LinearProgressIndicator(
                          value: ready / total,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    Text(
                      total == 0 && ready == 0
                          ? 'No supported files'
                          : total == null || ready > total
                          ? '${number(ready)} searchable $mode'
                          : '${number(ready)} of ${number(total)} searchable $mode'
                                '${ready == total ? '' : ' · ${number(total - ready)} ${settled ? 'without searchable content' : 'left'}'}',
                    ),
                  ],
                ],
              ),
            ),
        if (types.contains(EmbeddingFileType.documents)) ...[
          if ((totals?.emptyDocuments ?? 0) > 0)
            Text('Empty documents: ${number(totals!.emptyDocuments)}'),
          if (visualOnlyDocuments > 0)
            Text(
              'PDFs searchable by page image only: ${number(visualOnlyDocuments)}',
            ),
        ],
        if (types.contains(EmbeddingFileType.documents) && pendingDocuments > 0)
          Text('Documents still being prepared: ${number(pendingDocuments)}'),
        if (types.contains(EmbeddingFileType.documents) &&
            incompleteDocuments > 0)
          Text(
            'Documents with preparation errors: ${number(incompleteDocuments)}',
          ),
        if (types.contains(EmbeddingFileType.photos) && photoDecodeErrors > 0)
          Text(
            'Photo decode errors this session: ${number(photoDecodeErrors)}',
          ),
      ],
    );
  }
}

class ContentProgress extends StatelessWidget {
  const ContentProgress({
    super.key,
    required this.checkingFiles,
    required this.fileChecksDone,
    required this.fileChecksTotal,
    required this.preparing,
    required this.paused,
    required this.passages,
    required this.pendingPassages,
  });

  final bool checkingFiles;
  final int fileChecksDone;
  final int? fileChecksTotal;
  final bool preparing;
  final bool paused;
  final int passages;
  final int pendingPassages;

  @override
  Widget build(BuildContext context) {
    final number = MaterialLocalizations.of(context).formatDecimal;
    final fileTotal = fileChecksTotal;
    final fileRemainingKnown = fileTotal != null && fileTotal > fileChecksDone;
    final ready = (passages - pendingPassages).clamp(0, passages);
    final progress = passages == 0 ? 0.0 : ready / passages;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (checkingFiles || fileChecksDone > 0) ...[
          Text(
            fileRemainingKnown
                ? '${number(fileChecksDone)} of about ${number(fileTotal)} file checks complete'
                : '${number(fileChecksDone)} file checks complete',
          ),
          if (checkingFiles && !paused)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: LinearProgressIndicator(
                semanticsLabel: 'Checking files',
                value: fileRemainingKnown ? fileChecksDone / fileTotal : null,
              ),
            ),
          const SizedBox(height: 8),
        ],
        if (passages > 0) ...[
          Text(
            '${number(ready)} of ${number(passages)} extracted passages ready '
            'for meaning search (${number((progress * 100).floor())}%)',
          ),
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: LinearProgressIndicator(
              semanticsLabel: 'Preparing meaning search',
              value: progress,
            ),
          ),
        ] else if (preparing && !paused) ...[
          const Text('Waiting for text to prepare for meaning search'),
        ],
      ],
    );
  }
}
