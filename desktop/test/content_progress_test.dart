import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/content_progress.dart';

void main() {
  testWidgets('Shows ready and discovered files separately by type', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ContentFileProgress(
            totals: (
              documents: 10,
              emptyDocuments: 2,
              photos: 8,
              recordings: 2,
              videos: 3,
            ),
            documentsByWords: 5,
            documentsByMeaning: 3,
            photos: 2,
            recordings: 1,
            videos: 3,
          ),
        ),
      ),
    );
    expect(find.text('5 of 10 searchable by words · 5 left'), findsOneWidget);
    expect(find.text('3 of 10 searchable by meaning · 7 left'), findsOneWidget);
    expect(find.text('2 of 8 searchable by meaning · 6 left'), findsOneWidget);
    expect(find.text('1 of 2 searchable by meaning · 1 left'), findsOneWidget);
    expect(find.text('3 of 3 searchable by meaning'), findsOneWidget);
    expect(find.text('Empty documents: 2'), findsOneWidget);
  });

  testWidgets('Shows the file estimate and measured passage progress', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ContentProgress(
            checkingFiles: true,
            fileChecksDone: 3,
            fileChecksTotal: 12,
            preparing: true,
            paused: false,
            passages: 100,
            pendingPassages: 25,
          ),
        ),
      ),
    );
    expect(find.text('3 of about 12 file checks complete'), findsOneWidget);
    expect(
      find.text('75 of 100 extracted passages ready for meaning search (75%)'),
      findsOneWidget,
    );
    final bars = tester.widgetList<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bars.map((bar) => bar.value), [0.25, 0.75]);
  });

  testWidgets('Shows pending passage progress while paused', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ContentProgress(
            checkingFiles: false,
            fileChecksDone: 12,
            fileChecksTotal: 12,
            preparing: false,
            paused: true,
            passages: 100,
            pendingPassages: 1,
          ),
        ),
      ),
    );
    expect(find.text('12 file checks complete'), findsOneWidget);
    expect(
      find.text('99 of 100 extracted passages ready for meaning search (99%)'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.99,
    );
  });
}
