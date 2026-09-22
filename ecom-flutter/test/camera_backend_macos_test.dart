/// Tests for [MacosCameraBackend] against a fake camera_macos platform.
///
/// The macOS capture path cannot be exercised on the Linux/Windows dev
/// boxes, so the plugin boundary is faked here and every decision the
/// backend makes on its own - device selection, unmirrored capture, the
/// no-preview-texture failure, recording straight to the target path, and
/// the image-stream lifecycle - is asserted without a Mac.
///
/// The fake extends [MethodChannelCameraMacOS] rather than the bare platform
/// interface because [CameraMacOSController] casts the registered instance to
/// it for `isRecording`/`isDestroyed`.
library;

import 'dart:typed_data';

import 'package:camera/camera.dart' show ResolutionPreset;
import 'package:camera_macos/camera_macos.dart';
import 'package:camera_macos/camera_macos_method_channel.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ecom_flutter/core/camera_backend.dart';
import 'package:ecom_flutter/core/camera_backend_macos.dart';

class _FakeMacosPlatform extends MethodChannelCameraMacOS {
  _FakeMacosPlatform({this.devices = const []});

  List<CameraMacOSDevice> devices;

  // Scriptable per test by assignment, which is how each case below sets up
  // its scenario.
  int? textureId = 7;
  Size previewSize = const Size(1280, 720);
  bool initializeThrows = false;
  bool recordingStarts = true;
  String? stoppedUrl = '/tmp/whatever.mp4';

  int initializeCalls = 0;
  int destroyCalls = 0;
  int startStreamCalls = 0;
  int stopStreamCalls = 0;
  Map<String, Object?>? lastInitArgs;
  String? lastRecordUrl;
  bool? lastRecordAudio;
  void Function(CameraImageData?)? streamSink;

  @override
  Future<List<CameraMacOSDevice>> listDevices({
    CameraMacOSDeviceType? deviceType,
  }) async =>
      devices;

  @override
  Future<CameraMacOSArguments?> initialize({
    String? deviceId,
    String? audioDeviceId,
    bool enableAudio = true,
    PictureFormat pictureFormat = PictureFormat.tiff,
    VideoFormat videoFormat = VideoFormat.mp4,
    PictureResolution resolution = PictureResolution.max,
    AudioFormat audioFormat = AudioFormat.kAudioFormatAppleLossless,
    AudioQuality audioQuality = AudioQuality.max,
    FlashMode flashMode = FlashMode.off,
    CameraOrientation orientation = CameraOrientation.orientation0deg,
    bool isVideoMirrored = true,
    required CameraMacOSMode cameraMacOSMode,
  }) async {
    initializeCalls++;
    lastInitArgs = {
      'deviceId': deviceId,
      'enableAudio': enableAudio,
      'resolution': resolution,
      'videoFormat': videoFormat,
      'isVideoMirrored': isVideoMirrored,
      'mode': cameraMacOSMode,
    };
    if (initializeThrows) {
      throw CameraMacOSException(code: 'BOOM', message: 'device busy');
    }
    isDestroyed = false;
    return CameraMacOSArguments(
      textureId: textureId,
      size: previewSize,
      devices: devices,
    );
  }

  @override
  Future<bool> startVideoRecording({
    double? maxVideoDuration,
    String? url,
    bool? enableAudio,
    Function(CameraMacOSFile?, CameraMacOSException?)?
        onVideoRecordingFinished,
  }) async {
    lastRecordUrl = url;
    lastRecordAudio = enableAudio;
    isRecording = recordingStarts;
    return recordingStarts;
  }

  @override
  Future<CameraMacOSFile?> stopVideoRecording() async {
    isRecording = false;
    return CameraMacOSFile(url: stoppedUrl);
  }

  @override
  Future<void> startImageStream(
    void Function(CameraImageData?) onAvailable, {
    void Function(dynamic)? onError,
  }) async {
    startStreamCalls++;
    streamSink = onAvailable;
  }

  @override
  Future<void> stopImageStream() async {
    stopStreamCalls++;
    streamSink = null;
  }

  @override
  Future<bool?> destroy() async {
    destroyCalls++;
    isDestroyed = true;
    isRecording = false;
    return true;
  }

  /// Pushes one BGRA frame down the image stream, as AVFoundation would.
  void emitFrame({
    int width = 4,
    int height = 2,
    int? bytesPerRow,
    int fill = 0x20,
  }) {
    final stride = bytesPerRow ?? width * 4;
    streamSink?.call(CameraImageData(
      width: width,
      height: height,
      bytesPerRow: stride,
      bytes: Uint8List(stride * height)..fillRange(0, stride * height, fill),
    ));
  }
}

CameraMacOSDevice device(String id, {String? name}) =>
    CameraMacOSDevice(deviceId: id, localizedName: name);

void main() {
  late _FakeMacosPlatform fake;
  late MacosCameraBackend backend;

  setUp(() {
    fake = _FakeMacosPlatform(devices: [
      device('cam-a', name: 'Built-in Camera'),
      device('cam-b', name: 'Logitech C920'),
    ]);
    // CameraMacOSController talks to the registered singleton, so the fake
    // has to be installed globally, not just injected.
    CameraMacOSPlatform.instance = fake;
    backend = MacosCameraBackend(platform: fake);
  });

  tearDown(() async {
    // Release the backend so its image-stream idle timer cannot fire during
    // a LATER test and call stopImageStream on that test's fake.
    await backend.dispose();
    CameraMacOSPlatform.instance = MethodChannelCameraMacOS();
  });

  group('device enumeration', () {
    test('maps devices to CameraDescriptions with the deviceId appended',
        () async {
      final cameras = await backend.listCameras();

      expect(cameras.map((c) => c.name), [
        'Built-in Camera <cam-a>',
        'Logitech C920 <cam-b>',
      ]);
    });

    test('falls back to the deviceId when macOS reports no name', () {
      expect(
        cameraDescriptionForMacosDevice(device('cam-x')).name,
        'cam-x <cam-x>',
      );
      expect(
        cameraDescriptionForMacosDevice(
          CameraMacOSDevice(deviceId: 'cam-y', localizedName: ''),
        ).name,
        'cam-y <cam-y>',
      );
    });

    test('the name is trimmable at " <" for the Settings dropdown', () {
      // Mirrors SettingsScreen._cameraDisplayName.
      final name = cameraDescriptionForMacosDevice(
        device('0x1400000046d085b', name: 'Logitech C920'),
      ).name;

      expect(name.substring(0, name.indexOf(' <')), 'Logitech C920');
    });
  });

  group('init', () {
    test('opens the requested index with video, muted and unmirrored',
        () async {
      await backend.init(1, const CameraCaptureConfig());

      expect(fake.lastInitArgs!['deviceId'], 'cam-b');
      expect(fake.lastInitArgs!['mode'], CameraMacOSMode.video);
      expect(fake.lastInitArgs!['enableAudio'], false);
      expect(fake.lastInitArgs!['videoFormat'], VideoFormat.mp4);
      // The preview is mirrored for display and the file by ffmpeg hflip;
      // mirroring at capture too would double it.
      expect(fake.lastInitArgs!['isVideoMirrored'], false);
      expect(backend.isInitialized, isTrue);
      expect(backend.cameraName, 'Logitech C920 <cam-b>');
      expect(backend.canGrabFrames, isTrue);
      expect(backend.aspectRatio, 1280 / 720);
    });

    test('maps the resolution preset onto the camera_macos ladder', () async {
      await backend.init(
        0,
        const CameraCaptureConfig(resolutionPreset: ResolutionPreset.veryHigh),
      );

      expect(fake.lastInitArgs!['resolution'], PictureResolution.veryHigh);
    });

    test('falls back to index 0 when the index is out of range', () async {
      await backend.init(9, const CameraCaptureConfig());

      expect(fake.lastInitArgs!['deviceId'], 'cam-a');
    });

    test('throws when no camera is attached', () async {
      fake.devices = const [];

      await expectLater(
        backend.init(0, const CameraCaptureConfig()),
        throwsA(isA<StateError>()),
      );
      expect(fake.initializeCalls, 0);
      expect(backend.isInitialized, isFalse);
    });

    test('releases the device when initialize throws, then rethrows',
        () async {
      fake.initializeThrows = true;

      await expectLater(
        backend.init(0, const CameraCaptureConfig()),
        throwsA(isA<CameraMacOSException>()),
      );
      // A half-open session would keep the camera claimed and break every
      // later reinit attempt.
      expect(fake.destroyCalls, 1);
      expect(backend.isInitialized, isFalse);
    });

    test('treats a missing preview texture as a failed init', () async {
      fake.textureId = null;

      await expectLater(
        backend.init(0, const CameraCaptureConfig()),
        throwsA(isA<StateError>()),
      );
      expect(fake.destroyCalls, 1);
      expect(backend.buildPreview(), isA<SizedBox>());
    });

    test('an uninitialized backend has no error state (CAM-04)', () {
      expect(backend.isInitialized, isFalse);
      expect(backend.hasError, isFalse);
      expect(backend.aspectRatio, isNull);
    });

    test('a destroyed session reads as an error so CAM-04 reinits', () async {
      await backend.init(0, const CameraCaptureConfig());
      expect(backend.hasError, isFalse);

      // The device was unplugged: camera_macos tears the session down.
      fake.isDestroyed = true;

      expect(backend.hasError, isTrue);
      expect(backend.isInitialized, isFalse);
    });
  });

  group('preview', () {
    test('renders the plugin texture once initialized', () async {
      expect(backend.buildPreview(), isA<SizedBox>());

      await backend.init(0, const CameraCaptureConfig());

      final preview = backend.buildPreview();
      expect(preview, isA<Texture>());
      expect((preview as Texture).textureId, 7);
    });
  });

  group('recording', () {
    test('writes straight to the requested path, without audio', () async {
      await backend.init(0, const CameraCaptureConfig());

      await backend.startRecording('/videos/2026-09-22/Normal/clip.mp4');

      expect(fake.lastRecordUrl, '/videos/2026-09-22/Normal/clip.mp4');
      expect(fake.lastRecordAudio, false);
      expect(backend.isRecordingVideo, isTrue);
    });

    test('reports the written path back so no file move happens', () async {
      await backend.init(0, const CameraCaptureConfig());
      fake.stoppedUrl = '/videos/2026-09-22/Normal/clip.mp4';

      await backend.startRecording('/videos/2026-09-22/Normal/clip.mp4');
      final written = await backend.stopRecording();

      expect(written, '/videos/2026-09-22/Normal/clip.mp4');
      expect(backend.isRecordingVideo, isFalse);
    });

    test('throws when the plugin refuses to start', () async {
      await backend.init(0, const CameraCaptureConfig());
      fake.recordingStarts = false;

      await expectLater(
        backend.startRecording('/videos/clip.mp4'),
        throwsA(isA<StateError>()),
      );
    });

    test('throws when asked to record before init', () async {
      await expectLater(
        backend.startRecording('/videos/clip.mp4'),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('frame grabbing', () {
    test('returns null before init without starting a stream', () async {
      expect(await backend.grabFrame(), isNull);
      expect(fake.startStreamCalls, 0);
    });

    test('starts the stream once and serves the latest frame', () async {
      await backend.init(0, const CameraCaptureConfig());

      // First call starts the stream; no frame has arrived yet.
      expect(await backend.grabFrame(), isNull);
      expect(fake.startStreamCalls, 1);

      fake.emitFrame(width: 4, height: 2, fill: 0x11);
      final first = await backend.grabFrame();
      expect(first, isNotNull);
      expect(first!.width, 4);
      expect(first.height, 2);
      expect(first.bytes.length, 4 * 2 * 4);
      expect(first.bytes.first, 0x11);

      // Still one stream, and the newest frame wins.
      fake.emitFrame(width: 4, height: 2, fill: 0x22);
      final second = await backend.grabFrame();
      expect(second!.bytes.first, 0x22);
      expect(fake.startStreamCalls, 1);
    });

    test('repacks row-padded frames for the decoder', () async {
      await backend.init(0, const CameraCaptureConfig());
      await backend.grabFrame();

      // 4px wide needs 16 bytes/row; AVFoundation hands over 64.
      fake.emitFrame(width: 4, height: 2, bytesPerRow: 64);
      final frame = await backend.grabFrame();

      expect(frame, isNotNull);
      expect(frame!.bytes.length, 4 * 2 * 4,
          reason: 'barcode_decoder assumes tightly-packed BGRA');
    });

    test('drops frames whose buffer does not match the dimensions', () async {
      await backend.init(0, const CameraCaptureConfig());
      await backend.grabFrame();

      fake.streamSink!(CameraImageData(
        width: 100,
        height: 100,
        bytesPerRow: 400,
        bytes: Uint8List(16), // far too short
      ));

      expect(await backend.grabFrame(), isNull);
    });

    test('tears the stream down once nothing is grabbing any more', () async {
      await backend.init(0, const CameraCaptureConfig());
      await backend.grabFrame();
      fake.emitFrame();
      expect(await backend.grabFrame(), isNotNull);

      // The scanner polls every 250ms; a disarmed scanner stops asking and
      // the bandwidth-heavy stream must not stay open.
      await Future<void>.delayed(const Duration(milliseconds: 2400));

      expect(fake.stopStreamCalls, 1);
      // ...and a later grab restarts it.
      expect(await backend.grabFrame(), isNull);
      expect(fake.startStreamCalls, 2);
    });

    test('dispose stops the stream and destroys the session', () async {
      await backend.init(0, const CameraCaptureConfig());
      await backend.grabFrame();

      await backend.dispose();

      expect(fake.stopStreamCalls, 1);
      expect(fake.destroyCalls, 1);
      expect(backend.isInitialized, isFalse);
      expect(backend.cameraName, isNull);
      expect(backend.buildPreview(), isA<SizedBox>());
    });
  });
}
