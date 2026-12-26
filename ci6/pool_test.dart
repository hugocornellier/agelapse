import 'dart:async';

import 'package:agelapse/services/isolate_manager.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:agelapse/utils/stabilizer_utils/stabilizer_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// The workers of the pool, killed while they work. Nothing here is new.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = img.encodePng(img.Image(width: 80, height: 60));
  test('DEATH pool', () async {
    final pool = IsolatePool.instance;
    final clock = Stopwatch()..start();
    var n = 0;
    while (clock.elapsed.inSeconds < 40) {
      await pool.initialize();
      for (final work in [
        StabUtils.compositeBlackPngBytes(png),
        StabUtils.thumbnailJpgFromPngBytes(png),
        StabUtils.getImageDimensionsFromBytesAsync(png),
      ]) {
        work.ignore();
      }
      await Future<void>.delayed(Duration(microseconds: n++ % 40 * 250));
      IsolateManager.instance.killAll();
      pool.killAll();
      await Future<void>.delayed(Duration.zero);
    }
    // ignore: avoid_print
    print('DEATH pool rounds $n');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
