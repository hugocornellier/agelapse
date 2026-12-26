import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'cancellation_token.dart';
import 'log_service.dart';

/// Decodes a finished video once and counts its pictures (macOS and iOS).
///
/// FFmpeg's log cannot show every way VideoToolbox damages a video: a file
/// whose header does not fit its frames, or a frame without a picture, comes
/// with a full frame count and exit code 0. AVFoundation is what plays the
/// video afterwards, so what it can decode is what the user will see.
class VideoFrameCheck {
  VideoFrameCheck._();

  static const _channel = MethodChannel('com.agelapse/video_frame_check');

  /// AVFoundation errors that blame the file: decode failed, format not
  /// recognized, file failed to parse. Any other error (the app went to the
  /// background, no decoder free) says nothing about the video, and passes.
  static const _damageErrors = {-11821, -11828, -11829};

  /// This device has no decoder for the video, so it cannot be checked.
  static const _decoderNotFound = -11833;

  static int _nextId = 0;

  /// Decodes [video], which FFmpeg wrote [frames] frames to (null if it did
  /// not say) in [encodeTime]. Takes no longer than that encode did, or than
  /// [shortest] if that is more, and ends at once when [token] is cancelled.
  static Future<FrameCheck> check(
    File video,
    int? frames,
    CancellationToken token,
    Duration encodeTime, {
    Duration pause = const Duration(seconds: 1),
    Duration shortest = const Duration(seconds: 30),
  }) async {
    final Duration limit = encodeTime > shortest ? encodeTime : shortest;
    final watch = Stopwatch()..start();
    FrameCheck? bad;
    for (var attempt = 0; attempt < 5; attempt++) {
      // On iOS this also waits for the app to come back to the front.
      if (attempt > 0) {
        await Future.any([Future<void>.delayed(pause), token.whenCancelled]);
      }
      final Duration left = limit - watch.elapsed;
      if (token.isCancelled || left <= Duration.zero) break;
      final (check, askAgain) = await _decode(video, frames, token, left);
      if (check != null && check.problem == null) return check;
      // A decoder short of resources could fail on a good file; a damaged
      // file fails every time. If no second answer can be had, the first
      // stands: it costs one more encode, and this video is kept.
      if (check != null && bad != null) {
        return check.pictures! > bad.pictures! ? check : bad;
      }
      bad ??= check;
      if (!askAgain) break;
    }
    return bad ?? const FrameCheck();
  }

  /// What one decode says about [video], or null if nothing, and whether
  /// another may say more.
  static Future<(FrameCheck?, bool)> _decode(
    File video,
    int? frames,
    CancellationToken token,
    Duration limit,
  ) async {
    const unavailable = (null, false);
    final int id = _nextId++;
    final answer = Completer<Map<Object?, Object?>?>();
    // A decoder can hang, so its answer to the cancel is not waited for.
    void giveUp() {
      if (answer.isCompleted) return;
      answer.complete(null);
      unawaited(
        _channel.invokeMethod<void>('cancel', {'id': id}).catchError((_) {}),
      );
    }

    final watch = Stopwatch()..start();
    final timer = Timer(limit, giveUp);
    final Map<Object?, Object?>? reply;
    token.addListener(giveUp);
    try {
      unawaited(
        _channel
            .invokeMapMethod<Object?, Object?>('countFrames', {
              'id': id,
              'path': video.path,
            })
            .then(
              (reply) {
                if (!answer.isCompleted) answer.complete(reply);
              },
              onError: (Object e, StackTrace stackTrace) {
                if (!answer.isCompleted) answer.completeError(e, stackTrace);
              },
            ),
      );
      reply = await answer.future;
    } on MissingPluginException {
      _log('not available; not checked');
      return unavailable;
    } on PlatformException catch (e) {
      _log('failed (${e.message}); not checked');
      return unavailable;
    } finally {
      timer.cancel();
      token.removeListener(giveUp);
    }
    if (token.isCancelled) return unavailable;
    if (reply == null) {
      _log('no answer after ${watch.elapsed.inSeconds} s; not checked');
      return unavailable;
    }

    final int decoded = reply['frames'] as int? ?? 0;
    final int errorCode = reply['errorCode'] as int? ?? 0;
    final String result =
        '$decoded of ${frames ?? 'unknown'} frames '
        'in ${watch.elapsedMilliseconds} ms'
        '${errorCode != 0 ? ', error $errorCode (${reply['error']})' : ''}';
    if (errorCode != 0 && !_damageErrors.contains(errorCode)) {
      _log('decoded $result; not checked');
      return (null, errorCode != _decoderNotFound);
    }
    _log('decoded $result');
    final bool isBad =
        errorCode != 0 || decoded == 0 || decoded < (frames ?? 0);
    return (
      FrameCheck(
        pictures: decoded,
        problem: isBad ? 'decoded only $result' : null,
      ),
      true,
    );
  }

  static void _log(String message) =>
      LogService.instance.log('[VIDEO] Frame check: $message');
}

/// What decoding a video said about it.
class FrameCheck {
  const FrameCheck({this.problem, this.pictures});

  /// How its frames are damaged; null if they are not, or if it cannot be
  /// told.
  final String? problem;

  /// Pictures in it; null if it could not be decoded on this device.
  final int? pictures;
}
