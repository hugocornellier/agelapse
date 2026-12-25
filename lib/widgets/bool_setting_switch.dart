import 'package:cupertino_ui/cupertino_ui.dart';
import '../styles/styles.dart';
import '../widgets/setting_list_tile.dart';

/// A settings row with an on/off switch.
///
/// Like Flutter's own switches it keeps no copy of the value: it shows
/// [value], and a tap only calls [onChanged]. The parent has to store the new
/// value and rebuild, or the switch stays where it was. That way it can never
/// show something other than what the parent holds.
class BoolSettingSwitch extends StatelessWidget {
  final String title;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool? showInfo;
  final String? infoContent;
  final bool? showDivider;

  /// False shows the switch greyed out and ignores taps.
  final bool enabled;

  const BoolSettingSwitch({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.showInfo,
    this.infoContent,
    this.showDivider,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return SettingListTile(
      showInfo: showInfo,
      infoContent: infoContent,
      title: title,
      showDivider: showDivider,
      disabled: !enabled,
      contentWidget: CupertinoSwitch(
        value: value,
        onChanged: enabled ? onChanged : null,
        activeTrackColor: AppColors.settingsAccent,
        thumbColor: AppColors.textPrimary,
        inactiveTrackColor: AppColors.settingsCardBorder,
      ),
    );
  }
}
