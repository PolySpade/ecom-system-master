/// Tests for the Android app-background path.
///
/// Android revokes camera access the moment the app loses the foreground
/// (incoming call, screen off, app switcher). The service must hand the
/// camera back deliberately, stop trying to reopen it while it is gone,
/// and restore the SAME configuration on resume.
library;

import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ecom_mobile/core/camera_service.dart';
import 'package:ecom_mobile/core/logger.dart';

/// CameraService that replaces only the camera-plugin half of init, so the
/// real configuration bookkeeping still runs and the restore path is
/// exercised for real.
class _RecordingInitCameraService extends CameraService {
  _RecordingInitCameraService(super.videoStoragePath, super.logger);

  int initCalls = 0;
  bool failInit = false;
  CameraFacing? lastFacing;
  ResolutionPreset? lastPreset;
  int? lastFps;
  int? lastBitrate;

  @override
  Future<void> openCamera() async {
    initCalls++;
    lastFacing = facing;
    lastPreset = capturePreset;
    lastFps = captureFps;
    lastBitrate = captureBitrate;
    if (failInit) {
      throw CameraException('camera_error', 'Camera unavailable');
    }
  }
}

CameraDescription _camera(String name, CameraLensDirection direction) {
  return CameraDescription(
    name: name,
    lensDirection: direction,
    sensorOrientation: 90,
  );
}

void main() {
  late Directory tempDir;
  late Logger logger;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('camera_background_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('CameraFacing', () {
    test('parses the settings value, defaulting to back', () {
      expect(CameraFacing.fromName('back'), CameraFacing.back);
      expect(CameraFacing.fromName('front'), CameraFacing.front);
      expect(CameraFacing.fromName(null), CameraFacing.back);
      // A legacy numeric camera index must NOT be reinterpreted as front.
      expect(CameraFacing.fromName('1'), CameraFacing.back);
      expect(CameraFacing.fromName('nonsense'), CameraFacing.back);
    });

    test('maps to the plugin lens direction', () {
      expect(CameraFacing.back.lensDirection, CameraLensDirection.back);
      expect(CameraFacing.front.lensDirection, CameraLensDirection.front);
    });
  });

  group('describeFacing', () {
    test('selects by lens direction, not enumeration order', () {
      final cameras = [
        _camera('0', CameraLensDirection.front),
        _camera('1', CameraLensDirection.back),
      ];
      expect(
        CameraService.describeFacing(cameras, CameraFacing.back).name,
        '1',
      );
      expect(
        CameraService.describeFacing(cameras, CameraFacing.front).name,
        '0',
      );
    });

    test('falls back to the first camera when the facing is absent', () {
      final cameras = [_camera('0', CameraLensDirection.back)];
      expect(
        CameraService.describeFacing(cameras, CameraFacing.front).name,
        '0',
        reason: 'a missing facing must never block recording',
      );
    });
  });

  group('background release/restore', () {
    test('releaseForBackground stops the monitor and reports the state',
        () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(CameraFacing.back);
      service.startHealthMonitor();
      var stateChanges = 0;
      service.onCameraStateChanged = () => stateChanges++;

      await service.releaseForBackground();

      expect(service.isBackgrounded, isTrue);
      expect(service.healthMonitorRunning, isFalse,
          reason: 'the monitor must not fight the OS for the camera');
      expect(stateChanges, 1,
          reason: 'the UI needs to swap in the unavailable placeholder');
    });

    test('releaseForBackground is idempotent across repeated lifecycle '
        'callbacks (Android sends inactive, hidden AND paused)', () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(CameraFacing.back);
      var stateChanges = 0;
      service.onCameraStateChanged = () => stateChanges++;

      await service.releaseForBackground();
      await service.releaseForBackground();
      await service.releaseForBackground();

      expect(stateChanges, 1);
    });

    test('the health monitor does not reopen the camera while backgrounded',
        () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(CameraFacing.back);
      final initCallsBefore = service.initCalls;
      service.startHealthMonitor();

      await service.releaseForBackground();
      // Well past the 2s health-check interval and the 5s reinit cooldown.
      await Future<void>.delayed(const Duration(seconds: 6));

      expect(service.initCalls, initCallsBefore,
          reason: 'reopening is impossible while the app is backgrounded');
    });

    test('restoreFromBackground re-inits with the SAME configuration and '
        'restarts the monitor', () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(
        CameraFacing.front,
        resolutionPreset: ResolutionPreset.veryHigh,
        fps: 24,
        videoBitrate: 4000000,
      );
      service.startHealthMonitor();
      await service.releaseForBackground();

      await service.restoreFromBackground();

      expect(service.isBackgrounded, isFalse);
      expect(service.initCalls, 2);
      expect(service.lastFacing, CameraFacing.front);
      expect(service.lastPreset, ResolutionPreset.veryHigh);
      expect(service.lastFps, 24);
      expect(service.lastBitrate, 4000000);
      expect(service.healthMonitorRunning, isTrue);
      service.stopHealthMonitor();
    });

    test('restoreFromBackground rethrows but leaves the monitor running so '
        'the camera still recovers on its own', () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(CameraFacing.back);
      await service.releaseForBackground();
      service.failInit = true;

      await expectLater(
        service.restoreFromBackground(),
        throwsA(isA<CameraException>()),
      );

      expect(service.isBackgrounded, isFalse);
      expect(service.healthMonitorRunning, isTrue);
      service.stopHealthMonitor();
    });

    test('restoreFromBackground without a prior release is a no-op',
        () async {
      final service = _RecordingInitCameraService(tempDir.path, logger);
      await service.init(CameraFacing.back);

      await service.restoreFromBackground();

      expect(service.initCalls, 1);
      expect(service.healthMonitorRunning, isFalse);
    });
  });
}
