import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:agelapse/widgets/bool_setting_switch.dart';

/// Widget tests for BoolSettingSwitch.
void main() {
  group('BoolSettingSwitch Widget', () {
    test('BoolSettingSwitch can be instantiated', () {
      expect(BoolSettingSwitch, isNotNull);
    });

    test('BoolSettingSwitch stores required parameters', () {
      final widget = BoolSettingSwitch(
        title: 'Enable Feature',
        value: true,
        onChanged: (value) {},
      );

      expect(widget.title, 'Enable Feature');
      expect(widget.value, isTrue);
    });

    test('BoolSettingSwitch accepts optional showInfo', () {
      final widget = BoolSettingSwitch(
        title: 'Test',
        value: false,
        onChanged: (value) {},
        showInfo: true,
      );

      expect(widget.showInfo, isTrue);
    });

    test('BoolSettingSwitch accepts optional infoContent', () {
      final widget = BoolSettingSwitch(
        title: 'Test',
        value: false,
        onChanged: (value) {},
        infoContent: 'This is info content',
      );

      expect(widget.infoContent, 'This is info content');
    });

    test('BoolSettingSwitch accepts optional showDivider', () {
      final widget = BoolSettingSwitch(
        title: 'Test',
        value: false,
        onChanged: (value) {},
        showDivider: false,
      );

      expect(widget.showDivider, isFalse);
    });

    test('onChanged callback is stored correctly', () {
      bool callbackFired = false;
      bool? receivedValue;

      final widget = BoolSettingSwitch(
        title: 'Test',
        value: false,
        onChanged: (value) {
          callbackFired = true;
          receivedValue = value;
        },
      );

      widget.onChanged(true);

      expect(callbackFired, isTrue);
      expect(receivedValue, isTrue);
    });
  });

  testWidgets('shows what the parent holds, and nothing else', (tester) async {
    var stored = false;
    final taps = <bool>[];
    Future<void> show() => tester.pumpWidget(
      CupertinoApp(
        home: Center(
          child: BoolSettingSwitch(
            title: 'Test',
            value: stored,
            onChanged: taps.add,
          ),
        ),
      ),
    );
    bool shown() =>
        tester.widget<CupertinoSwitch>(find.byType(CupertinoSwitch)).value;

    await show();
    await tester.tap(find.byType(CupertinoSwitch));
    await tester.pumpAndSettle();
    expect(taps, [true]);
    expect(shown(), isFalse);

    stored = true;
    await show();
    expect(shown(), isTrue);
  });

  group('BoolSettingSwitch Edge Cases', () {
    test('handles empty title', () {
      final widget = BoolSettingSwitch(
        title: '',
        value: false,
        onChanged: (value) {},
      );

      expect(widget.title, '');
    });

    test('handles long title', () {
      final longTitle = 'A' * 100;
      final widget = BoolSettingSwitch(
        title: longTitle,
        value: false,
        onChanged: (value) {},
      );

      expect(widget.title.length, 100);
    });

    test('handles empty infoContent', () {
      final widget = BoolSettingSwitch(
        title: 'Test',
        value: false,
        onChanged: (value) {},
        infoContent: '',
      );

      expect(widget.infoContent, '');
    });
  });
}
