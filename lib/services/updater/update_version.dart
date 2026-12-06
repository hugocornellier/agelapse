/// A release version of the form major.minor.patch, compared numerically.
///
/// Anything else (a pre-release suffix, four parts, letters) does not parse,
/// so it can never count as an update.
class AppVersion implements Comparable<AppVersion> {
  const AppVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  static final RegExp _pattern = RegExp(r'^(\d{1,6})\.(\d{1,6})\.(\d{1,6})$');

  /// Parses "2.8.0", "v2.8.0" or the release tag form "agelapse-v2.8.0".
  /// A trailing build number ("2.8.0+48") is ignored. Returns null for
  /// anything that is not exactly three numeric parts.
  static AppVersion? tryParse(String? raw) {
    if (raw == null) return null;
    var s = raw.trim();
    if (s.startsWith('agelapse-')) s = s.substring('agelapse-'.length);
    if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
    final plus = s.indexOf('+');
    if (plus >= 0) s = s.substring(0, plus);
    final m = _pattern.firstMatch(s);
    if (m == null) return null;
    return AppVersion(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
    );
  }

  /// True only when [candidate] is strictly newer than [current].
  static bool isNewer(AppVersion? candidate, AppVersion? current) {
    if (candidate == null || current == null) return false;
    return candidate.compareTo(current) > 0;
  }

  @override
  int compareTo(AppVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  @override
  bool operator ==(Object other) =>
      other is AppVersion &&
      other.major == major &&
      other.minor == minor &&
      other.patch == patch;

  @override
  int get hashCode => Object.hash(major, minor, patch);

  @override
  String toString() => '$major.$minor.$patch';
}
