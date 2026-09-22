# ecom_flutter

Ecom Video Tracker — barcode-triggered product video recording for packing
stations. A Flutter port of the Python/Tkinter app in `../ecom-py`.

## Platforms

- **Windows** — the primary deployment target (`windows/`). Capture runs
  through the vendored, patched `camera_windows` plugin in
  `packages/camera_windows`.
- **macOS** — see [`macos/README-macos.md`](macos/README-macos.md) for
  prerequisites, the sandbox decision, where app data lives, and the list of
  behaviors that differ. Building it requires a Mac with Xcode.

FFmpeg must be present at runtime on both platforms (watermarking and
compression).

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.
