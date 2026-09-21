import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_mobile/core/camera_service.dart';
import 'package:ecom_mobile/core/config.dart';
import 'package:ecom_mobile/core/settings_manager.dart';

void main() {
  late Directory tempDir;
  late String settingsPath;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('settings_manager_test_');
    settingsPath = p.join(tempDir.path, 'settings.json');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('loading', () {
    test('missing file falls back to full defaults', () {
      final sm = SettingsManager(settingsPath);

      expect(sm.getVideoResolution(), (1280, 720));
      expect(sm.getVideoFps(), 30);
      expect(sm.getCameraFacing(), 'back');
      expect(sm.getKeepScreenAwake(), isTrue);
      expect(sm.getResumeAfterInterruption(), isTrue);
      expect(
        sm.getVideoStoragePath(),
        p.normalize('/storage/emulated/0/Movies/EcomTracker'),
      );
      expect(sm.getDatabasePath(), 'database.db');
      expect(sm.getLogPath(), 'logs');
      // Compression is opt-in and off by default.
      expect(sm.get('compression', 'enabled'), isFalse);
      expect(sm.get('compression', 'crf'), 28);
      // Desktop-only keys are not part of the mobile key set.
      expect(sm.get('compression', 'priority'), isNull);
      expect(sm.get('app', 'flask_host'), isNull);
    });

    test('partial file deep-merges over defaults (untouched keys survive)',
        () {
      File(settingsPath).writeAsStringSync(jsonEncode({
        'video': {'fps': 60},
        'camera': {'facing': 'front'},
      }));
      final sm = SettingsManager(settingsPath);

      expect(sm.getVideoFps(), 60);
      expect(sm.getCameraFacing(), 'front');
      // Sibling keys within the overridden categories keep their defaults.
      expect(sm.getVideoResolution(), (1280, 720));
      // Untouched categories keep full defaults.
      expect(
        sm.getVideoStoragePath(),
        p.normalize('/storage/emulated/0/Movies/EcomTracker'),
      );
      expect(sm.getKeepScreenAwake(), isTrue);
    });

    test('malformed JSON falls back to defaults without throwing', () {
      File(settingsPath).writeAsStringSync('{not valid json!');
      final sm = SettingsManager(settingsPath);
      expect(sm.getVideoFps(), 30);
    });

    test('non-object JSON falls back to defaults without throwing', () {
      File(settingsPath).writeAsStringSync('[1, 2, 3]');
      final sm = SettingsManager(settingsPath);
      expect(sm.getCameraFacing(), 'back');
    });

    test('unknown extra keys in file are preserved (not stripped)', () {
      File(settingsPath).writeAsStringSync(jsonEncode({
        'custom_category': {'foo': 'bar'},
      }));
      final sm = SettingsManager(settingsPath);
      expect(sm.get('custom_category', 'foo'), 'bar');
    });

    test('desktop-only keys are pruned from a settings.json written by '
        'the Windows/Python app', () {
      File(settingsPath).writeAsStringSync(jsonEncode({
        'video': {'codec': 'XVID', 'fps': 24},
        'camera': {'index': 2, 'exposure': -7, 'gain': 3, 'brightness': 200,
            'auto_exposure': false},
        'app': {'flask_host': '0.0.0.0', 'flask_port': 5000,
            'debug_mode': true},
        'compression': {'codec': 'h265', 'crf': 28},
        'custom_category': {'foo': 'bar'},
      }));
      final sm = SettingsManager(settingsPath);

      // Dead keys gone...
      expect(sm.get('video', 'codec'), isNull);
      expect(sm.get('camera', 'index'), isNull);
      expect(sm.get('camera', 'exposure'), isNull);
      expect(sm.get('camera', 'brightness'), isNull);
      expect(sm.get('app', 'flask_host'), isNull);
      // compression.crf is a LIVE mobile key - the desktop value survives.
      expect(sm.get('compression', 'crf'), 28);
      expect(sm.get('compression', 'codec'), isNull);
      // ...live keys in the same categories untouched...
      expect(sm.getVideoFps(), 24);
      expect(sm.getCameraFacing(), 'back');
      expect(sm.getKeepScreenAwake(), isTrue);
      // ...and keys the app does not own are still preserved.
      expect(sm.get('custom_category', 'foo'), 'bar');
    });

    test('pruning is persisted on the next save', () {
      File(settingsPath).writeAsStringSync(jsonEncode({
        'app': {'flask_port': 5000},
      }));
      final sm = SettingsManager(settingsPath);
      expect(sm.saveSettings(), isTrue);

      final raw = jsonDecode(File(settingsPath).readAsStringSync())
          as Map<String, dynamic>;
      expect((raw['app'] as Map).containsKey('flask_port'), isFalse);
    });
  });

  group('deepMerge', () {
    test('recursively merges nested maps and overwrites scalars', () {
      final base = <String, dynamic>{
        'a': {'x': 1, 'y': 2},
        'b': 'keep',
      };
      SettingsManager.deepMerge(base, {
        'a': {'y': 99, 'z': 3},
        'c': true,
      });

      expect(base['a'], {'x': 1, 'y': 99, 'z': 3});
      expect(base['b'], 'keep');
      expect(base['c'], isTrue);
    });

    test('scalar in updates replaces a map in base', () {
      final base = <String, dynamic>{
        'a': {'x': 1},
      };
      SettingsManager.deepMerge(base, {'a': 5});
      expect(base['a'], 5);
    });
  });

  group('persistence', () {
    test('saveSettings round-trips values through disk', () {
      final sm = SettingsManager(settingsPath);
      sm.setVideoResolution(1920, 1080);
      sm.set('video', 'fps', 60);
      sm.set('camera', 'facing', 'front');
      expect(sm.saveSettings(), isTrue);

      final reloaded = SettingsManager(settingsPath);
      expect(reloaded.getVideoResolution(), (1920, 1080));
      expect(reloaded.getVideoFps(), 60);
      expect(reloaded.getCameraFacing(), 'front');
    });

    test('saved file is human-editable indented JSON with all categories',
        () {
      final sm = SettingsManager(settingsPath);
      expect(sm.saveSettings(), isTrue);

      final raw = File(settingsPath).readAsStringSync();
      // Indented (multi-line), not a single-line blob.
      expect(raw.split('\n').length, greaterThan(5));

      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(
        decoded.keys.toSet(),
        {'video', 'camera', 'storage', 'app', 'compression'},
      );
    });

    test('saveSettings returns false when the path is unwritable', () {
      // A directory at the settings path makes the file write fail.
      final dirAsFile = p.join(tempDir.path, 'blocked');
      Directory(dirAsFile).createSync();
      final sm = SettingsManager(dirAsFile);
      expect(sm.saveSettings(), isFalse);
    });
  });

  group('mutation', () {
    test('updateCategory merges over existing category keys', () {
      final sm = SettingsManager(settingsPath);
      sm.updateCategory('video', {'fps': 24, 'recording_bitrate_kbps': 4000});

      expect(sm.getVideoFps(), 24);
      expect(sm.get('video', 'recording_bitrate_kbps'), 4000);
      // Keys not in the update survive.
      expect(sm.getVideoResolution(), (1280, 720));
    });

    test('resetToDefaults restores defaults in memory', () {
      final sm = SettingsManager(settingsPath);
      sm.set('video', 'fps', 60);
      sm.resetToDefaults();
      expect(sm.getVideoFps(), 30);
    });

    test('getAll returns a copy - mutating it does not affect settings', () {
      final sm = SettingsManager(settingsPath);
      final all = sm.getAll();
      (all['video'] as Map)['fps'] = 999;
      expect(sm.getVideoFps(), 30);
    });

    test('mutating defaults copy never leaks across instances', () {
      final sm1 = SettingsManager(settingsPath);
      sm1.set('video', 'fps', 60);
      final sm2 = SettingsManager(p.join(tempDir.path, 'other.json'));
      expect(sm2.getVideoFps(), 30);
    });
  });

  group('Config delegation', () {
    test('resolves relative storage paths against baseDir', () {
      // video_path defaults to an absolute Movies path on mobile, so pin a
      // relative value to exercise the relative-resolution branch.
      File(settingsPath).writeAsStringSync(jsonEncode({
        'storage': {'video_path': 'videos'},
      }));
      final sm = SettingsManager(settingsPath);
      final config = Config(tempDir.path, sm);

      expect(config.videoStoragePath, p.join(tempDir.path, 'videos'));
      expect(config.databasePath, p.join(tempDir.path, 'database.db'));
      expect(config.logPath, p.join(tempDir.path, 'logs'));
    });

    test('absolute storage paths pass through unchanged', () {
      final absolute = p.join(tempDir.path, 'elsewhere', 'vids');
      File(settingsPath).writeAsStringSync(jsonEncode({
        'storage': {'video_path': absolute},
      }));
      final sm = SettingsManager(settingsPath);
      final config = Config(tempDir.path, sm);

      expect(config.videoStoragePath, p.normalize(absolute));
    });

    test('reads live values - settings changes propagate without reload',
        () {
      final sm = SettingsManager(settingsPath);
      final config = Config(tempDir.path, sm);

      expect(config.fps, 30);
      sm.updateCategory('video', {'fps': 60});
      expect(config.fps, 60);
      expect(config.cameraFacing, CameraFacing.back);
      sm.set('camera', 'facing', 'front');
      expect(config.cameraFacing, CameraFacing.front);
    });
  });
}
