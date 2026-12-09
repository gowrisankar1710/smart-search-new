import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/services/index_store.dart';
import 'package:smart_file_search/services/search_engine.dart';
import 'package:smart_file_search/services/ocr_service.dart';
import 'package:smart_file_search/services/locations.dart';

void main() {
  test('no silent gap between the scan and the first file read', () async {
    final dir = await Directory.systemTemp.createTemp('gap');
    // Small files share sizes all the time but are never compared (cheaper to read);
    // files of 64 KB+ that share a type and size are.
    for (var i = 0; i < 6000; i++) {
      final ext = ['txt', 'csv', 'json', 'md', 'xml'][i % 5];
      await File('${dir.path}/f$i.$ext').writeAsString('line ${i % 40} ' * (50 + i % 7));
    }
    // Copies are files of the same type, size and name: report.txt in 1,500 folders.
    for (var i = 0; i < 1500; i++) {
      final sub = Directory('${dir.path}/g$i')..createSync();
      await File('${sub.path}/report.txt').writeAsString('${(i % 10)}' * 70000);
    }
    final sw = Stopwatch()..start();
    var last = 0, lastPhase = '', maxGap = 0, gapAt = '';
    var sawPreparing = false, prepTotal = 0;
    late IndexProgress end;
    await Indexer(IndexStore(), SearchEngine(), _NoOcr()).run(
      roots: [ScanRoot(dir.path, 'T')],
      skipPaths: const [],
      videos: false,
      onProgress: (p) {
        final now = sw.elapsedMilliseconds;
        if (now - last > maxGap) { maxGap = now - last; gapAt = '$lastPhase -> ${p.phase} (types ${p.types.length})'; }
        last = now; lastPhase = '${p.phase}';
        if (p.preparing) {
          sawPreparing = true;
          prepTotal = p.prepTotal;
        }
        end = p;
      },
    );
    // Same-size files are compared for copies before reading starts; the screen hears
    // about it ("Preparing results…") instead of standing still for seconds.
    expect(sawPreparing, isTrue);
    expect(prepTotal, 1500, reason: 'only the 70 KB same-named files are compared');
    expect(maxGap, lessThan(1000), reason: 'longest silence at $gapAt');
    expect(end.preparing, isFalse);
    await dir.delete(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 5)));
}

class _NoOcr implements OcrEngine {
  @override
  String get name => 'none';
  @override
  int get parallelism => 1;
  @override
  bool get readsPdf => false;
  @override
  Future<bool> isAvailable() async => false;
  @override
  Future<String> recognize(String path) async => '';
  @override
  Future<ImageReading> analyzeImage(String path, {List<int>? pages}) async => const ImageReading('');
}
