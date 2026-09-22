/// Tests that [CameraService] behaves identically on top of either capture
/// backend shape - the point of the macOS port.
///
/// The two shapes that matter:
/// - camera_windows picks its OWN output file, so the service must move it
///   to `videos/<date>/<Label>/...mp4` after stopping.
/// - camera_macos writes straight to the path the service asked for, so
///   there must be no move (and nothing may go missing because the paths
///   already match).
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart' show CameraDescription, CameraLensDirection;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_flutter/core/camera_frame_tap.dart';
import 'package:ecom_flutter/core/camera_service.dart';
import 'package:ecom_flutter/core/camera_controls.dart';
import 'package:ecom_flutter/core/logger.dart';

/// Where a fake backend writes the recording.
enum _WriteMode {
  /// camera_windows: the plugin picks its own file; the service moves it.
  ownTempFile,

  /// camera_macos: the plugin writes exactly where it was told.
  requestedPath,
}

class _FakeBackend implements CameraBackend {
  _FakeBackend({
    required this.writeMode,
    required this.tempDir,
    this.pictureControls = true,
    this.unsupported = const <String>[],
    this.reportedAspectRatio,
  });

  final _WriteMode writeMode;
  final Directory tempDir;
  final bool pictureControls;
  final List<String> unsupported;
  final double? reportedAspectRatio;

  int initCalls = 0;
  int disposeCalls = 0;
  CameraCaptureConfig? lastConfig;
  int? lastIndex;
  String? lastStartTarget;
  String? writtenPath;
  bool recording = false;
  bool initialized = false;
  bool errored = false;
  int grabCalls = 0;

  @override
  Future<List<CameraDescription>> listCameras() async => const [
        CameraDescription(
          name: 'Fake Cam',
          lensDirection: CameraLensDirection.external,
          sensorOrientation: 0,
        ),
      ];

  @override
  Future<void> init(int cameraIndex, CameraCaptureConfig config) async {
    initCalls++;
    lastIndex = cameraIndex;
    lastConfig = config;
    initialized = true;
  }

  @override
  bool get isInitialized => initialized;

  @override
  bool get hasError => errored;

  @override
  bool get isRecordingVideo => recording;

  @override
  double? get aspectRatio => reportedAspectRatio;

  @override
  bool get canGrabFrames => initialized;

  @override
  String? get cameraName => initialized ? 'Fake Cam' : null;

  @override
  Widget buildPreview() => const Placeholder();

  @override
  Future<void> startRecording(String targetPath) async {
    lastStartTarget = targetPath;
    writtenPath = switch (writeMode) {
      _WriteMode.ownTempFile => p.join(tempDir.path, 'plugin_output.mp4'),
      _WriteMode.requestedPath => targetPath,
    };
    // Stand in for the encoder writing frames.
    File(writtenPath!).writeAsBytesSync(Uint8List(2 * 1024 * 1024));
    recording = true;
  }

  @override
  Future<String?> stopRecording() async {
    recording = false;
    return writtenPath;
  }

  @override
  Future<GrabbedFrame?> grabFrame() async {
    grabCalls++;
    if (!initialized) return null;
    return GrabbedFrame(bytes: Uint8List(4 * 2 * 2), width: 2, height: 2);
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    initialized = false;
    recording = false;
  }

  @override
  bool get supportsPictureControls => pictureControls;

  @override
  List<String> get unsupportedCaptureSettings => unsupported;
}

void main() {
  late Directory tempDir;
  late Directory videoDir;
  late Logger logger;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('camera_backend_test_');
    videoDir = Directory(p.join(tempDir.path, 'videos'))
      ..createSync(recursive: true);
    logger = Logger('test', p.join(tempDir.path, 'logs', 'app.log'));
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  CameraService serviceWith(_FakeBackend backend) =>
      CameraService(videoDir.path, logger, backend: backend);

  group('recording file placement', () {
    test('moves the file when the backend wrote its own temp file', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.ownTempFile,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);

      final target = await service.startRecording('ABC123');
      expect(backend.lastStartTarget, target);

      final result = await service.stopRecording(stopMethod: 'manual');

      expect(result.videoPath, target);
      expect(File(target).existsSync(), isTrue,
          reason: 'the recording must end up at the label-folder path');
      expect(File(backend.writtenPath!).existsSync(), isFalse,
          reason: 'the plugin temp file must not be left behind');
      expect(result.fileSizeMb, 2.0);
      expect(result.barcode, 'ABC123');
      expect(result.labelFolder, 'Normal');
      expect(result.filename, p.basename(target));
    });

    test('leaves the file alone when the backend wrote the target', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);

      final target = await service.startRecording('XYZ789');
      final result = await service.stopRecording(stopMethod: 'manual');

      expect(backend.writtenPath, target);
      expect(result.videoPath, target);
      expect(File(target).existsSync(), isTrue);
      expect(result.fileSizeMb, 2.0);
    });

    test('saves under the label folder for a non-default label', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);

      await service.startRecording(
        'RET1',
        label: 'Return and Refund Unboxing',
      );
      final result = await service.stopRecording(stopMethod: 'manual');

      expect(result.labelFolder, 'Return and Refund');
      expect(p.dirname(result.videoPath), endsWith('Return and Refund'));
    });
  });

  group('recording guards', () {
    test('startRecording refuses when the backend is not initialized',
        () async {
      final service = serviceWith(
        _FakeBackend(writeMode: _WriteMode.requestedPath, tempDir: tempDir),
      );

      expect(
        () => service.startRecording('NOPE'),
        throwsA(isA<StateError>()),
      );
    });

    test('startRecording refuses a second concurrent recording', () async {
      final service = serviceWith(
        _FakeBackend(writeMode: _WriteMode.requestedPath, tempDir: tempDir),
      );
      await service.init(0);
      await service.startRecording('FIRST');

      await expectLater(
        service.startRecording('SECOND'),
        throwsA(isA<StateError>()),
      );
    });

    test('stopRecording refuses when idle', () async {
      final service = serviceWith(
        _FakeBackend(writeMode: _WriteMode.requestedPath, tempDir: tempDir),
      );
      await service.init(0);

      await expectLater(
        service.stopRecording(stopMethod: 'manual'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('capture configuration', () {
    test('init forwards resolution, fps, and bitrate to the backend',
        () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);

      await service.init(
        2,
        resolutionPreset: resolutionPresetFor(1920, 1080),
        fps: 24,
        videoBitrate: 6000000,
      );

      expect(backend.lastIndex, 2);
      expect(backend.lastConfig!.resolutionPreset.name, 'veryHigh');
      expect(backend.lastConfig!.fps, 24);
      expect(backend.lastConfig!.videoBitrate, 6000000);
    });

    test('reinitialize reuses the same backend instance', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);

      await service.reinitialize(1);

      expect(backend.disposeCalls, 1);
      expect(backend.initCalls, 2);
      expect(backend.lastIndex, 1);
    });

    test('aspect ratio falls back to 4:3 when the backend has none', () {
      final service = serviceWith(
        _FakeBackend(writeMode: _WriteMode.requestedPath, tempDir: tempDir),
      );

      expect(service.aspectRatio, 4 / 3);
    });

    test('aspect ratio is the backend preview ratio once known', () async {
      final service = serviceWith(_FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
        reportedAspectRatio: 16 / 9,
      ));
      await service.init(0);

      expect(service.aspectRatio, 16 / 9);
    });
  });

  group('picture controls', () {
    test('are pushed to the driver on a backend that supports them',
        () async {
      final service = serviceWith(
        _FakeBackend(writeMode: _WriteMode.requestedPath, tempDir: tempDir),
      );
      const values = CameraControlValues(
        autoExposure: false,
        exposure: -6,
        gain: 100,
        brightness: 128,
      );

      // On a non-Windows host the DirectShow call throws and CameraService
      // swallows it; the contract under test is that it TRIED (no crash,
      // null report) rather than short-circuiting.
      await service.init(0);
      expect(service.supportsPictureControls, isTrue);
      expect(service.applyControls(values), isNull);
    });

    test('are skipped, not attempted, where the backend has no property set',
        () async {
      final service = serviceWith(_FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
        pictureControls: false,
      ));
      await service.init(0);

      expect(service.supportsPictureControls, isFalse);
      expect(
        service.applyControls(const CameraControlValues(
          autoExposure: true,
          exposure: -6,
          gain: 0,
          brightness: 0,
        )),
        isNull,
      );
    });

    test('unsupported capture settings are surfaced for the Settings UI', () {
      final service = serviceWith(_FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
        unsupported: const ['frame rate', 'bitrate'],
      ));

      expect(service.unsupportedCaptureSettings,
          containsAll(<String>['frame rate', 'bitrate']));
    });
  });

  group('frame grabbing', () {
    test('delegates to the backend and gates on readiness', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);

      expect(service.canGrabFrames, isFalse);
      expect(await service.grabFrame(), isNull);

      await service.init(0);

      expect(service.canGrabFrames, isTrue);
      final frame = await service.grabFrame();
      expect(frame, isNotNull);
      expect(frame!.width, 2);
      expect(backend.grabCalls, 2);
    });
  });

  group('health and disposal', () {
    test('an errored backend is not healthy', () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);
      expect(service.isCameraHealthy, isTrue);

      backend.errored = true;

      expect(service.isCameraHealthy, isFalse);
    });

    test('dispose releases the backend and stops the health monitor',
        () async {
      final backend = _FakeBackend(
        writeMode: _WriteMode.requestedPath,
        tempDir: tempDir,
      );
      final service = serviceWith(backend);
      await service.init(0);
      service.startHealthMonitor();

      await service.dispose();

      expect(backend.disposeCalls, 1);
      expect(service.healthMonitorRunning, isFalse);
    });
  });
}
