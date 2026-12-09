import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/extract_worker.dart';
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

  test('PDFs are read for their text only: no OCR, scans marked "No extractable text"', () async {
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

    // OCR is never asked about a PDF, not even for a scan or a page without text.
    expect(ocr.asked, isEmpty);
    List<String> names(String q) => engine.find(q).hits.map((h) => h.file.name).toList();
    expect(names('revenue'), ['mixed.pdf']);
    expect(names('appendix'), ['mixed.pdf']);
    expect(names('signature'), isEmpty, reason: 'what OCR would have read is not read');
    // Every PDF is done; the scan is found by its name and marked.
    for (final f in store.files.values) {
      expect(f.status, IndexStatus.indexed, reason: f.name);
    }
    final scan = store.files.values.firstWhere((f) => f.name == 'scan.pdf');
    expect(scan.noExtractableText, isTrue);
    expect(store.files.values.firstWhere((f) => f.name == 'text.pdf').noExtractableText, isFalse);
    expect(names('scan'), ['scan.pdf']);

    // The PDF figures: one of each kind, no page sent to OCR.
    expect(last.pdf.textBased, 1);
    expect(last.pdf.mixed, 1);
    expect(last.pdf.scanned, 1);
    expect(last.pdf.ocrPages, 0);
    expect(last.pdf.failed, 0);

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
    expect(ocr.asked, isEmpty);
  });

  test('PDF metadata is searchable', () async {
    final dir = await Directory.systemTemp.createTemp('pdfmeta');
    addTearDown(() => dir.delete(recursive: true));
    final doc = PdfDocument();
    doc.pages.add().graphics.drawString('Body text of the policy', PdfStandardFont(PdfFontFamily.helvetica, 12),
        bounds: const Rect.fromLTWH(0, 0, 500, 50));
    doc.documentInformation
      ..title = 'Warranty handbook'
      ..author = 'Meridian Labs';
    File('${dir.path}/m.pdf').writeAsBytesSync(await doc.save());
    doc.dispose();
    final r = extractPdf('${dir.path}/m.pdf');
    expect(r.text, contains('Body text'));
    expect(r.text, contains('Warranty handbook'));
    expect(r.text, contains('Meridian Labs'));
  });

  test('PDFs are read by PDFium (text only, pictures never decoded)', () async {
    final w = await ExtractWorker.spawn(pdfium: true);
    addTearDown(w.kill);
    expect(w.pdfiumReady, isTrue, reason: 'the PDFium library must load');
    final dir = await Directory.systemTemp.createTemp('pdfium');
    addTearDown(() => dir.delete(recursive: true));
    await _pdf('${dir.path}/a.pdf', ['Quarterly revenue report for the board', null]);
    final r = await w.run(ExtractJob(['${dir.path}/a.pdf'], ['pdf'], 8640000000000000));
    expect(r.single.error, isNull);
    expect(r.single.text!.toLowerCase(), contains('quarterly revenue report'));
  });
}
