import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Reads string values from the Windows registry through advapi32 over FFI.
///
/// This replaces a `reg.exe query` child process: no process to start, no
/// console window, no dependence on PATH, and no text output to parse. Every
/// function returns null on any failure and on every other platform.

/// HKEY_CURRENT_USER and HKEY_LOCAL_MACHINE. The predefined handles are
/// 32-bit values sign-extended to pointer width on 64-bit Windows.
const int kHkeyCurrentUser = -0x7FFFFFFF; // (HKEY)(LONG)0x80000001
const int kHkeyLocalMachine = -0x7FFFFFFE; // (HKEY)(LONG)0x80000002

const int _keyQueryValue = 0x0001;
const int _keyWow64_64Key = 0x0100;
const int _rrfRtRegSz = 0x00000002;
const int _errorSuccess = 0;
const int _errorMoreData = 234;

typedef _RegOpenKeyExWNative =
    Int32 Function(
      IntPtr hKey,
      Pointer<Utf16> lpSubKey,
      Uint32 ulOptions,
      Uint32 samDesired,
      Pointer<IntPtr> phkResult,
    );
typedef _RegOpenKeyExWDart =
    int Function(
      int hKey,
      Pointer<Utf16> lpSubKey,
      int ulOptions,
      int samDesired,
      Pointer<IntPtr> phkResult,
    );

typedef _RegGetValueWNative =
    Int32 Function(
      IntPtr hKey,
      Pointer<Utf16> lpSubKey,
      Pointer<Utf16> lpValue,
      Uint32 dwFlags,
      Pointer<Uint32> pdwType,
      Pointer<Void> pvData,
      Pointer<Uint32> pcbData,
    );
typedef _RegGetValueWDart =
    int Function(
      int hKey,
      Pointer<Utf16> lpSubKey,
      Pointer<Utf16> lpValue,
      int dwFlags,
      Pointer<Uint32> pdwType,
      Pointer<Void> pvData,
      Pointer<Uint32> pcbData,
    );

typedef _RegCloseKeyNative = Int32 Function(IntPtr hKey);
typedef _RegCloseKeyDart = int Function(int hKey);

/// The REG_SZ value [name] under [hive]\[subKey] in the 64-bit registry
/// view, or null when it is missing, of another type, or unreadable.
String? readRegistryString(int hive, String subKey, String name) {
  if (!Platform.isWindows) return null;
  try {
    return _read(hive, subKey, name);
  } catch (_) {
    return null;
  }
}

String? _read(int hive, String subKey, String name) {
  final advapi32 = DynamicLibrary.open('advapi32.dll');
  final open = advapi32
      .lookupFunction<_RegOpenKeyExWNative, _RegOpenKeyExWDart>(
        'RegOpenKeyExW',
      );
  final getValue = advapi32
      .lookupFunction<_RegGetValueWNative, _RegGetValueWDart>('RegGetValueW');
  final close = advapi32.lookupFunction<_RegCloseKeyNative, _RegCloseKeyDart>(
    'RegCloseKey',
  );

  final subKeyPtr = subKey.toNativeUtf16();
  final namePtr = name.toNativeUtf16();
  final handle = calloc<IntPtr>();
  final size = calloc<Uint32>();
  Pointer<Uint16> data = nullptr;
  var opened = false;
  try {
    if (open(hive, subKeyPtr, 0, _keyQueryValue | _keyWow64_64Key, handle) !=
        _errorSuccess) {
      return null;
    }
    opened = true;
    // A value can change between the size query and the read; retry a few
    // times when it grew.
    for (var attempt = 0; attempt < 3; attempt++) {
      size.value = 0;
      var rc = getValue(
        handle.value,
        nullptr,
        namePtr,
        _rrfRtRegSz,
        nullptr,
        nullptr,
        size,
      );
      if (rc != _errorSuccess) return null;
      final bytes = size.value;
      if (bytes == 0 || bytes > 64 * 1024) return null;
      if (data != nullptr) calloc.free(data);
      data = calloc<Uint16>((bytes + 1) ~/ 2 + 1);
      rc = getValue(
        handle.value,
        nullptr,
        namePtr,
        _rrfRtRegSz,
        nullptr,
        data.cast(),
        size,
      );
      if (rc == _errorMoreData) continue;
      if (rc != _errorSuccess) return null;
      // RRF_RT_REG_SZ guarantees a terminating NUL.
      return data.cast<Utf16>().toDartString();
    }
    return null;
  } finally {
    if (opened) close(handle.value);
    if (data != nullptr) calloc.free(data);
    calloc.free(subKeyPtr);
    calloc.free(namePtr);
    calloc.free(handle);
    calloc.free(size);
  }
}
