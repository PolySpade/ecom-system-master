/// Process Priority - lowers a spawned process's scheduling priority
/// (COMP-04/SET-06), so background FFmpeg never starves the recording.
///
/// Ports ecom-py/video_compressor.py's PRIORITY_FLAGS behavior. ecom-py
/// passes the priority class as a CreateProcess creation flag; Dart's
/// Process.start exposes no creation flags, so this shim instead applies
/// the priority immediately after spawn via kernel32
/// OpenProcess/SetPriorityClass (dart:ffi). The child runs at its default
/// priority for the few milliseconds between spawn and this call - an
/// accepted tradeoff for keeping Process.start's reliable argument
/// handling, piped/drainable output, and exit codes.
///
/// macOS (and Linux) have no priority classes, so the same three settings
/// map onto POSIX nice values ([priorityNiceValues]) applied with `renice`.
/// Two consequences worth knowing:
/// - `renice` is spawned synchronously; it is a tiny, short-lived process
///   run once per compression job, not per frame.
/// - a non-root user can only ever RAISE niceness, so re-raising a niced
///   child back to 'normal' fails (returns false) instead of speeding it
///   back up. Compression only ever lowers priority, so this does not
///   affect the app - it only limits after-the-fact adjustment.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Windows priority class flags (WinBase.h), matching ecom-py's
/// PRIORITY_FLAGS map key-for-key.
const Map<String, int> priorityClassFlags = {
  'low': 0x00000040, // IDLE_PRIORITY_CLASS
  'below_normal': 0x00004000, // BELOW_NORMAL_PRIORITY_CLASS
  'normal': 0x00000020, // NORMAL_PRIORITY_CLASS
};

/// POSIX nice values for the same three settings (macOS/Linux). Chosen to
/// mirror the Windows classes: IDLE -> the maximum nice value, BELOW_NORMAL
/// -> clearly deprioritized but still progressing, NORMAL -> the default.
const Map<String, int> priorityNiceValues = {
  'low': 19,
  'below_normal': 10,
  'normal': 0,
};

// Process access rights (winnt.h).
const int _processSetInformation = 0x0200;
const int _processQueryLimitedInformation = 0x1000;

// Top-level finals are lazily initialized in Dart, so kernel32 is only
// loaded on first use - and both entry points below guard on
// Platform.isWindows before touching these.
final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

final int Function(int, int, int) _openProcess = _kernel32.lookupFunction<
    IntPtr Function(Uint32, Int32, Uint32),
    int Function(int, int, int)>('OpenProcess');

final int Function(int, int) _setPriorityClass = _kernel32.lookupFunction<
    Int32 Function(IntPtr, Uint32), int Function(int, int)>('SetPriorityClass');

final int Function(int) _getPriorityClass = _kernel32.lookupFunction<
    Uint32 Function(IntPtr), int Function(int)>('GetPriorityClass');

final int Function(int) _closeHandle = _kernel32.lookupFunction<
    Int32 Function(IntPtr), int Function(int)>('CloseHandle');

/// Sets the scheduling priority of process [pid] to [priority] ('low',
/// 'below_normal', or 'normal'; unknown values fall back to
/// 'below_normal', matching ecom-py). Returns true on success, false when
/// the process is gone, the platform is unsupported, or the OS refused the
/// change.
bool setProcessPriority(int pid, String priority) {
  if (Platform.isMacOS || Platform.isLinux) {
    return _setPosixPriority(pid, priority);
  }
  if (!Platform.isWindows) {
    return false;
  }
  final flag =
      priorityClassFlags[priority] ?? priorityClassFlags['below_normal']!;
  final handle = _openProcess(_processSetInformation, 0, pid);
  if (handle == 0) {
    return false;
  }
  try {
    return _setPriorityClass(handle, flag) != 0;
  } finally {
    _closeHandle(handle);
  }
}

/// Applies the POSIX equivalent of a priority class with `renice`. The
/// positional-priority form (`renice <value> -p <pid>`) sets an ABSOLUTE
/// nice value on both BSD/macOS and GNU/Linux; the `-n` form is an
/// increment on some platforms, so it is deliberately not used.
bool _setPosixPriority(int pid, String priority) {
  final nice = priorityNiceValues[priority] ?? priorityNiceValues['below_normal']!;
  try {
    final result = Process.runSync('renice', ['$nice', '-p', '$pid']);
    return result.exitCode == 0;
  } catch (_) {
    // renice missing from PATH - priority is an optimization, never fatal.
    return false;
  }
}

/// Returns the current nice value of process [pid] on macOS/Linux, or null
/// when it cannot be read (no such process, `ps` unavailable, or a
/// non-POSIX platform). Test-support for verifying [setProcessPriority]
/// round-trips.
@visibleForTesting
int? queryProcessNiceValue(int pid) {
  if (!Platform.isMacOS && !Platform.isLinux) {
    return null;
  }
  try {
    final result = Process.runSync('ps', ['-o', 'nice=', '-p', '$pid']);
    if (result.exitCode != 0) return null;
    return int.tryParse((result.stdout as String).trim());
  } catch (_) {
    return null;
  }
}

/// Returns the current priority class flag of process [pid], or null when
/// it cannot be queried (or on non-Windows platforms). Test-support for
/// verifying [setProcessPriority] round-trips.
@visibleForTesting
int? queryProcessPriorityClass(int pid) {
  if (!Platform.isWindows) {
    return null;
  }
  final handle = _openProcess(_processQueryLimitedInformation, 0, pid);
  if (handle == 0) {
    return null;
  }
  try {
    final flag = _getPriorityClass(handle);
    return flag == 0 ? null : flag;
  } finally {
    _closeHandle(handle);
  }
}
