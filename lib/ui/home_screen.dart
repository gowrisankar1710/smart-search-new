import 'dart:math';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../core/file_types.dart';
import '../services/locations.dart';
import '../services/indexer.dart';
import '../services/recent_searches.dart';
import '../services/search_engine.dart';
import 'detail_panel.dart';
import 'category_status.dart';
import 'format.dart';
import 'motion.dart';
import 'result_tile.dart';
import 'settings_sheet.dart';
import 'theme.dart';
import 'uploads.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.controller});
  final AppController controller;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _query = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);

  /// Keywords added with Enter; the search runs on all of them together (files holding
  /// every keyword) when Enter is pressed again on the empty box – a double Enter.
  final List<String> _keywords = [];

  /// The query whose results are on screen: the keywords as last searched.
  String _active = '';

  /// The keywords of [_active]. Two or more search file names only (all of them, any order).
  List<String> _activeKeywords = const [];
  List<String>? get _nameKeywords => _activeKeywords.length >= 2 ? _activeKeywords : null;
  int _readyCount = 0; // file types ready at the last search – more ready: search again
  String? _under; // limit to one location
  String? _selected; // path of the result shown in the right panel
  SearchResult _result = SearchResult.empty;
  int _seenRevision = 0;

  AppController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    _seenRevision = c.revision;
    c.addListener(_onController);
    // Start the "time until search" clock once the screen is on display.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      c.enterSearchScreen();
      _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    c.removeListener(_onController);
    _refresh?.cancel();
    _remember?.cancel();
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onController() {
    // Another file type finished: its files join open searches.
    final ready = c.searchableTypes.length;
    final moreReady = ready != _readyCount;
    if (c.revision != _seenRevision || moreReady) {
      _seenRevision = c.revision;
      _readyCount = ready;
      if (_active.isNotEmpty) _scheduleRefresh();
      if (moreReady) setState(() {}); // ✓ marks
    }
  }

  /// Files read or changed while a search is open show up in it – but quietly, at most
  /// every [_refreshGap]: while files are being read the index changes many times a
  /// second, and re-running the search each time made the list flicker and typing lag.
  static const _refreshGap = Duration(seconds: 2);
  Timer? _refresh;

  void _scheduleRefresh() {
    _refresh ??= Timer(_refreshGap, () {
      _refresh = null;
      if (!mounted || _active.isEmpty) return;
      // A search still running sees the new files anyway.
      if (_searching) return _scheduleRefresh();
      _search(quiet: true);
    });
  }

  /// Enter with a word typed: the word joins the keyword list (no search). Enter on the
  /// empty box – the second Enter – searches every keyword. Nothing is ever opened from
  /// here: a file opens only with its Open button.
  void _onEnter() {
    final word = _query.text.trim();
    if (word.isNotEmpty) {
      _query.clear();
      setState(() {
        if (!_keywords.any((k) => k.toLowerCase() == word.toLowerCase())) _keywords.add(word);
      });
    } else if (_keywords.isNotEmpty) {
      _active = _keywords.join(' ');
      _activeKeywords = List.of(_keywords);
      _search();
      _rememberQuery();
    }
    _focus.requestFocus();
  }

  /// Backspace on the empty box takes back the last keyword.
  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyUpEvent &&
        e.logicalKey == LogicalKeyboardKey.backspace &&
        _query.text.isEmpty &&
        _keywords.isNotEmpty) {
      _removeKeyword(_keywords.length - 1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Removing a keyword does not search either; with none left the results go too.
  void _removeKeyword(int i) {
    setState(() => _keywords.removeAt(i));
    if (_keywords.isEmpty && _query.text.trim().isEmpty) _clear();
    _focus.requestFocus();
  }

  /// A search counts as made once it is run with Enter or picked from recent searches.
  Timer? _remember;
  void _rememberQuery() {
    _remember?.cancel();
    if (_active.isNotEmpty) c.recent.add(_active);
  }

  void _useRecent(String q) {
    _query.clear();
    setState(() {
      _keywords
        ..clear()
        ..addAll(q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty));
      _active = _keywords.join(' ');
      _activeKeywords = List.of(_keywords);
    });
    _search();
    c.recent.add(q);
    _focus.requestFocus();
  }

  int _gen = 0; // bumps on every new query; older runs see it and stop
  bool _searching = false;

  // The first results of a new search come in one after another ([Entrance]); a quiet
  // refresh of the same search, or scrolling, shows them at once.
  int _queryGen = 0; // bumps on searches the user started, not on quiet refreshes
  int _shownGen = -1;
  DateTime _shownAt = DateTime(0);

  /// [quiet]: a refresh for files read meanwhile, not something the user typed – the
  /// list on screen stays as it is (no spinner, no half-finished list) and is replaced
  /// only if the finished search found something different.
  Future<void> _search({bool quiet = false}) async {
    final gen = ++_gen;
    void show(SearchResult r) {
      if (!mounted || gen != _gen) return;
      setState(() {
        if (!quiet && _shownGen != gen && r.hits.isNotEmpty) {
          _shownGen = gen;
          _shownAt = DateTime.now();
        }
        _result = r;
        if (_selected != null && !r.hits.any((h) => h.file.path == _selected)) _selected = null;
      });
    }

    if (!quiet) {
      _queryGen++;
      setState(() => _searching = true);
      if (_active.isNotEmpty) c.searchBegan();
    }
    final searchable = c.searchableTypes;
    _readyCount = searchable.length;
    final r = await c.engine.findAsync(
      _active,
      keywords: _nameKeywords,
      under: _under,
      exts: searchable, // types still being analysed are left out until they are ready
      cancelled: () => !mounted || gen != _gen,
      onPartial: quiet ? null : show,
    );
    if (r == null || !mounted || gen != _gen) return;
    if (quiet) {
      if (!_sameHits(_result, r)) show(r);
      return;
    }
    show(r);
    setState(() => _searching = false);
    if (_active.isNotEmpty) c.searchFinished(r.took);
  }

  static bool _sameHits(SearchResult a, SearchResult b) {
    if (a.total != b.total || a.hits.length != b.hits.length) return false;
    for (var i = 0; i < a.hits.length; i++) {
      if (!identical(a.hits[i].file, b.hits[i].file)) return false;
    }
    return true;
  }

  void _clear() {
    _remember?.cancel();
    _refresh?.cancel();
    _refresh = null;
    _query.clear();
    _focus.requestFocus();
    // Only a half-typed word to clear: the rest of the page stays as it is.
    if (_keywords.isEmpty && _active.isEmpty && !_searching && _selected == null) return;
    _gen++;
    setState(() {
      _keywords.clear();
      _active = '';
      _activeKeywords = const [];
      _searching = false;
      _result = SearchResult.empty;
      _selected = null;
    });
  }

  void _setLocation(String? path) {
    setState(() => _under = path);
    if (_active.isNotEmpty) _search();
  }

  /// The search box says what can be searched, in one short line: the file types marked
  /// ✓ (fully analysed), counted – not named one by one. The count rises as types finish.
  String _hint() {
    if (_keywords.isNotEmpty) {
      return _keywords.join(' ') == _active ? 'Add a keyword' : 'Add a keyword · Enter to search';
    }
    final ready = c.searchableTypes.length;
    if (ready == 0) {
      if (c.uploadMode && c.uploadedFiles.isEmpty) return 'Upload files to search them';
      return c.uploadMode
          ? 'Analysing your uploaded files – search opens up type by type'
          : 'Analysing your files – search opens up type by type';
    }
    return ready == 1
        ? 'Type a keyword + Enter · Enter twice searches the type marked ✓'
        : 'Type a keyword + Enter · Enter twice searches the $ready types marked ✓';
  }

  // The type lists are built again only when the types change – not on every keystroke
  // or result update: the same widget object lets Flutter skip them.
  List<TypeCount>? _typesShown;
  Map<String, String> _etasShown = const {};
  IndexProgress? _progressShown;
  late Widget _panelTypes, _typeChips;
  void _syncTypeWidgets() {
    final types = c.fileTypes();
    // Same types, same progress: nothing to work out (thousands of types are common).
    if (identical(types, _typesShown) && identical(c.backgroundProgress, _progressShown)) return;
    _progressShown = c.backgroundProgress;
    final etas = _typeEstimates();
    if (identical(types, _typesShown) && _sameEtas(etas, _etasShown)) return;
    _typesShown = types;
    _etasShown = etas;
    _panelTypes = _PanelTypes(types: types, etas: etas);
    _typeChips = _TypeChipRow(types: types);
  }

  /// Each file type still being read, with its time: "3 min left" once its files are
  /// being read, "3 min" while it waits its turn. Rounded, so it changes calmly.
  Map<String, String> _typeEstimates() {
    final p = c.backgroundProgress;
    if (p == null) return const {};
    return {
      for (final t in p.types)
        if (!t.ready && t.total > 0)
          if (t.timeLeft != null && t.analysed > 0)
            t.ext: '${formatDuration(t.timeLeft!)} left'
          else if (t.estimate != null)
            t.ext: formatDuration(t.estimate!),
    };
  }

  static bool _sameEtas(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

  SearchHit? get _selectedHit {
    for (final h in _result.hits) {
      if (h.file.path == _selected) return h;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _clear},
        child: ListenableBuilder(
          listenable: c,
          builder: (context, _) => LayoutBuilder(builder: (context, box) {
            _syncTypeWidgets();
            final showSidebar = box.maxWidth >= 760;
            final showDetails = box.maxWidth >= 1100;
            final hasQuery = _active.isNotEmpty;
            return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (showSidebar)
                SizedBox(
                  width: 240,
                  child: _Sidebar(
                    controller: c,
                    under: _under,
                    onLocation: _setLocation,
                  ),
                ),
              Expanded(child: _center(context, hasQuery, showSidebar, showDetails)),
              if (showDetails)
                SizedBox(
                  width: 340,
                  child: DetailPanel(
                    hit: _selectedHit,
                    controller: c,
                    types: _panelTypes,
                  ),
                ),
            ]);
          }),
        ),
      ),
    );
  }

  Widget _center(BuildContext context, bool hasQuery, bool showSidebar, bool showDetails) {
    final stats = c.stats;
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!showSidebar) _CompactHeader(controller: c),
            Padding(
              padding: EdgeInsets.fromLTRB(24, showSidebar ? 28 : 4, 24, 0),
              child: _SearchField(
                hint: _hint(),
                controller: _query,
                focus: _focus,
                onSubmitted: _onEnter,
                onClear: _clear,
                keywords: _keywords,
                onRemoveKeyword: _removeKeyword,
              ),
            ),
            _TimingStrip(controller: c),
            if (hasQuery) ReadingProgressCard(controller: c),
            CategoryLine(controller: c),
            if (!showSidebar && hasQuery) ...[
              const SizedBox(height: 12),
              _typeChips,
            ],
            if (hasQuery) _ResultSummary(result: _result, query: _active, nameKeywords: _nameKeywords, searching: _searching),
            Expanded(
              // Each state of the page cross-fades into the next.
              child: StateFade(
                child: !hasQuery
                    ? SingleChildScrollView(
                        key: const ValueKey('start'),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          // Narrow screens: the uploaded files (wide ones show them in the sidebar).
                          if (!showSidebar && (c.uploadMode || c.uploadedFiles.isNotEmpty))
                            _UploadsCard(controller: c),
                          _RecentSearches(recent: c.recent, onUse: _useRecent),
                          // Never an empty page: while the file types are being counted
                          // (just after the scan) say so; with no recent searches, what to do.
                          _StartHint(recent: c.recent, preparing: c.fileTypes().isEmpty),
                        ]),
                      )
                    : _result.hits.isEmpty
                        ? (_searching
                            ? const SkeletonResults(key: ValueKey('loading'))
                            : KeyedSubtree(
                                key: const ValueKey('none'),
                                child: _NoResults(query: _active, pending: c.showReading ? stats.pending : 0)))
                        : ListView.builder(
                            key: const ValueKey('results'),
                            padding: const EdgeInsets.fromLTRB(24, 2, 24, 24),
                            itemCount: _result.hits.length,
                            itemBuilder: (_, i) {
                              final h = _result.hits[i];
                              return Entrance(
                                key: ValueKey((_queryGen, h.file.path)),
                                index: i,
                                // Only the first screenful, just after the results arrived.
                                play: i < 10 && DateTime.now().difference(_shownAt).inMilliseconds < 400,
                                child: ResultTile(
                                  hit: h,
                                  selected: h.file.path == _selected,
                                  // Selecting shows the details; only the Open button opens.
                                  onSelect: () {
                                    _rememberQuery();
                                    setState(() => _selected = h.file.path);
                                  },
                                ),
                              );
                            },
                          ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ sidebar

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.controller,
    required this.under,
    required this.onLocation,
  });
  final AppController controller;
  final String? under;
  final ValueChanged<String?> onLocation;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final c = controller;
    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        border: Border(right: BorderSide(color: cs.outlineVariant)),
      ),
      child: SafeArea(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
            child: Row(children: [
              const _Logo(),
              const SizedBox(width: 10),
              const AppName(size: 21),
            ]),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              // Upload mode searches no folders: only the uploaded files.
              children: c.uploadMode ? [UploadedFilesPanel(controller: c, dense: true)] : _locations(context),
            ),
          ),
          _StatusCard(controller: c),
        ]),
      ),
    );
  }

  List<Widget> _locations(BuildContext context) {
    final c = controller;
    return [
      const _SideLabel('Locations'),
      _SideItem(
        icon: Icons.public_rounded,
        label: 'Everywhere',
        selected: under == null,
        onTap: () => onLocation(null),
      ),
      for (final ScanRoot r in c.roots)
        _SideItem(
          icon: r.userAdded ? Icons.folder_special_outlined : Icons.folder_outlined,
          label: r.label,
          tooltip: friendlyPath(r.path),
          selected: under == r.path,
          onTap: () => onLocation(r.path),
        ),
      _SideItem(
        icon: Icons.add_rounded,
        label: 'Add folder',
        muted: true,
        onTap: () async {
          final root = await c.pickAndAddFolder();
          if (root != null && context.mounted) await openAnalysis(context, c, only: [root]);
        },
      ),
      if (c.uploadedFiles.isEmpty)
        _SideItem(
          icon: Icons.upload_file_rounded,
          label: 'Upload files',
          muted: true,
          onTap: () => showUploadDialog(context, c),
        )
      else ...[
        const SizedBox(height: 14),
        UploadedFilesPanel(controller: c, dense: true),
      ],
    ];
  }
}

class _SideLabel extends StatelessWidget {
  const _SideLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
      child: Text(text.toUpperCase(),
          style: TextStyle(fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
    );
  }
}

class _SideItem extends StatelessWidget {
  const _SideItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.selected = false,
    this.muted = false,
    this.tooltip,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final bool muted;
  final String? tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final fg = selected ? cs.primary : (muted ? cs.onSurfaceVariant : cs.onSurface);
    final item = Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected ? Colors.white : Colors.transparent,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: onTap,
          hoverColor: Colors.white.withValues(alpha: 0.7),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: selected
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(9),
                    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 6, offset: const Offset(0, 1))],
                  )
                : null,
            child: Row(children: [
              Icon(icon, size: 18, color: fg),
              const SizedBox(width: 10),
              Expanded(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: fg,
                    )),
              ),
            ]),
          ),
        ),
      ),
    );
    return tooltip == null ? item : Tooltip(message: tooltip!, child: item);
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final s = controller.stats;
    final reading = controller.showReading;
    return Container(
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(children: [
        if (reading)
          SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.8, color: cs.primary))
        else
          Container(
            width: 9,
            height: 9,
            decoration: const BoxDecoration(color: Brand.teal, shape: BoxShape.circle),
          ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${formatCount(s.total)} files', style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
            Text(
              reading ? _readingLine(controller, s.pending) : 'All read',
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ]),
        ),
        IconButton(
          tooltip: 'Settings',
          icon: Icon(Icons.settings_outlined, size: 20, color: cs.onSurfaceVariant),
          onPressed: () => showSettingsSheet(context, controller),
        ),
      ]),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        gradient: Brand.gradient,
        borderRadius: BorderRadius.circular(9),
      ),
      child: const Icon(Icons.search_rounded, color: Colors.white, size: 18),
    );
  }
}

/// Narrow windows / phones: no sidebar, so a slim header with status + settings.
class _CompactHeader extends StatelessWidget {
  const _CompactHeader({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final s = controller.stats;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 12, 12),
      child: Row(children: [
        const _Logo(),
        const SizedBox(width: 10),
        const AppName(size: 21),
        const Spacer(),
        Text(controller.showReading ? _readingLine(controller, s.pending) : '${formatCount(s.total)} files',
            style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant)),
        IconButton(
          tooltip: 'Upload files',
          icon: Icon(Icons.upload_file_rounded, color: cs.onSurfaceVariant),
          onPressed: () => showUploadDialog(context, controller),
        ),
        IconButton(
          tooltip: 'Settings',
          icon: Icon(Icons.settings_outlined, color: cs.onSurfaceVariant),
          onPressed: () => showSettingsSheet(context, controller),
        ),
      ]),
    );
  }
}

/// Narrow screens: the uploaded files above recent searches (wide screens: the sidebar).
class _UploadsCard extends StatelessWidget {
  const _UploadsCard({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(24, 16, 24, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: UploadedFilesPanel(controller: controller),
    );
  }
}

// ------------------------------------------------------------------ search field

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.hint,
    required this.controller,
    required this.focus,
    required this.onSubmitted,
    required this.onClear,
    required this.keywords,
    required this.onRemoveKeyword,
  });
  final List<String> keywords;
  final ValueChanged<int> onRemoveKeyword;
  final String hint;
  final TextEditingController controller;
  final FocusNode focus;
  final VoidCallback onSubmitted;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(14),
      borderSide: BorderSide(color: cs.outlineVariant),
    );
    return LayoutBuilder(builder: (context, box) => DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        boxShadow: [BoxShadow(color: Brand.blue.withValues(alpha: 0.06), blurRadius: 18, offset: const Offset(0, 6))],
      ),
      child: TextField(
        controller: controller,
        focusNode: focus,
        autofocus: !(Platform.isAndroid || Platform.isIOS),
        textInputAction: TextInputAction.search,
        // No onChanged: typing only edits the keyword being written (nothing is searched
        // until Enter twice), so a keystroke redraws this box and never the whole page.
        onSubmitted: (_) => onSubmitted(),
        onEditingComplete: () {}, // keep focus after Enter: keywords are added one by one
        style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w500),
        cursorWidth: 1.6,
        decoration: InputDecoration(
          hintText: hint,
          hintMaxLines: 1,
          hintStyle: tt.titleMedium?.copyWith(color: cs.onSurfaceVariant.withValues(alpha: 0.65)),
          // The keywords added so far sit in the box, before the one being typed.
          prefixIcon: Padding(
            padding: const EdgeInsets.only(left: 16, right: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.search_rounded, color: cs.primary),
              const SizedBox(width: 2),
              if (keywords.isNotEmpty)
                ConstrainedBox(
                  // Room is kept for typing (icons + ~160 px); older keywords scroll
                  // away to the left.
                  constraints: BoxConstraints(maxWidth: max(0, min(box.maxWidth * 0.6, box.maxWidth - 260))),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    reverse: true,
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      for (var i = 0; i < keywords.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: InputChip(
                            label: Text(keywords[i]),
                            onDeleted: () => onRemoveKeyword(i),
                            deleteButtonTooltipMessage: 'Remove',
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            labelStyle: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                            backgroundColor: cs.primary.withValues(alpha: 0.08),
                            side: BorderSide.none,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                        ),
                    ]),
                  ),
                ),
              const SizedBox(width: 8),
            ]),
          ),
          prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
          suffixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
          suffixIcon: ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (_, v, __) => v.text.isEmpty && keywords.isEmpty
                ? const SizedBox.shrink()
                : IconButton(
                    tooltip: 'Clear (Esc)',
                    icon: Icon(Icons.close_rounded, size: 20, color: cs.onSurfaceVariant),
                    onPressed: onClear,
                  ),
          ),
          filled: true,
          fillColor: Colors.white,
          contentPadding: const EdgeInsets.symmetric(vertical: 18),
          border: border,
          enabledBorder: border,
          focusedBorder: border.copyWith(borderSide: BorderSide(color: cs.primary, width: 1.5)),
        ),
      ),
    ));
  }
}

// ------------------------------------------------------------------ timing

/// "Indexed in 42.1 s · On Search 0:07 – waiting for your search" (live), then
/// "Search began 3.2 s after opening · took 12 ms".
class _TimingStrip extends StatefulWidget {
  const _TimingStrip({required this.controller});
  final AppController controller;

  @override
  State<_TimingStrip> createState() => _TimingStripState();
}

class _TimingStripState extends State<_TimingStrip> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(milliseconds: 200), (_) {
      // Repaint only while the clock runs or background reading changes the numbers.
      final c = widget.controller;
      if (mounted && (c.waitingForSearch || c.backgroundProgress != null)) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final c = widget.controller;
    final t = c.timing;
    final style = tt.labelSmall?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]);
    final strong = TextStyle(color: cs.onSurface, fontWeight: FontWeight.w700);

    Widget item(IconData icon, List<InlineSpan> spans, {String? tooltip}) {
      final w = Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: cs.primary),
        const SizedBox(width: 4),
        Text.rich(TextSpan(style: style, children: spans)),
      ]);
      return tooltip == null ? w : Tooltip(message: tooltip, child: w);
    }

    final items = <Widget>[
      if (t.indexTime != null)
        item(Icons.timer_outlined, [
          const TextSpan(text: 'Indexed in '),
          TextSpan(text: formatSeconds(t.indexTime!), style: strong),
        ], tooltip: t.indexAt == null ? null : 'Last indexing pass: ${formatDate(t.indexAt!)}'),
      if (c.waitingForSearch)
        item(Icons.hourglass_top_rounded, [
          const TextSpan(text: 'On Search '),
          TextSpan(text: formatSeconds(c.searchScreenElapsed), style: strong),
          const TextSpan(text: ' · waiting for your search'),
        ])
      else if (t.waitBeforeSearch != null) ...[
        item(Icons.hourglass_bottom_rounded, [
          const TextSpan(text: 'Search began '),
          TextSpan(text: formatSeconds(t.waitBeforeSearch!), style: strong),
          const TextSpan(text: ' after opening'),
        ], tooltip: 'Time from entering the Search screen until the search started'),
        if (t.searchTook != null)
          item(Icons.bolt_rounded, [
            const TextSpan(text: 'took '),
            TextSpan(text: formatMillis(t.searchTook!), style: strong),
          ]),
      ],
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 10, 28, 0),
      child: Wrap(spacing: 14, runSpacing: 4, children: items),
    );
  }
}

// ------------------------------------------------------------------ file types found

/// ✓ for a file type that is fully analysed; while it is analysed, how far it has got:
/// a small ring and "42%". No percentage on ✓ types.
class _TypeMark extends StatelessWidget {
  const _TypeMark({required this.type});
  final TypeCount type;

  /// Share of this type's files analysed, 0–99 until every file is (100 is the ✓).
  static int percentOf(TypeCount t) =>
      (t.fraction * 100).floor().clamp(0, 99);

  @override
  Widget build(BuildContext context) {
    final t = type;
    if (t.ready) return const Icon(Icons.check_circle_rounded, size: 16, color: Brand.teal);
    final cs = Theme.of(context).colorScheme;
    final pct = percentOf(t);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text('$pct%',
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: cs.primary,
                fontWeight: FontWeight.w800,
                fontFeatures: const [FontFeature.tabularFigures()],
              )),
      const SizedBox(width: 5),
      SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(
          value: pct / 100,
          strokeWidth: 2,
          color: cs.primary,
          backgroundColor: cs.outlineVariant,
        ),
      ),
    ]);
  }
}

/// One file type found on this computer, as a plain row: icon, ".pdf", file count, and
/// ✓ when fully analysed. Types still being analysed are dimmed and show their %.
/// Nothing to click: the search covers every type marked ✓ by itself.
class _TypeRow extends StatelessWidget {
  const _TypeRow({required this.type, required this.count, this.compact = false, this.eta});
  final TypeCount type;
  final int count;

  /// Its time while still being read: "3 min left", or "3 min" while waiting. Full rows only.
  final String? eta;

  /// A chip in a scrolling row (narrow windows) rather than a full-width line.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final t = type;
    // Types still being analysed are dimmed – all but their percentage, kept easy to read.
    Widget dim(Widget w) => t.ready ? w : Opacity(opacity: 0.45, child: w);
    final row = Row(mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max, children: [
      dim(Icon(t.kind.icon, size: compact ? 16 : 18, color: t.kind.color)),
      SizedBox(width: compact ? 6 : 10),
      if (compact)
        dim(Text(typeLabel(t.ext), style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700)))
      else
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            dim(Text(typeLabel(t.ext),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w500))),
            if (!t.ready && eta != null)
              Text(eta!,
                  maxLines: 1,
                  softWrap: false,
                  style: tt.labelSmall?.copyWith(
                    color: cs.primary,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  )),
          ]),
        ),
      const SizedBox(width: 6),
      if (count > 0)
        dim(Text(formatCount(count),
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant, fontWeight: FontWeight.w600))),
      const SizedBox(width: 6),
      _TypeMark(type: t),
    ]);
    final body = compact
        ? Container(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: row,
          )
        : Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: row);
    return body;
  }
}

/// Right-hand panel (where the tips were): every file type found on this computer, ✓ when
/// fully analysed and searchable, dimmed while still being analysed. A lazy sliver list.
class _PanelTypes extends StatelessWidget {
  const _PanelTypes({required this.types, this.etas = const {}});
  final List<TypeCount> types;

  /// Time per file type still being read (see [_HomeScreenState._typeEstimates]).
  final Map<String, String> etas;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    if (types.isEmpty) {
      return SliverToBoxAdapter(
        child: Row(children: [
          SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.6, color: cs.primary)),
          const SizedBox(width: 8),
          Expanded(child: Text('Preparing results…', style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant))),
        ]),
      );
    }
    final ready = types.where((t) => t.ready).length;
    // A sliver: only the rows on screen are built – a computer can have thousands of
    // types, and building every row each second (as times change) froze the panel.
    return SliverList.builder(
      itemCount: types.length + 1,
      itemBuilder: (_, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text('$ready of ${types.length} fully analysed',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
          );
        }
        final t = types[i - 1];
        return _TypeRow(type: t, count: t.total, eta: etas[t.ext]);
      },
    );
  }
}

/// Narrow windows (no right panel), while searching: the file types in one scrolling row.
class _TypeChipRow extends StatelessWidget {
  const _TypeChipRow({required this.types});
  final List<TypeCount> types;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 36,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        scrollDirection: Axis.horizontal,
        itemCount: types.length,
        separatorBuilder: (_, __) => const SizedBox(width: 6),
        itemBuilder: (_, i) => _TypeRow(type: types[i], count: types[i].total, compact: true),
      ),
    );
  }
}

class _ResultSummary extends StatelessWidget {
  const _ResultSummary({required this.result, required this.query, this.nameKeywords, required this.searching});
  final List<String>? nameKeywords;
  final SearchResult result;
  final String query;
  final bool searching;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    if (result.total == 0 && result.allKinds == 0) return const SizedBox(height: 12);
    final n = formatCount(result.total);
    final files = result.total == 1 ? 'file' : 'files';
    final style = tt.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final strong = TextStyle(color: cs.onSurface, fontWeight: FontWeight.w600);

    return Padding(
      padding: const EdgeInsets.fromLTRB(26, 18, 26, 10),
      child: Row(children: [
        if (searching)
          SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.6, color: cs.primary))
        else
          const Icon(Icons.check_circle_rounded, size: 15, color: Brand.teal),
        const SizedBox(width: 6),
        Expanded(
          child: Text.rich(
            TextSpan(
              style: style,
              children: nameKeywords != null
                  ? [
                      TextSpan(text: '$n $files', style: strong),
                      const TextSpan(text: ' contain '),
                      for (var i = 0; i < nameKeywords!.length; i++) ...[
                        if (i > 0) const TextSpan(text: ' + '),
                        TextSpan(text: '“${nameKeywords![i]}”', style: strong),
                      ],
                    ]
                  : result.exact
                  ? [
                      TextSpan(text: '$n $files', style: strong),
                      const TextSpan(text: ' contain '),
                      TextSpan(text: '“$query”', style: strong),
                    ]
                  : [
                      const TextSpan(text: 'No exact match for '),
                      TextSpan(text: '“$query”', style: strong),
                      TextSpan(text: ' · showing $n closest $files'),
                    ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        Text(searching ? 'Searching…' : '${result.took.inMilliseconds} ms',
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
      ]),
    );
  }
}

// ------------------------------------------------------------------ empty states

class _NoResults extends StatelessWidget {
  const _NoResults({required this.query, required this.pending});
  final String query;
  final int pending;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.search_off_rounded, size: 40, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
          const SizedBox(height: 14),
          Text('No file contains “$query”',
              style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600), textAlign: TextAlign.center),
          const SizedBox(height: 6),
          Text(
            pending > 0
                ? 'Still reading ${formatCount(pending)} files – results may appear shortly.'
                : 'Only exact text is matched – check the spelling, try fewer words, or add a folder.',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ]),
      ),
    );
  }
}

// ------------------------------------------------------------------ recent searches

/// The last searches, newest first: tap one to search it again, × to forget it.
/// Hidden until there is one.
/// The empty Search page: "Preparing results…" until the file types are counted, then
/// a short hint when there are no recent searches to show.
class _StartHint extends StatelessWidget {
  const _StartHint({required this.recent, required this.preparing});
  final RecentSearches recent;
  final bool preparing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: recent,
      builder: (context, _) {
        if (!preparing && recent.items.isNotEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(24, 56, 24, 0),
          child: Column(children: [
            if (preparing)
              Pulse(child: Icon(Icons.manage_search_rounded, size: 40, color: cs.primary.withValues(alpha: 0.7)))
            else
              Icon(Icons.manage_search_rounded, size: 40, color: cs.primary.withValues(alpha: 0.7)),
            const SizedBox(height: 14),
            Text(preparing ? 'Preparing results…' : 'Search your files',
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(
              preparing
                  ? 'Getting the analysed file types ready to search'
                  : 'Type a keyword and press Enter, then Enter again to search',
              textAlign: TextAlign.center,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ]),
        );
      },
    );
  }
}

class _RecentSearches extends StatelessWidget {
  const _RecentSearches({required this.recent, required this.onUse});
  final RecentSearches recent;
  final ValueChanged<String> onUse;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: recent,
      builder: (context, _) {
        final items = recent.items;
        if (items.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(24, 22, 24, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Padding(
                padding: const EdgeInsets.only(left: 2),
                child: Text('RECENT SEARCHES',
                    style: TextStyle(
                        fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
              ),
              const Spacer(),
              TextButton(
                onPressed: recent.clear,
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                child: const Text('Clear'),
              ),
            ]),
            const SizedBox(height: 4),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final q in items)
                InputChip(
                  avatar: Icon(Icons.history_rounded, size: 16, color: cs.onSurfaceVariant),
                  label: Text(q, overflow: TextOverflow.ellipsis),
                  tooltip: 'Search “$q” again',
                  onPressed: () => onUse(q),
                  onDeleted: () => recent.remove(q),
                  deleteButtonTooltipMessage: 'Remove from recent searches',
                  deleteIcon: const Icon(Icons.close_rounded, size: 16),
                  backgroundColor: Colors.white,
                  side: BorderSide(color: cs.outlineVariant),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
            ]),
          ]),
        );
      },
    );
  }
}

/// "Reading · 1,240 files": only how many are still being read. The time per file type
/// is in the file-type list instead.
String _readingLine(AppController c, int pending) {
  final p = c.backgroundProgress;
  return 'Reading · ${formatCount(p?.remaining ?? pending)} files';
}
