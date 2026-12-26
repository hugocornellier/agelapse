import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Runs [body] with a disk that is full for the files that [isFull] picks:
/// half of what is written to one still fits. [errorCode] is what this system
/// says then.
Future<T> withFullDisk<T>(
  bool Function(String path) isFull,
  Future<T> Function() body, {
  int? errorCode,
}) => IOOverrides.runWithIOOverrides(
  body,
  _FullDisk(isFull, errorCode: errorCode ?? (Platform.isWindows ? 112 : 28)),
);

/// Runs [body] until it has written half of a file, as if the app was killed.
Future<void> killedWhileWriting(Future<void> Function() body) {
  final killed = Completer<void>();
  final disk = _FullDisk((_) => true, onFull: killed.complete);
  IOOverrides.runWithIOOverrides(body, disk).then(
    (_) => killed.completeError(StateError('Nothing was written')),
    onError: killed.completeError,
  );
  return killed.future;
}

final class _FullDisk extends IOOverrides {
  _FullDisk(this.isFull, {this.errorCode = 0, this.onFull});

  final bool Function(String path) isFull;
  final int errorCode;
  final void Function()? onFull;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return isFull(path) ? _FullFile(file, errorCode, onFull) : file;
  }
}

class _FullFile implements File {
  _FullFile(this.file, this.errorCode, this.onFull);

  final File file;
  final int errorCode;
  final void Function()? onFull;

  @override
  String get path => file.path;

  @override
  Future<bool> exists() => file.exists();

  @override
  bool existsSync() => file.existsSync();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete();

  @override
  Future<FileStat> stat() => file.stat();

  @override
  Future<int> length() => file.length();

  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      file.open(mode: mode);

  @override
  Future<Never> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await file.writeAsBytes(bytes.sublist(0, bytes.length ~/ 2));
    if (onFull != null) {
      onFull!();
      await Completer<Never>().future;
    }
    throw FileSystemException(
      'writeFrom failed',
      path,
      OSError('Full', errorCode),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Runs [body] while Windows says [error] whenever a file is renamed, the first
/// [times] or always. Writing into a file still works.
Future<T> withFilesInUse<T>(
  int error,
  Future<T> Function() body, {
  int? times,
}) => IOOverrides.runWithIOOverrides(body, _InUse(error, times));

final class _InUse extends IOOverrides {
  _InUse(this.error, this.times);

  final int error;
  int? times;

  @override
  File createFile(String path) => _FileInUse(super.createFile(path), this);
}

class _FileInUse implements File {
  _FileInUse(this.file, this.disk);

  final File file;
  final _InUse disk;

  @override
  String get path => file.path;

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) => file.delete();

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => file.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Future<File> rename(String newPath) async {
    final times = disk.times;
    if (times == 0) return file.rename(newPath);
    if (times != null) disk.times = times - 1;
    throw FileSystemException(
      'Cannot rename file',
      path,
      OSError('In use', disk.error),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
