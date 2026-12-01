/// Settings Screen - tabbed settings editor (SET-02..05, SET-07, SET-08).
///
/// Mobile settings only. Every control here maps to a key something
/// actually reads on Android; the desktop app's Flask/compression/OpenCV
/// capture knobs and the fourcc codec picker were removed along with their
/// settings.json keys (see SettingsManager.legacyDesktopKeys), because the
/// camera plugin exposes none of them and no compression pass runs on
/// mobile.
///
/// Save & Apply persists through SettingsManager and, when a
/// capture-affecting value changed, reinitializes the camera behind a
/// progress dialog (SET-08).
library;

import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../core/app_orientation.dart';
import '../core/camera_service.dart';
import '../core/database.dart';
import '../core/device_screen.dart';
import '../core/settings_manager.dart';
import '../core/video_processing_service.dart';

/// Resolution presets. These map 1:1 onto the camera plugin's
/// [ResolutionPreset] ladder (480p/720p/1080p/2160p) - offering values in
/// between (e.g. 1440p) would be a lie, since two of them would resolve to
/// the same preset.
const List<(String, int, int)> kResolutionPresets = [
  ('640x480 (SD)', 640, 480),
  ('1280x720 (HD)', 1280, 720),
  ('1920x1080 (Full HD)', 1920, 1080),
  ('3840x2160 (4K)', 3840, 2160),
];

/// FPS options, matching SettingsDialog.FPS_OPTIONS (SET-02).
const List<int> kFpsOptions = [15, 24, 30, 60];

/// Recording bitrate options in kbit/s (0 = let the phone's encoder pick,
/// which produces much larger files). Caps the hardware encoder so
/// recordings are small straight out of the camera.
const List<(String, int)> kBitrateOptions = [
  ('2 Mbit/s (smallest)', 2000),
  ('4 Mbit/s', 4000),
  ('6 Mbit/s (recommended)', 6000),
  ('8 Mbit/s', 8000),
  ('12 Mbit/s', 12000),
  ('Camera default (largest)', 0),
];

/// The public Movies collection - gallery-visible, USB-copyable, and it
/// survives an app uninstall. Matches SettingsManager's storage default.
const String kPublicVideoPath = '/storage/emulated/0/Movies/EcomTracker';

/// App-private storage, stored relative so Config resolves it against the
/// app documents dir. Always writable, but invisible to the gallery and
/// deleted with the app.
const String kPrivateVideoPath = 'videos';

/// Where recordings are written.
enum VideoLocation { gallery, appPrivate, custom }

/// Classifies a stored `storage.video_path` into one of the two offered
/// choices, or [VideoLocation.custom] for a hand-edited settings.json value
/// (which the UI then leaves untouched rather than silently rewriting).
VideoLocation videoLocationFor(String path) {
  final normalized = path.trim();
  if (normalized == kPublicVideoPath) return VideoLocation.gallery;
  if (normalized == kPrivateVideoPath || normalized.isEmpty) {
    return VideoLocation.appPrivate;
  }
  return VideoLocation.custom;
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.settingsManager,
    required this.cameraService,
    required this.database,
    this.resolvedVideoRoot,
  });

  final SettingsManager settingsManager;
  final CameraService cameraService;

  /// For the Storage tab's Backup/Clear actions. The database file itself
  /// always lives beside the application (database.db) and is not
  /// user-relocatable.
  final AppDatabase database;

  /// The folder recordings are ACTUALLY being written to this session -
  /// which may be the app-private fallback rather than the configured
  /// path, if the public Movies collection was not writable at startup
  /// (see storage_root.dart). Shown read-only so the operator can tell the
  /// two apart.
  final String? resolvedVideoRoot;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  // --- Video tab state ---
  late String _resolutionPreset;
  late int _fps;
  late int _bitrateKbps;
  late bool _watermarkEnabled;
  late bool _compressionEnabled;
  late CompressionQuality _compressionQuality;

  // --- Camera tab state ---
  List<CameraDescription> _cameras = [];
  bool _loadingCameras = true;
  late CameraFacing _facing;

  // --- Storage tab state ---
  late VideoLocation _videoLocation;
  late String _customVideoPath;

  // --- Device tab state ---
  late bool _keepScreenAwake;
  late bool _resumeAfterInterruption;
  late AppOrientation _orientation;
  late final AppOrientation _originalOrientation;

  // Snapshot of capture-affecting values at open time, for deciding
  // whether Save & Apply must reinitialize the camera (SET-08).
  late final CameraFacing _originalFacing;
  late final String _originalResolutionPreset;
  late final int _originalFps;
  late final int _originalBitrateKbps;

  @override
  void initState() {
    super.initState();
    final sm = widget.settingsManager;

    final (width, height) = sm.getVideoResolution();
    _resolutionPreset = presetNameFor(width, height);
    _fps = kFpsOptions.contains(sm.getVideoFps()) ? sm.getVideoFps() : 30;
    final storedBitrate =
        (sm.get('video', 'recording_bitrate_kbps', 6000)! as num).toInt();
    _bitrateKbps = kBitrateOptions.any((o) => o.$2 == storedBitrate)
        ? storedBitrate
        : 6000;
    _watermarkEnabled = sm.get('video', 'watermark_enabled', true)! as bool;
    _compressionEnabled = sm.getCompressionEnabled();
    _compressionQuality = CompressionQuality.forCrf(sm.getCompressionCrf());

    _facing = CameraFacing.fromName(sm.getCameraFacing());

    _customVideoPath = sm.get('storage', 'video_path') as String? ?? '';
    // iOS has a single storage location (the app's own folder), so there
    // is nothing to choose and Save writes the relative private path.
    _videoLocation = _isIOS
        ? VideoLocation.appPrivate
        : videoLocationFor(_customVideoPath);

    _keepScreenAwake = sm.getKeepScreenAwake();
    _resumeAfterInterruption = sm.getResumeAfterInterruption();
    _orientation = AppOrientation.fromName(sm.getAppOrientation());
    _originalOrientation = _orientation;

    _originalFacing = _facing;
    _originalResolutionPreset = _resolutionPreset;
    _originalFps = _fps;
    _originalBitrateKbps = _bitrateKbps;

    _loadCameras();
  }

  static String presetNameFor(int width, int height) {
    for (final (name, w, h) in kResolutionPresets) {
      if (w == width && h == height) return name;
    }
    return '1280x720 (HD)';
  }

  (int, int) get _selectedResolution {
    for (final (name, w, h) in kResolutionPresets) {
      if (name == _resolutionPreset) return (w, h);
    }
    return (1280, 720);
  }

  /// iOS apps can only write inside their own container: no public Movies
  /// folder, and no meaningful custom path.
  bool get _isIOS => defaultTargetPlatform == TargetPlatform.iOS;

  String get _selectedVideoPath => switch (_videoLocation) {
    VideoLocation.gallery => kPublicVideoPath,
    VideoLocation.appPrivate => kPrivateVideoPath,
    VideoLocation.custom => _customVideoPath,
  };

  /// Android's camera list is fixed for the life of the device, so this
  /// runs once at open time - there is no "refresh" to do (that button was
  /// a desktop leftover, where a USB webcam can be plugged in mid-session).
  Future<void> _loadCameras() async {
    List<CameraDescription> cameras;
    try {
      cameras = await CameraService.listCameras();
    } catch (_) {
      cameras = [];
    }
    if (!mounted) return;
    setState(() {
      _cameras = cameras;
      _loadingCameras = false;
    });
  }

  bool _hasFacing(CameraFacing facing) =>
      _cameras.any((c) => c.lensDirection == facing.lensDirection);

  // --- Tabs ---

  /// One-press quality presets (Video tab). They only fill the form fields
  /// - Save & Apply still confirms and applies, so a mis-press is
  /// reversible with Cancel.
  void _applyQuickPreset({
    required String name,
    required String resolutionPreset,
    required int fps,
    required int bitrateKbps,
  }) {
    setState(() {
      _resolutionPreset = resolutionPreset;
      _fps = fps;
      _bitrateKbps = bitrateKbps;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text("$name preset loaded - press Save & Apply to use it"),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Widget _buildQuickPresets() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Quick presets:',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.tonalIcon(
              icon: const Icon(Icons.battery_saver),
              label: const Text('Save space'),
              onPressed: () => _applyQuickPreset(
                name: 'Save space',
                resolutionPreset: '1280x720 (HD)',
                fps: 30,
                bitrateKbps: 4000,
              ),
            ),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.balance),
              label: const Text('Balanced'),
              onPressed: () => _applyQuickPreset(
                name: 'Balanced',
                resolutionPreset: '1280x720 (HD)',
                fps: 30,
                bitrateKbps: 6000,
              ),
            ),
            FilledButton.tonalIcon(
              icon: const Icon(Icons.high_quality),
              label: const Text('High quality'),
              onPressed: () => _applyQuickPreset(
                name: 'High quality',
                resolutionPreset: '1920x1080 (Full HD)',
                fps: 30,
                bitrateKbps: 8000,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          'Save space: 720p, 30 FPS, 4 Mbit/s - use this on an older phone '
          'or when storage is tight.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const Divider(height: 24),
      ],
    );
  }

  Widget _buildVideoTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildQuickPresets(),
        DropdownButtonFormField<String>(
          // Keyed by value so quick presets refresh the displayed selection
          // (a FormField ignores a changed initialValue on rebuild).
          key: ValueKey('resolution-$_resolutionPreset'),
          initialValue: _resolutionPreset,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Resolution',
            border: OutlineInputBorder(),
          ),
          items: [
            for (final (name, _, _) in kResolutionPresets)
              DropdownMenuItem(value: name, child: Text(name)),
          ],
          onChanged: (value) =>
              setState(() => _resolutionPreset = value ?? _resolutionPreset),
        ),
        const SizedBox(height: 4),
        Text(
          'The phone records at the nearest mode its camera supports. Not '
          'every phone offers 4K on the front camera.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<int>(
          key: ValueKey('bitrate-$_bitrateKbps'),
          initialValue: _bitrateKbps,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Recording Bitrate',
            border: OutlineInputBorder(),
          ),
          items: [
            for (final (name, kbps) in kBitrateOptions)
              DropdownMenuItem(value: kbps, child: Text(name)),
          ],
          onChanged: (value) =>
              setState(() => _bitrateKbps = value ?? _bitrateKbps),
        ),
        const SizedBox(height: 4),
        Text(
          'Caps the phone\'s hardware encoder, so recordings are small '
          'straight from the camera. At 6 Mbit/s an hour of video is '
          '~2.7 GB. There is no separate compression step on mobile.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 16),
        const Text(
          'FPS (Frames Per Second):',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SegmentedButton<int>(
          segments: [
            for (final fps in kFpsOptions)
              ButtonSegment(value: fps, label: Text('$fps')),
          ],
          selected: {_fps},
          showSelectedIcon: false,
          onSelectionChanged: (selection) =>
              setState(() => _fps = selection.first),
        ),
        const Divider(height: 32),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Burn watermark into videos'),
          subtitle: const Text(
            'Timestamp, label, and barcode overlaid on the saved file '
            '(runs in the background after each recording saves)',
          ),
          value: _watermarkEnabled,
          onChanged: (v) => setState(() => _watermarkEnabled = v),
        ),
        Text(
          'FFmpeg is built into the app, so no external install is needed.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const Divider(height: 32),
        ..._buildCompressionSection(),
      ],
    );
  }

  /// Compression controls (Video tab). Deliberately placed directly under
  /// the watermark switch, because the two share ONE encode: with the
  /// watermark on, turning compression on costs no extra processing time,
  /// it only changes the quality that pass targets.
  List<Widget> _buildCompressionSection() {
    return [
      const Text('Compression', style: TextStyle(fontWeight: FontWeight.bold)),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Compress videos automatically after recording'),
        subtitle: Text(
          _watermarkEnabled
              ? 'Free: the watermark pass already re-encodes each '
                    'recording, so this only changes the quality it targets.'
              : 'Adds one background encode per recording.',
        ),
        value: _compressionEnabled,
        onChanged: (v) => setState(() => _compressionEnabled = v),
      ),
      const SizedBox(height: 8),
      const Text('Quality:', style: TextStyle(fontWeight: FontWeight.bold)),
      RadioGroup<CompressionQuality>(
        groupValue: _compressionQuality,
        onChanged: (v) => setState(() => _compressionQuality = v!),
        child: Column(
          children: [
            for (final q in CompressionQuality.values)
              RadioListTile<CompressionQuality>(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: q,
                title: Text(q.label),
                subtitle: Text(q.savingHint),
              ),
          ],
        ),
      ),
      const SizedBox(height: 4),
      Text(
        'Compressed videos replace the originals. Already-recorded videos '
        'are not touched - use Compress in the video library for those.',
        style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
      ),
    ];
  }

  Widget _buildCameraTab() {
    // The facing choice never depends on enumeration succeeding, so the
    // control renders immediately and only the informational line below
    // waits for availableCameras().
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Record with:',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SegmentedButton<CameraFacing>(
          segments: [
            for (final facing in CameraFacing.values)
              ButtonSegment(
                value: facing,
                icon: Icon(
                  facing == CameraFacing.front
                      ? Icons.photo_camera_front
                      : Icons.photo_camera_back,
                ),
                label: Text('${facing.displayName} camera'),
                // Only disable a facing this phone genuinely lacks; when
                // enumeration failed entirely, leave both selectable
                // rather than locking the operator out of the setting.
                enabled: _cameras.isEmpty || _hasFacing(facing),
              ),
          ],
          selected: {_facing},
          showSelectedIcon: false,
          onSelectionChanged: (selection) =>
              setState(() => _facing = selection.first),
        ),
        const SizedBox(height: 8),
        Text(switch ((_loadingCameras, _cameras.isEmpty)) {
          (true, _) => 'Checking which cameras this device has...',
          (false, true) => 'No cameras detected on this device.',
          (false, false) =>
            'Detected ${_cameras.length} camera(s): '
                '${_cameras.map((c) => c.lensDirection.name).toSet().join(", ")}. '
                'The back camera is the usual choice for a packing '
                'station - it faces the parcel while you read the screen.',
        }, style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
      ],
    );
  }

  Widget _buildStorageTab() {
    final resolved = widget.resolvedVideoRoot;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_isIOS) ...[
          const Text(
            'Recordings are saved on this iPhone:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Open the Files app > On My iPhone > Ecom Tracker > videos to '
            'browse, copy or AirDrop them, or connect the phone to a '
            'computer. Deleting the app deletes its recordings - copy them '
            'off first.',
          ),
        ] else ...[
          const Text(
            'Save recordings to:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          RadioGroup<VideoLocation>(
            groupValue: _videoLocation,
            onChanged: (v) => setState(() => _videoLocation = v!),
            child: Column(
              children: [
                const RadioListTile<VideoLocation>(
                  contentPadding: EdgeInsets.zero,
                  value: VideoLocation.gallery,
                  title: Text('Phone storage (Movies/EcomTracker)'),
                  subtitle: Text(
                    'Visible in the gallery and over USB, and survives '
                    'uninstalling the app. Some phones do not allow this - '
                    'the app falls back to private storage automatically.',
                  ),
                ),
                const RadioListTile<VideoLocation>(
                  contentPadding: EdgeInsets.zero,
                  value: VideoLocation.appPrivate,
                  title: Text('App-private storage'),
                  subtitle: Text(
                    'Always writable, but hidden from the gallery and DELETED '
                    'if the app is uninstalled. Use Search to open or share '
                    'videos.',
                  ),
                ),
                // Only offered when settings.json already holds a hand-edited
                // path, so selecting it keeps that path rather than the UI
                // silently rewriting it.
                if (_videoLocation == VideoLocation.custom)
                  RadioListTile<VideoLocation>(
                    contentPadding: EdgeInsets.zero,
                    value: VideoLocation.custom,
                    title: const Text('Custom path (from settings.json)'),
                    subtitle: Text(_customVideoPath),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            'Changing this takes effect after the app is restarted; '
            'recordings already saved stay where they are.',
            style: TextStyle(
              fontSize: 11,
              fontStyle: FontStyle.italic,
              color: Colors.grey.shade600,
            ),
          ),
        ],
        if (resolved != null) ...[
          const SizedBox(height: 12),
          const Text(
            'Currently writing to:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          SelectableText(
            resolved,
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          ),
        ],
        const Divider(height: 32),
        const Text('Database:', style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(
          'The transaction database and the app log are kept in private '
          'app storage and cannot be moved.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const SizedBox(height: 12),
        // Stacked, not side-by-side: both labels together don't fit a
        // phone-width Row without overflowing.
        OutlinedButton.icon(
          onPressed: _backupDatabase,
          icon: const Icon(Icons.save_alt),
          label: const Text('Backup Database...'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _clearDatabase,
          icon: const Icon(Icons.delete_forever),
          style: OutlinedButton.styleFrom(foregroundColor: Colors.red),
          label: const Text('Clear Database...'),
        ),
      ],
    );
  }

  /// Phone-specific behavior that has no desktop equivalent: the display
  /// timeout and what happens when a call takes the app away mid-recording.
  Widget _buildDeviceTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Screen orientation',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        SegmentedButton<AppOrientation>(
          segments: [
            for (final o in AppOrientation.values)
              ButtonSegment(
                value: o,
                icon: Icon(
                  o == AppOrientation.landscape
                      ? Icons.stay_current_landscape
                      : Icons.stay_current_portrait,
                ),
                label: Text(o.displayName),
              ),
          ],
          selected: {_orientation},
          showSelectedIcon: false,
          onSelectionChanged: (s) => setState(() => _orientation = s.first),
        ),
        const SizedBox(height: 8),
        Text(
          'Portrait suits a handheld station. Landscape suits a phone in a '
          'stand, and is required to fill an external monitor - a portrait '
          'app gets shown in a narrow strip in the middle of a landscape '
          'screen.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
        const Divider(height: 24),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Keep the screen awake'),
          subtitle: const Text(
            'Stops the phone\'s display timeout while this app is open. '
            'Without it the screen sleeps, the system takes the camera away, '
            'and the recording stops.',
          ),
          value: _keepScreenAwake,
          onChanged: (v) => setState(() => _keepScreenAwake = v),
        ),
        const Divider(height: 24),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Offer to resume after an interruption'),
          subtitle: const Text(
            'When a call or the app switcher interrupts a recording, the '
            'video is saved and a Resume button appears to start a new '
            'recording for the same barcode.',
          ),
          value: _resumeAfterInterruption,
          onChanged: (v) => setState(() => _resumeAfterInterruption = v),
        ),
        const SizedBox(height: 16),
        Text(
          'The phone does not let an app hold the camera once another app '
          'takes over the screen, so an incoming call always ends the '
          'current recording. The app finishes writing the file and closes '
          'its record first, so nothing is lost or left unplayable.',
          style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
        ),
      ],
    );
  }

  /// Backup Database: checkpoint + copy database.db to a temp file, then
  /// hand it to the Android share sheet (Drive, email, nearby PC, ...) -
  /// the mobile equivalent of the desktop "save as" backup.
  Future<void> _backupDatabase() async {
    final now = DateTime.now();
    final stamp =
        '${now.year.toString().padLeft(4, '0')}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}';

    try {
      final backupPath = p.join(
        Directory.systemTemp.path,
        'database_backup_$stamp.db',
      );
      await widget.database.backupTo(backupPath);
      await Share.shareXFiles([
        XFile(backupPath),
      ], subject: 'Ecom Video Tracker database backup');
    } catch (e) {
      await _showInfoDialog('Backup Failed', 'Could not back up database: $e');
    }
  }

  /// Clear Database: deletes every transaction record after an explicit
  /// confirmation. Video files on disk are not touched.
  Future<void> _clearDatabase() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear Database'),
        content: const Text(
          'This permanently deletes ALL transaction records.\n\n'
          'Video files on disk are NOT deleted, but they will no longer '
          'appear in Search or Recent Recordings.\n\n'
          'Consider making a backup first. Continue?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Clear Database'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final removed = await widget.database.clearAllTransactions();
      await _showInfoDialog(
        'Database Cleared',
        '$removed transaction record(s) deleted.',
      );
    } catch (e) {
      await _showInfoDialog('Error', 'Could not clear database: $e');
    }
  }

  // --- Buttons ---

  /// Reset to Defaults: confirm, reset the in-memory settings, close the
  /// screen (matching the reference, which does not persist the reset -
  /// Save & Apply afterwards writes it to disk).
  Future<void> _resetDefaults() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset Settings'),
        content: const Text('Reset all settings to default values?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('No'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Yes'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    widget.settingsManager.resetToDefaults();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Settings Reset'),
        content: const Text('Settings have been reset to defaults.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    if (mounted) Navigator.of(context).pop();
  }

  /// Save & Apply (SET-08): persist all tab values through SettingsManager;
  /// when capture-affecting settings changed, reinitialize the camera
  /// asynchronously behind a non-dismissible progress dialog.
  Future<void> _saveSettings() async {
    final sm = widget.settingsManager;
    final (width, height) = _selectedResolution;

    sm.updateCategory('video', {
      'resolution_width': width,
      'resolution_height': height,
      'fps': _fps,
      'recording_bitrate_kbps': _bitrateKbps,
      'watermark_enabled': _watermarkEnabled,
    });
    sm.updateCategory('compression', {
      'enabled': _compressionEnabled,
      'crf': _compressionQuality.crf,
    });
    sm.updateCategory('camera', {'facing': _facing.name});
    // database_path / log_path are deliberately not written: both are
    // fixed in private app storage on Android.
    sm.updateCategory('storage', {'video_path': _selectedVideoPath});
    sm.updateCategory('app', {
      'keep_screen_awake': _keepScreenAwake,
      'resume_after_interruption': _resumeAfterInterruption,
      'orientation': _orientation.name,
    });

    if (!sm.saveSettings()) {
      await _showInfoDialog('Error', 'Failed to save settings');
      return;
    }

    // Applies immediately - no restart, no camera restart needed.
    await DeviceScreen.setKeepScreenOn(_keepScreenAwake);

    if (_orientation != _originalOrientation) {
      // Rotate the running app immediately, and keep the camera's capture
      // orientation in step so saved files are not rotated.
      await SystemChrome.setPreferredOrientations(
        _orientation.preferredOrientations,
      );
      widget.cameraService.captureOrientation = _orientation.captureOrientation;
    }

    final captureAffecting =
        _facing != _originalFacing ||
        _resolutionPreset != _originalResolutionPreset ||
        _fps != _originalFps ||
        _bitrateKbps != _originalBitrateKbps ||
        // The camera has to be reopened for a new capture orientation.
        _orientation != _originalOrientation;

    if (captureAffecting) {
      final error = await _reinitializeCameraWithProgress(width, height);
      if (!mounted) return;
      if (error == null) {
        await _showInfoDialog(
          'Settings Saved',
          'Settings saved and camera restarted.',
        );
      } else {
        await _showInfoDialog(
          'Settings Saved',
          'Settings saved but the camera did not restart yet.\n\n'
              'Error: $error\n\n'
              'The app keeps retrying in the background with the new settings; '
              'the preview should return within a few seconds. If it does not, '
              'restart the application.',
        );
      }
    } else {
      await _showInfoDialog('Settings Saved', 'Settings saved.');
    }

    if (mounted) Navigator.of(context).pop(true);
  }

  /// Runs the async camera reinit behind a non-dismissible progress dialog.
  /// Returns null on success, or the error message.
  Future<String?> _reinitializeCameraWithProgress(int width, int height) async {
    // Non-dismissible progress dialog (the SET-08 progress requirement).
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text('Applying Settings'),
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 16),
              Expanded(child: Text('Restarting camera...\nPlease wait...')),
            ],
          ),
        ),
      ),
    );

    String? error;
    try {
      await widget.cameraService.reinitialize(
        _facing,
        resolutionPreset: resolutionPresetFor(width, height),
        fps: _fps,
        videoBitrate: _bitrateKbps > 0 ? _bitrateKbps * 1000 : null,
      );
    } catch (e) {
      error = '$e';
    }

    if (mounted) {
      Navigator.of(context, rootNavigator: true).pop(); // close progress
    }
    return error;
  }

  Future<void> _showInfoDialog(String title, String message) async {
    if (!mounted) return;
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
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Settings'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Video'),
              Tab(text: 'Camera'),
              Tab(text: 'Storage'),
              Tab(text: 'Device'),
            ],
          ),
        ),
        body: Column(
          children: [
            Expanded(
              child: TabBarView(
                children: [
                  _buildVideoTab(),
                  _buildCameraTab(),
                  _buildStorageTab(),
                  _buildDeviceTab(),
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _resetDefaults,
                      child: const Text('Reset to Defaults'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Cancel'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton(
                      onPressed: _saveSettings,
                      child: const Text('Save & Apply'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
