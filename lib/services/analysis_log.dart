import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A short plain-text log of each analysis: how long every preparation step took, and
/// any moment the app's main thread was held up (on Windows a hold-up of 5 s marks the
/// window "Not Responding"). Written next to the saved index as `analysis_log.txt`, so a
/// slow start on someone's computer can be explained instead of guessed at.
class AnalysisLog {
  AnalysisLog._();

  static File? _file;
  static final _buffer = StringBuffer();
  static Timer? _flush;
  static Timer? _watch;

  /// What the analysis is doing now, named in hold-up lines.
  static String step = '';

  /// Starts the log in [dir]. A log over 256 KB is started afresh.
  static Future<void> open(String dir) async {
    final f = File(p.join(dir, 'analysis_log.txt'));
    try {
      if (await f.exists() && await f.length() > 256 << 10) await f.writeAsString('');
    } catch (_) {}
    _file = f;
  }

  static void add(String line) {
    if (_file == null) return;
    _buffer.writeln('${DateTime.now().toIso8601String()}  $line');
    _flush ??= Timer(const Duration(seconds: 1), _write);
  }

  static Future<void> _write() async {
    _flush = null;
    final f = _file;
    if (f == null || _buffer.isEmpty) return;
    final text = _buffer.toString();
    _buffer.clear();
    try {
      await f.writeAsString(text, mode: FileMode.append);
    } catch (_) {}
  }

  /// While an analysis runs: a tick every 100 ms; a tick more than half a second late
  /// means the main thread was busy that long, and is logged with the step underway.
  static void watch(bool on) {
    _watch?.cancel();
    _watch = null;
    if (!on) return;
    final clock = Stopwatch()..start();
    var last = 0;
    _watch = Timer.periodic(const Duration(milliseconds: 100), (_) {
      final now = clock.elapsedMilliseconds;
      final late = now - last - 100;
      if (late > 500) add('main thread held ${late + 100} ms during: ${step.isEmpty ? '?' : step}');
      last = now;
    });
  }
}
