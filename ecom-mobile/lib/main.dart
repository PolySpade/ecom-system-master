/// App entry point / composition root.
///
/// Mirrors ecom-py's single-process singleton construction order:
/// config -> db -> camera -> handler, matching app_gui.py's logging setup
/// and instance construction (both entry points build their own handler
/// instances at startup).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'core/barcode_decoder.dart';
import 'core/barcode_handler.dart';
import 'core/barcode_listener.dart';
import 'core/camera_barcode_scanner.dart';
import 'core/camera_service.dart';
import 'core/config.dart';
import 'core/database.dart';
import 'core/logger.dart';
import 'core/startup_cleanup.dart';
import 'core/storage_root.dart';
import 'core/video_processing_service.dart';
import 'core/watermark_font.dart';
import 'ui/main_screen.dart';

/// Toggle between the two candidate global-keyboard-capture mechanisms for
/// BAR-01 (RESEARCH.md Pitfall 2 / Flutter issue #160786 - focus-independence
/// of `HardwareKeyboard.instance.addHandler` is unverified on the installed
/// Flutter 3.41.6). Plan 03's hardware checkpoint decides which one actually
/// works on real scanner hardware; do NOT assume either outcome here.
///
/// - true  (default/primary): rely solely on [GlobalBarcodeListener]'s
///   top-level `HardwareKeyboard` handler.
/// - false (fallback): rely on the root `Focus` widget's `onKeyEvent`
///   instead, wrapping the same [GlobalBarcodeListener] buffering/debounce
///   logic via `_handleRootFocusKeyEvent`.
const bool useHardwareKeyboardBarcodeListener = true;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Settings decide the orientation, so config has to load first.
  final config = await Config.load();

  // A scanning station is locked to one axis, never free-rotating: the
  // layout and the preview's aspect-ratio math both depend on knowing
  // which way round it is, and a mid-scan flip would be disruptive.
  // Portrait for handheld, landscape for a stand or an external monitor.
  await SystemChrome.setPreferredOrientations(
    config.appOrientation.preferredOrientations,
  );

  // Deliberately NOT edgeToEdge. Drawing under the navigation bar was tried
  // and reverted: it buys a strip of feed at the cost of the nav bar
  // sitting on top of the control panel, and the operator needs those
  // buttons more than the extra pixels. The system insets the window, so
  // nothing on screen is ever covered by a system bar.

  final logger = Logger('ecom_flutter', '${config.logPath}/app.log');
  logger.info('Application starting');

  // Prefer the configured public Movies root; fall back to the app-private
  // videos dir when it is not writable on this device. iOS only ever uses
  // the app-private dir (shown in the Files app).
  final privateVideoRoot = '${config.baseDir}${Platform.pathSeparator}videos';
  final videoRoot = await resolveWritableVideoRoot(
    preferredVideoRoot(config.videoStoragePath, privateVideoRoot),
    privateVideoRoot,
    logger,
  );
  logger.info('Video root: $videoRoot');

  final database = await AppDatabase.open(config.databasePath, logger);
  // Jobs killed mid-flight (app closed during FFmpeg) return to the
  // watermark backlog; their partial temp files are junk - remove them.
  await database.resetStuckProcessing();
  await cleanStaleTempFiles(
    videoRoot,
    deleteOriginalMode: false,
    logger: logger,
  );

  final cameraService = CameraService(videoRoot, logger);
  // Must match the activity orientation or saved files come out rotated.
  cameraService.captureOrientation = config.appOrientation.captureOrientation;
  try {
    await cameraService.init(
      config.cameraFacing,
      resolutionPreset: resolutionPresetFor(
        config.resolutionWidth,
        config.resolutionHeight,
      ),
      fps: config.fps,
      // Cap the hardware encoder so recordings are already small;
      // 0 = camera default.
      videoBitrate: config.recordingBitrateKbps > 0
          ? config.recordingBitrateKbps * 1000
          : null,
    );
  } catch (e) {
    logger.error('Error initializing camera: $e');
  }
  // CAM-04: detect camera failure/disconnect and auto-reinit (cooldown'd).
  cameraService.startHealthMonitor();

  final barcodeHandler = BarcodeHandler();
  final barcodeListener = GlobalBarcodeListener();

  // Camera barcode scan (button-armed): decodes luminance frames from the
  // CameraX image stream with zxing - works mid-recording via the
  // recording's frame callback. The decoded value feeds the SAME
  // processBarcode path as a Bluetooth wedge scanner.
  final cameraScanner = CameraBarcodeScanner(
    logger,
    grabber: () async => cameraService.latestFrame(),
    decoder: decodeGrabbedFrame,
  );
  // Arming the scanner turns the idle image stream on/off (recording keeps
  // its own frame flow regardless).
  cameraScanner.state.addListener(() {
    unawaited(
      cameraService.setScanStreamEnabled(cameraScanner.state.value.armed),
    );
  });

  // Serialized post-save FFmpeg worker: the watermark pass and library
  // compression share one queue so two encodes never run at once.
  // iOS burns the watermark with the font bundled in the app; Android
  // keeps using its system fonts.
  final bundledFont = Platform.isIOS
      ? await unpackWatermarkFont(
          (await getApplicationSupportDirectory()).path,
          logger,
        )
      : null;
  final processingService = VideoProcessingService(
    logger,
    findFont: bundledFont == null ? null : () => bundledFont,
  );

  runApp(
    EcomVideoTrackerApp(
      cameraService: cameraService,
      database: database,
      barcodeHandler: barcodeHandler,
      barcodeListener: barcodeListener,
      cameraScanner: cameraScanner,
      processingService: processingService,
      videoStoragePath: videoRoot,
      minFreeSpaceGb: config.minFreeSpaceGb,
      config: config,
    ),
  );
}

class EcomVideoTrackerApp extends StatefulWidget {
  const EcomVideoTrackerApp({
    super.key,
    required this.cameraService,
    required this.database,
    required this.barcodeHandler,
    required this.barcodeListener,
    required this.cameraScanner,
    required this.processingService,
    required this.videoStoragePath,
    required this.minFreeSpaceGb,
    required this.config,
  });

  final CameraService cameraService;
  final AppDatabase database;
  final BarcodeHandler barcodeHandler;
  final GlobalBarcodeListener barcodeListener;
  final CameraBarcodeScanner cameraScanner;
  final VideoProcessingService processingService;
  final String videoStoragePath;
  final double minFreeSpaceGb;
  final Config config;

  @override
  State<EcomVideoTrackerApp> createState() => _EcomVideoTrackerAppState();
}

class _EcomVideoTrackerAppState extends State<EcomVideoTrackerApp> {
  /// Root focus node for the `Focus`-wrapper fallback (used only when
  /// [useHardwareKeyboardBarcodeListener] is false). Kept alive for the
  /// lifetime of the app so focus can be reclaimed after a dialog closes.
  final FocusNode _rootFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    if (useHardwareKeyboardBarcodeListener) {
      // Primary mechanism: top-level HardwareKeyboard handler, installed
      // once after the UI is built so it captures keystrokes regardless of
      // which widget (if any) currently has focus.
      widget.barcodeListener.install();
    }
  }

  @override
  void dispose() {
    if (useHardwareKeyboardBarcodeListener) {
      widget.barcodeListener.dispose();
    }
    _rootFocusNode.dispose();
    super.dispose();
  }

  /// Fallback path: routes a root-level key event through the SAME
  /// [GlobalBarcodeListener] buffering/debounce logic used by the primary
  /// `HardwareKeyboard` mechanism, so switching mechanisms never duplicates
  /// the buffer/flush behavior.
  KeyEventResult _handleRootFocusKeyEvent(FocusNode node, KeyEvent event) {
    final consumed = widget.barcodeListener.handleKeyEvent(event);
    return consumed ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final app = MaterialApp(
      title: 'Ecom Video Tracker',
      // The full-screen preview leaves no dead space for the default debug
      // ribbon - it otherwise sits right on top of the floating Settings
      // icon in the top bar.
      debugShowCheckedModeBanner: false,
      // UI-04: modern Material theme seeded from ecom-py's purple identity
      // (#667eea).
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF667EEA)),
      ),
      home: MainScreen(
        cameraService: widget.cameraService,
        database: widget.database,
        barcodeHandler: widget.barcodeHandler,
        barcodeListener: widget.barcodeListener,
        cameraScanner: widget.cameraScanner,
        processingService: widget.processingService,
        videoStoragePath: widget.videoStoragePath,
        minFreeSpaceGb: widget.minFreeSpaceGb,
        config: widget.config,
        rootFocusNode: useHardwareKeyboardBarcodeListener
            ? null
            : _rootFocusNode,
      ),
    );

    if (useHardwareKeyboardBarcodeListener) {
      return app;
    }

    // Fallback: wrap the app root in an autofocused Focus widget so keys
    // are captured here whenever nothing more specific has focus, and so
    // MainScreen can reclaim root focus after a dialog closes via
    // `rootFocusNode.requestFocus()`.
    return Focus(
      focusNode: _rootFocusNode,
      autofocus: true,
      onKeyEvent: _handleRootFocusKeyEvent,
      child: app,
    );
  }
}
