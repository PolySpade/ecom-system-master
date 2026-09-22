import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_flutter/core/ffmpeg_locator.dart';

void main() {
  late Directory tempDir;

  String exeName(String name) => Platform.isWindows ? '$name.exe' : name;

  File placeExe(String dir, String name) {
    final file = File(p.join(dir, exeName(name)));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('fake $name binary');
    return file;
  }

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('ffmpeg_locator_test_');
    FfmpegLocator.resetCache();
    // Isolate from the real machine: empty base dir, no common paths,
    // empty PATH.
    FfmpegLocator.debugBaseDirOverride = p.join(tempDir.path, 'app');
    Directory(FfmpegLocator.debugBaseDirOverride!).createSync(recursive: true);
    FfmpegLocator.debugCommonPathsOverride = [];
    FfmpegLocator.debugEnvironmentOverride = {'PATH': ''};
  });

  tearDown(() {
    FfmpegLocator.debugPlatformOverride = null;
    FfmpegLocator.debugBaseDirOverride = null;
    FfmpegLocator.debugCommonPathsOverride = null;
    FfmpegLocator.debugEnvironmentOverride = null;
    FfmpegLocator.resetCache();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('returns null when ffmpeg exists nowhere', () async {
    expect(await FfmpegLocator.findFfmpeg(), isNull);
    expect(await FfmpegLocator.findFfprobe(), isNull);
  });

  test('finds ffmpeg in ffmpeg/bin/ beside the executable', () async {
    final baseDir = FfmpegLocator.debugBaseDirOverride!;
    final file = placeExe(p.join(baseDir, 'ffmpeg', 'bin'), 'ffmpeg');

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));
  });

  test('finds ffmpeg directly beside the executable', () async {
    final baseDir = FfmpegLocator.debugBaseDirOverride!;
    final file = placeExe(baseDir, 'ffmpeg');

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));
  });

  test('finds ffmpeg in a common install path', () async {
    final commonDir = p.join(tempDir.path, 'common');
    final file = placeExe(commonDir, 'ffmpeg');
    FfmpegLocator.debugCommonPathsOverride = [commonDir];

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));
  });

  test('falls back to PATH directories', () async {
    final pathDir = p.join(tempDir.path, 'onpath');
    final file = placeExe(pathDir, 'ffmpeg');
    FfmpegLocator.debugEnvironmentOverride = {'PATH': pathDir};

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));
  });

  test('bundled dir wins over common paths and PATH', () async {
    final baseDir = FfmpegLocator.debugBaseDirOverride!;
    final bundled = placeExe(p.join(baseDir, 'ffmpeg', 'bin'), 'ffmpeg');
    final commonDir = p.join(tempDir.path, 'common');
    placeExe(commonDir, 'ffmpeg');
    final pathDir = p.join(tempDir.path, 'onpath');
    placeExe(pathDir, 'ffmpeg');
    FfmpegLocator.debugCommonPathsOverride = [commonDir];
    FfmpegLocator.debugEnvironmentOverride = {'PATH': pathDir};

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(bundled.path));
  });

  test('common path wins over PATH', () async {
    final commonDir = p.join(tempDir.path, 'common');
    final common = placeExe(commonDir, 'ffmpeg');
    final pathDir = p.join(tempDir.path, 'onpath');
    placeExe(pathDir, 'ffmpeg');
    FfmpegLocator.debugCommonPathsOverride = [commonDir];
    FfmpegLocator.debugEnvironmentOverride = {'PATH': pathDir};

    expect(await FfmpegLocator.findFfmpeg(), p.normalize(common.path));
  });

  test('ffmpeg and ffprobe are located independently', () async {
    final baseDir = FfmpegLocator.debugBaseDirOverride!;
    final probe = placeExe(p.join(baseDir, 'ffmpeg', 'bin'), 'ffprobe');

    expect(await FfmpegLocator.findFfmpeg(), isNull);
    expect(await FfmpegLocator.findFfprobe(), p.normalize(probe.path));
  });

  group('per-platform candidates', () {
    /// The candidate list for a platform, with the tempdir base but the
    /// REAL common paths (so the platform's install locations show up).
    List<String> candidatesFor(FfmpegHostPlatform platform) {
      FfmpegLocator.debugPlatformOverride = platform;
      FfmpegLocator.debugCommonPathsOverride = null;
      FfmpegLocator.debugEnvironmentOverride = {'PATH': ''};
      return FfmpegLocator.debugCandidatePaths('ffmpeg');
    }

    test('macOS checks Homebrew, MacPorts, and the bundle Resources dir', () {
      final candidates = candidatesFor(FfmpegHostPlatform.macos);

      expect(candidates, contains('/opt/homebrew/bin/ffmpeg'));
      expect(candidates, contains('/usr/local/bin/ffmpeg'));
      expect(candidates, contains('/opt/local/bin/ffmpeg'));
      // Contents/MacOS/<exe> -> Contents/Resources/ffmpeg
      expect(
        candidates.any((c) => c.endsWith(p.join('Resources', 'ffmpeg'))),
        isTrue,
        reason: 'a bundled binary in Contents/Resources must be found',
      );
      // No Windows-only paths or suffixes leak in.
      expect(candidates.any((c) => c.contains('Program Files')), isFalse);
      expect(candidates.any((c) => c.endsWith('.exe')), isFalse);
    });

    test('bundled candidates still come before installed ones on macOS', () {
      final candidates = candidatesFor(FfmpegHostPlatform.macos);
      final bundled = candidates.indexWhere(
        (c) => c.startsWith(FfmpegLocator.debugBaseDirOverride!),
      );
      final homebrew = candidates.indexOf('/opt/homebrew/bin/ffmpeg');

      expect(bundled, isNonNegative);
      expect(bundled, lessThan(homebrew));
    });

    test('Windows keeps its .exe suffix and install paths', () {
      final candidates = candidatesFor(FfmpegHostPlatform.windows);

      expect(candidates.every((c) => c.endsWith('.exe')), isTrue);
      // p.join uses the HOST separator, so match the directory prefix
      // rather than a hardcoded backslash path.
      expect(
        candidates.any((c) => c.startsWith(r'C:\ffmpeg\bin')),
        isTrue,
      );
      expect(candidates.any((c) => c.contains('homebrew')), isFalse);
      expect(candidates.any((c) => c.contains('Resources')), isFalse);
    });

    test('other platforms get no common install paths', () {
      final candidates = candidatesFor(FfmpegHostPlatform.other);

      expect(candidates.any((c) => c.contains('homebrew')), isFalse);
      expect(candidates.any((c) => c.contains('Program Files')), isFalse);
    });

    test('PATH is split with the platform separator', () {
      FfmpegLocator.debugPlatformOverride = FfmpegHostPlatform.macos;
      FfmpegLocator.debugCommonPathsOverride = [];
      FfmpegLocator.debugEnvironmentOverride = {'PATH': '/one:/two'};
      expect(
        FfmpegLocator.debugCandidatePaths('ffmpeg'),
        containsAll(<String>['/one/ffmpeg', '/two/ffmpeg']),
      );

      FfmpegLocator.debugPlatformOverride = FfmpegHostPlatform.windows;
      FfmpegLocator.debugEnvironmentOverride = {'PATH': r'C:\one;C:\two'};
      // p.join uses the HOST separator, so assert the PATH entry was split
      // on ';' rather than the exact slash the join produced.
      final windowsCandidates = FfmpegLocator.debugCandidatePaths('ffmpeg');
      expect(
        windowsCandidates.where((c) => c.startsWith(r'C:\one')).length,
        1,
      );
      expect(
        windowsCandidates.where((c) => c.startsWith(r'C:\two')).length,
        1,
      );
    });
  });

  test('result is cached until resetCache()', () async {
    final baseDir = FfmpegLocator.debugBaseDirOverride!;
    final file = placeExe(p.join(baseDir, 'ffmpeg', 'bin'), 'ffmpeg');
    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));

    file.deleteSync();
    // Cached hit survives the file's deletion...
    expect(await FfmpegLocator.findFfmpeg(), p.normalize(file.path));

    // ...until the cache is reset.
    FfmpegLocator.resetCache();
    expect(await FfmpegLocator.findFfmpeg(), isNull);
  });
}
