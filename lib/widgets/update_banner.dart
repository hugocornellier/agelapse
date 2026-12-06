import 'package:material_ui/material_ui.dart';

import '../services/updater/update_controller.dart';
import '../styles/styles.dart';

/// Puts the update banner under the app's content on desktop. On mobile it
/// returns [child] untouched. The tree shape never changes while the banner
/// shows or hides, so the navigator below keeps its state.
class UpdateBannerLayout extends StatelessWidget {
  const UpdateBannerLayout({
    super.key,
    required this.child,
    required this.enabled,
    this.controller,
  });

  final Widget child;
  final bool enabled;
  final UpdateController? controller;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return Column(
      children: [
        Expanded(child: child),
        UpdateBanner(controller: controller ?? UpdateController.instance),
      ],
    );
  }
}

/// A slim bar: "AgeLapse x.y.z is available" with "Update and relaunch" (or
/// "Download") and a dismiss button; progress and cancel while updating; a
/// plain message on failure.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.controller});

  final UpdateController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        if (!controller.bannerVisible) return const SizedBox.shrink();
        return Material(
          color: AppColors.surface,
          child: Container(
            key: const ValueKey('update-banner'),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: AppColors.surfaceElevated, width: 1),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            constraints: const BoxConstraints(minHeight: 44),
            child: _content(),
          ),
        );
      },
    );
  }

  Widget _content() {
    final info = controller.available;
    final version = info?.version.toString() ?? '';
    switch (controller.phase) {
      case UpdatePhase.downloading:
        final pct = controller.progress == null
            ? ''
            : ' ${(controller.progress! * 100).floor()}%';
        return _row(
          icon: Icons.downloading_outlined,
          text: 'Downloading AgeLapse $version...$pct',
          below: LinearProgressIndicator(
            value: controller.progress,
            minHeight: 3,
            color: AppColors.accent,
            backgroundColor: AppColors.surfaceElevated,
          ),
          actions: [
            _textButton('Cancel', controller.cancel, key: 'update-cancel'),
          ],
        );
      case UpdatePhase.installing:
        return _row(
          icon: Icons.system_update_alt,
          text: 'Installing AgeLapse $version. It will reopen by itself.',
          below: LinearProgressIndicator(
            minHeight: 3,
            color: AppColors.accent,
            backgroundColor: AppColors.surfaceElevated,
          ),
          actions: const [],
        );
      case UpdatePhase.failed:
        // Shown in full, never cut off: it says what to do next.
        final openPage = controller.errorOffersReleasePage
            ? _textButton(
                'Open release page',
                controller.openReleasePage,
                key: 'update-open-page',
              )
            : null;
        final close = _closeButton(controller.clearError, 'Close message');
        return LayoutBuilder(
          builder: (context, box) {
            // In a narrow window the button goes under the message.
            final narrow = openPage != null && box.maxWidth < 640;
            final row = _row(
              icon: Icons.error_outline,
              iconColor: AppColors.danger,
              text: controller.error ?? 'The update failed.',
              fullText: true,
              actions: [if (openPage != null && !narrow) openPage, close],
            );
            if (!narrow) return row;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [row, openPage],
            );
          },
        );
      case UpdatePhase.idle:
        return _row(
          icon: Icons.system_update_alt,
          text: 'AgeLapse $version is available',
          actions: [
            _primaryButton(
              controller.updatesInPlace ? 'Update and relaunch' : 'Download',
              controller.startUpdate,
            ),
            _closeButton(controller.dismiss, 'Dismiss'),
          ],
        );
    }
  }

  Widget _row({
    required IconData icon,
    required String text,
    required List<Widget> actions,
    Widget? below,
    Color? iconColor,
    bool fullText = false,
  }) {
    final row = Row(
      children: [
        Icon(icon, size: 18, color: iconColor ?? AppColors.accent),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            key: const ValueKey('update-banner-text'),
            maxLines: fullText ? null : 2,
            overflow: fullText ? null : TextOverflow.ellipsis,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: AppTypography.md,
            ),
          ),
        ),
        ...actions,
      ],
    );
    if (below == null) return row;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [row, const SizedBox(height: 4), below],
    );
  }

  Widget _primaryButton(String label, VoidCallback onPressed) {
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: TextButton(
        key: const ValueKey('update-primary'),
        onPressed: onPressed,
        style: TextButton.styleFrom(
          backgroundColor: AppColors.accent,
          foregroundColor: AppColors.onAccent,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          minimumSize: const Size(0, 32),
        ),
        child: Text(label),
      ),
    );
  }

  Widget _textButton(String label, VoidCallback onPressed, {String? key}) {
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: TextButton(
        key: key == null ? null : ValueKey(key),
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: AppColors.accent,
          minimumSize: const Size(0, 32),
        ),
        child: Text(label),
      ),
    );
  }

  Widget _closeButton(VoidCallback onPressed, String label) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Semantics(
        label: label,
        button: true,
        child: IconButton(
          key: const ValueKey('update-dismiss'),
          onPressed: onPressed,
          icon: Icon(Icons.close, size: 18, color: AppColors.textSecondary),
          visualDensity: VisualDensity.compact,
        ),
      ),
    );
  }
}
