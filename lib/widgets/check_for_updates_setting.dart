import 'package:material_ui/material_ui.dart';

import '../services/updater/update_controller.dart';
import 'bool_setting_switch.dart';

/// The desktop "Check for updates" switch. Hidden where the app never checks
/// (mobile, the Mac App Store build, Flathub).
class CheckForUpdatesSetting extends StatefulWidget {
  const CheckForUpdatesSetting({super.key, this.controller});

  final UpdateController? controller;

  static const String description =
      'Asks GitHub once at startup whether a newer version exists. '
      'Nothing about you is sent.';

  @override
  State<CheckForUpdatesSetting> createState() => _CheckForUpdatesSettingState();
}

class _CheckForUpdatesSettingState extends State<CheckForUpdatesSetting> {
  UpdateController get _c => widget.controller ?? UpdateController.instance;
  bool? _value;

  @override
  void initState() {
    super.initState();
    _c.checksEnabled().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _c,
      builder: (context, _) {
        final value = _value;
        if (!_c.settingVisible || value == null) {
          return const SizedBox.shrink();
        }
        return BoolSettingSwitch(
          key: const ValueKey('check-for-updates-switch'),
          title: 'Check for updates',
          initialValue: value,
          showInfo: true,
          infoContent: CheckForUpdatesSetting.description,
          onChanged: (on) {
            setState(() => _value = on);
            _c.setChecksEnabled(on);
          },
        );
      },
    );
  }
}
