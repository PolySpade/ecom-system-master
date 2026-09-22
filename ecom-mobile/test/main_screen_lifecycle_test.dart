/// Tests for the Android interruption path on the main screen.
///
/// An incoming call (or the app switcher, or the display timeout) takes the
/// foreground away and Android then revokes camera access. If the app does
/// nothing, the OS kills the recording mid-write: the MP4 is never
/// finalized and the transaction row keeps a null end_time. These tests
/// drive the real lifecycle callbacks against a fake camera and assert the
/// recording is saved, the row is closed, the camera is handed back, and a
/// resume is offered on return.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

import 'package:ecom_mobile/core/barcode_decoder.dart';
import 'package:ecom_mobile/core/barcode_handler.dart';
import 'package:ecom_mobile/core/barcode_listener.dart';
import 'package:ecom_mobile/core/camera_barcode_scanner.dart';
import 'package:ecom_mobile/core/camera_service.dart';
import 'package:ecom_mobile/core/config.dart';
import 'package:ecom_mobile/core/database.dart';
import 'package:ecom_mobile/core/logger.dart';
import 'package:ecom_mobile/core/settings_manager.dart';
import 'package:ecom_mobile/core/video_processing_service.dart';
import 'package:ecom_mobile/models/transaction.dart';
import 'package:ecom_mobile/ui/main_screen.dart';

/// CameraService with the plugin replaced by in-memory bookkeeping, so the
/// screen's real orchestration runs without a camera.
class _FakeCameraService extends CameraService {
  _FakeCameraService(super.videoStoragePath, super.logger);

  bool recording = false;
  String? _barcode;
  String? _label;
  DateTime? _startedAt;

  int releaseCalls = 0;
  int restoreCalls = 0;
  final List<String> stopMethods = [];
  final List<String> startedBarcodes = [];

  /// Makes stopRecording blow up the way a camera already torn down by the
  /// OS would.
  bool stopThrows = false;

  @override
  bool get isRecording => recording;

  @override
  String? get currentBarcode => _barcode;

  @override
  String? get currentLabel => _label;

  @override
  DateTime? get recordingStartTime => _startedAt;

  @override
  String? get currentFilename => recording ? '$_barcode.mp4' : null;

  @override
  bool get isCameraHealthy => !isBackgrounded;

  @override
  Widget buildPreview() => const SizedBox.shrink();

  /// Each start gets its own file, the way real recordings do (their names
  /// carry a timestamp) - otherwise two segments of one barcode would be
  /// the same path and the merge would be meaningless.
  int _startCount = 0;
  late String videoStoragePathForTest;

  @override
  Future<String> startRecording(String barcode,
      {String label = 'Normal (Standard)'}) async {
    recording = true;
    _barcode = barcode;
    _label = label;
    _startedAt = DateTime.now();
    startedBarcodes.add(barcode);
    _currentPath =
        p.join(videoStoragePathForTest, '${++_startCount}_$barcode.mp4');
    File(_currentPath!).writeAsStringSync('SEGMENT-$_startCount');
    return _currentPath!;
  }

  String? _currentPath;

  @override
  Future<StopRecordingResult> stopRecording({required String stopMethod}) async {
    if (stopThrows) throw StateError('camera already gone');
    stopMethods.add(stopMethod);
    final result = StopRecordingResult(
      filename: '$_barcode.mp4',
      duration: 7,
      fileSizeMb: 1.5,
      labelFolder: 'Normal',
      videoPath: _currentPath!,
      barcode: _barcode ?? '',
      label: _label ?? 'Normal (Standard)',
      startTime: _startedAt ?? DateTime.now(),
    );
    recording = false;
    _barcode = null;
    _label = null;
    _startedAt = null;
    return result;
  }

  @override
  Future<void> releaseForBackground() async {
    releaseCalls++;
    // The controller is gone, so isRecording goes false even if the stop
    // that preceded this threw - matching the real service, where
    // isRecording reads through a now-null controller.
    recording = false;
    _barcode = null;
    _label = null;
    _startedAt = null;
    setBackgroundedForTest(true);
  }

  @override
  Future<void> restoreFromBackground() async {
    restoreCalls++;
    setBackgroundedForTest(false);
  }

  bool _backgrounded = false;
  @override
  bool get isBackgrounded => _backgrounded;
  void setBackgroundedForTest(bool value) => _backgrounded = value;

  @override
  void startHealthMonitor() {}
}

void main() {
  late Directory tempDir;
  late Logger logger;
  late AppDatabase database;
  late _FakeCameraService cameraService;
  late Config config;
  late VideoProcessingService processingService;
  late CameraBarcodeScanner scanner;

  setUpAll(() {
    ffi.sqfliteFfiInit();
    databaseFactory = ffi.databaseFactoryFfi;
  });

  // setUp, not the test body: AppDatabase.open does real file I/O, which
  // never completes inside testWidgets' fake-async zone.
  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('main_lifecycle_test_');
    logger = Logger('test', '${tempDir.path}/logs/app.log');
    // Watermarking off so the post-save path never shells out to FFmpeg.
    File(p.join(tempDir.path, 'settings.json')).writeAsStringSync(jsonEncode({
      'video': {'watermark_enabled': false},
    }));
    config = Config(
      tempDir.path,
      SettingsManager(p.join(tempDir.path, 'settings.json'), logger: logger),
    );
    database = await AppDatabase.open('${tempDir.path}/database.db', logger);
    cameraService = _FakeCameraService(tempDir.path, logger)
      ..videoStoragePathForTest = tempDir.path;
    // Fake FFmpeg: a "join" concatenates the segment markers so the test
    // can see which segments made it in. The real binary is unavailable on
    // the host VM.
    processingService = VideoProcessingService(
      logger,
      probeDuration: (path) async => path.contains('merge_tmp') ? 14.0 : 7.0,
      runFfmpeg: (args) async {
        File(args.last).writeAsStringSync('JOINED');
        return const FfmpegRunResult(0);
      },
    );
    scanner = CameraBarcodeScanner(
      logger,
      grabber: () async => null,
      decoder: decodeGrabbedFrame,
    );
  });

  /// Lets the real (non-faked) database I/O the screen just started run to
  /// completion, then rebuilds. testWidgets fakes async, so without the
  /// runAsync escape hatch every await on sqflite would hang forever.
  Future<void> settle(WidgetTester tester, {int rounds = 8}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump();
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
    await tester.pump();
  }

  /// Pumps until [done] holds, so a loaded machine cannot turn a slow
  /// sqflite round-trip into a flaky failure - the whole suite runs test
  /// files in parallel, and the screen's work queue serializes a scan's
  /// database writes ahead of the interruption handler. Gives up after
  /// ~15s and lets the assertion that follows report the real problem.
  Future<void> waitUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 600 && !done(); i++) {
      await tester.pump();
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    }
    await tester.pump();
  }

  /// Pumps until the transaction table holds [count] rows. The merge runs
  /// on the FFmpeg queue and then folds rows in a DB transaction, so a
  /// fixed number of pumps is not enough on a loaded machine - the whole
  /// suite runs test files in parallel.
  Future<void> waitUntilRowCount(WidgetTester tester, int count) async {
    for (var i = 0; i < 600; i++) {
      final current =
          await tester.runAsync(() => database.getRecentTransactions(limit: 10));
      if ((current?.length ?? -1) == count) break;
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)));
    }
    await tester.pump();
  }

  /// Reads the transaction table. Same reason as [settle]: a bare await on
  /// sqflite inside a testWidgets body never completes.
  Future<List<Transaction>> rows(WidgetTester tester) async {
    return (await tester
        .runAsync(() => database.getRecentTransactions(limit: 10)))!;
  }

  Future<void> pumpMain(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: MainScreen(
        cameraService: cameraService,
        database: database,
        barcodeHandler: BarcodeHandler(),
        barcodeListener: GlobalBarcodeListener(),
        cameraScanner: scanner,
        processingService: processingService,
        videoStoragePath: tempDir.path,
        minFreeSpaceGb: 1.0,
        config: config,
      ),
    ));
    await settle(tester);
  }

  /// Types a barcode into the panel's field and submits it, which is the
  /// same path a wedge scan takes.
  Future<void> scan(WidgetTester tester, String barcode) async {
    final startsBefore = cameraService.startedBarcodes.length;
    // The field is read-only while armed for a wedge scanner (its cursor is
    // only an indicator), so typing means tapping it into manual-entry mode
    // first - exactly what a human does.
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.enterText(find.byType(TextField), barcode);
    await tester.pump();
    await tester.tap(find.byTooltip('Submit Barcode'));
    await waitUntil(
        tester, () => cameraService.startedBarcodes.length > startsBefore);
    await settle(tester, rounds: 2);
  }

  Future<void> background(WidgetTester tester) async {
    // Read the baseline BEFORE dispatching: the handler can run all the way
    // through synchronously (nothing in the fake camera actually awaits),
    // so sampling afterwards would wait for a change that already happened.
    final releasesBefore = cameraService.releaseCalls;
    // Android delivers all three when a call takes the foreground.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    // The release is the last step of the background handler, so waiting
    // for it means the stop-and-save before it has already finished.
    await waitUntil(tester, () => cameraService.releaseCalls > releasesBefore);
    await settle(tester, rounds: 2);
  }

  Future<void> foreground(WidgetTester tester) async {
    final restoresBefore = cameraService.restoreCalls;
    // Coming back up, Android replays hidden and inactive before resumed -
    // both of which are also "backgrounded" signals, so this doubles as a
    // check that the screen doesn't re-release the camera on the way in.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await waitUntil(tester, () => cameraService.restoreCalls > restoresBefore);
    await settle(tester, rounds: 2);
  }

  testWidgets('an interruption saves the recording and closes its DB row',
      (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    expect(cameraService.isRecording, isTrue);

    await background(tester);

    expect(cameraService.stopMethods, ['interrupted'],
        reason: 'the file must be finalized before the OS takes the camera');
    expect(cameraService.releaseCalls, 1,
        reason: 'the three lifecycle callbacks must collapse into one '
            'release');

    final saved = await rows(tester);
    expect(saved, hasLength(1));
    expect(saved.single.barcode, 'ABC123');
    expect(saved.single.endTime, isNotNull,
        reason: 'an interrupted recording must not leave an open row');
    expect(saved.single.stopMethod, 'interrupted');
  });

  testWidgets('a failed stop still closes the row and offers a resume',
      (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    cameraService.stopThrows = true;

    await background(tester);
    await foreground(tester);

    final saved = await rows(tester);
    expect(saved.single.endTime, isNotNull);
    expect(saved.single.stopMethod, 'interrupted');
    expect(find.textContaining('ABC123'), findsWidgets);
    expect(find.text('Resume'), findsOneWidget);
  });

  testWidgets('returning to the foreground re-opens the camera and offers '
      'a one-tap resume for the interrupted barcode', (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    await background(tester);

    expect(find.text('Resume'), findsNothing,
        reason: 'the banner belongs on the screen the operator comes back '
            'to, not the one they left');

    await foreground(tester);

    expect(cameraService.restoreCalls, 1);
    expect(find.text('Resume'), findsOneWidget);

    await tester.tap(find.text('Resume'));
    await waitUntil(tester, () => cameraService.startedBarcodes.length == 2);
    await settle(tester, rounds: 2);

    expect(cameraService.startedBarcodes, ['ABC123', 'ABC123'],
        reason: 'resume starts a fresh recording for the same barcode');
    expect(find.text('Resume'), findsNothing,
        reason: 'the banner clears once the resume is taken');

    // Two rows: the interrupted one and the resumed one.
    final saved = await rows(tester);
    expect(saved, hasLength(2));
  });

  testWidgets('resuming and then stopping leaves ONE recording, joined into '
      'a single file', (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    await background(tester);
    await foreground(tester);

    // Resume: this is the next stretch of the SAME logical recording.
    await tester.tap(find.text('Resume'));
    await waitUntil(tester, () => cameraService.startedBarcodes.length == 2);
    await settle(tester, rounds: 2);
    expect(cameraService.isRecording, isTrue);

    // Ending it for real triggers the join.
    await tester.tap(find.text('Stop'));
    await waitUntil(tester, () => !cameraService.isRecording);
    // Two rows exist until the join folds them into one.
    await waitUntilRowCount(tester, 1);

    final saved = await rows(tester);
    expect(saved, hasLength(1),
        reason: 'the two stretches must appear as one recording, not two');
    expect(saved.single.barcode, 'ABC123');
    expect(saved.single.durationSeconds, 14,
        reason: 'the merged duration is the sum of both stretches (7 + 7)');
    expect(saved.single.stopMethod, 'resumed');

    // Segment 1's file survives and holds the joined result; segment 2 is
    // gone.
    final leftover = Directory(tempDir.path)
        .listSync()
        .whereType<File>()
        .map((f) => p.basename(f.path))
        .where((n) => n.endsWith('.mp4'))
        .toList();
    expect(leftover, ['1_ABC123.mp4'],
        reason: 'one joined file remains, named from the original scan');
    expect(File(p.join(tempDir.path, '1_ABC123.mp4')).readAsStringSync(),
        'JOINED');
  });

  testWidgets('an ordinary recording is never put through a join',
      (tester) async {
    await pumpMain(tester);
    await scan(tester, 'PLAIN01');
    await tester.tap(find.text('Stop'));
    await waitUntil(tester, () => !cameraService.isRecording);
    await waitUntilRowCount(tester, 1);

    final saved = await rows(tester);
    expect(saved, hasLength(1));
    expect(saved.single.stopMethod, 'manual',
        reason: "a single-stretch recording keeps its own stop method");
    expect(File(p.join(tempDir.path, '1_PLAIN01.mp4')).readAsStringSync(),
        'SEGMENT-1',
        reason: 'the file must not be rewritten by a pointless join');
  });

  testWidgets('dismissing the prompt keeps the stretches separate',
      (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    await background(tester);
    await foreground(tester);

    await tester.tap(find.byTooltip('Dismiss'));
    await settle(tester, rounds: 2);

    // A later, unrelated recording must not be joined onto the abandoned
    // stretch.
    await scan(tester, 'OTHER99');
    await tester.tap(find.text('Stop'));
    await waitUntil(tester, () => !cameraService.isRecording);
    await waitUntilRowCount(tester, 2);

    final saved = await rows(tester);
    expect(saved, hasLength(2));
    expect(saved.map((t) => t.barcode).toSet(), {'ABC123', 'OTHER99'});
  });

  testWidgets('the resume banner can be dismissed', (tester) async {
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    await background(tester);
    await foreground(tester);

    await tester.tap(find.byTooltip('Dismiss'));
    await settle(tester);

    expect(find.text('Resume'), findsNothing);
    expect(cameraService.startedBarcodes, ['ABC123']);
  });

  testWidgets('no resume is offered when the setting is off', (tester) async {
    config.settingsManager.set('app', 'resume_after_interruption', false);
    await pumpMain(tester);
    await scan(tester, 'ABC123');
    await background(tester);
    await foreground(tester);

    expect(find.text('Resume'), findsNothing);
    // The recording was still saved properly - only the prompt is opt-out.
    expect(cameraService.stopMethods, ['interrupted']);
    final saved = await rows(tester);
    expect(saved.single.endTime, isNotNull);
  });

  testWidgets('backgrounding while idle releases the camera without '
      'touching the database', (tester) async {
    await pumpMain(tester);

    await background(tester);

    expect(cameraService.stopMethods, isEmpty);
    expect(cameraService.releaseCalls, 1);
    expect(await rows(tester), isEmpty);

    await foreground(tester);
    expect(cameraService.restoreCalls, 1);
    expect(find.text('Resume'), findsNothing);
  });
}
