import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/file_types.dart';
import '../core/indexed_file.dart';
import '../core/text_tools.dart';
import 'extract_worker.dart';
import 'file_scan.dart';
import 'index_store.dart';
import 'locations.dart';
import 'ocr_service.dart';
import 'search_engine.dart';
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
  });
  final IndexPhase phase;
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
  }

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
        ? Timer.periodic(const Duration(minutes: 5), (_) {
            if (!unsaved) return;
            unsaved = false;
            store.save();
          })
        : null;

    final isMobile = Platform.isAndroid || Platform.isIOS;
    // Half the cores at most, even for the first analysis: the other half keeps the
    // computer usable (all but one core froze slower PCs).
    final nWorkers = maxWorkers ??
        (isMobile ? 2 : (Platform.numberOfProcessors ~/ 2).clamp(1, 4));

    var phase = IndexPhase.preparing;
    var found = store.files.length;
    var analysed = 0;
    var bytesDone = 0;
    var pending = store.files.values.where((f) => f.isPending).length;
    var activeWorkers = 0;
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

    List<TypeProgress> typeSnapshot() {
      final out = [
        for (final e in tFiles.entries)
          if (e.value > 0)
            TypeProgress(
              ext: e.key,
              files: e.value,
              analysed: min(e.value, tDone[e.key] ?? 0),
              background: tBackground[e.key] ?? 0,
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
      if (!force && now.difference(lastEmit).inMilliseconds < 120) return;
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
        types: typeSnapshot(),
      ));
    }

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
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        const recentMs = 180 * 24 * 3600 * 1000;
        double units(IndexedFile f) =>
            f.size * extractionCostFactor(f.ext) + 20000;

        final textQ = store.files.values.where((f) => f.needsText).toList()
          ..sort((a, b) {
            final ra = nowMs - a.modifiedMs < recentMs ? 0 : 1;
            final rb = nowMs - b.modifiedMs < recentMs ? 0 : 1;
            return ra != rb ? ra - rb : units(a).compareTo(units(b));
          });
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
        // One file type after another, so each type is complete – and searchable in full
        // – as early as possible, instead of every type finishing near the end.
        final (textByType, textTypes) = groupByType(textQ, (f) => f.ext, units);
        textQ
          ..clear()
          ..addAll(textByType);
        void rankTypes(Iterable<String> exts) {
          for (final e in exts) {
            typeRank.putIfAbsent(e, () => typeRank.length);
          }
        }

        rankTypes(textTypes);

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
            pending--;
          }
        }
        ocrQ.sort(bySize);
        final (ocrByType, ocrTypes) =
            groupByType(ocrQ, (f) => f.ext, (f) => f.size.toDouble());
        ocrQ
          ..clear()
          ..addAll(ocrByType);
        rankTypes(ocrTypes);
        final pdfOcr = ocrOk && ocr.readsPdf;
        if (!readVideos)
          pending -= store.files.values.where((f) => f.needsVideo).length;
        recountRoots();

        analysisClock.start();
        emit(force: true);

        // Background runs keep idle lanes alive while any lane is busy, because files
        // added on disk meanwhile are queued into this run (see [enqueue]).
        final live = deadline == null;
        var busy = 0;
        bool keepWaiting() => live && busy > 0 && !_cancelled;

        var oi = 0; // OCR queue position

        // Live speed model, refined after every batch.
        var unitsPerSecPerWorker = 3.0 * 1024 * 1024;
        var batchSize = 6;
        var qi = 0;

        // ---- the priority types first, every other type after them ----
        // Group 0 is the 11 types of [priorityExtensions]; group 1 is every other type.
        // All lanes (text readers and OCR) read group 0 together, in priority order and
        // in parallel. No file of group 1 – images included – is touched until every
        // group 0 file is analysed (scanned PDFs count until their pages are read).
        final inFlight = <String, int>{}; // files being read now, per type
        void flying(String ext, int n) {
          final v = (inFlight[ext] ?? 0) + n;
          if (v <= 0) {
            inFlight.remove(ext);
          } else {
            inFlight[ext] = v;
          }
        }

        String? headType(List<IndexedFile> q, int from) {
          for (var i = from; i < q.length; i++) {
            if (q[i].status == IndexStatus.pending) return q[i].ext;
          }
          return null;
        }

        int groupOf(String ext) => isPriorityType(ext) ? 0 : 1;

        /// The group being read: 0 while any priority file is queued or being read.
        int? currentGroup() {
          int? g;
          for (final e in [headType(textQ, qi), headType(ocrQ, oi), ...inFlight.keys]) {
            if (e != null && (g == null || groupOf(e) < g)) g = groupOf(e);
          }
          return g;
        }

        var ocrRunning = 0; // OCR lanes alive
        var textBlocked = false; // the last empty batch waits for the priority types

        List<IndexedFile> takeBatch() {
          final out = <IndexedFile>[];
          final cur = currentGroup();
          textBlocked = false;
          while (qi < textQ.length && out.length < batchSize) {
            final f = textQ[qi];
            if (f.status != IndexStatus.pending) {
              qi++;
              continue;
            }
            if (groupOf(f.ext) != cur) {
              // Priority files are still being read (by OCR, say): wait for them. Without
              // an OCR lane left to finish them, carry on rather than wait forever.
              if (out.isEmpty && (ocrRunning > 0 || inFlight.isNotEmpty)) textBlocked = true;
              if (out.isNotEmpty || textBlocked) break;
            }
            qi++;
            if (f.size > maxExtractBytes(f.ext)) {
              f.status = IndexStatus.nameOnly;
              pending--;
              doneWith(f);
              continue;
            }
            if (deadline != null) {
              final estSec = units(f) / unitsPerSecPerWorker;
              if (estSec > remainingTime().inMilliseconds / 1000 * 0.8)
                continue; // defer to background
            }
            out.add(f);
          }
          if (out.isNotEmpty) flying(out.first.ext, out.length);
          return out;
        }

        Future<void> textLane(ExtractWorker w) async {
          activeWorkers++;
          try {
            while (!timeUp()) {
              final batch = takeBatch();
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
              try {
                results = await w.run(ExtractJob(
                  [for (final f in batch) f.path],
                  [for (final f in batch) f.ext],
                  deadline?.millisecondsSinceEpoch ?? 8640000000000000,
                ));
              } catch (_) {
                flying(batch.first.ext, -batch.length);
                rethrow;
              } finally {
                busy--;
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
                if (slice.elapsedMilliseconds >= 4) {
                  await Future<void>.delayed(Duration.zero);
                  slice.reset();
                }
                final f = byPath[r.path];
                if (f == null) continue;
                micros += r.micros;
                doneUnits += units(f);
                if (r.error != null && !(pdfOcr && f.ext == 'pdf')) {
                  f.status = IndexStatus.failed;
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
                if (pdfOcr &&
                    f.ext == 'pdf' &&
                    f.content.trim().length < 20 &&
                    ocrSized(f)) {
                  // No text layer – a scanned / image-only PDF. Read its pages with OCR.
                  f
                    ..source = ContentSource.ocr
                    ..status = IndexStatus.pending;
                  if (!images || tooBig(f, ocr: true)) {
                    deferred.add(f); // the background run reads its pages
                    final i = ownerOf(f.path);
                    if (i >= 0) {
                      rBackground[i]++;
                      bump(tBackground, f.ext);
                    }
                  } else {
                    // Next in line for OCR: PDFs are only complete once its pages are read.
                    ocrQ.insert(min(oi, ocrQ.length), f);
                    pending++;
                  }
                  finished = false; // counted when its pages are read
                }
                if (finished) doneWith(f);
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

        Future<void> ocrLane() async {
          while (!timeUp()) {
            if (oi >= ocrQ.length) {
              // Text readers may still hand over scanned PDFs – wait for them.
              if (activeWorkers == 0 && !keepWaiting()) return;
              await Future<void>.delayed(const Duration(milliseconds: 150));
              continue;
            }
            final next = ocrQ[oi];
            if (next.status == IndexStatus.pending &&
                groupOf(next.ext) != currentGroup() &&
                (activeWorkers > 0 || inFlight.isNotEmpty)) {
              // Priority files are still being read: images wait until they are done.
              await Future<void>.delayed(const Duration(milliseconds: 60));
              continue;
            }
            final f = ocrQ[oi++];
            if (f.status != IndexStatus.pending) continue;
            final left = remainingTime();
            if (deadline != null && left < const Duration(milliseconds: 700))
              return;
            current = f.path;
            busy++;
            try {
              final limit = Duration(
                  seconds: f.ext == 'pdf' ? 120 : 20); // PDFs: many pages
              final cap = left < limit ? left : limit;
              flying(f.ext, 1);
              final read = await ocr.analyzeImage(f.path).timeout(cap);
              f
                ..content = normalizeContent(read.text)
                ..labels = read.labels
                ..source = ContentSource.ocr
                ..status = IndexStatus.indexed;
              engine.upsert(f);
            } on TimeoutException {
              if (timeUp()) return; // ran out of time – leave it queued
              f.status = IndexStatus.failed;
            } catch (_) {
              f.status = IndexStatus.failed;
            } finally {
              busy--;
              flying(f.ext, -1);
            }
            doneWith(f);
            analysed++;
            pending--;
            bytesDone += f.size;
            emit();
          }
        }

        if (textQ.isNotEmpty) {
          final spawned = await Future.wait(
              List.generate(nWorkers, (_) => ExtractWorker.spawn()));
          _workers.addAll(spawned);
          if (timeUp()) _stopAll();
        }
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
        var videoLanes = 0;
        late final Future<void> Function() videoLoop;
        Future<void> videoLane() async {
          videoLanes++;
          try {
            await videoLoop();
          } finally {
            videoLanes--;
          }
        }

        videoLoop = () async {
          while (!timeUp()) {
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
          for (final w in List.of(_workers)) textLane(w),
          if (videoQ.isNotEmpty) videoLane(),
          if (images &&
              (ocrQ.isNotEmpty || (pdfOcr && textQ.any((f) => f.ext == 'pdf'))))
            for (var i = 0; i < (ocrReaders ?? ocr.parallelism); i++)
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
                for (var i = 0; i < (ocrReaders ?? ocr.parallelism); i++) {
                  lanes.add(ocrLaneCounted());
                }
              }
            } else if (f.needsText) {
              textQ.add(f);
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
