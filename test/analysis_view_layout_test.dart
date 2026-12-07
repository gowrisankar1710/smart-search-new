import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/ui/analysis_view.dart';

List<RootProgress> _roots(int n) => [
      for (var i = 0; i < n; i++)
        RootProgress(
          path: i < n - 3 ? r'C:\Users\me\Folder' '$i' : '${String.fromCharCode(67 + i)}:\\',
          label: i < n - 3 ? 'Folder with a long name $i' : 'Drive ${String.fromCharCode(67 + i)}:',
          drive: i >= n - 3,
          files: 1000 + i * 37,
          analysed: 400 + i * 11,
          background: 120,
        ),
    ];

const _exts = ['pdf', 'docx', 'xlsx', 'pptx', 'txt', 'md', 'jpg', 'png', 'heic', 'json', 'html', 'csv', 'mp4', 'dart', ''];
List<TypeProgress> _types() => [
      for (var i = 0; i < _exts.length; i++)
        TypeProgress(
          ext: _exts[i],
          files: 900 + i * 53,
          analysed: i < 4 ? 900 + i * 53 : 120 + i,
          background: _exts[i] == 'mp4' ? 900 + i * 53 : 0,
        ),
    ];

IndexProgress _progress(IndexPhase phase, int roots) => IndexProgress(
      phase: phase,
      found: 50000,
      analysed: 1234,
      remaining: 400,
      elapsed: const Duration(seconds: 42),
      scanned: 48211,
      current: r'C:\Users\me\Documents\a very long folder name\report final v3.pdf',
      roots: _roots(roots),
      types: _types(),
    );

Future<void> _pump(WidgetTester tester, Size size, Future<IndexSummary> Function(void Function(IndexProgress)) start) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: AnalysisView(start: start, onContinue: () {}))));
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  const sizes = [Size(1440, 900), Size(1280, 720), Size(1000, 620), Size(880, 480), Size(400, 820)];

  for (final size in sizes) {
    for (final phase in [IndexPhase.scanning, IndexPhase.analysing]) {
      testWidgets('running, $phase, ${size.width.toInt()}×${size.height.toInt()}: fits without overflow', (tester) async {
        final never = Completer<IndexSummary>();
        await _pump(tester, size, (onProgress) {
          onProgress(_progress(phase, 14));
          return never.future;
        });
        expect(tester.takeException(), isNull);
        // Wide windows don't scroll the page: only the file type grid may scroll.
        if (size.width >= 860) expect(find.byType(SingleChildScrollView), findsNothing);
        await tester.pumpWidget(const SizedBox()); // stops the ticker
      });
    }

    testWidgets('done, ${size.width.toInt()}×${size.height.toInt()}: fits without overflow', (tester) async {
      await _pump(tester, size, (onProgress) async {
        onProgress(_progress(IndexPhase.done, 14));
        return const IndexSummary(
          found: 50000,
          analysed: 9000,
          remaining: 0,
          deferred: 1200,
          elapsed: Duration(minutes: 4, seconds: 12),
          filesPerSecond: 210,
          hitTimeLimit: false,
        );
      });
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
      if (size.width >= 860) expect(find.byType(SingleChildScrollView), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
