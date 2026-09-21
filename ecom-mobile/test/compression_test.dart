/// Tests for optional video compression.
///
/// Covers the pieces that decide whether a recording survives: the quality
/// preset mapping, the single-encode interaction between watermarking and
/// compression, and the truncation guard that stops a half-finished encode
/// replacing a good video.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:ecom_mobile/core/logger.dart';
import 'package:ecom_mobile/core/settings_manager.dart';
import 'package:ecom_mobile/core/video_processing_service.dart';

Future<double?> _sameDuration(String path) async => 100.0;

void main() {
  late Directory tempDir;
  late Logger logger;
  late File video;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('compression_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
    video = File(p.join(tempDir.path, 'clip.mp4'))
      ..writeAsStringSync('ORIGINAL-VIDEO-BYTES');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// An FFmpeg stub that "encodes" by writing [output] to the target path.
  FfmpegRunner encoderWriting(String output, {int exitCode = 0}) {
    return (args) async {
      if (exitCode == 0) File(args.last).writeAsStringSync(output);
      return FfmpegRunResult(exitCode);
    };
  }

  group('CompressionQuality', () {
    test('presets carry the CRF values the design specifies', () {
      expect(CompressionQuality.high.crf, 23);
      expect(CompressionQuality.balanced.crf, 28);
      expect(CompressionQuality.small.crf, 32);
    });

    test('forCrf round-trips every preset', () {
      for (final q in CompressionQuality.values) {
        expect(CompressionQuality.forCrf(q.crf), q);
      }
    });

    test('a hand-edited CRF snaps to the nearest preset', () {
      expect(CompressionQuality.forCrf(24), CompressionQuality.high);
      expect(CompressionQuality.forCrf(27), CompressionQuality.balanced);
      expect(CompressionQuality.forCrf(99), CompressionQuality.small);
    });
  });

  group('settings', () {
    test('compression is OFF by default - the feature is opt-in', () {
      final sm = SettingsManager(p.join(tempDir.path, 'settings.json'));
      expect(sm.getCompressionEnabled(), isFalse);
      expect(sm.getCompressionCrf(), CompressionQuality.balanced.crf);
    });

    test('enabled/crf survive a save-reload round trip', () {
      final path = p.join(tempDir.path, 'settings.json');
      final sm = SettingsManager(path);
      sm.updateCategory('compression', {'enabled': true, 'crf': 32});
      expect(sm.saveSettings(), isTrue);

      final reloaded = SettingsManager(path);
      expect(reloaded.getCompressionEnabled(), isTrue);
      expect(reloaded.getCompressionCrf(), 32);
    });

    test('desktop-only compression keys are still pruned, but enabled/crf '
        'are NOT', () {
      final settings = <String, dynamic>{
        'compression': {
          'enabled': true,
          'crf': 23,
          'codec': 'h265',
          'preset': 'medium',
          'delete_original': true,
          'priority': 'below_normal',
        },
      };
      SettingsManager.pruneLegacyDesktopKeys(settings);

      final compression = settings['compression'] as Map;
      expect(compression['enabled'], isTrue);
      expect(compression['crf'], 23);
      expect(compression.containsKey('codec'), isFalse);
      expect(compression.containsKey('preset'), isFalse);
      expect(compression.containsKey('delete_original'), isFalse);
      expect(compression.containsKey('priority'), isFalse);
    });
  });

  group('post-save pass uses ONE encode', () {
    /// Captures the args of every FFmpeg invocation.
    late List<List<String>> calls;
    late VideoProcessingService service;

    setUp(() {
      calls = [];
      service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        findFont: () => '/fonts/Roboto-Regular.ttf',
        runFfmpeg: (args) async {
          calls.add(args);
          File(args.last).writeAsStringSync('ENCODED');
          return const FfmpegRunResult(0);
        },
      );
    });

    PostSaveJob job({required bool watermark, required int crf}) => PostSaveJob(
          videoPath: video.path,
          barcode: 'ABC123',
          label: 'Normal (Standard)',
          recordingStart: DateTime(2026, 9, 21, 16),
          watermark: watermark,
          crf: crf,
        );

    test('watermark on + compression on: one encode, at the compression CRF',
        () async {
      final outcome = await service.enqueuePostSave(
        job(watermark: true, crf: 28),
      );

      expect(outcome, ProcessingOutcome.completed);
      expect(calls, hasLength(1),
          reason: 'compression must not add a second pass');
      expect(calls.single[calls.single.indexOf('-crf') + 1], '28');
      expect(calls.single, contains('-vf'),
          reason: 'the watermark overlays still apply');
    });

    test('watermark on + compression off: one encode at the watermark CRF',
        () async {
      await service.enqueuePostSave(
        job(watermark: true, crf: kWatermarkOnlyCrf),
      );

      expect(calls, hasLength(1));
      expect(calls.single[calls.single.indexOf('-crf') + 1], '20');
    });

    test('watermark off + compression on: one encode, no drawtext filters',
        () async {
      await service.enqueuePostSave(job(watermark: false, crf: 32));

      expect(calls, hasLength(1));
      expect(calls.single[calls.single.indexOf('-crf') + 1], '32');
      expect(calls.single, isNot(contains('-vf')));
    });

    test('watermark off + compression off: no encode at all', () async {
      final outcome = await service.enqueuePostSave(
        job(watermark: false, crf: kWatermarkOnlyCrf),
      );

      expect(outcome, ProcessingOutcome.skippedNoWork);
      expect(calls, isEmpty);
      expect(video.readAsStringSync(), 'ORIGINAL-VIDEO-BYTES');
    });

    test('no font but compression requested: the encode still runs', () async {
      final noFont = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        findFont: () => null,
        runFfmpeg: (args) async {
          calls.add(args);
          File(args.last).writeAsStringSync('ENCODED');
          return const FfmpegRunResult(0);
        },
      );

      final outcome = await noFont.enqueuePostSave(
        job(watermark: true, crf: 28),
      );

      expect(outcome, ProcessingOutcome.completed);
      expect(calls, hasLength(1));
      expect(calls.single, isNot(contains('-vf')));
    });

    test('no font and no compression: skipped, original untouched', () async {
      final noFont = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        findFont: () => null,
        runFfmpeg: (args) async {
          calls.add(args);
          return const FfmpegRunResult(0);
        },
      );

      final outcome = await noFont.enqueuePostSave(
        job(watermark: true, crf: kWatermarkOnlyCrf),
      );

      expect(outcome, ProcessingOutcome.skippedNoFont);
      expect(calls, isEmpty);
      expect(video.readAsStringSync(), 'ORIGINAL-VIDEO-BYTES');
    });
  });

  group('library compression', () {
    test('replaces the file in place, leaving no temp files behind',
        () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        runFfmpeg: encoderWriting('SMALL'),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.completed);
      expect(video.readAsStringSync(), 'SMALL');
      expect(
        tempDir.listSync().whereType<File>().map((f) => p.basename(f.path)),
        ['clip.mp4'],
      );
    });

    test('applies no filters - the watermark is already burned in',
        () async {
      List<String>? captured;
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        findFont: () => '/fonts/Roboto-Regular.ttf',
        runFfmpeg: (args) async {
          captured = args;
          File(args.last).writeAsStringSync('SMALL');
          return const FfmpegRunResult(0);
        },
      );

      await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(captured, isNot(contains('-vf')));
    });

    test('a missing file fails without throwing', () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        runFfmpeg: encoderWriting('SMALL'),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: p.join(tempDir.path, 'gone.mp4'), crf: 28),
      );

      expect(outcome, ProcessingOutcome.failed);
    });
  });

  group('never lose the video', () {
    test('a truncated encode is rejected and the original kept', () async {
      final service = VideoProcessingService(
        logger,
        // The encode "succeeds" but produces a much shorter video - the
        // signature of an encode killed partway through.
        probeDuration: (path) async => path.contains('enc_tmp') ? 12.0 : 100.0,
        runFfmpeg: encoderWriting('TRUNCATED'),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.failed);
      expect(video.readAsStringSync(), 'ORIGINAL-VIDEO-BYTES');
      expect(File('${video.path}.enc_tmp.mp4').existsSync(), isFalse);
    });

    test('drift within tolerance is accepted (container rounding)', () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: (path) async =>
            path.contains('enc_tmp') ? 100.0 - (maxDurationDriftSeconds / 2) : 100.0,
        runFfmpeg: encoderWriting('SMALL'),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.completed);
      expect(video.readAsStringSync(), 'SMALL');
    });

    test('an unreadable probe does not block the swap', () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: (path) async => null,
        runFfmpeg: encoderWriting('SMALL'),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.completed,
          reason: 'a probe that cannot tell must not fail a good encode');
    });

    test('a failing encoder leaves the original untouched', () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        runFfmpeg: encoderWriting('', exitCode: 1),
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.failed);
      expect(video.readAsStringSync(), 'ORIGINAL-VIDEO-BYTES');
    });

    test('an empty output file is rejected', () async {
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        runFfmpeg: (args) async {
          File(args.last).writeAsStringSync('');
          return const FfmpegRunResult(0);
        },
      );

      final outcome = await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(outcome, ProcessingOutcome.failed);
      expect(video.readAsStringSync(), 'ORIGINAL-VIDEO-BYTES');
    });
  });

  group('one queue', () {
    test('a compress job and a post-save job never overlap', () async {
      var concurrent = 0;
      var maxConcurrent = 0;
      final order = <String>[];

      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        findFont: () => '/fonts/Roboto-Regular.ttf',
        runFfmpeg: (args) async {
          concurrent++;
          maxConcurrent = concurrent > maxConcurrent ? concurrent : maxConcurrent;
          order.add(args.contains('-vf') ? 'postSave' : 'compress');
          await Future<void>.delayed(const Duration(milliseconds: 20));
          File(args.last).writeAsStringSync('ENCODED');
          concurrent--;
          return const FfmpegRunResult(0);
        },
      );

      final other = File(p.join(tempDir.path, 'other.mp4'))
        ..writeAsStringSync('OTHER');

      final futures = <Future<ProcessingOutcome>>[
        service.enqueuePostSave(PostSaveJob(
          videoPath: video.path,
          barcode: 'A',
          label: 'Normal (Standard)',
          recordingStart: DateTime(2026, 9, 21),
          crf: 28,
        )),
        service.enqueueCompress(CompressJob(videoPath: other.path, crf: 28)),
      ];
      await Future.wait(futures);

      expect(maxConcurrent, 1,
          reason: 'two FFmpeg sessions would fight for the phone CPU');
      expect(order, ['postSave', 'compress']);
    });

    test('queue status names the job kind so the UI can label it', () async {
      final seen = <JobKind?>[];
      final service = VideoProcessingService(
        logger,
        probeDuration: _sameDuration,
        runFfmpeg: (args) async {
          File(args.last).writeAsStringSync('SMALL');
          return const FfmpegRunResult(0);
        },
      );
      service.queueStatus.addListener(
        () => seen.add(service.queueStatus.value.currentKind),
      );

      await service.enqueueCompress(
        CompressJob(videoPath: video.path, crf: 28),
      );

      expect(seen, contains(JobKind.compress));
      expect(service.queueStatus.value.isProcessing, isFalse);
      expect(service.queueStatus.value.currentKind, isNull);
    });
  });
}
