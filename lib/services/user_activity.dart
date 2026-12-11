import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

/// Keeps the analysis out of the way of the person using the app.
///
/// On a busy PC (a build or a developer tool running, battery saver slowing the CPU)
/// the analysis and the app's window competed for the same cores: typing in Search and
/// scrolling the results stuttered or stopped. Now:
///  • while someone types, clicks or scrolls, no new file is started until they have
///    been idle for [quiet] – files already being read finish, nothing is skipped;
///  • on battery saver, or on battery at [lowBatteryPercent] or below, readers rest as
///    long as each file took (half pace). Windows' picture threads also drop to the
///    lowest priority in Windows' power-saving mode (EcoQoS) – see native_analysis.cpp.
class UserActivity {
  UserActivity._();

  /// Idle time after the last keystroke, click or scroll before new files are started.
  static const quiet = Duration(milliseconds: 1500);

  static const lowBatteryPercent = 20;

  static final _clock = Stopwatch()..start();
  static int _last = -1 << 30;
  static bool _installed = false;

  /// On battery saver or a low battery (Windows; checked every 30 s).
  static bool lowPower = false;

  static void poke() => _last = _clock.elapsedMilliseconds;

  /// Someone typed, clicked or scrolled within [quiet].
  static bool get active => _clock.elapsedMilliseconds - _last < quiet.inMilliseconds;

  /// Waits until nobody has typed, clicked or scrolled for [quiet].
  static Future<void> idle() async {
    while (active) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  /// After a file took [took]: on low power, rest as long (at most 2 s).
  static Future<void> rest(Duration took) async {
    if (!lowPower || took <= Duration.zero) return;
    await Future<void>.delayed(Duration(milliseconds: min(took.inMilliseconds, 2000)));
  }

  /// Starts watching keys, clicks, scrolling (and on Windows the power state).
  static void install() {
    if (_installed) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler((_) {
      poke();
      return false; // only watching: the key still goes where it was going
    });
    GestureBinding.instance.pointerRouter.addGlobalRoute((e) {
      // Not plain mouse moves: a pointer resting over the window would pause analysis.
      if (e is PointerDownEvent ||
          e is PointerSignalEvent || // mouse wheel
          e is PointerPanZoomUpdateEvent || // touchpad scrolling
          (e is PointerMoveEvent && e.buttons != 0)) {
        poke();
      }
    });
    if (Platform.isWindows) {
      unawaited(_checkPower());
      Timer.periodic(const Duration(seconds: 30), (_) => _checkPower());
    }
  }

  static const _channel = MethodChannel('smart_file_search/ocr');

  static Future<void> _checkPower() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('power') ?? const {};
      final onBattery = m['onBattery'] == true;
      final percent = (m['percent'] as num?)?.toInt() ?? -1;
      lowPower = m['saver'] == true || (onBattery && percent >= 0 && percent <= lowBatteryPercent);
    } catch (_) {
      lowPower = false; // an older native side: no power information
    }
  }
}
