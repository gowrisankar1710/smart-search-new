import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/text_extractor.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

void main() {
  test('a zip: names of every file, plus the text of supported documents inside', () async {
    final dir = await Directory.systemTemp.createTemp('zipc');
    addTearDown(() => dir.delete(recursive: true));
    final pdf = PdfDocument();
    pdf.pages.add().graphics.drawString('Vendor agreement renewal terms', PdfStandardFont(PdfFontFamily.helvetica, 12),
        bounds: const Rect.fromLTWH(0, 0, 500, 40));
    final pdfBytes = await pdf.save();
    pdf.dispose();

    final inner = Archive()..addFile(ArchiveFile('hidden.txt', 6, utf8.encode('secret')));
    final notes = utf8.encode('Meeting notes: budget forecast approved');
    final zip = Archive()
      ..addFile(ArchiveFile('docs/notes.txt', notes.length, notes))
      ..addFile(ArchiveFile('copy/notes.txt', notes.length, notes)) // identical: read once
      ..addFile(ArchiveFile('contracts/agreement.pdf', pdfBytes.length, pdfBytes))
      ..addFile(ArchiveFile('nested.zip', 0, ZipEncoder().encode(inner)!))
      ..addFile(ArchiveFile('photo.jpg', 3, [1, 2, 3]));
    final path = '${dir.path}/bundle.zip';
    File(path).writeAsBytesSync(ZipEncoder().encode(zip)!);

    final text = extractText(path, 'zip')!;
    // Every name is listed.
    for (final n in ['docs notes.txt', 'contracts agreement.pdf', 'nested.zip', 'photo.jpg']) {
      expect(text, contains(n));
    }
    // Documents inside are read; an identical copy only once.
    expect(text, contains('Vendor agreement renewal terms'));
    expect('budget forecast approved'.allMatches(text).length, 1);
    // Archives inside archives are not opened.
    expect(text, isNot(contains('secret')));
  });
}
