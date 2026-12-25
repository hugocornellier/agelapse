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
  /// background, no decoder free) says nothing about the video.
  static const _damageErrors = {-11821, -11828, -11829};

  static int _nextId = 0;

  /// What is wrong with the frames of [video], which must hold at least
  /// [frames] pictures, or null if nothing is, or if it cannot be told.
  static Future<String?> problemWith(
    File video,
    int frames,
    CancellationToken token,
  ) async {
    // A decoder short of resources could fail on a good file; a damaged file
    // fails every time.
    final first = await _check(video, frames, token);
    if (first == null || token.isCancelled) return null;
    final second = await _check(video, frames, token);
    return second == null ? null : first;
  }

  static Future<String?> _check(
    File video,
    int frames,
    CancellationToken token,
  ) async {
    if (token.isCancelled) return null;
    final int id = _nextId++;
    void cancel() => unawaited(
      _channel.invokeMethod<void>('cancel', {'id': id}).catchError((_) {}),
    );

    final watch = Stopwatch()..start();
    final Map<Object?, Object?>? reply;
    token.addListener(cancel);
    try {
      reply = await _channel
          .invokeMapMethod<Object?, Object?>('countFrames', {
            'id': id,
            'path': video.path,
          })
          .timeout(Duration(seconds: 60 + frames ~/ 4));
    } on TimeoutException {
      cancel();
      _log('no answer after ${watch.elapsed.inSeconds} s; not checked');
      return null;
    } on MissingPluginException {
      _log('not available; not checked');
      return null;
    } on PlatformException catch (e) {
      _log('failed (${e.message}); not checked');
      return null;
    } finally {
      token.removeListener(cancel);
    }
    if (token.isCancelled || reply == null) return null;

    final int decoded = reply['frames'] as int? ?? 0;
    final int errorCode = reply['errorCode'] as int? ?? 0;
    final String result =
        '$decoded of $frames frames in ${watch.elapsedMilliseconds} ms'
        '${errorCode != 0 ? ', error $errorCode (${reply['error']})' : ''}';
    if (errorCode != 0 && !_damageErrors.contains(errorCode)) {
      _log('decoded $result; not checked');
      return null;
    }
    _log('decoded $result');
    return errorCode != 0 || decoded == 0 || decoded < frames
        ? 'decoded only $result'
        : null;
  }

  static void _log(String message) =>
      LogService.instance.log('[VIDEO] Frame check: $message');
}
