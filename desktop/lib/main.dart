import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'connector_search.dart';
import 'content_index.dart';
import 'content_progress.dart';
import 'content_result_updates.dart';
import 'content_worker.dart';
import 'cuda_power.dart';
import 'embedding_selection.dart';
import 'embedding_settings.dart';
import 'index_worker.dart';
import 'media_formats.dart';
import 'mcp_share.dart';
import 'metadata.dart';
import 'ntfs_source.dart';
import 'result_details.dart';
import 'scope_setup.dart';
import 'windows_files.dart';

import 'workspace.dart';

void main() => runApp(const SearchApp());

class SearchApp extends StatefulWidget {
  const SearchApp({super.key});

  @override
  State<SearchApp> createState() => _SearchAppState();
}

class _SearchAppState extends State<SearchApp> {
  ThemeMode _theme = ThemeMode.system;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Intelligent Local Search',
    debugShowCheckedModeBanner: false,
    theme: workspaceTheme(Brightness.light),
    darkTheme: workspaceTheme(Brightness.dark),
    themeMode: _theme,
    home: SearchWindow(
      theme: _theme,
      onTheme: (theme) => setState(() => _theme = theme),
    ),
  );
}

class SearchWindow extends StatefulWidget {
  const SearchWindow({super.key, required this.theme, required this.onTheme});

  final ThemeMode theme;
  final ValueChanged<ThemeMode> onTheme;

  @override
  State<SearchWindow> createState() => _SearchWindowState();
}

class _SearchWindowState extends State<SearchWindow> {
  final _query = TextEditingController();
  final _extension = TextEditingController();
  final _folder = TextEditingController();
  final _size = TextEditingController();
  IndexWorker? _worker;
  String? _profile;
  ContentWorker? _content;
  ContentStatus? _contentStatus;
  Timer? _contentDebounce;
  int _contentRequest = 0;
  int? _activeContentRequest;
  int? _contentQueriedRevision;
  int? _contentCatalogRevision;
  Future<void>? _contentOpening;
  bool _contentSetting = false;
  int? _contentDurationMs;
  Map<String, int>? _contentQueryTimings;
  String? _contentSearchStage;
  String? _contentSearchOutcome;
  bool _contentSearchStopped = false;
  int _contentBackgroundRefreshes = 0;
  int _contentBackgroundResultChanges = 0;
  DateTime? _lastContentSearch;
  Map<String, ContentHit> _contentHits = {};
  IndexStatus? _status;
  Timer? _poll;
  Timer? _debounce;
  int _request = 0;
  int? _firstResultsMs;
  Map<String, Object>? _lastRetrieval;
  int? _searchedRevision;
  int? _milliseconds;
  int? _searchOffset;
  DateTime? _lastProgressSearch;
  Coverage? _coverage;
  SearchResults _result = const SearchResults([], limited: false);
  SearchOrder _order = SearchOrder.relevance;
  FileKind _kind = FileKind.all;
  String _drive = '';
  List<String> _drives = [];
  List<SearchScope> _scopes = [];
  List<SearchScope> _exclusions = [];
  LocationSelectionMode _selectionMode = LocationSelectionMode.selected;
  DateTime? _modifiedSince;
  String? _selected;

  String _mode = 'Smart search';
  bool _grid = false, _previewOn = true;
  double _pane = 0;
  int _section = 0;
  bool _savingLocations = false;
  bool _loadingLocations = false;
  int? _locationSaveMs;
  int? _locationsLoadMs;
  List<Map<String, Object>> _recentEvents = [];
  final _resultsFocus = FocusNode();
  final _scroll = ScrollController();
  Future<void> _writes = Future.value();
  String get _view => _grid
      ? 'Grid'
      : _details
      ? 'Table'
      : 'List';
  void _saveUi() {
    if (_profile == null) return;
    final path = p.join(_profile!, 'workspace.json');
    final json = jsonEncode({
      'mode': _mode,
      'view': _view,
      'preview': _previewOn,
      'width': _pane,
      'order': _order.name,
    });
    _writes = _writes
        .then((_) async {
          await File(path).writeAsString(json, flush: true);
        })
        .catchError((Object e) {
          if (mounted) _showMessage('Could not save display preferences.');
        });
  }

  void _restoreUi() {
    try {
      final f = File(p.join(_profile!, 'workspace.json'));
      if (!f.existsSync()) return;
      final data = jsonDecode(f.readAsStringSync());
      if (searchModes.contains(data['mode'])) _mode = data['mode'] as String;
      _grid = data['view'] == 'Grid';
      _details = data['view'] == 'Table';
      _previewOn = data['preview'] != false;
      _pane = (data['width'] as num).toDouble();
      _order = SearchOrder.values.byName(data['order'] as String);
    } catch (_) {}
  }

  void _switchView(String view) {
    setState(() {
      _grid = view == 'Grid';
      _details = view == 'Table';
    });
    _saveUi();
  }

  void _switchMode(String? value) {
    if (value == null || value == _mode) return;
    setState(() => _mode = value);
    _saveUi();
    _scheduleSearch();
  }

  void _togglePreview() {
    setState(() => _previewOn = !_previewOn);
    if (_selected != null) _selectResult(_selected!);
    _saveUi();
  }

  void _settingsBack() {
    setState(() => _settings = false);
    _queryFocus.requestFocus();
  }

  void _go(int delta) {
    final list = _displayedFiles;
    if (list.isEmpty) return;
    final i = (list.indexWhere((f) => f.path == _selected) + delta).clamp(
      0,
      list.length - 1,
    );
    _selectResult(list[i].path);
    _resultsFocus.requestFocus();
    if (_scroll.positions.length == 1) {
      final s = _scroll.position;
      final y = (i / list.length) * (s.maxScrollExtent + s.viewportDimension);
      if (y < s.pixels || y > s.pixels + s.viewportDimension - 95)
        s.jumpTo((y - s.viewportDimension / 2).clamp(0, s.maxScrollExtent));
    }
  }

  void _act(ResultAction action) {
    final f = _displayedFiles.where((x) => x.path == _selected).firstOrNull;
    if (f != null && (action != ResultAction.open || canOpenResult(f)))
      unawaited(_action(f, action));
  }

  String _badge(FileResult file) {
    final h = _contentHits[file.path.toLowerCase()];
    if (h == null) return _query.text.isEmpty ? '' : 'Filename';
    if (h.kind == 'frame' || h.kind == 'photo' || h.kind == 'pdf-page')
      return 'Visual match';
    if (h.kind == 'sound') return 'Sound match';
    return h.words ? 'Text match' : 'Related content';
  }

  Future<Uint8List?>? _mediaPreview;
  String? _error;
  bool _editing = false;
  bool _filters = false;
  bool _searching = false;
  bool _showSearchProgress = false;
  bool _searchAgain = false;
  bool _polling = false;
  bool _settings = false;
  bool _installing = false;
  List<String> _history = [];
  bool _keepsHistory = false;
  bool _details = true;
  McpShare? _mcpShare;
  bool _mcpChanging = false;
  final _queryFocus = FocusNode();

  bool get _hasFilters =>
      _kind != FileKind.all ||
      _drive.isNotEmpty ||
      _extension.text.trim().isNotEmpty ||
      _folder.text.trim().isNotEmpty ||
      _size.text.isNotEmpty ||
      _modifiedSince != null;

  List<FileResult> get _displayedFiles {
    if (_contentHits.isEmpty) return _result.files;
    final byPath = {
      for (final file in _result.files) file.path.toLowerCase(): file,
    };
    for (final entry in _contentHits.entries) {
      final hit = entry.value;
      byPath.putIfAbsent(
        entry.key,
        () => (
          path: hit.path,
          name: p.windows.basename(hit.path),
          bytes: hit.size,
          modified: hit.modified ~/ 1000,
          isDirectory: false,
        ),
      );
    }
    final files = byPath.values.toList();
    switch (_order) {
      case SearchOrder.relevance:
        break;
      case SearchOrder.name:
        files.sort((a, b) {
          final name = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          return name == 0 ? a.path.compareTo(b.path) : name;
        });
      case SearchOrder.modified:
        files.sort((a, b) {
          final date = b.modified.compareTo(a.modified);
          return date == 0 ? a.path.compareTo(b.path) : date;
        });
    }
    return files;
  }

  String? _evidence(FileResult file) {
    final hit = _contentHits[file.path.toLowerCase()];
    if (hit == null) return null;
    final unit = p.windows.extension(file.path).toLowerCase() == '.pdf'
        ? 'Page'
        : 'Line';
    String location(String kind, int first, int last) => switch (kind) {
      'photo' => 'Photo match',
      'pdf-page' => 'Page $first (visual)',
      'frame' => 'Video ${_timestamp(first)}',
      'sound' => 'Sound ${_timestamp(first)}',
      _ when first == last => '$unit $first',
      _ => '${unit}s $first–$last',
    };
    return [
      location(hit.kind, hit.first, hit.last),
      for (final item in hit.additional)
        location(item.kind, item.first, item.last),
      if (hit.text.isNotEmpty) hit.text.replaceAll(RegExp(r'\s+'), ' '),
    ].join(' · ');
  }

  static String _timestamp(int ms) {
    final seconds = ms ~/ 1000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  bool _manualSelection = false;
  Object? _autoKey;
  bool get _pending =>
      _debounce != null ||
      _searchAgain ||
      (_searching && _showSearchProgress) ||
      _contentSearchStage != null;
  bool get _partial =>
      _error != null ||
      const {
        'cancelled',
        'word-timeout',
        'word-failed',
        'meaning-timeout',
        'meaning-failed',
        'words-only',
      }.contains(_contentSearchOutcome);
  String get _progressText => _contentSearchStage?.contains('meaning') == true
      ? 'Searching by meaning…'
      : 'Searching…';

  int? _frame(String path) {
    if (MediaFormats.kindOf(path) != MediaKind.video) return null;
    final hit = _contentHits[path.toLowerCase()];
    return hit?.kind == 'frame' ? hit?.first ?? 0 : 0;
  }

  Future<Uint8List?> Function()? _thumb(FileResult file) {
    final worker = _content;
    final kind = MediaFormats.kindOf(file.path);
    if (worker == null ||
        file.isDirectory ||
        (kind != MediaKind.photo && kind != MediaKind.video))
      return null;
    final time = _frame(file.path);
    return () => worker.request<Uint8List?>('thumbnail', (file.path, time));
  }

  void _autoPreview(List<FileResult> files) {
    if (_manualSelection ||
        !_previewOn ||
        _grid ||
        _query.text.trim().isEmpty ||
        files.isEmpty ||
        MediaQuery.sizeOf(context).width < 1080)
      return;
    final first = files.first;
    final key = (
      first.path,
      first.modified,
      first.bytes,
      _frame(first.path),
      _content,
    );
    if (_selected == first.path && key == _autoKey) return;
    final request = _request;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _settings ||
          _editing ||
          _manualSelection ||
          !_previewOn ||
          _grid ||
          request != _request ||
          _displayedFiles.firstOrNull?.path != first.path)
        return;
      _autoKey = key;
      _selectResult(first.path, automatic: true);
    });
  }

  void _selectResult(String path, {bool automatic = false}) {
    if (!automatic) {
      _manualSelection = true;
      _resultsFocus.requestFocus();
    }
    final worker = _content;
    final showImage =
        _previewOn &&
        (MediaFormats.kindOf(path) == MediaKind.photo || _frame(path) != null);

    if (!showImage && worker != null && _mediaPreview != null) {
      unawaited(
        worker.request<void>('cancel-preview').catchError((Object _) {}),
      );
    }
    setState(() {
      _selected = path;
      _mediaPreview = showImage && worker != null
          ? worker
                .request<Uint8List?>('preview', (path, _frame(path)))
                .catchError((Object _) => null)
          : null;
    });
  }

  Widget _modeMenu() => DropdownButtonHideUnderline(
    child: DropdownButton<String>(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      value: _mode,
      onChanged: _switchMode,
      items: [
        for (final s in searchModes)
          DropdownMenuItem(
            value: s,
            child: Tooltip(
              message: switch (s) {
                'Filename' =>
                  'Search only file and folder names, allowing some spelling differences.',
                'Words' =>
                  'Search names and words in indexed documents. Skip meaning search.',
                _ =>
                  'Search names, words and related content by meaning when available.',
              },
              child: Text(s),
            ),
          ),
      ],
    ),
  );
  Widget _viewPicker() => SegmentedButton<String>(
    showSelectedIcon: false,
    style: const ButtonStyle(visualDensity: VisualDensity.compact),
    segments: const [
      ButtonSegment(
        value: 'List',
        label: Text('List'),
        icon: Icon(Icons.view_list_outlined),
      ),
      ButtonSegment(
        value: 'Table',
        label: Text('Table'),
        icon: Icon(Icons.table_rows_outlined),
      ),
      ButtonSegment(
        value: 'Grid',
        label: Text('Grid'),
        icon: Icon(Icons.grid_view_outlined),
      ),
    ],
    selected: {_view},
    onSelectionChanged: (v) => _switchView(v.single),
  );
  Widget _withPreview(List<FileResult> files, Widget results) {
    final file = files.where((f) => f.path == _selected).firstOrNull;
    final body = Focus(
      focusNode: _resultsFocus,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        if (event.logicalKey == LogicalKeyboardKey.space) {
          _togglePreview();
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.enter) {
          _act(
            HardwareKeyboard.instance.isControlPressed
                ? ResultAction.reveal
                : ResultAction.open,
          );
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: results,
    );
    if (file == null || !_previewOn) return body;

    final panel = WorkspacePreview(
      key: ValueKey((
        file.path,
        file.modified,
        file.bytes,
        _contentHits[file.path.toLowerCase()]?.first,
        _status?.revision,
      )),
      pdf: p.extension(file.path).toLowerCase() == '.pdf' && _content != null
          ? PdfPane(
              pages: {
                _contentHits[file.path.toLowerCase()]?.first ?? 1,
                for (final h
                    in _contentHits[file.path.toLowerCase()]?.additional ??
                        <EvidenceLocation>[])
                  h.first,
              },
              load: (page) => _content!.request<(int, Uint8List?)?>(
                'pdf-preview',
                (file.path, page, file.modified, file.bytes),
              ),
            )
          : null,
      file: file,
      image: _mediaPreview,
      excerpt: _evidence(file),
      query: _query.text,
      info:
          '${_formatResultModified(context, file.modified)} · ${file.isDirectory ? "Folder" : _formatBytes(file.bytes)}',
      onClose: _togglePreview,
      onAction: (a) => _action(file, a),
    );
    return LayoutBuilder(
      builder: (_, box) {
        final width = box.maxWidth;
        if (width < 1040)
          return Stack(
            children: [
              Positioned.fill(child: body),
              Positioned.fill(
                left: width * .15,
                child: Material(elevation: 8, child: panel),
              ),
            ],
          );
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: body),
            MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragUpdate: (d) => setState(
                  () =>
                      _pane = ((_pane == 0 ? width * .38 : _pane) - d.delta.dx)
                          .clamp(320, width * .52),
                ),
                onHorizontalDragEnd: (_) => _saveUi(),
                child: const VerticalDivider(width: 12),
              ),
            ),
            SizedBox(
              width: (_pane == 0 ? width * (_grid ? 0.32 : 0.41) : _pane).clamp(
                320,
                width * .52,
              ),
              child: panel,
            ),
          ],
        );
      },
    );
  }

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final local =
          Platform.environment['ILS_PROFILE_ROOT'] ??
          Platform.environment['LOCALAPPDATA'];
      if (local == null || local.isEmpty)
        throw StateError('Windows app data is unavailable.');
      final directory = Directory(p.join(local, 'IntelligentLocalSearch'));
      final fresh = !File(
        p.join(directory.path, 'metadata.sqlite'),
      ).existsSync();
      await directory.create(recursive: true);
      final worker = await IndexWorker.start(
        p.join(directory.path, 'metadata.sqlite'),
      );
      if (!mounted) {
        worker.close();
        return;
      }
      _worker = worker;
      _profile = directory.path;
      final theme = await worker.request<String>('theme');
      if (mounted) widget.onTheme(ThemeMode.values.byName(theme));
      final details = await worker.request<bool>('details-view');
      if (mounted)
        setState(() {
          _details = fresh ? false : details;
          _restoreUi();
        });
      await _loadHistory();
      await _loadScopes();
      unawaited(_openContent());
      await _pollStatus();
      if (mounted)
        _poll = Timer.periodic(
          const Duration(seconds: 2),
          (_) => unawaited(_pollStatus()),
        );
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    }
  }

  Future<void> _loadScopes() async {
    final timer = Stopwatch()..start();
    final drives = await _worker!.request<List<String>>('drives');
    final saved = await _worker!.request<SavedLocations>('locations');
    if (mounted)
      setState(() {
        _drives = drives;
        _applyLocations(saved);
        _locationsLoadMs = timer.elapsedMilliseconds;
      });
  }

  void _applyLocations(SavedLocations saved) {
    _scopes = saved.scopes;
    _exclusions = saved.exclusions;
    _selectionMode = saved.mode;
    if (!_searchDrives.contains(_drive)) _drive = '';
  }

  List<String> get _searchDrives => _drives
      .where(
        (drive) =>
            _scopes.any((scope) => p.windows.rootPrefix(scope.root) == drive),
      )
      .toList();

  Future<void> _loadHistory() async {
    final enabled = await _worker!.request<bool>('keeps-history');
    final list = await _worker!.request<List<String>>('history');
    if (mounted) {
      setState(() {
        _history = list;
        _keepsHistory = enabled;
      });
    }
  }

  Future<void> _pollStatus() async {
    if (_savingLocations || _polling || _worker == null) return;
    _polling = true;
    try {
      final next = await _worker!.request<IndexStatus>('status');
      if (!mounted) return;
      final changed = _searchedRevision != next.revision;
      setState(() => _status = next);
      await _pollContent();
      if (!mounted) return;
      if (!next.configured || _editing || _searching || _debounce != null)
        return;

      final now = DateTime.now();
      final preservePage =
          _searchOffset != null ||
          next.scanning &&
              _lastProgressSearch != null &&
              (_result.files.isNotEmpty ||
                  _query.text.isNotEmpty ||
                  _hasFilters) &&
              now.difference(_lastProgressSearch!).inSeconds < 6;
      if (changed && !preservePage) {
        _lastProgressSearch = next.scanning ? now : null;
        await _search(showProgress: false);
      }
      if (!mounted || _searching || _debounce != null) return;
      final request = _request;
      final coverage = await _worker!.request<Coverage?>('coverage');
      if (mounted && request == _request) setState(() => _coverage = coverage);
    } catch (error) {
      if (mounted && !_savingLocations)
        setState(() => _error = _message(error));
    } finally {
      _polling = false;
    }
  }

  void _scheduleSearch() {
    _manualSelection = false;
    _autoKey = null;
    _result = const SearchResults([], limited: false);
    _error = null;
    _scheduleContent(clear: true);
    _searchOffset = null;
    _lastProgressSearch = null;
    _request++;
    _searchAgain = _searching;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 16), () {
      _debounce = null;
      unawaited(_search());
    });
  }

  SearchSpec _searchSpec({int offset = 0}) {
    final minKb = int.tryParse(_size.text.trim());
    return SearchSpec(
      _query.text,
      extension: _extension.text,
      directory: _folder.text,
      drive: _drive,
      modifiedSince: _modifiedSince,
      minimumBytes: minKb == null ? null : minKb * 1000,
      order: _order,
      kind: _kind,
      offset: offset,
    );
  }

  Future<void> _openContent() async {
    final profile = _profile;
    if (!mounted || profile == null || _content != null) {
      return;
    }
    await (_contentOpening ??= _startContent(
      profile,
    ).whenComplete(() => _contentOpening = null));
  }

  Future<void> _startContent(String profile) async {
    try {
      final content = await ContentWorker.start(
        profile,
        p.dirname(Platform.resolvedExecutable),
        _scopes,
        _exclusions,
      );
      if (!mounted) {
        await content.close();
        return;
      }
      _content = content;
      await _pollContent();
      if (mounted) _scheduleContent();
    } catch (error) {
      if (mounted && _settings) _showMessage(_message(error));
    }
  }

  Future<void> _pollContent() async {
    final worker = _content;
    if (worker == null) return;
    try {
      final revision = _status?.revision;
      if (revision != null && revision != _contentCatalogRevision) {
        await worker.request<void>('catalog', revision);
        if (_content != worker) return;
        _contentCatalogRevision = revision;
      }
      final next = await worker.request<ContentStatus>('status', _settings);
      if (!mounted || _content != worker) return;
      final previous = _contentStatus;
      if (previous != next) setState(() => _contentStatus = next);
      if (next.clear case final clear? when clear != previous?.clear) {
        unawaited(_logClear(clear));
      }
      if (!next.busy &&
          next.enabled &&
          !next.paused &&
          (next.revision != previous?.revision ||
              next.notice != previous?.notice) &&
          next.elapsedMs > 0) {
        unawaited(
          _logContent(
            next.notice == null ? 'indexed' : 'failed',
            next.elapsedMs,
            next.files,
            next.skipped,
          ),
        );
      }
      if (next.revision != _contentQueriedRevision &&
          (_lastContentSearch == null ||
              (previous?.files ?? 0) == 0 && next.files > 0 ||
              (previous?.meaningFiles ?? 0) == 0 && next.meaningFiles > 0 ||
              (previous?.visualFiles ?? 0) == 0 && next.visualFiles > 0 ||
              (previous?.soundFiles ?? 0) == 0 && next.soundFiles > 0 ||
              !next.busy ||
              DateTime.now().difference(_lastContentSearch!).inSeconds >= 10)) {
        _scheduleContent();
      }
    } catch (_) {
      // Filename search remains available if the content worker is unavailable.
    }
  }

  Future<void> _contentOption(String name, [Object? value]) async {
    if (_contentSetting) return;
    setState(() => _contentSetting = true);
    try {
      await _openContent();
      final worker = _content;
      if (worker == null)
        throw StateError('File content search could not start.');
      if (name == 'clear') await _stopMcp();
      await worker.request<void>(name, value);
      await _pollContent();
      if (mounted &&
          const {
            'clear',
            'enable',
            'tree-search',
            'decision-maker',
            'decision-ranking',
            'processor',
          }.contains(name)) {
        _scheduleContent(clear: true);
      }
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    } finally {
      if (mounted) setState(() => _contentSetting = false);
    }
  }

  void _scheduleContent({bool clear = false}) {
    if (!mounted) return;
    if (!clear &&
        (_contentSearchStopped ||
            _contentDebounce?.isActive == true ||
            _activeContentRequest != null)) {
      return;
    }
    final id = ++_contentRequest;
    _contentDebounce?.cancel();
    if (clear) {
      setState(() {
        _contentHits = {};
        _selected = null;
        _mediaPreview = null;
        _contentDurationMs = null;
        _contentQueryTimings = null;
        _lastRetrieval = null;
        _contentSearchStage = null;
        _contentSearchOutcome = null;
        _contentSearchStopped = false;
      });
    }
    final worker = _content;
    if (worker == null) return;
    unawaited(worker.request<void>('cancel-search').catchError((Object _) {}));
    if (clear) {
      unawaited(
        worker.request<void>('cancel-preview').catchError((Object _) {}),
      );
    }
    final spec = _searchSpec();
    if (_mode == 'Filename' ||
        _contentStatus?.enabled != true ||
        spec.text.trim().isEmpty ||
        _editing) {
      return;
    }
    final timer = Stopwatch()..start();
    final background = !clear && _contentHits.isNotEmpty;
    final meaningEnabled = _mode == 'Smart search';
    if (!background) {
      setState(() {
        _contentSearchStage = 'Searching file contents…';
        _contentSearchOutcome = null;
      });
    }
    void publish(List<ContentHit> hits, {required bool complete}) {
      final next = publishContentHits(
        _contentHits,
        hits,
        background: background,
        complete: complete,
      );
      if (identical(next, _contentHits)) return;
      _contentHits = next;
      if (background) _contentBackgroundResultChanges++;
      final selected = _selected;
      if (selected != null &&
          !next.containsKey(selected.toLowerCase()) &&
          !_result.files.any((file) => file.path == selected)) {
        _selected = null;
        _mediaPreview = null;
      }
    }

    _contentDebounce = Timer(const Duration(milliseconds: 220), () async {
      if (background) _contentBackgroundRefreshes++;
      _lastContentSearch = DateTime.now();
      _contentQueriedRevision = _contentStatus?.revision;
      _activeContentRequest = id;
      var wordsCompleted = false;
      try {
        final wordTimer = Stopwatch()..start();
        final words = await worker
            .request<ContentResults>('search', (spec, false))
            .timeout(const Duration(seconds: 5));
        if (!mounted || id != _contentRequest) return;
        wordsCompleted = true;
        setState(() {
          publish(words.hits, complete: !meaningEnabled);
          _contentDurationMs = timer.elapsedMilliseconds;
          _contentQueryTimings = {
            'wordRoundTrip': wordTimer.elapsedMilliseconds,
            if (words.hits.isNotEmpty)
              'firstContentResult': timer.elapsedMilliseconds,
          };
          if (!background) {
            _contentSearchStage = meaningEnabled
                ? 'Looking for matches by meaning…'
                : null;
          }
          if (!meaningEnabled) _contentSearchOutcome = 'complete';
        });
        if (!meaningEnabled) return;
        final roundTrip = Stopwatch()..start();
        await for (final page in worker.meaningPages(spec)) {
          if (!mounted || id != _contentRequest) break;
          final response = page.result;
          if (!page.complete && response.hits.isEmpty) continue;
          setState(() {
            _contentDurationMs = timer.elapsedMilliseconds;
            _lastRetrieval = response.retrieval;
            if (page.complete) {
              _contentSearchOutcome = response.meaning
                  ? 'complete'
                  : 'words-only';
            }
            final timing = _contentQueryTimings!;
            if (response.hits.any((hit) => !hit.words)) {
              timing.putIfAbsent(
                'meaningResults',
                () => timer.elapsedMilliseconds,
              );
            }
            if (response.hits.isNotEmpty) {
              timing.putIfAbsent(
                'firstContentResult',
                () => timer.elapsedMilliseconds,
              );
            }
            timing.addAll({
              'queryEncoding': response.queryEncodingMs,
              'lookup': response.lookupMs,
              'meaningRoundTrip': roundTrip.elapsedMilliseconds,
              'queueAndTransfer':
                  (roundTrip.elapsedMilliseconds - response.elapsedMs).clamp(
                    0,
                    roundTrip.elapsedMilliseconds,
                  ),
            });
            publish(response.hits, complete: page.complete);
          });
        }
      } catch (error) {
        if (mounted && id == _contentRequest) {
          setState(() {
            _contentDurationMs = timer.elapsedMilliseconds;
            if (!background) {
              _contentSearchOutcome = error is TimeoutException
                  ? (wordsCompleted ? 'meaning-timeout' : 'word-timeout')
                  : (wordsCompleted ? 'meaning-failed' : 'word-failed');
            }
          });
          unawaited(
            worker.request<void>('cancel-search').catchError((Object _) {}),
          );
          unawaited(_logContent('failed', 0, 0, 0));
        }
      } finally {
        if (_activeContentRequest == id) _activeContentRequest = null;
        if (mounted && id == _contentRequest) {
          setState(() => _contentSearchStage = null);
        }
      }
    });
  }

  void _stopContentSearch() {
    _contentRequest++;
    _contentDebounce?.cancel();
    unawaited(
      _content?.request<void>('cancel-search').catchError((Object _) {}),
    );
    setState(() {
      _contentSearchStopped = true;
      _contentSearchStage = null;
      _contentSearchOutcome = 'cancelled';
    });
  }

  Future<void> _search({bool more = false, bool showProgress = true}) async {
    if (_worker == null || _editing || !mounted) return;
    if (_searching) {
      if (!more) {
        _request++;
        _searchAgain = true;
      }
      return;
    }
    _searchAgain = false;
    final id = ++_request;
    final revision = _status?.revision;
    final background = !showProgress && _result.files.isNotEmpty;
    final timer = Stopwatch()..start();
    int? firstResultsMs;
    setState(() {
      _searching = true;
      _showSearchProgress = showProgress;
    });
    try {
      final spec = _searchSpec(offset: more ? (_result.nextOffset ?? 0) : 0);
      final previous = _result.files;
      SearchResults? refreshed;
      await for (final results in _worker!.search(spec)) {
        if (!mounted || id != _request) break;
        if (results.files.isNotEmpty)
          firstResultsMs ??= timer.elapsedMilliseconds;
        if (background) {
          refreshed = results;
          continue;
        }
        setState(() {
          if (more) _searchOffset = spec.offset;
          _result = more
              ? SearchResults(
                  [...previous, ...results.files],
                  limited: results.limited,
                  nextOffset: results.nextOffset,
                )
              : results;
          _error = null;
          _firstResultsMs = firstResultsMs;
          _milliseconds = timer.elapsedMilliseconds;
        });
      }
      if (!mounted || id != _request) return;
      _searchedRevision = revision;
      setState(() {
        if (refreshed != null) {
          _result = refreshed;
          _firstResultsMs = firstResultsMs;
          _milliseconds = timer.elapsedMilliseconds;
          _error = null;
        }
        if (!_result.files.any((file) => file.path == _selected) &&
            !_contentHits.containsKey(_selected?.toLowerCase())) {
          _selected = null;
        }
      });
    } catch (error) {
      if (mounted && id == _request) setState(() => _error = _message(error));
    } finally {
      if (mounted) {
        setState(() => _searching = false);
        if (_searchAgain && _debounce == null) unawaited(_search());
      }
    }
  }

  Future<void> _setScopes(
    List<String> roots,
    bool includeHidden,
    List<String> exclusions,
    LocationSelectionMode mode,
    bool? prepareContents,
  ) async {
    if (_savingLocations) return;
    _savingLocations = true;
    final timer = Stopwatch()..start();
    try {
      await _stopMcp();
      await _contentOpening;
      final oldContent = _content;
      _content = null;
      _contentStatus = null;
      _contentCatalogRevision = null;
      _contentQueriedRevision = null;
      _scheduleContent(clear: true);
      await oldContent?.close();
      final selection = (
        roots: roots,
        includeHidden: includeHidden,
        exclusions: exclusions,
        mode: mode,
      );
      final saved = prepareContents == null
          ? await _worker!.request<SavedLocations>('configure', selection)
          : await _worker!.request<SavedLocations>('configure-first-launch', (
              selection,
              prepareContents,
            ));
      if (!mounted) return;
      _applyLocations(saved);
      _locationSaveMs = timer.elapsedMilliseconds;
    } catch (_) {
      if (mounted) unawaited(_openContent());
      rethrow;
    } finally {
      _savingLocations = false;
    }
    if (!mounted) return;
    setState(() {
      _request++;
      _result = const SearchResults([], limited: false);
      _coverage = null;
      _searchedRevision = null;
      _selected = null;
      _milliseconds = null;
      _firstResultsMs = null;
      _lastProgressSearch = null;
      _editing = false;
      _error = null;
    });
    _showMessage(
      roots.isEmpty
          ? 'Search locations cleared'
          : 'Saved search locations: ${_scopes.map((s) => s.root).join(', ')}',
    );
    unawaited(_openContent());
    await _pollStatus();
    if (roots.isNotEmpty && _status?.service == -2 && mounted) {
      await _askForService();
    }
    unawaited(_search());
  }

  Future<void> _action(FileResult file, ResultAction action) async {
    try {
      final current = await _worker!.request<String?>(
        action == ResultAction.open ? 'open-path' : 'path',
        file.path,
      );
      if (!mounted) return;
      if (current == null) {
        unawaited(_logFileAction(action, unavailable: true));
        _showMessage(
          action == ResultAction.open
              ? 'Windows could not grant access to open this file.'
              : 'That file is no longer available in the selected locations.',
        );
        unawaited(_search());
        return;
      }
      if (action == ResultAction.copy) {
        await Clipboard.setData(ClipboardData(text: current));
        if (mounted) _showMessage('Path copied');
      } else {
        WindowsFiles().open(
          current,
          reveal: action == ResultAction.reveal,
          isDirectory: file.isDirectory,
        );
      }
    } catch (error) {
      if (mounted) {
        unawaited(_logFileAction(action, unavailable: false));
        _showMessage(_message(error));
      }
    }
  }

  Future<void> _logFileAction(
    ResultAction action, {
    required bool unavailable,
  }) async {
    try {
      await _worker?.request<Object?>('file-action-failed', (
        action.name,
        unavailable,
      ));
    } catch (_) {
      // Logging must not interrupt Explorer or clipboard actions.
    }
  }

  Future<void> _logContent(
    String event,
    int durationMs,
    int count,
    int skipped,
  ) async {
    try {
      await _worker?.request<void>('content-diagnostic', (
        event,
        durationMs,
        count,
        skipped,
      ));
    } catch (_) {
      // Diagnostics are independent of search and file actions.
    }
  }

  Future<void> _logClear(
    ({int generation, String stage, int elapsedMs}) state,
  ) async {
    try {
      await _worker?.request<void>('content-clear-diagnostic', (
        state.generation,
        state.stage,
        state.elapsedMs,
      ));
    } catch (_) {
      // The clear state remains visible when diagnostic storage is unavailable.
    }
  }

  Future<void> _editScopes() async {
    if (_loadingLocations || _savingLocations) return;
    setState(() => _loadingLocations = true);
    try {
      final drives = await _worker!
          .request<List<String>>('drives')
          .timeout(const Duration(seconds: 2));
      if (mounted)
        setState(() {
          _drives = drives;
          _editing = true;
        });
    } on TimeoutException {
      if (mounted) setState(() => _editing = true);
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    } finally {
      if (mounted) setState(() => _loadingLocations = false);
    }
  }

  Future<void> _refresh() async {
    if (await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('Rebuild filename index?'),
                content: const Text(
                  'Scan your search locations again. Original files will stay in place.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Rebuild'),
                  ),
                ],
              ),
            ) !=
            true ||
        !mounted)
      return;
    try {
      await _worker!.request<Object?>('rescan');
      if (mounted) _showMessage('Refresh scheduled');
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    }
  }

  Future<void> _retryFailedLocations() async {
    try {
      await _worker!.request<Object?>('retry-failed');
      await _pollStatus();
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    }
  }

  Future<void> _pauseIndex(bool paused) async {
    try {
      await _worker!.request<Object?>('pause', paused);
      await _pollStatus();
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    }
  }

  Future<void> _submit() async {
    _debounce?.cancel();
    _debounce = null;
    _searchOffset = null;
    if (_query.text.trim().isNotEmpty) {
      await _worker!.request<Object?>('remember-query', _query.text.trim());
      await _loadHistory();
    }
    _scheduleContent(clear: true);
    await _search();
  }

  Future<void> _askForService({bool update = false}) async {
    if (_installing) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          update ? 'Update Windows search service' : 'Enable fast file search',
        ),
        content: Text(
          update
              ? 'Windows will ask for approval to replace the search service with this build. You can keep your selected locations and saved results.'
              : 'Windows needs your approval once to install the search service. The app will use it to find files in the locations you choose.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue to Windows'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() => _installing = true);
    final worker = _worker!;
    final pauseForUpdate = update && _status?.paused == false;
    try {
      if (pauseForUpdate) await worker.request<Object?>('pause', true);
      final installed = await configureIndexService(install: true);
      if (!mounted) return;
      if (!installed) {
        _showMessage(
          'Windows did not finish setup. You can try again in Settings.',
        );
        return;
      }
      await worker.request<Object?>('service-changed');
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    } finally {
      if (mounted) {
        if (pauseForUpdate) await _pauseIndex(false);
        if (mounted) {
          setState(() => _installing = false);
          await _pollStatus();
        }
      }
    }
  }

  Future<void> _removeService() async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove Windows search service?'),
        content: const Text(
          'This turns off file updates on this PC. Your files stay in place, and you can still search saved results. Windows will ask for approval.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove service'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() => _installing = true);
    try {
      final pausing = _status?.paused == false;
      if (pausing) await _worker!.request<Object?>('pause', true);
      final removed = await configureIndexService(install: false);
      if (!mounted) return;
      if (pausing) await _worker!.request<Object?>('pause', false);
      await _worker!.request<Object?>('service-changed');
      await _pollStatus();
      if (mounted)
        _showMessage(
          removed
              ? 'Windows search service removed.'
              : 'Windows did not finish removing the service.',
        );
    } catch (error) {
      if (mounted) _showMessage(_message(error));
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _saveTheme(ThemeMode mode) async {
    await _worker!.request<Object?>('save-theme', mode.name);
    if (mounted) widget.onTheme(mode);
  }

  Future<void> _showDiagnostics() async {
    var stale = false;
    try {
      _recentEvents = await _worker!
          .request<List<Map<String, Object>>>('diagnostics')
          .timeout(const Duration(milliseconds: 800));
    } catch (_) {
      stale = true;
    }
    final events = _recentEvents;
    if (!mounted) return;
    final coverage = _coverage;
    final diagnostics = const JsonEncoder.withIndent('  ').convert({
      'version': '1.3.0-rc.7+45',
      'lastMeaningRetrieval': _lastRetrieval,
      'firstResultsMs': _firstResultsMs,
      'searchDurationMs': _milliseconds,
      'resultsShown': _displayedFiles.length,
      'contentSearchDurationMs': _contentDurationMs,
      'contentSearchStageMs': _contentQueryTimings,
      'contentSearchOutcome': _contentSearchOutcome,
      'backgroundContentRefreshes': _contentBackgroundRefreshes,
      'backgroundContentResultChanges': _contentBackgroundResultChanges,
      if (_contentStatus?.clear case final clear?)
        'contentClear': {
          'generation': clear.generation,
          'stage': clear.stage,
          'elapsedMs': clear.elapsedMs,
        },
      'contentPreparationStageMs': _contentStatus?.stageMs,
      'embeddingPreference': _contentStatus?.processor,
      'embeddingLocationCount':
          _contentStatus?.embeddingSelection.roots?.length,
      'embeddingFileTypes': _contentStatus?.embeddingSelection.types
          .map((type) => type.name)
          .toList(),
      'embeddingDevice': _contentStatus?.activeProcessor,
      'embeddingDeviceStatus': _contentStatus?.processorNote,
      'passagesEncodedOnCpu': _contentStatus?.cpuPassages,
      'passagesEncodedOnGpu': _contentStatus?.gpuPassages,
      'passagesEncodedOnCuda': _contentStatus?.cudaPassages,
      'cudaPowerMode': _contentStatus?.cudaPower.name,
      'cudaFullBatchRequested': _contentStatus?.cudaFullBatch,
      'cudaBatchLimit': _contentStatus?.cudaBatchLimit,
      'cudaPausedForPower': _contentStatus?.cudaPausedForPower,
      'cudaLargestBatch': _contentStatus?.cudaLargestBatch,
      'cudaLastBatch': _contentStatus?.cudaLastBatch,
      'cudaPacingMs': _contentStatus?.cudaPacingMs,
      'embeddingIndexProfile': _contentStatus?.embeddingProfile,
      'contentPreparationFilesChecked': _contentStatus?.checked,
      'contentFileChecksCompleted': _contentStatus?.fileChecksDone,
      'contentFileChecksEstimated': _contentStatus?.fileChecksTotal,
      'filesWithSearchableContents': _contentStatus?.files,
      'filesSearchableByMeaning': _contentStatus?.meaningFiles,
      'visualFilesSearchableByMeaning': _contentStatus?.visualFiles,
      'soundFilesSearchableByMeaning': _contentStatus?.soundFiles,
      'visualEmbeddingProcessor': _contentStatus?.visualProcessor,
      'videoDecodingProcessor': _contentStatus?.videoDecoder,
      'mediaVisualFailures': _contentStatus?.mediaVisualFailures,
      'mediaSoundFailures': _contentStatus?.mediaSoundFailures,
      'contentPreparationOutcomes': _contentStatus?.preparationOutcomes,
      'documentsWaitingForMoreContent': _contentStatus?.pendingDocuments,
      'documentsWithPreparationErrors': _contentStatus?.incompleteDocuments,
      'recentContentPreparationEvents': _contentStatus?.recentPreparationEvents,
      'searchablePassages': _contentStatus?.passages,
      'passagesWaitingForMeaning': _contentStatus?.pendingPassages,
      'resultLimitReached': _result.limited,
      'selectedLocations': _scopes.length,
      'filesInSelectedLocations': coverage?.files,
      'foldersInSelectedLocations': coverage?.folders,
      'bytesRepresentedBySelectedLocations': coverage?.bytes,
      'appMemoryBytes': ProcessInfo.currentRss,
      'serviceState': _status?.service == -2
          ? 'not-installed'
          : (_status?.service ?? 0) > 0
          ? 'running'
          : 'unavailable',
      'paused': _status?.paused,
      'serviceUpdateRequired': _status?.serviceUpdateRequired,
      'completedLocations': _status?.completedLocations,
      'failedLocations': _status?.failedLocations.length,
      'retryingLocations': _status?.retryingLocations.length,
      'locationSaveMs': _locationSaveMs,
      'locationLoadMs': _locationsLoadMs,
      'indexEventsUnavailable': stale,
      'recentIndexEvents': events,
    });
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Diagnostics'),
        content: SizedBox(
          width: 580,
          child: SingleChildScrollView(child: SelectableText(diagnostics)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'copy'),
            child: const Text('Copy'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'save'),
            child: const Text('Save as…'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    try {
      if (choice == 'copy') {
        await Clipboard.setData(ClipboardData(text: diagnostics));
        if (mounted) _showMessage('Diagnostics copied');
      } else {
        final path = saveDiagnosticsPath();
        if (path == null) return;
        await File(path).writeAsString(diagnostics, flush: true);
        if (mounted) _showMessage('Diagnostics saved');
      }
    } catch (_) {
      if (mounted) _showMessage('The diagnostic report could not be saved.');
    }
  }

  void _showMessage(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));
  String _message(Object error) => error is StateError
      ? error.message
      : 'The operation could not be completed.';

  @override
  void dispose() {
    _scroll.dispose();
    _resultsFocus.dispose();
    _poll?.cancel();

    _debounce?.cancel();
    _contentDebounce?.cancel();
    unawaited(_mcpShare?.close());
    unawaited(_content?.close());
    _worker?.close();
    _queryFocus.dispose();
    for (final controller in [_query, _extension, _folder, _size]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    if (status == null) {
      return Scaffold(
        body: Center(
          child: _error == null
              ? const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Getting saved search ready…'),
                  ],
                )
              : Text(_error!),
        ),
      );
    }
    if (!status.configured || _editing) {
      return ScopeSetup(
        drives: _drives,
        current: _scopes,
        excluded: _exclusions,
        mode: _selectionMode,
        onSave: _setScopes,
        onDiagnostics: _showDiagnostics,
        onCancel: _editing
            ? () {
                setState(() => _editing = false);
                _scheduleContent();
                unawaited(_search());
              }
            : null,
      );
    }
    if (_settings) return _settingsPage(status);
    final displayed = _displayedFiles;
    _autoPreview(displayed);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _queryFocus.requestFocus,

        const SingleActivator(LogicalKeyboardKey.keyL, control: true):
            _queryFocus.requestFocus,
        const SingleActivator(LogicalKeyboardKey.comma, control: true): () =>
            setState(() => _settings = true),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _go(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _go(-1),
        const SingleActivator(LogicalKeyboardKey.pageDown): () => _go(6),
        const SingleActivator(LogicalKeyboardKey.pageUp): () => _go(-6),
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () =>
            _act(ResultAction.reveal),
        const SingleActivator(
          LogicalKeyboardKey.keyC,
          control: true,
          shift: true,
        ): () =>
            _act(ResultAction.copy),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          setState(() {
            if (_filters) {
              _filters = false;
            } else {
              _manualSelection = true;
              _selected = null;
              _mediaPreview = null;
            }
          });
          _queryFocus.requestFocus();
        },
      },
      child: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _query,
                        focusNode: _queryFocus,
                        autofocus: true,
                        decoration: InputDecoration(
                          hintText: 'Search files, documents and media…',
                          prefixIcon: const Icon(Icons.search),
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (_query.text.isNotEmpty)
                                IconButton(
                                  tooltip: 'Clear search',
                                  onPressed: () {
                                    _query.clear();
                                    setState(() {});
                                    _scheduleSearch();
                                    _queryFocus.requestFocus();
                                  },
                                  icon: const Icon(Icons.close),
                                ),
                              _modeMenu(),
                            ],
                          ),
                        ),
                        onChanged: (_) {
                          setState(() {});
                          _scheduleSearch();
                        },
                        onSubmitted: (_) => unawaited(_submit()),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: () => setState(() => _settings = true),
                      tooltip: 'Settings',
                      iconSize: 28,
                      icon: const Icon(Icons.settings_outlined),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final k in categories.keys)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            showCheckmark: false,
                            avatar: Icon(categories[k], size: 18),
                            label: Text(
                              k == FileKind.all
                                  ? 'All'
                                  : k == FileKind.photos
                                  ? 'Images'
                                  : k.label,
                            ),
                            selected: _kind == k,
                            onSelected: (_) {
                              setState(() => _kind = k);
                              _scheduleSearch();
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                const Divider(height: 16),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        TextButton.icon(
                          onPressed: () => setState(() => _filters = !_filters),
                          icon: const Icon(Icons.tune),
                          label: Text(_hasFilters ? 'Filters •' : 'Filters'),
                        ),
                        PopupMenuButton<String>(
                          tooltip: 'Recent searches',
                          enabled: _history.isNotEmpty,
                          icon: const Icon(Icons.history),
                          onSelected: (value) {
                            _query.text = value;
                            _scheduleSearch();
                            _queryFocus.requestFocus();
                          },
                          itemBuilder: (_) => [
                            for (final query in _history)
                              PopupMenuItem(value: query, child: Text(query)),
                          ],
                        ),

                        for (final pair in <(String, VoidCallback)>[
                          (_drive, () => _drive = ''),
                          (_extension.text, _extension.clear),
                          (_folder.text, _folder.clear),
                          (
                            _size.text.isEmpty ? '' : '≥ ${_size.text} kB',
                            _size.clear,
                          ),
                          if (_modifiedSince != null)
                            (
                              _date(_modifiedSince!),
                              () => _modifiedSince = null,
                            ),
                        ])
                          if (pair.$1.isNotEmpty)
                            InputChip(
                              label: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 145,
                                ),
                                child: Text(
                                  pair.$1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              onDeleted: () {
                                setState(pair.$2);
                                _scheduleSearch();
                              },
                            ),
                      ],
                    ),
                    Wrap(
                      spacing: 12,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          _pending || _partial
                              ? '${displayed.length} shown'
                              : '${displayed.length}${_result.limited ? "+" : ""} results',
                        ),
                        DropdownButton<SearchOrder>(
                          value: _order,
                          onChanged: (order) {
                            if (order != null) {
                              setState(() => _order = order);
                              _saveUi();
                              _scheduleSearch();
                            }
                          },
                          items: const [
                            DropdownMenuItem(
                              value: SearchOrder.relevance,
                              child: Text('Relevance'),
                            ),
                            DropdownMenuItem(
                              value: SearchOrder.name,
                              child: Text('Name'),
                            ),
                            DropdownMenuItem(
                              value: SearchOrder.modified,
                              child: Text('Modified'),
                            ),
                          ],
                        ),

                        _viewPicker(),
                        IconButton(
                          tooltip: 'Toggle preview',
                          isSelected: _previewOn,
                          onPressed: _togglePreview,
                          icon: const Icon(Icons.vertical_split_outlined),
                        ),
                      ],
                    ),
                  ],
                ),

                if (_filters) _filterFields(),
                if (_scopes.isNotEmpty &&
                    (status.paused ||
                        status.service <= 0 ||
                        status.serviceUpdateRequired))
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          status.serviceUpdateRequired
                              ? 'Update the Windows search service to use fast filename indexing.'
                              : status.service == -2
                              ? 'Set up fast search to find new and changed files.'
                              : status.paused
                              ? 'File updates are paused. You can search saved results.'
                              : status.service < 0
                              ? 'Windows could not start the search service.'
                              : 'Starting the Windows search service…',
                        ),
                      ),
                      TextButton(
                        onPressed: _installing
                            ? null
                            : status.serviceUpdateRequired
                            ? () => _askForService(update: true)
                            : status.service == -2
                            ? _askForService
                            : status.paused
                            ? () => _pauseIndex(false)
                            : () => unawaited(
                                _worker!.request<Object?>('service-changed'),
                              ),
                        child: Text(
                          status.serviceUpdateRequired
                              ? 'Update service'
                              : status.service == -2
                              ? 'Set up'
                              : status.paused
                              ? 'Resume updates'
                              : 'Try again',
                        ),
                      ),
                    ],
                  ),
                SizedBox(
                  height: 2,
                  child: _pending && displayed.isNotEmpty
                      ? LinearProgressIndicator(semanticsLabel: _progressText)
                      : null,
                ),
                if (_contentSearchOutcome == 'words-only' && !_pending)
                  const Text(
                    'Meaning search unavailable. Showing names and words.',
                  )
                else if (_contentSearchOutcome == 'cancelled')
                  const Text(
                    'Content search stopped. Showing available matches.',
                  )
                else if (const {
                  'word-timeout',
                  'word-failed',
                  'meaning-timeout',
                  'meaning-failed',
                }.contains(_contentSearchOutcome))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      _contentSearchOutcome!.startsWith('word')
                          ? 'File content search could not finish. Showing filename matches.'
                          : 'Meaning search could not finish. Showing available matches.',
                    ),
                  ),
                if ((status.scanning && !status.paused, status.activeLocation)
                    case (true, final String location))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      status.initialScan
                          ? 'Getting $location ready for search. The first scan can take a few minutes, and larger drives may take longer. Search as files appear. After setup, we keep track of new and changed files.'
                          : 'Refreshing the index for $location. You can still search saved results.',
                    ),
                  ),
                if (status.failedLocations.isNotEmpty && !status.paused)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Could not finish scanning ${status.failedLocations.join(', ')}.',
                        ),
                      ),
                      TextButton(
                        onPressed: status.scanning
                            ? null
                            : () => unawaited(_retryFailedLocations()),
                        child: const Text('Retry failed locations'),
                      ),
                    ],
                  ),
                if (status.retryingLocations.isNotEmpty && !status.paused)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      'File updates delayed for ${status.retryingLocations.join(', ')}. Retrying…',
                    ),
                  ),
                if (_error ?? status.notice case final notice?) Text(notice),
                const Divider(height: 16),
                Expanded(
                  child: _withPreview(
                    displayed,
                    displayed.isEmpty
                        ? Center(
                            child: _pending && _scopes.isNotEmpty
                                ? Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const SizedBox.square(
                                        dimension: 24,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                      const SizedBox(height: 12),
                                      Text(_progressText),
                                    ],
                                  )
                                : Text(
                                    _scopes.isEmpty
                                        ? 'Choose where to search in Settings.'
                                        : _query.text.trim().isEmpty &&
                                              !_hasFilters
                                        ? 'Files and folders will appear here.'
                                        : _partial
                                        ? 'Search incomplete.'
                                        : status.paused
                                        ? 'No matches so far. File updates are paused.'
                                        : status.scanning
                                        ? 'Looking for files. You can keep searching.'
                                        : 'No files or folders match.',
                                  ),
                          )
                        : _grid
                        ? GridView.builder(
                            key: const PageStorageKey('tiles'),
                            controller: _scroll,
                            gridDelegate:
                                const SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: 300,
                                  mainAxisExtent: 194,
                                  crossAxisSpacing: 12,
                                  mainAxisSpacing: 12,
                                ),
                            itemCount: displayed.length,
                            itemBuilder: (_, i) => _card(displayed[i], true),
                          )
                        : _details
                        ? ResultDetails(
                            controller: _scroll,
                            match: _badge,
                            files: displayed,
                            evidence: _evidence,
                            selected: _selected,
                            thumbnail: (file) => SizedBox.square(
                              dimension: 32,
                              child: ResultThumbnail(
                                key: ValueKey((
                                  file.path,
                                  file.modified,
                                  file.bytes,
                                  _frame(file.path),
                                  _status?.revision,
                                  _content,
                                )),
                                load: _thumb(file),
                                fallback: ResultKindIcon(file: file),
                              ),
                            ),
                            onSelect: _selectResult,
                            onAction: (file, action) =>
                                unawaited(_action(file, action)),
                            formatSize: _formatBytes,
                            formatModified: _formatResultModified,
                          )
                        : ListView.builder(
                            key: const PageStorageKey('list'),
                            controller: _scroll,
                            itemCount: displayed.length,
                            itemBuilder: (_, i) => _card(displayed[i], false),
                          ),
                  ),
                ),
                const Divider(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _summary(status, displayed.length),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (_contentSearchStage != null)
                      TextButton(
                        onPressed: _stopContentSearch,
                        child: const Text('Stop'),
                      ),
                    if (_result.nextOffset != null)
                      TextButton(
                        onPressed: _searching
                            ? null
                            : () => unawaited(_search(more: true)),
                        child: const Text('Show more'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _settingsPage(IndexStatus status) {
    final contentOn = _contentStatus?.enabled == true;
    final choices = <Widget>[
      switch (_section) {
        0 => Column(
          children: [
            ListTile(
              title: const Text('Theme'),
              trailing: DropdownButton<ThemeMode>(
                value: widget.theme,
                onChanged: (mode) {
                  if (mode != null) unawaited(_saveTheme(mode));
                },
                items: const [
                  DropdownMenuItem(
                    value: ThemeMode.system,
                    child: Text('Use Windows setting'),
                  ),
                  DropdownMenuItem(
                    value: ThemeMode.light,
                    child: Text('Light'),
                  ),
                  DropdownMenuItem(value: ThemeMode.dark, child: Text('Dark')),
                ],
              ),
            ),

            ListTile(
              title: const Text('Results view'),
              subtitle: const Text('Remembered across searches.'),
            ),
            _viewPicker(),
            const Divider(),
            const ListTile(
              title: Text('Keyboard shortcuts'),
              subtitle: Text(
                'Ctrl+L   Search    •    Ctrl+,   Settings\nEnter   Open    •    Space   Preview\nCtrl+Enter   Open folder    •    Ctrl+Shift+C   Copy path',
              ),
            ),
          ],
        ),
        1 => Column(
          children: [
            ListTile(title: const Text('Search mode'), trailing: _modeMenu()),
            const ListTile(
              title: Text('Smart search'),
              subtitle: Text(
                'Use Filename for part of a name or a spelling variation. Use Words for a term inside indexed text. Use Smart search for names, words and ideas such as a castle beside a river. Meaning matches need prepared content.',
              ),
            ),
            SwitchListTile(
              title: const Text('Preview selected files'),
              value: _previewOn,
              onChanged: (_) => _togglePreview(),
            ),
            ListTile(
              title: const Text('Sort by'),
              trailing: DropdownButton<SearchOrder>(
                value: _order,
                items: [
                  for (final v in SearchOrder.values)
                    DropdownMenuItem(value: v, child: Text(v.name)),
                ],
                onChanged: (v) {
                  if (v != null) {
                    setState(() => _order = v);
                    _saveUi();
                    _scheduleSearch();
                  }
                },
              ),
            ),
          ],
        ),
        2 => Column(
          children: [
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: const Text('Where to search'),
              subtitle: Text(
                _scopes.isEmpty
                    ? 'Choose drives or folders'
                    : _scopes.map((scope) => scope.root).join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: _loadingLocations
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.chevron_right),
              onTap: _loadingLocations ? null : _editScopes,
            ),

            for (final s in _scopes)
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: SelectableText(s.root),
                subtitle: Text(
                  s.includeHidden
                      ? 'Includes hidden files'
                      : 'Hidden files excluded',
                ),
              ),
            for (final s in _exclusions)
              ListTile(
                leading: const Icon(Icons.block),
                title: SelectableText(s.root),
                subtitle: const Text('Excluded'),
              ),
            ListTile(
              title: const Text('Content locations and file types'),
              subtitle: Text(
                _contentStatus == null
                    ? 'Checking content settings…'
                    : contentOn
                    ? 'Search inside files is on'
                    : 'Search inside files is off. Open Indexing to turn it on.',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => setState(() => _section = 3),
            ),
          ],
        ),
        3 => Column(
          children: [
            ListTile(
              leading: const Icon(Icons.layers_outlined),
              title: const Text('File names'),
              subtitle: Text(
                status.paused
                    ? 'Paused'
                    : status.scanning
                    ? 'Checking for changes'
                    : status.notice ?? 'Watching selected locations',
              ),
            ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: const Text('Pause file updates'),
              value: status.paused,
              onChanged: _scopes.isEmpty ? null : _pauseIndex,
            ),
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('Rebuild filename index'),
              onTap: _scopes.isEmpty ? null : _refresh,
            ),

            const Divider(),
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: const Text('View or export diagnostics'),
              onTap: _showDiagnostics,
            ),
            ..._contentSettings(),
          ],
        ),
        4 => Column(
          children: [
            if (!contentOn)
              const ListTile(
                title: Text(
                  'Turn on content search in Indexing to choose a processor.',
                ),
              ),
            ..._contentSettings(),
            const ListTile(
              title: Text('Background work'),
              subtitle: Text(
                'Keep iSearch open while preparing contents. You can minimize this window.',
              ),
            ),
          ],
        ),
        5 => Column(
          children: [
            const ListTile(
              leading: Icon(Icons.computer),
              title: Text('Local search'),
              subtitle: Text(
                'Search runs on this PC. Sharing lets a connected assistant receive results. Cloud assistants may send these over the internet.',
              ),
            ),
            const Divider(),
            _connectorSettings(),
          ],
        ),
        6 => Column(
          children: [
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: const Text('Save recent searches on this PC'),
              value: _keepsHistory,
              onChanged: (enabled) async {
                await _worker!.request<Object?>('set-history', enabled);
                await _loadHistory();
              },
            ),
            ListTile(
              leading: const Icon(Icons.history),
              title: const Text('Clear recent searches'),
              onTap: _history.isEmpty
                  ? null
                  : () async {
                      await _worker!.request<Object?>('clear-history');
                      await _loadHistory();
                    },
            ),
            ListTile(
              leading: const Icon(Icons.description_outlined),
              title: const Text('View or export diagnostics'),
              subtitle: const Text(
                'Search timing, file counts and technical events',
              ),
              onTap: _showDiagnostics,
            ),

            if (contentOn) ..._contentSettings(),
          ],
        ),
        7 => Column(
          children: [
            ListTile(
              leading: const Icon(Icons.bolt_outlined),
              title: const Text('Windows search service'),
              subtitle: Text(
                status.serviceUpdateRequired
                    ? 'Update required for fast filename indexing'
                    : status.service > 0
                    ? 'Running'
                    : status.service == -2
                    ? 'Setup required'
                    : status.paused
                    ? 'Installed · Updates paused'
                    : _scopes.isEmpty
                    ? 'Installed'
                    : status.service < 0
                    ? 'Could not start'
                    : 'Starting…',
              ),
              trailing: status.serviceUpdateRequired
                  ? OutlinedButton(
                      onPressed: _installing
                          ? null
                          : () => _askForService(update: true),
                      child: const Text('Update service'),
                    )
                  : status.service == -2
                  ? OutlinedButton(
                      onPressed: _installing ? null : _askForService,
                      child: const Text('Set up'),
                    )
                  : PopupMenuButton<String>(
                      tooltip: 'Service options',
                      enabled: !_installing,
                      onSelected: (action) {
                        if (action == 'update') {
                          unawaited(_askForService(update: true));
                        } else {
                          unawaited(_removeService());
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: 'update',
                          child: Text('Update service'),
                        ),
                        PopupMenuItem(
                          value: 'remove',
                          child: Text('Remove service'),
                        ),
                      ],
                    ),
            ),

            if (contentOn) ...[
              const Divider(),
              const ListTile(title: Text('Experimental options')),
              ..._contentSettings(),
            ],
          ],
        ),
        _ => const ListTile(
          leading: Icon(Icons.layers_outlined),
          title: Text('iSearch  1.3.0-rc.7'),
          subtitle: Text(
            'Windows preview · Local search with EmbeddingGemma 2\nMeaning search may miss relevant pages. Video and sound use samples.',
          ),
        ),
      },
    ];
    return SettingsWorkspace(
      index: _section,
      onPage: (i) => setState(() => _section = i),
      back: _settingsBack,
      children: choices,
    );
  }

  Widget _connectorSettings() {
    final share = _mcpShare;
    return ListTile(
      leading: const Icon(Icons.link),
      title: const Text('Connect an AI assistant'),
      subtitle: Text(
        share?.active == true
            ? 'Sharing ${share!.roots.join(' · ')} · ${share.includeExcerpts ? 'Names and excerpts' : 'Names and match locations'}'
            : 'Share one folder or all search locations for up to an hour.',
      ),
      trailing: _mcpChanging
          ? null
          : share?.active == true
          ? Wrap(
              children: [
                TextButton(
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: share!.descriptor.path),
                    );
                    if (mounted) _showMessage('Connection file path copied.');
                  },
                  child: const Text('Copy connection path'),
                ),
                TextButton(
                  onPressed: _stopMcp,
                  child: const Text('Stop sharing'),
                ),
              ],
            )
          : TextButton(
              onPressed: _scopes.isEmpty ? null : _startMcp,
              child: const Text('Set up'),
            ),
    );
  }

  Future<void> _startMcp() async {
    if (_mcpChanging || _mcpShare != null) return;
    final worker = _worker;
    final profile = _profile;
    if (worker == null || profile == null) return;
    var folder = '';
    var excerpts = false;
    var comparisons = false;
    var allLocations = false;
    final selected = await showDialog<({String? root, List<String> roots})>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          String? error;
          SearchScope? chosen;
          if (!allLocations && folder.trim().isNotEmpty) {
            try {
              chosen = WindowsFiles().select(
                folder.trim(),
                includeHidden: false,
              );
              final candidate = chosen;
              if (p.windows.rootPrefix(candidate.root) == candidate.root ||
                  !_scopes.any(
                    (scope) =>
                        scope.volume == candidate.volume &&
                        scope.contains(candidate.root),
                  ) ||
                  _exclusions.any((scope) => scope.contains(candidate.root))) {
                chosen = null;
                error = 'Enter a folder inside your current search locations.';
              }
            } catch (_) {
              error = 'Enter an existing local folder.';
            }
          }
          final selectedRoot = chosen?.root;
          return AlertDialog(
            title: const Text('Share search access'),
            content: SingleChildScrollView(
              child: SizedBox(
                width: 440,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'Connected assistants can receive matching filenames and locations inside files. A cloud assistant receives that information over the internet.',
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      title: const Text('All search locations'),
                      subtitle: Text(
                        allLocations
                            ? _scopes.map((scope) => scope.root).join(' · ')
                            : 'Share one folder',
                      ),
                      value: allLocations,
                      onChanged: (value) => update(() => allLocations = value),
                    ),
                    if (!allLocations)
                      TextField(
                        autofocus: true,
                        decoration: InputDecoration(
                          labelText: 'Folder path',
                          errorText: error,
                        ),
                        onChanged: (value) => update(() => folder = value),
                      ),
                    if (chosen != null) Text('Folder to share: ${chosen.root}'),
                    CheckboxListTile(
                      title: const Text('Allow short text excerpts'),
                      value: excerpts,
                      onChanged: (value) =>
                          update(() => excerpts = value == true),
                    ),
                    CheckboxListTile(
                      title: const Text('Allow search mode comparisons'),
                      value: comparisons,
                      onChanged: (value) =>
                          update(() => comparisons = value == true),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: allLocations && _scopes.isNotEmpty
                    ? () => Navigator.pop(context, (
                        root: null as String?,
                        roots: _scopes.map((scope) => scope.root).toList(),
                      ))
                    : selectedRoot != null
                    ? () => Navigator.pop(context, (
                        root: selectedRoot as String?,
                        roots: [selectedRoot],
                      ))
                    : null,
                child: const Text('Start sharing'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || selected == null || _mcpChanging || _mcpShare != null)
      return;
    setState(() => _mcpChanging = true);
    try {
      final share = await McpShare.start(
        profile: profile,
        roots: selected.roots,
        includeExcerpts: excerpts,
        allowComparisons: comparisons,
        search: (query, overrides, cancelled) => searchSharedFolder(
          worker,
          _content,
          selected.root,
          query,
          includeExcerpts: excerpts,
          overrides: overrides,
          cancelled: cancelled,
        ),
        current: (match) => sharedMatchIsCurrent(worker, match),
        cancel: () => unawaited(
          _content
              ?.request<void>('cancel-connector-search')
              .catchError((Object _) {}),
        ),
        log: (tool, outcome, duration, count) => unawaited(
          worker
              .request<void>('mcp-diagnostic', (tool, outcome, duration, count))
              .catchError((Object _) {}),
        ),
        expired: () {
          if (mounted) setState(() => _mcpShare = null);
        },
      );
      if (!mounted) {
        await share.close();
        return;
      }
      setState(() => _mcpShare = share);
      unawaited(
        _content?.request<void>('warm-search').catchError((Object _) {}),
      );
    } catch (_) {
      if (mounted) _showMessage('AI sharing could not start.');
    } finally {
      if (mounted) setState(() => _mcpChanging = false);
    }
  }

  Future<void> _stopMcp() async {
    final share = _mcpShare;
    if (share == null) return;
    if (mounted) setState(() => _mcpShare = null);
    await share.close();
  }

  List<Widget> _contentSettings() {
    final status = _contentStatus;
    final enabled = status?.enabled == true;
    final clearStage = status?.clear?.stage;
    final clearing = clearStage == 'clearing' || clearStage == 'resuming';
    return [
      if (_section == 3) ...[
        ListTile(
          leading: const Icon(Icons.article_outlined),
          title: const Text('Search inside files and media'),
          subtitle: Text(
            clearing
                ? 'Clearing saved contents…'
                : clearStage == 'failed'
                ? 'Could not finish clearing saved contents. You can try again.'
                : !enabled
                ? 'Prepares readable files in your search locations on this PC.'
                : status!.notice ??
                      'Search documents, photos, recordings and videos in this app.',
          ),
          trailing: enabled
              ? null
              : FilledButton(
                  onPressed: _contentSetting || clearing || _scopes.isEmpty
                      ? null
                      : () => _contentOption(
                          clearStage == 'failed' ? 'clear' : 'enable',
                        ),
                  child: Text(
                    clearStage == 'failed' ? 'Retry clear' : 'Turn on',
                  ),
                ),
        ),
        if (status != null)
          ListTile(
            title: const Text('Meaning indexing'),
            subtitle: Text(
              '${switch (status.embeddingSelection.roots) {
                null => 'All search locations',
                [final root] => root,
                final roots => _count(roots.length, 'location'),
              }} · '
              '${status.embeddingSelection.types.length == EmbeddingFileType.values.length ? 'All types' : status.embeddingSelection.types.map((type) => type.label).join(', ')}',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _contentSetting || _scopes.isEmpty
                ? null
                : () => _chooseEmbeddingSelection(status.embeddingSelection),
          ),
      ],
      if (enabled && status != null) ...[
        if (_section == 3) ...[
          if (status.embeddingSelection.restricted)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Text('Progress for your selection'),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: ContentFileProgress(
              totals: status.contentTotals,
              documentsByWords: status.files,
              documentsByMeaning: status.meaningFiles,
              photos: status.photos,
              recordings: status.recordings,
              videos: status.videos,
              types: status.embeddingSelection.types,
              visualOnlyDocuments: status.visualOnlyDocuments,
              pendingDocuments: status.pendingDocuments,
              incompleteDocuments: status.incompleteDocuments,
              photoDecodeErrors: status.preparationOutcomes.entries
                  .where((entry) => entry.key.startsWith('photo-decode-'))
                  .fold(0, (total, entry) => total + entry.value),
              settled:
                  !status.busy &&
                  !status.checkingFiles &&
                  !status.paused &&
                  !status.cudaPausedForPower,
            ),
          ),
          if (status.embeddingSelection.restricted &&
              !status.busy &&
              !status.paused &&
              !status.cudaPausedForPower)
            if (status.contentTotals case final totals?)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  totals.documents +
                              totals.photos +
                              totals.recordings +
                              totals.videos ==
                          0
                      ? 'No supported files found in this selection.'
                      : 'No files currently queued for this selection.',
                ),
              ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: ContentProgress(
              checkingFiles: status.checkingFiles,
              fileChecksDone: status.fileChecksDone,
              fileChecksTotal: status.fileChecksTotal,
              preparing: status.busy && !status.embeddingSelection.restricted,
              paused: status.paused || status.cudaPausedForPower,
              passages: status.embeddingSelection.restricted
                  ? 0
                  : status.passages,
              pendingPassages: status.embeddingSelection.restricted
                  ? 0
                  : status.pendingPassages,
            ),
          ),
          if (status.preparingMedia case final drive?)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Preparing media on ${drive.replaceAll(r'\', '')}'),
            ),
          if (status.documentEtaMs case final estimate?)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                estimate < 60000
                    ? 'Document meaning search has about a minute left.'
                    : 'Document meaning search has about ${_count((estimate / 60000).ceil(), 'minute')} left.',
              ),
            ),
          SwitchListTile(
            title: const Text('Pause content updates'),
            value: status.paused,
            onChanged: _contentSetting
                ? null
                : (paused) => _contentOption('pause', paused),
          ),
        ],
        if (_section == 7) ...[
          SwitchListTile(
            title: const Text('Tree search'),
            subtitle: const Text('Try scored branches for meaning search.'),
            value: status.searchModes.tree,
            onChanged: _contentSetting
                ? null
                : (value) => _contentOption('tree-search', value),
          ),
          SwitchListTile(
            title: const Text('Decision Maker'),
            subtitle: const Text(
              'Record the comparison preference. The model is waiting for offline verification.',
            ),
            value: status.searchModes.decisionMaker,
            onChanged: _contentSetting
                ? null
                : (value) => _contentOption('decision-maker', value),
          ),
          SwitchListTile(
            title: const Text('Decision Maker for ranking'),
            subtitle: const Text(
              'Reorder meaning matches in PDFs when the offline model is available.',
            ),
            value: status.searchModes.decisionRanking != 0,
            onChanged: _contentSetting
                ? null
                : (value) => _contentOption('decision-ranking', value),
          ),
        ],
        if (_section == 4) ...[
          ListTile(
            title: const Text('AI processor'),
            subtitle: Text(
              'Auto and GPU preferred try CUDA when installed, then Vulkan. CPU is the fallback.\n'
              '${status.cpuPassages + status.gpuPassages == 0 ? 'Document embeddings · waiting for work' : 'Last used for documents · ${status.activeProcessor}'}'
              '${status.visualProcessor == null ? '' : '\nPhoto and video frames · ${status.visualProcessor}'}'
              '${status.videoDecoder == null ? '' : '\nVideo decoding · ${status.videoDecoder}'}'
              '${status.soundAvailable ? '\nSound clips · CPU' : ''}'
              '${status.processorNote == null ? '' : '\n${status.processorNote}'}',
            ),
            trailing: DropdownButton<String>(
              value: status.processor,
              onChanged: _contentSetting
                  ? null
                  : (processor) => _contentOption('processor', processor),
              items: [
                const DropdownMenuItem(value: 'auto', child: Text('Auto')),
                const DropdownMenuItem(value: 'cpu', child: Text('CPU')),
                const DropdownMenuItem(
                  value: 'gpu',
                  child: Text('GPU preferred'),
                ),
                if (status.cudaBundled || status.processor == 'cuda')
                  DropdownMenuItem(
                    value: 'cuda',
                    enabled: status.cudaBundled,
                    child: const Text('NVIDIA CUDA'),
                  ),
                if (status.vulkanBundled || status.processor == 'vulkan')
                  DropdownMenuItem(
                    value: 'vulkan',
                    enabled: status.vulkanBundled,
                    child: const Text('Vulkan GPU'),
                  ),
              ],
            ),
          ),
          if (status.processor != 'cpu' &&
              (status.cudaBundled || status.vulkanBundled))
            ListTile(
              title: const Text('GPU indexing power'),
              subtitle: Text(
                status.cudaPausedForPower
                    ? 'Background indexing paused on battery or in Windows Battery Saver.'
                    : switch (status.cudaPower) {
                        CudaPowerMode.quiet =>
                          'Leaves more room for other apps.',
                        CudaPowerMode.balanced =>
                          'Takes shorter breaks between batches.',
                        CudaPowerMode.full =>
                          'Uses larger batches with no scheduled breaks.',
                      },
              ),
              trailing: DropdownButton<CudaPowerMode>(
                value: status.cudaPower,
                onChanged: _contentSetting
                    ? null
                    : (mode) => _contentOption('cuda-power', mode?.name),
                items: [
                  for (final mode in CudaPowerMode.values)
                    DropdownMenuItem(value: mode, child: Text(mode.label)),
                ],
              ),
            ),
          if (status.processor != 'cpu' &&
              (status.cudaBundled || status.vulkanBundled) &&
              status.cudaPower == CudaPowerMode.full)
            ListTile(
              title: const Text('GPU batch size'),
              subtitle: Text(
                'Up to ${status.cudaBatchLimit} document passages per batch.\n'
                '${status.cudaLastBatch == null ? 'No GPU batch submitted this session.' : 'Latest GPU batch had ${status.cudaLastBatch} passages.'}',
              ),
              trailing: DropdownButton<int>(
                value: status.cudaFullBatch,
                onChanged: _contentSetting
                    ? null
                    : (size) => _contentOption('cuda-batch', size),
                items: [
                  for (final size in CudaPowerMode.fullBatchSizes)
                    DropdownMenuItem(value: size, child: Text('$size')),
                ],
              ),
            ),
        ],
        if (_section == 3)
          ListTile(
            title: const Text('Refresh file contents'),
            onTap: _contentSetting || status.paused || status.busy
                ? null
                : () => _contentOption('refresh'),
          ),
        if (_section == 6)
          ListTile(
            title: const Text('Turn off and clear saved contents'),
            onTap: _contentSetting ? null : _clearContent,
          ),
      ],
    ];
  }

  Future<void> _chooseEmbeddingSelection(EmbeddingSelection current) async {
    final selected = await showDialog<EmbeddingSelection>(
      context: context,
      builder: (context) => EmbeddingSettings(
        selection: current,
        approvedRoots: _scopes.map((scope) => scope.root).toList(),
      ),
    );
    if (mounted && selected != null) {
      await _contentOption('embedding-selection', selected);
    }
  }

  Future<void> _clearContent() async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Turn off content search?'),
        content: const Text(
          'iSearch will clear prepared text and meaning data. '
          'Your files and filename search will stay available.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Turn off'),
          ),
        ],
      ),
    );
    if (accepted == true && mounted) await _contentOption('clear');
  }

  Widget _filterFields() => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Wrap(
      spacing: 10,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        DropdownButton<String>(
          value: _drive,
          onChanged: (drive) {
            if (drive == null) return;
            setState(() => _drive = drive);
            _scheduleSearch();
          },
          items: [
            const DropdownMenuItem(value: '', child: Text('All locations')),
            for (final drive in _searchDrives)
              DropdownMenuItem(value: drive, child: Text(drive)),
          ],
        ),
        _filterField(_extension, 'Extension', 130),
        _filterField(_folder, 'Folder path', 250),
        _filterField(_size, 'Minimum kB', 145, digits: true),
        TextButton(
          onPressed: () async {
            final date = await showDatePicker(
              context: context,
              firstDate: DateTime(1970),
              lastDate: DateTime.now(),
              initialDate: _modifiedSince ?? DateTime.now(),
            );
            if (!mounted || date == null) return;
            setState(() => _modifiedSince = date);
            _scheduleSearch();
          },
          child: Text(
            _modifiedSince == null ? 'Modified since…' : _date(_modifiedSince!),
          ),
        ),
        TextButton(
          onPressed: () {
            _extension.clear();
            _folder.clear();
            _size.clear();
            setState(() {
              _modifiedSince = null;
              _kind = FileKind.all;
              _drive = '';
            });
            _scheduleSearch();
          },
          child: const Text('Clear filters'),
        ),
      ],
    ),
  );

  Widget _filterField(
    TextEditingController controller,
    String name,
    double width, {
    bool digits = false,
  }) => SizedBox(
    width: width,
    child: TextField(
      controller: controller,
      onChanged: (_) => _scheduleSearch(),
      inputFormatters: digits
          ? [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(12),
            ]
          : null,
      decoration: InputDecoration(
        labelText: name,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  Widget _card(FileResult file, bool grid) => WorkspaceCard(
    key: ValueKey((
      file.path,
      file.modified,
      file.bytes,
      grid,
      _frame(file.path),
      _content,
      _status?.revision,
    )),
    file: file,
    selected: _selected == file.path,
    grid: grid,
    query: _query.text,
    excerpt: _evidence(file),
    badge: _badge(file),
    date: _date(DateTime.fromMillisecondsSinceEpoch(file.modified)),
    size: file.isDirectory ? '' : _formatBytes(file.bytes),
    load: _thumb(file),
    onSelect: () => _selectResult(file.path),
    action: (a) => _action(file, a),
  );

  String _summary(IndexStatus status, int displayed) => [
    if (_query.text.trim().isEmpty && !_hasFilters)
      if (_coverage case final coverage?)
        '${_count(coverage.files, 'file')} · ${_count(coverage.folders, 'folder')}',
    if (_query.text.trim().isNotEmpty || _hasFilters)
      if (_pending)
        _progressText
      else if (_partial)
        'Partial results · $displayed shown'
      else
        '${_count(displayed, 'result')}${status.scanning || _result.limited ? ' shown' : ''}',
    if (_contentStatus?.preparingMedia case final drive?)
      'Preparing media on ${drive.replaceAll(r'\', '')}'
    else if (_contentStatus case final contents? when contents.busy)
      contents.checkingFiles
          ? 'Checking file contents…'
          : 'Preparing meaning search…',
    if (_contentStatus?.cudaPausedForPower == true)
      'GPU indexing paused for battery power',
    if (status.paused)
      'Updates paused'
    else if (status.activeLocation != null)
      status.initialScan ? 'Building index…' : 'Refreshing index…'
    else if (_scopes.isNotEmpty &&
        status.completedLocations == _scopes.length &&
        status.failedLocations.isEmpty &&
        status.retryingLocations.isEmpty &&
        status.service > 0 &&
        !status.serviceUpdateRequired)
      if (!_pending && !_partial) 'Index ready',
  ].join('   ·   ');

  String _count(int number, String name) =>
      '${MaterialLocalizations.of(context).formatDecimal(number)} $name${number == 1 ? '' : 's'}';
}

String _formatResultModified(BuildContext context, int milliseconds) {
  final date = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  final locale = MaterialLocalizations.of(context);
  return '${locale.formatShortDate(date)} ${locale.formatTimeOfDay(TimeOfDay.fromDateTime(date))}';
}

String _date(DateTime date) =>
    '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

String _formatBytes(int bytes) {
  if (bytes >= 1000000000)
    return '${(bytes / 1000000000).toStringAsFixed(2)} GB';
  if (bytes >= 1000000) return '${(bytes / 1000000).toStringAsFixed(1)} MB';
  if (bytes >= 1000) return '${(bytes / 1000).toStringAsFixed(1)} kB';
  return '$bytes B';
}
