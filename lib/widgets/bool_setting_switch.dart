import 'package:cupertino_ui/cupertino_ui.dart';
import '../styles/styles.dart';
import '../widgets/setting_list_tile.dart';

class BoolSettingSwitch extends StatefulWidget {
  final String title;
  final bool initialValue;
  final ValueChanged<bool> onChanged;
  final bool? showInfo;
  final String? infoContent;
  final bool? showDivider;

  /// False shows the switch greyed out and ignores taps.
  final bool enabled;

  const BoolSettingSwitch({
    super.key,
    required this.title,
    required this.initialValue,
    required this.onChanged,
    this.showInfo,
    this.infoContent,
    this.showDivider,
    this.enabled = true,
  });

  @override
  BoolSettingSwitchState createState() => BoolSettingSwitchState();
}

class BoolSettingSwitchState extends State<BoolSettingSwitch> {
  late bool currentValue;

  @override
  void initState() {
    super.initState();
    currentValue = widget.initialValue;
  }

  @override
  void didUpdateWidget(BoolSettingSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    currentValue = widget.initialValue;
  }

  void _handleChanged(bool newValue) {
    setState(() {
      currentValue = newValue;
    });
    widget.onChanged(newValue);
  }

  @override
  Widget build(BuildContext context) {
    return SettingListTile(
      showInfo: widget.showInfo,
      infoContent: widget.infoContent,
      title: widget.title,
      showDivider: widget.showDivider,
      disabled: !widget.enabled,
      contentWidget: CupertinoSwitch(
        value: currentValue,
        onChanged: widget.enabled ? _handleChanged : null,
        activeTrackColor: AppColors.settingsAccent,
        thumbColor: AppColors.textPrimary,
        inactiveTrackColor: AppColors.settingsCardBorder,
      ),
    );
  }
}
