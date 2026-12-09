import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/indexer.dart';
void main() {
  test('copyName', () {
    for (final n in ['Report.pdf', 'report (1).pdf', 'Report - Copy.pdf', 'Report - Copy (2).pdf', 'Report copy.pdf', 'Report copy 2.pdf', 'REPORT (3) (1).PDF']) {
      expect(copyName(n), 'report', reason: n);
    }
    expect(copyName('Photocopy.pdf'), 'photocopy');
    expect(copyName('notes 2024.txt'), 'notes 2024');
  });
}
