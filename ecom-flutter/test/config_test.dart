import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_flutter/core/config.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('config_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('defaultBaseDir', () {
    test('macOS uses Application Support, never the app bundle', () {
      final home = p.join(tempDir.path, 'home');

      final baseDir = Config.defaultBaseDir(
        isMacOS: true,
        environment: {'HOME': home},
      );

      expect(
        baseDir,
        p.join(home, 'Library', 'Application Support', 'ecom_flutter'),
      );
      expect(Directory(baseDir).existsSync(), isTrue,
          reason: 'the data directory must be created on demand');
      expect(baseDir.contains('.app'), isFalse,
          reason: 'writing inside the bundle breaks the code signature');
    });

    test('macOS without HOME falls back instead of throwing at startup', () {
      final baseDir = Config.defaultBaseDir(
        isMacOS: true,
        environment: const {},
      );

      expect(baseDir, p.dirname(Platform.resolvedExecutable));
    });

    test('other platforms keep the beside-the-executable layout', () {
      expect(
        Config.defaultBaseDir(isMacOS: false, environment: const {}),
        p.dirname(Platform.resolvedExecutable),
      );
    });

    test('storage paths resolve under the chosen base dir', () {
      final home = p.join(tempDir.path, 'home');
      final baseDir = Config.defaultBaseDir(
        isMacOS: true,
        environment: {'HOME': home},
      );

      final config = Config.loadFrom(baseDir);

      // Relative defaults follow the base dir; the folder layout under it is
      // unchanged, so archives stay ecom-py-compatible.
      expect(config.videoStoragePath, p.join(baseDir, 'videos'));
      expect(config.databasePath, p.join(baseDir, 'database.db'));
      expect(config.logPath, p.join(baseDir, 'logs'));
    });
  });

  test('compression defaults mirror ecom-py settings_manager.py', () {
    final config = Config.loadFrom(tempDir.path);

    expect(config.compressionEnabled, isTrue);
    expect(config.compressionCodec, 'h264');
    expect(config.compressionCrf, 23);
    expect(config.compressionPreset, 'medium');
    expect(config.compressionDeleteOriginal, isTrue);
    expect(config.compressionPriority, 'below_normal');
  });

  test('settings.json compression keys deep-merge over defaults', () {
    File(p.join(tempDir.path, 'settings.json')).writeAsStringSync('''
      {
        "compression": {
          "codec": "h265",
          "crf": 28,
          "delete_original": false
        }
      }
    ''');

    final config = Config.loadFrom(tempDir.path);

    // Overridden keys.
    expect(config.compressionCodec, 'h265');
    expect(config.compressionCrf, 28);
    expect(config.compressionDeleteOriginal, isFalse);
    // Untouched keys keep their defaults.
    expect(config.compressionEnabled, isTrue);
    expect(config.compressionPreset, 'medium');
    expect(config.compressionPriority, 'below_normal');
  });

  test('malformed settings.json falls back to defaults', () {
    File(p.join(tempDir.path, 'settings.json'))
        .writeAsStringSync('{not valid json');

    final config = Config.loadFrom(tempDir.path);

    expect(config.compressionEnabled, isTrue);
    expect(config.compressionCrf, 23);
  });

  test('loadFrom resolves relative storage paths against baseDir', () {
    final config = Config.loadFrom(tempDir.path);

    expect(config.videoStoragePath, p.normalize(p.join(tempDir.path, 'videos')));
    expect(
      config.databasePath,
      p.normalize(p.join(tempDir.path, 'database.db')),
    );
  });
}
