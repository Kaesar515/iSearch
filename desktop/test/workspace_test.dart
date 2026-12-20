import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/workspace.dart';

void main() {
  testWidgets(
    'Settings adapts to narrow screens and keeps categories reachable',
    (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final width in [1280.0, 720.0]) {
        await tester.binding.setSurfaceSize(Size(width, 800));
        int selected = -1;
        await tester.pumpWidget(
          MaterialApp(
            theme: workspaceTheme(Brightness.dark),
            home: SettingsWorkspace(
              index: 0,
              onPage: (i) => selected = i,
              back: () {},
              children: const [Text('Preferences')],
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Performance'));
        expect(selected, 4);
        expect(tester.takeException(), isNull);
      }
    },
  );
  testWidgets('Grid and list keep the same file and real excerpt', (
    tester,
  ) async {
    for (final grid in [false, true]) {
      bool selected = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 330,
              height: 200,
              child: WorkspaceCard(
                file: const (
                  path: r'C:\Docs\Report.pdf',
                  name: 'Report.pdf',
                  bytes: 123,
                  modified: 1,
                  isDirectory: false,
                ),
                selected: false,
                grid: grid,
                query: 'note',
                excerpt: 'A note in the report',
                badge: 'Text match',
                date: 'May 1',
                size: '123 B',
                load: null,
                onSelect: () => selected = true,
                action: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Report.pdf'));
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
      expect(selected, isTrue);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('Tall photos fit the pane and failed frames stay local', (
    tester,
  ) async {
    final bytes = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const Color(0xff557755), BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(200, 1200);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      picture.dispose();
      return data!.buffer.asUint8List();
    });
    expect(bytes, isNotNull);
    Widget pane(bool success) => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 380,
          height: 340,
          child: WorkspacePreview(
            file: (
              path: 'C:/Public/test.png',
              name: 'test.png',
              modified: 1,
              bytes: 12,
              isDirectory: false,
            ),
            image: Future.value(success ? bytes : null),
            excerpt: null,
            query: 'test',
            info: 'test',
            onClose: () {},
            onAction: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpWidget(pane(true));
    await tester.pump();
    expect(tester.getBottomLeft(find.byType(Image)).dy, lessThanOrEqualTo(340));
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.contain);
    await tester.pumpWidget(pane(false));
    await tester.pump();
    expect(find.text('Preview unavailable'), findsOneWidget);
  });
}
