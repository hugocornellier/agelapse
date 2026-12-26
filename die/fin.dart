// fin.dart MODE SECONDS: does an isolate with native finalizers end the process when it ends?
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

typedef _Malloc = Pointer<Void> Function(IntPtr);
typedef _MallocDart = Pointer<Void> Function(int);

final _lib = Platform.isWindows
    ? DynamicLibrary.open('ucrtbase.dll')
    : DynamicLibrary.process();
final _malloc = _lib.lookupFunction<_Malloc, _MallocDart>('malloc');
final _freePtr = _lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
  'free',
);
final _free = _freePtr.asFunction<void Function(Pointer<Void>)>();

/// The way a cv.Mat holds its memory.
class Mat implements Finalizable {
  Mat() : ptr = _malloc(64) {
    finalizer.attach(this, ptr, detach: this);
  }
  static final finalizer = NativeFinalizer(_freePtr);
  final Pointer<Void> ptr;
  void dispose() {
    finalizer.detach(this);
    _free(ptr);
  }
}

class Vec implements Finalizable {
  Vec() : ptr = _malloc(32) {
    finalizer.attach(this, ptr, detach: this);
  }
  static final finalizer = NativeFinalizer(_freePtr);
  final Pointer<Void> ptr;
}

final kept = <Object>[];

Uint8List work() {
  for (var i = 0; i < 20; i++) {
    final mat = Mat();
    if (i % 3 == 0) mat.dispose();
    if (i % 5 == 0) kept.add(mat);
    Vec();
  }
  return Uint8List(20000);
}

void sends(SendPort port) => port.send(work());

void idles(SendPort port) {
  final own = ReceivePort();
  own.listen((_) {});
  port.send(work());
}

Future<void> main(List<String> args) async {
  final mode = args[0];
  final watch = Stopwatch()..start();
  var n = 0;
  while (watch.elapsed.inSeconds < int.parse(args[1])) {
    n++;
    if (n % 1000 == 0) stdout.writeln('at $n');
    if (mode == 'run') {
      await Isolate.run(work);
      continue;
    }
    final port = ReceivePort();
    final isolate = await Isolate.spawn(
      mode == 'idle' ? idles : sends,
      port.sendPort,
    );
    switch (mode) {
      case 'ends': // no kill at all
        await port.first;
      case 'after' || 'idle': // the result, then the kill
        await port.first;
        isolate.kill(priority: Isolate.immediate);
      case 'early': // the kill in the middle of the work
        await Future<void>.delayed(Duration(microseconds: (n % 20) * 50));
        port.close();
        isolate.kill(priority: Isolate.immediate);
    }
  }
  stdout.writeln('done $n');
}
