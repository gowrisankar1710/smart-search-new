import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_search/services/user_activity.dart';

void main() {
  test('typing or scrolling pauses new work until the person is idle', () async {
    expect(UserActivity.active, isFalse);
    UserActivity.poke();
    expect(UserActivity.active, isTrue);
    final clock = Stopwatch()..start();
    await UserActivity.idle();
    expect(clock.elapsed, greaterThanOrEqualTo(UserActivity.quiet - const Duration(milliseconds: 50)));
    expect(UserActivity.active, isFalse);
  });

  test('low power: readers rest as long as the last file took, at most 2 s', () async {
    final clock = Stopwatch()..start();
    await UserActivity.rest(const Duration(milliseconds: 300));
    expect(clock.elapsedMilliseconds, lessThan(100)); // normal power: no rest
    UserActivity.lowPower = true;
    clock.reset();
    await UserActivity.rest(const Duration(milliseconds: 300));
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(290));
    UserActivity.lowPower = false;
  });
}
