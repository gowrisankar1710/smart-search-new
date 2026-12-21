import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/app_controller.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/ui/analysis_view.dart';
import 'package:smart_file_search/ui/home_screen.dart';
import 'package:smart_file_search/ui/theme.dart';

class _CountingController extends AppController {
  int builds = 0;
  @override
  List<TypeCount> fileTypes() {
    builds++; // asked for on every build of the page
    return super.fileTypes();
  }
}

void main() {
  testWidgets('typing and clearing a word never rebuild the page', (tester) async {
    tester.view.physicalSize = const Size(740, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = _CountingController()..ready = true;
    await tester.pumpWidget(MaterialApp(theme: buildTheme(Brightness.light), home: HomeScreen(controller: c)));
    await tester.pump(const Duration(milliseconds: 400));
    final before = c.builds;

    expect(find.byTooltip('Clear (Esc)'), findsNothing);
    await tester.enterText(find.byType(TextField), 'inv');
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'invoice');
    await tester.pump();
    await tester.tap(find.byTooltip('Clear (Esc)'));
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(find.byTooltip('Clear (Esc)'), findsNothing);
    expect(c.builds, before);

    // A keyword added with Enter is cleared too.
    await tester.enterText(find.byType(TextField), 'invoice');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    expect(find.widgetWithText(InputChip, 'invoice'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear (Esc)'));
    await tester.pump();
    expect(find.widgetWithText(InputChip, 'invoice'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('types being read and just done stay in view when the list is scrolled', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    TypeProgress t(String ext, int done) => TypeProgress(ext: ext, files: 100, analysed: done, background: 0);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AnalysisView(
          onContinue: () {},
          start: (onProgress) {
            onProgress(IndexProgress(
              phase: IndexPhase.analysing,
              found: 9000,
              analysed: 165,
              remaining: 8000,
              elapsed: const Duration(seconds: 9),
              scanned: 9000,
              types: [
                t('docx', 100), t('xlsx', 40), t('csv', 0), t('txt', 0), t('html', 0), t('rar', 0), t('pdf', 25), //
                for (var i = 0; i < 60; i++) t('x$i', 0),
              ],
            ));
            return Future.delayed(const Duration(days: 1), () => throw 'never');
          },
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    void inView() {
      for (final e in ['.docx', '.xlsx', '.pdf']) {
        expect(find.text(e).hitTestable(), findsOneWidget, reason: e);
      }
    }

    inView();
    await tester.drag(find.byType(GridView), const Offset(0, -900));
    await tester.pump();
    expect(find.text('.txt').hitTestable(), findsNothing);
    inView();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(days: 2));
  });
}
