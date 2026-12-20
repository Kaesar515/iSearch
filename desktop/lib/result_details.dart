import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import 'metadata.dart';
import 'windows_files.dart';

enum ResultAction { open, reveal, copy }

bool canOpenResult(FileResult file) =>
    file.isDirectory ||
    WindowsFiles.viewableExtensions.contains(
      p.extension(file.name).toLowerCase(),
    );

class ResultDetails extends StatefulWidget {
  const ResultDetails({
    super.key,
    required this.files,
    required this.selected,
    required this.onSelect,
    required this.onAction,
    required this.formatSize,
    required this.formatModified,
    this.evidence,
    this.controller,
    this.match,
    this.thumbnail,
  });

  final Widget Function(FileResult)? thumbnail;
  final ScrollController? controller;
  final String Function(FileResult)? match;
  final List<FileResult> files;
  final String? selected;
  final ValueChanged<String> onSelect;
  final void Function(FileResult, ResultAction) onAction;
  final String Function(int) formatSize;
  final String Function(BuildContext, int) formatModified;
  final String? Function(FileResult)? evidence;

  @override
  State<ResultDetails> createState() => _TableState();
}

class _TableState extends State<ResultDetails> {
  int split = 45;
  String? last;
  final watch = Stopwatch()..start();
  @override
  Widget build(BuildContext context) {
    final ResultDetails(
      :files,
      :selected,
      :onSelect,
      :onAction,
      :formatSize,
      :formatModified,
      :evidence,
      :controller,
      :match,
    ) = widget;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final showSize = constraints.maxWidth >= 500;
        final showModified = constraints.maxWidth >= 710;
        Widget columns(
          Widget name,
          Widget folder,
          Widget size,
          Widget modified, [
          FileResult? row,
        ]) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            children: [
              Expanded(flex: split, child: name),
              if (row == null)
                MouseRegion(
                  cursor: SystemMouseCursors.resizeColumn,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onHorizontalDragUpdate: (event) => setState(
                      () => split = (split + event.delta.dx.sign.toInt()).clamp(
                        28,
                        68,
                      ),
                    ),
                    child: const VerticalDivider(
                      width: 14,
                      indent: 8,
                      endIndent: 8,
                    ),
                  ),
                )
              else
                const SizedBox(width: 14),
              Expanded(flex: 100 - split, child: folder),
              if (constraints.maxWidth >= 1040) ...[
                SizedBox(
                  width: 145,
                  child: _cell(row == null ? 'Match' : match?.call(row) ?? ''),
                ),
                SizedBox(
                  width: 70,
                  child: _cell(
                    row == null
                        ? 'Type'
                        : row.isDirectory
                        ? 'Directory'
                        : p
                              .extension(row.name)
                              .replaceFirst('.', '')
                              .toUpperCase(),
                  ),
                ),
              ],
              if (showSize) SizedBox(width: 90, child: size),
              if (showModified) SizedBox(width: 176, child: modified),
            ],
          ),
        );
        return DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: colors.outlineVariant),
            borderRadius: BorderRadius.circular(8),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Column(
              children: [
                Material(
                  color: colors.surfaceContainerHigh,
                  child: DefaultTextStyle(
                    style: theme.textTheme.labelLarge!,
                    child: SizedBox(
                      height: 36,
                      child: columns(
                        const Text('Name'),
                        const Text('Folder'),
                        const Text('Size', textAlign: TextAlign.end),
                        const Padding(
                          padding: EdgeInsetsDirectional.only(start: 16),
                          child: Text('Modified'),
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    controller: controller,
                    itemExtent: 44,
                    itemCount: files.length,
                    itemBuilder: (context, index) {
                      final file = files[index];
                      final folder = p.windows.dirname(file.path);
                      final active = selected == file.path;
                      final excerpt = evidence?.call(file);
                      final open = canOpenResult(file)
                          ? () => onAction(file, ResultAction.open)
                          : null;
                      return Material(
                        key: ValueKey(file.path),
                        color: active
                            ? colors.secondaryContainer
                            : index.isEven
                            ? colors.surface
                            : colors.surfaceContainerLow,
                        child: InkWell(
                          onTap: () {
                            if (last == file.path &&
                                watch.elapsedMilliseconds < 350 &&
                                canOpenResult(file)) {
                              last = null;
                              onAction(file, ResultAction.open);
                            } else {
                              last = file.path;
                              watch.reset();
                              onSelect(file.path);
                            }
                          },
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: colors.outlineVariant.withValues(
                                    alpha: 0.55,
                                  ),
                                ),
                              ),
                            ),
                            child: columns(
                              Row(
                                children: [
                                  widget.thumbnail?.call(file) ??
                                      ResultKindIcon(file: file),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: excerpt == null
                                        ? _cell(file.name)
                                        : Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            children: [
                                              _cell(file.name),
                                              DefaultTextStyle(
                                                style: theme
                                                    .textTheme
                                                    .bodySmall!
                                                    .copyWith(
                                                      color: colors
                                                          .onSurfaceVariant,
                                                    ),
                                                child: _cell(excerpt),
                                              ),
                                            ],
                                          ),
                                  ),
                                  if (open != null)
                                    _action(
                                      Icons.open_in_new,
                                      file.isDirectory
                                          ? 'Open folder'
                                          : 'Open file',
                                      open,
                                    ),
                                ],
                              ),
                              Row(
                                children: [
                                  Expanded(child: _cell(folder)),
                                  _action(
                                    Icons.folder_open_outlined,
                                    'Open containing folder',
                                    () => onAction(file, ResultAction.reveal),
                                  ),
                                  _action(
                                    Icons.copy_outlined,
                                    'Copy file path',
                                    () => onAction(file, ResultAction.copy),
                                  ),
                                  const SizedBox(width: 8),
                                ],
                              ),
                              Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: Text(
                                  file.isDirectory || file.bytes < 0
                                      ? '—'
                                      : formatSize(file.bytes),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsetsDirectional.only(
                                  start: 16,
                                ),
                                child: _cell(
                                  file.modified <= 0
                                      ? '—'
                                      : formatModified(context, file.modified),
                                ),
                              ),
                              file,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _cell(String value) => Tooltip(
    message: value,
    child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis),
  );

  Widget _action(IconData icon, String label, VoidCallback action) =>
      IconButton(
        iconSize: 17,
        constraints: const BoxConstraints.tightFor(width: 31, height: 35),
        padding: EdgeInsets.zero,
        onPressed: action,
        tooltip: label,
        icon: Icon(icon),
      );
}

class ResultKindIcon extends StatelessWidget {
  const ResultKindIcon({super.key, required this.file});

  final FileResult file;

  @override
  Widget build(BuildContext context) {
    final extension = p.extension(file.name).toLowerCase();
    final (label, glyph, light, dark) = file.isDirectory
        ? ('Folder', Icons.folder_rounded, 0xff8a5600, 0xffffc45c)
        : switch (extension) {
            '.pdf' => (
              'PDF document',
              Icons.picture_as_pdf_rounded,
              0xffa62935,
              0xffff8c96,
            ),
            '.doc' || '.docx' || '.odt' || '.rtf' => (
              'Text document',
              Icons.description_rounded,
              0xff245ab7,
              0xff9bbcff,
            ),
            '.xls' || '.xlsx' || '.ods' || '.csv' => (
              'Spreadsheet',
              Icons.table_chart_rounded,
              0xff217046,
              0xff82dca8,
            ),
            '.jpg' ||
            '.jpeg' ||
            '.png' ||
            '.gif' ||
            '.webp' ||
            '.bmp' ||
            '.svg' => ('Image', Icons.image_rounded, 0xff00728a, 0xff7ddfea),
            '.mp4' || '.mkv' || '.mov' || '.webm' || '.avi' => (
              'Video',
              Icons.video_file_rounded,
              0xff6a42ac,
              0xffc7a6ff,
            ),
            '.mp3' || '.wav' || '.flac' || '.ogg' || '.m4a' => (
              'Audio',
              Icons.audio_file_rounded,
              0xff87530c,
              0xffefb976,
            ),
            '.txt' || '.md' => (
              'Plain text',
              Icons.article_outlined,
              0xff52615d,
              0xffbdd0c9,
            ),
            _ => (
              'File',
              Icons.insert_drive_file_outlined,
              0xff52615d,
              0xffbdd0c9,
            ),
          };
    return Icon(
      glyph,
      size: 23,
      semanticLabel: label,
      color: Color(
        Theme.of(context).brightness == Brightness.dark ? dark : light,
      ),
    );
  }
}

class ResultThumbnail extends StatefulWidget {
  const ResultThumbnail({
    super.key,
    required this.load,
    required this.fallback,
    this.width = 88,
  });
  final Future<Uint8List?> Function()? load;
  final Widget fallback;
  final int width;
  @override
  State<ResultThumbnail> createState() => _ResultThumbnailState();
}

class _ResultThumbnailState extends State<ResultThumbnail> {
  // One decoder slot for visible thumbnails, separate from the selected preview.
  static Future<void> queue = Future.value();
  Uint8List? bytes;
  @override
  void initState() {
    super.initState();
    if (widget.load == null) return;
    queue = queue.then((_) async {
      if (!mounted) return;
      try {
        final image = await widget.load?.call();
        if (mounted && image != null) setState(() => bytes = image);
      } catch (_) {
        /* Keep the type icon for unavailable media. */
      }
    });
  }

  @override
  Widget build(BuildContext context) => bytes == null
      ? widget.fallback
      : ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.memory(
            bytes!,
            fit: BoxFit.cover,
            cacheWidth: widget.width,
            errorBuilder: (_, _, _) => widget.fallback,
          ),
        );
}
