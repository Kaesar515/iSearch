import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/result_details.dart';

void main() {
  const FileResult pdf = (
    path: r'C:\Documents\Project brief.pdf',
    name: 'Project brief.pdf',
    bytes: 1024,
    modified: 1,
    isDirectory: false,
  );
  const FileResult directory = (
    path: r'D:\Projects\Notes',
    name: 'Notes',
    bytes: 0,
    modified: 0,
    isDirectory: true,
  );

  testWidgets('Details columns, type icons and file actions', (tester) async {
    final actions = <(String, ResultAction)>[];
    final selected = <String>[];
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1240, 530));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ResultDetails(
            files: const [pdf, directory],
            selected: pdf.path,
            onSelect: selected.add,
            onAction: (file, action) => actions.add((file.path, action)),
            formatSize: (bytes) => '$bytes bytes',
            formatModified: (_, _) => 'Dec 3',
            evidence: (file) =>
                file.path == pdf.path ? 'Page 2 · Additional evidence' : null,
          ),
        ),
      ),
    );
    expect(find.text('Name'), findsOneWidget);
    expect(find.text('Folder'), findsOneWidget);
    expect(find.text('Size'), findsOneWidget);
    expect(find.text('Modified'), findsOneWidget);
    expect(find.text(r'C:\Documents'), findsOneWidget);
    expect(find.byIcon(Icons.picture_as_pdf_rounded), findsOneWidget);
    expect(find.byIcon(Icons.folder_rounded), findsOneWidget);
    expect(find.text('1024 bytes'), findsOneWidget);
    expect(find.text('Page 2 · Additional evidence'), findsOneWidget);
    expect(
      tester.getCenter(find.byTooltip('Open file')).dx,
      lessThan(tester.getCenter(find.text(r'C:\Documents')).dx),
    );
    expect(
      tester.getCenter(find.text(r'C:\Documents')).dx,
      lessThan(tester.getCenter(find.byTooltip('Copy file path').first).dx),
    );
    await tester.tap(find.text(pdf.name));
    await tester.tap(find.byTooltip('Open file'));
    await tester.tap(find.byTooltip('Open containing folder').first);
    await tester.tap(find.byTooltip('Copy file path').first);
    expect(selected, [pdf.path]);
    expect(actions, [
      (pdf.path, ResultAction.open),
      (pdf.path, ResultAction.reveal),
      (pdf.path, ResultAction.copy),
    ]);

    await tester.binding.setSurfaceSize(const Size(430, 410));
    await tester.pumpAndSettle();
    expect(find.text('Name'), findsOneWidget);
    expect(find.text('Folder'), findsOneWidget);
    expect(find.text('Modified'), findsNothing);
    expect(find.byTooltip('Copy file path'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });
}
