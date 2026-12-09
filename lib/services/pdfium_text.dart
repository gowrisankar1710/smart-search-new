import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:pdfium_dart/pdfium_dart.dart';

import '../core/text_tools.dart' show kMaxIndexedChars;
import 'text_extractor.dart' show PdfText, kPdfBlankPageChars, visibleChars;

/// PDF text through PDFium (Chrome's PDF engine, bundled by the pdfrx package).
///
/// Text only: a page's text is read from its content, and pictures inside are never
/// decoded – the file is opened by path, so PDFium reads just the parts it needs. The
/// pure-Dart reader worked through every picture: 6.9 s for a 71 MB PDF with 26 pages.
///
/// PDFium is not thread-safe: use it from one isolate only (the indexer's PDF reader).
class PdfiumText {
  PdfiumText._();

  static PDFium? _lib;
  static bool _tried = false;

  /// PDFium, loaded and initialised once per isolate; null when it isn't available
  /// (the caller falls back to the pure-Dart reader).
  static PDFium? get _pdfium {
    if (_tried) return _lib;
    _tried = true;
    for (final path in [null, ..._candidates()]) {
      try {
        final lib = getPdfium(modulePath: path);
        lib.FPDF_InitLibrary();
        _lib = lib;
        break;
      } catch (_) {}
    }
    return _lib;
  }

  /// Where PDFium may sit when the default lookup (linked into the macOS app; pdfium.dll
  /// next to the Windows .exe) fails: beside the executable, in the app's Frameworks,
  /// and – for tests – where Flutter builds it in the project.
  static List<String> _candidates() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    return [
      if (Platform.isWindows) p.join(exeDir, 'pdfium.dll'),
      if (Platform.isMacOS) ...[
        p.join(exeDir, '..', 'Frameworks', 'PDFium.framework', 'pdfium'),
        p.join(exeDir, '..', 'Frameworks', 'libpdfium.dylib'),
        p.join(exeDir, '..', 'Frameworks', 'libpdfium.framework', 'libpdfium'),
        p.join(Directory.current.path, 'build', 'native_assets', 'macos', 'libpdfium.dylib'),
      ],
      if (Platform.isWindows) p.join(Directory.current.path, 'build', 'native_assets', 'windows', 'pdfium.dll'),
    ];
  }

  static bool get available => _pdfium != null;

  /// The text of every page plus the metadata, or null when PDFium isn't available.
  /// Throws for a PDF it can't open; a password-protected one says "password".
  static PdfText? extract(String path) {
    final lib = _pdfium;
    if (lib == null) return null;
    return using((arena) {
      final doc = lib.FPDF_LoadDocument(path.toNativeUtf8(allocator: arena).cast(), nullptr);
      if (doc == nullptr) {
        final err = lib.FPDF_GetLastError();
        throw StateError(err == FPDF_ERR_PASSWORD ? 'PDF is password protected' : 'PDFium could not open the PDF (error $err)');
      }
      try {
        final count = lib.FPDF_GetPageCount(doc);
        final buf = StringBuffer();
        final blank = <int>[];
        var cap = 0;
        Pointer<UnsignedShort> chars = nullptr;
        // Text past what is indexed (see [normalizeContent]) is never read: a
        // 2,000-page manual stops once that much is in.
        for (var i = 0; i < count && buf.length < kMaxIndexedChars * 3; i++) {
          final page = lib.FPDF_LoadPage(doc, i);
          if (page == nullptr) {
            blank.add(i);
            continue;
          }
          try {
            final tp = lib.FPDFText_LoadPage(page);
            if (tp == nullptr) {
              blank.add(i);
              continue;
            }
            try {
              final n = lib.FPDFText_CountChars(tp);
              if (n <= 0) {
                blank.add(i);
                continue;
              }
              if (n + 1 > cap) {
                cap = n + 1;
                chars = arena<UnsignedShort>(cap); // freed with the arena
              }
              final got = lib.FPDFText_GetText(tp, 0, n, chars);
              final t = String.fromCharCodes(chars.cast<Uint16>().asTypedList(got > 0 ? got - 1 : 0));
              if (visibleChars(t, kPdfBlankPageChars) < kPdfBlankPageChars) blank.add(i);
              if (t.isNotEmpty) buf.writeln(t);
            } finally {
              lib.FPDFText_ClosePage(tp);
            }
          } finally {
            lib.FPDF_ClosePage(page);
          }
        }
        // Its metadata first – before any cut – when its pages have text; a scan stays
        // empty ("No extractable text"), as with the pure-Dart reader.
        final pages = buf.toString();
        if (pages.trim().isEmpty) return PdfText(pages, blank, count);
        final meta = StringBuffer();
        for (final tag in const ['Title', 'Author', 'Subject', 'Keywords']) {
          final v = _meta(lib, doc, tag, arena);
          if (v.trim().isNotEmpty) meta.writeln(v.trim());
        }
        return PdfText('$meta$pages', blank, count);
      } finally {
        lib.FPDF_CloseDocument(doc);
      }
    });
  }

  static String _meta(PDFium lib, FPDF_DOCUMENT doc, String tag, Arena arena) {
    final t = tag.toNativeUtf8(allocator: arena).cast<Char>();
    final bytes = lib.FPDF_GetMetaText(doc, t, nullptr, 0); // UTF-16LE, with the final 0
    if (bytes <= 2) return '';
    final out = arena<Uint16>(bytes ~/ 2);
    lib.FPDF_GetMetaText(doc, t, out.cast(), bytes);
    return String.fromCharCodes(out.asTypedList(bytes ~/ 2 - 1));
  }

}
