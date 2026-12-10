import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/search_engine.dart';

void main() {
  late SearchEngine e;
  void add(String path, String content, {int modifiedMs = 0}) {
    final f = IndexedFile(path: path, size: 1, modifiedMs: modifiedMs)
      ..content = content
      ..status = IndexStatus.indexed;
    e.upsert(f);
  }

  List<String> find(String q) => e.find(q).hits.map((h) => h.file.name).toList();

  setUp(() {
    e = SearchEngine();
    final now = DateTime.now().millisecondsSinceEpoch;
    // Newer, more matches, and images list before documents – but none has "71%".
    add('/d/photo.png', '71 71 71 people in room 71', modifiedMs: now);
    add('/d/year.txt', 'Founded in 1971, 71 offices', modifiedMs: now);
    add('/d/other_pct.txt', 'growth 171% and 0.71% fees', modifiedMs: now);
    add('/d/report.pdf', 'Attendance reached 71% this year');
    add('/d/spaced.docx', 'Score: 71 % overall');
    add('/d/71%_summary.txt', 'nothing else here');
  });

  test('exact "71%" first, then other "71" matches', () {
    final hits = find('71%');
    expect(hits.take(3).toSet(), {'report.pdf', 'spaced.docx', '71%_summary.txt'});
    expect(hits.skip(3).toSet(), {'photo.png', 'year.txt', 'other_pct.txt'});
  });

  test('171% and 0.71% are not an exact 71%', () {
    final p = SearchEngine.exactPattern('71%')!;
    expect(p.hasMatch('growth 171%'), isFalse);
    expect(p.hasMatch('fee 0.71%'), isFalse);
    expect(p.hasMatch('71.5%'), isFalse);
    expect(p.hasMatch('(71%)'), isTrue);
    expect(p.hasMatch('71 %'), isTrue);
  });

  test('queries without symbols keep the normal order', () {
    expect(SearchEngine.exactPattern('71'), isNull);
    expect(SearchEngine.exactPattern('invoice march'), isNull);
    expect(find('71').toSet(), {'photo.png', 'year.txt', 'other_pct.txt', 'report.pdf', 'spaced.docx', '71%_summary.txt'});
  });
}
