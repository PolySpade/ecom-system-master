/// On-device verification of the preview frame grab that feeds the camera
/// barcode scan: grabs real frames both idle and DURING an active recording
/// (the full-parity requirement of the camera-scan design), and runs one
/// frame through the zxing decode pipeline to prove the BGRA plumbing
/// end-to-end (no barcode in view -> null, no crash).
///
/// Goes through [CameraService.grabFrame] rather than a plugin channel
/// directly, so the same test covers whichever backend the host platform
/// uses: the vendored camera_windows ECOM PATCH(frame-tap) on Windows, and
/// camera_macos' image stream on macOS.
///
/// Run with a camera attached:
///   flutter test integration_test/camera_frame_tap_test.dart -d windows
///   flutter test integration_test/camera_frame_tap_test.dart -d macos
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:ecom_flutter/core/barcode_decoder.dart';
import 'package:ecom_flutter/core/camera_frame_tap.dart';
import 'package:ecom_flutter/core/camera_service.dart';
import 'package:ecom_flutter/core/logger.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late Logger logger;
  late CameraService service;

  /// Polls [CameraService.grabFrame] until a frame arrives or [timeout]
  /// elapses. Both backends legitimately return null for the first few
  /// attempts - Windows before the preview has pumped a frame, macOS until
  /// the image stream it starts on the first call delivers one.
  Future<GrabbedFrame?> grabWithin([
    Duration timeout = const Duration(seconds: 5),
  ]) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final frame = await service.grabFrame();
      if (frame != null) return frame;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return null;
  }

  setUpAll(() async {
    tempDir = Directory.systemTemp.createTempSync('frame_tap_hw_test_');
    logger = Logger('hw_test', '${tempDir.path}/logs/app.log');
    service = CameraService(tempDir.path, logger);
    await service.init(0);
    // Let the preview pump a few frames before grabbing.
    await Future<void>.delayed(const Duration(seconds: 2));
  });

  tearDownAll(() async {
    await service.dispose();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('grabs a preview frame while idle', () async {
    expect(service.canGrabFrames, isTrue,
        reason: 'camera failed to initialize');

    final frame = await grabWithin();
    expect(frame, isNotNull, reason: 'no preview frame was served');
    expect(frame!.width, greaterThan(0));
    expect(frame.height, greaterThan(0));
    // Tightly-packed BGRA is what barcode_decoder.dart assumes.
    expect(frame.bytes.length, frame.width * frame.height * 4);
    // ignore: avoid_print
    print('idle frame: ${frame.width}x${frame.height}');
  });

  test('grabs a preview frame DURING recording (full parity)', () async {
    await service.startRecording('PARITY', label: 'Normal (Standard)');
    await Future<void>.delayed(const Duration(seconds: 1));

    final frame = await grabWithin();

    expect(frame, isNotNull,
        reason: 'frames must keep being served mid-recording');
    expect(frame!.width, greaterThan(0));
    // ignore: avoid_print
    print('mid-recording frame: ${frame.width}x${frame.height}');

    final stop = await service.stopRecording(stopMethod: 'manual');
    expect(File(stop.videoPath).existsSync(), isTrue);
  });

  test('a grabbed frame runs through the zxing decode pipeline', () async {
    final frame = await grabWithin();
    expect(frame, isNotNull);

    // No barcode is expected in view; the point is that a REAL camera
    // frame flows through BGRA->luminance->zxing without throwing. If a
    // barcode happens to be in view, decoding it is also a pass.
    final decoded = await decodeGrabbedFrame(frame!);
    // ignore: avoid_print
    print('decode result on live frame: ${decoded ?? '(none, as expected)'}');
  });
}
