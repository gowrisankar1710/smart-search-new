import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/file_types.dart';
import '../core/indexed_file.dart';
import '../core/text_tools.dart';
import 'analysis_log.dart';
import 'extract_worker.dart';
import 'file_scan.dart';
import 'index_store.dart';
import 'locations.dart';
import 'ocr_service.dart';
import 'search_engine.dart';
import 'user_activity.dart';
import 'video_service.dart';

enum IndexPhase { preparing, scanning, analysing, done }

/// How far one folder or drive has got. Files are counted under the most specific root
/// that holds them: Desktop's files under Desktop, not again under Home or drive C:.
class RootProgress {
  const RootProgress({
    required this.path,
    required this.label,
    required this.drive,
    required this.files,
    required this.analysed,
    required this.background,
  });
  final String path;
  final String label;

  /// A whole drive (D:, an external disk) rather than a folder.
  final bool drive;

  /// Files found in it so far (exact).
  final int files;

  /// Files fully analysed: contents read, or nothing inside to read.
  final int analysed;

  /// Images and videos left for the background reading after this run.
  final int background;

  /// Files this run handles: everything found except what the background reads.
  int get total => max(0, files - background);

  double get fraction => total == 0 ? 1 : (analysed / total).clamp(0.0, 1.0);
}

/// How far one file type (extension: .pdf, .docx…) has got, across every folder and
/// drive. Only files with something inside to read are counted.
class TypeProgress {
  const TypeProgress({
    required this.ext,
    required this.files,
    required this.analysed,
    required this.background,
    this.estimate,
    this.timeLeft,
    this.perFile,
  });

  /// Lower case, no dot; empty for files without an extension.
  final String ext;

  /// Files of this type found so far (exact).
  final int files;

  /// Files fully analysed: contents read, or found to hold nothing readable.
  final int analysed;

  final int analysedWithVideo = 0;
  double get fractionWithVideo => total == 0 ? 1 : (analysedWithVideo / total).clamp(0.0, 1.0);

  /// Files left for the background reading after this run (videos).
  final int background;

  /// Files this run handles.
  int get total => max(0, files - background);

  double get fraction => total == 0 ? 1 : (analysed / total).clamp(0.0, 1.0);

  /// Every file of this type this run handles is analysed (and there was at least one).
  bool get ready => total > 0 && analysed >= total;

  /// Total time to analyse this type in this run: measured once [ready], otherwise time
  /// spent so far plus the time left, predicted from how fast this type (or, before
  /// enough of it is read, the others) has actually been read – weighted by file size,
  /// format cost and whether pages need OCR. Null when this run reads none of it.
  final Duration? estimate;

  /// Predicted time until every file of this type is analysed; null when done or not
  /// yet predictable.
  final Duration? timeLeft;

  /// Average reading time of one file of this type so far – what makes a type slow.
  final Duration? perFile;

  /// [estimate] is the measured time, not a prediction.
  bool get estimateFinal => ready && estimate != null;
}

/// The three queues of an analysis, each tracked on its own.
enum AnalysisQueue {
  priority('Priority types', '9 types: .docx .xlsx .pptx .csv .txt .html .rar .json .xml'),
  pdf('PDF documents', 'Highest priority: own readers, from the start'),
  other('Other types', 'After the priority types');

  const AnalysisQueue(this.label, this.detail);
  final String label;
  final String detail;

  static AnalysisQueue of(String ext) => isBackgroundPdf(ext)
      ? AnalysisQueue.pdf
      : isPriorityType(ext)
          ? AnalysisQueue.priority
          : AnalysisQueue.other;
}

/// How far one queue has got: its files, speed and time left.
class QueueProgress {
  const QueueProgress({
    required this.queue,
    required this.files,
    required this.analysed,
    this.filesPerSecond = 0,
    this.timeLeft,
    this.took,
  });
  final AnalysisQueue queue;

  /// Files of this queue's types this run handles, and how many are analysed.
  final int files;
  final int analysed;

  /// Files read per second since this queue started.
  final double filesPerSecond;

  /// Predicted time until the queue is done; null when done or not yet predictable.
  final Duration? timeLeft;

  /// How long the queue took, once done.
  final Duration? took;

  double get fraction => files == 0 ? 1 : (analysed / files).clamp(0.0, 1.0);
  bool get done => files > 0 && analysed >= files;
}

/// What the PDF queue found and did, PDF by PDF.
class PdfProgress {
  const PdfProgress({
    this.cached = 0,
    this.textBased = 0,
    this.mixed = 0,
    this.scanned = 0,
    this.ocrPages = 0,
    this.large = 0,
    this.locked = 0,
    this.failed = 0,
    this.bytesRead = 0,
    this.bytesTotal = 0,
    this.mbPerSecond = 0,
  });

  /// Unchanged since an earlier run: their saved text is used, nothing is read again.
  final int cached;

  /// Read this run, by kind: every page has text / some pages are scans / all are.
  final int textBased;
  final int mixed;
  final int scanned;

  /// Scanned pages of mixed PDFs sent to OCR (whole scanned PDFs not counted).
  final int ocrPages;

  /// PDFs this run over [kLargePdfBytes].
  final int large;

  /// Password-protected (name only) and unreadable PDFs.
  final int locked;
  final int failed;

  /// Size of the PDFs read so far, and how fast the PDF queue reads.
  final int bytesRead;
  final double mbPerSecond;

  /// Original size of every PDF this run reads (files are never changed or copied).
  final int bytesTotal;

  int get read => textBased + mixed + scanned;
}

/// A PDF this size or more counts as large.
const kLargePdfBytes = 10 * 1024 * 1024;

/// Pictures per line of step timings in the analysis log.
const _stepLogEvery = 500;

/// Picture (OCR) lanes at work. While PDFs are being analysed, pictures run alongside at
/// normal priority on their usual [lanes] – PDFs have readers of their own, so taking
/// lanes away from pictures only slowed them down. Once every PDF is read, pictures get
/// the highest priority: [boosted] lanes.
int pictureLanes(int lanes, int boosted, {required bool pdfsLeft}) =>
    pdfsLeft ? max(1, lanes) : max(max(1, lanes), boosted);

/// Picture lanes once PDFs are done: two more than usual, leaving two cores free.
/// Measured on 8 cores (600 PNGs): 4 lanes 11.0 s, 6 lanes 10.4 s, 8 lanes 11.5 s.
/// Only for the OS engines (macOS / Windows) – their native side runs that many.
int boostedPictureLanes(int lanes, {int? cores}) {
  if (!(Platform.isMacOS || Platform.isWindows)) return lanes;
  final c = cores ?? Platform.numberOfProcessors;
  return max(lanes, min(lanes + 2, c - 2));
}

class IndexProgress {
  const IndexProgress({
    required this.phase,
    required this.found,
    required this.analysed,
    required this.remaining,
    required this.elapsed,
    this.budget,
    this.filesPerSecond = 0,
    this.mbPerSecond = 0,
    this.workers = 0,
    this.current,
    this.deferred = 0,
    this.video,
    this.videoFraction = 0,
    this.videoNumber = 0,
    this.videoCount = 0,
    this.timeLeft,
    this.videoTimeLeft,
    this.scanned = 0,
    this.roots = const [],
    this.types = const [],
    this.queues = const [],
    this.inProgress = 0,
    this.readersBusy = 0,
    this.readers = 0,
    this.memoryBytes = 0,
    this.memoryPauses = 0,
    this.failed = 0,
    this.skipped = 0,
    this.duplicates = 0,
    this.retried = 0,
    this.pdf = const PdfProgress(),
    this.preparing = false,
    this.prepDone = 0,
    this.prepTotal = 0,
  });

  /// Between the scan and the first file read: the reading order is being set up and
  /// files that share a size are compared ([prepDone] of [prepTotal]) to find copies.
  final bool preparing;
  final int prepDone;
  final int prepTotal;
  final IndexPhase phase;

  /// The PDF queue in detail.
  final PdfProgress pdf;

  /// The priority, PDF and other queues, each with its own progress.
  final List<QueueProgress> queues;

  /// Files being read right now, by every reader together.
  final int inProgress;

  /// Readers (text, OCR, video lanes) at work right now, of [readers] running.
  final int readersBusy;
  final int readers;

  /// Memory the app uses now (all readers included), and how often readers waited for
  /// it to come down (see the indexer's memory limit).
  final int memoryBytes;
  final int memoryPauses;

  /// Share of the readers at work, 0–1.
  double get utilisation => readers == 0 ? 0 : (readersBusy / readers).clamp(0.0, 1.0);

  /// Files that could not be read, even after a second try.
  final int failed;

  /// Files known by name only: password-protected, or over the size limit.
  final int skipped;

  /// Identical copies of a file read once – their text was taken from it.
  final int duplicates;

  /// Files that failed once and were tried again.
  final int retried;
  final int found;
  final int analysed;
  final int remaining;
  final Duration elapsed;
  final Duration? budget;
  final double filesPerSecond;
  final double mbPerSecond;
  final int workers;
  final String? current;

  /// Large files a quick pass left for the background run that follows it.
  final int deferred;

  /// The video being read right now, how far it has got (0–1), and which one of how
  /// many this run reads. Null while no video is being read.
  final String? video;
  final double videoFraction;
  final int videoNumber;
  final int videoCount;

  /// About how long until every file except videos is read, from how fast files were
  /// read over the last half minute. Null until there's enough to go on.
  final Duration? timeLeft;

  /// About how long until the video being read now is done. Null early on.
  final Duration? videoTimeLeft;

  /// Files the disk walk of this run has found so far (exact, not an estimate).
  final int scanned;

  /// Per folder / drive progress, in the order the roots were given.
  final List<RootProgress> roots;

  /// Per file type progress: types with nothing left to read first, then the rest in
  /// the order they are read (one type after another).
  final List<TypeProgress> types;

  /// File types whose every file this run handles is analysed.
  int get typesReady => types.where((t) => t.ready).length;

  /// Files analysed so far across every root (exact).
  int get rootsAnalysed => roots.fold(0, (a, r) => a + r.analysed);

  /// Share of every root's files analysed, 0–1.
  double get rootsFraction {
    final total = roots.fold(0, (a, r) => a + r.total);
    return total == 0 ? 1 : (rootsAnalysed / total).clamp(0.0, 1.0);
  }

  /// Share of this run's files read so far, 0–1.
  double get fraction {
    final total = analysed + remaining;
    return total == 0 ? 1 : (analysed / total).clamp(0.0, 1.0);
  }
}

class IndexSummary {
  const IndexSummary({
    required this.found,
    required this.analysed,
    required this.remaining,
    required this.elapsed,
    required this.filesPerSecond,
    required this.hitTimeLimit,
    this.deferred = 0,
    this.scanComplete = true,
  });
  final int found;
  final int analysed;
  final int remaining;
  final Duration elapsed;
  final double filesPerSecond;
  final bool hitTimeLimit;

  /// Large files left for the background run (quick passes only).
  final int deferred;

  /// False when the time limit cut the disk walk short: a full scan should follow.
  final bool scanComplete;
}

/// Time-budgeted indexing pipeline.
///
///  1. Discovery (≤ 35 % of the budget, background isolate, breadth-first):
///     every file becomes searchable by name immediately.
///  2. Content reading until the deadline, in priority order (recent & cheap first):
///     • N extractor isolates read PDF / Office / text files in adaptive batches
///     • an OCR lane reads text inside images in parallel
///  3. A speed model (cost-weighted bytes/second, measured live) skips files that
///     can't finish before the deadline – they stay queued for background analysis.
///  4. At the deadline a timer kills every worker: the limit is hard, not best-effort.
///  5. Videos (on-screen text, speech, subtitles) take minutes each, so they are read only
///     in unbudgeted background runs, one at a time, recent & small first.
///  6. A quick pass (the Timer screen) reads only files up to [quickReadBytes]; bigger
///     ones stay queued and the background run after it reads them, smallest first.
/// How far back the reading pace is measured for the time left.
const _rateWindow = Duration(seconds: 30);

/// Predicted work handed to a reader at once: small enough that the last big files
/// are spread over every reader, big enough that tiny files are not sent one by one.
const _batchSeconds = 0.3;

/// Readers pause before taking more files while the app uses more memory than this
/// (at least one keeps going): no overload from too many big files at once.
const _memSoftLimitBytes = 2560 << 20; // 2.5 GB

/// A type whose files take longer than this each, as measured, is handed out one file
/// at a time (like PDFs): a batch of slow files would keep one reader busy alone.
const _slowFileSecs = 0.05;

/// How far one file type has got, for its time estimate (see [TypeProgress.estimate]).
class _TypeStats {
  int startMs = -1, endMs = -1; // analysis clock: first file taken, last file done
  double workSecs = 0; // reading time of the files read so far (one reader's time)
  double doneUnits = 0; // their cost: size × format factor (see [extractionCostFactor])
  int doneFiles = 0;
  double unitsLeft = 0; // cost of the files still queued for the text readers
  int ocrLeft = 0; // files still queued for OCR (pictures, scanned PDFs)
  double ocrSecs = 0;
  int ocrDone = 0;
  final fit = _TimeFit(); // reading time against cost, for the files still queued
}

/// Reading time against file cost, fitted on a log–log scale: big files take longer,
/// but rarely in proportion to their size (a dense 200 KB PDF can take longer than a
/// 4 MB one). Predicts one file's reading time in seconds.
class _TimeFit {
  int n = 0;
  double sx = 0, sy = 0, sxx = 0, sxy = 0, syy = 0;

  void add(double cost, double secs) {
    final x = log(cost), y = log(max(secs, 1e-4));
    n++;
    sx += x;
    sy += y;
    sxx += x * x;
    sxy += x * y;
    syy += y * y;
  }

  double predict(double cost) {
    final mx = sx / n, my = sy / n;
    final vx = sxx / n - mx * mx;
    // Slope from the data, kept sensible. Files are read smallest first, so the fit
    // sees only the small end; fitted there alone the slope came out flat and the big
    // files left at the end were under-predicted by half. Measured over whole runs of
    // PDFs: 70× the size took about 35× the time (slope ≈ 0.85).
    final b = vx < 0.05 ? 0.8 : ((sxy / n - mx * my) / vx).clamp(0.6, 1.2);
    final a = my - b * mx;
    // Residual spread: the mean of a log-normal time is above its median.
    final resid = max(0.0, syy / n - my * my - b * b * vx);
    return exp(a + b * log(cost) + min(resid, 2.0) / 2);
  }
}

/// Password-protected documents: nothing but the password opens them.
bool _isLocked(String error) {
  final e = error.toLowerCase();
  return e.contains('encrypted') || e.contains('password');
}

/// Fingerprint of a file for spotting identical copies: its size plus FNV-1a hashes of
/// its first and last 64 KB. Null when it can't be read.
Future<String?> _fingerprint(String path, int size) async {
  RandomAccessFile? raf;
  try {
    raf = await File(path).open();
    const chunk = 64 * 1024;
    // 8 bytes per step, not 1: the same bytes compared, an eighth of the work.
    int fnv(Uint8List b) {
      var h = 0xcbf29ce484222325;
      final data = ByteData.sublistView(b);
      final words = b.length >> 3;
      for (var i = 0; i < words; i++) {
        h = (h ^ data.getUint64(i << 3, Endian.little)) * 0x100000001b3;
      }
      for (var i = words << 3; i < b.length; i++) {
        h = (h ^ b[i]) * 0x100000001b3;
      }
      return h;
    }

    final head = await raf.read(chunk);
    var tail = Uint8List(0);
    if (size > chunk) {
      await raf.setPosition(max(chunk, size - chunk));
      tail = await raf.read(chunk);
    }
    return '$size:${fnv(head).toRadixString(16)}:${fnv(tail).toRadixString(16)}';
  } catch (_) {
    return null;
  } finally {
    await raf?.close();
  }
}

String _mb(int bytes) => '${(bytes / 1048576).toStringAsFixed(1)} MB';

/// A file name as copies share it: lower case, without its extension and without the
/// endings copies get – "Report (1).pdf", "Report - Copy.pdf", "Report copy 2.pdf" and
/// "Report.pdf" all give "report".
String copyName(String name) {
  var n = name.toLowerCase();
  final dot = n.lastIndexOf('.');
  if (dot > 0) n = n.substring(0, dot);
  return n.replaceFirst(_copySuffix, '').trim();
}

final _copySuffix = RegExp(r'(\s*\(\d+\)|\s*-\s*copy(\s*\(\d+\))?|\s+copy(\s+\d+)?)+$');

class Indexer {
  Indexer(this.store, this.engine, this.ocr, {VideoAnalyzer? video})
      : video = video ?? SubtitleVideoAnalyzer();

  final IndexStore store;
  final SearchEngine engine;
  final OcrEngine ocr;
  final VideoAnalyzer video;

  bool _running = false;

  /// Set while a run accepts files that appear mid-run (see [enqueue]).
  bool Function(IndexedFile f)? _enqueue;
  bool _willAnalyse = false;
  bool _cancelled = false;
  final List<ExtractWorker> _workers = [];
  FileScan? _scan;
  Completer<void>? _done;

  bool get isRunning => _running;

  /// Hands a new or changed file (already in the store, status pending) to the run in
  /// progress, so it's read now instead of after the run. Returns false when no run will
  /// read it – the caller should start one.
  bool enqueue(IndexedFile f) {
    if (!_running || _cancelled) return false;
    final live = _enqueue;
    if (live != null) return live(f);
    return _willAnalyse; // still discovering: the content queues are built from the store next
  }

  Future<void> cancel() async {
    if (!_running) return;
    _cancelled = true;
    _stopAll();
    await _done?.future;
  }

  void _stopAll() {
    _scan?.stop();
    video.cancel();
    for (final w in List.of(_workers)) {
      w.kill();
    }
    _pdfReader?.kill();
    _pdfReader = null;
  }

  /// The one PDFium reader all PDFs go to (see [ExtractWorker.spawn]).
  ExtractWorker? _pdfReader;

  Future<IndexSummary> run({
    required List<ScanRoot> roots,
    required List<String> skipPaths,
    required void Function(IndexProgress) onProgress,
    Duration? budget,
    bool scan = true,
    bool analyze = true,
    bool videos = true,
    bool images = true,
    bool quick = false,
    int? maxWorkers,
    int? ocrReaders,
    int? ocrBoostReaders,
  }) async {
    if (_running) throw StateError('Indexer already running');
    _running = true;
    _cancelled = false;
    _willAnalyse = analyze;
    _done = Completer<void>();

    final sw = Stopwatch()..start();
    final deadline = budget == null
        ? null
        : DateTime.now().add(budget - const Duration(milliseconds: 400));
    bool timeUp() =>
        _cancelled || (deadline != null && !DateTime.now().isBefore(deadline));
    Duration remainingTime() => deadline == null
        ? const Duration(days: 1)
        : deadline.difference(DateTime.now());
    final killTimer =
        deadline == null ? null : Timer(remainingTime(), _stopAll);
    // Background runs save often, so quitting mid-way never means reading files again.
    var unsaved = false;
    final saveTimer = deadline == null
        // Every minute: a crash or a forced close loses at most a minute of reading.
        ? Timer.periodic(const Duration(minutes: 1), (_) {
            if (!unsaved) return;
            unsaved = false;
            store.save();
          })
        : null;

    final isMobile = Platform.isAndroid || Platform.isIOS;
    // All cores but two (at most 8): two stay free so the computer stays usable – all
    // but one core froze slower PCs. Measured on 8 cores: 6 readers read 300 PDFs in
    // 17.5 s, 4 in 23 s, 7 no faster than 6 (PDF reading then saturates the CPU).
    final nWorkers = maxWorkers ??
        (isMobile ? 2 : max(Platform.numberOfProcessors ~/ 2, Platform.numberOfProcessors - 2).clamp(1, 8));

    var phase = IndexPhase.preparing;
    var found = store.files.length;
    var analysed = 0;
    var bytesDone = 0;
    var pending = store.files.values.where((f) => f.isPending).length;
    var activeWorkers = 0; // text readers alive
    var ocrRunning = 0; // OCR lanes alive
    var videoLanes = 0; // video lanes alive
    var busy = 0; // lanes reading a file right now – for the readers' utilisation
    String? current;
    String? videoPath;
    var videoFraction = 0.0;
    var videoNumber = 0;
    var videoCount = 0;
    final videoClock = Stopwatch();
    var videosDone = 0;
    var videosLeft = 0;
    // (ms since reading started, files read) over the last [_rateWindow]: the time left
    // follows the current pace – small text files go fast, pictures and big PDFs slower.
    final paceSamples = <(int, int)>[];
    double? etaSecs;
    // Quick pass: files too big to hold Search back for. They stay pending for later.
    final deferred = <IndexedFile>{};
    bool tooBig(IndexedFile f, {bool ocr = false}) =>
        quick && f.size > quickReadBytes(f.ext, ocr: ocr);
    final analysisClock = Stopwatch();
    var lastEmit = DateTime(2000);
    var scanComplete = true;
    var scanned = 0;
    // Videos are read only by runs without a time limit.
    final readVideos = videos && budget == null;

    // ---- per folder / drive progress. A file belongs to the most specific root that
    // holds it (Desktop, not Home or drive C:), so no file is counted twice.
    final foldCase = Platform.isWindows || Platform.isMacOS;
    String rootKey(String s) => foldCase ? s.toLowerCase() : s;
    final rootKeys = [for (final r in roots) rootKey(p.normalize(r.path))];
    final byDepth = List.generate(roots.length, (i) => i)
      ..sort((a, b) => rootKeys[b].length.compareTo(rootKeys[a].length));
    int ownerOf(String path) {
      final k = rootKey(path);
      for (final i in byDepth) {
        final r = rootKeys[i];
        if (k.length > r.length &&
            k.startsWith(r) &&
            (r.endsWith(p.separator) || k[r.length] == p.separator)) {
          return i;
        }
      }
      return -1;
    }

    final rFiles = List.filled(roots.length, 0);
    final rDone = List.filled(roots.length, 0);
    final rBackground = List.filled(roots.length, 0);
    // The same per file type (extension), for files with something inside to read.
    final tFiles = <String, int>{};
    final tDone = <String, int>{};
    final tBackground = <String, int>{};
    void bump(Map<String, int> m, String ext, [int n = 1]) =>
        m[ext] = (m[ext] ?? 0) + n;
    // Position of each type in the reading order, once the queues are built.
    final typeRank = <String, int>{};
    // When each type was first found: while scanning, new types are added at the end and
    // the others keep their place.
    final typeSeen = <String, int>{};
    bool leftForBackground(IndexedFile f) =>
        deferred.contains(f) ||
        (!images && f.needsOcr) ||
        (!readVideos && f.needsVideo);
    void countFile(int i, IndexedFile f) {
      rFiles[i]++;
      final typed = f.status != IndexStatus.nameOnly;
      if (typed) {
        bump(tFiles, f.ext);
        typeSeen.putIfAbsent(f.ext, () => typeSeen.length);
      }
      if (!f.isPending) {
        rDone[i]++;
        if (typed) bump(tDone, f.ext);
      } else if (leftForBackground(f)) {
        rBackground[i]++;
        bump(tBackground, f.ext);
      }
    }

    /// Counts every root again from the store: after the disk walk, and whenever
    /// statuses changed in bulk.
    void recountRoots() {
      if (roots.isEmpty) return;
      rFiles.fillRange(0, roots.length, 0);
      rDone.fillRange(0, roots.length, 0);
      rBackground.fillRange(0, roots.length, 0);
      tFiles.clear();
      tDone.clear();
      tBackground.clear();
      for (final f in store.files.values) {
        final i = ownerOf(f.path);
        if (i >= 0) countFile(i, f);
      }
    }

    /// [f] is finished (read, failed or nothing inside to read).
    void doneWith(IndexedFile f, [int n = 1]) {
      final i = ownerOf(f.path);
      if (i < 0) return;
      rDone[i] += n;
      bump(tDone, f.ext, n);
    }

    var rootsStale = false;
    var lastRecount = DateTime(2000);

    // ---- live performance figures
    var inProgress = 0, failedCount = 0, skippedCount = 0, duplicateCount = 0, retriedCount = 0;
    var pdfCached = 0, pdfText = 0, pdfMixed = 0, pdfScanned = 0, pdfOcrPages = 0, pdfLarge = 0;
    var pdfLocked = 0, pdfFailed = 0, pdfBytes = 0, pdfBytesTotal = 0;
    var preparing = false, prepDone = 0, prepTotal = 0;
    var memoryPauses = 0;
    final typeStats = <String, _TypeStats>{};
    _TypeStats statsOf(String ext) => typeStats[ext] ??= _TypeStats();
    // Readers that mainly read PDFs, and the rest (set once the queues are known).
    var pdfLaneCount = 0;
    int lanesFor(String ext) => max(1, isBackgroundPdf(ext) ? pdfLaneCount : nWorkers - pdfLaneCount);
    final globalFit = _TimeFit(); // every type: for types with too few files read yet
    // Predicted reading time (one reader) of the files still queued, per type – summed
    // at most once a second from the queue (see [workLeftNow]).
    Map<String, double> Function()? workLeftNow;
    var workLeft = <String, double>{};
    var workLeftAt = -100000;
    var ocrLaneCount = 1;
    var ocrLanesNow = 1; // picture lanes allowed right now (usual, or boosted once PDFs are done)
    var ocrBoostCount = 1; // picture lanes once PDFs are done (see [pictureLanes])
    // Sums over every type, worked out once per progress update (see [typeSnapshot]):
    // once per type, they made each update cost types² – 13 million steps with 3,600.
    double? secsPerUnitNow;
    (double, int)? ocrNow;
    double globalSecsPerUnit() => secsPerUnitNow ??= () {
          var w = 0.0, u = 0.0;
          for (final t in typeStats.values) {
            w += t.workSecs;
            u += t.doneUnits;
          }
          return u > 0 && w > 0 ? w / u : 1 / (3.0 * 1024 * 1024);
        }();

    double globalOcrSecs(String ext) {
      final (w, n) = ocrNow ??= () {
        var w = 0.0, n = 0;
        for (final t in typeStats.values) {
          w += t.ocrSecs;
          n += t.ocrDone;
        }
        return (w, n);
      }();
      return n >= 2 ? w / n : (ext == 'pdf' ? 8.0 : 1.5);
    }

    /// Average reading time of one file of [ext] so far (text and OCR), or null.
    final typeLeft = <String, Duration>{}; // per type: predicted time left (see estimateFor)
    Duration? avgFor(String ext) {
      final t = typeStats[ext];
      if (t == null || t.doneFiles + t.ocrDone == 0) return null;
      return Duration(microseconds: ((t.workSecs + t.ocrSecs) / (t.doneFiles + t.ocrDone) * 1e6).round());
    }

    Duration? estimateFor(String ext, bool ready) {
      final t = typeStats[ext];
      if (t == null || (t.startMs < 0 && t.unitsLeft <= 0 && t.ocrLeft <= 0)) return null;
      final nowMs = analysisClock.elapsedMilliseconds;
      typeLeft.remove(ext);
      if (ready) {
        if (t.startMs < 0) return null;
        if (t.endMs < 0) t.endMs = nowMs;
        return Duration(milliseconds: t.endMs - t.startMs);
      }
      t.endMs = -1;
      // Too little read yet to predict from: no figure rather than a wild one (fitted
      // on the first handful of tiny files, it was off by 10×).
      if ((globalFit.n < 15 || nowMs < 3000) && t.unitsLeft > 0) return null;
      if (workLeftNow != null && nowMs - workLeftAt >= 1000) {
        workLeft = workLeftNow!();
        workLeftAt = nowMs;
      }
      final textLeft = workLeft[ext] ?? max(0.0, t.unitsLeft) * globalSecsPerUnit();
      final perOcr = t.ocrDone >= 2 ? t.ocrSecs / t.ocrDone : globalOcrSecs(ext);
      final left = textLeft / lanesFor(ext) + max(0, t.ocrLeft) * perOcr / max(1, ocrLanesNow);
      final spent = t.startMs < 0 ? 0 : nowMs - t.startMs;
      typeLeft[ext] = Duration(milliseconds: (left * 1000).round());
      return Duration(milliseconds: spent + (left * 1000).round());
    }

    List<TypeProgress> typeSnapshot() {
      secsPerUnitNow = null;
      ocrNow = null;
      final out = [
        for (final e in tFiles.entries)
          if (e.value > 0)
            TypeProgress(
              ext: e.key,
              files: e.value,
              analysed: min(e.value, tDone[e.key] ?? 0),
              background: tBackground[e.key] ?? 0,
              estimate: estimateFor(
                  e.key, max(0, e.value - (tBackground[e.key] ?? 0)) > 0 && (tDone[e.key] ?? 0) >= e.value - (tBackground[e.key] ?? 0)),
              timeLeft: typeLeft[e.key],
              perFile: avgFor(e.key),
            ),
      ];
      // Types with nothing to read this run first (in the order they were found), then
      // the rest in reading order. Tiles never swap places as counts grow.
      out.sort((a, b) {
        final ra = typeRank[a.ext], rb = typeRank[b.ext];
        if (ra == null && rb == null)
          return (typeSeen[a.ext] ?? 0).compareTo(typeSeen[b.ext] ?? 0);
        if (ra == null) return -1;
        if (rb == null) return 1;
        // The order types are analysed in: one after another (see [typeOrder]).
        final o = typeOrder(a.ext).compareTo(typeOrder(b.ext));
        return o != 0 ? o : ra.compareTo(rb);
      });
      return out;
    }

    List<QueueProgress> queueSnapshot(List<TypeProgress> types) {
      final nowMs = analysisClock.elapsedMilliseconds;
      return [
        for (final q in AnalysisQueue.values)
          () {
            final mine = types.where((t) => AnalysisQueue.of(t.ext) == q && t.total > 0).toList();
            var files = 0, analysedQ = 0, readNow = 0, start = -1, end = -1;
            var leftMs = 0;
            var predictable = true;
            for (final t in mine) {
              files += t.total;
              analysedQ += min(t.analysed, t.total);
              final st = typeStats[t.ext];
              if (st != null) {
                readNow += st.doneFiles + st.ocrDone;
                if (st.startMs >= 0 && (start < 0 || st.startMs < start)) start = st.startMs;
                if (st.endMs > end) end = st.endMs;
              }
              if (t.ready) continue;
              final l = t.timeLeft ?? (t.analysed == 0 ? t.estimate : null);
              if (l == null) {
                predictable = false;
              } else {
                leftMs += l.inMilliseconds;
              }
            }
            final done = files > 0 && analysedQ >= files;
            final secs = start < 0 ? 0 : ((done && end > start ? end : nowMs) - start) / 1000;
            return QueueProgress(
              queue: q,
              files: files,
              analysed: analysedQ,
              filesPerSecond: secs > 0.3 ? readNow / secs : 0,
              timeLeft: done || !predictable || files == 0 ? null : Duration(milliseconds: leftMs),
              took: done && start >= 0 && end > start ? Duration(milliseconds: end - start) : null,
            );
          }(),
      ];
    }

    List<RootProgress> rootSnapshot() => [
          for (var i = 0; i < roots.length; i++)
            RootProgress(
              path: roots[i].path,
              label: roots[i].label,
              drive: roots[i].wholeDrive,
              files: rFiles[i],
              analysed: rDone[i],
              background: rBackground[i],
            ),
        ];

    void emit({bool force = false}) {
      if (analysed > 0) unsaved = store.dirty = true;
      final now = DateTime.now();
      // Each update covers every file type (thousands on some computers) on the UI
      // thread: while someone types, clicks or scrolls, once a second is enough.
      if (!force && now.difference(lastEmit).inMilliseconds < (UserActivity.active ? 1000 : 120)) return;
      lastEmit = now;
      if (rootsStale && now.difference(lastRecount).inSeconds >= 2) {
        rootsStale = false;
        lastRecount = now;
        recountRoots();
      }
      final secs = analysisClock.elapsedMilliseconds / 1000;
      Duration? timeLeft, videoTimeLeft;
      if (phase == IndexPhase.analysing) {
        final ms = analysisClock.elapsedMilliseconds;
        final done = analysed - videosDone;
        final rest = max(0, pending - videosLeft);
        paceSamples.add((ms, done));
        while (paceSamples.length > 2 &&
            ms - paceSamples.first.$1 > _rateWindow.inMilliseconds) {
          paceSamples.removeAt(0);
        }
        final (t0, n0) = paceSamples.first;
        if (rest == 0) {
          etaSecs = 0;
        } else if (ms >= 4000 && ms - t0 >= 2000 && done > n0) {
          final est = rest / ((done - n0) / ((ms - t0) / 1000));
          // Smoothed, so one slow file doesn't make it jump.
          etaSecs = etaSecs == null ? est : etaSecs! * 0.85 + est * 0.15;
        }
        if (etaSecs != null) timeLeft = Duration(seconds: etaSecs!.round());
        final v = videoClock.elapsedMilliseconds;
        if (videoPath != null && videoFraction > 0.03 && v > 3000) {
          videoTimeLeft = Duration(
              milliseconds: (v * (1 - videoFraction) / videoFraction).round());
        }
      }
      final typesNow = typeSnapshot();
      onProgress(IndexProgress(
        phase: phase,
        found: found,
        analysed: analysed,
        remaining: max(0, pending),
        elapsed: sw.elapsed,
        budget: budget,
        filesPerSecond: secs > 0.3 ? analysed / secs : 0,
        mbPerSecond: secs > 0.3 ? bytesDone / 1048576 / secs : 0,
        workers: activeWorkers,
        current: current,
        deferred: deferred.length,
        video: videoPath,
        videoFraction: videoFraction,
        videoNumber: videoNumber,
        videoCount: videoCount,
        timeLeft: timeLeft,
        videoTimeLeft: videoTimeLeft,
        scanned: scanned,
        roots: rootSnapshot(),
        types: typesNow,
        queues: queueSnapshot(typesNow),
        inProgress: inProgress,
        readersBusy: min(busy, activeWorkers + ocrRunning + videoLanes),
        readers: activeWorkers + ocrRunning + videoLanes,
        memoryBytes: ProcessInfo.currentRss,
        memoryPauses: memoryPauses,
        failed: failedCount,
        skipped: skippedCount,
        duplicates: duplicateCount,
        retried: retriedCount,
        preparing: preparing,
        prepDone: prepDone,
        prepTotal: prepTotal,
        pdf: () {
          final st = typeStats['pdf'];
          final ms = st == null || st.startMs < 0
              ? 0
              : (st.endMs > st.startMs && st.ocrLeft == 0 ? st.endMs : analysisClock.elapsedMilliseconds) - st.startMs;
          return PdfProgress(
            cached: pdfCached,
            textBased: pdfText,
            mixed: pdfMixed,
            scanned: pdfScanned,
            ocrPages: pdfOcrPages,
            large: pdfLarge,
            locked: pdfLocked,
            failed: pdfFailed,
            bytesRead: pdfBytes,
            bytesTotal: pdfBytesTotal,
            mbPerSecond: ms > 300 ? pdfBytes / 1048576 / (ms / 1000) : 0,
          );
        }(),
      ));
    }

    AnalysisLog.watch(true);
    AnalysisLog.step = 'scan';
    try {
      // ------------------------------------------------------------ 1. discovery
      if (scan) {
        phase = IndexPhase.scanning;
        emit(force: true);
        final fs = FileScan();
        _scan = fs;
        final scanTimer = budget == null
            ? null
            : Timer(
                Duration(
                    milliseconds: (budget.inMilliseconds * kScanShare).round()),
                fs.stop);
        final seen = <String>{};
        await for (final batch
            in fs.start([for (final r in roots) r.path], skipPaths)) {
          for (var i = 0; i + 2 < batch.length; i += 3) {
            final path = batch[i] as String;
            final size = batch[i + 1] as int;
            final ms = batch[i + 2] as int;
            seen.add(path);
            scanned++;
            final owner = ownerOf(path);
            final old = store.files[path];
            if (old != null && old.size == size && old.modifiedMs == ms) {
              // Indexes saved before archives were read knew .zip / .rar by name only.
              if (old.status == IndexStatus.nameOnly &&
                  listedArchiveExtensions.contains(old.ext) &&
                  !old.isPending) {
                old.status = IndexStatus.pending;
                pending++;
                store.dirty = true;
              }
              if (owner >= 0) countFile(owner, old);
              continue;
            }
            if (old == null) {
              found++;
            } else if (old.isPending) {
              pending--;
            }
            final f = IndexedFile(path: path, size: size, modifiedMs: ms);
            if (hasExtractableText(f.ext) ||
                isOcrCandidate(f.ext) ||
                isReadableVideo(f.ext, f.size)) {
              pending++;
            } else {
              f.status = IndexStatus.nameOnly;
            }
            store.files[path] = f;
            store.dirty = true;
            engine.upsert(f, contentTf: const {});
            if (owner >= 0) countFile(owner, f);
            current = path;
          }
          emit();
          if (timeUp()) break;
        }
        scanTimer?.cancel();
        scanComplete = fs.completed;
        // Forget files that were deleted – only when discovery covered everything.
        if (fs.completed && !_cancelled) {
          final rootPaths = [for (final r in roots) r.path];
          final gone = store.files.keys
              .where((k) =>
                  !seen.contains(k) && rootPaths.any((r) => p.isWithin(r, k)))
              .toList();
          if (gone.isNotEmpty) store.dirty = true;
          for (final k in gone) {
            final f = store.files.remove(k);
            if (f != null && f.isPending) pending--;
            engine.remove(k);
          }
          found = store.files.length;
        }
        _scan = null;
      }

      // ------------------------------------------------------------ 2. content
      if (!timeUp() && analyze) {
        phase = IndexPhase.analysing;
        // Until the first file is read the screen says so ("Preparing results…") rather
        // than standing still: comparing thousands of same-size files takes seconds.
        preparing = true;
        emit(force: true);
        // Every step is logged with its time (see [AnalysisLog]), and the screen gets a
        // turn between steps: done in one go, the steps held the window for seconds on a
        // computer with 400,000 files ("Not Responding").
        final prepClock = Stopwatch()..start();
        var stepAt = 0;
        AnalysisLog.add('analysis: ${store.files.length} files found, scan took ${sw.elapsed.inMilliseconds} ms');
        AnalysisLog.step = 'prepare: reading queue';
        Future<void> nextStep(String next) async {
          AnalysisLog.add('${AnalysisLog.step}: ${prepClock.elapsedMilliseconds - stepAt} ms');
          stepAt = prepClock.elapsedMilliseconds;
          AnalysisLog.step = 'prepare: $next';
          emit();
          await Future<void>.delayed(Duration.zero);
        }

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        const recentMs = 180 * 24 * 3600 * 1000;
        double units(IndexedFile f) =>
            f.size * extractionCostFactor(f.ext) + 20000;

        // Recent files first, then cheapest first. Sorted on a key worked out once per
        // file, not twice in each of the millions of comparisons a big sort makes.
        final List<IndexedFile> textQ;
        {
          final todo = [for (final f in store.files.values) if (f.needsText) f];
          final key = [
            for (final f in todo) (nowMs - f.modifiedMs < recentMs ? 0.0 : 1e15) + units(f),
          ];
          final order = List<int>.generate(todo.length, (i) => i)
            ..sort((a, b) => key[a].compareTo(key[b]));
          textQ = [for (final i in order) todo[i]];
        }
        // Recent files first, then smallest first: the most files readable soonest.
        int bySize(IndexedFile a, IndexedFile b) {
          final ra = nowMs - a.modifiedMs < recentMs ? 0 : 1;
          final rb = nowMs - b.modifiedMs < recentMs ? 0 : 1;
          return ra != rb ? ra - rb : a.size.compareTo(b.size);
        }

        textQ.removeWhere((f) {
          if (!tooBig(f)) return false;
          if (deferred.add(f)) pending--;
          return true;
        });
        // ---- identical files (one document copied to several folders) are read once.
        // Files of the same type, size and name are compared by a fingerprint of their
        // first and last 64 KB. A copy of a file read in an
        // earlier run takes its text at once; copies of a file still queued wait for it.
        await nextStep('finding copies');
        final copiesOf = <IndexedFile, List<IndexedFile>>{};
        void takeCopy(IndexedFile src, IndexedFile c, Map<String, int>? tf) {
          if (c.status != IndexStatus.pending) return;
          c
            ..content = src.content
            ..source = src.source
            ..labels = src.labels
            ..status = src.status;
          if (src.status == IndexStatus.indexed) engine.upsert(c, contentTf: tf);
          if (src.status == IndexStatus.failed) failedCount++;
          duplicateCount++;
          analysed++;
          pending--;
          doneWith(c);
        }

        /// [src] is finished: its identical copies take its text (or its failure).
        void settleCopies(IndexedFile src, Map<String, int>? tf) {
          for (final c in copiesOf.remove(src) ?? const <IndexedFile>[]) {
            takeCopy(src, c, tf);
          }
        }

        final retried = <IndexedFile>{}; // failed once and queued again
        // PDFs with a text layer and some pages without: the pages OCR reads (0-based).
        final ocrPagesOf = <IndexedFile, List<int>>{};

        /// Identical copies in [q] (same type, size and name, and the same bytes): read
        /// one, the others take its result – now if it was read in an earlier run
        /// ([readOk]), or when it is read. Returns the copies, to leave out of [q].
        Future<Set<IndexedFile>> findCopies(List<IndexedFile> q,
            {required bool Function(IndexedFile) worthComparing, required bool Function(IndexedFile) readOk}) async {
          // A copy has the same type, size and name ("report.pdf" in Downloads and in
          // Documents; "report (1).pdf", "report - Copy.pdf"). Requiring the name too
          // keeps the comparing to real copies – type and size alone sent thousands of
          // unrelated files to be opened, which held reading back on big disks – and
          // makes two different files that merely start and end alike never mistaken
          // for one another.
          String copyKey(IndexedFile f) => '${f.ext}|${f.size}|${copyName(f.name)}';
          final sameSize = <String, List<IndexedFile>>{};
          for (final f in q) {
            if (worthComparing(f)) (sameSize[copyKey(f)] ??= []).add(f);
          }
          final readBefore = <String, List<IndexedFile>>{};
          for (final f in store.files.values) {
            if (f.status != IndexStatus.indexed || !readOk(f)) continue;
            final k = copyKey(f);
            if (sameSize.containsKey(k)) (readBefore[k] ??= []).add(f);
          }
          // Fingerprint every file that shares a type and size with another, many at a
          // time: one after another, 20,000 small files took about 3 s.
          final toPrint = <IndexedFile>[
            for (final e in sameSize.entries)
              if (e.value.length + (readBefore[e.key]?.length ?? 0) >= 2) ...[
                ...?readBefore[e.key],
                ...e.value,
              ],
          ];
          final base = prepTotal;
          prepTotal += toPrint.length;
          final prints = <IndexedFile, String?>{};
          const together = 64;
          for (var i = 0; i < toPrint.length && !_cancelled; i += together) {
            final part = toPrint.sublist(i, min(i + together, toPrint.length));
            final fps = await Future.wait([for (final f in part) _fingerprint(f.path, f.size)]);
            for (var j = 0; j < part.length; j++) {
              prints[part[j]] = fps[j];
            }
            prepDone = base + i + part.length;
            emit();
          }
          final copies = <IndexedFile>{};
          for (final e in sameSize.entries) {
            final before = readBefore[e.key] ?? const <IndexedFile>[];
            if (e.value.length + before.length < 2) continue;
            final first = <String, IndexedFile>{};
            for (final f in before) {
              final fp = prints[f];
              if (fp != null) first.putIfAbsent(fp, () => f);
            }
            for (final f in e.value) {
              final fp = prints[f];
              if (fp == null) continue;
              final src = first[fp];
              if (src == null) {
                first[fp] = f;
                continue;
              }
              copies.add(f);
              if (src.status == IndexStatus.indexed) {
                takeCopy(src, f, null);
              } else {
                (copiesOf[src] ??= []).add(f);
              }
            }
          }
          return copies;
        }

        {
          // Only where a copy saves real time: costly types (PDF, Office, zip) or files of
          // 64 KB+. A small text file costs as much to fingerprint as to read, and on a
          // real home folder 63% of all files share a type and size with another – most
          // of them small .json/.plist/.txt – which held reading back for seconds.
          final copies = await findCopies(textQ,
              worthComparing: (f) => f.ext != 'rar' && (extractionCostFactor(f.ext) >= 2 || f.size >= 64 * 1024),
              readOk: (f) => f.source == ContentSource.text && f.content.isNotEmpty);
          textQ.removeWhere(copies.contains);
        }

        await nextStep('ordering by type');
        // One file type after another, so each type is complete – and searchable in full
        // – as early as possible, instead of every type finishing near the end.
        final (textByType, textTypes) = groupByType(textQ, (f) => f.ext, units);
        // PDFs get a queue of their own, read by their own readers from the start.
        final pdfQ = [for (final f in textByType) if (isBackgroundPdf(f.ext)) f];
        // Unchanged PDFs read in an earlier run keep their text: nothing to do for them.
        pdfCached = store.files.values
            .where((f) => isBackgroundPdf(f.ext) && f.status == IndexStatus.indexed)
            .length;
        pdfLarge = pdfQ.where((f) => f.size >= kLargePdfBytes).length;
        pdfBytesTotal = pdfQ.fold(0, (n, f) => n + f.size);
        textQ
          ..clear()
          ..addAll(textByType.where((f) => !isBackgroundPdf(f.ext)));
        void rankTypes(Iterable<String> exts) {
          for (final e in exts) {
            typeRank.putIfAbsent(e, () => typeRank.length);
          }
        }

        rankTypes(textTypes);

        await nextStep('pictures and OCR');
        final ocrOk = await ocr.isAvailable();
        bool ocrSized(IndexedFile f) => f.size <= 30 * 1024 * 1024;
        if (ocrOk && images) {
          // Images skipped earlier because OCR was missing get another chance.
          for (final f in store.files.values) {
            if (f.status == IndexStatus.nameOnly &&
                isOcrCandidate(f.ext) &&
                ocrSized(f)) {
              f.status = IndexStatus.pending;
              pending++;
            }
          }
        }
        _willAnalyse = false;
        final ocrQ = <IndexedFile>[];
        // Documents-only run: images and scanned PDFs stay queued for the background.
        if (!images)
          pending -= store.files.values.where((f) => f.needsOcr).length;
        for (final f in store.files.values.where((f) => images && f.needsOcr)) {
          if (ocrOk && ocrSized(f)) {
            if (tooBig(f, ocr: true)) {
              if (deferred.add(f)) pending--;
            } else {
              ocrQ.add(f);
            }
          } else {
            f.status = IndexStatus.nameOnly;
            skippedCount++;
            pending--;
          }
        }
        // Pictures: copies of every size. Reading one costs 20 ms (macOS) to 200 ms+
        // (Windows OCR) – far more than fingerprinting it, which for a picture under
        // 64 KB reads all of it. On a developer's disk most pictures are copies (build
        // folders, @2x/@3x sets…): 67 % of 8,725 PNGs measured.
        if (ocrQ.isNotEmpty) {
          final copies = await findCopies(ocrQ,
              worthComparing: (f) => isOcrCandidate(f.ext), readOk: (f) => f.source == ContentSource.ocr);
          if (copies.isNotEmpty) ocrQ.removeWhere(copies.contains);
          if (copies.isNotEmpty) AnalysisLog.add('pictures: ${copies.length} identical copies take the result of the one read');
        }
        ocrQ.sort(bySize);
        final (ocrByType, ocrTypes) =
            groupByType(ocrQ, (f) => f.ext, (f) => f.size.toDouble());
        ocrQ
          ..clear()
          ..addAll(ocrByType);
        rankTypes(ocrTypes);
        final pdfOcr = kPdfOcr && ocrOk && ocr.readsPdf; // PDFs: text only (see [kPdfOcr])
        for (final f in textQ) {
          statsOf(f.ext).unitsLeft += units(f);
        }
        for (final f in ocrQ) {
          statsOf(f.ext).ocrLeft++;
        }
        ocrLaneCount = max(1, ocrReaders ?? ocr.parallelism);
        ocrBoostCount = ocrBoostReaders ?? boostedPictureLanes(ocrLaneCount);
        ocrLanesNow = ocrLaneCount;
        if (!readVideos)
          pending -= store.files.values.where((f) => f.needsVideo).length;
        await nextStep('counting');
        recountRoots();

        analysisClock.start();
        emit(force: true);

        // Background runs keep idle lanes alive while any lane is busy, because files
        // added on disk meanwhile are queued into this run (see [enqueue]).
        final live = deadline == null;
        bool keepWaiting() => live && busy > 0 && !_cancelled;

        var oi = 0; // OCR queue position

        // Live speed model, refined after every batch.
        var unitsPerSecPerWorker = 3.0 * 1024 * 1024;
        var batchSize = 6;
        var qi = 0; // text queue position
        var pi = 0; // PDF queue position
        workLeftNow = () {
          final out = <String, double>{};
          for (final f in [...textQ.skip(qi), ...pdfQ.skip(pi)]) {
            if (f.status != IndexStatus.pending) continue;
            final t = typeStats[f.ext];
            final fit = t != null && t.fit.n >= 15 ? t.fit : (globalFit.n >= 15 ? globalFit : null);
            out[f.ext] = (out[f.ext] ?? 0) +
                (fit == null ? units(f) * globalSecsPerUnit() : fit.predict(units(f)));
          }
          return out;
        };

        // ---- two queues: the priority types (then the rest), and PDFs alongside ----
        // Group 0 is the types of [priorityExtensions]; group 1 is
        // [nextPriorityExtensions] (.png .jpg .jpeg); group 2 is every other type but PDF;
        // group 3 is [lastExtensions] (.zip), with videos after all of them. Readers
        // read group 0 together, in priority order and in parallel; no file of a later
        // group – images included – is touched until every file of the one before is
        // analysed. PDFs are in neither: their own queue and readers run from the start,
        // never waiting for the others and never holding them up.
        final inFlight = <String, int>{}; // files being read now, per type
        void flying(String ext, int n) {
          final v = (inFlight[ext] ?? 0) + n;
          inProgress = max(0, inProgress + n);
          if (v <= 0) {
            inFlight.remove(ext);
          } else {
            inFlight[ext] = v;
          }
        }

        String? headType(List<IndexedFile> q, int from, {bool skipPdf = false}) {
          for (var i = from; i < q.length; i++) {
            if (skipPdf && isBackgroundPdf(q[i].ext)) continue;
            if (q[i].status == IndexStatus.pending) return q[i].ext;
          }
          return null;
        }

        int groupOf(String ext) => isBackgroundPdf(ext)
            ? -1
            : isPriorityType(ext)
                ? 0
                : isNextPriorityType(ext)
                    ? 1
                    : (isLastType(ext) ? 3 : 2);

        /// The group being read: 0 while any priority file is queued or being read.
        /// PDFs don't count – they never hold the others up.
        int? currentGroup() {
          int? g;
          for (final e in [headType(textQ, qi), headType(ocrQ, oi, skipPdf: true), ...inFlight.keys]) {
            if (e == null || groupOf(e) < 0) continue;
            if (g == null || groupOf(e) < g) g = groupOf(e);
          }
          return g;
        }

        var textBlocked = false; // the last empty batch waits for the priority types

        /// Files of [ext] go one at a time: measured slow, or a heavy format before any
        /// of it is measured (PDF, Office).
        bool isSlow(String ext) {
          final t = typeStats[ext];
          if (t != null && t.doneFiles >= 5) return t.workSecs / t.doneFiles >= _slowFileSecs;
          return extractionCostFactor(ext) >= 3;
        }

        /// The next files to read: from the PDF queue ([pdf]) or the other one.
        List<IndexedFile> takeBatch({bool pdf = false}) {
          final out = <IndexedFile>[];
          final q = pdf ? pdfQ : textQ;
          int at() => pdf ? pi : qi;
          void next() => pdf ? pi++ : qi++;
          final cur = pdf ? null : currentGroup();
          if (!pdf) textBlocked = false;
          // A batch holds about [_batchSeconds] of predicted work, never just a count:
          // sized by count, one reader took ten big PDFs in a row (20 s) while the
          // others had nothing left to do.
          var batchSecs = 0.0;
          while (at() < q.length && out.length < batchSize) {
            final f = q[at()];
            if (f.status != IndexStatus.pending) {
              next();
              continue;
            }
            if (!pdf && groupOf(f.ext) != cur) {
              // Priority files are still being read (by OCR, say): wait for them. Without
              // an OCR lane left to finish them, carry on rather than wait forever.
              if (out.isEmpty && (ocrRunning > 0 || inFlight.isNotEmpty)) textBlocked = true;
              if (out.isNotEmpty || textBlocked) break;
            }
            final est = units(f) / unitsPerSecPerWorker;
            if (out.isNotEmpty && batchSecs + est > _batchSeconds) break;
            // PDFs and Office files go one at a time: their reading time hardly follows
            // their size (a dense 200 KB PDF can take longer than a 4 MB one), so any
            // batch of them risks one reader finishing a long queue alone. One file per
            // message costs well under a millisecond next to 20 ms+ of reading.
            if (out.isNotEmpty && isSlow(f.ext)) break;
            next();
            if (f.size > maxExtractBytes(f.ext)) {
              f.status = IndexStatus.nameOnly;
              skippedCount++;
              statsOf(f.ext).unitsLeft -= units(f);
              pending--;
              doneWith(f);
              settleCopies(f, null);
              continue;
            }
            if (deadline != null) {
              final estSec = units(f) / unitsPerSecPerWorker;
              if (estSec > remainingTime().inMilliseconds / 1000 * 0.8)
                continue; // defer to background
            }
            out.add(f);
            batchSecs += est;
            if (isSlow(f.ext)) break;
          }
          if (out.isNotEmpty) {
            flying(out.first.ext, out.length);
            for (final f in out) {
              final t = statsOf(f.ext);
              if (t.startMs < 0) t.startMs = analysisClock.elapsedMilliseconds;
            }
          }
          return out;
        }

        /// A reader. [pdfFirst]: one of the PDF readers. Each takes from its own queue
        /// and helps the other only when its own has nothing to give – PDFs never take a
        /// reader the priority types could use, and no reader idles while work is left.
        Future<void> textLane(ExtractWorker w, {bool pdfFirst = false}) async {
          activeWorkers++;
          var took = Duration.zero; // the last batch's reading time, for [UserActivity.rest]
          try {
            while (!timeUp()) {
              await UserActivity.rest(took);
              took = Duration.zero;
              if (UserActivity.active) {
                // Someone is typing or scrolling: no new batch until they pause.
                await UserActivity.idle();
                continue;
              }
              if (busy > 0 && ProcessInfo.currentRss > _memSoftLimitBytes) {
                // Memory is high: let the files being read finish first.
                memoryPauses++;
                await Future<void>.delayed(const Duration(milliseconds: 100));
                continue;
              }
              var batch = takeBatch(pdf: pdfFirst);
              if (batch.isEmpty) batch = takeBatch(pdf: !pdfFirst);
              if (batch.isEmpty) {
                if (textBlocked) {
                  await Future<void>.delayed(const Duration(milliseconds: 40));
                  continue;
                }
                if (!keepWaiting()) return;
                await Future<void>.delayed(const Duration(milliseconds: 250));
                continue;
              }
              busy++;
              final List<ExtractResult> results;
              final runClock = Stopwatch()..start();
              try {
                // PDFs go to the PDFium reader when there is one.
                final reader = isBackgroundPdf(batch.first.ext) ? (_pdfReader ?? w) : w;
                results = await reader.run(ExtractJob(
                  [for (final f in batch) f.path],
                  [for (final f in batch) f.ext],
                  deadline?.millisecondsSinceEpoch ?? 8640000000000000,
                ));
              } catch (_) {
                flying(batch.first.ext, -batch.length);
                rethrow;
              } finally {
                busy--;
                took = runClock.elapsed;
              }
              if (_cancelled && deadline == null) {
                flying(batch.first.ext, -batch.length);
                return;
              }
              final byPath = {for (final f in batch) f.path: f};
              var micros = 0;
              var doneUnits = 0.0;
              // Adding a batch's words to the search index runs on the UI thread: pause
              // every few milliseconds so typing in Search (open while this goes on)
              // stays smooth.
              final slice = Stopwatch()..start();
              for (final r in results) {
                // (1 ms while someone types or scrolls.)
                if (slice.elapsedMilliseconds >= (UserActivity.active ? 1 : 4)) {
                  await Future<void>.delayed(Duration.zero);
                  slice.reset();
                }
                final f = byPath[r.path];
                if (f == null) continue;
                final err = r.error;
                if (err != null && _isLocked(err)) {
                  // Password-protected: no second try or OCR can open it. Its name is
                  // still searchable.
                  f.status = IndexStatus.nameOnly;
                  skippedCount++;
                  if (isBackgroundPdf(f.ext)) pdfLocked++;
                  statsOf(f.ext).unitsLeft -= units(f);
                  doneWith(f);
                  settleCopies(f, null);
                  pending--;
                  continue;
                }
                if (err != null && retried.add(f)) {
                  // One more try straight away (a file still being written, a passing
                  // read error…) – the rest of the analysis carries on meanwhile.
                  retriedCount++;
                  if (isBackgroundPdf(f.ext)) {
                    pdfQ.insert(pi, f);
                  } else {
                    textQ.insert(qi, f);
                  }
                  continue;
                }
                micros += r.micros;
                if (r.micros >= 10000000) {
                  AnalysisLog.add('slow file: text of ${f.path} (${_mb(f.size)}) took '
                      '${(r.micros / 1e6).toStringAsFixed(1)} s${r.ocrPages == null ? '' : ', ${r.ocrPages!.length} pages without text'}');
                }
                doneUnits += units(f);
                final ts = statsOf(f.ext)
                  ..workSecs += r.micros / 1e6
                  ..doneUnits += units(f)
                  ..doneFiles += 1
                  ..unitsLeft -= units(f);
                ts.fit.add(units(f), r.micros / 1e6);
                globalFit.add(units(f), r.micros / 1e6);
                if (r.error != null && !(pdfOcr && f.ext == 'pdf')) {
                  f.status = IndexStatus.failed;
                  failedCount++;
                  if (isBackgroundPdf(f.ext)) pdfFailed++;
                } else if (r.error != null) {
                  f.content =
                      ''; // unreadable PDF text layer – OCR below may still read it
                } else {
                  f
                    ..content = r.text ?? ''
                    ..source = ContentSource.text
                    ..status = IndexStatus.indexed;
                  engine.upsert(f, contentTf: r.termFreq);
                }
                var finished = true;
                // PDFs: OCR only where there is no text layer. A scanned PDF has none at
                // all – every page is read. A PDF with text and a few scanned pages is
                // searchable now by its text, and only those pages are read and added.
                final scanned = f.content.trim().length < 20;
                final blankPages = r.ocrPages;
                final someBlank =
                    !scanned && blankPages != null && blankPages.isNotEmpty && f.status == IndexStatus.indexed;
                if (isBackgroundPdf(f.ext) && f.status != IndexStatus.failed) {
                  pdfBytes += f.size;
                  if (scanned) {
                    pdfScanned++;
                  } else if (someBlank) {
                    pdfMixed++;
                    if (pdfOcr) pdfOcrPages += blankPages.length; // OCR'd only with [kPdfOcr]
                  } else {
                    pdfText++;
                  }
                }
                if (pdfOcr && f.ext == 'pdf' && (scanned || someBlank) && ocrSized(f)) {
                  if (scanned) {
                    f.source = ContentSource.ocr;
                  } else {
                    ocrPagesOf[f] = blankPages!;
                  }
                  f.status = IndexStatus.pending;
                  if (!images || tooBig(f, ocr: true)) {
                    deferred.add(f); // the background run reads its pages
                    final i = ownerOf(f.path);
                    if (i >= 0) {
                      rBackground[i]++;
                      bump(tBackground, f.ext);
                    }
                    for (final c in copiesOf.remove(f) ?? const <IndexedFile>[]) {
                      deferred.add(c); // copies too: read with it later
                      pending--;
                    }
                  } else {
                    // Next in line for OCR: PDFs are only complete once its pages are read.
                    ocrQ.insert(min(oi, ocrQ.length), f);
                    ts.ocrLeft++;
                    pending++;
                  }
                  finished = false; // counted when its pages are read
                }
                if (finished) {
                  doneWith(f);
                  settleCopies(f, r.termFreq);
                }
                analysed++;
                pending--;
                bytesDone += f.size;
                current = f.path;
              }
              // Scanned PDFs handed to OCR above are queued there now: .pdf stays current.
              flying(batch.first.ext, -batch.length);
              if (micros > 0 && results.isNotEmpty) {
                final speed = doneUnits / (micros / 1e6);
                unitsPerSecPerWorker = unitsPerSecPerWorker * 0.6 + speed * 0.4;
                final perFile = micros / results.length;
                batchSize = (350000 / perFile).round().clamp(1, 48);
              }
              emit();
              if (results.length < batch.length)
                return; // deadline reached inside the worker
            }
          } finally {
            activeWorkers--;
          }
        }

        /// OCR could not read [f]. A PDF that has a text layer keeps it – searchable,
        /// only its scanned pages are missing; anything else failed.
        void failOcr(IndexedFile f) {
          if (ocrPagesOf.remove(f) != null) {
            f.status = IndexStatus.indexed;
          } else {
            f.status = IndexStatus.failed;
            failedCount++;
            if (isBackgroundPdf(f.ext)) pdfFailed++;
          }
        }

        // ---- pictures alongside PDFs, then the highest priority ----
        // While PDFs are being analysed, pictures run at the same time on their usual
        // lanes (normal priority). Once every PDF is read, they get the highest priority:
        // more lanes (see [pictureLanes]). Re-checked before every picture, so the share
        // follows what is left. The order of types is unchanged: the priority types,
        // then .png .jpg .jpeg, then the rest; .zip and videos last of all.
        var imgOcrBusy = 0; // OCR lanes reading a picture (not a PDF's pages) now
        var pdfsDoneLogged = false;
        bool pdfsLeft() {
          if (headType(pdfQ, pi) != null) return true;
          for (final e in inFlight.keys) {
            if (isBackgroundPdf(e)) return true;
          }
          // Scanned PDFs waiting for OCR are PDFs too – only with [kPdfOcr]. Without it the
          // picture queue holds no PDF: not scanned (19,000 pictures, checked before each
          // one, made this a hundred million steps).
          if (pdfOcr) {
            for (var i = oi; i < ocrQ.length; i++) {
              final f = ocrQ[i];
              if (isBackgroundPdf(f.ext) && f.status == IndexStatus.pending) return true;
            }
          }
          return false;
        }

        // Time per step of reading a picture, as the native side reports it (Windows):
        // averages go to the analysis log every [_stepLogEvery] pictures.
        final stepMs = <String, int>{};
        var stepPictures = 0;
        void addSteps(Map<String, int>? steps) {
          if (steps == null) return;
          steps.forEach((k, v) => stepMs[k] = (stepMs[k] ?? 0) + v);
          if (++stepPictures < _stepLogEvery) return;
          final avg = [for (final e in stepMs.entries) '${e.key} ${(e.value / stepPictures).toStringAsFixed(0)}'];
          AnalysisLog.add('pictures: ms per picture over the last $stepPictures (per lane, '
              '$ocrLanesNow lanes): ${avg.join(', ')}');
          stepMs.clear();
          stepPictures = 0;
        }

        Future<void> ocrLane() async {
          var took = Duration.zero; // the last picture's reading time, for [UserActivity.rest]
          while (!timeUp()) {
            await UserActivity.rest(took);
            took = Duration.zero;
            if (UserActivity.active) {
              // Someone is typing or scrolling: no new picture until they pause.
              await UserActivity.idle();
              continue;
            }
            if (oi >= ocrQ.length) {
              // Text readers may still hand over scanned PDFs – wait for them.
              if (activeWorkers == 0 && !keepWaiting()) return;
              await Future<void>.delayed(const Duration(milliseconds: 150));
              continue;
            }
            final next = ocrQ[oi];
            if (next.status == IndexStatus.pending &&
                !isBackgroundPdf(next.ext) && // scanned PDFs: the PDF queue, never waits
                groupOf(next.ext) != currentGroup() &&
                (activeWorkers > 0 || inFlight.isNotEmpty)) {
              // Priority files are still being read: images wait until they are done.
              await Future<void>.delayed(const Duration(milliseconds: 60));
              continue;
            }
            final picture = !isBackgroundPdf(next.ext);
            if (next.status == IndexStatus.pending && picture) {
              final withPdfs = pdfsLeft();
              ocrLanesNow = pictureLanes(ocrLaneCount, ocrBoostCount, pdfsLeft: withPdfs);
              if (imgOcrBusy >= ocrLanesNow) {
                // One of the extra lanes, while PDFs are still read: it joins when they're done.
                await Future<void>.delayed(const Duration(milliseconds: 60));
                continue;
              }
              if (!withPdfs && !pdfsDoneLogged && pdfQ.isNotEmpty && ocrBoostCount > ocrLaneCount) {
                pdfsDoneLogged = true;
                AnalysisLog.add('PDFs done after ${(analysisClock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s: '
                    'pictures now on $ocrBoostCount lanes (was $ocrLaneCount)');
              }
            }
            final f = ocrQ[oi++];
            if (f.status != IndexStatus.pending) continue;
            if (picture) imgOcrBusy++;
            final ots = statsOf(f.ext);
            if (ots.startMs < 0) ots.startMs = analysisClock.elapsedMilliseconds;
            final ocrClock = Stopwatch()..start();
            final left = remainingTime();
            if (deadline != null && left < const Duration(milliseconds: 700))
              return;
            current = f.path;
            busy++;
            var again = false;
            try {
              // Only a guard against a stuck reader, never a shortcut: a scanned PDF
              // gets 30 s per MB (a page is ~0.1–0.3 MB and takes 1–3 s), at least 2
              // minutes – 120 s flat failed long scans that were simply long.
              final limit = f.ext == 'pdf'
                  ? Duration(seconds: max(120, (f.size / 1048576 * 30).round()).clamp(120, 3600))
                  : const Duration(seconds: 60);
              final cap = left < limit ? left : limit;
              flying(f.ext, 1);
              final pages = ocrPagesOf[f];
              final read = await ocr.analyzeImage(f.path, pages: pages).timeout(cap);
              addSteps(read.steps);
              if (ocrClock.elapsedMilliseconds >= 10000) {
                AnalysisLog.add('slow file: OCR of ${f.path} (${_mb(f.size)}'
                    '${pages == null ? '' : ', ${pages.length} pages'}) took ${(ocrClock.elapsedMilliseconds / 1000).toStringAsFixed(1)} s');
              }
              if (pages == null) {
                f
                  ..content = normalizeContent(read.text)
                  ..source = ContentSource.ocr;
              } else if (read.text.trim().isNotEmpty) {
                // Its text layer plus what its scanned pages say.
                f.content = normalizeContent('${f.content}\n\n${read.text}');
              }
              f
                ..labels = read.labels
                ..status = IndexStatus.indexed;
              ocrPagesOf.remove(f);
              engine.upsert(f);
            } on TimeoutException {
              if (timeUp()) return; // ran out of time – leave it queued
              AnalysisLog.add('OCR gave up on ${f.path} (${_mb(f.size)}) (time limit reached)');
              failOcr(f);
            } catch (_) {
              if (retried.add(f)) {
                again = true; // one more try straight away
                retriedCount++;
                ocrQ.insert(oi, f);
              } else {
                failOcr(f);
              }
            } finally {
              busy--;
              flying(f.ext, -1);
              if (picture) imgOcrBusy--;
            }
            took = ocrClock.elapsed;
            if (again) continue;
            ots
              ..ocrSecs += ocrClock.elapsedMicroseconds / 1e6
              ..ocrDone += 1
              ..ocrLeft -= 1;
            doneWith(f);
            settleCopies(f, null);
            analysed++;
            pending--;
            bytesDone += f.size;
            emit();
          }
        }

        // PDF readers: half (rounded down) – the priority queue keeps the larger share.
        // With one reader it serves the priority queue and helps with PDFs after.
        await nextStep('starting $nWorkers readers');
        // PDFs: one PDFium reader of their own (PDFium isn't thread-safe), fed by two
        // lanes so it never waits between batches; it reads text in milliseconds where
        // the pure-Dart reader took seconds. Without PDFium, half the readers as before.
        if (pdfQ.isNotEmpty) {
          final reader = await ExtractWorker.spawn(pdfium: true);
          if (reader.pdfiumReady) {
            _pdfReader = reader;
          } else {
            reader.kill();
            AnalysisLog.add('PDFium not available: PDFs read with the built-in reader');
          }
        }
        pdfLaneCount = pdfQ.isEmpty
            ? 0
            : textQ.isEmpty
                ? nWorkers
                : _pdfReader != null
                    ? min(2, max(1, nWorkers ~/ 2))
                    : nWorkers ~/ 2;
        if (textQ.isNotEmpty || pdfQ.isNotEmpty) {
          final spawned = await Future.wait(
              List.generate(nWorkers, (_) => ExtractWorker.spawn()));
          _workers.addAll(spawned);
          if (timeUp()) _stopAll();
        }
        preparing = false; // readers are ready: reading starts now
        AnalysisLog.add('${AnalysisLog.step}: ${prepClock.elapsedMilliseconds - stepAt} ms');
        AnalysisLog.add('prepare: ${prepClock.elapsedMilliseconds} ms in all; '
            '${textQ.length} files to read, ${pdfQ.length} PDFs, ${ocrQ.length} for OCR, '
            '$prepTotal compared for copies, $duplicateCount copies, ${tFiles.length} types');
        AnalysisLog.step = 'reading';
        emit(force: true);
        // Videos: background runs only – one can take minutes. Runs that leave them out
        // don't count them as left to read; they stay queued for the next run.
        final videoQ = readVideos
            ? groupByType(
                store.files.values.where((f) => f.needsVideo).toList()
                  ..sort(bySize),
                (f) => f.ext,
                (f) => f.size.toDouble()).$1
            : <IndexedFile>[];
        rankTypes(videoQ.map((f) => f.ext));
        videosLeft = videoQ.length;
        var vi = 0;
        late final Future<void> Function() videoLoop;
        Future<void> videoLane() async {
          videoLanes++;
          try {
            await videoLoop();
          } finally {
            videoLanes--;
          }
        }

        // Videos have the lowest priority: one takes minutes, so none starts while any
        // other file is queued or being read.
        bool othersLeft() {
          if (inFlight.isNotEmpty) return true;
          if (headType(textQ, qi) != null || headType(pdfQ, pi) != null) return true;
          for (var i = oi; i < ocrQ.length; i++) {
            if (ocrQ[i].status == IndexStatus.pending) return true;
          }
          return false;
        }

        videoLoop = () async {
          while (!timeUp()) {
            if (vi < videoQ.length && othersLeft()) {
              await Future<void>.delayed(const Duration(milliseconds: 250));
              continue;
            }
            if (vi >= videoQ.length) {
              if (!keepWaiting()) return;
              await Future<void>.delayed(const Duration(milliseconds: 250));
              continue;
            }
            final f = videoQ[vi++];
            if (f.status != IndexStatus.pending) {
              videosLeft--;
              continue;
            }
            current = f.path;
            videoPath = f.path;
            videoFraction = 0;
            videoClock
              ..reset()
              ..start();
            videoNumber++;
            videoCount = videoNumber +
                videoQ
                    .skip(vi)
                    .where((v) => v.status == IndexStatus.pending)
                    .length;
            emit(force: true);
            busy++;
            try {
              final segs = await video.analyze(f.path, onProgress: (x) {
                if (videoPath != f.path) return;
                videoFraction = x;
                emit(
                    force:
                        true); // the native side already sends at most every 1 %
              }).timeout(kVideoAnalysisLimit + const Duration(minutes: 1));
              if (_cancelled) return; // stopped part-way – stays queued
              f
                ..segments = segs
                ..source = ContentSource.video
                ..status =
                    segs.isEmpty ? IndexStatus.nameOnly : IndexStatus.indexed;
              engine.upsert(f);
              unawaited(store.save()); // a video takes minutes: keep it
            } catch (_) {
              if (_cancelled) return;
              f.status = IndexStatus.failed;
            } finally {
              busy--;
              videoPath = null;
            }
            doneWith(f);
            analysed++;
            pending--;
            videosDone++;
            videosLeft--;
            bytesDone += f.size;
            emit();
          }
        };

        var ocrLanes = 0;
        Future<void> ocrLaneCounted() async {
          ocrLanes++;
          ocrRunning++;
          try {
            await ocrLane();
          } finally {
            ocrLanes--;
            ocrRunning--;
          }
        }

        final lanes = <Future<void>>[
          for (final (i, w) in List.of(_workers).indexed) textLane(w, pdfFirst: i < pdfLaneCount),
          if (videoQ.isNotEmpty) videoLane(),
          if (images &&
              (ocrQ.isNotEmpty || (pdfOcr && pdfQ.isNotEmpty)))
            for (var i = 0; i < max(ocrLaneCount, ocrBoostCount); i++)
              ocrLaneCounted(),
        ];

        var spawning = 0;
        Future<void> newTextLane() async {
          spawning++;
          final ExtractWorker w;
          try {
            w = await ExtractWorker.spawn();
          } finally {
            spawning--;
          }
          if (timeUp()) {
            w.kill();
            return;
          }
          _workers.add(w);
          await textLane(w);
        }

        // Files that appear on disk during a background run join it here.
        if (live) {
          _enqueue = (f) {
            if (timeUp()) return false;
            rootsStale =
                true; // new or changed: the folder counts are redone shortly
            typeRank.putIfAbsent(f.ext, () => typeRank.length);
            if (tooBig(f, ocr: f.needsOcr))
              return false; // the background run after this reads it
            if (!images && f.needsOcr)
              return false; // documents-only run: the next one reads it
            if (f.needsVideo) {
              if (!readVideos) return false; // the next run reads it
              videoQ.add(f);
              if (videoLanes == 0) lanes.add(videoLane());
            } else if (f.needsOcr) {
              if (!ocrOk || !ocrSized(f)) {
                f.status = IndexStatus.nameOnly;
                return true;
              }
              ocrQ.add(f);
              if (ocrLanes == 0) {
                for (var i = 0; i < max(ocrLaneCount, ocrBoostCount); i++) {
                  lanes.add(ocrLaneCounted());
                }
              }
            } else if (f.needsText) {
              (isBackgroundPdf(f.ext) ? pdfQ : textQ).add(f);
              if (activeWorkers + spawning == 0) lanes.add(newTextLane());
            } else {
              return true; // nothing to read inside – the name is already searchable
            }
            pending++;
            emit();
            return true;
          };
        }
        try {
          // Lanes started by [enqueue] while waiting are picked up on the next pass.
          while (lanes.isNotEmpty) {
            final now = List.of(lanes);
            lanes.clear();
            await Future.wait(now);
          }
        } finally {
          _enqueue = null;
        }
      }
    } finally {
      AnalysisLog.watch(false);
      AnalysisLog.add('analysis: ${_cancelled ? 'stopped' : 'finished'} after ${sw.elapsed.inMilliseconds} ms');
      killTimer?.cancel();
      saveTimer?.cancel();
      _stopAll();
      _workers.clear();
      _scan = null;
      _running = false;
      _enqueue = null;
      _willAnalyse = false;
      _done?.complete();
    }

    phase = IndexPhase.done;
    preparing = false;
    if (analyze) store.lastRun = DateTime.now();
    final left = store.files.values
        .where((f) => f.isPending && !leftForBackground(f))
        .length;
    final background = store.files.values
        .where((f) => f.isPending && leftForBackground(f))
        .length;
    pending = left;
    final secs = max(0.001, analysisClock.elapsedMilliseconds / 1000);
    emit(force: true);
    unawaited(store
        .save()); // saving happens after the user is already free to search
    return IndexSummary(
      found: store.files.length,
      analysed: analysed,
      remaining: left,
      elapsed: sw.elapsed,
      filesPerSecond: analysed / secs,
      hitTimeLimit: deadline != null && left > 0,
      deferred: background,
      scanComplete: scanComplete,
    );
  }
}
