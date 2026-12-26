import 'dart:isolate';

/// Ends [isolate] as soon as it has finished what it is doing.
///
/// Not with [Isolate.immediate]: that can stop it while it creates an object
/// with a native finalizer, such as a cv.Mat, and then Dart can crash the whole
/// app when it cleans up after the isolate.
void endIsolate(Isolate isolate) =>
    isolate.kill(priority: Isolate.beforeNextEvent);

/// Manages active isolates, so that nobody has to wait for them any longer.
///
/// This singleton tracks all spawned isolates for stabilization operations,
/// allowing whoever waits for them to go on at once when cancellation is
/// requested.
///
/// Usage:
/// ```dart
/// final isolate = await Isolate.spawn(entryPoint, message);
/// IsolateManager.instance.register(isolate);
///
/// try {
///   final result = await receivePort.first;
///   return result;
/// } finally {
///   IsolateManager.instance.unregister(isolate);
///   endIsolate(isolate);
/// }
/// ```
class IsolateManager {
  IsolateManager._internal();

  static final IsolateManager _instance = IsolateManager._internal();

  /// The singleton instance.
  static IsolateManager get instance => _instance;

  /// Map of currently active isolates to their receive ports.
  final Map<Isolate, ReceivePort?> _activeIsolates = {};

  /// Number of currently active isolates.
  int get activeCount => _activeIsolates.length;

  /// Whether there are any active isolates.
  bool get hasActiveIsolates => _activeIsolates.isNotEmpty;

  /// Register an isolate for tracking.
  ///
  /// Call this immediately after spawning an isolate.
  void register(Isolate isolate, {ReceivePort? receivePort}) {
    _activeIsolates[isolate] = receivePort;
  }

  /// Unregister an isolate from tracking.
  ///
  /// Call this when an isolate completes normally (before killing it).
  void unregister(Isolate isolate) {
    _activeIsolates.remove(isolate);
  }

  /// Give up ALL active isolates.
  ///
  /// Whoever waits for one goes on at once. The isolate itself finishes what it
  /// is doing, for nobody, and ends, see [endIsolate].
  ///
  /// After calling this, [activeCount] will be 0.
  void killAll() {
    if (_activeIsolates.isEmpty) return;

    // Snapshot + clear before iterating so concurrent unregister() calls
    // (triggered when killed isolates' awaiters run their finally blocks)
    // can't mutate the map mid-iteration.
    final snapshot = List.of(_activeIsolates.entries);
    _activeIsolates.clear();

    for (final entry in snapshot) {
      try {
        entry.value?.close();
      } catch (_) {
        // Ignore errors when closing receive ports
      }
      try {
        endIsolate(entry.key);
      } catch (_) {
        // Ignore errors when killing isolates
      }
    }
  }

  /// Clear the tracking map without killing isolates.
  ///
  /// Use this only for cleanup when you're sure isolates are already dead.
  void clear() {
    _activeIsolates.clear();
  }
}
