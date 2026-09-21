/// Tests for the watermark/compression status split.
///
/// Before compression existed, the post-save watermark pass tracked itself
/// in `compression_status` ('pending' -> 'skipped'). Adding real
/// compression reclaims that column, so the old values must move to
/// `watermark_status` exactly once, without mislabelling any of the
/// operator's existing recordings as already compressed.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import 'package:ecom_mobile/core/database.dart';
import 'package:ecom_mobile/core/logger.dart';

void main() {
  late Directory tempDir;
  late Logger logger;
  late String dbPath;

  setUpAll(() {
    ffi.sqfliteFfiInit();
    databaseFactory = ffi.databaseFactoryFfi;
  });

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('wm_migration_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
    dbPath = p.join(tempDir.path, 'database.db');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Builds a database in the PRE-compression shape: no watermark_status,
  /// with watermark progress living in compression_status.
  Future<void> seedLegacyDatabase(List<String> compressionStatuses) async {
    final db = await databaseFactory.openDatabase(dbPath);
    await db.execute('''
      CREATE TABLE transactions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        barcode TEXT NOT NULL,
        video_filename TEXT NOT NULL,
        start_time TIMESTAMP,
        end_time TIMESTAMP,
        duration_seconds INTEGER,
        file_size_mb REAL,
        stop_method TEXT,
        label TEXT DEFAULT 'Normal (Standard)',
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        compression_status TEXT DEFAULT 'pending',
        compressed_file_size_mb REAL,
        compression_ratio REAL,
        compressed_filename TEXT
      )
    ''');
    for (var i = 0; i < compressionStatuses.length; i++) {
      await db.insert('transactions', {
        'barcode': 'BC$i',
        'video_filename': 'v$i.mp4',
        'start_time': '2026-09-0${i + 1}T10:00:00.000',
        'end_time': '2026-09-0${i + 1}T10:05:00.000',
        'duration_seconds': 300,
        'file_size_mb': 350.0,
        'created_at': '2026-09-0${i + 1}T10:00:00.000',
        'compression_status': compressionStatuses[i],
      });
    }
    await db.close();
  }

  Future<List<Map<String, Object?>>> readRows() async {
    final db = await databaseFactory.openDatabase(dbPath);
    final rows = await db.query(
      'transactions',
      columns: ['id', 'compression_status', 'watermark_status'],
      orderBy: 'id',
    );
    await db.close();
    return rows;
  }

  test('watermark state moves out of compression_status', () async {
    await seedLegacyDatabase(['skipped', 'pending', 'skipped']);

    final appDb = await AppDatabase.open(dbPath, logger);
    await appDb.close();

    final rows = await readRows();
    expect(
      rows.map((r) => r['watermark_status']),
      ['skipped', 'pending', 'skipped'],
      reason: 'the old meaning must be preserved verbatim',
    );
    expect(
      rows.map((r) => r['compression_status']),
      ['pending', 'pending', 'pending'],
      reason: 'no recording made by those builds was ever compressed',
    );
  });

  test('no existing recording is mislabelled as already compressed',
      () async {
    await seedLegacyDatabase(['skipped', 'skipped', 'pending']);

    final appDb = await AppDatabase.open(dbPath, logger);
    final uncompressed = await appDb.getUncompressedRecordings();
    await appDb.close();

    expect(uncompressed, hasLength(3),
        reason: 'all three must still be offered for compression');
  });

  test('the watermark backlog still reads correctly after the split',
      () async {
    await seedLegacyDatabase(['skipped', 'pending', 'skipped']);

    final appDb = await AppDatabase.open(dbPath, logger);
    final pending = await appDb.getPendingWatermarks();
    await appDb.close();

    expect(pending, hasLength(1));
    expect(pending.single.barcode, 'BC1');
  });

  test('reopening does not re-run the migration', () async {
    await seedLegacyDatabase(['skipped', 'pending']);

    // First open migrates.
    var appDb = await AppDatabase.open(dbPath, logger);
    // Simulate real use between launches: one video gets compressed.
    await appDb.completeCompression(1,
        originalSizeMb: 350, compressedSizeMb: 70);
    await appDb.close();

    // Second open must leave that alone - a re-run would reset it to
    // 'pending' and the operator would compress it twice.
    appDb = await AppDatabase.open(dbPath, logger);
    await appDb.close();

    final rows = await readRows();
    expect(rows.first['compression_status'], 'completed');
    expect(rows.first['watermark_status'], 'skipped');
  });

  test('a fresh database starts with both statuses pending', () async {
    final appDb = await AppDatabase.open(dbPath, logger);
    final id = await appDb.createTransaction('NEW', 'new.mp4');
    await appDb.completeTransaction(id,
        durationSeconds: 10, fileSizeMb: 5, stopMethod: 'manual');
    await appDb.close();

    final rows = await readRows();
    expect(rows.single['compression_status'], 'pending');
    expect(rows.single['watermark_status'], 'pending');
  });

  group('completeCompression', () {
    test('records the ratio and updates the live file size', () async {
      final appDb = await AppDatabase.open(dbPath, logger);
      final id = await appDb.createTransaction('BC', 'v.mp4');
      await appDb.completeTransaction(id,
          durationSeconds: 600, fileSizeMb: 430, stopMethod: 'barcode');

      await appDb.completeCompression(id,
          originalSizeMb: 430, compressedSizeMb: 86);

      final row = (await appDb.getRecentTransactions(limit: 1)).single;
      expect(row.compressionStatus, 'completed');
      expect(row.compressedFileSizeMb, 86);
      expect(row.compressionRatio, closeTo(80.0, 0.01));
      expect(row.fileSizeMb, 86,
          reason: 'the library and storage readout must show the new size');
      expect(row.isCompressed, isTrue);
      await appDb.close();
    });

    test('a compressed recording drops out of the uncompressed list',
        () async {
      final appDb = await AppDatabase.open(dbPath, logger);
      final id = await appDb.createTransaction('BC', 'v.mp4');
      await appDb.completeTransaction(id,
          durationSeconds: 60, fileSizeMb: 40, stopMethod: 'manual');

      expect(await appDb.getUncompressedRecordings(), hasLength(1));
      await appDb.completeCompression(id,
          originalSizeMb: 40, compressedSizeMb: 8);
      expect(await appDb.getUncompressedRecordings(), isEmpty);
      await appDb.close();
    });

    test('a failed compression stays retryable', () async {
      final appDb = await AppDatabase.open(dbPath, logger);
      final id = await appDb.createTransaction('BC', 'v.mp4');
      await appDb.completeTransaction(id,
          durationSeconds: 60, fileSizeMb: 40, stopMethod: 'manual');

      await appDb.updateCompressionStatus(id, 'failed');

      expect(await appDb.getUncompressedRecordings(), hasLength(1),
          reason: 'a transient failure must not hide the video forever');
      await appDb.close();
    });
  });

  test('resetStuckProcessing revives both interrupted passes', () async {
    final appDb = await AppDatabase.open(dbPath, logger);
    final a = await appDb.createTransaction('A', 'a.mp4');
    final b = await appDb.createTransaction('B', 'b.mp4');
    for (final id in [a, b]) {
      await appDb.completeTransaction(id,
          durationSeconds: 60, fileSizeMb: 40, stopMethod: 'manual');
    }
    await appDb.updateCompressionStatus(a, 'processing');
    await appDb.updateWatermarkStatus(b, 'processing');

    await appDb.resetStuckProcessing();

    expect(await appDb.getUncompressedRecordings(), hasLength(2));
    expect(await appDb.getPendingWatermarks(), hasLength(2));
    await appDb.close();
  });
}
