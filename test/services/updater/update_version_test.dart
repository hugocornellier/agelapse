import 'package:agelapse/services/updater/update_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppVersion.tryParse', () {
    test('accepts plain, v-prefixed, tag and build-number forms', () {
      expect(AppVersion.tryParse('2.8.0'), const AppVersion(2, 8, 0));
      expect(AppVersion.tryParse('v2.8.0'), const AppVersion(2, 8, 0));
      expect(
        AppVersion.tryParse('agelapse-v2.10.3'),
        const AppVersion(2, 10, 3),
      );
      expect(AppVersion.tryParse('2.8.0+48'), const AppVersion(2, 8, 0));
      expect(AppVersion.tryParse(' 3.0.1 '), const AppVersion(3, 0, 1));
    });

    test('rejects anything that is not exactly major.minor.patch', () {
      for (final bad in [
        null,
        '',
        '2.8',
        '2.8.0.1',
        '2.8.0-beta',
        '2.8.0-rc.1',
        'v2.x.0',
        'latest',
        '2.8.0 beta',
        '-1.0.0',
        '1234567.0.0',
      ]) {
        expect(AppVersion.tryParse(bad), isNull, reason: '$bad');
      }
    });
  });

  group('AppVersion.isNewer', () {
    AppVersion v(String s) => AppVersion.tryParse(s)!;

    test('compares numerically, not as text', () {
      expect(AppVersion.isNewer(v('2.10.0'), v('2.9.0')), isTrue);
      expect(AppVersion.isNewer(v('2.9.10'), v('2.9.9')), isTrue);
      expect(AppVersion.isNewer(v('10.0.0'), v('9.99.99')), isTrue);
    });

    test('only strictly newer counts', () {
      expect(AppVersion.isNewer(v('2.8.0'), v('2.8.0')), isFalse);
      expect(AppVersion.isNewer(v('2.7.9'), v('2.8.0')), isFalse);
      expect(AppVersion.isNewer(v('1.99.99'), v('2.0.0')), isFalse);
    });

    test('an unknown side never counts', () {
      expect(AppVersion.isNewer(null, v('2.8.0')), isFalse);
      expect(AppVersion.isNewer(v('9.0.0'), null), isFalse);
    });
  });
}
