/// Tests for the mobile-only Settings controls: storage location, camera
/// facing, and the Device tab (keep-awake / resume-after-interruption).
///
/// These replaced the desktop app's free-text path fields, camera-index
/// dropdown, and fourcc codec picker.
library;

import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import 'package:ecom_mobile/core/camera_service.dart';
import 'package:ecom_mobile/core/database.dart';
import 'package:ecom_mobile/core/logger.dart';
import 'package:ecom_mobile/core/settings_manager.dart';
import 'package:ecom_mobile/ui/settings_screen.dart';

class _FakeCameraService extends CameraService {
  _FakeCameraService(super.videoStoragePath, super.logger);

  int reinitCalls = 0;
  CameraFacing? lastFacing;

  @override
  Future<void> reinitialize(
    CameraFacing facing, {
    ResolutionPreset resolutionPreset = ResolutionPreset.high,
    int? fps,
    int? videoBitrate,
  }) async {
    reinitCalls++;
    lastFacing = facing;
  }
}

void main() {
  late Directory tempDir;
  late Logger logger;
  late SettingsManager settingsManager;
  late _FakeCameraService cameraService;
  late AppDatabase database;

  setUpAll(() {
    ffi.sqfliteFfiInit();
    databaseFactory = ffi.databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('settings_mobile_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
    settingsManager =
        SettingsManager(p.join(tempDir.path, 'settings.json'), logger: logger);
    cameraService = _FakeCameraService(tempDir.path, logger);
    database = await AppDatabase.open('${tempDir.path}/database.db', logger);
  });

  tearDown(() async {
    await database.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: SettingsScreen(
        settingsManager: settingsManager,
        cameraService: cameraService,
        database: database,
        resolvedVideoRoot: '${tempDir.path}/videos',
      ),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// Taps a tab and lets the TabBarView transition finish. The leading
  /// bare pump() matters: without it the tap is registered but the
  /// animation never starts, so the test keeps inspecting the old tab.
  Future<void> switchTab(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Map<String, dynamic> readSaved() {
    return jsonDecode(
      File(p.join(tempDir.path, 'settings.json')).readAsStringSync(),
    ) as Map<String, dynamic>;
  }

  Future<void> tapSaveAndDismiss(WidgetTester tester) async {
    await tester.tap(find.text('Save & Apply'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Settings Saved'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
  }

  group('desktop-only controls are gone', () {
    testWidgets('no fourcc codec picker on the Video tab', (tester) async {
      await pumpSettings(tester);
      expect(find.text('Video Codec'), findsNothing);
      expect(find.text('MP4V (Recommended)'), findsNothing);
    });

    testWidgets('no camera index dropdown or Refresh Cameras button',
        (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Camera');

      expect(find.text('Refresh Cameras'), findsNothing);
      expect(find.text('Select Camera'), findsNothing);
      expect(find.text('Back camera'), findsOneWidget);
      expect(find.text('Front camera'), findsOneWidget);
    });

    testWidgets('no free-text storage path fields', (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Storage');

      expect(find.text('Video Storage Path'), findsNothing);
      expect(find.text('Log Storage Path'), findsNothing);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('a 2K resolution option is not offered (it would resolve to '
        'the same preset as 4K)', (tester) async {
      expect(
        kResolutionPresets.map((r) => r.$1),
        isNot(contains('2560x1440 (2K)')),
      );
      await pumpSettings(tester);
      expect(find.text('2560x1440 (2K)'), findsNothing);
    });
  });

  group('storage location', () {
    test('locationFor classifies the stored path', () {
      expect(
        videoLocationFor(kPublicVideoPath),
        VideoLocation.gallery,
      );
      expect(
        videoLocationFor(kPrivateVideoPath),
        VideoLocation.appPrivate,
      );
      expect(
        videoLocationFor(''),
        VideoLocation.appPrivate,
      );
      expect(
        videoLocationFor('/sdcard/hand-edited'),
        VideoLocation.custom,
      );
    });

    testWidgets('switching to app-private storage writes the relative path',
        (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Storage');

      await tester.tap(find.text('App-private storage'));
      await tester.pump();
      await tapSaveAndDismiss(tester);

      expect(
        (readSaved()['storage'] as Map)['video_path'],
        kPrivateVideoPath,
      );
      expect(cameraService.reinitCalls, 0,
          reason: 'storage is not a capture-affecting setting');
    });

    testWidgets('the folder actually in use is shown read-only',
        (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Storage');

      expect(find.text('${tempDir.path}/videos'), findsOneWidget);
    });

    testWidgets('iPhone offers no location choice and saves the private path',
        (tester) async {
      // Reset before the body returns: the binding asserts the override is
      // cleared at the end of every test.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await pumpSettings(tester);
        await switchTab(tester, 'Storage');

        expect(find.text('Phone storage (Movies/EcomTracker)'), findsNothing);
        expect(find.text('App-private storage'), findsNothing);
        expect(find.textContaining('Files app'), findsOneWidget);

        await tapSaveAndDismiss(tester);
        expect(
          (readSaved()['storage'] as Map)['video_path'],
          kPrivateVideoPath,
        );
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('camera facing', () {
    testWidgets('switching facing persists and restarts the camera',
        (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Camera');

      await tester.tap(find.text('Front camera'));
      await tester.pump();
      await tapSaveAndDismiss(tester);

      expect((readSaved()['camera'] as Map)['facing'], 'front');
      expect((readSaved()['camera'] as Map).containsKey('index'), isFalse);
      expect(cameraService.reinitCalls, 1);
      expect(cameraService.lastFacing, CameraFacing.front);
    });
  });

  group('Device tab', () {
    testWidgets('keep-awake and resume toggles persist without a camera '
        'restart', (tester) async {
      await pumpSettings(tester);
      await switchTab(tester, 'Device');

      await tester.tap(find.text('Keep the screen awake'));
      await tester.pump();
      await tester.tap(find.text('Offer to resume after an interruption'));
      await tester.pump();
      await tapSaveAndDismiss(tester);

      final app = readSaved()['app'] as Map;
      expect(app['keep_screen_awake'], isFalse);
      expect(app['resume_after_interruption'], isFalse);
      expect(app.containsKey('flask_host'), isFalse);
      expect(cameraService.reinitCalls, 0);
    });
  });
}
