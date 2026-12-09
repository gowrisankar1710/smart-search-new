import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/index_store.dart';
import 'package:smart_file_search/services/indexer.dart';
import 'package:smart_file_search/services/locations.dart';
import 'package:smart_file_search/services/ocr_service.dart';
import 'package:smart_file_search/services/search_engine.dart';
import 'package:smart_file_search/services/text_extractor.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

/// OCR that can read PDFs and records which pages it was asked for.
class _PageOcr implements OcrEngine {
  final asked = <String, List<int>?>{};
  @override
  String get name => 'Test OCR';
  @override
  int get parallelism => 1;
  @override
  bool get readsPdf => true;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<String> recognize(String path) async => '';
  @override
  Future<ImageReading> analyzeImage(String path, {List<int>? pages}) async {
    asked[path.split('/').last] = pages;
    return const ImageReading('stamped invoice signature');
  }
}

Future<void> _pdf(String path, List<String?> pages) async {
  final doc = PdfDocument();
  for (final text in pages) {
    final page = doc.pages.add();
    if (text != null) {
      page.graphics.drawString(text, PdfStandardFont(PdfFontFamily.helvetica, 12),
          bounds: const Rect.fromLTWH(0, 0, 500, 50));
    }
  }
  File(path).writeAsBytesSync(await doc.save());
  doc.dispose();
}

void main() {
  test('pages without a text layer are found', () async {
    final dir = await Directory.systemTemp.createTemp('pdfp');
    addTearDown(() => dir.delete(recursive: true));
    await _pdf('${dir.path}/m.pdf', ['Quarterly revenue report for the board', null, 'Appendix with all the tables']);
    final r = extractPdf('${dir.path}/m.pdf');
    expect(r.pageCount, 3);
    expect(r.blankPages, [1]);
    expect(r.text, contains('Quarterly revenue'));
    expect(r.text, contains('Appendix'));
  });

  test('OCR reads only the pages without text; scanned PDFs every page; text PDFs none', () async {
    final dir = await Directory.systemTemp.createTemp('pdfp');
    addTearDown(() => dir.delete(recursive: true));
    await _pdf('${dir.path}/mixed.pdf', ['Quarterly revenue report for the board', null, 'Appendix with all the tables']);
    await _pdf('${dir.path}/scan.pdf', [null, null]);
    await _pdf('${dir.path}/text.pdf', ['Plain text document with a full text layer']);

    final ocr = _PageOcr();
    final engine = SearchEngine();
    final store = IndexStore();
    late IndexProgress last;
    await Indexer(store, engine, ocr).run(
      roots: [ScanRoot(dir.path, 'Test')],
      skipPaths: const [],
      onProgress: (p) => last = p,
      videos: false,
      maxWorkers: 2,
    );

    expect(ocr.asked.containsKey('text.pdf'), isFalse);
    expect(ocr.asked['mixed.pdf'], [1]);
    expect(ocr.asked.containsKey('scan.pdf'), isTrue);
    expect(ocr.asked['scan.pdf'], isNull, reason: 'every page');

    // The mixed PDF is searchable by its text layer and by what its scanned page says.
    List<String> names(String q) => engine.find(q).hits.map((h) => h.file.name).toList();
    expect(names('revenue'), ['mixed.pdf']);
    expect(names('signature'), containsAll(['mixed.pdf', 'scan.pdf']));

    // The PDF card's figures: one PDF of each kind, one scanned page OCR'd in the mixed one.
    expect(last.pdf.textBased, 1);
    expect(last.pdf.mixed, 1);
    expect(last.pdf.scanned, 1);
    expect(last.pdf.ocrPages, 1);
    expect(last.pdf.failed, 0);
    expect(last.pdf.cached, 0);
    expect(last.pdf.bytesRead, greaterThan(0));

    // A second run reads nothing again: all three PDFs are reused from the first.
    await Indexer(store, engine, ocr).run(
      roots: [ScanRoot(dir.path, 'Test')],
      skipPaths: const [],
      onProgress: (p) => last = p,
      videos: false,
      maxWorkers: 2,
    );
    expect(last.pdf.cached, 3);
    expect(last.pdf.read, 0);
  });
}
