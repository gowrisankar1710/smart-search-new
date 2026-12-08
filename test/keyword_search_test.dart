import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/core/indexed_file.dart';
import 'package:smart_file_search/services/search_engine.dart';

void main() {
  late SearchEngine e;
  void add(String path, [String content = '']) {
    final f = IndexedFile(path: path, size: 1, modifiedMs: 0)
      ..content = content
      ..status = IndexStatus.indexed;
    e.upsert(f);
  }

  List<String> find(List<String> k) =>
      e.find(k.join(' '), keywords: k).hits.map((h) => h.file.name).toList();

  setUp(() {
    e = SearchEngine();
    add('/d/SwiftUI _6_ Week _ Guide.pdf');
    add('/d/guide_SWIFT ui.docx');
    add('/d/test_0013.docx',
        'Invoice network delivery forecast team review audit contract summary. Report request budget storage compliance.');
    add('/d/contract_terms.txt', 'Quarterly forecast and compliance notes');
    add('/d/forecast_only.txt', 'forecast for next year');
    add('/d/notes.txt', 'nothing relevant here');
  });

  test('every keyword in the text: listed, any order', () {
    expect(find(['forecast', 'Compliance', 'contract']), containsAll(['test_0013.docx']));
    expect(find(['contract', 'forecast']), containsAll(['test_0013.docx']));
  });

  test('keywords split between name and text: listed', () {
    // "contract" in the name, "forecast" and "compliance" inside.
    expect(find(['forecast', 'Compliance', 'contract']), contains('contract_terms.txt'));
  });

  test('every keyword in the name: listed first, spaces and symbols ignored', () {
    final hits = find(['SwiftUI', 'Guide']);
    expect(hits.toSet(), {'SwiftUI _6_ Week _ Guide.pdf', 'guide_SWIFT ui.docx'});
    expect(find([' Swift UI ', 'week', '6']), ['SwiftUI _6_ Week _ Guide.pdf']);
  });

  test('a keyword missing from both name and text: not listed', () {
    final hits = find(['forecast', 'Compliance', 'contract']);
    expect(hits, isNot(contains('forecast_only.txt')));
    expect(hits, isNot(contains('notes.txt')));
    expect(find(['SwiftUI', 'missing']), isEmpty);
  });

  test('files with every keyword in the name come before text-only matches', () {
    add('/d/forecast compliance contract.txt');
    final hits = find(['forecast', 'compliance', 'contract']);
    expect(hits.first, 'forecast compliance contract.txt');
    expect(hits, containsAll(['test_0013.docx', 'contract_terms.txt']));
  });
}
