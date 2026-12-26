import 'dart:async';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:permission_handler/permission_handler.dart';
import 'package:saver_gallery/saver_gallery.dart';

import '../services/async_mutex.dart';
import '../services/database_helper.dart';
import '../services/log_service.dart';
import '../widgets/info_dialog.dart';
import 'navigator_key.dart';
import 'settings_utils.dart';

/// What the phone lets AgeLapse do when it adds a photo to the camera roll.
enum CameraRollAccess {
  /// Add it, and put it in the album "AgeLapse Exports".
  album,

  /// Add it without an album: an iPhone that allows adding photos only, or
  /// shows AgeLapse a few selected photos, has no albums for us.
  noAlbum,

  /// The user (or a parental control) said no.
  refused,
}

enum CameraRollResult { saved, refused, failed }

/// Copies photos to the phone's camera roll and asks for the permission that
/// needs. Phones only.
///
/// Only a real "no" counts as [CameraRollAccess.refused]. Anything unclear (an
/// error, an answer that never comes, an unknown Android version) means: try
/// the copy, and ask again next time.
class CameraRoll {
  static const String settingKey = 'save_to_camera_roll';
  static const String album = 'AgeLapse Exports';

  static const String _notAllowed =
      'AgeLapse is not allowed to add photos to your camera roll';

  /// Goes up each time a refused photo turned the setting off, so that a
  /// settings sheet that is open can follow.
  static final ValueNotifier<int> turnedOffCount = ValueNotifier(0);

  /// The phone can show one permission question at a time, and a second request
  /// fails while one is open. So one caller at a time.
  static final AsyncMutex _asking = AsyncMutex();

  /// After this long without an answer the next photo may ask again.
  @visibleForTesting
  static Duration answerLimit = const Duration(minutes: 2);

  /// Asks for the permission a copy needs, when it is not there yet.
  static Future<CameraRollAccess> requestAccess() => _asking.protect(_request);

  static Future<CameraRollAccess> _request() async {
    final android = defaultTargetPlatform == TargetPlatform.android;
    try {
      return await (android ? _requestAndroid() : _requestIos()).timeout(
        answerLimit,
      );
    } catch (e) {
      LogService.instance.log('Camera roll permission unknown: $e');
      return android ? CameraRollAccess.album : CameraRollAccess.noAlbum;
    }
  }

  /// From Android 10 an app may add its own photos without any permission.
  static Future<CameraRollAccess> _requestAndroid() async {
    final info = await DeviceInfoPlugin().androidInfo;
    if (info.version.sdkInt >= 29) return CameraRollAccess.album;
    final status = await Permission.storage.request();
    return status.isGranted ? CameraRollAccess.album : CameraRollAccess.refused;
  }

  /// Never asks for full access: adding photos does not need it.
  static Future<CameraRollAccess> _requestIos() async {
    if (await Permission.photos.status.isGranted) return CameraRollAccess.album;
    final status = await Permission.photosAddOnly.request();
    if (status.isGranted || status.isLimited) return CameraRollAccess.noAlbum;
    // After a real "no" iOS itself reports it as refused. Still "not asked
    // yet" means that nobody was asked: the app was built without the photo
    // permission code (PERMISSION_PHOTOS). iOS then asks during the copy.
    if (await Permission.photosAddOnly.status.isDenied) {
      throw StateError('no photo permission code in this build');
    }
    return CameraRollAccess.refused;
  }

  /// Saves one photo because the user asked for it. Leaves the setting alone.
  static Future<CameraRollResult> save(String filePath) async =>
      _copy(filePath, await requestAccess());

  /// Copies a photo that was just taken, when "Save to camera roll" is on.
  ///
  /// On a refusal the setting is turned off and one dialog says so, once
  /// [dialogAfter] is done. Never throws, and nobody should wait for it: it can
  /// take as long as the user needs to answer.
  static Future<void> copyNewPhoto(
    String filePath, {
    Future<void>? dialogAfter,
  }) async {
    try {
      var turnedOff = false;
      final access = await _asking.protect(() async {
        // Read here, not before: the photo in front may have turned it off.
        if (!await SettingsUtil.loadSaveToCameraRoll()) return null;
        final access = await _request();
        // Without a screen to explain it on, leave the setting alone.
        if (access == CameraRollAccess.refused &&
            navigatorKey.currentContext != null) {
          await DB.instance.setSettingByTitle(settingKey, 'false');
          turnedOff = true;
          turnedOffCount.value++;
        }
        return access;
      });
      if (access == null) return;
      await _copy(filePath, access);
      if (!turnedOff) return;
      await dialogAfter;
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) await showTurnedOff(context);
    } catch (e) {
      LogService.instance.log('Error copying photo to camera roll: $e');
    }
  }

  static Future<CameraRollResult> _copy(
    String filePath,
    CameraRollAccess access,
  ) async {
    if (access == CameraRollAccess.refused) {
      LogService.instance.log('Not copied to camera roll: not allowed');
      return CameraRollResult.refused;
    }
    try {
      final result = await SaverGallery.saveFile(
        fileName: path.basename(filePath),
        filePath: filePath,
        skipIfExists: false,
        albumPath: access == CameraRollAccess.album ? album : null,
      );
      if (result.isSuccess) {
        LogService.instance.log('Image saved to gallery: $result');
        return CameraRollResult.saved;
      }
      LogService.instance.log(
        'Failed to save image to gallery: ${result.errorMessage}',
      );
    } catch (e) {
      LogService.instance.log('Error saving image to gallery: $e');
    }
    return CameraRollResult.failed;
  }

  /// Says that "Save to camera roll" is now off, and why.
  static Future<void> showTurnedOff(BuildContext context) {
    final access = defaultTargetPlatform == TargetPlatform.android
        ? 'storage access'
        : 'photo access';
    return showStyledInfoDialog(
      context,
      '$_notAllowed, so "Save to camera roll" is now off. Your photos are safe '
      'in AgeLapse.\n\n'
      'To copy new photos, allow $access in Settings, then turn it on again.',
      title: 'Permission needed',
      primaryActionLabel: 'Open settings',
      onPrimaryAction: () => unawaited(openAppSettings()),
    );
  }

  /// Tells the user what [save] did.
  static void showResult(BuildContext context, CameraRollResult result) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(switch (result) {
          CameraRollResult.saved => 'Saved to Photos',
          CameraRollResult.refused => '$_notAllowed.',
          CameraRollResult.failed => 'Could not save to Photos',
        }),
        action: result == CameraRollResult.refused
            ? SnackBarAction(
                label: 'Open settings',
                onPressed: () => unawaited(openAppSettings()),
              )
            : null,
      ),
    );
  }
}
