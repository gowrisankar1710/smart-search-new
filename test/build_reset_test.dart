import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/build_reset.dart';

void main() {
  test('a new build clears the index once; the same build keeps it; dev builds never clear', () async {
    final dir = await Directory.systemTemp.createTemp('build_reset');
    addTearDown(() => dir.delete(recursive: true));
    final index = File('${dir.path}/smart_index_v2.jsonl.gz');
    final recent = File('${dir.path}/recent_searches.json')..writeAsStringSync('[]');

    index.writeAsStringSync('old index');
    expect(await clearCacheForNewBuild(dir: dir, build: ''), isFalse); // local dev build
    expect(index.existsSync(), isTrue);

    expect(await clearCacheForNewBuild(dir: dir, build: '34-abc'), isTrue); // newly installed
    expect(index.existsSync(), isFalse);
    expect(recent.existsSync(), isTrue);

    index.writeAsStringSync('built by 34');
    expect(await clearCacheForNewBuild(dir: dir, build: '34-abc'), isFalse); // relaunch
    expect(index.existsSync(), isTrue);

    expect(await clearCacheForNewBuild(dir: dir, build: '35-def'), isTrue); // next build
    expect(index.existsSync(), isFalse);
  });
}
