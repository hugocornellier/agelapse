import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/shared_photo_logic.dart';
import '../services/shared_photo_storage.dart';
import '../styles/styles.dart';

/// What the user picked in a [showSharedChoiceDialog]: [primary] is true for
/// the primary button, [checked] is the checkbox state.
class SharedChoice {
  final bool primary;
  final bool checked;
  const SharedChoice(this.primary, this.checked);
}

/// The dialogs of Android shared photo storage (issue #29), in the style of
/// `showStyledInfoDialog`. Back and tapping outside return null.
Future<SharedChoice?> showSharedChoiceDialog(
  BuildContext context, {
  required String title,
  required String body,
  required String primaryLabel,
  required String secondaryLabel,
  IconData icon = Icons.photo_library_outlined,
  String? checkboxLabel,
  bool checkboxInitial = false,
  bool dismissible = true,
  Key? key,
}) {
  return showDialog<SharedChoice>(
    context: context,
    barrierDismissible: dismissible,
    builder: (context) => _SharedChoiceDialog(
      key: key,
      title: title,
      body: body,
      primaryLabel: primaryLabel,
      secondaryLabel: secondaryLabel,
      icon: icon,
      checkboxLabel: checkboxLabel,
      checkboxInitial: checkboxInitial,
    ),
  );
}

class _SharedChoiceDialog extends StatefulWidget {
  final String title;
  final String body;
  final String primaryLabel;
  final String secondaryLabel;
  final IconData icon;
  final String? checkboxLabel;
  final bool checkboxInitial;

  const _SharedChoiceDialog({
    super.key,
    required this.title,
    required this.body,
    required this.primaryLabel,
    required this.secondaryLabel,
    required this.icon,
    this.checkboxLabel,
    this.checkboxInitial = false,
  });

  @override
  State<_SharedChoiceDialog> createState() => _SharedChoiceDialogState();
}

class _SharedChoiceDialogState extends State<_SharedChoiceDialog> {
  late bool _checked = widget.checkboxInitial;

  @override
  Widget build(BuildContext context) {
    final accent = AppColors.settingsAccent;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 440),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppColors.textPrimary.withValues(alpha: 0.08),
          ),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(widget.icon, color: accent, size: 24),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                widget.title,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: AppTypography.lg,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 14),
              Text(
                widget.body,
                style: TextStyle(
                  color: AppColors.settingsTextPrimary,
                  fontSize: AppTypography.md,
                  height: 1.45,
                ),
              ),
              if (widget.checkboxLabel != null) ...[
                const SizedBox(height: 8),
                InkWell(
                  onTap: () => setState(() => _checked = !_checked),
                  child: Row(
                    children: [
                      Checkbox(
                        value: _checked,
                        activeColor: accent,
                        onChanged: (v) => setState(() => _checked = v!),
                      ),
                      Expanded(
                        child: Text(
                          widget.checkboxLabel!,
                          style: TextStyle(
                            color: AppColors.settingsTextPrimary,
                            fontSize: AppTypography.md,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 16),
              TextButton(
                key: const Key('shared_dialog_primary'),
                onPressed: () =>
                    Navigator.of(context).pop(SharedChoice(true, _checked)),
                style: TextButton.styleFrom(
                  backgroundColor: accent,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(
                  widget.primaryLabel,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: AppTypography.lg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                key: const Key('shared_dialog_secondary'),
                onPressed: () =>
                    Navigator.of(context).pop(SharedChoice(false, _checked)),
                style: TextButton.styleFrom(
                  backgroundColor: AppColors.textPrimary.withValues(
                    alpha: 0.08,
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: Text(
                  widget.secondaryLabel,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: AppTypography.md,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Default note of [runWithProgressDialog] (a migration).
const String kMoveProgressNote =
    'Keep AgeLapse open. If it is closed, the move continues the next time '
    'you open this project.';

/// Shows a modal progress dialog while [job] runs. [job] gets a progress
/// callback and a cancel check. The dialog stays up at least [minVisible]
/// (a short job, such as resuming a move that was nearly done, would
/// otherwise flash past unreadably): when the job ends sooner it shows a
/// full bar and [doneLabel] for the rest of that time.
Future<T> runWithProgressDialog<T>(
  BuildContext context, {
  required String title,
  required Future<T> Function(
    void Function(int done, int total) onProgress,
    bool Function() isCancelled,
  )
  job,
  bool cancellable = true,
  String note = kMoveProgressNote,
  String cancellingLabel = 'Putting photos back...',
  String doneLabel = 'Done',
  Duration minVisible = const Duration(milliseconds: 2000),
}) async {
  final progress = ValueNotifier<(int, int)>((0, 0));
  var cancelled = false;
  final cancelNotifier = ValueNotifier<bool>(false);
  final finished = ValueNotifier<bool>(false);
  var minElapsed = false;
  final minTimer = Future<void>.delayed(minVisible, () => minElapsed = true);
  final navigator = Navigator.of(context, rootNavigator: true);
  var open = true;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (context) => PopScope(
        canPop: false,
        child: Dialog(
          backgroundColor: Colors.transparent,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(16),
            ),
            child: ListenableBuilder(
              listenable: Listenable.merge([progress, finished]),
              builder: (context, _) {
                final (done, total) = progress.value;
                final isDone = finished.value;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      title,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: AppTypography.lg,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 16),
                    LinearProgressIndicator(
                      value: isDone ? 1 : (total > 0 ? done / total : null),
                      color: AppColors.settingsAccent,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      isDone
                          ? doneLabel
                          : total > 0
                          ? 'Photo $done of $total'
                          : 'Preparing...',
                      key: const Key('shared_progress_status'),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textSecondary),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      note,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: AppTypography.sm,
                      ),
                    ),
                    if (cancellable && !isDone) ...[
                      const SizedBox(height: 12),
                      ValueListenableBuilder<bool>(
                        valueListenable: cancelNotifier,
                        builder: (context, c, _) => TextButton(
                          onPressed: c
                              ? null
                              : () {
                                  cancelled = true;
                                  cancelNotifier.value = true;
                                },
                          child: Text(c ? cancellingLabel : 'Cancel'),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    ).then((_) => open = false),
  );
  try {
    final result = await job(
      (d, t) => progress.value = (d, t),
      () => cancelled,
    );
    if (open && !minElapsed) {
      finished.value = true;
      await minTimer;
    }
    return result;
  } finally {
    if (open && navigator.mounted) navigator.pop();
    progress.dispose();
    cancelNotifier.dispose();
    finished.dispose();
  }
}

String _where(String folder) => SharedPhotoStorage.displayPath(folder);

/// Note of the progress dialog while photos of the folder are added (R).
const String kAdoptProgressNote =
    'Keep AgeLapse open. If it is closed, the photos added so far stay '
    'added, and the rest can be added later.';

/// R: a new project's folder already exists under Pictures/AgeLapse. True
/// means take it over and add its photos; false (and Back) starts a new
/// folder.
Future<bool> showUseExistingFolderDialog(
  BuildContext context, {
  required String folder,
}) async {
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_use_existing_folder'),
    icon: Icons.restore_rounded,
    title: 'Use the photos in ${_where(folder)}?',
    body:
        'This folder already exists, for example from before AgeLapse was '
        'reinstalled. AgeLapse can add the photos in it to this project. '
        'They stay in the folder, so nothing is copied. Android may ask you '
        'to allow access to your photos.',
    primaryLabel: 'Use these photos',
    secondaryLabel: 'Start a new folder',
  );
  return r?.primary ?? false;
}

/// R from Settings: add the photos of the folder that are not in the
/// project. True = add them.
Future<bool> showRestorePhotosDialog(
  BuildContext context, {
  required int count,
  required String folder,
}) async {
  final one = count == 1;
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_restore_dialog'),
    icon: Icons.restore_rounded,
    title: 'Add ${one ? '1 photo' : '$count photos'} from ${_where(folder)}?',
    body:
        '${one ? 'This photo is' : 'These photos are'} in the project folder '
        'but not in this project, for example from before AgeLapse was '
        'reinstalled. ${one ? 'It stays' : 'They stay'} in the folder '
        '(AgeLapse renames by date what is not named that way); nothing is '
        'copied.',
    primaryLabel: 'Add to project',
    secondaryLabel: 'Not now',
  );
  return r?.primary ?? false;
}

/// R on Android 14 with "Select photos". True = ask again for all photos.
Future<bool> showPartialAccessDialog(
  BuildContext context, {
  required String folder,
}) async {
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_partial_access'),
    icon: Icons.photo_library_outlined,
    title: 'AgeLapse can only see some photos',
    body:
        'You allowed access to selected photos only, so AgeLapse can add '
        'only those from ${_where(folder)}. To add all of them, allow access '
        'to all photos.',
    primaryLabel: 'Allow all photos',
    secondaryLabel: 'Continue',
  );
  return r?.primary ?? false;
}

/// C: move an existing project's photos to Pictures. [second] adds that the
/// answer is remembered.
Future<bool> showMovePrompt(
  BuildContext context, {
  required String folder,
  required bool second,
}) async {
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_move_prompt'),
    title: 'Move photos to ${_where(folder)}?',
    body:
        'Your photos will show up as an album in your gallery, and they stay '
        'on your phone even if AgeLapse is uninstalled. Moving does not free '
        'space by itself: AgeLapse can remove copies that are also in your '
        'gallery afterwards.'
        '${second ? '\n\nAgeLapse will not ask again. You can change this '
                  'any time in Settings, Projects, "Store photos in '
                  'Pictures".' : ''}',
    primaryLabel: 'Move',
    secondaryLabel: 'Not now',
  );
  return r?.primary ?? false;
}

/// G1: move or copy gallery photos. Null means cancel the import.
Future<({bool move, bool remember})?> showMoveImportDialog(
  BuildContext context, {
  required String folder,
}) async {
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_move_import_dialog'),
    title: 'Move photos to the AgeLapse album?',
    body:
        'AgeLapse moves these photos, it does not delete them. They leave '
        'Camera (or the album they are in now) and go to the "AgeLapse" album '
        '(${_where(folder)}). They stay in your gallery, only in that album, '
        'and they stay on your phone if you uninstall AgeLapse.\n\n'
        'Backup: Google Photos and other backup apps back up the Camera '
        'folder. Turn on backup for the AgeLapse folder in your backup app to '
        'keep backing these photos up. Photos added in the last '
        '${kRecentPhotoBackupWindow.inDays} days are copied, not moved, so '
        'your backup app can still save them.',
    primaryLabel: 'Move (saves space)',
    secondaryLabel: 'Keep a copy instead',
    checkboxLabel: 'Remember my choice',
  );
  if (r == null) return null;
  return (move: r.primary, remember: r.checked);
}

/// C2 / G4: free the space used by gallery duplicates. [shared] false is the
/// non-shared variant that moves the project first.
Future<bool> showCleanupDialog(
  BuildContext context, {
  required int count,
  required int bytes,
  required String folder,
  required bool shared,
  bool second = false,
}) async {
  final size = formatBytes(bytes);
  final photos = count == 1 ? '1 photo' : '$count photos';
  final are = count == 1 ? 'is' : 'are';
  final they = count == 1 ? 'it is' : 'they are';
  final body = shared
      ? '$photos in this project $are also in your gallery, so $they '
            'stored twice. AgeLapse keeps its copy in the "AgeLapse" album '
            '(${_where(folder)}) and deletes the other copy (in Camera or '
            'another album). Each photo stays in your gallery once, and stays '
            'on your phone if you uninstall AgeLapse. Android will ask you to '
            'allow the deletion. Photos added in the last '
            '${kRecentPhotoBackupWindow.inDays} days are skipped so your backup '
            'app can save them. If you use a backup app, turn on backup for '
            'the AgeLapse folder.'
      : 'This project keeps its photos inside AgeLapse, where your gallery '
            'cannot see them. To free space, AgeLapse first moves this '
            "project's photos to ${_where(folder)}, then removes the gallery "
            'copies. One copy of each photo remains, visible in your gallery, '
            'and it stays on your phone if you uninstall AgeLapse. Android '
            'will ask you to allow the deletion.';
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_cleanup_dialog'),
    icon: Icons.cleaning_services_outlined,
    title: 'Free $size?',
    body:
        '$body${second ? '\n\nAgeLapse will not ask again. You can do this '
                  'any time in Settings, Projects, "Free space used by '
                  'gallery duplicates".' : ''}',
    primaryLabel: 'Free $size',
    secondaryLabel: 'Not now',
  );
  return r?.primary ?? false;
}

/// E: imports into a non-shared project are copies. Null = cancel import.
Future<({bool storeInPictures, bool dontShowAgain})?> showImportCopyInfo(
  BuildContext context,
) async {
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_import_copy_info'),
    title: 'Imported photos are copied',
    body:
        'AgeLapse keeps its own copy of each photo, which uses extra space. '
        "Store this project's photos in Pictures/AgeLapse instead, so they "
        'also show in your gallery?',
    primaryLabel: 'Store in Pictures',
    secondaryLabel: 'Continue',
    checkboxLabel: "Don't show again",
  );
  if (r == null) return null;
  return (storeInPictures: r.primary, dontShowAgain: r.checked);
}

/// Project delete: also delete the photos in Pictures? Default (and Back)
/// keeps them. [count] is the project's own photos there; [others] files
/// in the folder are not the project's and stay either way. [fromFolder]
/// is the second folder of a move that did not finish; [appOnly] photos
/// are only in AgeLapse and go with the project either way.
Future<bool> showDeleteSharedPhotosDialog(
  BuildContext context, {
  required int count,
  required String folder,
  int others = 0,
  String? fromFolder,
  int appOnly = 0,
}) async {
  final where = fromFolder == null
      ? _where(folder)
      : '${_where(folder)} and ${_where(fromFolder)}';
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_delete_photos_dialog'),
    icon: Icons.delete_outline_rounded,
    title:
        'Also delete ${count == 1 ? 'this project\'s photo' : "this project's $count photos"} '
        'in $where?',
    body: deleteSharedPhotosBody(
      others,
      twoFolders: fromFolder != null,
      appOnly: appOnly,
    ),
    primaryLabel: 'Keep photos',
    secondaryLabel: 'Delete photos',
  );
  return r != null && !r.primary;
}

/// Files missing from the shared folder. True = remove them from the project.
Future<bool> showMissingPhotosDialog(
  BuildContext context, {
  required int count,
  required String folder,
}) async {
  final one = count == 1;
  final photos = one ? '1 photo is' : '$count photos are';
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_missing_dialog'),
    icon: Icons.image_not_supported_outlined,
    title: '$photos missing',
    body:
        '$photos no longer in ${_where(folder)}. '
        '${one ? 'It was' : 'They were'} deleted, moved or renamed outside '
        'AgeLapse, for example by Google Photos "Free up space" or a file '
        'manager. Remove ${one ? 'it' : 'them'} from this project, or keep '
        '${one ? 'it' : 'them'} listed in case ${one ? 'it comes' : 'they come'} '
        'back?',
    primaryLabel: 'Remove from project',
    secondaryLabel: 'Keep',
  );
  return r?.primary ?? false;
}

/// Files added to the shared folder outside AgeLapse. True = import them.
Future<bool> showAddedPhotosDialog(
  BuildContext context, {
  required int count,
  required String folder,
}) async {
  final one = count == 1;
  final photos = one ? '1 new photo' : '$count new photos';
  final r = await showSharedChoiceDialog(
    context,
    key: const Key('shared_added_dialog'),
    icon: Icons.add_photo_alternate_outlined,
    title: '$photos in ${_where(folder)}',
    body: one
        ? 'This photo was added to the folder outside AgeLapse. Add it to '
              'this project? It stays in the folder (AgeLapse renames it by '
              'date); nothing is copied.'
        : 'These photos were added to the folder outside AgeLapse. Add '
              'them to this project? They stay in the folder (AgeLapse '
              'renames them by date); nothing is copied.',
    primaryLabel: 'Add to project',
    secondaryLabel: 'Ignore',
  );
  return r?.primary ?? false;
}
