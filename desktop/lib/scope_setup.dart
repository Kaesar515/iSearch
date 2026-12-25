import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/material.dart';

import 'windows_files.dart';

Future<String?> chooseFolder(BuildContext context) async {
  try {
    return await const MethodChannel(
      'isearch/folders',
    ).invokeMethod<String>('choose');
  } on Exception {
    if (context.mounted)
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Could not open the folder picker. Paste a folder path instead.',
          ),
        ),
      );
    return null;
  }
}

class ScopeSetup extends StatefulWidget {
  const ScopeSetup({
    super.key,
    required this.drives,
    required this.current,
    required this.excluded,
    required this.mode,
    required this.onSave,
    this.onCancel,
    this.onDiagnostics,
  });

  final List<String> drives;
  final List<SearchScope> current;
  final List<SearchScope> excluded;
  final LocationSelectionMode mode;
  final Future<void> Function(
    List<String>,
    bool,
    List<String>,
    LocationSelectionMode,
    bool?,
  )
  onSave;
  final VoidCallback? onCancel, onDiagnostics;

  @override
  State<ScopeSetup> createState() => _ScopeSetupState();
}

class _ScopeSetupState extends State<ScopeSetup> {
  final _folder = TextEditingController();
  final _exclusion = TextEditingController();
  late final _selected = widget.current.map((scope) => scope.root).toSet();
  late final _excluded = widget.excluded.map((scope) => scope.root).toSet();
  late var _mode = widget.mode;
  late var _hidden = widget.current.any((scope) => scope.includeHidden);
  String? _notice;
  bool _saving = false;
  bool _prepareContents = true;

  @override
  void dispose() {
    _folder.dispose();
    _exclusion.dispose();
    super.dispose();
  }

  bool same(String a, String b) => p.windows.equals(a, b);
  bool inside(String a, String b) => p.windows.isWithin(a, b);
  bool drive(String path) => widget.drives.any((d) => same(d, path));
  List<String> get roots => _mode != LocationSelectionMode.selected
      ? widget.drives
      : _selected
            .where((x) => !_selected.any((parent) => inside(parent, x)))
            .toList();

  Future<void> _addFolder({bool exclusion = false, String? edit}) async {
    final field = exclusion ? _exclusion : _folder;
    final input = edit != null || field.text.trim().isEmpty
        ? await chooseFolder(context)
        : field.text.trim();
    if (!mounted || input == null) return;
    final path = p.windows.normalize(input);
    final paths = exclusion ? _excluded : _selected;
    setState(() {
      if (!widget.drives.any((d) => same(d, path) || inside(d, path))) {
        _notice = 'Choose a folder on an available local drive.';
        return;
      }
      if (exclusion && !roots.any((r) => inside(r, path))) {
        _notice = 'Exclude a subfolder inside a selected location.';
        return;
      }
      if (paths.any((x) => x != edit && same(x, path))) {
        _notice = 'Already added.';
        return;
      }
      if (edit != null) paths.remove(edit);
      paths.add(path);
      if (edit == null) field.clear();
      _notice = null;
    });
  }

  Widget _folders(bool exclusion) {
    final field = exclusion ? _exclusion : _folder;
    final paths = exclusion ? _excluded : _selected;
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              exclusion ? 'Excluded folders' : 'Included folders',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final path in paths.where((x) => exclusion || !drive(x)))
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  exclusion ? Icons.folder_off_outlined : Icons.folder_outlined,
                ),
                title: Text(path),
                subtitle: exclusion && !roots.any((r) => inside(r, path))
                    ? const Text('Outside your selection')
                    : !exclusion && _selected.any((x) => inside(x, path))
                    ? const Text('Already included by a parent location')
                    : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Edit folder',
                      onPressed: () =>
                          _addFolder(exclusion: exclusion, edit: path),
                      icon: const Icon(Icons.edit_outlined),
                    ),
                    IconButton(
                      tooltip: 'Remove folder',
                      onPressed: () => setState(() {
                        paths.remove(path);
                        _notice = null;
                      }),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: field,
                    onSubmitted: (_) => _addFolder(exclusion: exclusion),
                    decoration: const InputDecoration(
                      hintText: 'Paste a folder path',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  icon: const Icon(Icons.create_new_folder_outlined),
                  onPressed: () => _addFolder(exclusion: exclusion),
                  label: Text(exclusion ? 'Exclude folder' : 'Add folder'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _notice = null;
    });
    try {
      if (_excluded.any((x) => !roots.any((r) => inside(r, x))))
        throw StateError('Remove exclusions outside your selection.');
      if (roots.any((x) => _excluded.any((e) => same(e, x) || inside(e, x))))
        throw StateError('A selected folder is excluded.');
      if ((_mode == LocationSelectionMode.selected &&
              _folder.text.trim().isNotEmpty) ||
          _exclusion.text.trim().isNotEmpty)
        throw StateError(
          'Add the pasted folder or clear the field before saving.',
        );
      final includeHidden =
          _mode == LocationSelectionMode.allIncludingHidden ||
          _mode == LocationSelectionMode.selected && _hidden;
      await widget.onSave(
        roots,
        includeHidden,
        _excluded.toList(),
        _mode,
        widget.onCancel == null ? _prepareContents : null,
      );
    } catch (error) {
      if (mounted)
        setState(
          () => _notice = error is StateError
              ? error.message
              : 'The selection could not be saved.',
        );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selectedMode = _mode == LocationSelectionMode.selected;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.onCancel == null
              ? 'Intelligent Local Search'
              : 'Where to search',
        ),
        actions: [
          if (widget.onDiagnostics != null)
            IconButton(
              onPressed: widget.onDiagnostics,
              tooltip: 'Diagnostics',
              icon: const Icon(Icons.description_outlined),
            ),
        ],
        automaticallyImplyLeading: false,
        bottom: _saving
            ? const PreferredSize(
                preferredSize: Size.fromHeight(4),
                child: LinearProgressIndicator(),
              )
            : null,
        leading: _saving || widget.onCancel == null
            ? null
            : BackButton(onPressed: widget.onCancel),
      ),
      body: AbsorbPointer(
        absorbing: _saving,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: ListView(
              padding: const EdgeInsets.all(30),
              children: [
                Text(
                  'Choose where to search',
                  style: theme.textTheme.headlineMedium,
                ),
                const SizedBox(height: 8),
                const Text(
                  'Find files and folders by name on this PC. Choose the NTFS drives or folders you want to search.',
                ),
                if (widget.onCancel == null) ...[
                  const SizedBox(height: 8),
                  const Text(
                    'You can search during the first scan. New and changed files are picked up automatically.',
                  ),
                ],
                const SizedBox(height: 18),
                RadioGroup<LocationSelectionMode>(
                  groupValue: _mode,
                  onChanged: (mode) {
                    if (mode != null) setState(() => _mode = mode);
                  },
                  child: const Column(
                    children: [
                      RadioListTile(
                        value: LocationSelectionMode.allVisible,
                        title: Text('All local NTFS drives'),
                        subtitle: Text('Exclude hidden files and folders'),
                      ),
                      RadioListTile(
                        value: LocationSelectionMode.selected,
                        title: Text('Selected drives or folders'),
                      ),
                      RadioListTile(
                        value: LocationSelectionMode.allIncludingHidden,
                        title: Text(
                          'All local NTFS drives, including hidden items',
                        ),
                      ),
                    ],
                  ),
                ),
                if (selectedMode) ...[
                  const SizedBox(height: 8),
                  Card.outlined(
                    child: Column(
                      children: [
                        for (final d in widget.drives)
                          CheckboxListTile(
                            title: Text('Entire drive $d'),
                            subtitle:
                                !_selected.any((x) => same(d, x)) &&
                                    _selected.any((x) => inside(d, x))
                                ? const Text('Only the folders listed below')
                                : null,
                            value: _selected.any((x) => same(d, x)),
                            onChanged: (v) => setState(() {
                              if (v == true) {
                                _selected.add(d);
                              } else {
                                _selected.removeWhere((x) => same(d, x));
                              }
                              _notice = null;
                            }),
                          ),
                      ],
                    ),
                  ),
                  _folders(false),
                  SwitchListTile(
                    title: const Text('Include hidden items in the selection'),
                    value: _hidden,
                    onChanged: (checked) => setState(() => _hidden = checked),
                  ),
                ],
                if (widget.onCancel == null)
                  SwitchListTile(
                    title: const Text('Search inside files and media'),
                    subtitle: const Text(
                      'You can find filenames while iSearch prepares documents, photos, recordings and videos in the background. Your data stays on this PC.',
                    ),
                    value: _prepareContents,
                    onChanged: (enabled) =>
                        setState(() => _prepareContents = enabled),
                  ),
                const SizedBox(height: 12),
                _folders(true),
                const SizedBox(height: 16),
                if (_saving)
                  const Text(
                    'Saving locations and updating the index. Large changes can take a few minutes.',
                  ),
                Text(
                  roots.isEmpty
                      ? 'No locations selected'
                      : 'Selected locations: ${roots.join(', ')}',
                ),
                const SizedBox(height: 6),
                Text(
                  'System folders, credential stores and online-only placeholders are excluded.',
                  style: theme.textTheme.bodySmall,
                ),
                if (_notice != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(_notice!),
                  ),
                const SizedBox(height: 20),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed: _saving ? null : _save,
                    child: Text(
                      _saving
                          ? 'Saving…'
                          : roots.isEmpty
                          ? 'Save empty selection'
                          : 'Save and continue',
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
