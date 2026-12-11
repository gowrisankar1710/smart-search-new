import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/ui/motion.dart';

Widget app(Widget child, {bool reduce = false, Size size = const Size(800, 600)}) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size, disableAnimations: reduce),
        child: Scaffold(body: child),
      ),
    );

void main() {
  testWidgets('loading cards pulse, and fit a short window without overflow', (t) async {
    await t.pumpWidget(app(const SizedBox(height: 120, child: SkeletonResults())));
    final fade = t.widget<FadeTransition>(find.descendant(of: find.byType(Pulse), matching: find.byType(FadeTransition)));
    final a = fade.opacity.value;
    await t.pump(const Duration(milliseconds: 450));
    expect(fade.opacity.value, isNot(a)); // breathing
    expect(t.takeException(), isNull);
  });

  testWidgets('reduce motion: the loading cards stand still', (t) async {
    await t.pumpWidget(app(const SkeletonResults(), reduce: true));
    expect(t.widget<FadeTransition>(find.descendant(of: find.byType(Pulse), matching: find.byType(FadeTransition))).opacity.value, 1.0);
    expect(t.hasRunningAnimations, isFalse);
  });

  testWidgets('results arrive one after another, once', (t) async {
    await t.pumpWidget(app(Column(children: [
      for (var i = 0; i < 3; i++) Entrance(index: i, play: true, child: Text('r$i')),
    ])));
    double opacity(int i) => t
        .widget<FadeTransition>(find.ancestor(of: find.text('r$i'), matching: find.byType(FadeTransition)).first)
        .opacity
        .value;
    await t.pump(const Duration(milliseconds: 100));
    expect(opacity(0), greaterThan(opacity(2))); // the first is further along
    await t.pumpAndSettle();
    expect(opacity(2), 1.0);
  });

  testWidgets('no entrance when not asked to play, or with reduce motion', (t) async {
    await t.pumpWidget(app(const Entrance(index: 0, play: false, child: Text('a'))));
    final inEntrance = find.descendant(of: find.byType(Entrance), matching: find.byType(FadeTransition));
    expect(inEntrance, findsNothing);
    await t.pumpWidget(app(const Entrance(index: 0, play: true, child: Text('b')), reduce: true));
    expect(inEntrance, findsNothing);
  });

  testWidgets('states cross-fade and fill the page', (t) async {
    await t.pumpWidget(app(const StateFade(child: SizedBox(key: ValueKey(1)))));
    await t.pumpWidget(app(const StateFade(child: ColoredBox(key: ValueKey(2), color: Colors.red))));
    await t.pump(const Duration(milliseconds: 90));
    expect(find.descendant(of: find.byType(AnimatedSwitcher), matching: find.byType(FadeTransition)),
        findsNWidgets(2)); // both, mid-fade
    await t.pumpAndSettle();
    expect(t.getSize(find.byKey(const ValueKey(2))), const Size(800, 600));
  });
}
