/// Settings Manager - application configuration with JSON persistence.
///
/// Derived from ecom-py/settings_manager.py, but the key set is the MOBILE
/// one: categories are video/camera/storage/app, deep-merged with any
/// on-disk `settings.json` on load and saved back as human-editable
/// indented JSON. SET-07/SET-08.
///
/// Desktop-only keys carried over from the Windows/Python app (the Flask
/// web server, the FFmpeg compression pass, OpenCV exposure/gain/brightness
/// knobs, the fourcc video codec, and the camera *index*) do nothing on
/// Android - nothing reads them - so they are pruned from settings.json on
/// load; see [legacyDesktopKeys]. Unknown keys the app does not own are
/// still preserved untouched.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'logger.dart';

/// Manages application settings with JSON file persistence.
class SettingsManager {
  /// Loads settings immediately from [settingsFilePath] (deep-merged over
  /// defaults). [logger] is optional because the settings file is read
  /// before the log path is known (matching ecom-py, where settings_manager
  /// logs via a module logger configured later).
  SettingsManager(this.settingsFilePath, {Logger? logger}) : _logger = logger {
    _settings = loadSettings();
  }

  /// Full defaults for the Android app. Every key here is read by
  /// something: there are no parity-only placeholders.
  static const Map<String, Map<String, Object?>> defaultSettings = {
    'video': {
      'resolution_width': 1280,
      'resolution_height': 720,
      'fps': 30,
      // Recording bitrate cap (kbit/s) handed to the camera's hardware
      // encoder. Without it the phone writes a much larger file than a
      // packing-station clip needs.
      'recording_bitrate_kbps': 6000,
      // Burn the timestamp/label/barcode watermark into saved videos; off
      // skips the drawtext pass entirely (no re-encode runs at all).
      'watermark_enabled': true,
    },
    'camera': {
      // 'back' or 'front'. Stored as a facing rather than an index because
      // Android's camera enumeration order is device-specific.
      'facing': 'back',
    },
    'storage': {
      // Public Movies collection: gallery-visible, USB-copyable, survives
      // app uninstall. main.dart write-probes this at startup and falls
      // back to the app-private 'videos' dir when it isn't writable.
      'video_path': '/storage/emulated/0/Movies/EcomTracker',
      'database_path': 'database.db',
      'log_path': 'logs',
      // Free-space floor (GB) checked before each recording start (STO-02).
      'min_free_space_gb': 1.0,
    },
    'compression': {
      // Opt-in: re-encode recordings smaller. Off by default - the app
      // records at the configured bitrate and only ever watermarks.
      'enabled': false,
      // x264 Constant Rate Factor behind the three quality presets:
      // 23 = High quality, 28 = Balanced, 32 = Small. Higher = smaller.
      'crf': 28,
    },
    'app': {
      // Hold the display awake while the app is in the foreground. Without
      // it the system display timeout pauses the activity, Android revokes
      // camera access, and an in-progress recording dies.
      'keep_screen_awake': true,
      // After an interruption (incoming call, screen off) offer a one-tap
      // "resume" that starts a fresh recording for the same barcode.
      'resume_after_interruption': true,
      // 'portrait' (handheld scanning station) or 'landscape' (phone in a
      // stand, or driving an external monitor, which is landscape).
      'orientation': 'portrait',
    },
  };

  /// Keys written by the desktop/Python app that have no effect on Android.
  /// Removed from settings.json on load so the file reflects what the app
  /// actually honors. A whole category is dropped when its value is null.
  static const Map<String, List<String>?> legacyDesktopKeys = {
    // The desktop compressor's process-priority, container and
    // delete-original knobs have no mobile equivalent: FFmpeg runs
    // in-process and the compressed file always replaces the original.
    // 'enabled' and 'crf' ARE used and must not be pruned.
    'compression': ['codec', 'preset', 'delete_original', 'priority'],
    // OpenCV/Media-Foundation capture knobs and the fourcc codec: the
    // camera plugin exposes none of them.
    'video': ['codec'],
    'camera': ['index', 'auto_exposure', 'exposure', 'gain', 'brightness'],
    // Flask web server: there is no web UI in the mobile app.
    'app': ['flask_host', 'flask_port', 'debug_mode'],
  };

  /// Full path of the settings.json file this manager reads/writes.
  final String settingsFilePath;

  final Logger? _logger;

  late Map<String, dynamic> _settings;

  /// Loads settings from the JSON file, deep-merged over defaults; returns
  /// a fresh copy of the defaults when the file is missing or malformed
  /// (malformed settings.json must never crash startup).
  Map<String, dynamic> loadSettings() {
    final file = File(settingsFilePath);
    if (file.existsSync()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          final settings = _copyDefaults();
          deepMerge(settings, decoded);
          final pruned = pruneLegacyDesktopKeys(settings);
          if (pruned > 0) {
            _logger?.info(
              'Dropped $pruned desktop-only setting(s) that do not apply '
              'on Android',
            );
          }
          _logger?.info('Settings loaded from $settingsFilePath');
          return settings;
        }
        _logger?.error('Error loading settings: not a JSON object, '
            'using defaults');
        return _copyDefaults();
      } catch (e) {
        _logger?.error('Error loading settings: $e, using defaults');
        return _copyDefaults();
      }
    }
    _logger?.info('Settings file not found, using defaults');
    return _copyDefaults();
  }

  /// Saves current settings to the JSON file as human-editable indented
  /// JSON (matching ecom-py's json.dump(..., indent=4)). Returns false on
  /// failure instead of throwing.
  bool saveSettings() {
    try {
      const encoder = JsonEncoder.withIndent('    ');
      File(settingsFilePath).writeAsStringSync(encoder.convert(_settings));
      _logger?.info('Settings saved to $settingsFilePath');
      return true;
    } catch (e) {
      _logger?.error('Error saving settings: $e');
      return false;
    }
  }

  /// Gets a specific setting value.
  Object? get(String category, String key, [Object? defaultValue]) {
    final cat = _settings[category];
    if (cat is Map) {
      return cat.containsKey(key) ? cat[key] : defaultValue;
    }
    return defaultValue;
  }

  /// Sets a specific setting value.
  void set(String category, String key, Object? value) {
    final cat = _settings.putIfAbsent(category, () => <String, dynamic>{});
    (cat as Map)[key] = value;
  }

  /// Returns a copy of all settings.
  Map<String, dynamic> getAll() => _deepCopy(_settings);

  /// Updates an entire category of settings (merging over existing keys).
  void updateCategory(String category, Map<String, Object?> data) {
    final existing = _settings[category];
    if (existing is Map) {
      existing.addAll(data);
    } else {
      _settings[category] = Map<String, Object?>.from(data);
    }
  }

  /// Resets all settings to defaults (in-memory only, matching ecom-py's
  /// reset_to_defaults - callers decide whether to save afterwards).
  void resetToDefaults() {
    _settings = _copyDefaults();
    _logger?.info('Settings reset to defaults');
  }

  /// Recursively merges [updates] into [base]: nested maps merge key-wise,
  /// scalar values in [updates] overwrite (exact port of ecom-py's
  /// _deep_merge).
  static void deepMerge(Map<String, dynamic> base, Map<String, dynamic> updates) {
    for (final entry in updates.entries) {
      final existing = base[entry.key];
      final value = entry.value;
      if (existing is Map<String, dynamic> && value is Map<String, dynamic>) {
        deepMerge(existing, value);
      } else if (existing is Map && value is Map) {
        final target = Map<String, dynamic>.from(existing);
        deepMerge(target, Map<String, dynamic>.from(value));
        base[entry.key] = target;
      } else {
        base[entry.key] = value;
      }
    }
  }

  /// Strips every key in [legacyDesktopKeys] from [settings] in place and
  /// returns how many were removed. Keys the app does not own (anything
  /// outside that list) are deliberately left alone.
  static int pruneLegacyDesktopKeys(Map<String, dynamic> settings) {
    var removed = 0;
    for (final entry in legacyDesktopKeys.entries) {
      final keys = entry.value;
      if (keys == null) {
        if (settings.remove(entry.key) != null) removed++;
        continue;
      }
      final category = settings[entry.key];
      if (category is! Map) continue;
      for (final key in keys) {
        if (category.containsKey(key)) {
          category.remove(key);
          removed++;
        }
      }
    }
    return removed;
  }

  static Map<String, dynamic> _copyDefaults() => _deepCopy(defaultSettings);

  static Map<String, dynamic> _deepCopy(Map source) {
    final copy = <String, dynamic>{};
    for (final entry in source.entries) {
      final value = entry.value;
      copy[entry.key as String] = value is Map ? _deepCopy(value) : value;
    }
    return copy;
  }

  // Convenience methods for specific settings (naming mirrors ecom-py's
  // get_video_fps/get_camera_index/... pattern).

  /// Gets video resolution as (width, height).
  (int, int) getVideoResolution() {
    return (
      (get('video', 'resolution_width', 1280) as num).toInt(),
      (get('video', 'resolution_height', 720) as num).toInt(),
    );
  }

  /// Sets video resolution.
  void setVideoResolution(int width, int height) {
    set('video', 'resolution_width', width);
    set('video', 'resolution_height', height);
  }

  /// Gets video FPS.
  int getVideoFps() => (get('video', 'fps', 30) as num).toInt();

  /// Gets the camera facing ('back' or 'front') as the stored string.
  String getCameraFacing() => get('camera', 'facing', 'back') as String? ?? 'back';

  /// Whether the display is held awake while the app is in the foreground.
  bool getKeepScreenAwake() =>
      get('app', 'keep_screen_awake', true) as bool? ?? true;

  /// Whether to offer a one-tap resume after an interrupted recording.
  bool getResumeAfterInterruption() =>
      get('app', 'resume_after_interruption', true) as bool? ?? true;

  /// Screen orientation the app locks itself to ('portrait'/'landscape').
  String getAppOrientation() =>
      get('app', 'orientation', 'portrait') as String? ?? 'portrait';

  /// Whether each new recording is compressed as part of the post-save
  /// pass.
  bool getCompressionEnabled() =>
      get('compression', 'enabled', false) as bool? ?? false;

  /// x264 CRF behind the quality presets (23/28/32).
  int getCompressionCrf() =>
      (get('compression', 'crf', 28) as num?)?.toInt() ?? 28;

  /// Gets video storage path (normalized for OS, possibly relative).
  String getVideoStoragePath() {
    final path = get('storage', 'video_path', 'videos') as String?;
    return (path == null || path.isEmpty) ? 'videos' : p.normalize(path);
  }

  /// Gets database path (normalized for OS, possibly relative).
  String getDatabasePath() {
    final path = get('storage', 'database_path', 'database.db') as String?;
    return (path == null || path.isEmpty) ? 'database.db' : p.normalize(path);
  }

  /// Gets log path (normalized for OS, possibly relative).
  String getLogPath() {
    final path = get('storage', 'log_path', 'logs') as String?;
    return (path == null || path.isEmpty) ? 'logs' : p.normalize(path);
  }
}
