import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../services/database_helper.dart';
import '../services/log_service.dart';
import '../services/model_loading/model_service.dart';
import '../styles/styles.dart';

/// Makes sure the on-demand models of [projectType] are on disk, asking the
/// user first. Returns true when the project can stabilize now (nothing was
/// missing, or the download finished), false when the user said no or the
/// download did not finish.
///
/// One flow everywhere (creating a project, opening one, importing, manual
/// stabilization): a prompt with the size of what is missing, then one
/// progress bar with Cancel, then either done or a plain message with Retry.
Future<bool> ensureModelsForProjectType(
  BuildContext context,
  String? projectType, {
  ModelService? service,
}) async {
  final pack = ModelService.packForProjectType(projectType);
  if (pack == null) return true;
  return ensureModels(context, pack, service: service);
}

/// [ensureModelsForProjectType] for an existing project.
Future<bool> ensureModelsForProject(
  BuildContext context,
  int projectId, {
  ModelService? service,
}) async {
  final projectType = await DB.instance.getProjectTypeByProjectId(projectId);
  if (!context.mounted) return false;
  return ensureModelsForProjectType(context, projectType, service: service);
}

/// The message a screen shows when it cannot open because the user did not
/// download the models.
const String kModelsNotDownloadedMessage =
    'This project needs a one-time model download first. Go back and try '
    'again to download it.';

/// [ensureModelsForProjectType] for a known [pack].
Future<bool> ensureModels(
  BuildContext context,
  ModelPack pack, {
  ModelService? service,
}) async {
  final svc = service ?? ModelService.instance;
  final missingBytes = await svc.missingBytes(pack);
  if (missingBytes == 0) return true;
  if (!context.mounted) return false;
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ModelDownloadDialog(
      pack: pack,
      missingBytes: missingBytes,
      service: svc,
    ),
  );
  return result ?? false;
}

/// "26 MB": whole megabytes (10^6 bytes), rounded up, at least 1.
String formatDownloadSize(int bytes) {
  if (bytes <= 0) return '0 MB';
  final mb = (bytes / 1000000).ceil();
  return '${mb < 1 ? 1 : mb} MB';
}

/// "12.3 of 45.6 MB (27%)".
String formatDownloadProgress(ModelPackProgress p) {
  String mb(int b) => (b / 1000000).toStringAsFixed(1);
  final pct = (p.fraction * 100).floor();
  return '${mb(p.bytes)} of ${mb(p.totalBytes)} MB ($pct%)';
}

/// The text of the first prompt. [mobile] adds the mobile data note.
String modelDownloadPromptText(
  ModelPack pack,
  int missingBytes, {
  required bool mobile,
}) {
  final size = formatDownloadSize(missingBytes);
  final buffer = StringBuffer(
    'This project type needs a one-time download of $size '
    '(the ${ModelService.packLabel(pack)} detection models). '
    'After that it works offline.',
  );
  if (mobile) {
    buffer.write(
      ' If you are on mobile data, the download counts toward your data '
      'plan.',
    );
  }
  return buffer.toString();
}

/// The message shown for each reason a download did not finish. Never the
/// raw exception: the technical detail goes to the log only.
String modelDownloadFailureText(
  ModelDownloadFailureReason reason, {
  int missingBytes = 0,
}) {
  switch (reason) {
    case ModelDownloadFailureReason.offline:
      return 'You appear to be offline. Connect to the internet and try '
          'again.';
    case ModelDownloadFailureReason.timeout:
      return 'The download timed out. Check your connection and try again.';
    case ModelDownloadFailureReason.unavailable:
      return 'The download servers are not responding right now. Try again '
          'in a few minutes.';
    case ModelDownloadFailureReason.checksum:
      return 'The downloaded files did not pass the integrity check, so they '
          'were discarded. Try again.';
    case ModelDownloadFailureReason.diskFull:
      final size = missingBytes > 0
          ? 'about ${formatDownloadSize(missingBytes)}'
          : 'some space';
      return 'There is not enough free storage on this device. Free up '
          '$size and try again.';
    case ModelDownloadFailureReason.storage:
      return 'The files could not be saved on this device. Try again.';
    case ModelDownloadFailureReason.cancelled:
      return 'The download was cancelled.';
    case ModelDownloadFailureReason.unknown:
      return 'Something went wrong during the download. Try again.';
  }
}

enum _Phase { ask, downloading, failed }

/// Prompt, progress and failure in one dialog. Pops true when the models
/// are ready, false on Cancel.
class ModelDownloadDialog extends StatefulWidget {
  const ModelDownloadDialog({
    super.key,
    required this.pack,
    required this.missingBytes,
    required this.service,
    this.mobile,
  });

  final ModelPack pack;
  final int missingBytes;
  final ModelService service;

  /// Overrides the platform check for the mobile data note (tests).
  final bool? mobile;

  @override
  State<ModelDownloadDialog> createState() => _ModelDownloadDialogState();
}

class _ModelDownloadDialogState extends State<ModelDownloadDialog> {
  _Phase _phase = _Phase.ask;
  ModelPackProgress? _progress;
  ModelDownloadFailureReason? _failure;
  ModelDownloadCancelToken? _token;
  late int _missingBytes = widget.missingBytes;

  bool get _mobile => widget.mobile ?? (Platform.isAndroid || Platform.isIOS);

  @override
  void dispose() {
    _token?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    final token = ModelDownloadCancelToken();
    setState(() {
      _phase = _Phase.downloading;
      _progress = ModelPackProgress(bytes: 0, totalBytes: _missingBytes);
      _failure = null;
      _token = token;
    });
    ModelDownloadFailureReason? failure;
    try {
      await widget.service.download(
        widget.pack,
        cancelToken: token,
        onProgress: (p) {
          if (!mounted || token.isCancelled) return;
          setState(() => _progress = p);
        },
      );
    } on ModelDownloadFailure catch (e) {
      failure = e.reason;
    } catch (e, st) {
      LogService.instance.log('Model download failed: $e\n$st');
      failure = token.isCancelled
          ? ModelDownloadFailureReason.cancelled
          : ModelDownloadFailureReason.unknown;
    }
    if (!mounted) return;
    if (failure == null || failure == ModelDownloadFailureReason.cancelled) {
      _close(failure == null);
      return;
    }
    // What is still missing now (files that finished stay cached).
    var left = 0;
    try {
      left = await widget.service.missingBytes(widget.pack);
    } catch (e) {
      LogService.instance.log('Model size check failed: $e');
    }
    if (!mounted) return;
    setState(() {
      _phase = _Phase.failed;
      _failure = failure;
      if (left > 0) _missingBytes = left;
    });
  }

  /// Closes this dialog with [result], and only this one: another dialog can
  /// have opened on top of it during the download.
  void _close(bool result) {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      Navigator.of(context).pop(result);
    } else {
      Navigator.of(context).removeRoute(route, result);
    }
  }

  void _cancel() {
    if (_phase == _Phase.downloading) {
      // The download stops at once; _start closes when it has unwound, so
      // nothing is left half-written when the dialog closes.
      setState(() => _token?.cancel());
      return;
    }
    _close(false);
  }

  @override
  Widget build(BuildContext context) {
    final accent = AppColors.settingsAccent;
    final String title;
    final Widget body;
    final String? primaryLabel;
    final IconData icon;
    switch (_phase) {
      case _Phase.ask:
        title = 'Download ${ModelService.packLabel(widget.pack)} models?';
        icon = Icons.download_outlined;
        primaryLabel = 'Download';
        body = _text(
          modelDownloadPromptText(widget.pack, _missingBytes, mobile: _mobile),
          key: const Key('model_download_prompt_text'),
        );
      case _Phase.downloading:
        final p = _progress!;
        title = 'Downloading ${ModelService.packLabel(widget.pack)} models';
        icon = Icons.downloading_outlined;
        primaryLabel = null;
        body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                key: const Key('model_download_progress_bar'),
                value: p.fraction,
                minHeight: 8,
                color: accent,
                backgroundColor: AppColors.textPrimary.withValues(alpha: 0.08),
              ),
            ),
            const SizedBox(height: 10),
            _text(
              formatDownloadProgress(p),
              key: const Key('model_download_progress_text'),
              center: true,
            ),
          ],
        );
      case _Phase.failed:
        title = 'Download did not finish';
        icon = Icons.error_outline;
        primaryLabel = 'Retry';
        body = _text(
          modelDownloadFailureText(_failure!, missingBytes: _missingBytes),
          key: const Key('model_download_error_text'),
        );
    }

    return PopScope(
      canPop: false,
      child: Dialog(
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
                    child: Icon(icon, color: accent, size: 24),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: AppTypography.lg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 14),
                body,
                const SizedBox(height: 16),
                if (primaryLabel != null) ...[
                  TextButton(
                    key: const Key('model_download_primary'),
                    onPressed: _start,
                    style: TextButton.styleFrom(
                      backgroundColor: accent,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    child: Text(
                      primaryLabel,
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: AppTypography.lg,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                TextButton(
                  key: const Key('model_download_cancel'),
                  onPressed:
                      (_token?.isCancelled ?? false) &&
                          _phase == _Phase.downloading
                      ? null
                      : _cancel,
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
                    'Cancel',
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
      ),
    );
  }

  Widget _text(String text, {Key? key, bool center = false}) => Text(
    text,
    key: key,
    textAlign: center ? TextAlign.center : TextAlign.start,
    style: TextStyle(
      color: AppColors.settingsTextPrimary,
      fontSize: AppTypography.md,
      height: 1.45,
    ),
  );
}
