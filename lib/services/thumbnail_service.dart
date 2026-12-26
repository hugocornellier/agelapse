import 'dart:async';

enum ThumbnailStatus { success, noFacesFound, stabFailed }

class ThumbnailEvent {
  final String thumbnailPath;
  final ThumbnailStatus status;
  final int projectId;
  final String timestamp;

  ThumbnailEvent({
    required this.thumbnailPath,
    required this.status,
    required this.projectId,
    required this.timestamp,
  });
}

class ThumbnailService {
  static final ThumbnailService _instance = ThumbnailService._internal();
  static ThumbnailService get instance => _instance;
  ThumbnailService._internal();

  final StreamController<ThumbnailEvent> _controller =
      StreamController<ThumbnailEvent>.broadcast();

  Stream<ThumbnailEvent> get stream => _controller.stream;

  // Cache for widgets that mount after event fires
  final Map<String, ThumbnailStatus> _statusCache = {};

  final Set<Future<void>> _writes = {};

  /// Returns [write], the making of a thumbnail, and keeps it for
  /// [waitForWrites] until it is done.
  Future<void> track(Future<void> write) {
    final tracked = write.whenComplete(() => _writes.remove(write));
    _writes.add(write);
    return tracked;
  }

  /// Waits for the thumbnails that are being made, but not forever. To be
  /// called before their folder is emptied: one that is put into place later
  /// would stay, and Windows does not delete a file that is open. One that did
  /// not end in time is not waited for again.
  Future<void> waitForWrites() async {
    if (_writes.isEmpty) return;
    final writes = _writes.toList();
    await Future.wait([
      for (final write in writes) write.then((_) {}, onError: (_) {}),
    ]).timeout(const Duration(seconds: 5), onTimeout: () => const []);
    _writes.removeAll(writes);
  }

  ThumbnailStatus? getStatus(String thumbnailPath) =>
      _statusCache[thumbnailPath];

  void emit(ThumbnailEvent event) {
    _statusCache[event.thumbnailPath] = event.status;
    _controller.add(event);
  }

  void clearCache(String thumbnailPath) {
    _statusCache.remove(thumbnailPath);
  }

  /// Clear all cached statuses. Call this when switching projects
  /// to prevent stale data and reduce memory usage.
  void clearAllCache() {
    _statusCache.clear();
  }

  /// Seed the cache with pre-fetched statuses to avoid individual DB queries.
  /// Called during gallery load to batch-prefetch thumbnail statuses.
  void seedCache(Map<String, ThumbnailStatus> statuses) {
    _statusCache.addAll(statuses);
  }

  void dispose() {
    _controller.close();
  }
}
