import 'package:material_ui/material_ui.dart';

import '../services/database_helper.dart';
import '../services/log_service.dart';
import '../services/model_loading/model_service.dart';
import '../styles/styles.dart';
import '../utils/stabilizer_utils/stabilizer_utils.dart';
import 'confirm_action_dialog.dart';
import 'setting_list_tile.dart';

/// Settings rows that show how much storage each downloaded model package
/// uses, each with Remove. A removed package is downloaded again (after the
/// usual prompt) the next time a project needs it.
class ModelStorageSetting extends StatefulWidget {
  const ModelStorageSetting({
    super.key,
    required this.projectId,
    required this.cancelStabCallback,
    this.service,
    this.projectTypeOf,
  });

  final int projectId;

  /// Stops the current stabilization before the files it may use go away.
  final Future<void> Function() cancelStabCallback;

  /// Overrides [ModelService.instance] (tests).
  final ModelService? service;

  /// Overrides the database lookup of a project's type (tests).
  final Future<String?> Function(int projectId)? projectTypeOf;

  /// The name a package is shown under.
  static String labelFor(String package) => switch (package) {
    'pose_detection' => 'Pose models',
    'cat_detection' => 'Cat models',
    'dog_detection' => 'Dog models',
    'animal_detection' => 'Animal models (cats and dogs)',
    _ => package,
  };

  /// "12.3 MB", or "Not downloaded" for an empty folder.
  static String sizeText(int bytes) {
    if (bytes <= 0) return 'Not downloaded';
    return '${(bytes / 1000000).toStringAsFixed(1)} MB';
  }

  @override
  State<ModelStorageSetting> createState() => _ModelStorageSettingState();
}

class _ModelStorageSettingState extends State<ModelStorageSetting> {
  ModelService get _svc => widget.service ?? ModelService.instance;
  List<ModelStorageEntry>? _entries;
  String? _removing;

  @override
  void initState() {
    super.initState();
    _svc.changes.addListener(_refresh);
    _refresh();
  }

  @override
  void dispose() {
    _svc.changes.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final entries = await _svc.storage();
      if (mounted) setState(() => _entries = entries);
    } catch (e) {
      LogService.instance.log('ModelStorageSetting: storage failed: $e');
      if (mounted) setState(() => _entries = const []);
    }
  }

  Future<void> _remove(ModelStorageEntry entry) async {
    final packs = ModelService.packsUsing(entry.package);
    final projectTypeOf =
        widget.projectTypeOf ?? DB.instance.getProjectTypeByProjectId;
    final projectType = await projectTypeOf(widget.projectId);
    final usedHere = packs.contains(
      ModelService.packForProjectType(projectType),
    );
    if (!mounted) return;
    final ok = await ConfirmActionDialog.showSimpleConfirmation(
      context,
      title: 'Remove ${ModelStorageSetting.labelFor(entry.package)}?',
      description:
          'This frees ${ModelStorageSetting.sizeText(entry.bytes)}. '
          '${usedHere ? 'This project uses these models, so it will ask to download them again before it stabilizes new photos.' : 'Projects that use them will ask to download them again.'}',
      titleIcon: Icons.delete_outline_rounded,
      confirmText: 'Remove',
    );
    if (!ok || !mounted) return;
    setState(() => _removing = entry.package);
    try {
      if (usedHere) await widget.cancelStabCallback();
      await stopModelUsers(entry.package);
      await _svc.removePackage(entry.package);
    } catch (e, st) {
      LogService.instance.log('ModelStorageSetting: remove failed: $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not remove the models.')),
        );
      }
    } finally {
      if (mounted) setState(() => _removing = null);
      await _refresh();
    }
  }

  @override
  Widget build(BuildContext context) {
    final entries = _entries;
    if (entries == null) return const SizedBox.shrink();
    return Column(
      children: [
        for (var i = 0; i < entries.length; i++)
          SettingListTile(
            key: ValueKey('model-storage-${entries[i].package}'),
            title: ModelStorageSetting.labelFor(entries[i].package),
            showInfo: i == 0,
            infoContent:
                'Face projects use models built into the app. Pose, cat and '
                'dog models are downloaded once, the first time a project '
                'needs them, and then work offline. Removing them frees the '
                'space; they are downloaded again when needed.',
            showDivider: i != entries.length - 1,
            contentWidget: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  ModelStorageSetting.sizeText(entries[i].bytes),
                  key: ValueKey('model-storage-size-${entries[i].package}'),
                  style: TextStyle(
                    color: AppColors.settingsTextSecondary,
                    fontSize: AppTypography.sm,
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  key: ValueKey('model-storage-remove-${entries[i].package}'),
                  onPressed: entries[i].bytes > 0 && _removing == null
                      ? () => _remove(entries[i])
                      : null,
                  child: Text(
                    _removing == entries[i].package ? 'Removing...' : 'Remove',
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Disposes the cached detectors that hold [package]'s models, so the next
/// use loads (or asks for) the files again. Pose detectors live in each
/// FaceStabilizer and are dropped when stabilization is cancelled.
Future<void> stopModelUsers(String package) async {
  final packs = ModelService.packsUsing(package);
  if (packs.contains(ModelPack.cat)) await StabUtils.disposeCatDetector();
  if (packs.contains(ModelPack.dog)) await StabUtils.disposeDogDetector();
}
