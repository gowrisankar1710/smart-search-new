import 'package:flutter/material.dart';

/// Small, cheap motion for the Search page. Everything here animates opacity and
/// translation only (composited by the GPU – no layout, no repainting of what is
/// inside), runs for a fraction of a second, and stays still when the system asks for
/// less motion (Windows: Settings › Accessibility › Visual effects › Animation effects;
/// macOS: Reduce motion).

bool reduceMotion(BuildContext context) => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

/// Cross-fade between whole states of the page (recent searches, loading, results,
/// nothing found). Give each state's child a different key.
class StateFade extends StatelessWidget {
  const StateFade({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: reduceMotion(context) ? Duration.zero : const Duration(milliseconds: 180),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        // Stacked from the top: the outgoing list doesn't jump to the middle.
        layoutBuilder: (current, previous) => Stack(
          fit: StackFit.expand, // each state fills the page, as without the fade
          alignment: Alignment.topCenter,
          children: [...previous, if (current != null) current],
        ),
        child: child,
      );
}

/// A slow, soft breathing of [child]'s opacity – for things that are loading.
class Pulse extends StatefulWidget {
  const Pulse({super.key, required this.child});
  final Widget child;

  @override
  State<Pulse> createState() => _PulseState();
}

class _PulseState extends State<Pulse> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  late final Animation<double> _opacity =
      Tween(begin: 0.45, end: 1.0).animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (reduceMotion(context)) {
      _c.value = 1;
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      RepaintBoundary(child: FadeTransition(opacity: _opacity, child: widget.child));
}

/// Placeholder result cards, the shape of real ones, while a search runs.
class SkeletonResults extends StatelessWidget {
  const SkeletonResults({super.key, this.count = 4});
  final int count;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fill = cs.onSurface.withValues(alpha: 0.07);
    Widget bar(double width, double height) => Container(
          width: width,
          height: height,
          decoration: BoxDecoration(color: fill, borderRadius: BorderRadius.circular(6)),
        );
    Widget card(int i) => Container(
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            bar(52, 52),
            const SizedBox(width: 14),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const SizedBox(height: 4),
                // Different lengths, so it reads as a list and not a pattern.
                FractionallySizedBox(widthFactor: const [0.55, 0.4, 0.65, 0.48][i % 4], child: bar(0, 14)),
                const SizedBox(height: 10),
                FractionallySizedBox(widthFactor: const [0.3, 0.45, 0.25, 0.35][i % 4], child: bar(0, 10)),
              ]),
            ),
            const SizedBox(width: 12),
            bar(64, 28),
          ]),
        );
    return Semantics(
      label: 'Searching',
      child: Pulse(
        // A list that doesn't scroll: in a short window the last cards are cut off,
        // never an overflow.
        child: ListView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(24, 2, 24, 0),
          children: [for (var i = 0; i < count; i++) card(i)],
        ),
      ),
    );
  }
}

/// Fades [child] in while it rises 8 px, after [index] × 35 ms – the first results of
/// a new search arrive one after another. Plays once, when first built with [play];
/// scrolling back, or a later refresh of the same list, shows it at once.
class Entrance extends StatefulWidget {
  const Entrance({super.key, required this.index, required this.play, required this.child});
  final int index;
  final bool play;
  final Widget child;

  @override
  State<Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<Entrance> with SingleTickerProviderStateMixin {
  static const _step = 35, _length = 220;
  AnimationController? _c;
  Animation<double>? _t;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_c != null || !widget.play || reduceMotion(context)) return;
    final delay = widget.index * _step;
    final c = AnimationController(vsync: this, duration: Duration(milliseconds: delay + _length));
    _t = CurvedAnimation(parent: c, curve: Interval(delay / (delay + _length), 1, curve: Curves.easeOutCubic));
    _c = c..forward();
  }

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = _t;
    if (t == null) return widget.child;
    return FadeTransition(
      opacity: t,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, 0.08), end: Offset.zero).animate(t),
        child: widget.child,
      ),
    );
  }
}
