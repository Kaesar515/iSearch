import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/embedding_selection.dart';
import 'package:intelligent_local_search/embedding_settings.dart';
import 'package:intelligent_local_search/scope_setup.dart';
import 'package:intelligent_local_search/windows_files.dart';

void main() {
  testWidgets('Save a typed embedding folder and selected file types', (
    tester,
  ) async {
    EmbeddingSelection? selection;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              selection = await showDialog<EmbeddingSelection>(
                context: context,
                builder: (_) => const EmbeddingSettings(
                  selection: EmbeddingSelection.all,
                  approvedRoots: [r'C:\'],
                ),
              );
            },
            child: const Text('Meaning indexing'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Meaning indexing'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Selected drives and folders'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), r'C:\Work');
    await tester.tap(find.text('All types'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Photos'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(selection?.roots, [r'C:\Work']);
    expect(selection?.types, [EmbeddingFileType.photos]);
  });

  testWidgets('First launch enables content in the chosen drives', (
    tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(900, 1080));
    final saved = <(List<String>, bool?)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: ScopeSetup(
          drives: const [r'C:', r'F:'],
          current: const [],
          excluded: const [],
          mode: LocationSelectionMode.selected,
          onSave: (roots, _, _, _, contents) async {
            saved.add((roots, contents));
          },
        ),
      ),
    );
    await tester.tap(find.text('All local NTFS drives'));
    await tester.pumpAndSettle();
    final submit = find.text('Save and continue');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(saved, [
      (const [r'C:', r'F:'], true),
    ]);

    final content = find.text('Search inside files and media');
    await tester.ensureVisible(content);
    await tester.tap(content);
    await tester.pumpAndSettle();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(saved.last, (const [r'C:', r'F:'], false));
  });

  testWidgets(
    'Browse, edit, cancel and exclude without selecting the whole drive',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const channel = MethodChannel('isearch/folders');
      final paths = <String?>[r'C:\One', null, r'C:\Work', r'C:\Work\Temp'];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => paths.removeAt(0),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      List<String>? saved, excluded;
      await tester.pumpWidget(
        MaterialApp(
          home: ScopeSetup(
            drives: const ['C:\\'],
            current: const [],
            excluded: const [],
            mode: LocationSelectionMode.selected,
            onSave: (roots, _, omit, _, _) async {
              saved = roots;
              excluded = omit;
            },
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await tester.ensureVisible(f);
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      await tap(find.text('Add folder'));
      expect(find.text('Only the folders listed below'), findsOneWidget);
      await tap(find.byTooltip('Edit folder'));
      expect(find.text(r'C:\One'), findsOneWidget);
      await tap(find.byTooltip('Edit folder'));
      await tap(find.text('Exclude folder'));
      await tap(find.byType(Checkbox));
      await tap(find.byType(Checkbox));
      await tap(find.text('Save and continue'));
      expect(saved, [r'C:\Work']);
      expect(excluded, [r'C:\Work\Temp']);
    },
  );
}
