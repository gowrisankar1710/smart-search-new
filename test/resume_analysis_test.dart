import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/index_store.dart';

void main() {
  test('an unfinished analysis is remembered across a restart, with what was read', () async {
    final dir = await Directory.systemTemp.createTemp('resume');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/smart_index_v2.jsonl.gz');

    final a = IndexStore();
    await a.loadFrom(file);
    a.files['/d/read.txt'] = IndexedFile(path: '/d/read.txt', size: 5, modifiedMs: 1)
      ..content = 'hello'
      ..status = IndexStatus.indexed;
    a.files['/d/waiting.png'] = IndexedFile(path: '/d/waiting.png', size: 5, modifiedMs: 1);
    a.analysing = true; // closed part-way
    await a.save();

    final b = IndexStore();
    await b.loadFrom(file);
    expect(b.analysing, isTrue, reason: 'the next start resumes the analysis');
    expect(b.files['/d/read.txt']!.status, IndexStatus.indexed, reason: 'kept, not read again');
    expect(b.files['/d/waiting.png']!.isPending, isTrue, reason: 'read when it resumes');

    b.analysing = false; // finished
    await b.save();
    final c = IndexStore();
    await c.loadFrom(file);
    expect(c.analysing, isFalse);
  });
}
