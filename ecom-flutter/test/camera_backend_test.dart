/// Tests for the capture-backend seam: resolution mapping onto each
/// plugin's preset ladder, the macOS BGRA row repack, and backend selection.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart' show ResolutionPreset;
import 'package:camera_macos/camera_macos.dart' show PictureResolution;
import 'package:flutter_test/flutter_test.dart';

import 'package:ecom_flutter/core/camera_backend.dart';
import 'package:ecom_flutter/core/camera_backend_macos.dart';
import 'package:ecom_flutter/core/camera_backend_plugin.dart';

void main() {
  group('resolutionPresetFor', () {
    test('maps configured heights onto the covering preset', () {
      expect(resolutionPresetFor(640, 480), ResolutionPreset.medium);
      expect(resolutionPresetFor(1280, 720), ResolutionPreset.high);
      expect(resolutionPresetFor(1920, 1080), ResolutionPreset.veryHigh);
      expect(resolutionPresetFor(2560, 1440), ResolutionPreset.ultraHigh);
      expect(resolutionPresetFor(3840, 2160), ResolutionPreset.ultraHigh);
    });
  });

  group('macosResolutionFor', () {
    test('maps by pixel height, not by matching enum name', () {
      // The trap: camera_macos' `medium` is 960x540, so 480p must land on
      // `low` (640x480) instead of the same-named rung.
      expect(macosResolutionFor(ResolutionPreset.medium),
          PictureResolution.low);
      expect(macosResolutionFor(ResolutionPreset.low), PictureResolution.low);
      expect(macosResolutionFor(ResolutionPreset.high),
          PictureResolution.high); // 720p
      expect(macosResolutionFor(ResolutionPreset.veryHigh),
          PictureResolution.veryHigh); // 1080p
      expect(macosResolutionFor(ResolutionPreset.ultraHigh),
          PictureResolution.ultraHigh); // 2160p
      expect(macosResolutionFor(ResolutionPreset.max), PictureResolution.max);
    });

    test('every preset maps to something (no missing rung)', () {
      for (final preset in ResolutionPreset.values) {
        expect(() => macosResolutionFor(preset), returnsNormally);
      }
    });
  });

  group('packBgraRows', () {
    /// A width x height BGRA image with row stride [bytesPerRow], where each
    /// pixel's blue channel encodes its row and green its column, and the
    /// padding bytes are 0xFF so leaked padding is obvious.
    Uint8List makeImage(int width, int height, int bytesPerRow) {
      final bytes = Uint8List(bytesPerRow * height)..fillRange(0, bytesPerRow * height, 0xFF);
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          final o = y * bytesPerRow + x * 4;
          bytes[o] = y; // B
          bytes[o + 1] = x; // G
          bytes[o + 2] = 0; // R
          bytes[o + 3] = 0; // A
        }
      }
      return bytes;
    }

    test('returns the same buffer when rows are already tight', () {
      final bytes = makeImage(4, 3, 16);
      expect(packBgraRows(bytes, 4, 3, 16), same(bytes));
    });

    test('strips row padding so the result is width * height * 4', () {
      // AVFoundation commonly pads rows out to a 64-byte multiple.
      final padded = makeImage(5, 4, 64);

      final packed = packBgraRows(padded, 5, 4, 64);

      expect(packed, isNotNull);
      expect(packed!.length, 5 * 4 * 4);
      for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 5; x++) {
          final o = (y * 5 + x) * 4;
          expect(packed[o], y, reason: 'blue channel at ($x,$y)');
          expect(packed[o + 1], x, reason: 'green channel at ($x,$y)');
        }
      }
      // No 0xFF padding survived into the packed buffer.
      expect(packed.contains(0xFF), isFalse);
    });

    test('rejects buffers that cannot hold the claimed image', () {
      expect(packBgraRows(Uint8List(10), 5, 4, 64), isNull);
      expect(packBgraRows(Uint8List(64 * 4), 5, 4, 8), isNull,
          reason: 'stride narrower than one row of pixels');
    });

    test('rejects nonsense dimensions', () {
      expect(packBgraRows(Uint8List(64), 0, 4, 16), isNull);
      expect(packBgraRows(Uint8List(64), 4, 0, 16), isNull);
      expect(packBgraRows(Uint8List(64), -4, 4, 16), isNull);
    });
  });

  group('createCameraBackend', () {
    tearDown(() => debugCameraBackendFactory = null);

    test('picks the platform backend', () {
      final backend = createCameraBackend();
      if (Platform.isMacOS) {
        expect(backend, isA<MacosCameraBackend>());
      } else {
        expect(backend, isA<PluginCameraBackend>());
      }
    });

    test('honors the test factory override', () {
      final fake = _StubBackend();
      debugCameraBackendFactory = () => fake;

      expect(createCameraBackend(), same(fake));
    });
  });

  group('backend capability reporting', () {
    test('the package:camera backend applies every capture setting', () {
      final backend = PluginCameraBackend();

      expect(backend.supportsPictureControls, isTrue);
      expect(backend.unsupportedCaptureSettings, isEmpty);
    });

    test('the macOS backend declares what it cannot apply', () {
      final backend = MacosCameraBackend();

      // Drives the Settings screen's "saved for parity" notes; the strings
      // must match what _buildUnsupportedNote looks up.
      expect(backend.supportsPictureControls, isFalse);
      expect(backend.unsupportedCaptureSettings,
          containsAll(<String>['frame rate', 'bitrate']));
    });

    test('an uninitialized backend reports no camera state', () {
      for (final backend in <CameraBackend>[
        PluginCameraBackend(),
        MacosCameraBackend(),
      ]) {
        expect(backend.isInitialized, isFalse);
        expect(backend.hasError, isFalse,
            reason: 'never-initialized is not an error state (CAM-04 would '
                'otherwise spin on reinit before the first init)');
        expect(backend.isRecordingVideo, isFalse);
        expect(backend.aspectRatio, isNull);
        expect(backend.canGrabFrames, isFalse);
        expect(backend.cameraName, isNull);
      }
    });
  });
}

/// Minimal backend used only to prove the factory override is honored.
class _StubBackend implements CameraBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('stub');
}
