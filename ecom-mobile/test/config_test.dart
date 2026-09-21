/// Config tests: the mobile key set, path resolution, and tolerance of a
/// malformed settings.json.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_mobile/core/camera_service.dart';
import 'package:ecom_mobile/core/config.dart';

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

  test('mobile defaults', () {
    final config = Config.loadFrom(tempDir.path);

    expect(config.cameraFacing, CameraFacing.back);
    expect(config.fps, 30);
    expect(config.recordingBitrateKbps, 6000);
    expect(config.watermarkEnabled, isTrue);
    expect(config.keepScreenAwake, isTrue);
    expect(config.resumeAfterInterruption, isTrue);
    expect(config.minFreeSpaceGb, 1.0);
  });

  test('settings.json keys deep-merge over defaults', () {
    File(p.join(tempDir.path, 'settings.json')).writeAsStringSync('''
      {
        "camera": { "facing": "front" },
        "app": { "keep_screen_awake": false }
      }
    ''');

    final config = Config.loadFrom(tempDir.path);

    expect(config.cameraFacing, CameraFacing.front);
    expect(config.keepScreenAwake, isFalse);
    // Untouched keys keep their defaults.
    expect(config.resumeAfterInterruption, isTrue);
    expect(config.fps, 30);
  });

  test('malformed settings.json falls back to defaults', () {
    File(p.join(tempDir.path, 'settings.json'))
        .writeAsStringSync('{not valid json');

    final config = Config.loadFrom(tempDir.path);

    expect(config.cameraFacing, CameraFacing.back);
    expect(config.fps, 30);
    expect(config.keepScreenAwake, isTrue);
  });

  test('a desktop settings.json still loads (dead keys ignored)', () {
    // A file written by the Windows/Python app: every key below is
    // desktop-only and must neither crash nor change mobile behavior.
    File(p.join(tempDir.path, 'settings.json')).writeAsStringSync('''
      {
        "video": { "codec": "XVID", "fps": 24 },
        "camera": { "index": 2, "exposure": -7, "brightness": 200 },
        "app": { "flask_host": "0.0.0.0", "flask_port": 5000 },
        "compression": { "enabled": true, "crf": 28 }
      }
    ''');

    final config = Config.loadFrom(tempDir.path);

    // The one key that does apply is honored.
    expect(config.fps, 24);
    // The camera index is NOT reinterpreted as a facing.
    expect(config.cameraFacing, CameraFacing.back);
    expect(config.keepScreenAwake, isTrue);
  });

  test('loadFrom resolves relative storage paths against baseDir', () {
    final config = Config.loadFrom(tempDir.path);

    // video_path defaults to the absolute Movies collection path; the
    // relative database/log defaults resolve against baseDir.
    expect(
      config.databasePath,
      p.normalize(p.join(tempDir.path, 'database.db')),
    );
    expect(config.logPath, p.normalize(p.join(tempDir.path, 'logs')));
  });
}
