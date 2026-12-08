/// Text extraction for documents. Runs inside extractor isolates – no Flutter UI code here.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

import '../core/file_types.dart';

const _maxPdfPages = 300;
const _maxPlainBytes = 1 << 20; // 1 MB of a text file is plenty for search

/// Returns raw extracted text, or null when the type has no extractor.
String? extractText(String path, String ext) {
  final file = File(path);
  switch (ext) {
    case 'pdf':
      return _pdf(file);
    case 'docx':
    case 'docm':
    case 'dotx':
      return _zip(file, (n) =>
          n == 'word/document.xml' ||
          n == 'word/footnotes.xml' ||
          (n.startsWith('word/header') || n.startsWith('word/footer')) && n.endsWith('.xml'));
    case 'pptx':
      return _zip(file, (n) =>
          (n.startsWith('ppt/slides/slide') || n.startsWith('ppt/notesSlides/')) && n.endsWith('.xml'));
    case 'xlsx':
    case 'xlsm':
      return _zip(
        file,
        (n) => n == 'xl/sharedStrings.xml' || n == 'xl/workbook.xml' ||
            (n.startsWith('xl/worksheets/sheet') && n.endsWith('.xml')),
        transform: (name, xml) => name.startsWith('xl/worksheets/') ? _inlineCellText(xml) : xmlToText(xml),
      );
    case 'odt':
    case 'ods':
    case 'odp':
      return _zip(file, (n) => n == 'content.xml');
    case 'rtf':
      return _rtf(file);
    case 'zip':
      return _archiveListing(_zipNames(file));
    case 'rar':
      return _archiveListing(_rarNames(file));
    case 'doc':
    case 'xls':
    case 'ppt':
      return _binaryStrings(file);
  }
  if (textExtensions.contains(ext)) {
    final t = _plain(file);
    return (ext == 'html' || ext == 'htm' || ext == 'xml') ? xmlToText(t) : t;
  }
  return _sniffed(file, ext);
}

// ---------------------------------------------------------------- PDF
String _pdf(File f) {
  final doc = PdfDocument(inputBytes: f.readAsBytesSync());
  try {
    final count = doc.pages.count;
    if (count == 0) return '';
    return PdfTextExtractor(doc).extractText(startPageIndex: 0, endPageIndex: min(count, _maxPdfPages) - 1);
  } finally {
    doc.dispose();
  }
}

// ---------------------------------------------------------------- Office Open XML / ODF
String _zip(File f, bool Function(String name) want, {String Function(String name, String xml)? transform}) {
  final archive = ZipDecoder().decodeBytes(f.readAsBytesSync());
  final buf = StringBuffer();
  for (final entry in archive.files) {
    if (!entry.isFile || !want(entry.name)) continue;
    final xml = utf8.decode(entry.content as List<int>, allowMalformed: true);
    buf.writeln(transform != null ? transform(entry.name, xml) : xmlToText(xml));
    if (buf.length > 600000) break;
  }
  return buf.toString();
}

final _tag = RegExp(r'<[^>]+>');
final _blockEnd = RegExp(r'</(w:p|a:p|text:p|text:h|si|row|p|div|li|tr|h\d)>|<(w:br|w:tab|text:line-break|br)\s*/?>', caseSensitive: false);
final _odfSpace = RegExp(r'<text:s[^>]*/>|<w:tab/>');
final _script = RegExp(r'<(script|style)[^>]*>.*?</\1>', caseSensitive: false, dotAll: true);
final _inlineT = RegExp(r'<t[^>]*>([^<]*)</t>');

String xmlToText(String xml) => decodeEntities(
      xml.replaceAll(_script, ' ').replaceAll(_odfSpace, ' ').replaceAll(_blockEnd, '\n').replaceAll(_tag, ''),
    );

/// Inline strings plus typed values (numbers, dates, formula results). Shared-string cells
/// (t="s") only hold an index – their text comes from sharedStrings.xml.
String _inlineCellText(String sheetXml) {
  final out = StringBuffer();
  for (final m in _inlineT.allMatches(sheetXml)) {
    out
      ..write(m.group(1))
      ..write(' ');
  }
  for (final m in _cellValue.allMatches(sheetXml)) {
    if (m.group(1)!.contains('t="s"')) continue;
    out
      ..write(m.group(2))
      ..write(' ');
  }
  return decodeEntities(out.toString());
}

final _cellValue = RegExp(r'<c\b([^>]*)>(?:<f[^>]*>[^<]*</f>|<f[^>]*/>)?<v>([^<]*)</v>');

final _numEntity = RegExp(r'&#(x?)([0-9a-fA-F]+);');
String decodeEntities(String s) => s
    .replaceAllMapped(_numEntity, (m) {
      final code = int.tryParse(m.group(2)!, radix: m.group(1)!.isEmpty ? 10 : 16);
      return code == null || code > 0x10FFFF ? ' ' : String.fromCharCode(code);
    })
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&');

// ---------------------------------------------------------------- Plain text
/// Unknown extension: read it as text unless the first 8 KB look binary.
String _sniffed(File f, String ext) {
  final raf = f.openSync();
  final List<int> head;
  try {
    head = raf.readSync(min(raf.lengthSync(), 8192));
  } finally {
    raf.closeSync();
  }
  if (head.isEmpty || _looksBinary(head)) return '';
  final t = _plain(f);
  const markup = {'svg', 'xib', 'storyboard', 'plist', 'xcscheme', 'xcworkspacedata', 'iml', 'xaml', 'resx'};
  return markup.contains(ext) ? xmlToText(t) : t;
}

bool _looksBinary(List<int> b) {
  if (b.length >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF))) return false;
  var odd = 0;
  for (final c in b) {
    if (c == 0) return true;
    if (c < 9 || (c > 13 && c < 32)) odd++;
  }
  return odd > b.length ~/ 20;
}

String _plain(File f) {
  final raf = f.openSync();
  try {
    final bytes = raf.readSync(min(raf.lengthSync(), _maxPlainBytes));
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) return _utf16le(bytes, 2);
    return utf8.decode(bytes, allowMalformed: true);
  } finally {
    raf.closeSync();
  }
}

String _utf16le(List<int> b, int start) {
  final codes = <int>[];
  for (var i = start; i + 1 < b.length; i += 2) {
    codes.add(b[i] | (b[i + 1] << 8));
  }
  return String.fromCharCodes(codes);
}

// ---------------------------------------------------------------- Archives (.zip / .rar)
/// Archives are not unpacked: the names of the files inside are what becomes searchable.
const _maxArchiveEntries = 20000;

String _archiveListing(List<String> names) {
  final buf = StringBuffer();
  for (final n in names) {
    if (n.isEmpty || n.endsWith('/') || n.endsWith(r'\')) continue;
    // "docs/Q3 report.pdf" → "docs Q3 report.pdf": folder names are words too.
    buf.writeln(n.replaceAll(RegExp(r'[/\\]+'), ' '));
  }
  return buf.toString();
}

/// Entry names from the zip's central directory; contents are never decompressed.
List<String> _zipNames(File f) {
  final input = InputFileStream(f.path);
  try {
    final dir = ZipDirectory.read(input);
    return [for (final h in dir.fileHeaders.take(_maxArchiveEntries)) h.filename];
  } finally {
    input.closeSync();
  }
}

/// Entry names from RAR 4 / RAR 5 block headers. Archives with encrypted headers
/// (names hidden behind a password) give nothing.
List<String> _rarNames(File f) {
  final raf = f.openSync();
  try {
    final len = raf.lengthSync();
    final sig = raf.readSync(8);
    const rar = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07];
    if (sig.length < 7) return const [];
    for (var i = 0; i < rar.length; i++) {
      if (sig[i] != rar[i]) return const [];
    }
    if (sig[6] == 0x00) return _rar4Names(raf, len);
    if (sig[6] == 0x01 && sig.length == 8 && sig[7] == 0x00) return _rar5Names(raf, len);
    return const [];
  } finally {
    raf.closeSync();
  }
}

int _le(List<int> b, int at, int n) {
  var v = 0;
  for (var i = n - 1; i >= 0; i--) {
    v = v * 256 + b[at + i];
  }
  return v;
}

List<String> _rar4Names(RandomAccessFile raf, int len) {
  final names = <String>[];
  var pos = 7;
  while (pos + 7 <= len && names.length < _maxArchiveEntries) {
    raf.setPositionSync(pos);
    final base = raf.readSync(7);
    if (base.length < 7) break;
    final type = base[2];
    final flags = _le(base, 3, 2);
    final headSize = _le(base, 5, 2);
    if (headSize < 7) break;
    var next = pos + headSize;
    if (type == 0x73 && flags & 0x0080 != 0) break; // encrypted headers
    if (type == 0x7B) break; // end of archive
    if (type == 0x74) {
      raf.setPositionSync(pos);
      final h = raf.readSync(headSize);
      if (h.length < 32) break;
      var packSize = _le(h, 7, 4);
      final nameSize = _le(h, 26, 2);
      var at = 32;
      if (flags & 0x0100 != 0) {
        packSize += _le(h, 32, 4) * 0x100000000;
        at += 8;
      }
      if (at + nameSize > h.length) break;
      var raw = h.sublist(at, at + nameSize);
      if (flags & 0x0200 != 0) {
        final z = raw.indexOf(0);
        if (z >= 0) raw = raw.sublist(0, z); // plain name; the packed Unicode copy follows
      }
      names.add(utf8.decode(raw, allowMalformed: true));
      next += packSize;
    } else if (flags & 0x8000 != 0) {
      raf.setPositionSync(pos + 7);
      final add = raf.readSync(4);
      if (add.length < 4) break;
      next += _le(add, 0, 4);
    }
    if (next <= pos) break;
    pos = next;
  }
  return names;
}

List<String> _rar5Names(RandomAccessFile raf, int len) {
  final names = <String>[];
  var pos = 8;
  while (pos + 7 <= len && names.length < _maxArchiveEntries) {
    raf.setPositionSync(pos + 4); // skip CRC32
    final pre = raf.readSync(3);
    var i = 0;
    int vint(List<int> b) {
      var v = 0, shift = 0;
      while (i < b.length) {
        final c = b[i++];
        v += (c & 0x7F) << shift;
        if (c & 0x80 == 0) return v;
        shift += 7;
        if (shift > 56) break;
      }
      throw const FormatException('bad RAR5 header');
    }

    final headSize = vint(pre);
    if (headSize <= 0 || headSize > (2 << 20)) break;
    final start = pos + 4 + i; // header data begins after its size field
    raf.setPositionSync(start);
    final h = raf.readSync(headSize);
    if (h.length < headSize) break;
    i = 0;
    final type = vint(h);
    final flags = vint(h);
    if (flags & 1 != 0) vint(h); // extra area size
    final dataSize = flags & 2 != 0 ? vint(h) : 0;
    if (type == 4 || type == 5) break; // encrypted headers / end of archive
    if (type == 2) {
      final fileFlags = vint(h);
      vint(h); // unpacked size
      vint(h); // attributes
      if (fileFlags & 2 != 0) i += 4; // mtime
      if (fileFlags & 4 != 0) i += 4; // CRC32
      vint(h); // compression
      vint(h); // host OS
      final nameLen = vint(h);
      if (i + nameLen > h.length) break;
      if (fileFlags & 1 == 0) names.add(utf8.decode(h.sublist(i, i + nameLen), allowMalformed: true));
    }
    final next = start + headSize + dataSize;
    if (next <= pos) break;
    pos = next;
  }
  return names;
}

// ---------------------------------------------------------------- RTF
final _rtfHex = RegExp(r"\\'([0-9a-fA-F]{2})");
final _rtfGroupSkip = RegExp(r'\{\\\*[^{}]*\}');
final _rtfControl = RegExp(r'\\[a-zA-Z]+-?\d* ?');
String _rtf(File f) {
  var s = _plain(f);
  s = s.replaceAll(_rtfGroupSkip, ' ');
  s = s.replaceAllMapped(_rtfHex, (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)));
  s = s.replaceAll(RegExp(r'\\par\b'), '\n').replaceAll(_rtfControl, '').replaceAll(RegExp(r'[{}]'), '');
  return s;
}

// ---------------------------------------------------------------- Legacy binary (.doc/.xls/.ppt)
/// Pulls readable ASCII and UTF‑16LE runs out of legacy Office binaries.
String _binaryStrings(File f) {
  final raf = f.openSync();
  late List<int> b;
  try {
    b = raf.readSync(min(raf.lengthSync(), 8 << 20));
  } finally {
    raf.closeSync();
  }
  bool printable(int c) => (c >= 0x20 && c < 0x7F) || c == 0x0A || c == 0x0D || c == 0x09;
  final out = StringBuffer();
  final ascii = StringBuffer();
  final wide = StringBuffer();
  void flush(StringBuffer run) {
    if (run.length >= 4) out
      ..write(run)
      ..write(' ');
    run.clear();
  }

  for (var i = 0; i < b.length; i++) {
    final c = b[i];
    if (printable(c)) {
      ascii.writeCharCode(c);
    } else {
      flush(ascii);
    }
    if (i.isEven && i + 1 < b.length) {
      if (printable(c) && b[i + 1] == 0) {
        wide.writeCharCode(c);
      } else {
        flush(wide);
      }
    }
    if (out.length > 200000) break;
  }
  flush(ascii);
  flush(wide);
  return out.toString();
}
