# Flutter Ecom Video Tracker - Design Spec

## Overview

Port the existing Python (Tkinter + Flask) Ecom Video Tracker to Flutter, targeting mobile (iOS/Android) and desktop (Windows/macOS/Linux). Single codebase with adaptive UI. No game scanner. The standalone `add_watermark.py` post-hoc video rotation/watermarking tool is out of scope for this port.

## Architecture

**Approach:** Monorepo with shared core + platform-adaptive UI (Approach A).

**State management:** Riverpod for dependency injection and reactive state.

**Layers:**
- Services — platform logic (camera, FFmpeg, file I/O)
- Providers (Riverpod) — state management, business logic
- Features — UI screens and widgets

## Project Structure

```
ecom_video_tracker/
├── lib/
│   ├── main.dart
│   ├── app.dart
│   ├── core/
│   │   ├── config/
│   │   │   └── app_constants.dart
│   │   ├── database/
│   │   │   ├── app_database.dart        # Drift database definition
│   │   │   ├── tables.dart              # Table definitions
│   │   │   └── daos/
│   │   │       └── transaction_dao.dart
│   │   ├── models/
│   │   │   ├── transaction.dart
│   │   │   ├── compression_job.dart
│   │   │   └── app_settings.dart
│   │   └── services/
│   │       ├── camera_service.dart       # Abstract + platform implementations
│   │       ├── camera_mobile.dart        # Mobile camera (camera package)
│   │       ├── camera_desktop.dart       # Desktop camera (opencv_dart / camera_platform_interface)
│   │       ├── compression_service.dart
│   │       ├── barcode_service.dart
│   │       ├── settings_service.dart
│   │       ├── watermark_service.dart
│   │       ├── storage_service.dart
│   │       └── logging_service.dart
│   ├── features/
│   │   ├── recording/
│   │   │   ├── recording_screen.dart
│   │   │   ├── recording_provider.dart
│   │   │   └── widgets/
│   │   │       ├── camera_preview_widget.dart
│   │   │       ├── barcode_input_widget.dart
│   │   │       ├── recording_controls_widget.dart
│   │   │       └── recording_indicator_widget.dart
│   │   ├── search/
│   │   │   ├── search_screen.dart
│   │   │   ├── search_provider.dart
│   │   │   └── widgets/
│   │   │       ├── search_filters_widget.dart
│   │   │       └── search_results_widget.dart
│   │   ├── settings/
│   │   │   ├── settings_screen.dart
│   │   │   ├── settings_provider.dart
│   │   │   └── widgets/
│   │   │       ├── video_settings_tab.dart
│   │   │       ├── camera_settings_tab.dart
│   │   │       ├── storage_settings_tab.dart
│   │   │       └── compression_settings_tab.dart
│   │   ├── compression/
│   │   │   ├── compression_screen.dart
│   │   │   ├── compression_provider.dart
│   │   │   └── widgets/
│   │   │       ├── compression_queue_widget.dart
│   │   │       └── bulk_compressor_widget.dart  # Desktop only
│   │   └── dashboard/
│   │       ├── dashboard_screen.dart
│   │       ├── dashboard_provider.dart
│   │       └── widgets/
│   │           ├── stats_card_widget.dart
│   │           └── recent_recordings_widget.dart
│   └── shared/
│       ├── widgets/
│       │   ├── adaptive_scaffold.dart
│       │   └── platform_aware_widget.dart
│       ├── theme/
│       │   └── app_theme.dart
│       └── utils/
│           ├── date_utils.dart
│           └── file_utils.dart
├── assets/
├── test/
└── pubspec.yaml
```

## Data Layer

### Database (Drift/SQLite)

Initial schema version = 1. All future schema changes must use Drift's `onUpgrade` migration strategy with `dart run drift_dev schema dump` before changes.

```dart
class Transactions extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get barcode => text()();
  TextColumn get videoFilename => text()();
  DateTimeColumn get startTime => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get endTime => dateTime().nullable()();
  IntColumn get durationSeconds => integer().nullable()();
  RealColumn get fileSizeMb => real().nullable()();
  TextColumn get stopMethod => text().nullable()();
  TextColumn get label => text().withDefault(const Constant('Normal (Standard)'))();
  TextColumn get compressionStatus => text().withDefault(const Constant('pending'))();
  RealColumn get compressedFileSizeMb => real().nullable()();
  RealColumn get compressionRatio => real().nullable()();
  TextColumn get compressedFilename => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}
```

Note: `startTime` is set when recording begins (via DAO logic, not the DB default). `createdAt` is the row-insertion timestamp. `advancedSearch` filters on `createdAt`, not `startTime` — matching the Python behavior.

### DAO Methods

- `createTransaction(barcode, videoFilename, label)` → returns transaction ID
- `completeTransaction(id, durationSeconds, fileSizeMb, stopMethod)`
- `getRecentTransactions(limit)` → List<Transaction>
- `getTransaction(id)` → Transaction?
- `advancedSearch(barcode?, startDate?, endDate?, label?, sortBy, sortOrder, limit, offset)` → SearchResult{results, total}
  - Valid `sortBy` values: `createdAt`, `barcode`, `durationSeconds`, `fileSizeMb`, `label`, `id`
  - Implementation must validate `sortBy` against this allowlist before passing to Drift
- `updateCompressionStatus(id, status, compressedFileSizeMb?, compressionRatio?, compressedFilename?)`
- `getPendingCompressions()` → List<Transaction>
- `getTotalStorageUsed()` → double (MB) — sums `compressedFileSizeMb` where compression completed and original deleted, otherwise sums `fileSizeMb`

### Settings Model

```dart
class AppSettings {
  VideoSettings video;        // resolutionWidth, resolutionHeight, fps, codec
  CameraSettings camera;      // index, autoExposure, exposure, gain, brightness
  StorageSettings storage;    // videoPath, databasePath
  CompressionSettings compression; // enabled, codec, crf, preset, deleteOriginal, priority, overwriteExisting
}
```

Persisted via JSON file using `dart:io` + `path_provider` (same approach as current `settings.json`).

## Features

### Recording (core feature)

- Live camera preview using platform-specific camera service (see Camera Strategy below)
- Text field for barcode input — continuous workflow with three barcode actions:
  - `start`: Begin new recording (when not currently recording)
  - `stop_and_start`: Stop current recording, immediately start new one (when already recording)
  - Prefix-based overrides: barcodes starting with `START_` force start, `STOP_` force stop (matching Python `config.BARCODE_START_PREFIX` / `BARCODE_STOP_PREFIX`)
- Recording indicator overlay (red dot + duration timer)
- Watermark overlay: timestamp (top-left), label (top-right), barcode (bottom-left)
- Label selector: "Normal (Standard)", "Return and Refund Unboxing", "Return Parcel Unboxing"
- Videos saved to `videos/YYYY-MM-DD/{label_folder}/YYYYMMDD_HHMMSS_BARCODE.mp4`
- Auto-queues completed recordings for compression
- **Actual FPS tracking:** `CameraService` must measure real frame delivery rate using a rolling window (last 30 frames). The measured FPS (clamped to 10-60 range) is used when writing the video file, not solely the configured FPS. This ensures correct playback speed.
- **Camera error recovery:** `CameraService` must implement automatic reconnection on camera failure — after consecutive read failures, attempt to dispose and reinitialize the camera with exponential backoff (min 5s cooldown). Log failures and surface error state to the UI.

### Search

- Barcode text filter (partial match, case-insensitive)
- Date range picker
- Label filter dropdown
- Sort by: date, barcode, duration, file size (ASC/DESC)
- Paginated results as cards: filename, duration, size, compression status

### Compression

- Background queue processing using isolates
- Mobile: `ffmpeg_kit_flutter_new` for H.264/H.265
- Desktop: Spawns `ffmpeg` process via `Process.run`
- Settings: codec (h264/h265), CRF (18-35), preset (ultrafast to veryslow), delete original toggle, overwrite existing toggle
- Desktop includes bulk compressor tab: add files/folders, batch compress with progress, overwrite existing toggle

### Settings

- Tabbed UI: Video, Camera, Storage, Compression
- Video: resolution dropdown, FPS, codec
- Camera: device selector, auto-exposure toggle, manual exposure/gain/brightness sliders
- Storage: video path, database path (desktop: configurable, mobile: app documents)
- Compression: enable/disable, codec, CRF, preset, delete original, process priority, overwrite existing
- Changes persist immediately, camera restarts when camera settings change

### Dashboard

- Total recordings count
- Total storage used (MB/GB) — accurate accounting for compressed files
- Recent recordings (last 10)
- Compression queue status (pending/processing count)
- Quick-start recording button

### Logging

- `logging_service.dart` wraps the `logger` package with file output
- Writes to app documents directory (configurable path removed — just uses a standard `logs/` subdirectory)
- Log rotation by date
- Log level configurable in debug builds

## Camera Strategy

The `camera` package only supports mobile (iOS/Android). Desktop requires a separate approach.

**Architecture:** Abstract `CameraService` interface with two implementations:
- `CameraMobileService` — uses the `camera` Flutter package for iOS/Android
- `CameraDesktopService` — uses `opencv_dart` (Dart FFI bindings to OpenCV) for Windows/macOS/Linux, which mirrors the Python app's OpenCV usage and provides webcam enumeration, capture, and configuration

The service is selected at runtime via `Platform.isAndroid || Platform.isIOS` checks in the Riverpod provider.

Both implementations expose the same interface:
- `initialize(cameraIndex)`, `dispose()`
- `getPreviewWidget()` → Widget (CameraPreview on mobile, Texture-based on desktop)
- `startRecording()`, `stopRecording()` → video file path
- `getAvailableCameras()` → List<CameraInfo>
- `applyExposureSettings(auto, exposure, gain, brightness)`
- `getActualFps()` → double (measured rolling average)

## Platform Differences

| Feature | Mobile (iOS/Android) | Desktop (Win/macOS/Linux) |
|---|---|---|
| Camera | `camera` package, rear default | `opencv_dart`, webcam dropdown |
| Barcode input | On-screen keyboard or BT scanner | USB scanner / keyboard input |
| File storage | App documents directory | Configurable path |
| Exposure controls | Auto/manual toggle only | Full sliders (exposure, gain, brightness) |
| Bulk compressor | Not included | Full tab in compression screen |
| Navigation | Bottom nav bar | Side navigation rail |
| Layout breakpoint | Stacked (camera top, controls below) | Split view (camera left, controls right) |
| FFmpeg | `ffmpeg_kit_flutter_new` | Spawns ffmpeg process |

## UI Theme

- Primary color: `#667AEA` (purple, matching current app)
- Material 3 with `ColorScheme.fromSeed`
- Dark mode support
- Card-based design
- Adaptive layout switching at 600px width breakpoint

## Navigation (go_router)

- `/` → Dashboard
- `/record` → Recording screen
- `/search` → Search screen
- `/compression` → Compression queue (+ bulk compressor tab on desktop)
- `/settings` → Settings tabs

## Key Packages

```yaml
dependencies:
  flutter_riverpod: ^2.6.0
  riverpod_annotation: ^2.6.0
  drift: ^2.22.0
  sqlite3_flutter_libs: ^0.5.28
  camera: ^0.11.0                    # Mobile only (iOS/Android)
  opencv_dart: ^1.3.0                # Desktop only (Win/macOS/Linux)
  ffmpeg_kit_flutter_new: ^6.0.0     # Mobile only (community fork, replaces discontinued ffmpeg_kit_flutter)
  go_router: ^14.6.0
  path_provider: ^2.1.0
  path: ^1.9.0
  intl: ^0.19.0
  logger: ^2.5.0

dev_dependencies:
  drift_dev: ^2.22.0                 # Must match drift version
  build_runner: ^2.4.0
  riverpod_generator: ^2.6.0
```

## Agent Team Assignment (4 Sonnet agents)

### Agent 1: Core & Data Layer
- Project scaffolding (`flutter create`, pubspec.yaml with all dependencies, full directory structure)
- Drift database setup (schema with `schemaVersion = 1`, DAOs with validated sortBy, migrations strategy)
- Models (Transaction, AppSettings with all sub-models, CompressionJob)
- Settings service (JSON file persistence via dart:io + path_provider)
- Storage service (path management, file organization by date/label)
- Logging service (logger package with file output)
- App theme (`#667AEA` purple, Material 3, dark mode) and constants

### Agent 2: Recording Feature
- Camera service (abstract interface + mobile implementation using `camera` package + desktop implementation using `opencv_dart`)
- Actual FPS tracking with rolling window measurement
- Camera error recovery with exponential backoff reconnection
- Barcode service (validation, three actions: start/stop_and_start/prefix overrides with START_/STOP_ prefixes)
- Watermark service (timestamp + label + barcode overlay on frames)
- Recording screen UI (camera preview, barcode input, label selector, controls, recording indicator)
- Recording provider (Riverpod state management)

### Agent 3: Search & Dashboard
- Search screen UI (filters: barcode text, date range picker, label dropdown, sort options)
- Search provider (advanced search with validated sortBy, pagination)
- Dashboard screen UI (stats cards, recent recordings list, compression queue status, quick-start button)
- Dashboard provider (aggregate stats from database with accurate storage accounting)
- Adaptive scaffold (bottom nav for mobile at <600px, side rail for desktop)
- Navigation setup (go_router with all 5 routes)

### Agent 4: Compression Feature + Settings
- Compression service (mobile: `ffmpeg_kit_flutter_new`, desktop: FFmpeg process spawn)
- Compression queue with background isolate processing
- Compression screen UI (queue list with status, bulk compressor tab on desktop with add files/folders/overwrite toggle)
- Compression provider (queue state management)
- Settings screen UI (tabbed: video, camera, storage, compression — all fields including overwrite existing)
- Settings provider (load/save/apply with camera restart on camera setting changes)
