import 'dart:io';

import 'package:agelapse/models/video_background.dart';
import 'package:agelapse/models/video_codec.dart';
import 'package:agelapse/services/database_helper.dart';
import 'package:agelapse/utils/dir_utils.dart';
import 'package:agelapse/utils/settings_utils.dart';
import 'package:agelapse/utils/test_mode.dart' as test_config;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// One loader: [saved] is a value unlike the default, [loaded] what the loader
/// has to give back for it, [byDefault] what it gives when nothing is saved.
class _Loader {
  const _Loader(
    this.key,
    this.load, {
    required this.saved,
    required this.loaded,
    required this.byDefault,
    this.shared = false,
  });

  final String key;
  final Future<Object> Function(String projectId) load;
  final String saved;
  final Object loaded;
  final Object byDefault;

  /// True when all projects share one value.
  final bool shared;
}

_Loader _flag(
  String key,
  Future<bool> Function(String projectId) load, {
  bool byDefault = false,
  bool shared = false,
}) => _Loader(
  key,
  load,
  saved: '${!byDefault}',
  loaded: !byDefault,
  byDefault: byDefault,
  shared: shared,
);

final _loaders = <_Loader>[
  // Shared by all projects.
  _flag(
    'save_to_camera_roll',
    (_) => SettingsUtil.loadSaveToCameraRoll(),
    shared: true,
  ),
  _flag(
    'enable_notifications',
    (_) => SettingsUtil.loadNotificationSetting(),
    byDefault: true,
    shared: true,
  ),
  _Loader(
    'watermark_opacity',
    (_) => SettingsUtil.loadWatermarkOpacity(),
    saved: '0.3',
    loaded: '0.3',
    byDefault: '0.7',
    shared: true,
  ),
  _Loader(
    'watermark_position',
    (_) => SettingsUtil.loadWatermarkPosition(),
    saved: 'Upper right',
    loaded: 'Upper right',
    byDefault: 'Lower left',
    shared: true,
  ),
  _Loader(
    'theme',
    (_) => SettingsUtil.loadTheme(),
    saved: 'light',
    loaded: 'light',
    byDefault: 'dark',
    shared: true,
  ),
  // Per project.
  _flag(
    'project_notifications_enabled',
    SettingsUtil.loadProjectNotificationSetting,
    byDefault: true,
  ),
  _flag(
    'framerate_is_default',
    SettingsUtil.loadFramerateIsDefault,
    byDefault: true,
  ),
  _flag('camera_mirror', SettingsUtil.loadCameraMirror, byDefault: true),
  _flag('enable_watermark', SettingsUtil.loadWatermarkSetting),
  _flag(
    'auto_compile_video',
    SettingsUtil.loadAutoCompileVideo,
    byDefault: true,
  ),
  _flag('opened_nonempty_gallery', SettingsUtil.hasOpenedNonEmptyGallery),
  _flag('has_taken_first_photo', SettingsUtil.hasTakenFirstPhoto),
  _flag('has_viewed_first_video', SettingsUtil.hasSeenFirstVideo),
  _flag('has_opened_notif_page', SettingsUtil.hasOpenedNotifPage),
  _flag('has_seen_guide_mode_tut', SettingsUtil.hasSeenGuideModeTut),
  _flag(
    'gallery_date_labels_enabled',
    SettingsUtil.loadGalleryDateLabelsEnabled,
  ),
  _flag(
    'gallery_raw_date_labels_enabled',
    SettingsUtil.loadGalleryRawDateLabelsEnabled,
  ),
  _flag('export_date_stamp_enabled', SettingsUtil.loadExportDateStampEnabled),
  // 'auto' means on for computers, where unit tests run.
  _flag('lossless_storage', SettingsUtil.loadLosslessStorage, byDefault: true),
  _Loader(
    'daily_notification_time',
    SettingsUtil.loadDailyNotificationTime,
    saved: '08:15',
    loaded: '08:15',
    byDefault: 'not set',
  ),
  _Loader(
    'camera_flash',
    SettingsUtil.loadCameraFlash,
    saved: 'off',
    loaded: 'off',
    byDefault: 'auto',
  ),
  _Loader(
    'framerate',
    SettingsUtil.loadFramerate,
    saved: '30',
    loaded: 30,
    byDefault: 14,
  ),
  _Loader(
    'aspect_ratio',
    SettingsUtil.loadAspectRatio,
    saved: '4:3',
    loaded: '4:3',
    byDefault: '16:9',
  ),
  _Loader(
    'video_resolution',
    SettingsUtil.loadVideoResolution,
    saved: '4K',
    loaded: '4K',
    byDefault: '1080p',
  ),
  _Loader(
    'selected_guide_photo',
    SettingsUtil.loadSelectedGuidePhoto,
    saved: '12',
    loaded: '12',
    byDefault: 'not set',
  ),
  _Loader(
    'project_orientation',
    SettingsUtil.loadProjectOrientation,
    saved: 'portrait',
    loaded: 'portrait',
    byDefault: 'landscape',
  ),
  _Loader(
    'eyeOffsetXLandscape',
    SettingsUtil.loadOffsetXCurrentOrientation,
    saved: '0.05',
    loaded: '0.05',
    byDefault: '0.035',
  ),
  _Loader(
    'eyeOffsetYLandscape',
    SettingsUtil.loadOffsetYCurrentOrientation,
    saved: '0.5',
    loaded: '0.5',
    byDefault: '0.421875',
  ),
  _Loader(
    'guideOffsetXPortrait',
    (id) => SettingsUtil.loadGuideOffsetXCustomOrientation(id, 'portrait'),
    saved: '0.2',
    loaded: '0.2',
    byDefault: '0.09',
  ),
  _Loader(
    'guideOffsetYPortrait',
    (id) => SettingsUtil.loadGuideOffsetYCustomOrientation(id, 'portrait'),
    saved: '0.5',
    loaded: '0.5',
    byDefault: '0.421875',
  ),
  _Loader(
    'gridAxisCount',
    SettingsUtil.loadGridAxisCount,
    saved: '3',
    loaded: 3,
    byDefault: 5,
  ),
  _Loader(
    'gallery_grid_mode',
    SettingsUtil.loadGalleryGridMode,
    saved: 'manual',
    loaded: 'manual',
    byDefault: 'auto',
  ),
  _Loader(
    'inspection_columns',
    SettingsUtil.loadInspectionColumns,
    saved: '3',
    loaded: 3,
    byDefault: 2,
  ),
  _Loader(
    'grid_mode_index',
    SettingsUtil.loadGridModeIndex,
    saved: '2',
    loaded: 2,
    byDefault: 0,
  ),
  _Loader(
    'background_color',
    SettingsUtil.loadBackgroundColor,
    saved: '#ff0000',
    loaded: '#FF0000',
    byDefault: '#000000',
  ),
  _Loader(
    'video_codec',
    SettingsUtil.loadVideoCodec,
    saved: 'hevc',
    // HEVC is off on Windows, see VideoCodec.availableCodecs.
    loaded: Platform.isWindows ? VideoCodec.h264 : VideoCodec.hevc,
    byDefault: VideoCodec.h264,
  ),
  _Loader(
    'video_background',
    SettingsUtil.loadVideoBackground,
    saved: '#112233',
    // Two of these are never equal, so look at what is in it.
    loaded: isA<VideoBackground>()
        .having((b) => b.solidColorHex, 'solidColorHex', '#112233')
        .having((b) => b.keepTransparent, 'keepTransparent', isFalse),
    byDefault: const VideoBackground.transparent(),
  ),
  _Loader(
    'blur_zoom',
    SettingsUtil.loadBlurZoom,
    saved: '1.5',
    loaded: 1.5,
    byDefault: 3.0,
  ),
  _Loader(
    'blur_strength',
    SettingsUtil.loadBlurStrength,
    saved: '2.0',
    loaded: 2.0,
    byDefault: 1.0,
  ),
  _Loader(
    'camera_timer_duration',
    SettingsUtil.loadCameraTimer,
    saved: '10',
    loaded: 10,
    byDefault: 0,
  ),
  _Loader(
    'gallery_date_format',
    SettingsUtil.loadGalleryDateFormat,
    saved: 'yyyy',
    loaded: 'yyyy',
    byDefault: 'MM/yy',
  ),
  _Loader(
    'gallery_date_stamp_font',
    SettingsUtil.loadGalleryDateStampFont,
    saved: 'Roboto',
    loaded: 'Roboto',
    byDefault: 'Inter',
  ),
  _Loader(
    'gallery_date_stamp_size',
    SettingsUtil.loadGalleryDateStampSize,
    saved: '6',
    loaded: 6,
    byDefault: 4,
  ),
  _Loader(
    'export_date_stamp_position',
    SettingsUtil.loadExportDateStampPosition,
    saved: 'upper left',
    loaded: 'upper left',
    byDefault: 'lower right',
  ),
  _Loader(
    'export_date_stamp_format',
    SettingsUtil.loadExportDateStampFormat,
    saved: 'yyyy',
    loaded: 'yyyy',
    byDefault: 'MMM dd, yyyy',
  ),
  _Loader(
    'export_date_stamp_size',
    SettingsUtil.loadExportDateStampSize,
    saved: '5',
    loaded: 5,
    byDefault: 3,
  ),
  _Loader(
    'export_date_stamp_opacity',
    SettingsUtil.loadExportDateStampOpacity,
    saved: '0.4',
    loaded: 0.4,
    byDefault: 1.0,
  ),
  _Loader(
    'export_date_stamp_font',
    SettingsUtil.loadExportDateStampFont,
    saved: 'Roboto',
    loaded: 'Roboto',
    byDefault: '_same_as_gallery',
  ),
  _Loader(
    'export_date_stamp_margin',
    SettingsUtil.loadExportDateStampMargin,
    saved: '4',
    loaded: 4,
    byDefault: 2,
  ),
  _Loader(
    'export_date_stamp_margin_h',
    SettingsUtil.loadExportDateStampMarginH,
    saved: '3.5',
    loaded: 3.5,
    byDefault: 2.0,
  ),
  _Loader(
    'export_date_stamp_margin_v',
    SettingsUtil.loadExportDateStampMarginV,
    saved: '3.5',
    loaded: 3.5,
    byDefault: 2.0,
  ),
];

/// Every loader reads what the settings sheet saved, in the scope it was saved
/// in, and gives the default only when nothing was saved.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;

  setUpAll(() async {
    test_config.isTestMode = true;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final docs = await DirUtils.getAppDocumentsDirPath();
    // Never anywhere near the user's real data.
    expect(p.isWithin(Directory.systemTemp.path, docs), isTrue);
    await DB.instance.createTablesIfNotExist();
    db = await DB.instance.database;
  });

  tearDownAll(() async {
    final docs = await DirUtils.getAppDocumentsDirPath();
    if (p.isWithin(Directory.systemTemp.path, docs)) {
      await db.close();
      await Directory(docs).delete(recursive: true);
    }
  });

  setUp(() => db.delete('Setting'));

  for (final l in _loaders) {
    group(l.key, () {
      final own = l.shared ? DB.globalSettingFlag : '1';
      final others = l.shared ? ['1'] : ['2', DB.globalSettingFlag];

      test('gives back the saved value', () async {
        await DB.instance.setSettingByTitle(l.key, l.saved, own);
        expect(await l.load('1'), l.loaded);
      });

      test('gives the default when nothing is saved', () async {
        expect(await l.load('1'), l.byDefault);
        // Reading must not leave a changed value behind.
        expect(await l.load('1'), l.byDefault);
      });

      test(
        l.shared
            ? 'ignores a value saved for one project'
            : 'ignores what is saved for another project or for all',
        () async {
          for (final scope in others) {
            await DB.instance.setSettingByTitle(l.key, l.saved, scope);
          }
          expect(await l.load('1'), l.byDefault);
        },
      );
    });
  }

  test('a setting that does not exist is an error, not a default', () async {
    await expectLater(
      DB.instance.getSettingValueByTitle('no_such_setting'),
      throwsArgumentError,
    );
  });

  test('a value that cannot be used gives the fallback', () async {
    await DB.instance.setSettingByTitle('framerate', 'fast', '1');
    await DB.instance.setSettingByTitle('background_color', 'red', '1');
    expect(await SettingsUtil.loadFramerate('1'), 14);
    expect(await SettingsUtil.loadBackgroundColor('1'), '#000000');
  });
}
