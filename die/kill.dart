// kill.dart MODE SECONDS: does killing an isolate end the process?
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

void quick(SendPort port) => port.send(Uint8List(200));

void busy(SendPort port) {
  var x = 0;
  for (var i = 0; i < 2000000; i++) {
    x = (x * 31 + i) & 0xffffff;
  }
  port.send(Uint8List(200 + (x & 1)));
}

Future<void> main(List<String> args) async {
  final mode = args[0];
  final watch = Stopwatch()..start();
  var n = 0;
  while (watch.elapsed.inSeconds < int.parse(args[1])) {
    n++;
    if (n % 1000 == 0) stdout.writeln('at $n');
    final port = ReceivePort();
    final isolate = await Isolate.spawn(
      mode.startsWith('busy') ? busy : quick,
      port.sendPort,
    );
    switch (mode) {
      case 'early': // killed as soon as it is there
        port.close();
        isolate.kill(priority: Isolate.immediate);
      case 'twice': // killAll and then the finally block
        port.close();
        isolate.kill(priority: Isolate.immediate);
        await Future<void>.delayed(Duration.zero);
        isolate.kill(priority: Isolate.immediate);
      case 'after' || 'busyafter': // no cancellation: the result, then the kill
        await port.first;
        isolate.kill(priority: Isolate.immediate);
      case 'busyearly':
        await Future<void>.delayed(Duration(microseconds: (n % 40) * 100));
        port.close();
        isolate.kill(priority: Isolate.immediate);
      case 'nokill':
        await port.first;
    }
  }
  stdout.writeln('done $n');
}
