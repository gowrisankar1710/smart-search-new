import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../services/indexer.dart';
import 'format.dart';
import 'theme.dart';

const _brand = Brand.blue;
const _accent = Brand.teal;
const _green = Brand.teal;

/// Live view of the analysis: overall ring, step tracker, exact counters, per folder and
/// per drive progress, summary.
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
                    roots: _p?.roots ?? const [],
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
    final frac = reading ? p!.rootsFraction : 0.0;
    final analysed = p?.rootsAnalysed ?? 0;
    final step = switch (p?.phase) {
      IndexPhase.analysing => 1,
      IndexPhase.done => 2,
      _ => 0,
    };
    final headline = switch (step) {
      0 => 'Scanning folders & drives',
      1 => 'Reading documents',
      _ => 'Wrapping up',
    };

    final roots = p?.roots ?? const <RootProgress>[];
    final note = Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      Icon(Icons.info_outline_rounded, size: 14, color: cs.onSurfaceVariant),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          footnote ??
              'Search opens once every document in every folder and drive is read. Images and videos are read next, in the background.',
          textAlign: TextAlign.center,
          style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
      ),
    ]);
    return _Split(
      key: const ValueKey('running'),
      wide: wide,
      right: wide
          ? _RootPanel(roots: roots, scanning: !reading, fraction: frac)
          : roots.isEmpty
              ? null
              : _RootList(roots: roots, scanning: !reading),
      footer: note,
      left: [
        _Ring(
          value: frac,
          // While scanning there is no total yet: a spinning arc, and the exact count.
          spin: reading ? null : elapsed.inMilliseconds / 1000 * math.pi * 1.6,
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
        Row(children: [
          _Stat(icon: Icons.task_alt_rounded, label: 'Files analysed', value: analysed),
          const SizedBox(width: 10),
          _Stat(
            icon: Icons.speed_rounded,
            label: 'Files / sec',
            value: (p?.filesPerSecond ?? 0).round(),
          ),
        ]),
        const SizedBox(height: 16),
        _CurrentFile(path: p?.current),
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

/// Wide layout: every folder and drive as a tile in a grid, under an overall bar.
class _RootPanel extends StatelessWidget {
  const _RootPanel({required this.roots, required this.scanning, required this.fraction});
  final List<RootProgress> roots;
  final bool scanning;
  final double fraction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    bool show(RootProgress r) => scanning || r.files > 0;
    final shown = [
      for (final r in roots) if (!r.drive && show(r)) r,
      for (final r in roots) if (r.drive && show(r)) r,
    ];
    final folders = shown.where((r) => !r.drive).length;
    final drives = shown.length - folders;
    final done = !scanning && fraction >= 1;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Folders & drives', style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3)),
            const SizedBox(height: 2),
            Text(
              shown.isEmpty
                  ? 'Looking for folders and drives…'
                  : '$folders ${folders == 1 ? 'folder' : 'folders'}  ·  $drives ${drives == 1 ? 'drive' : 'drives'}',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ]),
        ),
        Text(
          scanning ? 'Scanning…' : '${(fraction * 100).floor()}%',
          style: tt.titleLarge?.copyWith(
            fontWeight: FontWeight.w800,
            color: done ? _green : _brand,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ]),
      const SizedBox(height: 10),
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: scanning ? null : fraction,
          minHeight: 8,
          backgroundColor: cs.surfaceContainerHigh,
          color: done ? _green : _brand,
        ),
      ),
      const SizedBox(height: 18),
      Expanded(
        child: GridView.builder(
          padding: EdgeInsets.zero,
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 400,
            mainAxisExtent: 74,
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
          ),
          itemCount: shown.length,
          itemBuilder: (_, i) => _RootRow(root: shown[i], scanning: scanning, compact: true),
        ),
      ),
    ]);
  }
}

/// Progress of each folder and drive: files found, files analysed, percentage.
class _RootList extends StatelessWidget {
  const _RootList({required this.roots, required this.scanning});
  final List<RootProgress> roots;

  /// Still walking the disks: no totals yet, only exact counts of files found.
  final bool scanning;

  @override
  Widget build(BuildContext context) {
    // Once the walk is over, roots with nothing of their own (all their files belong to a
    // more specific root) have nothing to show.
    bool show(RootProgress r) => scanning || r.files > 0;
    final folders = [for (final r in roots) if (!r.drive && show(r)) r];
    final drives = [for (final r in roots) if (r.drive && show(r)) r];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (folders.isNotEmpty) ...[
        const _SectionLabel('FOLDERS'),
        for (final r in folders) _RootRow(root: r, scanning: scanning),
      ],
      if (drives.isNotEmpty) ...[
        if (folders.isNotEmpty) const SizedBox(height: 10),
        const _SectionLabel('DRIVES'),
        for (final r in drives) _RootRow(root: r, scanning: scanning),
      ],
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

class _RootRow extends StatelessWidget {
  const _RootRow({required this.root, required this.scanning, this.compact = false});
  final RootProgress root;
  final bool scanning;

  /// A grid tile: no outer margin, one line of detail (the full text is in the tooltip).
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final r = root;
    final done = !scanning && r.analysed >= r.total;
    final percent = (r.fraction * 100).floor();
    final detail = scanning
        ? '${formatCount(r.files)} ${r.files == 1 ? 'file' : 'files'} found'
        : '${formatCount(r.analysed)} of ${formatCount(r.total)} files analysed'
            '${r.background > 0 ? '  ·  ${formatCount(r.background)} images & videos next' : ''}';
    final small = tt.labelSmall?.copyWith(
      color: cs.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final tile = Container(
      margin: compact ? null : const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: done ? _green.withValues(alpha: 0.45) : cs.outlineVariant),
      ),
      child: Row(children: [
        Icon(
          done
              ? Icons.check_circle_rounded
              : r.drive
                  ? Icons.storage_rounded
                  : Icons.folder_outlined,
          size: 20,
          color: done ? _green : _brand,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Tooltip(
                  message: compact ? '' : r.path,
                  child: Text(r.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: tt.labelLarge?.copyWith(fontWeight: FontWeight.w700)),
                ),
              ),
              if (!scanning)
                Text('$percent%',
                    style: tt.labelLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: done ? _green : _brand,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
            ]),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: scanning ? null : r.fraction,
                minHeight: 5,
                backgroundColor: cs.surfaceContainerHigh,
                color: done ? _green : _brand,
              ),
            ),
            const SizedBox(height: 5),
            if (compact)
              // One tidy line: files analysed, and images & videos waiting as an icon count.
              Row(children: [
                Expanded(
                  child: Text(
                    scanning
                        ? '${formatCount(r.files)} ${r.files == 1 ? 'file' : 'files'} found'
                        : '${formatCount(r.analysed)} of ${formatCount(r.total)} analysed',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
                ),
                if (!scanning && r.background > 0) ...[
                  Icon(Icons.perm_media_outlined, size: 12, color: cs.onSurfaceVariant),
                  const SizedBox(width: 3),
                  Text(formatCount(r.background), style: small),
                ],
              ])
            else
              Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis, style: small),
          ]),
        ),
      ]),
    );
    return compact ? Tooltip(message: '${r.path}\n$detail', child: tile) : tile;
  }
}

/// Gradient progress ring.
class _Ring extends StatelessWidget {
  const _Ring({required this.value, required this.child, this.spin});
  final double value;
  final Widget child;

  /// Angle of a spinning arc shown instead of progress (no total known yet).
  final double? spin;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 196,
      height: 196,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: value),
        duration: const Duration(milliseconds: 200),
        builder: (_, v, __) => CustomPaint(
          painter: _RingPainter(v, Theme.of(context).colorScheme.surfaceContainerHigh, spin: spin),
          child: Center(child: child),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.value, this.track, {this.spin});
  final double value;
  final Color track;
  final double? spin;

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
    final spin = this.spin;
    if (spin != null) {
      canvas.drawArc(
        arcRect,
        spin,
        math.pi * 0.5,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..color = _brand,
      );
      return;
    }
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
  bool shouldRepaint(_RingPainter old) => old.value != value || old.track != track || old.spin != spin;
}

/// "Find files → Read contents → Ready" tracker.
class _Steps extends StatelessWidget {
  const _Steps({required this.active});
  final int active;

  @override
  Widget build(BuildContext context) {
    const labels = ['Scan', 'Read documents', 'Ready'];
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
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _brand.withValues(alpha: 0.12),
            border: Border.all(color: _brand, width: 1.5),
          ),
          child: const CircularProgressIndicator(strokeWidth: 2, color: _brand),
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

class _Stat extends StatelessWidget {
  const _Stat({required this.icon, required this.label, required this.value});
  final IconData icon;
  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.outlineVariant),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 18, color: _brand),
          const SizedBox(height: 8),
          TweenAnimationBuilder<double>(
            tween: Tween(end: value.toDouble()),
            duration: const Duration(milliseconds: 400),
            builder: (_, v, __) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                formatCount(v.round()),
                style: tt.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
          Text(label, style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}

class _CurrentFile extends StatelessWidget {
  const _CurrentFile({required this.path});
  final String? path;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(children: [
        Icon(Icons.description_outlined, size: 15, color: cs.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            path == null ? 'Preparing…' : friendlyPath(path!),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant, fontFamily: 'monospace', fontSize: 11.5),
          ),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------ done

/// Everything is read: shows the summary briefly, then opens Search by itself.
class _DoneBody extends StatefulWidget {
  const _DoneBody({
    required this.summary,
    required this.onContinue,
    this.roots = const [],
    this.previous,
    this.wide = false,
  });
  final bool wide;
  final IndexSummary summary;
  final List<RootProgress> roots;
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
    final roots = widget.roots;
    return _Split(
      key: const ValueKey('done'),
      wide: widget.wide,
      right: widget.wide
          ? _RootPanel(roots: roots, scanning: false, fraction: 1)
          : roots.isEmpty
              ? null
              : _RootList(roots: roots, scanning: false),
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
        Text('Every folder and drive analysed in ${formatSeconds(summary.elapsed)}',
            textAlign: TextAlign.center, style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
        if (summary.deferred + summary.remaining > 0) ...[
          const SizedBox(height: 4),
          Text(
            '${formatCount(summary.deferred + summary.remaining)} images & videos are read next, in the background',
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
            _SummaryTile(Icons.menu_book_outlined, formatCount(summary.analysed), 'Documents read'),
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
