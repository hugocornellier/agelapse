import 'package:material_ui/material_ui.dart';
import '../widgets/in_progress_widget.dart';

class ProgressWidget extends StatelessWidget {
  static const Color _syncPurple = Color(0xFF7C3AED);

  final bool stabilizingRunningInMain;
  final bool videoCreationActiveInMain;
  final bool importRunningInMain;
  final bool isSyncingProjectFolder;
  final double progressPercent;
  final Function(int) goToPage;
  final int selectedIndex;
  final String? minutesRemaining;
  final bool userRanOutOfSpace;

  /// Number of photos in the current stabilization batch.
  /// Used to decide whether to show "Estimating ETA..." (multi-photo batches,
  /// where an ETA is meaningful) or a plain "Stabilizing..." (single-photo
  /// batches, where there's nothing to estimate).
  final int stabilizingBatchSize;

  /// "12 of 340" while the colours of an older project are corrected.
  final String? colourProgress;

  const ProgressWidget({
    super.key,
    required this.stabilizingRunningInMain,
    required this.videoCreationActiveInMain,
    required this.importRunningInMain,
    this.isSyncingProjectFolder = false,
    required this.progressPercent,
    required this.goToPage,
    this.selectedIndex = -1,
    this.minutesRemaining,
    required this.userRanOutOfSpace,
    this.stabilizingBatchSize = 0,
    this.colourProgress,
  });

  @override
  Widget build(BuildContext context) {
    final clampedPercent = progressPercent > 100 ? 100.0 : progressPercent;
    final progressPercentAsStr = "${clampedPercent.toStringAsFixed(1)}%";

    final bool hasEta =
        minutesRemaining != null && minutesRemaining!.isNotEmpty;

    // Single-photo batches: there's no meaningful ETA to compute, so just
    // show "Stabilizing..." for the whole (brief) duration.
    // Multi-photo batches: show "Estimating ETA..." until the running
    // average produces a real estimate, then swap in percent + ETA.
    final bool isSinglePhotoBatch = stabilizingBatchSize == 1;
    final String stabilizingMessage;
    if (colourProgress != null) {
      stabilizingMessage = "Correcting colors • $colourProgress";
    } else if (isSinglePhotoBatch) {
      stabilizingMessage = "Stabilizing...";
    } else if (hasEta) {
      stabilizingMessage =
          "Stabilizing • $progressPercentAsStr • $minutesRemaining";
    } else {
      stabilizingMessage = "Stabilizing • Estimating ETA...";
    }

    final String compilingMessage = hasEta
        ? "Compiling video • $progressPercentAsStr • $minutesRemaining"
        : "Preparing video...";

    return Column(
      children: [
        if (userRanOutOfSpace) ...[
          InProgress(
            message: "No storage space on device.",
            goToPage: goToPage,
          ),
        ] else if (isSyncingProjectFolder) ...[
          InProgress(
            message: "Syncing project folder...",
            goToPage: goToPage,
            backgroundColor: _syncPurple,
          ),
        ] else if (importRunningInMain) ...[
          InProgress(
            message: "Importing... $progressPercentAsStr",
            goToPage: goToPage,
          ),
        ] else if (stabilizingRunningInMain) ...[
          InProgress(message: stabilizingMessage, goToPage: goToPage),
        ] else if (videoCreationActiveInMain) ...[
          InProgress(message: compilingMessage, goToPage: goToPage),
        ],
      ],
    );
  }
}
