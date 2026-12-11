import 'dart:convert';

/// Folder names under Pictures/AgeLapse for projects that keep their source
/// photos in shared storage (see docs/android-shared-photo-storage.md).
class PhotoFolderName {
  /// Longest folder name in UTF-8 bytes, before a " (n)" suffix.
  static const int maxBytes = 100;

  static const String fallback = 'Project';

  static final RegExp _illegal = RegExp(r'[/\\:*?"<>|\x00-\x1F\x7F]');
  static final RegExp _spaces = RegExp(r'\s+');

  /// Turns a project name into a safe folder name: no path separators or
  /// characters Android or common file systems reject, no leading or trailing
  /// dots or spaces, at most [maxBytes] UTF-8 bytes. Never empty.
  static String sanitize(String projectName) {
    var name = projectName.replaceAll(_illegal, ' ');
    name = name.replaceAll(_spaces, ' ');
    name = _trimDotsAndSpaces(name);
    name = _truncateUtf8(name, maxBytes);
    name = _trimDotsAndSpaces(name);
    return name.isEmpty ? fallback : name;
  }

  /// Returns [base], or "[base] (2)", "[base] (3)", ... whichever is the first
  /// name [isTaken] rejects. Shared storage is case-insensitive, so callers
  /// should compare names ignoring case ([takenFrom] does).
  static String unique(String base, bool Function(String name) isTaken) {
    if (!isTaken(base)) return base;
    for (var n = 2; ; n++) {
      final candidate = '$base ($n)';
      if (!isTaken(candidate)) return candidate;
    }
  }

  /// A case-insensitive [unique] predicate over a set of names.
  static bool Function(String) takenFrom(Iterable<String> names) {
    final lower = names.map((n) => n.toLowerCase()).toSet();
    return (name) => lower.contains(name.toLowerCase());
  }

  static String _trimDotsAndSpaces(String s) {
    var start = 0;
    var end = s.length;
    while (start < end && (s[start] == ' ' || s[start] == '.')) {
      start++;
    }
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '.')) {
      end--;
    }
    return s.substring(start, end);
  }

  /// Cuts [s] to at most [maxBytes] UTF-8 bytes without splitting a
  /// character (a surrogate pair counts as one character).
  static String _truncateUtf8(String s, int maxBytes) {
    if (utf8.encode(s).length <= maxBytes) return s;
    final out = StringBuffer();
    var bytes = 0;
    for (final rune in s.runes) {
      final ch = String.fromCharCode(rune);
      final len = utf8.encode(ch).length;
      if (bytes + len > maxBytes) break;
      out.write(ch);
      bytes += len;
    }
    return out.toString();
  }
}
