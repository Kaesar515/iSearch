import 'scope_setup.dart';
import 'package:flutter/material.dart';

import 'embedding_selection.dart';

class EmbeddingSettings extends StatefulWidget {
  const EmbeddingSettings({
    super.key,
    required this.selection,
    required this.approvedRoots,
  });

  final EmbeddingSelection selection;
  final List<String> approvedRoots;

  @override
  State<EmbeddingSettings> createState() => _EmbeddingSettingsState();
}

class _EmbeddingSettingsState extends State<EmbeddingSettings> {
  late bool _allLocations = widget.selection.roots == null;
  late final _roots = {...?widget.selection.roots};
  late final _types = widget.selection.types.toSet();
  final _folder = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _folder.dispose();
    super.dispose();
  }

  bool _addFolder() {
    final path = _folder.text.trim();
    if (path.isEmpty) return true;
    if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)) {
      setState(() => _error = r'Enter a folder path such as C:\Documents.');
      return false;
    }
    setState(() {
      _roots.add(path);
      _folder.clear();
      _error = null;
    });
    return true;
  }

  void _save() {
    if (!_allLocations && !_addFolder()) return;
    if (_types.isEmpty || (!_allLocations && _roots.isEmpty)) {
      setState(() => _error = 'Choose at least one location and file type.');
      return;
    }
    Navigator.pop(
      context,
      EmbeddingSelection(
        roots: _allLocations ? null : _roots.toList(),
        types: _types.toList(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('What to prepare for meaning search'),
    scrollable: true,
    content: SizedBox(
      width: 510,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RadioGroup<bool>(
            groupValue: _allLocations,
            onChanged: (value) => setState(() => _allLocations = value ?? true),
            child: const Column(
              children: [
                RadioListTile(value: true, title: Text('All search locations')),
                RadioListTile(
                  value: false,
                  title: Text('Selected drives and folders'),
                ),
              ],
            ),
          ),
          if (!_allLocations) ...[
            const Text('Approved drives and folders'),
            Wrap(
              spacing: 8,
              children: [
                for (final root in widget.approvedRoots)
                  FilterChip(
                    label: Text(root),
                    selected: _roots.contains(root),
                    onSelected: (on) => setState(
                      () => on ? _roots.add(root) : _roots.remove(root),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            const Text('Selected for meaning indexing'),
            if (_roots.isEmpty)
              const Text('Choose a location above or add a folder.'),
            Wrap(
              spacing: 8,
              children: [
                for (final root in _roots)
                  InputChip(
                    avatar: const Icon(Icons.check, size: 16),
                    label: Text(root),
                    onDeleted: () => setState(() => _roots.remove(root)),
                  ),
              ],
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _folder,
                    onSubmitted: (_) => _addFolder(),
                    decoration: const InputDecoration(labelText: 'Folder path'),
                  ),
                ),
                TextButton(
                  onPressed: () async {
                    if (_folder.text.trim().isEmpty) {
                      final value = await chooseFolder(context);
                      if (!mounted || value == null) return;
                      _folder.text = value;
                    }
                    _addFolder();
                  },
                  child: const Text('Add folder'),
                ),
              ],
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            children: [
              FilterChip(
                label: const Text('All types'),
                selected: _types.length == EmbeddingFileType.values.length,
                onSelected: (on) => setState(() {
                  _types.clear();
                  if (on) _types.addAll(EmbeddingFileType.values);
                }),
              ),
              for (final type in EmbeddingFileType.values)
                FilterChip(
                  label: Text(type.label),
                  selected: _types.contains(type),
                  onSelected: (on) => setState(
                    () => on ? _types.add(type) : _types.remove(type),
                  ),
                ),
            ],
          ),
          if (_error case final message?)
            Text(
              message,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}
