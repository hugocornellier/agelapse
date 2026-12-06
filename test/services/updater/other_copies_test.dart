import 'dart:io';

import 'package:agelapse/services/updater/other_copies.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('another AgeLapse process on Linux', () {
    late Directory proc;

    setUp(() {
      proc = Directory.systemTemp.createTempSync('agelapse-proc-test-');
    });
    tearDown(() => proc.deleteSync(recursive: true));

    void process(int id, String exe) {
      Directory('${proc.path}/$id').createSync();
      Link('${proc.path}/$id/exe').createSync(exe);
    }

    const exe = '/home/u/agelapse/agelapse';

    test('is found by its program file', () async {
      process(100, exe);
      process(200, exe);
      expect(
        await otherLinuxProcessRuns(exe: exe, myPid: 100, procRoot: proc.path),
        isTrue,
      );
    });

    test('this process alone does not count', () async {
      process(100, exe);
      process(300, '/usr/bin/bash');
      Directory('${proc.path}/400').createSync(); // exe not readable
      Directory('${proc.path}/self').createSync();
      expect(
        await otherLinuxProcessRuns(exe: exe, myPid: 100, procRoot: proc.path),
        isFalse,
      );
    });

    test('another install of AgeLapse does not count', () async {
      process(100, exe);
      process(200, '/opt/other/agelapse');
      expect(
        await otherLinuxProcessRuns(exe: exe, myPid: 100, procRoot: proc.path),
        isFalse,
      );
    });
  }, skip: Platform.isWindows ? 'reads Linux-style /proc links' : false);

  group('another AgeLapse process on Windows', () {
    const list =
        '"agelapse.exe","1200","Console","1","210,512 K"\r\n'
        '"AgeLapse.exe","3400","Console","1","198,004 K"\r\n';

    test('is found in the task list', () {
      expect(
        otherWindowsProcessListed(list, image: 'agelapse.exe', myPid: 1200),
        isTrue,
      );
    });

    test('this process alone does not count', () {
      expect(
        otherWindowsProcessListed(
          '"agelapse.exe","1200","Console","1","210,512 K"\r\n',
          image: 'agelapse.exe',
          myPid: 1200,
        ),
        isFalse,
      );
    });

    test('no match prints a message, not a process', () {
      expect(
        otherWindowsProcessListed(
          'INFO: No tasks are running which match the specified criteria.\r\n',
          image: 'agelapse.exe',
          myPid: 1200,
        ),
        isFalse,
      );
    });
  });
}
