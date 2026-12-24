import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';
import '../styles/styles.dart';
import '../utils/window_utils.dart';

/// Self-contained window control buttons (minimize, maximize/restore, close)
/// for Linux and Windows. Follows the window's maximized state by itself.
class DesktopWindowControls extends StatefulWidget {
  const DesktopWindowControls({super.key});

  @override
  State<DesktopWindowControls> createState() => _DesktopWindowControlsState();
}

class _DesktopWindowControlsState extends State<DesktopWindowControls> {
  final Window? _window = WindowUtils.appWindow;
  ListenerId? _listenerId;
  late bool _isMaximized = _window?.isMaximized ?? false;

  @override
  void initState() {
    super.initState();
    _listenerId = _window?.addListener(_onWindowEvent);
  }

  @override
  void dispose() {
    final listenerId = _listenerId;
    if (listenerId != null) _window?.removeListener(listenerId);
    super.dispose();
  }

  void _onWindowEvent(WindowEvent event) {
    final bool isMaximized;
    switch (event) {
      case WindowMaximizedEvent():
        isMaximized = true;
      case WindowRestoredEvent():
        // Also sent when a minimized window comes back, maybe maximized.
        isMaximized = _window?.isMaximized ?? false;
      default:
        return;
    }
    if (mounted) setState(() => _isMaximized = isMaximized);
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _ControlButton(
          icon: Icons.remove,
          tooltip: 'Minimize',
          onTap: () => _window?.minimize(),
        ),
        const SizedBox(width: 4),
        _ControlButton(
          icon: _isMaximized ? Icons.filter_none : Icons.crop_square,
          tooltip: _isMaximized ? 'Restore' : 'Maximize',
          onTap: () =>
              _isMaximized ? _window?.unmaximize() : _window?.maximize(),
        ),
        const SizedBox(width: 4),
        _ControlButton(
          icon: Icons.close,
          tooltip: 'Close',
          onTap: () => _window?.close(),
          isClose: true,
        ),
      ],
    );
  }
}

class _ControlButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool isClose;

  const _ControlButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.isClose = false,
  });

  @override
  State<_ControlButton> createState() => _ControlButtonState();
}

class _ControlButtonState extends State<_ControlButton> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final hoverColor = widget.isClose
        ? const Color(0xFFE81123)
        : AppColors.textPrimary.withValues(alpha: 0.1);
    final iconColor = widget.isClose && _hovering
        ? Colors.white
        : AppColors.textPrimary.withValues(alpha: 0.8);

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: _hovering ? hoverColor : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Icon(widget.icon, size: 16, color: iconColor),
          ),
        ),
      ),
    );
  }
}
