# Ecom Video Tracker - mobile (Android + iPhone)

Phone port of the Ecom Video Tracker packing station: scan a barcode to
start recording, scan the next one to save that video and start the next.
The phone's camera records the video and can also read the barcode; a
Bluetooth scanner gun works too. Forked from `../ecom-flutter` (the
Windows/macOS desktop app).

## Android

```
flutter build apk --release
```

## iPhone

Building for iPhone needs a Mac with Xcode and CocoaPods - Apple's
toolchain does not run on Windows or Linux. Requires iOS 15 or later.

```
flutter pub get
cd ios && pod install && cd ..
open ios/Runner.xcworkspace   # Runner > Signing & Capabilities > pick your Team
flutter run --release         # with the iPhone connected and trusted
```

- Bundle identifier: `com.ecom.ecomMobile` (change it in Xcode if your
  Apple developer account needs a different one).
- A free Apple ID can install on your own phone, but the app expires after
  7 days. A paid Apple Developer account (TestFlight or Ad Hoc) is needed
  for station phones that must keep working.

What differs from Android:

- **Where videos go.** iOS only lets an app write inside its own folder,
  so recordings are always saved to the app's `videos/` folder (same
  `videos/<date>/<label>/` layout). They are visible in the Files app
  under On My iPhone > Ecom Tracker, and in Finder/iTunes over USB.
  Deleting the app deletes them.
- **Watermark font.** The watermark is drawn with the bundled DejaVu Sans
  (`assets/fonts/`); Android uses its system font.
- **Keep screen awake** uses the iOS idle timer (`ios/Runner/AppDelegate.swift`).

## Tests

```
flutter test
```
