import 'dart:async';

import 'package:agelapse/services/isolate_manager.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// An isolate for each piece of work, as without the pool, killed at any time.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = img.encodePng(img.Image(width: 80, height: 60));
  test('DEATH perop', () async {
    final clock = Stopwatch()..start();
    var n = 0;
    while (clock.elapsed.inSeconds < 40) {
      for (final work in <Future<Object?> Function()>[
        () => StabUtils.compositeBlackPngBytes(png),
        () => StabUtils.thumbnailJpgFromPngBytes(png),
        () => StabUtils.getImageDimensionsFromBytesAsync(png),
      ]) {
        n++;
        var isDone = false;
        work().whenComplete(() => isDone = true).ignore();
        // Until it is there, and then after a while that is never the same.
        while (!isDone && !IsolateManager.instance.hasActiveIsolates) {
          await Future<void>.delayed(Duration.zero);
        }
        await Future<void>.delayed(Duration(microseconds: n % 60 * 50));
        IsolateManager.instance.killAll();
      }
    }
    // ignore: avoid_print
    print('DEATH perop rounds $n');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
