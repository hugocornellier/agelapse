import 'dart:convert';

import 'package:agelapse/utils/photo_folder_name.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PhotoFolderName.sanitize', () {
    test('keeps an ordinary name', () {
      expect(PhotoFolderName.sanitize('Baby Leo'), 'Baby Leo');
    });

    test('replaces path separators and reserved characters', () {
      expect(
        PhotoFolderName.sanitize('a/b\\c:d*e?f"g<h>i|j'),
        'a b c d e f g h i j',
      );
    });

    test('replaces control characters and collapses spaces', () {
      expect(
        PhotoFolderName.sanitize('one\t\ttwo\nthree\x00four'),
        'one two three four',
      );
    });

    test('trims leading and trailing dots and spaces', () {
      expect(PhotoFolderName.sanitize('  ..My project..  '), 'My project');
      expect(PhotoFolderName.sanitize('.hidden'), 'hidden');
    });

    test('never returns an empty name', () {
      expect(PhotoFolderName.sanitize(''), PhotoFolderName.fallback);
      expect(PhotoFolderName.sanitize('   '), PhotoFolderName.fallback);
      expect(PhotoFolderName.sanitize('...'), PhotoFolderName.fallback);
      expect(PhotoFolderName.sanitize('///'), PhotoFolderName.fallback);
    });

    test('keeps non-Latin names', () {
      expect(PhotoFolderName.sanitize('Ölçü 日本 👶'), 'Ölçü 日本 👶');
    });

    test('cuts long names to maxBytes without splitting characters', () {
      final long = 'é' * 80; // 160 bytes
      final out = PhotoFolderName.sanitize(long);
      expect(
        utf8.encode(out).length,
        lessThanOrEqualTo(PhotoFolderName.maxBytes),
      );
      expect(out, 'é' * 50);

      final emoji = '👶' * 40; // 4 bytes each, surrogate pairs in Dart
      final e = PhotoFolderName.sanitize(emoji);
      expect(
        utf8.encode(e).length,
        lessThanOrEqualTo(PhotoFolderName.maxBytes),
      );
      expect(e, '👶' * 25);
      // Valid UTF-16: round-trips.
      expect(utf8.decode(utf8.encode(e)), e);
    });

    test('trims a trailing space left by the cut', () {
      final name = '${'a' * 99} b';
      expect(PhotoFolderName.sanitize(name), 'a' * 99);
    });
  });

  group('PhotoFolderName.unique', () {
    test('returns the base when free', () {
      expect(
        PhotoFolderName.unique('Leo', PhotoFolderName.takenFrom([])),
        'Leo',
      );
    });

    test('adds (2), (3) for duplicates, ignoring case', () {
      final taken = PhotoFolderName.takenFrom(['leo', 'LEO (2)']);
      expect(PhotoFolderName.unique('Leo', taken), 'Leo (3)');
    });

    test('does not treat a prefix as taken', () {
      final taken = PhotoFolderName.takenFrom(['Leonard']);
      expect(PhotoFolderName.unique('Leo', taken), 'Leo');
    });
  });
}
