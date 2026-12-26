import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// The same without any OpenCV: only Dart is killed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = img.encodePng(img.Image(width: 80, height: 60));
  test('DEATH pure', () async {
    final clock = Stopwatch()..start();
    var n = 0;
    while (clock.elapsed.inSeconds < 40) {
      n++;
      final port = ReceivePort();
      final isolate = await Isolate.spawn(_work, (png, port.sendPort));
      await Future<void>.delayed(Duration(microseconds: n % 60 * 50));
      port.close();
      isolate.kill(priority: Isolate.immediate);
    }
    // ignore: avoid_print
    print('DEATH pure rounds $n');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

void _work((Uint8List, SendPort) message) {
  final image = img.decodePng(message.$1)!;
  message.$2.send(img.encodeJpg(image));
}
