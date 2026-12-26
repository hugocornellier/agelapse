import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/services/cancellation_token.dart';
import 'package:agelapse/services/video_frame_check.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.agelapse/video_frame_check');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final video = File('/tmp/video.mp4');

  late List<MethodCall> calls;
  setUp(() => calls = []);
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  /// Answers each countFrames call with the next of [replies].
  void answer(List<Map<String, Object?>> replies) {
    var next = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'countFrames' ? replies[next++] : null;
    });
  }

  Map<String, Object?> decoded(int frames, [int errorCode = 0]) => {
    'frames': frames,
    'errorCode': errorCode,
    'error': errorCode == 0 ? '' : 'Cannot Decode',
  };

  Future<FrameCheck> checkAll(int? frames, {CancellationToken? token}) =>
      VideoFrameCheck.check(
        video,
        frames,
        token ?? CancellationToken(),
        Duration.zero,
        pause: Duration.zero,
      );

  Future<String?> check(int? frames) async => (await checkAll(frames)).problem;

  test('every frame decoded', () async {
    answer([decoded(30)]);
    expect(await check(30), isNull);
    expect((calls.single.arguments as Map)['path'], video.path);
  });

  test('more frames than required are fine', () async {
    answer([decoded(31)]);
    expect(await check(30), isNull);
  });

  test('the pictures are counted, also in a damaged video', () async {
    answer([decoded(30)]);
    expect((await checkAll(30)).pictures, 30);
    answer([decoded(12, -11821), decoded(14, -11821)]);
    expect((await checkAll(30)).pictures, 14);
    answer([decoded(14, -11821), decoded(12, -11821)]);
    expect((await checkAll(30)).pictures, 14);
    answer([decoded(0, -11833)]);
    expect((await checkAll(30)).pictures, isNull);
  });

  test('without a count only an unreadable video is a problem', () async {
    answer([decoded(3)]);
    expect(await check(null), isNull);
    answer([decoded(0), decoded(0)]);
    expect(await check(null), isNotNull);
    answer([decoded(3, -11829), decoded(3, -11829)]);
    expect(await check(null), contains('-11829'));
  });

  test('a decoder that does not answer is given up', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'countFrames'
          ? Completer<Map<String, Object?>>().future
          : null;
    });
    Future<Duration> timeFor(Duration encodeTime) async {
      final watch = Stopwatch()..start();
      final result = await VideoFrameCheck.check(
        video,
        30,
        CancellationToken(),
        encodeTime,
        shortest: const Duration(milliseconds: 20),
      );
      expect(result.problem, isNull);
      return watch.elapsed;
    }

    expect(await timeFor(Duration.zero), lessThan(const Duration(seconds: 5)));
    expect(calls.map((c) => c.method), ['countFrames', 'cancel']);
    expect(
      await timeFor(const Duration(milliseconds: 300)),
      greaterThanOrEqualTo(const Duration(milliseconds: 290)),
      reason: 'a long encode allows a long check',
    );
  });

  test('missing frames and decode errors are a problem', () async {
    answer([decoded(29), decoded(29)]);
    expect(await check(30), contains('29 of 30'));
    answer([decoded(0, -11821), decoded(0, -11821)]);
    expect(await check(100), contains('0 of 100'));
    answer([decoded(30, -11829), decoded(30, -11829)]);
    expect(await check(30), contains('-11829'));
  });

  test('a problem that does not come back is not one', () async {
    answer([decoded(12, -11821), decoded(30)]);
    expect(await check(30), isNull);
    expect(calls, hasLength(2));
  });

  test('a problem stands when no second answer can be had', () async {
    var asked = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (asked++ == 0) return decoded(12, -11821);
      throw PlatformException(code: 'gone');
    });
    expect(await check(30), contains('12 of 30'));
    expect(asked, 2);
  });

  test('a device without a decoder for the video is asked once', () async {
    answer([decoded(0, -11833)]);
    expect(await check(30), isNull);
    expect(calls, hasLength(1));
  });

  // Operation interrupted: the app went to the background.
  const interrupted = -11847;

  test('an interrupted check starts over', () async {
    answer([decoded(12, interrupted), decoded(30)]);
    expect(await check(30), isNull);
    expect(calls, hasLength(2));
    answer([
      decoded(12, interrupted),
      decoded(0, -11821),
      decoded(12, interrupted),
      decoded(0, -11821),
    ]);
    expect(await check(30), contains('-11821'));
  });

  test('a check that is always interrupted says nothing', () async {
    answer(List.filled(5, decoded(12, interrupted)));
    expect(await check(30), isNull);
    expect(calls, hasLength(5));
  });

  test('no plugin and a failing plugin say nothing', () async {
    expect(await check(30), isNull);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      throw PlatformException(code: 'X');
    });
    expect(await check(30), isNull);
    expect(calls, hasLength(1), reason: 'asking again would not help');
  });

  test('a cancel stops the decoder', () async {
    final token = CancellationToken();
    final reply = Completer<Map<String, Object?>>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'countFrames') return reply.future;
      reply.complete(decoded(3));
      return null;
    });
    final result = checkAll(30, token: token);
    await Future<void>.delayed(Duration.zero);
    token.cancel();
    expect((await result).problem, isNull);
    expect(calls.map((c) => c.method), ['countFrames', 'cancel']);
    expect(
      (calls[0].arguments as Map)['id'],
      (calls[1].arguments as Map)['id'],
    );
  });

  test('a cancel does not wait for a decoder that hangs', () async {
    // The first decode answers [first], the next never.
    Future<FrameCheck> cancelled(List<Map<String, Object?>> first) async {
      calls.clear();
      final hanging = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'countFrames' && calls.length <= first.length) {
          return first[calls.length - 1];
        }
        if (call.method == 'countFrames') hanging.complete();
        return Completer<Map<String, Object?>>().future;
      });
      final token = CancellationToken();
      final result = checkAll(30, token: token);
      await hanging.future;
      token.cancel();
      final check = await result.timeout(const Duration(seconds: 5));
      expect(calls.last.method, 'cancel');
      return check;
    }

    expect((await cancelled([])).problem, isNull);
    // What the first decode found is not lost.
    expect(
      (await cancelled([decoded(12, -11821)])).problem,
      contains('12 of 30'),
    );
  });

  test('a cancel ends the wait for the next attempt', () async {
    answer([decoded(12, interrupted)]);
    final token = CancellationToken();
    final result = VideoFrameCheck.check(
      video,
      30,
      token,
      Duration.zero,
      pause: const Duration(seconds: 25),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    token.cancel();
    final check = await result.timeout(const Duration(seconds: 5));
    expect(check.problem, isNull);
    expect(calls, hasLength(1));
  });
}
