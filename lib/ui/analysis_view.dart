import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../core/file_types.dart';
import '../services/indexer.dart';
import 'format.dart';
import 'theme.dart';

const _brand = Brand.blue;
const _accent = Brand.teal;
const _green = Brand.teal;

/// Live view of the analysis: overall ring, step tracker, exact counters, progress per
/// file type (.pdf, .docx… across every folder and drive), summary.
class AnalysisView extends StatefulWidget {
  const AnalysisView({super.key, required this.start, required this.onContinue, this.previous, this.footnote});

  final Future<IndexSummary> Function(void Function(IndexProgress) onProgress) start;
  final VoidCallback onContinue;

  /// Timings from before this run (last search visit), shown in the timer card.
  final TimingSnapshot? previous;

  /// Replaces the default line under the running analysis.
  final String? footnote;

  @override
  State<AnalysisView> createState() => _AnalysisViewState();
}

class _AnalysisViewState extends State<AnalysisView> {
  final _clock = Stopwatch()..start();
  IndexProgress? _p;
  IndexSummary? _summary;
  Object? _error;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted) setState(() {});
    });
    widget.start((p) {
      if (mounted) setState(() => _p = p);
    }).then((s) {
      _finish();
      if (mounted) setState(() => _summary = s);
    }).catchError((Object e) {
      _finish();
      if (mounted) setState(() => _error = e);
    });
  }

  void _finish() {
    _ticker?.cancel();
    _clock.stop();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _Backdrop(
      child: LayoutBuilder(builder: (context, box) {
        // Desktop windows: side by side, everything on screen at once – no scrolling.
        // Narrow screens (phones): one column that scrolls.
        final wide = box.maxWidth >= 860 && box.maxHeight >= 460;
        final child = _error != null
            ? _ErrorBody(error: _error!, onContinue: widget.onContinue)
            : _summary != null
                ? _DoneBody(
                    summary: _summary!,
                    types: _p?.types ?? const [],
                    previous: widget.previous,
                    onContinue: widget.onContinue,
                    wide: wide,
                  )
                : _RunningBody(progress: _p, elapsed: _clock.elapsed, footnote: widget.footnote, wide: wide);
        final card = _Card(
          compact: wide,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 350),
            switchInCurve: Curves.easeOutCubic,
            transitionBuilder: (c, a) => FadeTransition(
              opacity: a,
              child: ScaleTransition(scale: Tween(begin: 0.98, end: 1.0).animate(a), child: c),
            ),
            child: child,
          ),
        );
        if (wide) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: SizedBox(
                width: math.min(box.maxWidth - 48, 1180),
                height: math.min(box.maxHeight - 48, 720),
                child: card,
              ),
            ),
          );
        }
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 520), child: card),
          ),
        );
      }),
    );
  }
}

// ------------------------------------------------------------------ running

class _RunningBody extends StatelessWidget {
  const _RunningBody({required this.progress, required this.elapsed, this.footnote, this.wide = false});
  final IndexProgress? progress;
  final Duration elapsed;
  final String? footnote;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final p = progress;
    final reading = p?.phase == IndexPhase.analysing || p?.phase == IndexPhase.done;
    final frac = reading ? _typesFraction(p!) : 0.0;
    final analysed = p?.rootsAnalysed ?? 0;
    final types = p?.types ?? const <TypeProgress>[];
    final step = switch (p?.phase) {
      IndexPhase.analysing => 1,
      IndexPhase.done => 2,
      _ => 0,
    };
    // Scan done, first file not read yet: say what is happening instead of standing still.
    final preparing = p?.preparing ?? false;
    final headline = preparing
        ? 'Preparing results…'
        : switch (step) {
            0 => 'Finding files by type',
            1 => 'Analysing type by type',
            _ => 'Wrapping up',
          };

    final note = Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      Icon(Icons.info_outline_rounded, size: 14, color: cs.onSurfaceVariant),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          footnote ??
              'Search opens as soon as the first file type is fully analysed. The others carry on in the background and get a ✓ when ready.',
          textAlign: TextAlign.center,
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
      ),
    ]);
    return _Split(
      key: const ValueKey('running'),
      wide: wide,
      right: wide
          ? _TypePanel(types: types, scanning: !reading, fraction: frac)
          : types.isEmpty
              ? null
              : _TypeList(types: types, scanning: !reading),
      footer: note,
      left: [
        _Ring(
          // While scanning there is no total yet: an empty ring with the exact count.
          value: frac,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(
              reading ? '${(frac * 100).floor()}%' : formatCount(p?.scanned ?? 0),
              style: tt.displaySmall?.copyWith(
                fontWeight: FontWeight.w800,
                letterSpacing: -1,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              reading ? '${formatCount(analysed)} files analysed' : 'files scanned',
              style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
          ]),
        ),
        const SizedBox(height: 22),
        Text(headline, style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3)),
        const SizedBox(height: 10),
        _Pill(
          icon: Icons.timer_outlined,
          text: 'Indexing time  ${formatSeconds(elapsed)}',
        ),
        const SizedBox(height: 8),
        Text(
          'Everything stays on this device',
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 22),
        _Steps(active: step),
        const SizedBox(height: 22),
        _PerfGrid(progress: p, analysed: analysed, reading: reading),
        const SizedBox(height: 16),
        _CurrentType(
          types: types,
          scanning: !reading,
          scanned: p?.scanned ?? 0,
          preparing: preparing ? (p!.prepDone, p.prepTotal) : null,
        ),
      ],
    );
  }
}

/// Wide: [left] column beside [right] panel, nothing scrolls (the left side shrinks to
/// fit a short window). Narrow: one column, [right] below [left].
class _Split extends StatelessWidget {
  const _Split({super.key, required this.wide, required this.left, this.right, this.footer});
  final bool wide;
  final List<Widget> left;
  final Widget? right;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    if (!wide) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        ...left,
        if (right != null) ...[const SizedBox(height: 20), right!],
        if (footer != null) ...[const SizedBox(height: 18), footer!],
      ]);
    }
    const leftWidth = 360.0;
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        width: leftWidth,
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: SizedBox(
              width: leftWidth,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                ...left,
                if (footer != null) ...[const SizedBox(height: 16), footer!],
              ]),
            ),
          ),
        ),
      ),
      Container(
        width: 1,
        margin: const EdgeInsets.symmetric(horizontal: 28),
        color: Theme.of(context).colorScheme.outlineVariant,
      ),
      Expanded(child: right ?? const SizedBox()),
    ]);
  }
}

/// Where a file type stands in this run.
enum _TypeState { found, ready, reading, waiting, later }

_TypeState _stateOf(TypeProgress t, {bool scanning = false}) {
  if (scanning) return _TypeState.found; // no totals yet: just how many files so far
  if (t.total == 0) return _TypeState.later; // videos: read by the background run
  if (t.ready) return _TypeState.ready;
  return t.analysed > 0 ? _TypeState.reading : _TypeState.waiting;
}

/// Before the first file is found: a calm empty state with the counts so far.
class _ScanSummary extends StatelessWidget {
  const _ScanSummary({required this.types});
  final List<TypeProgress> types;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final files = types.fold(0, (n, t) => n + t.files);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.travel_explore_rounded, size: 40, color: _brand.withValues(alpha: 0.8)),
          const SizedBox(height: 14),
          Text('Finding your files', style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            'Looking in Desktop, Documents, Downloads and every other folder and drive.',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 20),
          Row(children: [
            _Figure(value: files, label: 'files found'),
            const SizedBox(width: 10),
            _Figure(value: types.length, label: 'file types'),
          ]),
        ]),
      ),
    );
  }
}

class _Figure extends StatelessWidget {
  const _Figure({required this.value, required this.label});
  final int value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(children: [
          Text(formatCount(value),
              style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w800, fontFeatures: const [FontFeature.tabularFigures()])),
          const SizedBox(height: 2),
          Text(label, textAlign: TextAlign.center, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}

/// Wide layout: every file type (.pdf, .docx…) as a tile in a grid, under an overall bar.
/// The first row never scrolls away: the types being read now, then the ones just done.
/// (One notch of a Windows mouse wheel moves the grid by exactly one row, so a scrolled
/// list looked unscrolled and .docx / .xlsx seemed to be missing.) The others follow in
/// reading order, with a scrollbar that is always visible.
class _TypePanel extends StatefulWidget {
  const _TypePanel({required this.types, required this.scanning, required this.fraction});
  final List<TypeProgress> types;
  final bool scanning;
  final double fraction;

  @override
  State<_TypePanel> createState() => _TypePanelState();
}

class _TypePanelState extends State<_TypePanel> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  static const _gap = 8.0, _tileHeight = 72.0, _barRoom = 14.0;

  /// The types for the fixed row, at most [columns], in reading order.
  static Set<TypeProgress> _pinned(List<TypeProgress> types, int columns) {
    final reading = <TypeProgress>[], ready = <TypeProgress>[];
    for (final t in types) {
      final s = _stateOf(t);
      if (s == _TypeState.reading) reading.add(t);
      if (s == _TypeState.ready) ready.add(t);
    }
    return {...reading, ...ready.reversed}.take(columns).toSet();
  }

  Widget _grid(bool scanning) => LayoutBuilder(builder: (context, box) {
        final types = widget.types;
        final columns = math.max(1, ((box.maxWidth - _barRoom) / (280 + _gap)).ceil());
        final pinned = scanning ? const <TypeProgress>{} : _pinned(types, columns);
        final top = [for (final t in types) if (pinned.contains(t)) t];
        final rest = pinned.isEmpty ? types : [for (final t in types) if (!pinned.contains(t)) t];
        return Column(children: [
          if (top.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: _barRoom, bottom: _gap),
              child: SizedBox(
                height: _tileHeight,
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  for (var i = 0; i < columns; i++) ...[
                    if (i > 0) const SizedBox(width: _gap),
                    Expanded(child: i < top.length ? _TypeRow(type: top[i], compact: true) : const SizedBox()),
                  ],
                ]),
              ),
            ),
          Expanded(
            child: ScrollConfiguration(
              // Only the scrollbar below, not the platform's own as well.
              behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
              child: Scrollbar(
                controller: _scroll,
                thumbVisibility: true,
                child: GridView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.only(right: _barRoom),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisExtent: _tileHeight,
                    mainAxisSpacing: _gap,
                    crossAxisSpacing: _gap,
                  ),
                  itemCount: rest.length,
                  itemBuilder: (_, i) => _TypeRow(type: rest[i], scanning: scanning, compact: true),
                ),
              ),
            ),
          ),
        ]);
      });

  @override
  Widget build(BuildContext context) {
    final _TypePanel(:types, :scanning, :fraction) = widget;
    if (types.isEmpty) return _ScanSummary(types: types);
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final ready = types.where((t) => t.ready).length;
    final done = !scanning && fraction >= 1;
    final files = types.fold(0, (n, t) => n + t.files);
    final plural = types.length == 1 ? 'type' : 'types';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('File types', style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3)),
            const SizedBox(height: 2),
            Text(
              scanning
                  ? '${types.length} $plural · ${formatCount(files)} files found so far'
                  : '$ready of ${types.length} $plural ready to search',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ]),
        ),
        Text(
          scanning ? 'Scanning' : '${(fraction * 100).floor()}%',
          style: tt.titleLarge?.copyWith(
            fontWeight: FontWeight.w800,
            color: done ? _green : _brand,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ]),
      const SizedBox(height: 10),
      // While scanning there is no total yet: an empty track, not a bar that runs forever.
      _Bar(value: scanning ? 0 : fraction, color: done ? _green : _brand, height: 6),
      const SizedBox(height: 18),
      Expanded(child: _grid(scanning)),
    ]);
  }
}

const _narrowMax = 60;

/// Narrow layout: progress of each file type, one under another.
class _TypeList extends StatelessWidget {
  const _TypeList({required this.types, required this.scanning});
  final List<TypeProgress> types;

  /// Still walking the disks: no totals yet, only exact counts of files found.
  final bool scanning;

  @override
  Widget build(BuildContext context) {
    if (types.isEmpty) return _ScanSummary(types: types);
    // This list sits in the page's scroll view and is built whole: with thousands of
    // types each frame took half a second. The first [_narrowMax] are shown (the types
    // read first), then how many more there are.
    final shown = types.take(_narrowMax);
    final more = types.length - _narrowMax;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _SectionLabel(scanning ? 'FILE TYPES FOUND' : 'FILE TYPES'),
      for (final t in shown) _TypeRow(type: t, scanning: scanning),
      if (more > 0)
        Padding(
          padding: const EdgeInsets.only(top: 8, left: 2),
          child: Text('and ${formatCount(more)} more types',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ),
    ]);
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 2, bottom: 6),
        child: Text(text,
            style: TextStyle(
              fontSize: 11,
              letterSpacing: 0.8,
              fontWeight: FontWeight.w700,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            )),
      );
}

/// A determinate bar that eases to its new value instead of jumping.
class _Bar extends StatelessWidget {
  const _Bar({required this.value, required this.color, this.height = 4});
  final double value;
  final Color color;
  final double height;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: value),
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOut,
        builder: (_, v, __) => LinearProgressIndicator(
          value: v,
          minHeight: height,
          backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
          color: color,
        ),
      ),
    );
  }
}

/// One file type: ✓ Ready to search · a bar while it is being read · dimmed while waiting.
class _TypeRow extends StatelessWidget {
  const _TypeRow({required this.type, this.scanning = false, this.compact = false});
  final TypeProgress type;
  final bool scanning;

  /// A grid tile: no outer margin.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final t = type;
    final kind = kindForExt(t.ext);
    final state = _stateOf(t, scanning: scanning);
    final files = '${formatCount(t.files)} ${t.files == 1 ? 'file' : 'files'}';
    // The whole type's analysis time: measured once ready, estimated before that.
    final est = t.estimate;
    // The time sits apart from the file count, right-aligned and never cut short:
    // "9 min left" while read, "1 min" while waiting, "took 52.3 s" once ready.
    final tl = t.timeLeft;
    final String? time = switch (state) {
      _TypeState.ready => est != null && t.estimateFinal ? 'took ${formatSeconds(est)}' : null,
      _TypeState.reading => tl != null
          ? '${formatDuration(tl)} left'
          : (est != null ? formatDuration(est) : null),
      _TypeState.waiting => est != null ? formatDuration(est) : null,
      _ => null,
    };
    final (String detail, Color detailColor) = switch (state) {
      _TypeState.found => ('$files found', cs.onSurfaceVariant),
      _TypeState.ready => ('$files · ready', _green),
      _TypeState.reading => ('${formatCount(t.analysed)} / ${formatCount(t.total)} files', _brand),
      _TypeState.waiting => (time == null ? '$files · waiting' : files, cs.onSurfaceVariant),
      _TypeState.later => ('$files · after Search opens', cs.onSurfaceVariant),
    };
    final tile = Container(
      margin: compact ? null : const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
      decoration: BoxDecoration(
        color: state == _TypeState.ready ? _green.withValues(alpha: 0.06) : cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: switch (state) {
            _TypeState.ready => _green.withValues(alpha: 0.35),
            _TypeState.reading => _brand.withValues(alpha: 0.45),
            _ => cs.outlineVariant,
          },
        ),
      ),
      child: Row(children: [
        Icon(state == _TypeState.ready ? Icons.check_circle_rounded : kind.icon,
            size: 20, color: state == _TypeState.ready ? _green : kind.color),
        const SizedBox(width: 10),
        Expanded(
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text(typeLabel(t.ext),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700)),
              ),
              // How much of this type is analysed: 0 % waiting, live while read, 100 % ready.
              if (state != _TypeState.found)
                Text('${state == _TypeState.later ? 0 : (t.fraction * 100).floor()}%',
                    style: tt.labelMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: switch (state) {
                        _TypeState.ready => _green,
                        _TypeState.reading => _brand,
                        _ => cs.onSurfaceVariant,
                      },
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
            ]),
            const SizedBox(height: 4),
            if (state != _TypeState.found) ...[
              _Bar(
                value: state == _TypeState.later ? 0 : t.fraction,
                color: state == _TypeState.ready ? _green : _brand,
              ),
              const SizedBox(height: 4),
            ],
            Row(children: [
              Expanded(
                child: Text(detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelSmall?.copyWith(
                      color: detailColor,
                      fontWeight: state == _TypeState.ready ? FontWeight.w600 : null,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
              ),
              if (time != null) ...[
                const SizedBox(width: 8),
                Text(time,
                    maxLines: 1,
                    softWrap: false,
                    style: tt.labelSmall?.copyWith(
                      color: detailColor,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
              ],
            ]),
          ]),
        ),
      ]),
    );
    final waiting = state == _TypeState.waiting || state == _TypeState.later;
    return waiting ? Opacity(opacity: 0.55, child: tile) : tile;
  }
}

/// Under the counters: which type is being read now (not every file name flashing by).
class _CurrentType extends StatelessWidget {
  const _CurrentType({required this.types, required this.scanning, required this.scanned, this.preparing});
  final List<TypeProgress> types;
  final bool scanning;
  final int scanned;

  /// Files compared for copies so far, of how many – while results are being prepared.
  final (int, int)? preparing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final reading = [for (final t in types) if (_stateOf(t) == _TypeState.reading) t];
    final prep = preparing;
    final text = scanning
        ? '${formatCount(scanned)} files looked at so far'
        : prep != null
            ? (prep.$2 > 0
                ? 'Preparing results… checking for copies · ${formatCount(prep.$1)} of ${formatCount(prep.$2)}'
                : 'Preparing results…')
            : reading.isEmpty
                ? 'Preparing results…'
                : 'Analysing ${reading.map((t) => typeLabel(t.ext)).join(' and ')}';
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(color: cs.surfaceContainerLow, borderRadius: BorderRadius.circular(10)),
      child: Row(children: [
        if (!scanning && (prep != null || reading.isEmpty))
          SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.6, color: cs.primary))
        else
          Icon(scanning ? Icons.search_rounded : Icons.auto_awesome_outlined, size: 15, color: cs.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
        ),
      ]),
    );
  }
}

/// Share of every type's files analysed, 0–1 (falls back to the folder counts).
double _typesFraction(IndexProgress p) {
  if (p.types.isEmpty) return p.rootsFraction;
  var total = 0, done = 0;
  for (final t in p.types) {
    total += t.total;
    done += math.min(t.analysed, t.total);
  }
  return total == 0 ? 1 : (done / total).clamp(0.0, 1.0);
}

/// Gradient progress ring.
class _Ring extends StatelessWidget {
  const _Ring({required this.value, required this.child});
  final double value;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 196,
      height: 196,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: value),
        duration: const Duration(milliseconds: 200),
        builder: (_, v, __) => CustomPaint(
          painter: _RingPainter(v, Theme.of(context).colorScheme.surfaceContainerHigh),
          child: Center(child: child),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.value, this.track);
  final double value;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 12.0;
    final rect = Offset.zero & size;
    final arcRect = rect.deflate(stroke / 2 + 6);
    // soft glow behind the ring
    canvas.drawCircle(
      rect.center,
      arcRect.width / 2,
      Paint()
        ..color = _brand.withValues(alpha: 0.06)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 18),
    );
    canvas.drawArc(
      arcRect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = track,
    );
    if (value <= 0) return;
    final sweep = math.pi * 2 * value;
    canvas.drawArc(
      arcRect,
      -math.pi / 2,
      sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..shader = const SweepGradient(
          startAngle: 0,
          endAngle: math.pi * 2,
          colors: [_brand, _accent, _brand],
          transform: GradientRotation(-math.pi / 2),
        ).createShader(arcRect),
    );
    // knob at the end of the arc
    final a = -math.pi / 2 + sweep;
    final knob = arcRect.center + Offset(math.cos(a), math.sin(a)) * (arcRect.width / 2);
    canvas.drawCircle(knob, stroke / 2 + 3, Paint()..color = Colors.white);
    canvas.drawCircle(knob, stroke / 2 - 1, Paint()..color = _accent);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.value != value || old.track != track;
}

/// "Find files → Read contents → Ready" tracker.
class _Steps extends StatelessWidget {
  const _Steps({required this.active});
  final int active;

  @override
  Widget build(BuildContext context) {
    const labels = ['Scan', 'Analyse by type', 'Ready'];
    final children = <Widget>[];
    for (var i = 0; i < labels.length; i++) {
      if (i > 0) {
        children.add(Expanded(
          child: Container(
            height: 2,
            margin: const EdgeInsets.only(bottom: 22),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: i <= active
                  ? const LinearGradient(colors: [_brand, _accent])
                  : null,
              color: i <= active ? null : Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
        ));
      }
      children.add(_StepDot(label: labels[i], state: i < active ? 2 : (i == active ? 1 : 0)));
    }
    return Row(children: children);
  }
}

class _StepDot extends StatelessWidget {
  const _StepDot({required this.label, required this.state}); // 0 todo, 1 active, 2 done
  final String label;
  final int state;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final Widget dot = switch (state) {
      2 => Container(
          width: 26,
          height: 26,
          decoration: const BoxDecoration(color: _green, shape: BoxShape.circle),
          child: const Icon(Icons.check_rounded, size: 16, color: Colors.white),
        ),
      1 => Container(
          width: 26,
          height: 26,
          padding: const EdgeInsets.all(7),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _brand.withValues(alpha: 0.12),
            border: Border.all(color: _brand, width: 1.5),
          ),
          // A still dot, not a spinner: the screen has enough moving already.
          child: Container(decoration: const BoxDecoration(color: _brand, shape: BoxShape.circle)),
        ),
      _ => Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: cs.surfaceContainerLow,
            border: Border.all(color: cs.outlineVariant, width: 1.5),
          ),
        ),
    };
    return SizedBox(
      width: 96,
      child: Column(children: [
        dot,
        const SizedBox(height: 6),
        Text(
          label,
          textAlign: TextAlign.center,
          style: tt.labelMedium?.copyWith(
            fontWeight: state == 1 ? FontWeight.w700 : FontWeight.w500,
            color: state == 0 ? cs.onSurfaceVariant : cs.onSurface,
          ),
        ),
      ]),
    );
  }
}

/// Live figures of the analysis: every file found and the overall speed, then each
/// queue – the priority types, PDFs (read alongside from the start) and the other
/// types – with its own progress, speed and time left.
class _PerfGrid extends StatelessWidget {
  const _PerfGrid({required this.progress, required this.analysed, required this.reading});
  final IndexProgress? progress;
  final int analysed;
  final bool reading;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final p = progress;
    final speed = p?.filesPerSecond ?? 0;
    Widget cell(IconData icon, String value, String label) => Expanded(
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Row(children: [
              Icon(icon, size: 16, color: _brand),
              const SizedBox(width: 8),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value,
                        style: tt.titleSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        )),
                  ),
                  Text(label, maxLines: 1, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
                ]),
              ),
            ]),
          ),
        );
    return Row(children: [
      cell(Icons.folder_copy_outlined, formatCount(p?.found ?? 0), 'Total files'),
      const SizedBox(width: 8),
      cell(Icons.speed_rounded, reading && speed > 0 ? speed.toStringAsFixed(speed < 10 ? 1 : 0) : '–', 'Files / s'),
    ]);
  }
}

// ------------------------------------------------------------------ done

/// Everything is read: shows the summary briefly, then opens Search by itself.
class _DoneBody extends StatefulWidget {
  const _DoneBody({
    required this.summary,
    required this.onContinue,
    this.types = const [],
    this.previous,
    this.wide = false,
  });
  final bool wide;
  final IndexSummary summary;
  final List<TypeProgress> types;
  final TimingSnapshot? previous;
  final VoidCallback onContinue;

  @override
  State<_DoneBody> createState() => _DoneBodyState();
}

class _DoneBodyState extends State<_DoneBody> {
  static const _autoOpen = 5;
  int _left = _autoOpen;
  Timer? _timer;
  bool _went = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _left--);
      if (_left <= 0) _go();
    });
  }

  void _go() {
    if (_went) return;
    _went = true;
    _timer?.cancel();
    widget.onContinue();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final summary = widget.summary;
    final previous = widget.previous;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final types = widget.types;
    return _Split(
      key: const ValueKey('done'),
      wide: widget.wide,
      right: widget.wide
          ? _TypePanel(types: types, scanning: false, fraction: 1)
          : types.isEmpty
              ? null
              : _TypeList(types: types, scanning: false),
      footer: Column(children: [
        _TimerCard(indexTime: summary.elapsed, previous: previous),
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          height: 52,
          child: FilledButton.icon(
            onPressed: _go,
            icon: const Icon(Icons.arrow_forward_rounded),
            label: Text('Start searching  ·  opens in $_left s'),
            style: FilledButton.styleFrom(textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
      left: [
        TweenAnimationBuilder<double>(
          tween: Tween(begin: 0.6, end: 1),
          duration: const Duration(milliseconds: 500),
          curve: Curves.elasticOut,
          builder: (_, s, child) => Transform.scale(scale: s, child: child),
          child: Container(
            width: 84,
            height: 84,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                colors: [_brand, _accent],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              boxShadow: [BoxShadow(color: _brand.withValues(alpha: 0.3), blurRadius: 24, offset: const Offset(0, 8))],
            ),
            child: const Icon(Icons.check_rounded, size: 44, color: Colors.white),
          ),
        ),
        const SizedBox(height: 20),
        Text('Ready to search', style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.4)),
        const SizedBox(height: 6),
        Text('Every file type analysed in ${formatSeconds(summary.elapsed)}',
            textAlign: TextAlign.center, style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
        if (summary.deferred + summary.remaining > 0) ...[
          const SizedBox(height: 4),
          Text(
            '${formatCount(summary.deferred + summary.remaining)} videos are analysed next, in the background',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
        const SizedBox(height: 24),
        const _Steps(active: 3),
        const SizedBox(height: 22),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 2.3,
          children: [
            _SummaryTile(Icons.search_rounded, formatCount(summary.found), 'Files searchable'),
            _SummaryTile(Icons.menu_book_outlined, formatCount(summary.analysed), 'Files analysed'),
            _SummaryTile(Icons.speed_rounded, summary.filesPerSecond.toStringAsFixed(0), 'Files per second'),
            _SummaryTile(Icons.timer_outlined, formatSeconds(summary.elapsed), 'Indexing time'),
          ],
        ),
      ],
    );
  }
}

class _SummaryTile extends StatelessWidget {
  const _SummaryTile(this.icon, this.value, this.label);
  final IconData icon;
  final String value, label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(color: _brand.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10)),
          child: Icon(icon, size: 18, color: _brand),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(value, style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
            ),
            Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
          ]),
        ),
      ]),
    );
  }
}

/// Indexing time of this run, plus how the last Search visit went: how long the user was
/// on the Search screen before a search began, and how long that search took.
class _TimerCard extends StatelessWidget {
  const _TimerCard({required this.indexTime, this.previous});
  final Duration indexTime;
  final TimingSnapshot? previous;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final wait = previous?.waitBeforeSearch;
    final took = previous?.searchTook;
    Widget row(IconData icon, String label, String value, {bool strong = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            Icon(icon, size: 16, color: _brand),
            const SizedBox(width: 10),
            Expanded(child: Text(label, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant))),
            Text(value,
                style: tt.labelLarge?.copyWith(
                  fontWeight: strong ? FontWeight.w800 : FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                )),
          ]),
        );
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: _brand.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _brand.withValues(alpha: 0.18)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('TIMER',
            style: TextStyle(fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
        const SizedBox(height: 4),
        row(Icons.timer_outlined, 'Indexing time', formatSeconds(indexTime), strong: true),
        if (wait != null) ...[
          row(Icons.hourglass_top_rounded, 'Last visit: Search screen → search began', formatSeconds(wait)),
          if (took != null) row(Icons.bolt_rounded, 'Last visit: search took', formatMillis(took)),
        ] else
          row(Icons.hourglass_top_rounded, 'Search screen → search began', 'timed on Search'),
      ]),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.icon, required this.text});
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(color: _brand.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(20)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 14, color: _brand),
        const SizedBox(width: 6),
        Text(text,
            style: tt.labelMedium?.copyWith(
              color: _brand,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            )),
      ]),
    );
  }
}

// ------------------------------------------------------------------ error

class _ErrorBody extends StatelessWidget {
  const _ErrorBody({required this.error, required this.onContinue});
  final Object error;
  final VoidCallback onContinue;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Column(key: const ValueKey('error'), mainAxisSize: MainAxisSize.min, children: [
      Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(color: cs.errorContainer, shape: BoxShape.circle),
        child: Icon(Icons.priority_high_rounded, size: 38, color: cs.error),
      ),
      const SizedBox(height: 16),
      Text('Analysis stopped early', style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      Text('$error', textAlign: TextAlign.center, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
      const SizedBox(height: 22),
      SizedBox(
        width: double.infinity,
        height: 50,
        child: FilledButton(onPressed: onContinue, child: const Text('Continue anyway')),
      ),
    ]);
  }
}

// ------------------------------------------------------------------ shell

class _Card extends StatelessWidget {
  const _Card({required this.child, this.compact = false});
  final Widget child;

  /// Wide layout: a little less padding, so more fits without scrolling.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: compact ? const EdgeInsets.all(28) : const EdgeInsets.fromLTRB(28, 32, 28, 28),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: cs.outlineVariant),
        boxShadow: [
          BoxShadow(color: _brand.withValues(alpha: 0.08), blurRadius: 40, offset: const Offset(0, 16)),
        ],
      ),
      child: child,
    );
  }
}

/// Soft indigo/violet wash behind the card.
class _Backdrop extends StatelessWidget {
  const _Backdrop({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(gradient: Brand.wash),
      child: Stack(fit: StackFit.expand, children: [
        const RepaintBoundary(child: CustomPaint(painter: _SearchPattern())),
        child,
      ]),
    );
  }
}

/// Faint search-themed pattern over the whole page: file and search icons with the
/// kind of words people look for, scattered on a jittered grid. Same layout every
/// time (fixed seed), so it doesn't jump when the window resizes a little.
class _SearchPattern extends CustomPainter {
  const _SearchPattern();

  static const _icons = <IconData>[
    Icons.search_rounded,
    Icons.description_outlined,
    Icons.picture_as_pdf_outlined,
    Icons.image_outlined,
    Icons.folder_outlined,
    Icons.text_snippet_outlined,
    Icons.table_chart_outlined,
    Icons.slideshow_outlined,
    Icons.receipt_long_outlined,
    Icons.manage_search_rounded,
    Icons.photo_library_outlined,
    Icons.find_in_page_outlined,
  ];

  static const _words = <String>[
    'invoice 2024',
    'receipt total',
    'meeting notes',
    'passport.pdf',
    'holiday photos',
    'contract signed',
    'budget.xlsx',
    'project plan',
    'tax return',
    'resume',
    'whiteboard',
    'bank statement',
    'pitch deck',
    'lecture slides',
    'warranty card',
    'recipe',
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(7);
    const cell = 150.0;
    final cols = (size.width / cell).ceil() + 1;
    final rows = (size.height / cell).ceil() + 1;
    var n = 0;
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        final x = c * cell + (r.isOdd ? cell / 2 : 0) + (rnd.nextDouble() - 0.5) * 50;
        final y = r * cell + (rnd.nextDouble() - 0.5) * 50;
        final tilt = (rnd.nextDouble() - 0.5) * 0.5;
        final color = (n.isEven ? Brand.blue : Brand.teal).withValues(alpha: 0.10 + rnd.nextDouble() * 0.06);
        final TextPainter tp;
        if (n % 3 == 2) {
          // A search chip: magnifier + words.
          final word = _words[rnd.nextInt(_words.length)];
          tp = TextPainter(
            textDirection: TextDirection.ltr,
            text: TextSpan(children: [
              TextSpan(
                text: String.fromCharCode(Icons.search_rounded.codePoint),
                style: TextStyle(fontFamily: Icons.search_rounded.fontFamily, fontSize: 16, color: color),
              ),
              TextSpan(text: ' $word', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: color)),
            ]),
          )..layout();
        } else {
          final icon = _icons[rnd.nextInt(_icons.length)];
          tp = TextPainter(
            textDirection: TextDirection.ltr,
            text: TextSpan(
              text: String.fromCharCode(icon.codePoint),
              style: TextStyle(fontFamily: icon.fontFamily, fontSize: 26 + rnd.nextDouble() * 18, color: color),
            ),
          )..layout();
        }
        canvas
          ..save()
          ..translate(x, y)
          ..rotate(tilt);
        tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
        canvas.restore();
        n++;
      }
    }
  }

  @override
  bool shouldRepaint(_SearchPattern oldDelegate) => false;
}
