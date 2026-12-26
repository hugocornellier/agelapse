import 'dart:async';

import 'package:agelapse/utils/platform_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Permission numbers of permission_handler.
const int photos = 9, photosAddOnly = 10, storage = 15;

/// Permission states of permission_handler.
const int denied = 0, granted = 1, restricted = 2, limited = 3, never = 4;

/// A phone's answers to the permission, version and gallery plugins, and a
/// record of what they were asked. Which phone it is comes from
/// defaultTargetPlatform; every test sets that itself.
class FakePhone {
  int? androidVersion = 34;

  /// What a status check says. Not named: not asked yet.
  final Map<int, int> status = {};

  /// What the user answers; that is also the status from then on.
  int answer = granted;

  /// Set: the question stays on the screen until this completes.
  Completer<void>? open;

  /// An app built without the photo permission code: a request says "never"
  /// at once and the status stays "not asked yet".
  bool withoutPhotoCode = false;

  /// Set: every permission call fails with this.
  PlatformException? broken;

  bool copyWorks = true;

  final List<int> asked = [];
  final List<Map<Object?, Object?>> copies = [];
  int settingsOpened = 0;
  bool _asking = false;

  static const _permissions = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );
  static const _device = MethodChannel('dev.fluttercommunity.plus/device_info');
  static const _gallery = MethodChannel('com.fluttercandies/saver_gallery');

  void install() {
    debugIsMobileOverride = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_permissions, _permission);
    messenger.setMockMethodCallHandler(_device, (call) async {
      final version = androidVersion;
      if (version == null) throw PlatformException(code: 'no version');
      return _androidInfo(version);
    });
    messenger.setMockMethodCallHandler(_gallery, (call) async {
      if (call.method != 'saveFileToGallery') return null;
      copies.add(call.arguments as Map<Object?, Object?>);
      return {
        'isSuccess': copyWorks,
        'errorMessage': copyWorks ? null : 'disk full',
      };
    });
  }

  void remove() {
    debugIsMobileOverride = null;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [_permissions, _device, _gallery]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  }

  List<Object?> get albums => [for (final c in copies) c['albumPath']];

  Future<Object?> _permission(MethodCall call) async {
    if (call.method == 'openAppSettings') {
      settingsOpened++;
      return true;
    }
    if (broken != null) throw broken!;
    if (call.method == 'checkPermissionStatus') {
      return status[call.arguments as int] ?? denied;
    }
    if (call.method != 'requestPermissions') return null;
    // As the real plugins do.
    if (_asking) {
      throw PlatformException(
        code: 'ERROR_ALREADY_REQUESTING_PERMISSIONS',
        message: 'A request for permissions is already running',
      );
    }
    final id = (call.arguments as List).single as int;
    asked.add(id);
    if (withoutPhotoCode) return {id: never};
    if (status.containsKey(id) && status[id] != denied) return {id: status[id]};
    _asking = true;
    try {
      await open?.future;
    } finally {
      _asking = false;
    }
    status[id] = answer;
    return {id: answer};
  }

  static Map<String, Object?> _androidInfo(int version) => {
    'version': {
      'baseOS': '',
      'codename': 'REL',
      'incremental': '1',
      'previewSdkInt': 0,
      'release': '1',
      'sdkInt': version,
      'securityPatch': '',
    },
    for (final key in const [
      'board',
      'bootloader',
      'brand',
      'device',
      'display',
      'fingerprint',
      'hardware',
      'host',
      'id',
      'manufacturer',
      'model',
      'product',
      'name',
      'tags',
      'type',
    ])
      key: 'test',
    for (final key in const [
      'supported32BitAbis',
      'supported64BitAbis',
      'supportedAbis',
      'systemFeatures',
    ])
      key: <String>[],
    for (final key in const [
      'time',
      'freeDiskSize',
      'totalDiskSize',
      'physicalRamSize',
      'availableRamSize',
    ])
      key: 1,
    'isPhysicalDevice': true,
    'isLowRamDevice': false,
  };
}
