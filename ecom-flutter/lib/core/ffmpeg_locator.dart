/// FFmpeg Locator - discovers ffmpeg/ffprobe binaries at runtime (COMP-02).
///
/// Behavioral port of the discovery logic in
/// ecom-py/video_compressor.py's check_ffmpeg_installed(): bundled
/// locations beside the executable are checked first, then common install
/// paths for the host OS, then every directory on PATH. Unlike ecom-py this
/// class verifies discovery by file existence rather than spawning
/// `ffmpeg -version` - callers get a concrete path or null, never a hung
/// child process.
///
/// Platform differences, all confined to [FfmpegLocator._candidatePaths]:
/// the `.exe` suffix and the `;` PATH separator are Windows-only, the
/// common install paths differ per OS (Homebrew/MacPorts on macOS), and a
/// macOS app bundle keeps its executable in `Contents/MacOS/`, so a bundled
/// FFmpeg placed in `Contents/Resources/` is also checked.
///
/// NOTE: this file's public contract (`findFfmpeg`/`findFfprobe`) is shared
/// with the Phase-2 worktree's watermarking work - do not change the two
/// static method signatures.
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

/// The host OS shapes of FFmpeg discovery.
enum FfmpegHostPlatform { windows, macos, other }

/// Static discovery of FFmpeg-family executables: bundled dir beside the
/// executable, common install paths, then PATH. Results are cached per
/// executable name for the process lifetime (mirrors ecom-py's
/// `_ffmpeg_available` cache).
class FfmpegLocator {
  FfmpegLocator._();

  /// Cached lookups keyed by base executable name ('ffmpeg', 'ffprobe').
  /// A key being present with a null value means "searched, not found".
  static final Map<String, String?> _cache = {};

  /// Test seam: overrides the directory treated as "beside the executable".
  @visibleForTesting
  static String? debugBaseDirOverride;

  /// Test seam: overrides the common-install-path candidates.
  @visibleForTesting
  static List<String>? debugCommonPathsOverride;

  /// Test seam: overrides [Platform.environment] (for PATH scanning).
  @visibleForTesting
  static Map<String, String>? debugEnvironmentOverride;

  /// Test seam: overrides the detected host platform, so each platform's
  /// candidate list can be asserted from any dev machine.
  @visibleForTesting
  static FfmpegHostPlatform? debugPlatformOverride;

  /// The ordered candidate paths searched for [name] ('ffmpeg'/'ffprobe'),
  /// including the platform's executable suffix - test-visible so the
  /// per-platform ordering can be asserted directly.
  @visibleForTesting
  static List<String> debugCandidatePaths(String name) =>
      _candidatePaths(_exeNameFor(name)).toList();

  /// The on-disk executable name for [name] on the host platform.
  static String _exeNameFor(String name) =>
      _hostPlatform == FfmpegHostPlatform.windows ? '$name.exe' : name;

  static FfmpegHostPlatform get _hostPlatform {
    final override = debugPlatformOverride;
    if (override != null) return override;
    if (Platform.isWindows) return FfmpegHostPlatform.windows;
    if (Platform.isMacOS) return FfmpegHostPlatform.macos;
    return FfmpegHostPlatform.other;
  }

  /// Clears the per-process discovery cache (test use).
  @visibleForTesting
  static void resetCache() => _cache.clear();

  /// Returns the full path to `ffmpeg` (`ffmpeg.exe` on Windows), or null
  /// when it cannot be found in the bundled dir, common install paths, or
  /// PATH.
  static Future<String?> findFfmpeg() async => _find('ffmpeg');

  /// Returns the full path to `ffprobe` (`ffprobe.exe` on Windows), or null
  /// when it cannot be found in the bundled dir, common install paths, or
  /// PATH.
  static Future<String?> findFfprobe() async => _find('ffprobe');

  static String? _find(String name) {
    if (_cache.containsKey(name)) {
      return _cache[name];
    }
    final found = _search(name);
    _cache[name] = found;
    return found;
  }

  static String? _search(String name) {
    final exeName = _exeNameFor(name);

    for (final candidate in _candidatePaths(exeName)) {
      if (File(candidate).existsSync()) {
        return p.normalize(candidate);
      }
    }
    return null;
  }

  /// Ordered candidate file paths: (1) bundled beside the executable,
  /// (2) common install locations, (3) each directory on PATH. Mirrors
  /// ecom-py/video_compressor.py's `common_paths` ordering.
  static Iterable<String> _candidatePaths(String exeName) sync* {
    final platform = _hostPlatform;
    final baseDir =
        debugBaseDirOverride ?? p.dirname(Platform.resolvedExecutable);

    // (1) Bundled beside the executable - the install-controlled location
    // checked first, matching ecom-py's script_dir candidates.
    yield p.join(baseDir, exeName);
    yield p.join(baseDir, 'ffmpeg', exeName);
    yield p.join(baseDir, 'ffmpeg', 'bin', exeName);

    // (1b) macOS app bundles: the executable lives in `Foo.app/Contents/
    // MacOS/`, so a bundled binary belongs in the sibling `Resources/`
    // directory (where `flutter build macos` copies extra resources).
    if (platform == FfmpegHostPlatform.macos) {
      final resources = p.join(p.dirname(baseDir), 'Resources');
      yield p.join(resources, exeName);
      yield p.join(resources, 'ffmpeg', exeName);
      yield p.join(resources, 'ffmpeg', 'bin', exeName);
    }

    // (2) Common install paths for the host OS (ecom-py only knows the
    // Windows ones).
    final environment = debugEnvironmentOverride ?? Platform.environment;
    final commonDirs = debugCommonPathsOverride ??
        switch (platform) {
          FfmpegHostPlatform.windows => [
              r'C:\ffmpeg\bin',
              r'C:\Program Files\ffmpeg\bin',
              r'C:\Program Files (x86)\ffmpeg\bin',
              if (environment['USERPROFILE'] != null)
                p.join(environment['USERPROFILE']!, 'ffmpeg', 'bin'),
            ],
          // Homebrew on Apple silicon, Homebrew on Intel, then MacPorts -
          // a GUI app launched from Finder does NOT inherit a shell PATH,
          // so these must be checked explicitly rather than relying on (3).
          FfmpegHostPlatform.macos => [
              '/opt/homebrew/bin',
              '/usr/local/bin',
              '/opt/local/bin',
            ],
          FfmpegHostPlatform.other => const <String>[],
        };
    for (final dir in commonDirs) {
      yield p.join(dir, exeName);
    }

    // (3) PATH scan.
    final pathValue = environment['PATH'] ?? environment['Path'] ?? '';
    final separator = platform == FfmpegHostPlatform.windows ? ';' : ':';
    for (final dir in pathValue.split(separator)) {
      if (dir.trim().isEmpty) continue;
      yield p.join(dir.trim(), exeName);
    }
  }
}
