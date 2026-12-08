import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/index_store.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/services/locations.dart';
import 'package:smart_file_search/services/ocr_service.dart';
import 'package:smart_file_search/services/search_engine.dart';

void main() {
  test('documents-only analysis: exact counts per folder and drive, images left for later', () async {
    final drive = await Directory.systemTemp.createTemp('drive');
    addTearDown(() => drive.delete(recursive: true));
    final docs = Directory('${drive.path}/Documents')..createSync();
    for (var i = 0; i < 5; i++) {
      File('${docs.path}/note_$i.txt').writeAsStringSync('meeting notes $i');
    }
    File('${docs.path}/scan.png').writeAsBytesSync([1, 2, 3]);
    File('${drive.path}/budget.csv').writeAsStringSync('rent,1200');
    File('${drive.path}/archive.zip').writeAsBytesSync([80, 75, 3, 4]);
    File('${drive.path}/photo.jpg').writeAsBytesSync([1, 2, 3]);

    final store = IndexStore();
    final engine = SearchEngine();
    final indexer = Indexer(store, engine, _FakeOcrEngine());
    final progress = <IndexProgress>[];
    final summary = await indexer.run(
      roots: [ScanRoot(docs.path, 'Documents'), ScanRoot(drive.path, 'Drive D:', wholeDrive: true)],
      skipPaths: const [],
      onProgress: progress.add,
      videos: false,
      images: false,
    );

    final last = progress.last;
    expect(last.scanned, 9);
    final folder = last.roots[0], disk = last.roots[1];
    // Files belong to the most specific root: Documents' files aren't counted again on the drive.
    expect(folder.files, 6);
    expect(folder.background, 1);
    expect(folder.analysed, 5);
    expect(folder.fraction, 1);
    expect(disk.drive, isTrue);
    expect(disk.files, 3);
    expect(disk.background, 1);
    expect(disk.analysed, 2);
    expect(last.rootsFraction, 1);
    expect(last.rootsAnalysed, 7);

    // Documents are read; images wait for the background run.
    expect(engine.find('meeting').hits, isNotEmpty);
    expect(store.files['${docs.path}/scan.png']!.status, IndexStatus.pending);
    expect(summary.remaining, 0);
    expect(summary.deferred, 2);

    // Progress never claims more than is there.
    for (final pr in progress) {
      for (final r in pr.roots) {
        expect(r.analysed, lessThanOrEqualTo(r.files));
      }
    }

    await indexer.run(roots: const [], skipPaths: const [], scan: false, onProgress: (_) {});
    expect(store.files.values.where((f) => f.isPending), isEmpty);
  });
}

class _FakeOcrEngine implements OcrEngine {
  @override
  String get name => 'Test OCR';

  @override
  int get parallelism => 1;

  @override
  bool get readsPdf => true;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<String> recognize(String path) async => 'receipt total 42';

  @override
  Future<ImageReading> analyzeImage(String path, {List<int>? pages}) async =>
      const ImageReading('receipt total 42', [ImageLabel('document', 0.9)]);
}
