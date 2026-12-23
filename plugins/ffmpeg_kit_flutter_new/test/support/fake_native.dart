import 'package:ffmpeg_kit_flutter_new/session_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the plugin's native side: answers the method channel the
/// way the Android, Apple, Linux and Windows layers do for sessions, and sends
/// log, statistics and completion events on the event channel. Each test file
/// runs in its own isolate, and FFmpegKitConfig initialises once per isolate,
/// so install one FakeNative per file (in setUpAll).
class FakeNative {
  static const _methods = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  static const _events = EventChannel('flutter.arthenica.com/ffmpeg_kit_event');

  final Map<int, Map<String, Object?>> sessions = {};
  final List<int> executed = [];
  final List<int> released = [];

  /// Log and statistics messages the native side still holds, per session.
  final Map<int, int> inTransmit = {};

  final Map<int, Map<String, Object?>> _evicted = {};
  MockStreamHandlerEventSink? _sink;
  int _nextId = 1;

  void install() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, _handle);
    messenger.setMockStreamHandler(
      _events,
      MockStreamHandler.inline(onListen: (_, sink) => _sink = sink),
    );
  }

  Future<Object?> _handle(MethodCall call) async {
    final args = (call.arguments as Map?) ?? const {};
    final int? id = args['sessionId'] as int?;
    switch (call.method) {
      case 'getArch':
      case 'getPackageName':
      case 'getPlatform':
        return 'test';
      case 'getLogLevel':
        return 32; // AV_LOG_INFO
      case 'ffmpegSession':
        return _create(1, (args['arguments'] as List).cast<String>());
      case 'ffprobeSession':
        return _create(2, (args['arguments'] as List).cast<String>());
      case 'mediaInformationSession':
        return _create(3, (args['arguments'] as List).cast<String>());
      case 'getSession':
        if (_evicted.containsKey(id)) {
          throw PlatformException(
            code: 'SESSION_NOT_FOUND',
            message: 'Session not found.',
          );
        }
        return sessions[id];
      case 'asyncFFmpegSessionExecute':
      case 'asyncFFprobeSessionExecute':
      case 'asyncMediaInformationSessionExecute':
        executed.add(id!);
        sessions[id]!
          ..['state'] = SessionState.running.index
          ..['startTime'] = DateTime(
            2026,
            12,
            1,
            0,
            0,
            1,
          ).millisecondsSinceEpoch;
        return null;
      case 'getMediaInformation':
        return sessions[id]?['mediaInformation'];
      case 'abstractSessionGetState':
        return sessions[id]?['state'];
      case 'abstractSessionGetReturnCode':
        return sessions[id]?['returnCode'];
      case 'messagesInTransmit':
        return inTransmit[id] ?? 0;
      case 'releaseSession':
        released.add(id!);
        return null;
      case 'abstractSessionThereAreAsynchronousMessagesInTransmit':
        return false;
      default:
        return null;
    }
  }

  Map<String, Object?> _create(int type, List<String> arguments) {
    final id = _nextId++;
    return sessions[id] = {
      'sessionId': id,
      'type': type,
      'createTime': DateTime(2026, 12, 1).millisecondsSinceEpoch,
      'startTime': 0,
      'command': arguments.join(' '),
      'state': SessionState.created.index,
      'returnCode': null,
    };
  }

  void log(int sessionId, String message, {int level = 32}) => _send({
    'FFmpegKitLogCallbackEvent': {
      'sessionId': sessionId,
      'level': level,
      'message': message,
    },
  });

  void statistics(int sessionId, {required int frame, int time = 0}) => _send({
    'FFmpegKitStatisticsCallbackEvent': {
      'sessionId': sessionId,
      'videoFrameNumber': frame,
      'videoFps': 25.0,
      'videoQuality': 28.0,
      'size': frame * 1000,
      'time': time,
      'bitrate': 512.0,
      'speed': 1.0,
    },
  });

  /// Marks the session finished with [returnCode] and sends its completion
  /// event. A session that ran to its end is completed whatever its return
  /// code; only an exception makes it failed. The event carries only the
  /// session id, as on Linux and Windows, unless [wholeSession] is set, as on
  /// Android, iOS and macOS.
  void complete(
    int sessionId,
    int returnCode, {
    Map<String, Object?>? mediaInformation,
    bool wholeSession = false,
  }) {
    final session = (sessions[sessionId] ?? _evicted[sessionId])!
      ..['state'] = SessionState.completed.index
      ..['returnCode'] = returnCode;
    if (mediaInformation != null) {
      session['mediaInformation'] = mediaInformation;
    }
    _send({
      'FFmpegKitCompleteCallbackEvent': wholeSession
          ? {...session}
          : {'sessionId': sessionId},
    });
  }

  /// Drops the session from the history while it keeps running, the way the
  /// native side does once 10 newer sessions push it out. Looking it up then
  /// fails with SESSION_NOT_FOUND, as on Android, iOS, macOS and Windows.
  void evict(int sessionId) {
    _evicted[sessionId] = sessions.remove(sessionId)!;
  }

  void _send(Object event) {
    final sink = _sink;
    if (sink == null) {
      throw StateError(
        'nothing listens on the event channel yet; '
        'call FFmpegKitConfig.init() first',
      );
    }
    sink.success(event);
  }
}

/// Lets queued events, and the method-channel calls they start, run to the
/// end.
Future<void> settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
