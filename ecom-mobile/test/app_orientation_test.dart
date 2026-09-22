/// Tests for the portrait/landscape station orientation.
///
/// The choice has to be applied consistently in three places - the
/// activity's requested orientation, the camera's capture orientation, and
/// the preview's aspect-ratio math. If they disagree the feed comes out
/// stretched or the saved file comes out rotated, so each is asserted here.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_mobile/core/app_orientation.dart';
import 'package:ecom_mobile/core/config.dart';
import 'package:ecom_mobile/core/settings_manager.dart';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('orientation_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('parsing', () {
    test('defaults to portrait - the app was portrait-only before this', () {
      expect(AppOrientation.fromName(null), AppOrientation.portrait);
      expect(AppOrientation.fromName('portrait'), AppOrientation.portrait);
      expect(AppOrientation.fromName('nonsense'), AppOrientation.portrait);
      expect(AppOrientation.fromName(''), AppOrientation.portrait);
    });

    test('recognises landscape', () {
      expect(AppOrientation.fromName('landscape'), AppOrientation.landscape);
    });

    test('name round-trips through settings.json', () {
      final path = p.join(tempDir.path, 'settings.json');
      for (final o in AppOrientation.values) {
        final sm = SettingsManager(path);
        sm.updateCategory('app', {'orientation': o.name});
        expect(sm.saveSettings(), isTrue);
        expect(
          AppOrientation.fromName(SettingsManager(path).getAppOrientation()),
          o,
        );
      }
    });
  });

  group('the three places must agree', () {
    test('portrait locks the activity to the portrait axis only', () {
      expect(AppOrientation.portrait.preferredOrientations, [
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);
    });

    test('landscape locks the activity to the landscape axis only', () {
      expect(AppOrientation.landscape.preferredOrientations, [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    });

    test('neither orientation allows free rotation - a mid-scan flip would '
        'break the layout and the preview math', () {
      for (final o in AppOrientation.values) {
        expect(o.preferredOrientations, hasLength(2));
        // Both entries are the same axis.
        final hasPortrait = o.preferredOrientations.any((d) =>
            d == DeviceOrientation.portraitUp ||
            d == DeviceOrientation.portraitDown);
        final hasLandscape = o.preferredOrientations.any((d) =>
            d == DeviceOrientation.landscapeLeft ||
            d == DeviceOrientation.landscapeRight);
        expect(hasPortrait && hasLandscape, isFalse);
      }
    });

    test('capture orientation matches the activity axis, so saved files are '
        'not rotated', () {
      expect(
        AppOrientation.portrait.captureOrientation,
        DeviceOrientation.portraitUp,
      );
      expect(
        AppOrientation.landscape.captureOrientation,
        DeviceOrientation.landscapeLeft,
      );
      for (final o in AppOrientation.values) {
        expect(o.preferredOrientations, contains(o.captureOrientation));
      }
    });

    test('only portrait inverts the preview aspect ratio', () {
      // The plugin reports the sensor's native landscape frame either way.
      expect(AppOrientation.portrait.invertsPreviewAspectRatio, isTrue);
      expect(AppOrientation.landscape.invertsPreviewAspectRatio, isFalse);
    });
  });

  group('Config', () {
    test('defaults to portrait', () {
      expect(Config.loadFrom(tempDir.path).appOrientation,
          AppOrientation.portrait);
    });

    test('reads landscape from settings.json', () {
      File(p.join(tempDir.path, 'settings.json')).writeAsStringSync(
        jsonEncode({'app': {'orientation': 'landscape'}}),
      );
      expect(Config.loadFrom(tempDir.path).appOrientation,
          AppOrientation.landscape);
    });

    test('reads live - a Settings save propagates without a restart', () {
      final config = Config.loadFrom(tempDir.path);
      expect(config.appOrientation, AppOrientation.portrait);
      config.settingsManager.updateCategory('app', {'orientation': 'landscape'});
      expect(config.appOrientation, AppOrientation.landscape);
    });

    test('a desktop settings.json does not accidentally select landscape',
        () {
      File(p.join(tempDir.path, 'settings.json')).writeAsStringSync(
        jsonEncode({'app': {'flask_host': '0.0.0.0', 'flask_port': 5000}}),
      );
      expect(Config.loadFrom(tempDir.path).appOrientation,
          AppOrientation.portrait);
    });
  });
}
