import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'core/constants.dart';
import 'core/file_types.dart';
import 'core/indexed_file.dart';
import 'services/analysis_log.dart';
import 'services/index_store.dart';
import 'services/build_reset.dart';
import 'services/file_scan.dart';
import 'services/folder_watcher.dart';
import 'services/indexer.dart';
import 'services/locations.dart';
import 'services/ocr_service.dart';
import 'services/permissions.dart';
import 'services/recent_searches.dart';
import 'services/search_engine.dart';
import 'services/user_activity.dart';
import 'services/video_service.dart';

class IndexStats {
  const IndexStats(this.total, this.read, this.pending, this.failed);
  final int total, read, pending, failed;
}

/// Files of one category and how many of them still wait to be read.
class CategoryCount {
  int total = 0;
  int left = 0;
  int get read => total - left;
  bool get done => left == 0;
}

/// A file that appeared on disk while the app was open.
class RecentAdd {
  RecentAdd(this.path, this.category, this.at);
  final String path;

  /// Documents / images / videos; null for files known by name only (archives, audio…).
  final FileCategory? category;
  final DateTime at;
  String get name => p.basename(path);
  FileKind get kind => kindForExt(extensionOf(path));
}

/// Files of one type (extension) found on this computer, and how many still wait.
class TypeCount {
  TypeCount(this.ext);
  final String ext;
  int total = 0;
  int left = 0;

  /// Files of this type known by name only – never analysed: videos over 50 MB,
  /// pictures over 30 MB, files nothing can be read from. Part of [total], never of the
  /// progress: counted as done, 8 big videos of 70 showed ".mp4 12 %" before any video
  /// had been touched.
  int byName = 0;

  /// Files this type's progress is about: those with something inside to analyse.
  int get toRead => total - byName;

  /// Share analysed, 0–1 (1 when there is nothing to analyse).
  double get fraction => toRead <= 0 ? 1 : ((toRead - left) / toRead).clamp(0.0, 1.0);

  /// Some files analysed, others still waiting.
  bool get started => left > 0 && left < toRead;

  /// Fully analysed: every file of this type is searchable (see [AppController.fileTypes]).
  bool ready = false;
  FileKind get kind => kindForExt(ext);
}

/// A file type has just been fully analysed: every file of it is searchable.
class TypeReady {
  const TypeReady(this.ext, this.stillAnalysing);
  final String ext;

  /// Types still being analysed, in the order they will be ready (roughly).
  final List<String> stillAnalysing;
}

/// The numbers shown by the Search screen's timing strip and the Timer screen.
class TimingSnapshot {
  const TimingSnapshot({this.indexTime, this.indexAt, this.waitBeforeSearch, this.searchTook});

  /// Duration of the last time-boxed indexing pass.
  final Duration? indexTime;
  final DateTime? indexAt;

  /// From opening the Search screen until the first search began.
  final Duration? waitBeforeSearch;

  /// How long that first search took.
  final Duration? searchTook;

  /// Indexing + waiting on the Search screen: how long until searching actually started.
  Duration? get untilSearch =>
      indexTime == null || waitBeforeSearch == null ? null : indexTime! + waitBeforeSearch!;
}

class AppController extends ChangeNotifier {
  final store = IndexStore();
  final engine = SearchEngine();
  final OcrEngine ocr = createOcrEngine();
  final VideoAnalyzer video = createVideoAnalyzer();
  late final Indexer indexer = Indexer(store, engine, ocr, video: video);
  late final FolderWatcher watcher = FolderWatcher(onChanges: _onDiskChanges);
  final recent = RecentSearches();

  bool ready = false;
  List<ScanRoot> roots = const [];
  IndexProgress? backgroundProgress;

  /// After start: (files loaded, total) while the saved text inside files is loaded into
  /// the search index. Names are searchable already. Null once loaded.
  (int, int)? contentLoading;
  Timer? _autoScanTimer;

  /// Bumped whenever a run finishes, so open searches can refresh.
  int revision = 0;
  DateTime _lastNotify = DateTime(2000);
  DateTime _lastAutoScan = DateTime(2000);

  /// A disk walk of every root (drives D:, E:… included) has finished this session.
  bool _fullScanDone = false;

  /// The run in progress only reads files already found (started by [startBackground]).
  bool _readingOnly = false;

  /// The app is quitting: a run stopped now is unfinished, not done (see [analyse]).
  bool _quitting = false;

  /// The app was closed during the first analysis, before Search opened: the start
  /// screen goes straight back to it, without waiting for a click.
  bool get resumeAnalysis => store.analysing;
  bool _preempting = false;

  bool get _scanDue =>
      DateTime.now().difference(_lastAutoScan) >=
      (watcher.active ? kWatchedRescanInterval : kAutoScanInterval);

  /// Background reading stays gentle – a quarter of the cores for documents and for
  /// pictures, but at least two of each (one each made a big first index take hours on
  /// 4-core PCs). Picture reading runs at low priority in the OS engines, and the UI
  /// thread only receives results, so typing stays smooth. The first analysis, which
  /// the user waits for, uses more.
  static final int _bgWorkers = (Platform.numberOfProcessors ~/ 4).clamp(2, 3);
  static final int _bgOcrLanes = (Platform.numberOfProcessors ~/ 4).clamp(2, 3);

  bool get needsOnboarding => !store.initialDone;

  Future<void> init() async {
    unawaited(recent.load()); // tiny file, read alongside the index – never waited for
    // A newly installed build starts from the start screen, with nothing from the last one.
    await clearCacheForNewBuild();
    await store.load();
    _upgradeOcr();
    _requeueSniffable();
    _upgradeContent();
    _skipBigVideos();
    _pdfTextOnly();
    _dropWrongWindowsPaths();
    unawaited(_checkSpeech());
    unawaited(_checkEngines());
    roots = await Locations.roots(store.extraRoots);
    // The app opens once names are searchable; the text inside files loads in after.
    var lastLoadNotify = DateTime(2000);
    await engine.rebuild(
      store.files.values,
      onNamesReady: () {
        ready = true;
        _startTypeCounts();
        notifyListeners();
      },
      onContent: (done, total) {
        contentLoading = done < total ? (done, total) : null;
        final now = DateTime.now();
        if (now.difference(lastLoadNotify).inMilliseconds > 500) {
          lastLoadNotify = now;
          revision++; // open searches pick up the text loaded so far
          notifyListeners();
        }
      },
    );
    contentLoading = null;
    revision++;
    notifyListeners();
    // The first full re-scan after start waits a minute (see kFirstRescanDelay). Set
    // before reading resumes below: left at its initial value, the re-scan counted as
    // due, so [startBackground] stood back and nothing was read for that minute.
    final every = watcher.active ? kWatchedRescanInterval : kAutoScanInterval;
    _lastAutoScan = DateTime.now().subtract(every).add(kFirstRescanDelay);
    if (!needsOnboarding) {
      _rewatch();
      if (store.analysing) {
        // Closed or restarted during a full analysis: it goes on from where it stopped,
        // at full speed. Files already read are unchanged on disk, so they're kept;
        // only the rest is read. (Still on the start screen: see [resumeAnalysis].)
        AnalysisLog.add('analysis: resuming after a restart');
        unawaited(analyse(onProgress: (_) {}));
      } else {
        startBackground(); // whatever is left: pictures, videos, files added since
      }
      unawaited(askSystemPermissions()); // speech, if it could never be asked before
    }
    _autoScanTimer ??=
        Timer.periodic(const Duration(seconds: 3), (_) => _autoScan());
    _startTypeCounts();
  }

  /// When the OCR engine improves, queue every image to be read again.
  /// What was already read stays searchable until the new reading replaces it.
  void _upgradeOcr() {
    if (store.ocrVersion >= kOcrVersion) return;
    for (final f in store.files.values) {
      if (!isOcrCandidate(f.ext)) continue;
      f.status = IndexStatus.pending;
    }
    store.ocrVersion = kOcrVersion;
    unawaited(store.save());
  }

  /// Files skipped by older versions (unknown text formats like .arb, .gn, Makefile)
  /// are queued so their contents become searchable too.
  void _requeueSniffable() {
    for (final f in store.files.values) {
      if (f.status == IndexStatus.nameOnly &&
          hasExtractableText(f.ext) &&
          f.size <= maxExtractBytes(f.ext)) {
        f.status = IndexStatus.pending;
      }
    }
  }

  /// Videos over 50 MB that an older version queued are found by name only now.
  /// Windows: older versions listed drive C: as "C:\\Users\…", which slipped past the
  /// skip list – the profile was indexed a second time under that spelling, along with
  /// AppData, Windows and Program Files. Those entries go; the next scan keeps only the
  /// right ones (most already exist under the normal spelling, already read).
  void _dropWrongWindowsPaths() {
    if (!Platform.isWindows) return;
    final skip = [for (final s in Locations.skipPaths()) '${s.toLowerCase()}\\'];
    bool skipped(String path) {
      final lower = path.toLowerCase();
      return skip.any(lower.startsWith);
    }

    final uploaded = store.uploadedFiles.toSet(); // picked by the user: kept wherever they are
    final wrong = [
      for (final path in store.files.keys)
        if (!uploaded.contains(path) && (cleanPath(path) != path || skipped(path))) path,
    ];
    for (final path in wrong) {
      store.files.remove(path);
    }
    if (wrong.isNotEmpty) store.dirty = true;
  }

  /// PDFs are read for their text only (see [kPdfOcr]): text an earlier version read
  /// from their pages with OCR goes, and they are read again for their text layer.
  void _pdfTextOnly() {
    if (kPdfOcr) return;
    for (final f in store.files.values) {
      if (f.ext == 'pdf' && f.source == ContentSource.ocr) {
        f
          ..content = ''
          ..source = ContentSource.none
          ..status = IndexStatus.pending;
        store.dirty = true; // the search index is built from the store right after
      }
    }
  }

  void _skipBigVideos() {
    for (final f in store.files.values) {
      if (f.status == IndexStatus.pending && isVideoCandidate(f.ext) && !isReadableVideo(f.ext, f.size)) {
        f.status = IndexStatus.nameOnly;
        store.dirty = true;
      }
    }
  }

  /// Re-read files an older extractor cut short. They stay searchable meanwhile.
  void _upgradeContent() {
    if (store.contentVersion >= kContentVersion) return;
    const reread = {'pdf', 'xlsx', 'xlsm', 'ods'};
    for (final f in store.files.values) {
      if (isVideoCandidate(f.ext)) {
        if (!isReadableVideo(f.ext, f.size)) continue; // over 50 MB: by name only
        // v4: read what videos show and say. v5: again, with per-word speech timing.
        // Already-read text stays searchable until the new reading replaces it.
        if (f.status != IndexStatus.pending) f.status = IndexStatus.pending;
        continue;
      }
      if (f.status != IndexStatus.indexed || f.source != ContentSource.text) continue;
      if (store.contentVersion < 2 && (reread.contains(f.ext) || f.content.length >= 39000)) {
        f.status = IndexStatus.pending;
      } else if (kPdfOcr && f.ext == 'pdf' && f.content.trim().length < 20) {
        // v3: PDF with no text layer → read its pages with OCR.
        f
          ..source = ContentSource.ocr
          ..status = IndexStatus.pending;
      }
    }
    // Hindi and Tamil: scanned PDFs are read again (images follow kOcrVersion).
    if (kPdfOcr && store.contentVersion < (Platform.isWindows ? 9 : 6)) {
      for (final f in store.files.values) {
        if (f.ext == 'pdf' && f.source == ContentSource.ocr && f.status == IndexStatus.indexed) {
          f.status = IndexStatus.pending;
        }
      }
    }
    store.contentVersion = kContentVersion;
    unawaited(store.save());
  }

  /// Reading shorter than this (a file or two saved) isn't worth a status change.
  static const _quietReading = Duration(seconds: 3);

  /// Should the UI say files are being read? Not for a run that's only just started –
  /// a couple of changed files are read in well under a second and would only flicker.
  bool get showReading {
    final bg = backgroundProgress;
    if (bg != null) return bg.remaining > 0 && bg.elapsed >= _quietReading;
    // Nothing running: only say so when files really wait (background reading turned off).
    return !store.backgroundEnabled && stats.pending > 0;
  }

  void _onProgress(IndexProgress pr) {
    backgroundProgress = pr.phase == IndexPhase.done ? null : pr;
    if (pr.phase == IndexPhase.done) _typesStale = true;
    if (_fresh.isNotEmpty) {
      final read = _fresh.where((f) => !f.isPending).toList();
      if (read.isNotEmpty) {
        _fresh.removeAll(read);
        revision++; // a just-added file was read – show it in open searches
      }
    }
    final now = DateTime.now();
    // Every update rebuilds the window: while someone types or scrolls, every 3 s.
    final every = UserActivity.active ? 3000 : 1000;
    if (pr.phase == IndexPhase.done ||
        now.difference(_lastNotify).inMilliseconds > every) {
      _lastNotify = now;
      notifyListeners();
    }
  }

  void _autoScan() {
    if (!ready || contentLoading != null || !store.initialDone || roots.isEmpty) return;
    // Watched folders report new files at once; the full disk walk is then only a safety net.
    // Upload mode walks no folders: only the uploaded files are read.
    final scanDue = !store.uploadMode && _scanDue;
    if (indexer.isRunning) {
      // Reading what was already found (large files, videos at minutes each) can go on
      // for hours. Until the drives have been walked once, it must not hold that walk
      // up – drive D: and the others would stay unsearched. Stop it; the walk's run
      // reads the files too.
      if (scanDue && !_fullScanDone && _readingOnly && !_preempting) {
        _preempting = true;
        unawaited(indexer.cancel().whenComplete(() => _preempting = false));
      }
      return;
    }
    final readFiles = store.backgroundEnabled;
    final now = DateTime.now();
    final hasWork = readFiles && store.files.values.any((f) => f.isPending);
    if (!hasWork && !scanDue) return;
    if (scanDue) _lastAutoScan = now;
    unawaited(() async {
      try {
        final summary = await indexer.run(
          roots: _readRoots,
          skipPaths: Locations.skipPaths(),
          scan: scanDue,
          analyze: readFiles,
          maxWorkers: _bgWorkers,
          ocrReaders: _bgOcrLanes,
          onProgress: (pr) {
            if (pr.phase == IndexPhase.analysing) _onProgress(pr);
          },
        );
        if (scanDue && summary.scanComplete) _fullScanDone = true;
      } catch (_) {
      } finally {
        backgroundProgress = null;
        revision++;
        notifyListeners();
        if (store.backgroundEnabled) startBackground();
      }
    }());
  }

  static const _window = MethodChannel('smart_file_search/window');

  /// The app is quitting: the window disappears at once, background reading stops,
  /// and the index is saved only if something changed since the last save – usually
  /// nothing has (runs save every minute), so the app is gone right away.
  Future<void> prepareToQuit() async {
    _quitting = true;
    try {
      await _window.invokeMethod<void>('hide');
    } catch (_) {}
    if (!ready) return;
    // Reading a scanned PDF can take a while to stop – don't wait for it.
    await indexer.cancel().timeout(const Duration(seconds: 2), onTimeout: () {});
    if (store.dirty) await store.save();
  }

  Future<void> refreshRoots() async {
    roots = await Locations.roots(store.extraRoots);
    if (watcher.active) _rewatch();
    notifyListeners();
  }

  // ------------------------------------------------------------------ live folder watching

  void _rewatch() {
    if (store.uploadMode) return watcher.stop(); // no folders: only the uploaded files
    watcher.watch([for (final r in roots) r.path], Locations.skipPaths());
  }

  /// Files added/changed while a run is reading; when one finishes, open searches refresh.
  final Set<IndexedFile> _fresh = {};

  /// When the watcher last queued each file. A file that keeps changing (a log being
  /// written, a document autosaving) is re-read at most this often; the periodic
  /// full scan catches its final state.
  final Map<String, DateTime> _lastQueued = {};
  static const _hotFileGap = Duration(minutes: 2);
  Timer? _saveSoon;

  /// Something changed on disk: index new/changed files by name right away and have
  /// their contents read now; forget files that are gone.
  Future<void> _onDiskChanges(Set<String> paths) async {
    if (!ready || store.uploadMode) return;
    final toRead = <IndexedFile>[];
    final goneFolders = <String>{};
    var changed = false;

    final now = DateTime.now();
    _lastQueued.removeWhere((_, t) => now.difference(t) > _hotFileGap);

    void addFile(String path, FileStat st) {
      final ms = st.modified.millisecondsSinceEpoch;
      final old = store.files[path];
      if (old != null && old.size == st.size && old.modifiedMs == ms) return;
      if (old != null && _lastQueued.containsKey(path)) return; // changing again and again – later
      _lastQueued[path] = now;
      final f = IndexedFile(path: path, size: st.size, modifiedMs: ms);
      if (!(hasExtractableText(f.ext) || isOcrCandidate(f.ext) || isReadableVideo(f.ext, f.size))) {
        f.status = IndexStatus.nameOnly;
      }
      if (old == null) {
        _recentAdds
          ..removeWhere((a) => a.path == path)
          ..insert(0, RecentAdd(path, categoryOf(f.ext), now));
        if (_recentAdds.length > 200) _recentAdds.removeLast();
      }
      store.files[path] = f;
      engine.upsert(f, contentTf: const {});
      changed = true;
      if (f.isPending) toRead.add(f);
    }

    for (final path in paths) {
      final FileStat st;
      try {
        st = await FileStat.stat(path);
      } catch (_) {
        continue;
      }
      switch (st.type) {
        case FileSystemEntityType.file:
          addFile(path, st);
        case FileSystemEntityType.directory:
          // A folder copied or moved in: everything inside is new.
          final root = roots.where((r) => p.isWithin(r.path, path)).firstOrNull;
          if (root == null) continue;
          try {
            await for (final e in Directory(path).list(recursive: true, followLinks: false)) {
              if (e is File && isScannablePath(e.path, root.path)) addFile(e.path, await e.stat());
            }
          } catch (_) {}
        case FileSystemEntityType.notFound:
          // Deleted or moved away – a file, or a whole folder of them (checked below,
          // all at once: Windows creates and deletes temporary files all the time).
          if (store.files.remove(path) != null) {
            engine.remove(path);
            changed = true;
          } else {
            goneFolders.add(path);
          }
        default:
          break;
      }
    }
    if (goneFolders.isNotEmpty) {
      // In slices, so typing never waits on a pass over a large index.
      final keys = List.of(store.files.keys);
      final gone = <String>[];
      for (var i = 0; i < keys.length; i++) {
        if (_insideAny(goneFolders, keys[i])) gone.add(keys[i]);
        if (i % 4000 == 3999) await Future<void>.delayed(Duration.zero);
      }
      for (final k in gone) {
        if (store.files.remove(k) == null) continue;
        engine.remove(k);
        changed = true;
      }
    }
    if (!changed) return;
    store.dirty = true;

    var needRun = false;
    for (final f in toRead) {
      if (indexer.enqueue(f)) {
        _fresh.add(f);
      } else {
        needRun = true;
      }
    }
    if (needRun && !indexer.isRunning && store.initialDone) startBackground();

    revision++; // names are searchable already – refresh open searches
    _saveSoon ??= Timer(const Duration(seconds: 20), () {
      _saveSoon = null;
      unawaited(store.save());
    });
    notifyListeners();
  }

  /// Is [path] inside one of [folders]? A walk up its parent folders: one pass over the
  /// index for a whole batch of deletions, instead of one pass per deleted path.
  static bool _insideAny(Set<String> folders, String path) {
    var i = path.lastIndexOf(p.separator);
    while (i > 0) {
      if (folders.contains(path.substring(0, i))) return true;
      i = path.lastIndexOf(p.separator, i - 1);
    }
    return false;
  }

  final List<RecentAdd> _recentAdds = [];

  /// The sidebar marks categories holding new files for this long.
  static const _recentWindow = Duration(minutes: 10);

  /// The line under the search field names a new file for this long.
  static const _announceWindow = Duration(minutes: 2);

  /// Files added in the last few minutes, newest first.
  List<RecentAdd> get recentAdds {
    final now = DateTime.now();
    _recentAdds.removeWhere((a) => now.difference(a.at) > _recentWindow || !store.files.containsKey(a.path));
    return List.unmodifiable(_recentAdds);
  }

  /// New documents, images and videos from the last couple of minutes, for the line
  /// under the search field.
  List<RecentAdd> get freshAdds {
    final now = DateTime.now();
    return [
      for (final a in recentAdds)
        if (a.category != null && now.difference(a.at) <= _announceWindow) a,
    ];
  }

  /// True once a recently added file's content is searchable (or it holds none).
  bool isRead(String path) => !(store.files[path]?.isPending ?? false);

  final Map<String, (DateTime, Map<FileCategory, CategoryCount>)> _categories = {};

  /// Per category: how many files there are and how many still wait to be read –
  /// everywhere, or only under [within] (the folders a Timer run reads).
  Map<FileCategory, CategoryCount> categories({List<ScanRoot>? within}) {
    final key = within == null ? '' : within.map((r) => r.path).join('|');
    final now = DateTime.now();
    final cached = _categories[key];
    if (cached != null && now.difference(cached.$1) < const Duration(milliseconds: 700)) return cached.$2;
    final out = {for (final c in FileCategory.values) c: CategoryCount()};
    // Plain prefix test: this runs over every file several times a second.
    final prefixes = within?.map((r) => r.path.endsWith(p.separator) ? r.path : r.path + p.separator).toList();
    for (final f in store.files.values) {
      final cat = categoryOf(f.ext);
      if (cat == null) continue;
      if (prefixes != null && !prefixes.any(f.path.startsWith)) continue;
      final c = out[cat]!;
      c.total++;
      if (f.isPending) c.left++;
    }
    _categories[key] = (now, out);
    return out;
  }

  IndexStats? _stats;
  DateTime _statsAt = DateTime(2000);

  int _statsRevision = -1;

  /// Counting 100k+ files on every repaint is wasteful – refresh at most once a second,
  /// and not while someone types, clicks or scrolls (unless the index itself changed).
  IndexStats get stats {
    final now = DateTime.now();
    if (_stats != null && _statsRevision == revision && UserActivity.active) return _stats!;
    _statsRevision = revision;
    if (_stats != null && now.difference(_statsAt) < const Duration(seconds: 1)) return _stats!;
    _statsAt = now;
    return _stats = _computeStats();
  }

  IndexStats _computeStats() {
    var read = 0, pending = 0, failed = 0;
    for (final f in store.files.values) {
      // "Read" = fully processed: text extracted, or confirmed to hold no text
      // (videos, archives, fonts…). Only files still queued are not counted.
      if (f.isPending) {
        pending++;
      } else {
        read++;
      }
      if (f.status == IndexStatus.failed) failed++;
    }
    return IndexStats(store.files.length, read, pending, failed);
  }

  /// Personal folders (Desktop, Documents, Downloads, Pictures, Videos, Music, OneDrive,
  /// folders the user added): not whole drives.
  List<ScanRoot> get personalRoots => [for (final r in roots) if (!r.wholeDrive) r];

  /// A full analysis of every folder and drive (or [only]): walks all of them and reads
  /// every document, whatever its size and however long it takes, before returning, so
  /// Search opens with all of them searchable. Images and videos (OCR, minutes per
  /// video) are read next, in the background.
  /// Used on first launch, for re-analysis and new folders.
  Future<IndexSummary> analyse(
      {required void Function(IndexProgress) onProgress,
      List<ScanRoot>? only}) async {
    await indexer.cancel();
    // Remembered, so closing or restarting the app (or a crash) resumes this analysis.
    store.analysing = true;
    unawaited(store.save());
    backgroundProgress = null;
    _rewatch(); // the user has started: files added while this runs join it
    // Each file type that finishes from here on is announced (see [typeReady]).
    _typeSession = true;
    _analysing = true;
    _typesLeft.clear();
    readyTypes.clear();
    var seeded = false;
    final uploads = store.uploadMode;
    final IndexSummary summary;
    try {
      summary = await indexer.run(
        // Upload mode: the uploaded files are already in the store – no folder is walked.
        roots: uploads ? uploadRoots : (only ?? roots),
        skipPaths: uploads ? const [] : Locations.skipPaths(),
        scan: !uploads,
        onProgress: (pr) {
          onProgress(pr);
          // Once the walk is over, Search may already be open for the first type ready:
          // it shows this run's progress, like a background run's.
          if (pr.phase == IndexPhase.analysing || pr.phase == IndexPhase.done) {
            if (!seeded) {
              seeded = true;
              _seedTypes(); // every type waiting, before any is read
            }
            _onProgress(pr);
          }
        },
        // One file type after another, pictures included (their text and what they
        // show). Videos take minutes each: the background run reads them next.
        videos: false,
      );
    } finally {
      _analysing = false;
    }
    // Stopped because the app is quitting: not finished – the next start resumes it.
    if (!_quitting) store.analysing = false;
    backgroundProgress = null;
    unawaited(_countTypes());
    if (uploads) {
      // Nothing to walk.
    } else if (only == null && summary.scanComplete) {
      // Every root was just walked: the next walk is the usual periodic one.
      _fullScanDone = true;
      _lastAutoScan = DateTime.now();
    } else if (!summary.scanComplete) {
      _lastAutoScan = DateTime(2000);
    }
    store
      ..lastIndexTime = summary.elapsed
      ..lastIndexAt = DateTime.now();
    revision++;
    notifyListeners();
    unawaited(store.save());
    if (store.initialDone) startBackground(); // videos (first launch: completeOnboarding)
    return summary;
  }

  // ------------------------------------------------------------------ file types

  /// An analysis is announcing each file type as it becomes fully analysed.
  bool _typeSession = false;
  bool _analysing = false;

  /// Types with files still waiting, in this analysis.
  final Set<String> _typesLeft = {};

  /// Types fully analysed in this analysis, in the order they were done.
  final List<String> readyTypes = [];
  final _typeReady = StreamController<TypeReady>.broadcast();

  /// Fires each time a file type is fully analysed while an analysis (and the background
  /// reading after it) is going on. The first one opens Search on that type.
  Stream<TypeReady> get typeReady => _typeReady.stream;

  /// File types still being analysed, everyday documents first.
  List<String> get typesInProgress => _ordered(_typesLeft);

  static List<String> _ordered(Iterable<String> exts) => exts.toList()
    ..sort((a, b) {
      final t = typeOrder(a).compareTo(typeOrder(b));
      return t != 0 ? t : a.compareTo(b);
    });

  /// Every type with files waiting, at the moment an analysis starts reading – so even
  /// a type read in a blink is announced. One pass, while the Analysis screen shows.
  void _seedTypes() {
    if (!_typeSession) return;
    for (final f in store.files.values) {
      if (f.isPending) _typesLeft.add(f.ext);
    }
    if (!store.backgroundEnabled) _typesLeft.removeWhere((e) => kindForExt(e) == FileKind.video);
  }

  /// Announces the types of this analysis that have no file waiting any more ([left]:
  /// types with files still waiting, from the last count).
  void _announceTypes(Set<String> left) {
    if (!_typeSession) return;
    // Videos wait for background reading; with it off they never finish – not announced.
    if (!store.backgroundEnabled) _typesLeft.removeWhere((e) => kindForExt(e) == FileKind.video);
    final done = _ordered(_typesLeft.where((e) => !left.contains(e)));
    _typesLeft.removeAll(done);
    for (final e in done) {
      readyTypes.add(e);
      _typeReady.add(TypeReady(e, typesInProgress));
    }
    if (_typesLeft.isEmpty && !_analysing) _typeSession = false;
  }

  List<TypeCount> _typeList = const [];
  Set<String> _searchable = const {};

  /// Types that have been fully analysed. A type stays ready when a new file of it
  /// appears later: the rest of it remains searchable while that one file is read.
  final Set<String> _everReady = {};

  Timer? _typesTimer;
  bool _typesBusy = false;
  bool _typesStale = true;
  int _typesRevision = -1;

  /// Every file type found on this computer (only those that exist): fully analysed ones
  /// first, then those being analysed, then those not started yet; each group in A–Z
  /// order (".pdf" before ".txt"; no extension last).
  /// Files known by name only (archives, music…) count too: nothing in them to analyse.
  /// The last count – never counted here, so building the screen stays cheap while
  /// typing. A new list (not the same object) only when something in it changed.
  List<TypeCount> fileTypes() => _typeList;

  /// The file types that can be searched: fully analysed ones.
  Set<String> get searchableTypes => _searchable;

  /// Recounts the types about once a second while files are being read or changed.
  void _startTypeCounts() {
    _typesTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!ready) return;
      if (_typesStale || indexer.isRunning || revision != _typesRevision) unawaited(_countTypes());
    });
  }

  /// Counts files per type over the whole index in slices of a few milliseconds between
  /// frames: with hundreds of thousands of files one pass takes tens of milliseconds,
  /// which made typing and the result list stutter when done in one go.
  Future<void> _countTypes() async {
    if (_typesBusy) {
      _typesStale = true;
      return;
    }
    _typesBusy = true;
    _typesStale = false;
    _typesRevision = revision;
    try {
      final files = store.files.values.toList(growable: false);
      final by = <String, TypeCount>{};
      var i = 0;
      final slice = Stopwatch();
      while (i < files.length) {
        slice
          ..reset()
          ..start();
        while (i < files.length) {
          final f = files[i++];
          final t = by[f.ext] ??= TypeCount(f.ext);
          t.total++;
          if (f.isPending) {
            t.left++;
          } else if (f.status == IndexStatus.nameOnly) {
            t.byName++;
          }
          if ((i & 511) == 0 && slice.elapsedMicroseconds > 3000) break;
        }
        if (i < files.length) await Future<void>.delayed(Duration.zero);
      }
      for (final t in by.values) {
        if (t.left == 0) _everReady.add(t.ext);
        t.ready = _everReady.contains(t.ext);
      }
      // ✓ done, then in progress (some files read), then not started yet.
      int stage(TypeCount t) => t.ready ? 0 : (t.started ? 1 : 2);
      final out = by.values.toList()
        ..sort((a, b) {
          final s = stage(a) - stage(b);
          if (s != 0) return s;
          if (a.ext.isEmpty != b.ext.isEmpty) return a.ext.isEmpty ? 1 : -1;
          return a.ext.compareTo(b.ext);
        });
      final changed = !_sameTypes(_typeList, out);
      if (changed) {
        _typeList = out;
        _searchable = {for (final t in out) if (t.ready) t.ext};
      }
      _announceTypes({for (final t in out) if (t.left > 0) t.ext});
      if (changed) notifyListeners();
    } finally {
      _typesBusy = false;
    }
  }

  static bool _sameTypes(List<TypeCount> a, List<TypeCount> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i], y = b[i];
      if (x.ext != y.ext || x.total != y.total || x.left != y.left || x.byName != y.byName || x.ready != y.ready) {
        return false;
      }
    }
    return true;
  }

  // ------------------------------------------------------------------ search timing

  final Stopwatch _onSearchScreen = Stopwatch();
  bool _searchBegan = false;

  /// Time since the Search screen was (re)entered, frozen once a search begins.
  Duration get searchScreenElapsed => _onSearchScreen.elapsed;

  /// True while the user is on the Search screen and hasn't started a search yet.
  bool get waitingForSearch => _onSearchScreen.isRunning;

  TimingSnapshot get timing => TimingSnapshot(
        indexTime: store.lastIndexTime,
        indexAt: store.lastIndexAt,
        waitBeforeSearch: store.lastWaitBeforeSearch,
        searchTook: store.lastSearchTook,
      );

  /// Call when the Search screen appears – or reappears after a Timer screen closes.
  void enterSearchScreen() {
    _onSearchScreen
      ..reset()
      ..start();
    _searchBegan = false;
    notifyListeners();
  }

  /// The first search of this visit is starting: freeze the "time until search" clock.
  void searchBegan() {
    if (_searchBegan) return;
    _searchBegan = true;
    _onSearchScreen.stop();
    store.lastWaitBeforeSearch = _onSearchScreen.elapsed;
    store.lastSearchTook = null;
    notifyListeners();
  }

  /// The first search of this visit finished.
  void searchFinished(Duration took) {
    if (!_searchBegan || store.lastSearchTook != null) return;
    store.lastSearchTook = took;
    unawaited(store.save());
    notifyListeners();
  }

  /// macOS: brings up the system prompts for the personal folders, then for speech
  /// recognition (what is said in videos), one after another – at the start, instead of
  /// popping up in the middle of the analysis. Folders are asked once; speech whenever
  /// macOS has never asked (a run started from an editor couldn't ask before).
  Future<void> askSystemPermissions() async {
    if (!hasSystemPrompts) return;
    if (!store.permissionsAsked) {
      for (final r in personalRoots.where((r) => !r.userAdded)) {
        await requestFolderAccess([r.path]);
      }
    }
    var speechGranted = false;
    if (await speechAccess() == SpeechAccess.notAsked) speechGranted = await requestSpeechAccess();
    permissionsAnswered(speechGranted: speechGranted);
  }

  /// Speech recognition is allowed, so what is said in videos is read too (macOS).
  bool speechInVideos = false;

  /// What this device can read, found out once at start.
  bool ocrAvailable = true, ocrNative = true, videoMedia = true;

  Future<void> _checkEngines() async {
    ocrAvailable = await ocr.isAvailable();
    ocrNative = ocr.readsPdf; // the OS's own engine: reads scanned PDFs and classifies photos
    videoMedia = await video.readsMedia();
    notifyListeners();
  }

  Future<void> _checkSpeech() async => speechInVideos = await speechAccess() == SpeechAccess.granted;

  /// The system prompts were answered. The first time speech is allowed, videos read
  /// without it are read again so what is said in them becomes searchable – once only:
  /// macOS may ask again (a rebuilt development copy counts as a new app), and saying
  /// yes again must not mean reading every video again.
  void permissionsAnswered({required bool speechGranted}) {
    store.permissionsAsked = true;
    if (speechGranted) speechInVideos = true;
    if (speechGranted && !store.speechVideos) {
      store.speechVideos = true;
      for (final f in store.files.values) {
        if (isReadableVideo(f.ext, f.size) && f.status != IndexStatus.pending) f.status = IndexStatus.pending;
      }
      if (store.initialDone) startBackground();
    }
    unawaited(store.save());
  }

  /// Search opens; the analysis of the remaining file types goes on in the background.
  void completeOnboarding() {
    store.initialDone = true;
    unawaited(store.save());
    unawaited(_countTypes()); // Search's file-type list right away, not a second later
    notifyListeners();
    startBackground();
  }

  /// Keeps reading whatever the 1-minute pass deferred, gently (one worker).
  void startBackground() {
    if (!store.backgroundEnabled || indexer.isRunning) return;
    if (!store.files.values.any((f) => f.isPending)) return;
    // The drives haven't been walked yet and the walk is due: it starts within seconds
    // (_autoScan) and reads the files as well.
    if (!store.uploadMode && !_fullScanDone && _scanDue && store.initialDone) return;
    _readingOnly = true;
    unawaited(() async {
      try {
        await indexer.run(
          roots: _readRoots,
          skipPaths: const [],
          scan: false,
          maxWorkers: _bgWorkers,
          ocrReaders: _bgOcrLanes,
          onProgress: _onProgress,
        );
      } finally {
        _readingOnly = false;
        backgroundProgress = null;
        revision++;
        notifyListeners();
      }
    }());
  }

  Future<void> setBackgroundEnabled(bool v) async {
    store.backgroundEnabled = v;
    unawaited(store.save());
    if (v) {
      startBackground();
    } else {
      await indexer.cancel();
      backgroundProgress = null;
    }
    notifyListeners();
  }

  Future<ScanRoot?> pickAndAddFolder() async {
    final path = await FilePicker.platform
        .getDirectoryPath(dialogTitle: 'Choose a folder to search');
    if (path == null) return null;
    final n = p.normalize(path);
    if (!store.extraRoots.contains(n)) store.extraRoots.add(n);
    roots = await Locations.roots(store.extraRoots);
    if (watcher.active) _rewatch();
    unawaited(store.save());
    notifyListeners();
    for (final r in roots) {
      if (r.path == n) return r;
    }
    return null;
  }

  Future<void> removeFolder(ScanRoot root) async {
    await indexer.cancel();
    store.extraRoots.remove(root.path);
    final stillCovered = (await Locations.roots(store.extraRoots))
        .any((r) => r.path == root.path || p.isWithin(r.path, root.path));
    if (!stillCovered) {
      final gone =
          store.files.keys.where((k) => p.isWithin(root.path, k)).toList();
      for (final k in gone) {
        store.files.remove(k);
        engine.remove(k);
      }
    }
    roots = await Locations.roots(store.extraRoots);
    if (watcher.active) _rewatch();
    revision++;
    unawaited(store.save());
    notifyListeners();
    startBackground();
  }


  // ------------------------------------------------------------------ uploaded files

  /// Only the uploaded files are analysed and searched (see [IndexStore.uploadMode]).
  bool get uploadMode => store.uploadMode;

  /// The files the user uploaded, oldest first.
  List<String> get uploadedFiles => List.unmodifiable(store.uploadedFiles);

  /// Uploaded files grouped by folder, for the analysis screen's per-folder progress:
  /// in upload mode these stand in for the folders that would otherwise be walked.
  List<ScanRoot> get uploadRoots {
    final dirs = <String>{for (final f in store.uploadedFiles) p.dirname(f)};
    return [for (final d in dirs) ScanRoot(d, p.basename(d).isEmpty ? d : p.basename(d), userAdded: true)];
  }

  /// The folders a background run reports its progress by.
  List<ScanRoot> get _readRoots => store.uploadMode ? uploadRoots : roots;

  /// Phones hand over a temporary copy of each picked file, which the system may clear:
  /// uploads are kept in the app's own folder there. Desktops read files where they are.
  static bool get _copiesUploads => Platform.isAndroid || Platform.isIOS;
  Directory? _uploadDir;

  Future<Directory> _uploads() async {
    final d = _uploadDir ??= Directory(p.join((await getApplicationSupportDirectory()).path, 'uploads'));
    await d.create(recursive: true);
    return d;
  }

  bool _isOwnCopy(String path) => _uploadDir != null && p.isWithin(_uploadDir!.path, path);

  /// Opens the system file picker: several files of any type. Returns the paths picked
  /// (none when cancelled), without uploading them yet – see [useUploads], [addUploads].
  Future<List<String>> pickFiles() async {
    final FilePickerResult? r;
    try {
      r = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.any,
        dialogTitle: 'Choose files to analyse',
      );
    } catch (_) {
      return const [];
    }
    if (r == null) return const [];
    return [
      for (final f in r.files)
        if (f.path != null) p.normalize(f.path!),
    ];
  }

  /// Intro screen, upload mode: the index becomes just these files. The analysis screen
  /// that opens next ([analyse]) reads them.
  Future<void> useUploads(List<String> paths) async {
    await indexer.cancel();
    store.uploadMode = true;
    watcher.stop();
    // Only uploaded files are searched: whatever an earlier analysis found goes.
    store.files.clear();
    engine.clear();
    _forgetTypes();
    store.uploadedFiles.clear();
    await _connect(paths);
    revision++;
    await store.save();
    notifyListeners();
  }

  /// Search page: uploads more files and reads them in the background straight away.
  /// Returns how many were new.
  Future<int> addUploads(List<String> paths) async {
    final added = await _connect(paths);
    if (added.isEmpty) return 0;
    var needRun = false;
    for (final f in added) {
      if (!f.isPending) continue;
      if (indexer.enqueue(f)) {
        _fresh.add(f);
      } else {
        needRun = true;
      }
    }
    if (needRun && !indexer.isRunning) startBackground();
    _typesStale = true;
    revision++;
    unawaited(store.save());
    notifyListeners();
    return added.length;
  }

  /// Adds [paths] to the uploads and to the index (by name now; contents once read).
  /// Files already uploaded, folders and files that can't be opened are left out.
  Future<List<IndexedFile>> _connect(List<String> paths) async {
    final out = <IndexedFile>[];
    if (_copiesUploads) await _uploads(); // where own copies live, for [_isOwnCopy]
    final known = store.uploadedFiles.toSet();
    for (final picked in paths) {
      if (known.contains(picked)) continue;
      final FileStat st;
      try {
        st = await FileStat.stat(picked);
      } catch (_) {
        continue;
      }
      if (st.type != FileSystemEntityType.file) continue;
      var path = picked;
      if (_copiesUploads && !_isOwnCopy(picked)) {
        try {
          path = await _copyIn(picked);
        } catch (_) {
          continue;
        }
      }
      if (!known.add(path)) continue;
      store.uploadedFiles.add(path);
      final ms = st.modified.millisecondsSinceEpoch;
      final old = store.files[path];
      if (old != null && old.size == st.size && old.modifiedMs == ms) {
        out.add(old); // already analysed (a file inside the searched folders)
        continue;
      }
      final f = IndexedFile(path: path, size: st.size, modifiedMs: ms);
      if (!(hasExtractableText(f.ext) || isOcrCandidate(f.ext) || isReadableVideo(f.ext, f.size))) {
        f.status = IndexStatus.nameOnly; // found by name: nothing inside can be read
      }
      store.files[path] = f;
      engine.upsert(f, contentTf: const {});
      out.add(f);
    }
    if (_copiesUploads) {
      try {
        await FilePicker.platform.clearTemporaryFiles(); // the picker's copies: kept in ours now
      } catch (_) {}
    }
    if (out.isNotEmpty) store.dirty = true;
    return out;
  }

  /// Copies a picked file into the app's uploads folder, under a name not taken yet.
  Future<String> _copyIn(String src) async {
    final dir = await _uploads();
    final base = p.basenameWithoutExtension(src);
    final ext = p.extension(src);
    var dest = p.join(dir.path, p.basename(src));
    for (var n = 2; await File(dest).exists(); n++) {
      dest = p.join(dir.path, '$base ($n)$ext');
    }
    await File(src).copy(dest);
    return dest;
  }

  /// Is [path] inside a folder that is searched anyway (all-folders mode)?
  bool _inRoots(String path) => roots.any((r) => p.isWithin(r.path, path));

  /// Takes one uploaded file out of the uploads, and out of search unless it lies in a
  /// searched folder (all-folders mode).
  Future<void> removeUpload(String path) async {
    if (!store.uploadedFiles.remove(path)) return;
    if (_copiesUploads) await _uploads();
    _disconnect(path);
    _typesStale = true;
    revision++;
    unawaited(store.save());
    notifyListeners();
  }

  void _disconnect(String path) {
    if (store.uploadMode || !_inRoots(path)) {
      store.files.remove(path);
      engine.remove(path);
      store.dirty = true;
    }
    if (_isOwnCopy(path)) {
      unawaited(File(path).delete().then((_) {}, onError: (_) {}));
    }
  }

  /// Upload mode → all-folders mode: every uploaded file is disconnected (no longer
  /// searched) and the app goes back to the intro screen, where every folder can be
  /// analysed.
  Future<void> disconnectUploads() async {
    await indexer.cancel();
    backgroundProgress = null;
    if (_copiesUploads) await _uploads(); // so its own copies are known
    for (final path in List.of(store.uploadedFiles)) {
      _disconnect(path);
    }
    store
      ..uploadedFiles.clear()
      ..uploadMode = false
      ..analysing = false
      ..initialDone = false; // back to the intro screen
    _fresh.clear();
    _forgetTypes();
    _fullScanDone = false;
    revision++;
    await store.save();
    unawaited(_countTypes());
    notifyListeners();
  }

  /// The index was swapped for another one: no file type counts as analysed any more.
  void _forgetTypes() {
    _typeSession = false;
    _typesLeft.clear();
    readyTypes.clear();
    _everReady.clear();
    _typeList = const [];
    _searchable = const {};
    _typesStale = true;
  }

  @override
  void dispose() {
    _autoScanTimer?.cancel();
    _typesTimer?.cancel();
    _saveSoon?.cancel();
    unawaited(_typeReady.close());
    watcher.stop();
    super.dispose();
  }
}
