import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'metadata.dart';
import 'result_details.dart';

const searchModes = ['Smart search', 'Filename', 'Words'];
const categories = {
  FileKind.all: Icons.grid_view,
  FileKind.documents: Icons.description_outlined,
  FileKind.photos: Icons.image_outlined,
  FileKind.videos: Icons.video_library_outlined,
  FileKind.audio: Icons.graphic_eq,
  FileKind.folders: Icons.folder_outlined,
};
ThemeData workspaceTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final base = ColorScheme.fromSeed(
    seedColor: const Color(0xff35785e),
    brightness: brightness,
  );
  final colors = dark
      ? base.copyWith(
          surface: const Color(0xff141618),
          surfaceContainer: const Color(0xff1b1e21),
          surfaceContainerLow: const Color(0xff181b1d),
          surfaceContainerHigh: const Color(0xff23272b),
          outlineVariant: const Color(0xff34393e),
          onSurface: const Color(0xffeceef0),
          primary: const Color(0xff80cbb3),
          secondaryContainer: const Color(0xff263d36),
        )
      : base;
  return ThemeData(
    colorScheme: colors,
    fontFamily: 'Segoe UI',
    visualDensity: VisualDensity.compact,
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: colors.surfaceContainer,
      contentPadding: const EdgeInsets.all(14),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
    ),
    chipTheme: ChipThemeData(
      side: BorderSide.none,
      backgroundColor: colors.surface,
      selectedColor: colors.secondaryContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
    ),
    dividerColor: colors.outlineVariant,
  );
}

class SettingsWorkspace extends StatelessWidget {
  const SettingsWorkspace({
    super.key,
    required this.index,
    required this.onPage,
    required this.back,
    required this.children,
  });
  final int index;
  final ValueChanged<int> onPage;
  final VoidCallback back;
  final List<Widget> children;
  static const tabs = [
    'General',
    'Search',
    'Search locations',
    'Indexing',
    'Performance',
    'AI integrations',
    'Privacy',
    'Advanced',
    'About',
  ];
  static const icons = [
    Icons.desktop_windows_outlined,
    Icons.search,
    Icons.folder_outlined,
    Icons.layers_outlined,
    Icons.speed,
    Icons.hub_outlined,
    Icons.shield_outlined,
    Icons.tune,
    Icons.info_outline,
  ];
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = theme.colorScheme;
    final narrow = MediaQuery.sizeOf(context).width < 880;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): back},
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(
            leading: BackButton(onPressed: back),
            title: const Text('Settings'),
          ),
          body: Row(
            children: [
              SizedBox(
                width: narrow ? 64 : 226,
                child: ListView(
                  padding: const EdgeInsets.all(10),
                  children: [
                    for (int i = 0; i < tabs.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 5),
                        child: Tooltip(
                          message: tabs[i],
                          child: Material(
                            color: index == i
                                ? c.secondaryContainer
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(8),
                            child: narrow
                                ? IconButton(
                                    onPressed: () => onPage(i),
                                    icon: Icon(icons[i]),
                                  )
                                : ListTile(
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    selected: index == i,
                                    leading: Icon(icons[i], size: 21),
                                    title: Text(tabs[i]),
                                    onTap: () => onPage(i),
                                  ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: ListView(
                  key: ValueKey(index),
                  padding: EdgeInsets.all(narrow ? 12 : 28),
                  children: [
                    Row(
                      children: [
                        Icon(icons[index], size: 28, color: c.primary),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Text(
                            tabs[index],
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    Material(
                      color: c.surfaceContainer,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(color: c.outlineVariant),
                      ),
                      child: Padding(
                        padding: EdgeInsets.all(narrow ? 6 : 16),
                        child: Column(children: children),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget highlighted(String text, String query, int lines) {
  final tokens = query
      .trim()
      .split(RegExp(r'\s+'))
      .where((t) => t.length >= 2)
      .take(16)
      .map(RegExp.escape)
      .join('|');
  if (tokens.isEmpty)
    return Text(text, maxLines: lines, overflow: TextOverflow.ellipsis);
  final spans = <TextSpan>[];
  text.splitMapJoin(
    RegExp(tokens, caseSensitive: false),
    onMatch: (m) {
      spans.add(
        TextSpan(
          text: m[0],
          style: const TextStyle(
            backgroundColor: Color(0xfff2e495),
            color: Colors.black,
          ),
        ),
      );
      return '';
    },
    onNonMatch: (s) {
      spans.add(TextSpan(text: s));
      return '';
    },
  );
  return Text.rich(
    TextSpan(children: spans),
    maxLines: lines,
    overflow: TextOverflow.ellipsis,
  );
}

Widget _menu(FileResult f, ValueChanged<ResultAction> action) =>
    PopupMenuButton<ResultAction>(
      icon: const Icon(Icons.more_horiz),
      onSelected: action,
      itemBuilder: (_) => _items(f),
    );
List<PopupMenuEntry<ResultAction>> _items(FileResult f) => [
  if (canOpenResult(f))
    const PopupMenuItem(value: ResultAction.open, child: Text('Open')),
  const PopupMenuItem(
    value: ResultAction.reveal,
    child: Text('Open containing folder'),
  ),
  const PopupMenuItem(value: ResultAction.copy, child: Text('Copy full path')),
];

class WorkspaceCard extends StatefulWidget {
  const WorkspaceCard({
    super.key,
    required this.file,
    required this.selected,
    required this.grid,
    required this.query,
    required this.excerpt,
    required this.badge,
    required this.date,
    required this.size,
    required this.load,
    required this.onSelect,
    required this.action,
  });
  final FileResult file;
  final bool selected, grid;
  final String query, badge, date, size;
  final String? excerpt;
  final Future<Uint8List?> Function()? load;
  final VoidCallback onSelect;
  final ValueChanged<ResultAction> action;
  @override
  State<WorkspaceCard> createState() => _WorkspaceCardState();
}

class _WorkspaceCardState extends State<WorkspaceCard> {
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final f = widget.file;
    final title = Text(
      f.name,
      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    final menu = _menu(f, widget.action);
    final icon = ResultKindIcon(file: f);
    return Padding(
      padding: EdgeInsets.only(bottom: widget.grid ? 0 : 4),
      child: Material(
        color: widget.selected
            ? c.secondaryContainer
            : widget.grid
            ? c.surfaceContainer
            : c.surface,
        shape: RoundedRectangleBorder(
          side: BorderSide(
            color: widget.selected ? c.primary : c.outlineVariant,
          ),
          borderRadius: BorderRadius.circular(8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onSelect,
          onDoubleTap: canOpenResult(f)
              ? () => widget.action(ResultAction.open)
              : null,
          onSecondaryTapDown: (d) async {
            final choice = await showMenu<ResultAction>(
              context: context,
              position: RelativeRect.fromSize(
                d.globalPosition & Size.zero,
                MediaQuery.sizeOf(context),
              ),
              items: _items(f),
            );
            if (mounted && choice != null) widget.action(choice);
          },
          child: widget.grid
              ? Column(
                  children: [
                    Expanded(
                      child: SizedBox.expand(
                        child: ResultThumbnail(
                          load: widget.load,
                          fallback: Center(child: icon),
                          width: 320,
                        ),
                      ),
                    ),
                    ListTile(
                      dense: true,
                      title: title,
                      subtitle: Text(widget.date),
                      trailing: menu,
                    ),
                  ],
                )
              : Padding(
                  padding: const EdgeInsets.fromLTRB(14, 11, 6, 11),
                  child: Row(
                    children: [
                      SizedBox.square(
                        dimension: 40,
                        child: ResultThumbnail(
                          load: widget.load,
                          fallback: icon,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            title,
                            const SizedBox(height: 3),
                            Tooltip(
                              message: f.path,
                              child: Text(
                                p.windows.dirname(f.path),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: c.onSurfaceVariant,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                            if (widget.excerpt case final text?)
                              Padding(
                                padding: const EdgeInsets.only(top: 5),
                                child: highlighted(text, widget.query, 2),
                              ),
                          ],
                        ),
                      ),
                      if (MediaQuery.sizeOf(context).width > 950)
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              widget.badge,
                              style: TextStyle(color: c.primary, fontSize: 12),
                            ),
                            Text(
                              '${widget.date}  ${widget.size}',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ],
                        ),
                      menu,
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}

class WorkspacePreview extends StatelessWidget {
  const WorkspacePreview({
    super.key,
    required this.file,
    required this.image,
    required this.excerpt,
    required this.query,
    required this.info,
    this.pdf,
    required this.onClose,
    required this.onAction,
  });
  final FileResult file;
  final Future<Uint8List?>? image;
  final String? excerpt;
  final String query, info;
  final Widget? pdf;
  final VoidCallback onClose;
  final ValueChanged<ResultAction> onAction;
  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surfaceContainer,
    child: image != null
        ? Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Tooltip(
                        message: file.path,
                        child: Text(
                          file.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    _menu(file, onAction),
                    IconButton(
                      onPressed: onClose,
                      tooltip: 'Close preview',
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                Expanded(
                  child: Center(
                    child: FutureBuilder<Uint8List?>(
                      future: image,
                      builder: (_, snapshot) =>
                          snapshot.connectionState != ConnectionState.done
                          ? const CircularProgressIndicator()
                          : snapshot.data == null
                          ? const Text('Preview unavailable')
                          : Image.memory(
                              snapshot.data!,
                              fit: BoxFit.contain,
                              errorBuilder: (_, _, _) =>
                                  const Text('Preview unavailable'),
                            ),
                    ),
                  ),
                ),
                if (excerpt case final text?)
                  Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          )
        : ListView(
            primary: false,
            padding: const EdgeInsets.all(16),
            children: [
              Row(
                children: [
                  ResultKindIcon(file: file),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      file.name,
                      style: Theme.of(context).textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  _menu(file, onAction),
                  IconButton(
                    onPressed: onClose,
                    tooltip: 'Close preview',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              SelectableText(p.windows.dirname(file.path)),
              const Divider(height: 24),
              if (pdf != null) pdf!,
              if (excerpt case final text?) ...[
                Text('Matches', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                SelectionArea(child: highlighted(text, query, 24)),
              ],
              const SizedBox(height: 16),
              Text(info),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                children: [
                  if (canOpenResult(file))
                    FilledButton.icon(
                      onPressed: () => onAction(ResultAction.open),
                      icon: const Icon(Icons.open_in_new),
                      label: const Text('Open'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () => onAction(ResultAction.reveal),
                    icon: const Icon(Icons.folder_open),
                    label: const Text('Folder'),
                  ),
                  IconButton(
                    tooltip: 'Copy full path',
                    onPressed: () => onAction(ResultAction.copy),
                    icon: const Icon(Icons.copy),
                  ),
                ],
              ),
            ],
          ),
  );
}

class PdfPane extends StatefulWidget {
  const PdfPane({super.key, required this.pages, required this.load});
  final Set<int> pages;
  final Future<(int, Uint8List?)?> Function(int) load;
  @override
  State<PdfPane> createState() => _PdfPaneState();
}

class _PdfPaneState extends State<PdfPane> {
  late int page;
  late Future<(int, Uint8List?)?> result;
  double zoom = 1;
  @override
  void initState() {
    super.initState();
    _open(widget.pages.first);
  }

  void _open(int n) {
    page = n;
    result = widget.load(page).catchError((Object _) => null);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<(int, Uint8List?)?>(
    future: result,
    builder: (_, snapshot) {
      if (snapshot.connectionState != ConnectionState.done)
        return const LinearProgressIndicator();
      final data = snapshot.data;
      if (data == null || data.$2 == null)
        return const Text('Preview unavailable');
      return Column(
        children: [
          SizedBox(
            height: 340,
            child: ClipRect(
              child: InteractiveViewer(
                key: ValueKey((page, zoom)),
                minScale: 1,
                maxScale: 4,
                transformationController: null,
                child: Transform.scale(
                  scale: zoom,
                  child: Image.memory(
                    data.$2!,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) =>
                        const Text('Preview unavailable'),
                  ),
                ),
              ),
            ),
          ),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: 'Previous page',
                onPressed: page > 1
                    ? () => setState(() => _open(page - 1))
                    : null,
                icon: const Icon(Icons.chevron_left),
              ),
              Text('$page / ${data.$1}'),
              IconButton(
                tooltip: 'Next page',
                onPressed: page < data.$1
                    ? () => setState(() => _open(page + 1))
                    : null,
                icon: const Icon(Icons.chevron_right),
              ),
              IconButton(
                tooltip: 'Zoom out',
                onPressed: zoom > 1 ? () => setState(() => zoom -= .25) : null,
                icon: const Icon(Icons.remove),
              ),
              IconButton(
                tooltip: 'Zoom in',
                onPressed: zoom < 3 ? () => setState(() => zoom += .25) : null,
                icon: const Icon(Icons.add),
              ),
            ],
          ),
          if (widget.pages.length > 1)
            Wrap(
              children: [
                for (final n in widget.pages)
                  TextButton(
                    onPressed: () => setState(() => _open(n)),
                    child: Text('Page $n'),
                  ),
              ],
            ),
        ],
      );
    },
  );
}
