import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/app_controller.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/index_store.dart';
import 'package:smart_file_search/services/locations.dart';
import 'package:smart_file_search/ui/onboarding_screen.dart';
import 'package:smart_file_search/ui/uploads.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String a, b, c3;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('uploads');
    a = (File('${dir.path}/alpha.txt')..writeAsStringSync('quarterly zebra report')).path;
    b = (File('${dir.path}/beta.md')..writeAsStringSync('meeting notes about llamas')).path;
    c3 = (File('${dir.path}/gamma.txt')..writeAsStringSync('third file with otters')).path;
  });
  tearDown(() => dir.delete(recursive: true));

  test('upload mode and the uploaded files are kept across a restart', () async {
    final file = File('${dir.path}/smart_index_v2.jsonl.gz');
    final s1 = IndexStore();
    await s1.loadFrom(file);
    s1
      ..uploadMode = true
      ..uploadedFiles.addAll([a, b]);
    await s1.save();

    final s2 = IndexStore();
    await s2.loadFrom(file);
    expect(s2.uploadMode, isTrue);
    expect(s2.uploadedFiles, [a, b]);
  });

  test('picking more files adds only the new ones, in order', () {
    expect(mergePicked([a, b], [b, c3, a]), [a, b, c3]);
    expect(mergePicked(const [], [a, a]), [a]);
  });

  test('upload mode analyses and searches only the uploaded files', () async {
    final c = AppController();
    // Left over from an earlier analysis: not part of upload mode.
    c.store.files['/elsewhere/old.txt'] = IndexedFile(path: '/elsewhere/old.txt', size: 1, modifiedMs: 1);

    await c.useUploads([a, b, dir.path, '${dir.path}/missing.txt']);
    expect(c.uploadMode, isTrue);
    expect(c.uploadedFiles, [a, b], reason: 'folders and missing files are left out');
    expect(c.store.files.keys.toSet(), {a, b});

    final summary = await c.analyse(onProgress: (_) {});
    expect(summary.remaining, 0);
    expect(c.store.files[a]!.status, IndexStatus.indexed);
    expect(c.engine.find('zebra').hits.single.file.path, a);
    expect(c.engine.find('llamas').hits.single.file.path, b);

    // Search page: upload more – files already uploaded are not added twice.
    expect(await c.addUploads([c3, a]), 1);
    expect(c.uploadedFiles, [a, b, c3]);
    for (var i = 0; i < 200 && c.store.files[c3]!.isPending; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(c.engine.find('otters').hits.single.file.path, c3);

    await c.removeUpload(b);
    expect(c.uploadedFiles, [a, c3]);
    expect(c.store.files.containsKey(b), isFalse);
    expect(c.engine.find('llamas').hits, isEmpty);

    // Switching to All folders: every upload is disconnected, back to the intro screen.
    c.store.initialDone = true;
    await c.disconnectUploads();
    expect(c.uploadMode, isFalse);
    expect(c.uploadedFiles, isEmpty);
    expect(c.store.files, isEmpty);
    expect(c.needsOnboarding, isTrue);
    expect(File(a).existsSync(), isTrue, reason: 'files on disk are never deleted');
  });

  test('all folders: removing an upload inside a searched folder keeps it searchable', () async {
    final c = AppController();
    c.roots = [ScanRoot(dir.path, 'Test')];
    final outside = await Directory.systemTemp.createTemp('outside');
    addTearDown(() => outside.delete(recursive: true));
    final o = (File('${outside.path}/far.txt')..writeAsStringSync('far away')).path;

    expect(await c.addUploads([a, o]), 2);
    expect(c.uploadMode, isFalse);
    await c.removeUpload(a);
    await c.removeUpload(o);
    expect(c.store.files.containsKey(a), isTrue, reason: 'inside a searched folder');
    expect(c.store.files.containsKey(o), isFalse);
    await c.indexer.cancel();
  });

  testWidgets('switching to All folders asks before disconnecting', (tester) async {
    final c = AppController();
    c.store
      ..uploadMode = true
      ..initialDone = true
      ..uploadedFiles.addAll([a, b]);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => TextButton(onPressed: () => confirmSwitchToAllFolders(ctx, c), child: const Text('go')),
      ),
    ));

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('Disconnect uploaded files?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(c.uploadMode, isTrue, reason: 'cancelled: nothing changes');

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Disconnect'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    expect(c.uploadMode, isFalse);
    expect(c.uploadedFiles, isEmpty);
    expect(c.needsOnboarding, isTrue);
  });

  testWidgets('the intro screen offers All folders (default) and Upload files', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final c = AppController();
    await tester.pumpWidget(MaterialApp(home: OnboardingScreen(controller: c)));

    expect(find.text('All folders'), findsOneWidget);
    expect(find.text('Upload files'), findsOneWidget);
    expect(find.text('Places to search'), findsOneWidget, reason: 'All folders is the default');

    await tester.tap(find.text('Upload files'));
    await tester.pumpAndSettle();
    expect(find.text('Files to analyse'), findsOneWidget);
    expect(find.text('Choose files'), findsOneWidget);
    expect(find.text('Places to search'), findsNothing);
  });
}
