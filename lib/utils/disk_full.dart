import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;

/// What a system says when a file cannot be written because the disk, or the
/// part of it that the user may use, is full. These numbers mean something else
/// on the other systems.
const _errors = {
  // ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL.
  'windows': {39, 112},
  // ENOSPC, EDQUOT.
  'macos': {28, 69},
  'ios': {28, 69},
  'linux': {28, 122},
  'android': {28, 122},
};

/// Whether [errorCode], of an [OSError], means that the disk is full.
bool isDiskFullCode(int? errorCode, {String? system}) =>
    _errors[system ?? Platform.operatingSystem]!.contains(errorCode);

/// Whether [error] was thrown because the disk is full.
bool isDiskFull(Object error, {String? system}) => error is FileSystemException
    ? isDiskFullCode(error.osError?.errorCode, system: system)
    // SQLITE_FULL.
    : error is DatabaseException && error.getResultCode() == 13;
