/// Disk Space guard - free-space probe + pre-recording threshold check.
///
/// STO-02/CAM-05: a disk-space check runs before starting a recording; the
/// operator is blocked when free space is critically low and warned when it
/// is merely low. ecom-py has no free-space guard (its only related
/// constant, MAX_STORAGE_GB=500, is unused), so the threshold lives in this
/// app's config as `storage.min_free_space_gb`.
///
/// Two probes, same contract: Win32 GetDiskFreeSpaceEx on Windows, and
/// `df -Pk` on macOS/Linux (POSIX output format - one line per filesystem,
/// 1KiB blocks - rather than an FFI `statfs`, whose struct layout differs
/// per platform and architecture). Either probe failing returns null, which
/// [evaluateDiskSpace] treats as ok: a broken probe must never block a
/// recording.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// Result of evaluating free disk space against the configured threshold.
enum DiskSpaceStatus {
  /// Plenty of space (or space unknown - never block on a failed probe).
  ok,

  /// Below 5x the threshold: warn the operator but allow recording.
  low,

  /// Below the threshold: block starting a new recording.
  critical,
}

/// Pure threshold logic (unit-testable without Win32). A null [freeGb]
/// (probe failed / non-Windows) is treated as ok so a broken probe can
/// never block recording.
DiskSpaceStatus evaluateDiskSpace(double? freeGb, {required double minFreeGb}) {
  if (freeGb == null) return DiskSpaceStatus.ok;
  if (freeGb < minFreeGb) return DiskSpaceStatus.critical;
  if (freeGb < minFreeGb * 5) return DiskSpaceStatus.low;
  return DiskSpaceStatus.ok;
}

/// Parses the available-space column (KiB) out of `df -Pk` output, or null
/// when the output is not the expected POSIX format. Pure so the parsing is
/// testable without a real volume.
///
/// POSIX columns: Filesystem, 1024-blocks, Used, Available, Capacity,
/// "Mounted on" - Available is read from the left because the mount point
/// (last column) is the field most likely to contain spaces.
int? parseDfAvailableKb(String dfOutput) {
  final lines = dfOutput
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.length < 2) return null;
  final fields = lines.last.split(RegExp(r'\s+'));
  if (fields.length < 4) return null;
  return int.tryParse(fields[3]);
}

/// Returns the free space (GB, available to the current user) on the volume
/// containing [path], or null when it cannot be determined.
///
/// Falls back to the nearest existing ancestor directory when [path] does
/// not exist yet (e.g. videos/ before the first recording).
double? getFreeSpaceGb(String path) {
  if (Platform.isMacOS || Platform.isLinux) return _posixFreeSpaceGb(path);
  if (!Platform.isWindows) return null;

  var probePath = p.normalize(p.absolute(path));
  if (!Directory(probePath).existsSync()) {
    final root = p.rootPrefix(probePath);
    if (root.isEmpty) return null;
    probePath = root;
  }

  final pathPtr = probePath.toNativeUtf16();
  final freeAvailable = calloc<Uint64>();
  final totalBytes = calloc<Uint64>();
  final totalFree = calloc<Uint64>();
  try {
    final result = GetDiskFreeSpaceEx(
      PCWSTR(pathPtr),
      freeAvailable,
      totalBytes,
      totalFree,
    );
    if (!result.value) return null;
    return freeAvailable.value / (1024 * 1024 * 1024);
  } catch (_) {
    return null;
  } finally {
    calloc.free(pathPtr);
    calloc.free(freeAvailable);
    calloc.free(totalBytes);
    calloc.free(totalFree);
  }
}

double? _posixFreeSpaceGb(String path) {
  final probePath = _nearestExistingDir(p.normalize(p.absolute(path)));
  if (probePath == null) return null;
  try {
    final result = Process.runSync('df', ['-Pk', probePath]);
    if (result.exitCode != 0) return null;
    final availableKb = parseDfAvailableKb(result.stdout as String);
    if (availableKb == null) return null;
    return availableKb / (1024 * 1024);
  } catch (_) {
    // df missing from PATH - report "unknown" rather than blocking.
    return null;
  }
}

/// Walks up from [dir] to the first directory that exists, so a configured
/// but not-yet-created video folder still probes the right volume. Returns
/// null only if even the filesystem root is unreadable.
String? _nearestExistingDir(String dir) {
  var current = dir;
  while (true) {
    if (Directory(current).existsSync()) return current;
    final parent = p.dirname(current);
    if (parent == current) return null;
    current = parent;
  }
}
