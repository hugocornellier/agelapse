import 'dart:io';
import 'dart:isolate';

import 'package:agelapse/services/isolate_manager.dart';
import 'package:agelapse/services/isolate_pool.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

/// An isolate that is stopped while it creates a cv.Mat can crash the whole app,
/// so a stopped one finishes what it is doing. Nobody waits for that.
void main() {
  final pool = IsolatePool.instance;
  final manager = IsolateManager.instance;

  test('a stopped isolate finishes its work, nobody waits for it', () async {
    final dir = await Directory.systemTemp.createTemp('end_isolate');
    addTearDown(() => dir.delete(recursive: true));
    final signal = p.join(dir.path, 'signal');
    final port = ReceivePort(), exit = ReceivePort(), said = ReceivePort();
    addTearDown(said.close);
    final words = said.asBroadcastStream();
    final started = words.first;
    final isolate = await Isolate.spawn(_worksUntil, (
      signal,
      said.sendPort,
    ), onExit: exit.sendPort);
    manager.register(isolate, receivePort: port);
    expect(await started, 'started');

    final waiter = expectLater(port.first, throwsStateError);
    manager.killAll();
    manager.killAll();
    await waiter;
    expect(manager.hasActiveIsolates, isFalse);

    final finished = words.first;
    await File(signal).create();
    expect(await finished, 'finished');
    await exit.first;
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('new work runs while stopped workers finish theirs', () async {
    final photo = img.encodePng(img.Image(width: 3000, height: 2000), level: 1);
    final small = img.encodePng(img.Image(width: 80, height: 60));
    addTearDown(pool.killAll);
    for (var i = 0; i < 5; i++) {
      await pool.initialize();
      final stopped = [
        for (var j = 0; j < 2 * IsolatePool.workerCount; j++)
          pool
              .execute<Object>('thumbnailFromPng', {'bytes': photo})
              .then<Object?>((result) => result, onError: (Object _) => null),
      ];
      await Future<void>.delayed(Duration.zero);
      pool.killAll();
      pool.killAll();
      expect(await Future.wait(stopped), everyElement(isNull));

      await pool.initialize();
      expect(pool.busyWorkers, 0);
      expect(
        await pool.execute<Object>('getImageDimensions', {'bytes': small}),
        (80, 60),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('nothing stops an isolate in the middle of its work', () {
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .where((file) => file.readAsStringSync().contains('dart:isolate'));
    expect(files, isNotEmpty);
    final kill = RegExp(r'\.kill\(|priority: *Isolate\.(?!beforeNextEvent)');
    for (final file in files) {
      final kills = kill.allMatches(file.readAsStringSync());
      final endIsolate = p.basename(file.path) == 'isolate_manager.dart';
      expect(kills, hasLength(endIsolate ? 1 : 0), reason: file.path);
    }
  });
}

/// Works until the file is there, or its folder is gone: the test has ended.
void _worksUntil((String, SendPort) args) {
  args.$2.send('started');
  final signal = File(args.$1);
  while (!signal.existsSync() && signal.parent.existsSync()) {}
  args.$2.send('finished');
}
