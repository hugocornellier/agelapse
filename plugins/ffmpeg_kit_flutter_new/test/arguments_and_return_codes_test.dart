import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('parseArguments', () {
    List<String> parse(String command) =>
        FFmpegKitConfig.parseArguments(command);

    test('splits on spaces and drops empty arguments', () {
      expect(parse('-i  in.mp4   -c:v libx264 out.mp4 '), [
        '-i',
        'in.mp4',
        '-c:v',
        'libx264',
        'out.mp4',
      ]);
      expect(parse(''), isEmpty);
      expect(parse('   '), isEmpty);
    });

    test('keeps spaces inside double or single quotes, without the quotes', () {
      expect(parse('-i "my video.mp4" out.mp4'), [
        '-i',
        'my video.mp4',
        'out.mp4',
      ]);
      expect(parse("-i 'my video.mp4' out.mp4"), [
        '-i',
        'my video.mp4',
        'out.mp4',
      ]);
    });

    test('keeps the other kind of quote inside quotes', () {
      expect(parse('-vf "drawtext=text=\'it works\'" out.mp4'), [
        '-vf',
        "drawtext=text='it works'",
        'out.mp4',
      ]);
      expect(parse("-metadata 'title=say \"hi\"' out.mp4"), [
        '-metadata',
        'title=say "hi"',
        'out.mp4',
      ]);
    });

    test('a quote after a backslash is kept, backslash included', () {
      expect(parse(r'-metadata title=a\"b out.mp4'), [
        '-metadata',
        r'title=a\"b',
        'out.mp4',
      ]);
      expect(parse(r"-metadata title=it\'s out.mp4"), [
        '-metadata',
        r"title=it\'s",
        'out.mp4',
      ]);
    });

    test('joins quoted and unquoted parts of one argument', () {
      expect(parse('-i /a/"b c"/d.mp4'), ['-i', '/a/b c/d.mp4']);
    });

    test('keeps non-ASCII text', () {
      expect(parse('-i "vídeo ½ 東京.mp4" out.mp4'), [
        '-i',
        'vídeo ½ 東京.mp4',
        'out.mp4',
      ]);
    });
  });

  test('argumentsToString joins arguments with spaces', () {
    expect(
      FFmpegKitConfig.argumentsToString(['-i', 'in.mp4', 'out.mp4']),
      '-i in.mp4 out.mp4',
    );
    expect(FFmpegKitConfig.argumentsToString(null), 'null');
  });

  group('ReturnCode', () {
    test('0 is success, 255 is cancel, anything else is an error', () {
      expect(ReturnCode.isSuccess(ReturnCode(0)), isTrue);
      expect(ReturnCode(0).isValueError(), isFalse);

      expect(ReturnCode.isCancel(ReturnCode(255)), isTrue);
      expect(ReturnCode(255).isValueCancel(), isTrue);
      expect(ReturnCode(255).isValueError(), isFalse);

      for (final value in [1, 69, 234]) {
        final code = ReturnCode(value);
        expect(code.isValueError(), isTrue, reason: '$value');
        expect(ReturnCode.isSuccess(code), isFalse, reason: '$value');
        expect(ReturnCode.isCancel(code), isFalse, reason: '$value');
        expect(code.getValue(), value);
      }
    });

    test('a missing return code is neither success nor cancel', () {
      expect(ReturnCode.isSuccess(null), isFalse);
      expect(ReturnCode.isCancel(null), isFalse);
    });
  });
}
