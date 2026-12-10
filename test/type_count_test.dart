import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/app_controller.dart';

void main() {
  test('files known by name only are not progress: 8 big videos of 70 show 0 %, not 12 %', () {
    final mp4 = TypeCount('mp4')
      ..total = 70
      ..byName = 8 // over 50 MB: never analysed
      ..left = 62; // every readable video still waiting
    expect(mp4.fraction, 0);
    expect(mp4.started, isFalse, reason: 'listed as not started, not as in progress');

    mp4.left = 31;
    expect(mp4.fraction, 0.5);
    expect(mp4.started, isTrue);
  });

  test('a type with nothing to analyse counts as complete', () {
    final mp3 = TypeCount('mp3')
      ..total = 40
      ..byName = 40;
    expect(mp3.fraction, 1);
    expect(mp3.started, isFalse);
  });
}
