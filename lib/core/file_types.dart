/// File-type knowledge shared by the scanner, extractor workers and UI.
/// Pure Dart (no Flutter imports) so it can run inside background isolates.
library;

enum FileKind { pdf, document, spreadsheet, presentation, text, image, video, audio, archive, other }

const textExtensions = <String>{
  'txt', 'md', 'markdown', 'log', 'ini', 'cfg', 'conf', 'yaml', 'yml', 'json', 'xml',
  'html', 'htm', 'csv', 'tsv', 'srt', 'vtt', 'tex', 'sql', 'sh', 'bat', 'ps1', 'dart',
  'swift', 'kt', 'kts', 'java', 'py', 'js', 'ts', 'jsx', 'tsx', 'c', 'cc', 'cpp', 'h',
  'hpp', 'm', 'mm', 'cs', 'go', 'rb', 'php', 'rs', 'css', 'scss', 'gradle', 'plist',
  'properties', 'env', 'eml',
};

/// Pictures read for text and objects (macOS: Apple Vision, Windows: Windows OCR and the
/// bundled classifier). A GIF is read from its first frame. Windows decodes HEIC, WEBP
/// and AVIF only with Microsoft's free image extensions installed; without them the
/// name stays searchable.
const ocrExtensions = <String>{
  'png', 'jpg', 'jpeg', 'jpe', 'jfif', 'webp', 'bmp', 'gif', 'heic', 'heif', 'avif', 'tif', 'tiff',
};

const _documentExt = {'doc', 'docx', 'docm', 'dotx', 'odt', 'rtf', 'pages'};
const _sheetExt = {'xls', 'xlsx', 'xlsm', 'ods', 'csv', 'tsv', 'numbers'};
const _slideExt = {'ppt', 'pptx', 'odp', 'key'};
const _imageExt = {...ocrExtensions, 'svg', 'raw', 'cr2', 'nef', 'ico'};
const _videoExt = {'mp4', 'mov', 'mkv', 'avi', 'wmv', 'm4v', 'webm', '3gp'};
const _audioExt = {'mp3', 'wav', 'm4a', 'aac', 'flac', 'ogg', 'wma', 'opus'};
const _archiveExt = {'zip', 'rar', '7z', 'tar', 'gz', 'tgz', 'bz2', 'xz', 'iso', 'dmg', 'apk', 'ipa'};

const _zipOfficeExt = {'docx', 'docm', 'dotx', 'pptx', 'xlsx', 'xlsm', 'odt', 'ods', 'odp'};
const _legacyBinaryExt = {'doc', 'xls', 'ppt'};
/// Archives whose contents are read: the names of the files inside, and for .zip the
/// text of the supported documents inside too (.rar: names only – no RAR decompressor).
const listedArchiveExtensions = <String>{'zip', 'rar'};
const _contentExt = {
  'pdf', 'rtf', ..._zipOfficeExt, ..._legacyBinaryExt, ...textExtensions, ...listedArchiveExtensions,
};

FileKind kindForExt(String ext) {
  if (ext == 'pdf') return FileKind.pdf;
  if (_sheetExt.contains(ext)) return FileKind.spreadsheet;
  if (_documentExt.contains(ext)) return FileKind.document;
  if (_slideExt.contains(ext)) return FileKind.presentation;
  if (textExtensions.contains(ext)) return FileKind.text;
  if (_imageExt.contains(ext)) return FileKind.image;
  if (_videoExt.contains(ext)) return FileKind.video;
  if (_audioExt.contains(ext)) return FileKind.audio;
  if (_archiveExt.contains(ext)) return FileKind.archive;
  return FileKind.other;
}

/// Formats that never contain searchable text (media, archives, fonts, compiled code…).
const _binaryExt = <String>{
  ..._videoExt, ..._audioExt, ..._archiveExt,
  'raw', 'cr2', 'nef', 'ico', 'icns', 'psd', 'ai', 'sketch', 'fig', 'ithmb',
  'ttf', 'otf', 'woff', 'woff2', 'eot',
  'jar', 'class', 'dex', 'so', 'dylib', 'a', 'o', 'obj', 'lib', 'dll', 'exe', 'bin', 'dat',
  'wasm', 'pyc', 'db', 'sqlite', 'sqlite3', 'realm', 'xcuserstate', 'car', 'nib', 'mlmodel',
  'pages', 'numbers', 'key', 'pkg', 'msi', 'deb', 'rpm', 'img', 'vmdk', 'qcow2', 'swp',
  'dill', 'snapshot', 'mp4v', 'ds_store',
};

/// Known document formats are parsed; any other non-binary file is sniffed and read
/// as plain text if it looks like text (.arb, .xcconfig, .gn, Makefile, …).
bool hasExtractableText(String ext) =>
    _contentExt.contains(ext) || (!_binaryExt.contains(ext) && !ocrExtensions.contains(ext));
bool isOcrCandidate(String ext) => ocrExtensions.contains(ext);

/// Videos whose content (on-screen text, speech, subtitle files) can be read.
bool isVideoCandidate(String ext) => _videoExt.contains(ext);

/// Videos larger than this are found by name only – never opened or analysed.
/// Reading a big video takes minutes of heavy work and made slower PCs freeze.
const int kMaxVideoBytes = 50 << 20; // 50 MB

/// A video small enough to read inside (see [kMaxVideoBytes]).
bool isReadableVideo(String ext, int size) => isVideoCandidate(ext) && size <= kMaxVideoBytes;

/// Subtitle files that sit next to a video ("talk.mp4" + "talk.srt" / "talk.en.vtt").
const subtitleExtensions = <String>{'srt', 'vtt'};

/// Relative CPU cost per byte of extracting text. Feeds the indexer's speed model.
double extractionCostFactor(String ext) {
  if (ext == 'pdf') return 6;
  if (ext == 'rar') return 0.01; // headers only
  if (ext == 'zip') return 2; // the documents inside are unpacked and read
  if (_zipOfficeExt.contains(ext)) return 3;
  if (_legacyBinaryExt.contains(ext)) return 2;
  return 1;
}

/// Hard size caps: files above these are indexed by name only.
int maxExtractBytes(String ext) {
  if (ext == 'pdf') return 80 << 20;
  if (listedArchiveExtensions.contains(ext)) return 1 << 40; // only the file list is read
  if (_zipOfficeExt.contains(ext)) return 60 << 20;
  if (_legacyBinaryExt.contains(ext)) return 20 << 20;
  return 50 << 20; // text files: only the first 1 MB is read anyway
}

/// Largest file the Timer screen's pass reads before Search opens; bigger ones are read
/// in the background right after, smallest first. Reading cost grows with size (pixels
/// to recognise, pages to render), so a handful of huge photos or scans would otherwise
/// hold Search back for minutes – most of all with Windows OCR.
int quickReadBytes(String ext, {bool ocr = false}) {
  if (ext == 'pdf') return ocr ? 3 << 20 : 25 << 20; // scanned PDF: every page is OCR'd
  if (listedArchiveExtensions.contains(ext)) return 1 << 40;
  if (ocr || ocrExtensions.contains(ext)) return 8 << 20;
  if (_zipOfficeExt.contains(ext)) return 20 << 20;
  if (_legacyBinaryExt.contains(ext)) return 10 << 20;
  return 10 << 20;
}

/// What kind of content a file holds, as the app reads it: documents first, images
/// next (text and objects inside them), videos last (in the background).
enum FileCategory {
  documents('Documents', 'document'),
  images('Images', 'image'),
  videos('Videos', 'video');

  const FileCategory(this.label, this.singular);
  final String label;
  final String singular;
}

/// The category whose content is read for [ext]; null for files known by name only.
FileCategory? categoryOf(String ext) {
  if (isVideoCandidate(ext)) return FileCategory.videos;
  if (isOcrCandidate(ext)) return FileCategory.images;
  if (hasExtractableText(ext)) return FileCategory.documents;
  return null;
}

// ------------------------------------------------------------------ file types (extensions)

/// How a file type is named on screen: ".pdf", or "No extension" (Makefile, LICENSE…).
String typeLabel(String ext) => ext.isEmpty ? 'No extension' : '.$ext';

/// Everyday documents first (PDF, Word, Excel, PowerPoint, plain notes), then pictures,
/// then code and other text, then anything else. The analysis reads one file type at a
/// time in this order, so the types people search most are ready first.
int typeTier(String ext) {
  switch (kindForExt(ext)) {
    case FileKind.pdf:
    case FileKind.document:
    case FileKind.spreadsheet:
    case FileKind.presentation:
      return 0;
    case FileKind.image:
      return 1;
    case FileKind.text:
      return const {'txt', 'md', 'markdown', 'eml', 'html', 'htm', 'json', 'xml'}.contains(ext) ? 0 : 2;
    case FileKind.video:
      return 4;
    default:
      return 3;
  }
}

/// File types analysed first, in this order, in parallel; then [nextPriorityExtensions];
/// every other type follows once those are done too, and [lastExtensions] (and videos)
/// after everything else (see [typeOrder]). PDFs are not among them: they have a queue and
/// readers of their own that run alongside from the start ([isBackgroundPdf]).
const priorityExtensions = <String>[
  'docx', 'xlsx', 'pptx', 'csv', 'txt', 'html', 'rar', 'json', 'xml',
];

/// Lowest priority, with videos: analysed once every other type is done. A .zip is
/// unpacked and every document inside it read – one can take tens of seconds (a 120 MB
/// zip of spreadsheets: 23 s).
const lastExtensions = <String>{'zip'};

/// One of [lastExtensions]: analysed after every other type.
bool isLastType(String ext) => lastExtensions.contains(ext);

/// PDFs are read for their text only: no OCR, no page rendered to an image, nothing in
/// their pictures looked at. A PDF without a text layer (a scan) is marked "No
/// extractable text" and found by its name. Set to true to OCR scanned pages again.
const bool kPdfOcr = false;

/// PDFs are analysed in a queue of their own, from the start and alongside everything
/// else – never holding up the priority types or the others.
bool isBackgroundPdf(String ext) => ext == 'pdf';
/// Analysed right after the [priorityExtensions] are done, before any other type.
const nextPriorityExtensions = <String>['png', 'jpg', 'jpeg'];
final _nextRank = {for (var i = 0; i < nextPriorityExtensions.length; i++) nextPriorityExtensions[i]: i};

/// One of [nextPriorityExtensions]: analysed after the priority types, before the rest.
bool isNextPriorityType(String ext) => _nextRank.containsKey(ext);

final _priorityRank = {for (var i = 0; i < priorityExtensions.length; i++) priorityExtensions[i]: i};

/// One of the [priorityExtensions]: analysed before any other type except PDF.
bool isPriorityType(String ext) => _priorityRank.containsKey(ext);

/// Position of [ext] in the analysis order: [priorityExtensions] first, in their listed
/// order, then PDF (read alongside from the start), then [nextPriorityExtensions], then
/// the rest by [typeTier]; [lastExtensions] with videos, last.
int typeOrder(String ext) {
  final n = priorityExtensions.length;
  final r = _priorityRank[ext];
  if (r != null) return r;
  if (isBackgroundPdf(ext)) return n;
  final x = _nextRank[ext];
  if (x != null) return n + 1 + x;
  final rest = n + 1 + nextPriorityExtensions.length;
  if (isLastType(ext)) return rest + typeTier('mp4'); // the videos' place
  return rest + typeTier(ext);
}

/// [files] grouped by extension, one type after another: types in [typeOrder], and
/// within the same place the type that is quickest to read in full ([cost] summed) first – so the
/// first type is ready to search as soon as possible. Within a type, [files] keep their
/// order. Returns the type order too.
(List<T>, List<String>) groupByType<T>(List<T> files, String Function(T) extOf, double Function(T) cost) {
  final total = <String, double>{};
  for (final f in files) {
    final e = extOf(f);
    total[e] = (total[e] ?? 0) + cost(f);
  }
  final order = total.keys.toList()
    ..sort((a, b) {
      final t = typeOrder(a).compareTo(typeOrder(b));
      if (t != 0) return t;
      final c = total[a]!.compareTo(total[b]!);
      return c != 0 ? c : a.compareTo(b);
    });
  final rank = {for (var i = 0; i < order.length; i++) order[i]: i};
  final byType = List.generate(order.length, (_) => <T>[]);
  for (final f in files) {
    byType[rank[extOf(f)]!].add(f);
  }
  return ([for (final g in byType) ...g], order);
}
