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

  /// What is wrong with the frames of [video], which must hold at least
  /// [frames] pictures, or null if nothing is, or if it cannot be told.
  static Future<String?> problemWith(
    File video,
    int frames,
    CancellationToken token, {
    Duration pause = const Duration(seconds: 1),
  }) async {
    String? problem;
    for (var attempt = 0; attempt < 5; attempt++) {
      // On iOS this also waits for the app to come back to the front.
      if (attempt > 0) await Future<void>.delayed(pause);
      final _Verdict verdict = await _check(video, frames, token);
      if (token.isCancelled || verdict.isGood) return null;
      if (verdict.isUnavailable) break;
      // A decoder short of resources could fail on a good file; a damaged
      // file fails every time. If no second answer can be had, the first
      // stands: better to encode again than to publish a damaged video.
      if (verdict.problem != null && problem != null) return problem;
      problem ??= verdict.problem;
    }
    return problem;
  }

  static Future<_Verdict> _check(
    File video,
    int frames,
    CancellationToken token,
  ) async {
    if (token.isCancelled) return const _Verdict.unavailable();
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
      return const _Verdict.unavailable();
    } on MissingPluginException {
      _log('not available; not checked');
      return const _Verdict.unavailable();
    } on PlatformException catch (e) {
      _log('failed (${e.message}); not checked');
      return const _Verdict.unavailable();
    } finally {
      token.removeListener(cancel);
    }
    if (token.isCancelled || reply == null) {
      return const _Verdict.unavailable();
    }

    final int decoded = reply['frames'] as int? ?? 0;
    final int errorCode = reply['errorCode'] as int? ?? 0;
    final String result =
        '$decoded of $frames frames in ${watch.elapsedMilliseconds} ms'
        '${errorCode != 0 ? ', error $errorCode (${reply['error']})' : ''}';
    if (errorCode != 0 && !_damageErrors.contains(errorCode)) {
      _log('decoded $result; not checked');
      return errorCode == _decoderNotFound
          ? const _Verdict.unavailable()
          : const _Verdict.interrupted();
    }
    _log('decoded $result');
    return errorCode != 0 || decoded == 0 || decoded < frames
        ? _Verdict.bad('decoded only $result')
        : const _Verdict.good();
  }

  static void _log(String message) =>
      LogService.instance.log('[VIDEO] Frame check: $message');
}

/// What one decode says about a video.
class _Verdict {
  const _Verdict.good() : this._(isGood: true);
  const _Verdict.bad(String problem) : this._(problem: problem);

  /// Nothing, but the next decode may.
  const _Verdict.interrupted() : this._();

  /// Nothing, and neither will another.
  const _Verdict.unavailable() : this._(isUnavailable: true);

  const _Verdict._({
    this.problem,
    this.isGood = false,
    this.isUnavailable = false,
  });

  final String? problem;
  final bool isGood;
  final bool isUnavailable;
}
