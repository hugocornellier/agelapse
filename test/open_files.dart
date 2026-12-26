import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Checks that this process has no file in [dir] open, and deletes [dir], which
/// Windows only does then.
Future<void> deleteWithNoneOpen(Directory dir) async {
  final root = dir.resolveSymbolicLinksSync();
  expect((await _openFiles()).where((path) => path.startsWith(root)), isEmpty);
  await dir.delete(recursive: true);
}

Future<List<String>> _openFiles() async {
  if (Platform.isLinux) {
    final paths = <String>[];
    for (final fd in Directory('/proc/self/fd').listSync(followLinks: false)) {
      try {
        paths.add(Link(fd.path).targetSync());
      } on FileSystemException {
        // The one that listed them.
      }
    }
    return paths;
  }
  if (!Platform.isMacOS) return const [];
  final lsof = await Process.run('lsof', ['-Fn', '-p', '$pid']);
  return [
    for (final line in '${lsof.stdout}'.split('\n'))
      if (line.startsWith('n')) line.substring(1),
  ];
}
