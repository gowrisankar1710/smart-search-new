import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Which build this is, stamped by the release build (`--dart-define=APP_BUILD=…`,
/// see .github/workflows/windows.yml). Empty for local `flutter run` builds.
const String kAppBuild = String.fromEnvironment('APP_BUILD');

/// What a new build starts without: the index (files found, text read, folders added,
/// "first analysis done"). Recent searches stay; the OCR language data updates itself.
const _cached = ['smart_index_v2.jsonl.gz', 'smart_index_v1.json.gz'];
const _marker = 'app_build.txt';

/// The first time a new build runs, its cache from the previous build is removed, so
/// it opens on the start screen and analyses everything afresh. Runs before the index
/// is loaded. Local development builds (no build stamp) keep their cache.
/// Returns true when the cache was cleared.
Future<bool> clearCacheForNewBuild({Directory? dir, String build = kAppBuild}) async {
  if (build.isEmpty) return false;
  try {
    final base = dir ?? await getApplicationSupportDirectory();
    await base.create(recursive: true);
    final marker = File(p.join(base.path, _marker));
    final previous = await marker.exists() ? (await marker.readAsString()).trim() : null;
    if (previous == build) return false;
    for (final name in _cached) {
      final file = File(p.join(base.path, name));
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    await marker.writeAsString(build);
    return true;
  } catch (_) {
    return false; // never stop the app from starting
  }
}
