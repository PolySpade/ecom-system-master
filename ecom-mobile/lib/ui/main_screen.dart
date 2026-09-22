/// Main Screen - full-screen camera preview with a toggleable floating
/// control panel (Video Label selection + barcode entry + Stop/Scan
/// buttons + condensed status) over it.
///
/// Ports the main-window orchestration from ecom-py/app_gui.py: the
/// stop-then-start sequential ordering for stopAndStart (via a serialized
/// ScanQueue so scans arriving during a save are queued, REC-04), the
/// non-dismissible "Saving Recording..." dialog, label routing (REC-06),
/// the disk-space guard before recording start (STO-02), a condensed
/// System Status readout with a 1s refresh (UI-01/DB-03), and the 5s
/// auto-clearing status toast (UI-03). Unlike the desktop app, the
/// recordings list lives only in the Search screen - the main screen is
/// the camera feed.
///
/// Mobile-only responsibility on top of that: Android app-lifecycle
/// handling. The camera plugin does not manage lifecycle (it has not since
/// 0.5.0) and Android revokes camera access the moment the app loses the
/// foreground - an incoming call, the app switcher, or the display
/// timeout. Left unhandled, the OS kills the recording mid-write, leaving
/// an unfinalized (unplayable) MP4 and a transaction row with no end_time.
/// So this screen listens for the lifecycle transition, stops and saves the
/// recording itself while it still can, releases the camera deliberately,
/// and re-opens it on resume with an optional one-tap resume for the
/// interrupted barcode. See also DeviceScreen, which holds the display
/// awake so the timeout never triggers this path in the first place.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/app_orientation.dart';
import '../core/barcode_handler.dart';
import '../core/barcode_listener.dart';
import '../core/camera_barcode_scanner.dart';
import '../core/camera_service.dart';
import '../core/config.dart';
import '../core/database.dart';
import '../core/device_screen.dart';
import '../core/disk_space.dart';
import '../core/file_paths.dart';
import '../core/scan_queue.dart';
import '../core/video_processing_service.dart';
import 'processing_status_indicator.dart';
import 'search_screen.dart';
import 'settings_screen.dart';

/// ecom-py identity colors (UI-04).
const Color _kSuccessColor = Color(0xFF10B981);
const Color _kDangerColor = Color(0xFFDC2626);

/// The three Video Label options, in ecom-py's dropdown order (REC-06).
const List<String> _kLabelOptions = [
  'Return and Refund Unboxing',
  'Return Parcel Unboxing',
  'Normal (Standard)',
];

class MainScreen extends StatefulWidget {
  const MainScreen({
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
    this.rootFocusNode,
  });

  final CameraService cameraService;
  final AppDatabase database;
  final BarcodeHandler barcodeHandler;

  /// Live config (Phase 4): supplies videoStoragePath for the Search
  /// screen's path resolution and the shared SettingsManager for the
  /// Settings screen.
  final Config config;

  /// The global scanner listener (BAR-01). MainScreen wires its
  /// [GlobalBarcodeListener.onBarcodeScanned] callback into the exact same
  /// [_submitBarcode] path manual entry uses (BAR-02) - no duplicated
  /// start/stop/DB orchestration.
  final GlobalBarcodeListener barcodeListener;

  /// Button-armed camera barcode scanner (design 2026-07-19): the Scan
  /// button / F2 arm a bounded scan window over the recording camera's
  /// preview; a decoded barcode enters the SAME [_handleScannedBarcode]
  /// path as the USB wedge - full parity, including mid-recording.
  final CameraBarcodeScanner cameraScanner;

  /// Serialized background FFmpeg worker. Each recording gets ONE post-save
  /// job, which burns the watermark (REC-06) and, when compression is on,
  /// encodes it smaller in the same pass.
  final VideoProcessingService processingService;

  /// Resolved videos root - used by the disk guard and Open File actions.
  final String videoStoragePath;

  /// Free-space floor (GB) below which recording start is blocked (STO-02).
  final double minFreeSpaceGb;

  /// Non-null only when main.dart's `Focus`-wrapper fallback is active
  /// (see `useHardwareKeyboardBarcodeListener`); used to reclaim root
  /// focus after a dialog closes so scanning keeps working.
  final FocusNode? rootFocusNode;

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with WidgetsBindingObserver {
  final _barcodeController = TextEditingController();
  final _focusNode = FocusNode();

  late final ScanQueue _scanQueue;

  int? _currentTransactionId;
  String _selectedLabel = 'Normal (Standard)';

  /// Whether the floating control panel is shown over the camera feed.
  /// Toggled by the FAB in [_buildControlsToggle] so the operator can get
  /// an unobstructed view of the full-screen preview on demand.
  bool _controlsExpanded = true;

  /// Completed recordings still awaiting their post-save watermark pass
  /// that have NOT been queued this session (the operator-triggered
  /// backlog tracker; rows keep compression_status='pending' until the
  /// pass runs).
  int _pendingWatermarkCount = 0;

  /// Transaction ids already handed to the watermark worker this session,
  /// by either the post-save chain or the backlog button - prevents
  /// double-queuing the same file.
  final Set<int> _sessionQueuedWatermarkIds = {};

  String _statusBarText = 'Ready';
  Timer? _statusBarTimer;
  Timer? _ticker;
  double _storageUsedMb = 0;

  bool _savingDialogVisible = false;

  /// True once the operator taps the barcode field to type by hand.
  ///
  /// Default (false) is "armed for the scanner": the field is read-only
  /// with a visible cursor, so it shows that a scan will land without
  /// opening an IME connection. Hiding the soft keyboard while keeping a
  /// live connection was tried first and does not work - the cursor shows
  /// but keystrokes never reach the field (verified on device), so the
  /// scan is collected by the focus-independent GlobalBarcodeListener
  /// instead, which is the path that has always worked.
  bool _manualEntry = false;

  /// Whether the soft keyboard was up at the last metrics change, so
  /// [didChangeMetrics] can tell "the keyboard just closed" from "there was
  /// never a keyboard".
  bool _keyboardWasUp = false;

  // --- Interruption state (incoming call / screen off / app switcher) ---

  /// True between backgrounding and the next resume; guards the handlers
  /// against Android's repeated inactive/hidden/paused deliveries.
  bool _backgrounded = false;

  /// Barcode + label of the recording an interruption cut short, so the
  /// operator can resume it with one tap. Null when nothing was
  /// interrupted or the prompt was dismissed.
  String? _interruptedBarcode;
  String? _interruptedLabel;

  /// Saved stretches of a recording that was interrupted and resumed, in
  /// playback order. Android cannot append to a finalized MP4, so each
  /// stretch is its own file; they are joined into one when the operator
  /// finally stops (see [_mergeSegments]).
  ///
  /// Held in memory only. If the app is killed mid-sequence the segments
  /// simply remain individual saved recordings - the behaviour before
  /// merging existed - so nothing is ever lost, it is only un-joined.
  final List<_RecordingSegment> _segments = [];

  @override
  void initState() {
    super.initState();
    _scanQueue = ScanQueue(_processBarcodeInput);
    _refreshWatermarkBacklog();

    // Route scanner-sourced barcodes into the SAME processBarcode path
    // manual entry uses (BAR-02) - no duplicated orchestration.
    widget.barcodeListener.onBarcodeScanned = _handleScannedBarcode;
    // Exactly one input path at a time: with the cursor parked in the
    // barcode field the field collects the scan, so the global handler must
    // not also buffer it.
    // Suppress the global handler only while the operator is typing by
    // hand - then the field owns input. While armed the field is read-only
    // and collects nothing, so the global handler must stay active.
    widget.barcodeListener.suppressWhen = () => _manualEntry;
    // Rebuild when focus changes so the hint text reflects whether the
    // field is armed for the scanner.
    _focusNode.addListener(_onBarcodeFocusChanged);

    // Camera scan feeds that identical path; timeout only pings the status
    // bar. F2 arms without touching the wedge listener (F2 emits no
    // character, so it can't corrupt an in-flight wedge scan buffer).
    widget.cameraScanner.onBarcode = (barcode) {
      _setStatusBar('Camera scan: $barcode');
      _handleScannedBarcode(barcode);
    };
    HardwareKeyboard.instance.addHandler(_handleScanHotkey);

    // Camera reinit + salvage hooks (CAM-04).
    widget.cameraService.onCameraStateChanged = _onCameraStateChanged;
    widget.cameraService.onRecordingSalvaged = _onRecordingSalvaged;

    // Refresh the recent list (status glyphs, backlog count) whenever the
    // watermark worker's queue state changes.
    widget.processingService.queueStatus.addListener(_onWatermarkQueueChanged);

    // Camera failure that could NOT be salvaged - close the orphaned row.
    widget.cameraService.onRecordingLost = _onRecordingLost;

    // 1s refresh: duration ticker + storage used (UI-01/DB-03).
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      _refreshStorageUsed();
      if (mounted) setState(() {});
    });

    // Android lifecycle: stop/save before the OS takes the camera away.
    WidgetsBinding.instance.addObserver(this);
    // Park the cursor in the barcode field straight away so a wedge
    // scanner works without the operator touching the screen first.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _armBarcodeFieldForScanner(),
    );
    unawaited(DeviceScreen.setKeepScreenOn(widget.config.keepScreenAwake));
  }

  void _onBarcodeFocusChanged() {
    if (mounted) setState(() {});
  }

  /// Parks the cursor in the barcode field so a keyboard-wedge scanner's
  /// keystrokes land there, WITHOUT bringing up the soft keyboard.
  ///
  /// The autofocus this replaces was removed in B6 precisely because it
  /// popped the keyboard over the feed. Requesting focus and then hiding
  /// the keyboard keeps the cursor (so the wedge works and the operator can
  /// see where input goes) while leaving the screen clear. Tapping the
  /// field still raises the keyboard normally for manual entry, because
  /// that request comes from the tap rather than from here.
  void _armBarcodeFieldForScanner() {
    if (!mounted) return;
    setState(() => _manualEntry = false);
    // A read-only field opens no IME, so this shows a cursor without the
    // keyboard covering the feed.
    _focusNode.requestFocus();
  }

  /// Switches the field to hand-typed entry after a tap, opening the
  /// keyboard and handing it ownership of keystrokes.
  void _beginManualEntry() {
    if (_manualEntry) return;
    setState(() => _manualEntry = true);
    // Focus has to be re-requested now the field is editable, or no IME
    // connection opens and the keyboard never appears.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  /// F2 arms the camera scan (button-armed mode). Registered as a
  /// top-level HardwareKeyboard handler alongside the wedge listener.
  bool _handleScanHotkey(KeyEvent event) {
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.f2) {
      if (widget.cameraScanner.state.value.armed) {
        _disarmCameraScan();
      } else {
        _armCameraScan();
      }
      return true;
    }
    return false;
  }

  void _armCameraScan() {
    if (widget.cameraService.cameraId == null) {
      _setStatusBar('Camera scan unavailable - camera not ready');
      return;
    }
    widget.cameraScanner.arm();
    _setStatusBar('Camera scan armed - point the barcode at the camera');
  }

  void _disarmCameraScan() {
    widget.cameraScanner.disarm();
    _setStatusBar('Camera scan cancelled');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(DeviceScreen.setKeepScreenOn(false));
    widget.cameraService.onRecordingLost = null;
    HardwareKeyboard.instance.removeHandler(_handleScanHotkey);
    widget.cameraScanner.onBarcode = null;
    widget.barcodeListener.suppressWhen = null;
    _focusNode.removeListener(_onBarcodeFocusChanged);
    _ticker?.cancel();
    _statusBarTimer?.cancel();
    widget.processingService.queueStatus.removeListener(
      _onWatermarkQueueChanged,
    );
    _barcodeController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------
  // App lifecycle (incoming call / screen off / app switcher)
  // ---------------------------------------------------------------------

  /// Re-arms the barcode field for the scanner as soon as the soft
  /// keyboard goes away.
  ///
  /// Tapping the field switches it to hand-typed entry, which suppresses
  /// the [GlobalBarcodeListener] so the operator's keystrokes are not read
  /// twice. Dismissing the keyboard used to leave the field stuck in that
  /// mode: no keyboard on screen, and a wedge scan silently doing nothing.
  /// Closing the keyboard is the operator saying they are done typing, so
  /// the field goes back to scanner-armed - read-only, cursor showing, the
  /// global listener live again.
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final keyboardUp = View.of(context).viewInsets.bottom > 0;
    if (keyboardUp) {
      _keyboardWasUp = true;
      return;
    }
    // Only react to a keyboard that was actually up: _beginManualEntry runs
    // a frame before the IME opens, and without this guard that frame would
    // immediately undo it.
    if (!_keyboardWasUp) return;
    _keyboardWasUp = false;
    if (_manualEntry) _armBarcodeFieldForScanner();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      // On Android `inactive` is delivered from Activity.onPause - i.e. the
      // app genuinely lost the foreground (call screen, recents, another
      // app, screen off). It is the LAST point at which stopVideoRecording
      // can still finalize the file, so the save happens here rather than
      // waiting for `paused`/`hidden`, which arrive after onStop when the
      // camera is already gone.
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        unawaited(_handleAppBackgrounded());
      case AppLifecycleState.resumed:
        unawaited(_handleAppResumed());
    }
  }

  /// Saves any in-progress recording and hands the camera back to the OS.
  /// Runs on the ScanQueue's serialized lane so it can never interleave
  /// with a scan's stop-and-start already in flight.
  Future<void> _handleAppBackgrounded() async {
    if (_backgrounded) return;
    _backgrounded = true;

    await _scanQueue.submitAction(() async {
      final camera = widget.cameraService;
      if (camera.isRecording) {
        // Remember what was recording BEFORE stopping - the service clears
        // its current-recording state as part of the stop.
        _interruptedBarcode = camera.currentBarcode;
        _interruptedLabel = camera.currentLabel;
        try {
          // No saving dialog on this path: the app is already leaving the
          // screen, and showing a modal would only be visible on return.
          final result = await _stopAndSave(
            'interrupted',
            showProgressDialog: false,
          );
          _setStatusBar(
            'Interrupted - saved ${result.filename} (${result.duration}s)',
          );
        } catch (e) {
          // Best effort: the OS may already have torn the camera down.
          _onRecordingLost(
            _interruptedBarcode,
            _interruptedLabel,
            camera.recordingStartTime,
          );
        }
      }
      await camera.releaseForBackground();
    });
  }

  /// Re-opens the camera when the app comes back to the foreground, and
  /// re-applies the keep-awake flag (Android clears window flags across
  /// some backgrounding paths).
  Future<void> _handleAppResumed() async {
    if (!_backgrounded) return;
    _backgrounded = false;

    unawaited(DeviceScreen.setKeepScreenOn(widget.config.keepScreenAwake));
    try {
      await widget.cameraService.restoreFromBackground();
    } catch (e) {
      // The health monitor is running again either way and keeps retrying;
      // the preview shows its "reconnecting" placeholder until it lands.
      _setStatusBar('Camera is reconnecting...');
    }
    if (!widget.config.resumeAfterInterruption) {
      _interruptedBarcode = null;
      _interruptedLabel = null;
    }
    _armBarcodeFieldForScanner();
    if (mounted) setState(() {});
  }

  /// Starts a fresh recording for the barcode an interruption cut short.
  /// This is a NEW file (the saved one is complete and stays as it is) -
  /// it goes through the same scan path as any other barcode, so labels,
  /// the disk guard, and the DB row all behave identically.
  void _resumeInterrupted() {
    final barcode = _interruptedBarcode;
    if (barcode == null) return;
    final label = _interruptedLabel;
    setState(() {
      _interruptedBarcode = null;
      _interruptedLabel = null;
      if (label != null && _kLabelOptions.contains(label)) {
        _selectedLabel = label;
      }
    });
    // _segments is deliberately NOT cleared: the recording this starts is
    // the next stretch of the same logical video, and stopping it joins
    // them all into one file.
    _handleScannedBarcode(barcode);
  }

  /// Dismissing the prompt abandons the resume, so the segments recorded so
  /// far stay as the separate recordings they already are.
  void _dismissInterrupted() {
    setState(() {
      _interruptedBarcode = null;
      _interruptedLabel = null;
      _segments.clear();
    });
  }

  // ---------------------------------------------------------------------
  // Service callbacks
  // ---------------------------------------------------------------------

  void _onCameraStateChanged() {
    if (mounted) setState(() {});
  }

  void _onWatermarkQueueChanged() {
    if (mounted) _refreshWatermarkBacklog();
  }

  Future<void> _onRecordingSalvaged(StopRecordingResult result) async {
    final transactionId = _currentTransactionId;
    if (transactionId != null) {
      await widget.database.completeTransaction(
        transactionId,
        durationSeconds: result.duration,
        fileSizeMb: result.fileSizeMb,
        stopMethod: 'camera_failure',
      );
      _currentTransactionId = null;
    }
    _enqueuePostProcess(result, transactionId);
    if (!mounted) return;
    _setStatusBar('Camera failure - recording saved (${result.duration}s)');
    await _refreshWatermarkBacklog();
  }

  /// The camera died hard enough that the recording could not be stopped
  /// cleanly. The video file is whatever the encoder managed to flush, but
  /// the DB row must not be left open forever - close it out with a
  /// duration measured from the start time and a stop_method that says
  /// what happened, and offer the barcode for a resume.
  void _onRecordingLost(String? barcode, String? label, DateTime? startTime) {
    final transactionId = _currentTransactionId;
    _currentTransactionId = null;
    if (transactionId != null) {
      final duration = startTime == null
          ? 0
          : DateTime.now().difference(startTime).inSeconds;
      unawaited(
        widget.database
            .completeTransaction(
              transactionId,
              durationSeconds: duration,
              fileSizeMb: 0,
              stopMethod: 'interrupted',
            )
            .then((_) => _refreshWatermarkBacklog()),
      );
    }
    if (barcode != null) {
      _interruptedBarcode = barcode;
      _interruptedLabel = label;
    }
    if (mounted) {
      _setStatusBar('Recording interrupted - camera was taken by the system');
    }
  }

  // ---------------------------------------------------------------------
  // Data refresh
  // ---------------------------------------------------------------------

  Future<void> _refreshWatermarkBacklog() async {
    final pending = await widget.database.getPendingWatermarks();
    if (!mounted) return;
    setState(() {
      _pendingWatermarkCount = pending
          .where((t) => !_sessionQueuedWatermarkIds.contains(t.id))
          .length;
    });
  }

  /// Backlog watermarking (operator-triggered): queues every completed
  /// recording still marked compression_status='pending' (e.g. recorded
  /// while watermarking was disabled or the app was killed mid-pass). A
  /// pending row has never been through the post-process pass, so it
  /// cannot be double-watermarked. Rows already queued this session are
  /// skipped so this button and the post-save chain can never double-queue
  /// a file. With watermarking disabled, pending rows are simply marked
  /// done (no encode is needed on mobile - recordings are already at the
  /// configured bitrate).
  Future<void> _watermarkPendingRecordings() async {
    final pending = await widget.database.getPendingWatermarks();
    var queued = 0;
    var missing = 0;
    for (final t in pending) {
      if (_sessionQueuedWatermarkIds.contains(t.id)) continue;
      final path = resolveVideoPath(
        widget.videoStoragePath,
        startTime: t.startTime,
        label: t.label,
        videoFilename: t.videoFilename,
      );
      if (path == null) {
        missing++;
        continue;
      }
      _sessionQueuedWatermarkIds.add(t.id);
      final start = DateTime.tryParse(t.startTime);
      if (widget.config.watermarkEnabled && start != null) {
        unawaited(
          widget.processingService
              .enqueuePostSave(
                PostSaveJob(
                  videoPath: path,
                  barcode: t.barcode,
                  label: t.label,
                  recordingStart: start,
                  // Backlog watermarking only - compression has its own
                  // action in the library and must not silently ride along.
                  crf: kWatermarkOnlyCrf,
                ),
              )
              .then(
                (outcome) => _markPostProcessDone(
                  t.id,
                  outcome == ProcessingOutcome.completed
                      ? 'completed'
                      : 'failed',
                ),
              ),
        );
      } else {
        await _markPostProcessDone(t.id, 'skipped');
      }
      queued++;
    }
    if (!mounted) return;
    _setStatusBar(
      missing > 0
          ? 'Queued $queued recording(s) for watermarking '
                '($missing file(s) not found on disk)'
          : 'Queued $queued recording(s) for watermarking',
    );
    await _refreshWatermarkBacklog();
  }

  /// Records the outcome of a recording's post-save watermark pass.
  /// Compression state is tracked separately, on compression_status.
  Future<void> _markPostProcessDone(
    int transactionId, [
    String status = 'completed',
  ]) async {
    await widget.database.updateWatermarkStatus(transactionId, status);
    if (mounted) await _refreshWatermarkBacklog();
  }

  Future<void> _refreshStorageUsed() async {
    final mb = await widget.database.getTotalStorageUsed();
    if (!mounted) return;
    _storageUsedMb = mb;
  }

  // ---------------------------------------------------------------------
  // Status bar (UI-03)
  // ---------------------------------------------------------------------

  void _setStatusBar(String message) {
    // The interruption path can reach here while the app is being torn
    // down (AppLifecycleState.detached), where setState would throw.
    if (!mounted) return;
    _statusBarTimer?.cancel();
    setState(() => _statusBarText = message);
    _statusBarTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _statusBarText = 'Ready');
    });
  }

  // ---------------------------------------------------------------------
  // Dialogs
  // ---------------------------------------------------------------------

  /// Reclaims root focus after a dialog closes, when the `Focus`-wrapper
  /// fallback is active (see main.dart's `useHardwareKeyboardBarcodeListener`).
  /// No-op when the primary HardwareKeyboard mechanism is in use.
  void _reclaimRootFocus() {
    widget.rootFocusNode?.requestFocus();
  }

  Future<void> _showErrorDialog(String title, String message) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    // Reclaim root focus after the dialog closes so scanning keeps working
    // under the Focus-wrapper fallback (no-op under the primary mechanism).
    _reclaimRootFocus();
  }

  /// Non-dismissible "Saving Recording..." progress dialog (REC-04).
  void _showSavingDialog() {
    if (_savingDialogVisible || !mounted) return;
    _savingDialogVisible = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 20),
              Text('Saving Recording...'),
            ],
          ),
        ),
      ),
    );
  }

  void _closeSavingDialog() {
    if (!_savingDialogVisible || !mounted) return;
    _savingDialogVisible = false;
    Navigator.of(context, rootNavigator: true).pop();
    _reclaimRootFocus();
  }

  // ---------------------------------------------------------------------
  // Disk guard (STO-02)
  // ---------------------------------------------------------------------

  /// Returns true when recording may start. Blocks (dialog) below the
  /// configured floor; warns (status bar) when merely low.
  Future<bool> _checkDiskSpaceForStart() async {
    final freeGb = getFreeSpaceGb(widget.videoStoragePath);
    final status = evaluateDiskSpace(freeGb, minFreeGb: widget.minFreeSpaceGb);
    if (status == DiskSpaceStatus.critical) {
      await _showErrorDialog(
        'Low Disk Space',
        'Cannot start recording: only ${freeGb!.toStringAsFixed(2)} GB free '
            '(minimum ${widget.minFreeSpaceGb.toStringAsFixed(1)} GB). '
            'Free up disk space and try again.',
      );
      return false;
    }
    if (status == DiskSpaceStatus.low) {
      _setStatusBar(
        'Warning: low disk space (${freeGb!.toStringAsFixed(1)} GB free)',
      );
    }
    return true;
  }

  // ---------------------------------------------------------------------
  // Recording orchestration
  // ---------------------------------------------------------------------

  /// Entry point for scanner-sourced barcodes (BAR-01). Populates the same
  /// text field the manual path reads from, then submits through the
  /// identical [_submitBarcode] method.
  void _handleScannedBarcode(String barcode) {
    _barcodeController.text = barcode;
    _submitBarcode();
  }

  /// Submits the barcode field through the serialized [ScanQueue]: a scan
  /// arriving while a save is in progress is queued, not dropped (REC-04).
  ///
  /// Deliberately does NOT refocus the barcode field afterwards - the
  /// wedge scanner feeds barcodes via [GlobalBarcodeListener]'s top-level
  /// hardware-key handler, which works regardless of Flutter focus, so
  /// refocusing here would only pop the soft keyboard open again after
  /// every single scan.
  void _submitBarcode() {
    final raw = _barcodeController.text;
    _barcodeController.clear();

    // Keep the field armed for the next parcel: a wedge scanner sends
    // characters + Enter with no chance to re-tap in between.
    _armBarcodeFieldForScanner();

    if (raw.trim().isEmpty) {
      _showErrorDialog('Input Required', 'Please enter a barcode');
      return;
    }

    unawaited(_scanQueue.submit(raw));
  }

  /// Processes one barcode end-to-end. Runs on the ScanQueue's serialized
  /// lane - never concurrently with another scan or a manual stop.
  Future<void> _processBarcodeInput(String rawBarcode) async {
    final selectedLabel = _selectedLabel;
    final result = widget.barcodeHandler.processBarcode(
      rawBarcode,
      isRecording: widget.cameraService.isRecording,
    );

    if (result.action == BarcodeAction.invalid) {
      await _showErrorDialog(
        'Invalid Barcode',
        'The barcode entered is invalid',
      );
      return;
    }

    try {
      if (result.action == BarcodeAction.start) {
        if (!await _checkDiskSpaceForStart()) return;
        final videoPath = await widget.cameraService.startRecording(
          result.barcode,
          label: selectedLabel,
        );
        _currentTransactionId = await widget.database.createTransaction(
          result.barcode,
          p.basename(videoPath),
          label: selectedLabel,
        );
        _setStatusBar('Recording started: ${result.barcode} ($selectedLabel)');
      } else if (result.action == BarcodeAction.stopAndStart) {
        // Stop MUST complete before the new start begins (sequential,
        // matching ecom-py's process_barcode orchestration).
        final stopResult = await _stopAndSave('barcode');

        if (!await _checkDiskSpaceForStart()) {
          // The previous recording is safely saved; only the new start is
          // blocked.
          return;
        }
        final newVideoPath = await widget.cameraService.startRecording(
          result.barcode,
          label: selectedLabel,
        );
        _currentTransactionId = await widget.database.createTransaction(
          result.barcode,
          p.basename(newVideoPath),
          label: selectedLabel,
        );
        _setStatusBar(
          'Switched to: ${result.barcode} ($selectedLabel) '
          '(Saved: ${stopResult.duration}s)',
        );
      }

      await _refreshWatermarkBacklog();
      if (mounted) setState(() {});
    } catch (e) {
      await _showErrorDialog('Error', 'Failed to process barcode: $e');
    }
  }

  /// Stops the active recording behind the non-dismissible saving dialog,
  /// completes the DB row, and enqueues the post-save watermark job
  /// (non-blocking: the next scan does not wait for FFmpeg).
  Future<StopRecordingResult> _stopAndSave(
    String stopMethod, {
    bool showProgressDialog = true,
  }) async {
    if (showProgressDialog) _showSavingDialog();
    try {
      final stopResult = await widget.cameraService.stopRecording(
        stopMethod: stopMethod,
      );
      final transactionId = _currentTransactionId;
      if (transactionId != null) {
        await widget.database.completeTransaction(
          transactionId,
          durationSeconds: stopResult.duration,
          fileSizeMb: stopResult.fileSizeMb,
          stopMethod: stopMethod,
        );
        _currentTransactionId = null;
      }
      _enqueuePostProcess(stopResult, transactionId);
      _trackSegment(stopMethod, stopResult, transactionId);
      return stopResult;
    } finally {
      if (showProgressDialog) _closeSavingDialog();
    }
  }

  /// Fire-and-forget: queues the single post-save FFmpeg pass that burns
  /// the watermark (never delays the next scan). Unlike the desktop app
  /// there is no mirror flip (the rear camera records unmirrored) and no
  /// compression pass (recordings are already hardware-encoded at the
  /// configured bitrate) - with watermarking off, no encode runs at all
  /// and the row is marked done immediately.
  void _enqueuePostProcess(StopRecordingResult stopResult, int? transactionId) {
    if (transactionId == null) return;

    final watermark = widget.config.watermarkEnabled;
    final compress = widget.config.compressionEnabled;

    _sessionQueuedWatermarkIds.add(transactionId);
    if (!watermark && !compress) {
      // Nothing to run: the recording is already at its final quality.
      unawaited(_markPostProcessDone(transactionId, 'skipped'));
      return;
    }

    // ONE encode covers both. With compression on, its CRF replaces the
    // watermark-only CRF, so turning compression on costs no extra pass.
    final crf = compress ? widget.config.compressionCrf : kWatermarkOnlyCrf;
    final sizeBeforeMb = stopResult.fileSizeMb;

    unawaited(
      widget.processingService
          .enqueuePostSave(
            PostSaveJob(
              videoPath: stopResult.videoPath,
              barcode: stopResult.barcode,
              label: stopResult.label,
              recordingStart: stopResult.startTime,
              watermark: watermark,
              crf: crf,
            ),
          )
          .then(
            (outcome) => _recordPostSaveOutcome(
              transactionId,
              outcome,
              watermarked: watermark,
              compressed: compress,
              videoPath: stopResult.videoPath,
              sizeBeforeMb: sizeBeforeMb,
            ),
          ),
    );
  }

  /// Writes back both statuses after the single post-save encode. The pass
  /// either succeeded for both purposes or for neither, since it is one
  /// FFmpeg run.
  Future<void> _recordPostSaveOutcome(
    int transactionId,
    ProcessingOutcome outcome, {
    required bool watermarked,
    required bool compressed,
    required String videoPath,
    required double sizeBeforeMb,
  }) async {
    final ok = outcome == ProcessingOutcome.completed;

    if (watermarked) {
      await _markPostProcessDone(transactionId, ok ? 'completed' : 'failed');
    } else {
      await _markPostProcessDone(transactionId, 'skipped');
    }

    if (!compressed) return;
    if (!ok) {
      await widget.database.updateCompressionStatus(transactionId, 'failed');
      return;
    }
    await widget.database.completeCompression(
      transactionId,
      originalSizeMb: sizeBeforeMb,
      compressedSizeMb: fileSizeMb(videoPath),
    );
  }

  /// Records a just-saved stretch as a segment, and joins the chain once
  /// the operator ends the recording for real.
  ///
  /// An ordinary recording (no interruption in its history) is left alone -
  /// it is already a single file and needs no join.
  void _trackSegment(
    String stopMethod,
    StopRecordingResult stopResult,
    int? transactionId,
  ) {
    if (transactionId == null) return;
    final interrupted = stopMethod == 'interrupted';
    if (!interrupted && _segments.isEmpty) return;

    _segments.add(
      _RecordingSegment(
        transactionId: transactionId,
        videoPath: stopResult.videoPath,
        durationSeconds: stopResult.duration,
      ),
    );

    // An interruption means more is still to come - wait for the resume.
    if (interrupted) return;

    final chain = List<_RecordingSegment>.of(_segments);
    _segments.clear();
    unawaited(_mergeSegments(chain));
  }

  /// Joins a finished segment chain into the first segment's file and folds
  /// their rows into one, so the library shows a single recording.
  ///
  /// The join is enqueued on the same serialized FFmpeg queue as the
  /// post-save passes and is added after them, so it always runs once every
  /// segment is watermarked and compressed. On failure the segments are
  /// kept as separate recordings rather than lost.
  Future<void> _mergeSegments(List<_RecordingSegment> chain) async {
    if (chain.length < 2) return;
    final first = chain.first;

    final outcome = await widget.processingService.enqueueMerge(
      MergeJob(
        segmentPaths: chain.map((s) => s.videoPath).toList(),
        // The first segment's path keeps the filename the operator's scan
        // produced (its timestamp and barcode).
        outputPath: first.videoPath,
      ),
    );

    if (outcome != ProcessingOutcome.completed) {
      if (mounted) {
        _setStatusBar(
          'Could not join the resumed recording - the parts were kept',
        );
      }
      return;
    }

    await widget.database.applyMergedRecording(
      first.transactionId,
      dropIds: chain.skip(1).map((s) => s.transactionId).toList(),
      totalDurationSeconds: chain.fold<int>(
        0,
        (sum, s) => sum + s.durationSeconds,
      ),
      mergedFileSizeMb: fileSizeMb(first.videoPath),
    );

    if (!mounted) return;
    _setStatusBar('Joined ${chain.length} parts into one recording');
    await _refreshWatermarkBacklog();
    setState(() {});
  }

  Future<void> _manualStop() async {
    if (!widget.cameraService.isRecording) {
      await _showErrorDialog('Not Recording', 'No recording in progress');
      return;
    }

    // Serialize with scans on the same lane so a stop can't interleave
    // with a stop-and-start already in flight.
    await _scanQueue.submitAction(() async {
      if (!widget.cameraService.isRecording) return;
      try {
        final stopResult = await _stopAndSave('manual');
        _setStatusBar(
          'Recording stopped: ${stopResult.duration}s, '
          '${stopResult.fileSizeMb.toStringAsFixed(2)}MB',
        );
        await _refreshWatermarkBacklog();
        if (mounted) setState(() {});
      } catch (e) {
        await _showErrorDialog('Error', 'Failed to stop recording: $e');
      }
    });
  }

  // ---------------------------------------------------------------------
  // Widgets
  // ---------------------------------------------------------------------

  /// Builds the RECORDING overlay (CAM-03). Conditionally rendered - not
  /// always-present-and-hidden - and absent from the widget tree entirely
  /// while idle. Reads filename/label from the CameraService, the single
  /// source of truth for the in-progress recording.
  Widget? _buildRecordingOverlay() {
    final isRecording = widget.cameraService.isRecording;
    final filename = widget.cameraService.currentFilename;
    if (!isRecording || filename == null) return null;

    final label = widget.cameraService.currentLabel ?? '';

    return Positioned(
      // Sits below the floating top bar (title + Search/Settings), which
      // occupies this same top-right corner - stacking on top of it would
      // otherwise visually collide with this chip during recording.
      top: MediaQuery.paddingOf(context).top + 64,
      right: 8 + _landscapePanelInset,
      child: ConstrainedBox(
        // Capped so a long filename/label can't stretch this into a wide
        // block across the top of the feed - it ellipsizes instead.
        constraints: const BoxConstraints(maxWidth: 260),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: Colors.red,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                margin: const EdgeInsets.only(right: 6),
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                ),
              ),
              Flexible(
                child: Text(
                  'RECORDING: $filename [$label]',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Opens a full-screen child route (Search/Settings) with the global
  /// scanner callback suspended, so a scan on the child screen cannot start
  /// a recording behind it. Restores routing + root focus + rebuilds on
  /// return (the camera may have been reinitialized by Settings).
  Future<void> _openChildScreen(Widget screen) async {
    widget.barcodeListener.onBarcodeScanned = (_) {};
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (context) => screen));
    widget.barcodeListener.onBarcodeScanned = _handleScannedBarcode;
    _reclaimRootFocus();
    unawaited(DeviceScreen.setKeepScreenOn(widget.config.keepScreenAwake));
    _armBarcodeFieldForScanner();
    if (mounted) setState(() {});
  }

  void _openSearch() {
    _openChildScreen(
      SearchScreen(
        // The RESOLVED root recordings are actually written to (may have
        // fallen back to app-private storage, see storage_root.dart) - not
        // widget.config.videoStoragePath, the originally configured path,
        // which is where Search would otherwise look for files that were
        // actually saved elsewhere.
        database: widget.database,
        videoStoragePath: widget.videoStoragePath,
        processingService: widget.processingService,
        config: widget.config,
      ),
    );
  }

  void _openSettings() {
    _openChildScreen(
      SettingsScreen(
        settingsManager: widget.config.settingsManager,
        cameraService: widget.cameraService,
        database: widget.database,
        resolvedVideoRoot: widget.videoStoragePath,
      ),
    );
  }

  /// Full-screen camera feed (CAM-01/CAM-02): fills the entire available
  /// space, cropping (never distorting) the feed to cover it - the camera
  /// plugin only exposes a "contain" box (an [AspectRatio]-sized child), so
  /// an oversized child sized to the correct aspect ratio is clipped via
  /// [OverflowBox] to get "cover" behavior instead of letterboxing or
  /// stretching. Shows a reconnecting placeholder while the camera is
  /// unavailable (CAM-04).
  Widget _buildPreviewArea() {
    if (!widget.cameraService.isCameraHealthy) {
      return ColoredBox(
        color: Colors.black,
        child: const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.videocam_off, color: Colors.white54, size: 48),
              SizedBox(height: 12),
              Text(
                'Camera unavailable - reconnecting...',
                style: TextStyle(color: Colors.white70),
              ),
            ],
          ),
        ),
      );
    }

    // The camera plugin reports width/height in the sensor's native
    // (landscape) orientation regardless of how the phone is held, so it
    // must be inverted for this portrait-locked app or the box is sized
    // wrong. (The camera_android_camerax/CameraX implementation had a
    // native bug where the live preview rendered rotated specifically while
    // actively recording - matching upstream flutter/flutter#163857 - fixed
    // by switching to the legacy Camera2-based camera_android
    // implementation in pubspec.yaml; see CameraService.init's
    // lockCaptureOrientation call for the still-relevant orientation-
    // determinism piece of that investigation.)
    // The plugin always reports width/height in the sensor's native
    // (landscape) frame, whichever way the phone is held, so the ratio has
    // to be inverted for a portrait-locked app and left alone for a
    // landscape-locked one. Getting this wrong stretches the feed.
    final rawAspectRatio = widget.cameraService.aspectRatio;
    final landscapeRatio = rawAspectRatio > 1
        ? rawAspectRatio
        : 1 / rawAspectRatio;
    final previewAspectRatio =
        widget.config.appOrientation.invertsPreviewAspectRatio
        ? 1 / landscapeRatio
        : landscapeRatio;

    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          final screenAspectRatio = size.width / size.height;
          // Whichever dimension the preview is "narrower" on relative to
          // the screen is stretched to fill it; the other overflows and is
          // clipped below - cropping the feed instead of squishing it.
          // Cover-fill in both orientations: the feed scales up until it
          // fills its area and the overflow is clipped. A screen and a
          // sensor are different shapes, so filling every pixel means
          // cropping some of the frame - that is the deliberate choice
          // here, because a letterboxed feed with black bands reads as
          // broken on a station display. Contain was tried and rejected.
          final matchWidth = screenAspectRatio > previewAspectRatio;
          final childWidth = matchWidth
              ? size.width
              : size.height * previewAspectRatio;
          final childHeight = matchWidth
              ? size.width / previewAspectRatio
              : size.height;

          return ClipRect(
            child: Center(
              child: OverflowBox(
                maxWidth: childWidth,
                maxHeight: childHeight,
                child: SizedBox(
                  width: childWidth,
                  height: childHeight,
                  child: widget.cameraService.buildPreview(),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Floating top bar (title + Search/Settings) over a dark scrim so the
  /// icons stay legible against a bright feed - there is no opaque AppBar
  /// in the whole-screen-preview design to anchor them to.
  Widget _buildTopBar() {
    // The scrim runs the full width, but its CONTENT stops short of the
    // landscape control panel. Ending the scrim itself at the panel drew a
    // hard vertical seam down the top of the feed - it read as the screen
    // being split in half - while the buttons still have to stop short of
    // the panel or they end up underneath it and unreachable.
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Container(
        padding: EdgeInsets.fromLTRB(
          12,
          MediaQuery.paddingOf(context).top + 8,
          12 + _landscapePanelInset,
          32,
        ),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.black54, Colors.transparent],
          ),
        ),
        child: Row(
          children: [
            const Expanded(
              child: Text(
                'Ecom Video Tracker',
                style: TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                  fontSize: 18,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            _overlayIconButton(Icons.search, 'Search Recordings', _openSearch),
            const SizedBox(width: 4),
            _overlayIconButton(Icons.settings, 'Settings', _openSettings),
          ],
        ),
      ),
    );
  }

  Widget _overlayIconButton(
    IconData icon,
    String tooltip,
    VoidCallback onPressed,
  ) {
    return Material(
      color: Colors.black38,
      shape: const CircleBorder(),
      child: IconButton(
        icon: Icon(icon, color: Colors.white),
        tooltip: tooltip,
        onPressed: onPressed,
      ),
    );
  }

  /// Transient status toast (UI-03): floats over the feed and auto-clears
  /// via [_setStatusBar]'s existing 5s timer - there is no fixed bottom bar
  /// left to anchor it to in the whole-screen-preview design.
  Widget? _buildStatusToast() {
    if (_statusBarText == 'Ready') return null;
    // Sits below the interruption banner when one is up, so the two do not
    // stack on top of each other in the same slot.
    final bannerVisible =
        _interruptedBarcode != null && !widget.cameraService.isRecording;
    return Positioned(
      top: MediaQuery.paddingOf(context).top + (bannerVisible ? 120 : 56),
      left: 12,
      right: 12 + _landscapePanelInset,
      child: Material(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(
            _statusBarText,
            style: const TextStyle(color: Colors.white),
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }

  /// Banner shown after an interruption (incoming call, app switcher,
  /// screen off) saved a recording early. Resume starts a NEW recording
  /// for the same barcode - the interrupted file is complete and keeps its
  /// own row; this is not a "continue writing to that file" (Android gives
  /// no way to reopen a finalized MP4 for appending).
  Widget? _buildInterruptedBanner() {
    final barcode = _interruptedBarcode;
    if (barcode == null || widget.cameraService.isRecording) return null;

    return Positioned(
      left: 12,
      right: 12 + _landscapePanelInset,
      top: MediaQuery.paddingOf(context).top + 56,
      child: Material(
        color: Colors.orange.shade900,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Row(
            children: [
              const Icon(
                Icons.pause_circle_filled,
                color: Colors.white,
                size: 20,
              ),
              const SizedBox(width: 8),
              // The barcode is the part the operator needs to read, so it
              // gets the space: the explanation is short enough to fit
              // beside it on a phone-width banner.
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      barcode,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const Text(
                      'Interrupted - saved',
                      style: TextStyle(color: Colors.white70, fontSize: 11),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              TextButton(
                onPressed: _resumeInterrupted,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: const Text('Resume'),
              ),
              IconButton(
                onPressed: _dismissInterrupted,
                tooltip: 'Dismiss',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, color: Colors.white70, size: 20),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// FAB that shows/hides [_buildControlPanel], so the operator can get an
  /// unobstructed view of the full-screen feed on demand.
  Widget? _buildControlsToggle() {
    // Only while collapsed: when the panel is open it covers this corner,
    // and the FAB would sit on top of the Stop button - the one control
    // that must never be hard to hit. The panel's own drag handle
    // collapses it.
    if (_controlsExpanded) return null;
    return Positioned(
      right: 16,
      // Rises above the soft keyboard (viewInsets.bottom) instead of being
      // covered by it - the Scaffold itself doesn't resize
      // (resizeToAvoidBottomInset: false keeps the feed full-screen), so
      // only this floating overlay needs to react to the keyboard.
      bottom:
          16 +
          MediaQuery.paddingOf(context).bottom +
          MediaQuery.viewInsetsOf(context).bottom,
      child: FloatingActionButton(
        heroTag: 'controlsToggle',
        tooltip: _controlsExpanded ? 'Hide controls' : 'Show controls',
        onPressed: () => setState(() => _controlsExpanded = !_controlsExpanded),
        child: Icon(_controlsExpanded ? Icons.expand_more : Icons.tune),
      ),
    );
  }

  String _formatDuration() {
    final start = widget.cameraService.recordingStartTime;
    if (start == null || !widget.cameraService.isRecording) return '00:00';
    final elapsed = DateTime.now().difference(start).inSeconds;
    final mins = (elapsed ~/ 60).toString().padLeft(2, '0');
    final secs = (elapsed % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  /// Floating control panel: Video Label + barcode entry + Stop/Scan
  /// buttons, plus a condensed status line (recording state, MM:SS
  /// duration, storage used (DB-03), and the live watermark queue via
  /// [ProcessingStatusIndicator]) - the recording overlay on the preview
  /// already shows the filename/label, so this only adds duration/storage.
  /// Toggled by [_buildControlsToggle].
  Widget _buildControlPanel() {
    final isRecording = widget.cameraService.isRecording;
    final filename = widget.cameraService.currentFilename;
    final scheme = Theme.of(context).colorScheme;
    final landscape = widget.config.appOrientation == AppOrientation.landscape;

    final panel = Container(
      // Landscape: a side column, because a full-width sheet across the
      // bottom of a 16:9 screen would cover most of the feed. Portrait: the
      // bottom sheet, unchanged.
      margin: landscape
          ? const EdgeInsets.fromLTRB(0, 8, 8, 8)
          : const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
            color: Colors.black38,
            blurRadius: 16,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Padding(
        padding: landscape
            ? const EdgeInsets.fromLTRB(12, 0, 12, 12)
            : const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: landscape
            ? SingleChildScrollView(
                child: _buildControlPanelBody(
                  isRecording: isRecording,
                  filename: filename,
                  scheme: scheme,
                  landscape: landscape,
                ),
              )
            : _buildControlPanelBody(
                isRecording: isRecording,
                filename: filename,
                scheme: scheme,
                landscape: landscape,
              ),
      ),
    );

    if (landscape) {
      return Positioned(
        right: 0,
        top: 0,
        // Shrink above the soft keyboard rather than letting it cover the
        // panel's buttons. viewInsets is animated by the framework over the
        // keyboard's own animation, so the panel glides instead of being
        // abruptly clipped - matching how the portrait panel lifts. The
        // feed is untouched, so nothing else on screen reflows.
        bottom: MediaQuery.viewInsetsOf(context).bottom,
        width: _kLandscapePanelWidth,
        child: SafeArea(
          left: false,
          // Hug the content instead of stretching to the full height the
          // Positioned allows: a full-height card reads as half the screen
          // being chrome, when the controls only need a few rows. The
          // SingleChildScrollView inside still takes over once the content
          // is taller than the screen (backlog row, long status lines).
          child: Align(alignment: Alignment.centerRight, child: panel),
        ),
      );
    }

    return Positioned(
      left: 0,
      right: 0,
      // Rises above the soft keyboard instead of being covered by it - see
      // the matching comment on _buildControlsToggle.
      bottom: MediaQuery.viewInsetsOf(context).bottom,
      child: SafeArea(top: false, child: panel),
    );
  }

  /// Width of the landscape side panel.
  ///
  /// 240 originally overflowed by 62 physical pixels (~21dp at 3x) because
  /// the barcode field and the submit button shared one row; moving Submit
  /// onto its own full-width row removed that constraint, so the panel no
  /// longer needs 280. 220 was tried and clipped the Scan and Stop labels
  /// onto two lines; 240 keeps every label on one line while still giving
  /// the feed clearly the larger share of the screen.
  static const double _kLandscapePanelWidth = 240;

  /// Horizontal padding for the Scan/Stop buttons. Tight in landscape,
  /// where the two of them share the narrow side panel; the Material
  /// default everywhere else.
  static EdgeInsets? _buttonPadding(bool landscape) =>
      landscape ? const EdgeInsets.symmetric(horizontal: 4) : null;

  /// How much of the right edge the side panel occupies, so the feed and
  /// the overlays can stop short of it instead of running underneath.
  /// Zero in portrait, and zero while the panel is collapsed.
  double get _landscapePanelInset =>
      widget.config.appOrientation == AppOrientation.landscape &&
          _controlsExpanded
      ? _kLandscapePanelWidth
      : 0;

  Widget _buildControlPanelBody({
    required bool isRecording,
    required String? filename,
    required ColorScheme scheme,
    required bool landscape,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Collapse handle - tapping it hides the panel, same as
        // the toggle FAB.
        Center(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _controlsExpanded = false),
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.symmetric(vertical: 8),
              decoration: BoxDecoration(
                color: scheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
        Row(
          children: [
            Icon(
              isRecording ? Icons.fiber_manual_record : Icons.check_circle,
              size: 14,
              color: isRecording ? _kDangerColor : _kSuccessColor,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                isRecording
                    ? '${filename ?? 'Recording'} · ${_formatDuration()}'
                    : 'Idle',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: isRecording ? _kDangerColor : null,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${_storageUsedMb.toStringAsFixed(0)} MB',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        // While recording the panel shrinks to just what the operator needs
        // for the next parcel - status, the barcode field, and Stop - so the
        // feed stays as visible as possible. The queue readout, the
        // watermark backlog and the label picker are all idle-time concerns.
        if (!isRecording) ...[
          const SizedBox(height: 6),
          ProcessingStatusIndicator(service: widget.processingService),
        ],
        // Backlog tracker: older recordings whose post-save
        // watermark pass never ran (app killed mid-pass, watermark
        // disabled, ...).
        if (!isRecording && _pendingWatermarkCount > 0) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: Text(
                  '$_pendingWatermarkCount recording(s) not watermarked',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Colors.orange.shade800,
                  ),
                ),
              ),
              TextButton(
                onPressed: _watermarkPendingRecordings,
                child: const Text('Watermark All'),
              ),
            ],
          ),
        ],
        if (!isRecording) const SizedBox(height: 10),
        if (!isRecording)
          DropdownButtonFormField<String>(
            initialValue: _selectedLabel,
            isDense: true,
            // Without this the widest option sets the minimum width and
            // overflows the narrow landscape panel.
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Video Label',
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
            items: _kLabelOptions
                .map(
                  (label) => DropdownMenuItem(value: label, child: Text(label)),
                )
                .toList(),
            onChanged: (value) {
              if (value != null) setState(() => _selectedLabel = value);
            },
          ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _barcodeController,
                focusNode: _focusNode,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  isDense: true,
                  // Tighter while recording: the panel is stripped back so
                  // the feed stays visible between parcels.
                  contentPadding: isRecording
                      ? const EdgeInsets.symmetric(horizontal: 10, vertical: 8)
                      : null,
                  // Says whether the field is armed, so the operator knows
                  // a scan will land without tapping anything.
                  hintText: _manualEntry
                      ? 'Type barcode'
                      : 'Ready - scan next parcel',
                ),
                style: isRecording ? const TextStyle(fontSize: 14) : null,
                // Armed: read-only so no keyboard appears, but the cursor
                // is forced on so the operator can see it is listening.
                readOnly: !_manualEntry,
                showCursor: true,
                onTap: _beginManualEntry,
                onSubmitted: (_) => _submitBarcode(),
              ),
            ),
            // A fixed-size button cannot share a row this narrow - at both
            // 240dp and 280dp it overflowed the landscape panel. Below the
            // field it fits at any width.
            if (!landscape) const SizedBox(width: 8),
            if (!landscape)
              IconButton.filled(
                onPressed: _submitBarcode,
                tooltip: 'Submit Barcode',
                icon: const Icon(Icons.check),
              ),
          ],
        ),
        if (landscape) ...[
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _submitBarcode,
              icon: const Icon(Icons.check),
              label: const Text(
                'Submit',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            // Camera scan (button-armed): shows a countdown while
            // the scan window is open. F2 is the keyboard
            // equivalent. Hidden while recording so Stop gets the
            // full width and is impossible to mis-tap.
            if (!isRecording)
              Expanded(
                child: ValueListenableBuilder<CameraScanState>(
                  valueListenable: widget.cameraScanner.state,
                  builder: (context, scan, _) {
                    return FilledButton.tonalIcon(
                      icon: Icon(
                        scan.armed ? Icons.stop_circle : Icons.photo_camera,
                      ),
                      onPressed: scan.armed
                          ? _disarmCameraScan
                          : _armCameraScan,
                      style: FilledButton.styleFrom(
                        // Two buttons share ~200dp in the landscape side
                        // panel, and the default 24dp horizontal padding
                        // eats enough of that to ellipsize a four-letter
                        // label once the operator has a large system font
                        // scale. Trimming the padding keeps the words
                        // readable without widening the panel.
                        padding: _buttonPadding(landscape),
                        backgroundColor: scan.armed
                            ? _kDangerColor.withValues(alpha: 0.1)
                            : null,
                        foregroundColor: scan.armed ? _kDangerColor : null,
                      ),
                      label: Text(
                        scan.armed ? 'Scanning...' : 'Scan',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  },
                ),
              ),
            if (!isRecording) const SizedBox(width: 8),
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(
                  padding: _buttonPadding(landscape),
                  backgroundColor: _kDangerColor,
                  foregroundColor: Colors.white,
                ),
                onPressed: isRecording ? _manualStop : null,
                child: const Text(
                  'Stop',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        // Scanner-first workflow: barcodes arrive from a Bluetooth HID gun
        // or the camera scan, so the soft keyboard is rare - keep the feed
        // stable instead of resizing under it.
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // The feed always covers the entire screen, in both
            // orientations. In landscape the control panel floats ON TOP of
            // it as a translucent card rather than the feed stopping short
            // of the panel - stopping short left the panel sitting in its
            // own black box, with visible black bands above and below it.
            // The overlays (top bar, chips, banners) still inset by
            // _landscapePanelInset so they stay readable beside the panel;
            // only the feed runs underneath.
            Positioned.fill(child: _buildPreviewArea()),
            ?_buildRecordingOverlay(),
            _buildTopBar(),
            ?_buildInterruptedBanner(),
            ?_buildStatusToast(),
            if (_controlsExpanded) _buildControlPanel(),
            ?_buildControlsToggle(),
          ],
        ),
      ),
    );
  }
}

/// One saved stretch of a recording that was interrupted and resumed.
class _RecordingSegment {
  const _RecordingSegment({
    required this.transactionId,
    required this.videoPath,
    required this.durationSeconds,
  });

  /// The row created when this stretch started recording. The first
  /// segment's row survives the merge; the rest are deleted.
  final int transactionId;

  /// The saved file for this stretch.
  final String videoPath;

  /// Wall-clock length of this stretch, summed to get the merged total.
  final int durationSeconds;
}
