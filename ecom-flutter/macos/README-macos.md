# macOS build notes

The macOS target of Ecom Video Tracker. Windows remains the primary
deployment platform; this target exists so the same app can run on a Mac
packing station, and everything platform-specific is isolated behind
`lib/core/camera_backend.dart` and the shims listed below.

**A macOS binary can only be produced on a Mac** — `flutter build macos`
needs Xcode; there is no cross-compile from Linux or Windows.

## Prerequisites on the Mac

| Requirement | Notes |
|---|---|
| macOS 10.15+ | `MACOSX_DEPLOYMENT_TARGET = 10.15`, which is also camera_macos' floor |
| Xcode + command line tools | `xcode-select --install`, then run Xcode once to accept the licence |
| CocoaPods | `sudo gem install cocoapods` (Flutter's macOS plugins are pods) |
| Flutter 3.41.6+ | Matches the Windows/Linux dev boxes |
| FFmpeg | `brew install ffmpeg` — required at runtime for watermarking and compression, exactly as on Windows |

## Build and run

```sh
cd ecom-flutter
flutter pub get          # regenerates pubspec.lock for this machine's Flutter
flutter run -d macos     # debug
flutter build macos      # release -> build/macos/Build/Products/Release/ecom_flutter.app
```

`flutter pub get` (not `--enforce-lockfile`) is deliberate: the committed
`pubspec.lock` is generated on the Windows/newer-Flutter machine and the
Linux dev box cannot satisfy it, so the lock is expected to be regenerated
per machine rather than treated as authoritative here.

On first launch macOS asks for camera access (`NSCameraUsageDescription` in
`Runner/Info.plist`). Denying it leaves the app running with no preview and
the CAM-04 health monitor retrying; grant it in System Settings → Privacy &
Security → Camera.

## Where the data lives

Windows keeps `settings.json`, `database.db`, `logs/`, and `videos/` beside
the executable (ecom-py's portable layout). macOS cannot: writing inside
`ecom_flutter.app/Contents/MacOS/` invalidates the code signature and fails
for an app installed in `/Applications`. So on macOS the same tree lives in:

```
~/Library/Application Support/ecom_flutter/
├── settings.json
├── database.db
├── logs/app.log
└── videos/<YYYY-MM-DD>/<Label>/<timestamp>_<barcode>.mp4
```

The layout **under** that root is identical, so archives and the SQLite
schema stay interchangeable with Windows and ecom-py. Point
`storage.video_storage_path` at an absolute path (Settings → Storage) to put
recordings on another volume; absolute paths bypass the base dir entirely.

## The App Sandbox is deliberately OFF

`Runner/DebugProfile.entitlements` and `Runner/Release.entitlements` both set
`com.apple.security.app-sandbox` to `false`, because the app:

- spawns an **external FFmpeg binary** discovered on PATH / Homebrew
  (`lib/core/ffmpeg_locator.dart`), which a sandboxed app may not execute, and
- reads and writes an **operator-configured video folder** anywhere on disk,
  which a sandboxed app may only touch through user-selected-file scoping —
  incompatible with the ecom-py-compatible `videos/<date>/<Label>/` layout
  the app builds paths into itself.

The app is distributed internally, not through the App Store, so this is a
supported configuration. The camera and user-selected-file entitlements are
kept in the files so a future sandboxed build only has to flip that one flag
and add scoped-bookmark handling. Releases still want signing/notarization
(`codesign` + `notarytool`) for Gatekeeper.

## What differs from Windows

| Area | Windows | macOS |
|---|---|---|
| Capture plugin | vendored `camera_windows` (Media Foundation) via `package:camera` | `camera_macos` (AVFoundation) — the first-party `camera` plugin has no macOS implementation |
| Recording file | plugin picks its own file; `CameraService` moves it into place | plugin writes straight to the target path |
| Barcode frames | pull-based `ECOM PATCH(frame-tap)` channel | push-based image stream, started on first grab and torn down ~2s after the last one (the stream is bandwidth-heavy) |
| Exposure / gain / brightness | applied to the driver via DirectShow | **stored but not applied** — no AVFoundation equivalent; the Settings screen says so in amber |
| Recording FPS / bitrate | applied by the plugin | **stored but not applied** — camera_macos exposes neither knob; Settings shows a per-field note |
| Process priority | `SetPriorityClass` (kernel32) | `renice` nice values (`low`→19, `below_normal`→10, `normal`→0) |
| Free-space probe | `GetDiskFreeSpaceEx` | `df -Pk` |
| Watermark font | `C:\Windows\Fonts\arial.ttf`… | `/System/Library/Fonts/Supplemental/Arial.ttf`… |
| Open / reveal file | Explorer | `open` / `open -R` |
| Data directory | beside the .exe (portable install) | `~/Library/Application Support/ecom_flutter/` — an app bundle must not be written into; see `Config.defaultBaseDir` |

A macOS-only caveat worth watching on hardware: because FPS and bitrate are
not settable, recordings come out at whatever AVFoundation picks for the
chosen resolution. The post-save pass in `watermark_service.dart` still
normalizes height and the compression queue still shrinks the file, so the
archive stays comparable — but expect larger originals than a
bitrate-capped Windows station produces.

## On-device verification checklist

Nothing below can be checked from Linux; run it on the Mac with a camera and
a barcode scanner attached.

1. `flutter test` — the full unit suite (also green on Linux/Windows).
2. `flutter test integration_test/camera_frame_tap_test.dart -d macos` —
   grabs real preview frames idle and **during** a recording, and decodes
   one through zxing.
3. `flutter test integration_test/camera_settings_test.dart -d macos` —
   needs FFmpeg on PATH. The exposure/brightness cases self-skip on macOS
   (no DirectShow), and the FPS/bitrate cases are report-only; the
   resolution case is the real assertion — it expects different presets to
   produce different recorded heights.
4. Manual: continuous scan loop — scan, scan again (previous video must stop
   and save, next must start immediately), then close the window mid-recording
   and confirm the save-on-close prompt.
5. Manual: Settings → Camera shows the amber exposure note; Settings → Video
   shows the FPS/bitrate notes; Save & Apply restarts the camera.
6. Manual: a recording's context menu Open and Show in Folder actions.
