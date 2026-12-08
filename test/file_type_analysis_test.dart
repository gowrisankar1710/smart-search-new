import 'dart:io';

import 'package:archive/archive.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/file_types.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/index_store.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/services/locations.dart';
import 'package:smart_file_search/services/ocr_service.dart';
import 'package:smart_file_search/services/search_engine.dart';

/// Records the order in which file contents were read.
class _RecordingEngine extends SearchEngine {
  final read = <String>[];

  @override
  void upsert(IndexedFile f, {Map<String, int>? contentTf}) {
    if (f.status == IndexStatus.indexed) read.add(f.ext);
    super.upsert(f, contentTf: contentTf);
  }
}

class _FakeOcrEngine implements OcrEngine {
  @override
  String get name => 'Test OCR';
  @override
  int get parallelism => 1;
  @override
  bool get readsPdf => false;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<String> recognize(String path) async => 'receipt total 42';
  @override
  Future<ImageReading> analyzeImage(String path) async => const ImageReading('receipt total 42', []);
}

void main() {
  test('types are ordered: everyday documents first, the quickest type first within a tier', () {
    final files = [
      ('main.dart', 10.0), ('a.txt', 50.0), ('b.txt', 50.0), ('photo.jpg', 1.0),
      ('report.docx', 30.0), ('notes.txt', 5.0),
    ];
    final (ordered, types) = groupByType(files, (f) => extensionOf(f.$1), (f) => f.$2);
    expect(types, ['docx', 'txt', 'jpg', 'dart']);
    // The 11 priority types are handed out first, in their listed order.
    final (_, prio) = groupByType(
        ['zip', 'png', 'md', 'xml', 'json', 'rar', 'html', 'txt', 'csv', 'pptx', 'xlsx', 'docx', 'pdf'], (e) => e, (_) => 1.0);
    expect(prio, [...priorityExtensions, 'md', 'png']);
    // Within a type the given order is kept.
    expect(ordered.map((f) => f.$1), ['report.docx', 'a.txt', 'b.txt', 'notes.txt', 'photo.jpg', 'main.dart']);
    expect(typeLabel('pdf'), '.pdf');
    expect(typeLabel(''), 'No extension');
  });

  test('analysis reads one file type after another, counted across every folder', () async {
    final home = await Directory.systemTemp.createTemp('home');
    addTearDown(() => home.delete(recursive: true));
    final desktop = Directory('${home.path}/Desktop')..createSync();
    final documents = Directory('${home.path}/Documents')..createSync();
    for (var i = 0; i < 6; i++) {
      File('${desktop.path}/note_$i.txt').writeAsStringSync('meeting notes $i');
      File('${documents.path}/todo_$i.md').writeAsStringSync('# plan $i');
    }
    for (var i = 0; i < 4; i++) {
      File('${documents.path}/report_$i.txt').writeAsStringSync('quarterly report $i');
      File('${desktop.path}/data_$i.json').writeAsStringSync('{"k": $i}');
    }
    File('${desktop.path}/scan.png').writeAsBytesSync([1, 2, 3]);
    File('${documents.path}/clip.mp4').writeAsBytesSync([0, 0, 0, 24]);
    File('${documents.path}/archive.zip').writeAsBytesSync([80, 75, 3, 4]);

    final store = IndexStore();
    final engine = _RecordingEngine();
    final indexer = Indexer(store, engine, _FakeOcrEngine());
    final progress = <IndexProgress>[];
    await indexer.run(
      roots: [ScanRoot(desktop.path, 'Desktop'), ScanRoot(documents.path, 'Documents')],
      skipPaths: const [],
      onProgress: progress.add,
      videos: false,
      maxWorkers: 1,
    );

    // Documents are read type by type – never one type, then another, then back.
    final docs = engine.read.where((e) => e != 'png').toList();
    final runs = <String>[];
    for (final e in docs) {
      if (runs.isEmpty || runs.last != e) runs.add(e);
    }
    expect(runs.toSet().length, runs.length, reason: 'types interleaved: $docs');
    expect(runs.toSet(), {'txt', 'md', 'json'});

    final types = {for (final t in progress.last.types) t.ext: t};
    // .txt files from Desktop and Documents together.
    expect(types['txt']!.files, 10);
    expect(types['md']!.files, 6);
    expect(types['png']!.ready, isTrue); // pictures are part of the analysis now
    // Videos are read by the background run; files with nothing inside aren't listed.
    expect(types['mp4']!.total, 0);
    expect(types['mp4']!.background, 1);
    expect(types.containsKey('zip'), isTrue); // archives: the list of files inside is read
    for (final e in ['txt', 'md', 'json', 'png']) {
      expect(types[e]!.ready, isTrue, reason: e);
    }
    // Progress never claims more than is there.
    for (final pr in progress) {
      for (final t in pr.types) {
        expect(t.analysed, lessThanOrEqualTo(t.files));
      }
    }
  });

  test('typing an extension lists files of that type first, then related matches', () {
    final engine = SearchEngine();
    final now = DateTime.now().millisecondsSinceEpoch;
    // A newer picture and document mention "pdf"; the PDFs are older.
    engine.upsert(IndexedFile(path: '/d/pdf_export.png', size: 1, modifiedMs: now));
    engine.upsert(IndexedFile(path: '/d/how to make a pdf.docx', size: 1, modifiedMs: now));
    engine.upsert(IndexedFile(path: '/d/invoice.pdf', size: 1, modifiedMs: 0));
    engine.upsert(IndexedFile(path: '/d/report.pdf', size: 1, modifiedMs: 0));
    for (final q in ['pdf', '.pdf', '*.PDF']) {
      final exts = engine.find(q).hits.map((h) => h.file.ext).toList();
      expect(exts.take(2), ['pdf', 'pdf'], reason: q);
      expect(exts.skip(2).toSet(), {'png', 'docx'}, reason: q);
    }
  });

  test('search can be limited to one file type', () {
    final engine = SearchEngine();
    for (final path in ['/d/plan.txt', '/d/plan.md', '/d/plan.pdf']) {
      engine.upsert(IndexedFile(path: path, size: 1, modifiedMs: 0));
    }
    expect(engine.find('plan').hits, hasLength(3));
    expect(engine.find('plan', ext: 'md').hits.single.file.path, '/d/plan.md');

    // Only fully analysed types are searched; the others are left out until ready.
    final ready = engine.find('plan', exts: {'txt', 'md'});
    expect(ready.hits.map((h) => h.file.ext).toSet(), {'txt', 'md'});
    // Matches per type are counted before the one-type filter, for the type list.
    final one = engine.find('plan', ext: 'md', exts: {'txt', 'md'});
    expect(one.hits, hasLength(1));
    expect(one.extCounts, {'txt': 1, 'md': 1});
  });

  test('the 11 priority types are analysed before any other type, with several readers', () async {
    final dir = await Directory.systemTemp.createTemp('prio');
    addTearDown(() => dir.delete(recursive: true));
    void make(String ext, int n, String body) {
      for (var i = 0; i < n; i++) {
        File('${dir.path}/f_${ext}_$i.$ext').writeAsStringSync('$body $i');
      }
    }

    // Created in reverse order, so disk order gives no help.
    make('md', 5, '# notes');
    make('xml', 6, '<a>x</a>');
    make('json', 6, '{"k": 1}');
    make('html', 6, '<p>page</p>');
    make('txt', 8, 'plain text');
    make('csv', 6, 'a,b,c');
    for (var i = 0; i < 3; i++) {
      File('${dir.path}/img_$i.png').writeAsBytesSync([1, 2, 3]);
    }
    final zip = Archive()..addFile(ArchiveFile('inside/report.pdf', 3, [1, 2, 3]));
    File('${dir.path}/bundle.zip').writeAsBytesSync(ZipEncoder().encode(zip)!);

    final engine = _RecordingEngine();
    // Images are read instantly: an image lane not waiting its turn would read them first.
    final indexer = Indexer(IndexStore(), engine, _FakeOcrEngine());
    await indexer.run(
      roots: [ScanRoot(dir.path, 'Test')],
      skipPaths: const [],
      onProgress: (_) {},
      videos: false,
      maxWorkers: 4,
    );

    final read = engine.read;
    // Every file of the 11 priority types is read before any other type is started –
    // images included. (Within them readers work in parallel, so which finishes first
    // varies; the order they are handed out in is checked by groupByType's test.)
    final lastPriority = read.lastIndexWhere(isPriorityType);
    final firstOther = read.indexWhere((e) => !isPriorityType(e));
    expect(lastPriority, lessThan(firstOther), reason: '$read');
    expect(read.where(isPriorityType).length, 6 + 8 + 6 + 6 + 6 + 1);
    expect(read.skip(lastPriority + 1).toSet(), {'md', 'png'});
  });
}
