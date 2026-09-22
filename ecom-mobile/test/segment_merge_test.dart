/// Tests for joining an interrupted-and-resumed recording into one file.
///
/// Android cannot append to a finalized MP4, so a recording that survives
/// an interruption exists as several segment files. They are joined with
/// the concat demuxer and `-c copy` - lossless, no re-encode. The rule that
/// matters: a failed join must leave every segment intact, because the
/// fallback is the separate recordings the operator already had.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import 'package:ecom_mobile/core/database.dart';
import 'package:ecom_mobile/core/logger.dart';
import 'package:ecom_mobile/core/video_processing_service.dart';

void main() {
  late Directory tempDir;
  late Logger logger;
  late File segA;
  late File segB;

  setUpAll(() {
    ffi.sqfliteFfiInit();
    databaseFactory = ffi.databaseFactoryFfi;
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('merge_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
    segA = File(p.join(tempDir.path, '20260921_100000_BC1.mp4'))
      ..writeAsStringSync('SEGMENT-A');
    segB = File(p.join(tempDir.path, '20260921_100500_BC1.mp4'))
      ..writeAsStringSync('SEGMENT-B');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Durations that make the two segments sum to the merged length.
  Future<double?> durations(String path) async {
    if (path.contains('merge_tmp')) return 90.0;
    return 45.0;
  }

  VideoProcessingService service({
    FfmpegRunner? run,
    Future<double?> Function(String)? probe,
  }) {
    return VideoProcessingService(
      logger,
      probeDuration: probe ?? durations,
      runFfmpeg: run ??
          (args) async {
            File(args.last).writeAsStringSync('JOINED');
            return const FfmpegRunResult(0);
          },
    );
  }

  group('concat list', () {
    test('quotes each path on its own line', () {
      expect(
        buildConcatList(['/v/a.mp4', '/v/b.mp4']),
        "file '/v/a.mp4'\nfile '/v/b.mp4'",
      );
    });

    test('escapes a single quote so the list cannot be broken out of', () {
      expect(escapeConcatPath("/v/it's.mp4"), "/v/it'\\''s.mp4");
      expect(buildConcatList(["/v/it's.mp4"]), "file '/v/it'\\''s.mp4'");
    });
  });

  group('concat args', () {
    test('streams copy - no re-encode, so no quality is lost', () {
      final args = buildConcatArgs(listPath: '/v/l.txt', outputPath: '/v/o.mp4');
      expect(args, containsAllInOrder(['-c', 'copy']));
      expect(args, isNot(contains('libx264')));
      expect(args, isNot(contains('-crf')));
    });

    test('uses the concat demuxer with -safe 0 for absolute paths', () {
      final args = buildConcatArgs(listPath: '/v/l.txt', outputPath: '/v/o.mp4');
      expect(args, containsAllInOrder(['-f', 'concat']));
      expect(args, containsAllInOrder(['-safe', '0']));
      expect(args[args.indexOf('-i') + 1], '/v/l.txt');
      expect(args.last, '/v/o.mp4');
    });
  });

  group('merging', () {
    test('joins into the first segment path and removes the others',
        () async {
      final outcome = await service().enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));

      expect(outcome, ProcessingOutcome.completed);
      expect(segA.readAsStringSync(), 'JOINED');
      expect(segB.existsSync(), isFalse);
      // No temp or list files left behind.
      expect(
        tempDir.listSync().whereType<File>().map((f) => p.basename(f.path)),
        ['20260921_100000_BC1.mp4'],
      );
    });

    test('the merged file keeps the first segment name, so the recording '
        'keeps its scan timestamp and barcode', () async {
      await service().enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(p.basename(segA.path), '20260921_100000_BC1.mp4');
      expect(segA.existsSync(), isTrue);
    });

    test('a single segment needs no join', () async {
      final outcome = await service().enqueueMerge(MergeJob(
        segmentPaths: [segA.path],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.skippedNoWork);
      expect(segA.readAsStringSync(), 'SEGMENT-A');
    });

    test('reports the merge job kind so the UI can label it', () async {
      final seen = <JobKind?>[];
      final svc = service();
      svc.queueStatus
          .addListener(() => seen.add(svc.queueStatus.value.currentKind));
      await svc.enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(seen, contains(JobKind.merge));
    });
  });

  group('a failed join must keep every segment', () {
    Future<void> expectSegmentsIntact() async {
      expect(segA.readAsStringSync(), 'SEGMENT-A');
      expect(segB.readAsStringSync(), 'SEGMENT-B');
      expect(File('${p.withoutExtension(segA.path)}.merge_tmp.mp4').existsSync(),
          isFalse);
      expect(
          File('${p.withoutExtension(segA.path)}.merge_list.txt').existsSync(),
          isFalse);
    }

    test('ffmpeg fails', () async {
      final outcome = await service(
        run: (args) async => const FfmpegRunResult(1, 'boom'),
      ).enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.failed);
      await expectSegmentsIntact();
    });

    test('output is empty', () async {
      final outcome = await service(
        run: (args) async {
          File(args.last).writeAsStringSync('');
          return const FfmpegRunResult(0);
        },
      ).enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.failed);
      await expectSegmentsIntact();
    });

    test('a segment was silently dropped - merged length is far short',
        () async {
      final outcome = await service(
        probe: (path) async => path.contains('merge_tmp') ? 45.0 : 45.0,
      ).enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.failed,
          reason: '90s of segments must not become a 45s file');
      await expectSegmentsIntact();
    });

    test('a missing segment aborts before touching anything', () async {
      final outcome = await service().enqueueMerge(MergeJob(
        segmentPaths: [segA.path, p.join(tempDir.path, 'gone.mp4')],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.failed);
      expect(segA.readAsStringSync(), 'SEGMENT-A');
    });

    test('container rounding within tolerance is accepted', () async {
      final outcome = await service(
        probe: (path) async =>
            path.contains('merge_tmp') ? 90.0 - maxDurationDriftSeconds : 45.0,
      ).enqueueMerge(MergeJob(
        segmentPaths: [segA.path, segB.path],
        outputPath: segA.path,
      ));
      expect(outcome, ProcessingOutcome.completed);
    });
  });

  group('applyMergedRecording', () {
    test('folds the rows into one with the summed duration', () async {
      final db = await AppDatabase.open('${tempDir.path}/db.db', logger);
      final a = await db.createTransaction('BC1', 'a.mp4');
      final b = await db.createTransaction('BC1', 'b.mp4');
      for (final id in [a, b]) {
        await db.completeTransaction(id,
            durationSeconds: 45, fileSizeMb: 30, stopMethod: 'interrupted');
      }

      await db.applyMergedRecording(a,
          dropIds: [b], totalDurationSeconds: 90, mergedFileSizeMb: 59.5);

      final rows = await db.getRecentTransactions(limit: 10);
      expect(rows, hasLength(1), reason: 'the library shows ONE recording');
      expect(rows.single.id, a);
      expect(rows.single.durationSeconds, 90);
      expect(rows.single.fileSizeMb, 59.5);
      expect(rows.single.stopMethod, 'resumed');
      await db.close();
    });

    test('total storage reflects the merged size, not the sum of parts',
        () async {
      final db = await AppDatabase.open('${tempDir.path}/db2.db', logger);
      final a = await db.createTransaction('BC1', 'a.mp4');
      final b = await db.createTransaction('BC1', 'b.mp4');
      for (final id in [a, b]) {
        await db.completeTransaction(id,
            durationSeconds: 45, fileSizeMb: 30, stopMethod: 'interrupted');
      }
      expect(await db.getTotalStorageUsed(), 60);

      await db.applyMergedRecording(a,
          dropIds: [b], totalDurationSeconds: 90, mergedFileSizeMb: 59.5);

      expect(await db.getTotalStorageUsed(), 59.5);
      await db.close();
    });

    test('handles three segments (interrupted twice)', () async {
      final db = await AppDatabase.open('${tempDir.path}/db3.db', logger);
      final ids = <int>[];
      for (var i = 0; i < 3; i++) {
        final id = await db.createTransaction('BC1', 'seg$i.mp4');
        await db.completeTransaction(id,
            durationSeconds: 20, fileSizeMb: 10, stopMethod: 'interrupted');
        ids.add(id);
      }

      await db.applyMergedRecording(ids.first,
          dropIds: ids.skip(1).toList(),
          totalDurationSeconds: 60,
          mergedFileSizeMb: 29.5);

      final rows = await db.getRecentTransactions(limit: 10);
      expect(rows, hasLength(1));
      expect(rows.single.durationSeconds, 60);
      await db.close();
    });
  });
}
