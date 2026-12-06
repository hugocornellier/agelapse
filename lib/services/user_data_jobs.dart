/// Knows whether a long job that writes the user's data (an import, a
/// linked-folder scan, an export, a project delete) is running, so that
/// the app is never quit for an update in the middle of one.
class UserDataJobs {
  UserDataJobs._();

  static final UserDataJobs instance = UserDataJobs._();

  int _running = 0;
  final List<bool Function()> _checks = [];

  /// Whether any tracked job is running or any registered check says busy.
  bool get isBusy {
    if (_running > 0) return true;
    for (final check in List.of(_checks)) {
      try {
        if (check()) return true;
      } catch (_) {
        // A screen that is going away: treat as not busy.
      }
    }
    return false;
  }

  /// Runs [job], counting it as busy until it ends, failed or not.
  Future<T> track<T>(Future<T> Function() job) async {
    _running++;
    try {
      return await job();
    } finally {
      _running--;
    }
  }

  /// Adds a check for state a screen keeps itself (such as an import flag).
  /// Remove it with [removeCheck] when the screen goes away.
  void addCheck(bool Function() check) => _checks.add(check);

  void removeCheck(bool Function() check) => _checks.remove(check);
}
